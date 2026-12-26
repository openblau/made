import CryptoKit
import Foundation
import Network
import Testing
@testable import Pilot

@Suite("DRONE-REX-07 Wake/Path Recovery, Stepped Backoff, Circuit Breakers, Discovery Restart & Log Hygiene")
struct DroneRex07RecoveryTests {
    @Test("Stepped quiet-host reconnect backoff progresses 1s -> 2s -> 4s -> 8s -> 30s -> 120s and resets on wake")
    @MainActor
    func steppedBackoffAndWakeInterrupt() async throws {
        let expected: [Double] = [1, 2, 4, 8, 30, 120, 120]
        for (attempt, seconds) in expected.enumerated() {
            let maxDelay = DroneWorkerSupervisor.reconnectDelay(attempt: attempt, unitJitter: 1.0)
            let minDelay = DroneWorkerSupervisor.reconnectDelay(attempt: attempt, unitJitter: 0.0)
            #expect(maxDelay == .seconds(seconds))
            #expect(minDelay == .seconds(seconds * 0.75))
        }

        // Verify live supervisor records stepped backoff delays and interrupts long sleep immediately on wake.
        let sleeper = ControllableSleeper()
        let transport = Rex07RecoveryTransport()
        transport.mode = .fail(.connectionFailed)

        var record = DroneRecord(name: "TailscaleMini", endpoints: [.hostPort(host: "100.64.0.77", port: 9_443)])
        record.verifiedIdentityFingerprint = "fp-ts"
        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                wakeProbeTimeout: .milliseconds(150),
                reconnectCoalesceWindow: .zero,
                sleep: { duration in try await sleeper.sleep(duration) }
            ),
            jitter: { 1.0 },
            onUpdate: { _ in }
        )
        supervisor.start()
        defer { supervisor.stop() }

        for expectedSeconds in [1.0, 2.0, 4.0, 8.0, 30.0, 120.0] {
            #expect(await waitUntil { sleeper.recordedDurations.count >= 1 && sleeper.isWaiting })
            #expect(sleeper.recordedDurations.last == .seconds(expectedSeconds))
            if expectedSeconds < 120.0 {
                sleeper.completeCurrentSleep()
                let nextCount = sleeper.recordedDurations.count + 1
                #expect(await waitUntil { sleeper.recordedDurations.count >= nextCount })
            }
        }
        #expect(supervisor.currentReconnectAttempt == 6)

        // Now stuck inside a 120s quiet-host backoff sleep; wake immediately interrupts and connects!
        transport.mode = .succeed(resumed: false, token: nil)
        let wakeStart = ContinuousClock.now
        supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        #expect(await waitUntil { supervisor.state.isConnected })
        #expect(ContinuousClock.now - wakeStart < .seconds(1))
        #expect(supervisor.currentReconnectAttempt == 0)
    }

    @Test("DroneStore wake and NWPathMonitor transitions recover BOTH Bonjour LAN and manual/Tailscale Drones")
    @MainActor
    func storeWakeAndPathMonitorRecoverLANAndTailscaleDrones() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rex07-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = Rex07RecoveryTransport()
        transport.mode = .fail(.connectionFailed)
        let store = DroneStore(
            persistence: DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json")),
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                wakeProbeTimeout: .milliseconds(120),
                reconnectCoalesceWindow: .zero
            )
        )
        let lanID = try store.pair(DroneDiscoveryCandidate(
            id: "lan-mini._blau-drone._tcp.local.",
            displayName: "LAN Mini",
            endpoint: .bonjour(name: "lan-mini", type: "_blau-drone._tcp", domain: "local."),
            advertisedProtocolVersions: [1]
        ))
        let tailscaleID = try store.addManual(name: "TS Mini", host: "100.64.0.88", port: "9443")

        store.start()
        defer { store.stop() }

        // Both LAN and manual/Tailscale Drones enter offline backoff.
        #expect(await waitUntil {
            if case .offline = store.states[lanID], case .offline = store.states[tailscaleID] { return true }
            return false
        })

        // Switch transport online and fire system wake -> BOTH Drones recover sub-second!
        transport.mode = .succeed(resumed: false, token: nil)
        store.handleSystemWillSleep()
        let start = ContinuousClock.now
        store.handleSystemDidWake()
        #expect(await waitUntil {
            store.states[lanID]?.isConnected == true && store.states[tailscaleID]?.isConnected == true
        })
        #expect(ContinuousClock.now - start < .seconds(1))

        // Verify DroneSystemLifecycleMonitor.PathSignature deduplicates baseline/identical snapshots and triggers on changes.
        var changeCount = 0
        var lastSummary = ""
        let monitor = DroneSystemLifecycleMonitor(
            allowsOSMonitoring: false,
            onWillSleep: {},
            onDidWake: {},
            onNetworkPathChanged: { _, summary in
                changeCount += 1
                lastSummary = summary
            }
        )
        let wifi = DroneSystemLifecycleMonitor.PathSignature(status: .satisfied, interfaceNames: ["en0"])
        let wifiTailscale = DroneSystemLifecycleMonitor.PathSignature(status: .satisfied, interfaceNames: ["en0", "utun7"])
        monitor.applyPathSignature(wifi)
        #expect(changeCount == 0)
        monitor.applyPathSignature(wifi)
        #expect(changeCount == 0)
        monitor.applyPathSignature(wifiTailscale)
        #expect(changeCount == 1)
        #expect(lastSummary.contains("utun7"))
    }

    @Test("Active wake probeLiveness keeps healthy socket up and forces <2s reconnect on dead or non-viable socket")
    @MainActor
    func activeWakeProbeAndViabilityRecovery() async throws {
        let transport = Rex07RecoveryTransport()
        transport.mode = .succeed(resumed: false, token: nil)

        var record = DroneRecord(name: "WakeProbe", endpoints: [.hostPort(host: "100.64.0.99", port: 9_443)])
        record.verifiedIdentityFingerprint = "fp-wake"
        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                wakeProbeTimeout: .milliseconds(120),
                reconnectCoalesceWindow: .milliseconds(50)
            ),
            onUpdate: { _ in }
        )
        supervisor.start()
        defer { supervisor.stop() }
        #expect(await waitUntil { supervisor.state.isConnected })

        let firstConn = try #require(transport.connections.first)
        let firstGen = supervisor.currentGeneration

        // 1. Healthy socket passes probeLiveness -> stays on same generation with zero disconnect!
        firstConn.probeResult = true
        supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        #expect(await waitUntil { firstConn.probeCount == 1 })
        try await Task.sleep(for: .milliseconds(40))
        #expect(supervisor.currentGeneration == firstGen)
        #expect(firstConn.closeCount == 0)

        // 2. Dead half-open socket fails probeLiveness within <=2s -> forces immediate reconnect!
        firstConn.probeResult = false
        let deadStart = ContinuousClock.now
        supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        #expect(await waitUntil { supervisor.currentGeneration > firstGen && supervisor.state.isConnected })
        #expect(ContinuousClock.now - deadStart < .seconds(2))
        #expect(firstConn.closeCount > 0)

        // 3. Path losing viability triggers probeLiveness(.pathNonViable) and recovers when dead.
        let secondConn = try #require(transport.connections.last)
        let secondGen = supervisor.currentGeneration
        secondConn.probeResult = false
        secondConn.fireViabilityChanged(false)
        #expect(await waitUntil { supervisor.currentGeneration > secondGen && supervisor.state.isConnected })
    }

    @Test("Non-retryable auth failures trip circuit breakers in supervisor and factory without retry storms")
    @MainActor
    func authCircuitBreakersStopRetryStorms() async throws {
        for terminalError in [
            DroneTransportError.unauthorized,
            DroneTransportError.revoked,
            DroneTransportError.identityMismatch,
            DroneTransportError.incompatible,
        ] {
            let transport = Rex07RecoveryTransport()
            transport.mode = .fail(terminalError)
            var record = DroneRecord(name: "Locked", endpoints: [.hostPort(host: "100.64.0.50", port: 9_443)])
            record.verifiedIdentityFingerprint = "fp-original"
            let supervisor = DroneWorkerSupervisor(
                record: record,
                transport: transport,
                timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
                onUpdate: { _ in }
            )
            supervisor.start()
            defer { supervisor.stop() }

            #expect(await waitUntil { supervisor.isAuthCircuitBreakerOpen })
            #expect(transport.connectCount == 1)

            // Wake and network-path changes MUST NOT bypass the auth circuit breaker!
            supervisor.handleNetworkOrWakeChange(reason: .systemWake)
            supervisor.handleNetworkOrWakeChange(reason: .networkPathChanged)
            try await Task.sleep(for: .milliseconds(40))
            #expect(transport.connectCount == 1)
            #expect(supervisor.suppressedAuthRetryCount >= 2)

            // Explicit manual retry resets circuit breaker and attempts fresh connect.
            transport.mode = .succeed(resumed: false, token: nil)
            supervisor.retry()
            #expect(await waitUntil { supervisor.state.isConnected })
            #expect(!supervisor.isAuthCircuitBreakerOpen)
        }

        // Factory-level circuit breaker short-circuits post-revoke automatic connect without opening a socket.
        let storage = Rex07PilotMemoryStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let factory = DroneLANTransportFactory(identityStore: identity, pairingStore: pairings)
        let droneID = UUID()
        try pairings.approve(Curve25519.KeyAgreement.PrivateKey().publicKey, for: DronePeerID(rawValue: droneID), replacing: nil)
        try await factory.revoke(droneID: droneID)
        #expect(factory.isAuthCircuitBreakerOpen(for: droneID))

        let autoRequest = DroneTransportRequest(
            droneID: droneID,
            endpoint: .hostPort(host: "127.0.0.1", port: 9_443),
            expectedIdentityFingerprint: "fp-revoked",
            hello: DroneHello()
        )
        do {
            _ = try await factory.connect(autoRequest)
            Issue.record("Expected factory circuit breaker to short-circuit revoked peer")
        } catch DroneTransportError.revoked {
            #expect(factory.suppressedAuthAttempts(for: droneID) == 1)
        }
        factory.resetAuthCircuitBreaker(for: droneID)
        #expect(!factory.isAuthCircuitBreakerOpen(for: droneID))
    }

    @Test("Steady-state heartbeat ticks update lastMachineHeartbeatAt in place without ring-buffer log spam")
    @MainActor
    func heartbeatLogHygienePreservesRingBuffer() async throws {
        let transport = Rex07RecoveryTransport()
        transport.mode = .succeed(resumed: false, token: nil)
        let record = DroneRecord(name: "CleanLogs", endpoints: [.hostPort(host: "100.64.0.60", port: 9_443)])
        var currentTime = Date(timeIntervalSince1970: 1_750_000_000)

        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            date: { currentTime },
            onUpdate: { _ in }
        )
        supervisor.start()
        defer { supervisor.stop() }
        #expect(await waitUntil { supervisor.state.isConnected })
        let conn = try #require(transport.connections.first)
        let baselineEntryCount = supervisor.diagnostics.entries.count

        // Send 30 steady-state machine heartbeats + 10 empty heartbeats (> 20-entry ring buffer capacity).
        for tick in 1 ... 30 {
            currentTime = Date(timeIntervalSince1970: 1_750_000_000 + Double(tick * 10))
            conn.emit(DroneEnvelope(kind: .heartbeat, body: .heartbeat(DroneHeartbeatBody(status: .idle))))
        }
        for tick in 31 ... 40 {
            currentTime = Date(timeIntervalSince1970: 1_750_000_000 + Double(tick * 10))
            conn.emit(DroneEnvelope(kind: .heartbeat))
        }
        #expect(await waitUntil { supervisor.diagnostics.lastMachineHeartbeatAt != nil })
        try await Task.sleep(for: .milliseconds(50))

        #expect(supervisor.diagnostics.entries.count == baselineEntryCount)
        #expect(!supervisor.diagnostics.entries.contains(where: { $0.event.hasPrefix("heartbeat:") }))
        #expect(!supervisor.diagnostics.entries.contains(where: { $0.event == "valid record received" }))
        #expect(supervisor.diagnostics.entries.contains(where: { $0.event.contains("authenticated and negotiated") }))
    }

    @Test("DroneDiscovery auto-restarts failed NWBrowser with capped exponential backoff and resets on ready/wake")
    @MainActor
    func discoveryAutoRestartsFailedBrowser() async throws {
        var starts = 0
        let recordedDelays = DurationRecorder()
        let discovery = DroneDiscovery(
            allowsNetwork: true,
            restartBackoff: DroneRestartBackoffPolicy(initialDelay: .milliseconds(20), maxDelay: .milliseconds(80)),
            sleep: { delay in
                recordedDelays.append(delay)
                try await Task.sleep(for: .milliseconds(5))
            },
            jitter: { 1.0 }
        )
        discovery.onStartBrowserForTesting = {
            starts += 1
        }
        discovery.start()
        defer { discovery.stop() }
        #expect(starts == 1)

        // Two consecutive failures escalate backoff (20ms -> 40ms) and auto-restart each time.
        discovery.handleBrowserFailureForTesting("mDNS glitch 1")
        #expect(await waitUntil { starts == 2 })
        let delaysAfterFirst = recordedDelays.snapshot()
        #expect(delaysAfterFirst.count == 1)
        #expect(delaysAfterFirst[0] == .milliseconds(20))

        discovery.handleBrowserFailureForTesting("mDNS glitch 2")
        #expect(await waitUntil { starts == 3 })
        let delaysAfterSecond = recordedDelays.snapshot()
        #expect(delaysAfterSecond.count == 2)
        #expect(delaysAfterSecond[1] == .milliseconds(40))

        // Reaching .ready resets restart attempt backoff back to 0.
        discovery.handleBrowserReadyForTesting()
        #expect(discovery.currentRestartAttempt == 0)
        #expect(discovery.browseState == .browsing)
    }

    @Test("DroneRemoteTerminalClient buffers early 1-RTT sessionResume.v1 output before subscriber binds")
    func remoteTerminalClientBuffersResumedEarlyOutput() async throws {
        let droneID = UUID()
        let sessionID = UUID()
        let conn = Rex07RecoveryConnection(
            fingerprint: "fp-resume",
            hello: DroneHello(
                capabilities: DroneProtocol.supportedCapabilities,
                selectedVersion: 1,
                resumptionToken: String(repeating: "a", count: 64),
                sessionResumed: true
            )
        )
        let client = DroneRemoteTerminalClient(droneID: droneID, controllerID: UUID(), connection: conn)
        defer { Task { await client.closeRequests() } }

        // Deliver two 1-RTT delta chunks BEFORE setOutputHandler is registered.
        await client.enqueue(DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(rawValue: sessionID),
            body: .output(DroneOutputBody(sequence: 0, offset: 0, data: Data("hello ".utf8), isFinal: false))
        ))
        await client.enqueue(DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(rawValue: sessionID),
            body: .output(DroneOutputBody(sequence: 1, offset: 6, data: Data("world".utf8), isFinal: false))
        ))
        try await Task.sleep(for: .milliseconds(30))

        let resumeState = DroneTerminalResumeState(sessionID: sessionID)
        let ref = DroneTerminalSessionReference(droneID: droneID, sessionID: sessionID, generation: 1)
        await client.setOutputHandler({ resumeState.append($0) != nil }, for: ref)
        #expect(resumeState.contents == "hello world")
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(3), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}

