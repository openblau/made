#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DroneCore
import DroneSupport
import Foundation

public enum DronePortableProtocolError: Error, Equatable, Sendable {
    case invalidAnnouncement
    case identityMismatch
    case unauthorizedPeer
    case selfPairing
    case negotiationFailed
    case malformedMessage
    case messageTooLarge
    case resourceLimit
    case rejectedRecord
    case storageFailed
}

public enum DronePortableLimits {
    public static let protocolVersion: UInt16 = 1
    public static let maxFrameBytes = 1_048_576
    public static let maxEnvelopeBytes = maxFrameBytes - 26
    public static let maxHandshakeBytes = 16 * 1_024
    public static let maxOutputChunkBytes = 64 * 1_024
    public static let maxInputBytes = 64 * 1_024
    public static let maxPipeInputBytes = 512 * 1_024
    public static let maxToolReadBytes = 512 * 1_024
    public static let maxToolEditBytes = 256 * 1_024
    public static let maxToolPathBytes = 512
    public static let maxWorkspaceIdBytes = 128
    public static let maxSyncChunkBytes = 512 * 1_024
    public static let maxTransferChunkBytes = 256 * 1_024
    public static let maxBenchmarkChunkBytes = 512 * 1_024
    public static let maxConnectionsPerWorker = 8
    public static let maxPairedWorkers = 32
    public static let heartbeatInterval: Duration = .seconds(5)
    public static let heartbeatTimeout: Duration = .seconds(15)
    public static let sessionResumeRetention: Duration = .seconds(60)
}

/// Forward-compatible protocol suite identifier aligned with `#509 (DRONE-REX-24)`
/// so Linux workers negotiate baseline pinned Noise IK (`x25519-chachapoly-v1`)
/// cleanly while remaining ready for versioned suite & key-rotation extensions.
public enum DroneKeyExchangeSuite: String, Codable, Equatable, Sendable {
    case x25519NoiseIKv1 = "x25519-noise-ik-v1"
}

// MARK: - Portable LZ4 Block + Apple COMPRESSION_LZ4 Wire Codec (`terminal.compress.v1`)

/// Pure-Swift, zero-dependency LZ4 block compressor and decompressor framed in
/// Apple's `COMPRESSION_LZ4` stream format (`bv41`/`bv4-`/`bv4$`) prefixed by a
/// 4-byte big-endian uncompressed length, matching `DroneTerminalCompression`
/// in `apple/Sources/Shared/DroneSessionMessages.swift` byte-for-byte.
/// Strictly enforces output size bounds before allocation to reject decompression bombs.
public enum DronePortableTerminalCompression {
    public static let minimumInputBytes = 256
    public static let maximumInputBytes = DronePortableLimits.maxOutputChunkBytes

    private static let magicCompressed: [UInt8] = [0x62, 0x76, 0x34, 0x31] // "bv41"
    private static let magicUncompressed: [UInt8] = [0x62, 0x76, 0x34, 0x2D] // "bv4-"
    private static let magicEnd: [UInt8] = [0x62, 0x76, 0x34, 0x24] // "bv4$"

    /// Encodes `data` into `[4B BE uncompLen]["bv41"][4B LE uncompLen][4B LE compLen][rawLZ4]["bv4$"]`.
    /// Returns `nil` if `data` is outside `256...65_536` bytes or does not shrink on the wire.
    public static func encode(_ data: Data) -> Data? {
        let count = data.count
        guard count >= minimumInputBytes, count <= maximumInputBytes else { return nil }
        let rawBlock = encodeRawLZ4Block(data)
        let framedSize = 4 + 4 + 4 + 4 + rawBlock.count + 4
        guard framedSize < count else { return nil }

        var out = Data(capacity: framedSize)
        appendBE32(UInt32(count), to: &out)
        out.append(contentsOf: magicCompressed)
        appendLE32(UInt32(count), to: &out)
        appendLE32(UInt32(rawBlock.count), to: &out)
        out.append(contentsOf: rawBlock)
        out.append(contentsOf: magicEnd)
        return out
    }

    /// Decodes a `terminal.compress.v1` payload (`4B BE expectedLength` + Apple `COMPRESSION_LZ4` stream),
    /// validating every length and block bound before allocating to prevent decompression bombs.
    public static func decode(_ data: Data) throws -> Data {
        guard data.count > 4 else { throw DronePortableProtocolError.malformedMessage }
        let expectedLength = Int(readBE32(data, at: data.startIndex))
        guard expectedLength >= minimumInputBytes,
              expectedLength <= maximumInputBytes,
              data.count < expectedLength
        else { throw DronePortableProtocolError.malformedMessage }

        var output = Data()
        output.reserveCapacity(expectedLength)
        var cursor = data.startIndex + 4
        var sawEnd = false

        while cursor < data.endIndex {
            guard data.endIndex - cursor >= 4 else {
                throw DronePortableProtocolError.malformedMessage
            }
            let m0 = data[cursor]
            let m1 = data[cursor + 1]
            let m2 = data[cursor + 2]
            let m3 = data[cursor + 3]
            cursor += 4

            if m0 == magicEnd[0], m1 == magicEnd[1], m2 == magicEnd[2], m3 == magicEnd[3] {
                sawEnd = true
                break
            } else if m0 == magicCompressed[0], m1 == magicCompressed[1], m2 == magicCompressed[2], m3 == magicCompressed[3] {
                guard data.endIndex - cursor >= 8 else {
                    throw DronePortableProtocolError.malformedMessage
                }
                let blockUncomp = Int(readLE32(data, at: cursor))
                let blockComp = Int(readLE32(data, at: cursor + 4))
                cursor += 8
                guard blockUncomp > 0,
                      blockUncomp <= expectedLength - output.count,
                      blockComp > 0,
                      blockComp <= data.endIndex - cursor
                else { throw DronePortableProtocolError.malformedMessage }
                let blockSlice = data[cursor ..< (cursor + blockComp)]
                cursor += blockComp
                let decodedBlock = try decodeRawLZ4Block(
                    blockSlice,
                    expectedOutputSize: blockUncomp,
                    maxOutputBytes: expectedLength - output.count
                )
                output.append(decodedBlock)
            } else if m0 == magicUncompressed[0], m1 == magicUncompressed[1], m2 == magicUncompressed[2], m3 == magicUncompressed[3] {
                guard data.endIndex - cursor >= 4 else {
                    throw DronePortableProtocolError.malformedMessage
                }
                let blockUncomp = Int(readLE32(data, at: cursor))
                cursor += 4
                guard blockUncomp > 0,
                      blockUncomp <= expectedLength - output.count,
                      blockUncomp <= data.endIndex - cursor
                else { throw DronePortableProtocolError.malformedMessage }
                output.append(data[cursor ..< (cursor + blockUncomp)])
                cursor += blockUncomp
            } else {
                throw DronePortableProtocolError.malformedMessage
            }
        }

        guard sawEnd, cursor == data.endIndex, output.count == expectedLength else {
            throw DronePortableProtocolError.malformedMessage
        }
        return output
    }

