import Darwin
import Foundation
import Network
import Synchronization
#if os(iOS)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

// MARK: - Clock & Virtual Time

extension Duration {
    var peerSupervisorNanoseconds: Int64 {
        let (seconds, attoseconds) = components
        let secNanos = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if secNanos.overflow { return seconds >= 0 ? Int64.max : Int64.min }
        let total = secNanos.partialValue.addingReportingOverflow(attoseconds / 1_000_000_000)
        return total.overflow ? (seconds >= 0 ? Int64.max : Int64.min) : total.partialValue
    }
}

struct PeerSupervisorInstant: Comparable, Hashable, Sendable {
    let nanoseconds: Int64
    static let zero = PeerSupervisorInstant(nanoseconds: 0)
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.nanoseconds < rhs.nanoseconds }

    func advanced(by duration: Duration) -> Self {
        let delta = duration.peerSupervisorNanoseconds
        let (value, overflow) = nanoseconds.addingReportingOverflow(delta)
        return Self(nanoseconds: overflow ? (delta >= 0 ? Int64.max : Int64.min) : value)
    }

    func duration(to other: Self) -> Duration {
        let (delta, overflow) = other.nanoseconds.subtractingReportingOverflow(nanoseconds)
        return .nanoseconds(overflow ? (other.nanoseconds >= nanoseconds ? Int64.max : Int64.min) : delta)
    }
}

protocol PeerSupervisorClock: Sendable {
    func now() -> PeerSupervisorInstant
    func sleep(for duration: Duration) async throws
}

final class ContinuousPeerSupervisorClock: PeerSupervisorClock {
    private let origin: ContinuousClock.Instant
    init(origin: ContinuousClock.Instant = .now) { self.origin = origin }

    func now() -> PeerSupervisorInstant {
        PeerSupervisorInstant(nanoseconds: origin.duration(to: .now).peerSupervisorNanoseconds)
    }

    func sleep(for duration: Duration) async throws {
        guard duration > .zero else { try Task.checkCancellation(); return }
        try await Task.sleep(for: duration)
    }
}

/// Deterministic virtual clock for unit tests. `advance(by:)` steps chronologically
/// through due timer deadlines, yielding between steps so async tasks register
/// follow-up timers at exact virtual timestamps.
final class VirtualPeerSupervisorClock: PeerSupervisorClock {
    private struct Waiter {
        let id: UInt64
        let deadline: Int64
        let continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var currentNanos: Int64
        var nextWaiterID: UInt64 = 1
        var waiters: [Waiter] = []
    }

    private let state: Mutex<State>
    init(initialNanoseconds: Int64 = 0) { state = Mutex(State(currentNanos: initialNanoseconds)) }
    func now() -> PeerSupervisorInstant { state.withLock { PeerSupervisorInstant(nanoseconds: $0.currentNanos) } }
    var pendingSleeperCount: Int { state.withLock { $0.waiters.count } }

    func sleep(for duration: Duration) async throws {
        let delta = duration.peerSupervisorNanoseconds
        guard delta > 0 else { try Task.checkCancellation(); return }
        let waiterID: UInt64 = state.withLock { current in
            let id = current.nextWaiterID; current.nextWaiterID &+= 1; return id
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { current in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    let (deadline, overflow) = current.currentNanos.addingReportingOverflow(delta)
                    let clamped = overflow ? Int64.max : deadline
                    if clamped <= current.currentNanos { return .success(()) }
                    current.waiters.append(Waiter(id: waiterID, deadline: clamped, continuation: continuation))
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = state.withLock { current in
                current.waiters.firstIndex(where: { $0.id == waiterID }).map { current.waiters.remove(at: $0).continuation }
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration, yieldPasses: Int = 12) async {
        let delta = max(0, duration.peerSupervisorNanoseconds)
        let target: Int64 = state.withLock { current in
            let (value, overflow) = current.currentNanos.addingReportingOverflow(delta)
            return overflow ? Int64.max : value
        }
        await settle(passes: yieldPasses)
        var steps = 0
        while steps < 10_000 {
            steps += 1
            let ready: [CheckedContinuation<Void, any Error>] = state.withLock { current in
                guard let nextDeadline = current.waiters.map(\.deadline).min(), nextDeadline <= target else {
                    current.currentNanos = max(current.currentNanos, target)
                    return []
                }
                current.currentNanos = max(current.currentNanos, nextDeadline)
                let due = current.waiters.filter { $0.deadline <= current.currentNanos }
                current.waiters.removeAll { $0.deadline <= current.currentNanos }
                return due.map(\.continuation)
            }
            if ready.isEmpty { break }
            for continuation in ready { continuation.resume() }
            await settle(passes: yieldPasses)
        }
        await settle(passes: yieldPasses)
    }

    func waitForSleepers(atLeast count: Int = 1, timeout: Duration = .seconds(2)) async {
        let deadline = ContinuousClock.now + timeout
        while pendingSleeperCount < count && ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func settle(passes: Int = 8) async {
        for _ in 0 ..< max(1, passes) { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
        for _ in 0 ..< max(1, passes) { await Task.yield() }
    }
}

// MARK: - Route Priority & Persistence

enum PeerRouteKind: Int, Codable, Comparable, CaseIterable, Hashable, Sendable {
    case loopback = 0
    case lan = 1
    case tailnet = 2
    case directPublic = 3
    case tunnel = 4
    case relay = 5

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    var isNearby: Bool { self == .loopback || self == .lan }

    static func classifyHost(_ rawHost: String, isTailscale: Bool = false) -> Self {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return .directPublic }
        if host == "localhost" { return .loopback }
        var v4 = in_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            if (value & 0xFF00_0000) == 0x7F00_0000 { return .loopback }
            if isTailscale || (value & 0xFFC0_0000) == 0x6440_0000 { return .tailnet }
            let privateV4 = (value & 0xFF00_0000) == 0x0A00_0000
                || (value & 0xFFF0_0000) == 0xAC10_0000
                || (value & 0xFFFF_0000) == 0xC0A8_0000
                || (value & 0xFFFF_0000) == 0xA9FE_0000
            return privateV4 ? .lan : .directPublic
        }
        var v6 = in6_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return .directPublic }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return .loopback }
            if isTailscale || Array(bytes.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] { return .tailnet }
            let isLocalV6 = (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80) || (bytes[0] & 0xFE) == 0xFC
            return isLocalV6 ? .lan : .directPublic
        }
        if isTailscale || host.hasSuffix(".ts.net") || host.hasSuffix(".beta.tailscale.net") { return .tailnet }
        if host.hasSuffix(".local") || host.hasSuffix(".lan") { return .lan }
        return .directPublic
    }
}

struct PeerRouteDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let kind: PeerRouteKind
    let endpointDescription: String

    init(id: String, kind: PeerRouteKind, endpointDescription: String = "") {
        self.id = id
        self.kind = kind
        self.endpointDescription = endpointDescription.isEmpty ? id : endpointDescription
    }

    static func sortedByPriority(_ routes: [PeerRouteDescriptor]) -> [PeerRouteDescriptor] {
        routes.enumerated()
            .sorted { $0.element.kind != $1.element.kind ? $0.element.kind < $1.element.kind : $0.offset < $1.offset }
            .map(\.element)
    }
}

protocol PeerRoutePreferenceStore: Sendable {
    func lastConnectedRouteID(for peerID: String) -> String?
    func recordConnectedRouteID(_ routeID: String, for peerID: String)
    func clearConnectedRouteID(for peerID: String)
}

private struct BoundedRoutePreferenceTable: Codable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let peerID: String
        var routeID: String
    }
    static let defaultMaxEntries = 256
    var entries: [Entry] = []

    func routeID(for peerID: String) -> String? { entries.last(where: { $0.peerID == peerID })?.routeID }

    mutating func set(_ routeID: String, for peerID: String, maxEntries: Int) {
        let limit = max(1, maxEntries)
        entries.removeAll { $0.peerID == peerID }
        entries.append(Entry(peerID: peerID, routeID: routeID))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    mutating func remove(peerID: String) { entries.removeAll { $0.peerID == peerID } }
}

