#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
#if canImport(DronePOSIX)
import DronePOSIX
#endif

public enum DroneSecretStoreError: Error, Equatable, Sendable {
    case locked
    case invalidSecretName
    case invalidSecretValue
    case invalidEnvironmentVariableName
    case secretNotFound(String)
    case unsafeStorage
    case storageFailed
    case roundTripFailed
}

/// Metadata persisted in `secret-refs.json` — names and timestamps ONLY, never plaintext values.
public struct DronePortableSecretMetadata: Codable, Equatable, Hashable, Sendable {
    public static let defaultService = "app.blau.drone.secrets"

    public let name: String
    public let keychainService: String
    public let createdAt: Date
    public let verifiedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case name
        case keychainService = "keychain_service"
        case createdAt = "created_at"
        case verifiedAt = "verified_at"
    }

    public init(
        name: String,
        keychainService: String = Self.defaultService,
        createdAt: Date = Date(),
        verifiedAt: Date? = nil
    ) {
        self.name = name
        self.keychainService = keychainService
        self.createdAt = createdAt
        self.verifiedAt = verifiedAt
    }
}

/// Cross-platform secret-store seam (`DroneKeychainSecretStore` on macOS,
/// `DroneLinuxSecretStore` owner-only `0o600` encrypted local vault or
/// `libsecret` on Linux).
public protocol DroneSecretStoring: Sendable {
    func setSecret(name: String, value: String) throws
    func readSecret(name: String) throws -> String
    func deleteSecret(name: String) throws
    func listSecretNames() throws -> [String]
    func resolveEnvironment(references: [String: String]) throws -> [String: String]
}

/// Explicit memory-zeroing helper preventing dead-store elimination for
/// plaintext secrets and child `envp` buffers.
public enum DroneSecretZeroizer {
    public static func zero(_ buffer: inout [UInt8]) {
        guard !buffer.isEmpty else { return }
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            zero(base, count: raw.count)
        }
    }

    public static func zero(_ pointer: UnsafeMutableRawPointer, count: Int) {
        guard count > 0 else { return }
        #if canImport(DronePOSIX)
        drone_explicit_bzero(pointer, count)
        #elseif !os(Linux)
        _ = memset_s(pointer, count, 0, count)
        #else
        explicit_bzero(pointer, count)
        #endif
    }
}

/// Backend seam for Linux secret storage (encrypted local vault or `libsecret`).
public protocol DroneLinuxSecretBackend: Sendable {
    func store(service: String, name: String, value: Data) throws
    func load(service: String, name: String) throws -> Data
    func delete(service: String, name: String) throws
}

/// Fail-closed `libsecret` backend via `secret-tool`.
/// Refuses operation whenever the user's keyring is locked or unavailable.
public struct DroneLibsecretBackend: DroneLinuxSecretBackend {
    public typealias Runner = @Sendable (_ arguments: [String], _ stdin: Data?) throws -> (exitCode: Int32, stdout: Data)

    public let executablePath: String
    private let runTool: Runner

    public init(
        executablePath: String = "/usr/bin/secret-tool",
        runTool: @escaping Runner = DroneLibsecretBackend.defaultRunner
    ) {
        self.executablePath = executablePath
        self.runTool = runTool
    }

    public func store(service: String, name: String, value: Data) throws {
        let result = try runTool(
            ["store", "--label=Blau Drone Secret", "service", service, "account", name],
            value
        )
        guard result.exitCode == 0 else { throw DroneSecretStoreError.locked }
    }

    public func load(service: String, name: String) throws -> Data {
        let result = try runTool(["lookup", "service", service, "account", name], nil)
        guard result.exitCode == 0 else {
            throw result.exitCode == 1 ? DroneSecretStoreError.secretNotFound(name) : DroneSecretStoreError.locked
        }
        guard !result.stdout.isEmpty else { throw DroneSecretStoreError.secretNotFound(name) }
        return result.stdout
    }

    public func delete(service: String, name: String) throws {
        let result = try runTool(["clear", "service", service, "account", name], nil)
        guard result.exitCode == 0 || result.exitCode == 1 else { throw DroneSecretStoreError.locked }
    }

    public static func defaultRunner(arguments: [String], stdin: Data?) throws -> (exitCode: Int32, stdout: Data) {
        let executable = "/usr/bin/secret-tool"
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw DroneSecretStoreError.locked
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        var inPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        try process.run()
        if let stdin, let inPipe {
            try inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try inPipe.fileHandleForWriting.close()
        }
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout)
    }
}

/// Owner-only `0o600` ChaChaPoly-encrypted local vault for Linux headless
/// workers (and cross-platform tests). Never writes plaintext secrets to
/// `secret-refs.json`, logs, or ambient environment; fails closed when locked
/// or when key/vault file permissions fail checks.
public final class DroneLinuxSecretStore: DroneSecretStoring, @unchecked Sendable {
    public static let maxSecretValueBytes = 64 * 1_024
    public static let maxTrackedSecrets = 256
    private static let maxVaultFileBytes = 4 * 1_024 * 1_024
    private static let maxIndexFileBytes = 256 * 1_024

