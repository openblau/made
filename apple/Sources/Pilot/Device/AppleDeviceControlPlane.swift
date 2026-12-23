import Foundation

/// Immutable USB control-plane snapshot of one physically attached Apple device,
/// assembled from IOKit (`IOUSBHostDevice`) and lightweight MobileDevice queries
/// (without opening a TLS `lockdownd` session).
struct AppleUSBControlDevice: Sendable, Equatable {
    let udid: String
    let usbSerial: String
    let name: String
    let productType: String?
    let paired: Bool
    let seenByMobileDevice: Bool
    let activeUSBConfiguration: Int
    let totalUSBConfigurations: Int
    let usbLocationID: UInt32

    var normalizedKey: String {
        AppleDeviceIdentity.normalize(udid.isEmpty ? usbSerial : udid)
    }
}

/// Immutable CoreMediaIO data-plane snapshot for one published iOS capture source.
struct AppleCMIODeviceRecord: Sendable, Equatable {
    let cmioUniqueID: String
    let name: String
    let modelID: String
    let cmioObjectID: UInt32?
    let isAlive: Bool
    let hasStreamingError: Bool
    let isMuxed: Bool

    var isHealthy: Bool { isAlive && !hasStreamingError }
}

/// Pure identity helpers that bridge hardware UDIDs (`00008150-0011055E0240401C`),
/// raw IOKit USB serial numbers (`000081500011055E0240401C`), and macOS 26/27's
/// privacy-scoped CoreMediaIO UUIDs (`A6C57930-38F4-4CD5-B6A8-3F021F60EE97`).
enum AppleDeviceIdentity {
    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    static func isHardwareUDID(_ value: String) -> Bool {
        let normalized = normalize(value)
        return (normalized.count == 24 || normalized.count == 40) && normalized.allSatisfy(\.isHexDigit)
    }

    /// Resolves a pane's saved preference (which may hold a hardware UDID or an
    /// older CoreMediaIO UUID) against the current merged control-plane inventory.
    static func match(
        preferredID: String,
        preferredName: String?,
        in devices: [IOSCaptureDevice]
    ) -> IOSCaptureDevice? {
        let target = normalize(preferredID)
        guard !target.isEmpty else { return nil }

        // 1. Exact identity match against canonical id, hardware UDID, or CMIO uniqueID.
        if let direct = devices.first(where: { device in
            normalize(device.id) == target
                || device.udid.map(normalize) == target
                || device.cmioUniqueID.map(normalize) == target
        }) {
            return direct
        }

        // 2. If the saved preference was a non-UDID CoreMediaIO UUID that macOS
        // rotated after a daemon/pairing reset, match uniquely by display name.
        guard !isHardwareUDID(preferredID),
              let preferredName,
              !preferredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let named = devices.filter {
            $0.name.localizedCaseInsensitiveCompare(preferredName) == .orderedSame
        }
        return named.count == 1 ? named[0] : nil
    }
}

/// Merges the authoritative USB control plane (IOKit + MobileDevice) with the
/// CoreMediaIO video data plane (`AVCaptureDevice` + `CMIOObjectID`) so no
/// physically plugged-in iPhone or iPad ever vanishes from Pilot's device lists.
enum AppleDeviceCorrelator {
    struct Output: Sendable, Equatable {
        let devices: [IOSCaptureDevice]
        /// Updated `normalizedUDID -> cmioUniqueID` mapping for persistence.
        let links: [String: String]
    }

