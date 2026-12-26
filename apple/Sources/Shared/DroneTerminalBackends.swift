#if os(macOS)
import Darwin
import Foundation

/// Per-session pre-buffer output transformer executed inside `DroneTerminalEngine`
/// strictly before `DroneTerminalOutputBuffer.append` assigns `(sequence, offset)`.
/// Reusable across secret scrubbing (`DRONE-REX-03`) and terminal stream hooks
/// (`DRONE-REX-09`, `DRONE-REX-14`) without breaking monotonic cursor offsets.
protocol DroneTerminalOutputTransforming: Sendable {
    /// Transforms an incoming live PTY chunk in stream order. May return empty
    /// `Data` while buffering an incomplete line, or shorter/longer `Data`.
    func transform(_ data: Data) -> Data

    /// Re-evaluates buffered partial output when an external policy changes
    /// (such as active secret scrubbers starting or stopping).
    func refreshPolicy() -> Data

    /// Transforms a full visible-screen resynchronization capture and resets any
    /// prior streaming partial-line state.
    func transformResyncSnapshot(_ data: Data) -> Data

    /// Flushes any remaining buffered bytes at PTY EOF before the final marker.
    func finish() -> Data
}

extension DroneTerminalOutputTransforming {
    func refreshPolicy() -> Data { Data() }

    func transformResyncSnapshot(_ data: Data) -> Data {
        var output = transform(data)
        let tail = finish()
        if !tail.isEmpty { output.append(tail) }
        return output
    }
}

typealias DroneTerminalOutputTransformFactory = @Sendable (DroneSessionID) -> any DroneTerminalOutputTransforming

// MARK: - Pre-Buffer PTY Output Tap Seam (`DRONE-REX-03`, `DRONE-REX-09`, `DRONE-REX-14`, `DRONE-REX-16`)

/// Synchronous pre-buffer output tap executed in strict PTY read order
/// immediately ahead of `DroneVTScreenTracker` and `DroneTerminalOutputBuffer.append`.
/// Hosts `DRONE-REX-03`'s secret scrubber and exposes the exact seam consumed by
/// `DRONE-REX-14`/`DRONE-REX-16` OSC 7501/7577 parsers without duplicating output
/// pipelines or breaking contiguous `(sequence, offset)` `DroneTerminalCursor` offsets.
protocol DronePTYOutputTap: Sendable {
    func processOutput(_ data: Data, sessionID: DroneSessionID) -> Data
    func refreshPolicy(sessionID: DroneSessionID) -> Data
    func processResyncSnapshot(_ data: Data, sessionID: DroneSessionID) -> Data
    func finishOutput(sessionID: DroneSessionID) -> Data
}

extension DronePTYOutputTap {
    func refreshPolicy(sessionID _: DroneSessionID) -> Data { Data() }

    func processResyncSnapshot(_ data: Data, sessionID: DroneSessionID) -> Data {
        var output = processOutput(data, sessionID: sessionID)
        let tail = finishOutput(sessionID: sessionID)
        if !tail.isEmpty { output.append(tail) }
        return output
    }

    func finishOutput(sessionID _: DroneSessionID) -> Data { Data() }
}

typealias DronePTYOutputTapFactory = @Sendable (DroneSessionID) -> any DronePTYOutputTap

/// Adapts Wave 0's `DroneTerminalOutputTransforming` directly onto `DronePTYOutputTap`.
struct DroneTerminalOutputTransformTap: DronePTYOutputTap {
    let transform: any DroneTerminalOutputTransforming

    func processOutput(_ data: Data, sessionID _: DroneSessionID) -> Data {
        transform.transform(data)
    }

    func refreshPolicy(sessionID _: DroneSessionID) -> Data {
        transform.refreshPolicy()
    }

    func processResyncSnapshot(_ data: Data, sessionID _: DroneSessionID) -> Data {
        transform.transformResyncSnapshot(data)
    }

    func finishOutput(sessionID _: DroneSessionID) -> Data {
        transform.finish()
    }
}

/// Composes multiple `DronePTYOutputTap` stages sequentially in strict read order.
struct DronePTYOutputTapChain: DronePTYOutputTap {
    let taps: [any DronePTYOutputTap]

    func processOutput(_ data: Data, sessionID: DroneSessionID) -> Data {
        var current = data
        for tap in taps {
            current = tap.processOutput(current, sessionID: sessionID)
            if current.isEmpty { return Data() }
        }
        return current
    }

