import CryptoKit
import Darwin
import Foundation

// MARK: - Errors

/// Typed errors for agent harness authorization, config loading, template
/// resolution, independent agent quota enforcement, and detached tmux sessions.
enum DroneAgentHarnessError: Error, Equatable, Sendable {
    case agentGrantRequired
    case invalidHarnessName(String), unknownHarness(String), harnessDisabled(String)
    case binaryNotFound(harness: String, candidates: [String]), invalidExecutablePath(String)
    case customCommandTemplateNotAllowed(harness: String), invalidCommandTemplate(String)
    case unresolvedTemplateVariable(String), invalidTemplateVariable(String)
    case disallowedEnvironmentReference(String), invalidResolvedSecret(String)
    case invalidConfiguration(String), configurationTooLarge, unsafeConfigurationFile
    case agentConcurrencyLimitReached(limit: Int, active: Int)
    case agentDurationLimitExceeded(requested: TimeInterval, limit: TimeInterval)
    case agentOutputLimitExceeded(written: Int, limit: Int)
    case agentMemoryLimitExceeded(requested: Int64, limit: Int64)
    case duplicateJobID(String), jobNotFound(String)
    case invalidWorkspaceDirectory(String), invalidTmuxSocketName(String)
    case tmuxUnavailable, tmuxLaunchFailed(status: Int32), tmuxCaptureFailed(status: Int32)
    case invalidScrollbackOffset(requested: UInt64, available: UInt64)
    case scrollbackTruncated(requested: UInt64, earliestAvailable: UInt64)

    var wireErrorCode: String {
        switch self {
        case .agentGrantRequired, .disallowedEnvironmentReference, .invalidResolvedSecret: "unauthorized"
        case .unknownHarness, .harnessDisabled, .binaryNotFound, .invalidExecutablePath, .tmuxUnavailable: DroneWireErrorCode.harnessUnavailable
        case .agentConcurrencyLimitReached, .agentDurationLimitExceeded, .agentOutputLimitExceeded, .agentMemoryLimitExceeded, .configurationTooLarge: DroneWireErrorCode.resourceLimit
        case .scrollbackTruncated, .invalidScrollbackOffset: DroneWireErrorCode.outputGap
        case .duplicateJobID: DroneWireErrorCode.idempotencyConflict
        case .invalidHarnessName, .jobNotFound: "invalidIdentifier"
        case .tmuxLaunchFailed, .tmuxCaptureFailed: "processFailed"
        default: "malformedMessage"
        }
    }

    var isRetryable: Bool { if case .agentConcurrencyLimitReached = self { return true }; return false }

    var protocolError: DroneProtocolError {
        switch self {
        case .agentGrantRequired, .disallowedEnvironmentReference, .invalidResolvedSecret: .unauthorized
        case .agentConcurrencyLimitReached, .agentDurationLimitExceeded, .agentOutputLimitExceeded, .agentMemoryLimitExceeded, .configurationTooLarge: .resourceLimit
        case .duplicateJobID: .idempotencyConflict
        case .invalidHarnessName, .jobNotFound: .invalidIdentifier
        case .unknownHarness, .harnessDisabled, .binaryNotFound, .tmuxUnavailable, .tmuxLaunchFailed, .tmuxCaptureFailed, .invalidScrollbackOffset, .scrollbackTruncated: .invalidState
        default: .malformedMessage
        }
    }
}

// MARK: - Grant Verification

/// Caller grant context checked before harness resolution, quota reservation,
/// or detached agent launch. Holding `.jobs` or `.all` alone is never
/// sufficient; an active `.agent` grant is strictly required.
struct DroneAgentGrantContext: Equatable, Sendable {
    var controllerID: UUID
    var grantedPermissions: DroneControllerPermissions
    var expiresAt: TimeInterval?

    func requireAgentGrant(now: TimeInterval = Date().timeIntervalSince1970) throws {
        try Self.requireAgentGrant(permissions: grantedPermissions, expiresAt: expiresAt, now: now)
    }

    static func requireAgentGrant(
        permissions: DroneControllerPermissions,
        expiresAt: TimeInterval? = nil,
        now: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        guard permissions.contains(.agent), now.isFinite else {
            throw DroneAgentHarnessError.agentGrantRequired
        }
        if let expiresAt, !(expiresAt.isFinite && expiresAt > now) {
            throw DroneAgentHarnessError.agentGrantRequired
        }
    }
}

// MARK: - Harness Definitions & Local Configuration

/// Configured agent CLI harness matching §5 Brewfile entries or local
/// operator definitions in `harnesses.json`.
struct DroneAgentHarnessDefinition: Codable, Equatable, Sendable {
    static let maximumFallbackBinaries = 8
    static let maximumAllowedEnvironmentReferences = 32

    var name: String
    var binary: String
    var fallbackBinaries: [String] = []
    var defaultCommandTemplate: [String] = []
    var allowCustomCommandTemplate = true
    var allowedEnvironmentReferences: [String]?
    var resourceCaps: DroneAgentResourceCaps?
    var enabled = true

    enum CodingKeys: String, CodingKey {
        case name, binary, enabled
        case fallbackBinaries = "fallback_binaries"
        case defaultCommandTemplate = "default_command_template"
        case allowCustomCommandTemplate = "allow_custom_command_template"
        case allowedEnvironmentReferences = "allowed_environment_references"
        case resourceCaps = "resource_caps"
    }

    var isKnownBuiltIn: Bool { DroneKnownHarness(rawValue: name) != nil }
    var candidateBinaries: [String] { [binary] + fallbackBinaries }

    func validate() throws {
        do { try DroneToolValidation.validate(harness: name) } catch {
            throw DroneAgentHarnessError.invalidHarnessName(name)
        }
        try Self.validateBinaryCandidate(binary)
        guard fallbackBinaries.count <= Self.maximumFallbackBinaries else {
            throw DroneAgentHarnessError.invalidConfiguration("Too many fallback binaries for \(name).")
        }
        for candidate in fallbackBinaries { try Self.validateBinaryCandidate(candidate) }
        if !defaultCommandTemplate.isEmpty {
            do { try DroneToolValidation.validate(commandTemplate: defaultCommandTemplate) } catch {
                throw DroneAgentHarnessError.invalidCommandTemplate("Default template for \(name) exceeds bounds.")
            }
            try DroneAgentTemplateResolver.validateSyntax(defaultCommandTemplate)
        }
        if let refs = allowedEnvironmentReferences {
            guard refs.count <= Self.maximumAllowedEnvironmentReferences, Set(refs).count == refs.count else {
                throw DroneAgentHarnessError.invalidConfiguration("Invalid allowed env references for \(name).")
            }
            for envName in refs where !DroneAuthorization.isValidSecretEnvironmentName(envName) {
                throw DroneAgentHarnessError.invalidConfiguration("Forbidden env reference \(envName) for \(name).")
            }
        }
        if let resourceCaps {
            do { try resourceCaps.validate() } catch {
                throw DroneAgentHarnessError.invalidConfiguration("Resource caps for \(name) exceed ceilings.")
            }
        }
    }

    static func builtIn(for known: DroneKnownHarness) -> DroneAgentHarnessDefinition {
        let entry = known.entry
        return .init(name: known.rawValue, binary: entry.binaries[0], fallbackBinaries: Array(entry.binaries.dropFirst()),
                     defaultCommandTemplate: [entry.promptCommand, "{{prompt}}"])
    }

    static func validateBinaryCandidate(_ candidate: String) throws {
        guard !candidate.isEmpty, !candidate.utf8.contains(0), !candidate.contains("\\"),
              !candidate.contains(where: { $0.isWhitespace || $0.isNewline })
        else { throw DroneAgentHarnessError.invalidExecutablePath(candidate) }
        if candidate.hasPrefix("/") {
            let parts = candidate.split(separator: "/", omittingEmptySubsequences: false)
            guard candidate.utf8.count <= 4 * 1_024, !parts.contains(".."), !parts.contains(".") else {
                throw DroneAgentHarnessError.invalidExecutablePath(candidate)
            }
        } else {
            guard candidate.utf8.count <= DroneLimits.maxToolExecutableBytes,
                  !candidate.contains("/"), candidate != ".", candidate != ".."
            else { throw DroneAgentHarnessError.invalidExecutablePath(candidate) }
        }
    }
}

extension DroneAgentHarnessDefinition {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        binary = try c.decode(String.self, forKey: .binary)
        fallbackBinaries = try c.decodeIfPresent([String].self, forKey: .fallbackBinaries) ?? []
        defaultCommandTemplate = try c.decodeIfPresent([String].self, forKey: .defaultCommandTemplate) ?? []
        allowCustomCommandTemplate = try c.decodeIfPresent(Bool.self, forKey: .allowCustomCommandTemplate) ?? true
        allowedEnvironmentReferences = try c.decodeIfPresent([String].self, forKey: .allowedEnvironmentReferences)
        resourceCaps = try c.decodeIfPresent(DroneAgentResourceCaps.self, forKey: .resourceCaps)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

/// On-disk schema for `harnesses.json` in Drone's local configuration directory.
struct DroneAgentHarnessConfigFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let defaultFileName = "harnesses.json"
    static let maximumFileBytes = 256 * 1_024
    static let maximumHarnessEntries = 64
    static let maximumSearchPaths = 32

    var schemaVersion = Self.currentSchemaVersion
    var resourceCaps: DroneAgentResourceCaps?
    var searchPaths: [String]?
    var resumePolicy: DroneResumePolicy?
    var harnesses: [DroneAgentHarnessDefinition] = []

