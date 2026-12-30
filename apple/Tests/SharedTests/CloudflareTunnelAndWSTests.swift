import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import Walkie

// MARK: - Test Doubles

private final class VirtualClock: @unchecked Sendable {
    private let current: OSAllocatedUnfairLock<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.current = OSAllocatedUnfairLock(initialState: start)
    }

    func now() -> Date {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    func advance(by duration: Duration) {
        let (secs, atto) = duration.components
        advance(by: TimeInterval(secs) + TimeInterval(atto) / 1e18)
    }
}

private final class FakeTunnelProcessHandle: CloudflareTunnelProcessHandle, @unchecked Sendable {
    private struct State {
        var running = true
        var terminated = false
        var fatalError: CloudflareTunnelError?
    }

    let processIdentifier: Int32
    let metricsAddress: String
    private let state: OSAllocatedUnfairLock<State>

    init(
        pid: Int32 = 42_001,
        metricsAddress: String = "127.0.0.1:49152",
        fatalError: CloudflareTunnelError? = nil
    ) {
        self.processIdentifier = pid
        self.metricsAddress = metricsAddress
        self.state = OSAllocatedUnfairLock(initialState: State(fatalError: fatalError))
    }

    var isRunning: Bool {
        state.withLock { $0.running }
    }

    var wasTerminated: Bool {
        state.withLock { $0.terminated }
    }

    func waitForMetricsAddress(timeout: Duration) async throws -> String {
        if let fatal = state.withLock({ $0.fatalError }) {
            throw fatal
        }
        return metricsAddress
    }

    func checkFatalFailure() -> CloudflareTunnelError? {
        state.withLock { $0.fatalError }
    }

    func terminate(gracePeriod: Duration) async {
        state.withLock {
            $0.running = false
            $0.terminated = true
        }
    }

    func terminateSynchronously() {
        state.withLock {
            $0.running = false
            $0.terminated = true
        }
    }
}

private final class FakeTunnelLauncher: CloudflareTunnelProcessLaunching, @unchecked Sendable {
    private struct State {
        var launchedSpecs: [CloudflareTunnelLaunchSpec] = []
        var handles: [FakeTunnelProcessHandle] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let makeHandle: @Sendable (CloudflareTunnelLaunchSpec) -> FakeTunnelProcessHandle

    init(makeHandle: @escaping @Sendable (CloudflareTunnelLaunchSpec) -> FakeTunnelProcessHandle) {
        self.makeHandle = makeHandle
    }

    var launchedSpecs: [CloudflareTunnelLaunchSpec] {
        state.withLock { $0.launchedSpecs }
    }

    var handles: [FakeTunnelProcessHandle] {
        state.withLock { $0.handles }
    }

    func launch(spec: CloudflareTunnelLaunchSpec) throws -> any CloudflareTunnelProcessHandle {
        let handle = makeHandle(spec)
        state.withLock {
            $0.launchedSpecs.append(spec)
            $0.handles.append(handle)
        }
        return handle
    }
}

private final class ScriptedReadinessProbe: CloudflareTunnelReadinessProbing, @unchecked Sendable {
    private struct State {
        var responses: [Result<CloudflareTunnelReadyStatus, Error>]
        var probedAddresses: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(responses: [Result<CloudflareTunnelReadyStatus, Error>]) {
        self.state = OSAllocatedUnfairLock(initialState: State(responses: responses))
    }

    var probedAddresses: [String] {
        state.withLock { $0.probedAddresses }
    }

    func probeReady(metricsAddress: String) async throws -> CloudflareTunnelReadyStatus {
        let next = state.withLock { current -> Result<CloudflareTunnelReadyStatus, Error> in
            current.probedAddresses.append(metricsAddress)
            if current.responses.count > 1 {
                return current.responses.removeFirst()
            }
            return current.responses.first ?? .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0))
        }
        return try next.get()
    }
}

/// Deterministic in-memory bidirectional WebSocket pair recording all raw wire frames.
private final class InMemoryWebSocketPair: @unchecked Sendable {
    final class Endpoint: WebSocketFrameChannel, @unchecked Sendable {
        private let sendToPeer: AsyncStream<WebSocketWireFrame>.Continuation
        private var receiveIterator: AsyncStream<WebSocketWireFrame>.Iterator
        private let receiveLock = OSAllocatedUnfairLock(initialState: false)
        private let onSendWire: @Sendable (WebSocketWireFrame) -> Void
        private let onClosePeer: @Sendable () -> Void

        init(
            inbound: AsyncStream<WebSocketWireFrame>,
            outbound: AsyncStream<WebSocketWireFrame>.Continuation,
            onSendWire: @escaping @Sendable (WebSocketWireFrame) -> Void,
            onClosePeer: @escaping @Sendable () -> Void
        ) {
            self.sendToPeer = outbound
            self.receiveIterator = inbound.makeAsyncIterator()
            self.onSendWire = onSendWire
            self.onClosePeer = onClosePeer
        }

        func send(_ frame: WebSocketWireFrame) async throws {
            guard !receiveLock.withLock({ $0 }) else { throw NoiseWebSocketError.closed }
            onSendWire(frame)
            sendToPeer.yield(frame)
        }

        func receive() async throws -> WebSocketWireFrame {
            guard let frame = await receiveIterator.next() else {
                throw NoiseWebSocketError.closed
            }
            return frame
        }

        func close(code: UInt16, reason: String?) async {
            let shouldClose = receiveLock.withLock { closed -> Bool in
                if closed { return false }
                closed = true
                return true
            }
            guard shouldClose else { return }
            sendToPeer.finish()
            onClosePeer()
        }
    }

    private let wireFrames = OSAllocatedUnfairLock<[WebSocketWireFrame]>(initialState: [])
    private let clientInboundCont: AsyncStream<WebSocketWireFrame>.Continuation
    private let serverInboundCont: AsyncStream<WebSocketWireFrame>.Continuation
    let client: Endpoint
    let server: Endpoint

    init() {
        let (clientIn, clientInCont) = AsyncStream<WebSocketWireFrame>.makeStream(bufferingPolicy: .unbounded)
        let (serverIn, serverInCont) = AsyncStream<WebSocketWireFrame>.makeStream(bufferingPolicy: .unbounded)
        self.clientInboundCont = clientInCont
        self.serverInboundCont = serverInCont
        let recorded = self.wireFrames
        self.client = Endpoint(
            inbound: clientIn,
            outbound: serverInCont,
            onSendWire: { frame in recorded.withLock { $0.append(frame) } },
            onClosePeer: { clientInCont.finish() }
        )
        self.server = Endpoint(
            inbound: serverIn,
            outbound: clientInCont,
            onSendWire: { frame in recorded.withLock { $0.append(frame) } },
            onClosePeer: { serverInCont.finish() }
        )
    }

    var recordedWireFrames: [WebSocketWireFrame] {
        wireFrames.withLock { $0 }
    }

    func injectTowardServer(_ frame: WebSocketWireFrame) {
        serverInboundCont.yield(frame)
    }

