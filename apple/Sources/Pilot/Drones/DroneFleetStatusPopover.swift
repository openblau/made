import AppKit

@MainActor
final class DroneFleetStatusPopover: NSViewController {
    private let store: DroneStore
    private let observation = NativeSettingsObservation()
    private let rows = shellStack([], spacing: 8)
    private var fetching: Set<String> = []
    private var error: String?

    init(store: DroneStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = rows
        rows.alignment = .leading
        rows.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        rows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])
        scroll.setAccessibilityIdentifier("drone.fleet-popover")
        view = scroll
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        observation.start { [weak self] in self?.refresh() }
    }
    override func viewDidDisappear() { super.viewDidDisappear(); observation.stop() }

    private func refresh() {
        rows.arrangedSubviews.forEach { rows.removeArrangedSubview($0); $0.removeFromSuperview() }
        let records = store.records
        let online = records.filter { store.states[$0.id]?.isConnected == true }
        let busy = online.count { store.machineStatuses[$0.id] == .busy }
        let draining = online.count { store.machineStatuses[$0.id] == .draining }
        rows.addArrangedSubview(shellLabel("Drone fleet"))
        rows.addArrangedSubview(shellLabel("\(online.count) online · \(busy) busy · \(draining) draining", secondary: true))
        for record in records {
            let drained = store.machineStatuses[record.id] == .draining
            let button = ShellActionButton(drained ? "Resume" : "Drain", symbol: nil) { [weak self] in
                guard let self else { return }
                do {
                    if drained { store.resumeDrone(record.id) } else { try store.markDroneDraining(record.id) }
                    error = nil
                } catch { self.error = error.localizedDescription }
                refresh()
            }
            button.isEnabled = store.states[record.id]?.isConnected == true
            addRow(record.name, actions: [button])
        }
        if !store.queuedWork.isEmpty {
            rows.addArrangedSubview(shellLabel("Queued work"))
            for item in store.queuedWork {
                rows.addArrangedSubview(shellLabel("\(item.position). \(item.request.requiredHarness ?? "Job") · \(item.request.workspaceId)", secondary: true))
            }
        }
        let harvests = store.availableHarvests.values.sorted { $0.createdAt > $1.createdAt }
        if !harvests.isEmpty { rows.addArrangedSubview(shellLabel("Ready to download")) }
        for artifact in harvests {
            guard let host = store.harvestOrigins[artifact.jobId] else { continue }
            let download = ShellActionButton("Download", symbol: nil) { [weak self] in self?.chooseDestination(artifact, host: host) }
            download.isEnabled = store.states[host]?.isConnected == true && !fetching.contains(artifact.jobId)
            let dismiss = ShellActionButton("Dismiss", symbol: nil) { [weak self] in self?.store.dismissHarvest(artifact, from: host) }
            let label = artifact.includedPaths.first ?? artifact.jobId
            addRow(label, actions: [download, dismiss])
        }
        if let error { rows.addArrangedSubview(shellLabel(error, secondary: true)) }
        preferredContentSize = NSSize(width: 360, height: min(460, max(100, rows.fittingSize.height)))
    }

    private func addRow(_ name: String, actions: [NSView]) {
        let label = shellLabel(name)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = name
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = shellStack([label] + actions, orientation: .horizontal, spacing: 6)
        rows.addArrangedSubview(line)
        line.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -28).isActive = true
    }

    private func chooseDestination(_ artifact: DroneHarvestArtifact, host: UUID) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "harvest-" + String(artifact.jobId.prefix(12)) + ".tar"
        panel.begin { [self] answer in
            guard answer == .OK, let url = panel.url, fetching.insert(artifact.jobId).inserted else { return }
            refresh()
            Task {
                defer { fetching.remove(artifact.jobId); refresh() }
                do {
                    guard store.availableHarvests[artifact.jobId] == artifact, store.harvestOrigins[artifact.jobId] == host,
                          let remote = store.terminalClient(for: host) as? DroneRemoteTerminalClient else { throw DroneFleetOffloadError.droneNotConnected(host) }
                    let lease = try await remote.fleetLease(permissions: ["files"])
                    _ = try await store.fetchHarvestArchive(artifact, from: host, lease: lease, to: url)
                } catch {
                    self.error = error.localizedDescription
                    if view.window == nil { NSAlert(error: error).runModal() }
                }
            }
        }
    }
}
