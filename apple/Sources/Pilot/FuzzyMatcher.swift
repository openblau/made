import Foundation

/// Best-alignment fuzzy scoring for the editor's file finder.
///
/// A match is a case-insensitive subsequence, but unlike a greedy matcher this
/// scorer considers every viable alignment and keeps the best one. That matters
/// for paths such as `archive/a---FileFinder.swift`: typing `ff` should select the
/// tight run in `FileFinder`, not commit to an earlier, scattered `f...f` pair.
///
/// The dynamic program is O(query × candidate), with a linear subsequence
/// preflight that rejects the common no-match case before allocating score rows.
/// `PreparedQuery` lets FileFinder parse the query once rather than rebuilding
/// its scalar array for every indexed path.
/// Reusable DP buffer for `FuzzyMatcher.score` so repeated scoring across
/// hundreds of thousands of candidates allocates zero heap memory per file.
struct FuzzyMatchScratch {
    fileprivate var storage: [Int] = []

    init() {}

    fileprivate mutating func ensureCapacity(_ totalInts: Int) {
        if storage.count < totalInts {
            storage = [Int](repeating: 0, count: totalInts)
        }
    }
}

enum FuzzyMatcher {
    struct PreparedQuery: Sendable {
        fileprivate let scalars: [UnicodeScalar]
        fileprivate let asciiBytes: [UInt8]
        let isASCII: Bool

        init(_ query: String) {
            var allASCII = true
            var bytes: [UInt8] = []
            bytes.reserveCapacity(query.utf8.count)
            for byte in query.utf8 {
                if byte >= 128 {
                    allASCII = false
                    break
                }
                bytes.append((byte >= 65 && byte <= 90) ? (byte &+ 32) : byte)
            }
            isASCII = allASCII
            asciiBytes = allASCII ? bytes : []
            scalars = query.unicodeScalars.map(FuzzyMatcher.lowercased)
        }

        var isEmpty: Bool { isASCII ? asciiBytes.isEmpty : scalars.isEmpty }
        var singleASCIIByte: UInt8? {
            isASCII && asciiBytes.count == 1 ? asciiBytes[0] : nil
        }
    }

    // Consecutive characters must beat several individually-good boundary
    // hits; otherwise `a_x_b_c` can incorrectly outrank the compact `abc`.
    private static let consecutiveBonus = 32
    private static let boundaryBonus = 30
    private static let startBonus = 35
    private static let basenameBonus = 20
    private static let leadingPenalty = -3
    private static let gapPenalty = -2
    private static let impossible = Int.min / 4

    /// Convenience entry point used by focused tests and one-off callers.
    static func score(query: String, candidate: String) -> Int? {
        var scratch = FuzzyMatchScratch()
        return score(query: PreparedQuery(query), candidate: candidate, scratch: &scratch)
    }

    /// Returns the score of the best subsequence alignment, or `nil` when the
    /// prepared query cannot be found in `candidate`.
    static func score(query: PreparedQuery, candidate: String) -> Int? {
        var scratch = FuzzyMatchScratch()
        return score(query: query, candidate: candidate, scratch: &scratch)
    }

    /// Fast linear subsequence preflight for ASCII queries/candidates. Lets
    /// multi-term filters reject candidates that fail any term before paying
    /// for 2D DP scoring on earlier terms.
    static func containsSubsequence(
        query: PreparedQuery,
        candidate: String,
        candidateIsASCII: Bool
    ) -> Bool {
        if query.isEmpty { return true }
        if query.isASCII && candidateIsASCII {
            if let matched = candidate.utf8.withContiguousStorageIfAvailable({ cBuf -> Bool in
                let qCount = query.asciiBytes.count
                let cCount = cBuf.count
                if cCount < qCount { return false }
                return query.asciiBytes.withUnsafeBufferPointer { qBuf in
                    var qIndex = 0
                    var target = qBuf[0]
                    for cIndex in 0..<cCount {
                        if lowerASCII(cBuf[cIndex]) == target {
                            qIndex += 1
                            if qIndex == qCount { return true }
                            target = qBuf[qIndex]
                        }
                    }
                    return false
                }
            }) {
                return matched
            }
        }
        return containsSubsequence(query.scalars, in: candidate.unicodeScalars)
    }

