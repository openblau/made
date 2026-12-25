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

// MARK: - Moving a pane

@MainActor
extension Pane {
    var runTarget: TerminalRunTarget {
        guard terminalDestination.kind == .drone, let id = terminalDestination.droneID else { return commandRoute }
        return TerminalRunTargetStore.isSmart(paneID: self.id) ? .smart : .drone(id)
    }

    var commandRoute: TerminalRunTarget {
        guard let id = TerminalRunTargetStore.route(paneID: id)?.droneID else { return .local }
        return TerminalRunTargetStore.isSmart(paneID: self.id) ? .smart : .drone(id)
    }

    var runTargetName: String? { terminalDestination.droneName ?? TerminalRunTargetStore.route(paneID: id)?.name }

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
    /// Applies a choice from the Run On menu. Only where the terminal's
    /// commands run changes; its shell and any agent in it keep going here.
    static func select(_ target: TerminalRunTarget, for pane: Pane, store: DroneStore = .shared, router: CommandRouter = .shared) {
        guard pane.kind == .terminal else { return }
        let route: (droneID: UUID, name: String)?
        switch target {
        case .local:
            route = nil
        case .smart:
            guard let choice = store.smartCandidate(for: pane.workspace) else { return }
            route = (choice.id, choice.name)
        case .drone(let id):
            guard let record = store.records.first(where: { $0.id == id }) else { return }
            route = (id, record.name)
        }
        let commit = { @MainActor in
            // A pane opened as a Drone's own terminal becomes a local one.
            if pane.terminalDestination.kind == .drone { pane.moveTerminal(to: .local) }
            TerminalRunTargetStore.setSmart(target == .smart, paneID: pane.id)
            apply(route, paneID: pane.id, router: router)
            guard let route else { return }
            if let folder = pane.workspace?.effectiveRootPath { copyProject(folder, to: route, store: store, router: router) }
            DroneUsageHistory.record(droneID: route.droneID, project: pane.workspace?.effectiveRootPath)
            Task { await prepareShell(of: pane, name: route.name) }
        }
        guard pane.terminalDestination.kind == .drone else { return commit() }
        Task { await TerminalCloseConfirmation.perform(panes: [pane], confirm: confirmLeaving, action: commit) }
    }

    /// Where one command from a pane goes, decided when it starts.
    static func decide(paneID: UUID, store: DroneStore = .shared, router: CommandRouter = .shared) -> CommandRouteDecision {
        guard var route = TerminalRunTargetStore.route(paneID: paneID) else { return .local }
        let isSmart = TerminalRunTargetStore.isSmart(paneID: paneID)
        if isSmart, !store.canRun(on: route.droneID) {
            guard let choice = store.smartCandidate(for: nil) else {
                return .here("No Drone is available, so commands run on this Mac for now.")
            }
            route = (choice.id, choice.name)
            apply(route, paneID: paneID, router: router)
        }
        guard store.canRun(on: route.droneID) else {
            return .refused("\(route.name) isn't available. Choose another Mac under Run on, or Local.")
        }
        guard store.supportsPipes(route.droneID) else {
            return .refused("\(route.name) needs Drone 0.0.7 or later. Run this there: \(AgentChatDroneRun.updateCommand)")
        }
        return .drone(target(route, isSmart: isSmart, store: store))
    }

    /// Sends the project ahead, so the first command does not wait for all of it.
    static func copyProject(
        _ folder: String, to route: (droneID: UUID, name: String), store: DroneStore = .shared, router: CommandRouter = .shared
    ) {
        guard store.canRun(on: route.droneID), store.supportsPipes(route.droneID) else { return }
        router.prepareCopy(of: folder, on: target(route, isSmart: false, store: store))
    }

    private static func target(_ route: (droneID: UUID, name: String), isSmart: Bool, store: DroneStore) -> CommandRouteTarget {
        let id = route.droneID
        return CommandRouteTarget(id: id, name: route.name, isSmart: isSmart) { [weak store] in await store?.pipeClient(for: id) }
    }

    static func apply(_ route: (droneID: UUID, name: String)?, paneID: UUID, router: CommandRouter = .shared) {
        TerminalRunTargetStore.setRoute(route, paneID: paneID)
        router.setDestination(route?.name, paneID: paneID)
        NotificationCenter.default.post(name: .terminalDestinationDidChange, object: paneID)
    }

    /// Terminals opened before Pilot could route have to load its helper once.
    private static func prepareShell(of pane: Pane, name: String) async {
        guard let session = pane.terminalSession as? LocalTerminalSession,
              await PersistentTerminalSession.isMissing("PILOT_PANE", sessionName: session.persistentSessionName) else { return }
        guard await session.foregroundActivity(unavailableActivity: .running) == .idle else {
            let alert = NSAlert()
            alert.messageText = "Restart What's Running in This Terminal"
            alert.informativeText = "It started before this terminal could send commands to \(name), so its commands still run on this Mac. "
                + "Quit it, then choose \(name) again. To continue a Claude conversation, run claude --continue."
            if let window = NSApp.keyWindow { await alert.beginSheetModal(for: window) } else { alert.runModal() }
            return
        }
        guard await session.send(.literal(CommandRouteTools.loadCommand(paneID: pane.id))), await session.send(.enter) else { return }
        await PersistentTerminalSession.setEnvironment("PILOT_PANE", pane.id.uuidString.lowercased(), sessionName: session.persistentSessionName)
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
        for name in [Notification.Name.terminalDestinationDidChange, .cockpitUIZoomDidChange, .droneCopyProgressDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { NotificationCenter.default.removeObserver(self) }

    /// A pull-down draws its first item as the button's title.
    @objc func refresh() {
        var (title, symbol) = presentation
        var help = "Run on: \(title)"
        if selection() != .local, let progress = DroneCopyStatus.shared.progress(drone: droneName(), folder: workspace()?.effectiveRootPath) {
            help = "Copying this project to \(droneName() ?? "the Drone"): \(progress.summary())"
            title += " · \(progress.percent)%"
        }
        font = PilotTypography.font(size: 12, weight: .medium)
        let item = NSMenuItem(title: showsTitle ? title : "", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        if let menu {
            if menu.items.isEmpty { menu.addItem(item) } else {
                menu.removeItem(at: 0)
                menu.insertItem(item, at: 0)
            }
        }
        toolTip = help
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
