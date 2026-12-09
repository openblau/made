import AppKit

final class GutterButton: NSButton {
    var onClick: (() -> Void)?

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
}

@MainActor
private enum GutterSymbolCache {
    private static let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    private static var images: [String: NSImage] = [:]

    static func image(named symbol: String, accessibilityDescription: String) -> NSImage? {
        if let cached = images[symbol] { return cached }
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = true
        images[symbol] = image
        return image
    }
}

extension MultiCursorTextView {
    private func lockRect(for match: EnvSecret.Match, maxLength: Int) -> NSRect? {
        guard let layoutManager, let textContainer, NSMaxRange(match.keyRange) <= maxLength else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: match.keyRange, actualCharacterRange: nil)
        let keyRect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let origin = textContainerOrigin
        // Centered in the left gutter (the area left of the text), on the
        // secret's line.
        let x = max(4, (origin.x - lockSize) / 2)
        let y = keyRect.midY + origin.y - lockSize / 2
        return NSRect(x: x, y: y, width: lockSize, height: lockSize)
    }

    /// Gutter affordances are real buttons (custom drawing in `NSTextView.draw`
    /// doesn't composite reliably): a lock per visible secret line, a copy
    /// button per visible fenced code block, and a URL copy button per rendered
    /// image. Scoped to the visible viewport so long notes never materialize
    /// hundreds of offscreen subviews or force offscreen layout.
    func layoutGutterIcons(visibleChars: NSRange? = nil) {
        // Build the desired button specs first, derive a signature, and bail
        // before touching the subview tree if nothing changed since the last
        // pass. Mutating subviews inside `layout()` on every pass is what trips
        // the window's Update-Constraints budget (see `gutterSignature`).
        struct Spec {
            let symbol: String
            let tint: NSColor
            let frame: NSRect
            let help: String
            let key: String
            let action: () -> Void
        }
        let noteText = storageNSString
        let visible = visibleChars ?? visibleOverlayCharacterRange()
        var specs: [Spec] = []

        if let maskController, !maskController.secrets.isEmpty {
            let secrets = maskController.secrets
            let slice = Self.visibleSliceBounds(in: secrets, visibleRange: visible) { $0.keyRange }
            for idx in slice {
                let secret = secrets[idx]
                guard let rect = lockRect(for: secret, maxLength: noteText.length) else { continue }
                let revealed = maskController.isRevealed(secret.key)
                let key = secret.key
                specs.append(Spec(
                    symbol: revealed ? "lock.open.fill" : "lock.fill",
                    tint: revealed ? .controlAccentColor : .secondaryLabelColor,
                    frame: rect,
                    help: revealed ? "Hide value" : "Reveal value",
                    key: "S|\(key)|\(revealed)"
                ) { [weak self] in
                    self?.maskController?.toggleReveal(key)
                })
            }
        }

        let blocks = fencedBlockRanges()
        if !blocks.isEmpty {
            let slice = Self.visibleSliceBounds(in: blocks, visibleRange: visible) { $0 }
            for blockIndex in slice {
                let blockRange = blocks[blockIndex]
                guard let rect = copyIconRect(for: blockRange, in: noteText) else { continue }
                specs.append(Spec(
                    symbol: "doc.on.doc",
                    tint: .secondaryLabelColor,
                    frame: rect,
                    help: "Copy code block",
                    // Key by stable block index rather than content hash so typing
                    // inside a fenced block does not destroy and recreate its button.
                    key: "C|\(blockIndex)"
                ) { [weak self] in
                    guard let self,
                          let content = self.fencedBlockContent(atBlockIndex: blockIndex) else { return }
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(content, forType: .string)
                    self.onCopySecret?()
                })
            }
        }

        // Skip markdown image lookup completely when no image has decoded yet.
        if !renderedImageURLs.isEmpty {
            let images = markdownImages()
            if !images.isEmpty {
                let slice = Self.visibleSliceBounds(in: images, visibleRange: visible) { $0.range }
                var imageIndicesByLine: [Int: Int] = [:]
                for idx in slice {
                    let image = images[idx]
                    guard renderedImageURLs.contains(image.urlString),
                          NSMaxRange(image.range) <= noteText.length else { continue }
                    let lineRange = noteText.lineRange(for: NSRange(location: image.range.location, length: 0))
                    let imageIndex = imageIndicesByLine[lineRange.location, default: 0]
                    imageIndicesByLine[lineRange.location] = imageIndex + 1
                    guard let rect = imageCopyIconRect(for: lineRange, indexOnLine: imageIndex) else { continue }
                    let urlString = image.urlString
                    specs.append(Spec(
                        symbol: "link",
                        tint: .secondaryLabelColor,
                        frame: rect,
                        help: "Copy image URL",
                        key: "I|\(idx)|\(urlString)"
                    ) { [weak self] in
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(urlString, forType: .string)
                        self?.onCopySecret?()
                    })
                }
            }
        }

        let signature = specs.map { "\($0.key)@\(NSStringFromRect($0.frame))" }
            .joined(separator: ";")
        guard signature != gutterSignature else { return }
        gutterSignature = signature

        // A key fixes the symbol, tint, and help text, so a button with the
        // same key only needs its frame and action refreshed.
        var occurrences: [String: Int] = [:]
        var installed: [String: GutterButton] = [:]
        for spec in specs {
            let occurrence = occurrences[spec.key, default: 0]
            occurrences[spec.key] = occurrence + 1
            let id = "\(spec.key)#\(occurrence)"
            let button: GutterButton
            if let existing = gutterButtons.removeValue(forKey: id) {
                button = existing
                if button.frame != spec.frame { button.frame = spec.frame }
            } else {
                button = makeGutterButton(symbol: spec.symbol, tint: spec.tint,
                                          frame: spec.frame, help: spec.help)
                addSubview(button)
            }
            button.onClick = spec.action
            installed[id] = button
        }
        gutterButtons.values.forEach { $0.removeFromSuperview() }
        gutterButtons = installed
    }

    private func makeGutterButton(symbol: String, tint: NSColor, frame: NSRect,
                                  help: String) -> GutterButton {
        let button = GutterButton(frame: frame)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = help
        button.contentTintColor = tint
        button.image = GutterSymbolCache.image(named: symbol, accessibilityDescription: help)
        return button
    }

    /// Reads fenced-code block ranges directly from `MarkdownStyler`'s
    /// incrementally maintained structure index, falling back to a literal scan
    /// only when no styler is attached.
    func fencedBlockRanges() -> [NSRange] {
        if let stylerRanges = activeMarkdownStyler?.fencedCodeRanges {
            return stylerRanges
        }
        if let cachedFencedBlockRanges { return cachedFencedBlockRanges }
        let ns = storageNSString
        let total = ns.length
        guard total >= 6 else {
            cachedFencedBlockRanges = []
            return []
        }
        var result: [NSRange] = []
        var cursor = 0
        while cursor <= total - 6 {
            let open = ns.range(
                of: "```", options: .literal,
                range: NSRange(location: cursor, length: total - cursor)
            )
            guard open.location != NSNotFound else { break }
            let bodyStart = open.location + 3
            guard bodyStart <= total - 3 else { break }
            let close = ns.range(
                of: "```", options: .literal,
                range: NSRange(location: bodyStart, length: total - bodyStart)
            )
            guard close.location != NSNotFound else { break }
            let end = close.location + 3
            result.append(NSRange(location: open.location, length: end - open.location))
            cursor = end
        }
        cachedFencedBlockRanges = result
        return result
    }

    /// Extracts and strips the inner code of a fenced block lazily on copy click.
    private func fencedBlockContent(atBlockIndex index: Int) -> String? {
        let ranges = fencedBlockRanges()
        guard ranges.indices.contains(index) else { return nil }
        let range = ranges[index]
        let ns = storageNSString
        guard NSMaxRange(range) <= ns.length else { return nil }
        var content = ns.substring(with: range)
        // Drop the opening ```lang line.
        if let firstNewline = content.firstIndex(of: "\n") {
            content = String(content[content.index(after: firstNewline)...])
        } else {
            content = ""
        }
        // Drop the closing fence (and the newline before it).
        if let close = content.range(of: "```", options: .backwards) {
            content = String(content[..<close.lowerBound])
        }
        if content.hasSuffix("\n") { content.removeLast() }
        return content
    }

    private func copyIconRect(for blockRange: NSRange, in noteText: NSString) -> NSRect? {
        guard let layoutManager, let textContainer, blockRange.location <= noteText.length else { return nil }
        let firstLine = noteText.lineRange(for: NSRange(location: blockRange.location, length: 0))
        let glyphs = layoutManager.glyphRange(forCharacterRange: firstLine, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let origin = textContainerOrigin
        let x = max(4, (origin.x - lockSize) / 2)
        return NSRect(x: x, y: rect.midY + origin.y - lockSize / 2, width: lockSize, height: lockSize)
    }

    private func imageCopyIconRect(for lineRange: NSRange, indexOnLine: Int) -> NSRect? {
        guard let layoutManager, let textContainer else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let origin = textContainerOrigin
        let x = max(4, (origin.x - lockSize) / 2)
        let y = rect.maxY + origin.y + MarkdownImagePresentation.gap + 4
            + CGFloat(indexOnLine) * MarkdownImagePresentation.stride
        return NSRect(x: x, y: y, width: lockSize, height: lockSize)
    }
}
