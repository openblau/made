import Foundation

/// The Drone a chat pane runs on, as saved with the pane.
struct AgentChatDroneTarget: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    /// Chosen by Smart rather than by name.
    var isSmart = false
    /// The project on this Mac, for a chat that is deleted without being opened.
    var projectPath: String?
}

/// How to reach an agent that was started somewhere other than this Mac.
struct AgentChatRemoteLaunch: Sendable {
    var configuration: ACPConnection.LaunchConfiguration
    /// The project folder there.
    var workingDirectory: String
    /// Whether the agent there can load the pane's saved session.
    var canResume: Bool
    var notice: String?
}

/// Another Mac that runs a chat's agent on a copy of the project.
@MainActor
protocol AgentChatRemote: AnyObject {
    var target: AgentChatDroneTarget { get }
    /// Reports what it is doing for the chat, such as copying files.
    var onActivity: ((String?) -> Void)? { get set }
    /// Copies the project and, unless `isHome` says it is already there, the
    /// saved conversation. The returned launch reaches the agent.
    func prepare(agent: ChatAgent, workingDirectory: String, sessionID: String?, isHome: Bool) async throws -> AgentChatRemoteLaunch
    /// Sends this Mac's latest files before a prompt.
    func turnWillStart() async throws
    /// Brings changed files back and returns what the user should know.
    func turnDidEnd() async throws -> String?
    /// Brings everything back once the agent has stopped. `canResume` tells
    /// whether an agent on this Mac can load the conversation.
    func leave(agent: ChatAgent, workingDirectory: String, sessionID: String?) async throws -> (canResume: Bool, notice: String?)
    /// Removes the project copy if everything in it is on this Mac.
    func discard(workingDirectory: String) async
}

// MARK: - Conversation files

/// The files Claude Code and Codex keep a conversation in. Both were verified
/// to continue a conversation whose file was moved to another folder and Mac.
/// Other agents keep theirs in private databases or on a server, so they are
/// given the conversation as text instead.
enum AgentConversationFile {
    static let maximumBytes = 128 * 1_024 * 1_024

    /// The folder agents keep their data in, for shell text and for this Mac.
    private static func home(of agent: ChatAgent) -> (variable: String, folder: String)? {
        switch agent {
        case .claude: ("CLAUDE_CONFIG_DIR", ".claude")
        case .codex: ("CODEX_HOME", ".codex")
        case .cursor, .kimi, .grok, .gemini, .opencode: nil
        }
    }

    static func isSupported(_ agent: ChatAgent) -> Bool { home(of: agent) != nil }

