import CryptoKit
import Foundation
import Security

struct FrameLinkPairingRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let fingerprint: String
    let publicKey: String
    let isKeyChange: Bool
}

struct FrameLinkPairingStore {
    static let peerAccount = "app.blau.framelink.peer"

    private let storage: any PairingSecretStoring

    init(storage: any PairingSecretStoring = KeychainPairingSecretStorage()) {
        self.storage = storage
    }

    func loadPeerPublicKey() -> String? {
        guard let data = try? storage.read(account: Self.peerAccount),
              let value = String(data: data, encoding: .utf8),
              DeviceIdentity.parsePeerPublicKey(value) != nil else { return nil }
        return value
    }

    func setPeerPublicKey(_ value: String) throws {
        guard DeviceIdentity.parsePeerPublicKey(value) != nil,
              let data = value.data(using: .utf8) else {
            throw SecurePairingStore.StoreError.invalidEncoding
        }
        try storage.write(data, account: Self.peerAccount)
    }

    func revoke() throws {
        try storage.delete(account: Self.peerAccount)
    }
}

/// Authenticated-encryption state machine for FrameLink. Discovery metadata is
/// intentionally empty: identities are exchanged only after a direct TCP
/// connection, explicitly approved on first use, then proven with an X25519-
/// derived HMAC before any screen or annotation data is released.
struct FrameLinkSecureSession {
    struct SealedParts: Equatable, Sendable {
        let header: Data
        let ciphertext: Data
        let tag: Data
    }

    enum Opened: Equatable {
        case send(Data)
        case pairingRequired(FrameLinkPairingRequest)
        case waiting
        case authenticated
        case plaintext(Data)
    }

    private enum RecordType: UInt8 {
        case hello = 0xF0
        case proof = 0xF1
        case encrypted = 0xF2
    }

    static let helloBytes = 1 + 32 + 32
    static let proofBytes = 1 + 32
    static let encryptedOverhead = 1 + 8 + 16

    private static let authInfo = Data("blau-framelink-auth-v1".utf8)
    private static let proofPrefix = Data("blau-framelink-proof-v1".utf8)
    private static let directionPrefix = Data("blau-framelink-direction-v1".utf8)
    private static let recordAADPrefix = Data("blau-framelink-record-v1".utf8)
    private static let handshakePrefix = Data("blau-framelink-handshake-v1".utf8)
    private static let aadByteCount = recordAADPrefix.count + 32 + 32 + 8
    private static let maxReceiveScratchBytes = 1 * 1_024 * 1_024

    /// Two-region `DataProtocol` view so `ChaChaPoly.seal` encrypts a small
    /// inline packet header + large payload directly without a contiguous copy.
    private struct TwoPartData: DataProtocol {
        let first: Data
        let second: Data

        var regions: [Data] {
            if first.isEmpty { return second.isEmpty ? [] : [second] }
            if second.isEmpty { return [first] }
            return [first, second]
        }

        var startIndex: Int { 0 }
        var endIndex: Int { first.count + second.count }

        subscript(position: Int) -> UInt8 {
            if position < first.count {
                return first[first.startIndex + position]
            }
            return second[second.startIndex + (position - first.count)]
        }
    }

    private let localKey: Curve25519.KeyAgreement.PrivateKey
    private let localPublicKeyRaw: Data
    private let localPublicKeyBase64Cached: String
    private let localNoncePrefix: UInt32
    private var peerKey: Curve25519.KeyAgreement.PublicKey?
    private var peerPublicKeyRaw: Data?
    private var peerPublicKeyBase64Cached: String?
    private var peerNoncePrefix: UInt32 = 0
    private var localNonce: Data?
    private var peerNonce: Data?
    private var transcriptHash: Data?
    private var authenticationKey: SymmetricKey?
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var sendAAD = Data()
    private var receiveAAD = Data()
    private var receiveScratch = Data()
    private var receiveScratchCapacity = 0
    private var outboundSequence: UInt64 = 0
    private var replay = ReplayWindow(size: 4_096)
    private var pendingHello: (key: String, nonce: Data, displayName: String)?
    private var pendingProof: Data?
    private(set) var isAuthenticated = false

