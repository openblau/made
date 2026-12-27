import Foundation

/// Unified, Swift 6 actor-isolated push event bus backing local Control API v2
/// NDJSON subscriptions (`events.subscribe`) and controller-scoped Noise IK
/// wire subscriptions (`events.v1`).
///
/// Guarantees:
/// - Subscribe-Before-Snapshot (`snapshot_seq`, strictly monotonic `seq` & `revision`)
/// - Validated topic filters with Levenshtein `did_you_mean`
/// - Hard 8 MiB slow-consumer disconnect (`backpressure_disconnect`) isolated per subscriber
/// - Strict scope separation: local-only events never cross onto controller-scoped wire streams
actor DroneEventBus {
    enum Scope: Equatable, Sendable {
        case local
        case controller(UUID)
    }

    enum StreamItem: Sendable {
        case snapshot(seq: UInt64, revision: UInt64, payload: DroneControlJSON)
        case event(DroneEvent, encodedBytes: Int)
        case backpressureDisconnect(queuedBytes: Int, limitBytes: Int)
    }

    struct Subscription: Sendable {
        let id: UUID
        let snapshotSeq: UInt64
        let revision: UInt64
        let stream: AsyncStream<StreamItem>
    }

    private struct Subscriber {
        let id: UUID
        let topics: [String]
        let targetID: String?
        let scope: Scope
        let maxQueuedBytes: Int
        var isBufferingSnapshot: Bool
        var queue: [StreamItem]
        var queueHead: Int
        var queuedBytes: Int
        var waiter: CheckedContinuation<StreamItem?, Never>?
        var finished: Bool
    }

    private var nextSeq: UInt64 = 0
    private var revision: UInt64 = 0
    private var history: [DroneEvent] = []
    private var subscribers: [UUID: Subscriber] = [:]
    private var disconnectedDeliveries: [UUID: StreamItem] = [:]
    private let maxHistoryCount: Int

    init(maxHistoryCount: Int = DroneControlV2Limits.maxEventHistoryCount) {
        self.maxHistoryCount = max(16, maxHistoryCount)
    }

    var currentSequence: UInt64 { nextSeq }
    var currentRevision: UInt64 { revision }
    var subscriberCount: Int { subscribers.count }

    /// Publishes an immutable `DroneEvent`, incrementing `seq` (and `revision` on
    /// state mutations), retaining bounded history, and fanning out to matching
    /// subscribers while isolating slow consumers at the 8 MiB ceiling.
    @discardableResult
    func publish(
        topic: String,
        targetID: String? = nil,
        controllerID: UUID? = nil,
        localOnly: Bool = false,
        mutatesState: Bool = true,
        payload: [String: DroneControlJSON] = [:],
        timestamp: Date = Date()
    ) -> DroneEvent {
        nextSeq &+= 1
        if mutatesState {
            revision &+= 1
        }
        let effectiveLocalOnly = localOnly || DroneEventTopicValidator.isLocalOnlyTopic(topic)
        let event = DroneEvent(
            seq: nextSeq,
            revision: revision,
            topic: topic,
            timestamp: timestamp,
            targetID: targetID,
            controllerID: controllerID,
            localOnly: effectiveLocalOnly,
            payload: payload
        )
        history.append(event)
        if history.count > maxHistoryCount {
            history.removeFirst(history.count - maxHistoryCount)
        }

        let encodedBytes = Self.estimateEncodedBytes(for: event)
        for id in Array(subscribers.keys) {
            guard var subscriber = subscribers[id], !subscriber.finished else { continue }
            guard Self.matches(event: event, subscriber: subscriber) else { continue }

            // Direct handoff when an active waiter is already waiting and nothing is queued.
            if !subscriber.isBufferingSnapshot,
               subscriber.queueHead >= subscriber.queue.count,
               let waiter = subscriber.waiter {
                subscriber.waiter = nil
                subscribers[id] = subscriber
                waiter.resume(returning: .event(event, encodedBytes: encodedBytes))
                continue
            }

            let nextQueued = subscriber.queuedBytes + encodedBytes
            if nextQueued > subscriber.maxQueuedBytes {
                evictSlowSubscriber(id: id, queuedBytes: nextQueued, limitBytes: subscriber.maxQueuedBytes)
                continue
            }

            subscriber.queue.append(.event(event, encodedBytes: encodedBytes))
            subscriber.queuedBytes = nextQueued
            subscribers[id] = subscriber
        }
        return event
    }

    /// Registers a subscriber BEFORE running `snapshotBuilder` (Subscribe-Before-Snapshot),
    /// ensuring zero missed events across async snapshot capture and strictly monotonic
    /// `seq > snapshot_seq` delivery after the initial snapshot.
    func subscribe(
        topics: [String] = ["*"],
        targetID: String? = nil,
        scope: Scope = .local,
        includeSnapshot: Bool = true,
        sinceSeq: UInt64? = nil,
        maxQueuedBytes: Int = DroneControlV2Limits.eventBusMaxSubscriberBytes,
        snapshotBuilder: () async -> DroneControlJSON = { .object([:]) }
    ) async throws -> Subscription {
        let validatedTopics = try DroneEventTopicValidator.validate(
            topics,
            allowLocalOnly: scope == .local
        )
        let id = UUID()
        let preSnapshotSeq = nextSeq
        let preSnapshotRev = revision

        // Step 1: Synchronously register BEFORE awaiting snapshotBuilder.
        subscribers[id] = Subscriber(
            id: id,
            topics: validatedTopics,
            targetID: targetID,
            scope: scope,
            maxQueuedBytes: max(1, maxQueuedBytes),
            isBufferingSnapshot: true,
            queue: [],
            queueHead: 0,
            queuedBytes: 0,
            waiter: nil,
            finished: false
        )

        // Step 2: Build snapshot asynchronously while any live events buffer in `queue`.
        let snapshotPayload: DroneControlJSON = if includeSnapshot {
            await snapshotBuilder()
        } else {
            .object([:])
        }

        // Step 3: Back on the actor, stitch snapshot + buffered strictly newer events.
        if var subscriber = subscribers[id] {
            let buffered = subscriber.queue
            subscriber.queue = []
            subscriber.queueHead = 0
            subscriber.queuedBytes = 0
            subscriber.isBufferingSnapshot = false

            var floorSeq = preSnapshotSeq
            var overflowed = false

            if includeSnapshot {
                subscriber.queue.append(.snapshot(
                    seq: preSnapshotSeq,
                    revision: preSnapshotRev,
                    payload: snapshotPayload
                ))
            } else if let sinceSeq {
                floorSeq = sinceSeq
                for past in history where past.seq > sinceSeq && Self.matches(event: past, subscriber: subscriber) {
                    let bytes = Self.estimateEncodedBytes(for: past)
                    let nextQueued = subscriber.queuedBytes + bytes
                    if nextQueued > subscriber.maxQueuedBytes {
                        evictSlowSubscriber(id: id, queuedBytes: nextQueued, limitBytes: subscriber.maxQueuedBytes)
                        overflowed = true
                        break
                    }
                    subscriber.queue.append(.event(past, encodedBytes: bytes))
                    subscriber.queuedBytes = nextQueued
                    floorSeq = max(floorSeq, past.seq)
                }
            }

            if !overflowed {
                for item in buffered {
                    guard case .event(let event, let bytes) = item, event.seq > floorSeq else {
                        continue
                    }
                    let nextQueued = subscriber.queuedBytes + bytes
                    if nextQueued > subscriber.maxQueuedBytes {
                        evictSlowSubscriber(id: id, queuedBytes: nextQueued, limitBytes: subscriber.maxQueuedBytes)
                        overflowed = true
                        break
                    }
                    subscriber.queue.append(item)
                    subscriber.queuedBytes = nextQueued
                    floorSeq = max(floorSeq, event.seq)
                }
            }

            if !overflowed {
                subscribers[id] = subscriber
            }
        }

        let stream = AsyncStream<StreamItem>(
            unfolding: { [weak self] in
                guard let self else { return nil }
                return await self.nextItem(for: id)
            },
            onCancel: { [weak self] in
                Task { await self?.unsubscribe(id) }
            }
        )

        return Subscription(
            id: id,
            snapshotSeq: preSnapshotSeq,
            revision: preSnapshotRev,
            stream: stream
        )
    }

    func unsubscribe(_ id: UUID) {
        disconnectedDeliveries.removeValue(forKey: id)
        if let removed = subscribers.removeValue(forKey: id) {
            removed.waiter?.resume(returning: nil)
        }
    }

    func stopAll() {
        disconnectedDeliveries.removeAll()
        let all = Array(subscribers.values)
        subscribers.removeAll()
        for subscriber in all {
            subscriber.waiter?.resume(returning: nil)
        }
    }

    // MARK: - Pull-Based Consumer Dequeue

    private func nextItem(for id: UUID) async -> StreamItem? {
        if let terminal = disconnectedDeliveries.removeValue(forKey: id) {
            return terminal
        }
        guard var subscriber = subscribers[id] else {
            return nil
        }
        if subscriber.queueHead < subscriber.queue.count {
            let item = subscriber.queue[subscriber.queueHead]
            subscriber.queueHead += 1
            if case .event(_, let bytes) = item {
                subscriber.queuedBytes = max(0, subscriber.queuedBytes - bytes)
            }
            if subscriber.queueHead >= 64 && subscriber.queueHead * 2 >= subscriber.queue.count {
                subscriber.queue.removeFirst(subscriber.queueHead)
                subscriber.queueHead = 0
            } else if subscriber.queueHead >= subscriber.queue.count {
                subscriber.queue.removeAll(keepingCapacity: true)
                subscriber.queueHead = 0
            }
            subscribers[id] = subscriber
            return item
        }
        if subscriber.finished {
            subscribers.removeValue(forKey: id)
            return nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<StreamItem?, Never>) in
                if let terminal = disconnectedDeliveries.removeValue(forKey: id) {
                    continuation.resume(returning: terminal)
                    return
                }
                guard !Task.isCancelled, var current = subscribers[id], !current.finished else {
                    continuation.resume(returning: nil)
                    return
                }
                if current.queueHead < current.queue.count {
                    let item = current.queue[current.queueHead]
                    current.queueHead += 1
                    if case .event(_, let bytes) = item {
                        current.queuedBytes = max(0, current.queuedBytes - bytes)
                    }
                    subscribers[id] = current
                    continuation.resume(returning: item)
                    return
                }
                current.waiter?.resume(returning: nil)
                current.waiter = continuation
                subscribers[id] = current
            }
        } onCancel: {
            Task { await self.unsubscribe(id) }
        }
    }

    private func evictSlowSubscriber(id: UUID, queuedBytes: Int, limitBytes: Int) {
        guard let removed = subscribers.removeValue(forKey: id) else { return }
        let notice = StreamItem.backpressureDisconnect(
            queuedBytes: queuedBytes,
            limitBytes: limitBytes
        )
        if let waiter = removed.waiter {
            waiter.resume(returning: notice)
        } else {
            disconnectedDeliveries[id] = notice
        }
    }

    private static func matches(event: DroneEvent, subscriber: Subscriber) -> Bool {
        if let targetFilter = subscriber.targetID, event.targetID != targetFilter {
            return false
        }
        switch subscriber.scope {
        case .local:
            break
        case .controller(let controllerID):
            if event.localOnly { return false }
            if let eventOwner = event.controllerID, eventOwner != controllerID {
                return false
            }
        }
        return DroneEventTopicValidator.matches(topic: event.topic, filters: subscriber.topics)
    }

    private static func estimateEncodedBytes(for event: DroneEvent) -> Int {
        if let data = try? DroneControlV2Codec.encodeLine(event.toPublicJSON()) {
            return data.count
        }
        return 256
    }
}
