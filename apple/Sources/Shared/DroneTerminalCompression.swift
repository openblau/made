import Compression
import Foundation

/// Wire compression mode stored in `BinaryKind.output` reserved byte `b3`
/// when both peers negotiate `"terminal.compress.v1"` (`DRONE-REX-10`).
enum DroneOutputCompression: UInt8, Equatable, Sendable {
    case raw = 0
    case lz4 = 1
    case zlib = 2

    var algorithm: compression_algorithm? {
        switch self {
        case .raw: nil
        case .lz4: COMPRESSION_LZ4
        case .zlib: COMPRESSION_ZLIB
        }
    }
}

/// Bounded binary `.output` wire encoder/decoder implementing `terminal.compress.v1`.
///
/// - Bypasses payloads `< 256 B` (interactive keystroke echoes) and any payload
///   that does not shrink strictly after the 4-byte uncompressed-length prefix.
/// - Preserves `DroneOutputBody.sequence` and `DroneOutputBody.offset` strictly
///   in uncompressed byte coordinates so `DroneTerminalCursor` and replay buffers
///   never observe wire compression.
/// - Fails closed before destination allocation whenever a compressed frame
///   declares `0` or `> DroneLimits.maxOutputChunkBytes` bytes, omits end-of-stream,
///   expands past its declared bound (zip/ratio bomb), or carries trailing bytes.
enum DroneTerminalOutputCodec {
    static let minimumCompressBytes = 256
    private static let baseHeaderBytes = 36
    private static let compressedHeaderBytes = 40

    static func encodeBinaryOutput(
        _ body: DroneOutputBody,
        sessionID: DroneSessionID,
        allowCompression: Bool,
        preferredAlgorithm: DroneOutputCompression = .lz4
    ) -> Data {
        var compressionTag: DroneOutputCompression = .raw
        var compressedPayload: Data?
        if allowCompression,
           preferredAlgorithm != .raw,
           body.data.count >= minimumCompressBytes,
           body.data.count <= DroneLimits.maxOutputChunkBytes,
           let encoded = compress(body.data, algorithm: preferredAlgorithm),
           encoded.count + 4 < body.data.count {
            compressionTag = preferredAlgorithm
            compressedPayload = encoded
        }

        let payloadBytes = compressedPayload.map { 4 + $0.count } ?? body.data.count
        var out = Data(capacity: baseHeaderBytes + payloadBytes)
        out.append(DroneProtocolCodec.binaryFrameMagic)
        out.append(DroneProtocolCodec.BinaryKind.output.rawValue)
        out.append(body.isFinal ? 1 : 0)
        out.append(compressionTag.rawValue)
        DroneProtocolCodec.appendUUID(sessionID.rawValue, to: &out)
        DroneProtocolCodec.appendBE64(body.sequence, to: &out)
        DroneProtocolCodec.appendBE64(body.offset, to: &out)
        if let compressedPayload, let uncompressedLength = UInt32(exactly: body.data.count) {
            DroneProtocolCodec.appendBE32(uncompressedLength, to: &out)
            out.append(compressedPayload)
        } else {
            out.append(body.data)
        }
        return out
    }

    static func decodeBinaryOutput(
        _ data: Data,
        b2: UInt8,
        b3: UInt8,
        allowCompression: Bool
    ) throws -> DroneEnvelope {
        guard data.count >= baseHeaderBytes, b2 <= 1,
              let compression = DroneOutputCompression(rawValue: b3)
        else { throw DroneProtocolError.malformedMessage }

        let base = data.startIndex
        let sessionID = DroneSessionID(rawValue: DroneProtocolCodec.readUUID(data, at: base + 4))
        let sequence = DroneProtocolCodec.readBE64(data, at: base + 20)
        let offset = DroneProtocolCodec.readBE64(data, at: base + 28)

        let payload: Data
        switch compression {
        case .raw:
            let payloadCount = data.count - baseHeaderBytes
            guard payloadCount <= DroneLimits.maxOutputChunkBytes else {
                throw DroneProtocolError.malformedMessage
            }
            payload = Data(data[(base + baseHeaderBytes)...])

        case .lz4, .zlib:
            guard allowCompression, data.count >= compressedHeaderBytes else {
                throw DroneProtocolError.malformedMessage
            }
            let declaredRaw = DroneProtocolCodec.readBE32(data, at: base + 36)
            guard declaredRaw > 0,
                  let declaredLength = Int(exactly: declaredRaw),
                  declaredLength <= DroneLimits.maxOutputChunkBytes
            else { throw DroneProtocolError.malformedMessage }

            let compressedSlice = data[(base + compressedHeaderBytes)...]
            guard !compressedSlice.isEmpty,
                  compressedSlice.count <= DroneLimits.maxOutputChunkBytes
            else { throw DroneProtocolError.malformedMessage }

            payload = try decompressBounded(
                compressedSlice,
                expectedLength: declaredLength,
                algorithm: compression
            )
        }

        return DroneEnvelope(
            kind: .output,
            sessionID: sessionID,
            body: .output(DroneOutputBody(
                sequence: sequence,
                offset: offset,
                data: payload,
                isFinal: b2 == 1
            ))
        )
    }

