import Darwin
import Foundation
import Network
import os

enum TranscriptionNetworkStatus: Sendable, Equatable {
    case unknown
    case offline
    case unmetered
    case expensive
    case constrained
}

enum TranscriptionModelPreparation: Equatable {
    case loadCached(SpeechModelCache.Entry)
    case download
}

enum TranscriptionModelPreparationError: LocalizedError, Equatable {
    case networkStatusUnavailable
    case offline
    case expensiveNetwork
    case constrainedNetwork

    var errorDescription: String? {
        switch self {
        case .networkStatusUnavailable:
            "The iPhone is still checking the network. Wait a moment and retry the speech-model download."
        case .offline:
            "The speech model is not cached and the iPhone is offline. Connect to Wi-Fi and retry."
        case .expensiveNetwork:
            "The speech model is about 630 MB. Connect to Wi-Fi or choose Use Cellular when you retry."
        case .constrainedNetwork:
            "Low Data Mode is active. Connect to an unrestricted network or explicitly allow this download."
        }
    }
}

struct TranscriptionDownloadPolicy {
    static func preparation(
        cachedEntry: SpeechModelCache.Entry?,
        network: TranscriptionNetworkStatus,
        allowRestrictedNetwork: Bool
    ) throws -> TranscriptionModelPreparation {
        if let cachedEntry {
            return .loadCached(cachedEntry)
        }
        switch network {
        case .offline:
            throw TranscriptionModelPreparationError.offline
        case .expensive where !allowRestrictedNetwork:
            throw TranscriptionModelPreparationError.expensiveNetwork
        case .constrained where !allowRestrictedNetwork:
            throw TranscriptionModelPreparationError.constrainedNetwork
        case .unknown:
            throw TranscriptionModelPreparationError.networkStatusUnavailable
        case .unmetered, .expensive, .constrained:
            return .download
        }
    }
}

final class TranscriptionNetworkObserver: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "app.blau.walkie.transcription-network")
    private let value = OSAllocatedUnfairLock<TranscriptionNetworkStatus>(initialState: .unknown)

    init(monitor: NWPathMonitor = NWPathMonitor()) {
        self.monitor = monitor
        let state = value
        monitor.pathUpdateHandler = { path in
            let next: TranscriptionNetworkStatus
            if path.status != .satisfied {
                next = .offline
            } else if path.isConstrained {
                next = .constrained
            } else if path.isExpensive {
                next = .expensive
            } else {
                next = .unmetered
            }
            state.withLock { $0 = next }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    var status: TranscriptionNetworkStatus {
        value.withLock { $0 }
    }
}

private struct SpeechVocabSignature: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int

    init(stat st: stat) {
        device = st.st_dev
        inode = st.st_ino
        size = st.st_size
        mtimeSec = st.st_mtimespec.tv_sec
        mtimeNsec = st.st_mtimespec.tv_nsec
    }
}

/// Caches the result of validating the 8,192-entry `parakeet_vocab.json` keyed
/// by its POSIX `stat` signature so repeated `SpeechModelCache.isComplete`
/// checks avoid re-reading and re-parsing unchanged vocabulary files.
private final class SpeechModelValidationCache: Sendable {
    struct Entry: Sendable {
        let signature: SpeechVocabSignature
        let isValid: Bool
    }

    static let shared = SpeechModelValidationCache()
    private static let maxEntries = 16

    private struct Storage: Sendable {
        var entries: [String: Entry] = [:]
        var order: [String] = []
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    func lookup(folderPath: String, signature: SpeechVocabSignature) -> Bool? {
        storage.withLock { state in
            guard let entry = state.entries[folderPath], entry.signature == signature else {
                return nil
            }
            return entry.isValid
        }
    }

    func store(folderPath: String, signature: SpeechVocabSignature, isValid: Bool) {
        storage.withLock { state in
            if state.entries[folderPath] == nil {
                if state.entries.count >= Self.maxEntries, !state.order.isEmpty {
                    let evicted = state.order.removeFirst()
                    state.entries.removeValue(forKey: evicted)
                }
                state.order.append(folderPath)
            }
            state.entries[folderPath] = Entry(signature: signature, isValid: isValid)
        }
    }

    func invalidate(folderPath: String) {
        storage.withLock { state in
            if state.entries.removeValue(forKey: folderPath) != nil {
                state.order.removeAll { $0 == folderPath }
            }
        }
    }
}

/// Parakeet has its own cache; Whisper weights and tokenizer files cannot be reused.
struct SpeechModelCache: @unchecked Sendable {
    struct Entry: Sendable, Equatable {
        let modelFolder: URL
    }