    func injectTowardClient(_ frame: WebSocketWireFrame) {
        clientInboundCont.yield(frame)
    }
}

/// Transparent loopback TCP proxy recording every raw byte transmitted on the wire
/// between `URLSessionWebSocketTask` and `NoiseWebSocketListener`.
private final class LoopbackTCPWireTap: @unchecked Sendable {
    private let targetPort: UInt16
    private let queue = DispatchQueue(label: "app.blau.tests.wire-tap")
    private let capturedBytes = OSAllocatedUnfairLock<Data>(initialState: Data())
    private let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
    private var listener: NWListener?

    init(targetPort: UInt16) {
        self.targetPort = targetPort
    }

    var rawWireData: Data {
        capturedBytes.withLock { $0 }
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { [weak self] inbound in
                self?.bridge(inbound: inbound)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard resumed.withLock({ done in
                        if done { return false }
                        done = true
                        return true
                    }) else { return }
                    if let port = listener.port?.rawValue, port > 0 {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: NoiseWebSocketError.listenerFailed("wire tap missing port"))
                    }
                case .failed(let error):
                    guard resumed.withLock({ done in
                        if done { return false }
                        done = true
                        return true
                    }) else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let active = connections.withLock { current -> [NWConnection] in
            let copy = current
            current.removeAll()
            return copy
        }
        for connection in active {
            connection.cancel()
        }
    }

    private func bridge(inbound: NWConnection) {
        guard let port = NWEndpoint.Port(rawValue: targetPort) else {
            inbound.cancel()
            return
        }
        let outbound = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        connections.withLock { $0.append(contentsOf: [inbound, outbound]) }
        inbound.start(queue: queue)
        outbound.start(queue: queue)
        forward(from: inbound, to: outbound)
        forward(from: outbound, to: inbound)
    }

    private func forward(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.capturedBytes.withLock { $0.append(data) }
                destination.send(content: data, completion: .contentProcessed { _ in })
            }
            if error != nil || isComplete {
                source.cancel()
                destination.cancel()
                return
            }
            self.forward(from: source, to: destination)
        }
    }
}

// MARK: - 1. CloudflareTunnelRuntime Suite

