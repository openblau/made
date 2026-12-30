import AppKit
import Foundation

/// Pure sizing & jitter policy for Remote Desktop Dynamic mode (dynamic resolution).
enum RemoteDesktopDynamicResolutionPolicy {
    struct TargetSize: Equatable, Sendable {
        let logicalWidth: UInt16
        let logicalHeight: UInt16
        let pixelWidth: UInt16
        let pixelHeight: UInt16
        let scaleFactor: UInt8
    }

    static let minimumViewportSide: CGFloat = 100
    static let defaultJitterThresholdPoints = 24
    static let defaultDebounceDuration: Duration = .milliseconds(350)

    /// Converts a card viewport size in points + screen backing scale factor into
    /// bounded, even-aligned dynamic resolution targets while preserving the
    /// viewport's aspect ratio when scaling up compact grid cells.
    static func computeTarget(pointSize: CGSize, backingScaleFactor: CGFloat) -> TargetSize? {
        guard pointSize.width.isFinite, pointSize.height.isFinite,
              pointSize.width >= minimumViewportSide,
              pointSize.height >= minimumViewportSide else {
            return nil
        }

        let scale: UInt8 = backingScaleFactor.isFinite && backingScaleFactor >= 1.5 ? 2 : 1
        var width = Double(pointSize.width)
        var height = Double(pointSize.height)

        let minW = Double(DroneDisplayResizeRequest.minWidth)
        let minH = Double(DroneDisplayResizeRequest.minHeight)
        let maxW = Double(DroneDisplayResizeRequest.maxWidth)
        let maxH = Double(DroneDisplayResizeRequest.maxHeight)

        // Preserve card aspect ratio when scaling compact 2x2 grid cards up to
        // minimum usable desktop display bounds.
        if width < minW || height < minH {
            let factor = max(minW / width, minH / height)
            width *= factor
            height *= factor
        }
        if width > maxW || height > maxH {
            let factor = min(maxW / width, maxH / height)
            width *= factor
            height *= factor
        }

        let roundedW = evenClamped(width, min: DroneDisplayResizeRequest.minWidth, max: DroneDisplayResizeRequest.maxWidth)
        let roundedH = evenClamped(height, min: DroneDisplayResizeRequest.minHeight, max: DroneDisplayResizeRequest.maxHeight)
        let pixelW = UInt16(min(Int(DroneDisplayResizeRequest.maxWidth), Int(roundedW) * Int(scale)))
        let pixelH = UInt16(min(Int(DroneDisplayResizeRequest.maxHeight), Int(roundedH) * Int(scale)))

        return TargetSize(
            logicalWidth: roundedW,
            logicalHeight: roundedH,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            scaleFactor: scale
        )
    }

    static func shouldDispatch(
        target: TargetSize,
        previous: TargetSize?,
        jitterThreshold: Int = defaultJitterThresholdPoints
    ) -> Bool {
        guard let previous else { return true }
        if target.scaleFactor != previous.scaleFactor { return true }
        let dx = abs(Int(target.logicalWidth) - Int(previous.logicalWidth))
        let dy = abs(Int(target.logicalHeight) - Int(previous.logicalHeight))
        return dx >= jitterThreshold || dy >= jitterThreshold
    }

    private static func evenClamped(_ value: Double, min lower: UInt16, max upper: UInt16) -> UInt16 {
        let clamped = Swift.min(Double(upper), Swift.max(Double(lower), value))
        var even = Int((clamped / 2.0).rounded()) * 2
        if even < Int(lower) { even = Int(lower) }
        if even > Int(upper) { even = Int(upper) }
        return UInt16(even)
    }
}

/// Fail-closed matcher connecting a Remote Desktop host/nickname to an
/// authenticated, online macOS Drone advertising `display.v1`.
enum RemoteDesktopDroneMatcher {
    struct Candidate: Equatable, Sendable {
        let id: UUID
        let name: String
        let discoveryID: String?
        let hosts: [String]
        let bonjourNames: [String]
        let isConnected: Bool
        let capabilities: Set<String>
    }

    static func normalizeHost(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]"), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }

