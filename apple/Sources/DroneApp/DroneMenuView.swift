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
                counters(response)
                if status.approvals.isEmpty { DroneResourceMeters() }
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
            controls
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 336, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.busy)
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
                Text(model.computerName).foregroundStyle(.secondary).font(.callout).lineLimit(1)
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
        .padding(.vertical, 12)
        .fixedSize(horizontal: false, vertical: true)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
    }

    private func counter(_ title: String, symbol: String, count: Int?) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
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
            }.buttonStyle(.borderedProminent).controlSize(.large)
        } else if status.phase == .stopped {
            Button("Start Worker", systemImage: "play.fill") { model.perform(.start) }
                .buttonStyle(.borderedProminent)
        } else if status.installed {
            if confirmingStop {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Stop the worker?").fontWeight(.semibold)
                    Text("This disconnects Pilot and interrupts running jobs. The worker starts again at login.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { confirmingStop = false }
                        Button("Stop Worker", role: .destructive) {
                            confirmingStop = false
                            model.perform(.stop)
                        }
                    }
                }
            } else {
                HStack {
                    if let machine = status.response?.machineStatus {
                        let paused = status.response?.drainRequested == true || machine == .draining
                        Button(paused ? "Resume Jobs" : "Pause New Jobs",
                               systemImage: paused ? "play.fill" : "pause.fill") {
                            model.perform(.control(DroneControlRequest(command: paused ? "resume" : "drain")))
                        }
                    }
                    Button("Stop Worker…", systemImage: "stop.fill") { confirmingStop = true }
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
        .buttonStyle(.plain)
        .font(.callout)
    }
}

private struct DroneResourceMeters: View {
    @State private var usage = DroneMacUsage()

    var body: some View {
        HStack(spacing: 20) {
            meter("CPU", value: usage.cpu)
            meter("Memory", value: usage.memory)
        }
        .help("System-wide CPU and memory use on this Mac")
        .task {
            var sample = DroneMacUsage()
            while !Task.isCancelled {
                sample.sample()
                usage = sample
                do {
                    try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(150))
                } catch { return }
            }
        }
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
    @State private var selected = Set<String>()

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
                Button(selected.isEmpty ? "Pair Only" : "Pair & Grant") { respond(approve: true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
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
