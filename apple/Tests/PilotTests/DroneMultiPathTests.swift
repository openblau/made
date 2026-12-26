import CryptoKit
import Foundation
import Network
import Testing
@testable import Pilot

@Suite("DRONE-REX-01 Multi-Path Racing, Endpoint Merge, Make-Before-Break & Factory Gating")
struct DroneMultiPathTests {
    @Test("DroneStore.applyDiscoveredCandidates merges Bonjour + Tailscale endpoints up to maxEndpoints=8")
    @MainActor
    func applyDiscoveredCandidatesMergesEndpointsAndCapsAtMax() async throws {
        let dir = try makeTempDir("merge-endpoints")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))

        let tailscaleV4 = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        let tailscaleV6 = DroneEndpoint.hostPort(host: "fd7a:115c:a1e0::10", port: 9_443)
        let lanIP = DroneEndpoint.hostPort(host: "192.168.1.40", port: 9_443)
        let oldBonjour = DroneEndpoint.bonjour(name: "mini-old", type: "_blau-drone._tcp", domain: "local.")
        let newBonjour = DroneEndpoint.bonjour(name: "mini-new", type: "_blau-drone._tcp", domain: "local.")

        var saved = DroneRecord(
            name: "Mini",
            endpoints: [oldBonjour, tailscaleV4, tailscaleV6, lanIP],
            discoveryID: "mini-discovery-id"
        )
        saved.verifiedIdentityFingerprint = "fp-mini"
        try persistence.save([saved])

        let transport = MultiPathFakeTransport(fingerprint: "fp-mini")
        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(sleep: { _ in throw CancellationError() })
        )
        store.applyDiscoveredCandidates([
            DroneDiscoveryCandidate(
                id: "mini-discovery-id",
                displayName: "Mini",
                endpoint: newBonjour,
                advertisedProtocolVersions: [1]
            ),
        ])

        let updated = try #require(store.records.first)
        #expect(updated.endpoints == [newBonjour, tailscaleV4, tailscaleV6, lanIP])
        #expect(try persistence.load().first?.endpoints == [newBonjour, tailscaleV4, tailscaleV6, lanIP])

        // Cap at DroneRecord.maxEndpoints = 8 when 8 hostPort endpoints already exist.
        let eightHostPorts = (1 ... DroneRecord.maxEndpoints).map {
            DroneEndpoint.hostPort(host: "100.64.0.\($0)", port: 9_443)
        }
        let fullRecord = DroneRecord(name: "Full", endpoints: eightHostPorts, discoveryID: "full-id")
        let mergedFull = fullRecord.mergingDiscoveredEndpoint(newBonjour)
        #expect(mergedFull.count == DroneRecord.maxEndpoints)
        #expect(mergedFull.first == newBonjour)
        #expect(Set(mergedFull).count == DroneRecord.maxEndpoints)
        #expect(mergedFull.dropFirst().elementsEqual(eightHostPorts.prefix(DroneRecord.maxEndpoints - 1)))
    }

    @Test("Happy-Eyeballs races LAN with 200ms head-start ahead of Tailscale and keeps requestPairing sequential")
    @MainActor
    func happyEyeballsStaggeredRacingAndSequentialPairing() async throws {
        let bonjour = DroneEndpoint.bonjour(name: "mini-lan", type: "_blau-drone._tcp", domain: "local.")
        let tailscale = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        #expect(bonjour.isLANPreferred)
        #expect(!tailscale.isLANPreferred)
        #expect(DroneSupervisorTiming().happyEyeballsHeadStart == .milliseconds(200))

        // Out-of-order endpoints [tailscale, bonjour] must still put bonjour first.
        #expect(DroneWorkerSupervisor.orderedEndpointsForHappyEyeballs([tailscale, bonjour]) == [bonjour, tailscale])

        // 1. LAN hangs -> Tailscale launches after head-start, wins, and cancels LAN cleanly.
        let transport = MultiPathFakeTransport(fingerprint: "fp-pinned")
        transport.behaviorByEndpoint[bonjour] = .hangUntilCancelled
        transport.behaviorByEndpoint[tailscale] = .succeed(route: DroneTransportRouteSnapshot(
            interfaceType: .other,
            interfaceName: "utun7",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            interfaceMTU: 1_280
        ))
        var record = DroneRecord(name: "Mini", endpoints: [tailscale, bonjour])
        record.verifiedIdentityFingerprint = "fp-pinned"

        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                happyEyeballsHeadStart: .milliseconds(80)
            ),
            onUpdate: { _ in }
        )
        supervisor.start()
        defer { supervisor.stop() }

        let connected = await waitUntil { supervisor.state.isConnected }
        #expect(connected)
        #expect(transport.startedEndpoints == [bonjour, tailscale])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].raceToken != nil)
        #expect(transport.requests[0].raceToken == transport.requests[1].raceToken)
        let launchDelta = transport.requestTimestamps[1] - transport.requestTimestamps[0]
        #expect(launchDelta >= .milliseconds(60))
        #expect(supervisor.diagnostics.lastEndpoint == tailscale)
        #expect(supervisor.diagnostics.routeSnapshot?.hasLowMTUWarning == true)
        let lanCancelled = await waitUntil { transport.cancelledEndpoints.contains(bonjour) }
        #expect(lanCancelled)

        // 2. Interactive requestPairing == true MUST stay strictly sequential (maxConcurrent == 1, raceToken == nil).
        let pairingTransport = MultiPathFakeTransport(fingerprint: "fp-pinned")
        pairingTransport.behaviorByEndpoint[bonjour] = .failAfter(.milliseconds(40), .disconnected)
        pairingTransport.behaviorByEndpoint[tailscale] = .succeed(route: nil)
        let pairingSupervisor = DroneWorkerSupervisor(
            record: record,
            transport: pairingTransport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                happyEyeballsHeadStart: .milliseconds(10)
            ),
            onUpdate: { _ in }
        )
        pairingSupervisor.retry(requestPairing: true)
        defer { pairingSupervisor.stop() }
        let paired = await waitUntil { pairingSupervisor.state.isConnected }
        #expect(paired)
        #expect(pairingTransport.maxConcurrentConnects == 1)
        #expect(pairingTransport.requests.allSatisfy { $0.raceToken == nil && $0.requestPairing })
    }

    @Test("Make-before-break LAN promotion keeps active Tailscale generation alive until LAN authenticates")
    @MainActor
    func makeBeforeBreakPromotionOnBonjourAndBetterPath() async throws {
        let dir = try makeTempDir("mbb-promotion")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))

        let bonjour = DroneEndpoint.bonjour(name: "mini-lan", type: "_blau-drone._tcp", domain: "local.")
        let tailscale = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        var saved = DroneRecord(name: "Mini", endpoints: [tailscale], discoveryID: "mini-lan-id")
        saved.verifiedIdentityFingerprint = "fp-mini"
        try persistence.save([saved])

        let lanRoute = DroneTransportRouteSnapshot(
            interfaceType: .wifi,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            interfaceMTU: 1_500
        )
        let transport = MultiPathFakeTransport(fingerprint: "fp-mini")
        transport.behaviorByEndpoint[tailscale] = .succeed(route: nil)
        transport.behaviorByEndpoint[bonjour] = .pausedUntilReleased(route: lanRoute)

        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                upgradeProbeCooldown: .zero
            )
        )
        store.start()
        defer { store.stop() }

        #expect(await waitUntil { store.states[saved.id]?.isConnected == true })
        let tailscaleConn = try #require(transport.createdConnections.first)
        let initialGeneration = try #require(store.diagnostics[saved.id]?.generation)
        #expect(store.diagnostics[saved.id]?.lastEndpoint == tailscale)

        // Bonjour discovers LAN endpoint while connected over Tailscale -> probe starts make-before-break.
        store.applyDiscoveredCandidates([
            DroneDiscoveryCandidate(
                id: "mini-lan-id",
                displayName: "Mini",
                endpoint: bonjour,
                advertisedProtocolVersions: [1]
            ),
        ])
        #expect(await waitUntil { transport.hasPausedUpgradeProbe(for: bonjour) })
        // Active Tailscale generation MUST NOT be dropped while LAN probe is still authenticating!
        #expect(store.states[saved.id]?.isConnected == true)
        #expect(store.diagnostics[saved.id]?.generation == initialGeneration)
        #expect(tailscaleConn.closeCount == 0)
        #expect(transport.requests.last?.isUpgradeProbe == true)

        // Release LAN probe -> promotes seamlessly, updates routeSnapshot, then closes old Tailscale socket.
        transport.releasePausedUpgradeProbe(for: bonjour)
        #expect(await waitUntil { store.diagnostics[saved.id]?.lastEndpoint == bonjour })
        #expect(store.states[saved.id]?.isConnected == true)
        #expect((store.diagnostics[saved.id]?.generation ?? 0) > initialGeneration)
        #expect(store.diagnostics[saved.id]?.routeSnapshot == lanRoute)
        #expect(await waitUntil { tailscaleConn.closeCount > 0 })
        #expect(store.records.first?.endpoints == [bonjour, tailscale])

        // Also test betterPathUpdateHandler directly on DroneWorkerSupervisor when LAN probe fails vs succeeds.
        let bpTransport = MultiPathFakeTransport(fingerprint: "fp-mini")
        bpTransport.behaviorByEndpoint[tailscale] = .succeed(route: nil)
        bpTransport.behaviorByEndpoint[bonjour] = .failAfter(.milliseconds(10), .disconnected)
        var bpRecord = DroneRecord(name: "Mini", endpoints: [tailscale, bonjour])
        bpRecord.verifiedIdentityFingerprint = "fp-mini"

        let bpSupervisor = DroneWorkerSupervisor(
            record: bpRecord,
            transport: bpTransport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                happyEyeballsHeadStart: .milliseconds(20),
                upgradeProbeCooldown: .zero
            ),
            onUpdate: { _ in }
        )
        bpSupervisor.start()
        defer { bpSupervisor.stop() }
        #expect(await waitUntil { bpSupervisor.state.isConnected && bpSupervisor.diagnostics.lastEndpoint == tailscale })
        let activeTS = try #require(bpTransport.createdConnections.last)
        let activeGen = bpSupervisor.currentGeneration

        // Failed betterPath LAN probe MUST preserve active Tailscale generation untouched.
        activeTS.fireBetterPathAvailable()
        #expect(await waitUntil { bpTransport.requests.contains(where: { $0.isUpgradeProbe }) })
        try await Task.sleep(for: .milliseconds(50))
        #expect(bpSupervisor.currentGeneration == activeGen)
        #expect(activeTS.closeCount == 0)

        // Succeeding betterPath LAN probe promotes make-before-break.
        bpTransport.behaviorByEndpoint[bonjour] = .succeed(route: lanRoute)
        activeTS.fireBetterPathAvailable()
        #expect(await waitUntil { bpSupervisor.diagnostics.lastEndpoint == bonjour })
        #expect(bpSupervisor.state.isConnected)
        #expect(bpSupervisor.currentGeneration > activeGen)
        #expect(await waitUntil { activeTS.closeCount > 0 })
    }

    @Test("DroneLANTransportFactory.resolveEndpoint loads persisted tailnetDomain before resolving MagicDNS")
    @MainActor
    func factoryResolveEndpointEliminatesStartupTailnetDomainRace() async throws {
        let dir = try makeTempDir("tailnet-race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("tailscale-hosts.json")

        let writer = DroneTailscaleResolver(storageURL: storageURL)
        try await writer.setTailnetDomain("my-fleet.ts.net")

        // Brand-new resolver instance — intentionally do NOT call loadSavedHosts() first!
        let coldResolver = DroneTailscaleResolver(storageURL: storageURL)
        let storage = MultiPathMemoryStorage()
        let factory = DroneLANTransportFactory(
            identityStore: DroneIdentityStore(role: .controller, storage: storage),
            pairingStore: DronePairingStore(role: .controller, storage: storage),
            tailscaleResolver: coldResolver
        )
        let resolved = try #require(
            try await factory.resolveEndpoint(.hostPort(host: "mini-2", port: 9_443))
        )
        #expect(resolved.host == "mini-2.my-fleet.ts.net")
        #expect(resolved.port == 9_443)
        #expect(resolved.addressKind == .magicDNS)
    }

    @Test("DroneLANTransportFactory.connect never runs speculative BLAUDRONEPAIR2 on pre-TCP .disconnected")
    @MainActor
    func factoryGatesAutoEnrollAwayFromDisconnected() async throws {
        // 1. Pre-TCP ECONNREFUSED with fleet key present: must NOT open a second attempt.
        let closedPort = try allocateClosedLoopbackPort()

        let storage = MultiPathMemoryStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let fleetStore = DroneFleetEnrollmentKeyStore(storage: storage)
        let enrollmentKey = try fleetStore.loadOrCreate()
        let peerID = DronePeerID()
        let oldWorkerPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        let oldWorkerKey = oldWorkerPrivateKey.publicKey
        try pairings.approve(oldWorkerKey, for: peerID, replacing: nil)

        let transport = DroneLANTransport(
            role: .controller,
            identityStore: identity,
            pairingStore: pairings,
            connectTimeout: 2,
            tailscaleHintProvider: nil
        )
        let factory = DroneLANTransportFactory(
            transport: transport,
            identityStore: identity,
            pairingStore: pairings,
            enrollmentKeyStore: fleetStore
        )

        let verifiedRequest = DroneTransportRequest(
            droneID: peerID.rawValue,
            endpoint: .hostPort(host: "127.0.0.1", port: closedPort),
            expectedIdentityFingerprint: oldWorkerKey.rawRepresentation.base64EncodedString(),
            hello: DroneLANTransport.defaultHello
        )
        do {
            _ = try await factory.connect(verifiedRequest)
            Issue.record("Expected closed port to throw .disconnected")
        } catch DroneTransportError.disconnected {
            #expect(factory.lastConnectStage(for: peerID.rawValue) == .tcpConnect)
        }

        // 2. Post-TCP Noise rejection WITHOUT matching Bonjour fleetTag must NOT trigger speculative BLAUDRONEPAIR2.
        let resetWorkerStorage = MultiPathMemoryStorage()
        let controllerKey = try identity.loadOrCreate()
        let controllerID = try identity.loadOrCreatePeerID()
        let resetWorker = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: resetWorkerStorage),
            pairingStore: DronePairingStore(role: .worker, storage: resetWorkerStorage),
            trustedControllers: [DroneTrustedPeerPolicy(
                controllerID: controllerID,
                publicKey: controllerKey.publicKey,
                enrollmentKey: enrollmentKey
            )],
            tailscaleHintProvider: nil,
            priorLocalKey: oldWorkerPrivateKey
        )
        let portBox = LockedBox<UInt16?>(nil)
        resetWorker.onEvent = { event in
            if case .listening(let bound) = event { portBox.set(bound) }
        }
        resetWorker.startListening()
        defer { resetWorker.stop() }
        #expect(await waitUntil { portBox.get() != nil })
        let workerPort = try #require(portBox.get())

        var noTagRequest = verifiedRequest
        noTagRequest.endpoint = .hostPort(host: "127.0.0.1", port: workerPort)
        do {
            _ = try await factory.connect(noTagRequest)
            Issue.record("Expected hostPort without matching Bonjour fleetTag not to run speculative BLAUDRONEPAIR2")
        } catch DroneTransportError.disconnected {
            #expect(factory.lastConnectStage(for: peerID.rawValue) == .noiseHandshake)
        }

        noTagRequest.autoEnroll = true
        do {
            _ = try await factory.connect(noTagRequest)
            Issue.record("Enrollment intent alone must not retry a disconnected pinned endpoint")
        } catch DroneTransportError.disconnected {}
        noTagRequest.autoEnroll = false

        // 3. Matching Bonjour fleetTag on post-TCP rejection DOES run BLAUDRONEPAIR2 and succeeds
        // when the worker presents a valid BLAUDRONEPAIR3 prior-key rotation proof.
        var matchingTagRequest = noTagRequest
        matchingTagRequest.bonjourFleetTag = DroneFleetEnrollment.fleetTag(for: enrollmentKey)
        let enrolledConn = try await factory.connect(matchingTagRequest)
        defer { enrolledConn.close() }
        #expect(enrolledConn.peer.authenticatedViaFleetEnrollment)
        #expect(enrolledConn.peer.verifiedKeyRotation)
        #expect(enrolledConn.routeSnapshot?.interfaceType == .loopback)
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

    private func makeTempDir(_ suffix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-multipath-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(3), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}

