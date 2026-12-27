import Compression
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
    public static let maxDetailLength = 448
    public static let maxURLLength = 2_048

    private static let compressionMagic: UInt8 = 0x02
    private static let compressionThreshold = 1_024

    static func text(_ value: String, max: Int = maxNameLength) -> String {
        if value.utf8.count <= max { return value }
        return value.count <= max ? value : String(value.prefix(max))
    }

    static func optionalText(_ value: String?, max: Int = maxNameLength) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return text(value, max: max)
    }

    static func isValidText(_ value: String, max: Int = maxNameLength) -> Bool {
        value.utf8.count <= max || value.count <= max
    }

    static func isValidOptionalText(_ value: String?, max: Int = maxNameLength) -> Bool {
        guard let value else { return true }
        return !value.isEmpty && isValidText(value, max: max)
    }

    static func count(_ value: Int) -> Int { min(max(value, 0), 9_999) }

    static func isValidCount(_ value: Int) -> Bool {
        (0...9_999).contains(value)
    }

    static func fraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    static func isValidFraction(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value.isFinite && value >= 0 && value <= 1
    }

    static func epoch(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 32_503_680_000) : 0
    }

    static func isValidEpoch(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= 32_503_680_000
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
        public let droneName: String?
        public let droneStatus: String?
        public let isCollapsed: Bool
        /// Share of the workspace along its axis, 0...1.
        public let sizeFraction: Double?

        public init(id: UUID, kind: PaneKind, title: String, detail: String? = nil,
                    isCollapsed: Bool = false, sizeFraction: Double? = nil, droneName: String? = nil, droneStatus: String? = nil) {
            self.id = id
            self.kind = kind
            self.title = CopilotSync.text(title)
            self.detail = CopilotSync.optionalText(detail, max: CopilotSync.maxDetailLength)
            self.droneName = CopilotSync.optionalText(droneName, max: 80)
            self.droneStatus = CopilotSync.optionalText(droneStatus, max: 160)
            self.isCollapsed = isCollapsed
            self.sizeFraction = CopilotSync.fraction(sizeFraction)
        }

        var isWithinBounds: Bool {
            CopilotSync.isValidText(title)
                && CopilotSync.isValidOptionalText(detail, max: CopilotSync.maxDetailLength)
                && CopilotSync.isValidOptionalText(droneName, max: 80) && CopilotSync.isValidOptionalText(droneStatus, max: 160)
                && CopilotSync.isValidFraction(sizeFraction)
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

        var isWithinBounds: Bool {
            CopilotSync.isValidText(name)
                && CopilotSync.isValidOptionalText(branch)
                && CopilotSync.isValidCount(badgeCount)
                && CopilotSync.isValidCount(openTaskCount)
                && panes.count <= CopilotSync.maxPanesPerWorkspace
                && panes.allSatisfy(\.isWithinBounds)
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

        var isWithinBounds: Bool {
            CopilotSync.isValidText(name) && workspaceIDs.count <= CopilotSync.maxWorkspaces
        }
    }

    /// One top-level row of the unpinned sidebar list, in Pilot's order.
    public enum SidebarItem: Codable, Hashable, Sendable {
        case workspace(UUID)
        case group(Group)

        var isWithinBounds: Bool {
            switch self {
            case .workspace: true
            case .group(let group): group.isWithinBounds
            }
        }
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
        public let droneName: String?
        public let failed: Bool?
        public let harvestReady: Bool?
        /// Seconds since 1970 when the job entered `state`.
        public let since: Double

        public var id: UUID { paneID }
        public var needsAttention: Bool { state == .completed || failed == true || harvestReady == true || blocker != nil }
        public var statusText: String {
            if failed == true { return blocker ?? "Failed" }
            if harvestReady == true { return "Harvest ready" }
            return switch state {
            case .waiting: blocker ?? "Ready for input"
            case .working: "Working"
            case .completed: "Finished"
            }
        }

        public init(paneID: UUID, workspaceID: UUID, title: String, agentName: String,
                    state: JobState, blocker: String? = nil, since: Double, droneName: String? = nil, failed: Bool? = nil, harvestReady: Bool? = nil) {
            self.paneID = paneID
            self.workspaceID = workspaceID
            self.title = CopilotSync.text(title)
            self.agentName = CopilotSync.text(agentName)
            self.state = state
            self.droneName = CopilotSync.optionalText(droneName, max: 80)
            self.failed = failed
            self.harvestReady = harvestReady
            self.blocker = CopilotSync.optionalText(blocker)
            self.since = CopilotSync.epoch(since)
        }

        var isWithinBounds: Bool {
            CopilotSync.isValidText(title)
                && CopilotSync.isValidText(agentName) && CopilotSync.isValidOptionalText(droneName, max: 80)
                && CopilotSync.isValidOptionalText(blocker)
                && CopilotSync.isValidEpoch(since)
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
        public let prompts: [CompanionInteractivePrompt]?
        /// The workspace showing on Pilot; informational only.
        public let cockpitWorkspaceID: UUID?

        public init(workspaces: [Workspace] = [], sidebar: [SidebarItem] = [], jobs: [Job] = [],
                    cockpitWorkspaceID: UUID? = nil, prompts: [CompanionInteractivePrompt]? = nil) {
            version = Self.schemaVersion
            self.workspaces = Array(workspaces.prefix(CopilotSync.maxWorkspaces))
            self.sidebar = Array(sidebar.prefix(CopilotSync.maxWorkspaces + CopilotSync.maxGroups))
            self.jobs = Array(jobs.prefix(CopilotSync.maxJobs))
            self.cockpitWorkspaceID = cockpitWorkspaceID
            self.prompts = prompts.map { Array($0.filter(\.isWithinBounds).prefix(32)) }
        }

        public var attentionCount: Int { jobs.count(where: \.needsAttention) }
        public func workspace(_ id: UUID?) -> Workspace? { workspaces.first { $0.id == id } }

        var isWithinBounds: Bool {
            version == Self.schemaVersion
                && workspaces.count <= CopilotSync.maxWorkspaces
                && sidebar.count <= CopilotSync.maxWorkspaces + CopilotSync.maxGroups
                && jobs.count <= CopilotSync.maxJobs
                && workspaces.allSatisfy(\.isWithinBounds)
                && sidebar.allSatisfy(\.isWithinBounds)
                && jobs.allSatisfy(\.isWithinBounds)
                && (prompts?.count ?? 0) <= 32 && (prompts?.allSatisfy(\.isWithinBounds) ?? true)
        }

        var bounded: State {
            State(
                workspaces: workspaces.prefix(CopilotSync.maxWorkspaces).map { workspace in
                    Workspace(id: workspace.id, name: workspace.name, isPinned: workspace.isPinned, branch: workspace.branch,
                              badgeCount: workspace.badgeCount, openTaskCount: workspace.openTaskCount,
                              hasRepository: workspace.hasRepository, axis: workspace.axis,
                              panes: workspace.panes.prefix(CopilotSync.maxPanesPerWorkspace).map {
                                  Pane(id: $0.id, kind: $0.kind, title: $0.title, detail: $0.detail,
                                       isCollapsed: $0.isCollapsed, sizeFraction: $0.sizeFraction, droneName: $0.droneName, droneStatus: $0.droneStatus)
                              }, selectedPaneID: workspace.selectedPaneID)
                },
                sidebar: sidebar.prefix(CopilotSync.maxWorkspaces + CopilotSync.maxGroups).map { item in
                    guard case .group(let group) = item else { return item }
                    return .group(Group(id: group.id, name: group.name, workspaceIDs: group.workspaceIDs))
                },
                jobs: jobs.prefix(CopilotSync.maxJobs).map {
                    Job(paneID: $0.paneID, workspaceID: $0.workspaceID, title: $0.title, agentName: $0.agentName,
                        state: $0.state, blocker: $0.blocker, since: $0.since, droneName: $0.droneName, failed: $0.failed, harvestReady: $0.harvestReady)
                },
                cockpitWorkspaceID: cockpitWorkspaceID, prompts: prompts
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

        var isWithinBounds: Bool {
            CopilotSync.isValidText(name)
                && CopilotSync.isValidText(title, max: CopilotSync.maxDetailLength)
                && CopilotSync.isValidText(branch)
                && CopilotSync.isValidText(status, max: 32)
                && CopilotSync.isValidText(conclusion, max: 32)
                && CopilotSync.isValidText(duration, max: 32)
                && CopilotSync.isValidText(elapsed, max: 32)
                && CopilotSync.isValidText(url, max: CopilotSync.maxURLLength)
                && CopilotSync.isValidText(actor)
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

        var isWithinBounds: Bool {
            CopilotSync.isValidText(title, max: CopilotSync.maxDetailLength)
                && CopilotSync.isValidText(url, max: CopilotSync.maxURLLength)
                && assignees.count <= CopilotSync.maxAssignees
                && assignees.allSatisfy { CopilotSync.isValidText($0) }
                && CopilotSync.isValidText(age, max: 32)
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

        var isWithinBounds: Bool {
            CopilotSync.isValidText(title, max: CopilotSync.maxDetailLength)
                && CopilotSync.isValidText(url, max: CopilotSync.maxURLLength)
                && CopilotSync.isValidText(state, max: 32)
                && CopilotSync.isValidText(author)
                && CopilotSync.isValidText(branch)
                && CopilotSync.isValidText(elapsed, max: 32)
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

        var hasValidEnvelope: Bool {
            rows.count <= CopilotSync.maxInspectorRows
                && CopilotSync.isValidOptionalText(error, max: CopilotSync.maxDetailLength)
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

        var isWithinBounds: Bool {
            CopilotSync.isValidOptionalText(repositoryName)
                && actions.hasValidEnvelope && actions.rows.allSatisfy(\.isWithinBounds)
                && tasks.hasValidEnvelope && tasks.rows.allSatisfy(\.isWithinBounds)
                && pullRequests.hasValidEnvelope && pullRequests.rows.allSatisfy(\.isWithinBounds)
        }

        var bounded: Inspector {
            Inspector(
                workspaceID: workspaceID,
                repositoryName: repositoryName,
                actions: .init(rows: actions.rows.prefix(CopilotSync.maxInspectorRows).map {
                    ActionRun(id: $0.id, name: $0.name, title: $0.title, branch: $0.branch, status: $0.status,
                              conclusion: $0.conclusion, duration: $0.duration, elapsed: $0.elapsed, url: $0.url, actor: $0.actor)
                }, isLoading: actions.isLoading, hasLoaded: actions.hasLoaded, error: actions.error),
                tasks: .init(rows: tasks.rows.prefix(CopilotSync.maxInspectorRows).map {
                    Issue(number: $0.number, title: $0.title, url: $0.url, assignees: $0.assignees, age: $0.age)
                }, isLoading: tasks.isLoading, hasLoaded: tasks.hasLoaded, error: tasks.error),
                pullRequests: .init(rows: pullRequests.rows.prefix(CopilotSync.maxInspectorRows).map {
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
        case droneAction(CompanionDroneAction)
        case replyToPrompt(id: UUID, option: Int)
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
            case .replyToPrompt(_, let option): (0..<32).contains(option)
            case .renameWorkspace(_, let name): !name.isEmpty && CopilotSync.isValidText(name)
            case .sendIssuePrompt(_, let number): (1...9_999_999).contains(number)
            case .addPane(_, let kind): kind.canBeAddedRemotely
            default: true
            }
        }
    }

    // MARK: - Codec

    public static func encode(_ state: State) -> Data? {
        encoded(state.isWithinBounds ? state : state.bounded, limit: maxStateBytes)
    }

    public static func encode(_ inspector: Inspector) -> Data? {
        encoded(inspector.isWithinBounds ? inspector : inspector.bounded, limit: maxInspectorBytes)
    }

    public static func encode(_ command: Command) -> Data? {
        command.isWithinBounds ? encoded(command, limit: maxCommandBytes) : nil
    }

    public static func decodeState(_ data: Data) -> State? {
        guard let state: State = decoded(data, limit: maxStateBytes), state.isWithinBounds else { return nil }
        return state
    }

    public static func decodeInspector(_ data: Data) -> Inspector? {
        guard let inspector: Inspector = decoded(data, limit: maxInspectorBytes), inspector.isWithinBounds else { return nil }
        return inspector
    }

    public static func decodeCommand(_ data: Data) -> Command? {
        guard let command: Command = decoded(data, limit: maxCommandBytes), command.isWithinBounds else { return nil }
        return command
    }

    private static func encoded<Value: Encodable>(_ value: Value, limit: Int) -> Data? {
        guard let raw = CopilotSyncCodecPool.shared.encode(value), raw.count <= limit else { return nil }
        if raw.count > compressionThreshold,
           let compressed = CopilotSyncCodecPool.shared.compressLZFSE(raw) {
            return compressed
        }
        return raw
    }

    private static func decoded<Value: Decodable>(_ data: Data, limit: Int) -> Value? {
        guard !data.isEmpty, data.count <= limit else { return nil }
        let jsonData: Data
        if data[data.startIndex] == compressionMagic {
            guard let decompressed = CopilotSyncCodecPool.shared.decompressLZFSE(data, limit: limit) else {
                return nil
            }
            jsonData = decompressed
        } else {
            jsonData = data
        }
        return CopilotSyncCodecPool.shared.decode(Value.self, from: jsonData)
    }
}

private final class CopilotSyncScratchBuffer {
    let pointer: UnsafeMutableRawPointer

    init(byteCount: Int) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: max(1, byteCount), alignment: 16)
    }

    deinit {
        pointer.deallocate()
    }
}

private final class CopilotSyncCodecPool: @unchecked Sendable {
    static let shared = CopilotSyncCodecPool()
    private static let maxPooled = 4
    private static let compressionMagic: UInt8 = 0x02
    private static let headerBytes = 5

    private let lock = NSLock()
    private var encoders: [JSONEncoder] = []
    private var decoders: [JSONDecoder] = []
    private var encodeScratch: [CopilotSyncScratchBuffer] = []
    private var decodeScratch: [CopilotSyncScratchBuffer] = []

    func encode<Value: Encodable>(_ value: Value) -> Data? {
        let encoder: JSONEncoder
        lock.lock()
        encoder = encoders.popLast() ?? JSONEncoder()
        lock.unlock()

        defer {
            lock.lock()
            if encoders.count < Self.maxPooled {
                encoders.append(encoder)
            }
            lock.unlock()
        }
        return try? encoder.encode(value)
    }

    func decode<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        let decoder: JSONDecoder
        lock.lock()
        decoder = decoders.popLast() ?? JSONDecoder()
        lock.unlock()

        defer {
            lock.lock()
            if decoders.count < Self.maxPooled {
                decoders.append(decoder)
            }
            lock.unlock()
        }
        return try? decoder.decode(type, from: data)
    }

    func compressLZFSE(_ raw: Data) -> Data? {
        let rawCount = raw.count
        guard rawCount > 0, rawCount <= Int(UInt32.max) else { return nil }

        let scratch: CopilotSyncScratchBuffer
        lock.lock()
        scratch = encodeScratch.popLast()
            ?? CopilotSyncScratchBuffer(byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
        lock.unlock()
        defer {
            lock.lock()
            if encodeScratch.count < Self.maxPooled {
                encodeScratch.append(scratch)
            }
            lock.unlock()
        }

        var out = Data(count: Self.headerBytes + rawCount)
        out[0] = Self.compressionMagic
        var len = UInt32(rawCount).littleEndian
        withUnsafeBytes(of: &len) { lenBytes in
            out.replaceSubrange(1..<Self.headerBytes, with: lenBytes)
        }

        let written: Int = out.withUnsafeMutableBytes { dstBuf in
            raw.withUnsafeBytes { srcBuf in
                guard let dstBase = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_encode_buffer(
                    dstBase.advanced(by: Self.headerBytes), rawCount,
                    srcBase, rawCount,
                    scratch.pointer,
                    COMPRESSION_LZFSE
                )
            }
        }
        guard written > 0, written + Self.headerBytes < rawCount else { return nil }
        out.count = Self.headerBytes + written
        return out
    }

    func decompressLZFSE(_ data: Data, limit: Int) -> Data? {
        guard data.count > Self.headerBytes, data[data.startIndex] == Self.compressionMagic else { return nil }
        let expectedSize: Int = data.withUnsafeBytes { buf in
            guard buf.count >= Self.headerBytes else { return 0 }
            var value: UInt32 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: buf[1..<Self.headerBytes]))
            }
            return Int(UInt32(littleEndian: value))
        }
        guard expectedSize > 0, expectedSize <= limit else { return nil }

        let scratch: CopilotSyncScratchBuffer
        lock.lock()
        scratch = decodeScratch.popLast()
            ?? CopilotSyncScratchBuffer(byteCount: compression_decode_scratch_buffer_size(COMPRESSION_LZFSE))
        lock.unlock()
        defer {
            lock.lock()
            if decodeScratch.count < Self.maxPooled {
                decodeScratch.append(scratch)
            }
            lock.unlock()
        }

        var out = Data(count: expectedSize + 1)
        let written: Int = out.withUnsafeMutableBytes { dstBuf in
            data.withUnsafeBytes { srcBuf in
                guard let dstBase = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_decode_buffer(
                    dstBase, expectedSize + 1,
                    srcBase.advanced(by: Self.headerBytes), data.count - Self.headerBytes,
                    scratch.pointer,
                    COMPRESSION_LZFSE
                )
            }
        }
        guard written == expectedSize else { return nil }
        out.count = expectedSize
        return out
    }
}
