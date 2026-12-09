import AppKit

extension MultiCursorTextView {
    struct ReflowScope: OptionSet, Sendable {
        let rawValue: Int
        static let tasks = ReflowScope(rawValue: 1 << 0)
        static let tables = ReflowScope(rawValue: 1 << 1)
        static let all: ReflowScope = [.tasks, .tables]
    }

    /// Which reflows replacing `range` of `text` with `replacement` could
    /// change. Task groups and table blocks are runs of adjacent lines, so an
    /// edit can only alter the runs it touches or borders: the edited lines
    /// plus one neighbor on each side. Only actual task syntax (not ordinary
    /// `[link]` prose) triggers `.tasks`.
    nonisolated static func reflowScope(of range: NSRange, replacement: String, in text: NSString) -> ReflowScope {
        let editedLines = text.newlineDelimitedLines(covering: range)
        var context = editedLines
        if context.location > 0 {
            context = NSUnionRange(
                context,
                text.newlineDelimitedLines(covering: NSRange(location: context.location - 1, length: 0))
            )
        }
        if NSMaxRange(context) < text.length {
            context = NSUnionRange(
                context,
                text.newlineDelimitedLines(covering: NSRange(location: NSMaxRange(context), length: 0))
            )
        }

        var scope: ReflowScope = []
        if replacement.contains("|")
            || text.range(of: "|", options: .literal, range: context).location != NSNotFound {
            scope.insert(.tables)
        }

        if Self.contextTouchesOrCreatesTask(
            context: context,
            editedLines: editedLines,
            editRange: range,
            replacement: replacement,
            in: text
        ) {
            scope.insert(.tasks)
        }
        return scope
    }

    private nonisolated static func contextTouchesOrCreatesTask(
        context: NSRange,
        editedLines: NSRange,
        editRange: NSRange,
        replacement: String,
        in text: NSString
    ) -> Bool {
        // 1. Check whether any existing line in the 3-line context is already a task.
        if Self.hasTaskLine(in: text, within: context) {
            return true
        }
        // 2. Replacing with explicit task checkbox tokens always warrants checking tasks.
        if replacement.contains("[ ]") || replacement.contains("[x]") || replacement.contains("[X]") {
            return true
        }
        // 3. Otherwise a task can only be created if both `[` and `]` exist
        //    across the edited lines + replacement.
        let hasOpenBracket = replacement.contains("[")
            || text.range(of: "[", options: .literal, range: editedLines).location != NSNotFound
        guard hasOpenBracket else { return false }
        let hasCloseBracket = replacement.contains("]")
            || text.range(of: "]", options: .literal, range: editedLines).location != NSNotFound
        guard hasCloseBracket else { return false }

        // Build only the post-edit slice for `editedLines` (~1 line) and test it.
        let clampedStart = min(max(editRange.location, editedLines.location), NSMaxRange(editedLines))
        let clampedEnd = min(max(NSMaxRange(editRange), clampedStart), NSMaxRange(editedLines))
        let prefix = text.substring(with: NSRange(
            location: editedLines.location,
            length: clampedStart - editedLines.location
        ))
        let suffix = text.substring(with: NSRange(
            location: clampedEnd,
            length: NSMaxRange(editedLines) - clampedEnd
        ))
        let postEditNS = (prefix + replacement + suffix) as NSString
        return Self.hasTaskLine(in: postEditNS, within: NSRange(location: 0, length: postEditNS.length))
    }

    private nonisolated static func hasTaskLine(in ns: NSString, within span: NSRange) -> Bool {
        let spanEnd = NSMaxRange(span)
        var lineStart = span.location
        while lineStart < spanEnd {
            let newline = ns.range(
                of: "\n", options: .literal,
                range: NSRange(location: lineStart, length: spanEnd - lineStart)
            )
            let contentEnd = newline.location == NSNotFound ? spanEnd : newline.location
            if MarkdownTaskFormatter.parseTaskPrefix(
                in: ns,
                lineRange: NSRange(location: lineStart, length: contentEnd - lineStart)
            ) != nil {
                return true
            }
            guard newline.location != NSNotFound else { break }
            lineStart = newline.location + 1
        }
        return false
    }

