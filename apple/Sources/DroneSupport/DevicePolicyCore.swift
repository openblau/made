import CoreFoundation
import CryptoKit
import Darwin
import Foundation

enum DevicePolicyProduct: String, Sendable {
    case drone, pilot
    var domain: String { "app.blau." + rawValue }
    var preference: String { self == .drone ? "DroneDevicePolicy" : "PilotDevicePolicy" }
}

struct DevicePolicyStoreReport: Codable, Equatable, Sendable {
    enum Health: String, Codable, Sendable { case absent, valid, untrusted }
    let source: String
    let scope: String
    let health: Health
    var warnings: [String] = []
}

struct DevicePolicy: Codable, Sendable {
    struct Switch: Codable, Sendable {
        var allowed = true
        var lockedBy: [String] = []
    }

    static let allowKeys = [
        "allow_remote_access", "allow_lan_listener", "allow_bonjour", "allow_pairing",
        "allow_auto_enroll", "allow_pipes", "allow_agent_capability", "allow_secrets_injection",
        "allow_remote_clipboard", "allow_auto_update"
    ]
    static let listKeys = ["allowed_permissions", "allowed_harnesses", "allowed_workspace_roots", "allowed_controller_keys"]
    private(set) var features = Dictionary(uniqueKeysWithValues: allowKeys.map { ($0, Switch()) })
    private(set) var allowlists: [String: Set<String>] = [:]
    private(set) var managedBy: [String] = []
    private(set) var requirements: Set<String> = []
    private(set) var maxToolLeaseSeconds: Int?
    private(set) var stores: [DevicePolicyStoreReport] = []
    var isUntrusted: Bool { stores.contains { $0.health == .untrusted } }

    func allows(_ key: String) -> Bool { features[key]?.allowed == true }
    func allows(_ value: String, in list: String) -> Bool {
        guard !isUntrusted else { return false }
        guard let permitted = allowlists[list] else { return true }
        guard let canonical = Self.canonical(value, list: list) else { return false }
        return permitted.contains(canonical)
    }

