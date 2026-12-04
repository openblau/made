import Testing
@testable import Pilot

@Suite("Pilot window title")
@MainActor
struct PilotWindowTitleTests {
    @Test("Main surface title is only the workspace name")
    func mainSurfaceOmitsAppName() {
        let title = PilotWindowController.windowTitle(workspaceName: "made", surface: .main)
        #expect(title == "made")
        #expect(!title.contains("Pilot"))
    }

    @Test("Extension surface keeps the Extendo suffix")
    func extensionSurfaceKeepsExtendoSuffix() {
        #expect(PilotWindowController.windowTitle(workspaceName: "made", surface: .extension) == "made — Extendo")
    }
}
