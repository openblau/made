import Darwin
import Foundation

/// One indexed file in a workspace root.
///
/// For ASCII paths (the overwhelming majority of source trees), `FileItem.init`
/// performs zero heap allocations: it computes path/name offsets, grapheme
/// count, and 64-bit character bitmasks in a single UTF-8 pass. Non-ASCII items
/// precompute Unicode-folded forms in `nonASCIIFolds`.
struct FileItem: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let relativePath: String
    let name: String
    /// Precomputed grapheme count of `relativePath` for O(1) tie-breaking.
    var relativePathCount: Int { Int(relativePathCount32) }
    /// Precomputed UTF-8 byte length of `foldedNameStem` for ASCII items.
    var foldedNameStemCount: Int { Int(foldedNameStemCount32) }
    /// Bitmask of folded ASCII characters present in `relativePath` for 1-cycle rejection.
    let charMask: UInt64
    /// Bitmask of folded ASCII characters present in `name`.
    let nameCharMask: UInt64
    /// True when both `relativePath` and `name` are pure ASCII.
    let isASCII: Bool
    /// True when `name == relativePath` (root-level file), avoiding duplicate scoring.
    let sameNameAndPath: Bool
    /// True when `name` is a byte-for-byte suffix of `relativePath`.
    let nameIsSuffixOfPath: Bool

    private let relativePathCount32: Int32
    private let foldedNameStemCount32: Int32
    /// Byte length of `directoryPath` inside `relativePath` (`0` = `""`, `-1` = `"/"`).
    private let dirEndByteOffset: Int32
    private let pathHasUpperASCII: Bool
    private let nameHasUpperASCII: Bool
    /// Heap-boxed only for non-ASCII items (`nil` for ASCII -> 8 bytes instead of 64 bytes inline!).
    private let nonASCIIFolds: NonASCIIFolds?

    private final class NonASCIIFolds: Hashable, Sendable {
        let directoryPath: String
        let foldedRelativePath: String
        let foldedName: String
        let foldedNameStem: String
        init(directoryPath: String, foldedRelativePath: String, foldedName: String, foldedNameStem: String) {
            self.directoryPath = directoryPath
            self.foldedRelativePath = foldedRelativePath
            self.foldedName = foldedName
            self.foldedNameStem = foldedNameStem
        }
        static func == (lhs: NonASCIIFolds, rhs: NonASCIIFolds) -> Bool {
            lhs === rhs || (lhs.directoryPath == rhs.directoryPath && lhs.foldedRelativePath == rhs.foldedRelativePath
                && lhs.foldedName == rhs.foldedName && lhs.foldedNameStem == rhs.foldedNameStem)
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(directoryPath); hasher.combine(foldedRelativePath)
            hasher.combine(foldedName); hasher.combine(foldedNameStem)
        }
    }

    var directoryPath: String {
        if let nonASCIIFolds { return nonASCIIFolds.directoryPath }
        if dirEndByteOffset == 0 { return "" }
        if dirEndByteOffset < 0 { return "/" }
        let len = Int(dirEndByteOffset)
        return relativePath.utf8.withContiguousStorageIfAvailable { buf -> String in
            guard let base = buf.baseAddress, len <= buf.count else {
                return (relativePath as NSString).deletingLastPathComponent
            }
            return Self.asciiCopy(from: base, length: len)
        } ?? (relativePath as NSString).deletingLastPathComponent
    }

    var foldedRelativePath: String {
        if let nonASCIIFolds { return nonASCIIFolds.foldedRelativePath }
        guard pathHasUpperASCII else { return relativePath }
        return relativePath.utf8.withContiguousStorageIfAvailable { buf -> String in
            guard let base = buf.baseAddress else { return relativePath }
            return Self.asciiLowercased(from: base, length: buf.count)
        } ?? relativePath.lowercased()
    }

    var foldedName: String {
        if let nonASCIIFolds { return nonASCIIFolds.foldedName }
        guard nameHasUpperASCII else { return name }
        return name.utf8.withContiguousStorageIfAvailable { buf -> String in
            guard let base = buf.baseAddress else { return name }
            return Self.asciiLowercased(from: base, length: buf.count)
        } ?? name.lowercased()
    }

    var foldedNameStem: String {
        if let nonASCIIFolds { return nonASCIIFolds.foldedNameStem }
        let stemLen = foldedNameStemCount
        if stemLen == name.utf8.count { return foldedName }
        return name.utf8.withContiguousStorageIfAvailable { buf -> String in
            guard let base = buf.baseAddress, stemLen <= buf.count else {
                return (foldedName as NSString).deletingPathExtension
            }
            return nameHasUpperASCII
                ? Self.asciiLowercased(from: base, length: stemLen)
                : Self.asciiCopy(from: base, length: stemLen)
        } ?? (foldedName as NSString).deletingPathExtension
    }

    init(path: String, relativePath: String, name: String) {
        self.path = path
        self.relativePath = relativePath
        self.name = name

        if let meta = Self.analyzeContiguous(relativePath: relativePath, name: name) {
            self.relativePathCount32 = Int32(clamping: meta.relativePathCount)
            self.foldedNameStemCount32 = Int32(clamping: meta.foldedNameStemCount)
            self.charMask = meta.charMask
            self.nameCharMask = meta.nameCharMask
            self.isASCII = meta.isASCII
            self.sameNameAndPath = meta.sameNameAndPath
            self.nameIsSuffixOfPath = meta.nameIsSuffixOfPath
            self.dirEndByteOffset = meta.dirEndByteOffset
            self.pathHasUpperASCII = meta.pathHasUpperASCII
            self.nameHasUpperASCII = meta.nameHasUpperASCII
            self.nonASCIIFolds = meta.nonASCIIFolds
            return
        }

        let dirPath = (relativePath as NSString).deletingLastPathComponent
        let foldedPath = relativePath.lowercased()
        let foldedBasename = name.lowercased()
        let foldedStem = (foldedBasename as NSString).deletingPathExtension
        let isSame = relativePath == name
        self.relativePathCount32 = Int32(clamping: relativePath.count)
        self.foldedNameStemCount32 = Int32(clamping: foldedStem.utf8.count)
        self.charMask = Self.computeCharMask(for: relativePath)
        self.nameCharMask = isSame ? self.charMask : Self.computeCharMask(for: name)
        self.isASCII = false
        self.sameNameAndPath = isSame
        self.nameIsSuffixOfPath = isSame || relativePath.hasSuffix(name)
        self.dirEndByteOffset = 0
        self.pathHasUpperASCII = false
        self.nameHasUpperASCII = false
        self.nonASCIIFolds = NonASCIIFolds(
            directoryPath: dirPath,
            foldedRelativePath: foldedPath,
            foldedName: foldedBasename,
            foldedNameStem: foldedStem
        )
    }

    // MARK: - Pure-Swift UTF-8 Path & Bitmask Helpers

    /// Pure-ALU collision-free ASCII bit mapping (case-folded A-Z -> a-z).
    /// Handles all letters (85%+ of path bytes) in a single unsigned compare.
    @inline(__always)
    static func asciiBit(_ byte: UInt8) -> UInt64 {
        let letterIdx = (byte | 32) &- 97
        if letterIdx < 26 { return UInt64(1) &<< letterIdx }
        if byte >= 48 && byte <= 57 { return UInt64(1) &<< (byte &- 22) }
        if byte >= 32 && byte <= 47 { return UInt64(1) &<< (byte &+ 4) }
        if byte >= 58 && byte <= 64 { return UInt64(1) &<< (byte &- 6) }
        if byte >= 91 && byte <= 95 { return UInt64(1) &<< (byte &- 32) }
        return 0
    }

    static func computeCharMask(for string: String) -> UInt64 {
        var mask: UInt64 = 0
        for byte in string.utf8 where byte < 128 {
            mask |= asciiBit(byte)
        }
        return mask
    }

    static func lastPathComponent(of path: String) -> String {
        if let fast = path.utf8.withContiguousStorageIfAvailable({ buf -> String in
            var end = buf.count
            while end > 1 && buf[end - 1] == 47 { end -= 1 }
            if end == 0 { return "" }
            if end == 1 && buf[0] == 47 { return "/" }
            var index = end - 1
            while index >= 0 && buf[index] != 47 { index -= 1 }
            let start = index + 1
            if start == 0 && end == buf.count { return path }
            return String(decoding: buf[start..<end], as: UTF8.self)
        }) {
            return fast
        }
        return (path as NSString).lastPathComponent
    }

    private struct AnalyzedMeta {
        let relativePathCount: Int
        let foldedNameStemCount: Int
        let charMask: UInt64
        let nameCharMask: UInt64
        let isASCII: Bool
        let sameNameAndPath: Bool
        let nameIsSuffixOfPath: Bool
        let dirEndByteOffset: Int32
        let pathHasUpperASCII: Bool
        let nameHasUpperASCII: Bool
        let nonASCIIFolds: NonASCIIFolds?
    }

    private static func analyzeContiguous(relativePath: String, name: String) -> AnalyzedMeta? {
        relativePath.utf8.withContiguousStorageIfAvailable { pathBuf -> AnalyzedMeta? in
            name.utf8.withContiguousStorageIfAvailable { nameBuf -> AnalyzedMeta? in
                let pathLen = pathBuf.count
                let nameLen = nameBuf.count
                guard let pathBase = pathBuf.baseAddress else {
                    let isSame = nameLen == 0
                    return AnalyzedMeta(
                        relativePathCount: 0, foldedNameStemCount: 0,
                        charMask: 0, nameCharMask: isSame ? 0 : computeCharMask(for: name),
                        isASCII: isSame, sameNameAndPath: isSame, nameIsSuffixOfPath: isSame,
                        dirEndByteOffset: 0, pathHasUpperASCII: false, nameHasUpperASCII: false,
                        nonASCIIFolds: isSame ? nil : NonASCIIFolds(
                            directoryPath: "", foldedRelativePath: "",
                            foldedName: name.lowercased(),
                            foldedNameStem: (name.lowercased() as NSString).deletingPathExtension
                        )
                    )
                }

                let nameOffset = pathLen - nameLen
                let nameIsSuffix: Bool
                if nameLen <= pathLen, let nameBase = nameBuf.baseAddress {
                    nameIsSuffix = Darwin.memcmp(nameBase, pathBase.advanced(by: nameOffset), nameLen) == 0
                } else {
                    nameIsSuffix = nameLen == 0
                }
                let isSame = nameIsSuffix && nameOffset == 0

                var allASCII = true
                var pathHasUpper = false
                var nameHasUpper = false
                var hasCR = false
                var pathMask: UInt64 = 0
                var nameMask: UInt64 = 0

                if nameIsSuffix {
                    for index in 0..<nameOffset {
                        let byte = pathBase[index]
                        if byte >= 128 {
                            allASCII = false
                        } else {
                            if byte >= 65 && byte <= 90 { pathHasUpper = true }
                            if byte == 13 { hasCR = true }
                            pathMask |= asciiBit(byte)
                        }
                    }
                    for index in nameOffset..<pathLen {
                        let byte = pathBase[index]
                        if byte >= 128 {
                            allASCII = false
                        } else {
                            if byte >= 65 && byte <= 90 { nameHasUpper = true }
                            if byte == 13 { hasCR = true }
                            let bit = asciiBit(byte)
                            pathMask |= bit
                            nameMask |= bit
                        }
                    }
                    if nameHasUpper { pathHasUpper = true }
                } else {
                    for index in 0..<pathLen {
                        let byte = pathBase[index]
                        if byte >= 128 {
                            allASCII = false
                        } else {
                            if byte >= 65 && byte <= 90 { pathHasUpper = true }
                            if byte == 13 { hasCR = true }
                            pathMask |= asciiBit(byte)
                        }
                    }
                    if let nameBase = nameBuf.baseAddress {
                        for index in 0..<nameLen {
                            let byte = nameBase[index]
                            if byte >= 128 {
                                allASCII = false
                            } else {
                                if byte >= 65 && byte <= 90 { nameHasUpper = true }
                                nameMask |= asciiBit(byte)
                            }
                        }
                    }
                }

                let dirOffset = deletingLastPathComponentOffset(buffer: pathBuf)

                if allASCII {
                    let stemLen = nameIsSuffix
                        ? asciiStemLength(in: pathBuf, start: nameOffset, end: pathLen)
                        : asciiStemLength(in: nameBuf, start: 0, end: nameLen)
                    return AnalyzedMeta(
                        relativePathCount: hasCR ? relativePath.count : pathLen, foldedNameStemCount: stemLen,
                        charMask: pathMask, nameCharMask: nameMask, isASCII: true,
                        sameNameAndPath: isSame, nameIsSuffixOfPath: nameIsSuffix, dirEndByteOffset: dirOffset,
                        pathHasUpperASCII: pathHasUpper, nameHasUpperASCII: nameHasUpper, nonASCIIFolds: nil
                    )
                }

                let dirPath = dirOffset == 0 ? "" : (dirOffset < 0 ? "/" : String(decoding: pathBuf[0..<Int(dirOffset)], as: UTF8.self))
                let foldedPath = relativePath.lowercased()
                let foldedBasename = isSame ? foldedPath : name.lowercased()
                let foldedStem = (foldedBasename as NSString).deletingPathExtension
                return AnalyzedMeta(
                    relativePathCount: relativePath.count, foldedNameStemCount: foldedStem.utf8.count,
                    charMask: pathMask, nameCharMask: nameMask, isASCII: false,
                    sameNameAndPath: isSame, nameIsSuffixOfPath: nameIsSuffix, dirEndByteOffset: dirOffset,
                    pathHasUpperASCII: false, nameHasUpperASCII: false,
                    nonASCIIFolds: NonASCIIFolds(
                        directoryPath: dirPath, foldedRelativePath: foldedPath,
                        foldedName: foldedBasename, foldedNameStem: foldedStem
                    )
                )
            } ?? nil
        } ?? nil
    }

    @inline(__always)
    private static func asciiLowercased(from src: UnsafePointer<UInt8>, length: Int) -> String {
        guard length > 0 else { return "" }
        return String(unsafeUninitializedCapacity: length) { dst in
            for index in 0..<length {
                let byte = src[index]
                dst[index] = (byte >= 65 && byte <= 90) ? (byte &+ 32) : byte
            }
            return length
        }
    }

    @inline(__always)
    private static func asciiCopy(from src: UnsafePointer<UInt8>, length: Int) -> String {
        guard length > 0 else { return "" }
        return String(unsafeUninitializedCapacity: length) { dst in
            dst.baseAddress?.update(from: src, count: length)
            return length
        }
    }

    /// Returns `0` for `""`, `-1` for `"/"`, or the byte end offset of the
    /// directory prefix inside `buffer`.
    private static func deletingLastPathComponentOffset(buffer: UnsafeBufferPointer<UInt8>) -> Int32 {
        var end = buffer.count
        while end > 1 && buffer[end - 1] == 47 { end -= 1 }
        if end == 0 { return 0 }
        if end == 1 && buffer[0] == 47 { return -1 }
        var slash = end - 1
        while slash >= 0 && buffer[slash] != 47 { slash -= 1 }
        if slash < 0 { return 0 }
        while slash > 0 && buffer[slash - 1] == 47 { slash -= 1 }
        if slash == 0 { return -1 }
        return Int32(slash)
    }

    private static func asciiStemLength(
        in buffer: UnsafeBufferPointer<UInt8>,
        start: Int,
        end rawEnd: Int
    ) -> Int {
        var end = rawEnd
        let fullLen = rawEnd - start
        while end - start > 1 && buffer[end - 1] == 47 { end -= 1 }
        if end - start <= 1 { return fullLen }

        var componentStart = end - 1
        while componentStart >= start && buffer[componentStart] != 47 { componentStart -= 1 }
        componentStart += 1

        var dot = end - 1
        while dot >= componentStart && buffer[dot] != 46 { dot -= 1 }
        if dot <= componentStart || dot == end - 1 { return fullLen }
        var allDotsBefore = true
        for index in componentStart..<dot where buffer[index] != 46 {
            allDotsBefore = false
            break
        }
        return allDotsBefore ? fullLen : (dot - start)
    }
}

