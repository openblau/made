import Foundation
// RoyalVNCKit predates Swift 6 strict concurrency; `@preconcurrency` keeps its
// non-Sendable types (VNCConnection/VNCFramebuffer/…) from tripping the actor
// checks when we bridge its delegate callbacks back onto the main actor.
@preconcurrency import RoyalVNCKit

/// Live status of a single VNC session, observed by the SwiftUI pane.
enum RemoteConnectionStatus: Sendable, Equatable {
    case idle
    case connecting
    case connected
    case disconnected
    case failed(String)
}

/// What should happen to the Keychain copy of a connection's password.
///
/// Split out from `RemoteDesktopSession` so the rule can be unit-tested without
/// a live server: the decision is the whole fix for a password that used to be
/// written before the handshake and never invalidated.
enum RemoteDesktopCredentialAction: Equatable {
    case save
    case delete
    case leaveAlone
}

/// When to persist or drop a saved VNC password.
///
/// The old flow wrote the password to the Keychain the moment Connect was
/// pressed, so a *wrong* password was cached and then replayed by auto-connect
/// on every single tab-in, failing identically forever. Persisting only after
/// the server accepts the credential — and dropping it when the server rejects
/// it — is what stops that loop.
enum RemoteDesktopCredentialPolicy {
    /// RoyalVNCKit also labels local encryption and negotiation errors as
    /// authentication errors. Only a failed server SecurityResult rejects the
    /// supplied credential; those other failures must keep a saved password.
    static func credentialWasRejected(_ error: Error) -> Bool {
        guard let error = error as? VNCError,
              case .authentication(.securityHandshakingFailed) = error else { return false }
        return true
    }

    /// The server accepted the credential, so it is now known-good.
    static func onConnected(savePassword: Bool, password: String) -> RemoteDesktopCredentialAction {
        guard savePassword else { return .delete }
        return password.isEmpty ? .delete : .save
    }

    /// The session ended in failure. Only an *authentication* failure says
    /// anything about the credential; a dropped Wi-Fi link or an unreachable
    /// host must not wipe a password that was working a moment ago.
    static func onFailure(isAuthenticationFailure: Bool) -> RemoteDesktopCredentialAction {
        isAuthenticationFailure ? .delete : .leaveAlone
    }
}

/// A VNC session whose lifetime is owned by `RemoteDesktopSessionManager`
/// rather than by the SwiftUI view hierarchy.
///
/// That ownership move is the point of the type. Tabbing between machines used
/// to destroy the pane and, with it, the `VNCConnection` — so every tab switch
/// paid a fresh TCP connect, RFB handshake and re-authentication. Holding the
/// connection here means a tab switch only rebuilds the *view* over the
/// framebuffer this session already owns.
@MainActor
@Observable
final class RemoteDesktopSession {
    /// Bounds TCP connection and negotiation with an unresponsive RFB server.
    static let connectionTimeout: Duration = .seconds(20)
    /// Apple Screen Sharing uses 4096-bit DH keys. RoyalVNCKit's unoptimized
    /// crypto can take more than 20 seconds locally before sending credentials.
    /// Give authentication its own bounded deadline once negotiation succeeds.
    static let authenticationTimeout: Duration = .seconds(90)

    let connectionID: UUID

    private(set) var status: RemoteConnectionStatus = .idle
    private(set) var credentialRejected = false
    /// Set when the manager disconnects a live session after the hidden-tab
    /// idle grace period so focusing the tab again seamlessly reconnects.
    /// Cleared on explicit disconnect, remote failure, or reconnect.
    private(set) var shouldReconnectOnForeground = false
    /// Whether the most recent connect attempt supplied a non-empty password.
    /// Tracks only a boolean — never retains the credential itself.
    private(set) var hadPasswordAtConnect = false

    /// Bumped whenever the framebuffer identity changes (created, resized, or
    /// torn down) so a mounted `RemoteDesktopViewer` knows its view is stale.
    private(set) var framebufferGeneration = 0