@Suite("CloudflareTunnelRuntime")
struct CloudflareTunnelRuntimeTests {
    @Test("builds exact PQ CLI arguments and keeps tunnel token strictly in environment")
    func launchSpecArgumentsAndEnvironment() throws {
        let origin = try #require(URL(string: "http://127.0.0.1:9443"))
        let namedConfig = CloudflareTunnelConfiguration(
            executablePath: "/opt/homebrew/bin/cloudflared",
            originURL: origin,
            mode: .namedTunnel(token: "eyJ0b2tlbiI6InNlY3JldCJ9")
        )
        let namedSpec = try namedConfig.buildLaunchSpec(
            transportProtocol: .quic,
            baseEnvironment: ["PATH": "/usr/bin", "GODEBUG": "x509sha1=1"]
        )
        #expect(namedSpec.arguments == [
            "tunnel",
            "--no-autoupdate",
            "--loglevel",
            "info",
            "--output",
            "default",
            "--metrics",
            "127.0.0.1:0",
            "--protocol",
            "quic",
            "run",
        ])
        #expect(namedSpec.environment["TUNNEL_POST_QUANTUM"] == "true")
        #expect(namedSpec.environment["GODEBUG"]?.isEmpty == true)
        #expect(namedSpec.environment["TUNNEL_TOKEN"] == "eyJ0b2tlbiI6InNlY3JldCJ9")
        #expect(!namedSpec.arguments.joined(separator: " ").contains("eyJ0b2tlbiI6InNlY3JldCJ9"))

        let ipv6Origin = try #require(URL(string: "http://[::1]:9443"))
        let quickConfig = CloudflareTunnelConfiguration(
            executablePath: "/usr/local/bin/cloudflared",
            originURL: ipv6Origin,
            mode: .quickTunnel
        )
        let quickSpec = try quickConfig.buildLaunchSpec(transportProtocol: .http2)
        #expect(quickSpec.arguments.contains("--no-autoupdate"))
        #expect(quickSpec.arguments.contains("--metrics"))
        #expect(quickSpec.arguments.contains("127.0.0.1:0"))
        #expect(quickSpec.arguments.contains("--protocol"))
        #expect(quickSpec.arguments.contains("http2"))
        #expect(quickSpec.arguments.contains("http://[::1]:9443"))
        #expect(quickSpec.environment["TUNNEL_POST_QUANTUM"] == "true")
    }

    @Test(
        "rejects non-loopback, wildcard, credentialed, or malformed ingress URLs fail-closed",
        arguments: [
            "http://0.0.0.0:9443",
            "http://[::]:9443",
            "http://192.168.1.1:9443",
            "http://example.com:9443",
            "http://localhost:9443",
            "http://127.0.0.2:9443",
            "https://127.0.0.1:9443",
            "ws://127.0.0.1:9443",
            "http://127.0.0.1:0",
            "http://127.0.0.1",
            "http://user:pass@127.0.0.1:9443",
            "http://127.0.0.1:9443?foo=bar",
            "http://127.0.0.1:9443#frag",
            "http://127.0.0.1:9443/admin",
        ]
    )
    func rejectsInvalidOriginURL(_ raw: String) {
        #expect(throws: CloudflareTunnelError.self) {
            _ = try CloudflareTunnelIngressValidator.validateLoopbackOrigin(raw)
        }
    }

    @Test("accepts strict IPv4 and IPv6 loopback origins and parses /ready payload")
    func acceptsLoopbackOriginsAndParsesReadyPayload() throws {
        let v4 = try CloudflareTunnelIngressValidator.validateLoopbackOrigin("http://127.0.0.1:9443")
        let v6 = try CloudflareTunnelIngressValidator.validateLoopbackOrigin("http://[::1]:8443")
        #expect(v4.absoluteString == "http://127.0.0.1:9443")
        #expect(v6.absoluteString == "http://[::1]:8443")

        let ready = try #require(CloudflareTunnelReadyStatus.parse(
            statusCode: 200,
            body: Data(#"{"readyConnections":4}"#.utf8)
        ))
        #expect(ready.isReady)
        #expect(ready.readyConnections == 4)

        let notReady = try #require(CloudflareTunnelReadyStatus.parse(
            statusCode: 503,
            body: Data(#"{"readyConnections":0}"#.utf8)
        ))
        #expect(!notReady.isReady)

        let zeroConns200 = try #require(CloudflareTunnelReadyStatus.parse(
            statusCode: 200,
            body: Data(#"{"readyConnections":0}"#.utf8)
        ))
        #expect(!zeroConns200.isReady)

        let oversized = Data(repeating: 0x20, count: CloudflareTunnelReadyStatus.maxResponseBytes + 1)
        #expect(CloudflareTunnelReadyStatus.parse(statusCode: 200, body: oversized) == nil)

        let parsedMetrics = CloudflareTunnelReadyStatus.parseMetricsAddress(
            fromLogLine: "2026-12-30T12:00:00Z INF Starting metrics server on 127.0.0.1:53124/metrics"
        )
        #expect(parsedMetrics == "127.0.0.1:53124")
        #expect(CloudflareTunnelReadyStatus.parseMetricsAddress(
            fromLogLine: "INF Starting metrics server on 0.0.0.0:53124/metrics"
        ) == nil)
    }

    @Test("polls /ready with exponential backoff until HTTP 200 with readyConnections > 0")
    func readinessPollingSucceedsWithBackoff() async throws {
        let clock = VirtualClock()
        let sleepDurations = OSAllocatedUnfairLock<[Duration]>(initialState: [])
        let store = InMemoryCloudflareTunnelPreferenceStore()
        let launcher = FakeTunnelLauncher { _ in
            FakeTunnelProcessHandle(metricsAddress: "127.0.0.1:51234")
        }
        let probe = ScriptedReadinessProbe(responses: [
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            .success(CloudflareTunnelReadyStatus(statusCode: 200, readyConnections: 4)),
        ])
        let config = CloudflareTunnelConfiguration(
            originURL: try #require(URL(string: "http://127.0.0.1:9443")),
            mode: .quickTunnel,
            readinessTimeout: .seconds(10),
            initialReadinessBackoff: .milliseconds(100),
            maxReadinessBackoff: .milliseconds(500)
        )
        let runtime = CloudflareTunnelRuntime(
            configuration: config,
            preferenceStore: store,
            readinessProbe: probe,
            launcher: launcher,
            now: { clock.now() },
            sleep: { duration in
                sleepDurations.withLock { $0.append(duration) }
                clock.advance(by: duration)
            }
        )

        let result = try await runtime.start()
        #expect(result.protocolUsed == .quic)
        #expect(!result.fellBackToHTTP2)
        #expect(result.metricsAddress == "127.0.0.1:51234")
        #expect(result.readyConnections == 4)
        #expect(probe.probedAddresses.count == 3)
        #expect(sleepDurations.withLock { $0 } == [.milliseconds(100), .milliseconds(200)])

        await runtime.stop()
        #expect(await runtime.state == .stopped)
        #expect(launcher.handles.first?.wasTerminated == true)
    }

    @Test("automatically falls back QUIC -> HTTP/2, persists 24h TTL, and expires after 24h")
    func automaticHTTP2FallbackAnd24HourTTL() async throws {
        let clock = VirtualClock()
        let store = InMemoryCloudflareTunnelPreferenceStore()
        let launcher = FakeTunnelLauncher { spec in
            if spec.transportProtocol == .quic {
                return FakeTunnelProcessHandle(
                    pid: 1001,
                    metricsAddress: "127.0.0.1:52001",
                    fatalError: .udpBlocked
                )
            }
            return FakeTunnelProcessHandle(pid: 1002, metricsAddress: "127.0.0.1:52002")
        }
        let probe = ScriptedReadinessProbe(responses: [
            .success(CloudflareTunnelReadyStatus(statusCode: 200, readyConnections: 2)),
        ])
        let config = CloudflareTunnelConfiguration(
            originURL: try #require(URL(string: "http://127.0.0.1:9443")),
            mode: .quickTunnel,
            readinessTimeout: .seconds(5),
            http2FallbackTTL: 24 * 60 * 60
        )
        let runtime = CloudflareTunnelRuntime(
            configuration: config,
            preferenceStore: store,
            readinessProbe: probe,
            launcher: launcher,
            now: { clock.now() },
            sleep: { clock.advance(by: $0) }
        )

        // First start: QUIC fails (UDP blocked) -> automatic fallback to HTTP/2.
        let first = try await runtime.start()
        #expect(first.protocolUsed == .http2)
        #expect(first.fellBackToHTTP2)
        #expect(launcher.launchedSpecs.map(\.transportProtocol) == [.quic, .http2])
        #expect(store.loadHTTP2Fallback() != nil)

        // 12 hours later: still inside 24h TTL -> launches directly with HTTP/2.
        clock.advance(by: 12 * 60 * 60)
        #expect(await runtime.activeTransportProtocol() == .http2)
        let second = try await runtime.start()
        #expect(second.protocolUsed == .http2)
        #expect(!second.fellBackToHTTP2)
        #expect(launcher.launchedSpecs.map(\.transportProtocol) == [.quic, .http2, .http2])

        // 24h + 1s after initial fallback: TTL expired -> clears record and retries QUIC!
        clock.advance(by: (12 * 60 * 60) + 1)
        #expect(await runtime.activeTransportProtocol() == .quic)
        #expect(store.loadHTTP2Fallback() == nil)
        await runtime.stop()
    }

    @Test("falls back QUIC -> HTTP/2 when QUIC fails to reach /ready within readinessTimeout")
    func readinessTimeoutTriggersHTTP2Fallback() async throws {
        let clock = VirtualClock()
        let store = InMemoryCloudflareTunnelPreferenceStore()
        let launcher = FakeTunnelLauncher { spec in
            let addr = spec.transportProtocol == .quic ? "127.0.0.1:53001" : "127.0.0.1:53002"
            return FakeTunnelProcessHandle(metricsAddress: addr)
        }
        let probe = ScriptedReadinessProbe(responses: [
            // QUIC polls return 503 until readinessTimeout expires.
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            .success(CloudflareTunnelReadyStatus(statusCode: 503, readyConnections: 0)),
            // HTTP/2 attempt reaches /ready HTTP 200 immediately.
            .success(CloudflareTunnelReadyStatus(statusCode: 200, readyConnections: 3)),
        ])
        let config = CloudflareTunnelConfiguration(
            originURL: try #require(URL(string: "http://127.0.0.1:9443")),
            mode: .quickTunnel,
            readinessTimeout: .milliseconds(350),
            initialReadinessBackoff: .milliseconds(100),
            maxReadinessBackoff: .milliseconds(200)
        )
        let runtime = CloudflareTunnelRuntime(
            configuration: config,
            preferenceStore: store,
            readinessProbe: probe,
            launcher: launcher,
            now: { clock.now() },
            sleep: { clock.advance(by: $0) }
        )

        let result = try await runtime.start()
        #expect(result.protocolUsed == .http2)
        #expect(result.fellBackToHTTP2)
        #expect(result.readyConnections == 3)
        #expect(launcher.launchedSpecs.map(\.transportProtocol) == [.quic, .http2])
        #expect(store.loadHTTP2Fallback() != nil)
        await runtime.stop()
    }
}

// MARK: - 2. SignedReachabilityHint Suite

@Suite("SignedReachabilityHint")
struct SignedReachabilityHintTests {
    @Test("round-trips sign and verify with pinned Curve25519 keys")
    func signAndVerifyRoundTrip() throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let issued = Date(timeIntervalSince1970: 1_760_000_000)

