import AppKit
import Foundation
import os
@testable import Pilot
import Testing

@MainActor
@Suite("DroneTransferCenter & Cancel UI")
struct DroneTransferCenterTests {
    @Test func keyedByTransferAndDroneIDSetsSurviveConcurrentTransfersAndRenames() {
        let center = DroneTransferCenter()
        let droneA = UUID()
        let droneB = UUID()
        let first = DroneTransferCenter.ID(droneID: droneA)
        let second = DroneTransferCenter.ID(droneID: droneA)
        let other = DroneTransferCenter.ID(droneID: droneB)

        center.begin(first, kind: .project, root: "/work/app", total: 10_000) {}
        center.begin(second, kind: .upload, root: "/work/app", total: 20_000) {}
        center.begin(other, kind: .copy, root: "/work/other", total: 5_000) {}

        #expect(center.active.count == 3)
        #expect(center.activeCount(droneID: droneA, folder: "/work/app/sub") == 2)
        #expect(center.activeCount(droneID: droneB, folder: "/work/other") == 1)
        #expect(center.entry(droneID: droneA, folder: "/work/app/sub")?.id == second)
        #expect(center.progress(droneID: droneB, folder: "/work/app") == nil)

        center.finish(second)
        #expect(center.entry(droneID: droneA, folder: "/work/app")?.id == first)
        center.finish(first)
        center.finish(other)
        #expect(center.active.isEmpty)
    }

    @Test func smoothEWMASpeedAndETAAfter500MillisecondsAndImmediateTotalUpdate() {
        let center = DroneTransferCenter()
        let droneID = UUID()
        let id = DroneTransferCenter.ID(droneID: droneID)
        center.begin(id, kind: .sync, root: "/work/app", total: 0) {}
        let start = center.active[id]!.progress.started

        // Initial total transition updates immediately even before the 100ms throttle window.
        center.update(id, sent: 0, total: 10_000_000, at: start + .milliseconds(10))
        #expect(center.active[id]?.progress.total == 10_000_000)
        #expect(center.active[id]?.progress.speed(at: start + .milliseconds(200)) == nil)

        // Feed smooth progress across 1 second; speed and ETA appear after 500ms.
        center.update(id, sent: 2_000_000, total: 10_000_000, at: start + .milliseconds(600))
        let mid = center.active[id]!.progress
        #expect(mid.percent == 20)
        let speed = mid.speed(at: start + .milliseconds(600))
        #expect(speed != nil && speed! > 0)
        let summary = mid.summary(at: start + .milliseconds(600))
        #expect(summary.contains("20% of 10 MB"))
        #expect(summary.contains("/s"))
        #expect(summary.contains("left"))

        // Small KB/B summaries format cleanly without rounding down to 0 MB.
        let small = DroneCopyProgress(sent: 512, total: 2_048, started: start)
        #expect(small.summary(at: start).contains("25% of 2 KB"))
    }

    @Test func cooperativeCancelCancelsTrackedTaskAndCleansUpActiveEntry() async {
        let center = DroneTransferCenter()
        let id = DroneTransferCenter.ID(droneID: UUID())
        let observedCancellation = OSAllocatedUnfairLock(initialState: false)

        let run = Task {
            try await center.track(id: id, kind: .copy, root: "/work/app", total: 1_000) { report in
                report(100, 1_000)
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    observedCancellation.withLock { $0 = true }
                    throw CancellationError()
                }
            }
        }

        for _ in 0 ..< 100 where center.active[id] == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(center.active[id] != nil)
        center.cancel(id)

        do {
            try await run.value
            Issue.record("Expected tracked transfer to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(observedCancellation.withLock { $0 })
        #expect(center.active[id] == nil)
    }

    @Test func runTargetPickerShowsAndInvokesCancelTransferRow() {
        let droneID = UUID()
        let transferID = DroneTransferCenter.ID(droneID: droneID)
        let center = DroneTransferCenter()
        center.begin(transferID, kind: .project, root: "/work/app", total: 1_000_000) {}
        var cancelledID: DroneTransferCenter.ID?

        let picker = DroneRunTargetPicker(
            content: { DroneRunTargetList(sections: []) },
            activeTransfer: { center.entry(droneID: droneID, folder: "/work/app") },
            onPick: { _ in },
            onAdd: {},
            onCancelTransfer: { cancelledID = $0 }
        )
        _ = picker.view
        #expect(!picker.cancelTransferRow.isHidden)
        picker.cancelTransferRow.activate()
        #expect(cancelledID == transferID)

        center.finish(transferID)
        picker.refresh()
        #expect(picker.cancelTransferRow.isHidden)
    }
}
