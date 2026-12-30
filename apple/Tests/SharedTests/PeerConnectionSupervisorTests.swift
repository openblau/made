import Foundation
import Synchronization
import Testing
@testable import Walkie

@Suite("PeerConnectionSupervisor (#554)")
struct PeerConnectionSupervisorTests {
    // MARK: - 1. Route Priority & Persisted Remembered Cold Connect

    @Test("Route priority tiers follow loopback < lan < tailnet < directPublic < tunnel < relay and persisted cold connect succeeds in <= 150 ms")
    func routePriorityAndPersistedColdConnect() async throws {
        let orderedKinds = PeerRouteKind.allCases.sorted()
        #expect(orderedKinds == [.loopback, .lan, .tailnet, .directPublic, .tunnel, .relay])
        #expect(PeerRouteKind.classifyHost("127.0.0.1") == .loopback)
        #expect(PeerRouteKind.classifyHost("::1") == .loopback)
        #expect(PeerRouteKind.classifyHost("192.168.1.40") == .lan)
        #expect(PeerRouteKind.classifyHost("mini.local") == .lan)
        #expect(PeerRouteKind.classifyHost("100.64.10.2") == .tailnet)
        #expect(PeerRouteKind.classifyHost("mini.tail123.ts.net") == .tailnet)
        #expect(PeerRouteKind.classifyHost("203.0.113.10") == .directPublic)

        // UserDefaults store persists and bounds entries at 256.
        let suiteName = "app.blau.tests.route-pref-\(UUID().uuidString)"
        let store = UserDefaultsPeerRoutePreferenceStore(suiteName: suiteName, maxEntries: 256)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        for index in 0 ..< 270 {
            store.recordConnectedRouteID("route-\(index)", for: "peer-\(index)")
        }
        #expect(store.count == 256)
        #expect(store.lastConnectedRouteID(for: "peer-0") == nil)
        #expect(store.lastConnectedRouteID(for: "peer-269") == "route-269")

        // Cold connect with remembered Tailnet route skips dead LAN and connects in <= 150 ms.
        let clock = VirtualPeerSupervisorClock()
        let cohort = PeerPingCohort(clock: clock)
        let lan = PeerRouteDescriptor(id: "lan-1", kind: .lan)
        let tailnet = PeerRouteDescriptor(id: "tailnet-1", kind: .tailnet)
        let relay = PeerRouteDescriptor(id: "relay-1", kind: .relay)
        store.recordConnectedRouteID(tailnet.id, for: "drone-cold")

        let driver = FakePeerDriver(clock: clock)
        driver.setConnectBehavior(for: lan.id, .hangUntilCancelled)
        driver.setConnectBehavior(for: tailnet.id, .succeedAfter(.milliseconds(40)))
        driver.setConnectBehavior(for: relay.id, .succeedAfter(.milliseconds(120)))

        let supervisor = PeerConnectionSupervisor(
            peerID: "drone-cold",
            routes: [relay, lan, tailnet],
            driver: driver,
            clock: clock,
            preferenceStore: store,
            pingCohort: cohort,
            backgroundLease: BackgroundConnectionLease(clock: clock, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        let startedAt = clock.now()
        await supervisor.start()
        await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(50))

        let snapshot = await supervisor.snapshot
        #expect(snapshot.phase == .connected)
        #expect(snapshot.activeRoute == tailnet)
        #expect(startedAt.duration(to: clock.now()) <= .milliseconds(150))
        #expect(driver.dialedRouteIDs == [tailnet.id])

        await supervisor.stop()
    }

    // MARK: - 2. Preferred Head Start, Nearby Grace & Same-Tier Parallel Racing

    @Test("500 ms preferred head start, 100 ms nearby grace, and same-tier parallel racing cancel losers cleanly")
    func staggeredAndSameTierRacing() async throws {
        // 2a. 500 ms preferred-route head start holds back other tiers until 500 ms elapses.
        let clockA = VirtualPeerSupervisorClock()
        let storeA = InMemoryPeerRoutePreferenceStore()
        let lan = PeerRouteDescriptor(id: "lan", kind: .lan)
        let tailnet = PeerRouteDescriptor(id: "tailnet", kind: .tailnet)
        storeA.recordConnectedRouteID(tailnet.id, for: "peer-headstart")

        let driverA = FakePeerDriver(clock: clockA)
        driverA.setConnectBehavior(for: tailnet.id, .hangUntilCancelled)
        driverA.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(30)))

