import AppKit
import SwiftData

/// Capture the target and text together before AppKit can change the selection
/// or replace the toolbar. A collapsed terminal still owns its command.
@MainActor
struct TerminalFastCommand {
    private static var running = Set<UUID>()
    private let pane: Pane
    private let command: String

    init?(pane: Pane?) {
        guard let pane,
              pane.kind == .terminal, !pane.isChoosingMode,
              let command = TerminalFastCommandStore.executableCommand(for: pane.id) else { return nil }
        self.pane = pane
        self.command = command
    }

    @discardableResult
    func run(using provider: TerminalSessionProvider = .shared, onStage: (@MainActor @Sendable (String) -> Void)? = nil) async -> Bool {
        let id = pane.id
        guard Self.running.insert(id).inserted else { return false }
        defer { Self.running.remove(id) }
        onStage?("resolving terminal")
        let session = provider.session(for: pane)
        if let local = session as? LocalTerminalSession {
            onStage?("building shell environment")
            let environment = CommandRouteTools.environment(paneID: id, workspaceID: pane.workspace?.id)
            onStage?("preparing tmux session")
            guard let preparation = await PersistentTerminalSession.prepareForFastCommand(
                sessionName: local.persistentSessionName, workingDirectory: pane.currentDirectory,
                routing: environment, onStage: onStage
            ) else { return false }
            if preparation == .created {
                onStage?("sending literal input")
                guard provider.isCurrent(session.identity, for: pane), !Task.isCancelled,
                      let literal = TerminalFastCommandStore.executableCommand(from: command),
                      await session.send(.literal(literal)) else { return false }
                // A fresh interactive shell can consume queued input after startup.
                // Interrupting it first can cancel its startup or discard that input.
                onStage?("submitting input")
                return await session.send(.enter)
            }
        } else {
            // A restored Drone pane may have no attached view to bind its session.
            guard (try? await provider.restore(pane: pane)) != nil else { return false }
        }
        guard provider.isCurrent(session.identity, for: pane), !Task.isCancelled else { return false }
        onStage?("restarting command")
        return await session.runFastCommand(command)
    }
}

/// Native field keeps its editing buffer stable while status/actions update.
@MainActor
final class TerminalFastCommandToolbarField: NSView, NSTextFieldDelegate {
    let pane: Pane
    let field = NSTextField(string: "")

    init(pane: Pane) {
        self.pane = pane
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
        field.stringValue = TerminalFastCommandStore.command(for: pane.id)
        field.placeholderString = "Fast Command"
        field.font = PilotTypography.font(size: 13, weight: .medium, monospaced: true)
        field.delegate = self
        field.target = self
        field.action = #selector(run)
        field.toolTip = "Fast Command"
        field.setAccessibilityIdentifier("terminal.fast-command")
        field.setAccessibilityLabel("Fast Command")
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualTo: field.heightAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(updateFont), name: .cockpitUIZoomDidChange, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 360, height: 28) }

    func controlTextDidChange(_ obj: Notification) {
        saveCommand()
    }

    private func saveCommand() {
        TerminalFastCommandStore.setCommand(field.currentEditor()?.string ?? field.stringValue, for: pane.id)
    }

    @objc private func updateFont() {
        field.font = PilotTypography.font(size: 13, weight: .medium, monospaced: true)
    }

    @objc private func run() {
        saveCommand()
        guard let command = TerminalFastCommand(pane: pane) else { return }
        Task { await command.run() }
    }

    isolated deinit { NotificationCenter.default.removeObserver(self) }
}

