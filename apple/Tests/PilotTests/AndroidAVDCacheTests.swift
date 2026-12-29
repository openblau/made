import CoreGraphics
import Foundation
import Testing
@testable import Pilot

/// The serial→AVD-name cache step behind the Android Simulator picker's 2 s
/// poll. Correlating a serial costs one `adb emu avd name` subprocess, so the
/// step must query each running emulator exactly once — while still evicting
/// stale serials, because adb reuses `emulator-55xx` serials across instances.
@Suite("AndroidDeviceSession AVD-name cache")
struct AndroidAVDCacheTests {
    @Test
    func cachedSerialsAreNotReQueried() {
        var queried: [String] = []
        let updated = AndroidDeviceSession.updatedAVDNames(
            cached: ["emulator-5554": "Pixel_7_API_34"],
            runningSerials: ["emulator-5554", "emulator-5556"],
            query: { serial in
                queried.append(serial)
                return "Medium_Phone_API_35"
            }
        )
        #expect(queried == ["emulator-5556"])
        #expect(updated == [
            "emulator-5554": "Pixel_7_API_34",
            "emulator-5556": "Medium_Phone_API_35",
        ])
    }

    @Test
    func evictsSerialsNoLongerRunning() {
        // emulator-5554 stopped; its serial can be reused by a different AVD,
        // so the stale mapping must not survive into the next scan.
        let updated = AndroidDeviceSession.updatedAVDNames(
            cached: ["emulator-5554": "Pixel_7_API_34", "emulator-5556": "Medium_Phone_API_35"],
            runningSerials: ["emulator-5556"],
            query: { _ in
                Issue.record("running serials were already cached; nothing should be queried")
                return nil
            }
        )
        #expect(updated == ["emulator-5556": "Medium_Phone_API_35"])
    }

    @Test
    func failedQueryStaysUncachedAndIsRetried() {
        var attempts = 0
        let first = AndroidDeviceSession.updatedAVDNames(
            cached: [:],
            runningSerials: ["emulator-5554"],
            query: { _ in
                attempts += 1
                return nil
            }
        )
        #expect(first.isEmpty)
        let second = AndroidDeviceSession.updatedAVDNames(
            cached: first,
            runningSerials: ["emulator-5554"],
            query: { _ in
                attempts += 1
                return "Pixel_7_API_34"
            }
        )
        #expect(attempts == 2)
        #expect(second == ["emulator-5554": "Pixel_7_API_34"])
    }

    @Test
    func rotationPollPolicyBacksOffInSteadyStateAndPausesWhenHidden() {
        var policy = AndroidDeviceSession.RotationPollPolicy()
        #expect(policy.currentIntervalSeconds == 2)
        policy.recordUnchanged()
        #expect(policy.currentIntervalSeconds == 3)
        policy.recordUnchanged()
        #expect(policy.currentIntervalSeconds == 4)
        policy.recordUnchanged()
        #expect(policy.currentIntervalSeconds == 5)
        policy.recordUnchanged()
        #expect(policy.currentIntervalSeconds == 5)

        policy.recordChange()
        #expect(policy.currentIntervalSeconds == 2)

        #expect(AndroidDeviceSession.RotationPollPolicy.shouldPoll(status: .streaming, isSuspended: false, isAppHidden: false))
        #expect(!AndroidDeviceSession.RotationPollPolicy.shouldPoll(status: .streaming, isSuspended: true, isAppHidden: false))
        #expect(!AndroidDeviceSession.RotationPollPolicy.shouldPoll(status: .streaming, isSuspended: false, isAppHidden: true))
        #expect(!AndroidDeviceSession.RotationPollPolicy.shouldPoll(status: .connecting("Pixel"), isSuspended: false, isAppHidden: false))
        #expect(!AndroidDeviceSession.RotationPollPolicy.shouldPoll(status: .failed("err"), isSuspended: false, isAppHidden: false))
    }

    @Test
    func spsDimensionChangeReconcilesOrientationImmediately() {
        let phoneNatural = CGSize(width: 1_080, height: 2_400)
        // Portrait stream while portrait rotation -> no change.
        #expect(AndroidDeviceSession.reconciledRotationForStreamDimensions(
            currentRotation: 0,
            naturalSize: phoneNatural,
            streamDimensions: CGSize(width: 720, height: 1_600)
        ) == nil)
        // Landscape stream while portrait rotation -> flips immediately to landscape (1).
        #expect(AndroidDeviceSession.reconciledRotationForStreamDimensions(
            currentRotation: 0,
            naturalSize: phoneNatural,
            streamDimensions: CGSize(width: 1_600, height: 720)
        ) == 1)
        // Portrait stream while landscape rotation -> flips immediately back to portrait (0).
        #expect(AndroidDeviceSession.reconciledRotationForStreamDimensions(
            currentRotation: 1,
            naturalSize: phoneNatural,
            streamDimensions: CGSize(width: 720, height: 1_600)
        ) == 0)

        // Landscape-natural tablet (rotation 0 = landscape).
        let tabletNatural = CGSize(width: 2_560, height: 1_600)
        #expect(AndroidDeviceSession.reconciledRotationForStreamDimensions(
            currentRotation: 0,
            naturalSize: tabletNatural,
            streamDimensions: CGSize(width: 1_600, height: 1_000)
        ) == nil)
        #expect(AndroidDeviceSession.reconciledRotationForStreamDimensions(
            currentRotation: 0,
            naturalSize: tabletNatural,
            streamDimensions: CGSize(width: 1_000, height: 1_600)
        ) == 1)
    }
}
