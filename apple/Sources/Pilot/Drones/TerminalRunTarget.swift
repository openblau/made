import AppKit
import SwiftData

extension Notification.Name {
    /// Posted with the pane ID after a terminal pane moves between this Mac
    /// and a Drone, or to another Drone.
    static let terminalDestinationDidChange = Notification.Name("terminalDestinationDidChange")
}

/// Where a pane runs its commands. Smart is a preference; the Drone it picked
/// is the pane's persisted `TerminalDestination`, like an explicit choice.
enum TerminalRunTarget: Equatable, Sendable {
    case local
    case smart
    case drone(UUID)
}

/// When each Drone last ran a terminal, overall and per project folder.
struct DroneUsageHistory: Codable, Equatable {
    static let defaultsKey = "terminal.droneUsage"
    static let maximumProjects = 64

    private(set) var drones: [String: Date] = [:]
    private(set) var projects: [String: [String: Date]] = [:]

    static func load(defaults: UserDefaults = .standard) -> DroneUsageHistory {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
    }

    static func record(droneID: UUID, project: String?, at date: Date = Date(), defaults: UserDefaults = .standard) {
        var history = load(defaults: defaults)
        history.record(droneID: droneID, project: project, at: date)
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: defaultsKey) }
    }

    mutating func record(droneID: UUID, project: String?, at date: Date) {
        Self.insert(droneID, at: date, into: &drones)
        guard let project, !project.isEmpty else { return }
        Self.insert(droneID, at: date, into: &projects[project, default: [:]])
        while projects.count > Self.maximumProjects,
              let oldest = projects.min(by: { Self.latest($0.value) < Self.latest($1.value) })?.key {
            projects.removeValue(forKey: oldest)
        }
    }

    func lastUsed(_ droneID: UUID) -> Date? { drones[droneID.uuidString] }
    func lastUsed(_ droneID: UUID, project: String?) -> Date? {
        project.flatMap { projects[$0]?[droneID.uuidString] }
    }

    private static func insert(_ droneID: UUID, at date: Date, into uses: inout [String: Date]) {
        uses[droneID.uuidString] = date
        while uses.count > DroneLimits.maxPairedWorkers, let oldest = uses.min(by: { $0.value < $1.value })?.key {
            uses.removeValue(forKey: oldest)
        }
    }

    private static func latest(_ uses: [String: Date]) -> Date { uses.values.max() ?? .distantPast }
}

/// Smart's ordering: a free Drone first, then one that has this project, then
/// the one used most recently, then the fleet's own speed ranking.
struct DroneSmartCandidate: Equatable {
    var id: UUID
    var name: String
    var isConnected: Bool
    var status: DroneMachineStatus?
    /// A synced worktree for this project is recorded on the Drone.
    var hasProject = false
    var lastUsedForProject: Date?
    var lastUsed: Date?
    var fleetRank = Int.max

    static func choose(from candidates: [DroneSmartCandidate]) -> DroneSmartCandidate? {
        candidates.filter { $0.isConnected && $0.status != .draining }.min { $0.precedes($1) }
    }

    private func precedes(_ other: DroneSmartCandidate) -> Bool {
        if isFree != other.isFree { return isFree }
        if hasProject != other.hasProject { return hasProject }
        let project = (lastUsedForProject ?? .distantPast, other.lastUsedForProject ?? .distantPast)
        if project.0 != project.1 { return project.0 > project.1 }
        let used = (lastUsed ?? .distantPast, other.lastUsed ?? .distantPast)
        if used.0 != used.1 { return used.0 > used.1 }
        if fleetRank != other.fleetRank { return fleetRank < other.fleetRank }
        if name != other.name { return name < other.name }
        return id.uuidString < other.id.uuidString
    }

    /// Workers without fleet heartbeats report no status; treat them as free.
    private var isFree: Bool { status == nil || status == .idle }
}

@MainActor
extension DroneStore {
    func smartCandidate(for workspace: Workspace?, usage: DroneUsageHistory = .load()) -> DroneSmartCandidate? {
        let project = workspace?.effectiveRootPath
        let keys = Set([workspace?.id.uuidString.lowercased(), project.map { ($0 as NSString).lastPathComponent }]
            .compactMap { $0 })
        let hosts = Set(worktreeRecords.filter { keys.contains($0.key) }.map(\.value.droneHostname))
        let ranks = Dictionary(rankedFleetNodes().enumerated().map { ($0.element.droneId, $0.offset) },
                               uniquingKeysWith: { first, _ in first })
        return DroneSmartCandidate.choose(from: records.map { record in
            DroneSmartCandidate(
                id: record.id, name: record.name,
                isConnected: states[record.id]?.isConnected == true,
                status: machineStatuses[record.id],
                hasProject: hosts.contains(record.fleetHostname),
                lastUsedForProject: usage.lastUsed(record.id, project: project),
                lastUsed: usage.lastUsed(record.id),
                fleetRank: ranks[record.id] ?? .max
            )
        })
    }