    /// Standard LZ4 raw block encoder (Yann Collet LZ4 Block Format).
    public static func encodeRawLZ4Block(_ data: Data) -> [UInt8] {
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            let count = src.count
            var out: [UInt8] = []
            out.reserveCapacity(count + (count / 255) + 16)

            let minMatch = 4
            let mfLimit = 12
            let lastLiterals = 5
            let maxDistance = 65_535
            let hashLog = 12
            let hashSize = 1 << hashLog

            @inline(__always)
            func readU32(_ index: Int) -> UInt32 {
                UInt32(src[index])
                    | (UInt32(src[index + 1]) << 8)
                    | (UInt32(src[index + 2]) << 16)
                    | (UInt32(src[index + 3]) << 24)
            }

            @inline(__always)
            func hash4(_ value: UInt32) -> Int {
                Int((value &* 2_654_435_761) >> (32 - hashLog))
            }

            @inline(__always)
            func appendExtraLength(_ length: Int) {
                var rem = length
                while rem >= 255 {
                    out.append(255)
                    rem -= 255
                }
                out.append(UInt8(rem))
            }

            if count < mfLimit {
                let token = UInt8(min(15, count) << 4)
                out.append(token)
                if count >= 15 { appendExtraLength(count - 15) }
                for i in 0 ..< count { out.append(src[i]) }
                return out
            }

            var table = [Int](repeating: -1, count: hashSize)
            let mflimitPos = count - mfLimit
            let matchLimit = count - lastLiterals
            var anchor = 0
            var ip = 0

            while ip <= mflimitPos {
                let seq = readU32(ip)
                let h = hash4(seq)
                let candidate = table[h]
                table[h] = ip

                if candidate >= 0, ip - candidate <= maxDistance, readU32(candidate) == seq {
                    var matchStart = ip
                    var refStart = candidate
                    while matchStart > anchor, refStart > 0, src[refStart - 1] == src[matchStart - 1] {
                        matchStart -= 1
                        refStart -= 1
                    }
                    var matchLen = min(matchLimit - matchStart, minMatch + (ip - matchStart))
                    while matchStart + matchLen < matchLimit,
                          src[refStart + matchLen] == src[matchStart + matchLen] {
                        matchLen += 1
                    }

                    let litLen = matchStart - anchor
                    let extraMatch = matchLen - minMatch
                    let token = UInt8((min(15, litLen) << 4) | min(15, extraMatch))
                    out.append(token)
                    if litLen >= 15 { appendExtraLength(litLen - 15) }
                    for i in anchor ..< matchStart { out.append(src[i]) }

                    let offset = matchStart - refStart
                    out.append(UInt8(offset & 0xFF))
                    out.append(UInt8((offset >> 8) & 0xFF))
                    if extraMatch >= 15 { appendExtraLength(extraMatch - 15) }

                    ip = matchStart + matchLen
                    anchor = ip
                    if ip <= mflimitPos {
                        table[hash4(readU32(ip - 2))] = ip - 2
                    }
                } else {
                    ip += 1
                }
            }

            let tailLen = count - anchor
            out.append(UInt8(min(15, tailLen) << 4))
            if tailLen >= 15 { appendExtraLength(tailLen - 15) }
            for i in anchor ..< count { out.append(src[i]) }
            return out
        }
    }

    /// Strictly bounded LZ4 raw block decoder. Rejects any malformed offset,
    /// truncated stream, integer overflow, or expansion past `expectedOutputSize` / `maxOutputBytes`.
    public static func decodeRawLZ4Block(
        _ data: Data,
        expectedOutputSize: Int,
        maxOutputBytes: Int = DronePortableTerminalCompression.maximumInputBytes
    ) throws -> Data {
        guard expectedOutputSize >= 0, expectedOutputSize <= maxOutputBytes else {
            throw DronePortableProtocolError.malformedMessage
        }
        if expectedOutputSize == 0 {
            guard data.isEmpty else { throw DronePortableProtocolError.malformedMessage }
            return Data()
        }
        guard !data.isEmpty else { throw DronePortableProtocolError.malformedMessage }

        return try data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            var out: [UInt8] = []
            out.reserveCapacity(expectedOutputSize)
            var ip = 0
            let iend = src.count

            while ip < iend {
                let token = src[ip]
                ip += 1

                var litLen = Int(token >> 4)
                if litLen == 15 {
                    while true {
                        guard ip < iend else { throw DronePortableProtocolError.malformedMessage }
                        let extra = Int(src[ip])
                        ip += 1
                        guard litLen <= expectedOutputSize - out.count - extra else {
                            throw DronePortableProtocolError.malformedMessage
                        }
                        litLen += extra
                        if extra < 255 { break }
                    }
                }
                guard litLen <= iend - ip, litLen <= expectedOutputSize - out.count else {
                    throw DronePortableProtocolError.malformedMessage
                }
                if litLen > 0 {
                    out.append(contentsOf: src[ip ..< (ip + litLen)])
                    ip += litLen
                }
                if ip == iend { break }

                guard iend - ip >= 2 else { throw DronePortableProtocolError.malformedMessage }
                let offset = Int(src[ip]) | (Int(src[ip + 1]) << 8)
                ip += 2
                guard offset > 0, offset <= out.count else {
                    throw DronePortableProtocolError.malformedMessage
                }

                var matchLen = Int(token & 0x0F) + 4
                if (token & 0x0F) == 15 {
                    while true {
                        guard ip < iend else { throw DronePortableProtocolError.malformedMessage }
                        let extra = Int(src[ip])
                        ip += 1
                        guard matchLen <= expectedOutputSize - out.count - extra else {
                            throw DronePortableProtocolError.malformedMessage
                        }
                        matchLen += extra
                        if extra < 255 { break }
                    }
                }
                guard matchLen <= expectedOutputSize - out.count else {
                    throw DronePortableProtocolError.malformedMessage
                }

                var matchPos = out.count - offset
                for _ in 0 ..< matchLen {
                    out.append(out[matchPos])
                    matchPos += 1
                }
            }

            guard ip == iend, out.count == expectedOutputSize else {
                throw DronePortableProtocolError.malformedMessage
            }
            return Data(out)
        }
    }

    private static func appendBE32(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendLE32(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

// MARK: - Portable Tool Lease & Wire Framing (`binary.v1` 0x01 + `binary.v2` 0x02)

public struct DronePortableJobID: Codable, Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Exact 88-byte binary and JSON schema match for `DroneToolLease`.
public struct DronePortableToolLease: Codable, Equatable, Sendable {
    public static let binaryBytes = 88

    public let id: UUID
    public let controllerID: UUID
    public let droneID: UUID
    public let jobID: DronePortableJobID
    public let workspaceID: UUID
    public let expiresAt: TimeInterval

    public init(
        id: UUID,
        controllerID: UUID,
        droneID: UUID,
        jobID: DronePortableJobID,
        workspaceID: UUID,
        expiresAt: TimeInterval
    ) {
        self.id = id
        self.controllerID = controllerID
        self.droneID = droneID
        self.jobID = jobID
        self.workspaceID = workspaceID
        self.expiresAt = expiresAt
    }
}

/// Wire-compatible JSON envelope matching macOS Pilot's `DroneEnvelope` for
/// heartbeats, raw-PTY terminal sessions, plain pipes, jobs, file reads,
/// binary framing (`binary.v1`, `binary.v2`), flow control (`flow.v1`),
/// and verified workspace harvest over pinned Noise IK TCP.
public struct DroneWireEnvelope: Codable, Equatable, Sendable {
    public let version: UInt16
    public let kind: String
    public let requestID: UUID?
    public let sessionID: UUID?
    public let lease: DronePortableToolLease?
    public let idempotencyKey: String?
    public let body: [String: DroneWireValue]

    private enum CodingKeys: String, CodingKey {
        case version
        case kind
        case requestID
        case sessionID
        case lease
        case idempotencyKey
        case body
    }

    private struct WrappedSessionID: Codable {
        let rawValue: UUID
    }

    public init(
        version: UInt16 = 1,
        kind: String,
        requestID: UUID? = nil,
        sessionID: UUID? = nil,
        lease: DronePortableToolLease? = nil,
        idempotencyKey: String? = nil,
        body: [String: DroneWireValue] = [:]
    ) {
        self.version = version
        self.kind = kind
        self.requestID = requestID
        self.sessionID = sessionID
        self.lease = lease
        self.idempotencyKey = idempotencyKey
        self.body = body
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(UInt16.self, forKey: .version)
        kind = try container.decode(String.self, forKey: .kind)
        requestID = try container.decodeIfPresent(UUID.self, forKey: .requestID)
        if let rawUUID = try? container.decodeIfPresent(UUID.self, forKey: .sessionID) {
            sessionID = rawUUID
        } else if let wrapped = try? container.decodeIfPresent(WrappedSessionID.self, forKey: .sessionID) {
            sessionID = wrapped.rawValue
        } else {
            sessionID = nil
        }
        lease = try container.decodeIfPresent(DronePortableToolLease.self, forKey: .lease)
        idempotencyKey = try container.decodeIfPresent(String.self, forKey: .idempotencyKey)
        if let dict = try? container.decode([String: DroneWireValue].self, forKey: .body) {
            body = dict
        } else if let scalarInt = try? container.decode(Int64.self, forKey: .body) {
            body = ["bytes": .integer(scalarInt)]
        } else {
            body = [:]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(requestID, forKey: .requestID)
        try container.encodeIfPresent(sessionID, forKey: .sessionID)
        try container.encodeIfPresent(lease, forKey: .lease)
        try container.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
        if kind == "windowUpdate", let bytes = body["bytes"]?.intValue {
            try container.encode(bytes, forKey: .body)
        } else {
            try container.encode(body, forKey: .body)
        }
    }
}

public enum DroneWireValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int64.self) {
            self = .integer(v)
        } else if let v = try? container.decode(Double.self) {
            self = .number(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([Self].self) {
            self = .array(v)
        } else {
            self = .object(try container.decode([String: Self].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    public var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
    public var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    public var intValue: Int64? { if case .integer(let v) = self { return v }; return nil }
    public var doubleValue: Double? {
        switch self {
        case .number(let v): return v
        case .integer(let v): return Double(v)
        default: return nil
        }
    }
    public var objectValue: [String: Self]? { if case .object(let v) = self { return v }; return nil }
    public var arrayValue: [Self]? { if case .array(let v) = self { return v }; return nil }

    public static func from<T: Encodable>(_ value: T) throws -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try JSONDecoder().decode(Self.self, from: encoder.encode(value))
    }
}

/// Byte-for-byte portable implementation of `binary.v1` (magic `0x01`, 10 kinds)
/// and `binary.v2` (magic `0x02`, 7 control kinds) matching `DroneProtocol.swift`
/// and `DroneSessionMessages.swift`.
public enum DronePortableWireCodec {
    public static let binaryV1Magic: UInt8 = 0x01
    public static let binaryV2Magic: UInt8 = 0x02

    public enum BinaryV1Kind: UInt8, Sendable {
        case output = 1
        case input = 2
        case toolOutput = 3
        case toolReadResult = 4
        case toolEdit = 5
        case toolSync = 6
        case benchmarkProbe = 7
        case transferChunk = 8
        case execOutput = 9
        case execInput = 10
    }

    public enum BinaryV2Tag: UInt8, Sendable {
        case ack = 1
        case acknowledge = 2
        case windowUpdate = 3
        case heartbeat = 4
        case resize = 5
        case toolSyncChunkAck = 6
        case benchmarkAck = 7
    }

    /// Fast direct binary encoder for `.output` avoiding Base64/JSON overhead on
    /// hot terminal/pipe streams. Compresses `>= 256 B` chunks with portable LZ4
    /// when `compressTerminal` is true.
    public static func encodeOutputBinary(
        sessionID: UUID,
        sequence: UInt64,
        offset: UInt64,
        data: Data,
        isFinal: Bool,
        compressTerminal: Bool
    ) throws -> Data {
        guard data.count <= DronePortableLimits.maxOutputChunkBytes,
              !data.isEmpty || isFinal
        else { throw DronePortableProtocolError.malformedMessage }
        let compressed = compressTerminal ? DronePortableTerminalCompression.encode(data) : nil
        let payload = compressed ?? data
        var out = Data(capacity: 36 + payload.count)
        out.append(binaryV1Magic)
        out.append(BinaryV1Kind.output.rawValue)
        out.append(isFinal ? 1 : 0)
        out.append(compressed == nil ? 0 : 1)
        appendUUID(sessionID, to: &out)
        appendBE64(sequence, to: &out)
        appendBE64(offset, to: &out)
        out.append(payload)
        return out
    }

    public static func encodeNegotiated(
        _ envelope: DroneWireEnvelope,
        allowBinary: Bool,
        allowControl: Bool = false,
        compressTerminal: Bool = false
    ) throws -> Data {
        if allowControl, let control = try encodeBinaryV2(envelope) {
            guard control.count <= DronePortableLimits.maxEnvelopeBytes else {
                throw DronePortableProtocolError.messageTooLarge
            }
            return control
        }
        if allowBinary, let binary = try encodeBinaryV1(envelope, compressTerminal: compressTerminal) {
            guard binary.count <= DronePortableLimits.maxEnvelopeBytes else {
                throw DronePortableProtocolError.messageTooLarge
            }
            return binary
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(envelope)
        guard json.count <= DronePortableLimits.maxEnvelopeBytes else {
            throw DronePortableProtocolError.messageTooLarge
        }
        return json
    }

    public static func decodeNegotiated(
        _ data: Data,
        allowBinary: Bool,
        allowControl: Bool = false,
        compressTerminal: Bool = false
    ) throws -> DroneWireEnvelope {
        guard !data.isEmpty else { throw DronePortableProtocolError.malformedMessage }
        guard data.count <= DronePortableLimits.maxEnvelopeBytes else {
            throw DronePortableProtocolError.messageTooLarge
        }
        let first = data[data.startIndex]
        if allowControl, first == binaryV2Magic {
            return try decodeBinaryV2(data)
        }
        if allowBinary, first == binaryV1Magic {
            return try decodeBinaryV1(data, compressTerminal: compressTerminal)
        }
        do {
            return try JSONDecoder().decode(DroneWireEnvelope.self, from: data)
        } catch {
            throw DronePortableProtocolError.malformedMessage
        }
    }

    // MARK: - binary.v2 (0x02)

    public static func encodeBinaryV2(_ envelope: DroneWireEnvelope) throws -> Data? {
        var payload = Data()
        let tag: BinaryV2Tag
        switch envelope.kind {
        case "ack":
            guard envelope.body.isEmpty else { return nil }
            tag = .ack
        case "heartbeat":
            guard envelope.body.isEmpty else { return nil }
            tag = .heartbeat
        case "acknowledge":
            guard let seq = envelope.body["afterSequence"]?.intValue.flatMap(UInt64.init(exactly:)),
                  let off = envelope.body["afterOffset"]?.intValue.flatMap(UInt64.init(exactly:))
            else { return nil }
            tag = .acknowledge
            appendBE64(seq, to: &payload)
            appendBE64(off, to: &payload)
        case "windowUpdate":
            guard let rawBytes = envelope.body["bytes"]?.intValue,
                  let bytes = UInt32(exactly: rawBytes),
                  bytes > 0, Int(bytes) <= DronePortableLimits.maxEnvelopeBytes
            else { return nil }
            tag = .windowUpdate
            appendBE32(bytes, to: &payload)
        case "resize":
            guard envelope.body["pixelWidth"] == nil, envelope.body["pixelHeight"] == nil,
                  let cols = envelope.body["columns"]?.intValue.flatMap(UInt16.init(exactly:)),
                  let rows = envelope.body["rows"]?.intValue.flatMap(UInt16.init(exactly:)),
                  cols > 0, rows > 0
            else { return nil }
            tag = .resize
            appendBE16(cols, to: &payload)
            appendBE16(rows, to: &payload)
        case "toolSyncChunkAck":
            guard let idStr = envelope.body["transfer_id"]?.stringValue ?? envelope.body["transferId"]?.stringValue,
                  let transferId = UUID(uuidString: idStr),
                  let idx = (envelope.body["chunk_index"]?.intValue ?? envelope.body["chunkIndex"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let rec = (envelope.body["received_bytes"]?.intValue ?? envelope.body["receivedBytes"]?.intValue).flatMap(UInt32.init(exactly:))
            else { return nil }
            tag = .toolSyncChunkAck
            appendUUID(transferId, to: &payload)
            appendBE32(idx, to: &payload)
            appendBE32(rec, to: &payload)
        case "benchmarkAck":
            guard let idStr = envelope.body["probe_id"]?.stringValue ?? envelope.body["probeId"]?.stringValue,
                  let probeId = UUID(uuidString: idStr),
                  let idx = (envelope.body["chunk_index"]?.intValue ?? envelope.body["chunkIndex"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let rec = (envelope.body["received_bytes"]?.intValue ?? envelope.body["receivedBytes"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let total = (envelope.body["total_received_bytes"]?.intValue ?? envelope.body["totalReceivedBytes"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let complete = envelope.body["complete"]?.boolValue
            else { return nil }
            tag = .benchmarkAck
            appendUUID(probeId, to: &payload)
            appendBE32(idx, to: &payload)
            appendBE32(rec, to: &payload)
            appendBE32(total, to: &payload)
            payload.append(complete ? 1 : 0)
            let serverMs = envelope.body["server_processing_ms"]?.doubleValue ?? envelope.body["serverProcessingMs"]?.doubleValue
            payload.append(serverMs == nil ? 0 : 1)
            if let serverMs { appendBE64(serverMs.bitPattern, to: &payload) }
            if let digest = envelope.body["payload_sha256"]?.stringValue ?? envelope.body["payloadSHA256"]?.stringValue {
                guard digest.utf8.count == 64 else { return nil }
                payload.append(contentsOf: digest.utf8)
            }
        default:
            return nil
        }

        var flags: UInt8 = 0
        if envelope.requestID != nil { flags |= 1 }
        if envelope.sessionID != nil { flags |= 2 }
        if envelope.lease != nil { flags |= 4 }
        if envelope.idempotencyKey != nil { flags |= 8 }

        var frame = Data([binaryV2Magic, tag.rawValue, flags])
        if let req = envelope.requestID { appendUUID(req, to: &frame) }
        if let sid = envelope.sessionID { appendUUID(sid, to: &frame) }
        if let lease = envelope.lease { appendLease(lease, to: &frame) }
        if let key = envelope.idempotencyKey {
            let keyBytes = Data(key.utf8)
            guard let len = UInt16(exactly: keyBytes.count), len <= 128 else {
                throw DronePortableProtocolError.resourceLimit
            }
            appendBE16(len, to: &frame)
            frame.append(keyBytes)
        }
        frame.append(payload)
        return frame
    }

    public static func decodeBinaryV2(_ data: Data) throws -> DroneWireEnvelope {
        var cursor = data.startIndex
        func take(_ count: Int) throws -> Int {
            guard count >= 0, count <= data.endIndex - cursor else {
                throw DronePortableProtocolError.malformedMessage
            }
            defer { cursor += count }
            return cursor
        }
        func readFlag() throws -> Bool {
            switch data[try take(1)] {
            case 0: return false
            case 1: return true
            default: throw DronePortableProtocolError.malformedMessage
            }
        }
        func readUTF8(_ count: Int) throws -> String {
            let start = try take(count)
            guard let value = String(data: data[start ..< cursor], encoding: .utf8) else {
                throw DronePortableProtocolError.malformedMessage
            }
            return value
        }

        guard data[try take(1)] == binaryV2Magic,
              let tag = BinaryV2Tag(rawValue: data[try take(1)])
        else { throw DronePortableProtocolError.malformedMessage }
        let flags = data[try take(1)]
        guard flags < 16 else { throw DronePortableProtocolError.malformedMessage }

        let requestID = (flags & 1) == 0 ? nil : readUUID(data, at: try take(16))
        let sessionID = (flags & 2) == 0 ? nil : readUUID(data, at: try take(16))
        let lease = (flags & 4) == 0 ? nil : readLease(data, at: try take(DronePortableToolLease.binaryBytes))
        let idempotencyKey: String?
        if (flags & 8) != 0 {
            let len = Int(readBE16(data, at: try take(2)))
            guard len <= 128 else { throw DronePortableProtocolError.malformedMessage }
            idempotencyKey = try readUTF8(len)
        } else {
            idempotencyKey = nil
        }

        let kind: String
        var body: [String: DroneWireValue] = [:]
        switch tag {
        case .ack:
            kind = "ack"
        case .heartbeat:
            kind = "heartbeat"
        case .acknowledge:
            kind = "acknowledge"
            let seq = readBE64(data, at: try take(8))
            let off = readBE64(data, at: try take(8))
            body = [
                "afterSequence": .integer(Int64(bitPattern: seq)),
                "afterOffset": .integer(Int64(bitPattern: off)),
            ]
        case .windowUpdate:
            kind = "windowUpdate"
            let bytes = Int(readBE32(data, at: try take(4)))
            guard (1 ... DronePortableLimits.maxEnvelopeBytes).contains(bytes) else {
                throw DronePortableProtocolError.malformedMessage
            }
            body = ["bytes": .integer(Int64(bytes))]
        case .resize:
            kind = "resize"
            let cols = readBE16(data, at: try take(2))
            let rows = readBE16(data, at: try take(2))
            body = ["columns": .integer(Int64(cols)), "rows": .integer(Int64(rows))]
        case .toolSyncChunkAck:
            kind = "toolSyncChunkAck"
            let transferId = readUUID(data, at: try take(16))
            let chunkIndex = readBE32(data, at: try take(4))
            let receivedBytes = readBE32(data, at: try take(4))
            body = [
                "transfer_id": .string(transferId.uuidString),
                "chunk_index": .integer(Int64(chunkIndex)),
                "received_bytes": .integer(Int64(receivedBytes)),
            ]
        case .benchmarkAck:
            kind = "benchmarkAck"
            let probeId = readUUID(data, at: try take(16))
            let chunkIndex = readBE32(data, at: try take(4))
            let receivedBytes = readBE32(data, at: try take(4))
            let totalReceivedBytes = readBE32(data, at: try take(4))
            let complete = try readFlag()
            let hasTime = try readFlag()
            var fields: [String: DroneWireValue] = [
                "probe_id": .string(probeId.uuidString),
                "chunk_index": .integer(Int64(chunkIndex)),
                "received_bytes": .integer(Int64(receivedBytes)),
                "total_received_bytes": .integer(Int64(totalReceivedBytes)),
                "complete": .bool(complete),
            ]
            if hasTime {
                let ms = Double(bitPattern: readBE64(data, at: try take(8)))
                fields["server_processing_ms"] = .number(ms)
            }
            if cursor < data.endIndex {
                fields["payload_sha256"] = .string(try readUTF8(64))
            }
            body = fields
        }

        guard cursor == data.endIndex else { throw DronePortableProtocolError.malformedMessage }
        return DroneWireEnvelope(
            kind: kind,
            requestID: requestID,
            sessionID: sessionID,
            lease: lease,
            idempotencyKey: idempotencyKey,
            body: body
        )
    }

    // MARK: - binary.v1 (0x01)

    public static func encodeBinaryV1(_ envelope: DroneWireEnvelope, compressTerminal: Bool) throws -> Data? {
        switch envelope.kind {
        case "output":
            guard let sessionID = envelope.sessionID,
                  let seq = envelope.body["sequence"]?.intValue.map(UInt64.init(bitPattern:)),
                  let off = envelope.body["offset"]?.intValue.map(UInt64.init(bitPattern:)),
                  let b64 = envelope.body["data"]?.stringValue,
                  let bytes = Data(base64Encoded: b64)
            else { return nil }
            let isFinal = envelope.body["isFinal"]?.boolValue ?? false
            return try encodeOutputBinary(
                sessionID: sessionID,
                sequence: seq,
                offset: off,
                data: bytes,
                isFinal: isFinal,
                compressTerminal: compressTerminal
            )

        case "input":
            guard let requestID = envelope.requestID,
                  let sessionID = envelope.sessionID,
                  let b64 = envelope.body["data"]?.stringValue,
                  let bytes = Data(base64Encoded: b64)
            else { return nil }
            let offset = envelope.body["offset"]?.intValue.map(UInt64.init(bitPattern:))
            let isFinal = envelope.body["isFinal"]?.boolValue ?? false
            guard (!isFinal || offset != nil),
                  (!bytes.isEmpty || isFinal),
                  bytes.count <= (offset == nil ? DronePortableLimits.maxInputBytes : DronePortableLimits.maxPipeInputBytes)
            else { return nil }
            var out = Data(capacity: (offset == nil ? 36 : 44) + bytes.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.input.rawValue)
            out.append(offset == nil ? 0 : 1)
            out.append(isFinal ? 1 : 0)
            appendUUID(requestID, to: &out)
            appendUUID(sessionID, to: &out)
            if let offset { appendBE64(offset, to: &out) }
            out.append(bytes)
            return out

        case "toolOutput":
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey,
                  let seq = envelope.body["sequence"]?.intValue.map(UInt64.init(bitPattern:)),
                  let off = envelope.body["offset"]?.intValue.map(UInt64.init(bitPattern:)),
                  let streamName = envelope.body["stream"]?.stringValue,
                  let b64 = envelope.body["data"]?.stringValue,
                  let bytes = Data(base64Encoded: b64),
                  !bytes.isEmpty, bytes.count <= DronePortableLimits.maxOutputChunkBytes
            else { return nil }
            let streamTag: UInt8
            switch streamName {
            case "standardOutput": streamTag = 1
            case "standardError": streamTag = 2
            case "diff": streamTag = 3
            default: return nil
            }
            let truncated = envelope.body["truncated"]?.boolValue ?? false
            let keyBytes = Data(key.utf8)
            guard let keyLen = UInt16(exactly: keyBytes.count), keyLen <= 128 else { return nil }
            var out = Data(capacity: 4 + 16 + DronePortableToolLease.binaryBytes + 16 + 2 + keyBytes.count + bytes.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.toolOutput.rawValue)
            out.append(streamTag)
            out.append(truncated ? 1 : 0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE64(seq, to: &out)
            appendBE64(off, to: &out)
            appendBE16(keyLen, to: &out)
            out.append(keyBytes)
            out.append(bytes)
            return out

        case "toolReadResult":
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey,
                  let b64 = envelope.body["data"]?.stringValue,
                  let bytes = Data(base64Encoded: b64),
                  bytes.count <= DronePortableLimits.maxToolReadBytes
            else { return nil }
            let truncated = envelope.body["truncated"]?.boolValue ?? false
            let keyBytes = Data(key.utf8)
            guard let keyLen = UInt16(exactly: keyBytes.count), keyLen <= 128 else { return nil }
            var out = Data(capacity: 4 + 16 + DronePortableToolLease.binaryBytes + 2 + keyBytes.count + bytes.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.toolReadResult.rawValue)
            out.append(truncated ? 1 : 0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE16(keyLen, to: &out)
            out.append(keyBytes)
            out.append(bytes)
            return out

        case "toolEdit":
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey,
                  let path = envelope.body["path"]?.stringValue,
                  let oldB64 = envelope.body["oldData"]?.stringValue,
                  let newB64 = envelope.body["newData"]?.stringValue,
                  let oldData = Data(base64Encoded: oldB64),
                  let newData = Data(base64Encoded: newB64)
            else { return nil }
            let keyBytes = Data(key.utf8)
            let pathBytes = Data(path.utf8)
            let shaBytes = envelope.body["expectedSHA256"]?.stringValue.map { Data($0.utf8) }
            guard let keyLen = UInt16(exactly: keyBytes.count), keyLen <= 128,
                  let pathLen = UInt16(exactly: pathBytes.count), Int(pathLen) <= DronePortableLimits.maxToolPathBytes,
                  let oldLen = UInt32(exactly: oldData.count), oldLen > 0, Int(oldLen) <= DronePortableLimits.maxToolEditBytes,
                  let newLen = UInt32(exactly: newData.count), Int(newLen) <= DronePortableLimits.maxToolEditBytes,
                  shaBytes == nil || shaBytes?.count == 64
            else { return nil }
            var out = Data(
                capacity: 4 + 16 + DronePortableToolLease.binaryBytes + 2 + keyBytes.count
                    + 2 + pathBytes.count + (shaBytes?.count ?? 0) + 8 + oldData.count + newData.count
            )
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.toolEdit.rawValue)
            out.append(shaBytes != nil ? 1 : 0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE16(keyLen, to: &out)
            out.append(keyBytes)
            appendBE16(pathLen, to: &out)
            out.append(pathBytes)
            if let shaBytes { out.append(shaBytes) }
            appendBE32(oldLen, to: &out)
            out.append(oldData)
            appendBE32(newLen, to: &out)
            out.append(newData)
            return out

        case "toolSync":
            guard let requestID = envelope.requestID,
                  let lease = envelope.lease,
                  let key = envelope.idempotencyKey,
                  let workspaceId = envelope.body["workspace_id"]?.stringValue,
                  let bundleB64 = envelope.body["bundle"]?.stringValue,
                  let bundle = Data(base64Encoded: bundleB64),
                  !bundle.isEmpty, bundle.count <= DronePortableLimits.maxSyncChunkBytes,
                  let tip = envelope.body["tip"]?.stringValue
            else { return nil }
            let keyBytes = Data(key.utf8)
            let wsBytes = Data(workspaceId.utf8)
            let tipBytes = Data(tip.utf8)
            let baseRefBytes = envelope.body["base_ref"]?.stringValue.map { Data($0.utf8) }
            let transferId = envelope.body["transfer_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            let totalBytes = envelope.body["total_bytes"]?.intValue.flatMap(UInt64.init(exactly:))
            let shaBytes = envelope.body["bundle_sha256"]?.stringValue.map { Data($0.utf8) }
            let compression = envelope.body["compression"]?.stringValue ?? "none"
            let windowed = envelope.body["windowed"]?.boolValue ?? false
            let cleanPolicy = envelope.body["clean_policy"]?.stringValue ?? "preserveIgnored"
            let chunkIndex = UInt32(clamping: envelope.body["chunk_index"]?.intValue ?? 0)
            let totalChunks = UInt32(clamping: envelope.body["total_chunks"]?.intValue ?? 1)
            guard let keyLen = UInt16(exactly: keyBytes.count), keyLen <= 128,
                  let wsLen = UInt16(exactly: wsBytes.count), Int(wsLen) <= DronePortableLimits.maxWorkspaceIdBytes,
                  let tipLen = UInt8(exactly: tipBytes.count), tipLen == 40 || tipLen == 64,
                  baseRefBytes == nil || (UInt16(exactly: baseRefBytes?.count ?? 0) != nil && (baseRefBytes?.count ?? 0) <= 256),
                  shaBytes == nil || shaBytes?.count == 64
            else { return nil }
            var flags: UInt8 = compression == "zstd" ? 1 : 0
            if compression == "lzfse" { flags |= (1 << 6) }
            if baseRefBytes != nil { flags |= (1 << 1) }
            if transferId != nil { flags |= (1 << 2) }
            if totalBytes != nil { flags |= (1 << 3) }
            if shaBytes != nil { flags |= (1 << 4) }
            if windowed { flags |= (1 << 5) }
            if cleanPolicy == "cleanAll" { flags |= (1 << 7) }
            var out = Data(
                capacity: 4 + 16 + DronePortableToolLease.binaryBytes + 2 + keyBytes.count
                    + 2 + wsBytes.count + 1 + tipBytes.count + 8 + (baseRefBytes.map { 2 + $0.count } ?? 0)
                    + (transferId != nil ? 16 : 0) + (totalBytes != nil ? 8 : 0)
                    + (shaBytes?.count ?? 0) + bundle.count
            )
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.toolSync.rawValue)
            out.append(flags)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendLease(lease, to: &out)
            appendBE16(keyLen, to: &out)
            out.append(keyBytes)
            appendBE16(wsLen, to: &out)
            out.append(wsBytes)
            out.append(tipLen)
            out.append(tipBytes)
            appendBE32(chunkIndex, to: &out)
            appendBE32(totalChunks, to: &out)
            if let baseRefBytes, let len = UInt16(exactly: baseRefBytes.count) {
                appendBE16(len, to: &out)
                out.append(baseRefBytes)
            }
            if let transferId { appendUUID(transferId, to: &out) }
            if let totalBytes { appendBE64(totalBytes, to: &out) }
            if let shaBytes { out.append(shaBytes) }
            out.append(bundle)
            return out

        case "benchmarkProbe":
            guard let requestID = envelope.requestID,
                  let idStr = envelope.body["probe_id"]?.stringValue ?? envelope.body["probeId"]?.stringValue,
                  let probeId = UUID(uuidString: idStr),
                  let chunkIndex = (envelope.body["chunk_index"]?.intValue ?? envelope.body["chunkIndex"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let totalChunks = (envelope.body["total_chunks"]?.intValue ?? envelope.body["totalChunks"]?.intValue).flatMap(UInt32.init(exactly:)),
                  let totalBytes = (envelope.body["total_bytes"]?.intValue ?? envelope.body["totalBytes"]?.intValue).flatMap(UInt64.init(exactly:)),
                  let payloadB64 = envelope.body["payload"]?.stringValue,
                  let payload = Data(base64Encoded: payloadB64),
                  !payload.isEmpty, payload.count <= DronePortableLimits.maxBenchmarkChunkBytes
            else { return nil }
            var out = Data(capacity: 52 + payload.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.benchmarkProbe.rawValue)
            out.append(0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendUUID(probeId, to: &out)
            appendBE32(chunkIndex, to: &out)
            appendBE32(totalChunks, to: &out)
            appendBE64(totalBytes, to: &out)
            out.append(payload)
            return out

        case "transferChunk":
            let fields = envelope.body["chunk"]?.objectValue ?? envelope.body
            guard let requestID = envelope.requestID,
                  let idStr = fields["id"]?.stringValue,
                  let transferId = UUID(uuidString: idStr),
                  let rawOffset = fields["offset"]?.intValue, rawOffset >= 0,
                  let b64 = fields["data"]?.stringValue,
                  let payload = Data(base64Encoded: b64),
                  !payload.isEmpty, payload.count <= DronePortableLimits.maxTransferChunkBytes
            else { return nil }
            let hasNoSession = envelope.sessionID == nil
            let sessionUUID = envelope.sessionID ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            let flags: UInt8 = hasNoSession ? 2 : 0
            var out = Data(capacity: 60 + payload.count)
            out.append(contentsOf: [binaryV1Magic, BinaryV1Kind.transferChunk.rawValue, flags, 0])
            appendUUID(requestID, to: &out)
            appendUUID(sessionUUID, to: &out)
            appendUUID(transferId, to: &out)
            appendBE64(UInt64(rawOffset), to: &out)
            out.append(payload)
            return out

        case "execOutput":
            let fields = envelope.body["output"]?.objectValue ?? envelope.body
            guard let sessionID = envelope.sessionID,
                  let seq = fields["sequence"]?.intValue.map(UInt64.init(bitPattern:)),
                  let rawStream = fields["stream"]?.intValue,
                  let stream = UInt8(exactly: rawStream), stream == 1 || stream == 2,
                  let b64 = fields["data"]?.stringValue,
                  let payload = Data(base64Encoded: b64),
                  !payload.isEmpty, payload.count <= DronePortableLimits.maxOutputChunkBytes
            else { return nil }
            var out = Data(capacity: 28 + payload.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.execOutput.rawValue)
            out.append(stream)
            out.append(0)
            appendUUID(sessionID, to: &out)
            appendBE64(seq, to: &out)
            out.append(payload)
            return out

        case "execInput":
            let fields = envelope.body["input"]?.objectValue ?? envelope.body
            guard let requestID = envelope.requestID,
                  let sessionID = envelope.sessionID,
                  let b64 = fields["data"]?.stringValue,
                  let payload = Data(base64Encoded: b64)
            else { return nil }
            let offset = fields["offset"]?.intValue.map(UInt64.init(bitPattern:))
            let isFinal = fields["isFinal"]?.boolValue ?? false
            guard (!payload.isEmpty || isFinal), payload.count <= DronePortableLimits.maxInputBytes else { return nil }
            var out = Data(capacity: (offset == nil ? 36 : 44) + payload.count)
            out.append(binaryV1Magic)
            out.append(BinaryV1Kind.execInput.rawValue)
            out.append(offset == nil ? 0 : 1)
            out.append(isFinal ? 1 : 0)
            appendUUID(requestID, to: &out)
            appendUUID(sessionID, to: &out)
            if let offset { appendBE64(offset, to: &out) }
            out.append(payload)
            return out

        default:
            return nil
        }
    }

    public static func decodeBinaryV1(_ data: Data, compressTerminal: Bool) throws -> DroneWireEnvelope {
        guard data.count >= 4 else { throw DronePortableProtocolError.malformedMessage }
        let base = data.startIndex
        guard data[base] == binaryV1Magic,
              let kind = BinaryV1Kind(rawValue: data[base + 1])
        else { throw DronePortableProtocolError.malformedMessage }
        let b2 = data[base + 2]
        let b3 = data[base + 3]

        switch kind {
        case .output:
            guard data.count >= 36, b2 <= 1, b3 == 0 || (b3 == 1 && compressTerminal) else {
                throw DronePortableProtocolError.malformedMessage
            }
            let rawPayloadCount = data.count - 36
            guard rawPayloadCount <= DronePortableLimits.maxOutputChunkBytes else {
                throw DronePortableProtocolError.malformedMessage
            }
            let sessionID = readUUID(data, at: base + 4)
            let sequence = readBE64(data, at: base + 20)
            let offset = readBE64(data, at: base + 28)
            let rawBytes = Data(data[(base + 36)...])
            let payload = b3 == 1 ? try DronePortableTerminalCompression.decode(rawBytes) : rawBytes
            guard !payload.isEmpty || b2 == 1, payload.count <= DronePortableLimits.maxOutputChunkBytes else {
                throw DronePortableProtocolError.malformedMessage
            }
            return DroneWireEnvelope(
                kind: "output",
                sessionID: sessionID,
                body: [
                    "sequence": .integer(Int64(bitPattern: sequence)),
                    "offset": .integer(Int64(bitPattern: offset)),
                    "data": .string(payload.base64EncodedString()),
                    "isFinal": .bool(b2 == 1),
                ]
            )

        case .input:
            let headerBytes = b2 == 1 ? 44 : 36
            guard data.count >= headerBytes, b2 <= 1, b3 == 0 || (b2 == 1 && b3 == 1) else {
                throw DronePortableProtocolError.malformedMessage
            }
            let payloadCount = data.count - headerBytes
            guard payloadCount > 0 || b3 == 1,
                  payloadCount <= (b2 == 1 ? DronePortableLimits.maxPipeInputBytes : DronePortableLimits.maxInputBytes)
            else { throw DronePortableProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let sessionID = readUUID(data, at: base + 20)
            let payload = Data(data[(base + headerBytes)...])
            var body: [String: DroneWireValue] = ["data": .string(payload.base64EncodedString())]
            if b2 == 1 {
                body["offset"] = .integer(Int64(bitPattern: readBE64(data, at: base + 36)))
            }
            if b3 == 1 {
                body["isFinal"] = .bool(true)
            }
            return DroneWireEnvelope(kind: "input", requestID: requestID, sessionID: sessionID, body: body)

        case .toolOutput:
            guard b3 <= 1 else { throw DronePortableProtocolError.malformedMessage }
            let streamName: String
            switch b2 {
            case 1: streamName = "standardOutput"
            case 2: streamName = "standardError"
            case 3: streamName = "diff"
            default: throw DronePortableProtocolError.malformedMessage
            }
            let headerEnd = base + 4 + 16 + DronePortableToolLease.binaryBytes + 16 + 2
            guard data.endIndex >= headerEnd else { throw DronePortableProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let sequence = readBE64(data, at: base + 108)
            let offset = readBE64(data, at: base + 116)
            let keyLen = Int(readBE16(data, at: base + 124))
            guard keyLen <= 128, data.endIndex >= headerEnd + keyLen,
                  let key = String(data: data[headerEnd ..< (headerEnd + keyLen)], encoding: .utf8)
            else { throw DronePortableProtocolError.malformedMessage }
            let payloadStart = headerEnd + keyLen
            let payloadCount = data.endIndex - payloadStart
            guard payloadCount > 0, payloadCount <= DronePortableLimits.maxOutputChunkBytes else {
                throw DronePortableProtocolError.resourceLimit
            }
            let payload = Data(data[payloadStart...])
            return DroneWireEnvelope(
                kind: "toolOutput",
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: [
                    "sequence": .integer(Int64(bitPattern: sequence)),
                    "offset": .integer(Int64(bitPattern: offset)),
                    "stream": .string(streamName),
                    "data": .string(payload.base64EncodedString()),
                    "truncated": .bool(b3 == 1),
                ]
            )

        case .toolReadResult:
            guard b2 <= 1, b3 == 0 else { throw DronePortableProtocolError.malformedMessage }
            let headerEnd = base + 4 + 16 + DronePortableToolLease.binaryBytes + 2
            guard data.endIndex >= headerEnd else { throw DronePortableProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let keyLen = Int(readBE16(data, at: base + 108))
            guard keyLen <= 128, data.endIndex >= headerEnd + keyLen,
                  let key = String(data: data[headerEnd ..< (headerEnd + keyLen)], encoding: .utf8)
            else { throw DronePortableProtocolError.malformedMessage }
            let payloadStart = headerEnd + keyLen
            let payloadCount = data.endIndex - payloadStart
            guard payloadCount <= DronePortableLimits.maxToolReadBytes else {
                throw DronePortableProtocolError.resourceLimit
            }
            let payload = Data(data[payloadStart...])
            return DroneWireEnvelope(
                kind: "toolReadResult",
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: [
                    "data": .string(payload.base64EncodedString()),
                    "truncated": .bool(b2 == 1),
                ]
            )

        case .toolEdit:
            guard b2 <= 1, b3 == 0 else { throw DronePortableProtocolError.malformedMessage }
            let hasSHA = b2 == 1
            var cursor = base + 4 + 16 + DronePortableToolLease.binaryBytes
            guard data.endIndex >= cursor + 2 else { throw DronePortableProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let key = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: 128)
            let path = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: DronePortableLimits.maxToolPathBytes)
            let expectedSHA: String? = hasSHA ? try readExactUTF8(data, cursor: &cursor, length: 64) : nil
            guard data.endIndex >= cursor + 4 else { throw DronePortableProtocolError.malformedMessage }
            let oldLen = Int(readBE32(data, at: cursor))
            cursor += 4
            guard oldLen > 0, oldLen <= DronePortableLimits.maxToolEditBytes,
                  data.endIndex >= cursor + oldLen + 4
            else { throw DronePortableProtocolError.resourceLimit }
            let oldData = Data(data[cursor ..< (cursor + oldLen)])
            cursor += oldLen
            let newLen = Int(readBE32(data, at: cursor))
            cursor += 4
            guard newLen <= DronePortableLimits.maxToolEditBytes, data.endIndex == cursor + newLen else {
                throw DronePortableProtocolError.resourceLimit
            }
            let newData = Data(data[cursor ..< (cursor + newLen)])
            var body: [String: DroneWireValue] = [
                "path": .string(path),
                "oldData": .string(oldData.base64EncodedString()),
                "newData": .string(newData.base64EncodedString()),
            ]
            if let expectedSHA { body["expectedSHA256"] = .string(expectedSHA) }
            return DroneWireEnvelope(
                kind: "toolEdit",
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: body
            )

        case .toolSync:
            guard b3 == 0, (b2 & 0x41) != 0x41 else { throw DronePortableProtocolError.malformedMessage }
            var cursor = base + 4 + 16 + DronePortableToolLease.binaryBytes
            guard data.endIndex >= cursor + 2 else { throw DronePortableProtocolError.malformedMessage }
            let requestID = readUUID(data, at: base + 4)
            let lease = readLease(data, at: base + 20)
            let key = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: 128)
            let workspaceId = try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: DronePortableLimits.maxWorkspaceIdBytes)
            guard data.endIndex >= cursor + 1 else { throw DronePortableProtocolError.malformedMessage }
            let tipLen = Int(data[cursor])
            cursor += 1
            guard tipLen == 40 || tipLen == 64, data.endIndex >= cursor + tipLen + 8 else {
                throw DronePortableProtocolError.malformedMessage
            }
            let tip = try readExactUTF8(data, cursor: &cursor, length: tipLen)
            let chunkIndex = Int(readBE32(data, at: cursor))
            let totalChunks = Int(readBE32(data, at: cursor + 4))
            cursor += 8
            let compression: String = (b2 & 0x40) != 0 ? "lzfse" : (b2 & 1) != 0 ? "zstd" : "none"
            let baseRef: String? = (b2 & (1 << 1)) != 0 ? try readLengthPrefixedUTF8(data, cursor: &cursor, maxLength: 256) : nil
            var transferId: UUID?
            if (b2 & (1 << 2)) != 0 {
                guard data.endIndex >= cursor + 16 else { throw DronePortableProtocolError.malformedMessage }
                transferId = readUUID(data, at: cursor)
                cursor += 16
            }
            var totalBytes: Int?
            if (b2 & (1 << 3)) != 0 {
                guard data.endIndex >= cursor + 8 else { throw DronePortableProtocolError.malformedMessage }
                guard let parsed = Int(exactly: readBE64(data, at: cursor)) else {
                    throw DronePortableProtocolError.resourceLimit
                }
                totalBytes = parsed
                cursor += 8
            }
            let bundleSHA256: String? = (b2 & (1 << 4)) != 0 ? try readExactUTF8(data, cursor: &cursor, length: 64) : nil
            let bundleCount = data.endIndex - cursor
            guard bundleCount > 0, bundleCount <= DronePortableLimits.maxSyncChunkBytes else {
                throw DronePortableProtocolError.resourceLimit
            }
            let bundle = Data(data[cursor...])
            var body: [String: DroneWireValue] = [
                "workspace_id": .string(workspaceId),
                "bundle": .string(bundle.base64EncodedString()),
                "tip": .string(tip),
                "compression": .string(compression),
                "chunk_index": .integer(Int64(chunkIndex)),
                "total_chunks": .integer(Int64(totalChunks)),
                "clean_policy": .string((b2 & (1 << 7)) != 0 ? "cleanAll" : "preserveIgnored"),
            ]
            if let baseRef { body["base_ref"] = .string(baseRef) }
            if let transferId { body["transfer_id"] = .string(transferId.uuidString) }
            if let totalBytes { body["total_bytes"] = .integer(Int64(totalBytes)) }
            if let bundleSHA256 { body["bundle_sha256"] = .string(bundleSHA256) }
            if (b2 & (1 << 5)) != 0 { body["windowed"] = .bool(true) }
            return DroneWireEnvelope(
                kind: "toolSync",
                requestID: requestID,
                lease: lease,
                idempotencyKey: key,
                body: body
            )

        case .benchmarkProbe:
            guard b2 == 0, b3 == 0, data.count > 52 else { throw DronePortableProtocolError.malformedMessage }
            let payloadCount = data.count - 52
            guard payloadCount <= DronePortableLimits.maxBenchmarkChunkBytes else {
                throw DronePortableProtocolError.resourceLimit
            }
            let requestID = readUUID(data, at: base + 4)
            let probeId = readUUID(data, at: base + 20)
            let chunkIndex = Int(readBE32(data, at: base + 36))
            let totalChunks = Int(readBE32(data, at: base + 40))
            guard let totalBytes = Int(exactly: readBE64(data, at: base + 44)) else {
                throw DronePortableProtocolError.resourceLimit
            }
            let payload = Data(data[(base + 52)...])
            return DroneWireEnvelope(
                kind: "benchmarkProbe",
                requestID: requestID,
                body: [
                    "probe_id": .string(probeId.uuidString),
                    "chunk_index": .integer(Int64(chunkIndex)),
                    "total_chunks": .integer(Int64(totalChunks)),
                    "total_bytes": .integer(Int64(totalBytes)),
                    "payload": .string(payload.base64EncodedString()),
                ]
            )

        case .transferChunk:
            guard b2 <= 3, b3 == 0,
                  (61 ... (60 + DronePortableLimits.maxTransferChunkBytes)).contains(data.count),
                  let offset = Int64(exactly: readBE64(data, at: base + 52))
            else { throw DronePortableProtocolError.malformedMessage }
            let isCompressed = (b2 & 1) != 0
            guard !isCompressed else {
                // Portable Linux workers do not advertise LZFSE transfer chunks.
                throw DronePortableProtocolError.malformedMessage
            }
            let hasNoSession = (b2 & 2) != 0
            let requestID = readUUID(data, at: base + 4)
            let sessionID = hasNoSession ? nil : readUUID(data, at: base + 20)
            let transferID = readUUID(data, at: base + 36)
            let payload = Data(data[(base + 60)...])
            return DroneWireEnvelope(
                kind: "transferChunk",
                requestID: requestID,
                sessionID: sessionID,
                body: [
                    "id": .string(transferID.uuidString),
                    "offset": .integer(offset),
                    "data": .string(payload.base64EncodedString()),
                ]
            )

        case .execOutput:
            guard b3 == 0, data.count > 28, b2 == 1 || b2 == 2 else {
                throw DronePortableProtocolError.malformedMessage
            }
            let payloadCount = data.count - 28
            guard payloadCount <= DronePortableLimits.maxOutputChunkBytes else {
                throw DronePortableProtocolError.malformedMessage
            }
            let sessionID = readUUID(data, at: base + 4)
            let sequence = readBE64(data, at: base + 20)
            let payload = Data(data[(base + 28)...])
            return DroneWireEnvelope(
                kind: "execOutput",
                sessionID: sessionID,
                body: [
                    "sequence": .integer(Int64(bitPattern: sequence)),
                    "stream": .integer(Int64(b2)),
                    "data": .string(payload.base64EncodedString()),
                ]
            )

        case .execInput:
            guard b2 <= 1, b3 <= 1 else { throw DronePortableProtocolError.malformedMessage }
            let headerBytes = b2 == 1 ? 44 : 36
            guard data.count >= headerBytes else { throw DronePortableProtocolError.malformedMessage }
            let payloadCount = data.count - headerBytes
            guard payloadCount > 0 || b3 == 1, payloadCount <= DronePortableLimits.maxInputBytes else {
                throw DronePortableProtocolError.malformedMessage
            }
            let requestID = readUUID(data, at: base + 4)
            let sessionID = readUUID(data, at: base + 20)
            let payload = Data(data[(base + headerBytes)...])
            var body: [String: DroneWireValue] = ["data": .string(payload.base64EncodedString())]
            if b2 == 1 {
                body["offset"] = .integer(Int64(bitPattern: readBE64(data, at: base + 36)))
            }
            if b3 == 1 {
                body["isFinal"] = .bool(true)
            }
            return DroneWireEnvelope(kind: "execInput", requestID: requestID, sessionID: sessionID, body: body)
        }
    }

    // MARK: - Binary Helpers

    public static func appendUUID(_ uuid: UUID, to data: inout Data) {
        withUnsafeBytes(of: uuid.uuid) { data.append(contentsOf: $0) }
    }

    public static func readUUID(_ data: Data, at offset: Int) -> UUID {
        let bytes: uuid_t = (
            data[offset], data[offset + 1], data[offset + 2], data[offset + 3],
            data[offset + 4], data[offset + 5], data[offset + 6], data[offset + 7],
            data[offset + 8], data[offset + 9], data[offset + 10], data[offset + 11],
            data[offset + 12], data[offset + 13], data[offset + 14], data[offset + 15]
        )
        return UUID(uuid: bytes)
    }

    public static func appendLease(_ lease: DronePortableToolLease, to data: inout Data) {
        appendUUID(lease.id, to: &data)
        appendUUID(lease.controllerID, to: &data)
        appendUUID(lease.droneID, to: &data)
        appendUUID(lease.jobID.rawValue, to: &data)
        appendUUID(lease.workspaceID, to: &data)
        appendBE64(lease.expiresAt.bitPattern, to: &data)
    }

    public static func readLease(_ data: Data, at offset: Int) -> DronePortableToolLease {
        DronePortableToolLease(
            id: readUUID(data, at: offset),
            controllerID: readUUID(data, at: offset + 16),
            droneID: readUUID(data, at: offset + 32),
            jobID: DronePortableJobID(rawValue: readUUID(data, at: offset + 48)),
            workspaceID: readUUID(data, at: offset + 64),
            expiresAt: TimeInterval(bitPattern: readBE64(data, at: offset + 80))
        )
    }

    private static func appendBE16(_ value: UInt16, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendBE32(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendBE64(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }

    private static func readLengthPrefixedUTF8(_ data: Data, cursor: inout Int, maxLength: Int) throws -> String {
        guard data.endIndex >= cursor + 2 else { throw DronePortableProtocolError.malformedMessage }
        let length = Int(readBE16(data, at: cursor))
        cursor += 2
        guard length <= maxLength else { throw DronePortableProtocolError.malformedMessage }
        return try readExactUTF8(data, cursor: &cursor, length: length)
    }

    private static func readExactUTF8(_ data: Data, cursor: inout Int, length: Int) throws -> String {
        guard data.endIndex >= cursor + length,
              let value = String(data: data[cursor ..< (cursor + length)], encoding: .utf8)
        else { throw DronePortableProtocolError.malformedMessage }
        cursor += length
        return value
    }
}

// MARK: - Portable `mux.v1` Scheduler & Reassembler (`0xD3` 25-byte header, 16 KiB quantum, 4-tier)

public struct DronePortableMuxScheduler: Sendable {
    public static let marker: UInt8 = 0xD3
    public static let quantum = 16 * 1_024
    public static let maximumBufferedBytes = 16 * 1_024 * 1_024
    public static let metadataBytes = 25

    public struct Piece: Equatable, Sendable {
        public let bytes: Data
        public let isFinal: Bool
        public let stream: UUID
        public let tier: UInt8
    }

    private struct QueuedMessage {
        let id = UUID()
        let stream: UUID
        let tier: UInt8
        let bytes: Data
        var offset = 0
    }

    private var streams: [UUID: [QueuedMessage]] = [:]
    private var order: [UUID] = []
    public private(set) var bufferedBytes = 0

    public init() {}

    public var isEmpty: Bool { order.isEmpty }

    public static func priorityTier(for envelope: DroneWireEnvelope) -> UInt8 {
        switch envelope.kind {
        case "heartbeat", "sessionEnd", "windowUpdate", "cancel", "close",
             "toolCancel", "acknowledge", "ack", "toolSyncChunkAck":
            return 0
        case "resize", "fastCommand":
            return 1
        case "input":
            return envelope.body["offset"] != nil ? 3 : 1
        case "toolReadResult", "toolSync", "benchmarkProbe":
            return 3
        default:
            return 2
        }
    }

    public static func schedulingStream(for envelope: DroneWireEnvelope) -> UUID? {
        if envelope.kind == "ack", let requestID = envelope.requestID {
            return requestID
        }
        return envelope.sessionID ?? envelope.requestID
    }

    public mutating func enqueue(_ envelope: DroneWireEnvelope, encodedBytes: Data) throws {
        try enqueue(
            bytes: encodedBytes,
            stream: Self.schedulingStream(for: envelope),
            tier: Self.priorityTier(for: envelope)
        )
    }

    public mutating func enqueue(bytes: Data, stream: UUID?, tier: UInt8) throws {
        guard !bytes.isEmpty, bytes.count <= DronePortableLimits.maxEnvelopeBytes,
              bufferedBytes + bytes.count <= Self.maximumBufferedBytes
        else { throw DronePortableProtocolError.resourceLimit }
        let messageID = UUID()
        let resolvedStream = stream ?? messageID
        let message = QueuedMessage(stream: resolvedStream, tier: tier, bytes: bytes)
        if streams[resolvedStream] == nil {
            order.append(resolvedStream)
        }
        streams[resolvedStream, default: []].append(message)
        bufferedBytes += bytes.count
    }

    public mutating func next(fragment: Bool) -> Piece? {
        guard let index = order.indices.min(by: {
            (streams[order[$0]]?.first?.tier ?? .max) < (streams[order[$1]]?.first?.tier ?? .max)
        }) else { return nil }
        let stream = order.remove(at: index)
        guard var queue = streams[stream], !queue.isEmpty else {
            streams.removeValue(forKey: stream)
            return nil
        }
        var message = queue[0]
        let outBytes: Data
        if fragment, message.bytes.count > Self.quantum {
            let end = min(message.bytes.count, message.offset + Self.quantum)
            var packet = Data(capacity: Self.metadataBytes + end - message.offset)
            packet.append(Self.marker)
            withUnsafeBytes(of: message.id.uuid) { packet.append(contentsOf: $0) }
            var totalBE = UInt32(message.bytes.count).bigEndian
            withUnsafeBytes(of: &totalBE) { packet.append(contentsOf: $0) }
            var offsetBE = UInt32(message.offset).bigEndian
            withUnsafeBytes(of: &offsetBE) { packet.append(contentsOf: $0) }
            packet.append(message.bytes[message.offset ..< end])
            message.offset = end
            outBytes = packet
        } else {
            outBytes = message.bytes
            message.offset = message.bytes.count
        }
        let isFinal = message.offset == message.bytes.count
        if isFinal {
            queue.removeFirst()
            bufferedBytes -= message.bytes.count
        } else {
            queue[0] = message
        }
        if queue.isEmpty {
            streams.removeValue(forKey: stream)
        } else {
            streams[stream] = queue
            order.append(stream)
        }
        return Piece(bytes: outBytes, isFinal: isFinal, stream: stream, tier: message.tier)
    }
}

public struct DronePortableMuxAssembler: Sendable {
    public static let maxConcurrentMessages = 256

    private struct Partial {
        let total: Int
        var bytes: Data
    }

    private var messages: [UUID: Partial] = [:]
    public private(set) var reservedBytes = 0

    public init() {}

    public mutating func append(_ frame: Data) throws -> Data? {
        let header = DronePortableMuxScheduler.metadataBytes
        guard frame.count > header,
              frame.count <= header + DronePortableMuxScheduler.quantum,
              frame[frame.startIndex] == DronePortableMuxScheduler.marker
        else { throw DronePortableProtocolError.malformedMessage }

        let (id, total, offset) = frame.withUnsafeBytes { bytes in
            (
                UUID(uuid: bytes.loadUnaligned(fromByteOffset: 1, as: uuid_t.self)),
                Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 17, as: UInt32.self))),
                Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 21, as: UInt32.self)))
            )
        }
        let payloadCount = frame.count - header
        guard total > DronePortableMuxScheduler.quantum,
              total <= DronePortableLimits.maxEnvelopeBytes,
              offset <= total - payloadCount
        else { throw DronePortableProtocolError.malformedMessage }

        var partial: Partial
        if let existing = messages[id] {
            partial = existing
        } else {
            guard offset == 0,
                  messages.count < Self.maxConcurrentMessages,
                  reservedBytes + total <= DronePortableMuxScheduler.maximumBufferedBytes
            else { throw DronePortableProtocolError.resourceLimit }
            var buf = Data()
            buf.reserveCapacity(total)
            partial = Partial(total: total, bytes: buf)
            reservedBytes += total
        }
        guard partial.total == total, partial.bytes.count == offset else {
            throw DronePortableProtocolError.malformedMessage
        }
        partial.bytes.append(frame[(frame.startIndex + header)...])
        if partial.bytes.count == total {
            messages.removeValue(forKey: id)
            reservedBytes -= total
            return partial.bytes
        }
        messages[id] = partial
        return nil
    }
}

// MARK: - Portable `flow.v1` Credit Window + Coalesced `.windowUpdate` (>= 25% / 40 ms)

public struct DronePortableCreditWindow: Sendable {
    public static let connectionLimit = 8 * 1_024 * 1_024
    public static let streamLimit = 2 * 1_024 * 1_024

    public private(set) var total = 0
    private var streams: [UUID: Int] = [:]

    public init() {}

    public func used(for stream: UUID) -> Int {
        streams[stream] ?? 0
    }

    public func hasSpace(stream: UUID, bytes: Int) -> Bool {
        bytes > 0
            && bytes <= Self.connectionLimit - total
            && bytes <= Self.streamLimit - (streams[stream] ?? 0)
    }

    @discardableResult
    public mutating func reserve(stream: UUID, bytes: Int) -> Bool {
        guard hasSpace(stream: stream, bytes: bytes) else { return false }
        streams[stream, default: 0] += bytes
        total += bytes
        return true
    }

    @discardableResult
    public mutating func release(stream: UUID, bytes: Int) -> Bool {
        guard let current = streams[stream], bytes > 0, bytes <= current else { return false }
        if bytes == current {
            streams.removeValue(forKey: stream)
        } else {
            streams[stream] = current - bytes
        }
        total -= bytes
        return true
    }
}

/// Manages bidirectional `flow.v1` credit windows (8 MiB connection / 2 MiB per stream)
/// and coalesces inbound `.windowUpdate` frames until >= 25% of stream window (512 KiB)
/// or >= 40 ms has elapsed since the oldest unacknowledged consumption.
public struct DronePortableFlowController: Sendable {
    public static let coalesceByteThreshold = DronePortableCreditWindow.streamLimit / 4 // 512 KiB (25%)
    public static let coalesceConnectionThreshold = DronePortableCreditWindow.connectionLimit / 4 // 2 MiB (25%)
    public static let coalesceInterval: Duration = .milliseconds(40)

    private struct PendingRelease {
        var bytes: Int
        var oldestAt: ContinuousClock.Instant
    }

    public var outbound = DronePortableCreditWindow()
    public var inbound = DronePortableCreditWindow()
    private var pendingReleases: [UUID: PendingRelease] = [:]
    private var pendingTotalBytes = 0

    public init() {}

    public static func creditCharge(for envelope: DroneWireEnvelope) -> (stream: UUID, bytes: Int)? {
        guard let stream = envelope.sessionID ?? envelope.requestID else { return nil }
        let bytes: Int
        switch envelope.kind {
        case "input":
            guard envelope.body["offset"] != nil,
                  let b64 = envelope.body["data"]?.stringValue,
                  let raw = Data(base64Encoded: b64)
            else { return nil }
            bytes = raw.count
        case "output", "toolOutput", "toolReadResult":
            guard let b64 = envelope.body["data"]?.stringValue,
                  let raw = Data(base64Encoded: b64)
            else { return nil }
            bytes = raw.count
        case "toolSync":
            guard let b64 = envelope.body["bundle"]?.stringValue,
                  let raw = Data(base64Encoded: b64)
            else { return nil }
            bytes = raw.count
        case "benchmarkProbe":
            guard let b64 = envelope.body["payload"]?.stringValue,
                  let raw = Data(base64Encoded: b64)
            else { return nil }
            bytes = raw.count
        default:
            return nil
        }
        return bytes > 0 ? (stream, bytes) : nil
    }

    public mutating func reserveOutbound(stream: UUID, bytes: Int) -> Bool {
        outbound.reserve(stream: stream, bytes: bytes)
    }

    public mutating func applyWindowUpdate(stream: UUID, bytes: Int) -> Bool {
        outbound.release(stream: stream, bytes: bytes)
    }

    public mutating func acceptInbound(stream: UUID, bytes: Int) -> Bool {
        inbound.reserve(stream: stream, bytes: bytes)
    }

    /// Marks `bytes` consumed on `stream` and returns any `.windowUpdate` frames
    /// ready immediately (>= 25% stream threshold or >= 25% connection threshold).
    public mutating func recordInboundConsumed(
        stream: UUID,
        bytes: Int,
        now: ContinuousClock.Instant = .now
    ) -> [DroneWireEnvelope] {
        guard bytes > 0 else { return [] }
        if var existing = pendingReleases[stream] {
            existing.bytes += bytes
            pendingReleases[stream] = existing
        } else {
            pendingReleases[stream] = PendingRelease(bytes: bytes, oldestAt: now)
        }
        pendingTotalBytes += bytes

        if pendingTotalBytes >= Self.coalesceConnectionThreshold {
            return flushDueWindowUpdates(now: now, force: true)
        }
        if let entry = pendingReleases[stream], entry.bytes >= Self.coalesceByteThreshold {
            return flushStream(stream)
        }
        return []
    }

    public mutating func flushDueWindowUpdates(
        now: ContinuousClock.Instant = .now,
        force: Bool = false
    ) -> [DroneWireEnvelope] {
        var updates: [DroneWireEnvelope] = []
        let dueStreams = pendingReleases.compactMap { stream, pending -> UUID? in
            if force || pending.bytes >= Self.coalesceByteThreshold || now - pending.oldestAt >= Self.coalesceInterval {
                return stream
            }
            return nil
        }
        for stream in dueStreams {
            updates.append(contentsOf: flushStream(stream))
        }
        return updates
    }

    public func nextFlushDeadline() -> ContinuousClock.Instant? {
        pendingReleases.values.map { $0.oldestAt + Self.coalesceInterval }.min()
    }

    private mutating func flushStream(_ stream: UUID) -> [DroneWireEnvelope] {
        guard let pending = pendingReleases.removeValue(forKey: stream) else { return [] }
        pendingTotalBytes = max(0, pendingTotalBytes - pending.bytes)
        var remaining = pending.bytes
        var envelopes: [DroneWireEnvelope] = []
        while remaining > 0 {
            let chunk = min(remaining, DronePortableLimits.maxEnvelopeBytes)
            guard inbound.release(stream: stream, bytes: chunk) else { break }
            envelopes.append(DroneWireEnvelope(
                kind: "windowUpdate",
                requestID: stream,
                body: ["bytes": .integer(Int64(chunk))]
            ))
            remaining -= chunk
        }
        return envelopes
    }
}

// MARK: - Portable `rekey.v1` Record Cipher (PacketCodec v1 & v2 Phase-Header Rotation)

/// Stateful AEAD record cipher supporting both PacketCodec v1 (baseline) and
/// PacketCodec v2 (`rekey.v1` phase-header rotation at `1 << 30` packets,
/// `1 GiB` bytes, or `120 s`), matching `PacketCodec.swift`, `CryptoCore.rekey`,
/// and `DroneSecureChannel` byte-for-byte.
public struct DronePortableRecordCipher: @unchecked Sendable {
    public enum Direction: UInt8, Sendable {
        case initiatorToResponder = 0
        case responderToInitiator = 1

        public var opposite: Self {
            self == .initiatorToResponder ? .responderToInitiator : .initiatorToResponder
        }
    }

    public struct RekeyThresholds: Equatable, Sendable {
        public var packets: UInt64
        public var bytes: UInt64
        public var age: Duration

        public init(
            packets: UInt64 = 1 << 30,
            bytes: UInt64 = 1 << 30,
            age: Duration = .seconds(120)
        ) {
            self.packets = packets
            self.bytes = bytes
            self.age = age
        }
    }

    private struct Epoch {
        let key: SymmetricKey
        let baseNonceHi: UInt32
        let baseNonceLo: UInt64
        let number: UInt64
        let firstCounter: UInt64

        var phase: UInt8 { UInt8(number & 1) }

        init(key: SymmetricKey, baseNonce: Data, number: UInt64, firstCounter: UInt64) throws {
            guard baseNonce.count == 12 else { throw DronePortableProtocolError.rejectedRecord }
            self.key = key
            let (hi, lo) = baseNonce.withUnsafeBytes { raw in
                (
                    UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
                    UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
                )
            }
            baseNonceHi = hi
            baseNonceLo = lo
            self.number = number
            self.firstCounter = firstCounter
        }

        func baseNonceData() -> Data {
            var data = Data(capacity: 12)
            var hiBE = baseNonceHi.bigEndian
            var loBE = baseNonceLo.bigEndian
            withUnsafeBytes(of: &hiBE) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &loBE) { data.append(contentsOf: $0) }
            return data
        }

        func makeNonce(counter: UInt64) throws -> ChaChaPoly.Nonce {
            try withUnsafeTemporaryAllocation(byteCount: 12, alignment: 4) { bytes in
                bytes.storeBytes(of: baseNonceHi.bigEndian, as: UInt32.self)
                bytes.storeBytes(of: (baseNonceLo ^ counter).bigEndian, toByteOffset: 4, as: UInt64.self)
                return try ChaChaPoly.Nonce(data: UnsafeRawBufferPointer(bytes))
            }
        }

        func next(starting counter: UInt64, direction: Direction) throws -> Self {
            var info = Data("blau-p2p rekey v1".utf8)
            info.append(direction.rawValue)
            var epochBE = (number + 1).bigEndian
            withUnsafeBytes(of: &epochBE) { info.append(contentsOf: $0) }
            let material = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: key,
                salt: baseNonceData(),
                info: info,
                outputByteCount: 44
            )
            return try material.withUnsafeBytes { raw in
                let nextKey = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0 ..< 32]))
                let nextNonce = Data(UnsafeRawBufferPointer(rebasing: raw[32 ..< 44]))
                return try Self(key: nextKey, baseNonce: nextNonce, number: number + 1, firstCounter: counter)
            }
        }
    }

    private struct SlidingReplayWindow {
        private let size: UInt64 = 4_096
        private let mask: UInt64 = 4_095
        private var highest: UInt64?
        private var bits = [UInt64](repeating: 0, count: 64)

        func canAccept(_ counter: UInt64) -> Bool {
            guard let high = highest else { return counter <= UInt64.max - size }
            if counter == high { return false }
            if counter > high { return true }
            let age = high - counter
            if age >= size { return false }
            let slot = Int(counter & mask)
            return (bits[slot >> 6] & (UInt64(1) << (slot & 63))) == 0
        }

        mutating func accept(_ counter: UInt64) -> Bool {
            guard let high = highest else {
                guard counter <= UInt64.max - size else { return false }
                highest = counter
                let slot = Int(counter & mask)
                bits[slot >> 6] |= (UInt64(1) << (slot & 63))
                return true
            }
            if counter == high { return false }
            if counter > high {
                let delta = counter - high
                if delta >= size {
                    for i in bits.indices { bits[i] = 0 }
                } else {
                    var pos = high + 1
                    while pos < counter {
                        let s = Int(pos & mask)
                        bits[s >> 6] &= ~(UInt64(1) << (s & 63))
                        pos += 1
                    }
                }
                highest = counter
                let slot = Int(counter & mask)
                bits[slot >> 6] |= (UInt64(1) << (slot & 63))
                return true
            }
            let age = high - counter
            if age >= size { return false }
            let slot = Int(counter & mask)
            let word = slot >> 6
            let bit = UInt64(1) << (slot & 63)
            if (bits[word] & bit) != 0 { return false }
            bits[word] |= bit
            return true
        }
    }

    public static let headerLength = 10
    public static let tagLength = 16
    private static let hardCounterLimit: UInt64 = 1 << 48
    private static let reliableControlType: UInt8 = 0x02
    private static let keyUpdateType: UInt8 = 0x05

    private var sendingEpoch: Epoch
    private var receivingEpoch: Epoch
    private var previousEpoch: Epoch?
    private let rekeyDirection: Direction?
    private var epochStarted: ContinuousClock.Instant
    private var epochBytes: UInt64 = 0
    public var rekeyThresholds: RekeyThresholds
    private var outboundCounter: UInt64 = 0
    private var replay = SlidingReplayWindow()

    public var currentSendEpoch: UInt64 { sendingEpoch.number }
    public var currentReceiveEpoch: UInt64 { receivingEpoch.number }
    public var usesRekey: Bool { rekeyDirection != nil }

    public init(
        sendKey: SymmetricKey,
        sendBaseNonce: Data,
        receiveKey: SymmetricKey,
        receiveBaseNonce: Data,
        rekeyDirection: Direction? = nil,
        rekeyThresholds: RekeyThresholds = RekeyThresholds(),
        now: ContinuousClock.Instant = .now
    ) throws {
        sendingEpoch = try Epoch(key: sendKey, baseNonce: sendBaseNonce, number: 0, firstCounter: 0)
        receivingEpoch = try Epoch(key: receiveKey, baseNonce: receiveBaseNonce, number: 0, firstCounter: 0)
        self.rekeyDirection = rekeyDirection
        self.rekeyThresholds = rekeyThresholds
        epochStarted = now
    }

    public mutating func seal(
        _ plaintext: Data,
        now: ContinuousClock.Instant = .now,
        maxFrameBytes: Int = DronePortableLimits.maxFrameBytes
    ) throws -> Data {
        guard plaintext.count <= DronePortableLimits.maxEnvelopeBytes else {
            throw DronePortableProtocolError.messageTooLarge
        }
        guard outboundCounter < Self.hardCounterLimit else {
            throw DronePortableProtocolError.rejectedRecord
        }

        let shouldRotate = outboundCounter > sendingEpoch.firstCounter && (
            outboundCounter - sendingEpoch.firstCounter >= rekeyThresholds.packets
                || epochBytes + UInt64(plaintext.count) > rekeyThresholds.bytes
                || now - epochStarted >= rekeyThresholds.age
        )

        let epoch: Epoch
        let rotated: Bool
        if let direction = rekeyDirection, shouldRotate {
            epoch = try sendingEpoch.next(starting: outboundCounter, direction: direction)
            rotated = true
        } else {
            epoch = sendingEpoch
            rotated = false
        }

        var packet = Data(capacity: Self.headerLength + plaintext.count + Self.tagLength)
        if rekeyDirection != nil {
            packet.append(2)
            packet.append((epoch.phase << 7) | (rotated ? Self.keyUpdateType : Self.reliableControlType))
        } else {
            packet.append(1)
            packet.append(Self.reliableControlType)
        }
        var counterBE = outboundCounter.bigEndian
        withUnsafeBytes(of: &counterBE) { packet.append(contentsOf: $0) }

        let aeadNonce = try epoch.makeNonce(counter: outboundCounter)
        let box = try ChaChaPoly.seal(plaintext, using: epoch.key, nonce: aeadNonce, authenticating: packet)
        packet.append(box.ciphertext)
        packet.append(box.tag)
        guard packet.count <= maxFrameBytes else {
            throw DronePortableProtocolError.messageTooLarge
        }

        if rotated {
            sendingEpoch = epoch
            epochStarted = now
            epochBytes = 0
        }
        if rekeyDirection != nil {
            epochBytes += UInt64(plaintext.count)
        }
        outboundCounter += 1
        return packet
    }

    public mutating func open(
        _ packet: Data,
        maxFrameBytes: Int = DronePortableLimits.maxFrameBytes
    ) throws -> Data {
        guard packet.count <= maxFrameBytes else { throw DronePortableProtocolError.messageTooLarge }
        guard packet.count >= Self.headerLength + Self.tagLength else {
            throw DronePortableProtocolError.rejectedRecord
        }

        let base = packet.startIndex
        let headerEnd = base + Self.headerLength
        let tagStart = packet.endIndex - Self.tagLength
        let headerSlice = packet[base ..< headerEnd]

        if let direction = rekeyDirection {
            let (version, phase, update, counter) = packet.withUnsafeBytes { raw -> (UInt8, UInt8, Bool, UInt64) in
                let ver = raw[0]
                let kind = raw[1] & 0x7F
                return (
                    ver,
                    raw[1] >> 7,
                    kind == Self.keyUpdateType,
                    UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt64.self))
                )
            }
            let kindByte = packet[base + 1] & 0x7F
            guard version == 2,
                  kindByte == Self.reliableControlType || kindByte == Self.keyUpdateType,
                  counter < Self.hardCounterLimit,
                  replay.canAccept(counter)
            else { throw DronePortableProtocolError.rejectedRecord }

            let epoch: Epoch
            if update {
                guard phase != receivingEpoch.phase, counter > receivingEpoch.firstCounter else {
                    throw DronePortableProtocolError.rejectedRecord
                }
                epoch = try receivingEpoch.next(starting: counter, direction: direction.opposite)
            } else if phase == receivingEpoch.phase && counter >= receivingEpoch.firstCounter {
                epoch = receivingEpoch
            } else if let prev = previousEpoch,
                      phase == prev.phase,
                      counter >= prev.firstCounter && counter < receivingEpoch.firstCounter {
                epoch = prev
            } else {
                throw DronePortableProtocolError.rejectedRecord
            }

            let plaintext: Data
            do {
                let box = try ChaChaPoly.SealedBox(
                    nonce: try epoch.makeNonce(counter: counter),
                    ciphertext: packet[headerEnd ..< tagStart],
                    tag: packet[tagStart...]
                )
                plaintext = try ChaChaPoly.open(box, using: epoch.key, authenticating: headerSlice)
            } catch {
                throw DronePortableProtocolError.rejectedRecord
            }
            guard replay.accept(counter) else { throw DronePortableProtocolError.rejectedRecord }
            if update {
                previousEpoch = receivingEpoch
                receivingEpoch = epoch
            }
            return plaintext
        }

        // PacketCodec v1 baseline
        let (version, typeByte, counter) = packet.withUnsafeBytes { raw in
            (raw[0], raw[1], UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt64.self)))
        }
        guard version == 1,
              typeByte == Self.reliableControlType,
              counter < Self.hardCounterLimit,
              replay.canAccept(counter)
        else { throw DronePortableProtocolError.rejectedRecord }

        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: try receivingEpoch.makeNonce(counter: counter),
                ciphertext: packet[headerEnd ..< tagStart],
                tag: packet[tagStart...]
            )
            plaintext = try ChaChaPoly.open(box, using: receivingEpoch.key, authenticating: headerSlice)
        } catch {
            throw DronePortableProtocolError.rejectedRecord
        }
        guard replay.accept(counter) else { throw DronePortableProtocolError.rejectedRecord }
        return plaintext
    }
}

// MARK: - Portable `sessionResume.v1` Ticket Store (60 s retention)

/// In-memory session resumption tickets matching macOS `DroneResumeTickets`.
/// Bound to `(controller, worker, controllerPin, workerPin)` and retained for
/// 60 seconds after an unexpected disconnect, immediately deleted on clean close.
public struct DronePortableResumeTickets: Sendable {
    public struct Owner: Equatable, Sendable {
        public let controller: UUID
        public let worker: UUID
        public let controllerPin: Data
        public let workerPin: Data

        public init(controller: UUID, worker: UUID, controllerPin: Data, workerPin: Data) {
            self.controller = controller
            self.worker = worker
            self.controllerPin = controllerPin
            self.workerPin = workerPin
        }
    }

    private struct Ticket: Sendable {
        let secret: Data
        let owner: Owner
        var expiresAt: ContinuousClock.Instant?
    }

    public static let retentionDuration: Duration = DronePortableLimits.sessionResumeRetention
    public static let maxTickets = 2 * DronePortableLimits.maxPairedWorkers

    private var tickets: [UUID: Ticket] = [:]

    public init() {}

    public var count: Int { tickets.count }

    public mutating func issue(
        for connectionID: UUID,
        owner: Owner,
        presenting token: Data?,
        now: ContinuousClock.Instant = .now
    ) throws -> (secret: Data, previous: UUID?) {
        prune(now: now)
        let previous: UUID?
        if let token, token.count == 32 {
            previous = tickets.first { _, ticket in
                ticket.owner == owner
                    && ticket.expiresAt != nil
                    && DronePortablePairingAnnouncement.constantTimeEqual(ticket.secret, token)
            }?.key
        } else {
            previous = nil
        }
        if let previous {
            tickets.removeValue(forKey: previous)
        }
        if tickets.count >= Self.maxTickets {
            guard let oldest = tickets.compactMap({ id, ticket in ticket.expiresAt.map { (id, $0) } })
                .min(by: { $0.1 < $1.1 })?.0
            else { throw DronePortableProtocolError.resourceLimit }
            tickets.removeValue(forKey: oldest)
        }
        let secret = DronePortablePairingAnnouncement.randomBytes(32)
        tickets[connectionID] = Ticket(secret: secret, owner: owner, expiresAt: nil)
        return (secret, previous)
    }

    public mutating func end(_ connectionID: UUID, lost: Bool, now: ContinuousClock.Instant = .now) {
        if lost {
            tickets[connectionID]?.expiresAt = now + Self.retentionDuration
        } else {
            tickets.removeValue(forKey: connectionID)
        }
    }

    public mutating func revoke(controllerID: UUID) {
        tickets = tickets.filter { $0.value.owner.controller != controllerID }
    }

    public mutating func prune(now: ContinuousClock.Instant = .now) {
        tickets = tickets.filter { $0.value.expiresAt.map { $0 > now } ?? true }
    }
}

// MARK: - Pairing Announcement, Worker Profile, Hello, Telemetry, Pin Store

/// Exact byte-for-byte wire equivalent of `DronePairingAnnouncement`
/// (`BLAUDRONEPAIR1`, `BLAUDRONEPAIR2`, `BLAUDRONEPAIR3`).
public struct DronePortablePairingAnnouncement: Equatable, Sendable {
    private static let markerV1 = Data("BLAUDRONEPAIR1".utf8)
    private static let markerV2 = Data("BLAUDRONEPAIR2".utf8)
    private static let markerV3 = Data("BLAUDRONEPAIR3".utf8)
    private static let initProofDomain = Data("BLAUDRONEPAIR2-INIT".utf8)
    private static let responseProofDomain = Data("BLAUDRONEPAIR2-RESP".utf8)
    private static let pairingCodePrefix = Data("blau-pairing-code-v1".utf8)
    private static let hexTable = Array("0123456789ABCDEF".utf8)
    private static let identifierBytes = 36
    public static let proofLength = 32
    public static let byteCount = markerV1.count + 2 * DroneCoreCrypto.keyLength + identifierBytes
    public static let enrolledByteCount = markerV2.count + 2 * DroneCoreCrypto.keyLength + identifierBytes + proofLength
    public static let rotatedByteCount = markerV3.count + 2 * DroneCoreCrypto.keyLength + identifierBytes + 2 * proofLength

    public let publicKeyRaw: Data
    public let nonce: Data
    public let senderID: UUID
    public let enrollmentProof: Data?
    public let rotationProof: Data?

    public init(
        publicKey: Curve25519.KeyAgreement.PublicKey,
        nonce: Data = Self.randomBytes(DroneCoreCrypto.keyLength),
        senderID: UUID,
        enrollmentProof: Data? = nil,
        rotationProof: Data? = nil
    ) {
        publicKeyRaw = publicKey.rawRepresentation
        self.nonce = nonce
        self.senderID = senderID
        self.enrollmentProof = enrollmentProof
        self.rotationProof = rotationProof
    }

    public func publicKey() throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyRaw)
        } catch {
            throw DronePortableProtocolError.invalidAnnouncement
        }
    }

    public func encode() throws -> Data {
        guard publicKeyRaw.count == DroneCoreCrypto.keyLength,
              nonce.count == DroneCoreCrypto.keyLength
        else { throw DronePortableProtocolError.invalidAnnouncement }
        var out: Data
        if let enrollmentProof, let rotationProof {
            guard enrollmentProof.count == Self.proofLength, rotationProof.count == Self.proofLength else {
                throw DronePortableProtocolError.invalidAnnouncement
            }
            out = Self.markerV3
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
            out.append(enrollmentProof)
            out.append(rotationProof)
        } else if let enrollmentProof {
            guard enrollmentProof.count == Self.proofLength else {
                throw DronePortableProtocolError.invalidAnnouncement
            }
            out = Self.markerV2
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
            out.append(enrollmentProof)
        } else {
            guard rotationProof == nil else { throw DronePortableProtocolError.invalidAnnouncement }
            out = Self.markerV1
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
        }
        return out
    }

    public static func decode(_ data: Data) throws -> Self {
        let markerCount: Int
        let hasProof: Bool
        let hasRotationProof: Bool
        if data.count == byteCount, data.starts(with: markerV1) {
            markerCount = markerV1.count
            hasProof = false
            hasRotationProof = false
        } else if data.count == enrolledByteCount, data.starts(with: markerV2) {
            markerCount = markerV2.count
            hasProof = true
            hasRotationProof = false
        } else if data.count == rotatedByteCount, data.starts(with: markerV3) {
            markerCount = markerV3.count
            hasProof = true
            hasRotationProof = true
        } else {
            throw DronePortableProtocolError.invalidAnnouncement
        }
        let keyStart = markerCount
        let nonceStart = keyStart + DroneCoreCrypto.keyLength
        let idStart = nonceStart + DroneCoreCrypto.keyLength
        let idEnd = idStart + identifierBytes
        let keyData = data.subdata(in: keyStart ..< nonceStart)
        let nonce = data.subdata(in: nonceStart ..< idStart)
        let idString = String(decoding: data.subdata(in: idStart ..< idEnd), as: UTF8.self)
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData),
              let senderID = UUID(uuidString: idString)
        else { throw DronePortableProtocolError.invalidAnnouncement }
        let proof: Data?
        let rotationProof: Data?
        if hasRotationProof {
            let proofEnd = idEnd + proofLength
            proof = data.subdata(in: idEnd ..< proofEnd)
            rotationProof = data.subdata(in: proofEnd ..< data.count)
        } else if hasProof {
            proof = data.subdata(in: idEnd ..< data.count)
            rotationProof = nil
        } else {
            proof = nil
            rotationProof = nil
        }
        return Self(
            publicKey: key,
            nonce: nonce,
            senderID: senderID,
            enrollmentProof: proof,
            rotationProof: rotationProof
        )
    }

    /// Exact verification code matching `PeerSyncAuthenticator.pairingCode(local:peer:)`.
    public static func verificationCode(localPublicKey: Data, peerPublicKey: Data) -> String? {
        guard localPublicKey.count == DroneCoreCrypto.keyLength,
              peerPublicKey.count == DroneCoreCrypto.keyLength
        else { return nil }
        var hasher = SHA256()
        hasher.update(data: pairingCodePrefix)
        if localPublicKey.lexicographicallyPrecedes(peerPublicKey) {
            hasher.update(data: localPublicKey)
            hasher.update(data: peerPublicKey)
        } else {
            hasher.update(data: peerPublicKey)
            hasher.update(data: localPublicKey)
        }
        let digest = hasher.finalize()
        return digest.withUnsafeBytes { raw in
            var ascii: [UInt8] = []
            ascii.reserveCapacity(23)
            for index in 0 ..< 8 {
                if index > 0 { ascii.append(0x3A) }
                let byte = raw[index]
                ascii.append(hexTable[Int(byte >> 4)])
                ascii.append(hexTable[Int(byte & 0x0F)])
            }
            return String(decoding: ascii, as: UTF8.self)
        }
    }

    public static func verifyInitProof(
        _ proof: Data,
        enrollmentKey: Data,
        controllerNonce: Data,
        controllerPublicKey: Data,
        controllerID: UUID
    ) -> Bool {
        guard proof.count == proofLength,
              enrollmentKey.count == 32,
              controllerNonce.count == DroneCoreCrypto.keyLength,
              controllerPublicKey.count == DroneCoreCrypto.keyLength
        else { return false }
        var message = initProofDomain
        message.append(controllerNonce)
        message.append(controllerPublicKey)
        message.append(Data(controllerID.uuidString.utf8))
        let expected = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey)))
        return constantTimeEqual(proof, expected)
    }

    public static func makeResponseProof(
        enrollmentKey: Data,
        controllerNonce: Data,
        workerNonce: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: UUID,
        workerID: UUID
    ) -> Data {
        var message = responseProofDomain
        message.append(controllerNonce)
        message.append(workerNonce)
        message.append(controllerPublicKey)
        message.append(workerPublicKey)
        message.append(Data(controllerID.uuidString.utf8))
        message.append(Data(workerID.uuidString.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey)))
    }

    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
            rhs.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                var diff: UInt8 = 0
                for index in 0 ..< left.count { diff |= left[index] ^ right[index] }
                return diff == 0
            }
        }
    }

    public static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

