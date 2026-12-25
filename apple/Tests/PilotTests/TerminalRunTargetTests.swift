import AppKit
import Darwin
import GhosttyKit
import Metal
import Testing
@testable import Pilot

@Suite("Terminal run targets", .serialized)
@MainActor
struct TerminalRunTargetTests {
    private func candidate(
        _ name: String, connected: Bool = true, status: DroneMachineStatus? = .idle, hasProject: Bool = false,
        project: TimeInterval? = nil, used: TimeInterval? = nil, rank: Int = .max
    ) -> DroneSmartCandidate {
        DroneSmartCandidate(id: UUID(), name: name, isConnected: connected, status: status, hasProject: hasProject,
                            lastUsedForProject: project.map(Date.init(timeIntervalSince1970:)),
                            lastUsed: used.map(Date.init(timeIntervalSince1970:)), fleetRank: rank)
    }

    @Test("Smart prefers a free Drone, then the project, then recent use, then speed")
    func smartOrdering() {
        func pick(_ candidates: DroneSmartCandidate...) -> String? {
            // The answer must not depend on registry order.
            let forward = DroneSmartCandidate.choose(from: candidates)
            #expect(forward == DroneSmartCandidate.choose(from: candidates.reversed()))
            return forward?.name
        }
        #expect(pick(candidate("busy", status: .busy, hasProject: true), candidate("free")) == "free")
        #expect(pick(candidate("recent", used: 900), candidate("synced", hasProject: true)) == "synced")
        #expect(pick(candidate("recent", used: 900), candidate("project", project: 10, used: 10)) == "project")
        #expect(pick(candidate("older", used: 5, rank: 0), candidate("newer", used: 9, rank: 4)) == "newer")
        #expect(pick(candidate("slow", rank: 3), candidate("fast", rank: 1)) == "fast")
        #expect(pick(candidate("b"), candidate("a")) == "a")
        // A worker without fleet heartbeats is usable, and a busy one is a last resort.
        #expect(pick(candidate("legacy", status: nil), candidate("syncing", status: .syncing)) == "legacy")
        #expect(pick(candidate("busy", status: .busy)) == "busy")
        #expect(pick(candidate("offline", connected: false), candidate("draining", status: .draining)) == nil)
    }

    @Test("Usage history is bounded and separates projects")
    func usageHistory() {
        var history = DroneUsageHistory()
        let drone = UUID()
        for index in 0..<(DroneUsageHistory.maximumProjects + 5) {
            history.record(droneID: drone, project: "/p/\(index)", at: Date(timeIntervalSince1970: Double(index)))
        }
        #expect(history.projects.count == DroneUsageHistory.maximumProjects)
        #expect(history.lastUsed(drone, project: "/p/0") == nil)
        #expect(history.lastUsed(drone, project: "/p/68") == Date(timeIntervalSince1970: 68))
        #expect(history.lastUsed(drone) == Date(timeIntervalSince1970: 68))
    }

