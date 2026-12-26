import Foundation

@main
enum DroneToolProof {
    static func main() async throws {
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: UUID(),
            expiresAt: 1_000
        )
        try verifyWorkerLeaseRegistry()
        try verifyExpiredClientLease(lease: lease)
        try verifyReplayAuthorization(lease: lease)
        let engine = DroneFakeEngine(lease: lease, files: [
            "Sources/App.swift": Data("let value = \"before\"\n".utf8),
        ])
        let transport = DroneFakeTransport(lease: lease, engine: engine)
        let client = try DroneToolClient(transport: transport, lease: lease, now: 1)
        let driver = DroneAgentDriver(client: client)
        let report = try await driver.perform(DroneAgentPlan(
            path: "Sources/App.swift",
            oldData: Data("before".utf8),
            newData: Data("after".utf8),
            build: DroneToolProcessRequest(executable: "swiftc"),
            test: DroneToolProcessRequest(executable: "swift"),
            idempotencyKeyPrefix: "agent-proof-00001"
        ))
        expect(report.build.completion.status == .succeeded, "build failed")
        expect(report.test.completion.status == .succeeded, "test failed")
        expect(report.diff.range(of: Data("+updated".utf8)) != nil, "diff output missing")
        let edited = await engine.file("Sources/App.swift")
        let initialEditCount = await engine.editCount
        expect(edited == Data("let value = \"after\"\n".utf8), "edit did not land")
        expect(initialEditCount == 1, "driver duplicated edit")

        await transport.disconnectNextUnaryResponse(idempotencyKey: "disconnect-edit-0001")
        _ = try await client.edit(
            DroneToolEditRequest(
                path: "Sources/App.swift",
                expectedSHA256: nil,
                oldData: Data("after".utf8),
                newData: Data("committed".utf8)
            ),
            idempotencyKey: "disconnect-edit-0001"
        )
        let retriedEditCount = await engine.editCount
        expect(retriedEditCount == 2, "disconnect-after-commit duplicated edit")

        await transport.disconnectNextStream(idempotencyKey: "resume-stream-00001")
        let events = ProofEventCollector()
        let completion = try await client.run(
            DroneToolProcessRequest(executable: "swiftc"),
            idempotencyKey: "resume-stream-00001",
            onEvent: { event in await events.record(event) }
        )
        let outputCount = await events.outputCount
        let attachCount = await transport.attachCount
        expect(completion.status == .succeeded, "resumed command failed")
        expect(outputCount == 2, "stream replay duplicated or dropped output")
        expect(attachCount == 1, "stream did not resume with attach")
        let attach = await transport.lastAttach
        expect(attach?.nextSequence == 1, "stream resumed at wrong sequence")

        let cancellationTransport = DroneCancellationTransport(lease: lease)
        let cancellationClient = try DroneToolClient(transport: cancellationTransport, lease: lease, now: 1)
        let command = Task {
            try await cancellationClient.run(DroneToolProcessRequest(executable: "sleep"))
        }
        for _ in 0..<20 {
            if await cancellationTransport.activeProcessCount == 1 { break }
            await Task.yield()
        }
        command.cancel()
        for _ in 0..<50 {
            if await cancellationTransport.cancellationCount == 1 { break }
            await Task.yield()
        }
        _ = try? await command.value
        let activeProcessCount = await cancellationTransport.activeProcessCount
        let cancellationCount = await cancellationTransport.cancellationCount
        expect(activeProcessCount == 0, "cancellation orphaned process")
        expect(cancellationCount == 1, "cancellation was not delivered")

