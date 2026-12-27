#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if os(Linux)
import Dispatch
import Glibc
#else
import Darwin
#endif
import Foundation

public enum DroneBrewPackageKind: String, Codable, Equatable, Hashable, Sendable {
    case brew
    case cask
}

public struct DroneBootstrapEntry: Codable, Equatable, Hashable, Sendable {
    public let kind: DroneBrewPackageKind
    public let packageName: String
    public let binaryNames: [String]
    public let provider: String

    private enum CodingKeys: String, CodingKey {
        case kind
        case packageName = "package_name"
        case binaryNames = "binary_names"
        case provider
    }

    public init(
        kind: DroneBrewPackageKind,
        packageName: String,
        binaryNames: [String],
        provider: String
    ) {
        self.kind = kind
        self.packageName = packageName
        self.binaryNames = binaryNames
        self.provider = provider
    }

    public var primaryBinary: String {
        binaryNames.first ?? packageName
    }

    public var brewfileDirective: String {
        "\(kind.rawValue) \"\(packageName)\""
    }
}

public enum DroneBootstrapManifest {
    static let maxManifestFileBytes = 64 * 1_024
    static let maxBrewfileBytes = 64 * 1_024
    static let maxCommandOutputBytes = 1 * 1_024 * 1_024
    static let maxDiagnosticOutputBytes = 16 * 1_024
    static let maxVersionStringLength = 128

    #if os(Linux)
    public static let defaultBrewCandidates = [
        "/home/linuxbrew/.linuxbrew/bin/brew",
        "/usr/local/bin/brew",
    ]

    public static var defaultFallbackSearchDirectories: [String] {
        [
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(".local/bin").path,
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/home/linuxbrew/.linuxbrew/bin",
        ]
    }
    #else
    public static let defaultBrewCandidates = [
        "/opt/homebrew/bin/brew",
        "/usr/local/bin/brew",
    ]

