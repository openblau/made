import AppKit
import Foundation
import Network

@MainActor
final class DronePortForwards {
    enum State: String { case active, away, orphaned }

    @MainActor private final class Entry {
        let id = UUID(), host: UUID
        let target: DroneSessionPort
        let socket: NWListener
        let ipv6: Bool
        var callbackLease = false
        var expiry: Task<Void, Never>?
        var state = State.active, port: UInt16?
        var waiters: [CheckedContinuation<UInt16, Error>] = []
        var streams: [UUID: (connection: NWConnection, task: Task<Void, Never>)] = [:]

        init(host: UUID, target: DroneSessionPort, local: UInt16?, ipv6: Bool) throws {
            self.ipv6 = ipv6
            self.host = host; self.target = target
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
    init(store: DroneStore) { self.store = store }

    func open(host: UUID, target: DroneSessionPort, local: UInt16?, launchBrowser: Bool, callback: Bool = false, ipv6: Bool = false) async throws -> DroneJSON {
        let entry: Entry
        if let existing = entries.values.first(where: { $0.host == host && $0.target == target && $0.ipv6 == ipv6 && (local == nil || $0.port == local) }) {
            entry = existing
        } else {
            guard entries.values.filter({ $0.host == host }).count < 16 else { throw DroneProtocolError.resourceLimit }
            entry = try Entry(host: host, target: target, local: local, ipv6: ipv6)
            entry.callbackLease = callback
            entries[entry.id] = entry
            let id = entry.id
            entry.socket.newConnectionHandler = { [weak self] connection in Task { @MainActor in
                guard let self else { connection.cancel(); return }
                self.accept(connection, id: id)
            } }
            entry.socket.stateUpdateHandler = { [weak self] state in Task { @MainActor in self?.changed(state, id: id) } }
            entry.socket.start(queue: queue)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if self?.entries[id]?.port == nil { self?.close(id) }
            }
        }
        if !callback { entry.callbackLease = false; entry.expiry?.cancel() }
        if entry.callbackLease { scheduleExpiry(entry) }
        let port: UInt16
        if let ready = entry.port { port = ready } else { port = try await withCheckedThrowingContinuation { entry.waiters.append($0) } }
        if launchBrowser, let url = URL(string: "http://127.0.0.1:" + String(port) + "/") { NSWorkspace.shared.open(url) }
        return entry.info
    }

    func openRequestedURL(_ url: URL, host: UUID, session: UUID) async {
        guard let remote = store.terminalClient(for: host) as? DroneRemoteTerminalClient,
              let origin = store.records.first(where: { $0.id == host })?.name else { return }
        do {
            var destination = url
            let callback = DroneBrowserURL.callback(in: url)
            if let local = Self.loopbackPort(url) != nil ? url : callback, let port = Self.loopbackPort(local) {
                let listeners = try await remote.listeningPorts(session: session)
                let ipv6 = ["::1", "[::1]"].contains(local.host?.lowercased())
                guard let target = listeners.first(where: { $0.port == port && (!ipv6 || $0.bindFamily == "ipv6") }) else { throw DroneTransportError.remoteRejected }
                if local == url {
                    destination = try await forwardedURL(url, host: host, target: target)
                } else {
                    // The provider registered this exact callback URI. Preserve
                    // its port and path while forwarding only its loopback socket.
                    _ = try await open(host: host, target: target, local: port, launchBrowser: false, callback: true, ipv6: ipv6)
                }
            }
            guard store.terminalClient(for: host) != nil else { return }
            showOrigin("Opened from " + origin)
            NSWorkspace.shared.open(destination)
        } catch { showOrigin("Could not open the browser request from " + origin) }
    }

    private func showOrigin(_ text: String) {
        banner?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let width = min(400, max(180, label.intrinsicContentSize.width + 28))
        let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: width, height: 38), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        label.frame = .init(x: 14, y: 10, width: width - 28, height: 18)
        panel.contentView?.addSubview(label)
        if let frame = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame {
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
        entry.expiry = Task { [weak self, id = entry.id] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            self?.close(id)
        }
    }

    func forwardedURL(_ url: URL, host: UUID, target: DroneSessionPort) async throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(components.scheme?.lowercased()), components.user == nil, components.password == nil,
              Self.loopbackPort(url) == target.port else { throw DroneProtocolError.malformedMessage }
        let info = try await open(host: host, target: target, local: nil, launchBrowser: false)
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

    func list(host: UUID?) async -> [DroneJSON] {
        let selected = entries.values.filter { host == nil || $0.host == host }.sorted { $0.id.uuidString < $1.id.uuidString }
        for entry in selected {
            guard let client = store.terminalClient(for: entry.host) as? DroneRemoteTerminalClient else { entry.state = .away; continue }
            do {
                entry.state = try await client.listeningPorts(session: entry.target.sessionID).contains(entry.target) ? .active : .orphaned
            } catch { entry.state = store.terminalClient(for: entry.host) == nil ? .away : .orphaned }
        }
        return selected.map(\.info)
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
                if entry.callbackLease { scheduleExpiry(entry) }
                let exchanged = await Self.relay(connection, pipe: pipe)
                await pipe.close(waiting: false)
                if entry.callbackLease && exchanged { close(id) }
            } catch { entry.state = store.terminalClient(for: entry.host) == nil ? .away : .orphaned }
        }
        entry.streams[token] = (connection, task)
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
                        local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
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
