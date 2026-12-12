import AVFoundation
import XCTest
@testable import Pilot

@MainActor
final class IPhoneMirroringTests: XCTestCase {
    private final class Source: IPhoneMirroringSource {
        let layer = AVSampleBufferDisplayLayer()
        var onEvent: MirroringEvent.Handler?
        var stopped = false

        func start(onEvent: @escaping MirroringEvent.Handler) async throws {
            self.onEvent = onEvent
        }

        func stop() { stopped = true }
    }

    func testOnlyTheLaunchedAppsUniqueMainWindowIsEligible() {
        let title = "Recopie de l’iPhone"
        func window(_ id: CGWindowID, pid: pid_t = 12, bundle: String = ScreenContinuity.bundleID,
                    layer: Int = 0, visible: Bool = true, name: String? = nil) -> ScreenContinuity.Candidate {
            .init(id: id, pid: pid, bundle: bundle, layer: layer, visible: visible, title: name ?? title, applicationName: title)
        }
        let other = [window(1, pid: 13), window(2, bundle: "app.blau.pilot"), window(3, layer: 1),
                     window(4, visible: false), window(5, name: "Settings")]
        XCTAssertNil(ScreenContinuity.mainWindow(in: other, pid: 12))
        XCTAssertEqual(ScreenContinuity.mainWindow(in: other + [window(6)], pid: 12), 6)
        XCTAssertNil(ScreenContinuity.mainWindow(in: [window(6), window(7)], pid: 12))
    }

    func testSizeUsesRetinaScaleAndBoundsTheSurfaceInEitherOrientation() {
        XCTAssertEqual(ScreenContinuity.captureSize(points: CGSize(width: 272, height: 602), scale: 2),
                       CGSize(width: 544, height: 1204))
        XCTAssertEqual(ScreenContinuity.captureSize(points: CGSize(width: 4000, height: 2000), scale: 2),
                       CGSize(width: 2560, height: 1280))
        XCTAssertNil(ScreenContinuity.captureSize(points: .zero, scale: 2))
        XCTAssertNil(ScreenContinuity.captureSize(points: CGSize(width: 800, height: 400), scale: .infinity))
    }

    func testMissingScreenRecordingAccessDoesNotLaunchTheApp() {
        let session = IPhoneMirroringSession(hasAccess: { false }, makeSource: {
            XCTFail("No window source should start before consent")
            return Source()
        })
        session.start()
        XCTAssertEqual(session.status, .permissionRequired)
        XCTAssertNil(session.layer)
    }

    func testRestartIgnoresStaleCallbacksAndStopDropsTheSurface() async throws {
        let first = Source()
        let second = Source()
        var sources = [first, second]
        let session = IPhoneMirroringSession(hasAccess: { true }, makeSource: { sources.removeFirst() })
        session.start()
        for _ in 0..<100 where first.onEvent == nil { await Task.yield() }
        let oldEvent = try XCTUnwrap(first.onEvent)
        session.start()
        XCTAssertTrue(first.stopped)
        for _ in 0..<100 where second.onEvent == nil { await Task.yield() }
        oldEvent(.frame)
        XCTAssertEqual(session.status, .starting)
        try XCTUnwrap(second.onEvent)(.frame)
        oldEvent(.stopped)
        XCTAssertEqual(session.status, .previewing)
        XCTAssertTrue(session.layer === second.layer)
        session.stop()
        try XCTUnwrap(second.onEvent)(.frame)
        XCTAssertEqual(session.status, .stopped)
        XCTAssertTrue(second.stopped)
        XCTAssertNil(session.layer)
    }

    func testColdLaunchCanResumeAfterATransientSuspension() async throws {
        let source = Source()
        let session = IPhoneMirroringSession(hasAccess: { true }, makeSource: { source })
        session.start()
        for _ in 0..<100 where source.onEvent == nil { await Task.yield() }
        let send = try XCTUnwrap(source.onEvent)
        send(.frame)
        send(.suspended)
        send(.frame)
        XCTAssertEqual(session.status, .previewing)
        XCTAssertTrue(session.layer === source.layer)
        XCTAssertFalse(source.stopped)
        session.stop()
    }

