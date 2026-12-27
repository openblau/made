import Darwin
import Foundation

struct LocalServer: Identifiable, Hashable, Sendable {
    let port: Int
    let name: String

    // Identity is per-project, not per-port. Two dev servers can legitimately
    // resolve to the same port (several Next apps that all default to 3000, or
    // wrangler apps before their dev.port is read), and keying identity on the
    // bare port made SwiftUI's `ForEach(id:)` collapse them into one card shown
    // N times. Name + port keeps colliding servers distinct in the list.
    var id: String { "\(name)@\(port)" }
    var url: URL { URL(string: "http://localhost:\(port)")! }
    var displayURL: String { "localhost:\(port)" }
}

struct DroneDevServer: Hashable, Sendable {
    let host: UUID, name: String, listener: DroneSessionPort
    var id: String { host.uuidString + "/" + listener.sessionID.uuidString + "/" + listener.bindFamily + "/" + String(listener.port) }

}

/// Per-workspace cache of discovered dev servers, shared by the New Tab
/// launcher and the browser start page. A known workspace shows its list
/// immediately; a scan runs only when nothing is cached or the cached list is
/// older than `refreshInterval`, and concurrent requests share one scan.
@Observable @MainActor
final class LocalServerCatalog {
    static let shared = LocalServerCatalog()
    static let refreshInterval: Duration = .seconds(60)
    /// Bounded so long sessions across many workspaces don't grow without limit.
    static let maximumWorkspaces = 32

    private struct RemoteBindingKey: Hashable {
        let pane: UUID
        let session: UUID
    }

    private struct RemoteBinding {
        let host: UUID, session: UUID, root: String, hostName: String
        var listeners: [DroneSessionPort]
    }
    private var remoteBindings: [RemoteBindingKey: RemoteBinding] = [:]

    func register(pane: UUID, host: UUID, session: UUID, root: String, hostName: String) {
        remoteBindings[RemoteBindingKey(pane: pane, session: session)] = RemoteBinding(
            host: host, session: session, root: Self.normalizeRoot(root), hostName: hostName, listeners: []
        )
    }

    func unregister(pane: UUID) {
        for key in Array(remoteBindings.keys) where key.pane == pane {
            remoteBindings.removeValue(forKey: key)
        }
    }

    func unregister(pane: UUID, session: UUID) {
        remoteBindings.removeValue(forKey: RemoteBindingKey(pane: pane, session: session))
    }

    func clearPorts(host: UUID) {
        for (key, binding) in remoteBindings where binding.host == host {
            remoteBindings[key]?.listeners = []
        }
    }

    func updatePorts(host: UUID, session: UUID, listeners: [DroneSessionPort]) {
        for (key, binding) in remoteBindings where binding.host == host && binding.session == session {
            remoteBindings[key]?.listeners = listeners
        }
    }

    func droneServers(root: String?) -> [DroneDevServer] {
        let normalized = root.map(Self.normalizeRoot)
        let rows = remoteBindings.values.filter { $0.root == normalized }.flatMap { binding in
            binding.listeners.map { DroneDevServer(host: binding.host, name: binding.hostName, listener: $0) }
        }
        return Set(rows).sorted { ($0.name, $0.listener.port, $0.id) < ($1.name, $1.listener.port, $1.id) }
    }

    private static func normalizeRoot(_ path: String) -> String {
        path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    private struct Entry {
        var servers: [LocalServer]
        var scannedAt: ContinuousClock.Instant
        var rootMtime: TimeInterval?
    }
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<[LocalServer], Never>] = [:]
    private let scanner: @Sendable (String) async -> [LocalServer]
    private let now: () -> ContinuousClock.Instant

    init(
        scanner: @escaping @Sendable (String) async -> [LocalServer] = { await LocalServerScanner.scan(rootPath: $0) },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.scanner = scanner
        self.now = now
    }

    /// The last list found for this workspace, or nil if it was never scanned.
    func cached(rootPath: String) -> [LocalServer]? { entries[rootPath]?.servers }

    /// True when the workspace was never scanned, its root directory mtime
    /// changed, or its list is stale.
    func needsRefresh(rootPath: String) -> Bool {
        guard let entry = entries[rootPath] else { return true }
        if now() - entry.scannedAt >= Self.refreshInterval { return true }
        if let cachedMtime = entry.rootMtime,
           let currentMtime = Self.directoryMtime(rootPath),
           currentMtime != cachedMtime {
            return true
        }
        return false
    }