    func recordReflowScope(for ranges: [NSRange], replacements: [String]?) {
        guard !isReflowing else { return }
        let ns = storageNSString
        var scope = pendingReflowScope ?? []
        var editedRanges = pendingReflowScope == nil ? [] : pendingReflowRanges
        var carriedRanges = carriedReflowRanges
        var offset = 0
        for (index, range) in ranges.enumerated() {
            guard NSMaxRange(range) <= ns.length else {
                scope = .all
                editedRanges = nil
                carriedRanges = nil
                break
            }
            let replacement = replacements.flatMap { index < $0.count ? $0[index] : nil } ?? ""
            let replacementLength = (replacement as NSString).length
            let postEdit = NSRange(location: range.location + offset, length: replacementLength)
            let delta = replacementLength - range.length
            if editedRanges != nil {
                editedRanges?.append(postEdit)
            }
            if let existing = carriedRanges {
                carriedRanges = existing.map { Self.mappedReflowRange($0, postEdit: postEdit, delta: delta) }
            }
            offset += delta
            scope.formUnion(Self.reflowScope(of: range, replacement: replacement, in: ns))
        }
        pendingReflowScope = scope
        pendingReflowRanges = editedRanges
        carriedReflowRanges = carriedRanges
    }

    private nonisolated static func mappedReflowRange(_ range: NSRange, postEdit: NSRange, delta: Int) -> NSRange {
        let editStart = postEdit.location
        let newEditEnd = NSMaxRange(postEdit)
        let oldEditEnd = newEditEnd - delta
        if NSMaxRange(range) < editStart { return range }
        if range.location > oldEditEnd {
            return NSRange(location: range.location + delta, length: range.length)
        }
        let start = min(range.location, editStart)
        let end = max(NSMaxRange(range) + delta, newEditEnd)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Runs the per-edit automatic formatting: completed tasks sink, then
    /// tables align (skipping the table under the caret). Only the groups the
    /// recorded edits could affect are formatted. Unknown edit paths and
    /// wholesale replacements conservatively use a whole-note pass.
    func applyAutomaticReflows() {
        guard !isReflowing else { return }
        // Undo/redo replay, or an IME composition still in progress: rewriting
        // the text now would land under the replayed edits or break the marked
        // text. The recorded scope stays pending for the next edit.
        if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return }
        if hasMarkedText() { return }

        let carriedScope = carriedReflowScope
        let carriedRanges = carriedReflowRanges
        let scope = (pendingReflowScope ?? .all).union(carriedScope)
        let editedRanges: [NSRange]?
        if carriedScope.isEmpty {
            editedRanges = pendingReflowRanges
        } else if let carriedRanges, let pending = pendingReflowRanges {
            editedRanges = pending + carriedRanges
        } else {
            editedRanges = nil
        }
        pendingReflowScope = nil
        pendingReflowRanges = nil
        carriedReflowScope = []
        carriedReflowRanges = nil

        var reorderedTaskRanges: [NSRange]?
        var tasksChanged = false
        if scope.contains(.tasks) {
            if let editedRanges {
                reorderedTaskRanges = reorderCompletedTasksLocally(touching: editedRanges)
                tasksChanged = reorderedTaskRanges != nil
            } else {
                tasksChanged = reorderCompletedTasks(touching: nil)
            }
        }
        if scope.contains(.tables) || tasksChanged {
            let tableRanges: [NSRange]?
            if tasksChanged {
                if let reorderedTaskRanges {
                    tableRanges = (editedRanges ?? []) + reorderedTaskRanges
                } else {
                    tableRanges = nil
                }
            } else {
                tableRanges = editedRanges
            }
            formatMarkdownTables(touching: tableRanges)
        }
    }

    /// Settles all initial content and clears the whole-document fallback set
    /// by assigning `string`, so the first keystroke can use regional reflows.
    func settleAutomaticReflows() {
        reorderCompletedTasks()
        formatMarkdownTables(protectingCaret: false)
        pendingReflowScope = nil
        pendingReflowRanges = nil
        carriedReflowScope = []
        carriedReflowRanges = nil
    }

