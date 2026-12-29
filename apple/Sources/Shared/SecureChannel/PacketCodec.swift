import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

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

    struct PhaseHeader {
        let phase: UInt8
        let update: Bool
        let counter: UInt64

        static func parse(_ packet: Data) throws -> Self {
            guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
            return try packet.withUnsafeBytes { raw in
                guard raw[0] == 2 else { throw CodecError.badVersion(raw[0]) }
                let kind = raw[1] & 0x7f
                guard kind == PacketType.reliableControl.rawValue || kind == 5 else { throw CodecError.unknownType(kind) }
                return Self(phase: raw[1] >> 7, update: kind == 5, counter: UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt64.self)))
            }
        }

        func append(to data: inout Data) {
            data.append(2)
            data.append((phase << 7) | (update ? 5 : PacketType.reliableControl.rawValue))
            withUnsafeBytes(of: counter.bigEndian) { data.append(contentsOf: $0) }
        }
    }

    // MARK: - Nonce

    /// `nonce = baseNonce XOR counter`. The 8-byte big-endian counter is XORed
    /// into the low 8 bytes of the 12-byte base nonce, guaranteeing a unique
    /// nonce per (direction, counter) for the lifetime of the key.
    static func nonce(baseNonce: Data, counter: UInt64) -> Data {
        baseNonce.withUnsafeBytes { raw in
            BaseNonce(raw).withBytes(counter: counter) { Data($0) }
        }
    }

    private static func makeNonce(baseNonce: BaseNonce, counter: UInt64) throws -> ChaChaPoly.Nonce {
        try baseNonce.withBytes(counter: counter) { try ChaChaPoly.Nonce(data: $0) }
    }

    // MARK: - Seal / Open

    private static func makeHeader(
        type: PacketType,
        counter: UInt64,
        phaseHeader: PhaseHeader?
    ) throws -> Data {
        var header = Data(capacity: headerLength)
        if let phaseHeader {
            guard phaseHeader.counter == counter, phaseHeader.phase <= 1, type == .reliableControl else {
                throw CodecError.openFailed
            }
            phaseHeader.append(to: &header)
        } else {
            appendHeader(type: type, counter: counter, to: &header)
        }
        return header
    }

    private static func sealCombined(
        plaintext: Data,
        key: SymmetricKey,
        nonce: ChaChaPoly.Nonce,
        header: Data
    ) throws -> Data {
        try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: nonce,
            authenticating: header
        ).combined
    }

    /// Seal a plaintext into scatter-gather wire parts (`header`, `ciphertext`, `tag`)
    /// without copying `box.ciphertext` and `box.tag` into a second contiguous buffer.
    static func sealParts(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce,
        phaseHeader: PhaseHeader? = nil
    ) throws -> (header: Data, ciphertext: Data, tag: Data) {
        let header = try makeHeader(type: type, counter: counter, phaseHeader: phaseHeader)
        let aeadNonce = try makeNonce(baseNonce: baseNonce, counter: counter)
        let box = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: aeadNonce,
            authenticating: header
        )
        return (header: header, ciphertext: box.ciphertext, tag: box.tag)
    }

    /// Seal a plaintext into a complete on-wire packet.
    /// Reuses CryptoKit's `SealedBox.combined` allocation (`nonce(12) | ciphertext | tag(16)`)
    /// in place to avoid a second full-payload heap allocation.
    static func seal(
        type: PacketType,
        counter: UInt64,
        plaintext: Data,
        key: SymmetricKey,
        baseNonce: BaseNonce,
        phaseHeader: PhaseHeader? = nil
    ) throws -> Data {
        let header = try makeHeader(type: type, counter: counter, phaseHeader: phaseHeader)
        let aeadNonce = try makeNonce(baseNonce: baseNonce, counter: counter)
        let bodyCount = plaintext.count + tagLength
        var packet = try sealCombined(
            plaintext: plaintext,
            key: key,
            nonce: aeadNonce,
            header: header
        )
        let nonceLength = 12
        guard packet.count == nonceLength + bodyCount else {
            let parts = try sealParts(
                type: type,
                counter: counter,
                plaintext: plaintext,
                key: key,
                baseNonce: baseNonce,
                phaseHeader: phaseHeader
            )
            var fallback = Data(capacity: headerLength + bodyCount)
            fallback.append(parts.header)
            fallback.append(parts.ciphertext)
            fallback.append(parts.tag)
            return fallback
        }
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            memmove(base.advanced(by: headerLength), base.advanced(by: nonceLength), bodyCount)
            header.withUnsafeBytes { headerRaw in
                guard let headerBase = headerRaw.baseAddress else { return }
                memcpy(base, headerBase, headerLength)
            }
        }
        packet.count = headerLength + bodyCount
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

    /// Open a packet whose header was already parsed and validated by
    /// ``parseHeader(_:)``, avoiding a second header parse and internal
    /// `SealedBox` geometric reallocations.
    static func openParsed(
        _ packet: Data,
        counter: UInt64,
        key: SymmetricKey,
        baseNonce: BaseNonce
    ) throws -> Data {
        guard packet.count >= headerLength + tagLength else { throw CodecError.shortPacket }
        let base = packet.startIndex
        let headerEnd = base + headerLength
        let header = packet[base..<headerEnd]
        let tagStart = packet.endIndex - tagLength
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: makeNonce(baseNonce: baseNonce, counter: counter),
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
        baseNonce: BaseNonce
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
