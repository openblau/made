import Foundation

/// Compact binary framing (`binary.v2`, magic byte `0x02`) for high-frequency
/// control, flow-control, sync-ack, and benchmark-ack frames, eliminating JSON
/// coder overhead and achieving ~75–90% wire savings on hot control traffic
/// while preserving strict v1 / `binary.v1` backwards compatibility.
extension DroneProtocolCodec {
    static let binaryV2FrameMagic: UInt8 = 0x02

    enum BinaryV2Kind: UInt8 {
        case ack = 1
        case acknowledge = 2
        case windowUpdate = 3
        case heartbeat = 4
        case resize = 5
        case toolSyncChunkAck = 6
        case benchmarkAck = 7
    }

    static func encodeNegotiated(
        _ envelope: DroneEnvelope,
        allowBinary: Bool,
        allowBinaryV2: Bool
    ) throws -> Data {
        try DroneProtocolCoder().encodeNegotiated(
            envelope,
            allowBinary: allowBinary,
            allowBinaryV2: allowBinaryV2
        )
    }

    static func decodeNegotiated(
        _ data: Data,
        allowBinary: Bool,
        allowBinaryV2: Bool
    ) throws -> DroneEnvelope {
        try DroneProtocolCoder().decodeNegotiated(
            data,
            allowBinary: allowBinary,
            allowBinaryV2: allowBinaryV2
        )
    }

    static func encodeBinaryV2IfSupported(_ envelope: DroneEnvelope) -> Data? {
        switch (envelope.kind, envelope.body) {
        case (.ack, .empty):
            guard let requestID = envelope.requestID,
                  envelope.lease == nil,
                  envelope.idempotencyKey == nil
            else { return nil }
            let hasSession = envelope.sessionID != nil
            var out = Data(capacity: hasSession ? 36 : 20)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.ack.rawValue)
            out.append(hasSession ? 1 : 0)
            out.append(0)
            appendUUID(requestID, to: &out)
            if let sessionID = envelope.sessionID {
                appendUUID(sessionID.rawValue, to: &out)
            }
            return out

        case (.acknowledge, .attach(let body)):
            guard let requestID = envelope.requestID,
                  let sessionID = envelope.sessionID,
                  envelope.lease == nil,
                  envelope.idempotencyKey == nil
            else { return nil }
            var out = Data(capacity: 52)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.acknowledge.rawValue)
            out.append(0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendUUID(sessionID.rawValue, to: &out)
            appendBE64(body.afterSequence, to: &out)
            appendBE64(body.afterOffset, to: &out)
            return out

        case (.windowUpdate, .windowUpdate(let body)):
            return encodeBinaryV2WindowUpdate(envelope, body: body)

        case (.heartbeat, .empty):
            guard envelope.requestID == nil,
                  envelope.sessionID == nil,
                  envelope.lease == nil,
                  envelope.idempotencyKey == nil
            else { return nil }
            var out = Data(capacity: 4)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.heartbeat.rawValue)
            out.append(0)
            out.append(0)
            return out

        case (.heartbeat, .heartbeat(let body)):
            return encodeBinaryV2Heartbeat(envelope, body: body)

