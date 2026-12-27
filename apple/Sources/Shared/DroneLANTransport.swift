import CryptoKit
import Foundation
import Network

struct DroneConnectionID: Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum DroneTransportFailure: Error, Equatable, DroneDisconnectRepresentableError {
    case invalidRole
    case invalidBonjourInstance
    case pairingNotFound
    case peerNotPaired
    case peerRevoked
    case connectionLimit
    case storage
    case authentication
    case postQuantumRequired
    case identityMismatch
    case timedOut
    case protocolViolation
    case disconnected

    var isDroneDisconnectError: Bool { self == .disconnected }
}

enum DroneTransportEvent {
    case listening(port: UInt16)
    case connecting(id: DroneConnectionID, peerID: DronePeerID)
    case connected(id: DroneConnectionID, peerID: DronePeerID, hello: DroneHello)
    case envelope(id: DroneConnectionID, peerID: DronePeerID, envelope: DroneEnvelope)
    case viabilityChanged(id: DroneConnectionID, peerID: DronePeerID?, isViable: Bool)
    case betterPathAvailable(id: DroneConnectionID, peerID: DronePeerID?)
    case pairingRequired(DronePairingRequest)
    case disconnected(id: DroneConnectionID, peerID: DronePeerID?)
    case failed(id: DroneConnectionID?, failure: DroneTransportFailure)
}

struct DroneBonjourMetadata: Equatable, Sendable {
    static let maxFieldBytes = 64

    let displayName: String?
    let hostName: String?
    let hardwareModel: String?
    let processor: String?
    let fleetTag: String?
    let boundPort: UInt16?

    init(
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil,
        fleetTag: String? = nil,
        boundPort: UInt16? = nil
    ) {
        self.displayName = Self.sanitize(displayName)
        self.hostName = Self.sanitize(hostName)
        self.hardwareModel = Self.sanitize(hardwareModel)
        self.processor = Self.sanitize(processor)
        if let rawTag = fleetTag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           DroneFleetEnrollment.isValidFleetTag(rawTag) {
            self.fleetTag = rawTag
        } else {
            self.fleetTag = nil
        }
        if let boundPort, boundPort > 0 {
            self.boundPort = boundPort
        } else {
            self.boundPort = nil
        }
    }

    static let empty = DroneBonjourMetadata()

    func withBoundPort(_ port: UInt16?) -> DroneBonjourMetadata {
        DroneBonjourMetadata(
            displayName: displayName,
            hostName: hostName,
            hardwareModel: hardwareModel,
            processor: processor,
            fleetTag: fleetTag,
            boundPort: port
        )
    }

    func txtDictionary(protocolVersion: UInt16 = DroneLimits.protocolVersion) -> [String: String] {
        var record: [String: String] = ["version": String(protocolVersion)]
        if let displayName { record["name"] = displayName }
        if let hostName { record["host"] = hostName }
        if let hardwareModel { record["model"] = hardwareModel }
        if let processor { record["chip"] = processor }
        if let fleetTag { record["fleet"] = fleetTag }
        if let boundPort { record["port"] = String(boundPort) }
        return record
    }

    static func sanitize(_ raw: String?, maxBytes: Int = maxFieldBytes) -> String? {
        guard let raw else { return nil }
        var scalars: [UnicodeScalar] = []
        var previousSpace = false
        for scalar in raw.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousSpace && !scalars.isEmpty {
                    scalars.append(" ")
                    previousSpace = true
                }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                scalars.append(scalar)
                previousSpace = false
            }
        }
        while scalars.last == " " { scalars.removeLast() }
        guard !scalars.isEmpty else { return nil }
        var result = ""
        var byteCount = 0
        for scalar in scalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            result.unicodeScalars.append(scalar)
            byteCount += scalarBytes
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

final class DroneLANTransport: @unchecked Sendable {
    static let serviceType = "_blau-drone._tcp"
    static let maxConcurrentRaceAttemptsPerPeer = 2
    static let defaultConnectTimeout: TimeInterval = DroneTransportDefaults.defaultConnectTimeout

