import Foundation

@MainActor
final class DroneLANTransportFactory: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?

    private let transport: DroneLANTransport
    private let identityStore: DroneIdentityStore
    nonisolated(unsafe) private let pairingStore: DronePairingStore
    private let enrollmentKeyStore: DroneFleetEnrollmentKeyStore?
    private let tailscaleResolver: DroneTailscaleResolver?
    private let router = ConnectionRouter()
    private let pendingAttempts = PendingAttemptStore()
    private(set) var lastResolvedEndpoints: [UUID: DroneResolvedEndpoint] = [:]

    private struct AttemptFailure: Error {
        let error: DroneTransportError
        let stage: DroneConnectStage?
    }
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
            guard let self else { return }
            switch event {
            case .envelope(let id, _, let envelope):
                router.deliver(envelope, for: id)
            case .connected(let id, let peerID, let hello):
                self.handleConnectedSynchronously(id: id, peerID: peerID, hello: hello)
            case .pairingRequired(let request):
                self.handlePairingRequiredSynchronously(request)
            case .disconnected(let id, _):
                self.handleDisconnectedSynchronously(id: id)
            case .failed(let id, let failure):
                self.handleFailedSynchronously(id: id, failure: failure)
            case .listening, .connecting, .viabilityChanged, .betterPathAvailable:
                break
            }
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
        pendingAttempts.lastStage(for: droneID)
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
        let retired = pendingAttempts.takeStale(
            for: peerID,
            keepRaceToken: effectiveRaceToken,
            keepNonUpgrade: effectiveUpgrade
        )
        for (id, pending) in retired {
            router.remove(id)
            transport.disconnect(id)
            pending.continuation.resume(throwing: CancellationError())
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
        let attempts = pendingAttempts
        let router = self.router
        let transport = self.transport
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                attempts.insert(
                    PendingAttemptStore.PendingConnection(
                        peerID: peerID,
                        expectedIdentityFingerprint: request.expectedIdentityFingerprint,
                        isAutoEnroll: mode.isAutoEnroll,
                        raceToken: raceToken,
                        isUpgradeProbe: isUpgradeProbe,
                        continuation: continuation
                    ),
                    for: id
                )
                switch request.endpoint {
                case .hostPort:
                    guard let resolved, resolved.addressKind.usesNoiseTCPTransport else {
                        self.cancelPendingSynchronously(
                            id,
                            error: AttemptFailure(error: .connectionFailed, stage: .dnsResolution)
                        )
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
            if let pending = attempts.take(id) {
                router.remove(id)
                transport.disconnect(id)
                pending.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func revoke(droneID: UUID) async throws {
        lastResolvedEndpoints.removeValue(forKey: droneID)
        pendingAttempts.clearStage(for: droneID)
        var breaker = authCircuitBreakers[droneID] ?? DroneAuthCircuitBreaker()
        breaker.trip(error: .revoked, fingerprint: nil, at: .now)
        authCircuitBreakers[droneID] = breaker
        let peerID = DronePeerID(rawValue: droneID)
        for (id, pending) in pendingAttempts.takeAll(for: peerID) {
            router.remove(id)
            transport.disconnect(id)
            pending.continuation.resume(throwing: DroneTransportError.revoked)
        }
        for connection in router.connections(for: peerID) {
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

    // MARK: - Synchronous Off-MainActor Connection Event Registration

    /// Registers `DroneLANConnection` with `ConnectionRouter` synchronously inside
    /// `DroneLANTransport.onEvent(.connected)` — strictly BEFORE `didAuthenticate`
    /// resumes TCP reads on `state.ioQueue` — eliminating `maxPendingPerConnection`
    /// early-frame drop races completely.
    nonisolated private func handleConnectedSynchronously(
        id: DroneConnectionID,
        peerID: DronePeerID,
        hello: DroneHello
    ) {
        guard let pending = pendingAttempts.take(id), pending.peerID == peerID else {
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
            pendingAttempts.clearStage(for: peerID.rawValue)
            let router = self.router
            let initialRoute = transport.routeSnapshot(for: id)
            let connection = DroneLANConnection(
                transport: transport,
                id: id,
                peer: peer,
                peerID: peerID,
                initialRouteSnapshot: initialRoute,
                onClose: {
                    router.remove(id)
                }
            )
            router.register(connection, for: id)
            pending.continuation.resume(returning: connection)
        } catch {
            router.remove(id)
            transport.disconnect(id)
            pending.continuation.resume(throwing: error)
        }
    }

    nonisolated private func handlePairingRequiredSynchronously(_ request: DronePairingRequest) {
        let id = DroneConnectionID(rawValue: request.id)
        switch pendingAttempts.evaluatePairingRequest(request, for: id) {
        case .ignore:
            return
        case .identityMismatch(let pending):
            pendingAttempts.setStage(.noiseHandshake, for: pending.peerID.rawValue)
            router.remove(id)
            transport.disconnect(id)
            pending.continuation.resume(
                throwing: AttemptFailure(error: .identityMismatch, stage: .noiseHandshake)
            )
        case .promptOwner:
            Task { @MainActor [weak self] in
                self?.onPairingRequest?(request)
            }
        }
    }

    nonisolated private func handleDisconnectedSynchronously(id: DroneConnectionID) {
        let stage = router.takeFailureStage(for: id) ?? transport.failureStage(for: id)
        let activeConnection = router.removeAndReturn(id)
        activeConnection?.close()
        if let pending = pendingAttempts.take(id) {
            if let stage {
                pendingAttempts.setStage(stage, for: pending.peerID.rawValue)
            }
            let issue: DroneTransportError = pending.requestedApproval ? .pairingRequired : .disconnected
            pending.continuation.resume(throwing: AttemptFailure(error: issue, stage: stage))
        }
    }

    nonisolated private func handleFailedSynchronously(
        id: DroneConnectionID?,
        failure: DroneTransportFailure
    ) {
        // Listener/global events must not terminate unrelated controller attempts.
        guard let id else { return }
        let stage = router.takeFailureStage(for: id) ?? transport.failureStage(for: id)
        let activeConnection = router.removeAndReturn(id)
        activeConnection?.close()
        if let pending = pendingAttempts.take(id) {
            if let stage {
                pendingAttempts.setStage(stage, for: pending.peerID.rawValue)
            }
            let endedPairing = failure == .disconnected && pending.requestedApproval
            let transportError = endedPairing ? .pairingRequired : Self.error(for: failure)
            transport.disconnect(id)
            pending.continuation.resume(throwing: AttemptFailure(error: transportError, stage: stage))
        }
    }

    nonisolated private func cancelPendingSynchronously(_ id: DroneConnectionID, error: any Error) {
        guard let pending = pendingAttempts.take(id) else { return }
        if let attemptFailure = error as? AttemptFailure, let stage = attemptFailure.stage {
            pendingAttempts.setStage(stage, for: pending.peerID.rawValue)
        }
        router.remove(id)
        transport.disconnect(id)
        pending.continuation.resume(throwing: error)
    }

    nonisolated private static func error(for failure: DroneTransportFailure) -> DroneTransportError {
        switch failure {
        case .invalidRole, .storage, .protocolViolation: .remoteRejected
        case .invalidBonjourInstance: .connectionFailed
        case .pairingNotFound, .peerNotPaired: .pairingRequired
        case .peerRevoked: .revoked
        case .connectionLimit: .busy
        case .authentication: .unauthorized
        case .postQuantumRequired: .incompatible
        case .identityMismatch: .identityMismatch
        case .timedOut: .timedOut
        case .disconnected: .disconnected
        }
    }
}

/// Lock-protected pending connect/pair attempt table enabling synchronous
/// `ConnectionRouter` registration on `.connected` before TCP reads resume.
private final class PendingAttemptStore: @unchecked Sendable {
    struct PendingConnection {
        let peerID: DronePeerID
        let expectedIdentityFingerprint: String?
        let isAutoEnroll: Bool
        let raceToken: UUID?
        let isUpgradeProbe: Bool
        let continuation: CheckedContinuation<any DroneConnection, any Error>
        var requestedApproval = false
    }

    enum PairingEvaluation {
        case ignore
        case identityMismatch(PendingConnection)
        case promptOwner
    }

    private let lock = NSLock()
    private var entries: [DroneConnectionID: PendingConnection] = [:]
    private var stagesByDrone: [UUID: DroneConnectStage] = [:]

    func insert(_ pending: PendingConnection, for id: DroneConnectionID) {
        lock.withLock { entries[id] = pending }
    }

    func take(_ id: DroneConnectionID) -> PendingConnection? {
        lock.withLock { entries.removeValue(forKey: id) }
    }

    func takeStale(
        for peerID: DronePeerID,
        keepRaceToken: UUID?,
        keepNonUpgrade: Bool
    ) -> [(DroneConnectionID, PendingConnection)] {
        lock.withLock {
            var removed: [(DroneConnectionID, PendingConnection)] = []
            for (id, pending) in entries where pending.peerID == peerID {
                if let keepRaceToken, pending.raceToken == keepRaceToken { continue }
                if keepNonUpgrade, !pending.isUpgradeProbe { continue }
                removed.append((id, pending))
            }
            for (id, _) in removed {
                entries.removeValue(forKey: id)
            }
            return removed
        }
    }

    func takeAll(for peerID: DronePeerID) -> [(DroneConnectionID, PendingConnection)] {
        lock.withLock {
            var removed: [(DroneConnectionID, PendingConnection)] = []
            for (id, pending) in entries where pending.peerID == peerID {
                removed.append((id, pending))
            }
            for (id, _) in removed {
                entries.removeValue(forKey: id)
            }
            return removed
        }
    }

    func evaluatePairingRequest(
        _ request: DronePairingRequest,
        for id: DroneConnectionID
    ) -> PairingEvaluation {
        lock.withLock {
            guard var pending = entries[id], pending.peerID == request.peerID else {
                return .ignore
            }
            let expected = pending.expectedIdentityFingerprint
            guard !request.isKeyChange,
                  expected == nil || expected == request.peerPublicKey.base64EncodedString()
            else {
                entries.removeValue(forKey: id)
                return .identityMismatch(pending)
            }
            pending.requestedApproval = true
            entries[id] = pending
            return .promptOwner
        }
    }

    func setStage(_ stage: DroneConnectStage, for droneID: UUID) {
        lock.withLock { stagesByDrone[droneID] = stage }
    }

    func clearStage(for droneID: UUID) {
        lock.withLock { _ = stagesByDrone.removeValue(forKey: droneID) }
    }

    func lastStage(for droneID: UUID) -> DroneConnectStage? {
        lock.withLock { stagesByDrone[droneID] }
    }
}

/// Lock-protected router delivering incoming `.envelope` and route events off
/// `@MainActor`. Connections are registered synchronously inside `.connected`
/// before TCP reads resume, eliminating early-frame pending drop queues.
private final class ConnectionRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [DroneConnectionID: DroneLANConnection] = [:]
    private var pendingRoutes: [DroneConnectionID: DroneTransportRouteSnapshot] = [:]
    private var pendingRTTs: [DroneConnectionID: DroneRTTSample] = [:]
    private var failureStages: [DroneConnectionID: DroneConnectStage] = [:]

    func register(_ connection: DroneLANConnection, for id: DroneConnectionID) {
        let (bufferedRoute, bufferedRTT): (DroneTransportRouteSnapshot?, DroneRTTSample?) = lock.withLock {
            connections[id] = connection
            return (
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
    }

    func remove(_ id: DroneConnectionID) {
        lock.withLock {
            connections.removeValue(forKey: id)
            pendingRoutes.removeValue(forKey: id)
            pendingRTTs.removeValue(forKey: id)
            failureStages.removeValue(forKey: id)
        }
    }

    func removeAndReturn(_ id: DroneConnectionID) -> DroneLANConnection? {
        lock.withLock {
            pendingRoutes.removeValue(forKey: id)
            pendingRTTs.removeValue(forKey: id)
            failureStages.removeValue(forKey: id)
            return connections.removeValue(forKey: id)
        }
    }

    func connections(for peerID: DronePeerID) -> [DroneLANConnection] {
        lock.withLock {
            connections.values.filter { $0.peerID == peerID }
        }
    }

    func deliver(_ envelope: DroneEnvelope, for id: DroneConnectionID) {
        let target: DroneLANConnection? = lock.withLock { connections[id] }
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

/// Authenticated LAN/Tailscale connection wrapping `DroneLANTransport` with
/// `.contentProcessed` bulk send backpressure and a bounded 4 MiB / 1,024-frame
/// receive ring that pauses/resumes `NWConnection` reads at high/low watermarks.
private final class DroneLANConnection: DroneConnection, @unchecked Sendable {
    static let maxBufferedBytes = 4 * 1_024 * 1_024
    static let maxBufferedFrames = 1_024
    static let lowWatermarkBytes = maxBufferedBytes / 2
    static let lowWatermarkFrames = maxBufferedFrames / 2

    private struct QueuedEntry {
        let envelope: DroneEnvelope
        let estimatedBytes: Int
    }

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
    private var queue: [QueuedEntry?] = []
    private var head = 0
    private var queuedCount = 0
    private var queuedBytes = 0
    private var readsPaused = false
    private var waiter: CheckedContinuation<DroneEnvelope, any Error>?
    private var closed = false

    var routeSnapshot: DroneTransportRouteSnapshot? {
        lock.withLock { currentRouteSnapshot }
    }

    var managesTransportKeepalive: Bool { true }

    var latestRTTSample: DroneRTTSample? {
        lock.withLock { currentRTTSample }
    }

    var recommendedBulkChunkBytes: Int {
        transport.recommendedBulkChunkBytes(for: id)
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

    func recordPassiveRTT(_ rttSeconds: Double, throughputBytesPerSec: Double?) {
        transport.recordPassiveRTT(rttSeconds, throughputBytesPerSec: throughputBytesPerSec, for: id)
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
        do {
            try await transport.sendAsync(envelope, on: id)
        } catch DroneTransportFailure.disconnected {
            throw DroneTransportError.disconnected
        }
    }

    func receive() async throws -> DroneEnvelope {
        let fast = popQueuedWithResumeFlag()
        if fast.shouldResumeReads {
            transport.setReadPaused(false, for: id)
        }
        if let immediate = fast.envelope {
            return immediate
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let outcome: (resolution: Result<DroneEnvelope, any Error>?, shouldResumeReads: Bool) = lock.withLock {
                    if let envelope = dequeueLocked() {
                        let resume = checkResumeReadsLocked()
                        return (.success(envelope), resume)
                    }
                    if closed { return (.failure(DroneTransportError.disconnected), false) }
                    if Task.isCancelled { return (.failure(CancellationError()), false) }
                    waiter = continuation
                    return (nil, false)
                }
                if outcome.shouldResumeReads {
                    transport.setReadPaused(false, for: id)
                }
                if let resolution = outcome.resolution {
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
        let outcome: (waiter: CheckedContinuation<DroneEnvelope, any Error>?, shouldPauseReads: Bool) = lock.withLock {
            guard !closed else { return (nil, false) }
            if let waiter {
                self.waiter = nil
                return (waiter, false)
            }
            enqueueLocked(envelope)
            let shouldPause: Bool
            if !readsPaused, queuedBytes >= Self.maxBufferedBytes || queuedCount >= Self.maxBufferedFrames {
                readsPaused = true
                shouldPause = true
            } else {
                shouldPause = false
            }
            return (nil, shouldPause)
        }
        if outcome.shouldPauseReads {
            transport.setReadPaused(true, for: id)
        }
        outcome.waiter?.resume(returning: envelope)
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
            queuedBytes = 0
            readsPaused = false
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

    private func popQueuedWithResumeFlag() -> (envelope: DroneEnvelope?, shouldResumeReads: Bool) {
        lock.withLock {
            guard let envelope = dequeueLocked() else { return (nil, false) }
            return (envelope, checkResumeReadsLocked())
        }
    }

    private func checkResumeReadsLocked() -> Bool {
        guard readsPaused,
              queuedBytes <= Self.lowWatermarkBytes,
              queuedCount <= Self.lowWatermarkFrames
        else { return false }
        readsPaused = false
        return true
    }

    private func enqueueLocked(_ envelope: DroneEnvelope) {
        if queuedCount == queue.count {
            let newCapacity = max(16, queue.count * 2)
            var grown = [QueuedEntry?](repeating: nil, count: newCapacity)
            if queuedCount > 0 {
                let mask = queue.count - 1
                for offset in 0 ..< queuedCount {
                    grown[offset] = queue[(head + offset) & mask]
                }
            }
            queue = grown
            head = 0
        }
        let estimated = envelope.estimatedWireBytes
        let mask = queue.count - 1
        queue[(head + queuedCount) & mask] = QueuedEntry(envelope: envelope, estimatedBytes: estimated)
        queuedCount += 1
        queuedBytes += estimated
    }

    private func dequeueLocked() -> DroneEnvelope? {
        guard queuedCount > 0 else { return nil }
        let mask = queue.count - 1
        guard let entry = queue[head] else { return nil }
        queue[head] = nil
        head = (head + 1) & mask
        queuedCount -= 1
        queuedBytes = max(0, queuedBytes - entry.estimatedBytes)
        return entry.envelope
    }
}
