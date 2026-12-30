import Darwin
import Foundation
import Network
@testable import Pilot
import Testing

@MainActor
@Suite("Pilot Port Forwarding, OAuth Tunnels & Browser Integration")
struct DronePortForwardIntegrationTests {
    // MARK: - Multiplexed relay, loopback binding, instant EOF, & 16-listener cap

    @Test func relaysLoopbackTrafficPropagatesEOFAndEnforcesListenerCap() async throws {
        let backend = try LoopbackHTTPFixture(body: Data("hello-from-drone".utf8))
        defer { backend.stop() }
        let remotePort = try await backend.waitUntilReady()

        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        let session = UUID()
        let listener = DroneSessionPort(sessionID: session, port: remotePort, bindFamily: "ipv4", pid: 501, processName: "vite")
        harness.setListeners([listener], for: session)

        let opened = try await harness.store.portForwards.open(host: harness.droneID, target: listener, local: nil, launchBrowser: false)
        guard case .integer(let localPortRaw) = opened.fields?["local_port"], let localPort = UInt16(exactly: localPortRaw) else {
            Issue.record("Expected local_port in forward open response")
            return
        }
        #expect(opened.fields?["state"] == .string("active"))

        // Perform a real TCP request through 127.0.0.1:<localPort> and verify instant EOF.
        let reply = try await Self.loopbackExchange(port: localPort, payload: Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        #expect(String(decoding: reply, as: UTF8.self).contains("hello-from-drone"))

        // Enforce 16 active listener cap per controller.
        for index in 1..<16 {
            let target = DroneSessionPort(sessionID: session, port: UInt16(41_000 + index), bindFamily: "ipv4", pid: 501, processName: "srv")
            _ = try await harness.store.portForwards.open(host: harness.droneID, target: target, local: nil, launchBrowser: false)
        }
        let seventeenth = DroneSessionPort(sessionID: session, port: 41_016, bindFamily: "ipv4", pid: 501, processName: "srv")
        await #expect(throws: DroneProtocolError.resourceLimit) {
            _ = try await harness.store.portForwards.open(host: harness.droneID, target: seventeenth, local: nil, launchBrowser: false)
        }
    }

    // MARK: - 3-state active / away / orphaned lifecycle & seamless same-machine orphan takeover

    @Test func tracksThreeStateLifecycleAndAdoptsSameMachineOrphanWithoutEADDRINUSE() async throws {
        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        let sessionA = UUID()
        let sessionB = UUID()
        let initial = DroneSessionPort(sessionID: sessionA, port: 3000, bindFamily: "ipv4", pid: 100, processName: "next")
        harness.setListeners([initial], for: sessionA)

        let opened = try await harness.store.portForwards.open(host: harness.droneID, target: initial, local: nil, launchBrowser: false)
        guard case .integer(let boundRaw) = opened.fields?["local_port"], let boundPort = UInt16(exactly: boundRaw) else {
            Issue.record("Missing bound local_port")
            return
        }
        #expect(opened.fields?["state"] == .string("active"))

        // 1. Disconnect transitions to away automatically without releasing the local listener.
        try await harness.disconnect()
        let whileAway = await harness.store.portForwards.list(host: harness.droneID)
        #expect(whileAway.count == 1)
        #expect(whileAway[0].fields?["state"] == .string("away"))
        #expect(whileAway[0].fields?["local_port"] == .integer(Int64(boundPort)))

        // 2. Reconnect with restarted PID adopts the new PID in place and restores active state.
        let restarted = DroneSessionPort(sessionID: sessionA, port: 3000, bindFamily: "ipv4", pid: 200, processName: "next")
        try await harness.reconnect(listeners: [sessionA: [restarted]])
        await harness.store.portForwards.reconcile(host: harness.droneID)
        let afterReconnect = await harness.store.portForwards.list(host: harness.droneID)
        #expect(afterReconnect.count == 1)
        #expect(afterReconnect[0].fields?["state"] == .string("active"))
        #expect(afterReconnect[0].fields?["local_port"] == .integer(Int64(boundPort)))

        // 3. Remote process exit via ports_changed transitions to orphaned.
        harness.setListeners([], for: sessionA)
        harness.store.portForwards.updateDiscoveredPorts(host: harness.droneID, session: sessionA, listeners: [])
        let orphaned = await harness.store.portForwards.list(host: harness.droneID, orphanedOnly: true)
        #expect(orphaned.count == 1)
        #expect(orphaned[0].fields?["state"] == .string("orphaned"))

        // 4. Same-machine orphan takeover on the exact bound local port succeeds without EADDRINUSE.
        let replacement = DroneSessionPort(sessionID: sessionB, port: 5173, bindFamily: "ipv4", pid: 300, processName: "vite")
        harness.setListeners([replacement], for: sessionB)
        let adopted = try await harness.store.portForwards.open(host: harness.droneID, target: replacement, local: boundPort, launchBrowser: false)
        #expect(adopted.fields?["local_port"] == .integer(Int64(boundPort)))
        #expect(adopted.fields?["session"] == .string(sessionB.uuidString.lowercased()))
        #expect(adopted.fields?["remote_port"] == .integer(5173))
        #expect(adopted.fields?["state"] == .string("active"))
        let allAfterTakeover = await harness.store.portForwards.list(host: harness.droneID)
        #expect(allAfterTakeover.count == 1)

        // 5. Revocation tears down all forwards immediately.
        harness.store.portForwards.handleRevoked(host: harness.droneID)
        let afterRevoke = await harness.store.portForwards.list(host: harness.droneID)
        #expect(afterRevoke.isEmpty)
    }

