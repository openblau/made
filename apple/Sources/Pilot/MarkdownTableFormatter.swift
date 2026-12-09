import Foundation

// MARK: - Line-walking helpers on NSString

/// Content range (excluding `\n`) of the `\n`-delimited line containing `location`.
private func lineContentRange(at location: Int, in ns: NSString) -> NSRange {
    let clamped = min(max(0, location), ns.length)
    var start = 0
    if clamped > 0 {
        let prev = ns.range(
            of: "\n", options: [.backwards, .literal],
            range: NSRange(location: 0, length: clamped)
        )
        if prev.location != NSNotFound { start = prev.location + 1 }
    }
    var end = ns.length
    if clamped < ns.length {
        let next = ns.range(
            of: "\n", options: .literal,
            range: NSRange(location: clamped, length: ns.length - clamped)
        )
        if next.location != NSNotFound { end = next.location }
    }
    return NSRange(location: start, length: end - start)
}

/// Content range of the line immediately before `lineStart`, or `nil` if at line 0.
private func previousLineContentRange(before lineStart: Int, in ns: NSString) -> NSRange? {
    guard lineStart > 0 else { return nil }
    let end = lineStart - 1 // points at the '\n' ending the previous line
    var start = 0
    if end > 0 {
        let prev = ns.range(
            of: "\n", options: [.backwards, .literal],
            range: NSRange(location: 0, length: end)
        )
        if prev.location != NSNotFound { start = prev.location + 1 }
    }
    return NSRange(location: start, length: end - start)
}

/// Content range of the line immediately after `lineEnd` (the end of a line's
/// content, pointing at `\n` or `ns.length`), or `nil` if no next line exists.
private func nextLineContentRange(after lineEnd: Int, in ns: NSString) -> NSRange? {
    guard lineEnd < ns.length else { return nil }
    let start = lineEnd + 1
    var end = ns.length
    if start < ns.length {
        let next = ns.range(
            of: "\n", options: .literal,
            range: NSRange(location: start, length: ns.length - start)
        )
        if next.location != NSNotFound { end = next.location }
    }
    return NSRange(location: start, length: end - start)
}

/// Zero-heap-allocation newline count before `location` in `ns`.
func markdownLineIndex(at location: Int, in ns: NSString) -> Int {
    let length = min(max(0, location), ns.length)
    guard length > 0 else { return 0 }
    if let ptr = CFStringGetCharactersPtr(ns as CFString) {
        var newlines = 0
        for i in 0..<length where ptr[i] == 0x0A { newlines += 1 }
        return newlines
    }
    var newlines = 0
    let chunkSize = min(length, 4096)
    withUnsafeTemporaryAllocation(of: UInt16.self, capacity: chunkSize) { buf in
        guard let base = buf.baseAddress else { return }
        var offset = 0
        while offset < length {
            let count = min(chunkSize, length - offset)
            ns.getCharacters(base, range: NSRange(location: offset, length: count))
            for i in 0..<count where base[i] == 0x0A { newlines += 1 }
            offset += count
        }
    }
    return newlines
}

/// Enumerates every `\n`-delimited line content range touched by `ranges`,
/// matching `NSString.newlineDelimitedLines(covering:)` semantics.
private func forEachTouchedLine(
    in ranges: [NSRange],
    of ns: NSString,
    _ body: (NSRange) -> Void
) {
    for range in ranges {
        let covered = ns.newlineDelimitedLines(covering: range)
        let coveredEnd = NSMaxRange(covered)
        var lineStart = covered.location
        while true {
            let line = lineContentRange(at: lineStart, in: ns)
            body(line)
            let afterNewline = NSMaxRange(line) + 1
            if afterNewline >= coveredEnd || NSMaxRange(line) >= ns.length {
                break
            }
            lineStart = afterNewline
        }
    }
}

/// Reflows GitHub-flavored markdown tables so every column is padded to the
/// width of its widest cell and the pipes line up (issue #79). Pure and
/// idempotent: running it on already-formatted text returns `nil` (no change),
/// which is what keeps the editor's on-edit reflow from churning.
enum MarkdownTableFormatter {
    struct LocalEdit {
        /// Character range of the table block (excluding its trailing `\n`).
        let range: NSRange
        /// Individual original line ranges (including trailing `\n` when present).
        let oldLineRanges: [NSRange]
        /// Formatted table block lines (without `\n`).
        let formattedLines: [String]
        let replacement: String
    }

