import Foundation
import Network

@MainActor
enum FleetProof {
    static func run() async throws {
        try await interruptedPairing()
        try await resumeAfterLinkLoss()
        let storage = FleetMemoryStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pins = DronePairingStore(role: .controller, storage: storage)
        let controllerKey = try identity.loadOrCreate()
        let controllerID = try identity.loadOrCreatePeerID()
        let controller = DroneLANTransport(role: .controller, identityStore: identity, pairingStore: pins)
        let observed = FleetEvents()
        controller.onEvent = { observed.record($0) }
        var workers: [DroneLANTransport] = []
        var workerEvents: [FleetEvents] = []
        var workerKeys: Set<Data> = []
        defer {
            controller.stop()
            workers.forEach { $0.stop() }
        }
        // Actual concurrent authenticated connections, not sequential approval records.
        for _ in 0..<DroneLimits.maxPairedWorkers {
            let workerStorage = FleetMemoryStorage()
            let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
            let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
            let workerKey = try workerIdentity.loadOrCreate()
            let workerID = try workerIdentity.loadOrCreatePeerID()
            workerKeys.insert(workerKey.publicKey.rawRepresentation)
            try pins.approve(workerKey.publicKey, for: workerID, replacing: nil)
            try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
            let worker = DroneLANTransport(role: .worker, identityStore: workerIdentity, pairingStore: workerPins)
            let events = FleetEvents()
            worker.onEvent = { events.record($0) }
            workers.append(worker)
            workerEvents.append(events)
            worker.startListening()
            await wait { events.port != nil }
            controller.connect(peerID: workerID, host: "127.0.0.1", port: events.port!)
        }
        await wait { observed.connected.count + observed.failedCount == DroneLimits.maxPairedWorkers }
        precondition(observed.connected.count == DroneLimits.maxPairedWorkers,
                     "controller admitted \(observed.connected.count) workers; expected \(DroneLimits.maxPairedWorkers)")
        precondition(workerKeys.count == DroneLimits.maxPairedWorkers, "worker identities were shared")
        for id in observed.connected { controller.send(DroneEnvelope(kind: .heartbeat), on: id) }
        await wait { workerEvents.allSatisfy { $0.envelopeCount > 0 } }
        let overflow = DroneConnectionID()
        controller.connect(peerID: DronePeerID(), host: "127.0.0.1", port: workerEvents[0].port!, connectionID: overflow)
        await wait { observed.limited.contains(overflow) }
        precondition(observed.connected.count == DroneLimits.maxPairedWorkers, "overflow disrupted admitted workers")
        try await workerPreauthenticationBudget()
        try await speculativeRacingAndUpgradeAdmission()
        print("Fleet proof passed: 32 simultaneous authenticated workers with independent keys, live traffic, controller overflow, worker preauth cap 8, speculative racing, upgrade admission.")
    }

