import Foundation

extension DroneStore {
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