        let signed = try SignedReachabilityHint.sign(
            localKey: hostKey,
            pinnedPeerKey: clientKey.publicKey,
            tunnelURL: "wss://pilot-abc.tunnel.blau.app/ws",
            directEndpoints: ["192.168.1.50:9443", "100.88.12.4:9443", "[fd7a:115c:a1e0::1]:9443"],
            relayRoomHint: "enam/room-42",
            issuedAt: issued,
            ttl: 10 * 60
        )
        let raw = try signed.encode()
        #expect(raw.count <= SignedReachabilityHint.maxRawPayloadBytes)

        let verified = try SignedReachabilityHint.decodeAndVerify(
            raw,
            localKey: clientKey,
            pinnedPeerKey: hostKey.publicKey,
            now: issued.addingTimeInterval(60)
        )
        #expect(verified == signed)
        #expect(verified.webSocketTunnelURL?.absoluteString == "wss://pilot-abc.tunnel.blau.app/ws")

        // Compact SignalingRoom round-trip matches worker regex constraints.
        let sig = try signed.signalingSignature()
        let endpoints = try signed.signalingDirectEndpoints()
        let verifiedFromSignal = try SignedReachabilityHint.verifyFromSignaling(
            peerPublicKey: hostKey.publicKey.rawRepresentation.base64EncodedString(),
            directEndpoints: endpoints,
            signature: sig,
            relayHint: signed.payload.relayRoomHint,
            localKey: clientKey,
            pinnedPeerKey: hostKey.publicKey,
            now: issued.addingTimeInterval(60)
        )
        #expect(verifiedFromSignal == signed)
    }

    @Test("rejects tampered tunnelURL, directEndpoints, expiry, and wrong peer key")
    func rejectsTamperingAndWrongKeys() throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let attackerKey = Curve25519.KeyAgreement.PrivateKey()
        let issued = Date(timeIntervalSince1970: 1_760_000_000)

        let signed = try SignedReachabilityHint.sign(
            localKey: hostKey,
            pinnedPeerKey: clientKey.publicKey,
            tunnelURL: "wss://pilot.tunnel.blau.app/ws",
            directEndpoints: ["192.168.1.50:9443"],
            relayRoomHint: "enam/room-1",
            issuedAt: issued,
            ttl: 600
        )

        // Tampered tunnelURL -> invalidMAC.
        let tamperedURL = SignedReachabilityHint(
            payload: SignedReachabilityHint.Payload(
                version: signed.payload.version,
                peerPublicKey: signed.payload.peerPublicKey,
                tunnelURL: "wss://evil.attacker.example/ws",
                directEndpoints: signed.payload.directEndpoints,
                relayRoomHint: signed.payload.relayRoomHint,
                issuedAt: signed.payload.issuedAt,
                expiresAt: signed.payload.expiresAt
            ),
            macBase64: signed.macBase64
        )
        #expect(throws: SignedReachabilityHint.ValidationError.invalidMAC) {
            try tamperedURL.verify(localKey: clientKey, pinnedPeerKey: hostKey.publicKey, now: issued)
        }

        // Tampered directEndpoints -> invalidMAC.
        let tamperedEndpoint = SignedReachabilityHint(
            payload: SignedReachabilityHint.Payload(
                version: signed.payload.version,
                peerPublicKey: signed.payload.peerPublicKey,
                tunnelURL: signed.payload.tunnelURL,
                directEndpoints: ["198.51.100.99:9443"],
                relayRoomHint: signed.payload.relayRoomHint,
                issuedAt: signed.payload.issuedAt,
                expiresAt: signed.payload.expiresAt
            ),
            macBase64: signed.macBase64
        )
        #expect(throws: SignedReachabilityHint.ValidationError.invalidMAC) {
            try tamperedEndpoint.verify(localKey: clientKey, pinnedPeerKey: hostKey.publicKey, now: issued)
        }

        // Tampered expiry -> invalidMAC.
        let tamperedExpiry = SignedReachabilityHint(
            payload: SignedReachabilityHint.Payload(
                version: signed.payload.version,
                peerPublicKey: signed.payload.peerPublicKey,
                tunnelURL: signed.payload.tunnelURL,
                directEndpoints: signed.payload.directEndpoints,
                relayRoomHint: signed.payload.relayRoomHint,
                issuedAt: signed.payload.issuedAt,
                expiresAt: signed.payload.expiresAt + 120
            ),
            macBase64: signed.macBase64
        )
        #expect(throws: SignedReachabilityHint.ValidationError.invalidMAC) {
            try tamperedExpiry.verify(localKey: clientKey, pinnedPeerKey: hostKey.publicKey, now: issued)
        }

        // Wrong pinned peer key -> peerKeyMismatch.
        #expect(throws: SignedReachabilityHint.ValidationError.peerKeyMismatch) {
            try signed.verify(localKey: clientKey, pinnedPeerKey: attackerKey.publicKey, now: issued)
        }

        // Self-reflection back to host -> peerKeyMismatch.
        #expect(throws: SignedReachabilityHint.ValidationError.peerKeyMismatch) {
            try signed.verify(localKey: hostKey, pinnedPeerKey: hostKey.publicKey, now: issued)
        }
    }

    @Test("rejects expired, excessive-TTL, oversized, >8 endpoint, and invalid-URL hints")
    func rejectsBoundsAndExpiryViolations() throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let issued = Date(timeIntervalSince1970: 1_760_000_000)

        let signed = try SignedReachabilityHint.sign(
            localKey: hostKey,
            pinnedPeerKey: clientKey.publicKey,
            tunnelURL: "wss://pilot.tunnel.blau.app/ws",
            directEndpoints: ["10.0.0.2:9443"],
            issuedAt: issued,
            ttl: 300
        )

        // Expired at exact expiry timestamp.
        #expect(throws: SignedReachabilityHint.ValidationError.expired) {
            try signed.verify(
                localKey: clientKey,
                pinnedPeerKey: hostKey.publicKey,
                now: issued.addingTimeInterval(300)
            )
        }

        // Clock skew: issued > 5 min in the future.
        #expect(throws: SignedReachabilityHint.ValidationError.clockSkewExceeded) {
            try signed.verify(
                localKey: clientKey,
                pinnedPeerKey: hostKey.publicKey,
                now: issued.addingTimeInterval(-301)
            )
        }

        // TTL > 30 min rejected.
        #expect(throws: SignedReachabilityHint.ValidationError.ttlExceeded) {
            _ = try SignedReachabilityHint.sign(
                localKey: hostKey,
                pinnedPeerKey: clientKey.publicKey,
                tunnelURL: "wss://pilot.tunnel.blau.app/ws",
                issuedAt: issued,
                ttl: 31 * 60
            )
        }

        // > 8 direct endpoints rejected.
        let nineEndpoints = (1...9).map { "192.168.1.\($0):9443" }
        #expect(throws: SignedReachabilityHint.ValidationError.tooManyEndpoints) {
            _ = try SignedReachabilityHint.sign(
                localKey: hostKey,
                pinnedPeerKey: clientKey.publicKey,
                directEndpoints: nineEndpoints,
                issuedAt: issued
            )
        }

        // Oversized (> 4 KiB) raw payload rejected before JSON decode.
        let oversized = Data(repeating: 0x41, count: SignedReachabilityHint.maxRawPayloadBytes + 1)
        #expect(throws: SignedReachabilityHint.ValidationError.payloadTooLarge) {
            _ = try SignedReachabilityHint.decodeAndVerify(
                oversized,
                localKey: clientKey,
                pinnedPeerKey: hostKey.publicKey,
                now: issued
            )
        }

        // Insecure or credentialed tunnel URL rejected.
        for badURL in ["ws://pilot.tunnel.blau.app/ws", "http://pilot.tunnel.blau.app", "wss://user:pass@pilot.tunnel.blau.app/ws"] {
            #expect(throws: SignedReachabilityHint.ValidationError.invalidTunnelURL) {
                _ = try SignedReachabilityHint.sign(
                    localKey: hostKey,
                    pinnedPeerKey: clientKey.publicKey,
                    tunnelURL: badURL,
                    issuedAt: issued
                )
            }
        }
    }
}

