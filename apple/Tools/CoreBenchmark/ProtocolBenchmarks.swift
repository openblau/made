import CoreGraphics
import CryptoKit
import Foundation

enum ProtocolBenchmarks {
    static func run(into recorder: MetricRecorder) throws {
        measureReplayWindow(into: recorder)
        try measureNoiseIKAndDroneHandshake(into: recorder)
        try measurePacketCodec(into: recorder)
        measureReliableMessenger(into: recorder)
        try measureDroneChannelAndTerminalBuffer(into: recorder)
        measureFrameLinkCryptoAndStream(into: recorder)
        try measurePeerSyncCrypto(into: recorder)
        measureCopilotSyncAndGeometry(into: recorder)
        try measureDashboardSnapshotStore(into: recorder)
        try measureDroneJobStore(into: recorder)
        measureBuildWorkflowAndWingman(into: recorder)
    }

    private static func measureReplayWindow(into recorder: MetricRecorder) {
        for windowSize in [UInt64(1_024), UInt64(4_096)] {
            var window = ReplayWindow(size: windowSize)
            var counter: UInt64 = 1
            for _ in 0..<windowSize {
                blackHole(window.accept(counter))
                counter &+= 1
            }
            let stats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
                blackHole(window.accept(counter))
                counter &+= 1
            }
            recorder.record(
                "protocols.replay_window.w\(windowSize)_advancing_us",
                value: stats.p50Us,
                unit: "us",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "ReplayWindow",
                description: "ReplayWindow(size: \(windowSize)) advancing accept() latency (full window)",
                details: stats.details(unitScaleNs: 1_000.0)
            )
        }

        // Out-of-order burst inside window (step +64, backfill 63)
        var oooWindow = ReplayWindow(size: 4_096)
        var base: UInt64 = 1
        for _ in 0..<4_096 {
            blackHole(oooWindow.accept(base))
            base &+= 1
        }
        let oooStats = measureSync(warmup: 2, samples: 15, opsPerSample: 4) {
            let lead = base &+ 63
            blackHole(oooWindow.accept(lead))
            for offset in 0..<63 {
                blackHole(oooWindow.accept(base &+ UInt64(offset)))
            }
            base &+= 64
        }
        recorder.record(
            "protocols.replay_window.w4096_ooo_batch64_us",
            value: oooStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "ReplayWindow",
            description: "ReplayWindow(size: 4096) 64-packet out-of-order batch accept()",
            details: oooStats.details(unitScaleNs: 1_000.0)
        )

