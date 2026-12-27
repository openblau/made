#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Single source of truth for environment variable validation, forbidden loader/runtime
/// denylisting, and sanitized child-process base environment construction across
/// `DroneAuthorization`, `DroneKeychainSecretValidation`, `DroneSpawnEnvironmentBuilder`,
/// `DroneTerminalEngine`, `DroneAgentHarnessRegistry`, and `DroneJobEnvironment`.
public enum DroneEnvironmentPolicy {
    public static let maxEnvironmentNameBytes = 64
    public static let maxSecretReferenceNameBytes = 128
    public static let maxEnvironmentReferences = 16

    #if os(Linux)
    public static let defaultPath = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    #else
    public static let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    #endif
    public static let defaultLang = "en_US.UTF-8"
    public static let defaultTerm = "xterm-256color"
    public static let defaultColorTerm = "truecolor"

    /// Non-secret environment variables accepted in remote create/job requests.
    public static let allowedStandardEnvironmentNames: Set<String> = [
        "HOME", "LANG", "LC_ALL", "PATH", "TERM", "COLORTERM", "TMPDIR",
    ]

    /// Base environment variables that require explicit override opt-in in
    /// `DroneSpawnEnvironmentBuilder` and are never accepted as remote secret targets.
    static let protectedBaseOverrideNames: Set<String> = [
        "PATH", "LANG", "LC_ALL", "TERM", "COLORTERM",
    ]

    /// Environment variable prefixes that are always forbidden as secret targets
    /// regardless of case or override lists.
    static let alwaysForbiddenPrefixes: [String] = [
        "DYLD_",
        "LD_",
        "BASH_FUNC_",
        "MALLOC_",
    ]

    /// Environment variable names that are always forbidden as secret targets
    /// regardless of case or override lists, including loader/shell/runtime
    /// code-injection vectors and Rex's reserved `OSC7577_TOKEN`.
    static let alwaysForbiddenNames: Set<String> = [
        "HOME", "USER", "LOGNAME", "TMPDIR",
        "SHELL", "SHELLOPTS", "PS4", "IFS", "ENV", "BASH_ENV", "ZDOTDIR", "CDPATH",
        "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EXTERNAL_DIFF",
        "GIT_ASKPASS", "SSH_ASKPASS", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
        "NODE_OPTIONS",
        "PYTHONSTARTUP", "PYTHONPATH", "PYTHONHOME",
        "RUBYOPT", "RUBYLIB",
        "PERL5OPT", "PERL5LIB",
        "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS",
        "OPENSSL_CONF", "GCONV_PATH",
        "OSC7577_TOKEN",
    ]

    /// Complete set of environment variable names forbidden for secret injection.
    static let forbiddenSecretEnvironmentNames: Set<String> = alwaysForbiddenNames.union(
        allowedStandardEnvironmentNames
    )