    /// Returns the text with every GFM table block reflowed, or `nil` if nothing
    /// changed. Blocks containing any line index in `skipLines` are left as-is
    /// (used to avoid reformatting the table the caret is inside while typing).
    static func reflow(
        _ text: String, skipLines: Set<Int> = [], touching ranges: [NSRange]? = nil
    ) -> String? {
        reflowReportingSkipped(text, skipLines: skipLines, touching: ranges).text
    }

    /// `reflow`, plus whether a block left alone because of `skipLines` still
    /// needs formatting. The editor keeps such a table pending so it aligns
    /// on the next edit once the caret has left it. When `ranges` is supplied,
    /// only table blocks touching those post-edit UTF-16 ranges are considered
    /// without splitting the rest of the document.
    static func reflowReportingSkipped(
        _ text: String,
        skipLines: Set<Int> = [],
        touching ranges: [NSRange]? = nil
    ) -> (text: String?, skippedBlockNeedsFormatting: Bool) {
        let ns = text as NSString
        guard ns.length > 0 else { return (nil, false) }
        if let ranges {
            guard !ranges.isEmpty else { return (nil, false) }
            let result = reflowPipeRuns(
                in: ns,
                touching: ranges,
                shouldSkipBlock: { blockRange, lineCount in
                    guard !skipLines.isEmpty else { return false }
                    let firstLine = markdownLineIndex(at: blockRange.location, in: ns)
                    return (firstLine..<(firstLine + lineCount)).contains { skipLines.contains($0) }
                }
            )
            guard !result.edits.isEmpty else {
                return (nil, !result.skippedBlockRanges.isEmpty)
            }
            let mutable = NSMutableString(string: text)
            for edit in result.edits.reversed() {
                mutable.replaceCharacters(in: edit.range, with: edit.replacement)
            }
            return (mutable as String, !result.skippedBlockRanges.isEmpty)
        }

        // Whole-document pass: jump directly between pipe runs via literal `|`
        // search instead of splitting the entire document into lines.
        guard ns.range(of: "|", options: .literal).location != NSNotFound else {
            return (nil, false)
        }
        let result = reflowAllPipeRuns(
            in: ns,
            shouldSkipBlock: { blockRange, lineCount in
                guard !skipLines.isEmpty else { return false }
                let firstLine = markdownLineIndex(at: blockRange.location, in: ns)
                return (firstLine..<(firstLine + lineCount)).contains { skipLines.contains($0) }
            }
        )
        guard !result.edits.isEmpty else {
            return (nil, !result.skippedBlockRanges.isEmpty)
        }
        let mutable = NSMutableString(string: text)
        for edit in result.edits.reversed() {
            mutable.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return (mutable as String, !result.skippedBlockRanges.isEmpty)
    }

    /// Local O(block) table reflow used by `MultiCursorTextView` on keystrokes,
    /// avoiding both full-document line splitting and caret line-index scanning.
    static func reflowLocal(
        in ns: NSString,
        skipRanges: [NSRange],
        touching ranges: [NSRange]
    ) -> (edits: [LocalEdit], skippedBlockRanges: [NSRange]) {
        guard ns.length > 0, !ranges.isEmpty else { return ([], []) }
        return reflowPipeRuns(
            in: ns,
            touching: ranges,
            shouldSkipBlock: { blockRange, _ in
                let blockStart = blockRange.location
                let blockEnd = NSMaxRange(blockRange)
                return skipRanges.contains { sel in
                    let selStart = min(sel.location, ns.length)
                    let selEnd = min(NSMaxRange(sel), ns.length)
                    return selStart <= blockEnd && selEnd >= blockStart
                }
            }
        )
    }

    private static func lineHasPipe(_ lineRange: NSRange, in ns: NSString) -> Bool {
        lineRange.length > 0
            && ns.range(of: "|", options: .literal, range: lineRange).location != NSNotFound
    }

    private static func expandPipeRun(containing seedLine: NSRange, in ns: NSString) -> [NSRange] {
        var before: [NSRange] = []
        var cursorStart = seedLine.location
        while let prev = previousLineContentRange(before: cursorStart, in: ns),
              lineHasPipe(prev, in: ns) {
            before.append(prev)
            cursorStart = prev.location
        }
        var lines: [NSRange] = []
        lines.reserveCapacity(before.count + 4)
        for line in before.reversed() { lines.append(line) }
        lines.append(seedLine)
        var cursorEnd = NSMaxRange(seedLine)
        while let next = nextLineContentRange(after: cursorEnd, in: ns),
              lineHasPipe(next, in: ns) {
            lines.append(next)
            cursorEnd = NSMaxRange(next)
        }
        return lines
    }

    private static func reflowPipeRuns(
        in ns: NSString,
        touching ranges: [NSRange],
        shouldSkipBlock: (NSRange, Int) -> Bool
    ) -> (edits: [LocalEdit], skippedBlockRanges: [NSRange]) {
        var touchedLineStarts: Set<Int> = []
        var candidatePipeLines: [NSRange] = []
        forEachTouchedLine(in: ranges, of: ns) { line in
            touchedLineStarts.insert(line.location)
            if lineHasPipe(line, in: ns) {
                candidatePipeLines.append(line)
            }
        }
        guard !candidatePipeLines.isEmpty else { return ([], []) }

        candidatePipeLines.sort { $0.location < $1.location }
        var edits: [LocalEdit] = []
        var skippedBlockRanges: [NSRange] = []
        var visitedEnd = -1

        for seedLine in candidatePipeLines {
            guard seedLine.location >= visitedEnd else { continue }
            let runLineRanges = expandPipeRun(containing: seedLine, in: ns)
            if let last = runLineRanges.last {
                visitedEnd = NSMaxRange(last) + 1
            }
            guard runLineRanges.count >= 2 else { continue }
            let runStrings = runLineRanges.map { ns.substring(with: $0) }
            processPipeRun(
                runLineRanges: runLineRanges,
                runStrings: runStrings,
                touchedLineStarts: touchedLineStarts,
                in: ns,
                shouldSkipBlock: shouldSkipBlock,
                edits: &edits,
                skippedBlockRanges: &skippedBlockRanges
            )
        }
        return (edits, skippedBlockRanges)
    }

    private static func reflowAllPipeRuns(
        in ns: NSString,
        shouldSkipBlock: (NSRange, Int) -> Bool
    ) -> (edits: [LocalEdit], skippedBlockRanges: [NSRange]) {
        var edits: [LocalEdit] = []
        var skippedBlockRanges: [NSRange] = []
        var cursor = 0
        let total = ns.length

        while cursor < total {
            let pipe = ns.range(
                of: "|", options: .literal,
                range: NSRange(location: cursor, length: total - cursor)
            )
            guard pipe.location != NSNotFound else { break }
            let seedLine = lineContentRange(at: pipe.location, in: ns)
            let runLineRanges = expandPipeRun(containing: seedLine, in: ns)
            if let last = runLineRanges.last {
                cursor = NSMaxRange(last) + 1
            } else {
                cursor = NSMaxRange(seedLine) + 1
            }
            guard runLineRanges.count >= 2 else { continue }
            let runStrings = runLineRanges.map { ns.substring(with: $0) }
            processPipeRun(
                runLineRanges: runLineRanges,
                runStrings: runStrings,
                touchedLineStarts: nil,
                in: ns,
                shouldSkipBlock: shouldSkipBlock,
                edits: &edits,
                skippedBlockRanges: &skippedBlockRanges
            )
        }
        return (edits, skippedBlockRanges)
    }

    private static func processPipeRun(
        runLineRanges: [NSRange],
        runStrings: [String],
        touchedLineStarts: Set<Int>?,
        in ns: NSString,
        shouldSkipBlock: (NSRange, Int) -> Bool,
        edits: inout [LocalEdit],
        skippedBlockRanges: inout [NSRange]
    ) {
        var i = 0
        while i < runStrings.count {
            guard let block = tableBlock(in: runStrings, startingAt: i) else {
                i += 1
                continue
            }
            if let touchedLineStarts {
                let touches = block.contains { touchedLineStarts.contains(runLineRanges[$0].location) }
                if !touches {
                    i = block.upperBound
                    continue
                }
            }
            let original = Array(runStrings[block])
            let formatted = formatBlock(original)
            if formatted != original {
                let blockStart = runLineRanges[block.lowerBound].location
                let blockEnd = NSMaxRange(runLineRanges[block.upperBound - 1])
                let blockRange = NSRange(location: blockStart, length: blockEnd - blockStart)
                if shouldSkipBlock(blockRange, block.count) {
                    skippedBlockRanges.append(blockRange)
                } else {
                    let lineRanges = block.map { idx -> NSRange in
                        let r = runLineRanges[idx]
                        let hasNewline = NSMaxRange(r) < ns.length
                        return NSRange(location: r.location, length: r.length + (hasNewline ? 1 : 0))
                    }
                    edits.append(LocalEdit(
                        range: blockRange,
                        oldLineRanges: lineRanges,
                        formattedLines: formatted,
                        replacement: formatted.joined(separator: "\n")
                    ))
                }
            }
            i = block.upperBound
        }
    }

    // MARK: - Block detection

    /// A GFM table is a pipe row immediately followed by a delimiter row, then
    /// zero or more pipe (body) rows. Returns the half-open line range, or nil.
    private static func tableBlock(in lines: [String], startingAt i: Int) -> Range<Int>? {
        guard i + 1 < lines.count,
              isPipeRow(lines[i]),
              !isDelimiterRow(lines[i]),
              isDelimiterRow(lines[i + 1]) else { return nil }
        var end = i + 2
        while end < lines.count, isPipeRow(lines[end]), !isDelimiterRow(lines[end]) {
            end += 1
        }
        return i..<end
    }

    private static func isPipeRow(_ line: String) -> Bool {
        line.contains("|")
    }

    /// A delimiter row is all cells of the form `:?-+:?` (e.g. `---`, `:--`,
    /// `:-:`, `--:`) with at least one dash overall. It must contain a pipe:
    /// a bare `---` is a thematic break (horizontal rule), not a table delimiter,
    /// and treating it as one would swallow the line above and overwrite the rule
    /// itself when the block is reflowed (issue: notes lines vanish after Return).
    private static func isDelimiterRow(_ line: String) -> Bool {
        // Fast ASCII check before allocating cell arrays: a delimiter row can
        // only contain '-', ':', '|', and horizontal whitespace.
        var hasDash = false
        var hasPipe = false
        for byte in line.utf8 {
            switch byte {
            case 0x2D: hasDash = true     // '-'
            case 0x7C: hasPipe = true     // '|'
            case 0x3A, 0x20, 0x09: break  // ':', ' ', '\t'
            default: return false
            }
        }
        guard hasDash && hasPipe else { return false }
        let cells = cells(of: line)
        guard !cells.isEmpty else { return false }
        for cell in cells {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty, c.contains("-") else { return false }
            if !c.allSatisfy({ $0 == "-" || $0 == ":" }) { return false }
        }
        return true
    }

    // MARK: - Formatting

    private enum Alignment { case none, left, center, right }

    private static func formatBlock(_ rows: [String]) -> [String] {
        guard rows.count >= 2 else { return rows }

        let header = cells(of: rows[0])
        let delimiterCells = cells(of: rows[1])
        let body = rows.dropFirst(2).map { cells(of: $0) }

        let columnCount = max(header.count, delimiterCells.count,
                              body.map(\.count).max() ?? 0)

        let alignments: [Alignment] = (0..<columnCount).map { c in
            c < delimiterCells.count ? alignment(of: delimiterCells[c]) : .none
        }

        // Column width = widest content cell, but at least 3 so the delimiter
        // (and its alignment colons) renders sanely.
        var widths = [Int](repeating: 3, count: columnCount)
        for row in [header] + Array(body) {
            for c in 0..<columnCount {
                let cell = c < row.count ? row[c] : ""
                widths[c] = max(widths[c], displayWidth(cell))
            }
        }

        var out: [String] = []
        out.reserveCapacity(rows.count)
        out.append(render(header, widths: widths, alignments: alignments))
        out.append(renderDelimiter(widths: widths, alignments: alignments))
        for row in body {
            out.append(render(row, widths: widths, alignments: alignments))
        }
        return out
    }

    private static func alignment(of delimiterCell: String) -> Alignment {
        let c = delimiterCell.trimmingCharacters(in: .whitespaces)
        let left = c.hasPrefix(":")
        let right = c.hasSuffix(":")
        switch (left, right) {
        case (true, true): return .center
        case (true, false): return .left
        case (false, true): return .right
        case (false, false): return .none
        }
    }

    private static func render(_ row: [String], widths: [Int], alignments: [Alignment]) -> String {
        var cells: [String] = []
        cells.reserveCapacity(widths.count)
        for c in 0..<widths.count {
            let text = c < row.count ? row[c] : ""
            cells.append(pad(text, to: widths[c], alignment: alignments[c]))
        }
        return "| " + cells.joined(separator: " | ") + " |"
    }

    private static func renderDelimiter(widths: [Int], alignments: [Alignment]) -> String {
        let cells = widths.indices.map { c -> String in
            let w = widths[c]
            switch alignments[c] {
            case .none: return String(repeating: "-", count: w)
            case .left: return ":" + String(repeating: "-", count: w - 1)
            case .right: return String(repeating: "-", count: w - 1) + ":"
            case .center: return ":" + String(repeating: "-", count: w - 2) + ":"
            }
        }
        return "| " + cells.joined(separator: " | ") + " |"
    }

    private static func pad(_ text: String, to width: Int, alignment: Alignment) -> String {
        let deficit = max(0, width - displayWidth(text))
        switch alignment {
        case .none, .left:
            return text + String(repeating: " ", count: deficit)
        case .right:
            return String(repeating: " ", count: deficit) + text
        case .center:
            let leftPad = deficit / 2
            return String(repeating: " ", count: leftPad) + text
                + String(repeating: " ", count: deficit - leftPad)
        }
    }

    // MARK: - Cell parsing

    /// Splits a row into trimmed cells, dropping one optional leading/trailing
    /// pipe and respecting `\|` escapes (the backslash is kept so the escape
    /// survives a round-trip).
    private static func cells(of row: String) -> [String] {
        var trimmed = row.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }

        var result: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                current.append(ch)
                escaped = true
            } else if ch == "|" {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: - Display width

    /// Monospaced display width: East Asian wide characters and emoji occupy two
    /// cells, everything else one. Approximate but covers the cases that throw
    /// off pipe alignment in the editor.
    private static func displayWidth(_ s: String) -> Int {
        var isAllASCII = true
        for byte in s.utf8 where byte >= 0x80 {
            isAllASCII = false
            break
        }
        if isAllASCII { return s.utf8.count }
        return s.reduce(0) { $0 + ($1.unicodeScalars.contains(where: isWide) ? 2 : 1) }
    }

    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F,    // Hangul Jamo
             0x2E80...0x303E,    // CJK radicals, Kangxi
             0x3041...0x33FF,    // Hiragana, Katakana, CJK symbols/punctuation
             0x3400...0x4DBF,    // CJK Unified Ext A
             0x4E00...0x9FFF,    // CJK Unified
             0xA000...0xA4CF,    // Yi
             0xAC00...0xD7A3,    // Hangul Syllables
             0xF900...0xFAFF,    // CJK Compatibility Ideographs
             0xFE30...0xFE4F,    // CJK Compatibility Forms
             0xFF00...0xFF60,    // Fullwidth Forms
             0xFFE0...0xFFE6,    // Fullwidth signs
             0x1F300...0x1FAFF,  // Emoji & pictographs
             0x20000...0x3FFFD:  // CJK Unified Ext B+
            return true
        default:
            return false
        }
    }
}

