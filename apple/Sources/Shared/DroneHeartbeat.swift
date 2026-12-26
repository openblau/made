import Foundation

/// The Drone's machine status, sent every `heartbeatIntervalSeconds`.
struct DroneHeartbeatBody: Codable, Equatable, Sendable {
    let status: DroneMachineStatus
    let activeJobId: String?
    /// How much of the Drone's CPU was in use since its last heartbeat, 0–100.
    /// Drones before 0.0.9 leave it out.
    let cpuPercent: Int?

    enum CodingKeys: String, CodingKey {
        case status
        case activeJobId = "active_job_id"
        case cpuPercent = "cpu_percent"
    }

    init(status: DroneMachineStatus, activeJobId: String? = nil, cpuPercent: Int? = nil) {
        self.status = status
        self.activeJobId = activeJobId
        self.cpuPercent = cpuPercent
    }

    func validate() throws {
        if status == .idle, activeJobId != nil {
            throw DroneProtocolError.malformedMessage
        }
        if let cpuPercent, !(0 ... 100).contains(cpuPercent) {
            throw DroneProtocolError.malformedMessage
        }
        if let activeJobId {
            guard (1 ... 128).contains(activeJobId.utf8.count),
                  !activeJobId.utf8.contains(0),
                  activeJobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
            else { throw DroneProtocolError.invalidIdentifier }
        }
    }
}
