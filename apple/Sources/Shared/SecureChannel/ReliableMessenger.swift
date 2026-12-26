import Foundation

/// Reliability bookkeeping for the secure channel's control messages (issue #51).
///
/// Reliable messages (`PacketType.reliableControl`, 0x02) carry a `msgID`. The
/// receiver acknowledges each one with an ACK packet (`PacketType.ack`, 0x03)
/// echoing that `msgID`; the sender retransmits with exponential backoff until
/// the ACK arrives. Best-effort blobs (0x04) are fire-and-forget and never
/// tracked here.
///
/// This type is the pure, socket-free bookkeeping layer: it decides *when* a
/// message should be (re)sent, *which* messages exhausted their retry budget,
/// and *when* the next timer wakeup is due. The transport drives it via a
/// single `due(now:)` path for both initial send and retransmission so there
/// is never an immediate `<1ms` double-transmission or 100ms polling loop.
struct ReliableMessenger: Sendable {

    /// Caps retransmission so a dead peer doesn't keep a message queued forever.
    static let defaultMaxAttempts = 8
    /// First retransmit delay; doubles each attempt up to `maxBackoff`.
    static let defaultBaseBackoff: TimeInterval = 0.25
    static let defaultMaxBackoff: TimeInterval = 8.0
    /// Strictly `< AckTracker.defaultWindowSize / 2` (2,048) so unacked
    /// messages can never wrap past the receiver's deduplication window.
    static let defaultMaxInFlight = 1_024
    /// Keep only recent delivery failures for diagnostics.
    static let defaultAbandonedHistoryLimit = 256

    /// An on-wire reliable control message paired with its ACK token.
    struct Message: Equatable, Sendable {
        let id: UInt64
        let payload: Data
    }

    /// Result of asking the messenger for work at a given time.
    /// Carries both the messages to transmit right now, any messages that just
    /// exhausted `maxAttempts`, and the exact next wakeup deadline (or `nil`
    /// when idle), eliminating 100ms polling loops.
    struct DueResult: Equatable, Sendable {
        let toSend: [Message]
        let abandoned: [UInt64]
        let nextDeadline: TimeInterval?

        static let idle = DueResult(toSend: [], abandoned: [], nextDeadline: nil)

        var isIdle: Bool {
            toSend.isEmpty && abandoned.isEmpty && nextDeadline == nil
        }
    }

    private struct InFlight: Sendable {
        var message: Message
        var attempts: Int
        var nextFireAt: TimeInterval
    }

    private let maxAttempts: Int
    private let baseBackoff: TimeInterval
    private let maxBackoff: TimeInterval
    let maxInFlight: Int
    private let abandonedHistoryLimit: Int

    private var nextID: UInt64 = 1
    private var inFlight: [UInt64: InFlight] = [:]
    /// IDs whose retransmission budget was exhausted before an ACK arrived.
    private(set) var abandoned: [UInt64] = []

    init(
        maxAttempts: Int = ReliableMessenger.defaultMaxAttempts,
        baseBackoff: TimeInterval = ReliableMessenger.defaultBaseBackoff,
        maxBackoff: TimeInterval = ReliableMessenger.defaultMaxBackoff,
        maxInFlight: Int = ReliableMessenger.defaultMaxInFlight,
        abandonedHistoryLimit: Int = ReliableMessenger.defaultAbandonedHistoryLimit
    ) {
        precondition(maxInFlight > 0 && UInt64(maxInFlight) < AckTracker.defaultWindowSize / 2)
        precondition(abandonedHistoryLimit > 0)
        self.maxAttempts = maxAttempts
        self.baseBackoff = baseBackoff
        self.maxBackoff = maxBackoff
        self.maxInFlight = maxInFlight
        self.abandonedHistoryLimit = abandonedHistoryLimit
    }

    /// Number of messages still awaiting an ACK.
    var outstandingCount: Int { inFlight.count }

    /// Whether another message can be admitted within `maxInFlight`.
    var canEnqueue: Bool { inFlight.count < maxInFlight }

    /// Whether `id` is still awaiting an ACK.
    func isOutstanding(_ id: UInt64) -> Bool { inFlight[id] != nil }

    /// Earliest scheduled wakeup deadline across all outstanding messages, or
    /// `nil` when idle. Used to re-arm or cancel the timer after ACKs without
    /// advancing attempt counters.
    var nextDeadline: TimeInterval? {
        var soonest: TimeInterval?
        for entry in inFlight.values {
            soonest = min(soonest ?? entry.nextFireAt, entry.nextFireAt)
        }
        return soonest
    }

