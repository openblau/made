import Foundation
import CryptoKit

/// Wire format + AEAD seal/open for the encrypted transport.
///
/// Packet layout (all multi-byte integers big-endian):
///
///   v1 (10-byte AAD header):
///     version(1, =0x01) | type(1) | counter(UInt64 BE) | ciphertext | tag(16)
///
///   v2 (11-byte AAD header — supports in-band `.keyUpdate`, key-phase parity
///   bit, and negotiated suite tag while preserving `0x01` compatibility):
///     version(1, =0x02) | type(1) | flags(1) | counter(UInt64 BE) | ciphertext | tag(16)
///       flags bit 0 (0x01): keyPhase (epoch & 1)
///       flags bits 1..3 (0x0E): suiteBits (NoiseSuite raw value 0..7)
///       flags bits 4..7 (0xF0): reserved (must be 0)
///
/// All clear header bytes are authenticated as ChaChaPoly AAD. The per-packet
/// nonce is `baseNonce XOR counter`, where `counter` is a per-direction,
/// per-epoch monotonic sequence number.
enum PacketCodec {

    static let version: UInt8 = 0x01
    static let v2Version: UInt8 = 0x02
    static let tagLength = 16
    static let headerLength = 10    // v1: 1 + 1 + 8
    static let v2HeaderLength = 11  // v2: 1 + 1 + 1 + 8
    static let v2FlagKeyPhase: UInt8 = 0x01
    static let v2SuiteMask: UInt8 = 0x0E
    static let v2SuiteShift: UInt8 = 1
    static let v2ReservedFlagsMask: UInt8 = 0xF0

    /// Logical packet kinds carried on the channel.
    enum PacketType: UInt8, Equatable, Sendable {
        case handshake = 0x01       // Noise IK handshake messages
        case reliableControl = 0x02 // Control / Drone frame, ACK-tracked
        case ack = 0x03             // Acknowledges a reliable message by msgID
        case bestEffortBlob = 0x04  // Fire-and-forget blob / video chunk
        case keyUpdate = 0x05       // v2-only in-band symmetric rekey notification
    }

    enum CodecError: Error, Equatable, Sendable {
        case shortPacket
        case badVersion(UInt8)
        case unknownType(UInt8)
        case malformedHeader
        case openFailed
    }

    struct ParsedHeader: Equatable, Sendable {
        let version: UInt8
        let type: PacketType
        let keyPhase: Bool
        let suiteBits: UInt8
        let counter: UInt64
        let headerLength: Int
    }

    /// Stack-only 96-bit base nonce (`hi: UInt32`, `lo: UInt64`) avoiding heap
    /// allocation when constructing per-packet `ChaChaPoly.Nonce` values.
    struct BaseNonce: Equatable, Sendable {
        let hi: UInt32
        let lo: UInt64

        init(hi: UInt32, lo: UInt64) {
            self.hi = hi
            self.lo = lo
        }

