import Foundation
#if os(Linux)
import Glibc
#else
import CryptoKit
import Darwin
import IOKit
import SystemConfiguration
#endif

@_silgen_name("flock")
private func droneSupportFlock(_ fd: Int32, _ operation: Int32) -> Int32

public struct DroneMachineIdentity: Equatable, Sendable {
    public static let maxDisplayNameBytes = 64
    public static let maxHostNameBytes = 64
    public static let maxHardwareFieldBytes = 64

    public let displayName: String
    public let hostName: String
    public let hardwareModel: String
    public let processor: String

    public static func current(configuredName: String? = nil) -> DroneMachineIdentity {
        #if os(Linux)
        let rawHostName: String = {
            var buffer = [CChar](repeating: 0, count: 256)
            guard gethostname(&buffer, buffer.count - 1) == 0 else { return "localhost" }
            return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }()
        let hostName = sanitize(rawHostName, maxBytes: maxHostNameBytes) ?? ""
        let displayName = sanitizeDisplayName(configuredName) ?? sanitizeDisplayName(hostName) ?? "Linux"
        let product = try? String(contentsOfFile: "/sys/devices/virtual/dmi/id/product_name", encoding: .utf8)
        let hardwareModel = sanitize(product ?? "", maxBytes: maxHardwareFieldBytes) ?? ""
        var uts = utsname()
        _ = uname(&uts)
        let processor = withUnsafeBytes(of: &uts.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #else
        let computerName = readComputerName()
        let localHost = readLocalHostName()
        let fallbackHost = ProcessInfo.processInfo.hostName
        let rawHost = localHost.isEmpty ? fallbackHost : "\(localHost).local"
        let hostName = sanitize(rawHost, maxBytes: maxHostNameBytes) ?? ""
        let displayName = sanitizeDisplayName(configuredName)
            ?? sanitizeDisplayName(computerName)
            ?? sanitizeDisplayName(localHost)
            ?? sanitizeDisplayName(stripLocalSuffix(hostName))
            ?? "Mac"
        let hardwareModel = sanitize(readHardwareModel(), maxBytes: maxHardwareFieldBytes) ?? ""
        let processor = sanitize(readProcessorBrand(), maxBytes: maxHardwareFieldBytes) ?? ""
        #endif
        return DroneMachineIdentity(
            displayName: displayName,
            hostName: hostName,
            hardwareModel: hardwareModel,
            processor: processor
        )
    }

    static func sanitizeDisplayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return sanitize(raw, maxBytes: maxDisplayNameBytes)
    }

