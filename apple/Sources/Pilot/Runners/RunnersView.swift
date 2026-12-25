import AppKit

@MainActor
final class RunnersViewController: NSViewController, PilotPanePresenting, PilotPageToolbarProviding, PilotPageTitleProviding, NSSearchFieldDelegate,
                                   NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    let store: RunnersStore
    private let isLive: Bool
    private let defaults: UserDefaults
    private let observation = RRObservation()
    private let tabs = NSStackView()
    private lazy var tabStrip = PilotTabStrip(stack: tabs)
    private(set) var pageSubtitle: String?
    var onPageTitleChange: (() -> Void)?
    private let error = RRUI.label("", size: 12, color: .systemOrange)
    private lazy var search: NSSearchField = {
        let field = NSSearchField(string: "")
        field.placeholderString = "Filter runners"
        field.setAccessibilityLabel("Filter runners")
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        field.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        let preferredSearchWidth = field.widthAnchor.constraint(equalToConstant: 180)
        preferredSearchWidth.priority = .defaultHigh
        preferredSearchWidth.isActive = true
        return field
    }()
    private lazy var layoutPicker: NSSegmentedControl = {
        let control = NSSegmentedControl(labels: ["3D Fleet", "Compact", "Cards"], trackingMode: .selectOne, target: self, action: #selector(changeLayout))
        control.selectedSegment = RunnerLayout.allCases.firstIndex(of: layout) ?? 0
        control.setAccessibilityLabel("Runner layout")
        // The layouts are views of the same fleet, so they read as tabs.
        if #available(macOS 27.0, *) { control.role = .tabs } else { control.segmentStyle = .capsule }
        control.controlSize = .small
        return control
    }()
    private lazy var refresh = PilotRefreshButton(help: "Refresh", diameter: PilotToolbarGroups.capsuleHeight,
                                                  scalesWithZoom: false) { [weak self] in self?.refreshSelected() }
    private lazy var filters: PilotToolbarGroups = {
        let groups = PilotToolbarGroups()
        groups.setAccessibilityIdentifier("runners.toolbar-controls")
        // The layout tabs stay centered; the filter and refresh sit at the
        // toolbar's trailing edge.
        groups.setGroups([[layoutPicker]])
        return groups
    }()
    private lazy var actions: PilotToolbarGroups = {
        let groups = PilotToolbarGroups(trailingActions: true)
        groups.setAccessibilityIdentifier("runners.toolbar-actions")
        let add = RRButton("Add Source", symbol: "plus") { [weak self] in self?.addSource() }
        add.isBordered = false
        add.isEnabled = isLive
        groups.setGroups([[add], [search]])
        groups.spacing = PilotPageLayout.sectionGap
        // The refresh circle is its own glass surface; wrapping it in a group
        // capsule would stack two glass layers.
        groups.addArrangedSubview(refresh)
        return groups
    }()
    private var filtersLoaded = false
    private var actionsLoaded = false
    var pageToolbarView: NSView {
        loadViewIfNeeded()
        filtersLoaded = true
        layoutPicker.selectedSegment = RunnerLayout.allCases.firstIndex(of: layout) ?? 0
        return filters
    }
    var pageToolbarTrailingView: NSView? {
        loadViewIfNeeded()
        actionsLoaded = true
        syncToolbarActions()
        return actions
    }
    private let body = NSView()
    private let collection = NSCollectionView()
    private let collectionScroll = NSScrollView()
    private let collectionLayout = NSCollectionViewFlowLayout()
    private lazy var fleet = RunnerFleetViewController()
    private var visibleRunners: [GitHubRunner] = []
    private struct RowSignature: Equatable {
        let id: Int
        let name: String
        let hardware: RunnerHardware
        let state: GitHubRunner.State
        let labels: [GitHubRunner.Label]
        let layout: RunnerLayout
    }
    private var rowSignatures: [RowSignature] = []
    private var active = false
    private var refreshTask: Task<Void, Never>?
    private var previousScope: String?
    private struct TabSignature: Equatable {
        let scopes: [RunnerScope]
        let selectedScopeID: String?
        let isLive: Bool
    }
    private var tabSignature: TabSignature?
    private var currentContent: NSView?
    private var layout: RunnerLayout
    private var zoomObservation: RRZoomObservation?

    init(store: RunnersStore, defaults: UserDefaults = .standard, isLive: Bool = true) {
        self.store = store
        self.defaults = defaults
        self.isLive = isLive
        layout = RunnerLayout(rawValue: defaults.string(forKey: "runners.layout") ?? "") ?? .fleet
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        refreshTask?.cancel()
    }

    override func loadView() {
        view = RRBackgroundView()
        tabs.orientation = .horizontal
        tabs.alignment = .centerY
        tabs.spacing = PilotPageLayout.controlGap
        tabStrip.setAccessibilityIdentifier("runners.sources")
        let insets = PilotPageLayout.listInsets
        let header = RRUI.stack([tabStrip, error], spacing: PilotPageLayout.sectionGap)
        header.edgeInsets = NSEdgeInsets(top: insets.top, left: insets.left, bottom: 0, right: insets.right)
        RRUI.fillWidth(header)
        let stack = RRUI.stack([header, body], spacing: PilotPageLayout.sectionGap)
        RRUI.fillWidth(stack)
        RRUI.pin(stack, to: view)
        collectionLayout.sectionInset = NSEdgeInsets(top: 0, left: insets.left, bottom: insets.bottom, right: insets.right)
        collection.collectionViewLayout = collectionLayout
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        collection.register(RunnerCollectionItem.self, forItemWithIdentifier: RunnerCollectionItem.identifier)
        collectionLayout.minimumInteritemSpacing = PilotPageLayout.sectionGap
        collectionLayout.minimumLineSpacing = PilotPageLayout.sectionGap
        collectionScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateCollectionSize),
                                               name: NSView.frameDidChangeNotification, object: collectionScroll.contentView)
        collectionScroll.documentView = collection
        collectionScroll.hasVerticalScroller = true
        collectionScroll.autohidesScrollers = true
        collectionScroll.drawsBackground = false
        zoomObservation = RRZoomObservation { [weak self] in
            guard let self else { return }
            RRUI.zoomControls(in: self.view)
            if self.filtersLoaded { RRUI.zoomControls(in: self.filters) }
            for case let item as RunnerCollectionItem in self.collection.visibleItems() {
                item.refreshZoom()
            }
            self.tabStrip.needsLayout = true
            self.updateCollectionSize()
        }
        render()
    }

    private func syncToolbarActions() {
        guard actionsLoaded else { return }
        if search.stringValue != store.searchText { search.stringValue = store.searchText }
        refresh.isEnabled = isLive && !store.isRefreshing
        refresh.isRefreshing = store.isRefreshing
    }

    override func viewWillAppear() { super.viewWillAppear(); updatePresentation(isActive: true, isSelected: true) }
    override func viewDidDisappear() { super.viewDidDisappear(); updatePresentation(isActive: false, isSelected: false) }
    override func viewDidLayout() {
        super.viewDidLayout()
        updateCollectionSize()
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        if isActive { _ = view }
        guard active != isActive else { return }
        active = isActive
        guard isViewLoaded else { return }
        if active {
            render()
            observation.start(tracking: { [weak self] in
                guard let self else { return }
                _ = self.store.scopes
                _ = self.store.selectedScopeID
                _ = self.store.snapshots
                _ = self.store.refreshing
                _ = self.store.presentations
                _ = self.store.searchText
            }, changed: { [weak self] in self?.render() })
            refreshSelected()
        } else {
            observation.stop()
            refreshTask?.cancel()
            refreshTask = nil
            if fleet.parent != nil { fleet.setPresentationActive(false) }
            for case let item as RunnerCollectionItem in collection.visibleItems() { item.stopHover() }
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        renderTabs()
        let counts = store.snapshot.runners.reduce(into: [GitHubRunner.State: Int]()) { $0[$1.state, default: 0] += 1 }
        let runners = store.visibleRunners
        let status = "\(runners.count) of \(store.snapshot.runners.count) runners · \(counts[.idle, default: 0]) idle · \(counts[.busy, default: 0]) busy · \(counts[.offline, default: 0]) offline"
        if pageSubtitle != status {
            pageSubtitle = status
            onPageTitleChange?()
        }
        syncToolbarActions()
        error.stringValue = store.snapshot.error.map { $0 + (store.snapshot.updatedAt == nil ? "" : " Showing the last successful refresh.") } ?? ""
        error.isHidden = error.stringValue.isEmpty
        if previousScope != store.selectedScopeID {
            previousScope = store.selectedScopeID
            if active { refreshSelected() }
        }
        if store.selectedScope == nil {
            showState("Your Runner Fleet", message: "Add an enterprise, organization, or repository to see its self-hosted runners.", add: true)
        } else if store.snapshot.updatedAt == nil && store.isRefreshing {
            showState("Loading runners…", message: "Fetching runner status from GitHub.")
        } else if store.snapshot.runners.isEmpty {
            showState(store.snapshot.error == nil ? "No Runners" : "Runners Unavailable",
                      message: store.snapshot.error == nil ? "No self-hosted runners are registered for this source." : "Resolve the access or connection issue above, then refresh.")
        } else if runners.isEmpty {
            showState("No Matching Runners", message: "Try a different name, platform, status, or label.")
        } else if layout == .fleet {
            if fleet.parent == nil { addChild(fleet) }
            fleet.onEdit = { [weak self] in self?.edit($0) }
            fleet.configure(runners: runners, scopeName: store.selectedScope?.name ?? "",
                            name: store.displayName(for:), hardware: store.hardware(for:))
            show(fleet.view)
            fleet.setPresentationActive(active)
        } else {
            if fleet.parent != nil { fleet.setPresentationActive(false) }
            let sameOrder = visibleRunners.count == runners.count
                && zip(visibleRunners, runners).allSatisfy { $0.id == $1.id }
            var signatures: [RowSignature] = []
            signatures.reserveCapacity(runners.count)
            for runner in runners {
                signatures.append(RowSignature(
                    id: runner.id,
                    name: store.displayName(for: runner),
                    hardware: store.hardware(for: runner),
                    state: runner.state,
                    labels: runner.labels,
                    layout: layout
                ))
            }
            visibleRunners = runners
            show(collectionScroll)
            updateCollectionSize()
            if !sameOrder {
                collection.reloadData()
            } else {
                var changedIndexPaths: Set<IndexPath> = []
                for index in signatures.indices where !rowSignatures.indices.contains(index) || signatures[index] != rowSignatures[index] {
                    changedIndexPaths.insert(IndexPath(item: index, section: 0))
                }
                if !changedIndexPaths.isEmpty {
                    collection.reloadItems(at: changedIndexPaths)
                }
            }
            rowSignatures = signatures
        }
    }

    private func renderTabs() {
        let signature = TabSignature(scopes: store.scopes, selectedScopeID: store.selectedScopeID, isLive: isLive)
        guard tabSignature != signature else { return }
        tabSignature = signature
        tabStrip.needsLayout = true
        RRUI.clear(tabs)
        for scope in store.scopes {
            let button = RRButton(scope.name, symbol: scope.kind.symbol) { [weak self] in
                self?.store.selectedScopeID = scope.id
                self?.store.searchText = ""
                self?.render()
            }
            button.setButtonType(.pushOnPushOff)
            button.state = scope.id == store.selectedScopeID ? .on : .off
            button.applyPilotGlassStyle()
            let menu = NSMenu()
            menu.autoenablesItems = false
            if let url = scope.settingsURL {
                menu.addItem(RRMenuItem("Open Runner Settings on GitHub", enabled: isLive) { [weak self] in
                    guard self?.isLive == true else { return }
                    NSWorkspace.shared.open(url)
                })
            }
            menu.addItem(RRMenuItem("Remove Tab", enabled: isLive) { [weak self] in self?.remove(scope) })
            button.menu = menu
            tabs.addArrangedSubview(button)
            if scope.id == store.selectedScopeID {
                let close = RRButton("", symbol: "xmark") { [weak self] in self?.remove(scope) }
                close.applyPilotGlassStyle()
                close.borderShape = .circle
                close.widthAnchor.constraint(equalTo: close.heightAnchor).isActive = true
                close.isEnabled = isLive
                close.setAccessibilityLabel("Remove \(scope.name) source")
                tabs.addArrangedSubview(close)
            }
        }
        tabStrip.isHidden = store.scopes.isEmpty
    }

    private func remove(_ scope: RunnerScope) {
        guard isLive else { return }
        store.remove(scope)
        render()
    }

    private func show(_ content: NSView) {
        guard currentContent !== content else { return }
        currentContent?.removeFromSuperview()
        currentContent = content
        var insets = content === collectionScroll ? NSEdgeInsets() : PilotPageLayout.listInsets
        insets.top = 0
        RRUI.pin(content, to: body, insets: insets)
    }

    private func showState(_ title: String, message: String, add: Bool = false) {
        if fleet.parent != nil { fleet.setPresentationActive(false) }
        let stack = RRUI.stack([RRUI.label(title, size: 21, weight: .semibold), RRUI.label(message, color: .secondaryLabelColor)], spacing: 14)
        stack.alignment = .centerX
        if add {
            let button = RRButton("Add Runner Source", symbol: "plus") { [weak self] in self?.addSource() }
            button.isEnabled = isLive
            stack.addArrangedSubview(button)
        }
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
        ])
        show(container)
    }

    @objc private func updateCollectionSize() {
        let available = collectionScroll.contentSize.width - collectionLayout.sectionInset.left - collectionLayout.sectionInset.right
        guard available > 0 else { return }
        let gap = collectionLayout.minimumInteritemSpacing
        let columns = max(1, floor((available + gap) / (layout.minimumWidth * RRUI.zoom + gap)))
        let size = NSSize(width: floor((available - (columns - 1) * gap) / columns), height: (layout == .compact ? 88 : 226) * RRUI.zoom)
        if collectionLayout.itemSize != size { collectionLayout.itemSize = size; collectionLayout.invalidateLayout() }
    }

    private func refreshSelected() {
        guard isLive, !store.isRefreshing else { return }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.store.refreshSelected()
            guard !Task.isCancelled else { return }
            self.render()
        }
    }

    func controlTextDidChange(_ obj: Notification) { store.searchText = search.stringValue; render() }
    @objc private func changeLayout() {
        guard RunnerLayout.allCases.indices.contains(layoutPicker.selectedSegment) else { return }
        layout = RunnerLayout.allCases[layoutPicker.selectedSegment]
        if isLive { defaults.set(layout.rawValue, forKey: "runners.layout") }
        render()
    }

    private func addSource() {
        guard isLive, let parent = view.window, parent.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Add Runner Source"
        alert.addButton(withTitle: "Add Source")
        alert.addButton(withTitle: "Cancel")
        let form = RunnerSourceForm()
        alert.accessoryView = form
        alert.buttons[0].isEnabled = false
        form.onValidityChanged = { [weak alert] valid in alert?.buttons.first?.isEnabled = valid }
        alert.beginSheetModal(for: parent) { [weak self] response in
            guard response == .alertFirstButtonReturn, let scope = form.scope else { return }
            self?.store.add(scope)
            self?.render()
        }
        alert.window.makeFirstResponder(form.name)
    }

    private func edit(_ runner: GitHubRunner) {
        guard isLive, let parent = view.window, parent.attachedSheet == nil, let scope = store.selectedScope else { return }
        let alert = NSAlert()
        alert.messageText = "Edit Device"
        alert.informativeText = runner.name
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let form = RunnerPresentationForm(runner: runner, presentation: store.presentation(for: runner))
        alert.accessoryView = form
        alert.beginSheetModal(for: parent) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.store.savePresentation(form.presentation, runner: runner, scope: scope)
            self?.render()
        }
        alert.window.makeFirstResponder(form.name)
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { visibleRunners.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: RunnerCollectionItem.identifier, for: indexPath)
        guard let card = item as? RunnerCollectionItem, visibleRunners.indices.contains(indexPath.item) else { return item }
        let runner = visibleRunners[indexPath.item]
        card.configure(runner: runner, name: store.displayName(for: runner), hardware: store.hardware(for: runner), compact: layout == .compact, canEdit: isLive) { [weak self] in self?.edit(runner) }
        return card
    }
}

