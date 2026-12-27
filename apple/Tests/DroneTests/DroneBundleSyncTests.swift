import CryptoKit
import Darwin
import Foundation
import Testing

@Suite("Drone Bundle Sync")
struct DroneBundleSyncTests {
    // MARK: - Smoke #2: Full Bundle Sync

    @Test func adoptedProcessesKeepIndependentReservationsWhileDraining() throws {
        let gate = DroneMachineStateGate(maximumOperations: 2)
        _ = gate.drain()
        try gate.adoptExistingJob(jobId: "restored-one", workspaceId: "checkout-one")
        try gate.adoptExistingJob(jobId: "restored-two", workspaceId: "checkout-two")
        #expect(gate.tryBeginJob(jobId: "new-job", workspaceId: "checkout-three") == .failure(.draining))
        #expect(gate.finishJob(jobId: "restored-one"))
        #expect(gate.status == .busy)
        #expect(gate.finishJob(jobId: "restored-two"))
        #expect(gate.status == .draining)
    }

    @Test func nativeCompressionRejectsTruncatedFramesAndBoundsDecodedOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoded = root.appendingPathComponent("encoded")
        let decoded = root.appendingPathComponent("decoded")
        let data = Data(repeating: 17, count: 2 * 1024 * 1024)
        try DroneBundleLZFSE.transform(data, writingTo: encoded, encode: true, maximumBytes: data.count)
        let wire = try Data(contentsOf: encoded)
        #expect(throws: DroneGitBundleSyncError.self) {
            try DroneBundleLZFSE.transform(wire.dropLast(), writingTo: decoded, encode: false, maximumBytes: data.count)
        }
        #expect(throws: DroneGitBundleSyncError.self) {
            try DroneBundleLZFSE.transform(wire, writingTo: decoded, encode: false, maximumBytes: data.count - 1)
        }
        #expect(!FileManager.default.fileExists(atPath: decoded.path))
        try DroneBundleLZFSE.transform(wire, writingTo: decoded, encode: false, maximumBytes: data.count)
        #expect(try Data(contentsOf: decoded) == data)
    }

    @Test func workspaceAccessBlocksOnlyConflictingSyncUntilRelease() throws {
        let gate = DroneMachineStateGate(maximumOperations: 5)
        let workspace = UUID().uuidString
        let fileAccess = UUID()
        _ = try gate.tryBeginJob(jobId: "compile", workspaceId: workspace).get()
        _ = try gate.tryBeginWorkspaceAccess(id: fileAccess, workspaceId: workspace.lowercased()).get()
        _ = try gate.tryBeginSync(workspaceId: "independent").get()
        #expect(throws: DroneMachineGateError.self) { try gate.tryBeginWorkspaceAccess(id: UUID(), workspaceId: "independent").get() }
        #expect(gate.finishJob(jobId: "compile"))
        #expect(throws: DroneMachineGateError.self) { try gate.tryBeginSync(workspaceId: workspace).get() }
        #expect(gate.finishJob(jobId: fileAccess.uuidString))
        _ = try gate.tryBeginSync(workspaceId: workspace).get()
        #expect(gate.finishSync(workspaceId: workspace.lowercased()))
        #expect(gate.finishSync(workspaceId: "independent"))
        #expect(gate.status == .idle)
    }

    @Test func smoke2FullBundleSyncPopulatesWorktreeRecordsSyncRefAndStripsRemotes() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let initialFiles: [String: String] = [
            "alpha.txt": "alpha line 1\nalpha line 2\n",
            "beta.txt": "beta payload\n",
            "nested/gamma.txt": "gamma inside subdirectory\n",
        ]
        let expectedTip = try fixture.createInitialRepo(files: initialFiles)
        let workspaceId = "ws-smoke2-full"

        let builder = DroneGitBundleBuilder()
        #expect(try builder.resolveHeadTip(repoURL: fixture.pilotRepo) == expectedTip)
        #expect(try builder.resolveBaseRef(repoURL: fixture.pilotRepo, workspaceId: workspaceId) == nil)

        let plan = try builder.buildSyncPlan(
            repoURL: fixture.pilotRepo,
            workspaceId: workspaceId,
            compression: .none
        )
        let prepared = try #require(plan.preparedBundle)
        #expect(!prepared.isDelta)
        #expect(prepared.baseRef == nil)
        #expect(prepared.tip == expectedTip)
        #expect(prepared.compression == .none)
        #expect(prepared.objectCount > 0)

        let parsedHeader = try DroneGitBundleHeader.verifyBundleIntegrity(prepared.wireBundleData)
        #expect(parsedHeader.headTip == expectedTip)
        #expect(parsedHeader.prerequisites.isEmpty)

        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)
        let result = try await engine.sync(prepared.makeSyncRequest())
        #expect(result == DroneToolSyncResult(status: "ok", tip: expectedTip, objectCount: prepared.objectCount))

        let record = try #require(await engine.syncedRecord(for: workspaceId))
        #expect(record.workspaceId == workspaceId)
        #expect(record.tip == expectedTip)
        #expect(record.generation == 1)
        #expect(record.objectCount == prepared.objectCount)

        // Verify working tree HEAD SHA and all 3 file contents on disk.
        let worktreeHead = try fixture.gitOutput(in: record.worktreeURL, arguments: ["rev-parse", "HEAD"])
        #expect(worktreeHead == expectedTip)
        for (relativePath, expectedContent) in initialFiles {
            let fileURL = record.worktreeURL.appendingPathComponent(relativePath)
            #expect(FileManager.default.fileExists(atPath: fileURL.path))
            let actual = try String(contentsOf: fileURL, encoding: .utf8)
            #expect(actual == expectedContent)
        }

        // Both modes remove untracked output and `.drone-uploads/` staging files (even when ignored).
        // Only a clean-all request removes ignored build artifacts.
        let cache = record.worktreeURL.appendingPathComponent(".build-cache")
        let scratch = record.worktreeURL.appendingPathComponent("scratch.tmp")
        let uploadsDir = record.worktreeURL.appendingPathComponent(".drone-uploads", isDirectory: true)
        let uploadedFile = uploadsDir.appendingPathComponent("staged.bin")
        let excludes = record.mirrorURL.appendingPathComponent("info/exclude")
        try Data(".build-cache\n.drone-uploads/\n".utf8).write(to: excludes)
        try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        try Data("uploaded".utf8).write(to: uploadedFile)
        try Data("compiled".utf8).write(to: cache)
        try Data("temporary".utf8).write(to: scratch)
        var request = prepared.makeSyncRequest()
        _ = try await engine.sync(request)
        #expect(FileManager.default.fileExists(atPath: cache.path))
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(!FileManager.default.fileExists(atPath: uploadsDir.path))
        request.cleanPolicy = .cleanAll
        let chunks = try request.chunked(maxChunkBytes: max(1, request.bundle.count / 2))
        #expect(chunks.count > 1 && chunks.allSatisfy { $0.cleanPolicy == .cleanAll })
        for chunk in chunks { _ = try await engine.receiveChunk(chunk) }
        #expect(!FileManager.default.fileExists(atPath: cache.path))

        // Verify Pilot records refs/sync/<workspace_id> after ack and detects up-to-date state.
        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: result.tip)
        let refName = try DroneGitBundleSyncValidation.syncRefName(for: workspaceId)
        #expect(refName == "refs/sync/\(workspaceId)")
        #expect(try builder.resolveBaseRef(repoURL: fixture.pilotRepo, workspaceId: workspaceId) == expectedTip)
        let recordedGitRef = try fixture.gitOutput(
            in: fixture.pilotRepo,
            arguments: ["rev-parse", "--verify", refName]
        )
        #expect(recordedGitRef == expectedTip)

        let secondPlan = try builder.buildSyncPlan(
            repoURL: fixture.pilotRepo,
            workspaceId: workspaceId,
            compression: .none
        )
        #expect(secondPlan == .upToDate(workspaceId: workspaceId, tip: expectedTip, baseRef: expectedTip))

        // Verify drone mirror has NO configured remotes and cannot push.
        let remotes = try fixture.gitOutput(gitDir: record.mirrorURL, arguments: ["remote"])
        #expect(remotes.isEmpty)

        let remoteConfig = try fixture.runGit(
            gitDir: record.mirrorURL,
            arguments: ["config", "--get-regexp", "^remote\\."]
        )
        #expect(remoteConfig.exitCode != 0)
        #expect(remoteConfig.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let mirrorPush = try fixture.runGit(gitDir: record.mirrorURL, arguments: ["push"])
        #expect(mirrorPush.exitCode != 0)

        let worktreePush = try fixture.runGit(in: record.worktreeURL, arguments: ["push"])
        #expect(worktreePush.exitCode != 0)
    }

    // MARK: - Smoke #3: Incremental Delta Bundle Sync

    @Test func smoke3DeltaBundleSyncTransfersIncrementalPackAndUpdatesWorktree() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let assetA = BundleSyncFixture.deterministicIncompressibleData(byteCount: 32 * 1_024, seed: 0xA11CE)
        let assetB = BundleSyncFixture.deterministicIncompressibleData(byteCount: 32 * 1_024, seed: 0xB0B01)
        let initialTip = try fixture.createInitialRepo(binaryFiles: [
            "asset-a.bin": assetA,
            "asset-b.bin": assetB,
            "notes.txt": Data("revision 1\n".utf8),
        ])
        let workspaceId = "ws-smoke3-delta"

        let builder = DroneGitBundleBuilder()
        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)

        let fullPlan = try builder.buildSyncPlan(
            repoURL: fixture.pilotRepo,
            workspaceId: workspaceId,
            compression: .none
        )
        let fullBundle = try #require(fullPlan.preparedBundle)
        #expect(!fullBundle.isDelta)
        let fullResult = try await engine.sync(fullBundle.makeSyncRequest())
        #expect(fullResult.tip == initialTip)
        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: initialTip)

        let firstRecord = try #require(await engine.syncedRecord(for: workspaceId))
        // Plant an untracked file in the worktree to verify clean checkout on delta sync.
        let staleScratchFile = firstRecord.worktreeURL.appendingPathComponent("stale-output.tmp")
        try Data("leftover".utf8).write(to: staleScratchFile)
        #expect(FileManager.default.fileExists(atPath: staleScratchFile.path))

        // Modify only 1 of the 3 files and commit.
        let updatedNotes = "revision 2: delta update only\n"
        let nextTip = try fixture.commitFileChange(
            relativePath: "notes.txt",
            content: Data(updatedNotes.utf8),
            message: "update notes.txt only"
        )
        #expect(nextTip != initialTip)

        let deltaPlan = try builder.buildSyncPlan(
            repoURL: fixture.pilotRepo,
            workspaceId: workspaceId,
            compression: .none
        )
        let deltaBundle = try #require(deltaPlan.preparedBundle)
        #expect(deltaBundle.isDelta)
        #expect(deltaBundle.baseRef == initialTip)
        #expect(deltaBundle.tip == nextTip)

        let deltaHeader = try DroneGitBundleHeader.verifyBundleIntegrity(deltaBundle.wireBundleData)
        #expect(deltaHeader.prerequisites == [initialTip])
        #expect(deltaHeader.headTip == nextTip)

        // Verify delta bundle transfers only the incremental objects, not the 2 unchanged 32 KiB blobs.
        #expect(deltaBundle.objectCount < fullBundle.objectCount)
        #expect(deltaBundle.rawBundleByteCount < fullBundle.rawBundleByteCount / 4)

        let deltaResult = try await engine.sync(deltaBundle.makeSyncRequest())
        #expect(deltaResult == DroneToolSyncResult(status: "ok", tip: nextTip, objectCount: deltaBundle.objectCount))

        let updatedRecord = try #require(await engine.syncedRecord(for: workspaceId))
        #expect(updatedRecord.tip == nextTip)
        #expect(updatedRecord.generation == 2)

        let worktreeHead = try fixture.gitOutput(in: updatedRecord.worktreeURL, arguments: ["rev-parse", "HEAD"])
        #expect(worktreeHead == nextTip)
        #expect(try String(contentsOf: updatedRecord.worktreeURL.appendingPathComponent("notes.txt"), encoding: .utf8) == updatedNotes)
        #expect(try Data(contentsOf: updatedRecord.worktreeURL.appendingPathComponent("asset-a.bin")) == assetA)
        #expect(try Data(contentsOf: updatedRecord.worktreeURL.appendingPathComponent("asset-b.bin")) == assetB)
        #expect(!FileManager.default.fileExists(atPath: staleScratchFile.path))
        #expect(try fixture.gitOutput(in: updatedRecord.worktreeURL, arguments: ["status", "--porcelain"]).isEmpty)
        #expect(try fixture.gitOutput(gitDir: updatedRecord.mirrorURL, arguments: ["remote"]).isEmpty)

        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: nextTip)
        #expect(try builder.resolveBaseRef(repoURL: fixture.pilotRepo, workspaceId: workspaceId) == nextTip)
    }

    // MARK: - Smoke #4: Single-Byte Corruption Rejected Without Modifying Tree

    @Test func smoke4CorruptSingleByteFailsWithBundleApplyFailedAndPreservesWorktree() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let initialFiles: [String: String] = [
            "one.txt": "original-one\n",
            "two.txt": "original-two\n",
            "three.txt": "original-three\n",
        ]
        let tip1 = try fixture.createInitialRepo(files: initialFiles)
        let workspaceId = "ws-smoke4-corrupt"

        let builder = DroneGitBundleBuilder()
        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)

        let fullBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )
        _ = try await engine.sync(fullBundle.makeSyncRequest())
        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: tip1)
        let initialRecord = try #require(await engine.syncedRecord(for: workspaceId))

        let tip2 = try fixture.commitFileChange(
            relativePath: "one.txt",
            content: Data("modified-one\n".utf8),
            message: "modify one.txt"
        )
        let deltaBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )
        let header = try DroneGitBundleHeader.verifyBundleIntegrity(deltaBundle.wireBundleData)

        // Case A: Flip 1 byte inside the git packfile payload with a recomputed outer SHA-256
        // so the corruption reaches git's own pack/fsck verification layer.
        var packCorrupted = deltaBundle.wireBundleData
        let packBodyIndex = packCorrupted.startIndex + header.packOffset + 12
        #expect(packBodyIndex < packCorrupted.endIndex)
        packCorrupted[packBodyIndex] ^= 0x01

        #expect(throws: DroneGitBundleSyncError.corruptBundle) {
            _ = try DroneGitBundleHeader.verifyBundleIntegrity(packCorrupted)
        }
        #expect(DroneGitBundleSyncError.corruptBundle.wireErrorCode == DroneWireErrorCode.bundleApplyFailed)

        let packCorruptRequest = DroneToolSyncRequest(
            workspaceId: workspaceId,
            bundle: packCorrupted,
            tip: tip2,
            baseRef: tip1,
            compression: .none,
            bundleSHA256: DroneGitBundleSyncValidation.sha256Hex(packCorrupted)
        )
        let packError = await expectSyncError {
            try await engine.sync(packCorruptRequest)
        }
        #expect(packError?.wireErrorCode == DroneWireErrorCode.bundleApplyFailed)
        #expect(packError?.isRetryable == false)
        #expect(packError?.errorBody == DroneErrorBody(code: "bundle_apply_failed", retryable: false))
        if case .bundleApplyFailed = packError {
            // Expected error case.
        } else {
            Issue.record("Expected .bundleApplyFailed for corrupted pack payload, got \(String(describing: packError))")
        }

        // Case B: Flip 1 byte in the trailing pack checksum while keeping original bundleSHA256.
        var trailerCorrupted = deltaBundle.wireBundleData
        trailerCorrupted[trailerCorrupted.endIndex - 1] ^= 0x01
        let checksumMismatchRequest = DroneToolSyncRequest(
            workspaceId: workspaceId,
            bundle: trailerCorrupted,
            tip: tip2,
            baseRef: tip1,
            compression: .none,
            bundleSHA256: deltaBundle.wireBundleSHA256
        )
        let checksumError = await expectSyncError {
            try await engine.sync(checksumMismatchRequest)
        }
        #expect(checksumError?.wireErrorCode == DroneWireErrorCode.bundleApplyFailed)
        #expect(checksumError?.isRetryable == false)

        // Verify working tree and sync record remain 100% unchanged at previous tip.
        let unchangedRecord = try #require(await engine.syncedRecord(for: workspaceId))
        #expect(unchangedRecord == initialRecord)
        #expect(try fixture.gitOutput(in: unchangedRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip1)
        for (relativePath, expectedContent) in initialFiles {
            let actual = try String(
                contentsOf: unchangedRecord.worktreeURL.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            #expect(actual == expectedContent)
        }

        // Verify engine released the sync lock and accepts the clean delta bundle afterwards.
        let recovered = try await engine.sync(deltaBundle.makeSyncRequest())
        #expect(recovered.tip == tip2)
        #expect(
            try String(contentsOf: unchangedRecord.worktreeURL.appendingPathComponent("one.txt"), encoding: .utf8)
                == "modified-one\n"
        )
    }

    // MARK: - Tip Mismatch Rejected Before Fetching

    @Test func tipMismatchRejectedBeforeFetchingAndLeavesTreeUnchanged() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let initialFiles: [String: String] = [
            "a.txt": "a-v1\n",
            "b.txt": "b-v1\n",
            "c.txt": "c-v1\n",
        ]
        let tip1 = try fixture.createInitialRepo(files: initialFiles)
        let wrongInitialTip = BundleSyncFixture.differentValidSHA(from: tip1)
        let workspaceId = "ws-tip-mismatch"

        let builder = DroneGitBundleBuilder()
        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)

        let fullBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )

        // Pilot-side helper rejects mismatched tip.
        #expect(throws: DroneGitBundleSyncError.tipMismatch(expected: wrongInitialTip, actual: tip1)) {
            _ = try builder.verifyTipMatches(expectedTip: wrongInitialTip, bundleData: fullBundle.wireBundleData)
        }
        #expect(
            DroneGitBundleSyncError.tipMismatch(expected: wrongInitialTip, actual: tip1).wireErrorCode
                == DroneWireErrorCode.tipMismatch
        )

        // Initial sync advertising wrong tip must reject BEFORE creating mirror or worktree.
        let initialMismatchRequest = DroneToolSyncRequest(
            workspaceId: workspaceId,
            bundle: fullBundle.wireBundleData,
            tip: wrongInitialTip,
            compression: .none,
            bundleSHA256: fullBundle.wireBundleSHA256
        )
        let initialError = await expectSyncError {
            try await engine.sync(initialMismatchRequest)
        }
        #expect(initialError == .tipMismatch(expected: wrongInitialTip, actual: tip1))
        #expect(initialError?.wireErrorCode == DroneWireErrorCode.tipMismatch)
        #expect(initialError?.isRetryable == false)
        #expect(initialError?.errorBody == DroneErrorBody(code: "tip_mismatch", retryable: false))
        #expect(await !engine.isSynced(workspaceId: workspaceId))
        #expect(!FileManager.default.fileExists(atPath: try engine.mirrorURL(for: workspaceId).path))
        #expect(!FileManager.default.fileExists(atPath: try engine.worktreeURL(for: workspaceId).path))

        // Sync tip1 cleanly, then test incremental tip mismatch.
        _ = try await engine.sync(fullBundle.makeSyncRequest())
        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: tip1)
        let initialRecord = try #require(await engine.syncedRecord(for: workspaceId))

        let tip2 = try fixture.commitFileChange(
            relativePath: "a.txt",
            content: Data("a-v2\n".utf8),
            message: "advance to tip2"
        )
        let deltaBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )
        let wrongDeltaTip = BundleSyncFixture.differentValidSHA(from: tip2)

        let deltaMismatchRequest = DroneToolSyncRequest(
            workspaceId: workspaceId,
            bundle: deltaBundle.wireBundleData,
            tip: wrongDeltaTip,
            baseRef: tip1,
            compression: .none,
            bundleSHA256: deltaBundle.wireBundleSHA256
        )
        let incrementalError = await expectSyncError {
            try await engine.sync(deltaMismatchRequest)
        }
        #expect(incrementalError == .tipMismatch(expected: wrongDeltaTip, actual: tip2))
        #expect(incrementalError?.wireErrorCode == DroneWireErrorCode.tipMismatch)

        // Confirm rejection happened BEFORE fetching: tip2 commit object must not exist in mirror.git.
        let catFile = try fixture.runGit(
            gitDir: initialRecord.mirrorURL,
            arguments: ["cat-file", "-e", "\(tip2)^{commit}"]
        )
        #expect(catFile.exitCode != 0)

        // Working tree and synced record remain completely unchanged at tip1.
        #expect(await engine.syncedRecord(for: workspaceId) == initialRecord)
        #expect(try fixture.gitOutput(in: initialRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip1)
        for (relativePath, expectedContent) in initialFiles {
            let actual = try String(
                contentsOf: initialRecord.worktreeURL.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            #expect(actual == expectedContent)
        }
    }

    // MARK: - Smoke #5: Workspace Locked During Active Job + Auto-Retry

    @Test func smoke5ActiveJobLocksWorkspaceAndAutoRetrySucceedsAfterCompletion() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let tip1 = try fixture.createInitialRepo(files: [
            "main.swift": "let version = 1\n",
            "lib.swift": "func helper() {}\n",
            "README.md": "# Repo\n",
        ])
        let workspaceId = "ws-smoke5-lock"

        let gate = DroneMachineLockGate(retryAfterMs: 750)
        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot, lockGate: gate)
        let builder = DroneGitBundleBuilder()

        let fullBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )
        _ = try await engine.sync(fullBundle.makeSyncRequest())
        try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: workspaceId, tip: tip1)
        let initialRecord = try #require(await engine.syncedRecord(for: workspaceId))

        let tip2 = try fixture.commitFileChange(
            relativePath: "main.swift",
            content: Data("let version = 2\n".utf8),
            message: "bump version to 2"
        )
        let deltaBundle = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .none).preparedBundle
        )

        // Hold workspace with an active job.
        try await gate.beginJob(jobId: "job-build-42", workspaceId: workspaceId)
        #expect(await gate.status == .busy)
        #expect(await gate.activeJobId == "job-build-42")
        #expect(await gate.lockedWorkspaceId == workspaceId)

        let lockedError = await expectSyncError {
            try await engine.sync(deltaBundle.makeSyncRequest())
        }
        #expect(lockedError == .workspaceLocked(workspaceId: workspaceId, retryAfterMs: 750, activeJobId: "job-build-42"))
        #expect(lockedError?.wireErrorCode == DroneWireErrorCode.workspaceLocked)
        #expect(lockedError?.isRetryable == true)
        #expect(lockedError?.retryAfterMs == 750)
        #expect(lockedError?.errorBody == DroneErrorBody(code: "workspace_locked", retryable: true, retryAfterMs: 750))
        #expect(try fixture.gitOutput(in: initialRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip1)

        // Auto-retry backs off while locked, then succeeds immediately when job finishes.
        let retryRecorder = RetryRecorder()
        let policy = DroneWorkspaceLockRetryPolicy(
            maxAttempts: 5,
            initialDelayMs: 500,
            maxDelayMs: 1_500,
            backoffMultiplier: 1.5
        )
        let synced = try await engine.syncWithAutoRetry(
            deltaBundle.makeSyncRequest(),
            policy: policy,
            sleep: { _ in
                let count = await retryRecorder.count
                if count >= 2 {
                    await gate.finishJob(jobId: "job-build-42")
                }
            },
            onRetry: { attempt, delayMs in
                await retryRecorder.record(attempt: attempt, delayMs: delayMs)
            }
        )
        #expect(synced == DroneToolSyncResult(status: "ok", tip: tip2, objectCount: deltaBundle.objectCount))
        let recordedRetries = await retryRecorder.snapshot()
        #expect(recordedRetries == [
            RetryEvent(attempt: 1, delayMs: 750),
            RetryEvent(attempt: 2, delayMs: 750),
        ])
        #expect(await gate.status == .idle)
        #expect(await gate.activeJobId == nil)
        #expect(await gate.lockedWorkspaceId == nil)
        #expect(try fixture.gitOutput(in: initialRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip2)
        #expect(
            try String(contentsOf: initialRecord.worktreeURL.appendingPathComponent("main.swift"), encoding: .utf8)
                == "let version = 2\n"
        )

        // Exhausting retry budget while a job stays active returns workspace_locked.
        try await gate.beginJob(jobId: "job-stuck-99", workspaceId: workspaceId)
        let exhaustedRecorder = RetryRecorder()
        let exhaustedError = await expectSyncError {
            try await engine.syncWithAutoRetry(
                deltaBundle.makeSyncRequest(),
                policy: DroneWorkspaceLockRetryPolicy(maxAttempts: 2, initialDelayMs: 500, maxDelayMs: 1_000),
                sleep: { _ in },
                onRetry: { attempt, delayMs in
                    await exhaustedRecorder.record(attempt: attempt, delayMs: delayMs)
                }
            )
        }
        #expect(exhaustedError == .workspaceLocked(workspaceId: workspaceId, retryAfterMs: 750, activeJobId: "job-stuck-99"))
        #expect(await exhaustedRecorder.snapshot() == [RetryEvent(attempt: 1, delayMs: 750)])
        await gate.finishJob(jobId: "job-stuck-99")

        // Non-retryable errors must not trigger any retries.
        let nonRetryRecorder = RetryRecorder()
        let wrongTip = BundleSyncFixture.differentValidSHA(from: tip2)
        let nonRetryError = await expectSyncError {
            try await engine.syncWithAutoRetry(
                DroneToolSyncRequest(
                    workspaceId: workspaceId,
                    bundle: deltaBundle.wireBundleData,
                    tip: wrongTip,
                    baseRef: tip1,
                    compression: .none
                ),
                policy: policy,
                sleep: { _ in },
                onRetry: { attempt, delayMs in
                    await nonRetryRecorder.record(attempt: attempt, delayMs: delayMs)
                }
            )
        }
        #expect(nonRetryError == .tipMismatch(expected: wrongTip, actual: tip2))
        #expect(await nonRetryRecorder.snapshot().isEmpty)
    }

    // MARK: - Job Ordering Gate (`sync_required`)

    @Test func jobOrderingGateRejectsUnsyncedWorkspaceAndAcceptsAfterToolSync() async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let tip = try fixture.createInitialRepo(files: [
            "alpha.txt": "synced alpha payload\n",
            "beta.txt": "synced beta payload\n",
            "gamma.txt": "synced gamma payload\n",
        ])
        let workspaceUUID = UUID()
        let workspaceId = "ws-ordering-gate"

        let syncEngine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)
        let createBody = DroneCreateBody(
            workspaceID: workspaceUUID,
            environment: [:],
            columns: 120,
            rows: 40,
            workspaceKey: workspaceId
        )

        // 1. Direct sync engine gate rejects DroneCreateBody before toolSync.
        #expect(await !syncEngine.isSynced(workspaceId: workspaceId))
        let gateError = await expectSyncError {
            try await syncEngine.requireSynced(for: createBody)
        }
        #expect(gateError == .syncRequired(workspaceId: workspaceId))
        #expect(gateError?.wireErrorCode == DroneWireErrorCode.syncRequired)
        #expect(gateError?.isRetryable == false)
        #expect(gateError?.errorBody == DroneErrorBody(code: "sync_required", retryable: false))

        // 2. DroneJobEngine + DroneJobToolEngine rejects job create before toolSync.
        let jobStateURL = fixture.root.appendingPathComponent("job-state", isDirectory: true)
        let registry = try DroneWorkspaceRegistry(workspaces: [:])
        let jobEngine = try DroneJobEngine(stateURL: jobStateURL, workspaces: registry)
        let toolEngine = DroneJobToolEngine(jobs: jobEngine, syncEngine: syncEngine)

        let controllerID = UUID()
        let unsyncedCreate = DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: "job-before-sync-0001",
            request: DroneJobRequest(
                workspaceID: workspaceUUID,
                operation: .readFile(DroneReadFileOperation(relativePath: "alpha.txt")),
                workspaceKey: workspaceId
            )
        )
        #expect(throws: DroneJobError.syncRequired) {
            _ = try jobEngine.createJob(unsyncedCreate)
        }
        #expect(DroneJobError.syncRequired.wireErrorBody == DroneErrorBody(code: "sync_required", retryable: false))

        // Perform toolSync through DroneJobToolEngine.
        let builder = DroneGitBundleBuilder()
        let prepared = try #require(
            try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: workspaceId, compression: .lzfse).preparedBundle
        )
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: controllerID,
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: workspaceUUID,
            expiresAt: Date().timeIntervalSince1970 + 300
        )
        let context = DroneToolRequestContext(
            lease: lease,
            requestID: UUID(),
            idempotencyKey: "tool-sync-ordering-0001"
        )
        let chunks = try prepared.makeSyncRequest().chunked(maxChunkBytes: 128, transferId: UUID())
        let final = try #require(chunks.last)
        let transferID = try #require(final.transferId)
        #expect(chunks.count > 1)
        _ = try await toolEngine.syncChunk(chunks[0], context: context, windowed: true)
        let otherTransfer = DroneToolRequestContext(lease: lease, requestID: UUID(), idempotencyKey: "different-sync-transfer")
        await #expect(throws: DroneProtocolError.unauthorized) {
            try await syncEngine.cancelWindowedTransfer(transferID, context: otherTransfer)
        }
        _ = try await toolEngine.syncChunk(chunks[0], context: context, windowed: true)
        try await syncEngine.cancelWindowedTransfer(transferID, context: context)
        // Reopening immediately requires the cancellation to release the workspace lock.

        for chunk in chunks.dropLast() {
            _ = try await toolEngine.syncChunk(chunk, context: context, windowed: true)
        }
        async let firstCommit = toolEngine.syncChunk(final, context: context, windowed: true)
        async let retry = toolEngine.syncChunk(final, context: context, windowed: true)
        let (response, replay) = try await (firstCommit, retry)
        #expect(response == replay)
        guard case let .completed(syncResult) = response else {
            Issue.record("Expected a committed workspace")
            return
        }
        #expect(syncResult.tip == tip)
        let later = try await toolEngine.syncChunk(final, context: context, windowed: true)
        #expect(later == response)

        // Immediately after toolSync succeeds, both requireSynced and job create succeed.
        let syncedRecord = try await syncEngine.requireSynced(for: createBody)
        #expect(syncedRecord.tip == tip)
        #expect(syncedRecord.workspaceId == workspaceId)

        let acceptedCreate = DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: "job-after-sync-0002",
            request: DroneJobRequest(
                workspaceID: workspaceUUID,
                operation: .readFile(DroneReadFileOperation(relativePath: "alpha.txt")),
                workspaceKey: workspaceId
            )
        )
        let createdSnapshot = try jobEngine.createJob(acceptedCreate)
        let completed = try await waitForJobCompletion(
            jobEngine: jobEngine,
            jobID: createdSnapshot.id,
            controllerID: controllerID
        )
        #expect(completed.state == .completed)
        #expect(completed.result == .file(Data("synced alpha payload\n".utf8)))

        // Invalidating sync restores the sync_required gate.
        await syncEngine.invalidateSync(workspaceId: workspaceId)
        let postInvalidationError = await expectSyncError {
            try await syncEngine.requireSynced(for: createBody)
        }
        #expect(postInvalidationError == .syncRequired(workspaceId: workspaceId))

        _ = await jobEngine.shutdown()
    }

    // MARK: - Zstd Compression Round-Trip vs Uncompressed

    @Test func zstdCompressionRoundTripMatchesUncompressedAndSupportsDeltaAndChunking() async throws {
        _ = try #require(
            DroneZstdCodec.locateExecutable(),
            "zstd executable is required to verify zstd bundle compression round-trip"
        )

        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        // Policy check: local -> .none, tailnet/remote -> .zstd.
        #expect(DroneBundleCompressionPolicy.compression(for: .local) == .none)
        #expect(DroneBundleCompressionPolicy.compression(for: .tailnet) == .zstd)
        #expect(DroneBundleCompressionPolicy.compression(for: .remote) == .zstd)

        let repetitiveText = String(repeating: "struct DroneFleetSyncSample { let value = 42 }\n", count: 400)
        let files: [String: String] = [
            "FileA.swift": repetitiveText,
            "FileB.swift": String(repeating: "let greeting = \"hello-drone\"\n", count: 300),
            "README.md": "# Zstd Round-Trip Fixture\n",
        ]
        let tip1 = try fixture.createInitialRepo(files: files)

        let planner = DroneGitBundleSyncPlanner(chunker: DroneSyncChunker(maxChunkBytes: 512))
        let uncompressedPlan = try planner.planSync(
            repoURL: fixture.pilotRepo,
            workspaceId: "ws-none",
            linkClass: .local
        )
        let compressedPlan = try planner.planSync(
            repoURL: fixture.pilotRepo,
            workspaceId: "ws-zstd",
            linkClass: .tailnet
        )
        let noneBundle = try #require(uncompressedPlan.preparedBundle)
        let zstdBundle = try #require(compressedPlan.preparedBundle)

        #expect(noneBundle.compression == .none)
        #expect(zstdBundle.compression == .zstd)
        #expect(noneBundle.tip == tip1)
        #expect(zstdBundle.tip == tip1)
        #expect(noneBundle.objectCount == zstdBundle.objectCount)
        #expect(noneBundle.rawBundleByteCount == noneBundle.wireBundleData.count)
        #expect(zstdBundle.rawBundleByteCount == noneBundle.rawBundleByteCount)

        // Verify wire headers and compression ratio.
        try DroneGitBundleHeader.verifyWireBundleHeader(noneBundle.wireBundleData, compression: .none)
        try DroneGitBundleHeader.verifyWireBundleHeader(zstdBundle.wireBundleData, compression: .zstd)
        #expect(Array(zstdBundle.wireBundleData.prefix(4)) == DroneGitBundleHeader.zstdMagic)
        #expect(zstdBundle.wireBundleData.count < noneBundle.wireBundleData.count)

        // Direct codec round-trip and tip inspection on zstd-compressed payload.
        let codec = DroneZstdCodec()
        let directCompressed = try codec.compress(noneBundle.wireBundleData)
        let directDecompressed = try codec.decompress(directCompressed)
        #expect(directDecompressed == noneBundle.wireBundleData)

        let decompressedBundle = try planner.decompressBundleIfNeeded(zstdBundle.wireBundleData, compression: .zstd)
        let decompressedHeader = try DroneGitBundleHeader.verifyBundleIntegrity(decompressedBundle)
        #expect(decompressedHeader.headTip == tip1)
        #expect(Int(decompressedHeader.packObjectCount) == zstdBundle.objectCount)
        #expect(try planner.inspectBundleTip(bundleData: zstdBundle.wireBundleData, compression: .zstd) == tip1)

        // Verify binary protocol envelope round-trip preserves compression flags (.none vs .zstd).
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: UUID(),
            expiresAt: Date().timeIntervalSince1970 + 300
        )
        for prepared in [noneBundle, zstdBundle] {
            let envelope = DroneEnvelope(
                kind: .toolSync,
                requestID: UUID(),
                lease: lease,
                idempotencyKey: "binary-codec-sync-0001",
                body: .toolSync(prepared.makeSyncRequest())
            )
            let encoded = try DroneProtocolCodec.encodeNegotiated(envelope, allowBinary: true)
            let decoded = try DroneProtocolCodec.decodeNegotiated(encoded, allowBinary: true)
            #expect(decoded == envelope)
        }

        // Apply uncompressed bundle directly and zstd bundle via multi-chunk transfer on Drone.
        let engine = try DroneWorkspaceSyncEngine(workspacesRoot: fixture.workspacesRoot)
        let noneResult = try await engine.sync(noneBundle.makeSyncRequest())
        #expect(noneResult.tip == tip1)

        let zstdChunks = try planner.prepareChunks(for: zstdBundle)
        #expect(zstdChunks.count > 1)
        var zstdResult: DroneToolSyncResult?
        let owner = UUID()
        let workspaceLease = UUID()
        let transferKey = "fixture-windowed-bundle"
        var order = Array(zstdChunks.indices)
        if order.count >= 4 { order.swapAt(1, 2) }
        for index in order {
            var chunk = zstdChunks[index]
            chunk.windowed = true
            if index == 0 {
                let wire = DroneEnvelope(kind: .toolSync, requestID: UUID(), lease: lease, idempotencyKey: transferKey, body: .toolSync(chunk))
                let frame = try DroneProtocolCodec.encodeNegotiated(wire, allowBinary: true)
                #expect(try DroneProtocolCodec.decodeNegotiated(frame, allowBinary: true) == wire)
            }
            switch try await engine.receiveChunk(chunk, owner: owner, leaseWorkspace: workspaceLease, key: transferKey) {
            case .chunkAck(let ack):
                #expect(!chunk.isFinalChunk)
                #expect(ack.chunkIndex == chunk.chunkIndex)
                if index == 0 {
                    await #expect(throws: DroneWorkspaceSyncError.self) {
                        try await engine.receiveChunk(zstdChunks[1], owner: UUID(), leaseWorkspace: workspaceLease, key: transferKey)
                    }
                    guard case .chunkAck(let duplicate) = try await engine.receiveChunk(chunk, owner: owner, leaseWorkspace: workspaceLease, key: transferKey)
                    else { Issue.record("Duplicate open did not return its existing receipt"); return }
                    #expect(duplicate.receivedBytes == ack.receivedBytes)
                }
            case .completed(let result):
                #expect(chunk.isFinalChunk)
                zstdResult = result
            }
        }
        #expect(zstdResult == DroneToolSyncResult(status: "ok", tip: tip1, objectCount: zstdBundle.objectCount))

        let noneRecord = try #require(await engine.syncedRecord(for: "ws-none"))
        let zstdRecord = try #require(await engine.syncedRecord(for: "ws-zstd"))
        #expect(try fixture.gitOutput(in: noneRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip1)
        #expect(try fixture.gitOutput(in: zstdRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip1)
        for (relativePath, expectedContent) in files {
            #expect(try String(contentsOf: noneRecord.worktreeURL.appendingPathComponent(relativePath), encoding: .utf8) == expectedContent)
            #expect(try String(contentsOf: zstdRecord.worktreeURL.appendingPathComponent(relativePath), encoding: .utf8) == expectedContent)
        }

        // Incremental delta sync with zstd compression.
        try planner.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: "ws-zstd", tip: tip1)
        let updatedReadme = "# Zstd Delta Updated\n"
        let tip2 = try fixture.commitFileChange(
            relativePath: "README.md",
            content: Data(updatedReadme.utf8),
            message: "zstd delta update"
        )
        let deltaZstd = try #require(
            try planner.planSync(repoURL: fixture.pilotRepo, workspaceId: "ws-zstd", linkClass: .remote).preparedBundle
        )
        #expect(deltaZstd.isDelta)
        #expect(deltaZstd.compression == .zstd)
        #expect(deltaZstd.baseRef == tip1)

        let deltaResult = try await engine.sync(deltaZstd.makeSyncRequest())
        #expect(deltaResult.tip == tip2)
        #expect(
            try String(contentsOf: zstdRecord.worktreeURL.appendingPathComponent("README.md"), encoding: .utf8)
                == updatedReadme
        )

        // Corrupting 1 byte inside a zstd stream fails with bundle_apply_failed and leaves worktree untouched.
        var corruptZstd = deltaZstd.wireBundleData
        corruptZstd[corruptZstd.endIndex - 1] ^= 0xFF
        let corruptZstdError = await expectSyncError {
            try await engine.sync(DroneToolSyncRequest(
                workspaceId: "ws-zstd",
                bundle: corruptZstd,
                tip: tip2,
                baseRef: tip1,
                compression: .zstd,
                bundleSHA256: DroneGitBundleSyncValidation.sha256Hex(corruptZstd)
            ))
        }
        #expect(corruptZstdError?.wireErrorCode == DroneWireErrorCode.bundleApplyFailed)
        #expect(try fixture.gitOutput(in: zstdRecord.worktreeURL, arguments: ["rev-parse", "HEAD"]) == tip2)
    }

    // MARK: - Adversarial Inputs Rejected Before Spawning Git

    @Test(arguments: [
        "../escape",
        "--option",
        "-rf",
        "",
        ".hidden",
        "foo/bar",
        "a..b",
        "ws with space",
        "ws\0null",
        String(repeating: "a", count: DroneLimits.maxWorkspaceIdBytes + 1),
    ])
    func adversarialWorkspaceIdsRejectedBeforeSpawningGit(badWorkspaceId: String) async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let spy = try fixture.makeGitSpawnCanary()
        let engine = try DroneWorkspaceSyncEngine(
            workspacesRoot: fixture.workspacesRoot,
            configuration: DroneWorkspaceSyncConfiguration(gitExecutablePath: spy.executableURL.path)
        )
        let builder = DroneGitBundleBuilder(gitExecutableURL: spy.executableURL)
        let validTip = String(repeating: "a", count: 40)
        let dummyBundle = Data("# v2 git bundle\n".utf8)
        let request = DroneToolSyncRequest(
            workspaceId: badWorkspaceId,
            bundle: dummyBundle,
            tip: validTip,
            compression: .none
        )

        let syncError = await expectSyncError {
            try await engine.sync(request)
        }
        #expect(isInvalidRequest(syncError))

        let chunkError = await expectSyncError {
            try await engine.receiveChunk(request)
        }
        #expect(isInvalidRequest(chunkError))

        let requireError = await expectSyncError {
            try await engine.requireSynced(workspaceId: badWorkspaceId)
        }
        #expect(isInvalidRequest(requireError))

        #expect {
            _ = try engine.workspaceDirectory(for: badWorkspaceId)
        } throws: { error in
            isInvalidRequest(error as? DroneWorkspaceSyncError)
        }

        // Pilot-side builder rejects bad workspaceId before touching repo or spawning git.
        #expect(throws: DroneGitBundleSyncError.invalidWorkspaceId) {
            _ = try builder.buildSyncPlan(repoURL: fixture.pilotRepo, workspaceId: badWorkspaceId, compression: .none)
        }
        #expect(throws: DroneGitBundleSyncError.invalidWorkspaceId) {
            _ = try builder.resolveBaseRef(repoURL: fixture.pilotRepo, workspaceId: badWorkspaceId)
        }
        #expect(throws: DroneGitBundleSyncError.invalidWorkspaceId) {
            try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: badWorkspaceId, tip: validTip)
        }
        #expect(throws: DroneGitBundleSyncError.invalidWorkspaceId) {
            try builder.clearAckedSync(repoURL: fixture.pilotRepo, workspaceId: badWorkspaceId)
        }

        #expect(!spy.wasSpawned, "git must never be spawned for adversarial workspaceId '\(badWorkspaceId)'")
    }

    @Test(arguments: [
        "",
        "deadbeef",
        "HEAD",
        "--upload-pack=evil",
        "../escape",
        String(repeating: "g", count: 40),
        String(repeating: "a", count: 39),
        String(repeating: "a", count: 41),
        String(repeating: "a", count: 63),
        String(repeating: "a", count: 65),
    ])
    func malformedTipSHAsRejectedBeforeSpawningGit(badTip: String) async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let spy = try fixture.makeGitSpawnCanary()
        let engine = try DroneWorkspaceSyncEngine(
            workspacesRoot: fixture.workspacesRoot,
            configuration: DroneWorkspaceSyncConfiguration(gitExecutablePath: spy.executableURL.path)
        )
        let builder = DroneGitBundleBuilder(gitExecutableURL: spy.executableURL)
        let dummyBundle = Data("# v2 git bundle\n".utf8)
        let request = DroneToolSyncRequest(
            workspaceId: "valid-workspace",
            bundle: dummyBundle,
            tip: badTip,
            compression: .none
        )

        let syncError = await expectSyncError {
            try await engine.sync(request)
        }
        #expect(isInvalidRequest(syncError))

        let chunkError = await expectSyncError {
            try await engine.receiveChunk(request)
        }
        #expect(isInvalidRequest(chunkError))

        #expect(throws: DroneGitBundleSyncError.invalidSHA) {
            try builder.recordAckedSync(repoURL: fixture.pilotRepo, workspaceId: "valid-workspace", tip: badTip)
        }
        #expect(throws: DroneGitBundleSyncError.invalidSHA) {
            _ = try builder.verifyTipMatches(expectedTip: badTip, bundleData: dummyBundle)
        }

        #expect(!spy.wasSpawned, "git must never be spawned for malformed tip SHA '\(badTip)'")
    }

    @Test(arguments: [
        "--exec=evil",
        "-flag",
        "../escape",
        "/abs/ref",
        ".leading-dot",
        "refs/heads/main.lock",
        "refs/heads/a..b",
        "refs/heads/a@{0}",
        "refs/heads/bad ref",
    ])
    func adversarialBaseRefsRejectedBeforeSpawningGit(badBaseRef: String) async throws {
        let fixture = try BundleSyncFixture.make()
        defer { fixture.cleanup() }

        let spy = try fixture.makeGitSpawnCanary()
        let engine = try DroneWorkspaceSyncEngine(
            workspacesRoot: fixture.workspacesRoot,
            configuration: DroneWorkspaceSyncConfiguration(gitExecutablePath: spy.executableURL.path)
        )
        let request = DroneToolSyncRequest(
            workspaceId: "valid-workspace",
            bundle: Data("# v2 git bundle\n".utf8),
            tip: String(repeating: "b", count: 40),
            baseRef: badBaseRef,
            compression: .none
        )

        let syncError = await expectSyncError {
            try await engine.sync(request)
        }
        #expect(isInvalidRequest(syncError))

        let chunkError = await expectSyncError {
            try await engine.receiveChunk(request)
        }
        #expect(isInvalidRequest(chunkError))

        #expect(throws: DroneGitBundleSyncError.invalidBaseRef) {
            try DroneGitBundleSyncValidation.validateBaseRef(badBaseRef)
        }
        #expect(!spy.wasSpawned, "git must never be spawned for adversarial baseRef '\(badBaseRef)'")
    }

    @Test func pilotValidationRejectsLockSuffixesAndUppercaseSHAs() {
        #expect(!DroneGitBundleSyncValidation.isValidWorkspaceId("workspace."))
        #expect(!DroneGitBundleSyncValidation.isValidWorkspaceId("workspace.lock"))
        #expect(!DroneGitBundleSyncValidation.isValidSHA(String(repeating: "A", count: 40)))
        #expect(DroneGitBundleSyncValidation.isValidSHA(String(repeating: "a", count: 40)))
        #expect(DroneGitBundleSyncValidation.isValidSHA(String(repeating: "f", count: 64)))
    }

    // MARK: - Private Test Helpers

    private func expectSyncError<T>(
        _ operation: () async throws -> T
    ) async -> DroneWorkspaceSyncError? {
        do {
            _ = try await operation()
            Issue.record("Expected DroneWorkspaceSyncError to be thrown, but operation succeeded")
            return nil
        } catch let error as DroneWorkspaceSyncError {
            return error
        } catch {
            Issue.record("Expected DroneWorkspaceSyncError, got \(error)")
            return nil
        }
    }

    private func isInvalidRequest(_ error: DroneWorkspaceSyncError?) -> Bool {
        if case .invalidRequest = error { return true }
        return false
    }

    private func waitForJobCompletion(
        jobEngine: DroneJobEngine,
        jobID: DroneJobID,
        controllerID: UUID
    ) async throws -> DroneJobSnapshot {
        let deadline = ContinuousClock.now + .seconds(15)
        var snapshot = try jobEngine.snapshot(id: jobID, controllerID: controllerID)
        while !snapshot.state.isTerminal && ContinuousClock.now < deadline {
            await jobEngine.waitForChange(
                id: jobID,
                controllerID: controllerID,
                afterSequence: snapshot.latestSequence
            )
            snapshot = try jobEngine.snapshot(id: jobID, controllerID: controllerID)
        }
        return snapshot
    }
}

