import AppKit
import GhosttyKit
import Metal
import Testing
@testable import Pilot

@Suite("Terminal input and appearance")
struct GhosttyInputRegressionTests {
    @Test("Built-in input overrides keep scrolling slow, Shift selection available, and links enabled")
    func builtInInputOverrides() {
        let lines = Set(GhosttyRuntime.terminalOverrideConfig(dark: false).split(separator: "\n").map(String.init))
        #expect(lines.contains("mouse-scroll-multiplier = precision:1,discrete:1"))
        #expect(lines.contains("mouse-shift-capture = never"))
        #expect(lines.contains("link-url = true"))
        #expect(lines.contains("link-previews = true"))
    }

    @Test("The pane supplies the background while terminal text follows the window", arguments: [false, true])
    func terminalPanelBackground(dark: Bool) throws {
        let lines = Set(GhosttyRuntime.terminalOverrideConfig(dark: dark).split(separator: "\n").map(String.init))
        #expect(lines.contains("background-opacity = 0"))
        #expect(lines.contains("background-opacity-cells = false"))
        #expect(lines.contains(dark ? "minimum-contrast = 4.5" : "minimum-contrast = 1"))
        #expect(lines.filter { $0.hasPrefix("palette = ") }.count == (dark ? 0 : 16))
        #expect(lines.contains(dark ? "foreground = #ebeef3" : "foreground = #1b2029"))
        #expect(lines.contains(dark ? "background = #24262a" : "background = #f4f6fa"))
    }

