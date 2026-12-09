import AppKit

// The NSTextView layer of the Notes editor, independent of its window and tab
// controllers.

/// A small color swatch placed just after an inline-code color (e.g. `#00FF3F`).
/// Clicking it copies the color string to the pasteboard.
final class ColorChipButton: NSButton {
    var onClick: (() -> Void)?
    var swatch: NSColor = .clear { didSet { needsDisplay = true } }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    /// The click is handled in `mouseDown` with no target/action, so a
    /// VoiceOver press would otherwise do nothing.
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        // A round swatch, matching the ink palette and the system color well.
        let path = NSBezierPath(ovalIn: rect)
        swatch.setFill()
        path.fill()
        // A hairline border keeps light/white swatches visible against the page.
        NSColor.separatorColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// `NSTextView` subclass that adds ⇧⌘L "split selection into lines" — the
/// Sublime/VS Code multi-cursor gesture, which requests a collapsed insertion
/// point at the end of the selected content on each line the selection touches
/// (see `lineEndCarets(for:in:)`). `NSTextView` decides how many of those
/// zero-length ranges it keeps; current AppKit keeps only the first, so typing
/// lands at that caret.
final class MultiCursorTextView: NSTextView, NSViewToolTipOwner {
    weak var maskController: EnvMaskController?
    var onCopySecret: (() -> Void)?
    let lockSize: CGFloat = 16
    /// Set while a reflow replaces the text, so the `textDidChange` it emits
    /// cannot start another reflow.
    var isReflowing = false
    /// Reflows the edits since the last pass could affect, as recorded by
    /// `shouldChangeText`. `nil` means no edit was recorded (an edit path that
    /// bypassed it), so the next pass checks everything.
    var pendingReflowScope: ReflowScope?
    /// Post-edit UTF-16 ranges corresponding to `pendingReflowScope`; `nil`
    /// requests a conservative whole-document formatting pass.
    var pendingReflowRanges: [NSRange]?
    /// Reflows owed wherever the next edit lands: a table left unaligned
    /// because the caret was inside it, or text replaced wholesale.
    var carriedReflowScope: ReflowScope = .all
    /// Specific post-edit UTF-16 ranges for `carriedReflowScope` when known
    /// (e.g. a single table skipped under the caret); `nil` requests a
    /// whole-document pass for `carriedReflowScope`.
    var carriedReflowRanges: [NSRange]?
    /// Installed gutter buttons by spec key plus occurrence, so a change to
    /// one affordance (e.g. typing inside one code block) replaces only that
    /// button rather than every button in the gutter.
    var gutterButtons: [String: GutterButton] = [:]
    /// Signature of the gutter buttons currently installed. `layout()` runs on
    /// every display pass; rebuilding the gutter subviews each time
    /// (removeFromSuperview + addSubview) re-dirties Auto Layout and makes the
    /// window perpetually "need another Update Constraints pass", which AppKit
    /// eventually aborts with an NSGenericException. We only touch the subview
    /// tree when this signature actually changes.
    var gutterSignature = ""
    /// Color swatches placed after inline-code colors, reused in place across
    /// layout passes to avoid subview churn.
    private var colorChips: [ColorChipButton] = []
    private struct ColorChipLayoutKey: Equatable {
        let value: String
        let frame: NSRect
    }
    private var colorChipLayoutKeys: [ColorChipLayoutKey] = []
    private var lastSecretToolTipRects: [NSRect] = []
    private var needsSecretAffordanceUpdate = false
    private var clipViewBoundsObserver: NSObjectProtocol?
    /// Inline previews keyed by URL occurrence, so layout changes can move an
    /// in-flight view without cancelling and restarting its download.
    var imagePreviews: [String: MarkdownImagePreviewView] = [:]
    var imagePreviewSignature = ""
    /// URLs that have decoded into a real image. A gutter copy button is only
    /// offered after that point, so broken/loading previews don't imply a
    /// successful render.
    var renderedImageURLs: Set<String> = []
    /// Fallback scan caches used only when no `MarkdownStyler` is attached as
    /// `textStorage.delegate`. When a styler is active, overlays read directly
    /// from its incrementally maintained structure index.
    var cachedFencedBlockRanges: [NSRange]?
    private var cachedColorChipMatches: [ColorChip.Match]?
    var cachedMarkdownImageMatches: [MarkdownImage.Match]?

