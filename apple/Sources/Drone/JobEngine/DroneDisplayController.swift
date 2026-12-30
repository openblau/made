import Foundation
#if os(macOS)
import CoreGraphics
#endif

struct DroneDisplayModeCandidate: Equatable, Hashable, Sendable {
    let key: String
    let width: UInt16
    let height: UInt16
    let pixelWidth: UInt16
    let pixelHeight: UInt16
    let refreshRate: Double
    let isUsableForDesktopGUI: Bool

    var isHiDPI: Bool {
        pixelWidth >= width.saturatingMultiply(2) || pixelHeight >= height.saturatingMultiply(2)
    }

    var aspectRatio: Double {
        guard height > 0 else { return 0 }
        return Double(width) / Double(height)
    }

    init(
        key: String,
        width: UInt16,
        height: UInt16,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        refreshRate: Double = 60,
        isUsableForDesktopGUI: Bool = true
    ) {
        self.key = key
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
    }
}

private extension UInt16 {
    func saturatingMultiply(_ rhs: UInt16) -> UInt16 {
        let (product, overflow) = multipliedReportingOverflow(by: rhs)
        return overflow ? UInt16.max : product
    }
}

protocol DroneDisplayBackend: Sendable {
    func mainDisplayID() -> UInt32?
    func currentMode(for displayID: UInt32) -> DroneDisplayModeCandidate?
    func availableModes(for displayID: UInt32) -> [DroneDisplayModeCandidate]
    func applyMode(key: String, to displayID: UInt32) -> Bool
}

#if os(macOS)
struct CoreGraphicsDisplayBackend: DroneDisplayBackend {
    func mainDisplayID() -> UInt32? {
        let id = CGMainDisplayID()
        guard id != kCGNullDirectDisplay, CGDisplayIsOnline(id) != 0 else { return nil }
        return id
    }

    func currentMode(for displayID: UInt32) -> DroneDisplayModeCandidate? {
        guard CGDisplayIsOnline(displayID) != 0,
              let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return Self.candidate(from: mode)
    }

