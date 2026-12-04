import Foundation
import PencilKit
import Testing
@testable import Copilot

@Suite("Copilot dashboard integration", .serialized)
struct CopilotDashboardStateTests {
    @Test("Partial updates preserve last-good snapshots and report only received families")
    func partialUpdates() {
        let actions = ActionsDashboardSnapshot(updatedAt: 100, runs: [])
        let usage = UsageDashboardSnapshot(updatedAt: 200, estimatedCost: 4.25, totalTokens: 800, providers: [])
        let runners = RunnersDashboardSnapshot(
            enterpriseID: "enterprise",
            enterpriseName: "Enterprise",
            totalCount: 3,
            idleCount: 1,
            busyCount: 1,
            offlineCount: 1,
            runners: [],
            updatedAt: 300
        )
        var snapshots = CopilotDashboardSnapshots()

        #expect(snapshots.apply(DashboardSnapshotEnvelope(actions: actions)) == [.actions])
        #expect(snapshots.apply(DashboardSnapshotEnvelope()) == [])
        #expect(snapshots.actions == actions)
        #expect(snapshots.usage == nil)
        #expect(snapshots.runners == nil)

        #expect(snapshots.apply(usage: usage, runners: runners) == [.usage, .runners])
        #expect(snapshots.actions == actions)
        #expect(snapshots.usage == usage)
        #expect(snapshots.runners == runners)

        let replacement = ActionsDashboardSnapshot(updatedAt: 400, runs: [])
        #expect(snapshots.apply(actions: replacement, usage: nil, runners: nil) == [.actions])
        #expect(snapshots.actions == replacement)
        #expect(snapshots.usage == usage)
        #expect(snapshots.runners == runners)
    }

    @Test("Persisted family files restore independently at startup")
    func persistenceAndStartupRestore() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DashboardSnapshotStore(directory: directory)
        let actions = ActionsDashboardSnapshot(updatedAt: 100, runs: [])
        let usage = UsageDashboardSnapshot(updatedAt: 200, estimatedCost: 0, totalTokens: 0, providers: [])
        let runners = RunnersDashboardSnapshot(
            enterpriseID: "enterprise",
            enterpriseName: "Enterprise",
            totalCount: 0,
            idleCount: 0,
            busyCount: 0,
            offlineCount: 0,
            runners: [],
            updatedAt: 300
        )

        try store.write(actions, for: .actions)
        try store.write(usage, for: .usage)
        try store.write(runners, for: .runners)
        let restored = CopilotDashboardSnapshots(store: store)