        let supA = PeerConnectionSupervisor(
            peerID: "peer-headstart",
            routes: [lan, tailnet],
            driver: driverA,
            clock: clockA,
            preferenceStore: storeA,
            pingCohort: PeerPingCohort(clock: clockA),
            backgroundLease: BackgroundConnectionLease(clock: clockA, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supA.start()
        await clockA.waitForSleepers()
        await clockA.advance(by: .milliseconds(490))
        #expect(driverA.dialedRouteIDs == [tailnet.id])
        #expect(await supA.snapshot.phase == .connecting)

        await clockA.advance(by: .milliseconds(50))
        #expect(await supA.snapshot.phase == .connected)
        #expect(await supA.snapshot.activeRoute == lan)
        #expect(driverA.cancelledRouteIDs.contains(tailnet.id))
        await supA.stop()

        // 2b. 100 ms nearby grace lets LAN win over a faster Tailnet answer within 100 ms.
        let clockB = VirtualPeerSupervisorClock()
        let driverB = FakePeerDriver(clock: clockB)
        driverB.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(300)))
        driverB.setConnectBehavior(for: tailnet.id, .succeedAfter(.milliseconds(20)))
        let supB = PeerConnectionSupervisor(
            peerID: "peer-grace",
            routes: [lan, tailnet],
            driver: driverB,
            clock: clockB,
            pingCohort: PeerPingCohort(clock: clockB),
            backgroundLease: BackgroundConnectionLease(clock: clockB, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supB.start()
        await clockB.waitForSleepers()
        await clockB.advance(by: .milliseconds(350))
        #expect(await supB.snapshot.phase == .connected)
        #expect(await supB.snapshot.activeRoute == lan)
        // Tailnet lease finished at 270 ms, waited during 100 ms nearby grace, and was closed when LAN won at 300 ms.
        let tailnetLeaseB = driverB.createdLeases.first(where: { $0.route == tailnet })
        #expect(tailnetLeaseB?.closeCount == 1)
        await supB.stop()

        // 2c. Same-tier parallel racing dials both LAN peers immediately and cancels the slower loser.
        let clockC = VirtualPeerSupervisorClock()
        let lanSlow = PeerRouteDescriptor(id: "lan-slow", kind: .lan)
        let lanFast = PeerRouteDescriptor(id: "lan-fast", kind: .lan)
        let driverC = FakePeerDriver(clock: clockC)
        driverC.setConnectBehavior(for: lanSlow.id, .succeedAfter(.milliseconds(400)))
        driverC.setConnectBehavior(for: lanFast.id, .succeedAfter(.milliseconds(25)))

        let supC = PeerConnectionSupervisor(
            peerID: "peer-same-tier",
            routes: [lanSlow, lanFast],
            driver: driverC,
            clock: clockC,
            pingCohort: PeerPingCohort(clock: clockC),
            backgroundLease: BackgroundConnectionLease(clock: clockC, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supC.start()
        await clockC.waitForSleepers(atLeast: 2)
        await clockC.advance(by: .milliseconds(40))
        #expect(await supC.snapshot.phase == .connected)
        #expect(await supC.snapshot.activeRoute == lanFast)
        #expect(Set(driverC.dialedRouteIDs) == Set([lanSlow.id, lanFast.id]))
        #expect(driverC.cancelledRouteIDs.contains(lanSlow.id))
        await supC.stop()
    }

    // MARK: - 3. Make-Before-Break Promotion, 30 s Stability, 5 min Cooldown & Network Reset

    @Test("Make-before-break promotion enforces 30 s stability, 5 min anti-flapping cooldown, and immediate reset on network change")
    func makeBeforeBreakPromotionAndAntiFlapping() async throws {
        let clock = VirtualPeerSupervisorClock()
        let lan = PeerRouteDescriptor(id: "lan", kind: .lan)
        let tailnet = PeerRouteDescriptor(id: "tailnet", kind: .tailnet)
        let driver = FakePeerDriver(clock: clock)
        driver.setPreflightOutcome(for: lan.id, .unreachable)
        driver.setConnectBehavior(for: lan.id, .failImmediately(.init(kind: .transient, message: "lan down")))
        driver.setConnectBehavior(for: tailnet.id, .succeedAfter(.milliseconds(20)))

        let supervisor = PeerConnectionSupervisor(
            peerID: "peer-mbb",
            routes: [lan, tailnet],
            driver: driver,
            clock: clock,
            pingCohort: PeerPingCohort(clock: clock),
            backgroundLease: BackgroundConnectionLease(clock: clock, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supervisor.start()
        await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(50))
        #expect(await supervisor.snapshot.activeRoute == tailnet)
        let initialTailnetLease = try #require(driver.createdLeases.last)
        let initialGen = await supervisor.snapshot.generation

        // LAN becomes reachable and takes 100 ms to authenticate -> Tailnet stays live (make-before-break).
        driver.setPreflightOutcome(for: lan.id, .reachable)
        driver.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(100)))
        await supervisor.checkBetterRoutesNow()
        await clock.advance(by: .milliseconds(50))
        #expect(await supervisor.snapshot.activeRoute == tailnet)
        #expect(initialTailnetLease.closeCount == 0)

        await clock.advance(by: .milliseconds(60))
        #expect(await supervisor.snapshot.activeRoute == lan)
        #expect(await supervisor.snapshot.generation > initialGen)
        #expect(initialTailnetLease.closeCount == 1)

        // Drop promoted LAN lease after 5 s (< 30 s stability window) -> triggers 5 min (300 s) cooldown.
        let promotedLANLease = try #require(driver.createdLeases.last(where: { $0.route == lan }))
        await clock.advance(by: .seconds(5))
        #expect(await supervisor.snapshot.isStable == false)
        promotedLANLease.drop(with: PeerConnectionError(kind: .transient, message: "flaky lan"))
        await clock.advance(by: .seconds(1))

        #expect(await supervisor.snapshot.activeRoute == tailnet)
        #expect(await supervisor.activeCooldownRouteIDs().contains(lan.id))

        // Periodic checks during the 5 min cooldown must NOT redial flaky LAN.
        let lanDialsBeforeCooldown = driver.dialCount(for: lan.id)
        await clock.advance(by: .seconds(180))
        #expect(await supervisor.snapshot.isStable == true)
        #expect(await supervisor.snapshot.activeRoute == tailnet)
        #expect(driver.dialCount(for: lan.id) == lanDialsBeforeCooldown)

        // Network interface change immediately clears the 5 min cooldown and promotes LAN right away!
        await supervisor.updateNetworkPath(
            PeerNetworkPathSnapshot(isSatisfied: true, interfaceKind: .wiredEthernet, isExpensive: false, isConstrained: false)
        )
        await clock.advance(by: .milliseconds(150))
        #expect(await supervisor.activeCooldownRouteIDs().isEmpty)
        #expect(await supervisor.snapshot.activeRoute == lan)

        // Stay connected >= 30 s -> connection becomes stable.
        await clock.advance(by: .seconds(31))
        #expect(await supervisor.snapshot.isStable == true)
        await supervisor.stop()
    }

    // MARK: - 4. 1 s Unanswered-Request Blackhole Watcher

    @Test("1 s unanswered-request watcher detects a blackholed socket and replaces it within <= 2.0 s")
    func unansweredRequestWatcherReplacesBlackholedSocket() async throws {
        let clock = VirtualPeerSupervisorClock()
        let lan = PeerRouteDescriptor(id: "lan", kind: .lan)
        let driver = FakePeerDriver(clock: clock)
        driver.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(40)))

        let supervisor = PeerConnectionSupervisor(
            peerID: "peer-blackhole",
            routes: [lan],
            driver: driver,
            clock: clock,
            pingCohort: PeerPingCohort(clock: clock),
            backgroundLease: BackgroundConnectionLease(clock: clock, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supervisor.start()
        await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(60))
        let firstLease = try #require(driver.createdLeases.first)
        let firstGen = await supervisor.snapshot.generation

        // Healthy request answered by inbound frame before 1 s must NOT replace the socket.
        let healthyReq = UUID()
        await supervisor.recordRequestSent(id: healthyReq)
        await clock.advance(by: .milliseconds(500))
        await supervisor.recordRequestAnswered(id: healthyReq)
        await clock.advance(by: .seconds(2))
        #expect(await supervisor.snapshot.generation == firstGen)
        #expect(firstLease.probeCount == 0)

        // Now blackhole the socket (probe hangs forever, no close event).
        firstLease.probeBehavior = .hangUntilCancelled
        let blackholedAt = clock.now()
        await supervisor.recordRequestSent(id: UUID())

        // Still on first lease at 900 ms.
        await clock.advance(by: .milliseconds(900))
        #expect(await supervisor.snapshot.generation == firstGen)

        // At 1.0 s watcher fires quick probe; at 1.5 s quick probe times out; replacement connects by ~1.54 s <= 2.0 s.
        await clock.advance(by: .milliseconds(700))
        let recoveredAt = clock.now()
        #expect(await supervisor.snapshot.phase == .connected)
        #expect(await supervisor.snapshot.generation > firstGen)
        #expect(firstLease.probeCount == 1)
        #expect(firstLease.closeCount == 1)
        #expect(blackholedAt.duration(to: recoveredAt) <= .seconds(2))
        await supervisor.stop()
    }

    // MARK: - 5. >= 10 s Wake 150 ms Parallel Replacement Race

    @Test("Wake after >= 10 s runs 150 ms parallel replacement race, recovering dead sockets in <= 1,500 ms while letting healthy sockets win")
    func wakeParallelReplacementRace() async throws {
        // 5a. Dead socket recovers via parallel replacement in <= 1,500 ms.
        let clockDead = VirtualPeerSupervisorClock()
        let lan = PeerRouteDescriptor(id: "lan", kind: .lan)
        let driverDead = FakePeerDriver(clock: clockDead)
        driverDead.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(100)))
        let leaseDead = BackgroundConnectionLease(clock: clockDead, platformTasks: NoopPlatformBackgroundTaskProvider())

