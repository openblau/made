import AppKit
import XCTest
@testable import Pilot

@MainActor
final class TerminalSessionTests: XCTestCase {
    func testExplicitPaneFocusTargetsTheRequestedInput() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let previous = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let target = NSTextField(frame: NSRect(x: 0, y: 120, width: 200, height: 24))
        window.contentView?.addSubview(previous)
        window.contentView?.addSubview(target)
        XCTAssertTrue(window.makeFirstResponder(previous))

        TerminalPaneInputFocus.move(to: target, in: window)

        XCTAssertTrue(window.firstResponder === target.currentEditor())
        XCTAssertFalse(window.firstResponder === previous)
    }

    func testDisconnectedDroneClearsPreviousInputWithoutConnecting() {
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID()))
        let controller = DroneTerminalViewController(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { controller.closePane(); window.close() }
        window.contentView?.addSubview(controller.view)
        let previous = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(previous)
        XCTAssertTrue(window.makeFirstResponder(previous))

        // Loading the native view leaves it disconnected; activation is the
        // only operation that restores a session or starts network activity.
        controller.focusPaneInput()

        XCTAssertFalse(window.firstResponder === previous)
        XCTAssertNil(window.firstResponder as? NSTextView)
    }

    func testNativePaneRecoversInitialFailureAndRetainsOutputAcrossReplacement() async throws {
        let droneID = UUID()
        let remoteID = UUID()
        let slot = NativeTerminalClientSlot()
        let provider = TerminalSessionProvider { _ in slot.client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID))
        let controller = DroneTerminalViewController(pane: pane, provider: provider)
        defer { controller.closePane() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(controller.view)
        let input = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "terminal.remote-command"
        })
        let output = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let send = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Send" })
        let retry = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Reconnect" })
        let labels = views.compactMap { $0 as? NSTextField }
        controller.updatePresentation(isActive: true, isSelected: false)
        try await waitForNativeTerminal { labels.contains { $0.stringValue.hasPrefix("Unavailable:") } }
        XCTAssertFalse(input.isEnabled)
        XCTAssertFalse(retry.isHidden)

        let first = TerminalFakeDroneClient(droneID: droneID, remoteID: remoteID)
        slot.client = first
        NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: droneID)
        try await waitForNativeTerminal { input.isEnabled }
        XCTAssertTrue(retry.isHidden)
        first.emit("recovered", sequence: 0, offset: 0)
        try await waitForNativeTerminal { output.string == "recovered" }
        output.setSelectedRange(NSRange(location: 1, length: 3))

        let replacement = TerminalFakeDroneClient(droneID: droneID, remoteID: remoteID)
        slot.client = replacement
        NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: droneID)
        try await waitForNativeTerminal { input.isEnabled }
        replacement.emit(" again", sequence: 1, offset: 9)
        try await waitForNativeTerminal { output.string == "recovered again" }
        XCTAssertEqual(output.selectedRange(), NSRange(location: 1, length: 3))
        XCTAssertEqual(pane.terminalDestination.remoteSessionID, remoteID)
        XCTAssertEqual(replacement.createCount, 0)
        input.stringValue = "echo fixture"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
        send.performClick(nil)
        try await waitForNativeTerminal { replacement.receivedInput == Data("echo fixture\r".utf8) }
        XCTAssertTrue(input.stringValue.isEmpty)

        controller.updatePresentation(isActive: false, isSelected: false)
        XCTAssertFalse(input.isEnabled)
        replacement.emit(" hidden", sequence: 2, offset: 15)
        await Task.yield()
        XCTAssertEqual(output.string, "recovered again")
        controller.updatePresentation(isActive: true, isSelected: false)
        try await waitForNativeTerminal { input.isEnabled && output.string == "recovered again hidden" }

        controller.closePane()
        XCTAssertFalse(input.isEnabled)
        first.emit("stale", sequence: 3, offset: 22)
        replacement.emit(" closed", sequence: 3, offset: 22)
        NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: droneID)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(input.isEnabled)
        XCTAssertEqual(output.string, "recovered again hidden")
    }

    private func waitForNativeTerminal(
        timeout: Duration = .seconds(3),
        message: @autoclosure () -> String = "Native terminal did not reach the expected state",
        _ predicate: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), message())
    }

    func testLegacyPaneDefaultsToLocalDestination() {
        let pane = Pane(kind: .terminal)
        XCTAssertEqual(pane.terminalDestination, .local)
        XCTAssertTrue(pane.terminalSession is LocalTerminalSession)
        XCTAssertEqual(
            TerminalDestination.restored(kindRaw: nil, droneIDRaw: nil, remoteSessionIDRaw: nil),
            .local
        )
    }

    func testMalformedPersistedDestinationIsRecoverablyInvalid() {
        let destination = TerminalDestination.restored(
            kindRaw: "drone",
            droneIDRaw: "not-a-uuid",
            remoteSessionIDRaw: nil
        )
        XCTAssertEqual(destination.kind, .invalid)
        XCTAssertFalse(destination.isValid)
    }

    func testMalformedNonlocalDestinationNeverCreatesGhosttySurface() {
        let pane = Pane(kind: .terminal)
        pane.terminalDestinationRaw = TerminalDestinationKind.local.rawValue
        pane.terminalDroneIDRaw = UUID().uuidString
        let controller = TerminalPaneViewController(pane: pane)
        defer { controller.closePane() }

        _ = controller.view

        XCTAssertFalse(pane.terminalDestination.isValid)
        XCTAssertNil(GhosttyMetalView.view(for: pane.id))
        let labels = controller.view.subviews.compactMap { $0 as? NSTextField }
        XCTAssertTrue(labels.contains { $0.stringValue.contains("destination is invalid") })
    }

    func testLiveSessionCannotMoveToAnotherDestination() {
        let provider = TerminalSessionProvider()
        let pane = Pane(kind: .terminal)
        let original = provider.session(for: pane)
        XCTAssertTrue(original is LocalTerminalSession)

        pane.terminalDestinationRaw = TerminalDestinationKind.drone.rawValue
        pane.terminalDroneIDRaw = UUID().uuidString
        let changed = provider.session(for: pane)
        let unavailable = changed as? UnavailableTerminalSession
        XCTAssertEqual(unavailable?.failure, .destinationChanged)
        guard case .unavailable(let failure)? = unavailable?.bootstrap(workingDirectory: nil) else {
            return XCTFail("Expected an unavailable bootstrap")
        }
        XCTAssertEqual(failure, .destinationChanged)
    }

    func testRemoteRestoreAdoptsStableSessionAndReconnectGeneration() async throws {
        let droneID = UUID()
        let remoteID = UUID()
        let client = TerminalFakeDroneClient(droneID: droneID, remoteID: remoteID)
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(
            kind: .terminal,
            terminalDestination: .drone(droneID: droneID)
        )

        let restoration = try await provider.restore(pane: pane)
        XCTAssertEqual(restoration.remoteSessionID, remoteID)
        XCTAssertEqual(pane.terminalDestination.remoteSessionID, remoteID)
        XCTAssertEqual(client.attachCount, 1)

        let first = provider.session(for: pane)
        let reconnected = provider.reconnect(pane: pane)
        XCTAssertEqual(
            reconnected.identity.generation,
            first.identity.generation + 1
        )
        XCTAssertNotEqual(first.identity.runtimeCacheKey, reconnected.identity.runtimeCacheKey)
        try await provider.restore(pane: pane)
        XCTAssertEqual(client.createCount, 1)
        XCTAssertEqual(client.attachCount, 2)
    }

    func testCollapsedDroneFastCommandRestoresItsOwnSessionBeforeRunning() async throws {
        let droneID = UUID()
        let remoteID = UUID()
        let client = TerminalFakeDroneClient(droneID: droneID, remoteID: remoteID)
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID, remoteSessionID: remoteID))
        pane.isCollapsed = true
        TerminalFastCommandStore.setCommand("  bun dev  ", for: pane.id)
        defer { TerminalFastCommandStore.removeCommand(for: pane.id) }
        let command = try XCTUnwrap(TerminalFastCommand(pane: pane))
        let ran = await command.run(using: provider)
        XCTAssertTrue(ran)
        XCTAssertEqual(client.createCount, 0)
        XCTAssertEqual(client.attachCount, 1)
        XCTAssertEqual(client.fastCommand?.0, "bun dev")
        XCTAssertEqual(client.fastCommand?.1.sessionID, remoteID)
        XCTAssertTrue(client.receivedInput.isEmpty)
        XCTAssertTrue(pane.isCollapsed)
    }

    func testResizeCoordinatorSkipsSupersededDimensions() async {
        let coordinator = DroneTerminalResizeCoordinator()
        let started = TerminalResizeGate()
        let finish = TerminalResizeGate()
        var applied: [DroneResizeBody] = []
        let older = DroneResizeBody(columns: 80, rows: 24)
        let superseded = DroneResizeBody(columns: 100, rows: 30)
        let newest = DroneResizeBody(columns: 132, rows: 43)
        coordinator.resize {
            applied.append(older)
            await started.open()
            await finish.wait()
        }
        await started.wait()
        coordinator.resize { applied.append(superseded) }
        coordinator.resize { applied.append(newest) }

        await finish.open()
        await coordinator.waitForIdle()

        XCTAssertEqual(applied, [older, newest])
    }

    func testLocalCompanionInputDoesNotRequireTmux() async {
        var inputs: [TerminalSessionInput] = []
        let session = LocalTerminalSession(
            identity: TerminalSessionIdentity(
                paneID: UUID(), ownership: TerminalDestination.local.ownership, generation: 1
            ),
            persistentSessionName: "pilot-unavailable-\(UUID().uuidString)",
            companionInput: { input in
                inputs.append(input)
                return true
            }
        )

        let inserted = await session.sendCompanion(.literal("companion-ok"))
        let entered = await session.sendCompanion(.enter)

        XCTAssertTrue(inserted)
        XCTAssertTrue(entered)
        XCTAssertEqual(inputs, [.literal("companion-ok"), .enter])
    }

    func testCollapsedFastCommandStartsAndRestartsWithoutOpeningTerminal() async throws {
        guard let tmux = Self.tmuxExecutablePath() else { throw XCTSkip("tmux is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Fast Command \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        defer { TerminalFastCommandStore.removeCommand(for: id) }
        let command = "printf 'run\\n' >> runs && sleep 60"
        do {
            let original = Pane(kind: .terminal)
            original.id = id
            let editor = TerminalFastCommandToolbarField(pane: original)
            editor.field.stringValue = command
            editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }

        // A restored hidden pane has no field, Ghostty view or running shell yet.
        let pane = Pane(kind: .terminal, currentDirectory: root.path)
        pane.id = id
        pane.isCollapsed = true
        let name = pane.persistentSessionName
        defer {
            _ = try? Self.runTmux(tmux, ["kill-session", "-t", "=\(name)"])
            TerminalSessionProvider.shared.invalidate(paneID: id, session: pane.terminalSession)
        }
        let actions = TerminalFastCommandToolbarActions(pane: pane)
        // In Pilot the pane strip owns the action target for the life of its button.
        defer { withExtendedLifetime(actions) {} }
        var stage = "waiting for button action"
        actions.onRunStage = { stage = $0 }
        actions.orientation = .vertical
        actions.usesGlassCircles = true
        let play = try XCTUnwrap(actions.subviews.first { $0.accessibilityIdentifier() == "terminal.fast-command.play" } as? NSButton)
        XCTAssertTrue(play.isEnabled)
        XCTAssertEqual(play.toolTip, "Run \(command)")
        XCTAssertNotEqual(try Self.runTmux(tmux, ["has-session", "-t", "=\(name)"]), 0)
        let output = root.appendingPathComponent("runs")
        func runs() -> String? { try? String(contentsOf: output, encoding: .utf8) }
        func startFailure() -> String {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["display-message", "-p", "-t", "=\(name):", "#{pane_current_command}|#{pane_current_path}"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "Play failed to launch tmux" }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let fields = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
            let cwdMatches = fields.last.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == root.resolvingSymlinksInPath() } ?? false
            let exists = (try? Self.runTmux(tmux, ["has-session", "-t", "=\(name)"])) == 0
            let saved = TerminalFastCommandStore.executableCommand(for: id) == command
            return "Play didn't start the saved command (stage=\(stage), exists=\(exists), saved=\(saved), tmux=\(process.terminationStatus), foreground=\(fields.first ?? ""), cwdMatches=\(cwdMatches), marker=\(runs() != nil), enabled=\(play.isEnabled))"
        }
        play.performClick(nil)
        try await waitForNativeTerminal(timeout: .seconds(30), message: startFailure()) {
            runs() == "run\n" && play.isEnabled
        }
        guard runs() == "run\n" else { return }
        // The shell writes the marker before handing the foreground to sleep.
        // Wait for that handoff, as the UI does before showing Restart.
        let deadline = ContinuousClock.now + .seconds(5)
        while await PersistentTerminalSession.liveForegroundActivity(sessionName: name) != .running {
            guard ContinuousClock.now < deadline else { return XCTFail("The first command never became active") }
            try await Task.sleep(for: .milliseconds(50))
        }
        play.performClick(nil)
        try await waitForNativeTerminal(timeout: .seconds(10), message: "Restart didn't rerun the command") {
            runs() == "run\nrun\n" && play.isEnabled
        }
        XCTAssertTrue(pane.isCollapsed)
        XCTAssertNil(GhosttyMetalView.view(for: id))
        XCTAssertEqual(TerminalFastCommandToolbarField(pane: pane).field.stringValue, command)
    }

    func testLocalSessionRetainsTmuxBootstrapInputActivityDirectoryAndClose() async throws {
        guard let tmux = Self.tmuxExecutablePath() else { throw XCTSkip("tmux is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionName = "pilot-test-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let session = LocalTerminalSession(
            identity: TerminalSessionIdentity(
                paneID: UUID(), ownership: TerminalDestination.local.ownership, generation: 1
            ),
            persistentSessionName: sessionName
        )
        guard case .local(let bootstrap) = session.bootstrap(workingDirectory: root.path) else {
            return XCTFail("Expected a local bootstrap")
        }
        XCTAssertTrue(bootstrap?.contains(sessionName) == true)
        XCTAssertTrue(bootstrap?.contains(root.path) == true)
        // The fixture needs a real input prompt. A runner's login shell can
        // still be initializing its line editor when new-session returns.
        XCTAssertEqual(try Self.runTmux(tmux, [
            "new-session", "-d", "-s", sessionName, "-c", root.path,
            "-e", "PROMPT_COMMAND=: > .ready; unset PROMPT_COMMAND",
            "/bin/bash", "--noprofile", "--norc", "-i"
        ]), 0)
        var closed = false
        defer {
            if !closed { _ = try? Self.runTmux(tmux, ["kill-session", "-t", sessionName]) }
        }
        let output = root.appendingPathComponent("tmux.txt")

        try await waitForNativeTerminal(timeout: .seconds(10), message: "tmux input prompt did not become ready") {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".ready").path)
        }
        let inserted = await session.send(.literal("printf tmux-ok > tmux.txt"))
        let entered = await session.send(.enter)
        XCTAssertTrue(inserted)
        XCTAssertTrue(entered)
        try await waitForNativeTerminal(timeout: .seconds(10), message: "tmux output did not arrive") {
            FileManager.default.fileExists(atPath: output.path)
        }
        let activity = await session.foregroundActivity(unavailableActivity: .running)
        XCTAssertEqual(activity, .idle)
        let listing = try await ProcessRunner.run(ProcessInvocation(
            executableURL: URL(fileURLWithPath: tmux),
            arguments: ["list-panes", "-a", "-F", "#{session_name}\\t#{pane_pid}\\t#{cursor_flag}\\t#{window_active}\\t#{pane_active}"],
            timeout: .seconds(2)
        ))
        let parsed = PersistentTerminalSession.parsePaneRuntimes(listing.standardOutputString)
        XCTAssertNotNil(parsed[sessionName])
        let runtimes = await PersistentTerminalSession.loadAllPaneRuntimes(executable: URL(fileURLWithPath: tmux))
        XCTAssertNotNil(runtimes?[sessionName])
        try await waitForNativeTerminal(timeout: .seconds(10), message: "tmux cwd did not converge") {
            session.currentDirectorySnapshot() != nil
        }
        XCTAssertEqual(
            session.currentDirectorySnapshot().map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            },
            root.resolvingSymlinksInPath().standardizedFileURL.path
        )
        closed = await session.close()
        XCTAssertTrue(closed)
        XCTAssertNotEqual(try Self.runTmux(tmux, ["has-session", "-t", sessionName]), 0)
    }

    /// Runs the bootstrap exactly as Ghostty does on macOS (`bash -c "exec -l
    /// <command>"` on a pty) with a leaked NO_COLOR, then checks one client
    /// creates a configured session in a quoted directory and a second client
    /// attaches to it instead of creating another.
    func testBootstrapCommandCreatesThenAttachesOneConfiguredSession() async throws {
        guard let tmux = Self.tmuxExecutablePath() else { throw XCTSkip("tmux is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pilot boot's \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionName = "pilot-test-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let command = try XCTUnwrap(PersistentTerminalSession.bootstrapCommand(sessionName: sessionName, workingDirectory: root.path))
        XCTAssertFalse(command.hasPrefix("exec "), "Ghostty already prefixes exec -l")
        defer { _ = try? Self.runTmux(tmux, ["kill-session", "-t", sessionName]) }

        func launchClient() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", "/bin/bash", "--noprofile", "--norc", "-c", "exec -l \(command)"]
            var environment = ProcessInfo.processInfo.environment
            environment["NO_COLOR"] = "1"
            environment["TERM"] = "xterm-256color"
            environment.removeValue(forKey: "TMUX")
            process.environment = environment
            process.standardInput = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        func tmuxOutput(_ arguments: [String]) async throws -> String {
            let result = try await ProcessRunner.run(ProcessInvocation(
                executableURL: URL(fileURLWithPath: tmux), arguments: arguments, timeout: .seconds(2)
            ))
            return result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let first = try launchClient()
        defer { if first.isRunning { first.terminate() } }
        try await waitForNativeTerminal(timeout: .seconds(10), message: "bootstrap never created the session") {
            (try? Self.runTmux(tmux, ["has-session", "-t", sessionName])) == 0
        }
        try await waitForNativeTerminal(timeout: .seconds(10), message: "first client never attached") {
            Self.clientCount(tmux, sessionName) == 1
        }
        let status = try await tmuxOutput(["show-options", "-t", sessionName, "-v", "status"])
        let mouse = try await tmuxOutput(["show-options", "-t", sessionName, "-v", "mouse"])
        let colorTerm = try await tmuxOutput(["show-environment", "-t", sessionName, "COLORTERM"])
        // show-environment exits 1 when the variable is absent altogether.
        let noColor = (try? await tmuxOutput(["show-environment", "-t", sessionName, "NO_COLOR"])) ?? ""
        let path = try await tmuxOutput(["display-message", "-p", "-t", sessionName, "#{pane_current_path}"])
        let clientFeatures = try await tmuxOutput(["list-clients", "-t", sessionName, "-F", "#{client_termfeatures}"])
        XCTAssertEqual(status, "off")
        XCTAssertEqual(mouse, "on")
        XCTAssertEqual(colorTerm, "COLORTERM=truecolor")
        XCTAssertTrue(noColor.isEmpty || noColor == "-NO_COLOR", "NO_COLOR leaked into the session: \(noColor)")
        XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path)
        XCTAssertTrue(
            clientFeatures.contains("hyperlinks"),
            "Expected tmux client to enable OSC 8 hyperlinks, got: \(clientFeatures)"
        )

        let second = try launchClient()
        defer { if second.isRunning { second.terminate() } }
        try await waitForNativeTerminal(timeout: .seconds(10), message: "second client never attached") {
            Self.clientCount(tmux, sessionName) == 2
        }
        let sessions = try await tmuxOutput(["list-sessions", "-F", "#{session_name}"])
        XCTAssertEqual(sessions.split(separator: "\n").filter { $0 == sessionName }.count, 1)
    }

    private static func tmuxExecutablePath() -> String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private static func clientCount(_ executable: String, _ sessionName: String) -> Int {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["list-clients", "-t", sessionName, "-F", "#{client_name}"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").count
    }

    private static func runTmux(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func testMissingDroneClientNeverUsesLocalSession() {
        let droneID = UUID()
        let provider = TerminalSessionProvider { _ in nil }
        let pane = Pane(
            kind: .terminal,
            terminalDestination: .drone(droneID: droneID)
        )
        let session = provider.session(for: pane)
        XCTAssertEqual(
            (session as? UnavailableTerminalSession)?.failure,
            .droneUnavailable(droneID)
        )
        XCTAssertFalse(session is LocalTerminalSession)
    }

    func testRemoteSessionSanitizesControlSequencesWhilePreservingWireCursorAndSplitUTF8() async throws {
        let droneID = UUID()
        let remoteID = UUID()
        let client = TerminalFakeDroneClient(droneID: droneID, remoteID: remoteID)
        let identity = TerminalSessionIdentity(
            paneID: UUID(),
            ownership: TerminalDestination.drone(droneID: droneID).ownership,
            generation: 1
        )
        let session = DroneTerminalSession(identity: identity, remoteSessionID: remoteID, client: client)
        _ = try await session.restore(workingDirectory: nil)

        let rawCollected = TerminalRawDataCollector()
        session.setRawOutputHandler { rawCollected.append($0) }

        // Chunk 0: starts an OSC 52 read query split across chunk 0 and chunk 1, plus OSC 7 and safe SGR.
        let chunk0 = Data("\u{1B}[32mok\u{1B}]52;c;".utf8)
        let chunk1 = Data("?\u{1B}\\\u{1B}]7;file:///etc\u{07}\u{1B}[6n".utf8)
        // Chunk 2 & 3: split 3-byte UTF-8 '✓' ([0xE2, 0x9C] + [0x93]) followed by reset SGR.
        let chunk2 = Data([0xE2, 0x9C])
        let chunk3 = Data([0x93] + Array("\u{1B}[0m".utf8))

        client.emitData(chunk0, sequence: 0, offset: 0)
        client.emitData(chunk1, sequence: 1, offset: UInt64(chunk0.count))
        client.emitData(chunk2, sequence: 2, offset: UInt64(chunk0.count + chunk1.count))
        client.emitData(chunk3, sequence: 3, offset: UInt64(chunk0.count + chunk1.count + chunk2.count))

        let expectedWireBytes = UInt64(chunk0.count + chunk1.count + chunk2.count + chunk3.count)
        XCTAssertEqual(session.resumeState.cursor, DroneTerminalCursor(sequence: 4, offset: expectedWireBytes))
        XCTAssertEqual(session.visibleContents(), "\u{1B}[32mok✓\u{1B}[0m")
        let expectedDisplay = Data("\u{1B}[32mok✓\u{1B}[0m".utf8)
        try await waitForNativeTerminal { rawCollected.data == expectedDisplay }
    }
}

private final class TerminalResizeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func open() async {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            opened = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume()
    }

    func wait() async {
        _ = await withCheckedContinuation { continuation in
            lock.withLock {
                if opened {
                    continuation.resume()
                } else {
                    self.continuation = continuation
                }
            }
        }
    }
}

private final class TerminalFakeDroneClient: DroneTerminalClient, @unchecked Sendable {
    let droneID: UUID
    private let remoteID: UUID
    private(set) var createCount = 0
    private(set) var attachCount = 0
    private let outputLock = NSLock()
    private var outputHandler: (@Sendable (DroneOutputBody) -> Bool)?
    private var inputBytes = Data()
    private(set) var fastCommand: (String, DroneTerminalSessionReference)?
    var receivedInput: Data { outputLock.withLock { inputBytes } }

    func setOutputHandler(_ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
                          for reference: DroneTerminalSessionReference) async {
        outputLock.withLock { outputHandler = handler }
    }

    func emit(_ text: String, sequence: UInt64, offset: UInt64) {
        emitData(Data(text.utf8), sequence: sequence, offset: offset)
    }

    func emitData(_ data: Data, sequence: UInt64, offset: UInt64) {
        let handler = outputLock.withLock { outputHandler }
        _ = handler?(DroneOutputBody(sequence: sequence, offset: offset, data: data, isFinal: false))
    }

    init(droneID: UUID, remoteID: UUID) {
        self.droneID = droneID
        self.remoteID = remoteID
    }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID
    ) async throws -> UUID {
        createCount += 1
        return remoteID
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {
        attachCount += 1
    }

    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        outputLock.withLock { inputBytes.append(data) }
    }
    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity {
        .idle
    }
    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? { nil }
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {
        guard attachCount > 0 else { throw TerminalSessionFailure.remoteSessionMissing }
        fastCommand = (command, reference)
    }
    func interrupt(_ reference: DroneTerminalSessionReference) async throws {}
    func detach(_ reference: DroneTerminalSessionReference) async throws {}
    func close(_ reference: DroneTerminalSessionReference) async throws {}
}

private final class NativeTerminalClientSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TerminalFakeDroneClient?
    var client: TerminalFakeDroneClient? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class TerminalRawDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    var data: Data { lock.withLock { storage } }
    func append(_ chunk: Data) { lock.withLock { storage.append(chunk) } }
}
