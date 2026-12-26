import Foundation

@MainActor
final class DroneLANTransportFactory: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?

    private let transport: DroneLANTransport
    private let identityStore: DroneIdentityStore
    private let pairingStore: DronePairingStore
    private let enrollmentKeyStore: DroneFleetEnrollmentKeyStore?
    private let tailscaleResolver: DroneTailscaleResolver?
    private let router = ConnectionRouter()
    private struct PendingConnection {
        let peerID: DronePeerID
        let expectedIdentityFingerprint: String?
        let isAutoEnroll: Bool
        let raceToken: UUID?
        let isUpgradeProbe: Bool
        let continuation: CheckedContinuation<any DroneConnection, any Error>
        var requestedApproval = false
    }
    private struct AttemptFailure: Error {
        let error: DroneTransportError
        let stage: DroneConnectStage?
    }
    private var pendingConnections: [DroneConnectionID: PendingConnection] = [:]
    private var connections: [DroneConnectionID: DroneLANConnection] = [:]
    private(set) var lastResolvedEndpoints: [UUID: DroneResolvedEndpoint] = [:]
    private var lastConnectStages: [UUID: DroneConnectStage] = [:]
    private var authCircuitBreakers: [UUID: DroneAuthCircuitBreaker] = [:]

    init(
        transport: DroneLANTransport? = nil,
        identityStore: DroneIdentityStore? = nil,
        pairingStore: DronePairingStore? = nil,
        enrollmentKeyStore: DroneFleetEnrollmentKeyStore? = nil,
        tailscaleResolver: DroneTailscaleResolver? = nil
    ) {
        let usesDefaultKeychainStores = transport == nil && identityStore == nil && pairingStore == nil
        let identity = identityStore ?? DroneIdentityStore(role: .controller)
        let store = pairingStore ?? DronePairingStore(role: .controller)
        self.identityStore = identity
        self.pairingStore = store
        self.enrollmentKeyStore = enrollmentKeyStore ?? (usesDefaultKeychainStores ? DroneFleetEnrollmentKeyStore() : nil)
        self.tailscaleResolver = tailscaleResolver
        self.transport = transport ?? DroneLANTransport(
            role: .controller,
            identityStore: identity,
            pairingStore: store
        )
        let router = self.router
        self.transport.onRouteUpdate = { id, _, snapshot in
            router.deliverRouteUpdate(snapshot, for: id)
        }
        self.transport.onBetterPathAvailable = { id, _ in
            router.deliverBetterPathAvailable(for: id)
        }
        self.transport.onViabilityChanged = { id, _, isViable in
            router.deliverViabilityChanged(isViable, for: id)
        }
        self.transport.onRTTUpdate = { id, _, sample in
            router.deliverRTTUpdate(sample, for: id)
        }
        self.transport.onFailureDiagnostic = { id, _, stage in
            if let id, let stage {
                router.recordFailureStage(stage, for: id)
            }
        }
        self.transport.onEvent = { [weak self] event in
            if case .envelope(let id, _, let envelope) = event {
                router.deliver(envelope, for: id)
                return
            }
            Task { @MainActor in self?.handle(event) }
        }
    }

    func authenticatedControllerID() throws -> UUID {
        try identityStore.loadOrCreatePeerID().rawValue
    }

    func fleetEnrollmentToken() throws -> String {
        guard let enrollmentKeyStore else { throw DroneTransportError.transportUnavailable }
        let controllerID = try identityStore.loadOrCreatePeerID()
        let localKey = try identityStore.loadOrCreate()
        let enrollmentKey = try enrollmentKeyStore.loadOrCreate()
        return try DroneFleetEnrollment.encodeToken(
            controllerID: controllerID,
            controllerPublicKey: localKey.publicKey,
            enrollmentKey: enrollmentKey
        )
    }

    func rotateFleetEnrollmentToken() throws -> String {
        guard let enrollmentKeyStore else { throw DroneTransportError.transportUnavailable }
        let controllerID = try identityStore.loadOrCreatePeerID()
        let localKey = try identityStore.loadOrCreate()
        let enrollmentKey = try enrollmentKeyStore.rotate()
        return try DroneFleetEnrollment.encodeToken(
            controllerID: controllerID,
            controllerPublicKey: localKey.publicKey,
            enrollmentKey: enrollmentKey
        )
    }

    func scopedFleetEnrollmentToken(
        lifetime: TimeInterval = DroneFleetEnrollment.defaultV2Lifetime,
        hostBinding: String? = nil,
        now: Date = Date()
    ) throws -> String {
        guard let enrollmentKeyStore else { throw DroneTransportError.transportUnavailable }
        guard lifetime.isFinite, lifetime > 0, lifetime <= DroneFleetEnrollment.maximumV2Lifetime else {
            throw DronePairingError.invalidAnnouncement
        }
        let controllerID = try identityStore.loadOrCreatePeerID()
        let localKey = try identityStore.loadOrCreate()
        let fleetMasterKey = try enrollmentKeyStore.loadOrCreate()
        let issued = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: localKey.publicKey,
            fleetMasterKey: fleetMasterKey,
            expiresAt: now.addingTimeInterval(lifetime),
            hostBinding: hostBinding
        )
        return issued.token
    }

    func activeFleetTag() -> String? {
        guard let enrollmentKeyStore, let key = try? enrollmentKeyStore.load() else { return nil }
        return DroneFleetEnrollment.fleetTag(for: key)
    }

    func lastConnectStage(for droneID: UUID) -> DroneConnectStage? {
        lastConnectStages[droneID]
    }

    func resetAuthCircuitBreaker(for droneID: UUID) {
        authCircuitBreakers.removeValue(forKey: droneID)
    }

    func isAuthCircuitBreakerOpen(for droneID: UUID) -> Bool {
        authCircuitBreakers[droneID]?.isOpen == true
    }

    func suppressedAuthAttempts(for droneID: UUID) -> Int {
        authCircuitBreakers[droneID]?.suppressedAttempts ?? 0
    }

    private func recordAuthFailureIfNonRetryable(
        _ error: any Error,
        droneID: UUID,
        fingerprint: String?
    ) {
        guard let transportError = error as? DroneTransportError,
              DroneAuthCircuitBreaker.isNonRetryable(transportError)
        else { return }
        var breaker = authCircuitBreakers[droneID] ?? DroneAuthCircuitBreaker()
        breaker.trip(error: transportError, fingerprint: fingerprint, at: .now)
        authCircuitBreakers[droneID] = breaker
    }

    func resolveEndpoint(_ endpoint: DroneEndpoint) async throws -> DroneResolvedEndpoint? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let tailnetDomain: String? = if let tailscaleResolver {
            await tailscaleResolver.resolvedTailnetDomain()
        } else {
            nil
        }
        return try DroneTailscaleResolver.resolve(
            host: host,
            port: port,
            tailnetDomain: tailnetDomain
        )
    }

    /// Connects or pairs to a Drone addressed by Tailscale IP (`100.x.y.z` / `fd7a:...`),
    /// MagicDNS hostname, or LAN host over the same Noise-encrypted TCP code path (§10).
    func connect(
        address: String,
        port: UInt16? = nil,
        droneID: UUID,
        expectedIdentityFingerprint: String? = nil,
        hello: DroneHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)
    ) async throws -> any DroneConnection {
        let resolved: DroneResolvedEndpoint
        if let tailscaleResolver {
            resolved = try await tailscaleResolver.resolveHost(address, port: port)
        } else {
            resolved = try DroneTailscaleResolver.resolve(
                address,
                defaultPort: port ?? DroneTailscaleResolver.defaultPort
            )
            if let port, resolved.port != port {
                throw DroneTailscaleResolverError.invalidPort
            }
        }
        return try await connect(DroneTransportRequest(
            droneID: droneID,
            endpoint: resolved.droneEndpoint,
            expectedIdentityFingerprint: expectedIdentityFingerprint,
            hello: hello
        ))
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        try Task.checkCancellation()
        if request.requestPairing || request.autoEnroll {
            authCircuitBreakers.removeValue(forKey: request.droneID)
        } else if var breaker = authCircuitBreakers[request.droneID],
                  breaker.blocksAutomaticRetry(forFingerprint: request.expectedIdentityFingerprint),
                  let issue = breaker.trippedIssue {
            breaker.recordSuppressedAttempt()
            authCircuitBreakers[request.droneID] = breaker
            throw DroneAuthCircuitBreaker.transportError(for: issue)
        }
        do {
            let connection = try await performConnect(request)
            authCircuitBreakers.removeValue(forKey: request.droneID)
            return connection
        } catch {
            recordAuthFailureIfNonRetryable(
                error,
                droneID: request.droneID,
                fingerprint: request.expectedIdentityFingerprint
            )
            throw error
        }
    }

    private func performConnect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        try Task.checkCancellation()
        let normalizedHostPort: DroneResolvedEndpoint?
        switch request.endpoint {
        case .hostPort:
            do {
                normalizedHostPort = try await resolveEndpoint(request.endpoint)
            } catch {
                throw DroneTransportError.connectionFailed
            }
            try Task.checkCancellation()
        case .bonjour:
            normalizedHostPort = nil
        }

        let peerID = DronePeerID(rawValue: request.droneID)
        let existingPin = try pairingStore.pinnedKey(for: peerID)
        let effectiveRaceToken: UUID? = (!request.requestPairing && !request.autoEnroll) ? request.raceToken : nil
        let effectiveUpgrade = request.isUpgradeProbe && !request.requestPairing && !request.autoEnroll
        // Retire stale pending attempts while allowing co-raced attempts sharing `raceToken`
        // and preserving active connections during make-before-break upgrade probes.
        for (id, pending) in pendingConnections where pending.peerID == peerID {
            if let effectiveRaceToken, pending.raceToken == effectiveRaceToken {
                continue
            }
            if effectiveUpgrade, !pending.isUpgradeProbe {
                continue
            }
            cancel(id, error: CancellationError())
        }
        if let normalizedHostPort {
            lastResolvedEndpoints[request.droneID] = normalizedHostPort
        } else if effectiveRaceToken == nil && !effectiveUpgrade {
            lastResolvedEndpoints.removeValue(forKey: request.droneID)
        }
        let fleetKey = try? enrollmentKeyStore?.load()
        let activeTag = fleetKey.map { DroneFleetEnrollment.fleetTag(for: $0) }
        let matchesBonjourFleetTag: Bool = {
            guard let activeTag else { return false }
            if let rawTag = request.bonjourFleetTag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               rawTag == activeTag {
                return true
            }
            if request.autoEnroll, case .bonjour = request.endpoint {
                return true
            }
            return false
        }()

        if request.requestPairing {
            return try await runAttempt(request, resolved: normalizedHostPort, mode: .pair)
        }
        if request.autoEnroll, existingPin == nil, let fleetKey {
            return try await runAttempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
        }
        guard let existingPin else {
            return try await runAttempt(request, resolved: normalizedHostPort, mode: .pair)
        }
        do {
            return try await attempt(
                request,
                resolved: normalizedHostPort,
                mode: .connect,
                raceToken: effectiveRaceToken,
                isUpgradeProbe: effectiveUpgrade
            )
        } catch let failure as AttemptFailure {
            try Task.checkCancellation()
            let error = failure.error
            let isPostTCP = failure.stage == .noiseHandshake

            if request.expectedIdentityFingerprint == nil,
               (error == .disconnected && isPostTCP) || error == .unauthorized || error == .pairingRequired {
                // Pilot saves its pin on local approval. If the worker never confirmed,
                // an ordinary reconnect closes during the Noise handshake before hello.
                // Offer one new two-sided approval, only for the original identity.
                guard try pairingStore.pinnedKey(for: peerID)?.rawRepresentation == existingPin.rawRepresentation else {
                    throw DroneTransportError.identityMismatch
                }
                if let fleetKey, request.autoEnroll {
                    return try await runAttempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
                }
                return try await runAttempt(request, resolved: normalizedHostPort, mode: .pair)
            }
            // Speculative BLAUDRONEPAIR2 auto-enroll recovery is strictly gated to post-TCP
            // auth/pairing errors (.unauthorized / .pairingRequired) or matching Bonjour
            // fleetTag after TCP reached the peer — never on pre-TCP .disconnected.
            // Only reconnect via BLAUDRONEPAIR2 when the peer keeps its pinned static
            // identity or presents a valid prior-key-signed rotation proof. Never silently
            // overwrite an existing verified pin or swallow `.identityMismatch`.
            let eligibleForAutoEnrollRecovery: Bool = switch error {
            case .unauthorized, .pairingRequired:
                isPostTCP || failure.stage == nil
            case .disconnected:
                isPostTCP && (matchesBonjourFleetTag || request.autoEnroll)
            default:
                false
            }
            if let fleetKey, !effectiveUpgrade, eligibleForAutoEnrollRecovery {
                do {
                    return try await runAttempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
                } catch is CancellationError {
                    throw CancellationError()
                } catch DroneTransportError.identityMismatch {
                    throw DroneTransportError.identityMismatch
                } catch {
                    throw failure.error
                }
            }
            throw error
        }
    }

    private func runAttempt(
        _ request: DroneTransportRequest,
        resolved: DroneResolvedEndpoint?,
        mode: AttemptMode
    ) async throws -> any DroneConnection {
        do {
            return try await attempt(
                request,
                resolved: resolved,
                mode: mode,
                raceToken: nil,
                isUpgradeProbe: false
            )
        } catch let failure as AttemptFailure {
            throw failure.error
        }
    }

    private enum AttemptMode {
        case connect
        case pair
        case autoEnroll(Data)

        var isAutoEnroll: Bool {
            if case .autoEnroll = self { return true }
            return false
        }
    }

    private func attempt(
        _ request: DroneTransportRequest,
        resolved: DroneResolvedEndpoint?,
        mode: AttemptMode,
        raceToken: UUID?,
        isUpgradeProbe: Bool
    ) async throws -> any DroneConnection {
        let peerID = DronePeerID(rawValue: request.droneID)
        let id = DroneConnectionID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pendingConnections[id] = PendingConnection(
                    peerID: peerID,
                    expectedIdentityFingerprint: request.expectedIdentityFingerprint,
                    isAutoEnroll: mode.isAutoEnroll,
                    raceToken: raceToken,
                    isUpgradeProbe: isUpgradeProbe,
                    continuation: continuation
                )
                switch request.endpoint {
                case .hostPort:
                    guard let resolved, resolved.addressKind.usesNoiseTCPTransport else {
                        cancel(id, error: AttemptFailure(error: .connectionFailed, stage: .dnsResolution))
                        return
                    }
                    switch mode {
                    case .pair:
                        transport.pair(
                            peerID: peerID, host: resolved.host, port: resolved.port,
                            connectionID: id, hello: request.hello
                        )
                    case .autoEnroll(let fleetKey):
                        transport.autoEnroll(
                            peerID: peerID, host: resolved.host, port: resolved.port,
                            enrollmentKey: fleetKey, connectionID: id, hello: request.hello
                        )
                    case .connect:
                        transport.connect(
                            peerID: peerID, host: resolved.host, port: resolved.port,
                            connectionID: id, hello: request.hello,
                            raceToken: raceToken,
                            allowsUpgradeOfReadyConnection: isUpgradeProbe
                        )
                    }
                case .bonjour(let name, let type, let domain):
                    switch mode {
                    case .pair:
                        transport.pair(
                            peerID: peerID, serviceName: name, type: type, domain: domain,
                            connectionID: id, hello: request.hello
                        )
                    case .autoEnroll(let fleetKey):
                        transport.autoEnroll(
                            peerID: peerID, serviceName: name, type: type, domain: domain,
                            enrollmentKey: fleetKey, connectionID: id, hello: request.hello
                        )
                    case .connect:
                        transport.connect(
                            peerID: peerID, serviceName: name, type: type, domain: domain,
                            connectionID: id, hello: request.hello,
                            raceToken: raceToken,
                            allowsUpgradeOfReadyConnection: isUpgradeProbe
                        )
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id, error: CancellationError()) }
        }
    }

    private func cancel(_ id: DroneConnectionID, error: any Error) {
        guard let pending = pendingConnections.removeValue(forKey: id) else { return }
        if let attemptFailure = error as? AttemptFailure, let stage = attemptFailure.stage {
            lastConnectStages[pending.peerID.rawValue] = stage
        }
        router.remove(id)
        transport.disconnect(id)
        pending.continuation.resume(throwing: error)
    }

    func revoke(droneID: UUID) async throws {
        lastResolvedEndpoints.removeValue(forKey: droneID)
        lastConnectStages.removeValue(forKey: droneID)
        var breaker = authCircuitBreakers[droneID] ?? DroneAuthCircuitBreaker()
        breaker.trip(error: .revoked, fingerprint: nil, at: .now)
        authCircuitBreakers[droneID] = breaker
        let peerID = DronePeerID(rawValue: droneID)
        for (id, pending) in pendingConnections where pending.peerID == peerID {
            cancel(id, error: DroneTransportError.revoked)
        }
        for connection in Array(connections.values) where connection.peerID == peerID {
            connection.close()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            transport.revoke(peerID) { result in
                switch result {
                case .success: continuation.resume()
                case .failure: continuation.resume(throwing: DroneTransportError.revocationFailed)
                }
            }
        }
    }

    func resolvePairing(requestID: UUID, approved: Bool) {
        transport.resolvePairing(requestID: requestID, approved: approved)
    }

    private func handle(_ event: DroneTransportEvent) {
        switch event {
        case .listening:
            break
        case .connecting:
            break
        case .connected(let id, let peerID, let hello):
            guard let pending = pendingConnections.removeValue(forKey: id), pending.peerID == peerID else {
                router.remove(id)
                transport.disconnect(id)
                return
            }
            do {
                guard let key = try pairingStore.pinnedKey(for: peerID) else {
                    throw DroneTransportError.unauthorized
                }
                let fingerprint = key.rawRepresentation.base64EncodedString()
                let verifiedKeyRotation = transport.consumeVerifiedKeyRotation(for: id)
                if let expected = pending.expectedIdentityFingerprint,
                   expected != fingerprint,
                   !verifiedKeyRotation {
                    throw DroneTransportError.identityMismatch
                }
                let peer = DroneAuthenticatedPeer(
                    identityFingerprint: fingerprint,
                    hardware: DroneHardwarePresentation(
                        model: hello.hardwareModel ?? "",
                        processor: hello.processor ?? ""
                    ),
                    hello: hello,
                    authenticatedViaFleetEnrollment: pending.isAutoEnroll,
                    verifiedKeyRotation: verifiedKeyRotation
                )
                try peer.validate()
                if let expected = pending.expectedIdentityFingerprint,
                   peer.identityFingerprint != expected,
                   !pending.isAutoEnroll {
                    throw DroneTransportError.identityMismatch
                }
                lastConnectStages.removeValue(forKey: peerID.rawValue)
                let router = self.router
                let initialRoute = transport.routeSnapshot(for: id)
                let connection = DroneLANConnection(
                    transport: transport,
                    id: id,
                    peer: peer,
                    peerID: peerID,
                    initialRouteSnapshot: initialRoute,
                    onClose: { [weak self] in
                        router.remove(id)
                        Task { @MainActor in self?.connections.removeValue(forKey: id) }
                    }
                )
                connections[id] = connection
                router.register(connection, for: id)
                pending.continuation.resume(returning: connection)
            } catch {
                router.remove(id)
                transport.disconnect(id)
                pending.continuation.resume(throwing: error)
            }
        case .envelope(let id, _, let envelope):
            router.deliver(envelope, for: id)
        case .viabilityChanged, .betterPathAvailable:
            break
        case .pairingRequired(let request):
            // Controller approval IDs identify the exact local connection. Ignore
            // late events from a canceled attempt even when the peer is the same.
            let id = DroneConnectionID(rawValue: request.id)
            guard let pending = pendingConnections[id], pending.peerID == request.peerID else { return }
            let expected = pending.expectedIdentityFingerprint
            guard !request.isKeyChange, expected == nil || expected == request.peerPublicKey.base64EncodedString() else {
                cancel(id, error: DroneTransportError.identityMismatch)
                return
            }
            pendingConnections[id]?.requestedApproval = true
            onPairingRequest?(request)
        case .disconnected(let id, _):
            let stage = router.takeFailureStage(for: id) ?? transport.failureStage(for: id)
            router.remove(id)
            connections[id]?.close()
            if let pending = pendingConnections.removeValue(forKey: id) {
                if let stage {
                    lastConnectStages[pending.peerID.rawValue] = stage
                }
                let issue: DroneTransportError = pending.requestedApproval ? .pairingRequired : .disconnected
                pending.continuation.resume(throwing: AttemptFailure(error: issue, stage: stage))
            }
        case .failed(let id, let failure):
            // Listener/global events must not terminate unrelated controller attempts.
            guard let id else { return }
            let stage = router.takeFailureStage(for: id) ?? transport.failureStage(for: id)
            router.remove(id)
            connections[id]?.close()
            let endedPairing = failure == .disconnected && pendingConnections[id]?.requestedApproval == true
            let transportError = endedPairing ? .pairingRequired : Self.error(for: failure)
            cancel(id, error: AttemptFailure(error: transportError, stage: stage))
        }
    }

    private static func error(for failure: DroneTransportFailure) -> DroneTransportError {
        switch failure {
        case .invalidRole, .storage, .protocolViolation: .remoteRejected
        case .invalidBonjourInstance: .connectionFailed
        case .pairingNotFound, .peerNotPaired: .pairingRequired
        case .peerRevoked: .revoked
        case .connectionLimit: .busy
        case .authentication: .unauthorized
        case .identityMismatch: .identityMismatch
        case .timedOut: .timedOut
        case .disconnected: .disconnected
        }
    }
}