private enum RunnerLayout: String, CaseIterable {
    case fleet, compact, cards
    var minimumWidth: CGFloat { self == .compact ? 236 : 240 }
}

@MainActor
private final class RunnerCardLabel: NSTextField {
    var baseFontSize: CGFloat
    var fontWeight: NSFont.Weight

    init(size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) {
        self.baseFontSize = size
        self.fontWeight = weight
        super.init(frame: .zero)
        textColor = color
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        lineBreakMode = .byWordWrapping
        maximumNumberOfLines = 0
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshZoom()
    }

    required init?(coder: NSCoder) { nil }

    func refreshZoom() {
        font = PilotTypography.font(size: baseFontSize, weight: fontWeight)
        invalidateIntrinsicContentSize()
    }
}

@MainActor
private final class RunnerCardEditButton: NSButton {
    var onAction: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        bezelStyle = .rounded
        borderShape = .circle
        controlSize = .small
        image = RunnerImageCache.pencil
        imagePosition = .imageOnly
        toolTip = "Edit Device…"
        target = self
        action = #selector(invoke)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func invoke() { onAction() }
}

@MainActor
private final class RunnerCollectionItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("runner.card")
    private var hoverTask: Task<Void, Never>?
    private var popover: NSPopover?
    private var builtCompactMode: Bool?

    private let hardwareImageView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.contentTintColor = .labelColor
        return view
    }()
    private lazy var imageWidth = hardwareImageView.widthAnchor.constraint(equalToConstant: 58)
    private lazy var imageHeight = hardwareImageView.heightAnchor.constraint(equalToConstant: 58)
    private let headingLabel = RunnerCardLabel(size: 15, weight: .semibold)
    private let statusLabel = RunnerCardLabel(size: 11, weight: .medium)
    private let hardwareLabel = RunnerCardLabel(size: 12, color: .secondaryLabelColor)
    private let platformLabel = RunnerCardLabel(size: 11, color: .secondaryLabelColor)
    private let labelsLabel = RunnerCardLabel(size: 11, color: .secondaryLabelColor)
    private let rawNameLabel = RunnerCardLabel(size: 11, color: .secondaryLabelColor)
    private let editButton = RunnerCardEditButton()
    private var rootStack: NSStackView?
    private var editMenuItem: RRMenuItem?

    private var currentRunner: GitHubRunner?
    private var currentName = ""
    private var currentHardware: RunnerHardware = .mac
    private var isCompactMode = false
    private var onEdit: (() -> Void)?

    override func loadView() {
        let surface = RunnerCardSurface()
        view = surface
        headingLabel.maximumNumberOfLines = 1
        headingLabel.lineBreakMode = .byTruncatingMiddle
        labelsLabel.maximumNumberOfLines = 2
        imageWidth.isActive = true
        imageHeight.isActive = true
        editButton.onAction = { [weak self] in
            self?.stopHover()
            self?.onEdit?()
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = RRMenuItem("Edit Device…", enabled: true) { [weak self] in
            self?.stopHover()
            self?.onEdit?()
        }
        menu.addItem(item)
        editMenuItem = item
        surface.menu = menu
        surface.setAccessibilityRole(.button)
        surface.onDoubleClick = { [weak self] in self?.onEdit?() }
        surface.onHover = { [weak self, weak surface] inside, point in
            guard let self else { return }
            self.stopHover()
            guard self.isCompactMode, inside, let surface,
                  !self.editButton.bounds.contains(self.editButton.convert(point, from: surface)),
                  let runner = self.currentRunner else { return }
            let name = self.currentName
            let hardware = self.currentHardware
            self.hoverTask = Task { @MainActor [weak self, weak surface] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self, let surface, surface.window != nil else { return }
                let popover = NSPopover()
                popover.behavior = .transient
                popover.contentViewController = RunnerDetailsViewController(runner: runner, name: name, hardware: hardware)
                self.popover = popover
                popover.show(relativeTo: surface.bounds, of: surface, preferredEdge: .maxY)
            }
        }
    }

    override func prepareForReuse() { super.prepareForReuse(); stopHover() }
    func stopHover() { hoverTask?.cancel(); hoverTask = nil; popover?.close(); popover = nil }

    func refreshZoom() {
        headingLabel.refreshZoom()
        statusLabel.refreshZoom()
        hardwareLabel.refreshZoom()
        platformLabel.refreshZoom()
        labelsLabel.refreshZoom()
        rawNameLabel.refreshZoom()
    }

    private func ensureLayout(compact: Bool, in surface: RunnerCardSurface) {
        guard builtCompactMode != compact else { return }
        builtCompactMode = compact
        rootStack?.removeFromSuperview()
        for child in [hardwareImageView, headingLabel, statusLabel, hardwareLabel, platformLabel, labelsLabel, rawNameLabel, editButton] as [NSView] {
            child.removeFromSuperview()
        }
        let imageSize: CGFloat = compact ? 44 : 58
        imageWidth.constant = imageSize
        imageHeight.constant = imageSize
        headingLabel.baseFontSize = compact ? 13 : 15
        headingLabel.refreshZoom()

        let stack: NSStackView
        if compact {
            let text = RRUI.stack([headingLabel, statusLabel], spacing: 6)
            text.setContentHuggingPriority(.init(1), for: .horizontal)
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack = RRUI.stack([hardwareImageView, text, editButton], axis: .horizontal, spacing: 12)
            stack.distribution = .fill
        } else {
            let footer = RRUI.stack([rawNameLabel, RRUI.spacer(), editButton], axis: .horizontal)
            footer.distribution = .fill
            stack = RRUI.stack([
                RRUI.stack([hardwareImageView, RRUI.spacer(), statusLabel], axis: .horizontal),
                headingLabel,
                hardwareLabel,
                platformLabel,
                labelsLabel,
                footer,
            ], spacing: 8)
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        RRUI.pin(stack, to: surface, inset: 12)
        rootStack = stack
    }

    func configure(runner: GitHubRunner, name: String, hardware: RunnerHardware, compact: Bool, canEdit: Bool, edit: @escaping () -> Void) {
        stopHover()
        guard let surface = view as? RunnerCardSurface else { return }
        currentRunner = runner
        currentName = name
        currentHardware = hardware
        isCompactMode = compact
        onEdit = edit
        ensureLayout(compact: compact, in: surface)

        hardwareImageView.image = RunnerImageCache.image(for: hardware)
        hardwareImageView.setAccessibilityLabel(hardware.title)
        hardwareImageView.alphaValue = compact && runner.state == .offline ? 0.6 : 1

        headingLabel.stringValue = name
        headingLabel.toolTip = name
        statusLabel.stringValue = "● \(runner.state.rawValue)"
        statusLabel.textColor = runner.state.fleetColor
        editButton.isEnabled = canEdit
        editButton.setAccessibilityLabel("Edit \(name)")
        editMenuItem?.isEnabled = canEdit

        if !compact {
            hardwareLabel.stringValue = hardware.title
            if let architecture = runner.architecture {
                platformLabel.stringValue = "\(runner.platform) · \(architecture)"
            } else {
                platformLabel.stringValue = runner.platform
            }
            if runner.labels.isEmpty {
                labelsLabel.stringValue = ""
                labelsLabel.toolTip = ""
            } else {
                let labelNames = runner.labels.map(\.name)
                labelsLabel.stringValue = labelNames.joined(separator: " · ")
                labelsLabel.toolTip = labelNames.joined(separator: ", ")
            }
            rawNameLabel.stringValue = name == runner.name ? "" : runner.name
        }

        surface.setAccessibilityLabel("\(name), \(hardware.title), \(runner.state.rawValue)")
    }
}

@MainActor
final class RunnerDetailsViewController: NSViewController {
    private let runner: GitHubRunner
    private let name: String
    private let hardware: RunnerHardware
    init(runner: GitHubRunner, name: String, hardware: RunnerHardware) {
        self.runner = runner; self.name = name; self.hardware = hardware
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        let stack = RRUI.stack([
            RRUI.stack([runnerImage(hardware, size: 52), RRUI.stack([
                RRUI.label(name, size: 15, weight: .semibold),
                RRUI.label("● \(runner.state.rawValue)", size: 12, color: runner.state.fleetColor),
            ])], axis: .horizontal),
            RRUI.label("Hardware: \(hardware.title)", size: 12),
            RRUI.label("Platform: \([runner.platform, runner.architecture].compactMap { $0 }.joined(separator: " · "))", size: 12),
        ], spacing: 12)
        if name != runner.name { stack.addArrangedSubview(RRUI.label("Runner: \(runner.name)", size: 12)) }
        if !runner.labels.isEmpty {
            let labels = RRUI.label("Labels: \(runner.labels.map(\.name).joined(separator: ", "))", size: 11)
            labels.isSelectable = true
            stack.addArrangedSubview(labels)
        }
        let detailHeight = min(480, 190 + CGFloat(runner.labels.map(\.name).joined(separator: ", ").count / 40 + 1) * 16)
        preferredContentSize = NSSize(width: 340 * RRUI.zoom, height: detailHeight * RRUI.zoom)
        view = RRBackgroundView(frame: NSRect(origin: .zero, size: preferredContentSize))
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = RRDocumentView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        RRUI.pin(stack, to: document, inset: 16)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        RRUI.pin(scroll, to: view)
    }
}

@MainActor
private enum RunnerImageCache {
    private static var cache: [RunnerHardware: NSImage] = [:]
    static let pencil = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Edit Device")

    static func image(for hardware: RunnerHardware) -> NSImage? {
        if let cached = cache[hardware] { return cached }
        let resolved = hardware.assetName.flatMap { NSImage(named: $0) }
            ?? NSImage(systemSymbolName: hardware.symbol, accessibilityDescription: hardware.title)
        if let resolved { cache[hardware] = resolved }
        return resolved
    }
}

@MainActor
private func runnerImage(_ hardware: RunnerHardware, size: CGFloat) -> NSImageView {
    let view = NSImageView()
    view.image = RunnerImageCache.image(for: hardware)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.contentTintColor = .labelColor
    view.widthAnchor.constraint(equalToConstant: size).isActive = true
    view.heightAnchor.constraint(equalToConstant: size).isActive = true
    view.setAccessibilityLabel(hardware.title)
    return view
}

@MainActor
private final class RunnerCardSurface: NSView {
    var onHover: (Bool, NSPoint) -> Void = { _, _ in }
    var onDoubleClick: () -> Void = {}
    private var tracking: NSTrackingArea?
    private let material = PilotMaterialView(content: NSView(), cornerRadius: PilotPageCard.cornerRadius)
    private let borderOverlay = PilotSurfaceBorderView(cornerRadius: PilotPageCard.cornerRadius)
    override var acceptsFirstResponder: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        PilotPageCard.round(self)
        material.showsBorder = false
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material)
        borderOverlay.frame = bounds
        borderOverlay.autoresizingMask = [.width, .height]
        addSubview(borderOverlay)
        updateBackground(false)
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBackground(false) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
        updateBackground(false)
    }
    override func mouseEntered(with event: NSEvent) { updateBackground(true); onHover(true, convert(event.locationInWindow, from: nil)) }
    override func mouseMoved(with event: NSEvent) { onHover(true, convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { updateBackground(false); onHover(false, .zero) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { onDoubleClick() } else { super.mouseDown(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 { onDoubleClick() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool { onDoubleClick(); return true }
    private func updateBackground(_ hovered: Bool) {
        material.tintColor = hovered ? NSColor.labelColor.withAlphaComponent(0.08) : nil
    }
}

@MainActor
private final class RunnerSourceForm: NSView, NSTextFieldDelegate {
    let name = NSTextField(string: "")
    private let kind = NSPopUpButton()
    private let help = RRUI.label("", size: 11, color: .secondaryLabelColor)
    var onValidityChanged: (Bool) -> Void = { _ in }
    var scope: RunnerScope? { RunnerScope.parse(name.stringValue, kind: RunnerScope.Kind.allCases[kind.indexOfSelectedItem]) }
    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 420 * RRUI.zoom, height: 160 * RRUI.zoom))
        kind.addItems(withTitles: RunnerScope.Kind.allCases.map(\.title))
        kind.target = self
        kind.action = #selector(update)
        kind.setAccessibilityLabel("Runner source type")
        name.delegate = self
        name.setAccessibilityLabel("Source name")
        let stack = RRUI.stack([kind, RRUI.label("Source name", weight: .medium), name, help], spacing: 10)
        RRUI.fillWidth(stack)
        RRUI.pin(stack, to: self)
        RRUI.zoomControls(in: self)
        update()
    }
    required init?(coder: NSCoder) { nil }
    func controlTextDidChange(_ obj: Notification) { update() }
    @objc private func update() {
        let selected = RunnerScope.Kind.allCases[kind.indexOfSelectedItem]
        name.placeholderString = selected.inputPlaceholder
        help.stringValue = selected == .enterprise
            ? "Uses your GitHub CLI account. Enterprise runners need the manage_runners:enterprise token scope."
            : "Uses your GitHub CLI account. You need access to view this source's self-hosted runners."
        onValidityChanged(scope != nil)
    }
}

@MainActor
private final class RunnerPresentationForm: NSView {
    let name = NSTextField(string: "")
    private let hardware = NSPopUpButton()
    var presentation: RunnerPresentation {
        RunnerPresentation(name: name.stringValue, hardware: hardware.indexOfSelectedItem == 0 ? nil : RunnerHardware.allCases[hardware.indexOfSelectedItem - 1])
    }
    init(runner: GitHubRunner, presentation: RunnerPresentation) {
        super.init(frame: NSRect(x: 0, y: 0, width: 420 * RRUI.zoom, height: 210 * RRUI.zoom))
        name.stringValue = presentation.name
        name.placeholderString = runner.name
        name.setAccessibilityLabel("Display name")
        hardware.addItem(withTitle: "Automatic (\(RunnerHardware.inferred(for: runner).title))")
        hardware.addItems(withTitles: RunnerHardware.allCases.map(\.title))
        hardware.selectItem(at: presentation.hardware.flatMap { RunnerHardware.allCases.firstIndex(of: $0).map { $0 + 1 } } ?? 0)
        hardware.setAccessibilityLabel("Hardware")
        let reset = RRButton("Reset to Defaults") { [weak name, weak hardware] in name?.stringValue = ""; hardware?.selectItem(at: 0) }
        let stack = RRUI.stack([
            RRUI.label("Display name", weight: .medium), name,
            RRUI.label("Hardware", weight: .medium), hardware,
            RRUI.label("Device names and images are saved in Pilot. Runner labels come from GitHub.", size: 11, color: .secondaryLabelColor), reset,
        ], spacing: 8)
        RRUI.fillWidth(stack)
        RRUI.pin(stack, to: self)
        RRUI.zoomControls(in: self)
    }
    required init?(coder: NSCoder) { nil }
}
