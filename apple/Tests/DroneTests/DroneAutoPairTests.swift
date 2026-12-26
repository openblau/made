import CryptoKit
import Darwin
import Foundation
import Network
import Testing

struct DroneAutoPairTests {
    @Test func filePairingStoragePersistsPrivateFilesAndMigratesLegacyOnce() throws {
        let root = try makeTempDir("file-storage")
        defer { try? FileManager.default.removeItem(at: root) }
        let identityDir = root.appendingPathComponent("identity", isDirectory: true)
        let pairingsDir = root.appendingPathComponent("pairings", isDirectory: true)

        let legacy = InMemoryPairingStorage()
        let legacyIdentity = DroneIdentityStore(role: .worker, storage: legacy)
        let legacyPairings = DronePairingStore(role: .worker, storage: legacy)
        let originalKey = try legacyIdentity.loadOrCreate()
        let originalPeerID = try legacyIdentity.loadOrCreatePeerID()
        let controllerID = DronePeerID()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey().publicKey
        try legacyPairings.approve(controllerKey, for: controllerID, replacing: nil)

        let storage = DroneFilePairingStorage(
            identityDirectory: identityDir,
            pairingsDirectory: pairingsDir,
            legacyFallback: legacy
        )
        #expect(storage.migrateLegacyAccountsIfNeeded(role: .worker))

        // Once migrated, legacy Keychain must never be queried again.
        legacy.failAllReads = true
        let migratedIdentity = DroneIdentityStore(role: .worker, storage: storage)
        let migratedPairings = DronePairingStore(role: .worker, storage: storage)
        #expect(try migratedIdentity.loadOrCreate().rawRepresentation == originalKey.rawRepresentation)
        #expect(try migratedIdentity.loadOrCreatePeerID() == originalPeerID)
        #expect(try migratedPairings.pairedPeerIDs() == [controllerID])
        #expect(try migratedPairings.pinnedKey(for: controllerID)?.rawRepresentation == controllerKey.rawRepresentation)

        // Verify 0700 directory and 0600 file permissions.
        #expect(DroneFileSystem.hasMode(identityDir, mode: 0o700))
        #expect(DroneFileSystem.hasMode(pairingsDir, mode: 0o700))
        let identityFile = identityDir.appendingPathComponent("\(migratedIdentity.account).bin")
        #expect(DroneFileSystem.hasMode(identityFile, mode: 0o600))

        // Delete removes from both disk and legacy fallback.
        legacy.failAllReads = false
        try migratedPairings.revoke(controllerID)
        #expect(try migratedPairings.pinnedKey(for: controllerID) == nil)
        #expect(try legacyPairings.pinnedKey(for: controllerID) == nil)
    }

    @Test func filePairingStorageRejectsSymlinksAndWorldReadableFiles() throws {
        let root = try makeTempDir("file-storage-unsafe")
        defer { try? FileManager.default.removeItem(at: root) }
        let identityDir = root.appendingPathComponent("identity", isDirectory: true)
        let pairingsDir = root.appendingPathComponent("pairings", isDirectory: true)
        try FileManager.default.createDirectory(at: identityDir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: identityDir)
        try FileManager.default.createDirectory(at: pairingsDir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: pairingsDir)

        let storage = DroneFilePairingStorage(identityDirectory: identityDir, pairingsDirectory: pairingsDir)
        let badFile = identityDir.appendingPathComponent("app.blau.drone.identity.worker.bin")
        try Data(repeating: 1, count: 32).write(to: badFile)
        try DroneFileSystem.setMode(0o644, for: badFile)
        #expect(throws: DronePairingError.invalidIdentity) {
            _ = try storage.read(account: "app.blau.drone.identity.worker")
        }
        try FileManager.default.removeItem(at: badFile)

