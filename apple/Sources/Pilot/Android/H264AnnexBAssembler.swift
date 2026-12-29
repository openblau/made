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
    struct VideoDimensions: Equatable, Sendable {
        let width: Int
        let height: Int

        var isLandscape: Bool { width > height }
    }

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
    /// Latest coded+cropped dimensions parsed from an incoming SPS NAL unit.
    private(set) var currentDimensions: VideoDimensions?
    /// Armed whenever a new SPS changes dimensions compared to the previous SPS.
    private var pendingDimensionChange: VideoDimensions?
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
        try chunk.withUnsafeBytes { try feed($0) }
    }

    /// Feed a borrowed byte slice directly from a `read(2)` buffer without
    /// allocating an intermediate `Data` per read.
    mutating func feed(_ chunk: UnsafeRawBufferPointer) throws -> [Event] {
        let incomingCount = chunk.count
        compactBufferIfNeeded(incomingByteCount: incomingCount)
        guard buffer.count - consumedOffset + incomingCount <= Self.maxBufferSize else {
            throw ParseError.bufferOverflow
        }
        if incomingCount > 0, let base = chunk.baseAddress {
            buffer.append(base.assumingMemoryBound(to: UInt8.self), count: incomingCount)
        }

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

    /// Whether the buffered unterminated tail starts with a VCL slice NAL
    /// (IDR or non-IDR), which represents a complete settled frame once the
    /// pipe goes idle.
    var hasBufferedVCLTail: Bool {
        guard sawFirstStartCode, buffer.count > consumedOffset else { return false }
        let type = buffer.withUnsafeBytes { raw -> UInt8 in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return base[consumedOffset] & 0x1F
        }
        return type == 1 || type == 5
    }

    /// Returns and clears the latest SPS dimension change observed since the
    /// previous call, enabling immediate orientation updates without waiting
    /// for out-of-band polling.
    mutating func consumeDimensionChange() -> VideoDimensions? {
        defer { pendingDimensionChange = nil }
        return pendingDimensionChange
    }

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
                let sps = copyBufferSlice(range)
                currentSPS = sps
                if let dimensions = Self.parseSPSDimensions(sps) {
                    if let previous = currentDimensions, previous != dimensions {
                        pendingDimensionChange = dimensions
                    }
                    currentDimensions = dimensions
                }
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

    // MARK: - SPS dimension parsing (ISO/IEC 14496-10 §7.3.2.1.1)

    /// Parse cropped video dimensions directly from an H.264 SPS NAL unit
    /// (without start code). Bounded and overflow-checked for untrusted input.
    static func parseSPSDimensions(_ sps: Data) -> VideoDimensions? {
        guard sps.count >= 4, sps.count <= Self.maxParameterSetSize else { return nil }
        let header = sps[sps.startIndex]
        guard (header & 0x80) == 0, (header & 0x1F) == 7 else { return nil }

        // Strip emulation prevention bytes (0x00 0x00 0x03 -> 0x00 0x00).
        var rbsp: [UInt8] = []
        rbsp.reserveCapacity(sps.count - 1)
        var zeroCount = 0
        for byte in sps.dropFirst() {
            if zeroCount == 2, byte == 0x03 {
                zeroCount = 0
                continue
            }
            rbsp.append(byte)
            zeroCount = (byte == 0) ? (zeroCount + 1) : 0
        }

        var reader = SPSBitReader(bytes: rbsp)
        guard let profileIdc = reader.readBits(8),
              reader.readBits(8) != nil, // constraint flags + reserved
              reader.readBits(8) != nil, // level_idc
              reader.readUE() != nil     // seq_parameter_set_id
        else { return nil }

        var chromaFormatIdc: UInt32 = 1
        var separateColourPlaneFlag = false
        if Self.highProfileIDs.contains(profileIdc) {
            guard let parsedChroma = reader.readUE(), parsedChroma <= 3 else { return nil }
            chromaFormatIdc = parsedChroma
            if chromaFormatIdc == 3 {
                guard let flag = reader.readBit() else { return nil }
                separateColourPlaneFlag = flag != 0
            }
            guard reader.readUE() != nil, // bit_depth_luma_minus8
                  reader.readUE() != nil, // bit_depth_chroma_minus8
                  reader.readBit() != nil, // qpprime_y_zero_transform_bypass_flag
                  let seqScalingMatrixPresent = reader.readBit()
            else { return nil }
            if seqScalingMatrixPresent == 1 {
                let matrixCount = chromaFormatIdc == 3 ? 12 : 8
                for index in 0..<matrixCount {
                    guard let listPresent = reader.readBit() else { return nil }
                    if listPresent == 1 {
                        guard reader.skipScalingList(size: index < 6 ? 16 : 64) else { return nil }
                    }
                }
            }
        }

        guard reader.readUE() != nil, // log2_max_frame_num_minus4
              let picOrderCntType = reader.readUE()
        else { return nil }
        switch picOrderCntType {
        case 0:
            guard reader.readUE() != nil else { return nil }
        case 1:
            guard reader.readBit() != nil,
                  reader.readSE() != nil,
                  reader.readSE() != nil,
                  let cycleLength = reader.readUE(),
                  cycleLength <= 255
            else { return nil }
            for _ in 0..<cycleLength {
                guard reader.readSE() != nil else { return nil }
            }
        case 2:
            break
        default:
            return nil
        }

        guard reader.readUE() != nil, // max_num_ref_frames
              reader.readBit() != nil, // gaps_in_frame_num_value_allowed_flag
              let picWidthInMbsMinus1 = reader.readUE(),
              let picHeightInMapUnitsMinus1 = reader.readUE(),
              picWidthInMbsMinus1 <= 1_024,
              picHeightInMapUnitsMinus1 <= 1_024,
              let frameMbsOnlyFlag = reader.readBit()
        else { return nil }

        if frameMbsOnlyFlag == 0 {
            guard reader.readBit() != nil else { return nil } // mb_adaptive_frame_field_flag
        }
        guard reader.readBit() != nil, // direct_8x8_inference_flag
              let frameCroppingFlag = reader.readBit()
        else { return nil }

        var cropLeft = 0
        var cropRight = 0
        var cropTop = 0
        var cropBottom = 0
        if frameCroppingFlag == 1 {
            guard let left = reader.readUE(),
                  let right = reader.readUE(),
                  let top = reader.readUE(),
                  let bottom = reader.readUE(),
                  left <= 8_192, right <= 8_192, top <= 8_192, bottom <= 8_192
            else { return nil }
            cropLeft = Int(left)
            cropRight = Int(right)
            cropTop = Int(top)
            cropBottom = Int(bottom)
        }

        let codedWidth = (Int(picWidthInMbsMinus1) + 1) * 16
        let codedHeight = (2 - Int(frameMbsOnlyFlag)) * (Int(picHeightInMapUnitsMinus1) + 1) * 16
        let chromaArrayType = separateColourPlaneFlag ? 0 : chromaFormatIdc
        let cropUnitX: Int
        let cropUnitY: Int
        switch chromaArrayType {
        case 0:
            cropUnitX = 1
            cropUnitY = 2 - Int(frameMbsOnlyFlag)
        case 1:
            cropUnitX = 2
            cropUnitY = 2 * (2 - Int(frameMbsOnlyFlag))
        case 2:
            cropUnitX = 2
            cropUnitY = 2 - Int(frameMbsOnlyFlag)
        case 3:
            cropUnitX = 1
            cropUnitY = 2 - Int(frameMbsOnlyFlag)
        default:
            return nil
        }

        let width = codedWidth - (cropLeft + cropRight) * cropUnitX
        let height = codedHeight - (cropTop + cropBottom) * cropUnitY
        guard (16...8_192).contains(width), (16...8_192).contains(height) else { return nil }
        return VideoDimensions(width: width, height: height)
    }

    private static let highProfileIDs: Set<UInt32> = [
        44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 244,
    ]
}

