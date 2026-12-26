import SwiftUI

struct DroneSettings: View {
    let model: DroneMenuModel
    let finish: (Bool) -> Void
    @State private var displayName: String
    @State private var folder: URL
    @State private var permissions: Set<String>
    @State private var hasTmux = true
    @State private var loaded = false
    @State private var installAgentTools = false
    @State private var enrollToken = ""
    @State private var confirmRestart = false

    init(model: DroneMenuModel, finish: @escaping (Bool) -> Void) {
        self.model = model
        self.finish = finish
        _displayName = State(initialValue: model.status.displayName ?? model.computerName)
        _folder = State(initialValue: model.status.workspace ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        _permissions = State(initialValue: Set(model.status.permissions))
    }

    private let options = DronePermissionsPolicy.validNames

    var body: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.medium) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Run work on this Mac").font(.title2.weight(.semibold))
                    Text(
                        "The worker starts at login and keeps running when you quit the menu bar app."
                    )
                    .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Name").font(.headline)
                TextField(model.computerName, text: $displayName)
                    .textFieldStyle(.roundedBorder)
                Text("Shown in Pilot when discovering this Mac on your local network.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(LiquidGlassMetrics.Spacing.medium)
            .groupedSurface()
            VStack(alignment: .leading, spacing: 8) {
                Text("Workspace").font(.headline)
                HStack {
                    Label(folder.path(percentEncoded: false), systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                    Spacer()
                    Button("Choose…") { chooseFolder() }
                }
            }
            .padding(LiquidGlassMetrics.Spacing.medium)
            .groupedSurface()
            VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.small) {
                Label("Allowed access", systemImage: "lock.shield")
                    .font(.headline)
                DronePermissionPicker(options: options, selected: $permissions)
                Text("A paired Pilot can use these. Jobs, agents and terminals run as your user and can access files outside this folder.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(LiquidGlassMetrics.Spacing.medium)
            .groupedSurface()
            VStack(alignment: .leading, spacing: 8) {
                Text("Auto-pair token (optional)").font(.headline)
                TextField("blau-drone-enroll-v1:…", text: $enrollToken)
                    .textFieldStyle(.roundedBorder)
                Text("Paste from Pilot → Settings → Drones to auto-pair and reconnect automatically on restart.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(LiquidGlassMetrics.Spacing.medium)
            .groupedSurface()
            if !model.status.bootstrapped {
                Toggle("Install optional agent tools with Homebrew", isOn: $installAgentTools)
                    .toggleStyle(.checkbox)
            }
            if !hasTmux {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Install tmux in Terminal to enable Drone.", systemImage: "exclamationmark.triangle")
                    HStack {
                        Text("brew install tmux").font(.body.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button("Check Again") { Task { hasTmux = await model.worker.settingsDefaults().backendAvailable } }
                    }
                }
            }
            if let error = model.error {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(
                        installAgentTools
                            ? "Installing worker and agent tools…"
                            : "Applying settings…"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction)
                Button(model.status.installed ? "Apply & Restart…" : "Install & Start") {
                    if model.status.installed { confirmRestart = true } else { install() }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(permissions.isEmpty || !hasTmux)
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .task {
            let defaults = await model.worker.settingsDefaults()
            guard !Task.isCancelled else { return }
            if model.status.workspace == nil { folder = defaults.folder }
            permissions = Set(defaults.permissions)
            hasTmux = defaults.backendAvailable
            loaded = true
        }
        .disabled(model.busy || !loaded)
        .padding(24)
        .frame(width: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .alert("Restart this worker?", isPresented: $confirmRestart) {
            Button("Cancel", role: .cancel) {}
            Button("Drain & Restart when idle") { install(afterDrain: true) }
            Button("Apply & Restart", role: .destructive) { install() }
        } message: {
            Text(model.activityDescription)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose Workspace"
        if panel.runModal() == .OK, let selected = panel.url { folder = selected.resolvingSymlinksInPath() }
    }

    private func install(afterDrain: Bool = false) {
        guard hasTmux else { return }
        let trimmed = DroneMachineIdentity.sanitizeDisplayName(displayName)
        let customName = (trimmed == nil || (model.status.displayName == nil && trimmed == model.computerName))
            ? nil : trimmed
        let trimmedToken = enrollToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty,
           (try? DroneTrustedControllerParser.parseTrustedControllerSpec(
               trimmedToken, permissions: options.filter(permissions.contains)
           )) == nil {
            model.error = "Invalid auto-pair token. Copy the command or token from Pilot → Settings → Drones."
            return
        }
        model.perform(.configure(
            folder, options.filter(permissions.contains), customName,
            installAgentTools: installAgentTools,
            enrollToken: trimmedToken.isEmpty ? nil : trimmedToken
        ), afterDrain: afterDrain) { finish(true) }
    }
}

struct DronePermissionPicker: View {
    let options: [String]
    @Binding var selected: Set<String>

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]) {
            ForEach(options, id: \.self) { permission in
                Toggle(permission == "git" ? "Git" : permission.capitalized, isOn: Binding(
                    get: { selected.contains(permission) },
                    set: { isOn in
                        if isOn { selected.insert(permission) } else { selected.remove(permission) }
                    }
                ))
            }
        }
        .toggleStyle(.checkbox)
    }
}