        let target = root.appendingPathComponent("target.bin")
        try Data(repeating: 2, count: 32).write(to: target)
        #expect(symlink(target.path, badFile.path) == 0)
        #expect(throws: DronePairingError.invalidIdentity) {
            _ = try storage.read(account: "app.blau.drone.identity.worker")
        }
    }

    @Test func enrollmentTokenRoundTripsBetweenSharedAndDroneSupportParsers() throws {
        let controllerID = DronePeerID()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let enrollmentKey = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)

        let token = try DroneFleetEnrollment.encodeToken(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            enrollmentKey: enrollmentKey
        )
        #expect(token.hasPrefix(DroneFleetEnrollment.tokenPrefix))

        let decodedShared = try DroneFleetEnrollment.decodeToken(token)
        #expect(decodedShared.controllerID == controllerID)
        #expect(decodedShared.controllerPublicKey == controllerKey.publicKey.rawRepresentation)
        #expect(decodedShared.enrollmentKey == enrollmentKey)

        let decodedSupport = try DroneTrustedControllerParser.parseEnrollmentToken(
            token,
            permissions: ["terminal", "jobs", "agent"]
        )
        #expect(decodedSupport.controllerID == controllerID.rawValue)
        #expect(decodedSupport.publicKeyData == controllerKey.publicKey.rawRepresentation)
        #expect(decodedSupport.enrollmentKeyData == enrollmentKey)
        #expect(decodedSupport.fleetTag == DroneFleetEnrollment.fleetTag(for: enrollmentKey))
        #expect(decodedSupport.fleetTag?.count == DroneFleetEnrollment.fleetTagHexLength)

        let keyOnlySpec = "\(controllerID.rawValue.uuidString):\(controllerKey.publicKey.rawRepresentation.base64EncodedString())"
        let keyOnlyRecord = try DroneTrustedControllerParser.parseTrustedControllerSpec(
            keyOnlySpec,
            permissions: ["jobs"]
        )
        #expect(keyOnlyRecord.controllerID == controllerID.rawValue)
        #expect(keyOnlyRecord.enrollmentKeyBase64 == nil)
        #expect(keyOnlyRecord.fleetTag == nil)

        let setupEnroll = try DroneSetupOptions.parse(["--enroll", token, "--yes"])
        #expect(setupEnroll.enrollToken == token)
        #expect(setupEnroll.resolvedTrustedControllerSpec(environment: [:]) == token)

        // The arguments `DroneStore.autoPairCommand(token:)` copies from Pilot.
        let copied = try DroneSetupOptions.parse(["--yes", "--enroll", token])
        #expect(copied.assumeYes && copied.enrollToken == token)
        // It must allow terminals even on a restricted Drone, and keep `agent`.
        let root = try makeTempDir("enroll-permissions")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DronePaths(environment: ["BLAU_DRONE_ROOT": root.path])
        try paths.prepareInstallationDirectories()
        let restricted = paths.configured(workspace: nil, permissionsPolicy: "jobs,agent")
        try DroneFileSystem.writeAtomically(DroneLaunchAgent.encode(paths: restricted), to: paths.launchAgent, mode: 0o644)
        #expect(try copied.resolvedPermissions(paths: paths) == ["terminal", "jobs", "files", "git", "agent"])

        let setupTrust = try DroneSetupOptions.parse(["--trust-controller=\(keyOnlySpec)"])
        #expect(setupTrust.trustController == keyOnlySpec)

        #expect(throws: (any Error).self) {
            _ = try DroneSetupOptions.parse(["--enroll", token, "--trust-controller", keyOnlySpec])
        }
        #expect(throws: (any Error).self) {
            _ = try DroneSetupOptions.parse(["--enroll", "blau-drone-enroll-v1:invalid"])
        }

        let cliEnroll = try DroneTrustedControllerCLIOptions.parse([token, "--grant", "all"], requireEnrollmentToken: true)
        #expect(cliEnroll.spec == token)
        #expect(cliEnroll.grantPermissions == DronePermissionsPolicy.allNames)
    }

    @Test func enrollmentWarnsWhenTheWorkerBlocksAGrant() throws {
        let requested = ["terminal", "jobs", "files"]
        let split = DronePermissionsPolicy.partition(requested, ceiling: "jobs,agent")
        #expect(split.allowed == ["jobs"] && split.blocked == ["terminal", "files"])
        let warning = try #require(DronePermissionsPolicy.blockedGrantWarning(requested, ceiling: "jobs,agent"))
        #expect(warning.contains("allow only jobs,agent, so these grants are blocked: terminal,files."))
        // The fix must keep what the Drone already allows.
        #expect(warning.contains("drone setup --yes --permissions terminal,jobs,files,agent\n"))
        #expect(DronePermissionsPolicy.blockedGrantWarning(requested, ceiling: "all") == nil)
        // The worker reads a missing policy as no access.
        #expect(DronePermissionsPolicy.partition(requested, ceiling: nil).allowed.isEmpty)
        #expect(DronePermissionsPolicy.blockedGrantWarning(requested, ceiling: "")?.contains("allow nothing") == true)
    }

    @Test func trustedControllerStoreEnforcesPrivateModeAndRoundTrips() throws {
        let root = try makeTempDir("trusted-store")
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("config/trusted-controllers.json")
        let store = DroneTrustedControllerStore(fileURL: fileURL)

        let controllerID = UUID()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey
        let secret = DronePairingAnnouncement.randomBytes(32)
        let record = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: key.rawRepresentation.base64EncodedString(),
            permissions: ["terminal", "jobs"],
            enrollmentKeyBase64: secret.base64EncodedString()
        )
        try store.upsert(record)
        #expect(DroneFileSystem.hasMode(fileURL, mode: 0o600))
        #expect(try store.load() == [record])
        #expect(store.primaryFleetTag() == record.fleetTag)

        let updated = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: key.rawRepresentation.base64EncodedString(),
            permissions: ["terminal", "jobs", "agent"],
            enrollmentKeyBase64: secret.base64EncodedString()
        )
        try store.upsert(updated)
        #expect(try store.load() == [updated])

        #expect(try store.remove(controllerID: controllerID))
        #expect(try store.load().isEmpty)
    }

    @Test func autoEnrollAuthenticatesWithZeroPromptsAndRejectsUnenrolledPeers() async throws {
        let workerStorage = InMemoryPairingStorage()
        let controllerStorage = InMemoryPairingStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)

        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let enrollmentKey = try DroneFleetEnrollmentKeyStore(storage: controllerStorage).loadOrCreate()
        let workerPeer = DronePeerID()

        let trusted = [DroneTrustedPeerPolicy(
            controllerID: controllerID,
            publicKey: controllerKey.publicKey,
            enrollmentKey: enrollmentKey
        )]
        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPairings,
            trustedControllers: trusted
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings
        )
        let workerEvents = EventRecorder()
        let controllerEvents = EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }
        defer {
            controller.stop()
            worker.stop()
        }

        worker.startListening()
        let port = try await waitForValue { workerEvents.listeningPort }

        // 1. Rogue controller with wrong enrollment key fails silently with zero worker approval prompt.
        let rogueStorage = InMemoryPairingStorage()
        let rogue = DroneLANTransport(
            role: .controller,
            identityStore: DroneIdentityStore(role: .controller, storage: rogueStorage),
            pairingStore: DronePairingStore(role: .controller, storage: rogueStorage)
        )
        let rogueEvents = EventRecorder()
        rogue.onEvent = { rogueEvents.record($0) }
        defer { rogue.stop() }
        rogue.autoEnroll(
            peerID: DronePeerID(),
            host: "127.0.0.1",
            port: port,
            enrollmentKey: DronePairingAnnouncement.randomBytes(32)
        )
        _ = try await waitForValue { rogueEvents.disconnectCount > 0 ? true : nil }
        #expect(workerEvents.pairingRequestCount == 0)
        #expect(workerEvents.connectedCount == 0)

        // 2. Enrolled controller auto-pairs with ZERO approval prompts on either Mac.
        controller.autoEnroll(peerID: workerPeer, host: "127.0.0.1", port: port, enrollmentKey: enrollmentKey)
        let firstConnection = try await waitForValue { controllerEvents.lastConnectedID }
        _ = try await waitForValue { workerEvents.connectedCount == 1 ? true : nil }
        #expect(workerEvents.pairingRequestCount == 0)
        #expect(controllerEvents.pairingRequestCount == 0)
        #expect(try controllerPairings.pinnedKey(for: workerPeer) != nil)
        #expect(try workerPairings.pinnedKey(for: controllerID)?.rawRepresentation == controllerKey.publicKey.rawRepresentation)

        // 3. Reconnect after worker restart uses saved pins directly, still with zero prompts.
        controller.disconnect(firstConnection)
        _ = try await waitForValue { controllerEvents.disconnectCount >= 1 ? true : nil }
        worker.stop()

        let restartedWorker = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: workerStorage),
            pairingStore: DronePairingStore(role: .worker, storage: workerStorage),
            trustedControllers: trusted
        )
        let restartedEvents = EventRecorder()
        restartedWorker.onEvent = { restartedEvents.record($0) }
        defer { restartedWorker.stop() }
        restartedWorker.startListening()
        let newPort = try await waitForValue { restartedEvents.listeningPort }

        controller.connect(peerID: workerPeer, host: "127.0.0.1", port: newPort)
        _ = try await waitForValue { controllerEvents.connectedCount == 2 ? true : nil }
        _ = try await waitForValue { restartedEvents.connectedCount == 1 ? true : nil }
        #expect(restartedEvents.pairingRequestCount == 0)
        #expect(controllerEvents.pairingRequestCount == 0)
    }

    @Test func handshakeTimeoutReportsTimedOutRatherThanAuthentication() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let stalled = StalledConnections()
        listener.newConnectionHandler = { connection in
            stalled.append(connection)
            connection.start(queue: .global())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let bound = listener.port?.rawValue {
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: bound)
                }
            }
            listener.start(queue: .global())
        }
        defer {
            listener.cancel()
            stalled.cancelAll()
        }

        let storage = InMemoryPairingStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let peerID = DronePeerID()
        try pairings.approve(Curve25519.KeyAgreement.PrivateKey().publicKey, for: peerID, replacing: nil)
        let controller = DroneLANTransport(role: .controller, identityStore: identity, pairingStore: pairings)
        let events = EventRecorder()
        controller.onEvent = { events.record($0) }
        defer { controller.stop() }

        controller.connect(peerID: peerID, host: "127.0.0.1", port: port)
        let failure = try await waitForValue(timeout: .seconds(DroneLimits.handshakeTimeout + 4)) {
            events.lastFailure
        }
        #expect(failure == .timedOut)
    }

    @Test func enrollmentV2TokenEnforcesExpiryHostBindingHKDFDerivationAndSingleUseLedger() throws {
        let root = try makeTempDir("enroll-v2")
        defer { try? FileManager.default.removeItem(at: root) }

        let controllerID = DronePeerID()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let fleetMasterKey = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let futureExpiry = now.addingTimeInterval(900)
        let pastExpiry = now.addingTimeInterval(-60)

        let boundA = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMasterKey,
            expiresAt: futureExpiry,
            hostBinding: "Mini-Build-01.local."
        )
        let boundB = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMasterKey,
            expiresAt: futureExpiry,
            hostBinding: "Mini-Build-02.local"
        )
        #expect(boundA.token.hasPrefix(DroneFleetEnrollment.tokenV2Prefix))
        #expect(boundA.derivedEnrollmentKey != fleetMasterKey)
        #expect(boundA.derivedEnrollmentKey != boundB.derivedEnrollmentKey)
        #expect(boundA.hostBindingHash != boundB.hostBindingHash)

        // Shared decoder succeeds on matching host (case-insensitive, trailing-dot normalized).
        let decodedShared = try DroneFleetEnrollment.decodeToken(
            boundA.token,
            now: now,
            expectedHostBindings: ["mini-build-01.local"]
        )
        #expect(decodedShared.version == 2)
        #expect(decodedShared.controllerID == controllerID)
        #expect(decodedShared.controllerPublicKey == controllerKey.publicKey.rawRepresentation)
        #expect(decodedShared.enrollmentKey == boundA.derivedEnrollmentKey)
        #expect(decodedShared.tokenID != nil)
        #expect(decodedShared.hostBindingHash == boundA.hostBindingHash)

        // Wrong host binding fails closed.
        #expect(throws: DronePairingError.invalidAnnouncement) {
            _ = try DroneFleetEnrollment.decodeV2Token(
                boundA.token,
                now: now,
                expectedHostBindings: ["other-mac.local"]
            )
        }

        // Expired v2 token fails closed in both Shared and DroneSupport parsers.
        let expired = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMasterKey,
            expiresAt: pastExpiry
        )
        #expect(throws: DronePairingError.invalidAnnouncement) {
            _ = try DroneFleetEnrollment.decodeV2Token(expired.token, now: now)
        }
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try DroneTrustedControllerParser.parseEnrollmentToken(
                expired.token,
                permissions: ["terminal", "jobs"],
                now: now
            )
        }

        // Single-use ledger persists mode 0600, rejects replay, and fails closed on host mismatch.
        let store = DroneTrustedControllerStore(
            fileURL: root.appendingPathComponent("config/trusted-controllers.json")
        )
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try store.enroll(
                boundA.token,
                permissions: ["terminal", "jobs"],
                hostBindings: ["wrong-host.local"],
                now: now
            )
        }
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try store.enroll(
                boundA.token,
                permissions: ["terminal", "jobs"],
                hostBindings: nil,
                now: now
            )
        }
        let enrolled = try store.enroll(
            boundA.token,
            permissions: ["terminal", "jobs"],
            hostBindings: ["mini-build-01.local"],
            now: now
        )
        #expect(enrolled.controllerID == controllerID.rawValue)
        #expect(enrolled.enrollmentKeyData == boundA.derivedEnrollmentKey)
        #expect(enrolled.enrollmentTokenID == decodedShared.tokenID)
        #expect(DroneFileSystem.hasMode(store.fileURL, mode: 0o600))
        #expect(DroneFileSystem.hasMode(store.consumedTokensFileURL, mode: 0o600))

        // Replaying the same single-use v2 token fails closed.
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try store.enroll(
                boundA.token,
                permissions: ["terminal", "jobs"],
                hostBindings: ["mini-build-01.local"],
                now: now.addingTimeInterval(5)
            )
        }

        // After expiry, garbage collection removes expired ledger entries when a new token is consumed.
        let afterExpiry = futureExpiry.addingTimeInterval(10)
        let fresh = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMasterKey,
            expiresAt: afterExpiry.addingTimeInterval(600)
        )
        _ = try store.enroll(
            fresh.token,
            permissions: ["terminal", "jobs"],
            hostBindings: ["mini-build-01.local"],
            now: afterExpiry
        )
        let ledger = DroneConsumedEnrollmentTokenStore(fileURL: store.consumedTokensFileURL)
        let activeEntries = try ledger.activeEntries(now: afterExpiry)
        #expect(activeEntries.count == 1)
        #expect(activeEntries.first?.tokenID != decodedShared.tokenID)
    }

    @Test func autoEnrollNeverSilentlyOverwritesExistingVerifiedPinWithoutRotationProof() async throws {
        let controllerStorage = InMemoryPairingStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let enrollmentKey = try DroneFleetEnrollmentKeyStore(storage: controllerStorage).loadOrCreate()

        // Pair legitimately with Worker 1 so `controllerPairings` has a verified pin.
        let worker1Storage = InMemoryPairingStorage()
        let worker1Identity = DroneIdentityStore(role: .worker, storage: worker1Storage)
        let worker1Key = try worker1Identity.loadOrCreate()
        let workerPeer = DronePeerID()
        try controllerPairings.approve(worker1Key.publicKey, for: workerPeer, replacing: nil)

        // Worker 2 holds the compromised fleet enrollment key but a DIFFERENT static key and NO rotation proof.
        let rogueWorkerStorage = InMemoryPairingStorage()
        let rogueWorkerIdentity = DroneIdentityStore(role: .worker, storage: rogueWorkerStorage)
        let rogueWorkerPairings = DronePairingStore(role: .worker, storage: rogueWorkerStorage)
        let trusted = [DroneTrustedPeerPolicy(
            controllerID: controllerID,
            publicKey: controllerKey.publicKey,
            enrollmentKey: enrollmentKey
        )]
        let rogueWorker = DroneLANTransport(
            role: .worker,
            identityStore: rogueWorkerIdentity,
            pairingStore: rogueWorkerPairings,
            trustedControllers: trusted
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings
        )
        let rogueEvents = EventRecorder()
        let controllerEvents = EventRecorder()
        rogueWorker.onEvent = { rogueEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }
        defer {
            controller.stop()
            rogueWorker.stop()
        }

        rogueWorker.startListening()
        let roguePort = try await waitForValue { rogueEvents.listeningPort }
        controller.autoEnroll(
            peerID: workerPeer,
            host: "127.0.0.1",
            port: roguePort,
            enrollmentKey: enrollmentKey
        )
        let failure = try await waitForValue { controllerEvents.lastFailure }
        #expect(failure == .identityMismatch)
        #expect(controllerEvents.connectedCount == 0)
        // Existing verified pin MUST remain untouched.
        #expect(try controllerPairings.pinnedKey(for: workerPeer)?.rawRepresentation == worker1Key.publicKey.rawRepresentation)

        // Now Worker 1 legitimately rotates its static key and presents a BLAUDRONEPAIR3 rotation proof
        // derived from `worker1Key` (proving possession of the prior static private key).
        let rotatedWorkerStorage = InMemoryPairingStorage()
        let rotatedWorkerIdentity = DroneIdentityStore(role: .worker, storage: rotatedWorkerStorage)
        let rotatedWorkerPairings = DronePairingStore(role: .worker, storage: rotatedWorkerStorage)
        let rotatedWorkerKey = try rotatedWorkerIdentity.loadOrCreate()
        let rotatedWorker = DroneLANTransport(
            role: .worker,
            identityStore: rotatedWorkerIdentity,
            pairingStore: rotatedWorkerPairings,
            trustedControllers: trusted,
            priorLocalKey: worker1Key
        )
        let rotatedEvents = EventRecorder()
        rotatedWorker.onEvent = { rotatedEvents.record($0) }
        defer { rotatedWorker.stop() }
        rotatedWorker.startListening()
        let rotatedPort = try await waitForValue { rotatedEvents.listeningPort }

        controller.autoEnroll(
            peerID: workerPeer,
            host: "127.0.0.1",
            port: rotatedPort,
            enrollmentKey: enrollmentKey
        )
        let connectedID = try await waitForValue { controllerEvents.lastConnectedID }
        #expect(controller.consumeVerifiedKeyRotation(for: connectedID))
        #expect(try controllerPairings.pinnedKey(for: workerPeer)?.rawRepresentation == rotatedWorkerKey.publicKey.rawRepresentation)
    }

    @Test func trustedControllerStoreConcurrentFlockUpsertsNeverLoseEntries() async throws {
        let root = try makeTempDir("trusted-flock")
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("config/trusted-controllers.json")
        let store = DroneTrustedControllerStore(fileURL: fileURL)

        let records = (0 ..< 16).map { _ in
            DroneTrustedControllerRecord(
                controllerID: UUID(),
                publicKeyBase64: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                permissions: ["terminal", "jobs"]
            )
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for record in records {
                group.addTask {
                    _ = try store.upsert(record)
                }
            }
            try await group.waitForAll()
        }
        let loaded = try store.load()
        #expect(loaded.count == records.count)
        #expect(Set(loaded.map(\.controllerID)) == Set(records.map(\.controllerID)))
        #expect(DroneFileSystem.hasMode(fileURL, mode: 0o600))
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-autopair-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: dir)
        return dir
    }

    private func waitForValue<T>(
        timeout: Duration = .seconds(10),
        _ read: @Sendable () -> T?
    ) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = read() { return value }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw DroneWorkerError.processTimedOut
    }
}