        let supDead = PeerConnectionSupervisor(
            peerID: "peer-wake-dead",
            routes: [lan],
            driver: driverDead,
            clock: clockDead,
            pingCohort: PeerPingCohort(clock: clockDead),
            backgroundLease: leaseDead
        )
        await supDead.start()
        await clockDead.advance(by: .milliseconds(120))
        let originalLease = try #require(driverDead.createdLeases.first)
        let originalGen = await supDead.snapshot.generation

        await supDead.handleAppDidEnterBackground()
        await clockDead.advance(by: .seconds(12))
        // Simulate OS silently killing the suspended TCP socket while backgrounded.
        originalLease.probeBehavior = .hangUntilCancelled
        let probesBeforeWake = originalLease.probeCount
        let wakeAt = clockDead.now()
        await supDead.handleAppWillEnterForeground()

        // Before 150 ms: probe is in flight, no replacement dialed yet.
        await clockDead.advance(by: .milliseconds(140))
        #expect(originalLease.probeCount == probesBeforeWake + 1)
        #expect(driverDead.dialCount(for: lan.id) == 1)

        // At 150 ms replacement dials; at 250 ms replacement wins (<= 1,500 ms)!
        await clockDead.advance(by: .milliseconds(130))
        #expect(await supDead.snapshot.phase == .connected)
        #expect(await supDead.snapshot.generation == originalGen + 1)
        #expect(originalLease.closeCount == 1)
        #expect(wakeAt.duration(to: clockDead.now()) <= .milliseconds(1_500))
        await supDead.stop()

