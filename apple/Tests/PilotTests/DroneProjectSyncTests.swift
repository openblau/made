import CoreServices
import Foundation
@testable import Pilot
import Testing

/// Copies of real Git repositories, sent in batches to a stand-in Drone.
@Suite("Copying a project to a Drone") struct DroneProjectSyncTests {
    @Test(arguments: [true, false])
    func arrivesCompleteThroughDroppedConnections(takesInputAhead: Bool) async throws {
        let drone = try LocalDrone(takesInputAhead: takesInputAhead); defer { drone.shutDown() }
        let mac = try LocalProject(name: "assets"); defer { mac.remove() }
        mac.shell("for i in 1 2 3 4 5 6 7 8; do head -c 6000000 /dev/urandom >$i.bin; done; yes text | head -n 2000000 >long.txt; mkdir -p a/b; echo x >a/b/c")
        mac.git("add -A && git commit -qm assets && git gc -q")
        let sync = try await mac.sync(drone)
        let interrupting = Task { while !Task.isCancelled { try await Task.sleep(for: .milliseconds(60)); drone.reconnect() } }
        let seen = Seen()
        try await sync.push { seen.add($0) }
        interrupting.cancel()
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        #expect(LocalProject.shell("diff -r --exclude=.git . '\(copy.path)' && echo same", in: mac.root) == "same\n")
        #expect(seen.last.map { $0.sent == $0.total } == true && seen.last?.percent == 99)
        #expect(LocalProject.shell("git fsck --connectivity-only 2>&1 && git status --porcelain", in: copy).isEmpty)
    }

