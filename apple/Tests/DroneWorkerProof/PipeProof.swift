import Darwin
import Foundation

extension DroneWorkerProof {
    /// A pipe over the encrypted connection: refused without the terminal
    /// permission, unchanged bytes both ways, and ended by a revocation.
    static func verifyPipes(service: DroneWorkerService, port: UInt16, workerID: UUID) async throws {
        let peer = try await connectController(service: service, port: port)
        defer { peer.transport.stop() }
        let connection = ProofTerminalConnection(
            controller: peer.transport, connectionID: peer.connectionID, controllerID: peer.controllerID, droneID: workerID,
            capabilities: DroneProtocol.supportedCapabilities
        )
        let client = DroneRemoteTerminalClient(droneID: workerID, controllerID: peer.controllerID, connection: connection)
        peer.observed.onEnvelope = { connection.yield($0) }
        let handler = Task { while let envelope = try? await connection.receive() { await client.handle(envelope) } }
        defer { handler.cancel() }

        try await verifyScopedEvents(service: service, client: client, owner: peer.controllerID)
        try await service.grantController(peer.controllerID, permissions: .jobs)
        do {
            _ = try await DronePipe.output(of: "echo denied", endpoint: { client })
            throw ProofError.failed("a pipe ran without the terminal permission")
        } catch DroneRemoteTerminalError.remote("unauthorized") {}

        try await service.grantController(peer.controllerID, permissions: .terminal)
        let footer = try await DronePipe.output(of: "cat; printf finished", input: Data("payload".utf8), timeout: .seconds(10), endpoint: { client })
        expect(footer == Data("payloadfinished".utf8), "negotiated EOF lost child output after stdin closed")
        let bytes = Data((0 ..< 5_000_000).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 7) })
        let started = ContinuousClock.now
        let echoed = try await DronePipe.output(of: "head -c \(bytes.count)", input: bytes, limit: bytes.count, endpoint: { client })
        expect(echoed == bytes, "a pipe changed bytes")
        print("pipe: 5 MB each way in \(ContinuousClock.now - started)")

        // Streams share what may be on its way at once; none may hold up another.
        let copying = ContinuousClock.now
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0 ..< 5 {
                group.addTask {
                    let copies = Data((0 ..< 3).flatMap { _ in bytes })
                    return try await DronePipe.output(of: "head -c \(copies.count) | wc -c", input: copies, limit: 100, endpoint: { client })
                }
            }
            for try await count in group {
                expect(String(decoding: count, as: UTF8.self).contains("15000000"), "a parallel pipe lost bytes")
            }
        }
        print("pipe: 75 MB through 5 pipes in \(ContinuousClock.now - copying)")

        let pipe = try await DronePipe.open("echo $$; exec sleep 300", endpoint: { client })
        let line = try await pipe.read().map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard let program = pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw ProofError.failed("no pipe output") }
        expect(kill(program, 0) == 0, "the pipe's program is not running")
        await service.revokeControllerGrants(peer.controllerID, permissions: .terminal)
        for _ in 0 ..< 200 where kill(program, 0) == 0 { try await Task.sleep(for: .milliseconds(25)) }
        expect(kill(program, 0) != 0, "a revoked controller's program kept running")
    }
    private static func verifyScopedEvents(service: DroneWorkerService, client: DroneRemoteTerminalClient, owner: UUID) async throws {
        let bus = service.eventBus
        await bus.publish("controller.changed", target: "own", owner: owner, payload: .string("visible"))
        await bus.publish("controller.changed", target: "foreign", owner: UUID(), payload: .string("private"))
        let stream = try await client.events(topics: ["controller.changed"])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var observedOwn = false
                for try await event in stream {
                    guard event.target != "foreign" else { throw ProofError.failed("remote stream included another controller") }
                    if event.phase == .snapshot, event.target == "own" { observedOwn = true }
                    if event.phase == .ready {
                        guard observedOwn else { throw ProofError.failed("missing authenticated event snapshot") }
                        await bus.publish("controller.changed", target: "live", owner: owner, payload: .string("updated"))
                    }
                    if event.phase == .change, event.target == "live" { return }
                }
                throw ProofError.failed("event stream disconnected")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(8))
                throw ProofError.failed("authenticated event stream timed out")
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}

struct ProofController {
    let transport: DroneLANTransport
    let connectionID: DroneConnectionID
    let controllerID: UUID
    let peerID: DronePeerID
    let observed: ProofObserved

}
