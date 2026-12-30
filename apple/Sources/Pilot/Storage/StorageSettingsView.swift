import AppKit

@MainActor
final class StorageSettingsViewController: NSViewController {
    private let scanner: AgentStorageScanner
    private let automaticallyScans: Bool
    private let agentsBox = NativeSettingsGroupView()
    private let totalLabel = NativeSettingsUI.label("—", color: .secondaryLabelColor)
    private let statusLabel = NativeSettingsUI.label("Refresh to measure local agent data.", size: 11, color: .secondaryLabelColor)
    private let cleanupLabel = NativeSettingsUI.label("Only eligible log files are included.", size: 11, color: .secondaryLabelColor)
    private let retentionPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private var retention = AgentLogRetention.thirtyDays
    private var report = AgentStorageReport.empty
    private var hasScanned = false
    private var isWorking = false
    private var generation = 0
    private var pendingStatus: String?
    private var purgeButtons: [AgentStorageAgent: NSButton] = [:]
    private var operationTask: Task<Void, Never>?

    private lazy var refreshButton = NativeSettingsButton("Refresh") { [weak self] in self?.refresh() }
    private lazy var purgeAllButton = NativeSettingsButton("Purge All…") { [weak self] in self?.confirmPurge(agent: nil) }

    init(scanner: AgentStorageScanner = AgentStorageScanner(), automaticallyScans: Bool = true) {
        self.scanner = scanner
        self.automaticallyScans = automaticallyScans
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let stack = NativeSettingsUI.column()
        refreshButton.identifier = .init("settings.storage.refresh")
        retentionPicker.addItems(withTitles: AgentLogRetention.allCases.map(\.title))
        for (index, item) in AgentLogRetention.allCases.enumerated() {
            retentionPicker.item(at: index)?.tag = item.rawValue
        }
        retentionPicker.selectItem(at: 0)
        retentionPicker.target = self
        retentionPicker.action = #selector(retentionChanged)
        retentionPicker.setAccessibilityLabel("Log purge retention")
        retentionPicker.identifier = .init("settings.storage.retention")
        purgeAllButton.identifier = .init("settings.storage.purge-all")

        let overview = NativeSettingsUI.group("Overview", [
            NativeSettingsUI.formRow(
                "Local Agent Data",
                subtitle: statusLabel,
                icon: "internaldrive",
                status: totalLabel,
                accessories: [refreshButton]
            ),
        ])
        overview.toolTip = "Estimated allocated disk usage from file metadata. Pilot does not read file contents."
        NativeSettingsUI.fillWidth(overview, in: stack)
        NativeSettingsUI.fillWidth(NativeSettingsUI.group("Agents", box: agentsBox), in: stack)
        let cleanup = NativeSettingsUI.group("Log Cleanup", [
            NativeSettingsUI.formRow("Retention", icon: "calendar", accessories: [retentionPicker]),
            NativeSettingsUI.formRow(
                "Eligible Logs",
                subtitle: cleanupLabel,
                icon: "trash",
                accessories: [purgeAllButton]
            ),
        ])
        cleanup.toolTip = "Purge moves only confirmed .log, .ndjson, and Grok unified.jsonl files to Trash. Session transcripts, credentials, databases, and recently changed files are not selected. Empty Trash to reclaim the space."
        NativeSettingsUI.fillWidth(cleanup, in: stack)
        view = NativeSettingsUI.page(stack)
        render()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if automaticallyScans { refresh() }
    }

    override func viewWillDisappear() {
        generation += 1
        operationTask?.cancel()
        operationTask = nil
        isWorking = false
        super.viewWillDisappear()
    }

    @objc private func retentionChanged() {
        retention = AgentLogRetention(rawValue: retentionPicker.selectedItem?.tag ?? 30) ?? .thirtyDays
        hasScanned = false
        refresh()
    }

    private func refresh() {
        guard isViewLoaded else { return }
        generation += 1
        let expected = generation
        operationTask?.cancel()
        isWorking = true
        statusLabel.stringValue = "Measuring local files…"
        renderControls()
        let scanner = self.scanner
        let retention = self.retention
        operationTask = Task { @MainActor [weak self] in
            let report = await scanner.scan(retention: retention)
            guard let self, self.generation == expected, !Task.isCancelled else { return }
            self.report = report
            self.hasScanned = true
            self.isWorking = false
            self.statusLabel.stringValue = self.pendingStatus ?? "Updated \(Self.timeFormatter.string(from: Date()))."
            self.pendingStatus = nil
            self.render()
        }
    }

