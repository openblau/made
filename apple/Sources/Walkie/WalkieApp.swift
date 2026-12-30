import os
import SwiftUI
import UIKit
import UserNotifications
import WatchConnectivity

private let walkieConnectivityLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.blau.copilot",
    category: "WatchConnectivity"
)

enum WingmanGesturePayload {
    static let gestureKey = "gesture"
    static let doublePinch = "doublePinch"
    static let commandIDKey = "commandID"
    static let sentAtKey = "sentAt"
    static let maximumAge: TimeInterval = 3

    struct Command: Sendable {
        let id: UUID
        let sentAt: Date
    }

    static func command(from payload: [String: Any]) -> Command? {
        guard payload[gestureKey] as? String == doublePinch,
              let idString = payload[commandIDKey] as? String,
              let id = UUID(uuidString: idString),
              let timestamp = payload[sentAtKey] as? Double,
              timestamp.isFinite else { return nil }
        return Command(id: id, sentAt: Date(timeIntervalSince1970: timestamp))
    }
}

enum WingmanCommandDecision: Equatable {
    case acceptAndExecute
    case acknowledgeDuplicate
    case rejectStale
    case rejectUnavailable
}

/// A tiny, deterministic idempotency boundary for time-sensitive Watch
/// commands. Duplicate live deliveries are acknowledged (so a lost reply can
/// be retried safely) but are never executed twice.
///
/// Invariant: a command ID stays in the ledger for as long as a delivery of
/// that command is still accepted as fresh. Entries are therefore keyed to
/// the command's own `sentAt` (the same clock the freshness check uses), not
/// to the phone's acceptance time: when the watch clock runs ahead, a command
/// is accepted with a negative age and stays fresh for longer than
/// `maximumAge` of phone time, so acceptance-time expiry would forget it while
/// a reply-loss retry could still execute it a second time.
struct WingmanCommandLedger: Sendable {
    /// How far ahead of the phone's clock a watch `sentAt` may be and still be
    /// accepted.
    static let maximumFutureSkew: TimeInterval = 1

    /// Hard ceiling on simultaneously retained command IDs within the freshness
    /// window so untrusted input cannot grow memory without bound.
    static let maximumEntries = 512

    /// Accepted command ID -> the latest `sentAt` seen for it. An entry is
    /// retained exactly while that `sentAt` still passes the freshness bound.
    private(set) var accepted: [UUID: Date] = [:]
    private var expirationQueue: [(id: UUID, sentAt: Date)] = []
    private var queueHead = 0

    mutating func decide(
        _ command: WingmanGesturePayload.Command,
        now: Date,
        isPilotConnected: Bool
    ) -> WingmanCommandDecision {
        pruneExpired(now: now)

        guard now.timeIntervalSince(command.sentAt) >= -Self.maximumFutureSkew,
              Self.isWithinMaximumAge(sentAt: command.sentAt, now: now) else {
            if let retainedSentAt = accepted[command.id],
               !Self.isWithinMaximumAge(sentAt: retainedSentAt, now: now) {
                accepted.removeValue(forKey: command.id)
            }
            return .rejectStale
        }
        if let retainedSentAt = accepted[command.id] {
            if Self.isWithinMaximumAge(sentAt: retainedSentAt, now: now) {
                // A duplicate carrying a later sentAt stays fresh for longer, so
                // extend retention to cover it too.
                let extended = max(retainedSentAt, command.sentAt)
                if extended != retainedSentAt {
                    accepted[command.id] = extended
                    expirationQueue.append((command.id, extended))
                }
                return .acknowledgeDuplicate
            }
            accepted.removeValue(forKey: command.id)
        }
        guard isPilotConnected else {
            return .rejectUnavailable
        }
        if accepted.count >= Self.maximumEntries {
            compactAtCapacity(now: now)
        }
        accepted[command.id] = command.sentAt
        expirationQueue.append((command.id, command.sentAt))
        return .acceptAndExecute
    }

