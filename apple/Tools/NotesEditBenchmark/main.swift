import AppKit
import Foundation

// Main-thread edit-latency profile for the Notes editor. Built by
// apple/bin/benchmark-notes-editing.sh together with the editor's own sources
// (MarkdownStyler, MultiCursorTextView, EnvMaskController, formatters), so it
// measures the real edit path: insertText, the styler's storage delegate, the
// secret-mask refresh with its gutter/tooltip updates, and the automatic
// task/table reflows, optionally followed by a full layout pass. The view is
// not on screen, so drawing is excluded.
//
// Arguments: [label] [workload name] [all|small|long]. A workload name limits
// the run to that workload and defaults to the long note.

_ = NSApplication.shared

@MainActor
final class Editor: NSObject, NSTextViewDelegate {
    let styler = MarkdownStyler(baseSize: 13)
    let mask = EnvMaskController()
    let undo = UndoManager()
    let scrollView = MultiCursorTextView.scrollableTextView()
    let textView: MultiCursorTextView
    let handleSelectionChanges: Bool
    private(set) var selectionChangeCount = 0

    init(_ text: String, handleSelectionChanges: Bool = false) {
        self.handleSelectionChanges = handleSelectionChanges
        textView = scrollView.documentView as! MultiCursorTextView
        super.init()
        undo.groupsByEvent = false
        scrollView.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        textView.delegate = self
        textView.isRichText = true
        textView.textStorage?.delegate = styler
        mask.textView = textView
        textView.maskController = mask
        textView.layoutManager?.delegate = mask
        textView.string = text
        if let storage = textView.textStorage { styler.style(storage) }
        #if NOTES_EDITOR_HAS_STRUCTURE_INDEX
        mask.refresh(secretMatches: styler.secretMatches)
        textView.settleAutomaticReflows()
        #else
        mask.refresh()
        textView.reorderCompletedTasks()
        textView.formatMarkdownTables(protectingCaret: false)
        #endif
        // Undo starts with the first measured keystroke, as in a fresh editor.
        textView.allowsUndo = true
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        #if NOTES_EDITOR_HAS_STRUCTURE_INDEX
        mask.refresh(secretMatches: styler.secretMatches)
        #else
        mask.refresh()
        #endif
        textView.applyAutomaticReflows()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard handleSelectionChanges else { return }
        selectionChangeCount += 1
        #if NOTES_EDITOR_HAS_STRUCTURE_INDEX
        mask.refresh(secretMatches: styler.secretMatches)
        #else
        mask.refresh()
        #endif
    }
}

struct Workload {
    let name: String
    let anchor: String
    let offset: Int
    let typed: String
    var targetFirstSection: Bool = false
}

func section(_ index: Int) -> String {
    """
    ## Section \(index)

    Prose with **bold**, *italic*, ~~strike~~, `inline code`, a [link](https://example.com/\(index)) and https://example.org/\(index).
    > A quoted line for section \(index).
    API_TOKEN_\(index)="secret-value-\(index)"
    Accent color `#00FF3F` for section \(index).

    - [ ] open task \(index)
      - [x] finished child \(index)
    - [x] finished task \(index)

    | name | value |
    | --- | --- |
    | row \(index) | \(index) |

    ```swift
    let value\(index) = \(index) // # not a heading
    ```

    ![Diagram \(index)](file:///nonexistent/diagram-\(index).png)

    """
}

func note(sections: Int) -> String {
    (1...sections).map(section).joined(separator: "\n")
}

let workloads = [
    Workload(name: "prose", anchor: "A quoted line for section", offset: 0, typed: "typing in prose "),
    Workload(name: "table cell", anchor: "| row ", offset: 5, typed: "abcdefghijklmnop"),
    Workload(name: "task text", anchor: "open task", offset: 4, typed: "abcdefghijklmnop"),
    Workload(name: "fenced code", anchor: "let value", offset: 9, typed: "abcdefghijklmnop"),
    // Fallback case: a new fence delimiter re-pairs every fence below it.
    Workload(name: "fence delim", anchor: "A quoted line for section", offset: 0, typed: "```"),
    // Worst-case EnvMaskController cascade: typing above all 120 secrets.
    Workload(name: "section1 prose", anchor: "A quoted line for section", offset: 0, typed: "typing in prose ", targetFirstSection: true),
]

func padLabel(_ label: String, to width: Int = 12) -> String {
    label.count < width ? label.padding(toLength: width, withPad: " ", startingAt: 0) : label
}

