import Darwin
import Foundation
import Synchronization

/// A CLI coding agent that Pilot flags in a terminal tab header while it owns
/// the pane's pty. Detection walks the pane shell's descendants and inspects
/// each process's executable path and argv; it never runs a subprocess.
enum TerminalAgent: String, CaseIterable, Sendable {
    case claude
    case codex
    case cursor
    case gemini
    case agy
    case aider
    case kimi
    case grok
    case opencode

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .gemini: "Gemini"
        case .agy: "Antigravity"
        case .aider: "Aider"
        case .kimi: "Kimi"
        case .grok: "Grok"
        case .opencode: "OpenCode"
        }
    }

    /// Path fragments identifying the agent. Native installs exec a binary
    /// named after the agent (`~/.local/bin/claude`); npm installs exec a
    /// runtime against a package script (`node …/claude-code/cli.js`), where
    /// only the package directory carries the name.
    private var pathFragments: [String] {
        switch self {
        case .claude: ["claude-code", "claude"]
        case .codex: ["codex-cli", "codex"]
        // Match the CLI agent (`cursor-agent` / `cursor-cli`), never the bare
        // `cursor` IDE launcher (`cursor .`).
        case .cursor: ["cursor-agent", "cursor-cli", "cursor-agent-sea"]
        case .gemini: ["gemini-cli", "gemini"]
        case .agy: ["antigravity-cli", "agy"]
        case .aider: ["aider", "aider-chat"]
        // Installs to `~/.kimi-code/bin/kimi` but execs with argv[0]
        // `kimi-code`, so neither name alone covers both halves.
        case .kimi: ["kimi-code", "kimi-cli", "kimi"]
        // Native installs symlink `~/.local/bin/grok` -> `~/.grok/bin/grok-<ver>`;
        // Homebrew installs `grok-build`; npm installs exec `grok-cli`.
        case .grok: [".grok", "grok-build", "grok-cli", "grok"]
        case .opencode: ["opencode", "opencode-ai", ".opencode"]
        }
    }

    /// Runtimes whose script argument names the real program. Only these get
    /// their argv inspected, so an editor opened on `claude.md` isn't mistaken
    /// for the agent itself.
    private static let scriptRuntimes: Set<String> = [
        "node", "bun", "deno", "python", "python3", "ruby",
    ]

    /// Flags indicating inline code rather than a script path.
    private static let inlineCodeFlags: Set<String> = [
        "-c", "-e", "--eval", "-p", "--print",
    ]

    /// Maximum argv entries read for script runtimes (handles leading runtime
    /// flags such as `node --disable-sigusr1 --use-system-ca …/index.js`).
    private static let maxScriptArguments = 8

    /// Depth of the process walk below the recorded shell. An agent launched
    /// straight from the prompt is depth 1; a couple of extra levels cover
    /// wrappers like `env`, `npx`, or a nested shell.
    private static let maxDepth = 4

    /// Every TUI agent either leaves the cursor visible during a turn (Claude,
    /// Codex, Gemini) or hides the native cursor while idle (Cursor, Grok,
    /// Kimi, Antigravity, OpenCode). Read their status text to identify
    /// ongoing work. Only line-oriented Aider relies solely on the cursor.
    var needsVisibleTerminalContentsForActivity: Bool {
        self != .aider
    }

    func activity(
        cursorVisible: Bool,
        visibleTerminalContents: String? = nil
    ) -> TerminalProcessActivity {
        // Only inspect the status area. Strip trailing blank rows that
        // `tmux capture-pane` emits below inline TUIs in tall panes, while
        // keeping interior blank lines intact so completed responses higher
        // in an alt-screen viewport never slide down into the status slice.
        let statusLines = Self.recentStatusLines(from: visibleTerminalContents)
        switch self {
        case .claude:
            // Claude's footer/status line is authoritative when an active turn
            // or background subagent leaves the input composer usable.
            let isActive = statusLines.suffix(6).contains { line in
                line.contains("esc to interrupt")
            }
            return !cursorVisible || isActive ? .running : .idle
        case .codex:
            // Codex keeps its composer cursor visible while a turn runs so the
            // user can queue follow-ups, rendering `(elapsed • esc to interrupt)`
            // above the tip line and composer.
            let isActive = statusLines.contains { line in
                line.contains("esc to interrupt")
            }
            return !cursorVisible || isActive ? .running : .idle
        case .cursor:
            // Cursor CLI's Ink TUI hides the native cursor while idle and
            // renders `ctrl+c to stop` inside the prompt bar plus a Braille
            // spinner status line (`Working` / `Thinking` / `Composing` /
            // `Summarizing`) whenever processing.
            return Self.isCursorActive(in: statusLines) ? .running : .idle
        case .grok:
            let activeStatusMarkers = [
                "command still running",
                "commands still running",
                "compacting",
                "ctrl+c to cancel",
                "responding",
                "retrying (",
                "running tool",
                "running:",
                "thinking",
            ]
            let isActive = statusLines.contains { line in
                activeStatusMarkers.contains { line.contains($0) }
                    && !line.contains("expand thinking")
            }
            return isActive ? .running : .idle
        case .kimi:
            let isActive = statusLines.contains { line in
                line.contains("coder agent running")
                    || line.contains("thinking...")
                    || line.contains("thinking…")
            }
            return isActive ? .running : .idle
        case .agy:
            // The left side of Antigravity's footer shows this shortcut throughout a turn.
            let isActive = statusLines.suffix(4).contains { line in
                line == "esc to cancel" || line.hasPrefix("esc to cancel  ")
            }
            return isActive ? .running : .idle
        case .gemini:
            let isResponding = statusLines.contains { $0.contains("(esc to cancel, ") }
            return !cursorVisible || isResponding ? .running : .idle
        case .opencode:
            // OpenCode's TUI hides the native cursor while idle and renders
            // its interrupt hint in the prompt footer while a turn is active.
            let isActive = statusLines.suffix(6).contains { line in
                line.contains("esc interrupt")
                    || line.contains("esc again to interrupt")
                    || line.contains("esc to interrupt")
                    || line.contains("ctrl+c interrupt")
            }
            return isActive ? .running : .idle
        case .aider:
            return cursorVisible ? .idle : .running
        }
    }

    private static func recentStatusLines(from visibleTerminalContents: String?) -> [String] {
        guard let visibleTerminalContents else { return [] }
        var lines = visibleTerminalContents.split(separator: "\n", omittingEmptySubsequences: false)
        while let last = lines.last, last.allSatisfy(\.isWhitespace) {
            lines.removeLast()
        }
        return lines.suffix(14).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    private static func isCursorActive(in statusLines: [String]) -> Bool {
        let spinnerStatuses = ["thinking", "summarizing", "composing", "working", "generating"]
        return statusLines.contains { line in
            if line.contains("ctrl+c to stop")
                || line.contains("esc to stop")
                || line.contains("esc to interrupt") {
                return true
            }
            let afterSpinner = line.drop(while: isBrailleSpinnerCharacter)
            guard afterSpinner.startIndex > line.startIndex else { return false }
            let rest = afterSpinner.drop(while: \.isWhitespace)
            return spinnerStatuses.contains { status in
                guard rest.hasPrefix(status) else { return false }
                let nextIndex = rest.index(rest.startIndex, offsetBy: status.count)
                return nextIndex == rest.endIndex || !rest[nextIndex].isLetter
            }
        }
    }

    private static func isBrailleSpinnerCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return false
        }
        return (0x2800...0x28FF).contains(scalar.value)
    }

    /// The first agent found among `pid`'s descendants, or `nil` if none is
    /// started. `pid` itself is the shell, so it is never matched.
    static func started(under pid: pid_t) -> TerminalAgent? {
        descendantAgent(of: pid, depth: 0)
    }

    private static func descendantAgent(of pid: pid_t, depth: Int) -> TerminalAgent? {
        guard depth < maxDepth else { return nil }
        for child in childPIDs(of: pid) {
            if let agent = agent(ofPID: child) { return agent }
            if let agent = descendantAgent(of: child, depth: depth + 1) { return agent }
        }
        return nil
    }

    private static func agent(ofPID pid: pid_t) -> TerminalAgent? {
        let execPath = executablePath(of: pid)
        if let execPath, let direct = matchCandidate(execPath) {
            return direct
        }
        return match(
            executablePath: execPath,
            arguments: processArguments(of: pid, executablePath: execPath)
        )
    }

    /// The agent identified by a process's executable path and argument vector,
    /// or `nil` for anything else. Pure and side-effect free so the matching
    /// rules can be tested without live processes.
    static func match(executablePath: String?, arguments: [String]) -> TerminalAgent? {
        if let executablePath, let matched = matchCandidate(executablePath) {
            return matched
        }
        if let argv0 = arguments.first {
            if let matched = matchCandidate(argv0) {
                return matched
            }
            // A script runtime's own name never identifies the agent, but the
            // script it was handed does. Restricting argv inspection to these
            // keeps `vim /tmp/claude.md` from reading as the agent itself.
            let argv0Runtime = basename(argv0).lowercased()
            let execRuntime = executablePath.map { basename($0).lowercased() }
            if let runtime = scriptRuntimes.contains(argv0Runtime)
                ? argv0Runtime
                : (execRuntime.flatMap { scriptRuntimes.contains($0) ? $0 : nil }),
               let target = scriptTarget(in: arguments, runtime: runtime),
               let matched = matchCandidate(target) {
                return matched
            }
        }
        return nil
    }

    /// Extracts the script path (or Python `-m` module name) handed to a script
    /// runtime, skipping leading runtime flags (`--no-warnings`,
    /// `--disable-sigusr1`, etc.) while stopping before inline-code flags
    /// (`-c`, `-e`, `--eval`) and never inspecting arguments after the script.
    private static func scriptTarget(in arguments: [String], runtime: String) -> String? {
        let isPython = runtime == "python" || runtime == "python3"
        let limit = min(arguments.count, maxScriptArguments)
        var index = 1
        while index < limit {
            let arg = arguments[index]
            if inlineCodeFlags.contains(arg) { return nil }
            if isPython, arg == "-m" {
                let next = index + 1
                return next < limit ? arguments[next] : nil
            }
            if arg == "--" {
                let next = index + 1
                return next < limit ? arguments[next] : nil
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            return arg
        }
        return nil
    }

    private static func matchCandidate(_ rawCandidate: String) -> TerminalAgent? {
        let candidate = rawCandidate.lowercased()
        let components = candidate.split(separator: "/")
        let name = components.last ?? Substring(candidate)
        // Match whole path components so `claude` hits `…/claude-code/cli.js`
        // and `…/share/claude/versions/2.1.215`, but not `…/notclaude/run.js`.
        // Also match version-suffixed binaries (`grok-1.0.96`) without matching
        // unrelated tools (`claude-desktop`, `cursor`).
        for agent in TerminalAgent.allCases {
            if agent.pathFragments.contains(where: { fragment in
                components.contains { $0 == fragment }
                    || matchesVersionedBinary(name: name, fragment: fragment)
            }) {
                return agent
            }
        }
        return nil
    }

    private static func matchesVersionedBinary(name: Substring, fragment: String) -> Bool {
        guard !fragment.hasPrefix("."),
              name.count > fragment.count + 1,
              name.hasPrefix(fragment) else {
            return false
        }
        let dashIndex = name.index(name.startIndex, offsetBy: fragment.count)
        guard name[dashIndex] == "-" else { return false }
        let versionChar = name[name.index(after: dashIndex)]
        return versionChar.isASCII && versionChar.isNumber
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    private static func executablePath(of pid: pid_t) -> String? {
        // `PROC_PIDPATHINFO_MAXSIZE` is a macro that doesn't import into Swift.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    private static func childPIDs(of pid: pid_t) -> [pid_t] {
        // The sizing call reports bytes, but the filling call returns a *count*
        // of pids. Size generously from the hint and pad for children forked
        // between the two calls.
        let sizeHint = proc_listchildpids(pid, nil, 0)
        guard sizeHint > 0 else { return [] }
        let capacity = Int(sizeHint) / MemoryLayout<pid_t>.size + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let pidCount = pids.withUnsafeMutableBufferPointer {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        guard pidCount > 0 else { return [] }
        return Array(pids.prefix(min(Int(pidCount), capacity))).filter { $0 > 0 }
    }

    /// Reads a process's argument vector via `KERN_PROCARGS2`. The buffer holds
    /// `argc` as an `Int32`, then the NUL-terminated exec path, then NUL
    /// padding, then `argc` NUL-terminated arguments.
    private static func processArguments(of pid: pid_t, executablePath: String?) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }

        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return [] }

        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        let execIsScriptRuntime = executablePath.map {
            scriptRuntimes.contains(basename($0).lowercased())
        } ?? false
        var maxNeeded = execIsScriptRuntime ? maxScriptArguments : 1
        var arguments: [String] = []
        arguments.reserveCapacity(maxNeeded)
        var start = index
        while index < size, arguments.count < min(Int(argc), maxNeeded) {
            if buffer[index] == 0 {
                if index > start, let argument = String(bytes: buffer[start..<index], encoding: .utf8) {
                    arguments.append(argument)
                    if arguments.count == 1, scriptRuntimes.contains(basename(argument).lowercased()) {
                        maxNeeded = maxScriptArguments
                    }
                }
                start = index + 1
            }
            index += 1
        }
        return arguments
    }
}

