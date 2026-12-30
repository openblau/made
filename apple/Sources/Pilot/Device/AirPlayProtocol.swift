import Darwin
import Foundation

/// Private, bounded pipe protocol shared with Packages/AirPlayReceiver/main.cpp.
/// Each message is a big-endian UInt32 length, a kind byte, then its payload.
struct AirPlayPacket: Equatable, Sendable {
    enum Kind: UInt8, Sendable { case ready = 1, pin, video, stopped, heartbeat, peerActivity, discoveryFailure }
    let kind: Kind
    let payload: Data
}

struct AirPlayPacketDecoder {
    static let maximumBodyLength = 8 * 1024 * 1024
    private static let compactionThreshold = 131_072

    private var storage = Data()
    private var readOffset = 0

    var buffered: Data {
        readOffset == 0 ? storage : Data(storage[readOffset..<storage.count])
    }

    var hasBufferedBytes: Bool {
        storage.count > readOffset
    }

    enum Failure: Error { case invalidPacket }

    mutating func append(_ bytes: Data) throws -> [AirPlayPacket] {
        try bytes.withUnsafeBytes { try append($0) }
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) throws -> [AirPlayPacket] {
        var result: [AirPlayPacket] = []
        _ = try append(bytes) { kind, payload in
            let data = payload.isEmpty ? Data() : Data(payload)
            result.append(AirPlayPacket(kind: kind, payload: data))
            return true
        }
        return result
    }

    /// Parse incoming bytes and deliver each packet's payload as a borrowed
    /// slice directly into the decoder's storage without allocating an
    /// intermediate `Data` per packet. Stops early when `visit` returns `false`.
    @discardableResult
    mutating func append(
        _ bytes: UnsafeRawBufferPointer,
        visit: (AirPlayPacket.Kind, UnsafeRawBufferPointer) throws -> Bool
    ) throws -> Int {
        let incomingCount = bytes.count
        let pendingCount = storage.count - readOffset
        guard incomingCount <= 65_536,
              pendingCount + incomingCount <= Self.maximumBodyLength + 65_540 else {
            throw Failure.invalidPacket
        }
        if readOffset > 0 {
            if pendingCount == 0 {
                storage.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset >= Self.compactionThreshold
                || storage.count + incomingCount > Self.maximumBodyLength + 65_540 {
                storage.removeSubrange(0..<readOffset)
                readOffset = 0
            }
        }
        if incomingCount > 0, let base = bytes.baseAddress {
            storage.append(base.assumingMemoryBound(to: UInt8.self), count: incomingCount)
        }
        var offset = readOffset
        var packetCount = 0
        let totalCount = storage.count
        try storage.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while totalCount - offset >= 4 {
                let length = (Int(base[offset]) << 24)
                    | (Int(base[offset + 1]) << 16)
                    | (Int(base[offset + 2]) << 8)
                    | Int(base[offset + 3])
                guard length > 0, length <= Self.maximumBodyLength else { throw Failure.invalidPacket }
                guard totalCount - offset >= length + 4 else { break }
                guard let kind = AirPlayPacket.Kind(rawValue: base[offset + 4]) else {
                    throw Failure.invalidPacket
                }
                let payloadCount = length - 1
                let payloadBase = base + offset + 5
                switch kind {
                case .discoveryFailure:
                    guard payloadCount == 4 else { throw Failure.invalidPacket }
                case .pin:
                    guard payloadCount == 4 else { throw Failure.invalidPacket }
                    for idx in 0..<4 {
                        let byte = payloadBase[idx]
                        guard byte >= 48, byte <= 57 else { throw Failure.invalidPacket }
                    }
                case .video:
                    guard payloadCount > 0 else { throw Failure.invalidPacket }
                case .ready, .stopped, .heartbeat, .peerActivity:
                    guard payloadCount == 0 else { throw Failure.invalidPacket }
                }
                packetCount += 1
                guard packetCount <= 1024 else { throw Failure.invalidPacket }
                let payloadSlice = UnsafeRawBufferPointer(
                    start: payloadCount > 0 ? UnsafeRawPointer(payloadBase) : nil,
                    count: payloadCount
                )
                offset += length + 4
                let shouldContinue = try visit(kind, payloadSlice)
                if !shouldContinue { break }
            }
        }
        readOffset = offset
        if readOffset == totalCount {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        return packetCount
    }

    func finish() throws {
        guard !hasBufferedBytes else { throw Failure.invalidPacket }
    }
}

enum AirPlayDiscoveryFailure {
    static func message(for payload: Data) -> String {
        payload.withUnsafeBytes(message(for:))
    }