/// Wire-exact schema matching `DroneWorkerProfile` in `DroneSessionMessages.swift`.
public struct DronePortableWorkerProfile: Codable, Equatable, Sendable {
    public let physicalMemoryBytes: UInt64
    public let cpuCoreCount: Int
    public let harnesses: [String]
    public let acpAdapters: [String]
    public let maxAgentSlots: Int
    public let maxJobSlots: Int
    public var identityID: UUID?

    public init(
        physicalMemoryBytes: UInt64,
        cpuCoreCount: Int,
        harnesses: [String] = [],
        acpAdapters: [String] = [],
        maxAgentSlots: Int = 4,
        maxJobSlots: Int = 32,
        identityID: UUID? = nil
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.cpuCoreCount = cpuCoreCount
        self.harnesses = harnesses
        self.acpAdapters = acpAdapters
        self.maxAgentSlots = maxAgentSlots
        self.maxJobSlots = maxJobSlots
        self.identityID = identityID
    }
}

/// Wire-exact schema matching `DroneHello` in `DroneProtocol.swift`.
public struct DronePortableHello: Codable, Equatable, Sendable {
    public var resumeToken: Data?
    public var workerProfile: DronePortableWorkerProfile?
    public let supportedVersions: [UInt16]
    public let capabilities: [String]
    public let selectedVersion: UInt16?
    public var displayName: String?
    public let hostName: String?
    public let hardwareModel: String?
    public let processor: String?

