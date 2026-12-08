import CoreGraphics
import CryptoKit
import Foundation

enum ProtocolBenchmarks {
    static func run(into recorder: MetricRecorder) throws {
        measureReplayWindow(into: recorder)
        try measureNoiseIKAndDroneHandshake(into: recorder)
        try measurePacketCodec(into: recorder)
        measureFrameLinkCryptoAndStream(into: recorder)
        try measurePeerSyncCrypto(into: recorder)
        measureCopilotSyncAndGeometry(into: recorder)
        try measureDashboardSnapshotStore(into: recorder)
        try measureDroneJobStorePersist(into: recorder)
    }

    private static func measureReplayWindow(into recorder: MetricRecorder) {
        for windowSize in [UInt64(1_024), UInt64(4_096)] {
            var window = ReplayWindow(size: windowSize)
            var counter: UInt64 = 1
            for _ in 0..<windowSize {
                _ = window.accept(counter)
                counter &+= 1
            }
            let stats = measureSync(warmup: 2, samples: 15, opsPerSample: 200) {
                _ = window.accept(counter)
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
            _ = oooWindow.accept(base)
            base &+= 1
        }
        let oooStats = measureSync(warmup: 2, samples: 15, opsPerSample: 4) {
            let lead = base &+ 63
            _ = oooWindow.accept(lead)
            for offset in 0..<63 {
                _ = oooWindow.accept(base &+ UInt64(offset))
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
            _ = try started.state.receive(response.message)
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
                _ = try DroneHandshake.accept(
                    localKey: responderKey,
                    pinnedControllerKeys: pinned,
                    message: started.message
                )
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
        let baseNonce = deterministicBytes(count: 12)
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
                _ = try PacketCodec.seal(
                    type: .bestEffortBlob,
                    counter: counter,
                    plaintext: plain,
                    key: key,
                    baseNonce: baseNonce
                )
                counter &+= 1
            }
            let openStats = try measureSync(warmup: 2, samples: 15, opsPerSample: ops) {
                _ = try PacketCodec.open(sealedSample, key: key, baseNonce: baseNonce)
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
                _ = sessionA.receive(proofB)
                _ = sessionB.receive(proofA)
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
            _ = sender.receive(proofB)
            _ = receiver.receive(proofA)
        }

        for (label, size, ops) in [("16kb", 16_384, 50), ("100kb", 102_400, 20), ("500kb", 512_000, 5)] {
            let sample = FrameProtocol.encode(.sample(.init(
                frameID: 1,
                isKeyFrame: size >= 102_400,
                data: deterministicBytes(count: size)
            )))
            let roundTripStats = measureSync(warmup: 2, samples: 15, opsPerSample: ops) {
                let sealed = sender.seal(sample)!
                _ = receiver.receive(sealed)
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

        // StreamDecoder fragmented 100 KB frame in 4 KiB TCP reads
        let frame100k = FrameLink.frame(deterministicBytes(count: 102_400))
        let chunks = stride(from: 0, to: frame100k.count, by: 4_096).map {
            frame100k.subdata(in: $0..<min($0 + 4_096, frame100k.count))
        }
        let streamStats = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            var decoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
            for chunk in chunks {
                _ = decoder.append(chunk)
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
            _ = sender.open(readyB)
            _ = receiver.open(readyA)
        }

        let moveJSON = try JSONEncoder().encode(SyncMessage.mouseMove(MouseMove(dx: 4, dy: -2)))
        let moveStats = measureSync(warmup: 2, samples: 15, opsPerSample: 100) {
            let wire = sender.sealMessage(moveJSON)!
            _ = receiver.open(wire)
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

        let wsJSON = try JSONEncoder().encode(
            SyncMessage.workspaceState(PacketFixtures.sampleWorkspaceState(workspaceCount: 16, includeDashboards: true))
        )
        let wsStats = measureSync(warmup: 2, samples: 15, opsPerSample: 10) {
            let wire = sender.sealMessage(wsJSON)!
            _ = receiver.open(wire)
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

        let typEnc = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            _ = CopilotSync.encode(typicalState)
        }
        let typDec = measureSync(warmup: 2, samples: 15, opsPerSample: 20) {
            _ = CopilotSync.decodeState(typicalData)
        }
        let heavyEnc = measureSync(warmup: 2, samples: 11, opsPerSample: 2) {
            _ = CopilotSync.encode(heavyState)
        }
        let heavyDec = measureSync(warmup: 2, samples: 11, opsPerSample: 2) {
            _ = CopilotSync.decodeState(heavyData)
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
            if acc == -1 { preconditionFailure("unreachable") }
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
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-dashboard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DashboardSnapshotStore(directory: dir)
        let actions = PacketFixtures.sampleActionsSnapshot(runCount: 60)
        let usage = PacketFixtures.sampleUsageSnapshot()
        let runners = PacketFixtures.sampleRunnersSnapshot(count: 100)

        try store.write(actions, for: .actions)
        try store.write(usage, for: .usage)
        try store.write(runners, for: .runners)

        let totalBytes = try [DashboardFamily.actions, .usage, .runners].reduce(0) { acc, family in
            let url = dir.appendingPathComponent("dashboard-\(family.rawValue).json")
            return acc + ((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
        }

        let writeStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            try store.write(actions, for: .actions)
            try store.write(usage, for: .usage)
            try store.write(runners, for: .runners)
        }
        let readStats = measureSync(warmup: 2, samples: 25, opsPerSample: 1) {
            _ = store.read(ActionsDashboardSnapshot.self, for: .actions)
            _ = store.read(UsageDashboardSnapshot.self, for: .usage)
            _ = store.read(RunnersDashboardSnapshot.self, for: .runners)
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
            "protocols.dashboard_store.cold_read_all3_ms",
            value: readStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "protocols",
            category: "Snapshot Persistence",
            description: "DashboardSnapshotStore synchronous read+decode of all 3 families (Walkie/Copilot launch hot path)",
            details: readStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "total_bytes": .int(totalBytes),
                    "throughput_mb_s": .double(roundMetric(readStats.throughputMBPerSec(bytesPerOp: totalBytes))),
                ]
            )
        )
    }

    private static func measureDroneJobStorePersist(into recorder: MetricRecorder) throws {
        let controllerID = UUID()
        let workspaceID = UUID()
        let chunk = deterministicBytes(count: 4_096)

        for chunkCount in [10, 50] {
            let stats = try measureSync(warmup: 1, samples: 5, opsPerSample: 1, trackAllocations: false) {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("made-bench-dronejob-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = try DroneJobStore(stateURL: dir, limits: DroneJobEngineLimits())
                let created = try store.create(DroneJobCreate(
                    controllerID: controllerID,
                    idempotencyKey: "bench-\(UUID().uuidString)",
                    request: DroneJobRequest(
                        workspaceID: workspaceID,
                        operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true"))
                    )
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
    }
}
