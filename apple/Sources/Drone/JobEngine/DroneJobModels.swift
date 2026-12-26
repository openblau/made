import Foundation

enum DroneJobState: String, Codable, Sendable {
    case accepted
    case running
    case completed
    case failed
    case cancelled

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

enum DroneJobStream: String, Codable, Sendable {
    case standardOutput
    case standardError
}

enum DroneTerminationSignal: String, Codable, Equatable, Sendable {
    case interrupt = "SIGINT"
    case terminate = "SIGTERM"
    case hangup = "SIGHUP"

    var posixSignal: Int32 {
        switch self {
        case .interrupt: SIGINT
        case .terminate: SIGTERM
        case .hangup: SIGHUP
        }
    }
}

struct DroneProcessOperation: Codable, Equatable, Sendable {
    var executablePath: String
    var arguments: [String] = []
    var relativeDirectory: String = "."
    var timeoutMilliseconds: Int = 30_000
    var standardOutputLimit: Int = DroneLimits.maxToolOperationBytes
    var standardErrorLimit: Int = 256 * 1_024
    var stdinData: Data?
    var cancellationGracePeriodMilliseconds: Int?
    var cancellationSignal: DroneTerminationSignal = .terminate

    init(
        executablePath: String,
        arguments: [String] = [],
        relativeDirectory: String = ".",
        timeoutMilliseconds: Int = 30_000,
        standardOutputLimit: Int = DroneLimits.maxToolOperationBytes,
        standardErrorLimit: Int = 256 * 1_024,
        stdinData: Data? = nil,
        cancellationGracePeriodMilliseconds: Int? = nil,
        cancellationSignal: DroneTerminationSignal = .terminate
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.relativeDirectory = relativeDirectory
        self.timeoutMilliseconds = timeoutMilliseconds
        self.standardOutputLimit = standardOutputLimit
        self.standardErrorLimit = standardErrorLimit
        self.stdinData = stdinData
        self.cancellationGracePeriodMilliseconds = cancellationGracePeriodMilliseconds
        self.cancellationSignal = cancellationSignal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        executablePath = try container.decode(String.self, forKey: .executablePath)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        relativeDirectory = try container.decodeIfPresent(String.self, forKey: .relativeDirectory) ?? "."
        timeoutMilliseconds = try container.decodeIfPresent(Int.self, forKey: .timeoutMilliseconds) ?? 30_000
        standardOutputLimit = try container.decodeIfPresent(Int.self, forKey: .standardOutputLimit)
            ?? DroneLimits.maxToolOperationBytes
        standardErrorLimit = try container.decodeIfPresent(Int.self, forKey: .standardErrorLimit) ?? (256 * 1_024)
        stdinData = try container.decodeIfPresent(Data.self, forKey: .stdinData)
        cancellationGracePeriodMilliseconds = try container.decodeIfPresent(
            Int.self,
            forKey: .cancellationGracePeriodMilliseconds
        )
        cancellationSignal = try container.decodeIfPresent(
            DroneTerminationSignal.self,
            forKey: .cancellationSignal
        ) ?? .terminate
    }
}

struct DroneReadFileOperation: Codable, Equatable, Sendable {
    var relativePath: String
    var maximumBytes: Int = 1_048_576
    var offset: UInt64?

    init(relativePath: String, maximumBytes: Int = 1_048_576, offset: UInt64? = nil) {
        self.relativePath = relativePath
        self.maximumBytes = maximumBytes
        self.offset = offset
    }
}

struct DroneWriteFileOperation: Codable, Equatable, Sendable {
    var relativePath: String
    var data: Data

    init(relativePath: String, data: Data) {
        self.relativePath = relativePath
        self.data = data
    }
}

struct DroneConditionalEditOperation: Codable, Equatable, Sendable {
    var relativePath: String
    var expectedSHA256: String?
    var oldData: Data
    var newData: Data
    var maximumBytes: Int

    init(
        relativePath: String,
        expectedSHA256: String? = nil,
        oldData: Data,
        newData: Data,
        maximumBytes: Int = 1_048_576
    ) {
        self.relativePath = relativePath
        self.expectedSHA256 = expectedSHA256
        self.oldData = oldData
        self.newData = newData
        self.maximumBytes = maximumBytes
    }
}

struct DroneListDirectoryOperation: Codable, Equatable, Sendable {
    var relativePath: String = "."
    var maximumEntries: Int = 1_024

    init(relativePath: String = ".", maximumEntries: Int = 1_024) {
        self.relativePath = relativePath
        self.maximumEntries = maximumEntries
    }
}

struct DroneGitStatusOperation: Codable, Equatable, Sendable {
    var relativeDirectory: String = "."
    var timeoutMilliseconds: Int = 30_000
    var outputLimit: Int = 1_048_576

