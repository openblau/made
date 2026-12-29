import Foundation
import XCTest

@testable import Walkie

/// The Copilot replica codec: roundtrips, the bounds a hostile peer cannot
/// exceed, and the FrameLink packets that carry it.
final class CopilotSyncTests: XCTestCase {
    private let workspaceID = UUID()
    private let paneID = UUID()

    private func makeState() -> CopilotSync.State {
        let workspace = CopilotSync.Workspace(
            id: workspaceID, name: "made", isPinned: true, branch: "main", badgeCount: 2, openTaskCount: 14,
            hasRepository: true, axis: .horizontal,
            panes: [.init(id: paneID, kind: .terminal, title: "Terminal", detail: "~/made", sizeFraction: 0.5)],
            selectedPaneID: paneID
        )
        return CopilotSync.State(
            workspaces: [workspace],
            sidebar: [.group(.init(id: UUID(), name: "Web", workspaceIDs: [workspaceID]))],
            jobs: [.init(paneID: paneID, workspaceID: workspaceID, title: "Terminal", agentName: "Claude",
                         state: .waiting, blocker: "Needs approval", since: 1_800_000_000)],
            cockpitWorkspaceID: workspaceID
        )
    }

    func testStateRoundtripsThroughFrameProtocol() {
        let state = makeState()
        let packet = FrameProtocol.decode(FrameProtocol.encode(.kneeboardState(state)))
        XCTAssertEqual(packet, .kneeboardState(state))
        XCTAssertEqual(state.attentionCount, 1)
    }

    func testInspectorRoundtripsThroughFrameProtocol() {
        let inspector = CopilotSync.Inspector(
            workspaceID: workspaceID, repositoryName: "made",
            actions: .init(rows: [.init(id: 1, name: "CI", title: "fix", branch: "main", status: "completed",
                                        conclusion: "success", duration: "1m", elapsed: "now", url: "https://github.com/a/b", actor: "joe")],
                           hasLoaded: true),
            tasks: .init(rows: [.init(number: 7, title: "Bug", url: "https://github.com/a/b/issues/7", assignees: ["joe"], age: "1d ago")]),
            pullRequests: .init(error: "gh is not signed in")
        )
        XCTAssertEqual(FrameProtocol.decode(FrameProtocol.encode(.kneeboardInspector(inspector))), .kneeboardInspector(inspector))
    }

    func testEveryCommandRoundtrips() {
        let commands: [CopilotSync.Command] = [
            .setMirroring(false), .subscribeInspector(workspaceID: workspaceID, tab: .tasks),
            .subscribeInspector(workspaceID: nil, tab: .usage), .refreshInspector, .requestFullState,
            .markJobSeen(paneID: paneID),
            .setPinned(workspaceID: workspaceID, isPinned: true), .renameWorkspace(workspaceID: workspaceID, name: "site"),
            .addPane(workspaceID: workspaceID, kind: .agentChat), .closePane(workspaceID: workspaceID, paneID: paneID),
            .sendIssuePrompt(workspaceID: workspaceID, issueNumber: 431),
        ]
        for command in commands {
            XCTAssertEqual(FrameProtocol.decode(FrameProtocol.encode(.kneeboardCommand(command))), .kneeboardCommand(command))
        }
    }

    func testInitializersClampWhatPilotSends() {
        let long = String(repeating: "x", count: 5_000)
        let workspace = CopilotSync.Workspace(
            id: workspaceID, name: long, badgeCount: -4, openTaskCount: 1_000_000,
            panes: (0..<100).map { _ in .init(id: UUID(), kind: .terminal, title: long, detail: long, sizeFraction: 7) }
        )
        XCTAssertEqual(workspace.name.count, CopilotSync.maxNameLength)
        XCTAssertEqual(workspace.badgeCount, 0)
        XCTAssertEqual(workspace.openTaskCount, 9_999)
        XCTAssertEqual(workspace.panes.count, CopilotSync.maxPanesPerWorkspace)
        XCTAssertEqual(workspace.panes[0].detail?.count, CopilotSync.maxDetailLength)
        XCTAssertEqual(workspace.panes[0].sizeFraction, 1)
        XCTAssertNil(CopilotSync.Pane(id: UUID(), kind: .terminal, title: "t", sizeFraction: .nan).sizeFraction)
    }

