import Foundation
import CryptoKit

/// A simplified Noise IK handshake using CryptoKit primitives only.
///
/// "IK": the **I**nitiator already **K**nows the responder's static public key
/// (the user enters it once during pairing), and the initiator transmits its
/// own static key encrypted within the handshake. On success both sides derive
/// the same pair of directional transport keys (see ``TransportKeys``).
///
/// Message flow:
///
///   msg1  I -> R:  e_I (clear)  ||  AEAD( s_I )  ||  AEAD( payload )
///                  keyed by HKDF over DH(e_I, s_R) then DH(s_I, s_R),
///                  transcript-mixed.
///   msg2  R -> I:  e_R (clear)  ||  AEAD( payload )
///                  keyed by HKDF over DH(e_R, e_I) then DH(e_R, s_I).
///
/// After msg2 both sides split the chaining key into transport keys. The
/// responder's and initiator's static public keys are bound into the final
/// HKDF `info`, so a wrong `s_R` (initiator side) or a forged `s_I` (responder
/// side) makes an AEAD open fail and the handshake aborts — that is the mutual
/// authentication.
enum NoiseIK {

    static let protocolLabel = "Noise_IK_25519_ChaChaPoly_SHA256/blau-p2p-v1"

    enum HandshakeError: Error, Equatable {
        case decryptFailed   // wrong static key / tampered handshake message
        case malformedMessage
        case unauthorizedPeer // initiator static key not in the responder's allow-list
    }

    /// 32-byte X25519 public key length.
    static let keyLength = 32

    private static let initialProtocolDigest = SHA256.hash(data: Data(protocolLabel.utf8))
    private static let initialChainingKey = Data(initialProtocolDigest)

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

        let staticKey: Curve25519.KeyAgreement.PrivateKey
        let responderStatic: Curve25519.KeyAgreement.PublicKey
        fileprivate let staticPublicRaw: Data
        fileprivate let responderStaticRaw: Data
        fileprivate let ephemeral: Curve25519.KeyAgreement.PrivateKey
        fileprivate var transcript: CryptoCore.Transcript
        fileprivate var chainingKey: Data

