import AppKit
import Observation

/// Where an agentic job stands from the user's point of view. The raw order
/// is the Inbox's section order.
enum AgentJobState: Int, CaseIterable, Sendable {
    case waiting, failed, completed, working, idle

    static let inboxOrder = allCases

    var title: String {
        switch self {
        case .waiting: "Waiting for Input"
        case .failed: "Failed"
        case .idle: "Idle"
        case .working: "Working"
        case .completed: "Completed"
        }
    }
}

/// One poll's reading of an agent: a terminal agent or an Agent Chat session.
struct AgentJobObservation: Equatable, Sendable {
    enum Signal: Equatable, Sendable {
        case working
        case idle
        /// The agent cannot continue without the user; the reason is shown.
        case blocked(String)
        case failed(String), finished, inactive
    }

    let paneID: UUID
    let workspaceID: UUID
    let title: String
    let agentName: String
    let signal: Signal
    var progress: Double? = nil
    var fleetWorkspace: String? = nil
    var droneName: String? = nil
    var harvestReady = false
}

struct AgentJob: Equatable, Identifiable, Sendable {
    let paneID: UUID
    let workspaceID: UUID
    var title: String
    var agentName: String
    var state: AgentJobState
    /// Why a waiting job is blocked ("Needs approval"); nil when it is only
    /// ready for the next prompt.
    var blocker: String?
    /// When the job entered `state`.
    var since: Date
    var progress: Double? = nil
    var fleetWorkspace: String? = nil
    var droneName: String? = nil
    var harvestReady = false

    var id: UUID { paneID }
    /// Counted on the Inbox switcher: blocked on the user, or finished unseen.
    var needsAttention: Bool { state == .completed || state == .failed || blocker != nil }

    var statusText: String {
        switch state {
        case .waiting: blocker ?? "Ready for input"
        case .failed: blocker ?? "Failed"
        case .idle: "Idle"
        case .working: progress.map { "Working · " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Working"
        case .completed: "Finished"
        }
    }
}

/// Turns successive polls into job states. Pure, so the transitions are
/// testable without terminals or agent processes.
struct AgentJobLedger {
    /// A job missing from this many consecutive polls is forgotten. A cold
    /// terminal snapshot can drop a live agent from one or two polls, and
    /// that must not lose an unseen "Completed".
    static let missingPollLimit = 3

    private struct Entry {
        var job: AgentJob
        var missingPolls = 0
        var finishedSignal = false
    }

    private var entries: [UUID: Entry] = [:]
    private var cachedJobs: [AgentJob] = []
    private var isDirty = false

    /// `focusedPaneID` is the pane the user is looking at: a turn finishing
    /// there needs no "Completed" notice.
    mutating func ingest(_ observations: [AgentJobObservation], focusedPaneID: UUID?, now: Date) -> [AgentJob] {
        var seen = Set<UUID>(minimumCapacity: observations.count)
        for observation in observations where seen.insert(observation.paneID).inserted {
            let previousEntry = entries[observation.paneID]
            let previous = previousEntry?.job
            var state: AgentJobState
            var blocker: String?
            switch observation.signal {
            case .working: state = .working
            case .blocked(let reason): state = .waiting; blocker = reason
            case .failed(let reason): state = .failed; blocker = reason
            case .inactive: state = .idle
            case .finished: state = previousEntry?.finishedSignal == true ? previous?.state ?? .completed : .completed
            case .idle:
                let finished = previous?.state == .working || previous?.state == .completed
                state = finished ? .completed : .waiting
            }
            if state == .completed, observation.paneID == focusedPaneID { state = .waiting }
            let unchanged = previous?.state == state && previous?.blocker == blocker
            let nextJob = AgentJob(
                paneID: observation.paneID, workspaceID: observation.workspaceID, title: observation.title,
                agentName: observation.agentName, state: state, blocker: blocker,
                since: unchanged ? previous?.since ?? now : now, progress: state == .working ? observation.progress : nil, fleetWorkspace: observation.fleetWorkspace,
                droneName: observation.droneName, harvestReady: observation.harvestReady
            )
            if previous != nextJob { isDirty = true }
            let finishedSignal = observation.signal == .finished
            if previous != nextJob || previousEntry?.missingPolls != 0 || previousEntry?.finishedSignal != finishedSignal {
                entries[observation.paneID] = Entry(job: nextJob, finishedSignal: finishedSignal)
            }
        }
        for id in entries.keys where !seen.contains(id) {
            let nextMissing = (entries[id]?.missingPolls ?? 0) + 1
            if nextMissing >= Self.missingPollLimit {
                entries[id] = nil
                isDirty = true
            } else {
                entries[id]?.missingPolls = nextMissing
            }
        }
        return sortedJobs()
    }

    /// The user opened the job's pane: a finished job is now only waiting.
    mutating func markSeen(_ paneID: UUID, now: Date) -> [AgentJob] {
        if entries[paneID]?.job.state == .completed {
            entries[paneID]?.job.state = .waiting
            entries[paneID]?.job.since = now
            isDirty = true
        }
        return sortedJobs()
    }

    private mutating func sortedJobs() -> [AgentJob] {
        if isDirty {
            cachedJobs = Self.sortJobs(entries)
            isDirty = false
        }
        return cachedJobs
    }

    /// Section order, blocked jobs first, then the most recent change first.
    var jobs: [AgentJob] {
        isDirty ? Self.sortJobs(entries) : cachedJobs
    }

