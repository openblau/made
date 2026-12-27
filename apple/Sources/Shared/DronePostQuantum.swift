import CryptoKit
import Foundation

/// Policy governing Post-Quantum Cryptography negotiation and anti-downgrade
/// enforcement on Drone sessions (hooked by `DRONE-REX-25` MDM policy).
struct DronePostQuantumPolicy: Equatable, Sendable {
    static let requirePostQuantumEnvironmentKey = "BLAU_DRONE_REQUIRE_PQC"

    /// When `true`, refuses classical X25519-only handshakes (`.ik25519`) with
    /// zero silent downgrade.
    var requirePostQuantum: Bool
    /// Optional explicit suite preference (primarily for diagnostics and tests).
    var preferredSuite: NoiseSuite?
    /// Legacy classical fallback flag; strictly ignored (`false`) whenever
    /// `requirePostQuantum == true`.
    var allowLegacyClassicalFallback: Bool

    static let `default` = DronePostQuantumPolicy(
        requirePostQuantum: false,
        preferredSuite: nil,
        allowLegacyClassicalFallback: false
    )

    static let strictPostQuantum = DronePostQuantumPolicy(
        requirePostQuantum: true,
        preferredSuite: nil,
        allowLegacyClassicalFallback: false
    )

    init(
        requirePostQuantum: Bool = false,
        preferredSuite: NoiseSuite? = nil,
        allowLegacyClassicalFallback: Bool = false
    ) {
        self.requirePostQuantum = requirePostQuantum
        self.preferredSuite = preferredSuite
        self.allowLegacyClassicalFallback = requirePostQuantum ? false : allowLegacyClassicalFallback
    }

