import Darwin
import Foundation

/// Incremental H.264 Annex-B → AVCC access-unit assembler for the raw
/// `screenrecord --output-format=h264` byte stream. Pure and allocation-bounded
/// — the unit-testable core of the untrusted-input story: the device (and
/// anything impersonating it through adb) controls every byte. Only the buffer
/// cap is enforced before appending; leading-garbage and NAL/parameter-set
/// checks run after the bounded append or when a NALU completes. Any violation
/// throws; the caller treats that as a poisoned stream, kills the child, and
/// restarts — bounded memory, bounded blast radius.
struct H264AnnexBAssembler {
    enum Event: Equatable {
        /// A new SPS/PPS pair, byte-different from the pair previously in
        /// force. Byte-identical re-sends (every screenrecord respawn) are
        /// deliberately NOT re-emitted so the decoder never flush-flashes and
        /// an in-flight recording continues seamlessly across respawns.
        case parameterSets(sps: Data, pps: Data)
        /// One complete access unit, AVCC-framed (4-byte big-endian length
        /// prefix per NALU), ready for CMBlockBuffer wrapping.
        case accessUnit(data: Data, isIDR: Bool)
    }

    enum ParseError: Error, Equatable {
        case leadingGarbageExceeded
        case naluTooLarge
        case parameterSetTooLarge
        case bufferOverflow
    }

    /// Hard input caps. Only `maxBufferSize` is checked before appending; the
    /// others are checked after the bounded append or when a NALU completes.
    static let maxLeadingGarbage = 64 * 1_024
    static let maxNALUSize = 2 * 1_024 * 1_024
    static let maxParameterSetSize = 1_024
    static let maxBufferSize = 4 * 1_024 * 1_024

    private static let compactionThreshold = 64 * 1_024

    private var buffer = Data()
    /// Start of the unterminated NALU. Complete units remain in front of this
    /// cursor until periodic compaction, avoiding a move of the buffered tail
    /// for every NALU.
    private var consumedOffset = 0
    /// Scan watermark: no start code begins before this offset. Lets each
    /// fed byte be scanned once — without it an unterminated multi-chunk NALU
    /// (a keyframe arriving in 64 KB pipe reads) is rescanned from 0 on every
    /// feed, quadratic on the frame-delivery path. A failed scan can only
    /// leave a dangling start-code prefix of ≤ 3 trailing zeros, so resuming
    /// at count - 3 misses no code that later bytes complete. Compaction
    /// shifts both cursors by the number of bytes removed.
    private var scanOffset = 0
    #if DEBUG
    /// Test seam (Debug builds only): total candidate positions the
    /// start-code scan has covered, including the few re-examined when a
    /// start code may straddle a chunk boundary. Lets tests prove fragmented
    /// input is scanned approximately once; Release builds carry no counter.
    private(set) var scannedPositionCount = 0
    #endif
    private var sawFirstStartCode = false
    private var currentSPS: Data?
    private var currentPPS: Data?
    private var announcedSPS: Data?
    private var announcedPPS: Data?
    /// NALUs of the access unit currently being assembled (AVCC-framed).
    private var pendingAccessUnit = Data()
    private var pendingContainsIDR = false
    private var pendingContainsVCL = false
    /// Whether the pending AU's first slice had first_mb_in_slice == 0. A
    /// continuation fragment split across pipe writes must never be flagged
    /// as a sync sample (it could seed a recording segment or be enqueued as
    /// a decodable IDR when it is only the tail half of one).
    private var pendingStartsAccessUnit = true

