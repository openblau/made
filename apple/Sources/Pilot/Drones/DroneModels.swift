import Foundation

struct DroneHardwarePresentation: Codable, Equatable, Sendable {
    var model: String
    var processor: String

    init(model: String = "", processor: String = "") {
        self.model = model
        self.processor = processor
    }

    static let unknown = DroneHardwarePresentation()

    var displayText: String {
        [model, processor].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func validate() throws {
        guard model.utf8.count <= 128, processor.utf8.count <= 128 else {
            throw DroneRegistryError.invalidMetadata
        }
    }
}

enum DroneEndpoint: Codable, Equatable, Hashable, Sendable {
    case hostPort(host: String, port: UInt16)
    case bonjour(name: String, type: String, domain: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case host
        case port
        case name
        case type
        case domain
    }

    private enum Kind: String, Codable {
        case hostPort
        case bonjour
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .hostPort:
            self = .hostPort(
                host: try container.decode(String.self, forKey: .host),
                port: try container.decode(UInt16.self, forKey: .port)
            )
        case .bonjour:
            self = .bonjour(
                name: try container.decode(String.self, forKey: .name),
                type: try container.decode(String.self, forKey: .type),
                domain: try container.decode(String.self, forKey: .domain)
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hostPort(let host, let port):
            try container.encode(Kind.hostPort, forKey: .kind)
            try container.encode(host, forKey: .host)
            try container.encode(port, forKey: .port)
        case .bonjour(let name, let type, let domain):
            try container.encode(Kind.bonjour, forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(type, forKey: .type)
            try container.encode(domain, forKey: .domain)
        }
    }

    static func manual(host: String, portText: String) throws -> DroneEndpoint {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let unbracketedHost = host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast())
            : host
        guard !unbracketedHost.isEmpty,
              unbracketedHost.utf8.count <= 253,
              !unbracketedHost.contains("/"),
              !unbracketedHost.contains("@"),
              !unbracketedHost.contains(where: { $0.isWhitespace }),
              let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              port > 0
        else { throw DroneRegistryError.invalidEndpoint }
        return .hostPort(host: unbracketedHost, port: port)
    }

    func validate() throws {
        switch self {
        case .hostPort(let host, let port):
            guard !host.isEmpty, host.utf8.count <= 253, port > 0,
                  !host.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" })
            else { throw DroneRegistryError.invalidEndpoint }
        case .bonjour(let name, let type, let domain):
            guard !name.isEmpty, name.utf8.count <= 63,
                  type == "_blau-drone._tcp", domain.utf8.count <= 253
            else { throw DroneRegistryError.invalidEndpoint }
        }
    }

    var displayText: String {
        switch self {
        case .hostPort(let host, let port):
            host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        case .bonjour(let name, _, _):
            name
        }
    }
}

struct DroneAuthenticatedPeer: Equatable, Sendable {
    var identityFingerprint: String
    var hardware: DroneHardwarePresentation
    var hello: DroneHello
    var authenticatedViaFleetEnrollment: Bool

    init(
        identityFingerprint: String,
        hardware: DroneHardwarePresentation,
        hello: DroneHello,
        authenticatedViaFleetEnrollment: Bool = false
    ) {
        self.identityFingerprint = identityFingerprint
        self.hardware = hardware
        self.hello = hello
        self.authenticatedViaFleetEnrollment = authenticatedViaFleetEnrollment
    }

    func validate() throws {
        guard !identityFingerprint.isEmpty,
              identityFingerprint.utf8.count <= 128,
              hello.selectedVersion != nil
        else { throw DroneTransportError.incompatible }
        try hardware.validate()
        try hello.validate()
    }
}

enum DroneLastKnownStatus: String, Codable, Sendable {
    case pairing
    case online
    case offline
    case unauthorized
    case incompatible
    case busy
}

struct DroneRecord: Codable, Equatable, Identifiable, Sendable {
    static let maxEndpoints = 8

    let id: UUID
    var name: String
    var hardware: DroneHardwarePresentation
    var endpoints: [DroneEndpoint]
    var capabilities: [String]
    var supportedVersions: [UInt16]
    var negotiatedVersion: UInt16?
    var lastKnownStatus: DroneLastKnownStatus
    var discoveryID: String?
    var verifiedIdentityFingerprint: String?
    var createdAt: Date
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        endpoints: [DroneEndpoint],
        discoveryID: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.hardware = .unknown
        self.endpoints = endpoints
        self.capabilities = []
        self.supportedVersions = []
        self.negotiatedVersion = nil
        self.lastKnownStatus = .pairing
        self.discoveryID = discoveryID
        self.verifiedIdentityFingerprint = nil
        self.createdAt = createdAt
        self.lastConnectedAt = nil
    }

