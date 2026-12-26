import CryptoKit
import Foundation

@main
struct DroneJobToolProof {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()
        let jobs = try DroneJobEngine(
            stateURL: root.appendingPathComponent("state"),
            workspaces: DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        )
        let engine = DroneJobToolEngine(jobs: jobs, maximumRetainedEntries: 2)
        let droneID = UUID()
        func context(
            controller: UUID = UUID(),
            drone: UUID = droneID,
            leaseID: UUID = UUID(),
            requestID: UUID = UUID(),
            idempotencyKey: String = "same-idempotency-key"
        ) -> DroneToolRequestContext {
            DroneToolRequestContext(
                lease: DroneToolLease(
                    id: leaseID, controllerID: controller, droneID: drone, jobID: DroneJobID(),
                    workspaceID: workspaceID, expiresAt: Date().timeIntervalSince1970 + 600
                ), requestID: requestID, idempotencyKey: idempotencyKey
            )
        }
        let file = workspace.appendingPathComponent("file")
        try Data("old".utf8).write(to: file)
        let request = DroneToolEditRequest(path: "file", expectedSHA256: nil,
                                           oldData: Data("old".utf8), newData: Data("new".utf8))
        let first = context()
        async let one = engine.edit(request, context: first)
        async let two = engine.edit(request, context: first)
        let results = try await (one, two)
        precondition(results.0 == results.1)
        let retry = try await engine.edit(request, context: first)
        precondition(retry == results.0)
        do {
            _ = try await engine.edit(DroneToolEditRequest(path: "file", expectedSHA256: nil,
                oldData: Data("new".utf8), newData: Data("bad".utf8)), context: first)
            fatalError("conflicting retry accepted")
        } catch DroneProtocolError.idempotencyConflict {}
        do {
            _ = try await engine.edit(DroneToolEditRequest(path: "../file", expectedSHA256: nil,
                oldData: Data("old".utf8), newData: Data()), context: first)
            fatalError("cached invalid payload accepted")
        } catch DroneProtocolError.unauthorized {}
        try Data("old".utf8).write(to: file)
        _ = try await engine.edit(request, context: context())
        let contents = try Data(contentsOf: file)
        precondition(contents == Data("new".utf8))
        let clock = ProofClock()
        let expiring = DroneJobToolEngine(jobs: jobs, maximumRetainedEntries: 1, now: { clock.value })
        let expiringController = UUID()
        try Data("old".utf8).write(to: file)
        _ = try await expiring.edit(
            request,
            context: context(controller: expiringController, idempotencyKey: "expiring-edit-key-0001")
        )
        clock.advance(by: DroneLimits.idempotencyLifetime + 1)
        try Data("old".utf8).write(to: file)
        _ = try await expiring.edit(
            request,
            context: context(controller: expiringController, idempotencyKey: "expiring-edit-key-0001")
        )
        let expiredContents = try Data(contentsOf: file)
        precondition(expiredContents == Data("new".utf8))
        let bounded = DroneJobToolEngine(jobs: jobs, maximumRetainedEntries: 1)
        let running = context()
        let events = try await bounded.run(
            DroneToolProcessRequest(executable: "sleep", arguments: ["30"]), context: running
        )
        do {
            _ = try await bounded.run(DroneToolProcessRequest(executable: "true"), context: context())
            fatalError("operation capacity not enforced before create")
        } catch DroneProtocolError.resourceLimit {}
        try await bounded.cancel(
            context: context(controller: running.lease.controllerID),
            operationRequestID: running.requestID
        )
        try await bounded.cancel(context: running, operationRequestID: running.requestID)
        for try await event in events {
            if case .completed(let body) = event {
                precondition(body.status == .cancelled)
                try DroneToolValidation.validate(completion: body)
            }
        }
        let replacement = try await bounded.run(DroneToolProcessRequest(executable: "true"), context: context())
        for try await _ in replacement {}
        let paged = DroneJobToolEngine(jobs: jobs, eventPageSize: 1)
        let outputContext = context()
        let outputRequest = DroneToolProcessRequest(
            executable: "sh", arguments: ["-c", "printf abcdef; printf ghijkl >&2"], outputLimit: 8
        )
        func collect(_ stream: AsyncThrowingStream<DroneToolEvent, Error>) async throws -> [DroneToolEvent] {
            var events: [DroneToolEvent] = []
            for try await event in stream { events.append(event) }
            return events
        }
        let firstOutput = try await collect(paged.run(outputRequest, context: outputContext))
        // The durable job is now terminal before the first one-event page is read on replay.
        let replay = try await collect(paged.run(outputRequest, context: outputContext))
        precondition(firstOutput == replay)