    static let defaultHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)

    enum Phase {
        case connecting
        case awaitingControllerPairing(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            existingPin: Curve25519.KeyAgreement.PublicKey?
        )
        case awaitingControllerApproval(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            candidate: DronePairingAnnouncement,
            existingPin: Curve25519.KeyAgreement.PublicKey?
        )
        case awaitingControllerAutoEnroll(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            localPeerID: DronePeerID,
            localNonce: Data,
            enrollmentKey: Data,
            existingPin: Curve25519.KeyAgreement.PublicKey?
        )
        case awaitingNoiseResponse
        case awaitingWorkerNoise
        case awaitingWorkerApproval(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            request: DronePairingRequest,
            candidate: DronePairingAnnouncement,
            pendingNoise: Data?
        )
        case ready
    }

    private let role: DroneRole
    private let identityStore: DroneIdentityStore
    let pairingStore: DronePairingStore
    let postQuantumPolicy: DronePostQuantumPolicy
    let rekeyPolicy: TransportRekeyPolicy
    let connectTimeout: TimeInterval
    private let regularNetworkTimeout: TimeInterval
    let keepaliveInterval: Duration
    let keepaliveTimeout: Duration
    let listenerBackoff: DroneRestartBackoffPolicy
    let tailscaleHintProvider: (@Sendable (String) -> DroneTailscalePathHint?)?
    let queue = DispatchQueue(label: "app.blau.drone.transport")
    static let tailscaleProbeQueue = DispatchQueue(
        label: "app.blau.drone.transport.tailscale-probe",
        qos: .utility
    )
    let diagnosticsLock = NSLock()
    var routeSnapshotsByID: [DroneConnectionID: DroneTransportRouteSnapshot] = [:]
    var securitySnapshotsByID: [DroneConnectionID: DroneTransportSecuritySnapshot] = [:]
    private var failureStagesByID: [DroneConnectionID: DroneConnectStage] = [:]
    private var failureStageOrder: [DroneConnectionID] = []
    private static let maxRecordedFailureStages = 256
    let ioStatesLock = NSLock()
    var readyStatesByID: [DroneConnectionID: ConnectionState] = [:]
    let runtimeConfigLock = NSLock()
    var sessionResumeAuthorityStorage: DroneSessionResumeAuthority?
    var machineStatusProviderStorage: (@Sendable () -> DroneHeartbeatBody?)?
    var listener: NWListener?
    var listenerLifecycle = ListenerLifecycleState()
    private var connections: [DroneConnectionID: ConnectionState] = [:]
    private var requests: [UUID: DroneConnectionID] = [:]
    private var revokedPeerIDs: Set<DronePeerID> = []
    private var strikeRegister = DroneHandshakeStrikeRegister()
    private var cachedLocalKey: Curve25519.KeyAgreement.PrivateKey?
    private var priorLocalKey: Curve25519.KeyAgreement.PrivateKey?
    private var cachedLocalPeerID: DronePeerID?
    private var cachedPinnedControllers: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]?
    private var trustedControllers: [DroneTrustedPeerPolicy] = []
    private var consumedEnrollmentTokenIDs: Set<UUID> = []
    private let verifiedRotationLock = NSLock()
    private var verifiedRotationConnections: Set<DroneConnectionID> = []
    var activeBonjourInstanceID: String?
    var activeBonjourMetadata: DroneBonjourMetadata = .empty
    var activeListeningPort: UInt16?
    private var advertisedHello: DroneHello
    var running = false

    var onEvent: ((DroneTransportEvent) -> Void)?
    var onRouteUpdate: (@Sendable (DroneConnectionID, DronePeerID?, DroneTransportRouteSnapshot) -> Void)?
    var onBetterPathAvailable: (@Sendable (DroneConnectionID, DronePeerID?) -> Void)?
    var onViabilityChanged: (@Sendable (DroneConnectionID, DronePeerID?, Bool) -> Void)?
    var onRTTUpdate: (@Sendable (DroneConnectionID, DronePeerID?, DroneRTTSample) -> Void)?
    var onFailureDiagnostic: (@Sendable (DroneConnectionID?, DroneTransportFailure, DroneConnectStage?) -> Void)?

    init(
        role: DroneRole,
        identityStore: DroneIdentityStore? = nil,
        pairingStore: DronePairingStore? = nil,
        advertisedHello: DroneHello = DroneLANTransport.defaultHello,
        trustedControllers: [DroneTrustedPeerPolicy] = [],
        connectTimeout: TimeInterval = DroneLANTransport.defaultConnectTimeout,
        regularNetworkTimeout: TimeInterval = DroneTransportDefaults.defaultRegularNetworkTimeout,
        keepaliveInterval: Duration = .seconds(DroneProtocol.heartbeatIntervalSeconds),
        keepaliveTimeout: Duration = .seconds(DroneProtocol.heartbeatTimeoutSeconds),
        listenerBackoff: DroneRestartBackoffPolicy = .default,
        sessionResumeAuthority: DroneSessionResumeAuthority? = nil,
        tailscaleHintProvider: (@Sendable (String) -> DroneTailscalePathHint?)? = DroneTailscalePathProbe.lookupHint,
        priorLocalKey: Curve25519.KeyAgreement.PrivateKey? = nil,
        postQuantumPolicy: DronePostQuantumPolicy = .fromEnvironment(),
        rekeyPolicy: TransportRekeyPolicy = .default
    ) {
        self.role = role
        self.identityStore = identityStore ?? DroneIdentityStore(role: role)
        self.pairingStore = pairingStore ?? DronePairingStore(role: role)
        self.postQuantumPolicy = postQuantumPolicy
        self.rekeyPolicy = rekeyPolicy
        self.advertisedHello = advertisedHello
        self.trustedControllers = trustedControllers
        self.connectTimeout = max(0.05, connectTimeout)
        self.regularNetworkTimeout = max(0.05, regularNetworkTimeout)
        self.keepaliveInterval = max(keepaliveInterval, .milliseconds(20))
        self.keepaliveTimeout = max(keepaliveTimeout, self.keepaliveInterval)
        self.listenerBackoff = listenerBackoff
        self.sessionResumeAuthorityStorage = sessionResumeAuthority
        self.tailscaleHintProvider = tailscaleHintProvider
        self.priorLocalKey = priorLocalKey
    }

    deinit {
        listenerLifecycle.restartWorkItem?.cancel()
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
            self.listenerLifecycle.config = ListenerConfig(
                port: port,
                fallbackToEphemeralPort: shouldFallbackOnConflict,
                bonjourInstanceID: bonjourInstanceID,
                bonjourMetadata: bonjourMetadata
            )
            self.listenerLifecycle.restartAttempt = 0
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
            } catch let failure as DroneTransportFailure {
                self.close(state, failure: failure)
            } catch {
                self.close(state, failure: .storage)
            }
        }
    }

    func disconnect(_ id: DroneConnectionID) {
        queue.async { [weak self] in
            guard let self, let state = self.connections[id] else { return }
            self.close(state, failure: nil)
        }
    }

    func revoke(
        _ peerID: DronePeerID,
        completion: (@Sendable (Result<Void, DroneTransportFailure>) -> Void)? = nil
    ) {
        // Retain the transport until the caller receives a definitive storage result.
        queue.async { [self] in
            revokedPeerIDs.insert(peerID)
            cachedPinnedControllers = nil
            currentSessionResumeAuthority()?.revoke(controllerID: peerID.rawValue)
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
            self.strikeRegister.reset()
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
                let localKey = try self.loadLocalKeyLocked()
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

    func adopt(_ connection: NWConnection) {
        guard running else {
            connection.cancel()
            return
        }
        // Cap unauthenticated handshake sockets independently from `.ready`
        // worker slots (`DroneLimits.maxConnectionsPerWorker`) so LAN floods
        // cannot starve established controllers or consume `.ready` slots.
        let unauthenticatedCount = connections.values.count { state in
            if case .ready = state.phase { return false }
            return !state.closed
        }
        guard unauthenticatedCount < DroneLimits.maxUnauthenticatedConnectionsPerWorker else {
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
                state.connection.pathUpdateHandler = nil
                state.connection.viabilityUpdateHandler = nil
                state.connection.betterPathUpdateHandler = nil
                state.connection.cancel()
                let fallbackConnection = NWConnection(
                    to: fallback,
                    using: Self.makeTCPParameters(
                        peerToPeer: true,
                        connectTimeout: self.connectTimeout,
                        allowLocalEndpointReuse: false
                    )
                )
                state.connection = fallbackConnection
                state.ioQueue.async { [weak state] in
                    guard let state, !state.ioClosed else { return }
                    state.ioConnection = fallbackConnection
                    state.streamDecoder.reset()
                    state.awaitingPreAuthDispatch = false
                    state.receivedEOFOnIOQueue = false
                    state.receiveInFlightOnIOQueue = false
                }
                self.configure(state, fallback: nil, ready: ready)
            }
            state.peerToPeerFallback = work
            queue.asyncAfter(deadline: .now() + regularNetworkTimeout, execute: work)
        }
        let activeConnection = state.connection
        activeConnection.stateUpdateHandler = { [weak self, weak state, weak activeConnection] update in
            self?.queue.async { [weak self, weak state, weak activeConnection] in
                guard let self, let state, let activeConnection,
                      !state.closed, state.connection === activeConnection
                else { return }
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
                        state.ioQueue.async { [weak self, weak state, weak activeConnection] in
                            guard let self, let state, let activeConnection else { return }
                            self.startCoalescedReceiveOnIOQueue(state, connection: activeConnection)
                        }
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
        }
        activeConnection.start(queue: state.ioQueue)
    }

    private func startNoise(
        _ state: ConnectionState,
        localKey: Curve25519.KeyAgreement.PrivateKey,
        workerKey: Curve25519.KeyAgreement.PublicKey
    ) throws {
        let params = try resolveOutboundHandshakeParametersLocked(for: state.peerID)
        let started: DroneStartedHandshake
        do {
            started = try DroneHandshake.start(
                localKey: localKey,
                pinnedWorkerKey: workerKey,
                hello: state.offeredHello,
                suite: params.suite,
                psk: params.psk,
                requirePostQuantum: postQuantumPolicy.requirePostQuantum,
                rekeyPolicy: rekeyPolicy
            )
        } catch NoiseIK.HandshakeError.postQuantumRequired {
            throw DroneTransportFailure.postQuantumRequired
        }
        state.pendingInitiator = consume started.pending
        state.phase = .awaitingNoiseResponse
        sendRecord(started.message, state: state)
    }

    func dispatchPreAuthRecordToControlQueue(_ record: Data, state: ConnectionState) {
        queue.async { [weak self, weak state] in
            guard let self, let state, !state.closed else { return }
            do {
                let transitionedToReady = try self.handlePreAuth(record, state: state)
                if !transitionedToReady, !state.closed {
                    state.ioQueue.async { [weak self, weak state] in
                        guard let self, let state else { return }
                        self.resumeReadingOnIOQueue(state)
                    }
                }
            } catch let failure as DroneTransportFailure {
                self.close(state, failure: failure)
            } catch {
                self.close(state, failure: .protocolViolation)
            }
        }
    }

    func abortFromIOQueue(_ state: ConnectionState, failure: DroneTransportFailure) {
        state.markClosing()
        state.teardownOnIOQueue()
        state.connection.cancel()
        queue.async { [weak self, weak state] in
            guard let self, let state else { return }
            self.close(state, failure: failure)
        }
    }

    /// Processes a single pre-authentication pairing or handshake record on the
    /// serial control `queue`. Returns `true` when the connection transitioned
    /// to `.ready` (in which case `didAuthenticate` schedules reading resumption
    /// strictly after installing `channel` and emitting `.connected`).
    private func handlePreAuth(_ record: Data, state: ConnectionState) throws -> Bool {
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
            return false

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
            try self.persistAutoEnrollPreSharedKeyLocked(
                enrollmentKey: enrollmentKey,
                controllerPublicKey: localKey.publicKey.rawRepresentation,
                workerPublicKey: candidate.publicKey.rawRepresentation,
                controllerID: localPeerID,
                workerID: candidate.senderID,
                controllerNonce: localNonce,
                workerNonce: candidate.nonce,
                storagePeerID: peerID
            )
            try self.startNoise(state, localKey: localKey, workerKey: candidate.publicKey)
            return false

        case .awaitingNoiseResponse:
            guard let pending = state.pendingInitiator.take() else {
                throw DroneTransportFailure.authentication
            }
            let received: (channel: DroneSecureChannel, peerHello: DroneHello)
            do {
                received = try pending.receive(record)
            } catch NoiseIK.HandshakeError.postQuantumRequired {
                throw DroneTransportFailure.postQuantumRequired
            } catch is NoiseIK.HandshakeError {
                throw DroneTransportFailure.authentication
            }
            didAuthenticate(state, channel: received.channel, hello: received.peerHello, responseRecord: nil)
            return true

        case .awaitingWorkerNoise:
            if let announcement = try? DronePairingAnnouncement.decode(record) {
                guard !state.requestedApproval, !state.handledPairingAnnouncement else {
                    throw DroneTransportFailure.protocolViolation
                }
                state.handledPairingAnnouncement = true
                try beginWorkerPairing(announcement, state: state)
                return false
            } else {
                try acceptWorkerNoise(record, state: state, localKey: nil, pinnedControllers: nil)
                return true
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
            return false

        case .ready, .connecting:
            throw DroneTransportFailure.authentication
        }
    }

    private func didAuthenticate(
        _ state: ConnectionState,
        channel: DroneSecureChannel,
        hello: DroneHello,
        responseRecord: Data?
    ) {
        state.connectDeadline?.cancel()
        state.connectDeadline = nil
        state.handshakeDeadline?.cancel()
        state.handshakeDeadline = nil
        state.phase = .ready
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
        guard let peerID = state.peerID else { return }

        // Install `channel` exclusively on `state.ioQueue` (and enqueue msg2
        // ahead of any post-`.connected` application sends) before emitting `.connected`.
        let initialRoute = routeSnapshot(for: state.id)
        updateSecuritySnapshot(channel.securitySnapshot, for: state.id)
        let channelBox = DroneSecureChannelTransferBox(channel)
        let supportsEcho = hello.capabilities.contains(DroneProtocol.sessionResumeCapability)
        let interval = keepaliveInterval
        let timeout = keepaliveTimeout
        ioStatesLock.withLock { readyStatesByID[state.id] = state }
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state, !state.ioClosed, !state.isClosing() else { return }
            let installedChannel = channelBox.take()
            state.channel = installedChannel
            state.sendScheduler.muxEnabled = installedChannel?.usesMux ?? false
            if let initialRoute {
                state.sendScheduler.updateRoute(initialRoute)
                state.setRecommendedBulkChunkBytes(
                    state.sendScheduler.recommendedBulkChunkBytes(at: ProcessInfo.processInfo.systemUptime)
                )
                state.bulkBackpressure.update(
                    outstandingBulkBytes: 0,
                    sendWindowBytes: state.sendScheduler.sendWindowBytes
                )
            }
            state.readyPeerID = peerID
            state.isReadyIO = true
            state.peerSupportsKeepaliveEcho = supportsEcho
            state.keepaliveTracker = DroneKeepaliveTracker(now: .now, interval: interval, timeout: timeout)
            if let responseRecord {
                self.writePreAuthRecordOnIOQueue(responseRecord, state: state)
            }
            self.startHeartbeatOnIOQueue(state)
        }
        emit(.connected(id: state.id, peerID: peerID, hello: hello))
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state else { return }
            self.resumeReadingOnIOQueue(state)
        }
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

    private func sendRecord(_ record: Data, state: ConnectionState) {
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state else { return }
            self.writePreAuthRecordOnIOQueue(record, state: state)
        }
    }

    private func close(
        _ state: ConnectionState,
        failure: DroneTransportFailure?,
        stage explicitStage: DroneConnectStage? = nil
    ) {
        guard !state.closed else { return }
        let phaseAtClose = state.phase
        state.closed = true
        state.markClosing()
        state.pendingInitiator = nil
        state.peerToPeerFallback?.cancel()
        state.peerToPeerFallback = nil
        state.connectDeadline?.cancel()
        state.connectDeadline = nil
        state.handshakeDeadline?.cancel()
        ioStatesLock.withLock { _ = readyStatesByID.removeValue(forKey: state.id) }
        verifiedRotationLock.withLock { _ = verifiedRotationConnections.remove(state.id) }
        connections.removeValue(forKey: state.id)
        requests = requests.filter { $0.value != state.id }
        diagnosticsLock.withLock {
            _ = routeSnapshotsByID.removeValue(forKey: state.id)
            _ = securitySnapshotsByID.removeValue(forKey: state.id)
        }
        state.connection.stateUpdateHandler = nil
        state.connection.pathUpdateHandler = nil
        state.connection.viabilityUpdateHandler = nil
        state.connection.betterPathUpdateHandler = nil
        state.connection.cancel()
        state.ioQueue.async { [weak state] in
            state?.teardownOnIOQueue()
        }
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
        cancelListenerRestartLocked()
        activeBonjourInstanceID = nil
        activeListeningPort = nil
        listener?.cancel()
        listener = nil
        for state in Array(connections.values) {
            close(state, failure: nil)
        }
    }

    func emit(_ event: DroneTransportEvent) {
        onEvent?(event)
    }
}

