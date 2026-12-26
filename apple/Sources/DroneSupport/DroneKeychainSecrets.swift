import Darwin
import Foundation
import LocalAuthentication
import Security

enum DroneKeychainSecretLimits {
    static let defaultService = DroneSecretReferenceMetadata.defaultKeychainService
    static let maxSecretNameBytes = DroneEnvironmentPolicy.maxSecretReferenceNameBytes
    static let maxServiceNameBytes = 128
    static let maxSecretValueBytes = 64 * 1_024
    static let maxEnvironmentNameBytes = DroneEnvironmentPolicy.maxEnvironmentNameBytes
    static let maxEnvironmentReferences = DroneEnvironmentPolicy.maxEnvironmentReferences
    static let maxTrackedSecrets = 256
    static let maxIndexFileBytes = 256 * 1_024
}

enum DroneKeychainSecretError: Error, Equatable, Sendable, LocalizedError {
    case invalidSecretName
    case invalidServiceName
    case invalidSecretValue
    case invalidAccessPolicy
    case invalidEnvironmentVariableName
    case tooManyEnvironmentReferences(count: Int, maximum: Int)
    case keychainLocked
    case secretNotFound(name: String)
    case roundTripVerificationFailed(name: String)
    case keychainOperationFailed(operation: String, status: Int32, detail: String?)
    case indexStorageFailed
    case unsafeIndexFile

    var errorDescription: String? {
        switch self {
        case .invalidSecretName:
            "Secret name must be 1-128 ASCII characters starting with a letter or digit using only [A-Za-z0-9._-] without '..'."
        case .invalidServiceName:
            "Keychain service namespace must be 1-128 ASCII characters starting with a letter or digit using only [A-Za-z0-9._-] without '..'."
        case .invalidSecretValue:
            "Secret value must be non-empty, contain no NUL bytes, and stay within the maximum size limit."
        case .invalidAccessPolicy:
            "Keychain access policy must specify a valid Apple Team ID, bundle identifiers, and access group."
        case .invalidEnvironmentVariableName:
            "Environment variable name is invalid or reserved and cannot receive a Keychain secret."
        case .tooManyEnvironmentReferences(let count, let maximum):
            "Requested \(count) secret environment references, exceeding the maximum of \(maximum)."
        case .keychainLocked:
            "Login Keychain is locked (errSecInteractionNotAllowed). On a headless Mac Mini, enable auto-login or unlock the login Keychain before running droned."
        case .secretNotFound(let name):
            "Keychain secret reference '\(name)' was not found."
        case .roundTripVerificationFailed(let name):
            "Round-trip Keychain verification failed for secret reference '\(name)'."
        case .keychainOperationFailed(let operation, let status, let detail):
            if let detail {
                "Keychain \(operation) failed with status \(status): \(detail)."
            } else {
                "Keychain \(operation) failed with status \(status)."
            }
        case .indexStorageFailed:
            "Failed to read or persist the secret reference index."
        case .unsafeIndexFile:
            "Secret reference index file failed ownership, permission, symlink, or size checks."
        }
    }
}

/// Team-ID-stable access policy for Drone Keychain items.
/// Anchors access control to `DEVELOPMENT_TEAM` and Drone bundle identifiers rather
/// than ephemeral `releases/<version>-<uuid>/droned` filesystem paths so items survive
/// seamless daemon upgrades without headless `errSecInteractionNotAllowed` ACL breakage.
struct DroneKeychainAccessPolicy: Codable, Equatable, Hashable, Sendable {
    static let defaultTeamID = "K78G42H4U2"
    static let defaultBundleIdentifiers = [
        "app.blau.drone",
        "app.blau.drone.cli",
        "app.blau.drone.menu",
    ]
    static let defaultAccessGroupSuffix = "app.blau.drone.secrets"

    let teamID: String
    let bundleIdentifiers: [String]
    let accessGroup: String
    let preferDataProtectionKeychain: Bool

    init(
        teamID: String = Self.defaultTeamID,
        bundleIdentifiers: [String] = Self.defaultBundleIdentifiers,
        accessGroup: String? = nil,
        preferDataProtectionKeychain: Bool = true
    ) {
        self.teamID = teamID
        self.bundleIdentifiers = bundleIdentifiers
        self.accessGroup = accessGroup ?? "\(teamID).\(Self.defaultAccessGroupSuffix)"
        self.preferDataProtectionKeychain = preferDataProtectionKeychain
    }

