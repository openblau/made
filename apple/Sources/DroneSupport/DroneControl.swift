import Darwin
import Foundation

enum DronePermissionsPolicy {
    static let allNames = ["terminal", "jobs", "files", "git"]
    static let validNames = ["terminal", "jobs", "files", "git", "agent"]
    static let toolNames = ["files", "jobs", "git", "agent"]
    /// Pairing is the gate; a paired Pilot can then use everything here. `agent`
    /// stays opt-in because it lets jobs use the Drone's stored secrets.
    static let defaultNames = allNames
    static let defaultPolicy = defaultNames.joined(separator: ",")

    /// Parses a comma-separated permission set or `"all"` into canonical
    /// validated names. Rejects empty, duplicate, or unknown entries.
    static func parse(_ raw: String) throws -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "all" { return allNames }
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !parts.isEmpty, parts.count <= validNames.count,
              Set(parts).count == parts.count,
              parts.allSatisfy({ validNames.contains($0) })
        else { throw DroneWorkerError.invalidArguments }
        return parts
    }

    /// Splits requested grants by the worker's own ceiling, which silently wins.
    /// A missing or unreadable policy allows nothing, as in the worker.
    static func partition(_ requested: [String], ceiling: String?) -> (allowed: [String], blocked: [String]) {
        let ceiling = ceiling.flatMap { try? parse($0) } ?? []
        return (requested.filter(ceiling.contains), requested.filter { !ceiling.contains($0) })
    }

    static func blockedGrantWarning(_ requested: [String], ceiling: String?) -> String? {
        let blocked = partition(requested, ceiling: ceiling).blocked
        guard !blocked.isEmpty else { return nil }
        let current = ceiling.flatMap { try? parse($0) } ?? []
        let needed = validNames.filter { current.contains($0) || requested.contains($0) }.joined(separator: ",")
        return """
        Warning: this Drone's settings allow \(current.isEmpty ? "nothing" : "only " + current.joined(separator: ",")), \
        so these grants are blocked: \(blocked.joined(separator: ",")).
        To allow them, run: drone setup --yes --permissions \(needed)
        This restarts the worker and interrupts running jobs.
        """
    }
}

/// Independent of the execution protocol module so DroneCLI and DroneTests compile
/// without Shared while encoding identical JSON values (`idle`, `busy`, `syncing`, `draining`).
enum DroneControlMachineStatus: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case busy
    case syncing
    case draining
}

struct DroneControlSyncedWorkspace: Codable, Equatable, Sendable {
    let workspaceId: String
    let tip: String
    let syncedAt: Date

    private enum CodingKeys: String, CodingKey {
        case workspaceId = "workspace_id"
        case tip
        case syncedAt = "synced_at"
    }
}

struct DroneControlBootstrapState: Codable, Equatable, Sendable {
    let completed: Bool
    let brewfileCheckPassed: Bool
    let installedHarnesses: [String: String]
    let updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case completed
        case brewfileCheckPassed = "brewfile_check_passed"
        case installedHarnesses = "installed_harnesses"
        case updatedAt = "updated_at"
    }

    init(
        completed: Bool,
        brewfileCheckPassed: Bool,
        installedHarnesses: [String: String] = [:],
        updatedAt: Date? = nil
    ) {
        self.completed = completed
        self.brewfileCheckPassed = brewfileCheckPassed
        self.installedHarnesses = installedHarnesses
        self.updatedAt = updatedAt
    }
}

struct DroneControlBenchmarkSummary: Codable, Equatable, Sendable {
    let latencyMs: Double
    let throughputMbps: Double
    let linkClass: String
    let measuredAt: Date
    let expiresAt: Date
    let probeBytes: Int?

    private enum CodingKeys: String, CodingKey {
        case latencyMs = "latency_ms"
        case throughputMbps = "throughput_mbps"
        case linkClass = "link_class"
        case measuredAt = "measured_at"
        case expiresAt = "expires_at"
        case probeBytes = "probe_bytes"
    }

    init(
        latencyMs: Double,
        throughputMbps: Double,
        linkClass: String,
        measuredAt: Date,
        expiresAt: Date,
        probeBytes: Int? = nil
    ) {
        self.latencyMs = latencyMs
        self.throughputMbps = throughputMbps
        self.linkClass = linkClass
        self.measuredAt = measuredAt
        self.expiresAt = expiresAt
        self.probeBytes = probeBytes
    }

    func isExpired(now: Date = Date()) -> Bool {
        now >= expiresAt
    }
}

