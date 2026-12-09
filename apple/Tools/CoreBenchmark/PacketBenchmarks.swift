import CryptoKit
import Foundation

// MARK: - Shared Fixture Builders

enum PacketFixtures {
    static let fixedDate: Double = 1_765_000_000

    static func sampleActionsSnapshot(runCount: Int) -> ActionsDashboardSnapshot {
        let runs = (0..<runCount).map { index in
            ActionsDashboardRun(
                workspaceName: "made-workspace-\(index % 7)",
                repository: "joeblau/made",
                runID: 100_000 + index,
                attempt: 1,
                branch: "feat/perf-benchmark-\(index % 5)",
                workflow: "Apple Build & Test",
                title: "Measure wire packet overhead and cold start latency #\(index)",
                status: index == 0 ? "in_progress" : "completed",
                conclusion: index == 0 ? nil : (index.isMultiple(of: 7) ? "failure" : "success"),
                startedAt: fixedDate - Double(index * 180),
                finishedAt: index == 0 ? nil : fixedDate - Double(index * 180) + 95
            )
        }
        return ActionsDashboardSnapshot(updatedAt: fixedDate, runs: runs)
    }

    static func sampleUsageSnapshot() -> UsageDashboardSnapshot {
        let providers = ["claude", "codex", "cursor", "grok", "kimi", "gemini"].enumerated().map { idx, id in
            UsageDashboardProviderSummary(
                id: id,
                name: id.capitalized,
                estimatedCost: Double(idx + 1) * 14.75,
                totalTokens: (idx + 1) * 2_450_000,
                planName: "Pro Max",
                plan: UsageDashboardUtilization(
                    utilization: 0.35 + Double(idx) * 0.08,
                    resetAt: fixedDate + 86_400,
                    updatedAt: fixedDate
                ),
                windowName: "5-hour window",
                window: UsageDashboardUtilization(
                    utilization: 0.18 + Double(idx) * 0.05,
                    resetAt: fixedDate + 18_000,
                    updatedAt: fixedDate
                )
            )
        }
        return UsageDashboardSnapshot(
            updatedAt: fixedDate,
            estimatedCost: 310.25,
            inputTokens: 28_000_000,
            outputTokens: 9_500_000,
            totalTokens: 51_450_000,
            hasUnpricedModels: false,
            providers: providers
        )
    }

    static func sampleRunnersSnapshot(count: Int) -> RunnersDashboardSnapshot {
        let runners = (0..<count).map { index in
            RunnersDashboardRunner(
                id: 500 + index,
                name: "macmini-arm64-runner-\(index)",
                operatingSystem: "macOS",
                status: index.isMultiple(of: 10) ? "offline" : "online",
                busy: index.isMultiple(of: 3)
            )
        }
        return RunnersDashboardSnapshot(
            enterpriseID: "openblau",
            enterpriseName: "OpenBlau Enterprise",
            totalCount: count,
            idleCount: count / 2,
            busyCount: count / 3,
            offlineCount: max(1, count / 10),
            runners: runners,
            updatedAt: fixedDate
        )
    }

    static func sampleCopilotState(workspaceCount: Int, panesPerWorkspace: Int, jobCount: Int) -> CopilotSync.State {
        var workspaces: [CopilotSync.Workspace] = []
        var sidebar: [CopilotSync.SidebarItem] = []
        var jobs: [CopilotSync.Job] = []
        for wsIndex in 0..<workspaceCount {
            let wsID = UUID()
            let panes = (0..<panesPerWorkspace).map { paneIdx in
                let kind = CopilotSync.PaneKind.allCases[paneIdx % 7]
                return CopilotSync.Pane(
                    id: UUID(),
                    kind: kind,
                    title: "\(kind.displayName) \(paneIdx)",
                    detail: "/Users/dev/Developer/openblau/src/made/workspace-\(wsIndex)/pane-\(paneIdx)",
                    isCollapsed: false,
                    sizeFraction: 1.0 / Double(max(1, panesPerWorkspace))
                )
            }
            workspaces.append(CopilotSync.Workspace(
                id: wsID,
                name: "Workspace \(wsIndex)",
                isPinned: wsIndex < 2,
                branch: "main",
                badgeCount: wsIndex % 4,
                openTaskCount: wsIndex % 9,
                hasRepository: true,
                axis: .horizontal,
                panes: panes,
                selectedPaneID: panes.first?.id
            ))
            if wsIndex >= 2 {
                sidebar.append(.workspace(wsID))
            }
            if jobs.count < jobCount, let firstPane = panes.first {
                jobs.append(CopilotSync.Job(
                    paneID: firstPane.id,
                    workspaceID: wsID,
                    title: "Run benchmark harness #\(jobs.count)",
                    agentName: "Claude",
                    state: jobs.count.isMultiple(of: 3) ? .waiting : .working,
                    blocker: jobs.count.isMultiple(of: 3) ? "Approve deployment command" : nil,
                    since: fixedDate - Double(jobs.count * 45)
                ))
            }
        }
        return CopilotSync.State(
            workspaces: workspaces,
            sidebar: sidebar,
            jobs: jobs,
            cockpitWorkspaceID: workspaces.first?.id
        )
    }

