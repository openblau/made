import Darwin
import Foundation
import Network
import os

struct DroneBonjourMetadata: Equatable, Sendable {
    static let maxFieldBytes = 64

    var displayName: String?
    let hostName: String?
    let hardwareModel: String?
    let processor: String?
    let fleetTag: String?
    let boundPort: UInt16?

    init(
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil,
        fleetTag: String? = nil,
        boundPort: UInt16? = nil
    ) {
        self.displayName = Self.sanitize(displayName)
        self.hostName = Self.sanitize(hostName)
        self.hardwareModel = Self.sanitize(hardwareModel)
        self.processor = Self.sanitize(processor)
        if let rawTag = fleetTag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           DroneFleetEnrollment.isValidFleetTag(rawTag) {
            self.fleetTag = rawTag
        } else {
            self.fleetTag = nil
        }
        if let boundPort, boundPort > 0 {
            self.boundPort = boundPort
        } else {
            self.boundPort = nil
        }
    }

    static let empty = DroneBonjourMetadata()

    func withBoundPort(_ port: UInt16?) -> DroneBonjourMetadata {
        DroneBonjourMetadata(
            displayName: displayName,
            hostName: hostName,
            hardwareModel: hardwareModel,
            processor: processor,
            fleetTag: fleetTag,
            boundPort: port
        )
    }

    func txtDictionary(protocolVersion: UInt16 = DroneLimits.protocolVersion) -> [String: String] {
        var record: [String: String] = ["version": String(protocolVersion)]
        if let displayName { record["name"] = displayName }
        if let hostName { record["host"] = hostName }
        if let hardwareModel { record["model"] = hardwareModel }
        if let processor { record["chip"] = processor }
        if let fleetTag { record["fleet"] = fleetTag }
        if let boundPort { record["port"] = String(boundPort) }
        return record
    }

    static func sanitize(_ raw: String?, maxBytes: Int = maxFieldBytes) -> String? {
        guard let raw else { return nil }
        var scalars: [UnicodeScalar] = []
        var previousSpace = false
        for scalar in raw.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousSpace && !scalars.isEmpty {
                    scalars.append(" ")
                    previousSpace = true
                }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                scalars.append(scalar)
                previousSpace = false
            }
        }
        while scalars.last == " " { scalars.removeLast() }
        guard !scalars.isEmpty else { return nil }
        var result = ""
        var byteCount = 0
        for scalar in scalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            result.unicodeScalars.append(scalar)
            byteCount += scalarBytes
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum DroneTransportDefaults {
    static let defaultListenPort: UInt16 = 9_443
    static let defaultConnectTimeout: TimeInterval = 5
    static let defaultRegularNetworkTimeout: TimeInterval = 2
    static let tcpConnectionDropTimeSeconds = 15
    static let tcpKeepaliveIdleSeconds = 15
    static let tcpKeepaliveIntervalSeconds = 5
    static let tcpKeepaliveCount = 3
    static let minimumRecommendedMTU = 1_360
}

enum DroneTransportPolicy {
    static func allowsPeerToPeerFallback(for endpoint: NWEndpoint) -> Bool {
        if case .service = endpoint { return true }
        return false
    }

    static func shouldSkipPeerToPeerFallback(for error: NWError) -> Bool {
        if case .posix(let code) = error, code == .ECONNREFUSED {
            return true
        }
        return false
    }

    static func isUnreachableWaitingError(_ error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        switch code {
        case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL:
            return true
        default:
            return false
        }
    }

    static func isTimeoutError(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .ETIMEDOUT {
            return true
        }
        return false
    }

    static func isPortConflictError(_ error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        return code == .EADDRINUSE || code == .EACCES
    }

    static func initialConnectStage(for endpoint: NWEndpoint) -> DroneConnectStage {
        switch endpoint {
        case .service:
            return .dnsResolution
        case .hostPort(let host, _):
            switch host {
            case .ipv4, .ipv6:
                return .tcpConnect
            case .name(let name, _):
                return DroneTransportRouteSnapshot.classifyIPLiteral(name).ip != nil
                    ? .tcpConnect
                    : .dnsResolution
            @unknown default:
                return .tcpConnect
            }
        default:
            return .tcpConnect
        }
    }