    public static let workerCapabilities = [
        "terminal.v1",
        "terminal.v2",
        "terminal.compress.v1",
        "status.v1",
        "tools.v1",
        "tools.v2",
        "binary.v1",
        "binary.v2",
        "fleet.v1",
        "keepalive.v1",
        "sessionResume.v1",
        "mux.v1",
        "rekey.v1",
        "flow.v1",
        "pipe.v1",
    ]

    public init(
        supportedVersions: [UInt16] = [1],
        capabilities: [String] = DronePortableHello.workerCapabilities,
        selectedVersion: UInt16? = nil,
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil,
        workerProfile: DronePortableWorkerProfile? = nil,
        resumeToken: Data? = nil
    ) {
        self.supportedVersions = supportedVersions
        self.capabilities = capabilities
        self.selectedVersion = selectedVersion
        self.displayName = displayName
        self.hostName = hostName
        self.hardwareModel = hardwareModel
        self.processor = processor
        self.workerProfile = workerProfile
        self.resumeToken = resumeToken
    }
}

/// Negotiated per-session capability flags derived from the intersection of
/// controller and worker `DronePortableHello.capabilities`.
public struct DronePortableNegotiatedCapabilities: Equatable, Sendable {
    public let raw: Set<String>
    public let usesBinaryFraming: Bool
    public let usesBinaryControl: Bool
    public let compressTerminal: Bool
    public let usesMux: Bool
    public let usesFlowControl: Bool
    public let usesRekey: Bool
    public let supportsKeepalive: Bool
    public let supportsSessionResume: Bool