    private static func resumeAfterLinkLoss() async throws {
        let pilotStorage = FleetMemoryStorage()
        let workerStorage = FleetMemoryStorage()
        let pilotIdentity = DroneIdentityStore(role: .controller, storage: pilotStorage)
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let pilotPins = DronePairingStore(role: .controller, storage: pilotStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerID = try workerIdentity.loadOrCreatePeerID()
        try pilotPins.approve(workerIdentity.loadOrCreate().publicKey, for: workerID, replacing: nil)
        try workerPins.approve(pilotIdentity.loadOrCreate().publicKey, for: pilotIdentity.loadOrCreatePeerID(), replacing: nil)
        let pilot = DroneLANTransport(role: .controller, identityStore: pilotIdentity, pairingStore: pilotPins)
        let worker = DroneLANTransport(role: .worker, identityStore: workerIdentity, pairingStore: workerPins)
        defer { pilot.stop(); worker.stop() }
        let local = FleetEvents()
        let remote = FleetEvents()
        pilot.onEvent = { local.record($0) }
        worker.onEvent = { remote.record($0) }
        worker.startListening()
        await wait { remote.port != nil }
        let relay = try LoopbackRelay(target: remote.port!)
        let relayPort = try await relay.start()
        let first = DroneConnectionID()
        pilot.connect(peerID: workerID, host: "127.0.0.1", port: relayPort, connectionID: first)
        await wait { local.connected.contains(first) && remote.connected.count == 1 }
        let prior = remote.connected.first!
        relay.drop()
        await wait { local.disconnectedIDs.contains(first) && remote.disconnectedIDs.contains(prior) }
        let second = DroneConnectionID()
        pilot.connect(peerID: workerID, host: "127.0.0.1", port: remote.port!, connectionID: second)
        await wait { local.connected.contains(second) && remote.connected.count == 1 }
        let resumed = remote.connected.first!
        precondition(worker.consumeResumedGeneration(on: resumed) == prior)
        precondition(worker.consumeResumedGeneration(on: resumed) == nil)
        pilot.disconnect(second)
        await wait { local.disconnectedIDs.contains(second) && remote.disconnectedIDs.contains(resumed) }
        let third = DroneConnectionID()
        pilot.connect(peerID: workerID, host: "127.0.0.1", port: remote.port!, connectionID: third)
        await wait { local.connected.contains(third) && remote.connected.count == 1 }
        precondition(worker.consumeResumedGeneration(on: remote.connected.first!) == nil)
    }

    private static func speculativeRacingAndUpgradeAdmission() async throws {
        // Real loopback race: slot 0 stalls on a silent TCP listener, slot 1 connects to the real pinned worker
        // using the same peerID + raceToken without tripping .connectionLimit; winner cancels loser cleanly.
        let stalledListener = try NWListener(using: .tcp, on: .any)
        let stalledSockets = StalledSocketBag()
        stalledListener.newConnectionHandler = { conn in
            stalledSockets.append(conn)
            conn.start(queue: .global())
        }
        let stalledPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            stalledListener.stateUpdateHandler = { state in
                if case .ready = state, let port = stalledListener.port?.rawValue {
                    stalledListener.stateUpdateHandler = nil
                    continuation.resume(returning: port)
                }
            }
            stalledListener.start(queue: .global())
        }
        defer {
            stalledListener.cancel()
            stalledSockets.cancelAll()
        }

        let workerStorage = FleetMemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerStorage = FleetMemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let peerID = DronePeerID()
        try controllerPins.approve(workerKey.publicKey, for: peerID, replacing: nil)
        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let workerEvents = FleetEvents()
        worker.onEvent = { workerEvents.record($0) }
        worker.startListening()
        defer { worker.stop() }
        await wait { workerEvents.port != nil }

        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil
        )
        let events = FleetEvents()
        controller.onEvent = { events.record($0) }
        defer { controller.stop() }

        let raceToken = UUID()
        let losingID = DroneConnectionID()
        let winningID = DroneConnectionID()
        let overflowRaceID = DroneConnectionID()
        controller.connect(
            peerID: peerID, host: "127.0.0.1", port: stalledPort,
            connectionID: losingID, raceToken: raceToken
        )
        controller.connect(
            peerID: peerID, host: "127.0.0.1", port: workerEvents.port!,
            connectionID: winningID, raceToken: raceToken
        )
        // A 3rd concurrent attempt for the same peerID must still trip .connectionLimit.
        controller.connect(
            peerID: peerID, host: "127.0.0.1", port: stalledPort,
            connectionID: overflowRaceID, raceToken: raceToken
        )
        await wait { events.connected.contains(winningID) && events.limited.contains(overflowRaceID) }
        await wait { events.disconnectedIDs.contains(losingID) }
        precondition(!events.limited.contains(winningID), "raced attempt tripped connectionLimit")
        precondition(controller.routeSnapshot(for: winningID)?.interfaceType == .loopback, "missing live routeSnapshot")

