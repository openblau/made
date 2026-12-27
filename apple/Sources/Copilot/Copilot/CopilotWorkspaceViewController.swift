import UIKit

/// The centre column: the selected workspace's panes laid out along the same
/// axis and in the same proportions as on Pilot.
@MainActor
final class CopilotWorkspaceViewController: UIViewController {
    private let store: CopilotStore
    var onToggleInspector: () -> Void = {}

    private let stack = UIStackView()
    private var paneViews: [UUID: CopilotPaneView] = [:]
    private var sizeConstraints: [NSLayoutConstraint] = []
    private var renderedWorkspace: CopilotSync.Workspace?
    private var observer: (any NSObjectProtocol)?
    private var needsRender = false
    private lazy var inspectorButton = UIBarButtonItem(
        image: UIImage(systemName: "sidebar.trailing"), style: .plain, target: self, action: #selector(inspectorTapped)
    )
    private lazy var addButton = UIBarButtonItem(image: UIImage(systemName: "plus"), menu: makeAddPaneMenu())

    init(store: CopilotStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        view.accessibilityIdentifier = "kneeboard.workspace"
        navigationItem.largeTitleDisplayMode = .never
        inspectorButton.accessibilityLabel = "Inspector"
        inspectorButton.accessibilityIdentifier = "kneeboard.inspector.toggle"
        addButton.accessibilityLabel = "Add Pane"
        addButton.accessibilityIdentifier = "kneeboard.pane.add"
        navigationItem.rightBarButtonItems = [inspectorButton, addButton]

        stack.spacing = LiquidGlassMetrics.Spacing.xSmall
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let guide = view.safeAreaLayoutGuide
        let inset = LiquidGlassMetrics.Spacing.xSmall
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: inset),
            stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -inset),
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -inset),
        ])

        observer = NotificationCenter.default.addObserver(forName: CopilotStore.didChange, object: store, queue: .main) { [weak self] notification in
            let changes = CopilotStore.changes(from: notification)
            MainActor.assumeIsolated { self?.storeChanged(changes) }
        }
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if needsRender {
            needsRender = false
            render()
        }
    }

    func setInspectorVisible(_ visible: Bool) {
        inspectorButton.isSelected = visible
    }

    @objc private func inspectorTapped() { onToggleInspector() }

    private func makeAddPaneMenu() -> UIMenu {
        UIMenu(children: CopilotSync.PaneKind.allCases.filter(\.canBeAddedRemotely).map { kind in
            UIAction(title: kind.displayName, image: UIImage(systemName: kind.systemImageName)) { [weak self] _ in
                guard let self, let workspace = self.store.selectedWorkspace else { return }
                self.store.addPane(kind, to: workspace)
            }
        })
    }

    private func storeChanged(_ changes: CopilotStore.Change) {
        let relevant: CopilotStore.Change = [.state, .selection, .connection]
        guard !changes.isDisjoint(with: relevant) else { return }
        if view.window == nil {
            needsRender = true
            return
        }
        render()
    }

    // MARK: - Rendering

    private func render() {
        guard isViewLoaded else { return }
        guard let workspace = store.selectedWorkspace else {
            renderedWorkspace = nil
            title = nil
            navigationItem.subtitle = nil
            addButton.isEnabled = false
            if !paneViews.isEmpty { setPanes([], axis: .vertical) }
            var configuration = UIContentUnavailableConfiguration.empty()
            configuration.image = UIImage(systemName: store.isConnected ? "square.stack.3d.up" : "antenna.radiowaves.left.and.right")
            configuration.text = store.isConnected ? "No Workspace Selected" : "Searching for Pilot"
            configuration.secondaryText = store.isConnected
                ? "Choose a workspace from the sidebar."
                : "Workspaces appear here once this iPad is paired with Pilot on your Mac."
            contentUnavailableConfiguration = configuration
            return
        }
        if contentUnavailableConfiguration != nil { contentUnavailableConfiguration = nil }
        if title != workspace.name { title = workspace.name }
        let subtitle = store.isConnected ? workspace.branch.map { "⑂ \($0)" } : "Offline · last synced state"
        if navigationItem.subtitle != subtitle { navigationItem.subtitle = subtitle }
        let canAdd = store.isConnected && workspace.panes.count < CopilotSync.maxPanesPerWorkspace
        if addButton.isEnabled != canAdd { addButton.isEnabled = canAdd }

        if Self.layoutDiffers(from: renderedWorkspace, to: workspace) {
            setPanes(workspace.panes, axis: workspace.axis)
        }
        renderedWorkspace = workspace
        let selected = store.selectedPaneID(in: workspace)
        for pane in workspace.panes {
            paneViews[pane.id]?.configure(
                pane: pane, job: store.job(forPane: pane.id), isSelected: pane.id == selected,
                canClose: store.isConnected, isOffline: !store.isConnected
            )
        }
    }

    private static func layoutDiffers(from previous: CopilotSync.Workspace?, to next: CopilotSync.Workspace) -> Bool {
        guard let previous,
              previous.axis == next.axis,
              previous.panes.count == next.panes.count else { return true }
        for index in next.panes.indices {
            let oldPane = previous.panes[index]
            let newPane = next.panes[index]
            if oldPane.id != newPane.id
                || oldPane.sizeFraction != newPane.sizeFraction
                || oldPane.isCollapsed != newPane.isCollapsed {
                return true
            }
        }
        return false
    }

    /// Pilot's "vertical" axis puts panes side by side, split by vertical
    /// dividers; "horizontal" stacks them.
    private func setPanes(_ panes: [CopilotSync.Pane], axis: CopilotSync.Axis) {
        NSLayoutConstraint.deactivate(sizeConstraints)
        sizeConstraints = []
        stack.axis = axis == .vertical ? .horizontal : .vertical
        let keep = Set(panes.map(\.id))
        for (id, view) in paneViews where !keep.contains(id) {
            view.removeFromSuperview()
            paneViews[id] = nil
        }
        for (index, pane) in panes.enumerated() {
            let view = paneViews[pane.id] ?? makePaneView(pane)
            paneViews[pane.id] = view
            stack.insertArrangedSubview(view, at: index)
        }

        // Collapsed panes keep only their header; the rest share the space
        // in Pilot's proportions (equal shares when it reports none).
        let open = panes.filter { !$0.isCollapsed }
        let total = open.reduce(0) { $0 + ($1.sizeFraction ?? 0) }
        let usesFractions = total > 0 && open.allSatisfy { ($0.sizeFraction ?? 0) > 0 }
        guard let first = open.first, let firstView = paneViews[first.id] else { return }
        let dimension: (UIView) -> NSLayoutDimension = { [stack] in stack.axis == .horizontal ? $0.widthAnchor : $0.heightAnchor }
        for pane in panes {
            guard let view = paneViews[pane.id] else { continue }
            if pane.isCollapsed {
                sizeConstraints.append(dimension(view).constraint(equalToConstant: CopilotPaneView.collapsedLength))
            } else if pane.id != first.id {
                let ratio = usesFractions ? CGFloat((pane.sizeFraction ?? 1) / (first.sizeFraction ?? 1)) : 1
                let constraint = dimension(view).constraint(equalTo: dimension(firstView), multiplier: ratio)
                constraint.priority = .defaultHigh
                sizeConstraints.append(constraint)
            }
        }
        NSLayoutConstraint.activate(sizeConstraints)
    }

    private func makePaneView(_ pane: CopilotSync.Pane) -> CopilotPaneView {
        let view = CopilotPaneView()
        view.onSelect = { [weak self] in
            guard let self, let workspace = self.store.selectedWorkspace else { return }
            self.store.selectPane(pane.id, in: workspace.id)
        }
        view.onClose = { [weak self] in
            guard let self, let workspace = self.store.selectedWorkspace,
                  let current = workspace.panes.first(where: { $0.id == pane.id }) else { return }
            self.store.closePane(current, in: workspace)
        }
        return view
    }
}

