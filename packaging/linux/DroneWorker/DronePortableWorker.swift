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

/// Wire-compatible JSON envelope matching macOS Pilot's `DroneEnvelope` for
/// heartbeats, raw-PTY terminal sessions, plain pipes, jobs, file reads, and
/// verified workspace harvest over pinned Noise IK TCP.
public struct DroneWireEnvelope: Codable, Equatable, Sendable {
    public let version: UInt16
    public let kind: String
    public let requestID: UUID?
    public let sessionID: UUID?
    public let idempotencyKey: String?
    public let body: [String: DroneWireValue]

    public init(
        version: UInt16 = 1,
        kind: String,
        requestID: UUID? = nil,
        sessionID: UUID? = nil,
        idempotencyKey: String? = nil,
        body: [String: DroneWireValue] = [:]
    ) {
        self.version = version
        self.kind = kind
        self.requestID = requestID
        self.sessionID = sessionID
        self.idempotencyKey = idempotencyKey
        self.body = body
    }
}

public enum DroneWireValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int64.self) {
            self = .integer(v)
        } else if let v = try? container.decode(Double.self) {
            self = .number(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([Self].self) {
            self = .array(v)
        } else {
            self = .object(try container.decode([String: Self].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    public var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    public var intValue: Int64? { if case .integer(let v) = self { return v }; return nil }
    public var objectValue: [String: Self]? { if case .object(let v) = self { return v }; return nil }
    public var arrayValue: [Self]? { if case .array(let v) = self { return v }; return nil }

    public static func from<T: Encodable>(_ value: T) throws -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try JSONDecoder().decode(Self.self, from: encoder.encode(value))
    }
}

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

/// Portable single-user Drone TCP worker running on `DronePOSIXTCPTransportBackend`
/// (LAN / Tailscale), speaking Made's exact pinned Curve25519 Noise IK protocol
/// with macOS Pilot and serving host telemetry, jobs (in per-job cgroup v2 scopes
/// on Linux), raw-PTY terminals, plain pipes, and path-contained file harvest.
public final class DronePortableWorker: @unchecked Sendable {
    public struct PendingApproval: Equatable, Sendable {
        public let requestID: UUID
        public let controllerID: UUID
        public let verificationCode: String
    }

    private struct TerminalHandle {
        let pty: DronePortablePTY
        var sequence: UInt64 = 0
        var offset: UInt64 = 0
    }

    private struct PipeHandle {
        let pipe: DronePortablePipeProcess
        var sequence: UInt64 = 0
        var offset: UInt64 = 0
        var inputOffset: UInt64 = 0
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
    private var listener: (any DroneTransportListener)?
    private var acceptThread: Thread?
    private var running = false
    private var enrollmentPolicies: [DronePortableEnrollmentPolicy] = []
    private var pendingApprovals: [UUID: (approval: PendingApproval, key: Curve25519.KeyAgreement.PublicKey, semaphore: DispatchSemaphore, approved: Bool)] = [:]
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
        lock.withLock { listener?.port }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    @discardableResult
    public func start() throws -> UInt16 {
        try paths.prepareWorkerDirectories()
        _ = try pinStore.loadOrCreatePrivateKey()
        _ = try pinStore.loadOrCreateWorkerID()
        let boundListener = try backend.listen(host: host, port: requestedPort)
        lock.withLock {
            listener = boundListener
            running = true
        }
        let thread = Thread { [weak self] in
            self?.acceptLoop(listener: boundListener)
        }
        thread.name = "app.blau.drone.portable.accept"
        lock.withLock { acceptThread = thread }
        thread.start()
        return boundListener.port
    }

    public func stop() {
        let (activeListener, approvals, terms, pipes) = lock.withLock { () -> (
            (any DroneTransportListener)?,
            [DispatchSemaphore],
            [DronePortablePTY],
            [DronePortablePipeProcess]
        ) in
            running = false
            let current = listener
            listener = nil
            let sems = pendingApprovals.values.map(\.semaphore)
            pendingApprovals.removeAll()
            let ptys = activeTerminals.values.map(\.pty)
            activeTerminals.removeAll()
            let pipeProcs = activePipes.values.map(\.pipe)
            activePipes.removeAll()
            return (current, sems, ptys, pipeProcs)
        }
        activeListener?.close()
        approvals.forEach { $0.signal() }
        terms.forEach { $0.closeAndReap() }
        pipes.forEach { $0.closeAndReap() }
    }

    public func pendingApprovalSummaries() -> [PendingApproval] {
        lock.withLock { pendingApprovals.values.map(\.approval) }
    }

    public func resolvePairing(requestID: UUID, approved: Bool) -> Bool {
        let entry = lock.withLock { () -> (Curve25519.KeyAgreement.PublicKey, UUID, DispatchSemaphore)? in
            guard var current = pendingApprovals[requestID] else { return nil }
            current.approved = approved
            pendingApprovals[requestID] = current
            return (current.key, current.approval.controllerID, current.semaphore)
        }
        guard let entry else { return false }
        if approved {
            try? pinStore.pinController(entry.0, for: entry.1)
        }
        entry.2.signal()
        return true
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

    private func acceptLoop(listener: any DroneTransportListener) {
        while isRunning {
            guard let connection = try? listener.accept(timeoutMilliseconds: 200) else { continue }
            let workerThread = Thread { [weak self] in
                self?.serve(connection: connection)
            }
            workerThread.name = "app.blau.drone.portable.peer"
            workerThread.start()
        }
    }

    private func serve(connection: any DroneTransportConnection) {
        defer { connection.close() }
        guard let workerKey = try? pinStore.loadOrCreatePrivateKey(),
              let workerID = try? pinStore.loadOrCreateWorkerID(),
              let hello = try? advertisedHello()
        else { return }

        guard var firstRecord = try? connection.receiveRecord(
            maxBytes: DroneWireRecordFraming.maxHandshakeBytes,
            timeoutMilliseconds: 8_000
        ) else { return }

        // Optional pairing phase before Noise IK handshake.
        if let announcement = try? DronePortablePairingAnnouncement.decode(firstRecord) {
            guard handlePairing(announcement, connection: connection, workerKey: workerKey, workerID: workerID) else {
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

        // Emit initial host telemetry heartbeat immediately so Pilot's scheduler sees live capacity.
        emitTelemetryHeartbeat(on: session)

        while isRunning {
            let envelope: DroneWireEnvelope
            do {
                envelope = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 5_000)
            } catch DroneTransportBackendError.timedOut {
                emitTelemetryHeartbeat(on: session)
                continue
            } catch {
                break
            }
            if envelope.kind == "sessionEnd" { break }
            handleEnvelope(envelope, on: session)
        }
    }

    private func handlePairing(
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
            ) else { return false }
            guard (try? pinStore.pinController(candidateKey, for: announcement.senderID)) != nil else { return false }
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
            return (try? reply.encode()).flatMap { try? connection.sendRecord($0, timeoutMilliseconds: 8_000) } != nil
        }

        // Interactive approval path (`BLAUDRONEPAIR1`).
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
            pendingApprovals[requestID] = (approval, candidateKey, semaphore, false)
        }
        let waited = semaphore.wait(timeout: .now() + .seconds(120))
        let approved = lock.withLock { pendingApprovals.removeValue(forKey: requestID)?.approved ?? false }
        return waited == .success && approved
    }

    private func emitTelemetryHeartbeat(on session: DronePortableSecureSession) {
        final class Box: @unchecked Sendable {
            var value: DronePortableFleetTelemetry?
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            box.value = await self.currentTelemetry()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + .seconds(5))
        let counts = lock.withLock { (activeJobsCount, activeTerminals.count, activePipes.count) }
        let fallback = DronePortableFleetTelemetry(
            sample: DroneHostSample(
                cpu: nil,
                memory: nil,
                availableMemory: nil,
                workspaceFree: nil,
                stateFree: nil,
                thermal: 0,
                onACPower: nil
            ),
            activeJobs: counts.0,
            activeAgentJobs: 0,
            maxAgentSlots: 4,
            liveTerminals: counts.1,
            attachedTerminals: counts.1,
            activePipes: counts.2,
            recentOutput: false
        )
        let telemetry = box.value ?? fallback
        guard let bodyVal = try? DroneWireValue.from(DronePortableHeartbeatBody(status: "idle", telemetry: telemetry)),
              let bodyObj = bodyVal.objectValue
        else { return }
        try? session.sendJSON(DroneWireEnvelope(kind: "heartbeat", body: bodyObj))
    }

    private func handleEnvelope(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        switch envelope.kind {
        case "heartbeat":
            if let reqID = envelope.requestID {
                try? session.sendJSON(DroneWireEnvelope(kind: "heartbeat", requestID: reqID))
            }
        case "create":
            handleCreate(envelope, on: session)
        case "attach":
            if let reqID = envelope.requestID, let sid = envelope.sessionID {
                try? session.sendJSON(DroneWireEnvelope(kind: "attached", requestID: reqID, sessionID: sid))
                flushSessionOutput(sessionID: sid, on: session)
            }
        case "input":
            handleInput(envelope, on: session)
        case "resize":
            handleResize(envelope, on: session)
        case "acknowledge":
            break
        case "close":
            handleClose(envelope, on: session)
        case "toolRun":
            handleToolRun(envelope, on: session)
        case "toolRead":
            handleToolRead(envelope, on: session)
        default:
            try? session.sendJSON(DroneWireEnvelope(
                kind: "error",
                requestID: envelope.requestID,
                sessionID: envelope.sessionID,
                body: ["code": .string("unsupported"), "retryable": .bool(false)]
            ))
        }
    }

    private func handleCreate(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        guard let reqID = envelope.requestID, let key = envelope.idempotencyKey else { return }
        let sid = UUID()
        let baseEnv = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: [:], includeTerm: true, includeColorTerm: true, includeTemporaryDirectory: true)
        if let pipeCommand = envelope.body["pipe"]?.stringValue {
            do {
                let proc = try DronePortablePipeProcess(command: pipeCommand, workingDirectory: workspace, environment: baseEnv)
                lock.withLock { activePipes[sid] = PipeHandle(pipe: proc) }
                try? session.sendJSON(DroneWireEnvelope(kind: "created", requestID: reqID, sessionID: sid, idempotencyKey: key))
            } catch {
                try? session.sendJSON(DroneWireEnvelope(kind: "error", requestID: reqID, body: ["code": .string("process_failed"), "retryable": .bool(false)]))
            }
            return
        }
        let cols = UInt16(clamping: envelope.body["columns"]?.intValue ?? 80)
        let rows = UInt16(clamping: envelope.body["rows"]?.intValue ?? 24)
        let shell = FileManager.default.isExecutableFile(atPath: "/bin/sh") ? "/bin/sh" : "/usr/bin/sh"
        do {
            let pty = try DronePortablePTY(executable: shell, arguments: [], workingDirectory: workspace.path, environment: baseEnv, columns: cols, rows: rows)
            lock.withLock { activeTerminals[sid] = TerminalHandle(pty: pty) }
            try? session.sendJSON(DroneWireEnvelope(kind: "created", requestID: reqID, sessionID: sid, idempotencyKey: key))
        } catch {
            try? session.sendJSON(DroneWireEnvelope(kind: "error", requestID: reqID, body: ["code": .string("process_failed"), "retryable": .bool(false)]))
        }
    }

    private func handleInput(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID,
              let b64 = envelope.body["data"]?.stringValue,
              let bytes = Data(base64Encoded: b64)
        else { return }
        if let term = lock.withLock({ activeTerminals[sid]?.pty }) {
            try? term.write(bytes)
            try? session.sendJSON(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid))
            flushSessionOutput(sessionID: sid, on: session)
            return
        }
        if let pipe = lock.withLock({ activePipes[sid]?.pipe }) {
            try? pipe.writeInput(bytes)
            try? session.sendJSON(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid))
            flushSessionOutput(sessionID: sid, on: session)
        }
    }

    private func handleResize(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID else { return }
        let cols = UInt16(clamping: envelope.body["columns"]?.intValue ?? 80)
        let rows = UInt16(clamping: envelope.body["rows"]?.intValue ?? 24)
        if let term = lock.withLock({ activeTerminals[sid]?.pty }) {
            try? term.resize(columns: cols, rows: rows)
            try? session.sendJSON(DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid))
        }
    }

    private func handleClose(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        guard let reqID = envelope.requestID, let sid = envelope.sessionID else { return }
        if let term = lock.withLock({ activeTerminals.removeValue(forKey: sid)?.pty }) {
            term.closeAndReap()
        }
        if let pipe = lock.withLock({ activePipes.removeValue(forKey: sid)?.pipe }) {
            pipe.closeAndReap()
        }
        try? session.sendJSON(DroneWireEnvelope(kind: "closed", requestID: reqID, sessionID: sid))
    }

    private func flushSessionOutput(sessionID: UUID, on session: DronePortableSecureSession, waitMilliseconds: Int32 = 2_000) {
        if let term = lock.withLock({ activeTerminals[sessionID]?.pty }) {
            if let chunk = term.readChunk(timeoutMilliseconds: waitMilliseconds), !chunk.isEmpty {
                let cursor: (UInt64, UInt64) = lock.withLock {
                    guard var handle = activeTerminals[sessionID] else { return (1, UInt64(chunk.count)) }
                    handle.sequence += 1
                    handle.offset += UInt64(chunk.count)
                    activeTerminals[sessionID] = handle
                    return (handle.sequence, handle.offset)
                }
                try? session.sendJSON(DroneWireEnvelope(
                    kind: "output",
                    sessionID: sessionID,
                    body: [
                        "sequence": .integer(Int64(cursor.0)),
                        "offset": .integer(Int64(cursor.1)),
                        "data": .string(chunk.base64EncodedString()),
                        "isFinal": .bool(false),
                    ]
                ))
            }
            return
        }
        if let pipe = lock.withLock({ activePipes[sessionID]?.pipe }) {
            let chunk = pipe.readOutput(timeoutMilliseconds: waitMilliseconds)
            if !chunk.data.isEmpty || chunk.eof {
                let cursor: (UInt64, UInt64) = lock.withLock {
                    guard var handle = activePipes[sessionID] else { return (1, UInt64(chunk.data.count)) }
                    handle.sequence += 1
                    handle.offset += UInt64(chunk.data.count)
                    activePipes[sessionID] = handle
                    return (handle.sequence, handle.offset)
                }
                try? session.sendJSON(DroneWireEnvelope(
                    kind: "output",
                    sessionID: sessionID,
                    body: [
                        "sequence": .integer(Int64(cursor.0)),
                        "offset": .integer(Int64(cursor.1)),
                        "data": .string(chunk.data.base64EncodedString()),
                        "isFinal": .bool(chunk.eof),
                    ]
                ))
            }
        }
    }

    private func handleToolRun(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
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
            try? session.sendJSON(DroneWireEnvelope(kind: "error", requestID: reqID, idempotencyKey: key, body: ["code": .string("executable_not_found"), "retryable": .bool(false)]))
            return
        }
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
            seq += 1
            try? session.sendJSON(DroneWireEnvelope(
                kind: "toolOutput",
                requestID: reqID,
                idempotencyKey: key,
                body: [
                    "sequence": .integer(Int64(seq)),
                    "offset": .integer(Int64(stdoutData.count)),
                    "stream": .string("standardOutput"),
                    "data": .string(stdoutData.base64EncodedString()),
                    "truncated": .bool(false),
                ]
            ))
        }
        let rusage = DronePortableResourceUsage(
            userCpuMicros: usage.user_cpu_microseconds,
            sysCpuMicros: usage.system_cpu_microseconds,
            peakRssBytes: usage.peak_bytes
        )
        let rusageVal = (try? DroneWireValue.from(rusage)) ?? .null
        let succeeded = rc == 0 && usage.exit_code == 0
        try? session.sendJSON(DroneWireEnvelope(
            kind: "toolCompletion",
            requestID: reqID,
            idempotencyKey: key,
            body: [
                "status": .string(succeeded ? "succeeded" : "failed"),
                "exitCode": .integer(Int64(usage.exit_code)),
                "finalSequence": .integer(Int64(seq)),
                "rusage": rusageVal,
            ]
        ))
    }

    private func handleToolRead(_ envelope: DroneWireEnvelope, on session: DronePortableSecureSession) {
        guard let reqID = envelope.requestID, let key = envelope.idempotencyKey,
              let relativePath = envelope.body["path"]?.stringValue,
              !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains(".."), !relativePath.utf8.contains(0)
        else { return }
        let maxBytes = min(512 * 1_024, max(1, Int(envelope.body["maxBytes"]?.intValue ?? 512 * 1_024)))
        let target = workspace.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard target.path == workspace.path || target.path.hasPrefix(workspace.path + "/"),
              let data = try? DroneFileSystem.readPrivateRegularFile(at: target, maxBytes: maxBytes, requirePrivateMode: false)
        else {
            try? session.sendJSON(DroneWireEnvelope(kind: "error", requestID: reqID, idempotencyKey: key, body: ["code": .string("not_found"), "retryable": .bool(false)]))
            return
        }
        try? session.sendJSON(DroneWireEnvelope(
            kind: "toolReadResult",
            requestID: reqID,
            idempotencyKey: key,
            body: ["data": .string(data.base64EncodedString()), "truncated": .bool(false)]
        ))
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
