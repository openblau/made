import Foundation

extension DroneWorkerProof {
    /// Proves `DroneWorkerInboundDispatcher` preserves strict FIFO wire ordering,
    /// disconnects on bounded queue overflow, synchronously closes revoked lanes,
    /// and detaches streaming `.toolRun` jobs after ordered `.toolAccepted` so
    /// `.toolCancel` executes immediately on the same connection.
    static func verifyInboundDispatchAndDetachedToolCancel(
        controller: DroneLANTransport,
        connectionID: DroneConnectionID,
        controllerID: UUID,
        service: DroneWorkerService,
        observed: ProofObserved
    ) async throws {
        // 1. Strict FIFO wire ordering across 256 interleaved envelopes with async yields.
        let ordered = DispatchSequenceRecorder()
        let dispatcher = DroneWorkerInboundDispatcher(
            maxQueuedEventsPerConnection: 512,
            onOverflow: { _ in },
            handler: { event in
                if case .envelope(_, _, let env) = event,
                   case .output(let body) = env.body {
                    if body.sequence % 7 == 0 { await Task.yield() }
                    await ordered.append(body.sequence)
                }
            }
        )
        let syntheticConn = DroneConnectionID()
        let syntheticPeer = DronePeerID()
        dispatcher.enqueue(.connected(id: syntheticConn, peerID: syntheticPeer, hello: DroneHello(selectedVersion: 1)))
        for seq in 0..<256 {
            dispatcher.enqueue(.envelope(
                id: syntheticConn,
                peerID: syntheticPeer,
                envelope: DroneEnvelope(
                    kind: .output,
                    sessionID: DroneSessionID(),
                    body: .output(DroneOutputBody(
                        sequence: UInt64(seq),
                        offset: UInt64(seq),
                        data: Data([0x61]),
                        isFinal: false
                    ))
                )
            ))
        }
        for _ in 0..<400 {
            if await ordered.count == 256 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let recorded = await ordered.values
        expect(recorded == Array(0..<UInt64(256)), "inbound dispatcher reordered per-connection FIFO envelopes")
        dispatcher.closeAll()

        // 2. Bounded queue overflow fires onOverflow and closes the lane.
        let overflowGate = DispatchGate()
        let overflowed = DispatchOverflowBox()
        let bounded = DroneWorkerInboundDispatcher(
            maxQueuedEventsPerConnection: 2,
            onOverflow: { overflowed.record($0) },
            handler: { event in
                if case .connected = event { await overflowGate.wait() }
            }
        )
        let overflowConn = DroneConnectionID()
        bounded.enqueue(.connected(id: overflowConn, peerID: syntheticPeer, hello: DroneHello(selectedVersion: 1)))
        for seq in 0..<10 {
            bounded.enqueue(.envelope(
                id: overflowConn,
                peerID: syntheticPeer,
                envelope: DroneEnvelope(
                    kind: .input,
                    sessionID: DroneSessionID(),
                    body: .input(DroneInputBody(data: Data([UInt8(seq)])))
                )
            ))
        }
        expect(overflowed.ids == [overflowConn], "bounded overflow did not disconnect the offending connection")
        await overflowGate.open()
        bounded.closeAll()

        // 3. Synchronous close(connectionIDs:) blocks already-queued envelopes on revocation.
        let revokeGate = DispatchGate()
        let afterRevoke = DispatchSequenceRecorder()
        let revocable = DroneWorkerInboundDispatcher(
            maxQueuedEventsPerConnection: 16,
            onOverflow: { _ in },
            handler: { event in
                switch event {
                case .connected:
                    await revokeGate.wait()
                case .envelope(_, _, let env):
                    if case .output(let body) = env.body {
                        await afterRevoke.append(body.sequence)
                    }
                default:
                    break
                }
            }
        )
        let revokedConn = DroneConnectionID()
        revocable.enqueue(.connected(id: revokedConn, peerID: syntheticPeer, hello: DroneHello(selectedVersion: 1)))
        for seq in 0..<4 {
            revocable.enqueue(.envelope(
                id: revokedConn,
                peerID: syntheticPeer,
                envelope: DroneEnvelope(
                    kind: .output,
                    sessionID: DroneSessionID(),
                    body: .output(DroneOutputBody(
                        sequence: UInt64(seq),
                        offset: UInt64(seq),
                        data: Data([1]),
                        isFinal: false
                    ))
                )
            ))
        }
        revocable.close(connectionIDs: [revokedConn])
        await revokeGate.open()
        try await Task.sleep(for: .milliseconds(30))
        let postRevokeEmpty = await afterRevoke.isEmpty
        expect(postRevokeEmpty, "queued envelopes ran after synchronous revocation close")
        revocable.closeAll()

        // 4. End-to-end DroneWorkerService: long-running `.toolRun` detaches after ordered `.toolAccepted`
        // so `.toolCancel` on the SAME connection completes immediately without blocking behind `sleep 30`.
        let lease = try await service.issueToolLease(controllerID: controllerID, permissions: [.jobs])
        let runID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRun,
            requestID: runID,
            lease: lease,
            idempotencyKey: "worker-proof-detached-sleep-0001",
            body: .toolRun(DroneToolProcessRequest(executable: "sleep", arguments: ["30"]))
        ), on: connectionID)
        var accepted = false
        for _ in 0..<200 {
            if observed.responses(for: runID).contains(where: { $0.kind == .toolAccepted }) {
                accepted = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        expect(accepted, "long-running toolRun was not accepted")

        let cancelStarted = ContinuousClock.now
        let cancelID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolCancel,
            requestID: cancelID,
            lease: lease,
            idempotencyKey: "worker-proof-detached-cancel-0001",
            body: .toolCancel(DroneToolCancelBody(operationRequestID: runID))
        ), on: connectionID)
        var cancelled = false
        for _ in 0..<200 {
            if observed.responses(for: cancelID).contains(where: { $0.kind == .toolCancelled }) {
                cancelled = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        expect(cancelled, "toolCancel did not complete while sleep 30 was detached")
        expect(ContinuousClock.now - cancelStarted < .seconds(3), "toolCancel stalled behind long-running toolRun")
    }
}

private actor DispatchSequenceRecorder {
    private(set) var values: [UInt64] = []
    var count: Int { values.count }
    var isEmpty: Bool { values.isEmpty }
    func append(_ value: UInt64) { values.append(value) }
}

private actor DispatchGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class DispatchOverflowBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DroneConnectionID] = []
    var ids: [DroneConnectionID] { lock.withLock { stored } }
    func record(_ id: DroneConnectionID) { lock.withLock { stored.append(id) } }
}