    /// Reorders touched task groups locally and returns the affected group
    /// ranges (or `nil` if already settled). Falls back to whole-document
    /// reflow only if multiple groups moved in one edit.
    private func reorderCompletedTasksLocally(touching ranges: [NSRange]) -> [NSRange]? {
        guard !isReflowing, let textStorage else { return nil }
        if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return nil }
        let ns = storageNSString
        guard ns.length > 0 else { return nil }
        let edits = MarkdownTaskFormatter.reflowLocal(in: ns, touching: ranges)
        guard !edits.isEmpty else { return nil }
        if edits.count == 1 {
            let edit = edits[0]
            let applied = applySingleLocalBlockEdit(
                oldBlockRange: edit.groupRange,
                replacement: edit.replacement,
                oldLineRanges: edit.oldLineRanges,
                originalLineOffsets: edit.originalOffsets,
                newLines: nil,
                in: textStorage
            )
            return applied ? [edit.groupRange] : nil
        }
        let changed = applyReflow { text in
            MarkdownTaskFormatter.reflowWithLineMapping(text, touching: ranges).map {
                ($0.text, $0.originalLineIndices)
            }
        }
        return changed ? ranges : nil
    }

    /// Auto-sort every contiguous task group so incomplete root tasks stay on
    /// top and completed roots sink to the bottom. Indented subtasks move with
    /// their root as one block, so checking a child never detaches or reorders
    /// it. A no-op unless some group is actually out of order.
    @discardableResult
    func reorderCompletedTasks(touching ranges: [NSRange]? = nil) -> Bool {
        if let ranges {
            return reorderCompletedTasksLocally(touching: ranges) != nil
        }
        return applyReflow { text in
            MarkdownTaskFormatter.reflowWithLineMapping(text, touching: nil).map {
                ($0.text, $0.originalLineIndices)
            }
        }
    }

    /// Align markdown tables to fit their content (issue #79). When
    /// `protectingCaret` is true the table block the caret sits in is left
    /// alone, so alignment never fights the cursor while you're typing inside
    /// a cell. Optional ranges limit the pass to touched table blocks.
    @discardableResult
    func formatMarkdownTables(protectingCaret: Bool = true, touching ranges: [NSRange]? = nil) -> Bool {
        if let ranges {
            guard !isReflowing, let textStorage else { return false }
            if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return false }
            let ns = storageNSString
            guard ns.length > 0 else { return false }
            let skipRanges = protectingCaret ? selectedRanges.map(\.rangeValue) : []
            let result = MarkdownTableFormatter.reflowLocal(in: ns, skipRanges: skipRanges, touching: ranges)
            if !result.skippedBlockRanges.isEmpty {
                carriedReflowScope.insert(.tables)
                var updated = carriedReflowRanges ?? []
                for skipped in result.skippedBlockRanges where !updated.contains(skipped) {
                    updated.append(skipped)
                }
                carriedReflowRanges = updated
            }
            guard !result.edits.isEmpty else { return false }
            let changed: Bool
            if result.edits.count == 1 {
                let edit = result.edits[0]
                changed = applySingleLocalBlockEdit(
                    oldBlockRange: edit.range,
                    replacement: edit.replacement,
                    oldLineRanges: edit.oldLineRanges,
                    originalLineOffsets: nil,
                    newLines: edit.formattedLines,
                    in: textStorage
                )
                if changed {
                    let newLen = (edit.replacement as NSString).length
                    let delta = newLen - edit.range.length
                    let postEdit = NSRange(location: edit.range.location, length: newLen)
                    var updated = (carriedReflowRanges ?? []).map {
                        Self.mappedReflowRange($0, postEdit: postEdit, delta: delta)
                    }
                    if !updated.contains(postEdit) { updated.append(postEdit) }
                    carriedReflowRanges = updated
                }
            } else {
                changed = applyReflow { text in
                    let skip: Set<Int> = protectingCaret ? caretLineIndices() : []
                    let full = MarkdownTableFormatter.reflowReportingSkipped(
                        text, skipLines: skip, touching: ranges
                    )
                    return full.text.map { ($0, nil) }
                }
                if changed { carriedReflowRanges = nil }
            }
            if changed {
                carriedReflowScope.insert(.tasks)
            }
            return changed
        }

        let ns = storageNSString
        guard ns.length > 0, ns.range(of: "|", options: .literal).location != NSNotFound else {
            return false
        }

        var skippedTableNeedsFormatting = false
        let changed = applyReflow { text in
            let skip: Set<Int> = protectingCaret ? caretLineIndices() : []
            let result = MarkdownTableFormatter.reflowReportingSkipped(
                text, skipLines: skip, touching: nil
            )
            skippedTableNeedsFormatting = result.skippedBlockNeedsFormatting
            // Table alignment preserves line order and count.
            return result.text.map { ($0, nil) }
        }
        if skippedTableNeedsFormatting {
            carriedReflowScope.insert(.tables)
            carriedReflowRanges = nil
        }
        // A reformatted row can stop being a task line; re-check tasks next edit.
        if changed {
            carriedReflowScope.insert(.tasks)
            carriedReflowRanges = nil
        }
        return changed
    }

    /// Applies a single local task-group or table-block edit without copying or
    /// splitting the surrounding document, preserving exact `NoteSelectionMapping`
    /// semantics for all selections inside and outside the block.
    private func applySingleLocalBlockEdit(
        oldBlockRange: NSRange,
        replacement: String,
        oldLineRanges: [NSRange],
        originalLineOffsets: [Int]?,
        newLines: [String]?,
        in textStorage: NSTextStorage
    ) -> Bool {
        let oldTotalLength = textStorage.length
        let replacementNS = replacement as NSString
        let delta = replacementNS.length - oldBlockRange.length
        let newTotalLength = oldTotalLength + delta

        let currentSelections = selectedRanges.map(\.rangeValue)
        let mappedSelections = Self.mapSelectionsForSingleBlock(
            currentSelections,
            oldTotalLength: oldTotalLength,
            newTotalLength: newTotalLength,
            oldBlockRange: oldBlockRange,
            oldLineRanges: oldLineRanges,
            originalLineOffsets: originalLineOffsets,
            replacementNS: replacementNS,
            newLines: newLines
        )
        let affinity = selectionAffinity

        isReflowing = true
        let applied = shouldChangeText(in: oldBlockRange, replacementString: replacement)
        if applied {
            textStorage.replaceCharacters(in: oldBlockRange, with: replacement)
            didChangeText()
        }
        isReflowing = false
        guard applied else { return false }

        setSelectedRanges(mappedSelections.map { NSValue(range: $0) }, affinity: affinity, stillSelecting: false)
        return true
    }

    private nonisolated static func mapSelectionsForSingleBlock(
        _ selections: [NSRange],
        oldTotalLength: Int,
        newTotalLength: Int,
        oldBlockRange: NSRange,
        oldLineRanges: [NSRange],
        originalLineOffsets: [Int]?,
        replacementNS: NSString,
        newLines: [String]?
    ) -> [NSRange] {
        guard let firstOldLine = oldLineRanges.first, let lastOldLine = oldLineRanges.last else {
            return selections
        }
        let blockStart = firstOldLine.location
        let blockFullEnd = NSMaxRange(lastOldLine)
        let delta = newTotalLength - oldTotalLength

        // Build new line ranges (matching NoteSelectionMapping's trailing `\n` convention).
        let blockHasTrailingNewline = NSMaxRange(oldBlockRange) < oldTotalLength
        var newLineRanges: [NSRange] = []
        newLineRanges.reserveCapacity(oldLineRanges.count)
        if let newLines {
            var offset = blockStart
            for (idx, line) in newLines.enumerated() {
                let isLast = idx == newLines.count - 1
                let len = (line as NSString).length + ((isLast && !blockHasTrailingNewline) ? 0 : 1)
                newLineRanges.append(NSRange(location: offset, length: len))
                offset += len
            }
        } else {
            // Re-slice replacementNS by '\n'.
            var offset = 0
            let repLen = replacementNS.length
            var idx = 0
            while idx < oldLineRanges.count {
                let isLast = idx == oldLineRanges.count - 1
                if isLast {
                    let len = (repLen - offset) + (blockHasTrailingNewline ? 1 : 0)
                    newLineRanges.append(NSRange(location: blockStart + offset, length: len))
                    break
                }
                let nl = replacementNS.range(
                    of: "\n", options: .literal,
                    range: NSRange(location: offset, length: repLen - offset)
                )
                let nextOffset = nl.location == NSNotFound ? repLen : nl.location + 1
                newLineRanges.append(NSRange(location: blockStart + offset, length: nextOffset - offset))
                offset = nextOffset
                idx += 1
            }
        }

        let origins = originalLineOffsets ?? Array(newLineRanges.indices)
        var destinations = Array(repeating: NSRange(), count: oldLineRanges.count)
        for (newIdx, oldIdx) in origins.enumerated() where oldIdx < destinations.count && newIdx < newLineRanges.count {
            destinations[oldIdx] = newLineRanges[newIdx]
        }

        var mapped: [NSRange] = []
        for selection in selections {
            if selection.location == 0, selection.length == oldTotalLength, oldTotalLength > 0 {
                return [NSRange(location: 0, length: newTotalLength)]
            }
            if selection.length == 0 {
                let loc = selection.location
                if loc < blockStart {
                    mapped.append(selection)
                } else if loc > blockFullEnd || (loc == blockFullEnd && blockFullEnd < oldTotalLength) {
                    mapped.append(NSRange(location: loc + delta, length: 0))
                } else {
                    for (index, line) in oldLineRanges.enumerated() {
                        let destination = destinations[index]
                        let isEOFOnLast = (index == oldLineRanges.count - 1 && loc == oldTotalLength)
                        guard NSLocationInRange(loc, line) || isEOFOnLast else { continue }
                        let column = min(loc - line.location, destination.length)
                        mapped.append(NSRange(location: destination.location + column, length: 0))
                        break
                    }
                }
                continue
            }

            let selStart = selection.location
            let selEnd = NSMaxRange(selection)
            if selStart < blockStart {
                let beforeEnd = min(selEnd, blockStart)
                mapped.append(NSRange(location: selStart, length: beforeEnd - selStart))
            }
            if selEnd > blockStart && selStart < blockFullEnd {
                for (index, line) in oldLineRanges.enumerated() {
                    let segment = NSIntersectionRange(selection, line)
                    guard segment.length > 0 else { continue }
                    let destination = destinations[index]
                    let start = min(segment.location - line.location, destination.length)
                    let end = min(NSMaxRange(segment) - line.location, destination.length)
                    mapped.append(NSRange(location: destination.location + start, length: end - start))
                }
            }
            if selEnd > blockFullEnd {
                let afterStart = max(selStart, blockFullEnd)
                mapped.append(NSRange(location: afterStart + delta, length: selEnd - afterStart))
            }
        }

        var merged: [NSRange] = []
        for range in mapped.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// The one application path for whole-document reflows. `transform` is a
    /// pure formatter returning text and its line permutation, or `nil` when
    /// the text is already settled. Only the differing span is replaced through
    /// `shouldChangeText` /
    /// `didChangeText`, so it is registered for undo, restyled, and pushed to
    /// the binding like any edit while the styler and undo record cover just
    /// that span. `isReflowing` keeps the resulting `textDidChange` from
    /// re-entering, and the caret follows its line to the new position.
    ///
    /// Undo and redo replay recorded edits one at a time, each posting
    /// `textDidChange`. Reflowing in between would rewrite the text under the
    /// remaining recorded edits (whose ranges then land on the wrong lines),
    /// so reflows stand down until the replay finishes. The replayed state is
    /// one the user already saw, already formatted.
    private func applyReflow(_ transform: (String) -> (text: String, originalLineIndices: [Int]?)?) -> Bool {
        guard !isReflowing, let textStorage else { return false }
        if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return false }
        let currentString = string
        let ns = currentString as NSString
        guard ns.length > 0, let result = transform(currentString) else { return false }
        let newText = result.text
        let selections = NoteSelectionMapping.ranges(
            selectedRanges.map(\.rangeValue), from: currentString, to: newText,
            originalLineIndices: result.originalLineIndices
        )
        let affinity = selectionAffinity
        let span = Self.changedSpan(from: ns, to: newText as NSString)
        let replacement = (newText as NSString).substring(with: span.new)
        isReflowing = true
        let applied = shouldChangeText(in: span.old, replacementString: replacement)
        if applied {
            textStorage.replaceCharacters(in: span.old, with: replacement)
            didChangeText()
        }
        isReflowing = false
        guard applied else { return false }

        setSelectedRanges(selections.map { NSValue(range: $0) }, affinity: affinity, stillSelecting: false)
        return true
    }

    /// The smallest differing span between two texts: the range to replace
    /// in `old` and the matching range of `new`, never splitting a UTF-16
    /// surrogate pair.
    nonisolated static func changedSpan(from old: NSString, to new: NSString) -> (old: NSRange, new: NSRange) {
        let oldLength = old.length
        let newLength = new.length
        var oldUnits = [unichar](repeating: 0, count: oldLength)
        var newUnits = [unichar](repeating: 0, count: newLength)
        old.getCharacters(&oldUnits, range: NSRange(location: 0, length: oldLength))
        new.getCharacters(&newUnits, range: NSRange(location: 0, length: newLength))

        let limit = min(oldLength, newLength)
        var prefix = 0
        while prefix < limit, oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        if prefix > 0, UTF16.isLeadSurrogate(oldUnits[prefix - 1]) {
            prefix -= 1
        }
        var suffix = 0
        while suffix < limit - prefix,
              oldUnits[oldLength - 1 - suffix] == newUnits[newLength - 1 - suffix] {
            suffix += 1
        }
        if suffix > 0, UTF16.isTrailSurrogate(oldUnits[oldLength - suffix]) {
            suffix -= 1
        }
        return (
            NSRange(location: prefix, length: oldLength - prefix - suffix),
            NSRange(location: prefix, length: newLength - prefix - suffix)
        )
    }

    /// 0-based line indices touched by any selection/caret, so the table block
    /// the user is editing can be skipped during reflow.
    private func caretLineIndices() -> Set<Int> {
        let ns = storageNSString
        var indices: Set<Int> = []
        for value in selectedRanges {
            let r = value.rangeValue
            let start = markdownLineIndex(at: min(r.location, ns.length), in: ns)
            let end = r.length == 0
                ? start
                : markdownLineIndex(at: min(r.location + r.length, ns.length), in: ns)
            for i in start...end { indices.insert(i) }
        }
        return indices
    }
}