        // 5b. Healthy socket answering at 200 ms beats a 400 ms parallel replacement started at 150 ms and cancels it.
        let clockHealthy = VirtualPeerSupervisorClock()
        let driverHealthy = FakePeerDriver(clock: clockHealthy)
        driverHealthy.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(20)))
        let supHealthy = PeerConnectionSupervisor(
            peerID: "peer-wake-healthy",
            routes: [lan],
            driver: driverHealthy,
            clock: clockHealthy,
            pingCohort: PeerPingCohort(clock: clockHealthy),
            backgroundLease: BackgroundConnectionLease(clock: clockHealthy, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supHealthy.start()
        await clockHealthy.waitForSleepers()
        await clockHealthy.advance(by: .milliseconds(40))
        let healthyLease = try #require(driverHealthy.createdLeases.first)
        let healthyGen = await supHealthy.snapshot.generation
        healthyLease.probeBehavior = .succeedAfter(.milliseconds(200))
        driverHealthy.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(400)))

        await supHealthy.handleSystemWake(sleepDuration: .seconds(20))
        await clockHealthy.advance(by: .milliseconds(250))
        #expect(await supHealthy.snapshot.generation == healthyGen)
        #expect(healthyLease.closeCount == 0)
        #expect(driverHealthy.dialCount(for: lan.id) == 2)
        #expect(driverHealthy.cancelledRouteIDs.contains(lan.id))
        await supHealthy.stop()
    }

    // MARK: - 6. LAN -> Tailnet Failover in <= 4,000 ms

    @Test("LAN to Tailnet failover completes in <= 4,000 ms when LAN blackholes")
    func lanToTailnetFailoverWithinBudget() async throws {
        let clock = VirtualPeerSupervisorClock()
        let lan = PeerRouteDescriptor(id: "lan", kind: .lan)
        let tailnet = PeerRouteDescriptor(id: "tailnet", kind: .tailnet)
        let driver = FakePeerDriver(clock: clock)
        driver.setConnectBehavior(for: lan.id, .succeedAfter(.milliseconds(20)))
        driver.setConnectBehavior(for: tailnet.id, .succeedAfter(.milliseconds(80)))

        let supervisor = PeerConnectionSupervisor(
            peerID: "peer-failover",
            routes: [lan, tailnet],
            driver: driver,
            clock: clock,
            pingCohort: PeerPingCohort(clock: clock),
            backgroundLease: BackgroundConnectionLease(clock: clock, platformTasks: NoopPlatformBackgroundTaskProvider())
        )
        await supervisor.start()
        await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(40))
        #expect(await supervisor.snapshot.activeRoute == lan)
        let activeLAN = try #require(driver.createdLeases.first)

        // LAN now blackholes completely on reconnect; drop active LAN lease.
        driver.setConnectBehavior(for: lan.id, .hangUntilCancelled)
        let droppedAt = clock.now()
        activeLAN.drop(with: PeerConnectionError(kind: .transient, message: "wifi lost"))

        await clock.advance(by: .milliseconds(1_200))
        #expect(await supervisor.snapshot.phase == .connected)
        #expect(await supervisor.snapshot.activeRoute == tailnet)
        #expect(droppedAt.duration(to: clock.now()) <= .milliseconds(4_000))
        await supervisor.stop()
    }

    // MARK: - 7. PeerPingCohort Single-Wake Coalescing & Inbound Skip

    @Test("PeerPingCohort coalesces pings across 4 active sockets into 1 radio wake and skips recently-active sockets")
    func pingCohortCoalescesAndSkipsRecentlyActiveSockets() async {
        let clock = VirtualPeerSupervisorClock()
        let cohort = PeerPingCohort(clock: clock)
        let counts = Mutex<[String: Int]>([:])

        func registerSocket(_ name: String) async -> UUID {
            await cohort.register(peerID: name, interval: .seconds(10)) {
                counts.withLock { $0[name, default: 0] += 1 }
                return true
            }
        }

        _ = await registerSocket("drone-1")
        await clock.advance(by: .milliseconds(100))
        _ = await registerSocket("drone-2")
        await clock.advance(by: .milliseconds(100))
        _ = await registerSocket("walkie-1")
        await clock.advance(by: .milliseconds(100))
        let copilotID = await registerSocket("copilot-1")

        // Copilot receives an authenticated inbound frame at t = 6 s -> must be skipped at the t = 10 s wake.
        await clock.advance(by: .seconds(6))
        await cohort.recordAuthenticatedInbound(for: copilotID)

        // Advance past the 10 s aligned wake (t = 10.2 s).
        await clock.advance(by: .seconds(4))
        let metrics = await cohort.metrics
        let recorded = counts.withLock { $0 }
        #expect(metrics.radioWakeCount == 1)
        #expect(metrics.pingsSentCount == 3)
        #expect(metrics.pingsSkippedDueToRecentInboundCount == 1)
        #expect(recorded["drone-1"] == 1)
        #expect(recorded["drone-2"] == 1)
        #expect(recorded["walkie-1"] == 1)
        #expect(recorded["copilot-1"] == nil)

        // Second scenario: all 4 sockets idle -> 4 pings in 1 single radio wake.
        let idleClock = VirtualPeerSupervisorClock()
        let idleCohort = PeerPingCohort(clock: idleClock)
        let idleCounts = Mutex(0)
        for index in 0 ..< 4 {
            _ = await idleCohort.register(peerID: "sock-\(index)", interval: .seconds(10)) {
                idleCounts.withLock { $0 += 1 }
                return true
            }
        }
        await idleClock.advance(by: .seconds(10) + .milliseconds(50))
        let idleMetrics = await idleCohort.metrics
        #expect(idleMetrics.radioWakeCount == 1)
        #expect(idleMetrics.pingsSentCount == 4)
        #expect(idleCounts.withLock { $0 } == 4)
    }

    // MARK: - 8. NWPath Constrained/Expensive Adaptation & BackgroundConnectionLease

    @Test("NWPath constrained/expensive adapts quality tier and ping cadence, and BackgroundConnectionLease gates idle background reconnects with 30 s grace")
    func networkPathAdaptationAndBackgroundConnectionLease() async {
        let wifi = PeerNetworkPathSnapshot.satisfiedWiFi
        let cellular = PeerNetworkPathSnapshot(isSatisfied: true, interfaceKind: .cellular, isExpensive: true, isConstrained: false)
        let lowData = PeerNetworkPathSnapshot(isSatisfied: true, interfaceKind: .cellular, isExpensive: true, isConstrained: true)

        #expect(wifi.recommendedQualityTier == .full)
        #expect(wifi.adaptedPingInterval(base: .seconds(15)) == .seconds(15))
        #expect(wifi.allowsPeriodicBetterRoutePromotion)

        #expect(cellular.recommendedQualityTier == .balanced)
        #expect(cellular.adaptedPingInterval(base: .seconds(15)) == .seconds(30))
        #expect(cellular.allowsPeriodicBetterRoutePromotion)

        #expect(lowData.recommendedQualityTier == .constrained)
        #expect(lowData.adaptedPingInterval(base: .seconds(15)) == .seconds(45))
        #expect(!lowData.allowsPeriodicBetterRoutePromotion)

        // BackgroundConnectionLease pauses idle background reconnects after 30 s grace,
        // resumes immediately on active voice dictation / file upload, and holds 30 s grace after use ends.
        let clock = VirtualPeerSupervisorClock()
        let lease = BackgroundConnectionLease(clock: clock, platformTasks: NoopPlatformBackgroundTaskProvider())
        let route = PeerRouteDescriptor(id: "tailnet", kind: .tailnet)
        let driver = FakePeerDriver(clock: clock)
        driver.setConnectBehavior(for: route.id, .failImmediately(.init(kind: .transient, message: "offline")))

        let supervisor = PeerConnectionSupervisor(
            peerID: "peer-bg",
            routes: [route],
            driver: driver,
            clock: clock,
            pingCohort: PeerPingCohort(clock: clock),
            backgroundLease: lease,
            initialNetworkPath: lowData
        )
        #expect(await supervisor.snapshot.recommendedQualityTier == .constrained)
        await supervisor.start()
        await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(50))

        // Enter background with no active use: active during 30 s grace, then paused past 30 s.
        await supervisor.handleAppDidEnterBackground()
        await clock.advance(by: .seconds(15))
        #expect(!lease.shouldPauseIdleReconnects())

        await clock.advance(by: .seconds(20))
        #expect(lease.shouldPauseIdleReconnects())
        #expect(await supervisor.snapshot.phase == .pausedForBackground)

        let dialsWhilePaused = driver.dialCount(for: route.id)
        await clock.advance(by: .seconds(180))
        #expect(driver.dialCount(for: route.id) == dialsWhilePaused)

        // Activate voice dictation + file upload in background -> reconnects immediately!
        driver.setConnectBehavior(for: route.id, .succeedAfter(.milliseconds(20)))
        lease.setBackgroundUse(reason: .voiceDictation, active: true)
        lease.setBackgroundUse(reason: .fileUpload, active: true)
        await clock.advance(by: .milliseconds(100))
        #expect(!lease.shouldPauseIdleReconnects())
        #expect(await supervisor.snapshot.phase == .connected)

        // Ending voice dictation while file upload is still active keeps the lease unpaused.
        lease.setBackgroundUse(reason: .voiceDictation, active: false)
        await clock.advance(by: .seconds(40))
        #expect(!lease.shouldPauseIdleReconnects())

        // Ending the final background use starts a fresh 30 s post-use grace window.
        lease.setBackgroundUse(reason: .fileUpload, active: false)
        await clock.advance(by: .seconds(20))
        #expect(!lease.shouldPauseIdleReconnects())
        await clock.advance(by: .seconds(15))
        #expect(lease.shouldPauseIdleReconnects())
        await supervisor.stop()
    }
}

