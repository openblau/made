import AppKit

/// Everything the model picker popover shows, as plain values. The pane
/// adapts session, catalog and favorites data into this; the view never
/// touches a session.
struct AgentModelPickerState: Equatable {
    struct Tab: Equatable {
        enum Kind: Equatable { case favorites, agent(ChatAgent) }
        var kind: Kind
        var title: String
    }

    struct Row: Equatable {
        var agent: ChatAgent
        var modelID: String
        var name: String
        var detail: String?
        var group: String?
        var isCurrent: Bool
        var isFavorite: Bool
        /// Loading/retry status: no favorite toggle.
        var isPlaceholder: Bool
        /// false dims the row and ignores clicks even when the picker
        /// is editable (a running-agent model the session cannot select now).
        var isEnabled = true
        /// Tooltip for a disabled row, in place of `detail`.
        var disabledReason: String?
        var supportedLevels: Set<String>?

        var identity: String { "\(agent.rawValue)\u{1F}\(modelID)" }
    }

    struct Choice: Equatable {
        var id: String
        var name: String
        var detail: String?
        var isCurrent: Bool
        var isUnrestricted: Bool
    }

    var tabs: [Tab]
    var selectedTab: Tab.Kind
    /// Rows for `selectedTab`, unfiltered; the view filters by its own search text.
    var rows: [Row]
    /// Short model name shown right of "Reasoning"; nil hides the column.
    var reasoningTitle: String?
    /// Empty hides the column.
    var reasoning: [Choice]
    var canSelectReasoningHeader = true
    /// Includes the speed choices advertised for the active model.
    var fast: ACPConfigOption?
    /// nil hides the mode button.
    var modeName: String?
    var modeChoices: [Choice]
    var modeIsUnrestricted: Bool
    /// false: rows, reasoning and footer are disabled; tabs stay browsable.
    var isEditable: Bool
}

enum AgentModelPickerAction: Equatable {
    case selectTab(AgentModelPickerState.Tab.Kind)
    case selectModel(agent: ChatAgent, modelID: String)
    case toggleFavorite(agent: ChatAgent, modelID: String)
    /// `to` is the favorite's new position in the full list.
    case moveFavorite(agent: ChatAgent, modelID: String, to: Int)
    case selectReasoning(String)
    case selectModelAndReasoning(agent: ChatAgent, model: String, level: String)
    case setFast(String)
    case selectMode(String)
    case dismiss
}

/// Layout of the popover in points at 1× UI zoom, measured from the reference.
struct AgentModelPickerMetrics {
    /// Match the fixed corner mask of the native popover at every UI zoom.
    static let cardRadius: CGFloat = 20
    var scale: CGFloat
    var width: CGFloat { 728 * scale }
    var rail: CGFloat { 46 * scale }
    var minimumModelWidth: CGFloat { 256 * scale }
    var header: CGFloat { 46 * scale }
    var footer: CGFloat { 46 * scale }
    var row: CGFloat { 34 * scale }
    var groupHeader: CGFloat { 26 * scale }
    var levelHeader: CGFloat { 34 * scale }
    var inset: CGFloat { 12 * scale }
    var listTop: CGFloat { 10 * scale }
    static let collapsedRowCount = 7

    /// The provider rail sets the minimum. Allow one extra row for Show more.
    func height(models: Int, groups: Int, reasoning: Bool, footer visible: Bool) -> CGFloat {
        let rows = CGFloat(min(models, Self.collapsedRowCount + 1))
        let list = 2 * listTop + (reasoning ? levelHeader : 0) + CGFloat(groups) * groupHeader + rows * row
        return header + max(304 * scale, list) + (visible ? footer : 0)
    }
}

/// The popover content: provider rail, searchable model list, reasoning
/// column and a speed/permission footer (see docs/agent-chat.md).
@MainActor
final class AgentModelPickerViewController: NSViewController, NSSearchFieldDelegate {
    enum ListEntry: Equatable {
        case group(String)
        case row(Int)
    }

    private(set) var state: AgentModelPickerState
    private let onAction: (AgentModelPickerAction) -> Void
    let searchField = NSSearchField()

    private(set) var railButtons: [AgentModelPickerRailButton] = []
    private(set) var rowViews: [AgentModelPickerRowView] = []
    private(set) var reasoningButtons: [AgentModelPickerChoiceButton] = []
    private(set) var groupLabels: [NSTextField] = []
    let showMoreButton = AgentChatClosureButton.link("Show more", size: 15, color: .textMuted)
    let emptyLabel = AgentChatText.makeLabel()
    let reasoningLabel = AgentChatText.makeLabel()
    let reasoningTitleLabel = AgentChatText.makeLabel()
    let fastToggle = AgentModelPickerFastToggle()
    let modeButton = AgentModelPickerModeButton()

    /// The rows the list shows, after search and Show more.
    private(set) var visibleRows: [AgentModelPickerState.Row] = []
    private(set) var entries: [ListEntry] = []
    private(set) var highlightedIndex: Int?
    private(set) var isExpanded = false
    private(set) var hoveredIndex: Int?
    /// The popover chrome's safe-area insets (full-size content); the content
    /// keeps its measured size inside them.
    private(set) var chromeInsets = NSEdgeInsets()

