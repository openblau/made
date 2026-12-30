import AppKit
import Darwin
import Foundation
import Network
import Synchronization

@MainActor
final class DronePortForwards {
    enum State: String { case active, away, orphaned }

    nonisolated static let localReadChunkBytes = 128 * 1_024
    nonisolated static let writeQueueHighWaterBytes = 1_048_576
    nonisolated static let writeQueueMaxChunks = 32
    nonisolated static let ackBatchBytes: UInt64 = 256 * 1_024
    nonisolated static let ackBatchChunks = 16
    nonisolated static let ackFlushInterval: Duration = .milliseconds(20)

    nonisolated static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = DroneTransportDefaults.tcpKeepaliveIdleSeconds
        tcp.keepaliveInterval = DroneTransportDefaults.tcpKeepaliveIntervalSeconds
        tcp.keepaliveCount = DroneTransportDefaults.tcpKeepaliveCount
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }

    @MainActor private final class Entry {
        let id = UUID(), host: UUID
        var target: DroneSessionPort
        let socket: NWListener
        let ipv6: Bool
        var callbackLease = false
        var ephemeralIdle = false
        var expiry: Task<Void, Never>?
        var state = State.active, port: UInt16?
        var waiters: [CheckedContinuation<UInt16, Error>] = []
        var streams: [UUID: (connection: NWConnection, task: Task<Void, Never>)] = [:]

        init(host: UUID, target: DroneSessionPort, local: UInt16?, ipv6: Bool) throws {
            self.ipv6 = ipv6
            self.host = host
            self.target = target
            let parameters = DronePortForwards.makeTCPParameters()
            let port = local.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
            parameters.requiredLocalEndpoint = .hostPort(host: ipv6 ? .ipv6(.loopback) : .ipv4(.loopback), port: port)
            socket = try NWListener(using: parameters)
        }

        var info: DroneJSON {
            .object(["id": .string(id.uuidString.lowercased()), "drone": .string(host.uuidString.lowercased()),
                     "session": .string(target.sessionID.uuidString.lowercased()), "remote_port": .integer(Int64(target.port)),
                     "local_port": port.map { .integer(Int64($0)) } ?? .null, "process": .string(target.processName), "state": .string(state.rawValue)])
        }
    }

    private unowned let store: DroneStore
    private let queue = DispatchQueue(label: "app.blau.pilot.forward")
    private var banner: NSPanel?
    private var entries: [UUID: Entry] = [:]
    private var socksProxies: [UUID: [UUID: DroneLoopbackSOCKS5Proxy]] = [:]
    var ephemeralIdleTTL: Duration = .seconds(300)
    var openExternalURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var onOriginBanner: ((String) -> Void)?

    init(store: DroneStore) { self.store = store }

    func open(
        host: UUID,
        target: DroneSessionPort,
        local: UInt16?,
        launchBrowser: Bool,
        callback: Bool = false,
        ephemeral: Bool = false,
        ipv6: Bool = false
    ) async throws -> DroneJSON {
        let entry: Entry
        if let match = await reusableOrAdoptableEntry(host: host, target: target, local: local, ipv6: ipv6) {
            entry = match.entry
            if match.adoptedOrphan {
                entry.expiry?.cancel()
                entry.expiry = nil
                for stream in entry.streams.values { stream.connection.cancel(); stream.task.cancel() }
                entry.streams.removeAll()
                entry.callbackLease = callback
                entry.ephemeralIdle = callback || ephemeral
            }
            entry.target = target
            entry.state = .active
        } else {
            guard entries.values.filter({ $0.host == host }).count < 16 else { throw DroneProtocolError.resourceLimit }
            entry = try Entry(host: host, target: target, local: local, ipv6: ipv6)
            entry.callbackLease = callback
            entry.ephemeralIdle = callback || ephemeral
            entries[entry.id] = entry
            let id = entry.id
            entry.socket.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection, id: id)
                }
            }
            entry.socket.stateUpdateHandler = { [weak self] state in Task { @MainActor in self?.changed(state, id: id) } }
            entry.socket.start(queue: queue)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if self?.entries[id]?.port == nil { self?.close(id) }
            }
        }
        if !callback && !ephemeral {
            entry.callbackLease = false
            entry.ephemeralIdle = false
            entry.expiry?.cancel()
            entry.expiry = nil
        } else {
            if callback { entry.callbackLease = true }
            if entry.ephemeralIdle { scheduleExpiry(entry) }
        }
        let port: UInt16
        if let ready = entry.port { port = ready } else { port = try await withCheckedThrowingContinuation { entry.waiters.append($0) } }
        let hostText = entry.ipv6 ? "[::1]" : "127.0.0.1"
        if launchBrowser, let url = URL(string: "http://\(hostText):\(port)/") { openExternalURL(url) }
        return entry.info
    }

    /// Opens a loopback-only (`127.0.0.1`), fail-closed, same-UID-verified SOCKS5 proxy
    /// that tunnels `CONNECT` requests strictly to loopback ports authorized on `session`
    /// over the existing Drone connection (`portForwardOpen`).
    func openSOCKS5Proxy(
        host: UUID,
        session: UUID,
        local: UInt16? = nil
    ) async throws -> (id: UUID, port: UInt16, proxy: DroneLoopbackSOCKS5Proxy) {
        guard (socksProxies[host]?.count ?? 0) < 8 else { throw DroneProtocolError.resourceLimit }
        guard store.terminalClient(for: host) is DroneRemoteTerminalClient else {
            throw DroneTransportError.disconnected
        }
        let proxyID = UUID()
        let proxy = try DroneLoopbackSOCKS5Proxy(localPort: local) { [weak self] port, ipv6 in
            guard let self else { throw DroneTransportError.disconnected }
            guard let client = await MainActor.run(body: {
                self.store.terminalClient(for: host) as? DroneRemoteTerminalClient
            }) else { throw DroneTransportError.disconnected }
            let listeners = try await client.listeningPorts(session: session)
            let family = ipv6 ? "ipv6" : "ipv4"
            guard let target = listeners.first(where: { $0.port == port && $0.bindFamily == family })
                ?? (!ipv6 ? listeners.first(where: { $0.port == port }) : nil)
            else { throw DroneTransportError.remoteRejected }
            let stream = try await client.openForward(to: target)
            return await DronePipe.resume(stream, after: .zero) { client }
        }
        socksProxies[host, default: [:]][proxyID] = proxy
        do {
            let port = try await proxy.start()
            return (proxyID, port, proxy)
        } catch {
            proxy.stop()
            socksProxies[host]?.removeValue(forKey: proxyID)
            if socksProxies[host]?.isEmpty == true { socksProxies.removeValue(forKey: host) }
            throw error
        }
    }

    func closeSOCKS5Proxy(_ id: UUID, on host: UUID) {
        guard let proxy = socksProxies[host]?.removeValue(forKey: id) else { return }
        proxy.stop()
        if socksProxies[host]?.isEmpty == true { socksProxies.removeValue(forKey: host) }
    }

    private func reusableOrAdoptableEntry(
        host: UUID, target: DroneSessionPort, local: UInt16?, ipv6: Bool
    ) async -> (entry: Entry, adoptedOrphan: Bool)? {
        if let exact = entries.values.first(where: {
            $0.host == host && $0.target == target && $0.ipv6 == ipv6 && (local == nil || $0.port == local)
        }) { return (exact, false) }
        // Adopt an existing listener for the same session/port (e.g. dev server restarted with a new PID).
        if let samePort = entries.values.first(where: {
            $0.host == host && $0.target.sessionID == target.sessionID && $0.target.port == target.port
                && $0.target.bindFamily == target.bindFamily && $0.ipv6 == ipv6 && (local == nil || $0.port == local)
        }) { return (samePort, false) }
        // Seamless same-machine orphan takeover on an explicit local port without EADDRINUSE.
        if let local, let holder = entries.values.first(where: { $0.host == host && $0.ipv6 == ipv6 && $0.port == local }) {
            if holder.state == .orphaned { return (holder, true) }
            if let client = store.terminalClient(for: host) as? DroneRemoteTerminalClient {
                do {
                    let listeners = try await client.listeningPorts(session: holder.target.sessionID)
                    guard entries[holder.id] === holder else { return nil }
                    if !listeners.contains(where: { $0.port == holder.target.port && $0.bindFamily == holder.target.bindFamily }) {
                        holder.state = .orphaned
                        return (holder, true)
                    }
                } catch DroneRemoteTerminalError.remote {
                    guard entries[holder.id] === holder else { return nil }
                    holder.state = .orphaned
                    return (holder, true)
                } catch {
                    return nil
                }
            }
        }
        return nil
    }

    func openRequestedURL(_ url: URL, host: UUID, session: UUID) async {
        guard DroneBrowserURL.web(url.absoluteString) != nil,
              let remote = store.terminalClient(for: host) as? DroneRemoteTerminalClient,
              let origin = store.records.first(where: { $0.id == host })?.name else { return }
        let safeSummary = DroneBrowserURL.redactedSummary(url)
        do {
            var destination = url
            let callback = DroneBrowserURL.callback(in: url)
            if let local = Self.loopbackPort(url) != nil ? url : callback, let port = Self.loopbackPort(local) {
                let listeners = try await remote.listeningPorts(session: session)
                let ipv6 = ["::1", "[::1]"].contains(local.host?.lowercased())
                guard let target = Self.matchingListener(for: local, in: listeners) else { throw DroneTransportError.remoteRejected }
                if local == url {
                    destination = try await forwardedURL(url, host: host, target: target, ephemeral: true)
                } else {
                    // The provider registered this exact callback URI. Preserve
                    // its port and path while forwarding only its loopback socket.
                    _ = try await open(host: host, target: target, local: port, launchBrowser: false, callback: true, ephemeral: true, ipv6: ipv6)
                }
            }
            guard store.terminalClient(for: host) != nil else { return }
            store.supervisors[host]?.recordDiagnostic("browser open: " + safeSummary)
            showOrigin("Opened from " + origin)
            openExternalURL(destination)
        } catch {
            store.supervisors[host]?.recordDiagnostic("browser open rejected: " + safeSummary)
            showOrigin("Could not open the browser request from " + origin)
        }
    }

    private func showOrigin(_ text: String) {
        onOriginBanner?(text)
        guard NSApp != nil else { return }
        banner?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let width = min(400, max(180, label.intrinsicContentSize.width + 28))
        let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: width, height: 38), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        label.frame = .init(x: 14, y: 10, width: width - 28, height: 18)
        panel.contentView?.addSubview(label)
        if let frame = (NSApp?.keyWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(.init(x: frame.maxX - width - 16, y: frame.maxY - 16))
        }
        panel.orderFrontRegardless()
        banner = panel
        Task { [weak self, weak panel] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, let panel, banner === panel else { return }
            panel.orderOut(nil); banner = nil
        }
    }

    private func scheduleExpiry(_ entry: Entry) {
        entry.expiry?.cancel()
        let ttl = ephemeralIdleTTL
        entry.expiry = Task { [weak self, id = entry.id] in
            do { try await Task.sleep(for: ttl) } catch { return }
            self?.close(id)
        }
    }

    func forwardedURL(_ url: URL, host: UUID, target: DroneSessionPort, ephemeral: Bool = false) async throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(components.scheme?.lowercased()), components.user == nil, components.password == nil,
              Self.loopbackPort(url) == target.port else { throw DroneProtocolError.malformedMessage }
        let info = try await open(host: host, target: target, local: nil, launchBrowser: false, ephemeral: ephemeral)
        guard case .integer(let port) = info.fields?["local_port"] else { throw DroneProtocolError.invalidState }
        components.host = "127.0.0.1"
        components.port = Int(port)
        guard let forwarded = components.url else { throw DroneProtocolError.malformedMessage }
        return forwarded
    }

    static func loopbackPort(_ url: URL) -> UInt16? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let hostname = components.host?.lowercased(), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(hostname),
              components.user == nil, components.password == nil,
              let port = UInt16(exactly: components.port ?? (scheme == "https" ? 443 : 80)), port > 0 else { return nil }
        return port
    }

    static func matchingListener(for url: URL, in listeners: [DroneSessionPort]) -> DroneSessionPort? {
        guard let port = loopbackPort(url) else { return nil }
        let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased()
        let requireIPv6 = host == "::1" || host == "[::1]"
        if requireIPv6 {
            return listeners.first(where: { $0.port == port && $0.bindFamily == "ipv6" })
        }
        return listeners.first(where: { $0.port == port && $0.bindFamily == "ipv4" })
            ?? listeners.first(where: { $0.port == port })
    }

    func handleDisconnected(host: UUID) {
        for entry in entries.values where entry.host == host {
            entry.state = .away
            for stream in entry.streams.values { stream.connection.cancel(); stream.task.cancel() }
            entry.streams.removeAll()
        }
        if let hostProxies = socksProxies[host] {
            for proxy in hostProxies.values { proxy.cancelActiveStreams() }
        }
    }

    func handleConnected(host: UUID) {
        guard entries.values.contains(where: { $0.host == host }) else { return }
        Task { [weak self] in await self?.reconcile(host: host) }
    }

    func handleRevoked(host: UUID) {
        for id in Array(entries.keys) where entries[id]?.host == host { close(id) }
        if let hostProxies = socksProxies.removeValue(forKey: host) {
            for proxy in hostProxies.values { proxy.stop() }
        }
    }

    func updateDiscoveredPorts(host: UUID, session: UUID, listeners: [DroneSessionPort]) {
        for entry in entries.values where entry.host == host && entry.target.sessionID == session {
            if listeners.contains(entry.target) {
                entry.state = .active
            } else if let replacement = listeners.first(where: { $0.port == entry.target.port && $0.bindFamily == entry.target.bindFamily }) {
                entry.target = replacement
                entry.state = .active
            } else {
                entry.state = .orphaned
            }
        }
    }

    func reconcile(host: UUID) async {
        let selected = entries.values.filter { $0.host == host }
        guard !selected.isEmpty else { return }
        guard let client = store.terminalClient(for: host) as? DroneRemoteTerminalClient else {
            for entry in selected { entry.state = .away }
            return
        }
        var cache: [UUID: [DroneSessionPort]] = [:]
        for entry in selected {
            let session = entry.target.sessionID
            if cache[session] == nil {
                do {
                    cache[session] = try await client.listeningPorts(session: session)
                } catch {
                    entry.state = (store.terminalClient(for: host) == nil || Self.isDisconnectError(error)) ? .away : .orphaned
                    continue
                }
            }
            let listeners = cache[session] ?? []
            if listeners.contains(entry.target) {
                entry.state = .active
            } else if let replacement = listeners.first(where: { $0.port == entry.target.port && $0.bindFamily == entry.target.bindFamily }) {
                entry.target = replacement
                entry.state = .active
            } else {
                entry.state = .orphaned
            }
        }
    }

    func list(host: UUID?, orphanedOnly: Bool = false) async -> [DroneJSON] {
        let hosts = Set(entries.values.filter { host == nil || $0.host == host }.map(\.host))
        for candidate in hosts { await reconcile(host: candidate) }
        return entries.values
            .filter { (host == nil || $0.host == host) && (!orphanedOnly || $0.state == .orphaned) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map(\.info)
    }

    func close(_ id: UUID, on host: UUID?) throws {
        guard let entry = entries[id], host == nil || entry.host == host else { throw DroneControlErrorEnvelope(code: "not_found", message: "Unknown forward") }
        close(id)
    }

    private func close(_ id: UUID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.expiry?.cancel()
        entry.socket.cancel()
        for stream in entry.streams.values { stream.connection.cancel(); stream.task.cancel() }
        for waiter in entry.waiters { waiter.resume(throwing: DroneTransportError.disconnected) }
        entry.waiters.removeAll()
    }

    func closeOrphans(host: UUID?) async {
        _ = await list(host: host)
        for entry in entries.values where entry.state == .orphaned && (host == nil || entry.host == host) { close(entry.id) }
    }

    func stop() {
        for id in Array(entries.keys) { close(id) }
        for hostProxies in socksProxies.values {
            for proxy in hostProxies.values { proxy.stop() }
        }
        socksProxies.removeAll()
    }

    private func changed(_ state: NWListener.State, id: UUID) {
        guard let entry = entries[id] else { return }
        switch state {
        case .ready:
            guard let port = entry.socket.port?.rawValue else { return close(id) }
            entry.port = port
            for waiter in entry.waiters { waiter.resume(returning: port) }
            entry.waiters.removeAll()
        case .failed, .cancelled: close(id)
        default: break
        }
    }

    private func accept(_ connection: NWConnection, id: UUID) {
        guard let entry = entries[id], let client = store.terminalClient(for: entry.host) as? DroneRemoteTerminalClient else {
            entries[id]?.state = .away; connection.cancel(); return
        }
        let count = entries.values.filter { $0.host == entry.host }.reduce(0) { $0 + $1.streams.count }
        guard count < 64 else { connection.cancel(); return }
        let token = UUID()
        connection.start(queue: queue)
        let task = Task {
            defer { connection.cancel(); entry.streams[token] = nil }
            do {
                let stream = try await client.openForward(to: entry.target)
                let pipe = await DronePipe.resume(stream, after: .zero) { client }
                entry.state = .active
                if entry.ephemeralIdle { scheduleExpiry(entry) }
                let exchanged = await Self.relay(connection, pipe: pipe)
                await pipe.close(waiting: false)
                if entry.callbackLease && exchanged { close(id) }
            } catch {
                entry.state = (store.terminalClient(for: entry.host) == nil || Self.isDisconnectError(error)) ? .away : .orphaned
            }
        }
        entry.streams[token] = (connection, task)
    }

    private static func isDisconnectError(_ error: Error) -> Bool {
        if let transport = error as? DroneTransportError {
            return transport == .disconnected || transport == .timedOut || transport == .connectionFailed
        }
        if let proto = error as? DroneProtocolError {
            return proto == .disconnected
        }
        return error is CancellationError
    }

    nonisolated static func relay(
        _ local: NWConnection,
        pipe: DronePipe,
        initialClientData: Data = Data()
    ) async -> Bool {
        await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var transferred = false
                    do {
                        if !initialClientData.isEmpty {
                            try await pipe.write(initialClientData)
                            transferred = true
                        }
                        while !Task.isCancelled {
                            let (bytes, eof): (Data?, Bool) = try await withCheckedThrowingContinuation { reply in
                                local.receive(minimumIncompleteLength: 1, maximumLength: Self.localReadChunkBytes) { data, _, done, error in
                                    if let error { reply.resume(throwing: error) } else { reply.resume(returning: (data, done)) }
                                }
                            }
                            if let bytes, !bytes.isEmpty { try await pipe.write(bytes); transferred = true }
                            if eof { try await pipe.finishInput(); return transferred }
                        }
                    } catch { local.cancel(); await pipe.close(waiting: false) }
                    return transferred
                }
                group.addTask {
                    var transferred = false
                    let writeQueue = DronePortForwardWriteQueue(
                        highWaterBytes: Self.writeQueueHighWaterBytes,
                        maxInFlightChunks: Self.writeQueueMaxChunks
                    )
                    let ackBatcher = DronePortForwardAckBatcher(
                        byteThreshold: Self.ackBatchBytes,
                        chunkThreshold: Self.ackBatchChunks,
                        flushInterval: Self.ackFlushInterval
                    ) { cursor in
                        await pipe.acknowledge(through: cursor)
                    }
                    let (ackStream, ackContinuation) = AsyncStream<(DroneTerminalCursor, Int)>.makeStream()
                    let ackTask = Task {
                        for await (cursor, byteCount) in ackStream {
                            await ackBatcher.recordProcessed(end: cursor, byteCount: byteCount)
                        }
                        await ackBatcher.finish()
                    }
                    defer {
                        ackContinuation.finish()
                        ackTask.cancel()
                    }
                    do {
                        while let piece = try await pipe.readPiece() {
                            try await writeQueue.enqueue(piece.data, end: piece.end, on: local) { end, count in
                                ackContinuation.yield((end, count))
                            }
                            transferred = true
                        }
                        try await writeQueue.drain()
                        ackContinuation.finish()
                        await ackTask.value
                        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                            local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                                if let error { reply.resume(throwing: error) } else { reply.resume() }
                            })
                        }
                    } catch {
                        writeQueue.fail(error)
                        ackContinuation.finish()
                        ackTask.cancel()
                        local.cancel()
                        await pipe.close(waiting: false)
                    }
                    return transferred
                }
                var complete = true
                for await transferred in group { complete = complete && transferred }
                return complete
            }
        } onCancel: { local.cancel(); Task { await pipe.close(waiting: false) } }
    }
}

