import Foundation

// Message bodies for byte streams, session controls, and in-band tool-lease brokering (`leases.v1`).

struct DroneActivityBody: Codable, Equatable, Sendable {
    let command: String
    let shellPID: Int32
    let isIdle: Bool
    let lastOutputTimestamp: Double?
}

struct DroneWorkingDirectoryBody: Codable, Equatable, Sendable {
    let path: String
}

struct DroneResizeBody: Codable, Equatable, Sendable {
    let columns: UInt16
    let rows: UInt16
    let xpixel: UInt16?
    let ypixel: UInt16?

    init(
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16? = nil,
        ypixel: UInt16? = nil
    ) {
        self.columns = columns
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
    }
}

struct DroneEmptyBody: Codable, Equatable, Sendable {}

struct DroneAttachBody: Codable, Equatable, Sendable {
    let afterSequence: UInt64
    let afterOffset: UInt64
    let columns: UInt16?
    let rows: UInt16?
    let xpixel: UInt16?
    let ypixel: UInt16?
    let resyncIfGapped: Bool?

    init(
        afterSequence: UInt64,
        afterOffset: UInt64,
        columns: UInt16? = nil,
        rows: UInt16? = nil,
        xpixel: UInt16? = nil,
        ypixel: UInt16? = nil,
        resyncIfGapped: Bool? = nil
    ) {
        self.afterSequence = afterSequence
        self.afterOffset = afterOffset
        self.columns = columns
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
        self.resyncIfGapped = resyncIfGapped
    }
}

/// Optional capability-gated (`terminal.v2`) response body on `.attached` and
/// `.reconnected`, enabling 1-RTT VT mode/screen restoration on cold attach or
/// `outputGap` while keeping legacy `terminal.v1` `{}` empty responses intact.
struct DroneAttachedBody: Codable, Equatable, Sendable {
    struct Cursor: Codable, Equatable, Sendable {
        let sequence: UInt64
        let offset: UInt64

        init(sequence: UInt64, offset: UInt64) {
            self.sequence = sequence
            self.offset = offset
        }
    }

    let cursor: Cursor
    let didResync: Bool
    let droppedBytes: UInt64
    let columns: UInt16
    let rows: UInt16
    let xpixel: UInt16?
    let ypixel: UInt16?

    enum CodingKeys: String, CodingKey {
        case cursor
        case didResync
        case droppedBytes
        case columns
        case rows
        case xpixel
        case ypixel
    }

    init(
        cursor: Cursor,
        didResync: Bool = false,
        droppedBytes: UInt64 = 0,
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16? = nil,
        ypixel: UInt16? = nil
    ) {
        self.cursor = cursor
        self.didResync = didResync
        self.droppedBytes = droppedBytes
        self.columns = columns
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
    }
}

struct DroneInputBody: Codable, Equatable, Sendable {
    let data: Data
    /// Where `data` starts in everything sent to a pipe; terminals omit it.
    var offset: UInt64?

    var maximumBytes: Int { offset == nil ? DroneLimits.maxInputBytes : DroneLimits.maxPipeInputBytes }
}

struct DroneFastCommandBody: Codable, Equatable, Sendable {
    let command: String
}

/// Authenticated in-band request (`leases.v1`) to mint or refresh a worker-owned
/// `DroneToolLease` strictly clamped to `controllerGrants[pairingID] ∩ permissionCeiling`.
struct DroneToolLeaseRequestBody: Codable, Equatable, Sendable {
    let workspaceID: UUID
    let permissions: [String]
    let lifetimeSeconds: TimeInterval?
    let replaceLeaseID: UUID?

    init(
        workspaceID: UUID,
        permissions: [String],
        lifetimeSeconds: TimeInterval? = nil,
        replaceLeaseID: UUID? = nil
    ) {
        self.workspaceID = workspaceID
        self.permissions = permissions
        self.lifetimeSeconds = lifetimeSeconds
        self.replaceLeaseID = replaceLeaseID
    }
}

