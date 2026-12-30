import Compression
import Foundation

struct DroneSessionID: Codable, Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

struct DroneJobID: Codable, Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum DroneWorkspaceIDs {
    static let `default` = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
}

// Message bodies for byte streams, session controls, and in-band tool-lease brokering (`leases.v1`).

struct DroneActivityBody: Codable, Equatable, Sendable {
    let command: String
    let shellPID: Int32
    let isIdle: Bool
    let lastOutputTimestamp: Double?
}

struct DroneSessionPort: Codable, Equatable, Hashable, Sendable {
    let sessionID: UUID
    let port: UInt16
    let bindFamily: String
    let pid: Int32
    let processName: String
}

struct DronePortList: Codable, Equatable, Sendable {
    let listeners: [DroneSessionPort]

    init(_ listeners: [DroneSessionPort]) { self.listeners = listeners }

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var items: [DroneSessionPort] = []
        while !list.isAtEnd {
            guard items.count < 64 else { throw DroneProtocolError.messageTooLarge }
            items.append(try list.decode(DroneSessionPort.self))
        }
        listeners = items
    }

    func encode(to encoder: Encoder) throws {
        var list = encoder.unkeyedContainer()
        for item in listeners { try list.encode(item) }
    }

    func validate(session: UUID?) throws {
        guard let session, listeners.count <= 64, Set(listeners).count == listeners.count, listeners.allSatisfy({
            $0.sessionID == session && $0.port > 0 && $0.pid > 0 && ["ipv4", "ipv6"].contains($0.bindFamily) &&
                $0.processName.utf8.count <= 192 && $0.processName.unicodeScalars.allSatisfy { scalar in
                    !CharacterSet.controlCharacters.contains(scalar) && !scalar.properties.isDefaultIgnorableCodePoint
                }
        }) else { throw DroneProtocolError.malformedMessage }
    }
}

struct DroneWorkingDirectoryBody: Codable, Equatable, Sendable {
    let path: String
}

struct DroneResizeBody: Codable, Equatable, Sendable {
    let columns: UInt16
    let rows: UInt16
    var pixelWidth: UInt16?
    var pixelHeight: UInt16?
}

struct DroneEmptyBody: Codable, Equatable, Sendable {}

struct DroneCreateBody: Codable, Equatable, Sendable {
    let workspaceID: UUID
    let environment: [String: String]
    let columns: UInt16
    let rows: UInt16
    let pixelWidth: UInt16?
    let pixelHeight: UInt16?
    let workspaceKey: String?
    let envReferences: [String: String]?
    let harness: String?
    let commandTemplate: [String]?
    let templateVariables: [String: String]?
    let harvest: DroneHarvestSpec?
    /// A shell command to run with plain pipes instead of a terminal. Input to
    /// it carries offsets, and its output waits for acknowledgement.
    let pipe: String?

    init(
        workspaceID: UUID,
        environment: [String: String],
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16? = nil,
        pixelHeight: UInt16? = nil,
        workspaceKey: String? = nil,
        envReferences: [String: String]? = nil,
        harness: String? = nil,
        commandTemplate: [String]? = nil,
        templateVariables: [String: String]? = nil,
        harvest: DroneHarvestSpec? = nil,
        pipe: String? = nil
    ) {
        self.workspaceID = workspaceID
        self.environment = environment
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.workspaceKey = workspaceKey
        self.envReferences = envReferences
        self.harness = harness
        self.commandTemplate = commandTemplate
        self.templateVariables = templateVariables
        self.harvest = harvest
        self.pipe = pipe
    }

    var effectiveWorkspaceId: String {
        workspaceKey ?? workspaceID.uuidString
    }

    var requiresAgentGrant: Bool {
        harness != nil || (envReferences?.isEmpty == false)
    }
}

struct DroneTerminalCursor: Codable, Equatable, Sendable {
    static let zero = DroneTerminalCursor(sequence: 0, offset: 0)

    let sequence: UInt64
    let offset: UInt64

    init(sequence: UInt64, offset: UInt64) {
        self.sequence = sequence
        self.offset = offset
    }

    init(output: DroneOutputBody) {
        sequence = output.sequence + 1
        offset = output.offset + UInt64(output.data.count)
    }

    var attachBody: DroneAttachBody {
        DroneAttachBody(afterSequence: sequence, afterOffset: offset)
    }
}

struct DroneAttachBody: Codable, Equatable, Sendable {
    let afterSequence: UInt64
    let afterOffset: UInt64
    var resyncIfGapped: Bool?
}

struct DroneAttachedBody: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case snapshotCursor, screen }
    let snapshotCursor: DroneTerminalCursor?
    let screen: DroneOutputBody?

    func validate() throws {
        guard let cursor = snapshotCursor else { throw DroneProtocolError.malformedMessage }
        if let screen {
            guard screen.sequence == cursor.sequence, screen.offset == cursor.offset, screen.isValidChunk
            else { throw DroneProtocolError.malformedMessage }
        }
    }
}

extension DroneOutputBody {
    var isValidChunk: Bool {
        data.count <= DroneLimits.maxOutputChunkBytes && (!data.isEmpty || isFinal)
            && sequence < UInt64.max && offset <= UInt64.max - UInt64(data.count)
    }
}

struct DroneInputBody: Codable, Equatable, Sendable {
    let data: Data
    /// Where `data` starts in everything sent to a pipe; terminals omit it.
    var offset: UInt64?
    /// Present only for a negotiated pipe stdin half-close.
    var isFinal: Bool?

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

/// Negotiated compact control records. Every optional envelope field survives the round trip.
enum DroneBinaryControl {
    static let marker: UInt8 = 2
    private enum Tag: UInt8 { case ack = 1, acknowledge, windowUpdate, heartbeat, resize, syncAck, benchmarkAck }

