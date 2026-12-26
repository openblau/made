import CryptoKit
import Foundation
import Security

// MARK: - Unified Monotonic Busy-Aware Keepalive & Echo RTT

/// Transport-layer keepalive ping/pong and graceful-close body carried inside
/// `DroneEnvelope(kind: .heartbeat)` while retaining full v1 `.heartbeat` wire
/// interoperability (legacy v1 decoders see no `status` key and treat it as `.empty`).
struct DroneKeepaliveBody: Codable, Equatable, Sendable {
    let pingID: UInt64?
    let echoID: UInt64?
    let sentAtMicros: UInt64?
    let echoSentAtMicros: UInt64?
    let closing: Bool?

    enum CodingKeys: String, CodingKey {
        case pingID = "ping_id"
        case echoID = "echo_id"
        case sentAtMicros = "sent_at_us"
        case echoSentAtMicros = "echo_sent_at_us"
        case closing
    }

    init(
        pingID: UInt64? = nil,
        echoID: UInt64? = nil,
        sentAtMicros: UInt64? = nil,
        echoSentAtMicros: UInt64? = nil,
        closing: Bool? = nil
    ) {
        self.pingID = pingID
        self.echoID = echoID
        self.sentAtMicros = sentAtMicros
        self.echoSentAtMicros = echoSentAtMicros
        self.closing = closing
    }

    static func ping(id: UInt64, sentAtMicros: UInt64) -> DroneKeepaliveBody {
        DroneKeepaliveBody(pingID: id, sentAtMicros: sentAtMicros)
    }

    static func pong(echoID: UInt64, echoSentAtMicros: UInt64?) -> DroneKeepaliveBody {
        DroneKeepaliveBody(echoID: echoID, echoSentAtMicros: echoSentAtMicros)
    }

    static let gracefulClose = DroneKeepaliveBody(closing: true)

    func validate() throws {
        guard pingID != nil || echoID != nil || closing == true else {
            throw DroneProtocolError.malformedMessage
        }
        if let pingID, pingID == 0 {
            throw DroneProtocolError.malformedMessage
        }
        if let echoID, echoID == 0 {
            throw DroneProtocolError.malformedMessage
        }
        if let closing, !closing {
            throw DroneProtocolError.malformedMessage
        }
    }
}

/// Measured passive/probe echo RTT sample derived strictly from local monotonic
/// `ContinuousClock.Instant` deltas (never trusting peer wall clocks).
struct DroneRTTSample: Equatable, Sendable {
    let lastRTTMs: Double
    let smoothedRTTMs: Double
    let minRTTMs: Double
    let sampleCount: UInt64
}

/// Bounded monotonic RTT tracker matching locally minted `ping_id`s to peer `echo_id`s.
struct DroneRTTTracker: Sendable {
    private static let maxOutstandingPings = 64
    private static let ewmaAlpha = 0.25

    private var sentPingInstants: [UInt64: ContinuousClock.Instant] = [:]
    private var pingOrder: [UInt64] = []
    private(set) var latestSample: DroneRTTSample?

    mutating func recordPingSent(id: UInt64, at instant: ContinuousClock.Instant) {
        if sentPingInstants[id] == nil {
            pingOrder.append(id)
            while pingOrder.count > Self.maxOutstandingPings {
                let evicted = pingOrder.removeFirst()
                sentPingInstants.removeValue(forKey: evicted)
            }
        }
        sentPingInstants[id] = instant
    }