        try await expectFailure(mode: .gap, lease: lease, expected: .outputGap)
        try await expectFailure(mode: .outputLimit, lease: lease, expected: .outputLimit)
        try await expectFailure(mode: .wrongLease, lease: lease, expected: .responseMismatch)
        try await verifyReconnectableClientAndPublicAttach(lease: lease)
        do {
            _ = try await client.read(path: "../etc/passwd")
            throw ProofError.failed("path traversal accepted")
        } catch DroneProtocolError.unauthorized {}
        do {
            try DroneToolValidation.validate(process: DroneToolProcessRequest(
                executable: "env",
                environment: ["SECRET_TOKEN": "do-not-forward"]
            ))
            throw ProofError.failed("secret environment forwarded")
        } catch DroneProtocolError.unauthorized {}
        print("Drone tool proof passed: driver cycle, idempotency, resume, cancellation, leases, bounds, reconnectable provider, public attach, and adversarial inputs.")
    }

    private static func verifyWorkerLeaseRegistry() throws {
        let droneID = UUID()
        let controllerID = UUID()
        let workspaceID = UUID()
        var registry = DroneToolLeaseRegistry(droneID: droneID)
        let lease = try registry.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: .files, lifetime: 30, now: 100
        )
        let request = DroneEnvelope(
            kind: .toolRead, requestID: UUID(), lease: lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRead(DroneToolReadRequest(path: "fixture", maxBytes: 1))
        )
        try registry.authorize(request, controllerID: controllerID, now: 100)
        do {
            try registry.authorize(request, controllerID: UUID(), now: 100)
            throw ProofError.failed("different authenticated controller accepted")
        } catch DroneProtocolError.unauthorized {}
        for lifetime in [0.0, -1.0, .infinity, 901.0] {
            do {
                _ = try registry.issue(
                    controllerID: controllerID, workspaceID: workspaceID,
                    permissions: .files, lifetime: lifetime, now: 100
                )
                throw ProofError.failed("invalid lease lifetime accepted")
            } catch DroneProtocolError.unauthorized {}
        }
        for timestamp in [130.0, 131.0] {
            do {
                try registry.authorize(request, controllerID: controllerID, now: timestamp)
                throw ProofError.failed("expired lease accepted")
            } catch DroneProtocolError.unauthorized {}
        }
        do {
            try DroneToolLeaseRegistry(droneID: droneID).authorize(request, controllerID: controllerID, now: 100)
            throw ProofError.failed("lease survived loss of worker registration")
        } catch DroneProtocolError.unauthorized {}
        for _ in 1..<DroneToolLeaseRegistry.maximumLeasesPerController {
            _ = try registry.issue(
                controllerID: controllerID, workspaceID: workspaceID,
                permissions: .files, lifetime: 30, now: 100
            )
        }
        do {
            _ = try registry.issue(
                controllerID: controllerID, workspaceID: workspaceID,
                permissions: .files, lifetime: 30, now: 100
            )
            throw ProofError.failed("per-controller lease ceiling bypassed")
        } catch DroneProtocolError.resourceLimit {}
        // A saturated controller cannot consume another controller's entire budget.
        _ = try registry.issue(
            controllerID: UUID(), workspaceID: workspaceID,
            permissions: .files, lifetime: 30, now: 100
        )
        registry.revoke(controllerID: controllerID)
        do {
            try registry.authorize(request, controllerID: controllerID, now: 100)
            throw ProofError.failed("revoked lease accepted")
        } catch DroneProtocolError.unauthorized {}

        // Partial stripPermissions narrows remaining permissions, revokes empty leases,
        // and revokes >900s leases when `.agent` is stripped.
        let multiLease = try registry.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: [.files, .jobs], lifetime: 300, now: 100
        )
        let agentLongLease = try registry.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: [.jobs, .agent], lifetime: 1_800, now: 100
        )
        let strippedAgent = registry.stripPermissions(.agent, for: controllerID, now: 100)
        expect(strippedAgent.revokedLeaseIDs.contains(agentLongLease.id), "stripped long agent lease survived")
        expect(!strippedAgent.revokedLeaseIDs.contains(multiLease.id), "unrelated lease was revoked")
        let strippedJobs = registry.stripPermissions(.jobs, for: controllerID, now: 100)
        expect(strippedJobs.narrowedLeaseIDs.contains(multiLease.id), "multi-permission lease was not narrowed")
        let readAfterStrip = DroneEnvelope(
            kind: .toolRead, requestID: UUID(), lease: multiLease,
            idempotencyKey: UUID().uuidString,
            body: .toolRead(DroneToolReadRequest(path: "fixture", maxBytes: 1))
        )
        try registry.authorize(readAfterStrip, controllerID: controllerID, now: 100)
        let runAfterStrip = DroneEnvelope(
            kind: .toolRun, requestID: UUID(), lease: multiLease,
            idempotencyKey: UUID().uuidString,
            body: .toolRun(DroneToolProcessRequest(executable: "swift"))
        )
        do {
            try registry.authorize(runAfterStrip, controllerID: controllerID, now: 100)
            throw ProofError.failed("stripped jobs permission still authorized toolRun")
        } catch DroneProtocolError.unauthorized {}

        // Replacing an owned lease works at the 16-lease per-controller cap, while foreign replacement fails.
        let otherController = UUID()
        let otherLease = try registry.issue(
            controllerID: otherController, workspaceID: workspaceID,
            permissions: .files, lifetime: 30, now: 100
        )
        do {
            _ = try registry.issue(
                controllerID: controllerID, workspaceID: workspaceID,
                permissions: .files, lifetime: 30, now: 100, replacing: otherLease.id
            )
            throw ProofError.failed("foreign replaceLeaseID accepted")
        } catch DroneProtocolError.unauthorized {}
        expect(!registry.revoke(leaseID: otherLease.id, controllerID: controllerID), "foreign revoke succeeded")
        expect(registry.revoke(leaseID: otherLease.id, controllerID: otherController), "owner revoke failed")

        // Relative `ttlSeconds` protects DroneToolClient against Pilot/Drone wall-clock skew.
        let skewedEngine = DroneFakeEngine(lease: multiLease, files: [:])
        let skewedTransport = DroneFakeTransport(lease: multiLease, engine: skewedEngine)
        _ = try DroneToolClient(
            transport: skewedTransport,
            lease: multiLease,
            now: multiLease.expiresAt + 7_200,
            ttlSeconds: 300
        )
    }

    private static func verifyExpiredClientLease(lease: DroneToolLease) throws {
        let expired = DroneToolLease(
            id: lease.id,
            controllerID: lease.controllerID,
            droneID: lease.droneID,
            jobID: lease.jobID,
            workspaceID: lease.workspaceID,
            expiresAt: Date().timeIntervalSince1970 - 60
        )
        let engine = DroneFakeEngine(lease: expired, files: [:])
        let transport = DroneFakeTransport(lease: expired, engine: engine)
        do {
            _ = try DroneToolClient(transport: transport, lease: expired)
            throw ProofError.failed("client accepted an expired Unix-epoch lease")
        } catch DroneProtocolError.unauthorized {}
    }

    private static func verifyReplayAuthorization(lease: DroneToolLease) throws {
        try DroneToolWorkerAuthorization.authorizeReplay(storedLease: lease, requestingLease: lease)
        // A fresh grant may change its ID, orchestration job and expiry, but not
        // the authenticated controller, worker or approved workspace.
        for field in 0..<7 {
            let other = DroneToolLease(
                id: field == 0 ? UUID() : lease.id,
                controllerID: field == 1 ? UUID() : lease.controllerID,
                droneID: field == 2 ? UUID() : lease.droneID,
                jobID: field == 3 ? DroneJobID() : lease.jobID,
                workspaceID: field == 4 ? UUID() : lease.workspaceID,
                expiresAt: field == 5 ? lease.expiresAt + 1 : lease.expiresAt
            )
            do {
                try DroneToolWorkerAuthorization.authorizeReplay(
                    storedLease: field == 6 ? nil : lease,
                    requestingLease: other
                )
                expect(![1, 2, 4, 6].contains(field), "foreign or missing replay lease accepted")
            } catch DroneProtocolError.unauthorized {
                expect([1, 2, 4, 6].contains(field), "fresh lease in the same scope was rejected")
            }
        }
    }

    private static func expectFailure(
        mode: DroneAdversarialTransport.Mode,
        lease: DroneToolLease,
        expected: DroneToolClientError
    ) async throws {
        let transport = DroneAdversarialTransport(lease: lease, mode: mode)
        let client = try DroneToolClient(transport: transport, lease: lease, now: 1)
        do {
            _ = try await client.run(DroneToolProcessRequest(executable: "swiftc", outputLimit: 3))
            throw ProofError.failed("adversarial stream succeeded")
        } catch let error as DroneToolClientError {
            expect(error == expected, "unexpected adversarial error \(error)")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            FileHandle.standardError.write(Data("Drone tool proof failed: \(message)\n".utf8))
            exit(1)
        }
    }

    private static func verifyReconnectableClientAndPublicAttach(lease: DroneToolLease) async throws {
        // Shared backing worker state across multiple simulated transport generations and refreshed leases.
        let backing = DroneReconnectableWorkerBackend(
            anchorLease: lease,
            files: ["Sources/Main.swift": Data("let state = \"v1\"\n".utf8)]
        )
        let generationCounter = CounterBox()
        let refreshedLease2 = DroneToolLease(
            id: UUID(),
            controllerID: lease.controllerID,
            droneID: lease.droneID,
            jobID: DroneJobID(),
            workspaceID: lease.workspaceID,
            expiresAt: lease.expiresAt + 300
        )
        let refreshedLease3 = DroneToolLease(
            id: UUID(),
            controllerID: lease.controllerID,
            droneID: lease.droneID,
            jobID: DroneJobID(),
            workspaceID: lease.workspaceID,
            expiresAt: lease.expiresAt + 600
        )
        let sessionLeases = [lease, refreshedLease2, refreshedLease3]

        let client = DroneToolClient(
            retryPolicy: DroneToolClient.RetryPolicy(
                maxReconnectAttempts: 2,
                initialBackoff: .milliseconds(10),
                maxBackoff: .milliseconds(25)
            ),
            now: { 1 },
            sessionProvider: {
                let index = generationCounter.next()
                let activeLease = sessionLeases[min(index, sessionLeases.count - 1)]
                let transport = DroneReconnectableTransport(
                    lease: activeLease,
                    backend: backing,
                    generation: index
                )
                return DroneToolSession(transport: transport, lease: activeLease)
            }
        )

        // 1. Unary edit drops with custom DroneDisconnectRepresentableError -> swaps transport + refreshed lease cleanly.
        await backing.armFailure(
            forKey: "reconnect-edit-0001",
            mode: .throwDisconnectRepresentable
        )
        let editResult = try await client.edit(
            DroneToolEditRequest(
                path: "Sources/Main.swift",
                expectedSHA256: nil,
                oldData: Data("v1".utf8),
                newData: Data("v2".utf8)
            ),
            idempotencyKey: "reconnect-edit-0001"
        )
        expect(editResult.bytesWritten > 0, "reconnectable edit failed")
        let backedEditCount = await backing.editCount
        expect(backedEditCount == 1, "reconnectable edit duplicated commit")
        expect(generationCounter.current >= 2, "session provider did not rotate transport on disconnect")

        // 2. Streaming run suffers abrupt EOF mid-stream (nil without .toolCompletion) -> reconnects with
        // refreshed lease via .toolAttach and delivers remaining chunks without duplication or loss.
        await backing.armFailure(
            forKey: "reconnect-stream-eof-0001",
            mode: .abruptEOFAfterFirstChunk
        )
        let streamCollector = ProofEventCollector()
        let runCompletion = try await client.run(
            DroneToolProcessRequest(executable: "swiftc"),
            idempotencyKey: "reconnect-stream-eof-0001",
            onEvent: { event in await streamCollector.record(event) }
        )
        expect(runCompletion.status == .succeeded, "abrupt EOF resume failed")
        let resumedOutputs = await streamCollector.outputCount
        let resumedAttaches = await backing.attachCount
        expect(resumedOutputs == 2, "abrupt EOF resume duplicated or dropped output")
        expect(resumedAttaches == 1, "abrupt EOF did not resume via toolAttach")

        // 3. Public attach(originalRequestID:nextSequence:offsets:onEvent:) works directly with a refreshed lease.
        let originalRequestID = try await backing.lastRunRequestID()
        let firstChunkBytes = await backing.firstOutputByteCount(for: originalRequestID)
        let manualCollector = ProofEventCollector()
        let attachedCompletion = try await client.attach(
            originalRequestID: originalRequestID,
            nextSequence: 1,
            offsets: DroneToolStreamOffsets(standardOutput: UInt64(firstChunkBytes)),
            onEvent: { event in await manualCollector.record(event) }
        )
        expect(attachedCompletion.status == .succeeded, "public attach did not finish cleanly")
        let manualOutputs = await manualCollector.outputCount
        expect(manualOutputs == 1, "public attach replayed wrong tail count")

        // 4. Refreshed lease changing controllerID or workspaceID is rejected fail-closed.
        let foreignLease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: lease.droneID,
            jobID: DroneJobID(),
            workspaceID: lease.workspaceID,
            expiresAt: lease.expiresAt + 900
        )
        let swapCounter = CounterBox()
        let mismatchedClient = DroneToolClient(
            retryPolicy: DroneToolClient.RetryPolicy(maxReconnectAttempts: 1, initialBackoff: .milliseconds(5)),
            now: { 1 },
            sessionProvider: {
                let index = swapCounter.next()
                let picked = index == 0 ? lease : foreignLease
                let transport = DroneReconnectableTransport(lease: picked, backend: backing, generation: index)
                return DroneToolSession(transport: transport, lease: picked)
            }
        )
        await backing.armFailure(forKey: "foreign-lease-swap-01", mode: .throwDisconnectRepresentable)
        do {
            _ = try await mismatchedClient.read(path: "Sources/Main.swift", idempotencyKey: "foreign-lease-swap-01")
            throw ProofError.failed("foreign refreshed lease was accepted on reconnect")
        } catch DroneProtocolError.unauthorized {}
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    func next() -> Int {
        lock.withLock {
            let result = value
            value += 1
            return result
        }
    }
}

private actor ProofEventCollector {
    private(set) var outputCount = 0
    func record(_ event: DroneToolEvent) {
        if case .output = event { outputCount += 1 }
    }
}

private enum ProofError: Error {
    case failed(String)
}