    static func encode(_ envelope: DroneEnvelope) throws -> Data? {
        var payload = Data()
        let tag: Tag
        var extraFlags: UInt8 = 0
        switch (envelope.kind, envelope.body) {
        case (.ack, .empty): tag = .ack
        case (.heartbeat, .empty): tag = .heartbeat
        case (.acknowledge, .attach(let body)):
            tag = .acknowledge
            DroneProtocolCodec.appendBE64(body.afterSequence, to: &payload)
            DroneProtocolCodec.appendBE64(body.afterOffset, to: &payload)
        case (.windowUpdate, .windowUpdate(let bytes)):
            tag = .windowUpdate
            try appendCount(bytes, to: &payload)
        case (.resize, .resize(let body)):
            tag = .resize
            DroneProtocolCodec.appendBE16(body.columns, to: &payload)
            DroneProtocolCodec.appendBE16(body.rows, to: &payload)
            if let pixelWidth = body.pixelWidth {
                extraFlags |= 16
                DroneProtocolCodec.appendBE16(pixelWidth, to: &payload)
            }
            if let pixelHeight = body.pixelHeight {
                extraFlags |= 32
                DroneProtocolCodec.appendBE16(pixelHeight, to: &payload)
            }
        case (.toolSyncChunkAck, .toolSyncChunkAck(let body)):
            tag = .syncAck
            DroneProtocolCodec.appendUUID(body.transferId, to: &payload)
            try appendCount(body.chunkIndex, to: &payload)
            try appendCount(body.receivedBytes, to: &payload)
        case (.benchmarkAck, .benchmarkAck(let body)):
            tag = .benchmarkAck
            DroneProtocolCodec.appendUUID(body.probeId, to: &payload)
            try appendCount(body.chunkIndex, to: &payload)
            try appendCount(body.receivedBytes, to: &payload)
            try appendCount(body.totalReceivedBytes, to: &payload)
            payload.append(body.complete ? 1 : 0)
            payload.append(body.serverProcessingMs == nil ? 0 : 1)
            if let time = body.serverProcessingMs { DroneProtocolCodec.appendBE64(time.bitPattern, to: &payload) }
            if let digest = body.payloadSHA256 { payload.append(contentsOf: digest.utf8) }
        default: return nil
        }
        var flags: UInt8 = extraFlags
        if envelope.requestID != nil { flags |= 1 }
        if envelope.sessionID != nil { flags |= 2 }
        if envelope.lease != nil { flags |= 4 }
        if envelope.idempotencyKey != nil { flags |= 8 }
        var frame = Data([marker, tag.rawValue, flags])
        if let request = envelope.requestID { DroneProtocolCodec.appendUUID(request, to: &frame) }
        if let session = envelope.sessionID { DroneProtocolCodec.appendUUID(session.rawValue, to: &frame) }
        if let lease = envelope.lease { DroneProtocolCodec.appendLease(lease, to: &frame) }
        if let key = envelope.idempotencyKey {
            guard let length = UInt16(exactly: key.utf8.count) else { throw DroneProtocolError.resourceLimit }
            DroneProtocolCodec.appendBE16(length, to: &frame)
            frame.append(contentsOf: key.utf8)
        }
        frame.append(payload)
        return frame
    }

    private static func appendCount(_ count: Int, to data: inout Data) throws {
        guard let value = UInt32(exactly: count) else { throw DroneProtocolError.resourceLimit }
        DroneProtocolCodec.appendBE32(value, to: &data)
    }

    static func decode(_ data: Data) throws -> DroneEnvelope {
        var cursor = data.startIndex
        func take(_ count: Int) throws -> Int {
            guard count >= 0, count <= data.endIndex - cursor else { throw DroneProtocolError.malformedMessage }
            defer { cursor += count }
            return cursor
        }
        func uuid() throws -> UUID { DroneProtocolCodec.readUUID(data, at: try take(16)) }
        func count() throws -> Int { Int(DroneProtocolCodec.readBE32(data, at: try take(4))) }
        func number() throws -> UInt64 { DroneProtocolCodec.readBE64(data, at: try take(8)) }
        func flag() throws -> Bool {
            switch try data[take(1)] {
            case 0: return false
            case 1: return true
            default: throw DroneProtocolError.malformedMessage
            }
        }
        func string(_ length: Int) throws -> String {
            let start = try take(length)
            guard let value = String(data: data[start..<cursor], encoding: .utf8) else { throw DroneProtocolError.malformedMessage }
            return value
        }
        guard try data[take(1)] == marker, let tag = Tag(rawValue: try data[take(1)]) else { throw DroneProtocolError.malformedMessage }
        let flags = try data[take(1)]
        let allowedFlags: UInt8 = tag == .resize ? 0x3F : 0x0F
        guard (flags & ~allowedFlags) == 0 else { throw DroneProtocolError.malformedMessage }
        let request = flags & 1 == 0 ? nil : try uuid()
        let session = flags & 2 == 0 ? nil : DroneSessionID(rawValue: try uuid())
        let lease = flags & 4 == 0 ? nil : DroneProtocolCodec.readLease(data, at: try take(DroneProtocolCodec.leaseBinaryBytes))
        let key = flags & 8 == 0 ? nil : try string(Int(DroneProtocolCodec.readBE16(data, at: take(2))))
        let kind: DroneMessageKind
        let body: DroneEnvelope.Body
        switch tag {
        case .ack: kind = .ack; body = .empty
        case .heartbeat: kind = .heartbeat; body = .empty
        case .acknowledge:
            kind = .acknowledge
            body = .attach(DroneAttachBody(afterSequence: try number(), afterOffset: try number()))
        case .windowUpdate: kind = .windowUpdate; body = .windowUpdate(try count())
        case .resize:
            kind = .resize
            let columns = DroneProtocolCodec.readBE16(data, at: try take(2))
            let rows = DroneProtocolCodec.readBE16(data, at: try take(2))
            let pixelWidth: UInt16? = flags & 16 == 0 ? nil : DroneProtocolCodec.readBE16(data, at: try take(2))
            let pixelHeight: UInt16? = flags & 32 == 0 ? nil : DroneProtocolCodec.readBE16(data, at: try take(2))
            body = .resize(DroneResizeBody(columns: columns, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight))
        case .syncAck:
            kind = .toolSyncChunkAck
            body = .toolSyncChunkAck(DroneToolSyncChunkAck(transferId: try uuid(), chunkIndex: try count(), receivedBytes: try count()))
        case .benchmarkAck:
            kind = .benchmarkAck
            let id = try uuid(), index = try count(), bytes = try count(), total = try count()
            let complete = try flag()
            let time = try flag() ? Double(bitPattern: try number()) : nil
            let digest = cursor == data.endIndex ? nil : try string(64)
            body = .benchmarkAck(DroneBenchmarkProbeAck(probeId: id, chunkIndex: index, receivedBytes: bytes,
                totalReceivedBytes: total, complete: complete, serverProcessingMs: time, payloadSHA256: digest))
        }
        guard cursor == data.endIndex else { throw DroneProtocolError.malformedMessage }
        return DroneEnvelope(kind: kind, requestID: request, sessionID: session, lease: lease, idempotencyKey: key, body: body)
    }
}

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

enum DroneMachineStatus: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case busy
    case syncing
    case draining
}

