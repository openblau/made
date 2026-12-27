import Foundation
import Security

struct PairingSecrets: Equatable {
    var token: String
    var peerPublicKey: String
}

protocol PairingSecretStoring {
    func read(account: String) throws -> Data?
    func write(_ data: Data, account: String) throws
    func delete(account: String) throws
}

struct KeychainPairingSecretStorage: PairingSecretStoring {
    fileprivate final class Cache: @unchecked Sendable {
        enum Entry {
            case present(Data)
            case absent
        }

        static let shared = Cache()

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private var normalizedPeerPin: (loaded: Bool, value: String?) = (false, nil)

        func read(account: String) -> Entry? {
            lock.withLock { entries[account] }
        }

        func store(_ entry: Entry, for account: String) {
            lock.withLock {
                entries[account] = entry
                if account == SecurePairingStore.peerAccount {
                    normalizedPeerPin = (false, nil)
                }
            }
        }

        func invalidate(account: String) {
            lock.withLock {
                entries.removeValue(forKey: account)
                if account == SecurePairingStore.peerAccount {
                    normalizedPeerPin = (false, nil)
                }
            }
        }

        func invalidateAll() {
            lock.withLock {
                entries.removeAll()
                normalizedPeerPin = (false, nil)
            }
        }

        func readNormalizedPeerPin() -> (loaded: Bool, value: String?) {
            lock.withLock { normalizedPeerPin }
        }

        func storeNormalizedPeerPin(_ value: String?) {
            lock.withLock { normalizedPeerPin = (true, value) }
        }
    }

    private let service = "app.blau.securechannel"

    static func invalidateCache(account: String? = nil) {
        if let account {
            Cache.shared.invalidate(account: account)
        } else {
            Cache.shared.invalidateAll()
        }
    }

    func read(account: String) throws -> Data? {
        if let cached = Cache.shared.read(account: account) {
            switch cached {
            case .present(let data): return data
            case .absent: return nil
            }
        }

        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            if let data = item as? Data {
                Cache.shared.store(.present(data), for: account)
                return data
            }
            Cache.shared.store(.absent, for: account)
            return nil
        case errSecItemNotFound:
            Cache.shared.store(.absent, for: account)
            return nil
        default:
            throw SecurePairingStore.StoreError.keychain(status)
        }
    }

    func write(_ data: Data, account: String) throws {
        let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility,
        ]
        let updateStatus = SecItemUpdate(
            baseQuery(account: account) as CFDictionary,
            updates as CFDictionary
        )
        if updateStatus == errSecSuccess {
            Cache.shared.store(.present(data), for: account)
            return
        }
        guard updateStatus == errSecItemNotFound else {
            Cache.shared.invalidate(account: account)
            throw SecurePairingStore.StoreError.keychain(updateStatus)
        }

        var attributes = baseQuery(account: account)
        attributes.merge(updates) { _, new in new }
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            Cache.shared.invalidate(account: account)
            throw SecurePairingStore.StoreError.keychain(addStatus)
        }
        Cache.shared.store(.present(data), for: account)
    }

    func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Cache.shared.invalidate(account: account)
            throw SecurePairingStore.StoreError.keychain(status)
        }
        Cache.shared.store(.absent, for: account)
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// Stores pairing material in the Keychain and removes the legacy plaintext
/// UserDefaults values after a successful migration.
struct SecurePairingStore {
    static let tokenAccount = "app.blau.securechannel.pairing-token"
    static let peerAccount = "app.blau.securechannel.peer"
    static let legacyTokenKey = "p2p.token"
    static let legacyPeerKey = "p2p.peerPublicKey"

    enum StoreError: Error {
        case invalidEncoding
        /// Non-empty peer-key text that is not a valid base64 X25519 key.
        case invalidPeerPublicKey
        case keychain(OSStatus)
        case randomGeneration(OSStatus)
    }

    private let storage: any PairingSecretStoring
    private let defaults: UserDefaults

    init(
        storage: any PairingSecretStoring = KeychainPairingSecretStorage(),
        defaults: UserDefaults = .standard
    ) {
        self.storage = storage
        self.defaults = defaults
    }

    func loadMigratingLegacy() throws -> PairingSecrets {
        var token = try string(account: Self.tokenAccount) ?? ""
        var peer = try string(account: Self.peerAccount) ?? ""

        if let legacyToken = defaults.string(forKey: Self.legacyTokenKey) {
            if token.isEmpty {
                token = legacyToken.trimmingCharacters(in: .whitespacesAndNewlines)
                try setToken(token)
            }
            defaults.removeObject(forKey: Self.legacyTokenKey)
        }
        if let legacyPeer = defaults.string(forKey: Self.legacyPeerKey) {
            if peer.isEmpty {
                peer = legacyPeer.trimmingCharacters(in: .whitespacesAndNewlines)
                // Migration copies the legacy value verbatim (unchanged
                // policy). Readers still normalize it through
                // `DeviceIdentity.pairedPeerPublicKey`, so a malformed legacy
                // value loads as unpaired rather than as a pin.
                try set(peer, account: Self.peerAccount)
            }
            defaults.removeObject(forKey: Self.legacyPeerKey)
        }

        return PairingSecrets(token: token, peerPublicKey: peer)
    }

