import Darwin
import Foundation

enum DroneAddressKind: String, Codable, Equatable, Hashable, Sendable {
    case tailscaleIPv4 = "tailscale_ipv4"
    case tailscaleIPv6 = "tailscale_ipv6"
    case magicDNS = "magic_dns"
    case lanHost = "lan_host"

    var isTailscale: Bool {
        switch self {
        case .tailscaleIPv4, .tailscaleIPv6, .magicDNS: true
        case .lanHost: false
        }
    }

    /// Both LAN and Tailscale WAN connections traverse the same Noise-encrypted TCP path (§10).
    var usesNoiseTCPTransport: Bool { true }
}

struct DroneResolvedEndpoint: Codable, Equatable, Hashable, Sendable {
    let host: String
    let port: UInt16
    let addressKind: DroneAddressKind

    private enum CodingKeys: String, CodingKey {
        case host
        case port
        case addressKind = "address_kind"
    }

    /// Normalizes into `DroneEndpoint.hostPort` so Pilot uses the identical
    /// Noise-encrypted TCP transport path across LAN, Tailscale IP, and MagicDNS.
    var droneEndpoint: DroneEndpoint {
        .hostPort(host: host, port: port)
    }

    var displayText: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    func validate() throws {
        let resolved = try DroneTailscaleResolver.resolve(host: host, port: port)
        guard resolved.host == host,
              resolved.port == port,
              resolved.addressKind == addressKind
        else { throw DroneTailscaleResolverError.invalidHost(host) }
        try droneEndpoint.validate()
    }
}

struct DroneTailscaleHostEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String { endpoint.displayText }
    let displayName: String
    let endpoint: DroneResolvedEndpoint
    let addedAt: Date

    private enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case endpoint
        case addedAt = "added_at"
    }
}

enum DroneTailscaleResolverError: Error, Equatable, Sendable {
    case emptyHost
    case hostTooLong
    case invalidHost(String)
    case invalidPort
    case disallowedAddress(String)
    case invalidTailnetDomain(String)
    case hostListFull(limit: Int)
    case persistenceFailed(String)
}

