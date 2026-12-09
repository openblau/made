import AppKit
import ImageIO
import Observation

/// SwiftData's transient fields do not publish changes. Keep favicon updates
/// in an observable runtime object so an already collapsed tab can refresh.
@Observable
final class BrowserFaviconMetadata {
    var pageURL: String?
    var urls: [String] = []
}

/// Runtime-only state for one `BrowserState`, observed by native controllers. See
/// `BrowserState.runtime`.
@Observable
final class BrowserRuntimeState {
    var pendingURL: URL? = nil
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var title: String = ""
    var estimatedProgress: Double = 0
    var showDevTools: Bool = false
    var needsInspectorToggle: Bool = false
    /// Browser Annotate mode — runtime only, off after relaunch.
    var annotateMode: Bool = false
    var annotateToggleRequestID: Int = 0
    /// Set by ⌘L and consumed when this browser's address field is mounted.
    var needsAddressFocus: Bool = false
    /// Native navigation callbacks must not replace a newer address-field draft.
    var isAddressEditing: Bool = false
    var pendingAddressSubmission: String? = nil
    /// Recreates the WKWebView after its persistent website data is cleared.
    var websiteDataResetRequestID: Int = 0
    /// Recreates an unavailable Chromium surface without changing its engine.
    var runtimeRetryRequestID: Int = 0
    /// Chromium-only page command state. Counters make every action edge-triggered.
    var findQuery: String = ""
    var findForward: Bool = true
    var findMatchCase: Bool = false
    var findRequestID: Int = 0
    var stopFindingRequestID: Int = 0
    var findMatchCount: Int = 0
    var activeFindMatchOrdinal: Int = 0
    /// The in-pane find bar: its draft query survives Done so ⌘G can repeat
    /// it, and each focus request is an edge.
    var isFindBarVisible: Bool = false
    var findBarText: String = ""
    var findFieldFocusRequestID: Int = 0
    /// The page dialog awaiting an answer, presented as a window sheet.
    var javaScriptDialog: BrowserJavaScriptDialog? = nil
    var printRequestID: Int = 0
    var savePageRequestID: Int = 0
    var downloadStatusText: String = ""
    var downloadProgress: Double? = nil
    /// Set while the engine shows nothing useful (a load that never
    /// committed, a dead web process, a blank document). The pane covers that
    /// blank surface with its local-server list.
    var emptyPage: BrowserEmptyPage? = nil
}

/// Why a browser pane's page is empty, for the server list shown over it.
struct BrowserEmptyPage: Equatable {
    /// The address that failed, which Try Again reloads; nil for a blank page.
    var failedURL: URL?
    /// The engine's description of the failure; nil for a blank page.
    var reason: String?
}

@MainActor
final class BrowserFaviconView: NSImageView {
    private static let globeImage = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    private static let imageCache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    let state: BrowserState
    private let observation = BrowserNativeObservation()
    private var task: Task<Void, Never>?
    private var requestedURLs: [URL] = []
    private var generation = 0

    init(state: BrowserState) {
        self.state = state
        super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityElement(false)
        image = Self.globeImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            observation.stop()
            task?.cancel()
            task = nil
            generation += 1
        } else {
            observation.start { [weak self] in self?.refresh() }
        }
    }

    private func refresh() {
        let urls = BrowserFaviconURLCandidates.urls(pageURL: state.faviconPageURL, advertisedURLs: state.faviconURLs)
        guard urls != requestedURLs else { return }
        requestedURLs = urls
        generation += 1
        let generation = generation
        task?.cancel()
        for url in urls {
            if let cached = Self.imageCache.object(forKey: url as NSURL) {
                image = cached
                return
            }
        }
        image = Self.globeImage
        guard !urls.isEmpty else { return }
        task = Task { @MainActor [weak self] in
            for url in urls {
                guard !Task.isCancelled else { return }
                let cgImage = await BrowserFaviconCache.shared.image(for: url)
                guard !Task.isCancelled, self?.generation == generation else { return }
                if let cgImage {
                    let rendered = NSImage(cgImage: cgImage, size: NSSize(width: 16, height: 16))
                    Self.imageCache.setObject(rendered, forKey: url as NSURL)
                    self?.image = rendered
                    return
                }
            }
        }
    }

    isolated deinit {
        observation.stop()
        task?.cancel()
    }
}