private final class MultiPathMemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

@MainActor
private final class MultiPathFakeTransport: DroneTransportFactory {
    enum Behavior {
        case succeed(route: DroneTransportRouteSnapshot?)
        case failAfter(Duration, DroneTransportError)
        case hangUntilCancelled
        case pausedUntilReleased(route: DroneTransportRouteSnapshot?)
    }

    let fingerprint: String
    var behaviorByEndpoint: [DroneEndpoint: Behavior] = [:]
    private(set) var requests: [DroneTransportRequest] = []
    private(set) var requestTimestamps: [ContinuousClock.Instant] = []
    private(set) var startedEndpoints: [DroneEndpoint] = []
    private(set) var cancelledEndpoints: [DroneEndpoint] = []
    private(set) var createdConnections: [MultiPathFakeConnection] = []
    private(set) var maxConcurrentConnects = 0
    private var activeConnects = 0
    private var pausedProbes: [DroneEndpoint: (route: DroneTransportRouteSnapshot?, continuation: CheckedContinuation<any DroneConnection, any Error>)] = [:]

    init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    func hasPausedUpgradeProbe(for endpoint: DroneEndpoint) -> Bool {
        pausedProbes[endpoint] != nil
    }

    func releasePausedUpgradeProbe(for endpoint: DroneEndpoint) {
        guard let paused = pausedProbes.removeValue(forKey: endpoint) else { return }
        let connection = MultiPathFakeConnection(
            fingerprint: fingerprint,
            routeSnapshot: paused.route
        )
        createdConnections.append(connection)
        paused.continuation.resume(returning: connection)
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        requests.append(request)
        requestTimestamps.append(.now)
        startedEndpoints.append(request.endpoint)
        activeConnects += 1
        maxConcurrentConnects = max(maxConcurrentConnects, activeConnects)
        defer { activeConnects -= 1 }

        switch behaviorByEndpoint[request.endpoint] ?? .failAfter(.zero, .connectionFailed) {
        case .succeed(let route):
            let conn = MultiPathFakeConnection(fingerprint: fingerprint, routeSnapshot: route)
            createdConnections.append(conn)
            return conn
        case .failAfter(let delay, let error):
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
            throw error
        case .hangUntilCancelled:
            do {
                try await Task.sleep(for: .seconds(60))
                throw DroneTransportError.timedOut
            } catch is CancellationError {
                cancelledEndpoints.append(request.endpoint)
                throw CancellationError()
            }
        case .pausedUntilReleased(let route):
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    pausedProbes[request.endpoint] = (route, continuation)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if let paused = self?.pausedProbes.removeValue(forKey: request.endpoint) {
                        self?.cancelledEndpoints.append(request.endpoint)
                        paused.continuation.resume(throwing: CancellationError())
                    }
                }
            }
        }
    }

    func revoke(droneID: UUID) async throws {}
}