    /// Designated code-signing requirement anchored to Team ID + Drone identifiers.
    var designatedRequirementString: String {
        let clauses = bundleIdentifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        let identifierExpr = bundleIdentifiers.count > 1 ? "(\(clauses))" : clauses
        return "\(identifierExpr) and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// Stable, path-independent label surfaced in verification metadata.
    var policyLabel: String {
        "team:\(teamID):\(accessGroup)"
    }

    func validate() throws {
        guard Self.isValidTeamID(teamID),
              !bundleIdentifiers.isEmpty,
              bundleIdentifiers.count <= 8,
              bundleIdentifiers.allSatisfy(Self.isValidIdentifier),
              Self.isValidAccessGroup(accessGroup),
              Self.compilesDesignatedRequirement(designatedRequirementString)
        else {
            throw DroneKeychainSecretError.invalidAccessPolicy
        }
    }

    static func compilesDesignatedRequirement(_ requirementString: String) -> Bool {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess
    }

    private static func isValidTeamID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return (1 ... 32).contains(bytes.count)
            && bytes.allSatisfy { (0x30 ... 0x39).contains($0) || (0x41 ... 0x5A).contains($0) }
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... 128).contains(bytes.count), !value.contains("..") else { return false }
        return bytes.allSatisfy {
            (0x30 ... 0x39).contains($0)
                || (0x41 ... 0x5A).contains($0)
                || (0x61 ... 0x7A).contains($0)
                || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F
        }
    }

    private static func isValidAccessGroup(_ value: String) -> Bool {
        isValidIdentifier(value) && value.contains(".")
    }
}

/// Native Keychain broker seam so unit tests can inject deterministic in-memory
/// storage without touching the host Keychain or spawning subprocesses.
protocol DroneKeychainSecretBrokering: Sendable {
    func setSecret(
        _ secretData: Data,
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws

    func readSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws -> Data

    func deleteSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws
}

/// Production Keychain broker backed directly by macOS `Security.framework`
/// (`SecItemAdd`, `SecItemUpdate`, `SecItemCopyMatching`, `SecItemDelete`).
/// Never passes plaintext secrets in subprocess `argv` and never binds ACLs to
/// ephemeral release binary paths.
struct SecurityFrameworkSecretBroker: DroneKeychainSecretBrokering {
    init() {}

    func setSecret(
        _ secretData: Data,
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws {
        if accessPolicy.preferDataProtectionKeychain {
            let status = writeItem(
                secretData: secretData,
                service: service,
                account: account,
                useDataProtectionKeychain: true,
                accessGroup: accessPolicy.accessGroup
            )
            if status == errSecSuccess { return }
            if status != errSecMissingEntitlement {
                throw Self.mapStatus(status, operation: "SecItemAdd", account: account)
            }
        }

        let access = try loginKeychainAccess(policy: accessPolicy, service: service)
        let fallbackStatus = writeItem(
            secretData: secretData,
            service: service,
            account: account,
            useDataProtectionKeychain: false,
            accessGroup: nil,
            access: access
        )
        guard fallbackStatus == errSecSuccess else {
            throw Self.mapStatus(fallbackStatus, operation: "SecItemAdd", account: account)
        }
    }

    func readSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws -> Data {
        if accessPolicy.preferDataProtectionKeychain {
            let result = copyItem(
                service: service,
                account: account,
                useDataProtectionKeychain: true,
                accessGroup: accessPolicy.accessGroup
            )
            switch result.status {
            case errSecSuccess:
                guard let data = result.data else {
                    throw DroneKeychainSecretError.keychainOperationFailed(
                        operation: "SecItemCopyMatching",
                        status: errSecDecode,
                        detail: "unexpected keychain item payload"
                    )
                }
                return data
            case errSecMissingEntitlement, errSecItemNotFound:
                break
            default:
                throw Self.mapStatus(result.status, operation: "SecItemCopyMatching", account: account)
            }
        }

        let fallback = copyItem(
            service: service,
            account: account,
            useDataProtectionKeychain: false,
            accessGroup: nil
        )
        guard fallback.status == errSecSuccess else {
            throw Self.mapStatus(fallback.status, operation: "SecItemCopyMatching", account: account)
        }
        guard let data = fallback.data else {
            throw DroneKeychainSecretError.keychainOperationFailed(
                operation: "SecItemCopyMatching",
                status: errSecDecode,
                detail: "unexpected keychain item payload"
            )
        }
        return data
    }

    func deleteSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws {
        if accessPolicy.preferDataProtectionKeychain {
            let status = SecItemDelete(baseQuery(
                service: service,
                account: account,
                useDataProtectionKeychain: true,
                accessGroup: accessPolicy.accessGroup
            ) as CFDictionary)
            if status == errSecInteractionNotAllowed {
                throw DroneKeychainSecretError.keychainLocked
            }
            if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                throw Self.mapStatus(status, operation: "SecItemDelete", account: account)
            }
        }

        let fallbackStatus = SecItemDelete(baseQuery(
            service: service,
            account: account,
            useDataProtectionKeychain: false,
            accessGroup: nil
        ) as CFDictionary)
        if fallbackStatus == errSecInteractionNotAllowed {
            throw DroneKeychainSecretError.keychainLocked
        }
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
            throw Self.mapStatus(fallbackStatus, operation: "SecItemDelete", account: account)
        }
    }