    public init(capabilities: some Sequence<String>) {
        let set = Set(capabilities)
        raw = set
        usesBinaryFraming = set.contains("binary.v1")
        usesBinaryControl = set.contains("binary.v2")
        compressTerminal = set.contains("terminal.compress.v1")
        usesMux = set.contains("mux.v1")
        usesFlowControl = set.contains("flow.v1")
        usesRekey = set.contains("rekey.v1")
        supportsKeepalive = set.contains("keepalive.v1")
        supportsSessionResume = set.contains("sessionResume.v1")
    }
}

/// Wire-exact schema matching `DroneFleetTelemetry` in `DroneSessionMessages.swift`
/// consumed by macOS Pilot's `DroneFleetScheduler`.
public struct DronePortableFleetTelemetry: Codable, Equatable, Sendable {
    public let cpuFraction: Double?
    public let memoryFraction: Double?
    public let availableMemoryBytes: UInt64?
    public let workspaceFreeBytes: UInt64?
    public let stateFreeBytes: UInt64?
    public let thermalState: Int
    public let onACPower: Bool?
    public let activeJobs: Int
    public let activeAgentJobs: Int
    public let maxAgentSlots: Int
    public let liveTerminals: Int
    public let attachedTerminals: Int
    public let activePipes: Int
    public let recentOutput: Bool

