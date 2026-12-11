import Foundation
import OSLog
import ObjectiveC

/// Why a live CoreSimulator / SimulatorKit connection is no longer trustworthy
/// and must be torn down instead of reused.
enum SimConnectionInvalidationReason: Sendable, Equatable {
    case contextInvalidated(String?)
    case serviceReconnected
    case deviceNotBooted(String)
    case deviceRebooted
    case staleIOClient
    case surfaceUnavailable

    /// External shutdown leaves the device powered off; Pilot should stop cleanly
    /// and let the user boot it again rather than fighting an explicit shutdown.
    var isExternalShutdown: Bool {
        guard case .deviceNotBooted(let state) = self else { return false }
        let normalized = state.lowercased()
        return normalized == "shutdown" || normalized == "shutting down"
    }

    var logDescription: String {
        switch self {
        case .contextInvalidated(let reason):
            if let reason, !reason.isEmpty {
                return "CoreSimulator service context invalidated (\(reason))"
            }
            return "CoreSimulator service context invalidated"
        case .serviceReconnected:
            return "CoreSimulator service connection generation changed"
        case .deviceNotBooted(let state):
            return "Simulator state changed to \(state)"
        case .deviceRebooted:
            return "Simulator boot generation changed"
        case .staleIOClient:
            return "Simulator IO client generation no longer matches the booted device"
        case .surfaceUnavailable:
            return "Simulator framebuffer surface became unavailable"
        }
    }
}

/// Pure, testable snapshot of a simulator connection's CoreSimulator liveness
/// metadata. Captures every Apple-side stale-connection vector we observed in
/// CoreSimulator: invalidated `SimServiceContext`, `CoreSimulatorService`
/// restarts (`serviceConnectionGeneration` bump), simulator reboots
/// (`bootGeneration` bump), external shutdowns, and stale `SimDeviceIOClient`
/// caches that CoreSimulator does not clear synchronously on reboot.
struct SimConnectionHealthSnapshot: Sendable, Equatable {
    let isContextValid: Bool
    let invalidationReason: String?
    let initialServiceConnectionGeneration: UInt64
    let currentServiceConnectionGeneration: UInt64
    let stateString: String
    let initialBootGeneration: UInt64
    let currentBootGeneration: UInt64
    let ioBootGeneration: UInt64?
    let ioServiceConnectionGeneration: UInt64?

    func invalidationReasonIfUnhealthy() -> SimConnectionInvalidationReason? {
        if !isContextValid {
            return .contextInvalidated(invalidationReason)
        }
        if currentServiceConnectionGeneration != initialServiceConnectionGeneration {
            return .serviceReconnected
        }
        if stateString != "Booted" {
            return .deviceNotBooted(stateString.isEmpty ? "Unknown" : stateString)
        }
        if currentBootGeneration != initialBootGeneration {
            return .deviceRebooted
        }
        if let ioBootGeneration, ioBootGeneration != currentBootGeneration {
            return .staleIOClient
        }
        if let ioServiceConnectionGeneration,
           ioServiceConnectionGeneration != currentServiceConnectionGeneration {
            return .staleIOClient
        }
        return nil
    }
}

/// Strongly retains a dedicated `SimServiceContext`, its `SimDeviceSet`, and
/// the resolved `SimDevice` for one simulator session.
///
/// Why a fresh `SimServiceContext` instead of `sharedServiceContextForDeveloperDir:error:`?
/// Disassembly of Apple's `CoreSimulator` shows two bugs in the shared cache:
/// 1. `+[SimServiceContext sharedServiceContextForDeveloperDir:error:]` returns
///    the cached instance without checking `context.valid`, and
///    `handleServiceConnectionInvalidatedWithReason:` marks `valid = NO` without
///    evicting `self` from the shared dictionary — poisoning the process forever
///    after a `CoreSimulatorService` crash or upgrade.
/// 2. `SimDeviceSet.serviceContext` is a `weak` property, so callers creating a
///    fresh `SimServiceContext` must retain it strongly for the life of the
///    session.
final class SimDeviceConnection: @unchecked Sendable {
    let udid: String
    let context: NSObject
    let deviceSet: NSObject
    let device: NSObject
    let initialBootGeneration: UInt64
    let initialServiceConnectionGeneration: UInt64

