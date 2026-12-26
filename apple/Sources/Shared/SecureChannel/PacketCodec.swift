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
        precondition(baseNonce.count == 12, "base nonce must be 12 bytes")
        var data = Data(count: 12)
        var be = counter.bigEndian
        data.withUnsafeMutableBytes { dst in
            baseNonce.withUnsafeBytes { src in
                dst.copyMemory(from: src)
            }
            withUnsafeBytes(of: &be) { ctr in
                for index in 0..<8 {
                    dst[4 + index] ^= ctr[index]
                }
            }
        }
        return data
    }

    private static func makeNonce(baseNonce: Data, counter: UInt64) throws -> ChaChaPoly.Nonce {
        precondition(baseNonce.count == 12, "base nonce must be 12 bytes")
        var be = counter.bigEndian
        return try withUnsafeTemporaryAllocation(byteCount: 12, alignment: 1) { dst in
            baseNonce.withUnsafeBytes { src in
                dst.copyMemory(from: src)
            }
            withUnsafeBytes(of: &be) { ctr in
                for index in 0..<8 {
                    dst[4 + index] ^= ctr[index]
                }
            }
            return try ChaChaPoly.Nonce(data: UnsafeRawBufferPointer(dst))
        }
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
        var packet = Data(capacity: headerLength + plaintext.count + tagLength)
        appendHeader(type: type, counter: counter, to: &packet)
        let aeadNonce = try makeNonce(baseNonce: baseNonce, counter: counter)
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

    private static func appendNonceBytes(baseNonce: Data, counter: UInt64, to output: inout Data) {
        precondition(baseNonce.count == 12, "base nonce must be 12 bytes")
        var be = counter.bigEndian
        withUnsafeTemporaryAllocation(byteCount: 12, alignment: 1) { dst in
            baseNonce.withUnsafeBytes { src in
                dst.copyMemory(from: src)
            }
            withUnsafeBytes(of: &be) { ctr in
                for index in 0..<8 {
                    dst[4 + index] ^= ctr[index]
                }
            }
            output.append(contentsOf: UnsafeRawBufferPointer(dst))
        }
    }

    /// Open a packet whose header was already parsed and validated by
    /// ``parseHeader(_:)``, avoiding a second header parse and internal
    /// `SealedBox` geometric reallocations.
    static func openParsed(
        _ packet: Data,
        counter: UInt64,
        key: SymmetricKey,
        baseNonce: Data
    ) throws -> Data {
        guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
        let base = packet.startIndex
        let headerEnd = base + headerLength
        let header = packet[base..<headerEnd]
        let tagStart = packet.endIndex - tagLength
        var nonceBytes = Data(capacity: 12)
        appendNonceBytes(baseNonce: baseNonce, counter: counter, to: &nonceBytes)
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: ChaChaPoly.Nonce(data: nonceBytes),
                ciphertext: packet[headerEnd..<tagStart],
                tag: packet[tagStart...]
            )
            return try ChaChaPoly.open(box, using: key, authenticating: header)
        } catch {
            throw CodecError.openFailed
        }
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
            baseNonce: baseNonce
        )
        return (header.type, header.counter, plaintext)
    }
}