    mutating func recordEchoReceived(
        echoID: UInt64,
        at instant: ContinuousClock.Instant
    ) -> DroneRTTSample? {
        guard let sentAt = sentPingInstants.removeValue(forKey: echoID) else { return nil }
        pingOrder.removeAll { $0 == echoID }
        let elapsed = instant - sentAt
        let rttMs = max(0, Self.durationMilliseconds(elapsed))
        guard rttMs.isFinite else { return nil }
        let sample: DroneRTTSample
        if let previous = latestSample {
            let smoothed = (1 - Self.ewmaAlpha) * previous.smoothedRTTMs + Self.ewmaAlpha * rttMs
            sample = DroneRTTSample(
                lastRTTMs: rttMs,
                smoothedRTTMs: smoothed,
                minRTTMs: min(previous.minRTTMs, rttMs),
                sampleCount: previous.sampleCount &+ 1
            )
        } else {
            sample = DroneRTTSample(
                lastRTTMs: rttMs,
                smoothedRTTMs: rttMs,
                minRTTMs: rttMs,
                sampleCount: 1
            )
        }
        latestSample = sample
        return sample
    }

    mutating func reset() {
        sentPingInstants.removeAll()
        pingOrder.removeAll()
        latestSample = nil
    }

    static func durationMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    static func monotonicMicros(since epoch: ContinuousClock.Instant, at now: ContinuousClock.Instant) -> UInt64 {
        let components = (now - epoch).components
        let secondsMicros = max(Int64(0), components.seconds).multipliedReportingOverflow(by: 1_000_000)
        guard !secondsMicros.overflow else { return UInt64.max }
        let subSecondMicros = max(Int64(0), components.attoseconds / 1_000_000_000_000)
        return UInt64(secondsMicros.partialValue) &+ UInt64(subSecondMicros)
    }
}

/// Unified monotonic busy-stream-aware keepalive state machine.
///
/// Uses `ContinuousClock.Instant` exclusively (immune to wall-clock NTP jumps),
/// suppresses redundant keepalive pings while authenticated inbound frames are
/// actively flowing, and treats outbound `.contentProcessed` wire drain progress
/// as liveness during slow-link bulk transfers.
struct DroneKeepaliveTracker: Sendable {
    enum TickAction: Equatable, Sendable {
        case none
        case sendPing(pingID: UInt64, sentAtMicros: UInt64)
        case sendMachineStatus
        case timedOut
    }

    let interval: Duration
    let timeout: Duration
    private let epoch: ContinuousClock.Instant

    private(set) var lastInboundActivity: ContinuousClock.Instant
    private(set) var lastOutboundPingOrStatus: ContinuousClock.Instant
    private(set) var lastOutboundDrainProgress: ContinuousClock.Instant
    private(set) var inFlightOutboundFrames: Int = 0
    private var nextPingID: UInt64 = 1
    var rttTracker = DroneRTTTracker()

    init(
        now: ContinuousClock.Instant = .now,
        interval: Duration = .seconds(DroneProtocol.heartbeatIntervalSeconds),
        timeout: Duration = .seconds(DroneProtocol.heartbeatTimeoutSeconds)
    ) {
        self.interval = max(interval, .milliseconds(10))
        self.timeout = max(timeout, self.interval)
        self.epoch = now
        self.lastInboundActivity = now
        self.lastOutboundPingOrStatus = now
        self.lastOutboundDrainProgress = now
    }

    mutating func markInboundFrame(at now: ContinuousClock.Instant) {
        lastInboundActivity = now
    }

    mutating func markOutboundEnqueued(at now: ContinuousClock.Instant) {
        if inFlightOutboundFrames == 0 {
            lastOutboundDrainProgress = now
        }
        inFlightOutboundFrames += 1
    }

    mutating func markOutboundProcessed(at now: ContinuousClock.Instant) {
        if inFlightOutboundFrames > 0 {
            inFlightOutboundFrames -= 1
        }
        lastOutboundDrainProgress = now
    }

    mutating func markMachineStatusSent(at now: ContinuousClock.Instant) {
        lastOutboundPingOrStatus = now
    }

    mutating func makeProbePing(at now: ContinuousClock.Instant) -> (pingID: UInt64, sentAtMicros: UInt64) {
        let pingID = allocatePingID()
        let sentAtMicros = DroneRTTTracker.monotonicMicros(since: epoch, at: now)
        rttTracker.recordPingSent(id: pingID, at: now)
        lastOutboundPingOrStatus = now
        return (pingID, sentAtMicros)
    }

