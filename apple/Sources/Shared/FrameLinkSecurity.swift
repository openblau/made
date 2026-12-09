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
            var combined = Data(capacity: 12 + cipherAndTag.count)
            Self.appendNonceBytes(prefix: peerNoncePrefix, sequence: sequence, to: &combined)
            combined.append(cipherAndTag)
            guard let box = try? ChaChaPoly.SealedBox(combined: combined) else { return nil }
            Self.writeSequence(sequence, into: &receiveAAD)
            guard let plaintext = try? ChaChaPoly.open(
                      box,
                      using: receiveKey,
                      authenticating: receiveAAD
                  ),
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
        sealRecord(plaintext, includeTCPFrameHeader: false)
    }

    /// Fuses AEAD record sealing with the 4-byte TCP length prefix into one
    /// pre-sized allocation, avoiding a redundant full-frame copy in `FrameLink.frame`.
    mutating func sealFramed(_ plaintext: Data) -> Data? {
        sealRecord(plaintext, includeTCPFrameHeader: true)
    }

    private mutating func sealRecord(_ plaintext: Data, includeTCPFrameHeader: Bool) -> Data? {
        guard isAuthenticated,
              plaintext.count <= FrameLink.maxTCPPayloadBytes,
              outboundSequence != UInt64.max,
              let sendKey,
              sendAAD.count == Self.aadByteCount else { return nil }
        let recordLength = Self.encryptedOverhead + plaintext.count
        guard !includeTCPFrameHeader || recordLength <= FrameLink.maxSecureRecordBytes,
              let framedLength = UInt32(exactly: recordLength) else { return nil }

        let sequence = outboundSequence
        outboundSequence += 1
        guard let nonce = Self.makeNonce(prefix: localNoncePrefix, sequence: sequence) else { return nil }
        Self.writeSequence(sequence, into: &sendAAD)
        guard let box = try? ChaChaPoly.seal(
            plaintext,
            using: sendKey,
            nonce: nonce,
            authenticating: sendAAD
        ) else { return nil }

        let prefixBytes = includeTCPFrameHeader ? FrameLink.headerSize : 0
        var record = Data(capacity: prefixBytes + recordLength)
        if includeTCPFrameHeader {
            var encodedLength = framedLength.bigEndian
            withUnsafeBytes(of: &encodedLength) { record.append(contentsOf: $0) }
        }
        record.append(RecordType.encrypted.rawValue)
        var encodedSequence = sequence.bigEndian
        withUnsafeBytes(of: &encodedSequence) { record.append(contentsOf: $0) }
        record.append(box.ciphertext)
        record.append(box.tag)
        return record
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
