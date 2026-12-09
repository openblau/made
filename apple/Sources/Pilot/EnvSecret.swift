import AppKit

/// Recognizes `.env`-style assignments in a note — `KEY="value"`,
/// `export KEY=value`, etc. — so their values can be masked in the editor and
/// copied on click. Keys are required to be uppercase (the env convention) so
/// ordinary prose like `a = b` isn't mistaken for a secret.
enum EnvSecret {
    static let mask = "••••••••"

    private static let line = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:export[ \t]+)?([A-Z_][A-Z0-9_]*)[ \t]*=[ \t]*(\S.*?)[ \t]*$"#,
        options: .anchorsMatchLines
    )

    struct Match {
        /// The key name (e.g. `JOE_PLAYER_ONE`) — stable identity for the
        /// per-secret reveal toggle, since char ranges shift as you edit.
        let key: String
        let keyRange: NSRange
        /// The secret content range — inside the quotes when the value is quoted.
        let valueRange: NSRange
        /// The string to place on the pasteboard.
        let value: String
    }

    static func matches(in string: String, range: NSRange? = nil) -> [Match] {
        let ns = string as NSString
        let scanRange = range ?? NSRange(location: 0, length: ns.length)
        guard scanRange.length > 0,
              ns.range(of: "=", options: .literal, range: scanRange).location != NSNotFound else {
            return []
        }
        var result: [Match] = []

        line.enumerateMatches(
            in: string, options: [.withTransparentBounds, .withoutAnchoringBounds], range: scanRange
        ) { match, _, _ in
            guard let match else { return }
            let keyRange = match.range(at: 1)
            var valueRange = match.range(at: 2)
            guard valueRange.location != NSNotFound, valueRange.length > 0 else { return }

            // Strip a matching pair of surrounding quotes from what we mask/copy.
            if valueRange.length >= 2 {
                let first = ns.character(at: valueRange.location)
                let last = ns.character(at: NSMaxRange(valueRange) - 1)
                if (first == 0x22 && last == 0x22) || (first == 0x27 && last == 0x27) {
                    valueRange = NSRange(location: valueRange.location + 1, length: valueRange.length - 2)
                }
            }
            guard valueRange.length > 0 else { return }

            result.append(Match(key: ns.substring(with: keyRange),
                                keyRange: keyRange,
                                valueRange: valueRange,
                                value: ns.substring(with: valueRange)))
        }
        return result
    }

    /// Returns a presentation-safe copy of a note. Notes deliberately remain
    /// plaintext in SwiftData; this helper prevents that plaintext from leaking
    /// into secondary UI such as tab titles and accessibility values.
    static func redacted(_ string: String, revealing revealedKeys: Set<String> = []) -> String {
        let mutable = NSMutableString(string: string)
        for match in matches(in: string).reversed() where !revealedKeys.contains(match.key) {
            mutable.replaceCharacters(in: match.valueRange, with: mask)
        }
        return mutable as String
    }
}