    // MARK: - $BROWSER=drone-open OAuth callback tunnel, origin banner, redaction, & auto-teardown

    @Test func oauthClientURLOpenSpinsUpEphemeralTunnelRedactsLogsAndTearsDownAfterCallback() async throws {
        let oauthServer = try LoopbackHTTPFixture(body: Data("oauth-complete".utf8))
        defer { oauthServer.stop() }
        let callbackPort = try await oauthServer.waitUntilReady()

        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        let session = UUID()

        var openedURLs: [URL] = []
        var banners: [String] = []
        harness.store.portForwards.openExternalURL = { openedURLs.append($0) }
        harness.store.portForwards.onOriginBanner = { banners.append($0) }

        // Reserve a free local loopback port to act as the OAuth callback port mapped to oauthServer.
        let freePort = try Self.reserveUnusedLoopbackPort()
        let remoteCallback = DroneSessionPort(sessionID: session, port: freePort, bindFamily: "ipv4", pid: 777, processName: "gcloud")
        harness.setListeners([remoteCallback], for: session)
        harness.connection.setPortOverride(freePort, to: callbackPort)

        let secretToken = "oauth-secret-code-998877"
        let oauthURL = try #require(URL(string: "https://auth.example.com/login?redirect_uri=http%3A%2F%2F127.0.0.1%3A\(freePort)%2Fcb&code=\(secretToken)"))
        await harness.store.portForwards.openRequestedURL(oauthURL, host: harness.droneID, session: session)

        #expect(openedURLs == [oauthURL])
        #expect(banners.contains("Opened from Build Mini"))

        // Diagnostics must redact query strings and OAuth tokens completely.
        let diagEvents = harness.store.diagnostics[harness.droneID]?.entries.map(\.event) ?? []
        #expect(diagEvents.contains { $0.contains("https://auth.example.com") })
        #expect(!diagEvents.contains { $0.contains(secretToken) || $0.contains("redirect_uri") })

        // Tunnel is live on exact callback port before callback arrives.
        let beforeCallback = await harness.store.portForwards.list(host: harness.droneID)
        #expect(beforeCallback.count == 1)
        #expect(beforeCallback[0].fields?["local_port"] == .integer(Int64(freePort)))

        // Simulate browser hitting the OAuth callback endpoint; tunnel must tear down immediately after response!
        let callbackResponse = try await Self.loopbackExchange(port: freePort, payload: Data("GET /cb?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
        #expect(String(decoding: callbackResponse, as: UTF8.self).contains("oauth-complete"))

        for _ in 0..<100 {
            if await harness.store.portForwards.list(host: harness.droneID).isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await harness.store.portForwards.list(host: harness.droneID).isEmpty)
    }

    @Test func ephemeralBrowserTunnelTearsDownAfterIdleTTLAndRejectsDisallowedSchemes() async throws {
        let backend = try LoopbackHTTPFixture(body: Data("ok".utf8))
        defer { backend.stop() }
        let remotePort = try await backend.waitUntilReady()

        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        let session = UUID()
        let listener = DroneSessionPort(sessionID: session, port: remotePort, bindFamily: "ipv4", pid: 888, processName: "vite")
        harness.setListeners([listener], for: session)

        var openedURLs: [URL] = []
        harness.store.portForwards.ephemeralIdleTTL = .milliseconds(150)
        harness.store.portForwards.openExternalURL = { openedURLs.append($0) }
        harness.store.portForwards.onOriginBanner = { _ in }

        // Disallowed file:// scheme is silently ignored and never opened.
        let fileURL = try #require(URL(string: "file:///etc/passwd"))
        await harness.store.portForwards.openRequestedURL(fileURL, host: harness.droneID, session: session)
        #expect(openedURLs.isEmpty)

        // Direct localhost URL opens a forwarded URL and tears down automatically after idle TTL.
        let directURL = try #require(URL(string: "http://localhost:\(remotePort)/app"))
        await harness.store.portForwards.openRequestedURL(directURL, host: harness.droneID, session: session)
        #expect(openedURLs.count == 1)
        #expect(openedURLs[0].host == "127.0.0.1")
        #expect(openedURLs[0].path == "/app")
        #expect(await harness.store.portForwards.list(host: harness.droneID).count == 1)

        for _ in 0..<80 {
            if await harness.store.portForwards.list(host: harness.droneID).isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await harness.store.portForwards.list(host: harness.droneID).isEmpty)
    }

    // MARK: - LocalServerCatalog provenance badges, NewTab numbering, & fleet CLI parameter validation

    @Test func localServerCatalogSurfacesDroneProvenanceAndNumberingAndClearsOnDisconnect() {
        let catalog = LocalServerCatalog(scanner: { _ in [] })
        let paneID = UUID()
        let hostID = UUID()
        let sessionID = UUID()
        let root = "/tmp/made-catalog-\(UUID().uuidString)"
        let listener = DroneSessionPort(sessionID: sessionID, port: 5173, bindFamily: "ipv4", pid: 99, processName: "vite")

        catalog.register(pane: paneID, host: hostID, session: sessionID, root: root, hostName: "Studio M4")
        catalog.updatePorts(host: hostID, session: sessionID, listeners: [listener])

        let servers = catalog.droneServers(root: root + "/")
        #expect(servers.count == 1)
        #expect(servers[0].name == "Studio M4")
        #expect(servers[0].listener == listener)

        let source = NewTabLiveSource(paneID: paneID, serverCatalog: catalog, serverProbe: { _ in false })
        source.activate(.browserServers(.webKit), rootPath: root)
        let content = source.content(for: .browserServers(.webKit))
        let remoteRow = content.rows.first { $0.id == servers[0].id }
        #expect(remoteRow?.title == "vite · Studio M4")
        #expect(remoteRow?.detail == "Drone · Studio M4")
        #expect(remoteRow?.port == 5173)
        #expect(remoteRow?.serverIsLive == true)
        #expect(remoteRow?.shortcut == "1")

        // Disconnect clears live Drone ports.
        catalog.clearPorts(host: hostID)
        #expect(catalog.droneServers(root: root).isEmpty)
    }

    @Test func validatesForwardFleetMethodsAndListenerMatching() throws {
        try PilotFleetControlMethods.validate("forward.new", ["drone": .string("mini"), "session": .string(UUID().uuidString), "port": .integer(3000), "local_port": .integer(3000)])
        try PilotFleetControlMethods.validate("forward.open", ["session": .string(UUID().uuidString)])
        try PilotFleetControlMethods.validate("forward.ls", ["drone": .string("mini"), "orphaned": .bool(true)])
        try PilotFleetControlMethods.validate("forward.close", ["orphaned": .bool(true)])
        #expect(throws: DroneControlErrorEnvelope.self) {
            try PilotFleetControlMethods.validate("forward.ls", ["unknown": .bool(true)])
        }

        let session = UUID()
        let v4 = DroneSessionPort(sessionID: session, port: 3000, bindFamily: "ipv4", pid: 10, processName: "node")
        let v6 = DroneSessionPort(sessionID: session, port: 3000, bindFamily: "ipv6", pid: 10, processName: "node")
        #expect(DronePortForwards.matchingListener(for: try #require(URL(string: "http://localhost:3000/")), in: [v6, v4]) == v4)
        #expect(DronePortForwards.matchingListener(for: try #require(URL(string: "http://[::1]:3000/")), in: [v4, v6]) == v6)
        #expect(DronePortForwards.matchingListener(for: try #require(URL(string: "http://[::1]:3000/")), in: [v4]) == nil)
    }

    // MARK: - TCP_NODELAY, Batched ACKs, and Fail-Closed Loopback SOCKS5 Proxy (#558)

    @Test func portForwardsConfiguresTCPNoDelayKeepaliveAndReadChunkSize() throws {
        let params = DronePortForwards.makeTCPParameters()
        #expect(!params.includePeerToPeer)
        let tcp = try #require(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcp.noDelay)
        #expect(tcp.enableKeepalive)
        #expect(tcp.keepaliveIdle == 15)
        #expect(tcp.keepaliveInterval == 5)
        #expect(tcp.keepaliveCount == 3)
        #expect(DronePortForwards.localReadChunkBytes >= 65_536)
        #expect(DronePortForwards.ackBatchBytes == 256 * 1_024)
        #expect(DronePortForwards.ackBatchChunks == 16)
        #expect(DronePortForwards.ackFlushInterval == .milliseconds(20))
    }

    @Test func portForwardAckBatcherAndRelayReduceAckCountByAtLeast85PercentOnBurst() async throws {
        // 1. Direct batcher burst test: 128 chunks of 8 KiB (1 MiB) -> >= 85% fewer ACKs.
        let ackRecorder = AckCursorRecorder()
        let batcher = DronePortForwardAckBatcher(
            byteThreshold: DronePortForwards.ackBatchBytes,
            chunkThreshold: DronePortForwards.ackBatchChunks,
            flushInterval: .milliseconds(20)
        ) { cursor in
            ackRecorder.record(cursor)
        }
        var offset: UInt64 = 0
        for seq in UInt64(1) ... 128 {
            offset += 8_192
            await batcher.recordProcessed(end: DroneTerminalCursor(sequence: seq, offset: offset), byteCount: 8_192)
        }
        await batcher.finish()
        let directAcks = ackRecorder.cursors
        #expect(directAcks.count <= 16)
        #expect(Double(directAcks.count) <= 128.0 * 0.15)
        #expect(directAcks.last?.offset == offset)

        // 2. Small payload timer flush (20ms idle flush without EOF).
        let timerRecorder = AckCursorRecorder()
        let timerBatcher = DronePortForwardAckBatcher(
            byteThreshold: DronePortForwards.ackBatchBytes,
            chunkThreshold: DronePortForwards.ackBatchChunks,
            flushInterval: .milliseconds(20)
        ) { cursor in
            timerRecorder.record(cursor)
        }
        await timerBatcher.recordProcessed(end: DroneTerminalCursor(sequence: 1, offset: 512), byteCount: 512)
        for _ in 0 ..< 50 where timerRecorder.cursors.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(timerRecorder.cursors.count == 1)
        #expect(timerRecorder.cursors.first?.offset == 512)

        // 3. End-to-end live relay burst: 64 chunks of 4 KiB (256 KiB total) over DronePortForwards.
        let chunkCount = 64
        let chunkSize = 4_096
        let expectedBody = Data(repeating: 0x41, count: chunkCount * chunkSize)
        let burstServer = try LoopbackChunkedBurstFixture(chunkCount: chunkCount, chunkSize: chunkSize)
        defer { burstServer.stop() }
        let remotePort = try await burstServer.waitUntilReady()

        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        harness.connection.pumpChunkSize = chunkSize
        let session = UUID()
        let listener = DroneSessionPort(sessionID: session, port: remotePort, bindFamily: "ipv4", pid: 612, processName: "vite")
        harness.setListeners([listener], for: session)

        let opened = try await harness.store.portForwards.open(host: harness.droneID, target: listener, local: nil, launchBrowser: false)
        guard case .integer(let localPortRaw) = opened.fields?["local_port"], let localPort = UInt16(exactly: localPortRaw) else {
            Issue.record("Expected local_port")
            return
        }
        let received = try await Self.loopbackExchange(port: localPort, payload: Data("GET /burst HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        #expect(received == expectedBody)
        let outputChunksSent = harness.connection.outputChunksSent
        let ackCount = harness.connection.acknowledgeCount
        #expect(outputChunksSent >= 32)
        #expect(ackCount >= 1)
        #expect(Double(ackCount) <= Double(outputChunksSent) * 0.15)
    }

    @Test func loopbackSOCKS5ProxyAcceptsLoopbackConnectAndRejectsExternalHostsAndMismatchedUID() async throws {
        // Pure destination validator coverage.
        #expect(try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x01, addressBytes: Data([127, 0, 0, 1]), port: 3_000) == .loopback(port: 3_000, ipv6: false))
        #expect(try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x04, addressBytes: Data(repeating: 0, count: 15) + Data([1]), port: 5_173) == .loopback(port: 5_173, ipv6: true))
        #expect(try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x03, addressBytes: Data("localhost".utf8), port: 8_080) == .loopback(port: 8_080, ipv6: false))
        #expect(try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x03, addressBytes: Data("127.0.0.1".utf8), port: 8_080) == .loopback(port: 8_080, ipv6: false))
        #expect(try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x03, addressBytes: Data("::1".utf8), port: 8_080) == .loopback(port: 8_080, ipv6: true))

        #expect(throws: DroneLoopbackSOCKS5Proxy.HandshakeError.addressNotAllowed) {
            _ = try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x03, addressBytes: Data("example.com".utf8), port: 80)
        }
        #expect(throws: DroneLoopbackSOCKS5Proxy.HandshakeError.addressNotAllowed) {
            _ = try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x01, addressBytes: Data([1, 1, 1, 1]), port: 443)
        }
        #expect(throws: DroneLoopbackSOCKS5Proxy.HandshakeError.addressNotAllowed) {
            _ = try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x01, addressBytes: Data([127, 0, 0, 2]), port: 3_000)
        }
        #expect(throws: DroneLoopbackSOCKS5Proxy.HandshakeError.addressNotAllowed) {
            _ = try DroneLoopbackSOCKS5Proxy.validateConnectDestination(addressType: 0x03, addressBytes: Data("localhost.evil.com".utf8), port: 80)
        }

        // Live SOCKS5 proxy backed by ForwardTestHarness (real PROC_PIDFDSOCKETINFO same-UID verification!).
        let backend = try LoopbackHTTPFixture(body: Data("hello-via-socks5".utf8))
        defer { backend.stop() }
        let remotePort = try await backend.waitUntilReady()

        let harness = try await ForwardTestHarness()
        defer { harness.tearDown() }
        let session = UUID()
        let listener = DroneSessionPort(sessionID: session, port: remotePort, bindFamily: "ipv4", pid: 707, processName: "vite")
        harness.setListeners([listener], for: session)

        let openedProxy = try await harness.store.portForwards.openSOCKS5Proxy(host: harness.droneID, session: session)
        defer { harness.store.portForwards.closeSOCKS5Proxy(openedProxy.id, on: harness.droneID) }

        // 1. CONNECT 127.0.0.1:<remotePort> succeeds and relays HTTP response.
        let ipv4Result = try await Self.socks5ConnectExchange(
            proxyPort: openedProxy.port,
            cmd: 0x01,
            atyp: 0x01,
            address: Data([127, 0, 0, 1]),
            targetPort: remotePort,
            payload: Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        )
        #expect(ipv4Result.replyCode == 0x00)
        #expect(String(decoding: ipv4Result.body, as: UTF8.self).contains("hello-via-socks5"))

        // 2. CONNECT localhost:<remotePort> (ATYP=0x03 domain) succeeds.
        let domainResult = try await Self.socks5ConnectExchange(
            proxyPort: openedProxy.port,
            cmd: 0x01,
            atyp: 0x03,
            address: Data([UInt8("localhost".utf8.count)]) + Data("localhost".utf8),
            targetPort: remotePort,
            payload: Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        )
        #expect(domainResult.replyCode == 0x00)
        #expect(String(decoding: domainResult.body, as: UTF8.self).contains("hello-via-socks5"))

        let forwardOpensBeforeReject = harness.connection.portForwardOpenCount

        // 3. CONNECT example.com:80 is rejected fail-closed with REP=0x02 (not allowed by ruleset).
        let externalDomain = try await Self.socks5ConnectExchange(
            proxyPort: openedProxy.port,
            cmd: 0x01,
            atyp: 0x03,
            address: Data([UInt8("example.com".utf8.count)]) + Data("example.com".utf8),
            targetPort: 80,
            payload: Data()
        )
        #expect(externalDomain.replyCode == 0x02)

        // 4. CONNECT 1.1.1.1:443 is rejected fail-closed with REP=0x02.
        let externalIP = try await Self.socks5ConnectExchange(
            proxyPort: openedProxy.port,
            cmd: 0x01,
            atyp: 0x01,
            address: Data([1, 1, 1, 1]),
            targetPort: 443,
            payload: Data()
        )
        #expect(externalIP.replyCode == 0x02)

        // 5. Unsupported BIND command (0x02) is rejected with REP=0x07.
        let bindReject = try await Self.socks5ConnectExchange(
            proxyPort: openedProxy.port,
            cmd: 0x02,
            atyp: 0x01,
            address: Data([127, 0, 0, 1]),
            targetPort: remotePort,
            payload: Data()
        )
        #expect(bindReject.replyCode == 0x07)
        #expect(harness.connection.portForwardOpenCount == forwardOpensBeforeReject)

        // 6. Non-matching OS UID is rejected fail-closed before SOCKS5 greeting reply.
        let uidRejectedProxy = try DroneLoopbackSOCKS5Proxy(
            peerVerifier: { _, _ in false },
            openPipe: { _, _ in throw DroneTransportError.remoteRejected }
        )
        defer { uidRejectedProxy.stop() }
        let rejectedPort = try await uidRejectedProxy.start()
        let closedWithoutReply = try await Self.socks5GreetingRejected(proxyPort: rejectedPort)
        #expect(closedWithoutReply)
    }

    private static func socks5ConnectExchange(
        proxyPort: UInt16,
        cmd: UInt8,
        atyp: UInt8,
        address: Data,
        targetPort: UInt16,
        payload: Data
    ) async throws -> (replyCode: UInt8, body: Data) {
        try await Task.detached {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            addr.sin_port = proxyPort.bigEndian
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }

            func writeAll(_ data: Data) throws {
                try data.withUnsafeBytes { raw in
                    var off = 0
                    while off < raw.count {
                        let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                        if n > 0 { off += n } else if errno == EINTR { continue } else { throw POSIXError(.EIO) }
                    }
                }
            }
            func readExact(_ count: Int) throws -> [UInt8] {
                var out = [UInt8](repeating: 0, count: count)
                var got = 0
                while got < count {
                    let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: got), count - got) }
                    if n > 0 { got += n } else if n == 0 { throw POSIXError(.ECONNRESET) } else if errno == EINTR { continue } else { throw POSIXError(.EIO) }
                }
                return out
            }

            try writeAll(Data([0x05, 0x01, 0x00]))
            let greetingReply = try readExact(2)
            guard greetingReply == [0x05, 0x00] else { throw POSIXError(.EACCES) }

            var request = Data([0x05, cmd, 0x00, atyp])
            request.append(address)
            request.append(UInt8(targetPort >> 8))
            request.append(UInt8(targetPort & 0xFF))
            try writeAll(request)

            let reply = try readExact(10)
            guard reply[0] == 0x05 else { throw POSIXError(.EPROTO) }
            let rep = reply[1]
            guard rep == 0x00 else { return (rep, Data()) }

            if !payload.isEmpty { try writeAll(payload) }
            _ = shutdown(fd, SHUT_WR)
            var result = Data()
            var buf = [UInt8](repeating: 0, count: 4_096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 { result.append(contentsOf: buf[0 ..< n]) } else { break }
            }
            return (rep, result)
        }.value
    }

    private static func socks5GreetingRejected(proxyPort: UInt16) async throws -> Bool {
        try await Task.detached {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            addr.sin_port = proxyPort.bigEndian
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { return true }
            let greeting = Data([0x05, 0x01, 0x00])
            _ = greeting.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            var buf = [UInt8](repeating: 0, count: 16)
            let n = Darwin.read(fd, &buf, buf.count)
            return n <= 0
        }.value
    }

    // MARK: - Helpers

    private static func reserveUnusedLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { throw POSIXError(.EIO) }
        return UInt16(bigEndian: addr.sin_port)
    }

    private static func loopbackExchange(port: UInt16, payload: Data) async throws -> Data {
        try await Task.detached {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            addr.sin_port = port.bigEndian
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
            _ = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            _ = shutdown(fd, SHUT_WR)
            var result = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 { result.append(contentsOf: buf[0..<n]) } else { break }
            }
            return result
        }.value
    }
}