    static func connectStage(for error: NWError, current: DroneConnectStage) -> DroneConnectStage {
        switch error {
        case .dns:
            return .dnsResolution
        case .posix:
            return .tcpConnect
        default:
            return current
        }
    }

    static func makeTCPParameters(
        peerToPeer: Bool = true,
        connectTimeout: TimeInterval = DroneTransportDefaults.defaultConnectTimeout,
        allowLocalEndpointReuse: Bool = false
    ) -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.connectionTimeout = max(1, Int(ceil(connectTimeout)))
        options.connectionDropTime = DroneTransportDefaults.tcpConnectionDropTimeSeconds
        options.enableKeepalive = true
        options.keepaliveIdle = DroneTransportDefaults.tcpKeepaliveIdleSeconds
        options.keepaliveInterval = DroneTransportDefaults.tcpKeepaliveIntervalSeconds
        options.keepaliveCount = DroneTransportDefaults.tcpKeepaliveCount
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.includePeerToPeer = peerToPeer
        parameters.allowLocalEndpointReuse = allowLocalEndpointReuse
        return parameters
    }

    static func resolveListenPort(
        configuredPort: UInt16?,
        defaultPort: UInt16 = DroneTransportDefaults.defaultListenPort,
        isPortAvailable: (UInt16) -> Bool = DroneTransportPolicy.canBindTCPPort
    ) -> (port: UInt16, fellBackFromDefault: Bool) {
        if let configuredPort, configuredPort > 0 {
            return (configuredPort, false)
        }
        if defaultPort > 0, isPortAvailable(defaultPort) {
            return (defaultPort, false)
        }
        return (0, true)
    }

    static func canBindTCPPort(_ port: UInt16) -> Bool {
        guard port > 0 else { return false }
        func probeIPv4() -> Bool {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { _ = Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }
        func probeIPv6() -> Bool {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { _ = Darwin.close(fd) }
            var v6only: Int32 = 1
            _ = Darwin.setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        }
        return probeIPv4() && probeIPv6()
    }
}

enum DroneConnectStage: String, Codable, Equatable, Hashable, Sendable {
    case dnsResolution = "dns_resolution"
    case tcpConnect = "tcp_connect"
    case noiseHandshake = "noise_handshake"
}

enum DroneRouteInterfaceType: String, Codable, Equatable, Hashable, Sendable {
    case wifi
    case wiredEthernet = "wired_ethernet"
    case cellular
    case loopback
    case other
    case unknown
}

enum DroneIPFamily: String, Codable, Equatable, Hashable, Sendable {
    case ipv4
    case ipv6
    case unknown
}

enum DroneTailscalePathKind: String, Codable, Equatable, Hashable, Sendable {
    case direct
    case derp
    case unknown
}

/// Strictly non-secret read-only hint derived from local `tailscaled` peer state.
/// Only populated when a remote IP matches an entry in local `tailscaled`'s peer table
/// (never inferred solely from CGNAT `100.64.0.0/10`, which NetBird/ZeroTier also use).
struct DroneTailscalePathHint: Codable, Equatable, Hashable, Sendable {
    let kind: DroneTailscalePathKind
    let relayCode: String?
    let matchedPeerIP: Bool

    init(
        kind: DroneTailscalePathKind,
        relayCode: String? = nil,
        matchedPeerIP: Bool = true
    ) {
        self.kind = kind
        self.relayCode = relayCode.flatMap(Self.sanitizeRelayCode)
        self.matchedPeerIP = matchedPeerIP
    }

    static func sanitizeRelayCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let scalars = trimmed.unicodeScalars.filter { scalar in
            let v = scalar.value
            return (48 ... 57).contains(v) || (97 ... 122).contains(v) || v == 45
        }.prefix(16)
        guard !scalars.isEmpty else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }
}

struct DroneInterfaceMTUSample: Codable, Equatable, Hashable, Sendable {
    static let minimumRecommendedMTU = DroneTransportDefaults.minimumRecommendedMTU

    let interfaceName: String
    let mtu: Int
    let isTunnel: Bool

    var isBelowMinimumRecommended: Bool {
        mtu > 0 && mtu < Self.minimumRecommendedMTU
    }

