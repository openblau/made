import AppKit
import ImageIO

/// Shared geometry between Markdown styling (which reserves the space) and the
/// text-view overlays (which draw the decoded image inside that space).
enum MarkdownImagePresentation {
    static let previewHeight: CGFloat = 220
    static let gap: CGFloat = 8
    static let stride = previewHeight + gap
}

/// Streams and downsamples image data away from the main actor. The byte cap
/// applies while reading, not after allocation, and preview-sized decoding
/// avoids expanding a large source image at full resolution.
private enum MarkdownImagePayload: @unchecked Sendable {
    case raster(CGImage)
    case svg(Data)
}

private actor MarkdownImageLoader {
    static let shared = MarkdownImageLoader()

    private let maximumDownloadBytes = 25 * 1_024 * 1_024
    private let streamChunkBytes = 64 * 1_024
    private let maximumPreviewPixels = 1_440
    private let maximumSVGBytes = 5 * 1_024 * 1_024

    func image(from url: URL) async throws -> MarkdownImagePayload {
        let data = url.isFileURL
            ? try boundedFileData(from: url)
            : try await boundedRemoteData(from: url)
        try Task.checkCancellation()

        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPreviewPixels,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return .raster(image)
            }
        }

        // AppKit supports SVG even though ImageIO doesn't expose it as a
        // raster source. Keep this fallback narrower than the general byte cap
        // because parsing vector markup happens when NSImage is constructed.
        guard data.count <= maximumSVGBytes, Self.looksLikeSVG(data) else {
            throw URLError(.cannotDecodeContentData)
        }
        return .svg(data)
    }

    private nonisolated static func looksLikeSVG(_ data: Data) -> Bool {
        let prefix = data.prefix(64 * 1_024)
        guard let text = String(data: prefix, encoding: .utf8)?.lowercased() else { return false }
        return text.contains("<svg")
    }

    private func boundedRemoteData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .returnCacheDataElseLoad
        let maxBytes = maximumDownloadBytes
        let delegate = BoundedDownloadDelegate(maximumBytes: maxBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private func boundedFileData(from url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size > maximumDownloadBytes {
            throw URLError(.dataLengthExceedsMaximum)
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        if let size = values.fileSize { data.reserveCapacity(size) }
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: streamChunkBytes) ?? Data()
            guard data.count + chunk.count <= maximumDownloadBytes else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
    }
}

