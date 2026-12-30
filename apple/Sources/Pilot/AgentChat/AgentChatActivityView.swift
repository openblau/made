import AppKit

/// One visible row of an activity card: WP3's layout entry (the single
/// source of truth for paging, inline weight, and the collapsed failure cap).
typealias ActivityCardRow = AgentActivityLayout.Entry

/// What an activity card shows for a group, derived purely from its state.
struct ActivityCardPresentation: Equatable {
    /// Settled, ≤ 3 members, no failures, no agents: rows without card chrome.
    var inline: Bool
    var expanded: Bool
    var live: Bool
    var showsLiveLine: Bool
    var rows: [ActivityCardRow]
}

/// Header label pieces: `{summary}  {n} steps, {n} commands auto-approved,
/// {k} failed, {n} stopped  {duration}`.
struct ActivityHeaderParts: Equatable {
    var summary: String
    var steps: String
    var approved: String?
    var failed: String?
    var stopped: String?
    var duration: String?

    /// The counts between the summary and the duration.
    var counts: String { [steps, approved, failed, stopped].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }

    var accessibilityText: String {
        [summary, counts, duration ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// One activity group: a plain header line and, beneath it, one card of rows.
/// The chevron toggles disclosure (`actions.toggleExpanded(group.id)`); the
/// label opens the Inspector on `.group(id:)`. Live: the steps stream newest
/// at the bottom (last 6 + "N earlier steps" past 15), and the header carries
/// a shimmering status while no step runs. Settling: animates closed, then
/// calls `actions.collapseFinished(group.id)` (immediately under Reduce Motion
/// or a hidden window). Settled: the header alone, plus a card of any failed
/// rows; expanded past 15 steps shows first 2 + last 2 + "Show N more"
/// (`actions.showAll(group.id)`). Settled groups of ≤ 3 steps with no
/// failures or agents render as plain rows without a header or card.
final class ActivityCardView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("agent-chat.activity")
    static let outerInset = NSSize(width: AgentChatTimelineLayout.rowInset, height: 2)
    /// Between the header and its card.
    static let cardGap: CGFloat = 4
    static let rosterPadding: CGFloat = 8
    static let liveLineGap: CGFloat = 12
    static let minimumLiveLineWidth: CGFloat = 64

    /// The card behind the rows; hidden while the group shows none.
    let chrome = AgentChatSurfaceView(fill: .card, border: .cardBorder, cornerRadius: 10)
    let header = ActivityHeaderView()
    let liveLine = AgentChatShimmerLabel()
    private(set) var stepViews: [String: ActivityStepView] = [:]
    private(set) var rosterViews: [String: AgentRosterView] = [:]
    private var auxButtons: [String: AgentChatClosureButton] = [:]
    private(set) var group: AgentActivityGroup?
    private(set) var presentation: ActivityCardPresentation?
    private var expandedOverride: Bool?
    private var showAll = false
    private var verbs: [String: AgentToolVerb] = [:]
    private var rosterOverrides: [String: Bool] = [:]
    private var now = Date()
    private var actions = AgentChatRowActions()
    private var collapseReported: String?
    private(set) var isAnimatingTransition = false
    private var pendingCollapse: (groupID: String, callback: (String) -> Void, removed: [NSView])?
    private var collapseToken = 0

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
        setAccessibilityIdentifier(Self.reuseIdentifier.rawValue)
        // A labelled group ("Activity: …") that VoiceOver enters for the steps.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        addSubview(chrome)
        addSubview(header)
        addSubview(liveLine)
        header.onToggle = { [weak self] in
            guard let self, let group else { return }
            actions.toggleExpanded(group.id)
        }
        header.onOpen = { [weak self] in
            guard let self, let group else { return }
            actions.openInspector(.group(id: group.id), nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    // MARK: Pure presentation

    /// Driven entirely by `AgentActivityGroup.layout(expandedOverride:showAll:)`.
    static func presentation(group: AgentActivityGroup, expandedOverride: Bool?, showAll: Bool) -> ActivityCardPresentation {
        let layout = group.layout(expandedOverride: expandedOverride, showAll: showAll)
        let inline = !layout.showsCardChrome
        return ActivityCardPresentation(inline: inline, expanded: layout.isExpanded, live: group.isLive,
                                        showsLiveLine: group.isLive && !inline && !group.hasRunningStep, rows: layout.entries)
    }

    static func headerParts(group: AgentActivityGroup, now: Date) -> ActivityHeaderParts {
        let summary = redactInline(group.summary.isEmpty ? (group.state == .live || group.state == .idle ? "Working" : "Worked") : group.summary)
        // Groups of only reasoning or agents carry no step count.
        let steps = group.stepCount == 0 ? "" : group.stepCount == 1 ? "1 step" : "\(group.stepCount) steps"
        let live = group.state == .live || group.state == .idle
        return ActivityHeaderParts(
            summary: summary,
            steps: steps,
            approved: group.autoApprovedLabel,
            failed: group.failedCount > 0 ? "\(group.failedCount) failed" : nil,
            stopped: group.stoppedCount > 0 ? "\(group.stoppedCount) stopped" : nil,
            duration: AgentChatDuration.between(group.startedAt, live ? nil : group.endedAt ?? group.startedAt, now: now)
        )
    }

    /// The live line; the turn's plan progress follows it ("· Plan · 3/7 done").
    static func liveText(_ group: AgentActivityGroup) -> String {
        var text = group.liveStatus.flatMap { $0.isEmpty ? nil : redactInline($0) }
            ?? (group.hasPendingApproval ? "Waiting for approval" : "Working…")
        if let plan = group.plan { text += " · " + plan.label }
        return text
    }

    static func verb(for item: AgentChatItem, verbs: [String: AgentToolVerb], now: Date) -> AgentToolVerb {
        if let verb = verbs[item.key] { return verb }
        switch item.content {
        case .tool(let tool): return verbForTool(tool, input: nil)
        case .thought(let thought): return verbForThought(thought, now: now)
        default: return AgentToolVerb(glyph: .other, live: "Working", settled: "Worked", detail: nil, exactInput: nil)
        }
    }

    static var headerHeight: CGFloat { AgentChatText.lineHeight(ActivityHeaderView.summaryFont) + 8 }
    static var auxRowHeight: CGFloat { AgentChatText.lineHeight(ActivityStepView.labelFont) + ActivityStepView.cardPadding * 2 }

    /// The text and color of a row that is not a member; nil for members.
    private static func auxiliaryLabel(_ row: ActivityCardRow) -> (title: String, color: AgentChatPalette.Token)? {
        switch row {
        case .member: nil
        case .earlier(let count): (count == 1 ? "1 earlier step" : "\(count) earlier steps", .textMuted)
        case .showMore(let count): ("Show \(count) more", .textMuted)
        case .earlierFailures(let count): (count == 1 ? "1 earlier failure" : "\(count) earlier failures", .failure)
        }
    }

    struct Frames {
        var chrome: NSRect?
        /// Hairlines between rows, in the card's coordinates.
        var separators: [NSRect] = []
        var header: NSRect?
        var rows: [(row: ActivityCardRow, frame: NSRect)]
        var height: CGFloat
    }

    static func frames(group: AgentActivityGroup, presentation: ActivityCardPresentation, verbs: [String: AgentToolVerb],
                       rosterOverrides: [String: Bool], width: CGFloat) -> Frames {
        let inline = presentation.inline
        let outerWidth = max(1, width - outerInset.width * 2)
        let rowX = outerInset.width + (inline ? 0 : ActivityHeaderView.labelX)
        let rowWidth = max(1, width - outerInset.width - rowX)
        let inset = ActivityStepView.cardInset
        let referenceNow = group.endedAt ?? group.startedAt ?? .distantPast
        var frames = Frames(rows: [], height: 0)
        var y = outerInset.height
        if !inline {
            frames.header = NSRect(x: outerInset.width, y: y, width: outerWidth, height: headerHeight)
            y += headerHeight
            if !presentation.rows.isEmpty { y += cardGap }
        }
        let cardTop = y
        for (index, row) in presentation.rows.enumerated() {
            if index > 0, !inline {
                frames.separators.append(NSRect(x: inset, y: y - cardTop, width: max(0, rowWidth - inset * 2), height: 1))
                y += 1
            }
            switch row {
            case .member(.step(let item)), .member(.thought(let item)):
                let height = ActivityStepView.height(item: item, verb: verb(for: item, verbs: verbs, now: referenceNow),
                                                     width: rowWidth, inline: inline)
                frames.rows.append((row, NSRect(x: rowX, y: y, width: rowWidth, height: height)))
                y += height
            case .member(.agents(let entries)):
                let member = AgentActivityMember.agents(entries), width = max(1, rowWidth - inset * 2)
                let height = AgentRosterView.height(entries: entries, expandedOverride: rosterOverrides[member.id], width: width)
                frames.rows.append((row, NSRect(x: rowX + inset, y: y + rosterPadding, width: width, height: height)))
                y += height + rosterPadding * 2
            case .earlier, .showMore, .earlierFailures:
                let size = AgentChatClosureButton.linkSize(auxiliaryLabel(row)?.title ?? "", size: 13)
                frames.rows.append((row, NSRect(x: rowX + inset - AgentChatText.fieldInset, y: y + (auxRowHeight - size.height) / 2,
                                                width: min(size.width, max(1, rowWidth - inset * 2)), height: size.height)))
                y += auxRowHeight
            }
        }
        if !inline, !presentation.rows.isEmpty {
            frames.chrome = NSRect(x: rowX, y: cardTop, width: rowWidth, height: y - cardTop)
        }
        frames.height = y + outerInset.height
        return frames
    }

    /// `verbs` (extension, defaulted) supplies per-member verbs by item key
    /// when the owner has raw input; otherwise `verbForTool(_:input: nil)`.
    /// `rosterOverrides` (extension, defaulted) holds roster toggles by roster ID.
    static func height(group: AgentActivityGroup, expandedOverride: Bool?, showAll: Bool, width: CGFloat,
                       verbs: [String: AgentToolVerb] = [:], rosterOverrides: [String: Bool] = [:]) -> CGFloat {
        let presentation = presentation(group: group, expandedOverride: expandedOverride, showAll: showAll)
        return frames(group: group, presentation: presentation, verbs: verbs, rosterOverrides: rosterOverrides, width: width).height
    }

    // MARK: Configuration

    /// `expandedOverride` is the user's toggle for this group (nil follows
    /// `group.state`). `showAll` expands a long settled group fully. `now`
    /// drives the live elapsed duration.
    func configure(
        group: AgentActivityGroup,
        expandedOverride: Bool?,
        showAll: Bool,
        now: Date,
        actions: AgentChatRowActions,
        verbs: [String: AgentToolVerb] = [:],
        rosterOverrides: [String: Bool] = [:]
    ) {
        let previous = presentation
        let sameGroup = self.group?.id == group.id
        if !sameGroup { liveLine.reset() }
        let next = Self.presentation(group: group, expandedOverride: expandedOverride, showAll: showAll)
        self.group = group
        self.expandedOverride = expandedOverride
        self.showAll = showAll
        self.verbs = verbs
        self.rosterOverrides = rosterOverrides
        self.now = now
        self.actions = actions
        presentation = next
        chrome.isHidden = next.inline || next.rows.isEmpty
        chrome.alphaValue = 1
        header.isHidden = next.inline
        let parts = Self.headerParts(group: group, now: now)
        header.configure(parts: parts, expanded: next.expanded)
        liveLine.isHidden = !next.showsLiveLine
        if next.showsLiveLine {
            liveLine.setText(Self.liveText(group), font: ActivityHeaderView.detailFont)
            liveLine.startAnimating()
        } else {
            liveLine.stopAnimating()
        }
        let previousRowIDs = Set(previous?.rows.map(\.id) ?? [])
        let (added, removed) = syncRowViews(next.rows, group: group, now: now)
        var label = "Activity: " + parts.accessibilityText
        if group.isLive { label += ". " + Self.liveText(group) }
        setAccessibilityLabel(label)
        let collapsing = sameGroup && previous?.expanded == true && previous?.inline == false && !next.expanded && !next.inline
        let expanding = sameGroup && previous?.expanded == false && next.expanded && !next.inline
        let animates = AgentChatMotion.animatesTransitions(in: self)
        if group.state == .settling {
            if collapseReported != group.id {
                collapseReported = group.id
                if collapsing, animates {
                    animateCollapse(removing: removed, groupID: group.id, previousRowIDs: previousRowIDs)
                    return
                }
                reportCollapse(group.id)
            }
        } else {
            collapseReported = nil
            // A late start re-opened the group mid-animation: end the visuals
            // without acknowledging a settle that no longer applies.
            if isAnimatingTransition { finishCollapse(acknowledge: false) }
        }
        removed.forEach { $0.removeFromSuperview() }
        if expanding, animates {
            let fresh = added.filter { !previousRowIDs.contains($0.id) }.map(\.view)
            fadeIn(fresh)
        }
        needsLayout = true
    }

    /// Updates only the ticking duration (the controller's 1 Hz timer while a
    /// live group and its window are visible).
    func tick(now: Date) {
        guard let group, group.state == .live || group.state == .idle else { return }
        self.now = now
        header.configure(parts: Self.headerParts(group: group, now: now), expanded: presentation?.expanded ?? true)
        header.needsLayout = true
        // The status follows the duration, whose width just changed.
        if presentation?.showsLiveLine == true { needsLayout = true }
        // Chip tooltips carry each running agent's elapsed time.
        for roster in rosterViews.values { roster.tick(now: now) }
    }

    /// Creates or reuses row views by member key; returns views now shown and
    /// views no longer part of the card.
    private func syncRowViews(_ rows: [ActivityCardRow], group: AgentActivityGroup, now: Date)
        -> (added: [(id: String, view: NSView)], removed: [NSView]) {
        var shown: [(id: String, view: NSView)] = []
        var keepSteps: [String: ActivityStepView] = [:]
        var keepRosters: [String: AgentRosterView] = [:]
        var keepAux: [String: AgentChatClosureButton] = [:]
        for row in rows {
            let view: NSView
            switch row {
            case .member(.step(let item)), .member(.thought(let item)):
                let step = keepSteps[item.key] ?? stepViews[item.key] ?? ActivityStepView()
                let approved = if case .tool(let tool) = item.content { group.autoApprovedCalls.contains(tool.toolCallID) } else { false }
                step.configure(item: item, verb: Self.verb(for: item, verbs: verbs, now: now), actions: actions,
                               inline: presentation?.inline == true, autoApproved: approved)
                keepSteps[item.key] = step
                view = step
            case .member(.agents(let entries)):
                let id = AgentActivityMember.agents(entries).id
                let roster = rosterViews[id] ?? AgentRosterView()
                roster.configure(entries: entries, expandedOverride: rosterOverrides[id], now: now, actions: actions)
                keepRosters[id] = roster
                view = roster
            case .earlier, .showMore, .earlierFailures:
                let button = auxButtons[row.id] ?? AgentChatClosureButton.link("")
                if let label = Self.auxiliaryLabel(row) { button.setLinkStyle(label.title, size: 13, weight: .regular, color: label.color) }
                let groupID = group.id
                button.onPress = { [weak self] in
                    if case .showMore = row { self?.actions.showAll(groupID) } else { self?.actions.openInspector(.group(id: groupID), nil) }
                }
                keepAux[row.id] = button
                view = button
            }
            if view.superview !== self { addSubview(view) }
            view.isHidden = false
            view.alphaValue = 1
            shown.append((row.id, view))
        }
        let removed: [NSView] = stepViews.filter { keepSteps[$0.key] == nil }.map(\.value)
            + rosterViews.filter { keepRosters[$0.key] == nil }.map(\.value)
            + auxButtons.filter { keepAux[$0.key] == nil }.map(\.value)
        stepViews = keepSteps
        rosterViews = keepRosters
        auxButtons = keepAux
        return (shown, removed)
    }

    private func view(for row: ActivityCardRow) -> NSView? {
        switch row {
        case .member(.step(let item)), .member(.thought(let item)): stepViews[item.key]
        case .member(let member): rosterViews[member.id]
        case .earlier, .showMore, .earlierFailures: auxButtons[row.id]
        }
    }

    private func reportCollapse(_ groupID: String) {
        let callback = actions.collapseFinished
        Task { @MainActor in callback(groupID) }
    }

    private func animateCollapse(removing removed: [NSView], groupID: String, previousRowIDs: Set<String>) {
        guard let group, let presentation else { return }
        let frames = Self.frames(group: group, presentation: presentation, verbs: verbs, rosterOverrides: rosterOverrides,
                                 width: bounds.width)
        isAnimatingTransition = true
        layoutHeader(frames)
        chrome.isHidden = false
        chrome.separators = []
        collapseToken += 1
        let token = collapseToken
        pendingCollapse = (groupID, actions.collapseFinished, removed)
        // Rows that were not on screen (e.g. a failure outside the live tail)
        // start at their final frame instead of flying in from the origin.
        for (row, frame) in frames.rows where !previousRowIDs.contains(row.id) { view(for: row)?.frame = frame }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = AgentChatMotion.duration
            context.timingFunction = AgentChatMotion.timing
            context.allowsImplicitAnimation = true
            for view in removed { view.animator().alphaValue = 0 }
            if let chromeFrame = frames.chrome { chrome.animator().frame = chromeFrame } else { chrome.animator().alphaValue = 0 }
            for (row, frame) in frames.rows where previousRowIDs.contains(row.id) { view(for: row)?.animator().frame = frame }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.finishCollapse(token: token) }
        })
        // Display-link driven animations stall in an occluded or offscreen
        // window; the machine must still reach `settled`.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AgentChatMotion.duration + 0.15))
            self?.finishCollapse(token: token)
        }
    }

