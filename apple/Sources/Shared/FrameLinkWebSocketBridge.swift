import Darwin
import Foundation

/// Logical channel discriminator multiplexed inside an E2EE `NoiseWebSocketSession`.
enum FrameLinkBridgeChannel: UInt8, Equatable, Hashable, Sendable {
    /// Copilot mirroring / kneeboard / dashboard packets (`FrameProtocol.Packet`).
    case frameLink = 0x01
    /// Walkie companion control and workspace sync (`SyncMessage`).
    case walkieSync = 0x02
    /// Drone RPC/terminal/tool envelopes (validated encoded `DroneEnvelope` bytes).
    case droneEnvelope = 0x03
}

enum FrameLinkBridgeError: Error, Equatable, LocalizedError, Sendable {
    case invalidVersion(UInt8)
    case unknownChannel(UInt8)
    case emptyPayload
    case payloadTooLarge(Int)
    case encodeFailed
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .invalidVersion(let version):
            return "Unsupported bridge wire version \(version)."
        case .unknownChannel(let raw):
            return "Unknown bridge channel tag \(raw)."
        case .emptyPayload:
            return "Bridge payload must not be empty."
        case .payloadTooLarge(let count):
            return "Bridge payload of \(count) bytes exceeds 1 MiB ceiling."
        case .encodeFailed:
            return "Failed to encode bridge payload."
        case .decodeFailed:
            return "Failed to decode bridge payload."
        }
    }
}

/// Decoded application message carried over an encrypted `NoiseWebSocketSession`.
enum FrameLinkBridgeMessage: Sendable {
    case frameLink(FrameProtocol.Packet)
    case walkieSync(SyncMessage)
    case droneEnvelope(Data)
}

/// Bounded framing codec (`version(1) | channel(1) | payload`) enforcing strict
/// size ceilings (`<= 1 MiB` total frame) before decoding any untrusted bytes.
enum FrameLinkBridgeCodec {
    static let wireVersion: UInt8 = 0x01
    static let headerLength = 2
    static let maxWireBytes = NoiseWebSocketTransportLimits.maxPlaintextBytes
    static let maxPayloadBytes = maxWireBytes - headerLength

    static func encode(_ message: FrameLinkBridgeMessage) throws -> Data {
        let channel: FrameLinkBridgeChannel
        let payload: Data
        switch message {
        case .frameLink(let packet):
            channel = .frameLink
            payload = FrameProtocol.encode(packet)
            guard !payload.isEmpty else { throw FrameLinkBridgeError.encodeFailed }
        case .walkieSync(let sync):
            channel = .walkieSync
            do {
                payload = try sync.encodeWire(using: JSONEncoder())
            } catch {
                throw FrameLinkBridgeError.encodeFailed
            }
        case .droneEnvelope(let raw):
            channel = .droneEnvelope
            payload = raw
        }
        return try pack(channel: channel, payload: payload)
    }

    static func encodeDroneEnvelope<T>(
        _ envelope: T,
        using encoder: (T) throws -> Data
    ) throws -> Data {
        let raw: Data
        do {
            raw = try encoder(envelope)
        } catch {
            throw FrameLinkBridgeError.encodeFailed
        }
        return try pack(channel: .droneEnvelope, payload: raw)
    }

    static func encodeCodableDroneEnvelope<T: Encodable>(_ envelope: T) throws -> Data {
        try encodeDroneEnvelope(envelope) { value in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(value)
        }
    }

    static func decode(_ data: Data) throws -> FrameLinkBridgeMessage {
        guard data.count <= maxWireBytes else {
            throw FrameLinkBridgeError.payloadTooLarge(data.count)
        }
        guard data.count > headerLength else {
            throw FrameLinkBridgeError.emptyPayload
        }
        let base = data.startIndex
        let version = data[base]
        guard version == wireVersion else {
            throw FrameLinkBridgeError.invalidVersion(version)
        }
        let rawChannel = data[base + 1]
        guard let channel = FrameLinkBridgeChannel(rawValue: rawChannel) else {
            throw FrameLinkBridgeError.unknownChannel(rawChannel)
        }
        let payload = data[(base + headerLength)..<data.endIndex]
        guard !payload.isEmpty, payload.count <= maxPayloadBytes else {
            throw FrameLinkBridgeError.payloadTooLarge(payload.count)
        }

        switch channel {
        case .frameLink:
            guard let packet = FrameProtocol.decode(payload) else {
                throw FrameLinkBridgeError.decodeFailed
            }
            return .frameLink(packet)
        case .walkieSync:
            do {
                let message = try SyncMessage.decodeWire(payload, using: JSONDecoder())
                return .walkieSync(message)
            } catch {
                throw FrameLinkBridgeError.decodeFailed
            }
        case .droneEnvelope:
            return .droneEnvelope(Data(payload))
        }
    }

