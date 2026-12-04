import AppKit

extension NSAttributedString.Key {
    /// Marks an emphasis delimiter (`**`, `*`, `_`, `~~`) the editor may draw
    /// as nothing while no selection touches its line. Presentation only: the
    /// character stays in the storage, so the note still saves as Markdown.
    static let markdownConcealableMarker = NSAttributedString.Key("markdownConcealableMarker")
}

/// Live GitHub-Flavored-Markdown styling for an `NSTextView`. The raw
/// markdown stays in the text storage (and is what we persist) — this only
/// layers visual attributes on top, in place, so `# Hello` renders at H1
/// size, `**bold**` goes bold, etc., all in a single editable view. Emphasis
/// delimiters are also tagged `.markdownConcealableMarker`, which
/// `MarkdownMarkerConcealer` hides away from the caret's line.
///
/// Hooked in as the text storage's delegate. A character edit restyles only
/// the dirty region: the `\n`-delimited lines the edit touched, plus the lines
/// of any fenced block or image whose extent changed (an opening fence typed
/// at the top re-pairs every fence below it, so that edit falls back to a
/// large region or a full pass). Every rule other than fences and images is
/// confined to one line, so restyling whole lines reproduces exactly what a
/// full pass would produce. Because we only ever change *attributes*, the
/// follow-up edit pass carries `.editedAttributes` rather than
/// `.editedCharacters`, so re-styling never recurses.
final class MarkdownStyler: NSObject, NSTextStorageDelegate {
    /// What the most recent pass restyled, for tests and latency profiling.
    struct PassReport: Equatable {
        var isFullPass: Bool
        var styledLength: Int
        var documentLength: Int
        var regionCount: Int
    }

    var baseSize: CGFloat {
        didSet {
            guard baseSize != oldValue else { return }
            bodyFont = NSFont.monospacedSystemFont(ofSize: baseSize, weight: .regular)
            headingFonts = Self.makeHeadingFonts(baseSize: baseSize)
        }
    }
    private var bodyFont: NSFont
    private var headingFonts: [Int: NSFont]
    private var isStyling = false
    /// Document-wide structure from the last pass, in that pass's coordinates.
    /// `nil` forces the next edit to take a full pass.
    private var structure: DocumentStructure?
    /// The styling pass's secret index, reused by glyph masking so an edit
    /// doesn't parse the same note a second time.
    var secretMatches: [EnvSecret.Match] { structure?.secrets ?? [] }
    private(set) var lastPass = PassReport(isFullPass: true, styledLength: 0, documentLength: 0, regionCount: 0)

    /// Above this share of the document, one full pass is cheaper than
    /// several regional ones and produces the same attributes.
    private static let fullPassFraction = 0.5

    init(baseSize: CGFloat) {
        self.baseSize = baseSize
        self.bodyFont = NSFont.monospacedSystemFont(ofSize: baseSize, weight: .regular)
        self.headingFonts = Self.makeHeadingFonts(baseSize: baseSize)
    }

