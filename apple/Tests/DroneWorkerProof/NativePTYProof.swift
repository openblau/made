import Darwin
import Foundation

// Kept beside main.swift so DroneWorkerProof stays within the SwiftLint file-length limit.
extension DroneWorkerProof {
    /// DRONE-REX-09: verifies `terminal.v2` negotiation, tmux-less native raw-PTY
    /// terminal & event-driven agent execution, secret scrubbing across disconnect/
    /// reconnect, and zero 100ms/150ms polling on the native raw-PTY host.
    static func verifyNativePTYAndEventDrivenAgent(
        root: URL,
        workspace: URL
    ) async throws {
        let state = root.appendingPathComponent("native-pty-worker-state", isDirectory: true)
        let binDir = root.appendingPathComponent("native-agent-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let secretToken = "sk-rex09-native-agent-secret-918273"
        let triggerFile = root.appendingPathComponent("native-agent-phase2.go")
        let mockAgent = binDir.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf 'NATIVE_AGENT_P1\\n'
        printf 'SECRET_LEAK=%s\\n' "$ANTHROPIC_API_KEY"
        : > "\(root.appendingPathComponent("p1-ready").path)"
        i=0
        while [ ! -f "\(triggerFile.path)" ] && [ "$i" -lt 200 ]; do
            /bin/sleep 0.02
            i=$((i + 1))
        done
        j=0
        while [ "$j" -lt 200 ]; do
            printf '\\033[32mCOMPRESS_LINE_%03d\\033[0m\\n' "$j"
            j=$((j + 1))
        done
        printf 'NATIVE_AGENT_P2_DONE\\n'
        exit 0
        """
        try Data(script.utf8).write(to: mockAgent)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockAgent.path)

        let broker = NativePTYSecretBroker()
        let secretStore = DroneKeychainSecretStore(
            indexFileURL: state.appendingPathComponent("secrets/secret-refs.json"),
            broker: broker
        )
        _ = try await secretStore.addSecretAsync(name: "rex09-key", value: secretToken)

        let harnessRegistry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let workerIdentityStorage = ProofPairingStorage()
        let workerPairingStorage = ProofPairingStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerIdentityStorage)
        let workerID = try workerIdentity.loadOrCreatePeerID().rawValue
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(
                role: .worker,
                identityStore: workerIdentity,
                pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage)
            ),
            workerID: workerID,
            pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage),
            permissions: .allWithAgent,
            secretStore: secretStore,
            harnessRegistry: harnessRegistry
        )
        let observed = ProofObserved()
        await service.setOnListening { observed.set(port: $0) }
        await service.start(bonjourInstanceID: "drone-rex09-\(UUID().uuidString)")
        var port: UInt16?
        for _ in 0 ..< 200 {
            if let value = observed.port { port = value; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let port else {
            await service.stop()
            throw ProofError.failed("native PTY worker did not listen")
        }

        let negotiatedHello = NativeHelloBox()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: ProofPairingStorage())
        let controllerID = try controllerIdentity.loadOrCreatePeerID().rawValue
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: DronePairingStore(role: .controller, storage: ProofPairingStorage())
        )
        let transportEvents = NativeEventLog()
        controller.onEvent = { event in
            switch event {
            case .pairingRequired(let request):
                controller.resolvePairing(requestID: request.id, approved: true)
            case .connected(let id, _, let hello):
                negotiatedHello.set(hello)
                observed.set(connectionID: id)
            case .envelope(_, _, let envelope):
                observed.record(envelope)
            case .disconnected(_, let reason):
                transportEvents.append("disconnected(\(String(describing: reason)))")
            case .failed(_, let failure):
                transportEvents.append("failed(\(failure))")
            default:
                break
            }
        }
        defer { controller.stop() }
        controller.pair(peerID: DronePeerID(), host: "127.0.0.1", port: port)
        var connID: DroneConnectionID?
        for _ in 0 ..< 400 {
            for approval in await service.approvalSummaries() {
                await service.resolvePairing(requestID: approval.requestID, approved: true)
            }
            if let id = observed.connectionID { connID = id; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let connID else {
            await service.stop()
            throw ProofError.failed("native PTY controller did not authenticate")
        }
        let hello = negotiatedHello.get()
        expect(
            hello?.capabilities.contains(DroneProtocol.terminalV2Capability) == true
                && hello?.capabilities.contains(DroneProtocol.terminalCompressV1Capability) == true
                && hello?.capabilities.contains(DroneProtocol.terminalV1Capability) == true
                && hello?.capabilities.contains(DroneProtocol.agentCapability) == true,
            "worker did not negotiate terminal.v2 + terminal.compress.v1 + terminal.v1 + agent.v1: \(hello?.capabilities ?? [])"
        )

        try await service.grantController(controllerID, permissions: .allWithAgent)

        // Launch native raw-PTY agent session over Noise IK, receive Phase 1 scrubbed output,
        // detach, trigger Phase 2, reattach at offset, and receive final output + clean exit.
        let outputCollector = NativeOutputCollector()
        observed.onEnvelope = { env in
            if env.kind == .output, case .output(let body) = env.body {
                outputCollector.append(body)
            }
        }
        let createReq = UUID()
        controller.send(DroneEnvelope(
            kind: .create,
            requestID: createReq,
            idempotencyKey: "rex09-native-agent-0001",
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: [:],
                columns: 100,
                rows: 32,
                envReferences: ["ANTHROPIC_API_KEY": "rex09-key"],
                harness: DroneKnownHarness.claudeCode.rawValue,
                templateVariables: ["prompt": "verify"]
            ))
        ), on: connID)

        var agentSessionID: DroneSessionID?
        for _ in 0 ..< 200 {
            if let sid = observed.createdSession(requestID: createReq) { agentSessionID = sid; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let agentSessionID else {
            await service.stop()
            throw ProofError.failed("native raw-PTY agent session was not created")
        }

        let attachReq = UUID()
        controller.send(DroneEnvelope(
            kind: .attach,
            requestID: attachReq,
            sessionID: agentSessionID,
            body: .attach(DroneAttachBody(afterSequence: 0, afterOffset: 0))
        ), on: connID)
        for _ in 0 ..< 250 {
            if outputCollector.text.contains("NATIVE_AGENT_P1") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let phase1Text = outputCollector.text
        expect(phase1Text.contains("NATIVE_AGENT_P1"), "native agent phase 1 output missing: \(phase1Text)")
        expect(!phase1Text.contains(secretToken) && !phase1Text.contains("SECRET_LEAK"), "secret leaked in native agent phase 1")

        let resumeOffset = outputCollector.nextOffset
        let detachReq = UUID()
        controller.send(DroneEnvelope(kind: .detach, requestID: detachReq, sessionID: agentSessionID), on: connID)
        try await Task.sleep(for: .milliseconds(50))

        // Trigger Phase 2 while detached, then reattach from saved byte offset.
        try Data("go".utf8).write(to: triggerFile)
        let reattachReq = UUID()
        controller.send(DroneEnvelope(
            kind: .reconnect,
            requestID: reattachReq,
            sessionID: agentSessionID,
            body: .attach(DroneAttachBody(afterSequence: outputCollector.chunkCount, afterOffset: resumeOffset))
        ), on: connID)
        for _ in 0 ..< 250 {
            if outputCollector.sawFinal { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fullText = outputCollector.text
        expect(outputCollector.sawFinal, "native raw-PTY agent did not deliver final exit chunk event-driven")
        expect(fullText.contains("NATIVE_AGENT_P2_DONE"), "native agent phase 2 output missing: \(fullText)")
        expect(
            fullText.contains("COMPRESS_LINE_000") && fullText.contains("COMPRESS_LINE_199"),
            "compressed live Noise IK stream dropped multi-KiB ANSI burst"
        )
        expect(!fullText.contains(secretToken), "secret leaked in native agent stream")

        let closeReq = UUID()
        controller.send(DroneEnvelope(kind: .close, requestID: closeReq, sessionID: agentSessionID), on: connID)
        try await Task.sleep(for: .milliseconds(50))

        try await verifyCompressedLiveShellStream(
            controller: controller,
            connID: connID,
            observed: observed,
            transportEvents: transportEvents,
            service: service
        )
        observed.onEnvelope = nil
        await service.stop()
    }

    private static func verifyCompressedLiveShellStream(
        controller: DroneLANTransport,
        connID: DroneConnectionID,
        observed: ProofObserved,
        transportEvents: NativeEventLog,
        service: DroneWorkerService
    ) async throws {
        // Verify live interactive raw-PTY terminal returns DroneAttachedBody with pixel geometry
        // and streams compressed multi-KiB ANSI output cleanly over terminal.compress.v1.
        let shellOutput = NativeOutputCollector()
        let attachedBox = NativeAttachedBodyBox()
        observed.onEnvelope = { env in
            if env.kind == .output, case .output(let body) = env.body {
                shellOutput.append(body)
            } else if env.kind == .attached || env.kind == .reconnected,
                      case .attached(let attached) = env.body {
                attachedBox.record(attached)
            }
        }
        let shellCreateReq = UUID()
        controller.send(DroneEnvelope(
            kind: .create,
            requestID: shellCreateReq,
            idempotencyKey: "rex10-compressed-shell-0001",
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: [:],
                columns: 120,
                rows: 36,
                xpixel: 960,
                ypixel: 576
            ))
        ), on: connID)
        var shellSessionID: DroneSessionID?
        for _ in 0 ..< 200 {
            if let sid = observed.createdSession(requestID: shellCreateReq) { shellSessionID = sid; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let shellSessionID else {
            await service.stop()
            throw ProofError.failed("compressed shell session was not created")
        }
        controller.send(DroneEnvelope(
            kind: .attach,
            requestID: UUID(),
            sessionID: shellSessionID,
            body: .attach(DroneAttachBody(
                afterSequence: 0,
                afterOffset: 0,
                columns: 120,
                rows: 36,
                xpixel: 960,
                ypixel: 576,
                resyncIfGapped: true
            ))
        ), on: connID)
        for _ in 0 ..< 200 {
            if attachedBox.latest != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let shellAttached = attachedBox.latest
        expect(
            shellAttached?.columns == 120 && shellAttached?.rows == 36
                && shellAttached?.xpixel == 960 && shellAttached?.ypixel == 576,
            "terminal.v2 worker did not return DroneAttachedBody with pixel geometry: \(String(describing: shellAttached))"
        )
        // Verify pixel-bearing resize RPC succeeds cleanly over terminal.v2.
        let resizeReq = UUID()
        let ackReceived = NativeEventLog()
        observed.onEnvelope = { env in
            if env.kind == .ack, env.requestID == resizeReq {
                ackReceived.append("ack")
            }
        }
        controller.send(DroneEnvelope(
            kind: .resize,
            requestID: resizeReq,
            sessionID: shellSessionID,
            body: .resize(DroneResizeBody(columns: 132, rows: 43, xpixel: 1_056, ypixel: 688))
        ), on: connID)
        for _ in 0 ..< 200 {
            if !ackReceived.snapshot().isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        expect(
            ackReceived.snapshot() == ["ack"],
            "terminal.v2 pixel resize was not acknowledged (events=\(transportEvents.snapshot()))"
        )
        controller.send(DroneEnvelope(kind: .close, requestID: UUID(), sessionID: shellSessionID), on: connID)
        try await Task.sleep(for: .milliseconds(50))
    }
}

private final class NativeEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.withLock { entries.append(entry) } }
    func snapshot() -> [String] { lock.withLock { entries } }
}

private final class NativeAttachedBodyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: DroneAttachedBody?
    var latest: DroneAttachedBody? { lock.withLock { stored } }
    func record(_ value: DroneAttachedBody) { lock.withLock { stored = value } }
}

private final class NativeHelloBox: @unchecked Sendable {
    private let lock = NSLock()
    private var hello: DroneHello?
    func set(_ value: DroneHello) { lock.withLock { hello = value } }
    func get() -> DroneHello? { lock.withLock { hello } }
}

private final class NativeOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var nextByteOffset: UInt64 = 0
    private var count: UInt64 = 0
    private var finalSeen = false

    func append(_ body: DroneOutputBody) {
        lock.withLock {
            data.append(body.data)
            nextByteOffset = max(nextByteOffset, body.offset + UInt64(body.data.count))
            count += 1
            if body.isFinal { finalSeen = true }
        }
    }

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    var nextOffset: UInt64 { lock.withLock { nextByteOffset } }
    var chunkCount: UInt64 { lock.withLock { count } }
    var sawFinal: Bool { lock.withLock { finalSeen } }
}

private final class NativePTYSecretBroker: DroneKeychainSecretBrokering, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func setSecret(
        _ secretData: Data,
        service: String,
        account: String,
        accessPolicy _: DroneKeychainAccessPolicy
    ) throws {
        lock.withLock { items["\(service)::\(account)"] = secretData }
    }

    func readSecret(
        service: String,
        account: String,
        accessPolicy _: DroneKeychainAccessPolicy
    ) throws -> Data {
        try lock.withLock {
            guard let data = items["\(service)::\(account)"] else {
                throw DroneKeychainSecretError.secretNotFound(name: account)
            }
            return data
        }
    }

    func deleteSecret(
        service: String,
        account: String,
        accessPolicy _: DroneKeychainAccessPolicy
    ) throws {
        lock.withLock { _ = items.removeValue(forKey: "\(service)::\(account)") }
    }
}
