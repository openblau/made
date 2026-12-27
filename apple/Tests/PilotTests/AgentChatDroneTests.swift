import Foundation
@testable import Pilot
import Testing

/// Runs real shell commands, Git, and scripted agents in two throwaway
/// "Macs": this one and a Drone with its own home and workspace folders.
@MainActor
@Suite("Agent chat on a Drone", .serialized)
struct AgentChatDroneTests {
    // MARK: Pipe

    @Test("A pipe puts chunks in order and survives a dropped connection without losing bytes")
    func pipe() async throws {
        let drone = try LocalDrone()
        defer { drone.shutDown() }
        let pipe = try await DronePipe.open("while read -r l; do echo \"got $l\"; head -c 200000 /dev/zero | tr '\\0' x; echo; done", endpoint: drone.endpoint)
        var received = Data()
        for round in 1...4 {
            try await pipe.write(Data("round \(round)\n".utf8))
            while received.count < round * 200_013 { received.append(try #require(try await pipe.read())) }
            if round < 4 { drone.reconnect() }
        }
        let lines = String(decoding: received, as: UTF8.self).split(separator: "\n")
        #expect(lines.count == 8 && lines[6] == "got round 4" && lines[7].count == 200_000)
        await pipe.close()
        await #expect(throws: DronePipe.Failure.closed) { try await pipe.write(Data("x".utf8)) }
        let output = try await DronePipe.output(of: "head -c 5; exit 3", input: Data("hello and more".utf8), endpoint: drone.endpoint)
        #expect(String(decoding: output, as: UTF8.self) == "hello")
        await #expect(throws: DronePipe.Failure.tooMuchOutput) {
            _ = try await DronePipe.output(of: "yes", limit: 100_000, endpoint: drone.endpoint)
        }
        await #expect(throws: DronePipe.Failure.timedOut) {
            _ = try await DronePipe.output(of: "sleep 60", timeout: .milliseconds(300), endpoint: drone.endpoint)
        }
    }

    // MARK: Project

    @Test("The project goes over with uncommitted files, and the Drone's changes come back")
    func projectRoundTrip() async throws {
        let drone = try LocalDrone()
        defer { drone.shutDown() }
        let mac = try LocalProject(name: "orbit web")
        defer { mac.remove() }
        mac.write("sub/kept.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n")
        mac.write(".gitignore", ".env\nbuild/\n")
        mac.write("gone.txt", "old")
        mac.write("tracked.env", "a")
        mac.git("add -A && git commit -qm files && git checkout -qb feature")
        mac.write(".env", "SECRET")
        mac.write("new file.txt", "untracked")
        mac.write("staged.txt", "staged")
        mac.git("add staged.txt")
        let before = mac.git("status --porcelain && git rev-parse HEAD && git stash list")

        let sync = try await mac.sync(drone)
        #expect(try await sync.pull() == .init())
        try await sync.push()
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        #expect(sync.folder.hasPrefix("pilot-chats/orbit-web-"))
        #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent(".env").path))
        #expect(LocalProject.read(copy, "new file.txt") == "untracked")
        #expect(LocalProject.shell("git branch --show-current; git log --oneline | wc -l; git status --porcelain", in: copy)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } == ["feature", "1", "?? \"new file.txt\"", "?? staged.txt"])

        // Both sides work on the project, on different lines of one file.
        LocalProject.shell("""
        sed -i '' 's/^9$/nine/' sub/kept.txt; rm gone.txt; printf made >remote.txt; printf '\\0\\1' >image.bin
        mkdir -p build && echo out >build/o; chmod +x staged.txt; ln -s remote.txt link
        """, in: copy)
        mac.write("sub/kept.txt", "one\n2\n3\n4\n5\n6\n7\n8\n9\n")
        #expect(try await sync.pull() == .init())
        #expect(mac.read("sub/kept.txt") == "one\n2\n3\n4\n5\n6\n7\n8\nnine\n")
        #expect(mac.read("gone.txt") == nil && mac.read("remote.txt") == "made" && mac.read("build/o") == nil)
        #expect(mac.read(".env") == "SECRET")
        #expect(FileManager.default.isExecutableFile(atPath: mac.root.appendingPathComponent("staged.txt").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: mac.root.appendingPathComponent("link").path) == "remote.txt")
        #expect(before.hasSuffix(mac.git("rev-parse HEAD && git stash list")))
        #expect(mac.git("diff --cached --name-only") == "staged.txt\n")

        // Later turns send only what changed; the Drone's ignored files stay.
        mac.write("remote.txt", "edited here")
        _ = try await sync.pull()
        try await sync.push()
        #expect(LocalProject.read(copy, "remote.txt") == "edited here" && LocalProject.read(copy, "build/o") == "out\n")
        #expect(LocalProject.read(copy, "sub/kept.txt")?.hasPrefix("one\n") == true)
        try await sync.removeCopy()
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(mac.git("for-each-ref refs/blau").isEmpty)
    }