/// Authenticated in-band response (`leases.v1`) pairing the worker-minted `DroneToolLease`
/// (with worker-epoch `expiresAt`) with a relative `ttlSeconds` to avoid clock-skew failures.
struct DroneToolLeaseGrantedBody: Codable, Equatable, Sendable {
    let lease: DroneToolLease
    let permissions: [String]
    let ttlSeconds: TimeInterval

    init(
        lease: DroneToolLease,
        permissions: [String],
        ttlSeconds: TimeInterval
    ) {
        self.lease = lease
        self.permissions = permissions
        self.ttlSeconds = ttlSeconds
    }

    func localExpiration(receivedAt: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval {
        receivedAt + ttlSeconds
    }
}

/// Authenticated in-band request (`leases.v1`) for a controller to revoke its own
/// tool lease(s) by lease ID, workspace ID, or all leases for that controller.
struct DroneToolLeaseRevokeBody: Codable, Equatable, Sendable {
    let leaseID: UUID?
    let workspaceID: UUID?

    init(leaseID: UUID? = nil, workspaceID: UUID? = nil) {
        self.leaseID = leaseID
        self.workspaceID = workspaceID
    }
}

extension DroneControllerPermissions {
    static let toolPermissions: DroneControllerPermissions = [.files, .jobs, .git, .agent]
    static let validToolPermissionNames = ["files", "jobs", "git", "agent"]

    static func toolPermissions(from names: [String]) -> DroneControllerPermissions? {
        guard !names.isEmpty, names.count <= validToolPermissionNames.count,
              Set(names).count == names.count else { return nil }
        var result: DroneControllerPermissions = []
        for name in names {
            switch name {
            case "files": result.insert(.files)
            case "jobs": result.insert(.jobs)
            case "git": result.insert(.git)
            case "agent": result.insert(.agent)
            default: return nil
            }
        }
        return result
    }

    var canonicalToolNames: [String] {
        let pairs: [(DroneControllerPermissions, String)] = [
            (.agent, "agent"), (.files, "files"), (.git, "git"), (.jobs, "jobs"),
        ]
        return pairs.compactMap { contains($0.0) ? $0.1 : nil }
    }
}

extension DroneMessageKind {
    var isLeaseBroker: Bool {
        switch self {
        case .requestToolLease, .toolLeaseGranted, .revokeLease, .leaseRevoked: true
        default: false
        }
    }
}

extension DroneEnvelope {
    static func validatePixelDimensions(xpixel: UInt16?, ypixel: UInt16?) throws {
        if let xpixel, xpixel > DroneLimits.maxTerminalPixelDimension {
            throw DroneProtocolError.malformedMessage
        }
        if let ypixel, ypixel > DroneLimits.maxTerminalPixelDimension {
            throw DroneProtocolError.malformedMessage
        }
    }

    func validateAttachBody() throws {
        guard case .attach(let value) = body else {
            throw DroneProtocolError.malformedMessage
        }
        if value.columns != nil || value.rows != nil {
            guard let columns = value.columns, let rows = value.rows else {
                throw DroneProtocolError.malformedMessage
            }
            try Self.validate(rows: rows, columns: columns)
        }
        try Self.validatePixelDimensions(xpixel: value.xpixel, ypixel: value.ypixel)
    }

    func validateAttachedResponse() throws {
        try validateResponse(sessionRequired: true, idempotencyRequired: false)
        guard idempotencyKey == nil else { throw DroneProtocolError.malformedMessage }
        switch body {
        case .empty:
            break
        case .attached(let attached):
            try Self.validate(rows: attached.rows, columns: attached.columns)
            try Self.validatePixelDimensions(xpixel: attached.xpixel, ypixel: attached.ypixel)
            if !attached.didResync {
                guard attached.droppedBytes == 0 else {
                    throw DroneProtocolError.malformedMessage
                }
            }
        default:
            throw DroneProtocolError.malformedMessage
        }
    }

