import Foundation
import Testing

struct DroneControlV2Tests {
    @Test func captureFollowUsesStreamingFraming() throws {
        func request(stream: Bool, follow: Bool) -> DroneJSON {
            .object(["version": .integer(2), "id": .integer(1), "method": .string("terminal.capture"),
                     "stream": .bool(stream), "params": .object(["target": .string("term:abcd"), "follow": .bool(follow)])])
        }
        _ = try DroneControlV2.request(request(stream: true, follow: true))
        _ = try DroneControlV2.request(request(stream: false, follow: false))
        #expect(throws: DroneControlErrorEnvelope.self) { try DroneControlV2.request(request(stream: true, follow: false)) }
    }

    @Test func registryRejectsUnknownNamesAndProperties() throws {
        let request: DroneJSON = .object(["version": .integer(2), "id": .string("req"), "method": .string("machine.stats")])
        do {
            _ = try DroneControlV2.request(request)
            Issue.record("Unknown method was accepted")
        } catch let error as DroneControlErrorEnvelope {
            #expect(error.didYouMean == "machine.status")
        }
        #expect(throws: DroneControlErrorEnvelope.self) {
            try DroneControlSchemaRegistry.validate("machine.resume", params: ["force": .bool(true)])
        }
    }

    @Test func snapshotPrecedesChangesAndFiltersControllers() async throws {
        let bus = DroneEventBus()
        let owner = UUID()
        await bus.publish("session.changed", target: "term:a", owner: owner, payload: .string("created"))
        let sub = try await bus.subscribe(topics: ["session.*"], target: nil, controller: owner)
        #expect(sub.snapshot.map(\.seq) == [sub.snapshotSeq])
        await bus.publish("session.changed", target: "term:b", owner: UUID(), payload: .string("foreign"))
        await bus.publish("session.changed", target: "term:a", owner: owner, payload: .string("closed"))
        let event = try await bus.next(sub.id)
        #expect(event.seq > sub.snapshotSeq && event.target == "term:a" && event.payload == .string("closed"))
        await bus.unsubscribe(sub.id)
    }

    @Test func stalledSubscriberIsDisconnectedWithReason() async throws {
        let bus = DroneEventBus(maximumQueuedBytes: 128)
        let sub = try await bus.subscribe(topics: [], target: nil)
        await bus.publish("machine.changed", payload: .string("changed"))
        do {
            _ = try await bus.next(sub.id)
            Issue.record("Unbounded event queue")
        } catch let error as DroneControlErrorEnvelope {
            #expect(error.code == "backpressure_disconnect")
        }
    }
}