    mutating func evaluateTick(
        now: ContinuousClock.Instant,
        hasMachineStatusProvider: Bool
    ) -> TickAction {
        let inboundElapsed = now - lastInboundActivity
        let outboundDrainActive = inFlightOutboundFrames > 0 && (now - lastOutboundDrainProgress) < timeout
        if inboundElapsed >= timeout && !outboundDrainActive {
            return .timedOut
        }
        if hasMachineStatusProvider {
            if now - lastOutboundPingOrStatus >= interval {
                lastOutboundPingOrStatus = now
                return .sendMachineStatus
            }
            return .none
        }
        // Busy-stream-aware suppression: verified inbound frames or active
        // outbound wire drain prove liveness without injecting redundant pings.
        if inboundElapsed < interval {
            return .none
        }
        if inFlightOutboundFrames > 0 && (now - lastOutboundDrainProgress) < interval {
            return .none
        }
        if now - lastOutboundPingOrStatus >= interval {
            let probe = makeProbePing(at: now)
            return .sendPing(pingID: probe.pingID, sentAtMicros: probe.sentAtMicros)
        }
        return .none
    }

    private mutating func allocatePingID() -> UInt64 {
        let id = nextPingID
        nextPingID = nextPingID == UInt64.max ? 1 : nextPingID + 1
        return id
    }
}

// MARK: - Capped Exponential Restart Backoff (NWListener & NWBrowser)

/// Shared deterministic capped exponential backoff for auto-restarting failed
/// `NWListener` (`DroneLANTransport`) and `NWBrowser` (`DroneDiscovery`) instances.
struct DroneRestartBackoffPolicy: Equatable, Sendable {
    let initialDelay: Duration
    let maxDelay: Duration
    let multiplier: Double

    static let `default` = DroneRestartBackoffPolicy()

    init(
        initialDelay: Duration = .seconds(1),
        maxDelay: Duration = .seconds(60),
        multiplier: Double = 2.0
    ) {
        self.initialDelay = max(initialDelay, .milliseconds(1))
        self.maxDelay = max(maxDelay, self.initialDelay)
        self.multiplier = max(multiplier, 1.0)
    }

    func delay(forAttempt attempt: Int, unitJitter: Double = 1.0) -> Duration {
        let clampedAttempt = min(max(attempt, 0), 20)
        let initialSeconds = Self.durationSeconds(initialDelay)
        let maxSeconds = Self.durationSeconds(maxDelay)
        let base = min(initialSeconds * pow(multiplier, Double(clampedAttempt)), maxSeconds)
        let jitter = min(max(unitJitter, 0), 1)
        return .seconds(base * (0.75 + 0.25 * jitter))
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}

// MARK: - 60-Second Post-Noise Stateful Transport Session Resumption (`sessionResume.v1`)

enum DroneSessionResumeConstants {
    static let capability = "sessionResume.v1"
    static let defaultGraceWindow: Duration = .seconds(60)
    static let tokenNonceBytes = 24
    static let tokenTagBytes = 32
    static let tokenRawBytes = tokenNonceBytes + tokenTagBytes
    static let minTokenLength = 32
    static let maxTokenLength = 128
    static let hmacDomain = Data("blau.drone.sessionResume.v1".utf8)
}

enum DroneSessionResumeAttachmentKind: String, Codable, Equatable, Hashable, Sendable {
    case terminal
    case pipe
    case agent
}

struct DroneSessionResumeAttachment: Equatable, Hashable, Sendable {
    let sessionID: DroneSessionID
    let kind: DroneSessionResumeAttachmentKind
    var sequence: UInt64
    var byteOffset: UInt64

