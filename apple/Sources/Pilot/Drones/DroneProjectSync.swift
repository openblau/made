import Darwin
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
        /// More has to be sent than the caller wants to wait for.
        case tooLarge(Int)
    }

    struct Changes: Equatable, Sendable {
        /// Files whose Drone version was set aside, and the commit holding it.
        var conflicts: [String] = []
        var conflictCommit: String?
        /// Commits made on the Drone since the last pull, and the ref holding them.
        var commits = 0
        var commitsRef: String?

        /// These changes and the ones after them.
        func followed(by next: Changes) -> Changes {
            Changes(conflicts: Array(Set(conflicts + next.conflicts)).sorted(), conflictCommit: next.conflictCommit ?? conflictCommit,
                    commits: commits + next.commits, commitsRef: next.commitsRef ?? commitsRef)
        }
    }

    private struct Snapshot: Equatable { var commit: String, tree: String, parent: String? }

    private static let transferTimeout: Duration = .seconds(30 * 60)
    /// Room for the object names of a project with a million files.
    private static let maximumListBytes = 128 * 1_048_576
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
    /// How many of the project's commits go along.
    private let recordSync: (@Sendable (URL, String) async throws -> Void)?
    private let historyDepth: Int
    /// Merged by an `update` that then could not finish.
    private var unreported = Changes()

    private var refs: String { "refs/blau/drone/\(id)" }

    /// The default is enough for `git log` and `git blame` without the whole past.
    static func open(
        directory: String, id: UUID, shell: DroneShell, environment: [String: String], historyDepth: Int = 50,
        recordSync: (@Sendable (URL, String) async throws -> Void)? = nil
    ) async throws -> DroneProjectSync {
        let directory = URL(fileURLWithPath: directory, isDirectory: true)
        guard let text = try? await git(["rev-parse", "--show-toplevel", "--absolute-git-dir", "--show-prefix"], in: directory, environment)
        else { throw Failure.notARepository }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines[0].hasPrefix("/"), lines[1].hasPrefix("/") else { throw Failure.notARepository }
        return DroneProjectSync(
            root: URL(fileURLWithPath: lines[0], isDirectory: true), gitDirectory: URL(fileURLWithPath: lines[1], isDirectory: true),
            subfolder: lines.count > 2 ? lines[2] : "", id: id.uuidString.lowercased(), shell: shell, environment: environment, historyDepth: historyDepth, recordSync: recordSync
        )
    }

    /// The top folder of the project that holds `directory`.
    static func root(of directory: String, environment: [String: String]) async throws -> String {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        guard let root = try? await git(["rev-parse", "--show-toplevel"], in: folder, environment), root.hasPrefix("/")
        else { throw Failure.notARepository }
        return root
    }

    private init(
        root: URL, gitDirectory: URL, subfolder: String, id: String, shell: DroneShell, environment: [String: String], historyDepth: Int,
        recordSync: (@Sendable (URL, String) async throws -> Void)?
    ) {
        self.root = root
        self.gitDirectory = gitDirectory
        self.subfolder = subfolder
        self.id = id
        self.shell = shell
        self.environment = environment
        self.recordSync = recordSync
        self.historyDepth = historyDepth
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

    // MARK: Both ways

    /// `pull` and then `push`. The Drone is asked only once when there is
    /// nothing to copy, because every command run there waits for this.
    func update(limit: Int? = nil, report: @escaping DroneObjectTransfer.Report = { _ in }) async throws -> Changes {
        async let early = takeFiles()
        let pulled = try await pullChanges()
        unreported = unreported.followed(by: pulled.changes)
        var files = try? await early
        // The merge changed files here after they were listed.
        if files == nil || pulled.hasNewFiles { files = try await takeFiles() }
        if let files { try await push(files, base: pulled.synced, limit: limit, report: report) }
        defer { unreported = Changes() }
        return unreported
    }

    // MARK: This Mac → Drone

    /// Makes the copy match this Mac. Call `pull` first when the Drone may
    /// have changes that are not here yet.
    ///
    /// With a `limit`, sends nothing and fails when there is more to send. What
    /// an interrupted push has sent stays on the Drone and is not sent again.
    func push(limit: Int? = nil, report: @escaping DroneObjectTransfer.Report = { _ in }) async throws {
        try await push(try await takeFiles(), base: try await syncedState(), limit: limit, report: report)
    }

    private func push(_ files: Files, base: Snapshot?, limit: Int?, report: @escaping DroneObjectTransfer.Report) async throws {
        if let base, base.tree == files.tree, base.parent == files.parent {
            try await recordSync?(root, base.commit)
            return
        }
        let snapshot = try await takeSnapshot(of: files)
        let (objects, commits) = try await missingObjects(for: snapshot, base: base)
        let batches = DroneObjectTransfer.batches(objects)
        let bytes = batches.reduce(0) { $0 + $1.bytes }
        if let limit, bytes > limit { throw Failure.tooLarge(bytes) }
        try Task.checkCancellation()
        try await DroneObjectTransfer(root: root, folder: folder, environment: environment, shell: shell).send(batches, report: report)
        try Task.checkCancellation()
        // `sent` moves only once all objects are stored and right before `checkOut`,
        // so cancelling mid-transfer preserves the previous committed checkpoint.
        try await git(["update-ref", "-d", "\(refs)/base"])
        try await git(["update-ref", "\(refs)/sent", snapshot.commit])
        let branch = try? await git(["symbolic-ref", "--short", "-q", "HEAD"])
        let answer = try await shell.text(
            Script.checkOut(folder: folder, commit: snapshot.commit, parent: snapshot.parent, branch: branch ?? "", newCommits: commits),
            timeout: Self.transferTimeout
        )
        guard answer.hasSuffix("ok \(snapshot.commit)") else { throw Failure.copyFailed(String(answer.suffix(300))) }
        try await recordSync?(root, snapshot.commit)
    }

    /// What the copy needs for `snapshot` and does not have, and the commits
    /// whose history may end there.
    private func missingObjects(
        for snapshot: Snapshot, base: Snapshot?
    ) async throws -> (objects: [DroneObjectTransfer.Object], commits: [String]) {
        var ids: [String]
        var commits: [String] = []
        if let base, base.parent == snapshot.parent {
            // Only files changed since the last push, which the copy still has.
            ids = Self.newObjects(inDiff: try await run(
                ["diff-tree", "-r", "-t", "-z", "--raw", "--no-abbrev", "--no-renames", base.tree, snapshot.tree], accepting: [0]
            )) + [snapshot.tree, snapshot.commit]
        } else {
            let count = "--max-count=\(historyDepth + 1)"
            async let all = run(["rev-list", "--objects", "--no-object-names", count, snapshot.commit], accepting: [0])
            async let there = shell.output(Script.objects(folder: folder), limit: Self.maximumListBytes, timeout: .seconds(300))
            commits = Self.lines(try await run(["rev-list", count, snapshot.commit], accepting: [0]))
            let known = Set(Self.lines(try await there))
            ids = Self.lines(try await all).filter { !known.contains($0) }
        }
        ids = Array(Set(ids))
        guard !ids.isEmpty else { return ([], commits) }
        let details = Self.lines(try await run(
            ["cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize) %(objectsize:disk)", "--buffer"],
            accepting: [0], input: Data((ids.joined(separator: "\n") + "\n").utf8)
        ))
        let objects = try details.map { line in
            let words = line.split(separator: " ")
            guard words.count == 4, let bytes = Int(words[2]), let stored = Int(words[3]) else {
                throw Failure.git("Some of this project's files are missing from its Git repository.")
            }
            return DroneObjectTransfer.Object(id: String(words[0]), isBlob: words[1] == "blob", bytes: bytes, storedBytes: stored)
        }
        return (objects, commits)
    }

    /// The new side's objects in `git diff-tree -z --raw` output.
    static func newObjects(inDiff output: Data) -> [String] {
        output.split(separator: 0).compactMap { field in
            // ":<old mode> <new mode> <old object> <new object> <status>"
            guard field.first == 58 else { return nil }
            let words = String(decoding: field, as: UTF8.self).split(separator: " ")
            // A submodule's commit is not in this repository.
            guard words.count == 5, words[1] != "160000", words[3].contains(where: { $0 != "0" }), isObjectID(String(words[3])) else { return nil }
            return String(words[3])
        }
    }

    private static func lines(_ data: Data) -> [String] {
        data.split(separator: 10).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The last state both sides agreed on, if the copy is still there with it.
    private func syncedState() async throws -> Snapshot? {
        guard let state = await localState(), try await shell.text(Script.synced(folder: folder)) == state.sent else { return nil }
        return state.base
    }

    /// The commit last sent, and the state both sides had when they last met.
    private func localState() async -> (sent: String, base: Snapshot)? {
        guard let text = try? await git(["for-each-ref", "--format=%(refname) %(objectname) %(tree) %(parent)", "\(refs)/sent", "\(refs)/base"])
        else { return nil }
        var states: [String: Snapshot] = [:]
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            if words.count >= 3 { states[words[0]] = Snapshot(commit: words[1], tree: words[2], parent: words.count > 3 ? words[3] : nil) }
        }
        return states["\(refs)/sent"].map { ($0.commit, states["\(refs)/base"] ?? $0) }
    }

    // MARK: Drone → this Mac

    /// Merges the copy's changes into this Mac's files.
    func pull() async throws -> Changes { try await pullChanges().changes }

    private func pullChanges() async throws -> (changes: Changes, synced: Snapshot?, hasNewFiles: Bool) {
        guard let state = await localState(), let copy = try await readCopy(withHistory: true), copy.synced == state.sent
        else { return (Changes(), nil, false) }
        let base = state.base
        var drone = copy.snapshot
        if drone.tree == base.tree, drone.parent == base.parent { return (Changes(), base, false) }
        do { try await fetch(drone.commit) } catch is Failure {
            // History that does not reach back to this Mac's cannot be fetched
            // here; the files still can.
            guard let files = try await readCopy(withHistory: false)?.snapshot else { throw Failure.copyFailed("The copy is gone.") }
            drone = files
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
        return (changes, drone, drone.tree != base.tree)
    }

    /// The copy as it is now and the commit it was made from, or nil when
    /// there is no complete copy.
    private func readCopy(withHistory: Bool) async throws -> (snapshot: Snapshot, synced: String)? {
        let answer = try await shell.text(Script.snapshot(folder: folder, withHistory: withHistory), timeout: .seconds(300))
        let words = (answer.split(separator: "\n").last ?? "").split(separator: " ").map(String.init)
        if words == ["none"] { return nil }
        guard words.count == 5, words[0] == "ok", words[1...2].allSatisfy(Self.isObjectID), words[3] == "-" || Self.isObjectID(words[3])
        else { throw Failure.copyFailed(String(answer.suffix(300))) }
        return (Snapshot(commit: words[1], tree: words[2], parent: words[3] == "-" ? nil : words[3]), words[4])
    }

    private func merge(_ drone: String, base: String) async throws -> Changes {
        // Files saved here between the snapshot and the patch make the patch
        // refuse as a whole, so take a new snapshot and try again.
        for attempt in 1... {
            let mine = try await takeSnapshot(of: try await takeFiles()).commit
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

    private struct Files { var tree: String, parent: String? }

    /// Opt-in gitignored overlay files listed in `<root>/.droneinclude` (one
    /// project-relative path per line, e.g. `.env`). Refuses symlinks, absolute
    /// paths, and `..` traversal; never touches the user's real Git index.
    static func overlayPaths(in root: URL) -> [String] {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let manifest = canonicalRoot.appendingPathComponent(".droneinclude")
        var info = stat()
        guard lstat(manifest.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 64 * 1_024,
              let data = try? Data(contentsOf: manifest),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        var paths: [String] = []
        var seen = Set<String>()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("/"),
                  !line.utf8.contains(0), line.utf8.count <= 512 else { continue }
            let parts = line.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" }) else { continue }
            let normalized = parts.joined(separator: "/")
            guard seen.insert(normalized).inserted else { continue }
            let candidate = canonicalRoot.appendingPathComponent(normalized)
            var fileStat = stat()
            guard lstat(candidate.path, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else { continue }
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(prefix) else { continue }
            paths.append(normalized)
            if paths.count >= 256 { break }
        }
        return paths
    }

    /// Everything Git does not ignore, committed or not, plus opt-in `.droneinclude`
    /// overlays (such as `.env`), and the HEAD commit.
    private func takeFiles() async throws -> Files {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: index) }
        // Starting from the user's index keeps files Git tracks although they
        // are ignored, and avoids reading every unchanged file again.
        try? FileManager.default.copyItem(at: gitDirectory.appendingPathComponent("index"), to: index)
        let own = ["GIT_INDEX_FILE": index.path]
        try await git(["-c", "core.looseCompression=1", "add", "-A", "--", "."], environment: own, timeout: Self.transferTimeout)
        let overlays = Self.overlayPaths(in: root)
        if !overlays.isEmpty {
            try await git(["-c", "core.looseCompression=1", "add", "-f", "--"] + overlays, environment: own, timeout: Self.transferTimeout)
        }
        async let parent = try? git(["rev-parse", "-q", "--verify", "HEAD^{commit}"])
        return Files(tree: try await git(["write-tree"], environment: own), parent: await parent)
    }

    private func takeSnapshot(of files: Files) async throws -> Snapshot {
        let commit = try await git(["commit-tree", files.tree, "-m", "Pilot snapshot"] + (files.parent.map { ["-p", $0] } ?? []))
        return Snapshot(commit: commit, tree: files.tree, parent: files.parent)
    }

    private func fetch(_ commit: String) async throws {
        let bridge = try DroneSocketBridge()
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

    private func run(_ arguments: [String], accepting: Set<Int32>, input: Data? = nil) async throws -> Data {
        try await Self.run(arguments, in: root, environment, timeout: .seconds(300), accepting: accepting, input: input)
    }

    static let gitURL = URL(fileURLWithPath: "/usr/bin/git")
    /// The user's hooks and background maintenance have no part in this.
    static let options = ["-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "advice.addEmbeddedRepo=false"]

    static func gitEnvironment(_ base: [String: String]) -> [String: String] {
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
        _ arguments: [String], in directory: URL, _ environment: [String: String], timeout: Duration, accepting: Set<Int32> = [0],
        input: Data? = nil
    ) async throws -> Data {
        var executable = gitURL, arguments = options + arguments, environment = gitEnvironment(environment)
        if let input {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).input")
            try input.write(to: file)
            environment["PILOT_INPUT"] = file.path
            arguments = ["-c", "exec \"$0\" \"$@\" <\"$PILOT_INPUT\"", gitURL.path] + arguments
            executable = URL(fileURLWithPath: "/bin/sh")
        }
        defer { if let file = environment["PILOT_INPUT"] { try? FileManager.default.removeItem(atPath: file) } }
        let result: ProcessRunResult
        do {
            result = try await ProcessRunner.run(ProcessInvocation(
                executableURL: executable, arguments: arguments, currentDirectoryURL: directory,
                environment: environment, timeout: timeout, standardOutputLimit: maximumListBytes,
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
