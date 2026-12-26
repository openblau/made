import Foundation

extension DroneWorkerService {
    struct PortWatch: Hashable {
        let session: DroneSessionID
        let connection: DroneConnectionID
    }

    struct PortRoot: Equatable {
        let identity: DronePortDiscovery.ProcessIdentity
        let target: String
    }

    func openControllerURL(_ text: String, target: String, caller: DronePortDiscovery.ProcessIdentity) async throws {
        let parts = target.split(separator: ":")
        guard DroneBrowserURL.web(text) != nil, parts.count == 2, ["term", "pipe"].contains(parts[0]),
              let uuid = UUID(uuidString: String(parts[1])) else { throw DroneWorkerError.invalidArguments }
        let id = DroneSessionID(rawValue: uuid)
        let owner = parts[0] == "term" ? await terminals.portOwner(id) : await pipes.portOwner(id)
        guard let owner, let root = try await ownedPortRoot(id, controller: owner),
              DronePortDiscovery.contains(caller, beneath: root.identity), !revokedControllers.contains(owner),
              let recipient = pairings.first(where: { $0.value == owner && negotiatedCapabilities[$0.key]?.contains("portForward.v1") == true })?.key
        else { throw DroneProtocolError.unauthorized }
        try require(.terminal, controllerID: owner)
        try await send(.init(kind: .clientUrlOpen, sessionID: id, body: .clientURL(text)), on: recipient)
    }

    func openSessionForward(_ request: DroneEnvelope, connection: DroneConnectionID, owner: UUID) async throws {
        guard negotiatedCapabilities[connection]?.contains("portForward.v1") == true, let id = request.sessionID,
              case .forwardPort(let listener) = request.body else { throw DroneProtocolError.negotiationFailed }
        guard effectiveDevicePolicy.allows("allow_pipes") else { throw DroneProtocolError.unauthorized }
        guard !drainingForStop, !machineGate.isDrainRequested, machineGate.status != .draining else { throw DroneMachineGateError.draining }
        try require(.terminal, controllerID: owner)
        let active = await pipes.forwardCount(owner: owner)
        guard connectingForwards[owner, default: 0] < 64 - active else { throw DroneTerminalError.resourceLimit }
        connectingForwards[owner, default: 0] += 1
        defer {
            connectingForwards[owner, default: 1] -= 1
            if connectingForwards[owner] == 0 { connectingForwards[owner] = nil }
        }
        guard let birth = DronePortDiscovery.identify(listener.pid),
              portList(try await discoveredPorts(session: id, owner: owner)).listeners.contains(listener) else { throw DroneProtocolError.unauthorized }
        let socket = try DroneForwardSocket(port: listener.port, ipv6: listener.bindFamily == "ipv6")
        do {
            try await socket.connect()
            guard DronePortDiscovery.identify(listener.pid) == birth,
                  portList(try await discoveredPorts(session: id, owner: owner)).listeners.contains(listener),
                  pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
            try require(.terminal, controllerID: owner)
            let stream = try await pipes.openForward(socket, listener: listener, owner: owner, generation: connection.rawValue)
            do {
                guard pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
                try await send(.init(kind: .portForwardReady, requestID: request.requestID, sessionID: stream), on: connection)
            } catch {
                await pipes.discardForward(stream, owner: owner, generation: connection.rawValue)
                throw error
            }
        } catch { socket.close(); throw error }
    }

    func sendSessionPorts(_ request: DroneEnvelope, connection: DroneConnectionID, owner: UUID) async throws {
        guard negotiatedCapabilities[connection]?.contains("ports.v1") == true, let id = request.sessionID else { throw DroneProtocolError.negotiationFailed }
        try require(.terminal, controllerID: owner)
        let matches = try await discoveredPorts(session: id, owner: owner)
        guard pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
        try require(.terminal, controllerID: owner)
        let list = portList(matches)
        if negotiatedCapabilities[connection]?.contains(DroneProtocol.eventsCapability) == true {
            let target = (try? await ownedPortRoot(id, controller: owner))?.target ?? ("term:" + id.rawValue.uuidString.lowercased())
            watchPorts(session: id, connection: connection, owner: owner, target: target, initial: list)
        }
        try await send(.init(kind: .portsResult, requestID: request.requestID, sessionID: id, body: .ports(list)), on: connection)
    }

    func stopWatchingPorts(connection: DroneConnectionID? = nil) {
        for key in Array(portWatches.keys) where connection == nil || key.connection == connection {
            portWatches.removeValue(forKey: key)?.cancel()
        }
    }

