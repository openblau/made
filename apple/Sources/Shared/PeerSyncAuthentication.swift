import Compression
import CryptoKit
import Foundation
import Security

struct PeerSyncPairingRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let fingerprint: String
    let isKeyChange: Bool
}

/// Holds sync frames that MultipeerConnectivity delivered before the sender's
/// `.connected` state callback was handled. Data and state callbacks arrive
/// independently, and each side sends its hello exactly once, so dropping an
/// early hello stalls the handshake on both devices (#430). Frames are bounded
/// before they are retained, one per peer for a few peers, and are replayed
/// only through `PeerSyncAuthenticator.open`, which still verifies each one.
struct PeerSyncEarlyFrameBuffer<Peer: Hashable> {
    /// A sealed hello is at most a few hundred bytes; nothing larger is a hello.
    static var maxFrameBytes: Int { 4_096 }
    static var maxPeers: Int { 4 }

    private var frames: [Peer: Data] = [:]

    var count: Int { frames.count }

    /// Retains `data` as the newest pre-connection frame from `peer`. Returns
    /// false, retaining nothing, when the frame or the peer count is out of bounds.
    @discardableResult
    mutating func hold(_ data: Data, from peer: Peer) -> Bool {
        guard !data.isEmpty,
              data.count <= Self.maxFrameBytes,
              frames[peer] != nil || frames.count < Self.maxPeers else { return false }
        frames[peer] = data
        return true
    }

    /// Hands back the held frame for `peer` at most once.
    mutating func take(for peer: Peer) -> Data? {
        frames.removeValue(forKey: peer)
    }

    mutating func discard(_ peer: Peer) {
        frames.removeValue(forKey: peer)
    }

    mutating func removeAll() {
        frames.removeAll()
    }
}

/// Pure authentication state machine for the Multipeer control channel.
/// Multipeer still provides transport encryption; this layer binds every
/// command to the explicitly pinned X25519 device identity and a fresh,
/// mutually-authenticated session nonce.
struct PeerSyncAuthenticator {
    enum WireKind: UInt8, Codable {
        case hello = 1
        case ready = 2
        case message = 3
        case ping = 4
        case pong = 5
    }

    enum Opened: Equatable {
        case helloResponse(Data)
        case authenticated
        case message(Data)
        case pingResponse(Data)
        case pong(UInt64)
    }

    private struct Envelope: Codable {
        let version: UInt8
        let senderPublicKey: Data
        let sequence: UInt64
        let kind: WireKind
        let sessionID: Data
        let payload: Data
        let tag: Data
    }

    private final class ScratchBuffer {
        let pointer: UnsafeMutableRawPointer

        init(byteCount: Int) {
            pointer = UnsafeMutableRawPointer.allocate(byteCount: max(1, byteCount), alignment: 16)
        }

        deinit {
            pointer.deallocate()
        }
    }

    private final class CompressionPool: @unchecked Sendable {
        static let shared = CompressionPool()
        private static let maxPooled = 4

        private let lock = NSLock()
        private var encodeScratch: [ScratchBuffer] = []
        private var decodeScratch: [ScratchBuffer] = []

        func withEncodeScratch<Result>(_ body: (UnsafeMutableRawPointer) -> Result) -> Result {
            let buffer = lock.withLock {
                encodeScratch.popLast()
                    ?? ScratchBuffer(byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
            }
            defer {
                lock.withLock {
                    if encodeScratch.count < Self.maxPooled {
                        encodeScratch.append(buffer)
                    }
                }
            }
            return body(buffer.pointer)
        }

        func withDecodeScratch<Result>(_ body: (UnsafeMutableRawPointer) -> Result) -> Result {
            let buffer = lock.withLock {
                decodeScratch.popLast()
                    ?? ScratchBuffer(byteCount: compression_decode_scratch_buffer_size(COMPRESSION_LZFSE))
            }
            defer {
                lock.withLock {
                    if decodeScratch.count < Self.maxPooled {
                        decodeScratch.append(buffer)
                    }
                }
            }
            return body(buffer.pointer)
        }
    }

    private final class CoderPool: @unchecked Sendable {
        static let shared = CoderPool()
        private let lock = NSLock()
        private let encoder = JSONEncoder()
        private let decoder = JSONDecoder()

        func encode<T: Encodable>(_ value: T) throws -> Data {
            try lock.withLock { try encoder.encode(value) }
        }

