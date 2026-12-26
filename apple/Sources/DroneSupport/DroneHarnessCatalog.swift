import Foundation

enum DroneKnownHarness: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case cursorCLI = "cursor-cli"
    case antigravityCLI = "antigravity-cli"
    case grokBuild = "grok-build"
    case opencode = "opencode"
    case kimi

    struct Entry: Sendable {
        let package: String
        let cask: Bool
        let provider: String
        let binaries: [String]
        let promptCommand: String
    }

    var entry: Entry {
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