// MARK: - Deterministic Test Doubles

private final class FakePeerLease: PeerConnectionLease {
    enum ProbeBehavior: Sendable {
        case succeedAfter(Duration)
        case failImmediately
        case hangUntilCancelled
    }

    private struct State {
        var probeBehavior: ProbeBehavior = .succeedAfter(.milliseconds(10))
        var probeCount = 0
        var closeCount = 0
        var closed = false
        var closeError: PeerConnectionError?
        var closeWaiters: [(id: UUID, continuation: CheckedContinuation<PeerConnectionError?, Never>)] = []
    }

    let leaseID = UUID()
    let route: PeerRouteDescriptor
    private let clock: VirtualPeerSupervisorClock
    private let state = Mutex(State())

    init(route: PeerRouteDescriptor, clock: VirtualPeerSupervisorClock) {
        self.route = route
        self.clock = clock
    }

    var probeBehavior: ProbeBehavior {
        get { state.withLock { $0.probeBehavior } }
        set { state.withLock { $0.probeBehavior = newValue } }
    }

    var probeCount: Int { state.withLock { $0.probeCount } }
    var closeCount: Int { state.withLock { $0.closeCount } }

    func probe() async -> Bool {
        let behavior: ProbeBehavior = state.withLock { current in
            current.probeCount += 1
            return current.probeBehavior
        }
        switch behavior {
        case .succeedAfter(let delay):
            do { try await clock.sleep(for: delay); return true } catch { return false }
        case .failImmediately:
            return false
        case .hangUntilCancelled:
            do { try await clock.sleep(for: .seconds(3_600)); return false } catch { return false }
        }
    }