final class InMemoryPeerRoutePreferenceStore: PeerRoutePreferenceStore {
    let maxEntries: Int
    private let table = Mutex(BoundedRoutePreferenceTable())

    init(maxEntries: Int = BoundedRoutePreferenceTable.defaultMaxEntries) { self.maxEntries = max(1, maxEntries) }
    var count: Int { table.withLock { $0.entries.count } }
    func lastConnectedRouteID(for peerID: String) -> String? { table.withLock { $0.routeID(for: peerID) } }
    func recordConnectedRouteID(_ routeID: String, for peerID: String) { table.withLock { $0.set(routeID, for: peerID, maxEntries: maxEntries) } }
    func clearConnectedRouteID(for peerID: String) { table.withLock { $0.remove(peerID: peerID) } }
}

/// Bounded `UserDefaults`-backed store remembering each peer's last working route ID
/// (capped at 256 entries) so cold start connects via the last working route immediately.
final class UserDefaultsPeerRoutePreferenceStore: PeerRoutePreferenceStore, @unchecked Sendable {
    static let defaultStorageKey = "app.blau.peer-supervisor.last-connected-routes.v1"
    let maxEntries: Int
    private let storageKey: String
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(
        suiteName: String? = nil,
        storageKey: String = UserDefaultsPeerRoutePreferenceStore.defaultStorageKey,
        maxEntries: Int = BoundedRoutePreferenceTable.defaultMaxEntries
    ) {
        self.defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.storageKey = storageKey
        self.maxEntries = max(1, min(maxEntries, BoundedRoutePreferenceTable.defaultMaxEntries))
    }

    var count: Int { lock.withLock { loadLocked().entries.count } }
    func lastConnectedRouteID(for peerID: String) -> String? { lock.withLock { loadLocked().routeID(for: peerID) } }

    func recordConnectedRouteID(_ routeID: String, for peerID: String) {
        lock.withLock {
            var table = loadLocked()
            table.set(routeID, for: peerID, maxEntries: maxEntries)
            saveLocked(table)
        }
    }

    func clearConnectedRouteID(for peerID: String) {
        lock.withLock {
            var table = loadLocked()
            table.remove(peerID: peerID)
            saveLocked(table)
        }
    }

    private func loadLocked() -> BoundedRoutePreferenceTable {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(BoundedRoutePreferenceTable.self, from: data)
        else { return BoundedRoutePreferenceTable() }
        return decoded
    }

    private func saveLocked(_ table: BoundedRoutePreferenceTable) {
        if let data = try? JSONEncoder().encode(table) { defaults.set(data, forKey: storageKey) }
    }
}

// MARK: - NWPath Native Adaptation

enum PeerNetworkInterfaceKind: String, Codable, Equatable, Hashable, Sendable {
    case wiredEthernet, wifi, cellular, loopback, other, none
}

enum PeerQualityTier: String, Codable, Equatable, Hashable, Sendable {
    case full, balanced, constrained
}

struct PeerNetworkPathSnapshot: Equatable, Hashable, Sendable {
    let isSatisfied: Bool
    let interfaceKind: PeerNetworkInterfaceKind
    let isExpensive: Bool
    let isConstrained: Bool

    static let satisfiedWiFi = Self(isSatisfied: true, interfaceKind: .wifi, isExpensive: false, isConstrained: false)
    static let unsatisfied = Self(isSatisfied: false, interfaceKind: .none, isExpensive: false, isConstrained: false)

    var recommendedQualityTier: PeerQualityTier {
        if isConstrained { return .constrained }
        if isExpensive { return .balanced }
        return .full
    }

    var allowsPeriodicBetterRoutePromotion: Bool { isSatisfied && !isConstrained }

    func adaptedPingInterval(base: Duration) -> Duration {
        let nanos = max(1, base.peerSupervisorNanoseconds)
        if isConstrained { return .nanoseconds(nanos.multipliedReportingOverflow(by: 3).partialValue) }
        if isExpensive { return .nanoseconds(nanos.multipliedReportingOverflow(by: 2).partialValue) }
        return base
    }

    static func from(_ path: NWPath) -> Self {
        let iface: PeerNetworkInterfaceKind
        if let primary = path.availableInterfaces.first {
            switch primary.type {
            case .wiredEthernet: iface = .wiredEthernet
            case .wifi: iface = .wifi
            case .cellular: iface = .cellular
            case .loopback: iface = .loopback
            case .other: iface = .other
            @unknown default: iface = .other
            }
        } else {
            let candidates: [(NWInterface.InterfaceType, PeerNetworkInterfaceKind)] = [
                (.wiredEthernet, .wiredEthernet), (.wifi, .wifi), (.cellular, .cellular), (.loopback, .loopback), (.other, .other),
            ]
            iface = candidates.first(where: { path.usesInterfaceType($0.0) })?.1 ?? .none
        }
        return Self(isSatisfied: path.status == .satisfied, interfaceKind: iface, isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }
}

final class PeerNetworkPathMonitor: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var lastSnapshot: PeerNetworkPathSnapshot?
    private var handler: (@Sendable (PeerNetworkPathSnapshot) -> Void)?

    init(queueLabel: String = "app.blau.peer-supervisor.path-monitor") {
        queue = DispatchQueue(label: queueLabel, qos: .utility)
    }

    func start(onChange: @escaping @Sendable (PeerNetworkPathSnapshot) -> Void) {
        stop()
        let pathMonitor = NWPathMonitor()
        lock.withLock { monitor = pathMonitor; handler = onChange; lastSnapshot = nil }
        pathMonitor.pathUpdateHandler = { [weak self, weak pathMonitor] path in
            guard let self, let pathMonitor else { return }
            let snapshot = PeerNetworkPathSnapshot.from(path)
            let callback: (@Sendable (PeerNetworkPathSnapshot) -> Void)? = self.lock.withLock {
                guard self.monitor === pathMonitor, self.lastSnapshot != snapshot else { return nil }
                self.lastSnapshot = snapshot
                return self.handler
            }
            callback?(snapshot)
        }
        pathMonitor.start(queue: queue)
    }

    func stop() {
        let active: NWPathMonitor? = lock.withLock {
            defer { monitor = nil; handler = nil; lastSnapshot = nil }
            return monitor
        }
        active?.cancel()
    }

    deinit { stop() }
}

// MARK: - Background Connection Lease (iOS + Cross-Platform Policy)

enum PeerBackgroundUseReason: Hashable, Sendable {
    case voiceDictation, fileUpload, messageDelivery
    case custom(String)
}

protocol PlatformBackgroundTaskProviding: Sendable {
    func beginTask(name: String, onExpire: @escaping @Sendable () -> Void) -> UUID?
    func endTask(_ token: UUID)
}

struct NoopPlatformBackgroundTaskProvider: PlatformBackgroundTaskProviding {
    func beginTask(name: String, onExpire: @escaping @Sendable () -> Void) -> UUID? { nil }
    func endTask(_ token: UUID) {}
}

#if os(iOS)
final class IOSApplicationBackgroundTaskProvider: PlatformBackgroundTaskProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var activeTasks: [UUID: UIBackgroundTaskIdentifier?] = [:]

    func beginTask(name: String, onExpire: @escaping @Sendable () -> Void) -> UUID? {
        let token = UUID()
        lock.withLock { activeTasks[token] = nil }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                onExpire()
                self?.endTask(token)
            }
            guard identifier != .invalid else {
                self.lock.withLock { _ = self.activeTasks.removeValue(forKey: token) }
                return
            }
            let alreadyEnded = self.lock.withLock { () -> Bool in
                guard self.activeTasks.keys.contains(token) else { return true }
                self.activeTasks[token] = identifier
                return false
            }
            if alreadyEnded { UIApplication.shared.endBackgroundTask(identifier) }
        }
        return token
    }

    func endTask(_ token: UUID) {
        let removed = lock.withLock { activeTasks.removeValue(forKey: token) }
        guard let identifier = removed ?? nil, identifier != .invalid else { return }
        Task { @MainActor in UIApplication.shared.endBackgroundTask(identifier) }
    }
}
#endif