/// Streams remote image responses chunk-by-chunk via `URLSessionDataDelegate`,
/// enforcing the byte ceiling before buffering each chunk instead of awaiting
/// one byte at a time.
private final class BoundedDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maximumBytes: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var finished = false
    private var cancelled = false

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
        super.init()
    }

    func start(request: URLRequest, continuation: CheckedContinuation<Data, any Error>) {
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled {
                finished = true
                return true
            }
            self.continuation = continuation
            let dataTask = URLSession.shared.dataTask(with: request)
            dataTask.delegate = self
            self.task = dataTask
            return false
        }
        if shouldCancel {
            continuation.resume(throwing: CancellationError())
            return
        }
        lock.withLock { task }?.resume()
    }

    func cancel() {
        let (activeTask, activeContinuation) = lock.withLock { () -> (URLSessionDataTask?, CheckedContinuation<Data, any Error>?) in
            cancelled = true
            let t = task
            task = nil
            if finished { return (t, nil) }
            finished = true
            let c = continuation
            continuation = nil
            buffer.removeAll(keepingCapacity: false)
            return (t, c)
        }
        activeTask?.cancel()
        activeContinuation?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<Data, any Error>) {
        let activeContinuation = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
            guard !finished else { return nil }
            finished = true
            task = nil
            let c = continuation
            continuation = nil
            return c
        }
        activeContinuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        if response.expectedContentLength > Int64(maximumBytes) {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        if response.expectedContentLength > 0 {
            let reserve = min(Int(response.expectedContentLength), maximumBytes)
            lock.withLock {
                if !finished { buffer.reserveCapacity(reserve) }
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = lock.withLock { () -> Bool in
            guard !finished else { return false }
            if buffer.count + data.count > maximumBytes {
                buffer.removeAll(keepingCapacity: false)
                return true
            }
            buffer.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            let isCancel = (error as? URLError)?.code == .cancelled
            finish(with: .failure(isCancel ? CancellationError() : error))
            return
        }
        let payload = lock.withLock { () -> Data in
            let data = buffer
            buffer.removeAll(keepingCapacity: false)
            return data
        }
        finish(with: .success(payload))
    }
}

/// Async image preview used by the live Markdown editor. Loading and failure
/// states stay visible in the reserved area; only a successful decode calls
/// `onRender`, which enables the matching gutter copy button.
final class MarkdownImagePreviewView: NSView {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1_024 * 1_024
        return cache
    }()

    private let imageView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private var loadTask: Task<Void, Never>?
    private let sourceURL: URL
    private let sourceURLString: String
    private let onRender: (String) -> Void

    init(frame: NSRect, match: MarkdownImage.Match, onRender: @escaping (String) -> Void) {
        sourceURL = match.url
        sourceURLString = match.urlString
        self.onRender = onRender
        super.init(frame: frame)

        // A quiet surface-color shift frames the preview instead of a border
        // (LAY-2), on the shared card radius with continuous corners.
        wantsLayer = true
        layer?.cornerRadius = LiquidGlassMetrics.Radius.card
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        applySurfaceColor()

        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.setAccessibilityLabel(match.altText.isEmpty ? "Markdown image" : match.altText)
        addSubview(imageView)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        addSubview(spinner)

        statusLabel.stringValue = match.altText.isEmpty ? "Loading image…" : "Loading \(match.altText)…"
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        addSubview(statusLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Layer colors are resolved `CGColor` snapshots, so re-resolve the
    /// dynamic fill whenever light/dark mode changes (COL-2).
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurfaceColor()
    }

    private func applySurfaceColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.08).cgColor
        }
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds.insetBy(
            dx: LiquidGlassMetrics.Spacing.xSmall,
            dy: LiquidGlassMetrics.Spacing.xSmall
        )
        spinner.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 18, width: 16, height: 16)
        statusLabel.frame = NSRect(x: 12, y: bounds.midY + 4, width: max(0, bounds.width - 24), height: 18)
    }

    func update(frame: NSRect, altText: String) {
        if self.frame != frame { self.frame = frame }
        imageView.setAccessibilityLabel(altText.isEmpty ? "Markdown image" : altText)
        if !spinner.isHidden {
            statusLabel.stringValue = altText.isEmpty ? "Loading image…" : "Loading \(altText)…"
        }
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { cancelLoading() }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelLoading() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startLoading() }
    }

    private func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
    }

    func startLoading() {
        guard loadTask == nil, imageView.image == nil else { return }
        loadImage()
    }

    private func loadImage() {
        if let cached = Self.cache.object(forKey: sourceURL as NSURL) {
            show(cached)
            return
        }

        let url = sourceURL
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let decoded = try await MarkdownImageLoader.shared.image(from: url)
                try Task.checkCancellation()
                let image: NSImage
                let cacheCost: Int
                switch decoded {
                case .raster(let cgImage):
                    image = NSImage(cgImage: cgImage, size: .zero)
                    cacheCost = max(1, cgImage.bytesPerRow * cgImage.height)
                case .svg(let data):
                    guard let svgImage = NSImage(data: data) else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    image = svgImage
                    cacheCost = max(1, data.count)
                }
                Self.cache.setObject(image, forKey: url as NSURL, cost: cacheCost)
                show(image)
            } catch is CancellationError {
                return
            } catch {
                showFailure()
            }
        }
    }

    private func show(_ image: NSImage) {
        guard !Task.isCancelled else { return }
        imageView.image = image
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        statusLabel.isHidden = true
        onRender(sourceURLString)
    }

    private func showFailure() {
        guard !Task.isCancelled else { return }
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        imageView.image = NSImage(
            systemSymbolName: "photo.badge.exclamationmark",
            accessibilityDescription: "Image failed to load"
        )
        imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        statusLabel.stringValue = "Couldn’t load image"
    }
}