    @Test("A file changed on both sides keeps this Mac's version and sets the other aside")
    func projectConflict() async throws {
        let drone = try LocalDrone()
        defer { drone.shutDown() }
        let mac = try LocalProject(name: "p")
        defer { mac.remove() }
        for name in ["clash.txt", "edited.txt", "plain.txt"] { mac.write(name, "start\n") }
        mac.git("add -A && git commit -qm files")
        let sync = try await mac.sync(drone)
        try await sync.push()
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        LocalProject.shell("echo drone >clash.txt; rm edited.txt; echo fine >plain.txt; git commit -qam 'Agent work'", in: copy)
        mac.write("clash.txt", "mine\n")
        mac.write("edited.txt", "mine too\n")
        let changes = try await sync.pull()
        #expect(changes.conflicts == ["clash.txt", "edited.txt"])
        #expect(mac.read("clash.txt") == "mine\n" && mac.read("edited.txt") == "mine too\n" && mac.read("plain.txt") == "fine\n")
        #expect(mac.git("show \(try #require(changes.conflictCommit)):clash.txt") == "drone\n")
        #expect(changes.commits == 1)
        #expect(mac.git("log -1 --format=%s \(try #require(changes.commitsRef))") == "Agent work\n")
        // Neither is reported again, and this Mac's version is sent next.
        #expect(try await sync.pull() == .init())
        try await sync.push()
        #expect(LocalProject.read(copy, "clash.txt") == "mine\n")
        #expect(LocalProject.shell("git log -1 --format=%s", in: copy) == "Agent work\n")
        #expect(try await sync.pull() == .init())
    }

    @Test("A missing or half-written copy never deletes files here, and unsaved work is never removed there")
    func projectInterrupted() async throws {
        let drone = try LocalDrone()
        defer { drone.shutDown() }
        let mac = try LocalProject(name: "p")
        defer { mac.remove() }
        mac.write("a.txt", "a")
        mac.write("app/b.txt", "b")
        // No commits yet, and a chat that works in a subfolder.
        let sync = try await mac.sync(drone, subfolder: "app")
        #expect(sync.subfolder == "app/")
        try await sync.push()
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        LocalProject.shell("rm -rf .git/blau-synced a.txt app", in: copy)
        #expect(try await sync.pull() == .init())
        #expect(mac.read("a.txt") == "a" && mac.read("app/b.txt") == "b")
        try await sync.push()
        #expect(LocalProject.read(copy, "app/b.txt") == "b")
        LocalProject.shell("echo new >only-here.txt", in: copy)
        await #expect(throws: DroneProjectSync.Failure.self) { try await sync.removeCopy() }
        #expect(LocalProject.read(copy, "only-here.txt") == "new\n")
        try FileManager.default.removeItem(at: copy)
        #expect(try await sync.pull() == .init())
        #expect(mac.read("a.txt") == "a")

        let plain = try LocalProject(name: "plain", isRepository: false)
        defer { plain.remove() }
        await #expect(throws: DroneProjectSync.Failure.notARepository) { _ = try await plain.sync(drone) }
    }

    // MARK: Conversation files

