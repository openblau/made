import CryptoKit
import Foundation

/// Negotiated Noise handshake suite for peer-to-peer and Drone channels.
///
/// Carried in the clear 14-byte `BLAUDRONEPQ1` outer suite prefix (which is
/// also mixed into the Noise transcript hash so tampering or downgrade fails
/// authentication). Legacy v1 peers send unprefixed raw `msg1` records, which
/// decode as `.ik25519`.
enum NoiseSuite: UInt8, CaseIterable, Codable, Equatable, Hashable, Sendable {
    /// Classical Noise IK (`Noise_IK_25519_ChaChaPoly_SHA256/blau-p2p-v1`).
    case ik25519 = 0x01
    /// Tier 1 PQC: Noise IKpsk2 (`Noise_IKpsk2_25519_ChaChaPoly_SHA256/blau-p2p-v2`).
    case ik25519Psk2 = 0x02
    /// Tier 2 PQC: 1-RTT Hybrid X25519 + ML-KEM-768
    /// (`Noise_IKpsk2_25519+MLKEM768_ChaChaPoly_SHA256/blau-p2p-v2`).
    case ik25519MLKEM768 = 0x03

    var protocolLabel: String {
        switch self {
        case .ik25519:
            "Noise_IK_25519_ChaChaPoly_SHA256/blau-p2p-v1"
        case .ik25519Psk2:
            "Noise_IKpsk2_25519_ChaChaPoly_SHA256/blau-p2p-v2"
        case .ik25519MLKEM768:
            "Noise_IKpsk2_25519+MLKEM768_ChaChaPoly_SHA256/blau-p2p-v2"
        }
    }

    /// Short KEX identifier surfaced in `DroneHello`, transport diagnostics,
    /// `drone status`, `drone controllers`, and `drone doctor`.
    var kexIdentifier: String {
        switch self {
        case .ik25519: "x25519"
        case .ik25519Psk2: "x25519-psk2"
        case .ik25519MLKEM768: "x25519+mlkem768"
        }
    }

    func kexIdentifier(hasPSK: Bool) -> String {
        switch self {
        case .ik25519: "x25519"
        case .ik25519Psk2: "x25519-psk2"
        case .ik25519MLKEM768: hasPSK ? "x25519+mlkem768+psk2" : "x25519+mlkem768"
        }
    }

    /// True for Tier 1 (`Noise_IKpsk2`) and Tier 2 (`X25519+ML-KEM-768`).
    var isPostQuantum: Bool {
        switch self {
        case .ik25519: false
        case .ik25519Psk2, .ik25519MLKEM768: true
        }
    }

    var isHybridMLKEM: Bool {
        self == .ik25519MLKEM768
    }

    /// Runtime availability of Apple CryptoKit `MLKEM768`, gated on
    /// `#available(macOS 26, iOS 26, *)` so the macOS 15 floor stays buildable.
    static var supportsMLKEM768: Bool {
        if #available(macOS 26, iOS 26, *) {
            return true
        }
        return false
    }

    static func defaultNegotiatedSuite(
        hasPSK: Bool,
        requirePostQuantum: Bool = false
    ) throws -> NoiseSuite {
        if supportsMLKEM768 {
            return .ik25519MLKEM768
        }
        if hasPSK {
            return .ik25519Psk2
        }
        if requirePostQuantum {
            throw NoiseIK.HandshakeError.postQuantumRequired
        }
        return .ik25519
    }
}

/// Pre-handshake outer protocol/suite prefix (`BLAUDRONEPQ1`) dispatched before
/// Noise decryption so peers can negotiate PQ KEX without blocking inside
/// encrypted `DroneHello`, while preserving raw v1 `msg1` backwards compatibility.
///
/// Layout (14 bytes):
///   bytes 0..11:  "BLAUDRONEPQ1" (12 B)
///   byte 12:      NoiseSuite.rawValue (1 B)
///   byte 13:      flags (bit 0 = hasPSK; bits 1..7 reserved, must be 0)
enum NoiseSuiteWire {
    static let magic = Data("BLAUDRONEPQ1".utf8)
    static let headerLength = 14
    static let flagHasPSK: UInt8 = 1 << 0
    private static let allowedFlagsMask: UInt8 = flagHasPSK

    struct UnwrappedRecord: Equatable, Sendable {
        let suite: NoiseSuite
        let hasPSK: Bool
        let isPrefixed: Bool
        let outerHeader: Data
        let payload: Data
    }

    static func isPrefixed(_ record: Data) -> Bool {
        record.count >= magic.count && record.starts(with: magic)
    }