struct DroneWorkerProfile: Codable, Equatable, Sendable {
    let physicalMemoryBytes: UInt64
    let cpuCoreCount: Int
    let harnesses: [String]
    let acpAdapters: [String]
    let maxAgentSlots: Int
    let maxJobSlots: Int
    var identityID: UUID? = nil

    func validate() throws {
        guard physicalMemoryBytes > 0, (1...4096).contains(cpuCoreCount), (1...16).contains(maxAgentSlots),
              (1...32).contains(maxJobSlots), harnesses.count <= 64, acpAdapters.count <= 64,
              (harnesses + acpAdapters).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 && $0.utf8.allSatisfy { (33...126).contains($0) } }) else {
            throw DroneProtocolError.malformedMessage
        }
    }
}

struct DroneFleetTelemetry: Codable, Equatable, Sendable {
    let cpuFraction: Double?
    let memoryFraction: Double?
    let availableMemoryBytes: UInt64?
    let workspaceFreeBytes: UInt64?
    let stateFreeBytes: UInt64?
    let thermalState: Int
    let onACPower: Bool?
    let activeJobs: Int
    let activeAgentJobs: Int
    let maxAgentSlots: Int
    let liveTerminals: Int
    let attachedTerminals: Int
    let activePipes: Int
    let recentOutput: Bool

    func validate() throws {
        guard [cpuFraction, memoryFraction].allSatisfy({ $0.map { $0.isFinite && (0...1).contains($0) } ?? true }),
              (0...3).contains(thermalState), (1...16).contains(maxAgentSlots), (0...maxAgentSlots).contains(activeAgentJobs),
              (0...64).contains(activeJobs), (0...1024).contains(liveTerminals), (0...liveTerminals).contains(attachedTerminals),
              (0...1024).contains(activePipes) else { throw DroneProtocolError.malformedMessage }
    }
}

struct DroneHeartbeatBody: Codable, Equatable, Sendable {
    let status: DroneMachineStatus
    let activeJobId: String?
    var restarting: Bool?
    var telemetry: DroneFleetTelemetry?

    enum CodingKeys: String, CodingKey {
        case status, telemetry, restarting
        case activeJobId = "active_job_id"
    }

    init(status: DroneMachineStatus, activeJobId: String? = nil, telemetry: DroneFleetTelemetry? = nil, restarting: Bool? = nil) {
        self.telemetry = telemetry
        self.status = status
        self.restarting = restarting
        self.activeJobId = activeJobId
    }

    func validate() throws {
        try telemetry?.validate()
        if status == .idle, activeJobId != nil {
            throw DroneProtocolError.malformedMessage
        }
        if let activeJobId {
            guard (1 ... 128).contains(activeJobId.utf8.count),
                  !activeJobId.utf8.contains(0),
                  activeJobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
            else { throw DroneProtocolError.invalidIdentifier }
        }
    }
}

private final class DroneCompressionScratchPool: @unchecked Sendable {
    final class Slot {
        let scratch: UnsafeMutableRawPointer
        let output: UnsafeMutablePointer<UInt8>
        init(algorithm: compression_algorithm, outputCapacity: Int) {
            scratch = .allocate(byteCount: max(1, compression_encode_scratch_buffer_size(algorithm)), alignment: 64)
            output = .allocate(capacity: outputCapacity)
        }
        deinit { scratch.deallocate(); output.deallocate() }
    }
    private let lock = NSLock()
    private let algorithm: compression_algorithm
    private let outputCapacity: Int
    private var slots: [Slot] = []
    init(algorithm: compression_algorithm, outputCapacity: Int) { self.algorithm = algorithm; self.outputCapacity = outputCapacity }
    func withSlot<R>(_ body: (Slot) -> R) -> R {
        let slot = lock.withLock { slots.popLast() } ?? Slot(algorithm: algorithm, outputCapacity: outputCapacity)
        defer { lock.withLock { if slots.count < 4 { slots.append(slot) } } }
        return body(slot)
    }
}

/// Binary output flag 1 carries the original length followed by an LZ4 stream.
enum DroneTerminalCompression {
    private static let lz4Pool = DroneCompressionScratchPool(algorithm: COMPRESSION_LZ4, outputCapacity: DroneLimits.maxOutputChunkBytes)
    fileprivate static let lzfsePool = DroneCompressionScratchPool(algorithm: COMPRESSION_LZFSE, outputCapacity: 256 * 1024)