    init(
        relativeDirectory: String = ".",
        timeoutMilliseconds: Int = 30_000,
        outputLimit: Int = 1_048_576
    ) {
        self.relativeDirectory = relativeDirectory
        self.timeoutMilliseconds = timeoutMilliseconds
        self.outputLimit = outputLimit
    }
}

struct DroneGitDiffOperation: Codable, Equatable, Sendable {
    var relativeDirectory: String = "."
    var relativePath: String?
    var relativePaths: [String] = []
    var contextLines: Int = 3
    var timeoutMilliseconds: Int = 30_000
    var outputLimit: Int = DroneLimits.maxToolOperationBytes

    var effectiveRelativePaths: [String] {
        if !relativePaths.isEmpty { return relativePaths }
        if let relativePath { return [relativePath] }
        return []
    }

    init(
        relativeDirectory: String = ".",
        relativePath: String? = nil,
        relativePaths: [String] = [],
        contextLines: Int = 3,
        timeoutMilliseconds: Int = 30_000,
        outputLimit: Int = DroneLimits.maxToolOperationBytes
    ) {
        self.relativeDirectory = relativeDirectory
        self.relativePath = relativePath
        self.relativePaths = relativePaths
        self.contextLines = contextLines
        self.timeoutMilliseconds = timeoutMilliseconds
        self.outputLimit = outputLimit
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relativeDirectory = try container.decodeIfPresent(String.self, forKey: .relativeDirectory) ?? "."
        relativePath = try container.decodeIfPresent(String.self, forKey: .relativePath)
        relativePaths = try container.decodeIfPresent([String].self, forKey: .relativePaths) ?? []
        contextLines = try container.decodeIfPresent(Int.self, forKey: .contextLines) ?? 3
        timeoutMilliseconds = try container.decodeIfPresent(Int.self, forKey: .timeoutMilliseconds) ?? 30_000
        outputLimit = try container.decodeIfPresent(Int.self, forKey: .outputLimit)
            ?? DroneLimits.maxToolOperationBytes
    }
}

enum DroneJobOperation: Codable, Equatable, Sendable {
    case process(DroneProcessOperation)
    case readFile(DroneReadFileOperation)
    case writeFile(DroneWriteFileOperation)
    case conditionalEdit(DroneConditionalEditOperation)
    case listDirectory(DroneListDirectoryOperation)
    case gitStatus(DroneGitStatusOperation)
    case gitDiff(DroneGitDiffOperation)
}

struct DroneJobToolCorrelation: Codable, Equatable, Sendable {
    var requestID: UUID
    var idempotencyKey: String
    var droneID: UUID
    var leaseJobID: DroneJobID? = nil
}

struct DroneJobRequest: Codable, Equatable, Sendable {
    var workspaceID: UUID
    var operation: DroneJobOperation
    var environment: [String: String] = [:]
    var toolCorrelation: DroneJobToolCorrelation?
    var workspaceKey: String?
    /// Secret reference names (`[envVarName: secretRefName]`) only — never plaintext values.
    var environmentReferences: [String: String]?
    var harvest: DroneHarvestSpec?

    init(
        workspaceID: UUID,
        operation: DroneJobOperation,
        environment: [String: String] = [:],
        toolCorrelation: DroneJobToolCorrelation? = nil,
        workspaceKey: String? = nil,
        environmentReferences: [String: String]? = nil,
        harvest: DroneHarvestSpec? = nil
    ) {
        self.workspaceID = workspaceID
        self.operation = operation
        self.environment = environment
        self.toolCorrelation = toolCorrelation
        self.workspaceKey = workspaceKey
        self.environmentReferences = environmentReferences
        self.harvest = harvest
    }

    var effectiveWorkspaceId: String {
        workspaceKey ?? workspaceID.uuidString
    }

    /// Compares semantic request identity for idempotent retries, allowing
    /// `toolCorrelation.requestID` to rotate when a client retries the same
    /// `idempotencyKey` on a new request envelope.
    func isIdempotentlyEquivalent(to other: DroneJobRequest) -> Bool {
        guard workspaceID == other.workspaceID,
              operation == other.operation,
              environment == other.environment,
              workspaceKey == other.workspaceKey,
              environmentReferences == other.environmentReferences,
              harvest == other.harvest
        else { return false }
        switch (toolCorrelation, other.toolCorrelation) {
        case (nil, nil):
            return true
        case (let lhs?, let rhs?):
            return lhs.idempotencyKey == rhs.idempotencyKey && lhs.droneID == rhs.droneID
        default:
            return false
        }
    }
}

/// Compact metadata-only idempotency receipt persisted for `toolEdit` without
/// retaining Base64 file bodies or `.events.bin` sidecars.
struct DroneEditReceipt: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumStoredBytes = 4 * 1_024

