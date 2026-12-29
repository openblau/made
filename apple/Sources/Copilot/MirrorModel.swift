import AVFoundation
import CoreMedia
import ImageIO
import os
import SwiftUI
import UIKit
import VideoToolbox
import WidgetKit

/// Diagnostic logger for the iPad decode/display path. Filter Console on
/// subsystem `app.blau.plotter`.
let plotterMirrorLog = Logger(subsystem: "app.blau.plotter", category: "Mirror")

/// Receives media, dashboard, and workspace replica packets from Pilot over
/// ``FrameReceiver`` and coordinates local state, widget persistence, and
/// optional off-main HEVC video rendering.
@MainActor
@Observable
final class MirrorModel {
    private static let snapshotWidgetKind = "PlotterSnapshotWidget"

    private(set) var statusText = "Idle"
    private(set) var annotationStatusText = "Annotation idle"
    /// True while the canvas drawing exceeds what Pilot can mirror, so
    /// Pilot shows no ink until a full replacement fits again (issue #431).
    private(set) var isAnnotationMirrorOutOfSync = false
    private(set) var frameCount = 0
    private(set) var isPilotConnected = false
    private(set) var videoSize: CGSize = .zero
    private(set) var pairingRequest: FrameLinkPairingRequest?

    /// True when launched with `-demoMode YES`. In demo mode the live decode /
    /// receive path is short-circuited and no network peer is touched.
    let isDemoMode = UserDefaults.standard.bool(forKey: "demoMode")

    /// Representative still frame populated only when mirroring is requested
    /// in demo mode.
    private(set) var demoImage: UIImage?

    private var lastSentAnnotationSeq: UInt32 = 0

    /// Pilot's light/dark appearance while connected. `nil` when not connected
    /// so Copilot falls back to its own system appearance.
    private(set) var pilotColorScheme: ColorScheme?

    /// Foundation-only projection of `pilotColorScheme` (`true` = dark,
    /// `false` = light, `nil` = follow system) so `CopilotStore` does not need
    /// to import SwiftUI.
    var pilotAppearanceDark: Bool? {
        switch pilotColorScheme {
        case .dark?: true
        case .light?: false
        case nil: nil
        @unknown default: nil
        }
    }

    /// Invoked on the main actor for annotation commands sent BY Pilot (undo /
    /// clear).
    var onRemoteAnnotation: ((AnnotationMessage) -> Void)?

    /// Invoked on the main actor each time a Pilot session authenticates, so
    /// the canvas resends its full drawing (issue #431).
    var onPilotAuthenticated: (() -> Void)?

    /// Replica state from Pilot, delivered on the main actor.
    var onCopilotState: ((CopilotSync.State) -> Void)?
    var onCopilotInspector: ((CopilotSync.Inspector) -> Void)?
    /// Runs on every authentication, before queued commands, so the replica
    /// store can restate what it needs from this Pilot session.
    var onCopilotSessionStarted: (() -> Void)?

    /// False for the native replica, which does not show Pilot's window as
    /// video; Pilot is told on every authentication.
    var wantsMirroring: Bool {
        didSet {
            guard wantsMirroring != oldValue else { return }
            if wantsMirroring {
                if isStarted, !isDemoMode {
                    receiver?.sendCapability(supports444: Self.supportsHEVC444Decode())
                    startFeedbackLoop()
                }
            } else {
                feedbackTask?.cancel()
                feedbackTask = nil
                CopilotActivityController.shared.end()
            }
        }
    }

    /// Independent `@Observable` dashboard snapshots and memoized projections
    /// so updates to one family never invalidate observers of another family
    /// and 60s `TimelineView` ticks never recompute projections.
    private(set) var actionsSnapshot: ActionsDashboardSnapshot?
    private(set) var usageSnapshot: UsageDashboardSnapshot?
    private(set) var runnersSnapshot: RunnersDashboardSnapshot?
    private(set) var dronesSnapshot: DronesDashboardSnapshot?
    private(set) var actionsProjection: ActionsDashboardActivityProjection?
    private(set) var usageProjection: UsageDashboardActivityProjection?
    private(set) var runnersProjection: RunnersDashboardActivityProjection?

    var dashboardSnapshots: CopilotDashboardSnapshots {
        CopilotDashboardSnapshots(actions: actionsSnapshot, usage: usageSnapshot, runners: runnersSnapshot, drones: dronesSnapshot)
    }

    private(set) var dashboardError: String?

    @ObservationIgnored private var _dashboardActivities: DashboardActivityController?
    /// Constructed lazily so ActivityKit XPC never blocks cold launch before
    /// the first frame renders.
    var dashboardActivities: DashboardActivityController {
        if let existing = _dashboardActivities { return existing }
        let created = DashboardActivityController(urlScheme: CopilotDashboardRoute.urlScheme)
        _dashboardActivities = created
        return created
    }