    public static let defaultFallbackSearchDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
    ]
    #endif

    public static func linuxFallbackSearchDirectories(home: URL) -> [String] {
        [
            home.appendingPathComponent(".local/bin").path,
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/home/linuxbrew/.linuxbrew/bin",
        ]
    }

    /// Canonical Drone node Brewfile manifest — exact byte-for-byte match to `packaging/drone/Brewfile`.
    public static let entries: [DroneBootstrapEntry] = DroneKnownHarness.allCases.map {
        let item = $0.entry
        return DroneBootstrapEntry(kind: item.cask ? .cask : .brew, packageName: item.package, binaryNames: item.binaries, provider: item.provider)
    }
    static let canonicalBrewfile = (["# Drone node agent harnesses"] + entries.map {
        $0.kind.rawValue + " \"" + $0.packageName + "\" # " + $0.provider
    } + [""]).joined(separator: "\n")
    static let canonicalBrewfileSHA256 = sha256Hex(of: Data(canonicalBrewfile.utf8))

    static var brewPackages: [String] {
        entries.filter { $0.kind == .brew }.map(\.packageName)
    }

    static var caskPackages: [String] {
        entries.filter { $0.kind == .cask }.map(\.packageName)
    }

    static func entry(forPackage packageName: String) -> DroneBootstrapEntry? {
        entries.first { $0.packageName == packageName }
    }

    static func brewfileURL(in paths: DronePaths) -> URL {
        paths.state.appendingPathComponent("Brewfile")
    }

    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var hex = String()
        hex.reserveCapacity(64)
        for byte in digest {
            let high = Self.hexDigits[Int(byte >> 4)]
            let low = Self.hexDigits[Int(byte & 0x0F)]
            hex.append(high)
            hex.append(low)
        }
        return hex
    }

    public static func defaultSearchPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        if let rawPath = environment["PATH"] {
            for component in rawPath.split(separator: ":") {
                let directory = String(component).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !directory.isEmpty, seen.insert(directory).inserted else { continue }
                result.append(directory)
            }
        }
        for directory in defaultFallbackSearchDirectories where seen.insert(directory).inserted {
            result.append(directory)
        }
        return result
    }

    /// Discovers installed agent harness binaries across platform search paths,
    /// returning `[canonicalHarnessName: resolvedBinaryPath]`.
    public static func discoverHarnesses(
        in searchPaths: [String] = defaultSearchPaths()
    ) -> [String: String] {
        var discovered: [String: String] = [:]
        for harness in DroneKnownHarness.allCases {
            for binary in harness.entry.binaries {
                if let path = locateExecutable(binary, in: searchPaths) {
                    discovered[harness.rawValue] = path
                    break
                }
            }
        }
        return discovered
    }

    static func defaultRunnerEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        environment["PATH"] = defaultSearchPaths(environment: base).joined(separator: ":")
        return environment
    }

    /// Locates an executable regular file (following symlinks) named `binary` across `searchPaths`.
    public static func locateExecutable(_ binary: String, in searchPaths: [String]) -> String? {
        guard isSafeBinaryName(binary) else { return nil }
        for directory in searchPaths {
            let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else { continue }
            let candidate = URL(fileURLWithPath: trimmed, isDirectory: true)
                .appendingPathComponent(binary)
                .path
            if isExecutableRegularFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Parses `brew list --versions` / `brew list --cask --versions` output into `packageName -> version`.
    static func parseBrewVersions(
        _ output: String,
        allowedPackages: Set<String>? = nil
    ) -> [String: String] {
        var versions: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2 else { continue }
            let rawName = String(tokens[0])
            let normalizedName = rawName.split(separator: "/").last.map(String.init) ?? rawName
            if let allowedPackages, !allowedPackages.contains(normalizedName) {
                continue
            }
            guard let rawVersion = tokens.last.map(String.init) else { continue }
            let sanitizedVersion = sanitizeVersion(rawVersion)
            guard !sanitizedVersion.isEmpty else { continue }
            versions[normalizedName] = sanitizedVersion
        }
        return versions
    }

    static func isExecutableRegularFile(atPath path: String) -> Bool {
        guard !path.isEmpty, !path.utf8.contains(0) else { return false }
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    static func isSafeBinaryName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1 ... 128).contains(bytes.count),
              !name.contains("/"),
              !name.contains(".."),
              let first = bytes.first,
              first != 45,
              first != 46
        else { return false }
        return bytes.allSatisfy { byte in
            (48 ... 57).contains(byte)
                || (65 ... 90).contains(byte)
                || (97 ... 122).contains(byte)
                || byte == 45
                || byte == 46
                || byte == 95
                || byte == 43
        }
    }

    static func isSafeExecutableSpec(_ executable: String) -> Bool {
        guard !executable.isEmpty,
              executable.utf8.count <= 1_024,
              !executable.utf8.contains(0)
        else { return false }
        if executable.hasPrefix("/") {
            return !executable.split(separator: "/").contains("..")
        }
        return isSafeBinaryName(executable)
    }

    static func boundedDiagnostic(_ text: String, maxBytes: Int = maxDiagnosticOutputBytes) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count > maxBytes else { return trimmed }
        var bytes = Data(trimmed.utf8.prefix(maxBytes))
        while !bytes.isEmpty {
            if let valid = String(data: bytes, encoding: .utf8) {
                return valid
            }
            bytes.removeLast()
        }
        return ""
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")

    private static func sanitizeVersion(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E
        }
        return String(String.UnicodeScalarView(filtered).prefix(maxVersionStringLength))
    }
}