    public init(
        sample: DroneHostSample,
        activeJobs: Int = 0,
        activeAgentJobs: Int = 0,
        maxAgentSlots: Int = 4,
        liveTerminals: Int = 0,
        attachedTerminals: Int = 0,
        activePipes: Int = 0,
        recentOutput: Bool = false
    ) {
        cpuFraction = sample.cpu
        memoryFraction = sample.memory
        availableMemoryBytes = sample.availableMemory
        workspaceFreeBytes = sample.workspaceFree
        stateFreeBytes = sample.stateFree
        thermalState = min(3, max(0, sample.thermal))
        onACPower = sample.onACPower
        self.activeJobs = activeJobs
        self.activeAgentJobs = activeAgentJobs
        self.maxAgentSlots = maxAgentSlots
        self.liveTerminals = liveTerminals
        self.attachedTerminals = attachedTerminals
        self.activePipes = activePipes
        self.recentOutput = recentOutput
    }
}

/// Wire-exact schema matching `DroneHeartbeatBody` in `DroneSessionMessages.swift`.
public struct DronePortableHeartbeatBody: Codable, Equatable, Sendable {
    public let status: String
    public let activeJobId: String?
    public var restarting: Bool?
    public var telemetry: DronePortableFleetTelemetry?

    private enum CodingKeys: String, CodingKey {
        case status, telemetry, restarting
        case activeJobId = "active_job_id"
    }