    /// Ends the settle animation (`token` nil: whatever is pending) and
    /// acknowledges it exactly once (unless `acknowledge` is false).
    private func finishCollapse(token: Int? = nil, acknowledge: Bool = true) {
        if let token, token != collapseToken { return }
        guard let (groupID, callback, removed) = pendingCollapse else { return }
        pendingCollapse = nil
        isAnimatingTransition = false
        for view in removed {
            view.removeFromSuperview()
            view.alphaValue = 1
        }
        chrome.alphaValue = 1
        chrome.isHidden = presentation.map { $0.inline || $0.rows.isEmpty } ?? true
        needsLayout = true
        if acknowledge { callback(groupID) }
    }

    private func fadeIn(_ views: [NSView]) {
        guard !views.isEmpty else { return }
        views.forEach { $0.alphaValue = 0 }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = AgentChatMotion.duration
            context.timingFunction = AgentChatMotion.timing
            views.forEach { $0.animator().alphaValue = 1 }
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        guard let group, let presentation else { return }
        let frames = Self.frames(group: group, presentation: presentation, verbs: verbs, rosterOverrides: rosterOverrides,
                                 width: bounds.width)
        layoutHeader(frames)
        guard !isAnimatingTransition else { return }
        chrome.frame = frames.chrome ?? .zero
        chrome.separators = frames.separators
        for (row, frame) in frames.rows { view(for: row)?.frame = frame }
    }