    var trustedPeerPublicKey: String? {
        peerPublicKeyBase64Cached
    }

    /// The identity key this session's hello and proof records carry.
    var localPublicKeyBase64: String {
        localPublicKeyBase64Cached
    }

    init(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        trustedPeerPublicKey: String? = nil
    ) {
        self.localKey = localKey
        let localRaw = localKey.publicKey.rawRepresentation
        self.localPublicKeyRaw = localRaw
        self.localPublicKeyBase64Cached = localRaw.base64EncodedString()
        self.localNoncePrefix = Self.makeNoncePrefix(for: localRaw)
        if let trustedPeerPublicKey,
           let parsedPeer = DeviceIdentity.parsePeerPublicKey(trustedPeerPublicKey) {
            let peerRaw = parsedPeer.rawRepresentation
            self.peerKey = parsedPeer
            self.peerPublicKeyRaw = peerRaw
            self.peerPublicKeyBase64Cached = peerRaw.base64EncodedString()
            self.peerNoncePrefix = Self.makeNoncePrefix(for: peerRaw)
        }
    }

    mutating func begin(random: (Int) -> Data = Self.randomBytes) -> Data? {
        resetSession()
        let nonce = random(32)
        guard nonce.count == 32 else { return nil }
        localNonce = nonce
        var hello = Data(capacity: Self.helloBytes)
        hello.append(RecordType.hello.rawValue)
        hello.append(localPublicKeyRaw)
        hello.append(nonce)
        return hello
    }

