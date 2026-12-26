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
        print("Drone supervisor proof passed: late receive, stale cleanup, replacement liveness, repeated flapping, stop, happy-eyeballs racing, make-before-break promotion.")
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
