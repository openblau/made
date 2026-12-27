import Foundation
import CryptoKit

/// Noise IK handshake with two-tier Post-Quantum Cryptography extensions
/// built on CryptoKit primitives only.
///
/// Supported suites (`NoiseSuite`):
/// - `.ik25519`: classical `Noise_IK_25519_ChaChaPoly_SHA256/blau-p2p-v1`
/// - `.ik25519Psk2`: Tier 1 PQC `Noise_IKpsk2_25519_ChaChaPoly_SHA256/blau-p2p-v2`
///   mixing a 32-byte per-pair symmetric PSK with 0 extra wire bytes & 0 extra RTTs
/// - `.ik25519MLKEM768`: Tier 2 PQC 1-RTT hybrid
///   `Noise_IKpsk2_25519+MLKEM768_ChaChaPoly_SHA256/blau-p2p-v2` carrying
///   ephemeral `ek_I` (1,184 B) in `msg1` and `ct_R` (1,088 B) in `msg2`, with
///   optional per-pair PSK defense-in-depth and zero re-pairing of X25519 pins.
enum NoiseIK {

    static let protocolLabel = NoiseSuite.ik25519.protocolLabel

    enum HandshakeError: Error, Equatable, Sendable {
        case decryptFailed       // wrong static key, PSK mismatch, or tampered handshake message
        case malformedMessage
        case unauthorizedPeer    // initiator static key not in the responder's allow-list
        case missingPreSharedKey // suite requires a 32-byte per-pair PSK
        case unsupportedSuite    // suite unknown or unavailable on this OS
        case postQuantumRequired // requirePostQuantum policy rejected classical fallback
    }

    /// 32-byte X25519 public key length.
    static let keyLength = 32
    /// 32-byte per-pair pre-shared key length for `Noise_IKpsk2`.
    static let pskLength = 32

    private static let pskBindDomain = Array("blau-p2p psk2-bind v1".utf8)
    private static let mlkemBindDomain = Array("blau-p2p mlkem768-bind v1".utf8)

    private static let initialDigestIK25519 = SHA256.hash(data: Data(NoiseSuite.ik25519.protocolLabel.utf8))
    private static let initialDigestIK25519Psk2 = SHA256.hash(data: Data(NoiseSuite.ik25519Psk2.protocolLabel.utf8))
    private static let initialDigestIK25519MLKEM768 = SHA256.hash(data: Data(NoiseSuite.ik25519MLKEM768.protocolLabel.utf8))

    private static func initialState(
        for suite: NoiseSuite,
        outerHeader: Data
    ) -> (transcript: CryptoCore.Transcript, chainingKey: SymmetricKey) {
        let digest: SHA256Digest = switch suite {
        case .ik25519: initialDigestIK25519
        case .ik25519Psk2: initialDigestIK25519Psk2
        case .ik25519MLKEM768: initialDigestIK25519MLKEM768
        }
        var transcript = CryptoCore.Transcript(initialDigest: digest)
        let ck = digest.withUnsafeBytes { SymmetricKey(data: $0) }
        if !outerHeader.isEmpty {
            transcript.mix(outerHeader)
        }
        return (transcript, ck)
    }

    private static func validatePSK(_ psk: SymmetricKey?, for suite: NoiseSuite) throws {
        if let psk {
            guard psk.bitCount == pskLength * 8 else {
                throw HandshakeError.malformedMessage
            }
        }
        switch suite {
        case .ik25519:
            guard psk == nil else { throw HandshakeError.unsupportedSuite }
        case .ik25519Psk2:
            guard psk != nil else { throw HandshakeError.missingPreSharedKey }
        case .ik25519MLKEM768:
            guard NoiseSuite.supportsMLKEM768 else { throw HandshakeError.unsupportedSuite }
        }
    }

    /// Mixes a symmetric secret (ML-KEM-768 shared secret or Noise_IKpsk2 PSK)
    /// into both `chainingKey` and `transcript` (via a non-invertible HMAC
    /// commitment) before returning the next AEAD message key.
    fileprivate static func mixSymmetricSecret(
        _ secret: SymmetricKey,
        domain: [UInt8],
        chainingKey: inout SymmetricKey,
        transcript: inout CryptoCore.Transcript
    ) -> SymmetricKey {
        let first = CryptoCore.mixKey(
            chainingKey: chainingKey,
            inputKeyMaterial: secret,
            transcript: transcript.digest
        )
        chainingKey = first.chainingKey
        let commitment = CryptoCore.secretTranscriptCommitment(
            key: first.messageKey,
            domain: domain,
            transcript: transcript.digest
        )
        transcript.mix(commitment)
        let second = CryptoCore.mixKey(
            chainingKey: chainingKey,
            inputKeyMaterial: first.messageKey,
            transcript: transcript.digest
        )
        chainingKey = second.chainingKey
        return second.messageKey
    }