    @ObservationIgnored private var receiver: FrameReceiver?
    @ObservationIgnored private let renderer = HEVCMirrorRenderer()
    @ObservationIgnored private let dashboardPersistence = DashboardPersistenceWorker()
    @ObservationIgnored private let snapshotPersistence = MirrorSnapshotWorker()
    @ObservationIgnored private var feedbackTask: Task<Void, Never>?
    @ObservationIgnored private var receiverStartTask: Task<Void, Never>?
    @ObservationIgnored private var dashboardLoadTask: Task<Void, Never>?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var hasLoadedDashboards = false
    @ObservationIgnored private var pendingCommands: [CopilotSync.Command] = []
    @ObservationIgnored private var dashboardPersistGeneration: UInt64 = 0

    /// `receiver` is a test seam: when provided, callbacks are wired
    /// immediately. When omitted (production launch), `FrameReceiver` creation
    /// and Keychain reads are deferred off-main until `start()` runs after the
    /// first frame.
    init(receiver: FrameReceiver? = nil, wantsMirroring: Bool = false) {
        self.wantsMirroring = wantsMirroring
        if let receiver {
            self.receiver = receiver
            installCallbacks(on: receiver)
        }
    }

    isolated deinit {
        feedbackTask?.cancel()
        receiverStartTask?.cancel()
        dashboardLoadTask?.cancel()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        // Demo mode: skip the live receiver/decode path entirely.
        if isDemoMode {
            startDemoMode()
            return
        }

        loadDashboardsIfNeeded()

        if let receiver {
            startReceiver(receiver)
            return
        }

        receiverStartTask?.cancel()
        receiverStartTask = Task { [weak self] in
            let created = await Self.createReceiverOffMain()
            guard let self, self.isStarted, !Task.isCancelled else { return }
            self.receiverStartTask = nil
            let active: FrameReceiver
            if let existing = self.receiver {
                active = existing
            } else {
                self.receiver = created
                self.installCallbacks(on: created)
                active = created
            }
            if !self.pendingCommands.isEmpty {
                let queued = self.pendingCommands
                self.pendingCommands.removeAll()
                for command in queued {
                    _ = active.sendCopilotCommand(command)
                }
            }
            self.startReceiver(active)
        }
    }

    func stop() {
        isStarted = false
        receiverStartTask?.cancel()
        receiverStartTask = nil
        dashboardLoadTask?.cancel()
        dashboardLoadTask = nil
        feedbackTask?.cancel()
        feedbackTask = nil
        renderer.reset()
        if isDemoMode { return }
        receiver?.stop()
    }

    /// Loads persisted App Group dashboards off `@MainActor` once and syncs
    /// any already-active Live Activities without duplicating `restore()`.
    func loadDashboardsIfNeeded() {
        guard !hasLoadedDashboards, !isDemoMode else { return }
        hasLoadedDashboards = true
        dashboardLoadTask = Task(priority: .utility) { [weak self, dashboardPersistence] in
            let loaded = await dashboardPersistence.loadAll()
            guard let self, !Task.isCancelled else { return }
            self.dashboardLoadTask = nil
            var restoredFamilies: Set<DashboardFamily> = []
            if self.actionsSnapshot == nil, let actions = loaded.actions {
                self.actionsSnapshot = actions
                self.actionsProjection = actions.activityProjection
                restoredFamilies.insert(.actions)
            }
            if self.usageSnapshot == nil, let usage = loaded.usage {
                self.usageSnapshot = usage
                self.usageProjection = usage.activityProjection
                restoredFamilies.insert(.usage)
            }
            if self.runnersSnapshot == nil, let runners = loaded.runners {
                self.runnersSnapshot = runners
                self.runnersProjection = runners.activityProjection
                restoredFamilies.insert(.runners)
            }
            if self.dronesSnapshot == nil, let drones = loaded.drones {
                self.dronesSnapshot = drones

                restoredFamilies.insert(.drones)
            }
            // Touching `dashboardActivities` initializes and restores active
            // Live Activities once (already guarded inside its init).
            let activities = self.dashboardActivities
            if !restoredFamilies.isEmpty, !activities.activeFamilies.isDisjoint(with: restoredFamilies) {
                self.updateDashboardActivities(for: restoredFamilies)
            }
        }
    }

    /// Sends a replica command to Pilot. Returns false when it is out of
    /// bounds; a command sent while disconnected is queued by the link.
    @discardableResult
    func sendCommand(_ command: CopilotSync.Command) -> Bool {
        guard !isDemoMode else { return true }
        if let receiver {
            return receiver.sendCopilotCommand(command)
        }
        guard !FrameLink.encode(.kneeboardCommand(command)).isEmpty else { return false }
        if isStarted {
            pendingCommands.append(command)
            if pendingCommands.count > 16 {
                pendingCommands.removeFirst(pendingCommands.count - 16)
            }
            return true
        }
        return ensureReceiverSync().sendCopilotCommand(command)
    }

    func resolvePairingRequest(approved: Bool) {
        pairingRequest = nil
        receiver?.resolvePairingRequest(approved: approved)
    }

    func forgetPilot() {
        pairingRequest = nil
        ensureReceiverSync().revokePairing()
        frameCount = 0
        statusText = "Pilot pairing revoked"
    }