@MainActor
final class TerminalFastCommandToolbarActions: NSView {
    let pane: Pane
    private let paneID: UUID
    private let play = NSButton(image: NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Run Fast Command")!, target: nil, action: nil)
    private let stopButton = NSButton(image: NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop Terminal Process")!, target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private static let buttonSize: CGFloat = 28
    private var activity: TerminalProcessActivity = .idle
    private var pollingTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    var onRunStage: (@MainActor @Sendable (String) -> Void)?
    private var isRunningAction = false
    private var generation = 0
    private var shownRunSymbol = ""

    /// While a process runs in the pane, the run button restarts it (the
    /// command already stops the active process first), so it shows restart.
    static func runButtonPresentation(command: String?, activity: TerminalProcessActivity)
        -> (symbol: String, label: String, toolTip: String) {
        guard let command else { return ("play.fill", "Run Fast Command", "Set a Fast Command in the terminal toolbar") }
        return activity == .running
            ? ("arrow.clockwise", "Restart Fast Command", "Stop the active process and restart \(command)")
            : ("play.fill", "Run Fast Command", "Run \(command)")
    }

    init(pane: Pane) {
        self.pane = pane
        paneID = pane.id
        super.init(frame: NSRect(x: 0, y: 0, width: 60, height: 28))
        for button in [play, stopButton] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 13, weight: .medium)
            addSubview(button)
        }
        play.target = self
        play.action = #selector(run)
        play.toolTip = "Stop the active process and run this command"
        play.setAccessibilityIdentifier("terminal.fast-command.play")
        stopButton.target = self
        stopButton.action = #selector(stop)
        stopButton.toolTip = "Stop the active terminal process"
        stopButton.setAccessibilityIdentifier("terminal.fast-command.stop")
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.sizeToFit()
        addSubview(spinner)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshControls), name: UserDefaults.didChangeNotification, object: nil)
        refreshControls()
    }

    required init?(coder: NSCoder) { nil }

    /// Horizontal in the terminal toolbar; vertical in a hidden pane's strip.
    var orientation: NSUserInterfaceLayoutOrientation = .horizontal {
        didSet {
            guard oldValue != orientation else { return }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// Liquid Glass circles, used in a hidden pane's strip where the buttons
    /// float over the strip instead of sitting in a toolbar.
    var usesGlassCircles = false {
        didSet {
            guard oldValue != usesGlassCircles else { return }
            for button in [play, stopButton] {
                if usesGlassCircles {
                    button.isBordered = true
                    button.bezelStyle = .glass
                    button.borderShape = .circle
                } else {
                    button.isBordered = false
                }
            }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    static let glassSpacing: CGFloat = 6

    var preferredLength: CGFloat {
        2 * Self.buttonSize + (usesGlassCircles ? Self.glassSpacing : 2)
    }

    override var intrinsicContentSize: NSSize {
        orientation == .horizontal
            ? NSSize(width: preferredLength, height: Self.buttonSize)
            : NSSize(width: Self.buttonSize, height: preferredLength)
    }

    override var isFlipped: Bool { true }

    // The strip changes both axes in a single layout pass. Position the two
    // fixed targets together so neither is squeezed during that transition.
    override func layout() {
        super.layout()
        let side = Self.buttonSize
        let step = preferredLength - side
        play.frame = NSRect(x: 0, y: 0, width: side, height: side)
        stopButton.frame = play.frame.offsetBy(dx: orientation == .horizontal ? step : 0,
                                               dy: orientation == .vertical ? step : 0)
        stopButton.isHidden = !bounds.contains(stopButton.frame)
        spinner.setFrameOrigin(NSPoint(x: play.frame.midX - spinner.frame.width / 2,
                                       y: play.frame.midY - spinner.frame.height / 2))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        generation += 1
        pollingTask?.cancel()
        pollingTask = nil
        guard window != nil else { return }
        refreshControls()
        let request = generation
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                // Read each time: the pane can move to a Drone and back.
                guard let session = self?.pane.terminalSession else { return }
                if !NSApp.isActive {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    continue
                }
                let activity = await session.foregroundActivity(unavailableActivity: .idle)
                guard let self, generation == request, window != nil else { return }
                if self.activity != activity {
                    self.activity = activity
                    refreshControls()
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    @objc private func refreshControls() {
        let command = TerminalFastCommandStore.executableCommand(for: paneID)
        let canRun = !isRunningAction && command != nil
        if play.isEnabled != canRun { play.isEnabled = canRun }
        let presentation = Self.runButtonPresentation(command: command, activity: activity)
        if shownRunSymbol != presentation.symbol {
            shownRunSymbol = presentation.symbol
            play.image = NSImage(systemSymbolName: presentation.symbol, accessibilityDescription: presentation.label)
            play.setAccessibilityLabel(presentation.label)
        }
        if play.toolTip != presentation.toolTip { play.toolTip = presentation.toolTip }
        let canStop = !isRunningAction && activity == .running
        if stopButton.isEnabled != canStop { stopButton.isEnabled = canStop }
        if spinner.isHidden == isRunningAction {
            play.isHidden = isRunningAction
            spinner.isHidden = !isRunningAction
            if isRunningAction { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
    }

    @objc private func run() {
        guard !isRunningAction, let command = TerminalFastCommand(pane: pane) else { return }
        let onStage = onRunStage
        perform {
            let ran = await command.run(onStage: onStage)
            onStage?(ran ? "finished" : "failed")
        }
    }

    @objc private func stop() {
        guard !isRunningAction else { return }
        perform { [pane] in _ = await pane.terminalSession.interrupt() }
    }

    private func perform(_ operation: @escaping @MainActor () async -> Void) {
        isRunningAction = true
        refreshControls()
        actionTask = Task { [weak self] in
            await operation()
            guard let self else { return }
            isRunningAction = false
            refreshControls()
            actionTask = nil
        }
    }

    isolated deinit {
        pollingTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
}

/// The Fast Command and where it runs, in two capsules: the second applies to
/// everything the terminal does, not only to the command.
@MainActor
final class TerminalFastCommandToolbarView: NSStackView, PilotSelfBezeledToolbar {
    let field: TerminalFastCommandToolbarField
    let target: DroneRunTargetButton
    let actions: TerminalFastCommandToolbarActions
    private static let preferredWidth: CGFloat = 560
    private static let padding: CGFloat = 10

    init(pane: Pane) {
        field = TerminalFastCommandToolbarField(pane: pane)
        actions = TerminalFastCommandToolbarActions(pane: pane)
        target = DroneRunTargetButton(
            workspace: { [weak pane] in pane?.workspace },
            selection: { [weak pane] in pane?.runTarget ?? .local },
            droneID: { [weak pane] in pane?.runTargetDroneID },
            droneName: { [weak pane] in pane?.runTargetName },
            paneID: pane.id,
            laneDrones: { [weak pane] in pane.map { DroneRunTargets.laneDrones(paneID: $0.id) } ?? 0 },
            onPick: { [weak pane] in if let pane { DroneRunTargets.select($0, for: pane) } }
        )
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        addArrangedSubview(Self.capsule([field, actions]))
        addArrangedSubview(Self.capsule([target]))
        target.widthAnchor.constraint(lessThanOrEqualToConstant: DroneRunTargetButton.maximumWidth).isActive = true
        actions.setContentCompressionResistancePriority(.required, for: .horizontal)
        actions.setContentHuggingPriority(.required, for: .horizontal)
        target.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        // The toolbar sizes this item from its constraints. Ask for the full
        // width even while the field is hidden, or it could never come back.
        let preferred = widthAnchor.constraint(equalToConstant: Self.preferredWidth)
        preferred.priority = .init(NSLayoutConstraint.Priority.dragThatCannotResizeWindow.rawValue - 10)
        preferred.isActive = true
    }

    required init?(coder: NSCoder) { nil }

    private static func capsule(_ views: [NSView]) -> NSView {
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 6
        // Leave room for the field's focus ring inside the glass.
        row.edgeInsets = NSEdgeInsets(top: 0, left: padding, bottom: 0, right: padding)
        let glass = PilotGlassView(content: row, cornerRadius: PilotToolbarGroups.capsuleHeight / 2)
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.heightAnchor.constraint(equalToConstant: PilotToolbarGroups.capsuleHeight).isActive = true
        return glass
    }

    override func layout() {
        // A required minimum on the text field makes AppKit break button
        // widths when the toolbar shrinks. Keep the same editor for expansion.
        guard bounds.width > 0 else { return super.layout() }
        let available = bounds.width - spacing - 4 * Self.padding - actions.preferredLength
        target.showsTitle = available >= 200
        let hideField = available - target.fittingSize.width < 120
        if field.isHidden != hideField { field.isHidden = hideField }
        super.layout()
    }
}

/// All destructive terminal UI actions pass through this gate. Check live
/// activity at close time rather than relying on the periodically refreshed tab indicator.
@MainActor
enum TerminalCloseConfirmation {
    private static var pendingPaneIDs: Set<UUID> = []

    enum Policy: String, CaseIterable { case never, automatic, always }
    static let preference = "terminal.close.confirmation"
    static var policy: Policy { UserDefaults.standard.string(forKey: preference).flatMap(Policy.init(rawValue:)) ?? .automatic }

    static func perform(
        panes: [Pane], activity: @escaping @MainActor (Pane) async -> TerminalProcessActivity = foreground,
        confirm: (@MainActor ([Pane]) async -> Bool)? = nil,
        action: @MainActor () -> Void
    ) async {
        if await approved(panes: panes, activity: activity, confirm: confirm) { action() }
    }

    static func approved(panes: [Pane], activity: @escaping @MainActor (Pane) async -> TerminalProcessActivity = foreground,
                         extraDetails: [String] = [], verb: String? = nil,
                         confirm: (@MainActor ([Pane]) async -> Bool)? = nil) async -> Bool {
        guard policy != .never else { return true }
        let candidates = panes.filter { $0.kind == .terminal || $0.kind == .agentChat }
        let ids = Set(candidates.map(\.id))
        guard pendingPaneIDs.isDisjoint(with: ids) else { return false }
        pendingPaneIDs.formUnion(ids)
        defer { pendingPaneIDs.subtract(ids) }
        let affected: [Pane]
        if policy == .always {
            affected = candidates
        } else {
            // Only immutable IDs cross the group boundary. Model reads stay on the main actor.
            let probes = candidates.map { pane in
                Task { @MainActor in (pane.id, await activity(pane) == .running) }
            }
            let busy = await withTaskGroup(of: (UUID, Bool).self, returning: Set<UUID>.self) { group in
                for probe in probes { group.addTask { await probe.value } }
                var result = Set<UUID>()
                for await (id, running) in group where running { result.insert(id) }
                return result
            }
            affected = candidates.filter { busy.contains($0.id) }
        }
        if Task.isCancelled { return false }
        if !affected.isEmpty || !extraDetails.isEmpty {
            let allow = if let confirm { await confirm(affected) } else { await present(for: affected, details: extraDetails, verb: verb) }
            guard allow else { return false }
        }
        return !Task.isCancelled
    }

    static func foreground(_ pane: Pane) async -> TerminalProcessActivity {
        if detail(for: pane) != nil { return .running }
        guard pane.kind == .terminal, !pane.isChoosingMode else { return .idle }
        return await pane.terminalSession.foregroundActivity(unavailableActivity: .running)
    }

    private static func detail(for pane: Pane) -> String? {
        if let chat = AgentChatRegistry.shared.existingSession(for: pane.id) {
            if chat.pendingPermission != nil { return "Waiting for approval" }
            if chat.isWorking { return "Agent session running" }
        }
        if let count = CommandRouter.shared.runningByPane[pane.id], count > 0 { return "\(count) routed command(s) running" }
        if let host = pane.runTargetDroneID,
           DroneTransferCenter.shared.activeCount(droneID: host, folder: pane.currentDirectory) > 0 { return "Project transfer in progress" }
        if let session = pane.terminalDestination.remoteSessionID,
           DroneStore.shared.availableHarvests.keys.contains(where: { UUID(uuidString: $0) == session }) { return "Harvest ready to collect" }
        if pane.kind == .terminal, let runtime = TerminalSessionProvider.shared.existingSession(for: pane)?.runtimeSnapshot(),
           let status = runtime.programStatus?.aggregate {
            switch status {
            case .working: return "Program running"
            case .blocked: return "Program waiting for input"
            case .done, .error:
                if let changed = runtime.statusChangedAt, ContinuousClock.now - changed < .seconds(5) { return "Program just finished" }
            case .idle: break
            }
        }
        return nil
    }

    static func fleetDetails(store: DroneStore, droneID: UUID? = nil) -> [String] {
        let harvests = store.harvestOrigins.values.count { droneID == nil || $0 == droneID }
        let transfers = DroneTransferCenter.shared.activeCount(droneID: droneID, folder: nil)
        var details: [String] = []
        if transfers > 0 { details.append("Transfers in progress: " + String(transfers)) }
        if harvests > 0 { details.append("Harvests ready to collect: " + String(harvests)) }
        return details
    }

    private static func present(for panes: [Pane], details: [String] = [], verb: String? = nil) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        // MODAL-1: verb + object title, and a confirm button that repeats the
        // verb instead of "Anyway".
        let action = verb ?? (panes.count == 1 ? "Close Tab" : "Close Tabs")
        alert.messageText = action + "?"
        let paneDetails = panes.prefix(12).map { pane in
            pane.displayTitle + " — " + (detail(for: pane) ?? (policy == .always ? "Open tab" : "Active terminal"))
        }
        alert.informativeText = (paneDetails + details).joined(separator: "\n")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action)
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = "w"
        alert.buttons[1].keyEquivalentModifierMask = [.command]
        alert.buttons[1].hasDestructiveAction = true
        if let window = NSApp.keyWindow {
            return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
        }
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension Workspace {
    /// Whether the user can close this pane: any pane while others remain,
    /// and the last one only when it isn't already the New Tab page (closing
    /// it would just bring the same page back).
    func canClosePane(_ pane: Pane) -> Bool {
        panes.contains(where: { $0 === pane }) && (panes.count > 1 || !pane.isChoosingMode)
    }

    /// Opens on the New Tab page instead of an automatic terminal. For a
    /// freshly created workspace, whose only pane is the initial terminal.
    func startOnNewTab() {
        guard panes.count == 1, let pane = panes.first else { return }
        pane.isChoosingMode = true
        if frontmostTerminalPaneID == pane.id { frontmostTerminalPaneID = nil }
    }

    /// A workspace with no panes shows the New Tab page.
    @MainActor @discardableResult
    func ensureNewTabWhenEmpty() -> Pane? {
        guard panes.isEmpty else { return nil }
        return addPane(kind: .terminal, side: .right, chooseModeOnOpen: true)
    }

    /// User-initiated close. Closing the last pane leaves the New Tab page in
    /// its place, so a workspace is never blank.
    @MainActor
    func requestClosePane(_ pane: Pane, undoStack: ClosedPaneUndoStack = .shared, canRemove: @escaping @MainActor () -> Bool = { true }) {
        guard canClosePane(pane) else { return }
        Task {
            await TerminalCloseConfirmation.perform(panes: [pane]) {
                // The user can change workspaces or move panes while the
                // activity check or confirmation sheet is pending.
                guard self.canClosePane(pane), canRemove() else { return }
                guard self.panes.count == 1 else {
                    self.removePane(pane, undoable: true, undoStack: undoStack)
                    return
                }
                self.replaceLastPaneWithNewTab(pane, undoStack: undoStack)
            }
        }
    }

    /// Swaps the only pane for the New Tab page. When the removal can't be
    /// saved, the original pane, its selection, and its frontmost terminal
    /// stay exactly as they were and no placeholder is left behind.
    @MainActor
    @discardableResult
    func replaceLastPaneWithNewTab(
        _ pane: Pane, undoStack: ClosedPaneUndoStack = .shared,
        performSave: (ModelContext) throws -> Void = { try $0.save() }
    ) -> Bool {
        guard panes.count == 1, panes.first === pane else { return false }
        // #437: removePane refuses while earlier work is unsaved, so don't
        // create a placeholder that the refusal would strand.
        guard modelContext?.saveEarlierChangesBeforeDestructiveChange(
            operation: "Removing pane",
            performSave: performSave
        ) ?? true else { return false }
        let selection = selectedPaneID
        let frontmost = frontmostTerminalPaneID
        let placeholder = addPane(kind: .terminal, side: .right, chooseModeOnOpen: true, performSave: performSave)
        guard !removePane(pane, undoable: true, placeholder: placeholder.id, undoStack: undoStack, performSave: performSave) else { return true }
        // Keep the original pane and drop the unused placeholder directly.
        // removePane(placeholder) would hit the same save-earlier gate when
        // the placeholder's own insert failed to save, leaving it behind.
        placeholder.prepareRuntimeTeardown().perform() // dropped for good; a failed delete stays pending (#438)
        panes.removeAll { $0 === placeholder }
        selectedPaneID = selection
        frontmostTerminalPaneID = frontmost
        syncDefaultRootPathForPaneTransfer()
        if let context = modelContext {
            // Cancels a still-pending insert; otherwise deletes the saved
            // placeholder. A failed save stays pending for retry.
            context.delete(placeholder)
            _ = context.saveReporting(operation: "Removing pane", performSave: performSave)
        }
        placeholder.isChoosingMode = false
        return false
    }

    @MainActor
    func requestRemovePane(_ pane: Pane, allowEmpty: Bool = false,
                           canRemove: @escaping @MainActor () -> Bool = { true }) {
        guard panes.count > 1 || allowEmpty, panes.contains(where: { $0 === pane }) else { return }
        Task {
            await TerminalCloseConfirmation.perform(panes: [pane]) {
                // The user can change workspaces or move panes while the
                // activity check or confirmation sheet is pending.
                guard self.panes.contains(where: { $0 === pane }), canRemove() else { return }
                self.removePane(pane, allowEmpty: allowEmpty, undoable: true)
            }
        }
    }
}

/// A terminal pane's persisted one-click command. This intentionally lives in
/// UUID-keyed preferences rather than the versioned SwiftData graph: it is
/// terminal UI state, and adding it must not force a migration of user notes
/// and workspaces.
enum TerminalFastCommandStore {
    private static let keyPrefix = "terminal.fastCommand."

    static func command(for paneID: UUID, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: preferenceKey(for: paneID)) ?? ""
    }

    static func setCommand(
        _ command: String,
        for paneID: UUID,
        defaults: UserDefaults = .standard
    ) {
        if command.isEmpty {
            defaults.removeObject(forKey: preferenceKey(for: paneID))
        } else {
            defaults.set(command, forKey: preferenceKey(for: paneID))
        }
    }

    static func removeCommand(for paneID: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: preferenceKey(for: paneID))
    }

    static func executableCommand(from command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func executableCommand(for paneID: UUID) -> String? {
        executableCommand(from: command(for: paneID))
    }

    static func preferenceKey(for paneID: UUID) -> String {
        keyPrefix + paneID.uuidString.lowercased()
    }
}