        #expect(restored.actions == actions)
        #expect(restored.usage == usage)
        #expect(restored.runners == runners)
    }

    @Test("Dashboard deep links select their family", arguments: [
        DashboardFamily.actions, DashboardFamily.usage, DashboardFamily.runners,
    ])
    func dashboardDeepLinks(family: DashboardFamily) throws {
        let url = try #require(URL(string: "kneeboard://\(family.rawValue)"))
        #expect(CopilotDashboardRoute(url: url)?.family == family)
        let pathURL = try #require(URL(string: "kneeboard:///\(family.rawValue)"))
        #expect(CopilotDashboardRoute(url: pathURL)?.family == family)
    }

    @Test("Unrelated and malformed deep links are ignored")
    func invalidDeepLinks() throws {
        for string in [
            "https://actions",
            "kneeboard://unknown",
            "kneeboard://actions/extra",
            "kneeboard://actions?push=true",
            "kneeboard://user@actions",
            "kneeboard:",
        ] {
            let url = try #require(URL(string: string))
            #expect(CopilotDashboardRoute(url: url) == nil)
        }
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("CopilotDashboardStateTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
}

@MainActor
private final class ResyncCounter {
    var count = 0
}

/// Issue #431: Copilot re-sends its full drawing to every newly authenticated
/// Pilot session, because the receiver's disconnected queue keeps only the
/// newest packets. These drive the real callbacks ``MirrorModel`` installs on
/// its ``FrameReceiver``. `FrameReceiver.didAuthenticatePilot` invokes
/// `onConnectedChanged(true)` and then flushes its queue on the receiver's
/// serial queue; the resync this hook triggers is enqueued on that same queue
/// later, from the main actor, so it always follows the flushed packets.
@Suite("Copilot annotation mirror wiring", .serialized)
@MainActor
struct CopilotAnnotationMirrorWiringTests {
    @Test("A transformed dark-mode PencilKit stroke reaches the frame protocol in visible ink")
    func canvasStrokeReachesWire() throws {
        let view = ZoomableMirrorUIView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        view.videoSize = view.bounds.size
        view.layoutIfNeeded()
        let canvas = try #require(view.subviews.flatMap(\.subviews).compactMap { $0 as? PKCanvasView }.first)
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 10)].enumerated().map { index, location in
            PKStrokePoint(location: location, timeOffset: Double(index), size: CGSize(width: 4, height: 4),
                          opacity: 1, force: 1, azimuth: 0, altitude: 1)
        }
        let stroke = PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()),
                              transform: CGAffineTransform(translationX: 100, y: 50), mask: nil)
        var packet: FrameProtocol.Packet?
        view.onAnnotation = { message in
            packet = FrameProtocol.decode(FrameProtocol.encode(.annotation(seq: 1, message: message)))
            return packet != nil
        }
        canvas.drawing = PKDrawing(strokes: [stroke])
        view.canvasViewDrawingDidChange(canvas)
        guard case .annotation(_, .addStroke(let received)) = packet else {
            Issue.record("Missing annotation packet")
            return
        }
        #expect(received.points.first == AnnotationPoint(x: 0.5, y: 0.5))
        let expected = PKInkingTool.convertColor(.black, from: .light, to: .dark)
        var red: CGFloat = 0
        expected.getRed(&red, green: nil, blue: nil, alpha: nil)
        #expect(canvas.traitCollection.userInterfaceStyle == .dark)
        #expect(red > 0.5)
        #expect(abs(received.color.red - red) < 0.001)
        #expect(received.color.alpha == 1)
    }

    @Test("Every Pilot authentication triggers a full canvas resync; a disconnect does not")
    func authenticationTriggersResync() async throws {
        let receiver = FrameReceiver()
        let model = MirrorModel(receiver: receiver)
        let resyncs = ResyncCounter()
        model.onPilotAuthenticated = { resyncs.count += 1 }
        let connectedChanged = try #require(receiver.onConnectedChanged)

        connectedChanged(true)
        #expect(await eventually { resyncs.count == 1 && model.isPilotConnected })

        connectedChanged(false)
        #expect(await eventually { !model.isPilotConnected })
        #expect(resyncs.count == 1)

        // A reconnect authenticates a new session, which resyncs again.
        connectedChanged(true)
        #expect(await eventually { resyncs.count == 2 && model.isPilotConnected })

        connectedChanged(false)
        #expect(await eventually { !model.isPilotConnected })
        #expect(resyncs.count == 2)
    }

    @Test("sendAnnotation reports an annotation too large to encode as undelivered")
    func sendAnnotationReportsUndeliverable() {
        let model = MirrorModel(receiver: FrameReceiver())
        let strokes = (0..<40).map { id in
            AnnotationStroke(
                color: AnnotationColor(red: 1, green: 0, blue: 0, alpha: 1),
                width: 0.01,
                points: (0..<1_000).map { index in
                    AnnotationPoint(
                        x: (Double(id * 1_000 + index) + 0.123456789) / 7_919.0,
                        y: (Double(index) + 0.987654321) / 7_927.0
                    )
                }
            )
        }
        // AnnotationMirrorSync advances its record of Pilot's ink only when
        // this returns true, so an oversized replacement must return false.
        #expect(!model.sendAnnotation(.replaceDrawing(AnnotationDrawing(strokes: strokes))))
        #expect(model.sendAnnotation(.addStroke(strokes[0])))
        #expect(model.sendAnnotation(.clear))
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}
