import CryptoKit
import Foundation

/// Canonical, bounded, peer-authenticated reachability advertisement.
///
/// Authenticated using an HKDF-SHA256 key derived from the ECDH shared secret of
/// the two already-pinned Curve25519 static keys with domain separation
/// `"blau-reachability-hint-v1"`. Neither Cloudflare nor `workers/rendezvous`
/// holds the static private keys, so neither can forge, alter, or redirect a
/// peer's advertised tunnel URL, direct endpoints, or relay hint.
struct SignedReachabilityHint: Equatable, Hashable, Sendable {
    static let currentVersion: UInt8 = 1
    static let domainSeparation = "blau-reachability-hint-v1"
    static let maxRawPayloadBytes = 4 * 1_024
    static let maxDirectEndpoints = 8
    static let maxEndpointLength = 256
    static let maxTunnelURLLength = 512
    static let maxRelayRoomHintLength = 128
    static let maxTTLSeconds: TimeInterval = 30 * 60
    static let maxClockSkewSeconds: TimeInterval = 5 * 60
    private static let compactSignatureByteCount = 1 + 8 + 8 + 32

    struct Payload: Codable, Equatable, Hashable, Sendable {
        let version: UInt8
        let peerPublicKey: String
        let tunnelURL: String?
        let directEndpoints: [String]
        let relayRoomHint: String?
        let issuedAt: Int64
        let expiresAt: Int64
    }

    enum ValidationError: Error, Equatable, LocalizedError, Sendable {
        case payloadTooLarge
        case malformedPayload
        case unsupportedVersion(UInt8)
        case invalidPeerPublicKey
        case peerKeyMismatch
        case invalidTunnelURL
        case tooManyEndpoints
        case invalidEndpoint(String)
        case invalidRelayRoomHint
        case emptyHint
        case invalidTimestampRange
        case ttlExceeded
        case expired
        case clockSkewExceeded
        case missingSignature
        case invalidMAC

        var errorDescription: String? {
            switch self {
            case .payloadTooLarge: return "Reachability hint exceeds maximum size."
            case .malformedPayload: return "Reachability hint is malformed."
            case .unsupportedVersion(let ver): return "Unsupported reachability hint version \(ver)."
            case .invalidPeerPublicKey: return "Reachability hint contains an invalid peer public key."
            case .peerKeyMismatch: return "Reachability hint signer does not match pinned peer."
            case .invalidTunnelURL: return "Reachability hint contains an invalid tunnel URL."
            case .tooManyEndpoints: return "Reachability hint lists too many direct endpoints."
            case .invalidEndpoint(let ep): return "Reachability hint contains invalid endpoint: \(ep)."
            case .invalidRelayRoomHint: return "Reachability hint contains an invalid relay room hint."
            case .emptyHint: return "Reachability hint must advertise at least one endpoint or hint."
            case .invalidTimestampRange: return "Reachability hint timestamps are invalid."
            case .ttlExceeded: return "Reachability hint TTL exceeds 30 minutes."
            case .expired: return "Reachability hint has expired."
            case .clockSkewExceeded: return "Reachability hint issue timestamp exceeds clock skew bound."
            case .missingSignature: return "Reachability hint is missing an authenticating signature."
            case .invalidMAC: return "Reachability hint MAC verification failed."
            }
        }
    }

    private struct WireEnvelope: Codable {
        let payload: Payload
        let mac: String
    }

    let payload: Payload
    let macBase64: String

    /// Returns a validated `wss://` tunnel URL suitable for `NoiseWebSocketClient`
    /// (normalizing `https://` to `wss://`), or `nil` when no tunnel URL is present.
    var webSocketTunnelURL: URL? {
        guard let raw = payload.tunnelURL,
              let validated = try? Self.validateTunnelURL(raw)
        else { return nil }
        guard var components = URLComponents(url: validated, resolvingAgainstBaseURL: false) else {
            return nil
        }
        if components.scheme?.lowercased() == "https" {
            components.scheme = "wss"
        }
        return components.url
    }

