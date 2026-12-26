import Darwin
import Foundation

struct DroneJobFrameLocation: Equatable, Sendable {
    let jobSequence: UInt64
    let fileOffset: Int64
    let frameLength: UInt32
}

struct DroneJobOutputIndexEntry: Equatable, Sendable {
    let outputSequence: UInt64
    let jobSequence: UInt64
    let stdoutOffset: UInt64
    let stderrOffset: UInt64
    let byteCount: UInt32
    let stream: DroneJobStream
}

struct DroneJobCursorSeekResult: Equatable, Sendable {
    let afterJobSequence: UInt64
    let nextSequence: UInt64
    let offsets: DroneToolStreamOffsets
    let resynced: Bool
    let droppedBytes: DroneToolStreamOffsets
    let droppedEvents: UInt64
    let alreadyTruncatedByLimit: Bool
}

/// Per-job O(1)/O(log N) sequence and cumulative byte-offset index spanning both
/// in-memory `DroneStoredJob.events` and spilled frames on disk in `.events.bin`.
struct DroneJobSidecarIndex: Sendable {
    private(set) var frameLocations: [DroneJobFrameLocation] = []
    private(set) var outputEntries: [DroneJobOutputIndexEntry] = []
    private(set) var totalOutputEventCount: UInt64 = 0
    private(set) var cumulativeStdoutBytes: UInt64 = 0
    private(set) var cumulativeStderrBytes: UInt64 = 0
    private(set) var droppedStdoutBytes: UInt64 = 0
    private(set) var droppedStderrBytes: UInt64 = 0
    private(set) var earliestAvailableOutputSequence: UInt64 = 0

    init(job: DroneStoredJob) {
        rebuild(fromRetainedEvents: job.events, storedJob: job)
    }

    var earliestSidecarJobSequence: UInt64? {
        frameLocations.first?.jobSequence
    }

    func hasFramesOlderThan(_ sequence: UInt64) -> Bool {
        guard let first = frameLocations.first else { return false }
        return first.jobSequence < sequence
    }

    func canReadFromSidecar(afterSequence: UInt64) -> Bool {
        guard let first = frameLocations.first else { return false }
        return afterSequence + 1 >= first.jobSequence
    }

    /// Appends an event frame that was written to `.events.bin` at `fileOffset`.
    mutating func recordSidecarAppend(
        event: DroneJobEvent,
        fileOffset: Int64,
        frameLength: UInt32
    ) {
        frameLocations.append(DroneJobFrameLocation(
            jobSequence: event.sequence,
            fileOffset: fileOffset,
            frameLength: frameLength
        ))
        recordOutputIfApplicable(event)
    }

    /// Appends an event that was persisted only in memory/canonical JSON (no sidecar frame).
    mutating func recordInMemoryEvent(_ event: DroneJobEvent) {
        recordOutputIfApplicable(event)
    }

    /// Appends an event frame to `.events.bin` whose output was already recorded in memory.
    mutating func recordSidecarLocationOnly(
        jobSequence: UInt64,
        fileOffset: Int64,
        frameLength: UInt32
    ) {
        if frameLocations.last?.jobSequence != jobSequence {
            frameLocations.append(DroneJobFrameLocation(
                jobSequence: jobSequence,
                fileOffset: fileOffset,
                frameLength: frameLength
            ))
        }
    }