struct DroneBootstrapRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let bootstrappedAt: Date?
    let brewfileSHA256: String
    let installedVersions: [String: String]
    let brewPath: String

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case bootstrappedAt = "bootstrapped_at"
        case brewfileSHA256 = "brewfile_sha256"
        case installedVersions = "installed_versions"
        case brewPath = "brew_path"
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        bootstrappedAt: Date?,
        brewfileSHA256: String,
        installedVersions: [String: String],
        brewPath: String
    ) {
        self.schemaVersion = schemaVersion
        self.bootstrappedAt = bootstrappedAt
        self.brewfileSHA256 = brewfileSHA256
        self.installedVersions = installedVersions
        self.brewPath = brewPath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        guard version == Self.currentSchemaVersion else {
            throw DroneBootstrapError.corruptManifest
        }
        schemaVersion = version
        bootstrappedAt = try container.decodeIfPresent(Date.self, forKey: .bootstrappedAt)
        brewfileSHA256 = try container.decode(String.self, forKey: .brewfileSHA256)
        installedVersions = try container.decode([String: String].self, forKey: .installedVersions)
        brewPath = try container.decode(String.self, forKey: .brewPath)
    }

    var isBootstrapped: Bool {
        bootstrappedAt != nil
    }

    #if !SWIFT_PACKAGE
    func controlBootstrapState(brewfileCheckPassed: Bool) -> DroneControlBootstrapState {
        DroneControlBootstrapState(
            completed: isBootstrapped,
            brewfileCheckPassed: brewfileCheckPassed,
            installedHarnesses: installedVersions,
            updatedAt: bootstrappedAt
        )
    }
    #endif

    static func load(from url: URL) throws -> DroneBootstrapRecord? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw DroneBootstrapError.unsafeManifestFile
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid()
        else { throw DroneBootstrapError.unsafeManifestFile }
        guard info.st_size >= 0,
              info.st_size <= Int64(DroneBootstrapManifest.maxManifestFileBytes)
        else { throw DroneBootstrapError.manifestTooLarge }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DroneBootstrapError.unsafeManifestFile
        }
        guard data.count <= DroneBootstrapManifest.maxManifestFileBytes else {
            throw DroneBootstrapError.manifestTooLarge
        }
        do {
            return try JSONDecoder().decode(DroneBootstrapRecord.self, from: data)
        } catch let error as DroneBootstrapError {
            throw error
        } catch {
            throw DroneBootstrapError.corruptManifest
        }
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= DroneBootstrapManifest.maxManifestFileBytes else {
            throw DroneBootstrapError.manifestTooLarge
        }
        try DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }
}

struct DroneBootstrapCommandResult: Equatable, Sendable {
    let exitCode: Int32
    let standardOutput: String
    let standardError: String

    var succeeded: Bool {
        exitCode == 0
    }

    var combinedOutput: String {
        let parts = [
            standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            standardError.trimmingCharacters(in: .whitespacesAndNewlines),
        ].filter { !$0.isEmpty }
        return DroneBootstrapManifest.boundedDiagnostic(parts.joined(separator: "\n"))
    }

    init(exitCode: Int32, standardOutput: String = "", standardError: String = "") {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

protocol DroneBootstrapCommandRunner: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> DroneBootstrapCommandResult
}

extension DroneBootstrapCommandRunner {
    func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 60
    ) throws -> DroneBootstrapCommandResult {
        try run(executable: executable, arguments: arguments, environment: nil, timeout: timeout)
    }
}

enum DroneBootstrapError: Error, Equatable, Sendable {
    case brewNotFound
    case invalidExecutable(String)
    case invalidTimeout
    case unsafeManifestFile
    case unsafeBrewfile
    case corruptManifest
    case manifestTooLarge
    case commandLaunchFailed(executable: String, message: String)
    case commandTimedOut(executable: String, arguments: [String], timeout: TimeInterval)
    case brewBundleFailed(exitCode: Int32, output: String)
    case versionQueryFailed(command: String, exitCode: Int32, output: String)
}

enum DroneBootstrapErrorFormatter {
    static func describe(_ error: DroneBootstrapError) -> String {
        switch error {
        case .brewNotFound:
            return "Homebrew ('brew') was not found on PATH; install Homebrew or pass --skip-brew-bundle"
        case .invalidExecutable(let executable):
            return "invalid bootstrap executable: \(executable)"
        case .invalidTimeout:
            return "invalid bootstrap timeout configuration"
        case .unsafeManifestFile:
            return "bootstrap manifest failed ownership or file-safety checks"
        case .unsafeBrewfile:
            return "Brewfile failed ownership, size, or file-safety checks"
        case .corruptManifest:
            return "bootstrap manifest is corrupt or has an unsupported schema version"
        case .manifestTooLarge:
            return "bootstrap manifest exceeds maximum allowed size"
        case .commandLaunchFailed(let executable, let message):
            return "failed to launch '\(executable)': \(message)"
        case .commandTimedOut(let executable, _, let timeout):
            return "bootstrap command '\(executable)' timed out after \(Int(timeout))s"
        case .brewBundleFailed(let exitCode, let output):
            if output.isEmpty {
                return "brew bundle failed with exit code \(exitCode)"
            }
            return "brew bundle failed (exit \(exitCode)): \(output)"
        case .versionQueryFailed(let command, let exitCode, let output):
            if output.isEmpty {
                return "'\(command)' failed with exit code \(exitCode)"
            }
            return "'\(command)' failed (exit \(exitCode)): \(output)"
        }
    }
}

