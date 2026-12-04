import UIKit

/// The left column: a Workspaces | Inbox switcher over one list, the same
/// two modes as Pilot's sidebar.
@MainActor
final class CopilotSidebarViewController: UIViewController, UICollectionViewDelegate {
    private enum Section: Hashable {
        case pinned, workspaces
        case jobs(CopilotSync.JobState)

        var title: String {
            switch self {
            case .pinned: "Pinned"
            case .workspaces: "Workspaces"
            case .jobs(let state): state.title
            }
        }
    }

    private enum Item: Hashable {
        case workspace(UUID)
        case group(UUID)
        case job(UUID)
    }

    private let store: CopilotStore
    /// True in a compact window, where selecting a row pushes the workspace.
    private let isCompact: Bool
    var onPresentSettings: () -> Void = {}
    var onPresentDashboard: () -> Void = {}

    private let switcher = UISegmentedControl(items: ["Workspaces", "Inbox"])
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
    private lazy var dataSource = makeDataSource()
    private let statusButton = UIButton(configuration: .plain())
    private var observer: NSObjectProtocol?
    /// What each row last rendered, so a changed badge reconfigures its cell.
    private var renderedRows: [Item: AnyHashable] = [:]

    init(store: CopilotStore, isCompact: Bool = false) {
        self.store = store
        self.isCompact = isCompact
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        switcher.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        switcher.accessibilityIdentifier = "kneeboard.sidebar.mode"
        navigationItem.titleView = switcher
        navigationItem.largeTitleDisplayMode = .never

        collectionView.delegate = self
        collectionView.backgroundColor = .clear
        collectionView.accessibilityIdentifier = "kneeboard.sidebar.list"
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        statusButton.showsMenuAsPrimaryAction = true
        statusButton.accessibilityIdentifier = "kneeboard.status"
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: statusButton)

