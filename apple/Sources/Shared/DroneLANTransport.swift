import CryptoKit
import Foundation
import Network

struct DroneConnectionID: Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum DroneTransportFailure: Error, Equatable {
    case invalidRole
    case invalidBonjourInstance
    case pairingNotFound
    case peerNotPaired
    case peerRevoked
    case connectionLimit
    case storage
    case authentication
    case timedOut
    case protocolViolation
    case disconnected
}

enum DroneTransportEvent {
    case listening(port: UInt16)
    case connecting(id: DroneConnectionID, peerID: DronePeerID)
    case connected(id: DroneConnectionID, peerID: DronePeerID, hello: DroneHello)
    case envelope(id: DroneConnectionID, peerID: DronePeerID, envelope: DroneEnvelope)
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

    init(
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil,
        fleetTag: String? = nil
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
    }

    static let empty = DroneBonjourMetadata()

    func txtDictionary(protocolVersion: UInt16 = DroneLimits.protocolVersion) -> [String: String] {
        var record: [String: String] = ["version": String(protocolVersion)]
        if let displayName { record["name"] = displayName }
        if let hostName { record["host"] = hostName }
        if let hardwareModel { record["model"] = hardwareModel }
        if let processor { record["chip"] = processor }
        if let fleetTag { record["fleet"] = fleetTag }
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

    static let defaultHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)

    private enum Phase {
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
        case awaitingNoiseResponse(DronePendingInitiator)
        case awaitingWorkerNoise
        case awaitingWorkerApproval(
            localKey: Curve25519.KeyAgreement.PrivateKey,
            request: DronePairingRequest,
            candidate: DronePairingAnnouncement,
            pendingNoise: Data?
        )
        case ready
    }

    private final class ConnectionState: @unchecked Sendable {
        let id: DroneConnectionID
        var connection: NWConnection
        /// Set while a connection over the regular network is still being tried.
        var peerToPeerFallback: DispatchWorkItem?
        var phase: Phase
        /// Stored directly on `ConnectionState` (not inside `Phase`) so `seal`/`open`
        /// mutate `ReplayWindow.bits` in place with refcount == 1 (zero CoW copy).
        var channel: DroneSecureChannel?
        var peerID: DronePeerID?
        let offeredHello: DroneHello
        var handshakeDeadline: DispatchWorkItem?
        var requestedApproval = false
        var handledPairingAnnouncement = false
        var heartbeat: DispatchSourceTimer?
        var lastValidRecord = Date()
        var closed = false

        init(
            id: DroneConnectionID,
            connection: NWConnection,
            phase: Phase,
            peerID: DronePeerID?,
            offeredHello: DroneHello = DroneLANTransport.defaultHello
        ) {
            self.id = id
            self.connection = connection
            self.phase = phase
            self.peerID = peerID
            self.offeredHello = offeredHello
        }
    }

