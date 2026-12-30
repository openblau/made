import Foundation
import SwiftData
import Testing
@testable import Pilot

@Suite("Walkie workspace sync", .serialized)
@MainActor
struct WalkieWorkspaceSyncTests {
    @Test("Saved computers appear as pinned Remote Desktop tabs without changing workspace summaries")
    func remoteTabsArePublished() throws {
        try withStore { store, workspaces, connections in
            let localSummaries = store.summaries
            store.selectedRemoteConnectionID = connections[1].id
            let published = store.syncSummaries
            let remote = try #require(published.first)

            #expect(remote.id == WorkspaceStore.remoteDesktopWorkspaceID)
            #expect(remote.name == "Remote Desktop")
            #expect(remote.isPinned)
            #expect(remote.tabs.map(\.id) == connections.map(\.id))
            #expect(remote.tabs.map(\.title) == ["Mini01", "mini02.local"])
            #expect(remote.tabs.allSatisfy { $0.systemImageName == "display" })
            #expect(remote.selectedTabID == connections[1].id)
            #expect(Array(published.dropFirst()) == localSummaries)
            #expect(store.summaries == localSummaries)
            #expect(store.selectedSyncWorkspaceID == workspaces[0].id)
            #expect(store.workspaces.allSatisfy { $0.id != WorkspaceStore.remoteDesktopWorkspaceID })
        }
    }

    @Test("Remote tab selection enters Remote Desktop and returning to a workspace restores local sync selection")
    func remoteAndLocalSelectionStayInSync() throws {
        try withStore { store, workspaces, connections in
            store.enterNotesMode()
            #expect(store.selectRemoteDesktopTab(connections[1].id))
            #expect(store.isRemoteDesktopMode)
            #expect(!store.isNotesMode)
            #expect(store.selectedRemoteConnectionID == connections[1].id)
            #expect(store.selectedWorkspaceID == workspaces[0].id)
            #expect(store.selectedSyncWorkspaceID == WorkspaceStore.remoteDesktopWorkspaceID)
            #expect(store.syncSummaries.first?.selectedTabID == connections[1].id)

            store.selectWorkspace(workspaces[1].id)
            #expect(!store.isRemoteDesktopMode)
            #expect(store.isWorkspaceDetailVisible)
            #expect(store.selectedSyncWorkspaceID == workspaces[1].id)
            #expect(store.syncSummaries.first?.selectedTabID == connections[1].id)
        }
    }

    @Test("Stale remote tab IDs leave both the workspace and remote selection unchanged")
    func staleRemoteSelectionIsRejected() throws {
        try withStore { store, workspaces, connections in
            store.selectedRemoteConnectionID = connections[0].id
            #expect(!store.selectRemoteDesktopTab(UUID()))
            #expect(store.selectedWorkspaceID == workspaces[0].id)
            #expect(store.selectedRemoteConnectionID == connections[0].id)
            #expect(!store.isRemoteDesktopMode)
            #expect(store.selectedSyncWorkspaceID == workspaces[0].id)

            #expect(store.selectRemoteDesktopTab(connections[1].id))
            #expect(!store.selectRemoteDesktopTab(UUID()))
            #expect(store.isRemoteDesktopMode)
            #expect(store.selectedRemoteConnectionID == connections[1].id)
            #expect(store.selectedSyncWorkspaceID == WorkspaceStore.remoteDesktopWorkspaceID)
        }
    }

    @Test("An empty Remote Desktop row appears only while its global mode is active")
    func emptyRemoteDesktopOnlyAppearsWhenActive() throws {
        try withStore(includeConnections: false) { store, workspaces, _ in
            #expect(store.syncSummaries == store.summaries)
            #expect(store.selectedSyncWorkspaceID == workspaces[0].id)

            store.enterRemoteDesktopMode()
            let remote = try #require(store.syncSummaries.first)
            #expect(remote.id == WorkspaceStore.remoteDesktopWorkspaceID)
            #expect(remote.tabs.isEmpty)
            #expect(remote.selectedTabID == nil)
            #expect(store.selectedSyncWorkspaceID == WorkspaceStore.remoteDesktopWorkspaceID)

            store.selectWorkspace(workspaces[0].id)
            #expect(store.syncSummaries == store.summaries)
            #expect(store.selectedSyncWorkspaceID == workspaces[0].id)
        }
    }

