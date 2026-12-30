import Foundation
import Testing
import UIKit
@testable import Copilot

@Suite("Copilot replica store", .serialized)
@MainActor
struct CopilotStoreTests {
    private func makeStore() -> (CopilotStore, MirrorModel, UserDefaults) {
        let suite = "kneeboard-store-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let link = MirrorModel(receiver: FrameReceiver())
        return (CopilotStore(link: link, defaults: defaults, cacheURL: nil), link, defaults)
    }

    private func state(_ workspaces: [CopilotSync.Workspace], cockpit: UUID? = nil) -> CopilotSync.State {
        CopilotSync.State(workspaces: workspaces, cockpitWorkspaceID: cockpit)
    }

    @Test("The native replica turns the video mirror off")
    func mirroringIsOff() {
        let (_, link, _) = makeStore()
        #expect(!link.wantsMirroring)
    }

    @Test("Selection is Copilot's own: Pilot changing workspace does not move it")
    func selectionIsIndependent() {
        let (store, link, _) = makeStore()
        let first = CopilotSync.Workspace(id: UUID(), name: "one")
        let second = CopilotSync.Workspace(id: UUID(), name: "two")
        link.onCopilotState?(state([first, second], cockpit: second.id))
        #expect(store.selectedWorkspaceID == second.id, "With nothing chosen yet, start where Pilot is")

        store.selectWorkspace(first.id)
        link.onCopilotState?(state([first, second], cockpit: second.id))
        link.onCopilotState?(state([second, first], cockpit: second.id))
        #expect(store.selectedWorkspaceID == first.id)
    }

    @Test("A workspace deleted on Pilot hands the selection to one that exists")
    func selectionSurvivesDeletion() {
        let (store, link, _) = makeStore()
        let first = CopilotSync.Workspace(id: UUID(), name: "one")
        let second = CopilotSync.Workspace(id: UUID(), name: "two")
        link.onCopilotState?(state([first, second]))
        store.selectWorkspace(first.id)
        link.onCopilotState?(state([second]))
        #expect(store.selectedWorkspaceID == second.id)
        link.onCopilotState?(state([]))
        #expect(store.selectedWorkspaceID == nil)
    }

    @Test("A locally selected pane wins over Pilot's until that pane closes")
    func paneSelection() {
        let (store, link, _) = makeStore()
        let a = CopilotSync.Pane(id: UUID(), kind: .terminal, title: "a")
        let b = CopilotSync.Pane(id: UUID(), kind: .agentChat, title: "b")
        var workspace = CopilotSync.Workspace(id: UUID(), name: "one", panes: [a, b], selectedPaneID: a.id)
        link.onCopilotState?(state([workspace]))
        #expect(store.selectedPaneID(in: workspace) == a.id)
        store.selectPane(b.id, in: workspace.id)
        #expect(store.selectedPaneID(in: workspace) == b.id)
        workspace = CopilotSync.Workspace(id: workspace.id, name: "one", panes: [a], selectedPaneID: a.id)
        link.onCopilotState?(state([workspace]))
        #expect(store.selectedPaneID(in: workspace) == a.id)
    }

    @Test("Inspector lists for another workspace are never shown for the selected one")
    func inspectorIsScopedToTheSelection() {
        let (store, link, _) = makeStore()
        let first = CopilotSync.Workspace(id: UUID(), name: "one", hasRepository: true)
        let second = CopilotSync.Workspace(id: UUID(), name: "two", hasRepository: true)
        link.onCopilotState?(state([first, second]))
        store.selectWorkspace(first.id)
        link.onCopilotInspector?(CopilotSync.Inspector(workspaceID: second.id, repositoryName: "two"))
        #expect(store.currentInspector == nil)
        link.onCopilotInspector?(CopilotSync.Inspector(workspaceID: first.id, repositoryName: "one"))
        #expect(store.currentInspector?.repositoryName == "one")
    }

    @Test("List mode, inspector section and collapsed groups persist across launches")
    func localPreferencesPersist() {
        let (store, link, defaults) = makeStore()
        let group = UUID()
        store.setListMode(.inbox)
        store.setInspectorTab(.pullRequests)
        store.setGroup(group, collapsed: true)
        let restored = CopilotStore(link: link, defaults: defaults, cacheURL: nil)
        #expect(restored.listMode == .inbox)
        #expect(restored.inspectorTab == .pullRequests)
        #expect(restored.collapsedGroups == [group])
    }