@MainActor
private final class ForwardTestHarness {
    let dir: URL
    let transport: ForwardFakeTransport
    let store: DroneStore
    let droneID: UUID
    var connection: ForwardFakeConnection

    init() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pilot-forward-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let firstConnection = ForwardFakeConnection()
        connection = firstConnection
        transport = ForwardFakeTransport(connection: firstConnection)
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))
        store = DroneStore(persistence: persistence, transport: transport, discovery: DroneDiscovery(allowsNetwork: false))
        droneID = try store.addManual(name: "Build Mini", host: "127.0.0.1", port: "7400")
        store.start()
        for _ in 0..<200 where store.states[droneID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(store.states[droneID]?.isConnected == true)
    }

    func setListeners(_ listeners: [DroneSessionPort], for session: UUID) {
        connection.setListeners(listeners, for: session)
    }

    func disconnect() async throws {
        transport.failConnect = true
        connection.simulateDisconnect()
        for _ in 0..<200 where store.states[droneID]?.isConnected == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(store.states[droneID]?.isConnected != true)
    }

    func reconnect(listeners: [UUID: [DroneSessionPort]]) async throws {
        let replacement = ForwardFakeConnection()
        for (session, list) in listeners { replacement.setListeners(list, for: session) }
        connection = replacement
        transport.nextConnection = replacement
        transport.failConnect = false
        store.retry(id: droneID)
        for _ in 0..<200 where store.states[droneID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(store.states[droneID]?.isConnected == true)
    }

    func tearDown() {
        store.portForwards.stop()
        store.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

@MainActor
private final class ForwardFakeTransport: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?
    var nextConnection: ForwardFakeConnection
    var failConnect = false

    init(connection: ForwardFakeConnection) { nextConnection = connection }
    func resolvePairing(requestID: UUID, approved: Bool) {}
    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        if failConnect { throw DroneTransportError.disconnected }
        return nextConnection
    }
    func revoke(droneID: UUID) async throws {}
    func fleetEnrollmentToken() throws -> String { "blau-drone-enroll-v1:test" }
    func rotateFleetEnrollmentToken() throws -> String { "blau-drone-enroll-v1:test" }
    func activeFleetTag() -> String? { nil }
}