/// Batches port-forward `.acknowledge` envelopes by byte volume (256 KiB),
/// chunk count (16), or idle flush timer (20 ms) while preserving strict cursor
/// monotonicity and flushing on stream EOF.
actor DronePortForwardAckBatcher {
    private let byteThreshold: UInt64
    private let chunkThreshold: Int
    private let flushInterval: Duration
    private let acknowledge: @Sendable (DroneTerminalCursor) async -> Void

    private var pendingCursor: DroneTerminalCursor?
    private var highestOffset: UInt64 = 0
    private var unackedBytes: UInt64 = 0
    private var unackedChunks = 0
    private var forceFlush = false
    private var isFlushing = false
    private var flushTask: Task<Void, Never>?
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        byteThreshold: UInt64 = DronePortForwards.ackBatchBytes,
        chunkThreshold: Int = DronePortForwards.ackBatchChunks,
        flushInterval: Duration = DronePortForwards.ackFlushInterval,
        acknowledge: @escaping @Sendable (DroneTerminalCursor) async -> Void
    ) {
        self.byteThreshold = max(1, byteThreshold)
        self.chunkThreshold = max(1, chunkThreshold)
        self.flushInterval = flushInterval
        self.acknowledge = acknowledge
    }

    deinit {
        flushTask?.cancel()
    }

    func recordProcessed(end: DroneTerminalCursor, byteCount: Int) async {
        if pendingCursor == nil || end.offset >= highestOffset {
            pendingCursor = end
            highestOffset = end.offset
        }
        unackedBytes &+= UInt64(max(0, byteCount))
        unackedChunks += 1
        if unackedBytes >= byteThreshold || unackedChunks >= chunkThreshold {
            flushTask?.cancel()
            flushTask = nil
            await drainFlushes()
        } else {
            scheduleTimerIfNeeded()
        }
    }

    func finish() async {
        flushTask?.cancel()
        flushTask = nil
        forceFlush = true
        if isFlushing {
            await withCheckedContinuation { flushWaiters.append($0) }
            return
        }
        await drainFlushes()
    }

    private func scheduleTimerIfNeeded() {
        guard flushTask == nil, !isFlushing, pendingCursor != nil else { return }
        let delay = flushInterval
        flushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        flushTask = nil
        guard pendingCursor != nil else { return }
        forceFlush = true
        await drainFlushes()
    }

    private func drainFlushes() async {
        guard !isFlushing else { return }
        isFlushing = true
        defer {
            isFlushing = false
            let waiters = flushWaiters
            flushWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        while let cursor = pendingCursor {
            let shouldSend = forceFlush || unackedBytes >= byteThreshold || unackedChunks >= chunkThreshold
            guard shouldSend else {
                scheduleTimerIfNeeded()
                return
            }
            pendingCursor = nil
            unackedBytes = 0
            unackedChunks = 0
            forceFlush = false
            await acknowledge(cursor)
        }
        forceFlush = false
    }
}

