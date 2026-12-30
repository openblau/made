import Foundation

enum DroneProtocol {
    static let heartbeatIntervalSeconds: TimeInterval = 10
    static let heartbeatTimeoutSeconds: TimeInterval = 30
    static let terminalV1Capability = "terminal.v1"
    static let terminalV2Capability = "terminal.v2"
    static let terminalAttachSnapshotCapability = "terminal.attach-snapshot.v1"
    static let terminalCompressionCapability = "terminal.compress.v1"
    static let fleetCapability = "fleet.v1"
    static let eventsCapability = "events.v1"
    static let rekeyCapability = "rekey.v1"
    static let muxCapability = "mux.v1"
    static let sessionResumeCapability = "sessionResume.v1"
    static let keepaliveCapability = "keepalive.v1"
    static let leasesCapability = "leases.v1"
    static let agentCapability = "agent.v1"
    /// Programs with plain stdin and stdout; see `DroneCreateBody.pipe`.
    static let pipeCapability = "pipe.v1"
    /// Takes a pipe's input in larger pieces, many at once and in any order.
    static let pipeWindowCapability = "pipe.v2"
    static let pipeHalfCloseCapability = "pipe.v3"
    static let syncCleanCapability = "toolSync.clean.v1"
    static let syncLZFSECapability = "toolSync.lzfse.v1"
    static let transferCapability = "transfer.v1"
    static let transferV2Capability = "transfer.v2"
    static let flowV2Capability = "flow.v2"
    static let syncWindowCapability = "toolSync.window.v1"
    static let execV1Capability = "exec.v1"
    static let displayV1Capability = "display.v1"
    static let harnessCapabilityPrefix = "harness:"
    static let toolsV1Capability = "tools.v1"
    static let toolsV2Capability = "tools.v2"
    static let supportedCapabilities: [String] = [
        "terminal.v1",
        "terminal.v2",
        terminalCompressionCapability,
        terminalAttachSnapshotCapability,
        "status.v1",
        "softClose.v1",
        "programResume.v1",
        toolsV1Capability,
        toolsV2Capability,
        "binary.v1",
        "fleet.v1",
        "leases.v1",
        keepaliveCapability,
        sessionResumeCapability,
        muxCapability,
        rekeyCapability,
        "pqc.v1",
        eventsCapability, "ports.v1", "portForward.v1",
        "flow.v1",
        flowV2Capability,
        "binary.v2",
        "pipe.v1",
        "pipe.v2",
        pipeHalfCloseCapability,
        syncWindowCapability, syncLZFSECapability, syncCleanCapability,
        transferCapability, transferV2Capability, execV1Capability,
    ] + {
        var extra: [String] = []
        #if os(macOS)
        extra.append(displayV1Capability)
        #endif
        if #available(macOS 26, iOS 26, watchOS 26, tvOS 26, visionOS 26, *) { extra.append("mlkem768.v1") }
        return extra
    }()
}

enum DroneLimits {
    static let protocolVersion: UInt16 = 1
    static let maxFrameBytes = 1_048_576
    static let maxEnvelopeBytes = maxFrameBytes - 26
    static let maxHandshakeBytes = 16 * 1_024
    static let maxOutputChunkBytes = 64 * 1_024
    static let maxInputBytes = 64 * 1_024
    static let maxPipeInputBytes = 512 * 1_024
    /// Input a pipe holds for a program that has not read it yet.
    static let maxPipeWindowBytes = 8 * 1_024 * 1_024
    static let maxTerminalScrollbackBytes = 8 * 1_024 * 1_024
    static let maxReconnectQueueBytes = 1_048_576
    static let maxReconnectQueueRecords = 256
    static let maxPairedWorkers = 32
    static let maxLiveSessions = 64
    static let maxConcurrentJobs = 32
    static let maxConnectionsPerWorker = 8
    static let maxIdempotencyEntries = 1_024
    static let idempotencyLifetime: TimeInterval = 24 * 60 * 60
    static let heartbeatInterval: TimeInterval = 5
    static let heartbeatTimeout: TimeInterval = 15
    static let machineHeartbeatInterval: TimeInterval = DroneProtocol.heartbeatIntervalSeconds
    static let machineHeartbeatTimeout: TimeInterval = DroneProtocol.heartbeatTimeoutSeconds
    static let handshakeTimeout: TimeInterval = 8
    static let pairingApprovalTimeout: TimeInterval = 120
    static let requestTimeout: TimeInterval = 30
    static let maxEnvironmentEntries = 32
    static let maxEnvironmentNameBytes = 64
    static let maxEnvironmentValueBytes = 4 * 1_024
    static let maxEnvironmentReferences = 16
    static let maxSecretReferenceNameBytes = 128
    static let legacyMaxCapabilities = 32
    static let maxCapabilities = 64
    static let maxCapabilityBytes = 64
    static let maxProtocolVersions = 8
    static let maxTerminalColumns: UInt16 = 500
    static let maxTerminalRows: UInt16 = 200
    static let maxToolReadBytes = 512 * 1_024
    static let maxToolReadOffset: UInt64 = 1_024 * 1_024 * 1_024
    static let maxToolEditBytes = 256 * 1_024
    static let maxToolOperationBytes = 1_048_576
    static let maxToolPathBytes = 512
    static let maxToolExecutableBytes = 128
    static let maxToolArguments = 64
    static let maxToolArgumentBytes = 4 * 1_024
    static let maxToolArgumentsBytes = 64 * 1_024
    static let maxToolTimeout: TimeInterval = 60 * 60
    static let maxToolDiffPaths = 64
    static let maxToolDiffContextLines = 100
    static let maxToolReconnectAttempts = 8
    static let maxWorkspaceIdBytes = 128
    static let maxSyncChunkBytes = 512 * 1_024
    static let maxToolSyncTotalBytes = 256 * 1_024 * 1_024
    static let maxSyncChunks = 2_048
    static let maxRetryAfterMs = 3_600_000
    static let maxHarnessNameBytes = 64
    static let maxCommandTemplateArgs = 64
    static let maxCommandTemplateArgBytes = 4 * 1_024
    static let maxCommandTemplateTotalBytes = 64 * 1_024
    static let maxConcurrentAgentJobs = 4
    static let maxConcurrentAgentJobsCeiling = 16
    static let maxAgentDurationSeconds: TimeInterval = 60 * 60
    static let maxAgentDurationSecondsCeiling: TimeInterval = 4 * 60 * 60
    static let maxAgentMemoryBytes: Int64 = 4 * 1_024 * 1_024 * 1_024
    static let maxAgentMemoryBytesCeiling: Int64 = 64 * 1_024 * 1_024 * 1_024
    static let maxAgentOutputBytes = 16 * 1_024 * 1_024
    static let maxAgentOutputBytesCeiling = 64 * 1_024 * 1_024
    static let maxHarvestPatterns = 64
    static let maxHarvestIncludedPaths = 1_024
    static let maxHarvestArchiveBytes = 64 * 1_024 * 1_024
}

struct DroneHello: Codable, Equatable, Sendable {
    var resumeToken: Data?
    var workerProfile: DroneWorkerProfile?
    static let maxDisplayNameBytes = 80; static let maxMetadataFieldBytes = 128
    var keyExchange: String?
    var pqc: Bool?
    var managedBy: [String]?
    var policyDigest: String?
    let supportedVersions: [UInt16]; let capabilities: [String]; let selectedVersion: UInt16?
    var displayName: String?; let hostName: String?; let hardwareModel: String?; let processor: String?

    init(
        supportedVersions: [UInt16] = [DroneLimits.protocolVersion], capabilities: [String] = ["terminal.v1"],
        selectedVersion: UInt16? = nil, displayName: String? = nil, hostName: String? = nil,
        hardwareModel: String? = nil, processor: String? = nil, workerProfile: DroneWorkerProfile? = nil
    ) {
        self.workerProfile = workerProfile
        self.supportedVersions = supportedVersions; self.capabilities = capabilities
        self.selectedVersion = selectedVersion; self.displayName = displayName
        self.hostName = hostName; self.hardwareModel = hardwareModel; self.processor = processor
    }