// MARK: - 3. SignalingClient Upgraded Suite

@Suite("SignalingClient v2 (long-poll + /signal/ws)", .serialized)
struct SignalingClientV2Tests {
    private final class StubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            do {
                guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private static func readBody(from request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    @Test("encodes waitMs + signed reachability hints in POST /register and parses response")
    func registerEncodesWaitMsAndParsesHints() async throws {
        defer { StubURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let localKey = Curve25519.KeyAgreement.PrivateKey()
        let peerKey = Curve25519.KeyAgreement.PrivateKey()
        let token = try SecurePairingStore.generateToken()
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let peerHint = try SignedReachabilityHint.sign(
            localKey: peerKey,
            pinnedPeerKey: localKey.publicKey,
            tunnelURL: "wss://peer.tunnel.blau.app/ws",
            directEndpoints: ["100.77.1.2:9443"],
            relayRoomHint: "wnam/r1",
            issuedAt: now,
            ttl: 600
        )
        let peerSig = try peerHint.signalingSignature()
        let peerEndpoints = try peerHint.signalingDirectEndpoints()

        let localHint = try SignedReachabilityHint.sign(
            localKey: localKey,
            pinnedPeerKey: peerKey.publicKey,
            directEndpoints: ["192.168.1.20:45000"],
            relayRoomHint: "enam/r2",
            issuedAt: now,
            ttl: 600
        )
        let localSig = try localHint.signalingSignature()
        let localEndpoints = try localHint.signalingDirectEndpoints()

        let capturedBody = OSAllocatedUnfairLock<Data?>(initialState: nil)
        StubURLProtocol.handler = { request in
            let body = try Self.readBody(from: request)
            capturedBody.withLock { $0 = body }
            guard let requestURL = request.url,
                  let response = HTTPURLResponse(
                      url: requestURL,
                      statusCode: 200,
                      httpVersion: nil,
                      headerFields: nil
                  )
            else {
                throw URLError(.badServerResponse)
            }
            let payload = try JSONSerialization.data(withJSONObject: [
                "publicKey": peerKey.publicKey.rawRepresentation.base64EncodedString(),
                "ip": "198.51.100.7",
                "port": 51_234,
                "directEndpoints": peerEndpoints,
                "directEndpointsSignature": peerSig,
                "relayHint": "wnam/r1",
            ])
            return (response, payload)
        }

        let client = try SignalingClient(session: session)
        let peer = try #require(await client.register(
            token: token,
            publicKeyBase64: localKey.publicKey.rawRepresentation.base64EncodedString(),
            port: 45_000,
            directEndpoints: localEndpoints,
            directEndpointsSignature: localSig,
            relayHint: "enam/r2",
            waitMs: 15_000
        ))

        let rawBody = try #require(capturedBody.withLock { $0 })
        let sentJSON = try #require(
            JSONSerialization.jsonObject(with: rawBody) as? [String: Any]
        )
        #expect(sentJSON["waitMs"] as? Int == 15_000)
        #expect(sentJSON["directEndpoints"] as? [String] == localEndpoints)
        #expect(sentJSON["directEndpointsSignature"] as? String == localSig)
        #expect(sentJSON["relayHint"] as? String == "enam/r2")

        #expect(peer.directEndpoints == peerEndpoints)
        #expect(peer.directEndpointsSignature == peerSig)
        #expect(peer.relayHint == "wnam/r1")

        let verified = try peer.verifiedReachabilityHint(
            localKey: localKey,
            pinnedPeerKey: peerKey.publicKey,
            now: now.addingTimeInterval(30)
        )
        #expect(verified == peerHint)

