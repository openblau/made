import Foundation

struct DroneRegistryPersistence {
    private struct Envelope: Codable {
        var schemaVersion: Int
        var drones: [DroneRecord]
    }

    static let maxFileBytes = 1_048_576
    let url: URL

    var directoryURL: URL {
        url.deletingLastPathComponent()
    }

    var worktreeRegistryURL: URL {
        directoryURL.appendingPathComponent("worktrees.json")
    }

    var tailscaleHostsURL: URL {
        directoryURL.appendingPathComponent("tailscale-hosts.json")
    }

    var droneIdentityDirectoryURL: URL {
        directoryURL.appendingPathComponent("drone-identity", isDirectory: true)
    }

    var dronePairingsDirectoryURL: URL {
        directoryURL.appendingPathComponent("drone-pairings", isDirectory: true)
    }

    static func production() -> DroneRegistryPersistence {
        let fileManager = FileManager.default
        let appSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return DroneRegistryPersistence(
            url: appSupport
                .appendingPathComponent("Pilot", isDirectory: true)
                .appendingPathComponent("drones.json")
        )
    }

    func load(fileManager: FileManager = .default) throws -> [DroneRecord] {
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxFileBytes else { throw DroneRegistryError.invalidMetadata }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(Envelope.self, from: data)
        guard envelope.schemaVersion == 1,
              envelope.drones.count <= DroneLimits.maxPairedWorkers,
              Set(envelope.drones.map(\.id)).count == envelope.drones.count
        else { throw DroneRegistryError.invalidMetadata }
        try envelope.drones.forEach { try $0.validate() }
        return envelope.drones.sorted(by: Self.sort)
    }

    func save(_ drones: [DroneRecord], fileManager: FileManager = .default) throws {
        guard drones.count <= DroneLimits.maxPairedWorkers,
              Set(drones.map(\.id)).count == drones.count
        else { throw DroneRegistryError.invalidMetadata }
        try drones.forEach { try $0.validate() }
        let envelope = Envelope(schemaVersion: 1, drones: drones.sorted(by: Self.sort))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        guard data.count <= Self.maxFileBytes else { throw DroneRegistryError.invalidMetadata }
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    func remove(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    private static func sort(_ lhs: DroneRecord, _ rhs: DroneRecord) -> Bool {
        let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        return order == .orderedSame
            ? lhs.id.uuidString < rhs.id.uuidString
            : order == .orderedAscending
    }
}

extension DroneStore {
    /// One command for a new, outdated, or restricted Drone: `brew install` also
    /// upgrades, and enrolling through `setup` allows terminals and pairs.
    static func autoPairCommand(token: String) -> String {
        "brew update && brew install joeblau/hb/drone && drone setup --yes --enroll \(token)"
    }

    func autoPairCommand() throws -> String {
        Self.autoPairCommand(token: try fleetEnrollmentToken())
    }

    /// Include this build's installer so its options also work before the
    /// updated script is published. The shell never expands the here-document.
    func agentSetupCommand() throws -> String {
        guard let url = Bundle.main.url(forResource: "install-drone", withExtension: "sh") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let installer = try String(contentsOf: url, encoding: .utf8)
        let token = DroneShellCommand.quoted(try fleetEnrollmentToken())
        return "sh -s -- --yes --pilot-agents --enroll " + token + " <<'PILOT_DRONE_INSTALLER'\n"
            + installer + "\nPILOT_DRONE_INSTALLER\n"
    }

    func fleetEnrollmentToken() throws -> String {
        let token = try transport.fleetEnrollmentToken()
        applyDiscoveredCandidates(discovery.candidates)
        return token
    }

    func rotateFleetEnrollmentToken() throws -> String {
        let token = try transport.rotateFleetEnrollmentToken()
        clearForgottenDiscoverySuppression()
        applyDiscoveredCandidates(discovery.candidates)
        return token
    }

    var activeFleetTag: String? {
        transport.activeFleetTag()
    }

    func resolveManualAddress(
        host rawHost: String,
        portText rawPort: String
    ) throws -> DroneResolvedEndpoint {
        let trimmedHost = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = rawPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw DroneRegistryError.invalidEndpoint
        }

        if trimmedPort.isEmpty {
            do {
                return try DroneTailscaleResolver.resolve(
                    trimmedHost,
                    defaultPort: DroneTailscaleResolver.defaultPort,
                    tailnetDomain: tailnetDomain
                )
            } catch {
                throw DroneRegistryError.invalidEndpoint
            }
        }

        guard trimmedPort.utf8.count <= 5,
              trimmedPort.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              !(trimmedPort.count > 1 && trimmedPort.hasPrefix("0")),
              let explicitPort = UInt16(trimmedPort),
              explicitPort > 0
        else {
            throw DroneRegistryError.invalidEndpoint
        }

        do {
            let resolved = try DroneTailscaleResolver.resolve(
                trimmedHost,
                defaultPort: explicitPort,
                tailnetDomain: tailnetDomain
            )
            guard resolved.port == explicitPort else {
                throw DroneRegistryError.invalidEndpoint
            }
            return resolved
        } catch let error as DroneRegistryError {
            throw error
        } catch {
            throw DroneRegistryError.invalidEndpoint
        }
    }
}

/// Non-isolated `DroneToolTransport` wrapper over `DroneRemoteTerminalClient` so
/// synchronous metadata reads in `DroneToolClient.init` never violate actor isolation.
struct DroneStoreToolTransport: DroneToolTransport {
    let authenticatedControllerID: UUID
    let authenticatedDroneID: UUID
    let capabilities: Set<String>
    private let client: DroneRemoteTerminalClient

    init(
        droneID: UUID,
        controllerID: UUID,
        capabilities: Set<String>,
        client: DroneRemoteTerminalClient
    ) {
        self.authenticatedControllerID = controllerID
        self.authenticatedDroneID = droneID
        self.capabilities = capabilities
        self.client = client
    }

    func perform(
        _ request: DroneEnvelope
    ) async throws -> AsyncThrowingStream<DroneEnvelope, any Error> {
        try await client.perform(request)
    }
}

/// Serializes git bundle creation and `refs/sync/<workspace_id>` updates off `@MainActor`.
actor DroneGitBundleSyncExecutor {
    private let planner: DroneGitBundleSyncPlanner

    init(planner: DroneGitBundleSyncPlanner) {
        self.planner = planner
    }

    func planSync(
        repoURL: URL,
        workspaceId: String,
        compression: DroneBundleCompression,
        forceFullBundle: Bool
    ) throws -> DroneGitBundleSyncPlan {
        try planner.planSync(
            repoURL: repoURL,
            workspaceId: workspaceId,
            compression: compression,
            forceFullBundle: forceFullBundle
        )
    }

    func recordAckedSync(repoURL: URL, workspaceId: String, tip: String) throws {
        try planner.recordAckedSync(repoURL: repoURL, workspaceId: workspaceId, tip: tip)
    }
}