    /// Feed a chunk from the pipe; returns the events it completed.
    mutating func feed(_ chunk: Data) throws -> [Event] {
        compactBufferIfNeeded(incomingByteCount: chunk.count)
        guard buffer.count - consumedOffset + chunk.count <= Self.maxBufferSize else {
            throw ParseError.bufferOverflow
        }
        buffer.append(chunk)

        var events: [Event] = []
        if !sawFirstStartCode {
            guard let first = findStartCode(in: buffer, from: scanOffset) else {
                guard buffer.count <= Self.maxLeadingGarbage else {
                    throw ParseError.leadingGarbageExceeded
                }
                scanOffset = max(0, buffer.count - 3)
                return events
            }
            guard first.index <= Self.maxLeadingGarbage else {
                throw ParseError.leadingGarbageExceeded
            }
            consumedOffset = first.index + first.length
            scanOffset = consumedOffset
            sawFirstStartCode = true
        }

        // Emit every NALU that is terminated by a following start code; keep
        // the unterminated tail and defer moving it until compaction.
        while let next = findStartCode(in: buffer, from: scanOffset) {
            let naluRange = consumedOffset..<next.index
            consumedOffset = next.index + next.length
            scanOffset = consumedOffset
            try handleNALU(in: naluRange, into: &events)
        }
        scanOffset = max(consumedOffset, buffer.count - 3)
        guard buffer.count - consumedOffset <= Self.maxNALUSize else { throw ParseError.naluTooLarge }
        // Flush the batch's final access unit now rather than waiting for the
        // next chunk: encoders write whole frames per pipe write, so a
        // continuation slice split across writes is a tolerated rarity while
        // holding the AU would cost a frame of latency on every write.
        flushPendingAccessUnit(into: &events)
        return events
    }

    /// Whether `flushTrailing` would consume buffered NAL bytes. Lets the
    /// idle flush tell "flushed a tail" from "nothing buffered" even when the
    /// tail is a dropped NAL type (SEI, AUD) that yields no event.
    var hasBufferedTail: Bool { sawFirstStartCode && buffer.count > consumedOffset }

    /// Emit the buffered trailing NALU. Annex-B has no NAL length field, so
    /// byte silence can never prove that a tail is complete: USB scheduling
    /// may pause in the middle of one. The stream owner calls this after
    /// stdout closes, and after a quiet spell so a still screen's last frame
    /// is shown; there it treats bytes that then arrive without a start code
    /// as proof the tail was cut short and resyncs on a fresh keyframe
    /// (`AndroidScreenStream.flushIdleTail`).
    mutating func flushTrailing() throws -> [Event] {
        var events: [Event] = []
        if sawFirstStartCode, buffer.count > consumedOffset {
            let range = consumedOffset..<buffer.count
            defer {
                buffer.removeAll(keepingCapacity: true)
                consumedOffset = 0
                scanOffset = 0
            }
            try handleNALU(in: range, into: &events)
        }
        flushPendingAccessUnit(into: &events)
        return events
    }