        // Make-before-break upgrade probe alongside active .ready connection must be admitted without .connectionLimit.
        let upgradeID = DroneConnectionID()
        controller.connect(
            peerID: peerID, host: "127.0.0.1", port: workerEvents.port!,
            connectionID: upgradeID, allowsUpgradeOfReadyConnection: true
        )
        await wait { events.connected.contains(upgradeID) }
        precondition(events.connected.contains(winningID), "upgrade probe prematurely closed active connection")
        controller.disconnect(winningID)
        await wait { !events.connected.contains(winningID) }
        precondition(events.connected.contains(upgradeID), "disconnecting replaced connection affected promoted connection")
    }

    private static func interruptedPairing() async throws {
        let workerStorage = FleetMemoryStorage()
        let identity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let worker = DroneLANTransport(role: .worker, identityStore: identity, pairingStore: workerPins)
        let events = FleetEvents()
        worker.onEvent = { events.record($0) }
        worker.startListening()
        defer { worker.stop() }
        await wait { events.port != nil }

        let storage = FleetMemoryStorage()
        let pins = DronePairingStore(role: .controller, storage: storage)
        let controller = DroneIdentityStore(role: .controller, storage: storage)
        let factory = DroneLANTransportFactory(identityStore: controller, pairingStore: pins)
        let peer = DronePeerID()
        var request = DroneTransportRequest(
            droneID: peer.rawValue, endpoint: .hostPort(host: "127.0.0.1", port: events.port!),
            expectedIdentityFingerprint: nil, hello: DroneLANTransport.defaultHello
        )
        // Pilot approved a previous attempt, but the worker never approved it.
        try pins.approve(identity.loadOrCreate().publicKey, for: peer, replacing: nil)
        var approvals = 0
        factory.onPairingRequest = { [weak factory] approval in
            precondition(!approval.isKeyChange && approval.peerID == peer)
            approvals += 1
            factory?.resolvePairing(requestID: approval.id, approved: true)
        }
        let owner = Task {
            while events.approval == nil { try await Task.sleep(for: .milliseconds(5)) }
            // A human may need longer than the ordinary handshake deadline.
            try await Task.sleep(for: .seconds(DroneLimits.handshakeTimeout + 1))
            let pending = await worker.pendingPairingRequestIDs()
            precondition(pending.contains(events.approval!.id))
            worker.resolvePairing(requestID: events.approval!.id, approved: true)
        }
        defer { owner.cancel() }
        let connection = try await factory.connect(request)
        try await owner.value
        precondition(approvals == 1)
        request.expectedIdentityFingerprint = connection.peer.identityFingerprint
        connection.close()
        await wait { events.connected.isEmpty }
        let resumed = try await factory.connect(request)
        precondition(approvals == 1, "a verified reconnect prompted again")
        resumed.close()
        await wait { events.connected.isEmpty }

        // Pair Again must ask both owners even though both sides have pins.
        let lastApproval = events.approval?.id
        let reapprove = Task {
            await wait { events.approval?.id != lastApproval && events.approval != nil }
            worker.resolvePairing(requestID: events.approval!.id, approved: true)
        }
        request.requestPairing = true
        let repaired = try await factory.connect(request)
        await reapprove.value
        precondition(approvals == 2 && repaired.peer.identityFingerprint == request.expectedIdentityFingerprint)
        repaired.close()
        await wait { events.connected.isEmpty }
        request.requestPairing = false

        // A different worker now advertises the same endpoint. Never offer
        // automatic key replacement for either a verified or incomplete record.
        let otherStorage = FleetMemoryStorage()
        let other = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: otherStorage),
            pairingStore: DronePairingStore(role: .worker, storage: otherStorage)
        )
        let otherEvents = FleetEvents()
        other.onEvent = { otherEvents.record($0) }
        other.startListening()
        defer { other.stop() }
        await wait { otherEvents.port != nil }
        request.endpoint = .hostPort(host: "127.0.0.1", port: otherEvents.port!)
        do {
            _ = try await factory.connect(request)
            fatalError("a verified connection accepted a different worker")
        } catch DroneTransportError.disconnected {}
        precondition(otherEvents.approval == nil, "a verified reconnect started a fresh approval")
        request.requestPairing = true
        do {
            _ = try await factory.connect(request)
            fatalError("Pair Again accepted a different worker")
        } catch DroneTransportError.identityMismatch {}
        request.requestPairing = false
        request.expectedIdentityFingerprint = nil
        do {
            _ = try await factory.connect(request)
            fatalError("recovery accepted a different worker")
        } catch DroneTransportError.identityMismatch {}
        let retained = try pins.pinnedKey(for: peer)?.rawRepresentation
        let original = try identity.loadOrCreate().publicKey.rawRepresentation
        precondition(retained == original && approvals == 2)
        print("Recovered interrupted pairing, reconnected after delayed approval, and rejected a different identity.")
    }

    private static func workerPreauthenticationBudget() async throws {
        let storage = FleetMemoryStorage()
        let worker = DroneLANTransport(role: .worker,
                                       identityStore: DroneIdentityStore(role: .worker, storage: storage),
                                       pairingStore: DronePairingStore(role: .worker, storage: storage))
        let events = FleetEvents()
        worker.onEvent = { events.record($0) }
        worker.startListening()
        await wait { events.port != nil }
        var unauthenticated: [NWConnection] = []
        defer {
            unauthenticated.forEach { $0.cancel() }
            worker.stop()
        }
        for _ in 0...DroneLimits.maxConnectionsPerWorker {
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: events.port!)!, using: .tcp)
            unauthenticated.append(connection)
            connection.start(queue: .global())
        }
        await wait { events.globalLimitFailures == 1 }
        precondition(DroneLimits.maxConnectionsPerWorker == 8)
    }

    private static func wait(file: StaticString = #fileID, line: UInt = #line, _ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate() {
            precondition(ContinuousClock.now < deadline, "Fleet transition timed out", file: file, line: line)
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class FleetEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var pairing: DronePairingRequest?
    var approval: DronePairingRequest? { lock.withLock { pairing } }
    private var listeningPort: UInt16?
    private var connectedIDs: Set<DroneConnectionID> = []
    private var disconnected: Set<DroneConnectionID> = []
    private var limitIDs: Set<DroneConnectionID> = []
    private var failures = 0
    private var globalLimits = 0
    private var envelopes = 0
    var port: UInt16? { lock.withLock { listeningPort } }
    var connected: Set<DroneConnectionID> { lock.withLock { connectedIDs } }
    var disconnectedIDs: Set<DroneConnectionID> { lock.withLock { disconnected } }
    var limited: Set<DroneConnectionID> { lock.withLock { limitIDs } }
    var failedCount: Int { lock.withLock { failures } }
    var globalLimitFailures: Int { lock.withLock { globalLimits } }
    var envelopeCount: Int { lock.withLock { envelopes } }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .pairingRequired(let request): pairing = request
            case .listening(let port): listeningPort = port
            case .connected(let id, _, _): connectedIDs.insert(id)
            case .disconnected(let id, _):
                connectedIDs.remove(id)
                disconnected.insert(id)
            case .envelope: envelopes += 1
            case .failed(let id, let failure):
                failures += 1
                if failure == .connectionLimit {
                    if let id { limitIDs.insert(id) } else { globalLimits += 1 }
                }
            default: break
            }
        }
    }
}