    private func render() {
        totalLabel.stringValue = hasScanned ? Self.bytes(report.totalBytes) : "—"
        cleanupLabel.stringValue = hasScanned
            ? "\(report.purgeableFileCount) files · \(Self.bytes(report.purgeableBytes)) selected by retention"
            : "Only eligible log files are included."
        let visibleSnapshots = report.snapshots.filter { $0.totalBytes > 0 || !$0.errors.isEmpty }
        purgeButtons.removeAll()
        var rows: [NSView] = []
        for snapshot in visibleSnapshots {
            let subtitle = NativeSettingsUI.label(
                "\(Self.bytes(snapshot.logBytes)) logs · \(Self.bytes(snapshot.sessionBytes)) sessions · \(Self.bytes(snapshot.cacheBytes)) caches",
                size: 11,
                color: snapshot.errors.isEmpty ? .secondaryLabelColor : .systemOrange
            )
            let value = NativeSettingsUI.label(Self.bytes(snapshot.totalBytes), color: .secondaryLabelColor)
            let agent = snapshot.agent
            let purge = NativeSettingsButton("Purge…") { [weak self] in self?.confirmPurge(agent: agent) }
            purge.identifier = .init("settings.storage.purge.\(agent.rawValue)")
            purgeButtons[agent] = purge
            purge.isEnabled = !isWorking && !snapshot.purgeableLogs.isEmpty
            purge.toolTip = snapshot.purgeableLogs.isEmpty
                ? "No logs match the selected retention."
                : "Move \(snapshot.purgeableLogs.count) log files (\(Self.bytes(snapshot.purgeableBytes))) to Trash."
            let row = NativeSettingsUI.formRow(
                snapshot.agent.title,
                subtitle: subtitle,
                icon: snapshot.agent.symbol,
                status: value,
                accessories: [purge]
            )
            row.toolTip = (snapshot.scannedRoots + snapshot.errors).joined(separator: "\n")
            rows.append(row)
        }
        if rows.isEmpty {
            rows.append(NativeSettingsUI.formRow(NativeSettingsUI.label(
                isWorking ? "Measuring local agent data…" : hasScanned ? "No supported agent data found." : "Refresh to measure local agent data.",
                color: .secondaryLabelColor
            )))
        }
        agentsBox.setRows(rows)
        renderControls()
    }

    private func renderControls() {
        refreshButton.isEnabled = !isWorking
        retentionPicker.isEnabled = !isWorking
        purgeAllButton.isEnabled = !isWorking && report.purgeableFileCount > 0
        for (agent, button) in purgeButtons {
            button.isEnabled = !isWorking && report.snapshots.contains {
                $0.agent == agent && !$0.purgeableLogs.isEmpty
            }
        }
    }

    private func confirmPurge(agent: AgentStorageAgent?) {
        guard !isWorking else { return }
        let logs = Dictionary(uniqueKeysWithValues: report.snapshots.filter { agent == nil || $0.agent == agent }.map { ($0.agent, $0.purgeableLogs) })
        let fileCount = logs.values.reduce(0) { $0 + $1.count }
        let byteCount = logs.values.reduce(Int64(0)) { $0 + $1.reduce(0) { $0 + $1.byteCount } }
        guard fileCount > 0 else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = agent.map { "Purge \($0.title) Logs?" } ?? "Purge Eligible Agent Logs?"
        alert.informativeText = "Move \(fileCount) log files (\(Self.bytes(byteCount))) to Trash? This exact selection will be rechecked before each file is moved. Session history, credentials, and databases are not included. Storage remains in use until you empty Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        let proceed = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .alertFirstButtonReturn else { return }
            self?.purge(logs)
        }
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: proceed)
        } else {
            proceed(alert.runModal())
        }
    }

    private func purge(_ logs: [AgentStorageAgent: [AgentLogFile]]) {
        generation += 1
        let expected = generation
        operationTask?.cancel()
        isWorking = true
        statusLabel.stringValue = "Moving confirmed logs to Trash…"
        render()
        let scanner = self.scanner
        operationTask = Task { @MainActor [weak self] in
            var result = AgentStoragePurgeResult()
            for (agent, files) in logs {
                let partial = await scanner.purge(files, for: agent)
                result.movedFiles += partial.movedFiles
                result.movedBytes += partial.movedBytes
                result.skippedFiles += partial.skippedFiles
                result.errors.append(contentsOf: partial.errors)
            }
            guard let self, self.generation == expected else { return }
            self.pendingStatus = "Moved \(result.movedFiles) files (\(Self.bytes(result.movedBytes))) to Trash."
                + (result.skippedFiles > 0 ? " Skipped \(result.skippedFiles)." : "")
                + (result.errors.isEmpty ? "" : " \(result.errors.count) errors; refresh for details.")
            self.refresh()
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()
}
