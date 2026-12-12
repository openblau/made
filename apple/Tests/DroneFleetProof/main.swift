import Foundation

@main
enum DroneFleetProof {
    static let workspace = "fleet-proof"

    static func main() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let repo = root.appendingPathComponent("pilot")
        let builder = DroneGitBundleBuilder()
        let gate = DroneMachineLockGate()
        let worker = try DroneWorkspaceSyncEngine(
            workspacesRoot: root.appendingPathComponent("workspaces"), lockGate: gate
        )
        guard case let .sync(full) = try builder.buildSyncPlan(
            repoURL: repo, workspaceId: workspace, compression: .none
        ), !full.isDelta else { fatalError("Expected an initial full bundle") }
        let chunks = try full.makeChunkedSyncRequests(maxChunkBytes: 128)
        precondition(chunks.count > 1)
        for chunk in chunks {
            switch try await worker.receiveChunk(chunk) {
            case .chunkAck(let ack):
                precondition(!chunk.isFinalChunk && ack.chunkIndex == chunk.chunkIndex)
            case .completed(let result):
                precondition(chunk.isFinalChunk && result.tip == full.tip)
            }
        }
        let first = try await worker.requireSynced(workspaceId: workspace)
        let file = first.worktreeURL.appendingPathComponent("one.txt")
        let initial = try String(contentsOf: file, encoding: .utf8)
        precondition(initial == "one\n" && first.tip == full.tip)
        try builder.recordAckedSync(repoURL: repo, workspaceId: workspace, tip: first.tip)
        try await checkHarvest(root: root, worktree: first.worktreeURL)

        try "changed\n".write(to: repo.appendingPathComponent("one.txt"), atomically: true, encoding: .utf8)
        let commit = try Process.run(URL(fileURLWithPath: "/usr/bin/git"), arguments: [
            "-C", repo.path, "commit", "-qam", "change one file"
        ])
        commit.waitUntilExit()
        precondition(commit.terminationStatus == 0)
        guard case let .sync(delta) = try builder.buildSyncPlan(
            repoURL: repo, workspaceId: workspace, compression: .none
        ), delta.baseRef == first.tip else { fatalError("Expected a delta from the acknowledged tip") }
        var corrupt = delta.wireBundleData
        corrupt[corrupt.count - 1] ^= 1
        do {
            _ = try await worker.sync(DroneToolSyncRequest(
                workspaceId: workspace, bundle: corrupt, tip: delta.tip, baseRef: delta.baseRef,
                bundleSHA256: delta.wireBundleSHA256
            ))
            fatalError("Accepted a corrupt bundle")
        } catch DroneWorkspaceSyncError.bundleApplyFailed {
            let unchanged = try await worker.requireSynced(workspaceId: workspace)
            let content = try String(contentsOf: file, encoding: .utf8)
            precondition(unchanged == first && content == initial)
        }

        try await gate.beginJob(jobId: "build", workspaceId: workspace)
        let synced = try await DroneWorkspaceSyncEngine.withAutoRetry(sleep: { _ in
            await gate.finishJob(jobId: "build")
        }) {
            try await worker.sync(delta.makeSyncRequest())
        }
        let updated = try String(contentsOf: file, encoding: .utf8)
        precondition(synced.tip == delta.tip && updated == "changed\n")
        precondition(!FileManager.default.fileExists(atPath: first.worktreeURL.appendingPathComponent("build.log").path))
        try checkScheduling()
        print("Drone fleet proof passed for bundle sync, corruption, retry, output scrubbing, harvest and drain.")
    }

    static func checkHarvest(root: URL, worktree: URL) async throws {
        var scrubber = DroneStreamingSecretScrubber(secretValues: ["fixture-secret"])
        var log = scrubber.scrubText("start\nkey=fixture-")
        log += scrubber.scrubText("secret\nfinish")
        log += scrubber.finishText()
        precondition(log == "start\nfinish")
        try log.write(to: worktree.appendingPathComponent("build.log"), atomically: true, encoding: .utf8)
        let manager = DroneHarvestManager(stagingRoot: root.appendingPathComponent("harvest"))
        let artifact = try await manager.harvest(
            workspaceRoot: worktree, workspaceId: workspace, jobId: "build", spec: .init(patterns: ["*.log"])
        )
        let archive = try await manager.readArchive(relativePath: artifact.archivePath)
        precondition(artifact.includedPaths == ["build.log"] && !archive.truncated)
        precondition(archive.data.count == artifact.byteCount && archive.data.range(of: Data(log.utf8)) != nil)
    }

    static func checkScheduling() throws {
        let local = DroneFleetNodeSnapshot(
            droneId: UUID(), hostname: "local.lan", benchmark: .init(latencyMs: 1, throughputMbps: 900)
        )
        let remote = DroneFleetNodeSnapshot(
            droneId: UUID(), hostname: "remote.ts.net", benchmark: .init(latencyMs: 30, throughputMbps: 100)
        )
        let scheduler = try DroneFleetScheduler(initialNodes: [remote, local])
        let work = DroneFleetWorkRequest(workspaceId: workspace)
        let decision = try scheduler.schedule(work)
        precondition(decision == .assign(droneId: local.droneId, hostname: local.hostname, compression: .none))
        let drain = try scheduler.rebalanceAfterDrain(drainingDroneId: local.droneId, interruptedRequests: [work])
        precondition(drain.reassigned == [
            DroneFleetAssignment(request: work, droneId: remote.droneId, hostname: remote.hostname, compression: .zstd)
        ])
    }
}