    static let modelName = "parakeet-ultra-coreml"
    static let displayName = "Parakeet v3 Ultra"
    static let downloadSize = "About 630 MB"
    static let requiredModelNames = ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"]
    static let vocabularyName = "parakeet_vocab.json"
    private static let requiredComponentFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]
    private static let requiredVocabularyTokenCount = 8_192

    let documentsURL: URL
    let fileManager: FileManager

    init(documentsURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.documentsURL = documentsURL
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    var modelFolder: URL {
        documentsURL.appendingPathComponent("speech-models", isDirectory: true)
            .appendingPathComponent(Self.modelName, isDirectory: true)
    }

    var validEntry: Entry? {
        let entry = Entry(modelFolder: modelFolder)
        return isComplete(entry) ? entry : nil
    }

    // Count partial downloads too, so failed transfers can be removed in Settings.
    var storedBytes: Int64 { bytes(in: modelFolder) }

    func invalidateValidationCache() {
        SpeechModelValidationCache.shared.invalidate(folderPath: modelFolder.standardizedFileURL.path)
    }

    func remove() throws {
        invalidateValidationCache()
        if fileManager.fileExists(atPath: modelFolder.path) {
            try fileManager.removeItem(at: modelFolder)
        }
    }

    func isComplete(_ entry: Entry) -> Bool {
        let folderPath = modelFolder.standardizedFileURL.path
        guard entry.modelFolder.standardizedFileURL.path == folderPath else { return false }

        for name in Self.requiredModelNames {
            let componentPrefix = "\(folderPath)/\(name).mlmodelc/"
            for file in Self.requiredComponentFiles {
                guard Self.isNonEmptyRegularFile(atPath: componentPrefix + file) else {
                    SpeechModelValidationCache.shared.invalidate(folderPath: folderPath)
                    return false
                }
            }
        }

        let vocabPath = "\(folderPath)/\(Self.vocabularyName)"
        guard let vocabSignature = Self.regularFileSignature(atPath: vocabPath),
              vocabSignature.size > 0 else {
            SpeechModelValidationCache.shared.invalidate(folderPath: folderPath)
            return false
        }

        if let cached = SpeechModelValidationCache.shared.lookup(
            folderPath: folderPath,
            signature: vocabSignature
        ) {
            return cached
        }

        let vocabURL = modelFolder.appendingPathComponent(Self.vocabularyName)
        let isValid: Bool
        if let data = try? Data(contentsOf: vocabURL) {
            isValid = Self.hasCompleteV3Vocabulary(data)
        } else {
            isValid = false
        }
        SpeechModelValidationCache.shared.store(
            folderPath: folderPath,
            signature: vocabSignature,
            isValid: isValid
        )
        return isValid
    }

    private static func regularFileSignature(atPath path: String) -> SpeechVocabSignature? {
        var st = stat()
        let rc = path.withCString { stat($0, &st) }
        guard rc == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return SpeechVocabSignature(stat: st)
    }

    private static func isNonEmptyRegularFile(atPath path: String) -> Bool {
        var st = stat()
        let rc = path.withCString { stat($0, &st) }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_size > 0
    }

    /// Ultra uses the v3 vocabulary: every canonical token ID `0..<8192` before
    /// blank ID 8192 must exist. Uses a 128-word bitset so validation allocates
    /// zero temporary `String(Int)` lookup keys.
    private static func hasCompleteV3Vocabulary(_ data: Data) -> Bool {
        guard let vocabulary = try? JSONDecoder().decode([String: String].self, from: data),
              vocabulary.count >= requiredVocabularyTokenCount else { return false }
        var seen = [UInt64](repeating: 0, count: requiredVocabularyTokenCount / 64)
        var uniqueCount = 0
        for key in vocabulary.keys {
            guard let id = parseStrictTokenID(key), id < requiredVocabularyTokenCount else { continue }
            let word = id >> 6
            let mask = UInt64(1) << (id & 63)
            if (seen[word] & mask) == 0 {
                seen[word] |= mask
                uniqueCount += 1
            }
        }
        return uniqueCount == requiredVocabularyTokenCount
    }

    private static func parseStrictTokenID(_ key: String) -> Int? {
        let utf8 = key.utf8
        guard !utf8.isEmpty, utf8.count <= 4 else { return nil }
        var iterator = utf8.makeIterator()
        guard let first = iterator.next(), first >= 0x30, first <= 0x39 else { return nil }
        if first == 0x30 {
            return iterator.next() == nil ? 0 : nil
        }
        var value = Int(first - 0x30)
        while let byte = iterator.next() {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return value
    }

    private func bytes(in root: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

struct TranscriptionLoadGate {
    private(set) var isLoading = false

    mutating func begin() -> Bool {
        guard !isLoading else { return false }
        isLoading = true
        return true
    }

    mutating func finish() {
        isLoading = false
    }

    mutating func cancel() {
        isLoading = false
    }
}