    @Test("Agent prompts reach the shell as one literal argument")
    func agentCommands() throws {
        let prompt = "fix it's $HOME `id` \"now\"\t!\nsecond\u{3} line"
        let launch = ChatAgent.claude.terminalCommand(prompt: prompt)
        #expect(launch.includesPrompt)
        let shell = Process()
        let output = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-f", "-c", "claude() { printf '%s|%s' $# \"$1\" }; " + launch.command]
        shell.standardOutput = output
        try shell.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()
        #expect(text == "1|fix it's $HOME `id` \"now\"    !\nsecond line")

        #expect(ChatAgent.gemini.terminalCommand(prompt: "hi").command == "agy -i 'hi'")
        #expect(ChatAgent.codex.terminalCommand(prompt: "--help").command == "codex ' --help'")
        #expect(ChatAgent.kimi.terminalCommand(prompt: "hi") == ("kimi", false))
        #expect(ChatAgent.claude.terminalCommand(prompt: " \n") == ("claude", false))
        #expect(DroneShellCommand.enterProject(rootPath: "/a/it's") == "[ -d './it'\"'\"'s' ] && cd './it'\"'\"'s'")
        #expect(DroneShellCommand.enterProject(rootPath: "/a/b\rrm") == nil)
        #expect(DroneShellCommand.enterProject(rootPath: nil) == nil)
    }

    @Test("Moving a terminal parks the local session and starts a new Drone shell each time")
    func movingTerminal() async throws {
        let suite = "TerminalRunTargetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let droneID = UUID()
        let provider = TerminalSessionProvider { _ in nil }
        let pane = Pane(kind: .terminal)
        #expect(pane.runTarget == .local)
        #expect(TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults) == pane.id)
        let local = try #require(provider.session(for: pane) as? LocalTerminalSession)

        #expect(pane.moveTerminal(to: .drone(droneID: droneID, name: "mini"), provider: provider, defaults: defaults))
        #expect(pane.runTarget == .drone(droneID))
        #expect(pane.terminalDestination.droneName == "mini")
        #expect(TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        #expect(provider.session(for: pane).identity.ownership.droneID == droneID)
        let first = TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults)
        #expect(first != pane.id)

        pane.terminalRemoteSessionIDRaw = UUID().uuidString
        #expect(!pane.moveTerminal(to: .drone(droneID: droneID), provider: provider, defaults: defaults))
        #expect(pane.moveTerminal(to: .drone(droneID: UUID(), name: "other"), provider: provider, defaults: defaults))
        #expect(pane.terminalDestination.remoteSessionID == nil)
        #expect(TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        #expect(TerminalRunTargetStore.requestID(paneID: pane.id, defaults: defaults) != first)

        #expect(pane.moveTerminal(to: .local, provider: provider, defaults: defaults))
        #expect(pane.runTarget == .local && pane.terminalDestinationRaw == nil)
        #expect(!TerminalRunTargetStore.hasParkedLocalSession(paneID: pane.id, defaults: defaults))
        let returned = try #require(provider.session(for: pane) as? LocalTerminalSession)
        #expect(returned.persistentSessionName == local.persistentSessionName)
    }

    @Test("The menu lists Local, Smart, then every Drone")
    func menuContents() throws {
        let store = DroneStore.isolated()
        _ = try store.addManual(name: "mini-a", host: "192.0.2.1", port: "7777")
        _ = try store.addManual(name: "mini-b", host: "192.0.2.2", port: "7777")
        var picked: TerminalRunTarget?
        let button = DroneRunTargetButton(store: store, workspace: { nil }, selection: { .local }, onPick: { picked = $0 })
        let items = button.targetItems()
        #expect(items.map(\.title) == ["Local", "Smart — No Drone Available", "", "mini-a — Offline", "mini-b — Offline"])
        #expect(items[0].state == .on && items[1].state == .off)
        #expect(items.compactMap { $0 as? ShellMenuItem }.map { $0.validateMenuItem($0) } == [true, false, false, false])
        (items[0] as? ShellMenuItem)?.perform()
        #expect(picked == .local)
        #expect(button.itemTitle(at: 0) == "Local")
    }