    /// Session IDs come from the agent and become part of paths.
    static func isValidID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    /// Claude Code's name for a project folder.
    static func projectFolder(for path: String) -> String {
        String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// The conversation's path below the agent's data folder.
    static func isValidPath(_ path: String, agent: ChatAgent, id: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard isValidID(id) else { return false }
        switch agent {
        case .claude:
            return parts.count == 3 && parts[0] == "projects" && !parts[1].isEmpty && parts[1] == projectFolder(for: parts[1])
                && parts[2] == "\(id).jsonl"
        case .codex:
            return parts.count == 5 && parts[0] == "sessions" && parts[1...3].allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
                && parts[4].hasPrefix("rollout-") && parts[4].hasSuffix("-\(id).jsonl")
                && parts[4].utf8.count <= 255 && parts[4].dropLast(6).utf8.allSatisfy { $0 == 45 || isValidID(String(UnicodeScalar($0))) }
        case .cursor, .kimi, .grok, .gemini, .opencode:
            return false
        }
    }

    // MARK: This Mac

    static func dataFolder(_ agent: ChatAgent, environment: [String: String], userHome: String = NSHomeDirectory()) -> URL? {
        guard let home = home(of: agent) else { return nil }
        if let path = environment[home.variable], path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        return URL(fileURLWithPath: userHome, isDirectory: true).appendingPathComponent(home.folder, isDirectory: true)
    }

    /// The saved conversation's path below `folder`, wherever it is filed.
    static func find(_ agent: ChatAgent, id: String, in folder: URL) -> String? {
        guard isValidID(id), let top = agent == .claude ? "projects" : agent == .codex ? "sessions" : nil else { return nil }
        let base = folder.appendingPathComponent(top, isDirectory: true)
        let depth = agent == .claude ? 2 : 4
        guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        for case let url as URL in files {
            if files.level >= depth { files.skipDescendants() }
            guard files.level == depth, url.lastPathComponent.hasSuffix("\(id).jsonl") else { continue }
            let path = ([top] + url.pathComponents.suffix(depth)).joined(separator: "/")
            if isValidPath(path, agent: agent, id: id) { return path }
        }
        return nil
    }

    /// Saves a conversation that came back. An agent only appends to it, so
    /// the longer copy wins; false means the two went different ways.
    static func save(_ data: Data, to file: URL) throws -> Bool {
        if let current = try? Data(contentsOf: file) {
            if data.starts(with: current) { if data.count == current.count { return true } } else { return current.starts(with: data) }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return true
    }

    // MARK: The Drone

    /// Receives `size` bytes on stdin, under the same rule as `save`.
    /// `path` is nil for Claude Code, which files it under the project folder.
    static func receiveScript(_ agent: ChatAgent, id: String, path: String, size: Int, directory: String) -> String? {
        guard let home = home(of: agent), isValidPath(path, agent: agent, id: id) else { return nil }
        let folder = agent == .claude ? "projects/$(pwd -P | sed 's/[^A-Za-z0-9]/-/g')" : (path as NSString).deletingLastPathComponent
        return """
        cd \(DroneShellCommand.quoted(directory)) || exit 1
        umask 077
        D="${\(home.variable):-$HOME/\(home.folder)}/\(folder)"
        f="$D/\((path as NSString).lastPathComponent)"
        mkdir -p "$D" && t=$(mktemp "$D/.pilot.XXXXXX") || exit 1
        trap 'rm -f "$t"' EXIT
        head -c \(size) >"$t"
        [ "$(wc -c <"$t")" -eq \(size) ] || exit 1
        if [ -e "$f" ]; then
          n=$(wc -c <"$f")
          if [ "$n" -gt \(size) ] && head -c \(size) "$f" | cmp -s - "$t"; then echo ok; exit; fi
          [ "$n" -le \(size) ] && head -c "$n" "$t" | cmp -s - "$f" || { echo differs; exit; }
        fi
        mv -f "$t" "$f" && echo ok
        """
    }

    /// Prints the conversation's path and size on one line each, then its bytes.
    static func sendScript(_ agent: ChatAgent, id: String, directory: String) -> String? {
        guard let home = home(of: agent), isValidID(id) else { return nil }
        let find = agent == .claude
            ? "f=\"projects/$P/\(id).jsonl\"; [ -f \"$f\" ] || f=$(ls projects/*/\(id).jsonl 2>/dev/null | head -1)"
            : "f=$(ls sessions/*/*/*/rollout-*-\(id).jsonl 2>/dev/null | tail -1)"
        return """
        P=$(cd \(DroneShellCommand.quoted(directory)) && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
        cd "${\(home.variable):-$HOME/\(home.folder)}" || exit 1
        \(find)
        [ -n "$f" ] && [ -f "$f" ] || exit 1
        n=$(wc -c <"$f" | tr -d ' ')
        [ "$n" -le \(maximumBytes) ] || exit 1
        printf '%s\\n%s\\n' "$f" "$n"
        head -c "$n" "$f"
        """
    }

    static func parse(_ output: Data, agent: ChatAgent, id: String) -> (path: String, data: Data)? {
        let parts = output.split(separator: 10, maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let size = Int(String(decoding: parts[1], as: UTF8.self)), parts[2].count == size else { return nil }
        let path = String(decoding: parts[0], as: UTF8.self)
        return isValidPath(path, agent: agent, id: id) ? (path, Data(parts[2])) : nil
    }
}

// MARK: - Conversation as text

enum AgentConversationText {
    static let maximumCharacters = 120_000

    /// The visible conversation for an agent that cannot load it, keeping the
    /// most recent part when it is long.
    static func render(_ transcript: AgentTranscript) -> String? {
        var entries: [String] = []
        var remaining = maximumCharacters
        for item in transcript.items.reversed() {
            let entry: String
            switch item.content {
            case .user(let text): entry = "User:\n\(text)"
            case .assistant(let text): entry = "Assistant:\n\(text)"
            case .tool(let tool): entry = "[Tool: \(tool.title.prefix(300))]"
            case .thought, .plan, .subagent, .notice, .approval: continue
            }
            guard entry.count <= remaining else {
                entries.append("[Earlier messages left out]")
                break
            }
            remaining -= entry.count
            entries.append(entry)
        }
        guard entries.contains(where: { $0.hasPrefix("User:") || $0.hasPrefix("Assistant:") }) else { return nil }
        return """
        This conversation started on another Mac and continues here. The project's files were copied here with it; paths \
        in the conversation may name folders on that Mac. The conversation so far:

        <conversation>
        \(entries.reversed().joined(separator: "\n\n"))
        </conversation>

        The user's next message follows.
        """
    }
}