/// Metadata for a Keychain-backed secret reference. Never stores or transports plaintext secret values.
struct DroneSecretReferenceMetadata: Codable, Equatable, Hashable, Sendable {
    static let defaultKeychainService = "app.blau.drone.secrets"

    let name: String
    let keychainService: String
    let createdAt: Date
    let verifiedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case name
        case keychainService = "keychain_service"
        case createdAt = "created_at"
        case verifiedAt = "verified_at"
    }

    init(
        name: String,
        keychainService: String = Self.defaultKeychainService,
        createdAt: Date = Date(),
        verifiedAt: Date? = nil
    ) {
        self.name = name
        self.keychainService = keychainService
        self.createdAt = createdAt
        self.verifiedAt = verifiedAt
    }

    static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1 ... 128).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !name.contains("..")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

/// On-disk schema for `secret-refs.json` — stores reference names and metadata only, never values.
struct DroneSecretReferenceIndex: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var references: [DroneSecretReferenceMetadata]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case references
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        references: [DroneSecretReferenceMetadata] = []
    ) {
        self.schemaVersion = schemaVersion
        self.references = references
    }
}

struct DroneControlRequest: Codable, Equatable, Sendable {
    static let maxStandardToolLeaseSeconds = 900
    static let maxAgentToolLeaseSeconds = 3_600
    static let maxBenchmarkBytes = 64 * 1_024 * 1_024

    var version = DroneVersion.control
    var command = "status"
    var requestID: UUID?
    var controllerID: UUID?
    var workspaceID: UUID?
    var permissions: [String]?
    var lifetimeSeconds: Int?
    var secretName: String?
    var benchBytes: Int?
    var revokeSecrets: Bool?