    static func sanitize(_ raw: String, maxBytes: Int) -> String? {
        var scalars: [UnicodeScalar] = []
        var previousSpace = false
        for scalar in raw.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousSpace && !scalars.isEmpty {
                    scalars.append(" ")
                    previousSpace = true
                }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                scalars.append(scalar)
                previousSpace = false
            }
        }
        while scalars.last == " " { scalars.removeLast() }
        guard !scalars.isEmpty else { return nil }
        var result = ""
        var byteCount = 0
        for scalar in scalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            result.unicodeScalars.append(scalar)
            byteCount += scalarBytes
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Generates a readable, collision-resistant Bonjour service instance ID
    /// (`<slug>-<random-hex>`, 17–53 ASCII bytes of `[a-z0-9-]`).
    static func makeBonjourInstanceID(
        configuredName: String? = nil,
        hostName: String? = nil,
        fallbackName: String? = nil,
        randomHex: String? = nil
    ) -> String {
        let candidates = [
            configuredName,
            hostName.map(stripLocalSuffix),
            fallbackName,
        ]
        let slug = candidates
            .compactMap { $0.flatMap(bonjourSlug) }
            .first { !$0.isEmpty } ?? "drone"
        let hexSource = (randomHex ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            .lowercased()
            .filter { $0.isASCII && $0.isHexDigit }
        let suffixLength = max(12, 16 - slug.utf8.count)
        let suffix: String
        if hexSource.count >= suffixLength {
            suffix = String(hexSource.prefix(suffixLength))
        } else {
            let padding = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            suffix = String((hexSource + padding).prefix(suffixLength))
        }
        return "\(slug)-\(suffix)"
    }

    private static func bonjourSlug(_ raw: String) -> String {
        var result = ""
        var previousDash = false
        for scalar in raw.lowercased().unicodeScalars {
            let value = scalar.value
            let isAlphaNum = (48 ... 57).contains(value) || (97 ... 122).contains(value)
            if isAlphaNum {
                if result.utf8.count >= 40 { break }
                result.unicodeScalars.append(scalar)
                previousDash = false
            } else if !previousDash && !result.isEmpty && result.utf8.count < 40 {
                result.append("-")
                previousDash = true
            }
        }
        while result.hasSuffix("-") { result.removeLast() }
        return result
    }

    private static func stripLocalSuffix(_ host: String) -> String {
        if host.lowercased().hasSuffix(".local.") {
            return String(host.dropLast(".local.".count))
        }
        if host.lowercased().hasSuffix(".local") {
            return String(host.dropLast(".local".count))
        }
        return host
    }

    #if !os(Linux)
    private static func readComputerName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        return Host.current().localizedName ?? ""
    }

    private static func readLocalHostName() -> String {
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty {
            return name
        }
        return stripLocalSuffix(ProcessInfo.processInfo.hostName)
    }

    private static func readHardwareModel() -> String {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if entry != IO_OBJECT_NULL {
            defer { IOObjectRelease(entry) }
            if let property = IORegistryEntryCreateCFProperty(
                entry,
                "product-name" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? Data {
                let bytes = property.prefix { $0 != 0 }
                if let name = String(data: bytes, encoding: .utf8), !name.isEmpty {
                    return name
                }
            }
        }
        return readSysctlString("hw.model")
    }

    private static func readProcessorBrand() -> String {
        readSysctlString("machdep.cpu.brand_string")
    }

    private static func readSysctlString(_ key: String) -> String {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1, size <= 256 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0 else { return "" }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
    #endif
}

public struct DronePaths: Sendable {
    public static let productionLabel = "app.blau.drone"

    public let root: URL
    public let configuration: URL
    public let state: URL
    public let identity: URL
    public let pairings: URL
    public let runtime: URL
    public let logs: URL
    public let releases: URL
    public let current: URL
    public let launchAgent: URL
    public let label: String
    #if os(Linux)
    private let hasHostPartition: Bool
    #endif
    public let usesTestOverrides: Bool
    public let logLimit: Int
    public var workspace: URL?
    public var permissionsPolicy: String?
    public var listenPort: UInt16?
    public var displayName: String?

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        workspaceOverride: URL? = nil,
        permissionsPolicyOverride: String? = nil,
        listenPortOverride: UInt16? = nil,
        displayNameOverride: String? = nil
    ) {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let overriddenRoot = environment["BLAU_DRONE_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let resolvedWorkspace = workspaceOverride ?? environment["BLAU_DRONE_WORKSPACE"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        workspace = resolvedWorkspace.map {
            $0.standardizedFileURL.resolvingSymlinksInPath()
        }
        permissionsPolicy = permissionsPolicyOverride ?? environment["BLAU_DRONE_PERMISSIONS"]
        if let listenPortOverride, listenPortOverride > 0 {
            listenPort = listenPortOverride
        } else if let rawPort = environment["BLAU_DRONE_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = UInt16(rawPort), parsed > 0 {
            listenPort = parsed
        } else {
            listenPort = nil
        }
        displayName = DroneMachineIdentity.sanitizeDisplayName(
            displayNameOverride ?? environment["BLAU_DRONE_NAME"]
        )
        let label = environment["BLAU_DRONE_LABEL"] ?? Self.productionLabel
        #if os(Linux)
        let platform = DronePlatformPaths(home: home, environment: environment, override: overriddenRoot)
        root = platform.root
        configuration = platform.configuration
        state = platform.state
        runtime = platform.runtime
        identity = state.appendingPathComponent("identity", isDirectory: true)
        pairings = state.appendingPathComponent("pairings", isDirectory: true)
        logs = state.appendingPathComponent("logs", isDirectory: true)
        releases = root.appendingPathComponent("releases", isDirectory: true)
        current = root.appendingPathComponent("current")
        launchAgent = platform.userUnit
        hasHostPartition = platform.hasHostPartition
        #else
        root = overriddenRoot ?? home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(Self.productionLabel, isDirectory: true)
        configuration = root.appendingPathComponent("config", isDirectory: true)
        state = root.appendingPathComponent("state", isDirectory: true)
        identity = state.appendingPathComponent("identity", isDirectory: true)
        pairings = state.appendingPathComponent("pairings", isDirectory: true)
        runtime = root.appendingPathComponent("run", isDirectory: true)
        logs = overriddenRoot?.appendingPathComponent("logs", isDirectory: true) ?? home
            .appendingPathComponent("Library/Logs", isDirectory: true)
            .appendingPathComponent(Self.productionLabel, isDirectory: true)
        releases = root.appendingPathComponent("releases", isDirectory: true)
        current = root.appendingPathComponent("current")
        launchAgent = overriddenRoot?
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist") ?? home
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
        #endif
        self.label = label
        usesTestOverrides = overriddenRoot != nil
        let requestedLogLimit = environment["BLAU_DRONE_LOG_LIMIT"].flatMap(Int.init)
        logLimit = requestedLogLimit.map { min(DroneLog.maximumLimit, max(1_024, $0)) }
            ?? DroneLog.maximumLimit
    }

    var legacyControlSocket: URL { runtime.appendingPathComponent("control.sock") }

    public var controlSocket: URL {
        #if os(Linux)
        return legacyControlSocket
        #else
        if usesTestOverrides && legacyControlSocket.path.utf8.count < 104 { return legacyControlSocket }
        var directory = "blau-drone-" + String(getuid())
        if usesTestOverrides {
            let digest = SHA256.hash(data: Data(root.path.utf8))
            directory += "-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        return URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(directory).appendingPathComponent("control.sock")
        #endif
    }

    var installedCLI: URL {
        current.appendingPathComponent("drone")
    }

    var installedDaemon: URL {
        current.appendingPathComponent("droned")
    }

    /// Bootstrap Brewfile & installed harness versions manifest (`bootstrap-manifest.json`).
    var bootstrapManifest: URL {
        state.appendingPathComponent("bootstrap-manifest.json")
    }

    /// Keychain secret reference metadata index (`secret-refs.json`) — names only, NEVER values.
    public var secretReferencesIndex: URL {
        state.appendingPathComponent("secret-refs.json")
    }

    /// Root directory containing synced per-workspace git mirrors/worktrees.
    var workspacesRoot: URL {
        state.appendingPathComponent("workspaces", isDirectory: true)
    }

    /// Root directory for staging job harvest tar archives before Pilot reads them.
    var harvestStagingDirectory: URL {
        state.appendingPathComponent("harvest", isDirectory: true)
    }

    /// Persisted machine status / drain state (`machine-state.json`).
    var machineStateFile: URL {
        state.appendingPathComponent("machine-state.json")
    }

    /// Cached throughput benchmark summary (`benchmark.json`).
    var benchmarkCacheFile: URL {
        state.appendingPathComponent("benchmark.json")
    }

    /// Owner-configured trusted Pilot controllers (`trusted-controllers.json`, mode 0600).
    var trustedControllersFile: URL {
        configuration.appendingPathComponent("trusted-controllers.json")
    }

    /// Consumed single-use v2 enrollment token ledger (`consumed-enrollment-tokens.json`, mode 0600).
    var consumedEnrollmentTokensFile: URL {
        configuration.appendingPathComponent("consumed-enrollment-tokens.json")
    }

    /// Resolves a path-contained directory for a synced workspace under `workspacesRoot`.
    func workspaceDirectory(for workspaceId: String) throws -> URL {
        guard Self.isSafeIdentifier(workspaceId) else { throw DroneWorkerError.unsafeFile }
        return workspacesRoot.appendingPathComponent(workspaceId, isDirectory: true)
    }

    /// Resolves a path-contained harvest staging directory for a job under `harvestStagingDirectory`.
    func harvestDirectory(for jobId: String) throws -> URL {
        guard Self.isSafeIdentifier(jobId) else { throw DroneWorkerError.unsafeFile }
        return harvestStagingDirectory.appendingPathComponent(jobId, isDirectory: true)
    }

    func harvestDirectory(for workspaceId: String, jobId: String) throws -> URL {
        guard Self.isSafeIdentifier(workspaceId), Self.isSafeIdentifier(jobId) else {
            throw DroneWorkerError.unsafeFile
        }
        return harvestStagingDirectory
            .appendingPathComponent(workspaceId, isDirectory: true)
            .appendingPathComponent(jobId, isDirectory: true)
    }

    /// Pilot-side `worktrees.json` registry file in Pilot's Application Support directory
    /// (or `$BLAU_PILOT_ROOT/worktrees.json` for isolated tests).
    static func pilotWorktreesFile(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL {
        if let overridden = environment["BLAU_PILOT_ROOT"], !overridden.isEmpty {
            return URL(fileURLWithPath: overridden, isDirectory: true)
                .appendingPathComponent("worktrees.json")
        }
        let appSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Pilot", isDirectory: true)
            .appendingPathComponent("worktrees.json")
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... 128).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !value.contains(".."),
              !value.hasSuffix("."),
              !value.lowercased().hasSuffix(".lock")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }

    func configured(
        workspace: URL?,
        permissionsPolicy: String?,
        listenPort: UInt16? = nil,
        displayName: String? = nil
    ) -> DronePaths {
        var copy = self
        if let workspace {
            copy.workspace = workspace.standardizedFileURL.resolvingSymlinksInPath()
        }
        if let permissionsPolicy {
            copy.permissionsPolicy = permissionsPolicy
        }
        if let listenPort, listenPort > 0 {
            copy.listenPort = listenPort
        }
        if let sanitizedName = DroneMachineIdentity.sanitizeDisplayName(displayName) {
            copy.displayName = sanitizedName
        }
        return copy
    }

    var daemonEnvironment: [String: String] {
        var environment: [String: String] = [:]
        if usesTestOverrides {
            environment["BLAU_DRONE_ROOT"] = root.path
            environment["BLAU_DRONE_LOG_LIMIT"] = String(logLimit)
        }
        if let workspace {
            environment["BLAU_DRONE_WORKSPACE"] = workspace.path
        }
        if let permissionsPolicy {
            environment["BLAU_DRONE_PERMISSIONS"] = permissionsPolicy
        }
        if let listenPort, listenPort > 0 {
            environment["BLAU_DRONE_PORT"] = String(listenPort)
        }
        if let displayName, !displayName.isEmpty {
            environment["BLAU_DRONE_NAME"] = displayName
        }
        return environment
    }

    public func prepareWorkerDirectories() throws {
        #if os(Linux)
        guard getuid() != 0, hasHostPartition else { throw DroneWorkerError.unsafeFile }
        try validateSocketPath()
        if !usesTestOverrides {
            guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(runtime.deletingLastPathComponent()) else { throw DroneWorkerError.unsafeFile }
        }
        #endif
        for directory in [
            root, configuration, state, identity, pairings, runtime, logs,
            workspacesRoot, harvestStagingDirectory, controlSocket.deletingLastPathComponent(),
        ] {
            try DroneFileSystem.ensurePrivateDirectory(directory)
        }
    }

    func prepareInstallationDirectories() throws {
        try prepareWorkerDirectories()
        try DroneFileSystem.ensurePrivateDirectory(releases)
        try DroneFileSystem.ensureDirectory(
            launchAgent.deletingLastPathComponent(),
            mode: 0o755,
            privateDirectory: false
        )
    }

    public func validateSocketPath() throws {
        guard controlSocket.path.utf8.count < 104 else { throw DroneWorkerError.unsafeFile }
    }

    public struct PermissionFinding: Codable, Sendable {
        public let path: String
        public let expectedMode: String
        public let actualMode: String?
        public let owner: UInt32?
    }

    public func permissionFindings() -> [PermissionFinding] {
        var checks: [(URL, mode_t, Bool)] = [root, configuration, state, identity, pairings, runtime, logs, releases].map { ($0, 0o700, false) }
        checks += [workspacesRoot, harvestStagingDirectory].map { ($0, 0o700, true) }
        checks += [(launchAgent, 0o644, false), (installedCLI, 0o755, false), (installedDaemon, 0o755, false)]
        return checks.compactMap { url, expected, optional in
            var info = stat()
            let exists = lstat(url.path, &info) == 0
            if !exists && optional && errno == ENOENT { return nil }
            if exists, info.st_uid == getuid(), info.st_mode & 0o7777 == expected { return nil }
            return PermissionFinding(path: url.path, expectedMode: String(format: "%04o", expected),
                                     actualMode: exists ? String(format: "%04o", info.st_mode & 0o7777) : nil,
                                     owner: exists ? info.st_uid : nil)
        }
    }

    func permissionsAreValid() -> Bool { permissionFindings().isEmpty }
}

public enum DroneFileSystem {
    public static func ensurePrivateDirectory(_ url: URL) throws {
        try ensureDirectory(url, mode: 0o700, privateDirectory: true)
    }

    public static func ensureDirectory(_ url: URL, mode: mode_t, privateDirectory: Bool) throws {
        let path = url.path
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(path, flags)
        var created = false
        if fd < 0 {
            guard errno == ENOENT else { throw DroneWorkerError.unsafeFile }
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            created = mkdir(path, mode) == 0
            guard created || errno == EEXIST else { throw DroneWorkerError.unsafeFile }
            fd = open(path, flags)
        }
        guard fd >= 0 else { throw DroneWorkerError.unsafeFile }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              !privateDirectory || info.st_mode & 0o077 == 0
        else { throw DroneWorkerError.unsafeFile }
        if info.st_mode & 0o7777 != mode, created || privateDirectory {
            guard fchmod(fd, mode) == 0 else { throw DroneWorkerError.unsafeFile }
        }
    }

    public static func verifyPrivateDirectoryIfPresent(_ url: URL) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return false }
            throw DroneWorkerError.unsafeFile
        }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw DroneWorkerError.unsafeFile }
        return true
    }

    public static func readPrivateRegularFile(
        at url: URL,
        maxBytes: Int,
        requirePrivateMode: Bool = true
    ) throws -> Data? {
        guard maxBytes >= 0 else { throw DroneWorkerError.unsafeFile }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw DroneWorkerError.unsafeFile
        }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              !requirePrivateMode || info.st_mode & 0o077 == 0,
              info.st_size >= 0,
              info.st_size <= Int64(maxBytes)
        else { throw DroneWorkerError.unsafeFile }
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), maxBytes))
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let remaining = maxBytes - data.count + 1
            let readSize = min(buffer.count, remaining)
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, readSize)
            }
            if bytesRead > 0 {
                guard data.count + bytesRead <= maxBytes else { throw DroneWorkerError.unsafeFile }
                data.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                return data
            } else if errno == EINTR {
                continue
            } else {
                throw DroneWorkerError.unsafeFile
            }
        }
    }

    public static func withFileLock<T>(
        at lockURL: URL,
        exclusive: Bool = true,
        wait: Bool = true,
        body: () throws -> T
    ) throws -> T {
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DroneWorkerError.unsafeFile }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              fchmod(fd, 0o600) == 0
        else { throw DroneWorkerError.unsafeFile }
        let operation = (exclusive ? LOCK_EX : LOCK_SH) | (wait ? 0 : LOCK_NB)
        while droneSupportFlock(fd, operation) != 0 {
            if errno == EINTR { continue }
            throw DroneWorkerError.operationFailed
        }
        defer { _ = droneSupportFlock(fd, LOCK_UN) }
        return try body()
    }

    public static func setMode(_ mode: mode_t, for url: URL) throws {
        guard chmod(url.path, mode) == 0 else { throw DroneWorkerError.unsafeFile }
    }

    static func hasMode(_ url: URL, mode: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid() else { return false }
        return info.st_mode & 0o7777 == mode
    }

    static func requireExecutable(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              access(url.path, X_OK) == 0
        else { throw DroneWorkerError.invalidInstallation }
    }

    public static func writeAtomically(_ data: Data, to url: URL, mode: mode_t) throws {
        let parentDir = url.deletingLastPathComponent()
        let temporary = parentDir
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let initialMode: mode_t = (mode & 0o077) == 0 ? 0o600 : (mode & 0o777)
        var fd = open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            initialMode
        )
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        do {
            guard fchmod(fd, mode) == 0 else { throw DroneWorkerError.unsafeFile }
            if !data.isEmpty {
                try data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { throw DroneWorkerError.operationFailed }
                    var written = 0
                    while written < data.count {
                        let count = write(fd, base.advanced(by: written), data.count - written)
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw DroneWorkerError.operationFailed }
                        written += count
                    }
                }
            }
            guard fsync(fd) == 0 else { throw DroneWorkerError.operationFailed }
            let closed = close(fd)
            fd = -1
            guard closed == 0, rename(temporary.path, url.path) == 0 else {
                throw DroneWorkerError.operationFailed
            }
            let dirFD = open(parentDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirFD >= 0 {
                defer { _ = close(dirFD) }
                _ = fsync(dirFD)
            }
        } catch {
            if fd >= 0 { _ = close(fd) }
            _ = unlink(temporary.path)
            throw error
        }
    }

    static func replaceSymbolicLink(target: String, at url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard symlink(target, temporary.path) == 0 else { throw DroneWorkerError.operationFailed }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw DroneWorkerError.operationFailed
        }
    }
}

