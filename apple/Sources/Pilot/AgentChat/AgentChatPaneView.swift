import AppKit
import Observation
import UniformTypeIdentifiers

/// The agent chat pane. The registry owns the ACP process; this controller
/// owns the attached presentation: the projected timeline
/// (`AgentChatTimelineTable`), the Inspector overlay, the docked approval
/// card, the agent's questions, and the composer with Stop / Steer / Queue.
@MainActor
final class AgentChatPaneViewController: NSViewController, PilotPanePresenting, PilotPaneClosing, PilotPaneContextUpdating,
    PilotPaneInputFocusing, NSTextViewDelegate {
    let pane: Pane
    let session: AgentChatSession
    var onSelect: (() -> Void)?
    let table = AgentChatTimelineTableView()
    private(set) lazy var timeline = AgentChatTimelineTable(tableView: table)
    let inspector = AgentInspectorViewController()
    let approvalCard = ApprovalCardView()
    let stopButton = AgentChatStopButton()
    let composerChip = AgentChatComposerChip()
    let autoApproveControl = AgentChatAutoApproveControl()
    let questions = AgentQuestionPresenter()
    /// The Steer chip above the input. A compact composer has no room for
    /// Auto-approve among its controls, so the switch moves up here.
    let composerTopRow = NSStackView()
    let transcriptScroll = NSScrollView()
    private let transcriptArea = NSView()
    private(set) lazy var modelPicker = AgentModelPickerController(session: session)
    let conversationMenuButton = AgentChatConversationMenuButton()
    /// Asks before an unrestricted mode; tests replace the sheet.
    var confirmUnrestrictedMode: @MainActor (ChatAgent, ACPConfigOption.Choice) async -> Bool = { _, _ in false }
    /// Asks before Auto-approve turns on; tests replace the sheet.
    var confirmAutoApprove: @MainActor (ChatAgent) async -> Bool = { _ in false }
    private let attachmentButton = NSButton()
    private let drones = DroneStore.shared
    /// Where this conversation's work runs. Claude's commands are routed;
    /// another agent moves there with its conversation.
    private(set) lazy var runTargetButton = {
        let button = DroneRunTargetButton(
            workspace: { [weak self] in self?.pane.workspace },
            selection: { [weak self] in
                guard let self else { return .local }
                guard let target = session.remote?.target else { return session.agent.routesCommands ? pane.commandRoute : .local }
                return target.isSmart ? .smart : .drone(target.id)
            },
            droneID: { [weak self] in self?.session.remote?.target.id ?? self?.pane.runTargetDroneID },
            droneName: { [weak self] in self?.session.remote?.target.name ?? self?.pane.runTargetName },
            paneID: pane.id,
            onPick: { [weak self] in self?.run(on: $0) }
        )
        button.setAccessibilityIdentifier("agent-chat.run-target")
        button.widthAnchor.constraint(lessThanOrEqualToConstant: DroneRunTargetButton.maximumWidth).isActive = true
        return button
    }()
    private var displayedTarget: AgentChatDroneTarget?
    private let attachmentStrip = AgentChatAttachmentStrip()
    private let composerStatus = NSTextField(wrappingLabelWithString: "")
    private let composerSpinner = NSProgressIndicator()
    private let composer = AgentChatComposerTextView()
    private let composerScroll = NSScrollView()
    private let composerCard = AgentChatComposerCard()
    private let composerSpacer = NSView()
    private let sendButton = AgentChatSendButton()
    private let emptyState = NSStackView()
    private let startupSpinner = NSProgressIndicator()
    private let emptyPrompt = NSTextField(wrappingLabelWithString: "")
    private var composerHeight: NSLayoutConstraint?
    private var approvalHeight: NSLayoutConstraint?
    private let setupStack = NSStackView()
    private let failureStack = NSStackView()
    private var refreshTask: Task<Void, Never>?
    private var observationGeneration = 0
    private var rootPath: String?
    private var active = false
    private var selected = false
    private var closed = false
    private var wantsComposerFocus = false
    private var previousPhase: AgentChatSession.Phase?
    private var previousPermission: ACPPermissionRequest?
    private var previousQueuedPermissions = -1
    private var approvalWidth: CGFloat = 0
    private var lastWidth: CGFloat = 0
    private var displayedAgent: ChatAgent?
    private var conversationMenuInfo: String??
    private var compactComposer: Bool?
    private var wasNarrow = false
    private var transcriptInsets: [NSLayoutConstraint] = []
    private var composerControls: NSStackView?

    init(pane: Pane, rootPath: String?) {
        self.pane = pane
        self.rootPath = rootPath
        session = AgentChatRegistry.shared.session(for: pane.id, workingDirectory: rootPath)
        super.init(nibName: nil, bundle: nil)
        session.setWorkingDirectory(rootPath)
        installConfirmation()
    }

    /// Injecting a session keeps native UI tests independent of agent installs,
    /// authentication and the user's saved conversation.
    init(pane: Pane, session: AgentChatSession) {
        self.pane = pane
        self.session = session
        self.rootPath = session.workingDirectory
        super.init(nibName: nil, bundle: nil)
        installConfirmation()
    }

    /// Unrestricted modes need the user's yes on a sheet (Cancel is the
    /// default); a pane that is gone refuses.
    private func installConfirmation() {
        confirmUnrestrictedMode = { [weak self] agent, choice in
            await AgentUnrestrictedModeAlert.confirm(agent: agent, choice: choice, window: self?.view.window)
        }
        session.confirmUnrestrictedMode = { [weak self] agent, choice in
            guard let self, !self.closed else { return false }
            return await self.confirmUnrestrictedMode(agent, choice)
        }
        confirmAutoApprove = { [weak self] agent in
            await AgentAutoApproveAlert.confirm(agent: agent, window: self?.view.window)
        }
        session.confirmAutoApprove = { [weak self] agent in
            guard let self, !self.closed else { return false }
            return await self.confirmAutoApprove(agent)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = AgentChatBackgroundView()
        root.onStopShortcut = { [weak self] in self?.stopTurn() ?? false }
        view = root
        configureTranscript()
        configureSetup()
        configureComposer()
        let controls = makeComposerControls()
        let editor = NSStackView(views: [makeComposerTopRow(), attachmentStrip, composerScroll])
        editor.orientation = .vertical
        editor.alignment = .leading
        editor.spacing = 8
        composerChip.isHidden = true
        attachmentStrip.isHidden = true
        attachmentStrip.onRemove = { [weak self] id in self?.session.removeAttachment(id: id) }
        for child in [composerTopRow, attachmentStrip, composerScroll] as [NSView] {
            child.widthAnchor.constraint(equalTo: editor.widthAnchor).isActive = true
        }
        for child in [editor, controls] {
            child.translatesAutoresizingMaskIntoConstraints = false
            composerCard.addSubview(child)
        }
        failureStack.orientation = .horizontal
        failureStack.spacing = 8
        failureStack.isHidden = true
        approvalCard.isHidden = true
        composerStatus.font = PilotTypography.font(size: 11)
        composerStatus.isHidden = true
        configureQuestions()
        let lower = NSStackView(views: [failureStack, approvalCard, composerStatus, questions.dock, composerCard])
        lower.orientation = .vertical
        lower.alignment = .leading
        lower.spacing = 8
        for child in [transcriptArea, lower] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        for child in [failureStack, approvalCard, composerStatus, questions.dock, composerCard] as [NSView] {
            child.widthAnchor.constraint(equalTo: lower.widthAnchor).isActive = true
        }
        let inputHeight = composerScroll.heightAnchor.constraint(equalToConstant: 30)
        composerHeight = inputHeight
        let cardHeight = approvalCard.heightAnchor.constraint(equalToConstant: 0)
        approvalHeight = cardHeight
        NSLayoutConstraint.activate([
            // The Inspector covers this area, so it reaches past the composer.
            transcriptArea.leadingAnchor.constraint(equalTo: lower.leadingAnchor, constant: -AgentChatTimelineLayout.rowInset),
            transcriptArea.trailingAnchor.constraint(equalTo: lower.trailingAnchor, constant: AgentChatTimelineLayout.rowInset),
            transcriptArea.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            transcriptArea.bottomAnchor.constraint(equalTo: lower.topAnchor, constant: -8),
            lower.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            lower.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            lower.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            editor.leadingAnchor.constraint(equalTo: composerCard.leadingAnchor, constant: 12),
            editor.trailingAnchor.constraint(equalTo: composerCard.trailingAnchor, constant: -12),
            editor.topAnchor.constraint(equalTo: composerCard.topAnchor, constant: 8), inputHeight, cardHeight,
            controls.topAnchor.constraint(equalTo: editor.bottomAnchor, constant: 5),
            controls.leadingAnchor.constraint(equalTo: composerCard.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: composerCard.trailingAnchor, constant: -12),
            controls.bottomAnchor.constraint(equalTo: composerCard.bottomAnchor, constant: -8),
        ])
        configureInspector()
        NotificationCenter.default.addObserver(self, selector: #selector(zoomChanged), name: .cockpitUIZoomDidChange, object: nil)
        render()
    }

    private func makeComposerTopRow() -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        composerTopRow.setViews([composerChip, spacer], in: .leading)
        composerTopRow.orientation = .horizontal
        composerTopRow.alignment = .centerY
        composerTopRow.distribution = .fill
        composerTopRow.spacing = 8
        composerTopRow.detachesHiddenViews = true
        composerTopRow.isHidden = true
        autoApproveControl.isHidden = true
        autoApproveControl.onToggle = { [weak self] on in self?.autoApproveToggled(on) }
        return composerTopRow
    }

    private func makeComposerControls() -> NSStackView {
        attachmentButton.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)
        attachmentButton.imagePosition = .imageOnly
        attachmentButton.isBordered = false
        attachmentButton.contentTintColor = AgentChatPalette.color(.textMuted)
        attachmentButton.target = self
        attachmentButton.action = #selector(chooseAttachments)
        attachmentButton.setAccessibilityLabel("Attach photos or videos")
        attachmentButton.setAccessibilityIdentifier("agent-chat.attach")
        modelPicker.onClose = { [weak self] responder in self?.modelPickerDidClose(responderAtOpen: responder) }
        modelPicker.onChange = { [weak self] in self?.renderAndObserve() }
        refreshConversationMenu()
        // A long model name gives way before the buttons around it.
        modelPicker.trigger.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        composerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        composerSpinner.style = .spinning
        composerSpinner.controlSize = .small
        composerSpinner.isDisplayedWhenStopped = false
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        stopButton.isHidden = true
        let controls = NSStackView(views: [attachmentButton, autoApproveControl, composerSpacer, composerSpinner, conversationMenuButton,
                                           modelPicker.trigger, stopButton, sendButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8
        composerControls = controls
        for (control, size) in [(attachmentButton, NSSize(width: 24, height: 28)), (conversationMenuButton, NSSize(width: 18, height: 28)),
                                (stopButton, NSSize(width: 28, height: 28)), (sendButton, NSSize(width: 28, height: 28))] as [(NSView, NSSize)] {
            control.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            control.heightAnchor.constraint(equalToConstant: size.height).isActive = true
        }
        return controls
    }

    private func configureTranscript() {
        timeline.actions = rowActions()
        timeline.now = { [weak self] in self?.session.now() ?? Date() }
        timeline.onStateChange = { [weak self] in self?.scheduleRefresh() }
        timeline.onSelect = { [weak self] in self?.onSelect?() }
        // Read live: a stored transcript snapshot would force a full copy on
        // the session's next mutation.
        timeline.stepInput = { [weak self] in self?.session.transcript.stepDetails[$0]?.rawInput?.value }
        timeline.approvalVerb = { [weak self] approval in
            self.flatMap { AgentChatPaneContent.recordVerb(for: approval, in: $0.session.transcript) }
        }
        timeline.observeScrolling(transcriptScroll)
        table.onKey = { [weak self] key in self?.handleTableKey(key) ?? false }
        transcriptScroll.documentView = table
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        transcriptScroll.drawsBackground = false
        // An overlay scroller floats in the rows' trailing inset instead of
        // narrowing the table, so the trailing edge matches the composer even
        // with "Show scroll bars: Always". AppKit resets the style when that
        // preference changes, so reapply it.
        transcriptScroll.scrollerStyle = .overlay
        NotificationCenter.default.addObserver(self, selector: #selector(preferredScrollerStyleChanged),
                                               name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false
        transcriptArea.addSubview(transcriptScroll)
        let leading = transcriptScroll.leadingAnchor.constraint(equalTo: transcriptArea.leadingAnchor)
        let trailing = transcriptArea.trailingAnchor.constraint(equalTo: transcriptScroll.trailingAnchor)
        transcriptInsets = [leading, trailing]
        NSLayoutConstraint.activate([
            leading, trailing,
            transcriptScroll.topAnchor.constraint(equalTo: transcriptArea.topAnchor),
            transcriptScroll.bottomAnchor.constraint(equalTo: transcriptArea.bottomAnchor),
        ])
    }

    @objc private func preferredScrollerStyleChanged() {
        DispatchQueue.main.async { [weak self] in self?.transcriptScroll.scrollerStyle = .overlay }
    }

    /// Row callbacks shared by the timeline and the Inspector's nested card.
    private func rowActions() -> AgentChatRowActions {
        var actions = AgentChatRowActions()
        actions.openInspector = { [weak self] subject, tab in self?.openInspector(subject, tab: tab) }
        actions.copyText = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        actions.askToRetry = { [weak self] key in self?.session.prefillAskToRetry(stepKey: key); self?.focusComposer() }
        actions.askToContinue = { [weak self] child in self?.session.prefillAskToContinue(childSessionID: child); self?.focusComposer() }
        actions.sendAgain = { [weak self] in self?.session.sendAgain() }
        actions.removeQueued = { [weak self] in self?.session.clearQueuedPrompt() }
        return actions
    }

    private func configureInspector() {
        addChild(inspector)
        inspector.mount(in: transcriptArea)
        var actions = rowActions()
        actions.toggleExpanded = { _ in }
        inspector.actions = actions
        let session = session
        inspector.runTraceSource = { (session.transcript, session.agent.displayName) }
        inspector.now = { session.now() }
        inspector.onClose = { [weak self] in self?.view.needsLayout = true }
    }

    private func configureSetup() {
        startupSpinner.style = .spinning
        startupSpinner.isDisplayedWhenStopped = false
        startupSpinner.setAccessibilityIdentifier("agent-chat.starting")
        emptyPrompt.font = PilotTypography.font(size: 17, weight: .medium)
        emptyPrompt.alignment = .center
        emptyState.addArrangedSubview(startupSpinner)
        emptyState.addArrangedSubview(emptyPrompt)
        for child in [emptyState, setupStack] {
            child.orientation = .vertical
            child.alignment = .centerX
            child.spacing = 12
            child.isHidden = true
            child.translatesAutoresizingMaskIntoConstraints = false
            transcriptArea.addSubview(child)
            NSLayoutConstraint.activate([
                child.centerXAnchor.constraint(equalTo: transcriptArea.centerXAnchor),
                child.centerYAnchor.constraint(equalTo: transcriptArea.centerYAnchor),
                child.leadingAnchor.constraint(greaterThanOrEqualTo: transcriptArea.leadingAnchor, constant: 24),
                child.trailingAnchor.constraint(lessThanOrEqualTo: transcriptArea.trailingAnchor, constant: -24),
            ])
        }
    }

    private func configureComposer() {
        composer.onPasteMedia = { [weak self] pasteboard in self?.attach(from: pasteboard) ?? false }
        composerCard.onPasteMedia = { [weak self] pasteboard in self?.attach(from: pasteboard) ?? false }
        composer.delegate = self
        composer.font = PilotTypography.font(size: 14)
        composer.textColor = AgentChatPalette.color(.textPrimary)
        composer.insertionPointColor = AgentChatPalette.color(.live)
        composer.isRichText = false
        composer.allowsUndo = true
        composer.textContainerInset = NSSize(width: 0, height: 6)
        composer.drawsBackground = false
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.textContainer?.widthTracksTextView = true
        composer.autoresizingMask = [.width]
        composer.setAccessibilityLabel("Message to agent")
        composer.setAccessibilityIdentifier("agent-chat.composer")
        composer.onSubmit = { [weak self] in self?.sendDraft() }
        composer.onCancel = { [weak self] in self?.handleEscape(fromComposer: true) ?? false }
        composer.onStop = { [weak self] in self?.stopTurn() ?? false }
        composer.onBacktab = { [weak self] in self?.focusTranscript() ?? false }
        composer.onFocus = { [weak self] in self?.onSelect?() }
        composerScroll.documentView = composer
        composerScroll.hasVerticalScroller = true
        composerScroll.autohidesScrollers = true
        composerScroll.scrollerStyle = .overlay
        composerScroll.drawsBackground = false
        composerScroll.borderType = .noBorder
        sendButton.target = self
        sendButton.action = #selector(sendClicked)
        sendButton.setAccessibilityIdentifier("agent-chat.send")
    }

    private func configureQuestions() {
        questions.onSend = { [weak self] reply, set in
            guard let self else { return false }
            onSelect?()
            let returnsFocus = questions.isDocked || questions.active?.hasFocus == true
            guard session.sendAnswers(reply, for: set) else { return false }
            // The next render hands the focus of the finished form to the composer.
            if returnsFocus, let window = view.window {
                window.makeFirstResponder(nil)
                wantsComposerFocus = true
            }
            Task { [weak self] in
                self?.renderAndObserve()
                self?.timeline.scrollToEnd()
            }
            return true
        }
        questions.onWrite = { [weak self] in self?.focusComposer() }
        questions.onPageChange = { [weak self] in self?.fitQuestionDock(returnToTop: true) }
    }

    private func attach(from pasteboard: NSPasteboard) -> Bool {
        let inputs = AgentChatMediaPasteboard.inputs(pasteboard)
        guard !inputs.isEmpty else { return false }
        onSelect?()
        session.addAttachments(inputs)
        renderAndObserve()
        return true
    }

    @objc private func chooseAttachments() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Attach Photos or Videos"
        panel.prompt = "Attach"
        panel.allowedContentTypes = [.image, .movie]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            session.addAttachments(panel.urls.map(AgentChatAttachmentInput.file))
            renderAndObserve()
        }
    }

    // MARK: Model picker and Conversation menu

    private func refreshConversationMenu() {
        let info = AgentChatFormat.contextSummary(session.context, usage: session.lastTurnUsage)
        guard conversationMenuInfo != .some(info) else { return }
        conversationMenuInfo = .some(info)
        conversationMenuButton.menu = AgentChatAgentMenu.conversationMenu(
            info: info, target: self, actions: .init(newConversation: #selector(newConversation), restart: #selector(restart))
        )
    }

    /// The popover gives focus back to the composer unless a click outside
    /// it moved focus out of this pane (to a toolbar field or another pane).
    private func modelPickerDidClose(responderAtOpen: NSResponder?) {
        restoreComposerFocusAfterPicker(responderAtOpen: responderAtOpen)
        // When the parent window becomes key again after the popover closes,
        // AppKit can move first responder to the window's first key view (the
        // transcript table) after this callback. Re-check once on the next turn.
        DispatchQueue.main.async { [weak self] in
            self?.restoreComposerFocusAfterPicker(responderAtOpen: responderAtOpen)
        }
    }

    /// Focus returns to the composer unless the user moved it out of the pane.
    private func restoreComposerFocusAfterPicker(responderAtOpen: NSResponder?) {
        guard let window = view.window, modelPicker.isShown == false else { return }
        let responder = window.firstResponder
        guard responder !== composer else { return }
        if responder == nil || responder === window || responder === responderAtOpen
            || (responder as? NSView)?.isDescendant(of: view) == true {
            focusComposer()
        }
    }

    // MARK: Presentation lifecycle

    func updateContext(rootPath: String?) {
        self.rootPath = rootPath
        session.setWorkingDirectory(rootPath)
    }

    func focusPaneInput() {
        guard active, selected, !closed, isViewLoaded, let window = view.window else { return }
        // Docked questions stand in for the composer. Focusing the transcript
        // keeps a stray Return from answering them.
        guard !questions.isDocked else {
            wantsComposerFocus = false
            if !focusTranscript() { window.makeFirstResponder(nil) }
            return
        }
        wantsComposerFocus = !composer.isEditable
        if wantsComposerFocus || !window.makeFirstResponder(composer) { window.makeFirstResponder(nil) }
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        guard !closed else { return }
        let wasActive = active
        let becameSelected = !selected && isSelected
        active = isActive
        selected = isSelected
        if !active || !selected { wantsComposerFocus = false }
        if active {
            _ = view
            session.setWorkingDirectory(rootPath)
            session.startIfNeeded()
            timeline.isPaused = false
            if !wasActive { renderAndObserve() }
            if becameSelected { focusPaneInput() }
        } else if wasActive {
            observationGeneration += 1
            refreshTask?.cancel()
            refreshTask = nil
            timeline.isPaused = true
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if active, selected { focusPaneInput() }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // The conversation lines up with the text in the composer. A narrow
        // pane needs the width more, so it only clears the card's corners.
        let inset: CGFloat = isNarrow ? AgentChatTimelineLayout.rowInset : AgentChatTimelineLayout.rowInset * 2
        for constraint in transcriptInsets where constraint.constant != inset { constraint.constant = inset }
        updateComposerLayout()
        if questions.active != nil, isNarrow != wasNarrow { scheduleRefresh() }
        fitQuestionDock()
        if !approvalCard.isHidden, abs(approvalCard.bounds.width - approvalWidth) > 1 { renderApproval(force: true) }
        let width = table.bounds.width
        guard abs(width - lastWidth) > 1 else { return }
        lastWidth = width
        timeline.widthChanged()
    }

    private func updateComposerLayout() {
        let scale = CGFloat(PilotUIZoomController.shared.factor)
        // Keep the provider and send action usable in narrow split panes.
        let compact = composerCard.bounds.width < 240 * scale
        composerSpacer.isHidden = compact
        autoApproveControl.update(compact: !compact && composerCard.bounds.width < 420 * scale)
        composerSpinner.isHidden = compact || !showsComposerProgress
        if compactComposer != compact {
            compactComposer = compact
            composerControls?.spacing = compact ? 4 : 8
            if compact {
                composerTopRow.addArrangedSubview(autoApproveControl)
            } else {
                composerControls?.insertArrangedSubview(autoApproveControl, at: 1)
            }
            updateComposerTopRow()
            modelPicker.refresh(compact: compact)
        }
        guard composerScroll.contentSize.width > 0, let layout = composer.layoutManager,
              let container = composer.textContainer else { return }
        layout.ensureLayout(for: container)
        let textHeight = layout.usedRect(for: container).height + composer.textContainerInset.height * 2
        // Long drafts scroll once they occupy about a third of the pane.
        let minimum = 30 * scale
        let maximum = max(minimum, min(180 * scale, view.bounds.height * 0.3))
        let height = min(maximum, max(minimum, ceil(textHeight)))
        if let composerHeight, abs(composerHeight.constant - height) > 0.5 {
            composerHeight.constant = height
        }
    }

    private func renderAndObserve() {
        guard active, !closed else { return }
        refreshTask?.cancel()
        refreshTask = nil
        observationGeneration += 1
        let generation = observationGeneration
        withObservationTracking {
            render()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationGeneration == generation, self.active, !self.closed else { return }
                self.scheduleRefresh()
            }
        }
    }

    private func scheduleRefresh() {
        guard refreshTask == nil, active, !closed else { return }
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            refreshTask = nil
            renderAndObserve()
        }
    }

    private func render() {
        let changingAgent = displayedAgent != nil && displayedAgent != session.agent
        displayedAgent = session.agent
        defer { if changingAgent { PilotMotion.reveal(view) } }
        refreshConversationMenu()
        modelPicker.refresh()
        attachmentStrip.update(session.attachments)
        attachmentStrip.isHidden = session.attachments.isEmpty
        let starting = session.phase == .starting ? "Starting \(session.agent.displayName)…" : nil
        let restartStatus = session.transcript.items.isEmpty ? nil : starting
        let status = session.composerError ?? (session.isImportingAttachments ? "Adding attachments…"
            : session.isPreparingPrompt ? "Preparing attachments…" : session.isChangingModel ? "Changing model…"
            : remoteStatus ?? restartStatus ?? "")
        if displayedTarget != session.remote?.target {
            displayedTarget = session.remote?.target
            runTargetButton.refresh()
        }
        composerStatus.stringValue = status
        composerStatus.textColor = AgentChatPalette.color(session.composerError == nil ? .textMuted : .failure)
        composerStatus.isHidden = status.isEmpty
        if showsComposerProgress { composerSpinner.startAnimation(nil) } else { composerSpinner.stopAnimation(nil) }
        composerSpinner.toolTip = restartStatus ?? "Working…"
        composer.isEditable = (session.phase == .ready || session.phase == .prompting) && !session.isPreparingPrompt
        renderQuestions()
        if composer.isEditable, !questions.isDocked, wantsComposerFocus, let window = view.window {
            wantsComposerFocus = false
            // A startup focus request may finish after the user focuses a
            // toolbar field. Only reclaim the neutral responder we left.
            if active, selected,
               window.firstResponder == nil || window.firstResponder === window || window.firstResponder === window.contentView {
                window.makeFirstResponder(composer)
            }
        }
        composer.setAccessibilityLabel("Message \(session.agent.displayName)")
        if composer.string != session.draft, !composer.hasMarkedText() {
            composer.string = session.draft
        }
        updateRunControls()
        updateEmptyState(starting: starting)
        updateComposerLayout()
        renderPhase()
        renderApproval(force: false)
        renderTimeline()
    }

    private var isNarrow: Bool {
        view.bounds.width > 0 && view.bounds.width < AgentQuestionPresenter.minimumInlineWidth * CGFloat(PilotUIZoomController.shared.factor)
    }

    /// Swaps the composer for the docked questions, or back.
    private func renderQuestions() {
        wasNarrow = isNarrow
        let wasDocked = questions.isDocked
        let follow = timeline.followsOutput
        // A draft, an attachment or an open model menu belongs to the composer.
        questions.update(session: session, isNarrow: isNarrow,
                         isComposing: !session.draft.isEmpty || !session.attachments.isEmpty || session.isImportingAttachments
                             || composer.hasMarkedText() || modelPicker.isShown)
        composerCard.isHidden = questions.isDocked
        if questions.isDocked, let window = view.window, let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: composerCard), !focusTranscript() { window.makeFirstResponder(nil) }
        guard wasDocked != questions.isDocked else { return }
        fitQuestionDock(returnToTop: true)
        // The transcript's viewport changed height under a reader at its end.
        if follow { DispatchQueue.main.async { [weak self] in self?.settleTranscriptEnd() } }
    }

    private func settleTranscriptEnd() {
        guard !closed, questions.isDocked || questions.active == nil else { return }
        view.layoutSubtreeIfNeeded()
        timeline.scrollToEnd()
    }

    /// At most two thirds of the pane, so some of the conversation stays.
    private func fitQuestionDock(returnToTop: Bool = false) {
        questions.dock.fit(maximum: view.bounds.height * 0.66, returnToTop: returnToTop)
    }

    /// Keep progress out of the conversation. As soon as replay supplies
    /// history, move the status to the composer so the messages stay readable.
    private var showsComposerProgress: Bool {
        session.isTurnRunning || (session.phase == .starting && !session.transcript.items.isEmpty)
    }

    private func updateEmptyState(starting: String?) {
        emptyState.isHidden = !session.transcript.items.isEmpty || (starting == nil && session.phase != .ready)
        startupSpinner.isHidden = emptyState.isHidden || starting == nil
        if let starting, !emptyState.isHidden {
            startupSpinner.setAccessibilityLabel(starting)
            startupSpinner.startAnimation(nil)
            emptyPrompt.stringValue = starting
            emptyPrompt.textColor = AgentChatPalette.color(.textPrimary)
        } else {
            startupSpinner.stopAnimation(nil)
            guard !emptyState.isHidden else { return }
            let directory = session.workingDirectory.map { ($0 as NSString).lastPathComponent } ?? "this workspace"
            emptyPrompt.stringValue = "Ask \(session.agent.displayName) about \(directory)"
            emptyPrompt.textColor = AgentChatPalette.color(.textMuted)
        }
    }

    /// A Drone keeps a turn going while its connection is down.
    private var remoteStatus: String? {
        guard let target = session.remote?.target else { return nil }
        if session.phase.isRunning, drones.states[target.id]?.isConnected != true { return "Reconnecting to \(target.name)…" }
        return session.remoteActivity
    }

    private func updateComposerTopRow() {
        composerTopRow.isHidden = composerChip.isHidden && (compactComposer != true || autoApproveControl.isHidden)
    }

    /// Stop, Steer / Queue, the composer chip, placeholders, and attachments.
    private func updateRunControls() {
        let turnRunning = session.isTurnRunning
        stopButton.isHidden = !(turnRunning || session.hasBackgroundAgents)
        stopButton.update(turnRunning: turnRunning)
        let hasDraft = !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !session.attachments.isEmpty
        let mode: AgentChatSendButton.Mode = !turnRunning ? .send : session.canSteer ? .steer : .queue
        let enabled = turnRunning
            ? hasDraft && session.pendingSteer == nil && !session.isImportingAttachments && !session.isPreparingPrompt
            : session.canSend
        sendButton.update(mode: mode, enabled: enabled)
        composer.placeholder = questions.active != nil ? "Or answer in your own words" : !turnRunning ? "Ask anything"
            : session.canSteer ? "Steer the current run…" : "Queue a message for after this turn…"
        composerChip.isHidden = !(turnRunning && session.canSteer)
        if !composerChip.isHidden {
            let detail: String? = session.pendingSteer.map { text in
                if !text.isEmpty { return redactInline(String(text.prefix(512))) }
                let count = session.pendingSteerAttachments.count
                return count == 1 ? "1 attachment" : "\(count) attachments"
            }
            composerChip.update(text: "Steering current run", detail: detail)
        }
        autoApproveControl.isHidden = !session.canAutoApprove
        autoApproveControl.update(on: session.isAutoApproveEnabled || session.isConfirmingAutoApprove)
        updateComposerTopRow()
        attachmentButton.isEnabled = !session.isImportingAttachments && !session.isPreparingPrompt
        attachmentButton.toolTip = "Attach photos or videos"
    }

    private func renderTimeline() {
        let transcript = session.transcript
        let now = session.now()
        let repository = session.workingDirectory.map { ($0 as NSString).lastPathComponent }
        func project() -> [AgentTimelineRow] {
            AgentTimeline.project(
                items: transcript.items, isTurnRunning: session.isTurnRunning, acknowledgedSettles: timeline.acknowledgedSettles,
                now: now, isReplaying: transcript.isReplaying, stepInput: { transcript.stepDetails[$0]?.rawInput?.value },
                childStats: { transcript.stepStats(of: $0) }, repositoryName: repository
            )
        }
        var rows = project()
        if timeline.acknowledgeSettles(in: rows) { rows = project() }
        rows = questions.place(in: rows)
        composerCard.isHidden = questions.isDocked
        timeline.questionForms = questions.forms
        timeline.remeasureQuestions()
        timeline.streamingKey = session.isTurnRunning ? AgentChatTimelineTable.streamingProseKey(in: rows) : nil
        timeline.sendAgainNoticeKey = session.canSendAgain ? session.sendAgainNoticeKey : nil
        // A steer shows as a pending bubble until the agent answers, then as
        // the delivered user message marked "Sent to running turn" (§1.3).
        var captions: [String: String] = [:]
        for key in session.steeredItemKeys { captions[key] = "Sent to running turn" }
        if let pending = session.pendingSteer {
            var hasher = Hasher()
            hasher.combine(pending)
            for attachment in session.pendingSteerAttachments { hasher.combine(attachment.id) }
            var item = AgentChatItem(id: Self.pendingSteerID, content: .user(pending), revision: hasher.finalize())
            item.attachments = session.pendingSteerAttachments
            rows.append(.user(item))
            captions[item.key] = "Sending to running turn…"
        }
        // A queued prompt waits at the end of the conversation.
        var queuedKey: String?
        if let queued = session.queuedPrompt {
            var hasher = Hasher()
            hasher.combine(queued)
            for attachment in session.queuedAttachments { hasher.combine(attachment.id) }
            var item = AgentChatItem(id: Self.queuedPromptID, content: .user(queued), revision: hasher.finalize())
            item.attachments = session.queuedAttachments
            rows.append(.user(item))
            captions[item.key] = "Queued for after this turn"
            queuedKey = item.key
        }
        timeline.userCaptions = captions
        timeline.queuedKey = queuedKey
        var groupWasShown = false
        if case .group(let id)? = inspector.subject { groupWasShown = timeline.rows.contains { $0.id == id } }
        timeline.applyRows(rows, now: now)
        guard inspector.isPresented, let subject = inspector.subject else { return }
        if case .group(let id) = subject, groupWasShown, !rows.contains(where: { $0.id == id }) {
            // A head trim re-keys a group whose first member was dropped; a
            // group that is gone entirely closes the drawer instead of blanking it.
            guard let renamed = timeline.renamedGroups[id] else { return inspector.dismiss() }
            inspector.present(AgentChatPaneContent.content(for: .group(id: renamed), session: session, rows: rows, now: now), tab: nil)
            return
        }
        inspector.update(AgentChatPaneContent.content(for: subject, session: session, rows: rows, now: now))
    }

    static let pendingSteerID = "pending-steer"
    static let queuedPromptID = "queued-prompt"

    private func renderPhase() {
        guard previousPhase != session.phase else { return }
        previousPhase = session.phase
        for stack in [setupStack, failureStack] {
            for child in stack.arrangedSubviews { stack.removeArrangedSubview(child); child.removeFromSuperview() }
        }
        setupStack.isHidden = true
        transcriptScroll.isHidden = false
        failureStack.isHidden = true
        switch session.phase {
        case .needsSetup(let issue):
            setupStack.isHidden = false
            transcriptScroll.isHidden = true
            setupStack.addArrangedSubview(label(issue.message, size: 13))
            if let command = issue.command {
                setupStack.addArrangedSubview(label(command, size: 12, monospaced: true))
                setupStack.addArrangedSubview(AgentChatActionButton(title: "Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                })
            }
            if issue != .noWorkingDirectory {
                setupStack.addArrangedSubview(AgentChatActionButton(title: "Try Again") { [weak self] in self?.session.restart() })
            }
        case .failed(let message):
            failureStack.isHidden = false
            let error = label(redactInline(message), size: 12)
            error.textColor = AgentChatPalette.color(.failure)
            failureStack.addArrangedSubview(error)
            failureStack.addArrangedSubview(AgentChatActionButton(title: "Restart") { [weak self] in self?.session.restart() })
        default: break
        }
    }

    /// The head of the permission queue, docked above the composer. It never
    /// takes focus by itself; decided records render in the timeline.
    private func renderApproval(force: Bool) {
        let request = session.pendingPermission
        let queued = session.permissionQueue.count
        guard force || previousPermission != request || previousQueuedPermissions != queued else { return }
        previousPermission = request
        previousQueuedPermissions = queued
        guard let request else {
            // A hidden card must not keep keyboard focus: hand it to the composer.
            if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: approvalCard) {
                if !focusComposer() { window.makeFirstResponder(nil) }
            }
            approvalCard.isHidden = true
            approvalHeight?.constant = 0
            return
        }
        // Only an arriving card fades in; a queued successor or a re-layout
        // (`force`) swaps in place, and leaving stays instant (keyboard answers).
        let arriving = approvalCard.isHidden
        let model = AgentChatPaneContent.approval(for: request, session: session)
        let context = ApprovalCardView.Context(place: session.workingDirectory.map { ($0 as NSString).lastPathComponent },
                                               isRootAgent: request.sessionID == session.rootSessionID)
        approvalCard.configure(
            approval: model.approval, verb: model.verb, moreCount: max(0, queued - 1),
            onChoose: { [weak self] option in self?.session.answerPermission(request, optionID: option) },
            onCancelRequest: { [weak self] in self?.session.dismissPermission(request) },
            unredactedInput: model.unredactedInput, maskedInput: model.maskedInput, context: context
        )
        let width = max(1, approvalCard.superview?.bounds.width ?? view.bounds.width - 24)
        approvalWidth = width
        approvalHeight?.constant = ApprovalCardView.height(approval: model.approval, verb: model.verb, width: width,
                                                           moreCount: max(0, queued - 1), unredactedInput: model.unredactedInput,
                                                           maskedInput: model.maskedInput, context: context)
        approvalCard.isHidden = false
        if arriving { PilotMotion.reveal(approvalCard) }
    }

    // MARK: Inspector and keyboard

    func openInspector(_ subject: AgentInspectorSubject, tab: AgentInspectorTab?) {
        onSelect?()
        inspector.present(AgentChatPaneContent.content(for: subject, session: session, rows: timeline.rows, now: session.now()), tab: tab)
    }

    private func handleTableKey(_ key: AgentChatTimelineKey) -> Bool {
        switch key {
        case .next: return timeline.cursor.move(by: 1)
        case .previous: return timeline.cursor.move(by: -1)
        case .open:
            guard let subject = timeline.cursor.subject() else { return false }
            openInspector(subject, tab: nil)
            return true
        case .focusComposer: return focusComposer()
        case .escape: return handleEscape(fromComposer: false)
        case .stop: return stopTurn()
        }
    }

    /// Esc: close the Inspector; else, from an empty composer during a run,
    /// cancel the turn; else nothing.
    func handleEscape(fromComposer: Bool) -> Bool {
        if inspector.isPresented {
            inspector.dismiss()
            return true
        }
        guard fromComposer, session.isTurnRunning, composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        session.cancelTurn()
        renderAndObserve()
        return true
    }

    @discardableResult
    func stopTurn() -> Bool {
        guard session.isTurnRunning else { return false }
        session.cancelTurn()
        renderAndObserve()
        return true
    }

    @discardableResult
    func focusComposer() -> Bool {
        guard let window = view.window, composer.isEditable else { return false }
        if questions.isDocked {
            questions.preferComposer()
            renderAndObserve()
        }
        return window.makeFirstResponder(composer)
    }

    @discardableResult
    func focusTranscript() -> Bool {
        guard let window = view.window, !transcriptScroll.isHidden, table.numberOfRows > 0 else { return false }
        return window.makeFirstResponder(table)
    }

    // MARK: Composer actions

    func textDidChange(_ notification: Notification) {
        guard notification.object as AnyObject? === composer else { return }
        session.draft = composer.string
        updateRunControls()
        updateComposerLayout()
        composer.needsDisplay = true
    }

    /// Return and the send button: send when idle; while a turn runs, steer
    /// where the agent supports it, otherwise queue for the next turn.
    private func sendDraft() {
        session.draft = composer.string
        if session.isTurnRunning {
            guard !session.isImportingAttachments, !session.isPreparingPrompt else { return }
            let text = session.draft
            let media = session.attachments
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !media.isEmpty else { return }
            if session.canSteer {
                session.steer(text, attachments: media)
            } else {
                session.queueForNextTurn(text, attachments: media)
            }
        } else {
            guard session.phase == .ready else { return }
            session.send()
        }
        renderAndObserve()
    }

    /// Shown in the window toolbar while this pane is selected, where a
    /// terminal shows the same menu. The button outlives each toolbar view.
    func makeToolbarView() -> NSView {
        let toolbar = PilotToolbarGroups()
        toolbar.setGroups([[runTargetButton]])
        return toolbar
    }

    /// Sends the agent's commands to `choice`, or moves the whole agent there
    /// when it cannot leave its commands to another Mac.
    private func run(on choice: TerminalRunTarget) {
        onSelect?()
        let id: UUID
        switch choice {
        case .local:
            if session.remote != nil { session.move(to: nil) }
            DroneRunTargets.apply(nil, paneID: pane.id)
            return renderAndObserve()
        case .smart:
            guard let pick = drones.smartCandidate(for: pane.workspace) else { return }
            id = pick.id
        case .drone(let chosen):
            id = chosen
        }
        if session.agent.routesCommands {
            guard let record = drones.records.first(where: { $0.id == id }) else { return }
            if session.remote != nil { session.move(to: nil) }
            TerminalRunTargetStore.setSmart(choice == .smart, paneID: pane.id)
            DroneRunTargets.apply((id, record.name), paneID: pane.id)
            if let folder = pane.workspace?.effectiveRootPath { DroneRunTargets.copyProject(folder, to: (id, record.name)) }
            DroneUsageHistory.record(droneID: id, project: pane.workspace?.effectiveRootPath)
        } else if let run = session.remote as? AgentChatDroneRun, run.target.id == id {
            run.setSmart(choice == .smart)
            session.saveRemote()
        } else if let record = drones.records.first(where: { $0.id == id }) {
            let target = AgentChatDroneTarget(id: id, name: record.name, isSmart: choice == .smart)
            session.move(to: AgentChatDroneRun(paneID: pane.id, target: target, store: drones))
            DroneUsageHistory.record(droneID: id, project: pane.workspace?.effectiveRootPath)
        }
        runTargetButton.refresh()
        renderAndObserve()
    }

    /// On asks first (Cancel reverts the switch); off applies at once.
    private func autoApproveToggled(_ on: Bool) {
        onSelect?()
        guard on else {
            session.disableAutoApprove()
            updateRunControls()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await session.enableAutoApprove()
            updateRunControls()
        }
    }

    @objc private func sendClicked() { sendDraft() }
    @objc private func stopClicked() { stopTurn() }

    @objc private func newConversation() { session.startNewConversation() }
    @objc private func restart() { session.restart() }

    @objc private func zoomChanged() {
        composer.font = PilotTypography.font(size: 14)
        emptyPrompt.font = PilotTypography.font(size: 17, weight: .medium)
        autoApproveControl.updateFont()
        questions.zoomChanged()
        modelPicker.zoomChanged()
        previousPhase = nil
        renderPhase()
        updateRunControls()
        renderApproval(force: true)
        timeline.reloadAll()
        updateComposerLayout()
        fitQuestionDock()
    }

    func closePane() {
        guard !closed else { return }
        closed = true
        active = false
        observationGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        timeline.stop()
        modelPicker.close()
        // No pane shows the switch any more, so nothing may approve unseen.
        session.disableAutoApprove()
        NotificationCenter.default.removeObserver(self)
        // Pane deletion already removes the registry session. Releasing a view
        // during application teardown must not erase its saved ACP session ID.
    }

    isolated deinit { closePane() }

    private func label(_ text: String, size: CGFloat, monospaced: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = PilotTypography.font(size: size, monospaced: monospaced)
        field.isSelectable = true
        return field
    }
}
