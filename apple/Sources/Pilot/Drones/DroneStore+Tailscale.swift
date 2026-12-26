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
}
