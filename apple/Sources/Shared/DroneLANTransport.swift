import CryptoKit
import Foundation
import Network

final class DroneLANTransport: @unchecked Sendable {
    static let serviceType = "_blau-drone._tcp"
    static let maxConcurrentRaceAttemptsPerPeer = 2
    static let defaultConnectTimeout: TimeInterval = DroneTransportDefaults.defaultConnectTimeout

    static let defaultHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)

    private let role: DroneRole
    private let identityStore: DroneIdentityStore
    private let pairingStore: DronePairingStore
    private let connectTimeout: TimeInterval
    private let regularNetworkTimeout: TimeInterval
    private let tailscaleHintProvider: (@Sendable (String) -> DroneTailscalePathHint?)?
    private let queue = DispatchQueue(label: "app.blau.drone.transport")
    private static let tailscaleProbeQueue = DispatchQueue(
        label: "app.blau.drone.transport.tailscale-probe",
        qos: .utility
    )
    private let diagnosticsLock = NSLock()
    private var routeSnapshotsByID: [DroneConnectionID: DroneTransportRouteSnapshot] = [:]
    private var failureStagesByID: [DroneConnectionID: DroneConnectStage] = [:]
    private var failureStageOrder: [DroneConnectionID] = []
    private static let maxRecordedFailureStages = 256
    private var listener: NWListener?
    private var listenerRetry: DispatchWorkItem?
    private var listenerRetryDelay = 1
    private var connections: [DroneConnectionID: ConnectionState] = [:]
    private var recentInitiators: [Data: ContinuousClock.Instant] = [:]
    private static let maximumRememberedHandshakes = 1_024
    private var requests: [UUID: DroneConnectionID] = [:]
    private var revokedPeerIDs: Set<DronePeerID> = []
    private var cachedLocalKey: Curve25519.KeyAgreement.PrivateKey?
    private var priorLocalKey: Curve25519.KeyAgreement.PrivateKey?
    private var cachedLocalPeerID: DronePeerID?
    private var cachedPinnedControllers: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]?
    private var trustedControllers: [DroneTrustedPeerPolicy] = []
    private var consumedEnrollmentTokenIDs: Set<UUID> = []
    private let verifiedRotationLock = NSLock()
    private var verifiedRotationConnections: Set<DroneConnectionID> = []
    private var activeBonjourInstanceID: String?
    private var activeBonjourMetadata: DroneBonjourMetadata = .empty
    private var activeListeningPort: UInt16?
    private var advertisedHello: DroneHello
    private var resumeTickets = DroneResumeTickets()
    private var peerTickets: [DronePeerID: (generation: DroneConnectionID, workerPin: Data, controllerPin: Data, token: Data)] = [:]
    private var lostGenerations: [DroneConnectionID: ContinuousClock.Instant] = [:]
    private var resumedGenerations: [DroneConnectionID: DroneConnectionID] = [:]
    private var running = false

    func shouldRetainAttachments(for connection: DroneConnectionID) -> Bool {
        diagnosticsLock.withLock { (lostGenerations[connection] ?? .now) > .now }
    }

    func consumeResumedGeneration(on connection: DroneConnectionID) -> DroneConnectionID? {
        diagnosticsLock.withLock { resumedGenerations.removeValue(forKey: connection) }
    }

    var consumerReturnsCredit = false
    var acceptInbound: (@Sendable (DroneConnectionID, DroneEnvelope) -> Bool)?
    var onEvent: ((DroneTransportEvent) -> Void)?
    var onRouteUpdate: (@Sendable (DroneConnectionID, DronePeerID?, DroneTransportRouteSnapshot) -> Void)?
    var onBetterPathAvailable: (@Sendable (DroneConnectionID, DronePeerID?) -> Void)?
    var onFailureDiagnostic: (@Sendable (DroneConnectionID?, DroneTransportFailure, DroneConnectStage?) -> Void)?

    init(
        role: DroneRole,
        identityStore: DroneIdentityStore? = nil,
        pairingStore: DronePairingStore? = nil,
        advertisedHello: DroneHello = DroneLANTransport.defaultHello,
        trustedControllers: [DroneTrustedPeerPolicy] = [],
        connectTimeout: TimeInterval = DroneLANTransport.defaultConnectTimeout,
        regularNetworkTimeout: TimeInterval = DroneTransportDefaults.defaultRegularNetworkTimeout,
        tailscaleHintProvider: (@Sendable (String) -> DroneTailscalePathHint?)? = DroneTailscalePathProbe.lookupHint,
        priorLocalKey: Curve25519.KeyAgreement.PrivateKey? = nil
    ) {
        self.role = role
        self.identityStore = identityStore ?? DroneIdentityStore(role: role)
        self.pairingStore = pairingStore ?? DronePairingStore(role: role)
        self.advertisedHello = advertisedHello
        self.trustedControllers = trustedControllers
        self.connectTimeout = max(0.05, connectTimeout)
        self.regularNetworkTimeout = max(0.05, regularNetworkTimeout)
        self.tailscaleHintProvider = tailscaleHintProvider
        self.priorLocalKey = priorLocalKey
    }

    func routeSnapshot(for id: DroneConnectionID) -> DroneTransportRouteSnapshot? {
        diagnosticsLock.withLock { routeSnapshotsByID[id] }
    }

    func failureStage(for id: DroneConnectionID) -> DroneConnectStage? {
        diagnosticsLock.withLock { failureStagesByID[id] }
    }

    func consumeVerifiedKeyRotation(for id: DroneConnectionID) -> Bool {
        verifiedRotationLock.withLock {
            verifiedRotationConnections.remove(id) != nil
        }
    }

    func updateTrustedControllers(_ policies: [DroneTrustedPeerPolicy]) {
        queue.async { [weak self] in
            self?.trustedControllers = policies
            self?.cachedPinnedControllers = nil
        }
    }

    func updateBonjourMetadata(_ metadata: DroneBonjourMetadata) {
        queue.async { [weak self] in
            guard let self else { return }
            self.activeBonjourMetadata = metadata
            guard let listener = self.listener, let instanceID = self.activeBonjourInstanceID else { return }
            let effective = metadata.withBoundPort(self.activeListeningPort ?? metadata.boundPort)
            listener.service = NWListener.Service(
                name: instanceID,
                type: Self.serviceType,
                txtRecord: NWTXTRecord(effective.txtDictionary())
            )
        }
    }

    func updateAdvertisedHello(_ hello: DroneHello) {
        guard (try? hello.validate()) != nil else { return }
        queue.async { [weak self] in
            self?.advertisedHello = hello
        }
    }

    deinit {
        listener?.cancel()
        for state in connections.values {
            state.peerToPeerFallback?.cancel()
            state.connectDeadline?.cancel()
            state.handshakeDeadline?.cancel()
            state.heartbeat?.cancel()
            state.connection.cancel()
        }
    }

    func startListening(
        port: UInt16 = 0,
        fallbackToEphemeralPort: Bool = false,
        bonjourInstanceID: String? = nil,
        bonjourMetadata: DroneBonjourMetadata = .empty
    ) {
        queue.async(execute: DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.role == .worker else {
                self.emit(.failed(id: nil, failure: .invalidRole))
                return
            }
            if let bonjourInstanceID, !Self.isValidBonjourInstance(bonjourInstanceID) {
                self.emit(.failed(id: nil, failure: .invalidBonjourInstance))
                return
            }
            self.stopLocked()
            self.running = true
            let shouldFallbackOnConflict = fallbackToEphemeralPort
                || port == DroneTransportDefaults.defaultListenPort
            self.startListenerLocked(
                port: port,
                fallbackToEphemeralPort: shouldFallbackOnConflict,
                bonjourInstanceID: bonjourInstanceID,
                bonjourMetadata: bonjourMetadata
            )
        })
    }

    private enum OutboundMode: Sendable {
        case connect
        case pair
        case autoEnroll(Data)

        var allowsUnpinnedPeer: Bool {
            switch self {
            case .connect: false
            case .pair, .autoEnroll: true
            }
        }
    }

    func connect(
        peerID: DronePeerID, host: String, port: UInt16,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil,
        raceToken: UUID? = nil,
        allowsUpgradeOfReadyConnection: Bool = false
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port)),
            mode: .connect,
            hello: hello,
            raceToken: raceToken,
            allowsUpgradeOfReadyConnection: allowsUpgradeOfReadyConnection
        )
    }

    func connect(
        peerID: DronePeerID, serviceName: String, type: String, domain: String,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil,
        raceToken: UUID? = nil,
        allowsUpgradeOfReadyConnection: Bool = false
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .service(name: serviceName, type: type, domain: domain, interface: nil),
            mode: .connect,
            hello: hello,
            raceToken: raceToken,
            allowsUpgradeOfReadyConnection: allowsUpgradeOfReadyConnection
        )
    }

    func pair(
        peerID: DronePeerID, host: String, port: UInt16,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port)),
            mode: .pair,
            hello: hello
        )
    }

    func pair(
        peerID: DronePeerID, serviceName: String, type: String, domain: String,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .service(name: serviceName, type: type, domain: domain, interface: nil),
            mode: .pair,
            hello: hello
        )
    }

    func autoEnroll(
        peerID: DronePeerID, host: String, port: UInt16,
        enrollmentKey: Data,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port)),
            mode: .autoEnroll(enrollmentKey),
            hello: hello
        )
    }

    func autoEnroll(
        peerID: DronePeerID, serviceName: String, type: String, domain: String,
        enrollmentKey: Data,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .service(name: serviceName, type: type, domain: domain, interface: nil),
            mode: .autoEnroll(enrollmentKey),
            hello: hello
        )
    }

    /// Local lifecycle query used to retire owner approval prompts after a
    /// handshake closes. Never exposes pins, keys, or remote execution payloads.
    func pendingPairingRequestIDs() async -> Set<UUID> {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: Set(requests.keys))
            }
        }
    }

    func resolvePairing(requestID: UUID, approved: Bool) {
        queue.async { [weak self] in
            guard let self, let id = self.requests.removeValue(forKey: requestID),
                  let state = self.connections[id], !state.closed
            else {
                self?.emit(.failed(id: nil, failure: .pairingNotFound))
                return
            }
            guard approved else {
                self.close(state, failure: nil)
                return
            }
            do {
                switch state.phase {
                case .awaitingControllerApproval(let localKey, let candidate, let existingPin):
                    guard let peerID = state.peerID else { throw DroneTransportFailure.peerNotPaired }
                    try self.pairingStore.approve(
                        candidate.publicKey,
                        for: peerID,
                        replacing: existingPin
                    )
                    self.revokedPeerIDs.remove(peerID)
                    self.cachedPinnedControllers = nil
                    try self.startNoise(state, localKey: localKey, workerKey: candidate.publicKey)
                case .awaitingWorkerApproval(let localKey, let request, let candidate, let pendingNoise):
                    // The worker may have approved an earlier attempt before Pilot disconnected.
                    // Never overwrite a different controller key during recovery.
                    if let pin = try self.pairingStore.pinnedKey(for: request.peerID) {
                        guard pin.rawRepresentation == candidate.publicKey.rawRepresentation else {
                            throw DronePairingError.pinChanged
                        }
                    } else {
                        try self.pairingStore.approve(candidate.publicKey, for: request.peerID, replacing: nil)
                    }
                    self.revokedPeerIDs.remove(request.peerID)
                    self.cachedPinnedControllers = nil
                    state.peerID = request.peerID
                    if let pendingNoise {
                        try self.acceptWorkerNoise(
                            pendingNoise,
                            state: state,
                            localKey: localKey,
                            pinnedControllers: [(request.peerID, candidate.publicKey)]
                        )
                    } else {
                        state.phase = .awaitingWorkerNoise
                    }
                default:
                    throw DroneTransportFailure.pairingNotFound
                }
            } catch {
                self.close(state, failure: .storage)
            }
        }
    }

    func send(_ envelope: DroneEnvelope, on id: DroneConnectionID) {
        queue.async { [weak self] in
            guard let self, let state = self.connections[id], !state.closed else { return }
            self.submit(DroneSendReservation(envelope), state: state)
        }
    }

    func sendWhenWritable(_ envelope: DroneEnvelope, on id: DroneConnectionID) async throws {
        let pending = DroneSendReservation(envelope)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.observe(continuation)
                queue.async { [self] in
                    guard !pending.isComplete else { return }
                    guard let state = connections[id], case .ready = state.phase, !state.endingSession else {
                        pending.finish(.failure(DroneProtocolError.disconnected))
                        return
                    }
                    submit(pending, state: state)
                }
            }
        } onCancel: {
            pending.finish(.failure(CancellationError()))
            self.queue.async { [self] in if let state = connections[id] { drainWaitingSends(state) } }
        }
    }

    func consumed(_ envelope: DroneEnvelope, on id: DroneConnectionID) {
        guard let charge = envelope.creditCharge else { return }
        queue.async { [self] in
            guard let state = connections[id], state.usesCredits else { return }
            returnCredit(charge.stream, bytes: charge.bytes, state: state)
        }
    }

    private func returnCredit(_ stream: UUID, bytes: Int, state: ConnectionState) {
        guard state.inboundCredits.release(stream: stream, bytes: bytes) else { return }
        sendLocked(DroneEnvelope(kind: .windowUpdate, requestID: stream, body: .windowUpdate(bytes)), state: state)
    }

    private func submit(_ reservation: DroneSendReservation, state: ConnectionState) {
        guard let charge = reservation.envelope.creditCharge else {
            sendLocked(reservation.envelope, state: state)
            reservation.finish(.success(()))
            return
        }
        guard state.waitingSends.count < 256, charge.bytes <= DroneMuxScheduler.maximumBufferedBytes - state.queuedSendBytes else {
            reservation.finish(.failure(DroneProtocolError.resourceLimit))
            return
        }
        state.waitingSends.append(reservation)
        state.queuedSendBytes += charge.bytes
        drainWaitingSends(state)
    }

    private func drainWaitingSends(_ state: ConnectionState) {
        var waiting: [DroneSendReservation] = []
        var blocked: Set<UUID> = []
        for reservation in state.waitingSends {
            guard let charge = reservation.envelope.creditCharge else { continue }
            if reservation.isComplete { state.queuedSendBytes -= charge.bytes; continue }
            let limit = max(charge.bytes, state.sendWindow)
            guard !blocked.contains(charge.stream), state.inFlightBulkBytes <= limit - charge.bytes,
                  !state.usesCredits || state.outboundCredits.reserve(stream: charge.stream, bytes: charge.bytes) else {
                blocked.insert(charge.stream)
                waiting.append(reservation)
                continue
            }
            state.queuedSendBytes -= charge.bytes
            state.inFlightBulkBytes += charge.bytes
            if state.drainStarted == nil { state.drainStarted = .now }
            sendLocked(reservation.envelope, state: state, onDrained: { [weak self, weak state] in
                guard let self, let state, !state.closed else { return }
                state.inFlightBulkBytes -= charge.bytes
                if let start = state.drainStarted {
                    let interval = start.duration(to: .now).components
                    let seconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
                    let rate = Double(charge.bytes) / max(0.0001, seconds)
                    state.drainRate = state.drainRate.map { $0 * 0.8 + rate * 0.2 } ?? rate
                    let rtt = max(1, min(1_000, state.lastRTTMilliseconds ?? 5))
                    state.sendWindow = Int(max(524_288, min(8_388_608, (state.drainRate ?? rate) * rtt / 500)))
                }
                state.drainStarted = state.inFlightBulkBytes > 0 ? .now : nil
                self.drainWaitingSends(state)
            })
            reservation.finish(.success(()))
        }
        state.waitingSends = waiting
    }

    private func sendLocked(_ envelope: DroneEnvelope, state: ConnectionState, onDrained: (@Sendable () -> Void)? = nil) {
        guard case .ready = state.phase, let processor = state.channel, state.pendingSeals < 256 else {
            close(state, failure: .protocolViolation)
            return
        }
        state.pendingSeals += 1
        processor.enqueue(envelope) { [weak self, weak state] result, final, drained in
            guard let self, let state, !state.closed else { return }
            if final { state.pendingSeals -= 1 }
            switch result {
            case .success(let record): self.sendRecord(record, state: state, tracksProgress: envelope.kind != .heartbeat, drained: { drained(); if final { onDrained?() } })
            case .failure: self.close(state, failure: .protocolViolation)
            }
        }
    }

    func disconnect(_ id: DroneConnectionID) {
        queue.async { [weak self] in
            guard let self, let state = self.connections[id] else { return }
            guard state.supportsResume, let processor = state.channel else { self.close(state, failure: nil); return }
            guard !state.endingSession else { return }
            state.endingSession = true
            processor.seal(DroneEnvelope(kind: .sessionEnd)) { [weak self, weak state] result in
                guard let self, let state, !state.closed else { return }
                guard case .success(let record) = result else { self.close(state, failure: nil); return }
                self.sendRecord(record, state: state, endSession: true)
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self, weak state] in
                if let state { self?.close(state, failure: nil) }
            }

        }
    }

    func revoke(
        _ peerID: DronePeerID,
        completion: (@Sendable (Result<Void, DroneTransportFailure>) -> Void)? = nil
    ) {
        // Retain the transport until the caller receives a definitive storage result.
        queue.async { [self] in
            revokedPeerIDs.insert(peerID)
            resumeTickets.revoke(peerID)
            peerTickets.removeValue(forKey: peerID)
            cachedPinnedControllers = nil
            for state in Array(connections.values) where state.peerID == peerID {
                close(state, failure: nil)
            }
            do {
                try pairingStore.revoke(peerID)
                completion?(.success(()))
            } catch {
                if let completion {
                    completion(.failure(.storage))
                } else {
                    emit(.failed(id: nil, failure: .storage))
                }
            }
        }
    }

    func rotateIdentity() {
        queue.async { [weak self] in
            guard let self else { return }
            let previous = self.cachedLocalKey ?? (try? self.identityStore.loadOrCreate())
            for state in Array(self.connections.values) {
                self.close(state, failure: nil)
            }
            self.cachedLocalKey = nil
            self.cachedLocalPeerID = nil
            do {
                self.cachedLocalKey = try self.identityStore.rotate()
                self.priorLocalKey = previous
            } catch {
                self.emit(.failed(id: nil, failure: .storage))
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func begin(
        id: DroneConnectionID,
        peerID: DronePeerID,
        endpoint: NWEndpoint,
        mode: OutboundMode,
        hello: DroneHello?,
        raceToken: UUID? = nil,
        allowsUpgradeOfReadyConnection: Bool = false
    ) {
        queue.async { [weak self] in
            guard let self, self.role == .controller else {
                self?.emit(.failed(id: id, failure: .invalidRole))
                return
            }
            guard mode.allowsUnpinnedPeer || !self.revokedPeerIDs.contains(peerID) else {
                self.emit(.failed(id: id, failure: .peerRevoked))
                return
            }
            // Only pinned `.connect` attempts may participate in speculative racing or
            // make-before-break upgrade probing. Interactive `.pair` / `.autoEnroll` never race.
            let effectiveRaceToken: UUID? = if case .connect = mode { raceToken } else { nil }
            let effectiveUpgrade: Bool = if case .connect = mode { allowsUpgradeOfReadyConnection } else { false }
            let distinctPeers = Set(self.connections.values.compactMap { $0.closed ? nil : $0.peerID })
            guard distinctPeers.contains(peerID) || distinctPeers.count < DroneLimits.maxPairedWorkers else {
                self.emit(.failed(id: id, failure: .connectionLimit))
                return
            }
            let samePeer = self.connections.values.filter { $0.peerID == peerID && !$0.closed }
            if !samePeer.isEmpty {
                let admittedAsRace = effectiveRaceToken != nil
                    && samePeer.count < Self.maxConcurrentRaceAttemptsPerPeer
                    && samePeer.allSatisfy { state in
                        if case .ready = state.phase { return false }
                        return state.raceToken == effectiveRaceToken
                    }
                let admittedAsUpgrade = effectiveUpgrade
                    && samePeer.count == 1
                    && {
                        if case .ready = samePeer[0].phase { return true }
                        return false
                    }()
                guard admittedAsRace || admittedAsUpgrade else {
                    self.emit(.failed(id: id, failure: .connectionLimit))
                    return
                }
            }
            do {
                let localKey = try self.identityStore.loadOrCreate()
                let existingPin = try self.pairingStore.pinnedKey(for: peerID)
                guard mode.allowsUnpinnedPeer || existingPin != nil else { throw DroneTransportFailure.peerNotPaired }
                let connection = NWConnection(
                    to: endpoint,
                    using: Self.makeTCPParameters(
                        peerToPeer: false,
                        connectTimeout: self.connectTimeout,
                        allowLocalEndpointReuse: false
                    )
                )
                let initialStage = Self.initialConnectStage(for: endpoint)
                let state = ConnectionState(
                    id: id,
                    endpoint: endpoint,
                    raceToken: effectiveRaceToken,
                    allowsUpgradeOfReadyConnection: effectiveUpgrade,
                    connection: connection,
                    phase: .connecting,
                    peerID: peerID,
                    connectStage: initialStage,
                    offeredHello: hello ?? self.advertisedHello
                )
                self.connections[state.id] = state
                self.emit(.connecting(id: state.id, peerID: peerID))
                let fallbackEndpoint: NWEndpoint? = Self.allowsPeerToPeerFallback(for: endpoint) ? endpoint : nil
                self.configure(state, fallback: fallbackEndpoint) {
                    switch mode {
                    case .pair:
                        let announcement = try DronePairingAnnouncement.make(
                            localKey: localKey,
                            senderID: self.loadLocalPeerIDLocked()
                        )
                        state.phase = .awaitingControllerPairing(
                            localKey: localKey,
                            existingPin: existingPin
                        )
                        self.sendRecord(try announcement.encode(), state: state)
                    case .autoEnroll(let enrollmentKey):
                        let localPeerID = try self.loadLocalPeerIDLocked()
                        let nonce = DronePairingAnnouncement.randomBytes(NoiseIK.keyLength)
                        let proof = try DroneFleetEnrollment.initProof(
                            enrollmentKey: enrollmentKey,
                            controllerNonce: nonce,
                            controllerPublicKey: localKey.publicKey.rawRepresentation,
                            controllerID: localPeerID
                        )
                        let announcement = DronePairingAnnouncement(
                            publicKey: localKey.publicKey,
                            nonce: nonce,
                            senderID: localPeerID,
                            enrollmentProof: proof
                        )
                        state.phase = .awaitingControllerAutoEnroll(
                            localKey: localKey,
                            localPeerID: localPeerID,
                            localNonce: nonce,
                            enrollmentKey: enrollmentKey,
                            existingPin: existingPin
                        )
                        self.sendRecord(try announcement.encode(), state: state)
                    case .connect:
                        guard let existingPin else { throw DroneTransportFailure.peerNotPaired }
                        try self.startNoise(state, localKey: localKey, workerKey: existingPin)
                    }
                }
            } catch let failure as DroneTransportFailure {
                self.emit(.failed(id: id, failure: failure))
            } catch {
                self.emit(.failed(id: id, failure: .storage))
            }
        }
    }

    private func adopt(_ connection: NWConnection) {
        guard running else {
            connection.cancel()
            return
        }
        let pending = connections.values.count { $0.channel == nil }
        guard pending < DroneLimits.maxConnectionsPerWorker else {
            connection.cancel()
            emit(.failed(id: nil, failure: .connectionLimit))
            return
        }
        let state = ConnectionState(
            id: DroneConnectionID(),
            connection: connection,
            phase: .awaitingWorkerNoise,
            peerID: nil,
            connectStage: .noiseHandshake
        )
        connections[state.id] = state
        configure(state) { }
    }

    /// Peer-to-peer Wi-Fi (AWDL) makes the radio leave the regular network's channel
    /// again and again, which slows everything on this Mac down. It is restricted
    /// strictly to Bonjour `.service` endpoints and skipped on immediate `ECONNREFUSED`.
    private func configure(
        _ state: ConnectionState, fallback: NWEndpoint? = nil, ready: @escaping @Sendable () throws -> Void
    ) {
        if case .connecting = state.phase, state.connectDeadline == nil {
            let deadline = DispatchWorkItem { [weak self, weak state] in
                guard let self, let state, !state.closed else { return }
                guard case .connecting = state.phase else { return }
                self.close(state, failure: .timedOut, stage: state.connectStage)
            }
            state.connectDeadline = deadline
            queue.asyncAfter(deadline: .now() + connectTimeout, execute: deadline)
        }
        if let fallback, Self.allowsPeerToPeerFallback(for: fallback) {
            let work = DispatchWorkItem { [weak self, weak state] in
                guard let self, let state, !state.closed, state.peerToPeerFallback != nil else { return }
                state.peerToPeerFallback = nil
                state.usedPeerToPeer = true
                state.connection.stateUpdateHandler = nil
                state.viabilityDeadline?.cancel()
                state.connection.viabilityUpdateHandler = nil
                state.connection.pathUpdateHandler = nil
                state.connection.betterPathUpdateHandler = nil
                state.connection.cancel()
                state.connection = NWConnection(
                    to: fallback,
                    using: Self.makeTCPParameters(
                        peerToPeer: true,
                        connectTimeout: self.connectTimeout,
                        allowLocalEndpointReuse: false
                    )
                )
                self.configure(state, fallback: nil, ready: ready)
            }
            state.peerToPeerFallback = work
            queue.asyncAfter(deadline: .now() + regularNetworkTimeout, execute: work)
        }
        state.connection.stateUpdateHandler = { [weak self, weak state] update in
            guard let self, let state, !state.closed else { return }
            switch update {
            case .waiting(let error):
                self.handleWaiting(error, state: state)
            case .ready:
                state.peerToPeerFallback?.cancel()
                state.peerToPeerFallback = nil
                state.connectDeadline?.cancel()
                state.connectDeadline = nil
                state.connectStage = .noiseHandshake
                self.installPathHandlersLocked(for: state)
                do {
                    try ready()
                    self.scheduleHandshakeDeadline(state)
                    self.receivePrefix(state)
                } catch let failure as DroneTransportFailure {
                    self.close(state, failure: failure, stage: .noiseHandshake)
                } catch {
                    self.close(state, failure: .authentication, stage: .noiseHandshake)
                }
            case .failed(let error):
                let stage = self.failureStageForCurrentPhase(state, error: error)
                if Self.shouldSkipPeerToPeerFallback(for: error) {
                    state.peerToPeerFallback?.cancel()
                    state.peerToPeerFallback = nil
                    self.close(state, failure: .disconnected, stage: stage ?? .tcpConnect)
                    return
                }
                if let next = state.peerToPeerFallback { return next.perform() }
                let failure: DroneTransportFailure = Self.isTimeoutError(error) ? .timedOut : .disconnected
                self.close(state, failure: failure, stage: stage)
            case .cancelled:
                self.close(state, failure: nil)
            default:
                break
            }
        }
        state.connection.start(queue: queue)
    }

    private func startNoise(
        _ state: ConnectionState,
        localKey: Curve25519.KeyAgreement.PrivateKey,
        workerKey: Curve25519.KeyAgreement.PublicKey
    ) throws {
        var offer = state.offeredHello
        if offer.capabilities.contains(DroneProtocol.sessionResumeCapability), let peer = state.peerID,
           let ticket = peerTickets[peer], ticket.workerPin == workerKey.rawRepresentation,
           ticket.controllerPin == localKey.publicKey.rawRepresentation {
            offer.resumeToken = ticket.token
        }
        let started = try DroneHandshake.start(
            localKey: localKey,
            pinnedWorkerKey: workerKey,
            hello: offer
        )
        state.phase = .awaitingNoiseResponse(started.pending)
        sendRecord(started.message, state: state)
    }

    static let receiveBatchBytes = 262_144

    private func receiveBatch(_ state: ConnectionState) {
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveBatchBytes) {
            [weak self, weak state] content, _, complete, error in
            guard let self, let state, !state.closed else { return }
            do {
                let records = try content.map { try state.decoder.append($0).get() } ?? []
                self.openRecords(records, state: state, atEOF: complete || error != nil || content == nil)
            } catch let failure as DroneTransportFailure {
                self.close(state, failure: failure)
            } catch {
                self.close(state, failure: .protocolViolation)
            }
        }
    }

    private func openRecords(_ records: [Data], state: ConnectionState, atEOF: Bool) {
        guard let processor = state.channel, let peerID = state.peerID else {
            close(state, failure: .authentication)
            return
        }
        processor.open(records) { [weak self, weak state] result in
            guard let self, let state, !state.closed else { return }
            switch result {
            case .failure:
                self.close(state, failure: .protocolViolation)
            case .success(let envelopes):
                if !envelopes.isEmpty {
                    state.lastInboundRecord = .now
                    state.lastValidRecord = state.lastInboundRecord
                }
                state.heldInbound = envelopes[...]
                state.heldEOF = atEOF
                self.drainInbound(state, peerID: peerID)
            }
        }
    }

    func resumeReads(_ id: DroneConnectionID) {
        queue.async { [weak self] in
            guard let self, let state = self.connections[id], !state.heldInbound.isEmpty, let peer = state.peerID else { return }
            self.drainInbound(state, peerID: peer)
        }
    }

    private func drainInbound(_ state: ConnectionState, peerID: DronePeerID) {
        while let envelope = state.heldInbound.first {
            if envelope.kind == .sessionEnd {
                self.close(state, failure: state.supportsResume ? nil : .protocolViolation)
                return
            }
            if envelope.kind == .heartbeat, let id = envelope.requestID {
                guard state.supportsEcho else {
                    self.close(state, failure: .protocolViolation)
                    return
                }
                if self.role == .worker {
                    self.sendLocked(DroneEnvelope(kind: .heartbeat, requestID: id), state: state)
                } else if let echo = state.pendingEcho, echo.id == id {
                    let duration = echo.sent.duration(to: .now).components
                    let sample = Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
                    state.lastRTTMilliseconds = state.lastRTTMilliseconds.map { $0 * 0.8 + sample * 0.2 } ?? sample
                    state.pendingEcho = nil
                    if let snapshot = self.routeSnapshot(for: state.id) { self.publishRouteSnapshotLocked(snapshot, for: state) }
                }
                state.heldInbound = state.heldInbound.dropFirst()
                continue
            }
            if case .windowUpdate(let bytes) = envelope.body {
                guard state.usesCredits, let id = envelope.requestID, state.outboundCredits.release(stream: id, bytes: bytes) else {
                    close(state, failure: .protocolViolation)
                    return
                }
                drainWaitingSends(state)
                state.heldInbound = state.heldInbound.dropFirst()
                continue
            }
            let charge = state.usesCredits ? envelope.creditCharge : nil
            if let charge, !state.inboundCredits.hasSpace(stream: charge.stream, bytes: charge.bytes) {
                close(state, failure: .protocolViolation)
                return
            }
            if let acceptInbound {
                guard acceptInbound(state.id, envelope) else { return }
            } else {
                emit(.envelope(id: state.id, peerID: peerID, envelope: envelope))
            }
            if let charge {
                _ = state.inboundCredits.reserve(stream: charge.stream, bytes: charge.bytes)
                if !consumerReturnsCredit { returnCredit(charge.stream, bytes: charge.bytes, state: state) }
            }
            state.heldInbound = state.heldInbound.dropFirst()
        }
        if state.heldEOF { close(state, failure: .disconnected) } else { receiveBatch(state) }
    }

    private func receivePrefix(_ state: ConnectionState) {
        guard !state.closed else { return }
        if case .ready = state.phase {
            receiveBatch(state)
            return
        }
        state.connection.receive(
            minimumIncompleteLength: DroneWire.headerSize,
            maximumLength: DroneWire.headerSize
        ) { [weak self, weak state] content, _, _, error in
            guard let self, let state, !state.closed else { return }
            if error != nil {
                self.close(state, failure: .disconnected)
                return
            }
            guard let content, content.count == DroneWire.headerSize else {
                self.close(state, failure: .disconnected)
                return
            }
            do {
                let length = try DroneWire.payloadLength(content)
                let maximumLength: Int
                if case .ready = state.phase {
                    maximumLength = DroneLimits.maxFrameBytes
                } else {
                    maximumLength = DroneLimits.maxHandshakeBytes
                }
                guard length <= maximumLength else { throw DroneProtocolError.messageTooLarge }
                self.receivePayload(state, length: length)
            } catch {
                self.close(state, failure: .protocolViolation)
            }
        }
    }

    private func receivePayload(_ state: ConnectionState, length: Int) {
        state.connection.receive(minimumIncompleteLength: length, maximumLength: length) {
            [weak self, weak state] content, _, _, error in
            guard let self, let state, !state.closed else { return }
            if error != nil {
                self.close(state, failure: .disconnected)
                return
            }
            guard let content, content.count == length else {
                self.close(state, failure: .disconnected)
                return
            }
            if case .ready = state.phase {
                self.openRecords([content], state: state, atEOF: false)
                return
            }
            do {
                try self.handle(content, state: state)
                self.receivePrefix(state)
            } catch let failure as DroneTransportFailure {
                self.close(state, failure: failure)
            } catch {
                self.close(state, failure: .protocolViolation)
            }
        }
    }

    private func handle(_ record: Data, state: ConnectionState) throws {
        switch state.phase {
        case .awaitingControllerPairing(let localKey, let existingPin):
            let candidate = try DronePairingAnnouncement.decode(record)
            guard let peerID = state.peerID else { throw DroneTransportFailure.peerNotPaired }
            let request = try candidate.request(
                localKey: localKey,
                peerID: peerID,
                existingPin: existingPin,
                id: state.id.rawValue
            )
            state.phase = .awaitingControllerApproval(
                localKey: localKey,
                candidate: candidate,
                existingPin: existingPin
            )
            requestApproval(request, state: state)

        case .awaitingControllerApproval:
            throw DroneTransportFailure.authentication

        case .awaitingControllerAutoEnroll(
            let localKey, let localPeerID, let localNonce, let enrollmentKey, let existingPin
        ):
            let candidate = try DronePairingAnnouncement.decode(record)
            guard let peerID = state.peerID,
                  let responseProof = candidate.enrollmentProof,
                  candidate.publicKey.rawRepresentation != localKey.publicKey.rawRepresentation,
                  DroneFleetEnrollment.verifyResponseProof(
                      responseProof,
                      enrollmentKey: enrollmentKey,
                      controllerNonce: localNonce,
                      workerNonce: candidate.nonce,
                      controllerPublicKey: localKey.publicKey.rawRepresentation,
                      workerPublicKey: candidate.publicKey.rawRepresentation,
                      controllerID: localPeerID,
                      workerID: candidate.senderID
                  )
            else { throw DroneTransportFailure.authentication }
            if let existingPin {
                if existingPin.rawRepresentation != candidate.publicKey.rawRepresentation {
                    guard let rotationProof = candidate.rotationProof,
                          DroneFleetEnrollment.verifyRotationProof(
                              rotationProof,
                              controllerStaticKey: localKey,
                              priorWorkerPublicKey: existingPin,
                              controllerNonce: localNonce,
                              workerNonce: candidate.nonce,
                              newWorkerPublicKey: candidate.publicKey.rawRepresentation,
                              controllerID: localPeerID,
                              workerID: candidate.senderID
                          )
                    else { throw DroneTransportFailure.identityMismatch }
                    try self.pairingStore.approve(
                        candidate.publicKey,
                        for: peerID,
                        replacing: existingPin
                    )
                    verifiedRotationLock.withLock { _ = verifiedRotationConnections.insert(state.id) }
                }
            } else {
                try self.pairingStore.approve(
                    candidate.publicKey,
                    for: peerID,
                    replacing: nil
                )
            }
            self.revokedPeerIDs.remove(peerID)
            self.cachedPinnedControllers = nil
            try self.startNoise(state, localKey: localKey, workerKey: candidate.publicKey)

        case .awaitingNoiseResponse(let pending):
            let received = try pending.receive(record)
            if state.offeredHello.capabilities.contains(DroneProtocol.sessionResumeCapability),
               let token = received.peerHello.resumeToken, let peer = state.peerID,
               let pin = try pairingStore.pinnedKey(for: peer) {
                peerTickets[peer] = (state.id, pin.rawRepresentation, try loadLocalKeyLocked().publicKey.rawRepresentation, token)
            }
            state.channel = DroneRecordProcessor(received.channel, lifecycle: queue)
            state.phase = .ready
            didAuthenticate(state, hello: received.peerHello)

        case .awaitingWorkerNoise:
            if let announcement = try? DronePairingAnnouncement.decode(record) {
                guard !state.requestedApproval, !state.handledPairingAnnouncement else {
                    throw DroneTransportFailure.protocolViolation
                }
                state.handledPairingAnnouncement = true
                try beginWorkerPairing(announcement, state: state)
            } else {
                try acceptWorkerNoise(record, state: state, localKey: nil, pinnedControllers: nil)
            }

        case .awaitingWorkerApproval(_, _, _, let pendingNoise):
            guard pendingNoise == nil, record.count <= DroneLimits.maxHandshakeBytes else {
                throw DroneTransportFailure.authentication
            }
            if case .awaitingWorkerApproval(let localKey, let request, let candidate, _) = state.phase {
                state.phase = .awaitingWorkerApproval(
                    localKey: localKey,
                    request: request,
                    candidate: candidate,
                    pendingNoise: record
                )
            }

        case .ready, .connecting:
            throw DroneTransportFailure.authentication
        }
    }

    private func didAuthenticate(_ state: ConnectionState, hello: DroneHello) {
        state.connectDeadline?.cancel()
        state.connectDeadline = nil
        state.handshakeDeadline?.cancel()
        state.handshakeDeadline = nil
        state.lastValidRecord = .now
        state.supportsResume = (role == .controller ? state.offeredHello : advertisedHello).capabilities.contains(DroneProtocol.sessionResumeCapability)
            && hello.capabilities.contains(DroneProtocol.sessionResumeCapability)
        state.usesCredits = state.offeredHello.capabilities.contains("flow.v1") && hello.capabilities.contains("flow.v1")
        if role == .worker { state.usesCredits = advertisedHello.capabilities.contains("flow.v1") && hello.capabilities.contains("flow.v1") }
        state.supportsEcho = advertisedHello.capabilities.contains(DroneProtocol.keepaliveCapability)
            && hello.capabilities.contains(DroneProtocol.keepaliveCapability)
        if let raceToken = state.raceToken, let peerID = state.peerID {
            let losingSiblings = connections.values.filter {
                $0.id != state.id && !$0.closed && $0.peerID == peerID && $0.raceToken == raceToken
            }
            for loser in losingSiblings {
                close(loser, failure: nil, stage: nil)
            }
        }
        if routeSnapshot(for: state.id) == nil, let currentPath = state.connection.currentPath {
            captureRouteSnapshotLocked(from: currentPath, for: state)
        }
        state.startHeartbeat(on: queue, controller: role == .controller) { [weak self, weak state] envelope in
            guard let self, let state else { return }
            if let envelope { self.sendLocked(envelope, state: state) } else { self.close(state, failure: .disconnected) }
        }
        guard let peerID = state.peerID else { return }
        var publicHello = hello
        publicHello.resumeToken = nil
        emit(.connected(id: state.id, peerID: peerID, hello: publicHello))
    }

    private func scheduleHandshakeDeadline(_ state: ConnectionState) {
        state.handshakeDeadline?.cancel()
        let awaitingApproval = state.requestedApproval
        let deadline = DispatchWorkItem { [weak self, weak state] in
            guard let self, let state, !state.closed else { return }
            if case .ready = state.phase { return }
            self.close(state, failure: awaitingApproval ? .pairingNotFound : .timedOut, stage: .noiseHandshake)
        }
        state.handshakeDeadline = deadline
        let timeout = awaitingApproval ? DroneLimits.pairingApprovalTimeout : DroneLimits.handshakeTimeout
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

}

private extension DroneLANTransport {
    private func sendRecord(_ record: Data, state: ConnectionState, tracksProgress: Bool = false, endSession: Bool = false, drained: (@Sendable () -> Void)? = nil) {
        guard !record.isEmpty, record.count <= DroneLimits.maxFrameBytes else {
            close(state, failure: .protocolViolation)
            return
        }
        var length = UInt32(record.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        let completion = NWConnection.SendCompletion.contentProcessed { [weak self, weak state] error in
            guard let self, let state, !state.closed else { return }
            if endSession {
                self.close(state, failure: nil)
            } else if error != nil {
                self.close(state, failure: .disconnected)
            } else {
                if tracksProgress { state.lastValidRecord = .now }
                drained?()
            }
        }
        state.connection.batch {
            state.connection.send(content: header, completion: .idempotent)
            state.connection.send(content: record, completion: completion)
        }
    }

    private func close(
        _ state: ConnectionState,
        failure: DroneTransportFailure?,
        stage explicitStage: DroneConnectStage? = nil
    ) {
        guard !state.closed else { return }
        let phaseAtClose = state.phase
        let lost = failure == .disconnected || failure == .timedOut
        resumeTickets.end(state.id, lost: lost && state.supportsResume)
        _ = diagnosticsLock.withLock { resumedGenerations.removeValue(forKey: state.id) }
        if lost && state.supportsResume {
            let id = state.id
            diagnosticsLock.withLock { lostGenerations[id] = .now + .seconds(60) }
            queue.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self else { return }
                self.resumeTickets.prune()
                _ = self.diagnosticsLock.withLock { self.lostGenerations.removeValue(forKey: id) }
            }
        } else if let peer = state.peerID, peerTickets[peer]?.generation == state.id {
            peerTickets.removeValue(forKey: peer)
        }
        for request in state.waitingSends { request.finish(.failure(DroneProtocolError.disconnected)) }
        state.waitingSends.removeAll()
        state.closed = true
        state.channel = nil
        state.peerToPeerFallback?.cancel()
        state.peerToPeerFallback = nil
        state.connectDeadline?.cancel()
        state.connectDeadline = nil
        state.handshakeDeadline?.cancel()
        state.heartbeat?.cancel()
        verifiedRotationLock.withLock { _ = verifiedRotationConnections.remove(state.id) }
        connections.removeValue(forKey: state.id)
        requests = requests.filter { $0.value != state.id }
        diagnosticsLock.withLock {
            _ = routeSnapshotsByID.removeValue(forKey: state.id)
        }
        state.connection.stateUpdateHandler = nil
        state.viabilityDeadline?.cancel()
        state.connection.viabilityUpdateHandler = nil
        state.connection.pathUpdateHandler = nil
        state.connection.betterPathUpdateHandler = nil
        state.connection.cancel()
        if let failure {
            let effectiveStage: DroneConnectStage?
            if let explicitStage {
                effectiveStage = explicitStage
            } else {
                switch phaseAtClose {
                case .connecting: effectiveStage = state.connectStage
                case .ready: effectiveStage = nil
                default: effectiveStage = .noiseHandshake
                }
            }
            if let effectiveStage {
                recordFailureStage(effectiveStage, for: state.id)
            }
            onFailureDiagnostic?(state.id, failure, effectiveStage)
            emit(.failed(id: state.id, failure: failure))
        }
        emit(.disconnected(id: state.id, peerID: state.peerID))
    }

    private func recordFailureStage(_ stage: DroneConnectStage, for id: DroneConnectionID) {
        diagnosticsLock.withLock {
            if failureStagesByID[id] == nil {
                failureStageOrder.append(id)
                while failureStageOrder.count > Self.maxRecordedFailureStages {
                    let evicted = failureStageOrder.removeFirst()
                    failureStagesByID.removeValue(forKey: evicted)
                }
            }
            failureStagesByID[id] = stage
        }
    }

    private func stopLocked() {
        running = false
        resumeTickets = DroneResumeTickets()
        peerTickets.removeAll()
        listenerRetry?.cancel()
        listenerRetry = nil
        listenerRetryDelay = 1
        activeBonjourInstanceID = nil
        activeListeningPort = nil
        listener?.cancel()
        listener = nil
        for state in Array(connections.values) {
            close(state, failure: nil)
        }
    }

    private func emit(_ event: DroneTransportEvent) {
        onEvent?(event)
    }
}

private extension DroneLANTransport {
    func beginWorkerPairing(
        _ candidate: DronePairingAnnouncement,
        state: ConnectionState
    ) throws {
        let localKey = try loadLocalKeyLocked()
        let localPeerID = try loadLocalPeerIDLocked()
        guard candidate.publicKey.rawRepresentation != localKey.publicKey.rawRepresentation else {
            throw DronePairingError.selfPairing
        }
        let trustedPolicy = trustedControllers.first { policy in
            policy.controllerID == candidate.senderID
                && DroneFleetEnrollment.constantTimeEqual(
                    policy.publicKey.rawRepresentation,
                    candidate.publicKey.rawRepresentation
                )
        }
        if let initProof = candidate.enrollmentProof {
            guard let trustedPolicy,
                  !revokedPeerIDs.contains(candidate.senderID),
                  let enrollmentKey = trustedPolicy.enrollmentKey,
                  trustedPolicy.enrollmentExpiresAt.map({ Date() < $0 }) ?? true,
                  trustedPolicy.enrollmentTokenID.map({ !consumedEnrollmentTokenIDs.contains($0) }) ?? true,
                  DroneFleetEnrollment.verifyInitProof(
                      initProof,
                      enrollmentKey: enrollmentKey,
                      controllerNonce: candidate.nonce,
                      controllerPublicKey: candidate.publicKey.rawRepresentation,
                      controllerID: candidate.senderID
                  )
            else { throw DroneTransportFailure.authentication }
            try pinTrustedControllerLocked(candidate.publicKey, for: candidate.senderID)
            if let tokenID = trustedPolicy.enrollmentTokenID {
                consumedEnrollmentTokenIDs.insert(tokenID)
            }
            let workerNonce = DronePairingAnnouncement.randomBytes(NoiseIK.keyLength)
            let responseProof = try DroneFleetEnrollment.responseProof(
                enrollmentKey: enrollmentKey,
                controllerNonce: candidate.nonce,
                workerNonce: workerNonce,
                controllerPublicKey: candidate.publicKey.rawRepresentation,
                workerPublicKey: localKey.publicKey.rawRepresentation,
                controllerID: candidate.senderID,
                workerID: localPeerID
            )
            let rotationProof: Data?
            if let priorLocalKey,
               priorLocalKey.publicKey.rawRepresentation != localKey.publicKey.rawRepresentation {
                rotationProof = try DroneFleetEnrollment.rotationProof(
                    priorWorkerStaticKey: priorLocalKey,
                    controllerPublicKey: candidate.publicKey,
                    controllerNonce: candidate.nonce,
                    workerNonce: workerNonce,
                    newWorkerPublicKey: localKey.publicKey.rawRepresentation,
                    controllerID: candidate.senderID,
                    workerID: localPeerID
                )
            } else {
                rotationProof = nil
            }
            let announcement = DronePairingAnnouncement(
                publicKey: localKey.publicKey,
                nonce: workerNonce,
                senderID: localPeerID,
                enrollmentProof: responseProof,
                rotationProof: rotationProof
            )
            state.peerID = candidate.senderID
            state.phase = .awaitingWorkerNoise
            sendRecord(try announcement.encode(), state: state)
            return
        }
        if trustedPolicy != nil, !revokedPeerIDs.contains(candidate.senderID) {
            try pinTrustedControllerLocked(candidate.publicKey, for: candidate.senderID)
            let announcement = try DronePairingAnnouncement.make(
                localKey: localKey,
                senderID: localPeerID
            )
            state.peerID = candidate.senderID
            state.phase = .awaitingWorkerNoise
            sendRecord(try announcement.encode(), state: state)
            return
        }
        let announcement = try DronePairingAnnouncement.make(
            localKey: localKey,
            senderID: localPeerID
        )
        let request = try candidate.request(
            localKey: localKey,
            peerID: candidate.senderID,
            existingPin: nil,
            id: state.id.rawValue
        )
        state.phase = .awaitingWorkerApproval(
            localKey: localKey,
            request: request,
            candidate: candidate,
            pendingNoise: nil
        )
        sendRecord(try announcement.encode(), state: state)
        requestApproval(request, state: state)
    }

    func pinTrustedControllerLocked(
        _ key: Curve25519.KeyAgreement.PublicKey,
        for peerID: DronePeerID
    ) throws {
        if let pin = try pairingStore.pinnedKey(for: peerID) {
            guard pin.rawRepresentation == key.rawRepresentation else {
                throw DronePairingError.pinChanged
            }
        } else {
            try pairingStore.approve(key, for: peerID, replacing: nil)
        }
        cachedPinnedControllers = nil
    }

    func requestApproval(_ request: DronePairingRequest, state: ConnectionState) {
        // Both owners must compare codes. Keep a single bounded deadline across
        // both confirmations, including any time spent waiting for the other Mac.
        state.requestedApproval = true
        scheduleHandshakeDeadline(state)
        requests[request.id] = state.id
        emit(.pairingRequired(request))
    }

    func acceptWorkerNoise(
        _ record: Data,
        state: ConnectionState,
        localKey suppliedLocalKey: Curve25519.KeyAgreement.PrivateKey?,
        pinnedControllers suppliedPins: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]?
    ) throws {
        guard record.count >= NoiseIK.keyLength else { throw DroneTransportFailure.authentication }
        let ephemeral = Data(record.prefix(NoiseIK.keyLength))
        let now = ContinuousClock.now
        if let until = recentInitiators[ephemeral], until > now {
            throw DroneTransportFailure.authentication
        }
        guard connections.values.count(where: { $0.channel != nil }) < DroneLimits.maxConnectionsPerWorker else {
            throw DroneTransportFailure.connectionLimit
        }
        let localKey = try suppliedLocalKey ?? loadLocalKeyLocked()
        let usedCache = suppliedPins == nil && cachedPinnedControllers != nil
        var pinnedControllers: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]
        if let suppliedPins {
            pinnedControllers = suppliedPins
        } else {
            pinnedControllers = try loadPinnedControllersLocked()
        }
        let accepted: (
            channel: DroneSecureChannel,
            response: Data,
            peerHello: DroneHello,
            controllerKey: Curve25519.KeyAgreement.PublicKey
        )
        func accept(_ controllers: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]) throws -> (
            channel: DroneSecureChannel, response: Data, peerHello: DroneHello, controllerKey: Curve25519.KeyAgreement.PublicKey
        ) {
            try DroneHandshake.accept(
                localKey: localKey, pinnedControllerKeys: controllers.map(\.1), message: record, hello: advertisedHello
            ) { matched, offer, reply in
                guard reply.capabilities.contains(DroneProtocol.sessionResumeCapability) else { return }
                guard let peer = controllers.first(where: { $0.1.rawRepresentation == matched.rawRepresentation })?.0,
                      !self.revokedPeerIDs.contains(peer) else { throw DroneTransportFailure.authentication }
                let owner = DroneResumeTickets.Owner(controller: peer, worker: try self.loadLocalPeerIDLocked(),
                                                     controllerPin: matched.rawRepresentation, workerPin: localKey.publicKey.rawRepresentation)
                let issued = try self.resumeTickets.issue(for: state.id, owner: owner, presenting: offer.resumeToken)
                reply.resumeToken = issued.secret
                if let previous = issued.previous {
                    self.diagnosticsLock.withLock { self.resumedGenerations[state.id] = previous }
                }
            }
        }
        do {
            accepted = try accept(pinnedControllers)
        } catch NoiseIK.HandshakeError.unauthorizedPeer where usedCache {
            cachedPinnedControllers = nil
            pinnedControllers = try loadPinnedControllersLocked()
            accepted = try accept(pinnedControllers)
        }
        guard let peerID = pinnedControllers.first(where: {
            $0.1.rawRepresentation == accepted.controllerKey.rawRepresentation
        })?.0 else { throw DroneTransportFailure.authentication }
        // Only authenticated handshakes may occupy the bounded replay cache.
        if recentInitiators.count >= Self.maximumRememberedHandshakes {
            recentInitiators = recentInitiators.filter { $0.value > now }
            if recentInitiators.count == Self.maximumRememberedHandshakes,
               let oldest = recentInitiators.min(by: { $0.value < $1.value })?.key {
                recentInitiators.removeValue(forKey: oldest)
            }
        }
        recentInitiators[ephemeral] = now + .seconds(120)
        state.peerID = peerID
        state.channel = DroneRecordProcessor(accepted.channel, lifecycle: queue)
        state.phase = .ready
        sendRecord(accepted.response, state: state)
        didAuthenticate(state, hello: accepted.peerHello)
    }

    func loadLocalKeyLocked() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let cachedLocalKey { return cachedLocalKey }
        let loaded = try identityStore.loadOrCreate()
        cachedLocalKey = loaded
        return loaded
    }

    func loadLocalPeerIDLocked() throws -> DronePeerID {
        if let cachedLocalPeerID { return cachedLocalPeerID }
        let loaded = try identityStore.loadOrCreatePeerID()
        cachedLocalPeerID = loaded
        return loaded
    }

    func loadPinnedControllersLocked() throws -> [(DronePeerID, Curve25519.KeyAgreement.PublicKey)] {
        if let cachedPinnedControllers { return cachedPinnedControllers }
        let loaded: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)] = try pairingStore.pairedPeerIDs().compactMap { peerID in
            guard !revokedPeerIDs.contains(peerID),
                  let key = try pairingStore.pinnedKey(for: peerID)
            else { return nil }
            return (peerID, key)
        }
        cachedPinnedControllers = loaded
        return loaded
    }

    func startListenerLocked(
        port: UInt16,
        fallbackToEphemeralPort: Bool,
        bonjourInstanceID: String?,
        bonjourMetadata: DroneBonjourMetadata
    ) {
        activeBonjourMetadata = bonjourMetadata
        do {
            let params = Self.makeTCPParameters(
                peerToPeer: true,
                connectTimeout: connectTimeout,
                allowLocalEndpointReuse: true
            )
            let listener = try NWListener(using: params, on: .init(integerLiteral: port))
            if let bonjourInstanceID {
                activeBonjourInstanceID = bonjourInstanceID
                let initialMetadata = bonjourMetadata.withBoundPort(port > 0 ? port : bonjourMetadata.boundPort)
                listener.service = NWListener.Service(
                    name: bonjourInstanceID,
                    type: Self.serviceType,
                    txtRecord: NWTXTRecord(initialMetadata.txtDictionary())
                )
            } else {
                activeBonjourInstanceID = nil
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.listenerRetryDelay = 1
                    if let boundPort = listener.port?.rawValue {
                        self.activeListeningPort = boundPort
                        if let instanceID = self.activeBonjourInstanceID {
                            let metadataWithPort = self.activeBonjourMetadata.withBoundPort(boundPort)
                            listener.service = NWListener.Service(
                                name: instanceID,
                                type: Self.serviceType,
                                txtRecord: NWTXTRecord(metadataWithPort.txtDictionary())
                            )
                        }
                        self.emit(.listening(port: boundPort))
                    }
                case .failed(let error):
                    if fallbackToEphemeralPort, port != 0, Self.isPortConflictError(error) {
                        listener.stateUpdateHandler = nil
                        listener.newConnectionHandler = nil
                        listener.cancel()
                        self.listener = nil
                        self.startListenerLocked(
                            port: 0,
                            fallbackToEphemeralPort: false,
                            bonjourInstanceID: bonjourInstanceID,
                            bonjourMetadata: bonjourMetadata
                        )
                        return
                    }
                    listener.cancel()
                    self.listener = nil
                    self.scheduleListenerRetry(port: port, fallback: fallbackToEphemeralPort, instanceID: bonjourInstanceID)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.adopt(connection) }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            if fallbackToEphemeralPort, port != 0 {
                startListenerLocked(
                    port: 0, fallbackToEphemeralPort: false,
                    bonjourInstanceID: bonjourInstanceID, bonjourMetadata: bonjourMetadata
                )
                return
            }
            scheduleListenerRetry(port: port, fallback: fallbackToEphemeralPort, instanceID: bonjourInstanceID)
        }
    }

    func scheduleListenerRetry(port: UInt16, fallback: Bool, instanceID: String?) {
        activeListeningPort = nil
        emit(.failed(id: nil, failure: .disconnected))
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.listener == nil else { return }
            self.listenerRetry = nil
            self.startListenerLocked(
                port: port, fallbackToEphemeralPort: fallback,
                bonjourInstanceID: instanceID, bonjourMetadata: self.activeBonjourMetadata
            )
        }
        listenerRetry = retry
        queue.asyncAfter(deadline: .now() + .seconds(listenerRetryDelay), execute: retry)
        listenerRetryDelay = min(listenerRetryDelay * 2, 30)
    }

    func handleWaiting(_ error: NWError, state: ConnectionState) {
        guard case .connecting = state.phase else { return }
        state.connectStage = Self.connectStage(for: error, current: state.connectStage)
        if Self.shouldSkipPeerToPeerFallback(for: error) {
            state.peerToPeerFallback?.cancel(); state.peerToPeerFallback = nil
            close(state, failure: .disconnected, stage: .tcpConnect)
            return
        }
        if Self.isUnreachableWaitingError(error) {
            if state.raceToken != nil || state.peerToPeerFallback == nil {
                state.peerToPeerFallback?.cancel(); state.peerToPeerFallback = nil
                close(state, failure: .disconnected, stage: .tcpConnect)
            } else {
                state.peerToPeerFallback?.perform()
            }
        }
    }

    func failureStageForCurrentPhase(_ state: ConnectionState, error: NWError) -> DroneConnectStage? {
        switch state.phase {
        case .connecting: Self.connectStage(for: error, current: state.connectStage)
        case .ready: nil
        default: .noiseHandshake
        }
    }

    func installPathHandlersLocked(for state: ConnectionState) {
        state.connection.viabilityUpdateHandler = { [weak self, weak state] viable in
            guard let self, let state, !state.closed, case .ready = state.phase else { return }
            state.viabilityDeadline?.cancel()
            guard !viable else { return }
            let started = ContinuousClock.now
            if self.role == .controller {
                let probe = DroneBenchmarkProbeRequest(payload: Data([0]))
                self.sendLocked(DroneEnvelope(kind: .benchmarkProbe, requestID: UUID(), body: .benchmarkProbe(probe)), state: state)
            }
            let deadline = DispatchWorkItem { [weak self, weak state] in
                guard let self, let state, !state.closed, state.lastInboundRecord < started else { return }
                self.close(state, failure: .disconnected)
            }
            state.viabilityDeadline = deadline
            self.queue.asyncAfter(deadline: .now() + .milliseconds(1_800), execute: deadline)
        }
        state.connection.pathUpdateHandler = { [weak self, weak state] path in
            guard let self, let state, !state.closed else { return }
            self.captureRouteSnapshotLocked(from: path, for: state)
        }
        state.connection.betterPathUpdateHandler = { [weak self, weak state] hasBetterPath in
            guard let self, let state, !state.closed, hasBetterPath, case .ready = state.phase else { return }
            self.onBetterPathAvailable?(state.id, state.peerID)
        }
        if let currentPath = state.connection.currentPath { captureRouteSnapshotLocked(from: currentPath, for: state) }
    }

    func captureRouteSnapshotLocked(from path: NWPath, for state: ConnectionState) {
        let (snapshot, remoteIP) = DroneTransportRouteSnapshot.from(
            path: path, fallbackEndpoint: state.endpoint, usedPeerToPeer: state.usedPeerToPeer
        )
        publishRouteSnapshotLocked(snapshot, for: state)
        guard let remoteIP, let provider = tailscaleHintProvider,
              DroneTailscalePathProbe.isOverlayCandidateIP(remoteIP),
              snapshot.interfaceType == .other || snapshot.interfaceName?.hasPrefix("utun") == true
        else { return }
        let connectionID = state.id
        Self.tailscaleProbeQueue.async { [weak self, weak state] in
            guard let hint = provider(remoteIP) else { return }
            self?.queue.async { [weak self, weak state] in
                guard let self, let state, !state.closed, state.id == connectionID else { return }
                let latest = self.diagnosticsLock.withLock { self.routeSnapshotsByID[connectionID] } ?? snapshot
                self.publishRouteSnapshotLocked(latest.withTailscalePathHint(hint), for: state)
            }
        }
    }

    func publishRouteSnapshotLocked(_ snapshot: DroneTransportRouteSnapshot, for state: ConnectionState) {
        var snapshot = snapshot
        snapshot.lastRTTMilliseconds = state.lastRTTMilliseconds
        diagnosticsLock.withLock { routeSnapshotsByID[state.id] = snapshot }
        onRouteUpdate?(state.id, state.peerID, snapshot)
    }
}