/// Bounded pipelined write queue that decouples pipe reads from `NWConnection`
/// `.contentProcessed` completions while enforcing strict backpressure (1 MiB / 32 chunks).
final class DronePortForwardWriteQueue: @unchecked Sendable {
    private struct State {
        var inFlightBytes = 0
        var inFlightChunks = 0
        var failure: (any Error)?
        var spaceWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        var drainWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    }

    private let highWaterBytes: Int
    private let maxInFlightChunks: Int
    private let state = Mutex(State())

    init(
        highWaterBytes: Int = DronePortForwards.writeQueueHighWaterBytes,
        maxInFlightChunks: Int = DronePortForwards.writeQueueMaxChunks
    ) {
        self.highWaterBytes = max(1, highWaterBytes)
        self.maxInFlightChunks = max(1, maxInFlightChunks)
    }

    func enqueue(
        _ data: Data,
        end: DroneTerminalCursor,
        on connection: NWConnection,
        onProcessed: @escaping @Sendable (DroneTerminalCursor, Int) -> Void
    ) async throws {
        let count = data.count
        while true {
            try Task.checkCancellation()
            let acquired: Result<Bool, Error> = state.withLock { current in
                if let failure = current.failure { return .failure(failure) }
                let hasCapacity = current.inFlightChunks == 0
                    || (current.inFlightBytes + count <= highWaterBytes && current.inFlightChunks < maxInFlightChunks)
                if hasCapacity {
                    current.inFlightBytes += count
                    current.inFlightChunks += 1
                    return .success(true)
                }
                return .success(false)
            }
            switch acquired {
            case .failure(let error):
                throw error
            case .success(true):
                connection.send(content: data, completion: .contentProcessed { [weak self] error in
                    self?.complete(bytes: count, error: error, connection: connection, end: end, onProcessed: onProcessed)
                })
                return
            case .success(false):
                try await waitForSpace()
            }
        }
    }