    func refreshPolicy(sessionID: DroneSessionID) -> Data {
        var combined = Data()
        for (index, tap) in taps.enumerated() {
            var drained = tap.refreshPolicy(sessionID: sessionID)
            guard !drained.isEmpty else { continue }
            for downstream in taps.dropFirst(index + 1) {
                drained = downstream.processOutput(drained, sessionID: sessionID)
                if drained.isEmpty { break }
            }
            if !drained.isEmpty { combined.append(drained) }
        }
        return combined
    }

    func processResyncSnapshot(_ data: Data, sessionID: DroneSessionID) -> Data {
        var current = data
        for tap in taps {
            current = tap.processResyncSnapshot(current, sessionID: sessionID)
            if current.isEmpty { return Data() }
        }
        return current
    }

    func finishOutput(sessionID: DroneSessionID) -> Data {
        var combined = Data()
        for (index, tap) in taps.enumerated() {
            var tail = tap.finishOutput(sessionID: sessionID)
            guard !tail.isEmpty else { continue }
            for downstream in taps.dropFirst(index + 1) {
                tail = downstream.processOutput(tail, sessionID: sessionID)
                if tail.isEmpty { break }
            }
            if !tail.isEmpty { combined.append(tail) }
        }
        return combined
    }
}

// MARK: - Backend Mode & Protocol

/// This launch description lives only in memory. Catalog records contain no command or resolved secret.
struct DroneLocalPTYLaunch: Sendable {
    let executable: String
    let arguments: [String]
    let directory: URL
    let environment: [String: String]
    let fingerprint: String
    let timeout: Duration
    let keepOpen: Bool

    func start(_ spec: DroneTerminalSessionLaunchSpec) async throws -> DronePTY {
        try await DroneProcessWorkerPool.io.runAsync {
            try DronePTY(executable: executable, arguments: arguments, workingDirectory: directory.path,
                         environment: spec.environment, columns: spec.columns, rows: spec.rows)
        }
    }
}

struct DroneTerminalSessionLaunchSpec: Sendable {
    let sessionID: DroneSessionID
    let tmuxName: String
    let workingDirectory: String
    let environment: [String: String]
    let columns: UInt16
    let rows: UInt16
    var pixelWidth: UInt16?
    var pixelHeight: UInt16?
}

struct DroneTerminalActivitySample: Equatable, Sendable {
    let command: String
    let shellPID: Int32
    let isIdle: Bool
}

protocol DroneTerminalBackend: Sendable {
    var mode: DroneTerminalBackendMode { get }

    func startSession(
        _ spec: DroneTerminalSessionLaunchSpec,
        isRecovery: Bool
    ) async throws -> DronePTY

    func resize(
        pty: DronePTY,
        sessionName: String,
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        environment: [String: String]
    ) async throws

    func activity(
        pty: DronePTY?,
        sessionName: String,
        environment: [String: String]
    ) async throws -> DroneTerminalActivitySample

    func workingDirectory(
        pty: DronePTY?,
        sessionName: String,
        fallbackDirectory: String,
        environment: [String: String]
    ) async throws -> String

    func sendFastCommand(
        _ command: String,
        pty: DronePTY,
        sessionName: String,
        environment: [String: String]
    ) async throws

    func captureExternalResyncSnapshot(
        sessionName: String,
        environment: [String: String]
    ) async throws -> Data?

    func terminateSession(
        pty: DronePTY?,
        sessionName: String,
        environment: [String: String],
        waitForExit: Bool
    ) async

    func shutdownSessions(_ ptys: [DronePTY]) async
}

// MARK: - In-Process Darwin PTY Process Inspection

enum DronePTYProcessInspector {
    static let interactiveShells: Set<String> = [
        "bash", "csh", "dash", "fish", "ksh", "nu", "pwsh", "sh", "tcsh", "xonsh", "zsh",
    ]

    static func commandName(_ command: String) -> String {
        command.split(separator: "/").last.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            .lowercased() ?? ""
    }

    static func foregroundProcessGroup(for pty: DronePTY) -> pid_t? {
        pty.withMasterDescriptor { fd -> pid_t? in
            let pgrp = tcgetpgrp(fd)
            return pgrp > 0 ? pgrp : nil
        } ?? nil
    }

