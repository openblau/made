import Foundation

struct DroneTarget: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case term, job, agent, pipe, ws }
    let kind: Kind
    let uuid: UUID
    var label: String?
    var id: String { kind.rawValue + ":" + uuid.uuidString.lowercased() }
}

enum DroneTargetResolution {
    static func resolve(_ selectors: [String], among targets: [DroneTarget]) throws -> [DroneTarget] {
        try selectors.map { selector in
            let lowercase = selector.lowercased()
            if selector.contains(":") {
                return try single(targets.filter { $0.id == lowercase })
            }
            let byLabel = targets.filter { $0.label?.lowercased() == lowercase }
            if !byLabel.isEmpty { return try single(byLabel) }
            if let index = Int(selector), String(index) == selector, index > 0, index <= targets.count {
                return targets[index - 1]
            }
            let hex = lowercase.utf8
            guard hex.count >= 4, hex.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw DroneControlErrorEnvelope(code: "target_not_found", message: "No target matches the selector")
            }
            return try single(targets.filter { $0.uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "").hasSuffix(lowercase) })
        }
    }

    private static func single(_ matches: [DroneTarget]) throws -> DroneTarget {
        guard let target = matches.first else { throw DroneControlErrorEnvelope(code: "target_not_found", message: "No target matches the selector") }
        guard matches.count == 1 else { throw DroneControlErrorEnvelope(code: "ambiguous_target", message: "Multiple targets match the selector") }
        return target
    }
}