    private let lock = NSLock()
    private let notificationQueue = DispatchQueue(label: "app.blau.simulator.connection.events", qos: .utility)
    private var notificationRegistrationID: UInt64?
    private var isInvalidated = false
    private var didReportInvalidation = false
    private var onInvalidated: (@Sendable (SimConnectionInvalidationReason) -> Void)?

    init(udid: String, context: NSObject, deviceSet: NSObject, device: NSObject) {
        self.udid = udid
        self.context = context
        self.deviceSet = deviceSet
        self.device = device
        self.initialBootGeneration = SimPrivateFrameworks.bootGeneration(of: device)
        self.initialServiceConnectionGeneration = SimPrivateFrameworks.serviceConnectionGeneration(of: context)
    }

    deinit {
        invalidate()
    }

    var isContextValid: Bool {
        SimPrivateFrameworks.isContextValid(context)
    }

    var invalidationReason: String? {
        SimPrivateFrameworks.invalidationReason(of: context)
    }

    var currentServiceConnectionGeneration: UInt64 {
        SimPrivateFrameworks.serviceConnectionGeneration(of: context)
    }

    var stateString: String {
        SimPrivateFrameworks.stateString(of: device)
    }

    var isBooted: Bool {
        stateString == "Booted"
    }

    var currentBootGeneration: UInt64 {
        SimPrivateFrameworks.bootGeneration(of: device)
    }

    func ioClient() -> NSObject? {
        SimPrivateFrameworks.ioClient(of: device)
    }

    func healthSnapshot(ioClient: NSObject? = nil) -> SimConnectionHealthSnapshot {
        SimConnectionHealthSnapshot(
            isContextValid: isContextValid,
            invalidationReason: invalidationReason,
            initialServiceConnectionGeneration: initialServiceConnectionGeneration,
            currentServiceConnectionGeneration: currentServiceConnectionGeneration,
            stateString: stateString,
            initialBootGeneration: initialBootGeneration,
            currentBootGeneration: currentBootGeneration,
            ioBootGeneration: ioClient.flatMap(SimPrivateFrameworks.ioBootGeneration(of:)),
            ioServiceConnectionGeneration: ioClient.flatMap(SimPrivateFrameworks.ioServiceConnectionGeneration(of:))
        )
    }

    func healthProblem(ioClient: NSObject? = nil) -> SimConnectionInvalidationReason? {
        healthSnapshot(ioClient: ioClient).invalidationReasonIfUnhealthy()
    }

    /// Observe both `SimServiceContext` XPC invalidation and `SimDevice` state /
    /// boot-generation changes. Fires `handler` at most once.
    func startObservingInvalidation(_ handler: @escaping @Sendable (SimConnectionInvalidationReason) -> Void) {
        let shouldStart = lock.withLock { () -> Bool in
            guard !isInvalidated else { return false }
            onInvalidated = handler
            return true
        }
        guard shouldStart else { return }

        // CoreSimulator invokes `connectionInvalidationHandler` with 1 argument: `reason` (`NSString?`).
        SimPrivateFrameworks.setConnectionInvalidationHandler(on: context) { [weak self] reason in
            self?.reportInvalidationIfNeeded(.contextInvalidated(reason))
        }

        let regID = SimPrivateFrameworks.registerDeviceNotificationHandler(
            on: device,
            queue: notificationQueue
        ) { [weak self] in
            guard let self else { return }
            if let problem = self.healthProblem() {
                self.reportInvalidationIfNeeded(problem)
            }
        }
        lock.withLock {
            if isInvalidated {
                if let regID {
                    SimPrivateFrameworks.unregisterDeviceNotificationHandler(on: device, registrationID: regID)
                }
            } else {
                notificationRegistrationID = regID
            }
        }

        // Catch races where the context or device changed before observers attached.
        if let problem = healthProblem() {
            reportInvalidationIfNeeded(problem)
        }
    }

    func invalidate() {
        let regID: UInt64? = lock.withLock {
            guard !isInvalidated else { return nil }
            isInvalidated = true
            onInvalidated = nil
            let token = notificationRegistrationID
            notificationRegistrationID = nil
            return token
        }
        SimPrivateFrameworks.setConnectionInvalidationHandler(on: context, handler: nil)
        if let regID {
            SimPrivateFrameworks.unregisterDeviceNotificationHandler(on: device, registrationID: regID)
        }
    }