    func validate() throws {
        guard version == DroneVersion.control else { throw DroneWorkerError.unsupportedControlVersion }
        switch command {
        case "status", "controllers", "drain", "drain-stop", "resume", "secrets-list", "reload-trusted", "reload-config", "restart-hint":
            guard hasNoOptionalArguments else { throw DroneWorkerError.invalidArguments }
        case "bench":
            guard requestID == nil, controllerID == nil, workspaceID == nil,
                  permissions == nil, lifetimeSeconds == nil, secretName == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
            if let benchBytes {
                guard (1 ... Self.maxBenchmarkBytes).contains(benchBytes) else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        case "secrets-register", "secrets-remove":
            guard requestID == nil, controllerID == nil, workspaceID == nil,
                  permissions == nil, lifetimeSeconds == nil, benchBytes == nil, revokeSecrets == nil,
                  let secretName, DroneSecretReferenceMetadata.isValidName(secretName)
            else { throw DroneWorkerError.invalidArguments }
        case "secrets-verify", "secrets-revoke":
            guard requestID == nil, controllerID == nil, workspaceID == nil,
                  permissions == nil, lifetimeSeconds == nil, benchBytes == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
            if let secretName {
                guard DroneSecretReferenceMetadata.isValidName(secretName) else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        case "approve":
            guard requestID != nil, controllerID == nil, workspaceID == nil,
                  lifetimeSeconds == nil, secretName == nil, benchBytes == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
            if let permissions {
                guard Self.isValidPermissionList(permissions, allowed: DronePermissionsPolicy.validNames) else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        case "reject":
            guard requestID != nil, controllerID == nil, workspaceID == nil,
                  permissions == nil, lifetimeSeconds == nil, secretName == nil, benchBytes == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
        case "revoke":
            guard controllerID != nil, requestID == nil, workspaceID == nil,
                  permissions == nil, lifetimeSeconds == nil, secretName == nil, benchBytes == nil
            else { throw DroneWorkerError.invalidArguments }
        case "grant", "revoke-grants":
            guard requestID == nil, controllerID != nil, workspaceID == nil,
                  let permissions,
                  Self.isValidPermissionList(permissions, allowed: DronePermissionsPolicy.validNames),
                  lifetimeSeconds == nil, secretName == nil, benchBytes == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
        case "grant-tools":
            guard requestID == nil, controllerID != nil, workspaceID != nil,
                  let permissions,
                  Self.isValidPermissionList(permissions, allowed: DronePermissionsPolicy.toolNames),
                  let lifetimeSeconds, secretName == nil, benchBytes == nil, revokeSecrets == nil
            else { throw DroneWorkerError.invalidArguments }
            let maxLifetime = permissions.contains("agent")
                ? Self.maxAgentToolLeaseSeconds
                : Self.maxStandardToolLeaseSeconds
            guard (1 ... maxLifetime).contains(lifetimeSeconds) else {
                throw DroneWorkerError.invalidArguments
            }
        default: throw DroneWorkerError.invalidArguments
        }
    }

    private var hasNoOptionalArguments: Bool {
        requestID == nil && controllerID == nil && workspaceID == nil
            && permissions == nil && lifetimeSeconds == nil
            && secretName == nil && benchBytes == nil && revokeSecrets == nil
    }

    private static func isValidPermissionList(_ permissions: [String], allowed: [String]) -> Bool {
        !permissions.isEmpty
            && permissions.count <= allowed.count
            && Set(permissions).count == permissions.count
            && permissions.allSatisfy({ allowed.contains($0) })
    }
}

/// Independent of the execution module so the small CLI can print a lease
/// whose JSON is directly decodable as DroneToolLease by a controller adapter.
struct DroneControlToolLease: Codable, Equatable, Sendable {
    struct Job: Codable, Equatable, Sendable { let rawValue: UUID }
    let id: UUID
    let controllerID: UUID
    let droneID: UUID
    let jobID: Job
    let workspaceID: UUID
    let expiresAt: TimeInterval
}

enum DroneOwnerCommand {
    static func parse(_ arguments: [String]) throws -> DroneControlRequest {
        guard let command = arguments.first else { throw DroneWorkerError.invalidArguments }
        let request: DroneControlRequest
        switch command {
        case "controllers", "drain", "drain-stop", "resume", "secrets-list":
            guard arguments.count == 1 else { throw DroneWorkerError.invalidArguments }
            request = DroneControlRequest(command: command)
        case "bench":
            if arguments.count == 1 {
                request = DroneControlRequest(command: command)
            } else if arguments.count == 2, let bytes = Int(arguments[1]) {
                request = DroneControlRequest(command: command, benchBytes: bytes)
            } else {
                throw DroneWorkerError.invalidArguments
            }
        case "secrets-register", "secrets-remove":
            guard arguments.count == 2 else { throw DroneWorkerError.invalidArguments }
            request = DroneControlRequest(command: command, secretName: arguments[1])
        case "secrets-verify", "secrets-revoke":
            if arguments.count == 1 {
                request = DroneControlRequest(command: command)
            } else if arguments.count == 2 {
                request = DroneControlRequest(command: command, secretName: arguments[1])
            } else {
                throw DroneWorkerError.invalidArguments
            }
        case "revoke":
            if arguments.count == 2, let controller = UUID(uuidString: arguments[1]) {
                request = DroneControlRequest(command: command, controllerID: controller)
            } else if arguments.count == 3 {
                if arguments[2] == "--revoke-secrets", let controller = UUID(uuidString: arguments[1]) {
                    request = DroneControlRequest(command: command, controllerID: controller, revokeSecrets: true)
                } else if arguments[1] == "--revoke-secrets", let controller = UUID(uuidString: arguments[2]) {
                    request = DroneControlRequest(command: command, controllerID: controller, revokeSecrets: true)
                } else {
                    throw DroneWorkerError.invalidArguments
                }
            } else {
                throw DroneWorkerError.invalidArguments
            }
        case "grant", "revoke-grants":
            guard arguments.count == 3, let controller = UUID(uuidString: arguments[1]) else {
                throw DroneWorkerError.invalidArguments
            }
            let permissions = try DronePermissionsPolicy.parse(arguments[2])
            request = DroneControlRequest(
                command: command, controllerID: controller,
                permissions: permissions
            )
        case "grant-tools":
            guard arguments.count == 5, let controller = UUID(uuidString: arguments[1]),
                  let workspace = UUID(uuidString: arguments[2]), let lifetime = Int(arguments[4]) else {
                throw DroneWorkerError.invalidArguments
            }
            request = DroneControlRequest(
                command: command, controllerID: controller, workspaceID: workspace,
                permissions: arguments[3].split(separator: ",", omittingEmptySubsequences: false).map(String.init),
                lifetimeSeconds: lifetime
            )
        default: throw DroneWorkerError.invalidArguments
        }
        try request.validate()
        return request
    }
}

enum DronePairingProgress: String, Codable, Sendable {
    case waitingForPilot, connected, grantFailed
}

struct DroneApprovalSummary: Codable, Equatable, Sendable {
    let requestID: UUID
    let verificationCode: String
    let isKeyChange: Bool
}

struct DroneWorkerHealthSnapshot: Codable, Equatable, Sendable {
    let listenerReady: Bool
    let paired: Bool
    let storageHealthy: Bool
}

/// Local counters only. No terminal contents, commands or arguments leave the engines.
struct DroneActivitySummary: Codable, Equatable, Sendable {
    let runningJobs: Int
    let liveTerminals: Int
    let attachedTerminals: Int
    let recentOutput: Bool
}

struct DroneControllerTransport: Codable, Equatable, Sendable {
    let controllerID: UUID
    let connectionID: UUID
    let keyExchange: String
    let pqc: Bool

    var rendered: String {
        "controller=\(controllerID.uuidString) connection=\(connectionID.uuidString) kex=\(keyExchange) pqc=\(pqc)"
    }
}

struct DroneControlResponse: Codable, Equatable, Sendable {
    var policyDigest: String?
    var managedBy: [String]?
    let version: Int
    let workerVersion: String
    let protocolVersion: UInt16
    let paired: Bool
    let processIdentifier: Int32
    let executionEnabled: Bool
    let workerHealth: DroneWorkerHealthSnapshot?
    var approvals: [DroneApprovalSummary]
    var socketActivated: Bool?
    var controllers: [UUID]?
    var controllerTransports: [DroneControllerTransport]?
    var pairingProgress: [UUID: DronePairingProgress]?
    var activity: DroneActivitySummary?
    var toolLease: DroneControlToolLease?
    var machineStatus: DroneControlMachineStatus?
    var drainRequested: Bool?
    var activeJobId: String?
    var syncedWorkspaces: [DroneControlSyncedWorkspace]?
    var bootstrapState: DroneControlBootstrapState?
    var benchmarkSummary: DroneControlBenchmarkSummary?
    var secretReferenceCount: Int?
    var secretReferences: [DroneSecretReferenceMetadata]?
    var revokedSecretCount: Int?
    var listeningPort: UInt16?
    var controlAPIVersion: Int?
    var cpuFraction: Double?
    var memoryFraction: Double?

    init(paths: DronePaths, workerHealth: DroneWorkerHealthSnapshot? = nil) {
        controlAPIVersion = 2
        version = DroneVersion.control
        let policy = DevicePolicy.load(.drone)
        policyDigest = policy.digest
        managedBy = policy.managedBy
        workerVersion = DroneVersion.marketing
        protocolVersion = DroneVersion.protocolVersion
        paired = workerHealth?.paired ?? false
        processIdentifier = getpid()
        executionEnabled = paths.workspace != nil
        self.workerHealth = workerHealth
        approvals = []
    }

    init(
        version: Int,
        workerVersion: String,
        protocolVersion: UInt16,
        paired: Bool,
        processIdentifier: Int32,
        executionEnabled: Bool = false,
        workerHealth: DroneWorkerHealthSnapshot? = nil,
        approvals: [DroneApprovalSummary] = []
    ) {
        self.version = version
        self.workerVersion = workerVersion
        self.protocolVersion = protocolVersion
        self.paired = paired
        self.processIdentifier = processIdentifier
        self.executionEnabled = executionEnabled
        self.workerHealth = workerHealth
        self.approvals = approvals
    }
}

enum DroneControlCodec {
    static let maximumBytes = 16 * 1_024

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= maximumBytes else { throw DroneWorkerError.invalidResponse }
        return data
    }

    static func decodeResponse(_ data: Data) throws -> DroneControlResponse {
        guard !data.isEmpty, data.count <= maximumBytes else { throw DroneWorkerError.invalidResponse }
        return try JSONDecoder().decode(DroneControlResponse.self, from: data)
    }
}

/// Shuts down a blocking subscription read while its owning queue retains the file descriptor.
final class DroneControlSubscriptionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    private var cancelled = false

    func register(_ fd: Int32) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            descriptor = fd
        }
    }

    func unregister() { lock.withLock { descriptor = nil } }
    func cancel() {
        lock.withLock {
            cancelled = true
            if let descriptor { _ = shutdown(descriptor, SHUT_RDWR) }
        }
    }
}

