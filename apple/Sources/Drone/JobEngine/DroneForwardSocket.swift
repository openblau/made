import Darwin
import Foundation
import Network
import os

protocol DronePipeBackend: AnyObject, Sendable {
    var processGroup: DroneProcessGroupRecord? { get }
    func read() async -> Data?
    func write(_ data: Data) async -> Bool
    func closeInput()
    func close()
}

/// A TCP endpoint inside an existing authenticated pipe. The worker chooses
/// the loopback family from its own process-tree snapshot.
final class DroneForwardSocket: DronePipeBackend, @unchecked Sendable {
    static let readChunkBytes = DroneLimits.maxOutputChunkBytes

    let processGroup: DroneProcessGroupRecord? = nil
    let parameters: NWParameters
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.blau.drone.forward")
    private let ended = OSAllocatedUnfairLock(initialState: false)

    static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = DroneTransportDefaults.tcpKeepaliveIdleSeconds
        tcp.keepaliveInterval = DroneTransportDefaults.tcpKeepaliveIntervalSeconds
        tcp.keepaliveCount = DroneTransportDefaults.tcpKeepaliveCount
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }

    init(port: UInt16, ipv6: Bool) throws {
        guard port > 0, let number = NWEndpoint.Port(rawValue: port) else { throw DroneTerminalError.invalidState }
        let host: NWEndpoint.Host = ipv6 ? .ipv6(.loopback) : .ipv4(.loopback)
        let configured = Self.makeTCPParameters()
        parameters = configured
        connection = NWConnection(host: host, port: number, using: configured)
    }

    func connect() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: reply)
                let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                    let waiter = pending.withLock { saved in defer { saved = nil }; return saved }
                    waiter?.resume(with: result)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if pending.withLock({ $0 != nil }) { self?.close(); finish(.failure(DroneTerminalError.processFailed)) }
                }
            }
        } onCancel: { close() }
    }

    func read() async -> Data? {
        guard !ended.withLock({ $0 }) else { return nil }
        return await withCheckedContinuation { reply in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Self.readChunkBytes) { [self] data, _, done, error in
                if done || error != nil { ended.withLock { $0 = true } }
                reply.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    func write(_ data: Data) async -> Bool {
        await withCheckedContinuation { reply in
            connection.send(content: data, completion: .contentProcessed { reply.resume(returning: $0 == nil) })
        }
    }

    func closeInput() { connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
    func close() { connection.cancel() }
    deinit { connection.cancel() }
}

/// Hashable identity key for a verified same-UID process in a watched session tree.
struct DroneProcessIdentityKey: Hashable, Sendable {
    let pid: pid_t
    let parent: pid_t
    let seconds: UInt64
    let microseconds: UInt64

    init(_ identity: DronePortDiscovery.ProcessIdentity) {
        pid = identity.pid
        parent = identity.parent
        seconds = identity.seconds
        microseconds = identity.microseconds
    }

    init(pid: pid_t, parent: pid_t, seconds: UInt64, microseconds: UInt64) {
        self.pid = pid
        self.parent = parent
        self.seconds = seconds
        self.microseconds = microseconds
    }
}

/// Lightweight child-PID tree snapshot used by the coalesced worker port sweeper
/// to skip expensive `PROC_PIDLISTFDS`/`PROC_PIDFDSOCKETINFO` scans when a
/// session's descendant process set has not changed.
enum DroneChildProcessTree {
    static func snapshot(
        root: DronePortDiscovery.ProcessIdentity,
        maxProcesses: Int = 256
    ) -> Set<DroneProcessIdentityKey>? {
        guard DronePortDiscovery.identify(root.pid) == root else { return nil }
        let cap = max(1, min(maxProcesses, 256))
        var seen = Set<pid_t>([root.pid])
        var result = Set<DroneProcessIdentityKey>([DroneProcessIdentityKey(root)])
        var queue = [root]
        var offset = 0
        while offset < queue.count, queue.count < cap {
            let current = queue[offset]
            offset += 1
            guard DronePortDiscovery.identify(current.pid) == current else { continue }
            let remaining = cap - queue.count
            guard remaining > 0 else { break }
            var buffer = [pid_t](repeating: 0, count: remaining)
            let count = buffer.withUnsafeMutableBytes {
                proc_listchildpids(current.pid, $0.baseAddress, Int32($0.count))
            }
            let validCount = max(0, min(remaining, Int(count)))
            for childPID in buffer.prefix(validCount) where childPID > 0 && !seen.contains(childPID) {
                guard let identity = DronePortDiscovery.identify(childPID),
                      identity.parent == current.pid else { continue }
                seen.insert(childPID)
                result.insert(DroneProcessIdentityKey(identity))
                queue.append(identity)
            }
        }
        guard DronePortDiscovery.identify(root.pid) == root else { return nil }
        return result
    }
}

/// Adaptive backoff policy for the single worker-wide coalesced port sweep.
struct DronePortSweepPolicy: Equatable, Sendable {
    var activeInterval: Duration
    var idleInterval: Duration
    var stableSweepsBeforeIdle: Int
    var periodicFullScanSkips: Int

    init(
        activeInterval: Duration = .milliseconds(500),
        idleInterval: Duration = .milliseconds(2_000),
        stableSweepsBeforeIdle: Int = 3,
        periodicFullScanSkips: Int = 6
    ) {
        self.activeInterval = activeInterval
        self.idleInterval = idleInterval
        self.stableSweepsBeforeIdle = max(1, stableSweepsBeforeIdle)
        self.periodicFullScanSkips = max(1, periodicFullScanSkips)
    }
}

/// Pure state machine driving the coalesced worker-wide adaptive port sweep:
/// 500 ms when active/changing, backing off to 2,000 ms when stable, and skipping
/// full `PROC_PIDFDSOCKETINFO` FD scans for sessions whose child PID set is unchanged.
struct DronePortSweepScheduler: Equatable, Sendable {
    let policy: DronePortSweepPolicy
    private(set) var consecutiveStableSweeps = 0

    init(policy: DronePortSweepPolicy = DronePortSweepPolicy()) {
        self.policy = policy
    }

    var currentInterval: Duration {
        consecutiveStableSweeps >= policy.stableSweepsBeforeIdle
            ? policy.idleInterval
            : policy.activeInterval
    }

    var isIdle: Bool {
        consecutiveStableSweeps >= policy.stableSweepsBeforeIdle
    }

    mutating func markActivity() {
        consecutiveStableSweeps = 0
    }

    mutating func recordSweep(hadActivity: Bool) {
        if hadActivity {
            consecutiveStableSweeps = 0
        } else {
            consecutiveStableSweeps = min(consecutiveStableSweeps + 1, policy.stableSweepsBeforeIdle)
        }
    }

    func shouldRunFullFDScan(
        previousTree: Set<DroneProcessIdentityKey>?,
        currentTree: Set<DroneProcessIdentityKey>,
        skippedSweeps: Int
    ) -> Bool {
        guard let previousTree else { return true }
        if previousTree != currentTree { return true }
        return skippedSweeps >= policy.periodicFullScanSkips
    }
}