    /// Compacts the index after `.events.bin` is unlinked/rolled over, advancing
    /// `droppedStdoutBytes` / `droppedStderrBytes` to reflect only genuine retention loss.
    mutating func compactToRetainedEvents(_ retainedEvents: [DroneJobEvent]) {
        frameLocations.removeAll(keepingCapacity: false)
        // Ensure any newly appended events in `retainedEvents` (e.g. during rollover) are counted.
        let lastIndexedJobSeq = outputEntries.last?.jobSequence ?? 0
        for event in retainedEvents where event.sequence > lastIndexedJobSeq {
            recordOutputIfApplicable(event)
        }
        guard let minRetainedSeq = retainedEvents.first?.sequence else {
            outputEntries.removeAll(keepingCapacity: false)
            earliestAvailableOutputSequence = totalOutputEventCount
            droppedStdoutBytes = cumulativeStdoutBytes
            droppedStderrBytes = cumulativeStderrBytes
            return
        }
        let firstKept = firstOutputEntryIndex(withJobSequenceAtLeast: minRetainedSeq)
        if firstKept > 0 {
            outputEntries.removeFirst(firstKept)
        }
        if let first = outputEntries.first {
            earliestAvailableOutputSequence = first.outputSequence
            droppedStdoutBytes = first.stdoutOffset
            droppedStderrBytes = first.stderrOffset
        } else {
            earliestAvailableOutputSequence = totalOutputEventCount
            droppedStdoutBytes = cumulativeStdoutBytes
            droppedStderrBytes = cumulativeStderrBytes
        }
    }

    /// Rebuilds the sidecar location & output index from a recovered `.events.bin` file
    /// combined with the canonical JSON's retained events.
    mutating func attachRecoveredSidecar(
        frames: [DroneJobSidecarCodec.ScannedFrame],
        canonicalEvents: [DroneJobEvent],
        storedJob: DroneStoredJob
    ) {
        frameLocations = frames.map {
            DroneJobFrameLocation(
                jobSequence: $0.sequence,
                fileOffset: $0.fileOffset,
                frameLength: $0.frameLength
            )
        }
        var mergedOutputs: [(jobSeq: UInt64, stream: DroneJobStream, count: UInt32)] = []
        var lastSeq: UInt64 = 0
        for frame in frames {
            if let stream = frame.outputStream {
                mergedOutputs.append((frame.sequence, stream, frame.outputByteCount))
            }
            lastSeq = max(lastSeq, frame.sequence)
        }
        for event in canonicalEvents where event.sequence > lastSeq {
            if case .output(let output) = event.payload {
                mergedOutputs.append((event.sequence, output.stream, UInt32(output.data.count)))
            }
        }
        let retainedCount = UInt64(mergedOutputs.count)
        let retainedStdout = mergedOutputs.reduce(UInt64(0)) {
            $0 + ($1.stream == .standardOutput ? UInt64($1.count) : 0)
        }
        let retainedStderr = mergedOutputs.reduce(UInt64(0)) {
            $0 + ($1.stream == .standardError ? UInt64($1.count) : 0)
        }
        totalOutputEventCount = max(storedJob.totalOutputEventCount ?? retainedCount, retainedCount)
        cumulativeStdoutBytes = max(storedJob.cumulativeStdoutBytes ?? retainedStdout, retainedStdout)
        cumulativeStderrBytes = max(storedJob.cumulativeStderrBytes ?? retainedStderr, retainedStderr)
        earliestAvailableOutputSequence = totalOutputEventCount - retainedCount
        droppedStdoutBytes = cumulativeStdoutBytes - retainedStdout
        droppedStderrBytes = cumulativeStderrBytes - retainedStderr

        outputEntries.removeAll(keepingCapacity: true)
        outputEntries.reserveCapacity(mergedOutputs.count)
        var seq = earliestAvailableOutputSequence
        var stdoutCursor = droppedStdoutBytes
        var stderrCursor = droppedStderrBytes
        for item in mergedOutputs {
            outputEntries.append(DroneJobOutputIndexEntry(
                outputSequence: seq,
                jobSequence: item.jobSeq,
                stdoutOffset: stdoutCursor,
                stderrOffset: stderrCursor,
                byteCount: item.count,
                stream: item.stream
            ))
            seq += 1
            if item.stream == .standardOutput {
                stdoutCursor += UInt64(item.count)
            } else {
                stderrCursor += UInt64(item.count)
            }
        }
    }

    func applyCounters(to job: inout DroneStoredJob) {
        job.totalOutputEventCount = totalOutputEventCount
        job.cumulativeStdoutBytes = cumulativeStdoutBytes
        job.cumulativeStderrBytes = cumulativeStderrBytes
        job.droppedStdoutBytes = droppedStdoutBytes
        job.droppedStderrBytes = droppedStderrBytes
    }

