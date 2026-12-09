import Foundation

/// Epoch seconds are explicit so Swift and the APNs provider encode identical content state.
struct BuildActivityState: Codable, Hashable, Sendable {
    var status: String
    var conclusion: String?
    var startedAt: Double?
    var finishedAt: Double?
    var checkedAt: Double

    var isComplete: Bool { status == "completed" }
    var label: String {
        if isComplete {
            switch conclusion {
            case "success": return "Succeeded"
            case "failure", "startup_failure": return "Failed"
            case "cancelled": return "Cancelled"
            case "timed_out": return "Timed out"
            case "skipped": return "Skipped"
            case "neutral": return "Completed · neutral"
            case "action_required": return "Action required"
            default: return "Completed"
            }
        }
        switch status {
        case "in_progress": return "Running"
        case "waiting": return "Waiting"
        case "queued", "requested", "pending": return "Queued"
        default: return "Status unavailable"
        }
    }
    var symbol: String {
        guard isComplete else { return status == "in_progress" ? "gearshape.2" : "clock" }
        switch conclusion {
        case "success": return "checkmark.circle.fill"
        case "failure", "startup_failure", "timed_out": return "xmark.circle.fill"
        case "cancelled": return "minus.circle"
        default: return "checkmark.circle"
        }
    }
    var staleDate: Date { Date(timeIntervalSince1970: checkedAt + 120) }

    func canReplace(_ previous: Self) -> Bool {
        checkedAt >= previous.checkedAt && (!previous.isComplete || isComplete)
    }
}

struct BuildWorkflowRun: Codable, Hashable, Identifiable, Sendable {
    let workspaceID: UUID
    let workspaceName: String
    let repository: String
    let runID: Int
    let attempt: Int
    let branch: String
    let workflow: String
    let title: String
    var state: BuildActivityState

    var id: String { "\(repository.lowercased())/\(runID)/\(attempt)" }
    var url: URL { URL(string: "https://github.com/\(repository)/actions/runs/\(runID)/attempts/\(attempt)")! }