    var schemaVersion: Int = Self.currentSchemaVersion
    var controllerID: UUID
    var workspaceID: UUID
    var idempotencyKey: String
    var requestFingerprint: String
    var bytesWritten: Int
    var sha256: String
    var createdAt: TimeInterval
}

struct DroneToolListDirectoryRequest: Codable, Equatable, Sendable {
    let path: String
    let offset: Int
    let limit: Int

    init(path: String = ".", offset: Int = 0, limit: Int = 1_024) {
        self.path = path
        self.offset = offset
        self.limit = limit
    }
}

struct DroneToolListDirectoryResult: Codable, Equatable, Sendable {
    let entries: [DroneDirectoryEntry]
    let truncated: Bool
    let nextOffset: Int?
}

struct DroneJobCreate: Sendable {
    var controllerID: UUID
    var idempotencyKey: String
    var request: DroneJobRequest

    init(controllerID: UUID, idempotencyKey: String, request: DroneJobRequest) {
        self.controllerID = controllerID
        self.idempotencyKey = idempotencyKey
        self.request = request
    }
}

struct DroneDirectoryEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case file
        case directory
        case symbolicLink
        case other
    }

    var name: String
    var kind: Kind
    var size: UInt64?
}

struct DroneProcessResult: Codable, Equatable, Sendable {
    var exitCode: Int32?
    var signal: Int32?
    var standardOutputTruncated: Bool
    var standardErrorTruncated: Bool
    var resourceUsage: DroneProcessResourceUsage?

    init(
        exitCode: Int32?,
        signal: Int32?,
        standardOutputTruncated: Bool,
        standardErrorTruncated: Bool,
        resourceUsage: DroneProcessResourceUsage? = nil
    ) {
        self.exitCode = exitCode
        self.signal = signal
        self.standardOutputTruncated = standardOutputTruncated
        self.standardErrorTruncated = standardErrorTruncated
        self.resourceUsage = resourceUsage
    }
}

struct DroneFileEditResult: Codable, Equatable, Sendable {
    var bytesWritten: Int
    var sha256: String
}

enum DroneJobResult: Codable, Equatable, Sendable {
    case process(DroneProcessResult)
    case file(Data)
    case bytesWritten(Int)
    case fileEdit(DroneFileEditResult)
    case directory([DroneDirectoryEntry])
}

enum DroneJobFailureCode: String, Codable, Sendable {
    case launchFailed
    case nonZeroExit
    case deadlineExceeded
    case operationFailed
    case workerRestarted
    case persistenceFailed
    case secretResolutionFailed
    case harvestFailed
}

struct DroneJobFailure: Codable, Equatable, Sendable {
    var code: DroneJobFailureCode
    var message: String
}

struct DroneJobOutput: Codable, Equatable, Sendable {
    var stream: DroneJobStream
    var data: Data
}

enum DroneJobNotice: String, Codable, Sendable {
    case outputTruncated
    case recoveredAfterRestart
    /// The job's process group could not be confirmed gone when it was
    /// recorded finished; the worker reports unhealthy storage (#441).
    case processGroupUnverified
}

enum DroneJobEventPayload: Codable, Equatable, Sendable {
    case state(DroneJobState)
    case output(DroneJobOutput)
    case truncated(DroneJobStream)
    case notice(DroneJobNotice)
}

struct DroneJobEvent: Codable, Equatable, Sendable {
    var sequence: UInt64
    var timestamp: TimeInterval
    var payload: DroneJobEventPayload
}

struct DroneJobSnapshot: Equatable, Sendable {
    var id: DroneJobID
    var controllerID: UUID
    var idempotencyKey: String
    var request: DroneJobRequest
    var state: DroneJobState
    var createdAt: TimeInterval
    var updatedAt: TimeInterval
    var result: DroneJobResult?
    var failure: DroneJobFailure?
    var latestSequence: UInt64
    var earliestRetainedSequence: UInt64
    var droppedEventCount: UInt64
    var cancellationRequested: Bool
    var harvestArtifact: DroneHarvestArtifact?
    var resumeHint: DroneJobResumeHint? = nil
}

struct DroneJobEventPage: Equatable, Sendable {
    var events: [DroneJobEvent]
    var latestSequence: UInt64
    var droppedEventCount: UInt64
}