    static func decodeDroneEnvelope<T>(
        _ payload: Data,
        using decoder: (Data) throws -> T
    ) throws -> T {
        guard !payload.isEmpty else { throw FrameLinkBridgeError.emptyPayload }
        guard payload.count <= maxPayloadBytes else {
            throw FrameLinkBridgeError.payloadTooLarge(payload.count)
        }
        do {
            return try decoder(payload)
        } catch {
            throw FrameLinkBridgeError.decodeFailed
        }
    }

    static func decodeCodableDroneEnvelope<T: Decodable>(
        _ type: T.Type,
        from payload: Data
    ) throws -> T {
        try decodeDroneEnvelope(payload) { raw in
            try JSONDecoder().decode(type, from: raw)
        }
    }

    private static func pack(channel: FrameLinkBridgeChannel, payload: Data) throws -> Data {
        guard !payload.isEmpty else { throw FrameLinkBridgeError.emptyPayload }
        guard payload.count <= maxPayloadBytes else {
            throw FrameLinkBridgeError.payloadTooLarge(payload.count)
        }
        var wire = Data(capacity: headerLength + payload.count)
        wire.append(wireVersion)
        wire.append(channel.rawValue)
        wire.append(payload)
        return wire
    }
}

/// Zero-trust E2EE bridge multiplexing Copilot (`FrameProtocol.Packet`), Walkie
/// (`SyncMessage`), and Drone (`DroneEnvelope`) payloads over a `NoiseWebSocketSession`
/// (Cloudflare Tunnel PQ or `workers/rendezvous` binary room fallback).
actor FrameLinkWebSocketBridge {
    let session: NoiseWebSocketSession

    init(session: NoiseWebSocketSession) {
        self.session = session
    }

    func send(_ packet: FrameProtocol.Packet) async throws {
        let encoded = try FrameLinkBridgeCodec.encode(.frameLink(packet))
        let packetType: PacketCodec.PacketType
        switch packet {
        case .sample, .jpeg:
            packetType = .bestEffortBlob
        default:
            packetType = .reliableControl
        }
        try await session.send(encoded, type: packetType)
    }

    func send(_ message: SyncMessage) async throws {
        let encoded = try FrameLinkBridgeCodec.encode(.walkieSync(message))
        try await session.send(encoded, type: .reliableControl)
    }

    func sendDronePayload(_ encodedEnvelope: Data) async throws {
        let encoded = try FrameLinkBridgeCodec.encode(.droneEnvelope(encodedEnvelope))
        try await session.send(encoded, type: .reliableControl)
    }

    func sendDroneEnvelope<T: Sendable>(
        _ envelope: T,
        encode: @Sendable (T) throws -> Data
    ) async throws {
        let encoded = try FrameLinkBridgeCodec.encodeDroneEnvelope(envelope, using: encode)
        try await session.send(encoded, type: .reliableControl)
    }

    func sendCodableDroneEnvelope<T: Encodable & Sendable>(_ envelope: T) async throws {
        let encoded = try FrameLinkBridgeCodec.encodeCodableDroneEnvelope(envelope)
        try await session.send(encoded, type: .reliableControl)
    }

    func receive() async throws -> FrameLinkBridgeMessage {
        let inbound = try await session.receive()
        return try FrameLinkBridgeCodec.decode(inbound.plaintext)
    }

    func close() async {
        await session.close()
    }
}

// MARK: - WAN Route Candidate Resolution

/// Ordered route priority shared by Walkie, Copilot, and Drones:
/// `loopback > lan > tailnet > directPublic > tunnel > relay`.
enum WANRouteKind: Int, Comparable, Codable, Hashable, Sendable, CaseIterable {
    case loopback = 0
    case lan = 1
    case tailnet = 2
    case directPublic = 3
    case tunnel = 4
    case relay = 5

