import AppKit

@MainActor
final class DroneSettingsViewController: NSViewController {
    private let store: DroneStore
    private let runsDiscovery: Bool
    private let observation = NativeSettingsObservation()
    private let body = NativeSettingsUI.column()
    private let saved = NativeSettingsGroupView()
    private let transfers = NativeSettingsGroupView()
    private lazy var transferSection = NativeSettingsUI.group("Active Transfers", box: transfers)
    private var transferOrder: [DroneTransferCenter.ID] = []
    private var transferLabels: [DroneTransferCenter.ID: NSTextField] = [:]
    private let autoPair = NativeSettingsGroupView()
    private let discovered = NativeSettingsGroupView()
    private let pairingHelp = NativeSettingsGroupView()
    private let errors = NativeSettingsUI.label("", color: .systemOrange)
    private let savedHeading = NativeSettingsUI.label("", weight: .bold)
    private let autoPairStatus = NativeSettingsUI.label("", size: 11, color: .secondaryLabelColor)
    private let discoveryStatus = NativeSettingsUI.label("", size: 11, color: .secondaryLabelColor)
    private var discoveryRow: NSView?
    private var savedRowsInstalled = false
    private var discoveredRowsInstalled = false
    private var rows: [UUID: NativeDroneRow] = [:]
    private var recordOrder: [UUID] = []
    private var candidates: [DroneDiscoveryCandidate] = []
    private var actionError: String?

    init(store: DroneStore, runsDiscovery: Bool = true) {
        self.store = store
        self.runsDiscovery = runsDiscovery
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        NativeSettingsUI.fillWidth(errors, in: body)
        let savedSection = NativeSettingsUI.group(savedHeading, box: saved)
        savedSection.toolTip = "Offline and unauthorized Drones stay listed. Pilot never substitutes Local when a Drone is unavailable."
        NativeSettingsUI.fillWidth(savedSection, in: body)
        NativeSettingsUI.fillWidth(transferSection, in: body)
        let copyAutoPair = NativeSettingsButton("Copy Setup Command") { [weak self] in self?.copyAutoPairCommand() }
        copyAutoPair.toolTip = "Copy a command that installs or updates Drone on another Mac, allows terminals, jobs, files, and Git, and pairs it "
            + "with this Pilot. It restarts an existing Drone. It contains a secret token."
        let copyAgentSetup = NativeSettingsButton("Copy Agent Setup Command") { [weak self] in
            guard let self else { return }
            do {
                Self.copy(try self.store.agentSetupCommand())
                self.actionError = nil
            } catch {
                self.actionError = "Could not prepare the agent installer and pairing token."
            }
            self.refresh()
        }
        copyAgentSetup.toolTip = "Install Drone, Claude Code, Codex, Kimi, Grok and the chat adapters, then pair this Mini with Pilot."
        let rotateAutoPair = NativeSettingsButton("Rotate Token…") { [weak self] in self?.confirmRotateAutoPairToken() }
        rotateAutoPair.toolTip = "Invalidate previously copied enrollment tokens for new Drones."
        let update = AgentChatDroneRun.updateCommand
        let updateLabel = NativeSettingsUI.label(update, size: 11, color: .secondaryLabelColor, selectable: true)
        updateLabel.font = .monospacedSystemFont(ofSize: updateLabel.font?.pointSize ?? 11, weight: .regular)
        let copyUpdate = NativeSettingsButton("Copy Update Command") { Self.copy(update) }
        copyUpdate.toolTip = "Copy a command that installs the newest Drone on a Mac that is already paired. It keeps its pairings and settings. "
            + "Let active jobs finish first, because it restarts the Drone."
        autoPair.setRows([
            NativeSettingsUI.formRow(
                "One-Command Setup",
                subtitle: autoPairStatus,
                icon: "key.radiowaves.forward",
                accessories: [copyAutoPair, rotateAutoPair]
            ),
            NativeSettingsUI.formRow("Agent-Ready Mini", icon: "terminal", accessories: [copyAgentSetup]),
            NativeSettingsUI.formRow("Update a Drone", subtitle: updateLabel, icon: "arrow.down.circle", accessories: [copyUpdate]),
        ])
        let autoPairSection = NativeSettingsUI.group("Add or Update a Drone", box: autoPair)
        NativeSettingsUI.fillWidth(autoPairSection, in: body)
        let command = "drone pair"
        let commandLabel = NativeSettingsUI.label(command, selectable: true)
        commandLabel.usesMonospacedFont = true
        let copy = NativeSettingsButton("Copy Command") { Self.copy(command) }
        let hint = NativeSettingsUI.label(
            "To pair by comparing codes instead, approve in the Drone menu bar app or run this command on the Drone Mac.",
            size: 11, color: .secondaryLabelColor
        )
        pairingHelp.setRows([NativeSettingsUI.formRow(commandLabel, subtitle: hint, icon: "terminal", accessories: [copy])])
        NativeSettingsUI.fillWidth(pairingHelp, in: body)
        let retry = NativeSettingsButton("Rescan") { [weak self] in self?.store.discovery.retry() }
        retry.toolTip = "Look for nearby Drones"
        let add = NativeSettingsButton("Add by Address…") { [weak self] in self?.addManual() }
        add.toolTip = "Add a Drone by LAN IP, Tailscale IP (100.x.y.z / fd7a:…), or MagicDNS hostname over Noise-encrypted TCP."
        discoveryRow = NativeSettingsUI.formRow("Local Network & Tailscale", subtitle: discoveryStatus, icon: "network", accessories: [retry, add])
        let domain = NativeSettingsButton("Set MagicDNS Domain…") { [weak self] in self?.editTailnetDomain() }
        NativeSettingsUI.fillWidth(NativeSettingsUI.formRow("Tailnet", icon: "network", accessories: [domain]), in: body)
        let discover = NativeSettingsUI.group("Discover", box: discovered)
        discover.toolTip = "Bonjour names, addresses, and protocol advertisements are hints only. A Drone becomes connected only after authenticated identity and capability negotiation."
        NativeSettingsUI.fillWidth(discover, in: body)
        view = NativeSettingsUI.page(body)
        refresh()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if runsDiscovery { store.startDiscovery() }
        observation.start { [weak self] in self?.refresh() }
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        observation.stop()
        if runsDiscovery { store.stopDiscovery() }
    }

