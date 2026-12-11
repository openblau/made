import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import OSLog
import ObjectiveC

/// Headless simulator screen capture via direct framebuffer `IOSurface` access.
/// Registers SimulatorKit screen callbacks on the booted device's
/// `com.apple.framebuffer.display` and/or `com.apple.framebuffer.server`
/// (`SimScreenAdapter`) IO ports, wraps the live `IOSurface` zero-copy into a
/// `CVPixelBuffer`, and enqueues it straight into the display layer.
///
/// Ownership & invalidation:
/// - Owns a dedicated, strongly-retained `SimDeviceConnection` (fresh
///   `SimServiceContext`, never Apple's poisoned `sharedServiceContext` cache).
/// - Unregisters every `SimScreen` and `SimScreenAdapter` ROCKit callback in
///   both `stop()` and `deinit`, eliminating `SimRenderServer` stale-UUID
///   callback assertions.
/// - Continuously verifies `SimServiceContext.valid`, `SimDevice.stateString`,
///   `SimDevice.bootGeneration`, `SimDeviceIOClient` generations, and live
///   `IOSurface` availability — reporting invalidation once via `onInvalidated`
///   so `SimulatorSession` can rebuild cleanly from scratch.
///
/// `@unchecked Sendable`: all mutable Obj-C state is confined to `captureQueue`;
/// the display-layer renderer's `enqueue` is the supported off-main sink.
final class SimulatorFramebuffer: NSObject, @unchecked Sendable {
    private struct SurfaceToken: Equatable {
        let surfaceID: IOSurfaceID
        let seed: UInt32
    }

    private let renderer: AVSampleBufferVideoRenderer
    /// Called on `captureQueue` with the framebuffer pixel size, so the pane can
    /// map input coordinates against the right aspect ratio.
    private let onSize: @Sendable (Int, Int) -> Void
    /// Called at most once when the underlying CoreSimulator / SimRenderServer
    /// connection goes stale, reboots, or shuts down.
    private let onInvalidated: (@Sendable (SimConnectionInvalidationReason) -> Void)?
    private let logger = Logger(subsystem: "app.blau.pilot.simulator", category: "framebuffer")

    private let captureQueue = DispatchQueue(label: "app.blau.simulator.framebuffer", qos: .userInteractive)
    private let adapterEnumerationQueue = DispatchQueue(label: "app.blau.simulator.framebuffer.adapter", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()

    private var connection: SimDeviceConnection?
    private var ioClient: NSObject?
    private var descriptors: [NSObject] = []
    private var screenAdapters: [NSObject] = []
    private var cachedBestDescriptor: NSObject?
    private var callbackUUIDs: [ObjectIdentifier: NSUUID] = [:]
    private var adapterCallbackUUIDs: [ObjectIdentifier: NSUUID] = [:]
    private var lastSurfaceTokens: [ObjectIdentifier: SurfaceToken] = [:]
    private var cachedFormat: CMVideoFormatDescription?
    private var cachedFormatWidth = 0
    private var cachedFormatHeight = 0
    private var frameCount: UInt64 = 0
    private var lastCaptureMs: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    private var isPaused = false
    private var isStopped = false
    private var didReportInvalidation = false
    private var healthTicks = 0
    private var consecutiveMissingSurfaceChecks = 0
    private(set) var width = 0
    private(set) var height = 0

    private static let idleIntervalMs: UInt64 = 200
    private static let healthCheckTickInterval = 5 // ~1s at 200ms cadence
    private static let maxMissingSurfaceChecks = 3 // ~3s before declaring surface stale
    private static let adapterEnumerationTimeout: DispatchTimeInterval = .seconds(2)

    private static nonisolated(unsafe) let msgSendPtr: UnsafeMutableRawPointer? = dlsym(
        UnsafeMutableRawPointer(bitPattern: -2),
        "objc_msgSend"
    )
    private static let framebufferSurfaceSel = NSSelectorFromString("framebufferSurface")
    private static let portIdentifierSel = NSSelectorFromString("portIdentifier")
    private static let descriptorSel = NSSelectorFromString("descriptor")
    private static let screenPropertiesSel = NSSelectorFromString("screenProperties")
    private static let screenIDSel = NSSelectorFromString("screenID")
    private static let registerScreenCallbacksSel = NSSelectorFromString(
        "registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:"
    )
    private static let unregisterScreenCallbacksSel = NSSelectorFromString(
        "unregisterScreenCallbacksWithUUID:"
    )
    private static let enumerateScreensSel = NSSelectorFromString(
        "enumerateScreensWithCompletionQueue:completionHandler:"
    )
    private static let registerScreenAdapterCallbacksSel = NSSelectorFromString(
        "registerScreenAdapterCallbacksWithUUID:callbackQueue:screenConnectedCallback:screenWillDisconnectCallback:"
    )
    private static let unregisterScreenAdapterCallbacksSel = NSSelectorFromString(
        "unregisterScreenAdapterCallbacksWithUUID:"
    )

    private let pixelBufferAttributes: CFDictionary = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
    ] as CFDictionary

