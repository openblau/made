import CryptoKit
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

    private struct CleanBaseline: Equatable {
        var localGeneration: UInt64
        var remoteGeneration: UInt64
        var syncedCommit: String
        var canonicalRemoteFolder: String
    }

    private struct RawDiffEntry: Equatable {
        var oldMode: String
        var newMode: String
        var oldBlob: String
        var newBlob: String
        var status: String
        var path: String
    }

    private enum BinaryMergeError: Error { case concurrentLocalEdit }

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
    nonisolated let watcher: DroneProjectWatcher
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
    private var cleanBaseline: CleanBaseline?
    private var hasRecordedWarmCopy = false
    /// Diagnostic counters for tests verifying clean-skip and delta behavior.
    private(set) var gitSpawnCount = 0
    private(set) var remoteObjectsQueryCount = 0
    private(set) var directBinaryMergeCount = 0

    private var refs: String { "refs/blau/drone/\(id)" }

    var lastSyncedCanonicalFolder: String? { cleanBaseline?.canonicalRemoteFolder }
    var lastRemoteGeneration: UInt64? { cleanBaseline?.remoteGeneration }
    var lastSyncedCommit: String? { cleanBaseline?.syncedCommit }

    /// The default is enough for `git log` and `git blame` without the whole past.
    static func open(
        directory: String, id: UUID, shell: DroneShell, environment: [String: String], historyDepth: Int = 50,
        onRootInvalidated: (@Sendable () -> Void)? = nil,
        recordSync: (@Sendable (URL, String) async throws -> Void)? = nil
    ) async throws -> DroneProjectSync {
        let directory = URL(fileURLWithPath: directory, isDirectory: true)
        guard let text = try? await git(["rev-parse", "--show-toplevel", "--absolute-git-dir", "--show-prefix"], in: directory, environment)
        else { throw Failure.notARepository }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines[0].hasPrefix("/"), lines[1].hasPrefix("/") else { throw Failure.notARepository }
        return DroneProjectSync(
            root: URL(fileURLWithPath: lines[0], isDirectory: true), gitDirectory: URL(fileURLWithPath: lines[1], isDirectory: true),
            subfolder: lines.count > 2 ? lines[2] : "", id: id.uuidString.lowercased(), shell: shell, environment: environment,
            historyDepth: historyDepth, onRootInvalidated: onRootInvalidated, recordSync: recordSync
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
        onRootInvalidated: (@Sendable () -> Void)?,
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
        watcher = DroneProjectWatcher(root: root, gitDirectory: gitDirectory, onRootInvalidated: onRootInvalidated)
    }

    deinit {
        watcher.stop()
    }

    func stopWatcher() {
        watcher.stop()
    }

    func invalidateCleanBaseline() {
        cleanBaseline = nil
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

    /// `pull` and then `push`. When FSEvents and the `exec.v1` remote dirty-generation
    /// probe report zero local or remote changes, skips `takeFiles()`, `Script.snapshot`,
    /// and `Script.checkOut` with 0 git spawns.
    func update(limit: Int? = nil, report: @escaping DroneObjectTransfer.Report = { _ in }) async throws -> Changes {
        if let baseline = cleanBaseline, let client = await shell.endpoint(), client.supportsWarmExec {
            async let localGen = watcher.flush()
            if let probe = try? await client.probeWarmCopy(folder: folder),
               probe.syncedCommit == baseline.syncedCommit,
               probe.dirtyGeneration == baseline.remoteGeneration,
               await localGen == baseline.localGeneration {
                if !hasRecordedWarmCopy {
                    try? await recordSync?(root, baseline.syncedCommit)
                    hasRecordedWarmCopy = true
                }
                defer { unreported = Changes() }
                return unreported
            }
            cleanBaseline = nil
        }

        let preLocalGen = await watcher.flush()
        async let early = takeFiles()
        let pulled = try await pullChanges()
        unreported = unreported.followed(by: pulled.changes)
        var files = try? await early
        // The merge changed files here after they were listed.
        var postPullLocalGen = preLocalGen
        if files == nil || pulled.hasNewFiles {
            postPullLocalGen = await watcher.flush()
            files = try await takeFiles()
        }
        var syncedCommit: String?
        if let files {
            syncedCommit = try await push(files, base: pulled.synced, limit: limit, report: report)
        }
        if let syncedCommit {
            await refreshCleanBaselineIfUnchanged(expectedLocalGen: postPullLocalGen, syncedCommit: syncedCommit)
        }
        defer { unreported = Changes() }
        return unreported
    }

    func prepareDependencies() async throws -> DroneProjectSetup.Environment {
        guard DroneProjectSetup.needsSetup(at: root, relative: subfolder) else { return .init() }
        return try await DroneProjectSetup.prepare(shell: shell, folder: folder, relative: subfolder)
    }

    /// Runs bounded idle `git maintenance run --auto` / `git gc --auto` on the Drone copy.
    func runMaintenance() async {
        _ = try? await shell.text(Script.maintenance(folder: folder), timeout: .seconds(60))
    }

    // MARK: This Mac → Drone

    /// Makes the copy match this Mac. Call `pull` first when the Drone may
    /// have changes that are not here yet.
    ///
    /// With a `limit`, sends nothing and fails when there is more to send. What
    /// an interrupted push has sent stays on the Drone and is not sent again.
    func push(limit: Int? = nil, report: @escaping DroneObjectTransfer.Report = { _ in }) async throws {
        let preLocalGen = await watcher.flush()
        let syncedCommit = try await push(try await takeFiles(), base: try await syncedState(), limit: limit, report: report)
        await refreshCleanBaselineIfUnchanged(expectedLocalGen: preLocalGen, syncedCommit: syncedCommit)
    }

    @discardableResult
    private func push(_ files: Files, base: Snapshot?, limit: Int?, report: @escaping DroneObjectTransfer.Report) async throws -> String {
        if let base, base.tree == files.tree, base.parent == files.parent {
            try await recordSync?(root, base.commit)
            hasRecordedWarmCopy = true
            return base.commit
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
        hasRecordedWarmCopy = true
        return snapshot.commit
    }

    private func refreshCleanBaselineIfUnchanged(expectedLocalGen: UInt64, syncedCommit: String) async {
        guard let client = await shell.endpoint(), client.supportsWarmExec else {
            cleanBaseline = nil
            return
        }
        guard let probe = try? await client.probeWarmCopy(folder: folder),
              probe.syncedCommit == syncedCommit,
              let canonical = probe.canonicalFolder else {
            cleanBaseline = nil
            return
        }
        let postLocalGen = await watcher.flush()
        guard postLocalGen == expectedLocalGen else {
            cleanBaseline = nil
            return
        }
        cleanBaseline = CleanBaseline(
            localGeneration: postLocalGen,
            remoteGeneration: probe.dirtyGeneration,
            syncedCommit: syncedCommit,
            canonicalRemoteFolder: canonical
        )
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
        } else if let base {
            // The synced marker confirms the exact base tree (and base parent tree, if any) on
            // this worker. Older history can be shallow, so subtract those trees rather than
            // assuming ancestor commits beyond historyDepth exist on the Drone.
            let history = Self.lines(try await run(["log", "--format=%H %T", "--max-count=\(historyDepth + 1)", snapshot.commit], accepting: [0]))
            var trees = Set<String>()
            for line in history {
                let pair = line.split(separator: " ").map(String.init)
                guard pair.count == 2, Self.isObjectID(pair[0]), Self.isObjectID(pair[1]) else { throw Failure.git("Invalid Git history record.") }
                commits.append(pair[0])
                trees.insert(pair[1])
            }
            var excludes = ["^" + base.tree]
            if let baseParent = base.parent, Self.isObjectID(baseParent),
               let parentTree = try? await git(["rev-parse", "-q", "--verify", "\(baseParent)^{tree}"]),
               Self.isObjectID(parentTree), parentTree != base.tree {
                excludes.append("^" + parentTree)
            }
            let revisions = (trees.sorted() + excludes).joined(separator: "\n") + "\n"
            ids = Self.lines(try await run(["rev-list", "--objects", "--no-object-names", "--stdin"], accepting: [0], input: Data(revisions.utf8)))
            ids += commits.filter { $0 != base.commit }
        } else {
            remoteObjectsQueryCount += 1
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
        guard let state = await localState() else { return nil }
        let remoteSynced: String?
        if let client = await shell.endpoint(), client.supportsWarmExec,
           let probe = try? await client.probeWarmCopy(folder: folder) {
            remoteSynced = probe.syncedCommit
        } else {
            remoteSynced = try await shell.text(Script.synced(folder: folder))
        }
        guard remoteSynced == state.sent else { return nil }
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
    /// When `remoteGeneration` matches the last clean remote generation (e.g. from `exec.v1`
    /// exit notification), skips remote `Script.snapshot` and local git completely.
    func pull(remoteGeneration: UInt64? = nil, requireSyncedWorkspace: Bool = false) async throws -> Changes {
        if !requireSyncedWorkspace, let baseline = cleanBaseline {
            if let remoteGeneration, remoteGeneration == baseline.remoteGeneration {
                return Changes()
            }
            if remoteGeneration == nil, let client = await shell.endpoint(), client.supportsWarmExec,
               let probe = try? await client.probeWarmCopy(folder: folder),
               probe.syncedCommit == baseline.syncedCommit,
               probe.dirtyGeneration == baseline.remoteGeneration {
                return Changes()
            }
        }
        let pulled = try await pullChanges()
        if requireSyncedWorkspace, pulled.synced == nil {
            throw Failure.copyFailed("The Drone workspace is missing or its synchronization record has changed.")
        }
        if pulled.hasNewFiles {
            cleanBaseline = nil
        } else if let synced = pulled.synced, var baseline = cleanBaseline, baseline.syncedCommit == synced.commit,
                  let client = await shell.endpoint(), client.supportsWarmExec,
                  let probe = try? await client.probeWarmCopy(folder: folder),
                  probe.syncedCommit == baseline.syncedCommit {
            baseline.remoteGeneration = probe.dirtyGeneration
            cleanBaseline = baseline
        }
        return pulled.changes
    }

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
        if drone.tree != base.tree { changes = try await merge(drone.commit, base: base) }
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
        try? await recordSync?(root, drone.commit)
        hasRecordedWarmCopy = true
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

    private func pruneConflictRefs(keeping current: String) async throws {
        let prefix = refs + "/conflicts/"
        let list = try await git(["for-each-ref", "--sort=-committerdate", "--format=%(objectname) %(committerdate:unix) %(refname)", prefix])
        let cutoff = Int(Date().timeIntervalSince1970) - 14 * 24 * 3600
        var retained = 1
        var deletions: [String] = []
        for line in list.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 3, Self.isObjectID(fields[0]), let date = Int(fields[1]),
                  fields[2] == prefix + fields[0].prefix(12), fields[0] != current else { continue }
            if retained < 32 && date >= cutoff { retained += 1 } else {
                deletions.append("delete " + fields[2] + " " + fields[0])
            }
        }
        if !deletions.isEmpty {
            _ = try await run(["update-ref", "--stdin"], accepting: [0], input: Data((deletions.joined(separator: "\n") + "\n").utf8))
        }
    }

    /// Multiple Drones may return edits to one checkout together. Serialize the
    /// local snapshot, merge and apply sequence while transfers stay parallel.
    private actor MergeQueue {
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func acquire(_ root: String) async {
            if waiters[root] == nil { waiters[root] = []; return }
            await withCheckedContinuation { waiters[root, default: []].append($0) }
        }

        func release(_ root: String) {
            if waiters[root]?.isEmpty == false { waiters[root]?.removeFirst().resume() } else { waiters[root] = nil }
        }
    }

    private static let merges = MergeQueue()

    private func merge(_ drone: String, base: Snapshot) async throws -> Changes {
        await Self.merges.acquire(root.path)
        defer { Task { await Self.merges.release(root.path) } }
        try Task.checkCancellation()
        // Files saved here between the snapshot and the patch make the patch
        // refuse as a whole, so take a new snapshot and try again.
        for attempt in 1... {
            let files = try await takeFiles()
            // Skip creating a new loose commit when local files are unchanged since base.
            let mine: String
            if files.tree == base.tree, files.parent == base.parent {
                mine = base.commit
            } else {
                mine = try await takeSnapshot(of: files).commit
            }
            var changes = Changes()
            // The merged tree, then every conflicting path.
            let merged = try await run(["merge-tree", "--write-tree", "--no-messages", "--name-only", "-z",
                                        "--merge-base=\(base.commit)", mine, drone], accepting: [0, 1])
            let fields = merged.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            guard let tree = fields.first, Self.isObjectID(tree) else { throw Failure.git("The changes could not be merged.") }
            changes.conflicts = Array(Set(fields.dropFirst())).sorted()
            if !changes.conflicts.isEmpty {
                changes.conflictCommit = drone
                try await git(["update-ref", "\(refs)/conflicts/\(drone.prefix(12))", drone])
                try await pruneConflictRefs(keeping: drone)
                if changes.conflicts.count > Self.maximumConflicts { return changes }
            }
            let conflictSet = Set(changes.conflicts)
            let directBinaries = try await nonConflictingBinaryEntries(from: mine, to: tree, excluding: conflictSet)
            let excludedPaths = changes.conflicts + directBinaries.map(\.path)

            do {
                try verifyBinaryPreconditions(directBinaries)
                let patch = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-drone-\(UUID().uuidString).patch")
                defer { try? FileManager.default.removeItem(at: patch) }
                try await git(["diff-tree", "-r", "--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv",
                               "--ignore-submodules=all", "--src-prefix=a/", "--dst-prefix=b/", "--output=\(patch.path)",
                               mine, tree, "--", "."] + excludedPaths.map { ":(exclude,top,literal)\($0)" })
                if let size = try? patch.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                    try await git(["apply", "--whitespace=nowarn", patch.path], timeout: .seconds(300))
                }
                if !directBinaries.isEmpty {
                    try await applyDirectBinaries(directBinaries)
                    directBinaryMergeCount += directBinaries.count
                }
                return changes
            } catch {
                if attempt == 3 { throw error }
            }
        }
        fatalError("unreachable")
    }

    // MARK: Direct Binary Blob Merge

    private func nonConflictingBinaryEntries(
        from mine: String, to tree: String, excluding conflicts: Set<String>
    ) async throws -> [RawDiffEntry] {
        async let rawData = run(
            ["diff-tree", "-r", "-z", "--raw", "--no-abbrev", "--no-renames", "--ignore-submodules=all", mine, tree],
            accepting: [0]
        )
        async let numstatData = run(
            ["diff-tree", "-r", "-z", "--numstat", "--no-renames", "--ignore-submodules=all", mine, tree],
            accepting: [0]
        )
        let binaryPaths = Self.parseBinaryPaths(fromNumstat: try await numstatData)
        guard !binaryPaths.isEmpty else { return [] }
        let entries = Self.parseRawDiffEntries(try await rawData)
        let regularModes: Set<String> = ["100644", "100755"]
        return entries.filter { entry in
            guard !conflicts.contains(entry.path), binaryPaths.contains(entry.path) else { return false }
            switch entry.status {
            case "A": return regularModes.contains(entry.newMode) && Self.isObjectID(entry.newBlob)
            case "M": return regularModes.contains(entry.oldMode) && regularModes.contains(entry.newMode)
                && Self.isObjectID(entry.oldBlob) && Self.isObjectID(entry.newBlob)
            case "D": return regularModes.contains(entry.oldMode) && Self.isObjectID(entry.oldBlob)
            default: return false
            }
        }
    }

    private static func parseBinaryPaths(fromNumstat data: Data) -> Set<String> {
        var paths = Set<String>()
        for field in data.split(separator: 0) {
            // Binary entry format in `diff-tree --numstat -z`: "-\t-\t<path>"
            guard field.count > 4,
                  field[field.startIndex] == 45,
                  field[field.index(field.startIndex, offsetBy: 1)] == 9,
                  field[field.index(field.startIndex, offsetBy: 2)] == 45,
                  field[field.index(field.startIndex, offsetBy: 3)] == 9
            else { continue }
            let pathStart = field.index(field.startIndex, offsetBy: 4)
            if let path = String(data: field[pathStart...], encoding: .utf8), !path.isEmpty {
                paths.insert(path)
            }
        }
        return paths
    }

    private static func parseRawDiffEntries(_ data: Data) -> [RawDiffEntry] {
        let fields = data.split(separator: 0)
        var result: [RawDiffEntry] = []
        var idx = 0
        while idx + 1 < fields.count {
            let meta = fields[idx]
            let pathField = fields[idx + 1]
            idx += 2
            guard meta.first == 58,
                  let metaText = String(data: meta.dropFirst(), encoding: .utf8),
                  let path = String(data: pathField, encoding: .utf8),
                  !path.isEmpty
            else { continue }
            let words = metaText.split(separator: " ").map(String.init)
            guard words.count == 5 else { continue }
            result.append(RawDiffEntry(
                oldMode: words[0], newMode: words[1], oldBlob: words[2], newBlob: words[3], status: words[4], path: path
            ))
        }
        return result
    }

    private func verifyBinaryPreconditions(_ entries: [RawDiffEntry]) throws {
        for entry in entries {
            let destination = try resolveSafeLocalPath(entry.path)
            var info = stat()
            let exists = lstat(destination.path, &info) == 0
            switch entry.status {
            case "A":
                guard !exists else { throw BinaryMergeError.concurrentLocalEdit }
            case "M", "D":
                guard exists, (info.st_mode & S_IFMT) == S_IFREG else { throw BinaryMergeError.concurrentLocalEdit }
                guard try Self.gitBlobOID(at: destination, sha256: entry.oldBlob.utf8.count == 64) == entry.oldBlob else {
                    throw BinaryMergeError.concurrentLocalEdit
                }
            default:
                break
            }
        }
    }

    private func applyDirectBinaries(_ entries: [RawDiffEntry]) async throws {
        for entry in entries {
            let destination = try resolveSafeLocalPath(entry.path)
            switch entry.status {
            case "A", "M":
                let parent = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                _ = try resolveSafeLocalPath(entry.path)
                let mode: mode_t = entry.newMode == "100755" ? 0o755 : 0o644
                let temp = parent.appendingPathComponent(".pilot-blob-\(UUID().uuidString).tmp")
                var openFD = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
                guard openFD >= 0 else { throw Failure.git("Could not create temporary file for binary merge.") }
                do {
                    try await streamGitBlob(entry.newBlob, to: openFD)
                    guard Darwin.fchmod(openFD, mode) == 0 else {
                        throw Failure.git("Could not set permissions on binary merge file.")
                    }
                    let closed = Darwin.close(openFD)
                    openFD = -1
                    guard closed == 0 else {
                        throw Failure.git("Could not finalize binary merge file.")
                    }
                    guard Darwin.rename(temp.path, destination.path) == 0 else {
                        throw Failure.git("Could not rename merged binary into place.")
                    }
                } catch {
                    if openFD >= 0 { _ = Darwin.close(openFD) }
                    _ = Darwin.unlink(temp.path)
                    throw error
                }
            case "D":
                if Darwin.unlink(destination.path) != 0 && errno != ENOENT {
                    throw Failure.git("Could not remove deleted binary file.")
                }
                pruneEmptyParents(startingAt: destination.deletingLastPathComponent())
            default:
                break
            }
        }
    }

    private func streamGitBlob(_ oid: String, to fd: Int32) async throws {
        gitSpawnCount += 1
        let rootURL = root
        let env = Self.gitEnvironment(environment)
        let args = Self.options + ["cat-file", "blob", oid]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = Self.gitURL
                process.arguments = args
                process.currentDirectoryURL = rootURL
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                let stderr = Pipe()
                process.standardError = stderr
                do {
                    try process.run()
                    _ = stderr.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                        continuation.resume(throwing: Failure.git("git cat-file failed while applying binary blob."))
                        return
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: Failure.git("git cat-file could not start."))
                }
            }
        }
    }

    private func resolveSafeLocalPath(_ relativePath: String) throws -> URL {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.utf8.contains(0),
              !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" })
        else { throw Failure.git("Unsafe path in merge.") }
        var current = root
        for component in components.dropLast() {
            current = current.appendingPathComponent(component, isDirectory: true)
            var info = stat()
            if lstat(current.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Failure.git("Symlink or file blocks directory path in merge.") }
            }
        }
        return current.appendingPathComponent(components.last!, isDirectory: false)
    }

    private func pruneEmptyParents(startingAt directory: URL) {
        let canonicalRoot = watcher.root.path
        var current = directory.standardized
        if let resolved = realpath(current.path, nil) {
            defer { free(resolved) }
            current = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        while current.path.hasPrefix(canonicalRoot + "/") {
            guard Darwin.rmdir(current.path) == 0 else { break }
            current = current.deletingLastPathComponent()
        }
    }

    private static func gitBlobOID(at url: URL, sha256: Bool) throws -> String {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BinaryMergeError.concurrentLocalEdit }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw BinaryMergeError.concurrentLocalEdit
        }
        let header = Data("blob \(info.st_size)\0".utf8)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        if sha256 {
            var hasher = SHA256()
            hasher.update(data: header)
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                hasher.update(data: buffer.prefix(n))
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } else {
            var hasher = Insecure.SHA1()
            hasher.update(data: header)
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                hasher.update(data: buffer.prefix(n))
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    // MARK: Ending

    /// Deletes the copy, but only while it holds nothing that is not here.
    func removeCopy() async throws {
        guard let base = try await syncedState() else { return }
        let answer = try await shell.text(Script.remove(folder: folder, tree: base.tree, head: base.parent), timeout: .seconds(300))
        guard answer.hasSuffix("ok") else { throw Failure.copyFailed(String(answer.suffix(300))) }
        cleanBaseline = nil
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
        // are ignored, and avoids reading every unchanged file again. Copy by
        // reading bytes rather than `FileManager.copyItem` so APFS `clonefile`
        // does not emit an inode-metadata FSEvent on `.git/index`.
        Self.copyFileContents(from: gitDirectory.appendingPathComponent("index"), to: index)
        let own = ["GIT_INDEX_FILE": index.path]
        try await git(["-c", "core.looseCompression=1", "add", "-A", "--", "."], environment: own, timeout: Self.transferTimeout)
        let overlays = Self.overlayPaths(in: root)
        if !overlays.isEmpty {
            try await git(["-c", "core.looseCompression=1", "add", "-f", "--"] + overlays, environment: own, timeout: Self.transferTimeout)
        }
        async let parent = try? git(["rev-parse", "-q", "--verify", "HEAD^{commit}"])
        return Files(tree: try await git(["write-tree"], environment: own), parent: await parent)
    }

    private static func copyFileContents(from source: URL, to destination: URL) {
        let inFD = Darwin.open(source.path, O_RDONLY | O_CLOEXEC)
        guard inFD >= 0 else { return }
        defer { Darwin.close(inFD) }
        let outFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard outFD >= 0 else { return }
        defer { Darwin.close(outFD) }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(inFD, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            var written = 0
            while written < n {
                let w = buffer.withUnsafeBytes { raw in
                    Darwin.write(outFD, raw.baseAddress!.advanced(by: written), n - written)
                }
                if w < 0 && errno == EINTR { continue }
                guard w > 0 else { return }
                written += w
            }
        }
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
        gitSpawnCount += 1
        return try await Self.git(arguments, in: root, environment.merging(extra) { $1 }, timeout: timeout)
    }

    private func run(_ arguments: [String], accepting: Set<Int32>, input: Data? = nil) async throws -> Data {
        gitSpawnCount += 1
        return try await Self.run(arguments, in: root, environment, timeout: .seconds(300), accepting: accepting, input: input)
    }

    static let gitURL = URL(fileURLWithPath: "/usr/bin/git")
    /// The user's hooks and background maintenance have no part in this.
    static let options = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "fetch.fsckObjects=true", "-c", "transfer.fsckObjects=true", "-c", "gc.auto=0", "-c", "advice.addEmbeddedRepo=false"]

    static func gitEnvironment(_ base: [String: String]) -> [String: String] {
        var environment = base.filter { !$0.key.hasPrefix("GIT_") || $0.key.hasPrefix("GIT_SSH") || $0.key == "GIT_INDEX_FILE" }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_LFS_SKIP_SMUDGE"] = "1"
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