/// Masks `.env` secret values in an `NSTextView` by substituting bullet glyphs
/// at the layout-manager level — the real characters stay in the text storage
/// (so the note still persists as plain text), only the rendered glyphs change.
/// Values stay masked until the user unlocks them with the per-line lock; the
/// caret never reveals them.
///
/// As the editor's one layout-manager delegate it also draws the emphasis
/// markers `markerConcealer` hides as nothing.
@MainActor
final class EnvMaskController: NSObject, @preconcurrency NSLayoutManagerDelegate {
    weak var textView: MultiCursorTextView? {
        didSet {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSTextStorage.didProcessEditingNotification, object: nil)
            markerConcealer.textView = textView
            // A reveal that lands after a click (not through `refresh`) can
            // rewrap a paragraph and move the secrets below it.
            markerConcealer.didChangePresentation = { [weak self] in
                self?.textView?.markSecretAffordancesDirty()
            }
            hasRefreshedOnce = false
            textChangedSinceRefresh = true
            maskedRanges = []
            secrets = []
            if let storage = textView?.textStorage {
                center.addObserver(
                    self,
                    selector: #selector(storageDidProcessEditing(_:)),
                    name: NSTextStorage.didProcessEditingNotification,
                    object: storage
                )
            }
        }
    }
    let markerConcealer = MarkdownMarkerConcealer()
    /// Sorted, disjoint masked secret value ranges in current storage coordinates.
    private(set) var maskedRanges: [NSRange] = []
    /// All secrets currently in the document (for hover/lock hit-testing).
    private(set) var secrets: [EnvSecret.Match] = []
    /// Keys the user has explicitly unlocked via the per-line lock toggle.
    private var revealedKeys: Set<String> = []
    private var hasRefreshedOnce = false
    private var textChangedSinceRefresh = true
    private var revealStateChanged = false
    private var bulletGlyphCache: [NSFont: CGGlyph] = [:]

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func isRevealed(_ key: String) -> Bool { revealedKeys.contains(key) }

    var accessibilityText: String? {
        textView.map { EnvSecret.redacted($0.string, revealing: revealedKeys) }
    }

    func toggleReveal(_ key: String) {
        if revealedKeys.contains(key) {
            revealedKeys.remove(key)
        } else {
            revealedKeys.insert(key)
        }
        revealStateChanged = true
        refresh()
        if let textView {
            NSAccessibility.post(element: textView, notification: .valueChanged)
        }
    }

    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        textChangedSinceRefresh = true
        guard !maskedRanges.isEmpty else { return }
        maskedRanges = Self.mappedMaskedRanges(
            maskedRanges,
            editedRange: storage.editedRange,
            delta: storage.changeInLength
        )
    }

    /// Maps previously masked ranges into post-edit coordinates so keystrokes
    /// above secrets shift them cleanly without triggering glyph invalidation.
    /// Any portion overlapping the edited span is dropped so `refresh()` treats
    /// the edited span as changed if it is still (or newly) masked.
    private nonisolated static func mappedMaskedRanges(
        _ ranges: [NSRange], editedRange: NSRange, delta: Int
    ) -> [NSRange] {
        let editStart = editedRange.location
        let newEditEnd = NSMaxRange(editedRange)
        let oldEditEnd = newEditEnd - delta
        var mapped: [NSRange] = []
        mapped.reserveCapacity(ranges.count)
        for range in ranges {
            let rangeEnd = NSMaxRange(range)
            if rangeEnd <= editStart {
                mapped.append(range)
            } else if range.location >= oldEditEnd {
                mapped.append(NSRange(location: range.location + delta, length: range.length))
            } else {
                if range.location < editStart {
                    mapped.append(NSRange(location: range.location, length: editStart - range.location))
                }
                if rangeEnd > oldEditEnd {
                    let tailLength = rangeEnd - oldEditEnd
                    if tailLength > 0 {
                        mapped.append(NSRange(location: newEditEnd, length: tailLength))
                    }
                }
            }
        }
        return mapped
    }

    /// Recompute which secret values should be masked and re-lay-out only the
    /// symmetric difference of truly changed ranges. The editor supplies the
    /// styler's index on text changes; standalone reveal toggles can still
    /// request a fresh parse.
    func refresh(secretMatches: [EnvSecret.Match]? = nil) {
        guard let textView, let layoutManager = textView.layoutManager else { return }
        markerConcealer.refresh()

        let editedSinceRefresh = textChangedSinceRefresh
        let revealChanged = revealStateChanged
        if hasRefreshedOnce, !editedSinceRefresh, !revealChanged {
            if let secretMatches {
                if secretMatches.count == secrets.count,
                   secretMatches.elementsEqual(secrets, by: { $0.valueRange == $1.valueRange && $0.key == $1.key }) {
                    return
                }
            } else {
                return
            }
        }
        hasRefreshedOnce = true
        textChangedSinceRefresh = false
        revealStateChanged = false

        let matches = secretMatches ?? EnvSecret.matches(in: textView.string)
        secrets = matches

        // Locked by default: a value is only visible when the user explicitly
        // unlocks its key. Caret position / hover never reveal it, so clicking
        // into or mousing over a secret line keeps the value hidden.
        var newMasked: [NSRange] = []
        newMasked.reserveCapacity(matches.count)
        for match in matches where !revealedKeys.contains(match.key) {
            newMasked.append(match.valueRange)
        }

        if newMasked != maskedRanges {
            let length = textView.textStorage?.length ?? (textView.string as NSString).length
            var oldSet = IndexSet()
            for range in maskedRanges {
                let start = min(range.location, length)
                let end = min(NSMaxRange(range), length)
                if end > start { oldSet.insert(integersIn: start..<end) }
            }
            var newSet = IndexSet()
            for range in newMasked {
                let start = min(range.location, length)
                let end = min(NSMaxRange(range), length)
                if end > start { newSet.insert(integersIn: start..<end) }
            }
            let invalidated = oldSet.symmetricDifference(newSet)
            maskedRanges = newMasked

            for range in invalidated.rangeView {
                let characters = NSRange(location: range.lowerBound, length: range.count)
                layoutManager.invalidateGlyphs(
                    forCharacterRange: characters, changeInLength: 0, actualCharacterRange: nil
                )
                layoutManager.invalidateLayout(forCharacterRange: characters, actualCharacterRange: nil)
            }
            textView.needsDisplay = true
            textView.markSecretAffordancesDirty()
        } else if editedSinceRefresh || revealChanged {
            // Affordance rects (lock/tooltip/gutter/chips) may shift on edits
            // even when masked glyph sets are unchanged; coalesce into layout().
            textView.markSecretAffordancesDirty()
        }
    }

    func layoutManager(_ layoutManager: NSLayoutManager,
                       shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                       characterIndexes charIndexes: UnsafePointer<Int>,
                       font: NSFont,
                       forGlyphRange glyphRange: NSRange) -> Int {
        let glyphCount = glyphRange.length
        guard glyphCount > 0 else { return 0 }

        var first = charIndexes[0]
        var last = first
        if glyphCount > 1 {
            for i in 1..<glyphCount {
                let idx = charIndexes[i]
                if idx < first { first = idx }
                if idx > last { last = idx }
            }
        }

        // O(log S) binary search over sorted `maskedRanges` for ranges overlapping [first, last].
        let rangeCount = maskedRanges.count
        var maskedStart = rangeCount
        var maskedEnd = rangeCount
        if !maskedRanges.isEmpty {
            var lo = 0
            var hi = rangeCount
            while lo < hi {
                let mid = (lo + hi) >> 1
                let r = maskedRanges[mid]
                if r.location + r.length <= first {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            maskedStart = lo
            var end = lo
            while end < rangeCount && maskedRanges[end].location <= last {
                end += 1
            }
            maskedEnd = end
        }
        let anyMasked = maskedStart < maskedEnd

        var concealed: [NSRange] = []
        if let storage = layoutManager.textStorage {
            concealed = markerConcealer.concealedRanges(
                in: NSRange(location: first, length: last - first + 1), of: storage
            )
        }
        let anyConcealed = !concealed.isEmpty
        guard anyMasked || anyConcealed else { return 0 }

        let bullet = anyMasked ? bulletGlyph(for: font) : 0
        withUnsafeTemporaryAllocation(of: CGGlyph.self, capacity: glyphCount) { substituted in
            withUnsafeTemporaryAllocation(of: NSLayoutManager.GlyphProperty.self, capacity: glyphCount) { properties in
                guard let subBase = substituted.baseAddress,
                      let propBase = properties.baseAddress else { return }
                for i in 0..<glyphCount {
                    let index = charIndexes[i]
                    var masked = false
                    if anyMasked {
                        for m in maskedStart..<maskedEnd {
                            let r = maskedRanges[m]
                            if index >= r.location && index < r.location + r.length {
                                masked = true
                                break
                            }
                        }
                    }
                    subBase[i] = masked ? bullet : glyphs[i]

                    var isConcealed = false
                    if anyConcealed {
                        for r in concealed where index >= r.location && index < r.location + r.length {
                            isConcealed = true
                            break
                        }
                    }
                    // A null glyph takes no room and draws nothing; the character it
                    // stands for is still there to select, copy, and save.
                    propBase[i] = isConcealed ? .null : props[i]
                }
                layoutManager.setGlyphs(subBase, properties: propBase, characterIndexes: charIndexes,
                                        font: font, forGlyphRange: glyphRange)
            }
        }
        return glyphCount
    }

    private func bulletGlyph(for font: NSFont) -> CGGlyph {
        if let cached = bulletGlyphCache[font] { return cached }
        let glyph = Self.glyph(for: "•", font: font)
        if bulletGlyphCache.count >= 16 { bulletGlyphCache.removeAll(keepingCapacity: true) }
        bulletGlyphCache[font] = glyph
        return glyph
    }

    private static func glyph(for character: Character, font: NSFont) -> CGGlyph {
        let utf16 = character.utf16
        guard let first = utf16.first else { return 0 }
        if utf16.count == 1 {
            var char: UniChar = first
            var glyph: CGGlyph = 0
            CTFontGetGlyphsForCharacters(font as CTFont, &char, &glyph, 1)
            return glyph
        }
        var chars = Array(utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        CTFontGetGlyphsForCharacters(font as CTFont, &chars, &glyphs, chars.count)
        return glyphs.first ?? 0
    }
}
