import CoreGraphics
import CoreMedia
import Foundation
import XCTest
@testable import Pilot

final class DeviceCaptureLifecycleTests: XCTestCase {
    func testIOSDiscoveryRecognizesEmbeddedScreenOnOtherTransport() throws {
        func includes(_ subtype: CMMuxedStreamType) throws -> Bool {
            var format: CMFormatDescription?
            let status = CMMuxedFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                muxType: subtype,
                extensions: nil,
                formatDescriptionOut: &format
            )
            XCTAssertEqual(status, noErr)
            return IOSCaptureDiscoveryPolicy.includes(
                name: "Air",
                modelID: "Mobile Device",
                manufacturer: "Apple Inc.",
                isMuxed: true,
                transportType: Int32(bitPattern: 0x6F74_6872), // 'othr'
                formats: [try XCTUnwrap(format)]
            )
        }

        XCTAssertTrue(try includes(kCMMuxedStreamType_EmbeddedDeviceScreenRecording))
        XCTAssertFalse(try includes(kCMMuxedStreamType_MPEG2Transport))
    }

    func testIOSDiscoveryRejectsGenericThirdPartyMuxedCaptureDevice() {
        XCTAssertFalse(IOSCaptureDiscoveryPolicy.includes(
            name: "USB Video",
            modelID: "Cam Link 4K",
            manufacturer: "Elgato",
            isMuxed: true,
            transportType: Int32(bitPattern: 0x7573_6220)
        ))
    }

    func testIOSDiscoveryKeepsRenamedAppleUSBMuxedDevice() {
        XCTAssertTrue(IOSCaptureDiscoveryPolicy.includes(
            name: "Joe's Phone",
            modelID: "Mobile Device",
            manufacturer: "Apple Inc.",
            isMuxed: true,
            transportType: Int32(bitPattern: 0x7573_6220)
        ))
    }

    func testIOSDiscoveryRejectsGenericAppleVirtualDevice() {
        XCTAssertFalse(IOSCaptureDiscoveryPolicy.includes(
            name: "Virtual Camera",
            modelID: "Virtual Camera",
            manufacturer: "Apple Inc.",
            isMuxed: true,
            transportType: Int32(bitPattern: 0x7669_7274)
        ))
    }

    func testIOSDiscoveryKeepsExplicitIPadVideoRepresentation() {
        XCTAssertTrue(IOSCaptureDiscoveryPolicy.includes(
            name: "Design iPad",
            modelID: "iPad14,6",
            manufacturer: "",
            isMuxed: false,
            transportType: 0
        ))
    }

    func testIOSDiscoveryDoesNotTreatBIOSAsIOSIdentity() {
        XCTAssertFalse(IOSCaptureDiscoveryPolicy.includes(
            name: "BIOS Capture",
            modelID: "Video",
            manufacturer: "",
            isMuxed: true,
            transportType: Int32(bitPattern: 0x7573_6220)
        ))
    }

    func testIOSAudioPairingRequiresExactUniqueID() {
        XCTAssertTrue(IOSCaptureAudioPairingPolicy.matches(
            videoUniqueID: "phone-a",
            audioUniqueID: "phone-a"
        ))
        XCTAssertFalse(IOSCaptureAudioPairingPolicy.matches(
            videoUniqueID: "phone-a",
            audioUniqueID: "phone-b"
        ))
    }

    @MainActor
    func testUSBPreviewIsConnectedBeforeStartupAndReusedByTheHost() {
        let session = DeviceCaptureSession(paneID: UUID())
        let display = session.displayLayer
        XCTAssertEqual(display.videoGravity, .resizeAspect)

        let host = DeviceCaptureHostView(session: session)
        host.frame = CGRect(x: 0, y: 0, width: 480, height: 700)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(display.superlayer === host.layer)
        XCTAssertEqual(display.frame, host.bounds)
    }

    @MainActor
    func testPhoneCoordinatesExcludeLetterboxAndClampAnOngoingDrag() {
        let image = CGRect(x: 100, y: 20, width: 200, height: 400)
        XCTAssertEqual(DeviceCaptureHostView.phonePoint(at: CGPoint(x: 150, y: 320), in: image), PhonePoint(x: 0.25, y: 0.25))
        XCTAssertNil(DeviceCaptureHostView.phonePoint(at: CGPoint(x: 50, y: 220), in: image))
        XCTAssertEqual(DeviceCaptureHostView.phonePoint(at: CGPoint(x: 50, y: 220), in: image, clamp: true), PhonePoint(x: 0, y: 0.5))
    }

    @MainActor
    func testLivePreviewUsesConcentricHomeTextAndSendBar() throws {
        let session = DeviceCaptureSession(paneID: UUID())
        session.deviceName = "SR1"
        session.deviceUniqueID = "phone-a"
        session.status = .streaming
        let host = DeviceCaptureHostView(session: session)
        let group = host.group(identifier: "device.SR1", label: "SR1, Drawing, live iPhone screen")
        XCTAssertEqual(group.accessibilityRole(), .group)
        XCTAssertEqual(group.accessibilityLabel(), "SR1, Drawing, live iPhone screen")
        XCTAssertEqual(host.accessibilityIdentifier(), "device.SR1.screen")
        let bar = try XCTUnwrap(group.subviews.first { $0 !== host })
        let glass = try XCTUnwrap(bar.subviews.compactMap { $0 as? PilotGlassView }.first)
        let row = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual(row.arrangedSubviews.map { $0.accessibilityIdentifier() },
                       ["device.SR1.home", "device.SR1.text", "device.SR1.send"])
        let controls = row.arrangedSubviews.compactMap { $0 as? NSControl }
        let field = try XCTUnwrap(controls.compactMap { $0 as? NSTextField }.first)
        let send = try XCTUnwrap(controls.last as? NSButton)
        XCTAssertEqual(field.accessibilityLabel(), "Forward text to SR1")
        XCTAssertFalse(field.isBezeled || field.drawsBackground)
        XCTAssertTrue(send.target === field)
        XCTAssertEqual(send.action, field.action)
        for width in [CGFloat(PaneSizing.minimumPaneLength), 465] {
            group.frame = NSRect(x: 0, y: 0, width: width, height: 720)
            group.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.minX, LiquidGlassMetrics.Spacing.xSmall, accuracy: 0.5)
            XCTAssertEqual(bar.frame.minY, bar.frame.minX, accuracy: 0.5)
            XCTAssertEqual(width - bar.frame.maxX, bar.frame.minX, accuracy: 0.5)
            XCTAssertEqual(bar.frame.height, PilotPaneTab.preferredHeight, accuracy: 0.5)
            XCTAssertEqual(glass.cornerRadius, bar.frame.height / 2, accuracy: 0.5)
            XCTAssertEqual(send.frame.width, send.frame.height, accuracy: 0.5)
            XCTAssertEqual(send.frame.width, bar.frame.height - 2 * LiquidGlassMetrics.Spacing.xxSmall, accuracy: 0.5)
            XCTAssertGreaterThan(field.frame.width, 0)
        }
        host.controlStatus = .preparing("Connecting…")
        XCTAssertTrue(controls.allSatisfy { !$0.isEnabled && !$0.isHidden })
        XCTAssertTrue(host.subviews.isEmpty)
        host.controlStatus = .failed("Could not open a trusted iPhone session.")
        XCTAssertTrue(controls.allSatisfy { !$0.isEnabled && !$0.isHidden })
        XCTAssertTrue(host.subviews.isEmpty)
        host.controlStatus = .connected(phoneName: "SR1")
        XCTAssertTrue(host.accessibilityCustomActions()?.isEmpty == true)
        host.destination = .init(paneID: UUID(), captureID: "phone-a", address: "aabbccddeeff", connectionID: UUID())
        XCTAssertTrue(controls.allSatisfy { $0.isEnabled && !$0.isHidden })
        XCTAssertEqual(host.accessibilityCustomActions()?.map(\.name),
                       ["Swipe up", "Swipe down", "Swipe left", "Swipe right", "Paste from Mac", "Paste from Device"])
        field.stringValue = "unfinished"
        host.destination = nil
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertTrue(controls.allSatisfy { !$0.isEnabled && !$0.isHidden })
        XCTAssertTrue(host.accessibilityCustomActions()?.isEmpty == true)
    }

    @MainActor
    func testAndroidLivePreviewUsesConcentricHomeTextAndSendBar() throws {
        let session = AndroidDeviceSession(target: .device)
        session.connectedSerial = "emulator-5554"
        session.connectedName = "Pixel 9"
        session.status = .streaming
        var commands: [AndroidInputCommand] = []
        session.onSendCommand = { commands.append($0) }

        let host = AndroidCaptureHostView(session: session)
        var errors: [String] = []
        host.showError = { errors.append($0) }
        let group = host.group(identifier: "android.pixel", label: "Pixel 9, live Android screen")
        XCTAssertEqual(group.accessibilityRole(), .group)
        XCTAssertEqual(group.accessibilityLabel(), "Pixel 9, live Android screen")
        XCTAssertEqual(host.accessibilityIdentifier(), "android.pixel.screen")

        let bar = try XCTUnwrap(group.subviews.first { $0 !== host })
        let glass = try XCTUnwrap(bar.subviews.compactMap { $0 as? PilotGlassView }.first)
        let row = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual(row.arrangedSubviews.map { $0.accessibilityIdentifier() },
                       ["android.pixel.home", "android.pixel.text", "android.pixel.send"])
        let controls = row.arrangedSubviews.compactMap { $0 as? NSControl }
        let home = try XCTUnwrap(controls.first as? NSButton)
        let field = try XCTUnwrap(controls.compactMap { $0 as? NSTextField }.first)
        let send = try XCTUnwrap(controls.last as? NSButton)
        XCTAssertEqual(field.accessibilityLabel(), "Forward text to Pixel 9")
        XCTAssertEqual(send.accessibilityLabel(), "Send text to Pixel 9")
        XCTAssertFalse(field.isBezeled || field.drawsBackground)
        XCTAssertTrue(send.target === field)
        XCTAssertEqual(send.action, field.action)
        XCTAssertTrue(controls.allSatisfy { $0.isEnabled && !$0.isHidden })

        for width in [CGFloat(PaneSizing.minimumPaneLength), 465] {
            group.frame = NSRect(x: 0, y: 0, width: width, height: 720)
            group.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.minX, LiquidGlassMetrics.Spacing.xSmall, accuracy: 0.5)
            XCTAssertEqual(bar.frame.minY, bar.frame.minX, accuracy: 0.5)
            XCTAssertEqual(width - bar.frame.maxX, bar.frame.minX, accuracy: 0.5)
            XCTAssertEqual(bar.frame.height, PilotPaneTab.preferredHeight, accuracy: 0.5)
            XCTAssertEqual(glass.cornerRadius, bar.frame.height / 2, accuracy: 0.5)
            XCTAssertEqual(send.frame.width, send.frame.height, accuracy: 0.5)
            XCTAssertEqual(send.frame.width, bar.frame.height - 2 * LiquidGlassMetrics.Spacing.xxSmall, accuracy: 0.5)
            XCTAssertGreaterThan(field.frame.width, 0)
        }

        home.performClick(nil)
        XCTAssertEqual(commands, [.keyevent(AndroidKeyMap.Keycode.home)])

        field.stringValue = "hello world"
        send.performClick(nil)
        XCTAssertEqual(commands.last, AndroidInputCommand.text("hello world").command)
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertTrue(errors.isEmpty)

        // Untypeable characters leave the draft intact and report an error.
        field.stringValue = "€€€"
        send.performClick(nil)
        XCTAssertEqual(field.stringValue, "€€€")
        XCTAssertEqual(errors, ["Those characters can’t be typed over adb."])

        // Mixed text forwards the allowed characters and flags dropped characters.
        let beforeNotice = session.droppedTextNoticeCount
        field.stringValue = "ok €"
        send.performClick(nil)
        XCTAssertEqual(commands.last, AndroidInputCommand.text("ok €").command)
        XCTAssertEqual(session.droppedTextNoticeCount, beforeNotice + 1)
        XCTAssertTrue(field.stringValue.isEmpty)

        // Disconnecting clears any draft and disables the bar.
        field.stringValue = "unfinished"
        session.status = .picking
        host.updateControls()
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertTrue(controls.allSatisfy { !$0.isEnabled && !$0.isHidden })
    }

    @MainActor
    func testUSBToolbarOnlyContainsCaptureAndDeviceTools() {
        let pane = Pane(kind: .device)
        let registry = DeviceCaptureRegistry.shared
        defer { registry.remove(paneID: pane.id) }
        let controller = DevicePaneViewController(pane: pane)
        registry.session(for: pane.id).status = .streaming
        XCTAssertEqual(controller.toolbarActions().map(\.title), [
            "Record Screen", "Take Screenshot", "Copy Screenshot", "Choose Device", "Share Wirelessly…", "Developer Tools",
        ])
    }

    @MainActor
    func testRefreshDuringDiscoveryRescansBeforePublishingTheDeviceList() async throws {
        let (results, continuation) = AsyncStream<[IOSCaptureDevice]>.makeStream()
        let session = DeviceCaptureSession(paneID: UUID(), deviceDiscovery: {
            var iterator = results.makeAsyncIterator()
            return DeviceCaptureSession.DiscoveryResult(attached: [], options: await iterator.next() ?? [])
        })
        defer {
            continuation.finish()
            session.stop()
        }
        let phone = IOSCaptureDevice(id: "phone-a", name: "Air", modelID: "iOS Device")
        session.refreshDevices()
        // Several connection notifications can race the same empty snapshot.
        session.refreshDevices()
        session.refreshDevices()
        continuation.yield([])
        continuation.yield([phone])
        for _ in 0..<100 where session.isRefreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(session.isRefreshing)
        XCTAssertEqual(session.devices, [phone])
        XCTAssertEqual(session.status, .picking)
        XCTAssertNil(session.preferredDeviceUniqueID)
    }

    @MainActor
    func testRefreshPublishesDevicesWithoutBlockingMainActor() async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let session = DeviceCaptureSession(paneID: UUID(), deviceDiscovery: {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            return DeviceCaptureSession.DiscoveryResult(
                attached: [],
                options: [IOSCaptureDevice(id: "phone-a", name: "Test iPhone", modelID: "iPhone18,1")]
            )
        })
        var observedIDs: [String] = []
        var observedRefreshing = false
        let observation = PilotObservation {
            observedIDs = session.devices.map(\.id)
            observedRefreshing = session.isRefreshing
        }
        observation.start()
        defer {
            observation.stop()
            session.stop()
        }

        session.refreshDevices()
        XCTAssertTrue(session.isRefreshing)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(session.isRefreshing, "The main actor remains responsive while discovery is pending")
        XCTAssertTrue(observedRefreshing)

        continuation.yield()
        continuation.finish()
        for _ in 0..<100 where session.isRefreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<10 { await Task.yield() }

        XCTAssertFalse(session.isRefreshing)
        XCTAssertEqual(session.devices.map(\.id), ["phone-a"])
        XCTAssertEqual(session.devices.map(\.name), ["Test iPhone"])
        XCTAssertEqual(observedIDs, ["phone-a"])
        XCTAssertFalse(observedRefreshing)
    }

    func testScreenshotTimesOutWithRecoverableError() async {
        let coordinator = CaptureCoordinator()
        do {
            _ = try await coordinator.nextFrame(timeout: 0.02)
            XCTFail("expected timeout")
        } catch let error as CaptureFrameError {
            XCTAssertEqual(error, .timedOut)
            XCTAssertTrue(error.localizedDescription.contains("retry"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTaskCancellationResolvesPendingScreenshot() async {
        let coordinator = CaptureCoordinator()
        let request = Task { try await coordinator.nextFrame(timeout: 5) }
        try? await Task.sleep(for: .milliseconds(20))
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("expected cancellation")
        } catch let error as CaptureFrameError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testDetachResolvesEveryConcurrentScreenshotWithoutOverlapLoss() async {
        let coordinator = CaptureCoordinator()
        let first = Task { try await coordinator.nextFrame(timeout: 5) }
        let second = Task { try await coordinator.nextFrame(timeout: 5) }
        try? await Task.sleep(for: .milliseconds(20))
        coordinator.cancelPendingFrames(reason: .detached)

        for request in [first, second] {
            do {
                _ = try await request.value
                XCTFail("expected detach failure")
            } catch let error as CaptureFrameError {
                XCTAssertEqual(error, .detached)
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testSessionStopAndCoordinatorShutdownResolvePendingScreenshots() async {
        let stoppedCoordinator = CaptureCoordinator()
        let stopped = Task { try await stoppedCoordinator.nextFrame(timeout: 5) }
        try? await Task.sleep(for: .milliseconds(20))
        stoppedCoordinator.cancelPendingFrames(reason: .sessionStopped)
        await assertFrameError(.sessionStopped, from: stopped)

        let closedCoordinator = CaptureCoordinator()
        let closed = Task { try await closedCoordinator.nextFrame(timeout: 5) }
        try? await Task.sleep(for: .milliseconds(20))
        closedCoordinator.shutdown()
        await assertFrameError(.coordinatorReleased, from: closed)
    }

    func testStoppingBeforeFirstFrameAlwaysFinishesRecordingState() async {
        let coordinator = CaptureCoordinator()
        let callback = expectation(description: "recording finish callback")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("blau-no-frame-\(UUID().uuidString).mov")
        coordinator.onFinish = { finishedURL, error in
            XCTAssertEqual(finishedURL, url)
            XCTAssertTrue(error?.contains("before the first video frame") == true)
            callback.fulfill()
        }
        XCTAssertTrue(coordinator.startRecording(to: url))
        XCTAssertFalse(coordinator.startRecording(to: url), "overlapping recording starts must be explicit")
        coordinator.stopRecording()
        await fulfillment(of: [callback], timeout: 1)
    }

    @MainActor
    func testScreenshotNamesDoNotCollideAndWritesAreCreateOnly() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let identifiers = [
            UUID(uuidString: "01234567-0000-0000-0000-000000000000")!,
            UUID(uuidString: "01234567-1111-1111-1111-111111111111")!
        ]
        let urls = identifiers.map { uniqueID in
            DeviceCaptureSession.timestampedURL(
                folder: "Desktop",
                name: "iPhone Screenshot",
                ext: "png",
                date: date,
                uniqueID: uniqueID
            )
        }
        XCTAssertEqual(Set(urls).count, urls.count)
        XCTAssertTrue(urls[0].lastPathComponent.contains(identifiers[0].uuidString.lowercased()))
        XCTAssertTrue(urls[1].lastPathComponent.contains(identifiers[1].uuidString.lowercased()))

        let atomic = FileManager.default.temporaryDirectory
            .appendingPathComponent("blau-atomic-capture-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: atomic) }
        try Data([1]).write(to: atomic, options: .withoutOverwriting)
        XCTAssertThrowsError(try Data([2]).write(to: atomic, options: .withoutOverwriting))
    }

    @MainActor
    func testDevicePreferencesAreScopedToPaneID() throws {
        let suiteName = "app.blau.pilot.tests.device-preferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstPaneID = UUID()
        let secondPaneID = UUID()
        defaults.set("first-device", forKey: DeviceCaptureSession.preferenceKey(for: firstPaneID))
        defaults.set("First iPhone", forKey: DeviceCaptureSession.preferenceNameKey(for: firstPaneID))
        defaults.set("second-device", forKey: DeviceCaptureSession.preferenceKey(for: secondPaneID))
        defaults.set("Second iPhone", forKey: DeviceCaptureSession.preferenceNameKey(for: secondPaneID))

        let firstSession = DeviceCaptureSession(paneID: firstPaneID, defaults: defaults)
        let secondSession = DeviceCaptureSession(paneID: secondPaneID, defaults: defaults)

        XCTAssertEqual(firstSession.preferredDeviceUniqueID, "first-device")
        XCTAssertEqual(firstSession.preferredDeviceName, "First iPhone")
        XCTAssertEqual(secondSession.preferredDeviceUniqueID, "second-device")
        XCTAssertEqual(secondSession.preferredDeviceName, "Second iPhone")
    }

    @MainActor
    func testSessionRestoresPersistedDevicePreference() throws {
        let suiteName = "app.blau.pilot.tests.device-preference-restore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let paneID = UUID()
        let preferenceKey = DeviceCaptureSession.preferenceKey(for: paneID)
        let preferenceNameKey = DeviceCaptureSession.preferenceNameKey(for: paneID)
        defaults.set("saved-device-id", forKey: preferenceKey)
        defaults.set("Joe's iPhone", forKey: preferenceNameKey)

        let session = DeviceCaptureSession(paneID: paneID, defaults: defaults)

        XCTAssertEqual(session.preferredDeviceUniqueID, "saved-device-id")
        XCTAssertEqual(session.preferredDeviceName, "Joe's iPhone")
    }

    @MainActor
    func testChooseAnotherDeviceClearsPersistedPreference() throws {
        let suiteName = "app.blau.pilot.tests.device-preference-clear.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let paneID = UUID()
        let preferenceKey = DeviceCaptureSession.preferenceKey(for: paneID)
        let preferenceNameKey = DeviceCaptureSession.preferenceNameKey(for: paneID)
        defaults.set("old-device-id", forKey: preferenceKey)
        defaults.set("Old iPhone", forKey: preferenceNameKey)
        let session = DeviceCaptureSession(paneID: paneID, defaults: defaults)

        session.chooseAnotherDevice()

        XCTAssertNil(session.preferredDeviceUniqueID)
        XCTAssertNil(session.preferredDeviceName)
        XCTAssertNil(defaults.object(forKey: preferenceKey))
        XCTAssertNil(defaults.object(forKey: preferenceNameKey))
        XCTAssertEqual(session.status, .picking)
    }

    @MainActor
    func testRegistryDestructiveRemoveClearsStandardDevicePreference() {
        let paneID = UUID()
        let preferenceKey = DeviceCaptureSession.preferenceKey(for: paneID)
        let preferenceNameKey = DeviceCaptureSession.preferenceNameKey(for: paneID)
        let defaults = UserDefaults.standard
        let registry = DeviceCaptureRegistry.shared
        defer {
            registry.remove(paneID: paneID)
            defaults.removeObject(forKey: preferenceKey)
            defaults.removeObject(forKey: preferenceNameKey)
        }

        defaults.set("removed-device-id", forKey: preferenceKey)
        defaults.set("Removed iPhone", forKey: preferenceNameKey)
        let session = registry.session(for: paneID)
        XCTAssertEqual(session.preferredDeviceUniqueID, "removed-device-id")
        XCTAssertEqual(session.preferredDeviceName, "Removed iPhone")

        registry.remove(paneID: paneID)

        XCTAssertNil(defaults.object(forKey: preferenceKey))
        XCTAssertNil(defaults.object(forKey: preferenceNameKey))
        XCTAssertNil(registry.existingSession(for: paneID))
    }

    @MainActor
    func testRegistrySuspendPreservesStandardDevicePreference() {
        let paneID = UUID()
        let preferenceKey = DeviceCaptureSession.preferenceKey(for: paneID)
        let preferenceNameKey = DeviceCaptureSession.preferenceNameKey(for: paneID)
        let defaults = UserDefaults.standard
        let registry = DeviceCaptureRegistry.shared
        defer {
            registry.remove(paneID: paneID)
            defaults.removeObject(forKey: preferenceKey)
            defaults.removeObject(forKey: preferenceNameKey)
        }

        defaults.set("suspended-device-id", forKey: preferenceKey)
        defaults.set("Suspended iPhone", forKey: preferenceNameKey)
        let original = registry.session(for: paneID)

        registry.suspend(paneID: paneID)

        XCTAssertEqual(defaults.string(forKey: preferenceKey), "suspended-device-id")
        XCTAssertEqual(defaults.string(forKey: preferenceNameKey), "Suspended iPhone")
        XCTAssertTrue(registry.existingSession(for: paneID) === original)
        let restored = registry.session(for: paneID)
        XCTAssertTrue(restored === original)
        XCTAssertEqual(restored.preferredDeviceUniqueID, "suspended-device-id")
        XCTAssertEqual(restored.preferredDeviceName, "Suspended iPhone")
    }

    func testStaleDeviceGateBlocksThrashingOnUnchangedWedgedCMIODevice() {
        var gate = IOSCaptureStaleDeviceGate(uniqueID: "00008150-001214683447801C", failedCMIOObjectID: 42)
        let wedged = CMIODeviceSnapshot(
            objectID: 42,
            uniqueID: "00008150-001214683447801C",
            isAlive: true,
            hasStreamingError: false
        )
        // A wedged iOSScreenCaptureAssistant keeps advertising the same CMIO object ID;
        // passive rescan must wait instead of re-attaching every 2 seconds forever.
        XCTAssertEqual(gate.evaluateRescan(devicePresent: true, cmioSnapshot: wedged), .wait)
        XCTAssertEqual(gate.evaluateRescan(devicePresent: true, cmioSnapshot: wedged), .wait)
        XCTAssertFalse(gate.sawAbsenceSinceFailure)
    }

    func testStaleDeviceGateReconnectsAfterAbsenceOrFreshCMIOObjectID() {
        var unplugGate = IOSCaptureStaleDeviceGate(uniqueID: "phone-1", failedCMIOObjectID: 42)
        let sameID = CMIODeviceSnapshot(objectID: 42, uniqueID: "phone-1", isAlive: true, hasStreamingError: false)
        XCTAssertEqual(unplugGate.evaluateRescan(devicePresent: false, cmioSnapshot: nil), .wait)
        XCTAssertTrue(unplugGate.sawAbsenceSinceFailure)
        XCTAssertEqual(unplugGate.evaluateRescan(devicePresent: true, cmioSnapshot: sameID), .reconnect)

        var notifiedGate = IOSCaptureStaleDeviceGate(uniqueID: "phone-1", failedCMIOObjectID: 42)
        notifiedGate.markDeviceDisconnected()
        XCTAssertEqual(notifiedGate.evaluateRescan(devicePresent: true, cmioSnapshot: sameID), .reconnect)

        var assistantRestartGate = IOSCaptureStaleDeviceGate(uniqueID: "phone-1", failedCMIOObjectID: 42)
        let refreshedID = CMIODeviceSnapshot(objectID: 99, uniqueID: "phone-1", isAlive: true, hasStreamingError: false)
        XCTAssertEqual(assistantRestartGate.evaluateRescan(devicePresent: true, cmioSnapshot: refreshedID), .reconnect)
    }

    func testStaleDeviceGateWaitsWhileCMIOReportsDeadOrStreamingError() {
        var gate = IOSCaptureStaleDeviceGate(
            uniqueID: "phone-1",
            failedCMIOObjectID: 42,
            sawAbsenceSinceFailure: true
        )
        let dead = CMIODeviceSnapshot(objectID: 99, uniqueID: "phone-1", isAlive: false, hasStreamingError: false)
        let errored = CMIODeviceSnapshot(objectID: 99, uniqueID: "phone-1", isAlive: true, hasStreamingError: true)
        XCTAssertEqual(gate.evaluateRescan(devicePresent: true, cmioSnapshot: dead), .wait)
        XCTAssertEqual(gate.evaluateRescan(devicePresent: true, cmioSnapshot: errored), .wait)
    }

    func testCMIOProbeExtractsBadDeviceErrorFromUnderlyingErrorChain() {
        let rootCause = NSError(domain: NSOSStatusErrorDomain, code: Int(CMIOScreenCaptureProbe.badDeviceError))
        let avError = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [
                NSLocalizedDescriptionKey: "The operation could not be completed",
                NSUnderlyingErrorKey: rootCause,
            ]
        )
        XCTAssertEqual(CMIOScreenCaptureProbe.underlyingOSStatus(from: avError), CMIOScreenCaptureProbe.badDeviceError)
        XCTAssertTrue(CMIOScreenCaptureProbe.isStaleUSBAssistantError(avError))
        XCTAssertEqual(CMIOScreenCaptureProbe.fourCCString(CMIOScreenCaptureProbe.badDeviceError), "'!dev' (560227702)")
        XCTAssertTrue(CMIOScreenCaptureProbe.describeError(avError).contains("'!dev'"))

        let unrelated = NSError(domain: NSCocoaErrorDomain, code: 1)
        XCTAssertFalse(CMIOScreenCaptureProbe.isStaleUSBAssistantError(unrelated))
    }

    private func assertFrameError(
        _ expected: CaptureFrameError,
        from request: Task<CGImage, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await request.value
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as CaptureFrameError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error: \(error)", file: file, line: line)
        }
    }
}