/// In-memory file index + fuzzy search for the editor's "open file" finder.
///
/// Gitignore rules are honored except for `.env*` and `.dev.vars`. Outside git
/// repositories, indexing falls back to a pruned filesystem walk.
@MainActor
@Observable
final class FileFinder {
    private(set) var results: [FileItem] = []
    /// The normalized query that produced the currently published results.
    private(set) var resultsQuery = ""
    private(set) var isIndexing: Bool = false

    @ObservationIgnored private var index: [FileItem] = []
    @ObservationIgnored private var indexedRoot: String?
    @ObservationIgnored private var query: String = ""
    @ObservationIgnored private var queryGeneration = 0
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    @ObservationIgnored private var indexGeneration = 0

    nonisolated private static let maxIndexedFiles = 200_000
    nonisolated private static let maxResults = 300
    nonisolated private static let maxWalkDepth = 128

    // Ranking tiers. A compact filename hit beats a directory hit, while an
    // exact path component can still beat a very weak/scattered basename match.
    nonisolated private static let basenameLocationBonus = 240
    nonisolated private static let basenameExactBonus = 2_200
    nonisolated private static let basenameStemExactBonus = 1_900
    nonisolated private static let basenamePrefixBonus = 1_400
    nonisolated private static let basenameSubstringBonus = 800
    nonisolated private static let pathExactBonus = 1_800
    nonisolated private static let pathPrefixBonus = 900
    nonisolated private static let pathComponentExactBonus = 650
    nonisolated private static let pathComponentPrefixBonus = 450
    nonisolated private static let pathSubstringBonus = 250
    nonisolated private static let slashBitMask = FileItem.asciiBit(47)