enum BrowserFaviconURLCandidates {
    static func urls(pageURL: String?, advertisedURLs: [String]) -> [URL] {
        guard let pageURL, let page = URL(string: pageURL),
              var origin = httpComponents(for: page) else { return [] }

        var candidates: [URL] = []
        for advertised in advertisedURLs {
            guard !advertised.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let resolved = URL(string: advertised, relativeTo: page)?.absoluteURL,
                  let components = httpComponents(for: resolved),
                  let url = components.url, !candidates.contains(url) else { continue }
            candidates.append(url)
            // A page can advertise many sizes; avoid an unbounded retry list.
            if candidates.count == 4 { break }
        }

        origin.path = "/favicon.ico"
        origin.query = nil
        if let fallback = origin.url, !candidates.contains(fallback) {
            candidates.append(fallback)
        }
        return candidates
    }

    private static func httpComponents(for url: URL) -> URLComponents? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty else { return nil }
        components.scheme = scheme
        components.user = nil
        components.password = nil
        components.fragment = nil
        return components
    }
}

/// Shares requests between the collapsed pane and workspace strip. Leaving one
/// view must not cancel a download another visible view still needs.
private actor BrowserFaviconCache {
    static let shared = BrowserFaviconCache()

    private struct Entry {
        let image: CGImage?
        let expires: Date
    }

    private struct Flight {
        let id: UUID
        let task: Task<CGImage?, Never>
        var waiters: Set<UUID>
    }

    private var entries: [URL: Entry] = [:]
    private var flights: [URL: Flight] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    func image(for url: URL) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let entry = entries[url], entry.expires > Date() { return entry.image }

        let waiter = UUID()
        let flight: Flight
        if var existing = flights[url] {
            existing.waiters.insert(waiter)
            flights[url] = existing
            flight = existing
        } else {
            let session = session
            flight = Flight(
                id: UUID(),
                task: Task {
                    guard let data = await Self.download(url, session: session) else { return nil }
                    return Self.decodeThumbnail(data)
                },
                waiters: [waiter]
            )
            flights[url] = flight
        }

        return await withTaskCancellationHandler {
            let image = await flight.task.value
            complete(url: url, flight: flight, image: image)
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { await self.cancel(url: url, flightID: flight.id, waiter: waiter) }
        }
    }

    private func cancel(url: URL, flightID: UUID, waiter: UUID) {
        guard var flight = flights[url], flight.id == flightID else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty {
            flights.removeValue(forKey: url)
            flight.task.cancel()
        } else {
            flights[url] = flight
        }
    }

    private func complete(url: URL, flight: Flight, image: CGImage?) {
        guard flights[url]?.id == flight.id else { return }
        flights.removeValue(forKey: url)
        if entries.count >= 128,
           let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[url] = Entry(image: image, expires: Date().addingTimeInterval(image == nil ? 60 : 300))
    }

    private nonisolated static func decodeThumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 32,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private nonisolated static func download(_ url: URL, session: URLSession) async -> Data? {
        let maximumBytes = 512 * 1024
        let delegate = BoundedFaviconDownloadDelegate(maximumBytes: maximumBytes)
        let dataTask = session.dataTask(with: URLRequest(url: url))
        dataTask.delegate = delegate
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            dataTask.cancel()
        }
    }
}

private final class BoundedFaviconDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var buffer = Data()
    private var exceeded = false
    private var continuation: CheckedContinuation<Data?, Never>?

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data?, Never>) {
        lock.withLock { self.continuation = continuation }
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.expectedContentLength <= Int64(maximumBytes) else {
            lock.withLock { exceeded = true }
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0 {
            let expected = min(Int(http.expectedContentLength), maximumBytes)
            lock.withLock { buffer.reserveCapacity(expected) }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel: Bool = lock.withLock {
            guard !exceeded else { return true }
            if buffer.count + data.count > maximumBytes {
                exceeded = true
                buffer.removeAll(keepingCapacity: false)
                return true
            }
            buffer.append(data)
            return false
        }
        if shouldCancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (cont, result): (CheckedContinuation<Data?, Never>?, Data?) = lock.withLock {
            let c = continuation
            continuation = nil
            guard error == nil, !exceeded, !buffer.isEmpty else { return (c, nil) }
            return (c, buffer)
        }
        cont?.resume(returning: result)
    }
}