    /// A peer that skips the clamping initializers is rejected, not trimmed.
    func testDecoderRejectsOutOfBoundsState() throws {
        let valid = try XCTUnwrap(CopilotSync.encode(makeState()))
        XCTAssertNotNil(CopilotSync.decodeState(valid))

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        var workspaces = try XCTUnwrap(object["workspaces"] as? [[String: Any]])
        workspaces[0]["name"] = String(repeating: "x", count: CopilotSync.maxNameLength + 1)
        object["workspaces"] = workspaces
        XCTAssertNil(CopilotSync.decodeState(try JSONSerialization.data(withJSONObject: object)))

        workspaces[0]["name"] = "made"
        workspaces[0]["badgeCount"] = -1
        object["workspaces"] = workspaces
        XCTAssertNil(CopilotSync.decodeState(try JSONSerialization.data(withJSONObject: object)))

        workspaces[0]["badgeCount"] = 0
        object["workspaces"] = Array(repeating: workspaces[0], count: CopilotSync.maxWorkspaces + 1)
        XCTAssertNil(CopilotSync.decodeState(try JSONSerialization.data(withJSONObject: object)))

        object["workspaces"] = workspaces
        object["version"] = CopilotSync.State.schemaVersion + 1
        XCTAssertNil(CopilotSync.decodeState(try JSONSerialization.data(withJSONObject: object)))
    }

    func testDecoderRejectsOversizedAndMalformedPayloads() {
        XCTAssertNil(CopilotSync.decodeState(Data()))
        XCTAssertNil(CopilotSync.decodeState(Data(repeating: 0x20, count: CopilotSync.maxStateBytes + 1)))
        XCTAssertNil(CopilotSync.decodeCommand(Data("{\"deleteEverything\":{}}".utf8)))
        XCTAssertNil(FrameProtocol.decode(Data([14]) + Data(repeating: 0x7B, count: CopilotSync.maxCommandBytes + 1)))
    }

    func testOutOfBoundsCommandsAreNeitherSentNorAccepted() throws {
        let long = String(repeating: "n", count: CopilotSync.maxNameLength + 1)
        XCTAssertNil(CopilotSync.encode(.renameWorkspace(workspaceID: workspaceID, name: long)))
        XCTAssertNil(CopilotSync.encode(.renameWorkspace(workspaceID: workspaceID, name: "")))
        XCTAssertNil(CopilotSync.encode(.addPane(workspaceID: workspaceID, kind: .browser)))
        XCTAssertNil(CopilotSync.encode(.sendIssuePrompt(workspaceID: workspaceID, issueNumber: 0)))
        XCTAssertTrue(FrameProtocol.encode(.kneeboardCommand(.addPane(workspaceID: workspaceID, kind: .device))).isEmpty)

        // The same commands, hand-encoded by a peer that ignores the rules.
        let forged = try JSONEncoder().encode(CopilotSync.Command.sendIssuePrompt(workspaceID: workspaceID, issueNumber: 1))
        let text = try XCTUnwrap(String(data: forged, encoding: .utf8))
            .replacingOccurrences(of: "\"issueNumber\":1", with: "\"issueNumber\":-5")
        XCTAssertTrue(text.contains("-5"))
        XCTAssertNil(CopilotSync.decodeCommand(Data(text.utf8)))
    }