    func drain() async throws {
        while true {
            try Task.checkCancellation()
            let isDrained: Bool = try state.withLock { current in
                if let failure = current.failure { throw failure }
                return current.inFlightChunks == 0
            }
            if isDrained { return }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let immediate: Result<Void, Error>? = state.withLock { current in
                        if let failure = current.failure { return .failure(failure) }
                        if current.inFlightChunks == 0 { return .success(()) }
                        current.drainWaiters[waiterID] = continuation
                        return nil
                    }
                    if let immediate { continuation.resume(with: immediate) }
                }
            } onCancel: { [weak self] in
                self?.cancelDrainWaiter(waiterID)
            }
        }
    }

    func fail(_ error: any Error) {
        let waiters: ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) = state.withLock { current in
            if current.failure == nil { current.failure = error }
            let space = Array(current.spaceWaiters.values)
            let drain = Array(current.drainWaiters.values)
            current.spaceWaiters.removeAll()
            current.drainWaiters.removeAll()
            return (space, drain)
        }
        for waiter in waiters.0 { waiter.resume(throwing: error) }
        for waiter in waiters.1 { waiter.resume(throwing: error) }
    }

    private func complete(
        bytes: Int,
        error: NWError?,
        connection: NWConnection,
        end: DroneTerminalCursor,
        onProcessed: @Sendable (DroneTerminalCursor, Int) -> Void
    ) {
        if let error {
            connection.cancel()
            fail(error)
            return
        }
        let waiters: ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) = state.withLock { current in
            current.inFlightBytes = max(0, current.inFlightBytes - bytes)
            current.inFlightChunks = max(0, current.inFlightChunks - 1)
            let space = Array(current.spaceWaiters.values)
            current.spaceWaiters.removeAll()
            var drain: [CheckedContinuation<Void, Error>] = []
            if current.inFlightChunks == 0 {
                drain = Array(current.drainWaiters.values)
                current.drainWaiters.removeAll()
            }
            return (space, drain)
        }
        onProcessed(end, bytes)
        for waiter in waiters.0 { waiter.resume() }
        for waiter in waiters.1 { waiter.resume() }
    }

    private func waitForSpace() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Void, Error>? = state.withLock { current in
                    if let failure = current.failure { return .failure(failure) }
                    if current.inFlightChunks == 0
                        || (current.inFlightBytes < highWaterBytes && current.inFlightChunks < maxInFlightChunks) {
                        return .success(())
                    }
                    current.spaceWaiters[waiterID] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: { [weak self] in
            self?.cancelSpaceWaiter(waiterID)
        }
    }

    private func cancelSpaceWaiter(_ id: UUID) {
        let waiter = state.withLock { $0.spaceWaiters.removeValue(forKey: id) }
        waiter?.resume(throwing: CancellationError())
    }

    private func cancelDrainWaiter(_ id: UUID) {
        let waiter = state.withLock { $0.drainWaiters.removeValue(forKey: id) }
        waiter?.resume(throwing: CancellationError())
    }
}