    func validate() throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, name.utf8.count <= 80,
              !endpoints.isEmpty, endpoints.count <= Self.maxEndpoints,
              Set(endpoints).count == endpoints.count,
              capabilities.count <= DroneLimits.maxCapabilities,
              Set(capabilities).count == capabilities.count,
              supportedVersions.count <= DroneLimits.maxProtocolVersions,
              Set(supportedVersions).count == supportedVersions.count,
              discoveryID?.utf8.count ?? 0 <= 253,
              verifiedIdentityFingerprint?.utf8.count ?? 0 <= 128
        else { throw DroneRegistryError.invalidMetadata }
        try hardware.validate()
        try endpoints.forEach { try $0.validate() }
        if let negotiatedVersion {
            guard supportedVersions.contains(negotiatedVersion) else {
                throw DroneRegistryError.invalidMetadata
            }
        }
    }

    mutating func applyAuthenticatedPeer(_ peer: DroneAuthenticatedPeer, at date: Date) {
        if !peer.hardware.displayText.isEmpty || hardware.displayText.isEmpty {
            hardware = peer.hardware
        }
        if Self.isLegacyGeneratedName(name),
           let advertised = peer.hello.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !advertised.isEmpty, advertised.utf8.count <= 80 {
            name = advertised
        }
        capabilities = peer.hello.capabilities
        supportedVersions = peer.hello.supportedVersions
        negotiatedVersion = peer.hello.selectedVersion
        verifiedIdentityFingerprint = peer.identityFingerprint
        lastKnownStatus = .online
        lastConnectedAt = date
    }

    static func isLegacyGeneratedName(_ value: String) -> Bool {
        guard value.hasPrefix("drone-") else { return false }
        let remainder = String(value.dropFirst("drone-".count))
        return UUID(uuidString: remainder) != nil
    }

    /// Validated hostname identifier suitable for `DroneWorktreeRecord` and
    /// `DroneFleetNodeSnapshot` (no whitespace, `/`, `@`, or NUL bytes; <= 253 UTF-8 bytes).
    var fleetHostname: String {
        for endpoint in endpoints {
            switch endpoint {
            case .hostPort(let host, _):
                if Self.isValidFleetHostname(host) { return host }
            case .bonjour(let name, _, _):
                let sanitized = Self.sanitizedFleetHostname(name)
                if Self.isValidFleetHostname(sanitized) { return sanitized }
            }
        }
        let fallback = Self.sanitizedFleetHostname(name)
        return Self.isValidFleetHostname(fallback) ? fallback : id.uuidString
    }

    private static func isValidFleetHostname(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 253
            && !value.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" })
            && !value.utf8.contains(0)
    }

    private static func sanitizedFleetHostname(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(trimmed.unicodeScalars.count, 253))
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "/" || scalar == "@" {
                scalars.append("-")
            } else {
                scalars.append(scalar)
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        if cleaned.utf8.count <= 253 { return cleaned }
        return String(cleaned.utf8.prefix(253)) ?? ""
    }
}

enum DroneRegistryError: Error, Equatable {
    case invalidName
    case invalidEndpoint
    case invalidMetadata
    case registryFull
    case duplicateDrone
    case missingDrone
    case persistenceUnavailable
}

enum DroneConnectionIssue: String, Codable, Equatable, Sendable {
    case transportUnavailable
    case connectionFailed
    case timedOut
    case disconnected
    case heartbeatTimedOut
    case pairingRequired
    case unauthorized
    case revoked
    case identityMismatch
    case incompatible
    case busy
    case remoteRejected
    case revocationFailed

    var isTerminal: Bool {
        switch self {
        case .transportUnavailable, .pairingRequired, .unauthorized, .revoked,
             .identityMismatch, .incompatible, .remoteRejected, .revocationFailed:
            true
        case .connectionFailed, .timedOut, .disconnected, .heartbeatTimedOut, .busy:
            false
        }
    }
}

enum DroneTransportError: Error, Equatable {
    case transportUnavailable
    case connectionFailed
    case timedOut
    case disconnected
    case heartbeatTimedOut
    case pairingRequired
    case unauthorized
    case revoked
    case identityMismatch
    case incompatible
    case busy
    case remoteRejected
    case revocationFailed
}

enum DroneConnectionState: Equatable, Sendable {
    case pairing
    case connecting(attempt: Int)
    case connected(DroneAuthenticatedPeer)
    case offline(issue: DroneConnectionIssue, retryAttempt: Int?)
    case unauthorized(DroneConnectionIssue)
    case incompatible
    case busy(retryAttempt: Int)
    case forgetting

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct DroneDiagnosticEntry: Equatable, Sendable {
    var timestamp: Date
    var event: String
}

struct DroneDiagnostics: Equatable, Sendable {
    static let maxEntries = 20