    /// Enqueue a new reliable message for delivery. Returns the assigned
    /// `Message` (or `nil` when `outstandingCount >= maxInFlight`). The first
    /// send is due immediately (`now`); the caller transmits exclusively via
    /// `due(now:)` so initial transmission and retransmission share one path.
    /// IDs use wrapping UInt64 serial arithmetic; the receiver's bounded
    /// `AckTracker` (`.wrappingSerial`) handles rollover.
    mutating func enqueue(_ payload: Data, now: TimeInterval) -> Message? {
        guard inFlight.count < maxInFlight else { return nil }
        let id = nextID
        nextID &+= 1
        let message = Message(id: id, payload: payload)
        inFlight[id] = InFlight(message: message, attempts: 0, nextFireAt: now)
        return message
    }

    /// Replace the payload of an already-enqueued in-flight message, keeping its
    /// `msgID` and retransmit schedule. Used when the caller must reserve a
    /// `msgID` (via `enqueue`) before it can build the final payload, because the
    /// `msgID` is embedded inside that payload (e.g. a JSON envelope). No-op if
    /// the message has already been acknowledged or abandoned.
    mutating func replacePayload(id: UInt64, payload: Data) {
        guard let index = inFlight.index(forKey: id) else { return }
        inFlight.values[index].message = Message(id: id, payload: payload)
    }

    /// Cancel an unsent reservation (e.g. if encoding failed before `due(now:)`).
    mutating func discard(_ id: UInt64) {
        inFlight.removeValue(forKey: id)
    }

    /// Record an incoming ACK for `id`. Returns `true` if it cleared an
    /// in-flight message, `false` if the ID was unknown (duplicate/late ACK).
    @discardableResult
    mutating func acknowledge(_ id: UInt64) -> Bool {
        inFlight.removeValue(forKey: id) != nil
    }

    /// Ask what should be transmitted at `now`. Messages whose timer has fired
    /// are returned in `toSend` and rescheduled with doubled backoff; ones that
    /// exhaust `maxAttempts` are removed and returned in `abandoned`.
    mutating func due(now: TimeInterval) -> DueResult {
        guard !inFlight.isEmpty else { return .idle }
        var toSend: [Message] = []
        var expired: [UInt64] = []
        var soonest: TimeInterval?

        // Walk indices directly without holding a copy of `inFlight`, so
        // mutating `inFlight.values[index]` happens in place without a CoW clone.
        var index = inFlight.startIndex
        while index != inFlight.endIndex {
            let nextFireAt = inFlight.values[index].nextFireAt
            if nextFireAt <= now {
                let currentAttempts = inFlight.values[index].attempts
                if currentAttempts >= maxAttempts {
                    expired.append(inFlight.keys[index])
                } else {
                    let attempts = currentAttempts + 1
                    let backoff = min(maxBackoff, scalbn(baseBackoff, attempts - 1))
                    let rescheduled = now + backoff
                    inFlight.values[index].attempts = attempts
                    inFlight.values[index].nextFireAt = rescheduled
                    toSend.append(inFlight.values[index].message)
                    soonest = min(soonest ?? rescheduled, rescheduled)
                }
            } else {
                soonest = min(soonest ?? nextFireAt, nextFireAt)
            }
            inFlight.formIndex(after: &index)
        }

        if !expired.isEmpty {
            if expired.count > 1 { expired.sort() }
            for id in expired {
                inFlight.removeValue(forKey: id)
                abandoned.append(id)
            }
            if abandoned.count > abandonedHistoryLimit {
                abandoned.removeFirst(abandoned.count - abandonedHistoryLimit)
            }
        }

        if toSend.count > 1 {
            // Deterministic ordering for tests / predictable wire traffic.
            toSend.sort { $0.id < $1.id }
        }
        return DueResult(toSend: toSend, abandoned: expired, nextDeadline: soonest)
    }
}

/// Receiver-side ACK bookkeeping: tracks which reliable `msgID`s have already
/// been delivered to the app, distinguishing first delivery (`.accepted`),
/// in-window retransmit (`.duplicate`, safe to re-ACK), and stale out-of-window
/// IDs (`.belowWindow`, never delivered and never ACK'd).
struct AckTracker: Sendable {
    static let defaultWindowSize: UInt64 = 4_096

    enum ReceiveResult: Equatable, Sendable {
        case accepted
        case duplicate
        case belowWindow
    }

    let windowSize: UInt64
    private var delivered: ReplayWindow

    init(windowSize: UInt64 = AckTracker.defaultWindowSize) {
        self.windowSize = windowSize
        delivered = ReplayWindow(size: windowSize, mode: .wrappingSerial)
    }

    var retainedCount: Int { delivered.retainedCount }

    /// Classify receipt of a reliable message:
    /// - `.accepted`: first delivery; deliver to app and ACK.
    /// - `.duplicate`: already delivered inside the window; re-ACK without re-delivering.
    /// - `.belowWindow`: older than the tracking window; neither deliver nor ACK.
    @discardableResult
    mutating func receive(_ id: UInt64) -> ReceiveResult {
        if delivered.contains(id) {
            return .duplicate
        }
        if delivered.accept(id) {
            return .accepted
        }
        return .belowWindow
    }

    func hasDelivered(_ id: UInt64) -> Bool { delivered.contains(id) }
}