    init(
        sessionID: DroneSessionID,
        kind: DroneSessionResumeAttachmentKind,
        sequence: UInt64 = 0,
        byteOffset: UInt64 = 0
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.sequence = sequence
        self.byteOffset = byteOffset
    }
}

enum DroneSessionResumeState: Equatable, Sendable {
    case active(connectionID: UUID, generation: UInt64)
    case lost(since: ContinuousClock.Instant, expiresAt: ContinuousClock.Instant, generation: UInt64)
    case disconnected
}

struct DroneSessionResumeHandshakeOutcome: Equatable, Sendable {
    let resumed: Bool
    let issuedToken: String?
    let generation: UInt64
    let supersededConnectionID: UUID?
    let rebindAttachments: [DroneSessionResumeAttachment]
}

/// Thread-safe worker-side authority issuing CSPRNG + HMAC-bound single-use
/// `sessionResume.v1` tokens strictly *after* pinned Noise IK mutual authentication.
///
/// Security invariants:
/// - Tokens are generated via `SecRandomCopyBytes` and authenticated with an
///   ephemeral per-process HMAC-SHA256 key over `(domain, droneID, controllerID, generation, nonce)`.
/// - Tokens are single-use and rotated atomically on every accepted resume.
/// - Ungracefully dropped sessions stay `.lost` for a hard monotonic `graceWindow` (60s);
///   graceful disconnects and revocations purge tokens & attachments synchronously.
final class DroneSessionResumeAuthority: @unchecked Sendable {
    private struct ControllerRecord {
        var generation: UInt64
        var currentToken: String
        var currentTokenBytes: Data
        var state: DroneSessionResumeState
        var attachments: [DroneSessionID: DroneSessionResumeAttachment]
    }

    private static let maxTrackedControllers = DroneLimits.maxPairedWorkers * 2

    let droneID: UUID
    let graceWindow: Duration

    private let hmacKey: SymmetricKey
    private let lock = NSLock()
    private var records: [UUID: ControllerRecord] = [:]
    private var revokedControllers: Set<UUID> = []
    private var pendingHandshakeOutcomes: [UUID: (controllerID: UUID, outcome: DroneSessionResumeHandshakeOutcome)] = [:]

    init(
        droneID: UUID,
        graceWindow: Duration = DroneSessionResumeConstants.defaultGraceWindow
    ) {
        self.droneID = droneID
        self.graceWindow = max(graceWindow, .milliseconds(10))
        let keyBytes = Self.randomCSPRNGBytes(32)
        self.hmacKey = SymmetricKey(data: keyBytes)
    }

