import AppKit
import Observation

/// Native presentation of the existing connection-scoped Docker store. Views
/// never own an Engine client, so row reuse cannot duplicate container actions.
@MainActor
final class DockerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSSearchFieldDelegate, PilotPanePresenting, PilotPageToolbarProviding {
    let store: DockerStore
    private let isLive: Bool
    private let status = NSTextField(labelWithString: "")
    private lazy var search: NSSearchField = {
        let field = NSSearchField()
        field.placeholderString = "Filter containers"
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel("Filter containers")
        return field
    }()
    private lazy var stopped: NSSwitch = {
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleStopped)
        toggle.controlSize = .small
        toggle.setAccessibilityLabel("Show stopped")
        return toggle
    }()
    private lazy var stoppedLabel: NSTextField = {
        let label = NSTextField(labelWithString: "Show stopped")
        label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        // Clicking the caption toggles the switch, like a checkbox title.
        label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleStoppedFromLabel)))
        return label
    }()
    private lazy var refreshButton = PilotRefreshButton(
        help: "Refresh containers",
        diameter: PilotToolbarGroups.capsuleHeight,
        scalesWithZoom: false
    ) { [weak self] in self?.refreshContainers() }
    private lazy var toolbarControls: PilotToolbarGroups = {
        let stoppedToggle = NSStackView(views: [stoppedLabel, stopped])
        stoppedToggle.orientation = .horizontal
        stoppedToggle.alignment = .centerY
        stoppedToggle.spacing = 6
        let groups = PilotToolbarGroups()
        groups.setAccessibilityIdentifier("docker.toolbar-controls")
        groups.setGroups([[search], [stoppedToggle]])
        // The refresh circle is its own glass surface (and spinner slot); a
        // group capsule around it would stack two glass layers.
        groups.addArrangedSubview(refreshButton)
        let widthConstraint = search.widthAnchor.constraint(equalToConstant: 180 * PilotUIZoomController.shared.factor)
        widthConstraint.isActive = true
        searchWidth = widthConstraint
        NSLayoutConstraint.activate([
            search.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
        search.font = PilotTypography.font(size: 12)
        stoppedLabel.font = PilotTypography.font(size: 12)
        return groups
    }()
    private var isToolbarLoaded = false
    private var searchWidth: NSLayoutConstraint?
    var pageToolbarView: NSView {
        loadViewIfNeeded()
        isToolbarLoaded = true
        let controls = toolbarControls
        syncToolbarState()
        return controls
    }
    private let errorText = NSTextField(wrappingLabelWithString: "")
    private let dismissError = NSButton()
    private let table = DockerTableView()
    private let scroll = NSScrollView()
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    private let retry = NSButton(title: "Retry", target: nil, action: nil)
    private let openDocker = NSButton(title: "Open Docker Desktop", target: nil, action: nil)
    private var rows: [Row] = []
    private struct RowsFingerprint: Equatable {
        let revision: UInt64
        let showsStopped: Bool
        let searchText: String
    }
    private var lastRowsFingerprint: RowsFingerprint?
    private var lastBusyContainerIDs: Set<String> = []
    private var lastSelectedContainerID: String?
    private var isActive = false
    private var observationGeneration = 0
    private var presentedRemovalID: String?
    private var removalAlert: NSAlert?
    private var isApplyingSelection = false

    private enum Row: Equatable {
        case group(id: String, title: String)
        case container(DockerContainerSummary)

        var id: String {
            switch self {
            case .group(let id, _): "group:" + id
            case .container(let container): "container:" + container.id
            }
        }
    }

    init(store: DockerStore, isLive: Bool = true) {
        self.store = store
        self.isLive = isLive
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = DockerRootView()
        status.lineBreakMode = .byTruncatingTail
        errorText.textColor = .systemOrange
        dismissError.image = DockerSymbolCache.image(named: "xmark", accessibilityDescription: "Dismiss error")
        dismissError.bezelStyle = .rounded
        dismissError.target = self
        dismissError.action = #selector(clearError)
        retry.applyPilotGlassStyle()
        retry.target = self
        retry.isEnabled = isLive
        retry.action = #selector(reconnect)
        openDocker.applyPilotGlassStyle()
        openDocker.target = self
        openDocker.isEnabled = isLive
        openDocker.action = #selector(launchDocker)
        emptyTitle.alignment = .center
        emptyDetail.alignment = .center
        emptyDetail.textColor = .secondaryLabelColor
        emptyDetail.isSelectable = true

        let column = NSTableColumn(identifier: .init("container"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.intercellSpacing = NSSize(width: 0, height: 4)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("Docker containers")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets.bottom = PilotPageLayout.listInsets.bottom
        scroll.drawsBackground = false
        for child in [status, errorText, dismissError,
                      scroll, emptyTitle, emptyDetail, retry, openDocker] {
            view.addSubview(child)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(zoomChanged), name: .cockpitUIZoomDidChange, object: nil
        )
        refreshPresentation()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        updatePresentation(isActive: true, isSelected: true)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        updatePresentation(isActive: false, isSelected: false)
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        guard self.isActive != isActive else { return }
        self.isActive = isActive
        observationGeneration &+= 1
        if isActive {
            if isLive { store.start() }
            refreshPresentation()
            observe()
        } else {
            cancelRemoval()
            if isLive { store.stop() }
        }
    }

    private func syncToolbarState() {
        guard isToolbarLoaded else { return }
        if search.currentEditor() == nil { search.stringValue = store.searchText }
        stopped.state = store.showsStopped ? .on : .off
        refreshButton.isEnabled = isLive && store.engine.isConnected && !store.isRefreshing
        refreshButton.isRefreshing = store.isRefreshing || store.engine == .checking
    }

    /// Explicit refresh also supports fixture captures without making a view
    /// appear or starting the engine discovery service.
    func refreshPresentation() {
        guard isViewLoaded else { return }
        switch store.engine {
        case .checking:
            status.stringValue = "Looking for a container engine…"
            status.textColor = .secondaryLabelColor
            status.toolTip = nil
        case .unavailable:
            status.stringValue = "Engine not running"
            status.textColor = .secondaryLabelColor
            status.toolTip = nil
        case .connected(let version, let socket):
            status.stringValue = (version.version.isEmpty ? "Docker" : "Docker " + version.version)
                + " · \(store.runningCount) of \(store.containers.count) running"
            status.textColor = .labelColor
            status.toolTip = socket
        }
        syncToolbarState()
        let wasErrorHidden = errorText.isHidden
        errorText.stringValue = store.actionError ?? ""
        errorText.isHidden = store.actionError == nil
        dismissError.isHidden = errorText.isHidden
        let errorVisibilityChanged = wasErrorHidden != errorText.isHidden

        let fp = store.groupingFingerprint
        let rowsFingerprint = RowsFingerprint(revision: fp.revision, showsStopped: fp.showsStopped, searchText: fp.searchText)
        let busyChanged = lastBusyContainerIDs != store.busyContainerIDs
        let rowsChanged = lastRowsFingerprint != rowsFingerprint
        if rowsChanged {
            let nextRows = store.groupedContainers.flatMap { group in
                [Row.group(id: group.id, title: group.isCompose ? "Compose · " + group.title : group.title)]
                    + group.containers.map(Row.container)
            }
            let oldRows = rows
            rows = nextRows
            lastRowsFingerprint = rowsFingerprint
            let sameOrder = oldRows.count == rows.count && zip(oldRows, rows).allSatisfy { $0.id == $1.id }
            if !sameOrder {
                table.reloadData()
            } else {
                rebindVisibleCells(oldRows: oldRows, forceAll: busyChanged)
            }
        } else if busyChanged {
            rebindVisibleCells(oldRows: rows, forceAll: true)
        }
        lastBusyContainerIDs = store.busyContainerIDs

        if rowsChanged || lastSelectedContainerID != store.selectedContainerID {
            lastSelectedContainerID = store.selectedContainerID
            isApplyingSelection = true
            if let index = rows.firstIndex(where: {
                if case .container(let container) = $0 { return container.id == store.selectedContainerID }
                return false
            }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
            }
            isApplyingSelection = false
        }
        updateEmptyState()
        if removalAlert != nil, !store.engine.isConnected { cancelRemoval() }
        presentRemovalIfNeeded()
        if errorVisibilityChanged || rowsChanged {
            view.needsLayout = true
        }
    }

    private func rebindVisibleCells(oldRows: [Row], forceAll: Bool) {
        let visible = table.rows(in: table.visibleRect)
        guard visible.location != NSNotFound else { return }
        for index in visible.location..<NSMaxRange(visible) where rows.indices.contains(index) {
            let rowChanged = !oldRows.indices.contains(index) || oldRows[index] != rows[index]
            if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? DockerContainerCell,
               case .container(let container) = rows[index] {
                if forceAll || rowChanged {
                    configure(cell, container: container)
                }
            } else if rowChanged {
                table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 0))
            }
        }
    }

    private func observe() {
        guard isActive else { return }
        let generation = observationGeneration
        withObservationTracking {
            _ = store.engine
            _ = store.containers
            _ = store.isRefreshing
            _ = store.actionError
            _ = store.busyContainerIDs
            _ = store.searchText
            _ = store.showsStopped
            _ = store.selectedContainerID
            _ = store.containerPendingRemoval
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.observationGeneration == generation else { return }
                self.refreshPresentation()
                self.observe()
            }
        }
    }

    private func updateEmptyState() {
        retry.isHidden = true
        openDocker.isHidden = true
        switch store.engine {
        case .checking:
            emptyTitle.stringValue = "Looking for a container engine…"
            emptyDetail.stringValue = ""
        case .unavailable(let reason):
            emptyTitle.stringValue = "No Container Engine"
            emptyDetail.stringValue = reason + "\nPilot uses the engine you already run: Docker Desktop, Colima, Rancher Desktop, or Podman's Docker-compatible service."
            retry.isHidden = false
            openDocker.isHidden = !FileManager.default.fileExists(atPath: "/Applications/Docker.app")
        case .connected:
            if store.containers.isEmpty {
                emptyTitle.stringValue = "No Containers"
                emptyDetail.stringValue = "Nothing has been created on this engine yet. Start one from a terminal with docker run."
            } else if rows.isEmpty {
                emptyTitle.stringValue = "Nothing Matches"
                emptyDetail.stringValue = store.showsStopped ? "No container matches the filter."
                    : "No running container matches the filter. Turn on Show stopped to see the rest."
            } else {
                emptyTitle.stringValue = ""
                emptyDetail.stringValue = ""
            }
        }
        let empty = !store.engine.isConnected || rows.isEmpty
        scroll.isHidden = empty
        emptyTitle.isHidden = !empty
        emptyDetail.isHidden = !empty
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = view.bounds.width
        let zoom = PilotUIZoomController.shared.factor
        let margin = PilotPageLayout.listInsets.left
        let innerWidth = max(0, width - 2 * margin)
        let headerHeight = PilotPageLayout.listInsets.top + 24 * zoom + PilotPageLayout.sectionGap
        status.frame = NSRect(x: margin, y: PilotPageLayout.listInsets.top, width: innerWidth, height: 24 * zoom)
        if isToolbarLoaded {
            searchWidth?.constant = 180 * zoom
            search.font = PilotTypography.font(size: 12)
            stoppedLabel.font = PilotTypography.font(size: 12)
        }
        status.font = PilotTypography.font(size: 12)
        errorText.font = PilotTypography.font(size: 12)
        let errorHeight: CGFloat = errorText.isHidden ? 0 : 52 * zoom
        errorText.frame = NSRect(x: margin, y: headerHeight, width: max(0, innerWidth - 28 - PilotPageLayout.controlGap), height: errorHeight)
        dismissError.frame = NSRect(x: width - margin - 28, y: headerHeight + 8, width: 28, height: 24)
        let top = headerHeight + errorHeight
        scroll.frame = NSRect(x: 0, y: top, width: width, height: max(0, view.bounds.height - top))
        table.tableColumns.first?.width = scroll.contentSize.width
        let centerY = top + max(0, view.bounds.height - top - 170) / 2
        emptyTitle.font = PilotTypography.font(size: 20, weight: .semibold)
        emptyDetail.font = PilotTypography.font(size: 13)
        emptyTitle.frame = NSRect(x: 24, y: centerY, width: max(0, width - 48), height: 34 * zoom)
        emptyDetail.frame = NSRect(x: 32, y: centerY + 42 * zoom, width: max(0, width - 64), height: 90 * zoom)
        retry.frame = NSRect(x: max(16, width / 2 - 125), y: centerY + 135 * zoom, width: 80, height: 28)
        openDocker.frame = NSRect(x: max(104, width / 2 - 35), y: centerY + 135 * zoom, width: 180, height: 28)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = rows[row] { return 28 * PilotUIZoomController.shared.factor }
        return 64 * PilotUIZoomController.shared.factor
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard rows.indices.contains(row), case .container = rows[row] else { return nil }
        return PilotCardRowView(shape: .pageCard)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .container = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .group(_, let title):
            let cell = tableView.makeView(withIdentifier: .init("group"), owner: self) as? NSTableCellView ?? NSTableCellView()
            cell.identifier = .init("group")
            let label = cell.textField ?? NSTextField(labelWithString: "")
            if label.superview == nil { cell.addSubview(label); cell.textField = label }
            label.stringValue = title
            label.font = PilotTypography.font(size: 12, weight: .semibold)
            label.textColor = .secondaryLabelColor
            let zoom = PilotUIZoomController.shared.factor
            label.frame = NSRect(x: 0, y: 4 * zoom, width: max(0, tableView.bounds.width - 2 * PilotPageLayout.listInsets.left), height: 22 * zoom)
            label.setAccessibilityRole(.staticText)
            label.setAccessibilityRoleDescription("Heading")
            return cell
        case .container(let container):
            let cell = tableView.makeView(withIdentifier: .init("container"), owner: self) as? DockerContainerCell ?? DockerContainerCell()
            cell.identifier = .init("container")
            configure(cell, container: container)
            return cell
        }
    }

    private func configure(_ cell: DockerContainerCell, container: DockerContainerSummary) {
        cell.configure(container: container, isBusy: store.busyContainerIDs.contains(container.id), actionsEnabled: isLive) { [weak self] action in
            guard let self, self.isLive, !self.store.busyContainerIDs.contains(container.id) else { return }
            if action == .remove { self.store.requestRemoval(of: container); self.presentRemovalIfNeeded() } else { self.store.perform(action, on: container) }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingSelection, rows.indices.contains(table.selectedRow),
              case .container(let container) = rows[table.selectedRow] else { return }
        store.selectedContainerID = container.id
    }

    func controlTextDidChange(_ obj: Notification) { store.searchText = search.stringValue }
    @objc private func toggleStopped() { store.showsStopped = stopped.state == .on }
    @objc private func toggleStoppedFromLabel() {
        stopped.state = stopped.state == .on ? .off : .on
        toggleStopped()
    }
    private func refreshContainers() { if isLive { store.refreshNow() } }
    @objc private func clearError() { store.dismissActionError() }
    @objc private func reconnect() { if isLive { store.reconnect() } }
    @objc private func launchDocker() {
        guard isLive else { return }
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Docker.app"), configuration: .init())
    }
    @objc private func zoomChanged() {
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: rows.indices))
        table.reloadData()
        view.needsLayout = true
    }

    private func presentRemovalIfNeeded() {
        guard isLive, store.engine.isConnected, presentedRemovalID == nil, let container = store.containerPendingRemoval, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Remove Container?"
        alert.informativeText = "“\(container.name)” will be stopped and deleted. Its named volumes are kept."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove Container")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        presentedRemovalID = container.id
        removalAlert = alert
        let generation = observationGeneration
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            defer { self.presentedRemovalID = nil; self.removalAlert = nil }
            guard self.observationGeneration == generation,
                  self.store.containerPendingRemoval?.id == container.id else { return }
            self.store.containerPendingRemoval = nil
            if response == .alertFirstButtonReturn { self.store.perform(.remove, on: container) }
        }
    }

    private func cancelRemoval() {
        store.containerPendingRemoval = nil
        if let sheet = removalAlert?.window, let parent = sheet.sheetParent { parent.endSheet(sheet, returnCode: .cancel) }
        presentedRemovalID = nil
    }
}

