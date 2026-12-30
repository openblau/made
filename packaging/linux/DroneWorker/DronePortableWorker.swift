#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DroneCore
import DronePOSIX
import DroneSupport
import Foundation
#if os(Linux)
import Dispatch
import Glibc
#else
import Darwin
#endif

/// Cross-platform trusted enrollment record for zero-prompt auto-enroll pairing.
public struct DronePortableEnrollmentPolicy: @unchecked Sendable {
    public let controllerID: UUID
    public let publicKey: Curve25519.KeyAgreement.PublicKey
    public let enrollmentKey: Data

    public init(controllerID: UUID, publicKey: Curve25519.KeyAgreement.PublicKey, enrollmentKey: Data) {
        self.controllerID = controllerID
        self.publicKey = publicKey
        self.enrollmentKey = enrollmentKey
    }
}

/// Portable single-user Drone TCP worker running on `DroneNonBlockingPollLoop`
/// (single non-blocking `poll(2)` multiplexed I/O event loop bounded at
/// `maxConnectionsPerWorker = 8`), speaking Made's full wire protocol
/// (`binary.v1`, `binary.v2`, `mux.v1`, `flow.v1`, `rekey.v1`, `keepalive.v1`,
/// `sessionResume.v1`, `terminal.compress.v1`) over pinned Curve25519 Noise IK.
public final class DronePortableWorker: @unchecked Sendable {
    public struct PendingApproval: Equatable, Sendable {
        public let requestID: UUID
        public let controllerID: UUID
        public let verificationCode: String
    }

    private struct TerminalHandle {
        let pty: DronePortablePTY
        var ownerConnectionID: UUID
        var sequence: UInt64 = 0
        var offset: UInt64 = 0
    }

    private struct PipeHandle {
        let pipe: DronePortablePipeProcess
        var ownerConnectionID: UUID
        var sequence: UInt64 = 0
        var offset: UInt64 = 0
        var inputOffset: UInt64 = 0
        var eofSent = false
    }

    private enum PeerPhase {
        case awaitingFirstRecord(connectedAt: ContinuousClock.Instant)
        case awaitingInteractiveApproval(
            requestID: UUID,
            controllerID: UUID,
            candidateKey: Curve25519.KeyAgreement.PublicKey,
            startedAt: ContinuousClock.Instant,
            pendingNoise: Data?
        )
        case awaitingNoiseAfterPairing(connectedAt: ContinuousClock.Instant)
        case ready(PeerSession)
    }

    private final class PeerSession {
        let connectionID: UUID
        let controllerID: UUID
        let peerHello: DronePortableHello
        var channel: DronePortableChannelState
        var resumedFromConnectionID: UUID?
        var lastInboundActivity: ContinuousClock.Instant
        var lastHeartbeatSent: ContinuousClock.Instant
        var waitingOutbound: [DroneWireEnvelope] = []
        var telemetryRequested = false

        init(
            connectionID: UUID,
            controllerID: UUID,
            peerHello: DronePortableHello,
            channel: DronePortableChannelState,
            resumedFromConnectionID: UUID?,
            now: ContinuousClock.Instant = .now
        ) {
            self.connectionID = connectionID
            self.controllerID = controllerID
            self.peerHello = peerHello
            self.channel = channel
            self.resumedFromConnectionID = resumedFromConnectionID
            lastInboundActivity = now
            lastHeartbeatSent = now
        }
    }

    public let paths: DronePaths
    public let workspace: URL
    public let pinStore: DronePortableIdentityAndPinStore
    public let secretStore: DroneLinuxSecretStore
    public let telemetrySampler: DroneHostTelemetrySampler
    private let backend: any DroneTransportBackend
    private let host: String
    private let requestedPort: UInt16
    private let lock = NSLock()
    private let toolQueue = DispatchQueue(label: "app.blau.drone.portable.tools", qos: .userInitiated, attributes: .concurrent)
    private let toolSlots = DispatchSemaphore(value: 8)
    private var pollLoop: DroneNonBlockingPollLoop?
    private var boundPort: UInt16?
    private var fallbackListener: (any DroneTransportListener)?
    private var fallbackAcceptThread: Thread?
    private var running = false
    private var enrollmentPolicies: [DronePortableEnrollmentPolicy] = []
    private var peers: [UUID: PeerPhase] = [:]
    private var pendingApprovals: [UUID: (approval: PendingApproval, connectionID: UUID, key: Curve25519.KeyAgreement.PublicKey, semaphore: DispatchSemaphore?, approved: Bool)] = [:]
    private var resumeTickets = DronePortableResumeTickets()
    private var resumedGenerations: [UUID: UUID] = [:]
    private var retainedAttachments: [UUID: ContinuousClock.Instant] = [:]
    private var activeTerminals: [UUID: TerminalHandle] = [:]
    private var activePipes: [UUID: PipeHandle] = [:]
    private var activeJobsCount = 0

    public init(
        paths: DronePaths,
        workspace: URL,
        host: String = "0.0.0.0",
        port: UInt16 = 0,
        backend: any DroneTransportBackend = DronePOSIXTCPTransportBackend(),
        enrollmentPolicies: [DronePortableEnrollmentPolicy] = []
    ) {
        self.paths = paths
        self.workspace = workspace.standardizedFileURL.resolvingSymlinksInPath()
        pinStore = DronePortableIdentityAndPinStore(paths: paths)
        secretStore = DroneLinuxSecretStore(paths: paths)
        telemetrySampler = DroneHostTelemetrySampler(workspace: self.workspace, state: paths.state)
        self.backend = backend
        self.host = host
        requestedPort = port
        self.enrollmentPolicies = enrollmentPolicies
    }

