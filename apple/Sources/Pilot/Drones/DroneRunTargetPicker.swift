import AppKit

/// What the Run On list shows, apart from how it is drawn.
struct DroneRunTargetList: Equatable {
    struct Row: Equatable {
        var target: TerminalRunTarget
        var title: String
        /// Quiet text after the title, such as the Drone that Smart would use.
        var detail: String?
        /// Why it can't be chosen, or what else it is doing.
        var note: String?
        var jobs = 0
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

@MainActor
extension DroneRunTargetList {
    /// `laneDrones` counts the other Drones Smart is using for this terminal's worktrees.
    init(store: DroneStore, workspace: Workspace?, current: TerminalRunTarget, laneDrones: Int = 0, jobs: (UUID) -> Int) {
        let smart = store.smartCandidate(for: workspace)
        let detail = smart.map { current == .smart && laneDrones > 0 ? "\($0.name) +\(laneDrones)" : $0.name }
        let drones = store.records.map { record in
            let count = jobs(record.id), isEnabled = store.canRun(on: record.id)
            return Row(target: .drone(record.id), title: record.name,
                       note: count > 0 && isEnabled ? nil : store.runTargetNote(for: record.id),
                       jobs: count, cpu: isEnabled ? store.cpuPercents[record.id] : nil,
                       isCurrent: current == .drone(record.id), isEnabled: isEnabled)
        }
        let isOnline = { (row: Row) in row.note != "Offline" }
        sections = [
            Section(title: "This Mac", symbol: "laptopcomputer", rows: [Row(target: .local, title: "Local", isCurrent: current == .local)]),
            Section(title: "Automatic", symbol: "sparkles", rows: [
                Row(target: .smart, title: "Smart", detail: detail, note: smart == nil ? "No Drone Available" : nil,
                    isCurrent: current == .smart, isEnabled: smart != nil),
            ]),
            Section(title: "Drones", symbol: "macmini", rows: drones.filter(isOnline)),
            // The heading already says why these can't be chosen.
            Section(title: "Offline", symbol: "wifi.slash", rows: drones.filter { !isOnline($0) }.map { row in
                var row = row
                row.note = nil
                row.jobs = 0
                row.cpu = nil
                return row
            }),
        ].filter { !$0.rows.isEmpty }
    }
}

@MainActor
extension DroneStore {
    /// Jobs on a Drone that this Mac knows about: commands and chats Pilot has
    /// running there, and a fleet job the Drone reports itself.
    func runningJobs(on id: UUID, router: CommandRouter = .shared, chats: AgentChatRegistry = .shared) -> Int {
        guard states[id]?.isConnected == true else { return 0 }
        return router.running[id, default: 0] + chats.workingCount(on: id) + (activeJobIDs[id] == nil ? 0 : 1)
    }
}

/// The Run On dropdown: a filter, then Local, Smart and the Drones, with how
/// many jobs each Drone is running.
@MainActor
final class DroneRunTargetPicker: NSViewController, NSSearchFieldDelegate {
    private let content: () -> DroneRunTargetList
    private let onPick: (TerminalRunTarget) -> Void
    private let onAdd: () -> Void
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
    private(set) lazy var addRow = DroneRunTargetRowView(title: "Add a Drone…", symbol: "plus.circle") { [weak self] in
        self?.onDismiss()
        self?.onAdd()
    }
    private var shown: DroneRunTargetList?
    private var updates: Task<Void, Never>?

    private let scale = CGFloat(PilotUIZoomController.shared.factor)
    private var width: CGFloat { 280 * scale }
    private var rowHeight: CGFloat { 30 * scale }
    private static let inset: CGFloat = 10
    /// Space between groups, and around the filter and the line.
    private static let gap: CGFloat = 10
    private static let maximumListHeight: CGFloat = 440

    init(content: @escaping () -> DroneRunTargetList, onPick: @escaping (TerminalRunTarget) -> Void, onAdd: @escaping () -> Void) {
        self.content = content
        self.onPick = onPick
        self.onAdd = onAdd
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
        addRow.onHover = { [weak self] in self?.highlight($0) }
        addRow.setAccessibilityIdentifier("run-target.add")
        for item in [fieldFrame, filterIcon, field, scroll, empty, line, addRow] { view.addSubview(item) }
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
        // Job counts change while the list is open.
        updates = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        updates?.cancel()
        updates = nil
    }

    // MARK: Content

    func refresh() {
        let next = content().filtered(by: field.stringValue)
        guard next != shown else { return }
        let isSameList = shown?.sections.map(\.title) == next.sections.map(\.title) && shown?.rows.map(\.target) == next.rows.map(\.target)
        shown = next
        if isSameList {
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
        addRow.frame = NSRect(x: inset, y: line.frame.maxY + Self.gap - 2, width: inner, height: rowHeight)
        let size = NSSize(width: width, height: addRow.frame.maxY + inset)
        view.frame.size = size
        preferredContentSize = size
    }

    // MARK: Pointer and keyboard

    private var choices: [DroneRunTargetRowView] { rowViews.filter(\.isEnabled) + [addRow] }

    private func highlight(_ row: DroneRunTargetRowView?) {
        for view in rowViews + [addRow] where view.isHighlighted != (view === row) { view.isHighlighted = view === row }
    }

    private func moveHighlight(by step: Int) {
        let choices = choices
        let index = choices.firstIndex { $0.isHighlighted }.map { ($0 + step + choices.count) % choices.count }
        let row = choices[index ?? (step > 0 ? 0 : choices.count - 1)]
        highlight(row)
        if row !== addRow { document.scrollToVisible(row.frame.insetBy(dx: 0, dy: -rowHeight)) }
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
        let count = row.jobs == 0 && row.cpu != nil ? "No jobs running" : row.jobs == 1 ? "1 job running" : "\(row.jobs) jobs running"
        let jobs = row.jobs == 0 && row.cpu == nil ? nil : [count, row.cpu.map { "\($0)% CPU" }].compactMap { $0 }.joined(separator: ", ")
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
        if let row, let cpu = row.cpu {
            end = drawGauge(jobs: row.jobs, cpu: cpu, endingAt: end, scale: scale) - 8 * scale
        } else if let row, row.jobs > 0 {
            end = drawBadge(row.jobs > 99 ? "99+" : "\(row.jobs)", endingAt: end, scale: scale) - 8 * scale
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