    /// Shown beside a Drone that cannot take a command now, or is busy.
    func runTargetNote(for id: UUID) -> String? {
        guard states[id]?.isConnected == true else { return "Offline" }
        return switch machineStatuses[id] {
        case .busy: "Busy"
        case .syncing: "Syncing"
        case .draining: "Draining"
        case .idle, nil: nil
        }
    }

    func canRun(on id: UUID) -> Bool {
        states[id]?.isConnected == true && machineStatuses[id] != .draining
    }
}

// MARK: - Shell text

enum DroneShellCommand {
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// Drone shells start in the worker's workspace folder. Enter the project
    /// there when a folder of the same name exists; otherwise stay put.
    static func enterProject(rootPath: String?) -> String? {
        guard let name = rootPath.map({ ($0 as NSString).lastPathComponent }),
              !name.isEmpty, name != "/", name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let folder = quoted("./" + name)
        return "[ -d \(folder) ] && cd \(folder)"
    }
}

extension ChatAgent {
    /// Starts this agent's own terminal interface, with `prompt` as its first
    /// message when the CLI accepts one.
    func terminalCommand(prompt: String) -> (command: String, includesPrompt: Bool) {
        let executable = launchPlan.wrappedCLI?.name ?? launchPlan.executableName
        // The text is typed into a shell, where Tab completes and other
        // control characters act as keys.
        let text = String(String.UnicodeScalarView(prompt
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\t", with: "    ")
            .unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return (executable, false) }
        // A leading space keeps "-text" from being read as an option.
        let argument = DroneShellCommand.quoted(text.hasPrefix("-") ? " " + text : text)
        switch self {
        case .claude, .codex, .cursor, .grok: return ("\(executable) \(argument)", true)
        case .gemini: return ("\(executable) -i \(argument)", true)
        case .kimi: return (executable, false)
        }
    }
}

// MARK: - Moving a pane

@MainActor
extension Pane {
    var runTarget: TerminalRunTarget {
        guard terminalDestination.kind == .drone, let droneID = terminalDestination.droneID else { return .local }
        return TerminalRunTargetStore.isSmart(paneID: self.id) ? .smart : .drone(droneID)
    }

    /// Moves this terminal to another destination. A local tmux session keeps
    /// running and is reattached when the pane returns to this Mac; a Drone
    /// session is closed. Callers confirm first when a Drone session is busy.
    @discardableResult
    func moveTerminal(
        to destination: TerminalDestination,
        provider: TerminalSessionProvider = .shared,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let previous = terminalDestination
        guard kind == .terminal, destination.isValid, destination.ownership != previous.ownership else { return false }
        let session = provider.session(for: self)
        apply(destination)
        guard modelContext?.saveReporting(operation: "Moving terminal") ?? true else {
            apply(previous)
            return false
        }
        startFreshRemoteSession(replacing: session, provider: provider, defaults: defaults)
        TerminalRunTargetStore.setParkedLocalSession(
            destination.kind == .drone
                && (previous.kind == .local || TerminalRunTargetStore.hasParkedLocalSession(paneID: id, defaults: defaults)),
            paneID: id, defaults: defaults
        )
        NotificationCenter.default.post(name: .terminalDestinationDidChange, object: id)
        return true
    }

    /// Replaces a Drone session that has ended with a new shell on that Drone.
    func restartRemoteTerminal(provider: TerminalSessionProvider = .shared, defaults: UserDefaults = .standard) {
        guard terminalDestination.kind == .drone else { return }
        let session = provider.session(for: self)
        terminalRemoteSessionIDRaw = nil
        _ = modelContext?.saveReporting(operation: "Restarting Drone terminal")
        startFreshRemoteSession(replacing: session, provider: provider, defaults: defaults)
        NotificationCenter.default.post(name: .terminalDestinationDidChange, object: id)
    }

    private func startFreshRemoteSession(
        replacing session: any PilotTerminalSession, provider: TerminalSessionProvider, defaults: UserDefaults
    ) {
        provider.invalidate(paneID: id, session: session)
        if session.identity.ownership.kind == .drone { Task { _ = await session.close() } }
        TerminalRunTargetStore.renewRequestID(paneID: id, defaults: defaults)
    }