enum DroneBootstrapOutcome: Equatable, Sendable {
    case bootstrapped(DroneBootstrapRecord)
    case alreadyBootstrapped(DroneBootstrapRecord)

    var record: DroneBootstrapRecord {
        switch self {
        case .bootstrapped(let record), .alreadyBootstrapped(let record):
            record
        }
    }

    var wasAlreadyBootstrapped: Bool {
        if case .alreadyBootstrapped = self { return true }
        return false
    }
}

struct DroneHarnessBinaryStatus: Codable, Equatable, Hashable, Sendable {
    let name: String
    let binary: String
    let resolvedPath: String?
    let found: Bool

    private enum CodingKeys: String, CodingKey {
        case name
        case binary
        case resolvedPath = "resolved_path"
        case found
    }

    init(name: String, binary: String, resolvedPath: String?) {
        self.name = name
        self.binary = binary
        self.resolvedPath = resolvedPath
        found = resolvedPath != nil
    }
}

struct DroneBootstrapDoctorReport: Codable, Equatable, Sendable {
    let binaries: [DroneHarnessBinaryStatus]
    let brewPath: String?
    let brewBundleCheckPassed: Bool
    let brewBundleCheckExitCode: Int32
    let brewBundleCheckOutput: String
    let bootstrapRecord: DroneBootstrapRecord?

    private enum CodingKeys: String, CodingKey {
        case binaries
        case brewPath = "brew_path"
        case brewBundleCheckPassed = "brew_bundle_check_passed"
        case brewBundleCheckExitCode = "brew_bundle_check_exit_code"
        case brewBundleCheckOutput = "brew_bundle_check_output"
        case bootstrapRecord = "bootstrap_record"
    }

    var allBinariesFound: Bool {
        !binaries.isEmpty && binaries.allSatisfy(\.found)
    }

    var missingBinaries: [DroneHarnessBinaryStatus] {
        binaries.filter { !$0.found }
    }

    /// Pass-fail gate: true ONLY when `brew bundle check` passed AND all expected binaries exist on PATH.
    var passed: Bool {
        brewBundleCheckPassed && allBinariesFound
    }

    #if !SWIFT_PACKAGE
    var controlBootstrapState: DroneControlBootstrapState {
        DroneControlBootstrapState(
            completed: bootstrapRecord?.isBootstrapped ?? false,
            brewfileCheckPassed: brewBundleCheckPassed,
            installedHarnesses: bootstrapRecord?.installedVersions ?? [:],
            updatedAt: bootstrapRecord?.bootstrappedAt
        )
    }
    #endif

    var rendered: String {
        var lines = [
            "brew_bundle_check=\(brewBundleCheckPassed ? "ok" : "failed")",
            "brew_bundle_exit_code=\(brewBundleCheckExitCode)",
        ]
        if let brewPath {
            lines.append("brew_path=\(brewPath)")
        } else {
            lines.append("brew_path=missing")
        }
        lines.append("bootstrapped=\(bootstrapRecord?.isBootstrapped == true ? "true" : "false")")
        for status in binaries {
            if let path = status.resolvedPath {
                lines.append("harness_\(status.name)=ok (\(status.binary): \(path))")
            } else {
                lines.append("harness_\(status.name)=missing (\(status.binary))")
            }
        }
        if !brewBundleCheckPassed, !brewBundleCheckOutput.isEmpty {
            let singleLine = brewBundleCheckOutput
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " | ")
            lines.append("brew_bundle_diagnostic=\(singleLine)")
        }
        lines.append("bootstrap_gate=\(passed ? "ok" : "failed")")
        return lines.joined(separator: "\n")
    }
}

