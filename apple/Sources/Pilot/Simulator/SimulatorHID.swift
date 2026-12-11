import CoreGraphics
import Foundation
import OSLog
import ObjectiveC

/// Injects touch + keyboard straight into a booted simulator via SimulatorKit's
/// `SimDeviceLegacyHIDClient` and the dlsym'd `IndigoHIDMessageFor*` builders.
/// Coordinates are normalized 0…1. No CGEvent, no Accessibility, no window.
///
/// Reliability & ownership:
/// - Strongly retains the `SimDeviceConnection` (keeping its dedicated
///   `SimServiceContext` alive instead of relying on Apple's poisoned shared cache).
/// - Uses proper Obj-C `alloc`/`init` ownership (`Unmanaged.takeRetainedValue`)
///   so `SimDeviceLegacyHIDClient.deinit` runs and unregisters its HID callbacks.
/// - Subscribes to `sessionResetHandler` and inspects `sendWithMessage` completion
///   errors so Mach-port invalidations and `IndigoLegacyHIDServices` restarts
///   trigger automatic recovery instead of silently dropping all input.
///
/// `@unchecked Sendable`: every send and mutable flag is serialized on `inputQueue`.
final class SimulatorHID: @unchecked Sendable {
    private struct SendableMessage: @unchecked Sendable {
        let pointer: UnsafeMutableRawPointer
    }

    private final class ResetBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var owner: SimulatorHID?

        func attach(_ owner: SimulatorHID) {
            lock.withLock { self.owner = owner }
        }

        func detach() {
            lock.withLock { self.owner = nil }
        }