    public var listeningPort: UInt16? {
        lock.withLock { boundPort ?? fallbackListener?.port }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    public var activeConnectionCount: Int {
        if let loop = lock.withLock({ pollLoop }) {
            return loop.activeConnectionCount
        }
        return lock.withLock { peers.count }
    }

    public var rejectedConnectionCount: Int {
        lock.withLock { pollLoop?.rejectedConnectionCount ?? 0 }
    }

    public func consumeResumedGeneration(for connectionID: UUID) -> UUID? {
        lock.withLock { resumedGenerations.removeValue(forKey: connectionID) }
    }

    public func lastResumedGeneration() -> (connectionID: UUID, previousConnectionID: UUID)? {
        lock.withLock {
            guard let first = resumedGenerations.first else { return nil }
            return (first.key, first.value)
        }
    }

    @discardableResult
    public func start() throws -> UInt16 {
        try paths.prepareWorkerDirectories()
        _ = try pinStore.loadOrCreatePrivateKey()
        _ = try pinStore.loadOrCreateWorkerID()
        let boundListener = try backend.listen(host: host, port: requestedPort)
        let port = boundListener.port

        if let posixListener = boundListener as? DronePOSIXTCPListener {
            let listenFD = posixListener.detachDescriptor()
            let callbacks = DronePollLoopCallbacks(
                onAccept: { [weak self] connID in self?.handlePollAccept(connID) },
                onRecord: { [weak self] connID, record in self?.handlePollRecord(connID, record: record) },
                onClose: { [weak self] connID, unexpected in self?.handlePollClose(connID, unexpected: unexpected) },
                onTick: { [weak self] now in self?.handlePollTick(now) ?? 50 }
            )
            let loop = try DroneNonBlockingPollLoop(
                listenFD: listenFD,
                maxConnections: DronePortableLimits.maxConnectionsPerWorker,
                initialMaxRecordBytes: DroneWireRecordFraming.maxHandshakeBytes,
                callbacks: callbacks
            )
            lock.withLock {
                pollLoop = loop
                boundPort = port
                running = true
            }
            loop.start()
            return port
        }

        // Fallback path for non-POSIX mock listeners in custom tests.
        lock.withLock {
            fallbackListener = boundListener
            boundPort = port
            running = true
        }
        let thread = Thread { [weak self] in
            self?.fallbackAcceptLoop(listener: boundListener)
        }
        thread.name = "app.blau.drone.portable.accept"
        lock.withLock { fallbackAcceptThread = thread }
        thread.start()
        return port
    }

    public func stop() {
        let (loop, activeListener, approvals, terms, pipes) = lock.withLock { () -> (
            DroneNonBlockingPollLoop?,
            (any DroneTransportListener)?,
            [DispatchSemaphore],
            [DronePortablePTY],
            [DronePortablePipeProcess]
        ) in
            running = false
            let currentLoop = pollLoop
            pollLoop = nil
            boundPort = nil
            let currentListener = fallbackListener
            fallbackListener = nil
            peers.removeAll()
            resumeTickets = DronePortableResumeTickets()
            resumedGenerations.removeAll()
            retainedAttachments.removeAll()
            let sems = pendingApprovals.values.compactMap(\.semaphore)
            pendingApprovals.removeAll()
            let ptys = activeTerminals.values.map(\.pty)
            activeTerminals.removeAll()
            let pipeProcs = activePipes.values.map(\.pipe)
            activePipes.removeAll()
            return (currentLoop, currentListener, sems, ptys, pipeProcs)
        }
        loop?.stop()
        activeListener?.close()
        approvals.forEach { $0.signal() }
        terms.forEach { $0.closeAndReap() }
        pipes.forEach { $0.closeAndReap() }
    }

    public func pendingApprovalSummaries() -> [PendingApproval] {
        lock.withLock { pendingApprovals.values.map(\.approval) }
    }

    public func resolvePairing(requestID: UUID, approved: Bool) -> Bool {
        enum Resolution {
            case notFound
            case blocking(Curve25519.KeyAgreement.PublicKey, UUID, DispatchSemaphore)
            case nonBlocking(UUID, Curve25519.KeyAgreement.PublicKey, UUID, Data?)
        }

        let resolution: Resolution = lock.withLock {
            guard var entry = pendingApprovals[requestID] else { return .notFound }
            entry.approved = approved
            if let sem = entry.semaphore {
                pendingApprovals[requestID] = entry
                return .blocking(entry.key, entry.approval.controllerID, sem)
            }
            pendingApprovals.removeValue(forKey: requestID)
            var pendingNoise: Data?
            if case .awaitingInteractiveApproval(_, _, _, _, let buffered) = peers[entry.connectionID] {
                pendingNoise = buffered
                if approved {
                    peers[entry.connectionID] = .awaitingNoiseAfterPairing(connectedAt: .now)
                }
            }
            return .nonBlocking(entry.connectionID, entry.key, entry.approval.controllerID, pendingNoise)
        }

        switch resolution {
        case .notFound:
            return false
        case .blocking(let key, let controllerID, let sem):
            if approved { try? pinStore.pinController(key, for: controllerID) }
            sem.signal()
            return true
        case .nonBlocking(let connID, let key, let controllerID, let pendingNoise):
            guard approved else {
                lock.withLock { pollLoop }?.closeConnection(connID, unexpected: false)
                return true
            }
            do {
                try pinStore.pinController(key, for: controllerID)
                if let pendingNoise {
                    handlePollRecord(connID, record: pendingNoise)
                }
            } catch {
                lock.withLock { pollLoop }?.closeConnection(connID, unexpected: true)
            }
            return true
        }
    }

    public func advertisedHello() throws -> DronePortableHello {
        let workerID = try pinStore.loadOrCreateWorkerID()
        let identity = DroneMachineIdentity.current(configuredName: paths.displayName)
        let harnesses = DroneBootstrapManifest.discoverHarnesses().keys.sorted()
        var caps = DronePortableHello.workerCapabilities
        if paths.permissionsPolicy == "all" || paths.permissionsPolicy?.split(separator: ",").contains("agent") == true {
            caps.append("agent.v1")
            for harness in harnesses { caps.append("harness:\(harness)") }
        }
        let profile = DronePortableWorkerProfile(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            cpuCoreCount: max(1, ProcessInfo.processInfo.processorCount),
            harnesses: harnesses,
            acpAdapters: DroneACPAdapters.available(),
            maxAgentSlots: 4,
            maxJobSlots: 32,
            identityID: workerID
        )
        return DronePortableHello(
            supportedVersions: [1],
            capabilities: caps,
            displayName: identity.displayName,
            hostName: identity.hostName.isEmpty ? nil : identity.hostName,
            hardwareModel: identity.hardwareModel.isEmpty ? nil : identity.hardwareModel,
            processor: identity.processor.isEmpty ? nil : identity.processor,
            workerProfile: profile
        )
    }

    public func currentTelemetry() async -> DronePortableFleetTelemetry {
        let sample = await telemetrySampler.sample()
        let counts = lock.withLock { (activeJobsCount, activeTerminals.count, activePipes.count) }
        return DronePortableFleetTelemetry(
            sample: sample,
            activeJobs: counts.0,
            activeAgentJobs: 0,
            maxAgentSlots: 4,
            liveTerminals: counts.1,
            attachedTerminals: counts.1,
            activePipes: counts.2,
            recentOutput: false
        )
    }

    // MARK: - Non-Blocking poll(2) Event Loop Handlers

    private func handlePollAccept(_ connID: UUID) {
        lock.withLock {
            peers[connID] = .awaitingFirstRecord(connectedAt: .now)
        }
    }

    private func handlePollClose(_ connID: UUID, unexpected: Bool) {
        let (toReapTerms, toReapPipes) = lock.withLock { () -> ([DronePortablePTY], [DronePortablePipeProcess]) in
            let phase = peers.removeValue(forKey: connID)
            pendingApprovals = pendingApprovals.filter { $0.value.connectionID != connID }
            let supportsResume: Bool
            if case .ready(let session) = phase {
                supportsResume = session.channel.negotiated.supportsSessionResume
            } else {
                supportsResume = false
            }
            let retain = unexpected && supportsResume
            resumeTickets.end(connID, lost: retain, now: .now)
            if retain {
                retainedAttachments[connID] = .now + DronePortableLimits.sessionResumeRetention
                return ([], [])
            }
            retainedAttachments.removeValue(forKey: connID)
            var ptys: [DronePortablePTY] = []
            for (sid, handle) in activeTerminals where handle.ownerConnectionID == connID {
                activeTerminals.removeValue(forKey: sid)
                ptys.append(handle.pty)
            }
            var pipes: [DronePortablePipeProcess] = []
            for (sid, handle) in activePipes where handle.ownerConnectionID == connID {
                activePipes.removeValue(forKey: sid)
                pipes.append(handle.pipe)
            }
            return (ptys, pipes)
        }
        toReapTerms.forEach { $0.closeAndReap() }
        toReapPipes.forEach { $0.closeAndReap() }
    }

    private func handlePollRecord(_ connID: UUID, record: Data) {
        guard let loop = lock.withLock({ pollLoop }) else { return }
        let phase = lock.withLock { peers[connID] }
        guard let phase else { return }

        switch phase {
        case .awaitingFirstRecord:
            if let announcement = try? DronePortablePairingAnnouncement.decode(record) {
                handleNonBlockingPairing(announcement, connID: connID, loop: loop)
                return
            }
            completeNonBlockingNoiseHandshake(record, connID: connID, loop: loop)

        case .awaitingInteractiveApproval(let reqID, let controllerID, let candidateKey, let startedAt, let existingNoise):
            guard existingNoise == nil, record.count <= DroneWireRecordFraming.maxHandshakeBytes else {
                loop.closeConnection(connID, unexpected: true)
                return
            }
            lock.withLock {
                peers[connID] = .awaitingInteractiveApproval(
                    requestID: reqID,
                    controllerID: controllerID,
                    candidateKey: candidateKey,
                    startedAt: startedAt,
                    pendingNoise: record
                )
            }

        case .awaitingNoiseAfterPairing:
            completeNonBlockingNoiseHandshake(record, connID: connID, loop: loop)

        case .ready(let session):
            let openResult: Result<DroneWireEnvelope?, any Error> = lock.withLock {
                Result { try session.channel.openEnvelope(record) }
            }
            let envelope: DroneWireEnvelope?
            switch openResult {
            case .failure:
                loop.closeConnection(connID, unexpected: true)
                return
            case .success(let maybe):
                envelope = maybe
            }
            guard let envelope else { return }
            let now = ContinuousClock.now
            let windowViolation = lock.withLock { () -> Bool in
                session.lastInboundActivity = now
                guard session.channel.negotiated.usesFlowControl else { return false }
                if envelope.kind == "windowUpdate" {
                    guard let stream = envelope.requestID,
                          let rawBytes = envelope.body["bytes"]?.intValue,
                          let bytes = Int(exactly: rawBytes),
                          session.channel.flow.applyWindowUpdate(stream: stream, bytes: bytes)
                    else { return true }
                    return false
                }
                if let charge = DronePortableFlowController.creditCharge(for: envelope) {
                    return !session.channel.flow.acceptInbound(stream: charge.stream, bytes: charge.bytes)
                }
                return false
            }
            if windowViolation {
                loop.closeConnection(connID, unexpected: true)
                return
            }
            if envelope.kind == "windowUpdate" {
                drainWaitingOutbound(for: connID, loop: loop)
                return
            }
            if envelope.kind == "sessionEnd" {
                loop.closeConnection(connID, unexpected: false)
                return
            }
            handleNonBlockingEnvelope(envelope, connID: connID, loop: loop)
            // Credit consumed on inbound flow-controlled envelope (coalesced >= 25% / 40 ms).
            let immediateUpdates: [DroneWireEnvelope] = lock.withLock {
                guard session.channel.negotiated.usesFlowControl,
                      let charge = DronePortableFlowController.creditCharge(for: envelope)
                else { return [] }
                return session.channel.flow.recordInboundConsumed(stream: charge.stream, bytes: charge.bytes, now: now)
            }
            for update in immediateUpdates {
                enqueueEnvelope(update, on: connID, loop: loop)
            }
        }
    }

    private func handlePollTick(_ now: ContinuousClock.Instant) -> Int32 {
        guard let loop = lock.withLock({ pollLoop }) else { return 50 }

        var nextSleepMs: Int32 = 100
        var expiredPeers: [UUID] = []
        var heartbeatTargets: [UUID] = []
        var windowUpdatesToSend: [(UUID, DroneWireEnvelope)] = []
        var termsToReap: [DronePortablePTY] = []
        var pipesToReap: [DronePortablePipeProcess] = []
        var readyTermIDs: [(UUID, UUID)] = [] // (sessionID, ownerConnID)
        var readyPipeIDs: [(UUID, UUID)] = []

        lock.withLock {
            resumeTickets.prune(now: now)
            let expiredRetained = retainedAttachments.compactMap { id, expiry in expiry <= now ? id : nil }
            for oldConnID in expiredRetained {
                retainedAttachments.removeValue(forKey: oldConnID)
                for (sid, handle) in activeTerminals where handle.ownerConnectionID == oldConnID {
                    activeTerminals.removeValue(forKey: sid)
                    termsToReap.append(handle.pty)
                }
                for (sid, handle) in activePipes where handle.ownerConnectionID == oldConnID {
                    activePipes.removeValue(forKey: sid)
                    pipesToReap.append(handle.pipe)
                }
            }

            for (connID, phase) in peers {
                switch phase {
                case .awaitingFirstRecord(let connectedAt), .awaitingNoiseAfterPairing(let connectedAt):
                    if now - connectedAt >= .seconds(8) {
                        expiredPeers.append(connID)
                    }
                case .awaitingInteractiveApproval(_, _, _, let startedAt, _):
                    if now - startedAt >= .seconds(120) {
                        expiredPeers.append(connID)
                    }
                case .ready(let session):
                    if session.channel.negotiated.usesFlowControl {
                        let due = session.channel.flow.flushDueWindowUpdates(now: now)
                        for update in due {
                            windowUpdatesToSend.append((connID, update))
                        }
                        if let nextFlush = session.channel.flow.nextFlushDeadline() {
                            let rem = now.duration(to: nextFlush).components
                            let ms = Int32(clamping: max(1, rem.seconds * 1_000 + rem.attoseconds / 1_000_000_000_000_000))
                            nextSleepMs = min(nextSleepMs, ms)
                        }
                    }
                    if now - session.lastInboundActivity >= DronePortableLimits.heartbeatTimeout {
                        expiredPeers.append(connID)
                    } else if now - session.lastHeartbeatSent >= DronePortableLimits.heartbeatInterval {
                        session.lastHeartbeatSent = now
                        heartbeatTargets.append(connID)
                    }
                }
            }

            for (sid, handle) in activeTerminals where peers[handle.ownerConnectionID] != nil {
                readyTermIDs.append((sid, handle.ownerConnectionID))
            }
            for (sid, handle) in activePipes where !handle.eofSent && peers[handle.ownerConnectionID] != nil {
                readyPipeIDs.append((sid, handle.ownerConnectionID))
            }
        }

        termsToReap.forEach { $0.closeAndReap() }
        pipesToReap.forEach { $0.closeAndReap() }
        for connID in expiredPeers {
            loop.closeConnection(connID, unexpected: true)
        }
        for (connID, update) in windowUpdatesToSend {
            enqueueEnvelope(update, on: connID, loop: loop)
        }
        for connID in heartbeatTargets {
            scheduleTelemetryHeartbeat(on: connID)
        }

        if !readyTermIDs.isEmpty || !readyPipeIDs.isEmpty {
            for (sid, ownerConnID) in readyTermIDs {
                flushNonBlockingSessionOutput(sessionID: sid, connID: ownerConnID, loop: loop, waitMilliseconds: 0)
            }
            for (sid, ownerConnID) in readyPipeIDs {
                flushNonBlockingSessionOutput(sessionID: sid, connID: ownerConnID, loop: loop, waitMilliseconds: 0)
            }
            nextSleepMs = min(nextSleepMs, 10)
        }

        return nextSleepMs
    }

    private func handleNonBlockingPairing(
        _ announcement: DronePortablePairingAnnouncement,
        connID: UUID,
        loop: DroneNonBlockingPollLoop
    ) {
        guard let workerKey = try? pinStore.loadOrCreatePrivateKey(),
              let workerID = try? pinStore.loadOrCreateWorkerID(),
              let candidateKey = try? announcement.publicKey(),
              !DronePortablePairingAnnouncement.constantTimeEqual(
                  candidateKey.rawRepresentation,
                  workerKey.publicKey.rawRepresentation
              )
        else {
            loop.closeConnection(connID, unexpected: true)
            return
        }

        // Fast path: pre-authorized enrollment token proof (`BLAUDRONEPAIR2`).
        if let initProof = announcement.enrollmentProof {
            guard let policy = enrollmentPolicies.first(where: {
                $0.controllerID == announcement.senderID
                    && DronePortablePairingAnnouncement.constantTimeEqual($0.publicKey.rawRepresentation, candidateKey.rawRepresentation)
            }),
            DronePortablePairingAnnouncement.verifyInitProof(
                initProof,
                enrollmentKey: policy.enrollmentKey,
                controllerNonce: announcement.nonce,
                controllerPublicKey: candidateKey.rawRepresentation,
                controllerID: announcement.senderID
            ),
            (try? pinStore.pinController(candidateKey, for: announcement.senderID)) != nil
            else {
                loop.closeConnection(connID, unexpected: true)
                return
            }
            let workerNonce = DronePortablePairingAnnouncement.randomBytes(DroneCoreCrypto.keyLength)
            let responseProof = DronePortablePairingAnnouncement.makeResponseProof(
                enrollmentKey: policy.enrollmentKey,
                controllerNonce: announcement.nonce,
                workerNonce: workerNonce,
                controllerPublicKey: candidateKey.rawRepresentation,
                workerPublicKey: workerKey.publicKey.rawRepresentation,
                controllerID: announcement.senderID,
                workerID: workerID
            )
            let reply = DronePortablePairingAnnouncement(
                publicKey: workerKey.publicKey,
                nonce: workerNonce,
                senderID: workerID,
                enrollmentProof: responseProof
            )
            guard let encoded = try? reply.encode() else {
                loop.closeConnection(connID, unexpected: true)
                return
            }
            lock.withLock { peers[connID] = .awaitingNoiseAfterPairing(connectedAt: .now) }
            loop.enqueueSend(connectionID: connID, record: encoded)
            return
        }

        // Interactive approval path (`BLAUDRONEPAIR1`) — non-blocking!
        guard let code = DronePortablePairingAnnouncement.verificationCode(
            localPublicKey: workerKey.publicKey.rawRepresentation,
            peerPublicKey: candidateKey.rawRepresentation
        ),
        let encodedReply = try? DronePortablePairingAnnouncement(publicKey: workerKey.publicKey, senderID: workerID).encode()
        else {
            loop.closeConnection(connID, unexpected: true)
            return
        }
        let requestID = UUID()
        let approval = PendingApproval(requestID: requestID, controllerID: announcement.senderID, verificationCode: code)
        lock.withLock {
            pendingApprovals[requestID] = (approval, connID, candidateKey, nil, false)
            peers[connID] = .awaitingInteractiveApproval(
                requestID: requestID,
                controllerID: announcement.senderID,
                candidateKey: candidateKey,
                startedAt: .now,
                pendingNoise: nil
            )
        }
        loop.enqueueSend(connectionID: connID, record: encodedReply)
    }

    private func completeNonBlockingNoiseHandshake(
        _ firstRecord: Data,
        connID: UUID,
        loop: DroneNonBlockingPollLoop
    ) {
        guard let workerKey = try? pinStore.loadOrCreatePrivateKey(),
              let workerID = try? pinStore.loadOrCreateWorkerID(),
              let hello = try? advertisedHello(),
              let pins = try? pinStore.pinnedControllers()
        else {
            loop.closeConnection(connID, unexpected: true)
            return
        }

        var resumedPrev: UUID?
        guard let accepted = try? DronePortableSecureSession.acceptHandshake(
            firstRecord: firstRecord,
            workerPrivateKey: workerKey,
            pinnedControllers: pins,
            advertisedHello: hello,
            prepareReply: { controllerID, controllerKey, offer, reply in
                guard reply.capabilities.contains("sessionResume.v1") else { return }
                let owner = DronePortableResumeTickets.Owner(
                    controller: controllerID,
                    worker: workerID,
                    controllerPin: controllerKey.rawRepresentation,
                    workerPin: workerKey.publicKey.rawRepresentation
                )
                let issued = try self.lock.withLock {
                    try self.resumeTickets.issue(for: connID, owner: owner, presenting: offer.resumeToken, now: .now)
                }
                reply.resumeToken = issued.secret
                resumedPrev = issued.previous
            }
        ) else {
            loop.closeConnection(connID, unexpected: true)
            return
        }

        let session = PeerSession(
            connectionID: connID,
            controllerID: accepted.controllerID,
            peerHello: accepted.peerHello,
            channel: accepted.channelState,
            resumedFromConnectionID: resumedPrev
        )
        lock.withLock {
            peers[connID] = .ready(session)
            if let resumedPrev {
                resumedGenerations[connID] = resumedPrev
                retainedAttachments.removeValue(forKey: resumedPrev)
                // Rebind retained terminal & pipe sessions to the resumed connection!
                for (sid, var handle) in activeTerminals where handle.ownerConnectionID == resumedPrev {
                    handle.ownerConnectionID = connID
                    activeTerminals[sid] = handle
                }
                for (sid, var handle) in activePipes where handle.ownerConnectionID == resumedPrev {
                    handle.ownerConnectionID = connID
                    activePipes[sid] = handle
                }
            }
        }
        loop.setMaxRecordBytes(DroneWireRecordFraming.maxFrameBytes, for: connID)
        loop.enqueueSend(connectionID: connID, record: accepted.responseRecord)
        scheduleTelemetryHeartbeat(on: connID)
    }

    private func enqueueEnvelope(_ envelope: DroneWireEnvelope, on connID: UUID, loop: DroneNonBlockingPollLoop) {
        let records: [Data]? = lock.withLock {
            guard case .ready(let session) = peers[connID] else { return nil }
            if session.channel.negotiated.usesFlowControl,
               let charge = DronePortableFlowController.creditCharge(for: envelope) {
                if !session.waitingOutbound.isEmpty
                    || !session.channel.flow.reserveOutbound(stream: charge.stream, bytes: charge.bytes) {
                    if session.waitingOutbound.count < 256 {
                        session.waitingOutbound.append(envelope)
                    }
                    return []
                }
            }
            return try? session.channel.sealEnvelope(envelope)
        }
        guard let records else { return }
        for record in records {
            loop.enqueueSend(connectionID: connID, record: record)
        }
    }

    private func enqueueTerminalOutput(
        sessionID: UUID,
        sequence: UInt64,
        offset: UInt64,
        data: Data,
        isFinal: Bool,
        on connID: UUID,
        loop: DroneNonBlockingPollLoop
    ) {
        let records: [Data]? = lock.withLock {
            guard case .ready(let session) = peers[connID] else { return nil }
            if session.channel.negotiated.usesFlowControl, !data.isEmpty {
                if !session.waitingOutbound.isEmpty
                    || !session.channel.flow.reserveOutbound(stream: sessionID, bytes: data.count) {
                    if session.waitingOutbound.count < 256 {
                        session.waitingOutbound.append(DroneWireEnvelope(
                            kind: "output",
                            sessionID: sessionID,
                            body: [
                                "sequence": .integer(Int64(bitPattern: sequence)),
                                "offset": .integer(Int64(bitPattern: offset)),
                                "data": .string(data.base64EncodedString()),
                                "isFinal": .bool(isFinal),
                            ]
                        ))
                    }
                    return []
                }
            }
            return try? session.channel.sealTerminalOutput(
                sessionID: sessionID,
                sequence: sequence,
                offset: offset,
                data: data,
                isFinal: isFinal
            )
        }
        guard let records else { return }
        for record in records {
            loop.enqueueSend(connectionID: connID, record: record)
        }
    }

    private func drainWaitingOutbound(for connID: UUID, loop: DroneNonBlockingPollLoop) {
        let records: [Data] = lock.withLock {
            guard case .ready(let session) = peers[connID], !session.waitingOutbound.isEmpty else { return [] }
            var remaining: [DroneWireEnvelope] = []
            var blocked: Set<UUID> = []
            var sealed: [Data] = []
            for env in session.waitingOutbound {
                if let charge = DronePortableFlowController.creditCharge(for: env) {
                    if blocked.contains(charge.stream)
                        || !session.channel.flow.reserveOutbound(stream: charge.stream, bytes: charge.bytes) {
                        blocked.insert(charge.stream)
                        remaining.append(env)
                        continue
                    }
                }
                if let parts = try? session.channel.sealEnvelope(env) {
                    sealed.append(contentsOf: parts)
                }
            }
            session.waitingOutbound = remaining
            return sealed
        }
        for record in records {
            loop.enqueueSend(connectionID: connID, record: record)
        }
    }

    private func scheduleTelemetryHeartbeat(on connID: UUID) {
        Task { [weak self] in
            guard let self else { return }
            let telemetry = await self.currentTelemetry()
            guard let bodyVal = try? DroneWireValue.from(DronePortableHeartbeatBody(status: "idle", telemetry: telemetry)),
                  let bodyObj = bodyVal.objectValue,
                  let loop = self.lock.withLock({ self.pollLoop })
            else { return }
            self.enqueueEnvelope(DroneWireEnvelope(kind: "heartbeat", body: bodyObj), on: connID, loop: loop)
        }
    }

    private func handleNonBlockingEnvelope(
        _ envelope: DroneWireEnvelope,
        connID: UUID,
        loop: DroneNonBlockingPollLoop
    ) {
        switch envelope.kind {
        case "heartbeat":
            if let reqID = envelope.requestID {
                enqueueEnvelope(DroneWireEnvelope(kind: "heartbeat", requestID: reqID), on: connID, loop: loop)
            }
        case "create":
            handleCreateNonBlocking(envelope, connID: connID, loop: loop)
        case "attach":
            if let reqID = envelope.requestID, let sid = envelope.sessionID {
                enqueueEnvelope(DroneWireEnvelope(kind: "attached", requestID: reqID, sessionID: sid), on: connID, loop: loop)
                flushNonBlockingSessionOutput(sessionID: sid, connID: connID, loop: loop, waitMilliseconds: 0)
            }
        case "input":
            handleInputNonBlocking(envelope, connID: connID, loop: loop)
        case "resize":
            handleResizeNonBlocking(envelope, connID: connID, loop: loop)
        case "acknowledge":
            break
        case "close":
            handleCloseNonBlocking(envelope, connID: connID, loop: loop)
        case "toolRun":
            handleToolRunNonBlocking(envelope, connID: connID, loop: loop)
        case "toolRead":
            handleToolReadNonBlocking(envelope, connID: connID, loop: loop)
        case "benchmarkProbe":
            handleBenchmarkProbeNonBlocking(envelope, connID: connID, loop: loop)
        default:
            enqueueEnvelope(
                DroneWireEnvelope(
                    kind: "error",
                    requestID: envelope.requestID,
                    sessionID: envelope.sessionID,
                    body: ["code": .string("unsupported"), "retryable": .bool(false)]
                ),
                on: connID,
                loop: loop
            )
        }
    }

    private func handleCreateNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let key = envelope.idempotencyKey else { return }
        let sid = UUID()
        let baseEnv = DroneEnvironmentPolicy.sanitizedBaseEnvironment(
            requested: [:],
            includeTerm: true,
            includeColorTerm: true,
            includeTemporaryDirectory: true
        )
        if let pipeCommand = envelope.body["pipe"]?.stringValue {
            do {
                let proc = try DronePortablePipeProcess(command: pipeCommand, workingDirectory: workspace, environment: baseEnv)
                lock.withLock { activePipes[sid] = PipeHandle(pipe: proc, ownerConnectionID: connID) }
                enqueueEnvelope(DroneWireEnvelope(kind: "created", requestID: reqID, sessionID: sid, idempotencyKey: key), on: connID, loop: loop)
            } catch {
                enqueueEnvelope(DroneWireEnvelope(kind: "error", requestID: reqID, body: ["code": .string("process_failed"), "retryable": .bool(false)]), on: connID, loop: loop)
            }
            return
        }
        let cols = UInt16(clamping: envelope.body["columns"]?.intValue ?? 80)
        let rows = UInt16(clamping: envelope.body["rows"]?.intValue ?? 24)
        let shell = FileManager.default.isExecutableFile(atPath: "/bin/sh") ? "/bin/sh" : "/usr/bin/sh"
        do {
            let pty = try DronePortablePTY(executable: shell, arguments: [], workingDirectory: workspace.path, environment: baseEnv, columns: cols, rows: rows)
            lock.withLock { activeTerminals[sid] = TerminalHandle(pty: pty, ownerConnectionID: connID) }
            enqueueEnvelope(DroneWireEnvelope(kind: "created", requestID: reqID, sessionID: sid, idempotencyKey: key), on: connID, loop: loop)
        } catch {
            enqueueEnvelope(DroneWireEnvelope(kind: "error", requestID: reqID, body: ["code": .string("process_failed"), "retryable": .bool(false)]), on: connID, loop: loop)
        }
    }

