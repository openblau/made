import AppKit
import AVFoundation
import Observation
import ScreenCaptureKit

/// Apple's signed app owns the RemoteDisplay session. Pilot can ask the
/// system about eligibility without attempting pairing or authentication.
enum ScreenContinuity {
    static let bundleID = "com.apple.ScreenContinuity"
    static let appURL = URL(fileURLWithPath: "/System/Applications/iPhone Mirroring.app")

    /// Resolve only on explicit use. The exported Swift static getter has no
    /// arguments. If its signature changes, let the system app decide instead.
    private typealias EligibilityCheck = @convention(thin) () -> Bool
    @MainActor private static let eligibilityCheck: EligibilityCheck? = {
        let path = "/System/Library/PrivateFrameworks/ScreenContinuityServices.framework/ScreenContinuityServices"
        guard let framework = dlopen(path, RTLD_LAZY | RTLD_LOCAL),
              let getter = dlsym(framework, "$s24ScreenContinuityServices0B11EligibilityV25isiPhoneMirroringEligibleSbvgZ")
        else { return nil }
        return unsafeBitCast(getter, to: EligibilityCheck.self)
    }()

    @MainActor static var isEligible: Bool? { eligibilityCheck?() }

    @MainActor static func showApp() {
        NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
    }

    struct Candidate {
        let id: CGWindowID
        let pid: pid_t
        let bundle: String
        let layer: Int
        let visible: Bool
        let title: String?
        let applicationName: String
    }

    /// Match the localized main window title. Reject settings, sheets and
    /// ambiguous results, even if they belong to the same process.
    static func mainWindow(in candidates: [Candidate], pid: pid_t) -> CGWindowID? {
        let matches = candidates.filter {
            $0.pid == pid && $0.bundle == bundleID && $0.layer == 0 && $0.visible
                && !$0.applicationName.isEmpty && $0.title == $0.applicationName
        }
        return matches.count == 1 ? matches.first?.id : nil
    }

    static func captureSize(points: CGSize, scale: CGFloat) -> CGSize? {
        let longest = max(points.width, points.height)
        guard points.width.isFinite, points.height.isFinite, points.width > 1, points.height > 1,
              scale.isFinite, scale > 0 else { return nil }
        let factor = min(scale, 2560 / longest)
        return CGSize(width: max(2, (points.width * factor).rounded()), height: max(2, (points.height * factor).rounded()))
    }
}

enum MirroringEvent: Sendable {
    case frame, suspended, stopped
    typealias Handler = @MainActor @Sendable (MirroringEvent) -> Void
}

@MainActor
protocol IPhoneMirroringSource: AnyObject {
    var layer: AVSampleBufferDisplayLayer { get }
    func start(onEvent: @escaping MirroringEvent.Handler) async throws
    func stop()
}

@MainActor @Observable
final class IPhoneMirroringSession {
    enum Status: Equatable {
        case stopped, starting, previewing, permissionRequired, failed(String)
    }

    private(set) var status = Status.stopped
    var layer: AVSampleBufferDisplayLayer? { source?.layer }
    @ObservationIgnored private var source: (any IPhoneMirroringSource)?
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private let makeSource: () -> any IPhoneMirroringSource
    private let hasAccess: () -> Bool
    private let startupTimeout: Duration

    init(startupTimeout: Duration = .seconds(15), hasAccess: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
         makeSource: @escaping () -> any IPhoneMirroringSource = { MirroringWindowSource() }) {
        self.startupTimeout = startupTimeout
        self.hasAccess = hasAccess
        self.makeSource = makeSource
    }

    isolated deinit { stop() }

    func start() {
        stop()
        guard hasAccess() else { status = .permissionRequired; return }
        let attempt = makeSource()
        source = attempt
        status = .starting
        waitForFrame(from: attempt, for: startupTimeout)
        startup = Task { [weak self, attempt] in
            guard !Task.isCancelled else { return }
            do {
                try await attempt.start { [weak self, weak attempt] event in
                    guard let self, let attempt, self.source === attempt else { return }
                    switch event {
                    case .frame:
                        self.timeout?.cancel()
                        self.timeout = nil
                        self.status = .previewing
                    case .suspended:
                        // A cold launch can briefly suspend the very same
                        // window between two complete frames.
                        self.waitForFrame(from: attempt, for: .seconds(2))
                    case .stopped:
                        self.fail("The iPhone Mirroring window stopped sharing. Reopen it and try again.")
                    }
                }
            } catch {
                guard let self, self.source === attempt, !Task.isCancelled else { return }
                self.fail(error.localizedDescription)
            }
        }
    }