    static func reconcile(
        usbDevices: [AppleUSBControlDevice],
        cmioDevices: [AppleCMIODeviceRecord],
        knownLinks: [String: String]
    ) -> Output {
        var links = knownLinks
        var matchedCMIOByUSBKey: [String: AppleCMIODeviceRecord] = [:]
        var claimedCMIOIDs: Set<String> = []

        // Tier 1: Direct normalized UDID match (macOS builds where CMIO uniqueID == UDID).
        for usb in usbDevices {
            let usbKey = usb.normalizedKey
            guard !usbKey.isEmpty else { continue }
            if let cmio = cmioDevices.first(where: {
                !claimedCMIOIDs.contains($0.cmioUniqueID)
                    && AppleDeviceIdentity.normalize($0.cmioUniqueID) == usbKey
            }) {
                matchedCMIOByUSBKey[usbKey] = cmio
                claimedCMIOIDs.insert(cmio.cmioUniqueID)
                links[usbKey] = cmio.cmioUniqueID
            }
        }

        // Tier 2: Known cached UDID -> CMIO UUID link.
        for usb in usbDevices {
            let usbKey = usb.normalizedKey
            guard !usbKey.isEmpty, matchedCMIOByUSBKey[usbKey] == nil,
                  let knownCMIOID = links[usbKey],
                  !claimedCMIOIDs.contains(knownCMIOID),
                  let cmio = cmioDevices.first(where: { $0.cmioUniqueID == knownCMIOID }) else {
                continue
            }
            matchedCMIOByUSBKey[usbKey] = cmio
            claimedCMIOIDs.insert(cmio.cmioUniqueID)
        }

        // Tier 3: Unique display-name match among remaining unmatched devices.
        let unmatchedUSBTier3 = usbDevices.filter { matchedCMIOByUSBKey[$0.normalizedKey] == nil }
        let unmatchedCMIOTier3 = cmioDevices.filter { !claimedCMIOIDs.contains($0.cmioUniqueID) }
        for usb in unmatchedUSBTier3 {
            let usbKey = usb.normalizedKey
            let usbName = usb.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !usbKey.isEmpty, !usbName.isEmpty else { continue }
            let sameNamedUSB = unmatchedUSBTier3.filter {
                $0.name.localizedCaseInsensitiveCompare(usbName) == .orderedSame
            }
            let sameNamedCMIO = unmatchedCMIOTier3.filter {
                !claimedCMIOIDs.contains($0.cmioUniqueID)
                    && $0.name.localizedCaseInsensitiveCompare(usbName) == .orderedSame
            }
            if sameNamedUSB.count == 1, sameNamedCMIO.count == 1, let cmio = sameNamedCMIO.first {
                matchedCMIOByUSBKey[usbKey] = cmio
                claimedCMIOIDs.insert(cmio.cmioUniqueID)
                links[usbKey] = cmio.cmioUniqueID
            }
        }

        // Tier 4: Single-remaining elimination (1 unmatched paired USB device + 1 unmatched CMIO device).
        let remainingUSB = usbDevices.filter { matchedCMIOByUSBKey[$0.normalizedKey] == nil && $0.paired }
        let remainingCMIO = cmioDevices.filter { !claimedCMIOIDs.contains($0.cmioUniqueID) }
        if remainingUSB.count == 1, remainingCMIO.count == 1,
           let usb = remainingUSB.first, let cmio = remainingCMIO.first {
            let usbKey = usb.normalizedKey
            matchedCMIOByUSBKey[usbKey] = cmio
            claimedCMIOIDs.insert(cmio.cmioUniqueID)
            links[usbKey] = cmio.cmioUniqueID
        }

        var merged: [IOSCaptureDevice] = []
        merged.reserveCapacity(usbDevices.count + remainingCMIO.count)

        for usb in usbDevices {
            let usbKey = usb.normalizedKey
            let cmio = matchedCMIOByUSBKey[usbKey]
            let readiness: IOSCaptureDevice.Readiness
            if let cmio {
                readiness = cmio.isHealthy ? .ready : .wedged
            } else if usb.seenByMobileDevice && !usb.paired {
                readiness = .needsTrust
            } else {
                readiness = .usbOnly
            }

            let displayName: String
            if let cmioName = cmio?.name.trimmingCharacters(in: .whitespacesAndNewlines),
               !cmioName.isEmpty,
               usb.name == "iPhone" || usb.name == "iPad" || usb.name == "iOS Device" {
                displayName = cmioName
            } else {
                displayName = usb.name
            }

            let model = usb.productType?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedModel = (model?.isEmpty == false ? model : nil) ?? cmio?.modelID ?? "iOS Device"

            merged.append(IOSCaptureDevice(
                id: usb.udid,
                name: displayName,
                modelID: resolvedModel,
                udid: usb.udid,
                usbSerial: usb.usbSerial,
                cmioUniqueID: cmio?.cmioUniqueID,
                cmioObjectID: cmio?.cmioObjectID,
                readiness: readiness
            ))
        }

        // Keep any unmatched CMIO devices too (e.g. unit-test fixtures or non-USB Apple capture sources).
        for cmio in cmioDevices where !claimedCMIOIDs.contains(cmio.cmioUniqueID) {
            merged.append(IOSCaptureDevice(
                id: cmio.cmioUniqueID,
                name: cmio.name,
                modelID: cmio.modelID,
                udid: AppleDeviceIdentity.isHardwareUDID(cmio.cmioUniqueID) ? cmio.cmioUniqueID : nil,
                usbSerial: nil,
                cmioUniqueID: cmio.cmioUniqueID,
                cmioObjectID: cmio.cmioObjectID,
                readiness: cmio.isHealthy ? .ready : .wedged
            ))
        }

        merged.sort { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }

        return Output(devices: merged, links: links)
    }
}