/// Stable-sorts root checklist items by completion while treating every
/// indented descendant as part of its root item. This keeps nested checklists
/// structurally intact when the editor reflows completed work.
enum MarkdownTaskFormatter {
    struct ReflowResult {
        let text: String
        /// Original line index at each output position, including duplicate lines.
        let originalLineIndices: [Int]
    }

    struct LocalGroupEdit {
        /// Character range of the task group (excluding its trailing `\n`).
        let groupRange: NSRange
        /// Original line ranges within the document (including `\n` when present).
        let oldLineRanges: [NSRange]
        /// Permutation: output line `k` came from `originalOffsets[k]` within the group.
        let originalOffsets: [Int]
        /// Reordered text for `groupRange`.
        let replacement: String
    }

    private struct ParsedTaskPrefix {
        let indentation: Int
        let isDone: Bool
    }

    /// Zero-allocation parser for `^([ \t]*)[-*+][ \t]+\[([ xX])\]` directly on
    /// UTF-16 code units of `ns` within `lineRange`.
    static func parseTaskPrefix(in ns: NSString, lineRange: NSRange) -> (indentation: Int, isDone: Bool)? {
        let start = lineRange.location
        let end = NSMaxRange(lineRange)
        var i = start
        while i < end {
            let c = ns.character(at: i)
            if c == 0x20 || c == 0x09 { i += 1 } else { break }
        }
        let indentation = i - start
        guard i < end else { return nil }
        let bullet = ns.character(at: i)
        guard bullet == 0x2D || bullet == 0x2A || bullet == 0x2B else { return nil } // '-', '*', '+'
        i += 1
        let wsStart = i
        while i < end {
            let c = ns.character(at: i)
            if c == 0x20 || c == 0x09 { i += 1 } else { break }
        }
        guard i > wsStart, i + 2 < end else { return nil }
        guard ns.character(at: i) == 0x5B, ns.character(at: i + 2) == 0x5D else { return nil } // '[', ']'
        let mark = ns.character(at: i + 1)
        if mark == 0x20 { return (indentation, false) }
        if mark == 0x78 || mark == 0x58 { return (indentation, true) } // 'x', 'X'
        return nil
    }