    static func baseHostName(_ normalized: String) -> String? {
        guard !normalized.isEmpty, !isIPAddress(normalized) else { return nil }
        if normalized.hasSuffix(".local") {
            let trimmed = String(normalized.dropLast(".local".count))
            return trimmed.isEmpty ? nil : trimmed
        }
        if let firstLabel = normalized.split(separator: ".").first, !firstLabel.isEmpty {
            return String(firstLabel)
        }
        return normalized
    }

    static func matchDroneID(host: String, nickname: String, candidates: [Candidate]) -> UUID? {
        let eligible = candidates.filter {
            $0.isConnected && $0.capabilities.contains(DroneProtocol.displayV1Capability)
        }
        guard !eligible.isEmpty else { return nil }

        let normalizedHost = normalizeHost(host)
        let hostBase = baseHostName(normalizedHost)
        let normalizedNickname = normalizeHost(nickname)

        if !normalizedHost.isEmpty {
            let exactHostMatches = eligible.filter { candidate in
                candidate.hosts.contains { normalizeHost($0) == normalizedHost }
            }
            if exactHostMatches.count == 1 { return exactHostMatches[0].id }
            if exactHostMatches.count > 1 { return nil }
        }

        if let hostBase {
            let baseMatches = eligible.filter { candidate in
                candidate.hosts.contains { baseHostName(normalizeHost($0)) == hostBase }
                    || candidate.bonjourNames.contains { normalizeHost($0) == hostBase || baseHostName(normalizeHost($0)) == hostBase }
                    || candidate.discoveryID.map { normalizeHost($0) == hostBase } == true
                    || normalizeHost(candidate.name) == hostBase
            }
            if baseMatches.count == 1 { return baseMatches[0].id }
            if baseMatches.count > 1 { return nil }
        }

        if !normalizedNickname.isEmpty {
            let nicknameMatches = eligible.filter { normalizeHost($0.name) == normalizedNickname }
            if nicknameMatches.count == 1 { return nicknameMatches[0].id }
        }

        return nil
    }

    private static func isIPAddress(_ value: String) -> Bool {
        if value.contains(":") { return true }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { UInt8($0) != nil }
    }
}

extension DroneStore {
    func matchingDisplayDroneID(forHost host: String, nickname: String = "") -> UUID? {
        let candidates = records.map { record -> RemoteDesktopDroneMatcher.Candidate in
            var hosts: [String] = []
            var bonjourNames: [String] = []
            for endpoint in record.endpoints {
                switch endpoint {
                case .hostPort(let endpointHost, _):
                    hosts.append(endpointHost)
                case .bonjour(let name, _, _):
                    bonjourNames.append(name)
                }
            }
            return RemoteDesktopDroneMatcher.Candidate(
                id: record.id,
                name: record.name,
                discoveryID: record.discoveryID,
                hosts: hosts,
                bonjourNames: bonjourNames,
                isConnected: states[record.id]?.isConnected == true,
                capabilities: Set(record.capabilities)
            )
        }
        return RemoteDesktopDroneMatcher.matchDroneID(host: host, nickname: nickname, candidates: candidates)
    }

    func requestRemoteDisplayResize(
        forHost host: String,
        nickname: String = "",
        request: DroneDisplayResizeRequest
    ) async -> DroneDisplayResizeResult? {
        guard let droneID = matchingDisplayDroneID(forHost: host, nickname: nickname),
              let client = terminalClient(for: droneID) as? DroneRemoteTerminalClient,
              await client.supportsDisplayResize else {
            return nil
        }
        return try? await client.resizeDisplay(request)
    }
}

/// Injectable host-side display resize backend for `RemoteDesktopSession`
/// so both RFB `SetDesktopSize` and Drone `display.v1` coordination can be
/// tested deterministically without mutating real screens.
@MainActor
protocol RemoteDesktopDroneDisplayClient: AnyObject {
    func sendDisplayResize(
        host: String,
        nickname: String,
        request: DroneDisplayResizeRequest
    ) async -> DroneDisplayResizeResult?
}

@MainActor
final class LiveRemoteDesktopDroneDisplayClient: RemoteDesktopDroneDisplayClient {
    static let shared = LiveRemoteDesktopDroneDisplayClient()

    func sendDisplayResize(
        host: String,
        nickname: String,
        request: DroneDisplayResizeRequest
    ) async -> DroneDisplayResizeResult? {
        await DroneStore.shared.requestRemoteDisplayResize(forHost: host, nickname: nickname, request: request)
    }
}