    /// Returns bounded frame byte ranges from `.events.bin` starting strictly after `afterSequence`.
    func sidecarLocations(
        afterSequence: UInt64,
        beforeSequence ramEarliest: UInt64,
        maximumEvents: Int
    ) -> [DroneJobFrameLocation] {
        guard !frameLocations.isEmpty, maximumEvents > 0 else { return [] }
        let start = firstFrameLocationIndex(afterSequence: afterSequence)
        guard start < frameLocations.count else { return [] }
        var selected: [DroneJobFrameLocation] = []
        selected.reserveCapacity(min(maximumEvents, frameLocations.count - start))
        var index = start
        while index < frameLocations.count && selected.count < maximumEvents {
            let loc = frameLocations[index]
            if loc.jobSequence >= ramEarliest { break }
            selected.append(loc)
            index += 1
        }
        return selected
    }

    /// Direct O(1)/O(log N) seek to `(requestedSequence, requestedOffsets)` for `tools.v2`
    /// without re-scanning from sequence 0.
    func seekOutputCursor(
        requestedSequence: UInt64,
        requestedOffsets: DroneToolStreamOffsets,
        outputLimit: Int,
        isDiff: Bool,
        latestJobSequence: UInt64,
        allowTailResync: Bool
    ) throws -> DroneJobCursorSeekResult {
        let limit64 = UInt64(max(0, outputLimit))
        let (effectiveTotalOutputs, effectiveFinalOffsets, hitLimit) = computeEffectiveBounds(
            limit64: limit64,
            isDiff: isDiff
        )

        guard requestedSequence <= effectiveTotalOutputs else {
            throw DroneProtocolError.invalidState
        }

        // Fast path 1: Client already received every emitted output frame (including live tip).
        if requestedSequence == effectiveTotalOutputs {
            guard requestedOffsets == effectiveFinalOffsets else {
                throw DroneProtocolError.invalidState
            }
            return DroneJobCursorSeekResult(
                afterJobSequence: latestJobSequence,
                nextSequence: requestedSequence,
                offsets: requestedOffsets,
                resynced: false,
                droppedBytes: DroneToolStreamOffsets(),
                droppedEvents: 0,
                alreadyTruncatedByLimit: hitLimit
            )
        }

        // Fast path 2: Requested sequence is directly addressable in the retained/sidecar index.
        if requestedSequence >= earliestAvailableOutputSequence {
            guard let entry = outputEntry(forOutputSequence: requestedSequence) else {
                throw DroneProtocolError.invalidState
            }
            let expectedOffsets = Self.wireOffsets(
                stdout: entry.stdoutOffset,
                stderr: entry.stderrOffset,
                isDiff: isDiff
            )
            guard requestedOffsets == expectedOffsets else {
                throw DroneProtocolError.invalidState
            }
            return DroneJobCursorSeekResult(
                afterJobSequence: entry.jobSequence - 1,
                nextSequence: requestedSequence,
                offsets: requestedOffsets,
                resynced: false,
                droppedBytes: DroneToolStreamOffsets(),
                droppedEvents: 0,
                alreadyTruncatedByLimit: false
            )
        }

        // Retention genuinely rolled over past `requestedSequence`.
        let targetSeq: UInt64
        let targetOffsets: DroneToolStreamOffsets
        let afterJobSeq: UInt64
        let truncatedAtTarget: Bool
        if earliestAvailableOutputSequence >= effectiveTotalOutputs {
            targetSeq = effectiveTotalOutputs
            targetOffsets = effectiveFinalOffsets
            afterJobSeq = latestJobSequence
            truncatedAtTarget = hitLimit
        } else {
            guard let firstEntry = outputEntries.first else {
                throw DroneJobError.outputGap
            }
            targetSeq = firstEntry.outputSequence
            targetOffsets = Self.wireOffsets(
                stdout: firstEntry.stdoutOffset,
                stderr: firstEntry.stderrOffset,
                isDiff: isDiff
            )
            afterJobSeq = firstEntry.jobSequence - 1
            truncatedAtTarget = false
        }

        guard requestedOffsets.standardOutput <= targetOffsets.standardOutput,
              requestedOffsets.standardError <= targetOffsets.standardError,
              requestedOffsets.diff <= targetOffsets.diff
        else { throw DroneProtocolError.invalidState }

        guard allowTailResync else {
            throw DroneJobError.outputGap
        }

        let droppedBytes = DroneToolStreamOffsets(
            standardOutput: targetOffsets.standardOutput - requestedOffsets.standardOutput,
            standardError: targetOffsets.standardError - requestedOffsets.standardError,
            diff: targetOffsets.diff - requestedOffsets.diff
        )
        return DroneJobCursorSeekResult(
            afterJobSequence: afterJobSeq,
            nextSequence: targetSeq,
            offsets: targetOffsets,
            resynced: true,
            droppedBytes: droppedBytes,
            droppedEvents: targetSeq - requestedSequence,
            alreadyTruncatedByLimit: truncatedAtTarget
        )
    }