/// Lock-protected router so incoming `.envelope` and route events bypass `@MainActor`
/// completely while preserving strict TCP FIFO ordering across connection setup.
private final class ConnectionRouter: @unchecked Sendable {
    private static let maxPendingPerConnection = 256
    private let lock = NSLock()
    private var connections: [DroneConnectionID: DroneLANConnection] = [:]
    private var pendingEnvelopes: [DroneConnectionID: [DroneEnvelope]] = [:]
    private var pendingRoutes: [DroneConnectionID: DroneTransportRouteSnapshot] = [:]
    private var pendingRTTs: [DroneConnectionID: DroneRTTSample] = [:]
    private var failureStages: [DroneConnectionID: DroneConnectStage] = [:]

    func register(_ connection: DroneLANConnection, for id: DroneConnectionID) {
        let (queued, bufferedRoute, bufferedRTT): (
            [DroneEnvelope]?,
            DroneTransportRouteSnapshot?,
            DroneRTTSample?
        ) = lock.withLock {
            connections[id] = connection
            return (
                pendingEnvelopes.removeValue(forKey: id),
                pendingRoutes.removeValue(forKey: id),
                pendingRTTs.removeValue(forKey: id)
            )
        }
        if let bufferedRoute {
            connection.updateRoute(bufferedRoute)
        }
        if let bufferedRTT {
            connection.updateRTT(bufferedRTT)
        }
        if let queued {
            for envelope in queued {
                connection.receive(envelope)
            }
        }
    }