    private struct EncryptedVault: Codable {
        var schemaVersion = 1
        var entries: [String: Data] = [:]
    }

    private struct ReferenceIndex: Codable {
        var schemaVersion = 1
        var references: [DronePortableSecretMetadata] = []

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case references
        }
    }

    public let service: String
    public let vaultURL: URL
    public let keyURL: URL
    public let indexURL: URL
    public let lockURL: URL

    private let backend: (any DroneLinuxSecretBackend)?
    private let stateLock = NSLock()
    private var locked = false

    public init(
        paths: DronePaths,
        service: String = DronePortableSecretMetadata.defaultService,
        backend: (any DroneLinuxSecretBackend)? = nil
    ) {
        self.service = service
        vaultURL = paths.state.appendingPathComponent("secrets.vault")
        keyURL = paths.identity.appendingPathComponent("vault.key")
        indexURL = paths.secretReferencesIndex
        lockURL = paths.state.appendingPathComponent("secrets.lock")
        self.backend = backend
    }

    public init(
        stateDirectory: URL,
        identityDirectory: URL,
        service: String = DronePortableSecretMetadata.defaultService,
        backend: (any DroneLinuxSecretBackend)? = nil
    ) {
        self.service = service
        vaultURL = stateDirectory.appendingPathComponent("secrets.vault")
        keyURL = identityDirectory.appendingPathComponent("vault.key")
        indexURL = stateDirectory.appendingPathComponent("secret-refs.json")
        lockURL = stateDirectory.appendingPathComponent("secrets.lock")
        self.backend = backend
    }

    public var isLocked: Bool {
        stateLock.withLock { locked }
    }

    public func lock() {
        stateLock.withLock { locked = true }
    }

    public func unlock() {
        stateLock.withLock { locked = false }
    }

    public func setSecret(name: String, value: String) throws {
        try requireUnlocked()
        try validateSecretName(name)
        try validateSecretValue(value)
        var plaintext = Array(value.utf8)
        defer { DroneSecretZeroizer.zero(&plaintext) }
        let payload = Data(plaintext)

        try DroneFileSystem.ensurePrivateDirectory(vaultURL.deletingLastPathComponent())
        try DroneFileSystem.ensurePrivateDirectory(keyURL.deletingLastPathComponent())
        try withStorageLock {
            if let backend {
                try backend.store(service: service, name: name, value: payload)
                let roundTrip = try backend.load(service: service, name: name)
                guard roundTrip == payload else { throw DroneSecretStoreError.roundTripFailed }
            } else {
                let key = try loadOrCreateMasterKey()
                var vault = try loadVault()
                guard vault.entries[name] != nil || vault.entries.count < Self.maxTrackedSecrets else {
                    throw DroneSecretStoreError.storageFailed
                }
                let aad = Self.entryAAD(service: service, name: name)
                let sealed = try ChaChaPoly.seal(payload, using: key, authenticating: aad).combined
                vault.entries[name] = sealed
                try saveVault(vault)
                // Round-trip verification before recording metadata.
                let verifyVault = try loadVault()
                guard let stored = verifyVault.entries[name],
                      let box = try? ChaChaPoly.SealedBox(combined: stored),
                      let opened = try? ChaChaPoly.open(box, using: key, authenticating: aad),
                      opened == payload
                else {
                    throw DroneSecretStoreError.roundTripFailed
                }
            }
            try upsertMetadata(name: name, verifiedAt: Date())
        }
    }

    public func readSecret(name: String) throws -> String {
        try requireUnlocked()
        try validateSecretName(name)
        return try withStorageLock {
            let data: Data
            if let backend {
                data = try backend.load(service: service, name: name)
            } else {
                let key = try loadExistingMasterKey()
                let vault = try loadVault()
                guard let combined = vault.entries[name] else {
                    throw DroneSecretStoreError.secretNotFound(name)
                }
                let box = try ChaChaPoly.SealedBox(combined: combined)
                let aad = Self.entryAAD(service: service, name: name)
                data = try ChaChaPoly.open(box, using: key, authenticating: aad)
            }
            guard let string = String(data: data, encoding: .utf8),
                  !string.isEmpty,
                  !string.utf8.contains(0)
            else {
                throw DroneSecretStoreError.invalidSecretValue
            }
            return string
        }
    }

    public func deleteSecret(name: String) throws {
        try requireUnlocked()
        try validateSecretName(name)
        try withStorageLock {
            if let backend {
                try backend.delete(service: service, name: name)
            } else {
                var vault = try loadVault()
                vault.entries.removeValue(forKey: name)
                if FileManager.default.fileExists(atPath: vaultURL.path) {
                    try saveVault(vault)
                }
            }
            try removeMetadata(name: name)
        }
    }

    public func listSecretNames() throws -> [String] {
        try listSecretMetadata().map(\.name)
    }

    public func listSecretMetadata() throws -> [DronePortableSecretMetadata] {
        try withStorageLock {
            try loadIndex().references.sorted { $0.name < $1.name }
        }
    }

    public func resolveEnvironment(references: [String: String]) throws -> [String: String] {
        guard !references.isEmpty else { return [:] }
        try requireUnlocked()
        guard references.count <= DroneEnvironmentPolicy.maxEnvironmentReferences else {
            throw DroneSecretStoreError.invalidEnvironmentVariableName
        }
        var resolved: [String: String] = [:]
        resolved.reserveCapacity(references.count)
        for envName in references.keys.sorted() {
            guard DroneEnvironmentPolicy.isValidSecretEnvironmentVariableName(envName) else {
                throw DroneSecretStoreError.invalidEnvironmentVariableName
            }
            guard let secretName = references[envName] else { continue }
            resolved[envName] = try readSecret(name: secretName)
        }
        return resolved
    }

    private func requireUnlocked() throws {
        guard !isLocked else { throw DroneSecretStoreError.locked }
    }

    private func withStorageLock<T>(_ body: () throws -> T) throws -> T {
        try stateLock.withLock {
            try DroneFileSystem.ensurePrivateDirectory(lockURL.deletingLastPathComponent())
            do {
                return try DroneFileSystem.withFileLock(at: lockURL, body: body)
            } catch let error as DroneSecretStoreError {
                throw error
            } catch DroneWorkerError.unsafeFile {
                throw DroneSecretStoreError.unsafeStorage
            } catch {
                throw DroneSecretStoreError.storageFailed
            }
        }
    }

    private func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let existing = try? loadExistingMasterKey() {
            return existing
        }
        var info = stat()
        if lstat(keyURL.path, &info) == 0 {
            throw DroneSecretStoreError.unsafeStorage
        }
        let key = SymmetricKey(size: .bits256)
        var raw = key.withUnsafeBytes { Array($0) }
        defer { DroneSecretZeroizer.zero(&raw) }
        try DroneFileSystem.writeAtomically(Data(raw), to: keyURL, mode: 0o600)
        return key
    }

    private func loadExistingMasterKey() throws -> SymmetricKey {
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: keyURL, maxBytes: 32) else {
            throw DroneSecretStoreError.locked
        }
        guard data.count == 32 else {
            throw DroneSecretStoreError.unsafeStorage
        }
        return SymmetricKey(data: data)
    }

    private func loadVault() throws -> EncryptedVault {
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: vaultURL, maxBytes: Self.maxVaultFileBytes) else {
            return EncryptedVault()
        }
        let vault = try JSONDecoder().decode(EncryptedVault.self, from: data)
        guard vault.schemaVersion == 1, vault.entries.count <= Self.maxTrackedSecrets else {
            throw DroneSecretStoreError.unsafeStorage
        }
        return vault
    }

    private func saveVault(_ vault: EncryptedVault) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(vault)
        guard data.count <= Self.maxVaultFileBytes else {
            throw DroneSecretStoreError.storageFailed
        }
        try DroneFileSystem.writeAtomically(data, to: vaultURL, mode: 0o600)
    }

    private func loadIndex() throws -> ReferenceIndex {
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: indexURL, maxBytes: Self.maxIndexFileBytes) else {
            return ReferenceIndex()
        }
        let index = try JSONDecoder().decode(ReferenceIndex.self, from: data)
        guard index.schemaVersion == 1, index.references.count <= Self.maxTrackedSecrets else {
            throw DroneSecretStoreError.unsafeStorage
        }
        return index
    }

    private func saveIndex(_ index: ReferenceIndex) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(index)
        guard data.count <= Self.maxIndexFileBytes else {
            throw DroneSecretStoreError.storageFailed
        }
        try DroneFileSystem.writeAtomically(data, to: indexURL, mode: 0o600)
    }

    private func upsertMetadata(name: String, verifiedAt: Date?) throws {
        var index = try loadIndex()
        let createdAt = index.references.first { $0.name == name }?.createdAt ?? Date()
        index.references.removeAll { $0.name == name }
        index.references.append(DronePortableSecretMetadata(
            name: name,
            keychainService: service,
            createdAt: createdAt,
            verifiedAt: verifiedAt
        ))
        try saveIndex(index)
    }

    private func removeMetadata(name: String) throws {
        var index = try loadIndex()
        index.references.removeAll { $0.name == name }
        try saveIndex(index)
    }

    private func validateSecretName(_ name: String) throws {
        guard DroneEnvironmentPolicy.isValidSecretReferenceName(name) else {
            throw DroneSecretStoreError.invalidSecretName
        }
    }

    private func validateSecretValue(_ value: String) throws {
        let bytes = value.utf8
        guard !bytes.isEmpty,
              bytes.count <= Self.maxSecretValueBytes,
              !bytes.contains(0),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw DroneSecretStoreError.invalidSecretValue
        }
    }

    private static func entryAAD(service: String, name: String) -> Data {
        Data("blau-drone-vault-v1:\(service):\(name)".utf8)
    }
}