    func refresh() {
        guard isViewLoaded else { return }
        errors.stringValue = [store.persistenceError, actionError].compactMap { $0 }.joined(separator: "\n")
        errors.isHidden = errors.stringValue.isEmpty
        savedHeading.stringValue = "Saved Drones (\(store.records.count)/\(DroneLimits.maxPairedWorkers))"
        refreshTransfers()
        let records = store.records
        let ids = records.map(\.id)
        if ids != recordOrder || !savedRowsInstalled {
            savedRowsInstalled = true
            rows = rows.filter { ids.contains($0.key) }
            var savedRows: [NSView] = []
            if records.isEmpty {
                savedRows.append(NativeSettingsUI.formRow(NativeSettingsUI.label("No saved Drones", color: .secondaryLabelColor)))
            }
            for record in records {
                let row = rows[record.id] ?? NativeDroneRow(
                    id: record.id, store: store,
                    rename: { [weak self] in self?.rename(id: record.id) },
                    signIn: { [weak self] in self?.signIn(id: record.id) },
                    diagnostics: { [weak self] in self?.showDiagnostics(id: record.id) },
                    forget: { [weak self] in self?.forget(id: record.id) }
                )
                rows[record.id] = row
                savedRows.append(row)
            }
            saved.setRows(savedRows)
            recordOrder = ids
        }
        for record in records {
            rows[record.id]?.update(
                record: record,
                state: store.states[record.id] ?? .pairing,
                machineStatus: store.machineStatuses[record.id],
                activeJobId: store.activeJobIDs[record.id],
                benchmark: store.benchmarks[record.id],
                forgetting: store.forgettingIDs.contains(record.id)
            )
        }
        switch store.discovery.browseState {
        case .idle: discoveryStatus.stringValue = "Waiting for discovery…"
        case .browsing: discoveryStatus.stringValue = "Browsing the local network"
        case .needsPermission(let message), .failed(let message): discoveryStatus.stringValue = message
        }
        if let tag = store.activeFleetTag {
            autoPairStatus.stringValue = "Active (fleet \(tag)). Drones enrolled with your token auto-pair and reconnect on restart."
        } else {
            autoPairStatus.stringValue = "Run one command on another Mac to install Drone, pair it, and use its terminal here. No codes to compare."
        }
        let available = store.availableCandidates
        pairingHelp.isHidden = !records.isEmpty && available.isEmpty && !rows.values.contains { $0.showsPairingHelp }
        if available != candidates || !discoveredRowsInstalled {
            discoveredRowsInstalled = true
            candidates = available
            var discoveredRows: [NSView] = discoveryRow.map { [$0] } ?? []
            for candidate in available {
                let subtitle = Self.discoverySubtitle(for: candidate, in: available)
                discoveredRows.append(NativeSettingsUI.formRow(
                    Self.displayName(candidate.displayName),
                    subtitle: NativeSettingsUI.label(subtitle, size: 11, color: .secondaryLabelColor),
                    icon: "desktopcomputer",
                    accessories: [NativeSettingsButton("Pair") { [weak self] in self?.pair(candidate) }]
                ))
            }
            discovered.setRows(discoveredRows)
        }
    }