    /// Reverts a provisional acceptance when reliable transport delivery fails
    /// so a live Watch retry is not falsely acknowledged as an executed duplicate.
    mutating func rollback(_ commandID: UUID) {
        accepted.removeValue(forKey: commandID)
    }

    private mutating func pruneExpired(now: Date) {
        while queueHead < expirationQueue.count {
            let entry = expirationQueue[queueHead]
            guard !Self.isWithinMaximumAge(sentAt: entry.sentAt, now: now) else { break }
            queueHead += 1
            if accepted[entry.id] == entry.sentAt {
                accepted.removeValue(forKey: entry.id)
            }
        }
        if queueHead >= 32, queueHead * 2 >= expirationQueue.count {
            expirationQueue.removeFirst(queueHead)
            queueHead = 0
        } else if queueHead == expirationQueue.count, queueHead > 0 {
            expirationQueue.removeAll(keepingCapacity: true)
            queueHead = 0
        }
    }

    private mutating func compactAtCapacity(now: Date) {
        var expiredKeys: [UUID] = []
        for (id, sentAt) in accepted where !Self.isWithinMaximumAge(sentAt: sentAt, now: now) {
            expiredKeys.append(id)
        }
        for id in expiredKeys {
            accepted.removeValue(forKey: id)
        }
        while accepted.count >= Self.maximumEntries, queueHead < expirationQueue.count {
            let oldest = expirationQueue[queueHead]
            queueHead += 1
            if accepted[oldest.id] == oldest.sentAt {
                accepted.removeValue(forKey: oldest.id)
            }
        }
        if queueHead > 0 {
            expirationQueue.removeFirst(queueHead)
            queueHead = 0
        }
    }

    /// The single freshness upper bound shared by acceptance and pruning, so
    /// the two windows cannot drift apart.
    private static func isWithinMaximumAge(sentAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(sentAt) <= WingmanGesturePayload.maximumAge
    }
}

private final class WingmanReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (([String: Any]) -> Void)?

    init(_ handler: (([String: Any]) -> Void)?) {
        self.handler = handler
    }

    func send(_ reply: [String: Any]) {
        let pending = lock.withLock { () -> (([String: Any]) -> Void)? in
            let current = handler
            handler = nil
            return current
        }
        pending?(reply)
    }
}

