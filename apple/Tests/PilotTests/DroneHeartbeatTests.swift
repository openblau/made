import Foundation
import Testing
@testable import Pilot

@Suite("Drone heartbeats")
struct DroneHeartbeatTests {
    private func decode(_ json: String) throws -> DroneHeartbeatBody {
        try JSONDecoder().decode(DroneHeartbeatBody.self, from: Data(json.utf8))
    }

    @Test("CPU use is optional, so Drones and Pilots of either age understand each other")
    func cpuIsOptional() throws {
        #expect(try decode(#"{"status":"idle"}"#) == DroneHeartbeatBody(status: .idle))
        let busy = try decode(#"{"status":"busy","active_job_id":"job-1","cpu_percent":40}"#)
        #expect(busy.cpuPercent == 40)
        try busy.validate()
        // Without a reading, the message is exactly what older Pilots expect.
        let old = String(decoding: try JSONEncoder().encode(DroneHeartbeatBody(status: .idle)), as: UTF8.self)
        #expect(old == #"{"status":"idle"}"#)
    }

    @Test("A CPU reading outside 0–100 is refused", arguments: [-1, 101, Int.max])
    func cpuIsBounded(_ value: Int) {
        #expect(throws: DroneProtocolError.self) { try DroneHeartbeatBody(status: .idle, cpuPercent: value).validate() }
    }
}