/// Tracks foreground/background lifecycle, active background uses (e.g. voice dictation
/// or file uploads), and a 30-second post-use grace window so idle background reconnect
/// loops pause while active transfers stay alive.
final class BackgroundConnectionLease: Sendable {
    static let defaultGraceWindow: Duration = .seconds(30)

    private struct State {
        var isBackgrounded = false; var backgroundedAt: PeerSupervisorInstant?
        var activeReasons: Set<PeerBackgroundUseReason> = []; var unusedSince: PeerSupervisorInstant?
        var platformTaskToken: UUID?; var listeners: [UUID: @Sendable () -> Void] = [:]
    }

    let graceWindow: Duration
    private let clock: any PeerSupervisorClock
    private let platformTasks: any PlatformBackgroundTaskProviding
    private let state = Mutex(State())

    init(
        clock: any PeerSupervisorClock = ContinuousPeerSupervisorClock(),
        graceWindow: Duration = BackgroundConnectionLease.defaultGraceWindow,
        platformTasks: (any PlatformBackgroundTaskProviding)? = nil
    ) {
        self.clock = clock; self.graceWindow = graceWindow
        if let platformTasks { self.platformTasks = platformTasks } else {
            #if os(iOS)
            self.platformTasks = IOSApplicationBackgroundTaskProvider()
            #else
            self.platformTasks = NoopPlatformBackgroundTaskProvider()
            #endif
        }
    }

    var isBackgrounded: Bool { state.withLock { $0.isBackgrounded } }
    var activeUses: Set<PeerBackgroundUseReason> { state.withLock { $0.activeReasons } }
    var hasActiveBackgroundUse: Bool { state.withLock { !$0.activeReasons.isEmpty } }

    func setBackgroundUse(reason: PeerBackgroundUseReason, active: Bool) {
        let now = clock.now()
        let transition: (notify: [@Sendable () -> Void], startTask: Bool) = state.withLock { current in
            let changed = active ? current.activeReasons.insert(reason).inserted : (current.activeReasons.remove(reason) != nil)
            guard changed else { return ([], false) }
            if !current.activeReasons.isEmpty {
                current.unusedSince = nil
                return (Array(current.listeners.values), current.isBackgrounded && current.platformTaskToken == nil)
            }
            if current.isBackgrounded { current.unusedSince = current.unusedSince ?? now }
            return (Array(current.listeners.values), false)
        }
        if transition.startTask { acquirePlatformTask() }
        for listener in transition.notify { listener() }
    }

    func enterBackground() {
        let now = clock.now()
        let (listeners, shouldAcquireTask): ([@Sendable () -> Void], Bool) = state.withLock { current in
            guard !current.isBackgrounded else { return ([], false) }
            current.isBackgrounded = true; current.backgroundedAt = now
            current.unusedSince = current.activeReasons.isEmpty ? now : nil
            return (Array(current.listeners.values), current.platformTaskToken == nil)
        }
        if shouldAcquireTask { acquirePlatformTask() }
        for listener in listeners { listener() }
    }

    @discardableResult
    func enterForeground() -> Duration? {
        let now = clock.now()
        let result: (away: Duration?, endToken: UUID?, listeners: [@Sendable () -> Void]) = state.withLock { current in
            let away = current.backgroundedAt.map { $0.duration(to: now) }
            let wasBackgrounded = current.isBackgrounded
            current.isBackgrounded = false; current.backgroundedAt = nil; current.unusedSince = nil
            let token = current.platformTaskToken; current.platformTaskToken = nil
            return (away, token, wasBackgrounded ? Array(current.listeners.values) : [])
        }
        if let token = result.endToken { platformTasks.endTask(token) }
        for listener in result.listeners { listener() }
        return result.away
    }

    func shouldPauseIdleReconnects(at now: PeerSupervisorInstant? = nil) -> Bool {
        let reference = now ?? clock.now()
        let decision: (pause: Bool, endToken: UUID?) = state.withLock { current in
            guard current.isBackgrounded, current.activeReasons.isEmpty else { return (false, nil) }
            let unusedSince = current.unusedSince ?? current.backgroundedAt ?? reference
            guard unusedSince.duration(to: reference) >= graceWindow else { return (false, nil) }
            let token = current.platformTaskToken; current.platformTaskToken = nil
            return (true, token)
        }
        if let token = decision.endToken { platformTasks.endTask(token) }
        return decision.pause
    }

    func remainingGraceWindow(at now: PeerSupervisorInstant? = nil) -> Duration? {
        let reference = now ?? clock.now()
        return state.withLock { current in
            guard current.isBackgrounded, current.activeReasons.isEmpty,
                  let unusedSince = current.unusedSince ?? current.backgroundedAt else { return nil }
            let remaining = reference.duration(to: unusedSince.advanced(by: graceWindow))
            return remaining > .zero ? remaining : .zero
        }
    }

    @discardableResult
    func addObserver(_ listener: @escaping @Sendable () -> Void) -> UUID { let id = UUID(); state.withLock { $0.listeners[id] = listener }; return id }
    func removeObserver(_ id: UUID) { _ = state.withLock { $0.listeners.removeValue(forKey: id) } }

    private func acquirePlatformTask() {
        let token = platformTasks.beginTask(name: "app.blau.peer-connection-lease") { [weak self] in
            guard let self else { return }
            let listeners = self.state.withLock { current -> [@Sendable () -> Void] in current.platformTaskToken = nil; return Array(current.listeners.values) }
            for listener in listeners { listener() }
        }
        guard let token else { return }
        let stale: UUID? = state.withLock { current in
            guard current.isBackgrounded else { return token }
            let previous = current.platformTaskToken; current.platformTaskToken = token; return previous
        }
        if let stale { platformTasks.endTask(stale) }
    }
}

// MARK: - Idle-Only Coalesced PeerPingCohort

struct PeerPingCohortMetrics: Equatable, Sendable {
    var radioWakeCount = 0
    var pingsSentCount = 0
    var pingsSkippedDueToRecentInboundCount = 0
}