    @Test("The terminal toolbar asks for its full width even while its field is hidden")
    func toolbarRecoversItsField() throws {
        let toolbar = TerminalFastCommandToolbarView(pane: Pane(kind: .terminal))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 36))
        host.addSubview(toolbar)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        let narrow = toolbar.widthAnchor.constraint(equalToConstant: 110)
        NSLayoutConstraint.activate([narrow, toolbar.heightAnchor.constraint(equalToConstant: 36)])
        host.layoutSubtreeIfNeeded()
        let field = try #require(toolbar.arrangedSubviews.first)
        let target = try #require(toolbar.arrangedSubviews.compactMap { $0 as? DroneRunTargetButton }.first)
        #expect(field.isHidden && !target.isHidden && !target.showsTitle)
        narrow.isActive = false
        #expect(toolbar.fittingSize.width > 400)
        host.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        #expect(!field.isHidden && target.showsTitle)
    }

    @Test("The bridge carries bytes unchanged both ways and reports the far end closing")
    func bridgeRoundTrip() async throws {
        let bridge = try DroneTerminalBridge()
        defer { bridge.close() }
        let path = try #require(bridge.command.split(separator: "'").last.map(String.init))
        let directory = (path as NSString).deletingLastPathComponent
        let mode = try FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        // Written before anything connects, so it must be held.
        let bytes = Data((0...255).map { UInt8($0) })
        bridge.write(bytes)
        let client = Process()
        let input = Pipe(), output = Pipe()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-U", path]
        client.standardInput = input
        client.standardOutput = output
        try client.run()
        #expect(try output.fileHandleForReading.read(upToCount: 256) == bytes)
        try input.fileHandleForWriting.write(contentsOf: bytes)
        #expect(await bridge.readInput() == bytes)
        #expect(!FileManager.default.fileExists(atPath: directory))
        client.terminate()
        #expect(await bridge.readInput() == nil)
        #expect(bridge.isClosed)
    }

    @Test("A Drone pane renders and drives a full-screen program at its own size")
    func liveRemoteSurface() async throws {
        guard MTLCreateSystemDefaultDevice() != nil, let tmux = PersistentTerminalSession.tmuxExecutablePath(),
              let app = GhosttyRuntime.shared.app else { return }
        let client = try TmuxDroneClient(tmux: tmux)
        defer { client.shutDown() }
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: client.droneID, name: "mini"))
        var surfaceView: GhosttyMetalView?
        let controller = DroneTerminalViewController(pane: pane, provider: provider, makeSurface: { command in
            surfaceView = GhosttyMetalView(app: app, pane: pane, remoteCommand: command)
            return surfaceView
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.orderBack(nil)
        defer { controller.closePane(); window.close() }
        controller.updatePresentation(isActive: true, isSelected: true)
        window.layoutIfNeeded()

        let view = try #require(surfaceView)
        let state = { @MainActor in
            let labels = controller.view.subviews.flatMap(\.subviews).compactMap { ($0 as? NSTextField)?.stringValue }
            let size = ghostty_surface_size(view.surface!)
            return "\(labels) surface \(size.columns)x\(size.rows) worker \(client.grid) \(Self.text(view).debugDescription)"
        }
        // The worker's screen was drawn before this surface connected.
        try await wait("shell prompt", state) { Self.text(view).contains("ready$") }
        let size = ghostty_surface_size(view.surface!)
        try await wait("remote grid", state) { client.grid.columns == size.columns && client.grid.rows == size.rows }

        view.insertText("less -X \(client.fixturePath)", replacementRange: NSRange(location: NSNotFound, length: 0))
        // Return goes around the surface, so wait for the typed text to land.
        // One unwrapped row shows that both ends agree on the width.
        try await wait("typed command", state) { Self.text(view).contains("ready$ less -X \(client.fixturePath)") }
        _ = await provider.session(for: pane).send(.enter)
        try await wait("first page", state) { Self.text(view).contains("line 1\n") }
        #expect(!Self.text(view).contains("line 400"))
        view.insertText("G", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait("last page", state) { Self.text(view).contains("line 400") }
        // Escape sequences are interpreted, never shown.
        #expect(!Self.text(view).contains("[?") && !Self.text(view).contains("\u{1B}"))

        window.setContentSize(NSSize(width: 520, height: 300))
        window.layoutIfNeeded()
        try await wait("resize", state) {
            let next = ghostty_surface_size(view.surface!)
            return next.columns < size.columns && client.grid.columns == next.columns && client.grid.rows == next.rows
        }
        #expect(pane.currentDirectory.isEmpty)
    }

    @Test("A Drone that denies terminals shows how to allow them, then its terminal once allowed")
    func deniedTerminal() async throws {
        guard MTLCreateSystemDefaultDevice() != nil, let tmux = PersistentTerminalSession.tmuxExecutablePath(),
              let app = GhosttyRuntime.shared.app else { return }
        let client = try TmuxDroneClient(tmux: tmux)
        defer { client.shutDown() }
        client.deniesTerminals = true
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: client.droneID, name: "mini"))
        var surfaceView: GhosttyMetalView?
        let command = DroneStore.autoPairCommand(token: "secret-token")
        let controller = DroneTerminalViewController(pane: pane, provider: provider, setupCommand: { command },
                                                     accessRetryInterval: .milliseconds(200), makeSurface: {
            surfaceView = GhosttyMetalView(app: app, pane: pane, remoteCommand: $0)
            return surfaceView
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.orderBack(nil)
        defer { controller.closePane(); window.close() }
        controller.updatePresentation(isActive: true, isSelected: true)
        let help = { @MainActor in controller.view.subviews.compactMap { $0 as? DroneTerminalAccessView }.first }
        try await wait("access help") { help() != nil }
        let view = try #require(surfaceView)
        // The local helper's "Last login" line must not pass for the Drone's.
        #expect(view.superview?.alphaValue == 0)
        for width in [760.0, 320] {
            window.setContentSize(NSSize(width: width, height: 420))
            window.layoutIfNeeded()
            let shown = try #require(help())
            #expect(controller.view.bounds.contains(shown.frame))
            #expect(abs(controller.view.bounds.width - width) < 1, "\(controller.view.bounds.width) for \(width)")
            let frames = shown.arrangedSubviews.map { $0.alignmentRect(forFrame: $0.frame) }
            #expect(frames.allSatisfy { shown.bounds.insetBy(dx: -1, dy: -1).contains($0) }, "\(frames) in \(shown.bounds)")
        }
        let text = try #require(help()).arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(text.contains { $0.hasSuffix("drone setup --yes --enroll ••••••") })
        #expect(!text.contains { $0.contains("secret-token") })
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        help()?.copyCommand(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == command)

        // Nobody clicks Reconnect: the pane notices by itself.
        client.deniesTerminals = false
        try await wait("terminal") { help() == nil && view.superview?.alphaValue == 1 && Self.text(view).contains("ready$") }
        #expect(!Self.text(view).contains("Last login"))
    }

    @Test("Handing a chat to a Drone starts its agent in the project with the whole draft")
    func agentHandoff() async throws {
        guard let tmux = PersistentTerminalSession.tmuxExecutablePath() else { return }
        let suite = "TerminalRunTargetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = try TmuxDroneClient(tmux: tmux)
        defer { client.shutDown() }
        let provider = TerminalSessionProvider { _ in client }
        let workspace = Workspace(name: "orbit")
        workspace.setRootPath("/Users/someone/orbit web")
        let chat = workspace.addPane(kind: .agentChat, side: .right)
        let draft = "fix it's $HOME;\nthen `id` & stop;"
        let result = await DroneRunTargets.openAgent(
            .claude, draft: draft, on: (client.droneID, "mini"), isSmart: true, in: workspace, beside: chat,
            provider: provider, defaults: defaults
        )
        #expect(result == .success(true))
        let terminal = try #require(workspace.panes.first { $0.kind == .terminal && $0.terminalDestination.kind == .drone })
        #expect(terminal.terminalDestination.droneID == client.droneID)
        #expect(TerminalRunTargetStore.isSmart(paneID: terminal.id, defaults: defaults))
        #expect(DroneUsageHistory.load(defaults: defaults).lastUsed(client.droneID, project: workspace.effectiveRootPath) != nil)
        try await wait("agent start") { client.agentLaunch != nil }
        #expect(client.agentLaunch == "orbit web|1|" + draft)
    }

    private static func text(_ view: GhosttyMetalView) -> String {
        guard let surface = view.surface else { return "" }
        let size = ghostty_surface_size(surface)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                                          x: UInt32(max(1, size.columns) - 1), y: UInt32(max(1, size.rows) - 1)),
            rectangle: false
        )
        var result = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &result) else { return "" }
        defer { ghostty_surface_free_text(surface, &result) }
        return result.text.map { String(cString: $0) } ?? ""
    }

    private func wait(_ what: String, _ context: () -> String = { "" }, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what): \(context())")
                throw CancellationError()
            }
            GhosttyRuntime.shared.tick()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Stands in for a worker: a tmux client on a PTY whose output is recorded from