    @Test func continuesAnInterruptedCopy() async throws {
        let drone = try LocalDrone(delay: .milliseconds(60)); defer { drone.shutDown() }
        let mac = try LocalProject(name: "assets"); defer { mac.remove() }
        mac.shell("for i in $(seq 20); do head -c 5000000 /dev/urandom >$i.bin; done")
        let id = UUID()
        let first = try await mac.sync(drone, id: id)
        let push = Task { try await first.push() }
        let deadline = ContinuousClock.now + .seconds(60)
        while drone.received < 70_000_000, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        // Enough for the first pieces to be complete, whatever the Mac's load.
        #expect(drone.received >= 70_000_000)
        push.cancel()
        await #expect(throws: (any Error).self) { try await push.value }
        let before = drone.received
        #expect(before < 100_000_000)

        // Pilot was opened again; what had arrived is not sent twice.
        let sync = try await mac.sync(drone, id: id)
        #expect(try await sync.pull() == .init())
        try await sync.push()
        #expect(drone.received - before < 90_000_000)
        #expect(LocalProject.shell("diff -r --exclude=.git . '\(drone.workspace.path)/\(sync.folder)' && echo same", in: mac.root) == "same\n")
        // A small edit costs next to nothing.
        let settled = drone.received
        mac.write("note.txt", "small")
        try await sync.push()
        #expect(drone.received - settled < 100_000)
        await #expect(throws: DroneProjectSync.Failure.self) {
            mac.shell("head -c 3000000 /dev/urandom >new.bin")
            try await sync.push(limit: 1_000_000)
        }
        #expect(drone.received - settled < 200_000)
    }

    @Test func aMergeIsReportedEvenWhenTheCopyHasToWait() async throws {
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let mac = try LocalProject(name: "p"); defer { mac.remove() }
        mac.write("a.txt", "one\n")
        let sync = try await mac.sync(drone)
        #expect(try await sync.update() == .init())
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        LocalProject.shell("echo there >a.txt; echo new >b.txt; touch .git/objects/pack/tmp_pack_x", in: copy)
        mac.write("a.txt", "here\n")
        mac.shell("head -c 3000000 /dev/urandom >large.bin")
        await #expect(throws: DroneProjectSync.Failure.self) { try await sync.update(limit: 1_000_000) }
        #expect(mac.read("a.txt") == "here\n" && mac.read("b.txt") == "new\n")
        #expect(try await sync.update().conflicts == ["a.txt"])
        #expect(try await sync.update() == .init())
        #expect(LocalProject.shell("diff -r --exclude=.git . '\(copy.path)' && echo same", in: mac.root) == "same\n")
    }

    @Test(arguments: [1, 3])
    func keepsHistoryUsableWhereItEnds(depth: Int) async throws {
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let mac = try LocalProject(name: "p"); defer { mac.remove() }
        for index in 1 ... 6 { mac.write("f\(index).txt", "\(index)"); mac.git("add -A && git commit -qm c\(index)") }
        let sync = try await mac.sync(drone, historyDepth: depth)
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        func log() -> String { LocalProject.shell("git log --format=%s | tr '\\n' ' '; git status --porcelain; git fsck --connectivity-only 2>&1 | grep -v dangling", in: copy) }
        try await sync.push()
        #expect(log() == (depth == 1 ? "c6 " : "c6 c5 c4 "))

        // A new commit, an old one, and a branch the Drone has never seen.
        mac.write("f7.txt", "7")
        mac.git("add -A && git commit -qm c7")
        try await sync.push()
        #expect(log().hasPrefix("c7 c6 ") && !log().contains("missing"))
        mac.git("checkout -q HEAD~5")
        try await sync.push()
        #expect(log().hasPrefix("c2 ") && !log().contains("missing"))
        #expect(LocalProject.read(copy, "f3.txt") == nil && LocalProject.read(copy, "f2.txt") == "2")
        mac.git("checkout -q --orphan fresh && git commit -qm start")
        try await sync.push()
        #expect(log() == "start ")

        // Work committed there still comes back.
        LocalProject.shell("echo there >there.txt; git add -A; git commit -qm there", in: copy)
        let changes = try await sync.pull()
        #expect(changes.commits == 1 && mac.read("there.txt") == "there\n")
        #expect(mac.git("log --format=%s \(changes.commitsRef ?? "")") == "there\nstart\n")
    }

    @Test func groupsObjectsIntoBatches() {
        func object(_ id: String, _ bytes: Int, stored: Int, isBlob: Bool = true) -> DroneObjectTransfer.Object {
            .init(id: id, isBlob: isBlob, bytes: bytes, storedBytes: stored)
        }
        let large = DroneObjectTransfer.batchBytes
        let batches = DroneObjectTransfer.batches([
            object("text", 1_000, stored: 300), object("photo", 5_000, stored: 4_990), object("film", large, stored: large),
            object("tree", 100, stored: 95, isBlob: false),
        ])
        #expect(batches.map(\.ids) == [["film"], ["tree", "text"], ["photo"]])
        #expect(batches.map(\.isCompressed) == [false, true, false])
        #expect(DroneObjectTransfer.batches([]).isEmpty)
    }

    /// A simulated connection: `speed` bytes a second behind a round trip.
    @Test(arguments: [(1e6, 0.005), (20e6, 0.17), (100e6, 0.005), (100e6, 0.1)])
    func usesTheWholeConnectionWithoutALongQueue(speed: Double, roundTrip: Double) {
        var flow = DronePipeFlow()
        let piece = DroneLimits.maxPipeInputBytes
        var now = 0.0, free = 0.0, delivered = 0, slowest = 0.0
        var pending: [(sent: Double, answered: Double)] = []
        while now < 10 {
            while flow.allows(piece) {
                flow.send(piece, now: now)
                free = max(free, now) + Double(piece) / speed
                pending.append((now, free + roundTrip))
            }
            let next = pending.removeFirst()
            now = next.answered
            flow.answered(piece, sent: next.sent, now: now)
            if now > 5 { delivered += piece; slowest = max(slowest, now - next.sent) }
        }
        #expect(Double(delivered) / 5 > speed * 0.9)
        // The smallest amount kept on its way can take longer on a slow network.
        #expect(slowest < max(0.6, Double(DronePipeFlow.smallest + piece) / speed + roundTrip + 0.1))
        #expect(flow.allows(DronePipeFlow.alwaysAllowed))
    }

    @Test func cleanTreeWatcherSkipsGitSpawnsAndFailsSafeOnOverflow() async throws {
        let drone = try LocalDrone(supportsWarmExec: true); defer { drone.shutDown() }
        let mac = try LocalProject(name: "clean-skip"); defer { mac.remove() }
        mac.write(".gitignore", ".build/\n")
        mac.write("src/app.swift", "let v = 1\n")
        mac.git("add -A && git commit -qm init")
        let sync = try await mac.sync(drone, historyDepth: 1)

        // First sync establishes baseline.
        #expect(try await sync.update() == .init())
        let spawnsAfterInitial = await sync.gitSpawnCount

        // Clean repeated update & pull must perform 0 git spawns.
        #expect(try await sync.update() == .init())
        #expect(try await sync.pull() == .init())
        #expect(await sync.gitSpawnCount == spawnsAfterInitial)

        // Writing a gitignored artifact under .build/ keeps the tree clean (0 git spawns).
        mac.write(".build/debug/app.o", "obj")
        #expect(try await sync.update() == .init())
        #expect(await sync.gitSpawnCount == spawnsAfterInitial)

        // Overflow flag (kFSEventStreamEventFlagMustScanSubDirs) fails closed and triggers a real check.
        sync.watcher.handleSimulatedEvents(
            paths: [mac.root.path],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)]
        )
        #expect(try await sync.update() == .init())
        #expect(await sync.gitSpawnCount > spawnsAfterInitial)

        // Real tracked file modification is detected and synced.
        mac.write("src/app.swift", "let v = 2\n")
        #expect(try await sync.update() == .init())
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        #expect(LocalProject.read(copy, "src/app.swift") == "let v = 2\n")
    }

    @Test func crossCommitDeltaAvoidsRemoteObjectScanAndSkipsNoOpLooseCommits() async throws {
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let mac = try LocalProject(name: "delta-test"); defer { mac.remove() }
        mac.write("base.txt", "v1\n")
        mac.shell("head -c 524288 /dev/urandom > big.bin")
        mac.git("add -A && git commit -qm c1")
        let sync = try await mac.sync(drone, historyDepth: 1)
        try await sync.push()
        #expect(await sync.remoteObjectsQueryCount == 1)

        let copy = drone.workspace.appendingPathComponent(sync.folder)
        // Redundant refs/blau/before is no longer created on checkout.
        #expect(LocalProject.shell("git rev-parse -q --verify refs/blau/before", in: copy).isEmpty)

        // Unchanged re-sync creates zero new loose objects on Pilot or Drone.
        let pilotObjectsBefore = mac.git("rev-list --all --objects | wc -l").trimmingCharacters(in: .whitespacesAndNewlines)
        let droneObjectsBefore = LocalProject.shell("git rev-list --all --objects | wc -l", in: copy).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try await sync.update() == .init())
        #expect(mac.git("rev-list --all --objects | wc -l").trimmingCharacters(in: .whitespacesAndNewlines) == pilotObjectsBefore)
        #expect(LocalProject.shell("git rev-list --all --objects | wc -l", in: copy).trimmingCharacters(in: .whitespacesAndNewlines) == droneObjectsBefore)

        // Commit, amend, and branch switch must all use local delta (0 additional remote Script.objects calls, tiny transfer).
        let bytesBefore = drone.received
        mac.write("base.txt", "v2\n")
        mac.git("add -A && git commit -qm c2")
        try await sync.push()
        mac.write("base.txt", "v2-amended\n")
        mac.git("add -A && git commit -q --amend -m c2-amended")
        try await sync.push()
        mac.git("checkout -qb feature")
        mac.write("feature.txt", "feat\n")
        mac.git("add -A && git commit -qm feat")
        try await sync.push()
        #expect(await sync.remoteObjectsQueryCount == 1)
        #expect(drone.received - bytesBefore < 200_000)
        #expect(LocalProject.read(copy, "feature.txt") == "feat\n")

        // Removing .git/blau-synced on Drone triggers safe fallback to remote Script.objects.
        try FileManager.default.removeItem(at: copy.appendingPathComponent(".git/blau-synced"))
        mac.write("after-marker-loss.txt", "ok\n")
        try await sync.push()
        #expect(await sync.remoteObjectsQueryCount == 2)
        #expect(LocalProject.read(copy, "after-marker-loss.txt") == "ok\n")

        // Idle maintenance runs cleanly and preserves working tree.
        await sync.runMaintenance()
        #expect(LocalProject.read(copy, "after-marker-loss.txt") == "ok\n")
    }

    @Test func directBinaryBlobMergeAppliesAddModifyExecutableAndDeleteWithoutPatch() async throws {
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let mac = try LocalProject(name: "bin-merge"); defer { mac.remove() }
        let initialBin = Data([0x00, 0x01, 0x02, 0xFF, 0xFE, 0x00, 0x42])
        let updatedBin = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0xAA, 0xBB])
        let addedTool = Data([0x7F, 0x45, 0x4C, 0x46, 0x00, 0x01, 0x02, 0x03])
        try initialBin.write(to: mac.root.appendingPathComponent("mod.bin"))
        try initialBin.write(to: mac.root.appendingPathComponent("del.bin"))
        mac.write("keep.txt", "hello\n")
        mac.git("add -A && git commit -qm base")

        let sync = try await mac.sync(drone)
        try await sync.push()
        let copy = drone.workspace.appendingPathComponent(sync.folder)

        // Mutate binary files on the Drone: modify mod.bin, add executable tool.bin, delete del.bin.
        try updatedBin.write(to: copy.appendingPathComponent("mod.bin"))
        let toolURL = copy.appendingPathComponent("bin/tool.bin")
        try FileManager.default.createDirectory(at: toolURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try addedTool.write(to: toolURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)
        try FileManager.default.removeItem(at: copy.appendingPathComponent("del.bin"))

        let changes = try await sync.pull()
        #expect(changes.conflicts.isEmpty)
        #expect(await sync.directBinaryMergeCount == 3)
        #expect(try Data(contentsOf: mac.root.appendingPathComponent("mod.bin")) == updatedBin)
        #expect(try Data(contentsOf: mac.root.appendingPathComponent("bin/tool.bin")) == addedTool)
        let perms = try FileManager.default.attributesOfItem(atPath: mac.root.appendingPathComponent("bin/tool.bin").path)[.posixPermissions] as? Int
        #expect((perms ?? 0) & 0o111 != 0)
        #expect(!FileManager.default.fileExists(atPath: mac.root.appendingPathComponent("del.bin").path))
    }

    @Test func prunesConflictRefsBeyondCountAndAgeLimits() async throws {
        let drone = try LocalDrone(); defer { drone.shutDown() }
        let mac = try LocalProject(name: "conflict-prune"); defer { mac.remove() }
        mac.write("f.txt", "base\n")
        mac.git("add -A && git commit -qm base")
        let id = UUID()
        let sync = try await mac.sync(drone, id: id)
        try await sync.push()

        let prefix = "refs/blau/drone/\(id.uuidString.lowercased())/conflicts/"
        let tree = mac.git("rev-parse HEAD^{tree}").trimmingCharacters(in: .whitespacesAndNewlines)
        // Seed 35 recent conflict refs + 1 stale (>14 days old) conflict ref.
        for idx in 0 ..< 35 {
            let ts = Int(Date().timeIntervalSince1970) - (idx * 60)
            let oid = mac.shell("GIT_COMMITTER_DATE='\(ts) +0000' GIT_AUTHOR_DATE='\(ts) +0000' git commit-tree \(tree) -m 'c\(idx)'").trimmingCharacters(in: .whitespacesAndNewlines)
            mac.git("update-ref \(prefix)\(oid.prefix(12)) \(oid)")
        }
        let oldTs = Int(Date().timeIntervalSince1970) - (20 * 24 * 3600)
        let oldOID = mac.shell("GIT_COMMITTER_DATE='\(oldTs) +0000' GIT_AUTHOR_DATE='\(oldTs) +0000' git commit-tree \(tree) -m 'old'").trimmingCharacters(in: .whitespacesAndNewlines)
        mac.git("update-ref \(prefix)\(oldOID.prefix(12)) \(oldOID)")

        // Trigger one real conflict merge to run pruning.
        let copy = drone.workspace.appendingPathComponent(sync.folder)
        LocalProject.shell("echo drone > f.txt", in: copy)
        mac.write("f.txt", "pilot\n")
        let changes = try await sync.pull()
        #expect(changes.conflicts == ["f.txt"])

        let remaining = mac.git("for-each-ref --format='%(refname)' \(prefix)").split(separator: "\n")
        #expect(remaining.count <= 32)
        #expect(!remaining.contains(Substring(prefix + oldOID.prefix(12))))
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: DroneCopyProgress?
        var last: DroneCopyProgress? { lock.withLock { progress } }
        func add(_ next: DroneCopyProgress) { lock.withLock { progress = next } }
    }
}
