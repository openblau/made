import AppKit

/// A Drone terminal. With Ghostty available it is a real terminal, so full-screen
/// programs such as Claude Code work; otherwise it falls back to a transcript.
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
    private let restartButton = NSButton(title: "New Session", target: nil, action: nil)
    private let makeSurface: ((String) -> GhosttyMetalView?)?
    private var discoverySession: UUID?
    private var surface: GhosttyMetalView?
    private var bridge: DroneSocketBridge?
    private var inputTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var surfaceGrid: DroneResizeBody?
    private var gridTask: Task<Void, Never>?
    private let surfaceContainer = NSView()
    /// Until a Drone connects, the surface shows only its local helper's login line.
    private var surfaceHasConnected = false
    private let waitingCover = DroneWaitingCoverView()
    private let waitingObservation = NativeSettingsObservation()
    #if DEBUG
    private var simulatedWaitingState: DroneWaitingCoverView.State?
    #endif
    private let setupCommand: () throws -> String
    private var accessHelp: DroneTerminalAccessView?
    /// The worker's tmux client announced its modes when it started, before
    /// this surface existed. Set the ones it relies on, then ask for a redraw.
    private static let surfacePrologue = Data("\u{1B}[!p\u{1B}[?1049h\u{1B}[H\u{1B}[2J\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h\u{1B}[?2004h".utf8)
    /// The worker accepts 128 inputs a second; batch faster ones, such as mouse drags.
    private static let gridSettleTime: Duration = .milliseconds(100)

    init(
        pane: Pane, provider: TerminalSessionProvider = .shared,
        setupCommand: @escaping () throws -> String = { try DroneStore.shared.autoPairCommand() },
        accessRetryInterval: Duration = .seconds(5),
        makeSurface: ((String) -> GhosttyMetalView?)? = nil
    ) {
        self.pane = pane
        self.setupCommand = setupCommand
        self.makeSurface = makeSurface
        presentation = DroneTerminalPresentation(pane: pane, provider: provider)
        super.init(nibName: nil, bundle: nil)
        presentation.accessRetryInterval = accessRetryInterval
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
        waitingCover.isHidden = true
        waitingCover.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(waitingCover)
        NSLayoutConstraint.activate([
            waitingCover.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            waitingCover.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            waitingCover.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 6)
        ])
        waitingCover.retry = { [weak self] in self?.reconnect() }
        waitingCover.resume = { [weak self] in
            guard let self, let id = pane.terminalDestination.droneID else { return }
            do {
                try DroneStore.shared.resume(id: id)
                reconnect()
            } catch { waitingCover.show(.failed(error.localizedDescription)) }
        }
        waitingCover.diagnostics = { [weak self] in
            guard let self, let id = pane.terminalDestination.droneID else { return }
            presentAsSheet(DroneDiagnosticsViewController(store: .shared, id: id))
        }
        #if DEBUG
        let simulation = NSMenu()
        for title in ["Use live connection", "Simulate connecting", "Simulate reconnecting", "Simulate paused", "Simulate failure"] {
            let item = simulation.addItem(withTitle: title, action: #selector(simulateWaiting(_:)), keyEquivalent: "")
            item.target = self
            item.tag = simulation.items.count - 1
        }
        nameLabel.menu = simulation
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(updateFonts), name: .cockpitUIZoomDidChange, object: nil)
        updateFonts()
        updateControls()
    }

    private func installSurface() {
        guard let makeSurface,
              let bridge = try? DroneSocketBridge(outputSanitizer: DroneTerminalOutputSanitizer()) else {
            return
        }
        guard let surface = makeSurface(bridge.path) else { return bridge.close() }
        inputTask?.cancel()
        gridTask?.cancel()
        self.surface?.dispose()
        self.surface?.removeFromSuperview()
        self.bridge = bridge
        self.surface = surface
        surface.onRemoteFileDrop = { [weak self] urls in self?.upload(urls) ?? false }
        surface.onRemoteImagePaste = { [weak self] data, suffix in self?.uploadImage(data, suffix: suffix) ?? false }
        surface.linkState.openResolvedURLHandler = { [weak self] url, kind in
            guard let self, DronePortForwards.loopbackPort(url) != nil,
                  let host = pane.terminalDestination.droneID, let session = pane.terminalRemoteSessionIDRaw.flatMap(UUID.init(uuidString:)) else {
                return GhosttyTerminalLinkOpener.openResolvedURL(url, kind: kind)
            }
            Task {
                guard let client = DroneStore.shared.terminalClient(for: host) as? DroneRemoteTerminalClient,
                      let listeners = try? await client.listeningPorts(session: session),
                      let listener = DronePortForwards.matchingListener(for: url, in: listeners),
                      let forwarded = try? await DroneStore.shared.portForwards.forwardedURL(url, host: host, target: listener),
                      let workspace = pane.workspace, !closed else { NSSound.beep(); return }
                let browser = workspace.addBrowserPane(side: .right)
                let state = browser.browserState ?? BrowserState(engine: .webKit)
                browser.browserState = state
                state.urlText = forwarded.absoluteString
                state.navigate()
                workspace.focusPane(browser)
            }
            return true
        }
        surfaceGrid = nil
        surfaceHasConnected = false
        surface.onGridSizeChange = { [weak self] grid in
            self?.surfaceGridDidChange(grid)
        }
        surfaceContainer.addSubview(surface)
        surface.cockpitPinToEdges(of: surfaceContainer)
        surface.setPresentationActive(active)
        presentation.onDrainedOutput = { data, done in bridge.write(data, completion: done) }
        presentation.onBind = { [weak self] in
            bridge.resetOutputSanitizer()
            if self?.presentation.usesNativePTY != true { bridge.write(Self.surfacePrologue) }
        }
        inputTask = Task.detached { [weak self, presentation] in
            while let data = await bridge.readInput(), !Task.isCancelled {
                await presentation.sendBytes(data)
            }
            guard !Task.isCancelled else { return }
            await self?.inputStreamEnded(bridge)
        }
    }

    private func inputStreamEnded(_ source: DroneSocketBridge) {
        if !closed, bridge === source { refreshPresentation() }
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

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        guard !closed else { return }
        if active != isActive {
            generation += 1
            waitingObservation.stop()
            if isActive { waitingObservation.start { [weak self] in self?.refreshWaitingCover() } }
        }
        active = isActive
        surface?.setPresentationActive(isActive && accessHelp == nil)
        if active {
            _ = view
            if surface == nil || surfaceGrid != nil { presentation.start() }
            refreshPresentation(immediateRender: true)
            if isSelected, let window = view.window,
               window.firstResponder == nil || window.firstResponder === window.contentView {
                focusPaneInput()
            }
        } else {
            coalescedRenderTask?.cancel()
            coalescedRenderTask = nil
            resizeCoordinator.cancel()
            updateControls()
            if !TerminalSessionProvider.shared.wantsRemoteStream(for: pane.id) { presentation.stop() }
        }
    }

    func updateStreamDemand(_ demanded: Bool) {
        guard !active, !closed, isViewLoaded else { return }
        if demanded, surfaceGrid != nil || surface == nil { presentation.start() } else if !demanded { presentation.stop() }
    }

    func focusPaneInput() {
        guard !closed, isViewLoaded, let window = view.window else { return }
        if let surface { return TerminalPaneInputFocus.move(to: surface, in: window) }
        TerminalPaneInputFocus.move(to: presentation.isConnected && input.isEnabled ? input : nil, in: window)
    }

    @objc private func reconnect() {
        guard active, !closed else { return }
        generation += 1
        if bridge?.isClosed == true { installSurface() }
        presentation.retry()
    }

    /// Ghostty reports a new size at once but resizes its screen up to 25 ms
    /// later. A local program learns the size after that; a Drone told sooner
    /// would redraw onto the old grid and leave stale, wrongly wrapped text.
    private func surfaceGridDidChange(_ grid: DroneResizeBody) {
        guard !closed else { return }
        surfaceGrid = grid
        presentation.initialGrid = grid
        if active { presentation.start() }
        gridTask?.cancel()
        if presentation.usesNativePTY {
            resizeRemoteTerminal()
        } else {
            gridTask = Task { [weak self] in
                try? await Task.sleep(for: Self.gridSettleTime)
                guard let self, !Task.isCancelled, !closed else { return }
                resizeRemoteTerminal()
            }
        }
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
        let displayLost = bridge?.isClosed == true
        statusLabel.stringValue = displayLost ? "Display disconnected" : presentation.status
        restartButton.isHidden = !presentation.hasEnded
        retryButton.isHidden = !displayLost
            && (presentation.hasEnded || presentation.status == "Connecting…" || presentation.status == "Connected")
        if !presentation.isConnected {
            resizeCoordinator.cancel()
            lastDimensions = nil
        }
        if presentation.isConnected {
            surfaceHasConnected = true
            if let host = pane.terminalDestination.droneID, let session = pane.terminalRemoteSessionIDRaw.flatMap(UUID.init(uuidString:)),
               discoverySession != session, let root = pane.workspace?.effectiveRootPath,
               let client = DroneStore.shared.terminalClient(for: host) as? DroneRemoteTerminalClient {
                discoverySession = session
                LocalServerCatalog.shared.register(pane: pane.id, host: host, session: session, root: root, hostName: pane.terminalDestination.droneName ?? "Drone")
                Task {
                    if let ports = try? await client.listeningPorts(session: session) {
                        LocalServerCatalog.shared.updatePorts(host: host, session: session, listeners: ports)
                    }
                }
            }
        } else if discoverySession != nil {
            discoverySession = nil
            LocalServerCatalog.shared.unregister(pane: pane.id)
        }
        updateAccessHelp()
        // Not `isHidden`: the surface must keep its size to report its grid.
        surfaceContainer.alphaValue = surfaceHasConnected ? 1 : 0
        refreshWaitingCover()
        surface?.setPresentationActive(active && accessHelp == nil)
        if active, surface == nil { scheduleRenderOutput(immediate: immediateRender) }
        updateControls()
        resizeRemoteTerminal()
    }

    #if DEBUG
    @objc private func simulateWaiting(_ sender: NSMenuItem) {
        let states: [DroneWaitingCoverView.State?] = [nil, .connecting, .reconnecting(2), .paused, .failed("Connection timed out")]
        guard states.indices.contains(sender.tag) else { return }
        simulatedWaitingState = states[sender.tag]
        refreshWaitingCover()
    }
    #endif

    private func refreshWaitingCover() {
        guard isViewLoaded, !closed, let host = pane.terminalDestination.droneID else { return }
        #if DEBUG
        if let simulatedWaitingState { waitingCover.show(simulatedWaitingState); return }
        #endif
        let connection = DroneStore.shared.states[host]
        let state: DroneWaitingCoverView.State?
        switch connection {
        case .paused: state = .paused
        case _ where presentation.hasEnded || (presentation.needsTerminalAccess && !surfaceHasConnected): state = nil
        case .connecting(let attempt): state = surfaceHasConnected || attempt > 1 ? .reconnecting(attempt) : .connecting
        case .offline(_, let attempt?): state = .reconnecting(attempt)
        case _ where bridge?.isClosed == true: state = .failed("Display disconnected")
        case _ where presentation.isConnected: state = nil
        case _ where presentation.status == "Connecting…": state = surfaceHasConnected ? .reconnecting(1) : .connecting
        default: state = .failed(presentation.status)
        }
        waitingCover.show(state)
    }

    private func updateAccessHelp() {
        guard presentation.needsTerminalAccess, !surfaceHasConnected else {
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

    /// The first resize of a connection also goes one row short and back, which
    /// makes the worker's tmux client redraw the whole screen.
    private func resizeRemoteToSurface() {
        guard active, presentation.isConnected, !closed, let grid = surfaceGrid, grid != lastDimensions else { return }
        let needsRedraw = !presentation.usesNativePTY && lastDimensions == nil && grid.rows > 1
        lastDimensions = grid
        resizeCoordinator.resize { [weak self, presentation] in
            if needsRedraw { _ = await presentation.resize(columns: grid.columns, rows: grid.rows - 1) }
            let resized = await presentation.resize(grid)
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

    private func upload(_ files: [URL], cleanup: URL? = nil) -> Bool {
        guard !closed, uploadTask == nil, !files.isEmpty, files.count <= TerminalDropText.maxFileURLs,
              let session = pane.terminalSession as? DroneTerminalSession else { return false }
        let root = pane.currentDirectory
        uploadTask = Task { [weak self] in
            defer {
                if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
                self?.uploadTask = nil
            }
            do {
                var paths: [String] = []
                for file in files { paths.append(try await session.uploadFile(file, root: root)) }
                try Task.checkCancellation()
                guard let self, !closed, pane.terminalSession.identity == session.identity else { return }
                let text = paths.map(DroneShellCommand.quoted).joined(separator: " ")
                guard await session.send(.literal(text)) else { throw DroneProtocolError.disconnected }
            } catch is CancellationError { } catch {
                guard let self, !closed else { return }
                statusLabel.stringValue = "Upload failed. Check the Drone connection, file access, and free space."
            }
        }
        return true
    }

    private func uploadImage(_ data: Data, suffix: String) -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let image = directory.appendingPathComponent("Screenshot." + suffix)
            try data.write(to: image, options: .withoutOverwriting)
            if upload([image], cleanup: directory) { return true }
        } catch { statusLabel.stringValue = "Could not prepare the screenshot for upload." }
        try? FileManager.default.removeItem(at: directory)
        return false
    }

    func closePane() {
        uploadTask?.cancel()
        LocalServerCatalog.shared.unregister(pane: pane.id)
        waitingObservation.stop()
        closed = true
        generation += 1
        coalescedRenderTask?.cancel()
        coalescedRenderTask = nil
        resizeCoordinator.cancel()
        presentation.onUpdate = nil
        presentation.onDrainedOutput = nil
        presentation.onRawOutput = nil
        presentation.onBind = nil
        presentation.stop()
        inputTask?.cancel()
        gridTask?.cancel()
        surface?.dispose()
        bridge?.close()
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