    /// Returns reordered text, or `nil` when the checklist is already settled.
    /// When `ranges` is supplied, only groups touching those post-edit UTF-16
    /// ranges are considered.
    static func reflow(_ text: String, touching ranges: [NSRange]? = nil) -> String? {
        reflowWithLineMapping(text, touching: ranges)?.text
    }

    /// Local O(group) task reflow used by `MultiCursorTextView` on keystrokes,
    /// avoiding whole-document line splits when editing a settled or single group.
    static func reflowLocal(in ns: NSString, touching ranges: [NSRange]) -> [LocalGroupEdit] {
        guard ns.length > 0, !ranges.isEmpty else { return [] }
        var candidateTaskLines: [NSRange] = []
        forEachTouchedLine(in: ranges, of: ns) { line in
            if parseTaskPrefix(in: ns, lineRange: line) != nil {
                candidateTaskLines.append(line)
            }
        }
        guard !candidateTaskLines.isEmpty else { return [] }

        candidateTaskLines.sort { $0.location < $1.location }
        var edits: [LocalGroupEdit] = []
        var visitedEnd = -1

        for seedLine in candidateTaskLines {
            guard seedLine.location >= visitedEnd else { continue }
            let (lineRanges, prefixes) = expandTaskGroup(containing: seedLine, in: ns)
            if let last = lineRanges.last {
                visitedEnd = NSMaxRange(last) + 1
            }
            if let edit = buildLocalGroupEdit(lineRanges: lineRanges, prefixes: prefixes, in: ns) {
                edits.append(edit)
            }
        }
        return edits
    }