    func stopWatchingPorts(controller: UUID) {
        let connections = Set(pairings.filter { $0.value == controller }.map(\.key))
        for key in Array(portWatches.keys) where connections.contains(key.connection) {
            portWatches.removeValue(forKey: key)?.cancel()
        }
    }

    private func watchPorts(session: DroneSessionID, connection: DroneConnectionID, owner: UUID, target: String, initial: DronePortList) {
        let key = PortWatch(session: session, connection: connection)
        guard portWatches[key] == nil, portWatches.count < 64,
              portWatches.keys.count(where: { pairings[$0.connection] == owner }) < 16 else { return }
        portWatches[key] = Task { [weak self] in
            var last = initial
            var lastTarget = target
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard let self, let result = try await self.samplePorts(key, owner: owner, previous: last, lastTarget: lastTarget) else { break }
                    last = result.list
                    lastTarget = result.target
                } catch { break }
            }
            if !Task.isCancelled { await self?.finishWatchingPorts(key) }
        }
    }

    private func finishWatchingPorts(_ key: PortWatch) { portWatches.removeValue(forKey: key) }

    private func samplePorts(
        _ key: PortWatch, owner: UUID, previous: DronePortList, lastTarget: String
    ) async throws -> (list: DronePortList, target: String)? {
        guard pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else { return nil }
        try require(.terminal, controllerID: owner)
        let rows: [DronePortDiscovery.Listener]
        do {
            rows = try await discoveredPorts(session: key.session, owner: owner)
        } catch DroneTerminalError.invalidSession {
            if !previous.listeners.isEmpty {
                await eventBus.publish("ports_changed", target: lastTarget, owner: owner, payload: try .from(DronePortList([])))
            }
            return nil
        }
        try Task.checkCancellation()
        guard pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else { return nil }
        try require(.terminal, controllerID: owner)
        let list = portList(rows)
        guard let root = try await ownedPortRoot(key.session, controller: owner) else {
            if !previous.listeners.isEmpty {
                await eventBus.publish("ports_changed", target: lastTarget, owner: owner, payload: try .from(DronePortList([])))
            }
            return nil
        }
        if list != previous {
            await eventBus.publish("ports_changed", target: root.target, owner: owner, payload: try .from(list))
        }
        return (list, root.target)
    }

    private func portList(_ listeners: [DronePortDiscovery.Listener]) -> DronePortList {
        DronePortList(listeners.map { DroneSessionPort(sessionID: $0.sessionID, port: $0.port, bindFamily: $0.bindFamily,
                                                       pid: $0.pid, processName: $0.processName) })
    }

    func ownedPortRoot(_ session: DroneSessionID, controller: UUID) async throws -> PortRoot? {
        let uuid = session.rawValue.uuidString.lowercased()
        do {
            return try await terminals.portDiscoveryRoot(session, owner: controller).map { PortRoot(identity: $0, target: "term:" + uuid) }
        } catch DroneTerminalError.invalidSession { }
        let group: DroneProcessGroupRecord?, target: String
        do {
            group = try await pipes.liveProcessGroup(id: session, controllerID: controller)
            target = "pipe:" + uuid
        } catch DroneTerminalError.invalidSession {
            if controller != Self.localJobOwner { try require(.jobs, controllerID: controller) }
            group = try jobs.liveProcessGroup(id: DroneJobID(rawValue: session.rawValue), controllerID: controller)
            target = "job:" + uuid
        }
        guard let group, let identity = DronePortDiscovery.identify(group.groupID), identity.seconds == group.leaderStartSeconds,
              identity.microseconds == group.leaderStartMicroseconds else { return nil }
        return PortRoot(identity: identity, target: target)
    }

    func discoveredPorts(session: DroneSessionID, owner: UUID) async throws -> [DronePortDiscovery.Listener] {
        guard !drainingForStop, !machineGate.isDrainRequested, machineGate.status != .draining else { throw DroneMachineGateError.draining }
        guard let root = try await ownedPortRoot(session, controller: owner) else { return [] }
        let found = await DroneProcessWorkerPool.io.runAsync { DronePortDiscovery.listeners(root: root.identity, session: session.rawValue) }
        guard !drainingForStop, !machineGate.isDrainRequested, machineGate.status != .draining,
              try await ownedPortRoot(session, controller: owner) == root else { return [] }
        return found
    }
}
