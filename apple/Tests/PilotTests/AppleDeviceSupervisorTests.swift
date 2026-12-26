import AVFoundation
import Foundation
@preconcurrency import PhoneHIDKit
import Testing
@testable import Pilot

@Suite("Apple device control plane and supervisor")
struct AppleDeviceSupervisorTests {
    // MARK: - Control plane / data plane correlation

    @Test("USB devices stay visible even when CoreMediaIO publishes nothing")
    func usbDevicesRemainVisibleWhenCMIOIsEmpty() {
        let pairedPhone = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 0x0210_0000
        )
        let untrustedIPad = AppleUSBControlDevice(
            udid: "00008132-000644610C29001C",
            usbSerial: "00008132000644610C29001C",
            name: "Studio iPad",
            productType: "iPad16,5",
            paired: false,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 5,
            usbLocationID: 0x2113_0000
        )

        let result = AppleDeviceCorrelator.reconcile(
            usbDevices: [pairedPhone, untrustedIPad],
            cmioDevices: [],
            knownLinks: [:]
        )

        #expect(result.devices.count == 2)
        let sr2 = result.devices.first { $0.id == pairedPhone.udid }
        let ipad = result.devices.first { $0.id == untrustedIPad.udid }
        #expect(sr2?.readiness == .usbOnly)
        #expect(sr2?.cmioUniqueID == nil)
        #expect(sr2?.usbSerial == pairedPhone.usbSerial)
        #expect(sr2?.detail == "Connected over USB · Waking capture")
        #expect(ipad?.readiness == .needsTrust)
        #expect(ipad?.detail == "Unlock & tap Trust on device")
    }

    @Test("Correlator bridges macOS 27 privacy CMIO UUIDs to hardware UDIDs and remembers links")
    func correlatesPrivacyCMIOUUIDsToHardwareUDIDs() throws {
        let sr2USB = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 0x0210_0000
        )
        let airUSB = AppleUSBControlDevice(
            udid: "00008150-001214683447801C",
            usbSerial: "00008150001214683447801C",
            name: "📱 ᴀɪʀ",
            productType: "iPhone18,4",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 0x2113_0000
        )
        let sr2CMIO = AppleCMIODeviceRecord(
            cmioUniqueID: "A6C57930-38F4-4CD5-B6A8-3F021F60EE97",
            name: "SR2",
            modelID: "iOS Device",
            cmioObjectID: 43,
            isAlive: true,
            hasStreamingError: false,
            isMuxed: true
        )
        let airCMIO = AppleCMIODeviceRecord(
            cmioUniqueID: "510A94C4-9810-4F80-806C-B997E88727E2",
            name: "📱 ᴀɪʀ",
            modelID: "iOS Device",
            cmioObjectID: 45,
            isAlive: true,
            hasStreamingError: true,
            isMuxed: true
        )

        let first = AppleDeviceCorrelator.reconcile(
            usbDevices: [sr2USB, airUSB],
            cmioDevices: [sr2CMIO, airCMIO],
            knownLinks: [:]
        )

        #expect(first.devices.count == 2)
        let sr2 = try #require(first.devices.first { $0.udid == sr2USB.udid })
        let air = try #require(first.devices.first { $0.udid == airUSB.udid })
        #expect(sr2.cmioUniqueID == sr2CMIO.cmioUniqueID)
        #expect(sr2.cmioObjectID == 43)
        #expect(sr2.readiness == .ready)
        #expect(air.cmioUniqueID == airCMIO.cmioUniqueID)
        #expect(air.readiness == .wedged)
        #expect(first.links[sr2USB.normalizedKey] == sr2CMIO.cmioUniqueID)
        #expect(first.links[airUSB.normalizedKey] == airCMIO.cmioUniqueID)

        // Cached link keeps correlation intact even if both phones are renamed identically.
        let renamed1 = AppleUSBControlDevice(
            udid: sr2USB.udid, usbSerial: sr2USB.usbSerial, name: "iPhone",
            productType: sr2USB.productType, paired: true, seenByMobileDevice: true,
            activeUSBConfiguration: 5, totalUSBConfigurations: 6, usbLocationID: 1
        )
        let renamed2 = AppleUSBControlDevice(
            udid: airUSB.udid, usbSerial: airUSB.usbSerial, name: "iPhone",
            productType: airUSB.productType, paired: true, seenByMobileDevice: true,
            activeUSBConfiguration: 5, totalUSBConfigurations: 6, usbLocationID: 2
        )
        let cmioRenamed1 = AppleCMIODeviceRecord(
            cmioUniqueID: sr2CMIO.cmioUniqueID, name: "iPhone", modelID: "iOS Device",
            cmioObjectID: 43, isAlive: true, hasStreamingError: false, isMuxed: true
        )
        let cmioRenamed2 = AppleCMIODeviceRecord(
            cmioUniqueID: airCMIO.cmioUniqueID, name: "iPhone", modelID: "iOS Device",
            cmioObjectID: 45, isAlive: true, hasStreamingError: false, isMuxed: true
        )
        let second = AppleDeviceCorrelator.reconcile(
            usbDevices: [renamed1, renamed2],
            cmioDevices: [cmioRenamed1, cmioRenamed2],
            knownLinks: first.links
        )
        #expect(second.devices.first { $0.udid == sr2USB.udid }?.cmioUniqueID == sr2CMIO.cmioUniqueID)
        #expect(second.devices.first { $0.udid == airUSB.udid }?.cmioUniqueID == airCMIO.cmioUniqueID)
    }

    @Test("Identity matching resolves UDIDs, legacy CMIO UUIDs, and rotated UUIDs by unique name")
    func identityResolutionAcrossIDFormats() {
        let sr2 = IOSCaptureDevice(
            id: "00008150-0011055E0240401C",
            name: "SR2",
            modelID: "iPhone18,1",
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            cmioUniqueID: "A6C57930-38F4-4CD5-B6A8-3F021F60EE97",
            cmioObjectID: 43,
            readiness: .ready
        )
        let devices = [sr2]

        #expect(AppleDeviceIdentity.match(preferredID: sr2.id, preferredName: nil, in: devices) == sr2)
        #expect(AppleDeviceIdentity.match(preferredID: "000081500011055e0240401c", preferredName: nil, in: devices) == sr2)
        #expect(AppleDeviceIdentity.match(preferredID: "A6C57930-38F4-4CD5-B6A8-3F021F60EE97", preferredName: nil, in: devices) == sr2)
        // Rotated non-UDID CMIO UUID falls back to unique name.
        #expect(AppleDeviceIdentity.match(preferredID: "11111111-2222-3333-4444-555555555555", preferredName: "SR2", in: devices) == sr2)
        // Explicit mismatched hardware UDID never steals a different physical phone.
        #expect(AppleDeviceIdentity.match(preferredID: "00008150-FFFFFFFFFFFFFFFF", preferredName: "SR2", in: devices) == nil)
    }

    // MARK: - Circuit breaker & decorrelated jitter

    @Test("Circuit breaker escalates transient drops from soft retries to USB re-enumeration to open circuit")
    func circuitBreakerEscalationLadder() {
        var breaker = AppleDeviceCircuitBreaker()

        // 2 soft retries for transient drops
        let first = breaker.recordFailure(kind: .transientStreamDrop, now: 10, hasUSBSerial: true, cmioObjectID: 41, randomUnit: 0.5)
        let second = breaker.recordFailure(kind: .transientStreamDrop, now: 11, hasUSBSerial: true, cmioObjectID: 41, randomUnit: 0.5)
        guard case .softRetry(let d1) = first, case .softRetry(let d2) = second else {
            Issue.record("Expected two soft retries first, got \(first) and \(second)")
            return
        }
        #expect(d1 >= AppleDeviceCircuitBreaker.baseRetryDelay && d1 <= AppleDeviceCircuitBreaker.maxRetryDelay)
        #expect(d2 >= AppleDeviceCircuitBreaker.baseRetryDelay && d2 <= AppleDeviceCircuitBreaker.maxRetryDelay)

        // 3rd failure escalates to per-device USB re-enumeration (budget: 2 per 60s)
        let third = breaker.recordFailure(kind: .transientStreamDrop, now: 12, hasUSBSerial: true, cmioObjectID: 41, randomUnit: 0.2)
        guard case .reEnumerateUSB = third else {
            Issue.record("Expected USB re-enumeration, got \(third)")
            return
        }

        // Stale CMIO escalates immediately to USB re-enumeration (2nd within window)
        let fourth = breaker.recordFailure(kind: .staleCMIO, now: 20, hasUSBSerial: true, cmioObjectID: 41, randomUnit: 0.2)
        guard case .reEnumerateUSB = fourth else {
            Issue.record("Expected immediate USB re-enumeration on stale CMIO, got \(fourth)")
            return
        }

        // Next failure within 60s opens the circuit
        let fifth = breaker.recordFailure(kind: .staleCMIO, now: 25, hasUSBSerial: true, cmioObjectID: 41, randomUnit: 0.2)
        #expect(fifth == .openCircuit)
        #expect(breaker.isOpen)

        // While open on unchanged CMIOObjectID, does not thrash before halfOpenProbeInterval
        let wedgedSnap = CMIODeviceSnapshot(objectID: 41, uniqueID: "u", isAlive: true, hasStreamingError: false)
        let probeAt30 = breaker.shouldProbeWhileOpen(now: 30, devicePresent: true, cmioSnapshot: wedgedSnap)
        #expect(!probeAt30)
        // After half-open interval (15s), permits one trial probe
        let probeAt40 = breaker.shouldProbeWhileOpen(now: 40, devicePresent: true, cmioSnapshot: wedgedSnap)
        #expect(probeAt40)
        let probeAt45 = breaker.shouldProbeWhileOpen(now: 45, devicePresent: true, cmioSnapshot: wedgedSnap)
        #expect(!probeAt45)

        // Fresh CMIOObjectID closes the circuit immediately
        let freshSnap = CMIODeviceSnapshot(objectID: 99, uniqueID: "u", isAlive: true, hasStreamingError: false)
        let probeAt46 = breaker.shouldProbeWhileOpen(now: 46, devicePresent: true, cmioSnapshot: freshSnap)
        #expect(probeAt46)
        #expect(!breaker.isOpen)
    }

    @Test("Decorrelated jitter stays within configured bounds and spreads retries")
    func decorrelatedJitterBounds() {
        let low = AppleDeviceCircuitBreaker.decorrelatedJitter(previous: 0.5, base: 0.45, cap: 4.0, randomUnit: 0)
        let mid = AppleDeviceCircuitBreaker.decorrelatedJitter(previous: 0.5, base: 0.45, cap: 4.0, randomUnit: 0.5)
        let high = AppleDeviceCircuitBreaker.decorrelatedJitter(previous: 2.0, base: 0.45, cap: 4.0, randomUnit: 1.0)
        #expect(low == 0.45)
        #expect(mid > low && mid < 1.5)
        #expect(high == 4.0)
    }

    // MARK: - Supervisor coordination, singleflight, and race regressions

    @MainActor
    @Test("Singleflight coalesces concurrent inventory refreshes and runs one follow-up if queued")
    func supervisorSingleflightCoalescesRefreshes() async throws {
        let counter = ScanCallCounter()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let phone = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 1
        )
        let suite = "app.blau.pilot.tests.supervisor.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let (arrivals, arrival) = AsyncStream<Void>.makeStream()
        defer { arrival.finish() }
        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: {
                    let call = await counter.increment()
                    if call == 1 {
                        var iterator = gate.makeAsyncIterator()
                        _ = await iterator.next()
                    }
                    return [phone]
                },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { _ in .success(()) },
                reEnumerate: { _ in .success(()) }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([], [:]) },
                snapshotForUniqueID: { _ in nil },
                enableScreenCapture: { arrival.yield(()) },
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false
        )

        async let first = supervisor.refreshInventory()
        while await counter.value == 0 { await Task.yield() }
        // Queue 3 concurrent callers while the first scan is in flight.
        async let second = supervisor.refreshInventory()
        async let third = supervisor.refreshInventory()
        async let fourth = supervisor.refreshInventory()
        var admitted = arrivals.makeAsyncIterator()
        for _ in 0..<4 { _ = await admitted.next() }
        release.yield()
        release.finish()

        let results = await [first, second, third, fourth]
        for list in results {
            #expect(list.map(\.id) == [phone.udid])
        }
        // Exactly 2 scans total: initial + 1 coalesced follow-up pass.
        #expect(await counter.value == 2)
    }

    @MainActor
    @Test("Opening a device via connect() followed by start()/resumePresentation() never cancels the connection")
    func connectFollowedByStartDoesNotCancelAttach() async throws {
        let trustCalls = StringCollector()
        let untrusted = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: false,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 5,
            usbLocationID: 1
        )
        let suite = "app.blau.pilot.tests.connect-race.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: { [untrusted] },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { udid in
                    await trustCalls.append(udid)
                    return .success(())
                },
                reEnumerate: { _ in .success(()) }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([], [:]) },
                snapshotForUniqueID: { _ in nil },
                enableScreenCapture: {},
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false
        )

        let session = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        defer { session.stop() }
        let option = IOSCaptureDevice(
            id: untrusted.udid,
            name: untrusted.name,
            modelID: "iPhone18,1",
            udid: untrusted.udid,
            usbSerial: untrusted.usbSerial,
            cmioUniqueID: nil,
            readiness: .needsTrust
        )

        // Mimic NewTabPlaceholder.applyOpeningChoice(.appleDevice) immediately
        // followed by DevicePaneViewController.presentationDidChange(isActive: true).
        session.connect(option)
        session.start()
        session.resumePresentation()

        let deadline = ContinuousClock.now + .seconds(2)
        while await trustCalls.values.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await trustCalls.values == [untrusted.udid])
        #expect(session.status == .connecting)
        #expect(session.preferredDeviceUniqueID == untrusted.udid)
    }

    @MainActor
    @Test("Two panes opening the same phone by UDID and legacy CMIO UUID share one stream")
    func twoPanesShareOneDeviceStream() async throws {
        let phone = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 1
        )
        let cmio = AppleCMIODeviceRecord(
            cmioUniqueID: "A6C57930-38F4-4CD5-B6A8-3F021F60EE97",
            name: "SR2",
            modelID: "iOS Device",
            cmioObjectID: 43,
            isAlive: true,
            hasStreamingError: false,
            isMuxed: true
        )
        let suite = "app.blau.pilot.tests.shared-stream.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: { [phone] },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { _ in .success(()) },
                reEnumerate: { _ in .success(()) }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([cmio], [:]) },
                snapshotForUniqueID: { _ in CMIODeviceSnapshot(objectID: 43, uniqueID: cmio.cmioUniqueID, isAlive: true, hasStreamingError: false) },
                enableScreenCapture: {},
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false
        )

        _ = await supervisor.refreshInventory()
        let byLegacyUUID = supervisor.stream(forTargetID: cmio.cmioUniqueID, preferredName: "SR2")
        let byUDID = supervisor.stream(forTargetID: phone.udid, preferredName: "SR2")
        #expect(byLegacyUUID === byUDID)
    }

    @MainActor
    @Test("A wedged CMIO device automatically triggers targeted per-device USB re-enumeration")
    func wedgedCMIODeviceTriggersPerDeviceUSBReEnumeration() async throws {
        let reEnumeratedSerials = StringCollector()
        let phone = AppleUSBControlDevice(
            udid: "00008150-001214683447801C",
            usbSerial: "00008150001214683447801C",
            name: "Air",
            productType: "iPhone18,4",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 2
        )
        let wedgedCMIO = AppleCMIODeviceRecord(
            cmioUniqueID: "510A94C4-9810-4F80-806C-B997E88727E2",
            name: "Air",
            modelID: "iOS Device",
            cmioObjectID: 41,
            isAlive: false,
            hasStreamingError: true,
            isMuxed: true
        )
        let suite = "app.blau.pilot.tests.wedged-heal.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: { [phone] },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { _ in .success(()) },
                reEnumerate: { serial in
                    await reEnumeratedSerials.append(serial)
                    return .failure(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated"]))
                }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([wedgedCMIO], [:]) },
                snapshotForUniqueID: { _ in CMIODeviceSnapshot(objectID: 41, uniqueID: wedgedCMIO.cmioUniqueID, isAlive: false, hasStreamingError: true) },
                enableScreenCapture: {},
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false
        )

        let session = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        defer { session.stop() }
        let option = IOSCaptureDevice(
            id: phone.udid,
            name: phone.name,
            modelID: "iPhone18,4",
            udid: phone.udid,
            usbSerial: phone.usbSerial,
            cmioUniqueID: wedgedCMIO.cmioUniqueID,
            cmioObjectID: 41,
            readiness: .wedged
        )
        session.connect(option)

        let deadline = ContinuousClock.now + .seconds(3)
        while await reEnumeratedSerials.values.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(await reEnumeratedSerials.values == [phone.usbSerial])
    }

    @Test("PhoneControl recognizes transient USB/lockdownd setup errors for automatic retry")
    func transientUSBErrorClassification() {
        for code in [2, 3, 4, 5, 6, 9] {
            let err = NSError(domain: "PhoneHIDKit.USBPhone", code: code)
            #expect(PhoneControl.isTransientUSBError(err), "code \(code) should be transient")
        }
        #expect(!PhoneControl.isTransientUSBError(NSError(domain: "PhoneHIDKit.USBPhone", code: 1)))
        #expect(!PhoneControl.isTransientUSBError(NSError(domain: NSCocoaErrorDomain, code: 6)))
    }

    @MainActor
    @Test("Stream alias migration upgrades canonicalKey and releases cleanly when all panes close")
    func aliasMigrationUpdatesCanonicalKeyAndReleasesCleanly() async throws {
        let suite = "app.blau.pilot.tests.alias-release.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let phone = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 1
        )
        let cmio = AppleCMIODeviceRecord(
            cmioUniqueID: "A6C57930-38F4-4CD5-B6A8-3F021F60EE97",
            name: "SR2",
            modelID: "iOS Device",
            cmioObjectID: 43,
            isAlive: true,
            hasStreamingError: false,
            isMuxed: true
        )
        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: { [phone] },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { _ in .success(()) },
                reEnumerate: { _ in .success(()) }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([cmio], [:]) },
                snapshotForUniqueID: { _ in nil },
                enableScreenCapture: {},
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false
        )

        // Pane opens using a legacy saved CMIO UUID before the first USB scan completes.
        let initialStream = supervisor.stream(forTargetID: cmio.cmioUniqueID, preferredName: "SR2")
        let pane1 = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        pane1.connect(IOSCaptureDevice(id: cmio.cmioUniqueID, name: "SR2", modelID: "iOS Device", cmioUniqueID: cmio.cmioUniqueID))

        // First USB scan populates the hardware UDID correlation.
        _ = await supervisor.refreshInventory()

        // Second lookup via hardware UDID migrates the existing stream and updates canonicalKey.
        let migratedStream = supervisor.stream(forTargetID: phone.udid, preferredName: "SR2")
        #expect(migratedStream === initialStream)
        #expect(migratedStream.canonicalKey == AppleDeviceIdentity.normalize(phone.udid))

        // Stopping the pane must release the stream cleanly without leaking under the new key.
        pane1.stop()
        #expect(migratedStream.subscriberCount == 0)
        let freshStream = supervisor.stream(forTargetID: phone.udid, preferredName: "SR2")
        #expect(freshStream !== initialStream)
    }

    @MainActor
    @Test("Warm-idle expiry stops the hidden stream and resumes reconciling when visible again")
    func warmIdleExpiryTearsDownAndResumesCleanly() async throws {
        let suite = "app.blau.pilot.tests.warm-idle.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let scanCounter = ScanCallCounter()
        let phone = AppleUSBControlDevice(
            udid: "00008150-0011055E0240401C",
            usbSerial: "000081500011055E0240401C",
            name: "SR2",
            productType: "iPhone18,1",
            paired: true,
            seenByMobileDevice: true,
            activeUSBConfiguration: 5,
            totalUSBConfigurations: 6,
            usbLocationID: 1
        )
        let supervisor = AppleDeviceSupervisor(
            usbBridge: .init(
                fetchUSBDevices: {
                    _ = await scanCounter.increment()
                    return [phone]
                },
                startMonitoring: { _ in },
                stopMonitoring: {},
                requestTrust: { _ in .success(()) },
                reEnumerate: { _ in .success(()) }
            ),
            cmioBridge: .init(
                fetchCMIODevices: { ([], [:]) },
                snapshotForUniqueID: { _ in nil },
                enableScreenCapture: {},
                cameraAuthorizationStatus: { .authorized },
                requestCameraAccess: { true }
            ),
            defaults: defaults,
            updatesSharedCache: false,
            streamWarmIdleGrace: .milliseconds(80)
        )

        let session = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        defer { session.stop() }
        session.connect(IOSCaptureDevice(id: phone.udid, name: "SR2", modelID: "iPhone18,1", udid: phone.udid, usbSerial: phone.usbSerial, readiness: .usbOnly))
        try await Task.sleep(for: .milliseconds(40))

        // Hide pane and wait past the 80ms warm-idle timeout.
        session.suspendPresentation()
        try await Task.sleep(for: .milliseconds(160))
        let scansBeforeResume = await scanCounter.value
        #expect(session.status == .connecting)

        // Becoming visible again must trigger a fresh reconcile immediately.
        session.resumePresentation()
        let deadline = ContinuousClock.now + .seconds(2)
        while await scanCounter.value <= scansBeforeResume, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await scanCounter.value > scansBeforeResume)
    }

    @MainActor
    @Test("Live hardware end-to-end: simultaneous multi-iPhone streaming, pane sharing, workspace switch, and per-device USB self-healing")
    func liveHardwareMultiPaneAndRecoveryEndToEnd() async throws {
        guard ProcessInfo.processInfo.environment["PILOT_LIVE_HARDWARE_TEST"] == "1" else {
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            Issue.record("Camera TCC must be authorized to run PILOT_LIVE_HARDWARE_TEST")
            return
        }

        let suite = "app.blau.pilot.tests.live-e2e.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let supervisor = AppleDeviceSupervisor(defaults: defaults, updatesSharedCache: false)
        supervisor.startMonitoring()
        defer { supervisor.stopMonitoring() }

        let inventory = await supervisor.refreshInventory()
        let usbPhones = inventory.filter { $0.udid != nil && $0.usbSerial != nil }
        #expect(!usbPhones.isEmpty, "Expected at least one physically attached USB iPhone/iPad for live hardware verification (inventory=\(inventory))")
        guard let phoneA = usbPhones.first else { return }

        // 1. Open TWO panes on Phone A simultaneously (must share ONE AppleDeviceStream,
        //    even if Phone A starts in `.usbOnly` right after enabling CMIO screen capture!)
        let paneA1 = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        let paneA2 = DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor)
        defer {
            paneA1.stop()
            paneA2.stop()
        }
        paneA1.connect(phoneA)
        paneA2.connect(phoneA)

        // Also open Phone B if a second physical iPhone is attached.
        let phoneB = usbPhones.dropFirst().first
        let paneB = phoneB.map { _ in DeviceCaptureSession(paneID: UUID(), defaults: defaults, supervisor: supervisor) }
        defer { paneB?.stop() }
        if let phoneB, let paneB {
            paneB.connect(phoneB)
        }

        // Wait for all panes to wake CMIO (or auto-heal via USB re-enumeration), reach .streaming,
        // and deliver live pixel frames.
        let startDeadline = ContinuousClock.now + .seconds(18)
        while ContinuousClock.now < startDeadline {
            let aReady = paneA1.status == .streaming
                && paneA2.status == .streaming
                && paneA1.captureSize != nil
                && paneA2.captureSize != nil
                && paneA1.currentFrame() != nil
            let bReady = paneB == nil || (paneB?.status == .streaming && paneB?.captureSize != nil && paneB?.currentFrame() != nil)
            if aReady && bReady { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(paneA1.status == .streaming, "Pane A1 failed to stream \(phoneA.name): \(String(describing: paneA1.status))")
        #expect(paneA2.status == .streaming, "Pane A2 failed to stream \(phoneA.name): \(String(describing: paneA2.status))")
        #expect(paneA1.captureSize != nil)
        #expect(paneA2.captureSize == paneA1.captureSize)
        #expect(paneA1.currentFrame() != nil)

        // Verify both panes on Phone A share ONE AppleDeviceStream (2 subscribers, 1 session).
        let streamA = supervisor.stream(forTargetID: phoneA.id, preferredName: phoneA.name)
        #expect(streamA.subscriberCount == 2)

        if let phoneB, let paneB {
            #expect(paneB.status == .streaming, "Pane B failed to stream \(phoneB.name): \(String(describing: paneB.status))")
            #expect(paneB.captureSize != nil)
            #expect(paneB.currentFrame() != nil)
        }

        // 2. Simulate workspace switch (suspend both panes on Phone A, then resume A1):
        // stream must stay warm with zero USB drop!
        paneA1.suspendPresentation()
        paneA2.suspendPresentation()
        try await Task.sleep(for: .milliseconds(400))
        paneA1.resumePresentation()
        #expect(paneA1.status == .streaming, "Warm-kept stream must stay .streaming immediately on workspace switch back")
        #expect(paneA1.currentFrame() != nil)

        // 3. Live per-device unprivileged USB self-healing test:
        // Re-enumerate a streaming phone over USB (Phone B if 2+ phones are attached so we also
        // prove sibling Phone A stays uninterrupted; otherwise Phone A while both shared panes
        // stay open) and verify macOS publishes a brand-new CMIOObjectID and Pilot heals back to live frames!
        let recoveryPhone = phoneB ?? phoneA
        let recoveryPane = paneB ?? paneA1
        if let recoverySerial = recoveryPhone.usbSerial {
            let recoveryStream = supervisor.stream(forTargetID: recoveryPhone.id, preferredName: recoveryPhone.name)
            let oldObjectID = recoveryStream.latestDevice?.cmioObjectID
            let resetResult = await supervisor.reEnumerateUSBDevice(serial: recoverySerial, deviceKey: recoveryPhone.id)
            if case .failure(let error) = resetResult {
                Issue.record("Unprivileged per-device USBDeviceReEnumerate failed for \(recoveryPhone.name): \(error)")
            }

            // If a second physical iPhone is attached, verify sibling Phone A stays streaming uninterrupted!
            if phoneB != nil {
                try await Task.sleep(for: .milliseconds(600))
                #expect(paneA1.status == .streaming, "Sibling phone \(phoneA.name) must never drop when \(recoveryPhone.name) resets over USB")
                #expect(paneA1.currentFrame() != nil)
            }

            // Wait for the reset phone to observe a fresh CMIOObjectID (proving USB actually
            // re-enumerated) and automatically heal back to .streaming with fresh live frames!
            let healDeadline = ContinuousClock.now + .seconds(18)
            var observedFreshObjectID = false
            var recoveredFrame: CGImage?
            while ContinuousClock.now < healDeadline {
                let currentObjID = recoveryStream.latestDevice?.cmioObjectID
                if let currentObjID, oldObjectID == nil || currentObjID != oldObjectID {
                    observedFreshObjectID = true
                }
                if observedFreshObjectID,
                   recoveryPane.status == .streaming,
                   let frame = try? await recoveryStream.nextFrame(timeout: 2),
                   frame.width > 0, frame.height > 0 {
                    recoveredFrame = frame
                    break
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            #expect(observedFreshObjectID, "Expected a fresh CMIOObjectID after USBDeviceReEnumerate (old=\(String(describing: oldObjectID)))")
            #expect(recoveryPane.status == .streaming, "\(recoveryPhone.name) failed to auto-heal after USB re-enumeration: \(String(describing: recoveryPane.status))")
            #expect(recoveredFrame != nil, "Expected fresh decoded video frames from \(recoveryPhone.name) after USB self-healing")
            if phoneB == nil {
                // Both shared panes on Phone A must recover together!
                #expect(paneA2.status == .streaming)
            } else {
                // Sibling Phone A STILL streaming smoothly at the end!
                #expect(paneA1.status == .streaming)
                let finalFrameA = try await streamA.nextFrame(timeout: 2)
                #expect(finalFrameA.width > 0 && finalFrameA.height > 0)
            }
        }
    }

    @MainActor
    @Test("Live hardware smoke: USB control plane discovers every physically attached Apple device without lockdownd TLS")
    func liveHardwareUSBControlPlaneSmoke() async throws {
        let bridge = USBPhoneBridge()
        let hardware: [AppleUSBControlDevice] = await withCheckedContinuation { continuation in
            bridge.fetchUSBDevices { devices in
                let mapped = devices.map { device in
                    AppleUSBControlDevice(
                        udid: device.udid,
                        usbSerial: device.usbSerial,
                        name: device.name,
                        productType: device.productType,
                        paired: device.paired,
                        seenByMobileDevice: device.seenByMobileDevice,
                        activeUSBConfiguration: device.activeUSBConfiguration,
                        totalUSBConfigurations: device.totalUSBConfigurations,
                        usbLocationID: device.usbLocationID
                    )
                }
                continuation.resume(returning: mapped)
            }
        }
        guard !hardware.isEmpty else {
            // No physical Apple device plugged in on this host (e.g. CI runner).
            return
        }
        for device in hardware {
            #expect(!device.udid.isEmpty)
            #expect(!device.usbSerial.isEmpty)
            #expect(!device.name.isEmpty)
        }

        let suite = "app.blau.pilot.tests.live-smoke.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let supervisor = AppleDeviceSupervisor(defaults: defaults, updatesSharedCache: false)
        let merged = await supervisor.refreshInventory()
        for hw in hardware {
            let matched = AppleDeviceIdentity.match(preferredID: hw.udid, preferredName: hw.name, in: merged)
            #expect(matched != nil, "Physically connected USB device \(hw.name) (\(hw.udid)) must never be missing from Pilot's inventory")
        }
    }
}

private actor ScanCallCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}

private actor StringCollector {
    private(set) var values: [String] = []
    func append(_ value: String) {
        values.append(value)
    }
}
