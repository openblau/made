import Foundation

// MARK: - §10 Tailscale & MagicDNS Host Management

extension DroneStore {
    /// Adds and pairs a Drone addressed by Tailscale IPv4 (`100.64.0.0/10`), Tailscale IPv6
    /// (`fd7a:115c:a1e0::/48`), MagicDNS hostname, or LAN host over the same Noise TCP path.
    @discardableResult
    func addTailscaleHost(
        _ address: String,
        port: UInt16? = nil,
        displayName: String? = nil
    ) async throws -> UUID {
        let resolved = try await tailscaleResolver.addHost(
            address,
            port: port,
            displayName: displayName
        )
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let finalName = trimmed.isEmpty ? resolved.displayText : trimmed
        do {
            return try add(name: finalName, endpoints: [resolved.droneEndpoint], discoveryID: nil)
        } catch {
            _ = try? await tailscaleResolver.removeHost(host: resolved.host, port: resolved.port)
            throw error
        }
    }

    func tailscaleHostEntries() async -> [DroneTailscaleHostEntry] {
        _ = try? await tailscaleResolver.loadSavedHosts()
        return await tailscaleResolver.entries
    }

    func resolvedEndpoint(for droneID: UUID) -> DroneResolvedEndpoint? {
        guard let record = records.first(where: { $0.id == droneID }) else { return nil }
        for endpoint in record.endpoints {
            if case .hostPort(let host, let port) = endpoint {
                return try? DroneTailscaleResolver.resolve(
                    host: host,
                    port: port,
                    tailnetDomain: tailnetDomain
                )
            }
        }
        return nil
    }

    /// Validates raw learned direct-endpoint hints (e.g. from peer discovery or `DroneHello`),
    /// enforces device tailnet policy, ingests them into the pinned Drone supervisor (scheduling
    /// make-before-break LAN promotion when currently connected over Tailscale), and persists
    /// the bounded merged endpoint list.
    @discardableResult
    func learnDirectEndpoints(
        _ rawAddresses: [String],
        for droneID: UUID,
        allowLoopback: Bool = false
    ) -> [DroneEndpoint] {
        let validated = DroneTailscaleResolver.validateLearnedDirectEndpoints(
            rawAddresses,
            tailnetDomain: tailnetDomain,
            allowLoopback: allowLoopback
        )
        let tailnetOnly = DevicePolicy.load(.pilot).requirements.contains("require_tailnet_only")
        let permitted = tailnetOnly ? validated.filter(\.addressKind.isTailscale) : validated
        return learnDirectEndpoints(permitted.map(\.droneEndpoint), for: droneID, allowLoopback: allowLoopback)
    }

    @discardableResult
    func learnDirectEndpoints(
        _ endpoints: [DroneEndpoint],
        for droneID: UUID,
        allowLoopback: Bool = false
    ) -> [DroneEndpoint] {
        guard let record = records.first(where: { $0.id == droneID }),
              let pinnedFingerprint = record.verifiedIdentityFingerprint,
              let supervisor = supervisors[droneID]
        else { return [] }
        let tailnetOnly = DevicePolicy.load(.pilot).requirements.contains("require_tailnet_only")
        let filtered = tailnetOnly ? endpoints.filter { DroneWorkerSupervisor.isTailscaleEndpoint($0) } : endpoints
        let learned = supervisor.learnDirectEndpoints(
            filtered,
            for: pinnedFingerprint,
            allowLoopback: allowLoopback
        )
        guard !learned.isEmpty else { return [] }
        let updatedEndpoints = supervisor.currentEndpoints
        if record.endpoints != updatedEndpoints {
            try? mutateRegistry { records in
                guard let index = records.firstIndex(where: { $0.id == droneID }) else { return }
                records[index].endpoints = updatedEndpoints
            }
        }
        return learned
    }
}
