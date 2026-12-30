import Darwin
import Foundation
import Network
import Testing

@Suite("Drone Port Discovery & Forwarding")
struct DronePortForwardTests {
    // MARK: - Native child-process port discovery (proc_listchildpids + proc_pidinfo)

    @Test func discoversLoopbackIPv4AndIPv6ListenersWithoutLsofAndRejectsStaleBirthStamp() async throws {
        let ipv4 = try startChildLoopbackServer(ipv6: false)
        defer { ipv4.terminate(); ipv4.waitUntilExit() }
        let ipv6 = try startChildLoopbackServer(ipv6: true)
        defer { ipv6.terminate(); ipv6.waitUntilExit() }

        let sessionID = UUID()
        let root4 = try #require(DronePortDiscovery.identify(ipv4.processIdentifier))
        let listeners4 = try await pollListeners(root: root4, session: sessionID, expectedPort: ipv4.port)
        let match4 = try #require(listeners4.first { $0.port == ipv4.port })
        #expect(match4.sessionID == sessionID)
        #expect(match4.bindFamily == "ipv4")
        #expect(match4.pid == ipv4.processIdentifier)
        #expect(!match4.processName.isEmpty)

        // Same PID with altered birth stamp must be rejected fail-closed.
        let forgedRoot = DronePortDiscovery.ProcessIdentity(
            pid: root4.pid, parent: root4.parent, seconds: root4.seconds &+ 1, microseconds: root4.microseconds
        )
        #expect(DronePortDiscovery.listeners(root: forgedRoot, session: sessionID).isEmpty)
        #expect(!DronePortDiscovery.contains(forgedRoot, beneath: root4))
        #expect(DronePortDiscovery.contains(root4, beneath: root4))

        let root6 = try #require(DronePortDiscovery.identify(ipv6.processIdentifier))
        let listeners6 = try await pollListeners(root: root6, session: sessionID, expectedPort: ipv6.port)
        let match6 = try #require(listeners6.first { $0.port == ipv6.port })
        #expect(match6.sessionID == sessionID)
        #expect(match6.bindFamily == "ipv6")
        #expect(match6.pid == ipv6.processIdentifier)
    }

    // MARK: - DroneForwardSocket + DronePipeEngine relay, caps, and revocation

    @Test func relaysLoopbackTCPAndPropagatesFarSideEOFImmediately() async throws {
        let server = try LoopbackEchoServer(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))
        defer { server.stop() }
        let port = try await server.waitUntilReady()

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("forward-pipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = DronePipeEngine(directory: dir)
        let controller = UUID()
        let connection = UUID()
        let session = UUID()
        let target = DroneSessionPort(sessionID: session, port: port, bindFamily: "ipv4", pid: getpid(), processName: "test")
        let socket = try DroneForwardSocket(port: port, ipv6: false)
        try await socket.connect()
        let streamID = try await engine.openForward(socket, listener: target, owner: controller, generation: connection)

        let collector = ForwardOutputCollector()
        try await engine.handle(
            DroneEnvelope(kind: .attach, requestID: UUID(), sessionID: streamID, body: .attach(DroneTerminalCursor.zero.attachBody)),
            controllerID: controller, connectionID: connection
        ) { reply in
            if case .output(let chunk) = reply.body { collector.append(chunk) }
        }
        let request = Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        try await engine.handle(
            DroneEnvelope(kind: .input, requestID: UUID(), sessionID: streamID, body: .input(DroneInputBody(data: request, offset: 0))),
            controllerID: controller, connectionID: connection
        ) { _ in }
        try await engine.handle(
            DroneEnvelope(kind: .input, requestID: UUID(), sessionID: streamID, body: .input(DroneInputBody(data: Data(), offset: UInt64(request.count), isFinal: true))),
            controllerID: controller, connectionID: connection
        ) { _ in }

        for _ in 0..<200 where !collector.isFinal {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(collector.isFinal)
        #expect(String(decoding: collector.data, as: UTF8.self).contains("200 OK"))
        await engine.closeAll(controllerID: controller)
        #expect(await engine.forwardCount(owner: controller) == 0)
    }

    @Test func enforcesPerControllerListenerAndStreamCapsAndRevocationCleanup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("forward-caps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = DronePipeEngine(directory: dir)
        let controller = UUID()
        let connection = UUID()
        let session = UUID()

        // Open 16 distinct listeners (cap = 16).
        for index in 0..<16 {
            let port = UInt16(30_000 + index)
            let listener = DroneSessionPort(sessionID: session, port: port, bindFamily: "ipv4", pid: 42, processName: "srv")
            _ = try await engine.openForward(try DroneForwardSocket(port: port, ipv6: false), listener: listener, owner: controller, generation: connection)
        }
        // 17th distinct listener must fail with resourceLimit.
        let seventeenth = DroneSessionPort(sessionID: session, port: 30_016, bindFamily: "ipv4", pid: 42, processName: "srv")
        await #expect(throws: DroneTerminalError.resourceLimit) {
            _ = try await engine.openForward(try DroneForwardSocket(port: 30_016, ipv6: false), listener: seventeenth, owner: controller, generation: connection)
        }

        // Additional streams on an existing listener succeed up to 64 total streams.
        let existing = DroneSessionPort(sessionID: session, port: 30_000, bindFamily: "ipv4", pid: 42, processName: "srv")
        for _ in 16..<64 {
            _ = try await engine.openForward(try DroneForwardSocket(port: 30_000, ipv6: false), listener: existing, owner: controller, generation: connection)
        }
        #expect(await engine.forwardCount(owner: controller) == 64)

        // 65th stream must fail with resourceLimit.
        await #expect(throws: DroneTerminalError.resourceLimit) {
            _ = try await engine.openForward(try DroneForwardSocket(port: 30_000, ipv6: false), listener: existing, owner: controller, generation: connection)
        }

