import AppKit

/// TextKit 1 measurement matching the approval input view's layout exactly.
@MainActor
private enum ApprovalInputMeasure {
    static let storage = NSTextStorage()
    static let layout = NSLayoutManager()
    static let container: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        return container
    }()

    private static var cache: [String: CGFloat] = [:]

    /// Cached by text, width, and font: the docked card is measured on every
    /// pane layout and its input can be 64 K characters.
    static func height(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        let key = "\(text.hashValue)#\(text.utf16.count)#\(width)#\(font.fontName)#\(font.pointSize)"
        if let cached = cache[key] { return cached }
        let value = measure(text, font: font, width: width)
        if cache.count > 64 { cache.removeAll(keepingCapacity: true) }
        cache[key] = value
        return value
    }

    private static func measure(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        let box = container
        box.size = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
        storage.setAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        layout.ensureLayout(for: box)
        return ceil(layout.usedRect(for: box).height)
    }
}

/// A pending permission request, docked above the composer (head of the
/// queue): what would happen, the exact input with secrets masked and a reveal
/// affordance, and one button per agent option with names verbatim. A
/// one-line input sits beside the buttons; anything longer gets a scrollable
/// well above them, so the whole input can always be reviewed. The agent's
/// first option is rightmost, and on top when a narrow card stacks them. A
/// line above the title names a requesting subagent and counts the requests
/// behind this one. "Cancel Request" is a button when no option declines, and
/// always in the card's context menu.
///
/// Never default/primary on allow_always or mode-changing (exit-plan-*)
/// options. Never takes first responder automatically; Return activates the
/// first option only when the card has explicit focus.
final class ApprovalCardView: NSView {
    static let accessibilityIdentifierValue = "agent-chat.approval"
    static let padding = NSSize(width: 14, height: 12)
    static let maximumInputHeight: CGFloat = 120
    static let inputInset = NSSize(width: 8, height: 6)
    /// Least width the text keeps when the buttons sit beside it.
    static let minimumTextWidth: CGFloat = 140
    static let columnGap: CGFloat = 16
    static let buttonSpacing: CGFloat = 8
    static let maximumInputCharacters = 64 * 1_024
    /// Redacted before the shown input is clipped, so a secret crossing the
    /// cut still matches: one key token and value (≤ 4 K each) past it. The
    /// card redacts on the main actor, so this stays near the shown limit.
    static let redactedInputCharacters = maximumInputCharacters + 8 * 1_024
    static let cancelTitle = "Cancel Request"
    static let revealTitle = "Reveal secrets"
    static let hideTitle = "Hide secrets"
    static var headerFont: NSFont { AgentChatText.font(12) }
    static var titleFont: NSFont { AgentChatText.font(13) }
    static var inputFont: NSFont { AgentChatText.font(12, monospaced: true) }
    static var buttonFont: NSFont { AgentChatText.font(13) }

    /// Everything the card shows, already redacted.
    struct Content: Equatable {
        struct Option: Equatable {
            var id: String
            var name: String
            var isDefault: Bool
        }

        /// The requesting subagent and "N more"; empty for the usual request.
        var header: String
        var title: String
        /// What the call does, when the agent's own title says it differently.
        var verbLine: String?
        /// Empty when there is nothing to review beyond the title.
        var maskedInput: String
        /// Raw input for "Reveal secrets"; nil when nothing was masked or no
        /// unredacted input was supplied.
        var revealedInput: String?
        var options: [Option]
        /// No option declines, so the card itself offers "Cancel Request".
        var showsCancel: Bool

        var defaultOptionID: String? { options.first { $0.isDefault }?.id }
    }

