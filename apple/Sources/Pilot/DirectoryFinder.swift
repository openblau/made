import Darwin
import Foundation

/// Directory index + fuzzy search for choosing a new workspace's folder.
///
/// `start()` walks `root` (default `~/Developer`) off the main actor and
/// `setQuery(_:)` ranks the indexed directories with `FileFinder.filter`, so
/// folder search behaves like the editor's file finder. The walk skips hidden
/// entries, packages, and `FileFinder.skippedDirectories`, and stops at
/// `maxDepth` and `maxIndexedDirectories` to bound time and memory.
@MainActor
@Observable
final class DirectoryFinder {
    /// Ranked matches for the current query; empty while the query is empty.
    private(set) var results: [FileItem] = []
    /// True while the background index is being built.
    private(set) var isIndexing = false

    let root: String

    @ObservationIgnored private var index: [FileItem] = []
    @ObservationIgnored private var query = ""
    /// Last-write-wins guard so a slow filter for an old keystroke never
    /// replaces the results for a newer one.
    @ObservationIgnored private var queryGeneration = 0
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var filterTask: Task<Void, Never>?

    /// Project roots sit a few levels down (`owner/src/project`); deeper
    /// directories are source trees, not workspace destinations.
    nonisolated static let maxDepth = 6
    nonisolated static let maxIndexedDirectories = 100_000
    nonisolated static let maxResults = 50

    /// Bundle/package extensions always treated as opaque packages on macOS so
    /// we can prune them without calling LaunchServices per directory.
    private nonisolated static let knownPackageExtensions: Set<String> = [
        "app", "xcodeproj", "xcworkspace", "framework", "xcframework",
        "bundle", "dSYM", "xcassets", "appex", "playground", "doccarchive",
        "rtfd", "kext", "plugin", "xpc", "prefPane", "qlgenerator",
        "mdimporter", "saver", "scnassets", "pkg", "mpkg",
    ]
    private nonisolated static let packageKeySet: Set<URLResourceKey> = [.isPackageKey]

    init(root: String = (NSHomeDirectory() as NSString).appendingPathComponent("Developer")) {
        self.root = root
    }

    deinit {
        indexTask?.cancel()
        filterTask?.cancel()
    }

    /// Builds or refreshes the index. The previous index stays searchable until
    /// the refresh lands, and calls while a scan is running are coalesced.
    func start() {
        guard !isIndexing else { return }
        isIndexing = true
        let root = self.root
        indexTask = Task.detached(priority: .userInitiated) { [weak self] in
            let items = Self.buildIndex(root: root)
            guard !Task.isCancelled else { return }
            await self?.publishIndex(items)
        }
    }

    private func publishIndex(_ items: [FileItem]) {
        indexTask = nil
        index = items
        isIndexing = false
        refilter()
    }

    func setQuery(_ query: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        refilter()
    }

    private func refilter() {
        filterTask?.cancel()
        queryGeneration += 1
        let generation = queryGeneration
        let query = self.query
        guard !query.isEmpty else {
            filterTask = nil
            results = []
            return
        }
        let snapshot = index
        filterTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Brief debounce so a burst of keystrokes only scans once.
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return
            }
            let computed = Array(FileFinder.filter(items: snapshot, query: query).prefix(Self.maxResults))
            guard !Task.isCancelled else { return }
            await self?.publishResults(computed, generation: generation)
        }
    }

    private func publishResults(_ computed: [FileItem], generation: Int) {
        guard queryGeneration == generation else { return }
        filterTask = nil
        results = computed
    }

    // MARK: - Indexing (runs off the main actor)

    /// Lists directories under `root`, excluding `root` itself. Symlinks are not
    /// followed, so a link cycle cannot extend the walk.
    nonisolated static func buildIndex(root: String) -> [FileItem] {
        let normalizedRoot = FileFinder.normalize(root)
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        var items: [FileItem] = []
        items.reserveCapacity(256)
        var visitedEntries = 0

        // Iterative POSIX `opendir`/`readdir` walk avoids per-entry NSURL and
        // URLResourceValues allocations while never following symlinks.
        var stack: [(absPath: String, relPrefix: String, depth: Int)] = [(normalizedRoot, "", 0)]
        stack.reserveCapacity(64)

        while let current = stack.popLast() {
            if Task.isCancelled { return [] }
            guard let dir = opendir(current.absPath) else { continue }
            defer { closedir(dir) }

            let dirPrefix = current.absPath.hasSuffix("/") ? current.absPath : current.absPath + "/"
            let childDepth = current.depth + 1

            while let entryPtr = readdir(dir) {
                if visitedEntries.isMultiple(of: 256), Task.isCancelled { return [] }
                visitedEntries += 1

                let dtype = Int32(entryPtr.pointee.d_type)
                // Only directories (and unknown d_type verified via lstat) are kept.
                if dtype != DT_DIR && dtype != DT_UNKNOWN { continue }

                let nameLen = Int(entryPtr.pointee.d_namlen)
                if nameLen == 0 { continue }

                // Skip hidden entries (including `.` and `..`) before allocating a String.
                let isHidden: Bool = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { raw in
                        raw[0] == 46 // "."
                    }
                }
                if isHidden { continue }

                let name: String = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { raw in
                        String(decoding: UnsafeBufferPointer(start: raw, count: nameLen), as: UTF8.self)
                    }
                }

                if FileFinder.skippedDirectories.contains(name) { continue }

                let absolute = dirPrefix + name
                if dtype == DT_UNKNOWN {
                    var info = stat()
                    guard lstat(absolute, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                        continue
                    }
                }

                // App bundles, Xcode projects, and asset catalogs are directories on
                // disk but never a workspace destination.
                if isPackageDirectory(name: name, absolutePath: absolute) {
                    continue
                }

                let relativePath = current.relPrefix.isEmpty ? name : (current.relPrefix + name)
                items.append(FileItem(
                    path: prefix + relativePath,
                    relativePath: relativePath,
                    name: name
                ))
                if items.count >= maxIndexedDirectories { return items }

                if childDepth < maxDepth {
                    stack.append((absolute, relativePath + "/", childDepth))
                }
            }
        }
        return items
    }

    private nonisolated static func isPackageDirectory(name: String, absolutePath: String) -> Bool {
        // Nearly all source directories have no extension; only check dotted names.
        guard let dotIndex = name.lastIndex(of: ".") else { return false }
        let extStart = name.index(after: dotIndex)
        guard extStart < name.endIndex else { return false }
        let ext = String(name[extStart...])
        if knownPackageExtensions.contains(ext) { return true }
        let url = URL(fileURLWithPath: absolutePath, isDirectory: true)
        return (try? url.resourceValues(forKeys: packageKeySet).isPackage) == true
    }
}