    static func message(for payload: UnsafeRawBufferPointer) -> String {
        let code = Int32(bitPattern: payload.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        switch code {
        case -65570:
            return "macOS blocked wireless discovery. Allow Pilot in System Settings > Privacy & Security > Local Network, then try again."
        case -65571, -65555:
            return "macOS rejected Pilot’s wireless service registration. Quit and reopen the latest Pilot app, then try again. (Bonjour \(code))"
        default:
            return "Wireless discovery could not start (Bonjour \(code)). Try again."
        }
    }
}

/// Annex B access units supplied by libairplay, never an arbitrary unbounded stream.
struct AirPlayH264AccessUnit {
    struct ParsedFrame {
        let parameterSets: [Data]
        let isKeyframe: Bool
    }

    let parameterSets: [Data]
    let sample: Data
    let isKeyframe: Bool

    init(_ bytes: Data) throws {
        var output = Data()
        let parsed = try bytes.withUnsafeBytes { rawBuffer in
            try Self.parse(rawBuffer, into: &output)
        }
        parameterSets = parsed.parameterSets
        sample = output
        isKeyframe = parsed.isKeyframe
    }

    /// Convert an Annex-B access unit directly from a borrowed slice into a
    /// caller-reused AVCC buffer, avoiding per-frame `Data` allocations.
    static func parse(
        _ rawBuffer: UnsafeRawBufferPointer,
        into output: inout Data
    ) throws -> ParsedFrame {
        output.removeAll(keepingCapacity: true)
        let count = rawBuffer.count
        guard count <= AirPlayPacketDecoder.maximumBodyLength else {
            throw AirPlayPacketDecoder.Failure.invalidPacket
        }
        guard count >= 3,
              let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
              base[0] == 0, base[1] == 0 else {
            throw AirPlayPacketDecoder.Failure.invalidPacket
        }
        var naluStart: Int
        if base[2] == 1 {
            naluStart = 3
        } else if count >= 4, base[2] == 0, base[3] == 1 {
            naluStart = 4
        } else {
            throw AirPlayPacketDecoder.Failure.invalidPacket
        }

        var sets: [Data] = []
        var keyframe = false
        var boundaryCount = 1
        var reservedOutput = false
        while true {
            // Find the next start code at or after `naluStart` using NEON-accelerated memchr.
            var nextOffset = count
            var nextStart = count
            var search = naluStart + 2
            while search < count {
                guard let hit = Darwin.memchr(base + search, 0x01, count - search) else {
                    break
                }
                let pos = UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)) - base
                if base[pos - 1] == 0, base[pos - 2] == 0 {
                    if pos - 3 >= naluStart, base[pos - 3] == 0 {
                        nextOffset = pos - 3
                        nextStart = pos + 1
                    } else {
                        nextOffset = pos - 2
                        nextStart = pos + 1
                    }
                    break
                }
                search = pos + 1
            }

            let hasNext = nextOffset < count
            if hasNext {
                guard boundaryCount < 4096 else {
                    throw AirPlayPacketDecoder.Failure.invalidPacket
                }
                boundaryCount += 1
            }

            let unitLength = nextOffset - naluStart
            guard unitLength > 0, base[naluStart] & 0x80 == 0 else {
                throw AirPlayPacketDecoder.Failure.invalidPacket
            }
            let kind = base[naluStart] & 0x1F
            if kind == 7 || kind == 8 {
                guard unitLength <= 65_536 else {
                    throw AirPlayPacketDecoder.Failure.invalidPacket
                }
                sets.append(Data(bytes: base + naluStart, count: unitLength))
            } else {
                if !reservedOutput {
                    output.reserveCapacity(count - naluStart + 16)
                    reservedOutput = true
                }
                if kind == 5 { keyframe = true }
                var lengthBE = UInt32(unitLength).bigEndian
                withUnsafeBytes(of: &lengthBE) { output.append(contentsOf: $0) }
                output.append(base + naluStart, count: unitLength)
            }

            guard hasNext else { break }
            naluStart = nextStart
        }
        return ParsedFrame(parameterSets: sets, isKeyframe: keyframe)
    }
}

/// All deadlines use a monotonic clock. Idle receivers may wait indefinitely;
/// startup, partial messages, pairing and a nonresponsive helper may not.
struct AirPlayWatchdog {
    var started: TimeInterval
    var lastHeartbeat: TimeInterval
    var ready = false
    var partialMessageSince: TimeInterval?
    var pairingSince: TimeInterval?
    var lastPeerActivity: TimeInterval?

    func failure(at now: TimeInterval) -> String? {
        if !ready, now - started > 10 { return "Wireless receiver did not start. Try again." }
        if ready, now - lastHeartbeat > 5 { return "Wireless receiver stopped responding. Try again." }
        if let partialMessageSince, now - partialMessageSince > 5 {
            return "The wireless video stream was interrupted. Connect again."
        }
        if let pairingSince, now - pairingSince > 90 { return "Pairing timed out. Try again for a new code." }
        if let lastPeerActivity, now - lastPeerActivity > 30 {
            return "The device stopped responding. Check Wi-Fi and start Screen Mirroring again."
        }
        return nil
    }
}
