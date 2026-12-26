import Foundation
import Observation

/// Presentation lifecycle shared by the transcript frontends. Client changes must
/// retry the initial binding too, not only retain an already-installed callback.
@Observable
@MainActor
final class DroneTerminalPresentation {
    private(set) var contents = ""
    private(set) var status = "Connecting…"
    private(set) var isConnected = false
    private(set) var isActive = false
    /// The remote shell is gone, so reconnecting cannot bring it back.
    private(set) var hasEnded = false
    /// The Drone is reachable but its owner has not allowed terminals.
    private(set) var needsTerminalAccess = false
    @ObservationIgnored var onUpdate: (() -> Void)?
    /// Set together by a real terminal renderer: raw bytes replace `contents`,
    /// and `onBind` runs before the first byte of each connection.
    @ObservationIgnored var onRawOutput: (@Sendable (Data) -> Void)?
    @ObservationIgnored var onDrainedOutput: DroneTerminalResumeState.DrainHandler?
    @ObservationIgnored var initialGrid: DroneResizeBody?
    private(set) var usesNativePTY = false
    @ObservationIgnored var onBind: (() -> Void)?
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
                guard let self, self.isActive, self.pane.terminalDestination.droneID == id else { return }
                self.rebind()
            }
        }
    }

    func start() {
        guard !isActive else { return }
        isActive = true
        rebind()
    }

    func retry() {
        if isActive { rebind() } else { start() }
    }

    func stop() {
        isActive = false
        generation &+= 1
        task?.cancel()
        task = nil
        isConnected = false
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
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let session = provider.session(for: pane)
                let remote = session as? DroneTerminalSession
                usesNativePTY = remote?.usesNativePTY == true
                if let initialGrid { remote?.prepareInitialGrid(initialGrid) }
                if let onDrainedOutput {
                    onBind?()
                    (session as? DroneTerminalSession)?.setDrainingOutputHandler(onDrainedOutput)
                } else if let onRawOutput {
                    onBind?()
                    (session as? DroneTerminalSession)?.setRawOutputHandler(onRawOutput)
                }
                let restored = try await provider.restore(pane: pane)
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                if onRawOutput == nil && onDrainedOutput == nil {
                    contents = session.visibleContents() ?? ""
                    await session.setOutputHandler { [weak self] updated in
                        Task { @MainActor in
                            guard let self, self.isActive, self.generation == candidate,
                                  self.provider.isCurrent(restored.identity, for: self.pane) else { return }
                            self.contents = updated
                            self.onUpdate?()
                        }
                    }
                }
                guard isCurrent(candidate), provider.isCurrent(restored.identity, for: pane) else { return }
                isConnected = true
                needsTerminalAccess = false
                status = "Connected"
            } catch {
                guard isCurrent(candidate) else { return }
                hasEnded = Self.isEnded(error)
                needsTerminalAccess = Self.isUnauthorized(error)
                status = "Unavailable: \(Self.reason(for: error))"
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

    func resize(columns: UInt16, rows: UInt16) async -> Bool {
        await resize(DroneResizeBody(columns: columns, rows: rows))
    }

    func resize(_ grid: DroneResizeBody) async -> Bool {
        guard isActive, isConnected else { return false }
        let candidate = generation
        let session = provider.session(for: pane)
        let resized: Bool
        if let remote = session as? DroneTerminalSession { resized = await remote.resize(grid) }
        else { resized = await session.resize(columns: grid.columns, rows: grid.rows) }
        return resized && isCurrent(candidate) && provider.isCurrent(session.identity, for: pane)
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
        isActive && generation == candidate && !Task.isCancelled
    }

    isolated deinit {
        task?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