    /// Validates `^[A-Za-z_][A-Za-z0-9_]*$` (or uppercase-only when `allowLowercase == false`).
    static func isValidEnvironmentVariableIdentifier(
        _ name: String,
        maxBytes: Int = maxEnvironmentNameBytes,
        allowLowercase: Bool = true
    ) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty,
              bytes.count <= maxBytes,
              let first = bytes.first,
              isASCIIStartByte(first, allowLowercase: allowLowercase)
        else { return false }
        return bytes.allSatisfy { isASCIIIdentifierByte($0, allowLowercase: allowLowercase) }
    }

    /// Returns `true` when `name` matches any always-forbidden name or prefix (case-insensitive).
    static func isAlwaysForbiddenEnvironmentVariableName(_ name: String) -> Bool {
        let normalized = name.uppercased()
        if alwaysForbiddenNames.contains(normalized) { return true }
        return alwaysForbiddenPrefixes.contains { normalized.hasPrefix($0) }
    }

    /// Returns `true` when `name` is a protected base environment variable (case-insensitive).
    static func isProtectedBaseEnvironmentVariableName(_ name: String) -> Bool {
        protectedBaseOverrideNames.contains(name.uppercased())
    }

    /// Validates a target environment variable name for remote/Keychain secret binding:
    /// strict uppercase POSIX identifier, not in the standard allowlist, and not forbidden.
    public static func isValidSecretEnvironmentVariableName(
        _ name: String,
        maxBytes: Int = maxEnvironmentNameBytes
    ) -> Bool {
        guard isValidEnvironmentVariableIdentifier(name, maxBytes: maxBytes, allowLowercase: false) else {
            return false
        }
        guard !allowedStandardEnvironmentNames.contains(name),
              !isProtectedBaseEnvironmentVariableName(name),
              !isAlwaysForbiddenEnvironmentVariableName(name)
        else { return false }
        return true
    }

    /// Validates a Keychain secret reference identifier (`^[A-Za-z0-9][A-Za-z0-9._-]*$`, no `..`).
    public static func isValidSecretReferenceName(
        _ reference: String,
        maxBytes: Int = maxSecretReferenceNameBytes
    ) -> Bool {
        let bytes = Array(reference.utf8)
        guard !bytes.isEmpty,
              bytes.count <= maxBytes,
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !reference.contains("..")
        else { return false }
        return bytes.allSatisfy {
            isASCIIAlphaNum($0) || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F
        }
    }

    static func workspaceUUID(_ key: String) -> UUID {
        if let id = UUID(uuidString: key) { return id }
        var bytes = Array(SHA256.hash(data: Data(("Drone workspace ID v1/" + key).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 15) | 128
        bytes[8] = (bytes[8] & 63) | 128
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    public static func terminalContext(session: UUID, kind: String = "term", workspace: String?, host: String, release: URL?, path: String?) -> [String: String] {
        var context = ["DRONE_SESSION": kind + ":" + session.uuidString.lowercased(), "DRONE_HOST": host]
        if let workspace { context["DRONE_WORKSPACE"] = workspace }
        #if os(Linux)
        let defaultCurrent = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(".local/share/blau-drone/current")
        #else
        let defaultCurrent = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support/app.blau.drone/current")
        #endif
        let current = release ?? defaultCurrent
        let directory = current.resolvingSymlinksInPath()
        if FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("drone").path) {
            context["DRONE_BIN_DIR"] = directory.path
            context["PATH"] = ([directory.path] + (path ?? "/usr/bin:/bin").split(separator: ":").map(String.init).filter { $0 != directory.path }).joined(separator: ":")
        }
        return context
    }

    static func configureBrowser(
        in environment: inout [String: String],
        bin: String?,
        requested: [String: String] = [:],
        workerEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let existing = [environment["BROWSER"], requested["BROWSER"], workerEnvironment["BROWSER"]]
            .compactMap { $0 }.first { !$0.isEmpty }
        if let existing {
            environment["BROWSER"] = existing
        } else if environment["DRONE_BROWSER"] != "off",
                  requested["DRONE_BROWSER"] != "off",
                  workerEnvironment["DRONE_BROWSER"] != "off",
                  let bin, FileManager.default.isExecutableFile(atPath: bin + "/drone-open") {
            environment["BROWSER"] = "drone-open"
        }
    }

    /// Builds a minimal, sanitized child-process base environment without inheriting
    /// ambient daemon variables (never leaking `OSC7577_TOKEN`, loader vars, or secrets),
    /// merging only allowlisted standard variables from `requested`.
    public static func sanitizedBaseEnvironment(
        requested: [String: String],
        includeTerm: Bool = false,
        includeColorTerm: Bool = false,
        includeTemporaryDirectory: Bool = false
    ) -> [String: String] {
        var environment: [String: String] = [
            "HOME": NSHomeDirectory(),
            "LANG": defaultLang,
            "PATH": defaultPath,
        ]
        if includeTerm {
            environment["TERM"] = defaultTerm
        }
        if includeColorTerm {
            environment["COLORTERM"] = defaultColorTerm
        }
        if includeTemporaryDirectory {
            environment["TMPDIR"] = FileManager.default.temporaryDirectory.path
        }
        for (name, value) in requested where allowedStandardEnvironmentNames.contains(name)
            && !value.utf8.contains(0) {
            environment[name] = value
        }
        return environment
    }

    private static func isASCIIStartByte(_ byte: UInt8, allowLowercase: Bool) -> Bool {
        (0x41 ... 0x5A).contains(byte)
            || (allowLowercase && (0x61 ... 0x7A).contains(byte))
            || byte == 0x5F
    }

    private static func isASCIIIdentifierByte(_ byte: UInt8, allowLowercase: Bool) -> Bool {
        isASCIIStartByte(byte, allowLowercase: allowLowercase) || (0x30 ... 0x39).contains(byte)
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte)
            || (0x41 ... 0x5A).contains(byte)
            || (0x61 ... 0x7A).contains(byte)
    }
}

enum DroneTerminalBackendMode: String, Codable, Equatable, Sendable {
    case rawPTY = "raw_pty"
    case legacyTmux = "legacy_tmux"

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> DroneTerminalBackendMode {
        let raw = environment["BLAU_DRONE_TERMINAL_BACKEND"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if raw == "tmux" || raw == "legacy_tmux" || raw == "v1" {
            return .legacyTmux
        }
        return .rawPTY
    }
}

/// Web links requested by a paired shell are kept in memory only.
enum DroneBrowserURL {
    static func web(_ text: String) -> URL? {
        guard !text.isEmpty, text.utf8.count <= 8192, !text.contains("\\"),
              text.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) && !$0.properties.isDefaultIgnorableCodePoint }),
              let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return parts.url
    }

    static func callback(in url: URL) -> URL? {
        let names: Set<String> = ["redirect_uri", "callback", "return_to"]
        guard let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let callbacks = values.filter { names.contains($0.name.lowercased()) }.compactMap { $0.value.flatMap(web) }
        return callbacks.first { ["localhost", "127.0.0.1", "::1", "[::1]"].contains($0.host?.lowercased() ?? "") }
    }

    /// Returns a log-safe origin summary (`scheme://host[:port]`) with all path,
    /// query parameters, fragments, and OAuth tokens stripped.
    static func redactedSummary(_ url: URL) -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return "<redacted>" }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = parts.port { return "\(scheme)://\(formattedHost):\(port)" }
        return "\(scheme)://\(formattedHost)"
    }
}