    /// Scans the workspace (sharing an in-flight scan) and caches the result.
    func refresh(rootPath: String) async -> [LocalServer] {
        if let running = inFlight[rootPath] { return await running.value }
        let scan = scanner
        let mtimeBefore = Self.directoryMtime(rootPath)
        let task = Task { await scan(rootPath) }
        inFlight[rootPath] = task
        let found = await task.value
        inFlight[rootPath] = nil
        entries[rootPath] = Entry(servers: found, scannedAt: now(), rootMtime: mtimeBefore)
        if entries.count > Self.maximumWorkspaces,
           let oldest = entries.min(by: { $0.value.scannedAt < $1.value.scannedAt })?.key {
            entries[oldest] = nil
        }
        return found
    }

    private static func directoryMtime(_ path: String) -> TimeInterval? {
        guard !path.isEmpty else { return nil }
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    /// The cached list when fresh, otherwise a new scan.
    func servers(rootPath: String) async -> [LocalServer] {
        if !needsRefresh(rootPath: rootPath), let cached = cached(rootPath: rootPath) { return cached }
        return await refresh(rootPath: rootPath)
    }
}

// LocalServerScanner — best-effort discovery of dev-server candidates for a
// workspace. Scans the project tree for `package.json`, framework configs,
// and `.env*` files; pulls out an explicit port when present and otherwise
// falls back to the framework's default (Next: 3000, Vite: 5173, etc.).
//
// Only candidates are returned — liveness is determined separately by
// `LocalServerProbe`.
enum LocalServerScanner {
    private static let maxDepth = 4
    private static let maxConfigFileBytes = 1_048_576

    private static let ignoredDirectories: Set<String> = [
        "node_modules", ".git", "dist", "build", "target", ".next", ".nuxt",
        ".svelte-kit", "vendor", "DerivedData", ".build", "Pods", "out",
        ".turbo", ".cache", "coverage", ".vercel"
    ]
    private static let scriptRunners: Set<String> = ["bun", "npm", "pnpm", "yarn", "npx"]
    private static let envTrimCharacters = CharacterSet(charactersIn: "\"' ")

    // swiftlint:disable force_try
    private static let portFlagRegex = try! NSRegularExpression(pattern: #"(?:--port|-p)[\s=]+(\d+)"#)
    private static let wranglerTOMLPortRegex = try! NSRegularExpression(
        pattern: #"\[dev\][^\[]*?\bport\s*=\s*(\d+)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let wranglerJSONPortRegex = try! NSRegularExpression(
        pattern: #""dev"\s*:\s*\{[^}]*?"port"\s*:\s*(\d+)"#,
        options: [.dotMatchesLineSeparators]
    )
    // swiftlint:enable force_try

    static func scan(rootPath: String) async -> [LocalServer] {
        guard !rootPath.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            collect(rootPath: rootPath)
        }.value
    }

    private struct DiscoveredConfig {
        let path: String
        let directoryPath: String
        let directoryName: String
        let fileName: String
        let isPackageJSON: Bool
    }

    private static func collect(rootPath: String) -> [LocalServer] {
        let configFiles = collectConfigFiles(atRootPath: rootPath).sorted { lhs, rhs in
            // package.json wins over .env at the same project folder.
            if lhs.isPackageJSON != rhs.isPackageJSON { return lhs.isPackageJSON }
            return lhs.path < rhs.path
        }

        // Dedupe by project folder so two Next.js apps that both default to
        // 3000 both surface — port collisions are real and worth showing.
        var byProject: [String: LocalServer] = [:]
        byProject.reserveCapacity(configFiles.count)
        for config in configFiles {
            if byProject[config.directoryPath] != nil { continue }
            guard let server = parse(config) else { continue }
            byProject[config.directoryPath] = server
        }
        return byProject.values.sorted {
            if $0.port != $1.port { return $0.port < $1.port }
            return $0.name < $1.name
        }
    }

    // MARK: - Tree walk