    /// Retains the actual block permutation so selections follow their source
    /// lines rather than searching for equal text or enclosing moved endpoints.
    static func reflowWithLineMapping(_ text: String, touching ranges: [NSRange]? = nil) -> ReflowResult? {
        let ns = text as NSString
        guard ns.length > 0 else { return nil }

        let edits: [LocalGroupEdit]
        if let ranges {
            edits = reflowLocal(in: ns, touching: ranges)
        } else {
            // Fast check before scanning whole note for completed tasks.
            guard ns.range(of: "[x]", options: .literal).location != NSNotFound
                    || ns.range(of: "[X]", options: .literal).location != NSNotFound else {
                return nil
            }
            edits = reflowAllGroups(in: ns)
        }
        guard !edits.isEmpty else { return nil }

        // Build full result + originalLineIndices only when at least one group moved.
        let totalLineCount = markdownLineIndex(at: ns.length, in: ns) + 1
        var originalLineIndices = Array(0..<totalLineCount)
        let mutable = NSMutableString(string: text)
        for edit in edits.reversed() {
            let groupFirstLine = markdownLineIndex(at: edit.groupRange.location, in: ns)
            let count = edit.originalOffsets.count
            for offset in 0..<count {
                originalLineIndices[groupFirstLine + offset] = groupFirstLine + edit.originalOffsets[offset]
            }
            mutable.replaceCharacters(in: edit.groupRange, with: edit.replacement)
        }
        return ReflowResult(text: mutable as String, originalLineIndices: originalLineIndices)
    }