    static func readFramesFromSidecar(
        atPath path: String,
        locations: [DroneJobFrameLocation],
        maxPayloadBytes: Int,
        maxOutputBytes: Int
    ) throws -> [DroneJobEvent] {
        guard !locations.isEmpty else { return [] }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw DroneJobError.outputGap }
        defer { _ = Darwin.close(fd) }

        var events: [DroneJobEvent] = []
        events.reserveCapacity(locations.count)
        var totalOutputBytes = 0
        var buffer = Data()

        for location in locations {
            let length = Int(location.frameLength)
            guard length >= DroneJobSidecarCodec.frameHeaderBytes + DroneJobSidecarCodec.frameFooterBytes,
                  length <= maxPayloadBytes + DroneJobSidecarCodec.frameHeaderBytes + DroneJobSidecarCodec.frameFooterBytes
            else { throw DroneJobError.storeCorrupted }
            if buffer.count < length { buffer = Data(count: length) }
            let readOK = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var received = 0
                while received < length {
                    let count = Darwin.pread(
                        fd,
                        base.advanced(by: received),
                        length - received,
                        off_t(location.fileOffset) + off_t(received)
                    )
                    if count > 0 {
                        received += count
                    } else if count < 0, errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            guard readOK else { throw DroneJobError.outputGap }
            let frameSlice = buffer.count == length ? buffer : Data(buffer.prefix(length))
            guard let event = DroneJobSidecarCodec.decodeSingleFrame(
                frameSlice,
                maxPayloadBytes: maxPayloadBytes
            ), event.sequence == location.jobSequence else {
                throw DroneJobError.storeCorrupted
            }
            if case .output(let output) = event.payload {
                if !events.isEmpty, totalOutputBytes + output.data.count > maxOutputBytes {
                    break
                }
                totalOutputBytes += output.data.count
            }
            events.append(event)
        }
        return events
    }

    // MARK: - Private Helpers

    private mutating func rebuild(fromRetainedEvents events: [DroneJobEvent], storedJob: DroneStoredJob) {
        var retainedOutputs: [(jobSeq: UInt64, stream: DroneJobStream, count: UInt32)] = []
        var retainedStdout: UInt64 = 0
        var retainedStderr: UInt64 = 0
        for event in events {
            if case .output(let output) = event.payload {
                retainedOutputs.append((event.sequence, output.stream, UInt32(output.data.count)))
                if output.stream == .standardOutput {
                    retainedStdout += UInt64(output.data.count)
                } else {
                    retainedStderr += UInt64(output.data.count)
                }
            }
        }
        let retainedCount = UInt64(retainedOutputs.count)
        totalOutputEventCount = max(storedJob.totalOutputEventCount ?? retainedCount, retainedCount)
        cumulativeStdoutBytes = max(storedJob.cumulativeStdoutBytes ?? retainedStdout, retainedStdout)
        cumulativeStderrBytes = max(storedJob.cumulativeStderrBytes ?? retainedStderr, retainedStderr)
        earliestAvailableOutputSequence = totalOutputEventCount - retainedCount
        droppedStdoutBytes = storedJob.droppedStdoutBytes ?? (cumulativeStdoutBytes - retainedStdout)
        droppedStderrBytes = storedJob.droppedStderrBytes ?? (cumulativeStderrBytes - retainedStderr)

        outputEntries.reserveCapacity(retainedOutputs.count)
        var seq = earliestAvailableOutputSequence
        var stdoutCursor = droppedStdoutBytes
        var stderrCursor = droppedStderrBytes
        for item in retainedOutputs {
            outputEntries.append(DroneJobOutputIndexEntry(
                outputSequence: seq,
                jobSequence: item.jobSeq,
                stdoutOffset: stdoutCursor,
                stderrOffset: stderrCursor,
                byteCount: item.count,
                stream: item.stream
            ))
            seq += 1
            if item.stream == .standardOutput {
                stdoutCursor += UInt64(item.count)
            } else {
                stderrCursor += UInt64(item.count)
            }
        }
    }

