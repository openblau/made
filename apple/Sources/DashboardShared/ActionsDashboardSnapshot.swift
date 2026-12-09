import Foundation

public struct ActionsDashboardRun: Codable, Hashable, Sendable {
    public let workspaceName: String
    public let repository: String
    public let runID: Int
    public let attempt: Int
    public let branch: String
    public let workflow: String
    public let title: String
    public let status: String
    public let conclusion: String?
    public let startedAt: Double?
    public let finishedAt: Double?

    public var id: String { "\(repository.lowercased())/\(runID)/\(attempt)" }
    public var isComplete: Bool { status == "completed" }
    public var isActive: Bool { !isComplete }
    public var isFailure: Bool {
        guard isComplete else { return false }
        switch conclusion {
        case "failure", "startup_failure", "timed_out":
            return true
        default:
            return false
        }
    }

    public var label: String {
        if isComplete {
            switch conclusion {
            case "success": return "Succeeded"
            case "failure", "startup_failure": return "Failed"
            case "cancelled": return "Cancelled"
            case "timed_out": return "Timed out"
            case "skipped": return "Skipped"
            case "neutral": return "Completed"
            case "action_required": return "Action required"
            default: return "Completed"
            }
        }
        switch status {
        case "in_progress": return "Running"
        case "waiting": return "Waiting"
        case "queued", "requested", "pending": return "Queued"
        default: return "Status unavailable"
        }
    }

    public var systemImage: String {
        guard isComplete else { return status == "in_progress" ? "gearshape.2" : "clock" }
        switch conclusion {
        case "success": return "checkmark.circle.fill"
        case "failure", "startup_failure", "timed_out": return "xmark.circle.fill"
        case "cancelled": return "minus.circle"
        default: return "checkmark.circle"
        }
    }

    public init(
        workspaceName: String,
        repository: String,
        runID: Int,
        attempt: Int = 1,
        branch: String,
        workflow: String,
        title: String = "",
        status: String,
        conclusion: String? = nil,
        startedAt: Double? = nil,
        finishedAt: Double? = nil
    ) {
        self.workspaceName = DashboardBound.string(workspaceName, max: 100)
        self.repository = DashboardBound.string(repository, max: 100)
        self.runID = max(0, runID)
        self.attempt = max(1, attempt)
        self.branch = DashboardBound.string(branch, max: 200)
        self.workflow = DashboardBound.string(workflow, max: 120)
        self.title = DashboardBound.string(title, max: 200)
        self.status = DashboardBound.string(status, max: 32)
        self.conclusion = DashboardBound.optionalString(conclusion, max: 32)
        self.startedAt = DashboardBound.optionalEpoch(startedAt)
        self.finishedAt = DashboardBound.optionalEpoch(finishedAt)
    }

    init(_ run: BuildWorkflowRun) {
        self.init(
            workspaceName: run.workspaceName,
            repository: run.repository,
            runID: run.runID,
            attempt: run.attempt,
            branch: run.branch,
            workflow: run.workflow,
            title: run.title,
            status: run.state.status,
            conclusion: run.state.conclusion,
            startedAt: run.state.startedAt,
            finishedAt: run.state.finishedAt
        )
    }

    init(compacting run: BuildWorkflowRun) {
        workspaceName = DashboardBound.string(run.workspaceName, max: 40)
        repository = DashboardBound.string(run.repository, max: 80)
        runID = max(0, run.runID)
        attempt = max(1, run.attempt)
        branch = DashboardBound.string(run.branch, max: 60)
        workflow = DashboardBound.string(run.workflow, max: 80)
        title = DashboardBound.string(run.title, max: 80)
        status = DashboardBound.string(run.state.status, max: 32)
        conclusion = DashboardBound.optionalString(run.state.conclusion, max: 32)
        startedAt = DashboardBound.optionalEpoch(run.state.startedAt)
        finishedAt = DashboardBound.optionalEpoch(run.state.finishedAt)
    }