    func validateLeaseBroker() throws {
        guard requestID != nil, sessionID == nil, lease == nil, idempotencyKey == nil else {
            throw DroneProtocolError.malformedMessage
        }
        switch kind {
        case .requestToolLease:
            guard case .requestToolLease(let request) = body,
                  !request.permissions.isEmpty,
                  request.permissions.count <= DroneControllerPermissions.validToolPermissionNames.count,
                  Set(request.permissions).count == request.permissions.count,
                  request.permissions.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 16 }),
                  request.lifetimeSeconds?.isFinite != false
            else { throw DroneProtocolError.malformedMessage }
        case .toolLeaseGranted:
            guard case .toolLeaseGranted(let granted) = body,
                  granted.lease.expiresAt.isFinite,
                  granted.ttlSeconds.isFinite,
                  granted.ttlSeconds > 0,
                  let resolved = DroneControllerPermissions.toolPermissions(from: granted.permissions)
            else { throw DroneProtocolError.malformedMessage }
            let maxTTL = resolved.contains(.agent)
                ? DroneToolLeaseRegistry.maximumAgentLifetime
                : DroneToolLeaseRegistry.maximumLifetime
            guard granted.ttlSeconds <= maxTTL else { throw DroneProtocolError.malformedMessage }
        case .revokeLease:
            guard case .revokeLease = body else { throw DroneProtocolError.malformedMessage }
        case .leaseRevoked:
            guard case .empty = body else { throw DroneProtocolError.malformedMessage }
        default:
            throw DroneProtocolError.malformedMessage
        }
    }
}

extension DroneToolLeaseRegistry {
    func owner(of leaseID: UUID) -> UUID? {
        grants[leaseID]?.lease.controllerID
    }

    func hasPermissions(
        _ required: DroneControllerPermissions,
        leaseID: UUID,
        controllerID: UUID,
        now: TimeInterval
    ) -> Bool {
        guard !required.isEmpty,
              let grant = grants[leaseID],
              grant.lease.controllerID == controllerID,
              grant.lease.expiresAt.isFinite,
              grant.lease.expiresAt > now
        else { return false }
        return grant.permissions.isSuperset(of: required)
    }

    mutating func issue(
        controllerID: UUID,
        workspaceID: UUID,
        permissions: DroneControllerPermissions,
        lifetime: TimeInterval,
        now: TimeInterval,
        replacing replaceLeaseID: UUID?
    ) throws -> DroneToolLease {
        let toolPermissions = DroneControllerPermissions.toolPermissions
        let maxLifetime = permissions.contains(.agent)
            ? Self.maximumAgentLifetime
            : Self.maximumLifetime
        guard !permissions.isEmpty, permissions.isSubset(of: toolPermissions),
              now.isFinite, lifetime.isFinite, lifetime > 0,
              lifetime <= maxLifetime, (now + lifetime).isFinite
        else { throw DroneProtocolError.unauthorized }
        if let replaceLeaseID, let existing = grants[replaceLeaseID],
           existing.lease.controllerID != controllerID {
            throw DroneProtocolError.unauthorized
        }
        grants = grants.filter { $0.value.lease.expiresAt > now }
        let replacingOwnedSlot = replaceLeaseID.flatMap { grants[$0] }?.lease.controllerID == controllerID
        let effectiveTotal = grants.count - (replacingOwnedSlot ? 1 : 0)
        let controllerCount = grants.values.filter { $0.lease.controllerID == controllerID }.count
            - (replacingOwnedSlot ? 1 : 0)
        guard effectiveTotal < Self.maximumLeases,
              controllerCount < Self.maximumLeasesPerController
        else { throw DroneProtocolError.resourceLimit }
        if let replaceLeaseID, replacingOwnedSlot {
            grants.removeValue(forKey: replaceLeaseID)
        }
        let lease = DroneToolLease(
            id: UUID(), controllerID: controllerID, droneID: droneID,
            jobID: DroneJobID(), workspaceID: workspaceID, expiresAt: now + lifetime
        )
        grants[lease.id] = Grant(lease: lease, permissions: permissions)
        return lease
    }

    @discardableResult
    mutating func revoke(leaseID: UUID, controllerID: UUID) -> Bool {
        guard grants[leaseID]?.lease.controllerID == controllerID else { return false }
        grants.removeValue(forKey: leaseID)
        return true
    }