    let surface = AgentChatSurfaceView(fill: .card, border: .cardBorder, cornerRadius: 10)
    let headerLabel = AgentChatText.makeLabel()
    let titleLabel = AgentChatText.makeLabel(wrapping: true, selectable: true)
    let verbLabel = AgentChatText.makeLabel()
    let inputSurface = AgentChatSurfaceView(fill: .field, border: .cardBorder, cornerRadius: 6)
    let inputScroll = NSScrollView()
    let inputText: NSTextView
    let revealButton = AgentChatClosureButton.link(revealTitle)
    private(set) var optionButtons: [AgentChatClosureButton] = []
    let cancelButton = AgentChatClosureButton(title: cancelTitle)
    private(set) var content: Content?
    private(set) var isRevealed = false
    private var requestID: JSONValue?
    /// The request the user focused the card for. Return answers only that
    /// request, so a new head of queue arriving while the card has focus is
    /// never approved by a keystroke meant for the previous one.
    private var armedRequestID: JSONValue?
    private var onChoose: (String) -> Void = { _ in }
    private var onCancelRequest: () -> Void = {}

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        inputText = NSTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        setAccessibilityRole(.group)
        inputText.isEditable = false
        inputText.isSelectable = true
        inputText.isRichText = false
        inputText.drawsBackground = false
        inputText.textContainerInset = Self.inputInset
        inputText.isVerticallyResizable = true
        inputText.isHorizontallyResizable = false
        inputText.autoresizingMask = [.width]
        inputText.setAccessibilityLabel("Requested input")
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.scrollerStyle = .overlay
        inputScroll.borderType = .noBorder
        inputScroll.documentView = inputText
        cancelButton.font = Self.buttonFont
        cancelButton.setAccessibilityIdentifier("agent-chat.approval.cancel")
        cancelButton.onPress = { [weak self] in self?.onCancelRequest() }
        revealButton.onPress = { [weak self] in self?.toggleReveal() }
        let menu = NSMenu()
        let cancel = NSMenuItem(title: Self.cancelTitle, action: #selector(cancelRequest), keyEquivalent: "")
        cancel.target = self
        menu.addItem(cancel)
        self.menu = menu
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: Self.cancelTitle, target: self,
                                                                   selector: #selector(accessibilityCancel))])
        for view in [surface, headerLabel, titleLabel, verbLabel, inputSurface, inputScroll, revealButton, cancelButton] as [NSView] {
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    // MARK: Pure presentation

    /// Options that must never be the default/primary (Return) action.
    static func isNeverDefault(_ option: ACPPermissionRequest.Option) -> Bool {
        option.kind == .allowAlways || isModeChangeOptionID(option.id)
    }

    /// An option that leaves plan mode (exit-plan-*), whatever its kind.
    nonisolated static func isModeChangeOptionID(_ id: String) -> Bool {
        let id = id.lowercased()
        return id.hasPrefix("exit-plan") || id.hasPrefix("exit_plan") || id.hasPrefix("exitplan")
    }

    /// Makes control, format (bidi overrides, zero-width), and line/paragraph
    /// separator characters visible as `\u{XXXX}` so the reviewed input reads
    /// exactly as it will run. Newlines and tabs are kept.
    static func escapedForReview(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar != "\n" && scalar != "\t", .format, .lineSeparator, .paragraphSeparator:
                output.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
            default:
                output.append(scalar)
            }
        }
        return String(output)
    }

    private struct ContentKey: Equatable {
        var approval: AgentChatItem.Approval
        var verb: AgentToolVerb
        var moreCount: Int
        var unredactedInput: String?
        var maskedInput: String?
        var context: Context
    }

    /// Where the request comes from, which the agent doesn't say.
    struct Context: Equatable {
        /// The folder a command would run in.
        var place: String?
        /// The pane's own agent asks, so its name adds nothing.
        var isRootAgent = false
    }

    private static var lastContent: (key: ContentKey, content: Content)?

    /// Cached for the last inputs: redacting a 64 K input on every pane
    /// layout would be heavy main-thread work.
    /// `maskedInput` replaces the shown input when the request touches a
    /// secret file (`.env`, keys): its content is masked whole, and the raw
    /// input sits behind "Reveal secrets".
    static func content(approval: AgentChatItem.Approval, verb: AgentToolVerb, moreCount: Int, unredactedInput: String?,
                        maskedInput: String? = nil, context: Context = Context()) -> Content {
        let key = ContentKey(approval: approval, verb: verb, moreCount: moreCount, unredactedInput: unredactedInput,
                             maskedInput: maskedInput, context: context)
        if let lastContent, lastContent.key == key { return lastContent.content }
        let content = makeContent(key)
        lastContent = (key, content)
        return content
    }