    private func refreshTransfers() {
        let center = DroneTransferCenter.shared
        let entries = center.active.values.sorted { $0.progress.started < $1.progress.started }
        transferSection.isHidden = entries.isEmpty
        let ids = entries.map(\.id)
        if ids != transferOrder {
            transferLabels = [:]
            transfers.setRows(entries.map { entry in
                let label = NativeSettingsUI.label("", size: 11, color: .secondaryLabelColor)
                transferLabels[entry.id] = label
                let name = (entry.root as NSString).lastPathComponent
                let cancel = NativeSettingsButton("Cancel") { center.cancel(entry.id) }
                return NativeSettingsUI.formRow(name, subtitle: label, icon: "arrow.up.arrow.down", accessories: [cancel])
            })
            transferOrder = ids
        }
        for entry in entries {
            let drone = store.records.first { $0.id == entry.id.droneID }?.name ?? "Drone"
            let progress = entry.progress.total > 0 ? entry.progress.summary() : "Preparing…"
            transferLabels[entry.id]?.stringValue = "\(drone) · \(entry.kind.rawValue.capitalized) · \(progress)"
        }
    }

    static func displayName(_ value: String) -> String {
        guard DroneRecord.isLegacyGeneratedName(value) else { return value }
        return "Drone \(value.dropFirst("drone-".count).prefix(8))"
    }

    static func discoverySubtitle(
        for candidate: DroneDiscoveryCandidate,
        in available: [DroneDiscoveryCandidate]
    ) -> String {
        var parts: [String] = []
        if let host = candidate.hostName, !host.isEmpty,
           host.caseInsensitiveCompare(candidate.displayName) != .orderedSame {
            parts.append(host)
        }
        if !candidate.hardware.displayText.isEmpty {
            parts.append(candidate.hardware.displayText)
        }
        let sameNamePeers = available.filter {
            $0.displayName.caseInsensitiveCompare(candidate.displayName) == .orderedSame
        }
        if sameNamePeers.count > 1 {
            let needsTag = candidate.hostName == nil || sameNamePeers.filter {
                ($0.hostName ?? "").caseInsensitiveCompare(candidate.hostName ?? "") == .orderedSame
            }.count > 1
            if needsTag, case .bonjour(let serviceName, _, _) = candidate.endpoint {
                let tag = String(serviceName.suffix(6))
                if !tag.isEmpty {
                    parts.append("ID \(tag)")
                }
            }
        }
        if candidate.advertisedProtocolVersions.isEmpty {
            parts.append("Unverified")
        } else {
            let versions = candidate.advertisedProtocolVersions.map(String.init).joined(separator: ", ")
            parts.append("Unverified · protocol \(versions)")
        }
        return parts.joined(separator: " · ")
    }

    private func pair(_ candidate: DroneDiscoveryCandidate) {
        do { _ = try store.pair(candidate); actionError = nil } catch { actionError = Self.describe(error) }
        refresh()
    }

    private func addManual() {
        let defaultPortText = "\(DroneTailscaleResolver.defaultPort)"
        let form = NativeSettingsFormController(
            title: "Add Drone by Address",
            detail: "Enter a LAN host, Tailscale IP (100.x.y.z or fd7a:…), or MagicDNS hostname. All links use Noise-encrypted TCP and require pairing and pinned identity verification.",
            fields: [
                .init(title: "Display name (optional)", placeholder: "Mac mini"),
                .init(title: "Hostname, Tailscale IP, or MagicDNS", placeholder: "100.64.0.10 or mini.tailnet.ts.net"),
                .init(title: "Port (default \(defaultPortText))", placeholder: defaultPortText),
            ],
            confirmTitle: "Add and Pair"
        ) { [weak self] values in
            guard let self else { return "This settings window is no longer available." }
            do {
                _ = try self.store.addManual(name: values[0], host: values[1], port: values[2])
                self.actionError = nil
                return nil
            } catch { return Self.describe(error) }
        }
        presentAsSheet(form)
    }

    private func signIn(id: UUID) {
        Task {
            guard case .connected(let peer) = store.states[id], let record = store.records.first(where: { $0.id == id }),
                  record.verifiedIdentityFingerprint == peer.identityFingerprint else {
                actionError = "Reconnect the paired Mini to sync its agent sign-ins."
                refresh()
                return
            }
            UserDefaults.standard.set(peer.identityFingerprint, forKey: DroneStore.subscriptionPeerKey(id: id))
            guard let endpoint = DroneSubscription.endpoint(for: id, store: store) else { return }
            let shell = DroneShell(endpoint: endpoint)
            var results: [String] = []
            for provider in DroneSubscription.Provider.allCases where provider.controllerLogin {
                do {
                    _ = try await DroneSubscription.credential(provider)
                    let ready = try await shell.text(AgentChatDroneRun.Script.inLoginEnvironment(DroneSubscription.setup(provider)), timeout: .seconds(600))
                    results.append(provider.title + (ready == "ready" ? " · ready for job-scoped sign-in" : " · CLI setup failed on the Mini"))
                } catch {
                    results.append(provider.title + " · " + error.localizedDescription)
                }
            }
            actionError = nil
            refresh()
            let alert = NSAlert()
            alert.messageText = "Agent sign-ins on " + record.name
            alert.informativeText = results.joined(separator: "\n")
            if let window = view.window { _ = await alert.beginSheetModal(for: window) }
        }
    }