/// Debounces viewport size changes and dispatches host-side dynamic resolution
/// updates over RFB `SetDesktopSize` and/or paired Drone `display.v1`, then
/// cleanly restores any Drone display mode on disconnect.
@MainActor
final class RemoteDesktopDynamicResolutionCoordinator {
    private let debounceDuration: Duration
    private let droneClient: any RemoteDesktopDroneDisplayClient
    private let rfbResize: (_ width: UInt16, _ height: UInt16) -> Bool

    private var pendingTask: Task<Void, Never>?
    private var latestViewport: (size: CGSize, scale: CGFloat)?
    private var lastAppliedTarget: RemoteDesktopDynamicResolutionPolicy.TargetSize?
    private var lastRFBTarget: RemoteDesktopDynamicResolutionPolicy.TargetSize?
    private var resizedDroneTarget: (host: String, nickname: String)?

    init(
        debounceDuration: Duration = RemoteDesktopDynamicResolutionPolicy.defaultDebounceDuration,
        droneClient: any RemoteDesktopDroneDisplayClient = LiveRemoteDesktopDroneDisplayClient.shared,
        rfbResize: @escaping (_ width: UInt16, _ height: UInt16) -> Bool
    ) {
        self.debounceDuration = debounceDuration
        self.droneClient = droneClient
        self.rfbResize = rfbResize
    }

    var hasResizedDroneDisplay: Bool { resizedDroneTarget != nil }

    func noteViewportSize(
        _ size: CGSize,
        backingScaleFactor: CGFloat,
        isEnabled: Bool,
        isConnected: Bool,
        host: String,
        nickname: String
    ) {
        latestViewport = (size, backingScaleFactor)
        guard isEnabled, isConnected else { return }
        scheduleDispatch(host: host, nickname: nickname, forceRFB: false)
    }

    func noteConnected(isEnabled: Bool, host: String, nickname: String) {
        lastAppliedTarget = nil
        lastRFBTarget = nil
        guard isEnabled, latestViewport != nil else { return }
        scheduleDispatch(host: host, nickname: nickname, forceRFB: true)
    }

    func noteRFBCapabilityAvailable(isEnabled: Bool, isConnected: Bool, host: String, nickname: String) {
        lastRFBTarget = nil
        guard isEnabled, isConnected, latestViewport != nil else { return }
        scheduleDispatch(host: host, nickname: nickname, forceRFB: true)
    }

    func resetAndRestoreIfNeeded() {
        pendingTask?.cancel()
        pendingTask = nil
        lastAppliedTarget = nil
        lastRFBTarget = nil
        guard let target = resizedDroneTarget else { return }
        resizedDroneTarget = nil
        let client = droneClient
        Task { @MainActor in
            _ = await client.sendDisplayResize(host: target.host, nickname: target.nickname, request: .restore())
        }
    }

    private func scheduleDispatch(host: String, nickname: String, forceRFB: Bool) {
        pendingTask?.cancel()
        let delay = debounceDuration
        pendingTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            await self.dispatchLatest(host: host, nickname: nickname, forceRFB: forceRFB)
        }
    }

    private func dispatchLatest(host: String, nickname: String, forceRFB: Bool) async {
        guard let viewport = latestViewport,
              let target = RemoteDesktopDynamicResolutionPolicy.computeTarget(
                pointSize: viewport.size,
                backingScaleFactor: viewport.scale
              ) else {
            return
        }

        let shouldSendRFB = forceRFB || RemoteDesktopDynamicResolutionPolicy.shouldDispatch(
            target: target,
            previous: lastRFBTarget
        )
        if shouldSendRFB, rfbResize(target.logicalWidth, target.logicalHeight) {
            lastRFBTarget = target
        }

        guard RemoteDesktopDynamicResolutionPolicy.shouldDispatch(target: target, previous: lastAppliedTarget) else {
            return
        }
        lastAppliedTarget = target

        guard !host.isEmpty else { return }
        let request = DroneDisplayResizeRequest.resize(
            width: target.logicalWidth,
            height: target.logicalHeight,
            scaleFactor: target.scaleFactor
        )
        if let result = await droneClient.sendDisplayResize(host: host, nickname: nickname, request: request),
           result.applied {
            resizedDroneTarget = (host: host, nickname: nickname)
        }
    }
}
