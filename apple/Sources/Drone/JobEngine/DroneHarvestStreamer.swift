import CryptoKit
import Darwin
import Foundation

/// Thread-safe cooperative cancellation token bridging Swift task cancellation
/// to off-actor POSIX directory scanning, streaming tar writes, and zstd I/O.
final class DroneHarvestCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelHandler: (@Sendable () -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func checkCancelled() throws {
        if isCancelled { throw CancellationError() }
    }

    func setCancelHandler(_ handler: (@Sendable () -> Void)?) {
        let immediate: (@Sendable () -> Void)? = lock.withLock {
            cancelHandler = handler
            return cancelled ? handler : nil
        }
        immediate?()
    }

    func cancel() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard !cancelled else { return nil }
            cancelled = true
            let current = cancelHandler
            cancelHandler = nil
            return current
        }
        handler?()
    }
}

struct DroneHarvestMatchedFile: Sendable {
    let relativePath: String
    let canonicalURL: URL
    let fileSize: Int
    let posixMode: mode_t
}

struct DroneHarvestStreamResult: Sendable {
    let byteCount: Int
    let sha256: String
}

/// Single-pass streaming deterministic POSIX.1-2001 USTAR/PAX archiver with
/// TOCTOU-hardened `openat(..., O_NOFOLLOW | O_CLOEXEC)` file reads, normalized
/// uid/gid/mtime, single-pass SHA-256 hashing, 64 MiB cap enforcement,
/// cooperative cancellation, and optional streaming zstd compression (`tools.v2`).
enum DroneHarvestStreamer {
    private static let ioChunkBytes = 64 * 1_024
    private static let tarBlockBytes = 512
    private static let zeroBlock = [UInt8](repeating: 0, count: 1_024)
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let defaultZstdCandidates = [
        "/opt/homebrew/bin/zstd",
        "/usr/local/bin/zstd",
        "/usr/bin/zstd",
    ]