    func textStorage(_ textStorage: NSTextStorage,
                     didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange,
                     changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), !isStyling else { return }
        isStyling = true
        styleEdit(textStorage, editedRange: editedRange, changeInLength: delta)
        isStyling = false
    }

    /// Full pass over the whole document. Also resets the structure index.
    func style(_ storage: NSTextStorage) {
        let string = storage.string
        let current = DocumentStructure(string)
        structure = current
        let full = NSRange(location: 0, length: current.length)
        lastPass = PassReport(isFullPass: true, styledLength: full.length,
                              documentLength: full.length, regionCount: 1)
        guard full.length > 0 else { return }
        storage.beginEditing()
        style(storage, region: full, string: string, structure: current)
        storage.endEditing()
    }

    /// Restyles what a character edit invalidated. `editedRange` is in
    /// post-edit coordinates and `delta` is the change in length, exactly as
    /// `NSTextStorage` reports them.
    func styleEdit(_ storage: NSTextStorage, editedRange: NSRange, changeInLength delta: Int) {
        let string = storage.string
        let ns = string as NSString
        guard let previous = structure,
              previous.length + delta == ns.length,
              editedRange.location != NSNotFound,
              NSMaxRange(editedRange) <= ns.length,
              NSMaxRange(editedRange) - delta >= editedRange.location else {
            style(storage)
            return
        }
        let current = DocumentStructure(
            string, updating: previous, editedRange: editedRange, delta: delta
        )

        var dirty = IndexSet()
        func markLines(_ range: NSRange) {
            let lines = ns.newlineDelimitedLines(covering: range)
            if lines.length > 0 { dirty.insert(integersIn: lines.location..<NSMaxRange(lines)) }
        }
        markLines(editedRange)
        // A fence or image whose extent differs from its pre-edit extent
        // changes how its every line is styled, wherever those lines are.
        for range in Self.changedRanges(previous.fences, current.fences, editedRange: editedRange, delta: delta) {
            markLines(range)
        }
        for range in Self.changedRanges(previous.images.map(\.range), current.images.map(\.range),
                                        editedRange: editedRange, delta: delta) {
            markLines(range)
        }
        // An image is styled as a unit (protection + its line's reserved
        // preview space), so a region must contain all of any image it touches.
        var expanded = true
        while expanded {
            expanded = false
            for image in current.images where image.range.length > 0 {
                let span = image.range.location..<NSMaxRange(image.range)
                if dirty.intersects(integersIn: span), !dirty.contains(integersIn: span) {
                    markLines(image.range)
                    expanded = true
                }
            }
        }

        let styledLength = dirty.count
        if Double(styledLength) > Double(ns.length) * Self.fullPassFraction {
            style(storage)
            return
        }
        structure = current
        let regions = dirty.rangeView.map { NSRange(location: $0.lowerBound, length: $0.count) }
        lastPass = PassReport(isFullPass: false, styledLength: styledLength,
                              documentLength: ns.length, regionCount: regions.count)
        guard !regions.isEmpty else { return }
        storage.beginEditing()
        for region in regions {
            style(storage, region: region, string: string, structure: current)
        }
        storage.endEditing()
    }

    // MARK: - Dirty-region bookkeeping

    /// Ranges present before or after the edit but not both, with pre-edit
    /// ranges mapped into post-edit coordinates. A range overlapping the edit
    /// is stretched over the edited span (which is restyled regardless).
    static func changedRanges(_ old: [NSRange], _ new: [NSRange],
                              editedRange: NSRange, delta: Int) -> [NSRange] {
        guard !old.isEmpty || !new.isEmpty else { return [] }
        struct Key: Hashable { let location: Int; let length: Int }
        func key(_ range: NSRange) -> Key { Key(location: range.location, length: range.length) }

        let mapped = old.map { mappedRange($0, editedRange: editedRange, delta: delta) }
        let before = Set(mapped.map(key))
        let after = Set(new.map(key))
        return mapped.filter { !after.contains(key($0)) } + new.filter { !before.contains(key($0)) }
    }

    private static func mappedRange(_ range: NSRange, editedRange: NSRange, delta: Int) -> NSRange {
        let editStart = editedRange.location
        let newEditEnd = NSMaxRange(editedRange)
        let oldEditEnd = newEditEnd - delta
        if NSMaxRange(range) <= editStart { return range }
        if range.location >= oldEditEnd {
            return NSRange(location: range.location + delta, length: range.length)
        }
        let start = min(range.location, editStart)
        let end = NSMaxRange(range) > oldEditEnd ? NSMaxRange(range) + delta : newEditEnd
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Document structure is updated in place coordinate-by-coordinate. Line-
    /// local matches are reparsed only on edited lines. Fences and images keep
    /// their previous matches when an edit cannot change their parsing; syntax
    /// edits conservatively rebuild those indexes and let the dirty-range diff
    /// invalidate every dependent region.
    private struct DocumentStructure {
        let string: String
        let length: Int
        let fences: [NSRange]
        let images: [MarkdownImage.Match]
        let secrets: [EnvSecret.Match]
        let colorChips: [ColorChip.Match]

        init(_ string: String) {
            self.string = string
            let ns = string as NSString
            length = ns.length
            fences = Self.fences(in: string)
            images = MarkdownImage.matches(in: string)
            secrets = EnvSecret.matches(in: string)
            colorChips = ColorChip.matches(in: string)
        }

        init(_ string: String, updating previous: DocumentStructure,
             editedRange: NSRange, delta: Int) {
            self.string = string
            let ns = string as NSString
            let previousNS = previous.string as NSString
            length = ns.length

            let oldEdit = NSRange(location: editedRange.location, length: editedRange.length - delta)
            let oldLines = previousNS.newlineDelimitedLines(covering: oldEdit)
            let newLines = ns.newlineDelimitedLines(covering: editedRange)
            let oldContext = previousNS.substring(with: oldLines)
            let newContext = ns.substring(with: newLines)

            let rebuildFences = oldContext.contains("`") || newContext.contains("`")
            if rebuildFences {
                fences = Self.fences(in: string)
            } else {
                fences = previous.fences.map {
                    MarkdownStyler.mappedRange($0, editedRange: editedRange, delta: delta)
                }
            }

            let rebuildImages = rebuildFences
                || Self.hasImageSyntax(oldContext) || Self.hasImageSyntax(newContext)
                || previous.images.contains {
                    NSLocationInRange($0.range.location, oldLines)
                        || NSIntersectionRange($0.range, oldLines).length > 0
                }
            if rebuildImages {
                images = MarkdownImage.matches(in: string)
            } else {
                images = previous.images.map {
                    MarkdownImage.Match(
                        range: MarkdownStyler.mappedRange($0.range, editedRange: editedRange, delta: delta),
                        altText: $0.altText, urlString: $0.urlString, url: $0.url
                    )
                }
            }

            secrets = Self.updatedLineMatches(
                previous.secrets, range: { $0.keyRange },
                replacing: { match, range in
                    EnvSecret.Match(key: match.key, keyRange: range,
                                    valueRange: NSRange(
                                        location: range.location + (match.valueRange.location - match.keyRange.location),
                                        length: match.valueRange.length
                                    ),
                                    value: match.value)
                },
                oldLines: oldLines, delta: delta,
                matches: { EnvSecret.matches(in: string, range: newLines) }
            )
            colorChips = Self.updatedLineMatches(
                previous.colorChips, range: { $0.range },
                replacing: { match, range in
                    ColorChip.Match(range: range, value: match.value, color: match.color)
                },
                oldLines: oldLines, delta: delta,
                matches: { ColorChip.matches(in: string, range: newLines) }
            )
        }

        private static func fences(in string: String) -> [NSRange] {
            let ns = string as NSString
            guard ns.range(of: "```", options: .literal).location != NSNotFound else { return [] }
            var result: [NSRange] = []
            MarkdownStyler.fencedCode.enumerateMatches(
                in: string, range: NSRange(location: 0, length: ns.length)
            ) { match, _, _ in
                if let match { result.append(match.range) }
            }
            return result
        }

        private static func hasImageSyntax(_ string: String) -> Bool {
            string.contains { "![]()`~\\".contains($0) }
        }

        private static func updatedLineMatches<Match>(
            _ previous: [Match], range: (Match) -> NSRange,
            replacing: (Match, NSRange) -> Match,
            oldLines: NSRange, delta: Int,
            matches: () -> [Match]
        ) -> [Match] {
            var result = previous.compactMap { match -> Match? in
                let oldRange = range(match)
                if NSMaxRange(oldRange) <= oldLines.location { return match }
                guard oldRange.location >= NSMaxRange(oldLines) else { return nil }
                return replacing(match, NSRange(location: oldRange.location + delta, length: oldRange.length))
            }
            result.append(contentsOf: matches())
            return result.sorted { range($0).location < range($1).location }
        }
    }

    // MARK: - Styling a region

    /// Styles `region`, which must start at a line start and end at a line end
    /// (after its `\n`, or at the end of the document). Matching runs against
    /// the whole string with transparent bounds, so lookarounds and anchors
    /// see the same context they would in a full pass.
    private func style(_ storage: NSTextStorage, region: NSRange, string: String, structure: DocumentStructure) {
        let ns = string as NSString

        // Clean slate: body font + label color across the region, dropping
        // any background/underline/strikethrough/paragraph spacing.
        storage.setAttributes(
            [.font: bodyFont, .foregroundColor: NSColor.labelColor],
            range: region
        )

        // Code regions are recorded so inline/heading rules don't fire inside
        // them (e.g. a `#` in a fenced block is not a heading).
        var protectedIndexes = IndexSet()
        func isProtected(_ range: NSRange) -> Bool {
            range.length > 0 && protectedIndexes.intersects(integersIn: range.location..<NSMaxRange(range))
        }
        func protect(_ range: NSRange) {
            guard range.length > 0 else { return }
            protectedIndexes.insert(integersIn: range.location..<NSMaxRange(range))
        }
        func eachMatch(_ regex: NSRegularExpression, _ handle: (NSTextCheckingResult) -> Void) {
            regex.enumerateMatches(in: string, options: Self.regionMatchingOptions, range: region) { match, _, _ in
                if let match { handle(match) }
            }
        }

        let codeFont = bodyFont
        let tableRows = Self.tableRows(in: region, of: ns)

        // --- Code (claim ranges first) ---------------------------------------
        for fence in structure.fences {
            let visible = NSIntersectionRange(fence, region)
            guard visible.length > 0 else { continue }
            storage.addAttributes([.font: codeFont, .backgroundColor: Self.codeBackground], range: visible)
            protect(fence)
        }
        eachMatch(Self.inlineCode) { match in
            guard !isProtected(match.range) else { return }
            storage.addAttributes([.font: codeFont, .backgroundColor: Self.codeBackground], range: match.range)
            dim(storage, NSRange(location: match.range.location, length: 1))
            dim(storage, NSRange(location: NSMaxRange(match.range) - 1, length: 1))
            protect(match.range)
        }

        // --- Images ----------------------------------------------------------
        // Keep the raw `![alt](url)` source editable, but reserve an inline
        // preview area below its line. MultiCursorTextView renders the image in
        // that space and supplies the gutter copy affordance.
        var imagesByLine: [Int: (range: NSRange, count: Int)] = [:]
        for image in structure.images where NSLocationInRange(image.range.location, region) {
            guard !isProtected(image.range) else { continue }
            storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: image.range)
            protect(image.range)

            let lineRange = ns.lineRange(for: NSRange(location: image.range.location, length: 0))
            if var entry = imagesByLine[lineRange.location] {
                entry.count += 1
                imagesByLine[lineRange.location] = entry
            } else {
                imagesByLine[lineRange.location] = (lineRange, 1)
            }
        }
        for entry in imagesByLine.values {
            addParagraphSpacing(
                CGFloat(entry.count) * MarkdownImagePresentation.stride,
                to: entry.range,
                in: storage
            )
        }

        // --- Env-style secrets (KEY="value") ---------------------------------
        // Tint the key and give the value a pill background; protect the value
        // so inline markdown (e.g. `*` in a secret) doesn't restyle it. The
        // bullet masking itself is handled by EnvMaskController at layout time.
        for secret in structure.secrets where NSLocationInRange(secret.keyRange.location, region) {
            guard !isProtected(secret.valueRange), !isProtected(secret.keyRange) else { continue }
            storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: secret.keyRange)
            storage.addAttribute(.backgroundColor, value: Self.secretBackground, range: secret.valueRange)
            protect(secret.valueRange)
        }

        // --- Block level ------------------------------------------------------
        eachMatch(Self.heading) { match in
            guard !isProtected(match.range) else { return }
            let level = match.range(at: 1).length
            storage.addAttribute(.font, value: headingFont(level: level), range: match.range)
            // Dim the leading "#"s and the space(s) before the content.
            let contentStart = match.range(at: 2).location
            dim(storage, NSRange(location: match.range.location, length: contentStart - match.range.location))
        }
        eachMatch(Self.blockquote) { match in
            guard !isProtected(match.range) else { return }
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range)
        }
        eachMatch(Self.listMarker) { match in
            guard !isProtected(match.range) else { return }
            let marker = match.range(at: 2)
            if marker.location != NSNotFound {
                storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: marker)
            }
        }
        eachMatch(Self.taskMarker) { match in
            guard !isProtected(match.range) else { return }
            let box = match.range(at: 1)
            if box.location != NSNotFound {
                storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: box)
            }
        }
        // Completed tasks ([x]) get a subtle strikethrough + dimmed text.
        eachMatch(Self.completedTask) { match in
            guard !isProtected(match.range) else { return }
            let content = match.range(at: 1)
            guard content.location != NSNotFound, content.length > 0 else { return }
            storage.addAttributes([
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: NSColor.tertiaryLabelColor,
                .foregroundColor: NSColor.secondaryLabelColor,
            ], range: content)
        }
        eachMatch(Self.horizontalRule) { match in
            guard !isProtected(match.range) else { return }
            storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: match.range)
        }

        // --- Inline spans -----------------------------------------------------
        eachMatch(Self.bold) { match in
            guard !isProtected(match.range) else { return }
            addTrait(.bold, over: match.range, in: storage)
            styleDelimiters(storage, span: match.range, markerLength: match.range(at: 1).length,
                            in: ns, tableRows: tableRows)
        }
        for regex in [Self.italicStar, Self.italicUnderscore] {
            eachMatch(regex) { match in
                guard !isProtected(match.range) else { return }
                addTrait(.italic, over: match.range, in: storage)
                styleDelimiters(storage, span: match.range, markerLength: 1, in: ns, tableRows: tableRows)
            }
        }
        eachMatch(Self.strikethrough) { match in
            guard !isProtected(match.range) else { return }
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: match.range)
            styleDelimiters(storage, span: match.range, markerLength: 2, in: ns, tableRows: tableRows)
        }
        eachMatch(Self.link) { match in
            guard !isProtected(match.range) else { return }
            let label = match.range(at: 1)
            var attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
            let target = ns.substring(with: match.range(at: 2))
            if let url = URL(string: target.hasPrefix("www.") ? "https://\(target)" : target) {
                attrs[.link] = url
            }
            storage.addAttributes(attrs, range: label)
            // Dim the brackets and the (url) tail surrounding the label.
            dim(storage, NSRange(location: match.range.location, length: label.location - match.range.location))
            dimLiteral(storage, NSRange(location: NSMaxRange(label), length: NSMaxRange(match.range) - NSMaxRange(label)))
        }

        // Bare URLs (https://…, www.…) become clickable links.
        eachMatch(Self.bareURL) { match in
            var range = match.range(at: 1)
            guard !isProtected(range) else { return }
            // Trim trailing sentence punctuation that isn't part of the URL.
            while range.length > 0 {
                let last = ns.substring(with: NSRange(location: NSMaxRange(range) - 1, length: 1))
                guard ".,;:!?".contains(last) else { break }
                range.length -= 1
            }
            guard range.length > 0 else { return }
            var urlString = ns.substring(with: range)
            if urlString.hasPrefix("www.") { urlString = "https://\(urlString)" }
            guard let url = URL(string: urlString) else { return }
            storage.addAttributes([
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .link: url,
            ], range: range)
            storage.removeAttribute(.markdownConcealableMarker, range: range)
            protect(range)
        }

        // A line whose code span is a color gets a little breathing room below,
        // so its swatch isn't cramped against the next line.
        for match in structure.colorChips where NSLocationInRange(match.range.location, region) {
            let lineRange = ns.lineRange(for: NSRange(location: match.range.location, length: 0))
            addParagraphSpacing(baseSize, to: lineRange, in: storage)
        }

        // Attribute changes made from the storage delegate are not queued for
        // the storage's lazy fixing, so apply font fallback (e.g. CJK in the
        // monospaced font) here, matching what a top-level pass produces.
        storage.fixAttributes(in: region)
    }

    // MARK: - Attribute helpers

    private static func makeHeadingFonts(baseSize: CGFloat) -> [Int: NSFont] {
        let scales: [Int: CGFloat] = [0: 1.0, 1: 1.8, 2: 1.5, 3: 1.3, 4: 1.15, 5: 1.05]
        return scales.mapValues { scale in
            NSFont.monospacedSystemFont(ofSize: baseSize * scale, weight: .bold)
        }
    }

    private func headingFont(level: Int) -> NSFont {
        headingFonts[level] ?? headingFonts[0]!
    }

    /// Adds a symbolic trait (bold/italic) to the *existing* font at each run,
    /// so e.g. bold inside an H1 keeps the H1 size and just gains weight.
    private func addTrait(_ trait: NSFontDescriptor.SymbolicTraits, over range: NSRange, in storage: NSTextStorage) {
        storage.enumerateAttribute(.font, in: range) { value, subRange, _ in
            let current = (value as? NSFont) ?? bodyFont
            var traits = current.fontDescriptor.symbolicTraits
            traits.insert(trait)
            let descriptor = current.fontDescriptor.withSymbolicTraits(traits)
            if let font = NSFont(descriptor: descriptor, size: current.pointSize) {
                storage.addAttribute(.font, value: font, range: subRange)
            }
        }
    }

    private func dim(_ storage: NSTextStorage, _ range: NSRange) {
        guard range.length > 0 else { return }
        storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: range)
    }

    /// Dims text that must stay readable as typed (a link's `](url)` tail):
    /// emphasis matched inside it keeps its delimiters on screen.
    private func dimLiteral(_ storage: NSTextStorage, _ range: NSRange) {
        guard range.length > 0 else { return }
        dim(storage, range)
        storage.removeAttribute(.markdownConcealableMarker, range: range)
    }

    /// Dims an emphasis span's delimiters and, where hiding them cannot
    /// misrepresent the text, marks them concealable.
    private func styleDelimiters(_ storage: NSTextStorage, span: NSRange, markerLength: Int,
                                 in ns: NSString, tableRows: IndexSet) {
        guard span.length >= markerLength * 2 else { return }
        let opening = NSRange(location: span.location, length: markerLength)
        let closing = NSRange(location: NSMaxRange(span) - markerLength, length: markerLength)
        dim(storage, opening)
        dim(storage, closing)
        guard !tableRows.contains(span.location),
              Self.canConcealDelimiters(of: span, markerLength: markerLength, in: ns) else { return }
        storage.addAttribute(.markdownConcealableMarker, value: true, range: opening)
        storage.addAttribute(.markdownConcealableMarker, value: true, range: closing)
    }

    /// Whether a matched span is unmistakably emphasis. The patterns above are
    /// deliberately loose, which is harmless while a match only dims its
    /// delimiters; hiding them is not. `2**10 = 2**20` would read as `210 =
    /// 220`, `**/build/**` as `/build/`, and `__init__.py` as `init.py`. So a
    /// delimiter must hug its content, stand clear of words and paths on the
    /// outside, and not be the `__` that names identifiers. Everything here is
    /// decided by the span's own line, like the patterns.
    static func canConcealDelimiters(of span: NSRange, markerLength: Int, in ns: NSString) -> Bool {
        let content = NSRange(location: span.location + markerLength, length: span.length - markerLength * 2)
        guard content.length > 0, NSMaxRange(span) <= ns.length else { return false }
        let underscore: unichar = 0x5F
        if markerLength == 2, ns.character(at: span.location) == underscore { return false }

        func isSpaceOrPath(_ unit: unichar) -> Bool {
            unit == 0x2F || Unicode.Scalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        // Half of a surrogate pair is treated as a word: stay visible.
        func isWordOrPath(_ unit: unichar) -> Bool {
            unit == 0x2F || Unicode.Scalar(unit).map(CharacterSet.alphanumerics.contains) ?? true
        }
        if isSpaceOrPath(ns.character(at: content.location))
            || isSpaceOrPath(ns.character(at: NSMaxRange(content) - 1)) { return false }
        if span.location > 0, isWordOrPath(ns.character(at: span.location - 1)) { return false }
        if NSMaxRange(span) < ns.length, isWordOrPath(ns.character(at: NSMaxRange(span))) { return false }
        return true
    }

    /// The characters of every line in `region` that is a table row (its first
    /// non-blank character is `|`). A table's columns are aligned by character
    /// count, so its rows keep every delimiter on screen.
    static func tableRows(in region: NSRange, of ns: NSString) -> IndexSet {
        var rows = IndexSet()
        let end = min(NSMaxRange(region), ns.length)
        var lineStart = min(region.location, end)
        guard ns.range(of: "|", options: .literal,
                       range: NSRange(location: lineStart, length: end - lineStart)).location != NSNotFound else {
            return rows
        }
        while lineStart < end {
            let newline = ns.range(of: "\n", options: .literal,
                                   range: NSRange(location: lineStart, length: end - lineStart))
            let lineEnd = newline.location == NSNotFound ? end : newline.location + 1
            var index = lineStart
            while index < lineEnd, ns.character(at: index) == 0x20 || ns.character(at: index) == 0x09 { index += 1 }
            if index < lineEnd, ns.character(at: index) == 0x7C { rows.insert(integersIn: lineStart..<lineEnd) }
            lineStart = lineEnd
        }
        return rows
    }

    private func addParagraphSpacing(_ amount: CGFloat, to lineRange: NSRange, in storage: NSTextStorage) {
        guard lineRange.length > 0 else { return }
        let existing = storage.attribute(.paragraphStyle, at: lineRange.location, effectiveRange: nil)
            as? NSParagraphStyle
        let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing += amount
        storage.addAttribute(.paragraphStyle, value: style, range: lineRange)
    }

    private static let codeBackground = NSColor.systemGray.withAlphaComponent(0.28)
    private static let secretBackground = NSColor.systemGray.withAlphaComponent(0.22)

    // MARK: - GFM patterns

    /// Transparent, non-anchoring bounds make a regional match behave exactly
    /// like the same match found during a whole-document enumeration.
    static let regionMatchingOptions: NSRegularExpression.MatchingOptions = [
        .withTransparentBounds, .withoutAnchoringBounds,
    ]

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let heading = regex(#"^(#{1,6})[ \t]+(.+)$"#, .anchorsMatchLines)
    private static let blockquote = regex(#"^[ \t]*>[ \t]?.*$"#, .anchorsMatchLines)
    private static let listMarker = regex(#"^([ \t]*)([-*+]|\d+[.)])[ \t]+"#, .anchorsMatchLines)
    private static let taskMarker = regex(#"^[ \t]*[-*+][ \t]+(\[[ xX]\])"#, .anchorsMatchLines)
    private static let completedTask = regex(#"^[ \t]*[-*+][ \t]+\[[xX]\][ \t]*(.*)$"#, .anchorsMatchLines)
    private static let horizontalRule = regex(#"^[ \t]*([-*_])(?:[ \t]*\1){2,}[ \t]*$"#, .anchorsMatchLines)
    private static let fencedCode = regex(#"```[\s\S]*?```"#)
    private static let inlineCode = regex(#"`[^`\n]+`"#)
    private static let bold = regex(#"(\*\*|__)([^\n]+?)\1"#)
    private static let italicStar = regex(#"(?<![*\w])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![*\w])"#)
    private static let italicUnderscore = regex(#"(?<![_\w])_(?!\s)([^_\n]+?)(?<!\s)_(?![_\w])"#)
    private static let strikethrough = regex(#"~~([^\n]+?)~~"#)
    private static let link = regex(#"(?<!!)\[([^\]\n]+)\]\(([^)\n]+)\)"#)
    private static let bareURL = regex(#"(?<![\w@./])((?:https?://|www\.)[^\s<>"')\]]+)"#)
}

extension NSString {
    /// The `\n`-delimited lines touching `range`, including the line that holds
    /// the position just past it (an inserted newline splits that line, and a
    /// deletion joins it). The result starts at a line start and ends after a
    /// `\n` or at the end of the string. Only `\n` counts as a line break,
    /// matching the formatters and the single-line Markdown patterns, which
    /// do not stop at `\r` or Unicode separators.
    func newlineDelimitedLines(covering range: NSRange) -> NSRange {
        let start = min(range.location, length)
        let end = min(NSMaxRange(range), length)
        var lineStart = 0
        if start > 0 {
            let previous = self.range(of: "\n", options: [.backwards, .literal],
                                      range: NSRange(location: 0, length: start))
            if previous.location != NSNotFound { lineStart = previous.location + 1 }
        }
        var lineEnd = length
        if end < length {
            let next = self.range(of: "\n", options: .literal,
                                  range: NSRange(location: end, length: length - end))
            if next.location != NSNotFound { lineEnd = next.location + 1 }
        }
        return NSRange(location: lineStart, length: lineEnd - lineStart)
    }
}

/// Draws concealable emphasis markers as nothing, so `**bold**` reads as bold
/// text while the storage keeps the raw Markdown. Markers on a line a
/// selection touches stay visible: the line being edited shows exactly what
/// is typed, and the caret never sits beside a hidden character.
///
/// The editor's layout-manager delegate (`EnvMaskController`) asks this which
/// characters to hide when it generates glyphs. What is revealed only changes
/// in `refresh()`, which invalidates the glyphs it affects, and edits in
/// between map the revealed ranges into the new text, so a glyph generated as
/// revealed always lies inside `revealedRanges`.
@MainActor
final class MarkdownMarkerConcealer: NSObject {
    weak var textView: NSTextView? {
        didSet {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSTextStorage.didProcessEditingNotification, object: nil)
            guard let storage = textView?.textStorage else { return }
            center.addObserver(self, selector: #selector(storageDidProcessEditing(_:)),
                               name: NSTextStorage.didProcessEditingNotification, object: storage)
        }
    }

    /// Sorted, disjoint ranges in current text coordinates whose markers are
    /// drawn: the lines the selection touched at the last `refresh()`,
    /// stretched over any edit made since.
    private(set) var revealedRanges: [NSRange] = []
    /// Called after a refresh moved text by showing or hiding markers, for
    /// whatever the owner positions from glyph rects.
    var didChangePresentation: (() -> Void)?
    private var isHoldingReveal = false
    private var releaseTask: Task<Void, Never>?

    /// Reveals the lines the selection now touches and conceals the rest.
    func refresh() {
        guard !isHoldingReveal, let textView, let storage = textView.textStorage,
              let layoutManager = textView.layoutManager else { return }
        // The storage's own string: `textView.string` would copy the note.
        let ns: NSString = storage.mutableString
        let lines = Self.lineRanges(touching: textView.selectedRanges.map(\.rangeValue), in: ns)
        guard lines != revealedRanges else { return }
        let changed = Self.indexes(revealedRanges).symmetricDifference(Self.indexes(lines))
        revealedRanges = lines

        // Only lines that hold a marker draw differently.
        var stale = IndexSet()
        for range in changed.rangeView {
            let characters = NSRange(location: range.lowerBound, length: min(range.upperBound, ns.length) - range.lowerBound)
            guard characters.length > 0 else { continue }
            storage.enumerateAttribute(.markdownConcealableMarker, in: characters) { value, run, _ in
                guard value != nil else { return }
                let line = ns.newlineDelimitedLines(covering: run)
                stale.insert(integersIn: line.location..<NSMaxRange(line))
            }
        }
        guard !stale.isEmpty else { return }
        for range in stale.rangeView {
            let characters = NSRange(location: range.lowerBound, length: range.count)
            layoutManager.invalidateGlyphs(forCharacterRange: characters, changeInLength: 0, actualCharacterRange: nil)
            layoutManager.invalidateLayout(forCharacterRange: characters, actualCharacterRange: nil)
        }
        // Overlays the text view places from glyph positions follow.
        textView.needsLayout = true
        textView.needsDisplay = true
        didChangePresentation?()
    }

    /// The marker characters within `range` to draw as nothing, as ranges.
    /// This runs for every glyph run the layout manager generates, nearly all
    /// of which hold no marker: that case is one attribute lookup.
    func concealedRanges(in range: NSRange, of storage: NSTextStorage) -> [NSRange] {
        var concealed: [NSRange] = []
        let end = min(NSMaxRange(range), storage.length)
        var location = range.location
        while location < end {
            var run = NSRange(location: location, length: 0)
            let value = storage.attribute(
                .markdownConcealableMarker, at: location, longestEffectiveRange: &run,
                in: NSRange(location: location, length: end - location)
            )
            if value != nil { concealed.append(contentsOf: hidden(in: run)) }
            location = max(NSMaxRange(run), location + 1)
        }
        return concealed
    }

    /// The parts of a marker run that no revealed range covers.
    private func hidden(in run: NSRange) -> [NSRange] {
        guard revealedRanges.contains(where: { NSIntersectionRange($0, run).length > 0 }) else { return [run] }
        var indexes = IndexSet(integersIn: run.location..<NSMaxRange(run))
        for revealed in revealedRanges where revealed.length > 0 {
            indexes.remove(integersIn: revealed.location..<NSMaxRange(revealed))
        }
        return indexes.rangeView.map { NSRange(location: $0.lowerBound, length: $0.count) }
    }

    // MARK: - Pointer gestures

    /// Keeps the revealed lines as they are for the length of a click
    /// sequence. Revealing the pressed line at once would slide its text
    /// under the pointer: the slightest drag would select the characters that
    /// moved, and the second press of a double-click would land on another
    /// word. Call before the press is tracked, then
    /// `releaseRevealAfterClickSequence()` once the mouse is up.
    func holdReveal() {
        releaseTask?.cancel()
        releaseTask = nil
        isHoldingReveal = true
    }

    /// Reveals once another press can no longer extend the click sequence.
    func releaseRevealAfterClickSequence() {
        guard isHoldingReveal else { return }
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            guard !Task.isCancelled else { return }
            self?.releaseReveal()
        }
    }

    /// Ends a hold now: typing shows the caret's line without waiting.
    func releaseReveal() {
        guard isHoldingReveal else { return }
        releaseTask?.cancel()
        releaseTask = nil
        isHoldingReveal = false
        refresh()
    }

    // MARK: - Coordinates

    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        // An edit ends a hold; the selection change that follows it refreshes.
        releaseTask?.cancel()
        releaseTask = nil
        isHoldingReveal = false
        guard !revealedRanges.isEmpty else { return }
        let editedRange = storage.editedRange
        let delta = storage.changeInLength
        revealedRanges = Self.normalized(revealedRanges.map {
            Self.mappedRange($0, editedRange: editedRange, delta: delta)
        })
    }

    /// `range` after an edit, with `editedRange` in post-edit coordinates as
    /// `NSTextStorage` reports it. A range the edit overlaps or touches grows
    /// over the edited text: typing at the end of a revealed line belongs to
    /// that line.
    nonisolated static func mappedRange(_ range: NSRange, editedRange: NSRange, delta: Int) -> NSRange {
        let editStart = editedRange.location
        let newEditEnd = NSMaxRange(editedRange)
        let oldEditEnd = newEditEnd - delta
        if NSMaxRange(range) < editStart { return range }
        if range.location > oldEditEnd {
            return NSRange(location: range.location + delta, length: range.length)
        }
        let start = min(range.location, editStart)
        let end = max(NSMaxRange(range) + delta, newEditEnd)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// The `\n`-delimited lines holding a caret or any selected character. A
    /// selection that ends just after a line break does not reach the line
    /// below it.
    nonisolated static func lineRanges(touching selections: [NSRange], in ns: NSString) -> [NSRange] {
        normalized(selections.map { selection in
            let start = min(selection.location, ns.length)
            let end = min(NSMaxRange(selection), ns.length)
            return ns.newlineDelimitedLines(covering: NSRange(location: start, length: max(0, end - start - 1)))
        })
    }

    private nonisolated static func normalized(_ ranges: [NSRange]) -> [NSRange] {
        indexes(ranges).rangeView.map { NSRange(location: $0.lowerBound, length: $0.count) }
    }

    private nonisolated static func indexes(_ ranges: [NSRange]) -> IndexSet {
        var indexes = IndexSet()
        for range in ranges where range.length > 0 {
            indexes.insert(integersIn: range.location..<NSMaxRange(range))
        }
        return indexes
    }
}