private final class ForwardFakeConnection: DroneConnection, @unchecked Sendable {
    let peer = DroneAuthenticatedPeer(
        identityFingerprint: "test-fingerprint",
        hardware: .unknown,
        hello: DroneHello(
            supportedVersions: [1],
            capabilities: DroneProtocol.supportedCapabilities,
            selectedVersion: 1
        )
    )
    private let lock = NSLock()
    private var listenersBySession: [UUID: [DroneSessionPort]] = [:]
    private var incoming: [DroneEnvelope] = []
    private var waiter: CheckedContinuation<DroneEnvelope, any Error>?
    private var closed = false
    private var sockets: [UUID: NWConnection] = [:]
    private var pendingStreams: [UUID: (port: UInt16, ipv6: Bool)] = [:]
    private let queue = DispatchQueue(label: "test.pilot.forward.fake")
    private var portOverride: [UInt16: UInt16] = [:]
    private var _acknowledgeCount = 0
    private var _outputChunksSent = 0
    private var _portForwardOpenCount = 0
    private var _pumpChunkSize = 32_768

    var acknowledgeCount: Int { lock.withLock { _acknowledgeCount } }
    var outputChunksSent: Int { lock.withLock { _outputChunksSent } }
    var portForwardOpenCount: Int { lock.withLock { _portForwardOpenCount } }
    var pumpChunkSize: Int {
        get { lock.withLock { _pumpChunkSize } }
        set { lock.withLock { _pumpChunkSize = max(1, newValue) } }
    }