    var generation: UInt64 = 0
    var connectAttempts = 0
    var successfulConnections = 0
    var lastHeartbeatAt: Date?
    var lastMachineHeartbeatAt: Date?
    var machineStatus: DroneMachineStatus?
    var activeJobId: String?
    var linkClass: DroneLinkClass?
    var throughputMbps: Double?
    var latencyMs: Double?
    var lastIssue: DroneConnectionIssue?
    var lastEndpoint: DroneEndpoint?
    var entries: [DroneDiagnosticEntry] = []

    mutating func record(_ event: String, at date: Date) {
        entries.append(DroneDiagnosticEntry(timestamp: date, event: event))
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }
}

/// Errors raised by Pilot-side fleet offload orchestration (§2, §6, §7, §8).
enum DroneFleetOffloadError: Error, Equatable, Sendable {
    case droneNotFound(UUID)
    case droneNotConnected(UUID)
    case droneDraining(UUID)
    case syncFailed(code: String, retryable: Bool, retryAfterMs: Int?)
    case workspaceLockedExhausted(workspaceId: String, attempts: Int, lastRetryAfterMs: Int?)
    case tipMismatch(expected: String, actual: String)
    case invalidHarvestArtifact
    case harvestChecksumMismatch(expected: String, actual: String)
    case harvestSizeMismatch(expected: Int, actual: Int)
    case harvestArchiveTooLarge(bytes: Int, limit: Int)
    case unexpectedResponse
}

/// Result of a Pilot → Drone git-bundle `toolSync` operation (§2, §6, §9).
struct DroneWorkspaceSyncOutcome: Equatable, Sendable {
    let droneID: UUID
    let droneHostname: String
    let workspaceId: String
    let tip: String
    let baseRef: String?
    let compression: DroneBundleCompression
    let objectCount: Int
    let wasUpToDate: Bool
    let attempts: Int
    let worktreeRecord: DroneWorktreeRecord
}

/// Verified harvest tar archive retrieved from a Drone via `toolRead` (§8).
struct DroneFetchedHarvest: Equatable, Sendable {
    let droneID: UUID
    let artifact: DroneHarvestArtifact
    let archiveData: Data
    let sha256: String
    let savedURL: URL?
}

/// Pilot-side request to schedule, sync, and start an offloaded agent job (§2, §4, §7, §8).
struct DroneAgentJobRequest: Equatable, Sendable {
    let id: UUID
    let repoURL: URL
    let workspaceID: UUID
    let workspaceKey: String?
    let environment: [String: String]
    let envReferences: [String: String]?
    let harness: String?
    let commandTemplate: [String]?
    let harvest: DroneHarvestSpec?
    let columns: UInt16
    let rows: UInt16
    let priority: Int
    let estimatedDurationSeconds: TimeInterval?

    init(
        id: UUID = UUID(),
        repoURL: URL,
        workspaceID: UUID = DroneWorkspaceIDs.default,
        workspaceKey: String? = nil,
        environment: [String: String] = [:],
        envReferences: [String: String]? = nil,
        harness: String? = nil,
        commandTemplate: [String]? = nil,
        harvest: DroneHarvestSpec? = nil,
        columns: UInt16 = 80,
        rows: UInt16 = 24,
        priority: Int = 0,
        estimatedDurationSeconds: TimeInterval? = nil
    ) {
        self.id = id
        self.repoURL = repoURL
        self.workspaceID = workspaceID
        self.workspaceKey = workspaceKey
        self.environment = environment
        self.envReferences = envReferences
        self.harness = harness
        self.commandTemplate = commandTemplate
        self.harvest = harvest
        self.columns = columns
        self.rows = rows
        self.priority = priority
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }

    var effectiveWorkspaceId: String {
        workspaceKey ?? workspaceID.uuidString
    }

    var createBody: DroneCreateBody {
        DroneCreateBody(
            workspaceID: workspaceID,
            environment: environment,
            columns: columns,
            rows: rows,
            workspaceKey: workspaceKey,
            envReferences: envReferences,
            harness: harness,
            commandTemplate: commandTemplate,
            harvest: harvest
        )
    }
}

/// Result of a dispatched offloaded agent job after `toolSync` + `create` + `worktrees.json` update.
struct DroneAgentDispatchedJob: Equatable, Sendable {
    let requestID: UUID
    let droneID: UUID
    let droneHostname: String
    let workspaceId: String
    let sessionID: DroneSessionID
    let syncOutcome: DroneWorkspaceSyncOutcome
    let worktreeRecord: DroneWorktreeRecord
}

/// Scheduling and dispatch outcome for `DroneStore.offloadAgentJob(...)`.
enum DroneAgentOffloadOutcome: Equatable, Sendable {
    case dispatched(DroneAgentDispatchedJob)
    case queued(requestID: UUID, position: Int, estimatedWaitSeconds: TimeInterval?)
}