    mutating func receive(_ record: Data, displayName: String = "Peer") -> Opened? {
        guard let first = record.first,
              let type = RecordType(rawValue: first) else { return nil }
        switch type {
        case .hello:
            guard record.count == Self.helloBytes,
                  localNonce != nil else { return nil }
            let base = record.startIndex
            let keySlice = record[(base + 1) ..< (base + 33)]
            let nonce = Data(record[(base + 33) ..< record.endIndex])
            guard let candidate = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keySlice) else {
                return nil
            }
            let candidateRaw = candidate.rawRepresentation
            guard candidateRaw != localPublicKeyRaw else { return nil }
            guard candidateRaw == peerPublicKeyRaw else {
                let base64 = candidateRaw.base64EncodedString()
                pendingHello = (base64, nonce, displayName)
                guard let fingerprint = PeerSyncAuthenticator.pairingCode(
                    local: localPublicKeyBase64Cached,
                    peer: base64
                ) else { return nil }
                return .pairingRequired(FrameLinkPairingRequest(
                    id: UUID(),
                    displayName: displayName,
                    fingerprint: fingerprint,
                    publicKey: base64,
                    isKeyChange: peerKey != nil
                ))
            }
            guard let proof = acceptHello(peerKey: candidate, peerKeyRaw: candidateRaw, peerNonce: nonce) else {
                return nil
            }
            return .send(proof)

        case .proof:
            guard record.count == Self.proofBytes, !isAuthenticated else { return nil }
            guard let authenticationKey,
                  let transcriptHash,
                  let peerPublicKeyRaw else {
                guard pendingHello != nil, pendingProof == nil else { return nil }
                pendingProof = record
                return .waiting
            }
            let supplied = record[record.index(after: record.startIndex)...]
            guard Self.verifyProof(
                supplied,
                key: authenticationKey,
                transcriptHash: transcriptHash,
                senderPublicKey: peerPublicKeyRaw
            ) else { return nil }
            isAuthenticated = true
            return .authenticated

        case .encrypted:
            guard isAuthenticated,
                  record.count >= Self.encryptedOverhead,
                  record.count <= FrameLink.maxTCPPayloadBytes + Self.encryptedOverhead,
                  let receiveKey,
                  receiveAAD.count == Self.aadByteCount else { return nil }
            let sequence = Self.readUInt64(record, offset: 1)
            // Pre-filter replays before AEAD work; only mutate `replay` after open succeeds.
            guard replay.canAccept(sequence) else { return nil }
            let base = record.startIndex
            let cipherAndTag = record[(base + 9) ..< record.endIndex]
            let combinedCount = 12 + cipherAndTag.count
            Self.writeSequence(sequence, into: &receiveAAD)
            let plaintext: Data?
            if combinedCount <= Self.maxReceiveScratchBytes {
                if combinedCount > receiveScratchCapacity {
                    receiveScratch.reserveCapacity(combinedCount)
                    receiveScratchCapacity = combinedCount
                }
                // Resize in place without `removeAll(keepingCapacity:)` (which
                // drops Foundation.Data's heap storage back to inline when count
                // hits 0), keeping steady-state receive allocation-free.
                receiveScratch.count = combinedCount
                var rawPrefix = peerNoncePrefix
                var encodedSequence = sequence.bigEndian
                receiveScratch.withUnsafeMutableBytes { dst in
                    withUnsafeBytes(of: &rawPrefix) { src in
                        UnsafeMutableRawBufferPointer(rebasing: dst[0..<4]).copyMemory(from: src)
                    }
                    withUnsafeBytes(of: &encodedSequence) { src in
                        UnsafeMutableRawBufferPointer(rebasing: dst[4..<12]).copyMemory(from: src)
                    }
                    cipherAndTag.withUnsafeBytes { src in
                        UnsafeMutableRawBufferPointer(rebasing: dst[12..<combinedCount]).copyMemory(from: src)
                    }
                }
                plaintext = Self.openCombined(receiveScratch, using: receiveKey, authenticating: receiveAAD)
            } else {
                var combined = Data(capacity: combinedCount)
                Self.appendNonceBytes(prefix: peerNoncePrefix, sequence: sequence, to: &combined)
                combined.append(cipherAndTag)
                plaintext = Self.openCombined(combined, using: receiveKey, authenticating: receiveAAD)
            }
            guard let plaintext,
                  replay.accept(sequence) else { return nil }
            return .plaintext(plaintext)
        }
    }

    mutating func approvePending(publicKey: String) -> (proof: Data, authenticated: Bool)? {
        guard let pendingHello,
              pendingHello.key == publicKey,
              let key = DeviceIdentity.parsePeerPublicKey(publicKey) else { return nil }
        let peerRaw = key.rawRepresentation
        peerKey = key
        peerPublicKeyRaw = peerRaw
        peerPublicKeyBase64Cached = peerRaw.base64EncodedString()
        peerNoncePrefix = Self.makeNoncePrefix(for: peerRaw)
        self.pendingHello = nil
        guard let proof = acceptHello(peerKey: key, peerKeyRaw: peerRaw, peerNonce: pendingHello.nonce) else {
            return nil
        }
        if let pendingProof {
            self.pendingProof = nil
            guard receive(pendingProof) == .authenticated else { return nil }
        }
        return (proof, isAuthenticated)
    }

    mutating func rejectPending() {
        pendingHello = nil
        pendingProof = nil
    }

    mutating func seal(_ plaintext: Data) -> Data? {
        guard isAuthenticated,
              plaintext.count <= FrameLink.maxTCPPayloadBytes,
              outboundSequence != UInt64.max,
              let sendKey,
              sendAAD.count == Self.aadByteCount else { return nil }

        let sequence = outboundSequence
        outboundSequence += 1
        guard var combined = sealCombined(plaintext, sequence: sequence, sendKey: sendKey) else {
            return nil
        }
        // `ChaChaPoly.SealedBox.combined` is `[nonce(12) | ciphertext | tag(16)]`.
        // Once `box` is dropped inside `sealCombined`, `combined` is uniquely
        // referenced, so writing `[0xF2 | sequence(8B)]` into bytes `3..<12`
        // and slicing from index 3 avoids allocating and copying the full record.
        let base = combined.startIndex
        combined[base + 3] = RecordType.encrypted.rawValue
        var encodedSequence = sequence.bigEndian
        combined.withUnsafeMutableBytes { dst in
            withUnsafeBytes(of: &encodedSequence) { src in
                UnsafeMutableRawBufferPointer(rebasing: dst[4..<12]).copyMemory(from: src)
            }
        }
        return combined[(base + 3)..<combined.endIndex]
    }

    /// Scatter-gather AEAD sealing returning an inline 13-byte framed header
    /// (`[wireLen(4B) | 0xF2 | seq(8B)]`, or 9-byte unframed header) plus
    /// zero-copy `ciphertext` and `tag` slices for direct `NWConnection.batch`
    /// submission without copying ciphertext+tag into a contiguous record.
    mutating func sealParts(
        _ plaintext: Data,
        includeTCPFrameHeader: Bool = true
    ) -> SealedParts? {
        sealParts(prefix: Data(), payload: plaintext, includeTCPFrameHeader: includeTCPFrameHeader)
    }

    /// Scatter-gather variant that encrypts `[prefix, payload]` directly without
    /// concatenating a small packet header onto a large HEVC sample buffer.
    mutating func sealParts(
        prefix: Data,
        payload: Data,
        includeTCPFrameHeader: Bool = true
    ) -> SealedParts? {
        let plaintextCount = prefix.count + payload.count
        guard isAuthenticated,
              plaintextCount <= FrameLink.maxTCPPayloadBytes,
              outboundSequence != UInt64.max,
              let sendKey,
              sendAAD.count == Self.aadByteCount else { return nil }
        let recordLength = Self.encryptedOverhead + plaintextCount
        guard !includeTCPFrameHeader || recordLength <= FrameLink.maxSecureRecordBytes,
              let framedLength = UInt32(exactly: recordLength) else { return nil }

        let sequence = outboundSequence
        outboundSequence += 1
        guard let nonce = Self.makeNonce(prefix: localNoncePrefix, sequence: sequence) else { return nil }
        Self.writeSequence(sequence, into: &sendAAD)
        let box: ChaChaPoly.SealedBox?
        if prefix.isEmpty {
            box = try? ChaChaPoly.seal(payload, using: sendKey, nonce: nonce, authenticating: sendAAD)
        } else if payload.isEmpty {
            box = try? ChaChaPoly.seal(prefix, using: sendKey, nonce: nonce, authenticating: sendAAD)
        } else {
            box = try? ChaChaPoly.seal(
                TwoPartData(first: prefix, second: payload),
                using: sendKey,
                nonce: nonce,
                authenticating: sendAAD
            )
        }
        guard let box else { return nil }

        let headerCount = (includeTCPFrameHeader ? FrameLink.headerSize : 0) + 9
        var header = Data(capacity: headerCount)
        if includeTCPFrameHeader {
            var encodedLength = framedLength.bigEndian
            withUnsafeBytes(of: &encodedLength) { header.append(contentsOf: $0) }
        }
        header.append(RecordType.encrypted.rawValue)
        var encodedSequence = sequence.bigEndian
        withUnsafeBytes(of: &encodedSequence) { header.append(contentsOf: $0) }
        return SealedParts(header: header, ciphertext: box.ciphertext, tag: box.tag)
    }

    /// Fuses AEAD record sealing with the 4-byte TCP length prefix into one
    /// pre-sized allocation, avoiding a redundant full-frame copy in `FrameLink.frame`.
    mutating func sealFramed(_ plaintext: Data) -> Data? {
        guard let parts = sealParts(plaintext, includeTCPFrameHeader: true) else { return nil }
        var framed = Data(capacity: parts.header.count + parts.ciphertext.count + parts.tag.count)
        framed.append(parts.header)
        framed.append(parts.ciphertext)
        framed.append(parts.tag)
        return framed
    }

    @inline(never)
    private mutating func sealCombined(
        _ plaintext: Data,
        sequence: UInt64,
        sendKey: SymmetricKey
    ) -> Data? {
        guard let nonce = Self.makeNonce(prefix: localNoncePrefix, sequence: sequence) else { return nil }
        Self.writeSequence(sequence, into: &sendAAD)
        guard let box = try? ChaChaPoly.seal(
            plaintext,
            using: sendKey,
            nonce: nonce,
            authenticating: sendAAD
        ) else { return nil }
        return box.combined
    }

    @inline(never)
    private static func openCombined(
        _ combined: Data,
        using receiveKey: SymmetricKey,
        authenticating aad: Data
    ) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: combined) else { return nil }
        return try? ChaChaPoly.open(box, using: receiveKey, authenticating: aad)
    }

    mutating func revokePeer() {
        peerKey = nil
        peerPublicKeyRaw = nil
        peerPublicKeyBase64Cached = nil
        peerNoncePrefix = 0
        resetSession()
    }

    mutating func resetSession() {
        localNonce = nil
        peerNonce = nil
        transcriptHash = nil
        authenticationKey = nil
        sendKey = nil
        receiveKey = nil
        sendAAD.removeAll(keepingCapacity: true)
        receiveAAD.removeAll(keepingCapacity: true)
        receiveScratch.removeAll(keepingCapacity: false)
        receiveScratchCapacity = 0
        outboundSequence = 0
        replay.reset()
        // A buffered proof is bound to this connection's transcript. Teardown
        // (deadline, peer close, stop) dismisses the prompt without approve or
        // reject, so drop it here or every reconnect's proof would be refused.
        pendingHello = nil
        pendingProof = nil
        isAuthenticated = false
    }

    private mutating func acceptHello(
        peerKey: Curve25519.KeyAgreement.PublicKey,
        peerKeyRaw: Data,
        peerNonce: Data
    ) -> Data? {
        guard let localNonce,
              let shared = try? localKey.sharedSecretFromKeyAgreement(with: peerKey) else { return nil }
        self.peerNonce = peerNonce
        let transcript = Self.transcriptHash(
            localKey: localPublicKeyRaw,
            localNonce: localNonce,
            peerKey: peerKeyRaw,
            peerNonce: peerNonce
        )
        transcriptHash = transcript
        let authKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcript,
            sharedInfo: Self.authInfo,
            outputByteCount: 32
        )
        authenticationKey = authKey
        sendKey = directionalKey(
            base: authKey,
            transcriptHash: transcript,
            senderPublicKey: localPublicKeyRaw
        )
        receiveKey = directionalKey(
            base: authKey,
            transcriptHash: transcript,
            senderPublicKey: peerKeyRaw
        )
        sendAAD = Self.makeAADBuffer(transcriptHash: transcript, senderPublicKey: localPublicKeyRaw)
        receiveAAD = Self.makeAADBuffer(transcriptHash: transcript, senderPublicKey: peerKeyRaw)
        replay.reset()
        outboundSequence = 0

        var record = Data(capacity: Self.proofBytes)
        record.append(RecordType.proof.rawValue)
        let mac = Self.computeProofMAC(
            key: authKey,
            transcriptHash: transcript,
            senderPublicKey: localPublicKeyRaw
        )
        mac.withUnsafeBytes { record.append(contentsOf: $0) }
        return record
    }

    private static func computeProofMAC(
        key: SymmetricKey,
        transcriptHash: Data,
        senderPublicKey: Data
    ) -> HMAC<SHA256>.MAC {
        var hmac = HMAC<SHA256>(key: key)
        hmac.update(data: proofPrefix)
        hmac.update(data: transcriptHash)
        hmac.update(data: senderPublicKey)
        return hmac.finalize()
    }

    private static func verifyProof(
        _ supplied: Data,
        key: SymmetricKey,
        transcriptHash: Data,
        senderPublicKey: Data
    ) -> Bool {
        guard supplied.count == 32 else { return false }
        let expected = computeProofMAC(
            key: key,
            transcriptHash: transcriptHash,
            senderPublicKey: senderPublicKey
        )
        return expected.withUnsafeBytes { expectedBytes in
            supplied.withUnsafeBytes { suppliedBytes in
                var diff: UInt8 = 0
                for index in 0..<32 {
                    diff |= expectedBytes[index] ^ suppliedBytes[index]
                }
                return diff == 0
            }
        }
    }

    private func directionalKey(
        base: SymmetricKey,
        transcriptHash: Data,
        senderPublicKey: Data
    ) -> SymmetricKey {
        var info = Data(capacity: Self.directionPrefix.count + senderPublicKey.count)
        info.append(Self.directionPrefix)
        info.append(senderPublicKey)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: base,
            salt: transcriptHash,
            info: info,
            outputByteCount: 32
        )
    }

    private static func makeNoncePrefix(for publicKeyRaw: Data) -> UInt32 {
        let digest = SHA256.hash(data: publicKeyRaw)
        return digest.withUnsafeBytes { raw in
            var value: UInt32 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw.prefix(4)))
            }
            return value
        }
    }

    private static func appendNonceBytes(prefix: UInt32, sequence: UInt64, to output: inout Data) {
        var rawPrefix = prefix
        var encodedSequence = sequence.bigEndian
        withUnsafeBytes(of: &rawPrefix) { output.append(contentsOf: $0) }
        withUnsafeBytes(of: &encodedSequence) { output.append(contentsOf: $0) }
    }

    private static func makeNonce(prefix: UInt32, sequence: UInt64) -> ChaChaPoly.Nonce? {
        var rawPrefix = prefix
        var encodedSequence = sequence.bigEndian
        return withUnsafeTemporaryAllocation(byteCount: 12, alignment: 1) { buffer in
            withUnsafeBytes(of: &rawPrefix) { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[0..<4]).copyMemory(from: src)
            }
            withUnsafeBytes(of: &encodedSequence) { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[4..<12]).copyMemory(from: src)
            }
            return try? ChaChaPoly.Nonce(data: UnsafeRawBufferPointer(buffer))
        }
    }

    private static func makeAADBuffer(transcriptHash: Data, senderPublicKey: Data) -> Data {
        var data = Data(capacity: aadByteCount)
        data.append(recordAADPrefix)
        data.append(transcriptHash)
        data.append(senderPublicKey)
        data.append(contentsOf: repeatElement(UInt8(0), count: 8))
        return data
    }

    private static func writeSequence(_ sequence: UInt64, into aad: inout Data) {
        var encodedSequence = sequence.bigEndian
        let offset = aad.count - 8
        aad.withUnsafeMutableBytes { dst in
            withUnsafeBytes(of: &encodedSequence) { src in
                UnsafeMutableRawBufferPointer(rebasing: dst[offset..<(offset + 8)]).copyMemory(from: src)
            }
        }
    }

    private static func transcriptHash(
        localKey: Data,
        localNonce: Data,
        peerKey: Data,
        peerNonce: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: handshakePrefix)
        if localKey.lexicographicallyPrecedes(peerKey) {
            hasher.update(data: localKey)
            hasher.update(data: localNonce)
            hasher.update(data: peerKey)
            hasher.update(data: peerNonce)
        } else {
            hasher.update(data: peerKey)
            hasher.update(data: peerNonce)
            hasher.update(data: localKey)
            hasher.update(data: localNonce)
        }
        return Data(hasher.finalize())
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

    private static func randomBytes(_ count: Int) -> Data {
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

extension FrameLink {
    /// Incremental, overflow-safe decoder for the TCP length prefix using a
    /// `readOffset` cursor and zero-copy slices so 64-frame bursts and large
    /// HEVC frames avoid per-frame allocations and repeated memmoves.
    struct StreamDecoder {
        enum Violation: Error, Equatable {
            case bufferLimit
            case invalidLength
        }

        private var storage = Data()
        private var readOffset = 0
        let maxPayloadBytes: Int
        let maxBufferedBytes: Int

        var buffer: Data {
            guard readOffset < storage.count else { return Data() }
            return storage[(storage.startIndex + readOffset) ..< storage.endIndex]
        }

        private var unreadCount: Int {
            storage.count - readOffset
        }

        init(maxPayloadBytes: Int, receiveSlack: Int = 1 << 16) {
            self.maxPayloadBytes = max(1, maxPayloadBytes)
            let (sum, overflow) = self.maxPayloadBytes.addingReportingOverflow(receiveSlack)
            self.maxBufferedBytes = overflow ? self.maxPayloadBytes : sum
        }

        mutating func append(_ incoming: Data) -> Result<[Data], Violation> {
            let currentUnread = unreadCount
            let (newCount, overflow) = currentUnread.addingReportingOverflow(incoming.count)
            guard !overflow, newCount <= maxBufferedBytes else {
                storage.removeAll(keepingCapacity: false)
                readOffset = 0
                return .failure(.bufferLimit)
            }

            if currentUnread == 0 {
                readOffset = 0
                if !storage.isEmpty { storage = Data() }
                if incoming.count >= FrameLink.headerSize {
                    let firstRawLength = Self.readUInt32(incoming, offset: 0)
                    guard firstRawLength > 0,
                          let firstLength = Int(exactly: firstRawLength),
                          firstLength <= maxPayloadBytes else {
                        return .failure(.invalidLength)
                    }
                    let (firstTotal, firstOverflow) = FrameLink.headerSize.addingReportingOverflow(firstLength)
                    guard !firstOverflow else { return .failure(.invalidLength) }
                    if incoming.count == firstTotal {
                        let start = incoming.startIndex + FrameLink.headerSize
                        return .success([incoming[start ..< incoming.endIndex]])
                    }
                    if incoming.count < firstTotal {
                        storage.reserveCapacity(min(firstTotal, maxBufferedBytes))
                        storage.append(incoming)
                        return .success([])
                    }

                    var packets: [Data] = []
                    var offset = 0
                    let incomingCount = incoming.count
                    let incomingBase = incoming.startIndex
                    while incomingCount - offset >= FrameLink.headerSize {
                        let rawLength = Self.readUInt32(incoming, offset: offset)
                        guard rawLength > 0,
                              let length = Int(exactly: rawLength),
                              length <= maxPayloadBytes else {
                            return .failure(.invalidLength)
                        }
                        let (total, totalOverflow) = FrameLink.headerSize.addingReportingOverflow(length)
                        guard !totalOverflow else { return .failure(.invalidLength) }
                        guard incomingCount - offset >= total else {
                            storage.reserveCapacity(min(total, maxBufferedBytes))
                            break
                        }
                        let start = incomingBase + offset + FrameLink.headerSize
                        packets.append(incoming[start ..< (start + length)])
                        offset += total
                    }
                    if offset < incomingCount {
                        storage.append(incoming[(incomingBase + offset) ..< incoming.endIndex])
                    }
                    return .success(packets)
                }
                if !incoming.isEmpty { storage.append(incoming) }
                return .success([])
            }

            if readOffset > 0 && (
                storage.count + incoming.count > maxBufferedBytes
                    || (readOffset >= 65_536 && readOffset * 2 >= storage.count)
            ) {
                let tailStart = storage.startIndex + readOffset
                var compacted = Data(capacity: min(maxBufferedBytes, max(newCount, currentUnread)))
                compacted.append(storage[tailStart ..< storage.endIndex])
                storage = compacted
                readOffset = 0
            }

            storage.append(incoming)

            var packets: [Data] = []
            var offset = readOffset
            let storageCount = storage.count
            let storageBase = storage.startIndex
            while storageCount - offset >= FrameLink.headerSize {
                let rawLength = Self.readUInt32(storage, offset: offset)
                guard rawLength > 0,
                      let length = Int(exactly: rawLength),
                      length <= maxPayloadBytes else {
                    storage.removeAll(keepingCapacity: false)
                    readOffset = 0
                    return .failure(.invalidLength)
                }
                let (total, totalOverflow) = FrameLink.headerSize.addingReportingOverflow(length)
                guard !totalOverflow else {
                    storage.removeAll(keepingCapacity: false)
                    readOffset = 0
                    return .failure(.invalidLength)
                }
                guard storageCount - offset >= total else {
                    if offset == 0 {
                        let target = min(total, maxBufferedBytes)
                        if storage.count < target { storage.reserveCapacity(target) }
                    }
                    break
                }
                if offset == 0 && total == storageCount {
                    var completed = Data()
                    swap(&storage, &completed)
                    readOffset = 0
                    let start = completed.startIndex + FrameLink.headerSize
                    return .success([completed[start ..< completed.endIndex]])
                }
                let start = storageBase + offset + FrameLink.headerSize
                packets.append(storage[start ..< (start + length)])
                offset += total
            }

            if offset == storageCount {
                storage = Data()
                readOffset = 0
            } else {
                readOffset = offset
            }
            return .success(packets)
        }

        mutating func reset() {
            storage = Data()
            readOffset = 0
        }

        private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                var value: UInt32 = 0
                withUnsafeMutableBytes(of: &value) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset ..< (offset + 4)]))
                }
                return UInt32(bigEndian: value)
            }
        }
    }
}
