import Foundation
import CryptoKit

/// Low-level crypto primitives for the peer-to-peer secure channel.
///
/// Everything here is cross-platform (CryptoKit only — no UIKit/AppKit) and
/// pure value-layer so it can be unit-tested without sockets. The handshake and
/// transport layers build on these helpers; this file deliberately knows
/// nothing about packets, sockets, or the connection state machine.
enum CryptoCore {
    typealias Direction = TransportDirection

    private static let mixKeyLabel = Array("blau-p2p mixkey".utf8)
    private static let splitLabel = Array("blau-p2p split v1".utf8)
    private static let rekeyLabel = Array("blau-p2p rekey v1".utf8)
    private static let emptySalt = Data()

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

    // MARK: - HKDF chaining (zeroized SymmetricKey chainingKey)

    /// Mix a DH output directly from a `SharedSecret` into the zeroized
    /// `SymmetricKey` chaining key without intermediate `Data` copies.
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
                sharedSecret.hkdfDerivedSymmetricKey(
                    using: SHA256.self,
                    salt: salt,
                    sharedInfo: UnsafeRawBufferPointer(buffer),
                    outputByteCount: 64
                )
            }
        }
        return splitMixKeyOutput(okm)
    }

    /// Mix a `SymmetricKey` (per-pair PSK for `Noise_IKpsk2` or ephemeral
    /// `MLKEM768` shared secret) into the zeroized `SymmetricKey` chaining key.
    static func mixKey(
        chainingKey: SymmetricKey,
        inputKeyMaterial: SymmetricKey,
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
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: inputKeyMaterial,
                    salt: salt,
                    info: UnsafeRawBufferPointer(buffer),
                    outputByteCount: 64
                )
            }
        }
        return splitMixKeyOutput(okm)
    }

    /// Mix a `SymmetricKey` into the zeroized chaining key using a `Data` transcript.
    static func mixKey(
        chainingKey: SymmetricKey,
        inputKeyMaterial: SymmetricKey,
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
            return chainingKey.withUnsafeBytes { salt in
                HKDF<SHA256>.deriveKey(
                    inputKeyMaterial: inputKeyMaterial,
                    salt: salt,
                    info: UnsafeRawBufferPointer(buffer),
                    outputByteCount: 64
                )
            }
        }
        return splitMixKeyOutput(okm)
    }

    /// Computes a non-invertible transcript commitment for a mixed secret
    /// (PSK or ML-KEM-768 shared secret) so the secret is bound into both the
    /// chaining key and the running handshake transcript without placing raw
    /// secret bytes in the hash buffer.
    static func secretTranscriptCommitment(
        key: SymmetricKey,
        domain: [UInt8],
        transcript: SHA256Digest
    ) -> Data {
        var auth = HMAC<SHA256>(key: key)
        auth.update(data: domain)
        transcript.withUnsafeBytes { auth.update(data: $0) }
        return Data(auth.finalize())
    }

    /// Backward-compatible `Data` chaining-key overload delegating to `SymmetricKey`.
    static func mixKey(
        chainingKey: Data,
        sharedSecret: SharedSecret,
        transcript: SHA256Digest
    ) -> (chainingKey: Data, messageKey: SymmetricKey) {
        let mixed = mixKey(
            chainingKey: SymmetricKey(data: chainingKey),
            sharedSecret: sharedSecret,
            transcript: transcript
        )
        return (mixed.chainingKey.withUnsafeBytes { Data($0) }, mixed.messageKey)
    }

    /// Mix a DH output into the running chaining key, returning the next
    /// chaining key plus a fresh AEAD key.
    static func mixKey(
        chainingKey: Data,
        input: Data,
        transcript: Data
    ) -> (chainingKey: Data, messageKey: SymmetricKey) {
        let mixed = mixKey(
            chainingKey: SymmetricKey(data: chainingKey),
            inputKeyMaterial: SymmetricKey(data: input),
            transcript: transcript
        )
        return (mixed.chainingKey.withUnsafeBytes { Data($0) }, mixed.messageKey)
    }

    /// In-band zero-stall symmetric transport ratcheting using HKDF-SHA256 label
    /// `"blau-p2p rekey v1"`. Derives a fresh directional 256-bit ChaChaPoly key
    /// and 96-bit base nonce for `epoch`, preserving forward secrecy across epochs.
    static func rekey(
        key: SymmetricKey,
        baseNonce: Data,
        epoch: UInt64,
        direction: TransportDirection
    ) -> (key: SymmetricKey, baseNonce: Data) {
        precondition(baseNonce.count == 12, "base nonce must be 12 bytes")
        let infoCount = rekeyLabel.count + 1 + MemoryLayout<UInt64>.size
        let okm = withUnsafeTemporaryAllocation(byteCount: infoCount, alignment: 1) { buffer in
            var offset = 0
            rekeyLabel.withUnsafeBytes { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + rekeyLabel.count)]).copyMemory(from: src)
            }
            offset += rekeyLabel.count
            buffer.storeBytes(of: direction.rawValue, toByteOffset: offset, as: UInt8.self)
            offset += 1
            var epochBE = epoch.bigEndian
            withUnsafeBytes(of: &epochBE) { src in
                UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + 8)]).copyMemory(from: src)
            }
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: key,
                salt: baseNonce,
                info: UnsafeRawBufferPointer(buffer),
                outputByteCount: 44
            )
        }
        return okm.withUnsafeBytes { raw in
            let nextKey = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0..<32]))
            let nextNonce = Data(raw[32..<44])
            return (nextKey, nextNonce)
        }
    }

    /// Stack-`BaseNonce` overload of `rekey(key:baseNonce:epoch:direction:)`.
    static func rekey(
        key: SymmetricKey,
        baseNonce: PacketCodec.BaseNonce,
        epoch: UInt64,
        direction: TransportDirection
    ) -> (key: SymmetricKey, baseNonce: PacketCodec.BaseNonce) {
        let rotated = rekey(
            key: key,
            baseNonce: baseNonce.rawBytes,
            epoch: epoch,
            direction: direction
        )
        return (rotated.key, PacketCodec.BaseNonce(rotated.baseNonce))
    }

    /// Final split from a zeroized `SymmetricKey` chaining key. Both static
    /// public keys and the full transcript are bound into `info`.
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
        transcript: SHA256Digest,
        initiatorStaticRaw: Data,
        responderStaticRaw: Data
    ) -> TransportKeys {
        splitTransport(
            chainingKey: SymmetricKey(data: chainingKey),
            transcript: transcript,
            initiatorStaticRaw: initiatorStaticRaw,
            responderStaticRaw: responderStaticRaw
        )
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

    private static func splitMixKeyOutput(
        _ okm: SymmetricKey
    ) -> (chainingKey: SymmetricKey, messageKey: SymmetricKey) {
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
            let nI2R = Data(raw[64..<76])
            let nR2I = Data(raw[76..<88])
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
struct TransportKeys: Equatable, Sendable {
    let initiatorToResponderKey: SymmetricKey
    let responderToInitiatorKey: SymmetricKey
    let initiatorToResponderBaseNonce: Data
    let responderToInitiatorBaseNonce: Data
}
