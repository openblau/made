import AppKit

/// A Drone terminal. With Ghostty available it renders directly through signed
/// `PilotRemotePTYHelper` (`DroneSurfaceTransport`), keeping native 120 Hz GPU
/// scrollback on `terminal.v2` Drones; otherwise it falls back to a transcript.
/// Remote execution stays owned by the pane's terminal session provider.
@MainActor
final class DroneTerminalViewController: NSViewController, PilotPanePresenting, PilotPaneStreamWindowControlling, PilotPaneClosing, NSTextFieldDelegate {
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
    private var streamWindowTier: TerminalPresentationTier = .dormant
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
    private let restartButton = NSButton(title: "New Session", target: nil, action: nil)
    private let makeSurface: ((GhosttyRemoteLaunchSpec) -> GhosttyMetalView?)?
    private let makeTransport: () throws -> DroneSurfaceTransport
    private var surface: GhosttyMetalView?
    private var transport: DroneSurfaceTransport?
    private let inputRelay = DroneTerminalInputRelay()
    private var inputTask: Task<Void, Never>?
    private var surfaceGrid: DroneResizeBody?
    private let surfaceContainer = NSView()
    /// Keeps the pre-connect surface hidden and Metal-occluded until the first
    /// Drone session attaches.
    private var surfaceHasConnected = false
    private let setupCommand: () throws -> String
    private var accessHelp: DroneTerminalAccessView?
    /// Legacy `terminal.v1` tmux prologue ONLY. Never emitted on `terminal.v2`
    /// Drones so Ghostty keeps native primary-screen 120 Hz GPU scrollback.
    private static let legacyV1SurfacePrologue = Data("\u{1B}[!p\u{1B}[?1049h\u{1B}[H\u{1B}[2J\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h\u{1B}[?2004h".utf8)

