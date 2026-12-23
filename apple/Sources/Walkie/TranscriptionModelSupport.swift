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

enum TranscriptionModelPreparation: Equatable, Sendable {
    case loadCached(SpeechModelCache.Entry)
    case download(localeIdentifier: String)

    var isCached: Bool {
        if case .loadCached = self { return true }
        return false
    }
}

enum TranscriptionModelPreparationError: LocalizedError, Equatable {
    case networkStatusUnavailable
    case offline
    case expensiveNetwork
    case constrainedNetwork
    case speechUnavailable

    var errorDescription: String? {
        switch self {
        case .networkStatusUnavailable:
            "The iPhone is still checking the network. Wait a moment and retry preparing on-device speech."
        case .offline:
            "The on-device speech model is not installed and the iPhone is offline. Connect to Wi-Fi and retry."
        case .expensiveNetwork:
            "Downloading Apple's on-device speech model requires a network connection. Connect to Wi-Fi or choose Use Cellular when you retry."
        case .constrainedNetwork:
            "Low Data Mode is active. Connect to an unrestricted network or explicitly allow this download."
        case .speechUnavailable:
            "On-device speech transcription is not available for this device or language."
        }
    }
}

struct TranscriptionDownloadPolicy {
    static func preparation(
        cachedEntry: SpeechModelCache.Entry?,
        targetLocaleIdentifier: String? = nil,
        network: TranscriptionNetworkStatus,
        allowRestrictedNetwork: Bool
    ) throws -> TranscriptionModelPreparation {
        if let cachedEntry {
            return .loadCached(cachedEntry)
        }
        guard let localeIdentifier = targetLocaleIdentifier, !localeIdentifier.isEmpty else {
            throw TranscriptionModelPreparationError.speechUnavailable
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
            return .download(localeIdentifier: localeIdentifier)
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

/// Tracks Apple's on-device Speech asset metadata and any leftover legacy
/// Parakeet weights from earlier Walkie builds so users can reclaim that space.
struct SpeechModelCache: @unchecked Sendable {
    struct Entry: Sendable, Equatable {
        let localeIdentifier: String

        var locale: Locale { Locale(identifier: localeIdentifier) }
    }

    struct AssetSnapshot: Sendable, Equatable {
        let installedEntry: Entry?
        let targetLocaleIdentifier: String?
        let isAvailable: Bool
        let legacyBytes: Int64

        var localeDisplayName: String {
            let identifier = installedEntry?.localeIdentifier ?? targetLocaleIdentifier ?? Locale.current.identifier
            return Locale.current.localizedString(forIdentifier: identifier) ?? identifier
        }
    }

    static let displayName = "Apple Speech (On-Device)"
    static let downloadSize = "System-managed"
    static let legacyParakeetModelName = "parakeet-ultra-coreml"

    let documentsURL: URL
    let fileManager: FileManager

    init(documentsURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.documentsURL = documentsURL
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    var legacyParakeetFolder: URL {
        documentsURL.appendingPathComponent("speech-models", isDirectory: true)
            .appendingPathComponent(Self.legacyParakeetModelName, isDirectory: true)
    }

    var legacyStoredBytes: Int64 {
        bytes(in: legacyParakeetFolder)
    }

    func removeLegacyParakeetCache() throws {
        if fileManager.fileExists(atPath: legacyParakeetFolder.path) {
            try fileManager.removeItem(at: legacyParakeetFolder)
        }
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