/// Production command runner executing absolute paths directly (e.g. `/opt/homebrew/bin/brew`)
/// or bare command names through `/usr/bin/env -- <executable>`, with bounded stream capture
/// and hard timeout enforcement.
struct DroneSystemBootstrapCommandRunner: DroneBootstrapCommandRunner {
    let maxOutputBytes: Int
    let baseEnvironment: [String: String]

    init(
        maxOutputBytes: Int = DroneBootstrapManifest.maxCommandOutputBytes,
        baseEnvironment: [String: String] = DroneBootstrapManifest.defaultRunnerEnvironment()
    ) {
        self.maxOutputBytes = max(1_024, min(maxOutputBytes, 8 * 1_024 * 1_024))
        self.baseEnvironment = baseEnvironment
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeout: TimeInterval
    ) throws -> DroneBootstrapCommandResult {
        guard DroneBootstrapManifest.isSafeExecutableSpec(executable) else {
            throw DroneBootstrapError.invalidExecutable(executable)
        }
        guard timeout.isFinite, timeout > 0 else {
            throw DroneBootstrapError.invalidTimeout
        }

        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["--", executable] + arguments
        }
        if let environment {
            var merged = baseEnvironment
            for (key, value) in environment {
                merged[key] = value
            }
            process.environment = merged
        } else {
            process.environment = baseEnvironment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exited.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw DroneBootstrapError.commandLaunchFailed(
                executable: executable,
                message: DroneBootstrapManifest.boundedDiagnostic(error.localizedDescription)
            )
        }

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let stdoutBox = BoundedPipeCollector(maxBytes: maxOutputBytes)
        let stderrBox = BoundedPipeCollector(maxBytes: maxOutputBytes)
        let drainGroup = DispatchGroup()
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.drain(from: stdoutHandle)
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.drain(from: stderrHandle)
            drainGroup.leave()
        }

        let waitResult = exited.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            process.terminate()
            let graceResult = exited.wait(timeout: .now() + .milliseconds(200))
            if graceResult == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            process.waitUntilExit()
            _ = drainGroup.wait(timeout: .now() + .seconds(1))
            throw DroneBootstrapError.commandTimedOut(
                executable: executable,
                arguments: arguments,
                timeout: timeout
            )
        }

        process.waitUntilExit()
        _ = drainGroup.wait(timeout: .now() + .seconds(5))

        return DroneBootstrapCommandResult(
            exitCode: process.terminationStatus,
            standardOutput: stdoutBox.utf8String(),
            standardError: stderrBox.utf8String()
        )
    }
}

private final class BoundedPipeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var buffer = Data()

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func drain(from handle: FileHandle) {
        defer { try? handle.close() }
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 8_192)
            } catch {
                break
            }
            guard let chunk, !chunk.isEmpty else { break }
            lock.lock()
            let remaining = maxBytes - buffer.count
            if remaining > 0 {
                buffer.append(chunk.prefix(remaining))
            }
            lock.unlock()
        }
    }

    func utf8String() -> String {
        lock.lock()
        let copy = buffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}

struct DroneBootstrapper: Sendable {
    static let defaultBundleTimeout: TimeInterval = 900
    static let defaultQueryTimeout: TimeInterval = 60
    static let defaultCheckTimeout: TimeInterval = 60

    let paths: DronePaths
    let runner: any DroneBootstrapCommandRunner
    let entries: [DroneBootstrapEntry]
    let brewfileContent: String
    let searchPaths: [String]
    let brewPath: String?
    let bundleTimeout: TimeInterval
    let queryTimeout: TimeInterval
    let checkTimeout: TimeInterval

    init(
        paths: DronePaths = DronePaths(),
        runner: any DroneBootstrapCommandRunner = DroneSystemBootstrapCommandRunner(),
        entries: [DroneBootstrapEntry] = DroneBootstrapManifest.entries,
        brewfileContent: String = DroneBootstrapManifest.canonicalBrewfile,
        searchPaths: [String] = DroneBootstrapManifest.defaultSearchPaths(),
        brewPath: String? = nil,
        bundleTimeout: TimeInterval = Self.defaultBundleTimeout,
        queryTimeout: TimeInterval = Self.defaultQueryTimeout,
        checkTimeout: TimeInterval = Self.defaultCheckTimeout
    ) {
        self.paths = paths
        self.runner = runner
        self.entries = entries
        self.brewfileContent = brewfileContent
        self.searchPaths = searchPaths
        self.brewPath = brewPath
        self.bundleTimeout = bundleTimeout
        self.queryTimeout = queryTimeout
        self.checkTimeout = checkTimeout
    }

