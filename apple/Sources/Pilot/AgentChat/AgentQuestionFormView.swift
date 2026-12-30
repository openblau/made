import AppKit

/// One questionnaire: native radio buttons and checkboxes with the agent's
/// recommendations already chosen. The pane owns this view, including the
/// unsent answers. A wide transcript shows every question in one row; a narrow
/// pane docks it in the composer's place, one question at a time (`compact`).
/// Once answered it stays in the transcript, disabled.
final class AgentQuestionFormView: NSView {
    enum State: Equatable {
        case open
        /// The selections shown are the answers that were sent.
        case sent
        /// The user wrote a message instead, so nothing stays selected.
        case answeredInComposer
    }

    private(set) var draft: AgentQuestionDraft
    private(set) var compact = false
    private(set) var state = State.open
    private let groups: [AgentQuestionGroupView]
    private let progress = AgentChatText.makeLabel()
    private let recommended = AgentChatClosureButton(title: "")
    private let back = AgentChatClosureButton(title: "Back")
    private let next = AgentChatClosureButton(title: "")
    private let write = AgentChatClosureButton(title: "")
    var onSend: (String) -> Void = { _ in }
    var onPageChange: () -> Void = {}
    var onWrite: () -> Void = {}
    var canSend = true { didSet { if oldValue != canSend { updateControls() } } }

    init(_ set: AgentQuestionSet) {
        draft = AgentQuestionDraft(set)
        groups = set.questions.enumerated().map { AgentQuestionGroupView($0.element, index: $0.offset) }
        super.init(frame: .zero)
        setAccessibilityIdentifier("agent-chat.questions")
        setAccessibilityRole(.group)
        for (index, group) in groups.enumerated() {
            group.onSelect = { [weak self] option in
                self?.draft.select(option, for: index)
                self?.updateControls()
            }
            group.onEdit = { [weak self] value in
                self?.draft.edit(value, for: index)
                self?.updateControls()
            }
            group.onSubmit = { [weak self] in
                guard let self, compact, next.isEnabled else { return }
                next.performClick(nil)
            }
        }
        recommended.setAccessibilityIdentifier("agent-chat.questions.recommended")
        recommended.onPress = { [weak self] in
            self?.draft.useRecommended()
            self?.updateControls()
        }
        back.setAccessibilityIdentifier("agent-chat.questions.back")
        back.onPress = { [weak self] in self?.move(by: -1) }
        next.setAccessibilityIdentifier("agent-chat.questions.next")
        next.isPrimary = true
        next.onPress = { [weak self] in
            guard let self else { return }
            if hasNext { move(by: 1) } else if state == .open, canSend, let reply = draft.reply { onSend(reply) }
        }
        write.isBordered = false
        write.imagePosition = .imageOnly
        write.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
        write.toolTip = "Answer in your own words"
        write.contentTintColor = AgentChatPalette.color(.textMuted)
        write.setAccessibilityLabel("Answer in your own words")
        write.setAccessibilityIdentifier("agent-chat.questions.write")
        write.onPress = { [weak self] in self?.onWrite() }
        let menu = NSMenu()
        let copy = NSMenuItem(title: "Copy Questions", action: #selector(copyQuestions), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        self.menu = menu
        show(compact: false)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    @objc private func copyQuestions() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft.set.text, forType: .string)
    }

    private var hasNext: Bool { compact && draft.page + 1 < groups.count }

    func show(compact: Bool) {
        self.compact = compact
        // Hidden pages are outside the key loop and accessibility tree.
        subviews = compact ? [progress, write, groups[draft.page], recommended, back, next]
            : groups + [progress, recommended, next] as [NSView]
        for group in groups { group.update(compact: compact) }
        for button in [back, next, recommended] { button.font = AgentChatText.font(13, .medium) }
        recommended.isBordered = !compact
        if compact {
            recommended.setLinkStyle("Use All Recommended", size: 13, weight: .regular, color: .textPrimary)
        } else {
            recommended.title = "Use Recommended"
        }
        updateControls()
        needsLayout = true
    }

    /// Ends the form. The answers stay readable but can't change.
    func finish(_ state: State) {
        guard self.state != state else { return }
        self.state = state
        if state == .answeredInComposer { draft.clear() }
        show(compact: false)
    }

    private func move(by delta: Int) {
        let page = draft.page + delta
        guard compact, groups.indices.contains(page) else { return }
        // The page change removes the focused control from the window.
        let hadFocus = hasFocus
        draft.page = page
        show(compact: true)
        onPageChange()
        if hadFocus { window?.makeFirstResponder(groups[page].firstControl) }
    }