    func remove(_ id: DroneConnectionID) {
        lock.withLock {
            connections.removeValue(forKey: id)
            pendingEnvelopes.removeValue(forKey: id)
            pendingRoutes.removeValue(forKey: id)
            pendingRTTs.removeValue(forKey: id)
            failureStages.removeValue(forKey: id)
        }
    }

    func deliver(_ envelope: DroneEnvelope, for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock {
            if let connection = connections[id] { return connection }
            var pending = pendingEnvelopes[id] ?? []
            if pending.count < Self.maxPendingPerConnection {
                pending.append(envelope)
                pendingEnvelopes[id] = pending
            }
            return nil
        }
        target?.receive(envelope)
    }

    func deliverRouteUpdate(_ snapshot: DroneTransportRouteSnapshot, for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock {
            if let connection = connections[id] { return connection }
            pendingRoutes[id] = snapshot
            return nil
        }
        target?.updateRoute(snapshot)
    }

    func deliverBetterPathAvailable(for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock { connections[id] }
        target?.notifyBetterPathAvailable()
    }

    func deliverViabilityChanged(_ isViable: Bool, for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock { connections[id] }
        target?.notifyViabilityChanged(isViable)
    }

    func deliverRTTUpdate(_ sample: DroneRTTSample, for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock {
            if let connection = connections[id] { return connection }
            pendingRTTs[id] = sample
            return nil
        }
        target?.updateRTT(sample)
    }

