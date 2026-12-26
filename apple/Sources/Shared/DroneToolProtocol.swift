import Foundation

struct DroneToolLease: Codable, Equatable, Sendable {
    let id: UUID
    let controllerID: UUID
    let droneID: UUID
    let jobID: DroneJobID
    let workspaceID: UUID
    /// Seconds since the Unix epoch, shared by controller and worker.
    let expiresAt: TimeInterval

    func validate(
        authenticatedControllerID: UUID,
        authenticatedDroneID: UUID,
        expectedJobID: DroneJobID? = nil,
        expectedWorkspaceID: UUID? = nil,
        now: TimeInterval
    ) throws {
        guard expiresAt.isFinite, expiresAt > now,
              controllerID == authenticatedControllerID,
              droneID == authenticatedDroneID,
              expectedJobID == nil || jobID == expectedJobID,
              expectedWorkspaceID == nil || workspaceID == expectedWorkspaceID
        else { throw DroneProtocolError.unauthorized }
    }
}

/// Worker-owned grants. Remote envelopes can use these leases but cannot issue them.
/// Grants intentionally expire on worker restart; the local owner must approve again.
struct DroneToolLeaseRegistry: Sendable {
    static let maximumLeases = 128
    static let maximumLeasesPerController = 16
    static let maximumLifetime: TimeInterval = 900
    static let maximumAgentLifetime: TimeInterval = DroneLimits.maxAgentDurationSeconds

    struct Grant: Sendable {
        let lease: DroneToolLease
        let permissions: DroneControllerPermissions
    }

    let droneID: UUID
    var grants: [UUID: Grant] = [:]

    init(droneID: UUID) {
        self.droneID = droneID
    }

    mutating func issue(
        controllerID: UUID,
        workspaceID: UUID,
        permissions: DroneControllerPermissions,
        lifetime: TimeInterval,
        now: TimeInterval
    ) throws -> DroneToolLease {
        let toolPermissions: DroneControllerPermissions = [.files, .jobs, .git, .agent]
        let maxLifetime = permissions.contains(.agent)
            ? Self.maximumAgentLifetime
            : Self.maximumLifetime
        guard !permissions.isEmpty, permissions.isSubset(of: toolPermissions),
              now.isFinite, lifetime.isFinite, lifetime > 0,
              lifetime <= maxLifetime, (now + lifetime).isFinite
        else { throw DroneProtocolError.unauthorized }
        grants = grants.filter { $0.value.lease.expiresAt > now }
        guard grants.count < Self.maximumLeases,
              grants.values.filter({ $0.lease.controllerID == controllerID }).count
                < Self.maximumLeasesPerController
        else { throw DroneProtocolError.resourceLimit }
        let lease = DroneToolLease(
            id: UUID(), controllerID: controllerID, droneID: droneID,
            jobID: DroneJobID(), workspaceID: workspaceID, expiresAt: now + lifetime
        )
        grants[lease.id] = Grant(lease: lease, permissions: permissions)
        return lease
    }

    func authorize(
        _ envelope: DroneEnvelope,
        controllerID: UUID,
        now: TimeInterval
    ) throws {
        guard let leaseID = envelope.lease?.id, let grant = grants[leaseID] else {
            throw DroneProtocolError.unauthorized
        }
        try DroneToolWorkerAuthorization.authorize(
            envelope,
            authenticatedControllerID: controllerID,
            authenticatedDroneID: droneID,
            approvedLease: grant.lease,
            now: now
        )
        guard let permission = Self.permission(for: envelope) else { throw DroneProtocolError.unauthorized }
        guard grant.permissions.isSuperset(of: permission) else {
            throw DroneProtocolError.unauthorized
        }
    }

    static func permission(for envelope: DroneEnvelope) -> DroneControllerPermissions? {
        switch envelope.kind {
        case .toolRead, .toolEdit: return .files
        case .toolRun:
            if case .toolRun(let request) = envelope.body,
               let refs = request.envReferences, !refs.isEmpty {
                return [.jobs, .agent]
            } else {
                return .jobs
            }
        case .toolDiff, .toolSync: return .git
        // Replay/cancel check the original operation's permission after resolving its durable record.
        case .toolAttach, .toolCancel: return []
        default: return nil
        }
    }

    func authorizeReplay(
        permission: DroneControllerPermissions,
        lease: DroneToolLease,
        now: TimeInterval
    ) throws {
        guard !permission.isEmpty, let grant = grants[lease.id], grant.lease == lease,
              lease.expiresAt.isFinite, lease.expiresAt > now,
              grant.permissions.isSuperset(of: permission)
        else { throw DroneProtocolError.unauthorized }
    }

    mutating func revoke(controllerID: UUID) {
        grants = grants.filter { $0.value.lease.controllerID != controllerID }
    }
}

struct DroneToolReadRequest: Codable, Equatable, Sendable {
    let path: String
    let maxBytes: Int
    let offset: UInt64?

    init(path: String, maxBytes: Int, offset: UInt64? = nil) {
        self.path = path
        self.maxBytes = maxBytes
        self.offset = offset
    }
}

struct DroneToolReadResult: Codable, Equatable, Sendable {
    let data: Data
    let truncated: Bool
}

struct DroneToolEditRequest: Codable, Equatable, Sendable {
    let path: String
    let expectedSHA256: String?
    let oldData: Data
    let newData: Data
}

struct DroneToolEditResult: Codable, Equatable, Sendable {
    let bytesWritten: Int
    let sha256: String
}

struct DroneToolProcessRequest: Codable, Equatable, Sendable {
    let executable: String; let arguments: [String]; let workingDirectory: String?
    let environment: [String: String]; let envReferences: [String: String]?
    let timeout: TimeInterval; let outputLimit: Int
    let workspaceKey: String?; let harvest: DroneHarvestSpec?

    init(
        executable: String, arguments: [String] = [], workingDirectory: String? = nil,
        environment: [String: String] = [:], envReferences: [String: String]? = nil,
        timeout: TimeInterval = 300, outputLimit: Int = DroneLimits.maxToolOperationBytes,
        workspaceKey: String? = nil, harvest: DroneHarvestSpec? = nil
    ) {
        self.executable = executable; self.arguments = arguments; self.workingDirectory = workingDirectory
        self.environment = environment; self.envReferences = envReferences
        self.timeout = timeout; self.outputLimit = outputLimit
        self.workspaceKey = workspaceKey; self.harvest = harvest
    }
}

struct DroneToolDiffRequest: Codable, Equatable, Sendable {
    let paths: [String]
    let contextLines: Int
    let maxBytes: Int

    init(
        paths: [String] = [],
        contextLines: Int = 3,
        maxBytes: Int = DroneLimits.maxToolOperationBytes
    ) {
        self.paths = paths
        self.contextLines = contextLines
        self.maxBytes = maxBytes
    }
}

enum DroneToolStream: String, Codable, Sendable {
    case standardOutput
    case standardError
    case diff
}

