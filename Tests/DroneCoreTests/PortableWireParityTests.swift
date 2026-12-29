#if canImport(Compression)
import Compression
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import DroneCore
import DronePOSIX
import DroneSupport
import DroneWorker
import Foundation
import Testing

@Suite("Portable Wire Parity & Non-Blocking Worker (#562)")
struct PortableWireParityTests {

    private func sampleLease() -> DronePortableToolLease {
        DronePortableToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DronePortableJobID(rawValue: UUID()),
            workspaceID: UUID(),
            expiresAt: 1_780_000_000.25
        )
    }

    // MARK: - binary.v1 (0x01) All 10 Kinds

    @Test("binary.v1 encodes and decodes all 10 message kinds with exact wire layout")
    func binaryV1AllTenKindsParity() throws {
        let reqID = UUID()
        let sid = UUID()
        let lease = sampleLease()
        let key = "idem-key-0123456789abcdef"
        let sha = String(repeating: "a1b2c3d4", count: 8) // 64 hex chars
        let tip = String(repeating: "deadbeef", count: 5) // 40 hex chars
        let transferID = UUID()
        let probeID = UUID()

        // 1. output (uncompressed)
        let outPayload = Data("hello-terminal".utf8)
        let outEnv = DroneWireEnvelope(
            kind: "output",
            sessionID: sid,
            body: [
                "sequence": .integer(42),
                "offset": .integer(1024),
                "data": .string(outPayload.base64EncodedString()),
                "isFinal": .bool(true),
            ]
        )
        let outWire = try DronePortableWireCodec.encodeNegotiated(outEnv, allowBinary: true, allowControl: true, compressTerminal: false)
        #expect(outWire.count == 36 + outPayload.count)
        #expect(outWire[0] == 0x01)
        #expect(outWire[1] == 1) // .output
        #expect(outWire[2] == 1) // isFinal
        #expect(outWire[3] == 0) // uncompressed
        let outDec = try DronePortableWireCodec.decodeNegotiated(outWire, allowBinary: true, allowControl: true, compressTerminal: false)
        #expect(outDec == outEnv)

        // 2a. input (terminal, no offset)
        let termInEnv = DroneWireEnvelope(
            kind: "input",
            requestID: reqID,
            sessionID: sid,
            body: ["data": .string(Data("ls\n".utf8).base64EncodedString())]
        )
        let termInWire = try DronePortableWireCodec.encodeNegotiated(termInEnv, allowBinary: true)
        #expect(termInWire.count == 36 + 3)
        #expect(termInWire[0] == 0x01 && termInWire[1] == 2 && termInWire[2] == 0 && termInWire[3] == 0)
        #expect(try DronePortableWireCodec.decodeNegotiated(termInWire, allowBinary: true) == termInEnv)

        // 2b. input (pipe with offset + isFinal)
        let pipeInEnv = DroneWireEnvelope(
            kind: "input",
            requestID: reqID,
            sessionID: sid,
            body: [
                "data": .string(Data("chunk".utf8).base64EncodedString()),
                "offset": .integer(512),
                "isFinal": .bool(true),
            ]
        )
        let pipeInWire = try DronePortableWireCodec.encodeNegotiated(pipeInEnv, allowBinary: true)
        #expect(pipeInWire.count == 44 + 5)
        #expect(pipeInWire[0] == 0x01 && pipeInWire[1] == 2 && pipeInWire[2] == 1 && pipeInWire[3] == 1)
        #expect(try DronePortableWireCodec.decodeNegotiated(pipeInWire, allowBinary: true) == pipeInEnv)

        // 3. toolOutput
        let toolOutEnv = DroneWireEnvelope(
            kind: "toolOutput",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "sequence": .integer(7),
                "offset": .integer(700),
                "stream": .string("standardError"),
                "data": .string(Data("warn: test".utf8).base64EncodedString()),
                "truncated": .bool(true),
            ]
        )
        let toolOutWire = try DronePortableWireCodec.encodeNegotiated(toolOutEnv, allowBinary: true)
        #expect(toolOutWire[0] == 0x01 && toolOutWire[1] == 3 && toolOutWire[2] == 2 && toolOutWire[3] == 1)
        #expect(toolOutWire.count == 4 + 16 + 88 + 16 + 2 + key.utf8.count + 10)
        #expect(try DronePortableWireCodec.decodeNegotiated(toolOutWire, allowBinary: true) == toolOutEnv)

        // 4. toolReadResult
        let readEnv = DroneWireEnvelope(
            kind: "toolReadResult",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "data": .string(Data("file-contents".utf8).base64EncodedString()),
                "truncated": .bool(false),
            ]
        )
        let readWire = try DronePortableWireCodec.encodeNegotiated(readEnv, allowBinary: true)
        #expect(readWire[0] == 0x01 && readWire[1] == 4 && readWire[2] == 0 && readWire[3] == 0)
        #expect(readWire.count == 4 + 16 + 88 + 2 + key.utf8.count + 13)
        #expect(try DronePortableWireCodec.decodeNegotiated(readWire, allowBinary: true) == readEnv)

        // 5. toolEdit
        let editEnv = DroneWireEnvelope(
            kind: "toolEdit",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "path": .string("Sources/App.swift"),
                "expectedSHA256": .string(sha),
                "oldData": .string(Data("old".utf8).base64EncodedString()),
                "newData": .string(Data("new-value".utf8).base64EncodedString()),
            ]
        )
        let editWire = try DronePortableWireCodec.encodeNegotiated(editEnv, allowBinary: true)
        #expect(editWire[0] == 0x01 && editWire[1] == 5 && editWire[2] == 1 && editWire[3] == 0)
        #expect(try DronePortableWireCodec.decodeNegotiated(editWire, allowBinary: true) == editEnv)

        // 6. toolSync (all optional flags populated)
        let syncEnv = DroneWireEnvelope(
            kind: "toolSync",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "workspace_id": .string("repo-main"),
                "bundle": .string(Data([0xDE, 0xAD, 0xBE, 0xEF]).base64EncodedString()),
                "tip": .string(tip),
                "base_ref": .string("refs/heads/main"),
                "compression": .string("zstd"),
                "transfer_id": .string(transferID.uuidString),
                "chunk_index": .integer(1),
                "total_chunks": .integer(3),
                "total_bytes": .integer(12_345),
                "bundle_sha256": .string(sha),
                "windowed": .bool(true),
                "clean_policy": .string("cleanAll"),
            ]
        )
        let syncWire = try DronePortableWireCodec.encodeNegotiated(syncEnv, allowBinary: true)
        #expect(syncWire[0] == 0x01 && syncWire[1] == 6 && syncWire[2] == 0xBF && syncWire[3] == 0)
        #expect(try DronePortableWireCodec.decodeNegotiated(syncWire, allowBinary: true) == syncEnv)

        // Reject invalid contradictory zstd+lzfse flags (0x41)
        var corruptSync = syncWire
        corruptSync[2] |= 0x41
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableWireCodec.decodeBinaryV1(corruptSync, compressTerminal: false)
        }

        // 7. benchmarkProbe
        let probeEnv = DroneWireEnvelope(
            kind: "benchmarkProbe",
            requestID: reqID,
            body: [
                "probe_id": .string(probeID.uuidString),
                "chunk_index": .integer(2),
                "total_chunks": .integer(8),
                "total_bytes": .integer(4_096),
                "payload": .string(Data(repeating: 0xA5, count: 512).base64EncodedString()),
            ]
        )
        let probeWire = try DronePortableWireCodec.encodeNegotiated(probeEnv, allowBinary: true)
        #expect(probeWire[0] == 0x01 && probeWire[1] == 7 && probeWire.count == 52 + 512)
        #expect(try DronePortableWireCodec.decodeNegotiated(probeWire, allowBinary: true) == probeEnv)

        // 8. transferChunk (with session and without session)
        let xferWithSession = DroneWireEnvelope(
            kind: "transferChunk",
            requestID: reqID,
            sessionID: sid,
            body: [
                "id": .string(transferID.uuidString),
                "offset": .integer(2048),
                "data": .string(Data("payload-bytes".utf8).base64EncodedString()),
            ]
        )
        let xferWire1 = try DronePortableWireCodec.encodeNegotiated(xferWithSession, allowBinary: true)
        #expect(xferWire1[0] == 0x01 && xferWire1[1] == 8 && xferWire1[2] == 0 && xferWire1.count == 60 + 13)
        #expect(try DronePortableWireCodec.decodeNegotiated(xferWire1, allowBinary: true) == xferWithSession)

        let xferNoSession = DroneWireEnvelope(
            kind: "transferChunk",
            requestID: reqID,
            sessionID: nil,
            body: [
                "id": .string(transferID.uuidString),
                "offset": .integer(0),
                "data": .string(Data("root-file".utf8).base64EncodedString()),
            ]
        )
        let xferWire2 = try DronePortableWireCodec.encodeNegotiated(xferNoSession, allowBinary: true)
        #expect(xferWire2[0] == 0x01 && xferWire2[1] == 8 && xferWire2[2] == 2)
        #expect(try DronePortableWireCodec.decodeNegotiated(xferWire2, allowBinary: true) == xferNoSession)

        // 9. execOutput
        let execOutEnv = DroneWireEnvelope(
            kind: "execOutput",
            sessionID: sid,
            body: [
                "sequence": .integer(99),
                "stream": .integer(2),
                "data": .string(Data("stderr-line\n".utf8).base64EncodedString()),
            ]
        )
        let execOutWire = try DronePortableWireCodec.encodeNegotiated(execOutEnv, allowBinary: true)
        #expect(execOutWire[0] == 0x01 && execOutWire[1] == 9 && execOutWire[2] == 2 && execOutWire.count == 28 + 12)
        #expect(try DronePortableWireCodec.decodeNegotiated(execOutWire, allowBinary: true) == execOutEnv)

        // 10. execInput
        let execInEnv = DroneWireEnvelope(
            kind: "execInput",
            requestID: reqID,
            sessionID: sid,
            body: [
                "data": .string(Data("stdin-bytes".utf8).base64EncodedString()),
                "offset": .integer(64),
                "isFinal": .bool(true),
            ]
        )
        let execInWire = try DronePortableWireCodec.encodeNegotiated(execInEnv, allowBinary: true)
        #expect(execInWire[0] == 0x01 && execInWire[1] == 10 && execInWire[2] == 1 && execInWire[3] == 1 && execInWire.count == 44 + 11)
        #expect(try DronePortableWireCodec.decodeNegotiated(execInWire, allowBinary: true) == execInEnv)
    }

    // MARK: - binary.v2 (0x02) All 7 Control Kinds

    @Test("binary.v2 encodes and decodes all 7 compact control kinds with exact byte layout")
    func binaryV2AllSevenControlKindsParity() throws {
        let reqID = UUID()
        let sid = UUID()
        let lease = sampleLease()
        let key = "sync-ack-key-0123456789"
        let sha = String(repeating: "01234567", count: 8)
        let transferID = UUID()
        let probeID = UUID()

        // 1. ack (flags = 3: req + session -> 3 + 32 = 35 bytes)
        let ackEnv = DroneWireEnvelope(kind: "ack", requestID: reqID, sessionID: sid)
        let ackWire = try DronePortableWireCodec.encodeNegotiated(ackEnv, allowBinary: true, allowControl: true)
        #expect(ackWire[0] == 0x02 && ackWire[1] == 1 && ackWire[2] == 3 && ackWire.count == 35)
        #expect(try DronePortableWireCodec.decodeNegotiated(ackWire, allowBinary: true, allowControl: true) == ackEnv)

        // 2. acknowledge (3 + 32 + 16 = 51 bytes)
        let acknoEnv = DroneWireEnvelope(
            kind: "acknowledge",
            requestID: reqID,
            sessionID: sid,
            body: ["afterSequence": .integer(100), "afterOffset": .integer(65_536)]
        )
        let acknoWire = try DronePortableWireCodec.encodeNegotiated(acknoEnv, allowBinary: true, allowControl: true)
        #expect(acknoWire[0] == 0x02 && acknoWire[1] == 2 && acknoWire.count == 51)
        #expect(try DronePortableWireCodec.decodeNegotiated(acknoWire, allowBinary: true, allowControl: true) == acknoEnv)

        // 3. windowUpdate (3 + 16 + 4 = 23 bytes)
        let winEnv = DroneWireEnvelope(kind: "windowUpdate", requestID: sid, body: ["bytes": .integer(524_288)])
        let winWire = try DronePortableWireCodec.encodeNegotiated(winEnv, allowBinary: true, allowControl: true)
        #expect(winWire[0] == 0x02 && winWire[1] == 3 && winWire[2] == 1 && winWire.count == 23)
        #expect(try DronePortableWireCodec.decodeNegotiated(winWire, allowBinary: true, allowControl: true) == winEnv)

        // 4. heartbeat (empty body -> binary.v2 19 bytes; telemetry body -> JSON fallback)
        let hbPing = DroneWireEnvelope(kind: "heartbeat", requestID: reqID)
        let hbWire = try DronePortableWireCodec.encodeNegotiated(hbPing, allowBinary: true, allowControl: true)
        #expect(hbWire[0] == 0x02 && hbWire[1] == 4 && hbWire[2] == 1 && hbWire.count == 19)
        #expect(try DronePortableWireCodec.decodeNegotiated(hbWire, allowBinary: true, allowControl: true) == hbPing)

        let hbRich = DroneWireEnvelope(kind: "heartbeat", body: ["status": .string("idle")])
        let hbRichWire = try DronePortableWireCodec.encodeNegotiated(hbRich, allowBinary: true, allowControl: true)
        #expect(hbRichWire[0] == UInt8(ascii: "{"))
        #expect(try DronePortableWireCodec.decodeNegotiated(hbRichWire, allowBinary: true, allowControl: true) == hbRich)

        // 5. resize (3 + 32 + 4 = 39 bytes; with pixel dims -> JSON fallback)
        let resizeEnv = DroneWireEnvelope(
            kind: "resize",
            requestID: reqID,
            sessionID: sid,
            body: ["columns": .integer(120), "rows": .integer(40)]
        )
        let resizeWire = try DronePortableWireCodec.encodeNegotiated(resizeEnv, allowBinary: true, allowControl: true)
        #expect(resizeWire[0] == 0x02 && resizeWire[1] == 5 && resizeWire.count == 39)
        #expect(try DronePortableWireCodec.decodeNegotiated(resizeWire, allowBinary: true, allowControl: true) == resizeEnv)

        let resizePx = DroneWireEnvelope(
            kind: "resize",
            requestID: reqID,
            sessionID: sid,
            body: ["columns": .integer(120), "rows": .integer(40), "pixelWidth": .integer(1200)]
        )
        let resizePxWire = try DronePortableWireCodec.encodeNegotiated(resizePx, allowBinary: true, allowControl: true)
        #expect(resizePxWire[0] == UInt8(ascii: "{"))

        // 6. toolSyncChunkAck (with requestID + lease + idempotencyKey -> flags = 1|4|8 = 13)
        let syncAckEnv = DroneWireEnvelope(
            kind: "toolSyncChunkAck",
            requestID: reqID,
            lease: lease,
            idempotencyKey: key,
            body: [
                "transfer_id": .string(transferID.uuidString),
                "chunk_index": .integer(4),
                "received_bytes": .integer(524_288),
            ]
        )
        let syncAckWire = try DronePortableWireCodec.encodeNegotiated(syncAckEnv, allowBinary: true, allowControl: true)
        #expect(syncAckWire[0] == 0x02 && syncAckWire[1] == 6 && syncAckWire[2] == 13)
        #expect(try DronePortableWireCodec.decodeNegotiated(syncAckWire, allowBinary: true, allowControl: true) == syncAckEnv)

        // 7. benchmarkAck (with processingMs + sha256)
        let benchAckEnv = DroneWireEnvelope(
            kind: "benchmarkAck",
            requestID: reqID,
            body: [
                "probe_id": .string(probeID.uuidString),
                "chunk_index": .integer(7),
                "received_bytes": .integer(512),
                "total_received_bytes": .integer(4_096),
                "complete": .bool(true),
                "server_processing_ms": .number(1.25),
                "payload_sha256": .string(sha),
            ]
        )
        let benchAckWire = try DronePortableWireCodec.encodeNegotiated(benchAckEnv, allowBinary: true, allowControl: true)
        #expect(benchAckWire[0] == 0x02 && benchAckWire[1] == 7 && benchAckWire[2] == 1)
        #expect(try DronePortableWireCodec.decodeNegotiated(benchAckWire, allowBinary: true, allowControl: true) == benchAckEnv)
    }

    // MARK: - Portable LZ4 (`terminal.compress.v1`) Interop & Bomb Rejection

    @Test("Portable LZ4 compresses 64 KiB terminal output from ~87.5 KB to < 1,000 B (>98% reduction) and interoperates with Apple COMPRESSION_LZ4")
    func terminalCompressionLZ4InteropAndRatio() throws {
        // Build a 65,536-byte realistic terminal output chunk.
        let line = "[build] compiling Sources/DroneWorker/DronePortableChannel.swift (0.04s) OK\n"
        var text = ""
        text.reserveCapacity(65_536 + line.count)
        while text.utf8.count < 65_536 {
            text.append(line)
        }
        let chunk64K = Data(text.utf8.prefix(65_536))
        #expect(chunk64K.count == 65_536)

        // Baseline JSON + Base64 wire size (what Linux worker previously emitted)
        let sid = UUID()
        let jsonEnv = DroneWireEnvelope(
            kind: "output",
            sessionID: sid,
            body: [
                "sequence": .integer(1),
                "offset": .integer(65_536),
                "data": .string(chunk64K.base64EncodedString()),
                "isFinal": .bool(false),
            ]
        )
        let jsonWire = try DronePortableWireCodec.encodeNegotiated(jsonEnv, allowBinary: false)
        #expect(jsonWire.count > 87_000)

        // New binary.v1 + terminal.compress.v1 wire size
        let compressedWire = try DronePortableWireCodec.encodeOutputBinary(
            sessionID: sid,
            sequence: 1,
            offset: 65_536,
            data: chunk64K,
            isFinal: false,
            compressTerminal: true
        )
        #expect(compressedWire[0] == 0x01 && compressedWire[1] == 1 && compressedWire[3] == 1)
        #expect(compressedWire.count < 1_000)
        let reduction = 1.0 - (Double(compressedWire.count) / Double(jsonWire.count))
        #expect(reduction > 0.98)

        let decodedEnv = try DronePortableWireCodec.decodeBinaryV1(compressedWire, compressTerminal: true)
        let decodedData = try #require(decodedEnv.body["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        #expect(decodedData == chunk64K)

        // Verify raw round-trip on diverse payloads (boundaries, RLE, mixed UTF-8)
        let samples: [Data] = [
            Data(repeating: 0x5A, count: 256),
            Data(repeating: 0x33, count: 65_536),
            Data(String(repeating: "✓ deploy 🚀 日本語 test=1234567890\n", count: 500).utf8),
            chunk64K,
        ]
        for sample in samples {
            let encoded = try #require(DronePortableTerminalCompression.encode(sample))
            #expect(encoded.count < sample.count)
            let roundTripped = try DronePortableTerminalCompression.decode(encoded)
            #expect(roundTripped == sample)

            #if canImport(Compression)
            // Direction 1: Pure-Swift LZ4 -> Apple Compression.framework (macOS Pilot decoder!)
            let appleDecoded = try decodeWithAppleCompressionLZ4(encoded)
            #expect(appleDecoded == sample)

            // Direction 2: Apple Compression.framework -> Pure-Swift decoder!
            let appleEncoded = try #require(encodeWithAppleCompressionLZ4(sample))
            let portableDecoded = try DronePortableTerminalCompression.decode(appleEncoded)
            #expect(portableDecoded == sample)
            #endif
        }

        // Verify bv4- (uncompressed block) decoding inside Apple COMPRESSION_LZ4 stream
        var rawBlockFrame = Data()
        let mixedPayload = Data(repeating: 0x42, count: 300)
        var beLen = UInt32(300).bigEndian
        withUnsafeBytes(of: &beLen) { rawBlockFrame.append(contentsOf: $0) }
        // Make an artificial shorter-than-300 mixed stream: 250B bv41 compressed + 50B bv4- literal
        let partA = Data(repeating: 0x41, count: 250)
        let partAComp = DronePortableTerminalCompression.encodeRawLZ4Block(partA)
        let partB = Data((0 ..< 50).map { UInt8($0) })
        rawBlockFrame.append(contentsOf: Array("bv41".utf8))
        var aUncomp = UInt32(250).littleEndian
        var aComp = UInt32(partAComp.count).littleEndian
        withUnsafeBytes(of: &aUncomp) { rawBlockFrame.append(contentsOf: $0) }
        withUnsafeBytes(of: &aComp) { rawBlockFrame.append(contentsOf: $0) }
        rawBlockFrame.append(contentsOf: partAComp)
        rawBlockFrame.append(contentsOf: Array("bv4-".utf8))
        var bUncomp = UInt32(50).littleEndian
        withUnsafeBytes(of: &bUncomp) { rawBlockFrame.append(contentsOf: $0) }
        rawBlockFrame.append(partB)
        rawBlockFrame.append(contentsOf: Array("bv4$".utf8))
        #expect(rawBlockFrame.count < 300)
        let combined = try DronePortableTerminalCompression.decode(rawBlockFrame)
        #expect(combined == partA + partB)
        _ = mixedPayload
    }

    @Test("Portable LZ4 strictly rejects decompression bombs, oversized claims, zero offsets, and trailing garbage")
    func terminalCompressionRejectsDecompressionBombs() throws {
        // 1. Claiming > 64 KiB uncompressed length (e.g. 10 MiB bomb)
        var bombHeader = Data()
        var hugeLen = UInt32(10 * 1_024 * 1_024).bigEndian
        withUnsafeBytes(of: &hugeLen) { bombHeader.append(contentsOf: $0) }
        bombHeader.append(contentsOf: Array("bv41".utf8))
        bombHeader.append(Data(repeating: 0, count: 20))
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decode(bombHeader)
        }

        // 2. Claiming 512 bytes outer length, but raw LZ4 block attempts 100 KiB RLE match expansion
        var rleBombBlock: [UInt8] = [
            0x1F, // 1 literal + match length 15 (+4 = 19 + extra)
            0x41, // literal 'A'
            0x01, 0x00, // offset = 1
        ]
        rleBombBlock.append(contentsOf: [UInt8](repeating: 255, count: 400)) // 102,000+ byte expansion!
        rleBombBlock.append(0x00)
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decodeRawLZ4Block(
                Data(rleBombBlock),
                expectedOutputSize: 512,
                maxOutputBytes: 512
            )
        }

        // 3. Zero offset (corrupt/invalid LZ4)
        let zeroOffsetBlock = Data([0x10, 0x41, 0x00, 0x00, 0x10, 0x42])
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decodeRawLZ4Block(zeroOffsetBlock, expectedOutputSize: 6)
        }

        // 4. Out-of-bounds offset referencing before start of output
        let oobOffsetBlock = Data([0x10, 0x41, 0x05, 0x00, 0x10, 0x42])
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decodeRawLZ4Block(oobOffsetBlock, expectedOutputSize: 6)
        }

        // 5. Trailing garbage after bv4$
        let valid = try #require(DronePortableTerminalCompression.encode(Data(repeating: 0x61, count: 512)))
        var withTrailing = valid
        withTrailing.append(0x00)
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decode(withTrailing)
        }

        // 6. Missing bv4$ end marker
        let truncated = valid.dropLast(4)
        #expect(throws: DronePortableProtocolError.malformedMessage) {
            _ = try DronePortableTerminalCompression.decode(Data(truncated))
        }
    }

    // MARK: - mux.v1 (`0xD3`, 25-byte header, 16 KiB quantum, 4-tier priority)

    @Test("mux.v1 fragments >16 KiB frames with 25B 0xD3 header, prioritizes 4 tiers, and enforces assembler bounds")
    func muxV1PriorityFragmentationAndReassembly() throws {
        var scheduler = DronePortableMuxScheduler()
        var assembler = DronePortableMuxAssembler()

        let bulkStream = UUID()
        let controlStream = UUID()
        let bulkPayload = Data((0 ..< 50_000).map { UInt8($0 & 0xFF) }) // > 3x 16 KiB quantum
        let pingEnv = DroneWireEnvelope(kind: "heartbeat", requestID: controlStream)
        let pingBytes = try DronePortableWireCodec.encodeNegotiated(pingEnv, allowBinary: true, allowControl: true)
        let resizeEnv = DroneWireEnvelope(kind: "resize", requestID: UUID(), sessionID: UUID(), body: ["columns": .integer(80), "rows": .integer(24)])
        let resizeBytes = try DronePortableWireCodec.encodeNegotiated(resizeEnv, allowBinary: true, allowControl: true)

        // Enqueue Tier 3 bulk BEFORE Tier 1 resize and Tier 0 heartbeat
        try scheduler.enqueue(bytes: bulkPayload, stream: bulkStream, tier: 3)
        try scheduler.enqueue(resizeEnv, encodedBytes: resizeBytes)
        try scheduler.enqueue(pingEnv, encodedBytes: pingBytes)

        // Tier 0 MUST come out first, then Tier 1, then Tier 3 fragments!
        let next0 = scheduler.next(fragment: true)
        let p0 = try #require(next0)
        #expect(p0.tier == 0 && p0.isFinal && p0.bytes == pingBytes)

        let next1 = scheduler.next(fragment: true)
        let p1 = try #require(next1)
        #expect(p1.tier == 1 && p1.isFinal && p1.bytes == resizeBytes)

        var fragmentCount = 0
        var reassembled: Data?
        while let piece = scheduler.next(fragment: true) {
            fragmentCount += 1
            #expect(piece.bytes[0] == 0xD3)
            #expect(piece.bytes.count > DronePortableMuxScheduler.metadataBytes)
            #expect(piece.bytes.count <= DronePortableMuxScheduler.metadataBytes + DronePortableMuxScheduler.quantum)
            let result = try assembler.append(piece.bytes)
            if piece.isFinal {
                reassembled = result
            } else {
                #expect(result == nil)
            }
        }
        #expect(fragmentCount == 4) // ceil(50000 / 16384) = 4
        #expect(reassembled == bulkPayload)
        #expect(assembler.reservedBytes == 0)

        // Reject invalid non-zero initial offset
        var badFrag = Data([0xD3])
        DronePortableWireCodec.appendUUID(UUID(), to: &badFrag)
        var totalBE = UInt32(32_768).bigEndian
        var offBE = UInt32(16_384).bigEndian
        withUnsafeBytes(of: &totalBE) { badFrag.append(contentsOf: $0) }
        withUnsafeBytes(of: &offBE) { badFrag.append(contentsOf: $0) }
        badFrag.append(Data(repeating: 0xAA, count: 16))
        #expect(throws: DronePortableProtocolError.resourceLimit) {
            _ = try assembler.append(badFrag)
        }
    }

    // MARK: - flow.v1 (8 MiB conn / 2 MiB stream + coalesced >= 25% / 40 ms)

    @Test("flow.v1 enforces 8 MiB connection / 2 MiB stream limits and coalesces windowUpdate at >= 25% or >= 40 ms")
    func flowV1WindowLimitsAndCoalescing() throws {
        var flow = DronePortableFlowController()
        let streamA = UUID()

        // Reserve full 2 MiB stream window
        let r1 = flow.reserveOutbound(stream: streamA, bytes: 1_048_576)
        let r2 = flow.reserveOutbound(stream: streamA, bytes: 1_048_576)
        let rOverStream = flow.reserveOutbound(stream: streamA, bytes: 1)
        #expect(r1)
        #expect(r2)
        #expect(!rOverStream) // exceeds 2 MiB stream cap

        // Connection limit = 8 MiB across 4 streams, 5th stream rejected
        for _ in 0 ..< 3 {
            let s = UUID()
            let reserved = flow.reserveOutbound(stream: s, bytes: DronePortableCreditWindow.streamLimit)
            #expect(reserved)
        }
        let rOverConn = flow.reserveOutbound(stream: UUID(), bytes: 1)
        #expect(!rOverConn) // exceeds 8 MiB conn cap

        // Inbound coalescing: 256 KiB (< 25% of 2 MiB = 512 KiB) does not flush immediately
        let t0 = ContinuousClock.now
        let streamIn = UUID()
        let acc1 = flow.acceptInbound(stream: streamIn, bytes: 262_144)
        #expect(acc1)
        let early = flow.recordInboundConsumed(stream: streamIn, bytes: 262_144, now: t0)
        #expect(early.isEmpty)

        // Adding another 262,144 B crosses >= 25% (524,288 B) -> emits ONE coalesced windowUpdate!
        let acc2 = flow.acceptInbound(stream: streamIn, bytes: 262_144)
        #expect(acc2)
        let thresholdFlush = flow.recordInboundConsumed(stream: streamIn, bytes: 262_144, now: t0)
        #expect(thresholdFlush.count == 1)
        #expect(thresholdFlush[0].kind == "windowUpdate")
        #expect(thresholdFlush[0].requestID == streamIn)
        #expect(thresholdFlush[0].body["bytes"]?.intValue == 524_288)

        // Time-based coalescing: small 1 KiB release flushes after >= 40 ms
        let acc3 = flow.acceptInbound(stream: streamIn, bytes: 1_024)
        #expect(acc3)
        let earlySmall = flow.recordInboundConsumed(stream: streamIn, bytes: 1_024, now: t0)
        #expect(earlySmall.isEmpty)
        let notYet = flow.flushDueWindowUpdates(now: t0 + .milliseconds(39))
        #expect(notYet.isEmpty)
        let timedFlush = flow.flushDueWindowUpdates(now: t0 + .milliseconds(40))
        #expect(timedFlush.count == 1)
        #expect(timedFlush[0].body["bytes"]?.intValue == 1_024)
    }

    // MARK: - rekey.v1 Interoperability with DroneCore PacketCodec v2 & CryptoCore.rekey

    @Test("rekey.v1 matches DroneCore PacketCodec v2 PhaseHeader and CryptoCore.rekey byte-for-byte")
    func rekeyV1CrossVerifiedAgainstDroneCore() throws {
        let keyI2R = SymmetricKey(size: .bits256)
        let keyR2I = SymmetricKey(size: .bits256)
        let nonceI2R = DronePortablePairingAnnouncement.randomBytes(12)
        let nonceR2I = DronePortablePairingAnnouncement.randomBytes(12)

        let t0 = ContinuousClock.now
        var initiator = try DronePortableRecordCipher(
            sendKey: keyI2R,
            sendBaseNonce: nonceI2R,
            receiveKey: keyR2I,
            receiveBaseNonce: nonceR2I,
            rekeyDirection: .initiatorToResponder,
            rekeyThresholds: .init(packets: 2, bytes: 1 << 30, age: .seconds(120)),
            now: t0
        )
        var responder = try DronePortableRecordCipher(
            sendKey: keyR2I,
            sendBaseNonce: nonceR2I,
            receiveKey: keyI2R,
            receiveBaseNonce: nonceI2R,
            rekeyDirection: .responderToInitiator,
            rekeyThresholds: .init(packets: 1 << 30, bytes: 128, age: .seconds(120)),
            now: t0
        )

        // Epoch 0 packets (counters 0, 1)
        let p0 = try initiator.seal(Data("msg-0".utf8), now: t0)
        let p1 = try initiator.seal(Data("msg-1".utf8), now: t0)
        #expect(initiator.currentSendEpoch == 0)

        // Verify exact DroneCore PacketCodec.PhaseHeader parsing on epoch 0
        let h0 = try PacketCodec.PhaseHeader.parse(p0)
        #expect(h0.phase == 0 && !h0.update && h0.counter == 0)
        let coreOpened0 = try nonceI2R.withUnsafeBytes { raw in
            try PacketCodec.openParsed(p0, counter: h0.counter, key: keyI2R, baseNonce: BaseNonce(raw))
        }
        #expect(coreOpened0 == Data("msg-0".utf8))

        // Counter 2 triggers packet-threshold rotation to epoch 1 (phase 1, update = true)!
        let p2 = try initiator.seal(Data("msg-2-rekey".utf8), now: t0)
        #expect(initiator.currentSendEpoch == 1)
        let h2 = try PacketCodec.PhaseHeader.parse(p2)
        #expect(h2.phase == 1 && h2.update && h2.counter == 2)

        // Cross-verify epoch 1 key & nonce directly against DroneCore's CryptoCore.rekey!
        let (coreKey1, coreNonce1) = nonceI2R.withUnsafeBytes { raw in
            CryptoCore.rekey(key: keyI2R, baseNonce: BaseNonce(raw), epoch: 1, direction: .initiatorToResponder)
        }
        let coreOpened2 = try PacketCodec.openParsed(p2, counter: h2.counter, key: coreKey1, baseNonce: coreNonce1)
        #expect(coreOpened2 == Data("msg-2-rekey".utf8))

        // Tampered update packet MUST NOT corrupt responder epoch state
        var tampered = p2
        tampered[tampered.count - 1] ^= 0xFF
        #expect(throws: DronePortableProtocolError.rejectedRecord) {
            _ = try responder.open(tampered)
        }
        #expect(responder.currentReceiveEpoch == 0)

        // Out-of-order: open p0, then p2 (advances epoch to 1), then delayed p1 from previous epoch 0!
        let opened0 = try responder.open(p0)
        #expect(opened0 == Data("msg-0".utf8))
        let opened2 = try responder.open(p2)
        #expect(opened2 == Data("msg-2-rekey".utf8))
        #expect(responder.currentReceiveEpoch == 1)
        let opened1 = try responder.open(p1)
        #expect(opened1 == Data("msg-1".utf8))

        // Replay of p1 MUST be rejected
        #expect(throws: DronePortableProtocolError.rejectedRecord) {
            _ = try responder.open(p1)
        }

        // Byte-threshold rotation on responder -> initiator
        let r0 = try responder.seal(Data(repeating: 0x11, count: 100), now: t0)
        let r1 = try responder.seal(Data(repeating: 0x22, count: 50), now: t0) // 100 + 50 > 128 triggers rekey!
        #expect(responder.currentSendEpoch == 1)
        let openedR0 = try initiator.open(r0)
        let openedR1 = try initiator.open(r1)
        #expect(openedR0 == Data(repeating: 0x11, count: 100))
        #expect(openedR1 == Data(repeating: 0x22, count: 50))
        #expect(initiator.currentReceiveEpoch == 1)

        // Age-threshold rotation (120 s)
        let p3 = try initiator.seal(Data("msg-3-age".utf8), now: t0 + .seconds(120))
        #expect(initiator.currentSendEpoch == 2)
        let opened3 = try responder.open(p3)
        #expect(opened3 == Data("msg-3-age".utf8))
        #expect(responder.currentReceiveEpoch == 2)
    }

    // MARK: - sessionResume.v1 (60 s Ticket Retention)

    @Test("sessionResume.v1 retains tickets for 60 s on unexpected drop and clears on clean close or revoke")
    func sessionResumeTicketLifecycle() throws {
        var store = DronePortableResumeTickets()
        let owner = DronePortableResumeTickets.Owner(
            controller: UUID(),
            worker: UUID(),
            controllerPin: Data(repeating: 0xAA, count: 32),
            workerPin: Data(repeating: 0xBB, count: 32)
        )
        let t0 = ContinuousClock.now
        let conn1 = UUID()
        let first = try store.issue(for: conn1, owner: owner, presenting: nil, now: t0)
        #expect(first.secret.count == 32 && first.previous == nil)

        // Unexpected disconnect retains ticket for 60 s
        store.end(conn1, lost: true, now: t0)

        // Reconnect at +59 s matches previous generation
        let conn2 = UUID()
        let resumed = try store.issue(for: conn2, owner: owner, presenting: first.secret, now: t0 + .seconds(59))
        #expect(resumed.previous == conn1)
        #expect(resumed.secret != first.secret)

        // Unexpected disconnect then past 60 s expires
        store.end(conn2, lost: true, now: t0 + .seconds(59))
        let conn3 = UUID()
        let expired = try store.issue(for: conn3, owner: owner, presenting: resumed.secret, now: t0 + .seconds(120))
        #expect(expired.previous == nil)

        // Clean close (lost: false) immediately drops ticket
        store.end(conn3, lost: false, now: t0 + .seconds(120))
        let conn4 = UUID()
        let afterClean = try store.issue(for: conn4, owner: owner, presenting: expired.secret, now: t0 + .seconds(121))
        #expect(afterClean.previous == nil)

        // Revoke removes all tickets for controller
        store.revoke(controllerID: owner.controller)
        #expect(store.count == 0)
    }

    // MARK: - Live Non-Blocking Multiplexed poll(2) Worker: Concurrency, Cap=8, Compression, Resume

    @Test("Multiplexed non-blocking poll(2) worker advertises all capabilities, handles 8 concurrent clients, enforces cap=8, compresses 64 KiB output, and resumes sessions")
    func multiplexedWorkerConcurrencyCompressionAndResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": root.appendingPathComponent("drone").path,
            "BLAU_DRONE_WORKSPACE": workspace.path,
            "BLAU_DRONE_PERMISSIONS": "terminal,jobs,files,git",
        ])

        let worker = DronePortableWorker(paths: paths, workspace: workspace, host: "127.0.0.1", port: 0)
        let port = try worker.start()
        defer { worker.stop() }

        // Verify all #562 capabilities are advertised
        let hello = try worker.advertisedHello()
        for required in ["binary.v1", "binary.v2", "mux.v1", "flow.v1", "rekey.v1", "keepalive.v1", "sessionResume.v1", "terminal.compress.v1"] {
            #expect(hello.capabilities.contains(required), "Missing capability \(required)")
        }

        let workerPubKey = try worker.pinStore.loadOrCreatePrivateKey().publicKey
        let workerID = try worker.pinStore.loadOrCreateWorkerID()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerID = UUID()
        try worker.pinStore.pinController(controllerKey.publicKey, for: controllerID)

        let backend = DronePOSIXTCPTransportBackend()

        final class WireMeterConnection: DroneTransportConnection, @unchecked Sendable {
            let inner: any DroneTransportConnection
            private let lock = NSLock()
            private var rxBytes = 0

            init(_ inner: any DroneTransportConnection) {
                self.inner = inner
            }

            func resetRxBytes() {
                lock.withLock { rxBytes = 0 }
            }

            var totalRxBytes: Int {
                lock.withLock { rxBytes }
            }

            func sendRecord(_ payload: Data, timeoutMilliseconds: Int32) throws {
                try inner.sendRecord(payload, timeoutMilliseconds: timeoutMilliseconds)
            }

            func receiveRecord(maxBytes: Int, timeoutMilliseconds: Int32) throws -> Data {
                let record = try inner.receiveRecord(maxBytes: maxBytes, timeoutMilliseconds: timeoutMilliseconds)
                lock.withLock { rxBytes += record.count + 4 }
                return record
            }

            func close() {
                inner.close()
            }
        }

        // Connect 8 concurrent authenticated sessions on the single poll(2) loop!
        var sessions: [DronePortableSecureSession] = []
        var meter0: WireMeterConnection?
        defer { sessions.forEach { $0.close() } }
        for index in 0 ..< DronePortableLimits.maxConnectionsPerWorker {
            let rawConn = try backend.connect(host: "127.0.0.1", port: port, timeoutMilliseconds: 5_000)
            let conn: any DroneTransportConnection
            if index == 0 {
                let m = WireMeterConnection(rawConn)
                meter0 = m
                conn = m
            } else {
                conn = rawConn
            }
            let session = try DronePortableSecureSession.connectAsController(
                connection: conn,
                controllerPrivateKey: controllerKey,
                pinnedWorkerPublicKey: workerPubKey,
                workerID: workerID
            )
            #expect(session.negotiatedCapabilities.usesBinaryFraming)
            #expect(session.negotiatedCapabilities.usesBinaryControl)
            #expect(session.negotiatedCapabilities.compressTerminal)
            #expect(session.negotiatedCapabilities.usesMux)
            #expect(session.negotiatedCapabilities.usesFlowControl)
            #expect(session.negotiatedCapabilities.usesRekey)
            #expect(session.negotiatedCapabilities.supportsKeepalive)
            #expect(session.negotiatedCapabilities.supportsSessionResume)
            #expect(session.peerHello.resumeToken?.count == 32)
            // Consume initial telemetry heartbeat
            let hb = try session.receiveEnvelope(timeoutMilliseconds: 5_000)
            #expect(hb.kind == "heartbeat")
            sessions.append(session)
        }
        #expect(worker.activeConnectionCount == 8)

        // All 8 concurrent connections answer keepalive.v1 echo pings concurrently!
        for session in sessions {
            let pingID = UUID()
            try session.sendEnvelope(DroneWireEnvelope(kind: "heartbeat", requestID: pingID), timeoutMilliseconds: 5_000)
        }
        for session in sessions {
            let echo = try session.receiveEnvelope(timeoutMilliseconds: 5_000)
            #expect(echo.kind == "heartbeat")
            #expect(echo.requestID != nil)
        }

        // 9th concurrent connection MUST be rejected cleanly by maxConnectionsPerWorker = 8!
        let ninthConn = try backend.connect(host: "127.0.0.1", port: port, timeoutMilliseconds: 5_000)
        defer { ninthConn.close() }
        #expect(throws: (any Error).self) {
            _ = try DronePortableSecureSession.connectAsController(
                connection: ninthConn,
                controllerPrivateKey: controllerKey,
                pinnedWorkerPublicKey: workerPubKey,
                workerID: workerID
            )
        }

        // Test live 64 KiB repetitive pipe output compression over real TCP (> 98% wire reduction!)
        let session0 = sessions[0]
        try session0.sendEnvelope(DroneWireEnvelope(
            kind: "create",
            requestID: UUID(),
            idempotencyKey: "comp-pipe-0123456789abcdef",
            body: ["pipe": .string("yes '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde' | head -n 1024")]
        ))
        let created = try session0.receiveEnvelope(timeoutMilliseconds: 5_000)
        #expect(created.kind == "created")
        let pipeID = try #require(created.sessionID)
        meter0?.resetRxBytes()
        var totalOutputBytes = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while totalOutputBytes < 65_536, ContinuousClock.now < deadline {
            let env = try session0.receiveEnvelope(timeoutMilliseconds: 2_000)
            if env.kind == "output", env.sessionID == pipeID {
                if let b64 = env.body["data"]?.stringValue, let data = Data(base64Encoded: b64) {
                    totalOutputBytes += data.count
                }
                if env.body["isFinal"]?.boolValue == true { break }
            }
        }
        #expect(totalOutputBytes == 65_536)
        let wireBytes = try #require(meter0?.totalRxBytes)
        // Baseline uncompressed JSON+Base64 for 64 KiB is ~87,566 B; compressed wire total must be > 98% smaller (< 1,750 B even across multiple OS pipe reads).
        #expect(wireBytes > 0)
        #expect(wireBytes < 1_750, "Expected >98% wire reduction vs 87,566 B baseline, got \(wireBytes) B")

        // Test sessionResume.v1: abruptly drop session 7 (without sessionEnd), reconnect presenting its resumeToken!
        let resumeToken = try #require(sessions[7].peerHello.resumeToken)
        sessions.removeLast().close()

        // Wait briefly for poll loop to observe EOF on session 7
        let waitDeadline = ContinuousClock.now + .seconds(2)
        while worker.activeConnectionCount >= 8, ContinuousClock.now < waitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(worker.activeConnectionCount == 7)

        let resumeConn = try backend.connect(host: "127.0.0.1", port: port, timeoutMilliseconds: 5_000)
        defer { resumeConn.close() }
        let resumeHello = DronePortableHello(
            capabilities: DronePortableHello.workerCapabilities,
            resumeToken: resumeToken
        )
        let resumedSession = try DronePortableSecureSession.connectAsController(
            connection: resumeConn,
            controllerPrivateKey: controllerKey,
            pinnedWorkerPublicKey: workerPubKey,
            workerID: workerID,
            hello: resumeHello
        )
        defer { resumedSession.close() }
        #expect(resumedSession.peerHello.resumeToken?.count == 32)
        #expect(resumedSession.peerHello.resumeToken != resumeToken)
        let resumedPair = try #require(worker.lastResumedGeneration())
        #expect(resumedPair.connectionID != resumedPair.previousConnectionID)
    }

    #if canImport(Compression)
    private func encodeWithAppleCompressionLZ4(_ data: Data) -> Data? {
        guard data.count >= 256, data.count <= 65_536 else { return nil }
        var destination = [UInt8](repeating: 0, count: data.count - 4)
        let length = data.withUnsafeBytes { raw in
            destination.withUnsafeMutableBufferPointer { out in
                compression_encode_buffer(
                    out.baseAddress!,
                    out.count,
                    raw.bindMemory(to: UInt8.self).baseAddress!,
                    raw.count,
                    nil,
                    COMPRESSION_LZ4
                )
            }
        }
        guard length > 0, length + 4 < data.count else { return nil }
        var encoded = Data(capacity: length + 4)
        var be = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &be) { encoded.append(contentsOf: $0) }
        encoded.append(contentsOf: destination.prefix(length))
        return encoded
    }

    private func decodeWithAppleCompressionLZ4(_ data: Data) throws -> Data {
        guard data.count > 4 else { throw DronePortableProtocolError.malformedMessage }
        let length = Int(data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
        var result = Data(count: length + 1)
        let ok = data.withUnsafeBytes { raw in
            result.withUnsafeMutableBytes { dst in
                let input = raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 4)
                let output = dst.bindMemory(to: UInt8.self).baseAddress!
                var stream = compression_stream(dst_ptr: output, dst_size: dst.count, src_ptr: input, src_size: raw.count - 4, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZ4) == COMPRESSION_STATUS_OK else { return false }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = input
                stream.src_size = raw.count - 4
                stream.dst_ptr = output
                stream.dst_size = dst.count
                return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) == COMPRESSION_STATUS_END
                    && stream.src_size == 0
                    && stream.dst_size == 1
            }
        }
        guard ok else { throw DronePortableProtocolError.malformedMessage }
        result.removeLast()
        return result
    }
    #endif
}
