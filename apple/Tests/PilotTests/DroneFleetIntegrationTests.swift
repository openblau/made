import Foundation
import os
import Testing
@testable import Pilot

private final class ScriptedDroneConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let incomingStream: AsyncThrowingStream<DroneEnvelope, any Error>
    private let incomingContinuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    private var incomingIterator: AsyncThrowingStream<DroneEnvelope, any Error>.AsyncIterator
    private let sentLock = OSAllocatedUnfairLock(initialState: [DroneEnvelope]())

    init(peer: DroneAuthenticatedPeer) {
        self.peer = peer
        var captured: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation!
        let stream = AsyncThrowingStream<DroneEnvelope, any Error> { continuation in
            captured = continuation
        }
        self.incomingStream = stream
        self.incomingContinuation = captured
        self.incomingIterator = stream.makeAsyncIterator()
    }

    func enqueue(_ envelope: DroneEnvelope) {
        incomingContinuation.yield(envelope)
    }

    func send(_ envelope: DroneEnvelope) async throws {
        sentLock.withLock { $0.append(envelope) }
    }

    func receive() async throws -> DroneEnvelope {
        guard let next = try await incomingIterator.next() else {
            throw DroneTransportError.disconnected
        }
        return next
    }

    func close() {
        incomingContinuation.finish()
    }
}

@MainActor
private final class SingleConnectionTransportFactory: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?
    private let connection: ScriptedDroneConnection

    init(connection: ScriptedDroneConnection) {
        self.connection = connection
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        connection
    }

    func revoke(droneID: UUID) async throws {}
}

@Suite("Pilot Drone Fleet Integration")
struct DroneFleetIntegrationTests {
    @Test("Transport keepalive heartbeats do not mask stale machine heartbeats in supervisor")
    @MainActor
    func emptyTransportHeartbeatDoesNotInvokeMachineHeartbeat() async throws {
        let droneID = UUID()
        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-heartbeat-test",
            hardware: .unknown,
            hello: DroneHello(
                supportedVersions: [DroneLimits.protocolVersion],
                capabilities: DroneProtocol.supportedCapabilities + ["agent.v1", "harness:claude-code"],
                selectedVersion: DroneLimits.protocolVersion
            )
        )
        let connection = ScriptedDroneConnection(peer: peer)
        let factory = SingleConnectionTransportFactory(connection: connection)
        let record = DroneRecord(id: droneID, name: "Mini", endpoints: [.hostPort(host: "100.64.0.20", port: 9443)])