    static func sampleCopilotInspector(rowsPerList: Int) -> CopilotSync.Inspector {
        let actions = (0..<rowsPerList).map { idx in
            CopilotSync.ActionRun(
                id: 10_000 + idx,
                name: "CI Pipeline",
                title: "Verify Apple builds and Workers bundle budgets #\(idx)",
                branch: "main",
                status: "completed",
                conclusion: "success",
                duration: "4m 12s",
                elapsed: "12m ago",
                url: "https://github.com/joeblau/made/actions/runs/\(10_000 + idx)",
                actor: "joeblau"
            )
        }
        let issues = (0..<rowsPerList).map { idx in
            CopilotSync.Issue(
                number: 100 + idx,
                title: "Reduce wire overhead and cold-start latency #\(idx)",
                url: "https://github.com/joeblau/made/issues/\(100 + idx)",
                assignees: ["joeblau"],
                age: "2d"
            )
        }
        let prs = (0..<rowsPerList).map { idx in
            CopilotSync.PullRequest(
                number: 500 + idx,
                title: "perf: benchmark suite and wire protocol audit #\(idx)",
                url: "https://github.com/joeblau/made/pull/\(500 + idx)",
                state: "OPEN",
                isDraft: false,
                author: "joeblau",
                branch: "perf/bench-\(idx)",
                elapsed: "1h ago"
            )
        }
        return CopilotSync.Inspector(
            workspaceID: UUID(),
            repositoryName: "joeblau/made",
            actions: .init(rows: actions, hasLoaded: true),
            tasks: .init(rows: issues, hasLoaded: true),
            pullRequests: .init(rows: prs, hasLoaded: true)
        )
    }

    static func sampleAnnotation(strokes: Int, pointsPerStroke: Int) -> AnnotationMessage {
        let items = (0..<strokes).map { strokeIndex in
            let points = (0..<pointsPerStroke).map { ptIndex in
                AnnotationPoint(
                    x: Double(ptIndex) / Double(max(1, pointsPerStroke)),
                    y: Double(strokeIndex % 50) / 50.0
                )
            }
            return AnnotationStroke(
                color: AnnotationColor(red: 0.95, green: 0.25, blue: 0.20, alpha: 1.0),
                width: 0.004,
                points: points
            )
        }
        return .replaceDrawing(AnnotationDrawing(strokes: items))
    }

    static func sampleBuildWorkflowRuns(count: Int, workspaceIDs: [UUID]) -> [BuildWorkflowRun] {
        let fallbackID = workspaceIDs.first ?? UUID()
        return (0..<count).map { index in
            let workspaceID = workspaceIDs.isEmpty ? fallbackID : workspaceIDs[index % workspaceIDs.count]
            let isInProgress = index == 0
            return BuildWorkflowRun(
                workspaceID: workspaceID,
                workspaceName: "made-workspace-\(index % max(1, workspaceIDs.count))",
                repository: "joeblau/made",
                runID: 100_000 + index,
                attempt: 1,
                branch: "feat/perf-benchmark-\(index % 5)",
                workflow: "Apple Build & Test",
                title: "Measure wire packet overhead and cold start latency #\(index)",
                state: BuildActivityState(
                    status: isInProgress ? "in_progress" : "completed",
                    conclusion: isInProgress ? nil : (index.isMultiple(of: 7) ? "failure" : "success"),
                    startedAt: fixedDate - Double(index * 180),
                    finishedAt: isInProgress ? nil : fixedDate - Double(index * 180) + 95,
                    checkedAt: fixedDate
                )
            )
        }
    }

    static func sampleWorkspaceState(
        workspaceCount: Int,
        includeDashboards: Bool,
        workflowRunCount: Int = 0,
        actionsRunCount: Int = 20
    ) -> WorkspaceState {
        let workspaces = (0..<workspaceCount).map { idx in
            WorkspaceSummary(
                id: UUID(),
                name: "Workspace \(idx)",
                tabs: [
                    TabSummary(id: UUID(), title: "Terminal", systemImageName: "terminal"),
                    TabSummary(id: UUID(), title: "Editor", systemImageName: "curlybraces"),
                    TabSummary(id: UUID(), title: "Browser", systemImageName: "safari"),
                ],
                selectedTabID: nil
            )
        }
        let workflowRuns: [BuildWorkflowRun]? = workflowRunCount > 0
            ? sampleBuildWorkflowRuns(count: workflowRunCount, workspaceIDs: workspaces.map(\.id))
            : nil
        let actionsSnapshot: ActionsDashboardSnapshot?
        if includeDashboards {
            if let workflowRuns {
                actionsSnapshot = ActionsDashboardSnapshot(runs: workflowRuns, updatedAt: fixedDate)
            } else {
                actionsSnapshot = sampleActionsSnapshot(runCount: actionsRunCount)
            }
        } else {
            actionsSnapshot = nil
        }
        return WorkspaceState(
            workspaces: workspaces,
            selectedWorkspaceID: workspaces.first?.id,
            workflowRuns: workflowRuns,
            actionsDashboard: actionsSnapshot,
            usageDashboard: includeDashboards ? sampleUsageSnapshot() : nil,
            runnersDashboard: includeDashboards ? sampleRunnersSnapshot(count: 32) : nil
        )
    }
}