private final class DockerTableView: NSTableView {
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        super.frameOfCell(atColumn: column, row: row).insetBy(dx: PilotPageLayout.listInsets.left, dy: 0)
    }
}

private final class DockerRootView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        PilotPageLayout.backgroundColor.setFill()
        bounds.intersection(dirtyRect).fill()
    }
}

@MainActor
private enum DockerSymbolCache {
    private static var images: [String: NSImage] = [:]

    static func image(named symbol: String, accessibilityDescription: String) -> NSImage? {
        if let cached = images[symbol] { return cached }
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        images[symbol] = image
        return image
    }
}

@MainActor
private final class DockerActionButton: NSButton {
    var perform: (() -> Void)?
    init(title: String, symbol: String? = nil, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        self.title = title
        if let symbol {
            image = DockerSymbolCache.image(named: symbol, accessibilityDescription: title)
            imagePosition = .imageOnly
        }
        isBordered = false
        controlSize = .small
        contentTintColor = .labelColor
        toolTip = title
        target = self
        action = #selector(invoke)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func invoke() { perform?() }
}

@MainActor
private final class DockerContainerCell: NSTableCellView, NSMenuDelegate {
    private let nameLabel = NSTextField(labelWithString: "")
    private let details = NSTextField(labelWithString: "")
    private let ports = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let progress = NSProgressIndicator()
    private var buttons: [DockerActionButton] = []
    private var container: DockerContainerSummary?
    private var perform: ((DockerContainerAction) -> Void)?
    private var isBusy = false
    private var actionsEnabled = true
    private var stateColor = NSColor.secondaryLabelColor
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        nameLabel.lineBreakMode = .byTruncatingTail
        details.lineBreakMode = .byTruncatingMiddle
        details.textColor = .secondaryLabelColor
        ports.textColor = .secondaryLabelColor
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        for child in [nameLabel, details, ports, dot, progress] { addSubview(child) }
        let contextMenu = NSMenu()
        contextMenu.autoenablesItems = false
        contextMenu.delegate = self
        menu = contextMenu
    }
    required init?(coder: NSCoder) { nil }

