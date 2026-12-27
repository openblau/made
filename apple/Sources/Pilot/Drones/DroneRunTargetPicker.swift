import AppKit

extension DroneConnectionState {
    var pickerNote: String? {
        switch self {
        case .paused: "Paused"
        case .connecting: "Connecting…"
        case .unauthorized, .pairing: "Needs approval"
        case .incompatible: "Incompatible"
        case .offline(_, .some): "Reconnecting…"
        case .busy: "Busy"
        case .forgetting: "Forgetting…"
        case .offline, .connected: nil
        }
    }
}

/// What the Run On list shows, apart from how it is drawn.
struct DroneRunTargetList: Equatable {
    struct Row: Equatable {
        var target: TerminalRunTarget
        var title: String
        /// Quiet text after the title, such as the Drone that Smart would use.
        var detail: String?
        /// Why it can't be chosen, or what else it is doing.
        var note: String?
        /// Only this Mac and connected Drones have a known count.
        var jobs: Int?
        /// The Drone's CPU use, 0–100, from Drone 0.0.9 on.
        var cpu: Int?
        var isCurrent = false
        var isEnabled = true
    }
    struct Section: Equatable {
        var title: String
        var symbol: String
        var rows: [Row]
    }

    var sections: [Section]
    var rows: [Row] { sections.flatMap(\.rows) }

    func filtered(by query: String) -> Self {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return self }
        return Self(sections: sections.compactMap { section in
            var section = section
            section.rows.removeAll { row in !words.allSatisfy { row.title.localizedStandardContains($0) } }
            return section.rows.isEmpty ? nil : section
        })
    }
}

extension DroneRunTargetList {
    /// `laneDrones` counts the other Drones Smart is using for this terminal's worktrees.
    @MainActor
    init(
        store: DroneStore, workspace: Workspace?, current: TerminalRunTarget, laneDrones: Int = 0,
        chats: AgentChatRegistry = .shared, terminalJobs: Int = PersistentTerminalSession.workingAgentCount()
    ) {
        self.init(candidates: store.smartCandidates(for: workspace, chats: chats),
                  localJobs: terminalJobs + chats.workingCount(on: nil), current: current, laneDrones: laneDrones)
    }

    init(candidates: [DroneSmartCandidate], localJobs: Int, current: TerminalRunTarget, laneDrones: Int = 0) {
        let smart = DroneSmartCandidate.choose(from: candidates)
        let detail = smart.map { current == .smart && laneDrones > 0 ? "\($0.name) +\(laneDrones)" : $0.name }
        let drones = candidates.map { drone in
            let note: String? = switch drone.status {
            case .busy where drone.jobs == 0: "Busy"
            case .syncing: "Syncing"
            case .draining: "Draining"
            default: nil
            }
            return Row(target: .drone(drone.id), title: drone.name,
                       note: drone.isConnected ? note : drone.unavailableReason, jobs: drone.isConnected ? drone.jobs : nil,
                       cpu: drone.isConnected ? drone.cpu : nil,
                       isCurrent: current == .drone(drone.id), isEnabled: drone.isConnected && drone.status != .draining)
        }
        sections = [
            Section(title: "This Mac", symbol: "laptopcomputer", rows: [
                Row(target: .local, title: "Local", jobs: localJobs, isCurrent: current == .local),
            ]),
            Section(title: "Automatic", symbol: "sparkles", rows: [
                Row(target: .smart, title: "Smart", detail: detail, note: smart == nil ? "No Drone Available" : nil,
                    isCurrent: current == .smart, isEnabled: smart != nil),
            ]),
            Section(title: "Drones", symbol: "macmini", rows: drones.filter { $0.jobs != nil }),
            Section(title: "Offline", symbol: "wifi.slash", rows: drones.filter { $0.jobs == nil }),
        ].filter { !$0.rows.isEmpty }
    }
}

