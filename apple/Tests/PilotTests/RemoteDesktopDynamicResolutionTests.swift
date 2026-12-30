import Foundation
import Network
import Testing
@preconcurrency @testable import RoyalVNCKit
@testable import Pilot

@Suite("Remote desktop dynamic resolution")
@MainActor
struct RemoteDesktopDynamicResolutionTests {
    @Test("Sizing policy preserves aspect ratio for compact grid cards, rounds to even bounds, and deduplicates jitter")
    func sizingPolicyAspectAndJitter() throws {
        // Compact 2x2 grid card (680x380, ~1.79 aspect) scales up uniformly to >= 480 height.
        let compact = try #require(
            RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 680, height: 380), backingScaleFactor: 2)
        )
        #expect(compact.logicalHeight == 480)
        #expect(compact.logicalWidth == 858)
        #expect(compact.logicalWidth.isMultiple(of: 2) && compact.logicalHeight.isMultiple(of: 2))
        #expect(compact.scaleFactor == 2)
        #expect(compact.pixelWidth == 1716 && compact.pixelHeight == 960)

        // Normal full pane passes through even-aligned.
        let full = try #require(
            RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 1441, height: 901), backingScaleFactor: 1)
        )
        #expect(full.logicalWidth == 1442 && full.logicalHeight == 902 && full.scaleFactor == 1)

        // Tiny / degenerate viewports are ignored.
        #expect(RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 40, height: 40), backingScaleFactor: 2) == nil)

        // Jitter below 24pt is suppressed; >= 24pt or scale change dispatches.
        let slight = try #require(
            RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 1450, height: 910), backingScaleFactor: 1)
        )
        #expect(!RemoteDesktopDynamicResolutionPolicy.shouldDispatch(target: slight, previous: full))

        let meaningful = try #require(
            RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 1500, height: 900), backingScaleFactor: 1)
        )
        #expect(RemoteDesktopDynamicResolutionPolicy.shouldDispatch(target: meaningful, previous: full))

        let scaleChanged = try #require(
            RemoteDesktopDynamicResolutionPolicy.computeTarget(pointSize: CGSize(width: 1440, height: 900), backingScaleFactor: 2)
        )
        #expect(RemoteDesktopDynamicResolutionPolicy.shouldDispatch(target: scaleChanged, previous: full))
    }

    @Test("Drone matcher matches connected display.v1 Drones fail-closed by exact host, .local, Bonjour, or nickname")
    func droneMatcherMatchesFailClosed() {
        let mini1 = UUID()
        let mini2 = UUID()
        let linux = UUID()
        let offline = UUID()
        let candidates = [
            RemoteDesktopDroneMatcher.Candidate(
                id: mini1, name: "mini-m4-01", discoveryID: "mini-m4-01",
                hosts: ["mini-m4-01.tailnet.ts.net"], bonjourNames: ["mini-m4-01"],
                isConnected: true, capabilities: [DroneProtocol.displayV1Capability]
            ),
            RemoteDesktopDroneMatcher.Candidate(
                id: mini2, name: "Studio", discoveryID: nil,
                hosts: ["192.168.1.42"], bonjourNames: [],
                isConnected: true, capabilities: [DroneProtocol.displayV1Capability]
            ),
            RemoteDesktopDroneMatcher.Candidate(
                id: linux, name: "linux-box", discoveryID: nil,
                hosts: ["linux-box.local"], bonjourNames: [],
                isConnected: true, capabilities: ["terminal.v2"]
            ),
            RemoteDesktopDroneMatcher.Candidate(
                id: offline, name: "mini-m4-03", discoveryID: nil,
                hosts: ["mini-m4-03.local"], bonjourNames: [],
                isConnected: false, capabilities: [DroneProtocol.displayV1Capability]
            ),
        ]

        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "mini-m4-01.local", nickname: "", candidates: candidates) == mini1)
        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "MINI-M4-01.local.", nickname: "", candidates: candidates) == mini1)
        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "192.168.1.42", nickname: "", candidates: candidates) == mini2)
        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "studio.local", nickname: "Studio", candidates: candidates) == mini2)
        // Linux worker without display.v1 and offline Mac must not match.
        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "linux-box.local", nickname: "", candidates: candidates) == nil)
        #expect(RemoteDesktopDroneMatcher.matchDroneID(host: "mini-m4-03.local", nickname: "", candidates: candidates) == nil)
    }

    @Test("Coordinator debounces bursts, dispatches both RFB and Drone resize, and restores Drone on reset")
    func coordinatorDebouncesAndRestores() async throws {
        let droneClient = MockDroneDisplayClient()
        var rfbRequests: [(UInt16, UInt16)] = []
        let coordinator = RemoteDesktopDynamicResolutionCoordinator(
            debounceDuration: .milliseconds(25),
            droneClient: droneClient
        ) { width, height in
            rfbRequests.append((width, height))
            return true
        }

        // Rapid live-resize drag coalesces into a single final dispatch.
        coordinator.noteViewportSize(CGSize(width: 1000, height: 700), backingScaleFactor: 2, isEnabled: true, isConnected: true, host: "mini-m4-01.local", nickname: "mini-m4-01")
        coordinator.noteViewportSize(CGSize(width: 1200, height: 800), backingScaleFactor: 2, isEnabled: true, isConnected: true, host: "mini-m4-01.local", nickname: "mini-m4-01")
        coordinator.noteViewportSize(CGSize(width: 1440, height: 900), backingScaleFactor: 2, isEnabled: true, isConnected: true, host: "mini-m4-01.local", nickname: "mini-m4-01")

        try await waitUntil { droneClient.requests.count == 1 && rfbRequests.count == 1 }
        #expect(rfbRequests.count == 1 && rfbRequests[0] == (1440, 900))
        #expect(droneClient.requests[0].host == "mini-m4-01.local")
        #expect(droneClient.requests[0].request == .resize(width: 1440, height: 900, scaleFactor: 2))
        #expect(coordinator.hasResizedDroneDisplay)

        // Resetting restores the Drone's original display mode.
        coordinator.resetAndRestoreIfNeeded()
        try await waitUntil { droneClient.requests.count == 2 }
        #expect(droneClient.requests[1].request == .restore())
        #expect(!coordinator.hasResizedDroneDisplay)
    }

    @Test("RFB SetDesktopSize frame encodes RFC 6143 type 251 message byte-for-byte")
    func rfbSetDesktopSizeWireEncoding() {
        let frame = VNCConnection.encodeSetDesktopSizeFrame(width: 1440, height: 900, screenID: 42, flags: 1)
        let expected: [UInt8] = [
            251, 0,             // message-type (251), padding (0)
            0x05, 0xA0,         // width = 1440
            0x03, 0x84,         // height = 900
            1, 0,               // number-of-screens = 1, padding (0)
            0, 0, 0, 42,        // screen id = 42
            0, 0,               // x-position = 0
            0, 0,               // y-position = 0
            0x05, 0xA0,         // screen width = 1440
            0x03, 0x84,         // screen height = 900
            0, 0, 0, 1,         // flags = 1
        ]
        #expect(Array(frame) == expected)
    }

    @Test("Live RFB ExtendedDesktopSize negotiation triggers client SetDesktopSize over TCP and honors administrative prohibition")
    func liveRFBExtendedDesktopSizeRoundTrip() async throws {
        let server = try ExtendedDesktopSizeVNCServer()
        defer { server.stop() }
        try await waitUntil { server.port != nil }
        let port = try #require(server.port)

        let droneClient = MockDroneDisplayClient()
        let session = RemoteDesktopSession(
            connectionID: UUID(),
            dynamicResizeDebounce: .milliseconds(25),
            droneDisplayClient: droneClient
        )
        defer { session.disconnect() }

        session.updateViewportSize(CGSize(width: 1440, height: 900), backingScaleFactor: 2)
        session.connect(
            host: "127.0.0.1",
            port: port,
            username: "",
            password: "",
            savePasswordOnSuccess: false,
            isClipboardRedirectionEnabled: false,
            isHighPerformanceEnabled: false,
            isDynamicModeEnabled: true,
            nickname: "rfb-test"
        )

        try await waitUntil { session.status == .connected }
        try await waitUntil { session.activeConnection?.supportsSetDesktopSize == true }
        try await waitUntil { server.receivedSetDesktopSizes.count == 1 }

        let received = try #require(server.receivedSetDesktopSizes.first)
        #expect(received.width == 1440)
        #expect(received.height == 900)
        #expect(received.screenID == 42)
        #expect(received.flags == 1)

        // Server rejects with resizeIsAdministrativelyProhibited -> client stops sending RFB resizes.
        server.sendProhibitedExtendedDesktopSize()
        try await waitUntil { session.activeConnection?.isSetDesktopSizeProhibited == true }
        #expect(session.activeConnection?.supportsSetDesktopSize == false)
        #expect(session.activeConnection?.requestDesktopSize(width: 1600, height: 900) == false)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Timed out waiting for dynamic resolution condition")
    }
}