    private func rename(id: UUID) {
        guard let record = store.records.first(where: { $0.id == id }) else { return }
        let form = NativeSettingsFormController(
            title: "Rename Drone", fields: [.init(title: "Display name", value: record.name)], confirmTitle: "Save"
        ) { [weak self] values in
            guard let self else { return "This settings window is no longer available." }
            do { try self.store.rename(id: id, to: values[0]); self.actionError = nil; return nil } catch { return Self.describe(error) }
        }
        presentAsSheet(form)
    }

    private func editTailnetDomain() {
        let form = NativeSettingsFormController(title: "Tailnet MagicDNS Domain", detail: "Clear the field to remove the saved domain.",
            fields: [.init(title: "Domain", value: store.tailnetDomain ?? "", placeholder: "example.ts.net")], confirmTitle: "Save") { [weak self] values in
            guard let self else { return "This settings window is no longer available." }
            let text = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let domain = text.isEmpty ? nil : try DroneTailscaleResolver.validateTailnetDomain(text)
                Task {
                    do { try await store.setTailnetDomain(domain); actionError = nil } catch { actionError = Self.describe(error) }
                    refresh()
                }
                return nil
            } catch { return "Enter a valid MagicDNS domain." }
        }
        presentAsSheet(form)
    }

    private func forget(id: UUID) {
        guard let record = store.records.first(where: { $0.id == id }), let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Forget and Revoke Drone?"
        var impact = ["This closes " + record.name + ", removes its saved metadata, and deletes its local pairing pin. Remote sessions continue on the worker."]
        impact.append(contentsOf: TerminalCloseConfirmation.fleetDetails(store: store, droneID: id))
        if let state = store.machineStatuses[id], state == .busy { impact.append("The worker has an active job.") }
        alert.informativeText = impact.joined(separator: "\n")

        alert.alertStyle = .warning
        alert.addButton(withTitle: "Forget and Revoke")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { await self.store.forget(id: id) }
        }
    }

    private func showDiagnostics(id: UUID) {
        presentAsSheet(DroneDiagnosticsViewController(store: store, id: id))
    }

    private static func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    private func copyAutoPairCommand() {
        do {
            Self.copy(try store.autoPairCommand())
            actionError = nil
            refresh()
        } catch {
            actionError = "Could not create an auto-pair enrollment token."
            refresh()
        }
    }

    private func confirmRotateAutoPairToken() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Rotate Fleet Auto-Pair Token?"
        alert.informativeText = "Already-paired Drones keep reconnecting normally. Previously copied enrollment commands will no longer auto-pair new or reset Drones."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Rotate and Copy")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                _ = try self.store.rotateFleetEnrollmentToken()
                let command = try self.store.autoPairCommand()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                self.actionError = nil
            } catch {
                self.actionError = "Could not rotate the auto-pair enrollment token."
            }
            self.refresh()
        }
    }

    private static func describe(_ error: any Error) -> String {
        if let tailscaleError = error as? DroneTailscaleResolverError {
            switch tailscaleError {
            case .emptyHost, .hostTooLong, .invalidHost:
                return "Enter a valid LAN host, Tailscale IP (100.x.y.z or fd7a:…), or MagicDNS hostname."
            case .invalidPort:
                return "Enter a port from 1 to 65535 (or leave blank for \(DroneTailscaleResolver.defaultPort))."
            case .disallowedAddress:
                return "Unspecified, broadcast, and multicast addresses cannot be used as Drone endpoints."
            case .invalidTailnetDomain:
                return "Enter a valid Tailscale MagicDNS domain (for example tailnet.ts.net)."
            case .hostListFull(let limit):
                return "Pilot supports at most \(limit) saved Drone hosts."
            case .persistenceFailed:
                return "Pilot could not save the Tailscale Drone host list."
            }
        }
        switch error as? DroneRegistryError {
        case .invalidName: return "Enter a name between 1 and 80 UTF-8 bytes."
        case .invalidEndpoint:
            return "Enter a valid hostname, Tailscale IP, or MagicDNS address and a port from 1 to 65535."
        case .registryFull: return "Pilot supports at most \(DroneLimits.maxPairedWorkers) saved Drones."
        case .duplicateDrone: return "This discovered Drone is already saved."
        case .persistenceUnavailable: return "The saved registry is read-only because it could not be loaded."
        default: return "Pilot could not save the Drone registry. Check disk permissions and available space."
        }
    }
}