    /// Compresses `input` into a buffer strictly smaller than `input.count - 4` bytes.
    /// Returns `nil` immediately if the payload is incompressible or fails to shrink.
    static func compress(_ input: Data, algorithm: DroneOutputCompression) -> Data? {
        guard let cAlgorithm = algorithm.algorithm,
              input.count > 4,
              input.count <= DroneLimits.maxOutputChunkBytes
        else { return nil }

        let maxOutputBytes = input.count - 4
        var output = Data(count: maxOutputBytes)
        let written: Int? = input.withUnsafeBytes { srcRaw -> Int? in
            guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            return output.withUnsafeMutableBytes { dstRaw -> Int? in
                guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return nil
                }
                var stream = compression_stream(
                    dst_ptr: dstBase,
                    dst_size: maxOutputBytes,
                    src_ptr: srcBase,
                    src_size: input.count,
                    state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, cAlgorithm)
                    == COMPRESSION_STATUS_OK else {
                    return nil
                }
                defer { compression_stream_destroy(&stream) }

                stream.src_ptr = srcBase
                stream.src_size = input.count
                stream.dst_ptr = dstBase
                stream.dst_size = maxOutputBytes

                let status = compression_stream_process(
                    &stream,
                    Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                )
                guard status == COMPRESSION_STATUS_END else { return nil }
                let produced = maxOutputBytes - stream.dst_size
                return produced > 0 && produced < maxOutputBytes ? produced : nil
            }
        }
        guard let written else { return nil }
        output.count = written
        return output
    }

    /// Fail-closed streaming decompression enforcing `expectedLength <= DroneLimits.maxOutputChunkBytes`
    /// before allocation, rejecting ratio bombs (extra output beyond `expectedLength`),
    /// truncated streams, and trailing garbage bytes.
    static func decompressBounded(
        _ compressed: Data,
        expectedLength: Int,
        algorithm: DroneOutputCompression
    ) throws -> Data {
        guard let cAlgorithm = algorithm.algorithm,
              expectedLength > 0,
              expectedLength <= DroneLimits.maxOutputChunkBytes,
              !compressed.isEmpty,
              compressed.count <= DroneLimits.maxOutputChunkBytes
        else { throw DroneProtocolError.malformedMessage }

        // Allocate `expectedLength + 1` so any stream that attempts to emit even
        // 1 byte beyond `expectedLength` is detected deterministically.
        let capacity = expectedLength + 1
        var output = Data(count: capacity)
        let decodedCount: Int? = compressed.withUnsafeBytes { srcRaw -> Int? in
            guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            return output.withUnsafeMutableBytes { dstRaw -> Int? in
                guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return nil
                }
                var stream = compression_stream(
                    dst_ptr: dstBase,
                    dst_size: capacity,
                    src_ptr: srcBase,
                    src_size: compressed.count,
                    state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, cAlgorithm)
                    == COMPRESSION_STATUS_OK else {
                    return nil
                }
                defer { compression_stream_destroy(&stream) }

                stream.src_ptr = srcBase
                stream.src_size = compressed.count
                stream.dst_ptr = dstBase
                stream.dst_size = capacity

                var status = COMPRESSION_STATUS_OK
                while status == COMPRESSION_STATUS_OK {
                    let prevSrc = stream.src_size
                    let prevDst = stream.dst_size
                    status = compression_stream_process(
                        &stream,
                        Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    )
                    if status == COMPRESSION_STATUS_OK,
                       stream.src_size == prevSrc && stream.dst_size == prevDst {
                        return nil
                    }
                    if status == COMPRESSION_STATUS_OK && stream.dst_size == 0 {
                        // Overflow / zip-bomb past `expectedLength`.
                        return nil
                    }
                }
                guard status == COMPRESSION_STATUS_END, stream.src_size == 0 else {
                    return nil
                }
                let produced = capacity - stream.dst_size
                return produced == expectedLength ? produced : nil
            }
        }
        guard let decodedCount, decodedCount == expectedLength else {
            throw DroneProtocolError.malformedMessage
        }
        output.count = expectedLength
        return output
    }
}