    static func streamDeterministicArchive(
        to tempArchiveURL: URL,
        finalArchiveURL: URL,
        workspaceRoot: URL,
        matchedFiles: [DroneHarvestMatchedFile],
        maxArchiveBytes: Int,
        compression: DroneBundleCompression,
        zstdExecutablePath: String?,
        cancellation: DroneHarvestCancellationToken,
        onBeforeEntry: (@Sendable (String) -> Void)? = nil
    ) throws -> DroneHarvestStreamResult {
        try cancellation.checkCancelled()
        let outFD = Darwin.open(
            tempArchiveURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard outFD >= 0 else { throw DroneHarvestError.unsafeStagingDirectory }
        var openOutFD = outFD

        do {
            let result: DroneHarvestStreamResult
            switch compression {
            case .none:
                let sink = DirectArchiveSink(
                    fd: openOutFD,
                    maxBytes: maxArchiveBytes,
                    cancellation: cancellation
                )
                try writeTarStream(
                    to: sink,
                    workspaceRoot: workspaceRoot,
                    matchedFiles: matchedFiles,
                    cancellation: cancellation,
                    onBeforeEntry: onBeforeEntry
                )
                result = try sink.finish()
            case .lzfse:
                // LZFSE is negotiated for Git bundles. Harvest filenames describe tar or tar.zst.
                throw DroneHarvestError.invalidArchivePath
            case .zstd:
                guard let zstdPath = resolveZstdExecutable(override: zstdExecutablePath) else {
                    throw DroneHarvestError.archiveCreationFailed(exitCode: 127)
                }
                let sink = try ZstdArchiveSink(
                    outputFD: openOutFD,
                    zstdPath: zstdPath,
                    maxBytes: maxArchiveBytes,
                    cancellation: cancellation
                )
                do {
                    try writeTarStream(
                        to: sink,
                        workspaceRoot: workspaceRoot,
                        matchedFiles: matchedFiles,
                        cancellation: cancellation,
                        onBeforeEntry: onBeforeEntry
                    )
                    result = try sink.finish()
                } catch {
                    sink.abort()
                    throw error
                }
            }
            try cancellation.checkCancelled()
            guard Darwin.fchmod(openOutFD, 0o600) == 0,
                  Darwin.fsync(openOutFD) == 0
            else { throw DroneHarvestError.unsafeStagingDirectory }
            _ = Darwin.close(openOutFD)
            openOutFD = -1

            guard Darwin.rename(tempArchiveURL.path, finalArchiveURL.path) == 0 else {
                throw DroneHarvestError.unsafeStagingDirectory
            }
            fsyncDirectory(finalArchiveURL.deletingLastPathComponent())
            return result
        } catch {
            if openOutFD >= 0 { _ = Darwin.close(openOutFD) }
            _ = Darwin.unlink(tempArchiveURL.path)
            throw error
        }
    }

    // MARK: - Deterministic USTAR/PAX Tar Writer

    private static func writeTarStream<Sink: ArchiveByteSink>(
        to sink: Sink,
        workspaceRoot: URL,
        matchedFiles: [DroneHarvestMatchedFile],
        cancellation: DroneHarvestCancellationToken,
        onBeforeEntry: (@Sendable (String) -> Void)?
    ) throws {
        if matchedFiles.isEmpty {
            try zeroBlock.withUnsafeBytes { try sink.write($0) }
            return
        }

        let rootFD = Darwin.open(workspaceRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { throw DroneHarvestError.invalidWorkspaceRoot }
        defer { _ = Darwin.close(rootFD) }

        let rootPrefix = workspaceRoot.path == "/" ? "/" : workspaceRoot.path + "/"
        var readBuffer = [UInt8](repeating: 0, count: ioChunkBytes)

        for file in matchedFiles {
            try cancellation.checkCancelled()
            onBeforeEntry?(file.relativePath)
            try cancellation.checkCancelled()

            let fileFD = try openContainedFileNoFollow(
                canonicalURL: file.canonicalURL,
                relativePath: file.relativePath,
                rootFD: rootFD,
                rootPrefix: rootPrefix
            )
            defer { _ = Darwin.close(fileFD) }

            var info = stat()
            guard Darwin.fstat(fileFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size >= 0
            else { throw DroneHarvestError.symlinkEscape(file.relativePath) }

            let fileSize = UInt64(info.st_size)
            let rawMode = info.st_mode & 0o777
            let fileMode: UInt32 = rawMode == 0 ? 0o644 : UInt32(rawMode)

            try writeEntryHeaders(
                relativePath: file.relativePath,
                fileSize: fileSize,
                mode: fileMode,
                to: sink
            )

            var remaining = fileSize
            while remaining > 0 {
                try cancellation.checkCancelled()
                let want = Int(min(UInt64(readBuffer.count), remaining))
                let bytesRead = readBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(fileFD, base, want)
                }
                if bytesRead > 0 {
                    try readBuffer.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        try sink.write(UnsafeRawBufferPointer(start: base, count: bytesRead))
                    }
                    remaining -= UInt64(bytesRead)
                } else if bytesRead == 0 {
                    // File shrank concurrently before matching header size; abort rather than commit corrupt tar.
                    throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
                } else if errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }

            let remainder = Int(fileSize % UInt64(tarBlockBytes))
            if remainder != 0 {
                let padding = tarBlockBytes - remainder
                try zeroBlock.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    try sink.write(UnsafeRawBufferPointer(start: base, count: padding))
                }
            }
        }

        try cancellation.checkCancelled()
        try zeroBlock.withUnsafeBytes { try sink.write($0) }
    }