        init(_ data: Data) {
            precondition(data.count == 12, "base nonce must be 12 bytes")
            var rawHi: UInt32 = 0
            var rawLo: UInt64 = 0
            data.withUnsafeBytes { src in
                withUnsafeMutableBytes(of: &rawHi) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[0..<4]))
                }
                withUnsafeMutableBytes(of: &rawLo) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[4..<12]))
                }
            }
            hi = UInt32(bigEndian: rawHi)
            lo = UInt64(bigEndian: rawLo)
        }

        var rawBytes: Data {
            nonceBytes(counter: 0)
        }

        func makeNonce(counter: UInt64) throws -> ChaChaPoly.Nonce {
            let xored = lo ^ counter
            var words: (UInt32, UInt32, UInt32) = (
                hi.bigEndian,
                UInt32(truncatingIfNeeded: xored >> 32).bigEndian,
                UInt32(truncatingIfNeeded: xored).bigEndian
            )
            return try withUnsafeBytes(of: &words) { try ChaChaPoly.Nonce(data: $0) }
        }

        func nonceBytes(counter: UInt64) -> Data {
            let xored = lo ^ counter
            var words: (UInt32, UInt32, UInt32) = (
                hi.bigEndian,
                UInt32(truncatingIfNeeded: xored >> 32).bigEndian,
                UInt32(truncatingIfNeeded: xored).bigEndian
            )
            return withUnsafeBytes(of: &words) { Data($0) }
        }
    }

    /// A decoded-but-still-sealed packet: header fields plus the encrypted body.
    struct SealedPacket: Equatable, Sendable {
        let version: UInt8
        let type: PacketType
        let keyPhase: Bool
        let suiteBits: UInt8
        let counter: UInt64
        let ciphertextAndTag: Data
    }

    // MARK: - Header

    static func encodeHeader(type: PacketType, counter: UInt64) -> Data {
        var data = Data(capacity: headerLength)
        appendHeader(type: type, counter: counter, to: &data)
        return data
    }

    static func encodeV2Header(
        type: PacketType,
        keyPhase: Bool,
        suiteBits: UInt8 = 0,
        counter: UInt64
    ) -> Data {
        var data = Data(capacity: v2HeaderLength)
        appendV2Header(
            type: type,
            keyPhase: keyPhase,
            suiteBits: suiteBits,
            counter: counter,
            to: &data
        )
        return data
    }

    private static func appendHeader(type: PacketType, counter: UInt64, to data: inout Data) {
        data.append(version)
        data.append(type.rawValue)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendV2Header(
        type: PacketType,
        keyPhase: Bool,
        suiteBits: UInt8,
        counter: UInt64,
        to data: inout Data
    ) {
        data.append(v2Version)
        data.append(type.rawValue)
        let flags = (keyPhase ? v2FlagKeyPhase : 0) | ((suiteBits & 0x07) << v2SuiteShift)
        data.append(flags)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    // MARK: - Nonce

    /// `nonce = baseNonce XOR counter`. The 8-byte big-endian counter is XORed
    /// into the low 8 bytes of the 12-byte base nonce, guaranteeing a unique
    /// nonce per (direction, epoch, counter).
    static func nonce(baseNonce: Data, counter: UInt64) -> Data {
        BaseNonce(baseNonce).nonceBytes(counter: counter)
    }

    // MARK: - Seal / Open (v1)

    /// Seal a plaintext into a complete v1 on-wire packet.
    static func seal(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> Data {
        try seal(
            type: type,
            counter: counter,
            plaintext: plaintext,
            key: key,
            baseNonce: BaseNonce(baseNonce)
        )
    }

    /// Seal a plaintext into a complete v1 on-wire packet using a stack `BaseNonce`.
    static func seal(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        guard type != .keyUpdate else { throw CodecError.unknownType(type.rawValue) }
        var packet = Data(capacity: headerLength + plaintext.count + tagLength)
        appendHeader(type: type, counter: counter, to: &packet)
        let aeadNonce = try baseNonce.makeNonce(counter: counter)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: aeadNonce,
            authenticating: packet
        )
        packet.append(box.ciphertext)
        packet.append(box.tag)
        return packet
    }

    /// Seal a plaintext directly into a 4-byte length-prefixed v1 wire frame in one
    /// pre-sized allocation, eliminating the separate `DroneWire.frame` copy.
    static func sealLengthPrefixed(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce,
        maxFrameBytes: Int
    ) throws -> Data? {
        guard type != .keyUpdate else { throw CodecError.unknownType(type.rawValue) }
        let packetLength = headerLength + plaintext.count + tagLength
        guard packetLength <= maxFrameBytes,
              let wireLength = UInt32(exactly: packetLength)
        else { return nil }
        var framed = Data(capacity: 4 + packetLength)
        var lengthBE = wireLength.bigEndian
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        let headerStart = framed.count
        appendHeader(type: type, counter: counter, to: &framed)
        let headerSlice = framed[headerStart..<(headerStart + headerLength)]
        let aeadNonce = try baseNonce.makeNonce(counter: counter)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: aeadNonce,
            authenticating: headerSlice
        )
        framed.append(box.ciphertext)
        framed.append(box.tag)
        return framed
    }

    // MARK: - Seal (v2)

    /// Seal a plaintext into a complete v2 on-wire packet authenticating all 11
    /// clear header bytes (version, type, key-phase/suite flags, counter) as AAD.
    static func sealV2(
        type: PacketType,
        keyPhase: Bool,
        suiteBits: UInt8 = 0,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        var packet = Data(capacity: v2HeaderLength + plaintext.count + tagLength)
        appendV2Header(
            type: type,
            keyPhase: keyPhase,
            suiteBits: suiteBits,
            counter: counter,
            to: &packet
        )
        let aeadNonce = try baseNonce.makeNonce(counter: counter)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: aeadNonce,
            authenticating: packet
        )
        packet.append(box.ciphertext)
        packet.append(box.tag)
        return packet
    }

    static func sealV2(
        type: PacketType,
        keyPhase: Bool,
        suiteBits: UInt8 = 0,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> Data {
        try sealV2(
            type: type,
            keyPhase: keyPhase,
            suiteBits: suiteBits,
            counter: counter,
            plaintext: plaintext,
            key: key,
            baseNonce: BaseNonce(baseNonce)
        )
    }

    /// Seal a plaintext directly into a 4-byte length-prefixed v2 wire frame in one
    /// pre-sized allocation, authenticating all 11 clear header bytes as AEAD AAD.
    static func sealV2LengthPrefixed(
        type: PacketType,
        keyPhase: Bool,
        suiteBits: UInt8 = 0,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce,
        maxFrameBytes: Int
    ) throws -> Data? {
        let packetLength = v2HeaderLength + plaintext.count + tagLength
        guard packetLength <= maxFrameBytes,
              let wireLength = UInt32(exactly: packetLength)
        else { return nil }
        var framed = Data(capacity: 4 + packetLength)
        var lengthBE = wireLength.bigEndian
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        let headerStart = framed.count
        appendV2Header(
            type: type,
            keyPhase: keyPhase,
            suiteBits: suiteBits,
            counter: counter,
            to: &framed
        )
        let headerSlice = framed[headerStart..<(headerStart + v2HeaderLength)]
        let aeadNonce = try baseNonce.makeNonce(counter: counter)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: aeadNonce,
            authenticating: headerSlice
        )
        framed.append(box.ciphertext)
        framed.append(box.tag)
        return framed
    }

    // MARK: - Parse / Open (v1 & v2)

    /// Parse and validate only the clear v1 (10-byte) or v2 (11-byte) header
    /// without copying the encrypted body.
    static func parseHeader(_ packet: Data) throws -> ParsedHeader {
        guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
        return try packet.withUnsafeBytes { raw in
            let ver = raw[0]
            switch ver {
            case version:
                guard let type = PacketType(rawValue: raw[1]), type != .keyUpdate else {
                    throw CodecError.unknownType(raw[1])
                }
                var rawCounter: UInt64 = 0
                withUnsafeMutableBytes(of: &rawCounter) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[2..<10]))
                }
                return ParsedHeader(
                    version: ver,
                    type: type,
                    keyPhase: false,
                    suiteBits: 0,
                    counter: UInt64(bigEndian: rawCounter),
                    headerLength: headerLength
                )

            case v2Version:
                guard packet.count >= v2HeaderLength + tagLength else {
                    throw CodecError.shortPacket
                }
                guard let type = PacketType(rawValue: raw[1]) else {
                    throw CodecError.unknownType(raw[1])
                }
                let flags = raw[2]
                guard (flags & v2ReservedFlagsMask) == 0 else {
                    throw CodecError.malformedHeader
                }
                let keyPhase = (flags & v2FlagKeyPhase) != 0
                let suiteBits = (flags & v2SuiteMask) >> v2SuiteShift
                var rawCounter: UInt64 = 0
                withUnsafeMutableBytes(of: &rawCounter) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[3..<11]))
                }
                return ParsedHeader(
                    version: ver,
                    type: type,
                    keyPhase: keyPhase,
                    suiteBits: suiteBits,
                    counter: UInt64(bigEndian: rawCounter),
                    headerLength: v2HeaderLength
                )

            default:
                throw CodecError.badVersion(ver)
            }
        }
    }

    /// Parse the clear header of an on-wire v1 or v2 packet without decrypting.
    static func parse(_ packet: Data) throws -> SealedPacket {
        let header = try parseHeader(packet)
        let body = packet[(packet.startIndex + header.headerLength)...]
        return SealedPacket(
            version: header.version,
            type: header.type,
            keyPhase: header.keyPhase,
            suiteBits: header.suiteBits,
            counter: header.counter,
            ciphertextAndTag: body
        )
    }

    /// Zero-copy open for a v1 or v2 packet whose header was already parsed by
    /// ``parseHeader(_:)``, authenticating the exact clear header bytes as AAD.
    static func openParsed(
        _ packet: Data,
        header: ParsedHeader,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        guard packet.count >= header.headerLength + tagLength else {
            throw CodecError.shortPacket
        }
        let base = packet.startIndex
        let headerEnd = base + header.headerLength
        let tagStart = packet.endIndex - tagLength
        let aad = packet[base..<headerEnd]
        let ciphertext = packet[headerEnd..<tagStart]
        let tag = packet[tagStart..<packet.endIndex]

        do {
            let aeadNonce = try baseNonce.makeNonce(counter: header.counter)
            let box = try ChaChaPoly.SealedBox(
                nonce: aeadNonce,
                ciphertext: ciphertext,
                tag: tag
            )
            return try ChaChaPoly.open(box, using: key, authenticating: aad)
        } catch {
            throw CodecError.openFailed
        }
    }

    /// Zero-copy open using a parsed counter (automatically handles v1 and v2 headers).
    static func openParsed(
        _ packet: Data,
        counter: UInt64,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        let parsedHeader = try parseHeader(packet)
        guard parsedHeader.counter == counter else { throw CodecError.openFailed }
        return try openParsed(packet, header: parsedHeader, key: key, baseNonce: baseNonce)
    }

    /// Zero-copy open using raw 12-byte base-nonce `Data`.
    static func openParsed(
        _ packet: Data,
        counter: UInt64,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> Data {
        try openParsed(
            packet,
            counter: counter,
            key: key,
            baseNonce: BaseNonce(baseNonce)
        )
    }

    /// Open a sealed v1 or v2 packet, authenticating the clear header as AAD.
    /// Throws `openFailed` on any tampering (header, ciphertext, or tag).
    static func open(
        _ packet: Data,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> (type: PacketType, counter: UInt64, plaintext: Data) {
        let header = try parseHeader(packet)
        let plaintext = try openParsed(
            packet,
            header: header,
            key: key,
            baseNonce: BaseNonce(baseNonce)
        )
        return (header.type, header.counter, plaintext)
    }
}
