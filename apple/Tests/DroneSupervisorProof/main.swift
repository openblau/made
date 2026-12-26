import Foundation

@main
enum DroneSupervisorProof {
    @MainActor
    static func main() async throws {
        let transport = ControlledTransport()
        var forwarded = 0
        let supervisor = DroneWorkerSupervisor(
            record: DroneRecord(name: "Fixture", endpoints: [.hostPort(host: "fixture.invalid", port: 7400)]),
            transport: transport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in },
            onEnvelope: { _, _ in forwarded += 1 }
        )
        supervisor.start()
        await wait { transport.connections.count == 1 }
        let retired = transport.connections[0]
        await wait { retired.isReceiving }
        supervisor.retry()
        await wait { transport.connections.count == 2 }
        let replacement = transport.connections[1]
        await wait { replacement.isReceiving }
        expect((supervisor.connection as? ControlledConnection) === replacement, "replacement was not installed")

        // Deliberately emulate a transport that completes receive after cancellation.
        retired.deliver(DroneEnvelope(kind: .heartbeat))
        await settle()
        expect(forwarded == 0, "retired generation forwarded an envelope")
        expect((supervisor.connection as? ControlledConnection) === replacement, "retired cleanup cleared replacement")
        expect(replacement.closeCount == 0, "retired cleanup closed replacement")
        replacement.deliver(DroneEnvelope(kind: .heartbeat))
        await wait { forwarded == 1 }
        await wait { replacement.isReceiving }

        replacement.deliver(DroneEnvelope(kind: .error, requestID: UUID(),
                                           body: .error(DroneErrorBody(code: "outputGap", retryable: false))))
        await wait { forwarded == 2 }
        await wait { replacement.isReceiving }
        expect(supervisor.state.isConnected, "request-scoped error disconnected the Drone")