    func testLostWindowReleasesTheSource() async throws {
        let source = Source()
        let session = IPhoneMirroringSession(hasAccess: { true }, makeSource: { source })
        session.start()
        for _ in 0..<100 where source.onEvent == nil { await Task.yield() }
        let send = try XCTUnwrap(source.onEvent)
        send(.frame)
        send(.suspended)
        send(.stopped)
        guard case .failed = session.status else { return XCTFail("Expected a recoverable error") }
        XCTAssertTrue(source.stopped)
        XCTAssertNil(session.layer)
    }

    func testMissingFirstFrameTimesOutAndReleasesTheSource() async throws {
        let source = Source()
        let session = IPhoneMirroringSession(startupTimeout: .zero, hasAccess: { true }, makeSource: { source })
        session.start()
        for _ in 0..<100 where session.status == .starting { try await Task.sleep(for: .milliseconds(5)) }
        guard case .failed = session.status else { return XCTFail("Expected a timeout") }
        XCTAssertTrue(source.stopped)
        XCTAssertNil(session.layer)
    }

    func testPaneSuspensionStopsPreviewAndPreservesModeUntilSwitchingToUSB() async throws {
        let pane = Pane(kind: .device)
        let registry = DeviceCaptureRegistry.shared
        defer { registry.remove(paneID: pane.id) }
        let wireless = registry.wirelessSession(for: pane.id)
        let source = Source()
        let session = IPhoneMirroringSession(hasAccess: { true }, makeSource: { source })
        wireless.startMirroring(session)
        for _ in 0..<100 where source.onEvent == nil { await Task.yield() }
        try XCTUnwrap(source.onEvent)(.frame)
        let controller = DevicePaneViewController(pane: pane)
        XCTAssertEqual(pane.deviceBreadcrumbTitle, "Device / Apple / iPhone Mirroring")
        let titles = controller.toolbarActions().map(\.title)
        XCTAssertTrue(titles.contains("Stop Preview"))
        XCTAssertFalse(titles.contains("Control iPhone"))
        XCTAssertFalse(titles.contains("Record Screen"))

        registry.suspend(paneID: pane.id)
        XCTAssertTrue(source.stopped)
        XCTAssertNil(session.layer)
        XCTAssertTrue(wireless.mirroring === session)
        XCTAssertTrue(controller.toolbarActions().contains { $0.title == "Start Preview" })
        wireless.useUSB()
        XCTAssertFalse(wireless.isEnabled)
        XCTAssertNil(wireless.mirroring)
        XCTAssertEqual(pane.deviceBreadcrumbTitle, "Device / Apple")
    }

    func testApplePickerProvidesViewOnlyMirroringWithAndWithoutUSB() {
        let paneID = UUID()
        let source = NewTabLiveSource(paneID: paneID)
        defer { DeviceCaptureRegistry.shared.remove(paneID: paneID) }
        let beforeUSBSetup = source.content(for: .devices(.apple)).rows
        XCTAssertTrue(beforeUSBSetup.contains { $0.action == .open(.appleMirroring) })
        XCTAssertTrue(beforeUSBSetup.contains { $0.action == .open(.pane(.device, nil)) })
        XCTAssertNil(DeviceCaptureRegistry.shared.existingSession(for: paneID))
        let session = DeviceCaptureRegistry.shared.session(for: paneID)
        for devices in [[], [IOSCaptureDevice(id: "usb", name: "Phone", modelID: "iOS Device")]] {
            session.devices = devices
            let rows = source.content(for: .devices(.apple)).rows
            XCTAssertEqual(rows.filter { $0.shortcut == "m" }.map(\.action), [.open(.appleMirroring)])
            XCTAssertTrue(rows.contains { $0.action == .open(.appleWireless) })
            XCTAssertEqual(rows.filter { $0.shortcut == "1" }.count, devices.count)
        }
    }
}