    /// Keyboard focus is on one of the form's controls or fields.
    var hasFocus: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    private func updateControls() {
        for (index, group) in groups.enumerated() { group.update(draft.answers[index], isEnabled: state == .open) }
        let status = switch state {
        case .sent: "Answers sent"
        case .answeredInComposer: "You replied in your own words"
        case .open: compact ? "Question \(draft.page + 1) of \(groups.count)" : "\(draft.answered) of \(groups.count) answered"
        }
        AgentChatText.apply(progress, text: status, font: Self.progressFont(compact: compact), color: .textMuted)
        recommended.isHidden = state != .open || !draft.hasRecommendations
        back.isHidden = groups.count == 1
        back.isEnabled = draft.page > 0
        next.isHidden = state != .open
        next.title = hasNext ? "Next" : "Send Answers"
        next.isEnabled = hasNext ? draft.answers[draft.page].complete : canSend && draft.isComplete
        setAccessibilityLabel("Questions, " + status)
    }

    private static func progressFont(compact: Bool) -> NSFont { AgentChatText.font(compact ? 12 : 13) }

    /// Identical metrics for table height, dock height and drawing.
    func height(for width: CGFloat) -> CGFloat { arrange(width, apply: false) }

    override func layout() {
        super.layout()
        _ = arrange(bounds.width, apply: true)
    }

    private func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let inset: CGFloat = compact ? 12 : AgentChatTimelineLayout.rowInset
        let inner = max(1, width - inset * 2)
        var y: CGFloat = compact ? 14 : 4
        let progressHeight = AgentChatText.lineHeight(Self.progressFont(compact: compact))
        if compact {
            if apply {
                progress.frame = NSRect(x: inset + 2, y: y, width: max(1, inner - 28), height: progressHeight)
                write.frame = NSRect(x: width - inset - 20, y: y - 3, width: 20, height: 20)
            }
            y += progressHeight + 3
        }
        for (index, group) in groups.enumerated() where !compact || index == draft.page {
            let height = group.arrange(inner, apply: apply)
            if apply { group.frame = NSRect(x: inset, y: y, width: inner, height: height) }
            y += height + (compact ? 12 : 20)
        }
        guard state == .open else {
            if apply { progress.frame = NSRect(x: inset, y: y - 8, width: max(1, inner - 4), height: progressHeight) }
            return y - 8 + progressHeight + 8
        }

        let buttonHeight = max(28, next.cellSize.height, back.cellSize.height)
        let nextWidth = min(inner, max(76, next.cellSize.width))
        let backWidth = compact && !back.isHidden ? max(58, back.cellSize.width) : 0
        let recommendedWidth = recommended.isHidden ? 0 : min(inner, recommended.cellSize.width + 6)
        let stack = nextWidth + backWidth + recommendedWidth + 30 > inner
        let stackBack = backWidth + nextWidth + 8 > inner
        let buttonY = y + (stack && recommendedWidth > 0 ? buttonHeight + 4 : 0)
        let nextY = buttonY + (stackBack && backWidth > 0 ? buttonHeight + 4 : 0)
        if apply {
            let nextX = width - inset - nextWidth
            let recommendedX = compact ? inset + (stack ? 0 : 10) : stack ? width - inset - recommendedWidth : nextX - recommendedWidth - 8
            recommended.frame = NSRect(x: recommendedX, y: y, width: recommendedWidth, height: buttonHeight)
            back.frame = NSRect(x: stackBack ? inset : nextX - backWidth - 8, y: buttonY,
                                width: min(inner, backWidth), height: buttonHeight)
            next.frame = NSRect(x: nextX, y: nextY, width: nextWidth, height: buttonHeight)
            if !compact {
                let edge = recommendedWidth > 0 ? recommendedX : nextX
                progress.frame = NSRect(x: inset, y: y + (buttonHeight - progressHeight) / 2,
                                        width: max(0, edge - inset - 10), height: progressHeight)
            }
        }
        return nextY + buttonHeight + (compact ? 12 : 8)
    }
}

/// A field that reports focus, so its surface can draw the ring.
private final class AgentQuestionTextField: NSTextField {
    var onFocusChange: (Bool) -> Void = { _ in }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange(true) }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange(false)
    }
}

/// A question and its answers: native radio buttons or checkboxes, including
/// the written answer. The label and description are also clickable.
private final class AgentQuestionGroupView: NSView, NSTextFieldDelegate {
    @MainActor
    private struct Row {
        let control: NSButton
        let label = AgentChatText.makeLabel(wrapping: true)
        let detail = AgentChatText.makeLabel(wrapping: true)
        let badge = AgentChatText.makeLabel()
    }