struct DroneJobEngineLimits: Sendable {
    var maximumJobsPerController = DroneLimits.maxIdempotencyEntries
    var maximumConcurrentJobs = DroneLimits.maxConcurrentJobs
    var idempotencyLifetime = DroneLimits.idempotencyLifetime
    var maximumHistoryEvents = 512
    var maximumHistoryOutputBytes = DroneLimits.maxReconnectQueueBytes
    var maximumFileBytes = DroneLimits.maxToolOperationBytes
    var maximumDirectoryEntries = 1_024
    var maximumProcessOutputBytes = DroneLimits.maxToolOperationBytes
    var maximumProcessTimeoutMilliseconds = Int(DroneLimits.maxToolTimeout * 1_000)
    var maximumProcessArguments = DroneLimits.maxToolArguments
    var maximumArgumentBytes = DroneLimits.maxToolArgumentBytes
    var maximumTotalArgumentBytes = DroneLimits.maxToolArgumentsBytes
    var maximumPathBytes = 4 * 1_024
    var maximumDiffPaths = DroneLimits.maxToolDiffPaths
    var maximumDiffContextLines = DroneLimits.maxToolDiffContextLines
    var maximumCancellationGracePeriodMilliseconds = 30_000
    var maximumStoredRecordBytes = 16 * 1_024 * 1_024
    var cancellationGracePeriod: TimeInterval = 0.25
    /// How long a finished job waits for its killed process group to
    /// disappear before it is recorded finished anyway, as unverified.
    var processGroupExitTimeout: TimeInterval = 2

    init() {}
}

enum DroneJobError: Error, Equatable {
    case invalidRequest
    case unauthorized
    case idempotencyConflict
    case resourceLimit
    case jobNotFound
    case outputGap
    case storeCorrupted
    case shuttingDown
    case syncRequired
    case workspaceLocked(retryAfterMs: Int)
    case droneDraining
    case secretResolutionFailed
    case harvestFailed

    var wireErrorBody: DroneErrorBody {
        switch self {
        case .syncRequired:
            DroneErrorBody(code: DroneWireErrorCode.syncRequired, retryable: false)
        case .workspaceLocked(let retryAfterMs):
            DroneErrorBody(
                code: DroneWireErrorCode.workspaceLocked,
                retryable: true,
                retryAfterMs: min(max(0, retryAfterMs), DroneLimits.maxRetryAfterMs)
            )
        case .droneDraining:
            DroneErrorBody(code: DroneWireErrorCode.droneDraining, retryable: false)
        case .secretResolutionFailed:
            DroneErrorBody(code: DroneWireErrorCode.secretResolutionFailed, retryable: false)
        case .harvestFailed:
            DroneErrorBody(code: "harvestFailed", retryable: false)
        case .invalidRequest:
            DroneErrorBody(code: "invalidRequest", retryable: false)
        case .unauthorized:
            DroneErrorBody(code: "unauthorized", retryable: false)
        case .idempotencyConflict:
            DroneErrorBody(code: DroneWireErrorCode.idempotencyConflict, retryable: false)
        case .resourceLimit:
            DroneErrorBody(code: DroneWireErrorCode.resourceLimit, retryable: false)
        case .jobNotFound:
            DroneErrorBody(code: "jobNotFound", retryable: false)
        case .outputGap:
            DroneErrorBody(code: DroneWireErrorCode.outputGap, retryable: false)
        case .storeCorrupted:
            DroneErrorBody(code: "storeCorrupted", retryable: false)
        case .shuttingDown:
            DroneErrorBody(code: "shuttingDown", retryable: false)
        }
    }
}

struct DroneStoredJob: Codable, Equatable {
    /// The record layout this build reads and writes. A record without a version
    /// predates versioning and uses layout 1. Any other version is quarantined.
    static let currentSchemaVersion = 1
    /// Ceiling for the event sequence and dropped-event counters. Records keep
    /// these at or below it, so `+ 1` on either never traps; a decoded record
    /// above it is quarantined rather than trusted (#440).
    static let maximumCounter = UInt64(Int64.max)

    var id: DroneJobID
    var controllerID: UUID
    var idempotencyKey: String
    var request: DroneJobRequest
    var state: DroneJobState
    var createdAt: TimeInterval
    var updatedAt: TimeInterval
    var result: DroneJobResult?
    var failure: DroneJobFailure?
    var latestSequence: UInt64
    var droppedEventCount: UInt64
    var cancellationRequested: Bool
    var events: [DroneJobEvent]
    var schemaVersion: Int? = DroneStoredJob.currentSchemaVersion
    /// Persisted before the leader runs so recovery can kill a group that a
    /// crashed worker left behind. Absent in records written before #441.
    var processGroup: DroneProcessGroupRecord?
    /// Persisted before the leader is spawned. With no `processGroup`, it
    /// means the worker died between the spawn and recording the group, so
    /// nothing identifies a leader that may still exist.
    var launching: Bool?
    /// Set when this job was recorded finished while its process group could
    /// not be confirmed gone, so the controller sees why.
    var processGroupUnverified: Bool?
    var harvestArtifact: DroneHarvestArtifact?
    var resumeHint: DroneJobResumeHint? = nil
    /// Cumulative output counters persisted across retention rollovers and restarts (`tools.v2`).
    var totalOutputEventCount: UInt64?
    var cumulativeStdoutBytes: UInt64?
    var cumulativeStderrBytes: UInt64?
    var droppedStdoutBytes: UInt64?
    var droppedStderrBytes: UInt64?