// MARK: - Packet Size, Bandwidth & ActivityKit Audit

enum PacketBenchmarks {
    static func run(into recorder: MetricRecorder) throws {
        try measureSecureChannelPackets(into: recorder)
        try measureFrameLinkPackets(into: recorder)
        try measurePeerSyncPackets(into: recorder)
        try measureDronePackets(into: recorder)
        try measureWingmanPacket(into: recorder)
        try measureActivityKitPayloads(into: recorder)
    }

    private static func measureSecureChannelPackets(into recorder: MetricRecorder) throws {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try NoiseIK.Initiator.start(staticKey: initiatorKey, responderStatic: responderKey.publicKey)
        let responder = try NoiseIK.Responder.receive(
            staticKey: responderKey,
            message: started.message,
            expectedInitiator: initiatorKey.publicKey
        )
        let response = try responder.respond()
        let (keys, _) = try started.state.receive(response.message)

        recorder.recordWirePacket(
            "packets.secure_channel.noise_ik_msg1",
            category: "SecureChannel Wire Size",
            description: "Noise IK handshake message 1 wire bytes",
            payloadBytes: 0,
            serializedBytes: started.message.count,
            wireBytes: started.message.count
        )
        recorder.recordWirePacket(
            "packets.secure_channel.noise_ik_msg2",
            category: "SecureChannel Wire Size",
            description: "Noise IK handshake message 2 wire bytes",
            payloadBytes: 0,
            serializedBytes: response.message.count,
            wireBytes: response.message.count
        )

        let ackPlain = Data(repeating: 0x01, count: 8)
        let ackWire = try PacketCodec.seal(
            type: .ack,
            counter: 1,
            plaintext: ackPlain,
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        recorder.recordWirePacket(
            "packets.secure_channel.ack",
            category: "SecureChannel Wire Size",
            description: "PacketCodec sealed 8-byte ACK packet",
            payloadBytes: ackPlain.count,
            serializedBytes: ackPlain.count,
            wireBytes: ackWire.count
        )

        let blob256 = deterministicBytes(count: 256)
        let blob256Wire = try PacketCodec.seal(
            type: .bestEffortBlob,
            counter: 2,
            plaintext: blob256,
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        recorder.recordWirePacket(
            "packets.secure_channel.blob_256b",
            category: "SecureChannel Wire Size",
            description: "PacketCodec sealed 256-byte blob packet",
            payloadBytes: blob256.count,
            serializedBytes: blob256.count,
            wireBytes: blob256Wire.count
        )

        let controlJSON = Data(#"{"id":"8f9c2a10-4b11-4c22-8f33-90abcdef1234","text":"Run full suite and report regressions","sentAt":1765000000}"#.utf8)
        let controlWire = try PacketCodec.seal(
            type: .reliableControl,
            counter: 3,
            plaintext: controlJSON,
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        recorder.recordWirePacket(
            "packets.secure_channel.text_control",
            category: "SecureChannel Wire Size",
            description: "PacketCodec sealed reliable control JSON packet",
            payloadBytes: controlJSON.count,
            serializedBytes: controlJSON.count,
            wireBytes: controlWire.count,
            zlibPayloadBytes: zlibCompressedSize(controlJSON)
        )
    }

    private static func makeAuthenticatedFrameSessions() -> (FrameLinkSecureSession, FrameLinkSecureSession) {
        let keyA = Curve25519.KeyAgreement.PrivateKey()
        let keyB = Curve25519.KeyAgreement.PrivateKey()
        var sessionA = FrameLinkSecureSession(
            localKey: keyA,
            trustedPeerPublicKey: keyB.publicKey.rawRepresentation.base64EncodedString()
        )
        var sessionB = FrameLinkSecureSession(
            localKey: keyB,
            trustedPeerPublicKey: keyA.publicKey.rawRepresentation.base64EncodedString()
        )
        let helloA = sessionA.begin()!
        let helloB = sessionB.begin()!
        guard case .send(let proofB) = sessionB.receive(helloA),
              case .send(let proofA) = sessionA.receive(helloB),
              case .authenticated = sessionA.receive(proofB),
              case .authenticated = sessionB.receive(proofA) else {
            fatalError("Failed to establish FrameLinkSecureSession for benchmark")
        }
        return (sessionA, sessionB)
    }

    private static func measureFrameLinkPackets(into recorder: MetricRecorder) throws {
        var (sender, _) = makeAuthenticatedFrameSessions()

        func recordFramePacket(
            _ key: String,
            description: String,
            rawPayloadBytes: Int,
            packet: FrameProtocol.Packet,
            measureZlib: Bool = false
        ) {
            let encoded = FrameProtocol.encode(packet)
            let sealed = sender.seal(encoded)!
            let framed = FrameLink.frame(sealed)
            recorder.recordWirePacket(
                key,
                category: "FrameLink Wire Size",
                description: description,
                payloadBytes: rawPayloadBytes,
                serializedBytes: encoded.count,
                wireBytes: framed.count,
                zlibPayloadBytes: measureZlib ? zlibCompressedSize(encoded) : nil
            )
        }

        recordFramePacket(
            "packets.framelink.ping",
            description: "FrameLink ping packet (4B TCP + AEAD + 9B ping)",
            rawPayloadBytes: 8,
            packet: .ping(42)
        )
        recordFramePacket(
            "packets.framelink.link_feedback",
            description: "FrameLink 1 Hz link feedback packet",
            rawPayloadBytes: 20,
            packet: .linkFeedback(.init(lossPct: 0.25, rttMs: 4.2, queueDepth: 1))
        )

        for (label, size) in [("1kb", 1_024), ("16kb", 16_384), ("100kb", 102_400), ("500kb", 512_000)] {
            let bytes = deterministicBytes(count: size)
            recordFramePacket(
                "packets.framelink.hevc_sample_\(label)",
                description: "FrameLink encrypted TCP packet for \(label) HEVC frame",
                rawPayloadBytes: size,
                packet: .sample(.init(frameID: 1, isKeyFrame: size >= 102_400, data: bytes))
            )
        }

        let smallAnnotation = PacketFixtures.sampleAnnotation(strokes: 10, pointsPerStroke: 20)
        recordFramePacket(
            "packets.framelink.annotation_10strokes",
            description: "FrameLink PencilKit annotation (10 strokes x 20 points)",
            rawPayloadBytes: 200 * 16,
            packet: .annotation(seq: 1, message: smallAnnotation),
            measureZlib: true
        )

        let largeAnnotation = PacketFixtures.sampleAnnotation(strokes: 100, pointsPerStroke: 50)
        recordFramePacket(
            "packets.framelink.annotation_5000pts",
            description: "FrameLink PencilKit annotation (100 strokes x 50 points = 5,000 pts)",
            rawPayloadBytes: 5_000 * 16,
            packet: .annotation(seq: 2, message: largeAnnotation),
            measureZlib: true
        )

        let typicalState = PacketFixtures.sampleCopilotState(workspaceCount: 7, panesPerWorkspace: 3, jobCount: 8)
        let typicalStateEncoded = CopilotSync.encode(typicalState)!
        recordFramePacket(
            "packets.framelink.copilot_state_typical",
            description: "FrameLink Copilot replica state (7 workspaces, 21 panes, 8 jobs)",
            rawPayloadBytes: typicalStateEncoded.count,
            packet: .kneeboardState(typicalState),
            measureZlib: true
        )

        let heavyState = PacketFixtures.sampleCopilotState(workspaceCount: 128, panesPerWorkspace: 4, jobCount: 64)
        let heavyStateEncoded = CopilotSync.encode(heavyState)!
        recordFramePacket(
            "packets.framelink.copilot_state_heavy",
            description: "FrameLink Copilot replica state (128 workspaces, 512 panes, 64 jobs)",
            rawPayloadBytes: heavyStateEncoded.count,
            packet: .kneeboardState(heavyState),
            measureZlib: true
        )

        let typicalInspector = PacketFixtures.sampleCopilotInspector(rowsPerList: 20)
        let typicalInspectorEncoded = CopilotSync.encode(typicalInspector)!
        recordFramePacket(
            "packets.framelink.copilot_inspector_typical",
            description: "FrameLink Copilot inspector typical (20 actions + 20 tasks + 20 PRs)",
            rawPayloadBytes: typicalInspectorEncoded.count,
            packet: .kneeboardInspector(typicalInspector),
            measureZlib: true
        )

        let fullInspector = PacketFixtures.sampleCopilotInspector(rowsPerList: 100)
        let fullInspectorEncoded = CopilotSync.encode(fullInspector)!
        recordFramePacket(
            "packets.framelink.copilot_inspector_max",
            description: "FrameLink Copilot inspector at cap (100 actions + 100 tasks + 100 PRs)",
            rawPayloadBytes: fullInspectorEncoded.count,
            packet: .kneeboardInspector(fullInspector),
            measureZlib: true
        )

        let actionsEnvelope = DashboardSnapshotEnvelope(actions: PacketFixtures.sampleActionsSnapshot(runCount: 20))
        let actionsJSON = try JSONEncoder().encode(actionsEnvelope)
        recordFramePacket(
            "packets.framelink.dashboard_actions_20",
            description: "FrameLink Actions dashboard envelope (20 runs)",
            rawPayloadBytes: actionsJSON.count,
            packet: .dashboard(actionsEnvelope),
            measureZlib: true
        )
    }

    private static func makeAuthenticatedPeerSync() -> (PeerSyncAuthenticator, PeerSyncAuthenticator) {
        let keyA = Curve25519.KeyAgreement.PrivateKey()
        let keyB = Curve25519.KeyAgreement.PrivateKey()
        var authA = PeerSyncAuthenticator(
            localKey: keyA,
            peerPublicKeyBase64: keyB.publicKey.rawRepresentation.base64EncodedString()
        )
        var authB = PeerSyncAuthenticator(
            localKey: keyB,
            peerPublicKeyBase64: keyA.publicKey.rawRepresentation.base64EncodedString()
        )
        let helloA = authA.beginSession()!
        let helloB = authB.beginSession()!
        guard case .helloResponse(let readyB) = authB.open(helloA),
              case .helloResponse(let readyA) = authA.open(helloB),
              case .authenticated = authA.open(readyB),
              case .authenticated = authB.open(readyA) else {
            fatalError("Failed to authenticate PeerSyncAuthenticator for benchmark")
        }
        return (authA, authB)
    }

    private static func measurePeerSyncPackets(into recorder: MetricRecorder) throws {
        var (sender, _) = makeAuthenticatedPeerSync()
        let encoder = JSONEncoder()

        let moveMsg = SyncMessage.mouseMove(MouseMove(dx: 12.5, dy: -8.25))
        let moveJSON = try encoder.encode(moveMsg)
        let moveWire = sender.sealMessage(moveJSON)!
        recorder.recordWirePacket(
            "packets.peersync.mouse_move",
            category: "PeerSync Wire Size",
            description: "Trackpad MouseMove JSON double-wrapped in PeerSync base64+HMAC envelope",
            payloadBytes: 8,
            serializedBytes: moveJSON.count,
            wireBytes: moveWire.count,
            extra: [
                "bandwidth_125hz_kbps": .double(roundMetric(Double(moveWire.count) * 125.0 / 1_024.0)),
                "raw_binary_125hz_kbps": .double(roundMetric(8.0 * 125.0 / 1_024.0)),
            ]
        )
        recorder.record(
            "packets.bandwidth.trackpad_125hz_kbps",
            value: Double(moveWire.count) * 125.0 / 1_024.0,
            unit: "KB/s",
            direction: .lowerIsBetter,
            suite: "packets",
            category: "Bandwidth Budgets",
            description: "Sustained Walkie->Pilot trackpad wire bandwidth at 125 Hz coalescer cap",
            details: [
                "bytes_per_event": .int(moveWire.count),
                "events_per_sec": .int(125),
            ]
        )

        let speechMsg = SyncMessage.transcribedSpeech(TranscribedSpeech(
            workspaceID: UUID(),
            text: "Run the full benchmark suite and compare cold start and packet overhead",
            recordingID: UUID()
        ))
        let speechJSON = try encoder.encode(speechMsg)
        let speechWire = sender.sealMessage(speechJSON)!
        recorder.recordWirePacket(
            "packets.peersync.transcribed_speech",
            category: "PeerSync Wire Size",
            description: "Finalized Walkie speech transcript wrapped in PeerSync envelope",
            payloadBytes: 70,
            serializedBytes: speechJSON.count,
            wireBytes: speechWire.count,
            zlibPayloadBytes: zlibCompressedSize(speechJSON)
        )

        let wsTypical = SyncMessage.workspaceState(
            PacketFixtures.sampleWorkspaceState(workspaceCount: 7, includeDashboards: true)
        )
        let wsTypicalJSON = try encoder.encode(wsTypical)
        let wsTypicalWire = sender.sealMessage(wsTypicalJSON)!
        recorder.recordWirePacket(
            "packets.peersync.workspace_state_with_dashboards",
            category: "PeerSync Wire Size",
            description: "WorkspaceState (7 ws + 3 dashboards) base64-wrapped in PeerSync envelope",
            payloadBytes: wsTypicalJSON.count,
            serializedBytes: wsTypicalJSON.count,
            wireBytes: wsTypicalWire.count,
            zlibPayloadBytes: zlibCompressedSize(wsTypicalJSON),
            extra: [
                "max_message_bytes": .int(PeerSyncAuthenticator.maxMessageBytes),
                "cap_utilization_pct": .double(roundMetric(
                    Double(wsTypicalWire.count) / Double(PeerSyncAuthenticator.maxMessageBytes) * 100.0
                )),
            ]
        )

        let wsReal60 = SyncMessage.workspaceState(
            PacketFixtures.sampleWorkspaceState(workspaceCount: 7, includeDashboards: true, workflowRunCount: 60)
        )
        let wsReal60JSON = try encoder.encode(wsReal60)
        let wsReal60Wire = sender.sealMessage(wsReal60JSON)!
        recorder.recordWirePacket(
            "packets.peersync.workspace_state_real_60runs",
            category: "PeerSync Wire Size",
            description: "Realistic WorkspaceState (7 ws + 60 workflow runs + 3 dashboards) base64-wrapped in PeerSync envelope",
            payloadBytes: wsReal60JSON.count,
            serializedBytes: wsReal60JSON.count,
            wireBytes: wsReal60Wire.count,
            zlibPayloadBytes: zlibCompressedSize(wsReal60JSON),
            extra: [
                "workflow_runs": .int(60),
                "max_message_bytes": .int(PeerSyncAuthenticator.maxMessageBytes),
                "cap_utilization_pct": .double(roundMetric(
                    Double(wsReal60Wire.count) / Double(PeerSyncAuthenticator.maxMessageBytes) * 100.0
                )),
            ]
        )
    }

    private static func measureDronePackets(into recorder: MetricRecorder) throws {
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(localKey: controllerKey, pinnedWorkerKey: workerKey.publicKey)
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message
        )
        var (channel, _) = try started.pending.receive(accepted.response)
        let sessionID = DroneSessionID()

        let announcement = DronePairingAnnouncement(
            publicKey: workerKey.publicKey,
            nonce: deterministicBytes(count: 32),
            senderID: DronePeerID()
        )
        let encodedAnnounce = try announcement.encode()
        recorder.recordWirePacket(
            "packets.drone.pairing_announcement",
            category: "Drone Wire Size",
            description: "Drone pairing announcement binary payload",
            payloadBytes: encodedAnnounce.count,
            serializedBytes: encodedAnnounce.count,
            wireBytes: encodedAnnounce.count
        )

        for (label, byteCount) in [("64b", 64), ("4kb", 4_096), ("64kb", 65_536)] {
            let chunk = deterministicBytes(count: byteCount)
            let env = DroneEnvelope(
                kind: .output,
                sessionID: sessionID,
                body: .output(DroneOutputBody(
                    sequence: 1,
                    offset: 0,
                    data: chunk,
                    isFinal: false
                ))
            )
            let jsonBytes = try DroneProtocolCodec.encode(env)
            let sealed = try channel.seal(env)
            let wireBytes = sealed.count + DroneWire.headerSize
            recorder.recordWirePacket(
                "packets.drone.pty_output_\(label)",
                category: "Drone Wire Size",
                description: "Drone PTY output (\(label) raw binary -> base64 JSON -> AEAD + 4B TCP)",
                payloadBytes: byteCount,
                serializedBytes: jsonBytes.count,
                wireBytes: wireBytes,
                zlibPayloadBytes: zlibCompressedSize(jsonBytes)
            )
            if byteCount == 65_536 {
                recorder.record(
                    "packets.bandwidth.drone_pty_100chunks_mbps",
                    value: Double(wireBytes) * 100.0 * 8.0 / 1_000_000.0,
                    unit: "Mbps",
                    direction: .lowerIsBetter,
                    suite: "packets",
                    category: "Bandwidth Budgets",
                    description: "Drone wire bandwidth for 100 x 64 KiB/s PTY stream (vs 52.43 Mbps raw)",
                    details: [
                        "wire_bytes_per_chunk": .int(wireBytes),
                        "raw_bytes_per_chunk": .int(byteCount),
                        "expansion_ratio": .double(roundMetric(Double(wireBytes) / Double(byteCount))),
                    ]
                )
            }
        }

        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: UUID(),
            expiresAt: PacketFixtures.fixedDate + 3_600
        )
        let readPayload = deterministicBytes(count: 512 * 1_024)
        let readEnv = DroneEnvelope(
            kind: .toolReadResult,
            requestID: UUID(),
            lease: lease,
            idempotencyKey: "bench-read-result-0001",
            body: .toolReadResult(DroneToolReadResult(
                data: readPayload,
                truncated: false
            ))
        )
        let readJSON = try DroneProtocolCodec.encode(readEnv)
        let readSealed = try channel.seal(readEnv)
        recorder.recordWirePacket(
            "packets.drone.tool_read_512kb",
            category: "Drone Wire Size",
            description: "Drone 512 KiB toolReadResult (base64 JSON + AEAD + 4B TCP)",
            payloadBytes: readPayload.count,
            serializedBytes: readJSON.count,
            wireBytes: readSealed.count + DroneWire.headerSize,
            zlibPayloadBytes: zlibCompressedSize(readJSON)
        )

        let editChunk = deterministicBytes(count: 256 * 1_024)
        let editEnv = DroneEnvelope(
            kind: .toolEdit,
            requestID: UUID(),
            lease: lease,
            idempotencyKey: "bench-edit-request-0001",
            body: .toolEdit(DroneToolEditRequest(
                path: "Sources/Pilot/ContentView.swift",
                expectedSHA256: nil,
                oldData: editChunk,
                newData: editChunk
            ))
        )
        let editJSON = try DroneProtocolCodec.encode(editEnv)
        let editSealed = try channel.seal(editEnv)
        recorder.recordWirePacket(
            "packets.drone.tool_edit_512kb",
            category: "Drone Wire Size",
            description: "Drone 256 KiB x 2 toolEdit request (base64 JSON + AEAD + 4B TCP)",
            payloadBytes: editChunk.count * 2,
            serializedBytes: editJSON.count,
            wireBytes: editSealed.count + DroneWire.headerSize,
            zlibPayloadBytes: zlibCompressedSize(editJSON)
        )
    }

    private static func measureWingmanPacket(into recorder: MetricRecorder) throws {
        let payload: [String: Any] = [
            "gesture": "doublePinch",
            "commandID": UUID().uuidString,
            "source": "watch-double-pinch",
            "sentAt": PacketFixtures.fixedDate,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        recorder.recordWirePacket(
            "packets.wingman.double_pinch_plist",
            category: "WatchConnectivity Wire Size",
            description: "Trigger/Wingman double-pinch binary plist message payload",
            payloadBytes: 56,
            serializedBytes: plist.count,
            wireBytes: plist.count
        )
    }

    private static func measureActivityKitPayloads(into recorder: MetricRecorder) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let limit = 4_096

        struct ActivityEnvelope<Attributes: Encodable, State: Encodable>: Encodable {
            let attributes: Attributes
            let contentState: State
        }
        struct SchemeAttributes: Encodable { let urlScheme: String }
        struct BuildAttributesPayload: Encodable {
            let runKey: String
            let workspaceName: String
            let repository: String
            let branch: String
            let workflow: String
            let title: String
            let runID: Int
            let attempt: Int
        }
        struct CopilotAttributesPayload: Encodable { let sessionName: String }
        struct CopilotStatePayload: Encodable {
            let isConnected: Bool
            let title: String
            let updatedAt: Double
        }

        func recordActivity(_ key: String, description: String, bytes: Int) {
            recorder.record(
                key,
                value: Double(bytes),
                unit: "bytes",
                direction: .lowerIsBetter,
                suite: "packets",
                category: "ActivityKit 4KB Limit",
                description: description,
                details: [
                    "limit_bytes": .int(limit),
                    "utilization_pct": .double(roundMetric(Double(bytes) / Double(limit) * 100.0)),
                    "exceeds_4096_limit": .bool(bytes > limit),
                ]
            )
        }

        let typicalActions = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: "walkie"),
            contentState: PacketFixtures.sampleActionsSnapshot(runCount: 3).activityProjection
        ))
        recordActivity(
            "packets.activitykit.actions_typical",
            description: "Actions Dashboard Live Activity JSON size (typical ASCII, 3 runs)",
            bytes: typicalActions.count
        )

