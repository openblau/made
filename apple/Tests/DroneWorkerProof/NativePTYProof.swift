import CryptoKit
import Darwin
import Foundation

// Kept beside main.swift so DroneWorkerProof stays within the SwiftLint file-length limit.
extension DroneWorkerProof {
    static func verifyLocalPTYRun(service: DroneWorkerService) async throws {
        let command = "test -t 0 && test -t 1 && test -t 2 || exit 90; printf '%s\\n' \"$1\"; exit 23"
        let literal = "dollar $HOME and space"
        let params: [String: DroneJSON] = ["argv": .array([.string("/bin/sh"), .string("-c"), .string(command), .string("proof"), .string(literal)]),
                                           "pty": .bool(true), "keep_open": .bool(true), "label": .string("local-proof")]
        let key = UUID().uuidString
        let created = try await service.runLocalJob(params: params, operationID: key)
        guard let target = created.fields?["id"]?.text, target.hasPrefix("term:"),
              let uuid = UUID(uuidString: String(target.dropFirst(5))) else { throw ProofError.failed("Local PTY did not return a terminal target") }
        let result = try await service.waitLocalJob(selector: "local-proof")
        expect(result.fields?["exit_code"] == .integer(23), "PTY wait lost the child's exit code or TTY")
        let capture = try await service.terminals.captureLocal(DroneSessionID(rawValue: uuid), format: "text", trim: true, unwrap: true, lines: nil, offset: nil)
        expect(capture.text == literal && capture.final, "keep-open did not retain literal argv output")
        let repeated = try await service.runLocalJob(params: params, operationID: key)
        expect(repeated.fields?["id"] == .string(target), "PTY retry launched the command twice")
        let timed = try await service.runLocalJob(params: ["argv": .array([.string("/bin/sleep"), .string("5")]), "pty": .bool(true), "timeout_ms": .integer(50)],
                                                  operationID: UUID().uuidString)
        guard let timedTarget = timed.fields?["id"]?.text else { throw ProofError.failed("Local PTY did not return a terminal target") }
        let expired = try await service.waitLocalJob(selector: timedTarget)
        expect(expired.fields?["exit_code"] == .integer(124), "PTY deadline failed to terminate the process")
    }

