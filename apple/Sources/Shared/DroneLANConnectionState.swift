import CryptoKit
import Foundation
import Network
import Security

extension DroneLANTransport {
    static let serviceType = "_blau-drone._tcp"
    static let maxConcurrentRaceAttemptsPerPeer = 2
    static let defaultConnectTimeout: TimeInterval = DroneTransportDefaults.defaultConnectTimeout

    static let defaultHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)

    static let receiveBatchBytes = 262_144

    func failureStageForCurrentPhase(_ state: ConnectionState, error: NWError) -> DroneConnectStage? {
        switch state.phase {
        case .connecting: Self.connectStage(for: error, current: state.connectStage)
        case .ready: nil
        default: .noiseHandshake
        }
    }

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

    final class ConnectionState: @unchecked Sendable {
        let id: DroneConnectionID
        let endpoint: NWEndpoint?
        let raceToken: UUID?
        let allowsUpgradeOfReadyConnection: Bool
        var connection: NWConnection
        /// Set while a Bonjour `.service` connection over the regular network is still being tried.
        var peerToPeerFallback: DispatchWorkItem?
        var connectDeadline: DispatchWorkItem?
        var connectStage: DroneConnectStage
        var usedPeerToPeer = false
        var phase: Phase
        var channel: DroneRecordProcessor?
        var usesCredits = false
        var outboundCredits = DroneStreamCreditWindow()
        var inboundCredits = DroneStreamCreditWindow()
        var waitingSends: [DroneSendReservation] = []
        var queuedSendBytes = 0
        var inFlightBulkBytes = 0
        var sendWindow = 1_024 * 1_024
        var drainRate: Double?
        var drainStarted: ContinuousClock.Instant?
        var pendingSeals = 0
        var heldInbound: ArraySlice<DroneEnvelope> = []
        var heldEOF = false
        var decoder = DroneWire.StreamDecoder(maxBufferedBytes:
            DroneLimits.maxFrameBytes + DroneWire.headerSize + DroneLANTransport.receiveBatchBytes
        )
        var peerID: DronePeerID?
        let offeredHello: DroneHello
        var handshakeDeadline: DispatchWorkItem?
        var requestedApproval = false
        var receivedCompactPSK = false
        var handledPairingAnnouncement = false
        var heartbeat: DispatchSourceTimer?
        var supportsResume = false
        var endingSession = false
        var supportsEcho = false
        var pendingEcho: (id: UUID, sent: ContinuousClock.Instant)?
        var lastRTTMilliseconds: Double?
        var lastValidRecord = ContinuousClock.now
        var lastInboundRecord = ContinuousClock.now
        var viabilityDeadline: DispatchWorkItem?
        var closed = false

        func startHeartbeat(on queue: DispatchQueue, controller: Bool, tick: @escaping @Sendable (DroneEnvelope?) -> Void) {
            heartbeat?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + DroneLimits.heartbeatInterval, repeating: DroneLimits.heartbeatInterval)
            timer.setEventHandler { [weak self] in
                guard let self, !closed else { return }
                if heldInbound.isEmpty, ContinuousClock.now - lastValidRecord >= .seconds(DroneLimits.heartbeatTimeout) {
                    tick(nil)
                } else if controller && supportsEcho {
                    let id = UUID()
                    pendingEcho = (id, .now)
                    tick(DroneEnvelope(kind: .heartbeat, requestID: id))
                } else {
                    tick(DroneEnvelope(kind: .heartbeat))
                }
            }
            heartbeat = timer
            timer.resume()
        }

        init(
            id: DroneConnectionID,
            endpoint: NWEndpoint? = nil,
            raceToken: UUID? = nil,
            allowsUpgradeOfReadyConnection: Bool = false,
            connection: NWConnection,
            phase: Phase,
            peerID: DronePeerID?,
            connectStage: DroneConnectStage = .tcpConnect,
            offeredHello: DroneHello = DroneLANTransport.defaultHello
        ) {
            self.id = id
            self.endpoint = endpoint
            self.raceToken = raceToken
            self.allowsUpgradeOfReadyConnection = allowsUpgradeOfReadyConnection
            self.connection = connection
            self.phase = phase
            self.peerID = peerID
            self.connectStage = connectStage
            self.offeredHello = offeredHello
        }
    }
}

/// Tickets exist only in memory. The worker checks both identities after the pinned handshake.
struct DroneResumeTickets {
    struct Owner: Equatable {
        let controller: DronePeerID
        let worker: DronePeerID
        let controllerPin: Data
        let workerPin: Data
    }

