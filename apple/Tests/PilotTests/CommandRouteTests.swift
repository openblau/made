import Darwin
import Foundation
@testable import Pilot
import Testing

@MainActor @Suite("Commands routed to a Drone") struct CommandRouteTests {
    @Test func claudeCommandsRunOnTheDroneAndComeBack() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        world.mac.write("sub/here.txt", "from this mac")

        var result = try await world.claude("test -z \"$WHERE\" || exit 9; cat sub/here.txt; echo $COLORTERM; echo made >made.txt; cd sub; exit 3")
        #expect(result.output == "from this macthe drone\n" && result.code == 3)
        #expect(result.errors.contains("Commands now run on mini"))
        #expect(world.mac.read("made.txt") == "made\n")
        // The project is one lane, held on its Drone after the command ends.
        let lanes = world.router.lanes.lanes
        #expect(lanes.count == 1 && lanes.values.first?.name == "mini" && lanes.values.first?.running == 0)
        #expect(lanes.keys.first?.hasSuffix("/" + world.mac.root.lastPathComponent) == true)

        // Full paths, the folder Claude continues in, and separate errors.
        let root = world.mac.root.path
        result = try await world.claude("ls \(root)/made.txt; cat \(root)-other/x; cd \(root)/sub; echo oops >&2")
        #expect(result.output == "\(root)/made.txt\n" && result.code == 0 && result.folder == "\(root)/sub")
        #expect(result.errors.contains("\(root)-other/x") && result.errors.contains("oops") && !result.errors.contains("Commands now run"))

