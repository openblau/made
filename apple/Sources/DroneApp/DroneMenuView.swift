import SwiftUI

struct DroneMenuView: View {
    let model: DroneMenuModel
    let openSettings: () -> Void
    @State private var confirmingStop = false

    private var status: DroneMenuStatus { model.status }
    private var needsSetup: Bool { status.phase == .setup || status.phase == .disabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let response = status.response, response.executionEnabled, status.phase != .incompatible {
                VStack(spacing: LiquidGlassMetrics.Spacing.small) {
                    counters(response)
                    if let names = response.managedBy, !names.isEmpty {
                        Text("Managed by " + names.joined(separator: ", "))
                            .help(response.policyDigest ?? "")
                    }
                    if status.approvals.isEmpty {
                        Divider()
                        DroneResourceMeters(cpu: response.cpuFraction, memory: response.memoryFraction)
                    }
                }
                .padding(LiquidGlassMetrics.Spacing.small)
                .groupedSurface()
            }
            if let request = status.approvals.first {
                DronePairingCard(model: model, request: request)
                    .id(request.requestID)
            } else if !status.description.isEmpty {
                Text(status.description)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let workspace = status.workspace, !needsSetup {
                Button {
                    NSWorkspace.shared.open(workspace)
                } label: {
                    Label(workspace.path(percentEncoded: false).replacingHomeDirectory, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help("Open workspace in Finder")
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                controls
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 364, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.busy && !model.waitingForIdle)
        .onAppear { model.monitor(expanded: true) }
        .onDisappear {
            confirmingStop = false
            model.monitor()
        }
        .onChange(of: status.phase) { _, phase in
            if phase == .stopped || phase == .setup { confirmingStop = false }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 42, height: 42)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Drone").font(.title3.weight(.semibold))
                Text(status.displayName ?? model.computerName).foregroundStyle(.secondary).font(.callout).lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.busy {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(status.phase.rawValue).font(.callout.weight(.medium))
                }
                .padding(.vertical, 5).padding(.horizontal, 9)
                .background(statusColor.opacity(0.12), in: Capsule())
                .fixedSize()
            }
        }
    }

    private var statusColor: Color {
        switch status.phase {
        case .checking, .setup, .stopped, .disabled: .secondary
        case .unhealthy, .incompatible, .draining: .orange
        case .listening, .waiting: .blue
        case .connected, .working, .syncing: .green
        }
    }

    private func counters(_ response: DroneControlResponse) -> some View {
        HStack(spacing: 0) {
            counter("Pilot Macs", symbol: "desktopcomputer", count: response.controllers?.count)
            Divider()
            counter("Active jobs", symbol: "gearshape.2", count: response.activity?.runningJobs)
            Divider()
            counter("Terminals", symbol: "terminal", count: response.activity?.liveTerminals)
                .help(response.activity.map { "\($0.attachedTerminals) attached of \($0.liveTerminals) open" }
                      ?? "Activity counts require an updated worker")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func counter(_ title: String, symbol: String, count: Int?) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(.tint).accessibilityHidden(true)
                Text(count.map(String.init) ?? "—").font(.title3.weight(.semibold)).monospacedDigit()
            }
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(count.map(String.init) ?? "Unavailable")
    }

    @ViewBuilder private var controls: some View {
        if needsSetup {
            Button(action: openSettings) {
                Text("Set Up Drone…").frame(maxWidth: .infinity)
            }.buttonStyle(.glassProminent).controlSize(.large)
        } else if status.phase == .stopped {
            Button { model.perform(.start) } label: {
                Label("Start Worker", systemImage: "play.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        } else if status.installed {
            if confirmingStop {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Stop the worker?").fontWeight(.semibold)
                    Text(model.activityDescription)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { confirmingStop = false }
                        Button("Drain & Stop when idle") {
                            confirmingStop = false
                            model.perform(.stop, afterDrain: true)
                        }
                        Button("Stop Worker", role: .destructive) {
                            confirmingStop = false
                            model.perform(.stop)
                        }
                    }
                }
            } else {
                HStack {
                    if !model.waitingForIdle, let machine = status.response?.machineStatus {
                        let paused = status.response?.drainRequested == true || machine == .draining
                        Button(paused ? "Resume Jobs" : "Pause New Jobs",
                               systemImage: paused ? "play.fill" : "pause.fill") {
                            model.perform(.control(DroneControlRequest(command: paused ? "resume" : "drain")))
                        }
                    }
                    if model.waitingForIdle {
                        Button("Cancel pending stop", systemImage: "xmark.circle") { model.cancelIdleWait() }
                    } else {
                        Button("Stop Worker…", systemImage: "stop.fill") { confirmingStop = true }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if !needsSetup {
                Button("Settings…", systemImage: "gear", action: openSettings)
                    .keyboardShortcut(",")
            }
            if status.installed {
                Button("Logs", systemImage: "doc.text.magnifyingglass") {
                    NSWorkspace.shared.open(model.worker.paths.logs)
                }.help("Show worker logs in Finder")
            }
            Spacer()
            Button("Quit Drone") { NSApp.terminate(nil) }
                .help("Quit the menu bar app and keep the worker running")
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .font(.callout)
    }
}

private struct DroneResourceMeters: View {
    let cpu: Double?
    let memory: Double?

    var body: some View {
        HStack(spacing: 20) {
            meter("CPU", value: cpu)
            meter("Memory", value: memory)
        }
        .help("System-wide CPU and memory use on this Mac")

    }

    private func meter(_ title: String, value: Double?) -> some View {
        VStack(spacing: 5) {
            let percentage = value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(percentage).monospacedDigit()
            }.font(.callout)
            ProgressView(value: value ?? 0).controlSize(.small).tint(.green)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DronePairingCard: View {
    let model: DroneMenuModel
    let request: DroneApprovalSummary
    @State private var selected: Set<String>

    init(model: DroneMenuModel, request: DroneApprovalSummary) {
        self.model = model
        self.request = request
        _selected = State(initialValue: Set(model.status.permissions))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(request.isKeyChange ? "Pilot identity changed" : "Pair with Pilot",
                  systemImage: request.isKeyChange ? "exclamationmark.shield" : "lock.shield")
                .font(.headline).foregroundStyle(request.isKeyChange ? Color.orange : .primary)
            Text("Only approve if this code matches the one shown in Pilot.")
                .fixedSize(horizontal: false, vertical: true)
            Text(request.verificationCode)
                .font(.system(size: 23, weight: .semibold, design: .monospaced))
                .frame(maxWidth: .infinity).textSelection(.enabled)
            if !model.status.permissions.isEmpty {
                Text("Allow this Pilot to use").font(.callout).foregroundStyle(.secondary)
                DronePermissionPicker(options: model.status.permissions, selected: $selected)
            }
            HStack {
                Spacer()
                Button("Reject") { respond(approve: false) }
                    .buttonStyle(.glass)
                Button(selected.isEmpty ? "Pair Without Access" : "Pair") { respond(approve: true) }
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(12)
        .groupedSurface()
    }

    private func respond(approve: Bool) {
        guard model.status.approvals.first == request else { return }
        let grants = model.status.permissions.filter(selected.contains)
        model.perform(.control(DroneControlRequest(
            command: approve ? "approve" : "reject", requestID: request.requestID,
            permissions: approve && !grants.isEmpty ? grants : nil
        )))
    }
}

private extension String {
    var replacingHomeDirectory: String { (self as NSString).abbreviatingWithTildeInPath }
}