struct Stats: CustomStringConvertible {
    let samples: [Double]
    private var sortedSamples: [Double] { samples.sorted() }
    var median: Double {
        let sorted = sortedSamples
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
    var mean: Double { samples.reduce(0, +) / Double(samples.count) }
    var p95: Double {
        let rank = max(1, Int((Double(samples.count) * 0.95).rounded(.up)))
        return sortedSamples[rank - 1]
    }
    var description: String {
        String(format: "median %8.3f ms  mean %8.3f ms  p95 %8.3f ms  (n=%d)", median, mean, p95, samples.count)
    }
    var rawSamples: String {
        "samples ms [" + samples.map { String(format: "%.3f", $0) }.joined(separator: ", ") + "]"
    }
}

func milliseconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
}

@MainActor
func measure(_ workload: Workload, sections: Int, includeLayout: Bool) -> Stats {
    let editor = Editor(note(sections: sections))
    let ns = editor.textView.string as NSString
    let targetSection = workload.targetFirstSection ? 1 : max(1, sections / 2)
    let marker = "## Section \(targetSection)\n"
    let sectionStart = ns.range(of: marker).location
    let searchStart = sectionStart == NSNotFound ? 0 : sectionStart
    let anchor = ns.range(of: workload.anchor, range: NSRange(location: searchStart, length: ns.length - searchStart))
    precondition(anchor.location != NSNotFound, "anchor \(workload.anchor) missing")
    var location = anchor.location + workload.offset
    let clock = ContinuousClock()
    if includeLayout, let container = editor.textView.textContainer {
        editor.textView.layoutManager?.ensureLayout(for: container)
    }
    var samples: [Double] = []
    for character in workload.typed {
        let typed = String(character)
        editor.undo.beginUndoGrouping()
        let elapsed = clock.measure {
            editor.textView.setSelectedRange(NSRange(location: location, length: 0))
            editor.textView.insertText(typed, replacementRange: NSRange(location: location, length: 0))
            if includeLayout, let container = editor.textView.textContainer {
                editor.textView.layoutManager?.ensureLayout(for: container)
            }
        }
        editor.undo.endUndoGrouping()
        samples.append(milliseconds(elapsed))
        location = editor.textView.selectedRange().location
    }
    return Stats(samples: samples)
}

/// Replaces `- [ ]` with `- [x]` on the top root task of a two-open-task group
/// so every sample exercises `applyAutomaticReflows` (`reorderCompletedTasks`
/// sinking the completed task + `formatMarkdownTables`).
@MainActor
func measureTaskToggle(sections: Int, includeLayout: Bool) -> Stats {
    let editor = Editor(note(sections: sections))
    let targetSection = max(1, sections / 2)
    let marker = "## Section \(targetSection)\n"

    func sectionSearchRange() -> NSRange {
        let ns = editor.textView.string as NSString
        let start = ns.range(of: marker).location
        precondition(start != NSNotFound, "section marker \(marker) missing")
        let nextMarker = "## Section \(targetSection + 1)\n"
        let nextRange = ns.range(of: nextMarker, range: NSRange(location: start, length: ns.length - start))
        let end = nextRange.location == NSNotFound ? ns.length : nextRange.location
        return NSRange(location: start, length: end - start)
    }

    // Open the second root task before timing so toggling the top `- [ ]` to
    // `- [x]` actually reorders the task block below the remaining open task.
    let setupRange = sectionSearchRange()
    let finishedLine = (editor.textView.string as NSString).range(
        of: "- [x] finished task \(targetSection)",
        range: setupRange
    )
    precondition(finishedLine.location != NSNotFound, "finished task missing")
    let finishedBox = NSRange(location: finishedLine.location, length: 5)
    editor.undo.beginUndoGrouping()
    editor.textView.setSelectedRange(finishedBox)
    editor.textView.insertText("- [ ]", replacementRange: finishedBox)
    editor.undo.endUndoGrouping()

    if includeLayout, let container = editor.textView.textContainer {
        editor.textView.layoutManager?.ensureLayout(for: container)
    }

    let clock = ContinuousClock()
    var samples: [Double] = []
    samples.reserveCapacity(16)
    for step in 0..<16 {
        let searchRange = sectionSearchRange()
        let openNeedle = step.isMultiple(of: 2)
            ? "- [ ] open task \(targetSection)"
            : "- [ ] finished task \(targetSection)"
        let otherNeedle = step.isMultiple(of: 2)
            ? "- [ ] finished task \(targetSection)"
            : "- [ ] open task \(targetSection)"
        let lineRange = (editor.textView.string as NSString).range(of: openNeedle, range: searchRange)
        precondition(lineRange.location != NSNotFound, "open task line \(openNeedle) missing")
        let boxRange = NSRange(location: lineRange.location, length: 5)

        editor.undo.beginUndoGrouping()
        let elapsed = clock.measure {
            editor.textView.setSelectedRange(boxRange)
            editor.textView.insertText("- [x]", replacementRange: boxRange)
            if includeLayout, let container = editor.textView.textContainer {
                editor.textView.layoutManager?.ensureLayout(for: container)
            }
        }
        editor.undo.endUndoGrouping()
        samples.append(milliseconds(elapsed))

        let postRange = sectionSearchRange()
        let nsAfter = editor.textView.string as NSString
        let sunkNeedle = step.isMultiple(of: 2)
            ? "- [x] open task \(targetSection)"
            : "- [x] finished task \(targetSection)"
        let remainingOpen = nsAfter.range(of: otherNeedle, range: postRange)
        let sunkTask = nsAfter.range(of: sunkNeedle, range: postRange)
        precondition(
            remainingOpen.location != NSNotFound && sunkTask.location != NSNotFound
                && remainingOpen.location < sunkTask.location,
            "task toggle did not trigger task reflow"
        )

        let resetBox = NSRange(location: sunkTask.location, length: 5)
        editor.undo.beginUndoGrouping()
        editor.textView.setSelectedRange(resetBox)
        editor.textView.insertText("- [ ]", replacementRange: resetBox)
        editor.undo.endUndoGrouping()
        if includeLayout, let container = editor.textView.textContainer {
            editor.textView.layoutManager?.ensureLayout(for: container)
        }
    }
    return Stats(samples: samples)
}