    static func < (lhs: WANRouteKind, rhs: WANRouteKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct WANRouteCandidate: Equatable, Hashable, Sendable {
    enum Target: Equatable, Hashable, Sendable {
        case hostPort(host: String, port: UInt16)
        case tunnelURL(URL)
        case relayRoom(roomHint: String, relayBaseURL: URL?)
    }

    let kind: WANRouteKind
    let target: Target
    let sourceLabel: String
}

/// Resolves and orders reachability candidates from a verified `SignedReachabilityHint`
/// plus optional locally discovered or edge-observed endpoints.
enum WANRouteResolver {
    private static let tailscaleIPv4Prefix: UInt32 = 0x6440_0000
    private static let tailscaleIPv4Mask: UInt32 = 0xFFC0_0000
    private static let tailscaleIPv6Prefix: [UInt8] = [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]

    static func resolve(
        hint: SignedReachabilityHint,
        observedPublicEndpoint: (ip: String, port: UInt16)? = nil,
        localEndpoints: [(host: String, port: UInt16)] = [],
        relayBaseURL: URL? = nil
    ) -> [WANRouteCandidate] {
        var candidates: [WANRouteCandidate] = []
        var seenTargets = Set<WANRouteCandidate.Target>()

        func appendIfUnique(_ candidate: WANRouteCandidate) {
            if seenTargets.insert(candidate.target).inserted {
                candidates.append(candidate)
            }
        }

        for local in localEndpoints where local.port > 0 && !local.host.isEmpty {
            let normalizedHost = normalizeHost(local.host)
            let kind = classifyHost(normalizedHost)
            appendIfUnique(WANRouteCandidate(
                kind: kind,
                target: .hostPort(host: normalizedHost, port: local.port),
                sourceLabel: "local"
            ))
        }

        for rawEndpoint in hint.payload.directEndpoints {
            guard let parsed = parseHostPort(rawEndpoint) else { continue }
            let kind = classifyHost(parsed.host)
            appendIfUnique(WANRouteCandidate(
                kind: kind,
                target: .hostPort(host: parsed.host, port: parsed.port),
                sourceLabel: "signed-hint"
            ))
        }

        if let observed = observedPublicEndpoint,
           observed.port > 0,
           !observed.ip.isEmpty {
            let normalizedHost = normalizeHost(observed.ip)
            let kind = classifyHost(normalizedHost)
            appendIfUnique(WANRouteCandidate(
                kind: kind,
                target: .hostPort(host: normalizedHost, port: observed.port),
                sourceLabel: "observed-edge"
            ))
        }

        if let tunnelURL = hint.webSocketTunnelURL {
            appendIfUnique(WANRouteCandidate(
                kind: .tunnel,
                target: .tunnelURL(tunnelURL),
                sourceLabel: "cloudflare-tunnel"
            ))
        }

        if let relayRoomHint = hint.payload.relayRoomHint {
            appendIfUnique(WANRouteCandidate(
                kind: .relay,
                target: .relayRoom(roomHint: relayRoomHint, relayBaseURL: relayBaseURL),
                sourceLabel: "rendezvous-relay"
            ))
        }

        return candidates.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.kind != rhs.element.kind {
                    return lhs.element.kind < rhs.element.kind
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    static func parseHostPort(_ endpoint: String) -> (host: String, port: UInt16)? {
        guard SignedReachabilityHint.isValidDirectEndpoint(endpoint) else { return nil }
        if endpoint.hasPrefix("[") {
            guard let close = endpoint.firstIndex(of: "]") else { return nil }
            let host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
            let portIndex = endpoint.index(close, offsetBy: 2)
            guard let port = UInt16(endpoint[portIndex...]), port > 0 else { return nil }
            return (normalizeHost(host), port)
        }
        guard let colon = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colon])
        guard let port = UInt16(endpoint[endpoint.index(after: colon)...]), port > 0 else {
            return nil
        }
        return (normalizeHost(host), port)
    }

    static func classifyHost(_ rawHost: String) -> WANRouteKind {
        let host = normalizeHost(rawHost).lowercased()
        if host == "localhost" { return .loopback }

        var v4 = in_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            if (value & 0xFF00_0000) == 0x7F00_0000 { return .loopback }
            if (value & tailscaleIPv4Mask) == tailscaleIPv4Prefix { return .tailnet }
            if (value & 0xFF00_0000) == 0x0A00_0000
                || (value & 0xFFF0_0000) == 0xAC10_0000
                || (value & 0xFFFF_0000) == 0xC0A8_0000
                || (value & 0xFFFF_0000) == 0xA9FE_0000 {
                return .lan
            }
            return .directPublic
        }

        var v6 = in6_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.count == 16 {
                if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                    return .loopback
                }
                if Array(bytes.prefix(tailscaleIPv6Prefix.count)) == tailscaleIPv6Prefix {
                    return .tailnet
                }
                let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
                let isULA = (bytes[0] & 0xFE) == 0xFC
                if isLinkLocal || isULA {
                    return .lan
                }
            }
            return .directPublic
        }

        if host.hasSuffix(".local") { return .lan }
        if host.hasSuffix(".ts.net") { return .tailnet }
        return .directPublic
    }

    private static func normalizeHost(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        if let percent = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<percent])
        }
        return trimmed
    }
}