    public init(
        status: String,
        activeJobId: String? = nil,
        telemetry: DronePortableFleetTelemetry? = nil,
        restarting: Bool? = nil
    ) {
        self.status = status
        self.activeJobId = activeJobId
        self.telemetry = telemetry
        self.restarting = restarting
    }
}

/// Owner-only `0o600` identity and pinned controller store partitioned per
/// host via `DronePaths` (`/etc/machine-id` on Linux). Refuses silent key
/// substitution (`identityMismatch`) if a paired controller presents a new key.
public final class DronePortableIdentityAndPinStore: @unchecked Sendable {
    private let identityDir: URL
    private let pairingsDir: URL
    private let lock = NSLock()

    public init(paths: DronePaths) {
        identityDir = paths.identity
        pairingsDir = paths.pairings
    }

    public init(identityDirectory: URL, pairingsDirectory: URL) {
        identityDir = identityDirectory
        pairingsDir = pairingsDirectory
    }

    public func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        try lock.withLock {
            try DroneFileSystem.ensurePrivateDirectory(identityDir)
            let url = identityDir.appendingPathComponent("worker-static-key.bin")
            if let existing = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 32) {
                guard existing.count == 32 else { throw DronePortableProtocolError.storageFailed }
                return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: existing)
            }
            let key = Curve25519.KeyAgreement.PrivateKey()
            try DroneFileSystem.writeAtomically(key.rawRepresentation, to: url, mode: 0o600)
            return key
        }
    }

    public func loadOrCreateWorkerID() throws -> UUID {
        try lock.withLock {
            try DroneFileSystem.ensurePrivateDirectory(identityDir)
            let url = identityDir.appendingPathComponent("worker-id.txt")
            if let existing = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 64),
               let text = String(data: existing, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let uuid = UUID(uuidString: text) {
                return uuid
            }
            let uuid = UUID()
            try DroneFileSystem.writeAtomically(Data(uuid.uuidString.utf8), to: url, mode: 0o600)
            return uuid
        }
    }

    public func pinnedControllers() throws -> [UUID: Curve25519.KeyAgreement.PublicKey] {
        try lock.withLock {
            try loadPinsLocked()
        }
    }

    public func pinController(_ publicKey: Curve25519.KeyAgreement.PublicKey, for controllerID: UUID) throws {
        try lock.withLock {
            var pins = try loadPinsLocked()
            if let existing = pins[controllerID],
               !DronePortablePairingAnnouncement.constantTimeEqual(existing.rawRepresentation, publicKey.rawRepresentation) {
                throw DronePortableProtocolError.identityMismatch
            }
            pins[controllerID] = publicKey
            try savePinsLocked(pins)
        }
    }

    public func revokeController(_ controllerID: UUID) throws {
        try lock.withLock {
            var pins = try loadPinsLocked()
            pins.removeValue(forKey: controllerID)
            try savePinsLocked(pins)
        }
    }

    private func loadPinsLocked() throws -> [UUID: Curve25519.KeyAgreement.PublicKey] {
        let url = pairingsDir.appendingPathComponent("pinned-controllers.json")
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 64 * 1_024) else {
            return [:]
        }
        let rawMap = try JSONDecoder().decode([String: String].self, from: data)
        var result: [UUID: Curve25519.KeyAgreement.PublicKey] = [:]
        for (idStr, keyB64) in rawMap {
            guard let id = UUID(uuidString: idStr),
                  let keyData = Data(base64Encoded: keyB64),
                  keyData.count == 32,
                  let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { throw DronePortableProtocolError.storageFailed }
            result[id] = key
        }
        return result
    }

    private func savePinsLocked(_ pins: [UUID: Curve25519.KeyAgreement.PublicKey]) throws {
        try DroneFileSystem.ensurePrivateDirectory(pairingsDir)
        let url = pairingsDir.appendingPathComponent("pinned-controllers.json")
        var rawMap: [String: String] = [:]
        for (id, key) in pins {
            rawMap[id.uuidString] = key.rawRepresentation.base64EncodedString()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try DroneFileSystem.writeAtomically(try encoder.encode(rawMap), to: url, mode: 0o600)
    }
}

// MARK: - Non-Blocking Protocol State & Authenticated Session

/// Pure protocol state machine combining `rekey.v1` AEAD framing, `mux.v1`
/// priority scheduling + reassembly, `binary.v1`/`binary.v2` + LZ4 compression,
/// and `flow.v1` credit windows with coalesced `.windowUpdate`. Shared by both
/// `DronePortableWorker`'s non-blocking `poll(2)` loop and `DronePortableSecureSession`.
public struct DronePortableChannelState: Sendable {
    public let negotiated: DronePortableNegotiatedCapabilities
    public var cipher: DronePortableRecordCipher
    public var muxScheduler = DronePortableMuxScheduler()
    public var muxAssembler = DronePortableMuxAssembler()
    public var flow = DronePortableFlowController()

    public init(
        cipher: DronePortableRecordCipher,
        negotiated: DronePortableNegotiatedCapabilities
    ) {
        self.cipher = cipher
        self.negotiated = negotiated
    }

    /// Encodes `envelope`, runs it through `mux.v1` scheduling/fragmentation,
    /// and seals all resulting wire records using the current AEAD epoch.
    public mutating func sealEnvelope(
        _ envelope: DroneWireEnvelope,
        now: ContinuousClock.Instant = .now
    ) throws -> [Data] {
        let encoded = try DronePortableWireCodec.encodeNegotiated(
            envelope,
            allowBinary: negotiated.usesBinaryFraming,
            allowControl: negotiated.usesBinaryControl,
            compressTerminal: negotiated.compressTerminal
        )
        return try sealEncodedPayload(
            encoded,
            stream: DronePortableMuxScheduler.schedulingStream(for: envelope),
            tier: DronePortableMuxScheduler.priorityTier(for: envelope),
            now: now
        )
    }