    /// Build artifacts, dependency caches, and VCS metadata excluded from filesystem walks.
    nonisolated static let skippedDirectories: Set<String> = [
        ".git", "node_modules", ".build", "build", "DerivedData", "Pods",
        ".next", "dist", "out", "target", ".venv", "venv", "__pycache__",
        ".swiftpm", "vendor", "Carthage", ".gradle", ".idea", ".cache",
        ".turbo", ".vercel", "coverage",
    ]

    init() {}

    deinit {
        indexTask?.cancel()
        filterTask?.cancel()
    }

    /// Kicks off indexing of `root`. Duplicate calls are coalesced while a scan
    /// is running; a later call refreshes the completed index. Calling it with a
    /// different root replaces the index and invalidates old-root work.
    func start(root: String) {
        let normalized = Self.normalize(root)
        let isNewRoot = indexedRoot != normalized

        if !isNewRoot && isIndexing { return }

        if isNewRoot {
            queryGeneration += 1
            filterTask?.cancel()
            filterTask = nil
        }

        indexTask?.cancel()
        indexGeneration += 1
        let scanGeneration = indexGeneration
        indexedRoot = normalized
        if isNewRoot {
            index = []
            results = []
        }
        isIndexing = true

        indexTask = Task.detached(priority: .userInitiated) { [weak self] in
            let items = Self.buildIndex(root: normalized)
            guard !Task.isCancelled else { return }
            await self?.publishIndex(items, root: normalized, generation: scanGeneration)
        }
    }

    private func publishIndex(_ items: [FileItem], root: String, generation: Int) {
        guard indexedRoot == root, indexGeneration == generation else { return }
        indexTask = nil
        index = items
        isIndexing = false
        refilter()
    }

    /// Clears the finder when an editor loses its workspace root.
    func reset() {
        indexTask?.cancel()
        filterTask?.cancel()
        indexTask = nil
        filterTask = nil
        indexGeneration += 1
        queryGeneration += 1
        indexedRoot = nil
        index = []
        results = []
        isIndexing = false
    }

    /// Updates the query and recomputes `results` off the main actor.
    func setQuery(_ query: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        refilter()
    }

    // MARK: - Filtering