        case (.resize, .resize(let body)):
            guard let requestID = envelope.requestID,
                  let sessionID = envelope.sessionID,
                  envelope.lease == nil,
                  envelope.idempotencyKey == nil
            else { return nil }
            var out = Data(capacity: 40)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.resize.rawValue)
            out.append(0)
            out.append(0)
            appendUUID(requestID, to: &out)
            appendUUID(sessionID.rawValue, to: &out)
            appendBE16(body.columns, to: &out)
            appendBE16(body.rows, to: &out)
            return out

        case (.toolSyncChunkAck, .toolSyncChunkAck(let body)):
            return encodeBinaryV2ToolSyncChunkAck(envelope, body: body)

        case (.benchmarkAck, .benchmarkAck(let body)):
            return encodeBinaryV2BenchmarkAck(envelope, body: body)

        default:
            return nil
        }
    }

    static func decodeBinaryV2(_ data: Data) throws -> DroneEnvelope {
        guard data.count >= 4 else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        guard data[base] == binaryV2FrameMagic,
              let kind = BinaryV2Kind(rawValue: data[base + 1])
        else { throw DroneProtocolError.malformedMessage }
        let b2 = data[base + 2]
        let b3 = data[base + 3]

        switch kind {
        case .ack:
            guard b3 == 0, b2 == 0 || b2 == 1 else {
                throw DroneProtocolError.malformedMessage
            }
            let hasSession = b2 == 1
            let expectedBytes = hasSession ? 36 : 20
            guard data.count == expectedBytes else {
                throw DroneProtocolError.malformedMessage
            }
            return DroneEnvelope(
                kind: .ack,
                requestID: readUUID(data, at: base + 4),
                sessionID: hasSession ? DroneSessionID(rawValue: readUUID(data, at: base + 20)) : nil
            )

        case .acknowledge:
            guard b2 == 0, b3 == 0, data.count == 52 else {
                throw DroneProtocolError.malformedMessage
            }
            return DroneEnvelope(
                kind: .acknowledge,
                requestID: readUUID(data, at: base + 4),
                sessionID: DroneSessionID(rawValue: readUUID(data, at: base + 20)),
                body: .attach(DroneAttachBody(
                    afterSequence: readBE64(data, at: base + 36),
                    afterOffset: readBE64(data, at: base + 44)
                ))
            )

        case .windowUpdate:
            return try decodeBinaryV2WindowUpdate(data, b2: b2, b3: b3)

        case .heartbeat:
            return try decodeBinaryV2Heartbeat(data, b2: b2, b3: b3)

        case .resize:
            guard b2 == 0, b3 == 0, data.count == 40 else {
                throw DroneProtocolError.malformedMessage
            }
            return DroneEnvelope(
                kind: .resize,
                requestID: readUUID(data, at: base + 4),
                sessionID: DroneSessionID(rawValue: readUUID(data, at: base + 20)),
                body: .resize(DroneResizeBody(
                    columns: readBE16(data, at: base + 36),
                    rows: readBE16(data, at: base + 38)
                ))
            )

        case .toolSyncChunkAck:
            return try decodeBinaryV2ToolSyncChunkAck(data, b2: b2, b3: b3)

        case .benchmarkAck:
            return try decodeBinaryV2BenchmarkAck(data, b2: b2, b3: b3)
        }
    }

    // MARK: - Private Encoders & Decoders

    private static func encodeBinaryV2WindowUpdate(
        _ envelope: DroneEnvelope,
        body: DroneWindowUpdateBody
    ) -> Data? {
        guard envelope.lease == nil, envelope.idempotencyKey == nil else { return nil }
        var flags = body.scope.rawValue & 0x03
        if body.consumedOffset != nil { flags |= (1 << 2) }
        switch body.scope {
        case .connection:
            guard envelope.sessionID == nil, envelope.requestID == nil, body.consumedOffset == nil else {
                return nil
            }
            var out = Data(capacity: 8)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.windowUpdate.rawValue)
            out.append(flags)
            out.append(0)
            appendBE32(body.creditBytes, to: &out)
            return out

        case .sessionOutput:
            guard let sessionID = envelope.sessionID, envelope.requestID == nil, body.consumedOffset == nil else {
                return nil
            }
            var out = Data(capacity: 24)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.windowUpdate.rawValue)
            out.append(flags)
            out.append(0)
            appendBE32(body.creditBytes, to: &out)
            appendUUID(sessionID.rawValue, to: &out)
            return out

        case .pipeInput:
            guard let sessionID = envelope.sessionID, envelope.requestID == nil else { return nil }
            var out = Data(capacity: body.consumedOffset == nil ? 24 : 32)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.windowUpdate.rawValue)
            out.append(flags)
            out.append(0)
            appendBE32(body.creditBytes, to: &out)
            appendUUID(sessionID.rawValue, to: &out)
            if let consumedOffset = body.consumedOffset {
                appendBE64(consumedOffset, to: &out)
            }
            return out

        case .toolOutput:
            guard let requestID = envelope.requestID, envelope.sessionID == nil, body.consumedOffset == nil else {
                return nil
            }
            var out = Data(capacity: 24)
            out.append(binaryV2FrameMagic)
            out.append(BinaryV2Kind.windowUpdate.rawValue)
            out.append(flags)
            out.append(0)
            appendBE32(body.creditBytes, to: &out)
            appendUUID(requestID, to: &out)
            return out
        }
    }

    private static func decodeBinaryV2WindowUpdate(
        _ data: Data,
        b2: UInt8,
        b3: UInt8
    ) throws -> DroneEnvelope {
        guard b3 == 0, (b2 & ~UInt8(0x07)) == 0,
              let scope = DroneFlowStreamScope(rawValue: b2 & 0x03),
              data.count >= 8
        else { throw DroneProtocolError.malformedMessage }
        let hasConsumedOffset = (b2 & (1 << 2)) != 0
        let base = data.startIndex
        let creditBytes = readBE32(data, at: base + 4)

        switch scope {
        case .connection:
            guard !hasConsumedOffset, data.count == 8 else { throw DroneProtocolError.malformedMessage }
            return DroneEnvelope(
                kind: .windowUpdate,
                body: .windowUpdate(DroneWindowUpdateBody(scope: .connection, creditBytes: creditBytes))
            )

        case .sessionOutput:
            guard !hasConsumedOffset, data.count == 24 else { throw DroneProtocolError.malformedMessage }
            return DroneEnvelope(
                kind: .windowUpdate,
                sessionID: DroneSessionID(rawValue: readUUID(data, at: base + 8)),
                body: .windowUpdate(DroneWindowUpdateBody(scope: .sessionOutput, creditBytes: creditBytes))
            )

        case .pipeInput:
            let expectedBytes = hasConsumedOffset ? 32 : 24
            guard data.count == expectedBytes else { throw DroneProtocolError.malformedMessage }
            let sessionID = DroneSessionID(rawValue: readUUID(data, at: base + 8))
            let consumedOffset: UInt64? = hasConsumedOffset ? readBE64(data, at: base + 24) : nil
            return DroneEnvelope(
                kind: .windowUpdate,
                sessionID: sessionID,
                body: .windowUpdate(DroneWindowUpdateBody(
                    scope: .pipeInput,
                    creditBytes: creditBytes,
                    consumedOffset: consumedOffset
                ))
            )

        case .toolOutput:
            guard !hasConsumedOffset, data.count == 24 else { throw DroneProtocolError.malformedMessage }
            return DroneEnvelope(
                kind: .windowUpdate,
                requestID: readUUID(data, at: base + 8),
                body: .windowUpdate(DroneWindowUpdateBody(scope: .toolOutput, creditBytes: creditBytes))
            )
        }
    }

    private static func encodeBinaryV2Heartbeat(
        _ envelope: DroneEnvelope,
        body: DroneHeartbeatBody
    ) -> Data? {
        guard envelope.requestID == nil,
              envelope.sessionID == nil,
              envelope.lease == nil,
              envelope.idempotencyKey == nil
        else { return nil }
        let statusTag: UInt8 = switch body.status {
        case .idle: 0
        case .busy: 1
        case .syncing: 2
        case .draining: 3
        }
        let jobBytes = body.activeJobId.map { Data($0.utf8) }
        guard jobBytes == nil || (jobBytes?.count ?? 0) <= 128 else { return nil }
        let jobLen = UInt8(jobBytes?.count ?? 0)
        var out = Data(capacity: 5 + Int(jobLen))
        out.append(binaryV2FrameMagic)
        out.append(BinaryV2Kind.heartbeat.rawValue)
        out.append(1)
        out.append(statusTag)
        out.append(jobLen)
        if let jobBytes { out.append(jobBytes) }
        return out
    }

    private static func decodeBinaryV2Heartbeat(
        _ data: Data,
        b2: UInt8,
        b3: UInt8
    ) throws -> DroneEnvelope {
        let base = data.startIndex
        if b2 == 0 {
            guard b3 == 0, data.count == 4 else { throw DroneProtocolError.malformedMessage }
            return DroneEnvelope(kind: .heartbeat)
        }
        guard b2 == 1, data.count >= 5 else { throw DroneProtocolError.malformedMessage }
        let status: DroneMachineStatus
        switch b3 {
        case 0: status = .idle
        case 1: status = .busy
        case 2: status = .syncing
        case 3: status = .draining
        default: throw DroneProtocolError.malformedMessage
        }
        let jobLen = Int(data[base + 4])
        guard jobLen <= 128, data.count == 5 + jobLen else {
            throw DroneProtocolError.malformedMessage
        }
        let activeJobId: String?
        if jobLen > 0 {
            guard let decoded = String(data: data[(base + 5) ..< (base + 5 + jobLen)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            activeJobId = decoded
        } else {
            activeJobId = nil
        }
        return DroneEnvelope(
            kind: .heartbeat,
            body: .heartbeat(DroneHeartbeatBody(status: status, activeJobId: activeJobId))
        )
    }

    private static func encodeBinaryV2ToolSyncChunkAck(
        _ envelope: DroneEnvelope,
        body: DroneToolSyncChunkAck
    ) -> Data? {
        guard let requestID = envelope.requestID,
              let lease = envelope.lease,
              let key = envelope.idempotencyKey,
              let chunkIndex = UInt32(exactly: body.chunkIndex),
              let receivedBytes = UInt64(exactly: body.receivedBytes)
        else { return nil }
        let keyBytes = Data(key.utf8)
        guard let keyLength = UInt16(exactly: keyBytes.count) else { return nil }
        var out = Data(capacity: 4 + 16 + leaseBinaryBytes + 2 + keyBytes.count + 16 + 4 + 8)
        out.append(binaryV2FrameMagic)
        out.append(BinaryV2Kind.toolSyncChunkAck.rawValue)
        out.append(0)
        out.append(0)
        appendUUID(requestID, to: &out)
        appendLease(lease, to: &out)
        appendBE16(keyLength, to: &out)
        out.append(keyBytes)
        appendUUID(body.transferId, to: &out)
        appendBE32(chunkIndex, to: &out)
        appendBE64(receivedBytes, to: &out)
        return out
    }

    private static func decodeBinaryV2ToolSyncChunkAck(
        _ data: Data,
        b2: UInt8,
        b3: UInt8
    ) throws -> DroneEnvelope {
        guard b2 == 0, b3 == 0 else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        var cursor = base + 4 + 16 + leaseBinaryBytes
        guard data.endIndex >= cursor + 2 else { throw DroneProtocolError.malformedMessage }
        let requestID = readUUID(data, at: base + 4)
        let lease = readLease(data, at: base + 20)
        let keyLen = Int(readBE16(data, at: cursor))
        cursor += 2
        guard keyLen <= 128, data.endIndex == cursor + keyLen + 28 else {
            throw DroneProtocolError.malformedMessage
        }
        guard let key = String(data: data[cursor ..< (cursor + keyLen)], encoding: .utf8) else {
            throw DroneProtocolError.malformedMessage
        }
        cursor += keyLen
        let transferId = readUUID(data, at: cursor)
        cursor += 16
        let chunkIndex = Int(readBE32(data, at: cursor))
        cursor += 4
        guard let receivedBytes = Int(exactly: readBE64(data, at: cursor)) else {
            throw DroneProtocolError.malformedMessage
        }
        return DroneEnvelope(
            kind: .toolSyncChunkAck,
            requestID: requestID,
            lease: lease,
            idempotencyKey: key,
            body: .toolSyncChunkAck(DroneToolSyncChunkAck(
                transferId: transferId,
                chunkIndex: chunkIndex,
                receivedBytes: receivedBytes
            ))
        )
    }

    private static func encodeBinaryV2BenchmarkAck(
        _ envelope: DroneEnvelope,
        body: DroneBenchmarkProbeAck
    ) -> Data? {
        guard let requestID = envelope.requestID,
              envelope.sessionID == nil,
              envelope.lease == nil,
              envelope.idempotencyKey == nil,
              let chunkIndex = UInt32(exactly: body.chunkIndex),
              let receivedBytes = UInt32(exactly: body.receivedBytes),
              let totalReceivedBytes = UInt64(exactly: body.totalReceivedBytes)
        else { return nil }
        let shaBytes = body.payloadSHA256.map { Data($0.utf8) }
        guard shaBytes == nil || shaBytes?.count == 64 else { return nil }
        var flags: UInt8 = body.complete ? 1 : 0
        if body.serverProcessingMs != nil { flags |= (1 << 1) }
        if shaBytes != nil { flags |= (1 << 2) }
        var out = Data(
            capacity: 52 + (body.serverProcessingMs != nil ? 8 : 0) + (shaBytes?.count ?? 0)
        )
        out.append(binaryV2FrameMagic)
        out.append(BinaryV2Kind.benchmarkAck.rawValue)
        out.append(flags)
        out.append(0)
        appendUUID(requestID, to: &out)
        appendUUID(body.probeId, to: &out)
        appendBE32(chunkIndex, to: &out)
        appendBE32(receivedBytes, to: &out)
        appendBE64(totalReceivedBytes, to: &out)
        if let processingMs = body.serverProcessingMs {
            appendBE64(processingMs.bitPattern, to: &out)
        }
        if let shaBytes { out.append(shaBytes) }
        return out
    }

    private static func decodeBinaryV2BenchmarkAck(
        _ data: Data,
        b2: UInt8,
        b3: UInt8
    ) throws -> DroneEnvelope {
        guard b3 == 0, (b2 & ~UInt8(0x07)) == 0 else {
            throw DroneProtocolError.malformedMessage
        }
        let complete = (b2 & 1) != 0
        let hasProcessingMs = (b2 & (1 << 1)) != 0
        let hasSHA = (b2 & (1 << 2)) != 0
        let expectedBytes = 52 + (hasProcessingMs ? 8 : 0) + (hasSHA ? 64 : 0)
        guard data.count == expectedBytes else { throw DroneProtocolError.malformedMessage }
        let base = data.startIndex
        let requestID = readUUID(data, at: base + 4)
        let probeId = readUUID(data, at: base + 20)
        let chunkIndex = Int(readBE32(data, at: base + 36))
        let receivedBytes = Int(readBE32(data, at: base + 40))
        guard let totalReceivedBytes = Int(exactly: readBE64(data, at: base + 44)) else {
            throw DroneProtocolError.malformedMessage
        }
        var cursor = base + 52
        var serverProcessingMs: Double?
        if hasProcessingMs {
            serverProcessingMs = Double(bitPattern: readBE64(data, at: cursor))
            cursor += 8
        }
        var payloadSHA256: String?
        if hasSHA {
            guard let sha = String(data: data[cursor ..< (cursor + 64)], encoding: .utf8) else {
                throw DroneProtocolError.malformedMessage
            }
            payloadSHA256 = sha
        }
        return DroneEnvelope(
            kind: .benchmarkAck,
            requestID: requestID,
            body: .benchmarkAck(DroneBenchmarkProbeAck(
                probeId: probeId,
                chunkIndex: chunkIndex,
                receivedBytes: receivedBytes,
                totalReceivedBytes: totalReceivedBytes,
                complete: complete,
                serverProcessingMs: serverProcessingMs,
                payloadSHA256: payloadSHA256
            ))
        )
    }
}