    func configure(container: DockerContainerSummary, isBusy: Bool, actionsEnabled: Bool, perform: @escaping (DockerContainerAction) -> Void) {
        let actionsChanged = self.container?.state.isRunning != container.state.isRunning
        self.container = container
        self.perform = perform
        self.isBusy = isBusy
        self.actionsEnabled = actionsEnabled
        let portsText = container.portsSummary
        nameLabel.stringValue = container.name
        details.stringValue = container.image + " · " + (container.status.isEmpty ? container.state.rawValue.capitalized : container.status)
        ports.stringValue = portsText
        toolTip = container.shortID + (container.command.isEmpty ? "" : " — " + container.command)
        let color: NSColor = switch container.state {
        case .running: .systemGreen
        case .restarting, .removing, .paused: .systemOrange
        case .dead: .systemRed
        case .created, .exited, .unknown: .secondaryLabelColor
        }
        stateColor = color
        refreshStatusColor()
        if actionsChanged || buttons.isEmpty {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = availableActions.map { action in
                let button = DockerActionButton(title: action.label, symbol: action.systemImage) { [weak self] in
                    self?.perform?(action)
                }
                addSubview(button)
                return button
            }
        }
        buttons.forEach { $0.isEnabled = !isBusy && actionsEnabled }
        setAccessibilityCustomActions(isBusy || !actionsEnabled ? [] : availableActions.map { action in
            NSAccessibilityCustomAction(name: action.label) { [weak self] in
                guard let self, !self.isBusy, self.actionsEnabled else { return false }
                self.perform?(action)
                return true
            }
        })
        if isBusy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        setAccessibilityLabel("\(container.name), \(container.state.rawValue), \(container.image), \(portsText)")
        needsLayout = true
    }

