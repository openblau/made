import CryptoKit
import Foundation

@main
enum DroneRevocationProof {
    @MainActor
    static func main() async throws {
        let storage = FailingStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let peer = DronePeerID()
        try pairings.approve(Curve25519.KeyAgreement.PrivateKey().publicKey, for: peer, replacing: nil)
        let transport = DroneLANTransport(role: .controller, identityStore: identity, pairingStore: pairings)
        let factory = DroneLANTransportFactory(transport: transport, identityStore: identity, pairingStore: pairings)
        storage.failDeletes = true
        do {
            try await factory.revoke(droneID: peer.rawValue)
            fatalError("Revoke returned success before failed pin deletion")
        } catch DroneTransportError.revocationFailed {}
        let retained = try pairings.pinnedKey(for: peer)
        precondition(retained != nil, "failed deletion lost the pin")
        storage.failDeletes = false
        try await factory.revoke(droneID: peer.rawValue)
        let removed = try pairings.pinnedKey(for: peer)
        let remaining = try pairings.pairedPeerIDs()
        precondition(removed == nil && remaining.isEmpty, "revoke completed before pin/index deletion")
        try await factory.revoke(droneID: peer.rawValue)
        try await verifyFactoryRefusesSilentPinOverwrite()
        print("Drone revocation proof passed: failure propagation, retained pin, successful retry, index removal, idempotency, pin-overwrite protection.")
    }

    @MainActor
    private static func verifyFactoryRefusesSilentPinOverwrite() async throws {
        let controllerStorage = FailingStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let enrollmentStore = DroneFleetEnrollmentKeyStore(storage: controllerStorage)
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let fleetKey = try enrollmentStore.loadOrCreate()

        // Existing verified pin for Worker 1.
        let worker1Key = Curve25519.KeyAgreement.PrivateKey()
        let droneID = UUID()
        let peerID = DronePeerID(rawValue: droneID)
        try controllerPairings.approve(worker1Key.publicKey, for: peerID, replacing: nil)

        // Rogue Worker 2 with same fleet enrollment key but DIFFERENT static key and no rotation proof.
        let rogueStorage = FailingStorage()
        let rogueWorker = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: rogueStorage),
            pairingStore: DronePairingStore(role: .worker, storage: rogueStorage),
            trustedControllers: [DroneTrustedPeerPolicy(
                controllerID: controllerID,
                publicKey: controllerKey.publicKey,
                enrollmentKey: fleetKey
            )]
        )
        let portBox = PortBox()
        rogueWorker.onEvent = { event in
            if case .listening(let port) = event {
                portBox.set(port)
            }
        }
        rogueWorker.startListening()
        defer { rogueWorker.stop() }
        var port: UInt16?
        for _ in 0..<200 {
            if let value = portBox.get() { port = value; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let port else { fatalError("rogue worker did not listen") }

        let factory = DroneLANTransportFactory(
            identityStore: controllerIdentity,
            pairingStore: controllerPairings,
            enrollmentKeyStore: enrollmentStore
        )
        do {
            _ = try await factory.connect(DroneTransportRequest(
                droneID: droneID,
                endpoint: .hostPort(host: "127.0.0.1", port: port),
                expectedIdentityFingerprint: worker1Key.publicKey.rawRepresentation.base64EncodedString(),
                hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
                requestPairing: false,
                autoEnroll: true,
                bonjourFleetTag: DroneFleetEnrollment.fleetTag(for: fleetKey)
            ))
            fatalError("DroneLANTransportFactory silently overwrote verified pin via autoEnroll")
        } catch DroneTransportError.identityMismatch {}
        let retainedPin = try controllerPairings.pinnedKey(for: peerID)
        precondition(
            retainedPin?.rawRepresentation == worker1Key.publicKey.rawRepresentation,
            "verified pin was mutated during rejected autoEnroll"
        )
    }
}

private final class PortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    func set(_ value: UInt16) { lock.withLock { port = value } }
    func get() -> UInt16? { lock.withLock { port } }
}

private final class FailingStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var failing = false
    var failDeletes: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws {
        try lock.withLock {
            if failing { throw DronePairingError.invalidPairingIndex }
            values.removeValue(forKey: account)
        }
    }
}
