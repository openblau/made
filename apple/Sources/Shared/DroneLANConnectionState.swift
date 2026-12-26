import CryptoKit
import Foundation
import Network
import Security

extension DroneLANTransport {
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