    private let role: DroneRole
    private let identityStore: DroneIdentityStore
    private let pairingStore: DronePairingStore
    private let queue = DispatchQueue(label: "app.blau.drone.transport")
    private var listener: NWListener?
    private var connections: [DroneConnectionID: ConnectionState] = [:]
    private var requests: [UUID: DroneConnectionID] = [:]
    private var revokedPeerIDs: Set<DronePeerID> = []
    private var cachedLocalKey: Curve25519.KeyAgreement.PrivateKey?
    private var cachedLocalPeerID: DronePeerID?
    private var cachedPinnedControllers: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]?
    private var trustedControllers: [DroneTrustedPeerPolicy] = []
    private var activeBonjourInstanceID: String?
    private var advertisedHello: DroneHello
    private var running = false

    var onEvent: ((DroneTransportEvent) -> Void)?

    init(
        role: DroneRole,
        identityStore: DroneIdentityStore? = nil,
        pairingStore: DronePairingStore? = nil,
        advertisedHello: DroneHello = DroneLANTransport.defaultHello,
        trustedControllers: [DroneTrustedPeerPolicy] = []
    ) {
        self.role = role
        self.identityStore = identityStore ?? DroneIdentityStore(role: role)
        self.pairingStore = pairingStore ?? DronePairingStore(role: role)
        self.advertisedHello = advertisedHello
        self.trustedControllers = trustedControllers
    }

    func updateTrustedControllers(_ policies: [DroneTrustedPeerPolicy]) {
        queue.async { [weak self] in
            self?.trustedControllers = policies
            self?.cachedPinnedControllers = nil
        }
    }

    func updateBonjourMetadata(_ metadata: DroneBonjourMetadata) {
        queue.async { [weak self] in
            guard let self, let listener = self.listener, let instanceID = self.activeBonjourInstanceID else { return }
            listener.service = NWListener.Service(
                name: instanceID,
                type: Self.serviceType,
                txtRecord: NWTXTRecord(metadata.txtDictionary())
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
            state.handshakeDeadline?.cancel()
            state.heartbeat?.cancel()
            state.connection.cancel()
        }
    }

    func startListening(
        port: UInt16 = 0,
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
            do {
                let listener = try NWListener(using: Self.tcpParameters(), on: .init(integerLiteral: port))
                if let bonjourInstanceID {
                    self.activeBonjourInstanceID = bonjourInstanceID
                    listener.service = NWListener.Service(
                        name: bonjourInstanceID,
                        type: Self.serviceType,
                        txtRecord: NWTXTRecord(bonjourMetadata.txtDictionary())
                    )
                } else {
                    self.activeBonjourInstanceID = nil
                }
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let port = listener.port {
                            self.emit(.listening(port: port.rawValue))
                        }
                    case .failed:
                        self.emit(.failed(id: nil, failure: .disconnected))
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.adopt(connection)
                }
                self.listener = listener
                listener.start(queue: self.queue)
            } catch {
                self.emit(.failed(id: nil, failure: .disconnected))
            }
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
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port)),
            mode: .connect,
            hello: hello
        )
    }

    func connect(
        peerID: DronePeerID, serviceName: String, type: String, domain: String,
        connectionID: DroneConnectionID = DroneConnectionID(),
        hello: DroneHello? = nil
    ) {
        begin(
            id: connectionID,
            peerID: peerID,
            endpoint: .service(name: serviceName, type: type, domain: domain, interface: nil),
            mode: .connect,
            hello: hello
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
            self.sendLocked(envelope, state: state)
        }
    }

    private func sendLocked(_ envelope: DroneEnvelope, state: ConnectionState) {
        do {
            guard case .ready = state.phase,
                  let record = try state.channel?.seal(envelope)
            else { throw DroneProtocolError.unauthorized }
            sendRecord(record, state: state)
        } catch {
            close(state, failure: .protocolViolation)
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
            for state in Array(self.connections.values) {
                self.close(state, failure: nil)
            }
            self.cachedLocalKey = nil
            self.cachedLocalPeerID = nil
            do {
                self.cachedLocalKey = try self.identityStore.rotate()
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
        hello: DroneHello?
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
            // The controller owns one outgoing connection per saved worker. The
            // eight-connection preauthentication budget applies only to a worker listener.
            guard self.connections.count < DroneLimits.maxPairedWorkers,
                  !self.connections.values.contains(where: { $0.peerID == peerID && !$0.closed })
            else {
                self.emit(.failed(id: id, failure: .connectionLimit))
                return
            }
            do {
                let localKey = try self.identityStore.loadOrCreate()
                let existingPin = try self.pairingStore.pinnedKey(for: peerID)
                guard mode.allowsUnpinnedPeer || existingPin != nil else { throw DroneTransportFailure.peerNotPaired }
                let connection = NWConnection(to: endpoint, using: Self.tcpParameters(peerToPeer: false))
                let state = ConnectionState(
                    id: id,
                    connection: connection,
                    phase: .connecting,
                    peerID: peerID,
                    offeredHello: hello ?? self.advertisedHello
                )
                self.connections[state.id] = state
                self.emit(.connecting(id: state.id, peerID: peerID))
                self.configure(state, fallback: endpoint) {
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
        guard connections.count < DroneLimits.maxConnectionsPerWorker else {
            connection.cancel()
            emit(.failed(id: nil, failure: .connectionLimit))
            return
        }
        let state = ConnectionState(
            id: DroneConnectionID(),
            connection: connection,
            phase: .awaitingWorkerNoise,
            peerID: nil
        )
        connections[state.id] = state
        configure(state) { }
    }

    /// Peer-to-peer Wi-Fi makes the radio leave the regular network's channel
    /// again and again, which slows everything on this Mac down. It is used
    /// only for a Mac that `fallback` cannot reach over the regular network.
    private func configure(
        _ state: ConnectionState, fallback: NWEndpoint? = nil, ready: @escaping @Sendable () throws -> Void
    ) {
        if let fallback {
            let work = DispatchWorkItem { [weak self, weak state] in
                guard let self, let state, !state.closed, state.peerToPeerFallback != nil else { return }
                state.peerToPeerFallback = nil
                state.connection.stateUpdateHandler = nil
                state.connection.cancel()
                state.connection = NWConnection(to: fallback, using: Self.tcpParameters(peerToPeer: true))
                self.configure(state, ready: ready)
            }
            state.peerToPeerFallback = work
            queue.asyncAfter(deadline: .now() + Self.regularNetworkTimeout, execute: work)
        }
        state.connection.stateUpdateHandler = { [weak self, weak state] update in
            guard let self, let state, !state.closed else { return }
            switch update {
            case .ready:
                state.peerToPeerFallback?.cancel()
                state.peerToPeerFallback = nil
                do {
                    try ready()
                    self.scheduleHandshakeDeadline(state)
                    self.receivePrefix(state)
                } catch let failure as DroneTransportFailure {
                    self.close(state, failure: failure)
                } catch {
                    self.close(state, failure: .authentication)
                }
            case .failed:
                if let next = state.peerToPeerFallback { return next.perform() }
                self.close(state, failure: .disconnected)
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
        let started = try DroneHandshake.start(
            localKey: localKey,
            pinnedWorkerKey: workerKey,
            hello: state.offeredHello
        )
        state.phase = .awaitingNoiseResponse(started.pending)
        sendRecord(started.message, state: state)
    }

    private func receivePrefix(_ state: ConnectionState) {
        guard !state.closed else { return }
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
            if existingPin?.rawRepresentation != candidate.publicKey.rawRepresentation {
                try self.pairingStore.approve(
                    candidate.publicKey,
                    for: peerID,
                    replacing: existingPin
                )
            }
            self.revokedPeerIDs.remove(peerID)
            self.cachedPinnedControllers = nil
            try self.startNoise(state, localKey: localKey, workerKey: candidate.publicKey)

        case .awaitingNoiseResponse(let pending):
            let received = try pending.receive(record)
            state.channel = received.channel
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

        case .ready:
            guard let envelope = try state.channel?.open(record) else {
                throw DroneTransportFailure.authentication
            }
            state.lastValidRecord = Date()
            guard let peerID = state.peerID else { throw DroneTransportFailure.authentication }
            emit(.envelope(id: state.id, peerID: peerID, envelope: envelope))

        case .connecting:
            throw DroneTransportFailure.authentication
        }
    }

    private func beginWorkerPairing(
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
                  DroneFleetEnrollment.verifyInitProof(
                      initProof,
                      enrollmentKey: enrollmentKey,
                      controllerNonce: candidate.nonce,
                      controllerPublicKey: candidate.publicKey.rawRepresentation,
                      controllerID: candidate.senderID
                  )
            else { throw DroneTransportFailure.authentication }
            try pinTrustedControllerLocked(candidate.publicKey, for: candidate.senderID)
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
            let announcement = DronePairingAnnouncement(
                publicKey: localKey.publicKey,
                nonce: workerNonce,
                senderID: localPeerID,
                enrollmentProof: responseProof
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

    private func pinTrustedControllerLocked(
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

    private func requestApproval(_ request: DronePairingRequest, state: ConnectionState) {
        // Both owners must compare codes. Keep a single bounded deadline across
        // both confirmations, including any time spent waiting for the other Mac.
        state.requestedApproval = true
        scheduleHandshakeDeadline(state)
        requests[request.id] = state.id
        emit(.pairingRequired(request))
    }

    private func acceptWorkerNoise(
        _ record: Data,
        state: ConnectionState,
        localKey suppliedLocalKey: Curve25519.KeyAgreement.PrivateKey?,
        pinnedControllers suppliedPins: [(DronePeerID, Curve25519.KeyAgreement.PublicKey)]?
    ) throws {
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
        do {
            accepted = try DroneHandshake.accept(
                localKey: localKey,
                pinnedControllerKeys: pinnedControllers.map(\.1),
                message: record,
                hello: advertisedHello
            )
        } catch NoiseIK.HandshakeError.unauthorizedPeer where usedCache {
            cachedPinnedControllers = nil
            pinnedControllers = try loadPinnedControllersLocked()
            accepted = try DroneHandshake.accept(
                localKey: localKey,
                pinnedControllerKeys: pinnedControllers.map(\.1),
                message: record,
                hello: advertisedHello
            )
        }
        guard let peerID = pinnedControllers.first(where: {
            $0.1.rawRepresentation == accepted.controllerKey.rawRepresentation
        })?.0 else { throw DroneTransportFailure.authentication }
        state.peerID = peerID
        state.channel = accepted.channel
        state.phase = .ready
        sendRecord(accepted.response, state: state)
        didAuthenticate(state, hello: accepted.peerHello)
    }

    private func loadLocalKeyLocked() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let cachedLocalKey { return cachedLocalKey }
        let loaded = try identityStore.loadOrCreate()
        cachedLocalKey = loaded
        return loaded
    }

    private func loadLocalPeerIDLocked() throws -> DronePeerID {
        if let cachedLocalPeerID { return cachedLocalPeerID }
        let loaded = try identityStore.loadOrCreatePeerID()
        cachedLocalPeerID = loaded
        return loaded
    }

    private func loadPinnedControllersLocked() throws -> [(DronePeerID, Curve25519.KeyAgreement.PublicKey)] {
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

    private func didAuthenticate(_ state: ConnectionState, hello: DroneHello) {
        state.handshakeDeadline?.cancel()
        state.handshakeDeadline = nil
        state.lastValidRecord = Date()
        startHeartbeat(state)
        guard let peerID = state.peerID else { return }
        emit(.connected(id: state.id, peerID: peerID, hello: hello))
    }

    private func scheduleHandshakeDeadline(_ state: ConnectionState) {
        state.handshakeDeadline?.cancel()
        let awaitingApproval = state.requestedApproval
        let deadline = DispatchWorkItem { [weak self, weak state] in
            guard let self, let state, !state.closed else { return }
            if case .ready = state.phase { return }
            self.close(state, failure: awaitingApproval ? .pairingNotFound : .timedOut)
        }
        state.handshakeDeadline = deadline
        let timeout = awaitingApproval ? DroneLimits.pairingApprovalTimeout : DroneLimits.handshakeTimeout
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

    private func startHeartbeat(_ state: ConnectionState) {
        state.heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + DroneLimits.heartbeatInterval,
            repeating: DroneLimits.heartbeatInterval
        )
        timer.setEventHandler { [weak self, weak state] in
            guard let self, let state, !state.closed else { return }
            if Date().timeIntervalSince(state.lastValidRecord) >= DroneLimits.heartbeatTimeout {
                self.close(state, failure: .disconnected)
                return
            }
            self.sendLocked(DroneEnvelope(kind: .heartbeat), state: state)
        }
        state.heartbeat = timer
        timer.resume()
    }

    private func sendRecord(_ record: Data, state: ConnectionState) {
        do {
            let framed = try DroneWire.frame(record)
            state.connection.send(content: framed, completion: .contentProcessed {
                [weak self, weak state] error in
                guard let self, let state, error != nil, !state.closed else { return }
                self.close(state, failure: .disconnected)
            })
        } catch {
            close(state, failure: .protocolViolation)
        }
    }

    private func close(_ state: ConnectionState, failure: DroneTransportFailure?) {
        guard !state.closed else { return }
        state.closed = true
        state.channel = nil
        state.peerToPeerFallback?.cancel()
        state.peerToPeerFallback = nil
        state.handshakeDeadline?.cancel()
        state.heartbeat?.cancel()
        connections.removeValue(forKey: state.id)
        requests = requests.filter { $0.value != state.id }
        state.connection.stateUpdateHandler = nil
        state.connection.cancel()
        if let failure {
            emit(.failed(id: state.id, failure: failure))
        }
        emit(.disconnected(id: state.id, peerID: state.peerID))
    }

    private func stopLocked() {
        running = false
        activeBonjourInstanceID = nil
        listener?.cancel()
        listener = nil
        for state in Array(connections.values) {
            close(state, failure: nil)
        }
    }

    private func emit(_ event: DroneTransportEvent) {
        onEvent?(event)
    }

    private static let regularNetworkTimeout: TimeInterval = 2

    private static func tcpParameters(peerToPeer: Bool = true) -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.includePeerToPeer = peerToPeer
        return parameters
    }

    private static func isValidBonjourInstance(_ value: String) -> Bool {
        (16 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