    /// Creates and authenticates a bounded reachability hint from `localKey` for `pinnedPeerKey`.
    static func sign(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedPeerKey: Curve25519.KeyAgreement.PublicKey,
        tunnelURL: String? = nil,
        directEndpoints: [String] = [],
        relayRoomHint: String? = nil,
        issuedAt: Date = Date(),
        ttl: TimeInterval = 15 * 60
    ) throws -> SignedReachabilityHint {
        guard ttl.isFinite, ttl > 0, ttl <= maxTTLSeconds else {
            throw ttl > maxTTLSeconds ? ValidationError.ttlExceeded : ValidationError.invalidTimestampRange
        }
        let issuedSeconds = Int64(floor(issuedAt.timeIntervalSince1970))
        let expiresSeconds = issuedSeconds + Int64(floor(ttl))
        let payload = Payload(
            version: currentVersion,
            peerPublicKey: localKey.publicKey.rawRepresentation.base64EncodedString(),
            tunnelURL: tunnelURL,
            directEndpoints: directEndpoints,
            relayRoomHint: relayRoomHint,
            issuedAt: issuedSeconds,
            expiresAt: expiresSeconds
        )
        try validatePayloadStructure(payload, now: issuedAt)
        let mac = try computeMAC(
            for: payload,
            localKey: localKey,
            remoteKey: pinnedPeerKey
        )
        let hint = SignedReachabilityHint(
            payload: payload,
            macBase64: mac.base64EncodedString()
        )
        let encoded = try hint.encode()
        guard encoded.count <= maxRawPayloadBytes else {
            throw ValidationError.payloadTooLarge
        }
        return hint
    }