    @Test("Conversation files keep the longer copy, never a diverged one, and reject unsafe paths")
    func conversationFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("projects/-a-b/s-1.jsonl")
        #expect(try AgentConversationFile.save(Data("one\n".utf8), to: file))
        #expect(try AgentConversationFile.save(Data("one\ntwo\n".utf8), to: file))
        #expect(try AgentConversationFile.save(Data("one\n".utf8), to: file))
        #expect(try !AgentConversationFile.save(Data("one\nother\nx\n".utf8), to: file))
        #expect(try String(contentsOf: file, encoding: .utf8) == "one\ntwo\n")
        #expect(AgentConversationFile.find(.claude, id: "s-1", in: folder) == "projects/-a-b/s-1.jsonl")
        #expect(AgentConversationFile.projectFolder(for: "/Users/é x/a_b.c") == "-Users---x-a-b-c")
        #expect(AgentConversationFile.isValidPath("sessions/2026/12/24/rollout-2026-12-24T18-50-22-s-1.jsonl", agent: .codex, id: "s-1"))
        for path in ["sessions/../12/24/rollout-x-s-1.jsonl", "sessions/2026/12/24/rollout-$(id)-s-1.jsonl", "/etc/passwd"] {
            #expect(!AgentConversationFile.isValidPath(path, agent: .codex, id: "s-1"))
        }
        #expect(!AgentConversationFile.isValidPath("projects/../s-1.jsonl", agent: .claude, id: "s-1"))
        #expect(!AgentConversationFile.isValidID("../x") && !AgentConversationFile.isValidID(""))
        #expect(!AgentConversationFile.isSupported(.kimi))
    }

    // MARK: Whole chats

    @Test("A conversation moves to a Drone, asks for approval there, returns its files, and comes home")
    func movesConversation() async throws {
        let world = try World(agent: .claude)
        defer { world.remove() }
        let session = world.session
        session.start()
        try await world.wait("start") { session.phase == .ready }
        try await world.send("remember marigold")
        #expect(world.reply == "history: remember marigold")
        session.confirmAutoApprove = { _ in true }
        await session.enableAutoApprove()

        session.move(to: world.run)
        try await world.wait("move") { session.phase == .ready }
        #expect(session.remote === world.run)
        try await world.wait("mode") { session.config?.mode?.currentID == "plan" && !session.isChangingModel }
        #expect(world.notices == ["Auto-approve is off on mini until you turn it on there."] && !session.isAutoApproveEnabled)
        #expect(AgentChatPaneStore.drone(for: session.paneID, defaults: world.defaults)?.id == world.run.target.id)
        #expect(world.texts.contains("remember marigold"))

        // Files edited here since the move go along with the next message.
        world.project.write("local.txt", "from this Mac")
        session.draft = "write result.txt"
        session.send()
        try await world.wait("approval") { session.pendingPermission != nil }
        #expect(world.project.read("result.txt") == nil)
        let request = try #require(session.pendingPermission)
        session.answerPermission(request, optionID: "allow")
        try await world.wait("turn") { session.phase == .ready }
        #expect(world.reply.hasPrefix("history: remember marigold | write result.txt"))
        #expect(world.reply.contains("sees from this Mac"))
        #expect(world.reply.contains("at \(world.drone.workspace.path)/pilot-chats/"))
        #expect(world.project.read("result.txt") == "written on the drone")
        #expect(session.remoteActivity == nil && session.composerError == nil)

        // Relaunching Pilot continues on the Drone, where the session now lives.
        session.restart()
        try await world.wait("restart") { session.phase == .ready }
        #expect(world.texts.contains("write result.txt"))

        session.move(to: nil)
        try await world.wait("return") { session.phase == .ready }
        #expect(session.remote == nil)
        #expect(AgentChatPaneStore.drone(for: session.paneID, defaults: world.defaults) == nil)
        #expect(AgentChatPaneStore.sessionHome(for: session.paneID, agent: .claude, defaults: world.defaults) == nil)
        try await world.send("and now")
        #expect(world.reply == "history: remember marigold | write result.txt | and now")
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.drone.workspace.appendingPathComponent("pilot-chats").path).isEmpty)
    }

    @Test("An agent that cannot load a moved conversation gets it as text, once")
    func movesConversationAsText() async throws {
        let world = try World(agent: .kimi)
        defer { world.remove() }
        let session = world.session
        session.start()
        try await world.wait("start") { session.phase == .ready }
        try await world.send("remember marigold")
        session.move(to: world.run)
        try await world.wait("move") { session.phase == .ready }
        #expect(world.texts.contains("remember marigold"))
        try await world.send("what was it")
        #expect(world.reply.contains("User:\nremember marigold") && world.reply.contains("what was it"))
        #expect(world.texts.last { !$0.hasPrefix("history:") } == "what was it")
        try await world.send("again")
        #expect(world.reply.components(separatedBy: "<conversation>").count == 2)
    }

    @Test("Setup problems and an unreachable Drone are explained, and the chat can still come home")
    func explainsProblems() async throws {
        let world = try World(agent: .claude)
        defer { world.remove() }
        let session = world.session
        session.start()
        try await world.wait("start") { session.phase == .ready }
        try await world.send("remember marigold")

        let program = world.drone.home.appendingPathComponent("bin/claude-agent-acp")
        try FileManager.default.moveItem(at: program, to: program.appendingPathExtension("off"))
        session.move(to: world.run)
        try await world.wait("missing agent") { if case .needsSetup(.drone) = session.phase { true } else { false } }
        guard case .needsSetup(let issue) = session.phase else { return }
        #expect(issue.message == "mini doesn't have `claude-agent-acp`. Install it there:")
        #expect(issue.command == ChatAgent.claude.launchPlan.installCommand)
        try FileManager.default.moveItem(at: program.appendingPathExtension("off"), to: program)
        session.restart()
        try await world.wait("try again") { session.phase == .ready }
        #expect(world.texts.contains("remember marigold"))

        world.drone.isOffline = true
        session.move(to: nil)
        try await world.wait("unreachable") { if case .failed = session.phase { true } else { false } }
        #expect(session.remote === world.run)
        guard case .failed(let message) = session.phase else { return }
        #expect(message.contains("mini isn't reachable") && message.contains("Choose Local again"))
        session.move(to: nil)
        try await world.wait("home") { session.phase == .ready }
        #expect(session.remote == nil)
        try await world.send("hello")
        #expect(world.reply.contains("User:\nremember marigold"))
    }

    @Test("An older Drone asks for an update instead of failing")
    func olderDrone() async throws {
        let world = try World(agent: .claude, supportsPipes: false)
        defer { world.remove() }
        world.session.move(to: world.run)
        try await world.wait("setup") { if case .needsSetup = world.session.phase { true } else { false } }
        #expect(world.session.phase == .needsSetup(.drone(
            message: "mini needs a newer Drone version to run chats. Run this there:", command: AgentChatDroneRun.updateCommand
        )))
    }
}