    init(
        pane: Pane,
        provider: TerminalSessionProvider = .shared,
        setupCommand: @escaping () throws -> String = { try DroneStore.shared.autoPairCommand() },
        accessRetryInterval: Duration = .seconds(5),
        makeTransport: @escaping () throws -> DroneSurfaceTransport = { try DroneSurfaceTransport() },
        makeSurface: ((GhosttyRemoteLaunchSpec) -> GhosttyMetalView?)? = nil
    ) {
        self.pane = pane
        self.setupCommand = setupCommand
        self.makeTransport = makeTransport
        self.makeSurface = makeSurface
        presentation = DroneTerminalPresentation(pane: pane, provider: provider)
        super.init(nibName: nil, bundle: nil)
        presentation.accessRetryInterval = accessRetryInterval
        presentation.onUpdate = { [weak self] in self?.refreshPresentation() }
        presentation.initialTerminalSizeProvider = { [weak self] in self?.currentInitialTerminalSize() }
        presentation.onSessionBound = { [weak self] session in
            self?.handleSessionBound(session)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = NSView()
        view = container
        nameLabel.stringValue = pane.terminalDestination.droneName ?? "Drone"
        nameLabel.font = PilotTypography.font(size: 12, weight: .semibold)
        statusLabel.font = PilotTypography.font(size: 11)
        statusLabel.textColor = .secondaryLabelColor
        // Truncate a long status rather than hold a narrow pane open.
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        let header = NSStackView(views: [nameLabel, spacer, statusLabel, restartButton, retryButton])
        header.orientation = .horizontal
        header.spacing = 8
        retryButton.target = self
        retryButton.action = #selector(reconnect)
        retryButton.isHidden = true
        restartButton.target = self
        restartButton.action = #selector(startNewSession)
        restartButton.isHidden = true
        restartButton.applyPilotGlassStyle()
        restartButton.setAccessibilityIdentifier("terminal.remote-restart")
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
        installSurface()
        if surface != nil {
            surfaceContainer.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(surfaceContainer)
            NSLayoutConstraint.activate([
                surfaceContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                surfaceContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                surfaceContainer.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
                surfaceContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            scroll.isHidden = true
            commands.isHidden = true
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updateFonts), name: .cockpitUIZoomDidChange, object: nil)
        updateFonts()
        updateControls()
    }

    private func installSurface() {
        guard let makeSurface, let transport = try? makeTransport() else {
            return
        }
        guard let surface = makeSurface(transport.launchSpec) else {
            transport.close()
            return
        }
        inputTask?.cancel()
        self.surface?.dispose()
        self.surface?.removeFromSuperview()
        self.transport?.close()
        self.transport = transport
        self.surface = surface
        surfaceGrid = surface.currentRemoteTerminalSize()
        surfaceHasConnected = false
        surface.setSurfaceRenderVisible(false)
        surface.onGridSizeChange = { [weak self] size in
            self?.surfaceGridDidChange(size)
        }
        surfaceContainer.addSubview(surface)
        surface.cockpitPinToEdges(of: surfaceContainer)
        surface.setPresentationActive(active)

        presentation.onSurfaceOutput = { data, cursor in
            transport.enqueueOutput(data, cursor: cursor)
        }
        presentation.onBind = { supportsTerminalV2 in
            transport.resetOutputSanitizer()
            // Legacy `terminal.v1` tmux workers need the alt-screen + mouse
            // prologue. `terminal.v2` raw-PTY workers preserve native Ghostty
            // primary-screen GPU scrollback and manage modes directly.
            if !supportsTerminalV2 {
                transport.write(Self.legacyV1SurfacePrologue)
            }
        }

        let relay = inputRelay
        // Run the helper input pump strictly off `@MainActor` with ZERO
        // unconditional post-read `Task.sleep`, applying focus/mouse-motion
        // deduplication before forwarding straight to `DroneTerminalSession.send`.
        inputTask = Task.detached(priority: .userInitiated) { [weak self] in
            var deduplicator = DroneRemoteInputDeduplicator()
            for await data in transport.inputStream {
                if Task.isCancelled { break }
                let filtered = deduplicator.filter(data)
                guard !filtered.isEmpty else { continue }
                _ = await relay.sendBytes(filtered)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.closed, self.transport === transport else { return }
                self.refreshPresentation()
            }
        }
    }

    private func handleSessionBound(_ session: DroneTerminalSession?) {
        inputRelay.bind(session: session, acceptsInput: active && session != nil && !closed)
        if let transport {
            if let session {
                transport.setDrainHandler { [weak session] cursor in
                    session?.acknowledgeDrained(cursor)
                }
            } else {
                transport.setDrainHandler(nil)
            }
        }
        if let known = presentation.lastKnownRemoteSize {
            lastDimensions = known
        }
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
        restartButton.font = PilotTypography.font(size: 13)
        retryButton.font = PilotTypography.font(size: 13)
    }

    func setStreamWindowTier(_ tier: TerminalPresentationTier) {
        guard !closed, streamWindowTier != tier else { return }
        streamWindowTier = tier
        switch tier {
        case .active:
            break
        case .warm:
            if !active {
                surface?.setPresentationActive(false)
                inputRelay.setAcceptsInput(false)
                coalescedRenderTask?.cancel()
                coalescedRenderTask = nil
                resizeCoordinator.cancel()
                presentation.keepWarm()
            }
        case .dormant:
            if !active {
                surface?.setPresentationActive(false)
                inputRelay.clear()
                coalescedRenderTask?.cancel()
                coalescedRenderTask = nil
                resizeCoordinator.cancel()
                presentation.stop(detach: true)
            }
        }
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        guard !closed else { return }
        if active != isActive { generation += 1 }
        active = isActive
        surface?.setPresentationActive(isActive)
        if active {
            streamWindowTier = .active
            _ = view
            presentation.start()
            inputRelay.setAcceptsInput(presentation.isConnected)
            refreshPresentation(immediateRender: true)
            if isSelected, let window = view.window,
               window.firstResponder == nil || window.firstResponder === window.contentView {
                focusPaneInput()
            }
        } else {
            coalescedRenderTask?.cancel()
            coalescedRenderTask = nil
            resizeCoordinator.cancel()
            inputRelay.setAcceptsInput(false)
            if streamWindowTier == .warm {
                presentation.keepWarm()
            } else {
                inputRelay.clear()
                presentation.stop(detach: true)
            }
        }
    }

    func focusPaneInput() {
        guard !closed, isViewLoaded, let window = view.window else { return }
        if let surface { return TerminalPaneInputFocus.move(to: surface, in: window) }
        TerminalPaneInputFocus.move(to: presentation.isConnected && input.isEnabled ? input : nil, in: window)
    }

    @objc private func reconnect() {
        guard active, !closed else { return }
        generation += 1
        if transport?.isClosed == true { installSurface() }
        presentation.retry()
    }

    /// Immediate local Ghostty speculative reflow with single latest-wins wire
    /// coalescing (replaces the old 100ms `gridTask` settle delay).
    private func surfaceGridDidChange(_ size: DroneResizeBody) {
        guard !closed else { return }
        surfaceGrid = size
        resizeRemoteTerminal()
    }

    private func currentInitialTerminalSize() -> DroneResizeBody? {
        if let surface {
            if let live = surface.currentRemoteTerminalSize() {
                surfaceGrid = live
                return live
            }
            return surfaceGrid
        }
        return computedFallbackTextViewSize()
    }

    private func computedFallbackTextViewSize() -> DroneResizeBody? {
        guard let font = output.font else { return nil }
        let characterWidth = font.maximumAdvancement.width
        let lineHeight = font.ascender - font.descender + font.leading
        let width = scroll.contentView.bounds.width - output.textContainerInset.width * 2
        let height = scroll.contentView.bounds.height - output.textContainerInset.height * 2
        guard characterWidth > 0, lineHeight > 0, width >= characterWidth, height >= lineHeight else { return nil }
        let columns = UInt16(min(Int(DroneLimits.maxTerminalColumns), Int(width / characterWidth)))
        let rows = UInt16(min(Int(DroneLimits.maxTerminalRows), Int(height / lineHeight)))
        return DroneResizeBody(columns: columns, rows: rows)
    }

    @objc private func startNewSession() {
        guard active, !closed else { return }
        pane.restartRemoteTerminal()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        resizeRemoteTerminal()
    }

    private func refreshPresentation(immediateRender: Bool = false) {
        guard isViewLoaded, !closed else { return }
        let displayLost = transport?.isClosed == true
        statusLabel.stringValue = displayLost ? "Display disconnected" : presentation.status
        restartButton.isHidden = !presentation.hasEnded
        retryButton.isHidden = !displayLost
            && (presentation.hasEnded || presentation.status == "Connecting…" || presentation.status == "Connected")
        if !presentation.isConnected {
            resizeCoordinator.cancel()
            lastDimensions = nil
        } else if lastDimensions == nil, let known = presentation.lastKnownRemoteSize {
            lastDimensions = known
        }
        if presentation.isConnected { surfaceHasConnected = true }
        inputRelay.setAcceptsInput(active && presentation.isConnected && !closed)
        updateAccessHelp()
        let surfaceVisible = surfaceHasConnected && accessHelp == nil
        // Keep `surfaceContainer` laid out for geometry queries while gating
        // Ghostty Metal draw frames via `ghostty_surface_set_occlusion`.
        surfaceContainer.alphaValue = surfaceVisible ? 1 : 0
        surface?.setSurfaceRenderVisible(surfaceVisible)
        if active, surface == nil { scheduleRenderOutput(immediate: immediateRender) }
        updateControls()
        resizeRemoteTerminal()
    }

    private func updateAccessHelp() {
        guard presentation.needsTerminalAccess else {
            accessHelp?.removeFromSuperview()
            accessHelp = nil
            return
        }
        guard accessHelp == nil else { return }
        let help = DroneTerminalAccessView(droneName: nameLabel.stringValue, setupCommand: setupCommand)
        help.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(help)
        let width = help.widthAnchor.constraint(equalToConstant: 520)
        // A preference only: it must not stop the pane or window from narrowing.
        width.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            width,
            help.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            help.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            help.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
        ])
        accessHelp = help
    }

