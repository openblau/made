import Foundation

enum AgentStorageAgent: String, CaseIterable, Sendable {
    case gemini
    case codex
    case claude
    case cursor
    case paperclip
    case kimi
    case grok
    case windsurf
    case copilot

    var title: String {
        switch self {
        case .gemini: "Gemini / Antigravity"
        case .codex: "Codex"
        case .claude: "Claude"
        case .cursor: "Cursor"
        case .paperclip: "Paperclip"
        case .kimi: "Kimi Code"
        case .grok: "Grok"
        case .windsurf: "Windsurf / Codeium"
        case .copilot: "GitHub Copilot"
        }
    }

    var symbol: String {
        switch self {
        case .gemini: "sparkles"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .claude: "a.circle"
        case .cursor: "cursorarrow.rays"
        case .paperclip: "paperclip"
        case .kimi: "k.circle"
        case .grok: "g.circle"
        case .windsurf: "wind"
        case .copilot: "octagon"
        }
    }
}

enum AgentLogRetention: Int, CaseIterable, Sendable {
    case thirtyDays = 30
    case ninetyDays = 90
    case all = 0

    var title: String {
        switch self {
        case .thirtyDays: "Older than 30 days"
        case .ninetyDays: "Older than 90 days"
        case .all: "All except last 15 minutes"
        }
    }

    func includes(_ date: Date, now: Date) -> Bool {
        switch self {
        case .thirtyDays, .ninetyDays:
            date < now.addingTimeInterval(-TimeInterval(rawValue * 86_400))
        case .all:
            date < now.addingTimeInterval(-15 * 60)
        }
    }
}

struct AgentLogFile: Sendable, Equatable {
    let url: URL
    let byteCount: Int64
    let logicalByteCount: Int64
    let modificationDate: Date
}

struct AgentStorageSnapshot: Sendable {
    let agent: AgentStorageAgent
    var totalBytes: Int64 = 0
    var logBytes: Int64 = 0
    var sessionBytes: Int64 = 0
    var cacheBytes: Int64 = 0
    var logFileCount = 0
    var purgeableLogs: [AgentLogFile] = []
    var scannedRoots: [String] = []
    var errors: [String] = []

    var purgeableBytes: Int64 { purgeableLogs.reduce(0) { $0 + $1.byteCount } }
    var otherBytes: Int64 { max(0, totalBytes - logBytes - sessionBytes - cacheBytes) }
}

struct AgentStorageReport: Sendable {
    var snapshots: [AgentStorageSnapshot]

    static var empty: AgentStorageReport {
        AgentStorageReport(snapshots: AgentStorageAgent.allCases.map { AgentStorageSnapshot(agent: $0) })
    }

    var totalBytes: Int64 { snapshots.reduce(0) { $0 + $1.totalBytes } }
    var logBytes: Int64 { snapshots.reduce(0) { $0 + $1.logBytes } }
    var purgeableBytes: Int64 { snapshots.reduce(0) { $0 + $1.purgeableBytes } }
    var purgeableFileCount: Int { snapshots.reduce(0) { $0 + $1.purgeableLogs.count } }
}

struct AgentStoragePurgeResult: Sendable {
    var movedFiles = 0
    var movedBytes: Int64 = 0
    var skippedFiles = 0
    var errors: [String] = []
}

