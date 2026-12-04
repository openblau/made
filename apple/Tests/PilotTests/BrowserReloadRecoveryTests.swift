import AppKit
import Network
import Testing
import WebKit
@testable import Pilot

@Suite("Browser reload recovery")
@MainActor
struct BrowserReloadRecoveryTests {
    /// Nothing listens on the discard port, so the load fails provisionally.
    private let refused = "http://127.0.0.1:9/"

    private func wait(_ timeout: TimeInterval = 10, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test("Reload after a failed first load retries the address instead of sticking in Loading")
    func reloadAfterFailedFirstLoadRetries() async throws {
        let state = BrowserState(engine: .webKit)
        state.urlText = refused
        let controller = WebViewRepresentable(state: state, onSelect: {}, targetTerminalPaneID: { nil })
        let webView = try #require(controller.view as? WKWebView)
        defer { controller.close() }
        #expect(await wait { webView.isLoading })
        #expect(await wait { !webView.isLoading && !state.isLoading })
        #expect(webView.url == nil, "a refused first load leaves WebKit with nothing to reload")
        #expect(state.emptyPage?.failedURL?.absoluteString == refused, "the blank pane gets the server list")
        #expect(state.emptyPage?.reason?.isEmpty == false)

        state.perform(.reload)
        controller.synchronize()
        #expect(await wait(2) { webView.isLoading }, "Reload must start a new load of the address")
        #expect(await wait { !webView.isLoading && !state.isLoading }, "and must not leave the toolbar on Stop")
    }

    @Test("A web view opened with no address reports an empty page")
    func blankWebViewReportsEmptyPage() throws {
        let state = BrowserState(engine: .webKit)
        let controller = WebViewRepresentable(state: state, onSelect: {}, targetTerminalPaneID: { nil })
        _ = controller.view
        defer { controller.close() }
        #expect(state.emptyPage == BrowserEmptyPage())
        #expect(WebViewRepresentable.Coordinator.isBlank(URL(string: "about:blank")))
        #expect(!WebViewRepresentable.Coordinator.isBlank(URL(string: "http://localhost:3000")))
    }

    @Test("Reload refetches a dev server's cached scripts instead of showing stale code")
    func reloadBypassesCachedSubresources() async throws {
        let server = try CachingAssetServer()
        defer { server.stop() }
        let state = BrowserState(engine: .webKit)
        state.urlText = server.pageURL.absoluteString
        let controller = WebViewRepresentable(state: state, onSelect: {}, targetTerminalPaneID: { nil })
        let webView = try #require(controller.view as? WKWebView)
        defer { controller.close() }
        #expect(await wait { server.requests(for: "/app.js") == 1 && !state.isLoading })

        state.perform(.reload)
        controller.synchronize()
        #expect(await wait { server.requests(for: "/app.js") == 2 },
                "an immutable script must still be refetched on reload")
        #expect(await wait { !webView.isLoading && !state.isLoading })
    }
}

/// Serves a page whose script carries Vite-style immutable caching, and
/// counts requests per path.
private final class CachingAssetServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.blau.tests.caching-asset-server")
    private let listener: NWListener
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2)
    }

    var pageURL: URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/")! }

    func requests(for path: String) -> Int { lock.withLock { counts[path, default: 0] } }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let head = String(data: data, encoding: .utf8)?
                .components(separatedBy: "\r\n").first else { connection.cancel(); return }
            let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let count = self.lock.withLock { () -> Int in
                self.counts[path, default: 0] += 1
                return self.counts[path, default: 0]
            }
            let (type, cache, body) = path == "/app.js"
                ? ("text/javascript", "max-age=31536000, immutable", "window.build = \(count);")
                : ("text/html", "no-cache", "<html><body><script src=\"/app.js\"></script></body></html>")
            let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nCache-Control: \(cache)\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
