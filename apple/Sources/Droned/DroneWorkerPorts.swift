import Foundation
import Synchronization

private struct CoalescedPortWatchEntry: Sendable {
    let owner: UUID
    var target: String
    var lastList: DronePortList
    var lastRoot: DroneWorkerService.PortRoot?
    var lastProcessTree: Set<DroneProcessIdentityKey>?
    var skippedSweeps = 0
}

private struct WorkerPortSweepState {
    var watches: [DroneWorkerService.PortWatch: CoalescedPortWatchEntry] = [:]
    var scheduler = DronePortSweepScheduler()
    var sweepTask: Task<Void, Never>?
    var generation: UInt64 = 0
}

private let workerPortSweepRegistry = Mutex<[ObjectIdentifier: WorkerPortSweepState]>([:])

extension DroneWorkerService {
    struct PortWatch: Hashable, Sendable {
        let session: DroneSessionID
        let connection: DroneConnectionID
    }

    struct PortRoot: Equatable, Sendable {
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
            let root = try? await ownedPortRoot(id, controller: owner)
            let target = root?.target ?? ("term:" + id.rawValue.uuidString.lowercased())
            let initialTree: Set<DroneProcessIdentityKey>?
            if let root {
                initialTree = await DroneProcessWorkerPool.io.runAsync { DroneChildProcessTree.snapshot(root: root.identity) }
            } else {
                initialTree = nil
            }
            watchPorts(session: id, connection: connection, owner: owner, target: target, root: root, initialTree: initialTree, initial: list)
        }
        try await send(.init(kind: .portsResult, requestID: request.requestID, sessionID: id, body: .ports(list)), on: connection)
    }

    func stopWatchingPorts(connection: DroneConnectionID? = nil) {
        for key in Array(portWatches.keys) where connection == nil || key.connection == connection {
            portWatches.removeValue(forKey: key)?.cancel()
        }
        let workerID = ObjectIdentifier(self)
        let cancelledTask: Task<Void, Never>? = workerPortSweepRegistry.withLock { registry in
            guard var state = registry[workerID] else { return nil }
            if let connection {
                for key in Array(state.watches.keys) where key.connection == connection {
                    state.watches.removeValue(forKey: key)
                }
            } else {
                state.watches.removeAll()
            }
            if state.watches.isEmpty {
                let task = state.sweepTask
                registry.removeValue(forKey: workerID)
                return task
            }
            registry[workerID] = state
            return nil
        }
        cancelledTask?.cancel()
    }

    func stopWatchingPorts(controller: UUID) {
        let connections = Set(pairings.filter { $0.value == controller }.map(\.key))
        for key in Array(portWatches.keys) where connections.contains(key.connection) {
            portWatches.removeValue(forKey: key)?.cancel()
        }
        let workerID = ObjectIdentifier(self)
        let cancelledTask: Task<Void, Never>? = workerPortSweepRegistry.withLock { registry in
            guard var state = registry[workerID] else { return nil }
            for key in Array(state.watches.keys) where connections.contains(key.connection) || state.watches[key]?.owner == controller {
                state.watches.removeValue(forKey: key)
            }
            if state.watches.isEmpty {
                let task = state.sweepTask
                registry.removeValue(forKey: workerID)
                return task
            }
            registry[workerID] = state
            return nil
        }
        cancelledTask?.cancel()
    }

    private func watchPorts(
        session: DroneSessionID,
        connection: DroneConnectionID,
        owner: UUID,
        target: String,
        root: PortRoot?,
        initialTree: Set<DroneProcessIdentityKey>?,
        initial: DronePortList
    ) {
        let key = PortWatch(session: session, connection: connection)
        let workerID = ObjectIdentifier(self)
        let ownerConnections = Set(pairings.filter { $0.value == owner }.map(\.key))
        let startGeneration: UInt64? = workerPortSweepRegistry.withLock { registry in
            var state = registry[workerID] ?? WorkerPortSweepState()
            guard state.watches[key] == nil, state.watches.count < 64 else { return nil }
            let ownerCount = state.watches.keys.count(where: { ownerConnections.contains($0.connection) })
            guard ownerCount < 16 else { return nil }
            state.watches[key] = CoalescedPortWatchEntry(
                owner: owner,
                target: target,
                lastList: initial,
                lastRoot: root,
                lastProcessTree: initialTree,
                skippedSweeps: 0
            )
            state.scheduler.markActivity()
            let needsLoop = state.sweepTask == nil
            if needsLoop {
                state.generation &+= 1
            }
            registry[workerID] = state
            return needsLoop ? state.generation : nil
        }
        guard let generation = startGeneration else { return }
        let task = Task { [weak self] in
            defer {
                if self == nil {
                    let orphaned = workerPortSweepRegistry.withLock { registry -> Task<Void, Never>? in
                        guard registry[workerID]?.generation == generation else { return nil }
                        return registry.removeValue(forKey: workerID)?.sweepTask
                    }
                    orphaned?.cancel()
                }
            }
            while !Task.isCancelled {
                guard let interval = await self?.nextPortSweepInterval(generation: generation) else { break }
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
                guard let self else { break }
                let keepRunning = await self.runCoalescedPortSweep(generation: generation)
                if !keepRunning { break }
            }
            await self?.finishPortSweepLoop(generation: generation)
        }
        let shouldCancelImmediate = workerPortSweepRegistry.withLock { registry -> Bool in
            guard var state = registry[workerID], state.generation == generation, !state.watches.isEmpty else {
                return true
            }
            state.sweepTask = task
            registry[workerID] = state
            return false
        }
        if shouldCancelImmediate { task.cancel() }
    }

    private func nextPortSweepInterval(generation: UInt64) -> Duration? {
        guard !stopping else { return nil }
        let workerID = ObjectIdentifier(self)
        return workerPortSweepRegistry.withLock { registry in
            guard let state = registry[workerID], state.generation == generation, !state.watches.isEmpty else {
                return nil
            }
            return state.scheduler.currentInterval
        }
    }

    private func finishPortSweepLoop(generation: UInt64) {
        let workerID = ObjectIdentifier(self)
        workerPortSweepRegistry.withLock { registry in
            guard var state = registry[workerID], state.generation == generation else { return }
            state.sweepTask = nil
            if state.watches.isEmpty {
                registry.removeValue(forKey: workerID)
            } else {
                registry[workerID] = state
            }
        }
    }

    private func runCoalescedPortSweep(generation: UInt64) async -> Bool {
        guard !stopping else {
            stopWatchingPorts()
            return false
        }
        let workerID = ObjectIdentifier(self)
        let snapshot: [(key: PortWatch, entry: CoalescedPortWatchEntry)] = workerPortSweepRegistry.withLock { registry in
            guard let state = registry[workerID], state.generation == generation else { return [] }
            return state.watches.map { ($0.key, $0.value) }
        }
        guard !snapshot.isEmpty else { return false }

        var anyActivity = false
        for (key, existing) in snapshot {
            if Task.isCancelled || stopping { return false }
            let stillPresent = workerPortSweepRegistry.withLock { $0[workerID]?.watches[key] != nil }
            guard stillPresent else { continue }

            let outcome = await sweepSingleWatch(key, existing: existing, workerID: workerID)
            switch outcome {
            case .removed(let hadActivity):
                if hadActivity { anyActivity = true }
                workerPortSweepRegistry.withLock { registry in
                    _ = registry[workerID]?.watches.removeValue(forKey: key)
                }
            case .updated(let updatedEntry, let hadActivity):
                if hadActivity { anyActivity = true }
                workerPortSweepRegistry.withLock { registry in
                    guard registry[workerID]?.watches[key] != nil else { return }
                    registry[workerID]?.watches[key] = updatedEntry
                }
            case .deferred:
                break
            }
        }

        return workerPortSweepRegistry.withLock { registry in
            guard var state = registry[workerID], state.generation == generation else { return false }
            if state.watches.isEmpty {
                registry.removeValue(forKey: workerID)
                return false
            }
            state.scheduler.recordSweep(hadActivity: anyActivity)
            registry[workerID] = state
            return true
        }
    }

    private enum SweepOutcome {
        case updated(CoalescedPortWatchEntry, hadActivity: Bool)
        case removed(hadActivity: Bool)
        case deferred
    }

    private func sweepSingleWatch(
        _ key: PortWatch,
        existing: CoalescedPortWatchEntry,
        workerID: ObjectIdentifier
    ) async -> SweepOutcome {
        let owner = existing.owner
        guard pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else {
            return .removed(hadActivity: false)
        }
        do {
            try require(.terminal, controllerID: owner)
        } catch {
            return .removed(hadActivity: false)
        }
        if drainingForStop || machineGate.isDrainRequested || machineGate.status == .draining {
            return .deferred
        }

        let root: PortRoot?
        do {
            root = try await ownedPortRoot(key.session, controller: owner)
        } catch DroneTerminalError.invalidSession {
            if !existing.lastList.listeners.isEmpty, let payload = try? DroneJSON.from(DronePortList([])) {
                await eventBus.publish("ports_changed", target: existing.target, owner: owner, payload: payload)
            }
            return .removed(hadActivity: true)
        } catch {
            return .removed(hadActivity: false)
        }

        guard let root else {
            if !existing.lastList.listeners.isEmpty, let payload = try? DroneJSON.from(DronePortList([])) {
                await eventBus.publish("ports_changed", target: existing.target, owner: owner, payload: payload)
            }
            return .removed(hadActivity: true)
        }

        let currentTree = await DroneProcessWorkerPool.io.runAsync {
            DroneChildProcessTree.snapshot(root: root.identity)
        }
        guard !Task.isCancelled, !stopping, pairings[key.connection] == owner, !revokedControllers.contains(owner) else {
            return .removed(hadActivity: false)
        }
        guard let currentTree else {
            if !existing.lastList.listeners.isEmpty, let payload = try? DroneJSON.from(DronePortList([])) {
                await eventBus.publish("ports_changed", target: root.target, owner: owner, payload: payload)
            }
            return .removed(hadActivity: true)
        }

        let scheduler = workerPortSweepRegistry.withLock { $0[workerID]?.scheduler ?? DronePortSweepScheduler() }
        let rootChanged = existing.lastRoot != root
        let needsFDScan = rootChanged || scheduler.shouldRunFullFDScan(
            previousTree: existing.lastProcessTree,
            currentTree: currentTree,
            skippedSweeps: existing.skippedSweeps
        )

        var updated = existing
        updated.target = root.target

        if !needsFDScan {
            updated.skippedSweeps += 1
            return .updated(updated, hadActivity: false)
        }

        let rows: [DronePortDiscovery.Listener]
        do {
            rows = try await discoveredPorts(session: key.session, owner: owner)
        } catch DroneTerminalError.invalidSession {
            if !existing.lastList.listeners.isEmpty, let payload = try? DroneJSON.from(DronePortList([])) {
                await eventBus.publish("ports_changed", target: root.target, owner: owner, payload: payload)
            }
            return .removed(hadActivity: true)
        } catch DroneMachineGateError.draining {
            return .deferred
        } catch {
            return .removed(hadActivity: false)
        }

        guard !Task.isCancelled, pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else {
            return .removed(hadActivity: false)
        }
        do {
            try require(.terminal, controllerID: owner)
        } catch {
            return .removed(hadActivity: false)
        }
        guard let verifiedRoot = try? await ownedPortRoot(key.session, controller: owner) else {
            if !existing.lastList.listeners.isEmpty, let payload = try? DroneJSON.from(DronePortList([])) {
                await eventBus.publish("ports_changed", target: root.target, owner: owner, payload: payload)
            }
            return .removed(hadActivity: true)
        }

        let list = portList(rows)
        let listChanged = list != existing.lastList
        let treeChanged = existing.lastProcessTree != currentTree || rootChanged
        if listChanged, let payload = try? DroneJSON.from(list) {
            await eventBus.publish("ports_changed", target: verifiedRoot.target, owner: owner, payload: payload)
        }

        updated.target = verifiedRoot.target
        updated.lastRoot = verifiedRoot
        updated.lastProcessTree = currentTree
        updated.lastList = list
        updated.skippedSweeps = 0
        return .updated(updated, hadActivity: listChanged || treeChanged)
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