nonisolated struct AgentStorageScanner: Sendable {
    typealias Trasher = @Sendable (URL) throws -> Void

    private enum Category {
        case data
        case logs
        case sessions
        case caches
        case other
    }

    private struct Location: Sendable {
        let path: String
        let category: Category
    }

    private let homeDirectory: URL
    private let now: @Sendable () -> Date
    private let trash: Trasher

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: @escaping @Sendable () -> Date = Date.init,
        trash: @escaping Trasher = { url in
            _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.now = now
        self.trash = trash
    }

    @concurrent
    func scan(retention: AgentLogRetention) async -> AgentStorageReport {
        let timestamp = now()
        var report = AgentStorageReport.empty
        for index in report.snapshots.indices {
            if Task.isCancelled { break }
            report.snapshots[index] = scan(agent: report.snapshots[index].agent, retention: retention, now: timestamp)
        }
        return report
    }

    @concurrent
    func purge(_ logs: [AgentLogFile], for agent: AgentStorageAgent) async -> AgentStoragePurgeResult {
        var result = AgentStoragePurgeResult()
        let fileManager = FileManager()
        for log in logs {
            guard !Task.isCancelled else {
                result.skippedFiles += 1
                continue
            }
            do {
                guard isClassifiedLog(log.url, agent: agent) else {
                    result.skippedFiles += 1
                    continue
                }
                let currentURL = URL(fileURLWithPath: log.url.path)
                let values = try currentURL.resourceValues(forKeys: Self.resourceKeys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      Self.byteCount(values) == log.byteCount,
                      Int64(values.fileSize ?? -1) == log.logicalByteCount,
                      let modified = values.contentModificationDate,
                      abs(modified.timeIntervalSince(log.modificationDate)) < 0.001 else {
                    result.skippedFiles += 1
                    continue
                }
                guard fileManager.fileExists(atPath: currentURL.path) else {
                    result.skippedFiles += 1
                    continue
                }
                try trash(currentURL)
                guard !fileManager.fileExists(atPath: currentURL.path) else {
                    result.skippedFiles += 1
                    result.errors.append("\(log.url.lastPathComponent): The file did not move to Trash.")
                    continue
                }
                result.movedFiles += 1
                result.movedBytes += log.byteCount
            } catch {
                result.skippedFiles += 1
                result.errors.append("\(log.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result
    }

    private func scan(agent: AgentStorageAgent, retention: AgentLogRetention, now: Date) -> AgentStorageSnapshot {
        var snapshot = AgentStorageSnapshot(agent: agent)
        let fileManager = FileManager()
        for location in Self.locations[agent] ?? [] {
            if Task.isCancelled { break }
            let root = homeDirectory.appendingPathComponent(location.path, isDirectory: true).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            snapshot.scannedRoots.append(root.path)
            var directories = [(url: root, isCheckout: false)]
            while let (directory, isCheckout) = directories.popLast() {
                if Task.isCancelled { break }
                let children: [URL]
                do {
                    children = try fileManager.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: Array(Self.resourceKeys),
                        options: []
                    )
                } catch {
                    snapshot.errors.append("\(directory.lastPathComponent): \(error.localizedDescription)")
                    continue
                }
                // Agents keep worktrees here. Their logs belong to the project.
                let inCheckout = isCheckout || directory != root && children.contains { $0.lastPathComponent == ".git" }
                for url in children {
                    do {
                        let values = try url.resourceValues(forKeys: Self.resourceKeys)
                        if values.isSymbolicLink == true { continue }
                        if values.isDirectory == true {
                            directories.append((url, inCheckout))
                            continue
                        }
                        guard values.isRegularFile == true else { continue }
                        let bytes = Self.byteCount(values)
                        let relative = Self.relativePath(url, root: root)
                        let category = classify(relative, agent: agent, location: location)
                        snapshot.totalBytes += bytes
                        switch category {
                        case .logs:
                            snapshot.logBytes += bytes
                            snapshot.logFileCount += 1
                            if !inCheckout, Self.isPurgeableLog(url),
                               let modified = values.contentModificationDate,
                               retention.includes(modified, now: now) {
                                snapshot.purgeableLogs.append(AgentLogFile(
                                    url: url,
                                    byteCount: bytes,
                                    logicalByteCount: Int64(values.fileSize ?? 0),
                                    modificationDate: modified
                                ))
                            }
                        case .sessions:
                            snapshot.sessionBytes += bytes
                        case .caches:
                            snapshot.cacheBytes += bytes
                        case .data, .other:
                            break
                        }
                    } catch {
                        snapshot.errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }
        return snapshot
    }

    private func isClassifiedLog(_ url: URL, agent: AgentStorageAgent) -> Bool {
        guard Self.isPurgeableLog(url) else { return false }
        for location in Self.locations[agent] ?? [] {
            let root = homeDirectory.appendingPathComponent(location.path, isDirectory: true).standardizedFileURL
            let prefix = root.path + "/"
            guard url.standardizedFileURL.path.hasPrefix(prefix) else { continue }
            guard !Self.isInCheckout(url, root: root) else { return false }
            return classify(Self.relativePath(url, root: root), agent: agent, location: location) == .logs
        }
        return false
    }

    private func classify(_ relative: String, agent: AgentStorageAgent, location: Location) -> Category {
        if location.category != .data { return location.category }
        if Self.matches(relative, prefixes: ["credentials", "oauth", "locks"]) { return .other }
        if agent == .claude {
            if relative == "daemon.log" || location.path == ".claude" && relative.hasSuffix(".log")
                || relative.contains("/.claude/debug/") { return .logs }
            if Self.matches(relative, prefixes: ["projects", "local-agent-mode-sessions", "claude-code-sessions"]) { return .sessions }
        }
        if agent == .codex {
            if Self.matches(relative, prefixes: ["log"]) || location.path == ".codex" && relative.hasSuffix(".log")
                || relative.components(separatedBy: "/").last?.hasPrefix("logs_2.sqlite") == true { return .logs }
            if Self.matches(relative, prefixes: ["sessions", "archived_sessions", "artifact-sessions"])
                || relative.hasPrefix("thread_history_1.sqlite") { return .sessions }
        }
        if agent == .kimi {
            if relative.hasSuffix(".log") || Self.matches(relative, prefixes: ["logs"]) { return .logs }
            if Self.matches(relative, prefixes: ["sessions"]) { return .sessions }
        }
        if agent == .gemini {
            if location.path == ".gemini" && relative.hasSuffix(".log")
                || Self.matches(relative, prefixes: ["logs", "antigravity-cli/log"]) { return .logs }
            if Self.matches(relative, prefixes: ["antigravity-cli/conversations", "history", "antigravity-cli/history.jsonl"]) { return .sessions }
        }
        if agent == .cursor {
            if Self.matches(relative, prefixes: ["logs", "process-monitor"]) { return .logs }
            if location.path == ".cursor", relative.hasSuffix(".log") { return .logs }
            if Self.matches(relative, prefixes: ["chats", "acp-sessions", "AgentStores"]) { return .sessions }
        }
        if agent == .paperclip {
            if Self.matches(relative, prefixes: ["instances/default/logs", "instances/default/data/run-logs"]) { return .logs }
            if Self.matches(relative, prefixes: ["instances/default/db"]) { return .sessions }
        }
        if agent == .grok {
            if Self.matches(relative, prefixes: ["logs"])
                || !location.path.hasPrefix("Library/") && relative.hasSuffix(".log") { return .logs }
            if Self.matches(relative, prefixes: ["sessions"]) { return .sessions }
        }
        if agent == .copilot, Self.matches(relative, prefixes: ["logs"]) { return .logs }
        if Self.matches(relative, prefixes: Self.cachePrefixes) || relative.contains("/Cache/") { return .caches }
        return .other
    }

    private static func matches(_ relative: String, prefixes: [String]) -> Bool {
        prefixes.contains { relative == $0 || relative.hasPrefix($0 + "/") }
    }

    private static func relativePath(_ url: URL, root: URL) -> String {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count).drop(while: { $0 == "/" }))
    }

    /// Inside a Git checkout below `root`, such as an agent's worktree.
    private static func isInCheckout(_ url: URL, root: URL) -> Bool {
        var directory = url.standardizedFileURL.deletingLastPathComponent()
        while directory.path.hasPrefix(root.path + "/") {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return true }
            directory.deleteLastPathComponent()
        }
        return false
    }

    private static func isPurgeableLog(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        // LevelDB (browser profiles) keeps live data in files such as 000003.log.
        if name.wholeMatch(of: /[0-9]{6,}\.log/) != nil { return false }
        return name.hasSuffix(".log") || name.hasSuffix(".ndjson") || name == "unified.jsonl"
    }

    private static func byteCount(_ values: URLResourceValues) -> Int64 {
        Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey,
        .fileSizeKey,
        .contentModificationDateKey,
    ]

    private static let cachePrefixes = [
        "cache", "Cache", "Cache.noindex", "CachedData", "CachedExtensionVSIXs", "CachedProfilesData",
        "Code Cache", "GPUCache", "GraphiteDawnCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
        "tmp", "search-index", "image-upload-cache", "video-upload-cache", "antigravity-cli/cache",
        "Library/Caches", "marketplace-cache", "v8-code-cache", "link-preview-cache", "canvas-frame-cache",
    ]

    private static let locations: [AgentStorageAgent: [Location]] = [
        .claude: [
            Location(path: ".claude", category: .data),
            Location(path: ".local/share/claude", category: .data),
            Location(path: "Library/Application Support/Claude", category: .data),
            Location(path: "Library/Logs/Claude", category: .logs),
            Location(path: "Library/Caches/claude-cli-nodejs", category: .caches),
            Location(path: "Library/Caches/com.anthropic.claudefordesktop", category: .caches),
            Location(path: "Library/Caches/com.anthropic.claudefordesktop.ShipIt", category: .caches),
        ],
        .codex: [
            Location(path: ".codex", category: .data),
            Location(path: ".cache/codex-runtimes", category: .caches),
            Location(path: "Library/Application Support/Codex", category: .data),
            Location(path: "Library/Logs/com.openai.codex", category: .logs),
            Location(path: "Library/Caches/Codex", category: .caches),
            Location(path: "Library/Caches/com.openai.codex", category: .caches),
        ],
        .kimi: [
            Location(path: ".kimi-code", category: .data),
            Location(path: ".kimi", category: .data),
            Location(path: "Library/Caches/kimi-code", category: .caches),
        ],
        .gemini: [
            Location(path: ".gemini", category: .data),
            Location(path: ".antigravity", category: .data),
            Location(path: "Library/Application Support/Antigravity", category: .data),
            Location(path: "Library/Caches/antigravity", category: .caches),
        ],
        .cursor: [
            Location(path: ".cursor", category: .data),
            Location(path: ".local/share/cursor-agent", category: .data),
            Location(path: "Library/Application Support/Cursor", category: .data),
            Location(path: "Library/Caches/cursor-compile-cache", category: .caches),
        ],
        .paperclip: [Location(path: ".paperclip", category: .data)],
        .grok: [
            Location(path: ".grok", category: .data),
            Location(path: ".grokbot", category: .data),
            Location(path: ".grokbot-ios", category: .data),
            Location(path: ".grokbot-vnc", category: .data),
            Location(path: "Library/Application Support/Grok Bot", category: .data),
            Location(path: "Library/Application Support/grok-bot-computer-use", category: .data),
            Location(path: "Library/Caches/engage-grok-production-probe", category: .caches),
        ],
        .windsurf: [
            Location(path: ".windsurf", category: .data),
            Location(path: ".codeium", category: .data),
            Location(path: "Library/Application Support/Windsurf", category: .data),
            Location(path: "Library/Caches/com.exafunction.windsurf", category: .caches),
        ],
        .copilot: [
            Location(path: ".copilot", category: .data),
            Location(path: "Library/Caches/copilot", category: .caches),
        ],
    ]
}
