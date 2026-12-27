import Darwin
import Foundation
#if os(macOS)
import Security
#endif

public enum DashboardSnapshotStoreError: Error, Equatable {
    case appGroupUnavailable(String)
    case snapshotTooLarge
}

public struct DashboardSnapshotStore: Sendable {
    public static let maxSnapshotBytes = 512 * 1_024

    /// Resolved macOS App Group shared between `Pilot` and `PilotWidgets`.
    /// Uses the signed `com.apple.security.application-groups` entitlement so
    /// team-prefixed Developer ID builds (`<TeamID>.app.blau.pilot`) and ad-hoc
    /// CI builds stay aligned without requiring a provisioning profile.
    public static let pilotAppGroup: String = {
        #if os(macOS)
        if let task = SecTaskCreateFromSelf(nil),
           let value = SecTaskCopyValueForEntitlement(
               task,
               "com.apple.security.application-groups" as CFString,
               nil
           ) as? [String],
           let group = value.first(where: { !$0.isEmpty }) {
            return group
        }
        #endif
        return "K78G42H4U2.app.blau.pilot"
    }()

    public let appGroup: String?
    private let directory: URL?
    private let directoryPath: String?
    private let actionsPath: String?
    private let usagePath: String?
    private let runnersPath: String?
    private let dronesPath: String?

    public init(appGroup: String) {
        self.appGroup = appGroup
        let resolved = DashboardSnapshotCache.shared.containerURL(for: appGroup)
        directory = resolved
        directoryPath = resolved.map { Self.nativePath($0.path) }
        actionsPath = resolved.map { Self.nativePath($0.appendingPathComponent(DashboardFamily.actions.fileName).path) }
        usagePath = resolved.map { Self.nativePath($0.appendingPathComponent(DashboardFamily.usage.fileName).path) }
        runnersPath = resolved.map { Self.nativePath($0.appendingPathComponent(DashboardFamily.runners.fileName).path) }
        dronesPath = resolved.map { Self.nativePath($0.appendingPathComponent(DashboardFamily.drones.fileName).path) }
    }

    public init(directory: URL) {
        appGroup = nil
        self.directory = directory
        directoryPath = Self.nativePath(directory.path)
        actionsPath = Self.nativePath(directory.appendingPathComponent(DashboardFamily.actions.fileName).path)
        usagePath = Self.nativePath(directory.appendingPathComponent(DashboardFamily.usage.fileName).path)
        runnersPath = Self.nativePath(directory.appendingPathComponent(DashboardFamily.runners.fileName).path)
        dronesPath = Self.nativePath(directory.appendingPathComponent(DashboardFamily.drones.fileName).path)
    }

    private static func nativePath(_ path: String) -> String {
        var copy = path
        copy.makeContiguousUTF8()
        return copy
    }

    public func read<Snapshot: Decodable>(_ type: Snapshot.Type, for family: DashboardFamily) -> Snapshot? {
        guard let path = filePath(for: family) else { return nil }
        guard let statSig = Self.statSignature(atPath: path) else {
            DashboardSnapshotCache.shared.remove(path: path)
            return nil
        }
        guard statSig.size >= 0, statSig.size <= Int64(Self.maxSnapshotBytes) else {
            DashboardSnapshotCache.shared.remove(path: path)
            return nil
        }

        let cache = DashboardSnapshotCache.shared
        let typeID = ObjectIdentifier(type)
        if let hit = cache.lookup(path: path, signature: statSig) {
            if hit.decodedType == typeID, let decoded = hit.decoded as? Snapshot {
                return decoded
            }
            if let decoded = cache.decode(type, from: hit.rawData) {
                if !(Snapshot.self is AnyClass) {
                    cache.updateDecoded(path: path, signature: statSig, typeID: typeID, value: decoded)
                }
                return decoded
            }
            return nil
        }

        guard let (fdSig, data) = Self.readFileBounded(atPath: path, maxBytes: Self.maxSnapshotBytes) else {
            return nil
        }
        guard let decoded = cache.decode(type, from: data) else {
            return nil
        }
        cache.store(
            path: path,
            signature: fdSig,
            rawData: data,
            decodedType: Snapshot.self is AnyClass ? nil : typeID,
            decoded: Snapshot.self is AnyClass ? nil : decoded
        )
        return decoded
    }

    public func write<Snapshot: Encodable>(_ snapshot: Snapshot, for family: DashboardFamily) throws {
        _ = try writeIfChanged(snapshot, for: family)
    }