    func setPortOverride(_ from: UInt16, to: UInt16) {
        lock.withLock { portOverride[from] = to }
    }

    func setListeners(_ listeners: [DroneSessionPort], for session: UUID) {
        lock.withLock { listenersBySession[session] = listeners }
    }

    func simulateDisconnect() {
        close()
    }

    func send(_ envelope: DroneEnvelope) async throws {
        if lock.withLock({ closed }) { throw DroneTransportError.disconnected }
        switch envelope.kind {
        case .ports:
            guard let session = envelope.sessionID else { return }
            let list = lock.withLock { listenersBySession[session.rawValue] ?? [] }
            enqueue(DroneEnvelope(kind: .portsResult, requestID: envelope.requestID, sessionID: session, body: .ports(DronePortList(list))))
        case .portForwardOpen:
            guard let reqID = envelope.requestID, case .forwardPort(let target) = envelope.body else { return }
            let streamID = DroneSessionID()
            let actualPort = lock.withLock { () -> UInt16 in
                _portForwardOpenCount += 1
                return portOverride[target.port] ?? target.port
            }
            lock.withLock { pendingStreams[streamID.rawValue] = (actualPort, target.bindFamily == "ipv6") }
            enqueue(DroneEnvelope(kind: .portForwardReady, requestID: reqID, sessionID: streamID))
        case .acknowledge:
            lock.withLock { _acknowledgeCount += 1 }
        case .attach:
            guard let reqID = envelope.requestID, let session = envelope.sessionID else { return }
            let streamSpec = lock.withLock { pendingStreams.removeValue(forKey: session.rawValue) }
            enqueue(DroneEnvelope(kind: .attached, requestID: reqID, sessionID: session))
            if let streamSpec {
                startStream(id: session, port: streamSpec.port, ipv6: streamSpec.ipv6)
            }
        case .input:
            guard let reqID = envelope.requestID, let session = envelope.sessionID, case .input(let body) = envelope.body else { return }
            if let conn = lock.withLock({ sockets[session.rawValue] }) {
                if !body.data.isEmpty {
                    conn.send(content: body.data, completion: .contentProcessed { _ in })
                }
                if body.isFinal == true {
                    conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                }
            }
            enqueue(DroneEnvelope(kind: .ack, requestID: reqID, sessionID: session))
        case .close:
            guard let reqID = envelope.requestID, let session = envelope.sessionID else { return }
            let conn = lock.withLock { sockets.removeValue(forKey: session.rawValue) }
            conn?.cancel()
            enqueue(DroneEnvelope(kind: .closed, requestID: reqID, sessionID: session))
        default:
            break
        }
    }

