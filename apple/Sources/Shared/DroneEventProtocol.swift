import Foundation

// MARK: - Noise IK Controller-Scoped Push Event Protocol (`events.v1`)

enum DroneEventProtocolLimits {
    static let maxTopics = 32
    static let maxTopicBytes = 64
    static let maxTargetIDBytes = 128
    static let maxStateBytes = 64
    static let maxWorkspaceIDBytes = 128
    static let maxActiveJobIDBytes = 128

    /// Topics strictly forbidden over Noise IK TCP (local Unix socket only).
    static let localOnlyPrefixes: [String] = [
        "pairing.",
        "config.",
        "secrets.",
    ]

    static let localOnlyExactTopics: Set<String> = [
        "pairing.*",
        "config.*",
        "secrets.*",
        "controller.granted",
        "controller.revoked",
        "controller.*",
    ]

    /// Allowlisted wire-safe topics that carry only controller-scoped redacted metadata.
    static let allowedWireTopics: Set<String> = [
        "*",
        "machine.*",
        "machine.status",
        "machine.draining",
        "machine.resumed",
        "machine.health",
        "session.*",
        "session.created",
        "session.attached",
        "session.detached",
        "session.exited",
        "session.closed",
        "session.updated",
        "job.*",
        "job.created",
        "job.started",
        "job.completed",
        "job.failed",
        "job.cancelled",
        "harvest.*",
        "harvest.ready",
        "tool_lease.*",
        "tool_lease.issued",
    ]

    static func isLocalOnlyTopic(_ topic: String) -> Bool {
        if localOnlyExactTopics.contains(topic) { return true }
        return localOnlyPrefixes.contains { topic.hasPrefix($0) }
    }
}

extension DroneProtocol {
    static let eventsV1Capability = "events.v1"
}

/// Wire request body for `.eventSubscribe` (`events.v1`) over authenticated Noise IK.
/// Strictly rejects local-only admin methods and local-only topics.
struct DroneEventSubscribeBody: Codable, Equatable, Sendable {
    let topics: [String]
    let includeSnapshot: Bool
    let sinceSeq: UInt64?
    /// Must always be `nil` over Noise IK; present only so malformed/hostile admin
    /// calls over TCP decode cleanly and fail closed with `local_only_method`.
    let adminMethod: String?

    private enum CodingKeys: String, CodingKey {
        case topics
        case includeSnapshot = "include_snapshot"
        case sinceSeq = "since_seq"
        case adminMethod = "method"
    }

    init(
        topics: [String] = ["machine.*", "session.*", "job.*", "harvest.ready"],
        includeSnapshot: Bool = true,
        sinceSeq: UInt64? = nil,
        adminMethod: String? = nil
    ) {
        self.topics = topics
        self.includeSnapshot = includeSnapshot
        self.sinceSeq = sinceSeq
        self.adminMethod = adminMethod
    }
}

/// Strictly redacted, controller-scoped push event body delivered over Noise IK (`events.v1`).
/// Structurally omits secrets, secret-bearing argv, sibling controllers' sessions/workspaces,
/// and internal daemon storage paths (`unverified-groups/`).
struct DroneWireEventBody: Codable, Equatable, Sendable {
    let seq: UInt64
    let revision: UInt64
    let snapshotSeq: UInt64?
    let isSnapshot: Bool
    let topic: String
    let timestamp: TimeInterval
    let targetID: String?
    let machineStatus: DroneMachineStatus?
    let activeJobId: String?
    let drainRequested: Bool?
    let state: String?
    let exitCode: Int32?
    let signal: Int32?
    let workspaceID: String?
    let harvestArtifact: DroneHarvestArtifact?

    private enum CodingKeys: String, CodingKey {
        case seq
        case revision
        case snapshotSeq = "snapshot_seq"
        case isSnapshot = "is_snapshot"
        case topic
        case timestamp
        case targetID = "target_id"
        case machineStatus = "machine_status"
        case activeJobId = "active_job_id"
        case drainRequested = "drain_requested"
        case state
        case exitCode = "exit_code"
        case signal
        case workspaceID = "workspace_id"
        case harvestArtifact = "harvest_artifact"
    }