private final class MultiPathFakeConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let lock = NSLock()
    private var snapshot: DroneTransportRouteSnapshot?
    private var routeHandler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?
    private var betterPathHandler: (@Sendable () -> Void)?
    private var receiver: CheckedContinuation<DroneEnvelope, any Error>?
    private var closes = 0

    var routeSnapshot: DroneTransportRouteSnapshot? { lock.withLock { snapshot } }
    var closeCount: Int { lock.withLock { closes } }

    init(fingerprint: String, routeSnapshot: DroneTransportRouteSnapshot?) {
        self.peer = DroneAuthenticatedPeer(
            identityFingerprint: fingerprint,
            hardware: .unknown,
            hello: DroneHello(selectedVersion: 1)
        )
        self.snapshot = routeSnapshot
    }

    func setOnRouteUpdate(_ handler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?) {
        lock.withLock { routeHandler = handler }
    }

    func setOnBetterPathAvailable(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { betterPathHandler = handler }
    }

    func fireBetterPathAvailable() {
        let handler = lock.withLock { betterPathHandler }
        handler?()
    }

    func send(_ envelope: DroneEnvelope) async throws {}

    func receive() async throws -> DroneEnvelope {
        try await withCheckedThrowingContinuation { continuation in
            let alreadyClosed = lock.withLock { () -> Bool in
                if closes > 0 { return true }
                receiver = continuation
                return false
            }
            if alreadyClosed {
                continuation.resume(throwing: DroneTransportError.disconnected)
            }
        }
    }

    func close() {
        let pending = lock.withLock { () -> CheckedContinuation<DroneEnvelope, any Error>? in
            closes += 1
            defer { receiver = nil }
            return receiver
        }
        pending?.resume(throwing: DroneTransportError.disconnected)
    }
}