    private let listScroll = NSScrollView()
    private let listDocument = AgentModelPickerFlippedView()
    /// A favorite following the pointer.
    struct RowDrag {
        /// The dragged row in `visibleRows`, which keeps its order until the drop.
        let index: Int
        /// The pointer's distance below the row's top edge.
        let grab: CGFloat
        /// The pointer in window coordinates.
        var pointer: NSPoint
        var y: CGFloat
        /// Where the row lands when released.
        var slot: Int
    }
    private(set) var rowDrag: RowDrag?
    private var dragScroll: Task<Void, Never>?
    let dragSurface = AgentChatSurfaceView(fill: .pickerRaised, border: .pickerHairline)
    /// Top of the first model row in the list.
    private var rowsTop: CGFloat = 0
    private(set) var effortCells: [[AgentModelEffortCell]] = []
    private var surface: AgentModelPickerSurfaceView { view as! AgentModelPickerSurfaceView }
    /// Hosts every control, inset from the surface by the popover's safe area.
    var root: AgentModelPickerRootView { surface.content }

    init(state: AgentModelPickerState, onAction: @escaping (AgentModelPickerAction) -> Void) {
        self.state = state
        self.onAction = onAction
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    var metrics: AgentModelPickerMetrics { AgentModelPickerMetrics(scale: CGFloat(PilotUIZoomController.shared.factor)) }
    var query: String { searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isReasoningVisible: Bool { state.reasoningTitle != nil && !state.reasoning.isEmpty }
    var isFooterVisible: Bool { state.fast != nil || state.modeName != nil }

    override func loadView() {
        let surface = AgentModelPickerSurfaceView()
        surface.content.controller = self
        surface.onSafeAreaChange = { [weak self] insets in self?.chromeInsetsChanged(insets) }
        surface.setAccessibilityIdentifier("agent-model-picker")
        surface.setAccessibilityLabel("Model picker")
        view = surface
        configureSearchField()
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.hasHorizontalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.scrollerStyle = .overlay
        listScroll.horizontalScrollElasticity = .none
        listScroll.documentView = listDocument
        listScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrollPositionChanged),
                                               name: NSView.boundsDidChangeNotification, object: listScroll.contentView)
        listScroll.setAccessibilityIdentifier("agent-model-picker.models")
        showMoreButton.onPress = { [weak self] in self?.expand() }
        showMoreButton.setAccessibilityIdentifier("agent-model-picker.show-more")
        reasoningLabel.setAccessibilityIdentifier("agent-model-picker.reasoning-title")
        fastToggle.onChange = { [weak self] value in self?.perform(.setFast(value), editing: true) }
        modeButton.onPress = { [weak self] in self?.showModeMenu() }
        for subview in [searchField, listScroll, reasoningLabel, reasoningTitleLabel, fastToggle, modeButton] as [NSView] {
            root.addSubview(subview)
        }
        dragSurface.isHidden = true
        dragSurface.wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        dragSurface.shadow = shadow
        listDocument.addSubview(dragSurface)
        listDocument.addSubview(showMoreButton)
        listDocument.addSubview(emptyLabel)
        NotificationCenter.default.addObserver(self, selector: #selector(zoomChanged), name: .cockpitUIZoomDidChange, object: nil)
        render(rowsChanged: true)
        view.frame = NSRect(origin: .zero, size: preferredContentSize)
        layoutContent()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        endRowDrag()
    }

    /// Applies new values. Search text always survives; highlight, scroll
    /// position and Show more survive while the row identities are unchanged
    /// or favorites only changed order.
    func update(_ state: AgentModelPickerState) {
        guard state != self.state else { return }
        let old = self.state.rows.map(\.identity), new = state.rows.map(\.identity)
        let reordered = state.selectedTab == .favorites && old.count == new.count && Set(old) == Set(new)
        let rowsChanged = state.selectedTab != self.state.selectedTab || (old != new && !reordered)
        let tabsChanged = state.tabs != self.state.tabs
        self.state = state
        guard isViewLoaded else { return }
        if tabsChanged { railButtons.forEach { $0.removeFromSuperview() }; railButtons = [] }
        render(rowsChanged: rowsChanged)
    }

    // MARK: - Filtering

    /// Case- and diacritic-insensitive match on name and id.
    nonisolated static func filter(_ rows: [AgentModelPickerState.Row], query: String) -> [AgentModelPickerState.Row] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return rows }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return rows.filter { !$0.isPlaceholder && ($0.name.range(of: needle, options: options) != nil
            || $0.modelID.range(of: needle, options: options) != nil) }
    }

    // MARK: - Rendering

    private func render(rowsChanged: Bool) {
        let scrollOrigin = listScroll.contentView.bounds.origin
        if rowsChanged {
            highlightedIndex = nil
            isExpanded = false
        }
        renderRail()
        renderList()
        renderReasoning()
        renderFooter()
        updatePreferredContentSize()
        view.needsLayout = true
        root.needsLayout = true
        root.needsDisplay = true
        layoutContent()
        listScroll.contentView.scroll(to: rowsChanged ? .zero : scrollOrigin)
        listScroll.reflectScrolledClipView(listScroll.contentView)
        restoreHoverUnderPointer()
        updateKeyViewLoop()
    }

    private func updatePreferredContentSize() {
        // Keep the card steady while searching or expanding a grouped catalog.
        let preview = collapsedRows
        let groups = Self.entries(for: preview).count - preview.count
        let height = metrics.height(models: state.rows.count, groups: groups, reasoning: isReasoningVisible, footer: isFooterVisible)
        let insets = chromeInsets
        preferredContentSize = NSSize(width: metrics.width + insets.left + insets.right,
                                      height: height + insets.top + insets.bottom)
    }

    private func chromeInsetsChanged(_ insets: NSEdgeInsets) {
        guard !NSEdgeInsetsEqual(insets, chromeInsets) else { return }
        chromeInsets = insets
        updatePreferredContentSize()
    }

    private func configureSearchField() {
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.cell?.isScrollable = true
        searchField.setAccessibilityLabel("Search models")
        searchField.setAccessibilityIdentifier("agent-model-picker.search")
        styleSearchField()
    }

    private func styleSearchField() {
        let font = AgentChatText.font(15)
        searchField.font = font
        searchField.textColor = AgentChatPalette.color(.textPrimary)
        searchField.placeholderAttributedString = NSAttributedString(string: "Search models…", attributes: [
            .font: font, .foregroundColor: AgentChatPalette.color(.textMuted),
        ])
        // The borderless header uses text-only search. AppKit's search icon
        // otherwise overlaps the placeholder at the composer's larger font.
        (searchField.cell as? NSSearchFieldCell)?.searchButtonCell = nil
    }

    private func renderRail() {
        if railButtons.isEmpty {
            railButtons = state.tabs.map { tab in
                let button = AgentModelPickerRailButton(tab: tab)
                button.onPress = { [weak self] in self?.selectTab(tab.kind) }
                root.addSubview(button)
                return button
            }
        }
        for button in railButtons { button.configure(selected: button.kind == state.selectedTab, scale: metrics.scale) }
    }

    private var collapsedRows: [AgentModelPickerState.Row] {
        let limit = AgentModelPickerMetrics.collapsedRowCount
        guard state.rows.count > limit else { return state.rows }
        var rows = Array(state.rows.prefix(limit))
        if !rows.contains(where: \.isCurrent), let current = state.rows.dropFirst(limit).first(where: \.isCurrent) {
            rows[limit - 1] = current
        }
        return rows
    }

    private static func entries(for rows: [AgentModelPickerState.Row]) -> [ListEntry] {
        var entries: [ListEntry] = []
        var lastGroup: String?
        for (index, row) in rows.enumerated() {
            if let group = row.group, group != lastGroup { entries.append(.group(group)) }
            lastGroup = row.group
            entries.append(.row(index))
        }
        return entries
    }

    private func renderList() {
        let filtered = Self.filter(state.rows, query: query)
        visibleRows = query.isEmpty && !isExpanded ? collapsedRows : filtered
        entries = Self.entries(for: visibleRows)
        groupLabels.forEach { $0.removeFromSuperview() }
        // Same rows (a favorite toggled or moved, a model selected,
        // editability flipped): reconfigure in place so hover, the visible
        // star and VoiceOver focus survive. Anything else rebuilds.
        reorderRowViews()
        let reusable = rowViews.map(\.row.identity) == visibleRows.map(\.identity)
            && rowViews.allSatisfy { $0.scale == metrics.scale }
        if reusable {
            for (index, view) in rowViews.enumerated() {
                view.configure(row: visibleRows[index], enabled: isEnabled(visibleRows[index]), reorderable: canReorder)
            }
        } else {
            endRowDrag()
            rowViews.forEach { $0.removeFromSuperview() }
            hoveredIndex = nil
            rowViews = visibleRows.map { row in
                let view = AgentModelPickerRowView(row: row, enabled: isEnabled(row), reorderable: canReorder, scale: metrics.scale)
                // A moved favorite keeps its view, so its index is looked up.
                let index = { [weak self, weak view] in self?.rowViews.firstIndex { $0 === view } }
                view.callbacks = .init(
                    select: { [weak self] in if let index = index() { self?.select(rowAt: index) } },
                    toggleFavorite: { [weak self] in self?.onAction(.toggleFavorite(agent: row.agent, modelID: row.modelID)) },
                    hover: { [weak self] inside in if let index = index() { self?.hover(index, inside: inside) } },
                    beginDrag: { [weak self] grab in index().flatMap { self?.beginRowDrag(at: $0, grab: grab) } ?? false },
                    drag: { [weak self] point in self?.dragRow(to: point) },
                    drop: { [weak self] in self?.dropRow() },
                    move: { [weak self] step in index().flatMap { self?.moveRow(at: $0, by: step) } ?? false }
                )
                listDocument.addSubview(view)
                return view
            }
        }
        groupLabels = entries.compactMap { entry in
            guard case .group(let title) = entry else { return nil }
            let label = AgentChatText.makeLabel()
            AgentChatText.apply(label, text: title, font: AgentChatText.font(11, .semibold), color: .textMuted)
            label.setAccessibilityRole(.staticText)
            listDocument.addSubview(label)
            return label
        }
        if let highlightedIndex, highlightedIndex >= visibleRows.count { self.highlightedIndex = nil }
        applyHighlight()
        showMoreButton.isHidden = visibleRows.count == filtered.count
        showMoreButton.attributedTitle = NSAttributedString(string: "Show more", attributes: [
            .font: AgentChatText.font(15), .foregroundColor: AgentChatPalette.color(.textMuted),
        ])
        let emptyText = !query.isEmpty ? "No models match “\(query)”"
            : state.selectedTab == .favorites ? "Star a model to keep it here" : "No models"
        AgentChatText.apply(emptyLabel, text: emptyText, font: AgentChatText.font(13), color: .textMuted)
        emptyLabel.isHidden = !visibleRows.isEmpty
    }

    /// Puts existing rows and their effort cells in the new order after a
    /// favorite moved.
    private func reorderRowViews() {
        let old = rowViews.map(\.row.identity), new = visibleRows.map(\.identity)
        guard old != new, old.count == new.count, Set(old).count == old.count, Set(old) == Set(new) else { return }
        endRowDrag()
        let sources = new.compactMap { old.firstIndex(of: $0) }
        highlightedIndex = highlightedIndex.flatMap { sources.firstIndex(of: $0) }
        if effortCells.count == rowViews.count { effortCells = sources.map { effortCells[$0] } }
        rowViews = sources.map { rowViews[$0] }
        // `render` marks the row now under the pointer.
        rowViews.forEach { $0.setHovering(false) }
        hoveredIndex = nil
    }

    private func renderReasoning() {
        let visible = isReasoningVisible
        for label in [reasoningLabel, reasoningTitleLabel] { label.isHidden = !visible }
        AgentChatText.apply(reasoningLabel, text: "Reasoning", font: AgentChatText.font(15), color: .textMuted)
        AgentChatText.apply(reasoningTitleLabel, text: state.reasoningTitle ?? "", font: AgentChatText.font(13), color: .textMuted)
        reasoningTitleLabel.alignment = .right
        guard visible else {
            reasoningButtons.forEach { $0.removeFromSuperview() }
            reasoningButtons = []
            for cells in effortCells { cells.forEach { $0.removeFromSuperview() } }
            effortCells = []
            return
        }
        let headerEnabled = state.isEditable && state.canSelectReasoningHeader
        let scale = metrics.scale
        // Reuse reasoning header buttons in place instead of destroying/recreating on every update.
        while reasoningButtons.count > state.reasoning.count {
            reasoningButtons.removeLast().removeFromSuperview()
        }
        for (index, choice) in state.reasoning.enumerated() {
            let button: AgentModelPickerChoiceButton
            if index < reasoningButtons.count {
                button = reasoningButtons[index]
                button.configure(choice: choice, enabled: headerEnabled, scale: scale)
            } else {
                button = AgentModelPickerChoiceButton(choice: choice, enabled: headerEnabled, scale: scale)
                listDocument.addSubview(button)
                reasoningButtons.append(button)
            }
            button.onPress = { [weak self] in self?.perform(.selectReasoning(choice.id), editing: true) }
            button.onArrow = { [weak self] step in self?.focusReasoning(index + step) }
        }
        // Reuse effort grid cells in place.
        while effortCells.count > visibleRows.count {
            effortCells.removeLast().forEach { $0.removeFromSuperview() }
        }
        for (rowIndex, row) in visibleRows.enumerated() {
            if row.isPlaceholder {
                if rowIndex < effortCells.count {
                    effortCells[rowIndex].forEach { $0.removeFromSuperview() }
                    effortCells[rowIndex] = []
                } else {
                    effortCells.append([])
                }
                continue
            }
            var rowCells = rowIndex < effortCells.count ? effortCells[rowIndex] : []
            while rowCells.count > state.reasoning.count {
                rowCells.removeLast().removeFromSuperview()
            }
            let rowEnabled = isEnabled(row)
            for (colIndex, choice) in state.reasoning.enumerated() {
                let hidden = row.supportedLevels?.contains(choice.id) == false
                let cellEnabled = !hidden && rowEnabled
                let selected = row.isCurrent && choice.isCurrent
                let cell: AgentModelEffortCell
                if colIndex < rowCells.count {
                    cell = rowCells[colIndex]
                    cell.configure(model: row.name, level: choice.name, selected: selected, hidden: hidden, enabled: cellEnabled)
                } else {
                    cell = AgentModelEffortCell(model: row.name, level: choice.name, selected: selected)
                    cell.isHidden = hidden
                    cell.isEnabled = cellEnabled
                    listDocument.addSubview(cell)
                    rowCells.append(cell)
                }
                cell.onPick = { [weak self] in
                    let action: AgentModelPickerAction = choice.id.isEmpty ? .selectModel(agent: row.agent, modelID: row.modelID)
                        : .selectModelAndReasoning(agent: row.agent, model: row.modelID, level: choice.id)
                    self?.perform(action, editing: true)
                }
            }
            if rowIndex < effortCells.count {
                effortCells[rowIndex] = rowCells
            } else {
                effortCells.append(rowCells)
            }
        }
    }

    private func renderFooter() {
        fastToggle.isHidden = state.fast == nil
        fastToggle.configure(option: state.fast, enabled: state.isEditable)
        modeButton.isHidden = state.modeName == nil
        modeButton.scale = metrics.scale
        modeButton.modeName = state.modeName ?? ""
        modeButton.isUnrestricted = state.modeIsUnrestricted
        modeButton.isEnabled = state.isEditable && !state.modeChoices.isEmpty
        modeButton.toolTip = state.modeChoices.first { $0.isCurrent }?.detail
        root.showsFooter = isFooterVisible
    }

    // MARK: - Layout

    func layoutContent() {
        guard isViewLoaded else { return }
        let m = metrics
        let bounds = root.bounds
        let footerTop = isFooterVisible ? bounds.height - m.footer : bounds.height
        let railX = bounds.width - m.rail
        root.metrics = m
        let tab = 36 * m.scale
        for (index, button) in railButtons.enumerated() {
            let center = index == 0 ? 26 * m.scale : 71 * m.scale + CGFloat(index - 1) * 40 * m.scale
            button.frame = NSRect(x: railX, y: center - tab / 2, width: m.rail, height: tab)
        }
        listScroll.frame = NSRect(x: 0, y: m.header, width: railX, height: max(0, footerTop - m.header))
        let modelWidth = layoutList(width: listScroll.contentSize.width)
        let searchHeight = ceil(searchField.intrinsicContentSize.height)
        searchField.frame = NSRect(x: m.inset, y: (m.header - searchHeight) / 2,
                                   width: modelWidth - 2 * m.inset, height: searchHeight)
        let labelFit = AgentModelPickerDrawing.fit(reasoningLabel)
        reasoningLabel.frame = NSRect(x: modelWidth, y: (m.header - labelFit.height) / 2,
                                      width: labelFit.width, height: labelFit.height)
        let titleX = reasoningLabel.frame.maxX + 8 * m.scale
        reasoningTitleLabel.frame = NSRect(x: titleX, y: (m.header - labelFit.height) / 2,
                                           width: max(0, railX - m.inset - titleX), height: labelFit.height)
        // Footer.
        let fastSize = fastToggle.preferredSize
        fastToggle.frame = NSRect(x: 14 * m.scale, y: footerTop + (m.footer - fastSize.height) / 2,
                                  width: fastSize.width, height: fastSize.height)
        let modeSize = modeButton.preferredSize
        modeButton.frame = NSRect(x: bounds.width - 16 * m.scale - modeSize.width, y: footerTop + (m.footer - modeSize.height) / 2,
                                  width: modeSize.width, height: modeSize.height)
    }

    /// Share spare width between columns. Oversized grids scroll horizontally.
    private func layoutList(width: CGFloat) -> CGFloat {
        let m = metrics
        let count = CGFloat(reasoningButtons.count)
        let minimum = reasoningButtons.reduce(m.inset) { $0 + $1.preferredWidth }
        let target = max(192, count * 56) * m.scale
        let effortWidth = count == 0 ? 0 : max(minimum, min(target, width - m.minimumModelWidth))
        let extra = count == 0 ? 0 : (effortWidth - minimum) / count
        let modelWidth = max(m.minimumModelWidth, width - effortWidth)
        let rowWidth = modelWidth - m.inset * 2
        var y = m.listTop
        var x = modelWidth
        for button in reasoningButtons {
            button.frame = NSRect(x: x, y: y, width: button.preferredWidth + extra, height: m.levelHeader)
            x = button.frame.maxX
        }
        if !reasoningButtons.isEmpty { y += m.levelHeader }

        var groupIndex = 0
        for entry in entries {
            switch entry {
            case .group:
                let label = groupLabels[groupIndex]
                groupIndex += 1
                let height = AgentModelPickerDrawing.fit(label).height
                label.frame = NSRect(x: m.inset + 8 * m.scale, y: y + m.groupHeader - height - 4 * m.scale,
                                     width: rowWidth - 16 * m.scale, height: height)
                y += m.groupHeader
            case .row(let index):
                if index == 0 { rowsTop = y }
                let rowY = draggedY(ofRow: index) ?? y
                rowViews[index].frame = NSRect(x: m.inset, y: rowY, width: rowWidth, height: m.row)
                rowViews[index].needsLayout = true
                if effortCells.indices.contains(index) {
                    for (button, cell) in zip(reasoningButtons, effortCells[index]) {
                        cell.frame = NSRect(x: button.frame.minX, y: rowY, width: button.frame.width, height: m.row)
                    }
                }
                y += m.row
            }
        }
        if !showMoreButton.isHidden {
            let size = showMoreButton.cellSize
            showMoreButton.frame = NSRect(x: m.inset + 6 * m.scale, y: y + (m.row - size.height) / 2, width: size.width, height: size.height)
            y += m.row
        }
        if !emptyLabel.isHidden {
            let height = AgentModelPickerDrawing.fit(emptyLabel).height
            emptyLabel.frame = NSRect(x: m.inset + 8 * m.scale, y: y + (m.row - height) / 2, width: rowWidth - 16 * m.scale, height: height)
            y += m.row
        }
        listDocument.frame = NSRect(x: 0, y: 0, width: modelWidth + effortWidth, height: max(y + m.listTop, listScroll.contentSize.height))
        if let rowDrag {
            dragSurface.frame = NSRect(x: m.inset, y: rowDrag.y, width: listDocument.frame.width - 2 * m.inset, height: m.row)
        }
        return modelWidth
    }

    // MARK: - Interaction

    private func perform(_ action: AgentModelPickerAction, editing: Bool) {
        guard !editing || state.isEditable else { return }
        onAction(action)
    }

    func select(rowAt index: Int) {
        guard visibleRows.indices.contains(index), isEnabled(visibleRows[index]) else { return }
        let row = visibleRows[index]
        onAction(.selectModel(agent: row.agent, modelID: row.modelID))
    }

    func isEnabled(_ row: AgentModelPickerState.Row) -> Bool { state.isEditable && row.isEnabled }

    func expand() {
        guard !isExpanded else { return }
        isExpanded = true
        render(rowsChanged: false)
    }

    func moveHighlight(by step: Int) {
        guard !visibleRows.isEmpty else { return }
        let next: Int
        if let highlightedIndex {
            next = min(max(highlightedIndex + step, 0), visibleRows.count - 1)
        } else {
            next = step > 0 ? 0 : visibleRows.count - 1
        }
        highlightedIndex = next
        applyHighlight()
        if rowViews.indices.contains(next) { listDocument.scrollToVisible(rowViews[next].frame) }
    }

    /// Return: the highlighted row, else the first visible one.
    func activateHighlight() {
        guard !visibleRows.isEmpty else { return }
        select(rowAt: highlightedIndex ?? 0)
    }

    private func hover(_ index: Int, inside: Bool) {
        if inside, let previous = hoveredIndex, previous != index, rowViews.indices.contains(previous) {
            rowViews[previous].setHovering(false)
        }
        hoveredIndex = inside ? index : (hoveredIndex == index ? nil : hoveredIndex)
        if inside { highlightedIndex = index }
        applyHighlight()
    }

    @objc private func scrollPositionChanged() {
        guard rowDrag == nil else { return }
        if let old = hoveredIndex, rowViews.indices.contains(old) {
            rowViews[old].setHovering(false)
            if highlightedIndex == old { highlightedIndex = nil; applyHighlight() }
        }
        hoveredIndex = nil
        restoreHoverUnderPointer()
    }

    /// A rebuilt row gets no `mouseEntered` while the pointer rests on it,
    /// so the row under a still pointer is marked hovered here.
    private func restoreHoverUnderPointer() {
        // Only when the pointer is really over this (visible) window.
        guard rowDrag == nil, hoveredIndex == nil, let window = view.window, window.isVisible,
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard listScroll.bounds.contains(listScroll.convert(point, from: nil)),
              let index = rowViews.firstIndex(where: { $0.bounds.contains($0.convert(point, from: nil)) }) else { return }
        rowViews[index].setHovering(true)
        hover(index, inside: true)
    }

    private func applyHighlight() {
        for (index, view) in rowViews.enumerated() { view.setHighlighted(index == highlightedIndex) }
    }

    private func focusReasoning(_ index: Int) {
        guard reasoningButtons.indices.contains(index) else { return }
        view.window?.makeFirstResponder(reasoningButtons[index])
    }

    /// Esc puts a dragged favorite back before it closes the picker.
    func dismiss() {
        guard rowDrag != nil else { onAction(.dismiss); return }
        endRowDrag()
        animateRows { layoutContent() }
    }

    /// A clicked tab hands focus back to search so typing keeps filtering;
    /// a tab reached with the keyboard keeps focus for further navigation.
    private func selectTab(_ kind: AgentModelPickerState.Tab.Kind) {
        onAction(.selectTab(kind))
        if NSApp.currentEvent?.type != .keyDown { view.window?.makeFirstResponder(searchField) }
    }

    func modeMenu() -> NSMenu {
        let menu = NSMenu(title: "Permission mode")
        for choice in state.modeChoices {
            let item = NSMenuItem(title: choice.name, action: #selector(modeItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.id
            item.state = choice.isCurrent ? .on : .off
            item.toolTip = choice.detail
            item.image = NSImage(systemSymbolName: choice.isUnrestricted ? "shield.slash" : "checkmark.shield",
                                 accessibilityDescription: choice.isUnrestricted ? "Unrestricted" : nil)
            item.isEnabled = state.isEditable
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        return menu
    }

    private func showModeMenu() {
        guard state.isEditable, !state.modeChoices.isEmpty else { return }
        let menu = modeMenu()
        let current = menu.items.first { $0.state == .on }
        menu.popUp(positioning: current, at: NSPoint(x: 0, y: modeButton.bounds.height), in: modeButton)
    }

    @objc func modeItemChosen(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        perform(.selectMode(id), editing: true)
    }

    @objc private func zoomChanged() {
        guard isViewLoaded else { return }
        styleSearchField()
        railButtons.forEach { $0.removeFromSuperview() }
        railButtons = []
        render(rowsChanged: false)
    }

    // MARK: - Reordering favorites

    /// Search results are a subset, so they have no position to drop at.
    private var canReorder: Bool { state.selectedTab == .favorites && query.isEmpty && visibleRows.count > 1 }

    /// The last visible slot `index` can move to. A hidden current model
    /// borrows the last collapsed slot; a favorite dropped below it would
    /// disappear under Show more.
    private func lastSlot(for index: Int) -> Int {
        let last = visibleRows.count - 1
        let borrowed = state.rows[last].identity != visibleRows[last].identity
        return borrowed && index != last ? last - 1 : last
    }

    /// Moves a favorite one place. Backs the VoiceOver actions.
    func moveRow(at index: Int, by step: Int) -> Bool {
        guard canReorder, visibleRows.indices.contains(index), (0...lastSlot(for: index)).contains(index + step) else { return false }
        let row = visibleRows[index]
        onAction(.moveFavorite(agent: row.agent, modelID: row.modelID, to: index + step))
        return true
    }

    private func beginRowDrag(at index: Int, grab: CGFloat) -> Bool {
        guard canReorder, rowDrag == nil else { return false }
        let frame = rowViews[index].frame
        rowDrag = RowDrag(index: index, grab: grab, pointer: listDocument.convert(NSPoint(x: frame.minX, y: frame.minY + grab), to: nil),
                          y: frame.minY, slot: index)
        liftRow(index, true)
        layoutContent()
        dragScroll = Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(16))) != nil, let self, rowDrag != nil { scrollDuringDrag() }
        }
        return true
    }

    private func dragRow(to pointer: NSPoint) {
        guard var drag = rowDrag else { return }
        let row = metrics.row
        let bottom = rowsTop + CGFloat(lastSlot(for: drag.index)) * row
        drag.pointer = pointer
        drag.y = min(max(listDocument.convert(pointer, from: nil).y - drag.grab, rowsTop), bottom)
        let slot = Int(((drag.y - rowsTop) / row).rounded())
        let moved = slot != drag.slot
        drag.slot = slot
        rowDrag = drag
        setY(drag.y, ofRow: drag.index)
        dragSurface.setFrameOrigin(NSPoint(x: dragSurface.frame.minX, y: drag.y))
        guard moved else { return }
        animateRows {
            for index in rowViews.indices where index != drag.index {
                if let y = draggedY(ofRow: index) { setY(y, ofRow: index) }
            }
        }
    }

    private func dropRow() {
        guard let drag = rowDrag else { return }
        let row = visibleRows[drag.index]
        endRowDrag()
        if drag.slot != drag.index { onAction(.moveFavorite(agent: row.agent, modelID: row.modelID, to: drag.slot)) }
        // Settle from the release point into the place the new state gives it.
        if let index = visibleRows.firstIndex(where: { $0.identity == row.identity }) { setY(drag.y, ofRow: index) }
        animateRows { layoutContent() }
        restoreHoverUnderPointer()
    }

    /// Stops the drag without moving anything; the next layout restores the rows.
    private func endRowDrag() {
        guard let drag = rowDrag else { return }
        dragScroll?.cancel()
        dragScroll = nil
        rowDrag = nil
        liftRow(drag.index, false)
    }

    /// Draws the dragged row and its effort cells above the rows they pass.
    private func liftRow(_ index: Int, _ lifted: Bool) {
        dragSurface.isHidden = !lifted
        dragSurface.layer?.zPosition = 1
        for view in viewsOfRow(index) {
            view.wantsLayer = true
            view.layer?.zPosition = lifted ? 2 : 0
        }
    }

    private func viewsOfRow(_ index: Int) -> [NSView] {
        (rowViews.indices.contains(index) ? [rowViews[index]] : []) + (effortCells.indices.contains(index) ? effortCells[index] : [])
    }

    private func setY(_ y: CGFloat, ofRow index: Int) {
        for view in viewsOfRow(index) { view.setFrameOrigin(NSPoint(x: view.frame.minX, y: y)) }
    }

    /// During a drag the dragged row follows the pointer and the rows it
    /// passed shift one place. nil when nothing is dragged.
    private func draggedY(ofRow index: Int) -> CGFloat? {
        guard let drag = rowDrag else { return nil }
        if index == drag.index { return drag.y }
        var slot = index
        if index > drag.index, index <= drag.slot { slot -= 1 }
        if index < drag.index, index >= drag.slot { slot += 1 }
        return rowsTop + CGFloat(slot) * metrics.row
    }

    private func animateRows(_ changes: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            let animates = view.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            context.duration = animates ? 0.18 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = animates
            changes()
        }
    }

    /// Scrolls a long list while the pointer is held near its top or bottom.
    private func scrollDuringDrag() {
        guard let rowDrag else { return }
        let clip = listScroll.contentView
        let pointer = clip.convert(rowDrag.pointer, from: nil).y
        let edge = metrics.row / 2
        let past = pointer - min(max(pointer, clip.bounds.minY + edge), clip.bounds.maxY - edge)
        let y = min(max(clip.bounds.minY + min(max(past / 4, -8), 8), 0), listDocument.frame.height - clip.bounds.height)
        guard past != 0, y != clip.bounds.minY else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        listScroll.reflectScrolledClipView(clip)
        dragRow(to: rowDrag.pointer)
    }

    // MARK: - Keyboard

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): moveHighlight(by: 1)
        case #selector(NSResponder.moveUp(_:)): moveHighlight(by: -1)
        case #selector(NSResponder.insertNewline(_:)): activateHighlight()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        case #selector(NSResponder.insertTab(_:)): view.window?.makeFirstResponder(searchField.nextValidKeyView)
        case #selector(NSResponder.insertBacktab(_:)): view.window?.makeFirstResponder(searchField.previousValidKeyView)
        default: return false
        }
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        isExpanded = false
        render(rowsChanged: false)
        highlightedIndex = query.isEmpty || visibleRows.isEmpty ? nil : 0
        applyHighlight()
        listScroll.contentView.scroll(to: .zero)
    }

    /// Search → reasoning levels → footer → rail → search.
    private func updateKeyViewLoop() {
        var chain: [NSView] = [searchField]
        if let first = reasoningButtons.first, first.isEnabled { chain.append(first) }
        if !fastToggle.isHidden { chain.append(fastToggle) }
        if !modeButton.isHidden { chain.append(modeButton) }
        chain += railButtons
        for (index, view) in chain.enumerated() { view.nextKeyView = chain[(index + 1) % chain.count] }
        for (index, button) in reasoningButtons.enumerated() where index > 0 {
            button.nextKeyView = reasoningButtons.first?.nextKeyView
        }
    }
}