struct DroneToolOutputBody: Codable, Equatable, Sendable {
    let sequence: UInt64
    let offset: UInt64
    let stream: DroneToolStream
    let data: Data
    let truncated: Bool
}

struct DroneToolStreamOffsets: Codable, Equatable, Sendable {
    var standardOutput: UInt64 = 0
    var standardError: UInt64 = 0
    var diff: UInt64 = 0

    subscript(stream: DroneToolStream) -> UInt64 {
        get {
            switch stream {
            case .standardOutput: standardOutput
            case .standardError: standardError
            case .diff: diff
            }
        }
        set {
            switch stream {
            case .standardOutput: standardOutput = newValue
            case .standardError: standardError = newValue
            case .diff: diff = newValue
            }
        }
    }
}

struct DroneToolAttachBody: Codable, Equatable, Sendable {
    let originalRequestID: UUID
    let nextSequence: UInt64
    let offsets: DroneToolStreamOffsets
}

struct DroneToolCancelBody: Codable, Equatable, Sendable {
    let operationRequestID: UUID
    var syncTransfer: Bool?
}

enum DroneToolCompletionStatus: String, Codable, Sendable {
    case succeeded
    case failed
    case cancelled
}

struct DroneToolCompletionBody: Codable, Equatable, Sendable {
    let status: DroneToolCompletionStatus; let exitCode: Int32?; let finalSequence: UInt64
    let harvestArtifact: DroneHarvestArtifact?; let signal: Int32?
    let standardOutputTruncated: Bool?; let standardErrorTruncated: Bool?; let diffTruncated: Bool?
    let failureCode: String?; let failureReason: String?
    let rusage: DroneProcessResourceUsage?; let droppedBytes: DroneToolStreamOffsets?

    init(
        status: DroneToolCompletionStatus, exitCode: Int32? = nil, finalSequence: UInt64,
        harvestArtifact: DroneHarvestArtifact? = nil, signal: Int32? = nil,
        standardOutputTruncated: Bool? = nil, standardErrorTruncated: Bool? = nil, diffTruncated: Bool? = nil,
        failureCode: String? = nil, failureReason: String? = nil,
        rusage: DroneProcessResourceUsage? = nil, droppedBytes: DroneToolStreamOffsets? = nil
    ) {
        self.status = status; self.exitCode = exitCode; self.finalSequence = finalSequence
        self.harvestArtifact = harvestArtifact; self.signal = signal
        self.standardOutputTruncated = standardOutputTruncated
        self.standardErrorTruncated = standardErrorTruncated; self.diffTruncated = diffTruncated
        self.failureCode = failureCode; self.failureReason = failureReason
        self.rusage = rusage; self.droppedBytes = droppedBytes
    }
}

struct DroneToolRequestContext: Equatable, Sendable {
    let lease: DroneToolLease
    let requestID: UUID
    let idempotencyKey: String
}

enum DroneToolEvent: Equatable, Sendable {
    case output(DroneToolOutputBody)
    case completed(DroneToolCompletionBody)
}

