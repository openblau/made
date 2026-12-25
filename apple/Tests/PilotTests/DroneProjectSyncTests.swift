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

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: DroneCopyProgress?
        var last: DroneCopyProgress? { lock.withLock { progress } }
        func add(_ next: DroneCopyProgress) { lock.withLock { progress = next } }
    }
}
