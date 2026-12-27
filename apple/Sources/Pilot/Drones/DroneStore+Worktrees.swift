import Foundation

extension DroneStore {
    func fleetSlotCapacity(on id: UUID) -> Int? {
        guard let node = fleetScheduler.node(for: id), node.telemetry != nil else { return nil }
        return node.availableSlots
    }

    func fleetCPUPercent(on id: UUID) -> Int? {
        guard states[id]?.isConnected == true, let node = fleetScheduler.node(for: id), node.isHeartbeatFresh() else { return nil }
        if let fraction = node.telemetry?.cpuFraction { return Int((fraction * 100).rounded()) }
        return cpuSamples.percent(on: id)
    }

    func startStatusMonitor() {
        cpuSamples.startMonitoring { [weak self] in
            guard let self else { return }
            for record in records { refreshCPU(on: record.id, minInterval: .seconds(10)) }
        }
    }

    func refreshCPU(on id: UUID, minInterval: Duration = .seconds(5)) {
        guard supportsPipes(id), let node = fleetScheduler.node(for: id), node.isHeartbeatFresh(),
              node.status != .draining, node.telemetry?.cpuFraction == nil else { return }
        cpuSamples.request(id, endpoint: pipeEndpoint(for: id), minInterval: minInterval)
    }

    func pipeEndpoint(for id: UUID) -> DronePipe.Endpoint {
        { [weak self] in await self?.pipeClient(for: id) }
    }

    func fleetRunningJobs(on id: UUID) -> Int? { fleetScheduler.node(for: id)?.telemetry?.activeJobs }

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

extension DroneStore {
    func pause(id: UUID) throws { try setPaused(true, id: id) }
    func resume(id: UUID) throws { try setPaused(false, id: id) }

    private func setPaused(_ paused: Bool, id: UUID) throws {
        guard !forgettingIDs.contains(id) else { return }
        try mutateRegistry { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else { throw DroneRegistryError.missingDrone }
            records[index].isPaused = paused
        }
        guard let record = records.first(where: { $0.id == id }), let supervisor = supervisors[id] else { return }
        supervisor.updateRecord(record)
        if !paused { supervisor.retry() }
    }
}

extension DroneStore {
    func setTailnetDomain(_ domain: String?) async throws {
        try await tailscaleResolver.setTailnetDomain(domain)
        tailnetDomain = await tailscaleResolver.tailnetDomain
    }

    func loadTailscaleConfiguration() async {
        _ = try? await tailscaleResolver.loadSavedHosts()
        tailnetDomain = await tailscaleResolver.tailnetDomain
    }
}