    @discardableResult
    mutating func revoke(controllerID: UUID, workspaceID: UUID) -> Set<UUID> {
        let matching = grants.compactMap { id, grant in
            grant.lease.controllerID == controllerID && grant.lease.workspaceID == workspaceID ? id : nil
        }
        for id in matching { grants.removeValue(forKey: id) }
        return Set(matching)
    }

    @discardableResult
    mutating func revoke(controllerID: UUID, permissions: DroneControllerPermissions) -> Set<UUID> {
        guard !permissions.isEmpty else { return [] }
        let matching = grants.compactMap { id, grant in
            grant.lease.controllerID == controllerID && !grant.permissions.isDisjoint(with: permissions) ? id : nil
        }
        for id in matching { grants.removeValue(forKey: id) }
        return Set(matching)
    }

    @discardableResult
    mutating func stripPermissions(
        _ removed: DroneControllerPermissions,
        for controllerID: UUID,
        now: TimeInterval? = nil
    ) -> (revokedLeaseIDs: Set<UUID>, narrowedLeaseIDs: Set<UUID>) {
        guard !removed.isEmpty else { return ([], []) }
        var revokedIDs = Set<UUID>()
        var narrowedIDs = Set<UUID>()
        for (id, grant) in grants where grant.lease.controllerID == controllerID {
            guard !grant.permissions.isDisjoint(with: removed) else { continue }
            let remaining = grant.permissions.subtracting(removed)
            let exceedsStandardTTL: Bool
            if let now, removed.contains(.agent), grant.permissions.contains(.agent) {
                exceedsStandardTTL = grant.lease.expiresAt > now + Self.maximumLifetime
            } else {
                exceedsStandardTTL = false
            }
            if remaining.isEmpty || exceedsStandardTTL {
                grants.removeValue(forKey: id)
                revokedIDs.insert(id)
            } else {
                grants[id] = Grant(lease: grant.lease, permissions: remaining)
                narrowedIDs.insert(id)
            }
        }
        return (revokedIDs, narrowedIDs)
    }
}

extension DroneCreateBody {
    /// A pipe is a command and nothing else: no secrets, harness, or settings.
    func validatePipe() throws {
        guard let pipe else { return }
        guard !pipe.isEmpty, !pipe.utf8.contains(0), pipe.utf8.count <= DroneLimits.maxCommandTemplateTotalBytes,
              environment.isEmpty, envReferences == nil, workspaceKey == nil, harness == nil, harvest == nil,
              commandTemplate == nil, templateVariables == nil
        else { throw DroneProtocolError.malformedMessage }
    }
}

