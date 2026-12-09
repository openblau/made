import Darwin
import Foundation
import MachO
#if canImport(QuartzCore) && !os(watchOS)
import QuartzCore
#endif

/// Opt-in cold-start instrumentation for Apple app targets.
///
/// Dormant unless `MADE_STARTUP_METRICS_OUTPUT` is set in the process
/// environment. When enabled, records monotonic milestones anchored to the
/// kernel process creation timestamp (`kp_proc.p_starttime`), dyld image
/// count, and process memory footprint, then writes a JSON report once the
/// first frame renders.
@MainActor
final class StartupBenchmarkProbe {
    static let shared = StartupBenchmarkProbe()

    private struct Report: Encodable {
        let version: Int
        let app: String
        let pid: Int32
        let processStartEpochSeconds: Double?
        let runnerLaunchEpochSeconds: Double?
        let preMainMilliseconds: Double
        let totalColdStartMilliseconds: Double
        let sinceRunnerLaunchMilliseconds: Double?
        let milestonesMilliseconds: [String: Double]
        let sinceEntryMilliseconds: [String: Double]
        let dyldImageCount: UInt32
        let residentBytes: UInt64
        let physicalFootprintBytes: UInt64
    }

    private let outputTarget: String?
    private let exitAfterFirstFrame: Bool
    private let runnerLaunchEpoch: Double?
    private let processStartEpoch: Double?
    private var entryInstant: ContinuousClock.Instant?
    private var preMainMilliseconds: Double = 0
    private var milestones: [String: Double] = [:]
    private var sinceEntry: [String: Double] = [:]
    private var didFinish = false
    private var didWriteReport = false

    private init() {
        let env = ProcessInfo.processInfo.environment
        let target = env["MADE_STARTUP_METRICS_OUTPUT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        outputTarget = (target?.isEmpty == false) ? target : nil
        exitAfterFirstFrame = env["MADE_STARTUP_EXIT_AFTER_FIRST_FRAME"] == "1"
        if let raw = env["MADE_STARTUP_LAUNCH_EPOCH"], let parsed = Double(raw), parsed.isFinite {
            runnerLaunchEpoch = parsed
        } else {
            runnerLaunchEpoch = nil
        }
        processStartEpoch = outputTarget == nil ? nil : Self.kernelProcessStartEpoch()
    }

    var isEnabled: Bool { outputTarget != nil }

    func mark(_ name: String) {
        guard outputTarget != nil, milestones[name] == nil else { return }
        let now = ContinuousClock.now
        if let entry = entryInstant {
            let delta = Self.milliseconds(entry.duration(to: now))
            sinceEntry[name] = delta
            milestones[name] = preMainMilliseconds + delta
        } else {
            entryInstant = now
            let nowWall = Self.wallEpochSeconds()
            if let start = processStartEpoch {
                preMainMilliseconds = max(0, (nowWall - start) * 1000.0)
            } else {
                preMainMilliseconds = 0
            }
            sinceEntry[name] = 0
            milestones[name] = preMainMilliseconds
        }
    }

    func markFirstFrame(app: String) {
        guard outputTarget != nil, !didFinish else { return }
        didFinish = true
        if entryInstant == nil { mark("entry") }
        Self.afterCurrentFrameCommit { [weak self] in
            self?.finish(app: app)
        }
    }

    /// Suspends until the current frame commits (after `markFirstFrame` records
    /// first-frame metrics), so non-essential launch work runs after Frame 1
    /// renders without delaying cold start.
    static func waitForFirstFrameCommit() async {
        await withCheckedContinuation { continuation in
            afterCurrentFrameCommit {
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }

    private static func afterCurrentFrameCommit(_ completion: @escaping @MainActor @Sendable () -> Void) {
        #if canImport(QuartzCore) && !os(watchOS)
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        completion()
                    }
                } else {
                    DispatchQueue.main.async {
                        completion()
                    }
                }
            }
            CATransaction.commit()
        }
        #else
        DispatchQueue.main.async {
            completion()
        }
        #endif
    }

    private func finish(app: String) {
        guard let outputTarget, !didWriteReport else { return }
        didWriteReport = true
        mark("first_frame")
        let totalMs = milestones["first_frame"] ?? preMainMilliseconds
        let sinceRunnerMs: Double?
        if let runnerLaunchEpoch {
            sinceRunnerMs = max(0, (Self.wallEpochSeconds() - runnerLaunchEpoch) * 1000.0)
        } else {
            sinceRunnerMs = nil
        }
        let memory = Self.memoryFootprint()
        let report = Report(
            version: 1,
            app: app,
            pid: getpid(),
            processStartEpochSeconds: processStartEpoch,
            runnerLaunchEpochSeconds: runnerLaunchEpoch,
            preMainMilliseconds: preMainMilliseconds,
            totalColdStartMilliseconds: totalMs,
            sinceRunnerLaunchMilliseconds: sinceRunnerMs,
            milestonesMilliseconds: milestones,
            sinceEntryMilliseconds: sinceEntry,
            dyldImageCount: _dyld_image_count(),
            residentBytes: memory.resident,
            physicalFootprintBytes: memory.footprint
        )
        let url = Self.resolveOutputURL(outputTarget)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: url, options: .atomic)
        } catch {
            // Benchmark reporting is strictly best-effort and must never disrupt app lifecycle.
        }
        if exitAfterFirstFrame {
            exit(EXIT_SUCCESS)
        }
    }

    private static func resolveOutputURL(_ target: String) -> URL {
        if target.hasPrefix("/") {
            return URL(fileURLWithPath: target)
        }
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(target)
    }

    private static func wallEpochSeconds() -> Double {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0
    }

    private static func kernelProcessStartEpoch() -> Double? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let status = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard status == 0 else { return nil }
        return Double(info.kp_proc.p_starttime.tv_sec)
            + Double(info.kp_proc.p_starttime.tv_usec) / 1_000_000.0
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }

    private static func memoryFootprint() -> (resident: UInt64, footprint: UInt64) {
        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let basicStatus = withUnsafeMutablePointer(to: &basic) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &basicCount)
            }
        }
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let vmStatus = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &vmCount)
            }
        }
        return (
            resident: basicStatus == KERN_SUCCESS ? UInt64(basic.resident_size) : 0,
            footprint: vmStatus == KERN_SUCCESS ? UInt64(vm.phys_footprint) : 0
        )
    }
}
