import XCTest

/// fastlane snapshot UI tests for Copilot (iPad).
///
/// Runs against demo mode (`-demoMode YES`), which seeds representative
/// workspaces, inbox jobs and inspector lists with no Pilot on the network.
@MainActor
final class CopilotUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        setupSnapshot(app)
        app.launchArguments += ["-demoMode", "YES"]
        app.launch()
        return app
    }

    func testSnapshots() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch()
        XCTAssertTrue(app.staticTexts["Agent Chat"].firstMatch.waitForExistence(timeout: 5))
        snapshot("01-Workspace")

        app.segmentedControls["kneeboard.sidebar.mode"].buttons.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["Waiting for Input"].waitForExistence(timeout: 3))
        snapshot("02-Inbox")

        app.segmentedControls["kneeboard.inspector.tabs"].buttons["PRs"].tap()
        XCTAssertTrue(app.staticTexts["feat(kneeboard): native workspace replica"].waitForExistence(timeout: 3))
        snapshot("03-PullRequests")
    }

    /// The sidebar and inspector are Copilot's own columns: each hides and
    /// returns without the other.
    func testSidebarAndInspectorToggleIndependently() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch()
        let inspector = app.segmentedControls["kneeboard.inspector.tabs"]
        let sidebar = app.segmentedControls["kneeboard.sidebar.mode"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        XCTAssertTrue(sidebar.exists)

        app.buttons["kneeboard.inspector.toggle"].tap()
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 3))
        XCTAssertTrue(sidebar.exists, "Hiding the inspector leaves the sidebar alone")

        app.buttons["kneeboard.inspector.toggle"].tap()
        XCTAssertTrue(inspector.waitForExistence(timeout: 3))
    }

    /// Display policy: every orientation keeps the workspace usable.
    func testWorkspaceRemainsUsableAcrossRotation() throws {
        let app = launch()
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(app.staticTexts["Agent Chat"].firstMatch.waitForExistence(timeout: 3))
            XCTAssertTrue(app.buttons["kneeboard.inspector.toggle"].waitForExistence(timeout: 3))
        }
    }
}