    /// Serializes the hint to a bounded JSON document (`<= 4 KiB`).
    func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(WireEnvelope(payload: payload, mac: macBase64))
        guard data.count <= Self.maxRawPayloadBytes else {
            throw ValidationError.payloadTooLarge
        }
        return data
    }

    /// Enforces byte ceilings BEFORE JSON decoding, then validates structure,
    /// expiry/TTL/skew bounds, pinned peer identity, and constant-time HMAC-SHA256.
    static func decodeAndVerify(
        _ data: Data,
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedPeerKey: Curve25519.KeyAgreement.PublicKey,
        now: Date = Date()
    ) throws -> SignedReachabilityHint {
        guard !data.isEmpty else { throw ValidationError.malformedPayload }
        guard data.count <= maxRawPayloadBytes else { throw ValidationError.payloadTooLarge }
        guard let envelope = try? JSONDecoder().decode(WireEnvelope.self, from: data) else {
            throw ValidationError.malformedPayload
        }
        let hint = SignedReachabilityHint(payload: envelope.payload, macBase64: envelope.mac)
        try hint.verify(localKey: localKey, pinnedPeerKey: pinnedPeerKey, now: now)
        return hint
    }

    func verify(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedPeerKey: Curve25519.KeyAgreement.PublicKey,
        now: Date = Date()
    ) throws {
        try Self.validatePayloadStructure(payload, now: now)

        guard let signerKey = DeviceIdentity.parsePeerPublicKey(payload.peerPublicKey) else {
            throw ValidationError.invalidPeerPublicKey
        }
        let signerRaw = signerKey.rawRepresentation
        let pinnedRaw = pinnedPeerKey.rawRepresentation
        let localRaw = localKey.publicKey.rawRepresentation

        // Fail-closed: signer must match the pinned peer and must never be a self-reflection.
        guard Self.constantTimeEqual(signerRaw, pinnedRaw),
              !Self.constantTimeEqual(signerRaw, localRaw)
        else {
            throw ValidationError.peerKeyMismatch
        }

        guard macBase64.utf8.count == 44,
              let suppliedMAC = Data(base64Encoded: macBase64),
              suppliedMAC.count == 32,
              suppliedMAC.base64EncodedString() == macBase64
        else {
            throw ValidationError.invalidMAC
        }

        let expectedMAC = try Self.computeMAC(
            for: payload,
            localKey: localKey,
            remoteKey: pinnedPeerKey
        )
        guard Self.constantTimeEqual(suppliedMAC, expectedMAC) else {
            throw ValidationError.invalidMAC
        }
    }

    // MARK: - Compact SignalingRoom Wire Representation

    /// Packs `tunnelURL` (when present) and `directEndpoints` into the bounded
    /// `directEndpoints` array (`<= 8` entries) accepted by `workers/rendezvous`.
    func signalingDirectEndpoints() throws -> [String] {
        var entries: [String] = []
        if let tunnelURL = payload.tunnelURL {
            entries.append(tunnelURL)
        }
        entries.append(contentsOf: payload.directEndpoints)
        guard entries.count <= Self.maxDirectEndpoints else {
            throw ValidationError.tooManyEndpoints
        }
        return entries
    }

    /// Encodes `version(1) | issuedAt(8 BE) | expiresAt(8 BE) | mac(32)` as a
    /// 66-character base64url token compatible with `workers/rendezvous`
    /// `SIGNATURE_RE` (`^[A-Za-z0-9+/_-]{1,256}={0,2}$`).
    func signalingSignature() throws -> String {
        guard let mac = Data(base64Encoded: macBase64), mac.count == 32 else {
            throw ValidationError.invalidMAC
        }
        var raw = Data(capacity: Self.compactSignatureByteCount)
        raw.append(payload.version)
        Self.appendInt64(payload.issuedAt, to: &raw)
        Self.appendInt64(payload.expiresAt, to: &raw)
        raw.append(mac)
        return raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Reconstructs and cryptographically verifies a `SignedReachabilityHint` from
    /// fields returned by `SignalingClient.PeerEndpoint`.
    static func verifyFromSignaling(
        peerPublicKey: String,
        directEndpoints: [String],
        signature: String?,
        relayHint: String?,
        localKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedPeerKey: Curve25519.KeyAgreement.PublicKey,
        now: Date = Date()
    ) throws -> SignedReachabilityHint {
        guard let signature, !signature.isEmpty else {
            throw ValidationError.missingSignature
        }
        guard signature.utf8.count <= 256,
              directEndpoints.count <= maxDirectEndpoints
        else {
            throw ValidationError.payloadTooLarge
        }
        guard let rawSig = decodeBase64URL(signature),
              rawSig.count == compactSignatureByteCount
        else {
            throw ValidationError.invalidMAC
        }

        let version = rawSig[rawSig.startIndex]
        let issuedAt = readInt64(rawSig, offset: 1)
        let expiresAt = readInt64(rawSig, offset: 9)
        let mac = rawSig[(rawSig.startIndex + 17)..<(rawSig.startIndex + compactSignatureByteCount)]

        var tunnelURL: String?
        var hostEndpoints: [String] = []
        for entry in directEndpoints {
            let lowered = entry.lowercased()
            if lowered.hasPrefix("wss://") || lowered.hasPrefix("https://") {
                guard tunnelURL == nil else {
                    throw ValidationError.invalidTunnelURL
                }
                tunnelURL = entry
            } else {
                hostEndpoints.append(entry)
            }
        }

        let payload = Payload(
            version: version,
            peerPublicKey: peerPublicKey,
            tunnelURL: tunnelURL,
            directEndpoints: hostEndpoints,
            relayRoomHint: relayHint,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
        let hint = SignedReachabilityHint(payload: payload, macBase64: mac.base64EncodedString())
        try hint.verify(localKey: localKey, pinnedPeerKey: pinnedPeerKey, now: now)
        return hint
    }

    // MARK: - Validation & Crypto

    private static func validatePayloadStructure(_ payload: Payload, now: Date) throws {
        guard payload.version == currentVersion else {
            throw ValidationError.unsupportedVersion(payload.version)
        }
        guard DeviceIdentity.parsePeerPublicKey(payload.peerPublicKey) != nil else {
            throw ValidationError.invalidPeerPublicKey
        }
        guard payload.directEndpoints.count <= maxDirectEndpoints else {
            throw ValidationError.tooManyEndpoints
        }
        if let tunnelURL = payload.tunnelURL {
            _ = try validateTunnelURL(tunnelURL)
        }
        for endpoint in payload.directEndpoints {
            guard isValidDirectEndpoint(endpoint) else {
                throw ValidationError.invalidEndpoint(endpoint)
            }
        }
        if let relayRoomHint = payload.relayRoomHint {
            guard isValidRelayRoomHint(relayRoomHint) else {
                throw ValidationError.invalidRelayRoomHint
            }
        }
        guard payload.tunnelURL != nil
            || !payload.directEndpoints.isEmpty
            || payload.relayRoomHint != nil
        else {
            throw ValidationError.emptyHint
        }

        guard payload.expiresAt > payload.issuedAt else {
            throw ValidationError.invalidTimestampRange
        }
        let ttl = TimeInterval(payload.expiresAt - payload.issuedAt)
        guard ttl <= maxTTLSeconds else {
            throw ValidationError.ttlExceeded
        }
        let nowSeconds = now.timeIntervalSince1970
        guard TimeInterval(payload.expiresAt) > nowSeconds else {
            throw ValidationError.expired
        }
        guard TimeInterval(payload.issuedAt) <= nowSeconds + maxClockSkewSeconds else {
            throw ValidationError.clockSkewExceeded
        }
    }

    static func validateTunnelURL(_ raw: String) throws -> URL {
        guard !raw.isEmpty,
              raw.utf8.count <= maxTunnelURLLength,
              raw.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }),
              !raw.contains("@"),
              !raw.contains("#"),
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let host = components.host,
              !host.isEmpty
        else {
            throw ValidationError.invalidTunnelURL
        }
        if let port = components.port, !(1...65_535).contains(port) {
            throw ValidationError.invalidTunnelURL
        }
        return url
    }

    static func isValidDirectEndpoint(_ endpoint: String) -> Bool {
        guard !endpoint.isEmpty,
              endpoint.utf8.count <= maxEndpointLength,
              endpoint.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }),
              !endpoint.contains("@"),
              !endpoint.contains("/"),
              !endpoint.contains("?"),
              !endpoint.contains("#")
        else {
            return false
        }
        let host: Substring
        let portString: Substring
        if endpoint.hasPrefix("[") {
            guard let closeBracket = endpoint.firstIndex(of: "]") else { return false }
            let afterBracket = endpoint.index(after: closeBracket)
            guard afterBracket < endpoint.endIndex,
                  endpoint[afterBracket] == ":"
            else { return false }
            host = endpoint[endpoint.index(after: endpoint.startIndex)..<closeBracket]
            portString = endpoint[endpoint.index(after: afterBracket)...]
            guard host.contains(":") else { return false }
        } else {
            guard let colon = endpoint.lastIndex(of: ":") else { return false }
            host = endpoint[..<colon]
            portString = endpoint[endpoint.index(after: colon)...]
            guard !host.contains(":") else { return false }
        }
        guard !host.isEmpty,
              let port = UInt16(portString),
              port > 0
        else {
            return false
        }
        return true
    }

    private static func isValidRelayRoomHint(_ hint: String) -> Bool {
        guard !hint.isEmpty, hint.utf8.count <= maxRelayRoomHintLength else { return false }
        return hint.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (48...57).contains(v)
                || (65...90).contains(v)
                || (97...122).contains(v)
                || v == 95
                || v == 46
                || v == 58
                || v == 47
                || v == 45
        }
    }

    private static func deriveMACKey(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        remoteKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> SymmetricKey {
        let shared = try CryptoCore.dhSecret(localKey, remoteKey)
        let localRaw = localKey.publicKey.rawRepresentation
        let remoteRaw = remoteKey.rawRepresentation
        var salt = Data(capacity: 64)
        if localRaw.lexicographicallyPrecedes(remoteRaw) {
            salt.append(localRaw)
            salt.append(remoteRaw)
        } else {
            salt.append(remoteRaw)
            salt.append(localRaw)
        }
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data(domainSeparation.utf8),
            outputByteCount: 32
        )
    }

    private static func computeMAC(
        for payload: Payload,
        localKey: Curve25519.KeyAgreement.PrivateKey,
        remoteKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        guard let signerKey = DeviceIdentity.parsePeerPublicKey(payload.peerPublicKey) else {
            throw ValidationError.invalidPeerPublicKey
        }
        let macKey = try deriveMACKey(localKey: localKey, remoteKey: remoteKey)
        let canonical = canonicalBytes(for: payload, signerPublicRaw: signerKey.rawRepresentation)
        let code = HMAC<SHA256>.authenticationCode(for: canonical, using: macKey)
        return Data(code)
    }

    private static func canonicalBytes(for payload: Payload, signerPublicRaw: Data) -> Data {
        var buffer = Data(capacity: 256)
        buffer.append(contentsOf: domainSeparation.utf8)
        buffer.append(payload.version)
        buffer.append(signerPublicRaw)
        appendInt64(payload.issuedAt, to: &buffer)
        appendInt64(payload.expiresAt, to: &buffer)
        appendOptionalString(payload.tunnelURL, to: &buffer)
        appendUInt32(UInt32(payload.directEndpoints.count), to: &buffer)
        for endpoint in payload.directEndpoints {
            appendLengthPrefixedString(endpoint, to: &buffer)
        }
        appendOptionalString(payload.relayRoomHint, to: &buffer)
        return buffer
    }

    private static func appendOptionalString(_ value: String?, to data: inout Data) {
        if let value {
            data.append(1)
            appendLengthPrefixedString(value, to: &data)
        } else {
            data.append(0)
        }
    }

    private static func appendLengthPrefixedString(_ value: String, to data: inout Data) {
        let utf8 = Data(value.utf8)
        appendUInt32(UInt32(utf8.count), to: &data)
        data.append(utf8)
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendInt64(_ value: Int64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readInt64(_ data: Data, offset: Int) -> Int64 {
        data.withUnsafeBytes { raw in
            var value: Int64 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 8)]))
            }
            return Int64(bigEndian: value)
        }
    }

    private static func decodeBase64URL(_ text: String) -> Data? {
        guard !text.isEmpty,
              text.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return (48...57).contains(v)
                      || (65...90).contains(v)
                      || (97...122).contains(v)
                      || v == 43
                      || v == 47
                      || v == 45
                      || v == 95
                      || v == 61
              })
        else {
            return nil
        }
        var standard = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            standard.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: standard)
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
}
