import AppKit
import UserNotifications

@MainActor
struct PilotActivityAlertPolicy {
    enum State: String, CaseIterable { case working, blocked, failed, completed }
    enum Channel: String, CaseIterable { case tab, notification, dock, sound }
    let defaults: UserDefaults

    func allows(_ state: State, _ channel: Channel) -> Bool {
        let key = "pilot.activity." + state.rawValue + "." + channel.rawValue
        return defaults.object(forKey: key) as? Bool ?? (channel == .tab && state != .working)
    }

    func set(_ enabled: Bool, state: State, channel: Channel) {
        defaults.set(enabled, forKey: "pilot.activity." + state.rawValue + "." + channel.rawValue)
    }

    var volume: Float {
        get { min(1, max(0, defaults.object(forKey: "pilot.activity.volume") as? Float ?? 0.5)) }
        nonmutating set { defaults.set(min(1, max(0, newValue)), forKey: "pilot.activity.volume") }
    }

    static func state(_ job: AgentJob) -> State? {
        switch job.state {
        case .waiting: job.blocker == nil ? nil : .blocked
        case .working: .working
        case .failed: .failed
        case .completed: .completed
        case .idle: nil
        }
    }
}

@MainActor
final class PilotActivityAlerts: NSObject, UNUserNotificationCenterDelegate {
    let policy: PilotActivityAlertPolicy
    private let triage: PaneTriageStore
    var openPane: ((UUID, UUID) -> Void)?
    private var previous: [UUID: PilotActivityAlertPolicy.State] = [:]
    private var sound: NSSound?

    init(defaults: UserDefaults, triage: PaneTriageStore = .shared) {
        policy = PilotActivityAlertPolicy(defaults: defaults)
        self.triage = triage
    }

    func update(_ jobs: [AgentJob], focused: UUID?) {
        var next: [UUID: PilotActivityAlertPolicy.State] = [:]
        var badges = 0
        for job in jobs {
            guard let state = PilotActivityAlertPolicy.state(job) else { continue }
            next[job.paneID] = state
            guard job.paneID != focused, !triage.isMuted(job.paneID) else { continue }
            if policy.allows(state, .dock) { badges += 1 }
            guard previous[job.paneID] != state else { continue }
            if job.fleetWorkspace == nil, policy.allows(state, .tab) { triage.bell(job.paneID, focused: false) }
            if policy.allows(state, .notification) {
                let content = UNMutableNotificationContent()
                content.title = "Pilot Activity"
                content.body = job.state.title
                content.userInfo = ["workspace": job.workspaceID.uuidString, "pane": job.paneID.uuidString]
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: job.paneID.uuidString, content: content, trigger: nil))
            }
            if policy.allows(state, .sound), policy.volume > 0 {
                let name: NSSound.Name = switch state {
                case .working: "Pop"
                case .blocked: "Ping"
                case .failed: "Basso"
                case .completed: "Glass"
                }
                sound = NSSound(named: name)
                sound?.volume = policy.volume
                sound?.play()
            }
        }
        previous = next
        let label = badges > 0 ? String(badges) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let workspace = info["workspace"] as? String, let pane = info["pane"] as? String,
              let workspaceID = UUID(uuidString: workspace), let paneID = UUID(uuidString: pane) else { return }
        await MainActor.run { openPane?(workspaceID, paneID) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
