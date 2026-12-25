import AVFoundation
import AppKit
import CoreMedia
import CoreMediaIO
import Foundation
import OSLog
import Observation
@preconcurrency import PhoneHIDKit

/// Snapshot published by a shared per-device `AppleDeviceStream` to all panes
/// currently viewing that physical Apple device.
struct AppleDeviceStreamSnapshot: Equatable, Sendable {
    let status: DeviceConnectionStatus
    let statusDetail: String?
    let deviceID: String?
    let udid: String?
    let cmioUniqueID: String?
    let deviceName: String?
    let hasAudioInput: Bool
    let isRecording: Bool
    let isCameraPermissionDenied: Bool
    let lastError: String?
}

/// Process-wide multiplexing broker and per-device supervisor for USB Apple
/// devices (iPhones and iPads).
///
/// Key invariants:
/// 1. **Control plane / data plane separation**: IOKit + lightweight MobileDevice
///    provide the authoritative USB device list (never opening a TLS `lockdownd`
///    session during discovery), correlated with CoreMediaIO (`AVCaptureDevice`).
///    Physically attached devices never vanish when `iOSScreenCaptureAssistant`
///    wedges or lags.
/// 2. **Singleflight inventory reconciliation**: All panes, New Tab pickers, and
///    caches share one event-driven inventory scan (`IOKit` + `AMDeviceNotification`
///    + `CMIOObjectAddPropertyListener` + `AVCaptureDevice` notifications).
/// 3. **One stream per physical device**: Multiple panes viewing the same iPhone
///    share one `AppleDeviceStream` (`AVCaptureSession` + `AVSampleBufferDisplayLayer`
///    frame fan-out), serialized on one global `cmioControlQueue` so opening Phone B
///    never races Phone A's USB Config 5 <-> 6 transition.
/// 4. **Self-healing ladder**: Soft decorrelated-jittered retry -> unprivileged
///    per-device IOKit `USBDeviceReEnumerate` -> circuit-broken `.failed` with
///    automatic replug / fresh-`CMIOObjectID` / half-open probe recovery.
@MainActor
@Observable
final class AppleDeviceSupervisor {
    static let shared = AppleDeviceSupervisor()

    /// Authoritative merged list of all physically connected USB Apple devices
    /// (plus any unmatched CMIO sources), sorted deterministically.
    private(set) var devices: [IOSCaptureDevice] = []
    private(set) var isRefreshing = false
    private(set) var hasCompletedInitialScan = false
    private(set) var isCameraPermissionDenied = false

    /// One shared serialized queue for all CoreMediaIO `AVCaptureSession`
    /// start/stop/configure transactions across every Apple device, preventing
    /// simultaneous USB Config 5 <-> 6 transitions inside `iOSScreenCaptureAssistant`.
    nonisolated static let cmioControlQueue = DispatchQueue(
        label: "app.blau.pilot.device.cmio-control",
        qos: .userInitiated
    )

    nonisolated private static let discoveryQueue = DispatchQueue(
        label: "app.blau.pilot.device.supervisor-discovery",
        qos: .userInitiated
    )
    private static let cmioLinksDefaultsKey = "Pilot.AppleDevice.cmioLinks.v1"

    struct USBProbeBridge: Sendable {
        let fetchUSBDevices: @Sendable () async -> [AppleUSBControlDevice]
        let startMonitoring: @Sendable (@escaping @Sendable () -> Void) -> Void
        let stopMonitoring: @Sendable () -> Void
        let requestTrust: @Sendable (String) async -> Result<Void, Error>
        let reEnumerate: @Sendable (String) async -> Result<Void, Error>
    }

    struct CMIOProbeBridge: Sendable {
        let fetchCMIODevices: @Sendable () async -> (records: [AppleCMIODeviceRecord], avDevices: [String: AVCaptureDevice])
        let snapshotForUniqueID: @Sendable (String) -> CMIODeviceSnapshot?
        let enableScreenCapture: @Sendable () -> Void
        let cameraAuthorizationStatus: @Sendable () -> AVAuthorizationStatus
        let requestCameraAccess: @Sendable () async -> Bool
    }