    static func isValidTokenFormat(_ token: String) -> Bool {
        let count = token.utf8.count
        guard (DroneSessionResumeConstants.minTokenLength ... DroneSessionResumeConstants.maxTokenLength).contains(count) else {
            return false
        }
        return token.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte)
                || (65 ... 90).contains(byte)
                || (97 ... 122).contains(byte)
                || byte == 45
                || byte == 46
                || byte == 95
        }
    }

    /// Evaluates a post-Noise-IK authenticated controller handshake synchronously.
    /// Always called strictly AFTER pinned X25519 static-key verification succeeds.
    func evaluateHandshake(
        connectionID: UUID,
        controllerID: UUID,
        presentedToken: String?,
        now: ContinuousClock.Instant = .now
    ) -> DroneSessionResumeHandshakeOutcome {
        lock.withLock {
            pruneExpiredLocked(now: now)
            guard !revokedControllers.contains(controllerID) else {
                return DroneSessionResumeHandshakeOutcome(
                    resumed: false,
                    issuedToken: nil,
                    generation: 0,
                    supersededConnectionID: nil,
                    rebindAttachments: []
                )
            }

            if var existing = records[controllerID] {
                let eligibleState: (eligible: Bool, superseded: UUID?) = switch existing.state {
                case .lost(_, let expiresAt, _):
                    (now <= expiresAt, nil)
                case .active(let priorConnectionID, _):
                    (priorConnectionID != connectionID, priorConnectionID)
                case .disconnected:
                    (false, nil)
                }

                if eligibleState.eligible,
                   let presentedToken,
                   verifyTokenLocked(
                       presentedToken,
                       controllerID: controllerID,
                       expectedGeneration: existing.generation,
                       expectedTokenBytes: existing.currentTokenBytes
                   ) {
                    let nextGeneration = existing.generation &+ 1
                    let rotated = mintTokenLocked(controllerID: controllerID, generation: nextGeneration)
                    let rebind = orderedAttachments(existing.attachments)
                    existing.generation = nextGeneration
                    existing.currentToken = rotated.token
                    existing.currentTokenBytes = rotated.bytes
                    existing.state = .active(connectionID: connectionID, generation: nextGeneration)
                    records[controllerID] = existing
                    let outcome = DroneSessionResumeHandshakeOutcome(
                        resumed: true,
                        issuedToken: rotated.token,
                        generation: nextGeneration,
                        supersededConnectionID: eligibleState.superseded,
                        rebindAttachments: rebind
                    )
                    storePendingOutcomeLocked(outcome, connectionID: connectionID, controllerID: controllerID)
                    return outcome
                }

                // Fresh session: rotate generation & issue fresh token, dropping stale lost state.
                let nextGeneration = existing.generation &+ 1
                let fresh = mintTokenLocked(controllerID: controllerID, generation: nextGeneration)
                let superseded: UUID? = if case .active(let prior, _) = existing.state, prior != connectionID {
                    prior
                } else {
                    nil
                }
                existing.generation = nextGeneration
                existing.currentToken = fresh.token
                existing.currentTokenBytes = fresh.bytes
                existing.state = .active(connectionID: connectionID, generation: nextGeneration)
                existing.attachments.removeAll()
                records[controllerID] = existing
                let outcome = DroneSessionResumeHandshakeOutcome(
                    resumed: false,
                    issuedToken: fresh.token,
                    generation: nextGeneration,
                    supersededConnectionID: superseded,
                    rebindAttachments: []
                )
                storePendingOutcomeLocked(outcome, connectionID: connectionID, controllerID: controllerID)
                return outcome
            }

            evictIfAtCapacityLocked()
            let generation: UInt64 = 1
            let fresh = mintTokenLocked(controllerID: controllerID, generation: generation)
            records[controllerID] = ControllerRecord(
                generation: generation,
                currentToken: fresh.token,
                currentTokenBytes: fresh.bytes,
                state: .active(connectionID: connectionID, generation: generation),
                attachments: [:]
            )
            let outcome = DroneSessionResumeHandshakeOutcome(
                resumed: false,
                issuedToken: fresh.token,
                generation: generation,
                supersededConnectionID: nil,
                rebindAttachments: []
            )
            storePendingOutcomeLocked(outcome, connectionID: connectionID, controllerID: controllerID)
            return outcome
        }
    }

    func consumeHandshakeOutcome(for connectionID: UUID) -> DroneSessionResumeHandshakeOutcome? {
        lock.withLock {
            pendingHandshakeOutcomes.removeValue(forKey: connectionID)?.outcome
        }
    }

    func registerAttachment(
        _ attachment: DroneSessionResumeAttachment,
        controllerID: UUID,
        connectionID: UUID
    ) {
        lock.withLock {
            guard !revokedControllers.contains(controllerID),
                  var record = records[controllerID],
                  case .active(let activeConnectionID, _) = record.state,
                  activeConnectionID == connectionID
            else { return }
            guard record.attachments[attachment.sessionID] != nil
                || record.attachments.count < DroneLimits.maxLiveSessions
            else { return }
            record.attachments[attachment.sessionID] = attachment
            records[controllerID] = record
        }
    }

    func updateAttachmentCursor(
        sessionID: DroneSessionID,
        sequence: UInt64,
        byteOffset: UInt64,
        controllerID: UUID,
        connectionID: UUID
    ) {
        lock.withLock {
            guard var record = records[controllerID],
                  case .active(let activeConnectionID, _) = record.state,
                  activeConnectionID == connectionID,
                  var attachment = record.attachments[sessionID]
            else { return }
            attachment.sequence = sequence
            attachment.byteOffset = byteOffset
            record.attachments[sessionID] = attachment
            records[controllerID] = record
        }
    }

    func unregisterAttachment(sessionID: DroneSessionID, controllerID: UUID) {
        lock.withLock {
            guard var record = records[controllerID] else { return }
            record.attachments.removeValue(forKey: sessionID)
            records[controllerID] = record
        }
    }

    /// Transitions an ungracefully dropped active connection into `.lost` for `graceWindow` (60s).
    /// Returns `nil` if `connectionID` was already superseded by a newer generation.
    func markLost(
        connectionID: UUID,
        controllerID: UUID,
        now: ContinuousClock.Instant = .now
    ) -> (generation: UInt64, expiresAt: ContinuousClock.Instant, attachments: [DroneSessionResumeAttachment])? {
        lock.withLock {
            pendingHandshakeOutcomes.removeValue(forKey: connectionID)
            guard !revokedControllers.contains(controllerID),
                  var record = records[controllerID],
                  case .active(let activeConnectionID, let generation) = record.state,
                  activeConnectionID == connectionID
            else { return nil }
            let expiresAt = now + graceWindow
            record.state = .lost(since: now, expiresAt: expiresAt, generation: generation)
            records[controllerID] = record
            return (generation, expiresAt, orderedAttachments(record.attachments))
        }
    }

    /// Purges token and retained attachments immediately on graceful disconnect.
    @discardableResult
    func markGracefullyDisconnected(
        connectionID: UUID,
        controllerID: UUID
    ) -> [DroneSessionResumeAttachment] {
        lock.withLock {
            pendingHandshakeOutcomes.removeValue(forKey: connectionID)
            guard let record = records[controllerID],
                  case .active(let activeConnectionID, _) = record.state,
                  activeConnectionID == connectionID
            else { return [] }
            let attachments = orderedAttachments(record.attachments)
            records.removeValue(forKey: controllerID)
            return attachments
        }
    }

    /// Expires a `.lost` record only if it is still in the exact expected generation
    /// and past its hard monotonic `expiresAt` deadline.
    func expireIfStillLost(
        controllerID: UUID,
        expectedGeneration: UInt64,
        now: ContinuousClock.Instant = .now
    ) -> [DroneSessionResumeAttachment]? {
        lock.withLock {
            guard let record = records[controllerID],
                  case .lost(_, let expiresAt, let generation) = record.state,
                  generation == expectedGeneration,
                  now >= expiresAt
            else { return nil }
            let attachments = orderedAttachments(record.attachments)
            records.removeValue(forKey: controllerID)
            return attachments
        }
    }

    /// Synchronously revokes `controllerID`, wiping its token, pending outcomes, and attachments.
    @discardableResult
    func revoke(controllerID: UUID) -> [DroneSessionResumeAttachment] {
        lock.withLock {
            revokedControllers.insert(controllerID)
            pendingHandshakeOutcomes = pendingHandshakeOutcomes.filter { $0.value.controllerID != controllerID }
            guard let removed = records.removeValue(forKey: controllerID) else { return [] }
            return orderedAttachments(removed.attachments)
        }
    }

    func unrevoke(controllerID: UUID) {
        lock.withLock {
            _ = revokedControllers.remove(controllerID)
        }
    }

    func state(for controllerID: UUID, now: ContinuousClock.Instant = .now) -> DroneSessionResumeState {
        lock.withLock {
            pruneExpiredLocked(now: now)
            return records[controllerID]?.state ?? .disconnected
        }
    }

    func retainedAttachments(for controllerID: UUID, now: ContinuousClock.Instant = .now) -> [DroneSessionResumeAttachment] {
        lock.withLock {
            pruneExpiredLocked(now: now)
            guard let record = records[controllerID] else { return [] }
            return orderedAttachments(record.attachments)
        }
    }

    func resetAll() {
        lock.withLock {
            records.removeAll()
            pendingHandshakeOutcomes.removeAll()
            revokedControllers.removeAll()
        }
    }

    private func storePendingOutcomeLocked(
        _ outcome: DroneSessionResumeHandshakeOutcome,
        connectionID: UUID,
        controllerID: UUID
    ) {
        if pendingHandshakeOutcomes.count >= Self.maxTrackedControllers * 2 {
            pendingHandshakeOutcomes.removeAll()
        }
        pendingHandshakeOutcomes[connectionID] = (controllerID, outcome)
    }

    private func pruneExpiredLocked(now: ContinuousClock.Instant) {
        let expiredIDs = records.compactMap { controllerID, record -> UUID? in
            if case .lost(_, let expiresAt, _) = record.state, now > expiresAt {
                return controllerID
            }
            return nil
        }
        for id in expiredIDs {
            records.removeValue(forKey: id)
        }
    }

    private func evictIfAtCapacityLocked() {
        guard records.count >= Self.maxTrackedControllers else { return }
        if let oldestLost = records.compactMap({ id, record -> (UUID, ContinuousClock.Instant)? in
            if case .lost(let since, _, _) = record.state { return (id, since) }
            return nil
        }).min(by: { $0.1 < $1.1 })?.0 {
            records.removeValue(forKey: oldestLost)
        } else if let anyKey = records.keys.first {
            records.removeValue(forKey: anyKey)
        }
    }

    private func orderedAttachments(_ map: [DroneSessionID: DroneSessionResumeAttachment]) -> [DroneSessionResumeAttachment] {
        map.values.sorted { $0.sessionID.rawValue.uuidString < $1.sessionID.rawValue.uuidString }
    }

    private func mintTokenLocked(controllerID: UUID, generation: UInt64) -> (token: String, bytes: Data) {
        let nonce = Self.randomCSPRNGBytes(DroneSessionResumeConstants.tokenNonceBytes)
        let tag = computeTag(controllerID: controllerID, generation: generation, nonce: nonce)
        var raw = Data(capacity: DroneSessionResumeConstants.tokenRawBytes)
        raw.append(nonce)
        raw.append(tag)
        let token = Self.base64URLEncode(raw)
        return (token, Data(token.utf8))
    }

    private func verifyTokenLocked(
        _ token: String,
        controllerID: UUID,
        expectedGeneration: UInt64,
        expectedTokenBytes: Data
    ) -> Bool {
        guard Self.isValidTokenFormat(token),
              let raw = Self.base64URLDecode(token),
              raw.count == DroneSessionResumeConstants.tokenRawBytes
        else { return false }
        let nonce = raw.prefix(DroneSessionResumeConstants.tokenNonceBytes)
        let presentedTag = raw.suffix(DroneSessionResumeConstants.tokenTagBytes)
        let expectedTag = computeTag(controllerID: controllerID, generation: expectedGeneration, nonce: nonce)
        let tagMatches = Self.constantTimeEqual(Data(presentedTag), expectedTag)
        let tokenMatches = Self.constantTimeEqual(Data(token.utf8), expectedTokenBytes)
        return tagMatches && tokenMatches
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    private func computeTag(controllerID: UUID, generation: UInt64, nonce: Data) -> Data {
        var message = Data(capacity: DroneSessionResumeConstants.hmacDomain.count + 16 + 16 + 8 + nonce.count)
        message.append(DroneSessionResumeConstants.hmacDomain)
        withUnsafeBytes(of: droneID.uuid) { message.append(contentsOf: $0) }
        withUnsafeBytes(of: controllerID.uuid) { message.append(contentsOf: $0) }
        var genBE = generation.bigEndian
        withUnsafeBytes(of: &genBE) { message.append(contentsOf: $0) }
        message.append(nonce)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: hmacKey))
    }

    private static func randomCSPRNGBytes(_ count: Int) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            guard let baseAddress = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, baseAddress)
        }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return bytes
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var padded = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = padded.count % 4
        if remainder == 2 {
            padded.append("==")
        } else if remainder == 3 {
            padded.append("=")
        } else if remainder == 1 {
            return nil
        }
        return Data(base64Encoded: padded)
    }
}