    var snapshot: DroneJobSnapshot {
        snapshot(earliestRetainedSequence: events.first?.sequence ?? latestSequence + 1)
    }

    func snapshot(earliestRetainedSequence: UInt64) -> DroneJobSnapshot {
        DroneJobSnapshot(
            id: id,
            controllerID: controllerID,
            idempotencyKey: idempotencyKey,
            request: request,
            state: state,
            createdAt: createdAt,
            updatedAt: updatedAt,
            result: result,
            failure: failure,
            latestSequence: latestSequence,
            earliestRetainedSequence: earliestRetainedSequence,
            droppedEventCount: droppedEventCount,
            cancellationRequested: cancellationRequested,
            harvestArtifact: harvestArtifact, resumeHint: resumeHint
        )
    }

    /// Decoded counters and history are untrusted. A record whose counters
    /// exceed `maximumCounter`, whose timestamps are not finite, or whose
    /// events are out of order or ahead of `latestSequence` is not loaded.
    var hasConsistentHistory: Bool {
        guard latestSequence <= Self.maximumCounter,
              droppedEventCount <= Self.maximumCounter,
              createdAt.isFinite, updatedAt.isFinite
        else { return false }
        var previous: UInt64 = 0
        for event in events {
            guard event.sequence > previous, event.sequence <= latestSequence else { return false }
            previous = event.sequence
        }
        return true
    }
}

/// Worker-owned evidence that a job's process group could not be confirmed
/// gone (#441). Stored apart from the controller's job record, under
/// `unverified-groups/`, and holding nothing a controller supplied or can read.
struct DroneUnverifiedProcessGroup: Codable, Equatable {
    static let maximumStoredBytes = 4 * 1_024

    var jobID: DroneJobID
    var processGroup: DroneProcessGroupRecord?
    var launching: Bool
    var recordedAt: TimeInterval
}

/// Binary sidecar frame encoder/decoder supporting v2 CRC32C event + `#441`
/// launch/processGroup/cancellation barrier frames, v1 FNV-1a recovery
/// compatibility, O(1) replay head indexing, and trailing partial byte tolerance.
enum DroneJobSidecarCodec {
    static let frameHeaderBytes = 24
    static let frameFooterBytes = 6
    static let versionV1: UInt8 = 1
    static let versionV2: UInt8 = 2
    static let barrierKindLaunching: UInt8 = 7
    static let barrierKindProcessGroup: UInt8 = 8
    static let barrierKindCancellationRequested: UInt8 = 9