    /// Log-safe identifier compatible with `DroneLog.record` (`[A-Za-z0-9._-]`, <= 128 chars).
    var warningLogEvent: String {
        let safeName = DroneTransportRouteSnapshot.sanitizeInterfaceName(interfaceName) ?? "unknown"
        return "network.mtu_warning.iface_\(safeName).mtu_\(mtu).min_\(Self.minimumRecommendedMTU)"
    }
}

/// Read-only, strictly non-secret `Sendable` snapshot of a live `NWConnection` route,
/// combining `NWPath` state, off-`@MainActor` `SIOCGIFMTU` inspection, and an optional
/// verified Tailscale direct-vs-DERP hint.
struct DroneTransportRouteSnapshot: Codable, Equatable, Hashable, Sendable {
    static let minimumRecommendedMTU = DroneTransportDefaults.minimumRecommendedMTU

    let interfaceType: DroneRouteInterfaceType
    let interfaceName: String?
    let isConstrained: Bool
    let isExpensive: Bool
    let usedPeerToPeer: Bool
    let remoteIPFamily: DroneIPFamily
    let interfaceMTU: Int?
    var lastRTTMilliseconds: Double?
    let hasLowMTUWarning: Bool
    let tailscalePathHint: DroneTailscalePathHint?
    let capturedAt: Date

    init(
        interfaceType: DroneRouteInterfaceType,
        interfaceName: String? = nil,
        isConstrained: Bool,
        isExpensive: Bool,
        usedPeerToPeer: Bool,
        remoteIPFamily: DroneIPFamily,
        interfaceMTU: Int? = nil,
        tailscalePathHint: DroneTailscalePathHint? = nil,
        capturedAt: Date = Date()
    ) {
        self.interfaceType = interfaceType
        self.interfaceName = interfaceName.flatMap(Self.sanitizeInterfaceName)
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
        self.usedPeerToPeer = usedPeerToPeer
        self.remoteIPFamily = remoteIPFamily
        if let mtu = interfaceMTU, mtu > 0 {
            self.interfaceMTU = mtu
            self.hasLowMTUWarning = mtu < Self.minimumRecommendedMTU
        } else {
            self.interfaceMTU = nil
            self.hasLowMTUWarning = false
        }
        self.tailscalePathHint = tailscalePathHint
        self.capturedAt = capturedAt
    }

    var benchmarkFingerprint: String {
        let fields = [
            interfaceType.rawValue, interfaceName ?? "", remoteIPFamily.rawValue,
            String(interfaceMTU ?? 0), usedPeerToPeer ? "p2p" : "routed",
            isExpensive ? "expensive" : "", isConstrained ? "constrained" : "",
            tailscalePathHint?.kind.rawValue ?? "", tailscalePathHint?.relayCode ?? ""
        ]
        return fields.joined(separator: "/")
    }

    func withTailscalePathHint(_ hint: DroneTailscalePathHint?) -> DroneTransportRouteSnapshot {
        var updated = DroneTransportRouteSnapshot(
            interfaceType: interfaceType,
            interfaceName: interfaceName,
            isConstrained: isConstrained,
            isExpensive: isExpensive,
            usedPeerToPeer: usedPeerToPeer,
            remoteIPFamily: remoteIPFamily,
            interfaceMTU: interfaceMTU,
            tailscalePathHint: hint,
            capturedAt: capturedAt
        )
        updated.lastRTTMilliseconds = lastRTTMilliseconds
        return updated
    }