    private func waitForFrame(from attempt: any IPhoneMirroringSource, for duration: Duration) {
        timeout?.cancel()
        timeout = Task { [weak self, weak attempt] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled, let self, let attempt, self.source === attempt else { return }
            self.fail("Open iPhone Mirroring, finish connecting, and keep its window open. Then try again.")
        }
    }

    private func fail(_ message: String) {
        stop()
        status = .failed(message)
    }

    func stop() {
        startup?.cancel()
        timeout?.cancel()
        startup = nil
        timeout = nil
        let previous = source
        source = nil
        previous?.stop()
        status = .stopped
    }
}

@MainActor
private final class MirroringWindowSource: IPhoneMirroringSource {
    let layer = AVSampleBufferDisplayLayer()
    private var stream: SCStream?
    private var output: MirroringWindowOutput?

    func start(onEvent: @escaping MirroringEvent.Handler) async throws {
        guard ScreenContinuity.isEligible != false else {
            throw CaptureError("Apple reports that iPhone Mirroring is unavailable on this Mac.")
        }
        let launch = NSWorkspace.OpenConfiguration()
        launch.activates = false
        let app = try await NSWorkspace.shared.openApplication(at: ScreenContinuity.appURL, configuration: launch)
        try Task.checkCancellation()
        guard app.bundleIdentifier == ScreenContinuity.bundleID, app.bundleURL == ScreenContinuity.appURL else {
            throw CaptureError("Couldn't verify Apple's iPhone Mirroring app.")
        }
        let window = try await findWindow(for: app)
        try Task.checkCancellation()
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let size = ScreenContinuity.captureSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale)) else {
            throw CaptureError("The iPhone Mirroring window has no visible content.")
        }
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.preservesAspectRatio = true
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.showsCursor = false
        config.capturesAudio = false
        config.captureMicrophone = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)

        layer.videoGravity = .resizeAspect
        let output = MirroringWindowOutput(layer: layer, onEvent: onEvent)
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        self.output = output
        self.stream = stream
        try await stream.startCapture()
        if Task.isCancelled { try? await stream.stopCapture() }
    }

    private func findWindow(for app: NSRunningApplication) async throws -> SCWindow {
        while !app.isTerminated {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            let candidates = content.windows.compactMap { window -> ScreenContinuity.Candidate? in
                guard let owner = window.owningApplication, owner.processID == app.processIdentifier else { return nil }
                return ScreenContinuity.Candidate(
                    id: window.windowID, pid: owner.processID, bundle: owner.bundleIdentifier,
                    layer: window.windowLayer, visible: window.isOnScreen, title: window.title, applicationName: owner.applicationName
                )
            }
            if let id = ScreenContinuity.mainWindow(in: candidates, pid: app.processIdentifier),
               let window = content.windows.first(where: { $0.windowID == id }) { return window }
            try await Task.sleep(for: .milliseconds(400))
        }
        throw CaptureError("iPhone Mirroring closed before its window appeared.")
    }

    func stop() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        output = nil
        layer.removeFromSuperlayer()
    }

    private struct CaptureError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

/// The serial output queue owns frame delivery and the first-frame flag.
/// Only lifecycle changes cross to AppKit. No frames go to disk or an encoder.
private final class MirroringWindowOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "app.blau.pilot.iphone-mirroring")
    private let renderer: AVSampleBufferVideoRenderer
    private let onEvent: MirroringEvent.Handler
    private var didSendFrame = false

    @MainActor init(layer: AVSampleBufferDisplayLayer, onEvent: @escaping MirroringEvent.Handler) {
        renderer = layer.sampleBufferRenderer
        self.onEvent = onEvent
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [onEvent] in onEvent(.stopped) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        if status == .stopped {
            DispatchQueue.main.async { [onEvent] in onEvent(.stopped) }
            return
        }
        if didSendFrame && (status == .blank || status == .suspended) {
            renderer.flush(removingDisplayedImage: true)
            didSendFrame = false
            DispatchQueue.main.async { [onEvent] in onEvent(.suspended) }
            return
        }
        guard status == .complete, sample.imageBuffer != nil else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush(removingDisplayedImage: true)
        }
        guard renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(sample)
        if !didSendFrame {
            didSendFrame = true
            DispatchQueue.main.async { [onEvent] in onEvent(.frame) }
        }
    }
}
