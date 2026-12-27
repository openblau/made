import CryptoKit
import Foundation

/// A retried final frame must observe the original commit, including workspace registration and harvest cleanup.
actor DroneSyncCommitReceipts {
    private struct Key: Hashable {
        let controllerID: UUID
        let workspaceID: UUID
        let transferID: UUID
        let idempotencyKey: String
    }

    private struct Entry {
        let fingerprint: Data
        let commit: Task<DroneWorkspaceSyncResponse, Error>
    }

    private let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var completed: [Key] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func commit(_ request: DroneToolSyncRequest, context: DroneToolRequestContext,
                perform: @escaping @Sendable () async throws -> DroneWorkspaceSyncResponse) async throws -> DroneWorkspaceSyncResponse {
        try DroneToolValidation.validate(sync: request)
        guard let transferID = request.transferId else { throw DroneProtocolError.invalidIdentifier }
        let key = Key(controllerID: context.lease.controllerID, workspaceID: context.lease.workspaceID,
                      transferID: transferID, idempotencyKey: context.idempotencyKey)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = Data(SHA256.hash(data: try encoder.encode(request)))
        if let existing = entries[key] {
            guard existing.fingerprint == fingerprint else { throw DroneProtocolError.idempotencyConflict }
            return try await existing.commit.value
        }
        if entries.count >= capacity {
            guard let oldest = completed.first else { throw DroneProtocolError.resourceLimit }
            entries.removeValue(forKey: oldest)
            completed.removeFirst()
        }
        let task = Task { try await perform() }
        entries[key] = Entry(fingerprint: fingerprint, commit: task)
        do {
            let response = try await task.value
            completed.append(key)
            return response
        } catch {
            entries.removeValue(forKey: key)
            throw error
        }
    }
}
