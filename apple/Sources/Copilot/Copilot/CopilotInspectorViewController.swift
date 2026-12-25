import UIKit

/// The right column: Actions, Tasks, PRs and Usage for the selected
/// workspace, the same four sections as Pilot's inspector.
///
/// Pilot polls GitHub only for the section showing here, and only while
/// this column is on screen.
@MainActor
final class CopilotInspectorViewController: UIViewController, UICollectionViewDelegate {
    /// Stable lightweight identifiers so field ticks (elapsed time, cost,
    /// status) reconfigure cells in place instead of triggering delete+insert.
    private enum Item: Hashable {
        case action(Int)
        case issue(Int)
        case pullRequest(Int)
        case usageTotal
        case provider(String)
    }

    private enum RowPayload: Equatable {
        case action(CopilotSync.ActionRun)
        case issue(CopilotSync.Issue)
        case pullRequest(CopilotSync.PullRequest)
        case usageTotal(UsageDashboardSnapshot)
        case provider(UsageDashboardProviderSummary)
    }

    private let store: CopilotStore
    private let isSheet: Bool
    private let tabs = UISegmentedControl(items: CopilotSync.InspectorTab.allCases.map(\.title))
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
    private lazy var dataSource = makeDataSource()
    private let refreshControl = UIRefreshControl()
    private var observer: (any NSObjectProtocol)?
    private var rowPayloads: [Item: RowPayload] = [:]
    private var renderedItems: [Item] = []
    private var renderedTab: CopilotSync.InspectorTab?
    private var needsRender = false

