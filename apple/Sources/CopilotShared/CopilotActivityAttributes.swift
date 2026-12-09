import Foundation
import ActivityKit

/// Live Activity describing an active Copilot mirror session. Shared between the
/// Copilot app (which starts/updates/ends it) and the widget extension (which
/// renders it on the lock screen / Dynamic Island).
public struct CopilotActivityAttributes: ActivityAttributes {
    /// Strict UTF-8 byte caps keeping total ActivityKit JSON payload well below
    /// Apple's 4,096 B system limit even under worst-case escaping.
    public static let maxSessionNameBytes = 128
    public static let maxTitleBytes = 128

    public struct ContentState: Codable, Hashable, Sendable {
        public var isConnected: Bool
        public var title: String
        public var updatedAt: Date

        public init(isConnected: Bool, title: String, updatedAt: Date) {
            self.isConnected = isConnected
            self.title = CopilotSnapshotStore.boundUTF8(title, maxBytes: CopilotActivityAttributes.maxTitleBytes)
            self.updatedAt = updatedAt
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isConnected = try container.decode(Bool.self, forKey: .isConnected)
            let rawTitle = try container.decode(String.self, forKey: .title)
            title = CopilotSnapshotStore.boundUTF8(rawTitle, maxBytes: CopilotActivityAttributes.maxTitleBytes)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        }
    }

    /// Static label for the activity (set once when the session starts).
    public var sessionName: String

    public init(sessionName: String) {
        self.sessionName = CopilotSnapshotStore.boundUTF8(sessionName, maxBytes: Self.maxSessionNameBytes)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawName = try container.decode(String.self, forKey: .sessionName)
        sessionName = CopilotSnapshotStore.boundUTF8(rawName, maxBytes: Self.maxSessionNameBytes)
    }
}