struct DroneControlClient {
    let paths: DronePaths
    var timeout: TimeInterval = 1
    var endpoint: URL?

    func status() throws -> DroneControlResponse {
        try send(DroneControlRequest())
    }

    func drain() throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "drain"))
    }

    func resume() throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "resume"))
    }

    func bench(bytes: Int? = nil) throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "bench", benchBytes: bytes))
    }

    func listSecretReferences() throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "secrets-list"))
    }

    func registerSecretReference(name: String) throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "secrets-register", secretName: name))
    }

    func verifySecretReferences(name: String? = nil) throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "secrets-verify", secretName: name))
    }

    func removeSecretReference(name: String) throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "secrets-remove", secretName: name))
    }

    func revokeSecretReferences(name: String? = nil) throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "secrets-revoke", secretName: name))
    }

    func reloadTrustedControllers() throws -> DroneControlResponse {
        try send(DroneControlRequest(command: "reload-trusted"))
    }

    func send(_ controlRequest: DroneControlRequest) throws -> DroneControlResponse {
        try controlRequest.validate()
        let descriptor = try connectSocket()
        defer { _ = Darwin.close(descriptor) }
        var request = try DroneControlCodec.encode(controlRequest)
        request.append(0x0A)
        try DroneUnixSocket.writeAll(request, to: descriptor)
        let response = try DroneUnixSocket.readLine(from: descriptor, maximum: DroneControlCodec.maximumBytes)
        let decoded = try DroneControlCodec.decodeResponse(response)
        guard decoded.version == DroneVersion.control else { throw DroneWorkerError.unsupportedControlVersion }
        return decoded
    }

    func callV2(method: String, params: [String: DroneJSON], streaming: Bool = false, deadline: Date? = nil, lifetime: DroneControlSubscriptionLifetime? = nil, receive: (DroneJSON) throws -> Void) throws {
        let descriptor = try connectSocket()
        defer { lifetime?.unregister(); _ = Darwin.close(descriptor) }
        try lifetime?.register(descriptor)
        if streaming || method == "job.wait" || method == "fleet.sync" || method == "fleet.copy"
            || (method == "fleet.run" && params["wait"] == .bool(true)) {
            var noTimeout = timeval()
            guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw DroneWorkerError.operationFailed }
        }
        let id = DroneJSON.string(UUID().uuidString)
        let req = DroneJSON.object(["version": .integer(2), "id": id, "method": .string(method), "params": .object(params), "stream": .bool(streaming)])
        var frame = try JSONEncoder().encode(req)
        guard frame.count <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidArguments }
        frame.append(10)
        try DroneUnixSocket.writeAll(frame, to: descriptor)
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            while let end = pending.firstIndex(of: 10) {
                guard pending.distance(from: pending.startIndex, to: end) <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidResponse }
                let reply = try JSONDecoder().decode(DroneJSON.self, from: pending[..<end])
                pending = Data(pending.suffix(from: pending.index(after: end)))
                guard let fields = reply.fields, fields["id"] == id, fields["version"] == .integer(2) else { throw DroneWorkerError.invalidResponse }
                if fields["ok"] == .bool(false), let error = fields["error"] {
                    throw try JSONDecoder().decode(DroneControlErrorEnvelope.self, from: JSONEncoder().encode(error))
                }
                guard fields["ok"] == .bool(true), let result = fields["result"] else { throw DroneWorkerError.invalidResponse }
                try receive(result)
                if !streaming { return }
            }
            guard pending.count <= DroneControlV2.maximumBytes else { throw DroneWorkerError.invalidResponse }
            if let deadline {
                let remain = deadline.timeIntervalSinceNow
                guard remain > 0 else { throw DroneWorkerError.operationFailed }
                var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let result = poll(&descriptorState, 1, Int32(min(ceil(remain * 1000), Double(Int32.max))))
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw DroneWorkerError.operationFailed }
            }
            let size = Darwin.read(descriptor, &buffer, buffer.count)
            if size < 0 && errno == EINTR { continue }
            guard size > 0 else { throw DroneWorkerError.invalidResponse }
            pending.append(contentsOf: buffer.prefix(size))
        }
    }

    func events(topics: [String]) -> AsyncThrowingStream<Void, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let lifetime = DroneControlSubscriptionLifetime()
            continuation.onTermination = { _ in lifetime.cancel() }
            DispatchQueue.global(qos: .utility).async {
                do {
                    try self.callV2(method: "events.subscribe", params: ["topics": .array(topics.map(DroneJSON.string))],
                                    streaming: true, lifetime: lifetime) { _ in continuation.yield(()) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }

    private enum SubscriptionComplete: Error { case matched }

    func waitForEvent(topics: [String], deadline: Date? = nil, controlAPIVersion: Int? = 2, until condition: () throws -> Bool) throws {
        if (controlAPIVersion ?? 1) < 2 {
            while deadline.map({ $0.timeIntervalSinceNow > 0 }) ?? true {
                if try condition() { return }
                usleep(250_000)
            }
            throw DroneWorkerError.operationFailed
        }
        let filter = DroneJSON.array(topics.map(DroneJSON.string))
        do {
            try callV2(method: "events.subscribe", params: ["topics": filter], streaming: true, deadline: deadline) { _ in
                // Check after registration as well as on each change, closing the read/subscribe race.
                if try condition() { throw SubscriptionComplete.matched }
            }
        } catch SubscriptionComplete.matched { return }
    }

    func waitForSocket(until deadline: Date) -> Bool {
        let path = paths.controlSocket
        if FileManager.default.fileExists(atPath: path.path) { return true }
        let queue = kqueue()
        guard queue >= 0 else { return false }
        defer { _ = Darwin.close(queue) }
        while deadline.timeIntervalSinceNow > 0 {
            var directory = path.deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
                directory.deleteLastPathComponent()
            }
            let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            defer { _ = Darwin.close(descriptor) }
            var change = kevent(ident: UInt(descriptor), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_ONESHOT),
                                fflags: UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_DELETE), data: 0, udata: nil)
            guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { return false }
            if FileManager.default.fileExists(atPath: path.path) { return true }
            if directory != path.deletingLastPathComponent(),
               FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path) { continue }
            let seconds = max(0, deadline.timeIntervalSinceNow)
            var wait = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - floor(seconds)) * 1_000_000_000))
            var event = kevent()
            let result = kevent(queue, nil, 0, &event, 1, &wait)
            if result < 0 && errno == EINTR { continue }
            if result <= 0 { return false }
        }
        return false
    }

    private func connectSocket() throws -> Int32 {
        var socketURL = endpoint ?? paths.controlSocket
        if endpoint == nil, !FileManager.default.fileExists(atPath: socketURL.path), paths.legacyControlSocket.path.utf8.count < 104 {
            socketURL = paths.legacyControlSocket
        }
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(socketURL.deletingLastPathComponent()) else { throw DroneWorkerError.notInstalled }
        var info = stat()
        guard lstat(socketURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw DroneWorkerError.notInstalled }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DroneWorkerError.operationFailed }
        var connectedSuccessfully = false
        defer { if !connectedSuccessfully { _ = Darwin.close(descriptor) } }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        try setTimeout(descriptor)

        var address = try DroneUnixSocket.address(for: socketURL)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw DroneWorkerError.operationFailed }
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0, user == getuid() else { throw DroneWorkerError.unsafeFile }
        connectedSuccessfully = true
        return descriptor

    }

    private func setTimeout(_ descriptor: Int32) throws {
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var value = timeval(
            tv_sec: Int(timeout),
            tv_usec: __darwin_suseconds_t((timeout - floor(timeout)) * 1_000_000)
        )
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &value,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0,
        setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &value,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 else { throw DroneWorkerError.operationFailed }
    }
}

