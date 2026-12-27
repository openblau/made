import AppKit
import SwiftUI

@main
@MainActor
enum DroneApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = DroneAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class DroneAppDelegate: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let model = DroneMenuModel()
    private var settings: NSWindow?
    private var screensSleeping = false
    private var firstCheck = true
    private var sweep: Task<Void, Never>?
    private var glyph: DroneMenuStatus.Glyph?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.target = self
        item.button?.action = #selector(toggleMenu)
        let content = DroneMenuView(model: model, openSettings: { [weak self] in self?.openSettings() })
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(motionChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        let screens = NSWorkspace.shared.notificationCenter
        screens.addObserver(self, selector: #selector(screenPowerChanged(_:)), name: NSWorkspace.screensDidSleepNotification, object: nil)
        screens.addObserver(self, selector: #selector(screenPowerChanged(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        model.onUpdate = { [weak self] in
            guard let self else { return }
            updateItem()
            if firstCheck && model.status.phase == .setup && !popover.isShown { toggleMenu() }
            firstCheck = false
        }
        updateItem()
        model.monitor()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let settings, settings.isVisible {
            settings.makeKeyAndOrderFront(nil)
        } else if !popover.isShown {
            toggleMenu()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        sweep?.cancel()
        model.stopMonitoring()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func toggleMenu() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func openSettings() {
        popover.performClose(nil)
        NSApp.activate()
        if let settings, settings.isVisible {
            settings.makeKeyAndOrderFront(nil)
            return
        }
        let view = DroneSettings(model: model) { [weak self] saved in
            self?.settings?.close()
            if saved { self?.toggleMenu() }
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = model.status.installed ? "Drone Settings" : "Set Up Drone"
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.center()
        settings = window
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func screenPowerChanged(_ notification: Notification) {
        screensSleeping = notification.name == NSWorkspace.screensDidSleepNotification
        glyph = nil
        updateItem()
    }

    @objc private func motionChanged() {
        glyph = nil
        updateItem()
    }

    private func updateItem() {
        let status = model.status
        let label = status.approvals.isEmpty ? status.phase.rawValue : "Pairing request"
        let description = "Drone — \(label)"
        item.button?.toolTip = description
        item.button?.setAccessibilityLabel(description)
        guard glyph != status.glyph else { return }
        glyph = status.glyph
        sweep?.cancel()
        item.button?.image = DroneRadar.image(status.glyph)
        guard status.glyph == .sweeping, !screensSleeping, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        sweep = Task { [weak self] in
            var frame = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(15))
                } catch { return }
                frame = (frame + 1) % DroneRadar.frameCount
                self?.item.button?.image = DroneRadar.image(.sweeping, frame: frame)
            }
        }
    }
}

@Observable
@MainActor
final class DroneMenuModel {
    let worker = DroneLocalWorker()
    let computerName = DroneMachineIdentity.current().displayName
    var status = DroneMenuStatus.checking
    var error: String?
    private(set) var busy = false
    private(set) var waitingForIdle = false
    var onUpdate: (() -> Void)?
    @ObservationIgnored private var monitoring: Task<Void, Never>?
    private var expanded = false
    private var consecutiveUnhealthy = 0

    func monitor(expanded: Bool = false) {
        self.expanded = expanded
        stopMonitoring()
        guard !busy else { return }
        monitoring = Task { [weak self, worker] in
            while !Task.isCancelled {
                let snapshot = await worker.read()
                guard !Task.isCancelled, let self else { return }
                apply(snapshot)
                if (snapshot.response?.controlAPIVersion ?? 1) >= 2 {
                    do {
                        for try await _ in await worker.statusChanges(includeTelemetry: expanded) {
                            guard !Task.isCancelled else { return }
                            let updated = await worker.read()
                            guard !Task.isCancelled else { return }
                            apply(updated)
                        }
                    } catch {
                        if Task.isCancelled { return }
                    }
                }
                // Older workers and unavailable sockets have no event stream. Reconnect with backoff.
                do {
                    try await Task.sleep(for: .seconds(snapshot.response == nil ? 10 : (expanded ? 1 : 3)))
                } catch { return }
            }
        }
    }

    private func apply(_ snapshot: DroneMenuStatus) {
        consecutiveUnhealthy = snapshot.phase == .unhealthy ? min(2, consecutiveUnhealthy + 1) : 0
        guard snapshot.phase != .unhealthy || consecutiveUnhealthy >= 2 else { return }
        if status != snapshot { status = snapshot; onUpdate?() }
    }

    func stopMonitoring() {
        monitoring?.cancel()
        monitoring = nil
    }

    var activityDescription: String {
        guard let response = status.response, let activity = response.activity else { return "Worker activity is unavailable." }
        return "Connected Pilot Macs: " + String(response.controllers?.count ?? 0) + " · Active jobs: " + String(activity.runningJobs)
            + " · Open terminals: " + String(activity.liveTerminals)
    }

    func cancelIdleWait() {
        guard waitingForIdle else { return }
        waitingForIdle = false
    }

    func perform(_ action: DroneLocalWorker.Action, afterDrain: Bool = false, onSuccess: (() -> Void)? = nil) {
        guard !busy else { return }
        stopMonitoring()
        busy = true
        error = nil
        Task {
            defer {
                waitingForIdle = false
                busy = false
                monitor(expanded: expanded)
            }
            do {
                if afterDrain {
                    let wasDraining = status.response?.drainRequested == true
                    waitingForIdle = true
                    try await worker.perform(.control(DroneControlRequest(command: "drain-stop")))
                    while waitingForIdle {
                        let snapshot = await worker.read()
                        apply(snapshot)
                        guard let response = snapshot.response, response.drainRequested == true, let activity = response.activity else {
                            error = "The worker stopped reporting a drain. The requested action was cancelled."
                            return
                        }
                        if activity.runningJobs == 0 && activity.liveTerminals == 0 && response.machineStatus == .draining { break }
                        try await Task.sleep(for: .seconds(1))
                    }
                    if !waitingForIdle {
                        try await worker.perform(.control(DroneControlRequest(command: wasDraining ? "drain" : "resume")))
                        return
                    }
                    waitingForIdle = false
                }
                try await worker.perform(action)
                onSuccess?()
            } catch DroneBootstrapError.brewNotFound {
                self.error = "Worker installed, but Homebrew wasn’t found to bootstrap the agent harnesses. Install Homebrew and try again."
            } catch let bootstrapError as DroneBootstrapError {
                self.error = "Worker installed, but \(DroneBootstrapErrorFormatter.describe(bootstrapError))."
            } catch {
                switch action {
                case .control: self.error = "The request failed or expired. Check the connection and try again."
                case .start: self.error = "Couldn’t start the worker. Check the logs or reinstall it in Settings."
                case .stop: self.error = "Couldn’t stop the worker. Check its status with drone doctor."
                case .configure: self.error = "Couldn’t install the worker. Check the folder and background item permissions."
                }
            }
        }
    }
}