/// Per-connection lock-free JSON/binary envelope coder, eliminating global
/// `NSLock` contention across concurrent Drone channels.
final class DroneProtocolCoder {
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    init() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
    }

    func encode(_ envelope: DroneEnvelope) throws -> Data {
        try envelope.validate()
        let data = try encoder.encode(envelope)
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    func decode(_ data: Data) throws -> DroneEnvelope {
        guard !data.isEmpty else { throw DroneProtocolError.malformedMessage }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let envelope = try decoder.decode(DroneEnvelope.self, from: data)
        try envelope.validate()
        return envelope
    }

    func encodeNegotiated(
        _ envelope: DroneEnvelope,
        allowBinary: Bool,
        allowCompression: Bool = false
    ) throws -> Data {
        guard allowBinary else { return try encode(envelope) }
        try envelope.validate()
        if let binary = try DroneProtocolCodec.encodeBinaryIfSupported(
            envelope,
            allowCompression: allowCompression
        ) {
            guard binary.count <= DroneLimits.maxEnvelopeBytes else {
                throw DroneProtocolError.messageTooLarge
            }
            return binary
        }
        let data = try encoder.encode(envelope)
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    func decodeNegotiated(
        _ data: Data,
        allowBinary: Bool,
        allowCompression: Bool = false
    ) throws -> DroneEnvelope {
        guard !data.isEmpty else { throw DroneProtocolError.malformedMessage }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        if allowBinary, data[data.startIndex] == DroneProtocolCodec.binaryFrameMagic {
            let envelope = try DroneProtocolCodec.decodeBinary(
                data,
                allowCompression: allowCompression
            )
            try envelope.validate()
            return envelope
        }
        let envelope = try decoder.decode(DroneEnvelope.self, from: data)
        try envelope.validate()
        return envelope
    }

    func encodeHello(_ hello: DroneHello) throws -> Data {
        try hello.validate()
        let data = try encoder.encode(hello)
        guard data.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    func decodeHello(_ data: Data) throws -> DroneHello {
        guard !data.isEmpty, data.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let hello = try decoder.decode(DroneHello.self, from: data)
        try hello.validate()
        return hello
    }
}

// MARK: - Tool Streaming v2 Wire Telemetry & Tail-Resync (`tools.v2`)

enum DroneToolProtocolVersion: Equatable, Hashable, Sendable {
    case v1
    case v2
}

struct DroneProcessResourceUsage: Codable, Equatable, Sendable {
    let userCpuMicros: UInt64
    let sysCpuMicros: UInt64
    let peakRssBytes: UInt64

    init(userCpuMicros: UInt64, sysCpuMicros: UInt64, peakRssBytes: UInt64) {
        self.userCpuMicros = userCpuMicros
        self.sysCpuMicros = sysCpuMicros
        self.peakRssBytes = peakRssBytes
    }
}

/// Optional response body on `.toolAttached` under negotiated `tools.v2`.
/// Legacy `tools.v1` peers continue to send and receive an empty `{}` body.
struct DroneToolAttachedBody: Codable, Equatable, Sendable {
    let resynced: Bool
    let nextSequence: UInt64
    let offsets: DroneToolStreamOffsets
    let droppedBytes: DroneToolStreamOffsets
    let droppedEvents: UInt64

    enum CodingKeys: String, CodingKey {
        case resynced
        case nextSequence
        case offsets
        case droppedBytes
        case droppedEvents
    }

    init(
        resynced: Bool = false,
        nextSequence: UInt64,
        offsets: DroneToolStreamOffsets,
        droppedBytes: DroneToolStreamOffsets = DroneToolStreamOffsets(),
        droppedEvents: UInt64 = 0
    ) {
        self.resynced = resynced
        self.nextSequence = nextSequence
        self.offsets = offsets
        self.droppedBytes = droppedBytes
        self.droppedEvents = droppedEvents
    }

    var totalDroppedBytes: UInt64 {
        let (ab, o1) = droppedBytes.standardOutput.addingReportingOverflow(droppedBytes.standardError)
        let (abc, o2) = ab.addingReportingOverflow(droppedBytes.diff)
        return (o1 || o2) ? UInt64.max : abc
    }
}

extension DroneToolValidation {
    static let maxFailureReasonBytes = 512

    static func validate(attached: DroneToolAttachedBody) throws {
        if !attached.resynced {
            guard attached.droppedEvents == 0,
                  attached.droppedBytes == DroneToolStreamOffsets()
            else { throw DroneProtocolError.malformedMessage }
        }
        guard attached.droppedBytes.standardOutput <= attached.offsets.standardOutput,
              attached.droppedBytes.standardError <= attached.offsets.standardError,
              attached.droppedBytes.diff <= attached.offsets.diff,
              attached.droppedEvents <= attached.nextSequence
        else { throw DroneProtocolError.malformedMessage }
    }

    static func validateCompletionV2Fields(_ completion: DroneToolCompletionBody) throws {
        if let signal = completion.signal {
            guard (1 ... 64).contains(signal) else { throw DroneProtocolError.malformedMessage }
        }
        if let failureCode = completion.failureCode {
            guard !failureCode.isEmpty,
                  failureCode.utf8.count <= 64,
                  failureCode.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
            else { throw DroneProtocolError.malformedMessage }
        }
        if let failureReason = completion.failureReason {
            guard failureReason.utf8.count <= maxFailureReasonBytes,
                  !failureReason.utf8.contains(0)
            else { throw DroneProtocolError.malformedMessage }
        }
    }
}