    enum CodingKeys: String, CodingKey {
        case harnesses
        case schemaVersion = "schema_version"
        case resourceCaps = "resource_caps"
        case searchPaths = "search_paths"
        case resumePolicy = "resume_policy"
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw DroneAgentHarnessError.invalidConfiguration("Unsupported harnesses.json schema_version \(schemaVersion).")
        }
        if let resourceCaps {
            do { try resourceCaps.validate() } catch { throw DroneAgentHarnessError.invalidConfiguration("Global agent resource_caps exceed ceilings.") }
        }
        if let searchPaths {
            guard searchPaths.count <= Self.maximumSearchPaths else { throw DroneAgentHarnessError.invalidConfiguration("Too many search_paths entries.") }
            for path in searchPaths { try Self.validateSearchPath(path) }
        }
        try resumePolicy?.validate()
        guard harnesses.count <= Self.maximumHarnessEntries else { throw DroneAgentHarnessError.invalidConfiguration("Too many harness definitions.") }
        var seen = Set<String>()
        for harness in harnesses {
            try harness.validate()
            guard seen.insert(harness.name).inserted else { throw DroneAgentHarnessError.invalidConfiguration("Duplicate harness definition '\(harness.name)'.") }
        }
    }

    static func validateSearchPath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), path.utf8.count <= 4 * 1_024, !path.utf8.contains(0), !path.contains("\\"),
              !parts.contains(".."), !parts.contains(".")
        else { throw DroneAgentHarnessError.invalidConfiguration("Invalid search path: \(path)") }
    }

    /// Reads and validates a local `harnesses.json`; rejects symlinks, foreign
    /// ownership, group/world-writable modes, and oversized files.
    static func load(from url: URL) throws -> DroneAgentHarnessConfigFile {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), (info.st_mode & 0o022) == 0
        else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        guard info.st_size >= 0, info.st_size <= off_t(Self.maximumFileBytes) else { throw DroneAgentHarnessError.configurationTooLarge }
        let data: Data
        do {
            data = try handle.read(upToCount: Self.maximumFileBytes + 1) ?? Data()
        } catch { throw DroneAgentHarnessError.unsafeConfigurationFile }
        guard data.count <= Self.maximumFileBytes else { throw DroneAgentHarnessError.configurationTooLarge }
        let decoded: DroneAgentHarnessConfigFile
        do { decoded = try JSONDecoder().decode(DroneAgentHarnessConfigFile.self, from: data) } catch {
            throw DroneAgentHarnessError.invalidConfiguration("Malformed harnesses.json payload.")
        }
        guard decoded.resumePolicy == nil || (info.st_mode & 0o777) == 0o600 else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        try decoded.validate()
        return decoded
    }
}

extension DroneAgentHarnessConfigFile {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        resourceCaps = try c.decodeIfPresent(DroneAgentResourceCaps.self, forKey: .resourceCaps)
        searchPaths = try c.decodeIfPresent([String].self, forKey: .searchPaths)
        resumePolicy = try c.decodeIfPresent(DroneResumePolicy.self, forKey: .resumePolicy)
        harnesses = try c.decodeIfPresent([DroneAgentHarnessDefinition].self, forKey: .harnesses) ?? []
    }
}

// MARK: - Command Template Resolution

struct DroneResolvedAgentCommand: Equatable, Sendable {
    let harnessName: String
    let executable: String
    let arguments: [String]
    let workingDirectory: String?
    let environmentReferences: [String: String]
    let effectiveCaps: DroneAgentResourceCaps

    var standardInput: Data?

    var argv: [String] { [executable] + arguments }
}

struct DroneHarnessAvailability: Equatable, Sendable {
    let name: String
    let enabled: Bool
    let isKnownBuiltIn: Bool
    let configuredBinaries: [String]
    let resolvedExecutablePath: String?

    var isAvailable: Bool { enabled && resolvedExecutablePath != nil }
}

/// Single-pass linear `{{variable}}` template expander. Guarantees O(n) runtime,
/// zero shell evaluation, and zero recursive re-expansion of substituted values.
enum DroneAgentTemplateResolver {
    static let maxVariableNameBytes = 64

    static func prepareInput(_ template: [String], variables: [String: String], harness: String) throws -> ([String], Data?) {
        guard let prompt = variables["prompt"], prompt.utf8.count > 4 * 1024,
              let position = template.firstIndex(of: "{{prompt}}") else { return (template, nil) }
        try validateVariables(variables)
        var args = template
        args.remove(at: position)
        guard !args.contains(where: { $0.contains("{{prompt}}") }) else {
            throw DroneAgentHarnessError.invalidCommandTemplate("Large prompts require a single input placeholder.")
        }
        switch DroneKnownHarness(rawValue: harness) {
        case .grokBuild where position > 0 && args[position - 1] == "--prompt":
            args[position - 1] = "--prompt-file"
            args.insert("/dev/stdin", at: position)
        case .kimi where position > 0 && args[position - 1] == "--prompt":
            args.insert("--stdin", at: position)
        case .codex: args.insert("-", at: position)
        default: break
        }
        return (args, Data(prompt.utf8))
    }

    static func validateSyntax(_ template: [String]) throws {
        for element in template { _ = try parseSegments(of: element) }
    }

    static func validateVariables(_ variables: [String: String]) throws {
        do {
            try DroneAuthorization.validateTemplateVariables(variables)
        } catch {
            throw DroneAgentHarnessError.invalidTemplateVariable("Invalid template variable name, value or size.")
        }
    }

    static func resolve(template: [String], variables: [String: String]) throws -> [String] {
        try validateVariables(variables)
        guard template.count <= DroneLimits.maxCommandTemplateArgs else {
            throw DroneAgentHarnessError.invalidCommandTemplate("Too many command template arguments.")
        }
        var resolved: [String] = []
        resolved.reserveCapacity(template.count)
        var totalBytes = 0
        for element in template {
            guard !element.utf8.contains(0), element.utf8.count <= DroneLimits.maxCommandTemplateArgBytes else {
                throw DroneAgentHarnessError.invalidCommandTemplate("Template argument exceeds byte bounds.")
            }
            var output = ""
            output.reserveCapacity(element.count)
            for segment in try parseSegments(of: element) {
                switch segment {
                case .literal(let literal): output.append(literal)
                case .placeholder(let name):
                    guard let value = variables[name] else { throw DroneAgentHarnessError.unresolvedTemplateVariable(name) }
                    output.append(value)
                }
            }
            let argBytes = output.utf8.count
            let isPrompt = element == "{{prompt}}"
            let limit = isPrompt ? DroneLimits.maxCommandTemplateTotalBytes : DroneLimits.maxCommandTemplateArgBytes
            guard argBytes <= limit, !output.utf8.contains(0) else {
                throw DroneAgentHarnessError.invalidCommandTemplate("Expanded argument exceeds byte limit.")
            }
            if isPrompt, output.hasPrefix("-"), resolved.last != "--" {
                if let flag = resolved.last, ["--prompt", "-p"].contains(flag) {
                    resolved.removeLast()
                    output = flag + "=" + output
                } else { resolved.append("--") }
            }
            totalBytes += output.utf8.count
            let allowance = variables["prompt"] == nil ? 0 : DroneLimits.maxCommandTemplateArgBytes
            guard totalBytes <= DroneLimits.maxCommandTemplateTotalBytes + allowance else {
                throw DroneAgentHarnessError.invalidCommandTemplate("Expanded arguments exceed total byte limit.")
            }
            resolved.append(output)
        }
        return resolved
    }

    private enum Segment { case literal(String), placeholder(String) }

    private static func parseSegments(of input: String) throws -> [Segment] {
        var segments: [Segment] = []; var cursor = input.startIndex; var literalStart = cursor
        while cursor < input.endIndex {
            let next = input.index(after: cursor)
            if input[cursor] == "{", next < input.endIndex, input[next] == "{" {
                if literalStart < cursor { segments.append(.literal(String(input[literalStart ..< cursor]))) }
                let nameStart = input.index(after: next)
                guard let close = input[nameStart...].range(of: "}}") else { throw DroneAgentHarnessError.invalidCommandTemplate("Unclosed placeholder.") }
                let name = String(input[nameStart ..< close.lowerBound])
                guard isValidVariableName(name) else { throw DroneAgentHarnessError.invalidCommandTemplate("Invalid variable '\(name)'.") }
                segments.append(.placeholder(name)); cursor = close.upperBound; literalStart = cursor
            } else { cursor = next }
        }
        if literalStart < input.endIndex { segments.append(.literal(String(input[literalStart ..< input.endIndex]))) }
        return segments
    }

    static func isValidVariableName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1 ... maxVariableNameBytes).contains(bytes.count), let first = bytes.first, isStartByte(first) else { return false }
        return bytes.allSatisfy { isStartByte($0) || (48 ... 57).contains($0) || $0 == 45 || $0 == 46 }
    }

    private static func isStartByte(_ b: UInt8) -> Bool { (65 ... 90).contains(b) || (97 ... 122).contains(b) || b == 95 }
}

// MARK: - Harness Registry

/// Immutable registry of built-in Brewfile harnesses merged with optional local
/// `harnesses.json` overrides. Never resolves arbitrary unconfigured binaries
/// and strictly requires an active `.agent` grant before resolving.
struct DroneAgentHarnessRegistry: Equatable, Sendable {
    static let standardSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    static let builtInDefinitions = DroneKnownHarness.allCases.map(DroneAgentHarnessDefinition.builtIn(for:))

    let definitions: [String: DroneAgentHarnessDefinition]
    let searchPaths: [String]
    let defaultCaps: DroneAgentResourceCaps

