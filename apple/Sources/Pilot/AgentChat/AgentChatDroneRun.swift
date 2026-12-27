import Foundation
import os

/// Runs a chat's agent on a Drone, on a copy of the project that is kept the
/// same as this Mac's before and after every turn. The agent speaks the same
/// protocol over a `DronePipe`, so replies and approvals work as they do for
/// an agent on this Mac, with the Drone's own agent settings and sign-in.
@MainActor
final class AgentChatDroneRun: AgentChatRemote {
    enum Failure: LocalizedError, Equatable {
        case unreachable(String)
        case explained(String)

        var errorDescription: String? {
            switch self {
            case .unreachable(let name): "\(name) isn't reachable right now."
            case .explained(let text): text
            }
        }
    }

    /// Updates an older Drone and keeps its pairings and settings.
    static let updateCommand = "brew update && brew install joeblau/hb/drone && drone setup --yes --no-pair"

    private(set) var target: AgentChatDroneTarget
    var onActivity: ((String?) -> Void)?
    private let googleSignIn: (@MainActor () async throws -> Void)?
    private let subscription: @MainActor () -> DronePipe.Endpoint?
    private let paneID: UUID
    private let shell: DroneShell
    private let recordSync: (@Sendable (URL, String) async throws -> Void)?
    private let workerProfile: @MainActor () -> DroneWorkerProfile?
    private let supportsPipes: @MainActor () -> Bool
    private let environment: @Sendable () async -> [String: String]
    private let connectionTimeout: Duration
    private var sync: DroneProjectSync?
    private var syncDirectory: String?
    private var isCopying = false
    private var running: (bridge: DroneTerminalBridge, task: Task<Void, Never>)?
    private var lastOperation: Task<Void, Never>?

    convenience init(paneID: UUID, target: AgentChatDroneTarget, store: DroneStore = .shared) {
        let id = target.id
        self.init(
            paneID: paneID, target: target,
            endpoint: { await MainActor.run { store.pipeClient(for: id) } },
            supportsPipes: { store.supportsPipes(id) },
            workerProfile: {
                guard case .connected(let peer) = store.states[id] else { return nil }
                return peer.hello.workerProfile
            },
            googleSignIn: { try await DroneGoogleSignIn.authorize(id: id, store: store) },
            subscription: { DroneSubscription.endpoint(for: id, store: store) },
            recordSync: { root, tip in try await store.recordProjectSync(root: root, tip: tip, droneID: id) }
        )
    }

    init(
        paneID: UUID, target: AgentChatDroneTarget, endpoint: @escaping DronePipe.Endpoint,
        supportsPipes: @escaping @MainActor () -> Bool = { true },
        workerProfile: @escaping @MainActor () -> DroneWorkerProfile? = { nil },
        googleSignIn: (@MainActor () async throws -> Void)? = nil,
        subscription: @escaping @MainActor () -> DronePipe.Endpoint? = { nil },
        recordSync: (@Sendable (URL, String) async throws -> Void)? = nil,
        environment: @escaping @Sendable () async -> [String: String] = { await LoginShellEnvironment.shared.environment() },
        connectionTimeout: Duration = .seconds(15)
    ) {
        self.paneID = paneID
        self.subscription = subscription
        self.googleSignIn = googleSignIn
        self.target = target
        shell = DroneShell(endpoint: endpoint)
        self.supportsPipes = supportsPipes
        self.workerProfile = workerProfile
        self.recordSync = recordSync
        self.environment = environment
        self.connectionTimeout = connectionTimeout
    }

    private func missingPrograms(for agent: ChatAgent) async throws -> String {
        if agent == .gemini {
            let status = try await shell.text(Script.inLoginEnvironment(DroneSubscription.setup(.agy)), timeout: .seconds(600))
            if status == "signed-out", let googleSignIn { try await googleSignIn(); return "" }
            guard status == "ready" else {
                throw ChatAgentSetupIssue.drone(message: "Sign in to Antigravity on " + target.name + " with your Google subscription.",
                                                command: "agy login --no-browser")
            }
            return ""
        }
        let plan = agent.launchPlan
        if let provider = DroneSubscription.Provider(rawValue: agent.rawValue), provider.controllerLogin, subscription() != nil {
            let result = try await shell.text(Script.inLoginEnvironment(DroneSubscription.setup(provider)), timeout: .seconds(600))
            guard result == "ready" else { return "missing " + provider.rawValue }
            return try await shell.text(Script.missingPrograms(plan))
        }
        guard let profile = workerProfile() else { return try await shell.text(Script.missingPrograms(plan)) }
        guard profile.harnesses.contains(agent.fleetHarness.rawValue) else {
            return "missing " + (plan.wrappedCLI?.name ?? plan.executableName)
        }
        if plan.wrappedCLI != nil, !profile.acpAdapters.contains(plan.executableName) {
            return "missing " + plan.executableName
        }
        return ""
    }

