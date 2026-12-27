import CryptoKit
import Foundation

/// Directional domain separation tag for HKDF transport rekeying.
enum TransportDirection: UInt8, Equatable, Hashable, Sendable {
    case initiatorToResponder = 0x01
    case responderToInitiator = 0x02
}

/// Configurable soft-rekey and hard fail-closed limits for symmetric transport
/// ratcheting (`PacketCodec` v2).
struct TransportRekeyPolicy: Equatable, Sendable {
    /// Hard fail-closed ceiling well below 2^60 so AEAD nonces can never approach
    /// wraparound even if rekeying is disabled or a v1 peer cannot rotate.
    static let maximumAllowedHardPacketLimit: UInt64 = 1 << 58

    /// Soft age threshold (seconds) to trigger an in-band key update.
    let softMaxAgeSeconds: TimeInterval
    /// Soft outbound packet count per epoch to trigger an in-band key update.
    let softMaxPackets: UInt64
    /// Soft outbound plaintext byte count per epoch to trigger an in-band key update.
    let softMaxBytes: UInt64
    /// Hard fail-closed per-epoch packet limit (strictly below 2^60).
    let hardMaxPacketsPerEpoch: UInt64
    /// Hard fail-closed total session packet ceiling (strictly below 2^60).
    let hardMaxSessionPackets: UInt64
    /// Optional hard fail-closed age ceiling if an epoch cannot rotate.
    let hardMaxEpochAgeSeconds: TimeInterval?

    static let `default` = TransportRekeyPolicy(
        softMaxAgeSeconds: 120,
        softMaxPackets: 1 << 30,
        softMaxBytes: 1 << 30, // 1 GiB
        hardMaxPacketsPerEpoch: 1 << 50,
        hardMaxSessionPackets: 1 << 56,
        hardMaxEpochAgeSeconds: nil
    )

    init(
        softMaxAgeSeconds: TimeInterval = 120,
        softMaxPackets: UInt64 = 1 << 30,
        softMaxBytes: UInt64 = 1 << 30,
        hardMaxPacketsPerEpoch: UInt64 = 1 << 50,
        hardMaxSessionPackets: UInt64 = 1 << 56,
        hardMaxEpochAgeSeconds: TimeInterval? = nil
    ) {
        self.softMaxAgeSeconds = max(0.001, softMaxAgeSeconds)
        self.softMaxPackets = max(1, softMaxPackets)
        self.softMaxBytes = max(1, softMaxBytes)
        self.hardMaxPacketsPerEpoch = min(
            max(1, hardMaxPacketsPerEpoch),
            Self.maximumAllowedHardPacketLimit
        )
        self.hardMaxSessionPackets = min(
            max(self.hardMaxPacketsPerEpoch, hardMaxSessionPackets),
            Self.maximumAllowedHardPacketLimit
        )
        self.hardMaxEpochAgeSeconds = hardMaxEpochAgeSeconds.map { max(0.001, $0) }
    }
}

enum TransportRekeyError: Error, Equatable, Sendable {
    case hardLimitExhausted
    case rekeyNotSupported
    case replayedPacket
    case malformedKeyUpdate
    case unexpectedVersion(UInt8)
    case suiteMismatch
    case openFailed
}

/// Receive-side state for one active symmetric epoch (current or previous grace epoch).
struct TransportReceiveEpoch: Sendable {
    let epoch: UInt64
    let key: SymmetricKey
    let baseNonce: PacketCodec.BaseNonce
    var replay: ReplayWindow
    let startedAt: TimeInterval

    var keyPhase: Bool { (epoch & 1) != 0 }

    init(
        epoch: UInt64,
        key: SymmetricKey,
        baseNonce: PacketCodec.BaseNonce,
        replayWindowSize: UInt64,
        startedAt: TimeInterval
    ) {
        self.epoch = epoch
        self.key = key
        self.baseNonce = baseNonce
        self.replay = ReplayWindow(size: replayWindowSize, mode: .monotonicAEAD)
        self.startedAt = startedAt
    }
}