    /// The header never animates. The live line takes the room left beside
    /// its labels, so it never changes the card's height.
    private func layoutHeader(_ frames: Frames) {
        let frame = frames.header ?? .zero
        header.frame = frame
        let labels = ActivityHeaderView.labelFrames(parts: header.parts, width: frame.width, height: frame.height)
        let x = frame.minX + labels.trailingEdge + Self.liveLineGap
        liveLine.frame = frame.maxX - x < Self.minimumLiveLineWidth ? .zero
            : NSRect(x: x, y: labels.summary.minY + frame.minY, width: frame.maxX - x, height: labels.summary.height)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        agentChatRemoveAnimations()
        liveLine.stopAnimating()
        if isAnimatingTransition { finishCollapse() }
        collapseReported = nil
    }
}

// MARK: - Header

/// Chevron (toggles) plus labels (open the group in the Inspector). When
/// they don't fit, the auto-approved count goes first, then the summary
/// truncates, then the step count goes; failed, stopped, and the duration are
/// never truncated.
final class ActivityHeaderView: NSView {
    static let chevronSize: CGFloat = 12
    static let labelX: CGFloat = 18
    static let labelGap: CGFloat = 4
    static let minimumSummaryWidth: CGFloat = 60
    static var summaryFont: NSFont { AgentChatText.font(13, .semibold) }
    static var detailFont: NSFont { AgentChatText.font(13) }