    isolated deinit {
        if let clipViewBoundsObserver {
            NotificationCenter.default.removeObserver(clipViewBoundsObserver)
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        layoutManager?.allowsNonContiguousLayout = true
        if let clipViewBoundsObserver {
            NotificationCenter.default.removeObserver(clipViewBoundsObserver)
            self.clipViewBoundsObserver = nil
        }
        guard let clipView = enclosingScrollView?.contentView else { return }
        clipView.postsBoundsChangedNotifications = true
        clipViewBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.needsLayout = true
            }
        }
    }

    var activeMarkdownStyler: MarkdownStyler? {
        guard let styler = textStorage?.delegate as? MarkdownStyler,
              styler.structureLength == textStorage?.length else {
            return nil
        }
        return styler
    }

    /// Direct non-copying view of the backing storage string when available.
    var storageNSString: NSString {
        textStorage?.mutableString ?? (string as NSString)
    }

    /// Keep the editable storage plaintext while exposing the controller's
    /// redacted presentation to assistive technologies. Calling
    /// `setAccessibilityValue` on NSTextView edits the document and emits
    /// `textDidChange`, so masking must be implemented as a getter only.
    override func accessibilityValue() -> String? {
        maskController?.accessibilityText ?? super.accessibilityValue()
    }

    private func invalidateTextScanCaches() {
        cachedFencedBlockRanges = nil
        cachedColorChipMatches = nil
        cachedMarkdownImageMatches = nil
    }

    override func didChangeText() {
        super.didChangeText()
        if activeMarkdownStyler == nil {
            invalidateTextScanCaches()
        }
    }

