import Foundation

/// The replica Pilot publishes to a paired Copilot over FrameLink, and the
/// commands Copilot sends back. Pilot stays the source of truth: the iPad
/// renders these values natively and never mutates them locally.
///
/// Every type is bounded. Initializers clamp what Pilot sends, and the
/// decoder rejects anything that would not survive the same clamping, so a
/// peer cannot make the other side hold more than the ceilings below.
public enum CopilotSync {
    public static let maxStateBytes = 512 * 1_024
    public static let maxInspectorBytes = 256 * 1_024
    public static let maxCommandBytes = 4 * 1_024

    public static let maxWorkspaces = 256
    public static let maxPanesPerWorkspace = 32
    public static let maxGroups = 128
    public static let maxJobs = 256
    public static let maxInspectorRows = 100
    public static let maxAssignees = 8
    public static let maxNameLength = 160
    public static let maxDetailLength = 512
    public static let maxURLLength = 2_048

    static func text(_ value: String, max: Int = maxNameLength) -> String {
        value.count <= max ? value : String(value.prefix(max))
    }

    static func optionalText(_ value: String?, max: Int = maxNameLength) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return text(value, max: max)
    }

    static func count(_ value: Int) -> Int { min(max(value, 0), 9_999) }

    static func fraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    static func epoch(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 32_503_680_000) : 0
    }

    // MARK: - Workspaces

    /// A pane's kind. Unknown raw values (a newer Pilot) decode as `other`
    /// so the pane still appears, as a placeholder.
    public enum PaneKind: String, Codable, Sendable, CaseIterable {
        case terminal, browser, device, simulator, android, editor, agentChat, newTab, other

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = PaneKind(rawValue: raw) ?? .other
        }

        public var displayName: String {
            switch self {
            case .terminal: "Terminal"
            case .browser: "Browser"
            case .device: "Device"
            case .simulator: "Simulator"
            case .android: "Android"
            case .editor: "Editor"
            case .agentChat: "Agent Chat"
            case .newTab: "New Tab"
            case .other: "Pane"
            }
        }

        public var systemImageName: String {
            switch self {
            case .terminal: "terminal"
            case .browser: "safari"
            case .device: "apps.iphone"
            case .simulator: "ipad.landscape.and.ipod"
            case .android: "smartphone"
            case .editor: "curlybraces"
            case .agentChat: "bubble.left.and.text.bubble.right"
            case .newTab: "plus.square"
            case .other: "square.dashed"
            }
        }

        /// Kinds Copilot may ask Pilot to open.
        public var canBeAddedRemotely: Bool { self == .terminal || self == .agentChat }
    }

    public enum Axis: String, Codable, Sendable {
        case vertical, horizontal
    }

    public struct Pane: Codable, Hashable, Sendable, Identifiable {
        public let id: UUID
        public let kind: PaneKind
        public let title: String
        /// Working directory, URL or file path, depending on the kind.
        public let detail: String?
        public let isCollapsed: Bool
        /// Share of the workspace along its axis, 0...1.
        public let sizeFraction: Double?

        public init(id: UUID, kind: PaneKind, title: String, detail: String? = nil,
                    isCollapsed: Bool = false, sizeFraction: Double? = nil) {
            self.id = id
            self.kind = kind
            self.title = CopilotSync.text(title)
            self.detail = CopilotSync.optionalText(detail, max: CopilotSync.maxDetailLength)
            self.isCollapsed = isCollapsed
            self.sizeFraction = CopilotSync.fraction(sizeFraction)
        }
    }

    public struct Workspace: Codable, Hashable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let isPinned: Bool
        public let branch: String?
        public let badgeCount: Int
        public let openTaskCount: Int
        public let hasRepository: Bool
        public let axis: Axis
        public let panes: [Pane]
        /// The pane selected on Pilot; Copilot keeps its own selection.
        public let selectedPaneID: UUID?

        public init(id: UUID, name: String, isPinned: Bool = false, branch: String? = nil, badgeCount: Int = 0,
                    openTaskCount: Int = 0, hasRepository: Bool = false, axis: Axis = .vertical,
                    panes: [Pane] = [], selectedPaneID: UUID? = nil) {
            self.id = id
            self.name = CopilotSync.text(name)
            self.isPinned = isPinned
            self.branch = CopilotSync.optionalText(branch)
            self.badgeCount = CopilotSync.count(badgeCount)
            self.openTaskCount = CopilotSync.count(openTaskCount)
            self.hasRepository = hasRepository
            self.axis = axis
            self.panes = Array(panes.prefix(CopilotSync.maxPanesPerWorkspace))
            self.selectedPaneID = selectedPaneID
        }
    }

    public struct Group: Codable, Hashable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let workspaceIDs: [UUID]

        public init(id: UUID, name: String, workspaceIDs: [UUID]) {
            self.id = id
            self.name = CopilotSync.text(name)
            self.workspaceIDs = Array(workspaceIDs.prefix(CopilotSync.maxWorkspaces))
        }
    }

    /// One top-level row of the unpinned sidebar list, in Pilot's order.
    public enum SidebarItem: Codable, Hashable, Sendable {
        case workspace(UUID)
        case group(Group)
    }

    // MARK: - Inbox

    public enum JobState: String, Codable, Sendable, CaseIterable {
        case waiting, working, completed

        public var title: String {
            switch self {
            case .waiting: "Waiting for Input"
            case .working: "Working"
            case .completed: "Completed"
            }
        }
    }

    public struct Job: Codable, Hashable, Sendable, Identifiable {
        public let paneID: UUID
        public let workspaceID: UUID
        public let title: String
        public let agentName: String
        public let state: JobState
        public let blocker: String?
        /// Seconds since 1970 when the job entered `state`.
        public let since: Double

        public var id: UUID { paneID }
        public var needsAttention: Bool { state == .completed || blocker != nil }
        public var statusText: String {
            switch state {
            case .waiting: blocker ?? "Ready for input"
            case .working: "Working"
            case .completed: "Finished"
            }
        }

        public init(paneID: UUID, workspaceID: UUID, title: String, agentName: String,
                    state: JobState, blocker: String? = nil, since: Double) {
            self.paneID = paneID
            self.workspaceID = workspaceID
            self.title = CopilotSync.text(title)
            self.agentName = CopilotSync.text(agentName)
            self.state = state
            self.blocker = CopilotSync.optionalText(blocker)
            self.since = CopilotSync.epoch(since)
        }
    }

    /// Everything the sidebar and workspace area show.
    public struct State: Codable, Hashable, Sendable {
        public static let schemaVersion = 1

        public let version: Int
        public let workspaces: [Workspace]
        /// Unpinned rows in order; pinned workspaces are listed separately
        /// in `workspaces` order.
        public let sidebar: [SidebarItem]
        public let jobs: [Job]
        /// The workspace showing on Pilot; informational only.
        public let cockpitWorkspaceID: UUID?

        public init(workspaces: [Workspace] = [], sidebar: [SidebarItem] = [], jobs: [Job] = [],
                    cockpitWorkspaceID: UUID? = nil) {
            version = Self.schemaVersion
            self.workspaces = Array(workspaces.prefix(CopilotSync.maxWorkspaces))
            self.sidebar = Array(sidebar.prefix(CopilotSync.maxWorkspaces + CopilotSync.maxGroups))
            self.jobs = Array(jobs.prefix(CopilotSync.maxJobs))
            self.cockpitWorkspaceID = cockpitWorkspaceID
        }

        public var attentionCount: Int { jobs.count(where: \.needsAttention) }
        public func workspace(_ id: UUID?) -> Workspace? { workspaces.first { $0.id == id } }

        var bounded: State {
            State(
                workspaces: workspaces.map { workspace in
                    Workspace(id: workspace.id, name: workspace.name, isPinned: workspace.isPinned, branch: workspace.branch,
                              badgeCount: workspace.badgeCount, openTaskCount: workspace.openTaskCount,
                              hasRepository: workspace.hasRepository, axis: workspace.axis,
                              panes: workspace.panes.map {
                                  Pane(id: $0.id, kind: $0.kind, title: $0.title, detail: $0.detail,
                                       isCollapsed: $0.isCollapsed, sizeFraction: $0.sizeFraction)
                              }, selectedPaneID: workspace.selectedPaneID)
                },
                sidebar: sidebar.map { item in
                    guard case .group(let group) = item else { return item }
                    return .group(Group(id: group.id, name: group.name, workspaceIDs: group.workspaceIDs))
                },
                jobs: jobs.map {
                    Job(paneID: $0.paneID, workspaceID: $0.workspaceID, title: $0.title, agentName: $0.agentName,
                        state: $0.state, blocker: $0.blocker, since: $0.since)
                },
                cockpitWorkspaceID: cockpitWorkspaceID
            )
        }
    }

    // MARK: - Inspector

    public enum InspectorTab: String, Codable, Sendable, CaseIterable {
        case actions, tasks, pullRequests, usage

        public var title: String {
            switch self {
            case .actions: "Actions"
            case .tasks: "Tasks"
            case .pullRequests: "PRs"
            case .usage: "Usage"
            }
        }
    }

    public struct ActionRun: Codable, Hashable, Sendable, Identifiable {
        public let id: Int
        public let name: String
        public let title: String
        public let branch: String
        public let status: String
        public let conclusion: String
        public let duration: String
        public let elapsed: String
        public let url: String
        public let actor: String

        public init(id: Int, name: String, title: String, branch: String, status: String, conclusion: String,
                    duration: String, elapsed: String, url: String, actor: String) {
            self.id = id
            self.name = CopilotSync.text(name)
            self.title = CopilotSync.text(title, max: CopilotSync.maxDetailLength)
            self.branch = CopilotSync.text(branch)
            self.status = CopilotSync.text(status, max: 32)
            self.conclusion = CopilotSync.text(conclusion, max: 32)
            self.duration = CopilotSync.text(duration, max: 32)
            self.elapsed = CopilotSync.text(elapsed, max: 32)
            self.url = CopilotSync.text(url, max: CopilotSync.maxURLLength)
            self.actor = CopilotSync.text(actor)
        }
    }

    public struct Issue: Codable, Hashable, Sendable, Identifiable {
        public let number: Int
        public let title: String
        public let url: String
        public let assignees: [String]
        public let age: String

        public var id: Int { number }

        public init(number: Int, title: String, url: String, assignees: [String], age: String) {
            self.number = number
            self.title = CopilotSync.text(title, max: CopilotSync.maxDetailLength)
            self.url = CopilotSync.text(url, max: CopilotSync.maxURLLength)
            self.assignees = assignees.prefix(CopilotSync.maxAssignees).map { CopilotSync.text($0) }
            self.age = CopilotSync.text(age, max: 32)
        }
    }

    public struct PullRequest: Codable, Hashable, Sendable, Identifiable {
        public let number: Int
        public let title: String
        public let url: String
        public let state: String
        public let isDraft: Bool
        public let author: String
        public let branch: String
        public let elapsed: String

        public var id: Int { number }

        public init(number: Int, title: String, url: String, state: String, isDraft: Bool,
                    author: String, branch: String, elapsed: String) {
            self.number = number
            self.title = CopilotSync.text(title, max: CopilotSync.maxDetailLength)
            self.url = CopilotSync.text(url, max: CopilotSync.maxURLLength)
            self.state = CopilotSync.text(state, max: 32)
            self.isDraft = isDraft
            self.author = CopilotSync.text(author)
            self.branch = CopilotSync.text(branch)
            self.elapsed = CopilotSync.text(elapsed, max: 32)
        }
    }

    /// One inspector list with the state needed to tell "empty" from
    /// "still loading" and "failed".
    public struct Listing<Row: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
        public let rows: [Row]
        public let isLoading: Bool
        public let hasLoaded: Bool
        public let error: String?

        public init(rows: [Row] = [], isLoading: Bool = false, hasLoaded: Bool = false, error: String? = nil) {
            self.rows = Array(rows.prefix(CopilotSync.maxInspectorRows))
            self.isLoading = isLoading
            self.hasLoaded = hasLoaded
            self.error = CopilotSync.optionalText(error, max: CopilotSync.maxDetailLength)
        }
    }

    /// The repository lists for the workspace Copilot subscribed to.
    public struct Inspector: Codable, Hashable, Sendable {
        public let workspaceID: UUID
        public let repositoryName: String?
        public let actions: Listing<ActionRun>
        public let tasks: Listing<Issue>
        public let pullRequests: Listing<PullRequest>

        public init(workspaceID: UUID, repositoryName: String? = nil, actions: Listing<ActionRun> = .init(),
                    tasks: Listing<Issue> = .init(), pullRequests: Listing<PullRequest> = .init()) {
            self.workspaceID = workspaceID
            self.repositoryName = CopilotSync.optionalText(repositoryName)
            self.actions = actions
            self.tasks = tasks
            self.pullRequests = pullRequests
        }

        var bounded: Inspector {
            Inspector(
                workspaceID: workspaceID,
                repositoryName: repositoryName,
                actions: .init(rows: actions.rows.map {
                    ActionRun(id: $0.id, name: $0.name, title: $0.title, branch: $0.branch, status: $0.status,
                              conclusion: $0.conclusion, duration: $0.duration, elapsed: $0.elapsed, url: $0.url, actor: $0.actor)
                }, isLoading: actions.isLoading, hasLoaded: actions.hasLoaded, error: actions.error),
                tasks: .init(rows: tasks.rows.map {
                    Issue(number: $0.number, title: $0.title, url: $0.url, assignees: $0.assignees, age: $0.age)
                }, isLoading: tasks.isLoading, hasLoaded: tasks.hasLoaded, error: tasks.error),
                pullRequests: .init(rows: pullRequests.rows.map {
                    PullRequest(number: $0.number, title: $0.title, url: $0.url, state: $0.state, isDraft: $0.isDraft,
                                author: $0.author, branch: $0.branch, elapsed: $0.elapsed)
                }, isLoading: pullRequests.isLoading, hasLoaded: pullRequests.hasLoaded, error: pullRequests.error)
            )
        }
    }

    // MARK: - Commands

    /// Copilot → Pilot. Pilot validates every identifier against its
    /// own store before acting.
    public enum Command: Codable, Hashable, Sendable {
        /// Whether Pilot should stream its window as video. The native
        /// replica does not show it, so Copilot turns it off.
        case setMirroring(Bool)
        /// Which workspace and section the inspector shows; nil stops the
        /// repository polling Pilot runs on Copilot's behalf.
        case subscribeInspector(workspaceID: UUID?, tab: InspectorTab)
        case refreshInspector
        case markJobSeen(paneID: UUID)
        case setPinned(workspaceID: UUID, isPinned: Bool)
        case renameWorkspace(workspaceID: UUID, name: String)
        case addPane(workspaceID: UUID, kind: PaneKind)
        case closePane(workspaceID: UUID, paneID: UUID)
        /// Paste the "implement issue #N" prompt into the workspace's terminal.
        case sendIssuePrompt(workspaceID: UUID, issueNumber: Int)

        var isWithinBounds: Bool {
            switch self {
            case .renameWorkspace(_, let name): !name.isEmpty && name.count <= CopilotSync.maxNameLength
            case .sendIssuePrompt(_, let number): (1...9_999_999).contains(number)
            case .addPane(_, let kind): kind.canBeAddedRemotely
            default: true
            }
        }
    }

    // MARK: - Codec

    public static func encode(_ state: State) -> Data? { encoded(state.bounded, limit: maxStateBytes) }
    public static func encode(_ inspector: Inspector) -> Data? { encoded(inspector.bounded, limit: maxInspectorBytes) }
    public static func encode(_ command: Command) -> Data? {
        command.isWithinBounds ? encoded(command, limit: maxCommandBytes) : nil
    }

    public static func decodeState(_ data: Data) -> State? {
        guard let state: State = decoded(data, limit: maxStateBytes),
              state.version == State.schemaVersion, state == state.bounded else { return nil }
        return state
    }

    public static func decodeInspector(_ data: Data) -> Inspector? {
        guard let inspector: Inspector = decoded(data, limit: maxInspectorBytes), inspector == inspector.bounded else { return nil }
        return inspector
    }

    public static func decodeCommand(_ data: Data) -> Command? {
        guard let command: Command = decoded(data, limit: maxCommandBytes), command.isWithinBounds else { return nil }
        return command
    }

    private static func encoded<Value: Encodable>(_ value: Value, limit: Int) -> Data? {
        guard let data = try? JSONEncoder().encode(value), data.count <= limit else { return nil }
        return data
    }

    private static func decoded<Value: Decodable>(_ data: Data, limit: Int) -> Value? {
        guard !data.isEmpty, data.count <= limit else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }
}