    /// The agent's title, unless it only repeats the call: then what the call
    /// does, as a question ("Run a command in made?").
    private static func title(_ approval: AgentChatItem.Approval, verb: AgentToolVerb, input: String?, place: String?)
        -> (text: String, isAgentTitle: Bool) {
        let given = approval.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Redact, then clip: a cut can't split a secret into a head the
        // patterns no longer match.
        let shown = String(redactInline(String(given.prefix(4_096))).prefix(512))
        let phrase = redactInline(verb.requestPhrase)
        var bare = given
        for prefix in ["$ ", "run ", "running "] where bare.lowercased().hasPrefix(prefix) { bare = String(bare.dropFirst(prefix.count)) }
        bare = bare.trimmingCharacters(in: CharacterSet(charactersIn: "`….").union(.whitespaces))
        let isToolName = AgentToolResolver.namedCategories[AgentToolResolver.normalize(given)] != nil
        let repeats = bare.isEmpty || isToolName || [phrase, verb.live, verb.settled].contains(shown)
            || (verb.glyph == .shell && input?.hasPrefix(bare) == true)
        guard repeats else { return (shown, true) }
        if verb.glyph == .shell {
            return ("Run a command" + (place.map { " in " + redactInline(String($0.prefix(80))) } ?? "") + "?", false)
        }
        return ((phrase == verb.live ? "Allow " : "") + phrase + "?", false)
    }

    private static func makeContent(_ key: ContentKey) -> Content {
        let approval = key.approval, verb = key.verb, unredactedInput = key.unredactedInput, maskedInput = key.maskedInput
        var header = key.context.isRootAgent ? "" : redactInline(String(approval.agentName.prefix(256))) + " is asking for permission"
        if key.moreCount > 0 { header += (header.isEmpty ? "" : " · ") + "\(key.moreCount) more" }
        let title = title(approval, verb: verb, input: unredactedInput ?? verb.exactInput, place: key.context.place)
        let verbText = redactInline(verb.requestPhrase)
        let full = String((unredactedInput ?? verb.exactInput ?? approval.subject ?? approval.title).prefix(redactedInputCharacters))
        let source = String(escapedForReview(full).prefix(maximumInputCharacters))
        var masked = redactOutput(escapedForReview(maskedInput.map { String($0.prefix(redactedInputCharacters)) } ?? full),
                                  maximumLines: nil)
        masked.text = String(masked.text.prefix(maximumInputCharacters))
        if maskedInput != nil { masked.redacted = true }
        // A mode-changing request (switch_mode, e.g. exiting plan mode) gets no
        // default at all, whatever its options are called.
        let modeChange = approval.kind == .switchMode
        let options = approval.options.prefix(16).enumerated().map { index, option in
            Content.Option(id: option.id, name: redactInline(String(option.name.prefix(256))),
                           isDefault: index == 0 && !modeChange && !isNeverDefault(option))
        }
        let reveals = masked.redacted && unredactedInput != nil
        return Content(
            header: header, title: title.text,
            verbLine: verb.glyph == .shell || !title.isAgentTitle || verbText.isEmpty ? nil : verbText,
            maskedInput: masked.text == title.text ? "" : masked.text,
            revealedInput: reveals ? source : nil,
            options: options,
            showsCancel: !approval.options.contains { $0.kind == .rejectOnce || $0.kind == .rejectAlways }
        )
    }

    static func buttonSize(_ title: String) -> NSSize {
        let button = AgentChatClosureButton(title: title)
        button.font = buttonFont
        return button.cellSize
    }

    struct Frames {
        var header: NSRect?
        var title: NSRect = .zero
        var verb: NSRect?
        var input: NSRect?
        /// The input sits in its own well above the buttons.
        var hasInputWell = false
        var reveal: NSRect?
        /// Agent options in order, then Cancel Request when shown.
        var buttons: [NSRect] = []
        var buttonsVertical = false
        var height: CGFloat = 0
    }

