import Foundation

#if os(macOS) || os(Linux)
public struct DroneHostSample: Equatable, Sendable {
    public let cpu: Double?
    public let memory: Double?
    public let availableMemory: UInt64?
    public let workspaceFree: UInt64?
    public let stateFree: UInt64?
    public let thermal: Int
    public let onACPower: Bool?

    public init(
        cpu: Double?,
        memory: Double?,
        availableMemory: UInt64?,
        workspaceFree: UInt64?,
        stateFree: UInt64?,
        thermal: Int,
        onACPower: Bool?
    ) {
        self.cpu = cpu
        self.memory = memory
        self.availableMemory = availableMemory
        self.workspaceFree = workspaceFree
        self.stateFree = stateFree
        self.thermal = thermal
        self.onACPower = onACPower
    }
}
#endif

/// Pure cross-platform parsers for Linux `/proc/stat`, `/proc/meminfo`,
/// `/sys/class/thermal`, and `/sys/class/power_supply` so Linux host telemetry
/// parsing is exhaustively unit-testable on both macOS and Linux.
public enum DroneLinuxTelemetryParser {
    public struct CPUTicks: Equatable, Sendable {
        public let busy: UInt64
        public let idle: UInt64

        public init(busy: UInt64, idle: UInt64) {
            self.busy = busy
            self.idle = idle
        }
    }

    public static func parseCPUTicks(_ statText: String) -> CPUTicks? {
        let first = statText.prefix { $0 != "\n" }
        let fields = first.split(whereSeparator: \.isWhitespace)
        guard fields.first == "cpu" else { return nil }
        // guest and guest_nice (fields 9-10) are already included in user and nice.
        // Accept 7+ fields (older kernels without steal) and 8+ fields (modern kernels).
        let ticks = fields.dropFirst().prefix(8).compactMap { UInt64($0) }
        guard ticks.count >= 7 else { return nil }
        let steal = ticks.count > 7 ? ticks[7] : 0
        let busy = ticks[0] &+ ticks[1] &+ ticks[2] &+ ticks[5] &+ ticks[6] &+ steal
        let idle = ticks[3] &+ ticks[4]
        return CPUTicks(busy: busy, idle: idle)
    }

    public static func cpuFraction(previous: CPUTicks, current: CPUTicks) -> Double? {
        guard current.busy >= previous.busy, current.idle >= previous.idle else { return nil }
        let busy = Double(current.busy - previous.busy)
        let idle = Double(current.idle - previous.idle)
        return busy + idle > 0 ? busy / (busy + idle) : nil
    }

    public static func parseMeminfo(_ text: String) -> (fraction: Double?, available: UInt64?, total: UInt64?) {
        var total: UInt64?
        var available: UInt64?
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[2] == "kB", let kb = UInt64(parts[1]), kb <= UInt64.max / 1024 else { continue }
            if parts[0] == "MemTotal:" { total = kb * 1024 }
            if parts[0] == "MemAvailable:" { available = kb * 1024 }
        }
        guard let total, let available, total > 0, available <= total else { return (nil, nil, total) }
        return (Double(total - available) / Double(total), available, total)
    }

    public static func thermalLevel(temperatureMillidegrees: Int, tripPoints: [(type: String, tempMillidegrees: Int)]) -> Int {
        var worst = 0
        for trip in tripPoints where trip.tempMillidegrees > 0 && temperatureMillidegrees >= trip.tempMillidegrees {
            switch trip.type {
            case "critical": return 3
            case "hot": worst = max(worst, 2)
            case "passive", "active": worst = max(worst, 1)
            default: continue
            }
        }
        return worst
    }

    public static func acPowerState(supplies: [(type: String, online: String)]) -> Bool? {
        var foundOffline = false
        for supply in supplies where ["Mains", "USB", "USB_C", "USB_PD", "Wireless"].contains(supply.type) {
            switch supply.online {
            case "1": return true
            case "0": foundOffline = true
            default: continue
            }
        }
        return foundOffline ? false : nil
    }
}

