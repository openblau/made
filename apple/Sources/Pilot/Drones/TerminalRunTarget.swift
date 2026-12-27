import AppKit
import SwiftData

extension Notification.Name {
    static let smartCommandPlacementChanged = Notification.Name("smartCommandPlacementChanged")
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

    @MainActor private static var cachedData: Data?
    @MainActor private static var cached = DroneUsageHistory()

    @MainActor static func load(defaults: UserDefaults = .standard) -> DroneUsageHistory {
        let data = defaults.data(forKey: defaultsKey)
        if data != cachedData {
            cachedData = data
            cached = data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
        }
        return cached
    }

    @MainActor static func record(droneID: UUID, project: String?, at date: Date = Date(), defaults: UserDefaults = .standard) {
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

/// Prefer the least loaded Drone in the best available status group: fewest
/// of this Mac's lanes, then fewest jobs. Break ties by project, recent use,
/// then the fleet's speed ranking.
struct DroneSmartCandidate: Equatable {
    var id: UUID
    var name: String
    var isConnected: Bool
    var status: DroneMachineStatus?
    /// Project folders this Mac has in use on the Drone.
    var lanes = 0
    var availableSlots: Int?
    var jobs = 0
    /// CPU percentage for the picker only. Smart routing uses job counts.
    var cpu: Int?
    /// A synced worktree for this project is recorded on the Drone.
    var hasProject = false
    var lastUsedForProject: Date?
    var lastUsed: Date?
    var fleetRank = Int.max
    var maxSlots: Int?
    var assignments = 0
    var isHome = false
    var unavailableReason: String?

    static func choose(from candidates: [DroneSmartCandidate]) -> DroneSmartCandidate? {
        candidates.filter { $0.isConnected && $0.status != .draining && ($0.availableSlots ?? 1) > 0 }.min { $0.precedes($1) }
    }

    private func precedes(_ other: DroneSmartCandidate) -> Bool {
        if isFree != other.isFree { return isFree }
        if lanes != other.lanes { return lanes < other.lanes }
        if jobs != other.jobs { return jobs < other.jobs }
        if assignments != other.assignments { return assignments < other.assignments }
        if isHome != other.isHome { return isHome }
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
    private var isFree: Bool { availableSlots.map { $0 > 0 } ?? (status == nil || status == .idle) }
}

@MainActor
extension DroneStore {
    func smartCandidate(
        for workspace: Workspace?, usage: DroneUsageHistory = .load(), router: CommandRouter = .shared, now: Date = Date()
    ) -> DroneSmartCandidate? {
        DroneSmartCandidate.choose(from: smartCandidates(for: workspace, usage: usage, router: router, now: now))
    }

    func smartCandidates(
        for workspace: Workspace?, usage: DroneUsageHistory = .load(), router: CommandRouter = .shared,
        chats: AgentChatRegistry = .shared, now: Date = Date()
    ) -> [DroneSmartCandidate] {
        let project = workspace?.effectiveRootPath
        let keys = Set([workspace?.id.uuidString.lowercased(), project.map { ($0 as NSString).lastPathComponent },
                        project.map { DroneEnvironmentPolicy.workspaceUUID($0).uuidString.lowercased() }]
            .compactMap { $0 })
        return candidates(project: project, keys: keys, usage: usage, router: router, chats: chats, now: now)
    }

    /// The Drone for a new lane: a worktree or project folder no Drone has yet.
    func smartCandidate(
        forRoot root: String, usage: DroneUsageHistory = .load(), router: CommandRouter = .shared,
        now: Date = Date(), eligible: (UUID) -> Bool = { _ in true }
    ) -> DroneSmartCandidate? {
        DroneSmartCandidate.choose(from: candidates(project: root, keys: [(root as NSString).lastPathComponent], usage: usage,
                                                    router: router, chats: .shared, now: now).filter { eligible($0.id) })
    }

    private func candidates(
        project: String?, keys: Set<String>, usage: DroneUsageHistory, router: CommandRouter, chats: AgentChatRegistry, now: Date
    ) -> [DroneSmartCandidate] {
        let hosts = Set(worktreeRecords.filter { keys.contains($0.key) }.map(\.value.droneHostname))
        let ranks = Dictionary(rankedFleetNodes().enumerated().map { ($0.element.droneId, $0.offset) },
                               uniquingKeysWith: { first, _ in first })
        return records.map { record in
            DroneSmartCandidate(
                id: record.id, name: record.name,
                isConnected: states[record.id]?.isConnected == true,
                status: machineStatuses[record.id],
                lanes: router.lanes.held(on: record.id, now: now),
                availableSlots: fleetSlotCapacity(on: record.id),
                jobs: runningJobs(on: record.id, router: router, chats: chats),
                cpu: fleetCPUPercent(on: record.id),
                hasProject: hosts.contains(record.fleetHostname),
                lastUsedForProject: usage.lastUsed(record.id, project: project),
                lastUsed: usage.lastUsed(record.id),
                fleetRank: ranks[record.id] ?? .max, unavailableReason: states[record.id]?.pickerNote
            )
        }
    }

    /// Only command routing requires a pipe. Chat agents may have other requirements.
    func commandCandidates() -> [DroneSmartCandidate] {
        smartCandidates(for: nil).filter { candidate in
            supportsPipes(candidate.id) && (fleetScheduler.node(for: candidate.id)?.isHeartbeatFresh() ?? true)
        }.map { candidate in
            var result = candidate
            result.maxSlots = fleetScheduler.node(for: candidate.id)?.telemetry?.maxAgentSlots
            return result
        }
    }

    /// Commands and chats Pilot runs there, plus the fleet job reported by the Drone.
    func runningJobs(on id: UUID, router: CommandRouter = .shared, chats: AgentChatRegistry = .shared) -> Int {
        guard states[id]?.isConnected == true else { return 0 }
        let starting = router.preparing.values.count { $0 == id }
        let active = router.running[id, default: 0] + chats.workingCount(on: id)
        return starting + max(active, fleetRunningJobs(on: id) ?? (activeJobIDs[id] == nil ? 0 : 1))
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

    var runTargetDroneID: UUID? { terminalDestination.droneID ?? TerminalRunTargetStore.route(paneID: id)?.droneID }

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
            guard let choice = store.smartCandidate(for: pane.workspace, router: router) else { return }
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
        let endsSession = pane.terminalDestination.kind == .drone
        let previous = TerminalRunTargetStore.route(paneID: pane.id)
        let changingDrone = previous?.droneID != route?.droneID
        let hasRoutedWork = router.runningByPane[pane.id, default: 0] > 0 || previous.map {
            DroneTransferCenter.shared.activeCount(droneID: $0.droneID, folder: pane.currentDirectory) > 0
        } == true
        guard endsSession || (changingDrone && hasRoutedWork) else { return commit() }
        Task {
            let verb = endsSession ? "End Drone Session" : "Switch Run Target"
            if await TerminalCloseConfirmation.approved(panes: [pane], verb: verb) { commit() }
        }
    }

    /// Where one command from a pane goes, decided when it starts.
    /// `root` is the Git folder the command runs in, if it is in one.
    static func decide(
        paneID: UUID, root: String? = nil, store: DroneStore = .shared, router: CommandRouter = .shared, now: Date = Date()
    ) -> CommandRouteDecision {
        guard var route = TerminalRunTargetStore.route(paneID: paneID) else { return .local }
        let isSmart = TerminalRunTargetStore.isSmart(paneID: paneID)
        if isSmart, !store.canRun(on: route.droneID) || !store.supportsPipes(route.droneID) {
            let workspace = router.workspaceStore?.workspaces.first { $0.panes.contains(where: { $0.id == paneID }) }
            guard let choice = store.smartCandidate(for: workspace, router: router, now: now) else {
                return .here("No Drone is available, so commands run on this Mac for now.")
            }
            route = (choice.id, choice.name)
            apply(route, paneID: paneID, router: router)
        }
        if isSmart, let root {
            let canUse = { (id: UUID) in store.canRun(on: id) && store.supportsPipes(id) }
            route = router.lanes.drone(for: root, paneID: paneID, home: route, now: now, canUse: canUse) {
                store.smartCandidate(forRoot: root, router: router, now: now, eligible: canUse).map { ($0.id, $0.name) }
            }
            router.assignLane(root, to: route.droneID, name: route.name, paneID: paneID)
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
        CommandRouteTarget(id: route.droneID, name: route.name, isSmart: isSmart, endpoint: endpoint(route.droneID, store: store))
    }

    /// The Drone's current connection, whenever it has one.
    static func endpoint(_ id: UUID, store: DroneStore = .shared) -> DronePipe.Endpoint {
        { [weak store] in await store?.pipeClient(for: id) }
    }

    /// Other Drones Smart is using for a pane's worktrees right now.
    static func laneDrones(paneID: UUID, router: CommandRouter = .shared, now: Date = Date()) -> Int {
        guard TerminalRunTargetStore.isSmart(paneID: paneID) else { return 0 }
        let home = TerminalRunTargetStore.route(paneID: paneID)?.droneID
        return Set(router.lanes.lanes(ofPane: paneID, now: now).map(\.droneID).filter { $0 != home }).count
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

}

// MARK: - Menu

/// The Run On dropdown: Local, Smart, then every paired Drone.
@MainActor
final class DroneRunTargetButton: NSPopUpButton, NSPopoverDelegate {
    var selection: () -> TerminalRunTarget
    var onPick: (TerminalRunTarget) -> Void
    private let store: DroneStore
    private let droneID: () -> UUID?
    private let droneName: () -> String?
    private let paneID: UUID?
    private let workspace: () -> Workspace?
    private let laneDrones: () -> Int
    private var face: Face?
    /// A copy ends before it would show 100%.
    let percentage = RollingNumberView(digits: 2, suffix: "%", font: PilotTypography.font(size: 12, weight: .medium))
    /// Room for the longest usual title and the percentage.
    static let maximumWidth: CGFloat = 240
    var showsTitle = true { didSet { if oldValue != showsTitle { refresh() } } }

    init(
        store: DroneStore = .shared,
        workspace: @escaping () -> Workspace?,
        selection: @escaping () -> TerminalRunTarget,
        droneID: @escaping () -> UUID? = { nil },
        droneName: @escaping () -> String? = { nil },
        paneID: UUID? = nil,
        laneDrones: @escaping () -> Int = { 0 },
        onPick: @escaping (TerminalRunTarget) -> Void
    ) {
        self.store = store
        self.laneDrones = laneDrones
        self.workspace = workspace
        self.selection = selection
        self.droneID = droneID
        self.droneName = droneName
        self.paneID = paneID
        self.onPick = onPick
        super.init(frame: .zero, pullsDown: true)
        isBordered = false
        imagePosition = .imageLeading
        lineBreakMode = .byTruncatingTail
        (cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        setAccessibilityIdentifier("terminal.run-target")
        // Only holds the button's title; the list is a popover.
        menu = NSMenu()
        percentage.isHidden = true
        addSubview(percentage)
        refresh()
        if paneID != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(placementChanged(_:)), name: .smartCommandPlacementChanged, object: nil)
        }
        for name in [Notification.Name.terminalDestinationDidChange, .cockpitUIZoomDidChange, .droneCopyProgressDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { NotificationCenter.default.removeObserver(self) }

    /// What the button shows besides the percentage.
    private struct Face: Equatable { var title: String, symbol: String, isCopying: Bool, font: NSFont }

    @objc private func placementChanged(_ change: Notification) {
        if change.object as? UUID == paneID { refresh() }
    }

    private var smartDetail: String? {
        guard let paneID, selection() == .smart else { return nil }
        let ids = CommandRouter.shared.activeDrones(for: paneID)
        if ids.count > 1 { return "\(ids.count) Drones" }
        return store.records.first { ids.contains($0.id) }?.name
    }

    var activeTransfer: DroneTransferCenter.Entry? {
        selection() == .local ? nil
            : DroneTransferCenter.shared.entry(droneID: droneID(), folder: workspace()?.effectiveRootPath)
    }

    func cancelActiveTransfer() {
        guard let entry = activeTransfer else { return }
        DroneTransferCenter.shared.cancel(entry.id)
    }

    @objc func refresh() {
        let (title, symbol) = presentation
        let progress = activeTransfer?.progress
        let font = PilotTypography.font(size: 12, weight: .medium)
        // Only the digits change during a copy; the title stays where it is.
        let next = Face(title: showsTitle ? title : "", symbol: symbol, isCopying: showsTitle && progress != nil, font: font)
        if next != face {
            face = next
            show(next)
        }
        if let progress { percentage.show(progress.percent, animated: !percentage.isHidden && AgentChatMotion.animatesTransitions(in: self)) }
        toolTip = progress.map { "Copying this project to \(droneName() ?? "the Drone"): \($0.summary())" } ?? "Run on: \(title)"
        setAccessibilityLabel("Run on")
        setAccessibilityValue(progress.map { "\(title) · \($0.percent)%" } ?? title)
    }

    /// A pull-down draws its first item as the button's title.
    private func show(_ face: Face) {
        font = face.font
        percentage.font = face.font
        let item = NSMenuItem(title: face.title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: face.symbol, accessibilityDescription: nil)
        if face.isCopying { item.attributedTitle = copyingTitle(face) }
        if let menu {
            if menu.items.isEmpty { menu.addItem(item) } else {
                menu.removeItem(at: 0)
                menu.insertItem(item, at: 0)
            }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// The title with an empty space at its end, where `percentage` goes.
    private func copyingTitle(_ face: Face) -> NSAttributedString {
        let title = NSMutableAttributedString(string: face.title + " · ")
        let space = NSTextAttachment()
        space.image = NSImage(size: NSSize(width: percentage.size.width, height: 1))
        space.bounds = NSRect(x: 0, y: 0, width: percentage.size.width, height: 1)
        title.append(NSAttributedString(attachment: space))
        title.addAttributes([.font: face.font, .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: title.length))
        return title
    }

    override func layout() {
        super.layout()
        guard let face, face.isCopying, let area = cell?.titleRect(forBounds: bounds) else { return percentage.isHidden = true }
        let end = copyingTitle(face).size().width
        // A title that does not fit ends in "…" instead.
        percentage.isHidden = end > area.width + 1
        let size = percentage.size
        percentage.frame = NSRect(x: area.minX + end - size.width, y: firstBaselineOffsetFromTop - percentage.firstBaselineOffsetFromTop,
                                  width: size.width, height: size.height)
    }

    private var presentation: (title: String, symbol: String) {
        switch selection() {
        case .local: ("Local", "laptopcomputer")
        case .smart: ("Smart · \(smartDetail ?? droneName() ?? "Drone")", "sparkles")
        case .drone: (droneName() ?? "Drone", "macmini")
        }
    }

    // MARK: Dropdown

    var list: DroneRunTargetList {
        var list = DroneRunTargetList(store: store, workspace: workspace(), current: selection(), laneDrones: laneDrones())
        if let smartDetail, let section = list.sections.firstIndex(where: { $0.rows.first?.target == .smart }) {
            list.sections[section].rows[0].detail = smartDetail
        }
        return list
    }

    private(set) var popover: NSPopover?
    /// The click that closed the list must not open it again.
    private var closingClick: TimeInterval?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, closingClick != event.timestamp else { return }
        toggleList()
    }

    override func keyDown(with event: NSEvent) {
        // Space, Return, and the arrows open it, as they do a menu.
        if [36, 49, 125, 126].contains(event.keyCode) { toggleList() } else { super.keyDown(with: event) }
    }

    override func performClick(_ sender: Any?) { if isEnabled { toggleList() } }
    override func accessibilityPerformPress() -> Bool { performClick(nil); return isEnabled }
    override func accessibilityPerformShowMenu() -> Bool { accessibilityPerformPress() }

    private func toggleList() {
        if let popover { return popover.close() }
        let picker = DroneRunTargetPicker(
            content: { [weak self] in self?.list ?? DroneRunTargetList(sections: []) },
            activeTransfer: { [weak self] in self?.activeTransfer },
            onPick: { [weak self] in self?.onPick($0) },
            onAdd: { NSApp.sendAction(#selector(PilotAppDelegate.showDroneSettings(_:)), to: nil, from: nil) },
            onCancelTransfer: { DroneTransferCenter.shared.cancel($0) }
        )
        let popover = Self.popover(showing: picker)
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: bounds, of: self, preferredEdge: isFlipped ? .maxY : .minY)
    }

    static func popover(showing picker: DroneRunTargetPicker) -> NSPopover {
        // Full-size content would put the list's edges under the popover's margin.
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = picker
        picker.onDismiss = { [weak popover] in popover?.close() }
        return popover
    }

    func popoverWillClose(_ notification: Notification) {
        closingClick = NSApp.currentEvent.flatMap { $0.type == .leftMouseDown ? $0.timestamp : nil }
        popover = nil
    }
}