/// Loopback-only (`127.0.0.1`), fail-closed, same-UID-verified SOCKS5 proxy
/// supporting `CONNECT` strictly to loopback (`127.0.0.1`, `::1`, `localhost`)
/// ports forwarded over a Drone connection (`portForwardOpen`).
@MainActor
final class DroneLoopbackSOCKS5Proxy {
    enum ConnectTarget: Equatable, Sendable {
        case loopback(port: UInt16, ipv6: Bool)
    }

    enum HandshakeError: Error, Equatable, Sendable {
        case malformed
        case unsupportedVersion
        case noAcceptableAuthMethod
        case commandNotSupported
        case addressNotAllowed
        case addressTypeNotSupported
        case peerUIDMismatch
        case timedOut
    }

    typealias PipeOpener = @Sendable (_ port: UInt16, _ ipv6: Bool) async throws -> DronePipe
    typealias PeerVerifier = @Sendable (_ clientPort: UInt16, _ listenerPort: UInt16) -> Bool

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.blau.pilot.socks5")
    private let verificationQueue = DispatchQueue(label: "app.blau.pilot.socks5.verify", qos: .userInitiated, attributes: .concurrent)
    private let maxConcurrentStreams: Int
    private let handshakeTimeout: Duration
    private let peerVerifier: PeerVerifier
    private let openPipe: PipeOpener
    private var boundPort: UInt16?
    private var started = false
    private var stopped = false
    private var waiters: [CheckedContinuation<UInt16, Error>] = []
    private var streams: [UUID: (connection: NWConnection, task: Task<Void, Never>)] = [:]