    /// Fast-path `.output` binary encoding + optional LZ4 compression + mux + AEAD seal,
    /// bypassing JSON & Base64 entirely when `binary.v1` is negotiated.
    public mutating func sealTerminalOutput(
        sessionID: UUID,
        sequence: UInt64,
        offset: UInt64,
        data: Data,
        isFinal: Bool,
        now: ContinuousClock.Instant = .now
    ) throws -> [Data] {
        if negotiated.usesBinaryFraming {
            let encoded = try DronePortableWireCodec.encodeOutputBinary(
                sessionID: sessionID,
                sequence: sequence,
                offset: offset,
                data: data,
                isFinal: isFinal,
                compressTerminal: negotiated.compressTerminal
            )
            return try sealEncodedPayload(encoded, stream: sessionID, tier: 2, now: now)
        }
        let envelope = DroneWireEnvelope(
            kind: "output",
            sessionID: sessionID,
            body: [
                "sequence": .integer(Int64(bitPattern: sequence)),
                "offset": .integer(Int64(bitPattern: offset)),
                "data": .string(data.base64EncodedString()),
                "isFinal": .bool(isFinal),
            ]
        )
        return try sealEnvelope(envelope, now: now)
    }

    public mutating func sealEncodedPayload(
        _ encoded: Data,
        stream: UUID?,
        tier: UInt8,
        now: ContinuousClock.Instant = .now
    ) throws -> [Data] {
        try muxScheduler.enqueue(bytes: encoded, stream: stream, tier: tier)
        var records: [Data] = []
        while let piece = muxScheduler.next(fragment: negotiated.usesMux) {
            records.append(try cipher.seal(piece.bytes, now: now))
        }
        return records
    }

    /// Opens an encrypted wire record, reassembles `mux.v1` fragments if needed,
    /// and decodes `binary.v2` / `binary.v1` (with LZ4) / JSON into a `DroneWireEnvelope`.
    /// Returns `nil` when `record` is a non-final `mux.v1` fragment awaiting completion.
    public mutating func openEnvelope(_ record: Data) throws -> DroneWireEnvelope? {
        let plaintext = try cipher.open(record)
        let assembled: Data
        if negotiated.usesMux, plaintext.first == DronePortableMuxScheduler.marker {
            guard let completed = try muxAssembler.append(plaintext) else {
                return nil
            }
            assembled = completed
        } else {
            assembled = plaintext
        }
        return try DronePortableWireCodec.decodeNegotiated(
            assembled,
            allowBinary: negotiated.usesBinaryFraming,
            allowControl: negotiated.usesBinaryControl,
            compressTerminal: negotiated.compressTerminal
        )
    }
}

/// Authenticated encrypted TCP session speaking Made's exact Noise IK +
/// ChaChaPoly `PacketCodec` v1/v2 (`rekey.v1`), `binary.v1`, `binary.v2`,
/// `terminal.compress.v1`, `mux.v1`, `flow.v1`, `keepalive.v1`, and `sessionResume.v1`
/// over `any DroneTransportConnection`.
public final class DronePortableSecureSession: @unchecked Sendable {
    public let peerID: UUID
    public let peerHello: DronePortableHello
    public let negotiatedSuite: DroneKeyExchangeSuite
    public let negotiatedCapabilities: DronePortableNegotiatedCapabilities
    private let connection: any DroneTransportConnection
    private let sendLock = NSLock()
    private let receiveLock = NSLock()
    private let stateLock = NSLock()
    private var channelState: DronePortableChannelState
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(
        connection: any DroneTransportConnection,
        peerID: UUID,
        peerHello: DronePortableHello,
        cipher: DronePortableRecordCipher,
        negotiatedCapabilities: DronePortableNegotiatedCapabilities,
        suite: DroneKeyExchangeSuite = .x25519NoiseIKv1
    ) {
        self.connection = connection
        self.peerID = peerID
        self.peerHello = peerHello
        self.negotiatedCapabilities = negotiatedCapabilities
        channelState = DronePortableChannelState(cipher: cipher, negotiated: negotiatedCapabilities)
        negotiatedSuite = suite
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder = enc
    }

    public var currentSendEpoch: UInt64 {
        stateLock.withLock { channelState.cipher.currentSendEpoch }
    }

    public var currentReceiveEpoch: UInt64 {
        stateLock.withLock { channelState.cipher.currentReceiveEpoch }
    }

    public func setRekeyThresholds(_ thresholds: DronePortableRecordCipher.RekeyThresholds) {
        stateLock.withLock { channelState.cipher.rekeyThresholds = thresholds }
    }

    public func sendPlaintext(_ plaintext: Data, timeoutMilliseconds: Int32 = 10_000) throws {
        try sendLock.withLock {
            let packet = try stateLock.withLock { try channelState.cipher.seal(plaintext) }
            try connection.sendRecord(packet, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    public func receivePlaintext(timeoutMilliseconds: Int32 = 10_000) throws -> Data {
        try receiveLock.withLock {
            let packet = try connection.receiveRecord(
                maxBytes: DroneWireRecordFraming.maxFrameBytes,
                timeoutMilliseconds: timeoutMilliseconds
            )
            return try stateLock.withLock { try channelState.cipher.open(packet) }
        }
    }

    public func sendEnvelope(_ envelope: DroneWireEnvelope, timeoutMilliseconds: Int32 = 10_000) throws {
        try sendLock.withLock {
            let records = try stateLock.withLock { () -> [Data] in
                if channelState.negotiated.usesFlowControl,
                   let charge = DronePortableFlowController.creditCharge(for: envelope) {
                    _ = channelState.flow.reserveOutbound(stream: charge.stream, bytes: charge.bytes)
                }
                return try channelState.sealEnvelope(envelope)
            }
            for record in records {
                try connection.sendRecord(record, timeoutMilliseconds: timeoutMilliseconds)
            }
        }
    }

    public func receiveEnvelope(timeoutMilliseconds: Int32 = 10_000) throws -> DroneWireEnvelope {
        try receiveLock.withLock {
            let deadline: ContinuousClock.Instant? = timeoutMilliseconds > 0
                ? ContinuousClock.now + .milliseconds(Int(timeoutMilliseconds))
                : nil
            while true {
                let remainingMs: Int32
                if let deadline {
                    let comp = ContinuousClock.now.duration(to: deadline).components
                    let ms = comp.seconds * 1_000 + comp.attoseconds / 1_000_000_000_000_000
                    if ms <= 0 { throw DroneTransportBackendError.timedOut }
                    remainingMs = Int32(clamping: ms)
                } else {
                    remainingMs = timeoutMilliseconds
                }
                let packet = try connection.receiveRecord(
                    maxBytes: DroneWireRecordFraming.maxFrameBytes,
                    timeoutMilliseconds: remainingMs
                )
                let (maybeEnvelope, pendingWindowUpdates) = try stateLock.withLock { () -> (DroneWireEnvelope?, [DroneWireEnvelope]) in
                    guard let envelope = try channelState.openEnvelope(packet) else {
                        return (nil, [])
                    }
                    if channelState.negotiated.usesFlowControl {
                        if envelope.kind == "windowUpdate",
                           let stream = envelope.requestID,
                           let rawBytes = envelope.body["bytes"]?.intValue,
                           let bytes = Int(exactly: rawBytes) {
                            guard channelState.flow.applyWindowUpdate(stream: stream, bytes: bytes) else {
                                throw DronePortableProtocolError.malformedMessage
                            }
                            return (nil, [])
                        }
                        if let charge = DronePortableFlowController.creditCharge(for: envelope) {
                            guard channelState.flow.acceptInbound(stream: charge.stream, bytes: charge.bytes) else {
                                throw DronePortableProtocolError.resourceLimit
                            }
                            let updates = channelState.flow.recordInboundConsumed(stream: charge.stream, bytes: charge.bytes)
                            return (envelope, updates)
                        }
                    }
                    return (envelope, [])
                }
                if !pendingWindowUpdates.isEmpty {
                    for update in pendingWindowUpdates {
                        try? sendEnvelope(update, timeoutMilliseconds: 2_000)
                    }
                }
                if let envelope = maybeEnvelope {
                    return envelope
                }
            }
        }
    }

    public func flushPendingWindowUpdates(timeoutMilliseconds: Int32 = 2_000) throws {
        let updates = stateLock.withLock { channelState.flow.flushDueWindowUpdates(force: true) }
        for update in updates {
            try sendEnvelope(update, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    public func sendJSON<T: Encodable>(_ value: T, timeoutMilliseconds: Int32 = 10_000) throws {
        if let envelope = value as? DroneWireEnvelope {
            try sendEnvelope(envelope, timeoutMilliseconds: timeoutMilliseconds)
            return
        }
        let data = try sendLock.withLock { try encoder.encode(value) }
        try sendPlaintext(data, timeoutMilliseconds: timeoutMilliseconds)
    }

    public func receiveJSON<T: Decodable>(_ type: T.Type, timeoutMilliseconds: Int32 = 10_000) throws -> T {
        if type == DroneWireEnvelope.self, let envelope = try receiveEnvelope(timeoutMilliseconds: timeoutMilliseconds) as? T {
            return envelope
        }
        let data = try receivePlaintext(timeoutMilliseconds: timeoutMilliseconds)
        return try receiveLock.withLock { try decoder.decode(type, from: data) }
    }

    public func close() {
        connection.close()
    }

    /// Initiator-side pinned Curve25519 Noise IK handshake (matches macOS Pilot's `DroneHandshake.start`).
    public static func connectAsController(
        connection: any DroneTransportConnection,
        controllerPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerPublicKey: Curve25519.KeyAgreement.PublicKey,
        workerID: UUID,
        hello: DronePortableHello = DronePortableHello(capabilities: DronePortableHello.workerCapabilities)
    ) throws -> DronePortableSecureSession {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let helloBytes = try encoder.encode(hello)
        let started = try DroneCoreCrypto.startInitiator(
            staticPrivateKey: controllerPrivateKey,
            responderStaticPublicKey: pinnedWorkerPublicKey,
            payload: helloBytes
        )
        try connection.sendRecord(started.message, timeoutMilliseconds: 8_000)
        let response = try connection.receiveRecord(
            maxBytes: DroneWireRecordFraming.maxHandshakeBytes,
            timeoutMilliseconds: 8_000
        )
        let opened = try started.pending.receive(response)
        let peerHello = try JSONDecoder().decode(DronePortableHello.self, from: opened.payload)
        guard peerHello.selectedVersion == 1 else { throw DronePortableProtocolError.negotiationFailed }
        let negotiated = DronePortableNegotiatedCapabilities(
            capabilities: Set(hello.capabilities).intersection(peerHello.capabilities)
        )
        let cipher = try DronePortableRecordCipher(
            sendKey: opened.keys.initiatorToResponderKey,
            sendBaseNonce: opened.keys.initiatorToResponderBaseNonce,
            receiveKey: opened.keys.responderToInitiatorKey,
            receiveBaseNonce: opened.keys.responderToInitiatorBaseNonce,
            rekeyDirection: negotiated.usesRekey ? .initiatorToResponder : nil
        )
        return DronePortableSecureSession(
            connection: connection,
            peerID: workerID,
            peerHello: peerHello,
            cipher: cipher,
            negotiatedCapabilities: negotiated
        )
    }

    /// Performs the responder-side pinned Curve25519 Noise IK handshake and returns
    /// the wire response record + initialized `DronePortableChannelState` without blocking I/O.
    public static func acceptHandshake(
        firstRecord: Data,
        workerPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllers: [UUID: Curve25519.KeyAgreement.PublicKey],
        advertisedHello: DronePortableHello,
        prepareReply: ((UUID, Curve25519.KeyAgreement.PublicKey, DronePortableHello, inout DronePortableHello) throws -> Void)? = nil
    ) throws -> (
        controllerID: UUID,
        controllerKey: Curve25519.KeyAgreement.PublicKey,
        peerHello: DronePortableHello,
        replyHello: DronePortableHello,
        responseRecord: Data,
        channelState: DronePortableChannelState
    ) {
        let allowed = Array(pinnedControllers.values)
        guard !allowed.isEmpty else { throw DronePortableProtocolError.unauthorizedPeer }
        let responder: DroneCoreCrypto.PendingResponder
        do {
            responder = try DroneCoreCrypto.receiveResponder(
                staticPrivateKey: workerPrivateKey,
                message: firstRecord,
                allowedInitiators: allowed
            )
        } catch DroneCoreCrypto.Error.unauthorizedPeer {
            throw DronePortableProtocolError.unauthorizedPeer
        }
        guard let matchedEntry = pinnedControllers.first(where: {
            DronePortablePairingAnnouncement.constantTimeEqual($0.value.rawRepresentation, responder.initiatorStaticPublicKey)
        }) else {
            throw DronePortableProtocolError.unauthorizedPeer
        }
        let peerHello = try JSONDecoder().decode(DronePortableHello.self, from: responder.initiatorPayload)
        guard peerHello.selectedVersion == nil, peerHello.supportedVersions.contains(1) else {
            throw DronePortableProtocolError.negotiationFailed
        }
        let negotiatedCaps = Set(advertisedHello.capabilities).intersection(peerHello.capabilities).sorted()
        var replyHello = DronePortableHello(
            supportedVersions: [1],
            capabilities: negotiatedCaps,
            selectedVersion: 1,
            displayName: advertisedHello.displayName,
            hostName: advertisedHello.hostName,
            hardwareModel: advertisedHello.hardwareModel,
            processor: advertisedHello.processor,
            workerProfile: negotiatedCaps.contains("fleet.v1") ? advertisedHello.workerProfile : nil
        )
        try prepareReply?(matchedEntry.key, matchedEntry.value, peerHello, &replyHello)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let responded = try responder.respond(payload: try encoder.encode(replyHello))
        let negotiated = DronePortableNegotiatedCapabilities(capabilities: negotiatedCaps)
        let cipher = try DronePortableRecordCipher(
            sendKey: responded.keys.responderToInitiatorKey,
            sendBaseNonce: responded.keys.responderToInitiatorBaseNonce,
            receiveKey: responded.keys.initiatorToResponderKey,
            receiveBaseNonce: responded.keys.initiatorToResponderBaseNonce,
            rekeyDirection: negotiated.usesRekey ? .responderToInitiator : nil
        )
        let channelState = DronePortableChannelState(cipher: cipher, negotiated: negotiated)
        return (
            controllerID: matchedEntry.key,
            controllerKey: matchedEntry.value,
            peerHello: peerHello,
            replyHello: replyHello,
            responseRecord: responded.message,
            channelState: channelState
        )
    }

    /// Responder-side pinned Curve25519 Noise IK handshake (matches macOS Drone's `DroneHandshake.accept`).
    public static func acceptAsWorker(
        connection: any DroneTransportConnection,
        firstRecord: Data,
        workerPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllers: [UUID: Curve25519.KeyAgreement.PublicKey],
        advertisedHello: DronePortableHello
    ) throws -> DronePortableSecureSession {
        let accepted = try acceptHandshake(
            firstRecord: firstRecord,
            workerPrivateKey: workerPrivateKey,
            pinnedControllers: pinnedControllers,
            advertisedHello: advertisedHello
        )
        try connection.sendRecord(accepted.responseRecord, timeoutMilliseconds: 8_000)
        return DronePortableSecureSession(
            connection: connection,
            peerID: accepted.controllerID,
            peerHello: accepted.peerHello,
            cipher: accepted.channelState.cipher,
            negotiatedCapabilities: accepted.channelState.negotiated
        )
    }
}