    /// A Developer ID command-line installation can lack a provisioning profile
    /// for the data-protection group. Its login Keychain ACL must trust both
    /// signed tools so the daemon can read an item the CLI created.
    private func loginKeychainAccess(policy: DroneKeychainAccessPolicy, service: String) throws -> SecAccess? {
        try policy.validate()
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(policy.designatedRequirementString as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw DroneKeychainSecretError.invalidAccessPolicy }
        var caller: SecCode?
        guard SecCodeCopySelf([], &caller) == errSecSuccess, let caller else {
            throw DroneKeychainSecretError.invalidAccessPolicy
        }
        // Development and unsigned builds retain the system's creator-only ACL.
        guard SecCodeCheckValidity(caller, [], requirement) == errSecSuccess else { return nil }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw DroneKeychainSecretError.invalidAccessPolicy
        }
        let directory = executable.deletingLastPathComponent()
        var trusted: [SecTrustedApplication] = []
        for name in ["drone", "droned"] {
            let url = directory.appendingPathComponent(name)
            var code: SecStaticCode?
            var application: SecTrustedApplication?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
                  let code, SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess,
                  SecTrustedApplicationCreateFromPath(url.path, &application) == errSecSuccess,
                  let application else { throw DroneKeychainSecretError.invalidAccessPolicy }
            trusted.append(application)
        }
        var access: SecAccess?
        guard SecAccessCreate(service as CFString, trusted as CFArray, &access) == errSecSuccess,
              let access else { throw DroneKeychainSecretError.invalidAccessPolicy }
        return access
    }

    private func writeItem(
        secretData: Data,
        service: String,
        account: String,
        useDataProtectionKeychain: Bool,
        accessGroup: String?,
        access: SecAccess? = nil
    ) -> OSStatus {
        let query = baseQuery(
            service: service,
            account: account,
            useDataProtectionKeychain: useDataProtectionKeychain,
            accessGroup: accessGroup
        )
        var updates: [String: Any] = [kSecValueData as String: secretData]
        if useDataProtectionKeychain {
            updates[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        } else if let access {
            updates[kSecAttrAccess as String] = access
        }
        let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        guard updateStatus == errSecItemNotFound else { return updateStatus }

        var attributes = query
        attributes.merge(updates) { _, updated in updated }
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    private func copyItem(
        service: String,
        account: String,
        useDataProtectionKeychain: Bool,
        accessGroup: String?
    ) -> (status: OSStatus, data: Data?) {
        var query = baseQuery(
            service: service,
            account: account,
            useDataProtectionKeychain: useDataProtectionKeychain,
            accessGroup: accessGroup
        )
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (status, nil) }
        return (status, item as? Data)
    }

    private func baseQuery(
        service: String,
        account: String,
        useDataProtectionKeychain: Bool,
        accessGroup: String?
    ) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrSynchronizable as String] = false
            if let accessGroup {
                query[kSecAttrAccessGroup as String] = accessGroup
            }
        }
        return query
    }

    static func mapStatus(_ status: OSStatus, operation: String, account: String) -> DroneKeychainSecretError {
        switch status {
        case errSecInteractionNotAllowed:
            .keychainLocked
        case errSecItemNotFound:
            .secretNotFound(name: account)
        default:
            .keychainOperationFailed(
                operation: operation,
                status: status,
                detail: safeErrorDetail(for: status)
            )
        }
    }

    static func safeErrorDetail(for status: OSStatus) -> String? {
        switch status {
        case errSecDuplicateItem:
            "duplicate keychain item"
        case errSecAuthFailed:
            "authentication failed or access denied"
        case errSecUserCanceled:
            "user canceled authorization"
        case errSecMissingEntitlement:
            "missing keychain access group entitlement"
        case errSecDecode:
            "invalid keychain item payload"
        default:
            nil
        }
    }
}

/// Metadata returned after adding or verifying a Keychain-backed secret.
/// Never carries or serializes plaintext secret values.
struct DroneSecretVerificationResult: Codable, Equatable, Hashable, Sendable {
    let name: String
    let verified: Bool
    let keychainService: String
    let accessPolicy: String