    static func encodeHeader(suite: NoiseSuite, hasPSK: Bool) throws -> Data {
        switch suite {
        case .ik25519:
            guard !hasPSK else { throw NoiseIK.HandshakeError.unsupportedSuite }
        case .ik25519Psk2:
            guard hasPSK else { throw NoiseIK.HandshakeError.missingPreSharedKey }
        case .ik25519MLKEM768:
            break
        }
        var header = Data(capacity: headerLength)
        header.append(magic)
        header.append(suite.rawValue)
        header.append(hasPSK ? flagHasPSK : 0)
        return header
    }

    static func wrap(_ payload: Data, suite: NoiseSuite, hasPSK: Bool) throws -> Data {
        let header = try encodeHeader(suite: suite, hasPSK: hasPSK)
        var framed = Data(capacity: header.count + payload.count)
        framed.append(header)
        framed.append(payload)
        return framed
    }

    static func unwrap(_ record: Data) throws -> UnwrappedRecord {
        guard isPrefixed(record) else {
            return UnwrappedRecord(
                suite: .ik25519,
                hasPSK: false,
                isPrefixed: false,
                outerHeader: Data(),
                payload: record
            )
        }
        guard record.count > headerLength else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        let base = record.startIndex
        let rawSuite = record[base + magic.count]
        let flags = record[base + magic.count + 1]
        guard let suite = NoiseSuite(rawValue: rawSuite),
              (flags & ~allowedFlagsMask) == 0
        else {
            throw NoiseIK.HandshakeError.unsupportedSuite
        }
        let hasPSK = (flags & flagHasPSK) != 0
        switch suite {
        case .ik25519:
            guard !hasPSK else { throw NoiseIK.HandshakeError.malformedMessage }
        case .ik25519Psk2:
            guard hasPSK else { throw NoiseIK.HandshakeError.missingPreSharedKey }
        case .ik25519MLKEM768:
            break
        }
        let headerEnd = base + headerLength
        return UnwrappedRecord(
            suite: suite,
            hasPSK: hasPSK,
            isPrefixed: true,
            outerHeader: Data(record[base..<headerEnd]),
            payload: Data(record[headerEnd...])
        )
    }
}

/// Availability-isolated wrapper around Apple CryptoKit `MLKEM768` so `NoiseIK`
/// compiles cleanly on the macOS 15 deployment floor while executing real
/// NIST FIPS 203 `ML-KEM-768` encapsulation/decapsulation on macOS 26+ / iOS 26+.
enum EphemeralMLKEM768 {
    static let encapsulationKeyLength = 1_184
    static let ciphertextLength = 1_088
    static let sharedSecretLength = 32

    /// Type-erased single-use holder for `MLKEM768.PrivateKey` avoiding stored
    /// property availability leakage on `NoiseIK.Initiator`.
    final class PrivateKeyBox: @unchecked Sendable {
        fileprivate let storage: Any

        fileprivate init(storage: Any) {
            self.storage = storage
        }
    }

    static func generateKeyPair() throws -> (privateBox: PrivateKeyBox, encapsulationKey: Data) {
        guard #available(macOS 26, iOS 26, *) else {
            throw NoiseIK.HandshakeError.unsupportedSuite
        }
        let privateKey = try MLKEM768.PrivateKey()
        let publicRaw = privateKey.publicKey.rawRepresentation
        guard publicRaw.count == encapsulationKeyLength else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        return (PrivateKeyBox(storage: privateKey), publicRaw)
    }

    static func encapsulate(
        encapsulationKey: Data
    ) throws -> (ciphertext: Data, sharedSecret: SymmetricKey) {
        guard #available(macOS 26, iOS 26, *) else {
            throw NoiseIK.HandshakeError.unsupportedSuite
        }
        guard encapsulationKey.count == encapsulationKeyLength else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        let publicKey: MLKEM768.PublicKey
        do {
            publicKey = try MLKEM768.PublicKey(rawRepresentation: encapsulationKey)
        } catch {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        let encapsulated = try publicKey.encapsulate()
        guard encapsulated.encapsulated.count == ciphertextLength else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        return (encapsulated.encapsulated, encapsulated.sharedSecret)
    }

    static func decapsulate(
        ciphertext: Data,
        using privateBox: PrivateKeyBox
    ) throws -> SymmetricKey {
        guard #available(macOS 26, iOS 26, *) else {
            throw NoiseIK.HandshakeError.unsupportedSuite
        }
        guard ciphertext.count == ciphertextLength,
              let privateKey = privateBox.storage as? MLKEM768.PrivateKey
        else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        do {
            return try privateKey.decapsulate(ciphertext)
        } catch {
            throw NoiseIK.HandshakeError.decryptFailed
        }
    }

    static func isValidEncapsulationKey(_ data: Data) -> Bool {
        guard data.count == encapsulationKeyLength else { return false }
        if #available(macOS 26, iOS 26, *) {
            return (try? MLKEM768.PublicKey(rawRepresentation: data)) != nil
        }
        return true
    }
}