/// Per-device circuit breaker + bounded 3-tier self-healing policy:
/// Tier 1: Decorrelated-jittered soft re-attach (up to 2 attempts for non-stale drops).
/// Tier 2: Unprivileged per-device IOKit `USBDeviceReEnumerate` (at most 2 within 60s).
/// Tier 3: Open circuit with actionable error + automatic reset on USB replug, fresh
///         `CMIOObjectID`, or timed half-open trial probe.
struct AppleDeviceCircuitBreaker: Sendable, Equatable {
    enum FailureKind: Sendable, Equatable {
        /// `kCMIOHardwareBadDeviceError` (`'!dev'`), `isAlive == false`, or `hasStreamingError == true`.
        case staleCMIO
        /// Device is physically present and paired on USB, yet missing from CoreMediaIO after grace.
        case missingFromCMIO
        /// Transient runtime stop or configuration error.
        case transientStreamDrop
    }

    enum Action: Sendable, Equatable {
        case softRetry(delay: TimeInterval)
        case reEnumerateUSB(delay: TimeInterval)
        case openCircuit
    }

    static let maxSoftRetries = 2
    static let maxReEnumerationsPerWindow = 2
    static let reEnumerationWindow: TimeInterval = 60
    static let healthyResetDuration: TimeInterval = 10
    static let halfOpenProbeInterval: TimeInterval = 15
    static let baseRetryDelay: TimeInterval = 0.45
    static let maxRetryDelay: TimeInterval = 4.0

    private(set) var softRetryCount = 0
    private(set) var reEnumerateTimestamps: [TimeInterval] = []
    private(set) var failedCMIOObjectID: UInt32?
    private(set) var sawAbsenceSinceFailure = false
    private(set) var isOpen = false
    private(set) var lastRetryDelay: TimeInterval = baseRetryDelay
    private(set) var lastHalfOpenProbeAt: TimeInterval?

    /// AWS Architecture Blog Decorrelated Jitter: spreads retries across multiple
    /// simultaneously-dropped phones so they do not stampede `iOSScreenCaptureAssistant`.
    static func decorrelatedJitter(
        previous: TimeInterval,
        base: TimeInterval = baseRetryDelay,
        cap: TimeInterval = maxRetryDelay,
        randomUnit: Double
    ) -> TimeInterval {
        let clampedUnit = min(max(randomUnit, 0), 1)
        let upper = max(base, previous * 3.0)
        return min(cap, base + clampedUnit * (upper - base))
    }