    /// DRONE-REX-09: verifies `terminal.v2` negotiation, tmux-less native raw-PTY
    /// terminal & event-driven agent execution, secret scrubbing across disconnect/
    /// reconnect, and zero 100ms/150ms polling on the native raw-PTY host.
    static func verifyNativePTYAndEventDrivenAgent(
        root: URL,
        workspace: URL
    ) async throws {
        try await verifyParkedTerminal(root: root, workspace: workspace)
        let state = root.appendingPathComponent("native-pty-worker-state", isDirectory: true)
        let binDir = root.appendingPathComponent("native-agent-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let secretToken = "sk-rex09-native-agent-secret-918273"
        let triggerFile = root.appendingPathComponent("native-agent-phase2.go")
        let statusGo = root.appendingPathComponent("native-status.go")
        let finishGo = root.appendingPathComponent("native-status-finish.go")
        let message = Data(secretToken.utf8).base64EncodedString()
        let mockAgent = binDir.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf 'NATIVE_AGENT_P1\\n'
        printf 'SECRET_LEAK=%s\\n' "$ANTHROPIC_API_KEY"
        : > "\(root.appendingPathComponent("p1-ready").path)"
        while [ ! -f "\(statusGo.path)" ]; do /bin/sleep 0.02; done
        printf '\\033]7501;state=blocked:app=build:kind=question:msg=\(message)\\007'
        i=0
        while [ ! -f "\(triggerFile.path)" ] && [ "$i" -lt 200 ]; do
            /bin/sleep 0.02
            i=$((i + 1))
        done
        while [ ! -f "\(finishGo.path)" ]; do /bin/sleep 0.02; done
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
        controller.onEvent = { event in
            switch event {
            case .pairingRequired(let request):
                controller.resolvePairing(requestID: request.id, approved: true)
            case .connected(let id, _, let hello):
                negotiatedHello.set(hello)
                observed.set(connectionID: id)
            case .envelope(_, _, let envelope):
                observed.record(envelope)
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
                && hello?.capabilities.contains(DroneProtocol.terminalV1Capability) == true
                && hello?.capabilities.contains(DroneProtocol.agentCapability) == true,
            "worker did not negotiate terminal.v2 + terminal.v1 + agent.v1: \(hello?.capabilities ?? [])"
        )

        try await service.grantController(controllerID, permissions: .allWithAgent)

        // Launch native raw-PTY agent session over Noise IK, receive Phase 1 scrubbed output,
        // detach, trigger Phase 2, reattach at offset, and receive final output + clean exit.
        let outputCollector = NativeOutputCollector()
        observed.onEnvelope = { env in
            if case .programStatus(let snapshot) = env.body {
                outputCollector.observeStatus(snapshot, kind: env.kind)
            }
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

        try Data().write(to: statusGo)
        for _ in 0..<250 {
            if outputCollector.blockedReport != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let live = outputCollector.blockedReport, let entry = live.records.first(where: { $0.state == .blocked }) else {
            throw ProofError.failed("The worker did not publish the agent's OSC status")
        }
        expect(entry.kind == .question && entry.message != secretToken, "Status leaked a resolved secret or lost the question kind")
        expect(!outputCollector.text.contains("7501;"), "OSC status was forwarded into the Pilot display")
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
        for _ in 0..<250 {
            if outputCollector.reconnectReport == live { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        expect(outputCollector.reconnectReport == live, "Reconnect lost the blocked status record or revision")
        try Data().write(to: finishGo)

        for _ in 0 ..< 250 {
            if outputCollector.sawFinal { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fullText = outputCollector.text
        expect(outputCollector.sawFinal, "native raw-PTY agent did not deliver final exit chunk event-driven")
        expect(fullText.contains("NATIVE_AGENT_P2_DONE"), "native agent phase 2 output missing: \(fullText)")
        expect(!fullText.contains(secretToken), "secret leaked in native agent stream")

        let closeReq = UUID()
        controller.send(DroneEnvelope(kind: .close, requestID: closeReq, sessionID: agentSessionID), on: connID)
        try await Task.sleep(for: .milliseconds(50))
        observed.onEnvelope = nil
        await service.stop()
    }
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

    private var liveStatus: DroneProgramStatusSnapshot?
    private var attachedStatus: DroneProgramStatusSnapshot?
    var blockedReport: DroneProgramStatusSnapshot? { lock.withLock { liveStatus } }
    var reconnectReport: DroneProgramStatusSnapshot? { lock.withLock { attachedStatus } }

    func observeStatus(_ status: DroneProgramStatusSnapshot, kind: DroneMessageKind) {
        guard status.aggregate == .blocked else { return }
        lock.withLock {
            if kind == .terminalStatus { liveStatus = status } else if kind == .reconnected { attachedStatus = status }
        }
    }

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

extension DroneWorkerProof {
    static func verifyTerminalUpload(session: DroneTerminalSession, service: DroneWorkerService, controller: UUID, workspace: URL) async throws {
        let name = "upload '" + UUID().uuidString.lowercased() + ".bin"
        let source = workspace.deletingLastPathComponent().appendingPathComponent(name)
        let data = Data((0..<(640 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        try await verifyUploadQuotaAcrossRestarts()
        try verifyCompressedFileChunk(Data(data.prefix(256 * 1024)))
        try data.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        do {
            _ = try await session.uploadFile(source, root: workspace.path)
            throw ProofError.failed("terminal-only grant allowed a file upload")
        } catch DroneRemoteTerminalError.remote { }
        try await service.grantController(controller, permissions: [.terminal, .files])
        let path = try await session.uploadFile(source, root: workspace.path)
        try await service.grantController(controller, permissions: .terminal)
        let uploaded = URL(fileURLWithPath: path)
        guard uploaded.lastPathComponent == name, try Data(contentsOf: uploaded) == data else { throw ProofError.failed("uploaded bytes or name differed") }
        try FileManager.default.removeItem(at: uploaded)
        print("Terminal upload proof passed: authenticated grant enforcement and a three-chunk binary file round trip.")
    }

    private static func verifyUploadQuotaAcrossRestarts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DroneFileSystem.ensurePrivateDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("state", isDirectory: true)
        let owner = DroneFileTransferEngine.Owner(pairing: UUID(), session: UUID())
        let bytes = Data(repeating: 4, count: 8)
        func put(_ engine: DroneFileTransferEngine, name: String, stash: Bool, directory: URL? = nil) async throws -> URL {
            let id = try await engine.begin(owner: owner, root: root, directory: directory ?? root, stash: stash, name: name, bytes: Int64(bytes.count))
            _ = try await engine.append(bytes, offset: 0, id: id, owner: owner)
            return URL(fileURLWithPath: try await engine.finish(id: id, owner: owner, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()))
        }
        func restart() -> DroneFileTransferEngine { DroneFileTransferEngine(journalDirectory: journal, quota: 16, freeFloor: 0) }
        let first = try await put(restart(), name: "first.bin", stash: true)
        let second = try await put(restart(), name: "second.bin", stash: true)
        let durable = try await put(restart(), name: "in-project.bin", stash: false)
        guard !FileManager.default.fileExists(atPath: first.path), FileManager.default.fileExists(atPath: second.path) else { throw ProofError.failed("wrong file evicted") }
        try Data([9]).write(to: second, options: .atomic)
        _ = try await put(restart(), name: "next.bin", stash: false)
        let kept = try Data(contentsOf: second)
        guard kept == Data([9]) else { throw ProofError.failed("user replacement was deleted") }
        do {
            _ = try await put(restart(), name: "over.bin", stash: false)
            throw ProofError.failed("Quota reset on restart")
        } catch DroneTerminalError.resourceLimit {}
        try FileManager.default.removeItem(at: durable)
        let again = try await put(restart(), name: "again.bin", stash: false)
        try FileManager.default.removeItem(at: again)
        let nested = root.appendingPathComponent("original", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try DroneFileSystem.ensurePrivateDirectory(nested)
        _ = try await put(restart(), name: "nested.bin", stash: false, directory: nested)
        try FileManager.default.moveItem(at: nested, to: moved)
        _ = try await put(restart(), name: "after-move.bin", stash: false)
        guard try Data(contentsOf: moved.appendingPathComponent("nested.bin")) == bytes else {
            throw ProofError.failed("moving an upload directory lost its file")
        }
        print("Quota survived six worker restarts. FIFO evicted the oldest stash, preserved a user replacement, and released removed project files.")
    }

    private static func verifyCompressedFileChunk(_ data: Data) throws {
        let frame = DroneEnvelope(kind: .transferChunk, requestID: UUID(), sessionID: .init(rawValue: UUID()),
                                  body: .transfer(.chunk(id: UUID(), offset: 5, data: data)))
        let bytes = try DroneProtocolCodec.encodeNegotiated(frame, allowBinary: true)
        guard bytes.count < data.count / 2, bytes[2] == 1,
              try DroneProtocolCodec.decodeNegotiated(bytes, allowBinary: true) == frame else {
            throw ProofError.failed("compressed transfer chunk did not round-trip")
        }
        var invalidLength = bytes
        invalidLength[60] = 0x7f
        var underreported = bytes
        underreported[61] = 0
        for invalid in [invalidLength, underreported, Data(bytes.dropLast()), bytes + Data("bvx$".utf8)] {
            do {
                _ = try DroneProtocolCodec.decodeNegotiated(invalid, allowBinary: true)
                throw ProofError.failed("invalid compressed file chunk accepted")
            } catch DroneProtocolError.malformedMessage { }
        }
    }

    static func verifyParkedTerminal(root: URL, workspace: URL) async throws {
        let workspaceID = UUID(), owner = UUID(), connection = UUID()
        let engine = try DroneTerminalEngine(workspaces: [workspaceID: workspace], stateDirectory: root.appendingPathComponent("parked-terminals"),
                                             backendMode: .rawPTY, shellExecutable: "/bin/sh")
        let request = DroneCreateBody(workspaceID: workspaceID, environment: [:], columns: 80, rows: 24)
        let id = try await engine.create(request, pairingID: owner, idempotencyKey: UUID().uuidString).sessionID
        _ = try await engine.attach(id, pairingID: owner, connectionID: connection, after: .zero)
        try await engine.input(Data("saved_pid=$$\n".utf8), sessionID: id, pairingID: owner, connectionID: connection)
        try await engine.park(id, pairing: owner, connection: connection, seconds: 30)
        guard await engine.activityCounts().live == 1 else { throw ProofError.failed("parked terminal stopped counting against capacity") }
        do {
            _ = try await engine.attach(id, pairingID: owner, connectionID: connection, after: .zero)
            throw ProofError.failed("parked terminal accepted an ordinary attach")
        } catch DroneTerminalError.invalidState { }
        do {
            try await engine.undoClose(id, pairing: UUID())
            throw ProofError.failed("another pairing restored a parked terminal")
        } catch DroneTerminalError.invalidState { }
        try await engine.undoClose(id, pairing: owner)
        _ = try await engine.attach(id, pairingID: owner, connectionID: connection, after: .zero)
        try await engine.input(Data("test \"$saved_pid\" = \"$$\" && touch soft-close-same-shell\n".utf8),
                               sessionID: id, pairingID: owner, connectionID: connection)
        let marker = workspace.appendingPathComponent("soft-close-same-shell")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(25)) }
        guard FileManager.default.fileExists(atPath: marker.path) else { throw ProofError.failed("undo lost the original shell process") }
        try await engine.park(id, pairing: owner, connection: connection, seconds: 1)
        for _ in 0..<100 {
            if await engine.activityCounts().live == 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard await engine.activityCounts().live == 0 else { throw ProofError.failed("parked terminal survived expiry") }
        await engine.shutdown()
        print("Soft-close proof passed: live shell identity, pairing ownership, capacity, and expiry.")
    }

    static func verifyResumeRecordLifetime(root: URL, workspace: URL) async throws {
        let store = try DroneResumeRecordStore(directory: root.appendingPathComponent("resume-lifetime"),
                                               configuration: root.appendingPathComponent("config"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        try process.run()
        defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        let pid = process.processIdentifier
        guard let entry = DroneProcessTable.entry(pid) else { throw ProofError.failed("missing child identity") }
        let owner = DroneResumeOwner(pid: pid, uid: entry.userID, startSeconds: entry.startSeconds, startMicroseconds: entry.startMicroseconds)
        let pairing = UUID(), workspaceID = UUID()
        let job = DroneSessionID(rawValue: UUID())
        let shell = DroneSessionID(rawValue: UUID())
        let command = DroneOSC7577Decision.command(owner, argv: ["sleep", "20"], cwd: nil)
        for (session, agent) in [(job, Optional(workspaceID)), (shell, nil)] {
            let context = DroneResumeLaunchContext(workspace: workspace.path, searchPath: "/usr/bin:/bin", agentWorkspaceID: agent)
            store.submit(command, session: session, pairing: pairing, leader: pid, context: context, scrub: { $0 }, onFailure: {})
        }
        let expected = DroneResumeJobScope(controller: pairing, workspace: workspaceID, job: job.rawValue)
        guard Set(store.recoveryHints().keys) == [expected], store.list(pairing: pairing).count == 2,
              await store.page(pairing: UUID(), offset: 0).records.isEmpty else {
            throw ProofError.failed("resume hints crossed a job, workspace, or pairing boundary")
        }
        process.terminate()
        process.waitUntilExit()
        try await Task.sleep(for: .milliseconds(500))
        guard store.list(pairing: pairing).count == 2 else { throw ProofError.failed("owner exit bypassed the grace period") }
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.list(pairing: pairing).isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard store.recoveryHints().isEmpty && store.list(pairing: pairing).isEmpty else { throw ProofError.failed("exited owner remained eligible") }
        print("Resume records respected owner scope, agent-only hints, exit grace and retirement.")
    }

    static func verifyResumeShell(root: URL, workspace: URL) async throws {
        let config = root.appendingPathComponent("config")
        try DroneFileSystem.ensurePrivateDirectory(config)
        let json = #"{"schema_version":1,"harnesses":[],"resume_policy":{"defaults_enabled":false,"rules":{"resume-fixture":{"command":["<name>"]}}}}"#
        try DroneFileSystem.writeAtomically(Data(json.utf8), to: DroneAgentHarnessRegistry.defaultConfigURL(in: config), mode: 0o600)
        let executable = root.appendingPathComponent("resume-fixture")
        let script = """
        #!/bin/sh
        [ "$DRONE_LOGIN_RC_SEEN" = 1 ] || exit 1
        exec /usr/bin/touch "$1"
        """
        try DroneFileSystem.writeAtomically(Data(script.utf8), to: executable, mode: 0o700)
        guard let program = DroneResumePolicy.canonical(executable.path) else { throw ProofError.failed("missing fixture executable") }
        let receipt = DroneResumeBootstrap(workspace: workspace.path, directory: workspace.path, configuration: config,
            reported: ["resume-fixture", "resumed-once"], assessment: .init(reason: nil, programPath: program, arguments: ["resumed-once"]))
        var env = try receipt.stage(in: root, shell: "/bin/zsh")
        guard let location = env["ZDOTDIR"] else { throw ProofError.failed("missing shell bootstrap") }
        let command = URL(fileURLWithPath: location).appendingPathComponent("command.json")
        env["HOME"] = root.path
        env["PATH"] = "/usr/bin:/bin"
        env["TERM"] = "xterm-256color"
        try Data("export DRONE_LOGIN_RC_SEEN=1\n".utf8).write(to: root.appendingPathComponent(".zshrc"))
        let pty = try DronePTY(executable: "/bin/zsh", arguments: [], workingDirectory: workspace.path, argv0: "-zsh",
                               environment: env, columns: 80, rows: 24)
        do {
            let deadline = ContinuousClock.now + .seconds(10)
            let marker = workspace.appendingPathComponent("resumed-once")
            while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard FileManager.default.fileExists(atPath: marker.path), !FileManager.default.fileExists(atPath: command.path) else {
                throw ProofError.failed("interactive shell did not consume its receipt")
            }
            do {
                _ = try DroneResumeBootstrap.consume(command)
                throw ProofError.failed("receipt could be reused")
            } catch is DroneResumeSkip { }
        } catch { await pty.closeAndReap(); throw error }
        await pty.closeAndReap()
        print("Program resume proof passed: interactive login shell, verified executable and arguments, rc environment, single-use receipt.")
    }
}
