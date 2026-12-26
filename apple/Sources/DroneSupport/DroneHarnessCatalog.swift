import Foundation

public enum DroneKnownHarness: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case cursorCLI = "cursor-cli"
    case antigravityCLI = "antigravity-cli"
    case grokBuild = "grok-build"
    case opencode = "opencode"
    case kimi

    public struct Entry: Sendable {
        public let package: String
        public let cask: Bool
        public let provider: String
        public let binaries: [String]
        public let promptCommand: String
    }

    public var entry: Entry {
        switch self {
        case .claudeCode: Entry(package: "claude-code", cask: true, provider: "Anthropic", binaries: ["claude"], promptCommand: "--print")
        case .codex: Entry(package: "codex", cask: true, provider: "OpenAI", binaries: ["codex"], promptCommand: "exec")
        case .cursorCLI: Entry(package: "cursor-cli", cask: true, provider: "Cursor", binaries: ["cursor-agent", "agent"], promptCommand: "--print")
        case .antigravityCLI: Entry(package: "antigravity-cli", cask: true, provider: "Google", binaries: ["agy"], promptCommand: "--print")
        case .grokBuild: Entry(package: "grok-build", cask: true, provider: "xAI", binaries: ["grok"], promptCommand: "--prompt")
        case .opencode: Entry(package: "opencode", cask: false, provider: "OpenCode", binaries: ["opencode"], promptCommand: "run")
        case .kimi: Entry(package: "kimi-code", cask: false, provider: "Moonshot AI", binaries: ["kimi"], promptCommand: "--prompt")
        }
    }
}

public enum DroneACPAdapters {
    public struct Pin: Sendable {
        public let name: String
        public let version: String
        public let sha512: String

        public var package: String { "@agentclientprotocol/" + name }
        public var tarball: String { "\(name)-\(version).tgz" }
        public var registryURL: String { "https://registry.npmjs.org/\(package)/-/\(tarball)" }
    }

    public static let pins = [
        Pin(name: "claude-agent-acp", version: "0.101.0", sha512: "c9YGBfdJrLcKiinRpXuDuibC+CRGqQpe9+ey/+TuuZ7ejHlVyEELbbvRkxHZN+Hf5XGecJD5i0kvP2opCseATA=="),
        Pin(name: "codex-acp", version: "2.5.0", sha512: "7e/4OhJwpvSTqsjiokoVYRV7O1XGem1CAsQgO1opmGYbRD5LvmydwDlJrldzQYO5TcPWueGzQ2Jdvyvp6l3qDw=="),
    ]

    public static let releaseDirectory = ".pilot/drone-adapters/" + pins.map { $0.version }.joined(separator: "-")
    public static let binDirectory = releaseDirectory + "/node_modules/.bin"

    public static func available(in release: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(releaseDirectory)) -> [String] {
        pins.compactMap { pin in
            let root = release.appendingPathComponent("node_modules/" + pin.package)
            let file = root.appendingPathComponent("package.json")
            guard let bytes = try? Data(contentsOf: file, options: .mappedIfSafe), bytes.count <= 256 * 1024,
                  let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  fields["name"] as? String == pin.package, fields["version"] as? String == pin.version else { return nil }
            let executable = release.appendingPathComponent("node_modules/.bin/" + pin.name).resolvingSymlinksInPath()
            guard executable.path.hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path + "/"),
                  FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
            return pin.name
        }
    }
}
