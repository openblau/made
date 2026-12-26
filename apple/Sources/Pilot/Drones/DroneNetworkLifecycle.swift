import Foundation

/// Cause of an immediate recovery nudge on `DroneWorkerSupervisor`.
enum DroneRecoveryTriggerReason: String, Equatable, Sendable {
    case systemWake = "system_wake"
    case networkPathChanged = "network_path_changed"
    case pathNonViable = "path_non_viable"
    case manualRetry = "manual_retry"
}

/// Stepped quiet-host reconnect backoff (`1s -> 2s -> 4s -> 8s -> 30s -> 120s` with jitter)
/// preventing repeatedly unreachable/asleep saved Drones from saturating Tailscale queues.
struct DroneReconnectBackoffPolicy: Equatable, Sendable {
    static let defaultStepsSeconds: [Double] = [1.0, 2.0, 4.0, 8.0, 30.0, 120.0]
    static let `default` = DroneReconnectBackoffPolicy()

    let stepsSeconds: [Double]

    init(stepsSeconds: [Double] = DroneReconnectBackoffPolicy.defaultStepsSeconds) {
        let valid = stepsSeconds.filter { $0.isFinite && $0 > 0 }
        self.stepsSeconds = valid.isEmpty ? Self.defaultStepsSeconds : valid
    }

    func delay(forAttempt attempt: Int, unitJitter: Double) -> Duration {
        let clampedIndex = min(max(attempt, 0), stepsSeconds.count - 1)
        let base = stepsSeconds[clampedIndex]
        let clampedJitter = min(max(unitJitter, 0), 1)
        return .seconds(base * (0.75 + 0.25 * clampedJitter))
    }
}

/// Fail-closed circuit breaker for non-retryable authentication, identity, revocation,
/// and protocol-incompatibility failures. Stops retry storms across LAN/Tailscale
/// without modifying saved pins or silently falling back to Local.
struct DroneAuthCircuitBreaker: Equatable, Sendable {
    private(set) var trippedIssue: DroneConnectionIssue?
    private(set) var trippedAt: ContinuousClock.Instant?
    private(set) var trippedFingerprint: String?
    private(set) var suppressedAttempts = 0

    var isOpen: Bool { trippedIssue != nil }

    static func isNonRetryable(_ issue: DroneConnectionIssue) -> Bool {
        switch issue {
        case .unauthorized, .revoked, .identityMismatch, .incompatible:
            true
        default:
            false
        }
    }

    static func isNonRetryable(_ error: DroneTransportError) -> Bool {
        switch error {
        case .unauthorized, .revoked, .identityMismatch, .incompatible:
            true
        default:
            false
        }
    }

    static func transportError(for issue: DroneConnectionIssue) -> DroneTransportError {
        switch issue {
        case .unauthorized: .unauthorized
        case .revoked: .revoked
        case .identityMismatch: .identityMismatch
        case .incompatible: .incompatible
        default: .unauthorized
        }
    }

    mutating func trip(
        issue: DroneConnectionIssue,
        fingerprint: String?,
        at instant: ContinuousClock.Instant
    ) {
        guard Self.isNonRetryable(issue) else { return }
        trippedIssue = issue
        trippedAt = instant
        trippedFingerprint = fingerprint
    }

    mutating func trip(
        error: DroneTransportError,
        fingerprint: String?,
        at instant: ContinuousClock.Instant
    ) {
        trip(issue: error.issue, fingerprint: fingerprint, at: instant)
    }

    mutating func recordSuppressedAttempt() {
        suppressedAttempts += 1
    }

    mutating func reset() {
        trippedIssue = nil
        trippedAt = nil
        trippedFingerprint = nil
        suppressedAttempts = 0
    }

    func blocksAutomaticRetry(forFingerprint fingerprint: String?) -> Bool {
        guard let trippedIssue else { return false }
        if trippedIssue == .identityMismatch {
            return trippedFingerprint == fingerprint
        }
        return true
    }
}

