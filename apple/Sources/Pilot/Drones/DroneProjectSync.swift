import Foundation

/// Runs Pilot's own helper commands on one Drone.
struct DroneShell: Sendable {
    let endpoint: DronePipe.Endpoint

    func output(_ script: String, input: Data = Data(), limit: Int = 65_536, timeout: Duration = .seconds(60)) async throws -> Data {
        try await DronePipe.output(of: script, input: input, limit: limit, timeout: timeout, endpoint: endpoint)
    }

    func text(_ script: String, timeout: Duration = .seconds(60)) async throws -> String {
        String(decoding: try await output(script, timeout: timeout), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Keeps a Git project on this Mac and a copy of it on a Drone the same.
///
/// `push` makes the copy match this Mac. `pull` merges what changed there into
/// this Mac's files. Both send everything Git does not ignore, committed or
/// not. A file that changed on both sides keeps this Mac's version, and the
/// Drone's stays readable in the repository, so neither is ever lost.
///
/// Nothing here touches the user's branch, index, or stash: snapshots use an
/// index of their own and are held by refs under `refs/blau/drone`.
actor DroneProjectSync {
    enum Failure: Error, Equatable {
        case notARepository
        case git(String)
        case copyFailed(String)
    }

    struct Changes: Equatable, Sendable {
        /// Files whose Drone version was set aside, and the commit holding it.
        var conflicts: [String] = []
        var conflictCommit: String?
        /// Commits made on the Drone since the last pull, and the ref holding them.
        var commits = 0
        var commitsRef: String?
    }

    private struct Snapshot: Equatable { var commit: String, tree: String, parent: String? }

    /// Enough history for `git log` and `git blame` without the whole past.
    private static let historyDepth = 50
    private static let transferTimeout: Duration = .seconds(30 * 60)
    private static let maximumPullBytes = 4 * 1_024 * 1_024 * 1_024
    /// Beyond this many conflicts the whole pull is set aside instead.
    private static let maximumConflicts = 500

    /// The copy's folder, relative to the Drone's workspace folder.
    nonisolated let folder: String
    /// Where the chat works inside the project, "" for its top level.
    nonisolated let subfolder: String
    private let root: URL
    private let gitDirectory: URL
    private let id: String
    private let environment: [String: String]
    private let shell: DroneShell

    private var refs: String { "refs/blau/drone/\(id)" }

    static func open(directory: String, id: UUID, shell: DroneShell, environment: [String: String]) async throws -> DroneProjectSync {
        let directory = URL(fileURLWithPath: directory, isDirectory: true)
        guard let text = try? await git(["rev-parse", "--show-toplevel", "--absolute-git-dir", "--show-prefix"], in: directory, environment)
        else { throw Failure.notARepository }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines[0].hasPrefix("/"), lines[1].hasPrefix("/") else { throw Failure.notARepository }
        return DroneProjectSync(
            root: URL(fileURLWithPath: lines[0], isDirectory: true), gitDirectory: URL(fileURLWithPath: lines[1], isDirectory: true),
            subfolder: lines.count > 2 ? lines[2] : "", id: id.uuidString.lowercased(), shell: shell, environment: environment
        )
    }

    /// The top folder of the project that holds `directory`.
    static func root(of directory: String, environment: [String: String]) async throws -> String {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        guard let root = try? await git(["rev-parse", "--show-toplevel"], in: folder, environment), root.hasPrefix("/")
        else { throw Failure.notARepository }
        return root
    }

    private init(root: URL, gitDirectory: URL, subfolder: String, id: String, shell: DroneShell, environment: [String: String]) {
        self.root = root
        self.gitDirectory = gitDirectory
        self.subfolder = subfolder
        self.id = id
        self.shell = shell
        self.environment = environment
        folder = Self.folder(for: root, id: id)
    }

    /// `pilot-chats/<project>-<pane>`, with a name any shell and path accepts.
    static func folder(for root: URL, id: String) -> String {
        let name = root.lastPathComponent.unicodeScalars.map {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) ? Character($0) : "-"
        }
        let trimmed = String(String(name).drop { $0 == "." || $0 == "-" }.prefix(64))
        return "pilot-chats/\(trimmed.isEmpty ? "project" : trimmed)-\(id.prefix(8))"
    }

    // MARK: This Mac → Drone

    /// Makes the copy match this Mac. Call `pull` first when the Drone may
    /// have changes that are not here yet.
    func push() async throws {
        let snapshot = try await takeSnapshot()
        if let base = try await syncedState(), base.tree == snapshot.tree, base.parent == snapshot.parent { return }
        // `sent` moves before the copy does and `base` goes with it, so an
        // interrupted push is recognized and simply repeated.
        try await git(["update-ref", "-d", "\(refs)/base"])
        try await git(["update-ref", "\(refs)/sent", snapshot.commit])
        try await serve(Script.fetch(folder: folder, from: "\(refs)/sent", depth: Self.historyDepth))
        let branch = try? await git(["symbolic-ref", "--short", "-q", "HEAD"])
        let answer = try await shell.text(
            Script.checkOut(folder: folder, commit: snapshot.commit, parent: snapshot.parent, branch: branch ?? ""),
            timeout: Self.transferTimeout
        )
        guard answer.hasSuffix("ok \(snapshot.commit)") else { throw Failure.copyFailed(String(answer.suffix(300))) }
    }

    /// The last state both sides agreed on, if the copy is still there with it.
    private func syncedState() async throws -> Snapshot? {
        guard let sent = try await snapshot(at: "\(refs)/sent"),
              try await shell.text(Script.synced(folder: folder)) == sent.commit else { return nil }
        return try await snapshot(at: "\(refs)/base") ?? sent
    }

    // MARK: Drone → this Mac

    /// Merges the copy's changes into this Mac's files.
    func pull() async throws -> Changes {
        guard let base = try await syncedState() else { return Changes() }
        var drone = try await readCopy(withHistory: true)
        if drone.tree == base.tree, drone.parent == base.parent { return Changes() }
        do { try await fetch(drone.commit) } catch is Failure {
            // History that does not reach back to this Mac's cannot be fetched
            // here; the files still can.
            drone = try await readCopy(withHistory: false)
            try await fetch(drone.commit)
        }
        var changes = Changes()
        if drone.tree != base.tree { changes = try await merge(drone.commit, base: base.commit) }
        let commitsRef = "refs/blau/drone-commits/\(id.prefix(8))"
        let reported = try? await git(["rev-parse", "-q", "--verify", commitsRef])
        if let head = drone.parent, head != base.parent, head != reported {
            let known = ["HEAD"] + [base.parent, reported].compactMap { $0 }
            changes.commits = Int(try await git(["rev-list", "--count", head, "--not"] + known)) ?? 0
            if changes.commits > 0 {
                try await git(["update-ref", commitsRef, head])
                changes.commitsRef = commitsRef
            }
        }
        try await git(["update-ref", "\(refs)/base", drone.commit])
        return changes
    }

    private func readCopy(withHistory: Bool) async throws -> Snapshot {
        let answer = try await shell.text(Script.snapshot(folder: folder, withHistory: withHistory), timeout: .seconds(300))
        let words = (answer.split(separator: "\n").last ?? "").split(separator: " ").map(String.init)
        guard words.count == 4, words[0] == "ok", words[1...2].allSatisfy(Self.isObjectID), words[3] == "-" || Self.isObjectID(words[3])
        else { throw Failure.copyFailed(String(answer.suffix(300))) }
        return Snapshot(commit: words[1], tree: words[2], parent: words[3] == "-" ? nil : words[3])
    }

    private func merge(_ drone: String, base: String) async throws -> Changes {
        // Files saved here between the snapshot and the patch make the patch
        // refuse as a whole, so take a new snapshot and try again.
        for attempt in 1... {
            let mine = try await takeSnapshot().commit
            var changes = Changes()
            // The merged tree, then every conflicting path.
            let merged = try await run(["merge-tree", "--write-tree", "--no-messages", "--name-only", "-z",
                                        "--merge-base=\(base)", mine, drone], accepting: [0, 1])
            let fields = merged.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            guard let tree = fields.first, Self.isObjectID(tree) else { throw Failure.git("The changes could not be merged.") }
            changes.conflicts = Array(Set(fields.dropFirst())).sorted()
            if !changes.conflicts.isEmpty {
                changes.conflictCommit = drone
                try await git(["update-ref", "\(refs)/conflicts/\(drone.prefix(12))", drone])
                if changes.conflicts.count > Self.maximumConflicts { return changes }
            }
            let patch = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).patch")
            defer { try? FileManager.default.removeItem(at: patch) }
            try await git(["diff-tree", "-r", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv",
                           "--ignore-submodules=all", "--src-prefix=a/", "--dst-prefix=b/", "--output=\(patch.path)",
                           mine, tree, "--", "."] + changes.conflicts.map { ":(exclude,top,literal)\($0)" })
            guard let size = try? patch.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { return changes }
            do {
                try await git(["apply", "--whitespace=nowarn", patch.path], timeout: .seconds(300))
                return changes
            } catch {
                if attempt == 3 { throw error }
            }
        }
        fatalError("unreachable")
    }

    // MARK: Ending

    /// Deletes the copy, but only while it holds nothing that is not here.
    func removeCopy() async throws {
        guard let base = try await syncedState() else { return }
        let answer = try await shell.text(Script.remove(folder: folder, tree: base.tree, head: base.parent), timeout: .seconds(300))
        guard answer.hasSuffix("ok") else { throw Failure.copyFailed(String(answer.suffix(300))) }
        for name in ["sent", "base", "result"] { try await git(["update-ref", "-d", "\(refs)/\(name)"]) }
    }

    // MARK: Git on this Mac

    private func takeSnapshot() async throws -> Snapshot {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: index) }
        // Starting from the user's index keeps files Git tracks although they
        // are ignored, and avoids reading every unchanged file again.
        try? FileManager.default.copyItem(at: gitDirectory.appendingPathComponent("index"), to: index)
        let own = ["GIT_INDEX_FILE": index.path]
        try await git(["add", "-A", "--", "."], environment: own, timeout: .seconds(300))
        let tree = try await git(["write-tree"], environment: own)
        let parent = try? await git(["rev-parse", "-q", "--verify", "HEAD^{commit}"])
        let commit = try await git(["commit-tree", tree, "-m", "Pilot snapshot"] + (parent.map { ["-p", $0] } ?? []))
        return Snapshot(commit: commit, tree: tree, parent: parent)
    }

    private func snapshot(at ref: String) async throws -> Snapshot? {
        guard let text = try? await git(["show", "-s", "--format=%H %T %P", "\(ref)^{commit}", "--"]) else { return nil }
        let words = text.split(separator: " ").map(String.init)
        return words.count >= 2 ? Snapshot(commit: words[0], tree: words[1], parent: words.count > 2 ? words[2] : nil) : nil
    }

    /// Lets the Drone fetch from this repository, showing it only this chat's refs.
    private func serve(_ script: String) async throws {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Failure.git("No socket is available.") }
        let bridge = DroneTerminalBridge(connected: ends[0])
        let theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        let pipe: DronePipe
        do { pipe = try await DronePipe.open(script, endpoint: shell.endpoint) } catch {
            bridge.close()
            throw error
        }
        let process = Process()
        process.executableURL = Self.gitURL
        process.arguments = Self.options + ["-c", "transfer.hideRefs=refs", "-c", "transfer.hideRefs=!\(refs)", "upload-pack", root.path]
        process.environment = Self.gitEnvironment(environment)
        process.standardInput = theirs
        process.standardOutput = theirs
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            bridge.close()
            await pipe.close()
            throw error
        }
        try? theirs.close()
        try await pipe.finish(within: Self.transferTimeout) { try await pipe.join(bridge, waitsForRemote: true) }
    }

    private func fetch(_ commit: String) async throws {
        let bridge = try DroneTerminalBridge()
        defer { bridge.close() }
        let pipe = try await DronePipe.open(Script.serve(folder: folder), endpoint: shell.endpoint)
        async let joined: Void = pipe.finish(within: Self.transferTimeout) {
            try await pipe.join(bridge, maximumOutput: Self.maximumPullBytes)
        }
        do {
            try await git(
                ["-c", "fetch.fsckObjects=true", "fetch", "-q", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance",
                 "--no-recurse-submodules", "ssh://drone/copy", "+refs/blau/result:\(refs)/result"],
                environment: ["GIT_SSH_VARIANT": "simple", "GIT_SSH_COMMAND": "/bin/sh -c 'exec /usr/bin/nc -U \"$PILOT_SOCKET\"' relay",
                              "PILOT_SOCKET": bridge.path],
                timeout: Self.transferTimeout
            )
        } catch {
            await pipe.close()
            _ = try? await joined
            throw error
        }
        await pipe.close()
        _ = try? await joined
        guard try await git(["rev-parse", "\(refs)/result"]) == commit else { throw Failure.git("The Drone sent different changes.") }
    }

    @discardableResult
    private func git(_ arguments: [String], environment extra: [String: String] = [:], timeout: Duration = .seconds(60)) async throws -> String {
        try await Self.git(arguments, in: root, environment.merging(extra) { $1 }, timeout: timeout)
    }

    private func run(_ arguments: [String], accepting: Set<Int32>) async throws -> Data {
        try await Self.run(arguments, in: root, environment, timeout: .seconds(300), accepting: accepting)
    }

    private static let gitURL = URL(fileURLWithPath: "/usr/bin/git")
    /// The user's hooks and background maintenance have no part in this.
    private static let options = ["-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "advice.addEmbeddedRepo=false"]

    private static func gitEnvironment(_ base: [String: String]) -> [String: String] {
        var environment = base.filter { !$0.key.hasPrefix("GIT_") || $0.key.hasPrefix("GIT_SSH") || $0.key == "GIT_INDEX_FILE" }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        for role in ["AUTHOR", "COMMITTER"] {
            environment["GIT_\(role)_NAME"] = "Pilot"
            environment["GIT_\(role)_EMAIL"] = "pilot@localhost"
        }
        return environment
    }

    private static func git(
        _ arguments: [String], in directory: URL, _ environment: [String: String], timeout: Duration = .seconds(60)
    ) async throws -> String {
        String(decoding: try await run(arguments, in: directory, environment, timeout: timeout), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
    }

    private static func run(
        _ arguments: [String], in directory: URL, _ environment: [String: String], timeout: Duration, accepting: Set<Int32> = [0]
    ) async throws -> Data {
        let result: ProcessRunResult
        do {
            result = try await ProcessRunner.run(ProcessInvocation(
                executableURL: gitURL, arguments: options + arguments, currentDirectoryURL: directory,
                environment: gitEnvironment(environment), timeout: timeout, standardOutputLimit: 8 * 1_048_576,
                qualityOfService: .userInitiated
            ))
        } catch ProcessRunnerError.nonZeroExit(let failed) {
            result = failed
        }
        guard case .exit(let status) = result.termination, accepting.contains(status), !result.standardOutputTruncated else {
            let detail = String(decoding: result.standardError, as: UTF8.self).split(separator: "\n").last.map(String.init)
            throw Failure.git(String((detail ?? "Git could not finish.").prefix(300)))
        }
        return result.standardOutput
    }

    private static func isObjectID(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

// MARK: - Commands on the Drone

extension DroneProjectSync {
    /// Shell text for the Drone. `.git/blau-synced` names the commit the copy
    /// was last made from and exists only while the copy is complete, so a
    /// half-written copy can never be read as deleted files.
    enum Script {
        private static func prelude(_ folder: String) -> String {
            """
            F=\(DroneShellCommand.quoted(folder))
            export GIT_LFS_SKIP_SMUDGE=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C
            export GIT_AUTHOR_NAME=Pilot GIT_AUTHOR_EMAIL=pilot@localhost GIT_COMMITTER_NAME=Pilot GIT_COMMITTER_EMAIL=pilot@localhost
            G='git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c gc.auto=0 -c advice.addEmbeddedRepo=false'

            """
        }

        /// Prints the tree of everything in the copy that Git does not ignore.
        /// Its own index still lists every file that was sent.
        private static let tree = """
            tree() {
              rm -f .git/blau-index.lock
              GIT_INDEX_FILE="$PWD/.git/blau-index" $G add -A -- . && GIT_INDEX_FILE="$PWD/.git/blau-index" $G write-tree
            }

            """

        static func fetch(folder: String, from ref: String, depth: Int) -> String {
            prelude(folder) + """
            exec 3<&0 4>&1 </dev/null >/dev/null
            mkdir -p "$F" && cd "$F" && { [ -d .git ] || git init -q; } || exit 1
            export GIT_SSH_VARIANT=simple GIT_SSH_COMMAND='/bin/sh -c "cat <&3 & cat >&4; kill \\$! 2>/dev/null; :" relay'
            $G fetch -q --no-tags --no-write-fetch-head --no-recurse-submodules --depth=\(depth) ssh://pilot/project '+\(ref):refs/blau/sent'
            """
        }

        static func synced(folder: String) -> String {
            prelude(folder) + "cat \"$F/.git/blau-synced\" 2>/dev/null"
        }

        static func checkOut(folder: String, commit: String, parent: String?, branch: String) -> String {
            prelude(folder) + tree + """
            cd "$F" || exit 1
            exec 2>&1
            [ "$($G rev-parse -q --verify refs/blau/sent)" = \(commit) ] || { echo 'The project did not arrive.'; exit 1; }
            before=$(tree) && $G update-ref refs/blau/before "$($G commit-tree "$before" -m 'Before a Pilot copy')" || exit 1
            rm -f .git/blau-synced
            GIT_INDEX_FILE="$PWD/.git/blau-index" $G read-tree --reset -u \(commit) || exit 1
            P=\(parent ?? "")
            B=\(DroneShellCommand.quoted(branch))
            if [ -n "$P" ] && [ "$(cat .git/blau-head 2>/dev/null)" != "$P" ]; then
              ! $G rev-parse -q --verify HEAD >/dev/null || $G update-ref refs/blau/previous-head HEAD
              if [ -n "$B" ]; then
                $G symbolic-ref HEAD "refs/heads/$B" && $G update-ref "refs/heads/$B" "$P" || exit 1
              else
                $G update-ref --no-deref HEAD "$P" || exit 1
              fi
              rm -f .git/index.lock
              $G read-tree "$P" && printf %s "$P" >.git/blau-head || exit 1
              $G update-index -q --refresh >/dev/null
            fi
            printf %s \(commit) >.git/blau-synced
            echo ok \(commit)
            """
        }

        static func snapshot(folder: String, withHistory: Bool) -> String {
            prelude(folder) + tree + """
            exec 2>&1
            cd "$F" && [ -s .git/blau-synced ] || exit 1
            t=$(tree) || { echo "$t"; exit 1; }
            h=\(withHistory ? "$($G rev-parse -q --verify HEAD)" : "")
            c=$($G commit-tree "$t" ${h:+-p "$h"} -m 'Drone snapshot') && $G update-ref refs/blau/result "$c" || exit 1
            echo ok "$c" "$t" "${h:--}"
            """
        }

        static func serve(folder: String) -> String {
            prelude(folder) + "exec $G -c transfer.hideRefs=refs -c 'transfer.hideRefs=!refs/blau/result' upload-pack \"$F\""
        }

        static func remove(folder: String, tree expected: String, head: String?) -> String {
            prelude(folder) + tree + """
            [ ! -L "$F" ] && [ -s "$F/.git/blau-synced" ] || exit 1
            ( cd "$F" && [ "$(tree)" = \(expected) ] && [ "$($G rev-parse -q --verify HEAD)" = "\(head ?? "")" ] ) || {
              echo 'The copy has changes that are not on this Mac.'; exit 1
            }
            rm -rf -- "$F" && echo ok
            """
        }
    }
}
