import CryptoKit
import Foundation
import Network
import Testing

@Suite("DRONE-REX-01 Transport Resilience, MTU & Port Binding")
struct DroneTransportResilienceTests {
    @Test("AWDL fallback is strictly gated to Bonjour .service endpoints and skipped on ECONNREFUSED")
    func awdlFallbackPolicyGating() {
        #expect(DroneLANTransport.allowsPeerToPeerFallback(
            for: .service(name: "mini-1", type: DroneLANTransport.serviceType, domain: "local.", interface: nil)
        ))
        let hostPortEndpoints: [NWEndpoint] = [
            .hostPort(host: "100.64.0.10", port: 9_443),
            .hostPort(host: "fd7a:115c:a1e0::10", port: 9_443),
            .hostPort(host: "mini-1.tailnet.ts.net", port: 9_443),
            .hostPort(host: "192.168.1.20", port: 9_443),
            .hostPort(host: "127.0.0.1", port: 9_443),
        ]
        for endpoint in hostPortEndpoints {
            #expect(!DroneLANTransport.allowsPeerToPeerFallback(for: endpoint))
        }

        #expect(DroneLANTransport.shouldSkipPeerToPeerFallback(for: .posix(.ECONNREFUSED)))
        #expect(!DroneLANTransport.shouldSkipPeerToPeerFallback(for: .posix(.ETIMEDOUT)))
        #expect(!DroneLANTransport.shouldSkipPeerToPeerFallback(for: .posix(.ENETUNREACH)))
        #expect(!DroneLANTransport.shouldSkipPeerToPeerFallback(for: .dns(-65_554)))
        #expect(DroneLANTransport.isUnreachableWaitingError(.posix(.ENETUNREACH)))
        #expect(DroneLANTransport.isUnreachableWaitingError(.posix(.EHOSTUNREACH)))
        #expect(!DroneLANTransport.isUnreachableWaitingError(.posix(.ECONNREFUSED)))
    }

    @Test("TCP parameters tune timeouts, keepalive, peerToPeer, and local endpoint reuse")
    func tcpParameterTuning() throws {
        #expect(DroneLANTransport.defaultConnectTimeout == 5)
        let outbound = DroneLANTransport.makeTCPParameters(
            peerToPeer: false,
            connectTimeout: 5,
            allowLocalEndpointReuse: false
        )
        #expect(!outbound.includePeerToPeer)
        #expect(!outbound.allowLocalEndpointReuse)
        let tcpOptions = try #require(outbound.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcpOptions.noDelay)
        #expect(tcpOptions.connectionTimeout == 5)
        #expect(tcpOptions.connectionDropTime == DroneTransportDefaults.tcpConnectionDropTimeSeconds)
        #expect(tcpOptions.enableKeepalive)
        #expect(tcpOptions.keepaliveIdle == DroneTransportDefaults.tcpKeepaliveIdleSeconds)
        #expect(tcpOptions.keepaliveInterval == DroneTransportDefaults.tcpKeepaliveIntervalSeconds)
        #expect(tcpOptions.keepaliveCount == DroneTransportDefaults.tcpKeepaliveCount)

        let listener = DroneLANTransport.makeTCPParameters(
            peerToPeer: true,
            connectTimeout: 5,
            allowLocalEndpointReuse: true
        )
        #expect(listener.includePeerToPeer)
        #expect(listener.allowLocalEndpointReuse)
    }

    @Test("ECONNREFUSED on .hostPort fails immediately at tcpConnect stage without AWDL delay")
    func connectionRefusedFailsFastWithoutAWDL() async throws {
        let closedPort = try allocateClosedLoopbackPort()

        let storage = ResilienceMemoryStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let peerID = DronePeerID()
        try pairings.approve(Curve25519.KeyAgreement.PrivateKey().publicKey, for: peerID, replacing: nil)

        let transport = DroneLANTransport(
            role: .controller,
            identityStore: identity,
            pairingStore: pairings,
            connectTimeout: 5,
            regularNetworkTimeout: 2,
            tailscaleHintProvider: nil
        )
        let recorder = ResilienceEventRecorder()
        transport.onFailureDiagnostic = { id, failure, stage in
            recorder.recordDiagnostic(id: id, failure: failure, stage: stage)
        }
        transport.onEvent = { recorder.record($0) }
        defer { transport.stop() }

        let connectionID = DroneConnectionID()
        let started = ContinuousClock.now
        transport.connect(peerID: peerID, host: "127.0.0.1", port: closedPort, connectionID: connectionID)

        let failed = try await waitFor(timeout: .seconds(2)) { recorder.lastFailure(for: connectionID) }
        let elapsed = ContinuousClock.now - started
        #expect(failed == .disconnected)
        #expect(elapsed < .seconds(1.5))
        #expect(transport.failureStage(for: connectionID) == .tcpConnect)
        #expect(recorder.lastStage(for: connectionID) == .tcpConnect)
    }

    @Test("Pre-.ready DNS waiting fails within bounded connectTimeout tagged as dnsResolution")
    func boundedPreReadyDNSTimeout() async throws {
        let storage = ResilienceMemoryStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let peerID = DronePeerID()
        try pairings.approve(Curve25519.KeyAgreement.PrivateKey().publicKey, for: peerID, replacing: nil)

        let transport = DroneLANTransport(
            role: .controller,
            identityStore: identity,
            pairingStore: pairings,
            connectTimeout: 0.35,
            regularNetworkTimeout: 0.2,
            tailscaleHintProvider: nil
        )
        let recorder = ResilienceEventRecorder()
        transport.onFailureDiagnostic = { id, failure, stage in
            recorder.recordDiagnostic(id: id, failure: failure, stage: stage)
        }
        transport.onEvent = { recorder.record($0) }
        defer { transport.stop() }

        let connectionID = DroneConnectionID()
        let started = ContinuousClock.now
        transport.connect(
            peerID: peerID,
            host: "nonexistent-drone-rex01.invalid",
            port: 9_443,
            connectionID: connectionID
        )

        let failed = try await waitFor(timeout: .seconds(3)) { recorder.lastFailure(for: connectionID) }
        let elapsed = ContinuousClock.now - started
        #expect(failed == .timedOut || failed == .disconnected)
        #expect(elapsed < .seconds(2))
        #expect(transport.failureStage(for: connectionID) == .dnsResolution)
        #expect(recorder.lastStage(for: connectionID) == .dnsResolution)
    }

    @Test("Occupied preferred listen port falls back gracefully to ephemeral port and surfaces sanitized Bonjour port")
    func occupiedPortFallsBackGracefullyAndSanitizesMetadata() async throws {
        let blocker = try NWListener(using: .tcp, on: .any)
        let occupiedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            blocker.stateUpdateHandler = { state in
                if case .ready = state, let port = blocker.port?.rawValue {
                    blocker.stateUpdateHandler = nil
                    continuation.resume(returning: port)
                }
            }
            blocker.newConnectionHandler = { $0.cancel() }
            blocker.start(queue: .global())
        }
        defer { blocker.cancel() }

        let storage = ResilienceMemoryStorage()
        let worker = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: storage),
            pairingStore: DronePairingStore(role: .worker, storage: storage),
            tailscaleHintProvider: nil
        )
        let recorder = ResilienceEventRecorder()
        worker.onEvent = { recorder.record($0) }
        defer { worker.stop() }

        worker.startListening(
            port: occupiedPort,
            fallbackToEphemeralPort: true,
            bonjourMetadata: DroneBonjourMetadata(displayName: "Mini 1", boundPort: occupiedPort)
        )
        let boundPort = try await waitFor(timeout: .seconds(5)) { recorder.listeningPort }
        #expect(boundPort > 0)
        #expect(boundPort != occupiedPort)

        let defaultMetadata = DroneBonjourMetadata(displayName: "Mini 1", boundPort: 0)
        #expect(defaultMetadata.boundPort == nil)
        #expect(defaultMetadata.txtDictionary()["port"] == nil)

        let boundMetadata = defaultMetadata.withBoundPort(9_443)
        #expect(boundMetadata.boundPort == 9_443)
        #expect(boundMetadata.txtDictionary()["port"] == "9443")

        // Verify DroneDaemon port-plan helper defaults to 9443 when available, honors explicit port,
        // and falls back gracefully to ephemeral (0) when occupied.
        #expect(DroneTransportDefaults.defaultListenPort == 9_443)
        let explicitPlan = DroneTransportPolicy.resolveListenPort(
            configuredPort: 9_445,
            isPortAvailable: { _ in false }
        )
        #expect(explicitPlan.port == 9_445)
        #expect(!explicitPlan.fellBackFromDefault)

        let freePlan = DroneTransportPolicy.resolveListenPort(
            configuredPort: nil,
            isPortAvailable: { $0 == 9_443 }
        )
        #expect(freePlan.port == 9_443)
        #expect(!freePlan.fellBackFromDefault)

        let occupiedPlan = DroneTransportPolicy.resolveListenPort(
            configuredPort: nil,
            defaultPort: occupiedPort,
            isPortAvailable: DroneTransportPolicy.canBindTCPPort
        )
        #expect(occupiedPlan.port == 0)
        #expect(occupiedPlan.fellBackFromDefault)
    }

    @Test("SIOCGIFMTU inspector, low-MTU warning log formatting, and live loopback route snapshot")
    func mtuInspectionAndRouteSnapshot() async throws {
        let lo0MTU = try #require(DroneInterfaceMTUInspector.mtu(forInterfaceName: "lo0"))
        #expect(lo0MTU >= 16_384)
        #expect(DroneInterfaceMTUInspector.mtu(forInterfaceName: "nonexistent99") == nil)

        let samples = [
            DroneInterfaceMTUSample(interfaceName: "utun7", mtu: 1_280, isTunnel: true),
            DroneInterfaceMTUSample(interfaceName: "en0", mtu: 1_359, isTunnel: false),
            DroneInterfaceMTUSample(interfaceName: "en1", mtu: 1_360, isTunnel: false),
            DroneInterfaceMTUSample(interfaceName: "en2", mtu: 1_500, isTunnel: false),
        ]
        let warnings = DroneInterfaceMTUInspector.lowMTUWarnings(from: samples)
        #expect(warnings.map(\.interfaceName) == ["utun7", "en0"])
        #expect(warnings[0].warningLogEvent == "network.mtu_warning.iface_utun7.mtu_1280.min_1360")
        #expect(warnings[1].warningLogEvent == "network.mtu_warning.iface_en0.mtu_1359.min_1360")

        // Verify DroneLog preserves the structured warning event verbatim.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-mtu-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logFile = tempDir.appendingPathComponent("droned.log")
        let log = DroneLog(file: logFile)
        log.record(warnings[0].warningLogEvent)
        let logText = try String(contentsOf: logFile, encoding: .utf8)
        #expect(logText.contains("network.mtu_warning.iface_utun7.mtu_1280.min_1360"))

        // Verify live loopback Noise IK connection populates DroneTransportRouteSnapshot.
        let workerStorage = ResilienceMemoryStorage()
        let controllerStorage = ResilienceMemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let peerID = DronePeerID()
        try controllerPairings.approve(workerKey.publicKey, for: peerID, replacing: nil)
        try workerPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPairings,
            tailscaleHintProvider: nil
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings,
            tailscaleHintProvider: nil
        )
        let workerEvents = ResilienceEventRecorder()
        let controllerEvents = ResilienceEventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }
        controller.onRouteUpdate = { id, _, snapshot in
            controllerEvents.recordRoute(snapshot, for: id)
        }
        defer {
            controller.stop()
            worker.stop()
        }

        worker.startListening()
        let port = try await waitFor(timeout: .seconds(5)) { workerEvents.listeningPort }
        let connID = DroneConnectionID()
        controller.connect(peerID: peerID, host: "127.0.0.1", port: port, connectionID: connID)
        _ = try await waitFor(timeout: .seconds(5)) { controllerEvents.connectedIDs.contains(connID) ? true : nil }

        let route = try await waitFor(timeout: .seconds(2)) {
            controller.routeSnapshot(for: connID) ?? controllerEvents.route(for: connID)
        }
        #expect(route.interfaceType == .loopback)
        #expect(route.interfaceName == "lo0")
        #expect(route.remoteIPFamily == .ipv4)
        #expect(!route.usedPeerToPeer)
        #expect((route.interfaceMTU ?? 0) >= 16_384)
        #expect(!route.hasLowMTUWarning)
        #expect(route.tailscalePathHint == nil)
    }

    @Test("Tailscale direct-vs-DERP JSON parser matches only verified tailscaled peers and ignores non-Tailscale CGNAT")
    func tailscalePathProbeDoesNotMisattributeCGNAT() throws {
        let statusJSON = Data("""
        {
          "BackendState": "Running",
          "Peer": {
            "nodekey:direct": {
              "TailscaleIPs": ["100.88.12.42", "fd7a:115c:a1e0::42"],
              "CurAddr": "192.168.1.50:41641",
              "Relay": "sfo"
            },
            "nodekey:derp": {
              "TailscaleIPs": ["100.88.12.99"],
              "CurAddr": "",
              "Relay": "ORD"
            }
          }
        }
        """.utf8)

        let direct = try #require(DroneTailscalePathProbe.parseStatusJSON(statusJSON, matchingRemoteIP: "100.88.12.42"))
        #expect(direct.kind == .direct)
        #expect(direct.relayCode == nil)
        #expect(direct.matchedPeerIP)

        let directV6 = try #require(
            DroneTailscalePathProbe.parseStatusJSON(statusJSON, matchingRemoteIP: "FD7A:115C:A1E0::42")
        )
        #expect(directV6.kind == .direct)

        let derp = try #require(DroneTailscalePathProbe.parseStatusJSON(statusJSON, matchingRemoteIP: "100.88.12.99"))
        #expect(derp.kind == .derp)
        #expect(derp.relayCode == "ord")
        #expect(derp.matchedPeerIP)

        // A NetBird/ZeroTier CGNAT IP in 100.64.0.0/10 that is NOT in tailscaled's peer table MUST return nil!
        #expect(DroneTailscalePathProbe.isOverlayCandidateIP("100.64.55.9"))
        #expect(DroneTailscalePathProbe.parseStatusJSON(statusJSON, matchingRemoteIP: "100.64.55.9") == nil)

        // Non-running tailscaled must return nil.
        let stoppedJSON = Data("""
        {"BackendState":"Stopped","Peer":{"nodekey:direct":{"TailscaleIPs":["100.88.12.42"],"CurAddr":"1.2.3.4:41641"}}}
        """.utf8)
        #expect(DroneTailscalePathProbe.parseStatusJSON(stoppedJSON, matchingRemoteIP: "100.88.12.42") == nil)

        // Low-MTU route snapshot threshold check (< 1360).
        let lowSnapshot = DroneTransportRouteSnapshot(
            interfaceType: .other,
            interfaceName: "utun7",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            interfaceMTU: 1_280,
            tailscalePathHint: derp
        )
        #expect(lowSnapshot.hasLowMTUWarning)
        let okSnapshot = DroneTransportRouteSnapshot(
            interfaceType: .wifi,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            interfaceMTU: 1_360
        )
        #expect(!okSnapshot.hasLowMTUWarning)
    }

    @Test("Tailscale path probe returns cached state non-blockingly, coalesces background refreshes, and reads LocalAPI Unix socket")
    func tailscalePathProbeNonBlockingCacheAndLocalAPISocket() async throws {
        let statusJSON = Data("""
        {
          "BackendState": "Running",
          "Peer": {
            "nodekey:direct": {
              "TailscaleIPs": ["100.88.12.42"],
              "CurAddr": "192.168.1.50:41641",
              "Relay": "sfo"
            }
          }
        }
        """.utf8)

        // 1. Slow background fetcher (300ms) MUST NEVER block lookupHint on cold cache,
        //    and burst lookups coalesce to a single background refresh.
        let fetchCount = LockedCounter()
        let cache = DroneTailscalePathProbe.StatusCache(ttl: 15) {
            fetchCount.increment()
            Thread.sleep(forTimeInterval: 0.25)
            return statusJSON
        }
        let started = ContinuousClock.now
        for _ in 0 ..< 10 {
            #expect(cache.lookupHint(forRemoteIP: "100.88.12.42") == nil)
        }
        let coldElapsed = ContinuousClock.now - started
        #expect(coldElapsed < .milliseconds(50))

        // Wait for the coalesced background refresh to populate the cache.
        let resolvedHint = try await waitFor(timeout: .seconds(2)) {
            cache.lookupHint(forRemoteIP: "100.88.12.42")
        }
        #expect(resolvedHint.kind == .direct)
        #expect(resolvedHint.matchedPeerIP)
        #expect(fetchCount.value == 1)

        // Subsequent warm reads return immediately without spawning another refresh.
        let warmStart = ContinuousClock.now
        let warmHint = try #require(cache.lookupHint(forRemoteIP: "100.88.12.42"))
        #expect(ContinuousClock.now - warmStart < .milliseconds(20))
        #expect(warmHint.kind == .direct)
        #expect(fetchCount.value == 1)

        // Shared probe API also returns non-blockingly (zero handshake stall).
        let sharedStart = ContinuousClock.now
        _ = DroneTailscalePathProbe.lookupHint(forRemoteIP: "100.88.12.42")
        #expect(ContinuousClock.now - sharedStart < .milliseconds(50))

        // 2. LocalAPI Unix socket query parses plain & chunked HTTP/1.1 200 responses and rejects non-200 / oversized.
        let plainResponse = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".utf8) + statusJSON
        let plainDecoded = try #require(DroneTailscalePathProbe.decodeLocalAPIHTTPResponse(plainResponse))
        #expect(DroneTailscalePathProbe.parseStatusJSON(plainDecoded, matchingRemoteIP: "100.88.12.42")?.kind == .direct)

        let chunk1 = statusJSON.prefix(32)
        let chunk2 = statusJSON.dropFirst(32)
        let chunkedBody = Data("\(String(chunk1.count, radix: 16))\r\n".utf8) + chunk1 + Data("\r\n".utf8)
            + Data("\(String(chunk2.count, radix: 16))\r\n".utf8) + chunk2 + Data("\r\n0\r\n\r\n".utf8)
        let chunkedResponse = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8) + chunkedBody
        let chunkedDecoded = try #require(DroneTailscalePathProbe.decodeLocalAPIHTTPResponse(chunkedResponse))
        #expect(DroneTailscalePathProbe.parseStatusJSON(chunkedDecoded, matchingRemoteIP: "100.88.12.42")?.kind == .direct)

        #expect(DroneTailscalePathProbe.decodeLocalAPIHTTPResponse(Data("HTTP/1.1 401 Unauthorized\r\n\r\n{}".utf8)) == nil)
        let oversized = Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + Data(repeating: 0x20, count: DroneTailscalePathProbe.maxStatusBytes + 1)
        #expect(DroneTailscalePathProbe.decodeLocalAPIHTTPResponse(oversized) == nil)

        // End-to-end AF_UNIX LocalAPI socket server test.
        let sockPath = "/tmp/blau-ts-localapi-\(UUID().uuidString.prefix(8)).sock"
        defer { _ = Darwin.unlink(sockPath) }
        let serverFD = try startSingleShotUnixSocketServer(path: sockPath, response: plainResponse)
        defer { _ = Darwin.close(serverFD) }
        let socketData = try #require(DroneTailscalePathProbe.fetchStatusFromLocalAPISocket(path: sockPath, timeoutMilliseconds: 500))
        let socketHint = try #require(DroneTailscalePathProbe.parseStatusJSON(socketData, matchingRemoteIP: "100.88.12.42"))
        #expect(socketHint.kind == .direct)
        #expect(socketHint.matchedPeerIP)
    }

    private func startSingleShotUnixSocketServer(path: String, response: Data) throws -> Int32 {
        _ = Darwin.unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            for (i, byte) in bytes.enumerated() { dest[i] = byte }
            dest[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(Darwin.listen(fd, 4) == 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { _ = Darwin.close(client) }
            var reqBuf = [UInt8](repeating: 0, count: 512)
            _ = Darwin.read(client, &reqBuf, reqBuf.count)
            _ = response.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(client, base, raw.count)
            }
        }
        return fd
    }

    private func allocateClosedLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        try #require(gotName == 0)
        let port = UInt16(bigEndian: addr.sin_port)
        try #require(port > 0)
        return port
    }

    private func waitFor<T>(
        timeout: Duration,
        _ predicate: @Sendable () -> T?
    ) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = predicate() { return value }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw DroneWorkerError.processTimedOut
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class ResilienceMemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class ResilienceEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    private var connected: Set<DroneConnectionID> = []
    private var failures: [DroneConnectionID: DroneTransportFailure] = [:]
    private var stages: [DroneConnectionID: DroneConnectStage] = [:]
    private var routes: [DroneConnectionID: DroneTransportRouteSnapshot] = [:]

    var listeningPort: UInt16? { lock.withLock { port } }
    var connectedIDs: Set<DroneConnectionID> { lock.withLock { connected } }

    func lastFailure(for id: DroneConnectionID) -> DroneTransportFailure? {
        lock.withLock { failures[id] }
    }

    func lastStage(for id: DroneConnectionID) -> DroneConnectStage? {
        lock.withLock { stages[id] }
    }

    func route(for id: DroneConnectionID) -> DroneTransportRouteSnapshot? {
        lock.withLock { routes[id] }
    }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let bound):
                port = bound
            case .connected(let id, _, _):
                connected.insert(id)
            case .failed(let id, let failure):
                if let id { failures[id] = failure }
            default:
                break
            }
        }
    }

    func recordDiagnostic(
        id: DroneConnectionID?,
        failure: DroneTransportFailure,
        stage: DroneConnectStage?
    ) {
        lock.withLock {
            if let id, let stage {
                stages[id] = stage
            }
            if let id {
                failures[id] = failure
            }
        }
    }

    func recordRoute(_ snapshot: DroneTransportRouteSnapshot, for id: DroneConnectionID) {
        lock.withLock { routes[id] = snapshot }
    }
}
