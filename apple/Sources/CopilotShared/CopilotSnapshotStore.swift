import Darwin
import Foundation

/// Shared (Copilot app + widget extension) access to the latest mirror
/// snapshot, persisted in the App Group container so the widget process can
/// read what the app wrote. Foundation-only on purpose so it compiles cleanly
/// in both the app and the lightweight widget extension.
public enum CopilotSnapshotStore {
    public static let appGroupID = "group.app.blau.plotter"
    public static let maxTitleBytes = 128
    public static let maxStatusBytes = 4 * 1_024
    public static let maxImageBytes = 16 * 1_024 * 1_024

    /// Stat metadata identifying a specific file version on disk without
    /// reading its bytes.
    public struct FileSignature: Hashable, Sendable {
        public let device: dev_t
        public let inode: ino_t
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let size: Int64

        fileprivate init(stat st: stat) {
            device = st.st_dev
            inode = st.st_ino
            mtimeSec = st.st_mtimespec.tv_sec
            mtimeNsec = st.st_mtimespec.tv_nsec
            size = st.st_size
        }
    }

    /// Connection + freshness metadata shown alongside the snapshot image.
    public struct Status: Codable, Sendable, Hashable {
        public var isConnected: Bool
        /// Human label for the session (e.g. the Mac name), shown in the widget.
        public var title: String
        public var updatedAt: Date

        public init(isConnected: Bool, title: String, updatedAt: Date) {
            self.isConnected = isConnected
            self.title = CopilotSnapshotStore.boundUTF8(title, maxBytes: CopilotSnapshotStore.maxTitleBytes)
            self.updatedAt = updatedAt
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isConnected = try container.decode(Bool.self, forKey: .isConnected)
            let rawTitle = try container.decode(String.self, forKey: .title)
            title = CopilotSnapshotStore.boundUTF8(rawTitle, maxBytes: CopilotSnapshotStore.maxTitleBytes)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        }
    }

    /// Clamps `value` to at most `maxBytes` UTF-8 bytes on a valid extended
    /// grapheme cluster boundary and strips ASCII control characters (`< 0x20`,
    /// `0x7F`) so ActivityKit and widget payloads stay well under the 4,096 B
    /// ceiling even with worst-case JSON escaping and multi-byte UTF-8 text.
    public static func boundUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !value.isEmpty else { return "" }
        let utf8 = value.utf8
        let totalBytes = utf8.count
        let inspectBytes = min(totalBytes, maxBytes)
        let hasControl: Bool = utf8.withContiguousStorageIfAvailable { buffer in
            for idx in 0..<inspectBytes {
                let byte = buffer[idx]
                if byte < 0x20 || byte == 0x7F { return true }
            }
            return false
        } ?? {
            var remaining = inspectBytes
            for byte in utf8 {
                if remaining == 0 { break }
                if byte < 0x20 || byte == 0x7F { return true }
                remaining -= 1
            }
            return false
        }()

        if !hasControl {
            if totalBytes <= maxBytes { return value }
            var cut = utf8.index(utf8.startIndex, offsetBy: maxBytes)
            if cut.samePosition(in: value) == nil {
                while cut > utf8.startIndex {
                    cut = utf8.index(before: cut)
                    if (utf8[cut] & 0xC0) != 0x80, cut.samePosition(in: value) != nil {
                        break
                    }
                }
            }
            return String(value[..<cut])
        }

        var cleaned = String()
        cleaned.reserveCapacity(inspectBytes)
        var usedBytes = 0
        for character in value {
            let charBytes = character.utf8.count
            let charHasControl = character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            if !charHasControl {
                guard usedBytes + charBytes <= maxBytes else { break }
                cleaned.append(character)
                usedBytes += charBytes
            } else {
                var filtered = String.UnicodeScalarView()
                var filteredBytes = 0
                for scalar in character.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F {
                    filtered.append(scalar)
                    filteredBytes += scalar.utf8.count
                }
                guard filteredBytes > 0 else { continue }
                guard usedBytes + filteredBytes <= maxBytes else { break }
                cleaned.unicodeScalars.append(contentsOf: filtered)
                usedBytes += filteredBytes
            }
        }
        return cleaned
    }

    /// Resolved once per process to avoid repeating App Group XPC lookups.
    private static let containerURL: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupID
    )
    private static let imageURL: URL? = containerURL?.appendingPathComponent("snapshot.jpg")
    private static let statusURL: URL? = containerURL?.appendingPathComponent("status.json")
    private static let codecPool = SnapshotCodecPool()

    /// Returns the on-disk snapshot URL and its `stat()` signature without
    /// reading the image bytes, so widgets can check thumbnail caches and
    /// subsample directly from disk via ImageIO.
    public static func imageFileLocation() -> (url: URL, signature: FileSignature)? {
        guard let imageURL,
              let signature = fileSignature(at: imageURL),
              signature.size > 0,
              signature.size <= Int64(maxImageBytes) else { return nil }
        return (imageURL, signature)
    }

    /// Write a fresh JPEG frame + status. Called (throttled) by the app as
    /// snapshots arrive from Pilot.
    public static func writeSnapshot(jpeg: Data, status: Status) {
        if let imageURL, !jpeg.isEmpty, jpeg.count <= maxImageBytes {
            try? jpeg.write(to: imageURL, options: .atomic)
        }
        writeStatus(status)
    }

    /// Update just the status (e.g. on connect/disconnect) without a new image.
    public static func writeStatus(_ status: Status) {
        guard let statusURL, let data = codecPool.encode(status), data.count <= maxStatusBytes else { return }
        try? data.write(to: statusURL, options: .atomic)
    }

    public static func readImageData() -> Data? {
        guard let (url, _) = imageFileLocation() else { return nil }
        return try? Data(contentsOf: url)
    }

    public static func readStatus() -> Status? {
        guard let statusURL,
              let signature = fileSignature(at: statusURL),
              signature.size > 0,
              signature.size <= Int64(maxStatusBytes),
              let data = try? Data(contentsOf: statusURL) else { return nil }
        return codecPool.decode(Status.self, from: data)
    }

    private static func fileSignature(at url: URL) -> FileSignature? {
        var st = stat()
        let rc = url.path.withCString { stat($0, &st) }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileSignature(stat: st)
    }
}

private final class SnapshotCodecPool: @unchecked Sendable {
    private let lock = NSLock()
    private var encoders: [JSONEncoder] = []
    private var decoders: [JSONDecoder] = []
    private static let maxPooled = 2

    func encode<Value: Encodable>(_ value: Value) -> Data? {
        lock.lock()
        let encoder = encoders.popLast() ?? JSONEncoder()
        lock.unlock()

        defer {
            lock.lock()
            if encoders.count < Self.maxPooled { encoders.append(encoder) }
            lock.unlock()
        }
        return try? encoder.encode(value)
    }

    func decode<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        lock.lock()
        let decoder = decoders.popLast() ?? JSONDecoder()
        lock.unlock()

        defer {
            lock.lock()
            if decoders.count < Self.maxPooled { decoders.append(decoder) }
            lock.unlock()
        }
        return try? decoder.decode(type, from: data)
    }
}