extension MultiCursorTextView {
    /// Places a fixed-height, aspect-fit preview below every visible Markdown
    /// image line. `MarkdownStyler` reserves the matching paragraph space, so
    /// these subviews never cover editable source or surrounding text, and
    /// offscreen images stay unloaded until scrolled near the viewport.
    func layoutMarkdownImages(visibleChars: NSRange? = nil) {
        guard let layoutManager, let textContainer else { return }
        let ns = storageNSString
        let matches = markdownImages()
        if !renderedImageURLs.isEmpty {
            renderedImageURLs.formIntersection(Set(matches.map(\.urlString)))
        }
        guard !matches.isEmpty else {
            if !imagePreviews.isEmpty {
                imagePreviews.values.forEach { $0.removeFromSuperview() }
                imagePreviews.removeAll()
                imagePreviewSignature = ""
            }
            return
        }

        let visible = visibleChars ?? visibleOverlayCharacterRange()
        let slice = Self.visibleSliceBounds(in: matches, visibleRange: visible) { $0.range }
        let origin = textContainerOrigin
        let padding = textContainer.lineFragmentPadding
        let availableWidth = max(80, textContainer.containerSize.width - padding * 2)
        let previewWidth = min(720, availableWidth)
        var indicesByLine: [Int: Int] = [:]
        var occurrencesByURL: [String: Int] = [:]
        if slice.lowerBound > 0 {
            for idx in 0..<slice.lowerBound {
                occurrencesByURL[matches[idx].urlString, default: 0] += 1
            }
        }

        struct Spec {
            let key: String
            let match: MarkdownImage.Match
            let frame: NSRect
        }
        var specs: [Spec] = []
        specs.reserveCapacity(slice.count)
        for idx in slice {
            let match = matches[idx]
            guard NSMaxRange(match.range) <= ns.length else { continue }
            let lineRange = ns.lineRange(for: NSRange(location: match.range.location, length: 0))
            let lineIndex = indicesByLine[lineRange.location, default: 0]
            indicesByLine[lineRange.location] = lineIndex + 1

            let glyphs = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            let lineRect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            let frame = NSRect(
                x: origin.x + padding,
                y: lineRect.maxY + origin.y + MarkdownImagePresentation.gap
                    + CGFloat(lineIndex) * MarkdownImagePresentation.stride,
                width: previewWidth,
                height: MarkdownImagePresentation.previewHeight
            )
            let occurrence = occurrencesByURL[match.urlString, default: 0]
            occurrencesByURL[match.urlString] = occurrence + 1
            specs.append(Spec(
                key: "\(match.urlString)|\(occurrence)",
                match: match,
                frame: frame
            ))
        }

        let signature = specs.map {
            "\($0.key)|\($0.match.altText)@\(NSStringFromRect($0.frame))"
        }.joined(separator: ";")
        guard signature != imagePreviewSignature else { return }
        imagePreviewSignature = signature

        let liveKeys = Set(specs.map(\.key))
        for key in Array(imagePreviews.keys) where !liveKeys.contains(key) {
            imagePreviews.removeValue(forKey: key)?.removeFromSuperview()
        }
        for spec in specs {
            if let preview = imagePreviews[spec.key] {
                preview.update(frame: spec.frame, altText: spec.match.altText)
                continue
            }
            let preview = MarkdownImagePreviewView(
                frame: spec.frame,
                match: spec.match
            ) { [weak self] renderedURL in
                guard let self,
                      self.imagePreviews[spec.key] != nil,
                      self.markdownImages().contains(where: { $0.urlString == renderedURL }) else { return }
                self.renderedImageURLs.insert(renderedURL)
                self.needsLayout = true
            }
            addSubview(preview)
            imagePreviews[spec.key] = preview
            preview.startLoading()
        }
    }

    func markdownImages() -> [MarkdownImage.Match] {
        if let stylerMatches = activeMarkdownStyler?.imageMatches {
            return stylerMatches
        }
        if let cachedMarkdownImageMatches { return cachedMarkdownImageMatches }
        let matches = MarkdownImage.matches(in: string)
        cachedMarkdownImageMatches = matches
        return matches
    }
}