protocol DroneToolEngine: Sendable {
    func read(
        _ request: DroneToolReadRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolReadResult

    func edit(
        _ request: DroneToolEditRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolEditResult

    func run(
        _ request: DroneToolProcessRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error>

    func diff(
        _ request: DroneToolDiffRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error>

    func cancel(context: DroneToolRequestContext, operationRequestID: UUID) async throws

    func sync(
        _ request: DroneToolSyncRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolSyncResult
}

extension DroneToolEngine {
    func sync(
        _ request: DroneToolSyncRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolSyncResult {
        throw DroneProtocolError.invalidState
    }
}

enum DroneWireErrorCode {
    static let bundleApplyFailed = "bundle_apply_failed"
    static let tipMismatch = "tip_mismatch"
    static let workspaceLocked = "workspace_locked"
    static let syncRequired = "sync_required"
    static let droneDraining = "drone_draining"
    static let secretResolutionFailed = "secret_resolution_failed"
    static let harnessUnavailable = "harness_unavailable"
    static let outputGap = "outputGap"
    static let idempotencyConflict = "idempotencyConflict"
    static let resourceLimit = "resourceLimit"
    static let backpressure = "backpressure"
    static let workerRestarted = "workerRestarted"
}

enum DroneBundleCompression: String, Codable, Equatable, Hashable, Sendable {
    case none
    case zstd
    case lzfse
}

enum DroneWorkspaceCleanPolicy: String, Codable, Sendable {
    case preserveIgnored, cleanAll
}

struct DroneToolSyncRequest: Codable, Equatable, Sendable {
    let workspaceId: String
    let bundle: Data
    let tip: String
    let baseRef: String?
    let compression: DroneBundleCompression
    let transferId: UUID?
    let chunkIndex: Int
    let totalChunks: Int
    let totalBytes: Int?
    let bundleSHA256: String?
    var windowed: Bool?
    var cleanPolicy: DroneWorkspaceCleanPolicy

    private enum CodingKeys: String, CodingKey {
        case workspaceId = "workspace_id"
        case cleanPolicy = "clean_policy"
        case bundle, windowed
        case tip
        case baseRef = "base_ref"
        case compression
        case transferId = "transfer_id"
        case chunkIndex = "chunk_index"
        case totalChunks = "total_chunks"
        case totalBytes = "total_bytes"
        case bundleSHA256 = "bundle_sha256"
    }

    init(
        workspaceId: String,
        bundle: Data,
        tip: String,
        baseRef: String? = nil,
        compression: DroneBundleCompression = .none,
        transferId: UUID? = nil,
        chunkIndex: Int = 0,
        totalChunks: Int = 1,
        totalBytes: Int? = nil,
        bundleSHA256: String? = nil, windowed: Bool? = nil, cleanPolicy: DroneWorkspaceCleanPolicy = .preserveIgnored
    ) {
        self.workspaceId = workspaceId
        self.bundle = bundle
        self.tip = tip
        self.baseRef = baseRef
        self.compression = compression
        self.transferId = transferId
        self.chunkIndex = chunkIndex
        self.totalChunks = totalChunks
        self.totalBytes = totalBytes
        self.bundleSHA256 = bundleSHA256
        self.windowed = windowed
        self.cleanPolicy = cleanPolicy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceId = try container.decode(String.self, forKey: .workspaceId)
        bundle = try container.decode(Data.self, forKey: .bundle)
        tip = try container.decode(String.self, forKey: .tip)
        baseRef = try container.decodeIfPresent(String.self, forKey: .baseRef)
        compression = try container.decodeIfPresent(DroneBundleCompression.self, forKey: .compression) ?? .none
        transferId = try container.decodeIfPresent(UUID.self, forKey: .transferId)
        chunkIndex = try container.decodeIfPresent(Int.self, forKey: .chunkIndex) ?? 0
        totalChunks = try container.decodeIfPresent(Int.self, forKey: .totalChunks) ?? 1
        totalBytes = try container.decodeIfPresent(Int.self, forKey: .totalBytes)
        cleanPolicy = try container.decodeIfPresent(DroneWorkspaceCleanPolicy.self, forKey: .cleanPolicy) ?? .preserveIgnored
        windowed = try container.decodeIfPresent(Bool.self, forKey: .windowed)
        bundleSHA256 = try container.decodeIfPresent(String.self, forKey: .bundleSHA256)
    }

    var isChunked: Bool { totalChunks > 1 }
    var isFinalChunk: Bool { chunkIndex == totalChunks - 1 }

    func chunked(
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        transferId: UUID? = nil
    ) throws -> [DroneToolSyncRequest] {
        try Array(DroneToolSyncChunks(self, chunkBytes: maxChunkBytes, transferID: transferId))
    }
}

/// Generates only the current wire chunk, including when the caller holds a disk-mapped git bundle.
struct DroneToolSyncChunks: RandomAccessCollection, Sendable {
    let startIndex = 0
    let endIndex: Int
    private let request: DroneToolSyncRequest
    private let chunkBytes: Int
    private let transferID: UUID?

    init(_ request: DroneToolSyncRequest, chunkBytes: Int, transferID: UUID? = nil) throws {
        guard (1...DroneLimits.maxSyncChunkBytes).contains(chunkBytes) else { throw DroneProtocolError.resourceLimit }
        try DroneToolValidation.validate(syncTransfer: request)
        self.request = request
        self.chunkBytes = chunkBytes
        endIndex = Swift.max(1, (request.bundle.count + chunkBytes - 1) / chunkBytes)
        guard endIndex <= DroneLimits.maxSyncChunks else { throw DroneProtocolError.resourceLimit }
        self.transferID = transferID ?? request.transferId ?? UUID()
    }

    subscript(index: Int) -> DroneToolSyncRequest {
        precondition(indices.contains(index))
        if endIndex == 1 { return request }
        let start = request.bundle.startIndex + index * chunkBytes
        let end = Swift.min(start + chunkBytes, request.bundle.endIndex)
        return DroneToolSyncRequest(workspaceId: request.workspaceId, bundle: Data(request.bundle[start..<end]),
                                    tip: request.tip, baseRef: request.baseRef, compression: request.compression,
                                    transferId: transferID, chunkIndex: index, totalChunks: endIndex,
                                    totalBytes: request.bundle.count, bundleSHA256: request.bundleSHA256, cleanPolicy: request.cleanPolicy)
    }
}
struct DroneToolSyncChunkAck: Codable, Equatable, Sendable {
    let transferId: UUID
    let chunkIndex: Int
    let receivedBytes: Int

    private enum CodingKeys: String, CodingKey {
        case transferId = "transfer_id"
        case chunkIndex = "chunk_index"
        case receivedBytes = "received_bytes"
    }
}

struct DroneToolSyncResult: Codable, Equatable, Sendable {
    let status: String
    let tip: String
    let objectCount: Int

    private enum CodingKeys: String, CodingKey {
        case status
        case tip
        case objectCount = "object_count"
    }

    init(status: String = "ok", tip: String, objectCount: Int) {
        self.status = status
        self.tip = tip
        self.objectCount = objectCount
    }
}

struct DroneAgentResourceCaps: Codable, Equatable, Sendable {
    static let `default` = DroneAgentResourceCaps()

    let maxConcurrentAgentJobs: Int
    let maxAgentDurationSeconds: TimeInterval
    let maxAgentMemoryBytes: Int64
    let maxOutputBytes: Int

    private enum CodingKeys: String, CodingKey {
        case maxConcurrentAgentJobs = "max_concurrent_agent_jobs"
        case maxAgentDurationSeconds = "max_agent_duration_seconds"
        case maxAgentMemoryBytes = "max_agent_memory_bytes"
        case maxOutputBytes = "max_output_bytes"
    }

    init(
        maxConcurrentAgentJobs: Int = DroneLimits.maxConcurrentAgentJobs,
        maxAgentDurationSeconds: TimeInterval = DroneLimits.maxAgentDurationSeconds,
        maxAgentMemoryBytes: Int64 = DroneLimits.maxAgentMemoryBytes,
        maxOutputBytes: Int = DroneLimits.maxAgentOutputBytes
    ) {
        self.maxConcurrentAgentJobs = maxConcurrentAgentJobs
        self.maxAgentDurationSeconds = maxAgentDurationSeconds
        self.maxAgentMemoryBytes = maxAgentMemoryBytes
        self.maxOutputBytes = maxOutputBytes
    }

    func validate() throws {
        guard (1 ... DroneLimits.maxConcurrentAgentJobsCeiling).contains(maxConcurrentAgentJobs),
              maxAgentDurationSeconds.isFinite,
              maxAgentDurationSeconds > 0,
              maxAgentDurationSeconds <= DroneLimits.maxAgentDurationSecondsCeiling,
              maxAgentMemoryBytes > 0,
              maxAgentMemoryBytes <= DroneLimits.maxAgentMemoryBytesCeiling,
              (1 ... DroneLimits.maxAgentOutputBytesCeiling).contains(maxOutputBytes)
        else { throw DroneProtocolError.resourceLimit }
    }
}

enum DroneLinkClass: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case remote
    case tailnet
    case local

    private var rank: Int {
        switch self {
        case .remote: 0
        case .tailnet: 1
        case .local: 2
        }
    }

    static func < (lhs: DroneLinkClass, rhs: DroneLinkClass) -> Bool {
        lhs.rank < rhs.rank
    }

    static func classify(latencyMs: Double, throughputMbps: Double) -> DroneLinkClass {
        guard latencyMs.isFinite, latencyMs >= 0,
              throughputMbps.isFinite, throughputMbps >= 0
        else { return .remote }
        if latencyMs < 5.0 && throughputMbps > 500.0 {
            return .local
        }
        if latencyMs <= 50.0 {
            return .tailnet
        }
        return .remote
    }

    /// Local nodes use uncompressed git bundles; tailnet and remote nodes
    /// always use zstd-compressed bundles regardless of drone advertisement.
    var recommendedBundleCompression: DroneBundleCompression {
        switch self {
        case .local: .none
        case .tailnet, .remote: .zstd
        }
    }
}

struct DroneThroughputBenchmarkResult: Codable, Equatable, Sendable {
    static let defaultTTLSeconds: TimeInterval = 24 * 60 * 60

    let latencyMs: Double
    let throughputMbps: Double
    let linkClass: DroneLinkClass
    let measuredAt: Date
    let expiresAt: Date

    private enum CodingKeys: String, CodingKey {
        case latencyMs = "latency_ms"
        case throughputMbps = "throughput_mbps"
        case linkClass = "link_class"
        case measuredAt = "measured_at"
        case expiresAt = "expires_at"
    }

    init(
        latencyMs: Double,
        throughputMbps: Double,
        linkClass: DroneLinkClass? = nil,
        measuredAt: Date = Date(),
        expiresAt: Date? = nil
    ) {
        self.latencyMs = latencyMs
        self.throughputMbps = throughputMbps
        self.linkClass = linkClass ?? DroneLinkClass.classify(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps
        )
        self.measuredAt = measuredAt
        self.expiresAt = expiresAt ?? measuredAt.addingTimeInterval(Self.defaultTTLSeconds)
    }

    func isExpired(now: Date = Date()) -> Bool {
        now >= expiresAt
    }

    var recommendedBundleCompression: DroneBundleCompression {
        linkClass.recommendedBundleCompression
    }

    static func compute(
        totalBytes: Int,
        elapsedSeconds: TimeInterval,
        latencyMs: Double,
        measuredAt: Date = Date(),
        ttl: TimeInterval = defaultTTLSeconds
    ) -> DroneThroughputBenchmarkResult {
        let clampedLatency = latencyMs.isFinite && latencyMs >= 0 ? latencyMs : 0
        let throughputMbps: Double
        if totalBytes > 0, elapsedSeconds.isFinite, elapsedSeconds > 0 {
            throughputMbps = (Double(totalBytes) * 8.0) / (elapsedSeconds * 1_000_000.0)
        } else {
            throughputMbps = 0
        }
        return DroneThroughputBenchmarkResult(
            latencyMs: clampedLatency,
            throughputMbps: throughputMbps,
            measuredAt: measuredAt,
            expiresAt: measuredAt.addingTimeInterval(max(0, ttl))
        )
    }

    func validate() throws {
        guard latencyMs.isFinite, latencyMs >= 0,
              throughputMbps.isFinite, throughputMbps >= 0,
              expiresAt >= measuredAt
        else { throw DroneProtocolError.malformedMessage }
    }
}

enum DroneBenchmarkConstants {
    static let defaultTotalBytes = 16 * 1_024 * 1_024
    static let defaultChunkBytes = 512 * 1_024
    static let maxTotalBytes = 64 * 1_024 * 1_024
    static let maxChunkBytes = 512 * 1_024
    static let maxChunks = 2_048
}

struct DroneBenchmarkProbeRequest: Codable, Equatable, Sendable {
    let probeId: UUID
    let chunkIndex: Int
    let totalChunks: Int
    let totalBytes: Int
    let payload: Data

    private enum CodingKeys: String, CodingKey {
        case probeId = "probe_id"
        case chunkIndex = "chunk_index"
        case totalChunks = "total_chunks"
        case totalBytes = "total_bytes"
        case payload
    }

    init(
        probeId: UUID = UUID(),
        chunkIndex: Int = 0,
        totalChunks: Int = 1,
        totalBytes: Int? = nil,
        payload: Data
    ) {
        self.probeId = probeId
        self.chunkIndex = chunkIndex
        self.totalChunks = totalChunks
        self.totalBytes = totalBytes ?? payload.count
        self.payload = payload
    }

    var isFinalChunk: Bool { chunkIndex == totalChunks - 1 }

    static func chunkCount(
        totalBytes: Int = DroneBenchmarkConstants.defaultTotalBytes,
        chunkBytes: Int = DroneBenchmarkConstants.defaultChunkBytes
    ) throws -> Int {
        guard (1 ... DroneBenchmarkConstants.maxTotalBytes).contains(totalBytes),
              (1 ... DroneBenchmarkConstants.maxChunkBytes).contains(chunkBytes)
        else { throw DroneProtocolError.resourceLimit }
        let count = (totalBytes + chunkBytes - 1) / chunkBytes
        guard count <= DroneBenchmarkConstants.maxChunks else {
            throw DroneProtocolError.resourceLimit
        }
        return count
    }

    static func makeChunk(
        probeId: UUID,
        chunkIndex: Int,
        totalBytes: Int = DroneBenchmarkConstants.defaultTotalBytes,
        chunkBytes: Int = DroneBenchmarkConstants.defaultChunkBytes,
        fillByte: UInt8 = 0xA5
    ) throws -> DroneBenchmarkProbeRequest {
        let totalChunks = try chunkCount(totalBytes: totalBytes, chunkBytes: chunkBytes)
        guard (0 ..< totalChunks).contains(chunkIndex) else {
            throw DroneProtocolError.malformedMessage
        }
        let offset = chunkIndex * chunkBytes
        let remaining = totalBytes - offset
        let length = min(chunkBytes, remaining)
        return DroneBenchmarkProbeRequest(
            probeId: probeId,
            chunkIndex: chunkIndex,
            totalChunks: totalChunks,
            totalBytes: totalBytes,
            payload: Data(repeating: fillByte, count: length)
        )
    }
}

struct DroneBenchmarkProbeAck: Codable, Equatable, Sendable {
    let probeId: UUID
    let chunkIndex: Int
    let receivedBytes: Int
    let totalReceivedBytes: Int
    let complete: Bool
    let serverProcessingMs: Double?
    let payloadSHA256: String?

    private enum CodingKeys: String, CodingKey {
        case probeId = "probe_id"
        case chunkIndex = "chunk_index"
        case receivedBytes = "received_bytes"
        case totalReceivedBytes = "total_received_bytes"
        case complete
        case serverProcessingMs = "server_processing_ms"
        case payloadSHA256 = "payload_sha256"
    }

    init(
        probeId: UUID, chunkIndex: Int, receivedBytes: Int, totalReceivedBytes: Int,
        complete: Bool, serverProcessingMs: Double? = nil, payloadSHA256: String? = nil
    ) {
        self.probeId = probeId
        self.chunkIndex = chunkIndex
        self.receivedBytes = receivedBytes
        self.totalReceivedBytes = totalReceivedBytes
        self.complete = complete
        self.serverProcessingMs = serverProcessingMs
        self.payloadSHA256 = payloadSHA256
    }
}

/// Single-gate drone machine state machine (§7): workspace lock and busy/syncing
/// state are enforced together so busy, syncing, or draining drones never accept new work.
struct DroneMachineStateMachine: Equatable, Sendable {
    private(set) var status: DroneMachineStatus = .idle
    private(set) var activeJobId: String?
    private(set) var lockedWorkspaceId: String?
    private(set) var drainRequested = false

    init(
        status: DroneMachineStatus = .idle,
        activeJobId: String? = nil,
        lockedWorkspaceId: String? = nil,
        drainRequested: Bool = false
    ) {
        self.status = status
        self.activeJobId = activeJobId
        self.lockedWorkspaceId = lockedWorkspaceId
        self.drainRequested = drainRequested
    }

    var isAcceptingWork: Bool {
        status == .idle && !drainRequested && activeJobId == nil && lockedWorkspaceId == nil
    }

    var heartbeatBody: DroneHeartbeatBody {
        DroneHeartbeatBody(status: status, activeJobId: activeJobId)
    }

    mutating func beginSync(workspaceId: String) throws {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        if drainRequested || status == .draining {
            throw DroneProtocolError.invalidState
        }
        guard status == .idle, activeJobId == nil, lockedWorkspaceId == nil else {
            throw DroneProtocolError.resourceLimit
        }
        status = .syncing
        lockedWorkspaceId = workspaceId
    }

    mutating func finishSync() {
        guard activeJobId == nil else { return }
        lockedWorkspaceId = nil
        if status == .syncing || status == .draining {
            status = drainRequested ? .draining : .idle
        }
    }

    mutating func beginJob(jobId: String, workspaceId: String) throws {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        guard (1 ... 128).contains(jobId.utf8.count), !jobId.utf8.contains(0) else {
            throw DroneProtocolError.invalidIdentifier
        }
        if drainRequested || status == .draining {
            throw DroneProtocolError.invalidState
        }
        guard status == .idle, activeJobId == nil, lockedWorkspaceId == nil else {
            throw DroneProtocolError.resourceLimit
        }
        status = .busy
        activeJobId = jobId
        lockedWorkspaceId = workspaceId
    }

    mutating func finishJob(jobId: String) {
        guard activeJobId == jobId else { return }
        activeJobId = nil
        lockedWorkspaceId = nil
        status = drainRequested ? .draining : .idle
    }

    mutating func drain() {
        drainRequested = true
        status = .draining
    }

    mutating func resume() {
        drainRequested = false
        if activeJobId != nil {
            status = .busy
        } else if lockedWorkspaceId != nil {
            status = .syncing
        } else {
            status = .idle
        }
    }
}

struct DroneHarvestSpec: Codable, Equatable, Sendable {
    let patterns: [String]; let discardUnharvested: Bool; let compression: DroneBundleCompression?

    private enum CodingKeys: String, CodingKey {
        case patterns; case discardUnharvested = "discard_unharvested"; case compression
    }

    init(patterns: [String], discardUnharvested: Bool = true, compression: DroneBundleCompression? = nil) {
        self.patterns = patterns; self.discardUnharvested = discardUnharvested; self.compression = compression
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        patterns = try container.decode([String].self, forKey: .patterns)
        discardUnharvested = try container.decodeIfPresent(Bool.self, forKey: .discardUnharvested) ?? true
        compression = try container.decodeIfPresent(DroneBundleCompression.self, forKey: .compression)
    }
}

struct DroneHarvestArtifact: Codable, Equatable, Sendable {
    let jobId: String; let workspaceId: String; let archivePath: String
    let includedPaths: [String]; let byteCount: Int; let sha256: String?
    let createdAt: Date; let compression: DroneBundleCompression?

    private enum CodingKeys: String, CodingKey {
        case jobId = "job_id"; case workspaceId = "workspace_id"; case archivePath = "archive_path"
        case includedPaths = "included_paths"; case byteCount = "byte_count"
        case sha256; case createdAt = "created_at"; case compression
    }

    init(
        jobId: String, workspaceId: String, archivePath: String, includedPaths: [String],
        byteCount: Int, sha256: String? = nil, createdAt: Date = Date(),
        compression: DroneBundleCompression? = nil
    ) {
        self.jobId = jobId; self.workspaceId = workspaceId; self.archivePath = archivePath
        self.includedPaths = includedPaths; self.byteCount = byteCount; self.sha256 = sha256
        self.createdAt = createdAt; self.compression = compression
    }
}

struct DroneWorktreeRecord: Codable, Equatable, Hashable, Sendable {
    let workspaceId: String
    let droneHostname: String
    let lastSyncedTip: String
    let activeJobId: String?
    enum Plane: String, Codable, Sendable { case bundle, chatSync }
    let droneId: UUID?
    let activeJobIds: [String]?
    let plane: Plane?
    var jobs: [String] { activeJobIds ?? activeJobId.map { [$0] } ?? [] }
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case workspaceId = "workspace_id"
        case droneHostname = "drone_hostname"
        case lastSyncedTip = "last_synced_tip"
        case activeJobId = "active_job_id"
        case updatedAt = "updated_at"
        case droneId = "drone_id"
        case activeJobIds = "active_job_ids"
        case plane
    }

    init(
        workspaceId: String,
        droneHostname: String,
        lastSyncedTip: String,
        activeJobId: String? = nil,
        updatedAt: Date = Date(), droneId: UUID? = nil, activeJobIds: [String]? = nil, plane: Plane? = nil
    ) {
        self.workspaceId = workspaceId
        self.droneHostname = droneHostname
        self.lastSyncedTip = lastSyncedTip
        self.activeJobId = activeJobIds?.first ?? activeJobId
        self.activeJobIds = activeJobIds
        self.droneId = droneId
        self.plane = plane
        self.updatedAt = updatedAt
    }

    func validate() throws {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        guard !droneHostname.isEmpty,
              droneHostname.utf8.count <= 253,
              !droneHostname.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }),
              !droneHostname.utf8.contains(0)
        else { throw DroneProtocolError.invalidIdentifier }
        try DroneToolValidation.validate(gitSHA: lastSyncedTip)
        guard jobs.count <= DroneLimits.maxConcurrentJobs, Set(jobs).count == jobs.count,
              jobs.first == activeJobId else { throw DroneProtocolError.invalidIdentifier }
        for activeJobId in jobs {
            guard (1 ... 128).contains(activeJobId.utf8.count),
                  !activeJobId.utf8.contains(0),
                  activeJobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
            else { throw DroneProtocolError.invalidIdentifier }
        }
    }

    static func defaultRegistryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL {
        if let overridden = environment["BLAU_PILOT_ROOT"], !overridden.isEmpty {
            return URL(fileURLWithPath: overridden, isDirectory: true)
                .appendingPathComponent("worktrees.json")
        }
        let appSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Pilot", isDirectory: true)
            .appendingPathComponent("worktrees.json")
    }
}

struct DroneWorktreeRegistrySnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var worktrees: [String: DroneWorktreeRecord]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case worktrees
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        worktrees: [String: DroneWorktreeRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.worktrees = worktrees
    }
}

enum DroneToolValidation {
    static func validate(path: String) throws {
        guard !path.isEmpty, path.utf8.count <= DroneLimits.maxToolPathBytes,
              !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              !path.utf8.contains(0), !path.contains("//")
        else { throw DroneProtocolError.unauthorized }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw DroneProtocolError.unauthorized }
    }

