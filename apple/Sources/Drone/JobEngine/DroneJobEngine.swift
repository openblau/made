import Darwin
import Foundation

final class DroneJobEngine: @unchecked Sendable {
    private struct ExecutionOutcome {
        var state: DroneJobState
        var result: DroneJobResult?
        var failure: DroneJobFailure?
    }

    private let store: DroneJobStore
    let workspaces: DroneWorkspaceRegistry
    private let limits: DroneJobEngineLimits
    private let gitExecutablePath: String
    private let controlsLock = NSCondition()
    private var pendingAcceptances = 0
    private var stopping = false
    private var controls: [DroneJobID: DroneProcessGroupControl] = [:]
    private var harvestTasks: [DroneJobID: Task<Void, Never>] = [:]
    private let purgeTimer: any DispatchSourceTimer
    private let processGroupMembers: DroneProcessGroupMembers
    private let secretLookup: (@Sendable (String) throws -> String)?
    private let harvestManager: DroneHarvestManager?
    private var localJobEnvironments: [DroneJobID: [String: String]] = [:]
    private let onJobLifecycle: (@Sendable (DroneJobSnapshot) -> Void)?

    /// `purgeInterval` bounds how long a finished record may outlive the
    /// idempotency lifetime (or its controller's revocation) on disk and in
    /// memory, independent of whether any controller creates new jobs.
    /// `processGroupMembers` lists a finished job's surviving group members;
    /// only proofs replace it, to model a member that outlives SIGKILL.
    init(
        stateURL: URL,
        workspaces: DroneWorkspaceRegistry,
        limits: DroneJobEngineLimits = DroneJobEngineLimits(),
        gitExecutablePath: String = "/usr/bin/git",
        purgeInterval: TimeInterval = 15 * 60,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        processGroupMembers: @escaping DroneProcessGroupMembers = { DroneProcessTable.liveMembers(ofGroup: $0) },
        secretLookup: (@Sendable (String) throws -> String)? = nil,
        harvestManager: DroneHarvestManager? = nil,
        onJobLifecycle: (@Sendable (DroneJobSnapshot) -> Void)? = nil
    ) throws {
        guard limits.maximumJobsPerController > 0,
              limits.maximumConcurrentJobs > 0,
              limits.maximumHistoryEvents >= 3,
              limits.maximumHistoryOutputBytes > 0,
              limits.maximumStoredRecordBytes > 0,
              limits.cancellationGracePeriod >= 0,
              limits.processGroupExitTimeout.isFinite,
              limits.processGroupExitTimeout >= 0, limits.processGroupExitTimeout <= 10,
              purgeInterval.isFinite, purgeInterval > 0
        else { throw DroneJobError.invalidRequest }
        self.limits = limits
        self.processGroupMembers = processGroupMembers
        self.workspaces = workspaces
        self.gitExecutablePath = gitExecutablePath
        self.secretLookup = secretLookup
        self.harvestManager = harvestManager
        self.onJobLifecycle = onJobLifecycle
        let store = try DroneJobStore(stateURL: stateURL, limits: limits, now: now)
        self.store = store
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + purgeInterval, repeating: purgeInterval)
        // Capture only the store so the timer never extends the engine's lifetime.
        timer.setEventHandler { _ = try? store.purgeExpired() }
        purgeTimer = timer
        timer.resume()
    }

    deinit {
        purgeTimer.cancel()
    }

    /// Removes finished records past the idempotency lifetime for every
    /// controller. Also runs on `purgeInterval` without any caller.
    @discardableResult
    func purgeExpiredJobs() throws -> Int {
        try store.purgeExpired()
    }

    /// Deletes a revoked controller's finished records and ensures its
    /// in-flight records are deleted by the next purge once they finish.
    @discardableResult
    func removeFinishedJobs(controllerID: UUID) throws -> Int {
        try store.removeFinishedJobs(controllerID: controllerID)
    }

    /// Job records recovery moved aside instead of loading; nonzero is unhealthy storage.
    var quarantinedRecordCount: Int { store.quarantinedEntryCount }

    /// Worker ledger entries for process groups that could not be confirmed
    /// gone, kept even after the job records expire; nonzero is unhealthy
    /// storage (#441).
    var unverifiedProcessGroupCount: Int { store.unverifiedProcessGroupCount }

    var runningJobCount: Int {
        controlsLock.lock()
        defer { controlsLock.unlock() }
        return controls.count
    }

    /// Instrumentation counters for verifying single-barrier launch persistence.
    var storeJobCount: Int { store.jobCount }
    var storeCanonicalWriteCount: Int { store.canonicalWriteCount }
    var storeSidecarOpenCount: Int { store.sidecarOpenCount }
    var storeSidecarBarrierFsyncCount: Int { store.sidecarBarrierFsyncCount }

    func editReceipt(
        controllerID: UUID,
        idempotencyKey: String,
        now currentTime: TimeInterval? = nil
    ) -> DroneEditReceipt? {
        store.editReceipt(controllerID: controllerID, idempotencyKey: idempotencyKey, now: currentTime)
    }

    func storeEditReceipt(_ receipt: DroneEditReceipt) throws {
        try store.storeEditReceipt(receipt)
    }

    func allSnapshots() -> [DroneJobSnapshot] {
        store.allSnapshots()
    }

    func createJob(
        _ create: DroneJobCreate,
        localEnvironment: [String: String] = [:]
    ) throws -> DroneJobSnapshot {
        do {
            try DroneJobRequestValidator.validate(create, limits: limits)
        } catch let error as DroneProtocolError {
            switch error {
            case .resourceLimit: throw DroneJobError.resourceLimit
            default: throw DroneJobError.unauthorized
            }
        }
        try validateWorkspaceAccess(for: create.request)
        try beginAcceptance()
        defer { endAcceptance() }
        // Persistence may block. Never hold the lifecycle lock across it.
        let created = try store.create(create)
        if created.isNew {
            onJobLifecycle?(created.snapshot)
            controlsLock.lock()
            if !localEnvironment.isEmpty {
                localJobEnvironments[created.snapshot.id] = localEnvironment
            }
            startLocked(id: created.snapshot.id)
            controlsLock.unlock()
        }
        return created.snapshot
    }

    private func beginAcceptance() throws {
        controlsLock.lock()
        defer { controlsLock.unlock() }
        guard !stopping else { throw DroneJobError.shuttingDown }
        pendingAcceptances += 1
    }

    private func endAcceptance() {
        controlsLock.lock()
        pendingAcceptances -= 1
        controlsLock.broadcast()
        controlsLock.unlock()
    }

    func snapshot(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        try store.snapshot(id: id, controllerID: controllerID)
    }

    func snapshot(controllerID: UUID, idempotencyKey: String) throws -> DroneJobSnapshot {
        try store.snapshot(controllerID: controllerID, idempotencyKey: idempotencyKey)
    }

    func snapshot(controllerID: UUID, toolRequestID: UUID) throws -> DroneJobSnapshot {
        try store.snapshot(controllerID: controllerID, toolRequestID: toolRequestID)
    }

    func seekOutputCursor(
        id: DroneJobID,
        controllerID: UUID,
        outputSequence: UInt64,
        offsets: DroneToolStreamOffsets,
        outputLimit: Int,
        isDiff: Bool,
        allowTailResync: Bool
    ) throws -> DroneJobCursorSeekResult {
        try store.seekOutputCursor(
            id: id,
            controllerID: controllerID,
            outputSequence: outputSequence,
            offsets: offsets,
            outputLimit: outputLimit,
            isDiff: isDiff,
            allowTailResync: allowTailResync
        )
    }

    func events(
        id: DroneJobID,
        controllerID: UUID,
        afterSequence: UInt64,
        maximumEvents: Int = 256
    ) throws -> DroneJobEventPage {
        try store.events(
            id: id,
            controllerID: controllerID,
            afterSequence: afterSequence,
            maximumEvents: maximumEvents
        )
    }

    func waitForChange(id: DroneJobID, controllerID: UUID, afterSequence: UInt64) async {
        await store.waitForChange(id: id, controllerID: controllerID, afterSequence: afterSequence)
    }

    func cancelJob(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        let snapshot = try store.requestCancellation(id: id, controllerID: controllerID)
        controlsLock.lock()
        let control = controls[id]
        let harvestTask = harvestTasks[id]
        controlsLock.unlock()
        control?.cancel()
        harvestTask?.cancel()
        return snapshot
    }

    /// Stops accepting work immediately, then cancels and reaps all owned
    /// process groups and in-flight harvests in parallel off `DispatchQueue.global(qos: .utility)`.
    /// False means the bounded wait expired; durable state is never deleted.
    func shutdown(timeout: TimeInterval = 5) async -> Bool {
        let boundedTimeout = timeout.isFinite ? min(10, max(0, timeout)) : 5
        let deadline = ContinuousClock.now + .seconds(boundedTimeout)
        let (activeControls, activeHarvests) = beginShutdown()
        return await DroneProcessWorkerPool.io.runAsync { [self] in
            // Do not wait on persistence here: a task may already be blocked
            // in the store. Cancel every active group and harvest in parallel now;
            // each job worker reaps its process group and persists cancellation
            // concurrently on its own sharded lock.
            for control in activeControls { control.cancel() }
            for harvestTask in activeHarvests { harvestTask.cancel() }
            return waitForShutdown(deadline: deadline)
        }
    }

    private func beginShutdown() -> ([DroneProcessGroupControl], [Task<Void, Never>]) {
        controlsLock.lock()
        defer { controlsLock.unlock() }
        stopping = true
        return (Array(controls.values), Array(harvestTasks.values))
    }

    private func waitForShutdown(deadline: ContinuousClock.Instant) -> Bool {
        controlsLock.lock()
        defer { controlsLock.unlock() }
        while pendingAcceptances > 0 || !controls.isEmpty {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let components = remaining.components
            let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
            _ = controlsLock.wait(until: Date().addingTimeInterval(seconds))
        }
        return true
    }

    // Caller holds controlsLock only for task registration, never persistence.
    private func startLocked(id: DroneJobID) {
        let control = DroneProcessGroupControl(
            gracePeriod: limits.cancellationGracePeriod,
            exitTimeout: limits.processGroupExitTimeout,
            liveMembers: processGroupMembers
        )
        if stopping { control.cancel() }
        controls[id] = control
        DroneProcessWorkerPool.jobs.submit { [self] in
            var deferredRelease = false
            var activeScrubber: DroneSecretScrubber?
            defer {
                if !deferredRelease {
                    releaseControl(id: id)
                }
            }
            do {
                let snapshot = try store.beginExecution(id: id)
                onJobLifecycle?(snapshot)
                if snapshot.cancellationRequested { control.cancel() }
                let outcome = try execute(job: snapshot, control: control, scrubber: &activeScrubber)
                if outcome.state == .completed,
                   let harvestSpec = snapshot.request.harvest,
                   let harvestManager {
                    let workspaceRoot = try workspaces.root(
                        for: snapshot.request.workspaceID,
                        workspaceKey: snapshot.request.workspaceKey
                    )
                    let workspaceId = snapshot.request.effectiveWorkspaceId
                    let jobId = id.rawValue.uuidString
                    let survived = control.processGroupSurvived
                    let harvestScrubber = activeScrubber
                    let shouldAbortBeforeHarvest: Bool = controlsLock.withLock {
                        if stopping || control.requestedStop != nil || store.isCancellationRequested(id: id) {
                            return true
                        }
                        deferredRelease = true
                        let harvestTask = Task { [self] in
                            defer { releaseControl(id: id) }
                            do {
                                try Task.checkCancellation()
                                let artifact = try await harvestManager.harvest(
                                    workspaceRoot: workspaceRoot,
                                    workspaceId: workspaceId,
                                    jobId: jobId,
                                    spec: harvestSpec,
                                    ownerControllerId: snapshot.controllerID
                                )
                                try Task.checkCancellation()
                                try store.finish(
                                    id: id,
                                    state: outcome.state,
                                    result: outcome.result,
                                    failure: outcome.failure,
                                    processGroupSurvived: survived,
                                    harvestArtifact: artifact
                                )
                                if let finalSnap = try? store.snapshot(id: id, controllerID: snapshot.controllerID) {
                                    onJobLifecycle?(finalSnap)
                                }
                            } catch is CancellationError {
                                try? store.finish(
                                    id: id,
                                    state: .cancelled,
                                    result: outcome.result,
                                    failure: nil,
                                    processGroupSurvived: survived
                                )
                                if let finalSnap = try? store.snapshot(id: id, controllerID: snapshot.controllerID) {
                                    onJobLifecycle?(finalSnap)
                                }
                            } catch {
                                let sanitized = DroneJobFailureSanitizer.sanitize(
                                    error,
                                    scrubber: harvestScrubber
                                )
                                try? store.finish(
                                    id: id,
                                    state: .failed,
                                    result: outcome.result,
                                    failure: DroneJobFailure(
                                        code: .harvestFailed,
                                        message: sanitized
                                    ),
                                    processGroupSurvived: survived
                                )
                                if let finalSnap = try? store.snapshot(id: id, controllerID: snapshot.controllerID) {
                                    onJobLifecycle?(finalSnap)
                                }
                            }
                        }
                        harvestTasks[id] = harvestTask
                        return false
                    }
                    if shouldAbortBeforeHarvest {
                        try store.finish(
                            id: id,
                            state: .cancelled,
                            result: outcome.result,
                            failure: nil,
                            processGroupSurvived: survived
                        )
                    }
                    return
                }
                // The runner has already killed the group and waited for it
                // to disappear; a survivor is recorded on the job (#441).
                try store.finish(
                    id: id,
                    state: outcome.state,
                    result: outcome.result,
                    failure: outcome.failure,
                    processGroupSurvived: control.processGroupSurvived
                )
                if let finalSnap = try? store.snapshot(id: id, controllerID: snapshot.controllerID) {
                    onJobLifecycle?(finalSnap)
                }
            } catch {
                let failure: DroneJobFailure
                if (error as? DroneJobError) == .secretResolutionFailed {
                    failure = DroneJobFailure(
                        code: .secretResolutionFailed,
                        message: "Secret resolution failed."
                    )
                } else {
                    let code: DroneJobFailureCode = switch operationKind(for: id) {
                    case .process, .gitStatus, .gitDiff: .launchFailed
                    default: .operationFailed
                    }
                    let safeMessage = DroneJobFailureSanitizer.sanitize(
                        error,
                        scrubber: activeScrubber
                    )
                    failure = DroneJobFailure(code: code, message: safeMessage)
                }
                try? store.finish(
                    id: id,
                    state: .failed,
                    result: nil,
                    failure: failure,
                    processGroupSurvived: control.processGroupSurvived
                )
                if let controllerID = try? store.controllerID(for: id),
                   let finalSnap = try? store.snapshot(id: id, controllerID: controllerID) {
                    onJobLifecycle?(finalSnap)
                }
            }
        }
    }

    private func releaseControl(id: DroneJobID) {
        controlsLock.lock()
        controls.removeValue(forKey: id)
        harvestTasks.removeValue(forKey: id)
        localJobEnvironments.removeValue(forKey: id)
        controlsLock.broadcast()
        controlsLock.unlock()
    }

    private func execute(
        job: DroneJobSnapshot,
        control: DroneProcessGroupControl,
        scrubber: inout DroneSecretScrubber?
    ) throws -> ExecutionOutcome {
        if control.requestedStop != nil {
            return ExecutionOutcome(state: .cancelled, result: nil, failure: nil)
        }
        let id = job.id
        var baseEnvironment = try DroneJobEnvironment.make(requested: job.request.environment)
        let localOverrides: [String: String]? = controlsLock.withLock { localJobEnvironments[id] }
        if let localOverrides {
            for (key, value) in localOverrides {
                baseEnvironment[key] = value
            }
        }
        switch job.request.operation {
        case .process(let operation):
            let directory = try workspaces.resolve(
                operation.relativeDirectory,
                workspaceID: job.request.workspaceID,
                workspaceKey: job.request.workspaceKey
            )
            let spawnEnvironment: [String: String]
            let outputScrubber: DroneSecretScrubber?
            if let envReferences = job.request.environmentReferences, !envReferences.isEmpty {
                guard let secretLookup else { throw DroneJobError.secretResolutionFailed }
                let resolved: DroneSpawnEnvironment
                do {
                    resolved = try DroneSpawnEnvironmentBuilder().build(
                        baseEnvironment: baseEnvironment,
                        environmentReferences: envReferences,
                        secretLookup: secretLookup
                    )
                } catch {
                    throw DroneJobError.secretResolutionFailed
                }
                spawnEnvironment = resolved.environment
                outputScrubber = resolved.scrubber
                scrubber = resolved.scrubber
            } else {
                spawnEnvironment = baseEnvironment
                outputScrubber = nil
            }
            return try runProcess(
                operation,
                id: id,
                directory: directory,
                environment: spawnEnvironment,
                outputScrubber: outputScrubber,
                control: control
            )
        case .readFile(let operation):
            let data = try DroneWorkspaceOperations.readFile(
                workspace: workspaces,
                workspaceID: job.request.workspaceID,
                workspaceKey: job.request.workspaceKey,
                operation: operation
            )
            return ExecutionOutcome(state: .completed, result: .file(data), failure: nil)
        case .writeFile(let operation):
            let count = try DroneWorkspaceOperations.writeFile(
                workspace: workspaces,
                workspaceID: job.request.workspaceID,
                workspaceKey: job.request.workspaceKey,
                operation: operation
            )
            return ExecutionOutcome(state: .completed, result: .bytesWritten(count), failure: nil)
        case .conditionalEdit(let operation):
            let result = try DroneWorkspaceOperations.conditionalEdit(
                workspace: workspaces,
                workspaceID: job.request.workspaceID,
                workspaceKey: job.request.workspaceKey,
                operation: operation
            )
            return ExecutionOutcome(state: .completed, result: .fileEdit(result), failure: nil)
        case .listDirectory(let operation):
            let entries = try DroneWorkspaceOperations.listDirectory(
                workspace: workspaces,
                workspaceID: job.request.workspaceID,
                workspaceKey: job.request.workspaceKey,
                operation: operation
            )
            return ExecutionOutcome(state: .completed, result: .directory(entries), failure: nil)
        case .gitStatus(let operation):
            let process = DroneProcessOperation(
                executablePath: gitExecutablePath,
                arguments: [
                    "--no-optional-locks", "status", "--porcelain=v1", "--branch", "-z",
                ],
                relativeDirectory: operation.relativeDirectory,
                timeoutMilliseconds: operation.timeoutMilliseconds,
                standardOutputLimit: operation.outputLimit,
                standardErrorLimit: operation.outputLimit
            )
            return try runProcess(
                process,
                id: id,
                directory: workspaces.resolve(
                    operation.relativeDirectory,
                    workspaceID: job.request.workspaceID,
                    workspaceKey: job.request.workspaceKey
                ),
                environment: baseEnvironment,
                outputScrubber: nil,
                control: control
            )
        case .gitDiff(let operation):
            var arguments = [
                "--no-optional-locks", "diff", "--no-ext-diff", "--no-textconv",
                "-U\(operation.contextLines)",
            ]
            let paths = operation.effectiveRelativePaths
            if !paths.isEmpty {
                arguments.append("--")
                arguments.append(contentsOf: paths)
            }
            let process = DroneProcessOperation(
                executablePath: gitExecutablePath,
                arguments: arguments,
                relativeDirectory: operation.relativeDirectory,
                timeoutMilliseconds: operation.timeoutMilliseconds,
                standardOutputLimit: operation.outputLimit,
                standardErrorLimit: operation.outputLimit
            )
            return try runProcess(
                process,
                id: id,
                directory: workspaces.resolve(
                    operation.relativeDirectory,
                    workspaceID: job.request.workspaceID,
                    workspaceKey: job.request.workspaceKey
                ),
                environment: baseEnvironment,
                outputScrubber: nil,
                control: control
            )
        }
    }

    private func runProcess(
        _ operation: DroneProcessOperation,
        id: DroneJobID,
        directory: URL,
        environment: [String: String],
        outputScrubber: DroneSecretScrubber?,
        control: DroneProcessGroupControl
    ) throws -> ExecutionOutcome {
        let overrideGrace = operation.cancellationGracePeriodMilliseconds.map { TimeInterval($0) / 1_000 }
        control.configure(gracePeriod: overrideGrace, signal: operation.cancellationSignal.posixSignal)
        let outcome = try DroneProcessRunner.run(
            operation: operation,
            currentDirectory: directory,
            environment: environment,
            control: control,
            outputScrubber: outputScrubber,
            beforeLaunch: { [store] in
                try store.markLaunching(id: id)
            },
            onLaunch: { [store] group in
                try store.recordProcessGroup(id: id, group: group)
            },
            onOutput: { [store, limits] stream, data in
                let chunkSize = min(DroneLimits.maxOutputChunkBytes, limits.maximumHistoryOutputBytes)
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = min(offset + chunkSize, data.endIndex)
                    let chunk = (offset == data.startIndex && end == data.endIndex)
                        ? data
                        : Data(data[offset ..< end])
                    try store.appendOutput(id: id, stream: stream, data: chunk)
                    offset = end
                }
            },
            onTruncated: { [store] stream in
                try store.appendTruncation(id: id, stream: stream)
            }
        )
        let result = DroneJobResult.process(DroneProcessResult(
            exitCode: outcome.exitCode,
            signal: outcome.signal,
            standardOutputTruncated: outcome.standardOutputTruncated,
            standardErrorTruncated: outcome.standardErrorTruncated,
            resourceUsage: outcome.resourceUsage
        ))
        if outcome.wasCancelled {
            return ExecutionOutcome(state: .cancelled, result: result, failure: nil)
        }
        if outcome.deadlineExceeded {
            return ExecutionOutcome(
                state: .failed,
                result: result,
                failure: DroneJobFailure(
                    code: .deadlineExceeded,
                    message: "The process exceeded its execution deadline."
                )
            )
        }
        if outcome.exitCode == 0 {
            return ExecutionOutcome(state: .completed, result: result, failure: nil)
        }
        let failureMessage: String = if let signal = outcome.signal {
            "Process terminated by signal \(signal)."
        } else if let exitCode = outcome.exitCode {
            "Process exited with status \(exitCode)."
        } else {
            "Process exited unsuccessfully."
        }
        return ExecutionOutcome(
            state: .failed,
            result: result,
            failure: DroneJobFailure(
                code: .nonZeroExit,
                message: failureMessage
            )
        )
    }

    private func validateWorkspaceAccess(for request: DroneJobRequest) throws {
        switch request.operation {
        case .process(let operation):
            _ = try workspaces.resolve(
                operation.relativeDirectory,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
        case .readFile(let operation):
            _ = try workspaces.resolve(
                operation.relativePath,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
        case .writeFile(let operation):
            _ = try workspaces.resolve(
                operation.relativePath,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey,
                allowMissingLeaf: true
            )
        case .conditionalEdit(let operation):
            _ = try workspaces.resolve(
                operation.relativePath,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
        case .listDirectory(let operation):
            _ = try workspaces.resolve(
                operation.relativePath,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
        case .gitStatus(let operation):
            _ = try workspaces.resolve(
                operation.relativeDirectory,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
        case .gitDiff(let operation):
            _ = try workspaces.resolve(
                operation.relativeDirectory,
                workspaceID: request.workspaceID,
                workspaceKey: request.workspaceKey
            )
            for path in operation.effectiveRelativePaths {
                _ = try workspaces.resolve(
                    path,
                    workspaceID: request.workspaceID,
                    workspaceKey: request.workspaceKey,
                    allowMissingLeaf: true
                )
            }
        }
    }

    private func operationKind(for id: DroneJobID) -> DroneJobOperation? {
        try? store.operation(for: id)
    }
}

/// Converts OS, POSIX, and harvest errors into bounded, single-line, path-safe
/// diagnostics and scrubs them through `DroneSecretScrubber` whenever secret
/// references are active for the job.
enum DroneJobFailureSanitizer {
    static func sanitize(_ error: any Error, scrubber: DroneSecretScrubber?) -> String {
        let raw: String
        if let posix = error as? POSIXError {
            raw = formatPOSIX(posix.code.rawValue)
        } else if let harvestError = error as? DroneHarvestError {
            raw = formatHarvestError(harvestError)
        } else if error is DroneJobError || error is DroneProtocolError {
            raw = String(describing: error)
        } else {
            let nsError = error as NSError
            if nsError.domain == NSPOSIXErrorDomain {
                raw = formatPOSIX(Int32(clamping: nsError.code))
            } else {
                let safeDomain = nsError.domain.filter {
                    $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-")
                }
                raw = safeDomain.isEmpty
                    ? "OS error (\(nsError.code))."
                    : "OS error (\(safeDomain) \(nsError.code))."
            }
        }
        return clampAndScrub(raw, scrubber: scrubber)
    }

    static func clampAndScrub(_ message: String, scrubber: DroneSecretScrubber?) -> String {
        let scalars = message.unicodeScalars.map { scalar -> UnicodeScalar in
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return UnicodeScalar(0x20)
            }
            return scalar
        }
        var cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        if let scrubber, scrubber.hasPatterns {
            let scrubbed = scrubber.scrubText(cleaned)
            if scrubbed.isEmpty || !scrubber.assertNoSecretsInLog(scrubbed) {
                cleaned = "Operation failed (diagnostic redacted)."
            } else {
                cleaned = scrubbed.trimmingCharacters(in: .whitespaces)
            }
        }
        if cleaned.utf8.count > DroneToolValidation.maxFailureReasonBytes {
            var bytes = Array(cleaned.utf8.prefix(DroneToolValidation.maxFailureReasonBytes))
            while !bytes.isEmpty, (bytes[bytes.count - 1] & 0xC0) == 0x80 {
                bytes.removeLast()
            }
            cleaned = String(decoding: bytes, as: UTF8.self)
        }
        return cleaned.isEmpty ? "Operation failed." : cleaned
    }

    private static func formatPOSIX(_ code: Int32) -> String {
        let detail = Darwin.strerror(code).map { String(cString: $0) } ?? "errno \(code)"
        return "POSIX \(code): \(detail)."
    }

    private static func formatHarvestError(_ error: DroneHarvestError) -> String {
        switch error {
        case .invalidWorkspaceId: "Harvest rejected invalid workspace identifier."
        case .invalidJobId: "Harvest rejected invalid job identifier."
        case .invalidWorkspaceRoot: "Harvest workspace root is invalid."
        case .invalidPattern: "Harvest pattern is invalid."
        case .tooManyPatterns(_, let limit): "Harvest exceeded maximum \(limit) patterns."
        case .symlinkEscape: "Harvest rejected symbolic link escaping workspace."
        case .tooManyMatchedFiles(_, let limit): "Harvest matched more than \(limit) files."
        case .archiveTooLarge(_, let limit): "Harvest archive exceeded \(limit) byte limit."
        case .archiveCreationFailed(let code): "Harvest archive creation failed (code \(code))."
        case .archiveNotFound: "Harvest archive not found."
        case .invalidArchivePath: "Harvest archive path is invalid."
        case .unsafeStagingDirectory: "Harvest staging directory failed safety checks."
        case .scanLimitExceeded: "Harvest workspace scan limit exceeded."
        }
    }
}