    static func processName(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 256)
        let len = proc_name(pid, &buffer, UInt32(buffer.count))
        if len > 0 {
            let name = buffer.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }
            if !name.isEmpty { return name }
        }
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize {
            let comm = withUnsafeBytes(of: bsdInfo.pbi_comm) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            if !comm.isEmpty { return comm }
        }
        return nil
    }

    static func workingDirectory(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else {
            return nil
        }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        guard !path.isEmpty, path.utf8.count <= 4 * 1_024, !path.utf8.contains(0) else {
            return nil
        }
        return path
    }

    static func activity(pty: DronePTY, fallbackShellName: String) -> DroneTerminalActivitySample {
        let shellPID = pty.childPID
        let fgPID = foregroundProcessGroup(for: pty) ?? shellPID
        let command = processName(for: fgPID) ?? processName(for: shellPID) ?? fallbackShellName
        let isIdle = fgPID == shellPID && interactiveShells.contains(commandName(command))
        return DroneTerminalActivitySample(
            command: command.isEmpty ? fallbackShellName : command,
            shellPID: shellPID,
            isIdle: isIdle
        )
    }

    static func workingDirectory(pty: DronePTY, fallback: String) -> String {
        if let fgPID = foregroundProcessGroup(for: pty),
           let fgPath = workingDirectory(for: fgPID) {
            return fgPath
        }
        if let shellPath = workingDirectory(for: pty.childPID) {
            return shellPath
        }
        return fallback
    }
}

// MARK: - Native Raw-PTY Backend (`terminal.v2` Default)

struct DroneRawPTYBackend: DroneTerminalBackend {
    let mode: DroneTerminalBackendMode = .rawPTY
    let shellExecutable: String

    init(shellExecutable: String? = nil) throws {
        guard let resolved = Self.resolveLoginShell(preferred: shellExecutable) else {
            throw DroneTerminalError.processFailed
        }
        self.shellExecutable = resolved
    }