        func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
            try lock.withLock { try decoder.decode(type, from: data) }
        }
    }

    static let maxMessageBytes = 2 * 1_024 * 1_024
    private static let v1Version: UInt8 = 1
    private static let v2Version: UInt8 = 2
    private static let v2HeaderBytes = 1 + 1 + 8
    private static let v2CompressedFlag: UInt8 = 0x80
    private static let v2KindMask: UInt8 = 0x0F
    private static let v2ReservedMask: UInt8 = 0x70
    private static let compressionThresholdBytes = 512
    private static let nonceBytes = 32
    private static let tagBytes = 32
    private static let v2FixedOverhead = v2HeaderBytes + tagBytes

    private static let v1EnvelopeDomain = Data("blau-peer-sync-envelope-v1".utf8)
    private static let v2EnvelopeDomain = Data("blau-peer-sync-envelope-v2".utf8)
    private static let readyPayload = Data("blau-sync-ready-v1".utf8)
    private static let authInfoPrefix = Data("blau-peer-sync-auth-v1".utf8)
    private static let authSalt = Data("blau-peer-sync-salt-v1".utf8)
    private static let sessionPrefix = Data("blau-peer-sync-session-v1".utf8)
    private static let pairingCodePrefix = Data("blau-pairing-code-v1".utf8)
    private static let emptyData = Data()
    private static let hexTable = Array("0123456789ABCDEF".utf8)