    struct Frames {
        var summary: NSRect
        var counts: NSRect
        var duration: NSRect
        /// The parts whose counts fit.
        var parts: ActivityHeaderParts
        var trailingEdge: CGFloat { max(summary.maxX, counts.maxX, duration.maxX) }
    }

    let chevron = NSButton()
    let summaryLabel = AgentChatText.makeLabel()
    let countsLabel = AgentChatText.makeLabel()
    let durationLabel = AgentChatText.makeLabel()
    var onToggle: () -> Void = {}
    var onOpen: () -> Void = {}
    private(set) var parts = ActivityHeaderParts(summary: "", steps: "")

    init() {
        super.init(frame: .zero)
        chevron.isBordered = false
        chevron.imagePosition = .imageOnly
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        chevron.target = self
        chevron.action = #selector(toggle)
        chevron.setAccessibilityIdentifier("agent-chat.activity.toggle")
        for view in [chevron, summaryLabel, countsLabel, durationLabel] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("agent-chat.activity.header")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func configure(parts: ActivityHeaderParts, expanded: Bool) {
        self.parts = parts
        let symbol = expanded ? "chevron.down" : "chevron.right"
        let title = expanded ? "Hide steps" : "Show steps"
        chevron.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        chevron.contentTintColor = AgentChatPalette.color(.textMuted)
        chevron.toolTip = title
        chevron.setAccessibilityLabel(title)
        AgentChatText.apply(summaryLabel, text: parts.summary, font: Self.summaryFont, color: .textPrimary)
        AgentChatText.apply(durationLabel, text: parts.duration ?? "", font: Self.detailFont, color: .textMuted)
        showCounts(parts)
        summaryLabel.toolTip = parts.summary
        countsLabel.toolTip = parts.counts
        setAccessibilityLabel(parts.accessibilityText)
        setAccessibilityHelp("Opens this activity in the Inspector")
        needsLayout = true
    }

    /// Failures keep their color inside the one counts label.
    private func showCounts(_ parts: ActivityHeaderParts) {
        guard countsLabel.stringValue != parts.counts || countsLabel.font != Self.detailFont else { return }
        let text = NSMutableAttributedString(string: parts.counts, attributes: [
            .font: Self.detailFont, .foregroundColor: AgentChatPalette.color(.textMuted),
        ])
        if let failed = parts.failed {
            text.addAttribute(.foregroundColor, value: AgentChatPalette.color(.failure), range: (parts.counts as NSString).range(of: failed))
        }
        countsLabel.font = Self.detailFont
        countsLabel.attributedStringValue = text
    }

    static func labelFrames(parts: ActivityHeaderParts, width: CGFloat, height: CGFloat) -> Frames {
        let lineHeight = AgentChatText.lineHeight(summaryFont)
        let y = (height - lineHeight) / 2
        func measured(_ text: String) -> CGFloat { text.isEmpty ? 0 : AgentChatText.width(text, font: detailFont) + labelGap }
        let duration = measured(parts.duration ?? "")
        let summary = AgentChatText.width(parts.summary, font: summaryFont)
        let available = max(0, width - labelX - duration)
        var shown = parts
        var counts = measured(shown.counts)
        if summary + counts > available, shown.approved != nil {
            shown.approved = nil
            counts = measured(shown.counts)
        }
        if min(summary, minimumSummaryWidth) + counts > available, shown.failed != nil || shown.stopped != nil {
            shown.steps = ""
            counts = measured(shown.counts)
        }
        let summaryShown = min(summary, max(0, available - counts))
        func frame(after x: CGFloat, _ width: CGFloat) -> NSRect {
            NSRect(x: width > 0 ? x + labelGap : x, y: y, width: max(0, width - labelGap), height: lineHeight)
        }
        let summaryFrame = NSRect(x: labelX - AgentChatText.fieldInset, y: y, width: summaryShown, height: lineHeight)
        let countsFrame = frame(after: summaryFrame.maxX, counts)
        return Frames(summary: summaryFrame, counts: countsFrame, duration: frame(after: countsFrame.maxX, duration), parts: shown)
    }

    override func layout() {
        super.layout()
        chevron.frame = NSRect(x: 0, y: (bounds.height - Self.chevronSize) / 2, width: Self.chevronSize, height: Self.chevronSize)
        let frames = Self.labelFrames(parts: parts, width: bounds.width, height: bounds.height)
        showCounts(frames.parts)
        summaryLabel.frame = frames.summary
        countsLabel.frame = frames.counts
        durationLabel.frame = frames.duration
    }

    @objc private func toggle() { onToggle() }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        if point.x < Self.labelX { onToggle() } else { onOpen() }
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen()
        return true
    }