    private func startReceiver(_ receiver: FrameReceiver) {
        receiver.start()
        guard wantsMirroring else { return }
        // Advertise decode capability to the sender so it can choose chroma.
        receiver.sendCapability(supports444: Self.supportsHEVC444Decode())
        startFeedbackLoop()
    }

    private func ensureReceiverSync() -> FrameReceiver {
        if let receiver { return receiver }
        let created = FrameReceiver()
        receiver = created
        installCallbacks(on: created)
        return created
    }

    private nonisolated static func createReceiverOffMain() async -> FrameReceiver {
        await Task.detached(priority: .userInitiated) {
            FrameReceiver()
        }.value
    }

    private func installCallbacks(on receiver: FrameReceiver) {
        receiver.onPacket = { [weak self] packet in
            self?.handle(packet)
        }
        receiver.onFrame = { [weak self] data in
            self?.handleLegacyJPEG(data)
        }
        receiver.onStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.statusText != status else { return }
                self.statusText = status
            }
        }
        receiver.onFrameCountChanged = { [weak self] total in
            // Filter before hopping to MainActor to avoid 60 Hz task allocations.
            guard total == 0 || total == 1 || total.isMultiple(of: 10) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.frameCount != total else { return }
                self.frameCount = total
            }
        }
        receiver.onConnectedChanged = { [weak self] connected in
            // Reset decoder state synchronously on FrameReceiver's serial queue
            // before any packets from a new Pilot session can reach the renderer.
            self?.renderer.reset()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPilotConnected = connected
                // Drop Pilot's appearance on disconnect so Copilot returns to
                // its own system light/dark setting.
                if !connected { self.pilotColorScheme = nil }

                if self.wantsMirroring {
                    let status = CopilotSnapshotStore.Status(isConnected: connected, title: "Pilot", updatedAt: Date())
                    Task(priority: .utility) { [snapshotPersistence = self.snapshotPersistence] in
                        await snapshotPersistence.resetThrottleAndWriteStatus(status)
                        await MainActor.run {
                            WidgetCenter.shared.reloadTimelines(ofKind: Self.snapshotWidgetKind)
                        }
                    }
                    CopilotActivityController.shared.setConnected(connected, title: "Pilot")
                }

                if connected {
                    if !self.wantsMirroring { self.sendCommand(.setMirroring(false)) }
                    self.onCopilotSessionStarted?()
                    self.onPilotAuthenticated?()
                }
            }
        }
        receiver.onPairingRequestChanged = { [weak self] request in
            Task { @MainActor [weak self] in
                self?.pairingRequest = request
            }
        }
    }

    /// Seeds representative state for screenshots with no network peer.
    /// Avoids rendering the 1600×1000 mirror bitmap unless mirroring is active.
    private func startDemoMode() {
        if wantsMirroring {
            let size = CGSize(width: 1600, height: 1000)
            videoSize = size
            demoImage = Self.makeDemoFrame(size: size)
        }
        statusText = "Connected to Pilot (demo)"
        annotationStatusText = "Pilot received your annotations"
        frameCount = 1
        #if DEBUG
        applyDemoScenario()
        #endif
    }

    #if DEBUG
    /// Screenshot fixtures, reached only with `-demoMode YES -demoScenario
    /// <name>` in DEBUG builds.
    private func applyDemoScenario() {
        switch UserDefaults.standard.string(forKey: "demoScenario") {
        case "searching":
            demoImage = nil
            videoSize = .zero
            frameCount = 0
            statusText = "Searching"
        case "pairAlert", "keyChangeAlert":
            pairingRequest = FrameLinkPairingRequest(
                id: UUID(),
                displayName: "Studio Mac",
                fingerprint: "3F:A9:12:C7:5E:08:B4:D1",
                publicKey: "",
                isKeyChange: UserDefaults.standard.string(forKey: "demoScenario") == "keyChangeAlert"
            )
        case "liveActivity":
            let image = demoImage ?? Self.makeDemoFrame(size: CGSize(width: 640, height: 400))
            demoImage = image
            if let jpeg = image.jpegData(compressionQuality: 0.7) {
                let status = CopilotSnapshotStore.Status(isConnected: true, title: "Pilot", updatedAt: Date())
                Task(priority: .utility) { [snapshotPersistence] in
                    await snapshotPersistence.writeRawSnapshot(jpeg: jpeg, status: status)
                    await MainActor.run {
                        WidgetCenter.shared.reloadTimelines(ofKind: Self.snapshotWidgetKind)
                    }
                }
            } else {
                WidgetCenter.shared.reloadTimelines(ofKind: Self.snapshotWidgetKind)
            }
            CopilotActivityController.shared.setConnected(true, title: "Pilot")
        default:
            break
        }
    }

    /// Demo mode reads as connected except in the `searching` fixture.
    var isDemoConnected: Bool {
        isDemoMode && UserDefaults.standard.string(forKey: "demoScenario") != "searching"
    }
    #else
    var isDemoConnected: Bool { isDemoMode }
    #endif

    /// Draws a dark, screenshot-like still resembling a mirrored editor window.
    /// Used only in demo mode when mirroring or the `liveActivity` fixture is active.
    private static func makeDemoFrame(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext

            let colors = [
                UIColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 1]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: 0, y: size.height),
                    options: []
                )
            }

            let scale = size.width / 1600
            let barHeight: CGFloat = 60 * scale
            UIColor(red: 0.13, green: 0.14, blue: 0.18, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: size.width, height: barHeight))

            let dotColors = [
                UIColor(red: 0.99, green: 0.36, blue: 0.34, alpha: 1),
                UIColor(red: 1.00, green: 0.74, blue: 0.18, alpha: 1),
                UIColor(red: 0.24, green: 0.79, blue: 0.30, alpha: 1)
            ]
            for (i, color) in dotColors.enumerated() {
                color.setFill()
                let x = (24 + CGFloat(i) * 26) * scale
                let d = 16 * scale
                cg.fillEllipse(in: CGRect(x: x, y: barHeight / 2 - d / 2, width: d, height: d))
            }

            let sidebarWidth: CGFloat = 260 * scale
            UIColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: barHeight, width: sidebarWidth, height: size.height - barHeight))

            UIColor(white: 1, alpha: 0.14).setFill()
            for row in 0..<10 {
                let y = barHeight + (28 + CGFloat(row) * 40) * scale
                let w = CGFloat(120 + (row * 37) % 110) * scale
                cg.fill(CGRect(x: 24 * scale, y: y, width: w, height: 12 * scale))
            }

            let lineColors = [
                UIColor(red: 0.78, green: 0.57, blue: 0.96, alpha: 1),
                UIColor(red: 0.40, green: 0.78, blue: 0.96, alpha: 1),
                UIColor(red: 0.55, green: 0.86, blue: 0.55, alpha: 1),
                UIColor(white: 0.75, alpha: 1)
            ]
            let editorX = sidebarWidth + 48 * scale
            for row in 0..<18 {
                let y = barHeight + (40 + CGFloat(row) * 44) * scale
                let indent = CGFloat((row % 4) * 28) * scale
                let w = CGFloat(180 + (row * 53) % 520) * scale
                lineColors[row % lineColors.count].withAlphaComponent(0.55).setFill()
                cg.fill(CGRect(x: editorX + indent, y: y, width: w, height: 14 * scale))
            }
        }
    }

    func attach(_ displayLayer: AVSampleBufferDisplayLayer) {
        let activeReceiver = ensureReceiverSync()
        renderer.attach(
            displayLayer,
            onDecodeFailure: { [weak activeReceiver] in
                // The display layer failed; flush and pull a fresh keyframe.
                activeReceiver?.requestKeyframe()
            },
            onVideoSizeChanged: { [weak self] size in
                Task { @MainActor [weak self] in
                    guard let self, self.videoSize != size else { return }
                    self.videoSize = size
                }
            }
        )
    }

    /// Hands `message` to the frame link. Returns `false` when it could not be
    /// encoded (too large), so the canvas does not assume Pilot applied it.
    func sendAnnotation(_ message: AnnotationMessage) -> Bool {
        lastSentAnnotationSeq &+= 1
        guard ensureReceiverSync().sendAnnotation(message, seq: lastSentAnnotationSeq) else { return false }
        annotationStatusText = "Sending annotations over frame stream"
        return true
    }

    /// Records whether Pilot's ink currently mirrors this canvas (issue #431).
    func setAnnotationMirrorOutOfSync(_ outOfSync: Bool) {
        guard isAnnotationMirrorOutOfSync != outOfSync else { return }
        isAnnotationMirrorOutOfSync = outOfSync
        annotationStatusText = outOfSync
            ? "Drawing too large to mirror to Pilot"
            : "Sending annotations over frame stream"
    }

    private func acknowledgeAnnotation(_ seq: UInt32) {
        guard !isAnnotationMirrorOutOfSync else { return }
        annotationStatusText = "Pilot received your annotations"
    }

    /// Called on the receiver's internal queue. Video packets bypass
    /// `@MainActor` completely and run in strict FIFO order on the renderer's
    /// dedicated serial queue.
    private nonisolated func handle(_ packet: FrameLink.Packet) {
        switch packet {
        case .configuration(let config):
            renderer.handleConfiguration(config)
            return
        case .sample(let sample):
            renderer.handleSample(sample)
            return
        case .dashboard, .annotationAck, .appearance, .annotation, .kneeboardState, .kneeboardInspector:
            break
        default:
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            switch packet {
            case .dashboard(let envelope):
                self.applyDashboard(envelope)
            case .annotationAck(let seq):
                self.acknowledgeAnnotation(seq)
            case .appearance(let isDark):
                let scheme: ColorScheme = isDark ? .dark : .light
                if self.pilotColorScheme != scheme { self.pilotColorScheme = scheme }
            case .annotation(_, let message):
                // A command from Pilot (undo/clear) — apply to the local canvas.
                self.onRemoteAnnotation?(message)
            case .kneeboardState(let state):
                self.onCopilotState?(state)
            case .kneeboardInspector(let inspector):
                self.onCopilotInspector?(inspector)
            default:
                break
            }
        }
    }

    private func applyDashboard(_ envelope: DashboardSnapshotEnvelope) {
        var next = dashboardSnapshots
        let updated = next.apply(envelope)
        guard !updated.isEmpty else { return }

        if updated.contains(.actions), let actions = next.actions {
            actionsSnapshot = actions
            actionsProjection = actions.activityProjection
        }
        if updated.contains(.usage), let usage = next.usage {
            usageSnapshot = usage
            usageProjection = usage.activityProjection
        }
        if updated.contains(.runners), let runners = next.runners {
            runnersSnapshot = runners
            runnersProjection = runners.activityProjection
        }
        if updated.contains(.drones), let drones = next.drones {
            dronesSnapshot = drones

        }

        let actionsToPersist = updated.contains(.actions) ? actionsSnapshot : nil
        let usageToPersist = updated.contains(.usage) ? usageSnapshot : nil
        let runnersToPersist = updated.contains(.runners) ? runnersSnapshot : nil
        let dronesToPersist = updated.contains(.drones) ? dronesSnapshot : nil
        dashboardPersistGeneration &+= 1
        let generation = dashboardPersistGeneration

        Task(priority: .utility) { [weak self, dashboardPersistence] in
            let result = await dashboardPersistence.persist(
                actions: actionsToPersist,
                usage: usageToPersist,
                runners: runnersToPersist, drones: dronesToPersist
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.dashboardPersistGeneration == generation {
                    self.dashboardError = result.errors.isEmpty ? nil : result.errors.joined(separator: "\n")
                }
                for family in DashboardFamily.allCases where result.changed.contains(family) {
                    self.reloadDashboardTimeline(family)
                }
            }
        }

        if let activities = _dashboardActivities, !activities.activeFamilies.isDisjoint(with: updated) {
            updateDashboardActivities(for: updated)
        }
    }

    private func updateDashboardActivities(for families: Set<DashboardFamily>) {
        let actions = families.contains(.actions) ? actionsSnapshot : nil
        let usage = families.contains(.usage) ? usageSnapshot : nil
        let runners = families.contains(.runners) ? runnersSnapshot : nil
        let drones = families.contains(.drones) ? dronesSnapshot : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let actions {
                await self.dashboardActivities.updateActions(actions)
            }
            if let usage {
                await self.dashboardActivities.updateUsage(usage)
            }
            if let runners {
                await self.dashboardActivities.updateRunners(runners)
            }
            if let drones {
                await self.dashboardActivities.updateDrones(drones)
            }
        }
    }

    private func reloadDashboardTimeline(_ family: DashboardFamily) {
        switch family {
        case .actions:
            WidgetCenter.shared.reloadTimelines(ofKind: DashboardWidgetKind.actions)
        case .usage:
            WidgetCenter.shared.reloadTimelines(ofKind: DashboardWidgetKind.usage)
        case .runners:
            WidgetCenter.shared.reloadTimelines(ofKind: DashboardWidgetKind.runners)
        case .drones:
            WidgetCenter.shared.reloadTimelines(ofKind: DashboardWidgetKind.drones)
        }
    }

    private func startFeedbackLoop() {
        feedbackTask?.cancel()
        feedbackTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.wantsMirroring else { return }
                self.emitLinkFeedback()
            }
        }
    }

    private func emitLinkFeedback() {
        guard let feedback = renderer.takeFeedbackSnapshot() else { return }
        receiver?.sendLinkFeedback(lossPct: feedback.lossPct, rttMs: 0, queueDepth: feedback.queueDepth)
    }

    /// Probes hardware HEVC 4:4:4 (Range Extensions) decode support once and
    /// caches the result. Safely returns `false` on Simulator and on hardware
    /// without a hardware-accelerated 4:4:4 HEVC decoder.
    static func supportsHEVC444Decode() -> Bool {
        cachedSupportsHEVC444Decode
    }

    private static let cachedSupportsHEVC444Decode: Bool = probeHEVC444HardwareDecode()

    /// Valid 64x64 8-bit 4:4:4 HEVC (RExt) VPS/SPS/PPS generated by
    /// VideoToolbox for hardware decoder capability probing.
    static let hevc444ProbeParameterSets: (vps: Data, sps: Data, pps: Data) = (
        vps: Data([
            0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00,
            0xBE, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00, 0x1E, 0x15, 0xC0, 0x90
        ]),
        sps: Data([
            0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0xBE, 0x08, 0x00,
            0x00, 0x03, 0x00, 0x00, 0x1E, 0x90, 0x02, 0x84, 0x08, 0x38, 0x18, 0x7C,
            0x40, 0xAF, 0x72, 0x2C, 0xA8, 0x80
        ]),
        pps: Data([0x44, 0x01, 0xC0, 0x2C, 0xBD, 0x14, 0xD9])
    )

    private static func probeHEVC444HardwareDecode() -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) else { return false }
        let sets = hevc444ProbeParameterSets
        guard let formatDescription = HEVCMirrorRenderer.makeFormatDescription(
            vps: sets.vps,
            sps: sets.sps,
            pps: sets.pps
        ) else { return false }

        let decoderSpec: CFDictionary = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true
        ] as CFDictionary
        let destinationAttributes: CFDictionary = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        ] as CFDictionary

        var session: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec,
            imageBufferAttributes: destinationAttributes,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return false }
        defer { VTDecompressionSessionInvalidate(session) }

        var usingHardware: CFTypeRef?
        let propStatus = VTSessionCopyProperty(
            session,
            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: kCFAllocatorDefault,
            valueOut: &usingHardware
        )
        return propStatus == noErr && (usingHardware as? Bool) == true
        #endif
    }

    /// Compatibility with the original JPEG stream. Validation, deduplication,
    /// downsampling, and App Group disk writes run off `@MainActor`.
    private nonisolated func handleLegacyJPEG(_ data: Data) {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let mirroring = await MainActor.run { self.wantsMirroring }
            guard mirroring else { return }
            let shouldNudge = await self.snapshotPersistence.ingestLegacyJPEG(data)
            guard shouldNudge else { return }
            await MainActor.run {
                WidgetCenter.shared.reloadTimelines(ofKind: Self.snapshotWidgetKind)
                CopilotActivityController.shared.touch(title: "Pilot")
            }
        }
    }
}