    static func frames(content: Content, width: CGFloat) -> Frames {
        let contentWidth = max(1, width - padding.width * 2)
        let sizes = (content.options.map(\.name) + (content.showsCancel ? [cancelTitle] : [])).map(buttonSize)
        let total = sizes.reduce(0) { $0 + $1.width } + buttonSpacing * CGFloat(max(0, sizes.count - 1))
        let rowHeight = sizes.map(\.height).max() ?? 0
        let inputLine = AgentChatText.lineHeight(inputFont)
        // Labels start early so their text lines up with the input's.
        let textX = padding.width - AgentChatText.fieldInset

        /// Lays the lines above the input in a column `column` wide.
        func text(_ column: CGFloat) -> (frames: Frames, bottom: CGFloat) {
            var frames = Frames()
            var y = padding.height
            let small = AgentChatText.lineHeight(headerFont)
            if !content.header.isEmpty {
                frames.header = NSRect(x: textX, y: y, width: column, height: small)
                y += small + 2
            }
            let height = AgentChatText.height(content.title, font: titleFont, width: column, maximumLines: 3)
            frames.title = NSRect(x: textX, y: y, width: column, height: height)
            y += height
            if content.verbLine != nil {
                frames.verb = NSRect(x: textX, y: y + 2, width: column, height: small)
                y += small + 2
            }
            return (frames, y)
        }

        let beside = contentWidth - total - columnGap
        if beside >= minimumTextWidth, content.revealedInput == nil,
           content.maskedInput.isEmpty || ApprovalInputMeasure.height(content.maskedInput, font: inputFont, width: beside) <= inputLine + 1 {
            var (frames, y) = text(beside)
            if !content.maskedInput.isEmpty {
                frames.input = NSRect(x: padding.width, y: y + 3, width: beside, height: inputLine)
                y += inputLine + 3
            }
            frames.height = max(y, padding.height + rowHeight) + padding.height
            // The first option is rightmost, where a default button belongs.
            var x = width - padding.width
            for size in sizes {
                frames.buttons.append(NSRect(x: x - size.width, y: (frames.height - size.height) / 2, width: size.width, height: size.height))
                x -= size.width + buttonSpacing
            }
            return frames
        }

        var (frames, y) = text(contentWidth)
        if !content.maskedInput.isEmpty {
            let textWidth = contentWidth - inputInset.width * 2
            let measured = max(ApprovalInputMeasure.height(content.maskedInput, font: inputFont, width: textWidth),
                               content.revealedInput.map { ApprovalInputMeasure.height($0, font: inputFont, width: textWidth) } ?? 0)
            let height = min(maximumInputHeight, max(inputLine, measured) + inputInset.height * 2)
            frames.input = NSRect(x: padding.width, y: y + 8, width: contentWidth, height: height)
            frames.hasInputWell = true
            y += height + 8
        }
        if content.revealedInput != nil {
            let size = AgentChatClosureButton.linkSize(revealTitle)
            frames.reveal = NSRect(x: textX, y: y + 4, width: size.width, height: size.height)
            y += size.height + 4
        }
        y += 10
        frames.buttonsVertical = total > contentWidth
        if frames.buttonsVertical {
            for size in sizes {
                frames.buttons.append(NSRect(x: padding.width, y: y, width: contentWidth, height: size.height))
                y += size.height + buttonSpacing
            }
            y -= buttonSpacing
        } else {
            var x = width - padding.width
            for size in sizes {
                frames.buttons.append(NSRect(x: x - size.width, y: y + (rowHeight - size.height) / 2, width: size.width, height: size.height))
                x -= size.width + buttonSpacing
            }
            y += rowHeight
        }
        frames.height = y + padding.height
        return frames
    }

    /// `unredactedInput` (extension, defaulted) is the raw command/arguments;
    /// when given and it contains secrets, the card offers "Reveal secrets".
    static func height(approval: AgentChatItem.Approval, verb: AgentToolVerb, width: CGFloat, moreCount: Int = 0,
                       unredactedInput: String? = nil, maskedInput: String? = nil, context: Context = Context()) -> CGFloat {
        let content = content(approval: approval, verb: verb, moreCount: moreCount, unredactedInput: unredactedInput,
                              maskedInput: maskedInput, context: context)
        return frames(content: content, width: width).height
    }

    // MARK: Configuration