    private enum CodingKeys: String, CodingKey {
        case name
        case verified
        case keychainService = "keychain_service"
        case accessPolicy = "access_policy"
    }

    init(
        name: String,
        verified: Bool,
        keychainService: String,
        accessPolicy: String = DroneKeychainAccessPolicy().policyLabel
    ) {
        self.name = name
        self.verified = verified
        self.keychainService = keychainService
        self.accessPolicy = accessPolicy
    }
}

/// In-memory resolved secret environment bindings and plaintext values for the output scrubber.
/// Intentionally non-Codable and fully redacted across string formatting and reflection.
struct DroneResolvedSecrets:
    Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let empty = DroneResolvedSecrets(environment: [:], secretValues: [])

    let environment: [String: String]
    let secretValues: [String]

    init(environment: [String: String], secretValues: [String]) {
        self.environment = environment
        self.secretValues = secretValues
    }

    var isEmpty: Bool { environment.isEmpty }
    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: EmptyCollection()) }

    func merged(into baseEnvironment: [String: String]) -> [String: String] {
        guard !environment.isEmpty else { return baseEnvironment }
        var combined = baseEnvironment
        for (name, value) in environment { combined[name] = value }
        return combined
    }
}

enum DroneKeychainSecretValidation {
    static var allowedStandardEnvironmentNames: Set<String> {
        DroneEnvironmentPolicy.allowedStandardEnvironmentNames
    }

    static var forbiddenSecretEnvironmentNames: Set<String> {
        DroneEnvironmentPolicy.forbiddenSecretEnvironmentNames
    }

    static func isValidSecretName(_ name: String) -> Bool {
        DroneEnvironmentPolicy.isValidSecretReferenceName(
            name,
            maxBytes: DroneKeychainSecretLimits.maxSecretNameBytes
        )
    }

    static func isValidServiceName(_ service: String) -> Bool {
        DroneEnvironmentPolicy.isValidSecretReferenceName(
            service,
            maxBytes: DroneKeychainSecretLimits.maxServiceNameBytes
        )
    }

    static func isValidSecretValue(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty,
              bytes.count <= DroneKeychainSecretLimits.maxSecretValueBytes,
              !bytes.contains(0),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return true
    }

    static func isValidEnvironmentVariableName(_ name: String) -> Bool {
        DroneEnvironmentPolicy.isValidSecretEnvironmentVariableName(
            name,
            maxBytes: DroneKeychainSecretLimits.maxEnvironmentNameBytes
        )
    }

    static func validateSecretName(_ name: String) throws {
        guard isValidSecretName(name) else {
            throw DroneKeychainSecretError.invalidSecretName
        }
    }

    static func validateServiceName(_ service: String) throws {
        guard isValidServiceName(service) else {
            throw DroneKeychainSecretError.invalidServiceName
        }
    }

    static func validateSecretValue(_ value: String) throws {
        guard isValidSecretValue(value) else {
            throw DroneKeychainSecretError.invalidSecretValue
        }
    }

    static func validateEnvironmentVariableName(_ name: String) throws {
        guard isValidEnvironmentVariableName(name) else {
            throw DroneKeychainSecretError.invalidEnvironmentVariableName
        }
    }
}

/// Keychain-backed secret store for Drone agent harness credentials.
/// Stores plaintext values exclusively via native macOS `Security.framework` APIs
/// with Team-ID-stable access control on a dedicated serial queue (off Swift 6's
/// cooperative thread pool), tracks only reference metadata in `secret-refs.json`
/// (`0o600`, `flock` + `fsync`), and resolves secrets strictly in memory.
final class DroneKeychainSecretStore: Sendable {
    static let defaultService = DroneKeychainSecretLimits.defaultService
    static let brokerQueueLabel = "app.blau.drone.keychain-broker"

    let service: String
    let indexFileURL: URL
    let accessPolicy: DroneKeychainAccessPolicy

    private let broker: any DroneKeychainSecretBrokering
    private let brokerQueue = DispatchQueue(
        label: DroneKeychainSecretStore.brokerQueueLabel,
        qos: .userInitiated
    )
    private let indexLock = NSLock()

    init(
        indexFileURL: URL,
        service: String = DroneKeychainSecretStore.defaultService,
        accessPolicy: DroneKeychainAccessPolicy = DroneKeychainAccessPolicy(),
        broker: any DroneKeychainSecretBrokering = SecurityFrameworkSecretBroker()
    ) {
        self.indexFileURL = indexFileURL
        self.service = service
        self.accessPolicy = accessPolicy
        self.broker = broker
    }