    /// When this session stopped being the visible tab; `nil` while it is
    /// active. Read by the manager's idle sweep.
    var backgroundedAt: Date?

    @ObservationIgnored private var connection: VNCConnection?
    @ObservationIgnored private var relay: StatusRelay?
    @ObservationIgnored private var password = ""
    @ObservationIgnored private var shouldSavePassword = false
    @ObservationIgnored private var connectionTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var keyboardInput = RemoteDesktopKeyboardInput()
    @ObservationIgnored private var host = ""
    @ObservationIgnored private var nickname = ""
    @ObservationIgnored private(set) var isDynamicModeEnabled = true
    @ObservationIgnored private lazy var dynamicResolution = RemoteDesktopDynamicResolutionCoordinator(
        debounceDuration: dynamicResizeDebounce,
        droneClient: droneDisplayClient
    ) { [weak self] width, height in
        self?.activeConnection?.requestDesktopSize(width: width, height: height) == true
    }
    private let timeout: Duration
    private let authenticationTimeout: Duration
    private let dynamicResizeDebounce: Duration
    private let droneDisplayClient: any RemoteDesktopDroneDisplayClient
    /// Incremented per connect attempt. Late delegate callbacks from a torn-down
    /// attempt carry a stale token and are ignored, so a dying connection can't
    /// stamp `.failed` over a newer one.
    @ObservationIgnored private var attempt = 0

    init(
        connectionID: UUID,
        timeout: Duration = RemoteDesktopSession.connectionTimeout,
        authenticationTimeout: Duration = RemoteDesktopSession.authenticationTimeout,
        dynamicResizeDebounce: Duration = RemoteDesktopDynamicResolutionPolicy.defaultDebounceDuration,
        droneDisplayClient: any RemoteDesktopDroneDisplayClient = LiveRemoteDesktopDroneDisplayClient.shared
    ) {
        self.connectionID = connectionID
        self.timeout = timeout
        self.authenticationTimeout = authenticationTimeout
        self.dynamicResizeDebounce = dynamicResizeDebounce
        self.droneDisplayClient = droneDisplayClient
    }

    /// True while the socket is worth keeping — used by the idle sweep.
    var isLive: Bool {
        switch status {
        case .connecting, .connected: return true
        case .idle, .disconnected, .failed: return false
        }
    }

    var framebuffer: VNCFramebuffer? { connection?.framebuffer }
    var activeConnection: VNCConnection? { connection }
    var connectionDelegate: VNCConnectionDelegate? { relay }

    /// Capture this when dictation begins. A disconnect or reconnect invalidates
    /// the ID even when the saved machine and its SwiftUI tab stay the same.
    var inputSessionID: UUID? {
        guard status == .connected, connection?.connectionState.status == .connected else { return nil }
        return keyboardInput.sessionID
    }

    /// Returns whether text was enqueued on the captured live connection;
    /// VNC does not acknowledge whether the remote application accepted it.
    func sendText(_ text: String, sessionID: UUID) -> Bool {
        guard inputSessionID == sessionID else { return false }
        return keyboardInput.sendText(text, sessionID: sessionID)
    }

    func sendEnter(sessionID: UUID) -> Bool {
        guard inputSessionID == sessionID else { return false }
        return keyboardInput.sendEnter(sessionID: sessionID)
    }

    /// The user copied or cut on the remote, so its clipboard is now the newer
    /// one until the Mac pasteboard changes again.
    func noteRemoteCopy(localChangeCount: Int) {
        guard inputSessionID != nil else { return }
        keyboardInput.noteRemoteCopy(localChangeCount: localChangeCount)
    }

    /// Types the Mac clipboard into the remote for a ⌘V; see
    /// `RemoteDesktopKeyboardInput.pasteText`.
    func pasteText(
        _ text: String?,
        localChangeCount: Int,
        heldModifiers: [UInt32]
    ) -> RemoteDesktopKeyboardInput.PasteOutcome {
        guard inputSessionID != nil else { return .forwardToRemote }
        return keyboardInput.pasteText(text, localChangeCount: localChangeCount, heldModifiers: heldModifiers)
    }