    private mutating func compactBufferIfNeeded(incomingByteCount: Int) {
        guard consumedOffset > 0 else { return }
        if consumedOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            consumedOffset = 0
            scanOffset = 0
            return
        }
        guard consumedOffset >= Self.compactionThreshold || buffer.count + incomingByteCount > Self.maxBufferSize else { return }
        buffer.removeSubrange(0..<consumedOffset)
        scanOffset -= consumedOffset
        consumedOffset = 0
    }

    // MARK: - NALU handling

    private mutating func handleNALU(in range: Range<Int>, into events: inout [Event]) throws {
        let naluCount = range.count
        guard naluCount > 0 else { return }  // zero-length NALU: drop
        guard naluCount <= Self.maxNALUSize else { throw ParseError.naluTooLarge }

        let (header, secondByte): (UInt8, UInt8) = buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return (0, 0)
            }
            let first = base[range.lowerBound]
            let second = naluCount >= 2 ? base[range.lowerBound + 1] : 0
            return (first, second)
        }
        let type = header & 0x1F

        switch type {
        case 7:  // SPS
            guard naluCount <= Self.maxParameterSetSize else { throw ParseError.parameterSetTooLarge }
            flushPendingAccessUnit(into: &events)
            if !bufferSliceEquals(range, currentSPS) {
                currentSPS = copyBufferSlice(range)
            }
            tryAnnounceParameterSets(into: &events)
        case 8:  // PPS
            guard naluCount <= Self.maxParameterSetSize else { throw ParseError.parameterSetTooLarge }
            flushPendingAccessUnit(into: &events)
            if !bufferSliceEquals(range, currentPPS) {
                currentPPS = copyBufferSlice(range)
            }
            tryAnnounceParameterSets(into: &events)
        case 1, 5:  // VCL: non-IDR / IDR slice
            // A slice with first_mb_in_slice == 0 starts a new access unit;
            // continuation slices of a multi-slice frame merge into the
            // pending one. screenrecord emits single-slice frames in
            // practice; the multi-slice path is a correctness backstop.
            let startsAccessUnit = naluCount < 2 || (secondByte & 0x80) != 0
            if pendingContainsVCL, startsAccessUnit {
                flushPendingAccessUnit(into: &events)
            }
            if !pendingContainsVCL {
                pendingStartsAccessUnit = startsAccessUnit
            }
            appendAVCC(fromBufferRange: range)
            pendingContainsVCL = true
            if type == 5 { pendingContainsIDR = true }
        default:  // AUD, SEI, filler, …: dropped
            break
        }
    }

    private func bufferSliceEquals(_ range: Range<Int>, _ existing: Data?) -> Bool {
        guard let existing, existing.count == range.count else { return false }
        return buffer.withUnsafeBytes { bufRaw in
            existing.withUnsafeBytes { existingRaw in
                guard let bufBase = bufRaw.baseAddress, let existingBase = existingRaw.baseAddress else {
                    return range.isEmpty
                }
                return Darwin.memcmp(bufBase + range.lowerBound, existingBase, range.count) == 0
            }
        }
    }

    private func copyBufferSlice(_ range: Range<Int>) -> Data {
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Data() }
            return Data(bytes: base + range.lowerBound, count: range.count)
        }
    }

    private mutating func tryAnnounceParameterSets(into events: inout [Event]) {
        guard let sps = currentSPS, let pps = currentPPS else { return }
        guard sps != announcedSPS || pps != announcedPPS else { return }
        announcedSPS = sps
        announcedPPS = pps
        events.append(.parameterSets(sps: sps, pps: pps))
    }

    private mutating func appendAVCC(fromBufferRange range: Range<Int>) {
        let naluCount = range.count
        pendingAccessUnit.reserveCapacity(pendingAccessUnit.count + 4 + naluCount)
        var length = UInt32(naluCount).bigEndian
        withUnsafeBytes(of: &length) { pendingAccessUnit.append(contentsOf: $0) }
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            pendingAccessUnit.append(base + range.lowerBound, count: naluCount)
        }
    }

    private mutating func flushPendingAccessUnit(into events: inout [Event]) {
        guard pendingContainsVCL else {
            pendingAccessUnit = Data()
            pendingContainsIDR = false
            return
        }
        // A continuation fragment (an AU whose first slice isn't the frame's
        // first) is never a sync sample, whatever its slice types claim.
        events.append(.accessUnit(
            data: pendingAccessUnit,
            isIDR: pendingContainsIDR && pendingStartsAccessUnit
        ))
        pendingAccessUnit = Data()
        pendingContainsIDR = false
        pendingContainsVCL = false
        pendingStartsAccessUnit = true
    }

    // MARK: - Start-code scan

    /// Find the next 00 00 01 / 00 00 00 01 start code at or after `from`.
    /// Uses `Darwin.memchr` (NEON-vectorized on arm64) to scan for `0x01`
    /// terminators and verifies the preceding `0x00` bytes; provably identical
    /// to a left-to-right greedy byte scan.
    /// `mutating` only for the Debug-gated scan counter.
    private mutating func findStartCode(in data: Data, from: Int) -> (index: Int, length: Int)? {
        guard from >= 0, data.count - from >= 3 else { return nil }
        let found = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> (index: Int, length: Int)? in
            guard let base = bytes.baseAddress else { return nil }
            let raw = base.assumingMemoryBound(to: UInt8.self)
            let count = bytes.count
            var search = from + 2
            while search < count {
                guard let hit = Darwin.memchr(raw + search, 0x01, count - search) else {
                    return nil
                }
                let pos = UnsafeRawPointer(hit) - base
                if raw[pos - 1] == 0, raw[pos - 2] == 0 {
                    if pos - 3 >= from, raw[pos - 3] == 0 {
                        return (pos - 3, 4)
                    }
                    return (pos - 2, 3)
                }
                search = pos + 1
            }
            return nil
        }
        #if DEBUG
        scannedPositionCount += found.map { $0.index + 1 - from } ?? max(0, data.count - 2 - from)
        #endif
        return found
    }
}
