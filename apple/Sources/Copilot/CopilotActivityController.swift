import Foundation
@preconcurrency import ActivityKit

/// Owns the single Copilot mirror Live Activity: starts it when a Pilot
/// connects, refreshes its state as snapshots arrive, and ends it on
/// disconnect. No-ops gracefully if Live Activities are disabled by the user.
@MainActor
final class CopilotActivityController {
    static let shared = CopilotActivityController()

    private var activity: Activity<CopilotActivityAttributes>?

    private func makeState(connected: Bool, title: String) -> CopilotActivityAttributes.ContentState {
        CopilotActivityAttributes.ContentState(isConnected: connected, title: title, updatedAt: Date())
    }

    /// Start (or refresh) the activity when connected; end it when not.
    func setConnected(_ connected: Bool, title: String) {
        guard connected else {
            end()
            return
        }
        if activity != nil {
            Task { @MainActor in
                await self.activity?.update(ActivityContent(state: self.makeState(connected: true, title: title), staleDate: nil))
            }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(
            attributes: CopilotActivityAttributes(sessionName: title.isEmpty ? "Pilot" : title),
            content: ActivityContent(state: makeState(connected: true, title: title), staleDate: nil)
        )
    }

    /// Bump the activity's timestamp when a fresh snapshot lands.
    func touch(title: String) {
        guard activity != nil else { return }
        Task { @MainActor in
            await self.activity?.update(ActivityContent(state: self.makeState(connected: true, title: title), staleDate: nil))
        }
    }

    func end() {
        guard activity != nil else { return }
        Task { @MainActor in
            await self.activity?.end(
                ActivityContent(state: self.makeState(connected: false, title: ""), staleDate: nil),
                dismissalPolicy: .immediate
            )
            self.activity = nil
        }
    }
}