        /// Build msg1. Returns the single-use handshake state plus wire bytes.
        static func start(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            responderStatic: Curve25519.KeyAgreement.PublicKey,
            payload: Data = Data()
        ) throws -> StartResult {
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            var transcript = CryptoCore.Transcript(initialDigest: NoiseIK.initialProtocolDigest)
            var ck = NoiseIK.initialChainingKey

            let staticPublicRaw = staticKey.publicKey.rawRepresentation
            let responderStaticRaw = responderStatic.rawRepresentation

            // Canonical Noise_IK mixes the pre-known responder static key into
            // the transcript hash before any ephemeral, so the transcript (a
            // legitimate channel-binding value) commits to the responder
            // identity from the start.
            transcript.mix(responderStaticRaw)

            // e_I in the clear; mix into transcript.
            let ePub = ephemeral.publicKey.rawRepresentation
            transcript.mix(ePub)

            let sealedStaticLen = keyLength + PacketCodec.tagLength
            var message = Data(capacity: keyLength + sealedStaticLen + payload.count + PacketCodec.tagLength)
            message.append(ePub)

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
                staticKey: staticKey,
                responderStatic: responderStatic,
                staticPublicRaw: staticPublicRaw,
                responderStaticRaw: responderStaticRaw,
                ephemeral: ephemeral,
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

            guard message.count >= keyLength + PacketCodec.tagLength else {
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

            let sealed = message[(base + keyLength)...]
            let payload = try NoiseIK.openRaw(sealed, key: m2.messageKey)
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
        let staticKey: Curve25519.KeyAgreement.PrivateKey
        /// Initiator's authenticated static public key, recovered from msg1.
        let initiatorStatic: Curve25519.KeyAgreement.PublicKey
        /// Any payload the initiator carried in msg1.
        let initiatorPayload: Data

        fileprivate let staticPublicRaw: Data
        fileprivate let initiatorStaticRaw: Data
        fileprivate let ephemeral: Curve25519.KeyAgreement.PrivateKey
        fileprivate let initiatorEphemeral: Curve25519.KeyAgreement.PublicKey
        fileprivate var transcript: CryptoCore.Transcript
        fileprivate var chainingKey: Data

        /// Consume msg1. Recovers and authenticates the initiator's static key
        /// and payload. Throws on auth failure (e.g. the initiator used the
        /// wrong responder static key, so `es` differs and the AEAD won't open).
        ///
        /// Raw Noise IK authenticates that *some* initiator possesses the static
        /// key it presents, but it cannot tell whether that initiator is the peer
        /// the user actually paired with. The caller MUST therefore supply an
        /// `expectedInitiator` key (or a non-empty `allowedInitiators` pin list)
        /// that checks the recovered initiator static key against the pinned peer;
        /// otherwise the responder would establish an authenticated session with
        /// any attacker who knows the responder's (out-of-band shared) static key.
        /// There is deliberately no accept-all overload: callers cannot construct
        /// a responder handshake without an explicit pin.
        static func receive(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            message: Data,
            expectedInitiator: Curve25519.KeyAgreement.PublicKey
        ) throws -> Responder {
            try receive(
                staticKey: staticKey,
                message: message,
                allowedInitiators: CollectionOfOne(expectedInitiator)
            )
        }

        /// Single-pass fail-closed variant for responders pinning multiple
        /// authorized initiators: performs `DH(s_R, e_I)`, HKDF, and AEAD decrypt
        /// of `s_I` once, checks `s_I` in constant time against every key in
        /// `allowedInitiators`, and only then finishes `DH(s_R, s_I)` and opens
        /// the handshake payload. An empty `allowedInitiators` list fails closed
        /// with `.unauthorizedPeer`.
        static func receive<Keys: Collection>(
            staticKey: Curve25519.KeyAgreement.PrivateKey,
            message: Data,
            allowedInitiators: Keys
        ) throws -> Responder where Keys.Element == Curve25519.KeyAgreement.PublicKey {
            guard !allowedInitiators.isEmpty else {
                throw HandshakeError.unauthorizedPeer
            }

            let sealedStaticLen = keyLength + PacketCodec.tagLength
            guard message.count >= keyLength + sealedStaticLen + PacketCodec.tagLength else {
                throw HandshakeError.malformedMessage
            }

            var transcript = CryptoCore.Transcript(initialDigest: NoiseIK.initialProtocolDigest)
            var ck = NoiseIK.initialChainingKey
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

            // es = DH(s_R, e_I) — matches initiator's DH(e_I, s_R).
            let es = try CryptoCore.dhSecret(staticKey, eI)
            let m1 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: es, transcript: transcript.digest)
            ck = m1.chainingKey

            let staticStart = base + keyLength
            let sealedStatic = message[staticStart..<(staticStart + sealedStaticLen)]
            let sIBytes = try NoiseIK.openRaw(sealedStatic, key: m1.messageKey)
            guard let sI = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: sIBytes) else {
                throw HandshakeError.malformedMessage
            }
            let recoveredRaw = sI.rawRepresentation
            // Reject unpinned initiators before doing any further work or
            // releasing transport keys. This closes the unknown-key-share /
            // spoofed-initiator gap that raw IK leaves open on the responder.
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

            // ss = DH(s_R, s_I) -> payload key.
            let ss = try CryptoCore.dhSecret(staticKey, sI)
            let m2 = CryptoCore.mixKey(chainingKey: ck, sharedSecret: ss, transcript: transcript.digest)
            ck = m2.chainingKey

            let payloadStart = staticStart + sealedStaticLen
            let sealedPayload = message[payloadStart...]
            let payload = try NoiseIK.openRaw(sealedPayload, key: m2.messageKey)
            transcript.mix(sealedPayload)

            return Responder(
                staticKey: staticKey,
                initiatorStatic: sI,
                initiatorPayload: payload,
                staticPublicRaw: staticPublicRaw,
                initiatorStaticRaw: recoveredRaw,
                ephemeral: Curve25519.KeyAgreement.PrivateKey(),
                initiatorEphemeral: eI,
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

            var message = Data(capacity: keyLength + payload.count + PacketCodec.tagLength)
            message.append(ePub)
            let payloadStart = message.count
            try NoiseIK.appendSealed(payload, key: m2.messageKey, to: &message)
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