    @Test("The last state from Pilot is restored from disk while offline")
    func cachedStateRestores() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kneeboard-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let suite = "kneeboard-store-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let link = MirrorModel(receiver: FrameReceiver())
        let store = CopilotStore(link: link, defaults: defaults, cacheURL: url)
        let workspace = CopilotSync.Workspace(id: UUID(), name: "one")
        let prompt = try #require(CompanionInteractivePrompt(kind: .agentApproval, title: "Permission", detail: "", options: ["Allow", "Reject"],
                                                             expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970))
        link.onCopilotState?(CopilotSync.State(workspaces: [workspace], prompts: [prompt]))
        #expect(store.state.workspaces == [workspace])
        #expect(store.state.prompts == [prompt])

        let offline = CopilotStore(link: MirrorModel(receiver: FrameReceiver()), defaults: defaults, cacheURL: url)
        #expect(offline.state.workspaces == [workspace])
        #expect(offline.selectedWorkspaceID == workspace.id)
        #expect(!offline.isConnected)
        #expect(offline.state.prompts == nil)
    }

    @Test("Incremental state deltas apply cleanly and per-section inspector patches preserve unchanged lists (#556)")
    func deltaStateAndPerSectionInspector() {
        let (store, link, _) = makeStore()
        let logID = UUID()
        let first = CopilotSync.Workspace(id: UUID(), name: "one", hasRepository: true)
        let second = CopilotSync.Workspace(id: UUID(), name: "two", badgeCount: 0, hasRepository: true)
        let initial = CopilotSync.State(
            workspaces: [first, second],
            sidebar: [.workspace(first.id), .workspace(second.id)],
            cockpitWorkspaceID: first.id,
            revision: 1,
            stateLogID: logID
        )
        link.onCopilotState?(initial)
        #expect(store.state.workspaces == [first, second])

        let updatedSecond = CopilotSync.Workspace(id: second.id, name: "two", badgeCount: 4, hasRepository: true)
        let target = CopilotSync.State(
            workspaces: [first, updatedSecond],
            sidebar: initial.sidebar,
            cockpitWorkspaceID: first.id,
            revision: 2,
            stateLogID: logID
        )
        let delta = CopilotSync.State.makeDelta(
            from: initial,
            to: target,
            baseRevision: 1,
            nextRevision: 2,
            stateLogID: logID
        )
        link.onCopilotState?(delta)
        #expect(store.state.workspaces == [first, updatedSecond])
        #expect(store.state.revision == 2)

        // Per-section inspector patch updates only tasks (formatting raw createdAt locally)
        // while keeping actions intact.
        store.selectWorkspace(first.id)
        let actionsListing = CopilotSync.Listing<CopilotSync.ActionRun>(rows: [
            .init(id: 10, name: "CI", title: "build", branch: "main", status: "completed",
                  conclusion: "success", duration: "2m", elapsed: "1m ago", url: "https://example.com/10", actor: "joe")
        ], hasLoaded: true)
        link.onCopilotInspector?(CopilotSync.Inspector(
            workspaceID: first.id,
            repositoryName: "made",
            actions: actionsListing
        ))
        let createdEpoch = Date().addingTimeInterval(-3_600).timeIntervalSince1970
        let tasksPatch = CopilotSync.Inspector(
            workspaceID: first.id,
            repositoryName: "made",
            tasks: .init(rows: [
                .init(number: 556, title: "Delta sync", url: "https://example.com/556",
                      assignees: ["joe"], age: "", createdAt: createdEpoch)
            ], hasLoaded: true),
            sections: [.tasks]
        )
        link.onCopilotInspector?(tasksPatch)
        #expect(store.currentInspector?.actions == actionsListing)
        #expect(store.currentInspector?.tasks.rows.first?.number == 556)
        #expect(store.currentInspector?.tasks.rows.first?.age.isEmpty == false)
    }

    @Test("CopilotLaunchPrewarmer gates link startup on protected data availability (#560)")
    func launchPrewarmerRespectsProtectedData() {
        @MainActor final class Flag { var value = false }
        let center = NotificationCenter()
        let unlocked = Flag()
        var startCount = 0
        let prewarmer = CopilotLaunchPrewarmer(
            isProtectedDataAvailable: { unlocked.value },
            notificationCenter: center,
            startLink: { startCount += 1 }
        )

        prewarmer.startIfAllowed()
        #expect(startCount == 0)
        #expect(!prewarmer.didStart)

        unlocked.value = true
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(startCount == 1)
        #expect(prewarmer.didStart)

        // Subsequent calls are idempotent.
        prewarmer.startIfAllowed()
        #expect(startCount == 1)
    }
}

@Suite("Copilot pane geometry")
@MainActor
struct CopilotPaneLayoutTests {
    @Test("The glass header keeps the close target inside both collapsed orientations")
    func closeTarget() throws {
        let pane = CopilotPaneView()
        let id = UUID()
        let strip = CopilotPaneView.collapsedLength
        for size in [CGSize(width: 320, height: 480), CGSize(width: strip, height: 480),
                     CGSize(width: 320, height: strip), CGSize(width: 320, height: 480)] {
            let model = CopilotSync.Pane(id: id, kind: .terminal, title: "Terminal", isCollapsed: size.width == strip || size.height == strip)
            pane.frame = CGRect(origin: .zero, size: size)
            pane.configure(pane: model, job: nil, isSelected: true, canClose: true, isOffline: false)
            pane.layoutIfNeeded()
            let header = try #require(pane.subviews.compactMap { $0 as? UIVisualEffectView }.first)
            let close = try #require(header.contentView.subviews.compactMap { $0 as? UIButton }.first)
            let target = close.convert(close.bounds, to: pane)
            #expect(pane.bounds.contains(target))
            #expect(target.width >= 44 && target.height >= 44)
            #expect(!close.isHidden)
        }
    }
}