    /// A newer Pilot's pane kind still appears, as a placeholder.
    func testUnknownPaneKindDecodesAsOther() throws {
        let data = try XCTUnwrap(CopilotSync.encode(makeState()))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8)).replacingOccurrences(of: "\"terminal\"", with: "\"hologram\"")
        let state = try XCTUnwrap(CopilotSync.decodeState(Data(text.utf8)))
        XCTAssertEqual(state.workspaces[0].panes[0].kind, .other)
    }

    func testStateDeltaEncodesSmallSingleFieldUpdateAndAppliesCleanly() throws {
        let logID = UUID()
        let workspaces = (0..<20).map { index in
            CopilotSync.Workspace(
                id: UUID(),
                name: "project-\(index)",
                isPinned: index == 0,
                branch: "main",
                badgeCount: 0,
                openTaskCount: index,
                hasRepository: true,
                panes: [
                    .init(id: UUID(), kind: .terminal, title: "Terminal", detail: "~/Developer/project-\(index)")
                ]
            )
        }
        let base = CopilotSync.State(
            workspaces: workspaces,
            sidebar: workspaces.dropFirst().map { .workspace($0.id) },
            jobs: [],
            cockpitWorkspaceID: workspaces.first?.id,
            revision: 1,
            stateLogID: logID
        )
        var updatedWorkspaces = workspaces
        updatedWorkspaces[5] = CopilotSync.Workspace(
            id: workspaces[5].id,
            name: workspaces[5].name,
            isPinned: false,
            branch: "feat/delta",
            badgeCount: 3,
            openTaskCount: 5,
            hasRepository: true,
            panes: workspaces[5].panes
        )
        let target = CopilotSync.State(
            workspaces: updatedWorkspaces,
            sidebar: base.sidebar,
            jobs: [],
            cockpitWorkspaceID: workspaces.first?.id,
            revision: 2,
            stateLogID: logID
        )

        let delta = CopilotSync.State.makeDelta(
            from: base,
            to: target,
            baseRevision: 1,
            nextRevision: 2,
            stateLogID: logID
        )
        let deltaData = try XCTUnwrap(CopilotSync.encode(delta))
        XCTAssertLessThanOrEqual(deltaData.count, 1_536, "single-workspace delta must stay <= 1.5 KiB")

        let decodedDelta = try XCTUnwrap(CopilotSync.decodeState(deltaData))
        let merged = try XCTUnwrap(base.applying(decodedDelta))
        XCTAssertEqual(merged, target)

        // Mismatched base revision or session log returns nil so Copilot requests a full state.
        let wrongLogDelta = CopilotSync.State.makeDelta(
            from: base,
            to: target,
            baseRevision: 1,
            nextRevision: 2,
            stateLogID: UUID()
        )
        XCTAssertNil(base.applying(wrongLogDelta))
        let skippedRevDelta = CopilotSync.State.makeDelta(
            from: base,
            to: target,
            baseRevision: 2,
            nextRevision: 3,
            stateLogID: logID
        )
        XCTAssertNil(base.applying(skippedRevDelta))
    }

    func testInspectorPerSectionUpdateMergesWithoutResendingOtherLists() throws {
        let initial = CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: "made",
            actions: .init(rows: [
                .init(id: 1, name: "CI", title: "initial", branch: "main", status: "completed",
                      conclusion: "success", duration: "1m", elapsed: "1m ago", url: "https://example.com/1", actor: "joe")
            ], hasLoaded: true),
            tasks: .init(rows: [
                .init(number: 556, title: "Delta sync", url: "https://example.com/556",
                      assignees: ["joe"], age: "2m ago", createdAt: 1_800_000_000)
            ], hasLoaded: true),
            pullRequests: .init(rows: [
                .init(number: 99, title: "Perf PR", url: "https://example.com/99",
                      state: "OPEN", isDraft: false, author: "joe", branch: "perf", elapsed: "5m ago")
            ], hasLoaded: true)
        )
        let actionsOnlyPatch = CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: "made",
            actions: .init(rows: [
                .init(id: 2, name: "CI", title: "updated", branch: "main", status: "in_progress",
                      conclusion: "", duration: "10s", elapsed: "now", url: "https://example.com/2", actor: "joe")
            ], hasLoaded: true),
            sections: [.actions]
        )
        let wire = try XCTUnwrap(CopilotSync.encode(actionsOnlyPatch))
        let decodedPatch = try XCTUnwrap(CopilotSync.decodeInspector(wire))
        XCTAssertEqual(decodedPatch.sections, [.actions])
        XCTAssertTrue(decodedPatch.tasks.rows.isEmpty)
        XCTAssertTrue(decodedPatch.pullRequests.rows.isEmpty)

        let merged = initial.applying(decodedPatch)
        XCTAssertEqual(merged.actions.rows.map(\.id), [2])
        XCTAssertEqual(merged.tasks, initial.tasks)
        XCTAssertEqual(merged.pullRequests, initial.pullRequests)
        XCTAssertNil(merged.sections)
    }
}