/// Serial background actor owning App Group dashboard reads and atomic writes.
private actor DashboardPersistenceWorker {
    private var store: DashboardSnapshotStore?

    private func ensureStore() -> DashboardSnapshotStore {
        if let store { return store }
        let created = DashboardSnapshotStore(appGroup: CopilotSnapshotStore.appGroupID)
        store = created
        return created
    }

    func loadAll() -> CopilotDashboardSnapshots {
        CopilotDashboardSnapshots(store: ensureStore())
    }

    func persist(
        actions: ActionsDashboardSnapshot?,
        usage: UsageDashboardSnapshot?,
        runners: RunnersDashboardSnapshot?,
        drones: DronesDashboardSnapshot? = nil
    ) -> (changed: Set<DashboardFamily>, errors: [String]) {
        let store = ensureStore()
        var changed: Set<DashboardFamily> = []
        var errors: [String] = []
        if let actions {
            do {
                if try store.writeIfChanged(actions, for: .actions) { changed.insert(.actions) }
            } catch {
                errors.append("\(DashboardFamily.actions.title): \(error.localizedDescription)")
                plotterMirrorLog.error("dashboard: failed to persist actions: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let usage {
            do {
                if try store.writeIfChanged(usage, for: .usage) { changed.insert(.usage) }
            } catch {
                errors.append("\(DashboardFamily.usage.title): \(error.localizedDescription)")
                plotterMirrorLog.error("dashboard: failed to persist usage: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let runners {
            do {
                if try store.writeIfChanged(runners, for: .runners) { changed.insert(.runners) }
            } catch {
                errors.append("\(DashboardFamily.runners.title): \(error.localizedDescription)")
                plotterMirrorLog.error("dashboard: failed to persist runners: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let drones {
            do {
                if try store.writeIfChanged(drones, for: .drones) { changed.insert(.drones) }
            } catch {
                errors.append("\(DashboardFamily.drones.title): \(error.localizedDescription)")
                plotterMirrorLog.error("dashboard: failed to persist drones: \(error.localizedDescription, privacy: .public)")
            }
        }
        return (changed, errors)
    }
}

/// Serial background actor handling legacy mirror snapshot deduplication,
/// pre-downsampling, and App Group persistence off `@MainActor`.
private actor MirrorSnapshotWorker {
    private static let snapshotNudgeInterval: TimeInterval = 60
    private static let maxStoredPixelSize = 640

    private var lastSnapshotNudge: Date?
    private var lastWrittenData: Data?

    func resetThrottleAndWriteStatus(_ status: CopilotSnapshotStore.Status) {
        lastSnapshotNudge = nil
        lastWrittenData = nil
        CopilotSnapshotStore.writeStatus(status)
    }

    func writeRawSnapshot(jpeg: Data, status: CopilotSnapshotStore.Status) {
        lastWrittenData = jpeg
        CopilotSnapshotStore.writeSnapshot(jpeg: jpeg, status: status)
    }

    /// Validates, deduplicates, downsamples to widget pixel bounds, and writes
    /// `snapshot.jpg` off-main. Returns `true` when the widget/Live Activity
    /// should be nudged.
    func ingestLegacyJPEG(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= CopilotSnapshotStore.maxImageBytes else { return false }
        let isSameFrame = (lastWrittenData == data)
        if !isSameFrame {
            guard let prepared = Self.prepareWidgetJPEG(data, maxPixelSize: Self.maxStoredPixelSize) else {
                return false
            }
            lastWrittenData = data
            CopilotSnapshotStore.writeSnapshot(
                jpeg: prepared,
                status: CopilotSnapshotStore.Status(isConnected: true, title: "Pilot", updatedAt: Date())
            )
        }
        let now = Date()
        if let last = lastSnapshotNudge {
            guard !isSameFrame, now.timeIntervalSince(last) >= Self.snapshotNudgeInterval else { return false }
        }
        lastSnapshotNudge = now
        return true
    }

    /// Validates JPEG dimensions from the header first so a 640px widget JPEG
    /// already encoded by Pilot is written directly without decoding and
    /// re-encoding. Falls back to downsampling for older/larger payloads.
    private static func prepareWidgetJPEG(_ data: Data, maxPixelSize: Int) -> Data? {
        let sourceOptions: CFDictionary = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = props[kCGImagePropertyPixelWidth] as? Int,
              let pixelHeight = props[kCGImagePropertyPixelHeight] as? Int,
              pixelWidth > 0, pixelHeight > 0 else { return nil }
        if max(pixelWidth, pixelHeight) <= maxPixelSize {
            return data
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.78)
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Abstraction over `AVSampleBufferVideoRenderer` so `HEVCMirrorRenderer`
/// recovery, backpressure, flush, and reset paths can be unit-tested cleanly.
protocol MirrorVideoRenderer: AnyObject {
    var status: AVQueuedSampleBufferRenderingStatus { get }
    var error: (any Error)? { get }
    var isReadyForMoreMediaData: Bool { get }
    var requiresFlushToResumeDecoding: Bool { get }
    func flush()
    func flushRemovingDisplayedImage()
    func enqueue(_ sampleBuffer: CMSampleBuffer)
}

extension AVSampleBufferVideoRenderer: MirrorVideoRenderer {
    func flushRemovingDisplayedImage() {
        flush(removingDisplayedImage: true)
    }
}

/// Decodes and enqueues HEVC samples on a dedicated serial queue off
/// `@MainActor`, preserving strict FIFO packet order and checking backpressure
/// before allocating or copying sample buffers.
final class HEVCMirrorRenderer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.blau.plotter.hevc-renderer", qos: .userInteractive)
    private let feedbackLock = NSLock()
    private var highestFrameID: UInt32?
    private var expectedFrames = 0
    private var receivedFrames = 0
    private var coarseQueueDepth = 0

    // Accessed strictly on `queue`:
    private weak var videoRenderer: (any MirrorVideoRenderer)?
    private var formatDescription: CMVideoFormatDescription?
    private var sampleIndex: Int64 = 0
    /// After a new configuration, frame gap, or decoder failure, wait for a
    /// keyframe before enqueuing so the decoder never sees broken P-frames.
    private var awaitingKeyframe = true
    /// Parameter sets currently in force; identical 2s resends are ignored so
    /// we don't flush/flash the layer.
    private var lastVPS = Data()
    private var lastSPS = Data()
    private var lastPPS = Data()
    private var lastReportedSize: CGSize = .zero
    private var onDecodeFailure: (@Sendable () -> Void)?
    private var onVideoSizeChanged: (@Sendable (CGSize) -> Void)?

    @MainActor
    func attach(
        _ displayLayer: AVSampleBufferDisplayLayer,
        onDecodeFailure: @escaping @Sendable () -> Void,
        onVideoSizeChanged: @escaping @Sendable (CGSize) -> Void
    ) {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
        attach(
            renderer: displayLayer.sampleBufferRenderer,
            onDecodeFailure: onDecodeFailure,
            onVideoSizeChanged: onVideoSizeChanged
        )
    }

    func attach(
        renderer: any MirrorVideoRenderer,
        onDecodeFailure: @escaping @Sendable () -> Void,
        onVideoSizeChanged: @escaping @Sendable (CGSize) -> Void
    ) {
        let boxedRenderer = UncheckedSendableBox(value: renderer)
        queue.async { [weak self] in
            guard let self else { return }
            self.videoRenderer = boxedRenderer.value
            self.onDecodeFailure = onDecodeFailure
            self.onVideoSizeChanged = onVideoSizeChanged
        }
    }

    /// Resets stream tracking and flushes decoder state across disconnects and
    /// Pilot restarts so stale `highestFrameID` or `awaitingKeyframe` never
    /// leaks into a fresh session.
    func reset() {
        feedbackLock.lock()
        highestFrameID = nil
        expectedFrames = 0
        receivedFrames = 0
        coarseQueueDepth = 0
        feedbackLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.formatDescription = nil
            self.sampleIndex = 0
            self.awaitingKeyframe = true
            self.lastVPS = Data()
            self.lastSPS = Data()
            self.lastPPS = Data()
            self.videoRenderer?.flush()
        }
    }

    func handleConfiguration(_ config: FrameLink.VideoConfiguration) {
        queue.async { [weak self] in
            self?.handleConfigurationOnQueue(config)
        }
    }

    func handleSample(_ sample: FrameLink.VideoSample) {
        queue.async { [weak self] in
            self?.enqueueOnQueue(sample)
        }
    }

    /// Test seam: waits for all previously queued renderer work to complete.
    func drainForTesting() {
        queue.sync {}
    }

    func takeFeedbackSnapshot() -> (lossPct: Double, queueDepth: Int)? {
        feedbackLock.lock()
        defer { feedbackLock.unlock() }
        guard expectedFrames > 0 else { return nil }
        let lost = max(0, expectedFrames - receivedFrames)
        let lossPct = min(100, (Double(lost) / Double(expectedFrames)) * 100)
        let queueDepth = coarseQueueDepth
        expectedFrames = 0
        receivedFrames = 0
        return (lossPct, queueDepth)
    }

    private func handleConfigurationOnQueue(_ config: FrameLink.VideoConfiguration) {
        let size = CGSize(width: config.width, height: config.height)
        if size != lastReportedSize {
            lastReportedSize = size
            onVideoSizeChanged?(size)
        }
        if formatDescription != nil,
           config.vps == lastVPS, config.sps == lastSPS, config.pps == lastPPS {
            return
        }
        formatDescription = Self.makeFormatDescription(vps: config.vps, sps: config.sps, pps: config.pps)
        lastVPS = config.vps
        lastSPS = config.sps
        lastPPS = config.pps
        plotterMirrorLog.log("renderer: NEW configuration \(config.width, privacy: .public)x\(config.height, privacy: .public) -> formatDesc \(self.formatDescription == nil ? "NIL (build failed)" : "ok", privacy: .public)")
        sampleIndex = 0
        awaitingKeyframe = true
        videoRenderer?.flushRemovingDisplayedImage()
    }

    private func enqueueOnQueue(_ sample: FrameLink.VideoSample) {
        let hasFrameIDGap = trackFrameID(sample.frameID, isKeyFrame: sample.isKeyFrame)
        guard let videoRenderer, formatDescription != nil else { return }

        if hasFrameIDGap && !sample.isKeyFrame {
            awaitingKeyframe = true
            onDecodeFailure?()
            return
        }

        if videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding {
            plotterMirrorLog.error("renderer: displayLayer requires flush (status=\(videoRenderer.status.rawValue, privacy: .public), requiresFlush=\(videoRenderer.requiresFlushToResumeDecoding, privacy: .public), error=\(String(describing: videoRenderer.error), privacy: .public)); flushing + requesting keyframe")
            videoRenderer.flush()
            if !sample.isKeyFrame {
                awaitingKeyframe = true
                onDecodeFailure?()
                return
            }
            awaitingKeyframe = false
        }

        if awaitingKeyframe {
            guard sample.isKeyFrame else { return }
            awaitingKeyframe = false
        }

        // Check backpressure BEFORE allocating or wrapping the sample buffer.
        let isReady = videoRenderer.isReadyForMoreMediaData
        recordQueueDepth(isReady ? 0 : 1)
        if !isReady {
            if sample.isKeyFrame {
                videoRenderer.flush()
                if !videoRenderer.isReadyForMoreMediaData {
                    awaitingKeyframe = true
                    onDecodeFailure?()
                    return
                }
            } else {
                awaitingKeyframe = true
                onDecodeFailure?()
                return
            }
        }

        guard let sampleBuffer = makeSampleBuffer(from: sample) else { return }
        videoRenderer.enqueue(sampleBuffer)
    }

    private func trackFrameID(_ frameID: UInt32, isKeyFrame: Bool) -> Bool {
        feedbackLock.lock()
        defer { feedbackLock.unlock() }
        receivedFrames += 1
        guard let highest = highestFrameID else {
            highestFrameID = frameID
            expectedFrames += 1
            return false
        }
        let delta = frameID &- highest
        if delta == 0 {
            return false
        }
        if delta < UInt32(1) << 31 {
            expectedFrames += Int(delta)
            highestFrameID = frameID
            return delta > 1
        }
        if isKeyFrame {
            highestFrameID = frameID
            expectedFrames += 1
        }
        return false
    }

    private func recordQueueDepth(_ depth: Int) {
        feedbackLock.lock()
        coarseQueueDepth = depth
        feedbackLock.unlock()
    }

    private func makeSampleBuffer(from sample: FrameLink.VideoSample) -> CMSampleBuffer? {
        guard let formatDescription else { return nil }

        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: sampleIndex, timescale: 60),
            decodeTimeStamp: .invalid
        )
        guard let sampleBuffer = try? EncodedVideoSample.makeZeroCopy(
            retaining: sample.data,
            format: formatDescription,
            timing: timing,
            attachments: .displayImmediately(isSync: sample.isKeyFrame)
        ) else { return nil }

        sampleIndex += 1
        return sampleBuffer
    }

    static func makeFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        vps.withUnsafeBytes { vpsRawBuffer in
            sps.withUnsafeBytes { spsRawBuffer in
                pps.withUnsafeBytes { ppsRawBuffer in
                    guard let vpsBaseAddress = vpsRawBuffer.bindMemory(to: UInt8.self).baseAddress,
                          let spsBaseAddress = spsRawBuffer.bindMemory(to: UInt8.self).baseAddress,
                          let ppsBaseAddress = ppsRawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                        return nil
                    }

                    let parameterSetPointers = [vpsBaseAddress, spsBaseAddress, ppsBaseAddress]
                    let parameterSetSizes = [vps.count, sps.count, pps.count]
                    var formatDescription: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: parameterSetPointers,
                        parameterSetSizes: parameterSetSizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDescription
                    )

                    return status == noErr ? formatDescription : nil
                }
            }
        }
    }
}