        // Disconnect / revocation cleans up synchronously.
        await engine.disconnect(connection)
        #expect(await engine.forwardCount(owner: controller) == 0)
    }

    // MARK: - $BROWSER=drone-open URL validation, OAuth callback parsing, and redaction

    @Test(arguments: [
        "file:///etc/passwd",
        "file:///Applications/Calculator.app",
        "javascript:alert(1)",
        "data:text/html,<script>alert(1)</script>",
        "ssh://user@host",
        "blau://open",
        "itms-services://?action=download",
        "http://user:pass@localhost:3000/",
        "https://example.com\\@evil.com",
        "http://localhost:3000/\u{0007}bell",
        "http://localhost:3000/has space",
        "http:///no-host",
        "",
    ])
    func rejectsDisallowedAndMalformedBrowserURLs(_ raw: String) {
        #expect(DroneBrowserURL.web(raw) == nil)
    }

    @Test func acceptsValidWebURLsDetectsOAuthCallbacksAndRedactsSecrets() throws {
        let direct = try #require(DroneBrowserURL.web("http://localhost:5173/dashboard?token=secret-123#frag"))
        #expect(DroneBrowserURL.redactedSummary(direct) == "http://localhost:5173")
        #expect(!DroneBrowserURL.redactedSummary(direct).contains("secret-123"))
        #expect(!DroneBrowserURL.redactedSummary(direct).contains("dashboard"))

        for param in ["redirect_uri", "callback", "return_to"] {
            let oauthRaw = "https://accounts.example.com/oauth/authorize?\(param)=http%3A%2F%2F127.0.0.1%3A8400%2Fcb&code=oauth-secret-xyz"
            let oauth = try #require(DroneBrowserURL.web(oauthRaw))
            let callback = try #require(DroneBrowserURL.callback(in: oauth))
            #expect(callback.host == "127.0.0.1")
            #expect(callback.port == 8400)
            let redacted = DroneBrowserURL.redactedSummary(oauth)
            #expect(redacted == "https://accounts.example.com")
            #expect(!redacted.contains("oauth-secret-xyz"))
            #expect(!redacted.contains("8400"))
        }

        // IPv6 loopback OAuth callback is detected.
        let ipv6OAuth = try #require(DroneBrowserURL.web("https://login.example.com/auth?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A9123%2Fcb"))
        let ipv6Callback = try #require(DroneBrowserURL.callback(in: ipv6OAuth))
        #expect(ipv6Callback.port == 9123)

        // Non-loopback or disallowed-scheme callback values are ignored.
        let externalCallback = try #require(DroneBrowserURL.web("https://login.example.com/auth?redirect_uri=https%3A%2F%2Fevil.example.com%2Fcb"))
        #expect(DroneBrowserURL.callback(in: externalCallback) == nil)
        let fileCallback = try #require(DroneBrowserURL.web("https://login.example.com/auth?redirect_uri=file%3A%2F%2F%2Fetc%2Fpasswd"))
        #expect(DroneBrowserURL.callback(in: fileCallback) == nil)
    }

    // MARK: - BROWSER=drone-open injection policy

    @Test func configuresBrowserHelperRespectingExistingBrowserAndOptOut() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drone-bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Without executable drone-open, BROWSER stays unset.
        var missing: [String: String] = [:]
        DroneEnvironmentPolicy.configureBrowser(in: &missing, bin: dir.path, workerEnvironment: [:])
        #expect(missing["BROWSER"] == nil)

        // Install executable drone-open.
        let helper = dir.appendingPathComponent("drone-open")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try DroneFileSystem.setMode(0o755, for: helper)

        // Default injection sets BROWSER=drone-open.
        var injected: [String: String] = [:]
        DroneEnvironmentPolicy.configureBrowser(in: &injected, bin: dir.path, workerEnvironment: [:])
        #expect(injected["BROWSER"] == "drone-open")

        // Pre-existing BROWSER is preserved.
        var preset: [String: String] = ["BROWSER": "/usr/bin/open"]
        DroneEnvironmentPolicy.configureBrowser(in: &preset, bin: dir.path, workerEnvironment: [:])
        #expect(preset["BROWSER"] == "/usr/bin/open")

        var workerPreset: [String: String] = [:]
        DroneEnvironmentPolicy.configureBrowser(in: &workerPreset, bin: dir.path, workerEnvironment: ["BROWSER": "lynx"])
        #expect(workerPreset["BROWSER"] == "lynx")

        // DRONE_BROWSER=off disables injection from any source.
        var optOutWorker: [String: String] = [:]
        DroneEnvironmentPolicy.configureBrowser(in: &optOutWorker, bin: dir.path, workerEnvironment: ["DRONE_BROWSER": "off"])
        #expect(optOutWorker["BROWSER"] == nil)

        var optOutRequested: [String: String] = [:]
        DroneEnvironmentPolicy.configureBrowser(in: &optOutRequested, bin: dir.path, requested: ["DRONE_BROWSER": "off"], workerEnvironment: [:])
        #expect(optOutRequested["BROWSER"] == nil)

        var optOutEnv: [String: String] = ["DRONE_BROWSER": "off"]
        DroneEnvironmentPolicy.configureBrowser(in: &optOutEnv, bin: dir.path, workerEnvironment: [:])
        #expect(optOutEnv["BROWSER"] == nil)
    }

    // MARK: - Protocol envelope validation & installer helper symlink

    @Test func validatesPortDiscoveryForwardAndClientURLOpenEnvelopes() throws {
        let session = DroneSessionID()
        let port = DroneSessionPort(sessionID: session.rawValue, port: 3000, bindFamily: "ipv4", pid: 123, processName: "vite")

        let portsQuery = DroneEnvelope(kind: .ports, requestID: UUID(), sessionID: session)
        #expect(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(portsQuery)) == portsQuery)

        let portsReply = DroneEnvelope(kind: .portsResult, requestID: UUID(), sessionID: session, body: .ports(DronePortList([port])))
        #expect(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(portsReply)) == portsReply)

        let forwardOpen = DroneEnvelope(kind: .portForwardOpen, requestID: UUID(), sessionID: session, body: .forwardPort(port))
        #expect(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(forwardOpen)) == forwardOpen)

        let validURL = DroneEnvelope(kind: .clientUrlOpen, sessionID: session, body: .clientURL("https://example.com/login"))
        #expect(try DroneProtocolCodec.decode(DroneProtocolCodec.encode(validURL)) == validURL)

        // Malicious schemes must fail envelope validation.
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "custom://evil"] {
            let envelope = DroneEnvelope(kind: .clientUrlOpen, sessionID: session, body: .clientURL(bad))
            #expect(throws: DroneProtocolError.malformedMessage) { try envelope.validate() }
        }

        // Control chars, port 0, wrong session, and invalid bind family must fail DronePortList validation.
        let badControlName = DroneSessionPort(sessionID: session.rawValue, port: 3000, bindFamily: "ipv4", pid: 10, processName: "bad\u{001B}name")
        #expect(throws: DroneProtocolError.malformedMessage) { try DronePortList([badControlName]).validate(session: session.rawValue) }
        let badFamily = DroneSessionPort(sessionID: session.rawValue, port: 3000, bindFamily: "unix", pid: 10, processName: "srv")
        #expect(throws: DroneProtocolError.malformedMessage) { try DronePortList([badFamily]).validate(session: session.rawValue) }
        let wrongSession = DroneSessionPort(sessionID: UUID(), port: 3000, bindFamily: "ipv4", pid: 10, processName: "srv")
        #expect(throws: DroneProtocolError.malformedMessage) { try DronePortList([wrongSession]).validate(session: session.rawValue) }
    }

    @Test func installerCreatesDroneOpenSymlinkInReleaseDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drone-open-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DronePaths(environment: ["BLAU_DRONE_ROOT": root.appendingPathComponent("worker").path])
        let source = root.appendingPathComponent("helpers")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["drone", "droned"] {
            let file = source.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try DroneFileSystem.setMode(0o755, for: file)
        }
        let launchd = NoopLaunchd()
        try DroneInstaller(paths: paths, launchd: launchd).install(source: source)
        let droneOpen = paths.current.resolvingSymlinksInPath().appendingPathComponent("drone-open")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: droneOpen.path) == "drone")
        #expect(FileManager.default.isExecutableFile(atPath: droneOpen.path))
    }

    // MARK: - TCP_NODELAY / Keepalive & Coalesced Adaptive Worker Port Sweep (#558)

    @Test func forwardSocketConfiguresTCPNoDelayKeepaliveAndReadChunkSize() throws {
        let params = DroneForwardSocket.makeTCPParameters()
        #expect(!params.includePeerToPeer)
        let tcp = try #require(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcp.noDelay)
        #expect(tcp.enableKeepalive)
        #expect(tcp.keepaliveIdle == DroneTransportDefaults.tcpKeepaliveIdleSeconds)
        #expect(tcp.keepaliveInterval == DroneTransportDefaults.tcpKeepaliveIntervalSeconds)
        #expect(tcp.keepaliveCount == DroneTransportDefaults.tcpKeepaliveCount)
        #expect(DroneForwardSocket.readChunkBytes == 65_536)

        let socket = try DroneForwardSocket(port: 8_080, ipv6: false)
        defer { socket.close() }
        let socketTCP = try #require(socket.parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(socketTCP.noDelay)
        #expect(socketTCP.enableKeepalive)
        #expect(socketTCP.keepaliveIdle == 15)
        #expect(socketTCP.keepaliveInterval == 5)
        #expect(socketTCP.keepaliveCount == 3)
    }

    @Test func coalescedPortSweepBacksOffWhenStableAndSkipsUnchangedChildPIDTrees() throws {
        var scheduler = DronePortSweepScheduler()
        #expect(scheduler.policy.activeInterval == .milliseconds(500))
        #expect(scheduler.policy.idleInterval == .milliseconds(2_000))
        #expect(scheduler.currentInterval == .milliseconds(500))
        #expect(!scheduler.isIdle)

        // Two stable sweeps stay active; third stable sweep backs off to 2,000 ms.
        scheduler.recordSweep(hadActivity: false)
        #expect(scheduler.currentInterval == .milliseconds(500))
        scheduler.recordSweep(hadActivity: false)
        #expect(scheduler.currentInterval == .milliseconds(500))
        scheduler.recordSweep(hadActivity: false)
        #expect(scheduler.currentInterval == .milliseconds(2_000))
        #expect(scheduler.isIdle)

        // Any activity snaps back to 500 ms immediately.
        scheduler.recordSweep(hadActivity: true)
        #expect(scheduler.currentInterval == .milliseconds(500))
        #expect(!scheduler.isIdle)

        // Unchanged child PID tree skips full FD scans until periodic safety threshold.
        let child = try startChildLoopbackServer(ipv6: false)
        defer { child.terminate(); child.waitUntilExit() }
        let root = try #require(DronePortDiscovery.identify(child.processIdentifier))
        let firstTree = try #require(DroneChildProcessTree.snapshot(root: root))
        let secondTree = try #require(DroneChildProcessTree.snapshot(root: root))
        #expect(firstTree == secondTree)

        #expect(scheduler.shouldRunFullFDScan(previousTree: nil, currentTree: firstTree, skippedSweeps: 0))
        #expect(!scheduler.shouldRunFullFDScan(previousTree: firstTree, currentTree: secondTree, skippedSweeps: 0))
        #expect(!scheduler.shouldRunFullFDScan(previousTree: firstTree, currentTree: secondTree, skippedSweeps: 5))
        #expect(scheduler.shouldRunFullFDScan(previousTree: firstTree, currentTree: secondTree, skippedSweeps: 6))

        // Adding or changing a child PID immediately triggers a full FD scan.
        var mutatedTree = secondTree
        mutatedTree.insert(DroneProcessIdentityKey(pid: root.pid + 999, parent: root.pid, seconds: root.seconds, microseconds: root.microseconds))
        #expect(scheduler.shouldRunFullFDScan(previousTree: firstTree, currentTree: mutatedTree, skippedSweeps: 0))
    }

    // MARK: - Helpers

    private struct ChildLoopbackServer {
        let process: Process
        let port: UInt16
        var processIdentifier: pid_t { process.processIdentifier }
        func terminate() { if process.isRunning { process.terminate() } }
        func waitUntilExit() { process.waitUntilExit() }
    }

    private func startChildLoopbackServer(ipv6: Bool) throws -> ChildLoopbackServer {
        let family = ipv6 ? "socket.AF_INET6" : "socket.AF_INET"
        let host = ipv6 ? "::1" : "127.0.0.1"
        let code = """
        import socket, sys, time
        s = socket.socket(\(family), socket.SOCK_STREAM)
        s.bind(("\(host)", 0))
        s.listen(4)
        print(s.getsockname()[1], flush=True)
        time.sleep(30)
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", code]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        try? pipe.fileHandleForWriting.close()
        var started = false
        defer {
            if !started {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
        }
        // Use read(2) rather than FileHandle.read(upToCount:), which blocks until
        // either upToCount bytes arrive or EOF (waiting for the child to exit).
        let fd = pipe.fileHandleForReading.fileDescriptor
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 64)
        while !line.contains(0x0A) {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                line.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let port = try #require(UInt16(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        started = true
        return ChildLoopbackServer(process: process, port: port)
    }

    private func pollListeners(root: DronePortDiscovery.ProcessIdentity, session: UUID, expectedPort: UInt16) async throws -> [DronePortDiscovery.Listener] {
        for _ in 0..<100 {
            let found = DronePortDiscovery.listeners(root: root, session: session)
            if found.contains(where: { $0.port == expectedPort }) { return found }
            try await Task.sleep(for: .milliseconds(25))
        }
        return DronePortDiscovery.listeners(root: root, session: session)
    }
}

private final class ForwardOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var done = false
    var data: Data { lock.withLock { buffer } }
    var isFinal: Bool { lock.withLock { done } }
    func append(_ chunk: DroneOutputBody) {
        lock.withLock {
            buffer.append(chunk.data)
            if chunk.isFinal { done = true }
        }
    }
}

private final class LoopbackEchoServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.loopback.echo")
    private let response: Data
    private let lock = NSLock()
    private var readyPort: UInt16?
    private var waiters: [CheckedContinuation<UInt16, Error>] = []

    init(response: Data) throws {
        self.response = response
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let port = listener.port?.rawValue {
                let pending = lock.withLock { () -> [CheckedContinuation<UInt16, Error>] in
                    readyPort = port
                    defer { waiters.removeAll() }
                    return waiters
                }
                pending.forEach { $0.resume(returning: port) }
            }
        }
        listener.newConnectionHandler = { [response, queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                connection.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: queue)
    }

    func waitUntilReady() async throws -> UInt16 {
        if let port = lock.withLock({ readyPort }) { return port }
        return try await withCheckedThrowingContinuation { continuation in
            let existing = lock.withLock { () -> UInt16? in
                if let port = readyPort { return port }
                waiters.append(continuation)
                return nil
            }
            if let existing { continuation.resume(returning: existing) }
        }
    }

    func stop() { listener.cancel() }
}

private struct NoopLaunchd: DroneLaunchdManaging {
    var isLoaded: Bool { false }
    func bootstrap() throws {}
    func stop() throws {}
}