    /// Build RoyalVNCKit settings for Standard VNC vs High Performance mode.
    ///
    /// - Standard VNC (`isHighPerformanceEnabled == false`): event-driven
    ///   rendering (`useDisplayLink: false`, avoiding idle 60–120 Hz Metal
    ///   blits when the remote screen is static) and `.default` Tight-first
    ///   encodings.
    /// - High Performance (`isHighPerformanceEnabled == true`): display-link
    ///   paced rendering (`useDisplayLink: true`) and ZRLE-first encoding order
    ///   for low-latency tile decoding during rapid motion.
    ///
    /// Both modes stay at 24-bit color: RoyalVNCKit silently drops Tight and
    /// ZRLE below depth-24 and falls back to per-pixel color conversion.
    static func makeConnectionSettings(
        host: String,
        port: Int,
        isClipboardRedirectionEnabled: Bool,
        isHighPerformanceEnabled: Bool,
        isDynamicModeEnabled: Bool = true
    ) -> VNCConnection.Settings {
        let frameEncodings: [VNCFrameEncodingType] = isHighPerformanceEnabled
            ? [.zrle, .tight, .zlib, .hextile, .coRRE, .rre]
            : .default
        return VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: host,
            port: UInt16(clamping: port),
            isShared: true,
            isScalingEnabled: isDynamicModeEnabled,
            useDisplayLink: isHighPerformanceEnabled,
            inputMode: .forwardKeyboardShortcutsEvenIfInUseLocally,
            isClipboardRedirectionEnabled: isClipboardRedirectionEnabled,
            colorDepth: .depth24Bit,
            frameEncodings: frameEncodings
        )
    }

    func connect(
        host: String,
        port: Int,
        username: String,
        password: String,
        savePasswordOnSuccess: Bool,
        isClipboardRedirectionEnabled: Bool,
        isHighPerformanceEnabled: Bool = false,
        isDynamicModeEnabled: Bool = true,
        nickname: String = ""
    ) {
        teardown(resettingStatusTo: nil)
        credentialRejected = false
        shouldReconnectOnForeground = false
        hadPasswordAtConnect = !password.isEmpty

        self.host = host
        self.nickname = nickname
        self.isDynamicModeEnabled = isDynamicModeEnabled
        self.password = password
        shouldSavePassword = savePasswordOnSuccess
        attempt += 1

        let settings = Self.makeConnectionSettings(
            host: host,
            port: port,
            isClipboardRedirectionEnabled: isClipboardRedirectionEnabled,
            isHighPerformanceEnabled: isHighPerformanceEnabled,
            isDynamicModeEnabled: isDynamicModeEnabled
        )

        // A fresh relay per attempt: its credentials are set at construction and
        // never mutated, so the background handshake thread only ever reads
        // values published before `connect()` was called.
        let relay = StatusRelay(session: self, attempt: attempt, username: username, password: password)
        let connection = VNCConnection(settings: settings)
        connection.delegate = relay
        let attemptToken = attempt
        connection.onExtendedDesktopSizeChanged = { [weak self] isSupported, isProhibited in
            Task { @MainActor [weak self] in
                self?.handleExtendedDesktopSizeChanged(
                    isSupported: isSupported,
                    isProhibited: isProhibited,
                    attempt: attemptToken
                )
            }
        }

        self.relay = relay
        self.connection = connection
        backgroundedAt = nil
        status = .connecting
        framebufferGeneration += 1
        startDeadline(timeout, message:
            "The connection timed out. Check that the computer is awake, reachable, and has Screen Sharing enabled, then try again."
        )
        connection.connect()
    }

    func updateViewportSize(_ pointSize: CGSize, backingScaleFactor: CGFloat) {
        dynamicResolution.noteViewportSize(
            pointSize,
            backingScaleFactor: backingScaleFactor,
            isEnabled: isDynamicModeEnabled,
            isConnected: status == .connected,
            host: host,
            nickname: nickname
        )
    }

    private func handleExtendedDesktopSizeChanged(isSupported: Bool, isProhibited: Bool, attempt token: Int) {
        guard token == attempt, isSupported, !isProhibited else { return }
        dynamicResolution.noteRFBCapabilityAvailable(
            isEnabled: isDynamicModeEnabled,
            isConnected: status == .connected,
            host: host,
            nickname: nickname
        )
    }

    fileprivate func beginAuthentication(attempt token: Int) -> Bool {
        guard token == attempt, status == .connecting else { return false }
        startDeadline(authenticationTimeout, message:
            "Screen Sharing was reached, but authentication timed out. Try again."
        )
        return true
    }

    private func startDeadline(_ timeout: Duration, message: String) {
        connectionTimeoutTask?.cancel()
        let token = attempt
        connectionTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self, self.attempt == token, self.status == .connecting else { return }
            self.teardown(resettingStatusTo: .failed(message))
        }
    }

    /// Drop the socket but keep the session object, so the tab stays and the
    /// connect form comes back clean.
    func disconnect() {
        shouldReconnectOnForeground = false
        hadPasswordAtConnect = false
        teardown(resettingStatusTo: .idle)
    }

    /// Drop a backgrounded session's socket after the idle grace period while
    /// marking it for seamless auto-reconnect when the user returns to the tab.
    func disconnectForBackgroundIdle() {
        let wasLive = isLive
        let usedPassword = hadPasswordAtConnect
        teardown(resettingStatusTo: .idle)
        shouldReconnectOnForeground = wasLive
        hadPasswordAtConnect = usedPassword
    }

    /// Consume the foreground auto-reconnect marker once handled.
    @discardableResult
    func consumeReconnectOnForeground() -> Bool {
        guard shouldReconnectOnForeground else { return false }
        shouldReconnectOnForeground = false
        return true
    }

    /// `VNCCAFramebufferView.init` makes *itself* the connection's delegate and
    /// forwards through a weak reference. When that view goes away the
    /// connection's weak delegate would simply go nil and every status callback
    /// would stop arriving — so the viewer hands ownership back here first.
    func restoreConnectionDelegate() {
        guard let connection, let relay else { return }
        connection.delegate = relay
    }

    fileprivate func noteFramebufferChanged(attempt token: Int) {
        guard token == attempt else { return }
        framebufferGeneration += 1
    }

    fileprivate func apply(
        status newStatus: RemoteConnectionStatus,
        isAuthenticationFailure: Bool,
        attempt token: Int
    ) {
        guard token == attempt else { return }

        let action: RemoteDesktopCredentialAction
        switch newStatus {
        case .connected:
            guard status == .connecting else { return }
            connectionTimeoutTask?.cancel()
            connectionTimeoutTask = nil
            action = RemoteDesktopCredentialPolicy.onConnected(
                savePassword: shouldSavePassword,
                password: password
            )
        case .failed:
            credentialRejected = isAuthenticationFailure
            action = RemoteDesktopCredentialPolicy.onFailure(
                isAuthenticationFailure: isAuthenticationFailure
            )
        case .idle, .connecting, .disconnected:
            action = .leaveAlone
        }

        switch action {
        case .save: VNCKeychain.save(password, id: connectionID)
        case .delete: VNCKeychain.delete(id: connectionID)
        case .leaveAlone: break
        }

        switch newStatus {
        case .failed, .disconnected:
            teardown(resettingStatusTo: newStatus)
        case .connected:
            password = ""
            status = newStatus
            if let connection {
                keyboardInput.beginSession { [weak connection] event in
                    guard let connection, connection.connectionState.status == .connected else { return false }
                    let key = VNCKeyCode(event.keysym)
                    if event.isDown {
                        connection.keyDown(key)
                    } else {
                        connection.keyUp(key)
                    }
                    return true
                }
            }
            dynamicResolution.noteConnected(isEnabled: isDynamicModeEnabled, host: host, nickname: nickname)
        case .connecting:
            // A delayed progress callback must not reopen the spinner after
            // success, when its deadline has already been cancelled.
            break
        case .idle:
            status = newStatus
        }
    }

    private func teardown(resettingStatusTo newStatus: RemoteConnectionStatus?) {
        // Invalidate in-flight callbacks before dropping the connection.
        attempt += 1
        shouldReconnectOnForeground = false
        dynamicResolution.resetAndRestoreIfNeeded()
        keyboardInput.endSession()
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        let oldConnection = connection
        connection = nil
        relay = nil
        password = ""
        shouldSavePassword = false
        framebufferGeneration += 1
        if let newStatus { status = newStatus }
        // RoyalVNCKit cancels its NWConnection synchronously without waiting
        // for the peer. Detach first so cancellation cannot revive the UI.
        oldConnection?.onExtendedDesktopSizeChanged = nil
        oldConnection?.delegate = nil
        oldConnection?.disconnect()
    }
}