    @MainActor
    @Test("The remote terminal and command field leave their backing materials visible")
    func remoteTerminalGlass() async throws {
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID()))
        let controller = DroneTerminalViewController(pane: pane)
        let size = NSSize(width: 560, height: 340)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { controller.closePane(); window.close() }
        // Keep the pane inactive, so a fixture never starts a connection.
        SnapshotCapture.mountPane(controller, in: window)
        window.setContentSize(size)
        controller.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let children = descendants(controller.view)
        let output = try #require(children.compactMap { $0 as? NSTextView }.first)
        let command = try #require(children.first { $0.accessibilityIdentifier() == "terminal.remote-command" } as? NSTextField)
        #expect(!output.drawsBackground && output.enclosingScrollView?.drawsBackground == false)
        #expect(!command.drawsBackground && command.superview is PilotGlassView)
        #expect(command.bounds.width > 100)
        try await SnapshotCapture.writeBoth(window, to: nil, name: "remote-terminal", attach: true)
    }

    @Test(
        "Scroll metadata uses Ghostty's precision/momentum bit layout",
        arguments: [
            (NSEvent.Phase(), Int32(0)),
            (.began, Int32(2)),
            (.stationary, Int32(4)),
            (.changed, Int32(6)),
            (.ended, Int32(8)),
            (.cancelled, Int32(10)),
            (.mayBegin, Int32(12)),
        ]
    )
    func packsScrollMetadata(momentum: NSEvent.Phase, expected: Int32) {
        #expect(GhosttyScrollModifiers.packedValue(
            precision: false,
            momentumPhase: momentum
        ) == expected)
        #expect(GhosttyScrollModifiers.packedValue(
            precision: true,
            momentumPhase: momentum
        ) == expected | 1)
    }

    @Test("Combined momentum phases do not leak unrelated bits")
    func rejectsCombinedMomentumPhases() {
        let combined: NSEvent.Phase = [.began, .changed]
        #expect(GhosttyScrollModifiers.packedValue(
            precision: false,
            momentumPhase: combined
        ) == 0)
        #expect(GhosttyScrollModifiers.packedValue(
            precision: true,
            momentumPhase: combined
        ) == 1)
    }

    @Test("Only an unshifted captured press is deferred for drag arbitration")
    func capturedPressRouting() {
        #expect(GhosttyCapturedMouseSelectionPolicy.shouldDeferPress(
            isMouseCaptured: true,
            modifierFlags: []
        ))
        #expect(!GhosttyCapturedMouseSelectionPolicy.shouldDeferPress(
            isMouseCaptured: false,
            modifierFlags: []
        ))
        #expect(!GhosttyCapturedMouseSelectionPolicy.shouldDeferPress(
            isMouseCaptured: true,
            modifierFlags: .shift
        ))
    }

    @Test("A drag begins at the threshold and multi-clicks begin immediately")
    func selectionStartPolicy() {
        #expect(!GhosttyCapturedMouseSelectionPolicy.shouldBeginSelection(
            clickCount: 1,
            dragDistance: GhosttyCapturedMouseSelectionPolicy.dragThreshold - 0.01
        ))
        #expect(GhosttyCapturedMouseSelectionPolicy.shouldBeginSelection(
            clickCount: 1,
            dragDistance: GhosttyCapturedMouseSelectionPolicy.dragThreshold
        ))
        #expect(GhosttyCapturedMouseSelectionPolicy.shouldBeginSelection(
            clickCount: 2,
            dragDistance: 0
        ))
        #expect(GhosttyCapturedMouseSelectionPolicy.shouldBeginSelection(
            clickCount: 3,
            dragDistance: 0
        ))
    }

    @Test("Native selection forces Shift without losing existing modifiers")
    func selectionModifiersPreserveExistingBits() {
        let original = ghostty_input_mods_e(
            rawValue: GHOSTTY_MODS_CTRL.rawValue | GHOSTTY_MODS_ALT.rawValue
        )
        let routed = GhosttyCapturedMouseSelectionPolicy.selectionModifiers(from: original)

        #expect(routed.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0)
        #expect(routed.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0)
        #expect(routed.rawValue & GHOSTTY_MODS_ALT.rawValue != 0)
    }

    @Test("⌥⌘ shortcuts reach Pilot's menu instead of the terminal (⌥⌘E toggles Extendo)")
    func optionCommandCombosForwardToMenu() {
        // The regression: a focused terminal swallowed ⌥⌘E because Option combos
        // skipped the menu handoff entirely.
        #expect(GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: false, hasOption: true, characters: "e"
        ))
        #expect(GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: false, hasOption: true, characters: "d"
        ))
        // Even a plain-⌘ editing key forwards once Option is added — ⌥⌘C is not
        // Ghostty copy, and an unmatched combo still falls through to the terminal.
        #expect(GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: false, hasOption: true, characters: "c"
        ))
    }

    @Test("Plain ⌘ global shortcuts forward but editing/focus keys stay with Ghostty")
    func plainCommandRouting() {
        #expect(GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: false, hasOption: false, characters: "t"
        ))
        for reserved in ["c", "v", "x", "a", "z", "f", ","] {
            #expect(!GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
                hasCommand: true, hasControl: false, hasOption: false, characters: reserved
            ))
        }
    }

    @Test("⇧⌘F reaches Pilot's menu to toggle pane focus")
    func shiftCommandFForwardsToMenu() {
        #expect(GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: false, hasOption: false, hasShift: true, characters: "f"
        ))
    }

    @Test("Control combos and non-Command keys never leave the terminal")
    func controlAndModifierlessKeysStayLocal() {
        // Ghostty owns C-c, C-d, … — Control must never hand off to the menu.
        #expect(!GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: true, hasOption: false, characters: "e"
        ))
        #expect(!GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: true, hasControl: true, hasOption: true, characters: "e"
        ))
        #expect(!GhosttyMenuKeyEquivalentPolicy.forwardsToMainMenu(
            hasCommand: false, hasControl: false, hasOption: true, characters: "e"
        ))
    }

    @Test("Terminal link probe modifiers bypass tmux mouse capture when captured")
    func linkProbeModifiers() {
        let uncaptured = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: false)
        #expect(uncaptured == GHOSTTY_MODS_SUPER)

        let captured = GhosttyTerminalLinkPolicy.linkProbeModifiers(isMouseCaptured: true)
        #expect(captured.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0)
        #expect(captured.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0)
    }

    @Test("Plain hover and Command hover probe links while drags and other modifiers do not")
    func linkHoverPolicy() {
        #expect(GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: [], pressedMouseButtons: 0))
        #expect(GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: .command, pressedMouseButtons: 0))
        #expect(!GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: .shift, pressedMouseButtons: 0))
        #expect(!GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: [.shift, .command], pressedMouseButtons: 0))
        #expect(!GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: .control, pressedMouseButtons: 0))
        #expect(!GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: .option, pressedMouseButtons: 0))
        #expect(!GhosttyTerminalLinkPolicy.shouldProbeLinkOnHover(modifierFlags: [], pressedMouseButtons: 1))
    }

    @Test("Single non-dragged plain, Command, and Shift-Command clicks attempt links")
    func linkClickPolicy() {
        #expect(GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 1, dragDistance: 0, modifierFlags: []))
        #expect(GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 1, dragDistance: 1.5, modifierFlags: .command))
        #expect(GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(
            clickCount: 1, dragDistance: 0, modifierFlags: [.shift, .command]
        ))

        // Plain Shift-click, Control/Option clicks, drags, and multi-clicks stay with selection/TUIs.
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 1, dragDistance: 0, modifierFlags: .shift))
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 1, dragDistance: 0, modifierFlags: .control))
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 1, dragDistance: 0, modifierFlags: .option))
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(
            clickCount: 1, dragDistance: GhosttyCapturedMouseSelectionPolicy.dragThreshold, modifierFlags: []
        ))
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 2, dragDistance: 0, modifierFlags: []))
        #expect(!GhosttyTerminalLinkPolicy.shouldAttemptLinkClick(clickCount: 3, dragDistance: 0, modifierFlags: .command))
    }

    @Test("Terminal link resolver normalizes local file URIs and rejects foreign file hosts")
    func resolvesFileURIs() throws {
        let existing: Set<String> = [
            "/Users/demo/panel.png",
            "/Users/demo/Workspace.swift",
            "/Users/demo/issue#1.png",
            "/Users/demo/App.swift",
        ]
        let resolve: (String) -> URL? = { raw in
            GhosttyTerminalLinkOpener.resolveURL(
                from: raw,
                workingDirectory: "/Users/demo",
                localHostName: "Joes-Mac.local",
                fileExists: { existing.contains($0) }
            )
        }

        let png = try #require(resolve("file:///Users/demo/panel.png"))
        #expect(png.isFileURL)
        #expect(png.path == "/Users/demo/panel.png")

        let fragment = try #require(resolve("file:///Users/demo/Workspace.swift#L10-L20"))
        #expect(fragment.isFileURL)
        #expect(fragment.path == "/Users/demo/Workspace.swift")
        #expect(fragment.fragment == nil)

        let encoded = try #require(resolve("file:///Users/demo/My%20Panel%20%231.png#L2"))
        #expect(encoded.path == "/Users/demo/My Panel #1.png")

        let unencodedSpaces = try #require(resolve("file:///Users/demo/My Panel.png"))
        #expect(unencodedSpaces.path == "/Users/demo/My Panel.png")

        let literalHash = try #require(resolve("file:///Users/demo/issue#1.png"))
        #expect(literalHash.path == "/Users/demo/issue#1.png")

        let lineColumn = try #require(resolve("file:///Users/demo/App.swift:42:10"))
        #expect(lineColumn.path == "/Users/demo/App.swift")

        let localhost = try #require(resolve("file://localhost/Users/demo/panel.png"))
        #expect(localhost.path == "/Users/demo/panel.png")

        let localHostFull = try #require(resolve("file://joes-mac.local/Users/demo/panel.png"))
        #expect(localHostFull.path == "/Users/demo/panel.png")

        let localHostShort = try #require(resolve("file://joes-mac/Users/demo/panel.png"))
        #expect(localHostShort.path == "/Users/demo/panel.png")

        #expect(resolve("file://evil.example/Users/demo/panel.png") == nil)
    }

    @Test("Terminal link resolver accepts web/app URIs and local paths while blocking script schemes")
    func resolvesExternalAndRelativeLinks() throws {
        let existing: Set<String> = [
            "/repo/Sources/App.swift",
            "/repo/Makefile",
            "/tmp/screen.txt",
        ]
        let resolve: (String) -> URL? = { raw in
            GhosttyTerminalLinkOpener.resolveURL(
                from: raw,
                workingDirectory: "/repo",
                localHostName: "Joes-Mac.local",
                fileExists: { existing.contains($0) }
            )
        }

        #expect(resolve("https://github.com/joeblau/shortreel/pull/25")?.absoluteString
            == "https://github.com/joeblau/shortreel/pull/25")
        #expect(resolve("mailto:dev@example.com")?.absoluteString == "mailto:dev@example.com")
        #expect(resolve("vscode://file/repo/Sources/App.swift:10")?.scheme == "vscode")

        #expect(resolve("javascript:alert(1)") == nil)
        #expect(resolve("data:text/html,<h1>bad</h1>") == nil)
        #expect(resolve("vbscript:msgbox(1)") == nil)
        #expect(resolve("https://") == nil)

        #expect(try #require(resolve("/tmp/screen.txt")).path == "/tmp/screen.txt")
        #expect(try #require(resolve("~/Desktop/shot.png")).path
            == (NSString(string: "~/Desktop/shot.png").expandingTildeInPath))
        #expect(try #require(resolve("Sources/App.swift:42:10")).path == "/repo/Sources/App.swift")
        #expect(try #require(resolve("Makefile:10")).path == "/repo/Makefile")
        #expect(resolve("not-a-file-or-url") == nil)
    }

    @MainActor
    @Test("Mouse cursor switches to pointing hand whenever hovering a link")
    func mouseCursorMapping() {
        #expect(GhosttyMouseCursor.cursor(for: GHOSTTY_MOUSE_SHAPE_TEXT, isHoveringLink: true) === NSCursor.pointingHand)
        #expect(GhosttyMouseCursor.cursor(for: GHOSTTY_MOUSE_SHAPE_POINTER, isHoveringLink: false) === NSCursor.pointingHand)
        #expect(GhosttyMouseCursor.cursor(for: GHOSTTY_MOUSE_SHAPE_TEXT, isHoveringLink: false) === NSCursor.iBeam)
        #expect(GhosttyMouseCursor.cursor(for: GHOSTTY_MOUSE_SHAPE_DEFAULT, isHoveringLink: false) === NSCursor.arrow)
    }

    @Test("Terminal override config parses cleanly in Ghostty without diagnostics", arguments: [false, true])
    func overrideConfigParsesWithoutDiagnostics(dark: Bool) throws {
        GhosttyRuntime.ensureLibraryInitialized()
        let content = GhosttyRuntime.terminalOverrideConfig(dark: dark)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-ghostty-cfg-\(UUID().uuidString).conf")
        try content.write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let cfg = try #require(ghostty_config_new())
        defer { ghostty_config_free(cfg) }
        tempURL.path.withCString { ghostty_config_load_file(cfg, $0) }
        ghostty_config_finalize(cfg)
        #expect(ghostty_config_diagnostics_count(cfg) == 0)
    }

    @MainActor
    @Test("Live Ghostty terminal inside tmux hovers and plain-clicks an OSC 8 hyperlink")
    func liveTmuxOSC8HyperlinkHoverAndClick() async throws {
        guard MTLCreateSystemDefaultDevice() != nil,
              let tmux = PersistentTerminalSession.tmuxExecutablePath() else {
            return
        }
        guard let app = GhosttyRuntime.shared.app else {
            Issue.record("GhosttyRuntime failed to create ghostty_app_t")
            return
        }

        let pane = Pane(kind: .terminal, currentDirectory: NSTemporaryDirectory())
        let sessionName = pane.persistentSessionName
        let view = GhosttyMetalView(app: app, pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        window.orderBack(nil)

        defer {
            view.dispose()
            window.close()
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: tmux)
            kill.arguments = ["kill-session", "-t", sessionName]
            kill.standardOutput = FileHandle.nullDevice
            kill.standardError = FileHandle.nullDevice
            try? kill.run()
            kill.waitUntilExit()
        }

        let surface = try #require(view.surface)
        var openedLinks: [String] = []
        view.linkState.openURLHandler = { rawURL, _, _ in
            openedLinks.append(rawURL)
            return true
        }

        // Wait for the tmux session and mouse capture to come online.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            GhosttyRuntime.shared.tick()
            if ghostty_surface_mouse_captured(surface) {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ghostty_surface_mouse_captured(surface))

        // Emit an OSC 8 hyperlink at the top-left of the pane.
        let targetURI = "file:///tmp/pilot-live-osc8-link.png"
        let emitCommand = "clear; printf '\\033]8;;\(targetURI)\\033\\\\Preview the panel\\033]8;;\\033\\\\\\n'"
        _ = await PersistentTerminalSession.sendLiteral(emitCommand, sessionName: sessionName)
        _ = await PersistentTerminalSession.sendKeys(["Enter"], sessionName: sessionName)

        // Probe across the top rows until the rendered OSC 8 hyperlink is hovered.
        var linkPoint: NSPoint?
        let hoverDeadline = ContinuousClock.now + .seconds(8)
        outer: while ContinuousClock.now < hoverDeadline {
            GhosttyRuntime.shared.tick()
            for rowOffset in stride(from: 6.0, through: 60.0, by: 6.0) {
                let candidate = NSPoint(x: 40, y: view.bounds.height - rowOffset)
                view.updateHoverLink(
                    surface: surface,
                    x: Double(candidate.x),
                    y: Double(view.bounds.height - candidate.y),
                    modifierFlags: [],
                    forceRefresh: true
                )
                GhosttyRuntime.shared.tick()
                if view.linkState.hoveredLinkURL == targetURI {
                    linkPoint = candidate
                    break outer
                }
            }
            try await Task.sleep(for: .milliseconds(80))
        }

        let hitPoint = try #require(linkPoint, "Expected Ghostty to detect hovered OSC 8 hyperlink through tmux")
        #expect(view.resolvedCursor === NSCursor.pointingHand)

        // Synthesize a plain single left click (no Command/Shift) on the hyperlink.
        let windowPoint = view.convert(hitPoint, to: nil)
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        view.mouseDown(with: down)
        view.mouseUp(with: up)
        GhosttyRuntime.shared.tick()

        #expect(openedLinks == [targetURI])

        // Plain single click on an empty non-link cell must not open a URL.
        let emptyWindowPoint = view.convert(NSPoint(x: 500, y: 20), to: nil)
        let emptyDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: emptyWindowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        let emptyUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: emptyWindowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.12,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 0
        ))
        view.mouseDown(with: emptyDown)
        view.mouseUp(with: emptyUp)
        GhosttyRuntime.shared.tick()

        #expect(openedLinks == [targetURI])
    }
}