    override func accessibilityChildren() -> [Any]? { [chevron] }
}

// MARK: - Step

/// One step on one line: a muted verb column ("Read", "Run"), the subject
/// (commands monospaced) with its muted detail, and at the right how it went:
/// "✓ Auto-approved", "✕ Failed", "Stopped", or a pulsing dot while it runs.
/// Failed steps add the error and "Ask to retry…" (hidden for replayed,
/// cancelled, and rejected steps). Hover shows `verb.exactInput` in a tooltip
/// and a "Copy command" button. Click opens the Inspector (`.step`, or
/// `.thought` on the Reasoning tab). Thoughts are never copyable from the
/// thread. Exposes AX custom actions: Copy command, Open in Inspector, Ask to
/// retry.
final class ActivityStepView: NSView {
    static let accessibilityIdentifierValue = "agent-chat.step"
    /// Padding of a row inside a card, and of one in a group without a card.
    static let cardPadding: CGFloat = 8
    static let inlinePadding: CGFloat = 3
    static let cardInset: CGFloat = 14
    static let columnGap: CGFloat = 12
    static let dotGap: CGFloat = 5
    /// The subject keeps this much room before the status loses its words.
    static let minimumSubjectWidth: CGFloat = 90
    static let maximumErrorLines = 3
    static let retryTitle = "Ask to retry…"
    static let copyTitle = "Copy command"
    static var labelFont: NSFont { AgentChatText.font(13) }
    static var commandFont: NSFont { AgentChatText.font(12, monospaced: true) }
    static var detailFont: NSFont { AgentChatText.font(12) }