    /// `moreCount` requests wait behind this one ("N more"). `onChoose`
    /// receives the option ID.
    func configure(
        approval: AgentChatItem.Approval,
        verb: AgentToolVerb,
        moreCount: Int,
        onChoose: @escaping (String) -> Void,
        onCancelRequest: @escaping () -> Void,
        unredactedInput: String? = nil,
        maskedInput: String? = nil,
        context: Context = Context()
    ) {
        let isNewRequest = requestID != approval.requestID
        requestID = approval.requestID
        self.onChoose = onChoose
        self.onCancelRequest = onCancelRequest
        let content = Self.content(approval: approval, verb: verb, moreCount: moreCount, unredactedInput: unredactedInput,
                                   maskedInput: maskedInput, context: context)
        if isNewRequest || content.revealedInput == nil { isRevealed = false }
        if isNewRequest { armedRequestID = nil }
        self.content = content
        AgentChatText.apply(headerLabel, text: content.header, font: Self.headerFont, color: .textMuted)
        AgentChatText.apply(titleLabel, text: content.title, font: Self.titleFont, color: .textPrimary, maximumLines: 3)
        AgentChatText.apply(verbLabel, text: content.verbLine ?? "", font: Self.headerFont, color: .textMuted)
        headerLabel.isHidden = content.header.isEmpty
        verbLabel.isHidden = content.verbLine == nil
        inputScroll.isHidden = content.maskedInput.isEmpty
        cancelButton.isHidden = !content.showsCancel
        updateInputText()
        revealButton.isHidden = content.revealedInput == nil
        while optionButtons.count > content.options.count { optionButtons.removeLast().removeFromSuperview() }
        while optionButtons.count < content.options.count {
            let button = AgentChatClosureButton(title: "")
            button.font = Self.buttonFont
            button.setAccessibilityIdentifier("agent-chat.approval.option")
            addSubview(button)
            optionButtons.append(button)
        }
        for (button, option) in zip(optionButtons, content.options) {
            button.title = option.name
            button.toolTip = option.name
            button.isPrimary = option.isDefault
            button.keyEquivalent = ""
            let id = option.id
            button.onPress = { [weak self] in self?.onChoose(id) }
        }
        cancelButton.keyEquivalent = ""
        setAccessibilityLabel([content.header, content.title].filter { !$0.isEmpty }.joined(separator: ": "))
        setAccessibilityHelp(content.defaultOptionID == nil ? nil
            : "Focus this request, then press Return to choose \(content.options[0].name)")
        if isNewRequest, window != nil {
            NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                .announcement: "Permission requested: " + content.title,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        needsLayout = true
    }

    private func updateInputText() {
        guard let content else { return }
        let text = isRevealed ? content.revealedInput ?? content.maskedInput : content.maskedInput
        if inputText.string != text {
            inputText.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: Self.inputFont, .foregroundColor: AgentChatPalette.color(.textPrimary),
            ]))
        }
        // Revealed secrets are for reading only: an unredacted copy belongs to
        // the Inspector's concealed-pasteboard action.
        inputText.isSelectable = !isRevealed
        if isRevealed { inputText.setSelectedRange(NSRange(location: 0, length: 0)) }
        revealButton.setLinkStyle(isRevealed ? Self.hideTitle : Self.revealTitle)
    }

    func toggleReveal() {
        guard content?.revealedInput != nil else { return }
        isRevealed.toggle()
        updateInputText()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let content else { return }
        let frames = Self.frames(content: content, width: bounds.width)
        surface.frame = bounds
        headerLabel.frame = frames.header ?? .zero
        titleLabel.frame = frames.title
        verbLabel.frame = frames.verb ?? .zero
        let input = frames.input ?? .zero
        inputSurface.isHidden = !frames.hasInputWell
        inputSurface.frame = input
        inputScroll.frame = input
        inputText.textContainerInset = frames.hasInputWell ? Self.inputInset : .zero
        inputText.textColor = AgentChatPalette.color(frames.hasInputWell ? .textPrimary : .textMuted)
        inputText.minSize = NSSize(width: 0, height: inputScroll.contentSize.height)
        inputText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        inputText.setFrameSize(NSSize(width: inputScroll.contentSize.width, height: inputText.frame.height))
        inputText.sizeToFit()
        revealButton.frame = frames.reveal ?? .zero
        for (button, frame) in zip(optionButtons + [cancelButton], frames.buttons) { button.frame = frame }
    }

    @objc private func cancelRequest() { onCancelRequest() }

    @objc private func accessibilityCancel() -> Bool {
        onCancelRequest()
        return true
    }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    /// The user focuses the card explicitly by clicking it (never automatically).
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder === self {
            armedRequestID = requestID
        } else {
            window?.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { armedRequestID = requestID }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { armedRequestID = nil }
        return resigned
    }

    /// Whether Return would answer the current request now.
    var isArmedForReturn: Bool {
        armedRequestID != nil && armedRequestID == requestID && content?.defaultOptionID != nil
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, isArmedForReturn, let id = content?.defaultOptionID {
            onChoose(id)
            return
        }
        super.keyDown(with: event)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }
}