    static func encode(_ data: Data) -> Data? {
        guard data.count >= 256, data.count <= DroneLimits.maxOutputChunkBytes else { return nil }
        return lz4Pool.withSlot { slot in
            let maxEncoded = data.count - 4
            let length = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
                guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(slot.output, maxEncoded, src, raw.count, slot.scratch, COMPRESSION_LZ4)
            }
            guard length > 0, length + 4 < data.count else { return nil }
            var encoded = Data(capacity: length + 4)
            DroneProtocolCodec.appendBE32(UInt32(data.count), to: &encoded)
            encoded.append(slot.output, count: length)
            return encoded
        }
    }

    static func decode(_ data: Data) throws -> Data {
        guard data.count > 4 else { throw DroneProtocolError.malformedMessage }
        let length = Int(DroneProtocolCodec.readBE32(data, at: data.startIndex))
        guard length >= 256, length <= DroneLimits.maxOutputChunkBytes, data.count < length else { throw DroneProtocolError.malformedMessage }
        var result = Data(count: length + 1)
        let valid = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                let input = raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 4)
                let output = destination.bindMemory(to: UInt8.self).baseAddress!
                var stream = compression_stream(dst_ptr: output, dst_size: destination.count, src_ptr: input, src_size: raw.count - 4, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZ4) == COMPRESSION_STATUS_OK else { return false }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = input; stream.src_size = raw.count - 4
                stream.dst_ptr = output; stream.dst_size = destination.count
                return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) == COMPRESSION_STATUS_END
                    && stream.src_size == 0 && stream.dst_size == 1
            }
        }
        guard valid else { throw DroneProtocolError.malformedMessage }
        result.removeLast()
        return result
    }
}

struct DroneEventSubscriptionBody: Codable, Equatable, Sendable {
    let topics: [String]
    let target: String?
    let cancel: Bool
}

struct DroneWireEvent: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case snapshot, ready, change }
    let phase: Phase
    let seq: Int64
    let revision: Int64
    let topic: String?
    let target: String?
    let payload: Data?
}

extension DroneEnvelope {
    func validateEvent() throws {
        guard requestID != nil, sessionID == nil, idempotencyKey == nil, lease == nil else { throw DroneProtocolError.malformedMessage }
        switch body {
        case .eventSubscribe(let filter) where kind == .eventSubscribe:
            guard filter.topics.count <= 16, filter.topics.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }),
                  (filter.target?.utf8.count ?? 0) <= 128,
                  !filter.cancel || (filter.topics.isEmpty && filter.target == nil) else { throw DroneProtocolError.malformedMessage }
        case .event(let event) where kind == .event:
            guard event.seq >= 0, event.revision >= 0, (event.target?.utf8.count ?? 0) <= 128,
                  (event.topic?.utf8.count ?? 0) <= 64, (event.payload?.count ?? 0) <= 65_536 else { throw DroneProtocolError.malformedMessage }
            if event.phase == .ready {
                guard event.payload == nil, event.topic == nil, event.target == nil else { throw DroneProtocolError.malformedMessage }
            } else {
                guard let topic = event.topic, !topic.isEmpty, event.payload != nil else { throw DroneProtocolError.malformedMessage }
            }
        default: throw DroneProtocolError.malformedMessage
        }
    }
}

enum DroneBundleCompression: String, Codable, Equatable, Hashable, Sendable {
    case none
    case zstd
    case lzfse
}

enum DroneWorkspaceCleanPolicy: String, Codable, Sendable {
    case preserveIgnored, cleanAll
}

struct DroneCloseBody: Codable, Equatable, Sendable {
    let undoableForSeconds: UInt16?
    var grace: UInt16 { min(600, undoableForSeconds ?? 0) }
}

extension DroneEnvelope {
    func validateTerminalCommandBody() throws {
        guard idempotencyKey == nil else { throw DroneProtocolError.malformedMessage }
        switch body {
        case .empty: return
        case .close where kind == .close: return
        default: throw DroneProtocolError.malformedMessage
        }
    }
}

enum DroneFileTransferMessage: Codable, Equatable, Sendable {
    case open(name: String, bytes: Int64)
    case chunk(id: UUID, offset: Int64, data: Data)
    case finish(id: UUID, sha256: String)
    case cancel(id: UUID)
    case ack(id: UUID, offset: Int64, path: String?)
    case openPath(workspace: String?, relativePath: String, bytes: Int64, makeDirectory: Bool)
    case inspect(workspace: String?, relativePath: String)
    case inspected(exists: Bool, isDirectory: Bool, bytes: Int64, entries: [String]?)
    case read(workspace: String?, relativePath: String, offset: Int64, maxBytes: Int)
    case readData(offset: Int64, data: Data, eof: Bool)
}

extension DroneEnvelope {
    private static func isValidTransferRelativePath(_ path: String) -> Bool {
        (1...1024).contains(path.utf8.count) && !path.utf8.contains(0) && !path.hasPrefix("/")
    }

    private static func isValidTransferWorkspace(_ workspace: String?) -> Bool {
        guard let workspace else { return true }
        return (try? DroneToolValidation.validate(workspaceId: workspace)) != nil
    }