    func validate() throws {
        guard keyExchange.map({ Self.isValidMetadataField($0, maxBytes: 96) }) ?? true,
              managedBy.map({ $0.count <= 4 && $0.allSatisfy { Self.isValidMetadataField($0, maxBytes: 256) } }) ?? true,
              policyDigest.map({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true
        else { throw DroneProtocolError.malformedMessage }
        try workerProfile?.validate()
        guard resumeToken.map({ $0.count == 32 && capabilities.contains(DroneProtocol.sessionResumeCapability) }) ?? true,
              !supportedVersions.isEmpty, supportedVersions.count <= DroneLimits.maxProtocolVersions,
              Set(supportedVersions).count == supportedVersions.count,
              capabilities.count <= DroneLimits.maxCapabilities, Set(capabilities).count == capabilities.count,
              capabilities.allSatisfy({ !$0.isEmpty && $0.utf8.count <= DroneLimits.maxCapabilityBytes }),
              displayName.map({ Self.isValidMetadataField($0, maxBytes: Self.maxDisplayNameBytes) }) ?? true,
              [hostName, hardwareModel, processor].compactMap({ $0 }).allSatisfy({
                  Self.isValidMetadataField($0, maxBytes: Self.maxMetadataFieldBytes)
              })
        else { throw DroneProtocolError.malformedMessage }
        if let selectedVersion, !supportedVersions.contains(selectedVersion) {
            throw DroneProtocolError.negotiationFailed
        }
    }

    private static func isValidMetadataField(_ value: String, maxBytes: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maxBytes
            && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    func response() throws -> DroneHello {
        try validate()
        guard selectedVersion == nil, supportedVersions.contains(DroneLimits.protocolVersion) else {
            throw DroneProtocolError.negotiationFailed
        }
        return DroneHello(
            supportedVersions: [DroneLimits.protocolVersion],
            capabilities: capabilities.filter { DroneProtocol.supportedCapabilities.contains($0) },
            selectedVersion: DroneLimits.protocolVersion
        )
    }
}

struct DroneOutputBody: Codable, Equatable, Sendable {
    let sequence: UInt64
    let offset: UInt64
    let data: Data
    let isFinal: Bool
}

struct DroneErrorBody: Codable, Equatable, Sendable {
    let code: String
    let retryable: Bool
    let retryAfterMs: Int?

    private enum CodingKeys: String, CodingKey {
        case code, retryable
        case retryAfterMs = "retry_after_ms"
    }

    init(code: String, retryable: Bool, retryAfterMs: Int? = nil) {
        self.code = code
        self.retryable = retryable
        self.retryAfterMs = retryAfterMs
    }
}

enum DroneMessageKind: String, Codable, Sendable {
    case create
    case created
    case attach
    case attached
    case input
    case resize
    case output
    case detach
    case detached
    case close
    case closed
    case undoClose, undoClosed
    case cancel
    case cancelled
    case reconnect
    case reconnected
    case acknowledge
    case resync
    case fastCommand
    case activity
    case ports, portsResult, portForwardOpen, portForwardReady, clientUrlOpen
    case activityReport
    case terminalStatus
    case resumeRecords, resumeRecordsResult
    case workingDirectory
    case workingDirectoryReport
    case ack
    case heartbeat
    case sessionEnd
    case windowUpdate
    case eventSubscribe, event
    case transferOpen, transferChunk, transferFinish, transferCancel, transferAck
    case execStart, execStarted, execAttach, execInput, execResize, execOutput, execExited, execCancel, execClose, execProbe, execProbeResult
    case error
    case toolRead
    case toolReadResult
    case toolEdit
    case toolEditResult
    case toolRun
    case toolDiff
    case toolAccepted
    case toolOutput
    case toolCompletion
    case toolCancel
    case toolCancelled
    case toolAttach
    case toolAttached
    case toolSync
    case toolSyncChunkAck
    case toolSyncResult
    case benchmarkProbe
    case benchmarkAck
    case displayResize, displayResizeResult
    case harvestReady
    case requestToolLease
    case toolLeaseGranted
    case revokeLease
    case leaseRevoked
}

enum DroneProtocolError: Error, Equatable {
    case unsupportedVersion
    case malformedMessage
    case messageTooLarge
    case invalidIdentifier
    case invalidState
    case idempotencyConflict
    case resourceLimit
    case unauthorized
    case rejectedRecord
    case disconnected
    case negotiationFailed
}

struct DroneEnvelope: Codable, Equatable, Sendable {
    enum Body: Equatable, Sendable {
        case empty
        case close(DroneCloseBody)
        case create(DroneCreateBody)
        case attach(DroneAttachBody)
        case attached(DroneAttachedBody)
        case input(DroneInputBody)
        case fastCommand(DroneFastCommandBody)
        case resumeRecords(offset: Int)
        case resumeRecordsResult(DroneResumeRecordsPage)
        case programStatus(DroneProgramStatusSnapshot)
        case ports(DronePortList)
        case forwardPort(DroneSessionPort)
        case clientURL(String)
        case activityReport(DroneActivityBody)
        case workingDirectoryReport(DroneWorkingDirectoryBody)
        case resize(DroneResizeBody)
        case output(DroneOutputBody)
        case error(DroneErrorBody)
        case eventSubscribe(DroneEventSubscriptionBody)
        case event(DroneWireEvent)
        case windowUpdate(Int)
        case heartbeat(DroneHeartbeatBody)
        case toolRead(DroneToolReadRequest)
        case toolReadResult(DroneToolReadResult)
        case toolEdit(DroneToolEditRequest)
        case toolEditResult(DroneToolEditResult)
        case toolRun(DroneToolProcessRequest)
        case toolDiff(DroneToolDiffRequest)
        case toolOutput(DroneToolOutputBody)
        case toolCompletion(DroneToolCompletionBody)
        case toolAttach(DroneToolAttachBody)
        case toolAttached(DroneToolAttachedBody)
        case toolCancel(DroneToolCancelBody)
        case toolSync(DroneToolSyncRequest)
        case transfer(DroneFileTransferMessage)
        case exec(DroneExecMessage)
        case toolSyncChunkAck(DroneToolSyncChunkAck)
        case toolSyncResult(DroneToolSyncResult)
        case benchmarkProbe(DroneBenchmarkProbeRequest)
        case benchmarkAck(DroneBenchmarkProbeAck)
        case displayResize(DroneDisplayResizeRequest)
        case displayResizeResult(DroneDisplayResizeResult)
        case harvestReady(DroneHarvestArtifact)
        case requestToolLease(DroneToolLeaseRequestBody)
        case toolLeaseGranted(DroneToolLeaseGrantedBody)
        case revokeLease(DroneToolLeaseRevokeBody)
    }

    let version: UInt16
    let kind: DroneMessageKind
    let requestID: UUID?
    let sessionID: DroneSessionID?
    let lease: DroneToolLease?
    let idempotencyKey: String?
    let body: Body

    init(
        version: UInt16 = DroneLimits.protocolVersion,
        kind: DroneMessageKind,
        requestID: UUID? = nil,
        sessionID: DroneSessionID? = nil,
        lease: DroneToolLease? = nil,
        idempotencyKey: String? = nil,
        body: Body = .empty
    ) {
        self.version = version
        self.kind = kind
        self.requestID = requestID
        self.sessionID = sessionID
        self.lease = lease
        self.idempotencyKey = idempotencyKey
        self.body = body
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case kind
        case requestID
        case sessionID
        case lease
        case idempotencyKey
        case body
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(UInt16.self, forKey: .version)
        kind = try container.decode(DroneMessageKind.self, forKey: .kind)
        requestID = try container.decodeIfPresent(UUID.self, forKey: .requestID)
        sessionID = try container.decodeIfPresent(DroneSessionID.self, forKey: .sessionID)
        lease = try container.decodeIfPresent(DroneToolLease.self, forKey: .lease)
        idempotencyKey = try container.decodeIfPresent(String.self, forKey: .idempotencyKey)
        switch kind {
        case .create: body = .create(try container.decode(DroneCreateBody.self, forKey: .body))
        case .attach, .reconnect, .acknowledge:
            body = .attach(try container.decode(DroneAttachBody.self, forKey: .body))
        case .input: body = .input(try container.decode(DroneInputBody.self, forKey: .body))
        case .fastCommand: body = .fastCommand(try container.decode(DroneFastCommandBody.self, forKey: .body))
        case .resumeRecords: body = .resumeRecords(offset: try container.decode(Int.self, forKey: .body))
        case .resumeRecordsResult: body = .resumeRecordsResult(try container.decode(DroneResumeRecordsPage.self, forKey: .body))
        case .terminalStatus: body = .programStatus(try container.decode(DroneProgramStatusSnapshot.self, forKey: .body))
        case .attached, .reconnected:
            if !container.contains(.body) || (try? container.decode([String: String].self, forKey: .body))?.isEmpty == true {
                body = .empty
            } else {
                let keys = try container.nestedContainer(keyedBy: DroneAttachedBody.CodingKeys.self, forKey: .body)
                body = keys.allKeys.isEmpty ? .programStatus(try container.decode(DroneProgramStatusSnapshot.self, forKey: .body))
                    : .attached(try container.decode(DroneAttachedBody.self, forKey: .body))
            }
        case .clientUrlOpen: body = .clientURL(try container.decode(String.self, forKey: .body))
        case .portForwardOpen: body = .forwardPort(try container.decode(DroneSessionPort.self, forKey: .body))
        case .portsResult: body = .ports(try container.decode(DronePortList.self, forKey: .body))
        case .activityReport: body = .activityReport(try container.decode(DroneActivityBody.self, forKey: .body))
        case .workingDirectoryReport:
            body = .workingDirectoryReport(try container.decode(DroneWorkingDirectoryBody.self, forKey: .body))
        case .resize: body = .resize(try container.decode(DroneResizeBody.self, forKey: .body))
        case .output: body = .output(try container.decode(DroneOutputBody.self, forKey: .body))
        case .error: body = .error(try container.decode(DroneErrorBody.self, forKey: .body))
        case .toolRead: body = .toolRead(try container.decode(DroneToolReadRequest.self, forKey: .body))
        case .toolReadResult: body = .toolReadResult(try container.decode(DroneToolReadResult.self, forKey: .body))
        case .toolEdit: body = .toolEdit(try container.decode(DroneToolEditRequest.self, forKey: .body))
        case .toolEditResult: body = .toolEditResult(try container.decode(DroneToolEditResult.self, forKey: .body))
        case .toolRun: body = .toolRun(try container.decode(DroneToolProcessRequest.self, forKey: .body))
        case .toolDiff: body = .toolDiff(try container.decode(DroneToolDiffRequest.self, forKey: .body))
        case .toolOutput: body = .toolOutput(try container.decode(DroneToolOutputBody.self, forKey: .body))
        case .toolCompletion: body = .toolCompletion(try container.decode(DroneToolCompletionBody.self, forKey: .body))
        case .toolAttach: body = .toolAttach(try container.decode(DroneToolAttachBody.self, forKey: .body))
        case .toolCancel: body = .toolCancel(try container.decode(DroneToolCancelBody.self, forKey: .body))
        case .toolSync: body = .toolSync(try container.decode(DroneToolSyncRequest.self, forKey: .body))
        case .transferOpen, .transferChunk, .transferFinish, .transferCancel, .transferAck: body = .transfer(try container.decode(DroneFileTransferMessage.self, forKey: .body))
        case .execStart, .execStarted, .execAttach, .execInput, .execResize, .execOutput, .execExited, .execCancel, .execClose, .execProbe, .execProbeResult:
            body = .exec(try container.decode(DroneExecMessage.self, forKey: .body))
        case .toolSyncChunkAck:
            body = .toolSyncChunkAck(try container.decode(DroneToolSyncChunkAck.self, forKey: .body))
        case .toolSyncResult: body = .toolSyncResult(try container.decode(DroneToolSyncResult.self, forKey: .body))
        case .benchmarkProbe:
            body = .benchmarkProbe(try container.decode(DroneBenchmarkProbeRequest.self, forKey: .body))
        case .eventSubscribe: body = .eventSubscribe(try container.decode(DroneEventSubscriptionBody.self, forKey: .body))
        case .event: body = .event(try container.decode(DroneWireEvent.self, forKey: .body))
        case .windowUpdate: body = .windowUpdate(try container.decode(Int.self, forKey: .body))
        case .benchmarkAck: body = .benchmarkAck(try container.decode(DroneBenchmarkProbeAck.self, forKey: .body))
        case .displayResize: body = .displayResize(try container.decode(DroneDisplayResizeRequest.self, forKey: .body))
        case .displayResizeResult: body = .displayResizeResult(try container.decode(DroneDisplayResizeResult.self, forKey: .body))
        case .harvestReady: body = .harvestReady(try container.decode(DroneHarvestArtifact.self, forKey: .body))
        case .requestToolLease: body = .requestToolLease(try container.decode(DroneToolLeaseRequestBody.self, forKey: .body))
        case .toolLeaseGranted: body = .toolLeaseGranted(try container.decode(DroneToolLeaseGrantedBody.self, forKey: .body))
        case .revokeLease: body = .revokeLease(try container.decode(DroneToolLeaseRevokeBody.self, forKey: .body))
        case .heartbeat:
            let heartbeatContainer = try container.nestedContainer(keyedBy: DroneHeartbeatBody.CodingKeys.self, forKey: .body)
            body = heartbeatContainer.allKeys.isEmpty ? .empty : .heartbeat(try container.decode(DroneHeartbeatBody.self, forKey: .body))
        case .toolAttached:
            let attached = try container.nestedContainer(keyedBy: DroneToolAttachedBody.CodingKeys.self, forKey: .body)
            body = attached.allKeys.isEmpty ? .empty : .toolAttached(try container.decode(DroneToolAttachedBody.self, forKey: .body))
        case .close:
            let value = try container.decode(DroneCloseBody.self, forKey: .body)
            body = value.undoableForSeconds == nil ? .empty : .close(value)
        case .created, .detached, .closed, .undoClosed, .undoClose, .cancelled,
             .portForwardReady, .detach, .cancel, .resync, .activity, .ports, .workingDirectory,
             .ack, .toolAccepted, .toolCancelled, .leaseRevoked, .sessionEnd:
            _ = try container.decode(DroneEmptyBody.self, forKey: .body)
            body = .empty
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(requestID, forKey: .requestID)
        try container.encodeIfPresent(sessionID, forKey: .sessionID)
        try container.encodeIfPresent(lease, forKey: .lease)
        try container.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
        switch body {
        case .empty: try container.encode(DroneEmptyBody(), forKey: .body)
        case .close(let value): try container.encode(value, forKey: .body)
        case .create(let value): try container.encode(value, forKey: .body)
        case .attach(let value): try container.encode(value, forKey: .body)
        case .attached(let value): try container.encode(value, forKey: .body)
        case .input(let value): try container.encode(value, forKey: .body)
        case .fastCommand(let value): try container.encode(value, forKey: .body)
        case .resumeRecords(let offset): try container.encode(offset, forKey: .body)
        case .resumeRecordsResult(let page): try container.encode(page, forKey: .body)
        case .programStatus(let value): try container.encode(value, forKey: .body)
        case .clientURL(let text): try container.encode(text, forKey: .body)
        case .forwardPort(let listener): try container.encode(listener, forKey: .body)
        case .ports(let list): try container.encode(list, forKey: .body)
        case .activityReport(let value): try container.encode(value, forKey: .body)
        case .workingDirectoryReport(let value): try container.encode(value, forKey: .body)
        case .resize(let value): try container.encode(value, forKey: .body)
        case .output(let value): try container.encode(value, forKey: .body)
        case .error(let value): try container.encode(value, forKey: .body)
        case .heartbeat(let value): try container.encode(value, forKey: .body)
        case .toolRead(let value): try container.encode(value, forKey: .body)
        case .toolReadResult(let value): try container.encode(value, forKey: .body)
        case .toolEdit(let value): try container.encode(value, forKey: .body)
        case .toolEditResult(let value): try container.encode(value, forKey: .body)
        case .toolRun(let value): try container.encode(value, forKey: .body)
        case .toolDiff(let value): try container.encode(value, forKey: .body)
        case .toolOutput(let value): try container.encode(value, forKey: .body)
        case .toolCompletion(let value): try container.encode(value, forKey: .body)
        case .toolAttach(let value): try container.encode(value, forKey: .body)
        case .toolAttached(let value): try container.encode(value, forKey: .body)
        case .toolCancel(let value): try container.encode(value, forKey: .body)
        case .toolSync(let value): try container.encode(value, forKey: .body)
        case .transfer(let value): try container.encode(value, forKey: .body)
        case .exec(let value): try container.encode(value, forKey: .body)
        case .toolSyncChunkAck(let value): try container.encode(value, forKey: .body)
        case .toolSyncResult(let value): try container.encode(value, forKey: .body)
        case .benchmarkProbe(let value): try container.encode(value, forKey: .body)
        case .eventSubscribe(let value): try container.encode(value, forKey: .body)
        case .event(let value): try container.encode(value, forKey: .body)
        case .windowUpdate(let bytes): try container.encode(bytes, forKey: .body)
        case .benchmarkAck(let value): try container.encode(value, forKey: .body)
        case .displayResize(let value): try container.encode(value, forKey: .body)
        case .displayResizeResult(let value): try container.encode(value, forKey: .body)
        case .harvestReady(let value): try container.encode(value, forKey: .body)
        case .requestToolLease(let value): try container.encode(value, forKey: .body)
        case .toolLeaseGranted(let value): try container.encode(value, forKey: .body)
        case .revokeLease(let value): try container.encode(value, forKey: .body)
        }
    }

    private func validateHeader() throws {
        guard version == DroneLimits.protocolVersion else {
            throw DroneProtocolError.unsupportedVersion
        }
        guard kind.isTool || lease == nil else { throw DroneProtocolError.malformedMessage }
        if let idempotencyKey, !Self.isValidIdempotencyKey(idempotencyKey) { throw DroneProtocolError.invalidIdentifier }
    }

    func validate() throws {
        try validateHeader()

        switch kind {
        case .transferOpen, .transferChunk, .transferFinish, .transferCancel, .transferAck: try validateFileTransfer()
        case .execStart, .execStarted, .execAttach, .execInput, .execResize, .execOutput, .execExited, .execCancel, .execClose, .execProbe, .execProbeResult:
            try validateExec()
        case .create:
            guard requestID != nil, sessionID == nil,
                  let idempotencyKey, Self.isValidIdempotencyKey(idempotencyKey),
                  case .create(let value) = body
            else { throw DroneProtocolError.malformedMessage }
            try Self.validate(rows: value.rows, columns: value.columns)
            try DroneAuthorization.validateCreateFields(value)
        case .created:
            try validateResponse(sessionRequired: true, idempotencyRequired: true)
            guard case .empty = body else { throw DroneProtocolError.malformedMessage }
        case .attach, .reconnect, .acknowledge:
            try validateRequest(sessionRequired: true)
            guard case .attach = body else { throw DroneProtocolError.malformedMessage }
        case .input:
            try validateRequest(sessionRequired: true)
            guard case .input(let value) = body,
                  value.isFinal != true || value.offset != nil,
                  !value.data.isEmpty || value.isFinal == true,
                  value.data.count <= value.maximumBytes
            else { throw DroneProtocolError.malformedMessage }
        case .fastCommand:
            try validateRequest(sessionRequired: true)
            guard case .fastCommand(let value) = body,
                  !value.command.isEmpty, value.command.utf8.count <= 4 * 1_024,
                  !value.command.utf8.contains(0)
            else { throw DroneProtocolError.malformedMessage }
        case .resize:
            try validateRequest(sessionRequired: true)
            guard case .resize(let value) = body else {
                throw DroneProtocolError.malformedMessage
            }
            try Self.validate(rows: value.rows, columns: value.columns)
        case .output:
            guard requestID == nil, sessionID != nil, idempotencyKey == nil,
                  case .output(let value) = body,
                  value.isValidChunk
            else { throw DroneProtocolError.malformedMessage }
        case .clientUrlOpen, .portForwardOpen, .portsResult, .activityReport, .workingDirectoryReport:
            try validateSessionPortQuery()
        case .close, .detach, .undoClose, .cancel, .resync, .activity, .ports, .workingDirectory:
            try validateRequest(sessionRequired: true)
            try validateTerminalCommandBody()
        case .resumeRecords, .resumeRecordsResult: try validateResumeQuery()
        case .terminalStatus, .attached, .reconnected:
            try validateTerminalSnapshot()
        case .portForwardReady, .detached, .closed, .undoClosed, .cancelled, .ack:
            try validateResponse(sessionRequired: true, idempotencyRequired: false)
            guard case .empty = body, idempotencyKey == nil else {
                throw DroneProtocolError.malformedMessage
            }
        case .sessionEnd:
            guard requestID == nil, sessionID == nil, idempotencyKey == nil, lease == nil, case .empty = body else {
                throw DroneProtocolError.malformedMessage
            }
        case .eventSubscribe, .event: try validateEvent()
        case .windowUpdate:
            guard sessionID == nil, requestID != nil, lease == nil, idempotencyKey == nil,
                  case .windowUpdate(let bytes) = body, (1...DroneLimits.maxEnvelopeBytes).contains(bytes)
            else { throw DroneProtocolError.malformedMessage }
        case .heartbeat:
            guard sessionID == nil, idempotencyKey == nil else {
                throw DroneProtocolError.malformedMessage
            }
            switch body {
            case .empty:
                break
            case .heartbeat(let heartbeat):
                guard requestID == nil else { throw DroneProtocolError.malformedMessage }
                try heartbeat.validate()
            default:
                throw DroneProtocolError.malformedMessage
            }
        case .error:
            guard case .error(let value) = body,
                  !value.code.isEmpty,
                  value.code.utf8.count <= 64,
                  value.code.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
            else { throw DroneProtocolError.malformedMessage }
            if let retryAfterMs = value.retryAfterMs {
                guard (0 ... DroneLimits.maxRetryAfterMs).contains(retryAfterMs) else {
                    throw DroneProtocolError.malformedMessage
                }
            }
        case .benchmarkProbe:
            guard requestID != nil, sessionID == nil, idempotencyKey == nil,
                  case .benchmarkProbe(let value) = body
            else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(benchmarkProbe: value)
        case .benchmarkAck:
            guard requestID != nil, sessionID == nil, idempotencyKey == nil,
                  case .benchmarkAck(let value) = body
            else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(benchmarkAck: value)
        case .displayResize, .displayResizeResult:
            try validateDisplayResize()
        case .harvestReady:
            guard requestID == nil, sessionID != nil, idempotencyKey == nil,
                  case .harvestReady(let value) = body
            else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(harvestArtifact: value)
        case .toolRead, .toolReadResult, .toolEdit, .toolEditResult, .toolRun, .toolDiff,
             .toolAccepted, .toolOutput, .toolCompletion, .toolCancel, .toolCancelled,
             .toolAttach, .toolAttached, .toolSync, .toolSyncChunkAck, .toolSyncResult:
            try validateTool()
        case .requestToolLease, .toolLeaseGranted, .revokeLease, .leaseRevoked:
            try validateLeaseBroker()
        }
    }

    func validateRequest(sessionRequired: Bool) throws {
        guard requestID != nil, idempotencyKey == nil,
              !sessionRequired || sessionID != nil
        else { throw DroneProtocolError.malformedMessage }
    }

    func validateResponse(sessionRequired: Bool, idempotencyRequired: Bool) throws {
        guard requestID != nil,
              !sessionRequired || sessionID != nil,
              !idempotencyRequired || idempotencyKey != nil
        else { throw DroneProtocolError.malformedMessage }
    }

    private func validateTool() throws {
        try validateToolCorrelation()
        switch kind {
        case .toolRead:
            guard case .toolRead(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(read: value)
        case .toolReadResult:
            guard case .toolReadResult(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(readResult: value)
        case .toolEdit:
            guard case .toolEdit(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(edit: value)
        case .toolEditResult:
            guard case .toolEditResult(let value) = body,
                  value.bytesWritten >= 0, value.sha256.count == 64,
                  value.sha256.allSatisfy({ $0.isHexDigit })
            else { throw DroneProtocolError.malformedMessage }
        case .toolRun:
            guard case .toolRun(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(process: value)
        case .toolDiff:
            guard case .toolDiff(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(diff: value)
        case .toolAccepted, .toolCancelled:
            guard case .empty = body else { throw DroneProtocolError.malformedMessage }
        case .toolAttached:
            switch body {
            case .empty: break
            case .toolAttached(let value): try DroneToolValidation.validate(attached: value)
            default: throw DroneProtocolError.malformedMessage
            }
        case .toolOutput:
            guard case .toolOutput(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(output: value)
        case .toolCompletion:
            guard case .toolCompletion(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(completion: value)
        case .toolCancel:
            guard case .toolCancel = body else { throw DroneProtocolError.malformedMessage }
        case .toolAttach:
            guard case .toolAttach = body else { throw DroneProtocolError.malformedMessage }
        case .toolSync:
            guard case .toolSync(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(sync: value)
        case .toolSyncChunkAck:
            guard case .toolSyncChunkAck(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(syncChunkAck: value)
        case .toolSyncResult:
            guard case .toolSyncResult(let value) = body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(syncResult: value)
        default:
            throw DroneProtocolError.malformedMessage
        }
    }

    private func validateToolCorrelation() throws {
        guard requestID != nil, sessionID == nil, lease != nil, idempotencyKey != nil else {
            throw DroneProtocolError.malformedMessage
        }
    }

}

enum DroneProtocolCodec {
    static let binaryFrameMagic: UInt8 = 0x01

    final class LockedCoders: @unchecked Sendable {
        let lock = NSLock()
        let encoder: JSONEncoder
        let decoder = JSONDecoder()

        init() {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            self.encoder = encoder
        }
    }

    private static let coders = LockedCoders()

    static func encode(_ envelope: DroneEnvelope) throws -> Data {
        try envelope.validate()
        let data = try coders.lock.withLock { try coders.encoder.encode(envelope) }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    static func decode(_ data: Data) throws -> DroneEnvelope {
        guard !data.isEmpty else { throw DroneProtocolError.malformedMessage }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        let envelope = try coders.lock.withLock { try coders.decoder.decode(DroneEnvelope.self, from: data) }
        try envelope.validate()
        return envelope
    }

    /// Encodes binary-heavy PTY and tool envelopes into compact framing when
    /// both peers negotiated `"binary.v1"`, falling back to JSON v1 for small
    /// control messages.
    static func encodeNegotiated(
        _ envelope: DroneEnvelope,
        allowBinary: Bool,
        allowControl: Bool = false,
        compressTerminal: Bool = false,
        allowTransferReadBinary: Bool = false,
        coders: LockedCoders = coders
    ) throws -> Data {
        try envelope.validate()
        if allowControl, let binary = try DroneBinaryControl.encode(envelope) { return binary }
        if allowBinary, let binary = try encodeBinaryIfSupported(
            envelope,
            compressTerminal: compressTerminal,
            allowTransferReadBinary: allowTransferReadBinary
        ) {
            guard binary.count <= DroneLimits.maxEnvelopeBytes else {
                throw DroneProtocolError.messageTooLarge
            }
            return binary
        }
        let data = try coders.lock.withLock { try coders.encoder.encode(envelope) }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    static func decodeNegotiated(
        _ data: Data,
        allowBinary: Bool,
        allowControl: Bool = false,
        compressTerminal: Bool = false,
        allowTransferReadBinary: Bool = false,
        coders: LockedCoders = coders
    ) throws -> DroneEnvelope {
        guard !data.isEmpty else { throw DroneProtocolError.malformedMessage }
        guard data.count <= DroneLimits.maxEnvelopeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        if allowControl, data.first == DroneBinaryControl.marker {
            let control = try DroneBinaryControl.decode(data)
            try control.validate()
            return control
        }
        if allowBinary, data[data.startIndex] == binaryFrameMagic {
            let envelope = try decodeBinary(
                data,
                compressTerminal: compressTerminal,
                allowTransferReadBinary: allowTransferReadBinary
            )
            try envelope.validate()
            return envelope
        }
        let envelope = try coders.lock.withLock { try coders.decoder.decode(DroneEnvelope.self, from: data) }
        try envelope.validate()
        return envelope
    }

    static func encodeHello(_ hello: DroneHello) throws -> Data {
        try hello.validate()
        let data = try coders.lock.withLock { try coders.encoder.encode(hello) }
        guard data.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.messageTooLarge
        }
        return data
    }

    static func decodeHello(_ data: Data) throws -> DroneHello {
        guard !data.isEmpty, data.count <= DroneLimits.maxHandshakeBytes else {
            throw DroneProtocolError.malformedMessage
        }
        let hello = try coders.lock.withLock { try coders.decoder.decode(DroneHello.self, from: data) }
        try hello.validate()
        return hello
    }

    enum BinaryKind: UInt8 {
        case output = 1
        case input = 2
        case toolOutput = 3
        case toolReadResult = 4
        case toolEdit = 5
        case toolSync = 6
        case benchmarkProbe = 7
        case transferChunk = 8
        case execOutput = 9
        case execInput = 10
        case transferReadData = 11
    }

    static let leaseBinaryBytes = 88

    private static func encodeBinaryIfSupported(
        _ envelope: DroneEnvelope,
        compressTerminal: Bool,
        allowTransferReadBinary: Bool
    ) throws -> Data? {
        switch (envelope.kind, envelope.body) {
        case (.transferChunk, .transfer(.chunk(let id, let offset, let payload))):
            return encodeFileChunk(envelope, id: id, offset: offset, payload: payload)
        case (.transferAck, .transfer(.readData(let offset, let payload, let eof))) where allowTransferReadBinary:
            return encodeFileReadData(envelope, offset: offset, payload: payload, eof: eof)
        case (.execOutput, .exec(.output(let output))):
            return encodeExecOutput(envelope, output: output, compressTerminal: compressTerminal)
        case (.execInput, .exec(.input(let input))):
            return encodeExecInput(envelope, input: input)
        case (.output, .output(let body)):
            guard let sessionID = envelope.sessionID else { return nil }
            let compressed = compressTerminal ? DroneTerminalCompression.encode(body.data) : nil
            let payload = compressed ?? body.data
            var out = Data(capacity: 36 + payload.count)
            out.append(binaryFrameMagic)
            out.append(BinaryKind.output.rawValue)
            out.append(body.isFinal ? 1 : 0)
            out.append(compressed == nil ? 0 : 1)
            appendUUID(sessionID.rawValue, to: &out)
            appendBE64(body.sequence, to: &out)
            appendBE64(body.offset, to: &out)
            out.append(payload)
            return out

        case (.input, .input(let body)):
            guard let requestID = envelope.requestID, let sessionID = envelope.sessionID else { return nil }
            var out = Data(capacity: (body.offset == nil ? 36 : 44) + body.data.count)
            out.append(binaryFrameMagic)
            out.append(BinaryKind.input.rawValue)
            out.append(body.offset == nil ? 0 : 1)
            out.append(body.isFinal == true ? 1 : 0)
            appendUUID(requestID, to: &out)
            appendUUID(sessionID.rawValue, to: &out)
            if let offset = body.offset { appendBE64(offset, to: &out) }
            out.append(body.data)
            return out

        case (.toolOutput, .toolOutput(let body)):
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey
            else { return nil }
            let keyBytes = Data(key.utf8)
            guard let keyLength = UInt16(exactly: keyBytes.count) else { return nil }
            let streamTag: UInt8 = switch body.stream {
            case .standardOutput: 1
            case .standardError: 2
            case .diff: 3
            }
            var out = Data(capacity: 4 + 16 + leaseBinaryBytes + 16 + 2 + keyBytes.count + body.data.count)
            out.append(binaryFrameMagic)
            out.append(BinaryKind.toolOutput.rawValue)
            out.append(streamTag)
            out.append(body.truncated ? 1 : 0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE64(body.sequence, to: &out)
            appendBE64(body.offset, to: &out)
            appendBE16(keyLength, to: &out)
            out.append(keyBytes)
            out.append(body.data)
            return out

        case (.toolReadResult, .toolReadResult(let body)):
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey
            else { return nil }
            let keyBytes = Data(key.utf8)
            guard let keyLength = UInt16(exactly: keyBytes.count) else { return nil }
            var out = Data(capacity: 4 + 16 + leaseBinaryBytes + 2 + keyBytes.count + body.data.count)
            out.append(binaryFrameMagic)
            out.append(BinaryKind.toolReadResult.rawValue)
            out.append(body.truncated ? 1 : 0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE16(keyLength, to: &out)
            out.append(keyBytes)
            out.append(body.data)
            return out

        case (.toolEdit, .toolEdit(let body)):
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey
            else { return nil }
            let keyBytes = Data(key.utf8)
            let pathBytes = Data(body.path.utf8)
            let shaBytes = body.expectedSHA256.map { Data($0.utf8) }
            guard let keyLength = UInt16(exactly: keyBytes.count),
                  let pathLength = UInt16(exactly: pathBytes.count),
                  let oldLength = UInt32(exactly: body.oldData.count),
                  let newLength = UInt32(exactly: body.newData.count),
                  shaBytes == nil || shaBytes?.count == 64
            else { return nil }
            var out = Data(
                capacity: 4 + 16 + leaseBinaryBytes + 2 + keyBytes.count + 2 + pathBytes.count
                    + (shaBytes?.count ?? 0) + 8 + body.oldData.count + body.newData.count
            )
            out.append(binaryFrameMagic)
            out.append(BinaryKind.toolEdit.rawValue)
            out.append(shaBytes != nil ? 1 : 0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE16(keyLength, to: &out)
            out.append(keyBytes)
            appendBE16(pathLength, to: &out)
            out.append(pathBytes)
            if let shaBytes { out.append(shaBytes) }
            appendBE32(oldLength, to: &out)
            out.append(body.oldData)
            appendBE32(newLength, to: &out)
            out.append(body.newData)
            return out

        case (.toolSync, .toolSync(let body)):
            return encodeBinaryToolSync(envelope, body: body)

        case (.benchmarkProbe, .benchmarkProbe(let body)):
            return encodeBinaryBenchmarkProbe(envelope, body: body)

        default:
            return nil
        }
    }

    private static func decodeBinary(
        _ data: Data,
        compressTerminal: Bool,
        allowTransferReadBinary: Bool
    ) throws -> DroneEnvelope {
        guard data.count >= 4 else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        guard data[base] == binaryFrameMagic,
              let kind = BinaryKind(rawValue: data[base + 1])
        else { throw DroneProtocolError.malformedMessage }
        let b2 = data[base + 2]
        let b3 = data[base + 3]

        switch kind {
        case .output:
            guard data.count >= 36, b2 <= 1, b3 == 0 || (b3 == 1 && compressTerminal) else { throw DroneProtocolError.malformedMessage }
            let payloadCount = data.count - 36
            guard payloadCount <= DroneLimits.maxOutputChunkBytes else {
                throw DroneProtocolError.malformedMessage
            }
            let sessionID = DroneSessionID(rawValue: readUUID(data, at: base + 4))
            let sequence = readBE64(data, at: base + 20)
            let offset = readBE64(data, at: base + 28)
            let bytes = Data(data[(base + 36)...])
            let payload = b3 == 1 ? try DroneTerminalCompression.decode(bytes) : bytes
            return DroneEnvelope(
                kind: .output,
                sessionID: sessionID,
                body: .output(DroneOutputBody(
                    sequence: sequence,
                    offset: offset,
                    data: payload,
                    isFinal: b2 == 1
                ))
            )

        case .input:
            // b2 marks a pipe's input, which carries its offset.
            let headerBytes = b2 == 1 ? 44 : 36
            guard data.count >= headerBytes, b2 <= 1, b3 == 0 || (b2 == 1 && b3 == 1) else { throw DroneProtocolError.malformedMessage }
            let payloadCount = data.count - headerBytes
            guard payloadCount > 0 || b3 == 1, payloadCount <= (b2 == 1 ? DroneLimits.maxPipeInputBytes : DroneLimits.maxInputBytes) else {
                throw DroneProtocolError.malformedMessage
            }
            let requestID = readUUID(data, at: base + 4)
            let sessionID = DroneSessionID(rawValue: readUUID(data, at: base + 20))
            let payload = Data(data[(base + headerBytes)...])
            return DroneEnvelope(
                kind: .input,
                requestID: requestID,
                sessionID: sessionID,
                body: .input(DroneInputBody(data: payload, offset: b2 == 1 ? readBE64(data, at: base + 36) : nil, isFinal: b3 == 1 ? true : nil))
            )

        case .toolOutput:
            guard b3 <= 1 else { throw DroneProtocolError.malformedMessage }
            let stream: DroneToolStream
            switch b2 {
            case 1: stream = .standardOutput
            case 2: stream = .standardError
            case 3: stream = .diff
            default: throw DroneProtocolError.malformedMessage
            }
            let headerEnd = base + 4 + 16 + leaseBinaryBytes + 16 + 2
            guard data.endIndex >= headerEnd else { throw DroneProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let sequence = readBE64(data, at: base + 108)
            let offset = readBE64(data, at: base + 116)
            let keyLen = Int(readBE16(data, at: base + 124))
            guard keyLen <= 128, data.endIndex >= headerEnd + keyLen else {
                throw DroneProtocolError.malformedMessage
            }
            guard let key = String(data: data[headerEnd ..< (headerEnd + keyLen)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            let payloadStart = headerEnd + keyLen
            let payloadCount = data.endIndex - payloadStart
            guard payloadCount > 0, payloadCount <= DroneLimits.maxOutputChunkBytes else {
                throw DroneProtocolError.resourceLimit
            }
            let payload = Data(data[payloadStart...])
            return DroneEnvelope(
                kind: .toolOutput,
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: .toolOutput(DroneToolOutputBody(
                    sequence: sequence,
                    offset: offset,
                    stream: stream,
                    data: payload,
                    truncated: b3 == 1
                ))
            )

        case .toolReadResult:
            guard b2 <= 1, b3 == 0 else { throw DroneProtocolError.malformedMessage }
            let headerEnd = base + 4 + 16 + leaseBinaryBytes + 2
            guard data.endIndex >= headerEnd else { throw DroneProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let keyLen = Int(readBE16(data, at: base + 108))
            guard keyLen <= 128, data.endIndex >= headerEnd + keyLen else {
                throw DroneProtocolError.malformedMessage
            }
            guard let key = String(data: data[headerEnd ..< (headerEnd + keyLen)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            let payloadStart = headerEnd + keyLen
            let payloadCount = data.endIndex - payloadStart
            guard payloadCount <= DroneLimits.maxToolReadBytes else {
                throw DroneProtocolError.resourceLimit
            }
            let payload = Data(data[payloadStart...])
            return DroneEnvelope(
                kind: .toolReadResult,
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: .toolReadResult(DroneToolReadResult(
                    data: payload,
                    truncated: b2 == 1
                ))
            )

        case .toolEdit:
            guard b2 <= 1, b3 == 0 else { throw DroneProtocolError.malformedMessage }
            let hasSHA = b2 == 1
            var cursor = base + 4 + 16 + leaseBinaryBytes
            guard data.endIndex >= cursor + 2 else { throw DroneProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let keyLen = Int(readBE16(data, at: cursor))
            cursor += 2
            guard keyLen <= 128, data.endIndex >= cursor + keyLen + 2 else {
                throw DroneProtocolError.malformedMessage
            }
            guard let key = String(data: data[cursor ..< (cursor + keyLen)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            cursor += keyLen
            let pathLen = Int(readBE16(data, at: cursor))
            cursor += 2
            guard pathLen <= DroneLimits.maxToolPathBytes, data.endIndex >= cursor + pathLen else {
                throw DroneProtocolError.malformedMessage
            }
            guard let path = String(data: data[cursor ..< (cursor + pathLen)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            cursor += pathLen
            var expectedSHA: String?
            if hasSHA {
                guard data.endIndex >= cursor + 64 else { throw DroneProtocolError.malformedMessage }
                guard let sha = String(data: data[cursor ..< (cursor + 64)], encoding: .utf8) else {
                    throw DroneProtocolError.malformedMessage
                }
                expectedSHA = sha
                cursor += 64
            }
            guard data.endIndex >= cursor + 4 else { throw DroneProtocolError.malformedMessage }
            let oldLen = Int(readBE32(data, at: cursor))
            cursor += 4
            guard oldLen > 0, oldLen <= DroneLimits.maxToolEditBytes,
                  data.endIndex >= cursor + oldLen + 4
            else { throw DroneProtocolError.resourceLimit }
            let oldData = Data(data[cursor ..< (cursor + oldLen)])
            cursor += oldLen
            let newLen = Int(readBE32(data, at: cursor))
            cursor += 4
            guard newLen <= DroneLimits.maxToolEditBytes, data.endIndex == cursor + newLen else {
                throw DroneProtocolError.resourceLimit
            }
            let newData = Data(data[cursor ..< (cursor + newLen)])
            return DroneEnvelope(
                kind: .toolEdit,
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: .toolEdit(DroneToolEditRequest(
                    path: path,
                    expectedSHA256: expectedSHA,
                    oldData: oldData,
                    newData: newData
                ))
            )

        case .transferChunk:
            return try decodeFileChunk(data, flags: b2, reserved: b3)
        case .transferReadData:
            guard allowTransferReadBinary else { throw DroneProtocolError.malformedMessage }
            return try decodeFileReadData(data, flags: b2, reserved: b3)
        case .execOutput:
            return try decodeExecOutput(data, flags: b2, reserved: b3, compressTerminal: compressTerminal)
        case .execInput:
            return try decodeExecInput(data, flags: b2, reserved: b3)
        case .toolSync:
            return try decodeBinaryToolSync(data, b2: b2, b3: b3)

        case .benchmarkProbe:
            return try decodeBinaryBenchmarkProbe(data, b2: b2, b3: b3)
        }
    }

    static func appendUUID(_ uuid: UUID, to data: inout Data) {
        withUnsafeBytes(of: uuid.uuid) { data.append(contentsOf: $0) }
    }

    static func readUUID(_ data: Data, at offset: Int) -> UUID {
        let bytes: uuid_t = (
            data[offset], data[offset + 1], data[offset + 2], data[offset + 3],
            data[offset + 4], data[offset + 5], data[offset + 6], data[offset + 7],
            data[offset + 8], data[offset + 9], data[offset + 10], data[offset + 11],
            data[offset + 12], data[offset + 13], data[offset + 14], data[offset + 15]
        )
        return UUID(uuid: bytes)
    }

    static func appendLease(_ lease: DroneToolLease, to data: inout Data) {
        appendUUID(lease.id, to: &data)
        appendUUID(lease.controllerID, to: &data)
        appendUUID(lease.droneID, to: &data)
        appendUUID(lease.jobID.rawValue, to: &data)
        appendUUID(lease.workspaceID, to: &data)
        appendBE64(lease.expiresAt.bitPattern, to: &data)
    }

    static func readLease(_ data: Data, at offset: Int) -> DroneToolLease {
        DroneToolLease(
            id: readUUID(data, at: offset),
            controllerID: readUUID(data, at: offset + 16),
            droneID: readUUID(data, at: offset + 32),
            jobID: DroneJobID(rawValue: readUUID(data, at: offset + 48)),
            workspaceID: readUUID(data, at: offset + 64),
            expiresAt: TimeInterval(bitPattern: readBE64(data, at: offset + 80))
        )
    }

    static func appendBE16(_ value: UInt16, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    static func appendBE32(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    static func appendBE64(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    static func encodeFileReadData(_ envelope: DroneEnvelope, offset: Int64, payload: Data, eof: Bool) -> Data? {
        guard let request = envelope.requestID, envelope.sessionID == nil, offset >= 0 else { return nil }
        let compressed = compressFileChunk(payload)
        let flags: UInt8 = (compressed == nil ? 0 : 1) | (eof ? 2 : 0)
        var out = Data(capacity: (compressed == nil ? 28 : 32) + (compressed?.count ?? payload.count))
        out.append(contentsOf: [binaryFrameMagic, BinaryKind.transferReadData.rawValue, flags, 0])
        appendUUID(request, to: &out)
        appendBE64(UInt64(offset), to: &out)
        if let compressed {
            appendBE32(UInt32(payload.count), to: &out)
            out.append(compressed)
        } else { out.append(payload) }
        return out
    }

    static func decodeFileReadData(_ data: Data, flags: UInt8, reserved: UInt8) throws -> DroneEnvelope {
        let base = data.startIndex
        guard flags <= 3, reserved == 0, (28...(28 + 256 * 1024)).contains(data.count),
              let offset = Int64(exactly: readBE64(data, at: base + 20)),
              (0...(2 * 1024 * 1024 * 1024)).contains(offset) else { throw DroneProtocolError.malformedMessage }
        let isCompressed = (flags & 1) != 0
        let eof = (flags & 2) != 0
        let payload: Data
        if isCompressed {
            guard data.count > 32 else { throw DroneProtocolError.malformedMessage }
            let expected = Int(readBE32(data, at: base + 28))
            guard (1...(256 * 1024)).contains(expected), data.count - 32 < expected else { throw DroneProtocolError.malformedMessage }
            payload = try decompressFileChunk(data[(base + 32)...], count: expected)
        } else { payload = Data(data[(base + 28)...]) }
        return DroneEnvelope(kind: .transferAck, requestID: readUUID(data, at: base + 4),
                             body: .transfer(.readData(offset: offset, data: payload, eof: eof)))
    }

    static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }
}

extension DroneEnvelope {
    static let transferReadStreamID = UUID(uuidString: "00000000-0000-0000-0000-00000000f11e")!

    var schedulingStream: UUID? {
        switch (kind, body) {
        case (.transferChunk, .transfer(.chunk(let id, _, _))), (.transferFinish, .transfer(.finish(let id, _))): return id
        case (.ack, _), (.acknowledge, _), (.cancel, _), (.close, _), (.execCancel, _), (.execClose, _), (.transferCancel, _):
            return requestID ?? sessionID?.rawValue
        case (.transferAck, .transfer(.readData)): return Self.transferReadStreamID
        case (.transferAck, _): return requestID ?? sessionID?.rawValue
        default: return sessionID?.rawValue ?? requestID
        }
    }
}

struct DroneControllerPermissions: OptionSet, Sendable {
    let rawValue: UInt8
    static let terminal = DroneControllerPermissions(rawValue: 1 << 0)
    static let jobs = DroneControllerPermissions(rawValue: 1 << 1)
    static let files = DroneControllerPermissions(rawValue: 1 << 2)
    static let git = DroneControllerPermissions(rawValue: 1 << 3)
    static let agent = DroneControllerPermissions(rawValue: 1 << 4)
    static let all: DroneControllerPermissions = [.terminal, .jobs, .files, .git]
    static let allWithAgent: DroneControllerPermissions = [.terminal, .jobs, .files, .git, .agent]
}

enum DroneAuthorization {
    static var allowedEnvironmentNames: Set<String> {
        DroneEnvironmentPolicy.allowedStandardEnvironmentNames
    }

    static var forbiddenSecretEnvironmentNames: Set<String> {
        DroneEnvironmentPolicy.forbiddenSecretEnvironmentNames
    }

    static func validateEnvironment(_ environment: [String: String]) throws {
        guard environment.count <= DroneLimits.maxEnvironmentEntries else {
            throw DroneProtocolError.resourceLimit
        }
        for (name, value) in environment {
            guard allowedEnvironmentNames.contains(name),
                  name.utf8.count <= DroneLimits.maxEnvironmentNameBytes,
                  value.utf8.count <= DroneLimits.maxEnvironmentValueBytes,
                  !value.utf8.contains(0)
            else { throw DroneProtocolError.unauthorized }
        }
    }

    static func validateEnvironmentReferences(_ references: [String: String]?) throws {
        guard let references, !references.isEmpty else { return }
        guard references.count <= DroneLimits.maxEnvironmentReferences else {
            throw DroneProtocolError.resourceLimit
        }
        for (envName, secretRef) in references {
            guard isValidSecretEnvironmentName(envName),
                  isValidSecretReferenceName(secretRef)
            else { throw DroneProtocolError.unauthorized }
        }
    }

    static func isValidSecretEnvironmentName(_ name: String) -> Bool {
        DroneEnvironmentPolicy.isValidSecretEnvironmentVariableName(
            name,
            maxBytes: DroneLimits.maxEnvironmentNameBytes
        )
    }

    static func isValidSecretReferenceName(_ reference: String) -> Bool {
        DroneEnvironmentPolicy.isValidSecretReferenceName(
            reference,
            maxBytes: DroneLimits.maxSecretReferenceNameBytes
        )
    }

    static func validateCreateFields(_ create: DroneCreateBody) throws {
        try validateEnvironment(create.environment)
        try validateEnvironmentReferences(create.envReferences)
        if let workspaceKey = create.workspaceKey {
            try DroneToolValidation.validate(workspaceId: workspaceKey)
        }
        try create.validatePipe()
        if let harness = create.harness {
            try DroneToolValidation.validate(harness: harness)
        }
        if let commandTemplate = create.commandTemplate {
            guard create.harness != nil else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(commandTemplate: commandTemplate)
        }
        if let templateVariables = create.templateVariables {
            guard create.harness != nil else { throw DroneProtocolError.malformedMessage }
            try validateTemplateVariables(templateVariables)
        }
        if let harvest = create.harvest {
            try DroneToolValidation.validate(harvest: harvest)
        }
    }

    static func validateTemplateVariables(_ variables: [String: String]) throws {
        guard variables.count <= 32 else { throw DroneProtocolError.resourceLimit }
        var totalBytes = 0
        for (name, value) in variables {
            let nameBytes = Array(name.utf8)
            guard (1 ... 64).contains(nameBytes.count),
                  nameBytes.allSatisfy({ isASCIIAlphaNum($0) || $0 == 95 })
            else { throw DroneProtocolError.invalidIdentifier }
            let limit = name == "prompt" ? DroneLimits.maxCommandTemplateTotalBytes : DroneLimits.maxCommandTemplateArgBytes
            guard !value.utf8.contains(0), value.utf8.count <= limit else {
                throw DroneProtocolError.resourceLimit
            }
            totalBytes += value.utf8.count
            guard totalBytes <= DroneLimits.maxCommandTemplateTotalBytes * 2 else {
                throw DroneProtocolError.resourceLimit
            }
        }
    }

    static func authorize(create: DroneCreateBody, registeredWorkspaces: Set<UUID>) throws {
        guard registeredWorkspaces.contains(create.workspaceID) else {
            throw DroneProtocolError.unauthorized
        }
        try validateCreateFields(create)
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

enum DroneWire {
    static let headerSize = 4

    static func frame(_ record: Data) throws -> Data {
        guard !record.isEmpty, record.count <= DroneLimits.maxFrameBytes,
              let length = UInt32(exactly: record.count)
        else { throw DroneProtocolError.messageTooLarge }
        var prefix = length.bigEndian
        var framed = Data(capacity: headerSize + record.count)
        withUnsafeBytes(of: &prefix) { framed.append(contentsOf: $0) }
        framed.append(record)
        return framed
    }

    static func payloadLength(_ prefix: Data) throws -> Int {
        guard prefix.count == headerSize else { throw DroneProtocolError.malformedMessage }
        let base = prefix.startIndex
        let rawLength = (UInt32(prefix[base]) << 24)
            | (UInt32(prefix[base + 1]) << 16)
            | (UInt32(prefix[base + 2]) << 8)
            | UInt32(prefix[base + 3])
        guard rawLength > 0, let length = Int(exactly: rawLength),
              length <= DroneLimits.maxFrameBytes
        else { throw DroneProtocolError.messageTooLarge }
        return length
    }

    struct StreamDecoder {
        private var storage = Data()
        private var readOffset = 0
        let maxBufferedBytes: Int

        var buffer: Data { readOffset == 0 ? storage : Data(storage[readOffset...]) }
        init(maxBufferedBytes: Int = DroneLimits.maxFrameBytes + DroneWire.headerSize) { self.maxBufferedBytes = maxBufferedBytes }

        mutating func append(_ incoming: Data) -> Result<[Data], DroneProtocolError> {
            let unconsumed = storage.count - readOffset
            let (newCount, overflow) = unconsumed.addingReportingOverflow(incoming.count)
            guard !overflow, newCount <= maxBufferedBytes else {
                storage.removeAll(keepingCapacity: false); readOffset = 0; return .failure(.messageTooLarge)
            }
            if readOffset > 0 && unconsumed == 0 { storage.removeAll(keepingCapacity: true); readOffset = 0 }
            storage.append(incoming)
            var records: [Data] = []
            while storage.count - readOffset >= DroneWire.headerSize {
                let rawLength = (UInt32(storage[readOffset]) << 24) | (UInt32(storage[readOffset + 1]) << 16)
                    | (UInt32(storage[readOffset + 2]) << 8) | UInt32(storage[readOffset + 3])
                guard rawLength > 0, let length = Int(exactly: rawLength), length <= DroneLimits.maxFrameBytes else {
                    storage.removeAll(keepingCapacity: false); readOffset = 0; return .failure(.messageTooLarge)
                }
                let total = DroneWire.headerSize + length
                guard storage.count - readOffset >= total else { break }
                records.append(storage.subdata(in: (readOffset + DroneWire.headerSize) ..< (readOffset + total)))
                readOffset += total
            }
            if readOffset == storage.count {
                storage.removeAll(keepingCapacity: true); readOffset = 0
            } else if readOffset >= 65_536 {
                storage.removeSubrange(0 ..< readOffset); readOffset = 0
            }
            return .success(records)
        }
    }
}