    private func reportInvalidationIfNeeded(_ reason: SimConnectionInvalidationReason) {
        let callback: (@Sendable (SimConnectionInvalidationReason) -> Void)? = lock.withLock {
            guard !isInvalidated, !didReportInvalidation else { return nil }
            didReportInvalidation = true
            return onInvalidated
        }
        callback?(reason)
    }
}

/// Loads Apple's private simulator frameworks (CoreSimulator + SimulatorKit) and
/// opens validated, non-stale `SimDeviceConnection` handles via the Obj-C runtime
/// (`NSClassFromString` / selectors) — never linked or imported, so the binary
/// carries no version-specific `@rpath` load command.
///
/// This is **private API** for a developer tool (not App Store), guarded for both
/// Xcode 26 (`Library/PrivateFrameworks`) and Xcode 27+ (`Contents/SharedFrameworks`).
enum SimPrivateFrameworks {
    private static let logger = Logger(subsystem: "app.blau.pilot.simulator", category: "frameworks")
    private static let stateLock = NSLock()
    private static nonisolated(unsafe) var cachedDeveloperDirValue: String?

    private static nonisolated(unsafe) let msgSendPtr: UnsafeMutableRawPointer? = dlsym(
        UnsafeMutableRawPointer(bitPattern: -2),
        "objc_msgSend"
    )

    private static let allocSel = NSSelectorFromString("alloc")
    private static let serviceContextSel = NSSelectorFromString("serviceContextForDeveloperDir:error:")
    private static let initServiceContextSel = NSSelectorFromString("initWithDeveloperDir:connectionType:error:")
    private static let defaultDeviceSetSel = NSSelectorFromString("defaultDeviceSetWithError:")
    private static let validSel = NSSelectorFromString("valid")
    private static let invalidationReasonSel = NSSelectorFromString("invalidationReason")
    private static let serviceConnectionGenerationSel = NSSelectorFromString("serviceConnectionGeneration")
    private static let setConnectionInvalidationHandlerSel = NSSelectorFromString("setConnectionInvalidationHandler:")
    private static let stateStringSel = NSSelectorFromString("stateString")
    private static let bootGenerationSel = NSSelectorFromString("bootGeneration")
    private static let ioSel = NSSelectorFromString("io")
    private static let ioPortsSel = NSSelectorFromString("ioPorts")
    private static let updateIOPortsSel = NSSelectorFromString("updateIOPorts")
    private static let registerNotifSel = NSSelectorFromString("registerNotificationHandlerOnQueue:handler:")
    private static let unregisterNotifSel = NSSelectorFromString("unregisterNotificationHandler:error:")

    /// `xcode-select -p`, e.g. `/Applications/Xcode.app/Contents/Developer`.
    /// Pass `refresh: true` after a CoreSimulator failure so an Xcode path switch
    /// is picked up without relaunching Pilot.
    static func developerDir(refresh: Bool = false) -> String {
        if !refresh, let cached = stateLock.withLock({ cachedDeveloperDirValue }) {
            return cached
        }
        let fallback = "/Applications/Xcode.app/Contents/Developer"
        let invocation = ProcessInvocation(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcode-select"),
            arguments: ["-p"],
            timeout: .seconds(5),
            standardOutputLimit: 16 * 1_024
        )
        let resolved: String
        if let result = try? ProcessRunner.runBlocking(invocation) {
            let directory = result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
            resolved = directory.isEmpty ? fallback : directory
        } else {
            resolved = fallback
        }
        stateLock.withLock { cachedDeveloperDirValue = resolved }
        return resolved
    }