    func validateFileTransfer() throws {
        guard requestID != nil, lease == nil, idempotencyKey == nil, case .transfer(let message) = body else {
            throw DroneProtocolError.malformedMessage
        }
        let maxBytes: Int64 = 2 * 1024 * 1024 * 1024
        switch (kind, message) {
        case (.transferOpen, .open(let name, let bytes)) where sessionID != nil
            && (0...maxBytes).contains(bytes) && (1...1024).contains(name.utf8.count): break
        case (.transferOpen, .openPath(let workspace, let path, let bytes, let makeDir))
            where sessionID == nil && Self.isValidTransferWorkspace(workspace)
            && Self.isValidTransferRelativePath(path) && (0...maxBytes).contains(bytes)
            && (!makeDir || bytes == 0): break
        case (.transferOpen, .inspect(let workspace, let path))
            where sessionID == nil && Self.isValidTransferWorkspace(workspace)
            && (path.isEmpty || Self.isValidTransferRelativePath(path)): break
        case (.transferOpen, .read(let workspace, let path, let offset, let maxChunk))
            where sessionID == nil && Self.isValidTransferWorkspace(workspace)
            && Self.isValidTransferRelativePath(path) && (0...maxBytes).contains(offset)
            && (1...256 * 1024).contains(maxChunk): break
        case (.transferChunk, .chunk(_, let offset, let data))
            where (0...maxBytes).contains(offset) && (1...256 * 1024).contains(data.count): break
        case (.transferFinish, .finish(_, let sha)):
            guard sha.utf8.count == 64 && sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw DroneProtocolError.malformedMessage
            }
        case (.transferCancel, .cancel): break
        case (.transferAck, .ack(_, let offset, let path))
            where (0...maxBytes).contains(offset)
            && (path.map { $0.hasPrefix("/") && $0.utf8.count <= 4096 && !$0.utf8.contains(0) } ?? true): break
        case (.transferAck, .inspected(_, _, let bytes, let entries))
            where sessionID == nil && (0...maxBytes).contains(bytes)
            && (entries.map { $0.count <= 4096 && $0.allSatisfy { (1...255).contains($0.utf8.count) && !$0.utf8.contains(0) } } ?? true): break
        case (.transferAck, .readData(let offset, let data, _))
            where sessionID == nil && (0...maxBytes).contains(offset) && data.count <= 256 * 1024: break
        default: throw DroneProtocolError.malformedMessage
        }
    }
}

struct DroneResumeJobScope: Hashable, Sendable {
    let controller: UUID
    let workspace: UUID
    let job: UUID
}

struct DroneJobResumeHint: Codable, Equatable, Sendable {
    let session: UUID
    let pid: Int32
    let trusted: Bool
    let alreadyTried: Bool
    let untrustedReason: String?
    let restartSkip: String?

    func validate() throws {
        guard pid > 0, [untrustedReason, restartSkip].compactMap({ $0 }).allSatisfy({ code in
            (1...40).contains(code.utf8.count) && code.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 }
        }) else { throw DroneProtocolError.malformedMessage }
    }
}

struct DroneResumeRecordsPage: Codable, Equatable, Sendable {
    let records: [DroneJobResumeHint]
    let nextOffset: Int?
}

extension DroneEnvelope {
    func validateResumeQuery() throws {
        switch kind {
        case .resumeRecords:
            guard requestID != nil, sessionID == nil, lease == nil, idempotencyKey == nil,
                  case .resumeRecords(let offset) = body, (0...8192).contains(offset) else { throw DroneProtocolError.malformedMessage }
        case .resumeRecordsResult:
            guard requestID != nil, sessionID == nil, lease == nil, idempotencyKey == nil,
                  case .resumeRecordsResult(let page) = body, page.records.count <= 48,
                  page.nextOffset.map({ (1...8192).contains($0) }) ?? true else { throw DroneProtocolError.malformedMessage }
            for record in page.records { try record.validate() }
        default: throw DroneProtocolError.malformedMessage
        }
    }
}
extension DroneProtocolCodec {
    static func encodeFileChunk(_ envelope: DroneEnvelope, id: UUID, offset: Int64, payload: Data) -> Data? {
        guard let request = envelope.requestID, offset >= 0 else { return nil }
        let compressed = compressFileChunk(payload)
        var flags: UInt8 = compressed == nil ? 0 : 1
        let sessionUUID: UUID
        if let session = envelope.sessionID {
            sessionUUID = session.rawValue
        } else {
            flags |= 2
            sessionUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        }
        var out = Data(capacity: 64 + (compressed?.count ?? payload.count))
        out.append(contentsOf: [binaryFrameMagic, BinaryKind.transferChunk.rawValue, flags, 0])
        appendUUID(request, to: &out)
        appendUUID(sessionUUID, to: &out)
        appendUUID(id, to: &out)
        appendBE64(UInt64(offset), to: &out)
        if let compressed {
            appendBE32(UInt32(payload.count), to: &out)
            out.append(compressed)
        } else { out.append(payload) }
        return out
    }

    static func compressFileChunk(_ data: Data) -> Data? {
        guard (1024...256 * 1024).contains(data.count) else { return nil }
        // Leave incompressible data raw; for >= 16 KiB chunks, probe 4 KiB first (~35 us vs ~3.9 ms).
        return DroneTerminalCompression.lzfsePool.withSlot { slot in
            let maxEncoded = data.count - 5
            let length = data.withUnsafeBytes { source -> Int in
                guard let src = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                if source.count >= 16_384 {
                    let probe = compression_encode_buffer(slot.output, 4_064, src, 4_096, slot.scratch, COMPRESSION_LZFSE)
                    if probe == 0 || probe >= 4_064 { return 0 }
                }
                return compression_encode_buffer(slot.output, maxEncoded, src, source.count, slot.scratch, COMPRESSION_LZFSE)
            }
            guard length > 0, length <= maxEncoded else { return nil }
            return Data(bytes: slot.output, count: length)
        }
    }