struct DroneWorkerConfiguration: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var workspace: String?
    var permissions: [String]?
    var displayName: String?
    var listenPort: UInt16?

    static func load(from paths: DronePaths) throws -> Self? {
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(paths.configuration),
              let data = try DroneFileSystem.readPrivateRegularFile(at: paths.workerConfigurationFile, maxBytes: 64 * 1024)
        else { return nil }
        let result = try JSONDecoder().decode(Self.self, from: data)
        try result.validate()
        return result
    }

    func validate() throws {
        guard schemaVersion == 1 else { throw DroneWorkerError.unsupportedControlVersion }
        if let workspace {
            var directory: ObjCBool = false
            guard workspace.hasPrefix("/"), !workspace.utf8.contains(0), workspace.utf8.count <= 4096,
                  FileManager.default.fileExists(atPath: workspace, isDirectory: &directory), directory.boolValue
            else { throw DroneWorkerError.invalidArguments }
        }
        if let permissions {
            let known = Set(["terminal", "jobs", "files", "git", "agent"])
            guard Set(permissions).isSubset(of: known), Set(permissions).count == permissions.count else { throw DroneWorkerError.invalidArguments }
        }
        if let displayName {
            guard !displayName.isEmpty, DroneMachineIdentity.sanitizeDisplayName(displayName) == displayName else { throw DroneWorkerError.invalidArguments }
        }
        if listenPort == 0 { throw DroneWorkerError.invalidArguments }
    }

    func applying(to paths: DronePaths) -> DronePaths {
        paths.configured(workspace: workspace.map { URL(fileURLWithPath: $0, isDirectory: true) },
                         permissionsPolicy: permissions?.joined(separator: ","), listenPort: listenPort, displayName: displayName)
    }

    func save(to paths: DronePaths) throws {
        try validate()
        try DroneFileSystem.ensurePrivateDirectory(paths.configuration)
        _ = try Self.load(from: paths)
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(self), to: paths.workerConfigurationFile, mode: 0o600)
    }
}