/// The popover supplies the arrow. Keep the glass edge inside its mask so
/// the rounded card and its controls share the same visible bounds.
@MainActor
final class AgentModelPickerSurfaceView: NSView {
    let content = AgentModelPickerRootView()
    private let card: PilotGlassView
    var onSafeAreaChange: (NSEdgeInsets) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        card = PilotGlassView(content: content, cornerRadius: AgentModelPickerMetrics.cardRadius)
        super.init(frame: frameRect)
        addSubview(card)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        card.frame = safeAreaRect
    }

    override func layout() {
        card.frame = safeAreaRect
        onSafeAreaChange(safeAreaInsets)
        super.layout()
    }

    /// Esc anywhere in the popover dismisses through the picker, never the
    /// popover window's own handling.
    override func cancelOperation(_ sender: Any?) { content.cancelOperation(sender) }
}

/// Draws a fine rim and separators over the glass and routes Esc.
@MainActor
final class AgentModelPickerRootView: NSView {
    weak var controller: AgentModelPickerViewController?
    var metrics = AgentModelPickerMetrics(scale: 1) { didSet { needsDisplay = true } }
    var showsFooter = true { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        controller?.layoutContent()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { controller?.dismiss(); return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) { controller?.dismiss() }

    override func draw(_ dirtyRect: NSRect) {
        drawCardEdge()
        let railX = bounds.width - metrics.rail
        let footerTop = showsFooter ? bounds.height - metrics.footer : bounds.height
        let line = 1 / (window?.backingScaleFactor ?? 2)
        NSColor.separatorColor.setFill()
        NSRect(x: railX, y: 0, width: line, height: footerTop).fill()
        NSRect(x: metrics.inset, y: metrics.header - line, width: railX - 2 * metrics.inset, height: line).fill()
        if showsFooter { NSRect(x: 0, y: footerTop, width: bounds.width, height: line).fill() }
    }

    private func drawCardEdge() {
        let radius = AgentModelPickerMetrics.cardRadius
        let rim = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        // Offscreen gallery renders have no window compositor to supply the material.
        if window == nil {
            AgentChatPalette.color(.pickerSurface).setFill()
            rim.fill()
        }
        rim.windingRule = .evenOdd
        rim.append(NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1))
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.38), .white.withAlphaComponent(0.08),
                            .white.withAlphaComponent(0.04), .white.withAlphaComponent(0.22)])?
            .draw(in: rim, angle: 65)
    }
}