// MARK: - Fixtures

/// One chat pane on this Mac, a Drone, and the same scripted agent on both.
@MainActor
private final class World {
    let drone: LocalDrone
    let project: LocalProject
    let session: AgentChatSession
    let run: AgentChatDroneRun
    let defaults: UserDefaults
    private let suite = "AgentChatDroneTests.\(UUID().uuidString)"
    private let home: URL

    init(agent: ChatAgent, supportsPipes: Bool = true) throws {
        drone = try LocalDrone()
        project = try LocalProject(name: "orbit")
        project.write("local.txt", "first")
        project.git("add -A && git commit -qm files")
        defaults = try #require(UserDefaults(suiteName: suite))
        home = drone.root.appendingPathComponent("this-mac")
        try LocalDrone.installAgents(in: home, place: "this mac")
        let environment = ["PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin", "HOME": home.path,
                           "CLAUDE_CONFIG_DIR": home.appendingPathComponent("claude").path]
        let paneID = UUID()
        run = AgentChatDroneRun(paneID: paneID, target: AgentChatDroneTarget(id: UUID(), name: "mini"), endpoint: drone.endpoint,
                                supportsPipes: { supportsPipes }, environment: { environment }, connectionTimeout: .milliseconds(500))
        session = AgentChatSession(paneID: paneID, agent: agent, workingDirectory: project.root.path, defaults: defaults,
                                   resolveLaunch: { agent, directory in
                                       ChatAgentLauncher.configuration(for: agent, workingDirectory: directory,
                                                                       shellEnvironment: environment, fallbackDirectories: [])
                                   })
    }

    var texts: [String] {
        session.transcript.items.compactMap {
            switch $0.content {
            case .user(let text), .assistant(let text): text
            default: nil
            }
        }
    }

    var notices: [String] {
        session.transcript.items.compactMap { if case .notice(let text) = $0.content { text } else { nil } }
    }

    var reply: String { texts.last ?? "" }

    func send(_ text: String) async throws {
        let previousReply = session.transcript.items.last { if case .assistant = $0.content { true } else { false } }?.id
        session.draft = text
        try await wait("composer ready") { session.canSend }
        session.send()
        try await wait(text) {
            guard session.phase == .ready,
                  let latest = session.transcript.items.last(where: { if case .assistant = $0.content { true } else { false } })
            else { return false }
            return latest.id != previousReply
        }
    }

    func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what): \(session.phase) \(session.remoteActivity ?? "") \(texts)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func remove() {
        session.shutDown()
        session.removeAttachmentStorage()
        defaults.removePersistentDomain(forName: suite)
        project.remove()
        drone.shutDown()
    }
}