    private mutating func recordOutputIfApplicable(_ event: DroneJobEvent) {
        guard case .output(let output) = event.payload else { return }
        outputEntries.append(DroneJobOutputIndexEntry(
            outputSequence: totalOutputEventCount,
            jobSequence: event.sequence,
            stdoutOffset: cumulativeStdoutBytes,
            stderrOffset: cumulativeStderrBytes,
            byteCount: UInt32(output.data.count),
            stream: output.stream
        ))
        totalOutputEventCount += 1
        if output.stream == .standardOutput {
            cumulativeStdoutBytes += UInt64(output.data.count)
        } else {
            cumulativeStderrBytes += UInt64(output.data.count)
        }
    }

    private func computeEffectiveBounds(
        limit64: UInt64,
        isDiff: Bool
    ) -> (totalOutputs: UInt64, finalOffsets: DroneToolStreamOffsets, hitLimit: Bool) {
        let totalBytes = cumulativeStdoutBytes + cumulativeStderrBytes
        if totalBytes <= limit64 {
            return (
                totalOutputEventCount,
                Self.wireOffsets(stdout: cumulativeStdoutBytes, stderr: cumulativeStderrBytes, isDiff: isDiff),
                false
            )
        }
        // Binary search retained entries for the first entry whose starting total >= limit64.
        guard !outputEntries.isEmpty else {
            let clampedStdout = min(cumulativeStdoutBytes, limit64)
            let clampedStderr = min(cumulativeStderrBytes, limit64 - clampedStdout)
            return (
                totalOutputEventCount,
                Self.wireOffsets(stdout: clampedStdout, stderr: clampedStderr, isDiff: isDiff),
                true
            )
        }
        if outputEntries[0].stdoutOffset + outputEntries[0].stderrOffset >= limit64 {
            // Limit was already exhausted before the earliest retained entry.
            let clampedStdout = min(droppedStdoutBytes, limit64)
            let clampedStderr = min(droppedStderrBytes, limit64 - clampedStdout)
            return (
                earliestAvailableOutputSequence,
                Self.wireOffsets(stdout: clampedStdout, stderr: clampedStderr, isDiff: isDiff),
                true
            )
        }
        var low = 0
        var high = outputEntries.count
        while low < high {
            let mid = low + (high - low) / 2
            let startTotal = outputEntries[mid].stdoutOffset + outputEntries[mid].stderrOffset
            if startTotal < limit64 { low = mid + 1 } else { high = mid }
        }
        let lastEmitted = outputEntries[low - 1]
        let startTotal = lastEmitted.stdoutOffset + lastEmitted.stderrOffset
        let take = min(UInt64(lastEmitted.byteCount), limit64 - startTotal)
        let finalStdout = lastEmitted.stdoutOffset + (lastEmitted.stream == .standardOutput ? take : 0)
        let finalStderr = lastEmitted.stderrOffset + (lastEmitted.stream == .standardError ? take : 0)
        return (
            lastEmitted.outputSequence + 1,
            Self.wireOffsets(stdout: finalStdout, stderr: finalStderr, isDiff: isDiff),
            true
        )
    }

