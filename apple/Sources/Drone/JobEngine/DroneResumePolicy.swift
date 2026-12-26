import Darwin
import Foundation

enum DroneResumeTrustReason: String, Codable, CaseIterable, Error, Sendable {
    case noRule = "no_rule", programDiffers = "program_differs", programNotFound = "program_not_found"
    case programInDirectory = "program_in_dir", wrapped
    case flagNotListed = "flag_not_listed", flagValue = "flag_value", wordExcepted = "word_excepted"
    case flagsDiffer = "flags_differ", extraArgument = "extra_argument", directoryNotAllowed = "dir_not_allowed"
    case launchUnreadable = "launch_unreadable", configIncomplete = "config_incomplete"
}

struct DroneResumePolicy: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case keep, drop, refuse }
    struct Flag: Codable, Equatable, Sendable { let action: Action; var values: [String]? }
    struct Rule: Codable, Equatable, Sendable {
        let command: [String]
        var flags: [String: Flag]?
        var except: [String]?
        var directories: [String]?
    }
    var defaultsEnabled: Bool?
    var rules: [String: Rule]?
    var overrides: [String: Bool]?
    enum CodingKeys: String, CodingKey { case defaultsEnabled = "defaults_enabled", rules, overrides }

    static let builtIn: [String: Rule] = {
        let skipped = ["mcp", "init", "run", "server", "exec", "--print"]
        let common: [String: Flag] = ["--dangerously-skip-permissions": .init(action: .drop),
                                      "--model": .init(action: .keep, values: ["<name>"])]
        var rules: [String: Rule] = [:]
        for name in ["claude", "cursor-agent", "agent", "agy", "grok", "gemini"] {
            rules[name] = Rule(command: ["--resume", "<uuid>"], flags: common, except: skipped)
        }
        rules["codex"] = Rule(command: ["resume", "<uuid>"], except: skipped)
        rules["opencode"] = Rule(command: ["--session", "<id>"], except: skipped)
        return rules
    }()

    func validate() throws {
        let error = DroneAgentHarnessError.invalidConfiguration("Invalid resume_policy rule.")
        guard (rules?.count ?? 0) <= 64, (overrides?.count ?? 0) <= 64 else { throw error }
        for (name, rule) in rules ?? [:] {
            guard Self.name(name), rule.command.count <= 32, (rule.flags?.count ?? 0) <= 64,
                  (rule.except?.count ?? 0) <= 64, (rule.directories?.count ?? 0) <= 32,
                  rule.command.allSatisfy(Self.validMatcher),
                  rule.directories?.allSatisfy({ Self.absolute($0) }) ?? true,
                  rule.except?.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true else { throw error }
            for (flag, behavior) in rule.flags ?? [:] {
                guard flag.hasPrefix("-"), flag.count > 1, !flag.contains("="), flag.utf8.count <= 128,
                      (behavior.values?.count ?? 0) <= 8, behavior.values?.allSatisfy(Self.validMatcher) ?? true else { throw error }
            }
        }
        guard overrides?.keys.allSatisfy(Self.name) ?? true else { throw error }
    }

    /// Only consume the declared number of values for each flag. A value
    /// starting with '-' is never promoted into another argument by dropping its flag.
    func reconstruct(argv: [String], directory: String, workspace: String) throws -> [String] {
        guard let executable = argv.first else { throw DroneResumeTrustReason.programNotFound }
        let program = (executable as NSString).lastPathComponent
        guard overrides?[program] != false, let rule = rules?[program] ?? (defaultsEnabled == false ? nil : Self.builtIn[program]) else {
            throw DroneResumeTrustReason.noRule
        }
        guard Self.inside(directory, workspace, allowRoot: true),
              rule.directories?.contains(where: { Self.inside(directory, $0, allowRoot: true) }) ?? true else {
            throw DroneResumeTrustReason.directoryNotAllowed
        }
        let words = Array(argv.dropFirst())
        guard !words.contains(where: { rule.except?.contains($0) == true }) else { throw DroneResumeTrustReason.wordExcepted }
        guard words.count >= rule.command.count else { throw DroneResumeTrustReason.flagsDiffer }
        var result = [executable]
        for (matcher, value) in zip(rule.command, words) {
            guard Self.matches(matcher, value) else { throw DroneResumeTrustReason.flagsDiffer }
            result.append(value)
        }
        var index = rule.command.count
        var seen: Set<String> = []
        while index < words.count {
            let flag = words[index]
            guard flag.hasPrefix("-") else { throw DroneResumeTrustReason.extraArgument }
            guard let behavior = rule.flags?[flag], behavior.action != .refuse else { throw DroneResumeTrustReason.flagNotListed }
            guard seen.insert(flag).inserted else { throw DroneResumeTrustReason.flagsDiffer }
            index += 1
            if behavior.action == .keep { result.append(flag) }
            for matcher in behavior.values ?? [] {
                guard index < words.count, Self.matches(matcher, words[index]) else { throw DroneResumeTrustReason.flagValue }
                if behavior.action == .keep { result.append(words[index]) }
                index += 1
            }
        }
        return result
    }

    /// OS arguments corroborate an authenticated report. They never create a resume command.
    func verifyLaunch(arguments: [String], report: [String], directory: String, workspace: String) throws {
        guard let program = report.first, let rule = rules?[(program as NSString).lastPathComponent]
                ?? (defaultsEnabled == false ? nil : Self.builtIn[(program as NSString).lastPathComponent]) else {
            throw DroneResumeTrustReason.noRule
        }
        if arguments.contains(where: { rule.except?.contains($0) == true }) { throw DroneResumeTrustReason.wordExcepted }
        let prefix = Array(report.dropFirst().prefix(rule.command.count))
        let launched = arguments.starts(with: prefix) ? [program] + arguments : [program] + prefix + arguments
        guard try reconstruct(argv: launched, directory: directory, workspace: workspace) == report else {
            throw DroneResumeTrustReason.flagsDiffer
        }
    }

    private static func name(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.hasPrefix("-") && value.utf8.allSatisfy { alphanumeric($0) || [45, 46, 95].contains($0) }
    }

    private static func alphanumeric(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) }
    private static func absolute(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.utf8.contains(0) && !value.split(separator: "/").contains("..")
    }

    private static func validMatcher(_ pattern: String) -> Bool {
        if pattern.hasPrefix("<under:") && pattern.hasSuffix(">") { return absolute(String(pattern.dropFirst(7).dropLast())) }
        if pattern.hasPrefix("<") { return ["<id>", "<uuid>", "<name>"].contains(pattern) }
        return !pattern.isEmpty && pattern.utf8.count <= 256
    }

    private static func matches(_ matcher: String, _ value: String) -> Bool {
        switch matcher {
        case "<uuid>": return UUID(uuidString: value)?.uuidString.lowercased() == value.lowercased()
        case "<id>": return (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { alphanumeric($0) || $0 == 95 }
        case "<name>": return name(value)
        default:
            if matcher.hasPrefix("<under:") && matcher.hasSuffix(">") {
                return inside(value, String(matcher.dropFirst(7).dropLast()), allowRoot: false)
            }
            return value == matcher
        }
    }

    static func inside(_ path: String, _ directory: String, allowRoot: Bool) -> Bool {
        guard absolute(path), absolute(directory), let path = canonical(path), let directory = canonical(directory) else { return false }
        return (allowRoot && path == directory) || (path != directory && path.hasPrefix(directory == "/" ? "/" : directory + "/"))
    }

    static func canonical(_ value: String) -> String? {
        guard absolute(value), let path = realpath(value, nil) else { return nil }
        defer { free(path) }
        return String(validatingCString: path)
    }
}

extension DroneAgentHarnessConfigFile {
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        resourceCaps = try c.decodeIfPresent(DroneAgentResourceCaps.self, forKey: .resourceCaps)
        searchPaths = try c.decodeIfPresent([String].self, forKey: .searchPaths)
        resumePolicy = try c.decodeIfPresent(DroneResumePolicy.self, forKey: .resumePolicy)
        harnesses = try c.decodeIfPresent([DroneAgentHarnessDefinition].self, forKey: .harnesses) ?? []
    }
}