    func loadBootstrapRecord() throws -> DroneBootstrapRecord? {
        try DroneBootstrapRecord.load(from: paths.bootstrapManifest)
    }

    func resolveBrewPath(in overrideSearchPaths: [String]? = nil) -> String? {
        if let brewPath {
            return DroneBootstrapManifest.isSafeExecutableSpec(brewPath) ? brewPath : nil
        }
        let pathsToSearch = overrideSearchPaths ?? searchPaths
        return DroneBootstrapManifest.locateExecutable("brew", in: pathsToSearch)
    }

    /// Runs `brew bundle` once on first launch, records installed versions, and persists
    /// `bootstrap-manifest.json`. Once bootstrapped (`bootstrappedAt != nil`), never touches
    /// Homebrew again — OS (`launchd`) owns all subsequent updates.
    func bootstrapOnceIfNeeded(now: Date = Date()) throws -> DroneBootstrapOutcome {
        if let existing = try loadBootstrapRecord(), existing.isBootstrapped, existing.brewfileSHA256 == DroneBootstrapManifest.sha256Hex(of: Data(brewfileContent.utf8)) {
            return .alreadyBootstrapped(existing)
        }

        guard let resolvedBrew = resolveBrewPath() else {
            throw DroneBootstrapError.brewNotFound
        }

        try DroneFileSystem.ensurePrivateDirectory(paths.state)
        let brewfileURL = DroneBootstrapManifest.brewfileURL(in: paths)
        var existingBrewfileInfo = stat()
        if lstat(brewfileURL.path, &existingBrewfileInfo) == 0 {
            guard (existingBrewfileInfo.st_mode & S_IFMT) == S_IFREG,
                  existingBrewfileInfo.st_uid == getuid()
            else { throw DroneBootstrapError.unsafeBrewfile }
        } else if errno != ENOENT {
            throw DroneBootstrapError.unsafeBrewfile
        }
        let brewfileData = Data(brewfileContent.utf8)
        guard brewfileData.count <= DroneBootstrapManifest.maxBrewfileBytes else {
            throw DroneBootstrapError.unsafeBrewfile
        }
        try DroneFileSystem.writeAtomically(brewfileData, to: brewfileURL, mode: 0o600)

        let brewEnvironment = ["HOMEBREW_NO_AUTO_UPDATE": "1"]
        let bundleResult = try runner.run(
            executable: resolvedBrew,
            arguments: ["bundle", "--file", brewfileURL.path, "--no-upgrade"],
            environment: brewEnvironment,
            timeout: bundleTimeout
        )
        guard bundleResult.succeeded else {
            throw DroneBootstrapError.brewBundleFailed(
                exitCode: bundleResult.exitCode,
                output: bundleResult.combinedOutput
            )
        }

        let installedVersions = try queryInstalledVersions(
            brewExecutable: resolvedBrew,
            environment: brewEnvironment
        )

        let record = DroneBootstrapRecord(
            bootstrappedAt: now,
            brewfileSHA256: DroneBootstrapManifest.sha256Hex(of: brewfileData),
            installedVersions: installedVersions,
            brewPath: resolvedBrew
        )
        try record.save(to: paths.bootstrapManifest)
        return .bootstrapped(record)
    }