/// The Run On dropdown shows the active job count for each machine.
@MainActor
final class DroneRunTargetPicker: NSViewController, NSSearchFieldDelegate {
    private let content: () -> DroneRunTargetList
    private let activeTransfer: () -> DroneTransferCenter.Entry?
    private let onPick: (TerminalRunTarget) -> Void
    private let onAdd: () -> Void
    private let onCancelTransfer: (DroneTransferCenter.ID) -> Void
    var onDismiss: () -> Void = {}

    let field = NSSearchField()
    private let fieldFrame = FieldFrame()
    private let filterIcon = NSImageView()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let empty = NSTextField(labelWithString: "No Matches")
    private let line = NSBox()
    private(set) var rowViews: [DroneRunTargetRowView] = []
    private(set) var headings: [NSView] = []
    private(set) lazy var cancelTransferRow = DroneRunTargetRowView(title: "Cancel Transfer", symbol: "xmark.circle") { [weak self] in
        guard let self, let entry = self.activeTransfer() else { return }
        self.onDismiss()
        self.onCancelTransfer(entry.id)
    }
    private(set) lazy var addRow = DroneRunTargetRowView(title: "Add a Drone…", symbol: "plus.circle") { [weak self] in
        self?.onDismiss()
        self?.onAdd()
    }
    private var shown: DroneRunTargetList?
    private var showingCancelTransfer = false
    private let observation = NativeSettingsObservation()

    private let scale = CGFloat(PilotUIZoomController.shared.factor)
    private var width: CGFloat { 280 * scale }
    private var rowHeight: CGFloat { 30 * scale }
    private static let inset: CGFloat = 10
    /// Space between groups, and around the filter and the line.
    private static let gap: CGFloat = 10
    private static let maximumListHeight: CGFloat = 440

