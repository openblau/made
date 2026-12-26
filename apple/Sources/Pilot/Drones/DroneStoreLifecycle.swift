#if os(macOS)
import AppKit
#endif
import Foundation
import Network

/// Observes OS sleep/wake (`NSWorkspace.willSleepNotification` / `didWakeNotification`)
/// and network path transitions (`NWPathMonitor`) for `DroneStore`, deduplicating
/// identical baseline snapshots so Wi-Fi/Tailscale transitions and lid wakes trigger
/// sub-second recovery without duplicate storms.
@MainActor
final class DroneSystemLifecycleMonitor {
    struct PathSignature: Equatable, Sendable {
        let status: NWPath.Status
        let interfaceNames: [String]
        let isExpensive: Bool
        let isConstrained: Bool

        var isSatisfied: Bool { status == .satisfied }

        var summary: String {
            let statusText: String = switch status {
            case .satisfied: "satisfied"
            case .unsatisfied: "unsatisfied"
            case .requiresConnection: "requiresConnection"
            @unknown default: "unknown"
            }
            let interfaces = interfaceNames.isEmpty ? "none" : interfaceNames.joined(separator: ",")
            return "\(statusText) [\(interfaces)]"
        }

        init(
            status: NWPath.Status,
            interfaceNames: [String],
            isExpensive: Bool = false,
            isConstrained: Bool = false
        ) {
            self.status = status
            self.interfaceNames = interfaceNames.sorted()
            self.isExpensive = isExpensive
            self.isConstrained = isConstrained
        }

        init(path: NWPath) {
            self.status = path.status
            self.interfaceNames = path.availableInterfaces.map(\.name).sorted()
            self.isExpensive = path.isExpensive
            self.isConstrained = path.isConstrained
        }
    }

    private let allowsOSMonitoring: Bool
    private let onWillSleep: @MainActor () -> Void
    private let onDidWake: @MainActor () -> Void
    private let onNetworkPathChanged: @MainActor (Bool, String) -> Void

    private let monitorQueue = DispatchQueue(
        label: "app.blau.pilot.drone.lifecycle.path-monitor",
        qos: .utility
    )
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: PathSignature?
    private var started = false
    private nonisolated(unsafe) var sleepObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var wakeObserver: (any NSObjectProtocol)?

    init(
        allowsOSMonitoring: Bool = true,
        onWillSleep: @escaping @MainActor () -> Void,
        onDidWake: @escaping @MainActor () -> Void,
        onNetworkPathChanged: @escaping @MainActor (Bool, String) -> Void
    ) {
        self.allowsOSMonitoring = allowsOSMonitoring
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake
        self.onNetworkPathChanged = onNetworkPathChanged
    }

    deinit {
        #if os(macOS)
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        #endif
        pathMonitor?.cancel()
    }

    func start() {
        guard allowsOSMonitoring, !started else { return }
        started = true

        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onWillSleep()
            }
        }
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onDidWake()
            }
        }
        #endif

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = PathSignature(path: path)
            Task { @MainActor [weak self] in
                self?.applyPathSignature(signature)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: monitorQueue)
    }

    func stop() {
        guard started else { return }
        started = false
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        if let sleepObserver {
            center.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            center.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        #endif
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
    }

    func applyPathSignature(_ signature: PathSignature) {
        guard let previous = lastPathSignature else {
            lastPathSignature = signature
            return
        }
        guard previous != signature else { return }
        lastPathSignature = signature
        onNetworkPathChanged(signature.isSatisfied, signature.summary)
    }
}

// MARK: - DroneStore Sleep/Wake & NWPathMonitor Recovery

extension DroneStore {
    func installSystemLifecycleMonitor() {
        guard lifecycleMonitor == nil else { return }
        lifecycleMonitor = DroneSystemLifecycleMonitor(
            allowsOSMonitoring: discovery.isNetworkEnabled,
            onWillSleep: { [weak self] in
                self?.handleSystemWillSleep()
            },
            onDidWake: { [weak self] in
                self?.handleSystemDidWake()
            },
            onNetworkPathChanged: { [weak self] isSatisfied, summary in
                self?.handleNetworkPathChanged(isSatisfied: isSatisfied, summary: summary)
            }
        )
    }

    func handleSystemWillSleep() {
        for supervisor in supervisors.values {
            supervisor.handleSystemWillSleep()
        }
    }

    func handleSystemDidWake() {
        guard isRunning else { return }
        if discovery.isNetworkEnabled {
            discovery.handleNetworkOrWakeChange()
        }
        for supervisor in supervisors.values {
            supervisor.handleNetworkOrWakeChange(reason: .systemWake)
        }
    }

    func handleNetworkPathChanged(isSatisfied: Bool, summary: String = "") {
        guard isRunning else { return }
        guard isSatisfied else {
            for supervisor in supervisors.values {
                supervisor.recordDiagnostic("network path unsatisfied\(summary.isEmpty ? "" : ": \(summary)")")
            }
            return
        }
        if discovery.isNetworkEnabled {
            discovery.handleNetworkOrWakeChange()
        }
        for supervisor in supervisors.values {
            supervisor.handleNetworkOrWakeChange(reason: .networkPathChanged)
        }
    }
}
