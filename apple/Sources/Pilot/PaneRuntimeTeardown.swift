import Foundation

/// A deleted pane's runtime, held by identifier rather than model so it stays
/// valid after the save. Dropped unperformed when the save fails (#438).
struct PaneRuntimeTeardown {
    let paneID: UUID
    let kind: PaneKind
    let terminalSession: (any PilotTerminalSession)?
    /// The local tmux session a pane left running when it moved to a Drone.
    let parkedLocalSessionName: String?

    @MainActor
    func perform() {
        // A placeholder may have started discovery while browsing device lists.
        PaneTriageStore.shared.remove(paneID)
        NewTabProbes.release(paneID: paneID, keeping: nil)
        if let terminalSession {
            TerminalSessionProvider.shared.invalidate(paneID: paneID, session: terminalSession)
            Task { _ = await terminalSession.close() }
        }
        if let parkedLocalSessionName {
            Task { _ = await PersistentTerminalSession.closeSession(sessionName: parkedLocalSessionName) }
        }
        Pane.stopRuntimeResources(paneID: paneID, kind: kind, isDestructive: true)
    }
}
