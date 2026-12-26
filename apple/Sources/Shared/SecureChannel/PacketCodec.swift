import Foundation
import CryptoKit

/// Wire format + AEAD seal/open for the encrypted transport.
///
/// Packet layout (all multi-byte integers big-endian):
///
///     version(1, =0x01) | type(1) | counter(UInt64 BE) | ciphertext | tag(16)
///
/// The 10-byte header (`version|type|counter`) is authenticated as ChaChaPoly
/// AAD but sent in the clear. The per-packet nonce is `baseNonce XOR counter`,
/// where `counter` is a per-direction monotonic sequence number. The base nonce
/// is derived once by the handshake (see `CryptoCore.splitTransport`).
enum PacketCodec {

    static let version: UInt8 = 0x01
    static let tagLength = 16
    static let headerLength = 10  // 1 + 1 + 8

    /// Logical packet kinds carried on the channel.
    enum PacketType: UInt8 {
        case handshake = 0x01      // Noise IK handshake messages
        case reliableControl = 0x02 // JSON utf8 control message, ACK-tracked
        case ack = 0x03            // acknowledges a reliable message by msgID
        case bestEffortBlob = 0x04  // fire-and-forget blob / video chunk
    }

    enum CodecError: Error, Equatable {
        case shortPacket
        case badVersion(UInt8)
        case unknownType(UInt8)
        case openFailed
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
    struct SealedPacket {
        let type: PacketType
        let counter: UInt64
        let ciphertextAndTag: Data
    }

    // MARK: - Header

    static func encodeHeader(type: PacketType, counter: UInt64) -> Data {
        var data = Data(capacity: headerLength)
        appendHeader(type: type, counter: counter, to: &data)
        return data
    }

    private static func appendHeader(type: PacketType, counter: UInt64, to data: inout Data) {
        data.append(version)
        data.append(type.rawValue)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    // MARK: - Nonce

    /// `nonce = baseNonce XOR counter`. The 8-byte big-endian counter is XORed
    /// into the low 8 bytes of the 12-byte base nonce, guaranteeing a unique
    /// nonce per (direction, counter) for the lifetime of the key.
    static func nonce(baseNonce: Data, counter: UInt64) -> Data {
        BaseNonce(baseNonce).nonceBytes(counter: counter)
    }

    // MARK: - Seal / Open

    /// Seal a plaintext into a complete on-wire packet.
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

    /// Seal a plaintext into a complete on-wire packet using a stack `BaseNonce`.
    static func seal(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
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

    /// Seal a plaintext directly into a 4-byte length-prefixed wire frame in one
    /// pre-sized allocation, eliminating the separate `DroneWire.frame` copy.
    static func sealLengthPrefixed(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce,
        maxFrameBytes: Int
    ) throws -> Data? {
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

    /// Parse and validate only the 10-byte clear header without copying the body.
    static func parseHeader(_ packet: Data) throws -> (type: PacketType, counter: UInt64) {
        guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
        return try packet.withUnsafeBytes { raw in
            let ver = raw[0]
            guard ver == version else { throw CodecError.badVersion(ver) }
            guard let type = PacketType(rawValue: raw[1]) else {
                throw CodecError.unknownType(raw[1])
            }
            var rawCounter: UInt64 = 0
            withUnsafeMutableBytes(of: &rawCounter) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[2..<10]))
            }
            return (type, UInt64(bigEndian: rawCounter))
        }
    }

    /// Parse the clear header of an on-wire packet without decrypting.
    static func parse(_ packet: Data) throws -> SealedPacket {
        let header = try parseHeader(packet)
        let body = packet[(packet.startIndex + headerLength)...]
        return SealedPacket(type: header.type, counter: header.counter, ciphertextAndTag: body)
    }

    /// Zero-copy open for a packet whose header was already parsed and validated
    /// by ``parseHeader(_:)``, slicing ciphertext and tag directly without
    /// allocating a `combined` buffer.
    static func openParsed(
        _ packet: Data,
        counter: UInt64,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
        let base = packet.startIndex
        let headerEnd = base + headerLength
        let tagStart = packet.endIndex - tagLength
        let header = packet[base..<headerEnd]
        let ciphertext = packet[headerEnd..<tagStart]
        let tag = packet[tagStart..<packet.endIndex]

        do {
            let aeadNonce = try baseNonce.makeNonce(counter: counter)
            let box = try ChaChaPoly.SealedBox(
                nonce: aeadNonce,
                ciphertext: ciphertext,
                tag: tag
            )
            return try ChaChaPoly.open(box, using: key, authenticating: header)
        } catch {
            throw CodecError.openFailed
        }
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

    /// Open a sealed packet, authenticating the clear header as AAD. Throws
    /// `openFailed` on any tampering (header, ciphertext, or tag).
    static func open(
        _ packet: Data,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> (type: PacketType, counter: UInt64, plaintext: Data) {
        let header = try parseHeader(packet)
        let plaintext = try openParsed(
            packet,
            counter: header.counter,
            key: key,
            baseNonce: BaseNonce(baseNonce)
        )
        return (header.type, header.counter, plaintext)
    }
}