        observer = NotificationCenter.default.addObserver(forName: CopilotStore.didChange, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render(animated: true) }
        }
        render(animated: false)
    }

    // MARK: - Layout and cells

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] _, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: self?.isCompact == true ? .insetGrouped : .sidebar)
            configuration.headerMode = .supplementary
            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.swipeActions(at: indexPath)
            }
            return NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
        }
    }

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Section, Item> {
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, for: item)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] header, _, indexPath in
            guard let section = self?.dataSource.sectionIdentifier(for: indexPath.section) else { return }
            var content = UIListContentConfiguration.header()
            content.text = section.title
            header.contentConfiguration = content
        }
        let source = UICollectionViewDiffableDataSource<Section, Item>(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: item)
        }
        source.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        source.sectionSnapshotHandlers.willExpandItem = { [weak self] item in
            if case .group(let id) = item { self?.store.setGroup(id, collapsed: false) }
        }
        source.sectionSnapshotHandlers.willCollapseItem = { [weak self] item in
            if case .group(let id) = item { self?.store.setGroup(id, collapsed: true) }
        }
        return source
    }

    private func configure(_ cell: UICollectionViewListCell, for item: Item) {
        var content = cell.defaultContentConfiguration()
        var accessories: [UICellAccessory] = []
        switch item {
        case .workspace(let id):
            guard let workspace = store.state.workspace(id) else { break }
            content.text = workspace.name
            content.secondaryText = workspace.branch.map { "⑂ \($0)" }
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: workspace.isPinned ? "pin" : "square.stack.3d.up")
            if workspace.openTaskCount > 0 {
                accessories.append(.label(text: "\(workspace.openTaskCount)", options: .init(tintColor: .secondaryLabel)))
            }
            if workspace.badgeCount > 0 {
                accessories.append(.customView(configuration: .init(
                    customView: CopilotBadgeView(count: workspace.badgeCount), placement: .trailing()
                )))
            }
            cell.accessibilityIdentifier = "kneeboard.workspace.\(workspace.name)"
            cell.accessibilityLabel = workspace.name + (workspace.branch.map { ", branch \($0)" } ?? "")
                + (workspace.badgeCount > 0 ? ", \(workspace.badgeCount) unread" : "")
        case .group(let id):
            content = UIListContentConfiguration.subtitleCell()
            content.text = groupName(id)
            content.image = UIImage(systemName: "folder")
            accessories.append(.outlineDisclosure(options: .init(style: .header)))
            cell.accessibilityIdentifier = "kneeboard.group"
        case .job(let paneID):
            guard let job = store.job(forPane: paneID) else { break }
            content.text = job.title
            let workspace = store.state.workspace(job.workspaceID)?.name ?? "Workspace"
            content.secondaryText = "\(workspace) · \(job.agentName) · \(job.statusText)"
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: Self.symbol(for: job))
            content.imageProperties.tintColor = Self.tint(for: job)
            cell.accessibilityIdentifier = "kneeboard.job"
        }
        cell.contentConfiguration = content
        cell.accessories = accessories
    }

    static func symbol(for job: CopilotSync.Job) -> String {
        switch job.state {
        case .waiting: job.blocker == nil ? "text.cursor" : "exclamationmark.bubble"
        case .working: "ellipsis.circle"
        case .completed: "checkmark.circle"
        }
    }

    static func tint(for job: CopilotSync.Job) -> UIColor {
        switch job.state {
        case .waiting: job.blocker == nil ? .secondaryLabel : .systemOrange
        case .working: .tintColor
        case .completed: .systemGreen
        }
    }

    private func groupName(_ id: UUID) -> String {
        for case .group(let group) in store.state.sidebar where group.id == id { return group.name }
        return "Group"
    }

    // MARK: - Rendering

    private func render(animated: Bool) {
        guard isViewLoaded else { return }
        let attention = store.state.attentionCount
        switcher.setTitle(attention > 0 ? "Inbox (\(attention))" : "Inbox", forSegmentAt: 1)
        switcher.selectedSegmentIndex = store.listMode == .workspaces ? 0 : 1
        renderStatus()

        var sections: [(Section, NSDiffableDataSourceSectionSnapshot<Item>)] = []
        var rows: [Item: AnyHashable] = [:]
        switch store.listMode {
        case .workspaces:
            let known = Set(store.state.workspaces.map(\.id))
            let pinned = store.pinnedWorkspaces
            if !pinned.isEmpty {
                var snapshot = NSDiffableDataSourceSectionSnapshot<Item>()
                snapshot.append(pinned.map { .workspace($0.id) })
                sections.append((.pinned, snapshot))
            }
            var snapshot = NSDiffableDataSourceSectionSnapshot<Item>()
            for item in store.state.sidebar {
                switch item {
                case .workspace(let id) where known.contains(id):
                    snapshot.append([.workspace(id)])
                case .group(let group):
                    let parent = Item.group(group.id)
                    snapshot.append([parent])
                    snapshot.append(group.workspaceIDs.filter(known.contains).map { .workspace($0) }, to: parent)
                    if !store.collapsedGroups.contains(group.id) { snapshot.expand([parent]) }
                    rows[parent] = group.name
                default: break
                }
            }
            sections.append((.workspaces, snapshot))
            for workspace in store.state.workspaces { rows[.workspace(workspace.id)] = workspace }
        case .inbox:
            for state in CopilotSync.JobState.allCases {
                let jobs = store.state.jobs.filter { $0.state == state }
                guard !jobs.isEmpty else { continue }
                var snapshot = NSDiffableDataSourceSectionSnapshot<Item>()
                snapshot.append(jobs.map { .job($0.paneID) })
                sections.append((.jobs(state), snapshot))
                for job in jobs { rows[.job(job.paneID)] = job }
            }
        }

        // Sections come and go with the mode, so the section list is applied
        // first and each section's rows after it.
        var outline = NSDiffableDataSourceSnapshot<Section, Item>()
        outline.appendSections(sections.map(\.0))
        let current = dataSource.snapshot()
        if current.sectionIdentifiers != outline.sectionIdentifiers {
            dataSource.apply(outline, animatingDifferences: false)
        }
        for (section, snapshot) in sections {
            dataSource.apply(snapshot, to: section, animatingDifferences: animated && view.window != nil)
        }

        let stale = rows.filter { renderedRows[$0.key] != nil && renderedRows[$0.key] != $0.value }.map(\.key)
        renderedRows = rows
        if !stale.isEmpty {
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(stale.filter { snapshot.indexOfItem($0) != nil })
            dataSource.apply(snapshot, animatingDifferences: false)
        }
        renderEmptyState()
        syncSelection()
    }

    private func renderEmptyState() {
        let isEmpty = store.listMode == .workspaces ? store.state.workspaces.isEmpty : store.state.jobs.isEmpty
        guard isEmpty else { contentUnavailableConfiguration = nil; return }
        var configuration = UIContentUnavailableConfiguration.empty()
        switch store.listMode {
        case .workspaces:
            configuration.image = UIImage(systemName: store.isConnected ? "square.stack.3d.up" : "antenna.radiowaves.left.and.right")
            configuration.text = store.isConnected ? "No Workspaces" : "Searching for Pilot"
            configuration.secondaryText = store.isConnected
                ? "Create a workspace on Pilot and it appears here."
                : "Open Pilot on your Mac, on the same network as this iPad."
        case .inbox:
            configuration.image = UIImage(systemName: "tray")
            configuration.text = "No Agents Running"
            configuration.secondaryText = "Agents working in any workspace show up here."
        }
        contentUnavailableConfiguration = configuration
    }

    private func syncSelection() {
        guard !isCompact, store.listMode == .workspaces, let id = store.selectedWorkspaceID,
              let indexPath = dataSource.indexPath(for: .workspace(id)) else {
            for indexPath in collectionView.indexPathsForSelectedItems ?? [] where store.listMode == .workspaces || isCompact {
                collectionView.deselectItem(at: indexPath, animated: false)
            }
            return
        }
        if collectionView.indexPathsForSelectedItems != [indexPath] {
            collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
        }
    }

    private func renderStatus() {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: store.isConnected ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
        configuration.baseForegroundColor = store.isConnected ? .systemGreen : .secondaryLabel
        statusButton.configuration = configuration
        statusButton.accessibilityLabel = store.isConnected ? "Connected to Pilot" : "Not connected to Pilot"
        statusButton.menu = UIMenu(title: store.isConnected ? "Connected to Pilot" : store.link.statusText, children: [
            UIAction(title: "Dashboards", image: UIImage(systemName: "rectangle.3.group")) { [weak self] _ in self?.onPresentDashboard() },
            UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { [weak self] _ in self?.onPresentSettings() },
            UIAction(title: "Forget Paired Pilot", image: UIImage(systemName: "link.badge.minus"), attributes: .destructive) { [weak self] _ in
                self?.confirmForget()
            },
        ])
    }

    private func confirmForget() {
        let alert = UIAlertController(
            title: "Forget Paired Pilot?",
            message: "Copilot will ask you to verify Pilot's fingerprint again before it reconnects.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Forget", style: .destructive) { [store] _ in store.link.forgetPilot() })
        present(alert, animated: true)
    }

    // MARK: - Interaction

    @objc private func modeChanged() {
        store.setListMode(switcher.selectedSegmentIndex == 0 ? .workspaces : .inbox)
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        if case .group = dataSource.itemIdentifier(for: indexPath) { return false }
        return true
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .workspace(let id):
            store.selectWorkspace(id)
        case .job(let paneID):
            guard let job = store.job(forPane: paneID) else { return }
            store.open(job)
            if !isCompact { collectionView.deselectItem(at: indexPath, animated: true) }
        default:
            return
        }
        if isCompact {
            collectionView.deselectItem(at: indexPath, animated: true)
            let workspace = CopilotWorkspaceViewController(store: store)
            workspace.onToggleInspector = { [weak self, weak workspace] in
                guard let self, let workspace else { return }
                let inspector = UINavigationController(rootViewController: CopilotInspectorViewController(store: self.store, isSheet: true))
                inspector.modalPresentationStyle = .pageSheet
                workspace.present(inspector, animated: true)
            }
            navigationController?.pushViewController(workspace, animated: true)
        } else {
            splitViewController?.show(.secondary)
        }
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, case .workspace(let id) = dataSource.itemIdentifier(for: indexPath),
              let workspace = store.state.workspace(id), store.isConnected else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Rename…", image: UIImage(systemName: "pencil")) { _ in self?.rename(workspace) },
                UIAction(title: workspace.isPinned ? "Unpin" : "Pin",
                         image: UIImage(systemName: workspace.isPinned ? "pin.slash" : "pin")) { _ in
                    self?.store.setPinned(workspace, !workspace.isPinned)
                },
            ])
        })
    }

    private func swipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case .workspace(let id) = dataSource.itemIdentifier(for: indexPath),
              let workspace = store.state.workspace(id), store.isConnected else { return nil }
        let pin = UIContextualAction(style: .normal, title: workspace.isPinned ? "Unpin" : "Pin") { [store] _, _, done in
            store.setPinned(workspace, !workspace.isPinned)
            done(true)
        }
        pin.image = UIImage(systemName: workspace.isPinned ? "pin.slash" : "pin")
        pin.backgroundColor = .systemOrange
        return UISwipeActionsConfiguration(actions: [pin])
    }

    private func rename(_ workspace: CopilotSync.Workspace) {
        let alert = UIAlertController(title: "Rename Workspace", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = workspace.name
            field.autocapitalizationType = .none
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [store, weak alert] _ in
            store.rename(workspace, to: alert?.textFields?.first?.text ?? "")
        })
        present(alert, animated: true)
    }
}

/// The unread count capsule on a workspace row.
final class CopilotBadgeView: UIView {
    private let label = UILabel()

    init(count: Int) {
        super.init(frame: .zero)
        label.text = count > 99 ? "99+" : "\(count)"
        label.font = .preferredFont(forTextStyle: .caption2).withWeight(.semibold)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .tintColor
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            widthAnchor.constraint(greaterThanOrEqualTo: heightAnchor),
        ])
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }
}

extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