    private var availableActions: [DockerContainerAction] {
        container?.state.isRunning == true ? [.stop, .restart, .remove] : [.start, .remove]
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let zoom = PilotUIZoomController.shared.factor
        nameLabel.font = PilotTypography.font(size: 13, weight: .medium)
        details.font = PilotTypography.font(size: 11)
        ports.font = PilotTypography.font(size: 11, monospaced: true)
        dot.frame = NSRect(x: 12, y: bounds.midY - 4, width: 8, height: 8)
        let actionsWidth: CGFloat = 112 * zoom
        let portWidth: CGFloat = width > 740 * zoom ? 190 * zoom : 0
        let textWidth = max(70, width - 44 - actionsWidth - portWidth)
        nameLabel.frame = NSRect(x: 30, y: bounds.midY - 23 * zoom, width: textWidth, height: 23 * zoom)
        details.frame = NSRect(x: 30, y: bounds.midY + zoom, width: textWidth, height: 22 * zoom)
        ports.frame = NSRect(x: width - actionsWidth - portWidth - 8, y: bounds.midY - 10 * zoom, width: portWidth, height: 22 * zoom)
        ports.isHidden = portWidth == 0
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: width - 10 - CGFloat(buttons.count - index) * 32 * zoom, y: bounds.midY - 13 * zoom, width: 28 * zoom, height: 26 * zoom)
        }
        progress.frame = NSRect(x: width - actionsWidth - 18, y: bounds.midY - 8, width: 16, height: 16)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshStatusColor()
    }

    private func refreshStatusColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = stateColor.cgColor
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for (index, action) in availableActions.enumerated() {
            let item = NSMenuItem(title: action.label + (action == .remove ? "…" : ""), action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.isEnabled = !isBusy && actionsEnabled
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy Container ID", action: #selector(copyID), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = actionsEnabled
        menu.addItem(copy)
        for port in container?.ports ?? [] {
            guard let published = port.publicPort, (1...65535).contains(published), port.networkProtocol == "tcp" else { continue }
            let item = NSMenuItem(title: "Open localhost:\(published)", action: #selector(openPort(_:)), keyEquivalent: "")
            item.target = self
            item.tag = published
            item.isEnabled = actionsEnabled
            menu.addItem(item)
        }
    }
    @objc private func menuAction(_ sender: NSMenuItem) {
        guard actionsEnabled, !isBusy, availableActions.indices.contains(sender.tag) else { return }
        perform?(availableActions[sender.tag])
    }
    @objc private func copyID() {
        guard actionsEnabled, let container else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(container.id, forType: .string)
    }
    @objc private func openPort(_ sender: NSMenuItem) {
        guard actionsEnabled, (1...65535).contains(sender.tag), let url = URL(string: "http://localhost:\(sender.tag)") else { return }
        NSWorkspace.shared.open(url)
    }
}