    init(
        content: @escaping () -> DroneRunTargetList,
        activeTransfer: @escaping () -> DroneTransferCenter.Entry? = { nil },
        onPick: @escaping (TerminalRunTarget) -> Void,
        onAdd: @escaping () -> Void,
        onCancelTransfer: @escaping (DroneTransferCenter.ID) -> Void = { DroneTransferCenter.shared.cancel($0) }
    ) {
        self.content = content
        self.activeTransfer = activeTransfer
        self.onPick = onPick
        self.onAdd = onAdd
        self.onCancelTransfer = onCancelTransfer
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    private final class FieldFrame: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let radius = bounds.height * 0.28
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            shape.fill()
            NSColor.separatorColor.setStroke()
            shape.stroke()
        }
    }

    override func loadView() {
        view = FlippedView()
        view.setAccessibilityLabel("Run on")
        let font = PilotTypography.font(size: 13)
        field.font = font
        field.placeholderAttributedString = NSAttributedString(string: "Filter…", attributes: [
            .font: font, .foregroundColor: NSColor.placeholderTextColor,
        ])
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        (field.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        field.delegate = self
        field.setAccessibilityLabel("Filter where to run")
        field.setAccessibilityIdentifier("run-target.filter")
        filterIcon.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil)
        filterIcon.symbolConfiguration = .init(pointSize: 13 * scale, weight: .regular)
        filterIcon.contentTintColor = .secondaryLabelColor
        filterIcon.setAccessibilityElement(false)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = document
        empty.font = font
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        line.boxType = .separator
        cancelTransferRow.onHover = { [weak self] in self?.highlight($0) }
        cancelTransferRow.setAccessibilityIdentifier("run-target.cancel-transfer")
        cancelTransferRow.isHidden = true
        addRow.onHover = { [weak self] in self?.highlight($0) }
        addRow.setAccessibilityIdentifier("run-target.add")
        for item in [fieldFrame, filterIcon, field, scroll, empty, line, cancelTransferRow, addRow] { view.addSubview(item) }
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
        observation.start { [weak self] in self?.refresh() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        observation.stop()
    }

    // MARK: Content

    func refresh() {
        let transfer = activeTransfer()
        let wantsCancel = transfer != nil
        cancelTransferRow.toolTip = transfer.map { "Cancel active transfer (\($0.progress.summary()))" }
        cancelTransferRow.setAccessibilityLabel(transfer.map { "Cancel Transfer, \($0.progress.summary())" } ?? "Cancel Transfer")
        let next = content().filtered(by: field.stringValue)
        guard next != shown || wantsCancel != showingCancelTransfer else { return }
        let isSameList = shown?.sections.map(\.title) == next.sections.map(\.title) && shown?.rows.map(\.target) == next.rows.map(\.target)
        let cancelChanged = wantsCancel != showingCancelTransfer
        showingCancelTransfer = wantsCancel
        cancelTransferRow.isHidden = !wantsCancel
        shown = next
        if isSameList && !cancelChanged {
            for (view, row) in zip(rowViews, next.rows) { view.show(row) }
            return
        }
        rebuild(next)
    }

    private func rebuild(_ list: DroneRunTargetList) {
        let highlighted = rowViews.first { $0.isHighlighted }?.row?.target
        (rowViews + headings).forEach { $0.removeFromSuperview() }
        rowViews = []
        headings = []
        var y: CGFloat = 0
        let headingHeight = 26 * scale
        for (index, section) in list.sections.enumerated() {
            if index > 0 { y += Self.gap }
            let heading = DroneRunTargetRowView(heading: section.title, symbol: section.symbol)
            heading.frame = NSRect(x: Self.inset, y: y, width: width - 2 * Self.inset, height: headingHeight)
            document.addSubview(heading)
            headings.append(heading)
            y += headingHeight
            for row in section.rows {
                let view = DroneRunTargetRowView(title: row.title) { [weak self] in
                    self?.onDismiss()
                    self?.onPick(row.target)
                }
                view.show(row)
                view.onHover = { [weak self] in self?.highlight($0) }
                view.frame = NSRect(x: Self.inset, y: y, width: width - 2 * Self.inset, height: rowHeight)
                document.addSubview(view)
                rowViews.append(view)
                y += rowHeight
            }
        }
        layOut(listHeight: list.sections.isEmpty ? rowHeight : y)
        empty.isHidden = !list.sections.isEmpty
        highlight(rowViews.first { $0.row?.target == highlighted && $0.isEnabled })
    }

    private func layOut(listHeight: CGFloat) {
        let inset = Self.inset, inner = width - 2 * inset
        fieldFrame.frame = NSRect(x: inset, y: inset, width: inner, height: 32 * scale)
        filterIcon.frame = NSRect(x: inset + 8, y: inset, width: 18 * scale, height: 32 * scale)
        let textHeight = ceil(field.intrinsicContentSize.height)
        let textX = inset + DroneRunTargetRowView.textInset * scale - 2
        field.frame = NSRect(x: textX, y: inset + (32 * scale - textHeight) / 2, width: inset + inner - textX - 6, height: textHeight)
        let top = fieldFrame.frame.maxY + Self.gap
        let shownHeight = min(listHeight, Self.maximumListHeight * scale)
        scroll.frame = NSRect(x: 0, y: top, width: width, height: shownHeight)
        document.frame = NSRect(x: 0, y: 0, width: width, height: listHeight)
        empty.frame = NSRect(x: inset, y: top + 6 * scale, width: inner, height: rowHeight - 6 * scale)
        line.frame = NSRect(x: inset + 10, y: scroll.frame.maxY + Self.gap, width: inner - 20, height: 1)
        var footerY = line.frame.maxY + Self.gap - 2
        if showingCancelTransfer {
            cancelTransferRow.frame = NSRect(x: inset, y: footerY, width: inner, height: rowHeight)
            footerY = cancelTransferRow.frame.maxY
        } else {
            cancelTransferRow.frame = .zero
        }
        addRow.frame = NSRect(x: inset, y: footerY, width: inner, height: rowHeight)
        let size = NSSize(width: width, height: addRow.frame.maxY + inset)
        view.frame.size = size
        preferredContentSize = size
    }

    // MARK: Pointer and keyboard

    private var footerChoices: [DroneRunTargetRowView] {
        showingCancelTransfer ? [cancelTransferRow, addRow] : [addRow]
    }

    private var choices: [DroneRunTargetRowView] { rowViews.filter(\.isEnabled) + footerChoices }

    private func highlight(_ row: DroneRunTargetRowView?) {
        for view in rowViews + [cancelTransferRow, addRow] where view.isHighlighted != (view === row) {
            view.isHighlighted = view === row
        }
    }

    private func moveHighlight(by step: Int) {
        let choices = choices
        let index = choices.firstIndex { $0.isHighlighted }.map { ($0 + step + choices.count) % choices.count }
        let row = choices[index ?? (step > 0 ? 0 : choices.count - 1)]
        highlight(row)
        if row !== addRow && row !== cancelTransferRow { document.scrollToVisible(row.frame.insetBy(dx: 0, dy: -rowHeight)) }
        NSAccessibility.post(element: row, notification: .focusedUIElementChanged)
    }

    func controlTextDidChange(_ notification: Notification) {
        refresh()
        highlight(field.stringValue.isEmpty ? nil : rowViews.first(where: \.isEnabled))
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): moveHighlight(by: 1)
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)): moveHighlight(by: -1)
        case #selector(NSResponder.insertNewline(_:)): choices.first(where: \.isHighlighted)?.activate()
        case #selector(NSResponder.cancelOperation(_:)): onDismiss()
        default: return false
        }
        return true
    }
}