    static func sanitizeInterfaceName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let scalars = trimmed.unicodeScalars.filter { scalar in
            let v = scalar.value
            return (48 ... 57).contains(v)
                || (65 ... 90).contains(v)
                || (97 ... 122).contains(v)
                || v == 45
                || v == 95
                || v == 46
        }.prefix(32)
        guard !scalars.isEmpty else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }

    static func from(
        path: NWPath,
        fallbackEndpoint: NWEndpoint? = nil,
        usedPeerToPeer: Bool = false,
        mtuLookup: (String) -> Int? = DroneInterfaceMTUInspector.mtu(forInterfaceName:),
        tailscalePathHint: DroneTailscalePathHint? = nil,
        capturedAt: Date = Date()
    ) -> (snapshot: DroneTransportRouteSnapshot, remoteIP: String?) {
        let primaryInterface = path.availableInterfaces.first
        let interfaceType = Self.interfaceType(for: path, primaryInterface: primaryInterface)
        let interfaceName = primaryInterface?.name
        let effectiveP2P = usedPeerToPeer
            || (interfaceName?.hasPrefix("awdl") == true)
            || (interfaceName?.hasPrefix("llw") == true)
        let (ipFamily, remoteIP) = Self.extractRemoteIP(
            from: path.remoteEndpoint ?? fallbackEndpoint
        )
        let mtu = interfaceName.flatMap(mtuLookup)
        let snapshot = DroneTransportRouteSnapshot(
            interfaceType: interfaceType,
            interfaceName: interfaceName,
            isConstrained: path.isConstrained,
            isExpensive: path.isExpensive,
            usedPeerToPeer: effectiveP2P,
            remoteIPFamily: ipFamily,
            interfaceMTU: mtu,
            tailscalePathHint: tailscalePathHint,
            capturedAt: capturedAt
        )
        return (snapshot, remoteIP)
    }

    private static func interfaceType(
        for path: NWPath,
        primaryInterface: NWInterface?
    ) -> DroneRouteInterfaceType {
        if let primaryInterface {
            switch primaryInterface.type {
            case .wifi: return .wifi
            case .wiredEthernet: return .wiredEthernet
            case .cellular: return .cellular
            case .loopback: return .loopback
            case .other: return .other
            @unknown default: return .unknown
            }
        }
        if path.usesInterfaceType(.wiredEthernet) { return .wiredEthernet }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.loopback) { return .loopback }
        if path.usesInterfaceType(.other) { return .other }
        return .unknown
    }

    static func extractRemoteIP(from endpoint: NWEndpoint?) -> (family: DroneIPFamily, ip: String?) {
        guard let endpoint, case .hostPort(let host, _) = endpoint else {
            return (.unknown, nil)
        }
        switch host {
        case .ipv4(let address):
            return (.ipv4, canonicalIPv4(address.rawValue))
        case .ipv6(let address):
            return (.ipv6, canonicalIPv6(address.rawValue))
        case .name(let hostName, _):
            return classifyIPLiteral(hostName)
        @unknown default:
            return (.unknown, nil)
        }
    }

    static func classifyIPLiteral(_ rawHost: String) -> (family: DroneIPFamily, ip: String?) {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        if let percent = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<percent])
        }
        guard !trimmed.isEmpty else { return (.unknown, nil) }
        var v4 = in_addr()
        if trimmed.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            let bytes = withUnsafeBytes(of: v4) { Data($0) }
            return (.ipv4, canonicalIPv4(bytes))
        }
        var v6 = in6_addr()
        if trimmed.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Data($0) }
            return (.ipv6, canonicalIPv6(bytes))
        }
        return (.unknown, nil)
    }

    static func canonicalIPv4(_ rawBytes: Data) -> String? {
        guard rawBytes.count == MemoryLayout<in_addr>.size else { return nil }
        var addr = in_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dest in
            rawBytes.copyBytes(to: dest)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return withUnsafePointer(to: addr) { ptr in
            guard Darwin.inet_ntop(AF_INET, ptr, &buffer, socklen_t(buffer.count)) != nil else {
                return nil
            }
            let utf8 = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(decoding: utf8, as: UTF8.self)
        }
    }

    static func canonicalIPv6(_ rawBytes: Data) -> String? {
        guard rawBytes.count == MemoryLayout<in6_addr>.size else { return nil }
        var addr = in6_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dest in
            rawBytes.copyBytes(to: dest)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return withUnsafePointer(to: addr) { ptr in
            guard Darwin.inet_ntop(AF_INET6, ptr, &buffer, socklen_t(buffer.count)) != nil else {
                return nil
            }
            let utf8 = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(decoding: utf8, as: UTF8.self)
        }
    }
}

/// Off-`@MainActor` Darwin `SIOCGIFMTU` inspector for single-interface lookup
/// and startup active LAN/tunnel MTU < 1360 diagnostics.
enum DroneInterfaceMTUInspector {
    /// Darwin `_IOWR('i', 51, struct ifreq)` (`SIOCGIFMTU` in `<sys/sockio.h>`).
    private static let siocgifmtuRequest: UInt =
        UInt(IOC_INOUT)
        | (UInt(MemoryLayout<ifreq>.size & Int(IOCPARM_MASK)) << 16)
        | (UInt(UInt8(ascii: "i")) << 8)
        | 51

