import Foundation
import Observation

/// Presentation lifecycle shared by Drone terminal frontends (`DroneTerminalViewController`
/// with native Ghostty + `DroneSurfaceTransport`, and `NSTextView` transcript fallback).
///
/// Key `DRONE-REX-10` invariants:
/// - Observes `.droneTerminalClientDidChange` on `queue: .main` (zero `queue: nil` traps).
/// - Registers raw output handlers + atomic buffered drain **before** `provider.restore(pane:)`
///   sends `.attach` (zero dropped early prompts).
/// - Supports warm neighbor preservation (`keepWarm()`) vs. distant detach (`stop(detach: true)`)
///   under the 3-tab sliding stream window (`[active - 1, active, active + 1]`).
@Observable
@MainActor
final class DroneTerminalPresentation {
    private(set) var contents = ""
    private(set) var status = "Connecting…"
    private(set) var isConnected = false
    private(set) var isActive = false
    /// True while this presentation sits in an adjacent neighbor tab (`active ± 1`)
    /// keeping its remote stream attached without drawing Metal frames.
    private(set) var isWarm = false
    /// The remote shell is gone, so reconnecting cannot bring it back.
    private(set) var hasEnded = false
    /// The Drone is reachable but its owner has not allowed terminals.
    private(set) var needsTerminalAccess = false
    private(set) var supportsTerminalV2 = false
    private(set) var lastKnownRemoteSize: DroneResizeBody?