    func waitUntilClosed() async -> PeerConnectionError? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (Bool, PeerConnectionError?) = state.withLock { current in
                    if current.closed || Task.isCancelled { return (true, current.closeError) }
                    current.closeWaiters.append((waiterID, continuation))
                    return (false, nil)
                }
                if immediate.0 { continuation.resume(returning: immediate.1) }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<PeerConnectionError?, Never>? = state.withLock { current in
                current.closeWaiters.firstIndex(where: { $0.id == waiterID }).map { current.closeWaiters.remove(at: $0).continuation }
            }
            cancelled?.resume(returning: nil)
        }
    }

    func drop(with error: PeerConnectionError) {
        let waiters: [CheckedContinuation<PeerConnectionError?, Never>] = state.withLock { current in
            guard !current.closed else { return [] }
            current.closed = true
            current.closeError = error
            let pending = current.closeWaiters.map(\.continuation)
            current.closeWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: error) }
    }

    func close() async {
        let waiters: [CheckedContinuation<PeerConnectionError?, Never>] = state.withLock { current in
            current.closeCount += 1
            guard !current.closed else { return [] }
            current.closed = true
            let pending = current.closeWaiters.map(\.continuation)
            current.closeWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }
}

private final class FakePeerDriver: PeerConnectionDriver {
    enum ConnectBehavior: Sendable {
        case succeedAfter(Duration)
        case failImmediately(PeerConnectionError)
        case hangUntilCancelled
    }