/// Cancellation-safe, interruptible backoff sleeper.
///
/// Allows sleep/wake and `NWPathMonitor` events to interrupt an in-flight backoff
/// timer immediately without leaking or double-resuming `CheckedContinuation`s and
/// without ever holding `NSLock` across an `await`.
final class InterruptibleBackoffSleeper: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case completed
        case interrupted
        case cancelled
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Outcome, Never>
        var sleepTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var currentWaiter: Waiter?

    var isSleeping: Bool {
        lock.withLock { currentWaiter != nil }
    }

    func sleep(
        _ duration: Duration,
        using sleepFn: @escaping @Sendable (Duration) async throws -> Void
    ) async -> Outcome {
        guard !Task.isCancelled else { return .cancelled }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let replaced: Waiter? = lock.withLock {
                    if Task.isCancelled {
                        return nil
                    }
                    let previous = currentWaiter
                    currentWaiter = Waiter(id: waiterID, continuation: continuation)
                    return previous
                }
                if Task.isCancelled {
                    // Only resume immediately if we didn't register a waiter.
                    let wasRegistered = lock.withLock { currentWaiter?.id == waiterID }
                    if !wasRegistered {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                }
                if let replaced {
                    replaced.sleepTask?.cancel()
                    replaced.continuation.resume(returning: .cancelled)
                }
                let task = Task { [weak self] in
                    do {
                        try await sleepFn(duration)
                        self?.finish(id: waiterID, outcome: .completed)
                    } catch {
                        self?.finish(id: waiterID, outcome: .cancelled)
                    }
                }
                let shouldCancelTask: Bool = lock.withLock {
                    guard currentWaiter?.id == waiterID else { return true }
                    currentWaiter?.sleepTask = task
                    return false
                }
                if shouldCancelTask {
                    task.cancel()
                }
            }
        } onCancel: { [weak self] in
            self?.finish(id: waiterID, outcome: .cancelled)
        }
    }

    /// Wakes an active backoff sleeper immediately so the supervisor retries with
    /// `reconnectAttempt = 0`. Returns `true` if a sleeping timer was interrupted.
    @discardableResult
    func interrupt() -> Bool {
        let waiter: Waiter? = lock.withLock {
            defer { currentWaiter = nil }
            return currentWaiter
        }
        guard let waiter else { return false }
        waiter.sleepTask?.cancel()
        waiter.continuation.resume(returning: .interrupted)
        return true
    }

    func cancelAll() {
        let waiter: Waiter? = lock.withLock {
            defer { currentWaiter = nil }
            return currentWaiter
        }
        waiter?.sleepTask?.cancel()
        waiter?.continuation.resume(returning: .cancelled)
    }

    private func finish(id: UUID, outcome: Outcome) {
        let waiter: Waiter? = lock.withLock {
            guard currentWaiter?.id == id else { return nil }
            defer { currentWaiter = nil }
            return currentWaiter
        }
        guard let waiter else { return }
        if outcome != .completed {
            waiter.sleepTask?.cancel()
        }
        waiter.continuation.resume(returning: outcome)
    }
}

final class SupervisorKeepaliveTrackerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tracker: DroneKeepaliveTracker

    init(now: ContinuousClock.Instant, interval: Duration, timeout: Duration) {
        tracker = DroneKeepaliveTracker(now: now, interval: interval, timeout: timeout)
    }

    func markInboundFrame(at now: ContinuousClock.Instant) {
        lock.withLock { tracker.markInboundFrame(at: now) }
    }

    func recordEchoReceived(echoID: UInt64, at now: ContinuousClock.Instant) -> DroneRTTSample? {
        lock.withLock { tracker.rttTracker.recordEchoReceived(echoID: echoID, at: now) }
    }

    func evaluateTick(now: ContinuousClock.Instant) -> DroneKeepaliveTracker.TickAction {
        lock.withLock { tracker.evaluateTick(now: now, hasMachineStatusProvider: false) }
    }
}

/// Lock-protected table correlating request-scoped fleet control envelopes
/// (such as `.benchmarkProbe` / `.benchmarkAck` and agent `.create` / `.created`)
/// off `@MainActor` with strict generation isolation and bounded concurrency.
final class PendingEnvelopeRequests: @unchecked Sendable {
    enum RegistrationResult {
        case registered
        case cancelled
        case disconnected
        case limitExceeded
    }

    private enum Waiter {
        case continuation(CheckedContinuation<DroneEnvelope, any Error>)
        case box(PendingEnvelopeReplyBox)

        func resume(returning envelope: DroneEnvelope) {
            switch self {
            case .continuation(let cont): cont.resume(returning: envelope)
            case .box(let box): box.resolve(returning: envelope)
            }
        }

        func resume(throwing error: any Error) {
            switch self {
            case .continuation(let cont): cont.resume(throwing: error)
            case .box(let box): box.resolve(throwing: error)
            }
        }
    }

    private struct Entry {
        let generation: UInt64
        let waiter: Waiter
        var timeoutTask: Task<Void, Never>?
    }

    private static let maxPendingRequests = 64
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var entries: [UUID: Entry] = [:]

    func activate(generation: UInt64) {
        let stale: [Entry] = lock.withLock {
            activeGeneration = generation
            let expired = entries.values.filter { $0.generation != generation }
            entries = entries.filter { $0.value.generation == generation }
            return expired
        }
        for entry in stale {
            entry.timeoutTask?.cancel()
            entry.waiter.resume(throwing: DroneTransportError.disconnected)
        }
    }

    func deactivate(generation: UInt64, error: any Error) {
        let dropped: [Entry] = lock.withLock {
            if activeGeneration == generation {
                activeGeneration = nil
            }
            let matching = entries.values.filter { $0.generation == generation }
            entries = entries.filter { $0.value.generation != generation }
            return matching
        }
        for entry in dropped {
            entry.timeoutTask?.cancel()
            entry.waiter.resume(throwing: error)
        }
    }