/// Shared actor coalescing periodic keepalive pings across all active Drone / Walkie /
/// Copilot sockets onto one aligned timer cadence so cellular radios wake once instead
/// of N independent timers, skipping sockets with recent authenticated inbound frames.
actor PeerPingCohort {
    static let shared = PeerPingCohort()

    private struct Member {
        let id: UUID
        let peerID: String
        var interval: Duration
        var lastInboundAt: PeerSupervisorInstant
        var lastPingSentAt: PeerSupervisorInstant?
        var hasExplicitInboundSinceLastPing: Bool
        let sendPing: @Sendable () async -> Bool
        let onPingFailed: @Sendable () async -> Void

        var dueAt: PeerSupervisorInstant {
            let reference = lastPingSentAt.map { max($0, lastInboundAt) } ?? lastInboundAt
            return reference.advanced(by: interval)
        }
    }

    private let clock: any PeerSupervisorClock
    private let coalesceFraction: Double
    private let maxCoalesceWindow: Duration
    private var members: [UUID: Member] = [:]
    private var scheduleTask: Task<Void, Never>?
    private var metricsValue = PeerPingCohortMetrics()

    init(
        clock: any PeerSupervisorClock = ContinuousPeerSupervisorClock(),
        coalesceFraction: Double = 0.25,
        maxCoalesceWindow: Duration = .seconds(5)
    ) {
        self.clock = clock
        self.coalesceFraction = max(0, min(coalesceFraction, 0.5))
        self.maxCoalesceWindow = maxCoalesceWindow
    }

    var metrics: PeerPingCohortMetrics { metricsValue }
    var activeSocketCount: Int { members.count }

    @discardableResult
    func register(
        id: UUID = UUID(),
        peerID: String,
        interval: Duration = .seconds(15),
        sendPing: @escaping @Sendable () async -> Bool,
        onPingFailed: @escaping @Sendable () async -> Void = {}
    ) -> UUID {
        members[id] = Member(
            id: id, peerID: peerID, interval: max(.milliseconds(10), interval),
            lastInboundAt: clock.now(), lastPingSentAt: nil,
            hasExplicitInboundSinceLastPing: false, sendPing: sendPing, onPingFailed: onPingFailed
        )
        rescheduleLocked()
        return id
    }

    func unregister(_ id: UUID) { members.removeValue(forKey: id); rescheduleLocked() }

    func updateInterval(_ interval: Duration, for id: UUID) {
        guard var member = members[id] else { return }
        member.interval = max(.milliseconds(10), interval)
        members[id] = member
        rescheduleLocked()
    }

    func recordAuthenticatedInbound(for id: UUID) {
        guard var member = members[id] else { return }
        member.lastInboundAt = clock.now()
        member.hasExplicitInboundSinceLastPing = true
        members[id] = member
        rescheduleLocked()
    }

    private func rescheduleLocked() {
        scheduleTask?.cancel()
        scheduleTask = nil
        guard let nextWakeAt = members.values.map(\.dueAt).min() else { return }
        let delay = clock.now().duration(to: nextWakeAt)
        let sleepDelay = delay > .zero ? delay : .zero
        let clock = self.clock
        scheduleTask = Task { [weak self] in
            do { if sleepDelay > .zero { try await clock.sleep(for: sleepDelay) } } catch { return }
            guard !Task.isCancelled else { return }
            await self?.fireCoalescedWake()
        }
    }

    private func fireCoalescedWake() async {
        scheduleTask = nil
        guard !members.isEmpty else { return }
        let now = clock.now()
        var toPing: [Member] = []
        var skipped = 0

        for (id, member) in members {
            let dueAt = member.dueAt
            let coalesceWindowNanos = min(
                Int64(Double(member.interval.peerSupervisorNanoseconds) * coalesceFraction),
                maxCoalesceWindow.peerSupervisorNanoseconds
            )
            let isDue = dueAt <= now
            let canPiggyback = !member.hasExplicitInboundSinceLastPing
                && dueAt <= now.advanced(by: .nanoseconds(coalesceWindowNanos))

            if isDue || canPiggyback {
                var updated = member
                updated.lastPingSentAt = now
                updated.hasExplicitInboundSinceLastPing = false
                members[id] = updated
                toPing.append(updated)
            } else if member.hasExplicitInboundSinceLastPing {
                skipped += 1
            }
        }

        if !toPing.isEmpty {
            metricsValue.radioWakeCount += 1
            metricsValue.pingsSentCount += toPing.count
            metricsValue.pingsSkippedDueToRecentInboundCount += skipped
            await withTaskGroup(of: Void.self) { group in
                for member in toPing {
                    group.addTask { if !(await member.sendPing()) { await member.onPingFailed() } }
                }
            }
        }
        rescheduleLocked()
    }
}

// MARK: - Supervisor Abstractions & Configuration

enum PeerRouteProbeOutcome: Equatable, Sendable { case reachable, unreachable, refused }

enum PeerConnectionFailureKind: String, Equatable, Sendable { case transient, timeout, refused, blocked }

struct PeerConnectionError: Error, Equatable, Sendable {
    let kind: PeerConnectionFailureKind
    let message: String
    init(kind: PeerConnectionFailureKind, message: String = "") { self.kind = kind; self.message = message }
    var isTerminal: Bool { kind == .blocked }
}

protocol PeerConnectionLease: AnyObject, Sendable {
    var leaseID: UUID { get }
    var route: PeerRouteDescriptor { get }
    func probe() async -> Bool
    func waitUntilClosed() async -> PeerConnectionError?
    func close() async
}

protocol PeerConnectionDriver: Sendable {
    func connect(route: PeerRouteDescriptor) async throws -> any PeerConnectionLease
    func preflight(route: PeerRouteDescriptor) async -> PeerRouteProbeOutcome
}

struct PeerConnectionSupervisorConfiguration: Equatable, Sendable {
    var preferredRouteHeadStart: Duration = .milliseconds(500)
    var nearbyRouteGrace: Duration = .milliseconds(100)
    var tierStaggerDelay: Duration = .milliseconds(250)
    var connectTimeout: Duration = .seconds(15)
    var unansweredRequestThreshold: Duration = .seconds(1)
    var quickProbeTimeout: Duration = .milliseconds(500)
    var longBackgroundThreshold: Duration = .seconds(10)
    var wakeReplacementDelay: Duration = .milliseconds(150)
    var longResumeProbeTimeout: Duration = .milliseconds(1_500)
    var stabilityWindow: Duration = .seconds(30)
    var failedPromotionCooldown: Duration = .seconds(300)
    var betterRouteCheckInterval: Duration = .seconds(60)
    var basePingInterval: Duration = .seconds(15)
    var retryBaseDelay: Duration = .seconds(1)
    var retryMaxDelay: Duration = .seconds(300)
    var firstSessionLossRetryDelay: Duration = .milliseconds(250)
}

enum PeerSupervisorPhase: String, Equatable, Sendable {
    case idle, connecting, connected, backingOff, offline, pausedForBackground, blocked
}

struct PeerSupervisorSnapshot: Equatable, Sendable {
    let peerID: String
    let phase: PeerSupervisorPhase
    let generation: UInt64
    let activeRoute: PeerRouteDescriptor?
    let activeLeaseID: UUID?
    let attempt: Int
    let networkPath: PeerNetworkPathSnapshot
    let recommendedQualityTier: PeerQualityTier
    let lastError: PeerConnectionError?
    let isStable: Bool
}

// MARK: - Internal Signal Channel