extension DroneLANTransport {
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
            try persistAutoEnrollPreSharedKeyLocked(
                enrollmentKey: enrollmentKey,
                controllerPublicKey: candidate.publicKey.rawRepresentation,
                workerPublicKey: localKey.publicKey.rawRepresentation,
                controllerID: candidate.senderID,
                workerID: localPeerID,
                controllerNonce: candidate.nonce,
                workerNonce: workerNonce,
                storagePeerID: candidate.senderID
            )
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
        let readyCount = connections.values.count { existing in
            if case .ready = existing.phase { return !existing.closed }
            return false
        }
        guard readyCount < DroneLimits.maxConnectionsPerWorker else {
            throw DroneTransportFailure.connectionLimit
        }
        let now = ProcessInfo.processInfo.systemUptime
        _ = try validatePreHandshakeSuite(for: record)
        guard let ephemeralKey = DroneHandshakeStrikeRegister.initiatorEphemeralKey(fromHandshakeRecord: record) else {
            throw DroneTransportFailure.authentication
        }
        guard !strikeRegister.contains(ephemeralKey, now: now) else {
            throw DroneTransportFailure.authentication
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
        let resumeAuthority = currentSessionResumeAuthority()
        let connectionUUID = state.id.rawValue
        let pairingStoreRef = pairingStore
        func makePSKProvider(
            _ pins: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]
        ) -> (Curve25519.KeyAgreement.PublicKey) -> SymmetricKey? {
            { matchedKey in
                guard let matchedPeer = pins.first(where: {
                    $0.1.rawRepresentation == matchedKey.rawRepresentation
                })?.0 else { return nil }
                return try? pairingStoreRef.preSharedKey(for: matchedPeer)
            }
        }
        func makePrepareResponseHello(
            _ pins: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]
        ) -> ((DroneHello, DroneHello, Curve25519.KeyAgreement.PublicKey) -> DroneHello)? {
            guard let resumeAuthority else { return nil }
            return { peerHello, negotiatedHello, matchedKey in
                guard negotiatedHello.capabilities.contains(DroneProtocol.sessionResumeCapability),
                      let matchedPeer = pins.first(where: {
                          $0.1.rawRepresentation == matchedKey.rawRepresentation
                      })?.0
                else { return negotiatedHello }
                let outcome = resumeAuthority.evaluateHandshake(
                    connectionID: connectionUUID,
                    controllerID: matchedPeer.rawValue,
                    presentedToken: peerHello.resumptionToken
                )
                return DroneHello(
                    supportedVersions: negotiatedHello.supportedVersions,
                    capabilities: negotiatedHello.capabilities,
                    selectedVersion: negotiatedHello.selectedVersion,
                    displayName: negotiatedHello.displayName,
                    hostName: negotiatedHello.hostName,
                    hardwareModel: negotiatedHello.hardwareModel,
                    processor: negotiatedHello.processor,
                    resumptionToken: outcome.issuedToken,
                    sessionResumed: outcome.resumed,
                    negotiatedKex: negotiatedHello.negotiatedKex,
                    postQuantum: negotiatedHello.postQuantum
                )
            }
        }
        do {
            accepted = try DroneHandshake.accept(
                localKey: localKey,
                pinnedControllerKeys: pinnedControllers.map(\.1),
                message: record,
                hello: advertisedHello,
                pskProvider: makePSKProvider(pinnedControllers),
                requirePostQuantum: postQuantumPolicy.requirePostQuantum,
                rekeyPolicy: rekeyPolicy,
                prepareResponseHello: makePrepareResponseHello(pinnedControllers)
            )
        } catch NoiseIK.HandshakeError.unauthorizedPeer where usedCache {
            cachedPinnedControllers = nil
            pinnedControllers = try loadPinnedControllersLocked()
            accepted = try DroneHandshake.accept(
                localKey: localKey,
                pinnedControllerKeys: pinnedControllers.map(\.1),
                message: record,
                hello: advertisedHello,
                pskProvider: makePSKProvider(pinnedControllers),
                requirePostQuantum: postQuantumPolicy.requirePostQuantum,
                rekeyPolicy: rekeyPolicy,
                prepareResponseHello: makePrepareResponseHello(pinnedControllers)
            )
        } catch NoiseIK.HandshakeError.postQuantumRequired {
            throw DroneTransportFailure.postQuantumRequired
        } catch is NoiseIK.HandshakeError {
            throw DroneTransportFailure.authentication
        }
        guard let peerID = pinnedControllers.first(where: {
            $0.1.rawRepresentation == accepted.controllerKey.rawRepresentation
        })?.0 else { throw DroneTransportFailure.authentication }
        strikeRegister.record(ephemeralKey, now: now)
        state.peerID = peerID
        didAuthenticate(
            state,
            channel: accepted.channel,
            hello: accepted.peerHello,
            responseRecord: accepted.response
        )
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
}