    static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DronePostQuantumPolicy {
        let raw = (environment[requirePostQuantumEnvironmentKey] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let required = raw == "1" || raw == "true" || raw == "yes"
        return DronePostQuantumPolicy(requirePostQuantum: required)
    }

    /// Selects the outbound `NoiseSuite` while enforcing `requirePostQuantum`
    /// with zero silent downgrade.
    func resolveOutboundSuite(hasPSK: Bool) throws -> NoiseSuite {
        if let preferredSuite {
            if requirePostQuantum && !preferredSuite.isPostQuantum {
                throw NoiseIK.HandshakeError.postQuantumRequired
            }
            switch preferredSuite {
            case .ik25519:
                return .ik25519
            case .ik25519Psk2:
                guard hasPSK else { throw NoiseIK.HandshakeError.missingPreSharedKey }
                return .ik25519Psk2
            case .ik25519MLKEM768:
                if NoiseSuite.supportsMLKEM768 {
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
        return try NoiseSuite.defaultNegotiatedSuite(
            hasPSK: hasPSK,
            requirePostQuantum: requirePostQuantum
        )
    }

    /// Validates an inbound unwrapped pre-handshake suite against policy before
    /// executing `DroneHandshake.accept`.
    func validateInboundSuite(_ suite: NoiseSuite, hasPSK: Bool) throws {
        if requirePostQuantum && !suite.isPostQuantum {
            throw NoiseIK.HandshakeError.postQuantumRequired
        }
        switch suite {
        case .ik25519:
            guard !hasPSK else { throw NoiseIK.HandshakeError.malformedMessage }
        case .ik25519Psk2:
            guard hasPSK else { throw NoiseIK.HandshakeError.missingPreSharedKey }
        case .ik25519MLKEM768:
            guard NoiseSuite.supportsMLKEM768 else {
                throw requirePostQuantum
                    ? NoiseIK.HandshakeError.postQuantumRequired
                    : NoiseIK.HandshakeError.unsupportedSuite
            }
        }
    }
}

/// Live cryptographic & rekeying diagnostics for an authenticated Drone connection.
struct DroneTransportSecuritySnapshot: Codable, Equatable, Sendable {
    let kex: String
    let postQuantum: Bool
    let usesPreSharedKey: Bool
    let usesPacketV2: Bool
    let sendEpoch: UInt64
    let receiveEpoch: UInt64
    let rekeyCount: UInt64

    var activeEpoch: UInt64 {
        max(sendEpoch, receiveEpoch)
    }
}

extension DroneFleetEnrollment {
    private static let pairPSKInfoDomain = Data("blau-drone-psk-v1".utf8)
    private static let pairPSKSaltDomain = Data("blau-drone-psk-salt-v1".utf8)

    /// Derives a 32-byte per-pair symmetric PSK via HKDF-SHA256 from a
    /// `blau-drone-enroll-v2:` / pairing bundle secret for Tier 1 `Noise_IKpsk2`
    /// (and Tier 1+2 defense-in-depth with `MLKEM768`).
    static func derivePairPreSharedKey(
        enrollmentSecret: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID? = nil,
        controllerNonce: Data? = nil,
        workerNonce: Data? = nil
    ) throws -> SymmetricKey {
        guard enrollmentSecret.count == enrollmentKeyLength,
              controllerPublicKey.count == NoiseIK.keyLength,
              workerPublicKey.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }

        if let controllerNonce {
            guard controllerNonce.count == NoiseIK.keyLength,
                  let workerNonce,
                  workerNonce.count == NoiseIK.keyLength
            else { throw DronePairingError.invalidAnnouncement }
        } else if workerNonce != nil {
            throw DronePairingError.invalidAnnouncement
        }

        var salt = Data()
        salt.reserveCapacity(pairPSKSaltDomain.count + 2 * NoiseIK.keyLength)
        salt.append(pairPSKSaltDomain)
        if let controllerNonce, let workerNonce {
            salt.append(controllerNonce)
            salt.append(workerNonce)
        }

        var info = Data()
        info.reserveCapacity(pairPSKInfoDomain.count + 2 * NoiseIK.keyLength + 32)
        info.append(pairPSKInfoDomain)
        info.append(controllerPublicKey)
        info.append(workerPublicKey)
        withUnsafeBytes(of: controllerID.rawValue.uuid) { info.append(contentsOf: $0) }
        if let workerID {
            withUnsafeBytes(of: workerID.rawValue.uuid) { info.append(contentsOf: $0) }
        }

        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: enrollmentSecret),
            salt: salt,
            info: info,
            outputByteCount: NoiseIK.pskLength
        )
    }

    /// Convenience helper deriving the deterministic 32-byte per-pair PSK directly
    /// from a `blau-drone-enroll-v2:` (or v1) enrollment token and a worker's
    /// X25519 public key.
    static func derivePairPreSharedKey(
        fromEnrollmentToken rawToken: String,
        workerPublicKey: Curve25519.KeyAgreement.PublicKey,
        workerID: DronePeerID? = nil,
        now: Date = Date(),
        expectedHostBindings: [String]? = nil
    ) throws -> SymmetricKey {
        let token = try decodeToken(
            rawToken,
            now: now,
            expectedHostBindings: expectedHostBindings
        )
        return try derivePairPreSharedKey(
            enrollmentSecret: token.enrollmentKey,
            controllerPublicKey: token.controllerPublicKey,
            workerPublicKey: workerPublicKey.rawRepresentation,
            controllerID: token.controllerID,
            workerID: workerID
        )
    }
}

extension DroneHello {
    func withSecurityStatus(kex: String, postQuantum: Bool) -> DroneHello {
        DroneHello(
            supportedVersions: supportedVersions,
            capabilities: capabilities,
            selectedVersion: selectedVersion,
            displayName: displayName,
            hostName: hostName,
            hardwareModel: hardwareModel,
            processor: processor,
            resumptionToken: resumptionToken,
            sessionResumed: sessionResumed,
            negotiatedKex: kex,
            postQuantum: postQuantum
        )
    }
}