        // Out-of-range waitMs fails closed.
        await #expect(throws: SignalingClient.SignalingError.invalidRequest) {
            _ = try await client.getPeer(
                token: token,
                publicKeyBase64: localKey.publicKey.rawRepresentation.base64EncodedString(),
                waitMs: 25_001
            )
        }
    }

    @Test("constructs /signal/ws request with header token only and decodes bounded push messages")
    func signalWebSocketRequestAndPushMessages() throws {
        let token = try SecurePairingStore.generateToken()
        let keyBase64 = Curve25519.KeyAgreement.PrivateKey()
            .publicKey.rawRepresentation.base64EncodedString()

        let prodClient = try SignalingClient()
        let wsRequest = try prodClient.makeSignalWebSocketRequest(
            token: token,
            publicKeyBase64: keyBase64,
            port: 44_321
        )
        #expect(wsRequest.url?.absoluteString == "wss://rendezvous.blau.app/signal/ws")
        #expect(wsRequest.url?.query == nil)
        #expect(!(wsRequest.url?.absoluteString.contains(token) ?? true))
        #expect(wsRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        #expect(wsRequest.value(forHTTPHeaderField: "X-Signal-Public-Key") == keyBase64)
        #expect(wsRequest.value(forHTTPHeaderField: "X-Signal-Port") == "44321")

        let localClient = try SignalingClient(
            baseURL: try #require(URL(string: "http://127.0.0.1:8787")),
            allowInsecureLocalhost: true
        )
        #expect(try localClient.signalWebSocketURL().absoluteString == "ws://127.0.0.1:8787/signal/ws")

        let peerPush = """
        {"type":"peer","peer":{"publicKey":"\(keyBase64)","ip":"203.0.113.9","port":55555,"directEndpoints":["wss://h.tunnel.blau.app"],"relayHint":"enam/r9"}}
        """
        let decoded = try SignalingClient.decodeSignalPushMessage(peerPush)
        #expect(decoded == .peer(SignalingClient.PeerEndpoint(
            publicKey: keyBase64,
            ip: "203.0.113.9",
            port: 55_555,
            directEndpoints: ["wss://h.tunnel.blau.app"],
            directEndpointsSignature: nil,
            relayHint: "enam/r9"
        )))

        #expect(try SignalingClient.decodeSignalPushMessage(#"{"type":"registered","waiting":true}"#) == .registered(waiting: true))
        #expect(try SignalingClient.decodeSignalPushMessage(#"{"type":"watching","waiting":true}"#) == .watching(waiting: true))
        #expect(try SignalingClient.decodeSignalPushMessage(#"{"type":"error","code":409,"error":"full"}"#) == .error(code: 409, message: "full"))

        let oversized = String(repeating: "x", count: SignalingClient.maxSignalWebSocketMessageBytes + 1)
        #expect(throws: SignalingClient.SignalingError.messageTooLarge) {
            _ = try SignalingClient.decodeSignalPushMessage(oversized)
        }
    }

    @Test("connectSignalWebSocket falls back cleanly to waitMs long-poll when WS upgrade fails")
    func signalWebSocketFallsBackToLongPoll() async throws {
        defer { StubURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let localKey = Curve25519.KeyAgreement.PrivateKey()
        let peerKey = Curve25519.KeyAgreement.PrivateKey()
        let peerKeyBase64 = peerKey.publicKey.rawRepresentation.base64EncodedString()
        let token = try SecurePairingStore.generateToken()
        let sawRegisterLongPoll = OSAllocatedUnfairLock(initialState: false)

        StubURLProtocol.handler = { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.path == "/signal/ws" {
                throw URLError(.cannotConnectToHost)
            }
            let body = try Self.readBody(from: request)
            if let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
               let waitMs = object["waitMs"] as? Int,
               waitMs > 0 {
                sawRegisterLongPoll.withLock { $0 = true }
            }
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            ) else {
                throw URLError(.badServerResponse)
            }
            let payload = try JSONSerialization.data(withJSONObject: [
                "publicKey": peerKeyBase64,
                "ip": "203.0.113.55",
                "port": 41_234,
            ])
            return (response, payload)
        }

        // Point at a closed loopback port so URLSessionWebSocketTask fails immediately
        // while the ephemeral URLProtocol intercepts the fallback HTTP POST /register.
        let client = try SignalingClient(
            baseURL: try #require(URL(string: "http://127.0.0.1:1")),
            session: session,
            allowInsecureLocalhost: true
        )
        let discovered = try await client.connectSignalWebSocket(
            token: token,
            publicKeyBase64: localKey.publicKey.rawRepresentation.base64EncodedString(),
            port: 45_001,
            timeout: .seconds(5)
        )
        #expect(discovered == SignalingClient.PeerEndpoint(
            publicKey: peerKeyBase64,
            ip: "203.0.113.55",
            port: 41_234
        ))
        #expect(sawRegisterLongPoll.withLock { $0 })
    }
}

// MARK: - 4. Live Loopback NoiseWebSocketTransport Suite

@Suite("NoiseWebSocketTransport")
struct NoiseWebSocketTransportTests {
    @Test("live loopback Noise IK WebSocket handshake, bidirectional E2EE, rekey, and zero-plaintext wire proof")
    func liveLoopbackHandshakeAndZeroPlaintextWireProof() async throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()

        let listener = NoiseWebSocketListener(
            staticKey: hostKey,
            allowedPeers: [clientKey.publicKey],
            bindHost: .ipv4,
            port: 0,
            rekeyAfterFrames: 2
        )
        let listenerPort = try await listener.start()
        defer { Task { await listener.stop() } }

        // Put a transparent TCP wire tap in front of the real NWListener(NWProtocolWebSocket)
        // so we capture every raw byte crossing the loopback socket in both directions!
        let wireTap = LoopbackTCPWireTap(targetPort: listenerPort)
        let tapPort = try await wireTap.start()
        defer { wireTap.stop() }

        let sessionStream = listener.makeSessionStream()
        let sessionTask = Task<NoiseWebSocketSession?, Never> {
            for await session in sessionStream {
                return session
            }
            return nil
        }

        let wsURL = try #require(URL(string: "ws://127.0.0.1:\(tapPort)"))
        let clientSession = try await NoiseWebSocketClient.connect(
            url: wsURL,
            staticKey: clientKey,
            responderStatic: hostKey.publicKey,
            allowInsecureLocalhost: true,
            rekeyAfterFrames: 2
        )
        let hostSession = try #require(await sessionTask.value)

        #expect(await hostSession.peerPublicKeyBase64 == clientKey.publicKey.rawRepresentation.base64EncodedString())
        #expect(await clientSession.peerPublicKeyBase64 == hostKey.publicKey.rawRepresentation.base64EncodedString())

        let clientSecret1 = Data("BLAU-ZERO-TRUST-SECRET-CLIENT-ALPHA-2026".utf8)
        let clientSecret2 = Data("BLAU-ZERO-TRUST-SECRET-CLIENT-BETA-2026".utf8)
        let clientSecret3 = Data("BLAU-ZERO-TRUST-SECRET-CLIENT-GAMMA-2026".utf8)
        let hostSecret1 = Data("BLAU-ZERO-TRUST-SECRET-HOST-DELTA-2026".utf8)
        let hostSecret2 = Data("BLAU-ZERO-TRUST-SECRET-HOST-EPSILON-2026".utf8)
        let hostSecret3 = Data("BLAU-ZERO-TRUST-SECRET-HOST-ZETA-2026".utf8)

        // Exchange 3 frames each way across automatic rekey threshold (rekeyAfterFrames: 2).
        for payload in [clientSecret1, clientSecret2, clientSecret3] {
            try await clientSession.send(payload, type: .reliableControl)
            let received = try await hostSession.receive()
            #expect(received.plaintext == payload)
            #expect(received.type == .reliableControl)
        }
        for payload in [hostSecret1, hostSecret2, hostSecret3] {
            try await hostSession.send(payload, type: .bestEffortBlob)
            let received = try await clientSession.receive()
            #expect(received.plaintext == payload)
            #expect(received.type == .bestEffortBlob)
        }

        // Verify periodic rekey advanced epochs cleanly on both sides.
        #expect(await clientSession.currentSendEpoch >= 1)
        #expect(await hostSession.currentReceiveEpoch >= 1)
        #expect(await hostSession.currentSendEpoch >= 1)
        #expect(await clientSession.currentReceiveEpoch >= 1)

        // Proof that raw TCP/WebSocket wire bytes contain ZERO plaintext bytes
        // (note: server -> client WebSocket frames are UNMASKED per RFC 6455, so
        // checking hostSecret* on the raw wire proves authentic AEAD encryption!).
        let capturedWire = wireTap.rawWireData
        #expect(capturedWire.count > 256)
        for marker in [
            "BLAU-ZERO-TRUST-SECRET-CLIENT-ALPHA-2026",
            "BLAU-ZERO-TRUST-SECRET-HOST-DELTA-2026",
            "BLAU-ZERO-TRUST-SECRET-HOST-EPSILON-2026",
            "BLAU-ZERO-TRUST-SECRET-HOST-ZETA-2026",
            "ZERO-TRUST-SECRET",
        ] {
            #expect(capturedWire.range(of: Data(marker.utf8)) == nil)
        }