@Observable
final class PhoneSessionDelegate: NSObject, WCSessionDelegate, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// Returns `true`/`false` if an active dictation session handled Enter
    /// (preserving the `recordingID`-pinned pane), or `nil` if idle so plain
    /// `.terminalInput(.enter)` should be sent via `sendReliably`.
    typealias DictationEnterHandler = @Sendable () async -> Bool?

    private struct CommandState: Sendable {
        var ledger = WingmanCommandLedger()
        var syncService: PeerSyncService?
        var isPilotConnected = false
        var dictationEnterHandler: DictationEnterHandler?
        var wakeSyncService: (@Sendable () async -> PeerSyncService?)?
        var connectionWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    var isWatchReachable = false

    @ObservationIgnored private let commandState = OSAllocatedUnfairLock(initialState: CommandState())
    @MainActor private static let doublePinchFeedback = UINotificationFeedbackGenerator()

    var syncService: PeerSyncService? {
        get { commandState.withLock { $0.syncService } }
        set {
            let waiters = commandState.withLock { state -> [CheckedContinuation<Bool, Never>] in
                state.syncService = newValue
                let connected = (newValue?.isAuthenticatedConnected ?? false) || (newValue?.isConnected ?? false)
                state.isPilotConnected = connected
                guard connected else { return [] }
                let pending = Array(state.connectionWaiters.values)
                state.connectionWaiters.removeAll()
                return pending
            }
            for waiter in waiters { waiter.resume(returning: true) }
        }
    }

    var dictationEnterHandler: DictationEnterHandler? {
        get { commandState.withLock { $0.dictationEnterHandler } }
        set { commandState.withLock { $0.dictationEnterHandler = newValue } }
    }

    var wakeSyncService: (@Sendable () async -> PeerSyncService?)? {
        get { commandState.withLock { $0.wakeSyncService } }
        set { commandState.withLock { $0.wakeSyncService = newValue } }
    }

    /// Binds `service` and subscribes directly to its transport-queue
    /// authentication transitions so background WatchConnectivity wakes track
    /// Pilot connectivity even before SwiftUI mounts a view.
    func attachSyncService(_ service: PeerSyncService) {
        syncService = service
        service.onTransportConnectedChange = { [weak self] connected in
            self?.updatePilotConnected(connected)
        }
        updatePilotConnected(service.isAuthenticatedConnected || service.isConnected)
    }

    func updatePilotConnected(_ isConnected: Bool) {
        let waiters = commandState.withLock { state -> [CheckedContinuation<Bool, Never>] in
            state.isPilotConnected = isConnected
            guard isConnected else { return [] }
            let pending = Array(state.connectionWaiters.values)
            state.connectionWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        if let error {
            walkieConnectivityLogger.error("WCSession activation failed: \(error.localizedDescription, privacy: .public)")
        } else {
            let isWatchReachable = session.isReachable
            walkieConnectivityLogger.info(
                """
                WCSession activated. state=\(String(describing: activationState), privacy: .public) \
                reachable=\(isWatchReachable, privacy: .public)
                """
            )
            Task { @MainActor in
                self.updateWatchReachability(isWatchReachable)
            }
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        walkieConnectivityLogger.info("WCSession became inactive.")
    }

    func sessionDidDeactivate(_ session: WCSession) {
        walkieConnectivityLogger.info("WCSession deactivated. Reactivating default session.")
        WCSession.default.activate()
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let command = WingmanGesturePayload.command(from: message) else { return }
        _ = handleWingmanCommand(command, transport: "sendMessage", replyHandler: nil)
    }

    func session(_ session: WCSession,
                 didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        guard let command = WingmanGesturePayload.command(from: message) else {
            replyHandler(["status": "invalid"])
            return
        }
        _ = handleWingmanCommand(command, transport: "sendMessageWithReply", replyHandler: replyHandler)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        // Terminal controls are intentionally live-only. Ignore queued payloads
        // from older Wingman builds instead of pressing Enter after reconnect.
        walkieConnectivityLogger.notice("Ignored queued Trigger transferUserInfo payload.")
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        walkieConnectivityLogger.notice("Ignored queued Trigger applicationContext payload.")
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let isWatchReachable = session.isReachable
        walkieConnectivityLogger.info("Reachability changed. reachable=\(isWatchReachable, privacy: .public)")
        Task { @MainActor in
            self.updateWatchReachability(isWatchReachable)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        walkieConnectivityLogger.info("Presenting Trigger notification while app is foregrounded.")
        completionHandler([.banner, .list, .sound])
    }

    /// Evaluates freshness/idempotency, wakes `PeerSyncService` on cold
    /// background Watch launches without waiting for a UI frame, routes Enter
    /// through an active `WalkieTalkie` dictation session when present, sends
    /// reliably, and replies `"accepted"` ONLY after reliable transport delivery
    /// succeeds (#552).
    @discardableResult
    func handleWingmanCommand(
        _ command: WingmanGesturePayload.Command,
        transport: String,
        replyHandler: (([String: Any]) -> Void)?
    ) -> Bool {
        let reply = WingmanReplyBox(replyHandler)
        let now = Date()
        let snapshot = commandState.withLock { state -> (
            decision: WingmanCommandDecision,
            service: PeerSyncService?,
            dictationHandler: DictationEnterHandler?,
            wakeHandler: (@Sendable () async -> PeerSyncService?)?
        ) in
            let connected = state.isPilotConnected || (state.syncService?.isAuthenticatedConnected ?? false)
            let decision = state.ledger.decide(
                command,
                now: now,
                isPilotConnected: connected
            )
            return (decision, state.syncService, state.dictationEnterHandler, state.wakeSyncService)
        }
        switch snapshot.decision {
        case .rejectStale:
            reply.send(["status": "rejected"])
            walkieConnectivityLogger.notice("Rejected stale Trigger command over \(transport, privacy: .public).")
            return false
        case .rejectUnavailable:
            guard let wakeHandler = snapshot.wakeHandler else {
                reply.send(["status": "rejected"])
                walkieConnectivityLogger.notice("Rejected Trigger command because Pilot is disconnected.")
                return false
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.wakeAndExecuteWingmanCommand(
                    command,
                    transport: transport,
                    wakeHandler: wakeHandler,
                    reply: reply
                )
            }
            return false
        case .acknowledgeDuplicate:
            reply.send(["status": "accepted"])
            walkieConnectivityLogger.info("Acknowledged already-executed Trigger command over \(transport, privacy: .public).")
            return true
        case .acceptAndExecute:
            guard let service = snapshot.service else {
                commandState.withLock { $0.ledger.rollback(command.id) }
                reply.send(["status": "failed"])
                return false
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.deliverAcceptedWingmanCommand(
                    command,
                    transport: transport,
                    service: service,
                    dictationHandler: snapshot.dictationHandler,
                    reply: reply
                )
            }
            return true
        }
    }

    private func wakeAndExecuteWingmanCommand(
        _ command: WingmanGesturePayload.Command,
        transport: String,
        wakeHandler: @escaping @Sendable () async -> PeerSyncService?,
        reply: WingmanReplyBox
    ) async {
        if let service = await wakeHandler() {
            attachSyncService(service)
        }
        let remaining = WingmanGesturePayload.maximumAge - max(0, Date().timeIntervalSince(command.sentAt))
        let waitSeconds = min(max(0, remaining - 0.25), 0.9)
        if waitSeconds > 0 {
            _ = await waitForPilotConnection(timeoutSeconds: waitSeconds)
        }
        let recheck = commandState.withLock { state -> (
            decision: WingmanCommandDecision,
            service: PeerSyncService?,
            dictationHandler: DictationEnterHandler?
        ) in
            let connected = state.isPilotConnected || (state.syncService?.isAuthenticatedConnected ?? false)
            let decision = state.ledger.decide(
                command,
                now: Date(),
                isPilotConnected: connected
            )
            return (decision, state.syncService, state.dictationEnterHandler)
        }
        switch recheck.decision {
        case .acknowledgeDuplicate:
            reply.send(["status": "accepted"])
        case .acceptAndExecute:
            guard let service = recheck.service else {
                commandState.withLock { $0.ledger.rollback(command.id) }
                reply.send(["status": "failed"])
                return
            }
            await deliverAcceptedWingmanCommand(
                command,
                transport: transport,
                service: service,
                dictationHandler: recheck.dictationHandler,
                reply: reply
            )
        case .rejectStale, .rejectUnavailable:
            reply.send(["status": "rejected"])
            walkieConnectivityLogger.notice("Rejected Trigger command after cold wake because Pilot is unavailable.")
        }
    }

    private func deliverAcceptedWingmanCommand(
        _ command: WingmanGesturePayload.Command,
        transport: String,
        service: PeerSyncService,
        dictationHandler: DictationEnterHandler?,
        reply: WingmanReplyBox
    ) async {
        let delivered: Bool
        if let dictationHandler, let handled = await dictationHandler() {
            delivered = handled
        } else {
            delivered = await service.sendReliably(.terminalInput(.enter))
        }
        guard delivered else {
            commandState.withLock { $0.ledger.rollback(command.id) }
            reply.send(["status": "failed"])
            walkieConnectivityLogger.notice("Trigger reliable send to Pilot failed over \(transport, privacy: .public).")
            return
        }
        reply.send(["status": "accepted"])
        walkieConnectivityLogger.info("Delivered fresh double pinch over \(transport, privacy: .public).")
        await MainActor.run {
            PhoneSessionDelegate.playDoublePinchHaptic()
        }
    }

    private func waitForPilotConnection(timeoutSeconds: TimeInterval) async -> Bool {
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            let alreadyConnected = commandState.withLock { state -> Bool in
                if state.isPilotConnected || (state.syncService?.isAuthenticatedConnected ?? false) {
                    return true
                }
                state.connectionWaiters[waiterID] = continuation
                return false
            }
            if alreadyConnected {
                continuation.resume(returning: true)
                return
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int64((timeoutSeconds * 1_000).rounded())))
                let timedOut = self?.commandState.withLock { state -> CheckedContinuation<Bool, Never>? in
                    state.connectionWaiters.removeValue(forKey: waiterID)
                }
                timedOut?.resume(returning: false)
            }
        }
    }

    @MainActor
    private static func playDoublePinchHaptic() {
        walkieConnectivityLogger.info("Playing double pinch haptic feedback.")
        doublePinchFeedback.prepare()
        doublePinchFeedback.notificationOccurred(.success)
    }

    @MainActor
    private func updateWatchReachability(_ isReachable: Bool) {
        if self.isWatchReachable != isReachable {
            self.isWatchReachable = isReachable
        }
    }
}