    func register(
        requestID: UUID,
        generation: UInt64,
        continuation: CheckedContinuation<DroneEnvelope, any Error>
    ) -> RegistrationResult {
        lock.withLock {
            if Task.isCancelled { return .cancelled }
            guard activeGeneration == generation else { return .disconnected }
            guard entries.count < Self.maxPendingRequests, entries[requestID] == nil else {
                return .limitExceeded
            }
            entries[requestID] = Entry(generation: generation, waiter: .continuation(continuation))
            return .registered
        }
    }

    func registerBox(
        requestID: UUID,
        generation: UInt64,
        box: PendingEnvelopeReplyBox
    ) -> RegistrationResult {
        lock.withLock {
            if Task.isCancelled { return .cancelled }
            guard activeGeneration == generation else { return .disconnected }
            guard entries.count < Self.maxPendingRequests, entries[requestID] == nil else {
                return .limitExceeded
            }
            entries[requestID] = Entry(generation: generation, waiter: .box(box))
            return .registered
        }
    }

    func attachTimeout(_ task: Task<Void, Never>, for requestID: UUID) {
        let shouldCancel: Bool = lock.withLock {
            guard var entry = entries[requestID] else { return true }
            entry.timeoutTask = task
            entries[requestID] = entry
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func resolve(requestID: UUID, generation: UInt64, envelope: DroneEnvelope) -> Bool {
        let matched: Entry? = lock.withLock {
            guard let entry = entries[requestID], entry.generation == generation else { return nil }
            entries.removeValue(forKey: requestID)
            return entry
        }
        guard let matched else { return false }
        matched.timeoutTask?.cancel()
        matched.waiter.resume(returning: envelope)
        return true
    }

    func fail(requestID: UUID, error: any Error) {
        let matched: Entry? = lock.withLock {
            entries.removeValue(forKey: requestID)
        }
        guard let matched else { return }
        matched.timeoutTask?.cancel()
        matched.waiter.resume(throwing: error)
    }
}

/// One-shot lock-protected reply cell allowing a pipelined request to resolve
/// before or after its caller suspends in `awaitResult()`, strictly releasing
/// the lock before resuming any `CheckedContinuation`.
final class PendingEnvelopeReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<DroneEnvelope, any Error>?
    private var continuation: CheckedContinuation<DroneEnvelope, any Error>?

    func resolve(returning envelope: DroneEnvelope) {
        resolve(.success(envelope))
    }

    func resolve(throwing error: any Error) {
        resolve(.failure(error))
    }

    private func resolve(_ value: Result<DroneEnvelope, any Error>) {
        let pending: CheckedContinuation<DroneEnvelope, any Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            let cont = continuation
            continuation = nil
            return cont
        }
        pending?.resume(with: value)
    }

    func awaitResult() async throws -> DroneEnvelope {
        let immediate: Result<DroneEnvelope, any Error>? = lock.withLock { result }
        if let immediate {
            return try immediate.get()
        }
        return try await withCheckedThrowingContinuation { cont in
            let ready: Result<DroneEnvelope, any Error>? = lock.withLock {
                if let result { return result }
                continuation = cont
                return nil
            }
            if let ready {
                cont.resume(with: ready)
            }
        }
    }
}

final class DirectEnvelopeSink: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var consumer: (@Sendable (DroneEnvelope) async -> Void)?

    func set(_ consumer: (@Sendable (DroneEnvelope) async -> Void)?, forGeneration generation: UInt64) {
        lock.withLock {
            if let consumer {
                activeGeneration = generation
                self.consumer = consumer
            } else if activeGeneration == generation {
                activeGeneration = nil
                self.consumer = nil
            }
        }
    }

    func clear(generation: UInt64) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeGeneration = nil
            consumer = nil
        }
    }

    func deliver(_ envelope: DroneEnvelope, generation: UInt64) async -> Bool {
        let handler: (@Sendable (DroneEnvelope) async -> Void)? = lock.withLock {
            guard activeGeneration == generation else { return nil }
            return consumer
        }
        guard let handler else { return false }
        await handler(envelope)
        return true
    }
}

final class SupervisorActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var lastActivity: ContinuousClock.Instant?
    private var lastDiagnosticPublish: ContinuousClock.Instant?

    func activate(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            activeGeneration = generation
            lastActivity = instant
            lastDiagnosticPublish = instant
        }
    }

    func touch(
        generation: UInt64,
        at instant: ContinuousClock.Instant,
        publishInterval: Duration
    ) -> Bool {
        lock.withLock {
            guard activeGeneration == generation else { return false }
            lastActivity = instant
            if let lastPublish = lastDiagnosticPublish, instant - lastPublish >= publishInterval {
                lastDiagnosticPublish = instant
                return true
            }
            return false
        }
    }

    func markPublished(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            lastDiagnosticPublish = instant
        }
    }

    func clear(generation: UInt64) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeGeneration = nil
            lastActivity = nil
            lastDiagnosticPublish = nil
        }
    }

    func elapsed(generation: UInt64, now: ContinuousClock.Instant) -> Duration? {
        lock.withLock {
            guard activeGeneration == generation, let lastActivity else { return nil }
            return now - lastActivity
        }
    }
}