        // Mid-window forward jump (+512 per step): exercises bit-by-bit vs word-level clearing
        var jumpWindow = ReplayWindow(size: 4_096)
        var jumpCounter: UInt64 = 1
        for _ in 0..<4_096 {
            blackHole(jumpWindow.accept(jumpCounter))
            jumpCounter &+= 1
        }
        let jump512Stats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
            jumpCounter &+= 512
            blackHole(jumpWindow.accept(jumpCounter))
        }
        recorder.record(
            "protocols.replay_window.w4096_jump_512_us",
            value: jump512Stats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "ReplayWindow",
            description: "ReplayWindow(size: 4096) advancing by +512 counters per accept() (bitmap clearing)",
            details: jump512Stats.details(unitScaleNs: 1_000.0)
        )

        // Full-window forward jump (+5000 per step): exposes full bitmap reset allocation
        var resetWindow = ReplayWindow(size: 4_096)
        var resetCounter: UInt64 = 1
        blackHole(resetWindow.accept(resetCounter))
        let jumpResetStats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
            resetCounter &+= 5_000
            blackHole(resetWindow.accept(resetCounter))
        }
        recorder.record(
            "protocols.replay_window.w4096_jump_full_reset_us",
            value: jumpResetStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "ReplayWindow",
            description: "ReplayWindow(size: 4096) advancing by +5000 counters per accept() (full window reset)",
            details: jumpResetStats.details(unitScaleNs: 1_000.0)
        )

        // Duplicate rejection for already-seen in-window counters (< highest so bitmap lookup runs)
        var dupWindow = ReplayWindow(size: 4_096)
        for counter in UInt64(1)...UInt64(4_096) {
            blackHole(dupWindow.accept(counter))
        }
        let dupHigh: UInt64 = 4_096
        precondition(!dupWindow.accept(dupHigh &- 256), "Expected in-window duplicate counter to be rejected")
        var dupStep: UInt64 = 0
        let dupRejectStats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
            let offset = (dupStep & 2_047) + 1
            dupStep &+= 1
            blackHole(dupWindow.accept(dupHigh &- offset))
        }
        recorder.record(
            "protocols.replay_window.w4096_duplicate_reject_us",
            value: dupRejectStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "ReplayWindow",
            description: "ReplayWindow(size: 4096) rejecting an already-seen in-window counter",
            details: dupRejectStats.details(unitScaleNs: 1_000.0)
        )

        // Too-old rejection for counters below the bottom of the window
        var oldWindow = ReplayWindow(size: 4_096)
        for counter in UInt64(1)...UInt64(8_192) {
            blackHole(oldWindow.accept(counter))
        }
        precondition(!oldWindow.accept(1), "Expected below-window counter to be rejected")
        var oldStep: UInt64 = 0
        let tooOldStats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
            let counter = 1 + (oldStep & 1_023)
            oldStep &+= 1
            blackHole(oldWindow.accept(counter))
        }
        recorder.record(
            "protocols.replay_window.w4096_too_old_reject_us",
            value: tooOldStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "ReplayWindow",
            description: "ReplayWindow(size: 4096) rejecting a counter older than window size",
            details: tooOldStats.details(unitScaleNs: 1_000.0)
        )
    }

    private static func measureNoiseIKAndDroneHandshake(into recorder: MetricRecorder) throws {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()

        let noiseStats = try measureSync(warmup: 3, samples: 25, opsPerSample: 5) {
            let started = try NoiseIK.Initiator.start(
                staticKey: initiatorKey,
                responderStatic: responderKey.publicKey
            )
            let responder = try NoiseIK.Responder.receive(
                staticKey: responderKey,
                message: started.message,
                expectedInitiator: initiatorKey.publicKey
            )
            let response = try responder.respond()
            blackHole(try started.state.receive(response.message))
        }
        recorder.record(
            "protocols.noise_ik.full_handshake_ms",
            value: noiseStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Crypto Handshakes",
            description: "Full Noise_IK_25519_ChaChaPoly_SHA256 initiator+responder handshake",
            details: noiseStats.details(unitScaleNs: 1_000_000.0)
        )

        let started = try DroneHandshake.start(
            localKey: initiatorKey,
            pinnedWorkerKey: responderKey.publicKey
        )
        for keyCount in [1, 8, 32] {
            var pinned = (0..<(keyCount - 1)).map { _ in
                Curve25519.KeyAgreement.PrivateKey().publicKey
            }
            pinned.append(initiatorKey.publicKey) // worst-case last match
            let acceptStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
                blackHole(try DroneHandshake.accept(
                    localKey: responderKey,
                    pinnedControllerKeys: pinned,
                    message: started.message
                ))
            }
            recorder.record(
                "protocols.drone_handshake.accept_\(keyCount)_keys_ms",
                value: acceptStats.p50Ms,
                unit: "ms",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "Crypto Handshakes",
                description: "DroneHandshake.accept worst-case scan across \(keyCount) pinned controller key(s)",
                details: acceptStats.details(unitScaleNs: 1_000_000.0)
            )
        }
    }

    private static func measurePacketCodec(into recorder: MetricRecorder) throws {
        let key = SymmetricKey(size: .bits256)
        let baseNonce = deterministicBytes(count: 12).withUnsafeBytes { BaseNonce($0) }
        var counter: UInt64 = 1

        for (label, size, ops) in [("64b", 64, 500), ("4kb", 4_096, 200), ("64kb", 65_536, 50)] {
            let plain = deterministicBytes(count: size)
            let sealedSample = try PacketCodec.seal(
                type: .bestEffortBlob,
                counter: 1,
                plaintext: plain,
                key: key,
                baseNonce: baseNonce
            )
            let sealStats = try measureSync(warmup: 2, samples: 15, opsPerSample: ops) {
                blackHole(try PacketCodec.seal(
                    type: .bestEffortBlob,
                    counter: counter,
                    plaintext: plain,
                    key: key,
                    baseNonce: baseNonce
                ))
                counter &+= 1
            }
            let openStats = try measureSync(warmup: 2, samples: 15, opsPerSample: ops) {
                blackHole(try PacketCodec.open(sealedSample, key: key, baseNonce: baseNonce))
            }
            recorder.record(
                "protocols.packet_codec.seal_\(label)_us",
                value: sealStats.p50Us,
                unit: "us",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "PacketCodec AEAD",
                description: "PacketCodec.seal \(label) ChaChaPoly AEAD latency",
                details: sealStats.details(
                    unitScaleNs: 1_000.0,
                    extra: ["throughput_mb_s": .double(roundMetric(sealStats.throughputMBPerSec(bytesPerOp: size)))]
                )
            )
            recorder.record(
                "protocols.packet_codec.open_\(label)_us",
                value: openStats.p50Us,
                unit: "us",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "PacketCodec AEAD",
                description: "PacketCodec.open \(label) ChaChaPoly AEAD latency",
                details: openStats.details(
                    unitScaleNs: 1_000.0,
                    extra: ["throughput_mb_s": .double(roundMetric(openStats.throughputMBPerSec(bytesPerOp: size)))]
                )
            )
        }
    }

    private static func measureReliableMessenger(into recorder: MetricRecorder) {
        let payload = deterministicBytes(count: 128)
        var messenger = ReliableMessenger()
        var ids: [UInt64] = []
        ids.reserveCapacity(64)

        // Verify steady-state cycle once before measuring.
        for _ in 0..<64 {
            guard let msg = messenger.enqueue(payload, now: 100.0) else {
                preconditionFailure("Expected ReliableMessenger.enqueue to admit message")
            }
            ids.append(msg.id)
        }
        let due = messenger.due(now: 100.0)
        precondition(due.toSend.count == 64, "Expected all 64 queued messages to be due")
        for id in ids {
            precondition(messenger.acknowledge(id), "Expected ReliableMessenger.acknowledge to clear message")
        }
        precondition(messenger.outstandingCount == 0)

        let stats = measureSync(warmup: 2, samples: 15, opsPerSample: 50) {
            ids.removeAll(keepingCapacity: true)
            for _ in 0..<64 {
                if let msg = messenger.enqueue(payload, now: 100.0) {
                    ids.append(msg.id)
                }
            }
            blackHole(messenger.due(now: 100.0))
            for id in ids {
                blackHole(messenger.acknowledge(id))
            }
        }
        recorder.record(
            "protocols.secure_channel.reliable_messenger_64_inflight_us",
            value: stats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "SecureChannel Reliability",
            description: "ReliableMessenger enqueue 64 + due(now:) + acknowledge 64 cycle",
            details: stats.details(unitScaleNs: 1_000.0, extra: ["in_flight_messages": .int(64)])
        )
    }

    private static func measureDroneChannelAndTerminalBuffer(into recorder: MetricRecorder) throws {
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message
        )
        var (controllerChannel, _) = try started.pending.receive(accepted.response)
        var workerChannel = accepted.channel

        // 64 KiB PTY output: DroneProtocolCodec + DroneSecureChannel seal + open
        let ptyPayload = deterministicBytes(count: 65_536)
        let ptyEnvelope = DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(),
            body: .output(DroneOutputBody(
                sequence: 1,
                offset: 0,
                data: ptyPayload,
                isFinal: false
            ))
        )
        let samplePtyWire = try workerChannel.seal(ptyEnvelope)
        let decodedPty = try controllerChannel.open(samplePtyWire)
        precondition(decodedPty == ptyEnvelope, "Drone PTY envelope round-trip mismatch")

        let ptyStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            let packet = try workerChannel.seal(ptyEnvelope)
            blackHole(try controllerChannel.open(packet))
        }
        recorder.record(
            "protocols.drone_channel.seal_open_pty_64kb_us",
            value: ptyStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Channel",
            description: "DroneProtocolCodec + DroneSecureChannel seal+open round-trip on 64 KiB PTY output",
            details: ptyStats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "payload_bytes": .int(ptyPayload.count),
                    "wire_bytes": .int(samplePtyWire.count),
                    "throughput_mb_s": .double(roundMetric(ptyStats.throughputMBPerSec(bytesPerOp: ptyPayload.count))),
                ]
            )
        )

        // 512 KiB toolReadResult: DroneProtocolCodec + DroneSecureChannel seal + open
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: UUID(),
            expiresAt: PacketFixtures.fixedDate + 3_600
        )
        let readPayload = deterministicBytes(count: 512 * 1_024)
        let readEnvelope = DroneEnvelope(
            kind: .toolReadResult,
            requestID: UUID(),
            lease: lease,
            idempotencyKey: "bench-read-result-0001",
            body: .toolReadResult(DroneToolReadResult(
                data: readPayload,
                truncated: false
            ))
        )
        let sampleReadWire = try workerChannel.seal(readEnvelope)
        let decodedRead = try controllerChannel.open(sampleReadWire)
        precondition(decodedRead == readEnvelope, "Drone toolReadResult round-trip mismatch")

        let readStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            let packet = try workerChannel.seal(readEnvelope)
            blackHole(try controllerChannel.open(packet))
        }
        recorder.record(
            "protocols.drone_channel.seal_open_tool_read_512kb_ms",
            value: readStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Channel",
            description: "DroneProtocolCodec + DroneSecureChannel seal+open round-trip on 512 KiB toolReadResult",
            details: readStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "payload_bytes": .int(readPayload.count),
                    "wire_bytes": .int(sampleReadWire.count),
                    "throughput_mb_s": .double(roundMetric(readStats.throughputMBPerSec(bytesPerOp: readPayload.count))),
                ]
            )
        )

        // DroneTerminalOutputBuffer: 4,096 x 4 KiB chunks (= 16 MiB) hitting 8 MiB scrollback eviction
        let chunk4K = deterministicBytes(count: 4_096)
        let bufferStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            var buffer = DroneTerminalOutputBuffer()
            for _ in 0..<4_096 {
                try buffer.append(data: chunk4K)
            }
            blackHole(buffer.endCursor)
            blackHole(buffer.byteCount)
        }
        recorder.record(
            "protocols.drone_terminal_buffer.ingest_4096_chunks_ms",
            value: bufferStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Terminal Buffer",
            description: "DroneTerminalOutputBuffer ingesting 4,096 x 4 KiB chunks across 8 MiB scrollback eviction",
            details: bufferStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "chunks": .int(4_096),
                    "total_ingested_bytes": .int(4_096 * 4_096),
                    "throughput_mb_s": .double(roundMetric(bufferStats.throughputMBPerSec(bytesPerOp: 4_096 * 4_096))),
                ]
            )
        )
    }

    private static func measureFrameLinkCryptoAndStream(into recorder: MetricRecorder) {
        let keyA = Curve25519.KeyAgreement.PrivateKey()
        let keyB = Curve25519.KeyAgreement.PrivateKey()
        let pubA = keyA.publicKey.rawRepresentation.base64EncodedString()
        let pubB = keyB.publicKey.rawRepresentation.base64EncodedString()

        let hsStats = measureSync(warmup: 3, samples: 25, opsPerSample: 5) {
            var sessionA = FrameLinkSecureSession(localKey: keyA, trustedPeerPublicKey: pubB)
            var sessionB = FrameLinkSecureSession(localKey: keyB, trustedPeerPublicKey: pubA)
            let helloA = sessionA.begin()!
            let helloB = sessionB.begin()!
            if case .send(let proofB) = sessionB.receive(helloA),
               case .send(let proofA) = sessionA.receive(helloB) {
                blackHole(sessionA.receive(proofB))
                blackHole(sessionB.receive(proofA))
            }
        }
        recorder.record(
            "protocols.framelink.handshake_ms",
            value: hsStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "FrameLink Transport",
            description: "FrameLinkSecureSession hello+proof mutual auth handshake",
            details: hsStats.details(unitScaleNs: 1_000_000.0)
        )

        var sender = FrameLinkSecureSession(localKey: keyA, trustedPeerPublicKey: pubB)
        var receiver = FrameLinkSecureSession(localKey: keyB, trustedPeerPublicKey: pubA)
        let helloA = sender.begin()!
        let helloB = receiver.begin()!
        if case .send(let proofB) = receiver.receive(helloA),
           case .send(let proofA) = sender.receive(helloB) {
            blackHole(sender.receive(proofB))
            blackHole(receiver.receive(proofA))
        }

        for (label, size, ops) in [("16kb", 16_384, 50), ("100kb", 102_400, 20), ("500kb", 512_000, 5)] {
            let sample = FrameProtocol.encode(.sample(.init(
                frameID: 1,
                isKeyFrame: size >= 102_400,
                data: deterministicBytes(count: size)
            )))
            let roundTripStats = measureSync(warmup: 2, samples: 15, opsPerSample: ops) {
                let sealed = sender.seal(sample)!
                blackHole(receiver.receive(sealed))
            }
            recorder.record(
                "protocols.framelink.seal_open_\(label)_us",
                value: roundTripStats.p50Us,
                unit: "us",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "FrameLink Transport",
                description: "FrameLinkSecureSession seal+receive round-trip on \(label) HEVC frame",
                details: roundTripStats.details(
                    unitScaleNs: 1_000.0,
                    extra: ["throughput_mb_s": .double(roundMetric(roundTripStats.throughputMBPerSec(bytesPerOp: size)))]
                )
            )
        }

        // End-to-end 100 KiB FrameLink pipeline: encode -> seal -> frame -> StreamDecoder -> receive -> decode
        let pipelinePacket = FrameProtocol.Packet.sample(.init(
            frameID: 42,
            isKeyFrame: true,
            data: deterministicBytes(count: 102_400)
        ))
        var pipelineDecoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
        do {
            let encoded = FrameProtocol.encode(pipelinePacket)
            let sealed = sender.seal(encoded)!
            let wire = FrameLink.frame(sealed)
            guard case .success(let records) = pipelineDecoder.append(wire),
                  records.count == 1,
                  case .plaintext(let opened) = receiver.receive(records[0]),
                  let decoded = FrameProtocol.decode(opened),
                  decoded == pipelinePacket else {
                preconditionFailure("FrameLink full pipeline verification failed")
            }
        }
        let fullPipelineStats = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            let encoded = FrameProtocol.encode(pipelinePacket)
            let sealed = sender.seal(encoded)!
            let wire = FrameLink.frame(sealed)
            if case .success(let records) = pipelineDecoder.append(wire) {
                for record in records {
                    if case .plaintext(let opened) = receiver.receive(record) {
                        blackHole(FrameProtocol.decode(opened))
                    }
                }
            }
        }
        recorder.record(
            "protocols.framelink.full_pipeline_100kb_us",
            value: fullPipelineStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "FrameLink Transport",
            description: "End-to-end FrameProtocol.encode -> seal -> frame -> StreamDecoder -> receive -> decode (100 KiB)",
            details: fullPipelineStats.details(
                unitScaleNs: 1_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(fullPipelineStats.throughputMBPerSec(bytesPerOp: 102_400)))]
            )
        )

        // StreamDecoder fragmented 100 KB frame in 4 KiB TCP reads
        let frame100k = FrameLink.frame(deterministicBytes(count: 102_400))
        let chunks = stride(from: 0, to: frame100k.count, by: 4_096).map {
            frame100k.subdata(in: $0..<min($0 + 4_096, frame100k.count))
        }
        let streamStats = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            var decoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
            for chunk in chunks {
                blackHole(decoder.append(chunk))
            }
        }
        recorder.record(
            "protocols.framelink.stream_decoder_100kb_4k_chunks_us",
            value: streamStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "FrameLink Transport",
            description: "FrameLink.StreamDecoder reassembling 100 KiB record from 4 KiB TCP chunks",
            details: streamStats.details(
                unitScaleNs: 1_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(streamStats.throughputMBPerSec(bytesPerOp: frame100k.count)))]
            )
        )

        // StreamDecoder 64 x 256 B burst in a single buffer: exposes O(K*N) removeSubrange shifting
        let smallFrame = FrameLink.frame(deterministicBytes(count: 256))
        var burst64 = Data()
        burst64.reserveCapacity(smallFrame.count * 64)
        for _ in 0..<64 {
            burst64.append(smallFrame)
        }
        var burstDecoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
        if case .success(let verifiedBurst) = burstDecoder.append(burst64) {
            precondition(verifiedBurst.count == 64, "Expected 64 decoded burst frames")
        } else {
            preconditionFailure("Expected StreamDecoder burst decode to succeed")
        }
        let burstStats = measureSync(warmup: 2, samples: 15, opsPerSample: 50) {
            blackHole(burstDecoder.append(burst64))
        }
        recorder.record(
            "protocols.framelink.stream_decoder_64x256b_burst_us",
            value: burstStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "FrameLink Transport",
            description: "FrameLink.StreamDecoder parsing 64 coalesced 256 B frames from one buffer",
            details: burstStats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "frame_count": .int(64),
                    "burst_bytes": .int(burst64.count),
                    "throughput_mb_s": .double(roundMetric(burstStats.throughputMBPerSec(bytesPerOp: burst64.count))),
                ]
            )
        )

        // FrameSendQueue congested 10k enqueue/dequeue/eviction workload
        let deltaPayload = deterministicBytes(count: 16_384)
        let keyPayload = deterministicBytes(count: 102_400)
        let controlPayload = deterministicBytes(count: 64)
        var verifiedDrops = 0
        let sendQueueStats = measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            var queue = FrameSendQueue()
            var dequeuedBytes = 0
            for step in 0..<10_000 {
                let now = Double(step) * 0.016
                if step.isMultiple(of: 60) {
                    blackHole(queue.enqueue(keyPayload, kind: .keyFrame, now: now))
                } else if step.isMultiple(of: 7) {
                    blackHole(queue.enqueue(controlPayload, kind: .control, now: now))
                } else {
                    blackHole(queue.enqueue(deltaPayload, kind: .deltaFrame, now: now))
                }
                if step.isMultiple(of: 3), let item = queue.dequeue() {
                    dequeuedBytes &+= item.payload.count
                }
            }
            verifiedDrops = queue.droppedFrames
            blackHole(dequeuedBytes)
            blackHole(queue.droppedFrames)
            blackHole(queue.queuedBytes)
        }
        precondition(verifiedDrops > 0, "Expected congested FrameSendQueue workload to drop stale frames")
        recorder.record(
            "protocols.framelink.send_queue_10k_congested_us",
            value: sendQueueStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "FrameLink Transport",
            description: "FrameSendQueue 10,000 congested enqueue/dequeue/stale-delta eviction steps",
            details: sendQueueStats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "operations": .int(10_000),
                    "dropped_frames": .int(verifiedDrops),
                ]
            )
        )
    }

    private static func measurePeerSyncCrypto(into recorder: MetricRecorder) throws {
        let keyA = Curve25519.KeyAgreement.PrivateKey()
        let keyB = Curve25519.KeyAgreement.PrivateKey()
        var sender = PeerSyncAuthenticator(
            localKey: keyA,
            peerPublicKeyBase64: keyB.publicKey.rawRepresentation.base64EncodedString()
        )
        var receiver = PeerSyncAuthenticator(
            localKey: keyB,
            peerPublicKeyBase64: keyA.publicKey.rawRepresentation.base64EncodedString()
        )
        let helloA = sender.beginSession()!
        let helloB = receiver.beginSession()!
        if case .helloResponse(let readyB) = receiver.open(helloA),
           case .helloResponse(let readyA) = sender.open(helloB) {
            blackHole(sender.open(readyB))
            blackHole(receiver.open(readyA))
        }

        let moveMessage = SyncMessage.mouseMove(MouseMove(dx: 4, dy: -2))
        let moveJSON = try JSONEncoder().encode(moveMessage)
        let moveStats = measureSync(warmup: 2, samples: 15, opsPerSample: 100) {
            let wire = sender.sealMessage(moveJSON)!
            blackHole(receiver.open(wire))
        }
        recorder.record(
            "protocols.peersync.mouse_move_roundtrip_us",
            value: moveStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "PeerSync Auth",
            description: "PeerSyncAuthenticator seal+open round-trip for MouseMove (125 Hz hot path)",
            details: moveStats.details(unitScaleNs: 1_000.0)
        )

        let syncEncoder = JSONEncoder()
        let syncDecoder = JSONDecoder()
        let fullMouseStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 50) {
            let encoded = try syncEncoder.encode(moveMessage)
            let wire = sender.sealMessage(encoded)!
            if case .message(let payload) = receiver.open(wire) {
                blackHole(try syncDecoder.decode(SyncMessage.self, from: payload))
            }
        }
        recorder.record(
            "protocols.peersync.full_sync_message_mouse_us",
            value: fullMouseStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "PeerSync Auth",
            description: "Full SyncMessage.mouseMove JSON encode + PeerSyncAuthenticator seal+open + JSON decode",
            details: fullMouseStats.details(
                unitScaleNs: 1_000.0,
                extra: ["payload_bytes": .int(moveJSON.count)]
            )
        )

        let wsJSON = try JSONEncoder().encode(
            SyncMessage.workspaceState(PacketFixtures.sampleWorkspaceState(workspaceCount: 16, includeDashboards: true))
        )
        let wsStats = measureSync(warmup: 2, samples: 15, opsPerSample: 10) {
            let wire = sender.sealMessage(wsJSON)!
            blackHole(receiver.open(wire))
        }
        recorder.record(
            "protocols.peersync.workspace_state_roundtrip_ms",
            value: wsStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "PeerSync Auth",
            description: "PeerSyncAuthenticator seal+open round-trip for WorkspaceState + 3 dashboards",
            details: wsStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "payload_bytes": .int(wsJSON.count),
                    "throughput_mb_s": .double(roundMetric(wsStats.throughputMBPerSec(bytesPerOp: wsJSON.count))),
                ]
            )
        )
    }

    private static func measureCopilotSyncAndGeometry(into recorder: MetricRecorder) {
        let typicalState = PacketFixtures.sampleCopilotState(workspaceCount: 7, panesPerWorkspace: 3, jobCount: 8)
        let typicalData = CopilotSync.encode(typicalState)!
        let heavyState = PacketFixtures.sampleCopilotState(workspaceCount: 128, panesPerWorkspace: 4, jobCount: 64)
        let heavyData = CopilotSync.encode(heavyState)!
        let maxInspector = PacketFixtures.sampleCopilotInspector(rowsPerList: CopilotSync.maxInspectorRows)
        let maxInspectorData = CopilotSync.encode(maxInspector)!
        precondition(CopilotSync.decodeInspector(maxInspectorData) == maxInspector)

        let typEnc = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            blackHole(CopilotSync.encode(typicalState))
        }
        let typDec = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            blackHole(CopilotSync.decodeState(typicalData))
        }
        let heavyEnc = measureSync(warmup: 2, samples: 11, opsPerSample: 2) {
            blackHole(CopilotSync.encode(heavyState))
        }
        let heavyDec = measureSync(warmup: 2, samples: 11, opsPerSample: 2) {
            blackHole(CopilotSync.decodeState(heavyData))
        }
        let inspEnc = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            blackHole(CopilotSync.encode(maxInspector))
        }
        let inspDec = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            blackHole(CopilotSync.decodeInspector(maxInspectorData))
        }

        recorder.record(
            "protocols.copilotsync.encode_typical_us",
            value: typEnc.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.encode(State) for 7 workspaces / 21 panes (runs at 1 Hz)",
            details: typEnc.details(unitScaleNs: 1_000.0, extra: ["encoded_bytes": .int(typicalData.count)])
        )
        recorder.record(
            "protocols.copilotsync.decode_typical_us",
            value: typDec.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.decodeState for 7 workspaces (includes .bounded copy + ==)",
            details: typDec.details(unitScaleNs: 1_000.0, extra: ["encoded_bytes": .int(typicalData.count)])
        )
        recorder.record(
            "protocols.copilotsync.encode_heavy_ms",
            value: heavyEnc.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.encode(State) for 128 workspaces / 512 panes",
            details: heavyEnc.details(unitScaleNs: 1_000_000.0, extra: ["encoded_bytes": .int(heavyData.count)])
        )
        recorder.record(
            "protocols.copilotsync.decode_heavy_ms",
            value: heavyDec.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.decodeState for 128 workspaces / 512 panes",
            details: heavyDec.details(unitScaleNs: 1_000_000.0, extra: ["encoded_bytes": .int(heavyData.count)])
        )
        recorder.record(
            "protocols.copilotsync.inspector_encode_max_us",
            value: inspEnc.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.encode(Inspector) at cap (100 actions + 100 tasks + 100 PRs)",
            details: inspEnc.details(unitScaleNs: 1_000.0, extra: ["encoded_bytes": .int(maxInspectorData.count)])
        )
        recorder.record(
            "protocols.copilotsync.inspector_decode_max_us",
            value: inspDec.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "CopilotSync Codec",
            description: "CopilotSync.decodeInspector at cap (includes .bounded copy + ==)",
            details: inspDec.details(unitScaleNs: 1_000.0, extra: ["encoded_bytes": .int(maxInspectorData.count)])
        )

        let bounds = CGRect(x: 0, y: 0, width: 1_366, height: 1_024)
        let content = CGSize(width: 2_880, height: 1_800)
        let rect = CopilotGeometry.aspectFitRect(contentSize: content, in: bounds)
        let geoStats = measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            var acc = 0.0
            for index in 0..<10_000 {
                let pt = CGPoint(x: rect.minX + Double(index % 1_000), y: rect.minY + Double(index % 600))
                if let norm = CopilotGeometry.normalizedPoint(pt, in: rect) {
                    let back = CopilotGeometry.point(fromNormalized: norm, in: rect)
                    acc += back.x + back.y
                }
            }
            blackHole(acc)
        }
        recorder.record(
            "protocols.copilot_geometry.10k_transforms_us",
            value: geoStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Copilot Geometry",
            description: "CopilotGeometry 10,000 normalized<->view coordinate round-trips",
            details: geoStats.details(unitScaleNs: 1_000.0)
        )
    }

    private static func measureDashboardSnapshotStore(into recorder: MetricRecorder) throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-dashboard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let writeDir = rootDir.appendingPathComponent("write", isDirectory: true)
        let noopDir = rootDir.appendingPathComponent("noop", isDirectory: true)
        let warmDir = rootDir.appendingPathComponent("warm", isDirectory: true)

        let writeStore = DashboardSnapshotStore(directory: writeDir)
        let noopStore = DashboardSnapshotStore(directory: noopDir)
        let warmStore = DashboardSnapshotStore(directory: warmDir)

        let actions = PacketFixtures.sampleActionsSnapshot(runCount: 60)
        let usage = PacketFixtures.sampleUsageSnapshot()
        let runners = PacketFixtures.sampleRunnersSnapshot(count: 100)

        let actionsAlt = ActionsDashboardSnapshot(updatedAt: PacketFixtures.fixedDate + 1, runs: actions.runs)
        let usageAlt = UsageDashboardSnapshot(
            updatedAt: PacketFixtures.fixedDate + 1,
            estimatedCost: usage.estimatedCost,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            totalTokens: usage.totalTokens,
            hasUnpricedModels: usage.hasUnpricedModels,
            providers: usage.providers
        )
        let runnersAlt = RunnersDashboardSnapshot(
            enterpriseID: runners.enterpriseID,
            enterpriseName: runners.enterpriseName,
            totalCount: runners.totalCount,
            idleCount: runners.idleCount,
            busyCount: runners.busyCount,
            offlineCount: runners.offlineCount,
            runners: runners.runners,
            updatedAt: PacketFixtures.fixedDate + 1
        )

        for store in [writeStore, noopStore, warmStore] {
            try store.write(actions, for: .actions)
            try store.write(usage, for: .usage)
            try store.write(runners, for: .runners)
        }

        let familyFiles: [(DashboardFamily, Data)] = try [DashboardFamily.actions, .usage, .runners].map { family in
            let url = warmDir.appendingPathComponent("dashboard-\(family.rawValue).json")
            return (family, try Data(contentsOf: url))
        }
        let totalBytes = familyFiles.reduce(0) { $0 + $1.1.count }

        // Separate directories per cold read so even a URL-keyed in-process cache sees genuine cold misses.
        let coldStoreCount = 32
        var coldStores: [DashboardSnapshotStore] = []
        coldStores.reserveCapacity(coldStoreCount)
        for index in 0..<coldStoreCount {
            let coldDir = rootDir.appendingPathComponent("cold-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
            for (family, data) in familyFiles {
                try data.write(to: coldDir.appendingPathComponent("dashboard-\(family.rawValue).json"))
            }
            coldStores.append(DashboardSnapshotStore(directory: coldDir))
        }

        // Changed writes: alternates updatedAt each iteration so write-skipping never masks true write cost.
        var useAlt = false
        let writeStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            useAlt.toggle()
            try writeStore.write(useAlt ? actionsAlt : actions, for: .actions)
            try writeStore.write(useAlt ? usageAlt : usage, for: .usage)
            try writeStore.write(useAlt ? runnersAlt : runners, for: .runners)
        }

        // Identical writes: measures write-skipping on unchanged snapshots.
        let noopWriteStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            try noopStore.write(actions, for: .actions)
            try noopStore.write(usage, for: .usage)
            try noopStore.write(runners, for: .runners)
        }

        // Cold reads: distinct uncached store/directory on each sample.
        var coldIndex = 0
        let coldReadStats = measureSync(warmup: 2, samples: 25, opsPerSample: 1, minSampleDurationNs: 0) {
            let store = coldStores[coldIndex % coldStores.count]
            coldIndex += 1
            blackHole(store.read(ActionsDashboardSnapshot.self, for: .actions))
            blackHole(store.read(UsageDashboardSnapshot.self, for: .usage))
            blackHole(store.read(RunnersDashboardSnapshot.self, for: .runners))
        }

        // Warm reads: repeated reads of unchanged files on disk (measures read caching hit).
        blackHole(warmStore.read(ActionsDashboardSnapshot.self, for: .actions))
        blackHole(warmStore.read(UsageDashboardSnapshot.self, for: .usage))
        blackHole(warmStore.read(RunnersDashboardSnapshot.self, for: .runners))
        let warmReadStats = measureSync(warmup: 2, samples: 25, opsPerSample: 1) {
            blackHole(warmStore.read(ActionsDashboardSnapshot.self, for: .actions))
            blackHole(warmStore.read(UsageDashboardSnapshot.self, for: .usage))
            blackHole(warmStore.read(RunnersDashboardSnapshot.self, for: .runners))
        }

        recorder.record(
            "protocols.dashboard_store.write_all3_ms",
            value: writeStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Snapshot Persistence",
            description: "DashboardSnapshotStore atomic write of all 3 families (max-size fixtures)",
            details: writeStats.details(unitScaleNs: 1_000_000.0, extra: ["total_bytes": .int(totalBytes)])
        )
        recorder.record(
            "protocols.dashboard_store.noop_write_all3_ms",
            value: noopWriteStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Snapshot Persistence",
            description: "DashboardSnapshotStore repeated write of identical snapshots across all 3 families",
            details: noopWriteStats.details(unitScaleNs: 1_000_000.0, extra: ["total_bytes": .int(totalBytes)])
        )
        recorder.record(
            "protocols.dashboard_store.cold_read_all3_ms",
            value: coldReadStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Snapshot Persistence",
            description: "DashboardSnapshotStore synchronous read+decode of all 3 families (Walkie/Copilot launch hot path)",
            details: coldReadStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "total_bytes": .int(totalBytes),
                    "throughput_mb_s": .double(roundMetric(coldReadStats.throughputMBPerSec(bytesPerOp: totalBytes))),
                ]
            )
        )
        recorder.record(
            "protocols.dashboard_store.warm_read_all3_us",
            value: warmReadStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Snapshot Persistence",
            description: "DashboardSnapshotStore repeated read of unchanged files on disk across all 3 families",
            details: warmReadStats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "total_bytes": .int(totalBytes),
                    "throughput_mb_s": .double(roundMetric(warmReadStats.throughputMBPerSec(bytesPerOp: totalBytes))),
                ]
            )
        )
    }

    private static func measureDroneJobStore(into recorder: MetricRecorder) throws {
        let controllerID = UUID()
        let workspaceID = UUID()
        let chunk = deterministicBytes(count: 4_096)
        let jobRequest = DroneJobRequest(
            workspaceID: workspaceID,
            operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true"))
        )

        for chunkCount in [10, 50] {
            let stats = try measureSync(warmup: 1, samples: 5, opsPerSample: 1, trackAllocations: false) {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("made-bench-dronejob-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = try DroneJobStore(stateURL: dir, limits: DroneJobEngineLimits())
                let created = try store.create(DroneJobCreate(
                    controllerID: controllerID,
                    idempotencyKey: "bench-\(UUID().uuidString)",
                    request: jobRequest
                ))
                try store.markRunning(id: created.snapshot.id)
                for _ in 0..<chunkCount {
                    try store.appendOutput(id: created.snapshot.id, stream: .standardOutput, data: chunk)
                }
            }
            recorder.record(
                "protocols.drone_job_store.persist_\(chunkCount)_chunks_ms",
                value: stats.p50Ms,
                unit: "ms",
                direction: .lowerIsBetter,
                suite: "protocols",
                category: "Drone Job Persistence",
                description: "DroneJobStore create+markRunning+\(chunkCount) x 4 KiB appendOutput (full JSON + fsync per chunk)",
                details: stats.details(
                    unitScaleNs: 1_000_000.0,
                    extra: [
                        "chunks": .int(chunkCount),
                        "ms_per_chunk": .double(roundMetric(stats.p50Ms / Double(chunkCount))),
                    ]
                )
            )
        }

        // Cold recovery of 200 completed jobs written via DroneJobStore
        let recoverDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-dronejob-recover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: recoverDir) }
        do {
            let setupStore = try DroneJobStore(stateURL: recoverDir, limits: DroneJobEngineLimits())
            let completedResult = DroneJobResult.process(DroneProcessResult(
                exitCode: 0,
                signal: nil,
                standardOutputTruncated: false,
                standardErrorTruncated: false
            ))
            for index in 0..<200 {
                let created = try setupStore.create(DroneJobCreate(
                    controllerID: controllerID,
                    idempotencyKey: "bench-recover-\(index)",
                    request: jobRequest
                ))
                try setupStore.finish(
                    id: created.snapshot.id,
                    state: .completed,
                    result: completedResult,
                    failure: nil
                )
            }
        }
        let verifiedRecovered = try DroneJobStore(stateURL: recoverDir, limits: DroneJobEngineLimits())
        precondition(verifiedRecovered.quarantinedEntryCount == 0, "Expected 0 quarantined records during recovery")
        blackHole(try verifiedRecovered.snapshot(controllerID: controllerID, idempotencyKey: "bench-recover-199"))

        let recoverStats = try measureSync(warmup: 1, samples: 7, opsPerSample: 1) {
            blackHole(try DroneJobStore(stateURL: recoverDir, limits: DroneJobEngineLimits()))
        }
        recorder.record(
            "protocols.drone_job_store.recover_200_jobs_ms",
            value: recoverStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Job Persistence",
            description: "DroneJobStore cold recovery loading 200 completed job records from disk",
            details: recoverStats.details(unitScaleNs: 1_000_000.0, extra: ["job_count": .int(200)])
        )

        // Creating 200 jobs under DroneJobStore (exercises jobs.values.filter O(N^2) scan + persist)
        var createLimits = DroneJobEngineLimits()
        createLimits.maximumConcurrentJobs = 256
        let createRequests = (0..<200).map { index in
            DroneJobCreate(
                controllerID: controllerID,
                idempotencyKey: "bench-create-\(index)",
                request: jobRequest
            )
        }
        var createTempDirs: [URL] = []
        defer {
            for dir in createTempDirs {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        let createStats = try measureSync(warmup: 1, samples: 5, opsPerSample: 1, trackAllocations: false) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("made-bench-dronejob-create-\(UUID().uuidString)", isDirectory: true)
            createTempDirs.append(dir)
            let store = try DroneJobStore(stateURL: dir, limits: createLimits)
            for createRequest in createRequests {
                blackHole(try store.create(createRequest))
            }
        }
        recorder.record(
            "protocols.drone_job_store.create_200_jobs_ms",
            value: createStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Job Persistence",
            description: "DroneJobStore creating 200 jobs (exercises jobs.values.filter + atomic persist)",
            details: createStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "job_count": .int(200),
                    "ms_per_job": .double(roundMetric(createStats.p50Ms / 200.0)),
                ]
            )
        )

        // Reading 256 events from a 256-chunk job
        let eventsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-dronejob-events-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: eventsDir) }
        let eventsStore = try DroneJobStore(stateURL: eventsDir, limits: DroneJobEngineLimits())
        let eventJob = try eventsStore.create(DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: "bench-events-256",
            request: jobRequest
        ))
        try eventsStore.markRunning(id: eventJob.snapshot.id)
        for _ in 0..<256 {
            try eventsStore.appendOutput(id: eventJob.snapshot.id, stream: .standardOutput, data: chunk)
        }
        let verifiedPage = try eventsStore.events(
            id: eventJob.snapshot.id,
            controllerID: controllerID,
            afterSequence: 2,
            maximumEvents: 256
        )
        precondition(verifiedPage.events.count == 256, "Expected 256 output events in page")

        let readEventsStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 100) {
            blackHole(try eventsStore.events(
                id: eventJob.snapshot.id,
                controllerID: controllerID,
                afterSequence: 2,
                maximumEvents: 256
            ))
        }
        recorder.record(
            "protocols.drone_job_store.read_events_256_us",
            value: readEventsStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Drone Job Persistence",
            description: "DroneJobStore.events() reading 256 output chunks from a 256-chunk job",
            details: readEventsStats.details(unitScaleNs: 1_000.0, extra: ["event_count": .int(256)])
        )
    }

    private static func measureBuildWorkflowAndWingman(into recorder: MetricRecorder) {
        let workspaceID = UUID()
        let checkedAt = Date(timeIntervalSince1970: PacketFixtures.fixedDate)
        let rawRuns: [[String: Any]] = (0..<60).map { index in
            let runID = 100_000 + index
            let isInProgress = index == 0
            let startMinute = index % 60
            let endMinute = (index + 2) % 60
            var item: [String: Any] = [
                "databaseId": runID,
                "url": "https://github.com/joeblau/made/actions/runs/\(runID)",
                "status": isInProgress ? "in_progress" : "completed",
                "attempt": 1,
                "headBranch": "feat/perf-benchmark-\(index % 5)",
                "name": "Apple Build & Test",
                "displayTitle": "Measure wire packet overhead and cold start latency #\(index)",
                "startedAt": String(format: "2025-12-06T12:%02d:00Z", startMinute),
                "updatedAt": String(format: "2025-12-06T12:%02d:35Z", endMinute),
            ]
            if !isInProgress {
                item["conclusion"] = index.isMultiple(of: 7) ? "failure" : "success"
            }
            return item
        }

        let verifiedRuns = rawRuns.compactMap {
            BuildWorkflowRun.parse($0, workspaceID: workspaceID, workspaceName: "made-workspace", checkedAt: checkedAt)
        }
        precondition(verifiedRuns.count == 60, "Expected all 60 workflow runs to parse")
        precondition(verifiedRuns.allSatisfy { $0.state.startedAt != nil }, "Expected startedAt timestamps to parse")
        precondition(verifiedRuns.dropFirst().allSatisfy { $0.state.finishedAt != nil }, "Expected finishedAt timestamps to parse")

        let parseStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            for item in rawRuns {
                blackHole(BuildWorkflowRun.parse(
                    item,
                    workspaceID: workspaceID,
                    workspaceName: "made-workspace",
                    checkedAt: checkedAt
                ))
            }
        }
        recorder.record(
            "protocols.build_workflow.parse_60_runs_us",
            value: parseStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Workflow Parsing",
            description: "BuildWorkflowRun.parse across 60 GitHub Actions runs (URL regex + ISO8601 date parsing)",
            details: parseStats.details(unitScaleNs: 1_000.0, extra: ["run_count": .int(60)])
        )

        // WingmanDeliveryState: 10,000 state-machine transitions across retry, stale-callback, fail & finish
        let commandIDs = (0..<64).map { _ in UUID() }
        let sentAt = Date(timeIntervalSince1970: PacketFixtures.fixedDate)
        let retryNow = Date(timeIntervalSince1970: PacketFixtures.fixedDate + 0.5)
        let wingmanStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            var state = WingmanDeliveryState()
            var acc = 0
            for cycle in 0..<2_500 {
                let commandID = commandIDs[cycle & 63]
                if state.begin(commandID: commandID) { acc &+= 1 }
                if case .retry(let nextAttempt) = state.decideRetry(
                    commandID: commandID,
                    attempt: 0,
                    sentAt: sentAt,
                    now: retryNow,
                    isReachable: true
                ) {
                    acc &+= nextAttempt
                }
                if cycle.isMultiple(of: 2) {
                    // Stale callback from attempt 0 after attempt 1 was already claimed
                    if state.decideRetry(
                        commandID: commandID,
                        attempt: 0,
                        sentAt: sentAt,
                        now: retryNow,
                        isReachable: true
                    ) == .ignoreStaleCallback {
                        acc &+= 2
                    }
                    if state.finish(commandID: commandID, attempt: 1, accepted: true) { acc &+= 4 }
                } else {
                    // Exhausted retry budget on attempt 1 -> fail + rejected finish
                    if state.decideRetry(
                        commandID: commandID,
                        attempt: 1,
                        sentAt: sentAt,
                        now: retryNow,
                        isReachable: true
                    ) == .fail {
                        acc &+= 3
                    }
                    if state.finish(commandID: commandID, attempt: 1, accepted: false) { acc &+= 5 }
                }
            }
            blackHole(acc)
            blackHole(state.isInFlight)
        }
        recorder.record(
            "protocols.wingman.delivery_state_10k_us",
            value: wingmanStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Wingman State Machine",
            description: "WingmanDeliveryState 10,000 begin/decideRetry/finish state-machine transitions",
            details: wingmanStats.details(unitScaleNs: 1_000.0, extra: ["transitions": .int(10_000)])
        )
    }
}