    init(
        overrides: [DroneAgentHarnessDefinition] = [], includeBuiltIns: Bool = true,
        searchPaths: [String]? = nil, defaultCaps: DroneAgentResourceCaps = .default
    ) throws {
        do { try defaultCaps.validate() } catch {
            throw DroneAgentHarnessError.invalidConfiguration("Invalid default agent resource caps.")
        }
        let resolvedPaths = searchPaths ?? Self.defaultSearchPaths()
        guard resolvedPaths.count <= DroneAgentHarnessConfigFile.maximumSearchPaths else {
            throw DroneAgentHarnessError.invalidConfiguration("Too many search paths.")
        }
        for path in resolvedPaths { try DroneAgentHarnessConfigFile.validateSearchPath(path) }
        var merged: [String: DroneAgentHarnessDefinition] = [:]
        if includeBuiltIns { for def in Self.builtInDefinitions { merged[def.name] = def } }
        var seen = Set<String>()
        for override in overrides {
            try override.validate()
            guard seen.insert(override.name).inserted else {
                throw DroneAgentHarnessError.invalidConfiguration("Duplicate harness override '\(override.name)'.")
            }
            merged[override.name] = override
        }
        self.definitions = merged
        self.searchPaths = resolvedPaths
        self.defaultCaps = defaultCaps
    }

    static func defaultConfigURL(in configurationDirectory: URL) -> URL {
        configurationDirectory.appendingPathComponent(DroneAgentHarnessConfigFile.defaultFileName)
    }

    static func defaultSearchPaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        var paths = standardSearchPaths
        let localBin = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".local/bin", isDirectory: true).path
        var info = stat()
        if lstat(localBin, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
           info.st_uid == getuid(), (info.st_mode & 0o022) == 0 {
            paths.insert(localBin, at: 0)
        }
        return paths
    }

    static func load(
        fromConfigDirectory configurationDirectory: URL, searchPaths: [String]? = nil,
        defaultCaps: DroneAgentResourceCaps = .default
    ) throws -> DroneAgentHarnessRegistry {
        let fileURL = defaultConfigURL(in: configurationDirectory)
        var info = stat()
        if lstat(fileURL.path, &info) != 0 {
            if errno == ENOENT { return try DroneAgentHarnessRegistry(searchPaths: searchPaths, defaultCaps: defaultCaps) }
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }
        let config = try DroneAgentHarnessConfigFile.load(from: fileURL)
        return try DroneAgentHarnessRegistry(
            overrides: config.harnesses, includeBuiltIns: true,
            searchPaths: searchPaths ?? config.searchPaths,
            defaultCaps: config.resourceCaps ?? defaultCaps
        )
    }

    func definition(named name: String) -> DroneAgentHarnessDefinition? { definitions[name] }

    func inspectHarness(named name: String) -> DroneHarnessAvailability? {
        guard let def = definitions[name] else { return nil }
        return DroneHarnessAvailability(
            name: def.name, enabled: def.enabled, isKnownBuiltIn: def.isKnownBuiltIn,
            configuredBinaries: def.candidateBinaries, resolvedExecutablePath: def.enabled ? locateBinary(for: def) : nil
        )
    }

    func inspectAllHarnesses() -> [DroneHarnessAvailability] {
        definitions.keys.sorted().compactMap { inspectHarness(named: $0) }
    }

    func resolveCreate(
        _ create: DroneCreateBody, variables: [String: String] = [:], workingDirectory: URL? = nil,
        grant: DroneAgentGrantContext, now: TimeInterval = Date().timeIntervalSince1970
    ) throws -> DroneResolvedAgentCommand {
        try grant.requireAgentGrant(now: now)
        do { try DroneAuthorization.validateCreateFields(create) } catch let error as DroneProtocolError {
            throw error == .unauthorized
                ? DroneAgentHarnessError.agentGrantRequired
                : DroneAgentHarnessError.invalidCommandTemplate("Create envelope failed protocol validation.")
        }
        guard let harnessName = create.harness else { throw DroneAgentHarnessError.invalidHarnessName("") }
        var mergedVariables = create.templateVariables ?? [:]
        for (key, value) in variables { mergedVariables[key] = value }
        return try resolveCommand(
            harnessName: harnessName, commandTemplate: create.commandTemplate, variables: mergedVariables,
            workingDirectory: workingDirectory, environmentReferences: create.envReferences ?? [:], grant: grant, now: now
        )
    }

    /// Resolves a configured harness + optional command template strictly into
    /// an absolute executable path and argv array (never `/bin/sh -c`).
    func resolveCommand(
        harnessName: String, commandTemplate: [String]? = nil, variables: [String: String] = [:],
        workingDirectory: URL? = nil, environmentReferences: [String: String] = [:],
        grant: DroneAgentGrantContext, now: TimeInterval = Date().timeIntervalSince1970
    ) throws -> DroneResolvedAgentCommand {
        try grant.requireAgentGrant(now: now)
        do { try DroneToolValidation.validate(harness: harnessName) } catch { throw DroneAgentHarnessError.invalidHarnessName(harnessName) }
        guard let def = definitions[harnessName] else { throw DroneAgentHarnessError.unknownHarness(harnessName) }
        guard def.enabled else { throw DroneAgentHarnessError.harnessDisabled(harnessName) }
        try validateEnvironmentReferences(environmentReferences, for: def)
        let selectedTemplate: [String]
        if let commandTemplate {
            guard def.allowCustomCommandTemplate else { throw DroneAgentHarnessError.customCommandTemplateNotAllowed(harness: harnessName) }
            do { try DroneToolValidation.validate(commandTemplate: commandTemplate) } catch {
                throw DroneAgentHarnessError.invalidCommandTemplate("Command template exceeds protocol bounds.")
            }
            selectedTemplate = commandTemplate
        } else { selectedTemplate = def.defaultCommandTemplate }
        var mergedVars = variables
        let canonicalDir = try Self.validateWorkingDirectory(workingDirectory)
        if let canonicalDir, mergedVars["workspace"] == nil { mergedVars["workspace"] = canonicalDir }
        let (template, standardInput) = try DroneAgentTemplateResolver.prepareInput(selectedTemplate, variables: mergedVars, harness: harnessName)
        let expandedArgs = try DroneAgentTemplateResolver.resolve(template: template, variables: mergedVars)
        guard let executable = locateBinary(for: def) else {
            throw DroneAgentHarnessError.binaryNotFound(harness: harnessName, candidates: def.candidateBinaries)
        }
        return DroneResolvedAgentCommand(
            harnessName: harnessName, executable: executable, arguments: expandedArgs, workingDirectory: canonicalDir,
            environmentReferences: environmentReferences, effectiveCaps: Self.effectiveCaps(global: defaultCaps, override: def.resourceCaps), standardInput: standardInput
        )
    }

    private func validateEnvironmentReferences(_ references: [String: String], for def: DroneAgentHarnessDefinition) throws {
        do { try DroneAuthorization.validateEnvironmentReferences(references) } catch {
            throw DroneAgentHarnessError.disallowedEnvironmentReference("Invalid environment references.")
        }
        if let allowlist = def.allowedEnvironmentReferences {
            let allowed = Set(allowlist)
            for envName in references.keys where !allowed.contains(envName) {
                throw DroneAgentHarnessError.disallowedEnvironmentReference(envName)
            }
        }
    }

    private func locateBinary(for def: DroneAgentHarnessDefinition) -> String? {
        for candidate in def.candidateBinaries {
            if candidate.hasPrefix("/") { if Self.isSafeExecutableFile(atPath: candidate) { return candidate } } else {
                for dir in searchPaths {
                    let full = dir.hasSuffix("/") ? dir + candidate : "\(dir)/\(candidate)"
                    if Self.isSafeExecutableFile(atPath: full) { return full }
                }
            }
        }
        return nil
    }

    static func isSafeExecutableFile(atPath path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && (info.st_mode & 0o002) == 0 && access(path, X_OK) == 0
    }

    static func effectiveCaps(global: DroneAgentResourceCaps, override: DroneAgentResourceCaps?) -> DroneAgentResourceCaps {
        guard let override else { return global }
        return DroneAgentResourceCaps(
            maxConcurrentAgentJobs: min(global.maxConcurrentAgentJobs, override.maxConcurrentAgentJobs),
            maxAgentDurationSeconds: min(global.maxAgentDurationSeconds, override.maxAgentDurationSeconds),
            maxAgentMemoryBytes: min(global.maxAgentMemoryBytes, override.maxAgentMemoryBytes),
            maxOutputBytes: min(global.maxOutputBytes, override.maxOutputBytes)
        )
    }

    private static func validateWorkingDirectory(_ url: URL?) throws -> String? {
        guard let url else { return nil }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard stat(canonical.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, !canonical.path.utf8.contains(0)
        else { throw DroneAgentHarnessError.invalidWorkspaceDirectory(url.path) }
        return canonical.path
    }
}

// MARK: - Independent Agent Resource Quota Gate

struct DroneAgentJobLease: Equatable, Sendable {
    let jobId: String
    let controllerID: UUID
    let harnessName: String
    let startedAt: TimeInterval
    let deadlineAt: TimeInterval
    let maxDurationSeconds: TimeInterval
    let maxOutputBytes: Int
    let maxMemoryBytes: Int64
}

struct DroneAgentOutputQuotaDecision: Equatable, Sendable {
    let acceptedBytes: Int
    let totalBytesWritten: Int
    let remainingBytes: Int
    let limitReached: Bool
}

struct DroneAgentJobUsage: Equatable, Sendable {
    let jobId: String
    let controllerID: UUID
    let harnessName: String
    let elapsedSeconds: TimeInterval
    let outputBytesWritten: Int
    let outputLimitReached: Bool
}

struct DroneAgentQuotaSnapshot: Equatable, Sendable {
    let caps: DroneAgentResourceCaps
    let activeJobCount: Int
    let activeJobIDs: [String]
    let activeByHarness: [String: Int]
    let totalOutputBytesWritten: Int
}

