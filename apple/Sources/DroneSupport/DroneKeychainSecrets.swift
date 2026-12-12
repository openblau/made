import Darwin
import Foundation

enum DroneKeychainSecretLimits {
    static let defaultService = DroneSecretReferenceMetadata.defaultKeychainService
    static let defaultCommandTimeout: TimeInterval = 15
    static let maxSecretNameBytes = 128
    static let maxServiceNameBytes = 128
    static let maxSecretValueBytes = 64 * 1_024
    static let maxBinaryPathBytes = 1_024
    static let maxEnvironmentNameBytes = 64
    static let maxEnvironmentReferences = 16
    static let maxTrackedSecrets = 256
    static let maxIndexFileBytes = 256 * 1_024
    static let maxCommandOutputBytes = 128 * 1_024
}

enum DroneKeychainSecretError: Error, Equatable, Sendable, LocalizedError {
    case invalidSecretName
    case invalidServiceName
    case invalidSecretValue
    case invalidBinaryPath
    case invalidKeychainPath
    case invalidEnvironmentVariableName
    case tooManyEnvironmentReferences(count: Int, maximum: Int)
    case keychainLocked
    case secretNotFound(name: String)
    case roundTripVerificationFailed(name: String)
    case commandLaunchFailed
    case commandTimedOut
    case commandOutputTooLarge
    case keychainOperationFailed(operation: String, exitCode: Int32, detail: String?)
    case indexStorageFailed
    case unsafeIndexFile

    var errorDescription: String? {
        switch self {
        case .invalidSecretName:
            "Secret name must be 1-128 ASCII characters starting with a letter or digit using only [A-Za-z0-9._-] without '..'."
        case .invalidServiceName:
            "Keychain service namespace must be 1-128 ASCII characters starting with a letter or digit using only [A-Za-z0-9._-] without '..'."
        case .invalidSecretValue:
            "Secret value must be non-empty, contain no NUL bytes, and stay within the maximum size limit."
        case .invalidBinaryPath:
            "ACL binary path must be a valid absolute path without traversal segments or control characters."
        case .invalidKeychainPath:
            "Keychain path must be a valid absolute path without traversal segments or control characters."
        case .invalidEnvironmentVariableName:
            "Environment variable name is invalid or reserved and cannot receive a Keychain secret."
        case .tooManyEnvironmentReferences(let count, let maximum):
            "Requested \(count) secret environment references, exceeding the maximum of \(maximum)."
        case .keychainLocked:
            "Login Keychain is locked (errSecInteractionNotAllowed). On a headless Mac Mini, enable auto-login or unlock the login Keychain before running droned."
        case .secretNotFound(let name):
            "Keychain secret reference '\(name)' was not found."
        case .roundTripVerificationFailed(let name):
            "Round-trip Keychain verification failed for secret reference '\(name)'."
        case .commandLaunchFailed:
            "Failed to execute /usr/bin/security."
        case .commandTimedOut:
            "Timed out waiting for /usr/bin/security."
        case .commandOutputTooLarge:
            "Keychain command output exceeded the maximum allowed size."
        case .keychainOperationFailed(let operation, let exitCode, let detail):
            if let detail {
                "Keychain \(operation) failed with exit code \(exitCode): \(detail)."
            } else {
                "Keychain \(operation) failed with exit code \(exitCode)."
            }
        case .indexStorageFailed:
            "Failed to read or persist the secret reference index."
        case .unsafeIndexFile:
            "Secret reference index file failed ownership, permission, symlink, or size checks."
        }
    }
}

/// Captures raw subprocess output from `/usr/bin/security`.
/// Redacts stdout/stderr from string formatting and reflection so read secrets are never logged.
struct DroneKeychainCommandOutput:
    Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let exitCode: Int32
    let standardOutput: Data
    let standardError: Data

    init(
        exitCode: Int32,
        standardOutput: Data = Data(),
        standardError: Data = Data()
    ) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    var description: String {
        "DroneKeychainCommandOutput(exitCode: \(exitCode), stdoutBytes: \(standardOutput.count), stderrBytes: \(standardError.count))"
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: [
            "exitCode": exitCode,
            "stdoutBytes": standardOutput.count,
            "stderrBytes": standardError.count,
        ])
    }
}