/// The composer's model menu: `{model} {reasoning}` ("6.1 Sol Low") and an
/// up-down chevron, collapsing to the brand mark alone in compact composers.
@MainActor
final class AgentModelTriggerButton: NSButton {
    let glyph = AgentModelPickerBrand.imageView(pointSize: 14)
    let label = AgentChatText.makeLabel()
    private let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil) ?? NSImage())
    private(set) var compact = false
    private(set) var agent: ChatAgent = .claude

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryPushIn)
        focusRingType = .exterior
        for view in [glyph, label, chevron] as [NSView] { addSubview(view) }
        setAccessibilityIdentifier("agent-chat.agent")
        setAccessibilityLabel("Model and provider")
    }

    required init?(coder: NSCoder) { nil }

    func configure(agent: ChatAgent, modelName: String?, reasoning: String?, compact: Bool) {
        self.agent = agent
        self.compact = compact
        glyph.image = AgentModelPickerBrand.image(for: agent)
        glyph.symbolConfiguration = .init(pointSize: 18 * scale, weight: .regular)
        glyph.contentTintColor = AgentModelPickerBrand.tint(for: agent, emphasized: true)
        let text = [modelName ?? agent.displayName, reasoning].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
        AgentChatText.apply(label, text: text, font: AgentChatText.font(13), color: .textPrimary)
        chevron.symbolConfiguration = .init(pointSize: 9 * scale, weight: .semibold)
        chevron.contentTintColor = AgentChatPalette.color(.textMuted)
        glyph.isHidden = !compact
        label.isHidden = compact
        chevron.isHidden = compact
        setAccessibilityValue(text)
        toolTip = [agent.displayName, text].joined(separator: " · ")
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private var scale: CGFloat { CGFloat(PilotUIZoomController.shared.factor) }
    private static let inset: CGFloat = 6
    private static let chevronGap: CGFloat = 4
    private static let chevronWidth: CGFloat = 10

    override var intrinsicContentSize: NSSize {
        let height = 28 * scale
        guard !compact else { return NSSize(width: height, height: height) }
        let text = AgentModelPickerDrawing.fit(label).width
        return NSSize(width: text + (Self.inset * 2 + Self.chevronGap + Self.chevronWidth) * scale, height: height)
    }

    override func layout() {
        super.layout()
        let size = 18 * scale
        glyph.frame = NSRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
        let height = AgentModelPickerDrawing.fit(label).height
        let chevronWidth = Self.chevronWidth * scale
        chevron.frame = NSRect(x: bounds.width - Self.inset * scale - chevronWidth, y: (bounds.height - size) / 2, width: chevronWidth, height: size)
        let x = Self.inset * scale
        label.frame = NSRect(x: x, y: (bounds.height - height) / 2,
                             width: max(0, chevron.frame.minX - Self.chevronGap * scale - x), height: height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) && !isHidden ? self : nil
    }

    override var focusRingMaskBounds: NSRect { bounds }
    /// Full capsule; a circle when compact (square bounds).
    var capsuleRadius: CGFloat { bounds.height / 2 }

    private var capsulePath: NSBezierPath {
        NSBezierPath(roundedRect: bounds, xRadius: capsuleRadius, yRadius: capsuleRadius)
    }

    override func drawFocusRingMask() { capsulePath.fill() }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted || compact else { return }
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : 0.07).setFill()
        capsulePath.fill()
    }
}
