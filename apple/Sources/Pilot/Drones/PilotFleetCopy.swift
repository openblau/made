import Darwin
import Foundation

extension PilotFleetCoordinator {
    private static let maxCopyFiles = 4_096
    private static let maxCopyTotalBytes: Int64 = 2 * 1024 * 1024 * 1024
    nonisolated static let maxConcurrentFileCopies = 4

    private final class CopyProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let totalBytes: Int64
        private let totalInt: Int
        private let report: @Sendable (Int, Int) -> Void
        private var completedBytes: Int64 = 0
        private var inFlightBytes: [Int: Int64] = [:]

        init(totalBytes: Int64, totalInt: Int, report: @escaping @Sendable (Int, Int) -> Void) {
            self.totalBytes = totalBytes
            self.totalInt = totalInt
            self.report = report
        }

        func update(fileIndex: Int, sent: Int, limit: Int64) {
            let current: Int64 = lock.withLock {
                inFlightBytes[fileIndex] = min(max(0, Int64(sent)), limit)
                return completedBytes + inFlightBytes.values.reduce(Int64(0), +)
            }
            report(Int(min(Int64(Int.max), current)), totalInt)
        }

        func complete(fileIndex: Int, bytes: Int64) -> Int64 {
            let current: Int64 = lock.withLock {
                inFlightBytes.removeValue(forKey: fileIndex)
                completedBytes += bytes
                return completedBytes + inFlightBytes.values.reduce(Int64(0), +)
            }
            report(Int(min(Int64(Int.max), current)), totalInt)
            return current
        }
    }

    private struct LocalEntry: Sendable {
        let url: URL
        let relativePath: String
        let isDirectory: Bool
        let bytes: Int64
    }

    private struct RemoteEntry: Sendable {
        let remotePath: String
        let relativePath: String
        let isDirectory: Bool
        let bytes: Int64
    }

    func copy(
        fields: [String: DroneJSON], target: UUID?, emit: @escaping PilotFleetControlServer.ProgressEmitter
    ) async throws -> DroneJSON {
        guard let direction = fields["direction"]?.text, direction == "push" || direction == "pull",
              let source = fields["source"]?.text, let destination = fields["destination"]?.text else {
            throw fleetFailure("invalid_params", "Copy requires direction, source, and destination")
        }
        let recursive = fields["recursive"] == .bool(true)
        let wantsProgress = fields["progress"] == .bool(true)
        let workspace = fields["workspace"]?.text
        let host: UUID
        if let target {
            host = target
        } else if let smart = fleetStore.eligibleIdleNodes().first?.droneId ?? fleetStore.rankedFleetNodes().first?.droneId {
            host = smart
        } else {
            throw fleetFailure("not_found", "No connected Drone available")
        }
        let client = try remote(host)
        if direction == "push" {
            return try await pushCopy(
                localPath: source, remotePath: destination, workspace: workspace,
                recursive: recursive, wantsProgress: wantsProgress, host: host, client: client, emit: emit
            )
        }
        return try await pullCopy(
            remotePath: source, localPath: destination, workspace: workspace,
            recursive: recursive, wantsProgress: wantsProgress, host: host, client: client, emit: emit
        )
    }

    // MARK: - Local -> Drone (Push)

    private func pushCopy(
        localPath: String, remotePath: String, workspace: String?,
        recursive: Bool, wantsProgress: Bool, host: UUID, client: DroneRemoteTerminalClient,
        emit: @escaping PilotFleetControlServer.ProgressEmitter
    ) async throws -> DroneJSON {
        guard localPath.hasPrefix("/") else { throw fleetFailure("invalid_params", "Local source must be an absolute path") }
        let sourceURL = URL(fileURLWithPath: localPath).standardizedFileURL
        var srcStat = stat()
        guard lstat(sourceURL.path, &srcStat) == 0 else {
            throw fleetFailure("not_found", "Local source does not exist: \(sourceURL.path)")
        }
        let srcType = srcStat.st_mode & S_IFMT
        guard srcType == S_IFREG || srcType == S_IFDIR else {
            throw fleetFailure("unsafe_file", "Refusing to copy symlinks or special files")
        }
        let sourceIsDir = srcType == S_IFDIR
        if sourceIsDir && !recursive {
            throw fleetFailure("invalid_params", "Source is a directory; pass -r to copy directories recursively")
        }

        // Pre-flight remote inspection & file-vs-directory conflict check before transferring any bytes.
        let cleanRemote = Self.normalizeRemotePath(remotePath)
        let remoteInfo = try await inspectRemote(client, path: cleanRemote, workspace: workspace)
        let targetBase: String
        if sourceIsDir {
            if remoteInfo.exists && !remoteInfo.isDirectory {
                throw fleetFailure("conflict", "Cannot overwrite regular file '\(cleanRemote)' with directory")
            }
            if cleanRemote.isEmpty {
                targetBase = sourceURL.lastPathComponent
            } else if remoteInfo.exists && remoteInfo.isDirectory {
                targetBase = Self.joinRemote(cleanRemote, sourceURL.lastPathComponent)
            } else {
                targetBase = cleanRemote
            }
        } else {
            if cleanRemote.isEmpty {
                targetBase = sourceURL.lastPathComponent
            } else if remoteInfo.exists && remoteInfo.isDirectory {
                targetBase = Self.joinRemote(cleanRemote, sourceURL.lastPathComponent)
            } else {
                targetBase = cleanRemote
            }
        }

        let plan = try Self.collectLocalEntries(at: sourceURL, isDirectory: sourceIsDir)
        let totalBytes = plan.reduce(Int64(0)) { $0 + $1.bytes }
        guard totalBytes <= Self.maxCopyTotalBytes else {
            throw fleetFailure("resource_limit", "Copy exceeds 2 GiB transfer limit")
        }
        if sourceIsDir {
            // Check nested conflicts before transferring any file payload.
            let targetInfo = try await inspectRemote(client, path: targetBase, workspace: workspace)
            if targetInfo.exists && !targetInfo.isDirectory {
                throw fleetFailure("conflict", "Cannot overwrite regular file '\(targetBase)' with directory")
            }
            for entry in plan {
                let dest = Self.joinRemote(targetBase, entry.relativePath)
                let existing = try await inspectRemote(client, path: dest, workspace: workspace)
                if existing.exists && existing.isDirectory != entry.isDirectory {
                    throw fleetFailure("conflict", "File/directory type conflict at remote path '\(dest)'")
                }
            }
        }

        let transferID = DroneTransferCenter.ID(droneID: host)
        let totalInt = Int(min(Int64(Int.max), totalBytes))
        let fileCount = plan.count { !$0.isDirectory }
        let entries = plan
        let finalPath: String = try await DroneTransferCenter.shared.track(
            id: transferID, kind: .copy, root: sourceURL.path, total: totalInt
        ) { report in
            var completedBytes: Int64 = 0
            var lastEmitted = ContinuousClock.now - .seconds(1)
            func emitProgress(_ current: Int64) async {
                let clamped = Int(min(Int64(Int.max), current))
                report(clamped, totalInt)
                guard wantsProgress else { return }
                let now = ContinuousClock.now
                if now - lastEmitted >= .milliseconds(100) || current >= totalBytes {
                    lastEmitted = now
                    let pct = totalBytes > 0 ? Int(min(100, (current * 100) / totalBytes)) : 100
                    try? await emit(.object([
                        "phase": .string("progress"),
                        "sent": .integer(current),
                        "total": .integer(totalBytes),
                        "percent": .integer(Int64(pct)),
                    ]))
                }
            }
            if sourceIsDir {
                let rootPath = try await client.createWorkspaceDirectory(targetBase, workspace: workspace)
                for entry in entries where entry.isDirectory {
                    try Task.checkCancellation()
                    let remoteDest = Self.joinRemote(targetBase, entry.relativePath)
                    _ = try await client.createWorkspaceDirectory(remoteDest, workspace: workspace)
                }
                let fileEntries = entries.filter { !$0.isDirectory }
                let tracker = CopyProgressTracker(totalBytes: totalBytes, totalInt: totalInt, report: report)
                try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
                    var nextIndex = 0
                    func enqueueNext() {
                        guard nextIndex < fileEntries.count else { return }
                        let index = nextIndex
                        let entry = fileEntries[index]
                        nextIndex += 1
                        let remoteDest = Self.joinRemote(targetBase, entry.relativePath)
                        group.addTask {
                            try Task.checkCancellation()
                            _ = try await client.uploadWorkspaceFile(entry.url, to: remoteDest, workspace: workspace) { sent, _ in
                                tracker.update(fileIndex: index, sent: sent, limit: entry.bytes)
                            }
                            return (index, entry.bytes)
                        }
                    }
                    for _ in 0 ..< min(Self.maxConcurrentFileCopies, fileEntries.count) { enqueueNext() }
                    while let (index, bytes) = try await group.next() {
                        completedBytes = tracker.complete(fileIndex: index, bytes: bytes)
                        await emitProgress(completedBytes)
                        enqueueNext()
                    }
                }
                if fileEntries.isEmpty { await emitProgress(totalBytes) }
                return rootPath
            }
            let published = try await client.uploadWorkspaceFile(sourceURL, to: targetBase, workspace: workspace) { sent, _ in
                report(sent, totalInt)
            }
            completedBytes = totalBytes
            await emitProgress(completedBytes)
            return published
        }
        return .object([
            "phase": .string("done"),
            "direction": .string("push"),
            "destination": .string(finalPath),
            "files": .integer(Int64(fileCount)),
            "bytes": .integer(totalBytes),
        ])
    }

    // MARK: - Drone -> Local (Pull)

    private func pullCopy(
        remotePath: String, localPath: String, workspace: String?,
        recursive: Bool, wantsProgress: Bool, host: UUID, client: DroneRemoteTerminalClient,
        emit: @escaping PilotFleetControlServer.ProgressEmitter
    ) async throws -> DroneJSON {
        guard localPath.hasPrefix("/") else { throw fleetFailure("invalid_params", "Local destination must be an absolute path") }
        let cleanRemote = Self.normalizeRemotePath(remotePath)
        let remoteInfo = try await inspectRemote(client, path: cleanRemote, workspace: workspace)
        guard remoteInfo.exists else {
            throw fleetFailure("not_found", "Remote path does not exist: \(cleanRemote)")
        }
        if remoteInfo.isDirectory && !recursive {
            throw fleetFailure("invalid_params", "Remote source is a directory; pass -r to copy directories recursively")
        }

        let destURL = URL(fileURLWithPath: localPath).standardizedFileURL
        var dstStat = stat()
        let dstExists = lstat(destURL.path, &dstStat) == 0
        if dstExists {
            let dstType = dstStat.st_mode & S_IFMT
            guard dstType == S_IFREG || dstType == S_IFDIR else {
                throw fleetFailure("unsafe_file", "Refusing to overwrite symlink or special file")
            }
            if remoteInfo.isDirectory && dstType != S_IFDIR {
                throw fleetFailure("conflict", "Cannot overwrite regular file '\(destURL.path)' with directory")
            }
        }

        let targetURL: URL
        if dstExists && (dstStat.st_mode & S_IFMT) == S_IFDIR {
            let leaf = cleanRemote.split(separator: "/").last.map(String.init) ?? "workspace"
            targetURL = destURL.appendingPathComponent(leaf, isDirectory: remoteInfo.isDirectory)
        } else {
            targetURL = destURL
        }

        var plan: [RemoteEntry] = []
        if remoteInfo.isDirectory {
            try await collectRemoteEntries(
                client: client, workspace: workspace,
                remoteBase: cleanRemote, relativePrefix: "", into: &plan
            )
            // Pre-flight check against existing local files/dirs before writing any bytes.
            var targetStat = stat()
            if lstat(targetURL.path, &targetStat) == 0 && (targetStat.st_mode & S_IFMT) != S_IFDIR {
                throw fleetFailure("conflict", "Cannot overwrite regular file '\(targetURL.path)' with directory")
            }
            for entry in plan {
                let localDest = targetURL.appendingPathComponent(entry.relativePath)
                var existing = stat()
                if lstat(localDest.path, &existing) == 0 {
                    let kind = existing.st_mode & S_IFMT
                    guard kind == S_IFREG || kind == S_IFDIR else {
                        throw fleetFailure("unsafe_file", "Refusing to overwrite symlink or special file at '\(localDest.path)'")
                    }
                    if (kind == S_IFDIR) != entry.isDirectory {
                        throw fleetFailure("conflict", "File/directory type conflict at local path '\(localDest.path)'")
                    }
                }
            }
        } else {
            plan = [RemoteEntry(remotePath: cleanRemote, relativePath: "", isDirectory: false, bytes: remoteInfo.bytes)]
        }

        let totalBytes = plan.reduce(Int64(0)) { $0 + $1.bytes }
        guard totalBytes <= Self.maxCopyTotalBytes else {
            throw fleetFailure("resource_limit", "Copy exceeds 2 GiB transfer limit")
        }
        let transferID = DroneTransferCenter.ID(droneID: host)
        let totalInt = Int(min(Int64(Int.max), totalBytes))
        let fileCount = plan.count { !$0.isDirectory }
        let entries = plan
        try await DroneTransferCenter.shared.track(
            id: transferID, kind: .copy, root: targetURL.path, total: totalInt
        ) { report in
            var completedBytes: Int64 = 0
            var lastEmitted = ContinuousClock.now - .seconds(1)
            func emitProgress(_ current: Int64) async {
                let clamped = Int(min(Int64(Int.max), current))
                report(clamped, totalInt)
                guard wantsProgress else { return }
                let now = ContinuousClock.now
                if now - lastEmitted >= .milliseconds(100) || current >= totalBytes {
                    lastEmitted = now
                    let pct = totalBytes > 0 ? Int(min(100, (current * 100) / totalBytes)) : 100
                    try? await emit(.object([
                        "phase": .string("progress"),
                        "sent": .integer(current),
                        "total": .integer(totalBytes),
                        "percent": .integer(Int64(pct)),
                    ]))
                }
            }
            if remoteInfo.isDirectory {
                try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for entry in entries where entry.isDirectory {
                    try Task.checkCancellation()
                    let localDest = targetURL.appendingPathComponent(entry.relativePath)
                    try FileManager.default.createDirectory(at: localDest, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                }
                let fileEntries = entries.filter { !$0.isDirectory }
                let tracker = CopyProgressTracker(totalBytes: totalBytes, totalInt: totalInt, report: report)
                try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
                    var nextIndex = 0
                    func enqueueNext() {
                        guard nextIndex < fileEntries.count else { return }
                        let index = nextIndex
                        let entry = fileEntries[index]
                        nextIndex += 1
                        let localDest = targetURL.appendingPathComponent(entry.relativePath)
                        group.addTask {
                            try Task.checkCancellation()
                            _ = try await client.downloadWorkspaceFile(
                                entry.remotePath, to: localDest, workspace: workspace, expectedBytes: entry.bytes
                            ) { sent, _ in
                                tracker.update(fileIndex: index, sent: sent, limit: entry.bytes)
                            }
                            return (index, entry.bytes)
                        }
                    }
                    for _ in 0 ..< min(Self.maxConcurrentFileCopies, fileEntries.count) { enqueueNext() }
                    while let (index, bytes) = try await group.next() {
                        completedBytes = tracker.complete(fileIndex: index, bytes: bytes)
                        await emitProgress(completedBytes)
                        enqueueNext()
                    }
                }
                if fileEntries.isEmpty { await emitProgress(totalBytes) }
            } else {
                _ = try await client.downloadWorkspaceFile(
                    cleanRemote, to: targetURL, workspace: workspace, expectedBytes: remoteInfo.bytes
                ) { sent, _ in
                    report(sent, totalInt)
                }
                completedBytes = totalBytes
                await emitProgress(completedBytes)
            }
        }
        return .object([
            "phase": .string("done"),
            "direction": .string("pull"),
            "destination": .string(targetURL.path),
            "files": .integer(Int64(fileCount)),
            "bytes": .integer(totalBytes),
        ])
    }

    // MARK: - Helpers

    private func inspectRemote(
        _ client: DroneRemoteTerminalClient, path: String, workspace: String?
    ) async throws -> DroneRemoteWorkspaceInspection {
        do {
            return try await client.inspectWorkspacePath(path, workspace: workspace)
        } catch let error as DroneRemoteTerminalError {
            throw fleetFailure("remote_error", "Remote file check failed: \(error)")
        }
    }

    private func collectRemoteEntries(
        client: DroneRemoteTerminalClient, workspace: String?,
        remoteBase: String, relativePrefix: String, into result: inout [RemoteEntry]
    ) async throws {
        let currentRemote = relativePrefix.isEmpty ? remoteBase : Self.joinRemote(remoteBase, relativePrefix)
        let info = try await inspectRemote(client, path: currentRemote, workspace: workspace)
        guard info.isDirectory else { return }
        for name in info.entries ?? [] {
            try Task.checkCancellation()
            guard result.count < Self.maxCopyFiles else {
                throw fleetFailure("resource_limit", "Directory copy exceeds \(Self.maxCopyFiles) entries")
            }
            let rel = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            let childRemote = Self.joinRemote(remoteBase, rel)
            let childInfo = try await inspectRemote(client, path: childRemote, workspace: workspace)
            guard childInfo.exists else { continue }
            result.append(RemoteEntry(
                remotePath: childRemote, relativePath: rel,
                isDirectory: childInfo.isDirectory, bytes: childInfo.bytes
            ))
            if childInfo.isDirectory {
                try await collectRemoteEntries(
                    client: client, workspace: workspace,
                    remoteBase: remoteBase, relativePrefix: rel, into: &result
                )
            }
        }
    }

    private static func collectLocalEntries(at root: URL, isDirectory: Bool) throws -> [LocalEntry] {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else {
            throw DroneControlErrorEnvelope(code: "not_found", message: "Local source missing")
        }
        if !isDirectory {
            return [LocalEntry(url: root, relativePath: "", isDirectory: false, bytes: rootInfo.st_size)]
        }
        var entries: [LocalEntry] = []
        func walk(directory: URL, prefix: String) throws {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            for name in names {
                guard !name.hasPrefix(".drone-upload-") else { continue }
                guard entries.count < maxCopyFiles else {
                    throw DroneControlErrorEnvelope(code: "resource_limit", message: "Directory copy exceeds \(maxCopyFiles) entries")
                }
                let child = directory.appendingPathComponent(name)
                var info = stat()
                guard lstat(child.path, &info) == 0 else {
                    throw DroneControlErrorEnvelope(code: "unsafe_file", message: "Could not inspect '\(child.path)'")
                }
                let kind = info.st_mode & S_IFMT
                guard kind == S_IFREG || kind == S_IFDIR else {
                    throw DroneControlErrorEnvelope(code: "unsafe_file", message: "Refusing to copy symlink or special file '\(child.path)'")
                }
                let rel = prefix.isEmpty ? name : prefix + "/" + name
                entries.append(LocalEntry(url: child, relativePath: rel, isDirectory: kind == S_IFDIR, bytes: kind == S_IFREG ? info.st_size : 0))
                if kind == S_IFDIR { try walk(directory: child, prefix: rel) }
            }
        }
        try walk(directory: root, prefix: "")
        return entries
    }

    private nonisolated static func normalizeRemotePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespaces)
        while path.hasPrefix("./") { path = String(path.dropFirst(2)) }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path == "." ? "" : path
    }

    private nonisolated static func joinRemote(_ base: String, _ component: String) -> String {
        if base.isEmpty { return component }
        if component.isEmpty { return base }
        return base + "/" + component
    }
}