/// Moves the caret across 16 distinct locations spanning the note, alternating
/// between emphasis-marker prose lines and non-marker lines so every move
/// exercises the real `NoteTextView.textViewDidChangeSelection` path
/// (`EnvMaskController.refresh` + `MarkdownMarkerConcealer.refresh`).
@MainActor
func measureCaretMove(sections: Int) -> Stats {
    let editor = Editor(note(sections: sections), handleSelectionChanges: true)
    if let container = editor.textView.textContainer {
        editor.textView.layoutManager?.ensureLayout(for: container)
    }
    let ns = editor.textView.string as NSString
    var locations: [Int] = []
    locations.reserveCapacity(16)
    if sections == 1 {
        let boldRange = ns.range(of: "**bold**")
        precondition(boldRange.location != NSNotFound, "bold marker missing")
        let nonMarkerAnchors = [
            "## Section 1",
            "A quoted line for section 1",
            "API_TOKEN_1",
            "Accent color",
            "- [ ] open task 1",
            "- [x] finished task 1",
            "| row 1",
            "let value1",
        ]
        for (index, anchor) in nonMarkerAnchors.enumerated() {
            locations.append(boldRange.location + 2 + (index % 4))
            let found = ns.range(of: anchor)
            precondition(found.location != NSNotFound, "caret anchor \(anchor) missing")
            locations.append(found.location)
        }
    } else {
        for i in 0..<16 {
            let targetSection = 1 + (i * (sections - 1)) / 15
            let marker = "## Section \(targetSection)\n"
            let sectionStart = ns.range(of: marker).location
            precondition(sectionStart != NSNotFound, "section marker \(marker) missing")
            let needle = i.isMultiple(of: 2) ? "**bold**" : "A quoted line for section"
            let found = ns.range(of: needle, range: NSRange(location: sectionStart, length: ns.length - sectionStart))
            precondition(found.location != NSNotFound, "caret anchor \(needle) missing")
            locations.append(found.location + (i.isMultiple(of: 2) ? 2 : 0))
        }
    }

    editor.textView.setSelectedRange(NSRange(location: ns.length, length: 0))
    let startCount = editor.selectionChangeCount
    let clock = ContinuousClock()
    var samples: [Double] = []
    samples.reserveCapacity(locations.count)
    for location in locations {
        let beforeCount = editor.selectionChangeCount
        let elapsed = clock.measure {
            editor.textView.setSelectedRange(NSRange(location: location, length: 0))
            if editor.selectionChangeCount == beforeCount {
                editor.textViewDidChangeSelection(
                    Notification(name: NSTextView.didChangeSelectionNotification, object: editor.textView)
                )
            }
        }
        samples.append(milliseconds(elapsed))
    }
    precondition(editor.selectionChangeCount - startCount == locations.count, "expected 16 selection updates")
    return Stats(samples: samples)
}