/// Enforces agent resource caps (`maxConcurrentAgentJobs`,
/// `maxAgentDurationSeconds`, `maxAgentMemoryBytes`, `maxOutputBytes`)
/// completely independently of generic `DroneJobEngine` quotas.
actor DroneAgentQuotaGate {
    private struct ActiveEntry {
        let lease: DroneAgentJobLease
        var outputBytesWritten: Int
        var outputLimitReached: Bool
    }

    private var caps: DroneAgentResourceCaps
    private let now: @Sendable () -> TimeInterval
    private var active: [String: ActiveEntry] = [:]

    init(
        caps: DroneAgentResourceCaps = .default,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) throws {
        do { try caps.validate() } catch {
            throw DroneAgentHarnessError.invalidConfiguration("Agent resource caps exceed ceilings.")
        }
        self.caps = caps
        self.now = now
    }

    func currentCaps() -> DroneAgentResourceCaps { caps }
    func lease(for jobID: String) -> DroneAgentJobLease? { active[jobID]?.lease }

    func updateCaps(_ newCaps: DroneAgentResourceCaps) throws {
        do { try newCaps.validate() } catch {
            throw DroneAgentHarnessError.invalidConfiguration("Agent resource caps exceed ceilings.")
        }
        caps = newCaps
    }

    func acquire(
        jobId: String, controllerID: UUID, harnessName: String, grant: DroneAgentGrantContext,
        requestedDurationSeconds: TimeInterval? = nil, requestedMemoryBytes: Int64? = nil,
        requestedOutputBytes: Int? = nil, harnessCaps: DroneAgentResourceCaps? = nil
    ) throws -> DroneAgentJobLease {
        let currentTime = now()
        try grant.requireAgentGrant(now: currentTime)
        guard grant.controllerID == controllerID else { throw DroneAgentHarnessError.agentGrantRequired }
        guard Self.isValidJobID(jobId) else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        do { try DroneToolValidation.validate(harness: harnessName) } catch { throw DroneAgentHarnessError.invalidHarnessName(harnessName) }
        if let harnessCaps {
            do { try harnessCaps.validate() } catch { throw DroneAgentHarnessError.invalidConfiguration("Per-harness caps exceed ceilings.") }
        }
        guard active[jobId] == nil else { throw DroneAgentHarnessError.duplicateJobID(jobId) }
        guard active.count < caps.maxConcurrentAgentJobs else {
            throw DroneAgentHarnessError.agentConcurrencyLimitReached(limit: caps.maxConcurrentAgentJobs, active: active.count)
        }
        let effective = DroneAgentHarnessRegistry.effectiveCaps(global: caps, override: harnessCaps)
        if let harnessCaps {
            let activeForHarness = active.values.count { $0.lease.harnessName == harnessName }
            let limit = min(caps.maxConcurrentAgentJobs, harnessCaps.maxConcurrentAgentJobs)
            guard activeForHarness < limit else { throw DroneAgentHarnessError.agentConcurrencyLimitReached(limit: limit, active: activeForHarness) }
        }
        let duration = requestedDurationSeconds ?? effective.maxAgentDurationSeconds
        guard duration.isFinite, duration > 0, duration <= effective.maxAgentDurationSeconds else {
            throw DroneAgentHarnessError.agentDurationLimitExceeded(requested: duration, limit: effective.maxAgentDurationSeconds)
        }
        let memory = requestedMemoryBytes ?? effective.maxAgentMemoryBytes
        guard memory > 0, memory <= effective.maxAgentMemoryBytes else {
            throw DroneAgentHarnessError.agentMemoryLimitExceeded(requested: memory, limit: effective.maxAgentMemoryBytes)
        }
        let outputLimit = requestedOutputBytes ?? effective.maxOutputBytes
        guard outputLimit > 0, outputLimit <= effective.maxOutputBytes else {
            throw DroneAgentHarnessError.agentOutputLimitExceeded(written: outputLimit, limit: effective.maxOutputBytes)
        }
        let deadlineAt = grant.expiresAt.map { min(currentTime + duration, $0) } ?? (currentTime + duration)
        let boundedDuration = max(0, deadlineAt - currentTime)
        guard boundedDuration > 0 else { throw DroneAgentHarnessError.agentGrantRequired }
        let lease = DroneAgentJobLease(
            jobId: jobId, controllerID: controllerID, harnessName: harnessName,
            startedAt: currentTime, deadlineAt: deadlineAt,
            maxDurationSeconds: boundedDuration, maxOutputBytes: outputLimit, maxMemoryBytes: memory
        )
        active[jobId] = ActiveEntry(lease: lease, outputBytesWritten: 0, outputLimitReached: false)
        return lease
    }

    func consumeOutputBytes(_ byteCount: Int, for jobId: String) throws -> DroneAgentOutputQuotaDecision {
        guard var entry = active[jobId] else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        guard byteCount >= 0 else { throw DroneAgentHarnessError.agentOutputLimitExceeded(written: byteCount, limit: entry.lease.maxOutputBytes) }
        let accepted = min(byteCount, max(0, entry.lease.maxOutputBytes - entry.outputBytesWritten))
        entry.outputBytesWritten += accepted
        if accepted < byteCount { entry.outputLimitReached = true }
        active[jobId] = entry
        return .init(
            acceptedBytes: accepted, totalBytesWritten: entry.outputBytesWritten,
            remainingBytes: max(0, entry.lease.maxOutputBytes - entry.outputBytesWritten), limitReached: entry.outputLimitReached
        )
    }

    func requireOutputBudget(_ byteCount: Int, for jobId: String) throws {
        guard var entry = active[jobId] else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        guard byteCount >= 0 else { throw DroneAgentHarnessError.agentOutputLimitExceeded(written: byteCount, limit: entry.lease.maxOutputBytes) }
        let (total, overflow) = entry.outputBytesWritten.addingReportingOverflow(byteCount)
        guard !overflow, total <= entry.lease.maxOutputBytes else {
            entry.outputLimitReached = true
            active[jobId] = entry
            throw DroneAgentHarnessError.agentOutputLimitExceeded(written: overflow ? Int.max : total, limit: entry.lease.maxOutputBytes)
        }
        entry.outputBytesWritten = total
        active[jobId] = entry
    }

    func remainingDuration(for jobId: String) throws -> TimeInterval {
        guard let entry = active[jobId] else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        return max(0, entry.lease.deadlineAt - now())
    }

    func isExpired(jobId: String) throws -> Bool {
        guard let entry = active[jobId] else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        return now() >= entry.lease.deadlineAt
    }

    func expiredJobIDs() -> [String] { let t = now(); return active.values.filter { t >= $0.lease.deadlineAt }.map(\.lease.jobId).sorted() }

    @discardableResult
    func release(jobId: String) -> DroneAgentJobUsage? {
        guard let entry = active.removeValue(forKey: jobId) else { return nil }
        return .init(
            jobId: entry.lease.jobId, controllerID: entry.lease.controllerID, harnessName: entry.lease.harnessName,
            elapsedSeconds: max(0, now() - entry.lease.startedAt), outputBytesWritten: entry.outputBytesWritten,
            outputLimitReached: entry.outputLimitReached
        )
    }

    func releaseAll(forController controllerID: UUID) -> [String] {
        let matching = active.values.filter { $0.lease.controllerID == controllerID }.map(\.lease.jobId).sorted()
        for jobId in matching { active.removeValue(forKey: jobId) }
        return matching
    }

    func usageSnapshot() -> DroneAgentQuotaSnapshot {
        var byHarness: [String: Int] = [:]; var totalOutput = 0
        for entry in active.values { byHarness[entry.lease.harnessName, default: 0] += 1; totalOutput += entry.outputBytesWritten }
        return .init(caps: caps, activeJobCount: active.count, activeJobIDs: active.keys.sorted(), activeByHarness: byHarness, totalOutputBytesWritten: totalOutput)
    }

    static func isValidJobID(_ jobId: String) -> Bool {
        let bytes = Array(jobId.utf8)
        return (1 ... 128).contains(bytes.count) && !bytes.contains(0) && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }
}

// MARK: - Offset-Tracked Scrollback Buffer

struct DroneAgentScrollbackCursor: Codable, Equatable, Hashable, Sendable {
    static let zero = DroneAgentScrollbackCursor(byteOffset: 0, lineOffset: 0)
    let byteOffset: UInt64; let lineOffset: UInt64
    private enum CodingKeys: String, CodingKey { case byteOffset = "byte_offset", lineOffset = "line_offset" }
}

struct DroneAgentScrollbackChunk: Equatable, Sendable {
    let data: Data
    let startByteOffset: UInt64; let nextByteOffset: UInt64
    let startLineOffset: UInt64; let nextLineOffset: UInt64
    let hasMore: Bool; let isFinal: Bool; let truncated: Bool
    var nextCursor: DroneAgentScrollbackCursor { .init(byteOffset: nextByteOffset, lineOffset: nextLineOffset) }
}