    private func apply(_ destination: TerminalDestination) {
        let isDrone = destination.kind == .drone
        terminalDestinationRaw = isDrone ? destination.kind.rawValue : nil
        terminalDroneIDRaw = isDrone ? destination.droneID?.uuidString : nil
        terminalRemoteSessionIDRaw = isDrone ? destination.remoteSessionID?.uuidString : nil
        terminalDroneNameRaw = isDrone ? destination.droneName : nil
    }
}

@MainActor
enum DroneRunTargets {
    /// Applies a choice from the Run On menu.
    static func select(_ target: TerminalRunTarget, for pane: Pane, store: DroneStore = .shared) {
        guard pane.kind == .terminal else { return }
        let destination: TerminalDestination
        switch target {
        case .local:
            destination = .local
        case .smart:
            guard let choice = store.smartCandidate(for: pane.workspace) else { return }
            destination = .drone(droneID: choice.id, name: choice.name)
        case .drone(let id):
            guard let record = store.records.first(where: { $0.id == id }) else { return }
            destination = .drone(droneID: id, name: record.name)
        }
        let commit = { @MainActor in
            TerminalRunTargetStore.setSmart(target == .smart, paneID: pane.id)
            if pane.moveTerminal(to: destination) {
                if let droneID = destination.droneID { Task { await start(pane, on: droneID) } }
            } else {
                NotificationCenter.default.post(name: .terminalDestinationDidChange, object: pane.id)
            }
        }
        // Leaving this Mac keeps the local session, so only a Drone session
        // that is about to close needs the busy check.
        guard pane.terminalDestination.kind == .drone, pane.terminalDestination.ownership != destination.ownership else {
            return commit()
        }
        Task { await TerminalCloseConfirmation.perform(panes: [pane], confirm: confirmLeaving, action: commit) }
    }

    /// Smart chooses again before a run when its Drone has gone away.
    static func refreshSmartTarget(for pane: Pane, store: DroneStore = .shared) async {
        guard pane.runTarget == .smart, let current = pane.terminalDestination.droneID, !store.canRun(on: current),
              let choice = store.smartCandidate(for: pane.workspace), choice.id != current else { return }
        if pane.moveTerminal(to: .drone(droneID: choice.id, name: choice.name)) { await start(pane, on: choice.id) }
    }

    private static func start(_ pane: Pane, on droneID: UUID) async {
        let root = pane.workspace?.effectiveRootPath
        guard (try? await pane.restoreTerminalSession()) != nil,
              pane.terminalDestination.droneID == droneID else { return }
        DroneUsageHistory.record(droneID: droneID, project: root)
        guard let enter = DroneShellCommand.enterProject(rootPath: root) else { return }
        _ = await pane.terminalSession.send(.bytes(Data((" " + enter + "\r").utf8)))
    }

    private static func confirmLeaving(_ panes: [Pane]) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "End Drone Session?"
        alert.informativeText = "A command may still be running on \(panes.first?.terminalDestination.droneName ?? "this Drone"). "
            + "Moving this terminal ends it, and any work in progress may be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "End Session")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].hasDestructiveAction = true
        if let window = NSApp.keyWindow {
            return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
        }
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: Agent handoff

    enum HandoffFailure: Error, Equatable {
        case attachments, tooLong, unavailable(String), notStarted(String)

        var message: String {
            switch self {
            case .attachments: "Attachments stay on this Mac. Remove them to run this on a Drone."
            case .tooLong: "This message is too long to send to a Drone. Shorten it and try again."
            case .unavailable(let name): "\(name) isn't available right now."
            case .notStarted(let name): "Couldn't start the agent on \(name). Check the new terminal for details."
            }
        }
    }

    /// Opens a terminal on the chosen Drone beside a chat pane and starts the
    /// same agent there. Returns whether the draft went with it.
    static func handOff(
        agent: ChatAgent, draft: String, hasAttachments: Bool, to target: TerminalRunTarget, from pane: Pane,
        store: DroneStore = .shared
    ) async -> Result<Bool, HandoffFailure> {
        guard let workspace = pane.workspace else { return .failure(.unavailable("This workspace")) }
        let drone: (id: UUID, name: String)
        switch target {
        case .local: return .success(false)
        case .smart:
            guard let choice = store.smartCandidate(for: workspace) else { return .failure(.unavailable("A Drone")) }
            drone = (choice.id, choice.name)
        case .drone(let id):
            let name = store.records.first { $0.id == id }?.name ?? "That Drone"
            guard store.canRun(on: id) else { return .failure(.unavailable(name)) }
            drone = (id, name)
        }
        guard !hasAttachments else { return .failure(.attachments) }
        return await openAgent(agent, draft: draft, on: drone, isSmart: target == .smart, in: workspace, beside: pane)
    }