@MainActor
private final class MockDroneDisplayClient: RemoteDesktopDroneDisplayClient {
    struct Call: Equatable {
        let host: String
        let nickname: String
        let request: DroneDisplayResizeRequest
    }

    var requests: [Call] = []

    func sendDisplayResize(
        host: String,
        nickname: String,
        request: DroneDisplayResizeRequest
    ) async -> DroneDisplayResizeResult? {
        requests.append(Call(host: host, nickname: nickname, request: request))
        switch request.action {
        case .resize:
            let w = request.width ?? 1440
            let h = request.height ?? 900
            let scale = UInt16(request.scaleFactor ?? 2)
            return DroneDisplayResizeResult(
                applied: true, width: w, height: h,
                pixelWidth: w * scale, pixelHeight: h * scale,
                isHiDPI: scale >= 2, restoredPreviousMode: false, reason: "matched_display_mode"
            )
        case .restore:
            return DroneDisplayResizeResult(
                applied: true, width: 2560, height: 1440,
                pixelWidth: 5120, pixelHeight: 2880,
                isHiDPI: true, restoredPreviousMode: true, reason: "restored"
            )
        }
    }
}

/// Minimal loopback RFB 3.8 server speaking SecurityType.none + ExtendedDesktopSize (-308)
/// and parsing incoming SetDesktopSize (251) client messages.
@MainActor
private final class ExtendedDesktopSizeVNCServer {
    struct ReceivedSetDesktopSize: Equatable {
        let width: UInt16
        let height: UInt16
        let screenID: UInt32
        let flags: UInt32
    }