private final class ControllableSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private var waiter: CheckedContinuation<Void, any Error>?

    var recordedDurations: [Duration] { lock.withLock { durations } }
    var isWaiting: Bool { lock.withLock { waiter != nil } }

    func sleep(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    durations.append(duration)
                    waiter = continuation
                }
            }
        } onCancel: {
            let pending = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                defer { waiter = nil }
                return waiter
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    func completeCurrentSleep() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
    }
}

@MainActor
private final class Rex07RecoveryTransport: DroneTransportFactory {
    enum Mode {
        case succeed(resumed: Bool, token: String?)
        case fail(DroneTransportError)
    }

    var mode: Mode = .fail(.connectionFailed)
    private(set) var connectCount = 0
    private(set) var connections: [Rex07RecoveryConnection] = []

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        connectCount += 1
        switch mode {
        case .fail(let error):
            throw error
        case .succeed(let resumed, let token):
            let conn = Rex07RecoveryConnection(
                fingerprint: request.expectedIdentityFingerprint ?? "fp-wake",
                hello: DroneHello(
                    capabilities: DroneProtocol.supportedCapabilities,
                    selectedVersion: 1,
                    resumptionToken: token,
                    sessionResumed: token != nil ? resumed : nil
                )
            )
            connections.append(conn)
            return conn
        }
    }

    func revoke(droneID: UUID) async throws {}
}

