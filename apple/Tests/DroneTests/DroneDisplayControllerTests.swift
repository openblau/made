import Foundation
import Testing

@Suite("Drone display.v1 protocol and controller")
struct DroneDisplayControllerTests {
    @Test("displayResize request and result validate bounds and round-trip through DroneEnvelope")
    func displayMessagesValidateAndRoundTrip() throws {
        let requestID = UUID()
        let resize = DroneDisplayResizeRequest.resize(width: 1440, height: 900, scaleFactor: 2)
        let envelope = DroneEnvelope(kind: .displayResize, requestID: requestID, body: .displayResize(resize))
        try envelope.validate()

        let encoded = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(DroneEnvelope.self, from: encoded)
        #expect(decoded == envelope)

        let restore = DroneEnvelope(kind: .displayResize, requestID: requestID, body: .displayResize(.restore()))
        try restore.validate()

        let result = DroneDisplayResizeResult(
            applied: true, width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800,
            isHiDPI: true, restoredPreviousMode: false, reason: "matched_display_mode"
        )
        let resultEnvelope = DroneEnvelope(kind: .displayResizeResult, requestID: requestID, body: .displayResizeResult(result))
        try resultEnvelope.validate()
        let decodedResult = try JSONDecoder().decode(DroneEnvelope.self, from: try JSONEncoder().encode(resultEnvelope))
        #expect(decodedResult == resultEnvelope)

        // Reject out-of-bounds dimensions, bad scale factor, and restore with dimensions.
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneDisplayResizeRequest.resize(width: 320, height: 900, scaleFactor: 2).validate()
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneDisplayResizeRequest.resize(width: 1440, height: 900, scaleFactor: 3).validate()
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneDisplayResizeRequest(action: .restore, width: 1440, height: 900).validate()
        }
        // Must not carry a sessionID or lease.
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneEnvelope(
                kind: .displayResize,
                requestID: requestID,
                sessionID: DroneSessionID(rawValue: UUID()),
                body: .displayResize(resize)
            ).validate()
        }
    }

    @Test("selectBestMode prefers exact match, HiDPI, aspect ratio, and desktop-usable modes")
    func selectsBestDisplayMode() throws {
        let modes = [
            DroneDisplayModeCandidate(key: "lowres-1440", width: 1440, height: 900, pixelWidth: 1440, pixelHeight: 900, refreshRate: 60),
            DroneDisplayModeCandidate(key: "hidpi-1440-60", width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800, refreshRate: 60),
            DroneDisplayModeCandidate(key: "hidpi-1440-120", width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800, refreshRate: 120),
            DroneDisplayModeCandidate(key: "unusable-1440", width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800, refreshRate: 240, isUsableForDesktopGUI: false),
            DroneDisplayModeCandidate(key: "16x9-1920", width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
            DroneDisplayModeCandidate(key: "4x3-1280", width: 1280, height: 960, pixelWidth: 2560, pixelHeight: 1920, refreshRate: 60),
        ]

        let exactHiDPI = try #require(DroneDisplayController.selectBestMode(
            from: modes, targetWidth: 1440, targetHeight: 900, preferHiDPI: true
        ))
        #expect(exactHiDPI.key == "hidpi-1440-120")

        let exact1x = try #require(DroneDisplayController.selectBestMode(
            from: modes, targetWidth: 1440, targetHeight: 900, preferHiDPI: false
        ))
        #expect(exact1x.key == "lowres-1440")

        let aspectMatch = try #require(DroneDisplayController.selectBestMode(
            from: modes, targetWidth: 1600, targetHeight: 900, preferHiDPI: true
        ))
        #expect(aspectMatch.key == "16x9-1920")
    }

    @Test("DroneDisplayController saves original mode, rate-limits bursts, respects multi-controller leases, and restores on release")
    func controllerResizesRateLimitsAndRestores() async {
        let initial = DroneDisplayModeCandidate(key: "orig-2560", width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880)
        let compact = DroneDisplayModeCandidate(key: "hidpi-1440", width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800)
        let medium = DroneDisplayModeCandidate(key: "hidpi-1920", width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160)
        let backend = FakeDisplayBackend(displayID: 7, current: initial, modes: [initial, compact, medium])

        let clock = MutableClock(Date(timeIntervalSince1970: 1_000))
        let controller = DroneDisplayController(
            backend: backend,
            now: { clock.now },
            minimumResizeInterval: 0.4
        )
        let controllerA = UUID()
        let controllerB = UUID()

        // First resize succeeds and saves original 2560x1440.
        let r1 = await controller.handle(.resize(width: 1440, height: 900, scaleFactor: 2), controllerID: controllerA)
        #expect(r1.applied)
        #expect(r1.width == 1440 && r1.height == 900 && r1.isHiDPI)
        #expect(backend.currentKey == "hidpi-1440")

        // Immediate second resize within 0.4s is rate-limited.
        let r2 = await controller.handle(.resize(width: 1920, height: 1080, scaleFactor: 2), controllerID: controllerB)
        #expect(!r2.applied)
        #expect(r2.reason == "rate_limited")

        // Advancing clock past minimum interval applies new mode and registers controller B.
        clock.advance(by: 0.5)
        let r3 = await controller.handle(.resize(width: 1920, height: 1080, scaleFactor: 2), controllerID: controllerB)
        #expect(r3.applied)
        #expect(r3.width == 1920 && r3.height == 1080)
        #expect(backend.currentKey == "hidpi-1920")

        // Releasing controller A does not restore while controller B still holds a lease.
        let releasedA = await controller.releaseController(controllerA)
        #expect(releasedA.isEmpty)
        #expect(backend.currentKey == "hidpi-1920")

        // Releasing controller B restores the original 2560x1440 mode.
        let releasedB = await controller.releaseController(controllerB)
        #expect(releasedB == [7])
        #expect(backend.currentKey == "orig-2560")
    }

    @Test("Explicit restore returns display to original mode")
    func explicitRestoreReturnsOriginalMode() async {
        let initial = DroneDisplayModeCandidate(key: "orig-2560", width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880)
        let target = DroneDisplayModeCandidate(key: "hidpi-1280", width: 1280, height: 800, pixelWidth: 2560, pixelHeight: 1600)
        let backend = FakeDisplayBackend(displayID: 1, current: initial, modes: [initial, target])
        let controller = DroneDisplayController(backend: backend, minimumResizeInterval: 0)
        let peer = UUID()

        let resized = await controller.handle(.resize(width: 1280, height: 800, scaleFactor: 2), controllerID: peer)
        #expect(resized.applied)
        #expect(backend.currentKey == "hidpi-1280")

        let restored = await controller.handle(.restore(), controllerID: peer)
        #expect(restored.applied && restored.restoredPreviousMode)
        #expect(restored.width == 2560 && restored.height == 1440)
        #expect(backend.currentKey == "orig-2560")
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { self.current = start }

    var now: Date { lock.withLock { current } }

    func advance(by interval: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(interval) }
    }
}

private final class FakeDisplayBackend: DroneDisplayBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let displayID: UInt32
    private var current: DroneDisplayModeCandidate
    private let modes: [DroneDisplayModeCandidate]

    init(displayID: UInt32, current: DroneDisplayModeCandidate, modes: [DroneDisplayModeCandidate]) {
        self.displayID = displayID
        self.current = current
        self.modes = modes
    }

    var currentKey: String { lock.withLock { current.key } }

    func mainDisplayID() -> UInt32? { displayID }

    func currentMode(for displayID: UInt32) -> DroneDisplayModeCandidate? {
        guard displayID == self.displayID else { return nil }
        return lock.withLock { current }
    }

    func availableModes(for displayID: UInt32) -> [DroneDisplayModeCandidate] {
        guard displayID == self.displayID else { return [] }
        return modes
    }

    func applyMode(key: String, to displayID: UInt32) -> Bool {
        guard displayID == self.displayID,
              let next = modes.first(where: { $0.key == key }) else { return false }
        lock.withLock { current = next }
        return true
    }
}