    static func validate(optionalPath path: String?) throws {
        if let path { try validate(path: path) }
    }

    static func validate(read request: DroneToolReadRequest) throws {
        try validate(path: request.path)
        guard (1 ... DroneLimits.maxToolReadBytes).contains(request.maxBytes) else { throw DroneProtocolError.resourceLimit }
        if let offset = request.offset, offset > DroneLimits.maxToolReadOffset { throw DroneProtocolError.resourceLimit }
    }

    static func validate(readResult result: DroneToolReadResult) throws {
        guard result.data.count <= DroneLimits.maxToolReadBytes else { throw DroneProtocolError.resourceLimit }
    }

    static func validate(edit request: DroneToolEditRequest) throws {
        try validate(path: request.path)
        guard !request.oldData.isEmpty,
              request.oldData.count <= DroneLimits.maxToolEditBytes,
              request.newData.count <= DroneLimits.maxToolEditBytes
        else { throw DroneProtocolError.resourceLimit }
        if let digest = request.expectedSHA256 {
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { throw DroneProtocolError.malformedMessage }
        }
    }

    static func validate(
        processArguments arguments: [String], maxArguments: Int = DroneLimits.maxToolArguments,
        maxArgumentBytes: Int = DroneLimits.maxToolArgumentBytes, maxTotalBytes: Int = DroneLimits.maxToolArgumentsBytes
    ) throws {
        guard arguments.count <= maxArguments else { throw DroneProtocolError.resourceLimit }
        var totalBytes = 0
        for argument in arguments {
            let count = argument.utf8.count
            guard !argument.utf8.contains(0), count <= maxArgumentBytes else { throw DroneProtocolError.resourceLimit }
            totalBytes += count
            guard totalBytes <= maxTotalBytes else { throw DroneProtocolError.resourceLimit }
        }
    }