    /// The pinned peer key, or `nil` when unpaired. Unlike `PairingSecrets`,
    /// which keeps the raw text for the secure-messaging form, an empty,
    /// whitespace-only, or malformed stored value is never reported as a pin.
    func loadPairedPeerPublicKey() throws -> String? {
        let usesProcessCache = storage is KeychainPairingSecretStorage && defaults === UserDefaults.standard
        if usesProcessCache {
            let cached = KeychainPairingSecretStorage.Cache.shared.readNormalizedPeerPin()
            if cached.loaded { return cached.value }
        }
        let rawPeer = try loadPeerPublicKeyMigratingLegacy()
        let normalized = DeviceIdentity.pairedPeerPublicKey(rawPeer)
        if usesProcessCache {
            KeychainPairingSecretStorage.Cache.shared.storeNormalizedPeerPin(normalized)
        }
        return normalized
    }

    private func loadPeerPublicKeyMigratingLegacy() throws -> String {
        var peer = try string(account: Self.peerAccount) ?? ""
        if let legacyPeer = defaults.string(forKey: Self.legacyPeerKey) {
            if peer.isEmpty {
                peer = legacyPeer.trimmingCharacters(in: .whitespacesAndNewlines)
                try set(peer, account: Self.peerAccount)
            }
            defaults.removeObject(forKey: Self.legacyPeerKey)
        }
        return peer
    }

    func setToken(_ value: String) throws {
        try set(value, account: Self.tokenAccount)
    }

    /// What saving the secure-messaging form's peer-key text does to the pin.
    /// The pin is shared with PeerSync/Multipeer, so free text must never
    /// overwrite it.
    enum PeerKeyUpdate: Equatable {
        /// A well-formed X25519 key (trimmed) replaces the pin.
        case save(String)
        /// An empty or whitespace-only field removes the pin (unpair).
        case clear
        /// Malformed text: nothing is written and the existing pin is kept.
        case rejectInvalid
    }

    /// Pure decision for persisting user-entered peer-key text. Accepts either
    /// strict canonical base64 of a 32-byte X25519 key (v1) or a canonical
    /// versioned algorithm-tagged key record (`v2:<alg>:<base64>`). Rejects
    /// non-canonical padding or malformed text so pins always match unambiguously.
    static func peerKeyUpdate(for input: String) -> PeerKeyUpdate {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .clear }
        guard let record = DeviceIdentity.parseVersionedPeerPublicKey(
            trimmed,
            requireCanonicalBase64: true
        ),
        record.canonicalString == trimmed
        else { return .rejectInvalid }
        return .save(record.canonicalString)
    }

    /// Applies ``peerKeyUpdate(for:)``: writes only a valid key, deletes on an
    /// empty field, and leaves storage untouched for malformed text.
    @discardableResult
    func applyPeerKeyInput(_ input: String) throws -> PeerKeyUpdate {
        let update = Self.peerKeyUpdate(for: input)
        switch update {
        case .save(let key):
            try set(key, account: Self.peerAccount)
        case .clear:
            try storage.delete(account: Self.peerAccount)
        case .rejectInvalid:
            break
        }
        return update
    }

    /// Pins `value` (trimmed), or unpairs when it is empty. Throws
    /// ``StoreError/invalidPeerPublicKey`` without touching the existing pin
    /// when `value` is not a valid X25519 key.
    func setPeerPublicKey(_ value: String) throws {
        guard try applyPeerKeyInput(value) != .rejectInvalid else {
            throw StoreError.invalidPeerPublicKey
        }
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard (32...128).contains(utf8.count) else { return false }
        var seenLow: UInt64 = 0
        var seenHigh: UInt64 = 0
        for byte in utf8 {
            guard (48...57).contains(byte)
                || (65...90).contains(byte)
                || (97...122).contains(byte)
                || byte == 45
                || byte == 95
            else { return false }
            if byte < 64 {
                seenLow |= UInt64(1) &<< byte
            } else {
                seenHigh |= UInt64(1) &<< (byte - 64)
            }
        }
        return seenLow.nonzeroBitCount + seenHigh.nonzeroBitCount >= 8
    }

    static func generateToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw StoreError.randomGeneration(status) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func string(account: String) throws -> String? {
        guard let data = try storage.read(account: account) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw StoreError.invalidEncoding
        }
        return value
    }

    private func set(_ rawValue: String, account: String) throws {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            try storage.delete(account: account)
            return
        }
        guard let data = value.data(using: .utf8) else { throw StoreError.invalidEncoding }
        try storage.write(data, account: account)
    }
}