#if os(macOS)
import Darwin
import IOKit.ps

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

public actor DroneHostTelemetrySampler {
    private let workspace: URL
    private let state: URL
    private var usage = DroneMacUsage()
    private var cached: (at: ContinuousClock.Instant, sample: DroneHostSample)?

    public init(workspace: URL, state: URL) { self.workspace = workspace; self.state = state }

    public func sample() -> DroneHostSample {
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

#if os(Linux)
import Glibc

public actor DroneHostTelemetrySampler {
    private let workspace: URL
    private let state: URL
    private let proc: URL
    private let sys: URL
    private var previous: DroneLinuxTelemetryParser.CPUTicks?
    private var cached: (at: ContinuousClock.Instant, sample: DroneHostSample)?

    public init(workspace: URL, state: URL, proc: URL = URL(fileURLWithPath: "/proc"), sys: URL = URL(fileURLWithPath: "/sys/class")) {
        self.workspace = workspace
        self.state = state
        self.proc = proc
        self.sys = sys
    }

    public func sample() -> DroneHostSample {
        let now = ContinuousClock.now
        if let cached, cached.at.duration(to: now) < .seconds(2) { return cached.sample }
        let memory = Self.memoryUsage(read(proc.appendingPathComponent("meminfo")))
        let result = DroneHostSample(cpu: cpuUsage(), memory: memory.fraction, availableMemory: memory.available,
                                     workspaceFree: Self.freeBytes(workspace), stateFree: Self.freeBytes(state),
                                     thermal: thermalState(), onACPower: acPower())
        cached = (now, result)
        return result
    }

    private func read(_ path: URL) -> String {
        guard let file = try? FileHandle(forReadingFrom: path) else { return "" }
        defer { try? file.close() }
        return String(decoding: (try? file.read(upToCount: 64 * 1024)) ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cpuUsage() -> Double? {
        guard let next = DroneLinuxTelemetryParser.parseCPUTicks(read(proc.appendingPathComponent("stat"))) else {
            return nil
        }
        defer { previous = next }
        guard let previous else { return nil }
        return DroneLinuxTelemetryParser.cpuFraction(previous: previous, current: next)
    }

    public static func memoryUsage(_ text: String) -> (fraction: Double?, available: UInt64?) {
        let parsed = DroneLinuxTelemetryParser.parseMeminfo(text)
        return (parsed.fraction, parsed.available)
    }

    private func children(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    private func thermalState() -> Int {
        var worst = 0
        for zone in children(sys.appendingPathComponent("thermal")) where zone.lastPathComponent.hasPrefix("thermal_zone") {
            guard let temperature = Int(read(zone.appendingPathComponent("temp"))) else { continue }
            var trips: [(type: String, tempMillidegrees: Int)] = []
            for entry in children(zone) where entry.lastPathComponent.hasPrefix("trip_point_") && entry.lastPathComponent.hasSuffix("_temp") {
                guard let limit = Int(read(entry)) else { continue }
                let name = String(entry.lastPathComponent.dropLast(4)) + "type"
                trips.append((type: read(zone.appendingPathComponent(name)), tempMillidegrees: limit))
            }
            let level = DroneLinuxTelemetryParser.thermalLevel(temperatureMillidegrees: temperature, tripPoints: trips)
            if level == 3 { return 3 }
            worst = max(worst, level)
        }
        return worst
    }

    private func acPower() -> Bool? {
        let supplies = children(sys.appendingPathComponent("power_supply")).map { source in
            (
                type: read(source.appendingPathComponent("type")),
                online: read(source.appendingPathComponent("online"))
            )
        }
        return DroneLinuxTelemetryParser.acPowerState(supplies: supplies)
    }

    private static func freeBytes(_ path: URL) -> UInt64? {
        var stats = statvfs()
        guard statvfs(path.path, &stats) == 0 else { return nil }
        let (bytes, overflow) = UInt64(stats.f_bavail).multipliedReportingOverflow(by: UInt64(stats.f_frsize))
        return overflow ? nil : bytes
    }
}
#endif
