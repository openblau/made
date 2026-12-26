import Darwin
import Foundation
import IOKit
import SystemConfiguration

@_silgen_name("flock")
private func droneSupportFlock(_ fd: Int32, _ operation: Int32) -> Int32

struct DroneMachineIdentity: Equatable, Sendable {
    static let maxDisplayNameBytes = 64
    static let maxHostNameBytes = 64
    static let maxHardwareFieldBytes = 64

    let displayName: String
    let hostName: String
    let hardwareModel: String
    let processor: String

    static func current(configuredName: String? = nil) -> DroneMachineIdentity {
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
}

struct DronePaths: Sendable {
    static let productionLabel = "app.blau.drone"

    let root: URL
    let configuration: URL
    let state: URL
    let identity: URL
    let pairings: URL
    let runtime: URL
    let logs: URL
    let releases: URL
    let current: URL
    let launchAgent: URL
    let label: String
    let usesTestOverrides: Bool
    let logLimit: Int
    var workspace: URL?
    var permissionsPolicy: String?
    var listenPort: UInt16?
    var displayName: String?

    init(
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
        self.label = label
        usesTestOverrides = overriddenRoot != nil
        let requestedLogLimit = environment["BLAU_DRONE_LOG_LIMIT"].flatMap(Int.init)
        logLimit = requestedLogLimit.map { min(DroneLog.maximumLimit, max(1_024, $0)) }
            ?? DroneLog.maximumLimit
    }