    private struct Ticket {
        let secret: Data
        let owner: Owner
        var expiresAt: ContinuousClock.Instant?
    }

    private var tickets: [DroneConnectionID: Ticket] = [:]

    mutating func issue(
        for connection: DroneConnectionID, owner: Owner, presenting: Data?,
        now: ContinuousClock.Instant = .now
    ) throws -> (secret: Data, previous: DroneConnectionID?) {
        prune(now: now)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DroneTransportFailure.authentication
        }
        let previous = tickets.first { _, ticket in
            ticket.owner == owner && ticket.expiresAt != nil && ticket.secret == presenting
        }?.key
        if let previous { tickets.removeValue(forKey: previous) }
        if tickets.count >= 2 * DroneLimits.maxPairedWorkers {
            guard let oldest = tickets.compactMap({ id, ticket in ticket.expiresAt.map { (id, $0) } })
                .min(by: { $0.1 < $1.1 })?.0 else { throw DroneTransportFailure.connectionLimit }
            tickets.removeValue(forKey: oldest)
        }
        let secret = Data(bytes)
        tickets[connection] = Ticket(secret: secret, owner: owner)
        return (secret, previous)
    }

    mutating func end(_ connection: DroneConnectionID, lost: Bool, now: ContinuousClock.Instant = .now) {
        if lost {
            tickets[connection]?.expiresAt = now + .seconds(60)
        } else {
            tickets.removeValue(forKey: connection)
        }
    }

    mutating func revoke(_ controller: DronePeerID) {
        tickets = tickets.filter { $0.value.owner.controller != controller }
    }

    mutating func prune(now: ContinuousClock.Instant = .now) {
        tickets = tickets.filter { $0.value.expiresAt.map { $0 > now } ?? true }
    }
}