        try await verifyConcurrentConditionalEdits(
            engine: engine,
            workspace: workspace,
            workspaceID: workspaceID,
            droneID: droneID
        )
        try await verifyDurableRestart(
            root: root,
            workspace: workspace,
            workspaceID: workspaceID,
            droneID: droneID
        )

        var bytes = 0
        var sequence: UInt64 = 0
        var offsets = DroneToolStreamOffsets()
        var sawTruncation = false
        for event in replay {
            switch event {
            case .output(let body):
                try DroneToolValidation.validate(output: body)
                precondition(body.sequence == sequence && body.offset == offsets[body.stream])
                sequence += 1
                offsets[body.stream] += UInt64(body.data.count)
                bytes += body.data.count
                sawTruncation = sawTruncation || body.truncated
            case .completed(let body):
                precondition(body.finalSequence == sequence && body.status == .succeeded)
            }
        }
        precondition(bytes == 8 && sawTruncation)
        let capped = try await collect(paged.run(DroneToolProcessRequest(
            executable: "printf", arguments: ["123456789"], outputLimit: 4
        ), context: context()))
        precondition(capped.contains { if case .output(let body) = $0 { return body.truncated }; return false })
        let environmentOutput = try await collect(paged.run(DroneToolProcessRequest(
            executable: "sh", arguments: ["-c", "printf '%s' \"$LANG\""],
            environment: ["LANG": "fixture-locale", "HOME": workspace.path]
        ), context: context()))
        let environmentBytes = environmentOutput.reduce(into: Data()) { data, event in
            if case .output(let body) = event { data.append(body.data) }
        }
        precondition(environmentBytes == Data("fixture-locale".utf8))
        // Multi-path toolDiff with custom contextLines (0...100) is now supported; >100 or >64 paths rejected.
        do {
            _ = try await paged.diff(DroneToolDiffRequest(contextLines: 101), context: context())
            fatalError("diff contextLines > 100 accepted")
        } catch DroneProtocolError.resourceLimit {}
        do {
            let tooMany = (0 ..< 65).map { "f\($0).txt" }
            _ = try await paged.diff(DroneToolDiffRequest(paths: tooMany), context: context())
            fatalError("diff with 65 paths accepted")
        } catch DroneProtocolError.resourceLimit {}
        do {
            _ = try await paged.run(DroneToolProcessRequest(executable: "true", timeout: .infinity), context: context())
            fatalError("non-finite timeout accepted")
        } catch DroneProtocolError.resourceLimit {}