    func availableModes(for displayID: UInt32) -> [DroneDisplayModeCandidate] {
        guard CGDisplayIsOnline(displayID) != 0 else { return [] }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return [] }
        return modes.compactMap(Self.candidate(from:))
    }

    func applyMode(key: String, to displayID: UInt32) -> Bool {
        guard CGDisplayIsOnline(displayID) != 0 else { return false }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              let target = modes.first(where: { Self.candidate(from: $0)?.key == key }) else {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, displayID, target, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private static func candidate(from mode: CGDisplayMode) -> DroneDisplayModeCandidate? {
        guard mode.width > 0, mode.height > 0,
              mode.pixelWidth > 0, mode.pixelHeight > 0,
              mode.width <= Int(UInt16.max), mode.height <= Int(UInt16.max),
              mode.pixelWidth <= Int(UInt16.max), mode.pixelHeight <= Int(UInt16.max) else {
            return nil
        }
        let refresh = mode.refreshRate > 0 ? mode.refreshRate : 60
        let refreshMilliHz = Int((refresh * 1_000).rounded())
        let key = "\(mode.ioDisplayModeID):\(mode.width)x\(mode.height):\(mode.pixelWidth)x\(mode.pixelHeight):\(refreshMilliHz)"
        return DroneDisplayModeCandidate(
            key: key,
            width: UInt16(mode.width),
            height: UInt16(mode.height),
            pixelWidth: UInt16(mode.pixelWidth),
            pixelHeight: UInt16(mode.pixelHeight),
            refreshRate: refresh,
            isUsableForDesktopGUI: mode.isUsableForDesktopGUI()
        )
    }
}
#endif

actor DroneDisplayController {
    static let defaultMinimumResizeInterval: TimeInterval = 0.4

    private let backend: any DroneDisplayBackend
    private let now: @Sendable () -> Date
    private let minimumResizeInterval: TimeInterval

    private var originalModes: [UInt32: DroneDisplayModeCandidate] = [:]
    private var activeControllersByDisplay: [UInt32: Set<UUID>] = [:]
    private var lastApplyAt: [UInt32: Date] = [:]

    #if os(macOS)
    init(
        backend: any DroneDisplayBackend = CoreGraphicsDisplayBackend(),
        now: @escaping @Sendable () -> Date = Date.init,
        minimumResizeInterval: TimeInterval = DroneDisplayController.defaultMinimumResizeInterval
    ) {
        self.backend = backend
        self.now = now
        self.minimumResizeInterval = minimumResizeInterval
    }
    #else
    init(
        backend: any DroneDisplayBackend,
        now: @escaping @Sendable () -> Date = Date.init,
        minimumResizeInterval: TimeInterval = DroneDisplayController.defaultMinimumResizeInterval
    ) {
        self.backend = backend
        self.now = now
        self.minimumResizeInterval = minimumResizeInterval
    }
    #endif

    static func selectBestMode(
        from candidates: [DroneDisplayModeCandidate],
        targetWidth: UInt16,
        targetHeight: UInt16,
        preferHiDPI: Bool
    ) -> DroneDisplayModeCandidate? {
        let usable = candidates.filter {
            $0.isUsableForDesktopGUI
                && $0.width >= DroneDisplayResizeRequest.minWidth
                && $0.height >= DroneDisplayResizeRequest.minHeight
        }
        guard !usable.isEmpty, targetWidth > 0, targetHeight > 0 else { return nil }

        let targetAspect = Double(targetWidth) / Double(targetHeight)
        let targetW = Double(targetWidth)
        let targetH = Double(targetHeight)

        return usable.min { lhs, rhs in
            let lhsExact = lhs.width == targetWidth && lhs.height == targetHeight
            let rhsExact = rhs.width == targetWidth && rhs.height == targetHeight
            if lhsExact != rhsExact { return lhsExact }

            let lhsAspectDelta = abs(lhs.aspectRatio - targetAspect)
            let rhsAspectDelta = abs(rhs.aspectRatio - targetAspect)
            let lhsSizeDelta = abs(Double(lhs.width) - targetW) / targetW
                + abs(Double(lhs.height) - targetH) / targetH
            let rhsSizeDelta = abs(Double(rhs.width) - targetW) / targetW
                + abs(Double(rhs.height) - targetH) / targetH

            let lhsScore = lhsAspectDelta * 2.5 + lhsSizeDelta
            let rhsScore = rhsAspectDelta * 2.5 + rhsSizeDelta
            if abs(lhsScore - rhsScore) > 0.015 {
                return lhsScore < rhsScore
            }

            let lhsHiDPIMatch = lhs.isHiDPI == preferHiDPI
            let rhsHiDPIMatch = rhs.isHiDPI == preferHiDPI
            if lhsHiDPIMatch != rhsHiDPIMatch { return lhsHiDPIMatch }

            if abs(lhs.refreshRate - rhs.refreshRate) > 0.5 {
                return lhs.refreshRate > rhs.refreshRate
            }
            return lhs.key < rhs.key
        }
    }

    func handle(_ request: DroneDisplayResizeRequest, controllerID: UUID) -> DroneDisplayResizeResult {
        guard let displayID = request.displayID ?? backend.mainDisplayID() else {
            return DroneDisplayResizeResult(
                applied: false, width: 0, height: 0, pixelWidth: 0, pixelHeight: 0,
                isHiDPI: false, restoredPreviousMode: false, reason: "no_active_display"
            )
        }

        switch request.action {
        case .restore:
            return restoreDisplay(displayID, for: controllerID)
        case .resize:
            guard let targetWidth = request.width, let targetHeight = request.height else {
                return result(from: backend.currentMode(for: displayID), applied: false, restored: false, reason: "invalid_dimensions")
            }
            let preferHiDPI = (request.scaleFactor ?? 2) >= 2
            return resizeDisplay(displayID, targetWidth: targetWidth, targetHeight: targetHeight, preferHiDPI: preferHiDPI, controllerID: controllerID)
        }
    }

    @discardableResult
    func releaseController(_ controllerID: UUID) -> [UInt32] {
        var restoredDisplays: [UInt32] = []
        for displayID in Array(activeControllersByDisplay.keys) {
            guard activeControllersByDisplay[displayID]?.contains(controllerID) == true else { continue }
            let outcome = restoreDisplay(displayID, for: controllerID)
            if outcome.restoredPreviousMode {
                restoredDisplays.append(displayID)
            }
        }
        return restoredDisplays
    }

    func restoreAll() {
        for (displayID, original) in originalModes {
            _ = backend.applyMode(key: original.key, to: displayID)
        }
        originalModes.removeAll()
        activeControllersByDisplay.removeAll()
        lastApplyAt.removeAll()
    }

    private func resizeDisplay(
        _ displayID: UInt32,
        targetWidth: UInt16,
        targetHeight: UInt16,
        preferHiDPI: Bool,
        controllerID: UUID
    ) -> DroneDisplayResizeResult {
        let current = backend.currentMode(for: displayID)
        let candidates = backend.availableModes(for: displayID)
        guard let best = Self.selectBestMode(
            from: candidates,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            preferHiDPI: preferHiDPI
        ) else {
            return result(from: current, applied: false, restored: false, reason: "no_matching_mode")
        }

        if let current, current.key == best.key {
            activeControllersByDisplay[displayID, default: []].insert(controllerID)
            return result(from: current, applied: true, restored: false, reason: "already_matched")
        }

        let currentTime = now()
        if let last = lastApplyAt[displayID], currentTime.timeIntervalSince(last) < minimumResizeInterval {
            return result(from: current, applied: false, restored: false, reason: "rate_limited")
        }

        if originalModes[displayID] == nil, let current {
            originalModes[displayID] = current
        }
        guard backend.applyMode(key: best.key, to: displayID) else {
            if activeControllersByDisplay[displayID]?.isEmpty != false {
                originalModes.removeValue(forKey: displayID)
            }
            return result(from: current, applied: false, restored: false, reason: "apply_failed")
        }

        lastApplyAt[displayID] = currentTime
        activeControllersByDisplay[displayID, default: []].insert(controllerID)
        let active = backend.currentMode(for: displayID) ?? best
        return result(from: active, applied: true, restored: false, reason: "matched_display_mode")
    }

    private func restoreDisplay(_ displayID: UInt32, for controllerID: UUID) -> DroneDisplayResizeResult {
        var holders = activeControllersByDisplay[displayID] ?? []
        holders.remove(controllerID)
        if !holders.isEmpty {
            activeControllersByDisplay[displayID] = holders
            return result(from: backend.currentMode(for: displayID), applied: false, restored: false, reason: "held_by_other_controller")
        }
        activeControllersByDisplay.removeValue(forKey: displayID)

        guard let original = originalModes.removeValue(forKey: displayID) else {
            return result(from: backend.currentMode(for: displayID), applied: false, restored: false, reason: "no_saved_mode")
        }
        let applied = backend.applyMode(key: original.key, to: displayID)
        lastApplyAt.removeValue(forKey: displayID)
        let active = backend.currentMode(for: displayID) ?? original
        return result(from: active, applied: applied, restored: applied, reason: applied ? "restored" : "restore_failed")
    }

    private func result(
        from mode: DroneDisplayModeCandidate?,
        applied: Bool,
        restored: Bool,
        reason: String
    ) -> DroneDisplayResizeResult {
        DroneDisplayResizeResult(
            applied: applied,
            width: mode?.width ?? 0,
            height: mode?.height ?? 0,
            pixelWidth: mode?.pixelWidth ?? 0,
            pixelHeight: mode?.pixelHeight ?? 0,
            isHiDPI: mode?.isHiDPI ?? false,
            restoredPreviousMode: restored,
            reason: reason
        )
    }
}