/// One pane: a header with its kind, title and close button over its body.
///
/// The body is a native summary of the pane (what it is, where it points and
/// what its agent is doing). Live terminal and agent chat content are not
/// part of this build.
@MainActor
final class CopilotPaneView: UIView {
    static let headerHeight: CGFloat = 44
    static let collapsedLength = headerHeight + 2 * LiquidGlassMetrics.Spacing.xSmall

    private struct RenderState: Equatable {
        let pane: CopilotSync.Pane
        let job: CopilotSync.Job?
        let isSelected: Bool
        let canClose: Bool
        let isOffline: Bool
    }

    var onSelect: () -> Void = {}
    var onClose: () -> Void = {}

    private let header = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let body = UIStackView()
    private let glyph = UIImageView()
    private let kindLabel = UILabel()
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let statusIcon = UIImageView()
    private let status = UIStackView()
    private let noteLabel = UILabel()
    private var renderedState: RenderState?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = LiquidGlassMetrics.Radius.panel
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        clipsToBounds = true

        header.translatesAutoresizingMaskIntoConstraints = false
        header.cornerConfiguration = .capsule()
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = .init(textStyle: .subheadline)
        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingMiddle
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.tintColor = .secondaryLabel
        closeButton.accessibilityLabel = "Close Pane"
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        for view in [icon, titleLabel, closeButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.contentView.addSubview(view)
        }