/// Fresh editor cold open: constructs `Editor`, runs initial `styler.style`,
/// `mask.refresh`, and `settleAutomaticReflows`.
@MainActor
func measureInitialStyle(sections: Int) -> Stats {
    let text = note(sections: sections)
    let clock = ContinuousClock()
    var samples: [Double] = []
    samples.reserveCapacity(5)
    for _ in 0..<5 {
        autoreleasepool {
            var editor: Editor?
            let elapsed = clock.measure {
                editor = Editor(text)
            }
            withExtendedLifetime(editor) {}
            samples.append(milliseconds(elapsed))
        }
    }
    return Stats(samples: samples)
}

/// The Markdown styler alone: a bare text storage with the styler as its
/// delegate, typing into the middle prose line. Isolates styling from the
/// text view, secret mask, overlays, and reflows.
@MainActor
func measureStylerOnly(sections: Int) -> Stats {
    let storage = NSTextStorage(string: note(sections: sections))
    let styler = MarkdownStyler(baseSize: 13)
    storage.delegate = styler
    styler.style(storage)
    let ns = storage.string as NSString
    let sectionStart = ns.range(of: "## Section \(max(1, sections / 2))\n").location
    var location = ns.range(
        of: "A quoted line for section",
        range: NSRange(location: sectionStart, length: ns.length - sectionStart)
    ).location
    let clock = ContinuousClock()
    var samples: [Double] = []
    for character in "typing in prose " {
        let elapsed = clock.measure {
            storage.replaceCharacters(in: NSRange(location: location, length: 0), with: String(character))
        }
        samples.append(milliseconds(elapsed))
        location += 1
    }
    return Stats(samples: samples)
}

@MainActor
func run() {
    let label = CommandLine.arguments.dropFirst().first ?? "build"
    print("Notes edit latency — \(label)")
    let only = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil
    let allWorkloads = only == nil || only == "all"
    let noteFilter = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : (allWorkloads ? "all" : "long")
    let specialWorkloads = ["styler", "task toggle", "caret move", "initial style"]
    precondition(
        allWorkloads || specialWorkloads.contains(only ?? "") || workloads.contains { $0.name == only },
        "unknown workload"
    )
    precondition(["all", "small", "long"].contains(noteFilter), "note size must be all, small, or long")
    let notes = [("small (1 section)", 1), ("long (120 sections)", 120)]
    for (name, sections) in notes where noteFilter == "all"
        || (noteFilter == "small" ? sections == 1 : sections == 120) {
        let length = (note(sections: sections) as NSString).length
        print("\(name): \(length) UTF-16 units")
        if allWorkloads || only == "styler" {
            _ = measureStylerOnly(sections: sections)
            let stats = measureStylerOnly(sections: sections)
            print("  styler only  prose        \(stats)")
            print("    \(stats.rawSamples)")
        }
        for includeLayout in [false, true] {
            let mode = includeLayout ? "edit+layout" : "edit       "
            for workload in workloads where allWorkloads || workload.name == only {
                _ = measure(workload, sections: sections, includeLayout: includeLayout)
                let stats = measure(workload, sections: sections, includeLayout: includeLayout)
                print("  \(mode)  \(padLabel(workload.name)) \(stats)")
                print("    \(stats.rawSamples)")
            }
            if allWorkloads || only == "task toggle" {
                _ = measureTaskToggle(sections: sections, includeLayout: includeLayout)
                let stats = measureTaskToggle(sections: sections, includeLayout: includeLayout)
                print("  \(mode)  \(padLabel("task toggle")) \(stats)")
                print("    \(stats.rawSamples)")
            }
        }
        if allWorkloads || only == "caret move" {
            _ = measureCaretMove(sections: sections)
            let stats = measureCaretMove(sections: sections)
            print("  \(padLabel("caret move", to: 25)) \(stats)")
            print("    \(stats.rawSamples)")
        }
        if allWorkloads || only == "initial style" {
            autoreleasepool { _ = Editor(note(sections: sections)) }
            let stats = measureInitialStyle(sections: sections)
            print("  \(padLabel("initial style", to: 25)) \(stats)")
            print("    \(stats.rawSamples)")
        }
    }
}

MainActor.assumeIsolated { run() }