    private static func collectConfigFiles(atRootPath rootPath: String) -> [DiscoveredConfig] {
        let normalizedRoot = rootPath.hasSuffix("/") && rootPath.count > 1
            ? String(rootPath.dropLast())
            : rootPath
        let rootName = (normalizedRoot as NSString).lastPathComponent
        var result: [DiscoveredConfig] = []
        var queue: [(path: String, name: String, depth: Int)] = [(normalizedRoot, rootName, 0)]
        queue.reserveCapacity(128)
        var head = 0

        while head < queue.count {
            let (dirPath, dirName, depth) = queue[head]
            head += 1
            guard let dir = Darwin.opendir(dirPath) else { continue }
            defer { Darwin.closedir(dir) }

            let canDescend = depth < maxDepth
            while let entryPtr = Darwin.readdir(dir) {
                let entry = entryPtr.pointee
                let nameLength = Int(entry.d_namlen)
                guard nameLength > 0 else { continue }

                // Skip "." and ".." without allocating a Swift String.
                let name = withUnsafePointer(to: entry.d_name) { ptr -> String? in
                    let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
                    if raw[0] == 0x2E {
                        if nameLength == 1 { return nil }
                        if nameLength == 2, raw[1] == 0x2E { return nil }
                    }
                    let buffer = UnsafeBufferPointer(start: raw, count: nameLength)
                    return String(decoding: buffer, as: UTF8.self)
                }
                guard let name else { continue }

                let dType = Int32(entry.d_type)
                let isDir: Bool
                if dType == DT_DIR {
                    isDir = true
                } else if dType == DT_REG {
                    isDir = false
                } else if dType == DT_LNK {
                    // Never follow symlinks when walking workspaces (prevents loops and escapes).
                    continue
                } else if dType == DT_UNKNOWN {
                    var st = stat()
                    let fullPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                    guard Darwin.lstat(fullPath, &st) == 0 else { continue }
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFLNK { continue }
                    isDir = (mode == S_IFDIR)
                } else {
                    continue
                }

                if isDir {
                    if canDescend,
                       !ignoredDirectories.contains(name),
                       !name.hasPrefix(".") || name == ".env" {
                        let fullPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                        queue.append((fullPath, name, depth + 1))
                    }
                } else if name == "package.json" || name.hasPrefix(".env") {
                    let fullPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                    result.append(DiscoveredConfig(
                        path: fullPath,
                        directoryPath: dirPath,
                        directoryName: dirName,
                        fileName: name,
                        isPackageJSON: name == "package.json"
                    ))
                }
            }
        }
        return result
    }

    // MARK: - Per-file parsers

    private static func readBoundedFile(atPath path: String) -> Data? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= maxConfigFileBytes else {
            return nil
        }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    private static func parse(_ config: DiscoveredConfig) -> LocalServer? {
        if config.isPackageJSON {
            return parsePackageJSON(atPath: config.path, directoryPath: config.directoryPath, folderName: config.directoryName)
        }
        if config.fileName.hasPrefix(".env") {
            return parseEnv(atPath: config.path, fallbackName: config.directoryName)
        }
        return nil
    }

    private static func parsePackageJSON(atPath path: String, directoryPath: String, folderName: String) -> LocalServer? {
        guard let data = readBoundedFile(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let projectName = displayName(
            packageName: json["name"] as? String,
            folder: folderName
        )
        let scripts = json["scripts"] as? [String: String] ?? [:]
        let rawScript = scripts["dev"] ?? scripts["start"] ?? scripts["serve"] ?? ""
        let scriptValue = resolveScriptIndirection(rawScript, scripts: scripts)

        if let port = extractPort(fromScript: scriptValue) {
            return LocalServer(port: port, name: projectName)
        }
        // Wrangler-based dev (Cloudflare Workers, including OpenNext / `next`
        // apps run via `wrangler dev`): the real port is wrangler's [dev].port,
        // not a framework default. Read it before `inferFrameworkPort`, else the
        // `next` dependency masks every wrangler app as 3000 and they collapse
        // onto the same port. Wrangler's own fallback is 8787 when unset.
        if scriptValue.range(of: "wrangler", options: .caseInsensitive) != nil {
            let port = wranglerDevPort(inDirectoryPath: directoryPath) ?? 8787
            return LocalServer(port: port, name: projectName)
        }
        if let port = inferFrameworkPort(script: scriptValue, packageJSON: json) {
            return LocalServer(port: port, name: projectName)
        }
        return nil
    }

    // Reads `[dev].port` from a sibling wrangler config (wrangler.jsonc, .json,
    // or .toml). jsonc permits comments and trailing commas, so a tolerant
    // regex is more robust here than JSONSerialization. Matches `dev.port`
    // specifically — not the adjacent `inspector_port` (the `"port"` /
    // `\bport` anchors exclude the `_port` suffix).
    private static func wranglerDevPort(inDirectoryPath directoryPath: String) -> Int? {
        let candidates = ["wrangler.jsonc", "wrangler.json", "wrangler.toml"]
        for name in candidates {
            let filePath = directoryPath == "/" ? "/\(name)" : "\(directoryPath)/\(name)"
            guard let data = readBoundedFile(atPath: filePath),
                  let text = String(data: data, encoding: .utf8) else { continue }
            let regex = name.hasSuffix(".toml") ? wranglerTOMLPortRegex : wranglerJSONPortRegex
            if let port = firstCapturedInt(in: text, regex: regex) {
                return port
            }
        }
        return nil
    }

    private static func firstCapturedInt(in text: String, regex: NSRegularExpression) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[captured])
    }

