import Foundation
import XCTest
@testable import Pilot

@MainActor
final class DroneRegistryTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
    }

    @MainActor
    func testFirstCompanionReplyDismissesPeersAndIgnoresDuplicates() throws {
        let coordinator = CompanionPromptCoordinator()
        let prompt = try XCTUnwrap(CompanionInteractivePrompt(kind: .choice, title: "Permission", detail: "", options: ["Allow", "Reject"],
                                                             expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970))
        var published: [UUID] = []
        var dismissed: [UUID] = []
        var answered: [Int] = []
        coordinator.onChange = { item, id in
            if let item { published.append(item.id) }
            if let id { dismissed.append(id) }
        }
        XCTAssertTrue(coordinator.present(prompt) { index in
            answered.append(index)
            XCTAssertFalse(coordinator.respond(id: prompt.id, option: 0))
            return true
        })
        XCTAssertFalse(coordinator.respond(id: UUID(), option: 0))
        XCTAssertFalse(coordinator.respond(id: prompt.id, option: 2))
        XCTAssertTrue(coordinator.respond(id: prompt.id, option: 1))
        XCTAssertFalse(coordinator.respond(id: prompt.id, option: 0))
        XCTAssertEqual(published, [prompt.id])
        XCTAssertEqual(dismissed, [prompt.id])
        XCTAssertEqual(answered, [1])
        XCTAssertTrue(coordinator.pending.isEmpty)
    }

    func testPersistenceRestoresAndSortsFifteenDrones() throws {
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        let records = (0..<15).map { index in
            DroneRecord(
                id: UUID(),
                name: String(format: "Worker %02d", 14 - index),
                endpoints: [.hostPort(host: "192.168.1.\(index + 10)", port: 7_400 + UInt16(index))]
            )
        }
        try persistence.save(records)
        let restored = try persistence.load()
        XCTAssertEqual(restored.count, 15)
        XCTAssertEqual(restored.map(\.name), restored.map(\.name).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        })
        XCTAssertEqual(Set(restored.map(\.id)).count, 15)
    }

    func testDiscoveryDeduplicatesAndDropsInvalidCandidates() {
        let discovery = DroneDiscovery()
        let valid = DroneDiscoveryCandidate(
            id: "worker._blau-drone._tcp.local.",
            displayName: "Worker",
            endpoint: .bonjour(name: "worker", type: "_blau-drone._tcp", domain: "local."),
            advertisedProtocolVersions: [1, 1, 2]
        )
        let duplicate = DroneDiscoveryCandidate(
            id: valid.id,
            displayName: "Worker",
            endpoint: valid.endpoint,
            advertisedProtocolVersions: [1]
        )
        let invalid = DroneDiscoveryCandidate(
            id: "invalid",
            displayName: "Invalid",
            endpoint: .bonjour(name: "invalid", type: "_other._tcp", domain: "local."),
            advertisedProtocolVersions: [1]
        )
        discovery.apply([valid, duplicate, invalid])
        XCTAssertEqual(discovery.candidates.count, 1)
        XCTAssertEqual(discovery.candidates[0].advertisedProtocolVersions, [1, 2])
    }

    func testManualRegistryRenameEndpointUpdateAndForget() async throws {
        let transport = RegistryFakeTransport()
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        let store = DroneStore(persistence: persistence, transport: transport)
        let id = try store.addManual(name: "Build Mac", host: "192.168.1.20", port: "7400")
        XCTAssertEqual(store.records.count, 1)

        try store.rename(id: id, to: "Build Mini")
        XCTAssertEqual(store.records.first?.name, "Build Mini")
        let candidate = DroneDiscoveryCandidate(
            id: "build",
            displayName: "Build Mini",
            endpoint: .bonjour(name: "build", type: "_blau-drone._tcp", domain: "local."),
            advertisedProtocolVersions: [1]
        )
        let otherPersistence = DroneRegistryPersistence(
            url: temporaryDirectory.appendingPathComponent("discovered.json")
        )
        let otherStore = DroneStore(
            persistence: otherPersistence,
            transport: transport,
            makeID: { id }
        )
        _ = try otherStore.pair(candidate)
        otherStore.applyDiscoveredCandidates([
            DroneDiscoveryCandidate(
                id: "build",
                displayName: "Build Mini",
                endpoint: .bonjour(name: "build-new", type: "_blau-drone._tcp", domain: "local."),
                advertisedProtocolVersions: [1]
            ),
        ])
        XCTAssertEqual(otherStore.records.first?.endpoints.first?.displayText, "build-new")

        await otherStore.forget(id: id)
        XCTAssertEqual(transport.revokedIDs, [id])
        XCTAssertTrue(otherStore.records.isEmpty)
        XCTAssertEqual(try otherPersistence.load().count, 0)
    }

    func testInterruptedPairingClearsOnlyTheExpiredPrompt() throws {
        let transport = RegistryFakeTransport()
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        let store = DroneStore(persistence: persistence, transport: transport)
        let first = try store.addManual(name: "First", host: "192.168.1.20", port: "7400")
        let second = try store.addManual(name: "Second", host: "192.168.1.21", port: "7400")
        store.start()
        defer { store.stop() }
        for peer in [first, second] {
            transport.onPairingRequest?(DronePairingRequest(
                peerID: DronePeerID(rawValue: peer), peerPublicKey: Data(), verificationCode: "123456", isKeyChange: false
            ))
        }
        XCTAssertEqual(store.pairingRequests.count, 2)
        let expired = try XCTUnwrap(store.pairingRequests.values.first { $0.peerID.rawValue == first })
        store.retry(id: first)
        store.resolvePairing(requestID: expired.id, approved: true)
        XCTAssertTrue(transport.approvedIDs.isEmpty)
        XCTAssertEqual(store.pairingRequests.values.map { $0.peerID.rawValue }, [second])
        store.stop()
        XCTAssertTrue(store.pairingRequests.isEmpty)
    }

    func testFifteenSupervisorsStopAfterBoundedReconnectSleep() async throws {
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        let timing = DroneSupervisorTiming(sleep: { _ in throw CancellationError() })
        let store = DroneStore(
            persistence: persistence,
            transport: RegistryFakeTransport(),
            timing: timing
        )
        for index in 0..<15 {
            _ = try store.addManual(name: "Worker \(index)", host: "192.168.1.\(index + 10)", port: "7400")
        }
        store.start()
        for _ in 0..<20 {
            if store.diagnostics.values.allSatisfy({ $0.connectAttempts == 1 }) { break }
            await Task.yield()
        }
        XCTAssertEqual(store.diagnostics.count, 15)
        XCTAssertTrue(store.diagnostics.values.allSatisfy { $0.connectAttempts == 1 })
        XCTAssertTrue(store.states.values.allSatisfy {
            if case .offline(let issue, _) = $0 { return issue == .connectionFailed }
            return false
        })
        store.stop()
    }

    func testInvalidManualEndpointNeverFallsBackToLocal() {
        let store = DroneStore(
            persistence: DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json")),
            transport: RegistryFakeTransport()
        )
        XCTAssertThrowsError(try store.addManual(name: "Bad", host: "bad host", port: "0"))
        XCTAssertTrue(store.records.isEmpty)
    }

    func testDiscoveryParsesTXTMetadataAndDisambiguatesDuplicateNames() {
        let named = DroneDiscovery.candidate(
            serviceName: "drone-38F7E45E-4348-48ED-9A9B-22AB6051ED5C",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: [
                "version": "1",
                "name": "  Mini\n 1 \u{0000} ",
                "host": "mini-1.local",
                "model": "Mac mini (2024)",
                "chip": "Apple M4 Pro",
            ]
        )
        XCTAssertEqual(named.displayName, "Mini 1")
        XCTAssertEqual(named.hostName, "mini-1.local")
        XCTAssertEqual(named.hardware, DroneHardwarePresentation(model: "Mac mini (2024)", processor: "Apple M4 Pro"))
        XCTAssertEqual(named.advertisedProtocolVersions, [1])

        let hostOnly = DroneDiscovery.candidate(
            serviceName: "drone-FAC4C22E-22C1-4BF4-8139-362A6D893132",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: [
                "version": "1",
                "host": "studio-build.local",
            ]
        )
        XCTAssertEqual(hostOnly.displayName, "studio-build")
        XCTAssertEqual(hostOnly.hostName, "studio-build.local")

        let legacy = DroneDiscovery.candidate(
            serviceName: "drone-FAC4C22E-22C1-4BF4-8139-362A6D893132",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: [:]
        )
        XCTAssertEqual(legacy.displayName, "drone-FAC4C22E-22C1-4BF4-8139-362A6D893132")

        XCTAssertEqual(
            DroneSettingsViewController.discoverySubtitle(for: named, in: [named, hostOnly]),
            "mini-1.local · Mac mini (2024) · Apple M4 Pro · Unverified · protocol 1"
        )

        let duplicateA = DroneDiscovery.candidate(
            serviceName: "mac-mini-111111111111",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: ["version": "1", "name": "Mac mini", "model": "Mac mini (2024)"]
        )
        let duplicateB = DroneDiscovery.candidate(
            serviceName: "mac-mini-222222222222",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: ["version": "1", "name": "Mac mini", "model": "Mac mini (2024)"]
        )
        XCTAssertEqual(
            DroneSettingsViewController.discoverySubtitle(for: duplicateA, in: [duplicateA, duplicateB]),
            "Mac mini (2024) · ID 111111 · Unverified · protocol 1"
        )
        XCTAssertEqual(
            DroneSettingsViewController.discoverySubtitle(for: duplicateB, in: [duplicateA, duplicateB]),
            "Mac mini (2024) · ID 222222 · Unverified · protocol 1"
        )
    }

    func testApplyAuthenticatedPeerUpgradesLegacyUUIDNameAndPreservesCustomName() {
        let now = Date(timeIntervalSinceReferenceDate: 780_000_000)
        var legacyRecord = DroneRecord(
            id: UUID(),
            name: "drone-38F7E45E-4348-48ED-9A9B-22AB6051ED5C",
            endpoints: [.bonjour(name: "drone-38F7E45E-4348-48ED-9A9B-22AB6051ED5C", type: "_blau-drone._tcp", domain: "local.")]
        )
        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fingerprint",
            hardware: DroneHardwarePresentation(model: "Mac mini (2024)", processor: "Apple M4 Pro"),
            hello: DroneHello(
                capabilities: DroneProtocol.supportedCapabilities,
                selectedVersion: 1,
                displayName: "Mini 1",
                hostName: "mini-1.local",
                hardwareModel: "Mac mini (2024)",
                processor: "Apple M4 Pro"
            )
        )
        legacyRecord.applyAuthenticatedPeer(peer, at: now)
        XCTAssertEqual(legacyRecord.name, "Mini 1")
        XCTAssertEqual(legacyRecord.hardware.displayText, "Mac mini (2024) · Apple M4 Pro")

        var customRecord = DroneRecord(
            id: UUID(),
            name: "My Custom Name",
            endpoints: [.hostPort(host: "100.64.0.10", port: 7400)]
        )
        customRecord.applyAuthenticatedPeer(peer, at: now)
        XCTAssertEqual(customRecord.name, "My Custom Name")
        XCTAssertEqual(customRecord.hardware.displayText, "Mac mini (2024) · Apple M4 Pro")
    }

    func testDiscoveryParsesFleetTagAndAutoPairsMatchingCandidatesOnly() async throws {
        let transport = RegistryFakeTransport()
        transport.fleetTag = "0123456789abcdef"
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(sleep: { _ in throw CancellationError() })
        )
        store.start()
        defer { store.stop() }

        let matching = DroneDiscovery.candidate(
            serviceName: "mini-m4-01-111111111111",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: ["version": "1", "name": "mini-m4-01", "fleet": "0123456789ABCDEF"]
        )
        let stranger = DroneDiscovery.candidate(
            serviceName: "stranger-222222222222",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: ["version": "1", "name": "stranger", "fleet": "fedcba9876543210"]
        )
        let malformed = DroneDiscovery.candidate(
            serviceName: "malformed-333333333333",
            type: "_blau-drone._tcp",
            domain: "local.",
            txtRecord: ["version": "1", "name": "malformed", "fleet": "not-hex"]
        )
        XCTAssertEqual(matching.fleetTag, "0123456789abcdef")
        XCTAssertEqual(stranger.fleetTag, "fedcba9876543210")
        XCTAssertNil(malformed.fleetTag)

        store.discovery.apply([matching, stranger, malformed])
        XCTAssertEqual(store.records.map(\.name), ["mini-m4-01"])
        for _ in 0..<20 {
            if !transport.connectRequests.isEmpty { break }
            await Task.yield()
        }
        XCTAssertEqual(transport.connectRequests.first?.autoEnroll, true)

        // Forgetting an auto-paired Drone suppresses immediate re-addition on subsequent discovery.
        let addedID = try XCTUnwrap(store.records.first?.id)
        await store.forget(id: addedID)
        XCTAssertTrue(store.records.isEmpty)
        store.applyDiscoveredCandidates(store.discovery.candidates)
        XCTAssertTrue(store.records.isEmpty)

        // Rotating the fleet token clears suppression and yields a fresh enroll command.
        let command = try store.autoPairCommand()
        XCTAssertEqual(
            command,
            "brew update && brew install joeblau/hb/drone && drone setup --yes --enroll \(transport.enrollmentTokenValue)"
        )
        _ = try store.rotateFleetEnrollmentToken()
        XCTAssertEqual(store.records.map(\.name), ["mini-m4-01"])
    }

    func testFleetReEnrollmentUpdatesFingerprintWhileUnverifiedChangeStillFailsClosed() async throws {
        let transport = RegistryFakeTransport()
        let persistence = DroneRegistryPersistence(url: temporaryDirectory.appendingPathComponent("drones.json"))
        var saved = DroneRecord(name: "mini-m4-01", endpoints: [.hostPort(host: "100.64.0.10", port: 7400)])
        saved.verifiedIdentityFingerprint = "old-fingerprint"
        try persistence.save([saved])

        // 1. Unverified identity change must still fail closed with .identityMismatch.
        transport.nextPeer = DroneAuthenticatedPeer(
            identityFingerprint: "unverified-new-fingerprint",
            hardware: .unknown,
            hello: DroneHello(selectedVersion: 1),
            authenticatedViaFleetEnrollment: false
        )
        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false)
        )
        store.start()
        for _ in 0..<2_000 {
            if store.states[saved.id] == .unauthorized(.identityMismatch) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.states[saved.id], .unauthorized(.identityMismatch))
        XCTAssertEqual(store.records.first?.verifiedIdentityFingerprint, "old-fingerprint")

        // 2. Fleet auto-enroll alone MUST NOT silently replace an already-verified fingerprint.
        transport.nextPeer = DroneAuthenticatedPeer(
            identityFingerprint: "unverified-fleet-new-fingerprint",
            hardware: .unknown,
            hello: DroneHello(selectedVersion: 1),
            authenticatedViaFleetEnrollment: true,
            verifiedKeyRotation: false
        )
        store.retry(id: saved.id)
        for _ in 0..<2_000 {
            if transport.connectRequests.count == 2, store.states[saved.id] == .unauthorized(.identityMismatch) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.states[saved.id], .unauthorized(.identityMismatch))
        XCTAssertEqual(store.records.first?.verifiedIdentityFingerprint, "old-fingerprint")

        // 3. Prior-key-signed rotation proof (or explicit key-change approval) updates verifiedIdentityFingerprint cleanly.
        transport.nextPeer = DroneAuthenticatedPeer(
            identityFingerprint: "verified-fleet-new-fingerprint",
            hardware: .unknown,
            hello: DroneHello(selectedVersion: 1),
            authenticatedViaFleetEnrollment: true,
            verifiedKeyRotation: true
        )
        store.retry(id: saved.id)
        for _ in 0..<2_000 {
            if store.states[saved.id]?.isConnected == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.states[saved.id]?.isConnected, true)
        XCTAssertEqual(store.records.first?.verifiedIdentityFingerprint, "verified-fleet-new-fingerprint")
        store.stop()
    }
}

