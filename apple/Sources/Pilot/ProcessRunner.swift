import Darwin
import Foundation

/// An argument-array-only subprocess invocation. Diagnostics deliberately omit
/// the environment and can redact selected arguments before they reach logs.
struct ProcessInvocation: Sendable {
    var executableURL: URL
    var arguments: [String] = []
    var currentDirectoryURL: URL?
    var environment: [String: String]?
    var timeout: Duration = .seconds(15)
    var terminationGracePeriod: Duration = .milliseconds(250)
    var standardOutputLimit = 2 * 1_024 * 1_024
    var standardErrorLimit = 256 * 1_024
    var redactedArgumentIndexes: Set<Int> = []
    /// Optional scheduling class for the child and the worker that waits on
    /// it. `nil` (the default) leaves `Process.qualityOfService` unset, so the
    /// child keeps Foundation's default class, and runs the worker at
    /// `.utility`, the runner's long-standing behavior. Set it only when the
    /// command's latency is itself measured or awaited by a user.
    var qualityOfService: QualityOfService?

    init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(15),
        terminationGracePeriod: Duration = .milliseconds(250),
        standardOutputLimit: Int = 2 * 1_024 * 1_024,
        standardErrorLimit: Int = 256 * 1_024,
        redactedArgumentIndexes: Set<Int> = [],
        qualityOfService: QualityOfService? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
        self.environment = environment
        self.timeout = timeout
        self.terminationGracePeriod = terminationGracePeriod
        self.standardOutputLimit = standardOutputLimit
        self.standardErrorLimit = standardErrorLimit
        self.redactedArgumentIndexes = redactedArgumentIndexes
        self.qualityOfService = qualityOfService
    }

    private static let developerToolPathPrefix = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:"
    private static let safeShellCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._/:=@"))

    /// A PATH that covers system and common Homebrew developer-tool installs.
    /// Resolves and caches the tool's executable URL directly when found on
    /// PATH, avoiding an intermediate `/usr/bin/env` exec per spawn.
    static func developerTool(
        _ command: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        timeout: Duration = .seconds(15),
        standardOutputLimit: Int = 2 * 1_024 * 1_024,
        standardErrorLimit: Int = 256 * 1_024
    ) -> ProcessInvocation {
        var environment = ProcessInfo.processInfo.environment
        let rawPath = environment["PATH"] ?? ""
        let effectivePath = developerToolPathPrefix + rawPath
        environment["PATH"] = effectivePath

        if let resolvedURL = ExecutablePathCache.shared.resolve(command: command, searchPath: effectivePath) {
            return ProcessInvocation(
                executableURL: resolvedURL,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                environment: environment,
                timeout: timeout,
                standardOutputLimit: standardOutputLimit,
                standardErrorLimit: standardErrorLimit
            )
        }

        return ProcessInvocation(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [command] + arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment,
            timeout: timeout,
            standardOutputLimit: standardOutputLimit,
            standardErrorLimit: standardErrorLimit
        )
    }

    fileprivate var dispatchQoS: DispatchQoS.QoSClass {
        guard let qualityOfService else { return .utility }
        return switch qualityOfService {
        case .userInteractive: .userInteractive
        case .userInitiated: .userInitiated
        case .default: .default
        case .background: .background
        case .utility: .utility
        @unknown default: .utility
        }
    }

    var redactedCommand: String {
        let rendered = arguments.enumerated().map { index, argument in
            redactedArgumentIndexes.contains(index) ? "<redacted>" : Self.shellQuoted(argument)
        }
        return ([Self.shellQuoted(executableURL.path)] + rendered).joined(separator: " ")
    }

    private static func shellQuoted(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        var isSafeASCII = true
        var isASCII = true
        for byte in value.utf8 {
            if byte >= 128 {
                isASCII = false
                break
            }
            let safe = (byte >= 97 && byte <= 122)      // a-z
                || (byte >= 65 && byte <= 90)           // A-Z
                || (byte >= 48 && byte <= 57)           // 0-9
                || byte == 45 || byte == 46 || byte == 95
                || byte == 47 || byte == 58 || byte == 61 || byte == 64 // -._/:=@
            if !safe {
                isSafeASCII = false
                break
            }
        }
        if isASCII {
            if isSafeASCII { return value }
        } else if value.unicodeScalars.allSatisfy({ safeShellCharacters.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Thread-safe cache of resolved developer-tool executable URLs keyed by
/// `(command, effectivePATH)`. Entries are invalidated automatically if a
/// launch fails so uninstalled or relocated tools recover cleanly.
private final class ExecutablePathCache: @unchecked Sendable {
    static let shared = ExecutablePathCache()

    private struct Key: Hashable {
        let command: String
        let searchPath: String
    }

    private static let maximumEntries = 64
    private let lock = NSLock()
    private var entries: [Key: URL] = [:]

    func resolve(command: String, searchPath: String) -> URL? {
        guard !command.isEmpty,
              command != ".",
              command != "..",
              !command.utf8.contains(47),
              !command.utf8.contains(0) else {
            return nil
        }

        let key = Key(command: command, searchPath: searchPath)
        lock.lock()
        if let cached = entries[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let resolved = searchExecutable(named: command, in: searchPath) else {
            return nil
        }

        lock.lock()
        if entries.count >= Self.maximumEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = resolved
        lock.unlock()
        return resolved
    }

    func invalidate(url: URL) {
        lock.lock()
        entries = entries.filter { $0.value != url }
        lock.unlock()
    }

    private func searchExecutable(named command: String, in searchPath: String) -> URL? {
        for rawDirectory in searchPath.split(separator: ":", omittingEmptySubsequences: true) {
            let dir = String(rawDirectory)
            let candidate = dir.hasSuffix("/") ? (dir + command) : (dir + "/" + command)
            var info = stat()
            guard stat(candidate, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  access(candidate, X_OK) == 0 else {
                continue
            }
            return URL(fileURLWithPath: candidate)
        }
        return nil
    }
}

struct ProcessRunResult: Sendable {
    enum Termination: Sendable, Equatable {
        case exit(Int32)
        case signal(Int32)
    }

    let termination: Termination
    let standardOutput: Data
    let standardError: Data
    let standardOutputTruncated: Bool
    let standardErrorTruncated: Bool
    let elapsed: Duration
    let redactedCommand: String

    var standardOutputString: String {
        String(decoding: standardOutput, as: UTF8.self)
    }

    var standardErrorString: String {
        String(decoding: standardError, as: UTF8.self)
    }

    /// Safe for logs: output and environment values are never interpolated.
    var diagnosticSummary: String {
        let status: String
        switch termination {
        case .exit(let code): status = "exit=\(code)"
        case .signal(let signal): status = "signal=\(signal)"
        }
        let truncation = standardOutputTruncated || standardErrorTruncated ? " output=truncated" : ""
        return "\(redactedCommand) [\(status)\(truncation)]"
    }
}

enum ProcessRunnerError: Error, Sendable, LocalizedError {
    case launch(command: String, message: String)
    case nonZeroExit(ProcessRunResult)
    case timedOut(ProcessRunResult)
    case cancelled(ProcessRunResult)
    case outputTruncated(ProcessRunResult)

    var result: ProcessRunResult? {
        switch self {
        case .launch: nil
        case .nonZeroExit(let result), .timedOut(let result), .cancelled(let result),
             .outputTruncated(let result): result
        }
    }

    var errorDescription: String? {
        switch self {
        case .launch(let command, let message):
            "Could not launch \(command): \(message)"
        case .nonZeroExit(let result):
            "Command failed: \(result.diagnosticSummary)"
        case .timedOut(let result):
            "Command timed out: \(result.diagnosticSummary)"
        case .cancelled(let result):
            "Command cancelled: \(result.diagnosticSummary)"
        case .outputTruncated(let result):
            "Command exceeded its output limit: \(result.diagnosticSummary)"
        }
    }
}

/// Runs developer tools without a shell, bounding both output streams and
/// reliably stopping children when the Swift task is cancelled or times out.
enum ProcessRunner {
    static func run(_ invocation: ProcessInvocation) async throws -> ProcessRunResult {
        let control = ProcessControl(gracePeriod: invocation.terminationGracePeriod)
        return try await withTaskCancellationHandler {
            // The worker blocks waiting on the child and its pipes; that must
            // not occupy Swift's cooperative executor, or enough concurrent
            // commands would starve other tasks.
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: invocation.dispatchQoS).async {
                    continuation.resume(with: Result { try execute(invocation, control: control) })
                }
            }
        } onCancel: {
            control.requestStop(.cancelled)
        }
    }

    /// Compatibility bridge for synchronous framework APIs. New call sites
    /// should prefer `run`; both paths use the same bounded implementation.
    static func runBlocking(_ invocation: ProcessInvocation) throws -> ProcessRunResult {
        try execute(
            invocation,
            control: ProcessControl(gracePeriod: invocation.terminationGracePeriod),
            cancellationProbe: {
                withUnsafeCurrentTask { $0?.isCancelled ?? false }
            }
        )
    }

    /// Builds the child without launching it. Internal so tests can confirm
    /// the scheduling class a caller gets when it does not opt in.
    static func makeProcess(for invocation: ProcessInvocation) -> Process {
        let process = Process()
        process.executableURL = invocation.executableURL
        process.arguments = invocation.arguments
        process.currentDirectoryURL = invocation.currentDirectoryURL
        if let environment = invocation.environment { process.environment = environment }
        // Leave the child at Foundation's default unless a caller opts in:
        // assigning `.utility` here would demote every background command.
        if let qualityOfService = invocation.qualityOfService {
            process.qualityOfService = qualityOfService
        }
        return process
    }

    private static func execute(
        _ invocation: ProcessInvocation,
        control: ProcessControl,
        cancellationProbe: (() -> Bool)? = nil
    ) throws -> ProcessRunResult {
        let process = makeProcess(for: invocation)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let stdout = OutputCapture(limit: invocation.standardOutputLimit)
        let stderr = OutputCapture(limit: invocation.standardErrorLimit)
        defer {
            stdoutPipe.fileHandleForReading.closeFile()
            stderrPipe.fileHandleForReading.closeFile()
            stdoutPipe.fileHandleForWriting.closeFile()
            stderrPipe.fileHandleForWriting.closeFile()
        }

        let started = ContinuousClock.now
        let waker: EventWaker
        do {
            waker = try EventWaker()
            try stdout.makeNonblocking(stdoutPipe.fileHandleForReading)
            try stderr.makeNonblocking(stderrPipe.fileHandleForReading)
            // Exit and stop requests only wake the worker's wait below; the
            // loop itself re-reads all process and pipe state after waking.
            process.terminationHandler = { _ in waker.signal() }
            control.setStopHandler { waker.signal() }
            try process.run()
        } catch {
            ExecutablePathCache.shared.invalidate(url: invocation.executableURL)
            throw ProcessRunnerError.launch(
                command: invocation.redactedCommand,
                message: error.localizedDescription
            )
        }

        control.register(processIdentifier: process.processIdentifier)
        stdoutPipe.fileHandleForWriting.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()

        let stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let stderrFD = stderrPipe.fileHandleForReading.fileDescriptor
        let deadline = started.advanced(by: invocation.timeout)

        // Reuse one 16 KiB read buffer across stdout, stderr, and all poll cycles
        // instead of allocating and zero-filling a fresh buffer on every drain.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16 * 1_024) { readScratch in
            while true {
                let running = process.isRunning
                // Retire the PID before waiting on inherited pipes. Cancellation
                // must never signal a PID that the OS could have reused.
                if !running { control.childDidExit() }
                if cancellationProbe?() == true { control.requestStop(.cancelled) }
                if ContinuousClock.now >= deadline { control.requestStop(.timedOut) }

                stdout.drainAvailable(stdoutFD, scratch: readScratch)
                stderr.drainAvailable(stderrFD, scratch: readScratch)
                if !running && ((stdout.reachedEOF && stderr.reachedEOF) || control.stopReason != nil) {
                    break
                }

                // Block until pipe data or EOF, a wake (child exit or a stop
                // request), or the nearest timer — no periodic busy-poll.
                var wait = control.stopReason == nil
                    ? ContinuousClock.now.duration(to: deadline)
                    : Self.stopSettleInterval
                if cancellationProbe != nil { wait = min(wait, Self.cancellationProbeInterval) }
                waker.wait(
                    stdoutDescriptor: stdout.reachedEOF ? nil : stdoutFD,
                    stderrDescriptor: stderr.reachedEOF ? nil : stderrFD,
                    timeout: wait
                )
            }
        }
        let stopReason = control.finish()

        let termination: ProcessRunResult.Termination = switch process.terminationReason {
        case .exit: .exit(process.terminationStatus)
        case .uncaughtSignal: .signal(process.terminationStatus)
        @unknown default: .signal(process.terminationStatus)
        }
        let stdoutSnapshot = stdout.snapshot()
        let stderrSnapshot = stderr.snapshot()
        let result = ProcessRunResult(
            termination: termination,
            standardOutput: stdoutSnapshot.data,
            standardError: stderrSnapshot.data,
            standardOutputTruncated: stdoutSnapshot.truncated,
            standardErrorTruncated: stderrSnapshot.truncated,
            elapsed: started.duration(to: .now),
            redactedCommand: invocation.redactedCommand
        )

        switch stopReason {
        case .cancelled: throw ProcessRunnerError.cancelled(result)
        case .timedOut: throw ProcessRunnerError.timedOut(result)
        case nil: break
        }
        if result.standardOutputTruncated || result.standardErrorTruncated {
            throw ProcessRunnerError.outputTruncated(result)
        }
        guard result.termination == .exit(0) else {
            throw ProcessRunnerError.nonZeroExit(result)
        }
        return result
    }

    /// The blocking bridge has no cancellation event to observe, so its waits
    /// are capped to keep the cancellation probe responsive.
    private static let cancellationProbeInterval: Duration = .milliseconds(50)

    /// Defensive wait bound after a stop request, in case the termination
    /// handler's wake is missed; exit normally wakes the wait immediately.
    private static let stopSettleInterval: Duration = .milliseconds(100)

    /// poll(2) timeout: rounds up so a positive remainder never spins at zero
    /// milliseconds, and saturates instead of overflowing Int32.
    static func pollMilliseconds(for duration: Duration) -> Int32 {
        guard duration > .zero else { return 0 }
        guard duration < .milliseconds(Int32.max) else { return Int32.max }
        let components = duration.components
        let milliseconds = components.seconds * 1_000
            + (components.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: milliseconds)
    }
}

/// A nonblocking self-pipe that lets the termination handler and stop requests
/// wake the worker's poll(2) wait. Close-on-exec keeps both ends out of
/// children, and the descriptors stay open until every signaller has released
/// its reference, so a late termination handler can never hit a reused
/// descriptor.
private final class EventWaker: @unchecked Sendable {
    private let readDescriptor: Int32
    private let writeDescriptor: Int32

    init() throws {
        var descriptors: (Int32, Int32) = (-1, -1)
        let status = withUnsafeMutablePointer(to: &descriptors) { ptr in
            ptr.withMemoryRebound(to: Int32.self, capacity: 2) { raw in
                Darwin.pipe(raw)
            }
        }
        guard status == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        readDescriptor = descriptors.0
        writeDescriptor = descriptors.1
        _ = fcntl(readDescriptor, F_SETFL, fcntl(readDescriptor, F_GETFL) | O_NONBLOCK)
        _ = fcntl(readDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeDescriptor, F_SETFL, fcntl(writeDescriptor, F_GETFL) | O_NONBLOCK)
        _ = fcntl(writeDescriptor, F_SETFD, FD_CLOEXEC)
    }

    deinit {
        Darwin.close(readDescriptor)
        Darwin.close(writeDescriptor)
    }

    func signal() {
        var token: UInt8 = 1
        _ = Darwin.write(writeDescriptor, &token, 1)
    }

    /// Blocks until any descriptor is readable, a wake token arrives, or the
    /// timeout lapses, then drains pending tokens so a handled wake cannot
    /// spin the caller.
    func wait(stdoutDescriptor: Int32?, stderrDescriptor: Int32?, timeout: Duration) {
        var pollCount: nfds_t = 1
        var descriptors = (
            pollfd(fd: readDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: -1, events: Int16(POLLIN), revents: 0),
            pollfd(fd: -1, events: Int16(POLLIN), revents: 0)
        )
        if let stdoutDescriptor {
            descriptors.1.fd = stdoutDescriptor
            pollCount += 1
        }
        if let stderrDescriptor {
            if pollCount == 1 {
                descriptors.1.fd = stderrDescriptor
            } else {
                descriptors.2.fd = stderrDescriptor
            }
            pollCount += 1
        }
        let timeoutMs = ProcessRunner.pollMilliseconds(for: timeout)
        withUnsafeMutablePointer(to: &descriptors) { ptr in
            ptr.withMemoryRebound(to: pollfd.self, capacity: 3) { raw in
                _ = Darwin.poll(raw, pollCount, timeoutMs)
            }
        }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { drained in
            guard let base = drained.baseAddress else { return }
            while Darwin.read(readDescriptor, base, drained.count) == drained.count {}
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}

/// Owned exclusively by the command's worker. No blocking reads or orphaned
/// reader threads, even when grandchildren inherit the command's output pipes.
private final class OutputCapture {
    private let limit: Int
    private var data = Data()
    private var truncated = false
    private(set) var reachedEOF = false

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    func makeNonblocking(_ handle: FileHandle) throws {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func drainAvailable(_ descriptor: Int32, scratch: UnsafeMutableBufferPointer<UInt8>) {
        guard !reachedEOF, let base = scratch.baseAddress else { return }
        // Bound each pass so a continuously writing child cannot starve the
        // other stream, deadline checks, or cancellation.
        for _ in 0..<4 {
            let bytesRead = Darwin.read(descriptor, base, scratch.count)
            if bytesRead == 0 {
                reachedEOF = true
                return
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { reachedEOF = true }
                return
            }
            let remaining = max(0, limit - data.count)
            if remaining > 0 {
                data.append(base, count: min(bytesRead, remaining))
            }
            if bytesRead > remaining { truncated = true }
        }
    }

    func snapshot() -> (data: Data, truncated: Bool) {
        return (data, truncated)
    }
}

private final class ProcessControl: @unchecked Sendable {
    enum StopReason {
        case cancelled
        case timedOut
    }

    private let lock = NSLock()
    private let gracePeriod: Duration
    private var processIdentifier: pid_t?
    private var requestedStop: StopReason?
    private var onStopRequested: (@Sendable () -> Void)?
    private var finished = false

    init(gracePeriod: Duration) {
        self.gracePeriod = gracePeriod
    }

    func register(processIdentifier: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        self.processIdentifier = processIdentifier
        let shouldStop = requestedStop != nil && !finished
        if shouldStop { terminateThenKill(processIdentifier) }
    }

    /// Wakes the worker's event wait when a stop arrives after the child has
    /// already exited, where no termination handler will fire again.
    func setStopHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        onStopRequested = handler
    }

    func requestStop(_ reason: StopReason) {
        lock.lock()
        defer { lock.unlock() }
        guard requestedStop == nil, !finished else { return }
        requestedStop = reason
        if let processIdentifier { terminateThenKill(processIdentifier) }
        onStopRequested?()
    }

    func childDidExit() {
        lock.lock()
        defer { lock.unlock() }
        processIdentifier = nil
    }

    var stopReason: StopReason? {
        lock.lock()
        defer { lock.unlock() }
        return requestedStop
    }

    func finish() -> StopReason? {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        processIdentifier = nil
        return requestedStop
    }

    private func terminateThenKill(_ pid: pid_t) {
        Darwin.kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + gracePeriod.timeInterval
        ) {
            // The queue owns this bounded escalation, not ProcessControl, so
            // retaining self cannot form a cycle. Keep it alive in optimized
            // blocking calls until the scheduled kill has checked ownership.
            self.lock.lock()
            defer { self.lock.unlock() }
            let shouldKill = !self.finished && self.processIdentifier == pid
            if shouldKill { Darwin.kill(pid, SIGKILL) }
        }
    }
}