    init(
        seq: UInt64,
        revision: UInt64,
        snapshotSeq: UInt64? = nil,
        isSnapshot: Bool = false,
        topic: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        targetID: String? = nil,
        machineStatus: DroneMachineStatus? = nil,
        activeJobId: String? = nil,
        drainRequested: Bool? = nil,
        state: String? = nil,
        exitCode: Int32? = nil,
        signal: Int32? = nil,
        workspaceID: String? = nil,
        harvestArtifact: DroneHarvestArtifact? = nil
    ) {
        self.seq = seq
        self.revision = revision
        self.snapshotSeq = snapshotSeq
        self.isSnapshot = isSnapshot
        self.topic = topic
        self.timestamp = timestamp
        self.targetID = targetID
        self.machineStatus = machineStatus
        self.activeJobId = activeJobId
        self.drainRequested = drainRequested
        self.state = state
        self.exitCode = exitCode
        self.signal = signal
        self.workspaceID = workspaceID
        self.harvestArtifact = harvestArtifact
    }
}

extension DroneEnvelope {
    func validateEventEnvelope() throws {
        guard lease == nil, idempotencyKey == nil else {
            throw DroneProtocolError.malformedMessage
        }
        switch kind {
        case .eventSubscribe:
            guard requestID != nil, sessionID == nil,
                  case .eventSubscribe(let subscribe) = body
            else { throw DroneProtocolError.malformedMessage }
            if subscribe.adminMethod != nil {
                throw DroneProtocolError.unauthorized
            }
            guard subscribe.topics.count <= DroneEventProtocolLimits.maxTopics else {
                throw DroneProtocolError.resourceLimit
            }
            for topic in subscribe.topics {
                guard !topic.isEmpty,
                      topic.utf8.count <= DroneEventProtocolLimits.maxTopicBytes,
                      !topic.utf8.contains(0)
                else { throw DroneProtocolError.malformedMessage }
                if DroneEventProtocolLimits.isLocalOnlyTopic(topic) {
                    throw DroneProtocolError.unauthorized
                }
            }

        case .event:
            guard requestID == nil, sessionID == nil,
                  case .event(let event) = body
            else { throw DroneProtocolError.malformedMessage }
            guard !event.topic.isEmpty,
                  event.topic.utf8.count <= DroneEventProtocolLimits.maxTopicBytes,
                  !event.topic.utf8.contains(0),
                  !DroneEventProtocolLimits.isLocalOnlyTopic(event.topic),
                  event.timestamp.isFinite
            else { throw DroneProtocolError.malformedMessage }
            if let targetID = event.targetID {
                guard !targetID.isEmpty,
                      targetID.utf8.count <= DroneEventProtocolLimits.maxTargetIDBytes,
                      !targetID.utf8.contains(0)
                else { throw DroneProtocolError.invalidIdentifier }
            }
            if let activeJobId = event.activeJobId {
                guard !activeJobId.isEmpty,
                      activeJobId.utf8.count <= DroneEventProtocolLimits.maxActiveJobIDBytes,
                      !activeJobId.utf8.contains(0)
                else { throw DroneProtocolError.invalidIdentifier }
            }
            if let state = event.state {
                guard !state.isEmpty,
                      state.utf8.count <= DroneEventProtocolLimits.maxStateBytes,
                      !state.utf8.contains(0)
                else { throw DroneProtocolError.malformedMessage }
            }
            if let workspaceID = event.workspaceID {
                guard !workspaceID.isEmpty,
                      workspaceID.utf8.count <= DroneEventProtocolLimits.maxWorkspaceIDBytes,
                      !workspaceID.utf8.contains(0)
                else { throw DroneProtocolError.invalidIdentifier }
            }
            if let artifact = event.harvestArtifact {
                try DroneToolValidation.validate(harvestArtifact: artifact)
            }

        default:
            throw DroneProtocolError.malformedMessage
        }
    }
}