    private func refilter() {
        filterTask?.cancel()
        queryGeneration += 1
        let gen = queryGeneration
        let snapshot = index
        let q = self.query
        filterTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let computed = Self.filter(items: snapshot, query: q)
            guard !Task.isCancelled else { return }
            await self?.publishResults(computed, generation: gen)
        }
    }

    private func publishResults(_ computed: [FileItem], generation: Int) {
        guard queryGeneration == generation else { return }
        filterTask = nil
        results = computed
        resultsQuery = query
    }

    /// Filters/sorts `items` against `query` and returns the top slice. Pure and
    /// `nonisolated` so it can run off the main actor over an immutable snapshot.
    nonisolated static func filter(items: [FileItem], query: String) -> [FileItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return topAlphabeticalItems(items) }

        let normalizedQuery = trimmed.contains("\\")
            ? trimmed.replacingOccurrences(of: "\\", with: "/")
            : trimmed

        let terms = normalizedQuery
            .split(whereSeparator: \Character.isWhitespace)
            .map { FileSearchTerm(String($0)) }
        guard !terms.isEmpty else { return topAlphabeticalItems(items) }

        let allTermsASCII = terms.allSatisfy(\.isASCII)
        let useCache = allTermsASCII && items.count >= 512
        let fingerprint = useCache ? FileCorpusFingerprint(items: items) : nil
        let cacheTerms = useCache ? terms.map(\.folded) : []
        let candidateIndices = fingerprint.flatMap {
            IncrementalFileFilterCache.shared.narrowestMatchingIndices(for: $0, terms: cacheTerms)
        }

        let orderedTerms: [FileSearchTerm]
        if terms.count > 1 {
            // Most selective term first (longest; slash-bearing breaks ties).
            orderedTerms = terms.sorted { lhs, rhs in
                if lhs.folded.utf8.count != rhs.folded.utf8.count {
                    return lhs.folded.utf8.count > rhs.folded.utf8.count
                }
                return lhs.containsSlash && !rhs.containsSlash
            }
        } else {
            orderedTerms = terms
        }

        var matchedIndices: [Int32] = []
        if useCache {
            matchedIndices.reserveCapacity(min(candidateIndices?.count ?? items.count, 4_096))
        }

        let output: [FileItem]?
        if orderedTerms.count > 1 {
            output = filterMultipleTerms(
                items: items, terms: orderedTerms, candidateIndices: candidateIndices,
                recordMatches: useCache, matchedIndices: &matchedIndices
            )
        } else {
            output = filterSingleTerm(
                items: items, term: orderedTerms[0], candidateIndices: candidateIndices,
                recordMatches: useCache, matchedIndices: &matchedIndices
            )
        }

        guard let results = output else { return [] }
        if let fingerprint {
            IncrementalFileFilterCache.shared.store(
                fingerprint: fingerprint, terms: cacheTerms, matchingIndices: matchedIndices
            )
        }
        return results
    }

    private nonisolated static func filterSingleTerm(
        items: [FileItem],
        term: FileSearchTerm,
        candidateIndices: [Int32]?,
        recordMatches: Bool,
        matchedIndices: inout [Int32]
    ) -> [FileItem]? {
        var ranked = RankedTopItems(limit: maxResults)
        var scratch = FuzzyMatchScratch()
        let termMask = term.mask

        let completed: Bool = items.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }
            let itemCount = buf.count
            if let candidateIndices {
                for (step, rawIndex) in candidateIndices.enumerated() {
                    if step.isMultiple(of: 256), currentTaskIsCancelled() { return false }
                    let index = Int(rawIndex)
                    guard index < itemCount else { continue }
                    let itemPtr = base.advanced(by: index)
                    guard ((itemPtr.pointee.charMask | itemPtr.pointee.nameCharMask) & termMask) == termMask,
                          let totalScore = score(term: term, itemPtr: itemPtr, scratch: &scratch) else { continue }
                    if recordMatches { matchedIndices.append(rawIndex) }
                    ranked.insert(index: index, score: totalScore, items: buf)
                }
            } else {
                for index in 0..<itemCount {
                    if index.isMultiple(of: 256), currentTaskIsCancelled() { return false }
                    let itemPtr = base.advanced(by: index)
                    guard ((itemPtr.pointee.charMask | itemPtr.pointee.nameCharMask) & termMask) == termMask,
                          let totalScore = score(term: term, itemPtr: itemPtr, scratch: &scratch) else { continue }
                    if recordMatches { matchedIndices.append(Int32(index)) }
                    ranked.insert(index: index, score: totalScore, items: buf)
                }
            }
            return true
        }
        guard completed else { return nil }
        return ranked.sortedItems(from: items)
    }

    private nonisolated static func filterMultipleTerms(
        items: [FileItem],
        terms: [FileSearchTerm],
        candidateIndices: [Int32]?,
        recordMatches: Bool,
        matchedIndices: inout [Int32]
    ) -> [FileItem]? {
        var ranked = RankedTopItems(limit: maxResults)
        var scratch = FuzzyMatchScratch()
        var combinedMask: UInt64 = 0
        for term in terms { combinedMask |= term.mask }

        let completed: Bool = items.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }
            let itemCount = buf.count
            if let candidateIndices {
                for (step, rawIndex) in candidateIndices.enumerated() {
                    if step.isMultiple(of: 256), currentTaskIsCancelled() { return false }
                    let index = Int(rawIndex)
                    guard index < itemCount else { continue }
                    let itemPtr = base.advanced(by: index)
                    guard ((itemPtr.pointee.charMask | itemPtr.pointee.nameCharMask) & combinedMask) == combinedMask,
                          let totalScore = scoreAllTerms(terms: terms, itemPtr: itemPtr, scratch: &scratch) else {
                        continue
                    }
                    if recordMatches { matchedIndices.append(rawIndex) }
                    ranked.insert(index: index, score: totalScore, items: buf)
                }
            } else {
                for index in 0..<itemCount {
                    if index.isMultiple(of: 256), currentTaskIsCancelled() { return false }
                    let itemPtr = base.advanced(by: index)
                    guard ((itemPtr.pointee.charMask | itemPtr.pointee.nameCharMask) & combinedMask) == combinedMask,
                          let totalScore = scoreAllTerms(terms: terms, itemPtr: itemPtr, scratch: &scratch) else {
                        continue
                    }
                    if recordMatches { matchedIndices.append(Int32(index)) }
                    ranked.insert(index: index, score: totalScore, items: buf)
                }
            }
            return true
        }
        guard completed else { return nil }
        return ranked.sortedItems(from: items)
    }

    @inline(__always)
    private nonisolated static func scoreAllTerms(
        terms: [FileSearchTerm],
        itemPtr: UnsafePointer<FileItem>,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        // Fail fast with cheap linear subsequence checks across ALL terms before
        // paying for 2D DP scoring on any term.
        if itemPtr.pointee.nameIsSuffixOfPath {
            let isASCII = itemPtr.pointee.isASCII
            for term in terms {
                guard FuzzyMatcher.containsSubsequence(
                    query: term.fuzzy,
                    candidate: itemPtr.pointee.relativePath,
                    candidateIsASCII: isASCII
                ) else { return nil }
            }
        }
        var totalScore = 0
        for term in terms {
            guard let termScore = score(term: term, itemPtr: itemPtr, scratch: &scratch) else {
                return nil
            }
            totalScore += termScore
        }
        return totalScore
    }

    // MARK: - Scoring

    private nonisolated static func score(
        term: FileSearchTerm,
        itemPtr: UnsafePointer<FileItem>,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        // Single-pass fast path for 1-byte ASCII queries on ASCII items.
        if let qByte = term.fuzzy.singleASCIIByte,
           itemPtr.pointee.isASCII,
           itemPtr.pointee.nameIsSuffixOfPath,
           (itemPtr.pointee.nameCharMask & slashBitMask) == 0 {
            return FuzzyMatcher.singleByteCombinedScore(
                queryByte: qByte,
                relativePath: itemPtr.pointee.relativePath,
                nameLength: itemPtr.pointee.name.utf8.count,
                nameStemLength: itemPtr.pointee.foldedNameStemCount,
                sameNameAndPath: itemPtr.pointee.sameNameAndPath,
                basenameLocationBonus: basenameLocationBonus,
                basenameExactBonus: basenameExactBonus,
                basenameStemExactBonus: basenameStemExactBonus,
                basenamePrefixBonus: basenamePrefixBonus,
                basenameSubstringBonus: basenameSubstringBonus,
                pathExactBonus: pathExactBonus,
                pathPrefixBonus: pathPrefixBonus,
                pathComponentExactBonus: pathComponentExactBonus,
                pathComponentPrefixBonus: pathComponentPrefixBonus,
                pathSubstringBonus: pathSubstringBonus
            )
        }

        if itemPtr.pointee.sameNameAndPath {
            return smartScoreBasename(term: term, itemPtr: itemPtr, scratch: &scratch)
        }

        let canMatchName = (itemPtr.pointee.nameCharMask & term.mask) == term.mask
        let canMatchPath = (itemPtr.pointee.charMask & term.mask) == term.mask

        if itemPtr.pointee.nameIsSuffixOfPath {
            guard canMatchPath,
                  let pathScore = smartScorePath(term: term, itemPtr: itemPtr, scratch: &scratch) else {
                return nil
            }
            guard canMatchName else { return pathScore }
            if let nameScore = smartScoreBasename(term: term, itemPtr: itemPtr, scratch: &scratch) {
                return max(nameScore, pathScore)
            }
            return pathScore
        }

        let nameScore = canMatchName ? smartScoreBasename(term: term, itemPtr: itemPtr, scratch: &scratch) : nil
        let pathScore = canMatchPath ? smartScorePath(term: term, itemPtr: itemPtr, scratch: &scratch) : nil
        switch (nameScore, pathScore) {
        case let (name?, path?): return max(name, path)
        case let (name?, nil): return name
        case let (nil, path?): return path
        case (nil, nil): return nil
        }
    }

    private nonisolated static func smartScoreBasename(
        term: FileSearchTerm,
        itemPtr: UnsafePointer<FileItem>,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        guard let fuzzyScore = FuzzyMatcher.score(
            query: term.fuzzy,
            candidate: itemPtr.pointee.name,
            candidateIsASCII: itemPtr.pointee.isASCII,
            scratch: &scratch
        ) else { return nil }

        let tierBonus: Int
        if itemPtr.pointee.isASCII && term.isASCII {
            tierBonus = asciiBasenameTierBonus(
                rawName: itemPtr.pointee.name,
                foldedStemCount: itemPtr.pointee.foldedNameStemCount,
                foldedTermBytes: term.foldedASCIIBytes
            )
        } else {
            let folded = itemPtr.pointee.foldedName
            if folded == term.folded {
                tierBonus = basenameExactBonus
            } else if itemPtr.pointee.foldedNameStem == term.folded {
                tierBonus = basenameStemExactBonus
            } else if folded.hasPrefix(term.folded) {
                tierBonus = basenamePrefixBonus
            } else if folded.contains(term.folded) {
                tierBonus = basenameSubstringBonus
            } else {
                tierBonus = 0
            }
        }
        return fuzzyScore + basenameLocationBonus + tierBonus
    }

    private nonisolated static func smartScorePath(
        term: FileSearchTerm,
        itemPtr: UnsafePointer<FileItem>,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        guard let fuzzyScore = FuzzyMatcher.score(
            query: term.fuzzy,
            candidate: itemPtr.pointee.relativePath,
            candidateIsASCII: itemPtr.pointee.isASCII,
            scratch: &scratch
        ) else { return nil }

        if itemPtr.pointee.isASCII && term.isASCII {
            return fuzzyScore + asciiPathTierBonus(
                rawPath: itemPtr.pointee.relativePath,
                foldedTermBytes: term.foldedASCIIBytes,
                termContainsSlash: term.containsSlash
            )
        }

        let foldedCandidate = itemPtr.pointee.foldedRelativePath
        var tierBonus = 0
        if foldedCandidate == term.folded { return fuzzyScore + pathExactBonus }
        if foldedCandidate.hasPrefix(term.folded) { return fuzzyScore + pathPrefixBonus }
        if foldedCandidate.contains(term.folded) {
            tierBonus = pathSubstringBonus
            if !term.containsSlash {
                for component in foldedCandidate.split(separator: "/") {
                    if component == term.folded { return fuzzyScore + pathComponentExactBonus }
                    if component.hasPrefix(term.folded) {
                        tierBonus = max(tierBonus, pathComponentPrefixBonus)
                    }
                }
            }
        }
        return fuzzyScore + tierBonus
    }

    private nonisolated static func asciiBasenameTierBonus(
        rawName: String,
        foldedStemCount: Int,
        foldedTermBytes: [UInt8]
    ) -> Int {
        rawName.utf8.withContiguousStorageIfAvailable { nameBuf in
            foldedTermBytes.withUnsafeBufferPointer { termBuf in
                let nameLen = nameBuf.count
                let termLen = termBuf.count
                guard termLen > 0, nameLen >= termLen else { return 0 }

                if asciiCaseInsensitiveMatch(nameBuf, at: 0, termBuf) {
                    if nameLen == termLen { return basenameExactBonus }
                    if foldedStemCount == termLen { return basenameStemExactBonus }
                    return basenamePrefixBonus
                }

                let firstByte = termBuf[0]
                let firstUpper: UInt8 = (firstByte >= 97 && firstByte <= 122) ? (firstByte &- 32) : firstByte
                let maxStart = nameLen - termLen
                var index = 1
                while index <= maxStart {
                    let byte = nameBuf[index]
                    if (byte == firstByte || byte == firstUpper)
                        && asciiCaseInsensitiveMatch(nameBuf, at: index, termBuf) {
                        return basenameSubstringBonus
                    }
                    index += 1
                }
                return 0
            }
        } ?? 0
    }

    /// Zero-allocation UTF-8 byte boundary scan replacing `split(separator: "/")`
    /// directly on `relativePath` without requiring a materialized lowercased copy.
    private nonisolated static func asciiPathTierBonus(
        rawPath: String,
        foldedTermBytes: [UInt8],
        termContainsSlash: Bool
    ) -> Int {
        rawPath.utf8.withContiguousStorageIfAvailable { pathBuf in
            foldedTermBytes.withUnsafeBufferPointer { termBuf in
                let pathLen = pathBuf.count
                let termLen = termBuf.count
                guard termLen > 0, pathLen >= termLen else { return 0 }

                if asciiCaseInsensitiveMatch(pathBuf, at: 0, termBuf) {
                    return pathLen == termLen ? pathExactBonus : pathPrefixBonus
                }

                let firstByte = termBuf[0]
                let firstUpper: UInt8 = (firstByte >= 97 && firstByte <= 122) ? (firstByte &- 32) : firstByte
                let maxStart = pathLen - termLen
                var bonus = 0
                var index = 1
                while index <= maxStart {
                    let byte = pathBuf[index]
                    if (byte == firstByte || byte == firstUpper)
                        && asciiCaseInsensitiveMatch(pathBuf, at: index, termBuf) {
                        if termContainsSlash { return pathSubstringBonus }
                        if pathBuf[index - 1] == 47 { // "/"
                            let after = index + termLen
                            if after == pathLen || pathBuf[after] == 47 {
                                return pathComponentExactBonus
                            }
                            if bonus < pathComponentPrefixBonus { bonus = pathComponentPrefixBonus }
                        } else if bonus < pathSubstringBonus {
                            bonus = pathSubstringBonus
                        }
                    }
                    index += 1
                }
                return bonus
            }
        } ?? 0
    }

    @inline(__always)
    private nonisolated static func asciiCaseInsensitiveMatch(
        _ haystack: UnsafeBufferPointer<UInt8>,
        at offset: Int,
        _ foldedNeedle: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        for index in 0..<foldedNeedle.count {
            let byte = haystack[offset + index]
            let folded = (byte >= 65 && byte <= 90) ? (byte &+ 32) : byte
            if folded != foldedNeedle[index] { return false }
        }
        return true
    }

    private nonisolated static func topAlphabeticalItems(_ items: [FileItem]) -> [FileItem] {
        var top = AlphabeticalTopIndices(limit: maxResults)
        let completed: Bool = items.withUnsafeBufferPointer { buf in
            for index in 0..<buf.count {
                if index.isMultiple(of: 256), currentTaskIsCancelled() { return false }
                top.insert(index, items: buf)
            }
            return true
        }
        guard completed else { return [] }
        return top.sortedItems(from: items)
    }

    private nonisolated static func currentTaskIsCancelled() -> Bool {
        withUnsafeCurrentTask { $0?.isCancelled ?? false }
    }

    // MARK: - Indexing (runs off the main actor)

    /// Builds the file list for `root`: git-aware first, filesystem walk second.
    nonisolated static func buildIndex(root: String) -> [FileItem] {
        if currentTaskIsCancelled() { return [] }
        let normalizedRoot = normalize(root)

        // Skip spawning `git` on local directories that aren't inside a work tree.
        let skipGit = GitStatus.isOnLocalVolume(path: normalizedRoot)
            && GitStatus.findWorkTreeRoot(from: normalizedRoot) == nil
        if !skipGit, let gitFiles = gitListFilesIncludingDevConfig(root: normalizedRoot) {
            return gitFiles
        }
        return walkFilesystem(root: normalizedRoot)
    }

    private nonisolated static func isDevConfigFile(_ name: String) -> Bool {
        name.hasPrefix(".env") || name.hasPrefix(".dev.vars")
    }

    /// Runs `git ls-files` for tracked/untracked files and ignored `.env*`/`.dev.vars*`
    /// files concurrently (pruning ignored directories via `--directory`), avoiding
    /// a full filesystem walk across build artifacts and framework bundles.
    private nonisolated static func gitListFilesIncludingDevConfig(root: String) -> [FileItem]? {
        if currentTaskIsCancelled() { return [] }

        final class IgnoredBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [FileItem] = []

            func set(_ items: [FileItem]) {
                lock.lock()
                value = items
                lock.unlock()
            }

            func get() -> [FileItem] {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let ignoredBox = IgnoredBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            if let ignored = gitListIgnoredDevConfigFiles(root: root) {
                ignoredBox.set(ignored)
            }
        }

        let gitFiles = gitListFiles(root: root)
        group.wait()

        guard var merged = gitFiles else { return nil }
        if currentTaskIsCancelled() { return [] }

        let ignoredDevFiles = ignoredBox.get()
        if !ignoredDevFiles.isEmpty && merged.count < maxIndexedFiles {
            var seenDevPaths = Set<String>()
            for item in merged where isDevConfigFile(item.name) {
                seenDevPaths.insert(item.path)
            }
            for item in ignoredDevFiles where merged.count < maxIndexedFiles {
                if currentTaskIsCancelled() { return [] }
                if seenDevPaths.insert(item.path).inserted { merged.append(item) }
            }
        }
        return merged
    }

    private nonisolated static func gitListFiles(root: String) -> [FileItem]? {
        if currentTaskIsCancelled() { return [] }
        let invocation = ProcessInvocation.developerTool(
            "git",
            arguments: ["-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            timeout: .seconds(30),
            standardOutputLimit: 32 * 1_024 * 1_024
        )
        guard let result = try? ProcessRunner.runBlocking(invocation) else { return nil }
        if currentTaskIsCancelled() { return [] }
        return parseGitNulOutput(result.standardOutput, root: root, onlyDevConfig: false)
    }

    private nonisolated static func gitListIgnoredDevConfigFiles(root: String) -> [FileItem]? {
        if currentTaskIsCancelled() { return [] }
        let invocation = ProcessInvocation.developerTool(
            "git",
            arguments: [
                "-C", root,
                "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z",
            ],
            timeout: .seconds(15),
            standardOutputLimit: 4 * 1_024 * 1_024
        )
        guard let result = try? ProcessRunner.runBlocking(invocation) else { return nil }
        if currentTaskIsCancelled() { return [] }
        return parseGitNulOutput(result.standardOutput, root: root, onlyDevConfig: true)
    }

    private nonisolated static func parseGitNulOutput(
        _ data: Data,
        root: String,
        onlyDevConfig: Bool
    ) -> [FileItem] {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var items: [FileItem] = []
        if !onlyDevConfig { items.reserveCapacity(min(4_096, maxIndexedFiles)) }

        let cancelled: Bool = data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let total = bytes.count
            var start = 0
            while start < total {
                var end = start
                while end < total && bytes[end] != 0 { end += 1 }
                let length = end - start
                if length > 0 {
                    if items.count.isMultiple(of: 256), currentTaskIsCancelled() { return true }
                    // `--directory` marks ignored directories with a trailing `/`; skip them.
                    if !(onlyDevConfig && bytes[end - 1] == 47) {
                        let relativePath = String(
                            decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]),
                            as: UTF8.self
                        )
                        if !relativePath.isEmpty {
                            let name = FileItem.lastPathComponent(of: relativePath)
                            if !onlyDevConfig || (isDevConfigFile(name) && !hasSkippedDirectoryComponent(relativePath)) {
                                items.append(FileItem(
                                    path: prefix + relativePath,
                                    relativePath: relativePath,
                                    name: name
                                ))
                                if items.count >= maxIndexedFiles { break }
                            }
                        }
                    }
                }
                start = end + 1
            }
            return false
        }
        return cancelled ? [] : items
    }

    private nonisolated static func hasSkippedDirectoryComponent(_ relativePath: String) -> Bool {
        guard relativePath.utf8.contains(47) else { return false }
        var start = relativePath.startIndex
        while let slash = relativePath[start...].firstIndex(of: "/") {
            if skippedDirectories.contains(String(relativePath[start..<slash])) { return true }
            start = relativePath.index(after: slash)
        }
        return false
    }

    /// Filesystem fallback: iterative POSIX `opendir`/`readdir` pruned walk that
    /// skips known build/cache directories, never follows symlinks, and collects
    /// regular files only.
    private nonisolated static func walkFilesystem(
        root: String,
        includeName: (@Sendable (String) -> Bool)? = nil
    ) -> [FileItem] {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var items: [FileItem] = []
        items.reserveCapacity(1_024)
        var visitedEntries = 0
        var stack: [(absPath: String, relPrefix: String, depth: Int)] = [(root, "", 0)]
        stack.reserveCapacity(64)

        while let current = stack.popLast() {
            if currentTaskIsCancelled() { return [] }
            guard let dir = opendir(current.absPath) else { continue }
            defer { closedir(dir) }

            let dirPrefix = current.absPath.hasSuffix("/") ? current.absPath : current.absPath + "/"
            while let entryPtr = readdir(dir) {
                if visitedEntries.isMultiple(of: 256), currentTaskIsCancelled() { return [] }
                visitedEntries += 1

                let nameLen = Int(entryPtr.pointee.d_namlen)
                if nameLen == 0 { continue }

                let isDotOrDotDot: Bool = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { raw in
                        (nameLen == 1 && raw[0] == 46)
                            || (nameLen == 2 && raw[0] == 46 && raw[1] == 46)
                    }
                }
                if isDotOrDotDot { continue }

                let dtype = Int32(entryPtr.pointee.d_type)
                if dtype != DT_REG && dtype != DT_DIR && dtype != DT_UNKNOWN { continue }

                let name: String = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { raw in
                        String(decoding: UnsafeBufferPointer(start: raw, count: nameLen), as: UTF8.self)
                    }
                }

                let isDir: Bool
                let isReg: Bool
                if dtype == DT_DIR {
                    isDir = true; isReg = false
                } else if dtype == DT_REG {
                    isDir = false; isReg = true
                } else {
                    var info = stat()
                    guard lstat(dirPrefix + name, &info) == 0 else { continue }
                    let kind = info.st_mode & S_IFMT
                    isDir = kind == S_IFDIR
                    isReg = kind == S_IFREG
                }

                if isDir {
                    if current.depth < maxWalkDepth && !skippedDirectories.contains(name) {
                        let childRel = current.relPrefix.isEmpty ? (name + "/") : (current.relPrefix + name + "/")
                        stack.append((dirPrefix + name, childRel, current.depth + 1))
                    }
                    continue
                }

                guard isReg else { continue }
                if let includeName, !includeName(name) { continue }

                let relativePath = current.relPrefix.isEmpty ? name : (current.relPrefix + name)
                items.append(FileItem(path: prefix + relativePath, relativePath: relativePath, name: name))
                if items.count >= maxIndexedFiles { return items }
            }
        }
        return items
    }

    /// Standardizes the root so idempotency checks compare apples to apples
    /// (expands `~`, resolves symlinks, resolves `..`, strips a trailing slash).
    nonisolated static func normalize(_ root: String) -> String {
        let expanded = (root as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        let canonicalPath = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        var path = canonicalPath ?? url.resolvingSymlinksInPath().path
        if path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

// MARK: - Private Search Data Structures & Prefix Cache

private struct FileSearchTerm: Sendable {
    let folded: String
    let foldedASCIIBytes: [UInt8]
    let fuzzy: FuzzyMatcher.PreparedQuery
    let mask: UInt64
    let isASCII: Bool
    let containsSlash: Bool

    init(_ text: String) {
        let prepared = FuzzyMatcher.PreparedQuery(text)
        fuzzy = prepared
        isASCII = prepared.isASCII
        if prepared.isASCII {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf8.count)
            for byte in text.utf8 {
                bytes.append((byte >= 65 && byte <= 90) ? (byte &+ 32) : byte)
            }
            foldedASCIIBytes = bytes
            folded = String(decoding: bytes, as: UTF8.self)
        } else {
            foldedASCIIBytes = []
            folded = text.lowercased()
        }
        mask = FileItem.computeCharMask(for: text)
        containsSlash = folded.utf8.contains(47)
    }
}

@inline(__always)
private func compareFoldedRelativePath(_ lhs: UnsafePointer<FileItem>, _ rhs: UnsafePointer<FileItem>) -> Int {
    if lhs.pointee.isASCII && rhs.pointee.isASCII {
        let cmp: Int? = lhs.pointee.relativePath.utf8.withContiguousStorageIfAvailable { lBuf -> Int? in
            rhs.pointee.relativePath.utf8.withContiguousStorageIfAvailable { rBuf -> Int in
                let limit = min(lBuf.count, rBuf.count)
                for index in 0..<limit {
                    let lb = lBuf[index]
                    let rb = rBuf[index]
                    let lf = (lb >= 65 && lb <= 90) ? (lb &+ 32) : lb
                    let rf = (rb >= 65 && rb <= 90) ? (rb &+ 32) : rb
                    if lf != rf { return lf < rf ? -1 : 1 }
                }
                if lBuf.count != rBuf.count { return lBuf.count < rBuf.count ? -1 : 1 }
                return 0
            }
        } ?? nil
        if let cmp { return cmp }
    }
    let lf = lhs.pointee.foldedRelativePath
    let rf = rhs.pointee.foldedRelativePath
    if lf != rf { return lf < rf ? -1 : 1 }
    return 0
}

private struct RankedIndex {
    let index: Int
    let score: Int
}

/// Min-heap of POD `(index, score)` pairs keeping the best `limit` items
/// without copying `FileItem` structs or invoking escaping comparator closures.
private struct RankedTopItems {
    private let limit: Int
    private var heap: [RankedIndex] = []

    init(limit: Int) {
        self.limit = limit
        heap.reserveCapacity(limit)
    }

    mutating func insert(index: Int, score: Int, items: UnsafeBufferPointer<FileItem>) {
        let candidate = RankedIndex(index: index, score: score)
        if heap.count < limit {
            heap.append(candidate)
            bubbleUp(from: heap.count - 1, items: items)
            return
        }
        let worst = heap[0]
        if score < worst.score { return }
        if score == worst.score && !Self.isBetter(candidate, worst, items: items) { return }
        heap[0] = candidate
        bubbleDown(from: 0, items: items)
    }

    func sortedItems(from items: [FileItem]) -> [FileItem] {
        items.withUnsafeBufferPointer { buf in
            let sorted = heap.sorted { Self.isBetter($0, $1, items: buf) }
            var result: [FileItem] = []
            result.reserveCapacity(sorted.count)
            for entry in sorted { result.append(buf[entry.index]) }
            return result
        }
    }

    @inline(__always)
    private static func isBetter(
        _ lhs: RankedIndex,
        _ rhs: RankedIndex,
        items: UnsafeBufferPointer<FileItem>
    ) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        guard let base = items.baseAddress else { return false }
        let lPtr = base.advanced(by: lhs.index)
        let rPtr = base.advanced(by: rhs.index)
        if lPtr.pointee.relativePathCount != rPtr.pointee.relativePathCount {
            return lPtr.pointee.relativePathCount < rPtr.pointee.relativePathCount
        }
        let foldedOrder = compareFoldedRelativePath(lPtr, rPtr)
        if foldedOrder != 0 { return foldedOrder < 0 }
        return lPtr.pointee.relativePath < rPtr.pointee.relativePath
    }

    private mutating func bubbleUp(from index: Int, items: UnsafeBufferPointer<FileItem>) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard Self.isBetter(heap[parent], heap[child], items: items) else { break }
            heap.swapAt(parent, child)
            child = parent
        }
    }

    private mutating func bubbleDown(from index: Int, items: UnsafeBufferPointer<FileItem>) {
        var parent = index
        while true {
            let left = parent * 2 + 1
            guard left < heap.count else { return }
            let right = left + 1
            var worst = left
            if right < heap.count, Self.isBetter(heap[left], heap[right], items: items) { worst = right }
            guard !Self.isBetter(heap[worst], heap[parent], items: items) else { return }
            heap.swapAt(parent, worst)
            parent = worst
        }
    }
}