        func makeWorstActions(char: String) -> ActionsDashboardSnapshot {
            let runs = (0..<3).map { idx in
                ActionsDashboardRun(
                    workspaceName: String(repeating: char, count: 40),
                    repository: String(repeating: char, count: 80),
                    runID: 999_999_999 + idx,
                    attempt: 99,
                    branch: String(repeating: char, count: 60),
                    workflow: String(repeating: char, count: 80),
                    title: String(repeating: char, count: 80),
                    status: "in_progress",
                    conclusion: "action_required",
                    startedAt: PacketFixtures.fixedDate,
                    finishedAt: PacketFixtures.fixedDate + 300
                )
            }
            return ActionsDashboardSnapshot(updatedAt: PacketFixtures.fixedDate, runs: runs)
        }

        let worstActionsASCII = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: String(repeating: "a", count: 32)),
            contentState: makeWorstActions(char: "a").activityProjection
        ))
        recordActivity(
            "packets.activitykit.actions_worst_ascii",
            description: "Actions Dashboard Live Activity JSON size (max ASCII bounds, 3 runs)",
            bytes: worstActionsASCII.count
        )

        let zwjEmoji = "👨‍👩‍👧‍👦"

        let worstActionsUTF8 = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: String(repeating: "a", count: 32)),
            contentState: makeWorstActions(char: "🚀").activityProjection
        ))
        recordActivity(
            "packets.activitykit.actions_worst_utf8",
            description: "Actions Dashboard Live Activity JSON size (max 4-byte UTF-8 emoji bounds — tests 4,096 B overflow)",
            bytes: worstActionsUTF8.count
        )

        let worstActionsZWJ = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: String(repeating: "a", count: 32)),
            contentState: makeWorstActions(char: zwjEmoji).activityProjection
        ))
        recordActivity(
            "packets.activitykit.actions_worst_zwj",
            description: "Actions Dashboard Live Activity JSON size (max 25-byte ZWJ family emoji bounds — tests 4,096 B overflow)",
            bytes: worstActionsZWJ.count
        )

        func makeWorstUsage(char: String) -> UsageDashboardSnapshot {
            let providers = (0..<3).map { idx in
                UsageDashboardProviderSummary(
                    id: String(repeating: "p", count: 32) + "\(idx)",
                    name: String(repeating: char, count: 40),
                    estimatedCost: 9_999.99,
                    totalTokens: 999_999_999,
                    planName: String(repeating: char, count: 40),
                    plan: UsageDashboardUtilization(utilization: 0.99, resetAt: PacketFixtures.fixedDate, updatedAt: PacketFixtures.fixedDate),
                    windowName: String(repeating: char, count: 40),
                    window: UsageDashboardUtilization(utilization: 0.88, resetAt: PacketFixtures.fixedDate, updatedAt: PacketFixtures.fixedDate)
                )
            }
            return UsageDashboardSnapshot(
                updatedAt: PacketFixtures.fixedDate,
                estimatedCost: 9_999.99,
                totalTokens: 999_999_999,
                providers: providers
            )
        }

        let worstUsageUTF8 = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: "walkie"),
            contentState: makeWorstUsage(char: "🚀").activityProjection
        ))
        recordActivity(
            "packets.activitykit.usage_worst_utf8",
            description: "Usage Dashboard Live Activity JSON size (max 4-byte UTF-8 bounds)",
            bytes: worstUsageUTF8.count
        )

        let worstUsageZWJ = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: "walkie"),
            contentState: makeWorstUsage(char: zwjEmoji).activityProjection
        ))
        recordActivity(
            "packets.activitykit.usage_worst_zwj",
            description: "Usage Dashboard Live Activity JSON size (max 25-byte ZWJ family emoji bounds — tests 4,096 B overflow)",
            bytes: worstUsageZWJ.count
        )

        func makeWorstRunners(char: String) -> RunnersDashboardSnapshot {
            RunnersDashboardSnapshot(
                enterpriseID: "openblau",
                enterpriseName: String(repeating: char, count: 60),
                totalCount: 100,
                idleCount: 50,
                busyCount: 40,
                offlineCount: 10,
                runners: (0..<3).map {
                    RunnersDashboardRunner(
                        id: $0,
                        name: String(repeating: char, count: 48),
                        operatingSystem: String(repeating: char, count: 16),
                        status: String(repeating: char, count: 16),
                        busy: true
                    )
                },
                updatedAt: PacketFixtures.fixedDate
            )
        }

        let worstRunnersUTF8 = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: "walkie"),
            contentState: makeWorstRunners(char: "🚀").activityProjection
        ))
        recordActivity(
            "packets.activitykit.runners_worst_utf8",
            description: "Runners Dashboard Live Activity JSON size (max 4-byte UTF-8 bounds)",
            bytes: worstRunnersUTF8.count
        )

        let worstRunnersZWJ = try encoder.encode(ActivityEnvelope(
            attributes: SchemeAttributes(urlScheme: "walkie"),
            contentState: makeWorstRunners(char: zwjEmoji).activityProjection
        ))
        recordActivity(
            "packets.activitykit.runners_worst_zwj",
            description: "Runners Dashboard Live Activity JSON size (max 25-byte ZWJ family emoji bounds — tests 4,096 B overflow)",
            bytes: worstRunnersZWJ.count
        )

        let buildPayload = try encoder.encode(ActivityEnvelope(
            attributes: BuildAttributesPayload(
                runKey: "joeblau/made/123456789/1",
                workspaceName: String(repeating: "w", count: 100),
                repository: String(repeating: "r", count: 100),
                branch: String(repeating: "b", count: 200),
                workflow: String(repeating: "f", count: 120),
                title: String(repeating: "t", count: 200),
                runID: 123_456_789,
                attempt: 1
            ),
            contentState: BuildActivityState(
                status: "completed",
                conclusion: "success",
                startedAt: PacketFixtures.fixedDate,
                finishedAt: PacketFixtures.fixedDate + 180,
                checkedAt: PacketFixtures.fixedDate + 180
            )
        ))
        recordActivity(
            "packets.activitykit.build_worst_ascii",
            description: "Build Live Activity JSON size (max ASCII bounds)",
            bytes: buildPayload.count
        )

        let buildWorstUTF8 = try encoder.encode(ActivityEnvelope(
            attributes: BuildAttributesPayload(
                runKey: "joeblau/made/123456789/1",
                workspaceName: String(repeating: "🚀", count: 100),
                repository: String(repeating: "🚀", count: 100),
                branch: String(repeating: "🚀", count: 200),
                workflow: String(repeating: "🚀", count: 120),
                title: String(repeating: "🚀", count: 200),
                runID: 123_456_789,
                attempt: 1
            ),
            contentState: BuildActivityState(
                status: "completed",
                conclusion: "success",
                startedAt: PacketFixtures.fixedDate,
                finishedAt: PacketFixtures.fixedDate + 180,
                checkedAt: PacketFixtures.fixedDate + 180
            )
        ))
        recordActivity(
            "packets.activitykit.build_worst_utf8",
            description: "Build Live Activity JSON size (max 4-byte UTF-8 emoji bounds)",
            bytes: buildWorstUTF8.count
        )

        let copilotTypical = try encoder.encode(ActivityEnvelope(
            attributes: CopilotAttributesPayload(sessionName: "MacBook Pro — Pilot"),
            contentState: CopilotStatePayload(isConnected: true, title: "made · main", updatedAt: PacketFixtures.fixedDate)
        ))
        recordActivity(
            "packets.activitykit.copilot_typical",
            description: "Copilot Live Activity JSON size (typical; note sessionName/title currently uncapped)",
            bytes: copilotTypical.count
        )

        let worstCopilotTitle = String(repeating: "🚀", count: CopilotSync.maxDetailLength)
        let copilotWorstUTF8 = try encoder.encode(ActivityEnvelope(
            attributes: CopilotAttributesPayload(sessionName: worstCopilotTitle),
            contentState: CopilotStatePayload(isConnected: true, title: worstCopilotTitle, updatedAt: PacketFixtures.fixedDate)
        ))
        recordActivity(
            "packets.activitykit.copilot_worst_utf8",
            description: "Copilot Live Activity JSON size (512-char 4-byte UTF-8 title mirrored in sessionName & title — tests uncapped 4,096 B overflow)",
            bytes: copilotWorstUTF8.count
        )
    }
}
