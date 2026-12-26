#if os(macOS)
import IOKit.ps
import Darwin
import Foundation

/// System-wide utilization. These are host counters, never estimates of individual jobs.
struct DroneMacUsage {
    private var previous: host_cpu_load_info?
    private(set) var cpu: Double?
    private(set) var memory: Double?

    mutating func sample() {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: load) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        cpu = nil
        if result == KERN_SUCCESS {
            if let previous {
                let now = load.cpu_ticks
                let then = previous.cpu_ticks
                let active = Double(now.0 &- then.0) + Double(now.1 &- then.1) + Double(now.3 &- then.3)
                let total = active + Double(now.2 &- then.2)
                if total > 0 { cpu = active / total }
            }
            previous = load
        }

        var stats = vm_statistics64()
        count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let read = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        memory = nil
        if read == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS {
            let pages = Double(stats.internal_page_count) - Double(stats.purgeable_count)
                + Double(stats.wire_count) + Double(stats.compressor_page_count)
            let total = Double(ProcessInfo.processInfo.physicalMemory)
            if total > 0 { memory = min(1, max(0, pages * Double(pageSize) / total)) }
        }
    }
}

struct DroneHostSample: Sendable {
    let cpu: Double?
    let memory: Double?
    let availableMemory: UInt64?
    let workspaceFree: UInt64?
    let stateFree: UInt64?
    let thermal: Int
    let onACPower: Bool?
}

actor DroneHostTelemetrySampler {
    private let workspace: URL
    private let state: URL
    private var usage = DroneMacUsage()
    private var cached: (at: ContinuousClock.Instant, sample: DroneHostSample)?

    init(workspace: URL, state: URL) { self.workspace = workspace; self.state = state }

    func sample() -> DroneHostSample {
        let now = ContinuousClock.now
        if let cached, cached.at.duration(to: now) < .seconds(2) { return cached.sample }
        usage.sample()
        let host = ProcessInfo.processInfo
        let freeMemory = usage.memory.map { UInt64(Double(host.physicalMemory) * max(0, 1 - min(1, $0))) }
        let value = DroneHostSample(cpu: usage.cpu, memory: usage.memory, availableMemory: freeMemory,
                                    workspaceFree: Self.freeBytes(workspace), stateFree: Self.freeBytes(state),
                                    thermal: host.thermalState.rawValue, onACPower: Self.onACPower())
        cached = (now, value)
        return value
    }

    private static func freeBytes(_ path: URL) -> UInt64? {
        var stats = statfs()
        guard statfs(path.path, &stats) == 0 else { return nil }
        let (bytes, overflow) = UInt64(stats.f_bavail).multipliedReportingOverflow(by: UInt64(stats.f_bsize))
        return overflow ? nil : bytes
    }

    private static func onACPower() -> Bool? {
        guard let information = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(information)?.takeUnretainedValue() as String? else { return nil }
        if source == kIOPSACPowerValue { return true }
        if source == kIOPSBatteryPowerValue { return false }
        return nil
    }
}
#endif
