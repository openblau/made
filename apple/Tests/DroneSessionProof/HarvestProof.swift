import CryptoKit
import Foundation

private struct PagedArchive: DroneToolTransport {
    let authenticatedControllerID = UUID()
    let authenticatedDroneID = UUID()
    let capabilities: Set<String> = ["tools.v1"]
    let contents: Data

    func perform(_ request: DroneEnvelope) async throws -> AsyncThrowingStream<DroneEnvelope, Error> {
        guard case .toolRead(let page) = request.body else { throw DroneToolClientError.unexpectedResponse }
        let start = Int(page.offset ?? 0)
        // Complete later ranges first and return short pages within each range.
        if start == 0 { try await Task.sleep(for: .milliseconds(25)) }
        let end = min(contents.count, start + min(page.maxBytes, 377))
        let bytes = start < end ? contents[start..<end] : Data()
        let response = DroneEnvelope(kind: .toolReadResult, requestID: request.requestID, lease: request.lease,
                                     idempotencyKey: request.idempotencyKey,
                                     body: .toolReadResult(.init(data: bytes, truncated: end < contents.count)))
        return AsyncThrowingStream { $0.yield(response); $0.finish() }
    }
}

extension DroneSessionProof {
    @MainActor static func harvestProof(store: DroneStore, root: URL) async throws {
        let contents = Data((0..<17_408).map { UInt8(truncatingIfNeeded: $0) })
        let transport = PagedArchive(contents: contents)
        let lease = DroneToolLease(id: UUID(), controllerID: transport.authenticatedControllerID, droneID: transport.authenticatedDroneID,
                                   jobID: DroneJobID(), workspaceID: DroneWorkspaceIDs.default, expiresAt: Date().timeIntervalSince1970 + 60)
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent("harvest")
        let destination = folder.appendingPathComponent("result.tar")
        func fetch(_ hash: String) async throws -> DroneFetchedHarvest {
            let artifact = DroneHarvestArtifact(jobId: "job-1", workspaceId: "workspace-1", archivePath: "artifacts/result.tar",
                                                includedPaths: [], byteCount: contents.count, sha256: hash)
            return try await store.fetchHarvestArchive(artifact, from: transport.authenticatedDroneID, lease: lease,
                                                       to: destination, chunkBytes: 2048, toolTransport: transport)
        }
        let result = try await fetch(digest)
        let published = try Data(contentsOf: destination)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        precondition(result.archiveData == contents && published == contents && result.sha256 == digest)
        precondition(attributes[.posixPermissions] as? Int == 0o600)
        let original = Data("previous release".utf8)
        try original.write(to: destination)
        do {
            _ = try await fetch(String(repeating: "0", count: 64))
            fatalError("Published a harvest with a mismatching digest")
        } catch DroneFleetOffloadError.harvestChecksumMismatch {}
        let task = Task { try await fetch(digest) }
        while DroneTransferCenter.shared.active.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        let transfer = DroneTransferCenter.shared.active.keys.first { $0.droneID == transport.authenticatedDroneID }!
        DroneTransferCenter.shared.cancel(transfer)
        do { _ = try await task.value; fatalError("Canceled harvest was published") } catch is CancellationError {}
        let retained = try Data(contentsOf: destination)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(retained == original && files == ["result.tar"] && DroneTransferCenter.shared.active.isEmpty)
    }
}
