import CryptoKit
import Darwin
import Foundation

enum DroneSyncFileSystem {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexDigest(_ digest: SHA256.Digest) -> String {
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Directory ownership or permissions unsafe.")
            }
            try setMode(0o700, for: url)
            return
        }
        guard errno == ENOENT else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not stat directory.")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try setMode(0o700, for: url)
        try ensurePrivateDirectory(url)
    }

    static func assertPrivateDirectory(_ url: URL, inside root: URL) throws {
        try assertContained(candidate: url, inside: root)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Target directory is not a safe local directory.")
        }
    }

    static func assertContained(candidate: URL, inside root: URL) throws {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard canonicalCandidate.path.hasPrefix(prefix) else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Path escapes workspaces root.")
        }
    }

    static func makeStagingDirectory(under stagingRoot: URL) throws -> URL {
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try setMode(0o700, for: directory)
        return directory
    }

    static func createEmptyPrivateFile(at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not create private temp file.")
        }
        Darwin.close(fd)
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not create private temp file.")
        }
        defer { Darwin.close(fd) }
        try writeAll(data, to: fd)
    }

    static func setMode(_ mode: mode_t, for url: URL) throws {
        guard Darwin.chmod(url.path, mode) == 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Failed updating file permissions.")
        }
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Write to temp file failed.")
                }
                offset += written
                remaining -= written
            }
        }
    }
}