    private func startStream(id: DroneSessionID, port: UInt16, ipv6: Bool) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: ipv6 ? .ipv6(.loopback) : .ipv4(.loopback), port: nwPort, using: .tcp)
        lock.withLock { sockets[id.rawValue] = conn }
        conn.start(queue: queue)
        pump(conn, id: id, sequence: 0, offset: 0)
    }

    private func pump(_ conn: NWConnection, id: DroneSessionID, sequence: UInt64, offset: UInt64) {
        let maxLen = pumpChunkSize
        conn.receive(minimumIncompleteLength: 1, maximumLength: maxLen) { [weak self] data, _, done, error in
            guard let self else { return }
            var nextSeq = sequence
            var nextOff = offset
            if let data, !data.isEmpty {
                self.lock.withLock { self._outputChunksSent += 1 }
                self.enqueue(DroneEnvelope(kind: .output, sessionID: id, body: .output(DroneOutputBody(
                    sequence: nextSeq, offset: nextOff, data: data, isFinal: done || error != nil
                ))))
                nextSeq += 1
                nextOff += UInt64(data.count)
                if done || error != nil { return }
            } else if done || error != nil {
                self.enqueue(DroneEnvelope(kind: .output, sessionID: id, body: .output(DroneOutputBody(
                    sequence: nextSeq, offset: nextOff, data: Data(), isFinal: true
                ))))
                return
            }
            self.pump(conn, id: id, sequence: nextSeq, offset: nextOff)
        }
    }

    private func enqueue(_ envelope: DroneEnvelope) {
        let pending = lock.withLock { () -> CheckedContinuation<DroneEnvelope, any Error>? in
            guard !closed else { return nil }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            incoming.append(envelope)
            return nil
        }
        pending?.resume(returning: envelope)
    }

    func receive() async throws -> DroneEnvelope {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<DroneEnvelope, any Error>? = lock.withLock {
                if !incoming.isEmpty { return .success(incoming.removeFirst()) }
                if closed { return .failure(DroneTransportError.disconnected) }
                waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }

    func close() {
        let (pending, activeSockets) = lock.withLock { () -> (CheckedContinuation<DroneEnvelope, any Error>?, [NWConnection]) in
            closed = true
            let w = waiter
            waiter = nil
            let s = Array(sockets.values)
            sockets.removeAll()
            return (w, s)
        }
        activeSockets.forEach { $0.cancel() }
        pending?.resume(throwing: DroneTransportError.disconnected)
    }
}