    convenience init(
        paths: DronePaths,
        service: String = DroneKeychainSecretStore.defaultService,
        accessPolicy: DroneKeychainAccessPolicy = DroneKeychainAccessPolicy(),
        broker: any DroneKeychainSecretBrokering = SecurityFrameworkSecretBroker()
    ) {
        self.init(
            indexFileURL: paths.secretReferencesIndex,
            service: service,
            accessPolicy: accessPolicy,
            broker: broker
        )
    }

    // MARK: - Async API (Off Swift 6 Cooperative Pool)

    @discardableResult
    func addSecretAsync(
        name: String,
        value: String,
        verifyRoundTrip: Bool = true
    ) async throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        try DroneKeychainSecretValidation.validateSecretValue(value)

        try await runOnBrokerQueue { [broker, service, accessPolicy] in
            try Self.storeAndOptionallyVerify(
                broker: broker,
                service: service,
                name: name,
                value: value,
                accessPolicy: accessPolicy,
                verifyRoundTrip: verifyRoundTrip
            )
        }

        let now = Date()
        try upsertReference(name: name, verifiedAt: verifyRoundTrip ? now : nil, now: now)
        return DroneSecretVerificationResult(
            name: name,
            verified: verifyRoundTrip,
            keychainService: service,
            accessPolicy: accessPolicy.policyLabel
        )
    }

    func readSecretAsync(name: String) async throws -> String {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        return try await runOnBrokerQueue { [broker, service, accessPolicy] in
            try Self.readValidatedSecret(
                broker: broker,
                service: service,
                name: name,
                accessPolicy: accessPolicy
            )
        }
    }

    func deleteSecretAsync(name: String) async throws {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        try await runOnBrokerQueue { [broker, service, accessPolicy] in
            try broker.deleteSecret(service: service, account: name, accessPolicy: accessPolicy)
        }
        try removeReference(name: name)
    }

    @discardableResult
    func revokeAllSecretsAsync() async throws -> [String] {
        try validateStoreConfiguration()
        let trackedNames = try listSecretReferences()
        guard !trackedNames.isEmpty else { return [] }

        var deletedNames: [String] = []
        var firstError: (any Error)?
        for name in trackedNames {
            do {
                try await deleteSecretAsync(name: name)
                deletedNames.append(name)
            } catch DroneKeychainSecretError.keychainLocked {
                throw DroneKeychainSecretError.keychainLocked
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return deletedNames
    }

    func verifySecretAsync(name: String) async throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        _ = try await readSecretAsync(name: name)
        try markVerifiedIfTracked(name: name, verifiedAt: Date())
        return DroneSecretVerificationResult(
            name: name,
            verified: true,
            keychainService: service,
            accessPolicy: accessPolicy.policyLabel
        )
    }

    func verifyAllSecretsAsync() async throws -> [DroneSecretVerificationResult] {
        try validateStoreConfiguration()
        let names = try listSecretReferences()
        var results: [DroneSecretVerificationResult] = []
        results.reserveCapacity(names.count)
        for name in names {
            do {
                results.append(try await verifySecretAsync(name: name))
            } catch DroneKeychainSecretError.secretNotFound {
                try markVerifiedIfTracked(name: name, verifiedAt: nil)
                results.append(DroneSecretVerificationResult(
                    name: name,
                    verified: false,
                    keychainService: service,
                    accessPolicy: accessPolicy.policyLabel
                ))
            }
        }
        return results
    }

    func resolveEnvironmentAsync(references: [String: String]) async throws -> DroneResolvedSecrets {
        guard !references.isEmpty else { return .empty }
        try validateStoreConfiguration()
        let sortedEnvNames = try validateReferenceMap(references)
        var readCache: [String: String] = [:]
        var resolvedEnvironment: [String: String] = [:]
        resolvedEnvironment.reserveCapacity(sortedEnvNames.count)
        var secretValues: [String] = []
        var seenValues: Set<String> = []

        for envName in sortedEnvNames {
            guard let secretRef = references[envName] else { continue }
            let value: String
            if let cached = readCache[secretRef] {
                value = cached
            } else {
                let loaded = try await readSecretAsync(name: secretRef)
                readCache[secretRef] = loaded
                value = loaded
            }
            resolvedEnvironment[envName] = value
            if seenValues.insert(value).inserted { secretValues.append(value) }
        }
        return DroneResolvedSecrets(environment: resolvedEnvironment, secretValues: secretValues)
    }

    // MARK: - Synchronous API (CLI & Utility Threads)

    @discardableResult
    func addSecret(
        name: String,
        value: String,
        verifyRoundTrip: Bool = true
    ) throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        try DroneKeychainSecretValidation.validateSecretValue(value)

        try brokerQueue.sync {
            try Self.storeAndOptionallyVerify(
                broker: broker,
                service: service,
                name: name,
                value: value,
                accessPolicy: accessPolicy,
                verifyRoundTrip: verifyRoundTrip
            )
        }

        let now = Date()
        try upsertReference(name: name, verifiedAt: verifyRoundTrip ? now : nil, now: now)
        return DroneSecretVerificationResult(
            name: name,
            verified: verifyRoundTrip,
            keychainService: service,
            accessPolicy: accessPolicy.policyLabel
        )
    }

    func readSecret(name: String) throws -> String {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        return try brokerQueue.sync {
            try Self.readValidatedSecret(
                broker: broker,
                service: service,
                name: name,
                accessPolicy: accessPolicy
            )
        }
    }

    func deleteSecret(name: String) throws {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        try brokerQueue.sync {
            try broker.deleteSecret(service: service, account: name, accessPolicy: accessPolicy)
        }
        try removeReference(name: name)
    }

    @discardableResult
    func revokeAllSecrets() throws -> [String] {
        try validateStoreConfiguration()
        let trackedNames = try listSecretReferences()
        guard !trackedNames.isEmpty else { return [] }

        var deletedNames: [String] = []
        var firstError: (any Error)?
        for name in trackedNames {
            do {
                try deleteSecret(name: name)
                deletedNames.append(name)
            } catch DroneKeychainSecretError.keychainLocked {
                throw DroneKeychainSecretError.keychainLocked
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return deletedNames
    }

    func listSecretReferences() throws -> [String] {
        try listSecretReferenceMetadata().map(\.name)
    }

    func listSecretReferenceMetadata() throws -> [DroneSecretReferenceMetadata] {
        try indexLock.withLock { try loadIndexLocked() }.references
    }

    @discardableResult
    func registerSecretReference(
        name: String,
        verified: Bool = false
    ) throws -> DroneSecretReferenceMetadata {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        let now = Date()
        return try upsertReference(name: name, verifiedAt: verified ? now : nil, now: now)
    }

    func verifySecret(name: String) throws -> DroneSecretVerificationResult {
        try validateStoreConfiguration()
        try DroneKeychainSecretValidation.validateSecretName(name)
        _ = try readSecret(name: name)
        try markVerifiedIfTracked(name: name, verifiedAt: Date())
        return DroneSecretVerificationResult(
            name: name,
            verified: true,
            keychainService: service,
            accessPolicy: accessPolicy.policyLabel
        )
    }

    func verifyAllSecrets() throws -> [DroneSecretVerificationResult] {
        try validateStoreConfiguration()
        let names = try listSecretReferences()
        var results: [DroneSecretVerificationResult] = []
        results.reserveCapacity(names.count)
        for name in names {
            do {
                results.append(try verifySecret(name: name))
            } catch DroneKeychainSecretError.secretNotFound {
                try markVerifiedIfTracked(name: name, verifiedAt: nil)
                results.append(DroneSecretVerificationResult(
                    name: name,
                    verified: false,
                    keychainService: service,
                    accessPolicy: accessPolicy.policyLabel
                ))
            }
        }
        return results
    }

    func resolveEnvironment(references: [String: String]) throws -> DroneResolvedSecrets {
        guard !references.isEmpty else { return .empty }
        try validateStoreConfiguration()
        let sortedEnvNames = try validateReferenceMap(references)
        var readCache: [String: String] = [:]
        var resolvedEnvironment: [String: String] = [:]
        resolvedEnvironment.reserveCapacity(sortedEnvNames.count)
        var secretValues: [String] = []
        var seenValues: Set<String> = []

        for envName in sortedEnvNames {
            guard let secretRef = references[envName] else { continue }
            let value: String
            if let cached = readCache[secretRef] {
                value = cached
            } else {
                let loaded = try readSecret(name: secretRef)
                readCache[secretRef] = loaded
                value = loaded
            }
            resolvedEnvironment[envName] = value
            if seenValues.insert(value).inserted { secretValues.append(value) }
        }
        return DroneResolvedSecrets(environment: resolvedEnvironment, secretValues: secretValues)
    }

    // MARK: - Private Broker & Index Helpers

    private func runOnBrokerQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            brokerQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func storeAndOptionallyVerify(
        broker: any DroneKeychainSecretBrokering,
        service: String,
        name: String,
        value: String,
        accessPolicy: DroneKeychainAccessPolicy,
        verifyRoundTrip: Bool
    ) throws {
        var rawBytes = Array(value.utf8)
        defer {
            rawBytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, !raw.isEmpty {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        let payload = Data(rawBytes)
        try broker.setSecret(payload, service: service, account: name, accessPolicy: accessPolicy)
        if verifyRoundTrip {
            let readBack = try readValidatedSecret(
                broker: broker,
                service: service,
                name: name,
                accessPolicy: accessPolicy
            )
            guard constantTimeEquals(readBack, value) else {
                throw DroneKeychainSecretError.roundTripVerificationFailed(name: name)
            }
        }
    }

    private static func readValidatedSecret(
        broker: any DroneKeychainSecretBrokering,
        service: String,
        name: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws -> String {
        var rawBytes = try broker.readSecret(service: service, account: name, accessPolicy: accessPolicy)
        defer {
            rawBytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, !raw.isEmpty {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        guard let secret = String(data: rawBytes, encoding: .utf8) else {
            throw DroneKeychainSecretError.keychainOperationFailed(
                operation: "SecItemCopyMatching",
                status: errSecDecode,
                detail: "non-utf8 secret payload"
            )
        }
        try DroneKeychainSecretValidation.validateSecretValue(secret)
        return secret
    }

    private func validateStoreConfiguration() throws {
        try DroneKeychainSecretValidation.validateServiceName(service)
        try accessPolicy.validate()
    }

    private func validateReferenceMap(_ references: [String: String]) throws -> [String] {
        guard references.count <= DroneKeychainSecretLimits.maxEnvironmentReferences else {
            throw DroneKeychainSecretError.tooManyEnvironmentReferences(
                count: references.count,
                maximum: DroneKeychainSecretLimits.maxEnvironmentReferences
            )
        }
        let sortedEnvNames = references.keys.sorted()
        for envName in sortedEnvNames {
            try DroneKeychainSecretValidation.validateEnvironmentVariableName(envName)
            guard let secretRef = references[envName] else { continue }
            try DroneKeychainSecretValidation.validateSecretName(secretRef)
        }
        return sortedEnvNames
    }

    @discardableResult
    private func upsertReference(
        name: String,
        verifiedAt: Date?,
        now: Date
    ) throws -> DroneSecretReferenceMetadata {
        try indexLock.withLock {
            try withIndexFileLock(exclusive: true) {
                var index = try loadIndexLocked()
                let existingCreatedAt = index.references.first(where: { $0.name == name })?.createdAt
                if existingCreatedAt == nil,
                   index.references.count >= DroneKeychainSecretLimits.maxTrackedSecrets {
                    throw DroneKeychainSecretError.indexStorageFailed
                }
                let updated = DroneSecretReferenceMetadata(
                    name: name,
                    keychainService: service,
                    createdAt: existingCreatedAt ?? now,
                    verifiedAt: verifiedAt
                )
                index.references.removeAll(where: { $0.name == name })
                index.references.append(updated)
                index.references.sort { $0.name < $1.name }
                try saveIndexLocked(index)
                return updated
            }
        }
    }

    private func removeReference(name: String) throws {
        try indexLock.withLock {
            try withIndexFileLock(exclusive: true) {
                var index = try loadIndexLocked()
                let previousCount = index.references.count
                index.references.removeAll(where: { $0.name == name })
                if index.references.count != previousCount || FileManager.default.fileExists(atPath: indexFileURL.path) {
                    try saveIndexLocked(index)
                }
            }
        }
    }

    private func markVerifiedIfTracked(name: String, verifiedAt: Date?) throws {
        try indexLock.withLock {
            try withIndexFileLock(exclusive: true) {
                var index = try loadIndexLocked()
                guard let existingIndex = index.references.firstIndex(where: { $0.name == name }) else {
                    return
                }
                let existing = index.references[existingIndex]
                index.references[existingIndex] = DroneSecretReferenceMetadata(
                    name: existing.name,
                    keychainService: existing.keychainService,
                    createdAt: existing.createdAt,
                    verifiedAt: verifiedAt
                )
                try saveIndexLocked(index)
            }
        }
    }

    private func withIndexFileLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let parentDirectory = indexFileURL.deletingLastPathComponent()
        do {
            try DroneFileSystem.ensurePrivateDirectory(parentDirectory)
        } catch {
            throw DroneKeychainSecretError.unsafeIndexFile
        }
        let lockURL = parentDirectory.appendingPathComponent(".\(indexFileURL.lastPathComponent).lock")
        let lockFD = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw DroneKeychainSecretError.unsafeIndexFile
        }
        defer { _ = Darwin.close(lockFD) }
        var lockInfo = stat()
        guard fstat(lockFD, &lockInfo) == 0,
              (lockInfo.st_mode & S_IFMT) == S_IFREG,
              lockInfo.st_uid == getuid(),
              fchmod(lockFD, 0o600) == 0
        else {
            throw DroneKeychainSecretError.unsafeIndexFile
        }
        let op = exclusive ? LOCK_EX : LOCK_SH
        while flock(lockFD, op) != 0 {
            if errno == EINTR { continue }
            throw DroneKeychainSecretError.indexStorageFailed
        }
        defer { _ = flock(lockFD, LOCK_UN) }
        return try body()
    }

    private func loadIndexLocked() throws -> DroneSecretReferenceIndex {
        let descriptor = open(indexFileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return DroneSecretReferenceIndex() }
            throw DroneKeychainSecretError.unsafeIndexFile
        }
        defer { _ = Darwin.close(descriptor) }

        while flock(descriptor, LOCK_SH) != 0 {
            if errno == EINTR { continue }
            throw DroneKeychainSecretError.indexStorageFailed
        }
        defer { _ = flock(descriptor, LOCK_UN) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0,
              info.st_size >= 0,
              info.st_size <= Int64(DroneKeychainSecretLimits.maxIndexFileBytes)
        else {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        let data = try Self.readBounded(
            descriptor: descriptor,
            maximumBytes: DroneKeychainSecretLimits.maxIndexFileBytes
        )
        guard !data.isEmpty else {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        let decoded: DroneSecretReferenceIndex
        do {
            decoded = try JSONDecoder().decode(DroneSecretReferenceIndex.self, from: data)
        } catch {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        try Self.validateIndex(decoded)
        return decoded
    }

    private func saveIndexLocked(_ index: DroneSecretReferenceIndex) throws {
        try Self.validateIndex(index)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(index)
        } catch {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        guard data.count <= DroneKeychainSecretLimits.maxIndexFileBytes else {
            throw DroneKeychainSecretError.indexStorageFailed
        }

        let parentDirectory = indexFileURL.deletingLastPathComponent()
        do {
            try DroneFileSystem.ensurePrivateDirectory(parentDirectory)
        } catch {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        var existingInfo = stat()
        if lstat(indexFileURL.path, &existingInfo) == 0 {
            guard (existingInfo.st_mode & S_IFMT) == S_IFREG,
                  existingInfo.st_uid == getuid()
            else {
                throw DroneKeychainSecretError.unsafeIndexFile
            }
        } else if errno != ENOENT {
            throw DroneKeychainSecretError.unsafeIndexFile
        }

        let temporaryURL = parentDirectory.appendingPathComponent(
            ".\(indexFileURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else {
            throw DroneKeychainSecretError.indexStorageFailed
        }

        var closed = false
        do {
            guard fchmod(descriptor, 0o600) == 0 else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
            try Self.writeAll(data, to: descriptor)
            _ = fsync(descriptor)
            guard Darwin.close(descriptor) == 0 else {
                closed = true
                throw DroneKeychainSecretError.indexStorageFailed
            }
            closed = true
            guard rename(temporaryURL.path, indexFileURL.path) == 0 else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        } catch {
            if !closed { _ = Darwin.close(descriptor) }
            _ = unlink(temporaryURL.path)
            throw error
        }
    }

    private static func validateIndex(_ index: DroneSecretReferenceIndex) throws {
        guard index.schemaVersion == DroneSecretReferenceIndex.currentSchemaVersion,
              index.references.count <= DroneKeychainSecretLimits.maxTrackedSecrets
        else {
            throw DroneKeychainSecretError.indexStorageFailed
        }
        var seenNames: Set<String> = []
        seenNames.reserveCapacity(index.references.count)
        for entry in index.references {
            guard DroneKeychainSecretValidation.isValidSecretName(entry.name),
                  DroneKeychainSecretValidation.isValidServiceName(entry.keychainService),
                  seenNames.insert(entry.name).inserted
            else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        }
    }

    private static func readBounded(descriptor: Int32, maximumBytes: Int) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if bytesRead > 0 {
                if result.count + bytesRead > maximumBytes {
                    throw DroneKeychainSecretError.unsafeIndexFile
                }
                result.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                throw DroneKeychainSecretError.indexStorageFailed
            }
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if bytesWritten < 0, errno == EINTR { continue }
                guard bytesWritten > 0 else { throw DroneKeychainSecretError.indexStorageFailed }
                written += bytesWritten
            }
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let leftBytes = Array(lhs.utf8)
        let rightBytes = Array(rhs.utf8)
        guard leftBytes.count == rightBytes.count else { return false }
        var diff: UInt8 = 0
        for index in leftBytes.indices { diff |= leftBytes[index] ^ rightBytes[index] }
        return diff == 0
    }
}