        // Repeated flaps must leave exactly the newest generation usable.
        for _ in 0..<4 {
            let previous = transport.connections.last!
            supervisor.retry()
            let count = transport.connections.count
            await wait { transport.connections.count > count }
            let current = transport.connections.last!
            await wait { current.isReceiving }
            previous.fail()
            await settle()
            expect((supervisor.connection as? ControlledConnection) === current, "flapping cleared current connection")
            expect(current.closeCount == 0, "flapping closed current connection")
        }
        let last = transport.connections.last!
        supervisor.stop()
        last.fail()
        await settle()
        expect(supervisor.connection == nil, "stop retained a connection")
        expect(last.closeCount > 0, "stop did not close connection")
        expect(forwarded == 2, "unexpected envelope delivery")
        try await proveHappyEyeballsAndMakeBeforeBreak()
        try await proveOffMainActorDirectEnvelopeRouting()
        try await proveWakeRecoveryBackoffCircuitBreakersAndLogHygiene()
        print("Drone supervisor proof passed: late receive, stale cleanup, replacement liveness, repeated flapping, stop, happy-eyeballs racing, make-before-break promotion, off-@MainActor FIFO data plane, wake/viability <2s probe, stepped backoff, circuit breakers, RTT, and heartbeat log hygiene.")
    }

    @MainActor
    static func proveWakeRecoveryBackoffCircuitBreakersAndLogHygiene() async throws {
        // 1. Stepped quiet-host backoff 1s -> 2s -> 4s -> 8s -> 30s -> 120s.
        for (attempt, expectedSeconds) in [1.0, 2.0, 4.0, 8.0, 30.0, 120.0, 120.0].enumerated() {
            expect(
                DroneWorkerSupervisor.reconnectDelay(attempt: attempt, unitJitter: 1.0) == .seconds(expectedSeconds),
                "unexpected stepped backoff for attempt \(attempt)"
            )
        }

        // 2. Wake interrupts long quiet-host backoff immediately with reconnectAttempt = 0,
        // active probeLiveness keeps healthy socket up and forces <2s reconnect on dead/non-viable socket,
        // and steady-state heartbeats update lastMachineHeartbeatAt in place without log spam.
        let transport = WakeProofTransport()
        transport.failError = .connectionFailed
        var record = DroneRecord(name: "WakeTS", endpoints: [.hostPort(host: "100.64.0.44", port: 9_443)])
        record.verifiedIdentityFingerprint = "fixture"
        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                wakeProbeTimeout: .milliseconds(100),
                reconnectCoalesceWindow: .zero
            ),
            onUpdate: { _ in }
        )
        supervisor.start()
        defer { supervisor.stop() }
        await wait {
            if case .offline(_, let attempt) = supervisor.state, (attempt ?? 0) >= 1 { return true }
            return false
        }

        transport.failError = nil
        let wakeStart = ContinuousClock.now
        supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        await wait { supervisor.state.isConnected }
        expect(ContinuousClock.now - wakeStart < .seconds(1), "wake did not interrupt backoff promptly")
        expect(supervisor.currentReconnectAttempt == 0, "wake did not reset reconnectAttempt")

        let firstConn = transport.connections.last!
        let firstGen = supervisor.currentGeneration
        // Surface measured RTT onto DroneDiagnostics & supervisor.
        firstConn.fireRTT(DroneRTTSample(lastRTTMs: 14.2, smoothedRTTMs: 12.8, minRTTMs: 9.5, sampleCount: 3))
        await wait { supervisor.measuredRTTMs != nil }
        expect(supervisor.diagnostics.keepaliveRTTMs == 14.2, "keepaliveRTTMs not surfaced")
        expect(supervisor.diagnostics.smoothedRTTMs == 12.8, "smoothedRTTMs not surfaced")

        // Heartbeat log hygiene: 25 steady-state machine heartbeats never append "heartbeat: ...".
        let baselineEntries = supervisor.diagnostics.entries.count
        for _ in 0 ..< 25 {
            await wait { firstConn.isReceiving }
            firstConn.deliver(DroneEnvelope(kind: .heartbeat, body: .heartbeat(DroneHeartbeatBody(status: .idle))))
        }
        await wait { supervisor.diagnostics.lastMachineHeartbeatAt != nil }
        await settle()
        expect(supervisor.diagnostics.entries.count == baselineEntries, "steady-state heartbeats appended diagnostic spam")
        expect(!supervisor.diagnostics.entries.contains(where: { $0.event.hasPrefix("heartbeat:") }), "found heartbeat: spam entry")

        // Active wake probe on dead socket forces <2s reconnect.
        firstConn.probeAlive = false
        let probeStart = ContinuousClock.now
        supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        await wait { supervisor.currentGeneration > firstGen && supervisor.state.isConnected }
        expect(ContinuousClock.now - probeStart < .seconds(2), "dead wake probe exceeded 2s budget")

        // Non-retryable auth failure trips circuit breaker and suppresses wake/path-change retry storms.
        let authTransport = WakeProofTransport()
        authTransport.failError = .revoked
        let authSupervisor = DroneWorkerSupervisor(
            record: record,
            transport: authTransport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in }
        )
        authSupervisor.start()
        defer { authSupervisor.stop() }
        await wait { authSupervisor.isAuthCircuitBreakerOpen }
        let attemptsBeforeWake = authTransport.connectCount
        authSupervisor.handleNetworkOrWakeChange(reason: .systemWake)
        authSupervisor.handleNetworkOrWakeChange(reason: .networkPathChanged)
        await settle()
        expect(authTransport.connectCount == attemptsBeforeWake, "circuit breaker allowed wake/path retry storm")
        expect(authSupervisor.suppressedAuthRetryCount >= 2, "circuit breaker did not record suppressed triggers")
    }

    @MainActor
    static func proveHappyEyeballsAndMakeBeforeBreak() async throws {
        let lan = DroneEndpoint.bonjour(name: "proof-lan", type: "_blau-drone._tcp", domain: "local.")
        let wan = DroneEndpoint.hostPort(host: "100.64.0.77", port: 9_443)
        var pinned = DroneRecord(name: "MultiPath", endpoints: [wan, lan])
        pinned.verifiedIdentityFingerprint = "fixture"

        // 1. Pinned multi-endpoint Happy-Eyeballs: LAN hangs -> WAN launches after head-start, wins, LAN cancels.
        let raceTransport = RacingControlledTransport()
        raceTransport.hangEndpoints.insert(lan)
        let racingSupervisor = DroneWorkerSupervisor(
            record: pinned,
            transport: raceTransport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                happyEyeballsHeadStart: .milliseconds(60),
                upgradeProbeCooldown: .zero
            ),
            onUpdate: { _ in }
        )
        racingSupervisor.start()
        defer { racingSupervisor.stop() }
        await wait { racingSupervisor.state.isConnected }
        expect(racingSupervisor.diagnostics.lastEndpoint == wan, "WAN did not win when LAN stalled")
        expect(raceTransport.startedEndpoints == [lan, wan], "LAN did not get head-start ahead of WAN")
        await wait { raceTransport.cancelledEndpoints.contains(lan) }

        // 2. Make-before-break LAN promotion: active WAN generation stays alive until LAN authenticates.
        let wanConn = raceTransport.connections.last!
        let wanGen = racingSupervisor.currentGeneration
        raceTransport.hangEndpoints.remove(lan)
        raceTransport.pauseEndpoint = lan
        racingSupervisor.notifyLANEndpointDiscovered(lan)
        await wait { raceTransport.hasPausedProbe }
        expect(racingSupervisor.state.isConnected, "make-before-break dropped active connection while probing")
        expect(racingSupervisor.currentGeneration == wanGen, "generation changed before replacement authenticated")
        expect(wanConn.closeCount == 0, "WAN connection closed before LAN replacement authenticated")
        raceTransport.releasePausedProbe()
        await wait { racingSupervisor.diagnostics.lastEndpoint == lan }
        expect(racingSupervisor.state.isConnected, "supervisor not connected after promotion")
        expect(racingSupervisor.currentGeneration > wanGen, "generation did not advance on promotion")
        await wait { wanConn.closeCount > 0 }

        // 3. Interactive requestPairing == true stays strictly sequential (never races).
        let seqTransport = RacingControlledTransport()
        seqTransport.failFirstEndpoint = lan
        let seqSupervisor = DroneWorkerSupervisor(
            record: pinned,
            transport: seqTransport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                happyEyeballsHeadStart: .milliseconds(10)
            ),
            onUpdate: { _ in }
        )
        seqSupervisor.retry(requestPairing: true)
        defer { seqSupervisor.stop() }
        await wait { seqSupervisor.state.isConnected }
        expect(seqTransport.maxConcurrent == 1, "interactive pairing raced concurrently")
    }

    @MainActor
    static func proveOffMainActorDirectEnvelopeRouting() async throws {
        let transport = ControlledTransport()
        var mainActorKinds: [DroneMessageKind] = []
        let supervisor = DroneWorkerSupervisor(
            record: DroneRecord(name: "HotPath", endpoints: [.hostPort(host: "hotpath.invalid", port: 7400)]),
            transport: transport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in },
            onEnvelope: { _, envelope in mainActorKinds.append(envelope.kind) }
        )
        let recorder = DirectEnvelopeOrderRecorder()
        supervisor.start()
        defer { supervisor.stop() }
        await wait { transport.connections.count == 1 && supervisor.state.isConnected }
        supervisor.setDirectEnvelopeConsumer(forGeneration: supervisor.currentGeneration) { envelope in
            recorder.record(envelope)
        }
        let connection = transport.connections[0]
        await wait { connection.isReceiving }

        let sessionID = DroneSessionID()
        let count = 200
        for seq in 0..<count {
            await wait { connection.isReceiving }
            connection.deliver(DroneEnvelope(
                kind: .output,
                sessionID: sessionID,
                body: .output(DroneOutputBody(
                    sequence: UInt64(seq),
                    offset: UInt64(seq),
                    data: Data([0x41]),
                    isFinal: false
                ))
            ))
        }
        await wait { recorder.sequences.count == count }
        expect(recorder.sequences == Array(0..<UInt64(count)), "hot-path .output reordered across FIFO lane")
        expect(recorder.mainThreadCount == 0, "hot-path .output bounced through @MainActor")
        expect(mainActorKinds.isEmpty, "hot-path .output reached @MainActor onEnvelope")

        // Control-plane .heartbeat still hops to @MainActor onEnvelope.
        await wait { connection.isReceiving }
        connection.deliver(DroneEnvelope(kind: .heartbeat))
        await wait { mainActorKinds == [.heartbeat] }
        expect(recorder.sequences.count == count, ".heartbeat unexpectedly routed to hot-path direct consumer")
    }

    @MainActor
    static func wait(_ predicate: () -> Bool) async {
        for _ in 0..<2_000 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        fatalError("Timed out waiting for fixture")
    }

    static func settle() async {
        try? await Task.sleep(for: .milliseconds(30))
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }
}

