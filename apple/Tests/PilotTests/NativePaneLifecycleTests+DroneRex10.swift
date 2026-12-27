import AppKit
import Metal
import XCTest
@testable import Pilot

// Kept beside `NativePaneLifecycleTests.swift` so both files stay well below the
// SwiftLint `file_length` / `type_body_length` limits while running in the
// `unit-pilot-windows` shard (`-only-testing:PilotTests/NativePaneLifecycleTests`).
extension NativePaneLifecycleTests {
    @MainActor
    func testThreeTabSlidingStreamWindowKeepsNeighborsWarmDetachesDistantAndGatesReplaceRemote() async throws {
        // 1. Pure window computation across 5 workspaces: [active - 1, active, active + 1].
        let ids = (0 ..< 5).map { _ in UUID() }
        let activeWindow = TerminalStreamWindow.compute(
            orderedWorkspaceIDs: ids,
            activeWorkspaceID: ids[2],
            isWindowActive: true
        )
        XCTAssertEqual(activeWindow.tier(for: ids[0]), .dormant)
        XCTAssertEqual(activeWindow.tier(for: ids[1]), .warm)
        XCTAssertEqual(activeWindow.tier(for: ids[2]), .active)
        XCTAssertEqual(activeWindow.tier(for: ids[3]), .warm)
        XCTAssertEqual(activeWindow.tier(for: ids[4]), .dormant)

        let occludedWindow = TerminalStreamWindow.compute(
            orderedWorkspaceIDs: ids,
            activeWorkspaceID: ids[2],
            isWindowActive: false
        )
        XCTAssertTrue(occludedWindow.activeWorkspaceIDs.isEmpty)
        XCTAssertEqual(occludedWindow.warmWorkspaceIDs, Set([ids[1], ids[2], ids[3]]))

        // 2. PilotPaneControllerCache + DroneTerminalViewController warm vs dormant lifecycle.
        let droneID = UUID()
        let remoteID = UUID()
        let client = WindowRex10FakeClient(droneID: droneID, remoteID: remoteID)
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID, remoteSessionID: remoteID))
        let cache = PilotPaneControllerCache()
        let controller = try XCTUnwrap(
            cache.controller(for: pane, rootPath: nil) { pane, _ in
                DroneTerminalViewController(pane: pane, provider: provider)
            } as? DroneTerminalViewController
        )
        defer { cache.closeAll() }

        cache.applyStreamWindow(activePaneIDs: [pane.id], warmPaneIDs: [])
        controller.updatePresentation(isActive: true, isSelected: true)
        let connectDeadline = ContinuousClock.now + .seconds(3)
        while client.attachCount < 1, ContinuousClock.now < connectDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.attachCount, 1)
        XCTAssertEqual(client.detachCount, 0)

        // Switching to an adjacent tab keeps the Drone pane warm (0 detach RPCs).
        cache.applyStreamWindow(activePaneIDs: [], warmPaneIDs: [pane.id])
        controller.updatePresentation(isActive: false, isSelected: false)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(client.detachCount, 0, "Adjacent neighbor tab must stay warm without detaching")

        // Switching back from warm neighbor is 0-RTT (no second `.attach` RPC).
        cache.applyStreamWindow(activePaneIDs: [pane.id], warmPaneIDs: [])
        controller.updatePresentation(isActive: true, isSelected: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(client.attachCount, 1, "Returning from warm neighbor tab must be 0-RTT")
        XCTAssertEqual(client.detachCount, 0)

        // Switching 2 tabs away moves pane to dormant and cleanly detaches upstream.
        cache.applyStreamWindow(activePaneIDs: [], warmPaneIDs: [])
        controller.updatePresentation(isActive: false, isSelected: false)
        let detachDeadline = ContinuousClock.now + .seconds(3)
        while client.detachCount < 1, ContinuousClock.now < detachDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.detachCount, 1, "Distant tab outside [active-1, active+1] must detach cleanly")

        // 3. `TerminalSessionProvider.replaceRemote` only auto-restores panes in the demand window.
        let firstClient = WindowRex10FakeClient(droneID: droneID, remoteID: UUID())
        let replacementClient = WindowRex10FakeClient(droneID: droneID, remoteID: UUID())
        let slot = WindowRex10ClientSlot(client: firstClient)
        let gatedProvider = TerminalSessionProvider { _ in slot.client }

        let inWindowPane = Pane(
            kind: .terminal,
            terminalDestination: .drone(droneID: droneID, remoteSessionID: UUID())
        )
        let distantPane = Pane(
            kind: .terminal,
            terminalDestination: .drone(droneID: droneID, remoteSessionID: UUID())
        )
        _ = gatedProvider.session(for: inWindowPane)
        _ = gatedProvider.session(for: distantPane)
        gatedProvider.updateDemandWindow(paneIDs: [inWindowPane.id])

        slot.client = replacementClient
        NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: droneID)
        let restoreDeadline = ContinuousClock.now + .seconds(3)
        while replacementClient.attachedSessionIDs.isEmpty, ContinuousClock.now < restoreDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))
        let expectedInWindowRemoteID = try XCTUnwrap(inWindowPane.terminalDestination.remoteSessionID)
        XCTAssertEqual(
            replacementClient.attachedSessionIDs,
            [expectedInWindowRemoteID],
            "replaceRemote must only auto-restore panes inside the active 3-tab demand window"
        )
    }

    @MainActor
    func testGhosttyConfigCacheMultiDisplaySyncRenderPolicyOcclusionAndViewportReadText() throws {
        // 1. SurfaceRenderPolicy occlusion & deferred style update gating.
        XCTAssertTrue(SurfaceRenderPolicy.shouldRenderMetal(
            isPresentationActive: true,
            isPreConnectHidden: false,
            isWindowOccludedVisible: true
        ))
        XCTAssertFalse(SurfaceRenderPolicy.shouldRenderMetal(
            isPresentationActive: true,
            isPreConnectHidden: true,
            isWindowOccludedVisible: true
        ))
        XCTAssertFalse(SurfaceRenderPolicy.shouldRenderMetal(
            isPresentationActive: false,
            isPreConnectHidden: false,
            isWindowOccludedVisible: true
        ))
        XCTAssertTrue(SurfaceRenderPolicy.shouldDeferStyleUpdate(
            isInitial: false,
            isPresentationActive: false,
            isHidden: false,
            isPreConnectHidden: false,
            isWindowOccludedVisible: true
        ))
        XCTAssertFalse(SurfaceRenderPolicy.shouldDeferStyleUpdate(
            isInitial: true,
            isPresentationActive: false,
            isHidden: true,
            isPreConnectHidden: true,
            isWindowOccludedVisible: false
        ))

        guard MTLCreateSystemDefaultDevice() != nil, let app = GhosttyRuntime.shared.app else {
            return
        }

        // 2. GhosttyRuntime caches finalized ghostty_config_t per (roundedFontSizeTenths, dark).
        let runtime = GhosttyRuntime.shared
        let baselineBuilds = runtime.configCacheBuildCount
        let dark13A = runtime.cachedSurfaceConfig(fontSize: 13.02, dark: true)
        let dark13B = runtime.cachedSurfaceConfig(fontSize: 13.04, dark: true)
        XCTAssertNotNil(dark13A)
        XCTAssertEqual(dark13A, dark13B)
        let buildsAfterFirst = runtime.configCacheBuildCount
        XCTAssertLessThanOrEqual(buildsAfterFirst - baselineBuilds, 1)

        // Repeated lookups for cached key perform 0 additional builds / temp `.conf` disk writes.
        for _ in 0 ..< 10 {
            XCTAssertEqual(runtime.cachedSurfaceConfig(fontSize: 13.0, dark: true), dark13A)
        }
        XCTAssertEqual(runtime.configCacheBuildCount, buildsAfterFirst)

        let light13 = runtime.cachedSurfaceConfig(fontSize: 13.0, dark: false)
        XCTAssertNotNil(light13)
        XCTAssertNotEqual(light13, dark13A)
        let dark15 = runtime.cachedSurfaceConfig(fontSize: 15.0, dark: true)
        XCTAssertNotNil(dark15)
        XCTAssertNotEqual(dark15, dark13A)

        // 3. Live GhosttyMetalView display ID sync, pre-connect occlusion, deferred style,
        // and bounded ghostty_surface_read_text viewport capture.
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID(), name: "mini"))
        let view = GhosttyMetalView(app: app, pane: pane, remoteCommand: "/bin/cat")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer {
            view.dispose()
            window.close()
        }

        let surface = try XCTUnwrap(view.surface)
        var appliedDisplayIDs: [CGDirectDisplayID] = []
        view.renderState.onDisplayIDApplied = { appliedDisplayIDs.append($0) }
        view.renderState.lastAppliedDisplayID = nil
        view.syncDisplayIDIfNeeded(surface: surface)
        if window.screen != nil || NSScreen.main != nil {
            XCTAssertFalse(appliedDisplayIDs.isEmpty, "Expected ghostty_surface_set_display_id on screen attach")
        }

        view.setSurfaceRenderVisible(false)
        XCTAssertTrue(view.renderState.isPreConnectHidden)
        view.setSurfaceRenderVisible(true)
        XCTAssertFalse(view.renderState.isPreConnectHidden)

        // Unified viewport read executes ghostty_surface_read_text + ghostty_surface_free_text safely.
        let viewportText = view.readVisibleViewportText(maxBytes: 1_024)
        XCTAssertNotNil(viewportText)
        XCTAssertLessThanOrEqual(viewportText?.utf8.count ?? 0, 1_024)
    }
}