/// A row or heading of the Run On list, drawn like a menu item.
@MainActor
final class DroneRunTargetRowView: NSView {
    /// Where titles start; the check mark or symbol sits before it.
    static let textInset: CGFloat = 34
    private(set) var row: DroneRunTargetList.Row?
    private(set) var isEnabled = true
    private let title: String
    private let symbol: String?
    private let isHeading: Bool
    private let perform: () -> Void
    var onHover: (DroneRunTargetRowView?) -> Void = { _ in }
    var isHighlighted = false { didSet { if isHighlighted != oldValue { needsDisplay = true } } }

    init(title: String, symbol: String? = nil, perform: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.perform = perform
        isHeading = false
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    init(heading: String, symbol: String) {
        title = heading
        self.symbol = symbol
        perform = {}
        isHeading = true
        super.init(frame: .zero)
        isEnabled = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(heading)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: DroneRunTargetList.Row) {
        self.row = row
        isEnabled = row.isEnabled
        if !isEnabled { isHighlighted = false }
        let count = row.jobs.map { $0 == 1 ? "1 job running" : "\($0) jobs running" }
        let jobs = count.map { [$0, row.cpu.map { "\($0)% CPU" }].compactMap { $0 }.joined(separator: ", ") }
        toolTip = jobs
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel([row.title, row.detail, row.note, jobs].compactMap { $0 }.joined(separator: ", "))
        setAccessibilityValue(row.isCurrent ? 1 : 0)
        setAccessibilityEnabled(row.isEnabled)
        setAccessibilityIdentifier("run-target.row.\(row.title)")
        needsDisplay = true
    }

    func activate() { if isEnabled { perform() } }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { activate() }
    }
    override func accessibilityPerformPress() -> Bool {
        activate()
        return isEnabled
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onHover(isEnabled ? self : nil) }
    override func mouseMoved(with event: NSEvent) { if isEnabled, !isHighlighted { onHover(self) } }
    override func mouseExited(with event: NSEvent) { if isHighlighted { onHover(nil) } }