@MainActor
private final class ControlledTransport: DroneTransportFactory {
    var connections: [ControlledConnection] = []

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        let connection = ControlledConnection()
        connections.append(connection)
        return connection
    }

    func revoke(droneID: UUID) async throws {}
}

private final class ControlledConnection: DroneConnection, @unchecked Sendable {
    let peer = DroneAuthenticatedPeer(
        identityFingerprint: "fixture",
        hardware: .unknown,
        hello: DroneHello(selectedVersion: 1)
    )
    private let lock = NSLock()
    private var receiver: CheckedContinuation<DroneEnvelope, any Error>?
    private var closes = 0
    var isReceiving: Bool { lock.withLock { receiver != nil } }
    var closeCount: Int { lock.withLock { closes } }

    func send(_ envelope: DroneEnvelope) async throws {}

    func receive() async throws -> DroneEnvelope {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { receiver = continuation }
        }
    }

    func close() { lock.withLock { closes += 1 } }

    func deliver(_ envelope: DroneEnvelope) {
        takeReceiver()?.resume(returning: envelope)
    }

    func fail() { takeReceiver()?.resume(throwing: DroneTransportError.disconnected) }

    private func takeReceiver() -> CheckedContinuation<DroneEnvelope, any Error>? {
        lock.withLock {
            defer { receiver = nil }
            return receiver
        }
    }
}

