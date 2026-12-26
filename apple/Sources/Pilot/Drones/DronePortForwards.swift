import AppKit
import Foundation
import Network

@MainActor
final class DronePortForwards {
    enum State: String { case active, away, orphaned }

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
            let parameters = NWParameters.tcp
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
    }

    func handleConnected(host: UUID) {
        guard entries.values.contains(where: { $0.host == host }) else { return }
        Task { [weak self] in await self?.reconcile(host: host) }
    }

    func handleRevoked(host: UUID) {
        for id in Array(entries.keys) where entries[id]?.host == host { close(id) }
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

    func stop() { for id in Array(entries.keys) { close(id) } }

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

    private nonisolated static func relay(_ local: NWConnection, pipe: DronePipe) async -> Bool {
        await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var transferred = false
                    do {
                        while !Task.isCancelled {
                            let (bytes, eof): (Data?, Bool) = try await withCheckedThrowingContinuation { reply in
                                local.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, done, error in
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
                    do {
                        while let piece = try await pipe.readPiece() {
                            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                                local.send(content: piece.data, completion: .contentProcessed { error in
                                    if let error { reply.resume(throwing: error) } else { reply.resume() }
                                })
                            }
                            transferred = true
                            await pipe.acknowledge(through: piece.end)
                        }
                        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                            local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                                if let error { reply.resume(throwing: error) } else { reply.resume() }
                            })
                        }
                    } catch { local.cancel(); await pipe.close(waiting: false) }
                    return transferred
                }
                var complete = true
                for await transferred in group { complete = complete && transferred }
                return complete
            }
        } onCancel: { local.cancel(); Task { await pipe.close(waiting: false) } }
    }
}

extension DroneDevServer {
    @MainActor func url() async throws -> URL {
        let remote = URL(string: "http://localhost:" + String(listener.port) + "/")!
        return try await DroneStore.shared.portForwards.forwardedURL(remote, host: host, target: listener)
    }
}