    private static func sortJobs(_ entries: [UUID: Entry]) -> [AgentJob] {
        entries.values.map(\.job).sorted { lhs, rhs in
            if lhs.state != rhs.state { return lhs.state.rawValue < rhs.state.rawValue }
            if (lhs.blocker != nil) != (rhs.blocker != nil) { return lhs.blocker != nil }
            if lhs.since != rhs.since { return lhs.since > rhs.since }
            return uuidLessThan(lhs.paneID, rhs.paneID)
        }
    }

    /// Lexicographic comparison on raw 16-byte UUIDs (identical order to
    /// `uuidString < uuidString` with zero String allocations).
    private static func uuidLessThan(_ lhs: UUID, _ rhs: UUID) -> Bool {
        withUnsafeBytes(of: lhs.uuid) { l in
            withUnsafeBytes(of: rhs.uuid) { r in
                for i in 0..<16 where l[i] != r[i] {
                    return l[i] < r[i]
                }
                return false
            }
        }
    }
}

/// Tracks every agentic job across all workspaces for the sidebar Inbox.
@MainActor
@Observable
final class AgentJobTracker {
    private(set) var jobs: [AgentJob] = []
    @ObservationIgnored var fleetObservations: (() -> [AgentJobObservation])?
    @ObservationIgnored private var ledger = AgentJobLedger()

    var attentionCount: Int { jobs.count(where: \.needsAttention) }

    /// Polls every workspace's agents. Terminal runtimes come from the shared
    /// per-tick tmux cache, so this adds no subprocess per pane.
    func refresh(store: WorkspaceStore, now: Date = Date()) {
        var focused: UUID?
        if NSApp.isActive, store.isWorkspaceDetailVisible { focused = store.selectedWorkspace?.selectedPaneID }
        refresh(store: store, focusedPaneID: focused, now: now)
    }

    func refresh(store: WorkspaceStore, focusedPaneID: UUID?, now: Date = Date()) {
        var collected: [AgentJobObservation] = []
        collected.reserveCapacity(store.workspaces.count * 2)
        for workspace in store.workspaces {
            Self.appendObservations(in: workspace, into: &collected)
        }
        if let fleetObservations { collected += fleetObservations() }
        ingest(collected, focusedPaneID: focusedPaneID, now: now)
    }

    func ingest(_ observations: [AgentJobObservation], focusedPaneID: UUID?, now: Date = Date()) {
        publish(ledger.ingest(observations, focusedPaneID: focusedPaneID, now: now))
    }

    func markSeen(_ paneID: UUID, now: Date = Date()) {
        publish(ledger.markSeen(paneID, now: now))
    }

    private func publish(_ next: [AgentJob]) {
        if next != jobs { jobs = next }
    }

    static func observations(in workspace: Workspace) -> [AgentJobObservation] {
        var result: [AgentJobObservation] = []
        appendObservations(in: workspace, into: &result)
        return result
    }

    private static func appendObservations(in workspace: Workspace, into result: inout [AgentJobObservation]) {
        for pane in workspace.panes {
            let signal: AgentJobObservation.Signal
            let agentName: String
            switch pane.kind {
            case .terminal:
                if let snapshot = TerminalSessionProvider.shared.existingSession(for: pane)?.runtimeSnapshot()?.programStatus,
                   let status = snapshot.aggregate, let record = snapshot.records.first(where: { $0.state == status }) {
                    let reading: AgentJobObservation.Signal = switch status {
                    case .working: .working
                    case .blocked: .blocked(record.message ?? "Waiting for input")
                    case .error: .failed(record.message ?? "Failed")
                    case .done: .finished
                    case .idle: .inactive
                    }
                    result.append(AgentJobObservation(paneID: pane.id, workspaceID: workspace.id, title: pane.displayTitle,
                        agentName: record.app ?? record.title ?? "Terminal", signal: reading,
                        progress: record.progress.map { Double($0) / 100 }, droneName: pane.terminalDestination.droneName))
                    continue
                }
                guard let status = pane.liveShellAgentStatus() else { continue }
                // Without the viewport these agents' activity cannot be read
                // yet; skipping the poll keeps the job's last known state.
                if status.agent.needsVisibleTerminalContentsForActivity, pane.visibleTerminalContents() == nil { continue }
                agentName = status.agent.displayName
                signal = status.activity == .running ? .working : .idle
            case .agentChat:
                guard let session = AgentChatRegistry.shared.existingSession(for: pane.id),
                      let chatSignal = Self.signal(for: session) else { continue }
                agentName = session.agent.displayName
                signal = chatSignal
            default: continue
            }
            result.append(AgentJobObservation(paneID: pane.id, workspaceID: workspace.id, title: pane.displayTitle,
                                              agentName: agentName, signal: signal))
        }
    }

    /// Nil for a session that was never started: there is no job yet.
    static func signal(for session: AgentChatSession) -> AgentJobObservation.Signal? {
        switch session.phase {
        case .idle: nil
        case .starting: .working
        case .prompting: session.pendingPermission == nil ? .working : .blocked("Needs approval")
        case .ready where session.pendingPermission != nil: .blocked("Needs approval")
        case .ready: session.hasBackgroundAgents ? .working : .idle
        case .needsSetup: .blocked("Needs setup")
        case .failed: .failed("Failed")
        }
    }
}