    // A throwaway all-zero nonce is safe here: each handshake AEAD uses a
    // freshly derived one-time key (HKDF output is unique per handshake), so the
    // (key, nonce) pair never repeats.
    fileprivate static let zeroNonce: ChaChaPoly.Nonce = {
        do {
            return try ChaChaPoly.Nonce(data: Data(count: 12))
        } catch {
            fatalError("12-byte zero nonce must be valid: \(error)")
        }
    }()

    fileprivate static func appendSealed(_ plaintext: Data, key: SymmetricKey, to output: inout Data) throws {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: zeroNonce)
        output.append(box.ciphertext)
        output.append(box.tag)
    }

    fileprivate static func openRaw(_ sealed: Data, key: SymmetricKey) throws -> Data {
        guard sealed.count >= PacketCodec.tagLength else { throw HandshakeError.malformedMessage }
        let tagStart = sealed.endIndex - PacketCodec.tagLength
        let ciphertext = sealed[sealed.startIndex..<tagStart]
        let tag = sealed[tagStart..<sealed.endIndex]
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: zeroNonce,
                ciphertext: ciphertext,
                tag: tag
            )
            return try ChaChaPoly.open(box, using: key)
        } catch {
            throw HandshakeError.decryptFailed
        }
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBytes { left in
            rhs.withUnsafeBytes { right in
                var diff: UInt8 = 0
                for index in 0..<left.count {
                    diff |= left[index] ^ right[index]
                }
                return diff == 0
            }
        }
    }

    // MARK: - Initiator

    /// Single-use state carried by the initiator between sending msg1 and
    /// receiving msg2. Noncopyability enforces that each ephemeral key pair is
    /// consumed at most once.
    struct Initiator: ~Copyable {
        struct StartResult: ~Copyable {
            let state: Initiator
            let message: Data

            consuming func receive(_ response: Data) throws -> (keys: TransportKeys, payload: Data) {
                try state.receive(response)
            }
        }

        let suite: NoiseSuite
        let staticKey: Curve25519.KeyAgreement.PrivateKey
        let responderStatic: Curve25519.KeyAgreement.PublicKey
        fileprivate let staticPublicRaw: Data
        fileprivate let responderStaticRaw: Data
        fileprivate let ephemeral: Curve25519.KeyAgreement.PrivateKey
        fileprivate let mlkemEphemeral: EphemeralMLKEM768.PrivateKeyBox?
        fileprivate let psk: SymmetricKey?
        fileprivate var transcript: CryptoCore.Transcript
        fileprivate var chainingKey: SymmetricKey

        /// Build msg1. Returns the single-use handshake state plus wire bytes.
        ///
        /// When `suite` is omitted, defaults to `.ik25519Psk2` if `psk != nil`
        /// and `.ik25519` otherwise.
        static func start(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            responderStatic: Curve25519.KeyAgreement.PublicKey,
            payload: Data = Data(),
            suite explicitSuite: NoiseSuite? = nil,
            psk: SymmetricKey? = nil,
            outerHeader: Data = Data()
        ) throws -> StartResult {
            let suite = explicitSuite ?? (psk != nil ? .ik25519Psk2 : .ik25519)
            try NoiseIK.validatePSK(psk, for: suite)

            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            var (transcript, ck) = NoiseIK.initialState(for: suite, outerHeader: outerHeader)

            let staticPublicRaw = staticKey.publicKey.rawRepresentation
            let responderStaticRaw = responderStatic.rawRepresentation

            // Canonical Noise_IK mixes the pre-known responder static key into
            // the transcript hash before any ephemeral.
            transcript.mix(responderStaticRaw)

            // e_I in the clear; mix into transcript.
            let ePub = ephemeral.publicKey.rawRepresentation
            transcript.mix(ePub)

            let mlkemBox: EphemeralMLKEM768.PrivateKeyBox?
            let mlkemEncapsulationKey: Data?
            if suite.isHybridMLKEM {
                let pair = try EphemeralMLKEM768.generateKeyPair()
                mlkemBox = pair.privateBox
                mlkemEncapsulationKey = pair.encapsulationKey
                transcript.mix(pair.encapsulationKey)
            } else {
                mlkemBox = nil
                mlkemEncapsulationKey = nil
            }

            let sealedStaticLen = keyLength + PacketCodec.tagLength
            let mlkemLen = mlkemEncapsulationKey?.count ?? 0
            var message = Data(
                capacity: keyLength + mlkemLen + sealedStaticLen + payload.count + PacketCodec.tagLength
            )
            message.append(ePub)
            if let mlkemEncapsulationKey {
                message.append(mlkemEncapsulationKey)
            }

            // es = DH(e_I, s_R) -> static-encryption key.
            let es = try CryptoCore.dhSecret(ephemeral, responderStatic)
            let m1 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: es, transcript: transcript.digest)
            ck = m1.chainingKey

            let staticStart = message.count
            try NoiseIK.appendSealed(staticPublicRaw, key: m1.messageKey, to: &message)
            transcript.mix(message[staticStart..<message.count])

            // ss = DH(s_I, s_R) -> payload key.
            let ss = try CryptoCore.dhSecret(staticKey, responderStatic)
            let m2 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: ss, transcript: transcript.digest)
            ck = m2.chainingKey

            let payloadStart = message.count
            try NoiseIK.appendSealed(payload, key: m2.messageKey, to: &message)
            transcript.mix(message[payloadStart..<message.count])

            let state = Initiator(
                suite: suite,
                staticKey: staticKey,
                responderStatic: responderStatic,
                staticPublicRaw: staticPublicRaw,
                responderStaticRaw: responderStaticRaw,
                ephemeral: ephemeral,
                mlkemEphemeral: mlkemBox,
                psk: psk,
                transcript: transcript,
                chainingKey: ck
            )
            return StartResult(state: state, message: message)
        }

        /// Consume msg2 from the responder. Returns the derived transport keys
        /// plus any responder payload. Throws on auth failure.
        consuming func receive(_ message: Data) throws -> (keys: TransportKeys, payload: Data) {
            var transcript = transcript
            var ck = chainingKey

            let mlkemCiphertextLen = suite.isHybridMLKEM ? EphemeralMLKEM768.ciphertextLength : 0
            guard message.count >= keyLength + mlkemCiphertextLen + PacketCodec.tagLength else {
                throw HandshakeError.malformedMessage
            }
            let base = message.startIndex
            let eRBytes = message[base..<(base + keyLength)]
            guard let eR = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: eRBytes) else {
                throw HandshakeError.malformedMessage
            }
            transcript.mix(eRBytes)

            // ee = DH(e_I, e_R) — matches responder's DH(e_R, e_I).
            let ee = try CryptoCore.dhSecret(ephemeral, eR)
            let m1 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: ee, transcript: transcript.digest)
            ck = m1.chainingKey

            // se = DH(s_I, e_R) — matches responder's DH(e_R, s_I).
            let se = try CryptoCore.dhSecret(staticKey, eR)
            let m2 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: se, transcript: transcript.digest)
            ck = m2.chainingKey
            var payloadKey = m2.messageKey

            var cursor = base + keyLength
            if suite.isHybridMLKEM {
                guard let mlkemEphemeral else { throw HandshakeError.unsupportedSuite }
                let ctEnd = cursor + mlkemCiphertextLen
                let ctSlice = message[cursor..<ctEnd]
                transcript.mix(ctSlice)
                let kemSecret = try EphemeralMLKEM768.decapsulate(
                    ciphertext: Data(ctSlice),
                    using: mlkemEphemeral
                )
                payloadKey = NoiseIK.mixSymmetricSecret(
                    kemSecret,
                    domain: NoiseIK.mlkemBindDomain,
                    chainingKey: &ck,
                    transcript: &transcript
                )
                cursor = ctEnd
            }

            if let psk {
                payloadKey = NoiseIK.mixSymmetricSecret(
                    psk,
                    domain: NoiseIK.pskBindDomain,
                    chainingKey: &ck,
                    transcript: &transcript
                )
            }

            let sealed = message[cursor...]
            let payload = try NoiseIK.openRaw(sealed, key: payloadKey)
            transcript.mix(sealed)

            let keys = CryptoCore.splitTransport(
                chainingKey: ck,
                transcript: transcript.digest,
                initiatorStaticRaw: staticPublicRaw,
                responderStaticRaw: responderStaticRaw
            )
            return (keys, payload)
        }
    }

    // MARK: - Responder

    /// Single-use state carried by the responder between receiving msg1 and
    /// sending msg2. Noncopyability enforces that each ephemeral key pair is
    /// consumed at most once.
    struct Responder: ~Copyable {
        let suite: NoiseSuite
        let staticKey: Curve25519.KeyAgreement.PrivateKey
        /// Initiator's authenticated static public key, recovered from msg1.
        let initiatorStatic: Curve25519.KeyAgreement.PublicKey
        /// Any payload the initiator carried in msg1.
        let initiatorPayload: Data

        fileprivate let staticPublicRaw: Data
        fileprivate let initiatorStaticRaw: Data
        fileprivate let ephemeral: Curve25519.KeyAgreement.PrivateKey
        fileprivate let initiatorEphemeral: Curve25519.KeyAgreement.PublicKey
        fileprivate let initiatorMLKEMEncapsulationKey: Data?
        fileprivate let psk: SymmetricKey?
        fileprivate var transcript: CryptoCore.Transcript
        fileprivate var chainingKey: SymmetricKey

        /// Consume msg1 with a single pinned initiator static key.
        static func receive(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            message: Data,
            expectedInitiator: Curve25519.KeyAgreement.PublicKey,
            suite explicitSuite: NoiseSuite? = nil,
            psk: SymmetricKey? = nil,
            outerHeader: Data = Data()
        ) throws -> Responder {
            try receive(
                staticKey: staticKey,
                message: message,
                allowedInitiators: CollectionOfOne(expectedInitiator),
                suite: explicitSuite,
                pskProvider: psk.map { fixed in { _ in fixed } },
                expectPSK: psk != nil || explicitSuite == .ik25519Psk2,
                outerHeader: outerHeader
            )
        }

        /// Single-pass fail-closed variant for responders pinning multiple
        /// authorized initiators: verifies `s_I` in constant time BEFORE
        /// `DH(s_R, s_I)`, payload decryption, or `MLKEM768` encapsulation.
        static func receive<Keys: Collection>(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            message: Data,
            allowedInitiators: Keys,
            suite explicitSuite: NoiseSuite? = nil,
            pskProvider: ((Curve25519.KeyAgreement.PublicKey) -> SymmetricKey?)? = nil,
            expectPSK: Bool = false,
            outerHeader: Data = Data()
        ) throws -> Responder where Keys.Element == Curve25519.KeyAgreement.PublicKey {
            guard !allowedInitiators.isEmpty else {
                throw HandshakeError.unauthorizedPeer
            }

            let suite = explicitSuite ?? (expectPSK ? .ik25519Psk2 : .ik25519)
            if suite == .ik25519 && expectPSK {
                throw HandshakeError.unsupportedSuite
            }
            if suite == .ik25519MLKEM768 && !NoiseSuite.supportsMLKEM768 {
                throw HandshakeError.unsupportedSuite
            }

            let mlkemKeyLen = suite.isHybridMLKEM ? EphemeralMLKEM768.encapsulationKeyLength : 0
            let sealedStaticLen = keyLength + PacketCodec.tagLength
            guard message.count >= keyLength + mlkemKeyLen + sealedStaticLen + PacketCodec.tagLength else {
                throw HandshakeError.malformedMessage
            }

            var (transcript, ck) = NoiseIK.initialState(for: suite, outerHeader: outerHeader)
            let staticPublicRaw = staticKey.publicKey.rawRepresentation

            // Symmetric with the initiator: bind this responder's own static
            // identity into the transcript before any ephemeral.
            transcript.mix(staticPublicRaw)

            let base = message.startIndex
            let eIBytes = message[base..<(base + keyLength)]
            guard let eI = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: eIBytes) else {
                throw HandshakeError.malformedMessage
            }
            transcript.mix(eIBytes)

            var cursor = base + keyLength
            let initiatorMLKEMKey: Data?
            if suite.isHybridMLKEM {
                let ekEnd = cursor + mlkemKeyLen
                let ekSlice = message[cursor..<ekEnd]
                transcript.mix(ekSlice)
                initiatorMLKEMKey = Data(ekSlice)
                cursor = ekEnd
            } else {
                initiatorMLKEMKey = nil
            }

            // es = DH(s_R, e_I) — matches initiator's DH(e_I, s_R).
            let es = try CryptoCore.dhSecret(staticKey, eI)
            let m1 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: es, transcript: transcript.digest)
            ck = m1.chainingKey

            let staticStart = cursor
            let sealedStatic = message[staticStart..<(staticStart + sealedStaticLen)]
            let sIBytes = try NoiseIK.openRaw(sealedStatic, key: m1.messageKey)
            guard let sI = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: sIBytes) else {
                throw HandshakeError.malformedMessage
            }
            let recoveredRaw = sI.rawRepresentation
            // Fail-closed constant-time pinning BEFORE DH(s_R, s_I), payload
            // decrypt, PSK lookup, or ML-KEM encapsulation.
            var authorized = false
            for allowed in allowedInitiators {
                if NoiseIK.constantTimeEqual(recoveredRaw, allowed.rawRepresentation) {
                    authorized = true
                }
            }
            guard authorized else {
                throw HandshakeError.unauthorizedPeer
            }
            transcript.mix(sealedStatic)

            let resolvedPSK: SymmetricKey?
            if expectPSK || suite == .ik25519Psk2 {
                resolvedPSK = pskProvider?(sI)
                guard let resolvedPSK else {
                    throw HandshakeError.missingPreSharedKey
                }
                guard resolvedPSK.bitCount == pskLength * 8 else {
                    throw HandshakeError.malformedMessage
                }
            } else {
                resolvedPSK = nil
            }

            // ss = DH(s_R, s_I) -> payload key.
            let ss = try CryptoCore.dhSecret(staticKey, sI)
            let m2 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: ss, transcript: transcript.digest)
            ck = m2.chainingKey

            let payloadStart = staticStart + sealedStaticLen
            let sealedPayload = message[payloadStart...]
            let payload = try NoiseIK.openRaw(sealedPayload, key: m2.messageKey)
            transcript.mix(sealedPayload)

            return Responder(
                suite: suite,
                staticKey: staticKey,
                initiatorStatic: sI,
                initiatorPayload: payload,
                staticPublicRaw: staticPublicRaw,
                initiatorStaticRaw: recoveredRaw,
                ephemeral: Curve25519.KeyAgreement.PrivateKey(),
                initiatorEphemeral: eI,
                initiatorMLKEMEncapsulationKey: initiatorMLKEMKey,
                psk: resolvedPSK,
                transcript: transcript,
                chainingKey: ck
            )
        }

        /// Build msg2 and derive the final transport keys, consuming this responder state.
        consuming func respond(payload: Data = Data()) throws -> (keys: TransportKeys, message: Data) {
            var transcript = transcript
            var ck = chainingKey

            let ePub = ephemeral.publicKey.rawRepresentation
            transcript.mix(ePub)

            // ee = DH(e_R, e_I).
            let ee = try CryptoCore.dhSecret(ephemeral, initiatorEphemeral)
            let m1 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: ee, transcript: transcript.digest)
            ck = m1.chainingKey

            // se = DH(e_R, s_I).
            let se = try CryptoCore.dhSecret(ephemeral, initiatorStatic)
            let m2 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: se, transcript: transcript.digest)
            ck = m2.chainingKey
            var payloadKey = m2.messageKey

            let mlkemCiphertext: Data?
            if suite.isHybridMLKEM {
                guard let ek = initiatorMLKEMEncapsulationKey else {
                    throw HandshakeError.malformedMessage
                }
                let encapsulated = try EphemeralMLKEM768.encapsulate(encapsulationKey: ek)
                transcript.mix(encapsulated.ciphertext)
                payloadKey = NoiseIK.mixSymmetricSecret(
                    encapsulated.sharedSecret,
                    domain: NoiseIK.mlkemBindDomain,
                    chainingKey: &ck,
                    transcript: &transcript
                )
                mlkemCiphertext = encapsulated.ciphertext
            } else {
                mlkemCiphertext = nil
            }

            if let psk {
                payloadKey = NoiseIK.mixSymmetricSecret(
                    psk,
                    domain: NoiseIK.pskBindDomain,
                    chainingKey: &ck,
                    transcript: &transcript
                )
            }

            var message = Data(
                capacity: keyLength + (mlkemCiphertext?.count ?? 0) + payload.count + PacketCodec.tagLength
            )
            message.append(ePub)
            if let mlkemCiphertext {
                message.append(mlkemCiphertext)
            }
            let payloadStart = message.count
            try NoiseIK.appendSealed(payload, key: payloadKey, to: &message)
            transcript.mix(message[payloadStart..<message.count])

            let keys = CryptoCore.splitTransport(
                chainingKey: ck,
                transcript: transcript.digest,
                initiatorStaticRaw: initiatorStaticRaw,
                responderStaticRaw: staticPublicRaw
            )
            return (keys, message)
        }
    }
}