/// Supported algorithm tags for versioned `v2:<alg>:<base64>` peer key records.
enum PublicKeyAlgorithm: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case x25519 = "x25519"
    case x25519MLKEM768 = "x25519+mlkem768"

    var expectedRawByteCount: Int {
        switch self {
        case .x25519: NoiseIK.keyLength
        case .x25519MLKEM768: NoiseIK.keyLength + EphemeralMLKEM768.encapsulationKeyLength
        }
    }
}

/// Parsed peer public key pin supporting both strict canonical v1 32-byte
/// X25519 base64 records and versioned algorithm-tagged `v2:<alg>:<base64>` records.
struct VersionedPublicKeyRecord: Equatable, Hashable, Sendable {
    static let v2Prefix = "v2:"

    let version: UInt8
    let algorithm: PublicKeyAlgorithm
    let x25519PublicKeyRaw: Data
    let mlkem768PublicKeyRaw: Data?
    let canonicalString: String

    var x25519PublicKey: Curve25519.KeyAgreement.PublicKey {
        // Guaranteed valid by `parse` / `init`.
        try! Curve25519.KeyAgreement.PublicKey(rawRepresentation: x25519PublicKeyRaw)
    }

    /// Parses either a v1 32-byte base64 X25519 key or a `v2:<alg>:<base64>` key
    /// record. When `requireCanonicalBase64` is true, rejects non-canonical padding
    /// or alternate whitespace inside the base64 payload.
    static func parse(
        _ raw: String,
        requireCanonicalBase64: Bool = false
    ) -> VersionedPublicKeyRecord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix(v2Prefix) {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "v2" else { return nil }
            let algString = String(parts[1])
            let base64Part = String(parts[2])
            guard let algorithm = PublicKeyAlgorithm(rawValue: algString),
                  !base64Part.isEmpty,
                  let decoded = Data(base64Encoded: base64Part),
                  decoded.count == algorithm.expectedRawByteCount
            else { return nil }
            let canonicalBase64 = decoded.base64EncodedString()
            if requireCanonicalBase64 && canonicalBase64 != base64Part {
                return nil
            }
            let x25519Raw = Data(decoded.prefix(NoiseIK.keyLength))
            guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: x25519Raw)) != nil else {
                return nil
            }
            let mlkemRaw: Data?
            switch algorithm {
            case .x25519:
                mlkemRaw = nil
            case .x25519MLKEM768:
                let tail = Data(decoded.dropFirst(NoiseIK.keyLength))
                guard EphemeralMLKEM768.isValidEncapsulationKey(tail) else { return nil }
                mlkemRaw = tail
            }
            return VersionedPublicKeyRecord(
                version: 2,
                algorithm: algorithm,
                x25519PublicKeyRaw: x25519Raw,
                mlkem768PublicKeyRaw: mlkemRaw,
                canonicalString: "v2:\(algorithm.rawValue):\(canonicalBase64)"
            )
        }

        // Strict v1 32-byte X25519 pin (reject colons or algorithm prefixes).
        guard !trimmed.contains(":"),
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == NoiseIK.keyLength,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: decoded)) != nil
        else { return nil }
        let canonicalBase64 = decoded.base64EncodedString()
        if requireCanonicalBase64 && canonicalBase64 != trimmed {
            return nil
        }
        return VersionedPublicKeyRecord(
            version: 1,
            algorithm: .x25519,
            x25519PublicKeyRaw: decoded,
            mlkem768PublicKeyRaw: nil,
            canonicalString: canonicalBase64
        )
    }

    static func encodeV2(x25519: Curve25519.KeyAgreement.PublicKey) -> String {
        "v2:\(PublicKeyAlgorithm.x25519.rawValue):\(x25519.rawRepresentation.base64EncodedString())"
    }

    static func encodeV2Hybrid(
        x25519: Curve25519.KeyAgreement.PublicKey,
        mlkem768PublicKeyRaw: Data
    ) throws -> String {
        guard EphemeralMLKEM768.isValidEncapsulationKey(mlkem768PublicKeyRaw) else {
            throw NoiseIK.HandshakeError.malformedMessage
        }
        var combined = Data(capacity: PublicKeyAlgorithm.x25519MLKEM768.expectedRawByteCount)
        combined.append(x25519.rawRepresentation)
        combined.append(mlkem768PublicKeyRaw)
        return "v2:\(PublicKeyAlgorithm.x25519MLKEM768.rawValue):\(combined.base64EncodedString())"
    }
}