    private static func canonical(_ value: String, list: String) -> String? {
        switch list {
        case "allowed_controller_keys":
            if value.utf8.count == 64 && value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) {
                return value.lowercased()
            }
            guard let bytes = Data(base64Encoded: value), bytes.count == 32, bytes.base64EncodedString() == value else { return nil }
            return bytes.map { String(format: "%02x", $0) }.joined()
        case "allowed_workspace_roots":
            guard value.hasPrefix("/"), !value.utf8.contains(0) else { return nil }
            return URL(fileURLWithPath: value).standardizedFileURL.path
        default:
            return value.lowercased()
        }
    }

    var digest: String {
        let object: [String: Any] = [
            "denied": features.filter { !$0.value.allowed }.keys.sorted(),
            "required": requirements.sorted(), "allowlists": allowlists.mapValues { $0.sorted() },
            "lease_seconds": maxToolLeaseSeconds as Any? ?? NSNull(), "managed_by": managedBy.sorted()
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "" }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ product: DevicePolicyProduct, version: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) -> Self {
        let file = URL(fileURLWithPath: "/Library/Application Support")
            .appendingPathComponent(product.domain).appendingPathComponent("device-policy.jsonc")
        var result = Self()
        result.ingest(source: file.path, scope: "whole Mac", version: version) { try readFile(file) }
        let key = product.preference as CFString, domain = product.domain as CFString
        let forced = CFPreferencesAppValueIsForced(key, domain)
        let effective = forced ? CFPreferencesCopyAppValue(key, domain) : nil
        let machine = CFPreferencesCopyValue(key, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
        let scope = effective != nil && machine != nil && CFEqual(effective, machine) ? "whole Mac" : "this user only"
        result.ingest(source: product.domain + ":" + product.preference, scope: scope, version: version) {
            guard forced else { return nil }
            guard let string = effective as? String else { throw Invalid.policy }
            return Data(string.utf8)
        }
        return result
    }

    mutating func ingest(source: String, scope: String, version: String?, read: () throws -> Data?) {
        do {
            guard let data = try read() else {
                stores.append(DevicePolicyStoreReport(source: source, scope: scope, health: .absent))
                return
            }
            guard data.count <= 65_536 else { throw Invalid.policy }
            var parser = PolicyJSONC(data)
            let object = try parser.object()
            guard integer(object["version"]) == 1 else { throw Invalid.policy }
            var staged = self
            var warnings: [String] = []
            for (key, value) in object.sorted(by: { $0.key < $1.key }) {
                switch key {
                case "version": break
                case "managed_by":
                    guard let name = value as? String, !name.isEmpty, name.utf8.count <= 256 else { throw Invalid.policy }
                    if !staged.managedBy.contains(name) { staged.managedBy.append(name) }
                case "max_tool_lease_seconds":
                    guard let cap = integer(value), cap >= 0 else { throw Invalid.policy }
                    staged.maxToolLeaseSeconds = min(staged.maxToolLeaseSeconds ?? Int.max, cap)
                case "minimum_version":
                    guard let minimum = value as? String, let floor = Self.versionParts(minimum) else { throw Invalid.policy }
                    if version.flatMap(Self.versionParts).map({ $0.lexicographicallyPrecedes(floor) }) ?? true {
                        staged.lockDown(source: source + " minimum_version")
                    }
                case "require_post_quantum", "require_tailnet_only":
                    guard let bit = boolean(value) else { throw Invalid.policy }
                    if bit { staged.requirements.insert(key) }
                case _ where Self.allowKeys.contains(key):
                    guard let bit = boolean(value) else { throw Invalid.policy }
                    if !bit { staged.deny(key, source: source) }
                case _ where Self.listKeys.contains(key):
                    guard let strings = value as? [String], strings.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4_096 }) else { throw Invalid.policy }
                    let values = strings.compactMap { Self.canonical($0, list: key) }
                    guard values.count == strings.count else { throw Invalid.policy }
                    let set = Set(values)
                    staged.allowlists[key] = staged.allowlists[key]?.intersection(set) ?? set
                default: warnings.append("Unknown key " + key)
                }
            }
            staged.stores.append(DevicePolicyStoreReport(source: source, scope: scope, health: .valid, warnings: warnings))
            self = staged
        } catch {
            lockDown(source: source)
            stores.append(DevicePolicyStoreReport(source: source, scope: scope, health: .untrusted))
        }
    }

    private mutating func deny(_ key: String, source: String) {
        features[key]?.allowed = false
        features[key]?.lockedBy.append(source)
    }

    private mutating func lockDown(source: String) {
        for key in Self.allowKeys { deny(key, source: source) }
        for key in Self.listKeys { allowlists[key] = [] }
        maxToolLeaseSeconds = 0
    }

    private func boolean(_ object: Any?) -> Bool? {
        guard let value = object as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    private func integer(_ object: Any?) -> Int? {
        guard let value = object as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return Int(value.stringValue)
    }
    private static func versionParts(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let values = parts.compactMap { Int($0) }
        return values.count == 3 ? values : nil
    }

    private static func readFile(_ file: URL) throws -> Data? {
        let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0 && errno == ENOENT { return nil }
        guard directory >= 0 else { throw Invalid.policy }
        defer { Darwin.close(directory) }
        var parent = stat()
        guard Darwin.fstat(directory, &parent) == 0, parent.st_uid == 0, parent.st_mode & 0o022 == 0 else { throw Invalid.policy }
        let fd = Darwin.openat(directory, file.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Invalid.policy }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0, info.st_mode & 0o022 == 0, info.st_size <= 65_536 else { throw Invalid.policy }
        var data = Data(count: 65_537)
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { raw in Darwin.read(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Invalid.policy }
            if count == 0 { return data.prefix(offset) }
            offset += count
        }
        throw Invalid.policy
    }

    fileprivate enum Invalid: Error { case policy }
}