    /// Queries the live MTU for a named interface via `ioctl(fd, SIOCGIFMTU, &ifr)`.
    /// Always run off `@MainActor`.
    static func mtu(forInterfaceName name: String) -> Int? {
        guard !name.isEmpty, name.utf8.count < Int(IFNAMSIZ) else { return nil }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        return mtu(forInterfaceName: name, socketFD: fd)
    }

    /// Inspects active (UP + RUNNING, non-loopback) LAN and tunnel interfaces with
    /// routable addresses via `SIOCGIFMTU`. Always run off `@MainActor`.
    static func activeLANAndTunnelInterfaces() -> [DroneInterfaceMTUSample] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { Darwin.freeifaddrs(first) }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { _ = Darwin.close(fd) }

        var candidates: [String: Bool] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr else { continue }
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0
            else { continue }
            let name = String(cString: entry.ifa_name)
            guard !isExcludedAuxiliaryInterface(name) else { continue }
            guard isRoutableAddress(addr) else { continue }
            let isTunnel = (flags & IFF_POINTOPOINT) != 0 || name.hasPrefix("utun")
            candidates[name] = (candidates[name] ?? false) || isTunnel
        }

        return candidates.keys.sorted().compactMap { name -> DroneInterfaceMTUSample? in
            guard let value = mtu(forInterfaceName: name, socketFD: fd), value > 0 else { return nil }
            return DroneInterfaceMTUSample(
                interfaceName: name,
                mtu: value,
                isTunnel: candidates[name] ?? false
            )
        }
    }

    static func lowMTUWarnings(
        from samples: [DroneInterfaceMTUSample],
        minimumMTU: Int = DroneTransportDefaults.minimumRecommendedMTU
    ) -> [DroneInterfaceMTUSample] {
        samples.filter { $0.mtu > 0 && $0.mtu < minimumMTU }
    }

    private static func mtu(forInterfaceName name: String, socketFD fd: Int32) -> Int? {
        var ifr = ifreq()
        withUnsafeMutableBytes(of: &ifr.ifr_name) { buffer in
            for (index, byte) in name.utf8.prefix(buffer.count - 1).enumerated() {
                buffer[index] = byte
            }
        }
        guard Darwin.ioctl(fd, siocgifmtuRequest, &ifr) == 0 else { return nil }
        let value = Int(ifr.ifr_ifru.ifru_mtu)
        return value > 0 ? value : nil
    }

    private static func isExcludedAuxiliaryInterface(_ name: String) -> Bool {
        name.hasPrefix("lo")
            || name.hasPrefix("awdl")
            || name.hasPrefix("llw")
            || name.hasPrefix("anpi")
            || name.hasPrefix("gif")
            || name.hasPrefix("stf")
            || name.hasPrefix("XHC")
            || name.hasPrefix("ap")
    }

    private static func isRoutableAddress(_ addr: UnsafePointer<sockaddr>) -> Bool {
        let family = Int32(addr.pointee.sa_family)
        if family == AF_INET {
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let value = UInt32(bigEndian: sin.sin_addr.s_addr)
            let isLoopback = (value & 0xFF00_0000) == 0x7F00_0000
            let isLinkLocal = (value & 0xFFFF_0000) == 0xA9FE_0000
            return value != 0 && !isLoopback && !isLinkLocal
        }
        if family == AF_INET6 {
            let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isUnspecified = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            return !isUnspecified && !isLoopback && !isLinkLocal
        }
        return false
    }
}