/// Holds the lazily-created `PeerSyncService` and supports off-main launch
/// pre-warming strictly gated on `isProtectedDataAvailable` so locked-device
/// wakes never touch or poison Keychain (#552, #560).
@MainActor
@Observable
final class WalkieSyncStore {
    private(set) var service: PeerSyncService?

    @ObservationIgnored private var prewarmTask: Task<PeerSyncService, Never>?
    @ObservationIgnored private var protectedDataObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var pendingDisplayName: String?
    @ObservationIgnored private var onServiceReadyCallbacks: [@MainActor (PeerSyncService) -> Void] = []
    @ObservationIgnored private let isProtectedDataAvailable: @MainActor () -> Bool
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let serviceFactory: @Sendable (String) -> PeerSyncService

    init(
        service: PeerSyncService? = nil,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        notificationCenter: NotificationCenter = .default,
        serviceFactory: @escaping @Sendable (String) -> PeerSyncService = {
            PeerSyncService(role: .browser, displayName: $0)
        }
    ) {
        self.service = service
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.notificationCenter = notificationCenter
        self.serviceFactory = serviceFactory
    }

    isolated deinit {
        prewarmTask?.cancel()
        if let observer = protectedDataObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Pre-warms `PeerSyncService` and begins Multipeer discovery off
    /// `@MainActor` when protected data is available; otherwise defers until
    /// `protectedDataDidBecomeAvailableNotification` fires.
    func prewarmIfProtectedDataAvailable(
        displayName: @autoclosure () -> String = UIDevice.current.name,
        onReady: (@MainActor (PeerSyncService) -> Void)? = nil
    ) {
        if let service {
            service.startIfNeeded()
            onReady?(service)
            return
        }
        if let onReady {
            onServiceReadyCallbacks.append(onReady)
        }
        if prewarmTask != nil { return }
        let resolvedName = displayName()
        if isProtectedDataAvailable() {
            removeProtectedDataObserver()
            startPrewarmTask(displayName: resolvedName)
            return
        }
        pendingDisplayName = resolvedName
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = notificationCenter.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let name = self.pendingDisplayName ?? UIDevice.current.name
                self.pendingDisplayName = nil
                self.removeProtectedDataObserver()
                self.prewarmIfProtectedDataAvailable(displayName: name)
            }
        }
    }

    /// Awaits or starts off-main service creation without blocking `@MainActor`
    /// on Keychain IPC. Returns `nil` while the device is locked before first
    /// unlock so Keychain is never poisoned.
    func ensureServiceAsync(
        displayName: @autoclosure () -> String = UIDevice.current.name
    ) async -> PeerSyncService? {
        if let service {
            service.startIfNeeded()
            return service
        }
        guard isProtectedDataAvailable() else {
            prewarmIfProtectedDataAvailable(displayName: displayName())
            return nil
        }
        if prewarmTask == nil {
            removeProtectedDataObserver()
            startPrewarmTask(displayName: displayName())
        }
        guard let task = prewarmTask else { return service }
        let created = await task.value
        commitPrewarmedService(created)
        return service
    }

    @discardableResult
    func ensureService(displayName: @autoclosure () -> String = UIDevice.current.name) -> PeerSyncService {
        if let service { return service }
        removeProtectedDataObserver()
        let created = serviceFactory(displayName())
        commitPrewarmedService(created)
        return service ?? created
    }

    private func startPrewarmTask(displayName: String) {
        let factory = serviceFactory
        let task = Task.detached(priority: .userInitiated) { () -> PeerSyncService in
            let created = factory(displayName)
            created.startIfNeeded()
            return created
        }
        prewarmTask = task
        Task { @MainActor [weak self] in
            let created = await task.value
            self?.commitPrewarmedService(created)
        }
    }

    private func commitPrewarmedService(_ created: PeerSyncService) {
        if service == nil {
            service = created
        }
        prewarmTask = nil
        guard let active = service else { return }
        let callbacks = onServiceReadyCallbacks
        onServiceReadyCallbacks.removeAll()
        for callback in callbacks {
            callback(active)
        }
    }

    private func removeProtectedDataObserver() {
        if let observer = protectedDataObserver {
            notificationCenter.removeObserver(observer)
            protectedDataObserver = nil
        }
    }
}