    private func resizeRemoteTerminal() {
        if surface != nil { return resizeRemoteToSurface() }
        guard active, presentation.isConnected, !closed,
              let dimensions = computedFallbackTextViewSize(),
              dimensions != lastDimensions else { return }
        lastDimensions = dimensions
        resizeCoordinator.resize { [weak self, presentation] in
            let resized = await presentation.resize(columns: dimensions.columns, rows: dimensions.rows)
            guard let self, lastDimensions == dimensions, !resized else { return }
            lastDimensions = nil
        }
    }

    /// Suppresses no-op resizes when the remote PTY already matches the live
    /// surface geometry. Retires the `(cols, rows - 1) -> (cols, rows)` redraw
    /// hack on `terminal.v2` Drones while preserving it strictly for legacy v1.
    private func resizeRemoteToSurface() {
        guard active, presentation.isConnected, !closed,
              let grid = surfaceGrid ?? surface?.currentRemoteTerminalSize(),
              grid != lastDimensions else { return }
        let isLegacyV1FirstAttach = !presentation.supportsTerminalV2 && lastDimensions == nil && grid.rows > 1
        lastDimensions = grid
        resizeCoordinator.resize { [weak self, presentation] in
            if isLegacyV1FirstAttach {
                _ = await presentation.resize(
                    columns: grid.columns,
                    rows: grid.rows - 1,
                    xpixel: grid.xpixel,
                    ypixel: grid.ypixel
                )
            }
            let resized = await presentation.resize(
                columns: grid.columns,
                rows: grid.rows,
                xpixel: grid.xpixel,
                ypixel: grid.ypixel
            )
            guard let self, lastDimensions == grid, !resized else { return }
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
        var anchorLen = min(64, latestLen)
        if anchorLen < latestLen,
           CFStringIsSurrogateHighCharacter(latestNS.character(at: anchorLen - 1)) {
            anchorLen -= 1
        }
        guard anchorLen > 0 else { return nil }
        let anchor = latestNS.substring(to: anchorLen)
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
        inputRelay.clear()
        presentation.onUpdate = nil
        presentation.onRawOutput = nil
        presentation.onSurfaceOutput = nil
        presentation.onBind = nil
        presentation.onSessionBound = nil
        presentation.initialTerminalSizeProvider = nil
        presentation.stop(detach: false)
        inputTask?.cancel()
        surface?.dispose()
        transport?.setDrainHandler(nil)
        transport?.close()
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