/// A decided approval in the timeline: "Approved · <option name>",
/// "Auto-approved · <name>" (answered by the Auto-approve switch),
/// "Rejected · <name>", "Cancelled", "Withdrawn by agent", or "Stopped".
final class ApprovalRecordView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("agent-chat.approval-record")
    static let sideInset = AgentChatTimelineLayout.rowInset

    let dot = AgentStatusDotView()
    let statusLabel = AgentChatText.makeLabel()
    let titleLabel = AgentChatText.makeLabel()
    private var item: AgentChatItem?

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
        setAccessibilityIdentifier(Self.reuseIdentifier.rawValue)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        addSubview(dot)
        addSubview(statusLabel)
        addSubview(titleLabel)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    static var font: NSFont { AgentChatText.font(12, .medium) }

    /// Status text, its color, and the dot for a decision (names redacted).
    static func status(_ decision: AgentChatItem.Approval.Decision, autoApproved: Bool = false)
        -> (text: String, color: AgentChatPalette.Token, dot: AgentStatusDotView.Status) {
        switch decision {
        case .pending: ("Waiting for approval", .live, .running)
        case .chose(_, let name, let allows):
            allows ? ((autoApproved ? "Auto-approved · " : "Approved · ") + redactInline(String(name.prefix(256))), .textMuted, .done)
                : ("Rejected · " + redactInline(String(name.prefix(256))), .failure, .failed)
        case .cancelledByUser, .autoCancelled: ("Cancelled", .textMuted, .stopped)
        case .withdrawnByAgent: ("Withdrawn by agent", .textMuted, .stopped)
        case .agentStopped: ("Stopped", .textMuted, .stopped)
        }
    }

    /// `item.content` is `.approval`. `verb` is the requested step's verb;
    /// the record names what was asked ("Run git push"), never the raw
    /// command, which stays in the tooltip.
    func configure(item: AgentChatItem, actions: AgentChatRowActions, verb: AgentToolVerb? = nil) {
        self.item = item
        guard case .approval(let approval) = item.content else { return }
        let status = Self.status(approval.decision, autoApproved: approval.autoApproved)
        dot.configure(status: status.dot)
        AgentChatText.apply(statusLabel, text: status.text, font: Self.font, color: status.color)
        let title = String(redactInline(String(approval.title.prefix(4_096))).prefix(512))
        let request = verb ?? Self.verb(for: approval)
        let label = String(redactInline(request.requestPhrase).prefix(512))
        AgentChatText.apply(titleLabel, text: " · " + label, font: AgentChatText.font(12), color: .textMuted)
        titleLabel.toolTip = title
        setAccessibilityLabel("Permission: \(status.text), \(label)")
        needsLayout = true
    }

    /// The verb from the request alone (no step was reported for it).
    static func verb(for approval: AgentChatItem.Approval) -> AgentToolVerb {
        let tool = AgentChatItem.ToolCall(title: approval.title, kind: approval.kind, status: .pending, content: "")
        return verbForTool(tool, input: nil, includeExactInput: false)
    }

    static func height(item: AgentChatItem, width: CGFloat) -> CGFloat {
        max(22, AgentChatText.lineHeight(font) + 8)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        agentChatRemoveAnimations()
    }

    override func layout() {
        super.layout()
        let line = AgentChatText.lineHeight(Self.font)
        let size = AgentStatusDotView.size
        dot.frame = NSRect(x: Self.sideInset + 3, y: (bounds.height - size) / 2, width: size, height: size)
        let x = Self.sideInset + 20
        let y = (bounds.height - line) / 2
        let available = max(0, bounds.width - x - Self.sideInset)
        let statusWidth = min(available, AgentChatText.width(statusLabel.stringValue, font: Self.font))
        statusLabel.frame = NSRect(x: x, y: y, width: statusWidth, height: line)
        titleLabel.frame = NSRect(x: x + statusWidth, y: y, width: max(0, available - statusWidth), height: line)
    }
}