    private struct State {
        var connectBehaviors: [String: ConnectBehavior] = [:]
        var preflightOutcomes: [String: PeerRouteProbeOutcome] = [:]
        var dialedRouteIDs: [String] = []
        var cancelledRouteIDs: Set<String> = []
        var createdLeases: [FakePeerLease] = []
    }

    private let clock: VirtualPeerSupervisorClock
    private let state = Mutex(State())

    init(clock: VirtualPeerSupervisorClock) { self.clock = clock }

    var dialedRouteIDs: [String] { state.withLock { $0.dialedRouteIDs } }
    var cancelledRouteIDs: Set<String> { state.withLock { $0.cancelledRouteIDs } }
    var createdLeases: [FakePeerLease] { state.withLock { $0.createdLeases } }
    func dialCount(for routeID: String) -> Int { state.withLock { $0.dialedRouteIDs.filter { $0 == routeID }.count } }
    func setConnectBehavior(for routeID: String, _ behavior: ConnectBehavior) { state.withLock { $0.connectBehaviors[routeID] = behavior } }
    func setPreflightOutcome(for routeID: String, _ outcome: PeerRouteProbeOutcome) { state.withLock { $0.preflightOutcomes[routeID] = outcome } }

    func preflight(route: PeerRouteDescriptor) async -> PeerRouteProbeOutcome {
        state.withLock { $0.preflightOutcomes[route.id] ?? .reachable }
    }

    func connect(route: PeerRouteDescriptor) async throws -> any PeerConnectionLease {
        let behavior: ConnectBehavior = state.withLock { current in
            current.dialedRouteIDs.append(route.id)
            return current.connectBehaviors[route.id] ?? .succeedAfter(.milliseconds(10))
        }
        switch behavior {
        case .succeedAfter(let delay):
            do {
                try await clock.sleep(for: delay)
                try Task.checkCancellation()
                let lease = FakePeerLease(route: route, clock: clock)
                state.withLock { $0.createdLeases.append(lease) }
                return lease
            } catch is CancellationError {
                state.withLock { _ = $0.cancelledRouteIDs.insert(route.id) }
                throw CancellationError()
            }
        case .failImmediately(let error):
            throw error
        case .hangUntilCancelled:
            do {
                try await clock.sleep(for: .seconds(3_600))
                throw PeerConnectionError(kind: .timeout, message: "hung")
            } catch is CancellationError {
                state.withLock { _ = $0.cancelledRouteIDs.insert(route.id) }
                throw CancellationError()
            }
        }
    }
}
