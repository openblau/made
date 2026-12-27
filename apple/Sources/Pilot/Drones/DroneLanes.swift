import Foundation

/// Which Drone each project folder's commands go to while a pane is on Smart.
///
/// A lane is one Git folder: a project, or a worktree an agent works in. All of
/// a lane's commands go to one Drone, so its files are copied once and its
/// build products are reused, and two Drones never send back changes to the
/// same folder. Different lanes can go to different Drones, so an agent
/// working in several worktrees at once spreads across the fleet.
struct DroneLanes {
    struct Lane: Equatable {
        var droneID: UUID
        var name: String
        var running = 0
        var touched: Date
        var panes: Set<UUID> = []
    }

    /// How long an idle lane keeps its Drone, so a build and the test after it
    /// land on the same Mac.
    static let linger: TimeInterval = 600
    static let maximumLanes = 256

    private(set) var lanes: [String: Lane] = [:]

    /// The lane's Drone, while it is running something or used recently.
    func lane(for root: String, now: Date) -> Lane? {
        lanes[root].flatMap { Self.isLive($0, now: now) ? $0 : nil }
    }

    /// Live lanes on a Drone, a measure of how busy this Mac keeps it.
    func held(on droneID: UUID, now: Date) -> Int {
        lanes.values.count { $0.droneID == droneID && Self.isLive($0, now: now) }
    }

    /// Drones serving a pane's other live lanes.
    func drones(servingPane paneID: UUID, except root: String, now: Date) -> Set<UUID> {
        Set(lanes.filter { $0.key != root && $0.value.panes.contains(paneID) && Self.isLive($0.value, now: now) }.map(\.value.droneID))
    }

    /// Live lanes a pane uses, one per Drone name, for the Run On menu.
    func lanes(ofPane paneID: UUID, now: Date) -> [Lane] {
        lanes.values.filter { $0.panes.contains(paneID) && Self.isLive($0, now: now) }
    }

    /// A folder already in use keeps its Drone. Otherwise the pane's own Drone
    /// takes it, unless that Drone is busy with another of the pane's folders:
    /// then `pickNew`, the least busy Drone, does, so parallel worktrees spread out.
    func drone(
        for root: String, paneID: UUID, home: (droneID: UUID, name: String), now: Date,
        canUse: (UUID) -> Bool, pickNew: () -> (droneID: UUID, name: String)?
    ) -> (droneID: UUID, name: String) {
        if let lane = lane(for: root, now: now), canUse(lane.droneID) { return (lane.droneID, lane.name) }
        guard drones(servingPane: paneID, except: root, now: now).contains(home.droneID), let next = pickNew() else { return home }
        return next
    }

    mutating func assign(_ root: String, to droneID: UUID, name: String, pane paneID: UUID?, now: Date) {
        var lane = lanes[root].flatMap { $0.droneID == droneID ? $0 : nil } ?? Lane(droneID: droneID, name: name, touched: now)
        lane.touched = now
        if let paneID { lane.panes.insert(paneID) }
        lanes[root] = lane
        prune(now: now)
    }

    /// A command started on a Drone, including one carried over from an
    /// earlier Pilot. A lane already live on another Drone keeps its Drone.
    mutating func began(_ root: String, on droneID: UUID, name: String, now: Date) {
        if let lane = lanes[root], lane.droneID != droneID, Self.isLive(lane, now: now) { return }
        assign(root, to: droneID, name: name, pane: nil, now: now)
        lanes[root]?.running += 1
    }

    mutating func ended(_ root: String, on droneID: UUID, now: Date) {
        guard var lane = lanes[root], lane.droneID == droneID else { return }
        lane.running = max(0, lane.running - 1)
        lane.touched = now
        lanes[root] = lane
    }

    mutating func forget(paneID: UUID) {
        for root in lanes.keys { lanes[root]?.panes.remove(paneID) }
    }

    private mutating func prune(now: Date) {
        lanes = lanes.filter { Self.isLive($0.value, now: now) }
        while lanes.count > Self.maximumLanes, let oldest = lanes.min(by: { $0.value.touched < $1.value.touched })?.key {
            lanes.removeValue(forKey: oldest)
        }
    }

    private static func isLive(_ lane: Lane, now: Date) -> Bool {
        lane.running > 0 || now.timeIntervalSince(lane.touched) < linger
    }
}
