import Foundation

extension DroneStore {
    func fleetRunningJobs(on id: UUID) -> Int? { fleetScheduler.node(for: id)?.telemetry?.activeJobs }

    /// The Drone's CPU use, 0–100, while it is connected and reports telemetry.
    func fleetCPUPercent(on id: UUID) -> Int? {
        guard states[id]?.isConnected == true, let fraction = fleetScheduler.node(for: id)?.telemetry?.cpuFraction else { return nil }
        return Int((fraction * 100).rounded())
    }

    /// Drones before 0.0.7 cannot run a program with plain pipes.
    func supportsPipes(_ id: UUID) -> Bool {
        guard case .connected(let peer) = states[id] else { return false }
        return peer.hello.capabilities.contains(DroneProtocol.pipeCapability)
    }

    func recordProjectSync(root: URL, tip: String, droneID: UUID) async throws {
        guard let drone = records.first(where: { $0.id == droneID }) else { throw DroneTransportError.disconnected }
        let key = DroneEnvironmentPolicy.workspaceUUID(root.standardizedFileURL.path).uuidString.lowercased()
        let record = try await worktreeRegistry.recordSync(workspaceId: key, droneHostname: drone.fleetHostname, tip: tip,
                                                           preserveActiveJobId: true, droneId: droneID, plane: .chatSync)
        acceptProjectSync(record)
    }

    func worktreeRecord(for workspaceId: String) async throws -> DroneWorktreeRecord? {
        try await worktreeRegistry.record(for: workspaceId)
    }

    func activeWorktreeJobs() async throws -> [DroneWorktreeRecord] {
        try await worktreeRegistry.activeJobs()
    }

    func worktrees(forDrone droneID: UUID) async throws -> [DroneWorktreeRecord] {
        guard let record = records.first(where: { $0.id == droneID }) else { return [] }
        return try await worktreeRegistry.records(forDrone: record.fleetHostname)
    }

    func fleetWorktreeStatusSummary() async throws -> DroneFleetWorktreeStatusSummary {
        try await worktreeRegistry.fleetStatusSummary()
    }

    func fleetWorktreeStatusTable() async throws -> String {
        try await worktreeRegistry.fleetStatusTable()
    }

    func fleetWorktreeStatusJSON(prettyPrinted: Bool = true) async throws -> String {
        try await worktreeRegistry.fleetStatusJSON(prettyPrinted: prettyPrinted)
    }
}

extension DroneStore {
    static func clampedLockRetryDelayMs(
        serverRetryAfterMs: Int?,
        fallbackMs: Int,
        ceilingMs: Int
    ) -> Int {
        let hardCeiling = max(1, min(ceilingMs, DroneLimits.maxRetryAfterMs))
        let requested = (serverRetryAfterMs ?? 0) > 0 ? (serverRetryAfterMs ?? fallbackMs) : fallbackMs
        return max(1, min(requested, hardCeiling))
    }
}