enum DroneStatusEvaluator {
    static func state(response: DroneControlResponse?, launchdLoaded: Bool) -> DroneOperationalState {
        if let response {
            guard response.version == DroneVersion.control,
                  response.protocolVersion == DroneVersion.protocolVersion
            else { return .incompatible }
            guard response.executionEnabled else { return .disabled }
            guard let health = response.workerHealth,
                  health.listenerReady, health.storageHealthy
            else { return .unhealthy }
            return health.paired ? .paired : .listening
        }
        return launchdLoaded ? .unhealthy : .stopped
    }
}

extension DroneUnixSocket {
    static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw DroneWorkerError.operationFailed }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if bytesWritten < 0, errno == EINTR { continue }
                guard bytesWritten > 0 else { throw DroneWorkerError.operationFailed }
                written += bytesWritten
            }
        }
    }

    static func readLine(from descriptor: Int32, maximum: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while data.count <= maximum {
            let bytesRead = Darwin.read(descriptor, &buffer, min(buffer.count, maximum + 1 - data.count))
            if bytesRead < 0, errno == EINTR { continue }
            guard bytesRead > 0 else { throw DroneWorkerError.invalidResponse }
            data.append(contentsOf: buffer.prefix(bytesRead))
            if let newline = data.firstIndex(of: 0x0A) {
                guard newline == data.index(before: data.endIndex) else {
                    throw DroneWorkerError.invalidResponse
                }
                data.removeLast()
                return data
            }
        }
        throw DroneWorkerError.invalidResponse
    }
}