    /// Wide enough for every common verb, so subjects line up down the card.
    static var verbWidth: CGFloat {
        let zoom = PilotUIZoomController.shared.factor
        if let measuredVerb, measuredVerb.zoom == zoom { return measuredVerb.width }
        let width = ["Search", "Create", "Update", "Delete"].map { AgentChatText.width($0, font: labelFont) }.max() ?? 0
        measuredVerb = (zoom, width)
        return width
    }

    private static var measuredVerb: (zoom: Double, width: CGFloat)?

    /// Everything the step shows, already redacted.
    struct Content: Equatable {
        /// The verb column; nil when `label` is the whole line.
        var verb: String?
        var label: String
        var isCommand = false
        var isAutoApproved = false
        var detail: String?
        var error: String?
        var status: AgentStatusDotView.Status
        var showsRetry: Bool
        var isThought: Bool
        var isStopped: Bool
        /// Tooltip text (single-line redaction).
        var exactInput: String?
        /// Bounded source of "Copy command", redacted (multi-line) only when
        /// copied, so layout never redacts a large command.
        var copySource: String?

        /// "Copy command" text (multi-line redaction).
        var copyText: String? { copySource.map { redactOutput($0, maximumLines: nil).text } }

        /// The words beside the status mark; quiet for an ordinary step.
        var statusText: String? {
            switch status {
            case .failed: "Failed"
            case .stopped: "Stopped"
            case .done: isAutoApproved ? "Auto-approved" : nil
            case .queued, .running, .background: nil
            }
        }

        var showsDot: Bool { status != .done || isAutoApproved }
    }

    /// Longest command "Copy command" writes; the Inspector has the rest.
    static let maximumCopyCharacters = 64 * 1_024

    let hoverSurface = AgentChatSurfaceView(fill: .hover, cornerRadius: 6)
    let verbLabel = AgentChatText.makeLabel()
    let label = AgentChatText.makeLabel()
    let dot = AgentStatusDotView()
    let statusLabel = AgentChatText.makeLabel()
    let detailLabel = AgentChatText.makeLabel()
    let errorLabel = AgentChatText.makeLabel(wrapping: true)
    let retryButton = AgentChatClosureButton.link(retryTitle)
    let copyButton = AgentChatClosureButton.link(copyTitle, color: .textMuted)
    private(set) var item: AgentChatItem?
    private(set) var content: Content?
    private var actions = AgentChatRowActions()
    private(set) var isHovering = false
    private var isInline = false