    @discardableResult
    func writeIfChanged<Snapshot: Encodable>(_ snapshot: Snapshot, for family: DashboardFamily) throws -> Bool {
        guard let directory, let directoryPath, let path = filePath(for: family) else {
            throw DashboardSnapshotStoreError.appGroupUnavailable(appGroup ?? "injected directory")
        }

        let cache = DashboardSnapshotCache.shared
        let typeID = ObjectIdentifier(Snapshot.self)

        // Pre-encode fast path: if the exact value was already persisted and the
        // file signature on disk still matches, skip encoding and disk I/O.
        if let cached = cache.lookupAny(path: path),
           cached.decodedType == typeID,
           Self.knownSnapshotsEqual(snapshot, cached.decoded),
           Self.statSignature(atPath: path) == cached.signature {
            return false
        }

        let data = try cache.encode(snapshot)
        guard data.count <= Self.maxSnapshotBytes else {
            throw DashboardSnapshotStoreError.snapshotTooLarge
        }

        if let cached = cache.lookupAny(path: path),
           cached.rawData == data,
           Self.statSignature(atPath: path) == cached.signature {
            if !(Snapshot.self is AnyClass) {
                cache.updateDecoded(path: path, signature: cached.signature, typeID: typeID, value: snapshot)
            }
            return false
        }

        if !cache.hasCreatedDirectory(directoryPath) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            cache.markDirectoryCreated(directoryPath)
        }

        let signature: DashboardFileSignature
        do {
            signature = try Self.writeAtomically(
                data,
                toPath: path,
                directoryPath: directoryPath,
                fileName: family.fileName
            )
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            cache.invalidateDirectory(directoryPath)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            cache.markDirectoryCreated(directoryPath)
            signature = try Self.writeAtomically(
                data,
                toPath: path,
                directoryPath: directoryPath,
                fileName: family.fileName
            )
        }

        cache.store(
            path: path,
            signature: signature,
            rawData: data,
            decodedType: Snapshot.self is AnyClass ? nil : typeID,
            decoded: Snapshot.self is AnyClass ? nil : snapshot
        )
        return true
    }

    public func clear(_ family: DashboardFamily) throws {
        _ = try clearIfPresent(family)
    }

    @discardableResult
    func clearIfPresent(_ family: DashboardFamily) throws -> Bool {
        guard let path = filePath(for: family) else { return false }
        DashboardSnapshotCache.shared.remove(path: path)
        let unlinked = path.withCString { Darwin.unlink($0) }
        if unlinked == 0 {
            return true
        }
        let code = errno
        if code == ENOENT {
            return false
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    public func clearAll() throws {
        for family in DashboardFamily.allCases {
            try clear(family)
        }
    }

    private func filePath(for family: DashboardFamily) -> String? {
        switch family {
        case .actions: actionsPath
        case .usage: usagePath
        case .runners: runnersPath
        case .drones: dronesPath
        }
    }

    private static func knownSnapshotsEqual<Snapshot>(_ lhs: Snapshot, _ rhs: Any?) -> Bool {
        guard let rhs else { return false }
        if let a = lhs as? ActionsDashboardSnapshot, let b = rhs as? ActionsDashboardSnapshot {
            return a == b
        }
        if let a = lhs as? UsageDashboardSnapshot, let b = rhs as? UsageDashboardSnapshot {
            return a == b
        }
        if let a = lhs as? RunnersDashboardSnapshot, let b = rhs as? RunnersDashboardSnapshot {
            return a == b
        }
        return false
    }

    private static func statSignature(atPath path: String) -> DashboardFileSignature? {
        var st = stat()
        let rc = path.withCString { stat($0, &st) }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DashboardFileSignature(stat: st)
    }

    private static func readFileBounded(atPath path: String, maxBytes: Int) -> (DashboardFileSignature, Data)? {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(maxBytes) else { return nil }

        let expectedSize = Int(st.st_size)
        var data = Data(count: expectedSize)
        var totalRead = 0
        if expectedSize > 0 {
            let ok = data.withUnsafeMutableBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.baseAddress else { return false }
                while totalRead < expectedSize {
                    let bytesRead = Darwin.read(fd, base.advanced(by: totalRead), expectedSize - totalRead)
                    if bytesRead > 0 {
                        totalRead += bytesRead
                    } else if bytesRead == 0 {
                        break
                    } else if errno != EINTR {
                        return false
                    }
                }
                return true
            }
            guard ok else { return nil }
            if totalRead < expectedSize {
                data.count = totalRead
            }
        }

        // Guard against concurrent growth past maxBytes between fstat and read.
        var overflowByte: UInt8 = 0
        while true {
            let extra = Darwin.read(fd, &overflowByte, 1)
            if extra == 0 {
                break
            } else if extra > 0 {
                guard data.count < maxBytes else { return nil }
                data.append(overflowByte)
            } else if errno != EINTR {
                return nil
            }
        }

        return (DashboardFileSignature(stat: st), data)
    }

    private static func writeAtomically(
        _ data: Data,
        toPath destinationPath: String,
        directoryPath: String,
        fileName: String
    ) throws -> DashboardFileSignature {
        let seq = DashboardSnapshotCache.shared.nextTempSequence()
        let tempPath = "\(directoryPath)/.\(fileName).\(getpid()).\(seq).tmp"
        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var closed = false
        var renamed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tempPath) }
        }

        let totalBytes = data.count
        if totalBytes > 0 {
            var writtenTotal = 0
            let writeError: Int32? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return EINVAL }
                while writtenTotal < totalBytes {
                    let bytesWritten = Darwin.write(fd, base.advanced(by: writtenTotal), totalBytes - writtenTotal)
                    if bytesWritten > 0 {
                        writtenTotal += bytesWritten
                    } else if bytesWritten < 0, errno != EINTR {
                        return errno
                    }
                }
                return nil
            }
            if let writeError {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeError))
            }
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        closed = true
        if Darwin.close(fd) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        if Darwin.rename(tempPath, destinationPath) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        renamed = true
        return DashboardFileSignature(stat: st)
    }
}