    /// Accepts the scheduler's projection and GitHub's individual-run response.
    static func parse(_ item: [String: Any], workspaceID: UUID, workspaceName: String, checkedAt: Date) -> Self? {
        guard let runID = (item["databaseId"] ?? item["id"]) as? Int, runID > 0,
              let rawURL = (item["html_url"] ?? item["url"]) as? String,
              let repository = parseGitHubActionsRepository(from: rawURL, expectedRunID: runID) else { return nil }
        let status = item["status"] as? String ?? "unknown"
        let isCompleted = status == "completed"
        func timestamp(_ first: String, _ second: String) -> Double? {
            guard let value = (item[first] ?? item[second]) as? String else { return nil }
            return parseISO8601Timestamp(value)
        }
        let startedAt = (status == "in_progress" || isCompleted) ? timestamp("startedAt", "run_started_at") : nil
        let finishedAt = isCompleted ? timestamp("updatedAt", "updated_at") : nil
        let conclusion: String? = isCompleted
            ? (item["conclusion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            : nil
        return Self(
            workspaceID: workspaceID,
            workspaceName: bounded(workspaceName, limit: 100),
            repository: repository,
            runID: runID,
            attempt: max(1, (item["attempt"] ?? item["run_attempt"]) as? Int ?? 1),
            branch: bounded((item["headBranch"] ?? item["head_branch"]) as? String ?? "", limit: 200),
            workflow: bounded(item["name"] as? String ?? "Workflow", limit: 120),
            title: bounded((item["displayTitle"] ?? item["display_title"]) as? String ?? "", limit: 200),
            state: BuildActivityState(
                status: status,
                conclusion: conclusion,
                startedAt: startedAt,
                finishedAt: finishedAt,
                checkedAt: checkedAt.timeIntervalSince1970
            )
        )
    }

    private final class FallbackISO8601Formatter: @unchecked Sendable {
        static let shared = FallbackISO8601Formatter()
        private let lock = NSLock()
        private let formatter = ISO8601DateFormatter()

        func epochSeconds(from value: String) -> Double? {
            lock.withLock { formatter.date(from: value)?.timeIntervalSince1970 }
        }
    }

    private static let githubPrefix = Array("https://github.com/".utf8)
    private static let actionsRunsSegment = Array("actions/runs/".utf8)

    private static func bounded(_ value: String, limit: Int) -> String {
        value.utf8.count <= limit ? value : String(value.prefix(limit))
    }

    private static func isGitHubIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || (byte >= 48 && byte <= 57)
            || byte == 95
            || byte == 46
            || byte == 45
    }

    private static func isGitHubIdentifier(_ value: some StringProtocol) -> Bool {
        let utf8 = value.utf8
        guard !utf8.isEmpty else { return false }
        for byte in utf8 where !isGitHubIdentifierByte(byte) {
            return false
        }
        return true
    }

    private static func parseGitHubActionsRepository(from rawURL: String, expectedRunID: Int) -> String? {
        if let fast = parseCanonicalGitHubURL(rawURL, expectedRunID: expectedRunID) {
            return fast.isEmpty ? nil : fast
        }
        guard let url = URL(string: rawURL), url.scheme == "https", url.host == "github.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 5,
              parts[2] == "actions",
              parts[3] == "runs",
              Int(parts[4]) == expectedRunID,
              isGitHubIdentifier(parts[0]),
              isGitHubIdentifier(parts[1]) else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    /// Returns `""` on definitive fast-path rejection, `"owner/repo"` on fast-path match,
    /// or `nil` to delegate unusual URLs (percent-encoding, uppercase host, etc.) to `URL(string:)`.
    private static func parseCanonicalGitHubURL(_ rawURL: String, expectedRunID: Int) -> String? {
        let utf8 = rawURL.utf8
        let count = utf8.count
        if count >= 7, rawURL.hasPrefix("http://") { return "" }
        guard count > githubPrefix.count + actionsRunsSegment.count else { return nil }

        let parseBytes: (UnsafeBufferPointer<UInt8>) -> String? = { bytes in
            let prefixLen = githubPrefix.count
            for idx in 0..<prefixLen where bytes[idx] != githubPrefix[idx] {
                return nil
            }
            // Reject or defer URLs containing control/whitespace/percent/non-ASCII bytes.
            for idx in prefixLen..<bytes.count {
                let b = bytes[idx]
                if b <= 0x20 || b >= 0x7F || b == 0x25 || b == 0x5C { // space/ctrl, non-ASCII, '%', '\\'
                    return nil
                }
            }

            var cursor = prefixLen
            let ownerStart = cursor
            while cursor < bytes.count, bytes[cursor] != 0x2F { // '/'
                guard isGitHubIdentifierByte(bytes[cursor]) else { return "" }
                cursor += 1
            }
            guard cursor > ownerStart, cursor < bytes.count else { return nil }
            cursor += 1 // skip '/'

            let repoStart = cursor
            while cursor < bytes.count, bytes[cursor] != 0x2F { // '/'
                guard isGitHubIdentifierByte(bytes[cursor]) else { return "" }
                cursor += 1
            }
            guard cursor > repoStart, cursor < bytes.count else { return nil }
            let repoEnd = cursor
            cursor += 1 // skip '/'

            let segLen = actionsRunsSegment.count
            guard cursor + segLen < bytes.count else { return "" }
            for idx in 0..<segLen where bytes[cursor + idx] != actionsRunsSegment[idx] {
                return ""
            }
            cursor += segLen

            let idStart = cursor
            var parsedID = 0
            while cursor < bytes.count {
                let b = bytes[cursor]
                if b == 0x2F || b == 0x3F || b == 0x23 { break } // '/', '?', '#'
                guard b >= 0x30, b <= 0x39 else { return "" }
                let (mul, overflow1) = parsedID.multipliedReportingOverflow(by: 10)
                let (add, overflow2) = mul.addingReportingOverflow(Int(b - 0x30))
                guard !overflow1, !overflow2 else { return "" }
                parsedID = add
                cursor += 1
            }
            guard cursor > idStart, parsedID == expectedRunID else { return "" }
            return String(decoding: bytes[ownerStart..<repoEnd], as: UTF8.self)
        }

        if let result = utf8.withContiguousStorageIfAvailable(parseBytes) {
            return result
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { buffer in
            var idx = 0
            for byte in utf8 {
                buffer[idx] = byte
                idx += 1
            }
            return parseBytes(UnsafeBufferPointer(buffer))
        }
    }

    private static func parseISO8601Timestamp(_ value: String) -> Double? {
        let utf8 = value.utf8
        let count = utf8.count
        guard count == 20 || count == 25 else {
            return FallbackISO8601Formatter.shared.epochSeconds(from: value)
        }
        if let fast = utf8.withContiguousStorageIfAvailable({ parseRFC3339Bytes($0) }) {
            return fast ?? FallbackISO8601Formatter.shared.epochSeconds(from: value)
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { buffer in
            var idx = 0
            for byte in utf8 {
                buffer[idx] = byte
                idx += 1
            }
            return parseRFC3339Bytes(UnsafeBufferPointer(buffer))
                ?? FallbackISO8601Formatter.shared.epochSeconds(from: value)
        }
    }

    private static func parseRFC3339Bytes(_ bytes: UnsafeBufferPointer<UInt8>) -> Double? {
        let count = bytes.count
        guard count == 20 || count == 25,
              bytes[4] == 0x2D, // '-'
              bytes[7] == 0x2D, // '-'
              bytes[10] == 0x54 || bytes[10] == 0x74, // 'T' or 't'
              bytes[13] == 0x3A, // ':'
              bytes[16] == 0x3A // ':'
        else { return nil }

        guard let year = parseDigits4(bytes, at: 0),
              let month = parseDigits2(bytes, at: 5), (1...12).contains(month),
              let day = parseDigits2(bytes, at: 8), (1...daysInMonth(year: year, month: month)).contains(day),
              let hour = parseDigits2(bytes, at: 11), (0...23).contains(hour),
              let minute = parseDigits2(bytes, at: 14), (0...59).contains(minute),
              let second = parseDigits2(bytes, at: 17), (0...59).contains(second)
        else { return nil }

        let tzOffsetSeconds: Int
        let tzMarker = bytes[19]
        if count == 20 {
            guard tzMarker == 0x5A || tzMarker == 0x7A else { return nil } // 'Z' or 'z'
            tzOffsetSeconds = 0
        } else {
            guard tzMarker == 0x2B || tzMarker == 0x2D, // '+' or '-'
                  bytes[22] == 0x3A, // ':'
                  let tzHour = parseDigits2(bytes, at: 20), (0...23).contains(tzHour),
                  let tzMinute = parseDigits2(bytes, at: 23), (0...59).contains(tzMinute)
            else { return nil }
            let sign = tzMarker == 0x2B ? 1 : -1
            tzOffsetSeconds = sign * (tzHour * 3_600 + tzMinute * 60)
        }

        // Howard Hinnant's civil-to-days algorithm (days since 1970-01-01).
        let adjustedYear = month <= 2 ? year - 1 : year
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let daysSinceEpoch = era * 146_097 + dayOfEra - 719_468
        let epochSeconds = daysSinceEpoch * 86_400 + hour * 3_600 + minute * 60 + second - tzOffsetSeconds
        return Double(epochSeconds)
    }

    private static func parseDigits2(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int? {
        let d0 = bytes[offset]
        let d1 = bytes[offset + 1]
        guard d0 >= 0x30, d0 <= 0x39, d1 >= 0x30, d1 <= 0x39 else { return nil }
        return Int(d0 - 0x30) * 10 + Int(d1 - 0x30)
    }

    private static func parseDigits4(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int? {
        guard let hi = parseDigits2(bytes, at: offset),
              let lo = parseDigits2(bytes, at: offset + 2) else { return nil }
        return hi * 100 + lo
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        case 4, 6, 9, 11:
            return 30
        default:
            return 31
        }
    }
}

struct BuildFollowRequest: Codable, Sendable {
    let runKey: String
    /// A per-activity capability, exchanged only over the authenticated peer connection.
    let capability: String?
}

struct BuildUnfollowRequest: Codable, Sendable {
    let runKey: String
}