protocol DroneKeychainCommandRunner: Sendable {
    func run(arguments: [String], timeout: TimeInterval) throws -> DroneKeychainCommandOutput
}

extension DroneKeychainCommandRunner {
    func run(arguments: [String]) throws -> DroneKeychainCommandOutput {
        try run(arguments: arguments, timeout: DroneKeychainSecretLimits.defaultCommandTimeout)
    }
}

/// Production command runner invoking `/usr/bin/security` directly via `Foundation.Process`
/// (never via a shell) with bounded pipe draining and strict timeout enforcement.
struct DefaultSecurityToolRunner: DroneKeychainCommandRunner {
    static let securityToolURL = URL(fileURLWithPath: "/usr/bin/security")

    let executableURL: URL
    let maxOutputBytes: Int

    init(
        executableURL: URL = Self.securityToolURL,
        maxOutputBytes: Int = DroneKeychainSecretLimits.maxCommandOutputBytes
    ) {
        self.executableURL = executableURL
        self.maxOutputBytes = max(1, min(maxOutputBytes, DroneKeychainSecretLimits.maxCommandOutputBytes))
    }

    func run(arguments: [String], timeout: TimeInterval) throws -> DroneKeychainCommandOutput {
        guard timeout.isFinite, timeout > 0 else {
            throw DroneKeychainSecretError.commandTimedOut
        }
        guard !arguments.contains(where: { $0.utf8.contains(0) }) else {
            throw DroneKeychainSecretError.commandLaunchFailed
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw DroneKeychainSecretError.commandLaunchFailed
        }

        // Close parent copies of write ends so EOF arrives immediately when the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading
        defer {
            try? outHandle.close()
            try? errHandle.close()
        }

        var drainState = PipeDrainState(
            outFD: outHandle.fileDescriptor,
            errFD: errHandle.fileDescriptor,
            maxOutputBytes: maxOutputBytes
        )
        Self.setNonBlocking(drainState.outFD)
        Self.setNonBlocking(drainState.errFD)

        let deadline = ContinuousClock.now + .seconds(timeout)
        var chunk = [UInt8](repeating: 0, count: 4_096)
        defer {
            for index in chunk.indices {
                chunk[index] = 0
            }
        }

        while drainState.hasOpenStream || process.isRunning {
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero {
                Self.terminateProcess(process)
                throw DroneKeychainSecretError.commandTimedOut
            }
            if drainState.hasOpenStream {
                let sliceMs = min(Self.pollTimeoutMilliseconds(remaining), 50)
                try drainState.pollAndDrain(timeoutMs: sliceMs, chunk: &chunk, process: process)
            } else {
                usleep(5_000)
            }
        }

        process.waitUntilExit()
        let exitCode: Int32 = switch process.terminationReason {
        case .exit:
            process.terminationStatus
        case .uncaughtSignal:
            128 + process.terminationStatus
        @unknown default:
            process.terminationStatus
        }
        return DroneKeychainCommandOutput(
            exitCode: exitCode,
            standardOutput: drainState.stdoutData,
            standardError: drainState.stderrData
        )
    }

    private struct PipeDrainState {
        let outFD: Int32
        let errFD: Int32
        let maxOutputBytes: Int
        var outOpen = true
        var errOpen = true
        var stdoutData = Data()
        var stderrData = Data()

        var hasOpenStream: Bool {
            outOpen || errOpen
        }