    static func resolveLoginShell(preferred: String? = nil) -> String? {
        var candidates: [String] = []
        if let preferred, !preferred.isEmpty {
            candidates.append(preferred)
        }
        if let passwd = getpwuid(getuid()), let shellPtr = passwd.pointee.pw_shell {
            let pwShell = String(cString: shellPtr)
            if !pwShell.isEmpty { candidates.append(pwShell) }
        }
        if let envShell = ProcessInfo.processInfo.environment["SHELL"], !envShell.isEmpty {
            candidates.append(envShell)
        }
        candidates.append(contentsOf: ["/bin/zsh", "/bin/bash", "/bin/sh"])
        for candidate in candidates where candidate.hasPrefix("/")
            && !candidate.utf8.contains(0)
            && FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    func startSession(
        _ spec: DroneTerminalSessionLaunchSpec,
        isRecovery _: Bool
    ) async throws -> DronePTY {
        let shell = shellExecutable
        let shellName = URL(fileURLWithPath: shell).lastPathComponent
        var env = spec.environment
        env["SHELL"] = shell
        if env["USER"] == nil { env["USER"] = NSUserName() }
        if env["LOGNAME"] == nil { env["LOGNAME"] = NSUserName() }
        let launchEnv = env
        return try await DroneProcessWorkerPool.io.runAsync {
            try DronePTY(
                executable: shell,
                arguments: [],
                workingDirectory: spec.workingDirectory,
                argv0: "-\(shellName)",
                environment: launchEnv,
                columns: spec.columns,
                rows: spec.rows,
                pixelWidth: spec.pixelWidth ?? 0,
                pixelHeight: spec.pixelHeight ?? 0
            )
        }
    }

    func resize(
        pty: DronePTY,
        sessionName _: String,
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        environment _: [String: String]
    ) async throws {
        try pty.resize(columns: columns, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    func activity(
        pty: DronePTY?,
        sessionName _: String,
        environment _: [String: String]
    ) async throws -> DroneTerminalActivitySample {
        guard let pty else { throw DroneTerminalError.invalidState }
        let fallback = URL(fileURLWithPath: shellExecutable).lastPathComponent
        return DronePTYProcessInspector.activity(pty: pty, fallbackShellName: fallback)
    }

    func workingDirectory(
        pty: DronePTY?,
        sessionName _: String,
        fallbackDirectory: String,
        environment _: [String: String]
    ) async throws -> String {
        guard let pty else { throw DroneTerminalError.invalidState }
        return DronePTYProcessInspector.workingDirectory(pty: pty, fallback: fallbackDirectory)
    }

    func sendFastCommand(
        _ command: String,
        pty: DronePTY,
        sessionName _: String,
        environment _: [String: String]
    ) async throws {
        try pty.write(Data((command + "\r").utf8))
    }

    func captureExternalResyncSnapshot(
        sessionName _: String,
        environment _: [String: String]
    ) async throws -> Data? {
        nil
    }

    func terminateSession(
        pty: DronePTY?,
        sessionName _: String,
        environment _: [String: String],
        waitForExit: Bool
    ) async {
        guard let pty else { return }
        if waitForExit {
            await pty.closeAndReap()
        } else {
            pty.close()
        }
    }

    func shutdownSessions(_ ptys: [DronePTY]) async {
        await DronePTY.closeAllInParallel(ptys)
    }
}

// MARK: - Opt-In Legacy Hardened `tmux` Backend (`terminal.v1` Fallback)

struct DroneTmuxBackend: DroneTerminalBackend {
    let mode: DroneTerminalBackendMode = .legacyTmux
    let tmux: DroneTmux

    init(executable: String?, socketName: String) throws {
        guard let executable,
              !socketName.isEmpty,
              socketName.utf8.count <= 128,
              socketName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              FileManager.default.isExecutableFile(atPath: executable)
        else { throw DroneTerminalError.tmuxUnavailable }
        tmux = DroneTmux(executable: executable, socketName: socketName)
    }

    func startSession(
        _ spec: DroneTerminalSessionLaunchSpec,
        isRecovery: Bool
    ) async throws -> DronePTY {
        let tmux = self.tmux
        return try await DroneProcessWorkerPool.io.runAsync {
            if isRecovery {
                guard tmux.hasSession(spec.tmuxName, environment: spec.environment) else {
                    throw DroneTerminalError.invalidState
                }
            } else {
                try tmux.create(
                    sessionName: spec.tmuxName,
                    directory: spec.workingDirectory,
                    columns: spec.columns,
                    rows: spec.rows,
                    environment: spec.environment
                )
            }
            do {
                return try DronePTY(
                    executable: tmux.executable,
                    arguments: tmux.attachArguments(sessionName: spec.tmuxName),
                    environment: spec.environment,
                    columns: spec.columns,
                    rows: spec.rows
                )
            } catch {
                if !isRecovery {
                    try? tmux.killSession(spec.tmuxName, environment: spec.environment)
                }
                throw error
            }
        }
    }

    func resize(
        pty: DronePTY,
        sessionName: String,
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        environment: [String: String]
    ) async throws {
        try pty.resize(columns: columns, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        let tmux = self.tmux
        try await DroneProcessWorkerPool.io.runAsync {
            try tmux.resize(
                sessionName: sessionName,
                columns: columns,
                rows: rows,
                environment: environment
            )
        }
    }

    func activity(
        pty _: DronePTY?,
        sessionName: String,
        environment: [String: String]
    ) async throws -> DroneTerminalActivitySample {
        let tmux = self.tmux
        let runtime = try await DroneProcessWorkerPool.io.runAsync {
            try tmux.activity(sessionName: sessionName, environment: environment)
        }
        return DroneTerminalActivitySample(
            command: runtime.command,
            shellPID: runtime.shellPID,
            isIdle: DronePTYProcessInspector.interactiveShells.contains(
                DronePTYProcessInspector.commandName(runtime.command)
            )
        )
    }

    func workingDirectory(
        pty _: DronePTY?,
        sessionName: String,
        fallbackDirectory _: String,
        environment: [String: String]
    ) async throws -> String {
        let tmux = self.tmux
        return try await DroneProcessWorkerPool.io.runAsync {
            try tmux.workingDirectory(sessionName: sessionName, environment: environment)
        }
    }

    func sendFastCommand(
        _ command: String,
        pty _: DronePTY,
        sessionName: String,
        environment: [String: String]
    ) async throws {
        let tmux = self.tmux
        try await DroneProcessWorkerPool.io.runAsync {
            try tmux.sendLiteralAndEnter(command, sessionName: sessionName, environment: environment)
        }
    }

    func captureExternalResyncSnapshot(
        sessionName: String,
        environment: [String: String]
    ) async throws -> Data? {
        let tmux = self.tmux
        return try await DroneProcessWorkerPool.io.runAsync {
            try tmux.captureVisibleOutput(sessionName: sessionName, environment: environment)
        }
    }

    func terminateSession(
        pty: DronePTY?,
        sessionName: String,
        environment: [String: String],
        waitForExit: Bool
    ) async {
        pty?.close()
        let tmux = self.tmux
        let killWork: @Sendable () -> Void = {
            if tmux.hasSession(sessionName, environment: environment) {
                try? tmux.killSession(sessionName, environment: environment)
            }
        }
        if waitForExit {
            await DroneProcessWorkerPool.io.runAsync(killWork)
        } else {
            DroneProcessWorkerPool.io.submit(killWork)
        }
    }

    func shutdownSessions(_ ptys: [DronePTY]) async {
        await DronePTY.closeAllInParallel(ptys)
    }
}

// MARK: - Burst-Tolerant Token-Bucket Rate Limiter

struct DroneInputTokenBucket: Sendable {
    private let refillPerSecond: Double
    private let capacity: Double
    private var tokens: Double
    private var lastRefill: ContinuousClock.Instant

    init(ratePerSecond: Int, burstCapacity: Int, now: ContinuousClock.Instant = .now) {
        let rate = Double(max(1, ratePerSecond))
        let burst = Double(max(ratePerSecond, burstCapacity))
        refillPerSecond = rate
        capacity = burst
        tokens = burst
        lastRefill = now
    }

    mutating func consume(now: ContinuousClock.Instant = .now) -> Bool {
        let elapsed = lastRefill.duration(to: now)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000.0
        if seconds > 0 {
            tokens = min(capacity, tokens + seconds * refillPerSecond)
            lastRefill = now
        }
        guard tokens >= 1.0 else { return false }
        tokens -= 1.0
        return true
    }
}

// MARK: - Serialized Off-Actor Atomic Catalog Writer

/// Serializes atomic `0600` `terminals.json` writes off Swift's cooperative pool,
/// skipping superseded revisions so concurrent/debounced flushes can never write
/// stale state over newer snapshots.
final class DroneTerminalCatalogWriter: @unchecked Sendable {
    private let catalogURL: URL
    private let writeLock = NSLock()
    private var latestWrittenRevision: UInt64 = 0

    init(catalogURL: URL) {
        self.catalogURL = catalogURL
    }

    func write(data: Data, revision: UInt64) async throws {
        try await DroneProcessWorkerPool.io.runAsync { [self] in
            try self.writeSynchronously(data: data, revision: revision)
        }
    }

    func writeSynchronously(data: Data, revision: UInt64) throws {
        try writeLock.withLock {
            guard revision > latestWrittenRevision else { return }
            do {
                try data.write(to: catalogURL, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: catalogURL.path
                )
                latestWrittenRevision = revision
            } catch {
                throw DroneTerminalError.persistenceFailed
            }
        }
    }
}

extension DroneTerminalEngine {
    func terminalEnvironment(requested: [String: String]) -> [String: String] {
        DroneEnvironmentPolicy.sanitizedBaseEnvironment(
            requested: requested,
            includeTerm: true,
            includeColorTerm: true,
            includeTemporaryDirectory: true
        )
    }

    static func entryCount(in directory: URL) -> Int {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.count ?? 0
    }

    static func composeTapFactory(
        transformFactory: DroneTerminalOutputTransformFactory?,
        tapFactory: DronePTYOutputTapFactory?
    ) -> DronePTYOutputTapFactory? {
        switch (transformFactory, tapFactory) {
        case (nil, nil):
            return nil
        case (let transform?, nil):
            return { DroneTerminalOutputTransformTap(transform: transform($0)) }
        case (nil, let tap?):
            return tap
        case (let transform?, let tap?):
            return { sessionID in
                DronePTYOutputTapChain(taps: [
                    DroneTerminalOutputTransformTap(transform: transform(sessionID)),
                    tap(sessionID),
                ])
            }
        }
    }

    static func split(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        return stride(from: 0, to: data.count, by: DroneLimits.maxOutputChunkBytes).map {
            data.subdata(in: $0 ..< min($0 + DroneLimits.maxOutputChunkBytes, data.count))
        }
    }
}

extension DroneTerminalEngine {
    struct Attachment {
        let pairingID: UUID
        let connectionID: UUID
    }

    final class Session {
        var record: Record
        var buffer: DroneTerminalOutputBuffer
        var statuses = DroneOSCInterceptor()
        var resumeVerifier: DroneProgramResumeVerifier?
        var resumeRegistration: DronePTYProgramResume?
        var resumeHandoff: DroneResumeHandoff?
        var pendingStatus: Task<Void, Never>?
        var vtTracker: DroneVTScreenTracker
        let outputTap: (any DronePTYOutputTap)?
        let isSimulated: Bool
        var pty: DronePTY?
        var startingPTY: Task<Void, Error>?
        var streamTask: Task<Void, Never>?
        var undoTimer: Task<Void, Never>?
        var recentUndoDeadline: Date?
        var deadlineTask: Task<Void, Never>?
        var idleCompactionTask: Task<Void, Never>?
        var attachment: Attachment?
        var lostAttachment: (connection: UUID, expires: ContinuousClock.Instant)?
        var acknowledgedCursor: DroneTerminalCursor
        var attachBaselineCursor: DroneTerminalCursor
        var sentCursor: DroneTerminalCursor
        var requiresResynchronization: Bool
        var isBackpressured = false
        var inputBucket: DroneInputTokenBucket

        init(
            record: Record,
            configuration: DroneTerminalConfiguration,
            recovered: Bool,
            outputTap: (any DronePTYOutputTap)? = nil,
            isSimulated: Bool = false
        ) {
            self.record = record
            self.outputTap = outputTap
            self.isSimulated = isSimulated
            buffer = DroneTerminalOutputBuffer(
                baseCursor: record.cursor,
                maximumBytes: configuration.maximumScrollbackBytes,
                maximumRecords: configuration.maximumScrollbackRecords
            )
            vtTracker = DroneVTScreenTracker(columns: record.columns, rows: record.rows)
            acknowledgedCursor = record.cursor
            attachBaselineCursor = record.cursor
            sentCursor = record.cursor
            requiresResynchronization = recovered
            inputBucket = DroneInputTokenBucket(
                ratePerSecond: configuration.maximumInputsPerSecond,
                burstCapacity: configuration.maximumInputBurst
            )
        }
    }

    struct Record: Codable {
        let sessionID: DroneSessionID
        let pairingID: UUID
        let workspaceID: UUID
        let tmuxName: String
        let environment: [String: String]
        var columns: UInt16
        var rows: UInt16
        var cursor: DroneTerminalCursor
        let createdAt: Date
        var closedAt: Date?
        var undoUntil: Date?
        var exited: Bool
        var lastOutputTimestamp: Double?
        var backendMode: DroneTerminalBackendMode?
        var localLaunchFingerprint: String?
        var keepOpen: Bool?
        var exitCode: Int32?
    }

    struct CreateRecord: Codable {
        let key: String
        let pairingID: UUID
        let body: DroneCreateBody
        let sessionID: DroneSessionID
        let storedAt: Date
    }

    struct Catalog: Codable {
        /// The catalog layout this build reads and writes. A catalog without a
        /// version predates versioning and uses layout 1. Future layouts prevent startup.
        static let currentSchemaVersion = 1

        var records: [Record] = []
        var creates: [CreateRecord] = []
        var schemaVersion: Int? = Catalog.currentSchemaVersion
    }

    static func tmuxName(for sessionID: DroneSessionID) -> String {
        "drone-\(sessionID.rawValue.uuidString.lowercased())"
    }

    static func loadCatalog(from url: URL, quarantine: URL, maximumBytes: Int) throws -> Catalog {
        guard FileManager.default.fileExists(atPath: url.path) else { return Catalog() }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size <= maximumBytes,
           let data = try? Data(contentsOf: url) {
            struct Header: Decodable { let schemaVersion: Int? }
            let version = try? JSONDecoder().decode(Header.self, from: data).schemaVersion
            if let version, version > Catalog.currentSchemaVersion { throw DroneProtocolError.unsupportedVersion }
            if let catalog = try? JSONDecoder().decode(Catalog.self, from: data), isTrusted(catalog) { return catalog }
        }
        do {
            let destination = quarantine.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: destination,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.moveItem(
                at: url,
                to: destination.appendingPathComponent(url.lastPathComponent)
            )
        } catch {
            throw DroneTerminalError.persistenceFailed
        }
        return Catalog()
    }

    private static func isTrusted(_ catalog: Catalog) -> Bool {
        guard (catalog.schemaVersion ?? 1) == Catalog.currentSchemaVersion else { return false }
        var sessionIDs = Set<DroneSessionID>()
        for var record in catalog.records {
            if record.localLaunchFingerprint != nil, !record.exited {
                record.exited = true
                record.exitCode = 1
            }
            guard record.tmuxName == tmuxName(for: record.sessionID),
                  sessionIDs.insert(record.sessionID).inserted
            else { return false }
        }
        return true
    }
}
#endif