/// Bounded offset-tracked scrollback store supporting direct appends and full
/// `tmux capture-pane` snapshot synchronization with rollover detection.
struct DroneAgentScrollbackBuffer: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    private(set) var baseByteOffset: UInt64 = 0; private(set) var endByteOffset: UInt64 = 0
    private(set) var baseLineOffset: UInt64 = 0; private(set) var endLineOffset: UInt64 = 0
    private(set) var totalAcceptedBytes = 0; private(set) var outputTruncated = false; private(set) var isFinal = false
    let maxOutputBytes: Int; let maxRetainedBytes: Int
    private var retainedData = Data(); private var lastNormalizedSnapshot = Data(); private var leadingLinePartial = false

    init(maxOutputBytes: Int = DroneLimits.maxAgentOutputBytes, maxRetainedBytes: Int = DroneLimits.maxTerminalScrollbackBytes) {
        self.maxOutputBytes = max(1, maxOutputBytes)
        self.maxRetainedBytes = max(1, min(maxRetainedBytes, self.maxOutputBytes))
    }

    var cursor: DroneAgentScrollbackCursor { .init(byteOffset: endByteOffset, lineOffset: endLineOffset) }
    var earliestCompleteLineOffset: UInt64 { baseLineOffset + (leadingLinePartial ? 1 : 0) }
    var earliestCursor: DroneAgentScrollbackCursor { .init(byteOffset: baseByteOffset, lineOffset: earliestCompleteLineOffset) }
    var retainedByteCount: Int { retainedData.count }
    var description: String { "DroneAgentScrollbackBuffer(bytes: \(retainedData.count), endOffset: \(endByteOffset))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["retainedBytes": retainedData.count, "endByteOffset": endByteOffset]) }

    @discardableResult
    mutating func append(_ data: Data, isFinal: Bool = false) -> Data {
        if isFinal { self.isFinal = true; lastNormalizedSnapshot.removeAll(keepingCapacity: false) }
        guard !data.isEmpty else { return Data() }
        let remaining = max(0, maxOutputBytes - totalAcceptedBytes)
        guard remaining > 0 else { outputTruncated = true; return Data() }
        let slice = data.count > remaining ? Data(data.prefix(remaining)) : data
        if data.count > remaining { outputTruncated = true }
        retainedData.append(slice); totalAcceptedBytes += slice.count
        endByteOffset += UInt64(slice.count); endLineOffset += Self.countNewlines(in: slice)
        trimRetainedIfNeeded()
        return slice
    }

    mutating func extractSnapshotDelta(_ rawCapture: Data) -> Data {
        let normalized = Self.normalizeTmuxCapture(rawCapture)
        let delta = Self.extractDelta(previous: lastNormalizedSnapshot, current: normalized)
        if !normalized.isEmpty {
            lastNormalizedSnapshot = normalized.count <= maxRetainedBytes ? normalized : Data(normalized.suffix(maxRetainedBytes))
        }
        return delta
    }

    @discardableResult
    mutating func synchronizeSnapshot(_ rawCapture: Data, isFinal: Bool = false) -> Data {
        append(extractSnapshotDelta(rawCapture), isFinal: isFinal)
    }

    func read(afterByteOffset offset: UInt64, maxBytes: Int = DroneLimits.maxOutputChunkBytes) throws -> DroneAgentScrollbackChunk {
        guard offset >= baseByteOffset else { throw DroneAgentHarnessError.scrollbackTruncated(requested: offset, earliestAvailable: baseByteOffset) }
        guard offset <= endByteOffset else { throw DroneAgentHarnessError.invalidScrollbackOffset(requested: offset, available: endByteOffset) }
        let clampedLimit = max(1, min(maxBytes, maxRetainedBytes))
        let relStart = Int(offset - baseByteOffset)
        let startLine = baseLineOffset + (relStart > 0
            ? Self.countNewlines(in: retainedData[retainedData.startIndex ..< (retainedData.startIndex + relStart)]) : 0)
        guard relStart < retainedData.count else {
            return .init(data: Data(), startByteOffset: offset, nextByteOffset: offset, startLineOffset: startLine,
                         nextLineOffset: startLine, hasMore: false, isFinal: isFinal, truncated: outputTruncated)
        }
        let startIdx = retainedData.startIndex + relStart
        let slice = Data(retainedData[startIdx ..< min(startIdx + clampedLimit, retainedData.endIndex)])
        let nextByte = offset + UInt64(slice.count); let hasMore = nextByte < endByteOffset
        return .init(data: slice, startByteOffset: offset, nextByteOffset: nextByte, startLineOffset: startLine,
                     nextLineOffset: startLine + Self.countNewlines(in: slice), hasMore: hasMore,
                     isFinal: isFinal && !hasMore, truncated: outputTruncated)
    }

    func read(afterLineOffset lineOffset: UInt64, maxBytes: Int = DroneLimits.maxOutputChunkBytes) throws -> DroneAgentScrollbackChunk {
        guard lineOffset >= earliestCompleteLineOffset else {
            throw DroneAgentHarnessError.scrollbackTruncated(requested: lineOffset, earliestAvailable: earliestCompleteLineOffset)
        }
        guard lineOffset <= endLineOffset else {
            throw DroneAgentHarnessError.invalidScrollbackOffset(requested: lineOffset, available: endLineOffset)
        }
        let linesToSkip = lineOffset - baseLineOffset; var relByte = 0
        if linesToSkip > 0 {
            var skipped: UInt64 = 0
            for (index, byte) in retainedData.enumerated() where byte == 0x0A {
                skipped += 1
                if skipped == linesToSkip { relByte = index + 1; break }
            }
        }
        return try read(afterByteOffset: baseByteOffset + UInt64(relByte), maxBytes: maxBytes)
    }

    static func normalizeTmuxCapture(_ raw: Data) -> Data {
        var end = raw.endIndex
        while end > raw.startIndex {
            let prev = raw.index(before: end)
            if [0x0A, 0x0D, 0x20, 0x09].contains(raw[prev]) { end = prev } else { break }
        }
        guard end > raw.startIndex else { return Data() }
        var normalized = Data(raw[raw.startIndex ..< end]); normalized.append(0x0A); return normalized
    }

    private mutating func trimRetainedIfNeeded() {
        guard retainedData.count > maxRetainedBytes else { return }
        let overflow = retainedData.count - maxRetainedBytes
        let droppedEnd = retainedData.startIndex + overflow
        let dropped = retainedData[retainedData.startIndex ..< droppedEnd]
        let (droppedLines, lastDropped) = (Self.countNewlines(in: dropped), dropped.last)
        retainedData.removeSubrange(retainedData.startIndex ..< droppedEnd)
        baseByteOffset += UInt64(overflow); baseLineOffset += droppedLines; leadingLinePartial = lastDropped != 0x0A
    }

    private static func extractDelta(previous: Data, current: Data) -> Data {
        guard !current.isEmpty else { return Data() }
        if previous.isEmpty { return current }
        if current == previous { return Data() }
        if current.count >= previous.count, current.starts(with: previous) { return Data(current.dropFirst(previous.count)) }
        let (prevLines, currLines) = (splitLines(previous), splitLines(current))
        for overlap in stride(from: min(prevLines.count, currLines.count), through: 1, by: -1) {
            let prevStart = prevLines.count - overlap
            if (0 ..< overlap).allSatisfy({ prevLines[prevStart + $0] == currLines[$0] }) {
                return overlap < currLines.count ? currLines[overlap...].reduce(into: Data()) { $0.append($1) } : Data()
            }
        }
        return previous.starts(with: current) ? Data() : current
    }

    private static func splitLines(_ data: Data) -> [Data] {
        var lines: [Data] = []; var start = data.startIndex
        for idx in data.indices where data[idx] == 0x0A {
            let next = data.index(after: idx); lines.append(Data(data[start ..< next])); start = next
        }
        if start < data.endIndex { lines.append(Data(data[start ..< data.endIndex])) }
        return lines
    }

    private static func countNewlines(in data: Data) -> UInt64 { data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) } }
}

// MARK: - Detached tmux Backend

struct DroneAgentTmuxTarget: Equatable, Sendable {
    let socketName: String
    let socketPath: String?
    let sessionName: String

    var baseArguments: [String] { socketPath.map { ["-S", $0] } ?? ["-L", socketName] }
    var attachArguments: [String] { baseArguments + ["attach-session", "-t", sessionName] }
}

struct DroneAgentTmuxPaneStatus: Equatable, Sendable {
    let isRunning: Bool
    let exitCode: Int32?
    let panePID: Int32?
    let currentCommand: String?
    var serverPID: Int32?
}

protocol DroneAgentTmuxControlling: Sendable {
    func launchDetached(
        target: DroneAgentTmuxTarget, command: DroneResolvedAgentCommand,
        workingDirectory: String, columns: UInt16, rows: UInt16,
        environment: [String: String], historyLimit: Int
    ) throws
    func paneStatus(target: DroneAgentTmuxTarget, environment: [String: String]) throws -> DroneAgentTmuxPaneStatus
    func captureScrollback(
        target: DroneAgentTmuxTarget, environment: [String: String],
        preserveEscapeSequences: Bool, outputLimit: Int
    ) throws -> Data
    func sendInput(_ data: Data, target: DroneAgentTmuxTarget, environment: [String: String]) throws
    func interrupt(target: DroneAgentTmuxTarget, environment: [String: String]) throws
    func terminate(target: DroneAgentTmuxTarget, environment: [String: String]) throws
}

/// Production detached `tmux` runner reusing `DroneTmux` conventions
/// (`posix_spawn` + `POSIX_SPAWN_CLOEXEC_DEFAULT` + non-blocking pipes +
/// `poll`, zero disk temp files). Eliminates shell and tmux-semicolon
/// injection and isolates each job's secret `envp` on a dedicated tmux server.
struct DroneAgentTmuxRunner: DroneAgentTmuxControlling, Sendable {
    struct CommandOutput: Sendable {
        let status: Int32
        let standardOutput: Data
        let standardError: Data
    }

    static let defaultHistoryLimit = 50_000
    static let maxHistoryLimit = 200_000
    static let defaultControlTimeoutSeconds = 5

    let executable: String
    let controlTimeoutSeconds: Int

    init(executable: String? = Self.locate(), controlTimeoutSeconds: Int = Self.defaultControlTimeoutSeconds) throws {
        guard let executable, DroneAgentHarnessRegistry.isSafeExecutableFile(atPath: executable) else {
            throw DroneAgentHarnessError.tmuxUnavailable
        }
        self.executable = executable
        self.controlTimeoutSeconds = max(1, min(30, controlTimeoutSeconds))
    }

    static func locate() -> String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Escapes trailing `;` for `tmux`'s CLI argument parser so untrusted
    /// arguments ending in `;` (or literally `";"`) can never split a `tmux`
    /// command sequence and inject additional `tmux` commands.
    static func escapeTmuxCommandArgument(_ argument: String) -> String {
        argument.hasSuffix(";") ? String(argument.dropLast()) + "\\;" : argument
    }

