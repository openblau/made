import Foundation

/// Finds inline Markdown image destinations without interpreting the rest of
/// the document. The ranges are UTF-16 based so they can be used directly with
/// `NSTextStorage` and the rest of the AppKit text system.
enum MarkdownImage {
    struct Match: Equatable {
        let range: NSRange
        let altText: String
        /// The destination exactly as written, excluding optional `<` and `>`.
        let urlString: String
        let url: URL
    }

    static func matches(in markdown: String) -> [Match] {
        if let result = markdown.utf8.withContiguousStorageIfAvailable({ bytes in
            scanUTF8(bytes)
        }) {
            return result
        }

        // Bridged Cocoa NSString (e.g. NSTextStorage.string): operate directly
        // on UTF-16 code units instead of Character/String.Index bridging.
        let ns = markdown as NSString
        let length = ns.length
        guard length >= 5 else { return [] }
        if let ptr = CFStringGetCharactersPtr(ns as CFString) {
            return scanUTF16(UnsafeBufferPointer(start: ptr, count: length))
        }
        guard ns.range(of: "![", options: .literal).location != NSNotFound else { return [] }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: length) { buffer in
            guard let base = buffer.baseAddress else { return [] }
            ns.getCharacters(base, range: NSRange(location: 0, length: length))
            return scanUTF16(UnsafeBufferPointer(buffer))
        }
    }

    // MARK: - Contiguous scanners

    private static func scanUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> [Match] {
        guard bytes.count >= 5, hasBangBracket(in: bytes, from: 0, to: bytes.count) else {
            return []
        }
        var scannedByte = 0
        var utf16Cursor = 0
        func utf16Offset(at byteIndex: Int) -> Int {
            while scannedByte < byteIndex {
                let b = bytes[scannedByte]
                if b < 0x80 {
                    utf16Cursor += 1
                } else if b >= 0xF0 {
                    utf16Cursor += 2
                } else if b >= 0xC0 {
                    utf16Cursor += 1
                }
                scannedByte += 1
            }
            return utf16Cursor
        }
        return scanUnits(
            bytes,
            utf16Range: { start, end in
                let loc = utf16Offset(at: start)
                let endLoc = utf16Offset(at: end)
                return NSRange(location: loc, length: endLoc - loc)
            },
            makeString: { start, end in
                String(decoding: bytes[start..<end], as: UTF8.self)
            }
        )
    }

    private static func scanUTF16(_ units: UnsafeBufferPointer<UInt16>) -> [Match] {
        guard units.count >= 5, hasBangBracket(in: units, from: 0, to: units.count) else {
            return []
        }
        return scanUnits(
            units,
            utf16Range: { start, end in
                NSRange(location: start, length: end - start)
            },
            makeString: { start, end in
                String(decoding: units[start..<end], as: UTF16.self)
            }
        )
    }

    /// Single-pass O(N) scanner over contiguous UTF-8 or UTF-16 code units.
    /// All Markdown image/fence delimiters are ASCII (< 0x80) and cannot appear
    /// inside multi-byte UTF-8 sequences or UTF-16 surrogate pairs.
    private static func scanUnits<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: UnsafeBufferPointer<Unit>,
        utf16Range: (Int, Int) -> NSRange,
        makeString: (Int, Int) -> String
    ) -> [Match] {
        let count = units.count
        let fenced = fencedCodeRanges(in: units)
        var matches: [Match] = []
        var globalCursor = 0
        var reusableRuns: [(start: Int, length: Int)] = []
        var reusableInlineRanges: [Range<Int>] = []

        for segIndex in 0...fenced.count {
            let segStart = segIndex == 0 ? 0 : fenced[segIndex - 1].upperBound
            let segEnd = segIndex < fenced.count ? fenced[segIndex].lowerBound : count
            let searchStart = max(segStart, globalCursor)
            guard searchStart < segEnd else { continue }
            guard let firstBang = findBangBracket(in: units, from: searchStart, to: segEnd) else { continue }

            // Compute inline-code spans only for segments containing both `![` and `` ` ``,
            // reusing scratch buffers across segments to avoid per-segment heap churn.
            fillInlineCodeRanges(
                in: units,
                from: segStart,
                to: segEnd,
                runs: &reusableRuns,
                ranges: &reusableInlineRanges
            )
            var inlineIdx = 0
            var nextBang: Int? = firstBang

            while let imageStart = nextBang {
                // Advance monotonic pointer over sorted inline-code ranges: O(I + C).
                while inlineIdx < reusableInlineRanges.count
                        && reusableInlineRanges[inlineIdx].upperBound <= imageStart {
                    inlineIdx += 1
                }
                if inlineIdx < reusableInlineRanges.count
                    && imageStart >= reusableInlineRanges[inlineIdx].lowerBound {
                    let afterCode = reusableInlineRanges[inlineIdx].upperBound
                    nextBang = afterCode < segEnd
                        ? findBangBracket(in: units, from: afterCode, to: segEnd)
                        : nil
                    continue
                }

                guard !isEscaped(imageStart, in: units),
                      let parsed = parseImage(startingAt: imageStart, in: units),
                      hasRenderableSchemePrefix(in: units, start: parsed.urlStart, end: parsed.urlEnd) else {
                    nextBang = imageStart + 1 < segEnd
                        ? findBangBracket(in: units, from: imageStart + 1, to: segEnd)
                        : nil
                    continue
                }

                let urlString = makeString(parsed.urlStart, parsed.urlEnd)
                guard let url = renderableURL(from: urlString) else {
                    nextBang = imageStart + 1 < segEnd
                        ? findBangBracket(in: units, from: imageStart + 1, to: segEnd)
                        : nil
                    continue
                }

                matches.append(
                    Match(
                        range: utf16Range(imageStart, parsed.endIndex),
                        altText: makeString(parsed.altStart, parsed.altEnd),
                        urlString: urlString,
                        url: url
                    )
                )
                if parsed.endIndex > globalCursor {
                    globalCursor = parsed.endIndex
                }
                nextBang = parsed.endIndex < segEnd
                    ? findBangBracket(in: units, from: parsed.endIndex, to: segEnd)
                    : nil
            }
        }

        return matches
    }

    @inline(__always)
    private static func hasBangBracket<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>,
        from start: Int,
        to end: Int
    ) -> Bool {
        findBangBracket(in: units, from: start, to: end) != nil
    }

    @inline(__always)
    private static func findBangBracket<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>,
        from start: Int,
        to end: Int
    ) -> Int? {
        let limit = min(end, units.count - 1)
        var i = start
        while i < limit {
            if units[i] == 0x21 && units[i + 1] == 0x5B { // '!' '['
                return i
            }
            i += 1
        }
        return nil
    }

    /// Cheap ASCII scheme pre-check (`http:`, `https:`, `file:`) before
    /// allocating a `String` and `URL` for relative or unsupported targets.
    private static func hasRenderableSchemePrefix<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>,
        start: Int,
        end: Int
    ) -> Bool {
        let len = end - start
        guard len >= 5 else { return false }
        @inline(__always)
        func lower(_ u: Unit) -> UInt8 {
            u >= 0x41 && u <= 0x5A ? UInt8(u + 0x20) : (u < 0x80 ? UInt8(u) : 0)
        }
        let c0 = lower(units[start])
        if c0 == 0x68 { // 'h' -> http: or https:
            guard lower(units[start + 1]) == 0x74,
                  lower(units[start + 2]) == 0x74,
                  lower(units[start + 3]) == 0x70 else { return false }
            let c4 = units[start + 4]
            if c4 == 0x3A { return true } // http:
            return len >= 6 && lower(c4) == 0x73 && units[start + 5] == 0x3A // https:
        }
        if c0 == 0x66 { // 'f' -> file:
            return lower(units[start + 1]) == 0x69
                && lower(units[start + 2]) == 0x6C
                && lower(units[start + 3]) == 0x65
                && units[start + 4] == 0x3A
        }
        return false
    }

    /// Notes are global rather than file-backed, so a relative destination has
    /// no stable base URL. Only destinations the preview loader can resolve
    /// unambiguously are treated as renderable images.
    private static func renderableURL(from destination: String) -> URL? {
        guard let url = URL(string: destination) else { return nil }
        if url.isFileURL { return url }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    // MARK: - Code exclusion

    /// Finds fenced code blocks (` ``` ` / `~~~`) in O(N) time. Returned ranges
    /// are sorted and disjoint.
    private static func fencedCodeRanges<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>
    ) -> [Range<Int>] {
        let count = units.count
        var ranges: [Range<Int>] = []
        var openChar: Unit = 0
        var openLength = 0
        var openStart = -1
        var lineStart = 0

        while lineStart < count {
            var lineContentEnd = lineStart
            while lineContentEnd < count && units[lineContentEnd] != 0x0A {
                lineContentEnd += 1
            }
            let lineEnd = lineContentEnd < count ? lineContentEnd + 1 : count

            var idx = lineStart
            let maxIndent = min(lineStart + 4, lineContentEnd)
            while idx < maxIndent && units[idx] == 0x20 {
                idx += 1
            }
            if idx - lineStart <= 3, idx < lineContentEnd {
                let ch = units[idx]
                if ch == 0x60 || ch == 0x7E { // '`' or '~'
                    var runEnd = idx + 1
                    while runEnd < lineContentEnd && units[runEnd] == ch {
                        runEnd += 1
                    }
                    let runLength = runEnd - idx
                    if openStart >= 0 {
                        if ch == openChar && runLength >= openLength {
                            var allBlank = true
                            var k = runEnd
                            while k < lineContentEnd {
                                let u = units[k]
                                if u != 0x20 && u != 0x09 && u != 0x0D {
                                    allBlank = false
                                    break
                                }
                                k += 1
                            }
                            if allBlank {
                                ranges.append(openStart..<lineEnd)
                                openStart = -1
                            }
                        }
                    } else if runLength >= 3 {
                        var validOpening = true
                        if ch == 0x60 {
                            var k = runEnd
                            while k < lineContentEnd {
                                if units[k] == 0x60 {
                                    validOpening = false
                                    break
                                }
                                k += 1
                            }
                        }
                        if validOpening {
                            openChar = ch
                            openLength = runLength
                            openStart = lineStart
                        }
                    }
                }
            }
            lineStart = lineEnd
        }

        if openStart >= 0 {
            ranges.append(openStart..<count)
        }
        return ranges
    }

    /// Finds inline code spans within a fence-free segment `[segStart, segEnd)`
    /// in strict O(segLen) worst-case time (avoiding O(N^2) backtracking on
    /// repeated unmatched backticks) while avoiding dictionary/array heap
    /// allocations on the common paired-backtick path.
    private static func fillInlineCodeRanges<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>,
        from segStart: Int,
        to segEnd: Int,
        runs: inout [(start: Int, length: Int)],
        ranges: inout [Range<Int>]
    ) {
        runs.removeAll(keepingCapacity: true)
        ranges.removeAll(keepingCapacity: true)
        var i = segStart
        while i < segEnd {
            if units[i] == 0x60 { // '`'
                if !isEscaped(i, in: units) {
                    let runStart = i
                    var j = i + 1
                    while j < segEnd && units[j] == 0x60 {
                        j += 1
                    }
                    runs.append((runStart, j - runStart))
                    i = j
                    continue
                }
            }
            i += 1
        }
        let runCount = runs.count
        guard runCount >= 2 else { return }

        // Fast path: pair immediately adjacent equal-length runs without
        // allocating `nextSame` or `lastSeen` (handles nearly all normal prose).
        var r = 0
        while r + 1 < runCount && runs[r].length == runs[r + 1].length {
            let closeRun = runs[r + 1]
            ranges.append(runs[r].start..<(closeRun.start + closeRun.length))
            r += 2
        }
        guard r + 1 < runCount else { return }

        // General O(R) path for nested or unmatched backtick runs.
        var nextSame = [Int](repeating: -1, count: runCount)
        var lastSeen: [Int: Int] = [:]
        for idx in stride(from: runCount - 1, through: r, by: -1) {
            let len = runs[idx].length
            if let next = lastSeen[len] {
                nextSame[idx] = next
            }
            lastSeen[len] = idx
        }
        while r < runCount {
            let closeIdx = nextSame[r]
            if closeIdx != -1 {
                let closeRun = runs[closeIdx]
                ranges.append(runs[r].start..<(closeRun.start + closeRun.length))
                r = closeIdx + 1
            } else {
                r += 1
            }
        }
    }

    // MARK: - Image parsing

    private struct ParsedImage {
        let endIndex: Int
        let altStart: Int
        let altEnd: Int
        let urlStart: Int
        let urlEnd: Int
    }

    private static func parseImage<Unit: FixedWidthInteger & UnsignedInteger>(
        startingAt imageStart: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> ParsedImage? {
        let count = units.count
        let altStart = imageStart + 2
        guard altStart < count,
              let closingBracket = closingAltBracket(from: altStart, in: units) else {
            return nil
        }

        let openingParenthesis = closingBracket + 1
        guard openingParenthesis < count, units[openingParenthesis] == 0x28 else { // '('
            return nil
        }

        var destinationStart = openingParenthesis + 1
        skipHorizontalWhitespace(in: units, from: &destinationStart)
        guard destinationStart < count else { return nil }

        let urlStart: Int
        let urlEnd: Int
        var suffixStart: Int

        if units[destinationStart] == 0x3C { // '<'
            let innerStart = destinationStart + 1
            guard let closingAngle = closingAngleBracket(from: innerStart, in: units) else {
                return nil
            }
            urlStart = innerStart
            urlEnd = closingAngle
            suffixStart = closingAngle + 1
        } else {
            guard let bare = bareDestination(from: destinationStart, in: units) else {
                return nil
            }
            urlStart = destinationStart
            urlEnd = bare
            suffixStart = bare
        }

        guard urlEnd > urlStart,
              let markupEnd = closingParenthesis(from: &suffixStart, in: units) else {
            return nil
        }

        return ParsedImage(
            endIndex: markupEnd,
            altStart: altStart,
            altEnd: closingBracket,
            urlStart: urlStart,
            urlEnd: urlEnd
        )
    }

    /// Supports escaped brackets and nested brackets in image descriptions.
    private static func closingAltBracket<Unit: FixedWidthInteger & UnsignedInteger>(
        from start: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Int? {
        let count = units.count
        var index = start
        var depth = 1

        while index < count {
            let u = units[index]
            if u == 0x5C { // '\\'
                index = indexAfterEscapedCharacter(at: index, in: units)
                continue
            }
            if u == 0x5B { // '['
                depth += 1
            } else if u == 0x5D { // ']'
                depth -= 1
                if depth == 0 { return index }
            } else if u == 0x0A || u == 0x0D { // '\n' or '\r'
                return nil
            }
            index += 1
        }
        return nil
    }

    private static func closingAngleBracket<Unit: FixedWidthInteger & UnsignedInteger>(
        from start: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Int? {
        let count = units.count
        var index = start
        while index < count {
            let u = units[index]
            if u == 0x3E { return index } // '>'
            if u == 0x3C || u == 0x0A || u == 0x0D { // '<', '\n', '\r'
                return nil
            }
            index += 1
        }
        return nil
    }

    private static func bareDestination<Unit: FixedWidthInteger & UnsignedInteger>(
        from start: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Int? {
        let count = units.count
        var index = start
        var parenthesisDepth = 0

        while index < count {
            let u = units[index]
            if u == 0x5C { // '\\'
                index = indexAfterEscapedCharacter(at: index, in: units)
                continue
            }
            if u == 0x28 { // '('
                parenthesisDepth += 1
            } else if u == 0x29 { // ')'
                if parenthesisDepth == 0 { return index }
                parenthesisDepth -= 1
            } else if u == 0x20 || u == 0x09 { // ' ' or '\t'
                guard parenthesisDepth == 0 else { return nil }
                return index
            } else if u == 0x0A || u == 0x0D {
                return nil
            }
            index += 1
        }
        return nil
    }

    /// Validates an optional quoted title and returns the index immediately
    /// after the image's final `)`.
    private static func closingParenthesis<Unit: FixedWidthInteger & UnsignedInteger>(
        from suffixStart: inout Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Int? {
        let count = units.count
        if suffixStart < count, units[suffixStart] == 0x29 { // ')'
            return suffixStart + 1
        }

        let whitespaceStart = suffixStart
        skipHorizontalWhitespace(in: units, from: &suffixStart)
        guard suffixStart != whitespaceStart,
              suffixStart < count,
              units[suffixStart] == 0x22 || units[suffixStart] == 0x27 else { // '"' or '\''
            return nil
        }

        let quote = units[suffixStart]
        var index = suffixStart + 1
        var foundClosingQuote = false
        while index < count {
            let u = units[index]
            if u == 0x5C { // '\\'
                index = indexAfterEscapedCharacter(at: index, in: units)
                continue
            }
            if u == quote {
                foundClosingQuote = true
                index += 1
                break
            }
            if u == 0x0A || u == 0x0D { return nil }
            index += 1
        }

        guard foundClosingQuote else { return nil }
        skipHorizontalWhitespace(in: units, from: &index)
        guard index < count, units[index] == 0x29 else { return nil } // ')'
        return index + 1
    }

    @inline(__always)
    private static func skipHorizontalWhitespace<Unit: FixedWidthInteger & UnsignedInteger>(
        in units: UnsafeBufferPointer<Unit>,
        from index: inout Int
    ) {
        let count = units.count
        while index < count, units[index] == 0x20 || units[index] == 0x09 {
            index += 1
        }
    }

    @inline(__always)
    private static func indexAfterEscapedCharacter<Unit: FixedWidthInteger & UnsignedInteger>(
        at backslash: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Int {
        let next = backslash + 1
        guard next < units.count else { return next }
        // Treat CRLF as a single escaped grapheme cluster matching Swift Character.
        if units[next] == 0x0D, next + 1 < units.count, units[next + 1] == 0x0A {
            return next + 2
        }
        return next + 1
    }

    @inline(__always)
    private static func isEscaped<Unit: FixedWidthInteger & UnsignedInteger>(
        _ index: Int,
        in units: UnsafeBufferPointer<Unit>
    ) -> Bool {
        var cursor = index
        var backslashCount = 0
        while cursor > 0 {
            cursor -= 1
            guard units[cursor] == 0x5C else { break } // '\\'
            backslashCount += 1
        }
        return !backslashCount.isMultiple(of: 2)
    }
}