/// the start and replayed from the attach cursor, as `DroneTerminalEngine` does.
private final class TmuxDroneClient: DroneTerminalClient, @unchecked Sendable {
    let droneID = UUID()
    let fixturePath: String
    /// The worker's workspace folder. It holds one project and a stand-in agent.
    private let root: URL
    /// Folder, argument count, and first argument the stand-in agent received.
    var agentLaunch: String? { try? String(contentsOf: root.appendingPathComponent("launch"), encoding: .utf8) }
    private let sessionID = UUID()
    private let tmux: String
    private let socket = "pilot-test-\(UUID().uuidString.prefix(8))"
    private let lock = NSLock()
    private var master: Int32 = -1
    private var records: [DroneOutputBody] = []
    private var handler: (@Sendable (DroneOutputBody) -> Bool)?
    private var next = Int.max
    private var storedGrid: (columns: UInt16, rows: UInt16) = (80, 24)
    private var storedDenial = false
    var deniesTerminals: Bool {
        get { lock.withLock { storedDenial } }
        set { lock.withLock { storedDenial = newValue } }
    }
    var grid: (columns: UInt16, rows: UInt16) { lock.withLock { storedGrid } }

    init(tmux: String) throws {
        self.tmux = tmux
        fixturePath = NSTemporaryDirectory() + socket + ".txt"
        try (1...400).map { "line \($0)" }.joined(separator: "\n").write(toFile: fixturePath, atomically: true, encoding: .utf8)
        root = URL(fileURLWithPath: NSTemporaryDirectory() + socket, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("orbit web"), withIntermediateDirectories: true)
        let agent = root.appendingPathComponent("claude")
        try """
        #!/bin/sh
        printf '%s|%s|%s' "$(basename "$PWD")" $# "$1" > '\(root.path)/launch.tmp'
        mv '\(root.path)/launch.tmp' '\(root.path)/launch'
        """.write(to: agent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agent.path)
        try run(["-f", "/dev/null", "new-session", "-d", "-s", "t", "-x", "80", "-y", "24", "-c", root.path,
                 "env PS1='ready$ ' PATH='\(root.path)':\"$PATH\" /bin/sh",
                 ";", "set-option", "status", "off", ";", "set-option", "mouse", "on"])
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        var arguments = [tmux, "-L", socket, "attach-session", "-t", "t"].map { (text: String) in strdup(text) } + [nil]
        var environment = ["TERM=xterm-256color", "LANG=en_US.UTF-8", "HOME=\(NSHomeDirectory())"]
            .map { (text: String) in strdup(text) } + [nil]
        let child = forkpty(&master, nil, nil, &size)
        if child == 0 {
            // As in `DronePTY`: a blocked SIGWINCH would hide every resize.
            var unblocked = sigset_t()
            sigemptyset(&unblocked)
            sigprocmask(SIG_SETMASK, &unblocked, nil)
            execve(arguments[0], &arguments, &environment)
            _exit(127)
        }
        guard child > 0 else { throw POSIXError(.ECHILD) }
        Thread.detachNewThread { [self] in pump() }
    }