struct LiveTerminalAgent: Equatable, Sendable {
    let agent: TerminalAgent
    let activity: TerminalProcessActivity

    static func detect(under shellPID: pid_t, cursorVisible: Bool, contents: @autoclosure () -> String?) -> Self? {
        guard let agent = TerminalAgent.started(under: shellPID) else { return nil }
        let viewport = agent.needsVisibleTerminalContentsForActivity ? contents() : nil
        return Self(agent: agent, activity: agent.activity(cursorVisible: cursorVisible, visibleTerminalContents: viewport))
    }
}

// MARK: - Working Agents in Persistent Sessions

extension PersistentTerminalSession {
    /// Holds each tmux session's last known working state and total count so a
    /// cold runtime or viewport cache read does not reset the count to 0 while
    /// tmux refreshes asynchronously.
    struct WorkingAgentTracker: Sendable {
        static let fallbackLifetime: Duration = .seconds(30)
        private var cachedTotal: (at: ContinuousClock.Instant, count: Int)?
        private var sessionRunning: [String: (at: ContinuousClock.Instant, running: Bool)] = [:]

        mutating func count(
            runtimes: [String: PaneRuntime]?,
            now: ContinuousClock.Instant = .now,
            detect: (String, PaneRuntime) -> Bool?
        ) -> Int {
            guard let runtimes else {
                guard let cached = cachedTotal, now - cached.at < Self.fallbackLifetime else { return 0 }
                return cached.count
            }
            let liveNames = Set(runtimes.keys)
            sessionRunning = sessionRunning.filter { liveNames.contains($0.key) }
            var total = 0
            for (name, runtime) in runtimes {
                if let running = detect(name, runtime) {
                    sessionRunning[name] = (now, running)
                    if running { total += 1 }
                } else if let prior = sessionRunning[name], now - prior.at < Self.fallbackLifetime, prior.running {
                    total += 1
                }
            }
            cachedTotal = (now, total)
            return total
        }