    var port: UInt16? { boundPort }

    init(
        localPort: UInt16? = nil,
        maxConcurrentStreams: Int = 64,
        handshakeTimeout: Duration = .seconds(5),
        peerVerifier: @escaping PeerVerifier = { clientPort, listenerPort in
            DroneLoopbackSOCKS5Proxy.verifySameUIDLoopbackPeer(clientPort: clientPort, listenerPort: listenerPort)
        },
        openPipe: @escaping PipeOpener
    ) throws {
        self.maxConcurrentStreams = max(1, min(maxConcurrentStreams, 64))
        self.handshakeTimeout = handshakeTimeout
        self.peerVerifier = peerVerifier
        self.openPipe = openPipe
        let parameters = DronePortForwards.makeTCPParameters()
        let port = localPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        guard !stopped else { throw DroneTransportError.disconnected }
        if let boundPort { return boundPort }
        if !started {
            started = true
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerStateChanged(state) }
            }
            listener.start(queue: queue)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if self?.boundPort == nil { self?.stop() }
            }
        }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func cancelActiveStreams() {
        for stream in streams.values {
            stream.connection.cancel()
            stream.task.cancel()
        }
        streams.removeAll()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        listener.cancel()
        cancelActiveStreams()
        for waiter in waiters { waiter.resume(throwing: DroneTransportError.disconnected) }
        waiters.removeAll()
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let rawPort = listener.port?.rawValue, rawPort > 0 else {
                stop()
                return
            }
            boundPort = rawPort
            for waiter in waiters { waiter.resume(returning: rawPort) }
            waiters.removeAll()
        case .failed, .cancelled:
            stop()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, let listenerPort = boundPort, streams.count < maxConcurrentStreams,
              let clientPort = Self.loopbackClientPort(from: connection.endpoint)
        else {
            connection.cancel()
            return
        }
        let token = UUID()
        connection.start(queue: queue)
        let verifier = peerVerifier
        let verifyQueue = verificationQueue
        let timeout = handshakeTimeout
        let opener = openPipe
        let task = Task { [weak self] in
            defer {
                connection.cancel()
                Task { @MainActor [weak self] in self?.streams.removeValue(forKey: token) }
            }
            let sameUID = await withCheckedContinuation { continuation in
                verifyQueue.async {
                    continuation.resume(returning: verifier(clientPort, listenerPort))
                }
            }
            guard sameUID, !Task.isCancelled else { return }
            await Self.handleConnection(
                connection,
                listenerPort: listenerPort,
                handshakeTimeout: timeout,
                openPipe: opener
            )
        }
        streams[token] = (connection, task)
    }

    nonisolated static func validateConnectDestination(
        addressType: UInt8,
        addressBytes: Data,
        port: UInt16
    ) throws -> ConnectTarget {
        guard port > 0 else { throw HandshakeError.addressNotAllowed }
        switch addressType {
        case 0x01:
            guard addressBytes.count == 4 else { throw HandshakeError.malformed }
            let bytes = Array(addressBytes)
            guard bytes == [127, 0, 0, 1] else { throw HandshakeError.addressNotAllowed }
            return .loopback(port: port, ipv6: false)
        case 0x04:
            guard addressBytes.count == 16 else { throw HandshakeError.malformed }
            let bytes = Array(addressBytes)
            let isIPv6Loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            guard isIPv6Loopback else { throw HandshakeError.addressNotAllowed }
            return .loopback(port: port, ipv6: true)
        case 0x03:
            guard !addressBytes.isEmpty, addressBytes.count <= 253,
                  let rawHost = String(data: addressBytes, encoding: .utf8)
            else { throw HandshakeError.malformed }
            var host = rawHost.lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            switch host {
            case "localhost", "127.0.0.1":
                return .loopback(port: port, ipv6: false)
            case "::1", "[::1]":
                return .loopback(port: port, ipv6: true)
            default:
                throw HandshakeError.addressNotAllowed
            }
        default:
            throw HandshakeError.addressTypeNotSupported
        }
    }

    nonisolated static func loopbackClientPort(from endpoint: NWEndpoint) -> UInt16? {
        guard case .hostPort(let host, let port) = endpoint, port.rawValue > 0 else { return nil }
        switch host {
        case .ipv4(let address):
            let bytes = Array(address.rawValue)
            guard bytes == [127, 0, 0, 1] else { return nil }
            return port.rawValue
        case .ipv6(let address):
            let bytes = Array(address.rawValue)
            guard bytes.count == 16 else { return nil }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMappedLoopback = bytes.prefix(10).allSatisfy { $0 == 0 }
                && bytes[10] == 0xFF && bytes[11] == 0xFF
                && bytes[12] == 127 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 1
            guard isLoopback || isMappedLoopback else { return nil }
            return port.rawValue
        case .name(let name, _):
            let lowered = name.lowercased()
            guard lowered == "127.0.0.1" || lowered == "::1" || lowered == "[::1]" else { return nil }
            return port.rawValue
        @unknown default:
            return nil
        }
    }

    /// Fail-closed OS-user ownership verification for local loopback TCP peers using
    /// `proc_listpids(PROC_UID_ONLY)` + `proc_pidinfo(PROC_PIDTBSDINFO / PROC_PIDLISTFDS)`
    /// + `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`. Matches strictly the client side
    /// (`localPort == clientPort && foreignPort == listenerPort`) owned by `expectedUID`.
    nonisolated static func verifySameUIDLoopbackPeer(
        clientPort: UInt16,
        listenerPort: UInt16,
        expectedUID: uid_t = getuid()
    ) -> Bool {
        guard clientPort > 0, listenerPort > 0, clientPort != listenerPort else { return false }
        let selfPID = getpid()
        if processOwnsLoopbackClientSocket(
            pid: selfPID,
            expectedUID: expectedUID,
            clientPort: clientPort,
            listenerPort: listenerPort
        ) {
            return true
        }
        let maxPIDs = 2_048
        var pids = [pid_t](repeating: 0, count: maxPIDs)
        let bytes = pids.withUnsafeMutableBytes { buf in
            proc_listpids(UInt32(PROC_UID_ONLY), expectedUID, buf.baseAddress, Int32(clamping: buf.count))
        }
        guard bytes > 0 else { return false }
        let count = min(maxPIDs, Int(bytes) / MemoryLayout<pid_t>.stride)
        for pid in pids.prefix(count) where pid > 1 && pid != selfPID {
            if processOwnsLoopbackClientSocket(
                pid: pid,
                expectedUID: expectedUID,
                clientPort: clientPort,
                listenerPort: listenerPort
            ) {
                return true
            }
        }
        return false
    }

    private nonisolated static func processOwnsLoopbackClientSocket(
        pid: pid_t,
        expectedUID: uid_t,
        clientPort: UInt16,
        listenerPort: UInt16
    ) -> Bool {
        var bsd = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
              bsd.pbi_pid == UInt32(pid),
              bsd.pbi_uid == expectedUID,
              bsd.pbi_ruid == expectedUID
        else { return false }

        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        let capacity = min(4_096, max(64, Int(needed) / MemoryLayout<proc_fdinfo>.stride + 32))
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let bytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32(clamping: $0.count))
        }
        guard bytes > 0 else { return false }
        let count = min(capacity, Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
        for descriptor in descriptors.prefix(count) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socketInfo = socket_fdinfo()
            let socketSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socketInfo, socketSize) == socketSize else {
                continue
            }
            let psi = socketInfo.psi
            guard psi.soi_kind == SOCKINFO_TCP,
                  psi.soi_protocol == IPPROTO_TCP,
                  psi.soi_family == AF_INET || psi.soi_family == AF_INET6
            else { continue }
            let ini = psi.soi_proto.pri_tcp.tcpsi_ini
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            let foreignPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
            guard localPort == clientPort, foreignPort == listenerPort else { continue }
            if isLoopbackInSockAddr(ini, family: psi.soi_family) {
                return true
            }
        }
        return false
    }

    private nonisolated static func isLoopbackInSockAddr(_ ini: in_sockinfo, family: Int32) -> Bool {
        if family == AF_INET {
            let local = UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr)
            let foreign = UInt32(bigEndian: ini.insi_faddr.ina_46.i46a_addr4.s_addr)
            return local == 0x7F00_0001 && foreign == 0x7F00_0001
        }
        func isV6Loopback(_ addr: in6_addr) -> Bool {
            withUnsafeBytes(of: addr) { octets in
                guard octets.count == 16 else { return false }
                let loopback = octets.prefix(15).allSatisfy { $0 == 0 } && octets[15] == 1
                let mapped = octets.prefix(10).allSatisfy { $0 == 0 }
                    && octets[10] == 0xFF && octets[11] == 0xFF
                    && octets[12] == 127 && octets[13] == 0 && octets[14] == 0 && octets[15] == 1
                return loopback || mapped
            }
        }
        return isV6Loopback(ini.insi_laddr.ina_6) && isV6Loopback(ini.insi_faddr.ina_6)
    }

    private nonisolated static func handleConnection(
        _ connection: NWConnection,
        listenerPort: UInt16,
        handshakeTimeout: Duration,
        openPipe: @escaping PipeOpener
    ) async {
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: handshakeTimeout)
                connection.cancel()
            } catch {}
        }
        var reader = SOCKS5StreamReader(connection: connection)
        let target: ConnectTarget
        do {
            // 1. Method negotiation: [VER=5, NMETHODS, METHODS...]
            let greetingHeader = try await reader.readExact(2)
            guard greetingHeader[0] == 0x05 else { throw HandshakeError.unsupportedVersion }
            let methodCount = Int(greetingHeader[1])
            guard methodCount >= 1 else { throw HandshakeError.malformed }
            let methods = try await reader.readExact(methodCount)
            guard methods.contains(0x00) else {
                timeoutTask.cancel()
                await sendFinalReply(Data([0x05, 0xFF]), on: connection)
                return
            }
            try await sendReply(Data([0x05, 0x00]), on: connection)

            // 2. Request header: [VER=5, CMD, RSV=0, ATYP]
            let requestHeader = try await reader.readExact(4)
            guard requestHeader[0] == 0x05 else { throw HandshakeError.unsupportedVersion }
            guard requestHeader[2] == 0x00 else { throw HandshakeError.malformed }
            let command = requestHeader[1]

            let atyp = requestHeader[3]
            let addressBytes: Data
            switch atyp {
            case 0x01:
                addressBytes = Data(try await reader.readExact(4))
            case 0x04:
                addressBytes = Data(try await reader.readExact(16))
            case 0x03:
                let lengthByte = try await reader.readExact(1)[0]
                guard lengthByte >= 1 else { throw HandshakeError.malformed }
                addressBytes = Data(try await reader.readExact(Int(lengthByte)))
            default:
                guard command == 0x01 else { throw HandshakeError.commandNotSupported }
                throw HandshakeError.addressTypeNotSupported
            }
            let portBytes = try await reader.readExact(2)
            guard command == 0x01 else { throw HandshakeError.commandNotSupported }
            let remotePort = (UInt16(portBytes[0]) << 8) | UInt16(portBytes[1])
            target = try validateConnectDestination(addressType: atyp, addressBytes: addressBytes, port: remotePort)
        } catch let handshakeError as HandshakeError {
            timeoutTask.cancel()
            if let rep = socksReplyCode(for: handshakeError) {
                await sendFinalReply(makeSOCKS5Reply(rep: rep, boundPort: 0), on: connection)
            }
            return
        } catch {
            timeoutTask.cancel()
            return
        }
        timeoutTask.cancel()

        guard case .loopback(let remotePort, let ipv6) = target else { return }
        let pipe: DronePipe
        do {
            pipe = try await openPipe(remotePort, ipv6)
        } catch {
            await sendFinalReply(makeSOCKS5Reply(rep: 0x05, boundPort: 0), on: connection)
            return
        }

        do {
            try await sendReply(makeSOCKS5Reply(rep: 0x00, boundPort: listenerPort), on: connection)
        } catch {
            await pipe.close(waiting: false)
            return
        }
        _ = await DronePortForwards.relay(connection, pipe: pipe, initialClientData: reader.takeRemainder())
        await pipe.close(waiting: false)
    }

    private nonisolated static func socksReplyCode(for error: HandshakeError) -> UInt8? {
        switch error {
        case .commandNotSupported: 0x07
        case .addressNotAllowed: 0x02
        case .addressTypeNotSupported: 0x08
        default: nil
        }
    }

    private nonisolated static func makeSOCKS5Reply(rep: UInt8, boundPort: UInt16) -> Data {
        Data([
            0x05, rep, 0x00, 0x01,
            127, 0, 0, 1,
            UInt8(boundPort >> 8), UInt8(boundPort & 0xFF),
        ])
    }

    private nonisolated static func sendReply(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private nonisolated static func sendFinalReply(_ data: Data, on connection: NWConnection) async {
        try? await sendReply(data, on: connection)
        try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    let finished = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { _, _, isComplete, error in
                            done.resume(returning: isComplete || error != nil)
                        }
                    }
                    if finished { return }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(100))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private struct SOCKS5StreamReader {
        let connection: NWConnection
        private var buffer = Data()

        mutating func readExact(_ count: Int) async throws -> [UInt8] {
            while buffer.count < count {
                let (chunk, done): (Data?, Bool) = try await withCheckedThrowingContinuation { reply in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, isComplete, error in
                        if let error { reply.resume(throwing: error) } else { reply.resume(returning: (data, isComplete)) }
                    }
                }
                if let chunk, !chunk.isEmpty {
                    buffer.append(chunk)
                }
                if buffer.count < count && done {
                    throw HandshakeError.malformed
                }
            }
            let prefix = Array(buffer.prefix(count))
            buffer.removeFirst(count)
            return prefix
        }

        mutating func takeRemainder() -> Data {
            defer { buffer.removeAll() }
            return buffer
        }
    }
}

extension DroneDevServer {
    @MainActor func url() async throws -> URL {
        let remote = URL(string: "http://localhost:" + String(listener.port) + "/")!
        return try await DroneStore.shared.portForwards.forwardedURL(remote, host: host, target: listener)
    }
}