    static func decompressFileChunk(_ compressed: Data, count: Int) throws -> Data {
        guard (1...256 * 1024).contains(count), compressed.suffix(4).elementsEqual("bvx$".utf8) else { throw DroneProtocolError.malformedMessage }
        var output = Data(count: count + 1)
        try compressed.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { target in
                guard let src = source.bindMemory(to: UInt8.self).baseAddress, let dst = target.bindMemory(to: UInt8.self).baseAddress else {
                    throw DroneProtocolError.malformedMessage
                }
                var stream = compression_stream(dst_ptr: dst, dst_size: 0, src_ptr: src, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else { throw DroneProtocolError.malformedMessage }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = src
                stream.src_size = source.count - 4
                stream.dst_ptr = dst
                stream.dst_size = target.count
                // Feed the end marker separately. The framework can otherwise consume trailing input on END.
                guard compression_stream_process(&stream, 0) == COMPRESSION_STATUS_OK, stream.src_size == 0 else { throw DroneProtocolError.malformedMessage }
                stream.src_ptr = src.advanced(by: source.count - 4)
                stream.src_size = 4
                guard compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) == COMPRESSION_STATUS_END,
                      stream.src_size == 0, stream.dst_size == 1 else { throw DroneProtocolError.malformedMessage }
            }
        }
        output.count = count
        return output
    }

    static func decodeFileChunk(_ data: Data, flags: UInt8, reserved: UInt8) throws -> DroneEnvelope {
        let base = data.startIndex
        guard flags <= 3, reserved == 0, (61...(60 + 256 * 1024)).contains(data.count),
              let offset = Int64(exactly: readBE64(data, at: base + 52)) else { throw DroneProtocolError.malformedMessage }
        let isCompressed = (flags & 1) != 0
        let hasNoSession = (flags & 2) != 0
        let payload: Data
        if isCompressed {
            guard data.count > 64 else { throw DroneProtocolError.malformedMessage }
            payload = try decompressFileChunk(data[(base + 64)...], count: Int(readBE32(data, at: base + 60)))
        } else { payload = data[(base + 60)...] }
        let session = hasNoSession ? nil : DroneSessionID(rawValue: readUUID(data, at: base + 20))
        return DroneEnvelope(kind: .transferChunk, requestID: readUUID(data, at: base + 4),
                             sessionID: session,
                             body: .transfer(.chunk(id: readUUID(data, at: base + 36), offset: offset, data: payload)))
    }
}

extension DroneEnvelope {
    static func validate(rows: UInt16, columns: UInt16) throws {
        guard rows > 0, columns > 0,
              rows <= DroneLimits.maxTerminalRows,
              columns <= DroneLimits.maxTerminalColumns
        else { throw DroneProtocolError.malformedMessage }
    }

