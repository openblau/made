import AppKit

/// The existing Drone transcript/command interface, hosted directly by AppKit.
/// Remote execution stays owned by the pane's terminal session provider.
@MainActor
final class DroneTerminalViewController: NSViewController, PilotPanePresenting, PilotPaneClosing, NSTextFieldDelegate {
    let pane: Pane
    var onSelect: (() -> Void)?
    private let statusLabel = NSTextField(labelWithString: "Connecting…")
    private let nameLabel = NSTextField(labelWithString: "")
    private let output = NSTextView()
    private let input = NSTextField(string: "")
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let retryButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let scroll = NSScrollView()
    private let presentation: DroneTerminalPresentation
    private var active = false
    private var closed = false
    private var generation = 0
    private var lastDimensions: DroneResizeBody?
    private let resizeCoordinator = DroneTerminalResizeCoordinator()
    private var renderedContents = ""
    private var outputAttributes: [NSAttributedString.Key: Any] = [
        .font: PilotTypography.font(size: 13, monospaced: true),
        .foregroundColor: NSColor.labelColor,
    ]
    private var lastRenderInstant: ContinuousClock.Instant?
    private var coalescedRenderTask: Task<Void, Never>?
    private static let renderCoalesceInterval: Duration = .milliseconds(16)

    init(pane: Pane, provider: TerminalSessionProvider = .shared) {
        self.pane = pane
        presentation = DroneTerminalPresentation(pane: pane, provider: provider)
        super.init(nibName: nil, bundle: nil)
        presentation.onUpdate = { [weak self] in self?.refreshPresentation() }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = NSView()
        view = container
        nameLabel.stringValue = pane.terminalDestination.droneName ?? "Drone"
        nameLabel.font = PilotTypography.font(size: 12, weight: .semibold)
        statusLabel.font = PilotTypography.font(size: 11)
        statusLabel.textColor = .secondaryLabelColor
        let spacer = NSView()
        let header = NSStackView(views: [nameLabel, spacer, statusLabel, retryButton])
        header.orientation = .horizontal
        header.spacing = 8
        retryButton.target = self
        retryButton.action = #selector(reconnect)
        retryButton.isHidden = true
        output.isEditable = false
        output.isSelectable = true
        output.font = PilotTypography.font(size: 13, monospaced: true)
        output.drawsBackground = false
        output.textColor = .labelColor
        output.textContainerInset = NSSize(width: 12, height: 12)
        output.autoresizingMask = [.width]
        output.isVerticallyResizable = true
        output.isHorizontallyResizable = false
        output.textContainer?.widthTracksTextView = true
        output.setAccessibilityLabel("Remote terminal output")
        scroll.documentView = output
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        retryButton.applyPilotGlassStyle()
        sendButton.applyPilotGlassStyle()
        input.placeholderString = "Remote command"
        input.isBezeled = false
        input.isBordered = false
        input.drawsBackground = false
        input.font = PilotTypography.font(size: 13, monospaced: true)
        input.delegate = self
        input.target = self
        input.action = #selector(send)
        input.setAccessibilityIdentifier("terminal.remote-command")
        sendButton.target = self
        sendButton.action = #selector(send)
        sendButton.setAccessibilityLabel("Send Remote Command")
        let field = PilotGlassView(content: PilotPanelView(), cornerRadius: 18)
        field.addSubview(input)
        input.cockpitPinToEdges(of: field, insets: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))
        let commands = NSStackView(views: [field, sendButton])
        commands.orientation = .horizontal
        commands.distribution = .fill
        commands.spacing = 8
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        for child in [header, scroll, commands] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: commands.topAnchor, constant: -8),
            commands.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            commands.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            commands.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(updateFonts), name: .cockpitUIZoomDidChange, object: nil)
        updateFonts()
        updateControls()
    }

    @objc private func updateFonts() {
        nameLabel.font = PilotTypography.font(size: 12, weight: .semibold)
        statusLabel.font = PilotTypography.font(size: 11)
        let monospaced = PilotTypography.font(size: 13, monospaced: true)
        output.font = monospaced
        outputAttributes = [
            .font: monospaced,
            .foregroundColor: NSColor.labelColor,
        ]
        input.font = monospaced
        sendButton.font = PilotTypography.font(size: 13)
        retryButton.font = PilotTypography.font(size: 13)
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        guard !closed else { return }
        if active != isActive { generation += 1 }
        active = isActive
        if active {
            _ = view
            presentation.start()
            refreshPresentation(immediateRender: true)
            if isSelected, let window = view.window,
               window.firstResponder == nil || window.firstResponder === window.contentView {
                focusPaneInput()
            }
        } else {
            coalescedRenderTask?.cancel()
            coalescedRenderTask = nil
            resizeCoordinator.cancel()
            presentation.stop()
        }
    }

    func focusPaneInput() {
        guard !closed, isViewLoaded, let window = view.window else { return }
        TerminalPaneInputFocus.move(to: presentation.isConnected && input.isEnabled ? input : nil, in: window)
    }

    @objc private func reconnect() {
        guard active, !closed else { return }
        generation += 1
        presentation.retry()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        resizeRemoteTerminal()
    }

    private func refreshPresentation(immediateRender: Bool = false) {
        guard isViewLoaded, !closed else { return }
        statusLabel.stringValue = presentation.status
        retryButton.isHidden = presentation.status == "Connecting…" || presentation.status == "Connected"
        if !presentation.isConnected {
            resizeCoordinator.cancel()
            lastDimensions = nil
        }
        if active { scheduleRenderOutput(immediate: immediateRender) }
        updateControls()
        resizeRemoteTerminal()
    }

    private func resizeRemoteTerminal() {
        guard active, presentation.isConnected, !closed, let font = output.font else { return }
        let characterWidth = font.maximumAdvancement.width
        let lineHeight = font.ascender - font.descender + font.leading
        let width = scroll.contentView.bounds.width - output.textContainerInset.width * 2
        let height = scroll.contentView.bounds.height - output.textContainerInset.height * 2
        guard characterWidth > 0, lineHeight > 0, width >= characterWidth, height >= lineHeight else { return }
        let columns = UInt16(min(Int(DroneLimits.maxTerminalColumns), Int(width / characterWidth)))
        let rows = UInt16(min(Int(DroneLimits.maxTerminalRows), Int(height / lineHeight)))
        let dimensions = DroneResizeBody(columns: columns, rows: rows)
        guard dimensions != lastDimensions else { return }
        lastDimensions = dimensions
        resizeCoordinator.resize { [weak self, presentation] in
            let resized = await presentation.resize(columns: columns, rows: rows)
            guard let self, lastDimensions == dimensions, !resized else { return }
            lastDimensions = nil
        }
    }

    private func scheduleRenderOutput(immediate: Bool) {
        let now = ContinuousClock.now
        if immediate || lastRenderInstant.map({ now - $0 >= Self.renderCoalesceInterval }) ?? true {
            coalescedRenderTask?.cancel()
            coalescedRenderTask = nil
            renderOutput()
            lastRenderInstant = now
            return
        }
        guard coalescedRenderTask == nil else { return }
        coalescedRenderTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.renderCoalesceInterval)
            guard let self, !Task.isCancelled, self.active, !self.closed else { return }
            self.coalescedRenderTask = nil
            self.renderOutput()
            self.lastRenderInstant = ContinuousClock.now
        }
    }

    private func renderOutput() {
        let latestOutput = presentation.contents
        guard renderedContents != latestOutput else { return }
        let followsOutput = scroll.contentView.bounds.maxY >= output.bounds.maxY - 24
        var selection = output.selectedRange()
        let previous = renderedContents
        if let storage = output.textStorage, !previous.isEmpty {
            let prevUTF8Count = previous.utf8.count
            if latestOutput.utf8.count >= prevUTF8Count,
               Self.utf8HasPrefix(latestOutput, prefix: previous) {
                let suffixStart = latestOutput.utf8.index(latestOutput.startIndex, offsetBy: prevUTF8Count)
                if suffixStart < latestOutput.endIndex {
                    storage.append(NSAttributedString(
                        string: String(latestOutput[suffixStart...]),
                        attributes: outputAttributes
                    ))
                }
            } else if let delta = Self.rollingDelta(from: previous, to: latestOutput) {
                storage.beginEditing()
                if delta.trimmedUTF16Count > 0 {
                    storage.deleteCharacters(in: NSRange(location: 0, length: delta.trimmedUTF16Count))
                }
                if !delta.appended.isEmpty {
                    storage.append(NSAttributedString(string: delta.appended, attributes: outputAttributes))
                }
                storage.endEditing()
                let shiftedStart = max(0, selection.location - delta.trimmedUTF16Count)
                let clippedDelta = max(0, delta.trimmedUTF16Count - selection.location)
                selection = NSRange(
                    location: shiftedStart,
                    length: max(0, selection.length - clippedDelta)
                )
            } else {
                output.string = latestOutput
            }
        } else {
            output.string = latestOutput
        }
        renderedContents = latestOutput
        let length = output.textStorage?.length ?? latestOutput.utf16.count
        let start = min(selection.location, length)
        output.setSelectedRange(NSRange(location: start, length: min(selection.length, length - start)))
        if followsOutput { output.scrollToEndOfDocument(nil) }
    }

    private static func utf8HasPrefix(_ string: String, prefix: String) -> Bool {
        var lhs = string
        var rhs = prefix
        return lhs.withUTF8 { haystack in
            rhs.withUTF8 { needle in
                guard haystack.count >= needle.count else { return false }
                guard !needle.isEmpty else { return true }
                guard let hBase = haystack.baseAddress, let nBase = needle.baseAddress else { return false }
                return memcmp(hBase, nBase, needle.count) == 0
            }
        }
    }

    /// Computes `(trimmedUTF16Count, appended)` when rolling scrollback dropped
    /// a prefix of `previous` and appended a suffix in `latest`, avoiding a full
    /// 256 KiB `NSTextView` replacement and TextKit relayout.
    private static func rollingDelta(
        from previous: String,
        to latest: String
    ) -> (trimmedUTF16Count: Int, appended: String)? {
        let prevNS = previous as NSString
        let latestNS = latest as NSString
        let prevLen = prevNS.length
        let latestLen = latestNS.length
        guard prevLen > 0, latestLen > 0 else { return nil }
        // Anchor on the first 64 UTF-16 code units of `latest` (aligned off surrogate pairs).
        var anchorLen = min(64, latestLen)
        if anchorLen < latestLen,
           CFStringIsSurrogateHighCharacter(latestNS.character(at: anchorLen - 1)) {
            anchorLen -= 1
        }
        guard anchorLen > 0 else { return nil }
        let anchor = latestNS.substring(to: anchorLen)
        // A rolling trim drops at most one bounded chunk plus burst (~128 KiB).
        let searchLimit = min(prevLen, max(anchorLen, 131_072))
        var searchStart = 0
        var attempts = 0
        while attempts < 8, searchStart + anchorLen <= searchLimit {
            attempts += 1
            let found = prevNS.range(
                of: anchor,
                options: [.literal],
                range: NSRange(location: searchStart, length: searchLimit - searchStart)
            )
            guard found.location != NSNotFound else { return nil }
            let trimUTF16 = found.location
            let overlapUTF16 = prevLen - trimUTF16
            if overlapUTF16 > 0, overlapUTF16 <= latestLen {
                let tailMatches = prevNS.compare(
                    latestNS.substring(to: overlapUTF16),
                    options: [.literal],
                    range: NSRange(location: trimUTF16, length: overlapUTF16)
                ) == .orderedSame
                if tailMatches {
                    let appended = overlapUTF16 < latestLen
                        ? latestNS.substring(from: overlapUTF16)
                        : ""
                    return (trimUTF16, appended)
                }
            }
            searchStart = found.location + 1
        }
        return nil
    }

    private func updateControls() {
        input.isEnabled = active && presentation.isConnected && !closed
        sendButton.isEnabled = input.isEnabled && !input.stringValue.isEmpty
    }

    func controlTextDidBeginEditing(_ obj: Notification) { onSelect?() }
    func controlTextDidChange(_ obj: Notification) { updateControls() }

    @objc private func send() {
        guard active, presentation.isConnected, !input.stringValue.isEmpty, !closed else { return }
        let command = input.stringValue
        input.stringValue = ""
        updateControls()
        let request = generation
        Task { [weak self, presentation] in
            let entered = await presentation.send(command)
            guard let self, generation == request, !closed else { return }
            if !entered {
                if input.stringValue.isEmpty { input.stringValue = command }
                updateControls()
            }
        }
    }

    func closePane() {
        closed = true
        generation += 1
        coalescedRenderTask?.cancel()
        coalescedRenderTask = nil
        resizeCoordinator.cancel()
        presentation.onUpdate = nil
        presentation.stop()
        if isViewLoaded { updateControls() }
        NotificationCenter.default.removeObserver(self)
    }

    isolated deinit { closePane() }
}

@MainActor
final class DroneTerminalResizeCoordinator {
    private var revision: UInt64 = 0
    private var task: Task<Void, Never>?

    func resize(_ operation: @escaping @MainActor () async -> Void) {
        revision &+= 1
        let candidate = revision
        let previous = task
        task = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled, candidate == revision else { return }
            await operation()
        }
    }

    func cancel() {
        revision &+= 1
        task?.cancel()
        task = nil
    }

    func waitForIdle() async {
        await task?.value
    }
}