private final class FleetMemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class StalledSocketBag: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [NWConnection] = []
    func append(_ connection: NWConnection) { lock.withLock { sockets.append(connection) } }
    func cancelAll() {
        let items = lock.withLock { () -> [NWConnection] in
            defer { sockets.removeAll() }
            return sockets
        }
        items.forEach { $0.cancel() }
    }
}

/// Relays one loopback connection so the proof can interrupt TCP while both endpoints remain alive.
private final class LoopbackRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.blau.proof.loopback-relay")
    private let listener: NWListener
    private var sockets: [NWConnection] = []

    init(target: UInt16) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] source in
            guard let self else { source.cancel(); return }
            let destination = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: target)!, using: .tcp)
            self.sockets = [source, destination]
            source.start(queue: self.queue)
            destination.start(queue: self.queue)
            self.forward(source, to: destination)
            self.forward(destination, to: source)
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    guard let port = listener.port, port.rawValue != 0 else { return }
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: port.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func forward(_ source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] bytes, _, ended, error in
            guard let self, let bytes, !bytes.isEmpty, error == nil else { destination.cancel(); return }
            destination.send(content: bytes, completion: .contentProcessed { error in
                if ended || error != nil { destination.cancel() } else { self.forward(source, to: destination) }
            })
        }
    }

    func drop() {
        queue.sync {
            listener.cancel()
            for connection in sockets { connection.cancel() }
            sockets.removeAll()
        }
    }
}