    mutating func recordHealthyStream(duration: TimeInterval) {
        if duration >= Self.healthyResetDuration {
            softRetryCount = 0
            lastRetryDelay = Self.baseRetryDelay
            isOpen = false
            failedCMIOObjectID = nil
            sawAbsenceSinceFailure = false
            lastHalfOpenProbeAt = nil
        }
    }

    mutating func resetForExplicitAction() {
        softRetryCount = 0
        reEnumerateTimestamps.removeAll()
        failedCMIOObjectID = nil
        sawAbsenceSinceFailure = false
        isOpen = false
        lastRetryDelay = Self.baseRetryDelay
        lastHalfOpenProbeAt = nil
    }

    mutating func markDeviceAbsent() {
        sawAbsenceSinceFailure = true
        if isOpen {
            // Physical unplug/replug resets the soft retry budget for the fresh attach.
            softRetryCount = 0
            lastRetryDelay = Self.baseRetryDelay
        }
    }

    mutating func recordFailure(
        kind: FailureKind,
        now: TimeInterval,
        hasUSBSerial: Bool,
        cmioObjectID: UInt32?,
        randomUnit: Double = Double.random(in: 0...1)
    ) -> Action {
        pruneReEnumerations(now: now)
        if let cmioObjectID {
            failedCMIOObjectID = cmioObjectID
        }
        sawAbsenceSinceFailure = false

        let delay = Self.decorrelatedJitter(previous: lastRetryDelay, randomUnit: randomUnit)
        lastRetryDelay = delay

        switch kind {
        case .transientStreamDrop:
            if softRetryCount < Self.maxSoftRetries {
                softRetryCount += 1
                isOpen = false
                return .softRetry(delay: delay)
            }
            if hasUSBSerial, reEnumerateTimestamps.count < Self.maxReEnumerationsPerWindow {
                reEnumerateTimestamps.append(now)
                softRetryCount = 0
                isOpen = false
                return .reEnumerateUSB(delay: min(delay, 1.0))
            }
            isOpen = true
            lastHalfOpenProbeAt = now
            return .openCircuit

        case .staleCMIO, .missingFromCMIO:
            // A stale/wedged CMIO object ID will fail every soft re-attach with '!dev';
            // escalate immediately to targeted per-device USB re-enumeration.
            if hasUSBSerial, reEnumerateTimestamps.count < Self.maxReEnumerationsPerWindow {
                reEnumerateTimestamps.append(now)
                softRetryCount = 0
                isOpen = false
                return .reEnumerateUSB(delay: 0.25)
            }
            isOpen = true
            lastHalfOpenProbeAt = now
            return .openCircuit
        }
    }

    /// Evaluates whether an open circuit should close or emit a single half-open trial probe.
    mutating func shouldProbeWhileOpen(
        now: TimeInterval,
        devicePresent: Bool,
        cmioSnapshot: CMIODeviceSnapshot?
    ) -> Bool {
        guard isOpen else { return false }
        guard devicePresent else {
            markDeviceAbsent()
            return false
        }
        if let cmioSnapshot, !cmioSnapshot.isAlive || cmioSnapshot.hasStreamingError {
            return false
        }
        if sawAbsenceSinceFailure {
            isOpen = false
            sawAbsenceSinceFailure = false
            failedCMIOObjectID = nil
            softRetryCount = 0
            return true
        }
        if let failedCMIOObjectID,
           let currentID = cmioSnapshot?.objectID,
           currentID != failedCMIOObjectID {
            isOpen = false
            self.failedCMIOObjectID = nil
            softRetryCount = 0
            return true
        }
        if let lastProbe = lastHalfOpenProbeAt, now - lastProbe >= Self.halfOpenProbeInterval {
            lastHalfOpenProbeAt = now
            return true
        }
        return false
    }

    private mutating func pruneReEnumerations(now: TimeInterval) {
        reEnumerateTimestamps.removeAll { now - $0 > Self.reEnumerationWindow }
    }
}
