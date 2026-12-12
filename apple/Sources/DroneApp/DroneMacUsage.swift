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