private final class PeerSignalChannel<Element: Sendable>: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Element, any Error>
    }
    private struct State {
        var buffer: [Element] = []; var head = 0; var waiters: [Waiter] = []; var closed = false
    }

    private let state = Mutex(State())

    func send(_ element: Element) {
        let resumed: CheckedContinuation<Element, any Error>? = state.withLock { current in
            guard !current.closed else { return nil }
            if !current.waiters.isEmpty { return current.waiters.removeFirst().continuation }
            current.buffer.append(element); return nil
        }
        resumed?.resume(returning: element)
    }

    func close() {
        let waiters: [CheckedContinuation<Element, any Error>] = state.withLock { current in
            current.closed = true; let pending = current.waiters.map(\.continuation); current.waiters.removeAll(); return pending
        }
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    func next() async throws -> Element {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Element, any Error>? = state.withLock { current in
                    if current.head < current.buffer.count {
                        let element = current.buffer[current.head]; current.head += 1
                        if current.head >= 32 && current.head * 2 >= current.buffer.count { current.buffer.removeFirst(current.head); current.head = 0 }
                        return .success(element)
                    }
                    if current.closed || Task.isCancelled { return .failure(CancellationError()) }
                    current.waiters.append(Waiter(id: waiterID, continuation: continuation)); return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Element, any Error>? = state.withLock { current in
                current.waiters.firstIndex(where: { $0.id == waiterID }).map { current.waiters.remove(at: $0).continuation }
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}

// MARK: - Unified PeerConnectionSupervisor

actor PeerConnectionSupervisor {
    fileprivate enum Signal: Sendable {
        case start, stop, retryNow, routesUpdated, checkBetterRoutes, backgroundLeaseChanged
        case requestSent, authenticatedInbound
        case networkPathChanged(PeerNetworkPathSnapshot, interfaceChanged: Bool)
        case wake(longResume: Bool)
        case pingFailed(leaseID: UUID)
    }

    fileprivate enum LeaseExit: Sendable {
        case stopped
        case adoptedReplacement(any PeerConnectionLease, promoted: Bool)
        case immediateReconnect(cooldownRouteID: String?)
        case failed(PeerConnectionError, connectedDuration: Duration, wasPromoted: Bool)
    }

    fileprivate enum ConnectedEvent: Sendable {
        case leaseClosed(PeerConnectionError?)
        case signal(Signal)
        case unansweredRequestDue(token: UUID)
        case betterRouteTick
        case stabilityReached
        case probeCompleted(alive: Bool, token: UUID)
        case probeTimedOut(token: UUID)
        case wakeReplacementDue(token: UUID)
        case wakeReplacementFinished(Result<any PeerConnectionLease, PeerConnectionError>, token: UUID)
        case promotionFinished(routeID: String, Result<any PeerConnectionLease, PeerConnectionError>)
    }

    fileprivate enum RaceEvent: Sendable {
        case connected(route: PeerRouteDescriptor, lease: any PeerConnectionLease)
        case failed(route: PeerRouteDescriptor, error: PeerConnectionError)
        case preferredHeadStartElapsed, nearbyGraceElapsed, connectTimeout, cancelled
        case tierStaggerElapsed(tierIndex: Int)
    }

    let peerID: String
    let configuration: PeerConnectionSupervisorConfiguration

    fileprivate let driver: any PeerConnectionDriver
    fileprivate let clock: any PeerSupervisorClock
    fileprivate let preferenceStore: any PeerRoutePreferenceStore
    fileprivate let pingCohort: PeerPingCohort
    fileprivate let backgroundLease: BackgroundConnectionLease
    fileprivate let jitter: @Sendable () -> Double
    fileprivate let signals = PeerSignalChannel<Signal>()

    fileprivate var routes: [PeerRouteDescriptor]; fileprivate var desired = false
    fileprivate var generation: UInt64 = 0; fileprivate var attempt = 0
    fileprivate var phase: PeerSupervisorPhase = .idle; fileprivate var activeLease: (any PeerConnectionLease)?
    fileprivate var activeLeasePingID: UUID?; fileprivate var activeLeaseConnectedAt: PeerSupervisorInstant?
    fileprivate var isLeaseStable = false; fileprivate var networkPath: PeerNetworkPathSnapshot
    fileprivate var lastError: PeerConnectionError?; fileprivate var routeCooldowns: [String: PeerSupervisorInstant] = [:]
    fileprivate var unansweredRequests: [UUID: PeerSupervisorInstant] = [:]
    fileprivate var lastAuthenticatedInboundAt: PeerSupervisorInstant = .zero
    private var loopTask: Task<Void, Never>?; private var backgroundObserverID: UUID?
    fileprivate var pendingReplacement: (lease: any PeerConnectionLease, promoted: Bool)?
    fileprivate var resetBackoffFlag = false; private var onStateChange: (@Sendable (PeerSupervisorSnapshot) -> Void)?

    #if os(macOS)
    private var macWakeObserver: NSObjectProtocol?
    private var macSleepObserver: NSObjectProtocol?
    private var macSleepStartedAt: PeerSupervisorInstant?
    #endif

    init(
        peerID: String, routes: [PeerRouteDescriptor], driver: any PeerConnectionDriver,
        configuration: PeerConnectionSupervisorConfiguration = PeerConnectionSupervisorConfiguration(),
        clock: any PeerSupervisorClock = ContinuousPeerSupervisorClock(),
        preferenceStore: any PeerRoutePreferenceStore = InMemoryPeerRoutePreferenceStore(),
        pingCohort: PeerPingCohort = .shared, backgroundLease: BackgroundConnectionLease? = nil,
        initialNetworkPath: PeerNetworkPathSnapshot = .satisfiedWiFi,
        jitter: @escaping @Sendable () -> Double = { 0.5 },
        onStateChange: (@Sendable (PeerSupervisorSnapshot) -> Void)? = nil
    ) {
        self.peerID = peerID; self.routes = Self.deduplicate(routes); self.driver = driver
        self.configuration = configuration; self.clock = clock; self.preferenceStore = preferenceStore
        self.pingCohort = pingCohort; self.backgroundLease = backgroundLease ?? BackgroundConnectionLease(clock: clock)
        self.networkPath = initialNetworkPath; self.jitter = jitter; self.onStateChange = onStateChange
    }

    var snapshot: PeerSupervisorSnapshot {
        PeerSupervisorSnapshot(
            peerID: peerID, phase: phase, generation: generation,
            activeRoute: activeLease?.route, activeLeaseID: activeLease?.leaseID,
            attempt: attempt, networkPath: networkPath,
            recommendedQualityTier: networkPath.recommendedQualityTier,
            lastError: lastError, isStable: isLeaseStable
        )
    }

    var currentLease: (any PeerConnectionLease)? { activeLease }

    func activeCooldownRouteIDs() -> Set<String> {
        let now = clock.now()
        return Set(routeCooldowns.compactMap { $0.value > now ? $0.key : nil })
    }

    func start() {
        desired = true
        if backgroundObserverID == nil {
            let channel = signals
            backgroundObserverID = backgroundLease.addObserver { channel.send(.backgroundLeaseChanged) }
        }
        installPlatformWakeObserversIfNeeded()
        if loopTask == nil { loopTask = Task { [weak self] in await self?.runSupervisorLoop() } }
        signals.send(.start)
    }

    func stop() async {
        desired = false; signals.send(.stop)
        if let observerID = backgroundObserverID { backgroundLease.removeObserver(observerID); backgroundObserverID = nil }
        removePlatformWakeObservers()
        let task = loopTask; loopTask = nil; task?.cancel(); await task?.value
        await closeActiveLease()
        if let replacement = pendingReplacement { pendingReplacement = nil; await replacement.lease.close() }
        phase = .idle; attempt = 0; isLeaseStable = false; unansweredRequests.removeAll(); publishSnapshot()
    }

    func retryNow() { resetBackoffFlag = true; desired = true; if loopTask == nil { start() } else { signals.send(.retryNow) } }
    func updateRoutes(_ updated: [PeerRouteDescriptor]) { routes = Self.deduplicate(updated); signals.send(.routesUpdated) }
    func checkBetterRoutesNow() { signals.send(.checkBetterRoutes) }
    func handleAppDidEnterBackground() { backgroundLease.enterBackground() }

    func updateNetworkPath(_ next: PeerNetworkPathSnapshot) {
        let previous = networkPath
        let interfaceChanged = previous.interfaceKind != next.interfaceKind || (!previous.isSatisfied && next.isSatisfied)
        networkPath = next
        if interfaceChanged && next.isSatisfied { routeCooldowns.removeAll() }
        if let pingID = activeLeasePingID {
            let adapted = next.adaptedPingInterval(base: configuration.basePingInterval)
            Task { await self.pingCohort.updateInterval(adapted, for: pingID) }
        }
        publishSnapshot(); signals.send(.networkPathChanged(next, interfaceChanged: interfaceChanged))
    }

    func handleAppWillEnterForeground() {
        let away = backgroundLease.enterForeground()
        let isLongResume = away.map { $0 >= configuration.longBackgroundThreshold } ?? false
        if isLongResume { routeCooldowns.removeAll() }
        signals.send(.wake(longResume: isLongResume))
    }

    func handleSystemWake(sleepDuration: Duration? = nil) {
        let isLongResume = sleepDuration.map { $0 >= configuration.longBackgroundThreshold } ?? true
        if isLongResume { routeCooldowns.removeAll() }
        signals.send(.wake(longResume: isLongResume))
    }

    func recordRequestSent(id: UUID) {
        guard activeLease != nil else { return }
        if unansweredRequests.count >= 1_024, let oldest = unansweredRequests.min(by: { $0.value < $1.value })?.key {
            unansweredRequests.removeValue(forKey: oldest)
        }
        unansweredRequests[id] = clock.now(); signals.send(.requestSent)
    }

    func recordRequestAnswered(id: UUID) { unansweredRequests.removeValue(forKey: id); recordAuthenticatedInbound() }

    func recordAuthenticatedInbound() {
        lastAuthenticatedInboundAt = clock.now()
        if let pingID = activeLeasePingID { Task { await self.pingCohort.recordAuthenticatedInbound(for: pingID) } }
        signals.send(.authenticatedInbound)
    }

    fileprivate func publishSnapshot() { onStateChange?(snapshot) }

    private func installPlatformWakeObserversIfNeeded() {
        #if os(macOS)
        guard macWakeObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        macSleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.recordMacSleepStarted() }
        }
        macWakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.handleMacDidWake() }
        }
        #endif
    }

    private func removePlatformWakeObservers() {
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        if let observer = macSleepObserver { center.removeObserver(observer); macSleepObserver = nil }
        if let observer = macWakeObserver { center.removeObserver(observer); macWakeObserver = nil }
        macSleepStartedAt = nil
        #endif
    }

    #if os(macOS)
    private func recordMacSleepStarted() { macSleepStartedAt = clock.now() }
    private func handleMacDidWake() {
        let sleepDuration = macSleepStartedAt.map { $0.duration(to: clock.now()) }
        macSleepStartedAt = nil
        handleSystemWake(sleepDuration: sleepDuration)
    }
    #endif

    private static func deduplicate(_ routes: [PeerRouteDescriptor]) -> [PeerRouteDescriptor] {
        var seen: Set<String> = []
        return routes.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Supervision Loop & Lease Monitoring

extension PeerConnectionSupervisor {
    fileprivate func runSupervisorLoop() async {
        var failureCount = 0; var useRememberedRoute = true
        while !Task.isCancelled {
            if resetBackoffFlag { resetBackoffFlag = false; failureCount = 0; lastError = nil }
            guard desired else {
                failureCount = 0; lastError = nil; await closeActiveLease()
                phase = .idle; attempt = 0; publishSnapshot()
                guard await waitForResumeSignal(delay: nil) else { return }; continue
            }
            if !networkPath.isSatisfied && !routes.contains(where: { $0.kind == .loopback }) && pendingReplacement == nil {
                phase = .offline; publishSnapshot()
                guard await waitForResumeSignal(delay: nil) else { return }; continue
            }
            if pendingReplacement == nil && backgroundLease.shouldPauseIdleReconnects(at: clock.now()) {
                phase = .pausedForBackground; failureCount = 0; publishSnapshot()
                guard await waitForResumeSignal(delay: nil) else { return }; continue
            }
            let established: (lease: any PeerConnectionLease, promoted: Bool)
            if let adopted = pendingReplacement {
                pendingReplacement = nil; established = adopted
            } else {
                attempt = failureCount + 1; phase = .connecting; publishSnapshot()
                let preferredID = useRememberedRoute ? preferenceStore.lastConnectedRouteID(for: peerID) : nil
                useRememberedRoute = false
                let connectResult = await connectOverRoutes(preferredRouteID: preferredID)
                guard !Task.isCancelled else { if case .success(let lease) = connectResult { await lease.close() }; return }
                switch connectResult {
                case .success(let lease): established = (lease, false)
                case .failure(let error):
                    lastError = error
                    if error.isTerminal {
                        phase = .blocked; publishSnapshot()
                        guard await waitForResumeSignal(delay: nil) else { return }; continue
                    }
                    failureCount += 1
                    guard await parkOrBackoff(delay: retryDelay(failureCount: failureCount, firstSessionLoss: false)) else { return }
                    continue
                }
            }
            guard desired, !Task.isCancelled else { await established.lease.close(); continue }
            await activateLease(established.lease)
            let exit = await monitorActiveLease(established.lease, wasPromoted: established.promoted)
            await closeActiveLease()
            switch exit {
            case .stopped: continue
            case .adoptedReplacement(let replacement, let promoted): pendingReplacement = (replacement, promoted); failureCount = 0
            case .immediateReconnect(let cooldownRouteID):
                if let cooldownRouteID { applyCooldown(to: cooldownRouteID) }
                failureCount = 0; useRememberedRoute = cooldownRouteID == nil
            case .failed(let error, let connectedDuration, let wasPromoted):
                lastError = error
                if connectedDuration >= configuration.stabilityWindow { failureCount = 0 } else if routes.count > 1 && (wasPromoted || attempt >= 2) { applyCooldown(to: established.lease.route.id) }
                if error.isTerminal {
                    phase = .blocked; publishSnapshot()
                    guard await waitForResumeSignal(delay: nil) else { return }; continue
                }
                let firstLoss = failureCount == 0; failureCount += 1
                useRememberedRoute = firstLoss && !activeCooldownRouteIDs().contains(established.lease.route.id)
                guard await parkOrBackoff(delay: retryDelay(failureCount: failureCount, firstSessionLoss: firstLoss)) else { return }
            }
        }
    }

    private func parkOrBackoff(delay: Duration) async -> Bool {
        if backgroundLease.shouldPauseIdleReconnects(at: clock.now()) {
            phase = .pausedForBackground; publishSnapshot(); return await waitForResumeSignal(delay: nil)
        }
        phase = .backingOff; publishSnapshot(); return await waitForResumeSignal(delay: delay)
    }

    private func waitForResumeSignal(delay: Duration?) async -> Bool {
        let graceRemaining = delay != nil ? backgroundLease.remainingGraceWindow(at: clock.now()) : nil
        let effectiveDelay = delay.map { d in graceRemaining.map { min(d, $0) } ?? d }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { [signals] in
                while !Task.isCancelled {
                    guard let signal = try? await signals.next() else { return false }
                    switch signal {
                    case .start, .stop, .retryNow, .routesUpdated, .networkPathChanged, .wake, .backgroundLeaseChanged: return true
                    case .checkBetterRoutes, .requestSent, .authenticatedInbound, .pingFailed: continue
                    }
                }
                return false
            }
            if let effectiveDelay {
                group.addTask { [clock] in do { try await clock.sleep(for: effectiveDelay); return true } catch { return false } }
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func activateLease(_ lease: any PeerConnectionLease) async {
        generation &+= 1; activeLease = lease; activeLeaseConnectedAt = clock.now()
        lastAuthenticatedInboundAt = clock.now(); isLeaseStable = false; lastError = nil
        unansweredRequests.removeAll(); phase = .connected
        preferenceStore.recordConnectedRouteID(lease.route.id, for: peerID)
        let adaptedInterval = networkPath.adaptedPingInterval(base: configuration.basePingInterval)
        let leaseID = lease.leaseID; let channel = signals
        activeLeasePingID = await pingCohort.register(
            peerID: peerID, interval: adaptedInterval,
            sendPing: { await lease.probe() }, onPingFailed: { channel.send(.pingFailed(leaseID: leaseID)) }
        )
        publishSnapshot()
    }

    fileprivate func closeActiveLease() async {
        if let pingID = activeLeasePingID { activeLeasePingID = nil; await pingCohort.unregister(pingID) }
        let lease = activeLease
        activeLease = nil; activeLeaseConnectedAt = nil; isLeaseStable = false; unansweredRequests.removeAll()
        if let lease { await lease.close() }
    }

    private struct MonitorState {
        var activeProbeToken: UUID?; var activeProbeLongResume = false; var wakeReplacementStarted = false
        var wakeReplacementTask: Task<Result<any PeerConnectionLease, PeerConnectionError>, Never>?
        var promotionInFlight = false; var unansweredWatchToken: UUID?
        var exit: LeaseExit = .stopped; var shouldExit = false
    }

    private func monitorActiveLease(_ lease: any PeerConnectionLease, wasPromoted: Bool) async -> LeaseExit {
        let connectedAt = activeLeaseConnectedAt ?? clock.now()
        return await withTaskGroup(of: ConnectedEvent.self) { group in
            group.addTask { .leaseClosed(await lease.waitUntilClosed()) }
            addNextSignalTask(to: &group)
            addTimerTask(delay: configuration.stabilityWindow, event: .stabilityReached, to: &group)
            if configuration.betterRouteCheckInterval > .zero {
                addTimerTask(delay: configuration.betterRouteCheckInterval, event: .betterRouteTick, to: &group)
            }

            var state = MonitorState()
            while !state.shouldExit, let event = await group.next() {
                await handleConnectedEvent(event, lease: lease, connectedAt: connectedAt, wasPromoted: wasPromoted, state: &state, group: &group)
            }

            state.wakeReplacementTask?.cancel()
            state.wakeReplacementTask = nil
            group.cancelAll()
            await closeActiveLease()
            while let residual = await group.next() {
                switch residual {
                case .wakeReplacementFinished(.success(let leaked), _), .promotionFinished(_, .success(let leaked)):
                    await leaked.close()
                default:
                    break
                }
            }
            return state.exit
        }
    }

    private func handleConnectedEvent(
        _ event: ConnectedEvent, lease: any PeerConnectionLease, connectedAt: PeerSupervisorInstant,
        wasPromoted: Bool, state: inout MonitorState, group: inout TaskGroup<ConnectedEvent>
    ) async {
        switch event {
        case .leaseClosed(let error):
            let elapsed = connectedAt.duration(to: clock.now())
            state.exit = .failed(error ?? PeerConnectionError(kind: .transient, message: "closed"), connectedDuration: elapsed, wasPromoted: wasPromoted)
            state.shouldExit = true
        case .stabilityReached:
            isLeaseStable = true; publishSnapshot()
        case .betterRouteTick:
            startBetterRoutePromotionIfEligible(above: lease.route, state: &state, group: &group)
            if configuration.betterRouteCheckInterval > .zero {
                addTimerTask(delay: configuration.betterRouteCheckInterval, event: .betterRouteTick, to: &group)
            }
        case .unansweredRequestDue(let token):
            guard state.unansweredWatchToken == token else { return }
            state.unansweredWatchToken = nil
            if let oldest = oldestUnansweredRequest(), oldest.duration(to: clock.now()) >= configuration.unansweredRequestThreshold {
                startProbe(lease: lease, timeout: configuration.quickProbeTimeout, longResume: false, state: &state, group: &group)
            } else {
                armUnansweredWatcherIfNeeded(state: &state, group: &group)
            }
        case .wakeReplacementDue(let token):
            guard state.activeProbeToken == token, !state.wakeReplacementStarted else { return }
            state.wakeReplacementStarted = true
            let preferredID = lease.route.id
            let replacementTask = Task { await self.connectOverRoutes(preferredRouteID: preferredID) }
            state.wakeReplacementTask = replacementTask
            group.addTask { .wakeReplacementFinished(await replacementTask.value, token: token) }
        case .wakeReplacementFinished(let result, let token):
            state.wakeReplacementTask = nil
            if case .success(let replacement) = result {
                if state.activeProbeToken == token { state.exit = .adoptedReplacement(replacement, promoted: false); state.shouldExit = true } else { await replacement.close() }
            }
        case .probeCompleted(let alive, let token):
            guard state.activeProbeToken == token else { return }
            clearProbeState(&state)
            if alive {
                lastAuthenticatedInboundAt = clock.now()
                if let pingID = activeLeasePingID { await pingCohort.recordAuthenticatedInbound(for: pingID) }
            } else {
                state.exit = .immediateReconnect(cooldownRouteID: nil); state.shouldExit = true
            }
        case .probeTimedOut(let token):
            guard state.activeProbeToken == token else { return }
            clearProbeState(&state); state.exit = .immediateReconnect(cooldownRouteID: nil); state.shouldExit = true
        case .promotionFinished(let routeID, let result):
            state.promotionInFlight = false
            switch result {
            case .success(let replacement):
                if routes.contains(where: { $0.id == replacement.route.id }) { state.exit = .adoptedReplacement(replacement, promoted: true); state.shouldExit = true } else { await replacement.close() }
            case .failure:
                if !routeID.isEmpty { applyCooldown(to: routeID) }
            }
        case .signal(let signal):
            handleConnectedSignal(signal, lease: lease, state: &state, group: &group)
            if !state.shouldExit { addNextSignalTask(to: &group) }
        }
    }

    private func handleConnectedSignal(
        _ signal: Signal, lease: any PeerConnectionLease, state: inout MonitorState, group: inout TaskGroup<ConnectedEvent>
    ) {
        switch signal {
        case .stop: state.exit = .stopped; state.shouldExit = true
        case .retryNow: state.exit = .immediateReconnect(cooldownRouteID: nil); state.shouldExit = true
        case .wake(let longResume):
            let timeout = longResume ? configuration.longResumeProbeTimeout : configuration.quickProbeTimeout
            startProbe(lease: lease, timeout: timeout, longResume: longResume, state: &state, group: &group)
        case .networkPathChanged(let path, let interfaceChanged):
            if !path.isSatisfied && lease.route.kind != .loopback {
                startProbe(lease: lease, timeout: configuration.quickProbeTimeout, longResume: false, state: &state, group: &group)
            } else if interfaceChanged && path.isSatisfied {
                startBetterRoutePromotionIfEligible(above: lease.route, state: &state, group: &group)
            }
        case .checkBetterRoutes, .routesUpdated: startBetterRoutePromotionIfEligible(above: lease.route, state: &state, group: &group)
        case .requestSent: armUnansweredWatcherIfNeeded(state: &state, group: &group)
        case .authenticatedInbound: if state.activeProbeToken != nil { clearProbeState(&state) }
        case .pingFailed(let failedLeaseID): if failedLeaseID == lease.leaseID { state.exit = .immediateReconnect(cooldownRouteID: nil); state.shouldExit = true }
        case .start, .backgroundLeaseChanged: break
        }
    }

    private func clearProbeState(_ state: inout MonitorState) {
        state.activeProbeToken = nil; state.activeProbeLongResume = false; state.wakeReplacementStarted = false
        state.wakeReplacementTask?.cancel(); state.wakeReplacementTask = nil
    }

    private func addNextSignalTask(to group: inout TaskGroup<ConnectedEvent>) {
        group.addTask { [signals] in do { return .signal(try await signals.next()) } catch { return .signal(.stop) } }
    }

    private func addTimerTask(delay: Duration, event: ConnectedEvent, to group: inout TaskGroup<ConnectedEvent>) {
        group.addTask { [clock] in do { if delay > .zero { try await clock.sleep(for: delay) }; return event } catch { return .signal(.stop) } }
    }

    private func armUnansweredWatcherIfNeeded(state: inout MonitorState, group: inout TaskGroup<ConnectedEvent>) {
        guard state.unansweredWatchToken == nil, let oldest = oldestUnansweredRequest() else { return }
        let token = UUID(); state.unansweredWatchToken = token
        let delay = clock.now().duration(to: oldest.advanced(by: configuration.unansweredRequestThreshold))
        addTimerTask(delay: delay, event: .unansweredRequestDue(token: token), to: &group)
    }

    private func startProbe(
        lease: any PeerConnectionLease, timeout: Duration, longResume: Bool,
        state: inout MonitorState, group: inout TaskGroup<ConnectedEvent>
    ) {
        if let existingToken = state.activeProbeToken {
            if longResume && !state.activeProbeLongResume {
                state.activeProbeLongResume = true
                if !state.wakeReplacementStarted { addTimerTask(delay: configuration.wakeReplacementDelay, event: .wakeReplacementDue(token: existingToken), to: &group) }
            }
            return
        }
        let token = UUID(); state.activeProbeToken = token; state.activeProbeLongResume = longResume; state.wakeReplacementStarted = false
        group.addTask { .probeCompleted(alive: await lease.probe(), token: token) }
        addTimerTask(delay: timeout, event: .probeTimedOut(token: token), to: &group)
        if longResume { addTimerTask(delay: configuration.wakeReplacementDelay, event: .wakeReplacementDue(token: token), to: &group) }
    }

    private func launchPreflight(
        candidates: [PeerRouteDescriptor],
        driver: any PeerConnectionDriver
    ) async -> ConnectedEvent {
        for candidate in candidates {
            guard !Task.isCancelled else {
                return .promotionFinished(routeID: candidate.id, .failure(PeerConnectionError(kind: .transient, message: "cancelled")))
            }
            guard await driver.preflight(route: candidate) == .reachable else { continue }
            do { return .promotionFinished(routeID: candidate.id, .success(try await driver.connect(route: candidate))) } catch let error as PeerConnectionError {
                return .promotionFinished(routeID: candidate.id, .failure(error))
            } catch {
                return .promotionFinished(routeID: candidate.id, .failure(PeerConnectionError(kind: .transient, message: "\(error)")))
            }
        }
        return .promotionFinished(routeID: "", .failure(PeerConnectionError(kind: .transient, message: "none reachable")))
    }

    private func startBetterRoutePromotionIfEligible(
        above activeRoute: PeerRouteDescriptor, state: inout MonitorState, group: inout TaskGroup<ConnectedEvent>
    ) {
        guard !state.promotionInFlight, networkPath.allowsPeriodicBetterRoutePromotion else { return }
        let candidates = betterRouteCandidates(above: activeRoute)
        guard !candidates.isEmpty else { return }
        state.promotionInFlight = true; let driver = self.driver
        group.addTask { await self.launchPreflight(candidates: candidates, driver: driver) }
    }
}

// MARK: - Priority-Tiered Route Racing & Helpers

extension PeerConnectionSupervisor {
    fileprivate func connectOverRoutes(preferredRouteID: String?) async -> Result<any PeerConnectionLease, PeerConnectionError> {
        let now = clock.now()
        let ordered = PeerRouteDescriptor.sortedByPriority(routes)
        guard !ordered.isEmpty else { return .failure(PeerConnectionError(kind: .transient, message: "No routes configured")) }

        let ready = ordered.filter { (routeCooldowns[$0.id] ?? .zero) <= now }
        let cooled = ordered.filter { (routeCooldowns[$0.id] ?? .zero) > now }

        var lastFailure = PeerConnectionError(kind: .transient, message: "No route connected")
        for (passIndex, pool) in [ready, cooled].enumerated() where !pool.isEmpty {
            let preferred = passIndex == 0 ? preferredRouteID.flatMap { id in pool.first(where: { $0.id == id }) } : nil
            switch await raceRoutePool(pool, preferredRoute: preferred) {
            case .success(let lease): return .success(lease)
            case .failure(let error):
                lastFailure = error
                if error.isTerminal { return .failure(error) }
            }
        }
        return .failure(lastFailure)
    }

    private func raceRoutePool(
        _ pool: [PeerRouteDescriptor],
        preferredRoute: PeerRouteDescriptor?
    ) async -> Result<any PeerConnectionLease, PeerConnectionError> {
        let remaining = preferredRoute.map { pref in pool.filter { $0.id != pref.id } } ?? pool
        let tiers = groupByTier(remaining)

        return await withTaskGroup(of: RaceEvent.self) { group in
            var inFlight = 0; var inFlightNearby = 0; var nextTierIndex = 0; var waitingForPreferred = false
            var pendingFarWinner: (route: PeerRouteDescriptor, lease: any PeerConnectionLease)?
            var nearbyGraceArmed = false; var terminalError: PeerConnectionError?
            var lastError = PeerConnectionError(kind: .transient, message: "All routes failed")

            func launch(_ route: PeerRouteDescriptor) {
                inFlight += 1; if route.kind.isNearby { inFlightNearby += 1 }
                let driver = self.driver
                group.addTask {
                    do { return .connected(route: route, lease: try await driver.connect(route: route)) } catch is CancellationError {
                        return .cancelled
                    } catch let error as PeerConnectionError {
                        return .failed(route: route, error: error)
                    } catch {
                        return .failed(route: route, error: PeerConnectionError(kind: .transient, message: "\(error)"))
                    }
                }
            }

            func launchNextTier() {
                guard nextTierIndex < tiers.count else { return }
                let index = nextTierIndex; nextTierIndex += 1
                for route in tiers[index] { launch(route) }
                if nextTierIndex < tiers.count {
                    let stagger = configuration.tierStaggerDelay
                    group.addTask { [clock] in do { if stagger > .zero { try await clock.sleep(for: stagger) }; return .tierStaggerElapsed(tierIndex: index) } catch { return .cancelled } }
                }
            }

            group.addTask { [clock, timeout = configuration.connectTimeout] in do { try await clock.sleep(for: timeout); return .connectTimeout } catch { return .cancelled } }

            if let preferredRoute {
                launch(preferredRoute)
                if !tiers.isEmpty {
                    waitingForPreferred = true; let headStart = configuration.preferredRouteHeadStart
                    group.addTask { [clock] in do { if headStart > .zero { try await clock.sleep(for: headStart) }; return .preferredHeadStartElapsed } catch { return .cancelled } }
                }
            } else { launchNextTier() }

            var winner: (any PeerConnectionLease)?
            while winner == nil, let event = await group.next() {
                switch event {
                case .cancelled:
                    continue
                case .preferredHeadStartElapsed:
                    guard waitingForPreferred else { continue }
                    waitingForPreferred = false
                    launchNextTier()
                case .tierStaggerElapsed:
                    if pendingFarWinner == nil { launchNextTier() }
                case .nearbyGraceElapsed:
                    if let held = pendingFarWinner { pendingFarWinner = nil; winner = held.lease }
                case .connectTimeout:
                    if let held = pendingFarWinner { pendingFarWinner = nil; winner = held.lease } else {
                        lastError = PeerConnectionError(kind: .timeout, message: "Connection attempt timed out")
                        group.cancelAll()
                    }
                case .connected(let route, let lease):
                    inFlight -= 1
                    if route.kind.isNearby { inFlightNearby = max(0, inFlightNearby - 1) }
                    if route.kind.isNearby || inFlightNearby == 0 {
                        if let held = pendingFarWinner { pendingFarWinner = nil; await held.lease.close() }
                        winner = lease
                    } else if let held = pendingFarWinner {
                        if route.kind < held.route.kind { await held.lease.close(); pendingFarWinner = (route, lease) } else { await lease.close() }
                    } else {
                        pendingFarWinner = (route, lease)
                        if !nearbyGraceArmed {
                            nearbyGraceArmed = true
                            let grace = configuration.nearbyRouteGrace
                            group.addTask { [clock] in
                                do { if grace > .zero { try await clock.sleep(for: grace) }; return .nearbyGraceElapsed } catch { return .cancelled }
                            }
                        }
                    }
                case .failed(let route, let error):
                    inFlight -= 1
                    if route.kind.isNearby { inFlightNearby = max(0, inFlightNearby - 1) }
                    if error.isTerminal { terminalError = terminalError ?? error } else { lastError = error }
                    if inFlightNearby == 0, let held = pendingFarWinner { pendingFarWinner = nil; winner = held.lease; break }
                    if waitingForPreferred && inFlight == 0 { waitingForPreferred = false; launchNextTier() } else if inFlight == 0 && nextTierIndex < tiers.count { launchNextTier() }
                }

                if winner == nil && inFlight == 0 && !waitingForPreferred && nextTierIndex >= tiers.count {
                    if let held = pendingFarWinner { pendingFarWinner = nil; winner = held.lease } else { break }
                }
            }

            group.cancelAll()
            if let held = pendingFarWinner { pendingFarWinner = nil; await held.lease.close() }
            while let residual = await group.next() {
                if case .connected(_, let loser) = residual { await loser.close() }
            }
            if let winner { return .success(winner) }
            return .failure(terminalError ?? lastError)
        }
    }

    private func betterRouteCandidates(above activeRoute: PeerRouteDescriptor) -> [PeerRouteDescriptor] {
        let now = clock.now()
        return PeerRouteDescriptor.sortedByPriority(routes).filter {
            $0.kind < activeRoute.kind && (routeCooldowns[$0.id] ?? .zero) <= now
        }
    }

    private func oldestUnansweredRequest() -> PeerSupervisorInstant? {
        unansweredRequests.values.filter { $0 > lastAuthenticatedInboundAt }.min()
    }

    fileprivate func applyCooldown(to routeID: String) {
        routeCooldowns[routeID] = clock.now().advanced(by: configuration.failedPromotionCooldown)
    }

    fileprivate func retryDelay(failureCount: Int, firstSessionLoss: Bool) -> Duration {
        let unit = max(0, min(jitter(), 1))
        if firstSessionLoss {
            let base = configuration.firstSessionLossRetryDelay.peerSupervisorNanoseconds
            return .nanoseconds(Int64(Double(base) * (0.5 + unit * 0.5)))
        }
        let baseNanos = max(1, configuration.retryBaseDelay.peerSupervisorNanoseconds)
        let maxNanos = max(baseNanos, configuration.retryMaxDelay.peerSupervisorNanoseconds)
        let scaled = baseNanos.multipliedReportingOverflow(by: Int64(1 << min(max(failureCount, 0), 16)))
        let ceiling = scaled.overflow ? maxNanos : min(maxNanos, scaled.partialValue)
        return .nanoseconds(Int64(Double(ceiling) * (0.5 + unit * 0.5)))
    }

    private func groupByTier(_ sorted: [PeerRouteDescriptor]) -> [[PeerRouteDescriptor]] {
        var result: [[PeerRouteDescriptor]] = []
        for route in sorted {
            if var last = result.last, last.first?.kind == route.kind {
                last.append(route); result[result.count - 1] = last
            } else { result.append([route]) }
        }
        return result
    }
}