    private static let states: [DroneJobState] = [.accepted, .running, .completed, .failed, .cancelled]
    private static let notices: [DroneJobNotice] = [
        .outputTruncated, .recoveredAfterRestart, .processGroupUnverified,
    ]
    private static let crc32cTable: [UInt32] = (0 ..< 256).map { index -> UInt32 in
        var crc = UInt32(index)
        for _ in 0 ..< 8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x82F6_3B78 : (crc >> 1)
        }
        return crc
    }

    static func crc32c(_ base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for index in 0 ..< count {
            crc = (crc >> 8) ^ crc32cTable[Int((crc ^ UInt32(base[index])) & 0xFF)]
        }
        return ~crc
    }

    static func fnv1a32(_ base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var hash: UInt32 = 0x811C_9DC5
        for index in 0 ..< count {
            hash ^= UInt32(base[index])
            hash = hash &* 0x0100_0193
        }
        return hash
    }

    static func encodeEvent(_ event: DroneJobEvent, version: UInt8 = versionV2) -> Data {
        let kindByte: UInt8
        let payloadData: Data
        var singleByte: UInt8 = 0
        var usesSingleByte = false
        switch event.payload {
        case .state(let state):
            kindByte = 1; usesSingleByte = true
            singleByte = UInt8((states.firstIndex(of: state) ?? 0) + 1); payloadData = Data()
        case .output(let output):
            kindByte = output.stream == .standardOutput ? 2 : 3; payloadData = output.data
        case .truncated(let stream):
            kindByte = stream == .standardOutput ? 4 : 5; payloadData = Data()
        case .notice(let notice):
            kindByte = 6; usesSingleByte = true
            singleByte = UInt8((notices.firstIndex(of: notice) ?? 0) + 1); payloadData = Data()
        }
        let payloadLength = usesSingleByte ? 1 : payloadData.count
        return buildFrame(
            version: version, kindByte: kindByte, sequence: event.sequence,
            timestamp: event.timestamp, payloadLength: payloadLength
        ) { dst, rawBase in
            if usesSingleByte {
                dst[24] = singleByte
            } else if payloadLength > 0 {
                payloadData.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress { memcpy(rawBase.advanced(by: 24), srcBase, payloadLength) }
                }
            }
        }
    }

    struct ScannedFrame: Equatable, Sendable {
        let sequence: UInt64
        let fileOffset: Int64
        let frameLength: UInt32
        let outputStream: DroneJobStream?
        let outputByteCount: UInt32
    }

    static func decodeSingleFrame(_ data: Data, maxPayloadBytes: Int) -> DroneJobEvent? {
        guard data.count >= frameHeaderBytes + frameFooterBytes else { return nil }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let basePtr = bytes.baseAddress else { return nil }
            let version = bytes[2]
            guard bytes[0] == 0x44, bytes[1] == 0x4A,
                  version == versionV1 || version == versionV2
            else { return nil }
            let kindByte = bytes[3]
            guard kindByte < barrierKindLaunching else { return nil }
            let sequence = readBE64(bytes, at: 4)
            let timestamp = TimeInterval(bitPattern: readBE64(bytes, at: 12))
            let payloadLength = Int(readBE32(bytes, at: 20))
            let frameLength = frameHeaderBytes + payloadLength + frameFooterBytes
            guard payloadLength <= maxPayloadBytes, data.count == frameLength else { return nil }
            let bodyLength = frameHeaderBytes + payloadLength
            let expectedChecksum = readBE32(bytes, at: bodyLength)
            let actualChecksum = version == versionV1
                ? fnv1a32(basePtr, count: bodyLength)
                : crc32c(basePtr, count: bodyLength)
            guard bytes[bodyLength + 4] == 0x0A, bytes[bodyLength + 5] == 0x45,
                  actualChecksum == expectedChecksum,
                  sequence <= DroneStoredJob.maximumCounter, timestamp.isFinite,
                  let payload = decodePayload(
                      kindByte: kindByte,
                      bytes: bytes,
                      start: frameHeaderBytes,
                      length: payloadLength
                  )
            else { return nil }
            return DroneJobEvent(sequence: sequence, timestamp: timestamp, payload: payload)
        }
    }

    static func scanSidecarFrames(data: Data, maxPayloadBytes: Int) -> [ScannedFrame]? {
        var scanned: [ScannedFrame] = []
        var lastSequence: UInt64 = 0
        let totalLength = data.count
        let ok: Bool = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let basePtr = bytes.baseAddress else { return totalLength == 0 }
            var offset = 0
            while offset < totalLength {
                let remaining = totalLength - offset
                if remaining < frameHeaderBytes + frameFooterBytes { break }
                let version = bytes[offset + 2]
                guard bytes[offset] == 0x44, bytes[offset + 1] == 0x4A,
                      version == versionV1 || version == versionV2
                else { return false }
                let kindByte = bytes[offset + 3]
                let sequence = readBE64(bytes, at: offset + 4)
                let timestamp = TimeInterval(bitPattern: readBE64(bytes, at: offset + 12))
                let payloadLength = Int(readBE32(bytes, at: offset + 20))
                let frameLength = frameHeaderBytes + payloadLength + frameFooterBytes
                guard payloadLength <= maxPayloadBytes else { return false }
                if remaining < frameLength { break }
                let bodyLength = frameHeaderBytes + payloadLength
                let bodyEnd = offset + bodyLength
                let expectedChecksum = readBE32(bytes, at: bodyEnd)
                let actualChecksum = version == versionV1
                    ? fnv1a32(basePtr.advanced(by: offset), count: bodyLength)
                    : crc32c(basePtr.advanced(by: offset), count: bodyLength)
                guard bytes[bodyEnd + 4] == 0x0A, bytes[bodyEnd + 5] == 0x45,
                      actualChecksum == expectedChecksum,
                      sequence <= DroneStoredJob.maximumCounter, timestamp.isFinite
                else { return false }
                let frameOffset = Int64(offset)
                offset += frameLength
                if kindByte >= barrierKindLaunching { continue }
                guard sequence > lastSequence else { return false }
                lastSequence = sequence
                let stream: DroneJobStream? = if kindByte == 2 {
                    .standardOutput
                } else if kindByte == 3 {
                    .standardError
                } else {
                    nil
                }
                scanned.append(ScannedFrame(
                    sequence: sequence,
                    fileOffset: frameOffset,
                    frameLength: UInt32(frameLength),
                    outputStream: stream,
                    outputByteCount: stream != nil ? UInt32(payloadLength) : 0
                ))
            }
            return true
        }
        return ok ? scanned : nil
    }

    static func encodeBarrier(kind: UInt8, timestamp: TimeInterval) -> Data {
        buildFrame(version: versionV2, kindByte: kind, sequence: 0, timestamp: timestamp, payloadLength: 0) { _, _ in }
    }

    static func encodeProcessGroupBarrier(_ group: DroneProcessGroupRecord, timestamp: TimeInterval) -> Data {
        buildFrame(
            version: versionV2, kindByte: barrierKindProcessGroup, sequence: 0,
            timestamp: timestamp, payloadLength: 20
        ) { dst, _ in
            writeBE32(UInt32(bitPattern: group.groupID), to: dst, at: 24)
            writeBE64(group.leaderStartSeconds, to: dst, at: 28)
            writeBE64(group.leaderStartMicroseconds, to: dst, at: 36)
        }
    }

    static func replay(
        data: Data, onto baseJob: DroneStoredJob, limits: DroneJobEngineLimits
    ) -> (job: DroneStoredJob, replayedAny: Bool, corrupt: Bool) {
        var job = baseJob
        var outputBytes = job.events.reduce(0) { acc, event in
            if case .output(let output) = event.payload { return acc + output.data.count }
            return acc
        }
        var eventsHead = 0
        var replayedAny = false
        var lastSidecarSequence: UInt64 = 0
        let totalLength = data.count
        let parsedOK: Bool = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let basePtr = bytes.baseAddress else { return totalLength == 0 }
            var offset = 0
            while offset < totalLength {
                let remaining = totalLength - offset
                if remaining < frameHeaderBytes + frameFooterBytes { break }
                let version = bytes[offset + 2]
                guard bytes[offset] == 0x44, bytes[offset + 1] == 0x4A,
                      version == versionV1 || version == versionV2
                else { return false }
                let kindByte = bytes[offset + 3]
                let sequence = readBE64(bytes, at: offset + 4)
                let timestamp = TimeInterval(bitPattern: readBE64(bytes, at: offset + 12))
                let payloadLength = Int(readBE32(bytes, at: offset + 20))
                let frameLength = frameHeaderBytes + payloadLength + frameFooterBytes
                guard payloadLength <= limits.maximumStoredRecordBytes else { return false }
                if remaining < frameLength { break }
                let bodyLength = frameHeaderBytes + payloadLength
                let bodyEnd = offset + bodyLength
                let expectedChecksum = readBE32(bytes, at: bodyEnd)
                let actualChecksum = version == versionV1
                    ? fnv1a32(basePtr.advanced(by: offset), count: bodyLength)
                    : crc32c(basePtr.advanced(by: offset), count: bodyLength)
                guard bytes[bodyEnd + 4] == 0x0A, bytes[bodyEnd + 5] == 0x45,
                      actualChecksum == expectedChecksum,
                      sequence <= DroneStoredJob.maximumCounter, timestamp.isFinite
                else { return false }
                let payloadStart = offset + frameHeaderBytes
                offset += frameLength

                if kindByte >= barrierKindLaunching {
                    guard version == versionV2,
                          applyBarrier(kindByte: kindByte, bytes: bytes, start: payloadStart,
                                       length: payloadLength, timestamp: timestamp, to: &job)
                    else { return false }
                    if !job.state.isTerminal { replayedAny = true }
                    continue
                }

                guard sequence > lastSidecarSequence else { return false }
                lastSidecarSequence = sequence
                guard let payload = decodePayload(kindByte: kindByte, bytes: bytes, start: payloadStart, length: payloadLength)
                else { return false }
                if sequence <= job.latestSequence { continue }
                guard !job.state.isTerminal else { return false }
                job.latestSequence = sequence
                job.events.append(DroneJobEvent(sequence: sequence, timestamp: timestamp, payload: payload))
                if timestamp > job.updatedAt { job.updatedAt = timestamp }
                switch payload {
                case .state(let nextState):
                    if nextState == .running && job.state == .accepted { job.state = .running }
                case .output(let output): outputBytes += output.data.count
                case .truncated, .notice: break
                }
                while (job.events.count - eventsHead) > 1,
                      (job.events.count - eventsHead) > limits.maximumHistoryEvents
                        || outputBytes > limits.maximumHistoryOutputBytes {
                    let removed = job.events[eventsHead]
                    eventsHead += 1
                    if case .output(let output) = removed.payload { outputBytes -= output.data.count }
                    if job.droppedEventCount < DroneStoredJob.maximumCounter { job.droppedEventCount += 1 }
                }
                replayedAny = true
            }
            return true
        }
        if eventsHead > 0 { job.events.removeFirst(eventsHead) }
        return (job, replayedAny, !parsedOK)
    }

    private static func buildFrame(
        version: UInt8, kindByte: UInt8, sequence: UInt64, timestamp: TimeInterval, payloadLength: Int,
        writePayload: (UnsafeMutableBufferPointer<UInt8>, UnsafeMutableRawPointer) -> Void
    ) -> Data {
        var frame = Data(count: frameHeaderBytes + payloadLength + frameFooterBytes)
        frame.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            dst[0] = 0x44; dst[1] = 0x4A; dst[2] = version; dst[3] = kindByte
            writeBE64(sequence, to: dst, at: 4)
            writeBE64(timestamp.bitPattern, to: dst, at: 12)
            writeBE32(UInt32(payloadLength), to: dst, at: 20)
            if let rawBase = raw.baseAddress { writePayload(dst, rawBase) }
            let bodyEnd = frameHeaderBytes + payloadLength
            let checksum: UInt32 = if let base = dst.baseAddress {
                version == versionV1 ? fnv1a32(base, count: bodyEnd) : crc32c(base, count: bodyEnd)
            } else { 0 }
            writeBE32(checksum, to: dst, at: bodyEnd)
            dst[bodyEnd + 4] = 0x0A
            dst[bodyEnd + 5] = 0x45
        }
        return frame
    }

    private static func applyBarrier(
        kindByte: UInt8, bytes: UnsafeBufferPointer<UInt8>, start: Int, length: Int,
        timestamp: TimeInterval, to job: inout DroneStoredJob
    ) -> Bool {
        switch kindByte {
        case barrierKindLaunching:
            guard length == 0 else { return false }
            if !job.state.isTerminal { job.launching = true; if timestamp > job.updatedAt { job.updatedAt = timestamp } }
            return true
        case barrierKindProcessGroup:
            guard length == 20 else { return false }
            let group = DroneProcessGroupRecord(
                groupID: Int32(bitPattern: readBE32(bytes, at: start)),
                leaderStartSeconds: readBE64(bytes, at: start + 4),
                leaderStartMicroseconds: readBE64(bytes, at: start + 12)
            )
            if !job.state.isTerminal { job.processGroup = group; if timestamp > job.updatedAt { job.updatedAt = timestamp } }
            return true
        case barrierKindCancellationRequested:
            guard length == 0 else { return false }
            if !job.state.isTerminal { job.cancellationRequested = true; if timestamp > job.updatedAt { job.updatedAt = timestamp } }
            return true
        default: return false
        }
    }

    private static func decodePayload(
        kindByte: UInt8, bytes: UnsafeBufferPointer<UInt8>, start: Int, length: Int
    ) -> DroneJobEventPayload? {
        switch kindByte {
        case 1:
            guard length == 1 else { return nil }
            let index = Int(bytes[start]) - 1
            return (0 ..< states.count).contains(index) ? .state(states[index]) : nil
        case 2, 3:
            guard length > 0, length <= DroneLimits.maxOutputChunkBytes, let base = bytes.baseAddress else { return nil }
            let stream: DroneJobStream = kindByte == 2 ? .standardOutput : .standardError
            return .output(DroneJobOutput(stream: stream, data: Data(bytes: base.advanced(by: start), count: length)))
        case 4: return length == 0 ? .truncated(.standardOutput) : nil
        case 5: return length == 0 ? .truncated(.standardError) : nil
        case 6:
            guard length == 1 else { return nil }
            let index = Int(bytes[start]) - 1
            return (0 ..< notices.count).contains(index) ? .notice(notices[index]) : nil
        default: return nil
        }
    }

    private static func writeBE32(_ value: UInt32, to dst: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        dst[offset] = UInt8((value >> 24) & 0xFF)
        dst[offset + 1] = UInt8((value >> 16) & 0xFF)
        dst[offset + 2] = UInt8((value >> 8) & 0xFF)
        dst[offset + 3] = UInt8(value & 0xFF)
    }

    private static func writeBE64(_ value: UInt64, to dst: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        writeBE32(UInt32((value >> 32) & 0xFFFF_FFFF), to: dst, at: offset)
        writeBE32(UInt32(value & 0xFFFF_FFFF), to: dst, at: offset + 4)
    }

    private static func readBE32(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func readBE64(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt64 {
        (UInt64(readBE32(bytes, at: offset)) << 32) | UInt64(readBE32(bytes, at: offset + 4))
    }
}
