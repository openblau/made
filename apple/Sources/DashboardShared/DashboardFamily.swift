public enum DashboardFamily: String, Codable, CaseIterable, Sendable {
    case actions
    case usage
    case runners
    case drones

    public var title: String {
        switch self {
        case .actions: "Actions"
        case .usage: "AI Usage"
        case .runners: "Runners"
        case .drones: "Drones"
        }
    }

    public var urlPath: String { rawValue }
}

public enum DashboardWidgetKind {
    public static let actions = "app.blau.dashboard.actions"
    public static let usage = "app.blau.dashboard.usage"
    public static let runners = "app.blau.dashboard.runners"
    public static let drones = "app.blau.dashboard.drones"
}

public enum DashboardFreshness {
    public static let defaultStaleInterval: Double = 15 * 60

    public static func isStale(
        updatedAt: Double,
        at now: Double,
        after interval: Double = defaultStaleInterval
    ) -> Bool {
        now - updatedAt > max(0, interval)
    }
}

enum DashboardBound {
    /// Clamps `value` to at most `maxBytes` UTF-8 bytes on a valid extended
    /// grapheme cluster boundary and strips ASCII control characters (`< 0x20`,
    /// `0x7F`) so worst-case JSON escaping stays bounded by 2x and ActivityKit
    /// payloads remain strictly under the 4,096-byte system limit.
    static func string(_ value: String, max maxBytes: Int) -> String {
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
            if totalBytes <= maxBytes {
                return value
            }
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

    static func optionalString(_ value: String?, max maxBytes: Int) -> String? {
        value.map { string($0, max: maxBytes) }
    }

    static func count(_ value: Int) -> Int {
        max(0, value)
    }

    static func finite(_ value: Double, minimum: Double = 0) -> Double {
        value.isFinite ? max(minimum, value) : minimum
    }

    static func epoch(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }

    static func optionalEpoch(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    static func utilization(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(1, max(0, value))
    }
}