/// Bridges RoyalVNCKit's off-main delegate callbacks onto the main actor.
///
/// Kept separate from `RemoteDesktopSession` because `VNCConnectionDelegate` is
/// not actor-isolated: this object absorbs the `@unchecked Sendable` compromise
/// so the session itself stays a plain main-actor type.
private final class StatusRelay: NSObject, VNCConnectionDelegate, @unchecked Sendable {
    /// RoyalVNCKit's completion predates Sendable. Transfer this immutable reply
    /// to the main actor and invoke it exactly once, after checking the attempt.
    private struct CredentialReply: @unchecked Sendable {
        let credential: VNCCredential?
        let completion: (VNCCredential?) -> Void

        func send(accepted: Bool) {
            completion(accepted ? credential : nil)
        }
    }

    private weak var session: RemoteDesktopSession?
    private let attempt: Int
    private let username: String
    private let password: String

    init(session: RemoteDesktopSession, attempt: Int, username: String, password: String) {
        self.session = session
        self.attempt = attempt
        self.username = username
        self.password = password
    }

    func connection(
        _ connection: VNCConnection,
        stateDidChange connectionState: VNCConnection.ConnectionState
    ) {
        let status: RemoteConnectionStatus
        var isAuthenticationFailure = false

        switch connectionState.status {
        case .connecting:
            status = .connecting
        case .connected:
            status = .connected
        case .disconnecting:
            // The following .disconnected callback carries the actual error.
            // Disconnecting is never a new connection attempt.
            return
        case .disconnected:
            if let error = connectionState.error {
                status = .failed(error.localizedDescription)
                isAuthenticationFailure = RemoteDesktopCredentialPolicy.credentialWasRejected(error)
            } else {
                status = .disconnected
            }
        }

        let token = attempt
        let authFailure = isAuthenticationFailure
        Task { @MainActor [weak self] in
            self?.session?.apply(
                status: status,
                isAuthenticationFailure: authFailure,
                attempt: token
            )
        }
    }