    static func validate(process request: DroneToolProcessRequest) throws {
        guard !request.executable.isEmpty,
              request.executable.utf8.count <= DroneLimits.maxToolExecutableBytes,
              !request.executable.contains("/"), !request.executable.contains("\\"), !request.executable.utf8.contains(0),
              request.timeout.isFinite, request.timeout > 0, request.timeout <= DroneLimits.maxToolTimeout,
              (1 ... DroneLimits.maxToolOperationBytes).contains(request.outputLimit)
        else { throw DroneProtocolError.resourceLimit }
        try validate(processArguments: request.arguments)
        try validate(optionalPath: request.workingDirectory)
        try DroneAuthorization.validateEnvironment(request.environment)
        try DroneAuthorization.validateEnvironmentReferences(request.envReferences)
        if let workspaceKey = request.workspaceKey { try validate(workspaceId: workspaceKey) }
        if let harvest = request.harvest { try validate(harvest: harvest) }
    }

    static func validate(
        diffPaths paths: [String], contextLines: Int, maxBytes: Int,
        maxPaths: Int = DroneLimits.maxToolDiffPaths,
        maxContextLines: Int = DroneLimits.maxToolDiffContextLines,
        maxOutputBytes: Int = DroneLimits.maxToolOperationBytes
    ) throws {
        guard paths.count <= maxPaths, Set(paths).count == paths.count,
              (0 ... maxContextLines).contains(contextLines), (1 ... maxOutputBytes).contains(maxBytes)
        else { throw DroneProtocolError.resourceLimit }
        for path in paths { try validate(path: path) }
    }