    private static func openContainedFileNoFollow(
        canonicalURL: URL,
        relativePath: String,
        rootFD: Int32,
        rootPrefix: String
    ) throws -> Int32 {
        let canonicalPath = canonicalURL.path
        guard canonicalPath.hasPrefix(rootPrefix) else {
            throw DroneHarvestError.symlinkEscape(relativePath)
        }
        let canonicalRelative = String(canonicalPath.dropFirst(rootPrefix.count))
        let components = canonicalRelative.split(separator: "/").map(String.init)
        guard !components.isEmpty else {
            throw DroneHarvestError.symlinkEscape(relativePath)
        }

        var currentFD = rootFD
        var ownsCurrentFD = false
        defer { if ownsCurrentFD, currentFD >= 0 { _ = Darwin.close(currentFD) } }

        for dirName in components.dropLast() {
            let nextFD = Darwin.openat(
                currentFD,
                dirName,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard nextFD >= 0 else {
                if errno == ELOOP || errno == ENOTDIR {
                    throw DroneHarvestError.symlinkEscape(relativePath)
                }
                throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
            }
            if ownsCurrentFD { _ = Darwin.close(currentFD) }
            currentFD = nextFD
            ownsCurrentFD = true
        }

        let leafName = components[components.count - 1]
        let fileFD = Darwin.openat(currentFD, leafName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ELOOP {
                throw DroneHarvestError.symlinkEscape(relativePath)
            }
            throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
        }
        return fileFD
    }

    private static func writeEntryHeaders<Sink: ArchiveByteSink>(
        relativePath: String,
        fileSize: UInt64,
        mode: UInt32,
        to sink: Sink
    ) throws {
        let pathBytes = Array(relativePath.utf8)
        let isSimpleUSTAR = pathBytes.count <= 100
            && pathBytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }

        if !isSimpleUSTAR {
            let paxRecord = makePAXPathRecord(pathBytes: pathBytes)
            let paxHeader = makeUSTARHeader(
                nameBytes: Array("PaxHeaders.0/entry".utf8),
                mode: 0o644,
                size: UInt64(paxRecord.count),
                typeFlag: UInt8(ascii: "x")
            )
            try paxHeader.withUnsafeBytes { try sink.write($0) }
            try paxRecord.withUnsafeBytes { try sink.write($0) }
            let paxRem = paxRecord.count % tarBlockBytes
            if paxRem != 0 {
                let pad = tarBlockBytes - paxRem
                try zeroBlock.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    try sink.write(UnsafeRawBufferPointer(start: base, count: pad))
                }
            }
        }

