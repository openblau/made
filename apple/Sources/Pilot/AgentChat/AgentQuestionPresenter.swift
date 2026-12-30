import AppKit

/// Decides where a pane's questionnaire shows and keeps the unsent answers.
/// A wide pane gets the whole form in the transcript, in place of the
/// message's choices. A narrow one docks it where the composer was, one
/// question at a time, unless the user is already writing a message. Once the
/// conversation moves on the form stays in the transcript, disabled.
@MainActor
final class AgentQuestionPresenter {
    /// Forms kept per pane; older messages go back to the agent's own text.
    static let maximumForms = 16
    /// Panes narrower than this dock the form.
    static let minimumInlineWidth: CGFloat = 520

    let dock = AgentQuestionDockView()
    /// Sends the reply; false when the session can't take it, which leaves the
    /// form open.
    var onSend: (String, AgentQuestionSet) -> Bool = { _, _ in false }
    /// The user would rather write a message than use the docked form.
    var onWrite: () -> Void = {}
    /// The docked form shows another question, so its height changed.
    var onPageChange: () -> Void = {}
    private(set) var activeKey: String?
    /// The composer stays, with the form in the transcript, until this
    /// questionnaire ends.
    private(set) var prefersComposer = false
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    /// The latest message that is no questionnaire, so it is parsed once.
    private var ordinary: AgentChatItem?

    private struct Entry {
        let item: AgentChatItem
        let form: AgentQuestionFormView
    }

    var forms: [String: AgentQuestionFormView] { entries.mapValues(\.form) }

    /// The form waiting for answers.
    var active: AgentQuestionFormView? {
        guard let activeKey, let form = entries[activeKey]?.form, form.state == .open else { return nil }
        return form
    }

    var isDocked: Bool { dock.form != nil }

    /// Follows the session. `isComposing` means the user has something in the
    /// composer, which must not disappear behind the dock.
    func update(session: AgentChatSession, isNarrow: Bool, isComposing: Bool) {
        let candidate = session.questionCandidate
        if let candidate, entries[candidate.key]?.item != candidate, ordinary != candidate {
            if let set = AgentQuestionSet(candidate) { open(set, for: candidate) } else { ordinary = candidate }
        }
        if let form = active, let activeKey, candidate?.key != activeKey,
           let position = session.transcript.items.lastIndex(where: { $0.key == activeKey }),
           session.transcript.items[position...].contains(where: { if case .user = $0.content { true } else { false } }) {
            form.finish(.answeredInComposer)
        }
        guard let form = active else { return dock.show(nil) }
        form.canSend = session.canSendAnswers
        if isComposing { prefersComposer = true }
        let docked = isNarrow && !prefersComposer
        if form.compact != docked { form.show(compact: docked) }
        dock.show(docked ? form : nil)
    }

    /// Gives the composer back; the form moves into the transcript.
    func preferComposer() { prefersComposer = true }

    private func open(_ set: AgentQuestionSet, for item: AgentChatItem) {
        let form = AgentQuestionFormView(set)
        form.onSend = { [weak self, weak form] reply in
            guard let self, onSend(reply, set) else { return }
            form?.finish(.sent)
        }
        form.onWrite = { [weak self] in self?.onWrite() }
        form.onPageChange = { [weak self] in self?.onPageChange() }
        entries[item.key]?.form.removeFromSuperview()
        entries[item.key] = Entry(item: item, form: form)
        order.removeAll { $0 == item.key }
        order.append(item.key)
        if order.count > Self.maximumForms { entries[order.removeFirst()] = nil }
        activeKey = item.key
        prefersComposer = false
    }

    /// Puts each form in place of its message: the message's introduction,
    /// then the form, unless that is docked. Forms whose message is gone go too.
    func place(in rows: [AgentTimelineRow]) -> [AgentTimelineRow] {
        guard !entries.isEmpty else { return rows }
        var placed: [AgentTimelineRow] = []
        placed.reserveCapacity(rows.count + entries.count)
        var kept: Set<String> = []
        for row in rows {
            guard case .prose(let item) = row, let entry = entries[item.key], entry.item == item else {
                placed.append(row)
                continue
            }
            kept.insert(item.key)
            let set = entry.form.draft.set
            if !set.introduction.isEmpty {
                var introduction = item
                introduction.id += "-introduction"
                introduction.content = .assistant(set.introduction)
                placed.append(.prose(introduction))
            }
            if dock.form !== entry.form { placed.append(.questions(set)) }
        }
        if kept.count < entries.count {
            if let form = dock.form, !kept.contains(form.draft.set.key) { dock.show(nil) }
            entries = entries.filter { kept.contains($0.key) }
            order.removeAll { !kept.contains($0) }
        }
        return placed
    }

    /// Rebuilds the text of every form for a new UI zoom.
    func zoomChanged() {
        for entry in entries.values { entry.form.show(compact: entry.form.compact) }
    }
}

/// The glass card that takes the composer's place in a narrow pane. Its form
/// scrolls once it would leave too little of the conversation.
@MainActor
final class AgentQuestionDockView: NSView {
    private let glass = PilotGlassView(content: PilotPanelView())
    private let scroll = NSScrollView()
    private var heightConstraint: NSLayoutConstraint?
    private(set) var form: AgentQuestionFormView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(glass)
        glass.cockpitPinToEdges(of: self)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.cockpitPinToEdges(of: self)
        let height = heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        heightConstraint = height
        isHidden = true
        setAccessibilityIdentifier("agent-chat.questions.dock")
    }

    required init?(coder: NSCoder) { nil }

    func show(_ form: AgentQuestionFormView?) {
        guard self.form !== form else { return }
        self.form = form
        form?.autoresizingMask = []
        scroll.documentView = form
        isHidden = form == nil
    }

    /// Sizes the card to its question, up to `maximum`. True when it changed.
    @discardableResult
    func fit(maximum: CGFloat, returnToTop: Bool = false) -> Bool {
        guard let form, bounds.width > 0 else { return false }
        let content = ceil(form.height(for: bounds.width))
        let height = min(content, max(120, maximum))
        form.frame = NSRect(x: 0, y: 0, width: bounds.width, height: content)
        if returnToTop { form.scroll(.zero) }
        guard let heightConstraint, abs(heightConstraint.constant - height) > 0.5 else { return false }
        heightConstraint.constant = height
        return true
    }
}
