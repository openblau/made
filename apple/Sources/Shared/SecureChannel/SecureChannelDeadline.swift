import Foundation

enum SecureChannelAttemptError: Error, Equatable, LocalizedError {
    case socketReadinessTimedOut
    case handshakeTimedOut

    var errorDescription: String? {
        switch self {
        case .socketReadinessTimedOut:
            "UDP socket readiness timed out; retry the connection."
        case .handshakeTimedOut:
            "Secure handshake timed out; retry the connection."
        }
    }
}

/// Races an async operation against a monotonic deadline and cancels the loser.
/// The operation must honor task cancellation, as Network continuations do via
/// the cancellation handlers in the secure-channel transports.
enum SecureChannelDeadline {
    static func run<T: Sendable>(
        timeout: Duration,
        timeoutError: SecureChannelAttemptError,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw timeoutError
            }

            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }
}

/// Pure retry schedule shared by production and tests. Attempt zero is sent
/// immediately; subsequent attempts follow exponential backoff
/// (`50ms -> 100ms -> 250ms -> 500ms`) until `timeout`.
struct HandshakeRetrySchedule: Equatable, Sendable {
    static let defaultDelays: [Duration] = [
        .milliseconds(50),
        .milliseconds(100),
        .milliseconds(250),
        .milliseconds(500),
    ]

    let delays: [Duration]
    let timeout: Duration

    /// Steady-state retry interval (the final step of `delays`).
    var interval: Duration { delays.last ?? .milliseconds(500) }

    init(
        delays: [Duration] = HandshakeRetrySchedule.defaultDelays,
        timeout: Duration = .seconds(8)
    ) {
        precondition(!delays.isEmpty && delays.allSatisfy { $0 > .zero } && timeout > .zero)
        self.delays = delays
        self.timeout = timeout
    }

    init(interval: Duration, timeout: Duration = .seconds(8)) {
        precondition(interval > .zero && timeout > interval)
        self.delays = [interval]
        self.timeout = timeout
    }

    func delay(forRetry retryIndex: Int) -> Duration {
        guard !delays.isEmpty else { return .milliseconds(500) }
        return delays[min(max(retryIndex, 0), delays.count - 1)]
    }
}

/// Remembers the authenticated msg1/msg2 pair so a responder can recover from
/// a lost UDP reply without running the handshake twice or accepting a
/// different request after keys have been established. Cleared on the first
/// authenticated transport packet.
struct HandshakeResponseCache: Sendable {
    private var request: Data?
    private var response: Data?

    var isEmpty: Bool { request == nil && response == nil }

    mutating func record(request: Data, response: Data) {
        self.request = request
        self.response = response
    }

    func response(for request: Data) -> Data? {
        guard request == self.request else { return nil }
        return response
    }

    mutating func reset() {
        request = nil
        response = nil
    }
}