    init(store: CopilotStore, isSheet: Bool = false) {
        self.store = store
        self.isSheet = isSheet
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
        view.backgroundColor = isSheet ? .systemGroupedBackground : .clear
        collectionView.backgroundColor = .clear
        view.accessibilityIdentifier = "kneeboard.inspector"
        tabs.addTarget(self, action: #selector(tabChanged), for: .valueChanged)
        tabs.accessibilityIdentifier = "kneeboard.inspector.tabs"
        navigationItem.titleView = tabs
        navigationItem.largeTitleDisplayMode = .never
        if isSheet {
            navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }

        refreshControl.addTarget(self, action: #selector(refresh), for: .valueChanged)
        collectionView.refreshControl = refreshControl
        collectionView.delegate = self
        collectionView.accessibilityIdentifier = "kneeboard.inspector.list"
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        observer = NotificationCenter.default.addObserver(forName: CopilotStore.didChange, object: store, queue: .main) { [weak self] notification in
            let changes = CopilotStore.changes(from: notification)
            MainActor.assumeIsolated { self?.storeChanged(changes) }
        }
        registerForTraitChanges([UITraitAccessibilityContrast.self]) { (controller: CopilotInspectorViewController, _) in
            var snapshot = controller.dataSource.snapshot()
            snapshot.reconfigureItems(snapshot.itemIdentifiers)
            controller.dataSource.apply(snapshot, animatingDifferences: false)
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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        store.setInspectorVisible(true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        store.setInspectorVisible(false)
    }

    private func storeChanged(_ changes: CopilotStore.Change) {
        var relevant: CopilotStore.Change = [.inspectorTab, .selection, .connection, .state]
        if store.inspectorTab == .usage {
            relevant.insert(.usage)
        } else {
            relevant.insert(.inspector)
        }
        guard !changes.isDisjoint(with: relevant) else { return }
        if view.window == nil {
            needsRender = true
            return
        }
        render()
    }

    // MARK: - Layout and cells

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] _, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            configuration.showsSeparators = false
            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                guard let self,
                      let item = self.dataSource.itemIdentifier(for: indexPath),
                      case .issue(let issue) = self.rowPayloads[item],
                      self.store.isConnected else { return nil }
                let send = UIContextualAction(style: .normal, title: "Implement") { [weak self] _, _, done in
                    self?.confirmPrompt(for: issue)
                    done(true)
                }
                send.image = UIImage(systemName: "terminal")
                send.backgroundColor = .tintColor
                return UISwipeActionsConfiguration(actions: [send])
            }
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            let inset = LiquidGlassMetrics.Spacing.small
            section.contentInsets = .init(top: inset, leading: inset, bottom: inset, trailing: inset)
            return section
        }
    }

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Int, Item> {
        let registration = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, for: item)
        }
        return UICollectionViewDiffableDataSource<Int, Item>(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: item)
        }
    }

    private func configure(_ cell: UICollectionViewListCell, for item: Item) {
        var content = UIListContentConfiguration.subtitleCell()
        content.textProperties.numberOfLines = 2
        content.textProperties.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        content.textToSecondaryTextVerticalPadding = LiquidGlassMetrics.Spacing.xxSmall
        content.directionalLayoutMargins = .init(top: 12, leading: 12, bottom: 12, trailing: 12)
        content.secondaryTextProperties.color = .secondaryLabel
        content.imageProperties.preferredSymbolConfiguration = .init(textStyle: .body)
        var accessories: [UICellAccessory] = []
        cell.accessibilityValue = nil

        switch rowPayloads[item] {
        case .action(let run):
            content.text = run.title.isEmpty ? run.name : run.title
            content.secondaryText = [run.name, run.branch, run.duration, run.elapsed].filter { !$0.isEmpty }.joined(separator: " · ")
            let style = Self.style(forRun: run)
            content.image = UIImage(systemName: style.symbol)
            content.imageProperties.tintColor = style.tint
            cell.accessibilityValue = style.label
        case .issue(let issue):
            content.text = issue.title
            content.secondaryText = (["#\(issue.number)", issue.age] + issue.assignees.map { "@\($0)" })
                .filter { !$0.isEmpty }.joined(separator: " · ")
            content.image = UIImage(systemName: "smallcircle.filled.circle")
            content.imageProperties.tintColor = .systemGreen
        case .pullRequest(let pullRequest):
            content.text = pullRequest.title
            content.secondaryText = ["#\(pullRequest.number)", pullRequest.branch, pullRequest.author, pullRequest.elapsed]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            let style = Self.style(for: pullRequest)
            content.image = UIImage(systemName: style.symbol)
            content.imageProperties.tintColor = style.tint
            cell.accessibilityValue = style.label
        case .usageTotal(let usage):
            content.text = "Estimated cost"
            content.secondaryText = "\(DashboardFormat.tokens(usage.totalTokens)) tokens" + (usage.hasUnpricedModels ? " · some models unpriced" : "")
            content.image = UIImage(systemName: "chart.bar.xaxis")
            accessories.append(.label(text: DashboardFormat.cost(usage.estimatedCost)))
        case .provider(let provider):
            content.text = provider.name
            var parts: [String] = []
            if let plan = provider.planName { parts.append(plan) }
            if let name = provider.windowName, let window = provider.window, let used = window.utilization {
                var text = "\(name) \(DashboardFormat.percent(used))"
                let now = Date()
                if let resetAt = window.resetAt, resetAt > now.timeIntervalSince1970 {
                    text += ", resets " + Self.relative.localizedString(for: Date(timeIntervalSince1970: resetAt), relativeTo: now)
                }
                parts.append(text)
            }
            if let used = provider.plan?.utilization { parts.append("Credits \(DashboardFormat.percent(used))") }
            content.secondaryText = parts.isEmpty ? "\(DashboardFormat.tokens(provider.totalTokens)) tokens" : parts.joined(separator: " · ")
            content.image = UIImage(systemName: "gauge.with.dots.needle.50percent")
            let peak = max(provider.window?.utilization ?? 0, provider.plan?.utilization ?? 0)
            content.imageProperties.tintColor = peak >= 0.9 ? .systemRed : peak >= 0.75 ? .systemOrange : .tintColor
            if provider.estimatedCost > 0 { accessories.append(.label(text: DashboardFormat.cost(provider.estimatedCost))) }
        case nil:
            break
        }
        var card = UIBackgroundConfiguration.listCell()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.cornerRadius = LiquidGlassMetrics.Radius.card
        let highContrast = traitCollection.accessibilityContrast == .high
        card.strokeColor = UIColor { traits in
            let alpha = traits.accessibilityContrast == .high
                ? LiquidGlassMetrics.Stroke.increasedContrastOpacity
                : (traits.userInterfaceStyle == .dark
                    ? LiquidGlassMetrics.Stroke.darkOpacity
                    : LiquidGlassMetrics.Stroke.lightOpacity)
            return UIColor.label.withAlphaComponent(alpha)
        }
        card.strokeWidth = highContrast
            ? LiquidGlassMetrics.Stroke.increasedContrastWidth
            : LiquidGlassMetrics.Stroke.width
        card.backgroundInsets = .init(top: 3, leading: 0, bottom: 3, trailing: 0)
        cell.backgroundConfiguration = card
        cell.contentConfiguration = content
        cell.accessories = accessories
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    static func style(forRun run: CopilotSync.ActionRun) -> (symbol: String, tint: UIColor, label: String) {
        guard run.status == "completed" else {
            return run.status == "queued" || run.status == "pending" || run.status == "waiting"
                ? ("clock", .secondaryLabel, "Queued") : ("arrow.triangle.2.circlepath", .systemOrange, "In progress")
        }
        switch run.conclusion {
        case "success": return ("checkmark.circle.fill", .systemGreen, "Succeeded")
        case "failure", "timed_out", "startup_failure": return ("xmark.circle.fill", .systemRed, "Failed")
        case "cancelled": return ("slash.circle", .secondaryLabel, "Cancelled")
        case "skipped": return ("arrow.right.circle", .secondaryLabel, "Skipped")
        default: return ("questionmark.circle", .secondaryLabel, run.conclusion.isEmpty ? "Completed" : run.conclusion)
        }
    }

    static func style(for pullRequest: CopilotSync.PullRequest) -> (symbol: String, tint: UIColor, label: String) {
        switch pullRequest.state.uppercased() {
        case "MERGED": ("arrow.triangle.merge", .systemPurple, "Merged")
        case "CLOSED": ("xmark.circle", .systemRed, "Closed")
        default: pullRequest.isDraft ? ("circle.dashed", .secondaryLabel, "Draft") : ("arrow.triangle.pull", .systemGreen, "Open")
        }
    }

    // MARK: - Rendering

    private func render() {
        guard isViewLoaded else { return }
        let tab = store.inspectorTab
        let targetSegment = CopilotSync.InspectorTab.allCases.firstIndex(of: tab) ?? 0
        if tabs.selectedSegmentIndex != targetSegment {
            tabs.selectedSegmentIndex = targetSegment
        }

        var items: [Item] = []
        var nextPayloads: [Item: RowPayload] = [:]
        var unavailable: UIContentUnavailableConfiguration?
        var isLoading = false

        func append(_ item: Item, _ payload: RowPayload) {
            // Deduplicate untrusted peer IDs so diffable snapshot never traps.
            guard nextPayloads[item] == nil else { return }
            nextPayloads[item] = payload
            items.append(item)
        }

        if tab == .usage {
            if let usage = store.usage {
                items.reserveCapacity(1 + usage.providers.count)
                nextPayloads.reserveCapacity(1 + usage.providers.count)
                append(.usageTotal, .usageTotal(usage))
                for provider in usage.providers {
                    append(.provider(provider.id), .provider(provider))
                }
            } else {
                unavailable = Self.message("chart.bar.xaxis", "No Usage Shared",
                                           "Turn on usage sharing with companions in Pilot's Settings to see it here.")
            }
        } else if let workspace = store.selectedWorkspace {
            if !workspace.hasRepository {
                unavailable = Self.message("folder.badge.questionmark", "No Repository",
                                           "\(workspace.name) has no folder set on Pilot.")
            } else if let inspector = store.currentInspector {
                let state: (isLoading: Bool, hasLoaded: Bool, error: String?)
                switch tab {
                case .actions:
                    items.reserveCapacity(inspector.actions.rows.count)
                    nextPayloads.reserveCapacity(inspector.actions.rows.count)
                    for run in inspector.actions.rows { append(.action(run.id), .action(run)) }
                    state = (inspector.actions.isLoading, inspector.actions.hasLoaded, inspector.actions.error)
                case .tasks:
                    items.reserveCapacity(inspector.tasks.rows.count)
                    nextPayloads.reserveCapacity(inspector.tasks.rows.count)
                    for issue in inspector.tasks.rows { append(.issue(issue.number), .issue(issue)) }
                    state = (inspector.tasks.isLoading, inspector.tasks.hasLoaded, inspector.tasks.error)
                default:
                    items.reserveCapacity(inspector.pullRequests.rows.count)
                    nextPayloads.reserveCapacity(inspector.pullRequests.rows.count)
                    for pullRequest in inspector.pullRequests.rows {
                        append(.pullRequest(pullRequest.number), .pullRequest(pullRequest))
                    }
                    state = (inspector.pullRequests.isLoading, inspector.pullRequests.hasLoaded, inspector.pullRequests.error)
                }
                isLoading = state.isLoading
                if items.isEmpty {
                    if let error = state.error {
                        unavailable = Self.message("exclamationmark.triangle", "Couldn't Load \(tab.title)", error)
                    } else if state.hasLoaded, !state.isLoading {
                        unavailable = Self.message("tray", Self.emptyTitle(tab), inspector.repositoryName.map { "Nothing to show for \($0)." })
                    } else {
                        unavailable = .loading()
                    }
                }
            } else {
                unavailable = store.isConnected ? .loading()
                    : Self.message("antenna.radiowaves.left.and.right.slash", "Pilot Not Connected",
                                   "\(tab.title) load from your Mac once it reconnects.")
            }
        } else {
            unavailable = Self.message("sidebar.trailing", "No Workspace Selected", nil)
        }

        let previousPayloads = rowPayloads
        let previousItems = renderedItems
        let tabChanged = renderedTab != tab
        rowPayloads = nextPayloads
        renderedItems = items
        renderedTab = tab

        var stale: [Item] = []
        for item in items {
            if let old = previousPayloads[item], old != nextPayloads[item] {
                stale.append(item)
            }
        }

        if previousItems != items {
            let current = dataSource.snapshot()
            let existingStale = stale.filter { current.indexOfItem($0) != nil }
            var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
            snapshot.appendSections([0])
            snapshot.appendItems(items)
            if !existingStale.isEmpty {
                snapshot.reconfigureItems(existingStale)
            }
            dataSource.apply(snapshot, animatingDifferences: view.window != nil && !tabChanged)
        } else if !stale.isEmpty {
            var snapshot = dataSource.snapshot()
            let existingStale = stale.filter { snapshot.indexOfItem($0) != nil }
            if !existingStale.isEmpty {
                snapshot.reconfigureItems(existingStale)
                dataSource.apply(snapshot, animatingDifferences: false)
            }
        }

        contentUnavailableConfiguration = unavailable
        let desiredRefreshControl = tab == .usage ? nil : refreshControl
        if collectionView.refreshControl !== desiredRefreshControl {
            collectionView.refreshControl = desiredRefreshControl
        }
        if !isLoading, refreshControl.isRefreshing { refreshControl.endRefreshing() }
    }

    private static func emptyTitle(_ tab: CopilotSync.InspectorTab) -> String {
        switch tab {
        case .actions: "No Workflow Runs"
        case .tasks: "No Open Issues"
        case .pullRequests: "No Pull Requests"
        case .usage: "No Usage"
        }
    }

    private static func message(_ symbol: String, _ title: String, _ detail: String?) -> UIContentUnavailableConfiguration {
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = UIImage(systemName: symbol)
        configuration.text = title
        configuration.secondaryText = detail
        return configuration
    }

    // MARK: - Interaction

    @objc private func tabChanged() {
        let all = CopilotSync.InspectorTab.allCases
        guard all.indices.contains(tabs.selectedSegmentIndex) else { return }
        store.setInspectorTab(all[tabs.selectedSegmentIndex])
    }

    @objc private func refresh() {
        guard store.isConnected else { refreshControl.endRefreshing(); return }
        store.refreshInspector()
        // Pilot answers with a changed list; if nothing changed, stop anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.refreshControl.endRefreshing() }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        let link: String? = switch rowPayloads[item] {
        case .action(let run): run.url
        case .issue(let issue): issue.url
        case .pullRequest(let pullRequest): pullRequest.url
        default: nil
        }
        // The address came over the link, so only a plain web page is opened.
        guard let link, let url = URL(string: link), url.scheme?.lowercased() == "https", url.host != nil else { return }
        UIApplication.shared.open(url)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first,
              let item = dataSource.itemIdentifier(for: indexPath),
              case .issue(let issue) = rowPayloads[item],
              store.isConnected else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Implement in Terminal…", image: UIImage(systemName: "terminal")) { _ in self?.confirmPrompt(for: issue) },
            ])
        })
    }

    /// Typing into a terminal on the Mac is worth one confirmation.
    private func confirmPrompt(for issue: CopilotSync.Issue) {
        let name = store.selectedWorkspace?.name ?? "this workspace"
        let alert = UIAlertController(
            title: "Implement Issue #\(issue.number)?",
            message: "Pilot pastes an implementation prompt into \(name)'s terminal and presses Return.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Send", style: .default) { [store] _ in store.sendIssuePrompt(issue) })
        present(alert, animated: true)
    }
}
