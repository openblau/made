import Foundation
import Testing
@testable import Pilot

@Suite("Drone lanes")
struct DroneLaneTests {
    private let names = ["mini-a", "mini-b", "mini-c"]
    private let ids = (0..<3).map { _ in UUID() }
    private let pane = UUID()
    private let start = Date(timeIntervalSince1970: 1_000_000)

    /// Smart's own choice, weighed by the lanes already in use.
    private func pickNew(_ lanes: DroneLanes, now: Date, usable: (UUID) -> Bool = { _ in true }) -> (droneID: UUID, name: String)? {
        DroneSmartCandidate.choose(from: zip(ids, names).filter { usable($0.0) }.map { id, name in
            DroneSmartCandidate(id: id, name: name, isConnected: true, status: .idle, lanes: lanes.held(on: id, now: now))
        }).map { ($0.id, $0.name) }
    }

    /// What `DroneRunTargets.decide` does for a Smart pane whose own Drone is mini-a.
    private func route(_ root: String, in lanes: inout DroneLanes, at now: Date, usable: @escaping (UUID) -> Bool = { _ in true }) -> String {
        let snapshot = lanes
        let chosen = lanes.drone(for: root, paneID: pane, home: (ids[0], names[0]), now: now, canUse: usable) {
            pickNew(snapshot, now: now, usable: usable)
        }
        lanes.assign(root, to: chosen.droneID, name: chosen.name, pane: pane, now: now)
        return chosen.name
    }

    @Test("Worktrees an agent works in at once go to different Drones and each keeps its own")
    func parallelWorktreesSpreadOut() {
        var lanes = DroneLanes()
        #expect(route("/r/made", in: &lanes, at: start) == "mini-a")
        #expect(route("/r/made/.claude/worktrees/one", in: &lanes, at: start) == "mini-b")
        #expect(route("/r/made/.claude/worktrees/two", in: &lanes, at: start) == "mini-c")
        // More worktrees than Drones share the least busy one.
        #expect(route("/r/made/.claude/worktrees/three", in: &lanes, at: start) == "mini-a")
        #expect(Set(lanes.lanes(ofPane: pane, now: start).map(\.name)) == Set(names))

        // A build and the test after it land on the same Drone.
        let later = start.addingTimeInterval(120)
        #expect(route("/r/made/.claude/worktrees/one", in: &lanes, at: later) == "mini-b")
        #expect(route("/r/made/.claude/worktrees/two", in: &lanes, at: later) == "mini-c")
    }

    @Test("A lane whose Drone went away moves, and an idle lane lets its Drone go")
    func lanesMoveAndExpire() {
        var lanes = DroneLanes()
        _ = route("/r/made", in: &lanes, at: start)
        #expect(route("/r/wt", in: &lanes, at: start) == "mini-b")
        let offline = ids[1]
        #expect(route("/r/wt", in: &lanes, at: start.addingTimeInterval(5), usable: { $0 != offline }) == "mini-c")

        // A running command keeps its lane however long it takes.
        lanes.began("/r/wt", on: ids[2], name: "mini-c", now: start.addingTimeInterval(5))
        let muchLater = start.addingTimeInterval(DroneLanes.linger * 3)
        #expect(lanes.lane(for: "/r/wt", now: muchLater)?.name == "mini-c")
        #expect(lanes.lane(for: "/r/made", now: muchLater) == nil)
        lanes.ended("/r/wt", on: ids[2], now: muchLater)
        #expect(lanes.lane(for: "/r/wt", now: muchLater.addingTimeInterval(DroneLanes.linger - 1))?.name == "mini-c")
        #expect(lanes.lane(for: "/r/wt", now: muchLater.addingTimeInterval(DroneLanes.linger + 1)) == nil)

        // With nothing else in use, a folder goes back to the pane's Drone.
        #expect(route("/r/wt", in: &lanes, at: muchLater.addingTimeInterval(DroneLanes.linger + 1)) == "mini-a")
    }

    @Test("A command from an earlier Pilot holds its lane, and a lane busy elsewhere is not taken over")
    func carriedOverCommandsHoldTheirLane() {
        var lanes = DroneLanes()
        lanes.began("/r/wt", on: ids[2], name: "mini-c", now: start)
        #expect(route("/r/wt", in: &lanes, at: start) == "mini-c")
        lanes.began("/r/wt", on: ids[1], name: "mini-b", now: start)
        #expect(lanes.lane(for: "/r/wt", now: start)?.droneID == ids[2])
        // Ending a command on a Drone the lane isn't on changes nothing.
        lanes.ended("/r/wt", on: ids[1], now: start)
        #expect(lanes.lane(for: "/r/wt", now: start)?.running == 1)
        lanes.forget(paneID: pane)
        #expect(lanes.lanes(ofPane: pane, now: start).isEmpty)
    }

    @Test("The lane table is bounded")
    func bounded() {
        var lanes = DroneLanes()
        for index in 0..<(DroneLanes.maximumLanes + 40) {
            lanes.assign("/r/\(index)", to: ids[index % 3], name: names[index % 3], pane: pane, now: start.addingTimeInterval(Double(index)))
        }
        #expect(lanes.lanes.count == DroneLanes.maximumLanes)
        #expect(lanes.lane(for: "/r/0", now: start) == nil)
    }

    @Test("Smart weighs a Drone's lanes and jobs after its status and before the project")
    func ordering() {
        func candidate(_ name: String, status: DroneMachineStatus = .idle, lanes: Int = 0, jobs: Int = 0, hasProject: Bool = false)
            -> DroneSmartCandidate {
            DroneSmartCandidate(id: UUID(), name: name, isConnected: true, status: status, lanes: lanes, jobs: jobs, hasProject: hasProject)
        }
        func pick(_ candidates: DroneSmartCandidate...) -> String? {
            let forward = DroneSmartCandidate.choose(from: candidates)
            #expect(forward == DroneSmartCandidate.choose(from: candidates.reversed()))
            return forward?.name
        }
        #expect(pick(candidate("busy", status: .busy), candidate("loaded", lanes: 3)) == "loaded")
        #expect(pick(candidate("synced", lanes: 1, hasProject: true), candidate("empty")) == "empty")
        #expect(pick(candidate("working", jobs: 2), candidate("quiet", jobs: 1)) == "quiet")
        #expect(pick(candidate("synced", hasProject: true), candidate("plain")) == "synced")
    }
}