extension DronePaths {
    var workerConfigurationFile: URL { configuration.appendingPathComponent("worker.json") }
}

struct DroneInstallationSnapshot {
    let wasLoaded: Bool
    private let target: String?
    private let workerConfig: Data?
    private let plist: Data?
    private let plistMode: mode_t

    init(paths: DronePaths, wasLoaded: Bool) throws {
        self.wasLoaded = wasLoaded
        _ = try DroneWorkerConfiguration.load(from: paths)
        workerConfig = try DroneFileSystem.readPrivateRegularFile(at: paths.workerConfigurationFile, maxBytes: 64 * 1024)
        if let info = try Self.metadata(paths.current) {
            guard (info.st_mode & S_IFMT) == S_IFLNK else { throw DroneWorkerError.unsafeFile }
            target = try FileManager.default.destinationOfSymbolicLink(atPath: paths.current.path)
        } else {
            target = nil
        }
        if let info = try Self.metadata(paths.launchAgent) {
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw DroneWorkerError.unsafeFile }
            plist = try Data(contentsOf: paths.launchAgent)
            plistMode = info.st_mode & 0o777
        } else {
            plist = nil
            plistMode = 0o644
        }
        guard !wasLoaded || (target != nil && plist != nil) else {
            throw DroneWorkerError.invalidInstallation
        }
    }

    func restore(paths: DronePaths) throws {
        if let workerConfig {
            try DroneFileSystem.writeAtomically(workerConfig, to: paths.workerConfigurationFile, mode: 0o600)
        } else if try Self.metadata(paths.workerConfigurationFile) != nil {
            try FileManager.default.removeItem(at: paths.workerConfigurationFile)
        }
        if let target {
            try DroneFileSystem.replaceSymbolicLink(target: target, at: paths.current)
        } else if try Self.metadata(paths.current) != nil {
            try FileManager.default.removeItem(at: paths.current)
        }
        if let plist {
            try DroneFileSystem.writeAtomically(plist, to: paths.launchAgent, mode: plistMode)
        } else if try Self.metadata(paths.launchAgent) != nil {
            try FileManager.default.removeItem(at: paths.launchAgent)
        }
    }

    private static func metadata(_ url: URL) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw DroneWorkerError.unsafeFile
        }
        guard info.st_uid == getuid() else { throw DroneWorkerError.unsafeFile }
        return info
    }
}