    private static func reflowAllGroups(in ns: NSString) -> [LocalGroupEdit] {
        var edits: [LocalGroupEdit] = []
        let total = ns.length
        var lineStart = 0
        while lineStart <= total {
            let line = lineContentRange(at: lineStart, in: ns)
            if let prefix = parseTaskPrefix(in: ns, lineRange: line) {
                var lineRanges = [line]
                var prefixes = [ParsedTaskPrefix(indentation: prefix.indentation, isDone: prefix.isDone)]
                var cursorEnd = NSMaxRange(line)
                while let next = nextLineContentRange(after: cursorEnd, in: ns),
                      let nextPrefix = parseTaskPrefix(in: ns, lineRange: next) {
                    lineRanges.append(next)
                    prefixes.append(ParsedTaskPrefix(indentation: nextPrefix.indentation, isDone: nextPrefix.isDone))
                    cursorEnd = NSMaxRange(next)
                }
                if let edit = buildLocalGroupEdit(lineRanges: lineRanges, prefixes: prefixes, in: ns) {
                    edits.append(edit)
                }
                if cursorEnd >= total { break }
                lineStart = cursorEnd + 1
            } else {
                let end = NSMaxRange(line)
                if end >= total { break }
                lineStart = end + 1
            }
        }
        return edits
    }