    @ObservationIgnored private let logger = Logger(subsystem: "app.blau.pilot.device", category: "supervisor")
    @ObservationIgnored private let usbBridge: USBProbeBridge
    @ObservationIgnored private let cmioBridge: CMIOProbeBridge
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let updatesSharedCache: Bool
    @ObservationIgnored private let streamWarmIdleGrace: Duration
    @ObservationIgnored private var isMonitoring = false
    @ObservationIgnored private var cmioListenerBlock: CMIOObjectPropertyListenerBlock?
    @ObservationIgnored private var avObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var knownLinks: [String: String]
    @ObservationIgnored private var attachedAVDevices: [String: AVCaptureDevice] = [:]
    @ObservationIgnored private var streams: [String: AppleDeviceStream] = [:]
    @ObservationIgnored private var refreshInFlight = false
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<[IOSCaptureDevice], Never>] = []
    @ObservationIgnored private var hotPlugDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var trustInFlight: [String: Task<Result<Void, Error>, Never>] = [:]
    @ObservationIgnored private var reEnumerateInFlight: [String: Task<Result<Void, Error>, Never>] = [:]
    /// Monotonic timestamp of the most recent USB Config 5 -> 6 capture start or
    /// re-enumeration per UDID, used by `PhoneControl` to avoid racing `usbmuxd`.
    @ObservationIgnored private var lastUSBTransitionUptimeByKey: [String: TimeInterval] = [:]
    /// Subscribers notified when any USB hot-plug event arrives (e.g. `PhoneControl`).
    @ObservationIgnored private var usbChangeObservers: [UUID: @MainActor () -> Void] = [:]

    init(
        usbBridge: USBProbeBridge? = nil,
        cmioBridge: CMIOProbeBridge? = nil,
        defaults: UserDefaults = .standard,
        updatesSharedCache: Bool = true,
        streamWarmIdleGrace: Duration = .seconds(60)
    ) {
        self.usbBridge = usbBridge ?? Self.liveUSBBridge()
        self.cmioBridge = cmioBridge ?? Self.liveCMIOBridge()
        self.defaults = defaults
        self.updatesSharedCache = updatesSharedCache
        self.streamWarmIdleGrace = streamWarmIdleGrace
        knownLinks = (defaults.dictionary(forKey: Self.cmioLinksDefaultsKey) as? [String: String]) ?? [:]
    }

    isolated deinit {
        stopMonitoring()
    }

    /// Starts real-time IOKit + MobileDevice + CoreMediaIO hardware monitoring.
    /// Idempotent; safe to call from `MobileDeviceCache.warmUp()`, pickers, or panes.
    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        if cmioBridge.cameraAuthorizationStatus() == .authorized {
            cmioBridge.enableScreenCapture()
        }

        usbBridge.startMonitoring { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleHotPlugReconcile()
            }
        }

        installCMIODeviceListListener()
        installAVCaptureNotifications()
        Task { [weak self] in
            _ = await self?.refreshInventory()
        }
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        hotPlugDebounceTask?.cancel()
        hotPlugDebounceTask = nil
        usbBridge.stopMonitoring()
        removeCMIODeviceListListener()
        for observer in avObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        avObservers.removeAll()
    }

    @discardableResult
    func addUSBChangeObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        usbChangeObservers[token] = handler
        return token
    }

    func removeUSBChangeObserver(_ token: UUID) {
        usbChangeObservers.removeValue(forKey: token)
    }

    /// Seconds remaining before `PhoneControl` should open a `lockdownd` session
    /// for `udid`, avoiding the brief `usbmuxd` bounce caused by USB Config 5 -> 6.
    func usbSettleRemaining(forDeviceKey rawKey: String, settleWindow: TimeInterval = 0.65) -> TimeInterval {
        let key = AppleDeviceIdentity.normalize(rawKey)
        guard let last = lastUSBTransitionUptimeByKey[key] else { return 0 }
        return max(0, settleWindow - (ProcessInfo.processInfo.systemUptime - last))
    }

    func recordUSBTransition(forDeviceKey rawKey: String) {
        let key = AppleDeviceIdentity.normalize(rawKey)
        guard !key.isEmpty else { return }
        lastUSBTransitionUptimeByKey[key] = ProcessInfo.processInfo.systemUptime
    }

    /// Singleflight inventory refresh. Concurrent callers share one scan; if a
    /// hot-plug event arrives mid-scan, one follow-up pass runs automatically.
    @discardableResult
    func refreshInventory(enableCMIOIfAuthorized: Bool = true) async -> [IOSCaptureDevice] {
        if enableCMIOIfAuthorized, cmioBridge.cameraAuthorizationStatus() == .authorized {
            cmioBridge.enableScreenCapture()
        }
        if refreshInFlight {
            refreshQueued = true
            return await withCheckedContinuation { continuation in
                refreshWaiters.append(continuation)
            }
        }

        refreshInFlight = true
        isRefreshing = true
        refreshQueued = false

        var latestDevices = devices
        while true {
            refreshQueued = false
            let auth = cmioBridge.cameraAuthorizationStatus()
            isCameraPermissionDenied = auth == .denied || auth == .restricted

            async let usbTask = usbBridge.fetchUSBDevices()
            async let cmioTask = cmioBridge.fetchCMIODevices()
            let usbList = await usbTask
            let cmioResult = await cmioTask

            attachedAVDevices = cmioResult.avDevices
            let correlated = AppleDeviceCorrelator.reconcile(
                usbDevices: usbList,
                cmioDevices: cmioResult.records,
                knownLinks: knownLinks
            )
            if correlated.links != knownLinks {
                knownLinks = correlated.links
                defaults.set(knownLinks, forKey: Self.cmioLinksDefaultsKey)
            }
            latestDevices = correlated.devices
            devices = latestDevices
            hasCompletedInitialScan = true
            if updatesSharedCache {
                MobileDeviceCache.shared.record(appleDevices: latestDevices)
            }
            notifyStreamsOfInventoryUpdate()

            if !refreshQueued {
                break
            }
        }

        refreshInFlight = false
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        waiters.forEach { $0.resume(returning: latestDevices) }
        return latestDevices
    }

    func device(matchingPreferredID id: String, preferredName: String?) -> IOSCaptureDevice? {
        AppleDeviceIdentity.match(preferredID: id, preferredName: preferredName, in: devices)
    }

    func avCaptureDevice(for cmioUniqueID: String) -> AVCaptureDevice? {
        attachedAVDevices[cmioUniqueID]
    }

    func cmioSnapshot(forUniqueID cmioUniqueID: String) -> CMIODeviceSnapshot? {
        cmioBridge.snapshotForUniqueID(cmioUniqueID)
    }

    func cameraAuthorizationStatus() -> AVAuthorizationStatus {
        cmioBridge.cameraAuthorizationStatus()
    }

    func requestCameraAccess() async -> Bool {
        let granted = await cmioBridge.requestCameraAccess()
        isCameraPermissionDenied = !granted
        if granted {
            cmioBridge.enableScreenCapture()
        }
        return granted
    }

    func enableScreenCaptureDevices() {
        cmioBridge.enableScreenCapture()
    }

    /// Singleflight trust prompt per UDID so multiple panes never race `AMDevicePair`.
    func requestTrust(forUDID udid: String) async -> Result<Void, Error> {
        let key = AppleDeviceIdentity.normalize(udid)
        if let existing = trustInFlight[key] {
            return await existing.value
        }
        let task = Task { [usbBridge] in
            await usbBridge.requestTrust(udid)
        }
        trustInFlight[key] = task
        let result = await task.value
        trustInFlight.removeValue(forKey: key)
        if case .success = result {
            _ = await refreshInventory()
        }
        return result
    }

    /// Singleflight unprivileged per-device IOKit `USBDeviceReEnumerate`.
    func reEnumerateUSBDevice(serial: String, deviceKey: String) async -> Result<Void, Error> {
        let key = AppleDeviceIdentity.normalize(serial)
        if let existing = reEnumerateInFlight[key] {
            return await existing.value
        }
        recordUSBTransition(forDeviceKey: deviceKey)
        let task = Task { [usbBridge] in
            await usbBridge.reEnumerate(serial)
        }
        reEnumerateInFlight[key] = task
        let result = await task.value
        reEnumerateInFlight.removeValue(forKey: key)
        return result
    }

    /// Returns or creates the single shared `AppleDeviceStream` for a physical device.
    /// If the pane previously saved an older CMIO UUID that correlates to a known
    /// hardware UDID, this resolves to the canonical UDID stream so two panes can
    /// never open duplicate `AVCaptureSession`s on the same phone.
    func stream(forTargetID targetID: String, preferredName: String?) -> AppleDeviceStream {
        let resolvedDevice = device(matchingPreferredID: targetID, preferredName: preferredName)
        let canonicalID = resolvedDevice?.id ?? targetID
        let canonicalKey = AppleDeviceIdentity.normalize(canonicalID)

        if let existing = streams[canonicalKey] {
            existing.updateTargetMetadata(
                canonicalKey: canonicalKey,
                canonicalID: canonicalID,
                preferredName: resolvedDevice?.name ?? preferredName,
                knownDevice: resolvedDevice
            )
            return existing
        }

        // Also check if an existing stream was created under an alias (e.g. an older
        // saved CMIO UUID before the first USB scan discovered its hardware UDID).
        let candidateKeys = [
            AppleDeviceIdentity.normalize(targetID),
            resolvedDevice?.udid.map(AppleDeviceIdentity.normalize),
            resolvedDevice?.cmioUniqueID.map(AppleDeviceIdentity.normalize),
        ].compactMap { $0 }.filter { !$0.isEmpty && $0 != canonicalKey }
        for aliasKey in candidateKeys {
            if let aliased = streams.removeValue(forKey: aliasKey) {
                streams[canonicalKey] = aliased
                aliased.updateTargetMetadata(
                    canonicalKey: canonicalKey,
                    canonicalID: canonicalID,
                    preferredName: resolvedDevice?.name ?? preferredName,
                    knownDevice: resolvedDevice
                )
                return aliased
            }
        }

        let created = AppleDeviceStream(
            supervisor: self,
            canonicalKey: canonicalKey,
            targetID: canonicalID,
            preferredName: resolvedDevice?.name ?? preferredName,
            initialDevice: resolvedDevice,
            warmIdleGrace: streamWarmIdleGrace
        )
        streams[canonicalKey] = created
        return created
    }

    func notifyCaptureServiceRestarted() {
        cmioBridge.enableScreenCapture()
        for stream in streams.values {
            stream.handleCaptureServiceRestarted()
        }
        Task { [weak self] in
            _ = await self?.refreshInventory()
        }
    }

    func releaseStreamIfIdle(_ stream: AppleDeviceStream) {
        guard stream.subscriberCount == 0 else { return }
        let keysToRemove = streams.compactMap { $0.value === stream ? $0.key : nil }
        for key in keysToRemove {
            streams.removeValue(forKey: key)
        }
    }

    // MARK: - Event Wiring

    private func scheduleHotPlugReconcile() {
        hotPlugDebounceTask?.cancel()
        hotPlugDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            _ = await self.refreshInventory()
            for handler in self.usbChangeObservers.values {
                handler()
            }
        }
    }

    private func notifyStreamsOfInventoryUpdate() {
        for stream in Array(streams.values) {
            stream.inventoryDidUpdate(devices: devices)
        }
    }

    private func installCMIODeviceListListener() {
        guard cmioListenerBlock == nil else { return }
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleHotPlugReconcile()
            }
        }
        let status = CMIOObjectAddPropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            Self.discoveryQueue,
            block
        )
        if status == noErr {
            cmioListenerBlock = block
        } else {
            logger.debug("CMIO hardware device listener registration returned \(status)")
        }
    }

    private func removeCMIODeviceListListener() {
        guard let block = cmioListenerBlock else { return }
        cmioListenerBlock = nil
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        _ = CMIOObjectRemovePropertyListenerBlock(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            Self.discoveryQueue,
            block
        )
    }

    private func installAVCaptureNotifications() {
        guard avObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
        ]
        avObservers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let lostID = name == AVCaptureDevice.wasDisconnectedNotification
                    ? (note.object as? AVCaptureDevice)?.uniqueID
                    : nil
                MainActor.assumeIsolated {
                    if let lostID {
                        self?.handleCMIODisconnected(cmioUniqueID: lostID)
                    }
                    self?.scheduleHotPlugReconcile()
                }
            }
        }
    }

    private func handleCMIODisconnected(cmioUniqueID: String) {
        let target = AppleDeviceIdentity.normalize(cmioUniqueID)
        for stream in Array(streams.values) {
            if stream.matchesCMIOUniqueID(target) {
                stream.handleCMIODeviceDisconnected()
            }
        }
    }

    // MARK: - Live Bridges

    private static func liveUSBBridge() -> USBProbeBridge {
        let bridge = USBPhoneBridge()
        return USBProbeBridge(
            fetchUSBDevices: {
                await withCheckedContinuation { continuation in
                    bridge.fetchUSBDevices { hardware in
                        let mapped = hardware.map { item in
                            AppleUSBControlDevice(
                                udid: item.udid,
                                usbSerial: item.usbSerial,
                                name: item.name,
                                productType: item.productType,
                                paired: item.paired,
                                seenByMobileDevice: item.seenByMobileDevice,
                                activeUSBConfiguration: item.activeUSBConfiguration,
                                totalUSBConfigurations: item.totalUSBConfigurations,
                                usbLocationID: item.usbLocationID
                            )
                        }
                        continuation.resume(returning: mapped)
                    }
                }
            },
            startMonitoring: { handler in
                bridge.startUSBMonitoring(handler: handler)
            },
            stopMonitoring: {
                bridge.stopUSBMonitoring()
            },
            requestTrust: { udid in
                await withCheckedContinuation { continuation in
                    bridge.requestTrust(forIdentifier: udid) { _, error in
                        if let error {
                            continuation.resume(returning: .failure(error))
                        } else {
                            continuation.resume(returning: .success(()))
                        }
                    }
                }
            },
            reEnumerate: { serial in
                await withCheckedContinuation { continuation in
                    bridge.reEnumerateUSBDevice(withSerial: serial) { ok, error in
                        if ok {
                            continuation.resume(returning: .success(()))
                        } else {
                            continuation.resume(returning: .failure(
                                error ?? NSError(domain: "AppleDeviceSupervisor", code: 1, userInfo: [
                                    NSLocalizedDescriptionKey: "Couldn't re-enumerate the USB device.",
                                ])
                            ))
                        }
                    }
                }
            }
        )
    }

    private static func liveCMIOBridge() -> CMIOProbeBridge {
        CMIOProbeBridge(
            fetchCMIODevices: {
                await withCheckedContinuation { continuation in
                    discoveryQueue.async {
                        let attached = DeviceCaptureSession.attachedScreenCaptureDevices()
                        var map: [String: AVCaptureDevice] = [:]
                        var records: [AppleCMIODeviceRecord] = []
                        records.reserveCapacity(attached.count)
                        for dev in attached {
                            map[dev.uniqueID] = dev
                            let snap = CMIOScreenCaptureProbe.snapshot(forUniqueID: dev.uniqueID)
                            records.append(AppleCMIODeviceRecord(
                                cmioUniqueID: dev.uniqueID,
                                name: dev.localizedName,
                                modelID: dev.modelID,
                                cmioObjectID: snap?.objectID,
                                isAlive: snap?.isAlive ?? true,
                                hasStreamingError: snap?.hasStreamingError ?? false,
                                isMuxed: dev.hasMediaType(.muxed)
                            ))
                        }
                        continuation.resume(returning: (records, map))
                    }
                }
            },
            snapshotForUniqueID: { uniqueID in
                CMIOScreenCaptureProbe.snapshot(forUniqueID: uniqueID)
            },
            enableScreenCapture: {
                DeviceCaptureSession.enableScreenCaptureDevices()
            },
            cameraAuthorizationStatus: {
                AVCaptureDevice.authorizationStatus(for: .video)
            },
            requestCameraAccess: {
                await withCheckedContinuation { continuation in
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        continuation.resume(returning: granted)
                    }
                }
            }
        )
    }
}