/// Min-heap of integer indices for empty-query alphabetical browsing.
private struct AlphabeticalTopIndices {
    private let limit: Int
    private var heap: [Int] = []

    init(limit: Int) {
        self.limit = limit
        heap.reserveCapacity(limit)
    }

    mutating func insert(_ index: Int, items: UnsafeBufferPointer<FileItem>) {
        if heap.count < limit {
            heap.append(index)
            bubbleUp(from: heap.count - 1, items: items)
            return
        }
        guard Self.isBefore(index, heap[0], items: items) else { return }
        heap[0] = index
        bubbleDown(from: 0, items: items)
    }

    func sortedItems(from items: [FileItem]) -> [FileItem] {
        items.withUnsafeBufferPointer { buf in
            let sorted = heap.sorted { Self.isBefore($0, $1, items: buf) }
            var result: [FileItem] = []
            result.reserveCapacity(sorted.count)
            for index in sorted { result.append(buf[index]) }
            return result
        }
    }

    @inline(__always)
    private static func isBefore(_ lhs: Int, _ rhs: Int, items: UnsafeBufferPointer<FileItem>) -> Bool {
        guard let base = items.baseAddress else { return false }
        let lPtr = base.advanced(by: lhs)
        let rPtr = base.advanced(by: rhs)
        let foldedOrder = compareFoldedRelativePath(lPtr, rPtr)
        if foldedOrder != 0 { return foldedOrder < 0 }
        return lPtr.pointee.relativePath < rPtr.pointee.relativePath
    }