    static func validate(diff request: DroneToolDiffRequest) throws {
        try validate(diffPaths: request.paths, contextLines: request.contextLines, maxBytes: request.maxBytes)
    }

    static func validate(output: DroneToolOutputBody) throws {
        guard !output.data.isEmpty, output.data.count <= DroneLimits.maxOutputChunkBytes else { throw DroneProtocolError.resourceLimit }
    }

    static func validate(completion: DroneToolCompletionBody) throws {
        if completion.status == .cancelled, completion.exitCode != nil { throw DroneProtocolError.malformedMessage }
        if let artifact = completion.harvestArtifact { try validate(harvestArtifact: artifact) }
        try validateCompletionV2Fields(completion)
    }

    static func validate(workspaceId: String) throws {
        let bytes = Array(workspaceId.utf8)
        guard (1 ... DroneLimits.maxWorkspaceIdBytes).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !workspaceId.contains(".."),
              !workspaceId.hasSuffix("."),
              !workspaceId.lowercased().hasSuffix(".lock"),
              bytes.allSatisfy({ isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    static func validate(gitSHA sha: String) throws {
        guard sha.count == 40 || sha.count == 64,
              sha.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    static func validate(baseRef: String?) throws {
        guard let baseRef else { return }
        guard (1 ... 256).contains(baseRef.utf8.count),
              !baseRef.utf8.contains(0),
              !baseRef.hasPrefix("-"),
              !baseRef.hasPrefix("/"),
              !baseRef.hasPrefix("."),
              !baseRef.hasSuffix("/"),
              !baseRef.hasSuffix("."),
              !baseRef.hasSuffix(".lock"),
              !baseRef.contains(".."),
              !baseRef.contains("@{"),
              !baseRef.contains("\\"),
              !baseRef.contains("//"),
              baseRef.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    static func validate(sync request: DroneToolSyncRequest) throws {
        try validateSyncMetadata(request)
        guard !request.bundle.isEmpty, request.bundle.count <= DroneLimits.maxSyncChunkBytes else {
            throw DroneProtocolError.resourceLimit
        }
        guard (1 ... DroneLimits.maxSyncChunks).contains(request.totalChunks),
              (0 ..< request.totalChunks).contains(request.chunkIndex)
        else { throw DroneProtocolError.malformedMessage }
        if request.totalChunks > 1 {
            guard request.transferId != nil else { throw DroneProtocolError.malformedMessage }
        }
        if let totalBytes = request.totalBytes {
            guard (1 ... DroneLimits.maxToolSyncTotalBytes).contains(totalBytes) else {
                throw DroneProtocolError.resourceLimit
            }
        }
    }

    static func validate(syncTransfer request: DroneToolSyncRequest) throws {
        try validateSyncMetadata(request)
        guard !request.bundle.isEmpty, request.bundle.count <= DroneLimits.maxToolSyncTotalBytes else {
            throw DroneProtocolError.resourceLimit
        }
    }

    private static func validateSyncMetadata(_ request: DroneToolSyncRequest) throws {
        try validate(workspaceId: request.workspaceId)
        try validate(gitSHA: request.tip)
        try validate(baseRef: request.baseRef)
        if let sha = request.bundleSHA256 {
            guard sha.count == 64, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }

    static func validate(syncChunkAck ack: DroneToolSyncChunkAck) throws {
        guard (0 ..< DroneLimits.maxSyncChunks).contains(ack.chunkIndex),
              (1 ... DroneLimits.maxToolSyncTotalBytes).contains(ack.receivedBytes)
        else { throw DroneProtocolError.malformedMessage }
    }

    static func validate(syncResult result: DroneToolSyncResult) throws {
        guard result.status == "ok", result.objectCount >= 0 else {
            throw DroneProtocolError.malformedMessage
        }
        try validate(gitSHA: result.tip)
    }

    static func validate(harness: String) throws {
        let bytes = Array(harness.utf8)
        guard (1 ... DroneLimits.maxHarnessNameBytes).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !harness.contains(".."),
              bytes.allSatisfy({ isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    static func validate(commandTemplate template: [String]) throws {
        guard !template.isEmpty,
              template.count <= DroneLimits.maxCommandTemplateArgs,
              template.allSatisfy({
                  $0.utf8.count <= DroneLimits.maxCommandTemplateArgBytes && !$0.utf8.contains(0)
              }),
              template.reduce(0, { $0 + $1.utf8.count }) <= DroneLimits.maxCommandTemplateTotalBytes
        else { throw DroneProtocolError.resourceLimit }
    }

    static func validate(harvest spec: DroneHarvestSpec) throws {
        guard !spec.patterns.isEmpty,
              spec.patterns.count <= DroneLimits.maxHarvestPatterns,
              Set(spec.patterns).count == spec.patterns.count
        else { throw DroneProtocolError.resourceLimit }
        for pattern in spec.patterns {
            try validate(path: pattern)
            guard !pattern.contains("***"),
                  pattern.unicodeScalars.count(where: { $0 == "*" || $0 == "?" }) <= 16
            else { throw DroneProtocolError.malformedMessage }
        }
    }

    static func validate(harvestArtifact artifact: DroneHarvestArtifact) throws {
        guard artifact.compression != .lzfse else { throw DroneProtocolError.malformedMessage }
        try validate(workspaceId: artifact.workspaceId)
        guard (1 ... 128).contains(artifact.jobId.utf8.count),
              !artifact.jobId.utf8.contains(0),
              artifact.jobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else { throw DroneProtocolError.invalidIdentifier }
        try validate(path: artifact.archivePath)
        guard artifact.includedPaths.count <= DroneLimits.maxHarvestIncludedPaths,
              (0 ... DroneLimits.maxHarvestArchiveBytes).contains(artifact.byteCount)
        else { throw DroneProtocolError.resourceLimit }
        for included in artifact.includedPaths {
            try validate(path: included)
        }
        if let sha = artifact.sha256 {
            guard sha.count == 64, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }

    static func validate(benchmarkProbe probe: DroneBenchmarkProbeRequest) throws {
        guard (1 ... DroneBenchmarkConstants.maxChunks).contains(probe.totalChunks),
              (0 ..< probe.totalChunks).contains(probe.chunkIndex),
              (1 ... DroneBenchmarkConstants.maxTotalBytes).contains(probe.totalBytes),
              !probe.payload.isEmpty,
              probe.payload.count <= DroneBenchmarkConstants.maxChunkBytes
        else { throw DroneProtocolError.resourceLimit }
    }

    static func validate(benchmarkAck ack: DroneBenchmarkProbeAck) throws {
        guard (0 ..< DroneBenchmarkConstants.maxChunks).contains(ack.chunkIndex),
              (0 ... DroneBenchmarkConstants.maxChunkBytes).contains(ack.receivedBytes),
              (0 ... DroneBenchmarkConstants.maxTotalBytes).contains(ack.totalReceivedBytes)
        else { throw DroneProtocolError.malformedMessage }
        if let processingMs = ack.serverProcessingMs {
            guard processingMs.isFinite, processingMs >= 0 else {
                throw DroneProtocolError.malformedMessage
            }
        }
        if let sha = ack.payloadSHA256 {
            guard sha.count == 64, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

extension DroneProtocolCodec {
    static func encodeBinaryToolSync(
        _ envelope: DroneEnvelope,
        body: DroneToolSyncRequest
    ) -> Data? {
        guard let requestID = envelope.requestID,
              let lease = envelope.lease,
              let key = envelope.idempotencyKey
        else { return nil }
        let keyBytes = Data(key.utf8)
        let workspaceBytes = Data(body.workspaceId.utf8)
        let tipBytes = Data(body.tip.utf8)
        let baseRefBytes = body.baseRef.map { Data($0.utf8) }
        let shaBytes = body.bundleSHA256.map { Data($0.utf8) }
        guard let keyLength = UInt16(exactly: keyBytes.count),
              let workspaceLength = UInt16(exactly: workspaceBytes.count),
              let tipLength = UInt8(exactly: tipBytes.count),
              let chunkIndex = UInt32(exactly: body.chunkIndex),
              let totalChunks = UInt32(exactly: body.totalChunks),
              baseRefBytes == nil || UInt16(exactly: baseRefBytes?.count ?? 0) != nil,
              shaBytes == nil || shaBytes?.count == 64
        else { return nil }
        var flags: UInt8 = body.compression == .zstd ? 1 : 0
        if body.compression == .lzfse { flags |= (1 << 6) }
        if baseRefBytes != nil { flags |= (1 << 1) }
        if body.transferId != nil { flags |= (1 << 2) }
        if body.totalBytes != nil { flags |= (1 << 3) }
        if shaBytes != nil { flags |= (1 << 4) }
        if body.cleanPolicy == .cleanAll { flags |= (1 << 7) }
        if body.windowed == true { flags |= (1 << 5) }

        var out = Data(
            capacity: 4 + 16 + leaseBinaryBytes + 2 + keyBytes.count + 2 + workspaceBytes.count
                + 1 + tipBytes.count + 8 + (baseRefBytes.map { 2 + $0.count } ?? 0)
                + (body.transferId != nil ? 16 : 0) + (body.totalBytes != nil ? 8 : 0)
                + (shaBytes?.count ?? 0) + body.bundle.count
        )
        out.append(binaryFrameMagic)
        out.append(BinaryKind.toolSync.rawValue)
        out.append(flags)
        out.append(0)
        appendUUID(requestID, to: &out)
        appendLease(lease, to: &out)
        appendBE16(keyLength, to: &out)
        out.append(keyBytes)
        appendBE16(workspaceLength, to: &out)
        out.append(workspaceBytes)
        out.append(tipLength)
        out.append(tipBytes)
        appendBE32(chunkIndex, to: &out)
        appendBE32(totalChunks, to: &out)
        if let baseRefBytes, let baseRefLength = UInt16(exactly: baseRefBytes.count) {
            appendBE16(baseRefLength, to: &out)
            out.append(baseRefBytes)
        }
        if let transferId = body.transferId {
            appendUUID(transferId, to: &out)
        }
        if let totalBytes = body.totalBytes {
            guard let totalU64 = UInt64(exactly: totalBytes) else { return nil }
            appendBE64(totalU64, to: &out)
        }
        if let shaBytes {
            out.append(shaBytes)
        }
        out.append(body.bundle)
        return out
    }

    static func decodeBinaryToolSync(_ data: Data, b2: UInt8, b3: UInt8) throws -> DroneEnvelope {
        guard b3 == 0, (b2 & 0x41) != 0x41 else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        var cursor = base + 4 + 16 + leaseBinaryBytes
        guard data.endIndex >= cursor + 2 else { throw DroneProtocolError.malformedMessage }
        let requestID = readUUID(data, at: base + 4)
        let lease = readLease(data, at: base + 20)
        let key = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: 128)
        let workspaceId = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: DroneLimits.maxWorkspaceIdBytes)
        guard data.endIndex >= cursor + 1 else { throw DroneProtocolError.malformedMessage }
        let tipLen = Int(data[cursor])
        cursor += 1
        guard tipLen == 40 || tipLen == 64, data.endIndex >= cursor + tipLen + 8 else {
            throw DroneProtocolError.malformedMessage
        }
        let tip = try readExactUTF8(data, cursor: &cursor, length: tipLen)
        let chunkIndex = Int(readBE32(data, at: cursor))
        let totalChunks = Int(readBE32(data, at: cursor + 4))
        cursor += 8

        let compression: DroneBundleCompression = (b2 & 0x40) != 0 ? .lzfse : (b2 & 1) != 0 ? .zstd : .none
        let baseRef: String? = (b2 & (1 << 1)) != 0
            ? try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: 256)
            : nil
        var transferId: UUID?
        if (b2 & (1 << 2)) != 0 {
            guard data.endIndex >= cursor + 16 else { throw DroneProtocolError.malformedMessage }
            transferId = readUUID(data, at: cursor)
            cursor += 16
        }
        var totalBytes: Int?
        if (b2 & (1 << 3)) != 0 {
            guard data.endIndex >= cursor + 8 else { throw DroneProtocolError.malformedMessage }
            guard let parsed = Int(exactly: readBE64(data, at: cursor)) else {
                throw DroneProtocolError.resourceLimit
            }
            totalBytes = parsed
            cursor += 8
        }
        let bundleSHA256: String? = (b2 & (1 << 4)) != 0
            ? try readExactUTF8(data, cursor: &cursor, length: 64)
            : nil
        let bundleCount = data.endIndex - cursor
        guard bundleCount > 0, bundleCount <= DroneLimits.maxSyncChunkBytes else {
            throw DroneProtocolError.resourceLimit
        }
        return DroneEnvelope(
            kind: .toolSync,
            requestID: requestID,
            lease: lease,
            idempotencyKey: key,
            body: .toolSync(DroneToolSyncRequest(
                workspaceId: workspaceId,
                bundle: Data(data[cursor...]),
                tip: tip,
                baseRef: baseRef,
                compression: compression,
                transferId: transferId,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                totalBytes: totalBytes,
                bundleSHA256: bundleSHA256, windowed: b2 & (1 << 5) != 0 ? true : nil,
                cleanPolicy: b2 & (1 << 7) != 0 ? .cleanAll : .preserveIgnored
            ))
        )
    }

    private static func readLengthPrefixedUTF8(
        _ data: Data,
        cursor: inout Int,
        maxLength: Int
    ) throws -> String {
        guard data.endIndex >= cursor + 2 else { throw DroneProtocolError.malformedMessage }
        let length = Int(readBE16(data, at: cursor))
        cursor += 2
        guard length <= maxLength else { throw DroneProtocolError.malformedMessage }
        return try readExactUTF8(data, cursor: &cursor, length: length)
    }

    private static func readExactUTF8(_ data: Data, cursor: inout Int, length: Int) throws -> String {
        guard data.endIndex >= cursor + length,
              let value = String(data: data[cursor ..< (cursor + length)], encoding: .utf8)
        else { throw DroneProtocolError.malformedMessage }
        cursor += length
        return value
    }

    static func encodeBinaryBenchmarkProbe(
        _ envelope: DroneEnvelope,
        body: DroneBenchmarkProbeRequest
    ) -> Data? {
        guard let requestID = envelope.requestID,
              let chunkIndex = UInt32(exactly: body.chunkIndex),
              let totalChunks = UInt32(exactly: body.totalChunks),
              let totalBytes = UInt64(exactly: body.totalBytes)
        else { return nil }
        var out = Data(capacity: 52 + body.payload.count)
        out.append(binaryFrameMagic)
        out.append(BinaryKind.benchmarkProbe.rawValue)
        out.append(0)
        out.append(0)
        appendUUID(requestID, to: &out)
        appendUUID(body.probeId, to: &out)
        appendBE32(chunkIndex, to: &out)
        appendBE32(totalChunks, to: &out)
        appendBE64(totalBytes, to: &out)
        out.append(body.payload)
        return out
    }

    static func decodeBinaryBenchmarkProbe(_ data: Data, b2: UInt8, b3: UInt8) throws -> DroneEnvelope {
        guard b2 == 0, b3 == 0, data.count > 52 else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        let payloadCount = data.count - 52
        guard payloadCount <= DroneBenchmarkConstants.maxChunkBytes else {
            throw DroneProtocolError.resourceLimit
        }
        let requestID = readUUID(data, at: base + 4)
        let probeId = readUUID(data, at: base + 20)
        let chunkIndex = Int(readBE32(data, at: base + 36))
        let totalChunks = Int(readBE32(data, at: base + 40))
        guard let totalBytes = Int(exactly: readBE64(data, at: base + 44)) else {
            throw DroneProtocolError.resourceLimit
        }
        let payload = Data(data[(base + 52)...])
        return DroneEnvelope(
            kind: .benchmarkProbe,
            requestID: requestID,
            body: .benchmarkProbe(DroneBenchmarkProbeRequest(
                probeId: probeId,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                totalBytes: totalBytes,
                payload: payload
            ))
        )
    }
}

enum DroneToolWorkerAuthorization {
    /// A request ID is a correlation token, never authority to read retained output.
    static func authorizeReplay(
        storedLease: DroneToolLease?,
        requestingLease: DroneToolLease
    ) throws {
        guard let storedLease,
              storedLease.controllerID == requestingLease.controllerID,
              storedLease.droneID == requestingLease.droneID,
              storedLease.workspaceID == requestingLease.workspaceID
        else { throw DroneProtocolError.unauthorized }
    }

    static func authorize(
        _ envelope: DroneEnvelope,
        authenticatedControllerID: UUID,
        authenticatedDroneID: UUID,
        approvedLease: DroneToolLease,
        now: TimeInterval
    ) throws {
        try envelope.validate()
        guard envelope.kind.isTool, envelope.lease == approvedLease else {
            throw DroneProtocolError.unauthorized
        }
        try approvedLease.validate(
            authenticatedControllerID: authenticatedControllerID,
            authenticatedDroneID: authenticatedDroneID,
            expectedJobID: approvedLease.jobID,
            expectedWorkspaceID: approvedLease.workspaceID,
            now: now
        )
    }
}

extension DroneMessageKind {
    var isTool: Bool {
        switch self {
        case .toolRead, .toolReadResult, .toolEdit, .toolEditResult, .toolRun, .toolDiff,
             .toolAccepted, .toolOutput, .toolCompletion, .toolCancel, .toolCancelled,
             .toolAttach, .toolAttached, .toolSync, .toolSyncChunkAck, .toolSyncResult:
            true
        default:
            false
        }
    }

    var isToolRequest: Bool {
        switch self {
        case .toolRead, .toolEdit, .toolRun, .toolDiff, .toolCancel, .toolAttach, .toolSync: true
        default: false
        }
    }
}

extension DroneProtocol {
    static func isWorkerAdvertisedCapability(_ capability: String) -> Bool {
        if capability == agentCapability { return true }
        guard capability.hasPrefix(harnessCapabilityPrefix) else { return false }
        let name = String(capability.dropFirst(harnessCapabilityPrefix.count))
        return (try? DroneToolValidation.validate(harness: name)) != nil
    }
}