    private static let badgeText = "Recommended"
    private static let textX: CGFloat = 40
    private static let trailing: CGFloat = 14
    private static let rowPadding: CGFloat = 10

    private let question: AgentQuestionSet.Question
    private let heading = AgentChatText.makeLabel(wrapping: true)
    private let surface = AgentChatSurfaceView(fill: .card, border: .cardBorder, cornerRadius: 10)
    private let field = AgentChatSurfaceView(fill: .field, border: .cardBorder, cornerRadius: 6)
    private let custom = AgentQuestionTextField()
    private var rows: [Row] = []
    private var compact = false
    /// A finished form drops the field nobody wrote in.
    private var showsCustom = true
    var firstControl: NSView? { rows.first { $0.control.state == .on }?.control ?? rows.first?.control }
    var onSelect: (Int?) -> Void = { _ in }
    var onEdit: (String) -> Void = { _ in }
    /// Return in the written answer.
    var onSubmit: () -> Void = {}

    init(_ question: AgentQuestionSet.Question, index: Int) {
        self.question = question
        super.init(frame: .zero)
        let prefix = "agent-chat.questions.\(index)"
        setAccessibilityRole(.group)
        setAccessibilityLabel([question.title, question.hint].compactMap { $0 }.joined(separator: ", "))
        addSubview(heading)
        addSubview(surface)
        for number in 0...question.options.count {
            let button = question.multiple
                ? NSButton(checkboxWithTitle: "", target: self, action: #selector(selectRow(_:)))
                : NSButton(radioButtonWithTitle: "", target: self, action: #selector(selectRow(_:)))
            button.tag = number
            button.setAccessibilityIdentifier("\(prefix).\(number)")
            let row = Row(control: button)
            addSubview(button)
            if number < question.options.count {
                let choice = question.options[number]
                button.setAccessibilityLabel(choice.title + (choice.recommended ? ", recommended" : ""))
                button.setAccessibilityHelp(choice.detail)
                for label in [row.label, row.detail, row.badge] {
                    label.setAccessibilityElement(false)
                    addSubview(label)
                }
            } else {
                button.setAccessibilityLabel("Something else")
            }
            rows.append(row)
        }
        custom.isBordered = false
        custom.drawsBackground = false
        custom.focusRingType = .none
        custom.setAccessibilityLabel("Something else for " + question.title)
        custom.setAccessibilityIdentifier(prefix + ".custom")
        custom.cell?.isScrollable = true
        custom.cell?.usesSingleLineMode = true
        custom.delegate = self
        custom.onFocusChange = { [weak self] in self?.field.isFocused = $0 }
        addSubview(field)
        addSubview(custom)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    /// Applies the presentation and the current text sizes.
    func update(compact: Bool) {
        self.compact = compact
        // The dock is glass, so its card lightens what is behind it.
        surface.overlay = compact ? NSColor.labelColor.withAlphaComponent(0.05) : nil
        surface.border = compact ? nil : .cardBorder
        heading.attributedStringValue = title
        custom.font = AgentChatText.font(13)
        custom.textColor = AgentChatPalette.color(.textPrimary)
        custom.placeholderAttributedString = NSAttributedString(
            string: "Something else" + (question.customHint.map { ", like " + $0 } ?? ""),
            attributes: [.font: AgentChatText.font(13), .foregroundColor: AgentChatPalette.color(.textMuted)]
        )
        for (option, row) in zip(question.options, rows) {
            AgentChatText.apply(row.label, text: option.title, font: AgentChatText.font(13), color: .textPrimary)
            AgentChatText.apply(row.detail, text: option.detail ?? "", font: AgentChatText.font(12), color: .textMuted)
            AgentChatText.apply(row.badge, text: option.recommended ? Self.badgeText : "", font: AgentChatText.font(12), color: .textMuted)
        }
    }

    /// The question, then its aside in the same paragraph.
    private var title: NSAttributedString {
        let text = NSMutableAttributedString(string: question.title, attributes: [
            .font: AgentChatText.font(compact ? 14 : 13, .semibold), .foregroundColor: AgentChatPalette.color(.textPrimary),
        ])
        if let hint = question.hint {
            text.append(NSAttributedString(string: "\u{2002}" + hint, attributes: [
                .font: AgentChatText.font(13), .foregroundColor: AgentChatPalette.color(.textMuted),
            ]))
        }
        return text
    }

    func update(_ answer: AgentQuestionDraft.Answer, isEnabled: Bool) {
        for (index, row) in rows.enumerated() {
            let checked = index == question.options.count ? answer.usesCustom : answer.selections.contains(index)
            row.control.state = checked ? .on : .off
            row.control.isEnabled = isEnabled
        }
        showsCustom = isEnabled || answer.usesCustom
        for view in [rows.last?.control, field, custom] { view?.isHidden = !showsCustom }
        custom.isEditable = isEnabled
        custom.isSelectable = true
        if custom.stringValue != answer.custom { custom.stringValue = answer.custom }
    }

    @objc private func selectRow(_ sender: NSButton) {
        let other = sender.tag == question.options.count
        onSelect(other ? nil : sender.tag)
        if other, sender.state == .on { window?.makeFirstResponder(custom) }
    }

    func controlTextDidChange(_ obj: Notification) { onEdit(custom.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(insertNewline(_:)) else { return false }
        onSubmit()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard surface.frame.contains(point),
              let row = rows.last(where: { $0.control.frame.minY - Self.rowPadding <= point.y }) else { return }
        row.control.performClick(nil)
    }

    func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let headingWidth = max(1, width - 4)
        heading.preferredMaxLayoutWidth = headingWidth
        let bounds = NSRect(x: 0, y: 0, width: headingWidth, height: CGFloat.greatestFiniteMagnitude)
        let headingHeight = ceil(heading.cell?.cellSize(forBounds: bounds).height ?? 0)
        let top = headingHeight + 8
        // Labels start early so their text lines up with the separators.
        let labelX = Self.textX - AgentChatText.fieldInset
        let available = max(1, width - Self.textX - Self.trailing)
        let textWidth = available + AgentChatText.fieldInset * 2
        let labelFont = AgentChatText.font(13), detailFont = AgentChatText.font(12)
        let line = AgentChatText.lineHeight(labelFont)
        let badge = NSSize(width: AgentChatText.width(Self.badgeText, font: detailFont), height: AgentChatText.lineHeight(detailFont))
        let controlSize: CGFloat = 20
        var separators: [NSRect] = []
        var y = top
        for (option, row) in zip(question.options, rows) {
            if y > top { separators.append(NSRect(x: Self.textX, y: y - top, width: available, height: 1)) }
            // A narrow card puts the badge under the label.
            let below = option.recommended && available < badge.width * 2.5
            let labelWidth = textWidth - (option.recommended && !below ? badge.width + 8 : 0)
            let labelHeight = AgentChatText.height(option.title, font: labelFont, width: labelWidth)
            let detailHeight = AgentChatText.height(option.detail ?? "", font: detailFont, width: textWidth)
            y += Self.rowPadding
            if apply {
                row.control.frame = NSRect(x: 11, y: y + (line - controlSize) / 2, width: controlSize, height: controlSize)
                row.label.frame = NSRect(x: labelX, y: y, width: labelWidth, height: labelHeight)
                row.badge.frame = !option.recommended ? .zero
                    : NSRect(x: below ? labelX : labelX + textWidth - badge.width,
                             y: below ? y + labelHeight + 1 : y + (line - badge.height) / 2,
                             width: min(badge.width, textWidth), height: badge.height)
            }
            y += labelHeight + (below ? badge.height + 1 : 0)
            if apply { row.detail.frame = NSRect(x: labelX, y: y + 1, width: textWidth, height: detailHeight) }
            y += (detailHeight > 0 ? detailHeight + 1 : 0) + Self.rowPadding
        }
        let fieldHeight = line + 11
        if showsCustom { separators.append(NSRect(x: Self.textX, y: y - top, width: available, height: 1)) }
        if apply, showsCustom {
            let fieldFrame = NSRect(x: Self.textX, y: y + 9, width: available, height: fieldHeight)
            field.frame = fieldFrame
            custom.frame = NSRect(x: fieldFrame.minX + 6, y: fieldFrame.midY - line / 2, width: max(1, fieldFrame.width - 12), height: line)
            rows.last?.control.frame = NSRect(x: 11, y: fieldFrame.midY - controlSize / 2, width: controlSize, height: controlSize)
        }
        if showsCustom { y += fieldHeight + 17 }
        if apply {
            heading.frame = NSRect(x: compact ? 2 : 0, y: 0, width: headingWidth, height: headingHeight)
            surface.frame = NSRect(x: 0, y: top, width: width, height: y - top)
            surface.separators = separators
        }
        return y
    }
}