/// Zero-stall in-band symmetric rekey state shared by `DroneSecureChannel` and
/// `SecureChannelEngine`.
///
/// Maintains strictly at most two receive epochs (`currentReceive` and
/// `previousReceive`) for a 2-epoch grace window during in-flight key rotation,
/// enforces pre-AEAD `canAccept` and post-AEAD `accept` with monotonic
/// `(epoch, counter)` nonces, and only commits a peer epoch advance *after*
/// AEAD authentication succeeds.
struct TransportRekeyState: Sendable {
    struct OpenedPacket: Equatable, Sendable {
        let type: PacketCodec.PacketType
        let counter: UInt64
        let epoch: UInt64
        let plaintext: Data
        let didRotateReceiveEpoch: Bool
        let reciprocalRekeyNeeded: Bool
    }

    static let keyUpdatePayloadLength = 8

    let sendDirection: TransportDirection
    let receiveDirection: TransportDirection
    let usesPacketV2: Bool
    let suiteBits: UInt8
    let policy: TransportRekeyPolicy
    private let replayWindowSize: UInt64

    private(set) var sendEpoch: UInt64 = 0
    private var sendKey: SymmetricKey
    private var sendBaseNonce: PacketCodec.BaseNonce
    private(set) var outboundCounter: UInt64 = 0
    private(set) var sendEpochStartedAt: TimeInterval
    private(set) var sendEpochPackets: UInt64 = 0
    private(set) var sendEpochBytes: UInt64 = 0
    private(set) var totalPacketsSent: UInt64 = 0
    private(set) var rekeyCount: UInt64 = 0
    private(set) var pendingReciprocalRekey = false

    private var currentReceive: TransportReceiveEpoch
    private var previousReceive: TransportReceiveEpoch?

    var sendKeyPhase: Bool { (sendEpoch & 1) != 0 }
    var receiveEpoch: UInt64 { currentReceive.epoch }
    var previousReceiveEpoch: UInt64? { previousReceive?.epoch }

    init(
        sendKey: SymmetricKey,
        sendBaseNonce: PacketCodec.BaseNonce,
        receiveKey: SymmetricKey,
        receiveBaseNonce: PacketCodec.BaseNonce,
        sendDirection: TransportDirection,
        receiveDirection: TransportDirection,
        usesPacketV2: Bool,
        suiteBits: UInt8 = 0,
        replayWindowSize: UInt64 = 4_096,
        policy: TransportRekeyPolicy = .default,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.sendKey = sendKey
        self.sendBaseNonce = sendBaseNonce
        self.sendDirection = sendDirection
        self.receiveDirection = receiveDirection
        self.usesPacketV2 = usesPacketV2
        self.suiteBits = suiteBits & 0x07
        self.replayWindowSize = replayWindowSize
        self.policy = policy
        self.sendEpochStartedAt = now
        self.currentReceive = TransportReceiveEpoch(
            epoch: 0,
            key: receiveKey,
            baseNonce: receiveBaseNonce,
            replayWindowSize: replayWindowSize,
            startedAt: now
        )
    }

    /// True when the outbound direction should perform an in-band key rotation.
    func shouldSoftRekey(now: TimeInterval) -> Bool {
        guard usesPacketV2 else { return false }
        if pendingReciprocalRekey { return true }
        if sendEpochPackets >= policy.softMaxPackets { return true }
        if sendEpochBytes >= policy.softMaxBytes { return true }
        if now - sendEpochStartedAt >= policy.softMaxAgeSeconds { return true }
        return false
    }