    /// Zero-allocation scoring entry point reusing caller-owned DP buffers.
    /// Uses a direct ASCII UTF-8 byte path when both query and candidate are
    /// ASCII, falling back cleanly to Unicode scalar scoring otherwise.
    static func score(
        query: PreparedQuery,
        candidate: String,
        candidateIsASCII: Bool? = nil,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        if query.isEmpty { return 0 }

        if query.isASCII {
            var usedASCIIFastPath = false
            let fastResult: Int? = candidate.utf8.withContiguousStorageIfAvailable { buffer in
                let isASCII: Bool
                if let candidateIsASCII {
                    isASCII = candidateIsASCII
                } else {
                    isASCII = Self.isAllASCII(buffer)
                }
                guard isASCII else { return nil }
                usedASCIIFastPath = true
                return Self.scoreASCII(queryBytes: query.asciiBytes, candidate: buffer, scratch: &scratch)
            } ?? nil
            if usedASCIIFastPath {
                return fastResult
            }
        }

        return scoreScalars(query: query, candidate: candidate, scratch: &scratch)
    }

    /// Single-pass combined fuzzy + tier scoring for 1-byte ASCII queries on
    /// ASCII paths where `name` is a suffix of `relativePath`. Computes the
    /// exact `max(nameScore, pathScore)` in one linear pass over `relativePath`
    /// without touching `foldedRelativePath`, `foldedName`, or doing separate
    /// backward `'/'` scans.
    static func singleByteCombinedScore(
        queryByte: UInt8,
        relativePath: String,
        nameLength: Int,
        nameStemLength: Int,
        sameNameAndPath: Bool,
        basenameLocationBonus: Int,
        basenameExactBonus: Int,
        basenameStemExactBonus: Int,
        basenamePrefixBonus: Int,
        basenameSubstringBonus: Int,
        pathExactBonus: Int,
        pathPrefixBonus: Int,
        pathComponentExactBonus: Int,
        pathComponentPrefixBonus: Int,
        pathSubstringBonus: Int
    ) -> Int? {
        relativePath.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            let pathLen = buf.count
            guard pathLen > 0 else { return nil }
            let upperByte: UInt8 = (queryByte >= 97 && queryByte <= 122) ? (queryByte &- 32) : queryByte

            // Locate the last '/' in relativePath (usually pathLen - nameLen - 1).
            var basenameStart = 0
            if !sameNameAndPath {
                let expectedSlash = pathLen - nameLength - 1
                if expectedSlash >= 0 && buf[expectedSlash] == 47 {
                    basenameStart = expectedSlash + 1
                } else {
                    var scan = pathLen - 1
                    while scan >= 0 {
                        if buf[scan] == 47 {
                            basenameStart = scan + 1
                            break
                        }
                        scan -= 1
                    }
                }
            }

            let nameOffset = pathLen - nameLength
            var bestPathFuzzy = impossible
            var bestNameFuzzy = impossible
            var pathTier = 0
            var nameTier = 0
            let isSlashQuery = queryByte == 47

            for index in 0..<pathLen {
                let byte = buf[index]
                if byte == queryByte || byte == upperByte {
                    // Path fuzzy score at `index`
                    var pPos = 0
                    if index == basenameStart {
                        pPos += startBonus
                    } else if index == 0 || isASCIIBoundary(previous: buf[index - 1], current: byte) {
                        pPos += boundaryBonus
                    }
                    if index >= basenameStart {
                        pPos += basenameBonus
                    }
                    let pScore = pPos + leadingPenalty * index
                    if pScore > bestPathFuzzy { bestPathFuzzy = pScore }

                    // Path tier bonus at `index`
                    if index == 0 {
                        let t = pathLen == 1 ? pathExactBonus : pathPrefixBonus
                        if t > pathTier { pathTier = t }
                    } else if isSlashQuery {
                        if pathSubstringBonus > pathTier { pathTier = pathSubstringBonus }
                    } else if buf[index - 1] == 47 {
                        let t = (index + 1 == pathLen || buf[index + 1] == 47)
                            ? pathComponentExactBonus
                            : pathComponentPrefixBonus
                        if t > pathTier { pathTier = t }
                    } else if pathSubstringBonus > pathTier {
                        pathTier = pathSubstringBonus
                    }

                    // Basename fuzzy score + tier bonus when inside `name` suffix
                    if index >= nameOffset {
                        let nIdx = index - nameOffset
                        var nPos = basenameBonus
                        if nIdx == 0 {
                            nPos += startBonus
                        } else if isASCIIBoundary(previous: buf[index - 1], current: byte) {
                            nPos += boundaryBonus
                        }
                        let nScore = nPos + leadingPenalty * nIdx
                        if nScore > bestNameFuzzy { bestNameFuzzy = nScore }

                        if nIdx == 0 {
                            let nt: Int
                            if nameLength == 1 {
                                nt = basenameExactBonus
                            } else if nameStemLength == 1 {
                                nt = basenameStemExactBonus
                            } else {
                                nt = basenamePrefixBonus
                            }
                            if nt > nameTier { nameTier = nt }
                        } else if basenameSubstringBonus > nameTier {
                            nameTier = basenameSubstringBonus
                        }
                    }
                }
            }

            if bestPathFuzzy == impossible { return nil }
            let pathTotal = bestPathFuzzy + pathTier
            if bestNameFuzzy == impossible { return pathTotal }
            let nameTotal = bestNameFuzzy + basenameLocationBonus + nameTier
            return sameNameAndPath ? nameTotal : max(nameTotal, pathTotal)
        } ?? nil
    }

    // MARK: - ASCII Fast Path

    @inline(__always)
    private static func isAllASCII(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        for index in 0..<buffer.count where buffer[index] >= 128 {
            return false
        }
        return true
    }

    private static func scoreASCII(
        queryBytes: [UInt8],
        candidate: UnsafeBufferPointer<UInt8>,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        let qCount = queryBytes.count
        let cCount = candidate.count
        if cCount < qCount { return nil }

        if qCount == 1 {
            return singleByteScore(queryBytes[0], in: candidate)
        }
        if qCount == 2 {
            return twoByteScore(queryBytes[0], queryBytes[1], in: candidate)
        }

        return queryBytes.withUnsafeBufferPointer { qBuf in
            // Single contiguous scratch buffer: [prev(cCount) | curr(cCount) | minPos(qCount) | maxPos(qCount)]
            let minOffset = cCount * 2
            let maxOffset = minOffset + qCount
            scratch.ensureCapacity(maxOffset + qCount)

            return scratch.storage.withUnsafeMutableBufferPointer { buf in
                // Forward greedy scan: rejects non-matches in one tight pass AND
                // records the earliest possible match position `minPos[row]`.
                var qIndex = 0
                var target = qBuf[0]
                for cIndex in 0..<cCount {
                    if lowerASCII(candidate[cIndex]) == target {
                        buf[minOffset + qIndex] = cIndex
                        qIndex += 1
                        if qIndex == qCount { break }
                        target = qBuf[qIndex]
                    }
                }
                guard qIndex == qCount else { return nil }

                // Reverse greedy scan: records the latest possible match position
                // `maxPos[row]`, shrinking each DP row to `[minPos[r]...maxPos[r]]`.
                var rQuery = qCount - 1
                var rTarget = qBuf[rQuery]
                var rIndex = cCount - 1
                while rIndex >= 0 {
                    if lowerASCII(candidate[rIndex]) == rTarget {
                        buf[maxOffset + rQuery] = rIndex
                        if rQuery == 0 { break }
                        rQuery -= 1
                        rTarget = qBuf[rQuery]
                    }
                    rIndex -= 1
                }

                var basenameStart = 0
                var scan = cCount - 1
                while scan >= 0 {
                    if candidate[scan] == 47 { // "/"
                        basenameStart = scan + 1
                        break
                    }
                    scan -= 1
                }

                var prevOffset = 0
                var currOffset = cCount

                // Row 0: evaluate only within `[minPos[0]...maxPos[0]]`.
                let row0Min = buf[minOffset]
                let row0Max = buf[maxOffset]
                let firstQueryByte = qBuf[0]
                for cIndex in row0Min...row0Max {
                    if lowerASCII(candidate[cIndex]) == firstQueryByte {
                        let positional = asciiPositionBonus(
                            candidate: candidate,
                            index: cIndex,
                            basenameStart: basenameStart
                        )
                        buf[prevOffset + cIndex] = positional + leadingPenalty * cIndex
                    } else {
                        buf[prevOffset + cIndex] = impossible
                    }
                }

                var prevMin = row0Min
                var prevMax = row0Max

                for row in 1..<qCount {
                    let qByte = qBuf[row]
                    let currMin = buf[minOffset + row]
                    let currMax = buf[maxOffset + row]
                    var bestGappedPrefix = impossible

                    // Fold any prior positions strictly before `currMin - 1`.
                    let preEnd = min(prevMax, currMin - 2)
                    if prevMin <= preEnd {
                        for priorIndex in prevMin...preEnd {
                            let priorVal = buf[prevOffset + priorIndex]
                            if priorVal != impossible {
                                let candidatePrefix = priorVal - gapPenalty * priorIndex
                                if candidatePrefix > bestGappedPrefix {
                                    bestGappedPrefix = candidatePrefix
                                }
                            }
                        }
                    }

                    for cIndex in currMin...currMax {
                        buf[currOffset + cIndex] = impossible
                        let priorIndex = cIndex - 2
                        if priorIndex >= prevMin && priorIndex <= prevMax {
                            let priorVal = buf[prevOffset + priorIndex]
                            if priorVal != impossible {
                                let candidatePrefix = priorVal - gapPenalty * priorIndex
                                if candidatePrefix > bestGappedPrefix {
                                    bestGappedPrefix = candidatePrefix
                                }
                            }
                        }

                        guard lowerASCII(candidate[cIndex]) == qByte else { continue }

                        var transitionScore = impossible
                        let diagIndex = cIndex - 1
                        if diagIndex >= prevMin && diagIndex <= prevMax {
                            let diag = buf[prevOffset + diagIndex]
                            if diag != impossible {
                                transitionScore = diag + consecutiveBonus
                            }
                        }
                        if bestGappedPrefix != impossible {
                            let gapped = bestGappedPrefix + gapPenalty * diagIndex
                            if gapped > transitionScore {
                                transitionScore = gapped
                            }
                        }
                        if transitionScore != impossible {
                            buf[currOffset + cIndex] = transitionScore + asciiPositionBonus(
                                candidate: candidate,
                                index: cIndex,
                                basenameStart: basenameStart
                            )
                        }
                    }

                    swap(&prevOffset, &currOffset)
                    prevMin = currMin
                    prevMax = currMax
                }

                var best = impossible
                for cIndex in prevMin...prevMax {
                    let val = buf[prevOffset + cIndex]
                    if val > best { best = val }
                }
                return best == impossible ? nil : best
            }
        }
    }

    /// Single-pass register-only exact scorer for 2-byte ASCII queries (e.g.
    /// the 2nd keystroke while incremental typing) with zero scratch buffer writes.
    private static func twoByteScore(
        _ q0: UInt8,
        _ q1: UInt8,
        in candidate: UnsafeBufferPointer<UInt8>
    ) -> Int? {
        let cCount = candidate.count
        let u0: UInt8 = (q0 >= 97 && q0 <= 122) ? (q0 &- 32) : q0
        let u1: UInt8 = (q1 >= 97 && q1 <= 122) ? (q1 &- 32) : q1

        // Find first match of q0; if none or at last index, no 2-char match exists.
        var first0 = -1
        for index in 0..<(cCount - 1) {
            let byte = candidate[index]
            if byte == q0 || byte == u0 {
                first0 = index
                break
            }
        }
        guard first0 >= 0 else { return nil }

        // Confirm q1 appears after first0 before scanning backwards for '/'.
        var first1 = -1
        for index in (first0 + 1)..<cCount {
            let byte = candidate[index]
            if byte == q1 || byte == u1 {
                first1 = index
                break
            }
        }
        guard first1 >= 0 else { return nil }

        var basenameStart = 0
        var scan = cCount - 1
        while scan >= 0 {
            if candidate[scan] == 47 {
                basenameStart = scan + 1
                break
            }
            scan -= 1
        }

        var best = impossible
        var bestGappedPrefix = impossible
        var prevQ0 = asciiPositionBonus(candidate: candidate, index: first0, basenameStart: basenameStart)
            + leadingPenalty * first0

        for index in (first0 + 1)..<cCount {
            let byte = candidate[index]
            if byte == q1 || byte == u1 {
                var transition = impossible
                if prevQ0 != impossible {
                    transition = prevQ0 + consecutiveBonus
                }
                if bestGappedPrefix != impossible {
                    let gapped = bestGappedPrefix + gapPenalty * (index - 1)
                    if gapped > transition { transition = gapped }
                }
                if transition != impossible {
                    let score = transition + asciiPositionBonus(
                        candidate: candidate,
                        index: index,
                        basenameStart: basenameStart
                    )
                    if score > best { best = score }
                }
            }

            if prevQ0 != impossible {
                let gapped = prevQ0 - gapPenalty * (index - 1)
                if gapped > bestGappedPrefix { bestGappedPrefix = gapped }
            }
            if byte == q0 || byte == u0 {
                prevQ0 = asciiPositionBonus(candidate: candidate, index: index, basenameStart: basenameStart)
                    + leadingPenalty * index
            } else {
                prevQ0 = impossible
            }
        }

        return best == impossible ? nil : best
    }

    private static func singleByteScore(
        _ queryByte: UInt8,
        in candidate: UnsafeBufferPointer<UInt8>
    ) -> Int? {
        let cCount = candidate.count
        var basenameStart = 0
        var scan = cCount - 1
        while scan >= 0 {
            if candidate[scan] == 47 { // "/"
                basenameStart = scan + 1
                break
            }
            scan -= 1
        }

        let upperByte: UInt8 = (queryByte >= 97 && queryByte <= 122) ? (queryByte &- 32) : queryByte
        var best = impossible
        for index in 0..<cCount {
            let byte = candidate[index]
            if byte == queryByte || byte == upperByte {
                let score = asciiPositionBonus(
                    candidate: candidate,
                    index: index,
                    basenameStart: basenameStart
                ) + leadingPenalty * index
                if score > best { best = score }
            }
        }
        return best == impossible ? nil : best
    }

    @inline(__always)
    private static func asciiPositionBonus(
        candidate: UnsafeBufferPointer<UInt8>,
        index: Int,
        basenameStart: Int
    ) -> Int {
        var score = 0
        if index == basenameStart {
            score += startBonus
        } else if index == 0 || isASCIIBoundary(previous: candidate[index - 1], current: candidate[index]) {
            score += boundaryBonus
        }
        if index >= basenameStart {
            score += basenameBonus
        }
        return score
    }

    @inline(__always)
    private static func isASCIIBoundary(previous: UInt8, current: UInt8) -> Bool {
        switch previous {
        case 47, 95, 45, 46, 32: // "/", "_", "-", ".", " "
            return true
        default:
            let prevUpper = previous >= 65 && previous <= 90
            let currUpper = current >= 65 && current <= 90
            return !prevUpper && currUpper
        }
    }

    @inline(__always)
    private static func lowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte &+ 32) : byte
    }

    // MARK: - Unicode Scalar Fallback

    private static func scoreScalars(
        query: PreparedQuery,
        candidate: String,
        scratch: inout FuzzyMatchScratch
    ) -> Int? {
        // One-letter searches are extremely broad, so avoid allocating two DP
        // rows for every matching file. The best position is independent here.
        if query.scalars.count == 1 {
            return singleScalarScore(query.scalars[0], in: candidate.unicodeScalars)
        }

        // Reject non-matches in one streaming pass over the scalar view, before
        // materializing a scalar array. Most files disappear here, keeping the
        // more precise dynamic program (and its allocations) cheap even in very
        // large repositories. A successful preflight also guarantees the
        // candidate has at least as many scalars as the query.
        guard containsSubsequence(query.scalars, in: candidate.unicodeScalars) else { return nil }

        let candidateScalars = Array(candidate.unicodeScalars)
        let cCount = candidateScalars.count
        let basenameStart = lastSeparatorIndex(in: candidateScalars).map { $0 + 1 } ?? 0

        scratch.ensureCapacity(cCount * 2)

        return scratch.storage.withUnsafeMutableBufferPointer { buf in
            var prevOffset = 0
            var currOffset = cCount

            for queryIndex in query.scalars.indices {
                var bestGappedPrefix = impossible

                for candidateIndex in 0..<cCount {
                    buf[currOffset + candidateIndex] = impossible
                    if queryIndex > 0, candidateIndex >= 2 {
                        let priorIndex = candidateIndex - 2
                        let priorVal = buf[prevOffset + priorIndex]
                        if priorVal != impossible {
                            bestGappedPrefix = max(
                                bestGappedPrefix,
                                priorVal - gapPenalty * priorIndex
                            )
                        }
                    }

                    guard lowercased(candidateScalars[candidateIndex]) == query.scalars[queryIndex] else {
                        continue
                    }

                    let positionalScore = positionBonus(
                        scalars: candidateScalars,
                        index: candidateIndex,
                        basenameStart: basenameStart
                    )

                    if queryIndex == 0 {
                        buf[currOffset + candidateIndex] = positionalScore + leadingPenalty * candidateIndex
                        continue
                    }

                    var transitionScore = impossible
                    if candidateIndex > 0, buf[prevOffset + candidateIndex - 1] != impossible {
                        transitionScore = buf[prevOffset + candidateIndex - 1] + consecutiveBonus
                    }
                    if bestGappedPrefix != impossible {
                        transitionScore = max(
                            transitionScore,
                            bestGappedPrefix + gapPenalty * (candidateIndex - 1)
                        )
                    }
                    if transitionScore != impossible {
                        buf[currOffset + candidateIndex] = transitionScore + positionalScore
                    }
                }

                swap(&prevOffset, &currOffset)
            }

            var best = impossible
            for candidateIndex in 0..<cCount {
                let value = buf[prevOffset + candidateIndex]
                if value > best { best = value }
            }
            return best == impossible ? nil : best
        }
    }

    // MARK: - Helpers

    private static func containsSubsequence(
        _ query: [UnicodeScalar],
        in candidate: some Sequence<UnicodeScalar>
    ) -> Bool {
        var queryIndex = 0
        for scalar in candidate where lowercased(scalar) == query[queryIndex] {
            queryIndex += 1
            if queryIndex == query.count { return true }
        }
        return false
    }

    /// Streaming equivalent of the one-letter fast path: two passes over the
    /// scalar view (basename start, then best position) so the broadest queries
    /// never materialize a scalar array per candidate.
    private static func singleScalarScore(
        _ queryScalar: UnicodeScalar,
        in scalars: String.UnicodeScalarView
    ) -> Int? {
        var basenameStart = 0
        var index = 0
        for scalar in scalars {
            index += 1
            if scalar == "/" { basenameStart = index }
        }

        var best = impossible
        var previousScalar: UnicodeScalar?
        index = 0
        for scalar in scalars {
            if lowercased(scalar) == queryScalar {
                var score = 0
                if index == basenameStart {
                    score += startBonus
                } else if isBoundary(previous: previousScalar, current: scalar) {
                    score += boundaryBonus
                }
                if index >= basenameStart {
                    score += basenameBonus
                }
                best = max(best, score + leadingPenalty * index)
            }
            previousScalar = scalar
            index += 1
        }
        return best == impossible ? nil : best
    }

    private static func positionBonus(
        scalars: [UnicodeScalar],
        index: Int,
        basenameStart: Int
    ) -> Int {
        var score = 0
        if index == basenameStart {
            score += startBonus
        } else if index == 0 || isBoundary(scalars, at: index) {
            score += boundaryBonus
        }
        if index >= basenameStart {
            score += basenameBonus
        }
        return score
    }

    private static func lastSeparatorIndex(in scalars: [UnicodeScalar]) -> Int? {
        var index = scalars.count - 1
        while index >= 0 {
            if scalars[index] == "/" { return index }
            index -= 1
        }
        return nil
    }

    /// Separators and camelCase edges are natural filename anchors.
    private static func isBoundary(_ scalars: [UnicodeScalar], at index: Int) -> Bool {
        isBoundary(previous: index > 0 ? scalars[index - 1] : nil, current: scalars[index])
    }

    private static func isBoundary(previous: UnicodeScalar?, current: UnicodeScalar) -> Bool {
        guard let previous else { return true }
        switch previous {
        case "/", "_", "-", ".", " ":
            return true
        default:
            return !isUppercase(previous) && isUppercase(current)
        }
    }

    /// ASCII-fast case folding keeps the per-file hot path allocation-free.
    /// Non-ASCII scalars still match exactly.
    private static func lowercased(_ scalar: UnicodeScalar) -> UnicodeScalar {
        let value = scalar.value
        if value >= 65 && value <= 90 {
            return UnicodeScalar(value + 32)!
        }
        return scalar
    }

    private static func isUppercase(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return value >= 65 && value <= 90
    }
}
