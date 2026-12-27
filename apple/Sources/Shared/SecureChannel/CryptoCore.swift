import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Low-level crypto primitives for the peer-to-peer secure channel.
///
/// Everything here is cross-platform (CryptoKit only — no UIKit/AppKit) and
/// pure value-layer so it can be unit-tested without sockets. The handshake and
/// transport layers build on these helpers; this file deliberately knows
/// nothing about packets, sockets, or the connection state machine.
enum CryptoCore {
    private static let mixKeyLabel = Array("blau-p2p mixkey".utf8)
    private static let splitLabel = Array("blau-p2p split v1".utf8)
    private static let emptySalt = Data()

    enum Direction: UInt8, Sendable {
        case initiatorToResponder = 0, responderToInitiator = 1
        var opposite: Self { self == .initiatorToResponder ? .responderToInitiator : .initiatorToResponder }
    }

    static func rekey(key: SymmetricKey, baseNonce: BaseNonce, epoch: UInt64, direction: Direction) -> (SymmetricKey, BaseNonce) {
        var info = Data("blau-p2p rekey v1".utf8)
        info.append(direction.rawValue)
        withUnsafeBytes(of: epoch.bigEndian) { info.append(contentsOf: $0) }
        let material = baseNonce.withBytes(counter: 0) { salt in
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(salt), info: info, outputByteCount: 44)
        }
        return material.withUnsafeBytes { raw in
            (SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[..<32])), BaseNonce(UnsafeRawBufferPointer(rebasing: raw[32..<44])))
        }
    }

    // MARK: - Transcript hashing

    /// A running SHA-256 transcript hash. The Noise-style handshake "mixes" each
    /// public element (ephemeral keys, ciphertexts) into this hash so that the
    /// final key derivation is bound to the exact bytes both sides observed. Any
    /// divergence (tampering, wrong key) yields different transport keys and an
    /// AEAD open failure.
    struct Transcript {
        private(set) var digest: SHA256Digest

        var hash: Data { Data(digest) }

        /// Seed the transcript with a precomputed initial digest.
        init(initialDigest: SHA256Digest) {
            self.digest = initialDigest
        }

        /// Seed the transcript with a fixed protocol label so unrelated
        /// protocols can never collide on the same derived material.
        init(protocolLabel: String) {
            self.digest = SHA256.hash(data: Data(protocolLabel.utf8))
        }

        /// Fold a chunk of bytes into the transcript: `h = SHA256(h || data)`.
        mutating func mix<D: DataProtocol>(_ data: D) {
            var hasher = SHA256()
            digest.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
            digest = hasher.finalize()
        }
    }

    // MARK: - Diffie-Hellman

    /// Thrown when an X25519 agreement produces an all-zero shared secret,
    /// which indicates a low-order/contributory-behaviour attack (a peer-chosen
    /// ephemeral that cancels that DH's contribution to the chaining key).
    struct InvalidPublicKeyError: Error {}

    /// X25519 ECDH shared secret validated against low-order points in constant
    /// time without copying the secret out of CryptoKit.
    static func dhSecret(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey,
        _ publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> SharedSecret {
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        let isAllZero = shared.withUnsafeBytes { raw -> Bool in
            var acc: UInt8 = 0
            for byte in raw { acc |= byte }
            return acc == 0
        }
        guard !isAllZero else { throw InvalidPublicKeyError() }
        return shared
    }

    /// X25519 ECDH shared secret as raw bytes.
    ///
    /// CryptoKit accepts low-order points and does not itself reject an all-zero
    /// shared secret, so we reject it here in constant time. An all-zero output
    /// means the peer forced the DH contribution to a known value, removing that
    /// exchange's contribution to forward secrecy / key agreement.
    static func dh(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey,
        _ publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        try dhSecret(privateKey, publicKey).withUnsafeBytes { Data($0) }
    }

    // MARK: - HKDF chaining

    static func mixKey(chainingKey: SymmetricKey, inputKeyMaterial: SymmetricKey, transcript: SHA256Digest) -> (chainingKey: SymmetricKey, messageKey: SymmetricKey) {
        let info = Data(mixKeyLabel) + Data(transcript)
        let output = chainingKey.withUnsafeBytes { salt in
            HKDF<SHA256>.deriveKey(inputKeyMaterial: inputKeyMaterial, salt: salt, info: info, outputByteCount: 64)
        }
        return splitMixKeyOutput(output)
    }

    /// Mix a DH output directly from a `SharedSecret` into the running chaining
    /// key without intermediate `Data` / `SymmetricKey` copies.
    static func mixKey(
        chainingKey: SymmetricKey,
        sharedSecret: SharedSecret,
        transcript: SHA256Digest
    ) -> (chainingKey: SymmetricKey, messageKey: SymmetricKey) {
        let infoCount = mixKeyLabel.count + SHA256.byteCount
        let okm = withUnsafeTemporaryAllocation(byteCount: infoCount, alignment: 1) { buffer in
            mixKeyLabel.withUnsafeBytes { label in
                UnsafeMutableRawBufferPointer(rebasing: buffer[0..<mixKeyLabel.count]).copyMemory(from: label)
            }
            transcript.withUnsafeBytes { hash in
                UnsafeMutableRawBufferPointer(rebasing: buffer[mixKeyLabel.count..<infoCount]).copyMemory(from: hash)
            }
            return chainingKey.withUnsafeBytes { salt in
                sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                     sharedInfo: UnsafeRawBufferPointer(buffer), outputByteCount: 64)
            }
        }
        return splitMixKeyOutput(okm)
    }

    /// Mix a DH output into the running chaining key, returning the next
    /// chaining key plus a fresh AEAD key. This is the Noise `MixKey` step:
    /// `(ck', k) = HKDF(ck, dh, info)` split into two 32-byte halves.
    ///
    /// The transcript hash is folded into `info` so the derived AEAD key is
    /// authenticated against everything seen so far.
    static func mixKey(
        chainingKey: Data,
        input: Data,
        transcript: Data
    ) -> (chainingKey: SymmetricKey, messageKey: SymmetricKey) {
        let infoCount = mixKeyLabel.count + transcript.count
        let okm = withUnsafeTemporaryAllocation(byteCount: infoCount, alignment: 1) { buffer in
            mixKeyLabel.withUnsafeBytes { label in
                UnsafeMutableRawBufferPointer(rebasing: buffer[0..<mixKeyLabel.count]).copyMemory(from: label)
            }
            transcript.withUnsafeBytes { hash in
                UnsafeMutableRawBufferPointer(rebasing: buffer[mixKeyLabel.count..<infoCount]).copyMemory(from: hash)
            }
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: input),
                salt: chainingKey,
                info: UnsafeRawBufferPointer(buffer),
                outputByteCount: 64
            )
        }
        return splitMixKeyOutput(okm)
    }

    /// Final split: derive the two directional transport keys and their 96-bit
    /// base nonces from the finished chaining key. Both static public keys and
    /// the full transcript are bound into `info`, so a wrong static key on
    /// either side produces different keys and the first transport (or the
    /// handshake AEAD) fails to open — that is the authentication guarantee.
    static func splitTransport(
        chainingKey: SymmetricKey,
        transcript: SHA256Digest,
        initiatorStaticRaw: Data,
        responderStaticRaw: Data
    ) -> TransportKeys {
        let labelCount = splitLabel.count
        let hashCount = SHA256.byteCount
        let initCount = initiatorStaticRaw.count
        let respCount = responderStaticRaw.count
        let infoCount = labelCount + hashCount + initCount + respCount

        let okm = withUnsafeTemporaryAllocation(byteCount: infoCount, alignment: 1) { buffer in
            var offset = 0
            splitLabel.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + labelCount)]).copyMemory(from: src)
            }
            offset += labelCount
            transcript.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + hashCount)]).copyMemory(from: src)
            }
            offset += hashCount
            initiatorStaticRaw.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + initCount)]).copyMemory(from: src)
            }
            offset += initCount
            responderStaticRaw.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + respCount)]).copyMemory(from: src)
            }
            // 2 keys (32 each) + 2 base nonces (12 each) = 88 bytes.
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: chainingKey,
                salt: emptySalt,
                info: UnsafeRawBufferPointer(buffer),
                outputByteCount: 88
            )
        }
        return splitTransportOutput(okm)
    }

    static func splitTransport(
        chainingKey: Data,
        transcript: Data,
        initiatorStatic: Curve25519.KeyAgreement.PublicKey,
        responderStatic: Curve25519.KeyAgreement.PublicKey
    ) -> TransportKeys {
        let initiatorRaw = initiatorStatic.rawRepresentation
        let responderRaw = responderStatic.rawRepresentation
        let infoCount = splitLabel.count + transcript.count + initiatorRaw.count + responderRaw.count

        let okm = withUnsafeTemporaryAllocation(byteCount: infoCount, alignment: 1) { buffer in
            var offset = 0
            splitLabel.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + splitLabel.count)]).copyMemory(from: src)
            }
            offset += splitLabel.count
            transcript.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + transcript.count)]).copyMemory(from: src)
            }
            offset += transcript.count
            initiatorRaw.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + initiatorRaw.count)]).copyMemory(from: src)
            }
            offset += initiatorRaw.count
            responderRaw.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + responderRaw.count)]).copyMemory(from: src)
            }
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: chainingKey),
                salt: emptySalt,
                info: UnsafeRawBufferPointer(buffer),
                outputByteCount: 88
            )
        }
        return splitTransportOutput(okm)
    }

    private static func splitMixKeyOutput(_ okm: SymmetricKey) -> (chainingKey: SymmetricKey, messageKey: SymmetricKey) {
        okm.withUnsafeBytes { raw in
            let newCK = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0..<32]))
            let mk = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[32..<64]))
            return (newCK, mk)
        }
    }

    private static func splitTransportOutput(_ okm: SymmetricKey) -> TransportKeys {
        okm.withUnsafeBytes { raw in
            let kI2R = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0..<32]))
            let kR2I = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[32..<64]))
            let nI2R = BaseNonce(UnsafeRawBufferPointer(rebasing: raw[64..<76]))
            let nR2I = BaseNonce(UnsafeRawBufferPointer(rebasing: raw[76..<88]))
            return TransportKeys(
                initiatorToResponderKey: kI2R,
                responderToInitiatorKey: kR2I,
                initiatorToResponderBaseNonce: nI2R,
                responderToInitiatorBaseNonce: nR2I
            )
        }
    }
}

/// The two directional transport keys + base nonces produced by the handshake.
struct TransportKeys: Equatable {
    let initiatorToResponderKey: SymmetricKey
    let responderToInitiatorKey: SymmetricKey
    let initiatorToResponderBaseNonce: BaseNonce
    let responderToInitiatorBaseNonce: BaseNonce
}

/// The 96-bit per-direction base nonce, decoded once when the handshake completes.
struct BaseNonce: Equatable, Sendable {
    let hi: UInt32
    let lo: UInt64

    init(_ bytes: UnsafeRawBufferPointer) {
        precondition(bytes.count == 12)
        hi = UInt32(bigEndian: bytes.loadUnaligned(as: UInt32.self))
        lo = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
    }

    func withBytes<R>(counter: UInt64, _ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try withUnsafeTemporaryAllocation(byteCount: 12, alignment: 4) { bytes in
            bytes.storeBytes(of: hi.bigEndian, as: UInt32.self)
            bytes.storeBytes(of: (lo ^ counter).bigEndian, toByteOffset: 4, as: UInt64.self)
            return try body(UnsafeRawBufferPointer(bytes))
        }
    }
}