private final class WindowRex10ClientSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: WindowRex10FakeClient
    var client: WindowRex10FakeClient {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    init(client: WindowRex10FakeClient) { stored = client }
}

private final class WindowRex10FakeClient: DroneTerminalClient, @unchecked Sendable {
    let droneID: UUID
    let supportsTerminalV2 = true
    private let remoteID: UUID
    private let lock = NSLock()
    private var storedAttachCount = 0
    private var storedDetachCount = 0
    private var storedAttachedSessionIDs: [UUID] = []

    var attachCount: Int { lock.withLock { storedAttachCount } }
    var detachCount: Int { lock.withLock { storedDetachCount } }
    var attachedSessionIDs: [UUID] { lock.withLock { storedAttachedSessionIDs } }

    init(droneID: UUID, remoteID: UUID) {
        self.droneID = droneID
        self.remoteID = remoteID
    }

    func createTerminal(workingDirectory: String?, generation: UInt64, requestID: UUID) async throws -> UUID {
        remoteID
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {
        _ = try await attachTerminal(reference, after: .zero, initialSize: nil, resyncIfGapped: false)
    }

    func attachTerminal(
        _ reference: DroneTerminalSessionReference,
        after cursor: DroneTerminalCursor,
        initialSize: DroneResizeBody?,
        resyncIfGapped: Bool
    ) async throws -> DroneAttachedBody? {
        lock.withLock {
            storedAttachCount += 1
            storedAttachedSessionIDs.append(reference.sessionID)
        }
        return DroneAttachedBody(
            cursor: DroneAttachedBody.Cursor(sequence: cursor.sequence, offset: cursor.offset),
            didResync: false,
            droppedBytes: 0,
            columns: initialSize?.columns ?? 80,
            rows: initialSize?.rows ?? 24,
            xpixel: initialSize?.xpixel,
            ypixel: initialSize?.ypixel
        )
    }

    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {}
    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity { .idle }
    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? { nil }
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {}
    func interrupt(_ reference: DroneTerminalSessionReference) async throws {}
    func detach(_ reference: DroneTerminalSessionReference) async throws {
        lock.withLock { storedDetachCount += 1 }
    }
    func close(_ reference: DroneTerminalSessionReference) async throws {}
    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {}
}