private final class LoopbackHTTPFixture: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.pilot.http.fixture")
    private let lock = NSLock()
    private var readyPort: UInt16?
    private var waiters: [CheckedContinuation<UInt16, Error>] = []

    init(body: Data) throws {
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
        let response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
        listener.newConnectionHandler = { [queue] conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    conn.cancel()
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

private final class AckCursorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DroneTerminalCursor] = []
    var cursors: [DroneTerminalCursor] { lock.withLock { recorded } }
    func record(_ cursor: DroneTerminalCursor) { lock.withLock { recorded.append(cursor) } }
}

private final class LoopbackChunkedBurstFixture: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.pilot.burst.fixture")
    private let lock = NSLock()
    private var readyPort: UInt16?
    private var waiters: [CheckedContinuation<UInt16, Error>] = []
    private var connections: [NWConnection] = []

    init(chunkCount: Int, chunkSize: Int) throws {
        let params = DronePortForwards.makeTCPParameters()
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
        let chunk = Data(repeating: 0x41, count: chunkSize)
        listener.newConnectionHandler = { [weak self, queue] conn in
            self?.lock.withLock { self?.connections.append(conn) }
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { _, _, _, _ in
                for _ in 0 ..< chunkCount {
                    conn.send(content: chunk, completion: .contentProcessed { _ in })
                }
                conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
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

    func stop() {
        listener.cancel()
        let active = lock.withLock { () -> [NWConnection] in
            defer { connections.removeAll() }
            return connections
        }
        active.forEach { $0.cancel() }
    }
}
