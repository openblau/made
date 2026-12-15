import SwiftUI

struct DroneSettings: View {
    let model: DroneMenuModel
    let finish: (Bool) -> Void
    @State private var folder: URL?
    @State private var permissions: Set<String>
    @State private var hasTmux = Self.tmuxAvailable
    @State private var confirmRestart = false

    init(model: DroneMenuModel, finish: @escaping (Bool) -> Void) {
        self.model = model
        self.finish = finish
        _folder = State(initialValue: model.status.workspace)
        let installed = model.status.permissions
        _permissions = State(initialValue: installed.isEmpty ? ["jobs"] : Set(installed))
    }

    private static var tmuxAvailable: Bool {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private let options = DronePermissionsPolicy.validNames

    var body: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.medium) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Run work on this Mac").font(.title2.weight(.semibold))
                    Text("The worker starts at login and keeps running when you quit the menu bar app.")
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Workspace").font(.headline)
                HStack {
                    Label(folder?.path(percentEncoded: false) ?? "Choose a project folder", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(folder?.path ?? "")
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
                Text("You choose what to grant each Pilot when pairing. Jobs, agents and terminals run as your user and can access files outside this folder.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(LiquidGlassMetrics.Spacing.medium)
            .groupedSurface()
            if !hasTmux {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Install tmux in Terminal to enable Drone.", systemImage: "exclamationmark.triangle")
                    HStack {
                        Text("brew install tmux").font(.body.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button("Check Again") { hasTmux = Self.tmuxAvailable }
                    }
                }
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction)
                Button(model.status.installed ? "Apply & Restart…" : "Install & Start") {
                    if model.status.installed { confirmRestart = true } else { install() }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(folder == nil || permissions.isEmpty || !hasTmux)
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .disabled(model.busy)
        .padding(24)
        .frame(width: 480, alignment: .leading)
        .background { PanelGlow().ignoresSafeArea() }
        .fixedSize(horizontal: false, vertical: true)
        .alert("Restart this worker?", isPresented: $confirmRestart) {
            Button("Cancel", role: .cancel) {}
            Button("Apply & Restart", role: .destructive) { install() }
        } message: {
            Text("This installs the bundled worker with these settings. It disconnects Pilot and interrupts running jobs.")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose Workspace"
        if panel.runModal() == .OK { folder = panel.url?.resolvingSymlinksInPath() }
    }

    private func install() {
        guard let folder else { return }
        hasTmux = Self.tmuxAvailable
        guard hasTmux else { return }
        model.perform(.configure(folder, options.filter(permissions.contains))) { finish(true) }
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
