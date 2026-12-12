import Foundation
import Testing

struct DroneMenuTests {
    private func response(paired: Bool = true) -> DroneControlResponse {
        DroneControlResponse(
            version: DroneVersion.control, workerVersion: DroneVersion.marketing,
            protocolVersion: DroneVersion.protocolVersion, paired: paired,
            processIdentifier: 123, executionEnabled: true,
            workerHealth: DroneWorkerHealthSnapshot(listenerReady: true, paired: paired, storageHealthy: true)
        )
    }

    private func status(_ response: DroneControlResponse) -> DroneMenuStatus {
        DroneMenuStatus(phase: DroneMenuStatus.phase(for: response), response: response)
    }

    @Test func pairingIsDistinctFromAnActiveConnection() {
        var current = response(paired: false)
        #expect(status(current).phase == .listening)
        current = response()
        #expect(status(current).phase == .waiting)
        current.controllers = [UUID()]
        #expect(status(current).phase == .connected)
        #expect(status(current).glyph == .ready)
        current.approvals = [.init(requestID: UUID(), verificationCode: "123456", isKeyChange: true)]
        #expect(status(current).glyph == .pairing)
    }

    @Test func activityOnlySweepsWhileWorking() throws {
        var current = response()
        current.controllers = [UUID()]
        // An older worker can omit activity and machine state.
        let previous = try DroneControlCodec.decodeResponse(DroneControlCodec.encode(current))
        #expect(previous.activity == nil)
        #expect(status(previous).glyph == .ready)
        current.activity = .init(runningJobs: 0, liveTerminals: 3, attachedTerminals: 1, recentOutput: false)
        #expect(status(current).glyph == .ready)
        current.activity = .init(runningJobs: 0, liveTerminals: 3, attachedTerminals: 1, recentOutput: true)
        #expect(status(current).glyph == .sweeping)
        current.activity = .init(runningJobs: 2, liveTerminals: 0, attachedTerminals: 0, recentOutput: false)
        let decoded = try DroneControlCodec.decodeResponse(DroneControlCodec.encode(current))
        #expect(decoded.activity == current.activity)
        #expect(status(decoded).phase == .working)
        current.activity = nil
        current.machineStatus = .syncing
        #expect(status(current).phase == .syncing)
        #expect(status(current).glyph == .sweeping)
        current.drainRequested = true
        current.machineStatus = .busy
        #expect(status(current).glyph == .sweeping)
        current.machineStatus = .draining
        #expect(status(current).phase == .draining)
        #expect(status(current).glyph != .sweeping)
    }

    @Test func unhealthyWorkersCannotShowApprovalActionsOrBusyState() {
        var current = DroneControlResponse(
            paths: DronePaths(workspaceOverride: URL(fileURLWithPath: "/tmp")),
            workerHealth: .init(listenerReady: true, paired: true, storageHealthy: false)
        )
        current.machineStatus = .busy
        current.approvals = [.init(requestID: UUID(), verificationCode: "123456", isKeyChange: false)]
        #expect(status(current).phase == .unhealthy)
        #expect(status(current).glyph == .attention)
        #expect(status(current).approvals.isEmpty)
    }

    @Test func openingAnUnconfiguredWorkerDoesNotInstallIt() async {
        let root = URL(fileURLWithPath: "/tmp/menu-\(UUID().uuidString)")
        let worker = DroneLocalWorker(paths: DronePaths(environment: ["BLAU_DRONE_ROOT": root.path]))
        let initial = await worker.read()
        #expect(initial.phase == .setup)
        #expect(!initial.installed)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