    @ObservationIgnored var onUpdate: (() -> Void)?
    /// Legacy raw-bytes callback (transcript/test callers without drain-coupled ACK).
    @ObservationIgnored var onRawOutput: (@Sendable (Data) -> Void)?
    /// Drain-coupled raw-bytes callback paired with uncompressed wire cursors for
    /// `DroneSurfaceTransport` + Ghostty (skips the 256 KiB fallback ring buffer).
    @ObservationIgnored var onSurfaceOutput: (@Sendable (Data, DroneTerminalCursor) -> Void)?
    /// Runs synchronously before `.attach` is sent so legacy `terminal.v1` surfaces
    /// can emit their prologue while `terminal.v2` preserves native Ghostty scrollback.
    @ObservationIgnored var onBind: ((_ supportsTerminalV2: Bool) -> Void)?
    /// Notifies the view controller of the active `DroneTerminalSession` for
    /// off-`@MainActor` input forwarding and drain-coupled `.acknowledge`.
    @ObservationIgnored var onSessionBound: ((_ session: DroneTerminalSession?) -> Void)?
    /// Supplies the Ghostty surface's exact `(columns, rows, xpixel, ypixel)`
    /// dimensions before `createTerminal` / `attachTerminal` so new sessions start
    /// at live geometry with zero `80x24` reflow flash.
    @ObservationIgnored var initialTerminalSizeProvider: (() -> DroneResizeBody?)?
    @ObservationIgnored var accessRetryInterval: Duration = .seconds(5)
    @ObservationIgnored private let pane: Pane
    @ObservationIgnored private let provider: TerminalSessionProvider
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    init(pane: Pane, provider: TerminalSessionProvider = .shared) {
        self.pane = pane
        self.provider = provider
        observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? UUID else { return }
            MainActor.assumeIsolated {
                guard let self, self.isActive || self.isWarm,
                      self.pane.terminalDestination.droneID == id else { return }
                self.rebind()
            }
        }
    }

    func start() {
        let wasWarm = isWarm
        isWarm = false
        if isActive { return }
        isActive = true
        if wasWarm, isConnected {
            // 0-RTT switch from a warm neighbor tab: stream is already live.
            let session = provider.session(for: pane)
            onSessionBound?(session as? DroneTerminalSession)
            onUpdate?()
            return
        }
        rebind()
    }

    /// Transitions an active Drone presentation into the warm neighbor state
    /// (`[active - 1, active + 1]`): pauses view rendering while keeping the
    /// remote stream attached for 0-RTT zero-flicker switching.
    func keepWarm() {
        guard isActive || isConnected else { return }
        isActive = false
        isWarm = true
        onUpdate?()
    }

    func retry() {
        if isActive || isWarm { rebind() } else { start() }
    }

    func stop(detach: Bool = false) {
        isActive = false
        isWarm = false
        generation &+= 1
        task?.cancel()
        task = nil
        isConnected = false
        onSessionBound?(nil)
        if detach, let session = provider.existingSession(for: pane) as? DroneTerminalSession {
            Task { await session.suspend() }
        }
        onUpdate?()
    }

    /// `quietly` keeps the access instructions in place while checking again.
    private func rebind(quietly: Bool = false) {
        generation &+= 1
        let candidate = generation
        task?.cancel()
        isConnected = false
        hasEnded = false
        if !quietly {
            needsTerminalAccess = false
            status = "Connecting…"
            onUpdate?()
        }
        let initialSize = initialTerminalSizeProvider?()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let preSession = provider.session(for: pane)
                let remoteSession = preSession as? DroneTerminalSession
                let isV2 = remoteSession?.supportsTerminalV2 ?? false
                supportsTerminalV2 = isV2

                // Register raw output handler + atomic buffered drain BEFORE
                // `provider.restore(pane:)` sends `.attach` so early shell prompts
                // can never race ahead of handler binding and be dropped.
                if let onSurfaceOutput {
                    onBind?(isV2)
                    remoteSession?.setSurfaceRawOutputHandler(
                        onSurfaceOutput,
                        skipsFallbackBuffer: true,
                        drainCoupled: true
                    )
                } else if let onRawOutput {
                    onBind?(isV2)
                    remoteSession?.setRawOutputHandler(onRawOutput)
                }

                let restored = try await provider.restore(pane: pane, initialSize: initialSize)
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                let session = provider.session(for: pane)
                let boundRemote = session as? DroneTerminalSession
                let boundIsV2 = boundRemote?.supportsTerminalV2 ?? false
                supportsTerminalV2 = boundIsV2
                lastKnownRemoteSize = boundIsV2 ? (boundRemote?.knownRemoteSize ?? initialSize) : nil

                // If `provider.restore` replaced the session (e.g. reconnect),
                // ensure the handler is bound on the live session and drains
                // any buffered early bytes atomically.
                if boundRemote !== remoteSession {
                    if let onSurfaceOutput {
                        onBind?(boundIsV2)
                        boundRemote?.setSurfaceRawOutputHandler(
                            onSurfaceOutput,
                            skipsFallbackBuffer: true,
                            drainCoupled: true
                        )
                    } else if let onRawOutput {
                        onBind?(boundIsV2)
                        boundRemote?.setRawOutputHandler(onRawOutput)
                    }
                }

                if onSurfaceOutput == nil && onRawOutput == nil {
                    contents = session.visibleContents() ?? ""
                    await session.setOutputHandler { [weak self] updated in
                        Task { @MainActor in
                            guard let self, self.isActive || self.isWarm, self.generation == candidate,
                                  self.provider.isCurrent(restored.identity, for: self.pane) else { return }
                            self.contents = updated
                            if self.isActive {
                                self.onUpdate?()
                            }
                        }
                    }
                }
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                isConnected = true
                needsTerminalAccess = false
                status = "Connected"
                onSessionBound?(boundRemote)
            } catch {
                guard isCurrent(candidate) else { return }
                hasEnded = Self.isEnded(error)
                needsTerminalAccess = Self.isUnauthorized(error)
                status = "Unavailable: \(Self.reason(for: error))"
                onSessionBound?(nil)
            }
            if isCurrent(candidate) {
                task = nil
                onUpdate?()
                if needsTerminalAccess { checkAccessLater() }
            }
        }
    }

    /// The Drone does not announce a new grant, so ask again while the pane waits.
    private func checkAccessLater() {
        let candidate = generation
        task = Task { [weak self, accessRetryInterval] in
            try? await Task.sleep(for: accessRetryInterval)
            guard let self, !Task.isCancelled, isCurrent(candidate) else { return }
            rebind(quietly: true)
        }
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16? = nil,
        ypixel: UInt16? = nil
    ) async -> Bool {
        guard isActive, isConnected else { return false }
        let candidate = generation
        let session = provider.session(for: pane)
        let resized = await session.resize(
            columns: columns,
            rows: rows,
            xpixel: xpixel,
            ypixel: ypixel
        )
        let ok = resized && isCurrent(candidate) && provider.isCurrent(session.identity, for: pane)
        if ok {
            lastKnownRemoteSize = DroneResizeBody(
                columns: columns,
                rows: rows,
                xpixel: xpixel,
                ypixel: ypixel
            )
        }
        return ok
    }

    /// Keys typed while disconnected are dropped, never held for a later shell.
    func sendBytes(_ data: Data) async {
        guard isActive, isConnected else { return }
        _ = await provider.session(for: pane).send(.bytes(data))
    }

    private static func isEnded(_ error: any Error) -> Bool {
        if case DroneRemoteTerminalError.remote(let code) = error {
            return code == "invalidState" || code == "invalidSession"
        }
        return false
    }

    private static func isUnauthorized(_ error: any Error) -> Bool {
        if case DroneRemoteTerminalError.remote("unauthorized") = error { return true }
        return false
    }

    private static func reason(for error: any Error) -> String {
        switch error {
        case TerminalSessionFailure.droneUnavailable: return "this Drone is offline"
        case DroneRemoteTerminalError.remote(let code):
            switch code {
            case "unauthorized": return "this Drone hasn't granted terminal access"
            case "invalidState", "invalidSession": return "this session has ended"
            case DroneWireErrorCode.droneDraining: return "this Drone is draining"
            default: return code
            }
        default: return String(describing: error)
        }
    }

    func send(_ command: String) async -> Bool {
        guard isActive, isConnected, !command.isEmpty else { return false }
        let candidate = generation
        let session = provider.session(for: pane)
        let sent = await session.send(.literal(command))
        let entered = sent ? await session.send(.enter) : false
        guard isCurrent(candidate), provider.isCurrent(session.identity, for: pane) else { return false }
        if !entered {
            status = "Input failed"
            onUpdate?()
        }
        return entered
    }

    private func isCurrent(_ candidate: UInt64) -> Bool {
        (isActive || isWarm) && generation == candidate && !Task.isCancelled
    }

    isolated deinit {
        task?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
