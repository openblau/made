public struct DashboardSnapshotEnvelope: Codable, Hashable, Sendable {
    public let actions: ActionsDashboardSnapshot?
    public let usage: UsageDashboardSnapshot?
    public let runners: RunnersDashboardSnapshot?
    public let drones: DronesDashboardSnapshot?

    public init(
        actions: ActionsDashboardSnapshot? = nil,
        usage: UsageDashboardSnapshot? = nil,
        runners: RunnersDashboardSnapshot? = nil,
        drones: DronesDashboardSnapshot? = nil
    ) {
        self.actions = actions
        self.usage = usage
        self.runners = runners
        self.drones = drones
    }
}