    @Test("Walkie detail snapshots reflect workspace panes and strip ANSI escapes with bounds")
    func detailSnapshotAndTerminalBounds() throws {
        try withStore { store, workspaces, connections in
            let workspace = workspaces[0]
            let chatPane = Pane(kind: .agentChat, sortOrder: 1)
            let browserPane = Pane(kind: .browser, sortOrder: 2)
            browserPane.browserState?.urlText = "https://example.com/docs"
            browserPane.browserState?.title = "Example Docs"
            workspace.panes.append(chatPane)
            workspace.panes.append(browserPane)
            workspace.selectedPaneID = chatPane.id

            let detail = try #require(store.walkieDetailSnapshot(for: workspace.id))
            #expect(detail.workspaceID == workspace.id)
            #expect(detail.workspaceName == "Alpha")
            #expect(detail.selectedPaneID == chatPane.id)
            #expect(detail.panes.map(\.kind) == [.terminal, .agentChat, .browser])
            #expect(detail.panes[2].urlString == "https://example.com/docs")
            #expect(detail.panes[2].subtitle == "Example Docs")

            let remoteDetail = try #require(store.walkieDetailSnapshot(for: WorkspaceStore.remoteDesktopWorkspaceID))
            #expect(remoteDetail.panes.map(\.id) == connections.map(\.id))
            #expect(remoteDetail.panes.allSatisfy { $0.kind == .remoteDesktop })

            let noisy = "\u{1B}[32m$ echo ok\u{1B}[0m   \r\nok\n\n\n"
            let cleaned = WalkiePaneSnapshotBuilder.boundedTerminalText(noisy, maxLines: 10, maxBytes: 128)
            #expect(cleaned == "$ echo ok\nok")
        }
    }

    @Test("Single-pane Walkie detail extraction scrapes only the focused pane and emits minimal pane deltas (#556)")
    func singlePaneFocusedExtractionAndDelta() throws {
        try withStore { _, workspaces, _ in
            let workspace = workspaces[0]
            let extraTerminals = (1...5).map { Pane(kind: .terminal, sortOrder: $0) }
            workspace.panes.append(contentsOf: extraTerminals)
            let focusedPane = extraTerminals[2]

            var scrapedPaneIDs: [UUID] = []
            let capture = WalkiePaneSnapshotBuilder.captureForDetail(
                for: workspace,
                focusedPaneID: focusedPane.id,
                terminalContents: { pane in
                    scrapedPaneIDs.append(pane.id)
                    return "\u{1B}[31mfocused output\u{1B}[0m"
                }
            )
            #expect(scrapedPaneIDs == [focusedPane.id], "non-focused terminal panes must never be scraped")

            let snapshot = WalkiePaneSnapshotBuilder.materialize(capture)
            #expect(snapshot.panes.count == workspace.panes.count)
            for pane in snapshot.panes {
                if pane.id == focusedPane.id {
                    #expect(pane.terminalText == "focused output")
                } else {
                    #expect(pane.terminalText == nil)
                }
            }

            // Unchanged snapshot emits nothing.
            #expect(WalkiePaneSnapshotBuilder.diffDetailSnapshot(from: snapshot, to: snapshot, force: false) == nil)

            // Updating only the focused pane emits a single-pane delta instead of all 6 panes.
            let nextCapture = WalkiePaneSnapshotBuilder.captureForDetail(
                for: workspace,
                focusedPaneID: focusedPane.id,
                terminalContents: { _ in "second line" }
            )
            let nextSnapshot = WalkiePaneSnapshotBuilder.materialize(nextCapture)
            let delta = try #require(
                WalkiePaneSnapshotBuilder.diffDetailSnapshot(from: snapshot, to: nextSnapshot, force: false)
            )
            #expect(delta.isDelta == true)
            #expect(delta.panes.count == 1)
            #expect(delta.panes.first?.id == focusedPane.id)
            #expect(delta.panes.first?.terminalText == "second line")
        }
    }

    private func withStore(
        includeConnections: Bool = true,
        _ body: (WorkspaceStore, [Workspace], [RemoteDesktopConnection]) throws -> Void
    ) throws {
        let defaults = UserDefaults.standard
        let keys = [
            "selectedWorkspaceID", "selectedRemoteConnectionID", "selectedNoteID",
            "notesMode", "remoteDesktopMode", "dockerMode", "agenticUseMode",
        ]
        let originalValues = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, originalValues) {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        let schema = Schema([
            Workspace.self, Pane.self, BrowserState.self, EditorState.self,
            Note.self, RemoteDesktopConnection.self, ExtensionWorkspaceLink.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let workspaces = [Workspace(name: "Alpha"), Workspace(name: "Beta")]
        workspaces[1].isPinned = true
        for workspace in workspaces { container.mainContext.insert(workspace) }
        let connections = includeConnections ? [
            RemoteDesktopConnection(host: "mini01.local", nickname: " Mini01 ", sortOrder: 0),
            RemoteDesktopConnection(host: "mini02.local", sortOrder: 1),
        ] : []
        for connection in connections.reversed() { container.mainContext.insert(connection) }
        try container.mainContext.save()
        let store = WorkspaceStore(modelContext: container.mainContext)
        store.selectWorkspace(workspaces[0].id)
        store.selectedRemoteConnectionID = nil
        try body(store, workspaces, connections)
        withExtendedLifetime(container) {}
    }
}