    init() {
        super.init(frame: .zero)
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        hoverSurface.isHidden = true
        errorLabel.maximumNumberOfLines = Self.maximumErrorLines
        copyButton.isHidden = true
        for view in [hoverSurface, verbLabel, label, detailLabel, dot, statusLabel, errorLabel, retryButton, copyButton] as [NSView] {
            addSubview(view)
        }
        retryButton.onPress = { [weak self] in self?.askToRetry() }
        copyButton.onPress = { [weak self] in self?.copyCommand() }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// `includesInput` false skips the tooltip/copy text (static heights).
    static func content(item: AgentChatItem, verb: AgentToolVerb, includesInput: Bool = true, autoApproved: Bool = false) -> Content {
        func nonEmpty(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        switch item.content {
        case .tool(let tool):
            let status = AgentStatusDotView.Status(tool)
            let failed = status == .failed
            let stoppedOutcomes: [AgentChatItem.ToolCall.Outcome] = [.cancelled, .rejected, .interrupted]
            let exact = nonEmpty(verb.exactInput)
            // Heights only need to know a copy button can appear.
            let input = includesInput ? exact : exact.map { _ in "" }
            let columns = verb.columns(running: tool.isRunning)
            return Content(
                verb: columns?.verb,
                label: redactInline(columns?.subject ?? (tool.isRunning ? verb.live : verb.settled)),
                isCommand: verb.glyph == .shell && columns != nil && exact != nil,
                isAutoApproved: autoApproved,
                detail: nonEmpty(verb.detail).map(redactInline),
                error: failed ? redactInline(String((nonEmpty(tool.errorSummary) ?? "Failed").prefix(200))) : nil,
                status: status,
                showsRetry: failed && !item.isReplayed && !stoppedOutcomes.contains(tool.outcome ?? .completed),
                isThought: false,
                isStopped: status == .stopped,
                exactInput: input.map { redactInline(String($0.prefix(4_096))) },
                copySource: input.map { String($0.prefix(maximumCopyCharacters)) }
            )
        case .thought(let thought):
            let running = thought.endedAt == nil && thought.startedAt != nil
            return Content(label: redactInline(running ? verb.live : verb.settled), detail: nil, error: nil,
                           status: running ? .running : .done, showsRetry: false, isThought: true, isStopped: false,
                           exactInput: nil, copySource: nil)
        default:
            return Content(label: redactInline(verb.settled), detail: nil, error: nil, status: .done, showsRetry: false,
                           isThought: false, isStopped: false, exactInput: nil, copySource: nil)
        }
    }

    struct Frames {
        var verb: NSRect?
        var label: NSRect
        var detail: NSRect?
        var dot: NSRect?
        var status: NSRect?
        var copy: NSRect?
        var error: NSRect?
        var retry: NSRect?
        var height: CGFloat
    }

    static func frames(content: Content, width: CGFloat, hovering: Bool, inline: Bool = false) -> Frames {
        let line = AgentChatText.lineHeight(labelFont)
        let small = AgentChatText.lineHeight(detailFont)
        let inset = (inline ? 0 : cardInset) - AgentChatText.fieldInset
        let labelX = content.verb == nil ? inset : inset + verbWidth + columnGap
        let top = inline ? inlinePadding : cardPadding
        let smallY = top + (line - small) / 2
        var frames = Frames(label: .zero, height: 0)
        if content.verb != nil { frames.verb = NSRect(x: inset, y: top, width: verbWidth, height: line) }

        // Right to left: status, its mark, the copy button.
        var trailing = max(labelX, width - inset)
        if content.showsDot {
            let size = AgentStatusDotView.size
            let status = content.statusText.map { AgentChatText.width($0, font: detailFont) } ?? 0
            if status > 0, trailing - status - size - dotGap - columnGap - labelX >= minimumSubjectWidth {
                frames.status = NSRect(x: trailing - status, y: smallY, width: status, height: small)
                trailing -= status + dotGap
            }
            frames.dot = NSRect(x: trailing - size, y: top + (line - size) / 2, width: size, height: size)
            trailing -= size + columnGap
        }
        if hovering, content.copySource != nil {
            let size = AgentChatClosureButton.linkSize(copyTitle)
            frames.copy = NSRect(x: trailing - size.width, y: top + (line - size.height) / 2, width: size.width, height: size.height)
            trailing -= size.width + columnGap
        }
        let available = max(0, trailing - labelX)
        frames.label = NSRect(x: labelX, y: top, width: available, height: line)
        if let detail = content.detail {
            let label = AgentChatText.width(content.label, font: content.isCommand ? commandFont : labelFont)
            let room = available - label - dotGap
            if room >= 40 {
                frames.label.size.width = label
                frames.detail = NSRect(x: labelX + label + dotGap, y: smallY,
                                       width: min(room, AgentChatText.width(detail, font: detailFont)), height: small)
            }
        }
        var y = top + line
        let textWidth = max(1, width - inset - labelX)
        if let error = content.error {
            y += 2
            let height = AgentChatText.height(error, font: detailFont, width: textWidth, maximumLines: maximumErrorLines)
            frames.error = NSRect(x: labelX, y: y, width: textWidth, height: height)
            y += height
        }
        if content.showsRetry {
            y += 2
            let size = AgentChatClosureButton.linkSize(retryTitle)
            frames.retry = NSRect(x: labelX, y: y, width: size.width, height: size.height)
            y += size.height
        }
        frames.height = y + top
        return frames
    }

    /// `item.content` is `.tool` or `.thought`; `verb` comes from
    /// `verbForTool(_:input:)` or `verbForThought(_:now:)`. `inline` rows sit
    /// on the thread itself, without a card around them.
    func configure(item: AgentChatItem, verb: AgentToolVerb, actions: AgentChatRowActions, inline: Bool = false,
                   autoApproved: Bool = false) {
        self.item = item
        self.actions = actions
        isInline = inline
        let content = Self.content(item: item, verb: verb, autoApproved: autoApproved)
        self.content = content
        AgentChatText.apply(verbLabel, text: content.verb ?? "", font: Self.labelFont, color: .textMuted)
        let quiet = content.isStopped || (content.isThought && content.status != .running)
        AgentChatText.apply(label, text: content.label, font: content.isCommand ? Self.commandFont : Self.labelFont,
                            color: quiet ? .textMuted : .textPrimary)
        AgentChatText.apply(detailLabel, text: content.detail ?? "", font: Self.detailFont, color: .textMuted)
        dot.configure(status: content.status)
        AgentChatText.apply(statusLabel, text: content.statusText ?? "", font: Self.detailFont,
                            color: content.status == .failed ? .failure : .textMuted)
        AgentChatText.apply(errorLabel, text: content.error ?? "", font: Self.detailFont, color: .failure,
                            maximumLines: Self.maximumErrorLines)
        verbLabel.isHidden = content.verb == nil
        detailLabel.isHidden = content.detail == nil
        dot.isHidden = !content.showsDot
        statusLabel.isHidden = content.statusText == nil
        errorLabel.isHidden = content.error == nil
        retryButton.isHidden = !content.showsRetry
        copyButton.isHidden = !(isHovering && content.copySource != nil)
        toolTip = content.exactInput
        updateAccessibility(content)
        needsLayout = true
    }

    private func updateAccessibility(_ content: Content) {
        var parts: [String] = []
        if content.status != .done { parts.append(content.status.accessibilityName) }
        parts.append([content.verb, content.label].compactMap { $0 }.joined(separator: " "))
        if content.isAutoApproved { parts.append("Auto-approved") }
        if let detail = content.detail { parts.append(detail) }
        if let error = content.error { parts.append(error) }
        setAccessibilityLabel(parts.joined(separator: ", "))
        setAccessibilityHelp(content.exactInput)
        var custom: [NSAccessibilityCustomAction] = []
        if content.copySource != nil {
            custom.append(NSAccessibilityCustomAction(name: "Copy command", target: self, selector: #selector(accessibilityCopy)))
        }
        custom.append(NSAccessibilityCustomAction(name: "Open in Inspector", target: self, selector: #selector(accessibilityOpen)))
        if content.showsRetry {
            custom.append(NSAccessibilityCustomAction(name: "Ask to retry", target: self, selector: #selector(accessibilityRetry)))
        }
        setAccessibilityCustomActions(custom)
    }

    static func height(item: AgentChatItem, verb: AgentToolVerb, width: CGFloat, inline: Bool = false) -> CGFloat {
        frames(content: content(item: item, verb: verb, includesInput: false), width: width, hovering: false, inline: inline).height
    }

    override func layout() {
        super.layout()
        guard let content else { return }
        let frames = Self.frames(content: content, width: bounds.width, hovering: isHovering, inline: isInline)
        hoverSurface.frame = isInline ? bounds.insetBy(dx: -6, dy: 0) : bounds.insetBy(dx: 4, dy: 3)
        verbLabel.frame = frames.verb ?? .zero
        label.frame = frames.label
        dot.frame = frames.dot ?? .zero
        statusLabel.frame = frames.status ?? .zero
        copyButton.frame = frames.copy ?? .zero
        detailLabel.frame = frames.detail ?? .zero
        errorLabel.frame = frames.error ?? .zero
        retryButton.frame = frames.retry ?? .zero
    }

    /// Shows or hides hover affordances (tracking areas and tests).
    func setHovering(_ hovering: Bool) {
        isHovering = hovering
        hoverSurface.isHidden = !hovering
        copyButton.isHidden = !(hovering && content?.copySource != nil)
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        openInspector()
    }

    override func accessibilityPerformPress() -> Bool {
        openInspector()
        return true
    }

    func openInspector() {
        guard let item, let content else { return }
        if content.isThought {
            actions.openInspector(.thought(key: item.key), .reasoning)
        } else {
            actions.openInspector(.step(key: item.key), nil)
        }
    }

    func copyCommand() {
        guard let text = content?.copyText else { return }
        actions.copyText(text)
    }

    func askToRetry() {
        guard let item, content?.showsRetry == true else { return }
        actions.askToRetry(item.key)
    }

    @objc private func accessibilityCopy() -> Bool {
        copyCommand()
        return content?.copySource != nil
    }

    @objc private func accessibilityOpen() -> Bool {
        openInspector()
        return true
    }

    @objc private func accessibilityRetry() -> Bool {
        askToRetry()
        return content?.showsRetry == true
    }
}