@main
struct WalkieApp: App {
    @State private var buildMonitor: BuildActivityController
    @State private var syncStore: WalkieSyncStore
    @State private var phoneSessionDelegate: PhoneSessionDelegate
    private let demoMode: Bool

    var body: some Scene {
        WindowGroup {
            ContentView(
                syncStore: syncStore,
                watchDelegate: phoneSessionDelegate,
                buildMonitor: buildMonitor,
                demoMode: demoMode
            )
            .task {
                guard !demoMode else { return }
                await StartupBenchmarkProbe.waitForFirstFrameCommit()
                guard !Task.isCancelled else { return }
                requestNotificationAuthorization()
            }
            .onAppear {
                StartupBenchmarkProbe.shared.mark("root_appear")
                StartupBenchmarkProbe.shared.markFirstFrame(app: "Walkie")
            }
        }
    }

    init() {
        StartupBenchmarkProbe.shared.mark("app_init")
        // Skip live connectivity & permission prompts in demo mode so captured
        // screenshots render cleanly without covering the UI. Check launch
        // arguments directly too, since UserDefaults argument domain may not
        // be applied yet this early.
        let demoMode = UserDefaults.standard.bool(forKey: "demoMode")
            || ProcessInfo.processInfo.arguments.contains("-demoMode")
        self.demoMode = demoMode

        let syncStore = WalkieSyncStore()
        let delegate = PhoneSessionDelegate()
        _buildMonitor = State(initialValue: BuildActivityController())
        _syncStore = State(initialValue: syncStore)
        _phoneSessionDelegate = State(initialValue: delegate)

        if !demoMode {
            // Wire delegates synchronously and immediately activate WCSession +
            // off-main peer pre-warming without gating behind Frame 1 so cold
            // background WatchConnectivity wakes succeed (#552, #560).
            UNUserNotificationCenter.current().delegate = delegate
            delegate.wakeSyncService = { [syncStore] in
                await syncStore.ensureServiceAsync()
            }
            syncStore.prewarmIfProtectedDataAvailable { [weak delegate] service in
                delegate?.attachSyncService(service)
            }
            if WCSession.isSupported() {
                WCSession.default.delegate = delegate
                DispatchQueue.global(qos: .userInitiated).async {
                    walkieConnectivityLogger.info("Activating default WCSession for Walkie.")
                    WCSession.default.activate()
                }
            } else {
                walkieConnectivityLogger.error("WCSession is not supported on this device.")
            }
        }
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                walkieConnectivityLogger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            } else {
                walkieConnectivityLogger.info("Notification authorization granted=\(granted, privacy: .public)")
            }
        }
    }
}