// MARK: - Retry Recorder

private struct RetryEvent: Equatable, Sendable {
    let attempt: Int
    let delayMs: Int
}

private actor RetryRecorder {
    private var events: [RetryEvent] = []

    var count: Int { events.count }

    func record(attempt: Int, delayMs: Int) {
        events.append(RetryEvent(attempt: attempt, delayMs: delayMs))
    }

    func snapshot() -> [RetryEvent] { events }
}

// MARK: - Temporary Git Fixture & Canary

private struct GitSpawnCanary: Sendable {
    let executableURL: URL
    let markerURL: URL

    var wasSpawned: Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }
}

private struct GitCommandResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

private struct BundleSyncFixture: Sendable {
    let root: URL
    let pilotRepo: URL
    let workspacesRoot: URL
    private let scratchRoot: URL

    static func make() throws -> BundleSyncFixture {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("drone-bundle-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = Darwin.chmod(root.path, 0o700)

        let pilotRepo = root.appendingPathComponent("pilot-repo", isDirectory: true)
        let workspacesRoot = root.appendingPathComponent("workspaces", isDirectory: true)
        let scratchRoot = root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        _ = Darwin.chmod(scratchRoot.path, 0o700)

        return BundleSyncFixture(
            root: root,
            pilotRepo: pilotRepo,
            workspacesRoot: workspacesRoot,
            scratchRoot: scratchRoot
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func createInitialRepo(files: [String: String]) throws -> String {
        let binaryFiles = files.mapValues { Data($0.utf8) }
        return try createInitialRepo(binaryFiles: binaryFiles)
    }

    func createInitialRepo(binaryFiles: [String: Data]) throws -> String {
        try FileManager.default.createDirectory(at: pilotRepo, withIntermediateDirectories: true)
        _ = try requireGit(in: pilotRepo, arguments: ["init", "--quiet", "-b", "main"])
        _ = try requireGit(in: pilotRepo, arguments: ["config", "user.name", "Drone Sync Test"])
        _ = try requireGit(in: pilotRepo, arguments: ["config", "user.email", "drone-sync-test@example.invalid"])

        for (relativePath, content) in binaryFiles.sorted(by: { $0.key < $1.key }) {
            let fileURL = pilotRepo.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: fileURL, options: .atomic)
        }
        _ = try requireGit(in: pilotRepo, arguments: ["add", "--all"])
        _ = try requireGit(in: pilotRepo, arguments: ["commit", "--quiet", "-m", "initial commit"])
        return try gitOutput(in: pilotRepo, arguments: ["rev-parse", "HEAD"])
    }

    func commitFileChange(relativePath: String, content: Data, message: String) throws -> String {
        let fileURL = pilotRepo.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: fileURL, options: .atomic)
        _ = try requireGit(in: pilotRepo, arguments: ["add", "--", relativePath])
        _ = try requireGit(in: pilotRepo, arguments: ["commit", "--quiet", "-m", message])
        return try gitOutput(in: pilotRepo, arguments: ["rev-parse", "HEAD"])
    }

    func makeGitSpawnCanary() throws -> GitSpawnCanary {
        let canaryDir = scratchRoot.appendingPathComponent("canary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: canaryDir, withIntermediateDirectories: true)
        let markerURL = canaryDir.appendingPathComponent("git-was-spawned")
        let scriptURL = canaryDir.appendingPathComponent("fake-git")
        let script = """
        #!/bin/sh
        touch "\(markerURL.path)"
        exit 99
        """
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        _ = Darwin.chmod(scriptURL.path, 0o755)
        try #require(FileManager.default.isExecutableFile(atPath: scriptURL.path))
        return GitSpawnCanary(executableURL: scriptURL, markerURL: markerURL)
    }

    func gitOutput(in directory: URL, arguments: [String]) throws -> String {
        let result = try requireGit(in: directory, arguments: arguments)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func gitOutput(gitDir: URL, arguments: [String]) throws -> String {
        let result = try requireGit(gitDir: gitDir, arguments: arguments)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func runGit(in directory: URL, arguments: [String]) throws -> GitCommandResult {
        try executeGit(prefixArguments: ["-C", directory.path], arguments: arguments)
    }

    func runGit(gitDir: URL, arguments: [String]) throws -> GitCommandResult {
        try executeGit(prefixArguments: ["--git-dir", gitDir.path], arguments: arguments)
    }

    static func differentValidSHA(from sha: String) -> String {
        let replacement = sha.first == "a" ? "b" : "a"
        return replacement + sha.dropFirst()
    }

    static func deterministicIncompressibleData(byteCount: Int, seed: UInt64) -> Data {
        var output = Data()
        output.reserveCapacity(byteCount)
        var counter: UInt64 = 0
        while output.count < byteCount {
            var input = Data()
            var seedLE = seed.littleEndian
            var counterLE = counter.littleEndian
            withUnsafeBytes(of: &seedLE) { input.append(contentsOf: $0) }
            withUnsafeBytes(of: &counterLE) { input.append(contentsOf: $0) }
            let digest = SHA256.hash(data: input)
            let remaining = byteCount - output.count
            output.append(contentsOf: digest.prefix(remaining))
            counter += 1
        }
        return output
    }

    private func requireGit(in directory: URL, arguments: [String]) throws -> GitCommandResult {
        let result = try runGit(in: directory, arguments: arguments)
        try #require(
            result.exitCode == 0,
            "git \(arguments.joined(separator: " ")) failed (\(result.exitCode)): \(result.stderr)"
        )
        return result
    }

    private func requireGit(gitDir: URL, arguments: [String]) throws -> GitCommandResult {
        let result = try runGit(gitDir: gitDir, arguments: arguments)
        try #require(
            result.exitCode == 0,
            "git --git-dir \(arguments.joined(separator: " ")) failed (\(result.exitCode)): \(result.stderr)"
        )
        return result
    }

    private func executeGit(prefixArguments: [String], arguments: [String]) throws -> GitCommandResult {
        let callID = UUID().uuidString
        let stdoutURL = scratchRoot.appendingPathComponent("git-out-\(callID)")
        let stderrURL = scratchRoot.appendingPathComponent("git-err-\(callID)")
        FileManager.default.createFile(atPath: stdoutURL.path, contents: Data())
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        defer {
            try? FileManager.default.removeItem(at: stdoutURL)
            try? FileManager.default.removeItem(at: stderrURL)
        }

        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = prefixArguments + ["-c", "core.hooksPath=/dev/null"] + arguments
        process.environment = [
            "HOME": root.path,
            "LC_ALL": "C",
            "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/true",
            "GIT_SSH_COMMAND": "/usr/bin/false",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        try process.run()
        process.waitUntilExit()
        try stdoutHandle.close()
        try stderrHandle.close()

        let stdout = String(decoding: try Data(contentsOf: stdoutURL), as: UTF8.self)
        let stderr = String(decoding: try Data(contentsOf: stderrURL), as: UTF8.self)
        return GitCommandResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}