    private func handleInputNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID,
              let b64 = envelope.body["data"]?.stringValue,
              let bytes = Data(base64Encoded: b64)
        else { return }
        if let term = lock.withLock({ activeTerminals[sid]?.pty }) {
            try? term.write(bytes)
            enqueueEnvelope(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid), on: connID, loop: loop)
            flushNonBlockingSessionOutput(sessionID: sid, connID: connID, loop: loop, waitMilliseconds: 0)
            return
        }
        if let pipe = lock.withLock({ activePipes[sid]?.pipe }) {
            try? pipe.writeInput(bytes)
            if envelope.body["isFinal"]?.boolValue == true {
                pipe.closeInput()
            }
            enqueueEnvelope(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid), on: connID, loop: loop)
            flushNonBlockingSessionOutput(sessionID: sid, connID: connID, loop: loop, waitMilliseconds: 0)
        }
    }

    private func handleResizeNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID else { return }
        let cols = UInt16(clamping: envelope.body["columns"]?.intValue ?? 80)
        let rows = UInt16(clamping: envelope.body["rows"]?.intValue ?? 24)
        if let term = lock.withLock({ activeTerminals[sid]?.pty }) {
            try? term.resize(columns: cols, rows: rows)
            enqueueEnvelope(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid), on: connID, loop: loop)
        }
    }

    private func handleCloseNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID else { return }
        if let term = lock.withLock({ activeTerminals.removeValue(forKey: sid)?.pty }) {
            term.closeAndReap()
        }
        if let pipe = lock.withLock({ activePipes.removeValue(forKey: sid)?.pipe }) {
            pipe.closeAndReap()
        }
        enqueueEnvelope(DroneWireEnvelope(kind: "closed", requestID: reqID, sessionID: sid), on: connID, loop: loop)
    }

    private func flushNonBlockingSessionOutput(
        sessionID: UUID,
        connID: UUID,
        loop: DroneNonBlockingPollLoop,
        waitMilliseconds: Int32
    ) {
        if let term = lock.withLock({ activeTerminals[sessionID]?.pty }) {
            if let chunk = term.readChunk(timeoutMilliseconds: waitMilliseconds, maxBytes: DronePortableLimits.maxOutputChunkBytes), !chunk.isEmpty {
                let cursor: (UInt64, UInt64) = lock.withLock {
                    guard var handle = activeTerminals[sessionID] else { return (1, UInt64(chunk.count)) }
                    handle.sequence += 1
                    handle.offset += UInt64(chunk.count)
                    activeTerminals[sessionID] = handle
                    return (handle.sequence, handle.offset)
                }
                enqueueTerminalOutput(
                    sessionID: sessionID,
                    sequence: cursor.0,
                    offset: cursor.1,
                    data: chunk,
                    isFinal: false,
                    on: connID,
                    loop: loop
                )
            }
            return
        }
        if let pipe = lock.withLock({ activePipes[sessionID]?.pipe }) {
            let chunk = pipe.readOutput(timeoutMilliseconds: waitMilliseconds, maxBytes: DronePortableLimits.maxOutputChunkBytes)
            if !chunk.data.isEmpty || chunk.eof {
                let cursor: (UInt64, UInt64) = lock.withLock {
                    guard var handle = activePipes[sessionID] else { return (1, UInt64(chunk.data.count)) }
                    handle.sequence += 1
                    handle.offset += UInt64(chunk.data.count)
                    if chunk.eof { handle.eofSent = true }
                    activePipes[sessionID] = handle
                    return (handle.sequence, handle.offset)
                }
                enqueueTerminalOutput(
                    sessionID: sessionID,
                    sequence: cursor.0,
                    offset: cursor.1,
                    data: chunk.data,
                    isFinal: chunk.eof,
                    on: connID,
                    loop: loop
                )
            }
        }
    }

    private func handleToolRunNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let key = envelope.idempotencyKey,
              let executable = envelope.body["executable"]?.stringValue, !executable.isEmpty
        else { return }
        let args = envelope.body["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let timeoutMs = Int32(clamping: Int((envelope.body["timeout"]?.intValue ?? 30) * 1000))
        let resolvedExec: String
        if executable.hasPrefix("/") {
            resolvedExec = executable
        } else if let found = DroneBootstrapManifest.locateExecutable(executable, in: DroneBootstrapManifest.defaultSearchPaths()) {
            resolvedExec = found
        } else {
            enqueueEnvelope(
                DroneWireEnvelope(kind: "error", requestID: reqID, idempotencyKey: key, body: ["code": .string("executable_not_found"), "retryable": .bool(false)]),
                on: connID,
                loop: loop
            )
            return
        }
        let lease = envelope.lease
        toolQueue.async { [weak self] in
            guard let self else { return }
            self.toolSlots.wait()
            defer { self.toolSlots.signal() }
            self.executeToolJob(
                resolvedExec: resolvedExec,
                args: args,
                timeoutMs: timeoutMs,
                reqID: reqID,
                lease: lease,
                key: key
            ) { outEnvelope in
                self.enqueueEnvelope(outEnvelope, on: connID, loop: loop)
            }
        }
    }

    private func handleToolReadNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID, let key = envelope.idempotencyKey,
              let relativePath = envelope.body["path"]?.stringValue,
              !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains(".."), !relativePath.utf8.contains(0)
        else { return }
        let maxBytes = min(512 * 1_024, max(1, Int(envelope.body["maxBytes"]?.intValue ?? 512 * 1_024)))
        let target = workspace.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard target.path == workspace.path || target.path.hasPrefix(workspace.path + "/"),
              let data = try? DroneFileSystem.readPrivateRegularFile(at: target, maxBytes: maxBytes, requirePrivateMode: false)
        else {
            enqueueEnvelope(
                DroneWireEnvelope(kind: "error", requestID: reqID, lease: envelope.lease, idempotencyKey: key, body: ["code": .string("not_found"), "retryable": .bool(false)]),
                on: connID,
                loop: loop
            )
            return
        }
        enqueueEnvelope(
            DroneWireEnvelope(
                kind: "toolReadResult",
                requestID: reqID,
                lease: envelope.lease,
                idempotencyKey: key,
                body: ["data": .string(data.base64EncodedString()), "truncated": .bool(false)]
            ),
            on: connID,
            loop: loop
        )
    }

    private func handleBenchmarkProbeNonBlocking(_ envelope: DroneWireEnvelope, connID: UUID, loop: DroneNonBlockingPollLoop) {
        guard let reqID = envelope.requestID,
              let probeID = envelope.body["probe_id"]?.stringValue ?? envelope.body["probeId"]?.stringValue,
              let chunkIndex = envelope.body["chunk_index"]?.intValue ?? envelope.body["chunkIndex"]?.intValue,
              let totalChunks = envelope.body["total_chunks"]?.intValue ?? envelope.body["totalChunks"]?.intValue,
              let payloadB64 = envelope.body["payload"]?.stringValue,
              let payload = Data(base64Encoded: payloadB64)
        else { return }
        let complete = chunkIndex + 1 >= totalChunks
        let digest = complete ? SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined() : nil
        var body: [String: DroneWireValue] = [
            "probe_id": .string(probeID),
            "chunk_index": .integer(chunkIndex),
            "received_bytes": .integer(Int64(payload.count)),
            "total_received_bytes": .integer(Int64(payload.count)),
            "complete": .bool(complete),
            "server_processing_ms": .number(0.1),
        ]
        if let digest { body["payload_sha256"] = .string(digest) }
        enqueueEnvelope(DroneWireEnvelope(kind: "benchmarkAck", requestID: reqID, body: body), on: connID, loop: loop)
    }

    private func executeToolJob(
        resolvedExec: String,
        args: [String],
        timeoutMs: Int32,
        reqID: UUID,
        lease: DronePortableToolLease?,
        key: String,
        emit: (DroneWireEnvelope) -> Void
    ) {
        lock.withLock { activeJobsCount += 1 }
        defer { lock.withLock { activeJobsCount = max(0, activeJobsCount - 1) } }

        let outFile = paths.state.appendingPathComponent("tool-\(reqID.uuidString).out")
        let errFile = paths.state.appendingPathComponent("tool-\(reqID.uuidString).err")
        defer {
            try? FileManager.default.removeItem(at: outFile)
            try? FileManager.default.removeItem(at: errFile)
        }
        let outFD = open(outFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        let errFD = open(errFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0, errFD >= 0 else {
            if outFD >= 0 { _ = close(outFD) }
            if errFD >= 0 { _ = close(errFD) }
            return
        }
        let env = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: [:], includeTemporaryDirectory: true)
        let argvPtrs = ([resolvedExec] + args).map { strdup($0) } + [nil]
        let envPtrs = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for p in argvPtrs where p != nil { free(p) }
            for p in envPtrs {
                if let p { DroneSecretZeroizer.zero(p, count: strlen(p)); free(p) }
            }
        }
        var usage = drone_job_usage()
        let rc: Int32 = argvPtrs.withUnsafeBufferPointer { aBuf in
            envPtrs.withUnsafeBufferPointer { eBuf in
                workspace.path.withCString { cwdPtr in
                    drone_run_job_io(aBuf.baseAddress, eBuf.baseAddress, cwdPtr, -1, outFD, errFD, max(100, timeoutMs), &usage)
                }
            }
        }
        _ = close(outFD)
        _ = close(errFD)
        let stdoutData = (try? DroneFileSystem.readPrivateRegularFile(at: outFile, maxBytes: 1_048_576)) ?? Data()
        var seq: UInt64 = 0
        if !stdoutData.isEmpty {
            var offset = 0
            while offset < stdoutData.count {
                let end = min(stdoutData.count, offset + DronePortableLimits.maxOutputChunkBytes)
                let slice = stdoutData.subdata(in: offset ..< end)
                seq += 1
                offset = end
                emit(DroneWireEnvelope(
                    kind: "toolOutput",
                    requestID: reqID,
                    lease: lease,
                    idempotencyKey: key,
                    body: [
                        "sequence": .integer(Int64(seq)),
                        "offset": .integer(Int64(offset)),
                        "stream": .string("standardOutput"),
                        "data": .string(slice.base64EncodedString()),
                        "truncated": .bool(false),
                    ]
                ))
            }
        }
        let rusage = DronePortableResourceUsage(
            userCpuMicros: usage.user_cpu_microseconds,
            sysCpuMicros: usage.system_cpu_microseconds,
            peakRssBytes: usage.peak_bytes
        )
        let rusageVal = (try? DroneWireValue.from(rusage)) ?? .null
        let succeeded = rc == 0 && usage.exit_code == 0
        emit(DroneWireEnvelope(
            kind: "toolCompletion",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "status": .string(succeeded ? "succeeded" : "failed"),
                "exitCode": .integer(Int64(usage.exit_code)),
                "finalSequence": .integer(Int64(seq)),
                "rusage": rusageVal,
            ]
        ))
    }

    // MARK: - Fallback for Custom Non-POSIX Mock Listeners

    private func fallbackAcceptLoop(listener: any DroneTransportListener) {
        while isRunning {
            guard let connection = try? listener.accept(timeoutMilliseconds: 200) else { continue }
            let workerThread = Thread { [weak self] in
                self?.serveFallback(connection: connection)
            }
            workerThread.name = "app.blau.drone.portable.peer"
            workerThread.start()
        }
    }

    private func serveFallback(connection: any DroneTransportConnection) {
        defer { connection.close() }
        guard let workerKey = try? pinStore.loadOrCreatePrivateKey(),
              let workerID = try? pinStore.loadOrCreateWorkerID(),
              let hello = try? advertisedHello()
        else { return }
        guard var firstRecord = try? connection.receiveRecord(
            maxBytes: DroneWireRecordFraming.maxHandshakeBytes,
            timeoutMilliseconds: 8_000
        ) else { return }
        if let announcement = try? DronePortablePairingAnnouncement.decode(firstRecord) {
            guard handleFallbackPairing(announcement, connection: connection, workerKey: workerKey, workerID: workerID) else {
                return
            }
            guard let noiseRecord = try? connection.receiveRecord(
                maxBytes: DroneWireRecordFraming.maxHandshakeBytes,
                timeoutMilliseconds: 8_000
            ) else { return }
            firstRecord = noiseRecord
        }
        guard let pins = try? pinStore.pinnedControllers(),
              let session = try? DronePortableSecureSession.acceptAsWorker(
                  connection: connection,
                  firstRecord: firstRecord,
                  workerPrivateKey: workerKey,
                  pinnedControllers: pins,
                  advertisedHello: hello
              )
        else { return }

        while isRunning {
            let envelope: DroneWireEnvelope
            do {
                envelope = try session.receiveEnvelope(timeoutMilliseconds: 5_000)
            } catch DroneTransportBackendError.timedOut {
                continue
            } catch {
                break
            }
            if envelope.kind == "sessionEnd" { break }
            if envelope.kind == "heartbeat", let reqID = envelope.requestID {
                try? session.sendEnvelope(DroneWireEnvelope(kind: "heartbeat", requestID: reqID))
            }
        }
    }

    private func handleFallbackPairing(
        _ announcement: DronePortablePairingAnnouncement,
        connection: any DroneTransportConnection,
        workerKey: Curve25519.KeyAgreement.PrivateKey,
        workerID: UUID
    ) -> Bool {
        guard let candidateKey = try? announcement.publicKey(),
              !DronePortablePairingAnnouncement.constantTimeEqual(
                  candidateKey.rawRepresentation,
                  workerKey.publicKey.rawRepresentation
              )
        else { return false }
        guard let code = DronePortablePairingAnnouncement.verificationCode(
            localPublicKey: workerKey.publicKey.rawRepresentation,
            peerPublicKey: candidateKey.rawRepresentation
        ) else { return false }
        let reply = DronePortablePairingAnnouncement(publicKey: workerKey.publicKey, senderID: workerID)
        guard let encoded = try? reply.encode(),
              (try? connection.sendRecord(encoded, timeoutMilliseconds: 8_000)) != nil
        else { return false }
        let requestID = UUID()
        let semaphore = DispatchSemaphore(value: 0)
        let approval = PendingApproval(requestID: requestID, controllerID: announcement.senderID, verificationCode: code)
        lock.withLock {
            pendingApprovals[requestID] = (approval, UUID(), candidateKey, semaphore, false)
        }
        let waited = semaphore.wait(timeout: .now() + .seconds(120))
        let approved = lock.withLock { pendingApprovals.removeValue(forKey: requestID)?.approved ?? false }
        return waited == .success && approved
    }

    /// Creates a path-contained tar harvest archive inside `paths.harvestStagingDirectory`
    /// and returns its SHA-256 digest and byte size.
    public func stageHarvestArchive(jobID: String, relativePaths: [String]) throws -> (archiveURL: URL, sha256: String, sizeBytes: Int) {
        guard !relativePaths.isEmpty, relativePaths.count <= 64 else { throw DroneWorkerError.invalidArguments }
        var validated: [String] = []
        for raw in relativePaths {
            guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.split(separator: "/").contains(".."), !raw.utf8.contains(0) else {
                throw DroneWorkerError.unsafeFile
            }
            let resolved = workspace.appendingPathComponent(raw).standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(workspace.path + "/"),
                  FileManager.default.fileExists(atPath: resolved.path)
            else { throw DroneWorkerError.unsafeFile }
            validated.append(raw)
        }
        let stageDir = paths.state.appendingPathComponent("harvest", isDirectory: true)
        try DroneFileSystem.ensurePrivateDirectory(stageDir)
        let archiveURL = stageDir.appendingPathComponent("\(jobID).tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: "/usr/bin/tar") ? "/usr/bin/tar" : "/bin/tar")
        tar.currentDirectoryURL = workspace
        tar.arguments = ["-cf", archiveURL.path, "--"] + validated
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw DroneWorkerError.operationFailed }
        try DroneFileSystem.setMode(0o600, for: archiveURL)
        guard let bytes = try DroneFileSystem.readPrivateRegularFile(at: archiveURL, maxBytes: 64 * 1_024 * 1_024) else {
            throw DroneWorkerError.operationFailed
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return (archiveURL, digest, bytes.count)
    }
}