    override func draw(_ dirtyRect: NSRect) {
        let scale = CGFloat(PilotUIZoomController.shared.factor)
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8 * scale, yRadius: 8 * scale).fill()
        }
        let selected = NSColor.alternateSelectedControlTextColor
        let text: NSColor = isHighlighted ? selected : isHeading ? .secondaryLabelColor : isEnabled ? .labelColor : .tertiaryLabelColor
        let quiet: NSColor = isHighlighted ? selected.withAlphaComponent(0.8) : isEnabled ? .secondaryLabelColor : .tertiaryLabelColor

        if let name = symbol ?? (row?.isCurrent == true ? "checkmark" : nil) {
            draw(symbol: name, size: (isHeading ? 12 : 13) * scale, color: text, centeredAt: 17 * scale)
        }
        var end = bounds.maxX - 10 * scale
        if let jobs = row?.jobs, let cpu = row?.cpu {
            end = drawGauge(jobs: jobs, cpu: cpu, endingAt: end, scale: scale) - 8 * scale
        } else if let jobs = row?.jobs {
            end = drawBadge(jobs > 99 ? "99+" : "\(jobs)", endingAt: end, scale: scale) - 8 * scale
        }
        if let note = row?.note {
            let note = string(note, size: 11, color: quiet)
            let width = ceil(note.size().width)
            draw(note, in: NSRect(x: end - width, y: 0, width: width, height: bounds.height))
            end -= width + 8 * scale
        }
        let start = Self.textInset * scale
        let label = NSMutableAttributedString(attributedString: string(title, size: isHeading ? 12 : 13, weight: isHeading ? .medium : .regular, color: text))
        if let detail = row?.detail { label.append(string("  " + detail, size: 11, color: quiet)) }
        draw(label, in: NSRect(x: start, y: 0, width: max(0, end - start), height: bounds.height))
    }

    private func string(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: PilotTypography.font(size: size, weight: weight), .foregroundColor: color])
    }

    private func draw(_ text: NSAttributedString, in area: NSRect) {
        let height = ceil(text.size().height)
        text.draw(with: NSRect(x: area.minX, y: ((area.height - height) / 2).rounded(), width: area.width, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func draw(symbol: String, size: CGFloat, color: NSColor, centeredAt x: CGFloat) {
        let style = NSImage.SymbolConfiguration(pointSize: size, weight: .medium).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(style) else { return }
        image.draw(in: NSRect(x: x - image.size.width / 2, y: (bounds.height - image.size.height) / 2,
                              width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// The job count inside a ring filled to the Drone's CPU use. Returns where it starts.
    private func drawGauge(jobs: Int, cpu: Int, endingAt end: CGFloat, scale: CGFloat) -> CGFloat {
        let size = 22 * scale, line = 2.5 * scale
        let area = NSRect(x: end - size, y: (bounds.height - size) / 2, width: size, height: size)
        // The arc is drawn y-up, with its gap at the bottom; this view is flipped.
        let flip = AffineTransform(m11: 1, m12: 0, m21: 0, m22: -1, tX: 0, tY: 2 * area.midY)
        func stroke(_ fraction: Double, _ color: NSColor) {
            let path = WorkspaceGaugeArc(fraction: fraction).inset(by: line / 2).path(in: area)
            path.transform(using: flip)
            path.lineWidth = line
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
        }
        let onAccent = NSColor.alternateSelectedControlTextColor
        stroke(1, isHighlighted ? onAccent.withAlphaComponent(0.3) : NSColor.labelColor.withAlphaComponent(0.15))
        let load: NSColor = cpu >= 90 ? .systemRed : cpu >= 70 ? .systemOrange : .systemGreen
        stroke(Double(cpu) / 100, isHighlighted ? onAccent : load)
        let label = NSAttributedString(string: jobs > 99 ? "99+" : "\(jobs)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: (jobs > 9 ? 8 : 10) * scale, weight: .semibold),
            .foregroundColor: isHighlighted ? onAccent : NSColor.labelColor,
        ])
        let text = label.size()
        label.draw(at: NSPoint(x: area.midX - text.width / 2, y: area.midY - text.height / 2))
        return area.minX
    }

    /// Returns where the badge starts.
    private func drawBadge(_ count: String, endingAt end: CGFloat, scale: CGFloat) -> CGFloat {
        let onAccent = NSColor.alternateSelectedControlTextColor
        let label = NSAttributedString(string: count, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .semibold),
            .foregroundColor: isHighlighted ? onAccent : NSColor.labelColor,
        ])
        let size = label.size(), height = 18 * scale
        let width = max(height + 4 * scale, ceil(size.width) + 12 * scale)
        let badge = NSRect(x: end - width, y: (bounds.height - height) / 2, width: width, height: height)
        (isHighlighted ? onAccent.withAlphaComponent(0.25) : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
        NSBezierPath(roundedRect: badge, xRadius: height / 2, yRadius: height / 2).fill()
        label.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
        return badge.minX
    }
}