    private let localKey: Curve25519.KeyAgreement.PrivateKey
    private let localPublicKeyRaw: Data
    private let localPublicKeyBase64Cached: String
    private var peerKey: Curve25519.KeyAgreement.PublicKey?
    private var peerPublicKeyRaw: Data?
    private var peerPublicKeyBase64Cached: String?
    private var authenticationKey: SymmetricKey?
    private var localNonce: Data?
    private var peerNonce: Data?
    private var sessionID: Data?
    private var outboundSequence: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)
    private var peerUsesV1 = false
    private(set) var isAuthenticated = false

    var supportsHeartbeat: Bool {
        isAuthenticated && !peerUsesV1
    }

    var localPublicKeyBase64: String {
        localPublicKeyBase64Cached
    }

    var peerPublicKeyBase64: String? {
        peerPublicKeyBase64Cached
    }

    init(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKeyBase64: String? = nil
    ) {
        self.localKey = localKey
        let localRaw = localKey.publicKey.rawRepresentation
        self.localPublicKeyRaw = localRaw
        self.localPublicKeyBase64Cached = localRaw.base64EncodedString()
        if let peerPublicKeyBase64,
           let peer = DeviceIdentity.parsePeerPublicKey(peerPublicKeyBase64) {
            let peerRaw = peer.rawRepresentation
            self.peerKey = peer
            self.peerPublicKeyRaw = peerRaw
            self.peerPublicKeyBase64Cached = peerRaw.base64EncodedString()
            self.authenticationKey = Self.deriveKey(local: localKey, localRaw: localRaw, peer: peer, peerRaw: peerRaw)
        }
    }

    /// The same pinned peer, authenticated under a rotated local identity.
    /// No session state carries over: a handshake proven with the old key can
    /// never authorize traffic sealed by the new one (issue #429).
    func replacingLocalKey(_ key: Curve25519.KeyAgreement.PrivateKey) -> PeerSyncAuthenticator {
        PeerSyncAuthenticator(localKey: key, peerPublicKeyBase64: peerPublicKeyBase64Cached)
    }

    mutating func trust(peerPublicKeyBase64: String) -> Bool {
        guard let peer = DeviceIdentity.parsePeerPublicKey(peerPublicKeyBase64) else { return false }
        let peerRaw = peer.rawRepresentation
        guard peerRaw != localPublicKeyRaw else { return false }
        peerKey = peer
        peerPublicKeyRaw = peerRaw
        peerPublicKeyBase64Cached = peerRaw.base64EncodedString()
        authenticationKey = Self.deriveKey(local: localKey, localRaw: localPublicKeyRaw, peer: peer, peerRaw: peerRaw)
        resetSession()
        return true
    }

    mutating func revokePeer() {
        peerKey = nil
        peerPublicKeyRaw = nil
        peerPublicKeyBase64Cached = nil
        authenticationKey = nil
        resetSession()
    }

    mutating func beginSession(random: (Int) -> Data = Self.randomBytes) -> Data? {
        guard authenticationKey != nil else { return nil }
        resetSession()
        let nonce = random(Self.nonceBytes)
        guard nonce.count == Self.nonceBytes else { return nil }
        localNonce = nonce
        return seal(kind: .hello, sessionID: Self.emptyData, payload: nonce, sequence: 0)
    }

    mutating func sealMessage(_ payload: Data) -> Data? {
        guard isAuthenticated, let sessionID,
              payload.count <= Self.maxMessageBytes else { return nil }
        let sequence = outboundSequence
        outboundSequence &+= 1
        return seal(kind: .message, sessionID: sessionID, payload: payload, sequence: sequence)
    }

    mutating func sealPing(_ nonce: UInt64) -> Data? {
        guard supportsHeartbeat, let sessionID else { return nil }
        let sequence = outboundSequence
        outboundSequence &+= 1
        var encodedNonce = nonce.bigEndian
        let payload = withUnsafeBytes(of: &encodedNonce) { Data($0) }
        return sealV2(kind: .ping, sessionID: sessionID, payload: payload, sequence: sequence)
    }

    mutating func open(_ data: Data) -> Opened? {
        guard let first = data.first,
              data.count <= Self.maxMessageBytes + 1_024 else { return nil }
        if first == Self.v2Version {
            return openV2(data)
        }
        if first == 0x7B {
            return openV1(data)
        }
        return nil
    }

    mutating func resetSession() {
        localNonce = nil
        peerNonce = nil
        sessionID = nil
        outboundSequence = 0
        replay.reset()
        peerUsesV1 = false
        isAuthenticated = false
    }

    /// Symmetric short code shown on both devices during first pairing. Unlike
    /// a one-sided fingerprint, this produces the same value regardless of
    /// which peer computes it, so users can compare the two alerts directly.
    static func pairingCode(local: String, peer: String) -> String? {
        guard let localKey = DeviceIdentity.parsePeerPublicKey(local),
              let peerKey = DeviceIdentity.parsePeerPublicKey(peer) else { return nil }
        let localRaw = localKey.rawRepresentation
        let peerRaw = peerKey.rawRepresentation
        var hasher = SHA256()
        hasher.update(data: pairingCodePrefix)
        if localRaw.lexicographicallyPrecedes(peerRaw) {
            hasher.update(data: localRaw)
            hasher.update(data: peerRaw)
        } else {
            hasher.update(data: peerRaw)
            hasher.update(data: localRaw)
        }
        let digest = hasher.finalize()
        return digest.withUnsafeBytes { raw in
            var ascii = [UInt8]()
            ascii.reserveCapacity(23) // 8 * 2 hex chars + 7 colons
            for index in 0..<8 {
                if index > 0 { ascii.append(0x3A) } // ':'
                let byte = raw[index]
                ascii.append(hexTable[Int(byte >> 4)])
                ascii.append(hexTable[Int(byte & 0x0F)])
            }
            return String(decoding: ascii, as: UTF8.self)
        }
    }

    // MARK: - Wire v2 (compact binary + optional LZFSE) & v1 (legacy JSON)

    private func seal(
        kind: WireKind,
        sessionID: Data,
        payload: Data,
        sequence: UInt64
    ) -> Data? {
        if peerUsesV1 {
            return sealV1(kind: kind, sessionID: sessionID, payload: payload, sequence: sequence)
        }
        return sealV2(kind: kind, sessionID: sessionID, payload: payload, sequence: sequence)
    }

    private func sealV2(
        kind: WireKind,
        sessionID: Data,
        payload: Data,
        sequence: UInt64
    ) -> Data? {
        guard let authenticationKey else { return nil }
        var flagsAndKind = kind.rawValue
        var wireBody = payload

        if kind == .message,
           payload.count > Self.compressionThresholdBytes,
           let compressedBody = Self.compressPayload(payload) {
            flagsAndKind |= Self.v2CompressedFlag
            wireBody = compressedBody
        }

        let mac = Self.computeV2MAC(
            key: authenticationKey,
            flagsAndKind: flagsAndKind,
            senderPublicKey: localPublicKeyRaw,
            sequence: sequence,
            sessionID: sessionID,
            body: wireBody
        )

        var frame = Data(capacity: Self.v2FixedOverhead + wireBody.count)
        frame.append(Self.v2Version)
        frame.append(flagsAndKind)
        var encodedSequence = sequence.bigEndian
        withUnsafeBytes(of: &encodedSequence) { frame.append(contentsOf: $0) }
        frame.append(wireBody)
        mac.withUnsafeBytes { frame.append(contentsOf: $0) }
        return frame
    }

    private mutating func openV2(_ data: Data) -> Opened? {
        guard data.count >= Self.v2FixedOverhead,
              let authenticationKey,
              let peerPublicKeyRaw else { return nil }
        let base = data.startIndex
        let flagsAndKind = data[base + 1]
        guard (flagsAndKind & Self.v2ReservedMask) == 0,
              let kind = WireKind(rawValue: flagsAndKind & Self.v2KindMask) else { return nil }
        let isCompressed = (flagsAndKind & Self.v2CompressedFlag) != 0
        guard !isCompressed || kind == .message else { return nil }

        let sequence = Self.readUInt64(data, offset: 2)
        let bodyStart = base + Self.v2HeaderBytes
        let tagStart = data.endIndex - Self.tagBytes
        let body = data[bodyStart..<tagStart]
        let tag = data[tagStart..<data.endIndex]

        let expectedSessionID: Data
        switch kind {
        case .hello:
            guard sequence == 0,
                  body.count == Self.nonceBytes,
                  peerNonce == nil,
                  localNonce != nil else { return nil }
            expectedSessionID = Self.emptyData
        case .ready:
            guard sequence == 0,
                  !isAuthenticated,
                  let currentSessionID = sessionID else { return nil }
            expectedSessionID = currentSessionID
        case .message:
            guard isAuthenticated,
                  let currentSessionID = sessionID,
                  replay.canAccept(sequence) else { return nil }
            expectedSessionID = currentSessionID
        case .ping, .pong:
            guard isAuthenticated,
                  let currentSessionID = sessionID,
                  body.count == 8,
                  replay.canAccept(sequence) else { return nil }
            expectedSessionID = currentSessionID
        }

        let mac = Self.computeV2MAC(
            key: authenticationKey,
            flagsAndKind: flagsAndKind,
            senderPublicKey: peerPublicKeyRaw,
            sequence: sequence,
            sessionID: expectedSessionID,
            body: body
        )
        guard Self.constantTimeEqual(mac, to: tag) else { return nil }

        switch kind {
        case .hello:
            guard let localNonce else { return nil }
            let nonce = Data(body)
            peerNonce = nonce
            peerUsesV1 = false
            let session = Self.makeSessionID(
                localPublicKey: localPublicKeyRaw,
                localNonce: localNonce,
                peerPublicKey: peerPublicKeyRaw,
                peerNonce: nonce
            )
            sessionID = session
            replay.reset()
            outboundSequence = 1
            guard let response = sealV2(
                kind: .ready,
                sessionID: session,
                payload: Self.readyPayload,
                sequence: 0
            ) else { return nil }
            return .helloResponse(response)

        case .ready:
            guard body == Self.readyPayload else { return nil }
            isAuthenticated = true
            return .authenticated

        case .message:
            let payload: Data
            if isCompressed {
                guard let decompressed = Self.decompressPayload(body) else { return nil }
                payload = decompressed
            } else {
                guard body.count <= Self.maxMessageBytes else { return nil }
                payload = body
            }
            guard replay.accept(sequence) else { return nil }
            return .message(payload)

        case .ping:
            guard let currentSessionID = sessionID,
                  replay.accept(sequence) else { return nil }
            let responseSequence = outboundSequence
            outboundSequence &+= 1
            guard let pong = sealV2(
                kind: .pong,
                sessionID: currentSessionID,
                payload: Data(body),
                sequence: responseSequence
            ) else { return nil }
            return .pingResponse(pong)

        case .pong:
            guard replay.accept(sequence) else { return nil }
            return .pong(Self.readUInt64(body, offset: 0))
        }
    }

    private func sealV1(
        kind: WireKind,
        sessionID: Data,
        payload: Data,
        sequence: UInt64
    ) -> Data? {
        guard let authenticationKey else { return nil }
        let mac = Self.computeV1MAC(
            key: authenticationKey,
            version: Self.v1Version,
            senderPublicKey: localPublicKeyRaw,
            sequence: sequence,
            kind: kind,
            sessionID: sessionID,
            payload: payload
        )
        let envelope = Envelope(
            version: Self.v1Version,
            senderPublicKey: localPublicKeyRaw,
            sequence: sequence,
            kind: kind,
            sessionID: sessionID,
            payload: payload,
            tag: Data(mac)
        )
        return try? CoderPool.shared.encode(envelope)
    }

    private mutating func openV1(_ data: Data) -> Opened? {
        guard let envelope = try? CoderPool.shared.decode(Envelope.self, from: data),
              envelope.version == Self.v1Version,
              let peerPublicKeyRaw,
              envelope.senderPublicKey == peerPublicKeyRaw,
              envelope.tag.count == Self.tagBytes,
              let authenticationKey else { return nil }

        if envelope.kind == .message, !isAuthenticated || !replay.canAccept(envelope.sequence) {
            return nil
        }

        let mac = Self.computeV1MAC(
            key: authenticationKey,
            version: envelope.version,
            senderPublicKey: envelope.senderPublicKey,
            sequence: envelope.sequence,
            kind: envelope.kind,
            sessionID: envelope.sessionID,
            payload: envelope.payload
        )
        guard Self.constantTimeEqual(mac, to: envelope.tag) else { return nil }

        switch envelope.kind {
        case .hello:
            guard envelope.sequence == 0,
                  envelope.sessionID.isEmpty,
                  envelope.payload.count == Self.nonceBytes,
                  peerNonce == nil,
                  let localNonce else { return nil }
            peerNonce = envelope.payload
            peerUsesV1 = true
            let session = Self.makeSessionID(
                localPublicKey: localPublicKeyRaw,
                localNonce: localNonce,
                peerPublicKey: envelope.senderPublicKey,
                peerNonce: envelope.payload
            )
            sessionID = session
            replay.reset()
            outboundSequence = 1
            guard let response = sealV1(
                kind: .ready,
                sessionID: session,
                payload: Self.readyPayload,
                sequence: 0
            ) else { return nil }
            return .helloResponse(response)

        case .ready:
            guard envelope.sequence == 0,
                  envelope.sessionID == sessionID,
                  envelope.payload == Self.readyPayload,
                  !isAuthenticated else { return nil }
            isAuthenticated = true
            return .authenticated

        case .message:
            guard isAuthenticated,
                  envelope.sessionID == sessionID,
                  envelope.payload.count <= Self.maxMessageBytes,
                  replay.accept(envelope.sequence) else { return nil }
            return .message(envelope.payload)

        case .ping, .pong:
            return nil
        }
    }

    // MARK: - Streaming HMAC & Compression

    private static func computeV1MAC(
        key: SymmetricKey,
        version: UInt8,
        senderPublicKey: Data,
        sequence: UInt64,
        kind: WireKind,
        sessionID: Data,
        payload: Data
    ) -> HMAC<SHA256>.MAC {
        var hmac = HMAC<SHA256>(key: key)
        hmac.update(data: v1EnvelopeDomain)
        var ver = version
        withUnsafeBytes(of: &ver) { hmac.update(data: $0) }
        hmac.update(data: senderPublicKey)
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { hmac.update(data: $0) }
        var kindByte = kind.rawValue
        withUnsafeBytes(of: &kindByte) { hmac.update(data: $0) }
        var sessionLenBE = UInt64(sessionID.count).bigEndian
        withUnsafeBytes(of: &sessionLenBE) { hmac.update(data: $0) }
        hmac.update(data: sessionID)
        var payloadLenBE = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &payloadLenBE) { hmac.update(data: $0) }
        hmac.update(data: payload)
        return hmac.finalize()
    }

    private static func computeV2MAC(
        key: SymmetricKey,
        flagsAndKind: UInt8,
        senderPublicKey: Data,
        sequence: UInt64,
        sessionID: Data,
        body: Data
    ) -> HMAC<SHA256>.MAC {
        var hmac = HMAC<SHA256>(key: key)
        hmac.update(data: v2EnvelopeDomain)
        var headerBytes: (UInt8, UInt8) = (v2Version, flagsAndKind)
        withUnsafeBytes(of: &headerBytes) { hmac.update(data: $0) }
        hmac.update(data: senderPublicKey)
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { hmac.update(data: $0) }
        var sessionLenBE = UInt64(sessionID.count).bigEndian
        withUnsafeBytes(of: &sessionLenBE) { hmac.update(data: $0) }
        hmac.update(data: sessionID)
        var bodyLenBE = UInt64(body.count).bigEndian
        withUnsafeBytes(of: &bodyLenBE) { hmac.update(data: $0) }
        hmac.update(data: body)
        return hmac.finalize()
    }

    private static func constantTimeEqual(_ mac: HMAC<SHA256>.MAC, to tag: Data) -> Bool {
        guard tag.count == tagBytes else { return false }
        return mac.withUnsafeBytes { expected in
            tag.withUnsafeBytes { actual in
                var diff: UInt8 = 0
                for index in 0..<tagBytes {
                    diff |= expected[index] ^ actual[index]
                }
                return diff == 0
            }
        }
    }

    private static func compressPayload(_ payload: Data) -> Data? {
        guard payload.count > 4,
              let uncompressedLength = UInt32(exactly: payload.count) else { return nil }
        let maxCompressedBytes = payload.count - 4
        var output = Data(count: payload.count)
        var encodedLength = uncompressedLength.bigEndian
        withUnsafeBytes(of: &encodedLength) { lengthBytes in
            output.replaceSubrange(0..<4, with: lengthBytes)
        }
        let written = CompressionPool.shared.withEncodeScratch { scratchPointer in
            payload.withUnsafeBytes { srcRaw -> Int in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.withUnsafeMutableBytes { dstRaw -> Int in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_encode_buffer(
                        dstBase.advanced(by: 4),
                        maxCompressedBytes,
                        srcBase,
                        payload.count,
                        scratchPointer,
                        COMPRESSION_LZFSE
                    )
                }
            }
        }
        guard written > 0, written < maxCompressedBytes else { return nil }
        output.count = 4 + written
        return output
    }

    private static func decompressPayload(_ body: Data) -> Data? {
        guard body.count > 4 else { return nil }
        let rawLength = readUInt32(body, offset: 0)
        guard rawLength > 0,
              let expectedLength = Int(exactly: rawLength),
              expectedLength <= maxMessageBytes else { return nil }
        let compressed = body[(body.startIndex + 4)..<body.endIndex]
        // Allocate one extra byte so `compression_decode_buffer` cannot silently
        // truncate a stream whose true output exceeds `expectedLength`.
        let capacity = expectedLength + 1
        var output = Data(count: capacity)
        let decoded = CompressionPool.shared.withDecodeScratch { scratchPointer in
            compressed.withUnsafeBytes { srcRaw -> Int in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.withUnsafeMutableBytes { dstRaw -> Int in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        capacity,
                        srcBase,
                        compressed.count,
                        scratchPointer,
                        COMPRESSION_LZFSE
                    )
                }
            }
        }
        guard decoded == expectedLength else { return nil }
        output.count = expectedLength
        return output
    }

    private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            var value: UInt32 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 4)]))
            }
            return UInt32(bigEndian: value)
        }
    }

    private static func readUInt64(_ data: Data, offset: Int) -> UInt64 {
        data.withUnsafeBytes { raw in
            var value: UInt64 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 8)]))
            }
            return UInt64(bigEndian: value)
        }
    }

    private static func deriveKey(
        local: Curve25519.KeyAgreement.PrivateKey,
        localRaw: Data,
        peer: Curve25519.KeyAgreement.PublicKey,
        peerRaw: Data
    ) -> SymmetricKey? {
        guard let secret = try? local.sharedSecretFromKeyAgreement(with: peer) else { return nil }
        var info = Data(capacity: authInfoPrefix.count + localRaw.count + peerRaw.count)
        info.append(authInfoPrefix)
        if localRaw.lexicographicallyPrecedes(peerRaw) {
            info.append(localRaw)
            info.append(peerRaw)
        } else {
            info.append(peerRaw)
            info.append(localRaw)
        }
        return secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authSalt,
            sharedInfo: info,
            outputByteCount: 32
        )
    }

    private static func makeSessionID(
        localPublicKey: Data,
        localNonce: Data,
        peerPublicKey: Data,
        peerNonce: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: sessionPrefix)
        if localPublicKey.lexicographicallyPrecedes(peerPublicKey) {
            hasher.update(data: localPublicKey)
            hasher.update(data: localNonce)
            hasher.update(data: peerPublicKey)
            hasher.update(data: peerNonce)
        } else {
            hasher.update(data: peerPublicKey)
            hasher.update(data: peerNonce)
            hasher.update(data: localPublicKey)
            hasher.update(data: localNonce)
        }
        return Data(hasher.finalize())
    }

    private static func randomBytes(count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        if status == errSecSuccess { return data }
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
