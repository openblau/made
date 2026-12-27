import Foundation

public struct CompanionInteractivePrompt: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable { case agentApproval, choice, dronePairing }
    public let id: UUID
    public let kind: Kind
    public let title: String
    public let detail: String
    public let droneName: String?
    public let workspaceID: UUID?
    public let paneID: UUID?
    public let options: [String]
    public let expiresAt: TimeInterval

    public init?(id: UUID = UUID(), kind: Kind, title: String, detail: String, droneName: String? = nil,
                 workspaceID: UUID? = nil, paneID: UUID? = nil, options: [String], expiresAt: TimeInterval) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.droneName = droneName
        self.workspaceID = workspaceID
        self.paneID = paneID
        self.options = options
        self.expiresAt = expiresAt
        guard isWithinBounds else { return nil }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var choices = try values.nestedUnkeyedContainer(forKey: .options)
        var labels: [String] = []
        while !choices.isAtEnd {
            guard labels.count < 32 else { throw DecodingError.dataCorruptedError(in: choices, debugDescription: "Too many choices") }
            labels.append(try choices.decode(String.self))
        }
        guard let prompt = try Self(id: values.decode(UUID.self, forKey: .id), kind: values.decode(Kind.self, forKey: .kind),
            title: values.decode(String.self, forKey: .title), detail: values.decode(String.self, forKey: .detail),
            droneName: values.decodeIfPresent(String.self, forKey: .droneName), workspaceID: values.decodeIfPresent(UUID.self, forKey: .workspaceID),
            paneID: values.decodeIfPresent(UUID.self, forKey: .paneID), options: labels, expiresAt: values.decode(Double.self, forKey: .expiresAt))
        else { throw DecodingError.dataCorruptedError(forKey: .options, in: values, debugDescription: "Invalid companion prompt") }
        self = prompt
    }

    public var isWithinBounds: Bool {
        guard expiresAt.isFinite, !title.isEmpty, (1...32).contains(options.count),
              title.utf8.count <= 128, detail.utf8.count <= 512, (droneName?.utf8.count ?? 0) <= 80,
              options.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 96 }) else { return false }
        let fields = [title, detail] + [droneName].compactMap { $0 } + options
        guard fields.allSatisfy({ $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !$0.properties.isDefaultIgnorableCodePoint } }) else { return false }
        return (try? JSONEncoder().encode(self).count).map { $0 <= 4096 } ?? false
    }
}

public enum CompanionDroneAction: Codable, Hashable, Sendable {
    case pauseDrone(UUID)
    case resumeDrone(UUID)
    case markDroneHarvestSeen(droneID: UUID, jobID: UUID)
}