    private static func expandTaskGroup(
        containing seedLine: NSRange,
        in ns: NSString
    ) -> ([NSRange], [ParsedTaskPrefix]) {
        var beforeRanges: [NSRange] = []
        var beforePrefixes: [ParsedTaskPrefix] = []
        var cursorStart = seedLine.location
        while let prev = previousLineContentRange(before: cursorStart, in: ns),
              let p = parseTaskPrefix(in: ns, lineRange: prev) {
            beforeRanges.append(prev)
            beforePrefixes.append(ParsedTaskPrefix(indentation: p.indentation, isDone: p.isDone))
            cursorStart = prev.location
        }

        var lineRanges: [NSRange] = []
        var prefixes: [ParsedTaskPrefix] = []
        lineRanges.reserveCapacity(beforeRanges.count + 4)
        prefixes.reserveCapacity(beforePrefixes.count + 4)
        for idx in stride(from: beforeRanges.count - 1, through: 0, by: -1) {
            lineRanges.append(beforeRanges[idx])
            prefixes.append(beforePrefixes[idx])
        }
        if let seedPrefix = parseTaskPrefix(in: ns, lineRange: seedLine) {
            lineRanges.append(seedLine)
            prefixes.append(ParsedTaskPrefix(indentation: seedPrefix.indentation, isDone: seedPrefix.isDone))
        }
        var cursorEnd = NSMaxRange(seedLine)
        while let next = nextLineContentRange(after: cursorEnd, in: ns),
              let p = parseTaskPrefix(in: ns, lineRange: next) {
            lineRanges.append(next)
            prefixes.append(ParsedTaskPrefix(indentation: p.indentation, isDone: p.isDone))
            cursorEnd = NSMaxRange(next)
        }
        return (lineRanges, prefixes)
    }

    private static func buildLocalGroupEdit(
        lineRanges: [NSRange],
        prefixes: [ParsedTaskPrefix],
        in ns: NSString
    ) -> LocalGroupEdit? {
        guard lineRanges.count >= 2 else { return nil }
        var baseline = prefixes[0].indentation
        for p in prefixes where p.indentation < baseline {
            baseline = p.indentation
        }
        var blocks: [[Int]] = []
        var seenDoneRoot = false
        var needsReorder = false
        for offset in prefixes.indices {
            if prefixes[offset].indentation == baseline || blocks.isEmpty {
                blocks.append([offset])
                if prefixes[offset].isDone {
                    seenDoneRoot = true
                } else if seenDoneRoot {
                    needsReorder = true
                }
            } else {
                blocks[blocks.endIndex - 1].append(offset)
            }
        }
        guard needsReorder else { return nil }

        let sortedBlocks = blocks.filter { !prefixes[$0[0]].isDone } + blocks.filter { prefixes[$0[0]].isDone }
        var sortedOffsets: [Int] = []
        sortedOffsets.reserveCapacity(lineRanges.count)
        for block in sortedBlocks { sortedOffsets.append(contentsOf: block) }

        let originalStrings = lineRanges.map { ns.substring(with: $0) }
        let sortedStrings = sortedOffsets.map { originalStrings[$0] }
        guard sortedStrings != originalStrings else { return nil }

        let groupStart = lineRanges[0].location
        let groupEnd = NSMaxRange(lineRanges[lineRanges.count - 1])
        let oldLineRanges = lineRanges.map { r -> NSRange in
            let hasNewline = NSMaxRange(r) < ns.length
            return NSRange(location: r.location, length: r.length + (hasNewline ? 1 : 0))
        }
        return LocalGroupEdit(
            groupRange: NSRange(location: groupStart, length: groupEnd - groupStart),
            oldLineRanges: oldLineRanges,
            originalOffsets: sortedOffsets,
            replacement: sortedStrings.joined(separator: "\n")
        )
    }
}