    func setSmart(_ isSmart: Bool) { target.isSmart = isSmart }

    // MARK: AgentChatRemote

    func prepare(agent: ChatAgent, workingDirectory: String, sessionID: String?, isHome: Bool) async throws -> AgentChatRemoteLaunch {
        try await perform { [self] in
            onActivity?("Connecting to \(target.name)…")
            try await waitForConnection()
            guard supportsPipes() else {
                throw ChatAgentSetupIssue.drone(message: "\(target.name) needs a newer Drone version to run chats. Run this there:",
                                                command: Self.updateCommand)
            }
            let copying = "Copying \((workingDirectory as NSString).lastPathComponent) to \(target.name)…"
            onActivity?(copying)
            isCopying = true
            defer { isCopying = false }
            async let missing = missingPrograms(for: agent)
            let sync = try await openSync(workingDirectory)
            let shown = OSAllocatedUnfairLock(initialState: -1)
            let changes = try await sync.update { [weak self] progress in
                guard progress.total >= 8 * 1_048_576, shown.withLock({ defer { $0 = progress.percent }; return $0 != progress.percent }) else { return }
                Task { @MainActor in
                    // The next step may have replaced the message already.
                    if self?.isCopying == true { self?.onActivity?("\(copying) \(progress.summary())") }
                }
            }
            isCopying = false
            if let name = try await missing.split(separator: "\n").last(where: { $0.hasPrefix("missing ") })?.dropFirst(8) {
                let plan = agent.launchPlan
                let install = plan.wrappedCLI?.name == String(name) ? plan.wrappedCLI?.installCommand : plan.installCommand
                throw ChatAgentSetupIssue.drone(message: "\(target.name) doesn't have `\(name)`. Install it there:", command: install)
            }
            let folder = sync.subfolder.isEmpty ? sync.folder : "\(sync.folder)/\(sync.subfolder)"
            let directory = try await shell.text("cd \(DroneShellCommand.quoted(folder)) && pwd -P")
            guard directory.hasPrefix("/"), !directory.contains("\n") else {
                throw Failure.explained("The project folder is missing on \(target.name).")
            }
            onActivity?("Preparing project dependencies on \(target.name)…")
            let setup = try await sync.prepareDependencies()
            var canResume = isHome
            if !isHome, let sessionID {
                onActivity?("Copying the conversation to \(target.name)…")
                canResume = try await sendConversation(agent, id: sessionID, directory: directory)
            }
            onActivity?("Starting \(agent.displayName) on \(target.name)…")
            return AgentChatRemoteLaunch(
                configuration: try await startAgent(agent, directory: directory, setup: setup), workingDirectory: directory,
                canResume: canResume, notice: describe(changes)
            )
        }
    }

    func turnWillStart() async throws {
        try await perform { [self] in
            guard let sync else { return }
            onActivity?("Sending your changes to \(target.name)…")
            // An agent can keep working in the background after its turn.
            _ = try await sync.update()
            _ = try await sync.prepareDependencies()
        }
    }

    func turnDidEnd() async throws -> String? {
        try await perform { [self] in
            guard let sync else { return nil }
            onActivity?("Bringing changes back from \(target.name)…")
            return describe(try await sync.pull())
        }
    }

    func leave(agent: ChatAgent, workingDirectory: String, sessionID: String?) async throws -> (canResume: Bool, notice: String?) {
        try await perform { [self] in
            onActivity?("Bringing this chat back from \(target.name)…")
            try await waitForConnection()
            guard supportsPipes() else { return (false, nil) }
            await stopAgent()
            let sync = try await openSync(workingDirectory)
            let changes = try await sync.pull()
            var canResume = false
            if let sessionID {
                canResume = try await receiveConversation(agent, id: sessionID, workingDirectory: workingDirectory)
            }
            // Only tidying up: a copy that stays behind is reused or harmless.
            try? await sync.removeCopy()
            self.sync = nil
            return (canResume, describe(changes))
        }
    }

    func discard(workingDirectory: String) async {
        _ = try? await perform { [self] in
            await stopAgent()
            guard await shell.endpoint() != nil, supportsPipes() else { return }
            try await openSync(workingDirectory).removeCopy()
        }
    }

    // MARK: Steps