        mutating func pollAndDrain(
            timeoutMs: Int32,
            chunk: inout [UInt8],
            process: Process
        ) throws {
            var descriptors: [pollfd] = []
            var outIndex: Int?
            var errIndex: Int?
            if outOpen {
                outIndex = descriptors.count
                descriptors.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0))
            }
            if errOpen {
                errIndex = descriptors.count
                descriptors.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0))
            }
            guard !descriptors.isEmpty else { return }

            let ready = descriptors.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), timeoutMs)
            }
            if ready < 0 {
                if errno == EINTR { return }
                outOpen = false
                errOpen = false
                return
            }
            if ready == 0 { return }

            if let idx = outIndex {
                let revents = descriptors[idx].revents
                if (revents & Int16(POLLNVAL)) != 0 {
                    outOpen = false
                } else if (revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                    outOpen = try DefaultSecurityToolRunner.drainDescriptor(
                        outFD,
                        into: &stdoutData,
                        maxBytes: maxOutputBytes,
                        chunk: &chunk,
                        process: process
                    )
                }
            }

            if let idx = errIndex {
                let revents = descriptors[idx].revents
                if (revents & Int16(POLLNVAL)) != 0 {
                    errOpen = false
                } else if (revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                    errOpen = try DefaultSecurityToolRunner.drainDescriptor(
                        errFD,
                        into: &stderrData,
                        maxBytes: maxOutputBytes,
                        chunk: &chunk,
                        process: process
                    )
                }
            }
        }
    }

    private static func setNonBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func pollTimeoutMilliseconds(_ remaining: Duration) -> Int32 {
        let components = remaining.components
        let milliseconds = Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
        return max(1, Int32(clamping: Int64(ceil(milliseconds))))
    }

    private static func drainDescriptor(
        _ descriptor: Int32,
        into buffer: inout Data,
        maxBytes: Int,
        chunk: inout [UInt8],
        process: Process
    ) throws -> Bool {
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if bytesRead > 0 {
                if buffer.count + bytesRead > maxBytes {
                    terminateProcess(process)
                    throw DroneKeychainSecretError.commandOutputTooLarge
                }
                buffer.append(contentsOf: chunk.prefix(bytesRead))
            } else if bytesRead == 0 {
                return false
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return true }
                return false
            }
        }
    }

    private static func terminateProcess(_ process: Process) {
        if process.isRunning {
            process.terminate()
            let graceDeadline = ContinuousClock.now + .milliseconds(100)
            while process.isRunning && ContinuousClock.now < graceDeadline {
                usleep(10_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
    }
}

/// Metadata returned after adding or verifying a Keychain-backed secret.
/// Never carries or serializes plaintext secret values.
struct DroneSecretVerificationResult: Codable, Equatable, Hashable, Sendable {
    let name: String
    let verified: Bool
    let keychainService: String
    let aclBinaryPath: String

    private enum CodingKeys: String, CodingKey {
        case name
        case verified
        case keychainService = "keychain_service"
        case aclBinaryPath = "acl_binary_path"
    }

    init(
        name: String,
        verified: Bool,
        keychainService: String,
        aclBinaryPath: String
    ) {
        self.name = name
        self.verified = verified
        self.keychainService = keychainService
        self.aclBinaryPath = aclBinaryPath
    }
}

/// In-memory resolved secret environment bindings and plaintext values for the output scrubber.
/// Intentionally non-Codable and fully redacted across string formatting and reflection.
struct DroneResolvedSecrets:
    Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let empty = DroneResolvedSecrets(environment: [:], secretValues: [])

    let environment: [String: String]
    let secretValues: [String]

    init(environment: [String: String], secretValues: [String]) {
        self.environment = environment
        self.secretValues = secretValues
    }

    var isEmpty: Bool {
        environment.isEmpty
    }

    var description: String {
        "<redacted>"
    }

    var debugDescription: String {
        "<redacted>"
    }

    var customMirror: Mirror {
        Mirror(self, children: EmptyCollection())
    }

    /// Merges resolved secret environment variables into a child process environment dictionary in memory.
    func merged(into baseEnvironment: [String: String]) -> [String: String] {
        guard !environment.isEmpty else { return baseEnvironment }
        var combined = baseEnvironment
        for (name, value) in environment {
            combined[name] = value
        }
        return combined
    }
}

enum DroneKeychainSecretValidation {
    /// Mirrors `DroneAuthorization.allowedEnvironmentNames` so `DroneSupport` validates identically
    /// even when compiled without `Sources/Shared` (in `DroneCLI` and `DroneTests`).
    static let allowedStandardEnvironmentNames: Set<String> = [
        "HOME", "LANG", "LC_ALL", "PATH", "TERM", "COLORTERM", "TMPDIR",
    ]

    /// Mirrors `DroneAuthorization.forbiddenSecretEnvironmentNames`.
    static let forbiddenSecretEnvironmentNames: Set<String> = [
        "PATH", "HOME", "SHELL", "USER", "LOGNAME", "TMPDIR", "IFS", "ENV",
        "BASH_ENV", "ZDOTDIR", "CDPATH", "GIT_SSH", "GIT_SSH_COMMAND",
        "GIT_ASKPASS", "SSH_ASKPASS", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
        "NODE_OPTIONS", "PYTHONSTARTUP", "PYTHONPATH", "RUBYOPT", "PERL5OPT",
    ]

    static func isValidSecretName(_ name: String) -> Bool {
        DroneSecretReferenceMetadata.isValidName(name)
    }

    static func isValidServiceName(_ service: String) -> Bool {
        let bytes = Array(service.utf8)
        guard (1 ... DroneKeychainSecretLimits.maxServiceNameBytes).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !service.contains("..")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    static func isValidSecretValue(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty,
              bytes.count <= DroneKeychainSecretLimits.maxSecretValueBytes,
              !bytes.contains(0),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return true
    }

    static func isValidAbsolutePath(_ path: String) -> Bool {
        let bytes = path.utf8
        guard path.hasPrefix("/"),
              bytes.count > 1,
              bytes.count <= DroneKeychainSecretLimits.maxBinaryPathBytes,
              !bytes.contains(0),
              !bytes.contains(10),
              !bytes.contains(13),
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains("..") && !components.contains(".")
    }

    static func isValidEnvironmentVariableName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1 ... DroneKeychainSecretLimits.maxEnvironmentNameBytes).contains(bytes.count),
              let first = bytes.first,
              (65 ... 90).contains(first) || first == 95
        else { return false }
        guard bytes.allSatisfy({
            (65 ... 90).contains($0) || (48 ... 57).contains($0) || $0 == 95
        }) else { return false }
        guard !allowedStandardEnvironmentNames.contains(name),
              !forbiddenSecretEnvironmentNames.contains(name),
              !name.hasPrefix("DYLD_"),
              !name.hasPrefix("LD_"),
              !name.hasPrefix("BASH_FUNC_")
        else { return false }
        return true
    }

    static func validateSecretName(_ name: String) throws {
        guard isValidSecretName(name) else {
            throw DroneKeychainSecretError.invalidSecretName
        }
    }

    static func validateServiceName(_ service: String) throws {
        guard isValidServiceName(service) else {
            throw DroneKeychainSecretError.invalidServiceName
        }
    }

    static func validateSecretValue(_ value: String) throws {
        guard isValidSecretValue(value) else {
            throw DroneKeychainSecretError.invalidSecretValue
        }
    }

    static func validateBinaryPath(_ path: String) throws {
        guard isValidAbsolutePath(path) else {
            throw DroneKeychainSecretError.invalidBinaryPath
        }
    }

    static func validateKeychainPath(_ path: String) throws {
        guard isValidAbsolutePath(path) else {
            throw DroneKeychainSecretError.invalidKeychainPath
        }
    }

    static func validateEnvironmentVariableName(_ name: String) throws {
        guard isValidEnvironmentVariableName(name) else {
            throw DroneKeychainSecretError.invalidEnvironmentVariableName
        }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

/// Keychain-backed secret store for Drone agent harness credentials.
/// Stores plaintext values exclusively in the macOS login Keychain with a binary-scoped `-T` ACL,
/// tracks only secret reference names in `secret-refs.json` (`0o600`), and resolves secrets strictly in memory.
final class DroneKeychainSecretStore: Sendable {
    static let defaultService = DroneKeychainSecretLimits.defaultService

    let service: String
    let indexFileURL: URL
    let defaultDronedBinaryPath: String
    let keychainPath: String?
    let commandTimeout: TimeInterval

    private let runner: any DroneKeychainCommandRunner
    private let indexLock = NSLock()

    init(
        indexFileURL: URL,
        service: String = DroneKeychainSecretStore.defaultService,
        defaultDronedBinaryPath: String = DronePaths().installedDaemon.path,
        keychainPath: String? = nil,
        commandTimeout: TimeInterval = DroneKeychainSecretLimits.defaultCommandTimeout,
        runner: any DroneKeychainCommandRunner = DefaultSecurityToolRunner()
    ) {
        self.indexFileURL = indexFileURL
        self.service = service
        self.defaultDronedBinaryPath = defaultDronedBinaryPath
        self.keychainPath = keychainPath
        self.commandTimeout = commandTimeout
        self.runner = runner
    }

    convenience init(
        paths: DronePaths,
        service: String = DroneKeychainSecretStore.defaultService,
        keychainPath: String? = nil,
        commandTimeout: TimeInterval = DroneKeychainSecretLimits.defaultCommandTimeout,
        runner: any DroneKeychainCommandRunner = DefaultSecurityToolRunner()
    ) {
        self.init(
            indexFileURL: paths.secretReferencesIndex,
            service: service,
            defaultDronedBinaryPath: paths.installedDaemon.path,
            keychainPath: keychainPath,
            commandTimeout: commandTimeout,
            runner: runner
        )
    }

    /// Stores or updates a secret in the login Keychain with an ACL restricting silent access to `dronedBinaryPath`,
    /// optionally verifies round-trip read-back, and records only the reference name in `secret-refs.json` (`0o600`).
    @discardableResult
    func addSecret(
        name: String,
        value: String,
        dronedBinaryPath: String? = nil,
        verifyRoundTrip: Bool = true
    ) throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        try DroneKeychainSecretValidation.validateSecretValue(value)

        let resolvedBinaryPath = dronedBinaryPath ?? defaultDronedBinaryPath
        try DroneKeychainSecretValidation.validateBinaryPath(resolvedBinaryPath)

        var arguments = [
            "add-generic-password",
            "-U",
            "-s", service,
            "-a", name,
            "-w", value,
            "-T", resolvedBinaryPath,
        ]
        if let keychainPath {
            arguments.append(keychainPath)
        }

        let output = try runner.run(arguments: arguments, timeout: commandTimeout)
        if output.exitCode != 0 {
            if Self.isKeychainLocked(exitCode: output.exitCode, standardError: output.standardError) {
                throw DroneKeychainSecretError.keychainLocked
            }
            throw DroneKeychainSecretError.keychainOperationFailed(
                operation: "add-generic-password",
                exitCode: output.exitCode,
                detail: Self.safeErrorDetail(for: output.exitCode)
            )
        }

        if verifyRoundTrip {
            let readBack = try readSecret(name: name)
            guard Self.constantTimeEquals(readBack, value) else {
                throw DroneKeychainSecretError.roundTripVerificationFailed(name: name)
            }
        }

        let now = Date()
        try upsertReference(name: name, verifiedAt: verifyRoundTrip ? now : nil, now: now)

        return DroneSecretVerificationResult(
            name: name,
            verified: verifyRoundTrip,
            keychainService: service,
            aclBinaryPath: resolvedBinaryPath
        )
    }

    /// Reads a secret directly from the macOS login Keychain into memory.
    /// Never persists or logs the returned value.
    func readSecret(name: String) throws -> String {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)

        var arguments = [
            "find-generic-password",
            "-s", service,
            "-a", name,
            "-w",
        ]
        if let keychainPath {
            arguments.append(keychainPath)
        }

        let output = try runner.run(arguments: arguments, timeout: commandTimeout)
        if output.exitCode != 0 {
            if Self.isKeychainLocked(exitCode: output.exitCode, standardError: output.standardError) {
                throw DroneKeychainSecretError.keychainLocked
            }
            if Self.isItemNotFound(exitCode: output.exitCode, standardError: output.standardError) {
                throw DroneKeychainSecretError.secretNotFound(name: name)
            }
            throw DroneKeychainSecretError.keychainOperationFailed(
                operation: "find-generic-password",
                exitCode: output.exitCode,
                detail: Self.safeErrorDetail(for: output.exitCode)
            )
        }

        var rawBytes = output.standardOutput
        if rawBytes.count >= 2,
           rawBytes[rawBytes.index(rawBytes.endIndex, offsetBy: -2)] == 0x0D,
           rawBytes[rawBytes.index(before: rawBytes.endIndex)] == 0x0A {
            rawBytes.removeLast(2)
        } else if rawBytes.last == 0x0A {
            rawBytes.removeLast()
        }
        guard let secret = String(data: rawBytes, encoding: .utf8) else {
            throw DroneKeychainSecretError.keychainOperationFailed(
                operation: "find-generic-password",
                exitCode: output.exitCode,
                detail: "non-utf8 secret payload"
            )
        }
        try DroneKeychainSecretValidation.validateSecretValue(secret)
        return secret
    }

    /// Deletes a secret from Keychain (idempotent when already absent) and removes its reference from `secret-refs.json`.
    func deleteSecret(name: String) throws {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)

        var arguments = [
            "delete-generic-password",
            "-s", service,
            "-a", name,
        ]
        if let keychainPath {
            arguments.append(keychainPath)
        }

        let output = try runner.run(arguments: arguments, timeout: commandTimeout)
        if output.exitCode != 0 {
            if Self.isKeychainLocked(exitCode: output.exitCode, standardError: output.standardError) {
                throw DroneKeychainSecretError.keychainLocked
            }
            if !Self.isItemNotFound(exitCode: output.exitCode, standardError: output.standardError) {
                throw DroneKeychainSecretError.keychainOperationFailed(
                    operation: "delete-generic-password",
                    exitCode: output.exitCode,
                    detail: Self.safeErrorDetail(for: output.exitCode)
                )
            }
        }

        try removeReference(name: name)
    }

    /// Deletes every tracked secret reference from Keychain and clears `secret-refs.json`.
    /// Idempotent when one or more entries are already absent from Keychain.
    @discardableResult
    func revokeAllSecrets() throws -> [String] {
        try validateStoreConfiguration()
        let trackedNames = try listSecretReferences()
        guard !trackedNames.isEmpty else { return [] }

        var deletedNames: [String] = []
        var firstError: (any Error)?

        for name in trackedNames {
            do {
                try deleteSecret(name: name)
                deletedNames.append(name)
            } catch DroneKeychainSecretError.keychainLocked {
                throw DroneKeychainSecretError.keychainLocked
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }

        if let firstError {
            throw firstError
        }
        return deletedNames
    }

    /// Returns only tracked secret reference names from `secret-refs.json`, never values.
    func listSecretReferences() throws -> [String] {
        try listSecretReferenceMetadata().map(\.name)
    }

    /// Returns tracked secret reference metadata (names, service, timestamps only; never values).
    func listSecretReferenceMetadata() throws -> [DroneSecretReferenceMetadata] {
        try indexLock.withLock {
            try loadIndexLocked().references
        }
    }

    /// Records a secret reference name in `secret-refs.json` without storing any secret value.
    @discardableResult
    func registerSecretReference(
        name: String,
        verified: Bool = false
    ) throws -> DroneSecretReferenceMetadata {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        let now = Date()
        return try upsertReference(name: name, verifiedAt: verified ? now : nil, now: now)
    }

    /// Verifies that a single secret reference can be read back from Keychain without exposing its value.
    func verifySecret(name: String) throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        _ = try readSecret(name: name)
        try markVerifiedIfTracked(name: name, verifiedAt: Date())
        return DroneSecretVerificationResult(
            name: name,
            verified: true,
            keychainService: service,
            aclBinaryPath: defaultDronedBinaryPath
        )
    }

    /// Verifies all tracked secret references in `secret-refs.json`.
    /// Rethrows `.keychainLocked` immediately; reports missing Keychain items with `verified: false`.
    func verifyAllSecrets() throws -> [DroneSecretVerificationResult] {
        try validateStoreConfiguration()
        let names = try listSecretReferences()
        var results: [DroneSecretVerificationResult] = []
        results.reserveCapacity(names.count)

        for name in names {
            do {
                results.append(try verifySecret(name: name))
            } catch DroneKeychainSecretError.secretNotFound {
                try markVerifiedIfTracked(name: name, verifiedAt: nil)
                results.append(DroneSecretVerificationResult(
                    name: name,
                    verified: false,
                    keychainService: service,
                    aclBinaryPath: defaultDronedBinaryPath
                ))
            }
        }
        return results
    }

    /// Resolves `[envVarName: secretRefName]` into in-memory child process environment bindings and
    /// deduplicated plaintext values for the output scrubber. Never writes resolved values to disk.
    func resolveEnvironment(references: [String: String]) throws -> DroneResolvedSecrets {
        guard !references.isEmpty else { return .empty }
        try validateStoreConfiguration()
        guard references.count <= DroneKeychainSecretLimits.maxEnvironmentReferences else {
            throw DroneKeychainSecretError.tooManyEnvironmentReferences(
                count: references.count,
                maximum: DroneKeychainSecretLimits.maxEnvironmentReferences
            )
        }

        let sortedEnvNames = references.keys.sorted()
        for envName in sortedEnvNames {
            try DroneKeychainSecretValidation.validateEnvironmentVariableName(envName)
            guard let secretRef = references[envName] else { continue }
            try DroneKeychainSecretValidation.validateSecretName(secretRef)
        }

        var readCache: [String: String] = [:]
        var resolvedEnvironment: [String: String] = [:]
        resolvedEnvironment.reserveCapacity(sortedEnvNames.count)
        var secretValues: [String] = []
        var seenValues: Set<String> = []

        for envName in sortedEnvNames {
            guard let secretRef = references[envName] else { continue }
            let value: String
            if let cached = readCache[secretRef] {
                value = cached
            } else {
                let loaded = try readSecret(name: secretRef)
                readCache[secretRef] = loaded
                value = loaded
            }
            resolvedEnvironment[envName] = value
            if seenValues.insert(value).inserted {
                secretValues.append(value)
            }
        }

        return DroneResolvedSecrets(environment: resolvedEnvironment, secretValues: secretValues)
    }

    // MARK: - Private Helpers

    private func validateStoreConfiguration() throws {
        try DroneKeychainSecretValidation.validateServiceName(service)
        if let keychainPath {
            try DroneKeychainSecretValidation.validateKeychainPath(keychainPath)
        }
    }

    @discardableResult
    private func upsertReference(
        name: String,
        verifiedAt: Date?,
        now: Date
    ) throws -> DroneSecretReferenceMetadata {
        try indexLock.withLock {
            var index = try loadIndexLocked()
            let existingCreatedAt = index.references.first(where: { $0.name == name })?.createdAt
            if existingCreatedAt == nil,
               index.references.count >= DroneKeychainSecretLimits.maxTrackedSecrets {
                throw DroneKeychainSecretError.indexStorageFailed
            }
            let updated = DroneSecretReferenceMetadata(
                name: name,
                keychainService: service,
                createdAt: existingCreatedAt ?? now,
                verifiedAt: verifiedAt
            )
            index.references.removeAll(where: { $0.name == name })
            index.references.append(updated)
            index.references.sort { $0.name < $1.name }
            try saveIndexLocked(index)
            return updated
        }
    }

    private func removeReference(name: String) throws {
        try indexLock.withLock {
            var index = try loadIndexLocked()
            let previousCount = index.references.count
            index.references.removeAll(where: { $0.name == name })
            if index.references.count != previousCount || FileManager.default.fileExists(atPath: indexFileURL.path) {
                try saveIndexLocked(index)
            }
        }
    }

    private func markVerifiedIfTracked(name: String, verifiedAt: Date?) throws {
        try indexLock.withLock {
            var index = try loadIndexLocked()
            guard let existingIndex = index.references.firstIndex(where: { $0.name == name }) else {
                return
            }
            let existing = index.references[existingIndex]
            index.references[existingIndex] = DroneSecretReferenceMetadata(
                name: existing.name,
                keychainService: existing.keychainService,
                createdAt: existing.createdAt,
                verifiedAt: verifiedAt
            )
            try saveIndexLocked(index)
        }
    }

    private func loadIndexLocked() throws -> DroneSecretReferenceIndex {
        let descriptor = open(indexFileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT {
                return DroneSecretReferenceIndex()
            }
            throw DroneKeychainSecretError.unsafeIndexFile
        }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0,
              info.st_size >= 0,
              info.st_size <= Int64(DroneKeychainSecretLimits.maxIndexFileBytes)
        else {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        let data = try Self.readBounded(
            descriptor: descriptor,
            maximumBytes: DroneKeychainSecretLimits.maxIndexFileBytes
        )
        guard !data.isEmpty else {
            throw DroneKeychainSecretError.indexStorageFailed
        }

        let decoded: DroneSecretReferenceIndex
        do {
            decoded = try JSONDecoder().decode(DroneSecretReferenceIndex.self, from: data)
        } catch {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        try Self.validateIndex(decoded)
        return decoded
    }

    private func saveIndexLocked(_ index: DroneSecretReferenceIndex) throws {
        try Self.validateIndex(index)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(index)
        } catch {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        guard data.count <= DroneKeychainSecretLimits.maxIndexFileBytes else {
            throw DroneKeychainSecretError.indexStorageFailed
        }

        let parentDirectory = indexFileURL.deletingLastPathComponent()
        do {
            try DroneFileSystem.ensurePrivateDirectory(parentDirectory)
        } catch {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        var existingInfo = stat()
        if lstat(indexFileURL.path, &existingInfo) == 0 {
            guard (existingInfo.st_mode & S_IFMT) == S_IFREG,
                  existingInfo.st_uid == getuid()
            else {
                throw DroneKeychainSecretError.unsafeIndexFile
            }
        } else if errno != ENOENT {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        let temporaryURL = parentDirectory.appendingPathComponent(
            ".\(indexFileURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else {
            throw DroneKeychainSecretError.indexStorageFailed
        }

        var closed = false
        do {
            guard fchmod(descriptor, 0o600) == 0 else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
            try Self.writeAll(data, to: descriptor)
            _ = fsync(descriptor)
            guard Darwin.close(descriptor) == 0 else {
                closed = true
                throw DroneKeychainSecretError.indexStorageFailed
            }
            closed = true
            guard rename(temporaryURL.path, indexFileURL.path) == 0 else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        } catch {
            if !closed {
                _ = Darwin.close(descriptor)
            }
            _ = unlink(temporaryURL.path)
            throw error
        }
    }

    private static func validateIndex(_ index: DroneSecretReferenceIndex) throws {
        guard index.schemaVersion == DroneSecretReferenceIndex.currentSchemaVersion,
              index.references.count <= DroneKeychainSecretLimits.maxTrackedSecrets
        else {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        var seenNames: Set<String> = []
        seenNames.reserveCapacity(index.references.count)
        for entry in index.references {
            guard DroneKeychainSecretValidation.isValidSecretName(entry.name),
                  DroneKeychainSecretValidation.isValidServiceName(entry.keychainService),
                  seenNames.insert(entry.name).inserted
            else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        }
    }

    private static func readBounded(descriptor: Int32, maximumBytes: Int) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if bytesRead > 0 {
                if result.count + bytesRead > maximumBytes {
                    throw DroneKeychainSecretError.unsafeIndexFile
                }
                result.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if bytesWritten < 0, errno == EINTR { continue }
                guard bytesWritten > 0 else { throw DroneKeychainSecretError.indexStorageFailed }
                written += bytesWritten
            }
        }
    }

    private static func isKeychainLocked(exitCode: Int32, standardError: Data) -> Bool {
        if exitCode == 36 { return true }
        guard let message = String(data: standardError, encoding: .utf8)?.lowercased() else {
            return false
        }
        return message.contains("errsecinteractionnotallowed")
            || message.contains("user interaction is not allowed")
            || message.contains("interaction is not allowed")
            || message.contains("-25308")
            || message.contains("keychain is locked")
            || message.contains("keychain cannot be unlocked")
    }

    private static func isItemNotFound(exitCode: Int32, standardError: Data) -> Bool {
        if exitCode == 44 { return true }
        guard let message = String(data: standardError, encoding: .utf8)?.lowercased() else {
            return false
        }
        return message.contains("errsecitemnotfound")
            || message.contains("could not be found in the keychain")
            || message.contains("-25300")
    }

    private static func safeErrorDetail(for exitCode: Int32) -> String? {
        switch exitCode {
        case 45:
            "duplicate keychain item"
        case 50:
            "keychain not found"
        case 51:
            "authentication failed or access denied"
        case 52:
            "keychain is read-only"
        case 53:
            "keychain service unavailable"
        case 128:
            "user canceled authorization"
        default:
            nil
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let leftBytes = Array(lhs.utf8)
        let rightBytes = Array(rhs.utf8)
        guard leftBytes.count == rightBytes.count else { return false }
        var diff: UInt8 = 0
        for index in leftBytes.indices {
            diff |= leftBytes[index] ^ rightBytes[index]
        }
        return diff == 0
    }
}
