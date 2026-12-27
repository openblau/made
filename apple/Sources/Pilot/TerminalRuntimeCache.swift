import Foundation
import Synchronization

/// Synchronous UI reads return a recent snapshot and schedule at most one
/// asynchronous refresh per session. A wedged tmux server cannot block view
/// rendering, directory tracking, or the main actor's activity gauge.
final class TerminalRuntimeCache<Value: Sendable>: Sendable {
    private static var capacity: Int { 512 }

    private struct Slot: Sendable {
        var key: String
        var value: Value?
        var completedAt: TimeInterval?
        var requestID: UInt64
        var referenced: Bool
    }

    private struct State: Sendable {
        static var capacity: Int { 512 }

        var indexByKey: [String: Int]
        var slots: [Slot]
        var freeSlots: [Int] = []
        var clockHand = 0
        /// Most recently inserted unreferenced slot; enables O(1) scan-resistant
        /// eviction when a burst of one-shot misses arrives against a hot set.
        var lastColdSlot: Int = -1
        var nextRequestID: UInt64 = 0

        init() {
            var map: [String: Int] = [:]
            map.reserveCapacity(Self.capacity)
            indexByKey = map
            var storage: [Slot] = []
            storage.reserveCapacity(Self.capacity)
            slots = storage
        }

        mutating func allocateRequestID() -> UInt64 {
            nextRequestID &+= 1
            if nextRequestID == 0 { nextRequestID = 1 }
            return nextRequestID
        }

        mutating func claimSlot(for key: String, requestID: UInt64) {
            if let freeIndex = freeSlots.popLast() {
                slots[freeIndex] = Slot(key: key, value: nil, completedAt: nil, requestID: requestID, referenced: false)
                indexByKey[key] = freeIndex
                lastColdSlot = freeIndex
                return
            }
            if slots.count < Self.capacity {
                let index = slots.count
                slots.append(Slot(key: key, value: nil, completedAt: nil, requestID: requestID, referenced: false))
                indexByKey[key] = index
                lastColdSlot = index
                return
            }

            let victim: Int
            if lastColdSlot >= 0, lastColdSlot < slots.count, !slots[lastColdSlot].referenced {
                victim = lastColdSlot
            } else {
                var chosen = clockHand
                while true {
                    if !slots[clockHand].referenced {
                        chosen = clockHand
                        clockHand = (clockHand + 1) % slots.count
                        break
                    }
                    slots[clockHand].referenced = false
                    clockHand = (clockHand + 1) % slots.count
                }
                victim = chosen
            }

            let evictedKey = slots[victim].key
            indexByKey.removeValue(forKey: evictedKey)
            slots[victim] = Slot(key: key, value: nil, completedAt: nil, requestID: requestID, referenced: false)
            indexByKey[key] = victim
            lastColdSlot = victim
        }
    }

    private let state = Mutex(State())
    private let load: @Sendable (String) async -> Value?
    private let clock: @Sendable () -> TimeInterval

    convenience init() { self.init(load: { _ in nil }) }

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         load: @escaping @Sendable (String) async -> Value?) {
        self.clock = clock
        self.load = load
    }

    func snapshot(for session: String, load override: (@Sendable (String) async -> Value?)? = nil) -> Value? {
        let now = clock()
        let (value, requestID): (Value?, UInt64) = state.withLock { state in
            if let index = state.indexByKey[session] {
                if !state.slots[index].referenced {
                    state.slots[index].referenced = true
                }
                let completedAt = state.slots[index].completedAt
                let age = completedAt.map { now - $0 } ?? .infinity
                let value = age <= 3 ? state.slots[index].value : nil
                if state.slots[index].requestID != 0 || age < 1 {
                    return (value, 0)
                }
                let request = state.allocateRequestID()
                state.slots[index].requestID = request
                return (value, request)
            }
            let request = state.allocateRequestID()
            state.claimSlot(for: session, requestID: request)
            return (nil, request)
        }
        if requestID != 0 {
            let load = override ?? self.load
            Task { [self] in
                let refreshed = await load(session)
                let finishedAt = clock()
                state.withLock { state in
                    guard let index = state.indexByKey[session],
                          state.slots[index].requestID == requestID else { return }
                    state.slots[index].value = refreshed
                    state.slots[index].completedAt = finishedAt
                    state.slots[index].requestID = 0
                }
            }
        }
        return value
    }

    /// Returns a recent cached value or awaits one fresh load into the cache.
    /// Intended for background warmups; synchronous UI paths use `snapshot(for:)`.
    func fetch(for session: String, maxAge: TimeInterval = 1) async -> Value? {
        let now = clock()
        let (cached, requestID): (Value?, UInt64) = state.withLock { state in
            if let index = state.indexByKey[session] {
                if !state.slots[index].referenced {
                    state.slots[index].referenced = true
                }
                let age = state.slots[index].completedAt.map { now - $0 } ?? .infinity
                if age < maxAge {
                    return (state.slots[index].value, 0)
                }
                if state.slots[index].requestID != 0 {
                    return (age <= 3 ? state.slots[index].value : nil, 0)
                }
                let request = state.allocateRequestID()
                state.slots[index].requestID = request
                return (nil, request)
            }
            let request = state.allocateRequestID()
            state.claimSlot(for: session, requestID: request)
            return (nil, request)
        }
        guard requestID != 0 else { return cached }
        let refreshed = await load(session)
        let finishedAt = clock()
        state.withLock { state in
            guard let index = state.indexByKey[session],
                  state.slots[index].requestID == requestID else { return }
            state.slots[index].value = refreshed
            state.slots[index].completedAt = finishedAt
            state.slots[index].requestID = 0
        }
        return refreshed
    }

    func invalidate(_ session: String) {
        state.withLock { state in
            guard let index = state.indexByKey.removeValue(forKey: session) else { return }
            state.slots[index] = Slot(key: "", value: nil, completedAt: nil, requestID: 0, referenced: false)
            if state.lastColdSlot == index {
                state.lastColdSlot = -1
            }
            state.freeSlots.append(index)
        }
    }
}