    func shutDown() {
        try? run(["kill-server"])
        try? FileManager.default.removeItem(atPath: fixturePath)
        try? FileManager.default.removeItem(at: root)
    }

    private func pump() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(master, &buffer, buffer.count)
            guard count > 0 else { return }
            lock.withLock {
                let offset = records.last.map { $0.offset + UInt64($0.data.count) } ?? 0
                records.append(DroneOutputBody(sequence: UInt64(records.count), offset: offset,
                                               data: Data(buffer[0..<count]), isFinal: false))
                deliverLocked()
            }
        }
    }

    private func deliverLocked() {
        guard let handler else { return }
        while next < records.count {
            _ = handler(records[next])
            next += 1
        }
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    func createTerminal(workingDirectory: String?, generation: UInt64, requestID: UUID) async throws -> UUID {
        if deniesTerminals { throw DroneRemoteTerminalError.remote(code: "unauthorized") }
        return sessionID
    }
    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {}
    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        lock.withLock { next = Int(cursor.sequence); deliverLocked() }
    }
    func setOutputHandler(_ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
                          for reference: DroneTerminalSessionReference) async {
        lock.withLock { self.handler = handler; next = Int.max }
    }
    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        _ = data.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
    }
    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, UInt(TIOCSWINSZ), &size)
        lock.withLock { storedGrid = (columns, rows) }
    }
    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity { .idle }
    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? { nil }
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {
        // The same tmux command as `DroneTmux.sendLiteralAndEnter`.
        try run(["send-keys", "-l", "-t", "t", "--", command, ";", "send-keys", "-t", "t", "Enter"])
    }
    func interrupt(_ reference: DroneTerminalSessionReference) async throws {}
    func detach(_ reference: DroneTerminalSessionReference) async throws {}
    func close(_ reference: DroneTerminalSessionReference) async throws {}
}