private struct SPSBitReader {
    private let bytes: [UInt8]
    private var bitOffset = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func readBit() -> UInt32? {
        let byteIndex = bitOffset >> 3
        guard byteIndex < bytes.count else { return nil }
        let shift = 7 - (bitOffset & 7)
        bitOffset += 1
        return UInt32((bytes[byteIndex] >> shift) & 1)
    }

    mutating func readBits(_ count: Int) -> UInt32? {
        guard count > 0, count <= 32, bitOffset + count <= bytes.count * 8 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<count {
            guard let bit = readBit() else { return nil }
            value = (value << 1) | bit
        }
        return value
    }

    mutating func readUE() -> UInt32? {
        var leadingZeros = 0
        while true {
            guard let bit = readBit() else { return nil }
            if bit == 1 { break }
            leadingZeros += 1
            guard leadingZeros < 32 else { return nil }
        }
        guard leadingZeros > 0 else { return 0 }
        guard let suffix = readBits(leadingZeros) else { return nil }
        return ((UInt32(1) << leadingZeros) - 1) &+ suffix
    }

    mutating func readSE() -> Int32? {
        guard let codeNum = readUE() else { return nil }
        if codeNum == 0 { return 0 }
        let magnitude = (codeNum >> 1) + (codeNum & 1)
        guard magnitude <= UInt32(Int32.max) else { return nil }
        return (codeNum & 1) == 1 ? Int32(magnitude) : -Int32(magnitude)
    }

    mutating func skipScalingList(size: Int) -> Bool {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                guard let deltaScale = readSE() else { return false }
                nextScale = ((lastScale + Int(deltaScale)) % 256 + 256) % 256
            }
            lastScale = nextScale == 0 ? lastScale : nextScale
        }
        return true
    }
}
