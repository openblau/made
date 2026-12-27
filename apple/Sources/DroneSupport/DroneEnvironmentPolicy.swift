import Foundation

/// Single source of truth for environment variable validation, forbidden loader/runtime
/// denylisting, and sanitized child-process base environment construction across
/// `DroneAuthorization`, `DroneKeychainSecretValidation`, `DroneSpawnEnvironmentBuilder`,
/// `DroneTerminalEngine`, `DroneAgentHarnessRegistry`, and `DroneJobEnvironment`.
enum DroneEnvironmentPolicy {
    static let maxEnvironmentNameBytes = 64
    static let maxSecretReferenceNameBytes = 128
    static let maxEnvironmentReferences = 16

    static let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let defaultLang = "en_US.UTF-8"
    static let defaultTerm = "xterm-256color"
    static let defaultColorTerm = "truecolor"

    /// Non-secret environment variables accepted in remote create/job requests.
    static let allowedStandardEnvironmentNames: Set<String> = [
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
    static func isValidSecretEnvironmentVariableName(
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
    static func isValidSecretReferenceName(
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

    /// Builds a minimal, sanitized child-process base environment without inheriting
    /// ambient daemon variables (never leaking `OSC7577_TOKEN`, loader vars, or secrets),
    /// merging only allowlisted standard variables from `requested`.
    static func sanitizedBaseEnvironment(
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

    /// Server-side Turn-0 context injected into Drone-backed and Pilot-hosted
    /// terminals without widening remote controller environment allowlists.
    struct Turn0Context: Equatable, Sendable {
        let sessionID: String?
        let workspace: String?
        let host: String?
        let binDirectory: String?

        init(
            sessionID: String? = nil,
            workspace: String? = nil,
            host: String? = nil,
            binDirectory: String? = nil
        ) {
            self.sessionID = sessionID
            self.workspace = workspace
            self.host = host
            self.binDirectory = binDirectory
        }
    }

    /// Injects `DRONE_SESSION`, `DRONE_WORKSPACE`, `DRONE_HOST`, `DRONE_BIN_DIR`,
    /// and prepends `DRONE_BIN_DIR` to `PATH` (deduplicated) strictly server-side.
    static func injectTurn0Context(
        _ context: Turn0Context,
        into environment: inout [String: String]
    ) {
        if let sessionID = sanitizedTurn0Value(context.sessionID) {
            environment["DRONE_SESSION"] = sessionID
        }
        if let workspace = sanitizedTurn0Value(context.workspace) {
            environment["DRONE_WORKSPACE"] = workspace
        }
        if let host = sanitizedTurn0Value(context.host) {
            environment["DRONE_HOST"] = host
        }
        if let binDirectory = sanitizedTurn0Value(context.binDirectory) {
            environment["DRONE_BIN_DIR"] = binDirectory
            let existing = environment["PATH"] ?? defaultPath
            let segments = existing
                .split(separator: ":", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { $0 != binDirectory }
            environment["PATH"] = ([binDirectory] + segments).joined(separator: ":")
        }
    }

    /// Returns `true` when a plain `--env` value attempts to pass a Keychain/secret
    /// reference token instead of using `--env-ref`.
    static func looksLikeSecretReferenceValue(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let forbiddenPrefixes = [
            "keychain:",
            "secret:",
            "secret-ref:",
            "secret_ref:",
            "env-ref:",
            "env_ref:",
            "ref:",
        ]
        return forbiddenPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func sanitizedTurn0Value(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 1_024,
              !trimmed.utf8.contains(0)
        else { return nil }
        return trimmed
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