    init(
        renderer: AVSampleBufferVideoRenderer,
        onSize: @escaping @Sendable (Int, Int) -> Void,
        onInvalidated: (@Sendable (SimConnectionInvalidationReason) -> Void)? = nil
    ) {
        self.renderer = renderer
        self.onSize = onSize
        self.onInvalidated = onInvalidated
        super.init()
        captureQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        runOnCaptureQueueSync {
            cleanupOnQueue()
        }
    }

    func start(deviceUDID: String, paused: Bool = false) throws {
        let connection = try SimPrivateFrameworks.openConnection(udid: deviceUDID)
        do {
            try start(connection: connection, paused: paused)
        } catch {
            connection.invalidate()
            throw error
        }
    }

    func start(connection: SimDeviceConnection, paused: Bool = false) throws {
        try runOnCaptureQueueSync {
            isStopped = false
            didReportInvalidation = false
            isPaused = paused
            healthTicks = 0
            consecutiveMissingSurfaceChecks = 0

            if let problem = connection.healthProblem() {
                throw error(2, problem.logDescription)
            }
            guard let io = connection.ioClient() else {
                throw error(3, "Failed to get simulator IO client")
            }
            if let problem = connection.healthProblem(ioClient: io) {
                throw error(4, problem.logDescription)
            }

            self.connection = connection
            self.ioClient = io

            do {
                try wireUpFramebufferOnQueue()
            } catch {
                cleanupOnQueue()
                throw error
            }

            connection.startObservingInvalidation { [weak self] reason in
                guard let self else { return }
                self.captureQueue.async { [weak self] in
                    self?.handleInvalidationOnQueue(reason)
                }
            }

            if !isPaused {
                startIdleTimerOnQueue()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        captureQueue.async { [weak self] in
            guard let self, !self.isStopped, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                self.stopIdleTimerOnQueue()
            } else if self.ioClient != nil {
                self.startIdleTimerOnQueue()
                self.verifyConnectionHealthOnQueue()
                if !self.isStopped {
                    self.captureFrame(force: true)
                }
            }
        }
    }

    func stop() {
        runOnCaptureQueueSync {
            cleanupOnQueue()
        }
    }

    // MARK: - Teardown (captureQueue)

    private func runOnCaptureQueueSync<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try work()
        }
        return try captureQueue.sync(execute: work)
    }

    private func cleanupOnQueue() {
        isStopped = true
        stopIdleTimerOnQueue()
        unregisterAllCallbacksOnQueue()
        cachedBestDescriptor = nil
        cachedFormat = nil
        cachedFormatWidth = 0
        cachedFormatHeight = 0
        lastSurfaceTokens.removeAll()
        ioClient = nil
        let existingConnection = connection
        connection = nil
        existingConnection?.invalidate()
    }

    private func unregisterAllCallbacksOnQueue() {
        for desc in descriptors where desc.responds(to: Self.unregisterScreenCallbacksSel) {
            if let uuid = callbackUUIDs[ObjectIdentifier(desc)] {
                desc.perform(Self.unregisterScreenCallbacksSel, with: uuid)
            }
        }
        callbackUUIDs.removeAll()
        descriptors.removeAll()

        for adapter in screenAdapters where adapter.responds(to: Self.unregisterScreenAdapterCallbacksSel) {
            if let uuid = adapterCallbackUUIDs[ObjectIdentifier(adapter)] {
                adapter.perform(Self.unregisterScreenAdapterCallbacksSel, with: uuid)
            }
        }
        adapterCallbackUUIDs.removeAll()
        screenAdapters.removeAll()
    }

    private func handleInvalidationOnQueue(_ reason: SimConnectionInvalidationReason) {
        guard !isStopped, !didReportInvalidation else { return }
        didReportInvalidation = true
        logger.warning("simulator framebuffer invalidated: \(reason.logDescription, privacy: .public)")
        cleanupOnQueue()
        onInvalidated?(reason)
    }

    // MARK: - Wiring (captureQueue)

    private func wireUpFramebufferOnQueue() throws {
        guard let connection, let io = ioClient else { throw error(3, "No IO client") }
        if let problem = connection.healthProblem(ioClient: io) {
            throw error(4, problem.logDescription)
        }

        let discovery = try discoverScreensAndAdapters(io: io)

        unregisterAllCallbacksOnQueue()
        lastSurfaceTokens.removeAll()
        cachedBestDescriptor = nil
        descriptors = discovery.screens
        screenAdapters = discovery.adapters

        for adapter in screenAdapters {
            registerAdapterCallbacksOnQueue(adapter)
        }
        for desc in descriptors {
            try registerScreenCallbacksOnQueue(desc)
        }

        if let best = bestDescriptor(refresh: true),
           let surfObj = best.perform(Self.framebufferSurfaceSel)?.takeUnretainedValue() {
            let surf = unsafeDowncast(surfObj, to: IOSurface.self)
            let w = IOSurfaceGetWidth(surf)
            let h = IOSurfaceGetHeight(surf)
            if w > 0, h > 0 {
                width = w
                height = h
                onSize(w, h)
                consecutiveMissingSurfaceChecks = 0
            }
        }
        if !isPaused {
            captureFrame(force: true)
        }
    }

    private struct ScreenDiscovery {
        let screens: [NSObject]
        let adapters: [NSObject]
    }

    private func discoverScreensAndAdapters(io: NSObject) throws -> ScreenDiscovery {
        guard let ports = SimPrivateFrameworks.ioPorts(of: io, refresh: true) else {
            throw error(5, "Failed to get simulator IO ports")
        }

        var screens: [NSObject] = []
        var adapters: [NSObject] = []
        var seenPointers: Set<ObjectIdentifier> = []
        var seenScreenIDs: Set<UInt32> = []

        func appendScreenIfNew(_ candidate: NSObject) {
            guard candidate.responds(to: Self.framebufferSurfaceSel) else { return }
            let pointer = ObjectIdentifier(candidate)
            guard !seenPointers.contains(pointer) else { return }
            if let screenID = screenID(of: candidate) {
                guard !seenScreenIDs.contains(screenID) else { return }
                seenScreenIDs.insert(screenID)
            }
            seenPointers.insert(pointer)
            screens.append(candidate)
        }

        for port in ports {
            guard port.responds(to: Self.portIdentifierSel),
                  let pidObj = port.perform(Self.portIdentifierSel)?.takeUnretainedValue(),
                  port.responds(to: Self.descriptorSel),
                  let desc = port.perform(Self.descriptorSel)?.takeUnretainedValue() as? NSObject
            else { continue }

            let portID = "\(pidObj)"
            if portID == "com.apple.framebuffer.display" {
                appendScreenIfNew(desc)
            } else if portID == "com.apple.framebuffer.server" {
                adapters.append(desc)
            }
        }

        // Xcode 27's SimRenderServer exposes displays through `SimScreenAdapter`
        // (`com.apple.framebuffer.server`). Enumerate adapter screens as well so
        // dynamic displays and Xcode 27+ runtimes always attach cleanly.
        for adapter in adapters {
            for screen in enumerateScreens(from: adapter) {
                appendScreenIfNew(screen)
            }
        }

        if screens.isEmpty {
            throw error(6, "No simulator framebuffer display found")
        }
        return ScreenDiscovery(screens: screens, adapters: adapters)
    }

    private func enumerateScreens(from adapter: NSObject) -> [NSObject] {
        guard let msgSendPtr = Self.msgSendPtr,
              adapter.responds(to: Self.enumerateScreensSel) else {
            return []
        }

        // Exact SimScreenAdapter protocol encoding:
        // `v32@0:8@"NSObject<OS_dispatch_queue>"16@?<v@?@"NSArray"@"NSError">24`
        typealias EnumerateFunc = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Void
        let fn = unsafeBitCast(msgSendPtr, to: EnumerateFunc.self)

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var screens: [NSObject] = []
            var errorMessage: String?
        }

        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        let completion: @convention(block) (NSArray?, NSError?) -> Void = { array, err in
            box.lock.withLock {
                if let list = array as? [NSObject] {
                    box.screens = list
                }
                box.errorMessage = err?.localizedDescription
            }
            semaphore.signal()
        }

        fn(adapter, Self.enumerateScreensSel, adapterEnumerationQueue as AnyObject, completion as AnyObject)
        if semaphore.wait(timeout: .now() + Self.adapterEnumerationTimeout) == .timedOut {
            logger.warning("SimScreenAdapter.enumerateScreens timed out")
            return []
        }

        return box.lock.withLock {
            if let errorMessage = box.errorMessage {
                logger.warning("SimScreenAdapter.enumerateScreens error: \(errorMessage, privacy: .public)")
            }
            return box.screens
        }
    }

    private func registerAdapterCallbacksOnQueue(_ adapter: NSObject) {
        guard let msgSendPtr = Self.msgSendPtr,
              adapter.responds(to: Self.registerScreenAdapterCallbacksSel) else {
            return
        }

        // Exact SimScreenAdapter protocol encoding:
        // `v48@0:8@"NSUUID"16@"NSObject<OS_dispatch_queue>"24@?<v@?@"<SimScreen>">32@?<v@?I>40`
        typealias RegisterAdapterFunc = @convention(c) (
            AnyObject, Selector, AnyObject, AnyObject, AnyObject, AnyObject
        ) -> Void
        let fn = unsafeBitCast(msgSendPtr, to: RegisterAdapterFunc.self)

        let uuid = NSUUID()
        adapterCallbackUUIDs[ObjectIdentifier(adapter)] = uuid

        let connectedCB: @convention(block) (AnyObject?) -> Void = { [weak self] screenObj in
            guard let self, !self.isStopped, let screen = screenObj as? NSObject else { return }
            self.handleScreenConnectedOnQueue(screen)
        }
        let willDisconnectCB: @convention(block) (UInt32) -> Void = { [weak self] disconnectedScreenID in
            guard let self, !self.isStopped else { return }
            self.handleScreenWillDisconnectOnQueue(screenID: disconnectedScreenID)
        }

        fn(
            adapter,
            Self.registerScreenAdapterCallbacksSel,
            uuid,
            captureQueue as AnyObject,
            connectedCB as AnyObject,
            willDisconnectCB as AnyObject
        )
    }

    private func handleScreenConnectedOnQueue(_ screen: NSObject) {
        guard !isStopped, screen.responds(to: Self.framebufferSurfaceSel) else { return }
        let pointer = ObjectIdentifier(screen)
        if callbackUUIDs[pointer] != nil { return }
        if let newID = screenID(of: screen),
           descriptors.contains(where: { screenID(of: $0) == newID }) {
            return
        }

        descriptors.append(screen)
        do {
            try registerScreenCallbacksOnQueue(screen)
        } catch {
            descriptors.removeAll { ObjectIdentifier($0) == pointer }
            logger.warning("failed to register callbacks for connected screen: \(error.localizedDescription, privacy: .public)")
            return
        }
        cachedBestDescriptor = nil
        consecutiveMissingSurfaceChecks = 0
        captureFrame(force: true)
    }

    private func handleScreenWillDisconnectOnQueue(screenID disconnectedID: UInt32) {
        guard !isStopped else { return }
        var remaining: [NSObject] = []
        for desc in descriptors {
            if screenID(of: desc) == disconnectedID {
                let key = ObjectIdentifier(desc)
                if desc.responds(to: Self.unregisterScreenCallbacksSel),
                   let uuid = callbackUUIDs.removeValue(forKey: key) {
                    desc.perform(Self.unregisterScreenCallbacksSel, with: uuid)
                }
                lastSurfaceTokens.removeValue(forKey: key)
            } else {
                remaining.append(desc)
            }
        }
        descriptors = remaining
        cachedBestDescriptor = nil
        if descriptors.isEmpty {
            verifyConnectionHealthOnQueue()
        } else {
            captureFrame(force: true)
        }
    }

    private func screenID(of descriptor: NSObject) -> UInt32? {
        guard let msgSendPtr = Self.msgSendPtr,
              descriptor.responds(to: Self.screenPropertiesSel),
              let props = descriptor.perform(Self.screenPropertiesSel)?.takeUnretainedValue() as? NSObject,
              props.responds(to: Self.screenIDSel) else {
            return nil
        }
        typealias ScreenIDFunc = @convention(c) (AnyObject, Selector) -> UInt32
        let fn = unsafeBitCast(msgSendPtr, to: ScreenIDFunc.self)
        return fn(props, Self.screenIDSel)
    }

    private func bestDescriptor(refresh: Bool = false) -> NSObject? {
        if !refresh, let cached = cachedBestDescriptor {
            return cached
        }
        var best: NSObject?
        var bestArea = 0
        for desc in descriptors {
            guard let surfObj = desc.perform(Self.framebufferSurfaceSel)?.takeUnretainedValue() else { continue }
            let surf = unsafeDowncast(surfObj, to: IOSurface.self)
            let area = IOSurfaceGetWidth(surf) * IOSurfaceGetHeight(surf)
            if area > bestArea {
                best = desc
                bestArea = area
            }
        }
        cachedBestDescriptor = best
        return best
    }

    private func registerScreenCallbacksOnQueue(_ desc: NSObject) throws {
        guard desc.responds(to: Self.registerScreenCallbacksSel) else {
            throw error(8, "registerScreenCallbacks unavailable")
        }
        guard let msgSendPtr = Self.msgSendPtr else {
            throw error(9, "objc_msgSend not found")
        }
        // Exact SimScreen protocol encoding:
        // `v56@0:8@"NSUUID"16@"NSObject<OS_dispatch_queue>"24@?<v@?>32@?<v@?@"IOSurface"@"IOSurface">40@?<v@?@"<SimScreenProperties>">48`
        typealias MsgSend = @convention(c) (
            AnyObject, Selector, AnyObject, AnyObject, AnyObject, AnyObject, AnyObject
        ) -> Void
        let msgSend = unsafeBitCast(msgSendPtr, to: MsgSend.self)

        let uuid = NSUUID()
        callbackUUIDs[ObjectIdentifier(desc)] = uuid
        let frameCB: @convention(block) () -> Void = { [weak self] in
            self?.captureFrame()
        }
        let surfacesCB: @convention(block) (AnyObject?, AnyObject?) -> Void = { [weak self] primarySurface, _ in
            guard let self, !self.isStopped else { return }
            self.cachedBestDescriptor = nil
            self.lastSurfaceTokens.removeAll()
            if primarySurface != nil {
                self.consecutiveMissingSurfaceChecks = 0
            }
            self.captureFrame(force: true)
        }
        let propsCB: @convention(block) (AnyObject?) -> Void = { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.cachedBestDescriptor = nil
            self.captureFrame(force: true)
        }
        msgSend(
            desc,
            Self.registerScreenCallbacksSel,
            uuid,
            captureQueue as AnyObject,
            frameCB as AnyObject,
            surfacesCB as AnyObject,
            propsCB as AnyObject
        )
    }

    // MARK: - Capture & health (captureQueue)

    private func captureFrame(force: Bool = false) {
        guard !isStopped, !isPaused,
              let desc = bestDescriptor(),
              let surfObj = desc.perform(Self.framebufferSurfaceSel)?.takeUnretainedValue()
        else { return }
        let surface = unsafeDowncast(surfObj, to: IOSurface.self)

        let key = ObjectIdentifier(desc)
        let token = SurfaceToken(surfaceID: IOSurfaceGetID(surface), seed: IOSurfaceGetSeed(surface))
        let changed = lastSurfaceTokens[key] != token
        if frameCount > 0, !changed, !force { return }
        lastSurfaceTokens[key] = token

        let w = IOSurfaceGetWidth(surface)
        let h = IOSurfaceGetHeight(surface)
        guard w > 0, h > 0 else { return }
        consecutiveMissingSurfaceChecks = 0
        if width != w || height != h {
            width = w
            height = h
            onSize(w, h)
        }

        var pixelBuffer: Unmanaged<CVPixelBuffer>?
        let status = CVPixelBufferCreateWithIOSurface(
            kCFAllocatorDefault,
            surface,
            pixelBufferAttributes,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer?.takeRetainedValue() else { return }

        lastCaptureMs = DispatchTime.now().uptimeNanoseconds / 1_000_000
        frameCount += 1
        enqueue(pb, width: w, height: h)
    }

    private func verifyConnectionHealthOnQueue() {
        guard !isStopped, let connection else { return }

        if let problem = connection.healthProblem(ioClient: ioClient) {
            handleInvalidationOnQueue(problem)
            return
        }

        // Verify the active display descriptor still resolves to a valid non-empty IOSurface.
        if let best = bestDescriptor(refresh: true),
           let surfObj = best.perform(Self.framebufferSurfaceSel)?.takeUnretainedValue() {
            let surface = unsafeDowncast(surfObj, to: IOSurface.self)
            if IOSurfaceGetWidth(surface) > 0, IOSurfaceGetHeight(surface) > 0 {
                consecutiveMissingSurfaceChecks = 0
                return
            }
        }

        consecutiveMissingSurfaceChecks += 1
        if consecutiveMissingSurfaceChecks >= Self.maxMissingSurfaceChecks {
            handleInvalidationOnQueue(.surfaceUnavailable)
            return
        }

        // Device and context still report healthy; try one clean port refresh
        // before escalating to a full session rebuild.
        do {
            try wireUpFramebufferOnQueue()
        } catch {
            logger.debug("framebuffer rewire attempt failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Wrap the IOSurface-backed pixel buffer in a CMSampleBuffer (display-
    /// immediately) and hand it to the layer's renderer.
    private func enqueue(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int) {
        let fmt: CMVideoFormatDescription
        if let cached = cachedFormat, cachedFormatWidth == width, cachedFormatHeight == height {
            fmt = cached
        } else {
            var formatDesc: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &formatDesc
            ) == noErr, let created = formatDesc else { return }
            cachedFormat = created
            cachedFormatWidth = width
            cachedFormatHeight = height
            fmt = created
        }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
        }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sb)
    }

    private func startIdleTimerOnQueue() {
        guard idleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(Int(Self.idleIntervalMs)),
            repeating: .milliseconds(Int(Self.idleIntervalMs))
        )
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped, !self.isPaused else { return }
            if (DispatchTime.now().uptimeNanoseconds / 1_000_000) &- self.lastCaptureMs >= Self.idleIntervalMs {
                self.captureFrame()
            }
            self.healthTicks += 1
            if self.healthTicks % Self.healthCheckTickInterval == 0 {
                self.verifyConnectionHealthOnQueue()
            }
        }
        timer.resume()
        idleTimer = timer
    }

    private func stopIdleTimerOnQueue() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SimulatorFramebuffer", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