        body.axis = .vertical
        body.alignment = .center
        body.spacing = LiquidGlassMetrics.Spacing.xSmall
        body.translatesAutoresizingMaskIntoConstraints = false
        glyph.contentMode = .scaleAspectFit
        glyph.tintColor = .secondaryLabel
        glyph.preferredSymbolConfiguration = .init(pointSize: 40, weight: .regular)
        kindLabel.font = .preferredFont(forTextStyle: .headline)
        detailLabel.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.font = .preferredFont(forTextStyle: .footnote).withWeight(.medium)
        status.addArrangedSubview(statusIcon)
        status.addArrangedSubview(statusLabel)
        status.alignment = .center
        status.spacing = LiquidGlassMetrics.Spacing.xxSmall
        status.isLayoutMarginsRelativeArrangement = true
        status.directionalLayoutMargins = .init(top: 5, leading: 10, bottom: 5, trailing: 10)
        status.layer.cornerRadius = LiquidGlassMetrics.Radius.card
        status.layer.cornerCurve = .continuous
        statusIcon.preferredSymbolConfiguration = .init(textStyle: .footnote)
        statusIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusIcon.isAccessibilityElement = false
        noteLabel.font = .preferredFont(forTextStyle: .footnote)
        noteLabel.textColor = .secondaryLabel
        for label in [kindLabel, detailLabel, statusLabel, noteLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
            label.numberOfLines = label === detailLabel ? 1 : 0
        }
        for view in [glyph, kindLabel, detailLabel, status, noteLabel] as [UIView] { body.addArrangedSubview(view) }
        body.setCustomSpacing(LiquidGlassMetrics.Spacing.small, after: glyph)

        addSubview(header)
        addSubview(body)
        let inset = LiquidGlassMetrics.Spacing.small
        let margin = LiquidGlassMetrics.Spacing.xSmall
        let centered = body.centerYAnchor.constraint(equalTo: centerYAnchor, constant: Self.headerHeight / 2)
        centered.priority = .defaultLow
        // Keep a 44-point close target on a collapsed vertical strip. The
        // title and summary may have no room during a split-view resize.
        let titleEnd = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -margin)
        let summaryTop = body.topAnchor.constraint(greaterThanOrEqualTo: header.bottomAnchor, constant: inset)
        let summaryBottom = body.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -inset)
        for constraint in [titleEnd, summaryTop, summaryBottom] { constraint.priority = .init(999) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: margin),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            icon.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: inset),
            icon.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 22),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: LiquidGlassMetrics.Spacing.xSmall),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleEnd,
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),
            centered,
            summaryTop, summaryBottom,
            body.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: inset),
            body.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset),
            body.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(paneTapped)))
        isAccessibilityElement = false
        accessibilityIdentifier = "kneeboard.pane"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CopilotPaneView, _) in view.updateBorderColor() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let narrow = header.bounds.width < 100
        titleLabel.isHidden = narrow
        icon.isHidden = narrow && !closeButton.isHidden
    }

    func configure(pane: CopilotSync.Pane, job: CopilotSync.Job?, isSelected: Bool, canClose: Bool, isOffline: Bool) {
        let nextState = RenderState(pane: pane, job: job, isSelected: isSelected, canClose: canClose, isOffline: isOffline)
        guard nextState != renderedState else { return }
        let previous = renderedState
        renderedState = nextState

        if previous?.pane.kind != pane.kind {
            let symbolImage = UIImage(systemName: pane.kind.systemImageName)
            icon.image = symbolImage
            glyph.image = symbolImage
            kindLabel.text = pane.kind.displayName
        }
        titleLabel.text = pane.title
        closeButton.isHidden = !canClose
        detailLabel.text = [pane.droneName, pane.droneStatus, pane.detail].compactMap { $0 }.joined(separator: " · ")
        detailLabel.isHidden = detailLabel.text?.isEmpty != false
        if let job {
            statusLabel.text = "\(job.agentName) · \(job.statusText)"
            let tint = CopilotSidebarViewController.tint(for: job)
            statusIcon.image = UIImage(systemName: CopilotSidebarViewController.symbol(for: job))
            statusIcon.tintColor = tint
            status.backgroundColor = tint.withAlphaComponent(0.13)
        }
        status.isHidden = job == nil
        noteLabel.text = isOffline ? "Last state synced from Pilot" : Self.note(for: pane.kind)
        body.isHidden = pane.isCollapsed
        if previous == nil || previous?.isSelected != isSelected {
            updateBorderColor()
        }
        header.accessibilityLabel = "\(pane.title), \(pane.kind.displayName)" + (isSelected ? ", selected" : "")
    }

    static func note(for kind: CopilotSync.PaneKind) -> String {
        switch kind {
        case .terminal, .agentChat: "Running on Pilot. Live content is not shown on Copilot yet."
        case .newTab: "Choose what to open on Pilot."
        default: "Open on Pilot to use this pane."
        }
    }

    private func updateBorderColor() {
        let selected = renderedState?.isSelected == true
        let contrast = traitCollection.accessibilityContrast == .high
        let isDark = traitCollection.userInterfaceStyle == .dark
        let restingAlpha = contrast
            ? LiquidGlassMetrics.Stroke.increasedContrastOpacity
            : (isDark ? LiquidGlassMetrics.Stroke.darkOpacity : LiquidGlassMetrics.Stroke.lightOpacity)
        let color: UIColor = selected ? .tintColor : UIColor.label.withAlphaComponent(restingAlpha)
        icon.tintColor = selected ? .tintColor : .secondaryLabel
        glyph.tintColor = icon.tintColor
        layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        layer.borderWidth = selected
            ? (contrast ? 3 : 1.5)
            : (contrast ? LiquidGlassMetrics.Stroke.increasedContrastWidth : LiquidGlassMetrics.Stroke.width)
    }

    @objc private func paneTapped() { onSelect() }
    @objc private func closeTapped() { onClose() }
}