    func recordFailureStage(_ stage: DroneConnectStage, for id: DroneConnectionID) {
        lock.withLock { failureStages[id] = stage }
    }

    func takeFailureStage(for id: DroneConnectionID) -> DroneConnectStage? {
        lock.withLock { failureStages.removeValue(forKey: id) }
    }
}

private final class DroneLANConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    let peerID: DronePeerID

    private let transport: DroneLANTransport
    private let id: DroneConnectionID
    private let onClose: @Sendable () -> Void
    private let lock = NSLock()
    private var currentRouteSnapshot: DroneTransportRouteSnapshot?
    private var currentRTTSample: DroneRTTSample?
    private var routeUpdateHandler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?
    private var betterPathHandler: (@Sendable () -> Void)?
    private var viabilityHandler: (@Sendable (Bool) -> Void)?
    private var rttUpdateHandler: (@Sendable (DroneRTTSample) -> Void)?
    private var queue: [DroneEnvelope?] = []
    private var head = 0
    private var queuedCount = 0
    private var waiter: CheckedContinuation<DroneEnvelope, any Error>?
    private var closed = false

    var routeSnapshot: DroneTransportRouteSnapshot? {
        lock.withLock { currentRouteSnapshot }
    }

    var managesTransportKeepalive: Bool { true }

    var latestRTTSample: DroneRTTSample? {
        lock.withLock { currentRTTSample }
    }

    init(
        transport: DroneLANTransport,
        id: DroneConnectionID,
        peer: DroneAuthenticatedPeer,
        peerID: DronePeerID,
        initialRouteSnapshot: DroneTransportRouteSnapshot? = nil,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.transport = transport
        self.id = id
        self.peer = peer
        self.peerID = peerID
        self.currentRouteSnapshot = initialRouteSnapshot
        self.onClose = onClose
    }

    func setOnRouteUpdate(_ handler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?) {
        let existing: DroneTransportRouteSnapshot? = lock.withLock {
            guard !closed else { return nil }
            routeUpdateHandler = handler
            return currentRouteSnapshot
        }
        if let handler, let existing {
            handler(existing)
        }
    }

    func setOnBetterPathAvailable(_ handler: (@Sendable () -> Void)?) {
        lock.withLock {
            guard !closed else { return }
            betterPathHandler = handler
        }
    }

    func setOnViabilityChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock {
            guard !closed else { return }
            viabilityHandler = handler
        }
    }

    func setOnRTTUpdate(_ handler: (@Sendable (DroneRTTSample) -> Void)?) {
        let existing: DroneRTTSample? = lock.withLock {
            guard !closed else { return nil }
            rttUpdateHandler = handler
            return currentRTTSample
        }
        if let handler, let existing {
            handler(existing)
        }
    }

    func probeLiveness(timeout: Duration) async -> Bool {
        guard !lock.withLock({ closed }) else { return false }
        return await transport.probeLiveness(on: id, timeout: timeout)
    }

    func updateRoute(_ snapshot: DroneTransportRouteSnapshot) {
        let handler: (@Sendable (DroneTransportRouteSnapshot) -> Void)? = lock.withLock {
            guard !closed else { return nil }
            currentRouteSnapshot = snapshot
            return routeUpdateHandler
        }
        handler?(snapshot)
    }

    func notifyBetterPathAvailable() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard !closed else { return nil }
            return betterPathHandler
        }
        handler?()
    }

    func notifyViabilityChanged(_ isViable: Bool) {
        let handler: (@Sendable (Bool) -> Void)? = lock.withLock {
            guard !closed else { return nil }
            return viabilityHandler
        }
        handler?(isViable)
    }

    func updateRTT(_ sample: DroneRTTSample) {
        let handler: (@Sendable (DroneRTTSample) -> Void)? = lock.withLock {
            guard !closed else { return nil }
            currentRTTSample = sample
            return rttUpdateHandler
        }
        handler?(sample)
    }

    func send(_ envelope: DroneEnvelope) async throws {
        guard !lock.withLock({ closed }) else { throw DroneTransportError.disconnected }
        transport.send(envelope, on: id)
    }

    func receive() async throws -> DroneEnvelope {
        if let immediate = popQueuedLocked() {
            return immediate
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resolution: Result<DroneEnvelope, any Error>? = lock.withLock {
                    if let envelope = dequeueLocked() { return .success(envelope) }
                    if closed { return .failure(DroneTransportError.disconnected) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiter = continuation
                    return nil
                }
                if let resolution {
                    continuation.resume(with: resolution)
                }
            }
        } onCancel: {
            let pending: CheckedContinuation<DroneEnvelope, any Error>? = lock.withLock {
                defer { waiter = nil }
                return waiter
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    func receive(_ envelope: DroneEnvelope) {
        let pending: CheckedContinuation<DroneEnvelope, any Error>? = lock.withLock {
            guard !closed else { return nil }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            enqueueLocked(envelope)
            return nil
        }
        pending?.resume(returning: envelope)
    }

    func close() {
        closeInternal(graceful: false)
    }

    func closeGracefully() {
        closeInternal(graceful: true)
    }

    private func closeInternal(graceful: Bool) {
        let (wasClosed, pending): (Bool, CheckedContinuation<DroneEnvelope, any Error>?) = lock.withLock {
            guard !closed else { return (true, nil) }
            closed = true
            routeUpdateHandler = nil
            betterPathHandler = nil
            viabilityHandler = nil
            rttUpdateHandler = nil
            queue.removeAll(keepingCapacity: false)
            head = 0
            queuedCount = 0
            let waiter = self.waiter
            self.waiter = nil
            return (false, waiter)
        }
        pending?.resume(throwing: DroneTransportError.disconnected)
        guard !wasClosed else { return }
        if graceful {
            transport.disconnectGracefully(id)
        } else {
            transport.disconnect(id)
        }
        onClose()
    }

    private func popQueuedLocked() -> DroneEnvelope? {
        lock.withLock { dequeueLocked() }
    }

    private func enqueueLocked(_ envelope: DroneEnvelope) {
        if queuedCount == queue.count {
            let newCapacity = max(16, queue.count * 2)
            var grown = [DroneEnvelope?](repeating: nil, count: newCapacity)
            if queuedCount > 0 {
                let mask = queue.count - 1
                for offset in 0 ..< queuedCount {
                    grown[offset] = queue[(head + offset) & mask]
                }
            }
            queue = grown
            head = 0
        }
        let mask = queue.count - 1
        queue[(head + queuedCount) & mask] = envelope
        queuedCount += 1
    }

    private func dequeueLocked() -> DroneEnvelope? {
        guard queuedCount > 0 else { return nil }
        let mask = queue.count - 1
        let envelope = queue[head]
        queue[head] = nil
        head = (head + 1) & mask
        queuedCount -= 1
        return envelope
    }
}