    /// Builds `tmux` argv launching the resolved command detached with
    /// `remain-on-exit on` and direct `execvp` via `/usr/bin/env --`
    /// (>= 3 trailing args so `tmux` never falls back to `/bin/sh -c`).
    /// Secrets are NEVER placed in argv; they travel strictly in `envp`.
    static func launchArguments(
        target: DroneAgentTmuxTarget, command: DroneResolvedAgentCommand,
        workingDirectory: String, columns: UInt16, rows: UInt16,
        historyLimit: Int = Self.defaultHistoryLimit
    ) -> [String] {
        let boundedHistory = max(1_000, min(maxHistoryLimit, historyLimit))
        var args = ["-f", "/dev/null"] + target.baseArguments + [
            "start-server", ";", "set-option", "-g", "remain-on-exit", "on", ";",
            "set-option", "-g", "history-limit", String(boundedHistory), ";",
            "set-option", "-g", "allow-passthrough", "on", ";", "set-option", "-g", "status", "off", ";", "set-option", "-g", "mouse", "on", ";",
            "new-session", "-d", "-s", target.sessionName, "-c", escapeTmuxCommandArgument(workingDirectory),
            "-x", String(columns), "-y", String(rows),
            "--", "/usr/bin/env", "--", escapeTmuxCommandArgument(command.executable),
        ]
        args.append(contentsOf: command.arguments.map(escapeTmuxCommandArgument))
        return args
    }

    static func captureArguments(target: DroneAgentTmuxTarget, preserveEscapeSequences: Bool) -> [String] {
        target.baseArguments + ["capture-pane", "-p", "-J"]
            + (preserveEscapeSequences ? ["-e"] : []) + ["-S", "-", "-E", "-", "-t", target.sessionName]
    }

    static func statusArguments(target: DroneAgentTmuxTarget) -> [String] {
        target.baseArguments + ["display-message", "-p", "-t", target.sessionName, "#{pane_dead}|#{pane_dead_status}|#{pane_pid}|#{pid}|#{pane_current_command}"]
    }

    func launchDetached(
        target: DroneAgentTmuxTarget, command: DroneResolvedAgentCommand,
        workingDirectory: String, columns: UInt16, rows: UInt16,
        environment: [String: String], historyLimit: Int
    ) throws {
        let inputFile = try command.standardInput.map { try DronePromptInput($0, keepName: true) }
        var invocation = command
        if let inputFile {
            guard let worker = Bundle.main.executableURL else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
            invocation = DroneResolvedAgentCommand(harnessName: command.harnessName, executable: worker.path,
                                                   arguments: ["--agent-prompt-stdin", inputFile.url.path] + command.argv,
                                                   workingDirectory: command.workingDirectory, environmentReferences: command.environmentReferences,
                                                   effectiveCaps: command.effectiveCaps)
        }
        let args = Self.launchArguments(
            target: target, command: invocation, workingDirectory: workingDirectory,
            columns: columns, rows: rows, historyLimit: historyLimit
        )
        let res = try run(arguments: args, environment: environment, outputLimit: 16 * 1_024)
        guard res.status == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: res.status) }
        if let inputFile {
            let deadline = ContinuousClock.now + .seconds(5)
            while FileManager.default.fileExists(atPath: inputFile.url.path) {
                guard ContinuousClock.now < deadline else {
                    try? terminate(target: target, environment: environment)
                    throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1)
                }
                usleep(5_000)
            }
        }
    }

    func paneStatus(target: DroneAgentTmuxTarget, environment: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        let res = try run(arguments: Self.statusArguments(target: target), environment: environment, outputLimit: 8 * 1_024)
        guard res.status == 0 else { return .init(isRunning: false, exitCode: nil, panePID: nil, currentCommand: nil) }
        let fields = String(decoding: res.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .newlines).split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
        guard fields.count == 5 else { throw DroneAgentHarnessError.tmuxCaptureFailed(status: res.status) }
        let isDead = fields[0] == "1"
        return .init(
            isRunning: !isDead, exitCode: isDead ? Int32(fields[1]) : nil,
            panePID: Int32(fields[2]), currentCommand: fields[4].isEmpty ? nil : String(fields[4]), serverPID: Int32(fields[3])
        )
    }

    func captureScrollback(
        target: DroneAgentTmuxTarget, environment: [String: String],
        preserveEscapeSequences: Bool, outputLimit: Int
    ) throws -> Data {
        let bounded = max(1_024, min(outputLimit, DroneLimits.maxAgentOutputBytesCeiling))
        let res = try run(
            arguments: Self.captureArguments(target: target, preserveEscapeSequences: preserveEscapeSequences),
            environment: environment, outputLimit: bounded
        )
        guard res.status == 0 else { throw DroneAgentHarnessError.tmuxCaptureFailed(status: res.status) }
        return res.standardOutput
    }

    func sendInput(_ data: Data, target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        guard !data.isEmpty, data.count <= DroneLimits.maxInputBytes else {
            throw DroneAgentHarnessError.invalidCommandTemplate("Input payload exceeds limits.")
        }
        let res = try run(
            arguments: target.baseArguments + ["send-keys", "-H", "-t", target.sessionName] + data.map { String(format: "%02x", $0) },
            environment: environment, outputLimit: 8 * 1_024
        )
        guard res.status == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: res.status) }
    }

    func interrupt(target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        let res = try run(arguments: target.baseArguments + ["send-keys", "-t", target.sessionName, "C-c"], environment: environment, outputLimit: 8 * 1_024)
        guard res.status == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: res.status) }
    }

    func terminate(target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        _ = try? run(arguments: target.baseArguments + ["kill-server"], environment: environment, outputLimit: 8 * 1_024)
        if let socketPath = target.socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
    }

    private func run(arguments: [String], environment: [String: String], outputLimit: Int) throws -> CommandOutput {
        let outPipe = try Self.makePipe()
        let errPipe: (read: Int32, write: Int32)
        do { errPipe = try Self.makePipe() } catch { _ = Darwin.close(outPipe.read); _ = Darwin.close(outPipe.write); throw error }
        var (outRead, outWrite, errRead, errWrite) = (outPipe.read, outPipe.write, errPipe.read, errPipe.write)
        defer { for fd in [outRead, outWrite, errRead, errWrite] where fd >= 0 { _ = Darwin.close(fd) } }
        let pid = try spawn(arguments: arguments, environment: environment, stdoutFD: outWrite, stderrFD: errWrite)
        _ = Darwin.close(outWrite); outWrite = -1; _ = Darwin.close(errWrite); errWrite = -1
        var (reaped, rawStatus): (Bool, Int32) = (false, 0)
        defer { if !reaped { _ = Darwin.kill(pid, SIGKILL); while Darwin.waitpid(pid, &rawStatus, 0) < 0, errno == EINTR {} } }
        let kq = Darwin.kqueue()
        if kq >= 0 {
            _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
            var regs: [Darwin.kevent] = [
                .init(ident: UInt(outRead), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
                .init(ident: UInt(errRead), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
                .init(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil),
            ]
            _ = kevent(kq, &regs, Int32(regs.count), nil, 0, nil)
        }
        defer { if kq >= 0 { _ = Darwin.close(kq) } }
        var (stdoutData, stderrData, stdoutEOF, stderrEOF) = (Data(), Data(), false, false)
        var scratch = [UInt8](repeating: 0, count: 8 * 1_024)
        var events = Array(repeating: Darwin.kevent(), count: 4)
        let deadline = ContinuousClock.now + .seconds(controlTimeoutSeconds)
        while true {
            if !stdoutEOF, Self.drainPipe(outRead, into: &stdoutData, scratch: &scratch, limit: outputLimit) { stdoutEOF = true; _ = Darwin.close(outRead); outRead = -1 }
            if !stderrEOF, Self.drainPipe(errRead, into: &stderrData, scratch: &scratch, limit: 8 * 1_024) { stderrEOF = true; _ = Darwin.close(errRead); errRead = -1 }
            if !reaped, Darwin.waitpid(pid, &rawStatus, WNOHANG) == pid { reaped = true }
            if reaped {
                if !stdoutEOF { _ = Self.drainPipe(outRead, into: &stdoutData, scratch: &scratch, limit: outputLimit) }
                if !stderrEOF { _ = Self.drainPipe(errRead, into: &stderrData, scratch: &scratch, limit: 8 * 1_024) }
                break
            }
            let rem = ContinuousClock.now.duration(to: deadline)
            guard rem > .zero else { _ = Darwin.kill(pid, SIGTERM); throw DroneAgentHarnessError.tmuxLaunchFailed(status: -SIGTERM) }
            if kq >= 0 {
                var spec = timespec(tv_sec: Int(clamping: rem.components.seconds), tv_nsec: Int(rem.components.attoseconds / 1_000_000_000))
                _ = kevent(kq, nil, 0, &events, Int32(events.count), &spec)
            } else {
                let waitMs = min(50, max(1, Int32(rem.components.seconds * 1_000 + rem.components.attoseconds / 1_000_000_000_000_000)))
                var pfds = [outRead, errRead].filter { $0 >= 0 }.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                _ = pfds.isEmpty ? Darwin.poll(nil, 0, waitMs) : Darwin.poll(&pfds, nfds_t(pfds.count), waitMs)
            }
        }
        let sig = rawStatus & 0x7F
        return CommandOutput(status: sig == 0 ? ((rawStatus >> 8) & 0xFF) : -sig, standardOutput: stdoutData, standardError: stderrData)
    }

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        let flags = fcntl(fds[0], F_GETFL)
        guard flags >= 0, fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) >= 0 else {
            _ = Darwin.close(fds[0]); _ = Darwin.close(fds[1]); throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1)
        }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC); _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    private static func drainPipe(_ fd: Int32, into data: inout Data, scratch: inout [UInt8], limit: Int) -> Bool {
        while true {
            let n = Darwin.read(fd, &scratch, scratch.count)
            if n > 0 {
                if data.count < limit {
                    let count = min(n, limit - data.count)
                    scratch.withUnsafeBytes { if let b = $0.baseAddress { data.append(b.assumingMemoryBound(to: UInt8.self), count: count) } }
                }
            } else if n == 0 { return true } else if errno == EINTR { continue } else { return !(errno == EAGAIN || errno == EWOULDBLOCK) }
        }
    }

    private func spawn(arguments: [String], environment: [String: String], stdoutFD: Int32, stderrFD: Int32) throws -> pid_t {
        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        defer { posix_spawnattr_destroy(&attrs) }
        var (unblocked, defaults) = (sigset_t(), sigset_t())
        sigemptyset(&unblocked); sigfillset(&defaults); sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP)
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setsigmask(&attrs, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attrs, &defaults) == 0,
              posix_spawnattr_setflags(&attrs, flags) == 0
        else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attrs)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let nullFD = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
        guard nullFD >= 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        defer { _ = Darwin.close(nullFD) }
        guard posix_spawn_file_actions_adddup2(&actions, nullFD, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderrFD, STDERR_FILENO) == 0
        else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1) }
        let argvC = ([executable] + arguments).map { strdup($0) }
        let envC = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { for p in argvC { free(p) }; for case let p? in envC { _ = memset_s(p, strlen(p), 0, strlen(p)); free(p) } }
        var (argv, envp, pid): ([UnsafeMutablePointer<CChar>?], [UnsafeMutablePointer<CChar>?], pid_t) = (argvC + [nil], envC + [nil], 0)
        let rc = executable.withCString { posix_spawn(&pid, $0, &actions, &attrs, &argv, &envp) }
        guard rc == 0 else { throw DroneAgentHarnessError.tmuxLaunchFailed(status: rc) }
        return pid
    }
}

