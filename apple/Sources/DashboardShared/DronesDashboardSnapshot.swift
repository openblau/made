import Foundation

public struct DronesDashboardSnapshot: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable { case online, working, draining, paused, offline }
    public struct Row: Codable, Hashable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let status: Status

        public let readyHarvestID: UUID?

        public init(id: UUID, name: String, status: Status, readyHarvestID: UUID? = nil) {
            self.readyHarvestID = readyHarvestID
            self.id = id
            let bounded = DashboardBound.string(name, max: 80)
            self.name = String(bounded.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && !CharacterSet.controlCharacters.contains($0) })
            self.status = status
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(id: try values.decode(UUID.self, forKey: .id), name: try values.decode(String.self, forKey: .name),
                      status: try values.decode(Status.self, forKey: .status), readyHarvestID: try values.decodeIfPresent(UUID.self, forKey: .readyHarvestID))
        }
    }

    public static let maxRows = 8
    public let online: Int
    public let working: Int
    public let draining: Int
    public let paused: Int
    public let offline: Int
    public let activeJobs: Int
    public let readyHarvests: Int
    public let rows: [Row]
    public let updatedAt: TimeInterval

    public init(online: Int, working: Int, draining: Int, paused: Int, offline: Int, activeJobs: Int, readyHarvests: Int, rows: [Row], updatedAt: TimeInterval) {
        self.online = max(0, online)
        self.working = max(0, working)
        self.draining = max(0, draining)
        self.paused = max(0, paused)
        self.offline = max(0, offline)
        self.activeJobs = max(0, activeJobs)
        self.readyHarvests = max(0, readyHarvests)
        self.rows = Array(rows.prefix(Self.maxRows))
        self.updatedAt = updatedAt.isFinite ? updatedAt : 0
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var array = try values.nestedUnkeyedContainer(forKey: .rows)
        var rows: [Row] = []
        var ids = Set<UUID>()
        while !array.isAtEnd {
            guard rows.count < Self.maxRows else { throw DecodingError.dataCorruptedError(in: array, debugDescription: "Too many Drone rows") }
            let row = try array.decode(Row.self)
            guard ids.insert(row.id).inserted else { throw DecodingError.dataCorruptedError(in: array, debugDescription: "Duplicate Drone row") }
            rows.append(row)
        }
        self.init(online: try values.decode(Int.self, forKey: .online), working: try values.decode(Int.self, forKey: .working),
                  draining: try values.decode(Int.self, forKey: .draining), paused: try values.decode(Int.self, forKey: .paused),
                  offline: try values.decode(Int.self, forKey: .offline), activeJobs: try values.decode(Int.self, forKey: .activeJobs),
                  readyHarvests: try values.decode(Int.self, forKey: .readyHarvests), rows: rows, updatedAt: try values.decode(Double.self, forKey: .updatedAt))
    }
}

extension DronesDashboardSnapshot {
    public var staleDate: Date { Date(timeIntervalSince1970: updatedAt + DashboardFreshness.defaultStaleInterval) }
}