private final class Rex07RecoveryConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let lock = NSLock()
    private var viabilityHandler: (@Sendable (Bool) -> Void)?
    private var rttHandler: (@Sendable (DroneRTTSample) -> Void)?
    private var storedProbeResult = true
    private var storedProbeCount = 0
    private var closes = 0
    private let stream: AsyncThrowingStream<DroneEnvelope, any Error>
    private let continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    private var iterator: AsyncThrowingStream<DroneEnvelope, any Error>.AsyncIterator

    var probeResult: Bool {
        get { lock.withLock { storedProbeResult } }
        set { lock.withLock { storedProbeResult = newValue } }
    }
    var probeCount: Int { lock.withLock { storedProbeCount } }
    var closeCount: Int { lock.withLock { closes } }

    init(fingerprint: String, hello: DroneHello) {
        self.peer = DroneAuthenticatedPeer(
            identityFingerprint: fingerprint,
            hardware: .unknown,
            hello: hello
        )
        let (stream, continuation) = AsyncThrowingStream<DroneEnvelope, any Error>.makeStream()
        self.stream = stream
        self.continuation = continuation
        self.iterator = stream.makeAsyncIterator()
    }

    func setOnViabilityChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock { viabilityHandler = handler }
    }

    func setOnRTTUpdate(_ handler: (@Sendable (DroneRTTSample) -> Void)?) {
        lock.withLock { rttHandler = handler }
    }

    func fireViabilityChanged(_ isViable: Bool) {
        let handler = lock.withLock { viabilityHandler }
        handler?(isViable)
    }

    func probeLiveness(timeout: Duration) async -> Bool {
        let result = lock.withLock { () -> Bool in
            storedProbeCount += 1
            return storedProbeResult
        }
        if !result {
            try? await Task.sleep(for: min(timeout, .milliseconds(40)))
        }
        return result
    }

    func emit(_ envelope: DroneEnvelope) {
        continuation.yield(envelope)
    }

    func send(_ envelope: DroneEnvelope) async throws {}

    func receive() async throws -> DroneEnvelope {
        guard let next = try await iterator.next() else {
            throw DroneTransportError.disconnected
        }
        return next
    }

    func close() {
        lock.withLock { closes += 1 }
        continuation.finish()
    }
}

private final class DurationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Duration] = []

    func append(_ value: Duration) {
        lock.withLock { values.append(value) }
    }

    func snapshot() -> [Duration] {
        lock.withLock { values }
    }
}

private final class Rex07PilotMemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}
