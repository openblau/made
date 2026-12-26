import Foundation

/// Decides how much pipe input one connection may have on its way at once.
///
/// Waiting for each piece to be answered leaves a fast network idle for a
/// whole round trip. Sending everything at once would fill every buffer in
/// between, and a terminal on the same connection would answer seconds late.
/// So this keeps just enough on its way to use all the measured speed, plus a
/// short queue, and grows again whenever the connection keeps up.
struct DronePipeFlow {
    static let smallest = 2 * 1_048_576
    static let largest = 32 * 1_048_576
    /// Keystrokes and requests never wait behind a large copy.
    static let alwaysAllowed = 16 * 1_024
    /// How long the queue in front of a terminal's traffic may get.
    private static let queueTime = 0.15
    private static let measureTime = 0.25
    private static let headroom = 1.25

    private(set) var limit = smallest * 2
    private(set) var inFlight = 0
    /// The quickest network delivery answer so far, in seconds.
    private var fastest = Double.infinity
    private(set) var lastRTTSeconds: Double?
    private(set) var ewmaRTTSeconds: Double?
    private(set) var lastMeasuredBytesPerSecond: Double?
    private var measured = (start: 0.0, bytes: 0)

    var fastestRTTSeconds: Double? {
        fastest.isFinite ? fastest : nil
    }

    func allows(_ count: Int) -> Bool {
        count <= Self.alwaysAllowed || inFlight == 0 || inFlight + count <= limit
    }

    /// `now` is any steadily increasing time in seconds.
    mutating func send(_ count: Int, now: Double) {
        if inFlight == 0 { measured = (now, 0) }
        inFlight += count
    }

    /// Records a transport delivery ACK (`now - sent` reflects pure network/AEAD
    /// delivery latency when decoupled from child stdin drain under `flow.v1`).
    /// Returns the measured throughput in bytes/sec whenever a measurement window closes.
    @discardableResult
    mutating func answered(_ count: Int, sent: Double, now: Double) -> Double? {
        inFlight = max(0, inFlight - count)
        guard count > Self.alwaysAllowed else { return nil }
        let rtt = max(now - sent, 0.000_1)
        lastRTTSeconds = rtt
        if let existing = ewmaRTTSeconds {
            ewmaRTTSeconds = 0.25 * rtt + 0.75 * existing
        } else {
            ewmaRTTSeconds = rtt
        }
        fastest = min(fastest, rtt)
        measured.bytes += count
        let elapsed = now - measured.start
        guard elapsed >= Self.measureTime else { return nil }
        let speed = Double(measured.bytes) / elapsed
        lastMeasuredBytesPerSecond = speed
        measured = (now, 0)
        let wanted = speed * (fastest + Self.queueTime) * Self.headroom
        // One slow moment should not throw away what was learned.
        let next = max(wanted, Double(limit) * 0.7)
        limit = min(Self.largest, max(Self.smallest, Int(next)))
        return speed
    }

    /// The piece was never answered, because its connection ended.
    mutating func lost(_ count: Int) { inFlight = max(0, inFlight - count) }
}