/// JSON string and number syntax use Foundation's parser. Container parsing retains duplicate-key evidence.
private struct PolicyJSONC {
    let bytes: [UInt8]
    var i = 0
    init(_ data: Data) { bytes = Array(data) }

    mutating func object() throws -> [String: Any] {
        guard let result = try value(depth: 0) as? [String: Any] else { throw DevicePolicy.Invalid.policy }
        try skip()
        guard i == bytes.count else { throw DevicePolicy.Invalid.policy }
        return result
    }

    mutating func value(depth: Int) throws -> Any {
        try skip()
        guard depth <= 32, i < bytes.count else { throw DevicePolicy.Invalid.policy }
        if bytes[i] == 123 {
            i += 1
            var map: [String: Any] = [:]
            while try !eat(125) {
                try skip()
                guard i < bytes.count, bytes[i] == 34, let key = try atom() as? String,
                      map[key] == nil, try eat(58) else { throw DevicePolicy.Invalid.policy }
                map[key] = try value(depth: depth + 1)
                if try eat(125) { break }
                guard try eat(44) else { throw DevicePolicy.Invalid.policy }
            }
            return map
        }
        if bytes[i] == 91 {
            i += 1
            var array: [Any] = []
            while try !eat(93) {
                array.append(try value(depth: depth + 1))
                if try eat(93) { break }
                guard try eat(44) else { throw DevicePolicy.Invalid.policy }
            }
            return array
        }
        return try atom()
    }

    mutating func atom() throws -> Any {
        let start = i
        if bytes[i] == 34 {
            i += 1
            while i < bytes.count {
                let byte = bytes[i]
                i += 1
                if byte == 34 { break }
                if byte == 92, i < bytes.count { i += 1 }
            }
        } else {
            while i < bytes.count && ![9, 10, 13, 32, 44, 47, 93, 125].contains(bytes[i]) { i += 1 }
        }
        guard i > start else { throw DevicePolicy.Invalid.policy }
        return try JSONSerialization.jsonObject(with: Data(bytes[start..<i]), options: [.fragmentsAllowed])
    }

    mutating func eat(_ token: UInt8) throws -> Bool {
        try skip()
        guard i < bytes.count, bytes[i] == token else { return false }
        i += 1
        return true
    }

    mutating func skip() throws {
        while i < bytes.count {
            if [9, 10, 13, 32].contains(bytes[i]) { i += 1; continue }
            guard i + 1 < bytes.count, bytes[i] == 47 else { return }
            if bytes[i + 1] == 47 {
                i += 2
                while i < bytes.count && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
            } else if bytes[i + 1] == 42 {
                i += 2
                while i + 1 < bytes.count && !(bytes[i] == 42 && bytes[i + 1] == 47) { i += 1 }
                guard i + 1 < bytes.count else { throw DevicePolicy.Invalid.policy }
                i += 2
            } else { return }
        }
    }
}

/// UI validation reads only a snapshot. Privileged actions use a fresh store read.
final class PilotDevicePolicySnapshot: @unchecked Sendable {
    static let shared = PilotDevicePolicySnapshot()
    static let changed = Notification.Name("PilotDevicePolicySnapshot.changed")
    private let lock = NSLock()
    private var policy: DevicePolicy?
    private let queue = DispatchQueue(label: "app.blau.pilot.device-policy", qos: .utility)
    private let timer: DispatchSourceTimer

    private init() {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(60))
        timer.setEventHandler { [weak self] in _ = self?.read() }
        timer.resume()
    }

    func allows(_ feature: String) -> Bool { lock.withLock { policy?.allows(feature) ?? false } }

    func current() async -> DevicePolicy {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: read()) }
        }
    }

    private func read() -> DevicePolicy {
        let fresh = DevicePolicy.load(.pilot)
        lock.withLock { policy = fresh }
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return fresh
    }
}