// MARK: - Detached Agent Session Manager

enum DroneAgentSessionState: String, Codable, Equatable, Sendable {
    case running, exited, cancelled, timedOut
}

struct DroneAgentLaunchRequest: Equatable, Sendable {
    var jobId: String = UUID().uuidString; var workspaceId: String; var workingDirectory: URL
    var harnessName: String; var commandTemplate: [String]?; var templateVariables: [String: String] = [:]
    var environment: [String: String] = [:]; var environmentReferences: [String: String] = [:]
    var columns: UInt16 = 120; var rows: UInt16 = 40
    var requestedDurationSeconds: TimeInterval?; var requestedMemoryBytes: Int64?
    var requestedOutputBytes: Int?; var preserveEscapeSequences = false
    var leaseWorkspaceID: UUID? = nil
}

extension DroneAgentLaunchRequest {
    init(
        from create: DroneCreateBody, workingDirectory: URL, jobId: String = UUID().uuidString,
        templateVariables: [String: String] = [:], requestedDurationSeconds: TimeInterval? = nil,
        requestedMemoryBytes: Int64? = nil, requestedOutputBytes: Int? = nil, preserveEscapeSequences: Bool = false
    ) throws {
        guard let harness = create.harness else { throw DroneAgentHarnessError.invalidHarnessName("") }
        var merged = create.templateVariables ?? [:]
        for (key, value) in templateVariables { merged[key] = value }
        self.init(
            jobId: jobId, workspaceId: create.effectiveWorkspaceId, workingDirectory: workingDirectory,
            harnessName: harness, commandTemplate: create.commandTemplate, templateVariables: merged,
            environment: create.environment, environmentReferences: create.envReferences ?? [:],
            columns: create.columns, rows: create.rows, requestedDurationSeconds: requestedDurationSeconds,
            requestedMemoryBytes: requestedMemoryBytes, requestedOutputBytes: requestedOutputBytes,
            preserveEscapeSequences: preserveEscapeSequences, leaseWorkspaceID: create.workspaceID
        )
    }
}

struct DroneAgentSessionSnapshot: Equatable, Sendable {
    let jobId: String; let controllerID: UUID; let workspaceId: String; let harnessName: String
    let executable: String; let tmuxTarget: DroneAgentTmuxTarget
    var state: DroneAgentSessionState; var exitCode: Int32?
    let startedAt: TimeInterval; let deadlineAt: TimeInterval
    var cursor: DroneAgentScrollbackCursor; var earliestCursor: DroneAgentScrollbackCursor; var outputTruncated: Bool
}