    /// Loads `CoreSimulator` and `SimulatorKit` if not already loaded. Safe to
    /// call repeatedly; retries if a previous attempt failed (e.g. before Xcode
    /// was selected).
    @discardableResult
    static func load(refreshDeveloperDir: Bool = false) -> Bool {
        let dev = developerDir(refresh: refreshDeveloperDir)
        return stateLock.withLock {
            if NSClassFromString("SimServiceContext") == nil {
                for path in [
                    "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
                    "\(dev)/Library/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
                ] {
                    if dlopen(path, RTLD_LAZY) != nil, NSClassFromString("SimServiceContext") != nil {
                        break
                    }
                }
            }
            if NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") == nil {
                for path in [
                    "\(dev)/../SharedFrameworks/SimulatorKit.framework/SimulatorKit",       // Xcode 27+
                    "\(dev)/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit", // Xcode 26 and older
                ] {
                    if dlopen(path, RTLD_LAZY) != nil,
                       NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") != nil {
                        break
                    }
                }
            }
            return NSClassFromString("SimServiceContext") != nil
        }
    }

    /// Opens a brand-new, validated `SimServiceContext` connection to `udid`.
    /// Never touches Apple's poisoned `sharedServiceContextForDeveloperDir:error:` cache.
    static func openConnection(udid: String, refreshDeveloperDir: Bool = false) throws -> SimDeviceConnection {
        guard load(refreshDeveloperDir: refreshDeveloperDir),
              let contextClass = NSClassFromString("SimServiceContext") as? NSObject.Type else {
            throw error(10, "CoreSimulator private framework could not be loaded.")
        }
        let dev = developerDir()
        let context = try createFreshServiceContext(contextClass: contextClass, developerDir: dev)
        guard isContextValid(context) else {
            let detail = invalidationReason(of: context) ?? "context invalid immediately after creation"
            throw error(11, "CoreSimulator service connection is invalid (\(detail)).")
        }
        let deviceSet = try defaultDeviceSet(from: context)
        guard let device = lookupDevice(udid: udid, in: deviceSet) else {
            throw error(12, "Simulator \(udid) not found in CoreSimulator device set.")
        }
        return SimDeviceConnection(udid: udid, context: context, deviceSet: deviceSet, device: device)
    }

    /// Whether a device is currently booted (its `stateString`).
    static func isBooted(_ device: NSObject) -> Bool {
        stateString(of: device) == "Booted"
    }

    static func stateString(of device: NSObject) -> String {
        guard device.responds(to: stateStringSel),
              let value = device.perform(stateStringSel)?.takeUnretainedValue() as? String else {
            return (device.value(forKey: "stateString") as? String) ?? ""
        }
        return value
    }

    static func isContextValid(_ context: NSObject) -> Bool {
        guard let msgSendPtr, context.responds(to: validSel) else { return true }
        typealias ValidFunc = @convention(c) (AnyObject, Selector) -> ObjCBool
        let fn = unsafeBitCast(msgSendPtr, to: ValidFunc.self)
        return fn(context, validSel).boolValue
    }

    static func invalidationReason(of context: NSObject) -> String? {
        guard context.responds(to: invalidationReasonSel) else { return nil }
        return context.perform(invalidationReasonSel)?.takeUnretainedValue() as? String
    }

    static func serviceConnectionGeneration(of context: NSObject) -> UInt64 {
        uint64Property(on: context, selector: serviceConnectionGenerationSel) ?? 0
    }

    static func bootGeneration(of device: NSObject) -> UInt64 {
        uint64Property(on: device, selector: bootGenerationSel) ?? 0
    }

    static func ioClient(of device: NSObject) -> NSObject? {
        guard device.responds(to: ioSel) else { return nil }
        return device.perform(ioSel)?.takeUnretainedValue() as? NSObject
    }

    static func ioBootGeneration(of io: NSObject) -> UInt64? {
        uint64Property(on: io, selector: bootGenerationSel)
    }

    static func ioServiceConnectionGeneration(of io: NSObject) -> UInt64? {
        uint64Property(on: io, selector: serviceConnectionGenerationSel)
    }

    static func ioPorts(of io: NSObject, refresh: Bool) -> [NSObject]? {
        if refresh, io.responds(to: updateIOPortsSel) {
            io.perform(updateIOPortsSel)
        }
        if io.responds(to: ioPortsSel),
           let ports = io.perform(ioPortsSel)?.takeUnretainedValue() as? [NSObject] {
            return ports
        }
        return io.value(forKey: "deviceIOPorts") as? [NSObject]
    }

    static func setConnectionInvalidationHandler(
        on context: NSObject,
        handler: (@Sendable (String?) -> Void)?
    ) {
        guard let msgSendPtr, context.responds(to: setConnectionInvalidationHandlerSel) else { return }
        typealias SetHandlerFunc = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let fn = unsafeBitCast(msgSendPtr, to: SetHandlerFunc.self)
        if let handler {
            let block: @convention(block) (AnyObject?) -> Void = { reasonObj in
                handler(reasonObj as? String)
            }
            fn(context, setConnectionInvalidationHandlerSel, block as AnyObject)
        } else {
            fn(context, setConnectionInvalidationHandlerSel, nil)
        }
    }

    static func registerDeviceNotificationHandler(
        on device: NSObject,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> UInt64? {
        guard let msgSendPtr, device.responds(to: registerNotifSel) else { return nil }
        typealias RegisterFunc = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> UInt64
        let fn = unsafeBitCast(msgSendPtr, to: RegisterFunc.self)
        let block: @convention(block) (AnyObject?) -> Void = { _ in
            handler()
        }
        return fn(device, registerNotifSel, queue as AnyObject, block as AnyObject)
    }

    static func unregisterDeviceNotificationHandler(on device: NSObject, registrationID: UInt64) {
        guard let msgSendPtr, device.responds(to: unregisterNotifSel) else { return }
        typealias UnregisterFunc = @convention(c) (
            AnyObject, Selector, UInt64, AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> ObjCBool
        let fn = unsafeBitCast(msgSendPtr, to: UnregisterFunc.self)
        autoreleasepool {
            var err: NSError?
            _ = fn(device, unregisterNotifSel, registrationID, &err)
            if let err {
                logger.debug("unregisterNotificationHandler returned error: \(err.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Private Obj-C invocation helpers

    private static func createFreshServiceContext(
        contextClass: NSObject.Type,
        developerDir: String
    ) throws -> NSObject {
        guard let msgSendPtr else {
            throw error(13, "objc_msgSend unavailable")
        }
        return try autoreleasepool {
            if contextClass.responds(to: serviceContextSel) {
                typealias FactoryFunc = @convention(c) (
                    AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>
                ) -> AnyObject?
                let fn = unsafeBitCast(msgSendPtr, to: FactoryFunc.self)
                var err: NSError?
                let obj = fn(contextClass, serviceContextSel, developerDir as NSString, &err)
                if let context = obj as? NSObject {
                    return context
                }
                if let err { throw err }
                throw error(14, "SimServiceContext creation returned nil.")
            }

            if contextClass.instancesRespond(to: initServiceContextSel) {
                typealias AllocFunc = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
                typealias InitFunc = @convention(c) (
                    UnsafeMutableRawPointer, Selector, AnyObject, Int, AutoreleasingUnsafeMutablePointer<NSError?>
                ) -> Unmanaged<AnyObject>?
                let allocFn = unsafeBitCast(msgSendPtr, to: AllocFunc.self)
                let initFn = unsafeBitCast(msgSendPtr, to: InitFunc.self)
                guard let raw = allocFn(contextClass, allocSel) else {
                    throw error(15, "Failed to allocate SimServiceContext.")
                }
                var err: NSError?
                if let created = initFn(raw, initServiceContextSel, developerDir as NSString, 0, &err)?.takeRetainedValue() as? NSObject {
                    return created
                }
                if let err { throw err }
                throw error(16, "SimServiceContext init returned nil.")
            }

            throw error(17, "SimServiceContext factory selector unavailable.")
        }
    }

    private static func defaultDeviceSet(from context: NSObject) throws -> NSObject {
        guard let msgSendPtr, context.responds(to: defaultDeviceSetSel) else {
            throw error(18, "SimServiceContext.defaultDeviceSetWithError: unavailable.")
        }
        return try autoreleasepool {
            typealias DeviceSetFunc = @convention(c) (
                AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>
            ) -> AnyObject?
            let fn = unsafeBitCast(msgSendPtr, to: DeviceSetFunc.self)
            var err: NSError?
            if let set = fn(context, defaultDeviceSetSel, &err) as? NSObject {
                return set
            }
            if let err { throw err }
            throw error(19, "CoreSimulator returned no default device set.")
        }
    }

    private static func lookupDevice(udid: String, in deviceSet: NSObject) -> NSObject? {
        if let targetUUID = UUID(uuidString: udid),
           let devicesByUDID = deviceSet.value(forKey: "devicesByUDID") as? [UUID: NSObject],
           let exact = devicesByUDID[targetUUID] {
            return exact
        }
        guard let devices = deviceSet.value(forKey: "devices") as? [NSObject] else { return nil }
        let target = udid.lowercased()
        return devices.first {
            ($0.value(forKey: "UDID") as? NSUUID)?.uuidString.lowercased() == target
        }
    }

    private static func uint64Property(on object: NSObject, selector: Selector) -> UInt64? {
        guard let msgSendPtr, object.responds(to: selector) else { return nil }
        typealias GetterFunc = @convention(c) (AnyObject, Selector) -> UInt64
        let fn = unsafeBitCast(msgSendPtr, to: GetterFunc.self)
        return fn(object, selector)
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SimPrivateFrameworks", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