        mutating func invalidate(sessionName: String) {
            if let removed = sessionRunning.removeValue(forKey: sessionName), removed.running,
               let cached = cachedTotal {
                cachedTotal = (cached.at, max(0, cached.count - 1))
            }
        }
    }

    private static let workingAgentTracker = Mutex(WorkingAgentTracker())

    static func invalidateWorkingAgent(sessionName: String) {
        workingAgentTracker.withLock { $0.invalidate(sessionName: sessionName) }
    }

    /// A routed command runs on its Drone, but the agent in the local
    /// shell still works here. Include sessions in other workspaces too.
    static func workingAgentCount() -> Int {
        let runtimes = runtimeCache.snapshot(for: runtimeCacheKey)
        var detected: [String: Bool] = [:]
        if let runtimes {
            detected.reserveCapacity(runtimes.count)
            for (name, runtime) in runtimes {
                guard let agent = TerminalAgent.started(under: runtime.shellPID) else {
                    detected[name] = false
                    continue
                }
                if agent.needsVisibleTerminalContentsForActivity {
                    guard let contents = visibleContents(sessionName: name) else { continue }
                    detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: contents) == .running
                } else {
                    detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: nil) == .running
                }
            }
        }
        return workingAgentTracker.withLock { tracker in
            tracker.count(runtimes: runtimes) { name, _ in detected[name] }
        }
    }

    /// Refreshes tmux runtimes and active-agent viewports off the UI hot path so
    /// `workingAgentCount()` is already warm when the Run On menu opens.
    static func refreshWorkingAgentCount() async {
        guard isAvailable else { return }
        guard let runtimes = await runtimeCache.fetch(for: runtimeCacheKey, maxAge: 2) else { return }
        var detected: [String: Bool] = [:]
        detected.reserveCapacity(runtimes.count)
        for (name, runtime) in runtimes {
            guard !Task.isCancelled else { return }
            guard let agent = TerminalAgent.started(under: runtime.shellPID) else {
                detected[name] = false
                continue
            }
            if agent.needsVisibleTerminalContentsForActivity {
                guard let contents = await contentsCache.fetch(for: name, maxAge: 2) else { continue }
                detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: contents) == .running
            } else {
                detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: nil) == .running
            }
        }
        workingAgentTracker.withLock { tracker in
            _ = tracker.count(runtimes: runtimes) { name, _ in detected[name] }
        }
    }
}