        let fallbackName: [UInt8] = if isSimpleUSTAR {
            pathBytes
        } else {
            makeASCIIFallbackName(pathBytes: pathBytes)
        }
        let header = makeUSTARHeader(
            nameBytes: fallbackName,
            mode: mode,
            size: fileSize,
            typeFlag: UInt8(ascii: "0")
        )
        try header.withUnsafeBytes { try sink.write($0) }
    }

    private static func makePAXPathRecord(pathBytes: [UInt8]) -> [UInt8] {
        var body: [UInt8] = Array(" path=".utf8)
        body.append(contentsOf: pathBytes)
        body.append(0x0A) // '\n'
        var totalLength = body.count + 1
        while true {
            let digits = String(totalLength).utf8.count
            let candidate = digits + body.count
            if candidate == totalLength { break }
            totalLength = candidate
        }
        var record = Array("\(totalLength)".utf8)
        record.append(contentsOf: body)
        return record
    }

    private static func makeASCIIFallbackName(pathBytes: [UInt8]) -> [UInt8] {
        var sanitized: [UInt8] = []
        sanitized.reserveCapacity(min(pathBytes.count, 100))
        for byte in pathBytes {
            if sanitized.count == 100 { break }
            sanitized.append((byte >= 0x20 && byte <= 0x7E) ? byte : UInt8(ascii: "_"))
        }
        return sanitized.isEmpty ? Array("entry".utf8) : sanitized
    }

    private static func makeUSTARHeader(
        nameBytes: [UInt8],
        mode: UInt32,
        size: UInt64,
        typeFlag: UInt8
    ) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: tarBlockBytes)
        let nameCount = min(nameBytes.count, 100)
        for index in 0 ..< nameCount { header[index] = nameBytes[index] }
        writeOctal(UInt64(mode & 0o7777), digits: 7, into: &header, offset: 100)
        writeOctal(0, digits: 7, into: &header, offset: 108) // uid = 0
        writeOctal(0, digits: 7, into: &header, offset: 116) // gid = 0
        writeOctal(size, digits: 11, into: &header, offset: 124)
        writeOctal(0, digits: 11, into: &header, offset: 136) // mtime = 0 (deterministic)
        for index in 148 ..< 156 { header[index] = 0x20 } // checksum placeholder spaces
        header[156] = typeFlag
        let magic: [UInt8] = [0x75, 0x73, 0x74, 0x61, 0x72, 0x00] // "ustar\0"
        for (idx, byte) in magic.enumerated() { header[257 + idx] = byte }
        header[263] = 0x30 // '0'
        header[264] = 0x30 // '0'
        writeOctal(0, digits: 7, into: &header, offset: 329) // devmajor = 0
        writeOctal(0, digits: 7, into: &header, offset: 337) // devminor = 0

        var checksum: UInt64 = 0
        for byte in header { checksum += UInt64(byte) }
        writeOctal(checksum, digits: 6, into: &header, offset: 148)
        header[154] = 0x00
        header[155] = 0x20
        return header
    }

    private static func writeOctal(
        _ value: UInt64,
        digits: Int,
        into header: inout [UInt8],
        offset: Int
    ) {
        var remaining = value
        for index in stride(from: digits - 1, through: 0, by: -1) {
            header[offset + index] = UInt8(0x30 + (remaining & 7))
            remaining >>= 3
        }
        header[offset + digits] = 0x00
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    private static func fsyncDirectory(_ directory: URL) {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
    }

    static func resolveZstdExecutable(override: String?) -> String? {
        if let override, !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        for path in defaultZstdCandidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/zstd"
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    // MARK: - Single-Pass Sinks (Uncompressed & Streaming Zstd)

    private protocol ArchiveByteSink {
        func write(_ bytes: UnsafeRawBufferPointer) throws
        func finish() throws -> DroneHarvestStreamResult
    }

    private final class DirectArchiveSink: ArchiveByteSink {
        private let fd: Int32
        private let maxBytes: Int
        private let cancellation: DroneHarvestCancellationToken
        private var hasher = SHA256()
        private var bytesWritten = 0

        init(fd: Int32, maxBytes: Int, cancellation: DroneHarvestCancellationToken) {
            self.fd = fd
            self.maxBytes = maxBytes
            self.cancellation = cancellation
        }

        func write(_ bytes: UnsafeRawBufferPointer) throws {
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return }
            try cancellation.checkCancelled()
            let (nextCount, overflow) = bytesWritten.addingReportingOverflow(bytes.count)
            guard !overflow, nextCount <= maxBytes else {
                throw DroneHarvestError.archiveTooLarge(
                    bytes: overflow ? Int.max : nextCount,
                    limit: maxBytes
                )
            }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            hasher.update(bufferPointer: bytes)
            bytesWritten = nextCount
        }

        func finish() throws -> DroneHarvestStreamResult {
            try cancellation.checkCancelled()
            return DroneHarvestStreamResult(
                byteCount: bytesWritten,
                sha256: DroneHarvestStreamer.hexDigest(hasher.finalize())
            )
        }
    }

    private final class ZstdArchiveSink: ArchiveByteSink {
        private let outputFD: Int32
        private let maxBytes: Int
        private let cancellation: DroneHarvestCancellationToken
        private let pid: pid_t
        private var stdinWriteFD: Int32
        private var stdoutReadFD: Int32
        private var kqFD: Int32
        private var hasher = SHA256()
        private var compressedBytes = 0
        private var readBuffer = [UInt8](repeating: 0, count: 64 * 1_024)
        private var eventsBuffer = [Darwin.kevent](repeating: .init(), count: 4)
        private var reaped = false

        init(
            outputFD: Int32,
            zstdPath: String,
            maxBytes: Int,
            cancellation: DroneHarvestCancellationToken
        ) throws {
            self.outputFD = outputFD
            self.maxBytes = maxBytes
            self.cancellation = cancellation

            var inPipe: [Int32] = [-1, -1]
            var outPipe: [Int32] = [-1, -1]
            guard Darwin.pipe(&inPipe) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard Darwin.pipe(&outPipe) == 0 else {
                let err = errno
                _ = Darwin.close(inPipe[0]); _ = Darwin.close(inPipe[1])
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            for fd in [inPipe[0], inPipe[1], outPipe[0], outPipe[1]] {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            }
            _ = fcntl(inPipe[1], F_SETFL, fcntl(inPipe[1], F_GETFL) | O_NONBLOCK)
            _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
            _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)

            let kq = Darwin.kqueue()
            guard kq >= 0 else {
                let err = errno
                for fd in [inPipe[0], inPipe[1], outPipe[0], outPipe[1]] { _ = Darwin.close(fd) }
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            _ = fcntl(kq, F_SETFD, FD_CLOEXEC)

            let spawnedPID: pid_t
            do {
                spawnedPID = try Self.spawnZstd(
                    executable: zstdPath,
                    stdinFD: inPipe[0],
                    stdoutFD: outPipe[1]
                )
            } catch {
                _ = Darwin.close(kq)
                for fd in [inPipe[0], inPipe[1], outPipe[0], outPipe[1]] { _ = Darwin.close(fd) }
                throw error
            }
            _ = Darwin.close(inPipe[0])
            _ = Darwin.close(outPipe[1])

            self.pid = spawnedPID
            self.stdinWriteFD = inPipe[1]
            self.stdoutReadFD = outPipe[0]
            self.kqFD = kq

            var changes: [Darwin.kevent] = [
                .init(ident: UInt(stdoutReadFD), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
                .init(ident: UInt(stdinWriteFD), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
            ]
            _ = kevent(kqFD, &changes, Int32(changes.count), nil, 0, nil)
            let groupPID = spawnedPID
            cancellation.setCancelHandler {
                _ = Darwin.kill(-groupPID, SIGKILL)
            }
        }

        deinit {
            abort()
        }

        func write(_ bytes: UnsafeRawBufferPointer) throws {
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try cancellation.checkCancelled()
                try drainCompressedOutput(nonblocking: true)
                let written = Darwin.write(stdinWriteFD, base.advanced(by: offset), bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    waitKqueue()
                } else {
                    throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
                }
            }
        }

        func finish() throws -> DroneHarvestStreamResult {
            try cancellation.checkCancelled()
            if stdinWriteFD >= 0 {
                _ = Darwin.close(stdinWriteFD)
                stdinWriteFD = -1
            }
            while true {
                try cancellation.checkCancelled()
                let reachedEOF = try drainCompressedOutput(nonblocking: true)
                if reachedEOF { break }
                waitKqueue()
            }
            cancellation.setCancelHandler(nil)
            closeDescriptors()
            let exitCode = waitChild()
            guard exitCode == 0 else {
                throw DroneHarvestError.archiveCreationFailed(exitCode: exitCode)
            }
            return DroneHarvestStreamResult(
                byteCount: compressedBytes,
                sha256: DroneHarvestStreamer.hexDigest(hasher.finalize())
            )
        }

        func abort() {
            cancellation.setCancelHandler(nil)
            closeDescriptors()
            if !reaped {
                _ = Darwin.kill(-pid, SIGKILL)
                _ = waitChild()
            }
        }

        @discardableResult
        private func drainCompressedOutput(nonblocking: Bool) throws -> Bool {
            while stdoutReadFD >= 0 {
                let count = readBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(stdoutReadFD, base, raw.count)
                }
                if count > 0 {
                    try cancellation.checkCancelled()
                    let (nextBytes, overflow) = compressedBytes.addingReportingOverflow(count)
                    guard !overflow, nextBytes <= maxBytes else {
                        throw DroneHarvestError.archiveTooLarge(
                            bytes: overflow ? Int.max : nextBytes,
                            limit: maxBytes
                        )
                    }
                    try readBuffer.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var offset = 0
                        while offset < count {
                            let written = Darwin.write(outputFD, base.advanced(by: offset), count - offset)
                            if written > 0 {
                                offset += written
                            } else if written < 0, errno == EINTR {
                                continue
                            } else {
                                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                            }
                        }
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: count))
                    }
                    compressedBytes = nextBytes
                } else if count == 0 {
                    return true
                } else if errno == EINTR {
                    continue
                } else if nonblocking, errno == EAGAIN || errno == EWOULDBLOCK {
                    return false
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return true
        }

        private func waitKqueue() {
            var spec = timespec(tv_sec: 0, tv_nsec: 25_000_000)
            _ = kevent(kqFD, nil, 0, &eventsBuffer, Int32(eventsBuffer.count), &spec)
        }

        private func closeDescriptors() {
            if stdinWriteFD >= 0 { _ = Darwin.close(stdinWriteFD); stdinWriteFD = -1 }
            if stdoutReadFD >= 0 { _ = Darwin.close(stdoutReadFD); stdoutReadFD = -1 }
            if kqFD >= 0 { _ = Darwin.close(kqFD); kqFD = -1 }
        }

        private func waitChild() -> Int32 {
            guard !reaped else { return -1 }
            reaped = true
            var status: Int32 = 0
            while Darwin.waitpid(pid, &status, 0) < 0, errno == EINTR {}
            let signal = status & 0x7F
            return signal == 0 ? ((status >> 8) & 0xFF) : -signal
        }

        private static func spawnZstd(
            executable: String,
            stdinFD: Int32,
            stdoutFD: Int32
        ) throws -> pid_t {
            var attrs: posix_spawnattr_t?
            guard posix_spawnattr_init(&attrs) == 0 else {
                throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
            }
            defer { posix_spawnattr_destroy(&attrs) }
            var unblocked = sigset_t(); sigemptyset(&unblocked)
            var defaults = sigset_t(); sigfillset(&defaults)
            sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP)
            guard posix_spawnattr_setpgroup(&attrs, 0) == 0,
                  posix_spawnattr_setsigmask(&attrs, &unblocked) == 0,
                  posix_spawnattr_setsigdefault(&attrs, &defaults) == 0,
                  posix_spawnattr_setflags(
                      &attrs,
                      Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                          | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
                  ) == 0
            else { throw DroneHarvestError.archiveCreationFailed(exitCode: -1) }
            DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attrs)

            var actions: posix_spawn_file_actions_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else {
                throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
            }
            defer { posix_spawn_file_actions_destroy(&actions) }
            let nullFD = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC)
            guard nullFD >= 0 else { throw DroneHarvestError.archiveCreationFailed(exitCode: -1) }
            defer { _ = Darwin.close(nullFD) }
            guard posix_spawn_file_actions_adddup2(&actions, stdinFD, STDIN_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, nullFD, STDERR_FILENO) == 0
            else { throw DroneHarvestError.archiveCreationFailed(exitCode: -1) }

            let argValues: [String] = [executable, "-q", "-3", "-T1", "--stdout"]
            let envValues: [String] = ["PATH=/usr/bin:/bin", "LC_ALL=C", "TZ=UTC"]
            let args = argValues.map { strdup($0) }
            let env = envValues.map { strdup($0) }
            defer { args.forEach { free($0) }; env.forEach { free($0) } }
            var argv = args; argv.append(nil)
            var envp = env; envp.append(nil)
            var pid = pid_t()
            let rc = executable.withCString { posix_spawn(&pid, $0, &actions, &attrs, &argv, &envp) }
            guard rc == 0 else { throw DroneHarvestError.archiveCreationFailed(exitCode: rc) }
            return pid
        }
    }
}