    /// Encodes the 8-byte big-endian epoch payload carried inside a `.keyUpdate` packet.
    static func encodeKeyUpdatePayload(epoch: UInt64) -> Data {
        var bigEndian = epoch.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    /// Decodes the 8-byte big-endian epoch payload carried inside a `.keyUpdate` packet.
    static func decodeKeyUpdatePayload(_ data: Data) -> UInt64? {
        guard data.count == keyUpdatePayloadLength else { return nil }
        var raw: UInt64 = 0
        data.withUnsafeBytes { src in
            withUnsafeMutableBytes(of: &raw) { dst in
                dst.copyMemory(from: src)
            }
        }
        return UInt64(bigEndian: raw)
    }

    /// Advances the outbound symmetric epoch by one step via `CryptoCore.rekey`,
    /// resetting the per-epoch monotonic counter to `0` under a fresh key+baseNonce.
    @discardableResult
    mutating func rotateSendEpoch(now: TimeInterval) throws -> UInt64 {
        guard usesPacketV2 else { throw TransportRekeyError.rekeyNotSupported }
        guard sendEpoch < UInt64.max,
              totalPacketsSent < policy.hardMaxSessionPackets
        else { throw TransportRekeyError.hardLimitExhausted }
        let nextEpoch = sendEpoch + 1
        let rotated = CryptoCore.rekey(
            key: sendKey,
            baseNonce: sendBaseNonce,
            epoch: nextEpoch,
            direction: sendDirection
        )
        sendEpoch = nextEpoch
        sendKey = rotated.key
        sendBaseNonce = rotated.baseNonce
        outboundCounter = 0
        sendEpochStartedAt = now
        sendEpochPackets = 0
        sendEpochBytes = 0
        rekeyCount += 1
        pendingReciprocalRekey = false
        return nextEpoch
    }

    /// Rotates the outbound key and seals an authenticated v2 `.keyUpdate` packet.
    mutating func sealKeyUpdatePacket(now: TimeInterval) throws -> Data {
        let nextEpoch = try rotateSendEpoch(now: now)
        try enforceHardSendLimits(now: now)
        let payload = Self.encodeKeyUpdatePayload(epoch: nextEpoch)
        let counter = outboundCounter
        let packet = try PacketCodec.sealV2(
            type: .keyUpdate,
            keyPhase: sendKeyPhase,
            suiteBits: suiteBits,
            counter: counter,
            plaintext: payload,
            key: sendKey,
            baseNonce: sendBaseNonce
        )
        recordOutboundPacket(plaintextBytes: payload.count)
        return packet
    }

    /// Rotates the outbound key and seals a 4-byte length-prefixed v2 `.keyUpdate` frame.
    mutating func sealKeyUpdateLengthPrefixed(
        maxFrameBytes: Int,
        now: TimeInterval
    ) throws -> Data? {
        let nextEpoch = try rotateSendEpoch(now: now)
        try enforceHardSendLimits(now: now)
        let payload = Self.encodeKeyUpdatePayload(epoch: nextEpoch)
        let counter = outboundCounter
        guard let framed = try PacketCodec.sealV2LengthPrefixed(
            type: .keyUpdate,
            keyPhase: sendKeyPhase,
            suiteBits: suiteBits,
            counter: counter,
            plaintext: payload,
            key: sendKey,
            baseNonce: sendBaseNonce,
            maxFrameBytes: maxFrameBytes
        ) else { return nil }
        recordOutboundPacket(plaintextBytes: payload.count)
        return framed
    }

    /// Seals an outbound application packet, transparently rotating keys if a
    /// soft rekey threshold has been reached (when v2 is active) and failing
    /// closed before any hard limit is breached.
    mutating func sealPacket(
        type: PacketCodec.PacketType,
        plaintext: Data,
        now: TimeInterval
    ) throws -> Data {
        if usesPacketV2 && shouldSoftRekey(now: now) {
            _ = try rotateSendEpoch(now: now)
        }
        try enforceHardSendLimits(now: now)
        let counter = outboundCounter
        let packet: Data
        if usesPacketV2 {
            packet = try PacketCodec.sealV2(
                type: type,
                keyPhase: sendKeyPhase,
                suiteBits: suiteBits,
                counter: counter,
                plaintext: plaintext,
                key: sendKey,
                baseNonce: sendBaseNonce
            )
        } else {
            packet = try PacketCodec.seal(
                type: type,
                counter: counter,
                plaintext: plaintext,
                key: sendKey,
                baseNonce: sendBaseNonce
            )
        }
        recordOutboundPacket(plaintextBytes: plaintext.count)
        return packet
    }

    /// Seals an outbound application packet directly into a 4-byte length-prefixed
    /// wire frame, rotating keys in-band when soft thresholds are reached.
    mutating func sealLengthPrefixed(
        type: PacketCodec.PacketType,
        plaintext: Data,
        maxFrameBytes: Int,
        now: TimeInterval
    ) throws -> Data? {
        if usesPacketV2 && shouldSoftRekey(now: now) {
            _ = try rotateSendEpoch(now: now)
        }
        try enforceHardSendLimits(now: now)
        let counter = outboundCounter
        let framed: Data?
        if usesPacketV2 {
            framed = try PacketCodec.sealV2LengthPrefixed(
                type: type,
                keyPhase: sendKeyPhase,
                suiteBits: suiteBits,
                counter: counter,
                plaintext: plaintext,
                key: sendKey,
                baseNonce: sendBaseNonce,
                maxFrameBytes: maxFrameBytes
            )
        } else {
            framed = try PacketCodec.sealLengthPrefixed(
                type: type,
                counter: counter,
                plaintext: plaintext,
                key: sendKey,
                baseNonce: sendBaseNonce,
                maxFrameBytes: maxFrameBytes
            )
        }
        guard let framed else { return nil }
        recordOutboundPacket(plaintextBytes: plaintext.count)
        return framed
    }

    /// Opens an inbound packet with pre-AEAD `canAccept`, post-AEAD `accept`,
    /// 2-epoch `(currentReceive, previousReceive)` receive grace window, and
    /// post-authentication peer epoch transition.
    mutating func openPacket(
        _ packet: Data,
        now: TimeInterval,
        allowCrossVersionV1: Bool = false
    ) throws -> OpenedPacket {
        let header = try PacketCodec.parseHeader(packet)
        if usesPacketV2 {
            if header.version != PacketCodec.v2Version {
                guard allowCrossVersionV1 && header.version == PacketCodec.version else {
                    throw TransportRekeyError.unexpectedVersion(header.version)
                }
            }
        } else if header.version != PacketCodec.version {
            guard allowCrossVersionV1 && header.version == PacketCodec.v2Version else {
                throw TransportRekeyError.unexpectedVersion(header.version)
            }
        }
        guard header.counter < policy.hardMaxPacketsPerEpoch else {
            throw TransportRekeyError.hardLimitExhausted
        }
        if header.version == PacketCodec.v2Version && suiteBits != 0 && header.suiteBits != suiteBits {
            throw TransportRekeyError.suiteMismatch
        }

        // Fast path: packet matches current receive epoch's key phase (or v1).
        if header.version == PacketCodec.version || header.keyPhase == currentReceive.keyPhase {
            guard currentReceive.replay.canAccept(header.counter) else {
                throw TransportRekeyError.replayedPacket
            }
            let plaintext: Data
            do {
                plaintext = try PacketCodec.openParsed(
                    packet,
                    header: header,
                    key: currentReceive.key,
                    baseNonce: currentReceive.baseNonce
                )
            } catch {
                throw TransportRekeyError.openFailed
            }
            if header.type == .keyUpdate {
                guard Self.decodeKeyUpdatePayload(plaintext) == currentReceive.epoch else {
                    throw TransportRekeyError.malformedKeyUpdate
                }
            }
            guard currentReceive.replay.accept(header.counter) else {
                throw TransportRekeyError.replayedPacket
            }
            return OpenedPacket(
                type: header.type,
                counter: header.counter,
                epoch: currentReceive.epoch,
                plaintext: plaintext,
                didRotateReceiveEpoch: false,
                reciprocalRekeyNeeded: false
            )
        }

        // Flipped keyPhase on a v2 packet:
        // 1. Check 2-epoch grace window (`previousReceive`) for late in-flight packets.
        if let prevPhase = previousReceive?.keyPhase,
           prevPhase == header.keyPhase,
           previousReceive?.replay.canAccept(header.counter) == true,
           let prevKey = previousReceive?.key,
           let prevNonce = previousReceive?.baseNonce,
           let prevEpoch = previousReceive?.epoch {
            if let plaintext = try? PacketCodec.openParsed(
                packet,
                header: header,
                key: prevKey,
                baseNonce: prevNonce
            ) {
                if header.type == .keyUpdate {
                    guard Self.decodeKeyUpdatePayload(plaintext) == prevEpoch else {
                        throw TransportRekeyError.malformedKeyUpdate
                    }
                }
                guard previousReceive?.replay.accept(header.counter) == true else {
                    throw TransportRekeyError.replayedPacket
                }
                return OpenedPacket(
                    type: header.type,
                    counter: header.counter,
                    epoch: prevEpoch,
                    plaintext: plaintext,
                    didRotateReceiveEpoch: false,
                    reciprocalRekeyNeeded: false
                )
            }
        }

        // 2. Speculatively derive `currentReceive.epoch + 1` and commit ONLY
        //    after AEAD authentication succeeds.
        guard currentReceive.epoch < UInt64.max else {
            throw TransportRekeyError.hardLimitExhausted
        }
        let nextEpoch = currentReceive.epoch + 1
        let rotated = CryptoCore.rekey(
            key: currentReceive.key,
            baseNonce: currentReceive.baseNonce,
            epoch: nextEpoch,
            direction: receiveDirection
        )
        let plaintext: Data
        do {
            plaintext = try PacketCodec.openParsed(
                packet,
                header: header,
                key: rotated.key,
                baseNonce: rotated.baseNonce
            )
        } catch {
            // If `previousReceive` had the same keyPhase and rejected replay,
            // distinguish replay from forged traffic.
            if let prev = previousReceive, prev.keyPhase == header.keyPhase,
               !prev.replay.canAccept(header.counter) {
                throw TransportRekeyError.replayedPacket
            }
            throw TransportRekeyError.openFailed
        }
        if header.type == .keyUpdate {
            guard Self.decodeKeyUpdatePayload(plaintext) == nextEpoch else {
                throw TransportRekeyError.malformedKeyUpdate
            }
        }

        var nextReceive = TransportReceiveEpoch(
            epoch: nextEpoch,
            key: rotated.key,
            baseNonce: rotated.baseNonce,
            replayWindowSize: replayWindowSize,
            startedAt: now
        )
        guard nextReceive.replay.accept(header.counter) else {
            throw TransportRekeyError.replayedPacket
        }
        previousReceive = currentReceive
        currentReceive = nextReceive
        let reciprocalNeeded = usesPacketV2 && sendEpoch < currentReceive.epoch
        if reciprocalNeeded {
            pendingReciprocalRekey = true
        }
        return OpenedPacket(
            type: header.type,
            counter: header.counter,
            epoch: nextEpoch,
            plaintext: plaintext,
            didRotateReceiveEpoch: true,
            reciprocalRekeyNeeded: reciprocalNeeded
        )
    }

    /// Test helper for verifying hard-cap enforcement without sending 2^50 frames.
    mutating func advanceCountersForTesting(
        outboundCounter: UInt64,
        totalPacketsSent: UInt64
    ) {
        self.outboundCounter = outboundCounter
        self.totalPacketsSent = totalPacketsSent
    }

    private func enforceHardSendLimits(now: TimeInterval) throws {
        guard outboundCounter < policy.hardMaxPacketsPerEpoch,
              outboundCounter != UInt64.max,
              totalPacketsSent < policy.hardMaxSessionPackets,
              sendEpoch < UInt64.max
        else {
            throw TransportRekeyError.hardLimitExhausted
        }
        if let hardAge = policy.hardMaxEpochAgeSeconds,
           now - sendEpochStartedAt >= hardAge {
            throw TransportRekeyError.hardLimitExhausted
        }
    }

    private mutating func recordOutboundPacket(plaintextBytes: Int) {
        outboundCounter += 1
        sendEpochPackets += 1
        sendEpochBytes &+= UInt64(max(0, plaintextBytes))
        totalPacketsSent += 1
    }
}