    func connection(
        _ connection: VNCConnection,
        credentialFor authenticationType: VNCAuthenticationType,
        completion: @escaping (VNCCredential?) -> Void
    ) {
        let credential: VNCCredential?
        if authenticationType.requiresUsername {
            credential = VNCUsernamePasswordCredential(username: username, password: password)
        } else if authenticationType.requiresPassword {
            credential = VNCPasswordCredential(password: password)
        } else {
            credential = nil
        }
        // Arm the authentication deadline before resuming the library's key
        // exchange. A callback from a cancelled attempt must not restart it.
        let reply = CredentialReply(credential: credential, completion: completion)
        Task { @MainActor [weak self] in
            let accepted = self.map { $0.session?.beginAuthentication(attempt: $0.attempt) == true } ?? false
            reply.send(accepted: accepted)
        }
    }

    func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        let token = attempt
        Task { @MainActor [weak self] in
            self?.session?.noteFramebufferChanged(attempt: token)
        }
    }

    func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        let token = attempt
        Task { @MainActor [weak self] in
            self?.session?.noteFramebufferChanged(attempt: token)
        }
    }

    func connection(
        _ connection: VNCConnection,
        didUpdateFramebuffer framebuffer: VNCFramebuffer,
        x: UInt16, y: UInt16, width: UInt16, height: UInt16
    ) {}

    func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {}
}