        await clientSession.close()
        await hostSession.close()
    }

    @Test("rejects unpinned initiator and mismatched responder static key fail-closed over loopback")
    func liveLoopbackWrongKeyRejection() async throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let allowedClientKey = Curve25519.KeyAgreement.PrivateKey()
        let attackerKey = Curve25519.KeyAgreement.PrivateKey()
        let wrongHostKey = Curve25519.KeyAgreement.PrivateKey()

        let rejections = OSAllocatedUnfairLock<[NoiseWebSocketError]>(initialState: [])
        let listener = NoiseWebSocketListener(
            staticKey: hostKey,
            allowedPeers: [allowedClientKey.publicKey],
            bindHost: .ipv4,
            port: 0,
            handshakeTimeout: .seconds(3),
            onHandshakeRejected: { error in
                rejections.withLock { $0.append(error) }
            }
        )
        _ = try await listener.start()
        defer { Task { await listener.stop() } }
        let wsURL = try #require(await listener.localWebSocketURL())

        // 1. Unpinned attacker connects knowing the host's public key -> responder rejects with unauthorizedPeer.
        await #expect(throws: Error.self) {
            _ = try await NoiseWebSocketClient.connect(
                url: wsURL,
                staticKey: attackerKey,
                responderStatic: hostKey.publicKey,
                allowInsecureLocalhost: true,
                handshakeTimeout: .seconds(3)
            )
        }

        // 2. Authorized client pins the wrong responder key -> handshake fails closed.
        await #expect(throws: Error.self) {
            _ = try await NoiseWebSocketClient.connect(
                url: wsURL,
                staticKey: allowedClientKey,
                responderStatic: wrongHostKey.publicKey,
                allowInsecureLocalhost: true,
                handshakeTimeout: .seconds(3)
            )
        }

        // Give listener a brief moment to record both rejections.
        for _ in 0..<20 where rejections.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let recorded = rejections.withLock { $0 }
        #expect(recorded.contains(.unauthorizedPeer))
        #expect(recorded.contains(.handshakeFailed))
    }

    @Test("rejects replayed frames, tampered ciphertext, insecure ws:// URLs, and handles RendezvousRoom control text")
    func replayTamperURLAndRendezvousControlMode() async throws {
        // Endpoint URL security enforcement.
        let insecureRemoteURL = try #require(URL(string: "ws://tunnel.example.com/ws"))
        #expect(throws: NoiseWebSocketError.insecureOrInvalidURL) {
            _ = try NoiseWebSocketClient.validateEndpointURL(
                insecureRemoteURL,
                allowInsecureLocalhost: true
            )
        }
        let credentialedURL = try #require(URL(string: "wss://user:pass@tunnel.example.com/ws"))
        #expect(throws: NoiseWebSocketError.insecureOrInvalidURL) {
            _ = try NoiseWebSocketClient.validateEndpointURL(credentialedURL)
        }
        let validWSSURL = try #require(URL(string: "wss://tunnel.example.com/ws"))
        _ = try NoiseWebSocketClient.validateEndpointURL(validWSSURL)

        // Paired in-memory WebSocket channel in rendezvousRelay mode.
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let pair = InMemoryWebSocketPair()

        // Inject RendezvousRoom relay control text before handshake frames arrive.
        pair.injectTowardClient(.text(#"{"type":"peer-joined"}"#))
        pair.injectTowardServer(.text(#"{"type":"peer_joined"}"#))

        async let clientConnect = NoiseWebSocketClient.connect(
            channel: pair.client,
            staticKey: clientKey,
            responderStatic: hostKey.publicKey,
            mode: .rendezvousRelay
        )
        async let hostAccept = NoiseWebSocketListener.performResponderHandshake(
            channel: pair.server,
            staticKey: hostKey,
            allowedPeers: [clientKey.publicKey],
            mode: .rendezvousRelay
        )
        let (clientSession, hostSession) = try await (clientConnect, hostAccept)

        // Inject backpressure control notice mid-stream; must be ignored cleanly.
        pair.injectTowardServer(.text(#"{"type":"backpressure","action":"slow-down"}"#))

        let secretPayload = Data("CANARY-UNMASKED-WS-BINARY-PLAINTEXT".utf8)
        try await clientSession.send(secretPayload)
        let first = try await hostSession.receive()
        #expect(first.plaintext == secretPayload)

        // Verify raw unmasked binary wire frames contain ZERO plaintext bytes.
        let lastWireFrame = try #require(pair.recordedWireFrames.last)
        guard case .binary(let capturedSealedFrame) = lastWireFrame else {
            Issue.record("Expected binary wire frame")
            return
        }
        #expect(capturedSealedFrame.range(of: secretPayload) == nil)
        #expect(capturedSealedFrame.range(of: Data("CANARY".utf8)) == nil)

        // Replay exact same captured AEAD frame -> rejected with .replayedFrame(0).
        pair.injectTowardServer(.binary(capturedSealedFrame))
        await #expect(throws: NoiseWebSocketError.replayedFrame(0)) {
            _ = try await hostSession.receive()
        }

        // Tamper a single ciphertext bit on a fresh frame -> rejected with .decryptionFailed.
        try await clientSession.send(Data("fresh-message".utf8))
        let secondWire = try #require(pair.recordedWireFrames.last)
        guard case .binary(var tampered) = secondWire else {
            Issue.record("Expected binary wire frame")
            return
        }
        // Drain legitimate copy first, then inject tampered version at counter 2? No: flip bit on a new counter.
        _ = try await hostSession.receive()
        tampered[PacketCodec.headerLength] ^= 0x80
        // Rewrite counter to 99 so it passes replay pre-check and trips AEAD authentication.
        var counter99 = UInt64(99).bigEndian
        withUnsafeBytes(of: &counter99) { src in
            tampered.replaceSubrange(2..<10, with: src)
        }
        pair.injectTowardServer(.binary(tampered))
        await #expect(throws: NoiseWebSocketError.decryptionFailed) {
            _ = try await hostSession.receive()
        }

        await clientSession.close()
        await hostSession.close()
    }
}

// MARK: - 5. FrameLinkWebSocketBridge & WANRouteCandidate Suite

@Suite("FrameLinkWebSocketBridge")
struct FrameLinkWebSocketBridgeTests {
    @Test("round-trips Copilot FrameProtocol packets, Walkie SyncMessage, and DroneEnvelope over live E2EE WebSocket")
    func bridgeRoundTripOverLiveLoopback() async throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()

        let listener = NoiseWebSocketListener(
            staticKey: hostKey,
            allowedPeers: [clientKey.publicKey],
            bindHost: .ipv4,
            port: 0
        )
        _ = try await listener.start()
        defer { Task { await listener.stop() } }

        let hostStream = listener.makeSessionStream()
        let hostSessionTask = Task<NoiseWebSocketSession?, Never> {
            for await session in hostStream {
                return session
            }
            return nil
        }

        let wsURL = try #require(await listener.localWebSocketURL())
        let clientSession = try await NoiseWebSocketClient.connect(
            url: wsURL,
            staticKey: clientKey,
            responderStatic: hostKey.publicKey,
            allowInsecureLocalhost: true
        )
        let hostSession = try #require(await hostSessionTask.value)

        let clientBridge = FrameLinkWebSocketBridge(session: clientSession)
        let hostBridge = FrameLinkWebSocketBridge(session: hostSession)

        // 1. FrameProtocol.Packet.ping
        try await hostBridge.send(.ping(0x1122_3344_5566_7788))
        let rxPing = try await clientBridge.receive()
        guard case .frameLink(let pingPacket) = rxPing else {
            Issue.record("Expected frameLink ping packet")
            return
        }
        #expect(pingPacket == .ping(0x1122_3344_5566_7788))

        // 2. FrameProtocol.Packet.kneeboardState
        let workspaceID = UUID()
        let kneeboard = CopilotSync.State(
            workspaces: [],
            sidebar: [.workspace(workspaceID)],
            jobs: [],
            cockpitWorkspaceID: workspaceID,
            revision: 7,
            stateLogID: UUID()
        )
        try await hostBridge.send(.kneeboardState(kneeboard))
        let rxKneeboard = try await clientBridge.receive()
        guard case .frameLink(let kneeboardPacket) = rxKneeboard else {
            Issue.record("Expected frameLink kneeboardState packet")
            return
        }
        #expect(kneeboardPacket == .kneeboardState(kneeboard))

        // 3. FrameProtocol.Packet.dashboard
        let dashboard = DashboardSnapshotEnvelope(
            drones: DronesDashboardSnapshot(
                online: 2,
                working: 1,
                draining: 0,
                paused: 0,
                offline: 0,
                activeJobs: 1,
                readyHarvests: 0,
                rows: [DronesDashboardSnapshot.Row(id: UUID(), name: "studio-m4", status: .online)],
                updatedAt: 1_760_000_000
            )
        )
        try await hostBridge.send(.dashboard(dashboard))
        let rxDashboard = try await clientBridge.receive()
        guard case .frameLink(let dashboardPacket) = rxDashboard else {
            Issue.record("Expected frameLink dashboard packet")
            return
        }
        #expect(dashboardPacket == .dashboard(dashboard))

        // 4. Walkie SyncMessage (compact binary + JSON)
        try await clientBridge.send(.mouseMove(MouseMove(dx: 14.5, dy: -6.25)))
        let rxMove = try await hostBridge.receive()
        guard case .walkieSync(.mouseMove(let move)) = rxMove else {
            Issue.record("Expected walkieSync mouseMove")
            return
        }
        #expect(move == MouseMove(dx: 14.5, dy: -6.25))

        let speech = TranscribedSpeech(workspaceID: workspaceID, text: "ship wave 2", recordingID: UUID())
        try await clientBridge.send(.transcribedSpeech(speech))
        let rxSpeech = try await hostBridge.receive()
        guard case .walkieSync(.transcribedSpeech(let decodedSpeech)) = rxSpeech else {
            Issue.record("Expected walkieSync transcribedSpeech")
            return
        }
        #expect(decodedSpeech.text == "ship wave 2")
        #expect(decodedSpeech.workspaceID == workspaceID)

        // 5. DroneEnvelope over E2EE WebSocket bridge
        let heartbeat = DroneEnvelope(kind: .heartbeat, body: .empty)
        try await clientBridge.sendDroneEnvelope(heartbeat) { try DroneProtocolCodec.encode($0) }
        let rxDrone = try await hostBridge.receive()
        guard case .droneEnvelope(let droneData) = rxDrone else {
            Issue.record("Expected droneEnvelope payload")
            return
        }
        let decodedDrone = try FrameLinkBridgeCodec.decodeDroneEnvelope(droneData) {
            try DroneProtocolCodec.decode($0)
        }
        #expect(decodedDrone == heartbeat)

        await clientBridge.close()
        await hostBridge.close()
    }

    @Test("rejects oversized, bad-version, and unknown-channel bridge payloads before decode")
    func bridgeCodecRejectsMalformedFrames() {
        let oversized = Data(repeating: 0x01, count: FrameLinkBridgeCodec.maxWireBytes + 1)
        #expect(throws: FrameLinkBridgeError.payloadTooLarge(oversized.count)) {
            _ = try FrameLinkBridgeCodec.decode(oversized)
        }
        #expect(throws: FrameLinkBridgeError.invalidVersion(0x99)) {
            _ = try FrameLinkBridgeCodec.decode(Data([0x99, 0x01, 0x03]))
        }
        #expect(throws: FrameLinkBridgeError.unknownChannel(0x7F)) {
            _ = try FrameLinkBridgeCodec.decode(Data([0x01, 0x7F, 0x03]))
        }
        #expect(throws: FrameLinkBridgeError.emptyPayload) {
            _ = try FrameLinkBridgeCodec.decode(Data([0x01, 0x01]))
        }
    }

    @Test("orders WANRouteCandidate strictly: loopback > lan > tailnet > directPublic > tunnel > relay")
    func wanRoutePriorityOrdering() throws {
        let hostKey = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let issued = Date(timeIntervalSince1970: 1_760_000_000)

        let hint = try SignedReachabilityHint.sign(
            localKey: hostKey,
            pinnedPeerKey: clientKey.publicKey,
            tunnelURL: "https://pilot.tunnel.blau.app/ws",
            directEndpoints: [
                "203.0.113.44:9443",       // directPublic
                "100.88.12.4:9443",        // tailnet
                "192.168.1.40:9443",       // lan
                "[fd7a:115c:a1e0::2]:9443", // tailnet IPv6
                "127.0.0.1:9443",          // loopback
            ],
            relayRoomHint: "enam/room-7",
            issuedAt: issued,
            ttl: 600
        )

        let candidates = WANRouteResolver.resolve(
            hint: hint,
            observedPublicEndpoint: (ip: "198.51.100.12", port: 54_321),
            localEndpoints: [(host: "10.0.1.9", port: 9_443)],
            relayBaseURL: URL(string: "https://rendezvous.blau.app")
        )

        let kinds = candidates.map(\.kind)
        // Must contain all 6 tiers in strictly non-decreasing priority order.
        #expect(kinds == kinds.sorted())
        #expect(kinds.first == .loopback)
        #expect(kinds.last == .relay)

        let distinctOrder = kinds.reduce(into: [WANRouteKind]()) { acc, kind in
            if acc.last != kind { acc.append(kind) }
        }
        #expect(distinctOrder == [.loopback, .lan, .tailnet, .directPublic, .tunnel, .relay])

        let tunnelCandidate = try #require(candidates.first { $0.kind == .tunnel })
        let expectedTunnelURL = try #require(URL(string: "wss://pilot.tunnel.blau.app/ws"))
        #expect(tunnelCandidate.target == .tunnelURL(expectedTunnelURL))
    }
}