    var controlSocket: URL {
        runtime.appendingPathComponent("control.sock")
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
    var secretReferencesIndex: URL {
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

    func prepareWorkerDirectories() throws {
        for directory in [
            root, configuration, state, identity, pairings, runtime, logs,
            workspacesRoot, harvestStagingDirectory,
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

    func validateSocketPath() throws {
        guard controlSocket.path.utf8.count < 104 else { throw DroneWorkerError.unsafeFile }
    }

    func permissionsAreValid() -> Bool {
        let privateDirectories = [root, configuration, state, identity, pairings, runtime, logs, releases]
        let optionalPrivateDirectories = [workspacesRoot, harvestStagingDirectory]
        guard privateDirectories.allSatisfy({ DroneFileSystem.hasMode($0, mode: 0o700) }),
              optionalPrivateDirectories.allSatisfy({
                  !FileManager.default.fileExists(atPath: $0.path)
                      || DroneFileSystem.hasMode($0, mode: 0o700)
              }),
              DroneFileSystem.hasMode(launchAgent, mode: 0o644),
              DroneFileSystem.hasMode(installedCLI, mode: 0o755),
              DroneFileSystem.hasMode(installedDaemon, mode: 0o755)
        else { return false }
        return true
    }
}

enum DroneFileSystem {
    static func ensurePrivateDirectory(_ url: URL) throws {
        try ensureDirectory(url, mode: 0o700, privateDirectory: true)
    }

    static func ensureDirectory(_ url: URL, mode: mode_t, privateDirectory: Bool) throws {
        let path = url.path
        let existingFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if existingFD >= 0 {
            defer { _ = Darwin.close(existingFD) }
            var info = stat()
            guard Darwin.fstat(existingFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  !privateDirectory || info.st_mode & 0o077 == 0
            else { throw DroneWorkerError.unsafeFile }
            if privateDirectory, info.st_mode & 0o7777 != mode {
                guard Darwin.fchmod(existingFD, mode) == 0 else { throw DroneWorkerError.unsafeFile }
            }
            return
        }
        guard errno == ENOENT else { throw DroneWorkerError.unsafeFile }
        try createDirectoryHierarchy(url, leafMode: mode, privateDirectory: privateDirectory)
        let createdFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard createdFD >= 0 else { throw DroneWorkerError.unsafeFile }
        defer { _ = Darwin.close(createdFD) }
        var createdInfo = stat()
        guard Darwin.fstat(createdFD, &createdInfo) == 0,
              (createdInfo.st_mode & S_IFMT) == S_IFDIR,
              createdInfo.st_uid == getuid()
        else { throw DroneWorkerError.unsafeFile }
        if (createdInfo.st_mode & 0o7777) != mode {
            guard Darwin.fchmod(createdFD, mode) == 0,
                  Darwin.fstat(createdFD, &createdInfo) == 0
            else { throw DroneWorkerError.unsafeFile }
        }
        if privateDirectory {
            guard createdInfo.st_mode & 0o077 == 0 else { throw DroneWorkerError.unsafeFile }
        }
    }

    private static func createDirectoryHierarchy(
        _ url: URL,
        leafMode: mode_t,
        privateDirectory: Bool
    ) throws {
        let standardized = url.standardizedFileURL
        var missing: [URL] = []
        var cursor = standardized
        while cursor.path != "/", !cursor.path.isEmpty {
            var info = stat()
            if Darwin.lstat(cursor.path, &info) == 0 {
                break
            }
            guard errno == ENOENT else { throw DroneWorkerError.unsafeFile }
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        for (offset, dir) in missing.reversed().enumerated() {
            let isLeaf = offset == missing.count - 1
            let dirMode: mode_t = (isLeaf || privateDirectory) ? leafMode : 0o755
            if Darwin.mkdir(dir.path, dirMode) != 0, errno != EEXIST {
                throw DroneWorkerError.unsafeFile
            }
        }
    }

    static func verifyPrivateDirectoryIfPresent(_ url: URL) throws -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return false }
            throw DroneWorkerError.unsafeFile
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw DroneWorkerError.unsafeFile }
        return true
    }

    static func readPrivateRegularFile(
        at url: URL,
        maxBytes: Int,
        requirePrivateMode: Bool = true
    ) throws -> Data? {
        guard maxBytes >= 0 else { throw DroneWorkerError.unsafeFile }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw DroneWorkerError.unsafeFile
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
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
                return Darwin.read(fd, base, readSize)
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

    static func withFileLock<T>(
        at lockURL: URL,
        exclusive: Bool = true,
        body: () throws -> T
    ) throws -> T {
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DroneWorkerError.unsafeFile }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              Darwin.fchmod(fd, 0o600) == 0
        else { throw DroneWorkerError.unsafeFile }
        let operation = exclusive ? LOCK_EX : LOCK_SH
        while droneSupportFlock(fd, operation) != 0 {
            if errno == EINTR { continue }
            throw DroneWorkerError.operationFailed
        }
        defer { _ = droneSupportFlock(fd, LOCK_UN) }
        return try body()
    }

    static func setMode(_ mode: mode_t, for url: URL) throws {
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

    static func writeAtomically(_ data: Data, to url: URL, mode: mode_t) throws {
        let parentDir = url.deletingLastPathComponent()
        let temporary = parentDir
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let initialMode: mode_t = (mode & 0o077) == 0 ? 0o600 : (mode & 0o777)
        var fd = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            initialMode
        )
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        do {
            guard Darwin.fchmod(fd, mode) == 0 else { throw DroneWorkerError.unsafeFile }
            if !data.isEmpty {
                try data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { throw DroneWorkerError.operationFailed }
                    var written = 0
                    while written < data.count {
                        let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw DroneWorkerError.operationFailed }
                        written += count
                    }
                }
            }
            guard Darwin.fsync(fd) == 0 else { throw DroneWorkerError.operationFailed }
            let closed = Darwin.close(fd)
            fd = -1
            guard closed == 0, Darwin.rename(temporary.path, url.path) == 0 else {
                throw DroneWorkerError.operationFailed
            }
            let dirFD = Darwin.open(parentDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirFD >= 0 {
                defer { _ = Darwin.close(dirFD) }
                _ = Darwin.fsync(dirFD)
            }
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(temporary.path)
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