    private func outputEntry(forOutputSequence outputSeq: UInt64) -> DroneJobOutputIndexEntry? {
        guard !outputEntries.isEmpty else { return nil }
        let firstSeq = outputEntries[0].outputSequence
        if outputSeq >= firstSeq {
            let direct = Int(outputSeq - firstSeq)
            if direct < outputEntries.count, outputEntries[direct].outputSequence == outputSeq {
                return outputEntries[direct]
            }
        }
        var low = 0
        var high = outputEntries.count
        while low < high {
            let mid = low + (high - low) / 2
            if outputEntries[mid].outputSequence < outputSeq { low = mid + 1 } else { high = mid }
        }
        guard low < outputEntries.count, outputEntries[low].outputSequence == outputSeq else { return nil }
        return outputEntries[low]
    }

    private func firstOutputEntryIndex(withJobSequenceAtLeast target: UInt64) -> Int {
        var low = 0
        var high = outputEntries.count
        while low < high {
            let mid = low + (high - low) / 2
            if outputEntries[mid].jobSequence < target { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func firstFrameLocationIndex(afterSequence: UInt64) -> Int {
        let count = frameLocations.count
        guard count > 0 else { return 0 }
        if afterSequence == 0 || frameLocations[0].jobSequence > afterSequence { return 0 }
        if frameLocations[count - 1].jobSequence <= afterSequence { return count }
        let delta = afterSequence - frameLocations[0].jobSequence + 1
        if delta < UInt64(count) {
            let candidate = Int(delta)
            if frameLocations[candidate].jobSequence > afterSequence
                && frameLocations[candidate - 1].jobSequence <= afterSequence {
                return candidate
            }
        }
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if frameLocations[mid].jobSequence <= afterSequence { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func wireOffsets(
        stdout: UInt64,
        stderr: UInt64,
        isDiff: Bool
    ) -> DroneToolStreamOffsets {
        if isDiff {
            return DroneToolStreamOffsets(standardOutput: 0, standardError: 0, diff: stdout + stderr)
        }
        return DroneToolStreamOffsets(standardOutput: stdout, standardError: stderr, diff: 0)
    }
}

enum DroneJobStorePOSIX {
    static func ensurePrivateDirectory(atPath path: String) throws {
        var info = stat()
        if stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
            if (info.st_mode & 0o7777) != 0o700, Darwin.chmod(path, 0o700) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        if Darwin.mkdir(path, 0o700) == 0 { return }
        if errno == ENOENT {
            let parent = (path as NSString).deletingLastPathComponent
            if !parent.isEmpty, parent != path,
               Darwin.mkdir(parent, 0o700) == 0 || errno == EEXIST,
               Darwin.mkdir(path, 0o700) == 0 { return }
        }
        try createPrivateDirectory(at: URL(fileURLWithPath: path, isDirectory: true))
    }

    static func createPrivateDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if bytesWritten > 0 {
                    written += bytesWritten
                } else if bytesWritten < 0, errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    static func isDirectory(atPath path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    static func listVisibleEntries(atPath path: String) -> [String]? {
        guard let dir = Darwin.opendir(path) else { return nil }
        defer { _ = Darwin.closedir(dir) }
        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let nameLength = Int(entry.pointee.d_namlen)
            guard nameLength > 0 else { continue }
            let name: String = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLength) { bytes in
                    bytes[0] == 0x2E ? "" : String(decoding: UnsafeBufferPointer(start: bytes, count: nameLength), as: UTF8.self)
                }
            }
            if !name.isEmpty { names.append(name) }
        }
        return names
    }

    static func readBoundedRegularFile(atPath path: String, maximumBytes: Int) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= Int64(maximumBytes)
        else { return nil }
        let expectedSize = Int(info.st_size)
        if expectedSize == 0 { return Data() }
        var data = Data(count: expectedSize)
        var offset = 0
        let readOK = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < expectedSize {
                let bytesRead = Darwin.read(fd, base.advanced(by: offset), expectedSize - offset)
                if bytesRead > 0 {
                    offset += bytesRead
                } else if bytesRead == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard readOK else { return nil }
        if offset < expectedSize { data.removeSubrange(offset ..< expectedSize) }
        return data
    }
}