/// Optional read-only local `tailscaled` direct-vs-DERP path probe.
/// Never guesses Tailscale membership from CGNAT `100.64.0.0/10` alone — requires an
/// exact peer IP match inside `tailscale status --json` (`BackendState == "Running"`).
enum DroneTailscalePathProbe {
    private static let tailscaleIPv4Prefix: UInt32 = 0x6440_0000
    private static let tailscaleIPv4Mask: UInt32 = 0xFFC0_0000
    private static let tailscaleIPv6Prefix: [UInt8] = [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
    static let maxStatusBytes = 512 * 1_024
    private static let maxLocalAPIHeaderBytes = 16 * 1_024
    static let cacheTTL: TimeInterval = 15
    static let maxStaleCacheAge: TimeInterval = 300
    static let localAPISocketPaths = [
        "/var/run/tailscaled.socket",
        "/run/tailscale/tailscaled.sock",
    ]

    private struct StatusDocument: Decodable {
        let backendState: String?
        let peer: [String: PeerEntry]?

        private enum CodingKeys: String, CodingKey {
            case backendState = "BackendState"
            case peer = "Peer"
        }
    }

    private struct PeerEntry: Decodable {
        let tailscaleIPs: [String]?
        let curAddr: String?
        let relay: String?

        private enum CodingKeys: String, CodingKey {
            case tailscaleIPs = "TailscaleIPs"
            case curAddr = "CurAddr"
            case relay = "Relay"
        }
    }

    /// Returns true only when `ip` falls in CGNAT `100.64.0.0/10` or Tailscale ULA
    /// `fd7a:115c:a1e0::/48` (merely decides whether querying local `tailscaled` is worth doing;
    /// actual attribution ALWAYS requires a peer table match).
    static func isOverlayCandidateIP(_ ip: String) -> Bool {
        var v4 = in_addr()
        if ip.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            return (value & tailscaleIPv4Mask) == tailscaleIPv4Prefix
        }
        var v6 = in6_addr()
        if ip.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return bytes.count == 16 && Array(bytes.prefix(tailscaleIPv6Prefix.count)) == tailscaleIPv6Prefix
        }
        return false
    }

    /// Pure parser for `tailscale status --json`. Returns `nil` unless `BackendState == "Running"`
    /// AND `remoteIP` matches a peer's `TailscaleIPs` entry (preventing false attribution of
    /// NetBird/ZeroTier CGNAT `100.64.0.0/10` peers).
    static func parseStatusJSON(_ data: Data, matchingRemoteIP remoteIP: String) -> DroneTailscalePathHint? {
        guard !data.isEmpty, data.count <= maxStatusBytes else { return nil }
        guard let canonicalTarget = DroneTransportRouteSnapshot.classifyIPLiteral(remoteIP).ip else {
            return nil
        }
        guard let decoded = try? JSONDecoder().decode(StatusDocument.self, from: data),
              decoded.backendState == "Running",
              let peers = decoded.peer
        else { return nil }

        for peer in peers.values {
            guard let ips = peer.tailscaleIPs else { continue }
            let matched = ips.contains { candidate in
                DroneTransportRouteSnapshot.classifyIPLiteral(candidate).ip == canonicalTarget
            }
            guard matched else { continue }
            let curAddr = peer.curAddr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !curAddr.isEmpty {
                return DroneTailscalePathHint(kind: .direct, relayCode: nil, matchedPeerIP: true)
            }
            let relay = peer.relay?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !relay.isEmpty {
                return DroneTailscalePathHint(kind: .derp, relayCode: relay, matchedPeerIP: true)
            }
            return DroneTailscalePathHint(kind: .unknown, relayCode: nil, matchedPeerIP: true)
        }
        return nil
    }

    /// Lock-protected stale-while-revalidate status cache. `readNonBlockingAndRefreshIfNeeded()`
    /// ALWAYS returns immediately in O(1) without waiting on network I/O or subprocess spawns,
    /// coalescing asynchronous background refreshes onto a low-priority utility queue.
    final class StatusCache: @unchecked Sendable {
        private struct State {
            var fetchedAt: Date?
            var cachedData: Data?
            var refreshInFlight = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let ttl: TimeInterval
        private let maxStaleAge: TimeInterval
        private let queue: DispatchQueue
        private let now: @Sendable () -> Date
        private let fetcher: @Sendable () -> Data?

        init(
            ttl: TimeInterval = DroneTailscalePathProbe.cacheTTL,
            maxStaleAge: TimeInterval = DroneTailscalePathProbe.maxStaleCacheAge,
            queue: DispatchQueue = DispatchQueue(label: "app.blau.drone.tailscale-probe", qos: .utility),
            now: @escaping @Sendable () -> Date = Date.init,
            fetcher: @escaping @Sendable () -> Data?
        ) {
            self.ttl = max(0, ttl)
            self.maxStaleAge = max(self.ttl, maxStaleAge)
            self.queue = queue
            self.now = now
            self.fetcher = fetcher
        }

        func readNonBlockingAndRefreshIfNeeded() -> Data? {
            let currentTime = now()
            let decision = state.withLock { current -> (data: Data?, triggerRefresh: Bool) in
                let age = current.fetchedAt.map { currentTime.timeIntervalSince($0) }
                let isFresh = age.map { $0 >= 0 && $0 < ttl } ?? false
                let isUsable = age.map { $0 >= 0 && $0 < maxStaleAge } ?? false
                let trigger = !isFresh && !current.refreshInFlight
                if trigger {
                    current.refreshInFlight = true
                }
                return (isUsable ? current.cachedData : nil, trigger)
            }
            if decision.triggerRefresh {
                scheduleBackgroundRefresh()
            }
            return decision.data
        }

        func warmAsync() {
            _ = readNonBlockingAndRefreshIfNeeded()
        }

        func seed(_ data: Data?, fetchedAt: Date? = nil) {
            let timestamp = fetchedAt ?? now()
            state.withLock { current in
                current.cachedData = data
                current.fetchedAt = timestamp
            }
        }

        func lookupHint(forRemoteIP remoteIP: String) -> DroneTailscalePathHint? {
            guard DroneTailscalePathProbe.isOverlayCandidateIP(remoteIP) else { return nil }
            guard let statusData = readNonBlockingAndRefreshIfNeeded() else { return nil }
            return DroneTailscalePathProbe.parseStatusJSON(statusData, matchingRemoteIP: remoteIP)
        }

        private func scheduleBackgroundRefresh() {
            queue.async { [self] in
                let fresh = fetcher()
                let completedAt = now()
                state.withLock { current in
                    current.cachedData = fresh
                    current.fetchedAt = completedAt
                    current.refreshInFlight = false
                }
            }
        }
    }

    /// Parses a bounded HTTP/1.1 response from Tailscale's LocalAPI Unix socket
    /// (`GET /localapi/v0/status`), supporting both plain and chunked transfer encodings.
    static func decodeLocalAPIHTTPResponse(_ raw: Data) -> Data? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let split = raw.range(of: separator) else { return nil }
        let headerData = raw[raw.startIndex ..< split.lowerBound]
        guard !headerData.isEmpty, headerData.count <= maxLocalAPIHeaderBytes,
              let headerText = String(data: headerData, encoding: .utf8)
        else { return nil }
        let headerLines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = headerLines.first,
              statusLine.hasPrefix("HTTP/1.1 200") || statusLine.hasPrefix("HTTP/1.0 200")
        else { return nil }

        let isChunked = headerLines.dropFirst().contains { line in
            let lowered = line.lowercased()
            return lowered.hasPrefix("transfer-encoding:") && lowered.contains("chunked")
        }
        let bodySlice = raw[split.upperBound ..< raw.endIndex]
        if isChunked {
            return decodeChunkedBody(Data(bodySlice), maxBytes: maxStatusBytes)
        }
        guard !bodySlice.isEmpty, bodySlice.count <= maxStatusBytes else { return nil }
        return Data(bodySlice)
    }

    private static func decodeChunkedBody(_ body: Data, maxBytes: Int) -> Data? {
        var decoded = Data()
        var cursor = body.startIndex
        let crlf = Data([0x0D, 0x0A])
        while cursor < body.endIndex {
            guard let lineEnd = body.range(of: crlf, in: cursor ..< body.endIndex) else { return nil }
            let sizeLineData = body[cursor ..< lineEnd.lowerBound]
            guard let rawSizeLine = String(data: sizeLineData, encoding: .ascii) else { return nil }
            let sizeToken = rawSizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !sizeToken.isEmpty, sizeToken.count <= 8,
                  let chunkSize = Int(sizeToken, radix: 16), chunkSize >= 0
            else { return nil }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                return decoded.isEmpty ? nil : decoded
            }
            guard chunkSize <= maxBytes - decoded.count,
                  let chunkEnd = body.index(cursor, offsetBy: chunkSize, limitedBy: body.endIndex)
            else { return nil }
            decoded.append(body[cursor ..< chunkEnd])
            cursor = chunkEnd
            guard let trailingEnd = body.index(cursor, offsetBy: 2, limitedBy: body.endIndex),
                  body[cursor ..< trailingEnd] == crlf
            else { return nil }
            cursor = trailingEnd
        }
        return nil
    }

    /// Returns the cached Tailscale direct-vs-DERP hint immediately without blocking
    /// the handshake critical path, refreshing asynchronously in the background when stale.
    static func lookupHint(forRemoteIP remoteIP: String) -> DroneTailscalePathHint? {
        guard isOverlayCandidateIP(remoteIP) else { return nil }
        #if os(macOS)
        return cache.lookupHint(forRemoteIP: remoteIP)
        #else
        return nil
        #endif
    }

    /// Triggers a non-blocking background refresh of local Tailscale peer state.
    static func warmCacheAsync() {
        #if os(macOS)
        cache.warmAsync()
        #endif
    }

    #if os(macOS)
    private static let cache = StatusCache(fetcher: { fetchStatusJSON() })
    private static let trustedBinaryPaths = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]

    /// Queries Tailscale's local Unix socket (`GET /localapi/v0/status`) directly
    /// with strict timeout and byte caps, avoiding subprocess spawns whenever accessible.
    static func fetchStatusFromLocalAPISocket(
        path: String,
        timeoutMilliseconds: Int = 250
    ) -> Data? {
        guard !path.isEmpty else { return nil }
        var info = stat()
        guard stat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK
        else { return nil }

        var addr = sockaddr_un()
        let pathBytes = Array(path.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPathLen else { return nil }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            for (index, byte) in pathBytes.enumerated() {
                dest[index] = byte
            }
            dest[pathBytes.count] = 0
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let clampedMs = max(20, min(timeoutMilliseconds, 2_000))
        var timeout = timeval(
            tv_sec: clampedMs / 1_000,
            tv_usec: __darwin_suseconds_t((clampedMs % 1_000) * 1_000)
        )
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let request = Data("GET /localapi/v0/status HTTP/1.1\r\nHost: local-tailscaled.sock\r\nConnection: close\r\n\r\n".utf8)
        let wroteAll = request.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteAll else { return nil }

        let maxRawBytes = maxStatusBytes + maxLocalAPIHeaderBytes
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                guard response.count + n <= maxRawBytes else { return nil }
                response.append(contentsOf: buffer.prefix(n))
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return decodeLocalAPIHTTPResponse(response)
    }

    private static func fetchStatusJSON() -> Data? {
        for socketPath in localAPISocketPaths where Darwin.access(socketPath, R_OK | W_OK) == 0 {
            if let data = fetchStatusFromLocalAPISocket(path: socketPath) {
                return data
            }
        }
        return fetchStatusJSONViaCLI()
    }

    private static func fetchStatusJSONViaCLI() -> Data? {
        guard let binaryPath = trustedBinaryPaths.first(where: {
            Darwin.access($0, X_OK) == 0
        }) else { return nil }
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = ["status", "--json"]
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(500))
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer {
            timer.cancel()
            if process.isRunning {
                process.terminate()
            }
        }

        let data = stdout.fileHandleForReading.readData(ofLength: maxStatusBytes + 1)
        if data.count > maxStatusBytes {
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }
        return data
    }
    #endif
}

struct DroneConnectionID: Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum DroneTransportFailure: Error, Equatable {
    case invalidRole
    case invalidBonjourInstance
    case pairingNotFound
    case peerNotPaired
    case peerRevoked
    case connectionLimit
    case storage
    case authentication
    case identityMismatch
    case timedOut
    case protocolViolation
    case disconnected
}

enum DroneTransportEvent {
    case listening(port: UInt16)
    case connecting(id: DroneConnectionID, peerID: DronePeerID)
    case connected(id: DroneConnectionID, peerID: DronePeerID, hello: DroneHello)
    case envelope(id: DroneConnectionID, peerID: DronePeerID, envelope: DroneEnvelope)
    case pairingRequired(DronePairingRequest)
    case disconnected(id: DroneConnectionID, peerID: DronePeerID?)
    case failed(id: DroneConnectionID?, failure: DroneTransportFailure)
}
