import AppKit

/// The official agy login process creates the authorization request and
/// exchanges the code on the Mini. Pilot presents that request on this Mac.
@MainActor
enum DroneGoogleSignIn {
    enum Failure: LocalizedError {
        case offline, unavailable, invalidRequest, incomplete, expired, cancelled
        var errorDescription: String? {
            switch self {
            case .offline: "Reconnect the paired Mini and try signing in again."
            case .unavailable: "The agent CLI could not be prepared on the Mini."
            case .invalidRequest: "Antigravity returned an unrecognized Google sign-in request."
            case .incomplete: "Google sign-in did not complete on the Mini. Start sign-in again to get a new code."
            case .expired: "Google sign-in expired. Start sign-in again."
            case .cancelled: "Google sign-in was cancelled."
            }
        }
    }

    private static var pending: [UUID: Task<Void, any Error>] = [:]

    static func authorize(id: UUID, store: DroneStore = .shared) async throws {
        guard case .connected(let peer) = store.states[id], let record = store.records.first(where: { $0.id == id }),
              record.verifiedIdentityFingerprint == peer.identityFingerprint else { throw Failure.offline }
        if let task = pending[id] { return try await task.value }
        let fingerprint = peer.identityFingerprint
        let endpoint: DronePipe.Endpoint = {
            await MainActor.run {
                guard case .connected(let live) = store.states[id], live.identityFingerprint == fingerprint else { return nil }
                return store.pipeClient(for: id)
            }
        }
        let task = Task {
            let shell = DroneShell(endpoint: endpoint)
            let setup = try await shell.text(AgentChatDroneRun.Script.inLoginEnvironment(DroneSubscription.setup(.agy)), timeout: .seconds(600))
            if setup == "ready" { return }
            guard setup == "signed-out" else { throw Failure.unavailable }
            let alert = NSAlert()
            alert.messageText = "Sign in to Antigravity on " + record.name + "?"
            alert.informativeText = "Open Google on this Mac to authorize the Mini for remote agent jobs."
            alert.addButton(withTitle: "Sign In")
            alert.addButton(withTitle: "Cancel")
            guard try await present(alert) == .alertFirstButtonReturn else { throw Failure.cancelled }
            try await exchange(endpoint: endpoint) { url in
                guard NSWorkspace.shared.open(url) else { throw Failure.invalidRequest }
                let alert = NSAlert()
                alert.messageText = "Finish Google sign-in on " + record.name
                alert.informativeText = "After approving Antigravity in your browser, paste the authorization code or callback URL here."
                let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 350, height: 26))
                field.placeholderString = "Authorization code or callback URL"
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle: "Finish Sign-In")
                alert.addButton(withTitle: "Cancel")
                guard try await present(alert) == .alertFirstButtonReturn else { throw Failure.cancelled }
                defer { field.stringValue = "" }
                return try authorizationCode(field.stringValue, request: url)
            }
        }
        pending[id] = task
        defer { pending[id] = nil }
        try await task.value
    }

    private static func present(_ alert: NSAlert) async throws -> NSApplication.ModalResponse {
        // A sheet cannot be presented on top of an existing sheet. Give
        // simultaneous sign-ins their own document-modal parent when needed.
        let ownWindow: NSWindow?
        let window: NSWindow
        if let existing = NSApp.keyWindow ?? NSApp.mainWindow, existing.attachedSheet == nil, existing.sheetParent == nil {
            ownWindow = nil
            window = existing
        } else {
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                                styleMask: [.titled], backing: .buffered, defer: false)
            host.title = "Drone Sign-In"
            host.isReleasedWhenClosed = false
            host.center()
            host.makeKeyAndOrderFront(nil)
            ownWindow = host
            window = host
        }
        let expiry = Task {
            try await Task.sleep(for: .seconds(300))
            window.endSheet(alert.window, returnCode: .abort)
        }
        defer { expiry.cancel(); ownWindow?.close() }
        let answer = await withTaskCancellationHandler { await alert.beginSheetModal(for: window) } onCancel: {
            Task { @MainActor in window.endSheet(alert.window, returnCode: .cancel) }
        }
        if answer == .abort { throw Failure.expired }
        return answer
    }

    static let loginCommand = #"""
    export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    unset GEMINI_API_KEY GOOGLE_API_KEY AGY_ADC_AUTH
    if agy login --no-browser 2>&1 && agy login --status >/dev/null 2>&1; then
      printf '\nPILOT_AGY_SIGNED_IN\n'
    fi
    """#

    static func exchange(endpoint: @escaping DronePipe.Endpoint, command: String = loginCommand,
                         code: @escaping @MainActor @Sendable (URL) async throws -> String) async throws {
        let pipe = try await DronePipe.open(command, endpoint: endpoint)
        try await pipe.finish(within: .seconds(360)) {
            var output = Data()
            var submitted = false
            while let bytes = try await pipe.read() {
                guard output.count + bytes.count <= 65_536 else { throw Failure.invalidRequest }
                output.append(bytes)
                if !submitted, let url = try Self.loginURL(in: output) {
                    let value = try await code(url)
                    try await pipe.write(Data((value + "\n").utf8))
                    try await pipe.flush()
                    submitted = true
                    output.removeAll()
                }
            }
            guard submitted, String(decoding: output, as: UTF8.self).split(separator: "\n").contains("PILOT_AGY_SIGNED_IN") else {
                throw Failure.incomplete
            }
        }
    }

    nonisolated static func loginURL(in bytes: Data) throws -> URL? {
        // Only consider complete lines. A transport chunk may split any query parameter.
        for line in String(decoding: bytes, as: UTF8.self).components(separatedBy: "\n").dropLast() {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix("https://") else { continue }
            guard let parts = URLComponents(string: text), parts.scheme == "https", parts.host == "accounts.google.com",
                  parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  parts.path.hasPrefix("/o/oauth2/"), let redirect = parts.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  redirect == "https://antigravity.google/oauth-callback", let url = parts.url else { throw Failure.invalidRequest }
            return url
        }
        return nil
    }

    nonisolated static func authorizationCode(_ input: String, request: URL) throws -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.contains("://") {
            guard let callback = URLComponents(string: value), callback.scheme == "https", callback.host == "antigravity.google",
                  callback.path == "/oauth-callback", callback.port == nil, callback.user == nil, callback.password == nil,
                  let code = callback.queryItems?.first(where: { $0.name == "code" })?.value else { throw Failure.invalidRequest }
            if let state = URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "state" })?.value,
               callback.queryItems?.first(where: { $0.name == "state" })?.value != state { throw Failure.invalidRequest }
            value = code
        }
        guard !value.isEmpty, value.utf8.count <= 8192, value.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidRequest }
        return value
    }
}