extension DroneLANTransport {
    static func allowsPeerToPeerFallback(for endpoint: NWEndpoint) -> Bool { DroneTransportPolicy.allowsPeerToPeerFallback(for: endpoint) }
    static func shouldSkipPeerToPeerFallback(for error: NWError) -> Bool { DroneTransportPolicy.shouldSkipPeerToPeerFallback(for: error) }
    static func isUnreachableWaitingError(_ error: NWError) -> Bool { DroneTransportPolicy.isUnreachableWaitingError(error) }
    static func isTimeoutError(_ error: NWError) -> Bool { DroneTransportPolicy.isTimeoutError(error) }
    static func isPortConflictError(_ error: NWError) -> Bool { DroneTransportPolicy.isPortConflictError(error) }
    static func initialConnectStage(for endpoint: NWEndpoint) -> DroneConnectStage { DroneTransportPolicy.initialConnectStage(for: endpoint) }
    static func connectStage(for error: NWError, current: DroneConnectStage) -> DroneConnectStage { DroneTransportPolicy.connectStage(for: error, current: current) }
    static func makeTCPParameters(
        peerToPeer: Bool = true, connectTimeout: TimeInterval = DroneLANTransport.defaultConnectTimeout, allowLocalEndpointReuse: Bool = false
    ) -> NWParameters {
        DroneTransportPolicy.makeTCPParameters(peerToPeer: peerToPeer, connectTimeout: connectTimeout, allowLocalEndpointReuse: allowLocalEndpointReuse)
    }
    static func isValidBonjourInstance(_ value: String) -> Bool {
        (16 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy { (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45 || $0 == 95 }
    }
}

/// Both peers account for application bytes. Credits are returned after the consumer accepts the envelope.
struct DroneStreamCreditWindow {
    static let connectionLimit = 8 * 1_024 * 1_024
    static let streamLimit = 2 * 1_024 * 1_024
    private var total = 0
    private var streams: [UUID: Int] = [:]

    func hasSpace(stream: UUID, bytes: Int) -> Bool {
        bytes > 0 && bytes <= Self.connectionLimit - total && bytes <= Self.streamLimit - (streams[stream] ?? 0)
    }

    mutating func reserve(stream: UUID, bytes: Int) -> Bool {
        guard hasSpace(stream: stream, bytes: bytes) else { return false }
        streams[stream, default: 0] += bytes
        total += bytes
        return true
    }

    mutating func release(stream: UUID, bytes: Int) -> Bool {
        guard let current = streams[stream], bytes > 0, bytes <= current else { return false }
        if bytes == current { streams.removeValue(forKey: stream) } else { streams[stream] = current - bytes }
        total -= bytes
        return true
    }
}

extension DroneEnvelope {
    var creditCharge: (stream: UUID, bytes: Int)? {
        guard let key = sessionID?.rawValue ?? requestID else { return nil }
        let bytes: Int
        switch body {
        case .input(let input) where input.offset != nil: bytes = input.data.count
        case .output(let output): bytes = output.data.count
        case .toolOutput(let output): bytes = output.data.count
        case .toolReadResult(let result): bytes = result.data.count
        case .toolSync(let sync): bytes = sync.bundle.count
        case .benchmarkProbe(let probe): bytes = probe.payload.count
        default: return nil
        }
        return bytes > 0 ? (key, bytes) : nil
    }
}

final class DroneSendReservation: @unchecked Sendable {
    let id = UUID()
    let envelope: DroneEnvelope
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    init(_ envelope: DroneEnvelope) { self.envelope = envelope }

    var isComplete: Bool { lock.withLock { result != nil } }

    func observe(_ continuation: CheckedContinuation<Void, Error>) {
        let completed = lock.withLock {
            if result == nil { waiter = continuation }
            return result
        }
        if let completed { continuation.resume(with: completed) }
    }

    func finish(_ completion: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = completion
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume(with: completion)
    }
}

extension DroneLANTransport {
    enum OutboundMode: Sendable {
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
}

extension DroneLANTransport.ConnectionState {
    func finishedSending(bytes: Int) {
        inFlightBulkBytes -= bytes
        if let start = drainStarted {
            let interval = start.duration(to: .now).components
            let seconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
            let rate = Double(bytes) / max(0.0001, seconds)
            drainRate = drainRate.map { $0 * 0.8 + rate * 0.2 } ?? rate
            let rtt = max(1, min(1_000, lastRTTMilliseconds ?? 5))
            sendWindow = Int(max(524_288, min(8_388_608, (drainRate ?? rate) * rtt / 500)))
        }
        drainStarted = inFlightBulkBytes > 0 ? .now : nil
    }
}

extension DroneLANTransport.ConnectionState {
    func socketReady() {
        peerToPeerFallback?.cancel()
        peerToPeerFallback = nil
        connectDeadline?.cancel()
        connectDeadline = nil
        connectStage = .noiseHandshake
    }

    func verifyRoute(
        required: Bool, provider: (@Sendable (String) -> DroneTailscalePathHint?)?,
        probeQueue: DispatchQueue, callbackQueue: DispatchQueue,
        completion: @escaping @Sendable (Bool, DroneTailscalePathHint?) -> Void
    ) {
        guard required else { completion(true, nil); return }
        guard let ip = overlayPeerIP, let provider else { completion(false, nil); return }
        probeQueue.async {
            let hint = provider(ip)
            callbackQueue.async {
                guard !self.closed else { return }
                completion(self.overlayPeerIP == ip && hint?.matchedPeerIP == true, hint)
            }
        }
    }

    private var overlayPeerIP: String? {
        guard let path = connection.currentPath, path.usesInterfaceType(.other),
              let ip = DroneTransportRouteSnapshot.extractRemoteIP(from: path.remoteEndpoint ?? endpoint).ip,
              DroneTailscalePathProbe.isOverlayCandidateIP(ip) else { return nil }
        return ip
    }
}

extension DroneLANTransport {
    func updatePolicyMetadata(managedBy: [String], digest: String, requirePostQuantum: Bool = false) {
        queue.async { [weak self] in
            self?.requiresPostQuantum = requirePostQuantum
            self?.advertisedHello.managedBy = Array(managedBy.prefix(4))
            self?.advertisedHello.policyDigest = digest
        }
    }

    func updateAdvertisedHello(_ hello: DroneHello) {
        guard (try? hello.validate()) != nil else { return }
        queue.async { [weak self] in
            self?.advertisedHello = hello
        }
    }

    static func makeWorkerListener(parameters: NWParameters, port: UInt16) throws -> NWListener {
        #if os(macOS)
        if ProcessInfo.processInfo.environment["BLAU_DRONE_SOCKET_ACTIVATION"] == "1" {
            guard let listener = NWListener(launchd: "DroneLAN", using: parameters) else { throw NWError.posix(.EINVAL) }
            return listener
        }
        #endif
        return try NWListener(using: parameters, on: .init(integerLiteral: port))
    }
}
