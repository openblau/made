import CryptoKit
import Darwin
import Foundation

enum DroneHarvestDownload {
    struct Result: Sendable {
        let data: Data
        let digest: String
        let destination: URL?
    }

    /// Read at most four ranges ahead. Commit and hash pages in order, keeping
    /// both queued network data and the amount waiting for disk bounded.
    static func receive(_ artifact: DroneHarvestArtifact, client: DroneToolClient, chunkBytes: Int, destination: URL?,
                        onProgress: @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Result {
        let destination = destination?.standardizedFileURL
        let folder = destination?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".drone-harvest-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); try? FileManager.default.removeItem(at: temporary) }
        let total = artifact.byteCount
        var hash = SHA256()
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var requested = 0
            var written = 0
            var pending: [Int: Data] = [:]
            repeat {
                while requested < total, requested - written < 4 * chunkBytes {
                    let start = requested
                    let count = min(chunkBytes, total - start)
                    requested += count
                    group.addTask {
                        let bytes = try await page(of: artifact, client: client, start: start, count: count)
                        return (start, bytes)
                    }
                }
                if total == 0 {
                    let result = try await client.read(path: artifact.archivePath, maxBytes: 1, offset: 0)
                    guard result.data.isEmpty, !result.truncated else { throw DroneFleetOffloadError.harvestSizeMismatch(expected: 0, actual: max(1, result.data.count)) }
                    return
                }
                guard let (start, bytes) = try await group.next() else { throw DroneFleetOffloadError.unexpectedResponse }
                pending[start] = bytes
                while let next = pending.removeValue(forKey: written) {
                    try Task.checkCancellation()
                    try file.write(contentsOf: next)
                    hash.update(data: next)
                    written += next.count
                    onProgress(written, total)
                }
            } while written < total
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if let expected = artifact.sha256?.lowercased(), digest != expected {
            throw DroneFleetOffloadError.harvestChecksumMismatch(expected: expected, actual: digest)
        }
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        let mapped = total == 0 ? Data() : try Data(contentsOf: temporary, options: .alwaysMapped)
        if let destination, Darwin.rename(temporary.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Result(data: mapped, digest: digest, destination: destination)
    }

    private static func page(of artifact: DroneHarvestArtifact, client: DroneToolClient, start: Int, count: Int) async throws -> Data {
        var bytes = Data()
        repeat {
            try Task.checkCancellation()
            let position = start + bytes.count
            let response = try await client.read(path: artifact.archivePath, maxBytes: count - bytes.count, offset: UInt64(position))
            let end = position + response.data.count
            guard !response.data.isEmpty, response.truncated == (end < artifact.byteCount) else {
                throw DroneFleetOffloadError.harvestSizeMismatch(expected: artifact.byteCount, actual: end + (response.truncated ? 1 : 0))
            }
            bytes.append(response.data)
        } while bytes.count < count
        return bytes
    }
}
