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
            .subscribeInspector(workspaceID: nil, tab: .usage), .refreshInspector, .markJobSeen(paneID: paneID),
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
}