        func triggerReset() {
            let target = lock.withLock { owner }
            target?.handleSessionResetOnQueue()
        }
    }

    private typealias MouseFunc = @convention(c) (
        UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int32, CGFloat, CGFloat, UInt32
    ) -> UnsafeMutableRawPointer?
    private typealias KeyboardFunc = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias ButtonFunc = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias SendFunc = @convention(c) (
        AnyObject, Selector, UnsafeMutableRawPointer, ObjCBool, AnyObject?, AnyObject?
    ) -> Void

    private let connection: SimDeviceConnection
    private let ownsConnection: Bool
    private let hidClient: NSObject
    private let sendSel: Selector
    private let sendFunc: SendFunc?
    private let resetHIDSessionSel = NSSelectorFromString("resetHIDSession")
    private let mouseFunc: MouseFunc
    private let keyboardFunc: KeyboardFunc?
    private let buttonFunc: ButtonFunc?
    private let inputQueue = DispatchQueue(label: "app.blau.simulator.hid", qos: .userInteractive)
    private let resetBox = ResetBox()
    private let logger = Logger(subsystem: "app.blau.pilot.simulator", category: "hid")

    private var onInvalidated: (@Sendable (String) -> Void)?
    private var isStopped = false
    private var didReportInvalidation = false
    private var consecutiveSendErrors = 0

    /// Digitizer HID target — the value that's honored for touch on Xcode 26/27.
    private static let touchTarget: UInt32 = 0x32
    /// Hardware-button HID target used by SimulatorKit.
    private static let hardwareButtonTarget: UInt32 = 0x33
    private static let maxConsecutiveSendErrors = 2

    convenience init(
        deviceUDID: String,
        onInvalidated: (@Sendable (String) -> Void)? = nil
    ) throws {
        let connection = try SimPrivateFrameworks.openConnection(udid: deviceUDID)
        do {
            try self.init(connection: connection, ownsConnection: true, onInvalidated: onInvalidated)
        } catch {
            connection.invalidate()
            throw error
        }
    }

    init(
        connection: SimDeviceConnection,
        ownsConnection: Bool = false,
        onInvalidated: (@Sendable (String) -> Void)? = nil
    ) throws {
        SimPrivateFrameworks.load()
        if let problem = connection.healthProblem() {
            throw Self.error(1, problem.logDescription)
        }
        guard let mousePtr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IndigoHIDMessageForMouseNSEvent") else {
            throw Self.error(2, "IndigoHIDMessageForMouseNSEvent unavailable")
        }
        self.connection = connection
        self.ownsConnection = ownsConnection
        self.onInvalidated = onInvalidated
        self.mouseFunc = unsafeBitCast(mousePtr, to: MouseFunc.self)
        self.keyboardFunc = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IndigoHIDMessageForKeyboardArbitrary")
            .map { unsafeBitCast($0, to: KeyboardFunc.self) }
        self.buttonFunc = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IndigoHIDMessageForButton")
            .map { unsafeBitCast($0, to: ButtonFunc.self) }

        let resetBox = self.resetBox
        let clientObj = try Self.createHIDClient(
            device: connection.device,
            resetQueue: inputQueue,
            resetBox: resetBox
        )
        self.hidClient = clientObj

        let sendSel = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
        self.sendSel = sendSel
        if let cls = object_getClass(clientObj),
           let sendIMP = class_getMethodImplementation(cls, sendSel) {
            self.sendFunc = unsafeBitCast(sendIMP, to: SendFunc.self)
        } else {
            self.sendFunc = nil
        }

        resetBox.attach(self)
    }

    deinit {
        resetBox.detach()
        scrollEndWork?.cancel()
        if ownsConnection {
            connection.invalidate()
        }
    }

    func stop() {
        resetBox.detach()
        inputQueue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.onInvalidated = nil
            self.scrollEndWork?.cancel()
            self.scrollEndWork = nil
            self.scrollActive = false
            if self.ownsConnection {
                self.connection.invalidate()
            }
        }
    }

    private static func createHIDClient(
        device: NSObject,
        resetQueue: DispatchQueue,
        resetBox: ResetBox
    ) throws -> NSObject {
        guard let hidClass = NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") as? NSObject.Type else {
            throw Self.error(3, "SimDeviceLegacyHIDClient not found")
        }
        guard let msgSendPtr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend") else {
            throw Self.error(4, "objc_msgSend not found")
        }

        typealias AllocFunc = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
        let allocSel = NSSelectorFromString("alloc")
        let allocFn = unsafeBitCast(msgSendPtr, to: AllocFunc.self)

        return try autoreleasepool {
            guard let rawAllocated = allocFn(hidClass, allocSel) else {
                throw Self.error(4, "Cannot allocate HID client")
            }

            let initWithResetSel = NSSelectorFromString(
                "initWithDevice:sessionResetQueue:error:sessionResetHandler:"
            )
            if hidClass.instancesRespond(to: initWithResetSel) {
                // Exact signature: `@48@0:8@16@24^@32@?40`
                typealias InitResetFunc = @convention(c) (
                    UnsafeMutableRawPointer,
                    Selector,
                    AnyObject,
                    AnyObject?,
                    AutoreleasingUnsafeMutablePointer<NSError?>,
                    AnyObject?
                ) -> Unmanaged<AnyObject>?
                let initFn = unsafeBitCast(msgSendPtr, to: InitResetFunc.self)
                let resetBlock: @convention(block) () -> Void = {
                    resetBox.triggerReset()
                }
                var err: NSError?
                let created = initFn(
                    rawAllocated,
                    initWithResetSel,
                    device,
                    resetQueue as AnyObject,
                    &err,
                    resetBlock as AnyObject
                )
                if let err { throw err }
                guard let clientObj = created?.takeRetainedValue() as? NSObject else {
                    throw Self.error(5, "Failed to create HID client")
                }
                return clientObj
            }

            let initSel = NSSelectorFromString("initWithDevice:error:")
            guard hidClass.instancesRespond(to: initSel) else {
                throw Self.error(4, "SimDeviceLegacyHIDClient initializer unavailable")
            }
            typealias InitFunc = @convention(c) (
                UnsafeMutableRawPointer,
                Selector,
                AnyObject,
                AutoreleasingUnsafeMutablePointer<NSError?>
            ) -> Unmanaged<AnyObject>?
            let initFn = unsafeBitCast(msgSendPtr, to: InitFunc.self)
            var err: NSError?
            let created = initFn(rawAllocated, initSel, device, &err)
            if let err { throw err }
            guard let clientObj = created?.takeRetainedValue() as? NSObject else {
                throw Self.error(5, "Failed to create HID client")
            }
            return clientObj
        }
    }

    // MARK: - Touch / gestures

    enum TouchPhase { case down, move, up }

    /// Edge values for `IndigoHIDMessageForMouseNSEvent`. `.bottom` makes iOS
    /// recognize a swipe up from the bottom edge as the Home gesture.
    enum Edge: UInt32 { case none = 0, left = 1, top = 2, bottom = 3, right = 4 }

    private func eventType(_ phase: TouchPhase) -> Int32 { phase == .up ? 2 : 1 }
    private func clamp(_ v: Double) -> Double { min(max(v, 0.001), 0.999) }

    /// Single-finger touch at normalized (x, y) in 0…1.
    func sendTouch(_ phase: TouchPhase, x: Double, y: Double, edge: Edge = .none) {
        // The C builder rejects "dragged" (6); down and move both use 1, up uses 2.
        var point = CGPoint(x: clamp(x), y: clamp(y))
        guard let msg = mouseFunc(&point, nil, Self.touchTarget, eventType(phase), 1.0, 1.0, edge.rawValue) else { return }
        enqueueMessage(SendableMessage(pointer: msg))
    }

    /// Two-finger touch (pinch / multi-touch) at normalized coords.
    func sendMultiTouch(_ phase: TouchPhase, x1: Double, y1: Double, x2: Double, y2: Double) {
        var p1 = CGPoint(x: clamp(x1), y: clamp(y1))
        var p2 = CGPoint(x: clamp(x2), y: clamp(y2))
        guard let msg = mouseFunc(&p1, &p2, Self.touchTarget, eventType(phase), 1.0, 1.0, 0) else { return }
        enqueueMessage(SendableMessage(pointer: msg))
    }

    /// Press the simulator's hardware Home button. Older SimulatorKit versions
    /// without the button builder fall back to a bottom-edge swipe.
    func sendHome() {
        if let buttonFunc {
            let homeKey: UInt32 = 0
            guard let down = buttonFunc(homeKey, 1, Self.hardwareButtonTarget) else {
                sendHomeSwipe()
                return
            }
            guard let up = buttonFunc(homeKey, 2, Self.hardwareButtonTarget) else {
                free(down)
                sendHomeSwipe()
                return
            }
            let downMessage = SendableMessage(pointer: down)
            let upMessage = SendableMessage(pointer: up)
            inputQueue.async { [weak self] in
                guard let self, !self.isStopped else {
                    free(downMessage.pointer)
                    free(upMessage.pointer)
                    return
                }
                self.rawSend(downMessage.pointer)
                Thread.sleep(forTimeInterval: 0.06)
                guard !self.isStopped else {
                    free(upMessage.pointer)
                    return
                }
                self.rawSend(upMessage.pointer)
            }
            return
        }
        sendHomeSwipe()
    }

    private func sendHomeSwipe() {
        inputQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let points = [0.999, 0.92, 0.80, 0.66, 0.50]
            self.rawTouch(1, CGPoint(x: 0.5, y: points[0]), edge: .bottom)
            for y in points.dropFirst() {
                Thread.sleep(forTimeInterval: 0.018)
                guard !self.isStopped else { return }
                self.rawTouch(1, CGPoint(x: 0.5, y: y), edge: .bottom)
            }
            Thread.sleep(forTimeInterval: 0.018)
            guard !self.isStopped else { return }
            self.rawTouch(2, CGPoint(x: 0.5, y: points[points.count - 1]), edge: .bottom)
        }
    }

    // MARK: Scroll — a stateful synthesized drag (serve-sim technique)

    private var scrollActive = false
    private var scrollAnchor = CGPoint(x: 0.5, y: 0.5)
    private var scrollFinger = CGPoint(x: 0.5, y: 0.5)
    private var scrollEndWork: DispatchWorkItem?
    private static let scrollGain = 1.6
    private static let scrollEdgeMargin = 0.08
    private static let scrollIdle = 0.12

    /// `dx`/`dy` are NORMALIZED deltas (fraction of the screen); `anchor` is the
    /// cursor in 0…1, so iOS hit-tests the scroll view under the pointer.
    func sendScroll(normalizedDX dx: Double, normalizedDY dy: Double, anchorX: Double, anchorY: Double) {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        // The finger moves opposite to the content.
        let stepX = -dx * Self.scrollGain
        let stepY = -dy * Self.scrollGain
        let anchor = CGPoint(x: clamp(anchorX), y: clamp(anchorY))
        inputQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if !self.scrollActive {
                self.scrollAnchor = anchor
                self.scrollFinger = anchor
                self.rawTouch(1, self.scrollFinger)
                self.scrollActive = true
            }
            var next = CGPoint(x: self.scrollFinger.x + stepX, y: self.scrollFinger.y + stepY)
            // Near an edge: lift, re-anchor under the cursor, keep going.
            if next.x <= Self.scrollEdgeMargin || next.x >= 1 - Self.scrollEdgeMargin ||
               next.y <= Self.scrollEdgeMargin || next.y >= 1 - Self.scrollEdgeMargin {
                self.rawTouch(2, self.scrollFinger)
                self.scrollFinger = self.scrollAnchor
                self.rawTouch(1, self.scrollFinger)
                next = CGPoint(x: self.scrollFinger.x + stepX, y: self.scrollFinger.y + stepY)
            }
            self.scrollFinger = CGPoint(x: self.clamp(next.x), y: self.clamp(next.y))
            self.rawTouch(1, self.scrollFinger)

            self.scrollEndWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isStopped, self.scrollActive else { return }
                self.rawTouch(2, self.scrollFinger)
                self.scrollActive = false
            }
            self.scrollEndWork = work
            self.inputQueue.asyncAfter(deadline: .now() + Self.scrollIdle, execute: work)
        }
    }

    /// Synchronous single-finger touch (call only on `inputQueue`).
    private func rawTouch(_ type: Int32, _ point: CGPoint, edge: Edge = .none) {
        var p = CGPoint(x: clamp(point.x), y: clamp(point.y))
        if let msg = mouseFunc(&p, nil, Self.touchTarget, type, 1.0, 1.0, edge.rawValue) { rawSend(msg) }
    }

    // MARK: - Keyboard

    /// Send a USB HID keyboard event (Usage Page 0x07) by raw usage code.
    func sendKeyUsage(_ usage: UInt32, down: Bool) {
        guard let keyboardFunc, let msg = keyboardFunc(usage, down ? 1 : 2) else { return }
        enqueueMessage(SendableMessage(pointer: msg))
    }

    // MARK: - Send & Recovery

    private func enqueueMessage(_ message: SendableMessage) {
        inputQueue.async { [weak self] in
            guard let self, !self.isStopped else {
                free(message.pointer)
                return
            }
            self.rawSend(message.pointer)
        }
    }

    private func rawSend(_ msg: UnsafeMutableRawPointer) {
        guard !isStopped, let sendFunc else {
            free(msg)
            return
        }
        let completion: @convention(block) (NSError?) -> Void = { [weak self] err in
            guard let self, !self.isStopped else { return }
            self.handleSendCompletionOnQueue(error: err)
        }
        sendFunc(hidClient, sendSel, msg, ObjCBool(true), inputQueue as AnyObject, completion as AnyObject)
    }

    private func handleSessionResetOnQueue() {
        guard !isStopped else { return }
        logger.warning("simulator HID session reset by SimulatorKit")
        reportInvalidationOnQueue("HID session reset")
    }

    private func handleSendCompletionOnQueue(error: NSError?) {
        guard !isStopped else { return }
        guard let error else {
            consecutiveSendErrors = 0
            return
        }
        consecutiveSendErrors += 1
        let description = error.localizedDescription
        logger.warning("simulator HID send failed (\(self.consecutiveSendErrors)): \(description, privacy: .public)")

        if hidClient.responds(to: resetHIDSessionSel) {
            hidClient.perform(resetHIDSessionSel)
        }
        if consecutiveSendErrors >= Self.maxConsecutiveSendErrors || connection.healthProblem() != nil {
            reportInvalidationOnQueue("HID send failed: \(description)")
        }
    }

    private func reportInvalidationOnQueue(_ reason: String) {
        guard !isStopped, !didReportInvalidation else { return }
        didReportInvalidation = true
        let callback = onInvalidated
        onInvalidated = nil
        callback?(reason)
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SimulatorHID", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// macOS virtual key codes (`NSEvent.keyCode`) → USB HID usage codes (page 0x07).
enum HIDKeyMap {
    /// Modifier usages, so the host view can press/release them on `flagsChanged`.
    static let leftShift: UInt32 = 0xE1
    static let leftControl: UInt32 = 0xE0
    static let leftOption: UInt32 = 0xE2
    static let leftCommand: UInt32 = 0xE3

    static func usage(forKeyCode keyCode: UInt16) -> UInt32? { table[keyCode] }

    private static let table: [UInt16: UInt32] = [
        0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, // a b c d e
        0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B, 0x22: 0x0C, 0x26: 0x0D, // f g h i j
        0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, // k l m n o
        0x23: 0x13, 0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, // p q r s t
        0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B, 0x10: 0x1C, // u v w x y
        0x06: 0x1D,                                                  // z
        0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, // 1 2 3 4 5
        0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25, 0x19: 0x26, 0x1D: 0x27, // 6 7 8 9 0
        0x24: 0x28, // return
        0x35: 0x29, // escape
        0x33: 0x2A, // delete (backspace)
        0x30: 0x2B, // tab
        0x31: 0x2C, // space
        0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31, // - = [ ] \
        0x29: 0x33, 0x27: 0x34, 0x32: 0x35, 0x2B: 0x36, 0x2F: 0x37, // ; ' ` , .
        0x2C: 0x38, // /
        0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52, // → ← ↓ ↑
    ]
}