    private mutating func bubbleUp(from index: Int, items: UnsafeBufferPointer<FileItem>) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard Self.isBefore(heap[parent], heap[child], items: items) else { break }
            heap.swapAt(parent, child)
            child = parent
        }
    }

    private mutating func bubbleDown(from index: Int, items: UnsafeBufferPointer<FileItem>) {
        var parent = index
        while true {
            let left = parent * 2 + 1
            guard left < heap.count else { return }
            let right = left + 1
            var worst = left
            if right < heap.count, Self.isBefore(heap[left], heap[right], items: items) { worst = right }
            guard !Self.isBefore(heap[worst], heap[parent], items: items) else { return }
            heap.swapAt(parent, worst)
            parent = worst
        }
    }
}

private struct FileCorpusFingerprint: Equatable, Sendable {
    let storageAddress: UInt
    let itemCount: Int
    let sampleHash: Int

    init(items: [FileItem]) {
        let total = items.count
        self.itemCount = total
        let (addr, hash) = items.withUnsafeBufferPointer { buf -> (UInt, Int) in
            let address = UInt(bitPattern: buf.baseAddress)
            var hasher = Hasher()
            hasher.combine(total)
            if total > 0 {
                hasher.combine(buf[0].path)
                hasher.combine(buf[total / 4].path)
                hasher.combine(buf[total / 2].path)
                hasher.combine(buf[(total * 3) / 4].path)
                hasher.combine(buf[total - 1].path)
            }
            return (address, hasher.finalize())
        }
        self.storageAddress = addr
        self.sampleHash = hash
    }
}