    private init(compacting other: Self) {
        workspaceName = DashboardBound.string(other.workspaceName, max: 40)
        repository = DashboardBound.string(other.repository, max: 80)
        runID = max(0, other.runID)
        attempt = max(1, other.attempt)
        branch = DashboardBound.string(other.branch, max: 60)
        workflow = DashboardBound.string(other.workflow, max: 80)
        title = DashboardBound.string(other.title, max: 80)
        status = DashboardBound.string(other.status, max: 32)
        conclusion = DashboardBound.optionalString(other.conclusion, max: 32)
        startedAt = DashboardBound.optionalEpoch(other.startedAt)
        finishedAt = DashboardBound.optionalEpoch(other.finishedAt)
    }

    var compact: Self {
        Self(compacting: self)
    }
}

public struct ActionsDashboardSnapshot: Codable, Hashable, Sendable {
    public static let schemaVersion = 1
    public static let maxRuns = 60

    public let version: Int
    public let updatedAt: Double
    public let runs: [ActionsDashboardRun]

    public init(updatedAt: Double, runs: [ActionsDashboardRun]) {
        version = Self.schemaVersion
        self.updatedAt = DashboardBound.epoch(updatedAt)
        self.runs = runs.prefix(Self.maxRuns).map(\.compact)
    }

    init(runs: [BuildWorkflowRun], updatedAt: Double) {
        version = Self.schemaVersion
        self.updatedAt = DashboardBound.epoch(updatedAt)
        self.runs = runs.prefix(Self.maxRuns).map(ActionsDashboardRun.init(compacting:))
    }

    public var activityProjection: ActionsDashboardActivityProjection {
        var activeCount = 0
        var failureCount = 0
        for run in runs {
            if run.isActive { activeCount += 1 }
            if run.isFailure { failureCount += 1 }
        }
        return ActionsDashboardActivityProjection(
            updatedAt: updatedAt,
            runCount: runs.count,
            activeCount: activeCount,
            failureCount: failureCount,
            runs: Array(runs.prefix(ActionsDashboardActivityProjection.maxRuns))
        )
    }

    public func isStale(at now: Double, after interval: Double = DashboardFreshness.defaultStaleInterval) -> Bool {
        DashboardFreshness.isStale(updatedAt: updatedAt, at: now, after: interval)
    }

    private enum CodingKeys: String, CodingKey {
        case version, updatedAt, runs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unsupported Actions dashboard schema version")
        }
        self.init(
            updatedAt: try container.decode(Double.self, forKey: .updatedAt),
            runs: try container.decode([ActionsDashboardRun].self, forKey: .runs)
        )
    }
}

public struct ActionsDashboardActivityProjection: Codable, Hashable, Sendable {
    public static let schemaVersion = 1
    public static let maxRuns = 3

    public let version: Int
    public let updatedAt: Double
    public let runCount: Int
    public let activeCount: Int
    public let failureCount: Int
    public let runs: [ActionsDashboardRun]

    public init(
        updatedAt: Double,
        runCount: Int,
        activeCount: Int,
        failureCount: Int,
        runs: [ActionsDashboardRun]
    ) {
        version = Self.schemaVersion
        self.updatedAt = DashboardBound.epoch(updatedAt)
        self.runCount = DashboardBound.count(runCount)
        self.activeCount = DashboardBound.count(activeCount)
        self.failureCount = DashboardBound.count(failureCount)
        self.runs = runs.prefix(Self.maxRuns).map(\.compact)
    }

    public var staleDate: Date {
        Date(timeIntervalSince1970: updatedAt + DashboardFreshness.defaultStaleInterval)
    }

    private enum CodingKeys: String, CodingKey {
        case version, updatedAt, runCount, activeCount, failureCount, runs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unsupported Actions activity schema version")
        }
        self.init(
            updatedAt: try container.decode(Double.self, forKey: .updatedAt),
            runCount: try container.decode(Int.self, forKey: .runCount),
            activeCount: try container.decode(Int.self, forKey: .activeCount),
            failureCount: try container.decode(Int.self, forKey: .failureCount),
            runs: try container.decode([ActionsDashboardRun].self, forKey: .runs)
        )
    }
}