/// App-lifetime owner of every remote-desktop session, keyed by connection id.
///
/// Lives outside the view tree on purpose: `RemoteDesktopView` is torn down
/// whenever the user leaves Remote Desktop mode, and the whole point is that
/// leaving and coming back does not cost a reconnect.
@MainActor
@Observable
final class RemoteDesktopSessionManager {
    static let shared = RemoteDesktopSessionManager()

    /// How long a session may stay connected after it stops being the visible
    /// tab.
    ///
    /// RoyalVNCKit drives its own framebuffer-update request loop internally
    /// (each received update immediately requests the next) and exposes no way
    /// to withhold those requests, so a backgrounded session keeps streaming
    /// whether or not anything is drawing it. Ageing idle sessions out after
    /// 30 seconds caps background bandwidth and decode CPU while keeping quick
    /// back-and-forth tab switches instant — and focusing a reaped tab
    /// automatically reconnects.
    static let backgroundGracePeriod: TimeInterval = 30

    /// Cadence for checking whether hidden sessions have aged past
    /// `backgroundGracePeriod`.
    static let idleSweepInterval: Duration = .seconds(10)

    private var sessions: [UUID: RemoteDesktopSession] = [:]
    @ObservationIgnored private var sweepTask: Task<Void, Never>?

    init() {}

    /// The session for `id`, created idle on first use.
    func session(for id: UUID) -> RemoteDesktopSession {
        if let existing = sessions[id] { return existing }
        let session = RemoteDesktopSession(connectionID: id)
        sessions[id] = session
        return session
    }

    func existingSession(for id: UUID) -> RemoteDesktopSession? { sessions[id] }

    var liveSessionCount: Int { sessions.values.count(where: \.isLive) }

    /// Mark `id` as the visible tab; every other session starts ageing out.
    func setActive(_ id: UUID?) {
        setActiveConnections(Set(id.map { [$0] } ?? []))
    }

    /// Every screen in the selected group is visible, regardless of which
    /// machine currently has keyboard focus.
    func setActiveConnections(_ ids: Set<UUID>) {
        let now = Date()
        for (sessionID, session) in sessions {
            if ids.contains(sessionID) {
                session.backgroundedAt = nil
            } else if session.backgroundedAt == nil {
                session.backgroundedAt = now
            }
        }
        if hasBackgroundedLiveSessions {
            startSweeping()
        } else {
            sweepTask?.cancel()
            sweepTask = nil
        }
    }

    /// Drop a session entirely — the connection is gone, not just hidden.
    func endSession(for id: UUID) {
        sessions.removeValue(forKey: id)?.disconnect()
        if !hasBackgroundedLiveSessions {
            sweepTask?.cancel()
            sweepTask = nil
        }
    }

    func endAllSessions() {
        for session in sessions.values { session.disconnect() }
        sessions.removeAll()
        sweepTask?.cancel()
        sweepTask = nil
    }

    /// Disconnect sessions that have been backgrounded past the grace period.
    /// The session object survives so its tab keeps working and automatically
    /// reconnects when focused again; only the socket goes. Exposed (with
    /// injectable clock) so the sweep is testable.
    func reapIdleSessions(now: Date = Date(), gracePeriod: TimeInterval = backgroundGracePeriod) {
        for session in sessions.values {
            guard session.isLive,
                  let backgroundedAt = session.backgroundedAt,
                  now.timeIntervalSince(backgroundedAt) >= gracePeriod else { continue }
            session.disconnectForBackgroundIdle()
        }
    }

    private var hasBackgroundedLiveSessions: Bool {
        sessions.values.contains { $0.isLive && $0.backgroundedAt != nil }
    }

    private func startSweeping() {
        guard sweepTask == nil, hasBackgroundedLiveSessions else { return }
        let interval = Self.idleSweepInterval
        sweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self else { return }
                self.reapIdleSessions()
                if !self.hasBackgroundedLiveSessions {
                    self.sweepTask = nil
                    return
                }
            }
        }
    }
}