/// Thread-safe cache storing all matching indices for up to the last 4 queries
/// on the active corpus so incremental typing (`"f"` -> `"fi"` -> `"fil"` ->
/// `"file"`) filters only the prior matching subset with 100% exact ranking.
private final class IncrementalFileFilterCache: @unchecked Sendable {
    static let shared = IncrementalFileFilterCache()

    private struct Entry {
        let fingerprint: FileCorpusFingerprint
        let terms: [String]
        let matchingIndices: [Int32]
    }

    private static let maxEntries = 4
    private let lock = NSLock()
    private var entries: [Entry] = []

    func narrowestMatchingIndices(
        for fingerprint: FileCorpusFingerprint,
        terms: [String]
    ) -> [Int32]? {
        lock.lock()
        defer { lock.unlock() }

        var best: [Int32]?
        for entry in entries where entry.fingerprint == fingerprint {
            guard Self.strictlyExtends(previousTerms: entry.terms, currentTerms: terms) else { continue }
            if let existing = best {
                if entry.matchingIndices.count < existing.count { best = entry.matchingIndices }
            } else {
                best = entry.matchingIndices
            }
        }
        return best
    }

    func store(fingerprint: FileCorpusFingerprint, terms: [String], matchingIndices: [Int32]) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = entries.first, existing.fingerprint != fingerprint {
            entries.removeAll(keepingCapacity: true)
        }
        entries.removeAll { $0.terms == terms }
        if entries.count >= Self.maxEntries { entries.removeFirst() }
        entries.append(Entry(fingerprint: fingerprint, terms: terms, matchingIndices: matchingIndices))
    }

    private static func strictlyExtends(previousTerms: [String], currentTerms: [String]) -> Bool {
        guard previousTerms != currentTerms, !previousTerms.isEmpty, !currentTerms.isEmpty else {
            return false
        }
        for prev in previousTerms {
            var covered = false
            for curr in currentTerms where curr.contains(prev) {
                covered = true
                break
            }
            if !covered { return false }
        }
        return true
    }
}
