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
        let continuation: CheckedContinuation<any DroneConnection, any Error>
        var requestedApproval = false
    }
    private var pendingConnections: [DroneConnectionID: PendingConnection] = [:]
    private var connections: [DroneConnectionID: DroneLANConnection] = [:]
    private(set) var lastResolvedEndpoints: [UUID: DroneResolvedEndpoint] = [:]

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

    func activeFleetTag() -> String? {
        guard let enrollmentKeyStore, let key = try? enrollmentKeyStore.load() else { return nil }
        return DroneFleetEnrollment.fleetTag(for: key)
    }

    func resolveEndpoint(_ endpoint: DroneEndpoint) async throws -> DroneResolvedEndpoint? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let tailnetDomain: String? = if let tailscaleResolver {
            await tailscaleResolver.tailnetDomain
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
        // Retire the old pending attempt before enqueueing its replacement.
        for (id, pending) in pendingConnections where pending.peerID == peerID {
            cancel(id, error: CancellationError())
        }
        if let normalizedHostPort {
            lastResolvedEndpoints[request.droneID] = normalizedHostPort
        } else {
            lastResolvedEndpoints.removeValue(forKey: request.droneID)
        }
        let fleetKey = try? enrollmentKeyStore?.load()
        if request.requestPairing {
            return try await attempt(request, resolved: normalizedHostPort, mode: .pair)
        }
        if request.autoEnroll, existingPin == nil, let fleetKey {
            return try await attempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
        }
        guard let existingPin else {
            return try await attempt(request, resolved: normalizedHostPort, mode: .pair)
        }
        do {
            return try await attempt(request, resolved: normalizedHostPort, mode: .connect)
        } catch DroneTransportError.disconnected {
            try Task.checkCancellation()
            if request.expectedIdentityFingerprint == nil {
                // Pilot saves its pin on local approval. If the worker never confirmed,
                // an ordinary reconnect closes before the first authenticated hello.
                // Offer one new two-sided approval, only for the original identity.
                guard try pairingStore.pinnedKey(for: peerID)?.rawRepresentation == existingPin.rawRepresentation else {
                    throw DroneTransportError.identityMismatch
                }
                if let fleetKey, request.autoEnroll {
                    return try await attempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
                }
                return try await attempt(request, resolved: normalizedHostPort, mode: .pair)
            }
            if let fleetKey {
                // A verified Drone may have been reset and re-enrolled with our fleet
                // token. Probe silently with BLAUDRONEPAIR2 (non-enrolled or rogue peers
                // reject without prompting and without touching the saved pin).
                do {
                    return try await attempt(request, resolved: normalizedHostPort, mode: .autoEnroll(fleetKey))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw DroneTransportError.disconnected
                }
            }
            throw DroneTransportError.disconnected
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
        _ request: DroneTransportRequest, resolved: DroneResolvedEndpoint?, mode: AttemptMode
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
                    peerID: peerID, expectedIdentityFingerprint: request.expectedIdentityFingerprint,
                    isAutoEnroll: mode.isAutoEnroll,
                    continuation: continuation
                )
                switch request.endpoint {
                case .hostPort:
                    guard let resolved, resolved.addressKind.usesNoiseTCPTransport else {
                        cancel(id, error: DroneTransportError.connectionFailed)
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
                            connectionID: id, hello: request.hello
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
                            connectionID: id, hello: request.hello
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
        router.remove(id)
        transport.disconnect(id)
        pending.continuation.resume(throwing: error)
    }

    func revoke(droneID: UUID) async throws {
        lastResolvedEndpoints.removeValue(forKey: droneID)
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
                let peer = DroneAuthenticatedPeer(
                    identityFingerprint: key.rawRepresentation.base64EncodedString(),
                    hardware: DroneHardwarePresentation(
                        model: hello.hardwareModel ?? "",
                        processor: hello.processor ?? ""
                    ),
                    hello: hello,
                    authenticatedViaFleetEnrollment: pending.isAutoEnroll
                )
                try peer.validate()
                let router = self.router
                let connection = DroneLANConnection(
                    transport: transport,
                    id: id,
                    peer: peer,
                    peerID: peerID,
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
            router.remove(id)
            connections[id]?.close()
            if let pending = pendingConnections.removeValue(forKey: id) {
                let issue: DroneTransportError = pending.requestedApproval ? .pairingRequired : .disconnected
                pending.continuation.resume(throwing: issue)
            }
        case .failed(let id, let failure):
            // Listener/global events must not terminate unrelated controller attempts.
            guard let id else { return }
            router.remove(id)
            connections[id]?.close()
            let endedPairing = failure == .disconnected && pendingConnections[id]?.requestedApproval == true
            cancel(id, error: endedPairing ? .pairingRequired : Self.error(for: failure))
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
        case .timedOut: .timedOut
        case .disconnected: .disconnected
        }
    }
}

/// Lock-protected router so incoming `.envelope` events bypass `@MainActor`
/// completely while preserving strict TCP FIFO ordering across connection setup.
private final class ConnectionRouter: @unchecked Sendable {
    private static let maxPendingPerConnection = 256
    private let lock = NSLock()
    private var connections: [DroneConnectionID: DroneLANConnection] = [:]
    private var pendingEnvelopes: [DroneConnectionID: [DroneEnvelope]] = [:]

    func register(_ connection: DroneLANConnection, for id: DroneConnectionID) {
        let queued: [DroneEnvelope]? = lock.withLock {
            connections[id] = connection
            return pendingEnvelopes.removeValue(forKey: id)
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
}

private final class DroneLANConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    let peerID: DronePeerID

    private let transport: DroneLANTransport
    private let id: DroneConnectionID
    private let onClose: @Sendable () -> Void
    private let lock = NSLock()
    private var queue: [DroneEnvelope?] = []
    private var head = 0
    private var queuedCount = 0
    private var waiter: CheckedContinuation<DroneEnvelope, any Error>?
    private var closed = false

    init(
        transport: DroneLANTransport,
        id: DroneConnectionID,
        peer: DroneAuthenticatedPeer,
        peerID: DronePeerID,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.transport = transport
        self.id = id
        self.peer = peer
        self.peerID = peerID
        self.onClose = onClose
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
        let (wasClosed, pending): (Bool, CheckedContinuation<DroneEnvelope, any Error>?) = lock.withLock {
            guard !closed else { return (true, nil) }
            closed = true
            queue.removeAll(keepingCapacity: false)
            head = 0
            queuedCount = 0
            let waiter = self.waiter
            self.waiter = nil
            return (false, waiter)
        }
        pending?.resume(throwing: DroneTransportError.disconnected)
        guard !wasClosed else { return }
        transport.disconnect(id)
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
