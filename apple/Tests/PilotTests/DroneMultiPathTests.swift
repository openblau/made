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

    @Test("DroneLANTransportFactory falls back to <=32 capabilities for legacy droned peers while preserving full capabilities for modern peers")
    @MainActor
    func factoryFallsBackToLegacyCapabilitiesAgainstLegacy32CapWorker() async throws {
        let storage = MultiPathMemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: storage)
        let controllerPairings = DronePairingStore(role: .controller, storage: storage)
        let controllerKey = try controllerIdentity.loadOrCreate()

        // 1. Simulate a legacy Drone 0.0.8 droned that strictly rejects DroneHello with >32 capabilities.
        let legacyWorkerKey = Curve25519.KeyAgreement.PrivateKey()
        let legacyPeerID = DronePeerID()
        try controllerPairings.approve(legacyWorkerKey.publicKey, for: legacyPeerID, replacing: nil)

        let legacyWorkerCaps = ["binary.v1", "fleet.v1", "pipe.v1", "pipe.v2", "terminal.v1", "tools.v1"]
        let legacyServer = try LegacyCap32DroneListener(
            workerKey: legacyWorkerKey,
            allowedController: controllerKey.publicKey,
            workerCapabilities: legacyWorkerCaps
        )
        defer { legacyServer.stop() }
        #expect(await waitUntil { legacyServer.listeningPort != nil })
        let legacyPort = try #require(legacyServer.listeningPort)

        let transport = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings,
            connectTimeout: 2,
            tailscaleHintProvider: nil
        )
        let factory = DroneLANTransportFactory(
            transport: transport,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings
        )

        let legacyConn = try await factory.connect(DroneTransportRequest(
            droneID: legacyPeerID.rawValue,
            endpoint: .hostPort(host: "127.0.0.1", port: legacyPort),
            expectedIdentityFingerprint: legacyWorkerKey.publicKey.rawRepresentation.base64EncodedString(),
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        ))
        defer { legacyConn.close() }

        #expect(legacyConn.peer.hello.selectedVersion == 1)
        #expect(legacyConn.peer.hello.capabilities == legacyWorkerCaps)
        let observedCounts = legacyServer.observedCapabilityCounts
        #expect(observedCounts.count == 2)
        #expect(observedCounts[0] > DroneLimits.legacyMaxCapabilities)
        #expect(observedCounts[1] <= DroneLimits.legacyMaxCapabilities)

        // 2. Modern worker (maxCapabilities = 64) succeeds on the first attempt with full capabilities.
        let modernStorage = MultiPathMemoryStorage()
        let modernIdentity = DroneIdentityStore(role: .worker, storage: modernStorage)
        let modernPairings = DronePairingStore(role: .worker, storage: modernStorage)
        let modernWorkerKey = try modernIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        try modernPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)

        let modernPeerID = DronePeerID()
        try controllerPairings.approve(modernWorkerKey.publicKey, for: modernPeerID, replacing: nil)

        let modernWorker = DroneLANTransport(
            role: .worker,
            identityStore: modernIdentity,
            pairingStore: modernPairings,
            tailscaleHintProvider: nil
        )
        let modernPortBox = LockedBox<UInt16?>(nil)
        modernWorker.onEvent = { event in
            if case .listening(let port) = event { modernPortBox.set(port) }
        }
        modernWorker.startListening()
        defer { modernWorker.stop() }
        #expect(await waitUntil { modernPortBox.get() != nil })
        let modernPort = try #require(modernPortBox.get())

        let modernConn = try await factory.connect(DroneTransportRequest(
            droneID: modernPeerID.rawValue,
            endpoint: .hostPort(host: "127.0.0.1", port: modernPort),
            expectedIdentityFingerprint: modernWorkerKey.publicKey.rawRepresentation.base64EncodedString(),
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        ))
        defer { modernConn.close() }

        #expect(modernConn.peer.hello.capabilities.contains(DroneProtocol.flowV2Capability))
        #expect(modernConn.peer.hello.capabilities.contains(DroneProtocol.transferV2Capability))
        #expect(modernConn.peer.hello.capabilities.contains(DroneProtocol.execV1Capability))
        #if os(macOS)
        #expect(modernConn.peer.hello.capabilities.contains(DroneProtocol.displayV1Capability))
        #endif
    }

    @Test("Post-wake 2s Tailscale connection hedging recovers from blackholed first attempt and stays off for fast or LAN routes")
    @MainActor
    func postWakeTailscaleConnectionHedging() async throws {
        #expect(DroneWorkerSupervisor.defaultPostWakeTailscaleHedgeDelay == .seconds(2))
        let tailscale = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        let lan = DroneEndpoint.hostPort(host: "192.168.1.40", port: 9_443)
        #expect(DroneWorkerSupervisor.isTailscaleEndpoint(tailscale))
        #expect(DroneWorkerSupervisor.isTailscaleEndpoint(.hostPort(host: "mini.tailnet.ts.net", port: 9_443)))
        #expect(!DroneWorkerSupervisor.isTailscaleEndpoint(lan))

        // 1. After networkDidRecover(), first Tailscale attempt blackholes -> 2s hedge launches second attempt & wins.
        let transport = MultiPathFakeTransport(fingerprint: "fp-wake")
        transport.behaviorQueueByEndpoint[tailscale] = [
            .failAfter(.zero, .disconnected), // Initial pre-wake failure puts supervisor offline with retryAttempt
            .hangUntilCancelled, // Post-wake Attempt #1 blackholes
            .succeed(route: nil), // Post-wake hedged Attempt #2 wins immediately
        ]
        var record = DroneRecord(name: "Mini", endpoints: [tailscale])
        record.verifiedIdentityFingerprint = "fp-wake"

        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                sleep: { duration in try await Task.sleep(for: duration) }
            ),
            onUpdate: { _ in }
        )
        supervisor.postWakeTailscaleHedgeDelay = .milliseconds(60)
        supervisor.start()
        defer { supervisor.stop() }

        #expect(await waitUntil {
            if case .offline(_, .some) = supervisor.state { return true }
            return false
        })
        let requestsBeforeWake = transport.requests.count
        supervisor.networkDidRecover()

        #expect(await waitUntil { supervisor.state.isConnected })
        let wakeRequests = Array(transport.requests.dropFirst(requestsBeforeWake))
        #expect(wakeRequests.count == 2)
        #expect(wakeRequests[0].raceToken != nil)
        #expect(wakeRequests[0].raceToken == wakeRequests[1].raceToken)
        #expect(transport.cancelledEndpoints.contains(tailscale))
        #expect(supervisor.diagnostics.entries.contains { $0.event.contains("hedging post-wake Tailscale") })

        // 2. Fast post-wake Tailscale connect completes before hedge delay -> never spawns second attempt.
        let fastTransport = MultiPathFakeTransport(fingerprint: "fp-fast")
        fastTransport.behaviorQueueByEndpoint[tailscale] = [
            .failAfter(.zero, .disconnected),
            .succeed(route: nil),
        ]
        var fastRecord = DroneRecord(name: "Fast", endpoints: [tailscale])
        fastRecord.verifiedIdentityFingerprint = "fp-fast"
        let fastSupervisor = DroneWorkerSupervisor(
            record: fastRecord,
            transport: fastTransport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in }
        )
        fastSupervisor.postWakeTailscaleHedgeDelay = .milliseconds(120)
        fastSupervisor.start()
        defer { fastSupervisor.stop() }
        #expect(await waitUntil {
            if case .offline(_, .some) = fastSupervisor.state { return true }
            return false
        })
        let beforeFastWake = fastTransport.requests.count
        fastSupervisor.networkDidRecover()
        #expect(await waitUntil { fastSupervisor.state.isConnected })
        try await Task.sleep(for: .milliseconds(160))
        #expect(fastTransport.requests.count - beforeFastWake == 1)

        // 3. Non-Tailscale LAN endpoint does NOT hedge after wake.
        let lanTransport = MultiPathFakeTransport(fingerprint: "fp-lan")
        lanTransport.behaviorQueueByEndpoint[lan] = [
            .failAfter(.zero, .disconnected),
            .hangUntilCancelled,
        ]
        var lanRecord = DroneRecord(name: "LAN", endpoints: [lan])
        lanRecord.verifiedIdentityFingerprint = "fp-lan"
        let lanSupervisor = DroneWorkerSupervisor(
            record: lanRecord,
            transport: lanTransport,
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            onUpdate: { _ in }
        )
        lanSupervisor.postWakeTailscaleHedgeDelay = .milliseconds(40)
        lanSupervisor.start()
        defer { lanSupervisor.stop() }
        #expect(await waitUntil {
            if case .offline(_, .some) = lanSupervisor.state { return true }
            return false
        })
        let beforeLanWake = lanTransport.requests.count
        lanSupervisor.networkDidRecover()
        try await Task.sleep(for: .milliseconds(120))
        #expect(lanTransport.requests.count - beforeLanWake == 1)
    }

    @Test("Learned direct endpoints validate strictly, reject identity mismatches, and promote Tailscale to LAN make-before-break")
    @MainActor
    func learnedDirectEndpointsValidateAndPromoteToLAN() async throws {
        // 1. Resolver validation filters malformed/disallowed/loopback/link-local and prioritizes LAN before Tailscale.
        let validated = DroneTailscaleResolver.validateLearnedDirectEndpoints([
            "100.64.0.10:9443",
            "127.0.0.1:9443",
            "169.254.1.20:9443",
            "0.0.0.0:9443",
            "bad host/path",
            "192.168.1.42:9443",
            "192.168.1.42:9443",
            "fd7a:115c:a1e0::10",
        ])
        #expect(validated.map(\.host) == ["192.168.1.42", "100.64.0.10", "fd7a:115c:a1e0::10"])

        // 2. End-to-end promotion on DroneStore & DroneWorkerSupervisor.
        let dir = try makeTempDir("learned-endpoints")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))

        let tailscale = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        let learnedLAN = DroneEndpoint.hostPort(host: "192.168.1.42", port: 9_443)
        var saved = DroneRecord(name: "Mini", endpoints: [tailscale])
        saved.verifiedIdentityFingerprint = "fp-mini"
        try persistence.save([saved])

        let lanRoute = DroneTransportRouteSnapshot(
            interfaceType: .wiredEthernet,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            interfaceMTU: 1_500
        )
        let transport = MultiPathFakeTransport(fingerprint: "fp-mini")
        transport.behaviorByEndpoint[tailscale] = .succeed(route: nil)
        transport.behaviorByEndpoint[learnedLAN] = .pausedUntilReleased(route: lanRoute)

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

        // Mismatched identity fingerprint MUST be rejected fail-closed with zero upgrade probe.
        let supervisor = try #require(store.supervisors[saved.id])
        let rejected = supervisor.learnDirectEndpoints([learnedLAN], for: "wrong-fingerprint")
        #expect(rejected.isEmpty)
        #expect(!transport.hasPausedUpgradeProbe(for: learnedLAN))

        // Valid learned LAN endpoint via DroneStore merges endpoints and starts make-before-break LAN probe.
        let learned = store.learnDirectEndpoints(
            ["127.0.0.1:9443", "192.168.1.42:9443", "invalid host"],
            for: saved.id
        )
        #expect(learned == [learnedLAN])
        #expect(store.records.first?.endpoints == [learnedLAN, tailscale])
        #expect(await waitUntil { transport.hasPausedUpgradeProbe(for: learnedLAN) })
        // Active Tailscale connection remains untouched while LAN probe authenticates.
        #expect(tailscaleConn.closeCount == 0)
        #expect(store.diagnostics[saved.id]?.generation == initialGeneration)

        // Release LAN probe -> promotes make-before-break and closes old Tailscale connection.
        transport.releasePausedUpgradeProbe(for: learnedLAN)
        #expect(await waitUntil { store.diagnostics[saved.id]?.lastEndpoint == learnedLAN })
        #expect(store.states[saved.id]?.isConnected == true)
        #expect((store.diagnostics[saved.id]?.generation ?? 0) > initialGeneration)
        #expect(store.diagnostics[saved.id]?.routeSnapshot == lanRoute)
        #expect(await waitUntil { tailscaleConn.closeCount > 0 })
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
    var behaviorQueueByEndpoint: [DroneEndpoint: [Behavior]] = [:]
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

        let behavior: Behavior
        if var queue = behaviorQueueByEndpoint[request.endpoint], !queue.isEmpty {
            behavior = queue.removeFirst()
            behaviorQueueByEndpoint[request.endpoint] = queue
        } else {
            behavior = behaviorByEndpoint[request.endpoint] ?? .failAfter(.zero, .connectionFailed)
        }
        switch behavior {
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

private final class LegacyCap32DroneListener: @unchecked Sendable {
    private let workerKey: Curve25519.KeyAgreement.PrivateKey
    private let allowedController: Curve25519.KeyAgreement.PublicKey
    private let workerCapabilities: [String]
    private let queue = DispatchQueue(label: "test.legacy-cap32-drone")
    private let lock = NSLock()
    private let listener: NWListener
    private var port: UInt16?
    private var capabilityCounts: [Int] = []
    private var activeConnections: [NWConnection] = []

    var listeningPort: UInt16? { lock.withLock { port } }
    var observedCapabilityCounts: [Int] { lock.withLock { capabilityCounts } }

    init(
        workerKey: Curve25519.KeyAgreement.PrivateKey,
        allowedController: Curve25519.KeyAgreement.PublicKey,
        workerCapabilities: [String]
    ) throws {
        self.workerKey = workerKey
        self.allowedController = allowedController
        self.workerCapabilities = workerCapabilities
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let bound = self.listener.port?.rawValue else { return }
            self.lock.withLock { self.port = bound }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        let conns = lock.withLock { () -> [NWConnection] in
            let copy = activeConnections
            activeConnections.removeAll()
            return copy
        }
        for connection in conns {
            connection.cancel()
        }
    }

    private func handle(_ connection: NWConnection) {
        lock.withLock { activeConnections.append(connection) }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: DroneWire.headerSize, maximumLength: DroneWire.headerSize) { [weak self] header, _, _, error in
            guard let self, error == nil, let header, header.count == DroneWire.headerSize,
                  let length = try? DroneWire.payloadLength(header)
            else {
                connection.cancel()
                return
            }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] payload, _, _, error in
                guard let self, error == nil, let payload, payload.count == length else {
                    connection.cancel()
                    return
                }
                do {
                    let responder = try NoiseIK.Responder.receive(
                        staticKey: self.workerKey,
                        message: payload,
                        allowedInitiators: [self.allowedController]
                    )
                    let peerHello = try DroneProtocolCodec.decodeHello(responder.initiatorPayload)
                    self.lock.withLock { self.capabilityCounts.append(peerHello.capabilities.count) }
                    // Simulate legacy Drone 0.0.8 DroneHello.validate() maxCapabilities == 32.
                    guard peerHello.capabilities.count <= DroneLimits.legacyMaxCapabilities else {
                        connection.cancel()
                        return
                    }
                    let negotiated = self.workerCapabilities.filter { peerHello.capabilities.contains($0) }.sorted()
                    let replyHello = DroneHello(
                        supportedVersions: [DroneLimits.protocolVersion],
                        capabilities: negotiated,
                        selectedVersion: DroneLimits.protocolVersion
                    )
                    let response = try responder.respond(payload: DroneProtocolCodec.encodeHello(replyHello))
                    let framed = try DroneWire.frame(response.message)
                    connection.send(content: framed, completion: .contentProcessed { sendError in
                        if sendError != nil { connection.cancel() }
                    })
                } catch {
                    connection.cancel()
                }
            }
        }
    }
}