@MainActor
private final class RegistryFakeTransport: DroneTransportFactory {
    private(set) var revokedIDs: [UUID] = []
    private(set) var approvedIDs: [UUID] = []
    private(set) var connectRequests: [DroneTransportRequest] = []
    var fleetTag: String?
    var enrollmentTokenValue = "blau-drone-enroll-v1:testtoken"
    var nextPeer: DroneAuthenticatedPeer?
    var onPairingRequest: ((DronePairingRequest) -> Void)?

    func resolvePairing(requestID: UUID, approved: Bool) {
        if approved { approvedIDs.append(requestID) }
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        connectRequests.append(request)
        if let nextPeer {
            return RegistryFakeConnection(peer: nextPeer)
        }
        throw DroneTransportError.connectionFailed
    }

    func revoke(droneID: UUID) async throws {
        revokedIDs.append(droneID)
    }

    func fleetEnrollmentToken() throws -> String { enrollmentTokenValue }
    func rotateFleetEnrollmentToken() throws -> String { enrollmentTokenValue }
    func activeFleetTag() -> String? { fleetTag }
}

private final class RegistryFakeConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let lock = NSLock()
    private var waiter: CheckedContinuation<DroneEnvelope, any Error>?

    init(peer: DroneAuthenticatedPeer) { self.peer = peer }
    func send(_ envelope: DroneEnvelope) async throws {}
    func receive() async throws -> DroneEnvelope {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { waiter = continuation }
        }
    }
    func close() {
        let pending = lock.withLock { () -> CheckedContinuation<DroneEnvelope, any Error>? in
            defer { waiter = nil }
            return waiter
        }
        pending?.resume(throwing: DroneTransportError.disconnected)
    }
}
