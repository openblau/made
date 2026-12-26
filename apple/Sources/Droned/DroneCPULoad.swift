import Foundation
import os

/// How busy the Drone's CPU is, for the gauge in Pilot's Run On menu.
///
/// Each heartbeat measures the share of CPU time, across all cores, spent
/// working since the previous one. The first heartbeat, with nothing to
/// compare against, uses the one-minute load average instead.
enum DroneCPULoad {
    private struct State { var ticks: Ticks?, percent: Int? }
    private struct Ticks { var busy: UInt32, total: UInt32 }

    /// Half a second on every core, so a heartbeat sent right after another
    /// repeats the last reading instead of measuring noise.
    private static let minimumTicks = UInt32(50 * max(1, ProcessInfo.processInfo.activeProcessorCount))
    private static let host = mach_host_self()
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func sample() -> Int? {
        guard let now = ticks() else { return nil }
        return state.withLock { state in
            guard let last = state.ticks else {
                state.ticks = now
                state.percent = loadAverage()
                return state.percent
            }
            // The counters wrap, so their difference does too.
            let total = now.total &- last.total
            guard total >= minimumTicks else { return state.percent }
            state.ticks = now
            state.percent = Self.percent(busy: now.busy &- last.busy, of: total)
            return state.percent
        }
    }

    static func percent(busy: UInt32, of total: UInt32) -> Int {
        total == 0 ? 0 : min(100, Int((Double(busy) / Double(total) * 100).rounded()))
    }

    private static func ticks() -> Ticks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        let busy = user &+ system &+ nice
        return Ticks(busy: busy, total: busy &+ idle)
    }

    private static func loadAverage() -> Int? {
        var load = 0.0
        let cores = ProcessInfo.processInfo.activeProcessorCount
        guard getloadavg(&load, 1) == 1, cores > 0 else { return nil }
        return min(100, max(0, Int((load / Double(cores) * 100).rounded())))
    }
}