    /// Runs one operation at a time, in order, and explains its failure.
    private func perform<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        let previous = lastOperation
        let task = Task { @MainActor in
            await previous?.value
            try Task.checkCancellation()
            return try await operation()
        }
        lastOperation = Task { _ = await task.result }
        defer { onActivity?(nil) }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            throw explain(error)
        }
    }

    private func waitForConnection() async throws {
        let deadline = ContinuousClock.now + connectionTimeout
        while await shell.endpoint() == nil {
            guard ContinuousClock.now < deadline else { throw Failure.unreachable(target.name) }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func openSync(_ directory: String) async throws -> DroneProjectSync {
        if let sync, syncDirectory == directory { return sync }
        let opened = try await DroneProjectSync.open(directory: directory, id: paneID, shell: shell, environment: await environment(), recordSync: recordSync)
        sync = opened
        syncDirectory = directory
        return opened
    }

    /// Starts the agent and returns a local program whose stdin and stdout are the agent's.
    private func startAgent(_ agent: ChatAgent, directory: String, setup: DroneProjectSetup.Environment) async throws -> ACPConnection.LaunchConfiguration {
        await stopAgent()
        let pipe: DronePipe
        if let provider = DroneSubscription.Provider(rawValue: agent.rawValue), provider.controllerLogin, let authorized = subscription() {
            let header = try DroneSubscription.header(await DroneSubscription.credential(provider))
            let launch = DroneSubscription.launcher(provider: provider, executable: agent.launchPlan.executableName,
                                                     arguments: agent.launchPlan.arguments, framed: true)
            let script = Script.agent(agent.launchPlan, directory: directory, paneID: paneID, setup: setup, subscriptionLaunch: launch)
            pipe = try await DronePipe.open(script, endpoint: authorized)
            do { try await pipe.write(header); try await pipe.flush() } catch { await pipe.close(); throw error }
        } else {
            pipe = try await DronePipe.open(Script.agent(agent.launchPlan, directory: directory, paneID: paneID, setup: setup), endpoint: shell.endpoint)
        }
        let bridge: DroneTerminalBridge
        do { bridge = try DroneTerminalBridge() } catch {
            await pipe.close()
            throw error
        }
        running = (bridge, Task.detached { try? await pipe.join(bridge) })
        return ACPConnection.LaunchConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/nc"), arguments: ["-U", bridge.path],
            environment: ["PATH": "/usr/bin:/bin"], currentDirectory: FileManager.default.temporaryDirectory
        )
    }

    /// The chat has already let go of its agent; this waits until it is gone.
    private func stopAgent() async {
        guard let stopping = running else { return }
        running = nil
        stopping.bridge.close()
        await stopping.task.value
    }

    private func sendConversation(_ agent: ChatAgent, id: String, directory: String) async throws -> Bool {
        guard let folder = AgentConversationFile.dataFolder(agent, environment: await environment()) else { return false }
        let found = await Task.detached { () -> (path: String, data: Data)? in
            guard let path = AgentConversationFile.find(agent, id: id, in: folder) else { return nil }
            let file = folder.appendingPathComponent(path)
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= AgentConversationFile.maximumBytes,
                  let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
            return (path, data)
        }.value
        guard let found, let script = AgentConversationFile.receiveScript(
            agent, id: id, path: found.path, size: found.data.count, directory: directory
        ) else { return false }
        let answer = try await shell.output(Script.inLoginEnvironment(script), input: found.data, timeout: .seconds(300))
        return String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "ok"
    }

    private func receiveConversation(_ agent: ChatAgent, id: String, workingDirectory: String) async throws -> Bool {
        guard let folder = AgentConversationFile.dataFolder(agent, environment: await environment()), let sync,
              let script = AgentConversationFile.sendScript(
                  agent, id: id, directory: sync.subfolder.isEmpty ? sync.folder : "\(sync.folder)/\(sync.subfolder)"
              ) else { return false }
        let output = try await shell.output(Script.inLoginEnvironment(script), limit: AgentConversationFile.maximumBytes + 4_096,
                                            timeout: .seconds(300))
        return await Task.detached {
            guard let received = AgentConversationFile.parse(output, agent: agent, id: id) else { return false }
            let path = AgentConversationFile.find(agent, id: id, in: folder) ?? (agent == .claude
                ? "projects/\(AgentConversationFile.projectFolder(for: Self.realPath(workingDirectory)))/\(id).jsonl" : received.path)
            return (try? AgentConversationFile.save(received.data, to: folder.appendingPathComponent(path))) ?? false
        }.value
    }

    nonisolated private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Wording

    private func describe(_ changes: DroneProjectSync.Changes) -> String? {
        var parts: [String] = []
        if let commit = changes.conflictCommit {
            let names = changes.conflicts.prefix(5).joined(separator: ", ")
            let more = changes.conflicts.count > 5 ? " and \(changes.conflicts.count - 5) more" : ""
            parts.append("\(names)\(more) changed both here and on \(target.name). This Mac's version was kept. To see the other one, "
                + "run `git show \(commit.prefix(12)):<file>`.")
        }
        if let ref = changes.commitsRef {
            let noun = changes.commits == 1 ? "1 commit" : "\(changes.commits) commits"
            parts.append("The agent made \(noun) on \(target.name). The changes are in your files, uncommitted; the commits are in `\(ref)`.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    private func explain(_ error: any Error) -> any Error {
        switch error {
        case DroneRemoteTerminalError.remote("unauthorized"):
            return ChatAgentSetupIssue.drone(
                message: "\(target.name) doesn't let this Mac run commands. In Settings > Drones, click Copy Setup Command and run it there.",
                command: nil
            )
        case DroneRemoteTerminalError.remote(DroneWireErrorCode.droneDraining):
            return Failure.explained("\(target.name) is finishing its work before a restart. Try again shortly.")
        case DroneRemoteTerminalError.remote(let code):
            return Failure.explained("\(target.name) refused the request (\(code)).")
        case DronePipe.Failure.unavailable, is DroneTransportError:
            return Failure.unreachable(target.name)
        case DronePipe.Failure.timedOut:
            return Failure.explained("\(target.name) took too long to answer.")
        case DroneProjectSync.Failure.notARepository:
            return ChatAgentSetupIssue.drone(message: "Only a Git project can run on a Drone. Run this in the workspace's folder first:",
                                             command: "git init")
        case DroneProjectSync.Failure.git(let detail):
            return Failure.explained("Git could not copy the project: \(detail)")
        case DroneProjectSync.Failure.copyFailed(let detail):
            return Failure.explained("The project copy on \(target.name) could not be updated." + (detail.isEmpty ? "" : " \(detail)"))
        default:
            return error
        }
    }
}

// MARK: - Commands on the Drone

extension AgentChatDroneRun {
    enum Script {
        /// Runs `script` with the environment a new terminal on the Drone gets,
        /// where the user's PATH and agent settings are. The shell's startup
        /// output and its use of stdin stay away from the script's own.
        static func inLoginEnvironment(_ script: String) -> String {
            let start = #"""
            sub run { for (split /\0/, $_[0] // "") { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if defined $v && $k =~ /^\w+$/ }
              $ENV{PATH} .= join "", map { ":$ENV{HOME}/$_" } qw(.local/bin .bun/bin .npm-global/bin .kimi-code/bin .grok/bin);
              $ENV{PATH} .= ":/opt/homebrew/bin:/usr/local/bin"; open(STDIN, "<&3") or exit 1; exec "/bin/sh", "-c", $ARGV[0]; exit 1 }
            $SIG{ALRM} = sub { run("") }; alarm 10; my $all = do { local $/; <STDIN> }; alarm 0; run($all);
            """#
            return """
            exec 3<&0
            "$SHELL" -l -i -c '/usr/bin/env -0 >&9' 9>&1 </dev/null >/dev/null 2>&1 | \
            /usr/bin/perl -e \(DroneShellCommand.quoted(start)) \(DroneShellCommand.quoted(script))
            """
        }

        static func missingPrograms(_ plan: ChatAgent.LaunchPlan) -> String {
            let names = [plan.executableName] + (plan.wrappedCLI.map { [$0.name] } ?? [])
            let path = plan.wrappedCLI == nil ? "" : "export PATH=\"$HOME/\(DroneACPAdapters.binDirectory):$PATH\"\n"
            return inLoginEnvironment(path + names.map { "command -v \($0) >/dev/null || echo missing \($0)" }.joined(separator: "\n"))
        }

        /// Pilot may have quit while the previous agent was still running;
        /// two of them must not work on one conversation.
        static func agent(_ plan: ChatAgent.LaunchPlan, directory: String, paneID: UUID, setup: DroneProjectSetup.Environment = .init(), subscriptionLaunch: String? = nil) -> String {
            let marker = "pilot-chat-\(paneID.uuidString.lowercased())"
            var run = "cd \(DroneShellCommand.quoted(directory)) || exit 1\n"
            if let subscriptionLaunch {
                run += setup.export + subscriptionLaunch
            } else {
                if plan.wrappedCLI != nil { run += "export PATH=\"$HOME/\(DroneACPAdapters.binDirectory):$PATH\"\n" }
                if let cli = plan.wrappedCLI { run += "export \(cli.environmentKey)=\"$(command -v \(cli.name))\"\n" }
                run += "agent=$(command -v \(plan.executableName)) || exit 127\n"
                run += setup.export
                run += "exec \"$agent\" " + plan.arguments.joined(separator: " ")
            }
            return """
            : \(marker)
            for p in $(/bin/ps -axo pid=,command= | /usr/bin/awk -v own=$$ 'index($0, "/bin/sh -c : \(marker)") && $1 != own {print $1}'); do
              kill -TERM -- "-$p" 2>/dev/null
            done
            """ + "\n" + (subscriptionLaunch == nil ? inLoginEnvironment(run) : run)
        }
    }
}