        // Deleted here means deleted there, before the next command runs.
        try FileManager.default.removeItem(at: world.mac.root.appendingPathComponent("made.txt"))
        result = try await world.claude("ls made.txt sub", in: "sub/..")
        #expect(result.code != 0 && result.output.contains("here.txt"))
    }

    @Test func largeOutputArrivesUnchanged() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let result = try await world.claude("echo $COLORTERM; i=0; while [ $i -lt 40000 ]; do echo \"$PWD/$i\"; i=$((i+1)); done")
        #expect(result.output == "the drone\n" + (0 ..< 40_000).map { "\(world.mac.root.path)/\($0)\n" }.joined())
    }

    @Test(arguments: ["git status --short; echo $COLORTERM", "cd sub && FOO=1 git log -1; echo $COLORTERM", "echo /tmp/claude-501/x; echo $COLORTERM"])
    func repositoryCommandsStayHere(_ command: String) async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        world.mac.write("sub/x", "x")
        #expect(try await world.claude(command).output.hasSuffix("this mac\n"))
    }

    @Test func hooksAndLocalPanesNeverLeaveThisMac() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        #expect(try await world.route(["echo $COLORTERM"]).output == "this mac\n")
        world.choose(nil)
        #expect(try await world.claude("echo $COLORTERM").output == "this mac\n")
        // Pilot has quit: it says so, and the terminal still works.
        world.choose("mini")
        world.router.stop()
        let result = try await world.claude("echo $COLORTERM; exit 4")
        #expect(result.output == "this mac\n" && result.code == 4 && result.errors.contains("Pilot isn't open"))
    }

    @Test func anUnreachableDroneIsAnErrorNotALocalRun() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        world.drone.isOffline = true
        let result = try await world.claude("echo ran >ran.txt; echo $COLORTERM")
        #expect(result.output.isEmpty && result.code == 1 && result.errors.contains("mini isn't connected"))
        #expect(world.mac.read("ran.txt") == nil)
    }

    @Test func stoppingACommandStopsItThereAndKeepsItsFiles() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        #expect(world.router.running.isEmpty)
        let process = try world.start(world.bash("echo $$ >pid.txt; exec sleep 300"))
        try await world.wait("the command to count as running") { world.router.running.values.map { $0 } == [1] }
        try await world.wait("the command") { world.copyFile("pid.txt") != nil }
        let id = try #require(pid_t(world.copyFile("pid.txt")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""))
        process.terminate()
        try await world.wait("its end") { kill(id, 0) != 0 }
        try await world.wait("its files") { world.mac.read("pid.txt") != nil }
    }

    @Test func commandsAtTheSameTimeShareOneCopy() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let commands = (0 ..< 4).map { index in
            Task { @MainActor in try await world.claude("sleep 0.\(index); echo \(index) >out\(index).txt; echo \(index)").output }
        }
        for (index, command) in commands.enumerated() { #expect(try await command.value == "\(index)\n") }
        for index in 0 ..< 4 { #expect(world.mac.read("out\(index).txt") == "\(index)\n") }
    }

    @Test func smartKeepsWorkingHereUntilTheCopyIsReady() async throws {
        let world = try RouteWorld(isSmart: true, delay: .milliseconds(150)); defer { world.shutDown() }
        world.mac.shell("head -c 80000000 /dev/urandom >asset.bin")
        var result = try await world.claude("echo $COLORTERM")
        #expect(result.output == "this mac\n" && result.errors.contains("Copying made to mini. Commands run on this Mac until it's there."))
        result = try await world.claude("echo $COLORTERM; echo made >made.txt")
        #expect(result.output == "this mac\n" && !result.errors.contains("Copying"))
        try await world.wait("the copy") { world.copyFile("asset.bin", exists: true) }
        for _ in 0 ..< 100 where !result.output.contains("the drone") {
            result = try await world.claude("echo $COLORTERM; cat made.txt")
        }
        #expect(result.output == "the drone\nmade\n" && result.errors.contains("Commands now run on mini"))
        world.drone.isOffline = true
        result = try await world.claude("echo $COLORTERM")
        #expect(result.output == "this mac\n" && result.code == 0 && result.errors.contains("mini isn't connected"))
    }

    @Test func aLargeCopyShowsProgressAndOutlivesTheCommand() async throws {
        let world = try RouteWorld(delay: .milliseconds(200)); defer { world.shutDown() }
        world.mac.shell("for i in 1 2 3; do head -c 30000000 /dev/urandom >$i.bin; done")
        let errors = Pipe()
        let process = try world.start(world.bash("echo ran >ran.txt"), errors: errors)
        let first = await Task.detached { String(decoding: errors.fileHandleForReading.availableData, as: UTF8.self) }.value
        #expect(first.hasPrefix("[Pilot] Copying made to mini: ") && first.contains("% of 90 MB"))
        process.terminate()
        try await world.wait("the copy") { world.copyFile("3.bin", exists: true) }
        #expect(world.copyFile("ran.txt") == nil && world.mac.read("ran.txt") == nil)
        #expect(try await world.claude("ls").output == "1.bin\n2.bin\n3.bin\n")
        #expect(world.drone.received < 95_000_000)
    }

    /// A real zsh prompt with the user's own startup file.
    @Test func typedCommandsFollowTheMenu() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        world.mac.write("sub/x", "x")
        let home = world.folder.deletingLastPathComponent().appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let setup = "MINE=yes; COLORTERM='this mac'; export COLORTERM; HISTFILE=$HOME/history; SAVEHIST=100; HISTSIZE=100; setopt INC_APPEND_HISTORY\n"
        try Data(setup.utf8).write(to: home.appendingPathComponent(".zshrc"))
        let shell = Process(), keys = Pipe(), screen = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        shell.arguments = ["-q", "/dev/null", "/bin/zsh", "-i"]
        shell.currentDirectoryURL = world.mac.root
        shell.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "TERM": "xterm", "SHELL": "/bin/zsh", "TMPDIR": NSTemporaryDirectory()]
            .merging(CommandRouteTools.environment(paneID: world.pane, folder: world.folder, base: ["SHELL": "/bin/zsh"])) { $1 }
        shell.standardInput = keys
        shell.standardOutput = screen
        screen.fileHandleForReading.readabilityHandler = { if $0.availableData.isEmpty { $0.readabilityHandler = nil } }
        try shell.run()
        defer { shell.terminate() }
        func type(_ line: String, makes file: String, _ text: String) async throws {
            // Keys typed during a routed command belong to that command.
            try await world.wait("the prompt") { world.router.isIdle }
            try await Task.sleep(for: .milliseconds(300))
            try keys.fileHandleForWriting.write(contentsOf: Data((line + "\r").utf8))
            try await world.wait("\(line)") { world.mac.read(file) == text }
        }
        try await type("cd sub; print $MINE $ZDOTDIR >../a.txt", makes: "a.txt", "yes\n")
        try await type("sh -c 'echo \"$COLORTERM\" >b.txt; test -t 0 && echo tty >>b.txt'", makes: "sub/b.txt", "the drone\ntty\n")
        // A folder change on the Drone carries over, as does the exit code.
        try await type("cd .. && sh -c 'echo x >g.txt; exit 6'", makes: "g.txt", "x\n")
        try await type("print $? $PWD >c.txt", makes: "c.txt", "6 \(world.mac.root.path)\n")
        try await type("X=1; FOO=2 sh -c 'echo $FOO$COLORTERM >>e.txt'; print $X >>e.txt", makes: "e.txt", "2this mac\n1\n")
        try await type("FOO=3 sh -c 'echo $FOO$COLORTERM >f.txt'", makes: "f.txt", "3the drone\n")
        world.choose(nil)
        try await type("sh -c 'echo $COLORTERM >d.txt'", makes: "d.txt", "this mac\n")
        let history = try String(contentsOf: home.appendingPathComponent("history"), encoding: .utf8)
        #expect(history.contains("cd .. && sh -c 'echo x >g.txt; exit 6'") && !history.contains("@mini"))
    }

    @Test func classifiesProgramsInsideShellControlFlow() {
        #expect(!ShellTokenizer.requiresMac("touch started; until [ -e go ]; do sleep 0.05; done"))
        #expect(ShellTokenizer.requiresMac("while [ -e go ]; do git status; done"))
        #expect(ShellTokenizer.requiresMac("[ab]* --version"))
        #expect(!ShellTokenizer.requiresMac("grep 'git' file"))
        // Quoted local program names and arguments route to the Drone.
        #expect(!ShellTokenizer.requiresMac(#"rg "open" src/"#))
        #expect(!ShellTokenizer.requiresMac(#"echo "code more man""#))
        #expect(!ShellTokenizer.requiresMac(#"rg $'it\'s open\ngit' src/"#))
        #expect(!ShellTokenizer.requiresMac(#"cat <<< "git status""#))
        #expect(!ShellTokenizer.requiresMac("i=0; while [ $i -lt 10 ]; do i=$((i+1)); echo $i; done"))
        #expect(!ShellTokenizer.requiresMac("echo $(uname -m)"))
        #expect(!ShellTokenizer.requiresMac("env -u FOO BAR=1 xargs -I {} echo 'git' {}"))
        // Command-position local programs stay on Pilot across wrappers, pipes, subshells, and substitutions.
        #expect(ShellTokenizer.requiresMac("$'git' status"))
        #expect(ShellTokenizer.requiresMac("env -u FOO BAR=1 git status"))
        #expect(ShellTokenizer.requiresMac("command -p gh pr list"))
        #expect(ShellTokenizer.requiresMac("time ssh prod"))
        #expect(ShellTokenizer.requiresMac("nohup claude --version"))
        #expect(ShellTokenizer.requiresMac("exec -a custom codex"))
        #expect(ShellTokenizer.requiresMac("xargs -I {} git add {}"))
        #expect(ShellTokenizer.requiresMac("echo hi | (cd sub && security find-generic-password)"))
        #expect(ShellTokenizer.requiresMac("echo $(git rev-parse HEAD)"))
        #expect(ShellTokenizer.requiresMac("echo `git rev-parse HEAD`"))
        #expect(ShellTokenizer.requiresMac("bash -o pipefail -c 'git status'"))
        #expect(ShellTokenizer.requiresMac("diff <(cat a) <(git show HEAD:a)"))
    }

    @Test func zshIntegrationEliminatesMktempAndStty() {
        #expect(!CommandRouteTools.zsh.contains("mktemp"))
        #expect(!CommandRouteTools.zsh.contains("/bin/stty"))
        #expect(CommandRouteTools.zsh.contains("zf_rm"))
    }

    @Test func warmExecRoutesAndForwardsSIGWINCHWithPixelsAndFallsBackCleanly() async throws {
        let warm = try RouteWorld(supportsWarmExec: true); defer { warm.shutDown() }
        warm.mac.write("sub/here.txt", "warm-body")
        let res = try await warm.claude("cat sub/here.txt; echo $COLORTERM; echo created > warm.txt; exit 2")
        #expect(res.output == "warm-bodythe drone\n" && res.code == 2)
        #expect(warm.mac.read("warm.txt") == "created\n")
        let moved = try await warm.claude("cd sub")
        #expect(moved.code == 0 && moved.folder == "\(warm.mac.root.path)/sub")

        // Real SIGWINCH -> "W" (rows, cols, xpixel, ypixel) -> remote PTY TIOCSWINSZ.
        var master: Int32 = -1, slave: Int32 = -1
        var initialWin = winsize(ws_row: 28, ws_col: 92, ws_xpixel: 920, ws_ypixel: 560)
        try #require(openpty(&master, &slave, nil, nil, &initialWin) == 0)
        defer { close(master); close(slave) }
        let ptyScript = """
        python3 -u -c '
        import fcntl, signal, struct, termios, time
        def show():
            r, c, xp, yp = struct.unpack("HHHH", fcntl.ioctl(0, termios.TIOCGWINSZ, b"\\0"*8))
            print(f"SZ:{r}x{c}:{xp}x{yp}", flush=True)
        done = False
        def on_winch(sig, frame):
            global done
            show()
            done = True
        signal.signal(signal.SIGWINCH, on_winch)
        show()
        t = time.time() + 5.0
        while not done and time.time() < t:
            time.sleep(0.01)
        '
        """
        let proc = Process()
        proc.executableURL = warm.folder.appendingPathComponent("bin/pilot-route")
        proc.arguments = ["--tty", ptyScript]
        proc.currentDirectoryURL = warm.mac.root
        proc.environment = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh", "COLORTERM": "this mac",
                            "PILOT_PANE": warm.pane.uuidString.lowercased(), "HOME": warm.mac.root.deletingLastPathComponent().path]
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle
        try proc.run()

        let masterHandle = FileHandle(fileDescriptor: master, closeOnDealloc: false)
        let accumulator = OutputAccumulator()
        masterHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { accumulator.append(chunk) }
        }
        defer { masterHandle.readabilityHandler = nil }
        try await warm.wait("initial PTY size") { accumulator.text.contains("SZ:28x92:920x560") }

        var resizedWin = winsize(ws_row: 44, ws_col: 130, ws_xpixel: 1300, ws_ypixel: 880)
        try #require(ioctl(master, TIOCSWINSZ, &resizedWin) == 0)
        _ = kill(proc.processIdentifier, SIGWINCH)
        try await warm.wait("resized PTY size") { accumulator.text.contains("SZ:44x130:1300x880") }
        try await warm.wait("process exit") { !proc.isRunning }
        #expect(proc.terminationStatus == 0)
    }

    @Test func gitRootCacheServesRepeatLookupsAndInvalidatesOnChange() async throws {
        let world = try RouteWorld(supportsWarmExec: true); defer { world.shutDown() }
        let root1 = try await world.router.server.resolveGitRoot(of: world.mac.root.path)
        let root2 = try await world.router.server.resolveGitRoot(of: world.mac.root.path)
        #expect(root1 == world.mac.root.path && root2 == world.mac.root.path)
        #expect(await world.router.server.rootCacheMisses == 1)
        #expect(await world.router.server.rootCacheHits == 1)

        // Mutating a subdirectory (nested git init) changes directory mtime and invalidates cache.
        let nested = world.mac.root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        _ = try await world.router.server.resolveGitRoot(of: nested.path)
        let missesBefore = await world.router.server.rootCacheMisses
        try await Task.sleep(for: .milliseconds(20))
        LocalProject.shell("git init -q", in: nested)
        let nestedRoot = try await world.router.server.resolveGitRoot(of: nested.path)
        #expect(nestedRoot == nested.path)
        #expect(await world.router.server.rootCacheMisses > missesBefore)
    }

    @Test func warmCopyRegistersInDroneWorktreeRegistryAndHoldsLeasesAcrossConcurrentPanes() async throws {
        let registryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-wt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: registryURL) }
        let registry = DroneWorktreeRegistry(fileURL: registryURL)
        let droneID = UUID()

        let world = try RouteWorld(supportsWarmExec: true, droneID: droneID) { directory, tip, id in
            let key = DroneEnvironmentPolicy.workspaceUUID(directory.standardizedFileURL.path).uuidString.lowercased()
            _ = try await registry.recordSync(workspaceId: key, droneHostname: "mini.local", tip: tip,
                                              preserveActiveJobId: true, droneId: id, plane: .chatSync)
        }
        defer { world.shutDown() }

        // First command registers warm copy in DroneWorktreeRegistry.
        let r1 = try await world.claude("echo first > f1.txt; echo ok")
        #expect(r1.code == 0 && r1.output == "ok\n")
        let key = DroneEnvironmentPolicy.workspaceUUID(world.mac.root.standardizedFileURL.path).uuidString.lowercased()
        let recorded = try #require(try await registry.record(for: key))
        #expect(recorded.droneId == droneID && recorded.plane == .chatSync)

        // Concurrent panes targeting the same copy must not reset files under a running command.
        let first = Task { @MainActor in
            try await world.claude("echo alive > live.txt; touch started; until [ -e release ]; do sleep 0.02; done; cat live.txt")
        }
        try await world.wait("first command running") { world.copyFile("started") != nil }
        // Edit a local file while pane 1 is running; pane 2's begin() must NOT reset the remote tree!
        world.mac.write("local-edit.txt", "pending")
        let second = try await world.claude("test -f live.txt && echo shared-ok")
        #expect(second.code == 0 && second.output == "shared-ok\n")
        world.touchCopy("release")
        let firstResult = try await first.value
        #expect(firstResult.code == 0 && firstResult.output == "alive\n")
        #expect(world.mac.read("live.txt") == "alive\n")
    }

    @Test func anAgentsCommandOutlivesPilotWithNothingLostOrRepeated() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let output = Pipe(), errors = Pipe()
        let process = try world.start(world.bash("echo one; touch started; until [ -e go ]; do sleep 0.05; done; echo two >two.txt; echo two"),
                                      output: output, errors: errors)
        try await world.wait("the command") { world.copyFile("started") != nil }
        world.restartPilot()
        try await world.wait("the new Pilot to take the command") { world.router.running.values.map { $0 } == [1] }
        world.touchCopy("go")
        let result = await world.collect(process, output: output, errors: errors)
        #expect(result.output == "one\ntwo\n" && result.code == 0)
        #expect(world.mac.read("two.txt") == "two\n")
        #expect(world.commandRecords.isEmpty && world.router.running.isEmpty)
    }

    @Test func typedKeysReachACommandAcrossARestart() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let keys = Pipe(), screen = world.folder.appendingPathComponent("screen")
        FileManager.default.createFile(atPath: screen.path, contents: nil)
        let process = try world.start(["--tty", "IFS= read -r a; echo A$a; IFS= read -r b; echo B$b"],
                                      input: keys, output: try FileHandle(forWritingTo: screen))
        try keys.fileHandleForWriting.write(contentsOf: Data("1\n".utf8))
        func shown() -> String { (try? String(contentsOf: screen, encoding: .utf8)) ?? "" }
        try await world.wait("the first line") { shown().contains("A1") }
        world.restartPilot()
        try await world.wait("the new Pilot to take the command") { world.router.running.values.map { $0 } == [1] }
        try keys.fileHandleForWriting.write(contentsOf: Data("2\n".utf8))
        try await world.wait("the command to finish") { !process.isRunning }
        #expect(process.terminationStatus == 0)
        #expect(shown().components(separatedBy: "A1").count == 2 && shown().components(separatedBy: "B2").count == 2)
    }

    @Test func aNewShellContinuesACommandItsTerminalLeft() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let process = try world.start(["--tty", "touch started; until [ -e go ]; do sleep 0.05; done; echo late >late.txt; echo late"])
        try await world.wait("the command") { world.copyFile("started") != nil }
        world.router.stop()
        try await Task.sleep(for: .milliseconds(300))
        // The terminal closes while Pilot is closed.
        kill(process.processIdentifier, SIGHUP)
        try await world.wait("the terminal to close") { !process.isRunning }
        world.restartPilot()
        let token = try #require(world.commandRecords.first?.split(separator: ".").dropLast().last.map(String.init))
        let shell = Pipe(), errors = Pipe()
        let resumed = try world.start(["--tty", "--resume", token], output: shell, errors: errors)
        try await world.wait("the first shell to take the command") { world.isHeld(token) }
        // A second shell in the same pane leaves it to the first.
        let otherOutput = Pipe(), otherErrors = Pipe()
        let other = await world.collect(try world.start(["--tty", "--resume", token], output: otherOutput, errors: otherErrors),
                                        output: otherOutput, errors: otherErrors)
        #expect(other.code == 0 && other.output.isEmpty)
        world.touchCopy("go")
        let result = await world.collect(resumed, output: shell, errors: errors)
        #expect(result.output.contains("late") && result.code == 0 && result.errors.contains("Continuing a command"))
        #expect(world.mac.read("late.txt") == "late\n" && world.commandRecords.isEmpty)
    }

    @Test func aCommandStoppedWhilePilotIsClosedEndsWhenItOpens() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        let process = try world.start(world.bash("echo $$ >pid.txt; touch started; exec sleep 300"))
        try await world.wait("the command") { world.copyFile("started") != nil }
        let id = try #require(pid_t(world.copyFile("pid.txt")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""))
        world.router.stop()
        try await Task.sleep(for: .milliseconds(300))
        process.terminate()
        try await world.wait("the stop to be noted") { !process.isRunning }
        #expect(kill(id, 0) == 0)
        world.restartPilot()
        try await world.wait("the command to end") { kill(id, 0) != 0 }
        try await world.wait("its files") { world.mac.read("pid.txt") != nil && world.commandRecords.isEmpty }
    }

    @Test func pathsAreRewrittenAcrossChunksAndOnlyAsWholeNames() {
        let text = "/a/made /a/made/x /a/made-2 /a/made.bak /a/made. /a/mad"
        #expect(PathRewriter.rewrite(text, [("/a/made", "/b")]) == "/b /b/x /a/made-2 /a/made.bak /b. /a/mad")
        for size in 1 ... 9 {
            var rewriter = PathRewriter([("/w/copy-1", "/a/made")]), result = Data(), rest = Data("x/w/copy-1/y /w/copy /w/copy-1".utf8)
            while !rest.isEmpty {
                result += rewriter.rewrite(Data(rest.prefix(size)))
                rest = Data(rest.dropFirst(size))
            }
            result += rewriter.rewrite(Data(), isLast: true)
            #expect(String(decoding: result, as: UTF8.self) == "x/a/made/y /w/copy /a/made")
        }
    }

    @Test func optInGitignoredOverlaysSyncWithoutDirtyingGitIndex() async throws {
        let world = try RouteWorld(); defer { world.shutDown() }
        world.mac.write(".gitignore", ".env\n.env.secret\n")
        world.mac.write(".droneinclude", "# opt-in overlays\n.env\n../escape\n")
        world.mac.write(".env", "OVERLAY_VALUE=synced\n")
        world.mac.write(".env.secret", "MUST_STAY_LOCAL=1\n")

        let result = try await world.claude("cat .env; test ! -e .env.secret && echo excluded; echo 'UPDATED=1' >> .env")
        #expect(result.code == 0)
        #expect(result.output == "OVERLAY_VALUE=synced\nexcluded\n")
        #expect(world.mac.read(".env") == "OVERLAY_VALUE=synced\nUPDATED=1\n")
        let status = world.mac.shell("git status --porcelain")
        #expect(!status.contains(".env"))
    }
}