@MainActor
private final class NativeDroneRow: NSView {
    private let name = NativeSettingsUI.label("")
    private let summary = NativeSettingsUI.label("", size: 11, color: .secondaryLabelColor, selectable: true)
    private let status = NativeSettingsUI.label("", weight: .medium)
    private let detail = NativeSettingsUI.label("", size: 11, color: .secondaryLabelColor)
    private enum Action: Equatable {
        case none, reconnect, pairAgain
        case compare(DronePairingRequest), waiting(DronePairingRequest)
    }

    private let id: UUID
    private let store: DroneStore
    private let code = NativeSettingsUI.label("", size: 18, weight: .medium, selectable: true)
    private let controls = NativeSettingsUI.row([])
    private var action: Action = .none
    var showsPairingHelp: Bool {
        switch action {
        case .pairAgain, .compare, .waiting: true
        case .none, .reconnect: false
        }
    }

    private let drainButton = NativeSettingsButton("Drain") {}
    private let actionsButton = NSButton()
    private let actions: [() -> Void]
    private let menuItems: [NSMenuItem]

    init(id: UUID, store: DroneStore, rename: @escaping () -> Void, signIn: @escaping () -> Void, diagnostics: @escaping () -> Void, forget: @escaping () -> Void) {
        self.id = id
        self.store = store
        actions = [{ store.retry(id: id) }, diagnostics, rename, forget, {
            do {
                if store.states[id] == .paused { try store.resume(id: id) } else { try store.pause(id: id) }
            } catch { NSApp.presentError(error) }
        }, {
            do {
                if store.machineStatuses[id] == .draining { store.resumeDrone(id) } else { try store.markDroneDraining(id) }
            } catch { NSApp.presentError(error) }
        }, signIn]
        menuItems = ["Retry", "Diagnostics", "Rename…", "Forget and Revoke…", "Pause Connection", "Drain Worker", "Sync Agent Sign-Ins…"].map {
            NSMenuItem(title: $0, action: #selector(NativeDroneRow.performMenuAction(_:)), keyEquivalent: "")
        }
        super.init(frame: .zero)
        for (index, item) in menuItems.enumerated() {
            item.tag = index
            item.target = self
        }
        actionsButton.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Drone Actions")
        actionsButton.isBordered = false
        actionsButton.imagePosition = .imageOnly
        actionsButton.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        actionsButton.contentTintColor = .secondaryLabelColor
        actionsButton.toolTip = "Drone Actions"
        actionsButton.setAccessibilityLabel("Drone Actions")
        drainButton.target = self
        drainButton.action = #selector(toggleDrain)
        drainButton.setAccessibilityIdentifier("drone.worker-drain")
        actionsButton.target = self
        actionsButton.action = #selector(showActions)
        status.alignment = .right
        status.maximumNumberOfLines = 1
        summary.maximumNumberOfLines = 1
        summary.lineBreakMode = .byTruncatingMiddle
        code.usesMonospacedFont = true
        code.isHidden = true
        controls.setHuggingPriority(.required, for: .horizontal)
        controls.isHidden = true
        let subtitle = NativeSettingsUI.column([summary, code, detail], spacing: 2)
        for label in [summary, detail] { label.widthAnchor.constraint(equalTo: subtitle.widthAnchor).isActive = true }
        NativeSettingsUI.pin(NativeSettingsUI.formRow(name, subtitle: subtitle, icon: "desktopcomputer", status: status,
                                                      accessories: [controls, drainButton, actionsButton]), to: self)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func toggleDrain() { actions[5]() }

    @objc private func showActions() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menuItems.forEach { $0.menu?.removeItem($0); menu.addItem($0) }
        if let record = store.records.first(where: { $0.id == id }), let fingerprint = record.verifiedIdentityFingerprint {
            let item = NSMenuItem(title: "Use This Mac’s Agent Subscriptions", action: #selector(toggleSubscriptions), keyEquivalent: "")
            item.target = self
            item.state = UserDefaults.standard.string(forKey: DroneStore.subscriptionPeerKey(id: id)) == fingerprint ? .on : .off
            item.toolTip = "Allow this paired Mac to receive the provider login needed for a remote agent job."
            menu.insertItem(item, at: 3)
        }
        menu.insertItem(.separator(), at: 3)
        if action == .reconnect {
            // A previously verified Mac may have lost its approval. Keep
            // ordinary reconnect as the primary action while it is offline.
            let pair = NSMenuItem(title: "Pair Again", action: #selector(pairAgain), keyEquivalent: "")
            pair.target = self
            menu.insertItem(pair, at: 1)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: actionsButton.bounds.maxY + 4), in: actionsButton)
    }

    @objc private func toggleSubscriptions() {
        guard let fingerprint = store.records.first(where: { $0.id == id })?.verifiedIdentityFingerprint else { return }
        let key = DroneStore.subscriptionPeerKey(id: id)
        if UserDefaults.standard.string(forKey: key) == fingerprint {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(fingerprint, forKey: key)
        }
    }

    @objc private func pairAgain() {
        store.retry(id: id, requestPairing: true)
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }

    func update(
        record: DroneRecord,
        state: DroneConnectionState,
        machineStatus: DroneMachineStatus?,
        activeJobId: String?,
        benchmark: DroneThroughputBenchmarkResult?,
        forgetting: Bool
    ) {
        let shortName = DroneSettingsViewController.displayName(record.name)
        name.stringValue = shortName
        name.toolTip = record.name
        if shortName != record.name, let discoveryID = record.discoveryID,
           let candidate = store.discovery.candidates.first(where: { $0.id == discoveryID }),
           !DroneRecord.isLegacyGeneratedName(candidate.displayName) {
            name.stringValue = "\(candidate.displayName) · \(shortName)"
        }
        let endpoints = record.endpoints.map(\.displayText).filter { $0 != record.name }
        let link = state.isConnected ? store.diagnostics[id]?.routeSnapshot.map { $0.tailscalePathHint?.kind.rawValue ?? $0.interfaceType.rawValue } : nil
        let load = state.isConnected ? store.fleetSlotCapacity(on: id).map { "\($0) slots free" } : nil
        summary.stringValue = ([record.hardware.displayText] + endpoints.map(DroneSettingsViewController.displayName) + [link, load].compactMap { $0 })
            .filter { !$0.isEmpty }.joined(separator: " · ")
        summary.isHidden = summary.stringValue.isEmpty
        let presentation = Self.presentation(
            state,
            machineStatus: machineStatus,
            activeJobId: activeJobId,
            benchmark: benchmark
        )
        status.stringValue = presentation.0
        status.textColor = presentation.2
        // Healthy Drones need no explanation; problems keep their recovery hint.
        if case .connected = state {
            detail.stringValue = ""
            status.toolTip = presentation.1
        } else {
            detail.stringValue = presentation.1
            status.toolTip = nil
        }
        let next = forgetting ? .none : rowAction(state, record: record)
        updateControls(next)
        switch next {
        case .compare(let request):
            code.stringValue = request.verificationCode
            detail.stringValue = "Approve on both Macs only if the codes match."
            status.stringValue = ""
        case .waiting(let request):
            code.stringValue = request.verificationCode
            detail.stringValue = "Approved in Pilot. Confirm the code on the Drone Mac."
            status.stringValue = "Waiting for Drone"
        default:
            code.stringValue = ""
        }
        code.isHidden = code.stringValue.isEmpty
        status.isHidden = status.stringValue.isEmpty
        detail.isHidden = detail.stringValue.isEmpty
        for index in [2, 3, 4, 6] { menuItems[index].isEnabled = !forgetting }
        menuItems[0].isEnabled = !forgetting && !record.isPaused
        menuItems[4].title = record.isPaused ? "Resume Connection" : "Pause Connection"
        menuItems[5].title = machineStatus == .draining ? "Resume Worker" : "Drain Worker"
        menuItems[5].isEnabled = !forgetting && state.isConnected
        drainButton.isHidden = !state.isConnected
        drainButton.title = machineStatus == .draining ? "Resume" : "Drain"
        drainButton.setAccessibilityLabel(menuItems[5].title)
        drainButton.isEnabled = menuItems[5].isEnabled
    }

    private func rowAction(_ state: DroneConnectionState, record: DroneRecord) -> Action {
        switch state {
        case .connecting:
            if let pending = store.pairingRequests.values.first(where: { $0.peerID.rawValue == id }) {
                return .compare(pending)
            }
            if let approved = store.awaitingWorkerApproval[id] { return .waiting(approved) }
            return .none
        case .pairing, .unauthorized(.unauthorized), .unauthorized(.revoked):
            return .pairAgain
        case .offline(let issue, _):
            return record.verifiedIdentityFingerprint == nil && !issue.isTerminal ? .pairAgain : .reconnect
        default:
            return .none
        }
    }

    private func updateControls(_ next: Action) {
        guard next != action else { return }
        action = next
        NativeSettingsUI.clear(controls)
        // Bind each button to its original request, even if a new code arrives mid-click.
        switch next {
        case .none:
            break
        case .pairAgain:
            controls.addArrangedSubview(NativeSettingsButton("Pair Again") { [weak self] in self?.pairAgain() })
        case .reconnect:
            controls.addArrangedSubview(NativeSettingsButton("Reconnect") { [store, id] in store.retry(id: id) })
        case .compare(let request):
            controls.addArrangedSubview(NativeSettingsButton("Reject") { [store] in
                store.resolvePairing(requestID: request.id, approved: false)
            })
            controls.addArrangedSubview(NativeSettingsButton("Approve") { [store] in
                store.resolvePairing(requestID: request.id, approved: true)
            })
        case .waiting(let request):
            controls.addArrangedSubview(NativeSettingsButton("Cancel") { [store, id] in
                store.cancelPairing(id: id, requestID: request.id)
            })
        }
        for button in controls.arrangedSubviews {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        controls.isHidden = controls.arrangedSubviews.isEmpty
    }

    private static func presentation(
        _ state: DroneConnectionState,
        machineStatus: DroneMachineStatus?,
        activeJobId: String?,
        benchmark: DroneThroughputBenchmarkResult?
    ) -> (String, String, NSColor) {
        switch state {
        case .pairing:
            return ("Pairing required", DroneConnectionIssue.pairingRequired.recoveryInstruction, .systemOrange)
        case .connecting:
            return ("Connecting", "Checking this Mac’s identity…", .systemBlue)
        case .connected(let peer):
            var parts = [
                "Protocol \(peer.hello.selectedVersion.map(String.init) ?? "unknown")",
                peer.hello.capabilities.joined(separator: ", "),
            ]
            if let activeJobId {
                parts.append("Job \(activeJobId)")
            }
            if let benchmark, !benchmark.isExpired() {
                parts.append(
                    "\(benchmark.linkClass.rawValue) (\(String(format: "%.0f", benchmark.throughputMbps)) Mbps, \(String(format: "%.1f", benchmark.latencyMs)) ms)"
                )
            }
            let tooltip = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            switch machineStatus {
            case .busy:
                return ("Busy", tooltip, .systemOrange)
            case .syncing:
                return ("Syncing", tooltip, .systemBlue)
            case .draining:
                return ("Draining", tooltip, .systemOrange)
            case .idle, nil:
                return ("Connected", tooltip, .systemGreen)
            }
        case .offline(let issue, let attempt):
            return (issue.title, issue.recoveryInstruction + (attempt.map { " Automatic retry \($0) is scheduled." } ?? ""), .systemOrange)
        case .unauthorized(.unauthorized):
            return ("Needs approval", "Choose Pair Again to compare codes on both Macs.", .systemOrange)
        case .unauthorized(let issue):
            return (issue.title, issue.recoveryInstruction, .systemRed)
        case .incompatible:
            return ("Incompatible", DroneConnectionIssue.incompatible.recoveryInstruction, .systemRed)
        case .busy(let attempt):
            return ("Busy", "\(DroneConnectionIssue.busy.recoveryInstruction) Retry \(attempt) is scheduled.", .systemOrange)
        case .paused:
            return ("Paused", "Resume the connection to use this Drone.", .secondaryLabelColor)
        case .forgetting:
            return ("Forgetting", "Closing the connection and revoking the local pin.", .secondaryLabelColor)
        }
    }
}

@MainActor
final class DroneDiagnosticsViewController: NSViewController {
    private let store: DroneStore
    private let id: UUID
    private let text = NativeSettingsTextView()
    private let heading = NativeSettingsUI.label("", size: 20, weight: .semibold)
    private let observation = NativeSettingsObservation()
    private var benchmarkButton: NSButton?
    private var exportText = ""
    init(store: DroneStore, id: UUID) {
        self.store = store
        self.id = id
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        text.isEditable = false
        text.isSelectable = true
        text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text
        text.autoresizingMask = [.width]
        let copy = NativeSettingsButton("Copy Diagnostics") { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.exportText, forType: .string)
        }
        let benchmark = NativeSettingsButton("Run Benchmark") { [weak self] in
            guard let self else { return }
            if self.store.benchmarkingIDs.contains(self.id) { self.store.cancelBenchmark(for: self.id); return }
            Task { do { _ = try await self.store.runBenchmark(for: self.id) } catch is CancellationError { } catch { NSApp.presentError(error) } }
        }
        let mark = NativeSettingsButton("Add Mark…") { [weak self] in self?.addMark() }
        benchmarkButton = benchmark
        let done = NativeSettingsButton("Done") { [weak self] in guard let self else { return }; self.dismiss(self) }
        done.keyEquivalent = "\r"
        let stack = NativeSettingsUI.column([heading, scroll, NativeSettingsUI.row([copy, mark, benchmark, NativeSettingsUI.spacer(), done])])
        NativeSettingsUI.fillWidth(NSView(), in: stack)
        view = NSView()
        NativeSettingsUI.pin(stack, to: view, inset: 24)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 360).isActive = true
        view.widthAnchor.constraint(equalToConstant: 620).isActive = true
        refresh()
    }
    override func viewWillAppear() { super.viewWillAppear(); observation.start { [weak self] in self?.refresh() } }
    override func viewWillDisappear() { super.viewWillDisappear(); observation.stop() }
    private func addMark() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Add Diagnostic Mark"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "What happened?"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add Mark")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            store.addDiagnosticMark(field.stringValue, to: id)
        }
    }

    private func refresh() {
        guard let record = store.records.first(where: { $0.id == id }) else {
            heading.stringValue = "Drone removed"
            text.string = "This Drone is no longer saved."
            benchmarkButton?.isEnabled = false
            return
        }
        let state = store.states[id] ?? .pairing
        benchmarkButton?.isEnabled = state.isConnected
        benchmarkButton?.title = store.benchmarkingIDs.contains(id) ? "Cancel Benchmark" : "Run Benchmark"
        let diagnostics = store.diagnostics[id] ?? DroneDiagnostics()
        let resolvedEndpoint = store.resolvedEndpoint(for: id)
        let machineStatus = store.machineStatuses[id] ?? diagnostics.machineStatus
        let activeJob = store.activeJobIDs[id] ?? diagnostics.activeJobId
        let benchmarkSummary: String
        if let bench = store.benchmarks[id], !bench.isExpired() {
            benchmarkSummary = "\(bench.linkClass.rawValue) · \(String(format: "%.1f", bench.throughputMbps)) Mbps · \(String(format: "%.2f", bench.latencyMs)) ms · compression \(bench.recommendedBundleCompression.rawValue)"
        } else {
            benchmarkSummary = "Not measured (or expired)"
        }
        let hostWorktrees = store.worktreeRecords.values
            .filter { $0.droneHostname.lowercased() == record.fleetHostname.lowercased() }
            .sorted { $0.workspaceId < $1.workspaceId }
        let worktreeSummary = hostWorktrees.isEmpty
            ? "None"
            : hostWorktrees.map { "\($0.workspaceId)@\(String($0.lastSyncedTip.prefix(12)))" }.joined(separator: ", ")

        heading.stringValue = "\(record.name) Diagnostics"
        let header = [
            "Drone: \(record.name)", "Drone ID: \(record.id.uuidString)", "State: \(state)",
            "Machine status: \(machineStatus?.rawValue ?? "unknown")",
            "Active job: \(activeJob ?? "None")",
            "Generation: \(diagnostics.generation)", "Connect attempts: \(diagnostics.connectAttempts)",
            "Successful connections: \(diagnostics.successfulConnections)",
            "Verified identity: \(record.verifiedIdentityFingerprint ?? "Not paired")",
            "Endpoint: \(diagnostics.lastEndpoint?.displayText ?? "None")",
            "Address kind: \(resolvedEndpoint?.addressKind.rawValue ?? "bonjour") (Noise-encrypted TCP)",
            "Benchmark: \(benchmarkSummary)",
            "Synced worktrees: \(worktreeSummary)",
            "Last issue: \(diagnostics.lastIssue?.title ?? "None")", "", "Recent non-secret events"
        ]
        var route: [String] = []
        if let snapshot = diagnostics.routeSnapshot {
            route.append("Interface: " + (snapshot.usedPeerToPeer ? "Peer-to-peer" : snapshot.interfaceType.rawValue))
            if let hint = snapshot.tailscalePathHint { route.append("Tailscale path: " + hint.kind.rawValue) }
            if let mtu = snapshot.interfaceMTU { route.append("MTU: " + String(mtu) + (snapshot.hasLowMTUWarning ? " (low)" : "")) }
            if let rtt = snapshot.lastRTTMilliseconds { route.append("RTT: " + String(format: "%.1f ms", rtt)) }
        }
        if case .connected(let peer) = state {
            let full = peer.hello.capabilities.contains(DroneProtocol.terminalV2Capability) && peer.hello.capabilities.contains(DroneProtocol.toolsV2Capability)
            route.append("Compatibility: " + (full ? "Full" : "Works with limits"))
        }
        let events = diagnostics.entries.map { "\($0.timestamp.formatted(date: .omitted, time: .standard)) · \($0.category.rawValue) · \($0.event)" }
        // Export typed transport fields and event timing. Operator text, hostnames, IPs, job IDs and pins stay in the inspector.
        let timeline = diagnostics.entries.map { "\($0.timestamp.ISO8601Format()) \($0.category.rawValue)" }
        exportText = (route + ["Attempts: " + String(diagnostics.connectAttempts), "Successful connections: " + String(diagnostics.successfulConnections)] + timeline).joined(separator: "\n")
        let next = (header + route + events).joined(separator: "\n")
        if text.string != next { text.string = next }
    }
}