        var receivedMachineHeartbeats: [DroneHeartbeatBody] = []
        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: factory,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in },
            onMachineHeartbeat: { _, body, _ in receivedMachineHeartbeats.append(body) }
        )
        supervisor.start()
        defer { supervisor.stop() }

        for _ in 0 ..< 50 where !supervisor.state.isConnected {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(supervisor.state.isConnected)

        // Empty keepalive heartbeat from DroneLANTransport should NOT fire onMachineHeartbeat.
        connection.enqueue(DroneEnvelope(kind: .heartbeat))
        try await Task.sleep(for: .milliseconds(40))
        #expect(receivedMachineHeartbeats.isEmpty)
        #expect(supervisor.lastMachineHeartbeatAt == nil)

        // Explicit machine-state heartbeat MUST fire onMachineHeartbeat and update state.
        let busyBody = DroneHeartbeatBody(status: .busy, activeJobId: "job-42")
        connection.enqueue(DroneEnvelope(kind: .heartbeat, body: .heartbeat(busyBody)))
        for _ in 0 ..< 50 where receivedMachineHeartbeats.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(receivedMachineHeartbeats == [busyBody])
        #expect(supervisor.machineStatus == .busy)
        #expect(supervisor.activeJobId == "job-42")
        #expect(supervisor.lastMachineHeartbeatAt != nil)
    }

    @Test("DroneStore populates scheduler agent grant and harnesses from negotiated DroneHello")
    @MainActor
    func storePopulatesSchedulerFromNegotiatedHelloCapabilities() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-fleet-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-capability-test",
            hardware: .unknown,
            hello: DroneHello(
                supportedVersions: [DroneLimits.protocolVersion],
                capabilities: DroneProtocol.supportedCapabilities + ["agent.v1", "harness:claude-code"],
                selectedVersion: DroneLimits.protocolVersion
            )
        )
        let connection = ScriptedDroneConnection(peer: peer)
        let factory = SingleConnectionTransportFactory(connection: connection)
        let persistence = DroneRegistryPersistence(url: tempDir.appendingPathComponent("drones.json"))
        let store = DroneStore(
            persistence: persistence,
            transport: factory,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            worktreeRegistry: DroneWorktreeRegistry(fileURL: tempDir.appendingPathComponent("worktrees.json")),
            tailscaleResolver: DroneTailscaleResolver(storageURL: tempDir.appendingPathComponent("tailscale.json"))
        )
        let droneID = try store.addManual(name: "Mini-1", host: "100.64.0.21", port: "9443")
        store.start()
        defer { store.stop() }

        for _ in 0 ..< 50 where store.states[droneID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.states[droneID]?.isConnected == true)

        let request = DroneFleetWorkRequest(
            workspaceId: "ws-agent",
            requiredHarness: "claude-code",
            requiresAgentGrant: true
        )
        let decision = try store.scheduleWork(request)
        guard case .assign(let assignedDroneID, _, _) = decision else {
            Issue.record("Expected scheduler to assign agent work from negotiated hello capabilities, got \(decision)")
            return
        }
        #expect(assignedDroneID == droneID)
    }

    @Test("Connected Drone preserves cached CPU and job telemetry across scheduler node updates")
    @MainActor
    func connectedDronePreservesTelemetryAcrossSchedulerUpserts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-telemetry-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-telemetry-cache",
            hardware: .unknown,
            hello: DroneHello(
                supportedVersions: [DroneLimits.protocolVersion],
                capabilities: DroneProtocol.supportedCapabilities,
                selectedVersion: DroneLimits.protocolVersion
            )
        )
        let connection = ScriptedDroneConnection(peer: peer)
        let factory = SingleConnectionTransportFactory(connection: connection)
        let persistence = DroneRegistryPersistence(url: tempDir.appendingPathComponent("drones.json"))
        let store = DroneStore(
            persistence: persistence,
            transport: factory,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            worktreeRegistry: DroneWorktreeRegistry(fileURL: tempDir.appendingPathComponent("worktrees.json")),
            tailscaleResolver: DroneTailscaleResolver(storageURL: tempDir.appendingPathComponent("tailscale.json"))
        )
        let droneID = try store.addManual(name: "Mini-Telemetry", host: "100.64.0.22", port: "9443")
        store.start()
        defer { store.stop() }

        for _ in 0 ..< 50 where store.states[droneID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.states[droneID]?.isConnected == true)

        let telemetry = DroneFleetTelemetry(
            cpuFraction: 0.42, memoryFraction: 0.5, availableMemoryBytes: 8_000_000_000,
            workspaceFreeBytes: 20_000_000_000, stateFreeBytes: 20_000_000_000, thermalState: 0,
            onACPower: true, activeJobs: 2, activeAgentJobs: 1, maxAgentSlots: 4,
            liveTerminals: 1, attachedTerminals: 0, activePipes: 0, recentOutput: false
        )
        connection.enqueue(DroneEnvelope(
            kind: .heartbeat,
            body: .heartbeat(DroneHeartbeatBody(status: .busy, activeJobId: "job-1", telemetry: telemetry))
        ))
        for _ in 0 ..< 50 where store.fleetCPUPercent(on: droneID) != 42 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.fleetCPUPercent(on: droneID) == 42)
        #expect(store.fleetRunningJobs(on: droneID) == 2)

        // Capability updates and resume both call upsertSchedulerNode; cached telemetry must survive.
        try store.updateDroneCapabilities(for: droneID, supportedHarnesses: ["claude-code"])
        store.resumeDrone(droneID)
        #expect(store.fleetCPUPercent(on: droneID) == 42)
        #expect(store.fleetRunningJobs(on: droneID) == 2)
    }

    @Test("A manually added Drone uses its pinned worker identity for tool leases")
    func manualFleetRecordAndWorkerIdentityAreIndependent() async throws {
        let recordID = UUID()
        let workerID = UUID()
        let controller = UUID()
        let profile = DroneWorkerProfile(physicalMemoryBytes: 8192, cpuCoreCount: 1, harnesses: [], acpAdapters: [],
                                         maxAgentSlots: 1, maxJobSlots: 4, identityID: workerID)
        let peer = DroneAuthenticatedPeer(identityFingerprint: "pinned-worker", hardware: .unknown,
                                          hello: DroneHello(capabilities: ["tools.v1"], selectedVersion: 1, workerProfile: profile))
        let remote = DroneRemoteTerminalClient(droneID: recordID, controllerID: controller, connection: ScriptedDroneConnection(peer: peer))
        let lease = DroneToolLease(id: UUID(), controllerID: controller, droneID: workerID, jobID: DroneJobID(),
                                   workspaceID: DroneWorkspaceIDs.default, expiresAt: Date().timeIntervalSince1970 + 60)
        let localID = await remote.droneID
        #expect(localID == recordID)
        _ = try DroneToolClient(transport: remote, lease: lease)
    }

    @Test("DroneRemoteTerminalClient keeps toolAttach replay stream open until toolCompletion")
    func remoteTerminalClientKeepsToolAttachedStreamOpen() async throws {
        let controllerID = UUID()
        let droneID = UUID()
        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-tool-attach",
            hardware: .unknown,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, selectedVersion: 1)
        )
        let connection = ScriptedDroneConnection(peer: peer)
        let client = DroneRemoteTerminalClient(droneID: droneID, controllerID: controllerID, connection: connection)
        let requestID = UUID()
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: controllerID,
            droneID: droneID,
            jobID: DroneJobID(),
            workspaceID: DroneWorkspaceIDs.default,
            expiresAt: Date().timeIntervalSince1970 + 300
        )
        let attachEnvelope = DroneEnvelope(
            kind: .toolAttach,
            requestID: requestID,
            lease: lease,
            idempotencyKey: "attach-1",
            body: .toolAttach(DroneToolAttachBody(
                originalRequestID: UUID(),
                nextSequence: 0,
                offsets: DroneToolStreamOffsets()
            ))
        )

        let stream = try await client.perform(attachEnvelope)
        await client.handle(DroneEnvelope(kind: .toolAttached, requestID: requestID, lease: lease, idempotencyKey: "attach-1"))
        await client.handle(DroneEnvelope(
            kind: .toolOutput,
            requestID: requestID,
            lease: lease,
            idempotencyKey: "attach-1",
            body: .toolOutput(DroneToolOutputBody(
                sequence: 0,
                offset: 0,
                stream: .standardOutput,
                data: Data("hello\n".utf8),
                truncated: false
            ))
        ))
        await client.handle(DroneEnvelope(
            kind: .toolCompletion,
            requestID: requestID,
            lease: lease,
            idempotencyKey: "attach-1",
            body: .toolCompletion(DroneToolCompletionBody(status: .succeeded, exitCode: 0, finalSequence: 1))
        ))

        var kinds: [DroneMessageKind] = []
        for try await envelope in stream {
            kinds.append(envelope.kind)
        }
        #expect(kinds == [.toolAttached, .toolOutput, .toolCompletion])
    }
}