/// Coordinates agent grant validation, command resolution, independent agent
/// quota reservation, event-driven native raw-PTY (or opt-in legacy `tmux`)
/// lifecycle, secret-scrubbed scrollback capture, and offset-based resume.
actor DroneAgentSessionManager {
    struct SessionRecord {
        var snapshot: DroneAgentSessionSnapshot; let controlEnvironment: [String: String]
        let preserveEscapeSequences: Bool; var finishedAt: TimeInterval?
        var scrollback: DroneAgentScrollbackBuffer; let streamingScrubber: DroneActiveStreamingScrubber?
        var programStatus = DroneOSCInterceptor()
        var resumeVerifier: DroneProgramResumeVerifier?
        let resumeSessionID: DroneSessionID?
        var resumeRegistration: DronePTYProgramResume?
        var scheduledStatus: Task<Void, Never>?
        var quotaReleased: Bool
        mutating func syncSnapshotFromBuffer() {
            snapshot.cursor = scrollback.cursor; snapshot.earliestCursor = scrollback.earliestCursor
            snapshot.outputTruncated = scrollback.outputTruncated
        }
    }

    private(set) var registry: DroneAgentHarnessRegistry; let quotaGate: DroneAgentQuotaGate
    let tmux: (any DroneAgentTmuxControlling)?; private let socketPrefix: String
    private let socketDirectory: URL?; private let historyLimit: Int; private let maxRetainedFinishedSessions: Int
    let resumeHooks: DroneProgramResumeHooks?
    let outputScrubber: (@Sendable (Data) -> Data)?
    let scrubberRegistry: DroneActiveSecretScrubberRegistry?; let now: @Sendable () -> TimeInterval
    var sessions: [String: SessionRecord] = [:]
    var statusSink: (@Sendable (String, UUID, DroneProgramStatusSnapshot) async -> Void)?
    var nativeSessions: [String: DroneAgentNativePTYSession] = [:]
    var outputWaiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    var exitWaiters: [String: [UUID: CheckedContinuation<DroneAgentSessionState?, Never>]] = [:]
    private var launchingJobIDs = Set<String>()
    var refreshTasks: [String: Task<Void, any Error>] = [:]
    nonisolated var usesPollingBackend: Bool { tmux != nil }

    init(
        registry: DroneAgentHarnessRegistry, quotaGate: DroneAgentQuotaGate,
        tmux: (any DroneAgentTmuxControlling)? = nil, socketPrefix: String = "blau-agent",
        socketDirectory: URL? = nil, historyLimit: Int = DroneAgentTmuxRunner.defaultHistoryLimit,
        maxRetainedFinishedSessions: Int = 64, outputScrubber: (@Sendable (Data) -> Data)? = nil,
        scrubberRegistry: DroneActiveSecretScrubberRegistry? = nil, resumeHooks: DroneProgramResumeHooks? = nil,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) throws {
        guard Self.isValidSocketPrefix(socketPrefix) else { throw DroneAgentHarnessError.invalidTmuxSocketName(socketPrefix) }
        self.registry = registry; self.quotaGate = quotaGate; self.tmux = tmux; self.socketPrefix = socketPrefix
        self.socketDirectory = socketDirectory?.standardizedFileURL.resolvingSymlinksInPath()
        self.historyLimit = max(1_000, min(DroneAgentTmuxRunner.maxHistoryLimit, historyLimit))
        self.maxRetainedFinishedSessions = max(1, maxRetainedFinishedSessions)
        self.resumeHooks = resumeHooks
        self.outputScrubber = outputScrubber; self.scrubberRegistry = scrubberRegistry; self.now = now
    }

    func replaceRegistry(_ replacement: DroneAgentHarnessRegistry) async throws {
        try await quotaGate.updateCaps(replacement.defaultCaps)
        registry = replacement
    }

    /// Launches a configured harness detached inside an isolated `tmux` server.
    /// `resolvedSecrets` are injected transiently into `envp` at spawn time
    /// only — never stored on session records, argv, or disk.
    func launch(
        _ request: DroneAgentLaunchRequest, grant: DroneAgentGrantContext,
        resolvedSecrets: [String: String] = [:]
    ) async throws -> DroneAgentSessionSnapshot {
        let currentTime = now()
        try grant.requireAgentGrant(now: currentTime)
        guard DroneAgentQuotaGate.isValidJobID(request.jobId) else { throw DroneAgentHarnessError.jobNotFound(request.jobId) }
        guard request.columns > 0, request.rows > 0, request.columns <= DroneLimits.maxTerminalColumns,
              request.rows <= DroneLimits.maxTerminalRows
        else { throw DroneAgentHarnessError.invalidCommandTemplate("Terminal dimensions exceed bounds.") }
        do {
            try DroneToolValidation.validate(workspaceId: request.workspaceId)
            try DroneAuthorization.validateEnvironment(request.environment)
        } catch { throw DroneAgentHarnessError.invalidCommandTemplate("Launch request failed validation.") }
        try Self.validateResolvedSecrets(resolvedSecrets, declaredReferences: request.environmentReferences)
        guard sessions[request.jobId] == nil, !launchingJobIDs.contains(request.jobId) else {
            throw DroneAgentHarnessError.duplicateJobID(request.jobId)
        }
        let resolved = try registry.resolveCommand(
            harnessName: request.harnessName, commandTemplate: request.commandTemplate,
            variables: request.templateVariables, workingDirectory: request.workingDirectory,
            environmentReferences: request.environmentReferences, grant: grant, now: currentTime
        )
        guard let canonicalDir = resolved.workingDirectory else {
            throw DroneAgentHarnessError.invalidWorkspaceDirectory(request.workingDirectory.path)
        }
        let target = try makeTmuxTarget(for: request.jobId)
        launchingJobIDs.insert(request.jobId)
        defer { launchingJobIDs.remove(request.jobId) }
        let lease = try await quotaGate.acquire(
            jobId: request.jobId, controllerID: grant.controllerID, harnessName: resolved.harnessName,
            grant: grant, requestedDurationSeconds: request.requestedDurationSeconds,
            requestedMemoryBytes: request.requestedMemoryBytes, requestedOutputBytes: request.requestedOutputBytes,
            harnessCaps: resolved.effectiveCaps
        )
        let controlEnv = Self.baseControlEnvironment(requested: request.environment)
        var launchEnv = controlEnv
        for (key, value) in resolvedSecrets { launchEnv[key] = value }
        let resumeVerifier = tmux == nil && resumeHooks != nil ? DroneProgramResumeVerifier() : nil
        var registration: DronePTYProgramResume?
        if let resumeVerifier, let resumeHooks {
            let id = DroneSessionID(rawValue: UUID(uuidString: request.jobId) ?? UUID())
            registration = DronePTYProgramResume(session: id, token: resumeVerifier.token, hooks: resumeHooks,
                                                context: .init(workspace: request.workingDirectory.path, searchPath: launchEnv["PATH"] ?? "", agentWorkspaceID: request.leaseWorkspaceID))
            launchEnv["OSC7577_TOKEN"] = resumeVerifier.token
        }
        let launchEnvironment = launchEnv
        var nativePTY: DronePTY?
        do {
            if let tmuxBackend = tmux {
                let history = historyLimit
                try await DroneProcessWorkerPool.io.runAsync {
                    try tmuxBackend.launchDetached(
                        target: target, command: resolved, workingDirectory: canonicalDir,
                        columns: request.columns, rows: request.rows, environment: launchEnvironment, historyLimit: history
                    )
                }
            } else {
                nativePTY = try await launchNativeRawPTY(
                    jobId: request.jobId, command: resolved, workingDirectory: canonicalDir,
                    columns: request.columns, rows: request.rows, launchEnvironment: launchEnvironment
                )
            }
        } catch { _ = await quotaGate.release(jobId: request.jobId); throw error }
        let snap = DroneAgentSessionSnapshot(
            jobId: request.jobId, controllerID: grant.controllerID, workspaceId: request.workspaceId,
            harnessName: resolved.harnessName, executable: resolved.executable, tmuxTarget: target,
            state: .running, exitCode: nil, startedAt: lease.startedAt, deadlineAt: lease.deadlineAt,
            cursor: .zero, earliestCursor: .zero, outputTruncated: false
        )
        sessions[request.jobId] = SessionRecord(
            snapshot: snap, controlEnvironment: controlEnv, preserveEscapeSequences: request.preserveEscapeSequences,
            finishedAt: nil, scrollback: DroneAgentScrollbackBuffer(maxOutputBytes: lease.maxOutputBytes),
            streamingScrubber: scrubberRegistry?.makeStreamingSession(), resumeVerifier: resumeVerifier, resumeSessionID: registration?.session, resumeRegistration: registration, quotaReleased: false
        )
        if let nativePTY { attachNativePTY(nativePTY, to: request.jobId, deadlineSeconds: lease.maxDurationSeconds) }
        evictOldestFinishedIfNeeded(); return snap
    }

    func refreshAndReadScrollback(
        jobId: String, controllerID: UUID, grant: DroneAgentGrantContext,
        afterByteOffset: UInt64, maxBytes: Int = DroneLimits.maxOutputChunkBytes
    ) async throws -> DroneAgentScrollbackReadResult {
        try await readAfterRefresh(jobId: jobId, controllerID: controllerID, grant: grant) {
            try $0.read(afterByteOffset: afterByteOffset, maxBytes: maxBytes)
        }
    }

    func refreshAndReadScrollback(
        jobId: String, controllerID: UUID, grant: DroneAgentGrantContext,
        afterLineOffset: UInt64, maxBytes: Int = DroneLimits.maxOutputChunkBytes
    ) async throws -> DroneAgentScrollbackReadResult {
        try await readAfterRefresh(jobId: jobId, controllerID: controllerID, grant: grant) {
            try $0.read(afterLineOffset: afterLineOffset, maxBytes: maxBytes)
        }
    }

    func sendInput(_ data: Data, jobId: String, controllerID: UUID, grant: DroneAgentGrantContext) async throws {
        try requireOwnedGrant(grant, controllerID: controllerID)
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        guard record.snapshot.state == .running else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        if let tmuxBackend = tmux {
            let (target, env) = (record.snapshot.tmuxTarget, record.controlEnvironment)
            try await DroneProcessWorkerPool.io.runAsync { try tmuxBackend.sendInput(data, target: target, environment: env) }
        } else { try sendNativeInput(data, jobId: jobId) }
    }

    func snapshot(jobId: String, controllerID: UUID) throws -> DroneAgentSessionSnapshot {
        try ownedSession(jobId: jobId, controllerID: controllerID).snapshot
    }

    func cancel(jobId: String, controllerID: UUID) async throws -> DroneAgentSessionSnapshot {
        _ = try ownedSession(jobId: jobId, controllerID: controllerID)
        await finalizeRunningSession(jobId: jobId, terminalState: .cancelled, captureFinalOutput: true)
        return try ownedSession(jobId: jobId, controllerID: controllerID).snapshot
    }

    func close(jobId: String, controllerID: UUID) async throws {
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        sessions.removeValue(forKey: jobId); refreshTasks.removeValue(forKey: jobId)
        if let tmuxBackend = tmux {
            let (target, env) = (record.snapshot.tmuxTarget, record.controlEnvironment)
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.terminate(target: target, environment: env) }
        } else { await closeNativeSession(jobId: jobId) }
        if !record.quotaReleased { _ = await quotaGate.release(jobId: jobId) }
        if let resumeID = record.resumeSessionID { try await resumeHooks?.retire(resumeID, controllerID) }
    }

    func enforceDeadlines() async -> [String] {
        var timedOut: [String] = []
        for jobId in await quotaGate.expiredJobIDs() {
            if sessions[jobId]?.snapshot.state == .running {
                await finalizeRunningSession(jobId: jobId, terminalState: .timedOut, captureFinalOutput: true)
                timedOut.append(jobId)
            } else { _ = await quotaGate.release(jobId: jobId) }
        }
        return timedOut
    }

    func revokeController(_ controllerID: UUID) async -> [String] {
        let owned = sessions.values.filter { $0.snapshot.controllerID == controllerID }.map(\.snapshot.jobId).sorted()
        for jobId in owned where sessions[jobId]?.snapshot.state == .running {
            await finalizeRunningSession(jobId: jobId, terminalState: .cancelled, captureFinalOutput: false)
        }
        _ = await quotaGate.releaseAll(forController: controllerID); return owned
    }

    private func readAfterRefresh(
        jobId: String, controllerID: UUID, grant: DroneAgentGrantContext,
        reader: (DroneAgentScrollbackBuffer) throws -> DroneAgentScrollbackChunk
    ) async throws -> DroneAgentScrollbackReadResult {
        try requireOwnedGrant(grant, controllerID: controllerID)
        try await refreshSession(jobId: jobId, controllerID: controllerID)
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        return DroneAgentScrollbackReadResult(chunk: try reader(record.scrollback), snapshot: record.snapshot)
    }

    func requireOwnedGrant(_ grant: DroneAgentGrantContext, controllerID: UUID) throws {
        try grant.requireAgentGrant(now: now())
        guard grant.controllerID == controllerID else { throw DroneAgentHarnessError.agentGrantRequired }
    }
    func ownedSession(jobId: String, controllerID: UUID) throws -> SessionRecord {
        guard let record = sessions[jobId] else { throw DroneAgentHarnessError.jobNotFound(jobId) }
        guard record.snapshot.controllerID == controllerID else { throw DroneAgentHarnessError.agentGrantRequired }
        return record
    }
    func makeTmuxTarget(for jobId: String) throws -> DroneAgentTmuxTarget {
        let digest = SHA256.hash(data: Data(jobId.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let socketName = "\(socketPrefix)-\(digest)"
        let socketPath: String? = try socketDirectory.map {
            let candidate = $0.appendingPathComponent("\(socketName).sock").path
            guard candidate.utf8.count < 104 else { throw DroneAgentHarnessError.invalidTmuxSocketName(candidate) }
            return candidate
        }
        return DroneAgentTmuxTarget(socketName: socketName, socketPath: socketPath, sessionName: "agent-\(digest)")
    }
    func evictOldestFinishedIfNeeded() {
        let finished = sessions.values.filter { $0.snapshot.state != .running }
            .sorted { ($0.finishedAt ?? $0.snapshot.startedAt) < ($1.finishedAt ?? $1.snapshot.startedAt) }
        guard finished.count > maxRetainedFinishedSessions else { return }
        for record in finished.prefix(finished.count - maxRetainedFinishedSessions) {
            sessions.removeValue(forKey: record.snapshot.jobId)
            if let tmuxBackend = tmux {
                let (target, env) = (record.snapshot.tmuxTarget, record.controlEnvironment)
                DroneProcessWorkerPool.io.submit { try? tmuxBackend.terminate(target: target, environment: env) }
            }
        }
    }
    private static func validateResolvedSecrets(_ secrets: [String: String], declaredReferences: [String: String]) throws {
        guard secrets.count <= DroneLimits.maxEnvironmentReferences else { throw DroneAgentHarnessError.invalidResolvedSecret("Too many secrets.") }
        for (envName, secretValue) in secrets {
            guard DroneAuthorization.isValidSecretEnvironmentName(envName), declaredReferences[envName] != nil,
                  !secretValue.utf8.contains(0), secretValue.utf8.count <= DroneLimits.maxEnvironmentValueBytes
            else { throw DroneAgentHarnessError.invalidResolvedSecret(envName) }
        }
    }
    static func baseControlEnvironment(requested: [String: String]) -> [String: String] {
        DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: requested, includeTerm: true)
    }
    private static func isValidSocketPrefix(_ prefix: String) -> Bool {
        let bytes = Array(prefix.utf8)
        return (1 ... 32).contains(bytes.count) && bytes.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