private struct DashboardFileSignature: Equatable {
    let device: dev_t
    let inode: ino_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    init(stat st: stat) {
        device = st.st_dev
        inode = st.st_ino
        mtimeSec = st.st_mtimespec.tv_sec
        mtimeNsec = st.st_mtimespec.tv_nsec
        size = st.st_size
    }
}

private final class DashboardSnapshotCache: @unchecked Sendable {
    struct Entry {
        let signature: DashboardFileSignature
        let rawData: Data
        var decodedType: ObjectIdentifier?
        var decoded: Any?
    }

    static let shared = DashboardSnapshotCache()
    private static let maxEntries = 128
    private static let maxDirectories = 128
    private static let maxPooledCodecs = 4

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []
    private var createdDirectories: Set<String> = []
    private var appGroupURLs: [String: URL] = [:]
    private var encoders: [JSONEncoder] = []
    private var decoders: [JSONDecoder] = []
    private var tempSequence: UInt64 = 0

    func containerURL(for appGroup: String) -> URL? {
        lock.lock()
        if let cached = appGroupURLs[appGroup] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            return nil
        }

        lock.lock()
        appGroupURLs[appGroup] = url
        lock.unlock()
        return url
    }

    func lookup(path: String, signature: DashboardFileSignature) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[path], entry.signature == signature else { return nil }
        return entry
    }

    func lookupAny(path: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[path]
    }

    func store(
        path: String,
        signature: DashboardFileSignature,
        rawData: Data,
        decodedType: ObjectIdentifier?,
        decoded: Any?
    ) {
        lock.lock()
        defer { lock.unlock() }
        if entries[path] == nil {
            if entries.count >= Self.maxEntries, !insertionOrder.isEmpty {
                let oldest = insertionOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            insertionOrder.append(path)
        }
        entries[path] = Entry(
            signature: signature,
            rawData: rawData,
            decodedType: decodedType,
            decoded: decoded
        )
    }

    func updateDecoded(path: String, signature: DashboardFileSignature, typeID: ObjectIdentifier, value: Any) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[path], entry.signature == signature else { return }
        entry.decodedType = typeID
        entry.decoded = value
        entries[path] = entry
    }

    func remove(path: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries.removeValue(forKey: path) != nil {
            insertionOrder.removeAll { $0 == path }
        }
    }

    func hasCreatedDirectory(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return createdDirectories.contains(path)
    }

    func markDirectoryCreated(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        if createdDirectories.count >= Self.maxDirectories {
            createdDirectories.removeAll(keepingCapacity: true)
        }
        createdDirectories.insert(path)
    }

    func invalidateDirectory(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        createdDirectories.remove(path)
    }

    func nextTempSequence() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        tempSequence &+= 1
        return tempSequence
    }

    func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder: JSONEncoder
        lock.lock()
        encoder = encoders.popLast() ?? JSONEncoder()
        lock.unlock()

        defer {
            lock.lock()
            if encoders.count < Self.maxPooledCodecs {
                encoders.append(encoder)
            }
            lock.unlock()
        }
        return try encoder.encode(value)
    }

    func decode<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        let decoder: JSONDecoder
        lock.lock()
        decoder = decoders.popLast() ?? JSONDecoder()
        lock.unlock()

        defer {
            lock.lock()
            if decoders.count < Self.maxPooledCodecs {
                decoders.append(decoder)
            }
            lock.unlock()
        }
        return try? decoder.decode(type, from: data)
    }
}

private extension DashboardFamily {
    var fileName: String { "dashboard-\(rawValue).json" }
}
