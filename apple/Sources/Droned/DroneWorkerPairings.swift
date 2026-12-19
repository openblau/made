import Foundation

/// In-memory state for the local approval UI. Both dictionaries use the
/// worker's connection UUID, so a retry cannot inherit an earlier grant.
struct DroneWorkerPairings {
    struct Approval {
        let controllerID: UUID
        let grants: DroneControllerPermissions?
        var progress: DronePairingProgress = .waitingForPilot
    }

    var pending: [UUID: DronePairingRequest] = [:]
    private(set) var approved: [UUID: Approval] = [:]

    var summaries: [DroneApprovalSummary] {
        pending.values.map {
            DroneApprovalSummary(requestID: $0.id, verificationCode: $0.verificationCode, isKeyChange: $0.isKeyChange)
        }.sorted { $0.requestID.uuidString < $1.requestID.uuidString }
    }

    mutating func resolve(id: UUID, accepting: Bool, grants: DroneControllerPermissions?) -> UUID? {
        guard let request = pending.removeValue(forKey: id) else { return nil }
        let controllerID = request.peerID.rawValue
        if accepting {
            approved[id] = Approval(controllerID: controllerID, grants: grants)
        }
        return controllerID
    }

    mutating func finish(id: UUID, progress: DronePairingProgress) {
        approved[id]?.progress = progress
    }

    mutating func remove(id: UUID) {
        pending.removeValue(forKey: id)
        approved.removeValue(forKey: id)
    }

    mutating func revoke(controllerID: UUID) {
        approved = approved.filter { $0.value.controllerID != controllerID }
    }
}
