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

@Observable
final class PhoneSessionDelegate: NSObject, WCSessionDelegate, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private struct CommandState: Sendable {
        var ledger = WingmanCommandLedger()
        var syncService: PeerSyncService?
        var isPilotConnected = false
    }

    var isWatchReachable = false

    @ObservationIgnored private let commandState = OSAllocatedUnfairLock(initialState: CommandState())
    @MainActor private static let doublePinchFeedback = UINotificationFeedbackGenerator()

    var syncService: PeerSyncService? {
        get { commandState.withLock { $0.syncService } }
        set {
            commandState.withLock { state in
                state.syncService = newValue
                state.isPilotConnected = newValue?.isConnected ?? false
            }
        }
    }

    func updatePilotConnected(_ isConnected: Bool) {
        commandState.withLock { $0.isPilotConnected = isConnected }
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

    /// Evaluates freshness/idempotency directly on the WatchConnectivity queue,
    /// forwards Enter and invokes the Watch reply BEFORE any `@MainActor` hop
    /// or haptic work so busy UI frames never delay Watch acknowledgements.
    @discardableResult
    private func handleWingmanCommand(
        _ command: WingmanGesturePayload.Command,
        transport: String,
        replyHandler: (([String: Any]) -> Void)?
    ) -> Bool {
        let now = Date()
        let (decision, service) = commandState.withLock { state -> (WingmanCommandDecision, PeerSyncService?) in
            let decision = state.ledger.decide(
                command,
                now: now,
                isPilotConnected: state.isPilotConnected
            )
            return (decision, decision == .acceptAndExecute ? state.syncService : nil)
        }
        switch decision {
        case .rejectStale:
            replyHandler?(["status": "rejected"])
            walkieConnectivityLogger.notice("Rejected stale Trigger command over \(transport, privacy: .public).")
            return false
        case .rejectUnavailable:
            replyHandler?(["status": "rejected"])
            walkieConnectivityLogger.notice("Rejected Trigger command because Pilot is disconnected.")
            return false
        case .acknowledgeDuplicate:
            replyHandler?(["status": "accepted"])
            walkieConnectivityLogger.info("Acknowledged already-executed Trigger command over \(transport, privacy: .public).")
            return true
        case .acceptAndExecute:
            service?.send(.terminalInput(.enter))
            replyHandler?(["status": "accepted"])
            walkieConnectivityLogger.info("Accepted fresh double pinch over \(transport, privacy: .public). Forwarding as Enter to Pilot.")
            Task { @MainActor in
                PhoneSessionDelegate.playDoublePinchHaptic()
            }
            return true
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

/// Holds the lazily-created `PeerSyncService` so `WalkieApp.init()` performs
/// zero synchronous Keychain or `MCSession` work before `app_init` / Frame 1.
@MainActor
@Observable
final class WalkieSyncStore {
    private(set) var service: PeerSyncService?

    init(service: PeerSyncService? = nil) {
        self.service = service
    }

    @discardableResult
    func ensureService(displayName: @autoclosure () -> String = UIDevice.current.name) -> PeerSyncService {
        if let service { return service }
        let created = PeerSyncService(role: .browser, displayName: displayName())
        service = created
        return created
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
                activateWatchAndNotifications()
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

        _buildMonitor = State(initialValue: BuildActivityController())
        _syncStore = State(initialValue: WalkieSyncStore())
        let delegate = PhoneSessionDelegate()
        _phoneSessionDelegate = State(initialValue: delegate)

        if !demoMode {
            // Wire delegates synchronously so background launches never miss
            // callbacks; defer activate() and requestAuthorization IPC past Frame 1.
            UNUserNotificationCenter.current().delegate = delegate
            if WCSession.isSupported() {
                WCSession.default.delegate = delegate
            }
        }
    }

    private func activateWatchAndNotifications() {
        if WCSession.isSupported() {
            walkieConnectivityLogger.info("Activating default WCSession for Walkie.")
            WCSession.default.activate()
        } else {
            walkieConnectivityLogger.error("WCSession is not supported on this device.")
        }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                walkieConnectivityLogger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            } else {
                walkieConnectivityLogger.info("Notification authorization granted=\(granted, privacy: .public)")
            }
        }
    }
}