    override var string: String {
        get { super.string }
        set {
            super.string = newValue
            invalidateTextScanCaches()
            // Programmatic replacement bypasses `shouldChangeText`; settle
            // everything on the next edit.
            carriedReflowScope = .all
            carriedReflowRanges = nil
        }
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else {
            return false
        }
        recordReflowScope(for: [affectedCharRange], replacements: replacementString.map { [$0] })
        return true
    }

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings) else {
            return false
        }
        recordReflowScope(for: affectedRanges.map(\.rangeValue), replacements: replacementStrings)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "l" {
            splitSelectionIntoLines()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Clicking the hover lock toggles a secret's visibility; clicking a masked
    /// `.env` value copies it; clicking a `[ ]` / `[x]` toggles it. Any other
    /// click behaves normally.
    override func mouseDown(with event: NSEvent) {
        if openLink(at: event) { return }
        if copySecret(at: event) { return }
        if toggleTaskCheckbox(at: event) { return }
        // `super` tracks the press until the mouse is up. The pressed line's
        // hidden emphasis markers stay hidden until the click sequence ends,
        // so its text does not move under the pointer mid-gesture.
        let concealer = maskController?.markerConcealer
        concealer?.holdReveal()
        super.mouseDown(with: event)
        concealer?.releaseRevealAfterClickSequence()
    }

    /// A key ends a click's hold on the hidden markers: the caret's line shows
    /// its raw Markdown before the key acts on it.
    override func keyDown(with event: NSEvent) {
        maskController?.markerConcealer.releaseReveal()
        super.keyDown(with: event)
    }

    /// Single-click on a link (bare URL or markdown link) opens it in the
    /// user's default browser via NSWorkspace.
    private func openLink(at event: NSEvent) -> Bool {
        guard event.clickCount == 1, let layoutManager, let textContainer, let textStorage else { return false }
        let ns = string as NSString
        guard ns.length > 0 else { return false }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)

        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint, in: textContainer, fractionOfDistanceThroughGlyph: &fraction
        )
        // Ignore clicks past the end of the line's text (in the trailing margin).
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard containerPoint.x <= used.maxX else { return false }

        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < ns.length,
              let value = textStorage.attribute(.link, at: charIndex, effectiveRange: nil) else { return false }
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        guard let url else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    override func layout() {
        super.layout()
        layoutManager?.allowsNonContiguousLayout = true
        let visibleChars = visibleOverlayCharacterRange()
        needsSecretAffordanceUpdate = false
        updateSecretToolTipsAndCursorRects(visibleChars: visibleChars)
        layoutMarkdownImages(visibleChars: visibleChars)
        layoutGutterIcons(visibleChars: visibleChars)
        layoutColorChips(visibleChars: visibleChars)
    }

    /// UTF-16 character range overlapping the current viewport (plus vertical
    /// overscan), avoiding forced layout of offscreen sections.
    func visibleOverlayCharacterRange() -> NSRange {
        guard let layoutManager, let textContainer else { return NSRange(location: 0, length: 0) }
        let length = storageNSString.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }

        let viewRect: NSRect
        if !visibleRect.isEmpty {
            viewRect = visibleRect
        } else if let clipBounds = enclosingScrollView?.contentView.bounds, !clipBounds.isEmpty {
            viewRect = clipBounds
        } else {
            return NSRange(location: 0, length: 0)
        }

        let origin = textContainerOrigin
        let expanded = viewRect.insetBy(dx: 0, dy: -300)
        let containerRect = NSRect(
            x: max(0, expanded.origin.x - origin.x),
            y: max(0, expanded.origin.y - origin.y),
            width: max(1, expanded.width),
            height: max(1, expanded.height)
        )
        var glyphs = layoutManager.glyphRange(
            forBoundingRectWithoutAdditionalLayout: containerRect,
            in: textContainer
        )
        if glyphs.length == 0, layoutManager.allowsNonContiguousLayout {
            glyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        }
        guard glyphs.length > 0 else { return NSRange(location: 0, length: 0) }
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    /// Binary-searches a sorted array for the slice overlapping `visibleRange`.
    static func visibleSliceBounds<T>(
        in items: [T],
        visibleRange: NSRange,
        rangeOf: (T) -> NSRange
    ) -> Range<Int> {
        guard !items.isEmpty, visibleRange.length > 0 else { return 0..<0 }
        let visStart = visibleRange.location
        let visEnd = NSMaxRange(visibleRange)
        var lo = 0
        var hi = items.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if NSMaxRange(rangeOf(items[mid])) <= visStart {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var end = lo
        while end < items.count && rangeOf(items[end]).location < visEnd {
            end += 1
        }
        return lo..<end
    }

    private func colorChipMatches() -> [ColorChip.Match] {
        if let stylerMatches = activeMarkdownStyler?.colorChipMatches {
            return stylerMatches
        }
        if let cachedColorChipMatches { return cachedColorChipMatches }
        let matches = ColorChip.matches(in: string)
        cachedColorChipMatches = matches
        return matches
    }

    /// Places a clickable color swatch just after each visible inline-code span
    /// whose content is a color. Reuses existing `ColorChipButton` subviews in
    /// place to avoid churn across scroll and edit passes.
    private func layoutColorChips(visibleChars: NSRange? = nil) {
        guard let layoutManager, let textContainer else { return }
        let ns = storageNSString
        let visible = visibleChars ?? visibleOverlayCharacterRange()
        let matches = colorChipMatches()
        let slice = Self.visibleSliceBounds(in: matches, visibleRange: visible) { $0.range }
        let chipSize: CGFloat = 12
        let origin = textContainerOrigin

        struct Spec { let value: String; let color: NSColor; let frame: NSRect }
        var specs: [Spec] = []
        var layoutKeys: [ColorChipLayoutKey] = []
        specs.reserveCapacity(slice.count)
        layoutKeys.reserveCapacity(slice.count)
        for idx in slice {
            let match = matches[idx]
            guard NSMaxRange(match.range) <= ns.length else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: match.range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            // Sit the swatch just past the end of the code span, vertically centered.
            let frame = NSRect(x: rect.maxX + origin.x + 6,
                               y: rect.midY + origin.y - chipSize / 2,
                               width: chipSize, height: chipSize)
            specs.append(Spec(value: match.value, color: match.color, frame: frame))
            layoutKeys.append(ColorChipLayoutKey(value: match.value, frame: frame))
        }

        guard layoutKeys != colorChipLayoutKeys else { return }
        colorChipLayoutKeys = layoutKeys

        // Reuse existing ColorChipButton instances instead of nuking and rebuilding.
        while colorChips.count > specs.count {
            colorChips.removeLast().removeFromSuperview()
        }
        for (index, spec) in specs.enumerated() {
            let chip: ColorChipButton
            if index < colorChips.count {
                chip = colorChips[index]
                if chip.frame != spec.frame { chip.frame = spec.frame }
            } else {
                chip = ColorChipButton(frame: spec.frame)
                addSubview(chip)
                colorChips.append(chip)
            }
            chip.swatch = spec.color
            chip.toolTip = "Copy \(spec.value)"
            chip.setAccessibilityLabel("Copy \(spec.value)")
            let value = spec.value
            chip.onClick = { [weak self] in
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(value, forType: .string)
                self?.onCopySecret?()
            }
        }
    }

    // MARK: - Env secret copy + hover affordances

    /// View-space rects of currently visible masked secret values.
    private func secretRects(in visibleRange: NSRange? = nil) -> [NSRect] {
        guard let maskController, !maskController.maskedRanges.isEmpty,
              let layoutManager, let textContainer else { return [] }
        let length = storageNSString.length
        let visible = visibleRange ?? visibleOverlayCharacterRange()
        let slice = Self.visibleSliceBounds(in: maskController.maskedRanges, visibleRange: visible) { $0 }
        guard !slice.isEmpty else { return [] }
        let origin = textContainerOrigin
        var rects: [NSRect] = []
        rects.reserveCapacity(slice.count)
        for idx in slice {
            let range = maskController.maskedRanges[idx]
            guard NSMaxRange(range) <= length else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            rect.origin.x += origin.x
            rect.origin.y += origin.y
            rects.append(rect)
        }
        return rects
    }

    /// Marks secret tooltips, cursor rects, and overlay views dirty so AppKit
    /// coalesces their refresh into the next single `layout()` pass.
    func markSecretAffordancesDirty() {
        needsSecretAffordanceUpdate = true
        needsLayout = true
    }

    private func updateSecretToolTipsAndCursorRects(visibleChars: NSRange) {
        let rects = secretRects(in: visibleChars)
        guard rects != lastSecretToolTipRects else { return }
        lastSecretToolTipRects = rects
        removeAllToolTips()
        for rect in rects {
            addToolTip(rect, owner: self, userData: nil)
        }
        window?.invalidateCursorRects(for: self)
    }

    /// Refresh the pointing-hand cursor rects, tooltips, and gutter/chip overlays
    /// for visible secrets.
    func updateSecretAffordances() {
        layoutManager?.allowsNonContiguousLayout = true
        let visibleChars = visibleOverlayCharacterRange()
        needsSecretAffordanceUpdate = false
        updateSecretToolTipsAndCursorRects(visibleChars: visibleChars)
        layoutGutterIcons(visibleChars: visibleChars)
        layoutColorChips(visibleChars: visibleChars)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for rect in secretRects() {
            addCursorRect(rect, cursor: .pointingHand)
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag,
              point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        "Click to copy"
    }

    private func copySecret(at event: NSEvent) -> Bool {
        guard let maskController, !maskController.maskedRanges.isEmpty,
              let layoutManager, let textContainer else { return false }
        let ns = storageNSString
        let viewPoint = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)

        // Narrow candidate secrets via O(log S) lookup around the clicked character.
        let ranges = maskController.maskedRanges
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint, in: textContainer, fractionOfDistanceThroughGlyph: &fraction
        )
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        var lo = 0
        var hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if NSMaxRange(ranges[mid]) <= charIndex {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let checkStart = max(0, lo - 1)
        let checkEnd = min(ranges.count, lo + 2)
        for idx in checkStart..<checkEnd {
            let range = ranges[idx]
            guard NSMaxRange(range) <= ns.length else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                .insetBy(dx: -3, dy: -2)
            guard rect.contains(containerPoint) else { continue }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(ns.substring(with: range), forType: .string)
            onCopySecret?()
            return true
        }
        return false
    }

    private static let taskCheckbox = try! NSRegularExpression(
        pattern: #"^[ \t]*[-*+][ \t]+(\[[ xX]\])"#
    )

    private func toggleTaskCheckbox(at event: NSEvent) -> Bool {
        guard let layoutManager, let textContainer, let textStorage else { return false }
        let ns = string as NSString
        guard ns.length > 0 else { return false }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)

        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint, in: textContainer, fractionOfDistanceThroughGlyph: &fraction
        )
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < ns.length else { return false }

        // Find a checkbox on the clicked line.
        let lineRange = ns.lineRange(for: NSRange(location: charIndex, length: 0))
        let line = ns.substring(with: lineRange)
        let lineNSRange = NSRange(location: 0, length: (line as NSString).length)
        guard let match = Self.taskCheckbox.firstMatch(in: line, range: lineNSRange) else {
            return false
        }
        let boxInLine = match.range(at: 1)
        guard boxInLine.location != NSNotFound else { return false }
        let boxRange = NSRange(location: lineRange.location + boxInLine.location, length: boxInLine.length)

        // Only toggle if the click actually landed on the checkbox glyphs.
        let boxGlyphs = layoutManager.glyphRange(forCharacterRange: boxRange, actualCharacterRange: nil)
        let boxRect = layoutManager.boundingRect(forGlyphRange: boxGlyphs, in: textContainer)
            .insetBy(dx: -4, dy: -2)
        guard boxRect.contains(containerPoint) else { return false }

        // Flip the mark character ([ ] <-> [x]) through the normal edit path
        // so undo, re-styling, and the binding/save all fire.
        let markRange = NSRange(location: boxRange.location + 1, length: 1)
        let current = ns.substring(with: markRange)
        let replacement = current.lowercased() == "x" ? " " : "x"
        guard shouldChangeText(in: markRange, replacementString: replacement) else { return false }
        textStorage.replaceCharacters(in: markRange, with: replacement)
        didChangeText()
        return true
    }

    private func splitSelectionIntoLines() {
        let carets = Self.lineEndCarets(for: selectedRanges.map(\.rangeValue), in: string as NSString)
        guard !carets.isEmpty else { return }
        selectedRanges = carets.map { NSValue(range: $0) }
    }

    /// The carets ⇧⌘L requests: one collapsed insertion point at the end of
    /// the selected content on every line each selection touches, sorted and
    /// de-duplicated as `NSTextView` requires. A bare caret is kept as-is so
    /// pre-existing multi-cursor state survives. Lines end at any line
    /// terminator, and CRLF counts as one terminator.
    nonisolated static func lineEndCarets(for selections: [NSRange], in text: NSString) -> [NSRange] {
        var cursors: [NSRange] = []
        for selection in selections {
            guard selection.length > 0 else {
                cursors.append(selection)
                continue
            }
            let selectionEnd = min(NSMaxRange(selection), text.length)
            var lineStart = min(selection.location, text.length)
            while lineStart < selectionEnd {
                var lineEnd = 0
                var contentsEnd = 0
                text.getLineStart(
                    nil, end: &lineEnd, contentsEnd: &contentsEnd,
                    for: NSRange(location: lineStart, length: 0)
                )
                cursors.append(NSRange(location: min(max(contentsEnd, lineStart), selectionEnd), length: 0))
                guard lineEnd > lineStart else { break }
                lineStart = lineEnd
            }
        }
        return cursors
            .sorted { $0.location < $1.location }
            .reduce(into: [NSRange]()) { result, range in
                if result.last?.location != range.location { result.append(range) }
            }
    }
}
