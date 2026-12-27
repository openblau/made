import Darwin
import Foundation

/// Discovers, parses, and deduplicates local agent-CLI usage logs:
///
/// - Claude Code transcripts under `~/.claude/projects` (or
///   `$CLAUDE_CONFIG_DIR/projects`),
/// - Codex rollouts under `~/.codex/sessions` and
///   `~/.codex/archived_sessions` (or `$CODEX_HOME`),
/// - Grok session updates under `~/.grok/sessions` (or `$GROK_HOME`),
/// - Kimi wire logs under `~/.kimi-code` and `~/.kimi`
///   (or `$KIMI_DATA_DIR`),
/// - Antigravity CLI transcripts under `~/.gemini/antigravity-cli/brain` and
///   Gemini CLI chats under `~/.gemini/tmp` (or `$GEMINI_CLI_HOME/.gemini`).
///
/// The corpus is large (thousands of files, gigabytes of append-only logs),
/// so files parse in parallel off the main actor. The cache retains file
/// identity, complete-line offsets, trailing bytes, and provider state:
/// unchanged files do no parsing and safe appends read only their new bytes.
/// The cache persists to disk (versioned, written off the load path), giving
/// relaunches the same behavior. The logs are untrusted input: files stream
/// with bounded lines, malformed lines are skipped, and no single bad file
/// fails a load. The persisted cache gets the same treatment on restore.
actor AgenticUsageLoader {
    struct Source: Sendable {
        let provider: AgenticProvider
        let rootDirectory: URL
        let fileName: String?
        let requiredAncestor: String?
        let childFilePath: String?

        init(
            provider: AgenticProvider,
            rootDirectory: URL,
            fileName: String? = nil,
            requiredAncestor: String? = nil,
            childFilePath: String? = nil
        ) {
            self.provider = provider
            self.rootDirectory = rootDirectory
            self.fileName = fileName
            self.requiredAncestor = requiredAncestor
            self.childFilePath = childFilePath
        }
    }

    struct LoadResult: Sendable {
        let records: [AgenticUsageRecord]
        let fileCount: Int
        let unreadableFileCount: Int
        var skippedLineCount: Int = 0
        var parsedByteCount: Int = 0
        var changed: Bool = true
    }

    enum LoadError: Error, LocalizedError {
        case directoryUnreadable(path: String)

        var errorDescription: String? {
            switch self {
            case .directoryUnreadable(let path):
                return "Can't read \(path). Check that Pilot has access to your home folder."
            }
        }
    }

    struct FileIdentity: Codable, Equatable, Hashable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    fileprivate struct FileJob: Sendable {
        let path: String
        let provider: AgenticProvider
        let identity: FileIdentity?
        let size: Int
        let modificationDate: Date
        var scope = ""
    }

    fileprivate struct ResumedDelta: Sendable {
        let size: Int
        let modificationDate: Date
        let committedOffset: Int
        let trailingLine: Data
        let trailingLineIsOversized: Bool
        let trailingLineNeedsWarning: Bool
        let codex: CodexState
        let deltaCommittedRecords: [AgenticUsageRecord]
        let committedSkippedLineCount: Int
        let trailingRecords: [AgenticUsageRecord]
        let trailingSkippedLineCount: Int
    }

    fileprivate enum OutcomePayload: Sendable {
        case unreadable
        case full(CacheEntry)
        case resumed(ResumedDelta)
    }

    fileprivate struct ParseOutcome: Sendable {
        let job: FileJob
        let payload: OutcomePayload
        var parsedByteCount: Int = 0
    }

    struct CacheEntry: Codable, Sendable {
        let provider: AgenticProvider
        let identity: FileIdentity?
        var size: Int
        var modificationDate: Date
        var committedOffset: Int
        var trailingLine: Data
        var trailingLineIsOversized: Bool
        var trailingLineNeedsWarning: Bool
        var codex: CodexState
        var records: [AgenticUsageRecord]
        var skippedLineCount: Int
        var trailingRecords: [AgenticUsageRecord]
        var trailingSkippedLineCount: Int

        var totalSkippedLineCount: Int { skippedLineCount + trailingSkippedLineCount }
        var totalRecordCount: Int { records.count + trailingRecords.count }

        var isValid: Bool {
            guard size >= 0, committedOffset >= 0, committedOffset <= size,
                  trailingLine.count <= AgenticUsageLoader.maxLineBytes,
                  skippedLineCount >= 0, (0...1).contains(trailingSkippedLineCount) else { return false }
            let trailingByteCount = size - committedOffset
            if trailingLineIsOversized {
                return trailingLine.isEmpty && trailingByteCount > AgenticUsageLoader.maxLineBytes
            }
            return trailingLine.count == trailingByteCount
        }

        private func hasCompatibleIdentity(with job: FileJob) -> Bool {
            guard let identity, let jobIdentity = job.identity else { return false }
            return provider == job.provider && identity == jobIdentity
        }

        fileprivate func matchesUnchanged(_ job: FileJob) -> Bool {
            isValid && hasCompatibleIdentity(with: job) && size == job.size
                && modificationDate == job.modificationDate
        }

        fileprivate func canResume(_ job: FileJob) -> Bool {
            isValid && hasCompatibleIdentity(with: job) && job.size > size
        }

        fileprivate mutating func applyResumed(_ delta: ResumedDelta) {
            size = delta.size
            modificationDate = delta.modificationDate
            committedOffset = delta.committedOffset
            trailingLine = delta.trailingLine
            trailingLineIsOversized = delta.trailingLineIsOversized
            trailingLineNeedsWarning = delta.trailingLineNeedsWarning
            codex = delta.codex
            if !delta.deltaCommittedRecords.isEmpty {
                records.append(contentsOf: delta.deltaCommittedRecords)
            }
            skippedLineCount = delta.committedSkippedLineCount
            trailingRecords = delta.trailingRecords
            trailingSkippedLineCount = delta.trailingSkippedLineCount
        }
    }

    fileprivate struct ResumeSeed: Sendable {
        let size: Int
        let committedOffset: Int
        let trailingLine: Data
        let trailingLineIsOversized: Bool
        let trailingLineNeedsWarning: Bool
        let codex: CodexState
        let skippedLineCount: Int
    }

    static let maxLineBytes = 16 * 1024 * 1024
    fileprivate static let minLineBytes = 24

    private let sources: [Source]
    private let cacheURL: URL?
    private var cache: [String: CacheEntry] = [:]
    private var restoredPersistedCache = false
    private var cacheDirty = false
    private var saveTask: Task<Void, Never>?
    private var saveGeneration = 0
    private var nextSaveAllowedAt: ContinuousClock.Instant?
    private var lastRecords: [AgenticUsageRecord]?
    private var lastDedupBest: [String: (timestamp: Date, outputTokens: Int)]?
    private var willMerge: (@Sendable () -> Void)?

    init(sources: [Source] = AgenticUsageLoader.defaultSources(), cacheURL: URL? = nil) {
        self.sources = sources
        self.cacheURL = cacheURL
    }

    func setWillMergeHook(_ hook: (@Sendable () -> Void)?) {
        willMerge = hook
    }

    nonisolated static func defaultSources(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [Source] {
        func dir(_ variable: String, default defaultPath: String) -> URL {
            if let override = environment[variable], !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true)
            }
            return home.appendingPathComponent(defaultPath, isDirectory: true)
        }
        let codexHome = dir("CODEX_HOME", default: ".codex")
        let geminiCLIHome = environment["GEMINI_CLI_HOME"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        } ?? home
        return [
            Source(provider: .claude, rootDirectory: dir("CLAUDE_CONFIG_DIR", default: ".claude").appendingPathComponent("projects", isDirectory: true)),
            Source(provider: .codex, rootDirectory: codexHome.appendingPathComponent("sessions", isDirectory: true)),
            Source(provider: .codex, rootDirectory: codexHome.appendingPathComponent("archived_sessions", isDirectory: true)),
            Source(provider: .grok, rootDirectory: dir("GROK_HOME", default: ".grok").appendingPathComponent("sessions", isDirectory: true), fileName: "updates.jsonl"),
            Source(provider: .kimi, rootDirectory: dir("KIMI_DATA_DIR", default: ".kimi-code"), fileName: "wire.jsonl"),
            Source(provider: .kimi, rootDirectory: home.appendingPathComponent(".kimi", isDirectory: true), fileName: "wire.jsonl"),
            Source(provider: .gemini, rootDirectory: home.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true), childFilePath: ".system_generated/logs/transcript.jsonl"),
            Source(provider: .gemini, rootDirectory: geminiCLIHome.appendingPathComponent(".gemini/tmp", isDirectory: true), requiredAncestor: "chats"),
        ]
    }

    // MARK: - Loading

    func load(onProgress: (@Sendable (_ scanned: Int, _ total: Int) -> Void)? = nil) async throws -> LoadResult {
        restorePersistedCacheIfNeeded()
        var files = try await discoverFiles()
        guard !files.isEmpty else {
            try Task.checkCancellation()
            if !cache.isEmpty {
                cache = [:]
                cacheDirty = true
                scheduleCacheSave()
            }
            lastRecords = nil
            lastDedupBest = nil
            return LoadResult(records: [], fileCount: 0, unreadableFileCount: 0)
        }

        // Partition unchanged vs pending; pass lightweight ResumeSeeds so detached tasks
        // never retain or CoW-copy `entry.records` (16k+ structs).
        var pending: [(job: FileJob, seed: ResumeSeed?)] = []
        var cachedCount = 0
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if let entry = cache[file.path] {
                if entry.matchesUnchanged(file) {
                    cachedCount += 1
                } else if entry.canResume(file) {
                    let seed = ResumeSeed(
                        size: entry.size,
                        committedOffset: entry.committedOffset,
                        trailingLine: entry.trailingLine,
                        trailingLineIsOversized: entry.trailingLineIsOversized,
                        trailingLineNeedsWarning: entry.trailingLineNeedsWarning,
                        codex: entry.codex,
                        skippedLineCount: entry.skippedLineCount
                    )
                    pending.append((file, seed))
                } else {
                    pending.append((file, nil))
                }
            } else {
                pending.append((file, nil))
            }
        }
        onProgress?(cachedCount, files.count)

        // Zero-allocation fast path when every discovered file is unchanged and none were deleted.
        if pending.isEmpty, cache.count == files.count, let lastRecords {
            var skipped = 0
            for entry in cache.values { skipped += entry.totalSkippedLineCount }
            return LoadResult(
                records: lastRecords, fileCount: files.count,
                unreadableFileCount: 0, skippedLineCount: skipped, parsedByteCount: 0, changed: false
            )
        }

        files.sort { $0.path < $1.path }

        let outcomes = try await Self.parseFiles(
            pending,
            alreadyScanned: cachedCount,
            total: files.count,
            onProgress: onProgress
        )
        try Task.checkCancellation()

        // Fast unchanged check when nothing parsed and no files were deleted.
        let livePaths = Set(files.map(\.path))
        let droppedDeletedFiles = cache.keys.contains { !livePaths.contains($0) }
        if outcomes.isEmpty, !droppedDeletedFiles, let lastRecords {
            var skipped = 0
            for entry in cache.values { skipped += entry.totalSkippedLineCount }
            return LoadResult(
                records: lastRecords, fileCount: files.count,
                unreadableFileCount: 0, skippedLineCount: skipped, parsedByteCount: 0, changed: false
            )
        }

        // Inspect outcomes to see whether records changed and whether delta-only merge applies.
        var unreadableCount = 0
        var cacheChanged = false
        var recordsChanged = false
        var parsedByteCount = 0
        var canDeltaMerge = lastRecords != nil && !droppedDeletedFiles
        var deltaCount = 0
        let lastFilePath = files.last?.path

        for (index, outcome) in outcomes.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            parsedByteCount += outcome.parsedByteCount
            switch outcome.payload {
            case .unreadable:
                unreadableCount += 1
                if let previous = cache[outcome.job.path] {
                    cacheChanged = true
                    if previous.totalRecordCount > 0 { recordsChanged = true }
                    canDeltaMerge = false
                }
            case .full(let entry):
                cacheChanged = true
                if let previous = cache[outcome.job.path] {
                    canDeltaMerge = false
                    if previous.records != entry.records || previous.trailingRecords != entry.trailingRecords {
                        recordsChanged = true
                    }
                } else if entry.totalRecordCount > 0 {
                    recordsChanged = true
                    deltaCount += entry.totalRecordCount
                    if files.count > 1 && outcome.job.path != lastFilePath { canDeltaMerge = false }
                }
            case .resumed(let delta):
                cacheChanged = true
                let prevTrailing = cache[outcome.job.path]?.trailingRecords ?? []
                if !delta.deltaCommittedRecords.isEmpty || prevTrailing != delta.trailingRecords {
                    recordsChanged = true
                }
                if !prevTrailing.isEmpty {
                    canDeltaMerge = false
                } else {
                    deltaCount += delta.deltaCommittedRecords.count + delta.trailingRecords.count
                }
            }
        }
        if deltaCount > 4_096 { canDeltaMerge = false }

        // If records didn't change and no files were dropped, commit metadata-only cache updates.
        if !recordsChanged, !droppedDeletedFiles, let lastRecords {
            commitCacheUpdates(outcomes: outcomes, livePaths: livePaths, droppedDeletedFiles: false)
            if cacheChanged { cacheDirty = true }
            scheduleCacheSave()
            var skippedLineCount = 0
            for entry in cache.values { skippedLineCount += entry.totalSkippedLineCount }
            return LoadResult(
                records: lastRecords, fileCount: files.count, unreadableFileCount: unreadableCount,
                skippedLineCount: skippedLineCount, parsedByteCount: parsedByteCount, changed: false
            )
        }

        // Try delta-only merge (O(Δ log N)) before falling back to full rebuild.
        if canDeltaMerge {
            let existing = lastRecords ?? []
            var dedupBest = try lastDedupBest ?? Self.buildDedupIndex(from: existing)
            if Self.canSafelyDeltaMerge(
                outcomes: outcomes,
                existingRecords: existing,
                dedupBest: dedupBest,
                filesCount: files.count,
                lastFilePath: lastFilePath
            ) {
                willMerge?()
                try Task.checkCancellation()
                // Move actor-owned buffers out before mutating so refcount stays 1 (no 65k CoW copy).
                var merged = lastRecords ?? []
                lastRecords = nil
                lastDedupBest = nil
                applyDeltaMerge(outcomes: outcomes, into: &merged, dedupBest: &dedupBest)
                commitCacheUpdates(outcomes: outcomes, livePaths: livePaths, droppedDeletedFiles: false)
                lastRecords = merged
                lastDedupBest = dedupBest
                if cacheChanged { cacheDirty = true }
                scheduleCacheSave()
                var skippedLineCount = 0
                for entry in cache.values { skippedLineCount += entry.totalSkippedLineCount }
                return LoadResult(
                    records: merged, fileCount: files.count, unreadableFileCount: unreadableCount,
                    skippedLineCount: skippedLineCount, parsedByteCount: parsedByteCount
                )
            }
        }

        return try fullRebuild(
            files: files,
            outcomes: outcomes,
            livePaths: livePaths,
            droppedDeletedFiles: droppedDeletedFiles,
            cacheChanged: cacheChanged,
            unreadableCount: unreadableCount,
            parsedByteCount: parsedByteCount
        )
    }

    private func fullRebuild(
        files: [FileJob],
        outcomes: [ParseOutcome],
        livePaths: Set<String>,
        droppedDeletedFiles: Bool,
        cacheChanged: Bool,
        unreadableCount: Int,
        parsedByteCount: Int
    ) throws -> LoadResult {
        var nextCache = cache
        for (index, outcome) in outcomes.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            switch outcome.payload {
            case .unreadable: nextCache.removeValue(forKey: outcome.job.path)
            case .full(let entry): nextCache[outcome.job.path] = entry
            case .resumed(let delta): nextCache[outcome.job.path]?.applyResumed(delta)
            }
        }
        if droppedDeletedFiles {
            nextCache = nextCache.filter { livePaths.contains($0.key) }
        }
        var skippedLineCount = 0
        var totalCapacity = 0
        for entry in nextCache.values {
            totalCapacity += entry.totalRecordCount
            skippedLineCount += entry.totalSkippedLineCount
        }
        willMerge?()
        try Task.checkCancellation()
        var indexByKey = [String: Int](minimumCapacity: totalCapacity / 2)
        var records: [AgenticUsageRecord] = []
        records.reserveCapacity(totalCapacity)
        var seenCount = 0
        @inline(__always)
        func ingest(_ record: AgenticUsageRecord) {
            guard let key = record.dedupKey else {
                records.append(record)
                return
            }
            if let existingIdx = indexByKey[key] {
                if record.outputTokens > records[existingIdx].outputTokens {
                    records[existingIdx] = record
                }
            } else {
                indexByKey[key] = records.count
                records.append(record)
            }
        }
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            if let entry = nextCache[file.path] {
                for rec in entry.records {
                    seenCount &+= 1
                    if seenCount.isMultiple(of: 4096) { try Task.checkCancellation() }
                    ingest(rec)
                }
                for rec in entry.trailingRecords { ingest(rec) }
            }
        }
        try Task.checkCancellation()
        try Self.sortRecords(&records)
        try Task.checkCancellation()

        cache = nextCache
        if cacheChanged || droppedDeletedFiles { cacheDirty = true }
        scheduleCacheSave()
        lastRecords = records
        lastDedupBest = nil
        return LoadResult(
            records: records,
            fileCount: files.count,
            unreadableFileCount: unreadableCount,
            skippedLineCount: skippedLineCount,
            parsedByteCount: parsedByteCount
        )
    }

    private func commitCacheUpdates(outcomes: [ParseOutcome], livePaths: Set<String>, droppedDeletedFiles: Bool) {
        for outcome in outcomes {
            switch outcome.payload {
            case .unreadable:
                cache.removeValue(forKey: outcome.job.path)
            case .full(let entry):
                cache[outcome.job.path] = entry
            case .resumed(let delta):
                cache[outcome.job.path]?.applyResumed(delta)
            }
        }
        if droppedDeletedFiles {
            cache = cache.filter { livePaths.contains($0.key) }
        }
    }

    private nonisolated static func canSafelyDeltaMerge(
        outcomes: [ParseOutcome],
        existingRecords: [AgenticUsageRecord],
        dedupBest: [String: (timestamp: Date, outputTokens: Int)],
        filesCount: Int,
        lastFilePath: String?
    ) -> Bool {
        guard filesCount > 1 else { return true }
        for outcome in outcomes {
            if outcome.job.path == lastFilePath { continue }
            let newRecords: [AgenticUsageRecord]
            switch outcome.payload {
            case .resumed(let delta): newRecords = delta.deltaCommittedRecords + delta.trailingRecords
            case .full(let entry): newRecords = entry.records + entry.trailingRecords
            case .unreadable: return false
            }
            for rec in newRecords {
                if let key = rec.dedupKey,
                   let existing = dedupBest[key],
                   existing.outputTokens == rec.outputTokens {
                    // Path order breaks equal-outputTokens ties in fullRebuild.
                    return false
                }
                let idx = upperBound(existingRecords, timestamp: rec.timestamp)
                if idx > 0 && existingRecords[idx - 1].timestamp == rec.timestamp {
                    return false
                }
            }
        }
        return true
    }

    private func applyDeltaMerge(
        outcomes: [ParseOutcome],
        into records: inout [AgenticUsageRecord],
        dedupBest: inout [String: (timestamp: Date, outputTokens: Int)]
    ) {
        // Process in stable path order.
        let ordered = outcomes.count <= 1 ? outcomes : outcomes.sorted { $0.job.path < $1.job.path }
        for outcome in ordered {
            switch outcome.payload {
            case .resumed(let delta):
                for rec in delta.deltaCommittedRecords {
                    insertDeltaRecord(rec, into: &records, dedupBest: &dedupBest)
                }
                for rec in delta.trailingRecords {
                    insertDeltaRecord(rec, into: &records, dedupBest: &dedupBest)
                }
            case .full(let entry):
                for rec in entry.records {
                    insertDeltaRecord(rec, into: &records, dedupBest: &dedupBest)
                }
                for rec in entry.trailingRecords {
                    insertDeltaRecord(rec, into: &records, dedupBest: &dedupBest)
                }
            case .unreadable:
                break
            }
        }
    }

    private func insertDeltaRecord(
        _ record: AgenticUsageRecord,
        into records: inout [AgenticUsageRecord],
        dedupBest: inout [String: (timestamp: Date, outputTokens: Int)]
    ) {
        if let key = record.dedupKey {
            if let existing = dedupBest[key] {
                guard record.outputTokens > existing.outputTokens else { return }
                let lo = Self.lowerBound(records, timestamp: existing.timestamp)
                var scan = lo
                while scan < records.count && records[scan].timestamp == existing.timestamp {
                    if records[scan].dedupKey == key {
                        if record.timestamp == existing.timestamp {
                            records[scan] = record
                            dedupBest[key] = (record.timestamp, record.outputTokens)
                            return
                        }
                        records.remove(at: scan)
                        break
                    }
                    scan += 1
                }
            }
            dedupBest[key] = (record.timestamp, record.outputTokens)
        }
        if let last = records.last, record.timestamp >= last.timestamp {
            records.append(record)
        } else {
            let idx = Self.upperBound(records, timestamp: record.timestamp)
            records.insert(record, at: idx)
        }
    }

    private nonisolated static func lowerBound(_ records: [AgenticUsageRecord], timestamp: Date) -> Int {
        var lo = 0
        var hi = records.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if records[mid].timestamp < timestamp { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private nonisolated static func upperBound(_ records: [AgenticUsageRecord], timestamp: Date) -> Int {
        var lo = 0
        var hi = records.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if records[mid].timestamp <= timestamp { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: - Disk cache

    struct PersistedCache: Codable, Sendable {
        let version: Int
        let entries: [String: CacheEntry]
    }

    fileprivate static let persistedCacheVersion = 2
    fileprivate static let maxPersistedCacheBytes = 256 * 1024 * 1024
    fileprivate static let maxPersistedRecordCount = 5_000_000

    nonisolated static func defaultCacheURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.blau.pilot/agentic-usage-cache.json")
    }

    private func restorePersistedCacheIfNeeded() {
        guard !restoredPersistedCache else { return }
        restoredPersistedCache = true
        guard let cacheURL else { return }
        var st = stat()
        guard lstat(cacheURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= Self.maxPersistedCacheBytes,
              let data = try? Data(contentsOf: cacheURL) else { return }

        let persisted: PersistedCache
        if UsageBinaryCache.hasMagicHeader(data) {
            guard let decoded = UsageBinaryCache.decode(
                data,
                expectedVersion: Self.persistedCacheVersion,
                maxRecords: Self.maxPersistedRecordCount
            ) else { return }
            persisted = decoded
        } else {
            guard let decoded = try? JSONDecoder().decode(PersistedCache.self, from: data) else { return }
            persisted = decoded
        }

        guard persisted.version == Self.persistedCacheVersion,
              persisted.entries.values.allSatisfy(\.isValid),
              persisted.entries.values.reduce(0, { $0 + $1.totalRecordCount }) <= Self.maxPersistedRecordCount
        else { return }
        cache = persisted.entries
    }

    private static let cacheSaveDebounce: Duration = .seconds(5 * 60)

    private func scheduleCacheSave() {
        guard cacheDirty, let cacheURL else { return }
        cacheDirty = false
        saveGeneration += 1
        let generation = saveGeneration
        let previous = saveTask
        previous?.cancel()
        let snapshot = PersistedCache(version: Self.persistedCacheVersion, entries: cache)
        let deadline = nextSaveAllowedAt ?? ContinuousClock.now
        saveTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard await self?.isCurrentSave(generation) == true else { return }
            Self.writePersistedCache(snapshot, to: cacheURL)
            await self?.noteCacheSaveLanded()
        }
    }

    private func isCurrentSave(_ generation: Int) -> Bool { generation == saveGeneration }
    private func noteCacheSaveLanded() { nextSaveAllowedAt = ContinuousClock.now + Self.cacheSaveDebounce }

    func flushCacheWrites() async {
        saveTask?.cancel()
        await saveTask?.value
    }

    private nonisolated static func writePersistedCache(_ snapshot: PersistedCache, to url: URL) {
        guard let data = UsageBinaryCache.encode(snapshot, maxBytes: maxPersistedCacheBytes),
              data.count <= maxPersistedCacheBytes else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = url
        try? url.setResourceValues(values)
    }
}

// MARK: - Discovery, Parsing & Deduplication

extension AgenticUsageLoader {
    // MARK: - Discovery (Fast POSIX opendir/readdir + lstat)

    fileprivate func discoverFiles() async throws -> [FileJob] {
        if sources.count <= 1 {
            var jobs: [FileJob] = []
            var seenIdentities: Set<FileIdentity> = []
            for source in sources {
                try Self.discoverFiles(in: source, into: &jobs, seenIdentities: &seenIdentities)
            }
            return jobs
        }
        let sources = self.sources
        let perSource = try await withThrowingTaskGroup(of: (Int, [FileJob]).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    var local: [FileJob] = []
                    var localSeen: Set<FileIdentity> = []
                    try Self.discoverFiles(in: source, into: &local, seenIdentities: &localSeen)
                    return (index, local)
                }
            }
            var buckets = Array(repeating: [FileJob](), count: sources.count)
            for try await (index, local) in group {
                buckets[index] = local
            }
            return buckets
        }
        var total = 0
        for b in perSource { total += b.count }
        var jobs: [FileJob] = []
        jobs.reserveCapacity(total)
        var seenIdentities = Set<FileIdentity>(minimumCapacity: total)
        for bucket in perSource {
            for job in bucket {
                if let id = job.identity, !seenIdentities.insert(id).inserted { continue }
                jobs.append(job)
            }
        }
        return jobs
    }

    private nonisolated static func discoverFiles(
        in source: Source,
        into jobs: inout [FileJob],
        seenIdentities: inout Set<FileIdentity>
    ) throws {
        let rawRootPath = source.rootDirectory.path
        let rootPath = rawRootPath.count > 1 && rawRootPath.hasSuffix("/")
            ? String(rawRootPath.dropLast()) : rawRootPath
        guard let rootDir = opendir(rootPath) else {
            let err = errno
            if err == ENOENT || err == ENOTDIR { return }
            throw LoadError.directoryUnreadable(path: rawRootPath)
        }
        if let childFilePath = source.childFilePath {
            defer { closedir(rootDir) }
            try discoverChildFiles(
                rootDir: rootDir,
                rootPath: rootPath,
                provider: source.provider,
                relativePath: childFilePath,
                into: &jobs,
                seenIdentities: &seenIdentities
            )
            return
        }
        closedir(rootDir)
        try walkDirectory(
            rootPath: rootPath,
            source: source,
            into: &jobs,
            seenIdentities: &seenIdentities
        )
    }

    private nonisolated static func discoverChildFiles(
        rootDir: UnsafeMutablePointer<DIR>,
        rootPath: String,
        provider: AgenticProvider,
        relativePath: String,
        into jobs: inout [FileJob],
        seenIdentities: inout Set<FileIdentity>
    ) throws {
        var visited = 0
        while let ent = readdir(rootDir) {
            visited &+= 1
            if visited.isMultiple(of: 256) { try Task.checkCancellation() }
            let dType = ent.pointee.d_type
            if dType == DT_REG || dType == DT_LNK { continue }
            guard let name = Self.nonHiddenEntryName(ent) else { continue }
            let childDir = rootPath + "/" + name
            if dType != DT_DIR {
                var dirSt = stat()
                guard lstat(childDir, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else { continue }
            }
            let filePath = childDir + "/" + relativePath
            Self.appendJobIfRegularFile(
                path: filePath,
                provider: provider,
                scope: name,
                into: &jobs,
                seenIdentities: &seenIdentities
            )
        }
        try Task.checkCancellation()
    }

    private nonisolated static func walkDirectory(
        rootPath: String,
        source: Source,
        into jobs: inout [FileJob],
        seenIdentities: inout Set<FileIdentity>
    ) throws {
        let requiredAncestor = source.requiredAncestor
        let targetFileName = source.fileName
        var stack: [(path: String, hasAncestor: Bool)] = [(rootPath, requiredAncestor == nil)]
        var visited = 0

        while let current = stack.popLast() {
            guard let dir = opendir(current.path) else { continue }
            defer { closedir(dir) }
            while let ent = readdir(dir) {
                visited &+= 1
                if visited.isMultiple(of: 256) { try Task.checkCancellation() }
                let dType = ent.pointee.d_type
                if dType == DT_LNK { continue }
                guard let name = Self.nonHiddenEntryName(ent) else { continue }
                if dType == DT_DIR {
                    let subPath = current.path + "/" + name
                    stack.append((subPath, current.hasAncestor || name == requiredAncestor))
                } else if dType == DT_REG {
                    guard current.hasAncestor else { continue }
                    if let targetFileName {
                        guard name == targetFileName else { continue }
                    } else {
                        guard name.hasSuffix(".jsonl") else { continue }
                    }
                    Self.appendJobIfRegularFile(
                        path: current.path + "/" + name,
                        provider: source.provider,
                        scope: "",
                        into: &jobs,
                        seenIdentities: &seenIdentities
                    )
                } else if dType == DT_UNKNOWN {
                    let subPath = current.path + "/" + name
                    var st = stat()
                    guard lstat(subPath, &st) == 0 else { continue }
                    let kind = st.st_mode & S_IFMT
                    if kind == S_IFDIR {
                        stack.append((subPath, current.hasAncestor || name == requiredAncestor))
                    } else if kind == S_IFREG, current.hasAncestor {
                        if let targetFileName {
                            guard name == targetFileName else { continue }
                        } else {
                            guard name.hasSuffix(".jsonl") else { continue }
                        }
                        Self.appendJob(
                            path: subPath,
                            statBuf: st,
                            provider: source.provider,
                            scope: "",
                            into: &jobs,
                            seenIdentities: &seenIdentities
                        )
                    }
                }
            }
        }
        try Task.checkCancellation()
    }

    private nonisolated static func nonHiddenEntryName(_ ent: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: &ent.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: Int(ent.pointee.d_namlen)) { bytes in
                let len = Int(ent.pointee.d_namlen)
                guard len > 0, bytes[0] != 0x2E else { return nil }
                return String(decoding: UnsafeBufferPointer(start: bytes, count: len), as: UTF8.self)
            }
        }
    }

    private nonisolated static func appendJobIfRegularFile(
        path: String,
        provider: AgenticProvider,
        scope: String,
        into jobs: inout [FileJob],
        seenIdentities: inout Set<FileIdentity>
    ) {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        appendJob(path: path, statBuf: st, provider: provider, scope: scope, into: &jobs, seenIdentities: &seenIdentities)
    }

    private nonisolated static func appendJob(
        path: String,
        statBuf st: stat,
        provider: AgenticProvider,
        scope: String,
        into jobs: inout [FileJob],
        seenIdentities: inout Set<FileIdentity>
    ) {
        let identity = FileIdentity(device: UInt64(st.st_dev), inode: UInt64(st.st_ino))
        guard seenIdentities.insert(identity).inserted else { return }
        let mtime = Date(
            timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )
        jobs.append(FileJob(
            path: path,
            provider: provider,
            identity: identity,
            size: Int(st.st_size),
            modificationDate: mtime,
            scope: scope
        ))
    }

    // MARK: - Parallel parsing

    private nonisolated static func parseFiles(
        _ jobs: [(job: FileJob, seed: ResumeSeed?)],
        alreadyScanned: Int,
        total: Int,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> [ParseOutcome] {
        guard !jobs.isEmpty else { return [] }
        let width = min(jobs.count, max(2, ProcessInfo.processInfo.activeProcessorCount))
        return try await withThrowingTaskGroup(of: ParseOutcome.self) { group in
            var outcomes: [ParseOutcome] = []
            outcomes.reserveCapacity(jobs.count)
            var iterator = jobs.makeIterator()
            var scanned = alreadyScanned
            var lastReport = ContinuousClock.now

            for _ in 0..<width {
                guard let item = iterator.next() else { break }
                group.addTask { try Self.parseJob(item.job, seed: item.seed) }
            }
            while let outcome = try await group.next() {
                try Task.checkCancellation()
                outcomes.append(outcome)
                scanned += 1
                let now = ContinuousClock.now
                if scanned == total || now - lastReport > .milliseconds(50) {
                    lastReport = now
                    onProgress?(scanned, total)
                }
                if let item = iterator.next() {
                    group.addTask { try Self.parseJob(item.job, seed: item.seed) }
                }
            }
            return outcomes
        }
    }

    // MARK: - Single-file parsing

    struct ParseState {
        var records: [AgenticUsageRecord] = []
        var codex = CodexState()
        var line = Data()
        var oversizedLine = false
        var oversizedLineNeedsWarning = true
        var skippedLineCount = 0
        var scope = ""
        let decoder = JSONDecoder()
        var modelCache = FastUsageStringCache()
        var tierCache = FastUsageStringCache()
        var geoCache = FastUsageStringCache()
    }

    struct CodexState: Codable, Sendable {
        var model: String?
        var totals: RawCodexTokenUsage?
        var sessionID: String?
        var serviceTier: String?
        var lastResponseUsage: RawCodexTokenUsage?
    }

    private struct FileReadResult {
        let committedOffset: Int
        let bytesRead: Int
    }

    private nonisolated static func parseJob(_ job: FileJob, seed: ResumeSeed?) throws -> ParseOutcome {
        var state = ParseState()
        state.scope = job.scope
        if let seed {
            state.codex = seed.codex
            state.line = seed.trailingLine
            state.oversizedLine = seed.trailingLineIsOversized
            state.oversizedLineNeedsWarning = seed.trailingLineNeedsWarning
            state.skippedLineCount = seed.skippedLineCount
        }
        let readOffset = seed?.size ?? 0
        do {
            let read = try readFile(
                at: URL(fileURLWithPath: job.path, isDirectory: false),
                provider: job.provider,
                readOffset: readOffset,
                byteCount: job.size - readOffset,
                initialCommittedOffset: seed?.committedOffset ?? 0,
                state: &state
            )
            let committedRecordCount = state.records.count
            let committedSkippedLineCount = state.skippedLineCount
            let committedCodex = state.codex
            let trailingLine = state.line
            let trailingLineIsOversized = state.oversizedLine
            let trailingLineNeedsWarning = state.oversizedLineNeedsWarning
            finishPendingLine(provider: job.provider, state: &state)
            try Task.checkCancellation()
            let trailingRecords = Array(state.records.dropFirst(committedRecordCount))
            state.records.removeLast(state.records.count - committedRecordCount)

            if seed != nil {
                let delta = ResumedDelta(
                    size: job.size,
                    modificationDate: job.modificationDate,
                    committedOffset: read.committedOffset,
                    trailingLine: trailingLine,
                    trailingLineIsOversized: trailingLineIsOversized,
                    trailingLineNeedsWarning: trailingLineNeedsWarning,
                    codex: committedCodex,
                    deltaCommittedRecords: state.records,
                    committedSkippedLineCount: committedSkippedLineCount,
                    trailingRecords: trailingRecords,
                    trailingSkippedLineCount: state.skippedLineCount - committedSkippedLineCount
                )
                return ParseOutcome(job: job, payload: .resumed(delta), parsedByteCount: read.bytesRead)
            }
            let entry = CacheEntry(
                provider: job.provider,
                identity: job.identity,
                size: job.size,
                modificationDate: job.modificationDate,
                committedOffset: read.committedOffset,
                trailingLine: trailingLine,
                trailingLineIsOversized: trailingLineIsOversized,
                trailingLineNeedsWarning: trailingLineNeedsWarning,
                codex: committedCodex,
                records: state.records,
                skippedLineCount: committedSkippedLineCount,
                trailingRecords: trailingRecords,
                trailingSkippedLineCount: state.skippedLineCount - committedSkippedLineCount
            )
            return ParseOutcome(job: job, payload: .full(entry), parsedByteCount: read.bytesRead)
        } catch let error as CancellationError {
            throw error
        } catch {
            return ParseOutcome(job: job, payload: .unreadable)
        }
    }

    private nonisolated static func readFile(
        at url: URL,
        provider: AgenticProvider,
        readOffset: Int = 0,
        byteCount: Int? = nil,
        initialCommittedOffset: Int = 0,
        state: inout ParseState
    ) throws -> FileReadResult {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if readOffset > 0 { try handle.seek(toOffset: UInt64(readOffset)) }
        var remaining = byteCount
        var bytesRead = 0
        var committedOffset = initialCommittedOffset
        while remaining != 0 {
            try Task.checkCancellation()
            let chunkSize = min(1024 * 1024, remaining ?? 1024 * 1024)
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            let chunkOffset = bytesRead
            bytesRead += chunk.count
            let completeByteCount = try consume(chunk, provider: provider, state: &state)
            if completeByteCount > 0 {
                committedOffset = readOffset + chunkOffset + completeByteCount
            }
            remaining = remaining.map { $0 - chunk.count }
        }
        if let byteCount, bytesRead != byteCount { throw CocoaError(.fileReadUnknown) }
        try Task.checkCancellation()
        return FileReadResult(committedOffset: committedOffset, bytesRead: bytesRead)
    }

    nonisolated static func parse(
        data: Data, provider: AgenticProvider, scope: String = ""
    ) -> [AgenticUsageRecord] {
        var state = ParseState()
        state.scope = scope
        do {
            _ = try consume(data, provider: provider, state: &state)
            finishPendingLine(provider: provider, state: &state)
        } catch {}
        return state.records
    }

    /// Scans lines with SIMD `memchr`, processing complete in-chunk lines
    /// zero-copy directly off the chunk pointer without touching `state.line`.
    private nonisolated static func consume(
        _ data: Data, provider: AgenticProvider, state: inout ParseState
    ) throws -> Int {
        var committedByteCount = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            try Task.checkCancellation()
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let total = raw.count
            var start = 0
            var nextCancelCheck = 64 * 1024
            while start < total {
                if start >= nextCancelCheck {
                    try Task.checkCancellation()
                    nextCancelCheck = start + 64 * 1024
                }
                guard let found = memchr(base + start, 0x0A, total - start) else { break }
                let nl = UnsafeRawPointer(base).distance(to: found)
                let len = nl - start
                if state.line.isEmpty && !state.oversizedLine {
                    if len > maxLineBytes {
                        let prefixLen = min(len, 4096)
                        let prefix = Data(bytes: base + start, count: prefixLen)
                        if !isNonUsageCodexLine(prefix, provider: provider, decoder: state.decoder) {
                            state.skippedLineCount += 1
                        }
                    } else if len >= minLineBytes {
                        processCompleteLine(base: base + start, count: len, provider: provider, state: &state)
                    }
                } else {
                    appendLineBytes(base: base + start, byteCount: len, provider: provider, state: &state)
                    finishPendingLine(provider: provider, state: &state)
                }
                start = nl + 1
                committedByteCount = start
            }
            try Task.checkCancellation()
            if start < total {
                appendLineBytes(base: base + start, byteCount: total - start, provider: provider, state: &state)
            }
        }
        return committedByteCount
    }

    private nonisolated static func appendLineBytes(
        base: UnsafePointer<UInt8>, byteCount: Int, provider: AgenticProvider, state: inout ParseState
    ) {
        guard !state.oversizedLine, byteCount > 0 else { return }
        guard state.line.count + byteCount <= maxLineBytes else {
            let prefix: Data
            if state.line.isEmpty {
                prefix = Data(bytes: base, count: min(byteCount, 4096))
            } else {
                prefix = Data(state.line.prefix(4096))
            }
            state.oversizedLineNeedsWarning = !isNonUsageCodexLine(prefix, provider: provider, decoder: state.decoder)
            state.line.removeAll(keepingCapacity: true)
            state.oversizedLine = true
            return
        }
        state.line.append(base, count: byteCount)
    }

    private nonisolated static let payloadNeedle = Data("\"payload\"".utf8)

    private nonisolated static func isNonUsageCodexLine(
        _ prefix: Data, provider: AgenticProvider, decoder: JSONDecoder
    ) -> Bool {
        guard provider == .codex,
              let payload = prefix.range(of: payloadNeedle) else { return false }
        var header = Data(prefix[..<payload.lowerBound])
        header.append(contentsOf: "\"payload\":null}".utf8)
        guard let raw = try? decoder.decode(RawCodexLine.self, from: header) else { return false }
        return raw.type == "compacted" || raw.type == "response_item"
    }

    private nonisolated static func finishPendingLine(provider: AgenticProvider, state: inout ParseState) {
        guard !Task.isCancelled else { return }
        defer {
            state.line.removeAll(keepingCapacity: true)
            state.oversizedLine = false
            state.oversizedLineNeedsWarning = true
        }
        if state.oversizedLine {
            if state.oversizedLineNeedsWarning { state.skippedLineCount += 1 }
            return
        }
        guard state.line.count >= minLineBytes else { return }
        let line = state.line
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            processCompleteLine(base: base, count: raw.count, provider: provider, state: &state)
        }
    }

    private nonisolated static func processCompleteLine(
        base: UnsafePointer<UInt8>, count: Int, provider: AgenticProvider, state: inout ParseState
    ) {
        guard matchesAnyNeedle(base: base, count: count, needles: lineNeedles(for: provider)) else { return }
        switch provider {
        case .claude:
            if let rec = FastProviderDecoders.decodeClaude(base: base, count: count, state: &state) {
                state.records.append(rec)
            }
        case .codex:
            FastProviderDecoders.decodeCodex(base: base, count: count, state: &state)
        case .grok:
            FastProviderDecoders.decodeGrok(base: base, count: count, state: &state)
        case .kimi:
            if let rec = FastProviderDecoders.decodeKimi(base: base, count: count, state: &state) {
                state.records.append(rec)
            }
        case .gemini:
            if let rec = GeminiUsageLog.record(
                base: base, count: count, decoder: state.decoder, scope: state.scope, interner: &state.modelCache
            ) {
                state.records.append(rec)
            }
        case .cursor:
            break
        }
    }

    // MARK: - Line prefilter

    private nonisolated static let claudeNeedles: [[UInt8]] = [Array("\"usage\"".utf8)]
    private nonisolated static let codexNeedles: [[UInt8]] = [
        Array("\"token_count\"".utf8),
        Array("\"token_usage_record\"".utf8),
        Array("\"session_meta\"".utf8),
        Array("\"world_state\"".utf8),
        Array("\"turn_context\"".utf8),
        Array("\"collaboration_mode\"".utf8),
    ]
    private nonisolated static let grokNeedles: [[UInt8]] = [Array("\"turn_completed\"".utf8)]
    private nonisolated static let kimiNeedles: [[UInt8]] = [Array("\"usage.record\"".utf8)]

    private nonisolated static func lineNeedles(for provider: AgenticProvider) -> [[UInt8]] {
        switch provider {
        case .claude: claudeNeedles
        case .codex: codexNeedles
        case .grok: grokNeedles
        case .kimi: kimiNeedles
        case .gemini: GeminiUsageLog.lineNeedles
        case .cursor: []
        }
    }

    private nonisolated static func matchesAnyNeedle(
        base: UnsafePointer<UInt8>, count: Int, needles: [[UInt8]]
    ) -> Bool {
        for needle in needles where containsNeedle(base: base, count: count, needle: needle) {
            return true
        }
        return false
    }

    private nonisolated static func containsNeedle(
        base: UnsafePointer<UInt8>, count: Int, needle: [UInt8]
    ) -> Bool {
        let len = needle.count
        guard count >= len, len >= 2 else { return false }
        let lead = Int32(needle[1]) // skip leading '"' (0x22) which appears dozens of times per JSON line!
        let leadOffset = 1
        var search = leadOffset
        let limit = count - len + leadOffset
        while search <= limit, let found = memchr(base + search, lead, limit - search + 1) {
            let pos = UnsafeRawPointer(base).distance(to: found)
            let start = pos - leadOffset
            if base[start] == needle[0], memcmp(base + start, needle, len) == 0 {
                return true
            }
            search = pos + 1
        }
        return false
    }

    nonisolated static func sortRecords(
        _ records: inout [AgenticUsageRecord],
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        try checkCancellation()
        let n = records.count
        guard n > 1 else { return }
        // Detect natural ascending runs: append-only JSONL files are already monotonic.
        var runs: [(start: Int, end: Int)] = []
        var runStart = 0
        var prevTs = records[0].timestamp
        for i in 1..<n {
            if i.isMultiple(of: 8192) { try checkCancellation() }
            let ts = records[i].timestamp
            if ts < prevTs {
                runs.append((runStart, i))
                runStart = i
                if runs.count > 64 { break }
            }
            prevTs = ts
        }
        if runs.isEmpty { return }
        if runs.count <= 64 {
            runs.append((runStart, n))
            var src = records
            records = []
            var dst: [AgenticUsageRecord] = []
            dst.reserveCapacity(n)
            while runs.count > 1 {
                dst.removeAll(keepingCapacity: true)
                var nextRuns: [(start: Int, end: Int)] = []
                nextRuns.reserveCapacity((runs.count + 1) / 2)
                var rIdx = 0
                while rIdx < runs.count {
                    if rIdx + 1 == runs.count {
                        let tail = runs[rIdx]
                        let outStart = dst.count
                        dst.append(contentsOf: src[tail.start..<tail.end])
                        nextRuns.append((outStart, dst.count))
                        break
                    }
                    let a = runs[rIdx]
                    let b = runs[rIdx + 1]
                    let outStart = dst.count
                    var i = a.start
                    var j = b.start
                    var steps = 0
                    while i < a.end && j < b.end {
                        steps &+= 1
                        if steps.isMultiple(of: 8192) { try checkCancellation() }
                        if src[i].timestamp <= src[j].timestamp {
                            dst.append(src[i]); i &+= 1
                        } else {
                            dst.append(src[j]); j &+= 1
                        }
                    }
                    if i < a.end { dst.append(contentsOf: src[i..<a.end]) }
                    if j < b.end { dst.append(contentsOf: src[j..<b.end]) }
                    nextRuns.append((outStart, dst.count))
                    rIdx &+= 2
                }
                swap(&src, &dst)
                runs = nextRuns
            }
            records = src
            try checkCancellation()
            return
        }
        // General fallback: sort indices (8 bytes each, zero ARC retains) then gather once.
        var order = Array(0..<n)
        var comparisons = 0
        try order.sort { a, b in
            comparisons &+= 1
            if comparisons.isMultiple(of: 4096) { try checkCancellation() }
            let ta = records[a].timestamp
            let tb = records[b].timestamp
            return ta == tb ? a < b : ta < tb
        }
        try checkCancellation()
        var sorted: [AgenticUsageRecord] = []
        sorted.reserveCapacity(n)
        for idx in order { sorted.append(records[idx]) }
        records = sorted
        try checkCancellation()
    }

    // MARK: - Dedup

    nonisolated static func deduplicate(_ records: [AgenticUsageRecord]) -> [AgenticUsageRecord] {
        var indexByKey = [String: Int](minimumCapacity: records.count / 2)
        var kept: [AgenticUsageRecord] = []
        kept.reserveCapacity(records.count)
        for (index, record) in records.enumerated() {
            if index.isMultiple(of: 4096), Task.isCancelled { return kept }
            guard let key = record.dedupKey else {
                kept.append(record)
                continue
            }
            if let existingIdx = indexByKey[key] {
                if record.outputTokens > kept[existingIdx].outputTokens {
                    kept[existingIdx] = record
                }
            } else {
                indexByKey[key] = kept.count
                kept.append(record)
            }
        }
        return kept
    }

    private nonisolated static func buildDedupIndex(
        from records: [AgenticUsageRecord]
    ) throws -> [String: (timestamp: Date, outputTokens: Int)] {
        var best = [String: (timestamp: Date, outputTokens: Int)](minimumCapacity: records.count / 2)
        for (index, record) in records.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            if let key = record.dedupKey {
                best[key] = (record.timestamp, record.outputTokens)
            }
        }
        return best
    }
}