    /// Verifies each expected harness binary exists on `PATH` and runs `brew bundle check`
    /// as the pass-fail gate. Overall `passed` is `true` ONLY when BOTH succeed.
    func runDoctorChecks(
        searchPaths overrideSearchPaths: [String]? = nil,
        brewfileURL explicitBrewfileURL: URL? = nil
    ) -> DroneBootstrapDoctorReport {
        let effectiveSearchPaths = overrideSearchPaths ?? searchPaths
        let binaryStatuses = entries.flatMap { entry in
            entry.binaryNames.map { binary in
                let resolved = DroneBootstrapManifest.locateExecutable(binary, in: effectiveSearchPaths)
                return DroneHarnessBinaryStatus(
                    name: entry.packageName,
                    binary: binary,
                    resolvedPath: resolved
                )
            }
        }
        let existingRecord = try? loadBootstrapRecord()

        guard let resolvedBrew = resolveBrewPath(in: effectiveSearchPaths) else {
            #if os(Linux)
            return DroneBootstrapDoctorReport(
                binaries: binaryStatuses,
                brewPath: nil,
                brewBundleCheckPassed: true,
                brewBundleCheckExitCode: 0,
                brewBundleCheckOutput: "homebrew optional on linux; harness discovery uses PATH",
                bootstrapRecord: existingRecord
            )
            #else
            return DroneBootstrapDoctorReport(
                binaries: binaryStatuses,
                brewPath: nil,
                brewBundleCheckPassed: false,
                brewBundleCheckExitCode: 127,
                brewBundleCheckOutput: "brew executable not found",
                bootstrapRecord: existingRecord
            )
            #endif
        }

        let checkOutcome = runBrewBundleCheck(
            brewExecutable: resolvedBrew,
            explicitBrewfileURL: explicitBrewfileURL
        )

        return DroneBootstrapDoctorReport(
            binaries: binaryStatuses,
            brewPath: resolvedBrew,
            brewBundleCheckPassed: checkOutcome.passed,
            brewBundleCheckExitCode: checkOutcome.exitCode,
            brewBundleCheckOutput: checkOutcome.output,
            bootstrapRecord: existingRecord
        )
    }

    private func queryInstalledVersions(
        brewExecutable: String,
        environment: [String: String]
    ) throws -> [String: String] {
        var versions: [String: String] = [:]
        let brewNames = Set(entries.filter { $0.kind == .brew }.map(\.packageName))
        let caskNames = Set(entries.filter { $0.kind == .cask }.map(\.packageName))

        if !brewNames.isEmpty {
            let result = try runner.run(
                executable: brewExecutable,
                arguments: ["list", "--versions"],
                environment: environment,
                timeout: queryTimeout
            )
            guard result.succeeded else {
                throw DroneBootstrapError.versionQueryFailed(
                    command: "brew list --versions",
                    exitCode: result.exitCode,
                    output: result.combinedOutput
                )
            }
            for (name, version) in DroneBootstrapManifest.parseBrewVersions(
                result.standardOutput,
                allowedPackages: brewNames
            ) {
                versions[name] = version
            }
        }

        if !caskNames.isEmpty {
            let result = try runner.run(
                executable: brewExecutable,
                arguments: ["list", "--cask", "--versions"],
                environment: environment,
                timeout: queryTimeout
            )
            guard result.succeeded else {
                throw DroneBootstrapError.versionQueryFailed(
                    command: "brew list --cask --versions",
                    exitCode: result.exitCode,
                    output: result.combinedOutput
                )
            }
            for (name, version) in DroneBootstrapManifest.parseBrewVersions(
                result.standardOutput,
                allowedPackages: caskNames
            ) {
                versions[name] = version
            }
        }

        return versions
    }

    private func runBrewBundleCheck(
        brewExecutable: String,
        explicitBrewfileURL: URL?
    ) -> (passed: Bool, exitCode: Int32, output: String) {
        let brewfileToCheck: URL
        var temporaryBrewfile: URL?
        defer {
            if let temporaryBrewfile {
                try? FileManager.default.removeItem(at: temporaryBrewfile)
            }
        }

        if let explicitBrewfileURL {
            guard isSafeReadableRegularFile(explicitBrewfileURL) else {
                return (false, 1, "unsafe or unreadable Brewfile path")
            }
            brewfileToCheck = explicitBrewfileURL
        } else {
            let stateBrewfile = DroneBootstrapManifest.brewfileURL(in: paths)
            var info = stat()
            if lstat(stateBrewfile.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_uid == getuid(),
                      info.st_size >= 0,
                      info.st_size <= Int64(DroneBootstrapManifest.maxBrewfileBytes)
                else {
                    return (false, 1, "unsafe Brewfile in drone state directory")
                }
                brewfileToCheck = stateBrewfile
            } else if errno == ENOENT {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("drone-doctor-Brewfile-\(UUID().uuidString)")
                let data = Data(brewfileContent.utf8)
                guard data.count <= DroneBootstrapManifest.maxBrewfileBytes,
                      stagePrivateTemporaryFile(data, at: tempURL)
                else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return (false, 1, "failed to stage canonical Brewfile for check")
                }
                temporaryBrewfile = tempURL
                brewfileToCheck = tempURL
            } else {
                return (false, 1, "unable to inspect Brewfile in drone state directory")
            }
        }