@MainActor
private final class RacingControlledTransport: DroneTransportFactory {
    var hangEndpoints: Set<DroneEndpoint> = []
    var failFirstEndpoint: DroneEndpoint?
    var pauseEndpoint: DroneEndpoint?
    private(set) var startedEndpoints: [DroneEndpoint] = []
    private(set) var cancelledEndpoints: [DroneEndpoint] = []
    private(set) var connections: [ControlledConnection] = []
    private(set) var maxConcurrent = 0
    private var inFlight = 0
    private var pausedContinuation: CheckedContinuation<any DroneConnection, any Error>?
    var hasPausedProbe: Bool { pausedContinuation != nil }

    func releasePausedProbe() {
        guard let continuation = pausedContinuation else { return }
        pausedContinuation = nil
        let conn = ControlledConnection()
        connections.append(conn)
        continuation.resume(returning: conn)
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        startedEndpoints.append(request.endpoint)
        inFlight += 1
        maxConcurrent = max(maxConcurrent, inFlight)
        defer { inFlight -= 1 }

        if failFirstEndpoint == request.endpoint {
            try await Task.sleep(for: .milliseconds(30))
            throw DroneTransportError.disconnected
        }
        if hangEndpoints.contains(request.endpoint) {
            do {
                try await Task.sleep(for: .seconds(60))
                throw DroneTransportError.timedOut
            } catch is CancellationError {
                cancelledEndpoints.append(request.endpoint)
                throw CancellationError()
            }
        }
        if pauseEndpoint == request.endpoint {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    pausedContinuation = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if let cont = self?.pausedContinuation {
                        self?.pausedContinuation = nil
                        cont.resume(throwing: CancellationError())
                    }
                }
            }
        }
        let conn = ControlledConnection()
        connections.append(conn)
        return conn
    }

    func revoke(droneID: UUID) async throws {}
}

private final class DirectEnvelopeOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedSequences: [UInt64] = []
    private var mainThreadHits = 0

    var sequences: [UInt64] { lock.withLock { recordedSequences } }
    var mainThreadCount: Int { lock.withLock { mainThreadHits } }

    func record(_ envelope: DroneEnvelope) {
        let onMainThread = Thread.isMainThread
        lock.withLock {
            if onMainThread { mainThreadHits += 1 }
            if case .output(let body) = envelope.body {
                recordedSequences.append(body.sequence)
            }
        }
    }
}

@MainActor
private final class WakeProofTransport: DroneTransportFactory {
    var failError: DroneTransportError?
    private(set) var connectCount = 0
    private(set) var connections: [WakeProofConnection] = []

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        connectCount += 1
        if let failError { throw failError }
        let conn = WakeProofConnection()
        connections.append(conn)
        return conn
    }

    func revoke(droneID: UUID) async throws {}
}

private final class WakeProofConnection: DroneConnection, @unchecked Sendable {
    let peer = DroneAuthenticatedPeer(
        identityFingerprint: "fixture",
        hardware: .unknown,
        hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, selectedVersion: 1)
    )
    private let lock = NSLock()
    private var receiver: CheckedContinuation<DroneEnvelope, any Error>?
    private var rttHandler: (@Sendable (DroneRTTSample) -> Void)?
    private var aliveFlag = true
    private var closed = false

    var isReceiving: Bool { lock.withLock { receiver != nil } }
    var probeAlive: Bool {
        get { lock.withLock { aliveFlag } }
        set { lock.withLock { aliveFlag = newValue } }
    }

    func setOnRTTUpdate(_ handler: (@Sendable (DroneRTTSample) -> Void)?) {
        lock.withLock { rttHandler = handler }
    }

    func fireRTT(_ sample: DroneRTTSample) {
        let handler = lock.withLock { rttHandler }
        handler?(sample)
    }

    func probeLiveness(timeout: Duration) async -> Bool {
        if !probeAlive {
            try? await Task.sleep(for: min(timeout, .milliseconds(30)))
            return false
        }
        return true
    }

    func send(_ envelope: DroneEnvelope) async throws {}

    func receive() async throws -> DroneEnvelope {
        try await withCheckedThrowingContinuation { continuation in
            let isClosed = lock.withLock { () -> Bool in
                if closed { return true }
                receiver = continuation
                return false
            }
            if isClosed {
                continuation.resume(throwing: DroneTransportError.disconnected)
            }
        }
    }

    func deliver(_ envelope: DroneEnvelope) {
        let pending = lock.withLock { () -> CheckedContinuation<DroneEnvelope, any Error>? in
            defer { receiver = nil }
            return receiver
        }
        pending?.resume(returning: envelope)
    }

    func close() {
        let pending = lock.withLock { () -> CheckedContinuation<DroneEnvelope, any Error>? in
            closed = true
            defer { receiver = nil }
            return receiver
        }
        pending?.resume(throwing: DroneTransportError.disconnected)
    }
}