    static func isValidIdempotencyKey(_ value: String) -> Bool {
        (16 ... 128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func validateSessionPortQuery() throws {
        switch kind {
        case .clientUrlOpen:
            guard sessionID != nil, requestID == nil, idempotencyKey == nil, lease == nil,
                  case .clientURL(let text) = body, DroneBrowserURL.web(text) != nil else { throw DroneProtocolError.malformedMessage }
        case .portForwardOpen:
            try validateRequest(sessionRequired: true)
            guard case .forwardPort(let listener) = body, idempotencyKey == nil else { throw DroneProtocolError.malformedMessage }
            try DronePortList([listener]).validate(session: sessionID?.rawValue)
        case .portsResult:
            try validateResponse(sessionRequired: true, idempotencyRequired: false)
            guard case .ports(let list) = body else { throw DroneProtocolError.malformedMessage }
            try list.validate(session: sessionID?.rawValue)
        case .activityReport:
            try validateResponse(sessionRequired: true, idempotencyRequired: false)
            guard case .activityReport(let value) = body, value.shellPID > 0,
                  !value.command.isEmpty, value.command.utf8.count <= 256,
                  !value.command.utf8.contains(0),
                  value.lastOutputTimestamp?.isFinite != false
            else { throw DroneProtocolError.malformedMessage }
        case .workingDirectoryReport:
            try validateResponse(sessionRequired: true, idempotencyRequired: false)
            guard case .workingDirectoryReport(let value) = body,
                  !value.path.isEmpty, value.path.utf8.count <= 4 * 1_024,
                  !value.path.utf8.contains(0)
            else { throw DroneProtocolError.malformedMessage }
        default: throw DroneProtocolError.malformedMessage
        }
    }
}

// MARK: - Persistent Warm Remote Exec (`exec.v1`)

enum DroneExecStream: UInt8, Codable, Equatable, Sendable {
    case stdout = 1
    case stderr = 2
}

struct DroneExecStartBody: Codable, Equatable, Sendable {
    let workingDirectory: String
    let copyFolder: String?
    let shell: String
    let command: String
    let tty: Bool
    let columns: UInt16
    let rows: UInt16
    let xpixel: UInt16
    let ypixel: UInt16
    let environment: [String: String]
    let captureCWD: Bool

    init(
        workingDirectory: String,
        copyFolder: String? = nil,
        shell: String,
        command: String,
        tty: Bool,
        columns: UInt16 = 80,
        rows: UInt16 = 24,
        xpixel: UInt16 = 0,
        ypixel: UInt16 = 0,
        environment: [String: String] = [:],
        captureCWD: Bool = true
    ) {
        self.workingDirectory = workingDirectory
        self.copyFolder = copyFolder
        self.shell = shell
        self.command = command
        self.tty = tty
        self.columns = columns
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
        self.environment = environment
        self.captureCWD = captureCWD
    }
}

struct DroneExecStartedBody: Codable, Equatable, Sendable {
    let workingDirectory: String
    let copyRoot: String?
}

struct DroneExecAttachBody: Codable, Equatable, Sendable {
    let afterSequence: UInt64
    let inputOffset: UInt64?

    init(afterSequence: UInt64, inputOffset: UInt64? = nil) {
        self.afterSequence = afterSequence
        self.inputOffset = inputOffset
    }
}

struct DroneExecInputBody: Codable, Equatable, Sendable {
    let data: Data
    let offset: UInt64?
    let isFinal: Bool?

    init(data: Data, offset: UInt64? = nil, isFinal: Bool? = nil) {
        self.data = data
        self.offset = offset
        self.isFinal = isFinal
    }
}

struct DroneExecResizeBody: Codable, Equatable, Sendable {
    let columns: UInt16
    let rows: UInt16
    let xpixel: UInt16
    let ypixel: UInt16

    init(columns: UInt16, rows: UInt16, xpixel: UInt16 = 0, ypixel: UInt16 = 0) {
        self.columns = columns
        self.rows = rows
        self.xpixel = xpixel
        self.ypixel = ypixel
    }
}

struct DroneExecOutputBody: Codable, Equatable, Sendable {
    let sequence: UInt64
    let stream: DroneExecStream
    let data: Data
}

struct DroneExecExitedBody: Codable, Equatable, Sendable {
    let exitCode: Int32
    let signal: Int32?
    let cwd: String?
    let dirtyGeneration: UInt64?

    init(exitCode: Int32, signal: Int32? = nil, cwd: String? = nil, dirtyGeneration: UInt64? = nil) {
        self.exitCode = exitCode
        self.signal = signal
        self.cwd = cwd
        self.dirtyGeneration = dirtyGeneration
    }
}

struct DroneExecProbeBody: Codable, Equatable, Sendable {
    let folder: String
}

struct DroneExecProbeResultBody: Codable, Equatable, Sendable {
    let canonicalFolder: String?
    let syncedCommit: String?
    let dirtyGeneration: UInt64

    init(canonicalFolder: String?, syncedCommit: String?, dirtyGeneration: UInt64) {
        self.canonicalFolder = canonicalFolder
        self.syncedCommit = syncedCommit
        self.dirtyGeneration = dirtyGeneration
    }
}

enum DroneExecMessage: Codable, Equatable, Sendable {
    case start(DroneExecStartBody)
    case started(DroneExecStartedBody)
    case attach(DroneExecAttachBody)
    case input(DroneExecInputBody)
    case resize(DroneExecResizeBody)
    case output(DroneExecOutputBody)
    case exited(DroneExecExitedBody)
    case empty
    case probe(DroneExecProbeBody)
    case probeResult(DroneExecProbeResultBody)
}

extension DroneMessageKind {
    var isExec: Bool {
        switch self {
        case .execStart, .execStarted, .execAttach, .execInput, .execResize,
             .execOutput, .execExited, .execCancel, .execClose, .execProbe, .execProbeResult:
            true
        default:
            false
        }
    }
}

extension DroneEnvelope {
    private static let allowedExecShells: Set<String> = ["/bin/zsh", "/bin/bash", "/bin/sh"]
    private static let maxExecCommandBytes = 256 * 1_024
    private static let maxExecPathBytes = 4_096

    func validateExec() throws {
        guard lease == nil, idempotencyKey == nil, case .exec(let message) = body else {
            throw DroneProtocolError.malformedMessage
        }
        switch (kind, message) {
        case (.execStart, .start(let start)):
            guard requestID != nil, sessionID == nil,
                  !start.command.isEmpty, start.command.utf8.count <= Self.maxExecCommandBytes,
                  !start.command.utf8.contains(0),
                  Self.allowedExecShells.contains(start.shell),
                  start.workingDirectory.utf8.count <= Self.maxExecPathBytes,
                  !start.workingDirectory.utf8.contains(0)
            else { throw DroneProtocolError.malformedMessage }
            if let copyFolder = start.copyFolder {
                try Self.validateRelativeExecFolder(copyFolder)
            }
            if !start.workingDirectory.isEmpty, !start.workingDirectory.hasPrefix("/") {
                try Self.validateRelativeExecFolder(start.workingDirectory)
            }
            if start.tty {
                try Self.validate(rows: start.rows, columns: start.columns)
            }
            try DroneAuthorization.validateEnvironment(start.environment)
        case (.execStarted, .started(let started)):
            guard requestID != nil, sessionID != nil,
                  started.workingDirectory.hasPrefix("/"),
                  started.workingDirectory.utf8.count <= Self.maxExecPathBytes,
                  !started.workingDirectory.utf8.contains(0),
                  started.copyRoot.map({ $0.hasPrefix("/") && $0.utf8.count <= Self.maxExecPathBytes && !$0.utf8.contains(0) }) ?? true
            else { throw DroneProtocolError.malformedMessage }
        case (.execAttach, .attach):
            guard requestID != nil, sessionID != nil else { throw DroneProtocolError.malformedMessage }
        case (.execInput, .input(let input)):
            guard requestID != nil, sessionID != nil,
                  input.data.count <= DroneLimits.maxInputBytes,
                  !input.data.isEmpty || input.isFinal == true
            else { throw DroneProtocolError.malformedMessage }
        case (.execResize, .resize(let size)):
            guard requestID != nil, sessionID != nil else { throw DroneProtocolError.malformedMessage }
            try Self.validate(rows: size.rows, columns: size.columns)
        case (.execOutput, .output(let output)):
            guard requestID == nil, sessionID != nil,
                  !output.data.isEmpty, output.data.count <= DroneLimits.maxOutputChunkBytes
            else { throw DroneProtocolError.malformedMessage }
        case (.execExited, .exited(let exited)):
            guard requestID == nil, sessionID != nil,
                  (0 ... 255).contains(exited.exitCode),
                  exited.signal.map({ (1 ... 64).contains($0) }) ?? true,
                  exited.cwd.map({ $0.utf8.count <= Self.maxExecPathBytes && !$0.utf8.contains(0) }) ?? true
            else { throw DroneProtocolError.malformedMessage }
        case (.execCancel, .empty), (.execClose, .empty):
            guard requestID != nil, sessionID != nil else { throw DroneProtocolError.malformedMessage }
        case (.execProbe, .probe(let probe)):
            guard requestID != nil, sessionID == nil else { throw DroneProtocolError.malformedMessage }
            try Self.validateRelativeExecFolder(probe.folder)
        case (.execProbeResult, .probeResult(let result)):
            guard requestID != nil, sessionID == nil,
                  result.canonicalFolder.map({ $0.hasPrefix("/") && $0.utf8.count <= Self.maxExecPathBytes && !$0.utf8.contains(0) }) ?? true,
                  result.syncedCommit.map({ ($0.utf8.count == 40 || $0.utf8.count == 64) && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true
            else { throw DroneProtocolError.malformedMessage }
        default:
            throw DroneProtocolError.malformedMessage
        }
    }

    private static func validateRelativeExecFolder(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= maxExecPathBytes,
              !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              !path.utf8.contains(0), !path.contains("//")
        else { throw DroneProtocolError.malformedMessage }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw DroneProtocolError.malformedMessage }
    }
}

extension DroneProtocolCodec {
    static func encodeExecOutput(_ envelope: DroneEnvelope, output: DroneExecOutputBody, compressTerminal: Bool = false) -> Data? {
        guard let sessionID = envelope.sessionID else { return nil }
        let compressed = compressTerminal ? DroneTerminalCompression.encode(output.data) : nil
        let payload = compressed ?? output.data
        var out = Data(capacity: 28 + payload.count)
        out.append(contentsOf: [binaryFrameMagic, BinaryKind.execOutput.rawValue, output.stream.rawValue, compressed == nil ? 0 : 1])
        appendUUID(sessionID.rawValue, to: &out); appendBE64(output.sequence, to: &out); out.append(payload)
        return out
    }

    static func decodeExecOutput(_ data: Data, flags: UInt8, reserved: UInt8, compressTerminal: Bool = false) throws -> DroneEnvelope {
        guard reserved == 0 || (reserved == 1 && compressTerminal), data.count > 28,
              let stream = DroneExecStream(rawValue: flags), data.count - 28 <= DroneLimits.maxOutputChunkBytes
        else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex, bytes = Data(data[(base + 28)...])
        let payload = reserved == 1 ? try DroneTerminalCompression.decode(bytes) : bytes
        return DroneEnvelope(kind: .execOutput, sessionID: DroneSessionID(rawValue: readUUID(data, at: base + 4)),
                             body: .exec(.output(DroneExecOutputBody(sequence: readBE64(data, at: base + 20), stream: stream, data: payload))))
    }

    static func encodeExecInput(_ envelope: DroneEnvelope, input: DroneExecInputBody) -> Data? {
        guard let requestID = envelope.requestID, let sessionID = envelope.sessionID else { return nil }
        let hasOffset = input.offset != nil
        var out = Data(capacity: (hasOffset ? 44 : 36) + input.data.count)
        out.append(binaryFrameMagic)
        out.append(BinaryKind.execInput.rawValue)
        out.append(hasOffset ? 1 : 0)
        out.append(input.isFinal == true ? 1 : 0)
        appendUUID(requestID, to: &out)
        appendUUID(sessionID.rawValue, to: &out)
        if let offset = input.offset { appendBE64(offset, to: &out) }
        out.append(input.data)
        return out
    }

    static func decodeExecInput(_ data: Data, flags: UInt8, reserved: UInt8) throws -> DroneEnvelope {
        guard flags <= 1, reserved <= 1 else { throw DroneProtocolError.malformedMessage }
        let headerBytes = flags == 1 ? 44 : 36
        guard data.count >= headerBytes else { throw DroneProtocolError.malformedMessage }
        let payloadCount = data.count - headerBytes
        guard payloadCount > 0 || reserved == 1, payloadCount <= DroneLimits.maxInputBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let base = data.startIndex
        let requestID = readUUID(data, at: base + 4)
        let sessionID = DroneSessionID(rawValue: readUUID(data, at: base + 20))
        let offset = flags == 1 ? readBE64(data, at: base + 36) : nil
        let payload = Data(data[(base + headerBytes)...])
        return DroneEnvelope(
            kind: .execInput,
            requestID: requestID,
            sessionID: sessionID,
            body: .exec(.input(DroneExecInputBody(data: payload, offset: offset, isFinal: reserved == 1 ? true : nil)))
        )
    }
}

struct DroneSessionStateMachine: Equatable {
    enum State: Sendable {
        case attached
        case detached
        case closed
    }

    enum Event {
        case attach
        case input
        case resize
        case detach
        case close
        case cancel
        case disconnect
        case reconnect
    }

    private(set) var state: State = .detached

    mutating func apply(_ event: Event) throws {
        switch event {
        case .attach, .reconnect:
            guard state != .closed else { throw DroneProtocolError.invalidState }
            state = .attached
        case .input, .resize:
            guard state == .attached else { throw DroneProtocolError.invalidState }
        case .detach:
            guard state != .closed else { throw DroneProtocolError.invalidState }
            state = .detached
        case .disconnect:
            if state == .attached { state = .detached }
        case .cancel:
            guard state != .closed else { throw DroneProtocolError.invalidState }
        case .close:
            state = .closed
        }
    }
}

struct DroneIdempotencyLedger {
    private struct Entry {
        let request: DroneEnvelope
        let response: DroneEnvelope
        let storedAt: TimeInterval
    }

    private var entries: [String: Entry] = [:]
    let maximumEntries: Int
    let lifetime: TimeInterval

    init(maximumEntries: Int = DroneLimits.maxIdempotencyEntries, lifetime: TimeInterval = DroneLimits.idempotencyLifetime) {
        self.maximumEntries = maximumEntries
        self.lifetime = lifetime
    }

    var count: Int { entries.count }

    mutating func response(for request: DroneEnvelope, now: TimeInterval) throws -> DroneEnvelope? {
        guard request.kind == .create, let key = request.idempotencyKey, let entry = entries[key] else { return nil }
        if now - entry.storedAt >= lifetime { entries.removeValue(forKey: key); return nil }
        guard entry.request == request else { throw DroneProtocolError.idempotencyConflict }
        return entry.response
    }

    mutating func store(request: DroneEnvelope, response: DroneEnvelope, now: TimeInterval) throws {
        guard request.kind == .create, response.kind == .created, let key = request.idempotencyKey else {
            throw DroneProtocolError.malformedMessage
        }
        if let existing = try self.response(for: request, now: now) {
            guard existing == response else { throw DroneProtocolError.idempotencyConflict }
            return
        }
        entries = entries.filter { now - $0.value.storedAt < lifetime }
        guard entries.count < maximumEntries else { throw DroneProtocolError.resourceLimit }
        entries[key] = Entry(request: request, response: response, storedAt: now)
    }
}