@MainActor private final class RouteWorld {
    struct Result { var output = "", errors = "", code: Int32 = 0, folder: String? }

    let mac: LocalProject
    let drone: LocalDrone
    let folder: URL
    let pane = UUID()
    private(set) var router: CommandRouter
    private let target: CommandRouteTarget

    init(
        isSmart: Bool = false,
        supportsWarmExec: Bool = false,
        delay: Duration = .zero,
        droneID: UUID = UUID(),
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)? = nil
    ) throws {
        let mac = try LocalProject(name: "made"), drone = try LocalDrone(supportsWarmExec: supportsWarmExec, delay: delay)
        self.mac = mac
        self.drone = drone
        // Short, because a socket's path has to fit in 104 bytes.
        folder = URL(fileURLWithPath: "/private/tmp/pilot-route-\(UUID().uuidString.prefix(8))/p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = CommandRouteTarget(id: droneID, name: "mini", isSmart: isSmart, endpoint: drone.endpoint)
        self.target = target
        self.recordSync = recordSync
        router = Self.router(folder: folder, mac: mac, target: target, recordSync: recordSync)
        try router.start()
        choose("mini")
    }

    private let recordSync: (@Sendable (URL, String, UUID) async throws -> Void)?

    private static func router(
        folder: URL, mac: LocalProject, target: CommandRouteTarget,
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)? = nil
    ) -> CommandRouter {
        CommandRouter(folder: folder, environment: ["PATH": "/usr/bin:/bin", "HOME": mac.root.deletingLastPathComponent().path],
                      endpoint: { _ in target.endpoint }, recordSync: recordSync, decide: { _, _ in .drone(target) })
    }

    /// Pilot quits and opens again; commands running on the Drone carry on.
    func restartPilot() {
        router.stop()
        router = Self.router(folder: folder, mac: mac, target: target, recordSync: recordSync)
        try? router.start()
    }

    var commandRecords: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("commands").path)) ?? []).filter { $0.hasSuffix(".json") }
    }

    /// A shell has taken the command, as `pilot-route` marks it.
    func isHeld(_ token: String) -> Bool {
        let descriptor = open(folder.appendingPathComponent("commands/\(token).lock").path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    func touchCopy(_ name: String) {
        if let copy { FileManager.default.createFile(atPath: copy.appendingPathComponent(name).path, contents: Data()) }
    }

    func choose(_ name: String?) { router.setDestination(name, paneID: pane) }

    func shutDown() {
        router.stop()
        drone.shutDown()
        mac.remove()
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    /// What Claude Code passes its wrapper for a Bash tool call.
    func bash(_ command: String, record: String = "/dev/null") -> [String] {
        ["source /Users/x/.claude/shell-snapshots/snapshot-zsh-abc.sh 2>/dev/null || true && { setopt NO_EXTENDED_GLOB; } >/dev/null 2>&1 "
            + "|| true && eval \(DroneShellCommand.quoted(command)) < /dev/null && pwd -P >| \(record)"]
    }

    func claude(_ command: String, in subfolder: String = "") async throws -> Result {
        let record = folder.appendingPathComponent("cwd-\(UUID().uuidString)")
        var result = try await route(bash(command, record: record.path), in: subfolder)
        result.folder = (try? String(contentsOf: record, encoding: .utf8))?.trimmingCharacters(in: .newlines)
        return result
    }

    func route(_ arguments: [String], in subfolder: String = "") async throws -> Result {
        let output = Pipe(), errors = Pipe()
        return await collect(try start(arguments, in: subfolder, output: output, errors: errors), output: output, errors: errors)
    }

    func collect(_ process: Process, output: Pipe, errors: Pipe) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let group = DispatchGroup()
                nonisolated(unsafe) var problems = Data()
                DispatchQueue.global().async(group: group) { problems = errors.fileHandleForReading.readDataToEndOfFile() }
                let text = output.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: Result(
                    output: String(decoding: text, as: UTF8.self), errors: String(decoding: problems, as: UTF8.self), code: process.terminationStatus
                ))
            }
        }
    }

    func start(_ arguments: [String], in subfolder: String = "", input: Pipe? = nil, output: Any = Pipe(), errors: Pipe = Pipe()) throws -> Process {
        let process = Process()
        process.executableURL = folder.appendingPathComponent("bin/pilot-route")
        process.arguments = arguments
        process.currentDirectoryURL = mac.root.appendingPathComponent(subfolder)
        process.environment = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh", "COLORTERM": "this mac", "PILOT_PANE": pane.uuidString.lowercased(),
                               "HOME": mac.root.deletingLastPathComponent().path]
        process.standardInput = input ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        return process
    }

    func copyFile(_ name: String) -> String? { copy.flatMap { LocalProject.read($0, name) } }
    func copyFile(_ name: String, exists: Bool) -> Bool {
        copy.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(name).path) } == exists
    }

    private var copy: URL? {
        let chats = drone.workspace.appendingPathComponent("pilot-chats")
        return try? FileManager.default.contentsOfDirectory(at: chats, includingPropertiesForKeys: nil).first
    }

    func wait(_ what: String, _ condition: () -> Bool) async throws {
        // A busy Mac can take many times as long as usual.
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition(), "Timed out waiting for \(what)")
    }
}

private final class OutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
}