extension PersistentTerminalSession {
    /// Holds each tmux session's last known working state and total count so a
    /// cold runtime or viewport cache read does not reset the count to 0 while
    /// tmux refreshes asynchronously.
    struct WorkingAgentTracker: Sendable {
        static let fallbackLifetime: Duration = .seconds(30)
        private var cachedTotal: (at: ContinuousClock.Instant, count: Int)?
        private var sessionRunning: [String: (at: ContinuousClock.Instant, running: Bool)] = [:]

        mutating func count(
            runtimes: [String: PaneRuntime]?,
            now: ContinuousClock.Instant = .now,
            detect: (String, PaneRuntime) -> Bool?
        ) -> Int {
            guard let runtimes else {
                guard let cached = cachedTotal, now - cached.at < Self.fallbackLifetime else { return 0 }
                return cached.count
            }
            let liveNames = Set(runtimes.keys)
            sessionRunning = sessionRunning.filter { liveNames.contains($0.key) }
            var total = 0
            for (name, runtime) in runtimes {
                if let running = detect(name, runtime) {
                    sessionRunning[name] = (now, running)
                    if running { total += 1 }
                } else if let prior = sessionRunning[name], now - prior.at < Self.fallbackLifetime, prior.running {
                    total += 1
                }
            }
            cachedTotal = (now, total)
            return total
        }

        mutating func invalidate(sessionName: String) {
            if let removed = sessionRunning.removeValue(forKey: sessionName), removed.running,
               let cached = cachedTotal {
                cachedTotal = (cached.at, max(0, cached.count - 1))
            }
        }
    }

    private static let workingAgentTracker = Mutex(WorkingAgentTracker())

    static func invalidateWorkingAgent(sessionName: String) {
        workingAgentTracker.withLock { $0.invalidate(sessionName: sessionName) }
    }

    /// A routed command runs on its Drone, but the agent in the local
    /// shell still works here. Include sessions in other workspaces too.
    static func workingAgentCount() -> Int {
        let runtimes = runtimeCache.snapshot(for: runtimeCacheKey)
        var detected: [String: Bool] = [:]
        if let runtimes {
            detected.reserveCapacity(runtimes.count)
            for (name, runtime) in runtimes {
                guard let agent = TerminalAgent.started(under: runtime.shellPID) else {
                    detected[name] = false
                    continue
                }
                if agent.needsVisibleTerminalContentsForActivity {
                    guard let contents = visibleContents(sessionName: name) else { continue }
                    detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: contents) == .running
                } else {
                    detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: nil) == .running
                }
            }
        }
        return workingAgentTracker.withLock { tracker in
            tracker.count(runtimes: runtimes) { name, _ in detected[name] }
        }
    }

    /// Refreshes tmux runtimes and active-agent viewports off the UI hot path so
    /// `workingAgentCount()` is already warm when the Run On menu opens.
    static func refreshWorkingAgentCount() async {
        guard isAvailable else { return }
        guard let runtimes = await runtimeCache.fetch(for: runtimeCacheKey, maxAge: 2) else { return }
        var detected: [String: Bool] = [:]
        detected.reserveCapacity(runtimes.count)
        for (name, runtime) in runtimes {
            guard !Task.isCancelled else { return }
            guard let agent = TerminalAgent.started(under: runtime.shellPID) else {
                detected[name] = false
                continue
            }
            if agent.needsVisibleTerminalContentsForActivity {
                guard let contents = await contentsCache.fetch(for: name, maxAge: 2) else { continue }
                detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: contents) == .running
            } else {
                detected[name] = agent.activity(cursorVisible: runtime.cursorVisible, visibleTerminalContents: nil) == .running
            }
        }
        workingAgentTracker.withLock { tracker in
            _ = tracker.count(runtimes: runtimes) { name, _ in detected[name] }
        }
    }
}