    // Follows `bun run X` / `npm run X` / `pnpm run X` / `yarn X` wrappers
    // to the underlying script in the same package.json so the real -p flag
    // is visible to `extractPort`. Bounded to 5 hops to defend against
    // accidental cycles.
    private static func resolveScriptIndirection(
        _ script: String,
        scripts: [String: String],
        depth: Int = 0
    ) -> String {
        guard depth < 5, !script.isEmpty else { return script }
        let tokens = script.split(whereSeparator: { $0.isWhitespace })
        guard tokens.count >= 2 else { return script }
        guard scriptRunners.contains(String(tokens[0])) else { return script }
        let candidateIndex = tokens[1] == "run" ? 2 : 1
        guard candidateIndex < tokens.count else { return script }
        guard let next = scripts[String(tokens[candidateIndex])] else { return script }
        return resolveScriptIndirection(next, scripts: scripts, depth: depth + 1)
    }

    private static func parseEnv(atPath path: String, fallbackName: String) -> LocalServer? {
        guard let data = readBoundedFile(atPath: path),
              let content = String(data: data, encoding: .utf8) else { return nil }
        for rawLine in content.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("PORT=") || line.hasPrefix("PORT =") else { continue }
            let value = line
                .drop(while: { $0 != "=" })
                .dropFirst()
                .trimmingCharacters(in: envTrimCharacters)
            if let port = Int(value) {
                return LocalServer(port: port, name: fallbackName)
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func displayName(packageName: String?, folder: String) -> String {
        guard let raw = packageName, !raw.isEmpty else { return folder }
        // Strip @scope/ prefixes so "@blau/web" → "web"
        if raw.hasPrefix("@"), let slash = raw.firstIndex(of: "/") {
            return String(raw[raw.index(after: slash)...])
        }
        return raw
    }

    private static func extractPort(fromScript script: String) -> Int? {
        // Matches `--port 3000`, `--port=3000`, `-p 3000`, `-p=3000`.
        guard script.contains("-p") else { return nil }
        let range = NSRange(script.startIndex..., in: script)
        guard let match = portFlagRegex.firstMatch(in: script, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: script) else { return nil }
        return Int(script[r])
    }

    private static func inferFrameworkPort(script: String, packageJSON: [String: Any]) -> Int? {
        if !script.isEmpty {
            let lower = script.lowercased()
            if lower.contains("next") { return 3000 }
            if lower.contains("vite") { return 5173 }
            if lower.contains("astro") { return 4321 }
            if lower.contains("react-scripts") { return 3000 }
            if lower.contains("ng serve") || lower.contains("ng start") { return 4200 }
            if lower.contains("gatsby") { return 8000 }
            if lower.contains("nuxt") { return 3000 }
            if lower.contains("remix") { return 3000 }
        }

        let deps = (packageJSON["dependencies"] as? [String: Any]) ?? [:]
        let devDeps = (packageJSON["devDependencies"] as? [String: Any]) ?? [:]
        func has(_ pkg: String) -> Bool { deps[pkg] != nil || devDeps[pkg] != nil }
        if has("next") { return 3000 }
        if has("vite") { return 5173 }
        if has("astro") { return 4321 }
        if has("react-scripts") { return 3000 }
        if has("@angular/cli") { return 4200 }
        if has("gatsby") { return 8000 }
        if has("nuxt") || has("nuxt3") { return 3000 }
        if has("@remix-run/dev") { return 3000 }
        return nil
    }
}