public extension DronePaths {
    var daemonLock: URL { runtime.appendingPathComponent("daemon.lock") }
    var noRestoreRequest: URL { runtime.appendingPathComponent("no-restore-once") }

    func consumeNoRestoreRequest() throws -> Bool {
        guard let marker = try DroneFileSystem.readPrivateRegularFile(at: noRestoreRequest, maxBytes: 32) else { return false }
        guard marker == Data("no-restore".utf8) else { throw DroneWorkerError.invalidArguments }
        try FileManager.default.removeItem(at: noRestoreRequest)
        return true
    }

    func discardSessionCatalogs() throws {
        struct Header: Decodable { let schemaVersion: Int? }
        let execution = state.appendingPathComponent("execution", isDirectory: true)
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(state),
              try DroneFileSystem.verifyPrivateDirectoryIfPresent(execution) else { return }
        let terminals = execution.appendingPathComponent("terminals", isDirectory: true)
        var files = [execution.appendingPathComponent("agent-sessions.json"), execution.appendingPathComponent("resume-records.json")]
        if try DroneFileSystem.verifyPrivateDirectoryIfPresent(terminals) { files.append(terminals.appendingPathComponent("terminals.json")) }
        var disposable: [URL] = []
        for file in files {
            guard let bytes = try DroneFileSystem.readPrivateRegularFile(at: file, maxBytes: 64 * 1024 * 1024) else { continue }
            if let header = try? JSONDecoder().decode(Header.self, from: bytes), let version = header.schemaVersion, version > 1 {
                throw DroneWorkerError.unsupportedControlVersion
            }
            disposable.append(file)
        }
        for file in disposable { try FileManager.default.removeItem(at: file) }
    }
}

extension DronePaths {
    func defaultActivatedPort() -> UInt16 {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        if let installed = NSDictionary(contentsOf: launchAgent),
           let sockets = installed["Sockets"] as? [String: [String: Any]],
           let value = sockets["DroneLAN"]?["SockServiceName"] as? String, let port = UInt16(value) { return port }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return 0 }
        defer { _ = close(fd) }
        let port: UInt16 = 9443
        var address = sockaddr_in()
        #if !os(Linux)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        let available = withUnsafePointer(to: &address) { value in
            value.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        return available ? port : 0
    }
}