private final class InMemoryPairingStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var shouldFailReads = false

    var failAllReads: Bool {
        get { lock.withLock { shouldFailReads } }
        set { lock.withLock { shouldFailReads = newValue } }
    }

    func read(account: String) throws -> Data? {
        try lock.withLock {
            if shouldFailReads { throw DronePairingError.invalidIdentity }
            return values[account]
        }
    }

    func write(_ data: Data, account: String) throws {
        lock.withLock { values[account] = data }
    }

    func delete(account: String) throws {
        _ = lock.withLock { values.removeValue(forKey: account) }
    }
}

private final class StalledConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    func append(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
    }

    func cancelAll() {
        let items = lock.withLock { () -> [NWConnection] in
            defer { connections.removeAll() }
            return connections
        }
        items.forEach { $0.cancel() }
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    private var connected = 0
    private var lastConnected: DroneConnectionID?
    private var disconnects = 0
    private var pairingRequests = 0
    private var failure: DroneTransportFailure?

    var listeningPort: UInt16? { lock.withLock { port } }
    var connectedCount: Int { lock.withLock { connected } }
    var lastConnectedID: DroneConnectionID? { lock.withLock { lastConnected } }
    var disconnectCount: Int { lock.withLock { disconnects } }
    var pairingRequestCount: Int { lock.withLock { pairingRequests } }
    var lastFailure: DroneTransportFailure? { lock.withLock { failure } }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let bound):
                port = bound
            case .connected(let id, _, _):
                connected += 1
                lastConnected = id
            case .disconnected:
                disconnects += 1
            case .pairingRequired:
                pairingRequests += 1
            case .failed(_, let reason):
                failure = reason
            default:
                break
            }
        }
    }
}
