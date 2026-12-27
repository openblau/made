import Foundation

actor DroneEventBus {
    struct Event: Codable, Sendable {
        let seq: Int64
        let revision: Int64
        let topic: String
        let target: String?
        let payload: DroneJSON
    }

    struct Subscription: Sendable {
        let id: UUID
        let snapshotSeq: Int64
        let revision: Int64
        let snapshot: [Event]
    }

    private struct Queued {
        let event: Event
        let size: Int
    }
    private struct Subscriber {
        let topics: Set<String>
        let target: String?
        let controller: UUID?
        var queued: [Queued] = []
        var head = 0
        var bytes = 0
        var waiter: CheckedContinuation<Event, Error>?
        var terminalError: DroneControlErrorEnvelope?
    }

    static let topics = ["machine.changed", "machine.restarting", "machine.draining", "machine.resumed", "pairing.changed", "controller.changed",
                         "session.changed", "session.status", "ports_changed", "job.changed", "harvest.ready", "tool_lease.issued", "config.reloaded", "host.telemetry"]
    static let wildcards = ["machine.*", "pairing.*", "controller.*", "session.*", "job.*"]
    private var subscribers: [UUID: Subscriber] = [:]
    private var latest: [String: (owner: UUID?, event: Event)] = [:]
    private(set) var seq: Int64 = 0
    private(set) var revision: Int64 = 0
    private let maximumQueuedBytes: Int

    init(maximumQueuedBytes: Int = 8 * 1_024 * 1_024) { self.maximumQueuedBytes = maximumQueuedBytes }

    func subscribe(topics: [String], target: String?, controller: UUID? = nil) throws -> Subscription {
        let supported = Self.topics + Self.wildcards
        if let unknown = topics.first(where: { !supported.contains($0) }) {
            throw DroneControlErrorEnvelope.unknown(unknown, candidates: supported, code: "unknown_topic")
        }
        guard subscribers.count < 128, topics.count <= supported.count, (target?.utf8.count ?? 0) <= 256 else {
            throw DroneControlErrorEnvelope(code: "resource_limit", message: "Subscription limit reached", retryable: true)
        }
        let id = UUID()
        let subscriber = Subscriber(topics: Set(topics), target: target, controller: controller)
        subscribers[id] = subscriber
        let snapshot = latest.values.compactMap { matches(subscriber, event: $0.event, owner: $0.owner) ? $0.event : nil }.sorted { $0.seq < $1.seq }
        return Subscription(id: id, snapshotSeq: seq, revision: revision, snapshot: snapshot)
    }

    func publish(_ topic: String, target: String? = nil, owner: UUID? = nil, payload: DroneJSON) {
        guard Self.topics.contains(topic), let size = try? JSONEncoder().encode(payload).count, size <= 65_536 else { return }
        seq += 1
        revision += 1
        let event = Event(seq: seq, revision: revision, topic: topic, target: target, payload: payload)
        let key = (owner?.uuidString ?? "") + "/" + topic + "/" + (target ?? "")
        if latest.count >= 256, latest[key] == nil, let oldest = latest.min(by: { $0.value.event.seq < $1.value.event.seq })?.key { latest[oldest] = nil }
        latest[key] = (owner, event)
        for id in Array(subscribers.keys) {
            guard var subscriber = subscribers.removeValue(forKey: id) else { continue }
            if subscriber.terminalError == nil, matches(subscriber, event: event, owner: owner) {
                if let waiter = subscriber.waiter {
                    subscriber.waiter = nil
                    waiter.resume(returning: event)
                } else {
                    let eventSize = size + topic.utf8.count + (target?.utf8.count ?? 0) + 128
                    if subscriber.bytes > maximumQueuedBytes - eventSize {
                        subscriber.queued.removeAll()
                        subscriber.head = 0
                        subscriber.bytes = 0
                        subscriber.terminalError = DroneControlErrorEnvelope(code: "backpressure_disconnect", message: "Subscriber exceeded its queue limit")
                    } else {
                        subscriber.queued.append(Queued(event: event, size: eventSize))
                        subscriber.bytes += eventSize
                    }
                }
            }
            subscribers[id] = subscriber
        }
    }

    func next(_ id: UUID) async throws -> Event {
        try Task.checkCancellation()
        guard var subscriber = subscribers.removeValue(forKey: id) else { throw CancellationError() }
        if let error = subscriber.terminalError { throw error }
        if subscriber.head < subscriber.queued.count {
            let item = subscriber.queued[subscriber.head]
            subscriber.head += 1
            subscriber.bytes -= item.size
            if subscriber.head >= 256 || subscriber.head == subscriber.queued.count {
                subscriber.queued.removeFirst(subscriber.head)
                subscriber.head = 0
            }
            subscribers[id] = subscriber
            return item.event
        }
        subscribers[id] = subscriber
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard subscribers[id]?.waiter == nil, subscribers[id] != nil else { continuation.resume(throwing: CancellationError()); return }
                subscribers[id]?.waiter = continuation
            }
        } onCancel: { Task { await self.unsubscribe(id) } }
    }

    func unsubscribe(_ id: UUID) { subscribers.removeValue(forKey: id)?.waiter?.resume(throwing: CancellationError()) }

    private func matches(_ subscriber: Subscriber, event: Event, owner: UUID?) -> Bool {
        guard subscriber.controller == nil || subscriber.controller == owner,
              subscriber.target == nil || subscriber.target == event.target else { return false }
        let group = event.topic.split(separator: ".").first.map { String($0) + ".*" } ?? ""
        return subscriber.topics.isEmpty || subscriber.topics.contains(event.topic) || subscriber.topics.contains(group)
    }
}