    /// The handoff once a Drone is chosen.
    static func openAgent(
        _ agent: ChatAgent, draft: String, on drone: (id: UUID, name: String), isSmart: Bool,
        in workspace: Workspace, beside pane: Pane,
        provider: TerminalSessionProvider = .shared, defaults: UserDefaults = .standard
    ) async -> Result<Bool, HandoffFailure> {
        let root = workspace.effectiveRootPath
        let launch = agent.terminalCommand(prompt: draft)
        let command = [DroneShellCommand.enterProject(rootPath: root), launch.command].compactMap { $0 }.joined(separator: "; ")
        guard command.utf8.count <= DroneTerminalConfiguration().maximumFastCommandBytes else { return .failure(.tooLong) }

        let terminal = workspace.addPane(kind: .terminal, side: .right,
                                         terminalDestination: .drone(droneID: drone.id, name: drone.name))
        TerminalRunTargetStore.setSmart(isSmart, paneID: terminal.id, defaults: defaults)
        // The chat pane is mounted, so its workspace lays out the new pane.
        NotificationCenter.default.post(name: .terminalDestinationDidChange, object: pane.id)
        guard (try? await provider.restore(pane: terminal)) != nil else { return .failure(.notStarted(drone.name)) }
        let session = provider.session(for: terminal)
        // A fast command interrupts whatever is running; let the shell's own
        // startup files finish first.
        for _ in 0..<25 where await session.foregroundActivity(unavailableActivity: .running) == .running {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard await session.runFastCommand(command) else { return .failure(.notStarted(drone.name)) }
        DroneUsageHistory.record(droneID: drone.id, project: root, defaults: defaults)
        return .success(launch.includesPrompt)
    }
}

// MARK: - Menu

/// The Run On dropdown: Local, Smart, then every paired Drone.
@MainActor
final class DroneRunTargetButton: NSPopUpButton, NSMenuDelegate {
    var selection: () -> TerminalRunTarget
    var onPick: (TerminalRunTarget) -> Void
    private let store: DroneStore
    private let droneName: () -> String?
    private let workspace: () -> Workspace?
    var showsTitle = true { didSet { if oldValue != showsTitle { refresh() } } }

    init(
        store: DroneStore = .shared,
        workspace: @escaping () -> Workspace?,
        selection: @escaping () -> TerminalRunTarget,
        droneName: @escaping () -> String? = { nil },
        onPick: @escaping (TerminalRunTarget) -> Void
    ) {
        self.store = store
        self.workspace = workspace
        self.selection = selection
        self.droneName = droneName
        self.onPick = onPick
        super.init(frame: .zero, pullsDown: true)
        isBordered = false
        imagePosition = .imageLeading
        lineBreakMode = .byTruncatingTail
        (cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        setAccessibilityIdentifier("terminal.run-target")
        let menu = NSMenu()
        menu.delegate = self
        self.menu = menu
        refresh()
        for name in [Notification.Name.terminalDestinationDidChange, .cockpitUIZoomDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { NotificationCenter.default.removeObserver(self) }

    /// A pull-down draws its first item as the button's title.
    @objc func refresh() {
        let (title, symbol) = presentation
        font = PilotTypography.font(size: 12, weight: .medium)
        let item = NSMenuItem(title: showsTitle ? title : "", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        if let menu {
            if menu.items.isEmpty { menu.addItem(item) } else {
                menu.removeItem(at: 0)
                menu.insertItem(item, at: 0)
            }
        }
        toolTip = "Run on: \(title)"
        setAccessibilityLabel("Run on")
        setAccessibilityValue(title)
        invalidateIntrinsicContentSize()
    }

    private var presentation: (title: String, symbol: String) {
        switch selection() {
        case .local: ("Local", "laptopcomputer")
        case .smart: ("Smart · \(droneName() ?? "Drone")", "sparkles")
        case .drone: (droneName() ?? "Drone", "macmini")
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        targetItems().forEach(menu.addItem)
    }

    func targetItems() -> [NSMenuItem] {
        let current = selection()
        func item(_ title: String, _ symbol: String, _ target: TerminalRunTarget, enabled: Bool) -> NSMenuItem {
            let item = ShellMenuItem(title, enabledWhen: { enabled }) { [weak self] in self?.onPick(target) }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.state = current == target ? .on : .off
            return item
        }
        let smart = store.smartCandidate(for: workspace())
        var items = [
            item("Local", "laptopcomputer", .local, enabled: true),
            item("Smart" + (smart.map { " — \($0.name)" } ?? " — No Drone Available"), "sparkles", .smart, enabled: smart != nil),
            .separator(),
        ]
        if store.records.isEmpty {
            let empty = NSMenuItem(title: "No Paired Drones", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            items.append(empty)
        }
        for record in store.records {
            let note = store.runTargetNote(for: record.id).map { " — \($0)" } ?? ""
            items.append(item(record.name + note, "macmini", .drone(record.id), enabled: store.canRun(on: record.id)))
        }
        return items
    }
}