        try await verifyUnaryReadCompactEditIdempotencyAndWorkspaceHardening(
            root: root, workspaceID: workspaceID, droneID: droneID
        )
        try await verifyToolsV2ZeroHoldbackCursorAndHarvest(
            root: root, workspaceID: workspaceID, droneID: droneID
        )
        var gapLimits = DroneJobEngineLimits()
        gapLimits.maximumHistoryEvents = 3
        let gapJobs = try DroneJobEngine(
            stateURL: root.appendingPathComponent("gap-state"),
            workspaces: DroneWorkspaceRegistry(workspaces: [workspaceID: workspace]), limits: gapLimits
        )
        let gapEngine = DroneJobToolEngine(jobs: gapJobs, eventPageSize: 1)
        let gapContext = context()
        let gapRequest = DroneToolProcessRequest(executable: "printf", arguments: ["history"])
        do { _ = try await collect(gapEngine.run(gapRequest, context: gapContext)) } catch DroneJobError.outputGap {}
        do {
            _ = try await collect(gapEngine.run(gapRequest, context: gapContext))
            fatalError("retained history gap silently completed")
        } catch DroneJobError.outputGap {}
        print("Stream proof passed: terminal pagination replay, combined limit, truncation, offsets, cancellation schema")
        print("Drone job tool proof passed: edit validation, scope, conflict, concurrent retry, retention")
    }

    private static func verifyConcurrentConditionalEdits(
        engine: DroneJobToolEngine,
        workspace: URL,
        workspaceID: UUID,
        droneID: UUID
    ) async throws {
        let file = workspace.appendingPathComponent("file")
        for round in 0..<12 {
            let original = Data("old".utf8)
            try original.write(to: file)
            let firstMutation = DroneToolEditRequest(
                path: "file", expectedSHA256: sha256(original),
                oldData: original, newData: Data("first-\(round)".utf8)
            )
            let secondMutation = DroneToolEditRequest(
                path: "file", expectedSHA256: sha256(original),
                oldData: original, newData: Data("second-\(round)".utf8)
            )
            let mutations = [
                Task {
                    try await engine.edit(
                        firstMutation,
                        context: proofContext(workspaceID: workspaceID, droneID: droneID)
                    )
                },
                Task {
                    try await engine.edit(
                        secondMutation,
                        context: proofContext(workspaceID: workspaceID, droneID: droneID)
                    )
                },
            ]
            var succeeded: [DroneToolEditResult] = []
            var rejected = 0
            for mutation in mutations {
                do {
                    succeeded.append(try await mutation.value)
                } catch DroneProtocolError.invalidState {
                    rejected += 1
                }
            }
            precondition(succeeded.count == 1 && rejected == 1)
            let mutated = try Data(contentsOf: file)
            precondition(succeeded[0].sha256 == sha256(mutated))
            precondition(mutated == firstMutation.newData || mutated == secondMutation.newData)
        }
    }

    private static func verifyDurableRestart(
        root: URL,
        workspace: URL,
        workspaceID: UUID,
        droneID: UUID
    ) async throws {
        let restartState = root.appendingPathComponent("restart-state")
        let restartRegistry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        let restartJobs = try DroneJobEngine(stateURL: restartState, workspaces: restartRegistry)
        let restartTools = DroneJobToolEngine(jobs: restartJobs, eventPageSize: 1)
        let durableEditContext = proofContext(workspaceID: workspaceID, droneID: droneID)
        let durableEditRequest = DroneToolEditRequest(
            path: "restart-file", expectedSHA256: sha256(Data("old".utf8)),
            oldData: Data("old".utf8), newData: Data("new".utf8)
        )
        let restartFile = workspace.appendingPathComponent("restart-file")
        try Data("old".utf8).write(to: restartFile)
        let durableEdit = try await restartTools.edit(durableEditRequest, context: durableEditContext)
        let reauthorizedEdit = proofContext(
            workspaceID: workspaceID,
            droneID: droneID,
            controller: durableEditContext.lease.controllerID,
            requestID: durableEditContext.requestID,
            idempotencyKey: durableEditContext.idempotencyKey
        )
        let recoveredJobs = try DroneJobEngine(stateURL: restartState, workspaces: restartRegistry)
        let recoveredTools = DroneJobToolEngine(jobs: recoveredJobs, eventPageSize: 1)
        try Data("external".utf8).write(to: restartFile)
        let retriedEdit = try await recoveredTools.edit(durableEditRequest, context: reauthorizedEdit)
        precondition(retriedEdit == durableEdit)
        precondition((try? Data(contentsOf: restartFile)) == Data("external".utf8))

        let runContext = proofContext(workspaceID: workspaceID, droneID: droneID)
        let runRequest = DroneToolProcessRequest(
            executable: "sh",
            arguments: ["-c", "printf durable-output; printf x >> run-count"]
        )
        let durableOutput = try await collectToolEvents(recoveredTools.run(runRequest, context: runContext))
        let runCount = workspace.appendingPathComponent("run-count")
        precondition((try? Data(contentsOf: runCount)) == Data("x".utf8))
        let replayJobs = try DroneJobEngine(stateURL: restartState, workspaces: restartRegistry)
        let replayTools = DroneJobToolEngine(jobs: replayJobs, eventPageSize: 1)
        let reauthorizedRun = proofContext(
            workspaceID: workspaceID,
            droneID: droneID,
            controller: runContext.lease.controllerID,
            requestID: runContext.requestID,
            idempotencyKey: runContext.idempotencyKey
        )
        let replayedOutput = try await collectToolEvents(replayTools.run(runRequest, context: reauthorizedRun))
        precondition(replayedOutput == durableOutput)
        precondition((try? Data(contentsOf: runCount)) == Data("x".utf8))
        try await replayTools.cancel(context: reauthorizedRun, operationRequestID: runContext.requestID)

        precondition(durableOutput.count >= 2)
        guard case .output(let acknowledged) = durableOutput[0] else {
            fatalError("durable output event missing")
        }
        var acknowledgedOffsets = DroneToolStreamOffsets()
        acknowledgedOffsets[acknowledged.stream] = UInt64(acknowledged.data.count)
        let attachContext = proofContext(
            workspaceID: workspaceID,
            droneID: droneID,
            controller: runContext.lease.controllerID,
            idempotencyKey: "durable-attach-key"
        )
        let attached = try await replayTools.attach(
            DroneToolAttachBody(
                originalRequestID: runContext.requestID,
                nextSequence: 1,
                offsets: acknowledgedOffsets
            ),
            context: attachContext
        )
        precondition(attached.originalRequestID == runContext.requestID)
        precondition(attached.idempotencyKey == runContext.idempotencyKey)
        let suffix = try await collectToolEvents(attached.events)
        precondition(suffix == Array(durableOutput.dropFirst()))
        precondition((try? Data(contentsOf: runCount)) == Data("x".utf8))
        let invalidCursor = try await replayTools.attach(
            DroneToolAttachBody(
                originalRequestID: runContext.requestID,
                nextSequence: 1,
                offsets: DroneToolStreamOffsets()
            ),
            context: attachContext
        )
        do {
            _ = try await collectToolEvents(invalidCursor.events)
            fatalError("invalid durable replay offsets accepted")
        } catch DroneProtocolError.invalidState {}
    }

    private static func verifyUnaryReadCompactEditIdempotencyAndWorkspaceHardening(
        root: URL,
        workspaceID: UUID,
        droneID: UUID
    ) async throws {
        let ws = root.appendingPathComponent("unary-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let state = root.appendingPathComponent("unary-state", isDirectory: true)
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: ws])
        let jobs = try DroneJobEngine(stateURL: state, workspaces: registry)
        let tools = DroneJobToolEngine(jobs: jobs)
        let controller = UUID()

        // 1. Unary read & listDirectory bypass DroneJobStore completely (0 writes, 0 jobs, 0 sidecars).
        let readPayload = Data("0123456789abcdef".utf8)
        try readPayload.write(to: ws.appendingPathComponent("sample.txt"))
        try Data("second".utf8).write(to: ws.appendingPathComponent("zebra.txt"))
        let fullRead = try await tools.read(
            DroneToolReadRequest(path: "sample.txt", maxBytes: 100),
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "unary-read-full-0001")
        )
        precondition(fullRead.data == readPayload && !fullRead.truncated)
        let slicedRead = try await tools.read(
            DroneToolReadRequest(path: "sample.txt", maxBytes: 4, offset: 4),
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "unary-read-slice-001")
        )
        precondition(slicedRead.data == Data("4567".utf8) && slicedRead.truncated)
        let page1 = try await tools.listDirectory(
            DroneToolListDirectoryRequest(path: ".", offset: 0, limit: 1),
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "unary-list-page-0001")
        )
        precondition(page1.entries.count == 1 && page1.truncated && page1.nextOffset == 1)
        let page2 = try await tools.listDirectory(
            DroneToolListDirectoryRequest(path: ".", offset: 1, limit: 10),
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "unary-list-page-0002")
        )
        precondition(page2.entries.count == 1 && !page2.truncated && page2.nextOffset == nil)
        precondition(jobs.storeJobCount == 0 && jobs.storeCanonicalWriteCount == 0 && jobs.storeSidecarOpenCount == 0)

        // Symlink escape rejected on unary read.
        let outside = root.appendingPathComponent("outside-secret.txt")
        try Data("TOPSECRET".utf8).write(to: outside)
        precondition(Darwin.symlink(outside.path, ws.appendingPathComponent("escape.txt").path) == 0)
        do {
            _ = try await tools.read(
                DroneToolReadRequest(path: "escape.txt", maxBytes: 100),
                context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "unary-read-sym-0001")
            )
            fatalError("symlink escape accepted by unary read")
        } catch DroneProtocolError.unauthorized {}

        // 2. Compact edit receipt: zero jobs, zero .events.bin, zero Base64 body retention,
        // and same idempotencyKey with NEW requestID deduplicates cleanly!
        let bigBody = Data(repeating: 0x41, count: 4_096)
        let newBody = Data(repeating: 0x42, count: 4_096)
        try bigBody.write(to: ws.appendingPathComponent("compact.bin"))
        let editReq = DroneToolEditRequest(path: "compact.bin", expectedSHA256: nil, oldData: bigBody, newData: newBody)
        let firstEdit = try await tools.edit(
            editReq,
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, requestID: UUID(), idempotencyKey: "compact-edit-key-0001")
        )
        precondition(jobs.storeJobCount == 0 && jobs.storeSidecarOpenCount == 0)
        try Data("mutated-externally".utf8).write(to: ws.appendingPathComponent("compact.bin"))
        let retryNewRequestID = try await tools.edit(
            editReq,
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, requestID: UUID(), idempotencyKey: "compact-edit-key-0001")
        )
        precondition(retryNewRequestID == firstEdit)
        precondition((try? Data(contentsOf: ws.appendingPathComponent("compact.bin"))) == Data("mutated-externally".utf8))
        let receiptPath = state.appendingPathComponent(
            "edit-receipts/\(controller.uuidString)/\(DroneJobStore.storageStem(for: "compact-edit-key-0001")).json"
        )
        let receiptData = try Data(contentsOf: receiptPath)
        precondition(receiptData.count < 512, "edit receipt was not compact: \(receiptData.count) bytes")
        precondition(!String(decoding: receiptData, as: UTF8.self).contains(newBody.base64EncodedString()))

        // 3. toolRun deduplicates on (controllerID, idempotencyKey) across NEW requestIDs!
        let runReq = DroneToolProcessRequest(
            executable: "sh", arguments: ["-c", "printf x >> dedup-run.txt; printf ok"], timeout: 1_800
        )
        let runCtx1 = proofContext(
            workspaceID: workspaceID, droneID: droneID, controller: controller,
            requestID: UUID(), idempotencyKey: "tool-run-dedup-0001"
        )
        let runCtx2 = proofContext(
            workspaceID: workspaceID, droneID: droneID, controller: controller,
            requestID: UUID(), idempotencyKey: "tool-run-dedup-0001"
        )
        let out1 = try await collectToolEvents(tools.run(runReq, context: runCtx1))
        let out2 = try await collectToolEvents(tools.run(runReq, context: runCtx2))
        precondition(out1 == out2)
        precondition((try? Data(contentsOf: ws.appendingPathComponent("dedup-run.txt"))) == Data("x".utf8))
        do {
            _ = try await tools.run(
                DroneToolProcessRequest(executable: "true"),
                context: proofContext(
                    workspaceID: workspaceID, droneID: droneID, controller: controller,
                    requestID: UUID(), idempotencyKey: "tool-run-dedup-0001"
                )
            )
            fatalError("conflicting toolRun with same idempotencyKey and new requestID accepted")
        } catch DroneProtocolError.idempotencyConflict {}

        // 4. Existing leaf symlink rejected on writeFile / conditionalEdit + mutation lock idle cleanup.
        let targetInside = ws.appendingPathComponent("real-target.txt")
        try Data("orig".utf8).write(to: targetInside)
        precondition(Darwin.symlink(targetInside.path, ws.appendingPathComponent("leaf-link.txt").path) == 0)
        do {
            _ = try DroneWorkspaceOperations.writeFile(
                workspace: registry, workspaceID: workspaceID,
                operation: DroneWriteFileOperation(relativePath: "leaf-link.txt", data: Data("pwn".utf8))
            )
            fatalError("writeFile followed existing leaf symlink")
        } catch DroneJobError.unauthorized {}
        precondition((try? Data(contentsOf: targetInside)) == Data("orig".utf8))
        precondition(DroneWorkspaceOperations.activeMutationLockCount == 0)

        // 5. Multi-worktree isolation under DroneWorkspaceIDs.default + multi-path toolDiff with custom contextLines.
        let wtA = root.appendingPathComponent("wt-a", isDirectory: true)
        let wtB = root.appendingPathComponent("wt-b", isDirectory: true)
        try FileManager.default.createDirectory(at: wtA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtB, withIntermediateDirectories: true)
        let multiReg = try DroneWorkspaceRegistry(workspaces: [DroneWorkspaceIDs.default: ws])
        try multiReg.registerSyncedWorktree(wtA, forWorkspaceId: "repo-alpha", mappedWorkspaceID: DroneWorkspaceIDs.default)
        try multiReg.registerSyncedWorktree(wtB, forWorkspaceId: "repo-beta", mappedWorkspaceID: DroneWorkspaceIDs.default)
        let defaultRoot = try multiReg.root(for: DroneWorkspaceIDs.default)
        let alphaRoot = try multiReg.root(for: DroneWorkspaceIDs.default, workspaceKey: "repo-alpha")
        let betaRoot = try multiReg.root(for: DroneWorkspaceIDs.default, workspaceKey: "repo-beta")
        precondition(defaultRoot == ws.resolvingSymlinksInPath().standardizedFileURL)
        precondition(alphaRoot == wtA.resolvingSymlinksInPath().standardizedFileURL)
        precondition(betaRoot == wtB.resolvingSymlinksInPath().standardizedFileURL)
        precondition(multiReg.allowsHarvestAccess(workspaceKey: "repo-alpha", leaseWorkspaceID: DroneWorkspaceIDs.default))
        precondition(multiReg.allowsHarvestAccess(workspaceKey: "repo-beta", leaseWorkspaceID: DroneWorkspaceIDs.default))
        multiReg.unregisterSyncedWorktree(forWorkspaceId: "repo-alpha")
        let betaAfterUnregister = try multiReg.root(for: DroneWorkspaceIDs.default, workspaceKey: "repo-beta")
        precondition(betaAfterUnregister == wtB.resolvingSymlinksInPath().standardizedFileURL)

        let gitEnv = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        let gitProc = Process()
        gitProc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        gitProc.arguments = ["init", "-q"]
        gitProc.currentDirectoryURL = ws
        gitProc.environment = gitEnv
        try gitProc.run(); gitProc.waitUntilExit()
        precondition(gitProc.terminationStatus == 0, "git init failed")
        try Data("a1\na2\na3\na4\n".utf8).write(to: ws.appendingPathComponent("one.txt"))
        try Data("b1\nb2\nb3\nb4\n".utf8).write(to: ws.appendingPathComponent("two.txt"))
        for args in [
            ["config", "user.name", "T"], ["config", "user.email", "t@t"],
            ["add", "one.txt", "two.txt"], ["commit", "-qm", "init"],
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = ws
            p.environment = gitEnv
            try p.run(); p.waitUntilExit()
            precondition(p.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
        }
        try Data("a1\na2-mod\na3\na4\n".utf8).write(to: ws.appendingPathComponent("one.txt"))
        try Data("b1\nb2-mod\nb3\nb4\n".utf8).write(to: ws.appendingPathComponent("two.txt"))
        let diffEvents = try await collectToolEvents(tools.diff(
            DroneToolDiffRequest(paths: ["one.txt", "two.txt"], contextLines: 0),
            context: proofContext(workspaceID: workspaceID, droneID: droneID, controller: controller, idempotencyKey: "multi-path-diff-0001")
        ))
        let diffBytes = diffEvents.reduce(into: Data()) { acc, event in
            if case .output(let body) = event { acc.append(body.data) }
        }
        let diffText = String(decoding: diffBytes, as: UTF8.self)
        precondition(
            diffText.contains("+a2-mod") && diffText.contains("+b2-mod")
                && !diffText.contains("\n a1\n") && !diffText.contains("\n a3\n"),
            "unexpected multi-path diff: \(diffText)"
        )
        let didShutDown = await jobs.shutdown()
        precondition(didShutDown)
    }

    private static func verifyToolsV2ZeroHoldbackCursorAndHarvest(
        root: URL,
        workspaceID: UUID,
        droneID: UUID
    ) async throws {
        let ws = root.appendingPathComponent("v2-workspace", isDirectory: true)
        let staging = root.appendingPathComponent("v2-harvest-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: ws])
        var limits = DroneJobEngineLimits()
        limits.maximumHistoryEvents = 10
        let harvestManager = DroneHarvestManager(stagingRoot: staging)
        let jobs = try DroneJobEngine(
            stateURL: root.appendingPathComponent("v2-state", isDirectory: true),
            workspaces: registry,
            limits: limits,
            harvestManager: harvestManager
        )
        let tools = DroneJobToolEngine(jobs: jobs, harvestManager: harvestManager)
        let controller = UUID()

        // 1. Zero-holdback NDJSON flush + rusage + harvest end-to-end under tools.v2.
        let reqID = UUID()
        let v2Stream = try await tools.run(
            DroneToolProcessRequest(
                executable: "sh",
                arguments: ["-c", """
                printf '{"line":1}\\n'
                ticks=0
                while [ ! -f .release-v2 ] && [ "$ticks" -lt 250 ]; do /bin/sleep 0.02; ticks=$((ticks + 1)); done
                printf 'harvest-payload\\n' > artifact.txt
                printf '{"line":2}\\n'
                """],
                harvest: DroneHarvestSpec(patterns: ["artifact.txt"])
            ),
            context: proofContext(
                workspaceID: workspaceID, droneID: droneID, controller: controller,
                requestID: reqID, idempotencyKey: "proof-v2-zero-holdback-01"
            ),
            protocolVersion: .v2
        )
        var it = v2Stream.makeAsyncIterator()
        guard case .output(let first)? = try await it.next() else {
            fatalError("v2 zero-holdback first line missing")
        }
        precondition(String(decoding: first.data, as: UTF8.self) == "{\"line\":1}\n")
        try Data("ok".utf8).write(to: ws.appendingPathComponent(".release-v2"))
        var completion: DroneToolCompletionBody?
        while let event = try await it.next() {
            if case .completed(let body) = event { completion = body }
        }
        guard let completion, let artifact = completion.harvestArtifact else {
            fatalError("v2 completion or harvestArtifact missing")
        }
        precondition(completion.status == .succeeded && (completion.rusage?.peakRssBytes ?? 0) > 0)
        precondition(completion.standardOutputTruncated == false && completion.standardErrorTruncated == false)
        let readArchive = try await tools.read(
            DroneToolReadRequest(path: artifact.archivePath, maxBytes: DroneLimits.maxToolReadBytes),
            context: proofContext(
                workspaceID: workspaceID, droneID: droneID, controller: controller,
                idempotencyKey: "proof-v2-harvest-read-001"
            )
        )
        precondition(readArchive.data.count == artifact.byteCount && !readArchive.truncated)

        // 2. Offset-indexed cursor replay beyond 10-event RAM window directly from `.events.bin`.
        let spillReqID = UUID()
        let spillEvents = try await collectToolEvents(tools.run(
            DroneToolProcessRequest(
                executable: "sh",
                arguments: ["-c", "i=0; while [ $i -lt 25 ]; do printf 'chunk-%02d\\n' $i; /bin/sleep 0.005; i=$((i+1)); done"]
            ),
            context: proofContext(
                workspaceID: workspaceID, droneID: droneID, controller: controller,
                requestID: spillReqID, idempotencyKey: "proof-v2-spill-cursor-001"
            ),
            protocolVersion: .v2
        ))
        let spillOutputs: [DroneToolOutputBody] = spillEvents.compactMap {
            if case .output(let body) = $0 { return body }
            return nil
        }
        precondition(spillOutputs.count > 12)
        let attachReplay = try await tools.attach(
            DroneToolAttachBody(
                originalRequestID: spillReqID,
                nextSequence: 2,
                offsets: DroneToolStreamOffsets(standardOutput: spillOutputs[2].offset)
            ),
            context: proofContext(
                workspaceID: workspaceID, droneID: droneID, controller: controller,
                idempotencyKey: "proof-v2-spill-attach-001"
            ),
            protocolVersion: .v2
        )
        precondition(attachReplay.attached?.resynced == false)
        let replayedOutputs: [DroneToolOutputBody] = try await collectToolEvents(attachReplay.events).compactMap {
            if case .output(let body) = $0 { return body }
            return nil
        }
        precondition(replayedOutputs == Array(spillOutputs[2...]))
        let shutDown = await jobs.shutdown()
        precondition(shutDown)
    }
}

private func proofContext(
    workspaceID: UUID,
    droneID: UUID,
    controller: UUID = UUID(),
    requestID: UUID = UUID(),
    idempotencyKey: String = "same-idempotency-key"
) -> DroneToolRequestContext {
    DroneToolRequestContext(
        lease: DroneToolLease(
            id: UUID(),
            controllerID: controller,
            droneID: droneID,
            jobID: DroneJobID(),
            workspaceID: workspaceID,
            expiresAt: Date().timeIntervalSince1970 + 600
        ),
        requestID: requestID,
        idempotencyKey: idempotencyKey
    )
}

private func collectToolEvents(
    _ stream: AsyncThrowingStream<DroneToolEvent, Error>
) async throws -> [DroneToolEvent] {
    var events: [DroneToolEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class ProofClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0

    var value: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        time += interval
    }
}