/// Parses, validates, classifies, and normalizes Drone endpoints addressed by Tailscale IPv4
/// (`100.64.0.0/10`), Tailscale IPv6 (`fd7a:115c:a1e0::/48`), MagicDNS hostnames, or LAN
/// hostnames, and manages Pilot's dynamic pairing host list with zero hardcoded IPs (§10).
actor DroneTailscaleResolver {
    static let defaultPort: UInt16 = DroneTransportDefaults.defaultListenPort
    static let maxPairingHosts = DroneLimits.maxPairedWorkers
    static let maxStorageBytes = 512 * 1_024

    // RFC 6598 CGNAT range used by Tailscale IPv4: 100.64.0.0/10.
    private static let tailscaleIPv4Prefix: UInt32 = 0x6440_0000
    private static let tailscaleIPv4Mask: UInt32 = 0xFFC0_0000
    // Tailscale ULA IPv6 range: fd7a:115c:a1e0::/48.
    private static let tailscaleIPv6Prefix: [UInt8] = [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
    private static let maxHostBytes = 253
    private static let maxLabelBytes = 63
    private static let maxDisplayNameBytes = 80
    private static let schemaVersion = 1

    private struct StoredHostList: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let tailnetDomain: String?
        let entries: [DroneTailscaleHostEntry]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case tailnetDomain = "tailnet_domain"
            case entries
        }
    }

    let defaultPort: UInt16
    let maxHosts: Int
    let storageURL: URL?

    private let now: @Sendable () -> Date
    private var configuredTailnetDomain: String?
    private var storedEntries: [DroneTailscaleHostEntry] = []
    private var isLoaded = false

    init(
        defaultPort: UInt16 = DroneTailscaleResolver.defaultPort,
        maxHosts: Int = DroneTailscaleResolver.maxPairingHosts,
        storageURL: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaultPort = defaultPort == 0 ? Self.defaultPort : defaultPort
        self.maxHosts = max(1, min(maxHosts, DroneLimits.maxPairedWorkers * 8))
        self.storageURL = storageURL?.standardizedFileURL
        self.now = now
    }

    // MARK: - Dynamic Pairing Host List

    var tailnetDomain: String? {
        configuredTailnetDomain
    }

    /// Loads persisted Tailscale configuration on first access before returning
    /// `tailnetDomain`, eliminating startup MagicDNS resolution races.
    func resolvedTailnetDomain() -> String? {
        _ = try? loadIfNeeded()
        return configuredTailnetDomain
    }

    var hosts: [DroneResolvedEndpoint] {
        storedEntries.map(\.endpoint)
    }

    var entries: [DroneTailscaleHostEntry] {
        storedEntries
    }

    func setTailnetDomain(_ domain: String?) throws {
        try loadIfNeeded()
        let normalized = try domain.map(Self.validateTailnetDomain)
        let previous = configuredTailnetDomain
        configuredTailnetDomain = normalized
        do {
            try persistIfConfigured()
        } catch {
            configuredTailnetDomain = previous
            throw error
        }
    }

    @discardableResult
    func loadSavedHosts() throws -> [DroneResolvedEndpoint] {
        guard let storageURL else {
            isLoaded = true
            return hosts
        }
        let loaded = try readHostList(from: storageURL)
        configuredTailnetDomain = loaded.tailnetDomain
        storedEntries = loaded.entries
        isLoaded = true
        return hosts
    }

    @discardableResult
    func addHost(
        _ address: String,
        port: UInt16? = nil,
        displayName: String? = nil
    ) throws -> DroneResolvedEndpoint {
        try loadIfNeeded()
        let resolved = try resolveHost(address, port: port)
        return try insertResolved(resolved, displayName: displayName)
    }

    @discardableResult
    func addHost(
        host: String,
        port: UInt16,
        displayName: String? = nil
    ) throws -> DroneResolvedEndpoint {
        try loadIfNeeded()
        let resolved = try Self.resolve(
            host: host,
            port: port,
            tailnetDomain: configuredTailnetDomain
        )
        return try insertResolved(resolved, displayName: displayName)
    }

    @discardableResult
    func removeHost(_ address: String, port: UInt16? = nil) throws -> Bool {
        try loadIfNeeded()
        let parsed = try Self.splitAddress(address)
        let effectivePort = port ?? parsed.explicitPort
        let probePort = effectivePort ?? defaultPort
        let resolved = try Self.resolve(
            host: parsed.rawHost,
            port: probePort,
            tailnetDomain: configuredTailnetDomain
        )

        let before = storedEntries
        var updated = storedEntries
        if let effectivePort {
            updated.removeAll {
                $0.endpoint.host == resolved.host && $0.endpoint.port == effectivePort
            }
        } else {
            updated.removeAll { $0.endpoint.host == resolved.host }
        }
        guard updated.count != before.count else { return false }

        storedEntries = updated
        do {
            try persistIfConfigured()
        } catch {
            storedEntries = before
            throw error
        }
        return true
    }

    @discardableResult
    func removeHost(host: String, port: UInt16) throws -> Bool {
        try loadIfNeeded()
        let resolved = try Self.resolve(
            host: host,
            port: port,
            tailnetDomain: configuredTailnetDomain
        )
        let before = storedEntries
        var updated = storedEntries
        updated.removeAll {
            $0.endpoint.host == resolved.host && $0.endpoint.port == resolved.port
        }
        guard updated.count != before.count else { return false }

        storedEntries = updated
        do {
            try persistIfConfigured()
        } catch {
            storedEntries = before
            throw error
        }
        return true
    }

    func containsHost(_ address: String, port: UInt16? = nil) throws -> Bool {
        try loadIfNeeded()
        let parsed = try Self.splitAddress(address)
        let effectivePort = port ?? parsed.explicitPort
        let resolved = try Self.resolve(
            host: parsed.rawHost,
            port: effectivePort ?? defaultPort,
            tailnetDomain: configuredTailnetDomain
        )
        if let effectivePort {
            return storedEntries.contains {
                $0.endpoint.host == resolved.host && $0.endpoint.port == effectivePort
            }
        }
        return storedEntries.contains { $0.endpoint.host == resolved.host }
    }

    func resolveHost(_ address: String, port: UInt16? = nil) throws -> DroneResolvedEndpoint {
        try loadIfNeeded()
        let parsed = try Self.splitAddress(address)
        if let port, let explicit = parsed.explicitPort, port != explicit {
            throw DroneTailscaleResolverError.invalidPort
        }
        let resolvedPort = port ?? parsed.explicitPort ?? defaultPort
        return try Self.resolve(
            host: parsed.rawHost,
            port: resolvedPort,
            tailnetDomain: configuredTailnetDomain
        )
    }

    func droneEndpoints() -> [DroneEndpoint] {
        storedEntries.map(\.endpoint.droneEndpoint)
    }

    func hosts(ofKind kind: DroneAddressKind) -> [DroneResolvedEndpoint] {
        storedEntries.map(\.endpoint).filter { $0.addressKind == kind }
    }

    // MARK: - Stateless Parsing, Classification & Normalization

    nonisolated static func resolve(
        _ address: String,
        defaultPort: UInt16 = DroneTailscaleResolver.defaultPort,
        tailnetDomain: String? = nil
    ) throws -> DroneResolvedEndpoint {
        let parsed = try splitAddress(address)
        let port = parsed.explicitPort ?? defaultPort
        return try resolve(host: parsed.rawHost, port: port, tailnetDomain: tailnetDomain)
    }

    nonisolated static func resolve(
        host rawHost: String,
        port: UInt16,
        tailnetDomain: String? = nil
    ) throws -> DroneResolvedEndpoint {
        guard port > 0 else { throw DroneTailscaleResolverError.invalidPort }
        let validatedDomain = try tailnetDomain.map(validateTailnetDomain)
        let (normalizedHost, kind) = try parseAndClassifyHost(
            rawHost,
            tailnetDomain: validatedDomain
        )
        let resolved = DroneResolvedEndpoint(
            host: normalizedHost,
            port: port,
            addressKind: kind
        )
        try resolved.droneEndpoint.validate()
        return resolved
    }

    nonisolated static func classify(host rawHost: String) throws -> DroneAddressKind {
        try parseAndClassifyHost(rawHost, tailnetDomain: nil).kind
    }

    nonisolated static func normalizedEndpoint(
        from address: String,
        defaultPort: UInt16 = DroneTailscaleResolver.defaultPort,
        tailnetDomain: String? = nil
    ) throws -> DroneEndpoint {
        try resolve(
            address,
            defaultPort: defaultPort,
            tailnetDomain: tailnetDomain
        ).droneEndpoint
    }

    nonisolated static func normalizedEndpoint(
        host: String,
        port: UInt16,
        tailnetDomain: String? = nil
    ) throws -> DroneEndpoint {
        try resolve(
            host: host,
            port: port,
            tailnetDomain: tailnetDomain
        ).droneEndpoint
    }

    nonisolated static func makeTransportRequest(
        for address: String,
        defaultPort: UInt16 = DroneTailscaleResolver.defaultPort,
        tailnetDomain: String? = nil,
        droneID: UUID,
        expectedIdentityFingerprint: String? = nil,
        hello: DroneHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities)
    ) throws -> DroneTransportRequest {
        let resolved = try resolve(
            address,
            defaultPort: defaultPort,
            tailnetDomain: tailnetDomain
        )
        return DroneTransportRequest(
            droneID: droneID,
            endpoint: resolved.droneEndpoint,
            expectedIdentityFingerprint: expectedIdentityFingerprint,
            hello: hello
        )
    }

    nonisolated static func isTailscaleIPv4(_ host: String) -> Bool {
        (try? classify(host: host)) == .tailscaleIPv4
    }

    nonisolated static func isTailscaleIPv6(_ host: String) -> Bool {
        (try? classify(host: host)) == .tailscaleIPv6
    }

    nonisolated static func isMagicDNSHostname(_ host: String) -> Bool {
        (try? classify(host: host)) == .magicDNS
    }

    static let maxLearnedDirectEndpoints = DroneRecord.maxEndpoints

    /// Parses, validates, deduplicates, and orders learned direct endpoint hints
    /// (LAN routes before Tailscale/WAN routes), rejecting malformed, disallowed,
    /// link-local, and (by default) loopback targets.
    nonisolated static func validateLearnedDirectEndpoints(
        _ rawAddresses: [String],
        defaultPort: UInt16 = DroneTailscaleResolver.defaultPort,
        tailnetDomain: String? = nil,
        allowLoopback: Bool = false
    ) -> [DroneResolvedEndpoint] {
        var lanPreferred: [DroneResolvedEndpoint] = []
        var other: [DroneResolvedEndpoint] = []
        var seen = Set<DroneResolvedEndpoint>()
        for raw in rawAddresses.prefix(32) {
            guard let resolved = try? resolve(
                raw,
                defaultPort: defaultPort,
                tailnetDomain: tailnetDomain
            ) else { continue }
            if !allowLoopback, isLoopbackHost(resolved.host) { continue }
            if isLinkLocalHost(resolved.host) { continue }
            guard seen.insert(resolved).inserted else { continue }
            if resolved.droneEndpoint.isLANPreferred {
                lanPreferred.append(resolved)
            } else {
                other.append(resolved)
            }
        }
        return Array((lanPreferred + other).prefix(maxLearnedDirectEndpoints))
    }

    private nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" { return true }
        var v4 = in_addr()
        if lowered.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            return (UInt32(bigEndian: v4.s_addr) & 0xFF00_0000) == 0x7F00_0000
        }
        var v6 = in6_addr()
        if lowered.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isV6Loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMappedLoopback = bytes.prefix(10).allSatisfy { $0 == 0 }
                && bytes[10] == 0xFF && bytes[11] == 0xFF
                && bytes[12] == 127
            return isV6Loopback || isMappedLoopback
        }
        return false
    }

    private nonisolated static func isLinkLocalHost(_ host: String) -> Bool {
        var v4 = in_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            return (UInt32(bigEndian: v4.s_addr) & 0xFFFF_0000) == 0xA9FE_0000
        }
        var v6 = in6_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return bytes.count == 16 && bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
        }
        return false
    }

    // MARK: - Private Parsing Helpers

    private struct SplitAddress {
        let rawHost: String
        let explicitPort: UInt16?
    }

    private nonisolated static func splitAddress(_ input: String) throws -> SplitAddress {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DroneTailscaleResolverError.emptyHost }
        guard trimmed.utf8.count <= maxHostBytes + 8 else {
            throw DroneTailscaleResolverError.hostTooLong
        }
        guard !trimmed.utf8.contains(0),
              !trimmed.contains(where: { $0.isWhitespace }),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("@"),
              !trimmed.contains("?"),
              !trimmed.contains("#")
        else { throw DroneTailscaleResolverError.invalidHost(trimmed) }

        if trimmed.hasPrefix("[") {
            guard let closingBracket = trimmed.firstIndex(of: "]") else {
                throw DroneTailscaleResolverError.invalidHost(trimmed)
            }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closingBracket])
            guard !inner.isEmpty, inner.contains(":") else {
                throw DroneTailscaleResolverError.invalidHost(trimmed)
            }
            let remainder = trimmed[trimmed.index(after: closingBracket)...]
            if remainder.isEmpty {
                return SplitAddress(rawHost: inner, explicitPort: nil)
            }
            guard remainder.hasPrefix(":") else {
                throw DroneTailscaleResolverError.invalidHost(trimmed)
            }
            let portText = String(remainder.dropFirst())
            let port = try parsePort(portText)
            return SplitAddress(rawHost: inner, explicitPort: port)
        }

        if trimmed.contains("[") || trimmed.contains("]") {
            throw DroneTailscaleResolverError.invalidHost(trimmed)
        }

        let colonCount = trimmed.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount == 0 {
            return SplitAddress(rawHost: trimmed, explicitPort: nil)
        }
        if colonCount == 1 {
            guard let colonIndex = trimmed.firstIndex(of: ":") else {
                throw DroneTailscaleResolverError.invalidHost(trimmed)
            }
            let hostPart = String(trimmed[..<colonIndex])
            let portText = String(trimmed[trimmed.index(after: colonIndex)...])
            guard !hostPart.isEmpty else {
                throw DroneTailscaleResolverError.emptyHost
            }
            let port = try parsePort(portText)
            return SplitAddress(rawHost: hostPart, explicitPort: port)
        }
        // Multiple colons without brackets => bare IPv6 literal.
        return SplitAddress(rawHost: trimmed, explicitPort: nil)
    }

    private nonisolated static func parsePort(_ text: String) throws -> UInt16 {
        guard !text.isEmpty,
              text.utf8.count <= 5,
              text.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              !(text.count > 1 && text.hasPrefix("0")),
              let port = UInt16(text),
              port > 0
        else { throw DroneTailscaleResolverError.invalidPort }
        return port
    }

    private nonisolated static func parseAndClassifyHost(
        _ rawHost: String,
        tailnetDomain: String?
    ) throws -> (host: String, kind: DroneAddressKind) {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw DroneTailscaleResolverError.emptyHost }
        if host.hasPrefix("[") || host.hasSuffix("]") {
            guard host.hasPrefix("["), host.hasSuffix("]") else {
                throw DroneTailscaleResolverError.invalidHost(host)
            }
            host = String(host.dropFirst().dropLast())
            guard host.contains(":") else {
                throw DroneTailscaleResolverError.invalidHost(rawHost)
            }
        }
        guard !host.isEmpty else { throw DroneTailscaleResolverError.emptyHost }
        guard host.utf8.count <= maxHostBytes else {
            throw DroneTailscaleResolverError.hostTooLong
        }
        guard !host.utf8.contains(0),
              !host.utf8.contains(where: { $0 < 0x21 || $0 > 0x7E }),
              !host.contains("/"),
              !host.contains("\\"),
              !host.contains("@"),
              !host.contains("%")
        else { throw DroneTailscaleResolverError.invalidHost(host) }

        if host.contains(":") {
            return try parseIPv6(host)
        }
        if let ipv4Result = try parseCanonicalIPv4IfNumeric(host) {
            return ipv4Result
        }
        return try parseHostname(host, tailnetDomain: tailnetDomain)
    }

    private nonisolated static func parseCanonicalIPv4IfNumeric(
        _ host: String
    ) throws -> (host: String, kind: DroneAddressKind)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ (48 ... 57).contains($0) }) })
        else { return nil }

        for part in parts {
            guard part.count <= 3,
                  !(part.count > 1 && part.hasPrefix("0")),
                  let octet = UInt16(part),
                  octet <= 255
            else { throw DroneTailscaleResolverError.invalidHost(host) }
        }

        var addr = in_addr()
        guard host.withCString({ Darwin.inet_pton(AF_INET, $0, &addr) }) == 1 else {
            throw DroneTailscaleResolverError.invalidHost(host)
        }
        let value = UInt32(bigEndian: addr.s_addr)
        if value == 0 || value == 0xFFFF_FFFF || (value & 0xF000_0000) == 0xE000_0000 {
            throw DroneTailscaleResolverError.disallowedAddress(host)
        }

        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let canonical = withUnsafePointer(to: addr) { ptr -> String? in
            guard Darwin.inet_ntop(AF_INET, ptr, &buffer, socklen_t(buffer.count)) != nil else {
                return nil
            }
            let bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(decoding: bytes, as: UTF8.self)
        }
        guard let canonical else {
            throw DroneTailscaleResolverError.invalidHost(host)
        }

        let isTailscale = (value & tailscaleIPv4Mask) == tailscaleIPv4Prefix
        return (canonical, isTailscale ? .tailscaleIPv4 : .lanHost)
    }

    private nonisolated static func parseIPv6(
        _ host: String
    ) throws -> (host: String, kind: DroneAddressKind) {
        var addr6 = in6_addr()
        guard host.withCString({ Darwin.inet_pton(AF_INET6, $0, &addr6) }) == 1 else {
            throw DroneTailscaleResolverError.invalidHost(host)
        }
        let bytes = withUnsafeBytes(of: addr6) { Array($0) }
        guard bytes.count == 16 else {
            throw DroneTailscaleResolverError.invalidHost(host)
        }

        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isMulticast = bytes[0] == 0xFF
        let isMappedUnspecified = bytes[0 ..< 10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF
            && bytes[11] == 0xFF
            && bytes[12 ..< 16].allSatisfy { $0 == 0 }
        if isUnspecified || isMulticast || isMappedUnspecified {
            throw DroneTailscaleResolverError.disallowedAddress(host)
        }

        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let canonical = withUnsafePointer(to: addr6) { ptr -> String? in
            guard Darwin.inet_ntop(AF_INET6, ptr, &buffer, socklen_t(buffer.count)) != nil else {
                return nil
            }
            let utf8 = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(decoding: utf8, as: UTF8.self)
        }
        guard let canonical else {
            throw DroneTailscaleResolverError.invalidHost(host)
        }

        let isTailscale = Array(bytes.prefix(tailscaleIPv6Prefix.count)) == tailscaleIPv6Prefix
        return (canonical, isTailscale ? .tailscaleIPv6 : .lanHost)
    }

    private nonisolated static func parseHostname(
        _ rawHost: String,
        tailnetDomain: String?
    ) throws -> (host: String, kind: DroneAddressKind) {
        var normalized = rawHost.lowercased()
        if normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else {
            throw DroneTailscaleResolverError.emptyHost
        }
        guard normalized.utf8.count <= maxHostBytes else {
            throw DroneTailscaleResolverError.hostTooLong
        }

        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !labels.isEmpty else {
            throw DroneTailscaleResolverError.invalidHost(rawHost)
        }
        for label in labels {
            try validateDNSLabel(label, fullHost: rawHost)
        }
        // Reject all-numeric final label (catches malformed IPv4 like `100.64.0.999`
        // or single-integer decimal IP tricks like `2130706433`).
        if let lastLabel = labels.last,
           lastLabel.utf8.allSatisfy({ (48 ... 57).contains($0) }) {
            throw DroneTailscaleResolverError.invalidHost(rawHost)
        }

        if isMagicDNSLabels(labels) {
            return (normalized, .magicDNS)
        }
        if labels.count == 1, normalized != "localhost" {
            if let tailnetDomain {
                let expanded = "\(normalized).\(tailnetDomain)"
                guard expanded.utf8.count <= maxHostBytes else {
                    throw DroneTailscaleResolverError.hostTooLong
                }
                return (expanded, .magicDNS)
            }
            return (normalized, .magicDNS)
        }
        return (normalized, .lanHost)
    }

    private nonisolated static func isMagicDNSLabels(_ labels: [String]) -> Bool {
        if labels.count >= 3,
           labels[labels.count - 2] == "ts",
           labels[labels.count - 1] == "net" {
            return true
        }
        if labels.count >= 4,
           labels[labels.count - 3] == "beta",
           labels[labels.count - 2] == "tailscale",
           labels[labels.count - 1] == "net" {
            return true
        }
        return false
    }

    nonisolated static func validateTailnetDomain(_ domain: String) throws -> String {
        var normalized = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty, normalized.utf8.count <= maxHostBytes else {
            throw DroneTailscaleResolverError.invalidTailnetDomain(domain)
        }
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard isMagicDNSLabels(labels) else {
            throw DroneTailscaleResolverError.invalidTailnetDomain(domain)
        }
        for label in labels {
            do {
                try validateDNSLabel(label, fullHost: domain)
            } catch {
                throw DroneTailscaleResolverError.invalidTailnetDomain(domain)
            }
        }
        return normalized
    }

    private nonisolated static func validateDNSLabel(_ label: String, fullHost: String) throws {
        let bytes = Array(label.utf8)
        guard (1 ... maxLabelBytes).contains(bytes.count),
              let first = bytes.first,
              let last = bytes.last,
              isASCIIAlphaNum(first),
              isASCIIAlphaNum(last),
              bytes.allSatisfy({ isASCIIAlphaNum($0) || $0 == 45 })
        else { throw DroneTailscaleResolverError.invalidHost(fullHost) }
    }

    private nonisolated static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (97 ... 122).contains(byte)
    }

    // MARK: - Mutation & Optional Atomic Persistence

    private func insertResolved(
        _ resolved: DroneResolvedEndpoint,
        displayName: String?
    ) throws -> DroneResolvedEndpoint {
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmedName.isEmpty
            ? resolved.displayText
            : String(trimmedName.prefix(Self.maxDisplayNameBytes))

        let before = storedEntries
        var updated = storedEntries
        if let existingIndex = updated.firstIndex(where: { $0.endpoint == resolved }) {
            let existing = updated[existingIndex]
            let finalName = trimmedName.isEmpty ? existing.displayName : resolvedName
            updated[existingIndex] = DroneTailscaleHostEntry(
                displayName: finalName,
                endpoint: resolved,
                addedAt: existing.addedAt
            )
        } else {
            guard updated.count < maxHosts else {
                throw DroneTailscaleResolverError.hostListFull(limit: maxHosts)
            }
            updated.append(DroneTailscaleHostEntry(
                displayName: resolvedName,
                endpoint: resolved,
                addedAt: now()
            ))
        }

        storedEntries = updated
        do {
            try persistIfConfigured()
        } catch {
            storedEntries = before
            throw error
        }
        return resolved
    }

    private func loadIfNeeded() throws {
        guard !isLoaded else { return }
        _ = try loadSavedHosts()
    }

    private func readHostList(from url: URL) throws -> StoredHostList {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT {
                return StoredHostList(
                    schemaVersion: Self.schemaVersion,
                    tailnetDomain: configuredTailnetDomain,
                    entries: []
                )
            }
            throw DroneTailscaleResolverError.persistenceFailed("open_failed_\(errno)")
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= Int64(Self.maxStorageBytes)
        else { throw DroneTailscaleResolverError.persistenceFailed("invalid_storage_file") }

        let data = try Self.readAll(from: fd, maxBytes: Self.maxStorageBytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: StoredHostList
        do {
            decoded = try decoder.decode(StoredHostList.self, from: data)
        } catch {
            throw DroneTailscaleResolverError.persistenceFailed("decode_failed")
        }
        guard decoded.schemaVersion == Self.schemaVersion,
              decoded.entries.count <= maxHosts
        else { throw DroneTailscaleResolverError.persistenceFailed("invalid_schema") }

        let validatedDomain = try decoded.tailnetDomain.map(Self.validateTailnetDomain)
        var seen = Set<DroneResolvedEndpoint>()
        for entry in decoded.entries {
            try entry.endpoint.validate()
            guard seen.insert(entry.endpoint).inserted else {
                throw DroneTailscaleResolverError.persistenceFailed("duplicate_entry")
            }
        }
        return StoredHostList(
            schemaVersion: decoded.schemaVersion,
            tailnetDomain: validatedDomain,
            entries: decoded.entries
        )
    }

    private func persistIfConfigured() throws {
        guard let storageURL else { return }
        let payload = StoredHostList(
            schemaVersion: Self.schemaVersion,
            tailnetDomain: configuredTailnetDomain,
            entries: storedEntries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        guard data.count <= Self.maxStorageBytes else {
            throw DroneTailscaleResolverError.persistenceFailed("payload_too_large")
        }

        let parentDir = storageURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true
            )
        } catch {
            throw DroneTailscaleResolverError.persistenceFailed("mkdir_failed")
        }

        let tempURL = parentDir.appendingPathComponent(
            ".\(storageURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        var fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else {
            throw DroneTailscaleResolverError.persistenceFailed("temp_open_failed_\(errno)")
        }

        do {
            try Self.writeAll(data, to: fd)
            guard Darwin.fchmod(fd, 0o600) == 0,
                  Darwin.fsync(fd) == 0,
                  Darwin.close(fd) == 0
            else { throw DroneTailscaleResolverError.persistenceFailed("sync_failed_\(errno)") }
            fd = -1
            guard Darwin.rename(tempURL.path, storageURL.path) == 0 else {
                throw DroneTailscaleResolverError.persistenceFailed("rename_failed_\(errno)")
            }
            Self.fsyncDirectory(parentDir)
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
    }

    private nonisolated static func readAll(from fd: Int32, maxBytes: Int) throws -> Data {
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                guard output.count + bytesRead <= maxBytes else {
                    throw DroneTailscaleResolverError.persistenceFailed("file_too_large")
                }
                output.append(contentsOf: chunk.prefix(bytesRead))
            } else if bytesRead == 0 {
                return output
            } else if errno == EINTR {
                continue
            } else {
                throw DroneTailscaleResolverError.persistenceFailed("read_failed_\(errno)")
            }
        }
    }

    private nonisolated static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let bytesWritten = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if bytesWritten > 0 {
                    written += bytesWritten
                } else if bytesWritten < 0, errno == EINTR {
                    continue
                } else {
                    throw DroneTailscaleResolverError.persistenceFailed("write_failed_\(errno)")
                }
            }
        }
    }

    private nonisolated static func fsyncDirectory(_ directory: URL) {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
    }
}