        do {
            let result = try runner.run(
                executable: brewExecutable,
                arguments: ["bundle", "check", "--file", brewfileToCheck.path],
                environment: ["HOMEBREW_NO_AUTO_UPDATE": "1"],
                timeout: checkTimeout
            )
            return (result.succeeded, result.exitCode, result.combinedOutput)
        } catch let error as DroneBootstrapError {
            switch error {
            case .commandTimedOut:
                return (false, 124, "brew bundle check timed out")
            case .commandLaunchFailed(_, let message):
                return (false, 127, "brew bundle check failed to launch: \(message)")
            default:
                return (false, 1, "brew bundle check failed: \(error)")
            }
        } catch {
            return (
                false,
                1,
                DroneBootstrapManifest.boundedDiagnostic("brew bundle check failed: \(error.localizedDescription)")
            )
        }
    }

    private func isSafeReadableRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size >= 0,
              info.st_size <= Int64(DroneBootstrapManifest.maxBrewfileBytes)
        else { return false }
        return true
    }

    private func stagePrivateTemporaryFile(_ data: Data, at url: URL) -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        guard fchmod(descriptor, 0o600) == 0 else { return false }
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            var written = 0
            while written < data.count {
                let count = write(descriptor, base.advanced(by: written), data.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                written += count
            }
            return true
        }
    }
}

extension DroneBootstrapper {
    func installACPAdapters(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let release = home.appendingPathComponent(DroneACPAdapters.releaseDirectory)
        if DroneACPAdapters.available(in: release).count == DroneACPAdapters.pins.count { return }
        let parent = release.deletingLastPathComponent()
        try DroneFileSystem.ensurePrivateDirectory(home.appendingPathComponent(".pilot"))
        try DroneFileSystem.ensurePrivateDirectory(parent)
        let stage = parent.appendingPathComponent("stage-" + UUID().uuidString)
        try DroneFileSystem.ensurePrivateDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        let env = ["npm_config_ignore_scripts": "true", "npm_config_audit": "false", "npm_config_fund": "false"]
        let npm = DroneBootstrapManifest.locateExecutable("npm", in: searchPaths) ?? "npm"
        var archives: [String] = []
        for pin in DroneACPAdapters.pins {
            let packed = try runner.run(executable: npm, arguments: ["pack", "--ignore-scripts", "--pack-destination", stage.path, pin.registryURL],
                                        environment: env, timeout: bundleTimeout)
            guard packed.succeeded else { throw DroneBootstrapError.brewBundleFailed(exitCode: packed.exitCode, output: "Could not download " + pin.package) }
            let archive = stage.appendingPathComponent(pin.tarball)
            let bytes = try Data(contentsOf: archive, options: .mappedIfSafe)
            guard Data(SHA512.hash(data: bytes)).base64EncodedString() == pin.sha512 else { throw DroneWorkerError.invalidInstallation }
            archives.append(archive.path)
        }
        let installed = try runner.run(executable: npm, arguments: ["install", "--ignore-scripts", "--prefix", stage.path] + archives,
                                       environment: env, timeout: bundleTimeout)
        guard installed.succeeded, DroneACPAdapters.available(in: stage).count == DroneACPAdapters.pins.count else {
            throw DroneWorkerError.invalidInstallation
        }
        do { try FileManager.default.moveItem(at: stage, to: release) } catch {
            guard DroneACPAdapters.available(in: release).count == DroneACPAdapters.pins.count else { throw error }
        }
    }
}