    private let listener: NWListener
    private var client: NWConnection?
    private var buffer = Data()
    private enum Phase { case version, security, clientInit, running }
    private var phase: Phase = .version
    private var sentInitialExtendedDesktopSize = false

    private(set) var port: Int?
    private(set) var receivedSetDesktopSizes: [ReceivedSetDesktopSize] = []

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, case .ready = state else { return }
                self.port = self.listener.port.map { Int($0.rawValue) }
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            MainActor.assumeIsolated {
                guard let self, self.client == nil else { conn.cancel(); return }
                self.client = conn
                conn.start(queue: .main)
                self.send(Data("RFB 003.008\n".utf8))
                self.readNext()
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        client?.cancel()
        client = nil
        listener.cancel()
    }

    func sendProhibitedExtendedDesktopSize() {
        send(Self.extendedDesktopSizeUpdate(width: 1280, height: 800, reason: 1, status: 1, screenID: 42, flags: 1))
    }

    private func send(_ data: Data) {
        client?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func readNext() {
        client?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.consumeBuffer()
                }
                if !isComplete, self.client != nil {
                    self.readNext()
                }
            }
        }
    }

    private func consumeBuffer() {
        while true {
            switch phase {
            case .version:
                guard buffer.count >= 12 else { return }
                buffer.removeFirst(12)
                phase = .security
                send(Data([1, 1])) // 1 security type: None (1)
            case .security:
                guard buffer.count >= 1 else { return }
                buffer.removeFirst(1)
                phase = .clientInit
                send(Data([0, 0, 0, 0])) // SecurityResult OK
            case .clientInit:
                guard buffer.count >= 1 else { return }
                buffer.removeFirst(1)
                phase = .running
                send(Self.serverInit(width: 1280, height: 800, name: "Test"))
            case .running:
                guard let msgType = buffer.first else { return }
                switch msgType {
                case 0: // SetPixelFormat (20 bytes)
                    guard buffer.count >= 20 else { return }
                    buffer.removeFirst(20)
                case 2: // SetEncodings (4 + 4*N bytes)
                    guard buffer.count >= 4 else { return }
                    let count = Int(readU16(at: 2))
                    let total = 4 + count * 4
                    guard buffer.count >= total else { return }
                    buffer.removeFirst(total)
                case 3: // FramebufferUpdateRequest (10 bytes)
                    guard buffer.count >= 10 else { return }
                    buffer.removeFirst(10)
                    if !sentInitialExtendedDesktopSize {
                        sentInitialExtendedDesktopSize = true
                        send(Self.extendedDesktopSizeUpdate(width: 1280, height: 800, reason: 0, status: 0, screenID: 42, flags: 1))
                    }
                case 251: // SetDesktopSize (8 + 16*screens bytes)
                    guard buffer.count >= 8 else { return }
                    let width = readU16(at: 2)
                    let height = readU16(at: 4)
                    let count = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 6)])
                    let total = 8 + count * 16
                    guard buffer.count >= total else { return }
                    let screenID = count > 0 ? readU32(at: 8) : 0
                    let flags = count > 0 ? readU32(at: 20) : 0
                    buffer.removeFirst(total)
                    receivedSetDesktopSizes.append(
                        ReceivedSetDesktopSize(width: width, height: height, screenID: screenID, flags: flags)
                    )
                default:
                    return
                }
            }
        }
    }

    private func readU16(at offset: Int) -> UInt16 {
        let i = buffer.index(buffer.startIndex, offsetBy: offset)
        return (UInt16(buffer[i]) << 8) | UInt16(buffer[buffer.index(after: i)])
    }

    private func readU32(at offset: Int) -> UInt32 {
        let b0 = UInt32(buffer[buffer.index(buffer.startIndex, offsetBy: offset)])
        let b1 = UInt32(buffer[buffer.index(buffer.startIndex, offsetBy: offset + 1)])
        let b2 = UInt32(buffer[buffer.index(buffer.startIndex, offsetBy: offset + 2)])
        let b3 = UInt32(buffer[buffer.index(buffer.startIndex, offsetBy: offset + 3)])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func serverInit(width: UInt16, height: UInt16, name: String) -> Data {
        var data = Data()
        appendBE16(width, to: &data)
        appendBE16(height, to: &data)
        // PixelFormat: 32bpp, depth 24, little-endian, true-color, RGB 8-8-8
        data.append(contentsOf: [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        let nameBytes = Data(name.utf8)
        appendBE32(UInt32(nameBytes.count), to: &data)
        data.append(nameBytes)
        return data
    }

    private static func extendedDesktopSizeUpdate(
        width: UInt16,
        height: UInt16,
        reason: UInt16,
        status: UInt16,
        screenID: UInt32,
        flags: UInt32
    ) -> Data {
        var data = Data()
        data.append(contentsOf: [0, 0]) // FramebufferUpdate (0), padding (0)
        appendBE16(1, to: &data)        // 1 rectangle
        appendBE16(reason, to: &data)   // x = reason
        appendBE16(status, to: &data)   // y = status
        appendBE16(width, to: &data)
        appendBE16(height, to: &data)
        appendBE32(UInt32(bitPattern: Int32(-308)), to: &data) // ExtendedDesktopSize (-308)
        data.append(contentsOf: [1, 0, 0, 0]) // 1 screen + 3 bytes padding
        appendBE32(screenID, to: &data)
        appendBE16(0, to: &data)
        appendBE16(0, to: &data)
        appendBE16(width, to: &data)
        appendBE16(height, to: &data)
        appendBE32(flags, to: &data)
        return data
    }

    private static func appendBE16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendBE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
