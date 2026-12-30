import Foundation
import os

extension PaneKind {
    var walkieKind: WalkiePaneKind {
        switch self {
        case .terminal: .terminal
        case .agentChat: .agentChat
        case .browser: .browser
        case .editor: .editor
        case .device: .device
        case .simulator: .simulator
        case .android: .android
        }
    }
}

/// Non-blocking, stat-validated cache for small editor file previews sent to
/// Walkie while the user is drilled into a workspace. Never reads disk on
/// `@MainActor`.
private final class WalkieEditorPreviewCache: @unchecked Sendable {
    struct Entry: Sendable {
        let modifiedAt: Date?
        let fileSize: Int
        let preview: String?
    }

    static let shared = WalkieEditorPreviewCache()
    private static let maxReadableBytes = 256 * 1_024
    private static let maxPreviewLines = 100
    private static let maxPreviewBytes = 8_192
    private static let maxCachedPaths = 32

    private struct Storage: Sendable {
        var entries: [String: Entry] = [:]
        var inFlight: Set<String> = []
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    func preview(forPath path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let cached = storage.withLock { state -> (Entry?, Bool) in
            let entry = state.entries[trimmed]
            let shouldRefresh = !state.inFlight.contains(trimmed)
            if shouldRefresh {
                state.inFlight.insert(trimmed)
            }
            return (entry, shouldRefresh)
        }

        if cached.1 {
            Task.detached(priority: .utility) { [weak self] in
                self?.refresh(path: trimmed)
            }
        }
        return cached.0?.preview
    }

    private func refresh(path: String) {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let nextEntry: Entry
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
           values.isRegularFile == true,
           let size = values.fileSize,
           size <= Self.maxReadableBytes {
            let existing = storage.withLock { $0.entries[path] }
            if let existing, existing.modifiedAt == values.contentModificationDate, existing.fileSize == size {
                storage.withLock { _ = $0.inFlight.remove(path) }
                return
            }
            if let handle = try? FileHandle(forReadingFrom: url),
               let data = try? handle.read(upToCount: Self.maxPreviewBytes * 2),
               let text = String(data: data, encoding: .utf8) {
                try? handle.close()
                let preview = WalkiePaneSnapshotBuilder.boundedHeadText(
                    text,
                    maxLines: Self.maxPreviewLines,
                    maxBytes: Self.maxPreviewBytes
                )
                nextEntry = Entry(modifiedAt: values.contentModificationDate, fileSize: size, preview: preview)
            } else {
                nextEntry = Entry(modifiedAt: values.contentModificationDate, fileSize: size, preview: nil)
            }
        } else {
            nextEntry = Entry(modifiedAt: nil, fileSize: 0, preview: nil)
        }

        storage.withLock { state in
            _ = state.inFlight.remove(path)
            if state.entries.count >= Self.maxCachedPaths, state.entries[path] == nil {
                state.entries.removeAll(keepingCapacity: true)
            }
            state.entries[path] = nextEntry
        }
    }
}

/// Builds bounded `TabSummary` and `WorkspaceDetailSnapshot` payloads for Walkie.
@MainActor
enum WalkiePaneSnapshotBuilder {
    nonisolated static let maxPanes = 32
    nonisolated static let maxTerminalLines = 120
    nonisolated static let maxTerminalBytes = 12_288
    nonisolated static let maxAgentMessages = 24
    nonisolated static let maxAgentBodyCharacters = 1_200
    nonisolated static let maxTitleCharacters = 160

    static func tabSummaries(for workspace: Workspace) -> [TabSummary] {
        let panes = Array(workspace.sortedPanes.prefix(maxPanes))
        let numbered = numberedTitles(for: panes)
        return zip(panes, numbered).map { pane, title in
            let meta = paneMetadata(for: pane)
            return TabSummary(
                id: pane.id,
                title: title,
                systemImageName: pane.kind.systemImageName,
                kind: pane.kind.walkieKind,
                subtitle: meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: meta.isActive,
                badgeCount: pane.activityBadgeCount + meta.extraBadges
            )
        }
    }

    /// Lightweight main-actor capture that scrapes raw terminal output ONLY
    /// for the single focused pane so ANSI/BiDi stripping runs off `@MainActor`.
    struct RawDetailCapture: Sendable {
        let workspaceID: UUID
        let workspaceName: String
        let selectedPaneID: UUID?
        let basePanes: [PaneSnapshot]
        let focusedTerminalIndex: Int?
        let rawTerminalText: String?
    }

    static func detailSnapshot(
        for workspace: Workspace,
        focusedPaneID: UUID? = nil,
        terminalContents: (Pane) -> String? = { $0.terminalSession.visibleContents() }
    ) -> WorkspaceDetailSnapshot {
        let capture = captureForDetail(
            for: workspace,
            focusedPaneID: focusedPaneID,
            terminalContents: terminalContents
        )
        return materialize(capture)
    }

    /// Captures pane metadata and reads heavy content (`visibleContents()`,
    /// agent chat transcript, editor preview) ONLY for the single focused pane.
    static func captureForDetail(
        for workspace: Workspace,
        focusedPaneID: UUID? = nil,
        terminalContents: (Pane) -> String? = { $0.terminalSession.visibleContents() }
    ) -> RawDetailCapture {
        let panes = Array(workspace.sortedPanes.prefix(maxPanes))
        let numbered = numberedTitles(for: panes)
        let targetPaneID = resolvedFocusedPaneID(
            requested: focusedPaneID,
            workspaceSelected: workspace.selectedPaneID,
            panes: panes
        )
        var snapshots: [PaneSnapshot] = []
        snapshots.reserveCapacity(panes.count)
        var focusedTerminalIndex: Int?
        var rawTerminalText: String?

        for (index, (pane, title)) in zip(panes, numbered).enumerated() {
            let isFocused = pane.id == targetPaneID
            if isFocused, pane.kind == .terminal {
                focusedTerminalIndex = index
                rawTerminalText = terminalContents(pane)
                snapshots.append(paneSnapshot(for: pane, title: title, includeHeavyContent: false))
            } else {
                snapshots.append(paneSnapshot(for: pane, title: title, includeHeavyContent: isFocused))
            }
        }

        return RawDetailCapture(
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            selectedPaneID: workspace.selectedPaneID,
            basePanes: snapshots,
            focusedTerminalIndex: focusedTerminalIndex,
            rawTerminalText: rawTerminalText
        )
    }

    /// Runs ANSI/BiDi stripping and UTF-8 bounding off `@MainActor` for the
    /// single focused terminal pane, then assembles the bounded snapshot.
    nonisolated static func materialize(_ capture: RawDetailCapture) -> WorkspaceDetailSnapshot {
        var panes = capture.basePanes
        if let index = capture.focusedTerminalIndex,
           panes.indices.contains(index),
           let raw = capture.rawTerminalText {
            panes[index].terminalText = boundedTerminalText(raw)
        }
        return WorkspaceDetailSnapshot(
            workspaceID: capture.workspaceID,
            workspaceName: capture.workspaceName,
            selectedPaneID: capture.selectedPaneID,
            panes: panes
        )
    }

    /// Produces a minimal delta update when only a subset of panes changed
    /// within the same workspace pane list, or `nil` when nothing changed.
    nonisolated static func diffDetailSnapshot(
        from previous: WorkspaceDetailSnapshot?,
        to next: WorkspaceDetailSnapshot,
        force: Bool
    ) -> WorkspaceDetailSnapshot? {
        guard force || previous != next else { return nil }
        guard !force,
              let previous,
              previous.workspaceID == next.workspaceID,
              previous.panes.count > 1,
              previous.panes.count == next.panes.count,
              zip(previous.panes, next.panes).allSatisfy({ $0.id == $1.id }) else {
            return next
        }
        let changedPanes = zip(previous.panes, next.panes).compactMap { old, new in
            old == new ? nil : new
        }
        if !changedPanes.isEmpty, changedPanes.count < next.panes.count {
            return WorkspaceDetailSnapshot(
                workspaceID: next.workspaceID,
                workspaceName: next.workspaceName,
                selectedPaneID: next.selectedPaneID,
                panes: changedPanes,
                isDelta: true
            )
        }
        return next
    }

    private static func resolvedFocusedPaneID(
        requested: UUID?,
        workspaceSelected: UUID?,
        panes: [Pane]
    ) -> UUID? {
        if let requested, panes.contains(where: { $0.id == requested }) {
            return requested
        }
        if let workspaceSelected, panes.contains(where: { $0.id == workspaceSelected }) {
            return workspaceSelected
        }
        return panes.first?.id
    }

    static func remoteDesktopTabSummaries(
        connections: [RemoteDesktopConnection]
    ) -> [TabSummary] {
        connections.prefix(maxPanes).map { connection in
            let status = remoteDesktopStatus(for: connection.id)
            return TabSummary(
                id: connection.id,
                title: connection.displayTitle,
                systemImageName: "display",
                kind: .remoteDesktop,
                subtitle: connection.host,
                statusText: status.label,
                isActive: status.isActive
            )
        }
    }

    static func remoteDesktopDetailSnapshot(
        connections: [RemoteDesktopConnection],
        selectedConnectionID: UUID?
    ) -> WorkspaceDetailSnapshot {
        let panes = connections.prefix(maxPanes).map { connection -> PaneSnapshot in
            let status = remoteDesktopStatus(for: connection.id)
            return PaneSnapshot(
                id: connection.id,
                kind: .remoteDesktop,
                title: connection.displayTitle,
                systemImageName: "display",
                subtitle: connection.host,
                statusText: status.label,
                isActive: status.isActive,
                urlString: connection.host
            )
        }
        return WorkspaceDetailSnapshot(
            workspaceID: WorkspaceStore.remoteDesktopWorkspaceID,
            workspaceName: "Remote Desktop",
            selectedPaneID: selectedConnectionID,
            panes: panes
        )
    }

    // MARK: - Per-pane builders

    private struct PaneMetadata {
        var subtitle: String?
        var statusText: String?
        var isActive = false
        var extraBadges = 0
        var agentName: String?
        var droneName: String?
        var droneStatus: String?
    }

    private static func numberedTitles(for panes: [Pane]) -> [String] {
        let totals = Dictionary(grouping: panes, by: \.kind).mapValues(\.count)
        var seen: [PaneKind: Int] = [:]
        return panes.map { pane in
            seen[pane.kind, default: 0] += 1
            if (totals[pane.kind] ?? 1) > 1 {
                return "\(pane.kind.displayName) \(seen[pane.kind]!)"
            }
            return pane.kind.displayName
        }
    }

    static func droneOrigin(for pane: Pane) -> (name: String, status: String, active: Bool, agent: String?)? {
        guard pane.kind == .terminal, let id = pane.terminalDestination.droneID else { return nil }
        let host = DashboardBound.string(stripANSIEscapes(pane.terminalDestination.droneName ?? "Drone"), max: 80)
        let state = DroneStore.shared.states[id]
        if state?.isConnected == true,
           let report = TerminalSessionProvider.shared.existingSession(for: pane)?.runtimeSnapshot()?.programStatus,
           let aggregate = report.aggregate, let record = report.records.first(where: { $0.state == aggregate }) {
            let text = DashboardBound.string(stripANSIEscapes(record.message ?? aggregate.rawValue.capitalized), max: 160)
            let agent = (record.app ?? record.title).map { DashboardBound.string(stripANSIEscapes($0), max: 80) }
            return (host, text, aggregate == .working, agent)
        }
        let status: String = switch state {
        case .connected: "Connected"
        case .paused: "Paused"
        case .connecting, .busy: "Connecting"
        case .pairing, .unauthorized: "Needs approval"
        case .incompatible: "Incompatible"
        default: "Offline"
        }
        return (host, status, false, nil)
    }

    private static func paneMetadata(for pane: Pane) -> PaneMetadata {
        switch pane.kind {
        case .terminal:
            if let origin = droneOrigin(for: pane) {
                return PaneMetadata(subtitle: origin.agent ?? origin.name, statusText: origin.status, isActive: origin.active,
                                    agentName: origin.agent, droneName: origin.name, droneStatus: origin.status)
            }
            if let liveAgent = pane.liveShellAgentStatus() {
                let active = liveAgent.activity == .running
                return PaneMetadata(
                    subtitle: liveAgent.agent.displayName,
                    statusText: active ? "Working" : "Waiting",
                    isActive: active,
                    agentName: liveAgent.agent.displayName
                )
            }
            let runtime = PersistentTerminalSession.paneRuntime(sessionName: pane.persistentSessionName)
            let command = runtime?.currentCommand
            let activity = TerminalProcessActivity.classify(currentCommand: command)
            let statusText: String? = if activity == .running, let command {
                "Running \(command)"
            } else {
                command
            }
            return PaneMetadata(
                subtitle: shortenedPath(pane.currentDirectory),
                statusText: statusText,
                isActive: activity == .running
            )

        case .agentChat:
            if let session = AgentChatRegistry.shared.existingSession(for: pane.id) {
                let pending = session.permissionQueue.count
                let status: (label: String, active: Bool) = switch session.phase {
                case .idle: ("Idle", false)
                case .starting: ("Starting…", true)
                case .ready:
                    if pending > 0 {
                        ("Approval needed", false)
                    } else if session.hasBackgroundAgents {
                        ("Working", true)
                    } else {
                        ("Ready", false)
                    }
                case .prompting: pending > 0 ? ("Approval needed", false) : ("Working", true)
                case .needsSetup: ("Needs setup", false)
                case .failed: ("Error", false)
                }
                return PaneMetadata(
                    subtitle: session.agent.displayName,
                    statusText: status.label,
                    isActive: status.active,
                    extraBadges: pending,
                    agentName: session.agent.displayName
                )
            }
            let configured = AgentChatPaneStore.agent(for: pane.id)
            return PaneMetadata(
                subtitle: configured.displayName,
                statusText: "Idle",
                isActive: false,
                agentName: configured.displayName
            )

        case .browser:
            let state = pane.browserState
            let pageTitle = state?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let urlText = state?.urlText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let host = URL(string: urlText)?.host
            let isLoading = state?.isLoading == true
            return PaneMetadata(
                subtitle: !pageTitle.isEmpty ? boundedInline(pageTitle, limit: 64) : (host ?? state?.engine.displayName),
                statusText: isLoading ? "Loading…" : (host ?? state?.engine.displayName),
                isActive: isLoading
            )

        case .editor:
            let path = pane.editorState?.filePath ?? ""
            let name = path.isEmpty ? nil : (path as NSString).lastPathComponent
            return PaneMetadata(
                subtitle: name ?? "Open file",
                statusText: name != nil ? shortenedPath((path as NSString).deletingLastPathComponent) : "No file open",
                isActive: false
            )

        case .device:
            let session = DeviceCaptureRegistry.shared.existingSession(for: pane.id)
            let name = session?.deviceName ?? pane.displayTitle
            let status: (String, Bool) = switch session?.status {
            case .streaming: ("Live", true)
            case .connecting: ("Connecting…", true)
            case .failed(let message): (boundedInline(message, limit: 60), false)
            case .picking, .none: ("Ready to connect", false)
            }
            return PaneMetadata(subtitle: name, statusText: status.0, isActive: status.1)

        case .simulator:
            let session = SimulatorRegistry.shared.existingSession(for: pane.id)
            let status: (String, Bool) = switch session?.status {
            case .streaming: ("Running", true)
            case .booting(let detail): ("Booting \(boundedInline(detail, limit: 40))", true)
            case .starting(let detail): ("Starting \(boundedInline(detail, limit: 40))", true)
            case .failed(let message): (boundedInline(message, limit: 60), false)
            case .toolingMissing: ("Xcode tools required", false)
            case .picking, .none: ("No simulator selected", false)
            }
            return PaneMetadata(subtitle: pane.displayTitle, statusText: status.0, isActive: status.1)

        case .android:
            let session = AndroidDeviceRegistry.shared.existingSession(for: pane.id)
            let status: (String, Bool) = switch session?.status {
            case .streaming: ("Live", true)
            case .booting(let detail): ("Booting \(boundedInline(detail, limit: 40))", true)
            case .connecting(let detail): ("Connecting \(boundedInline(detail, limit: 40))", true)
            case .failed(let message): (boundedInline(message, limit: 60), false)
            case .adbMissing: ("ADB not installed", false)
            case .picking, .none: ("No device selected", false)
            }
            return PaneMetadata(subtitle: pane.displayTitle, statusText: status.0, isActive: status.1)
        }
    }

    private static func paneSnapshot(
        for pane: Pane,
        title: String,
        includeHeavyContent: Bool
    ) -> PaneSnapshot {
        let meta = paneMetadata(for: pane)
        switch pane.kind {
        case .terminal:
            let terminalText = includeHeavyContent
                ? pane.terminalSession.visibleContents().map { boundedTerminalText($0) }
                : nil
            let location: String? = if pane.terminalDestination.kind == .drone {
                pane.terminalDestination.droneName.map { "Drone · \($0)" } ?? "Drone"
            } else {
                shortenedPath(pane.currentDirectory)
            }
            return PaneSnapshot(
                id: pane.id,
                kind: .terminal,
                title: title,
                systemImageName: pane.kind.systemImageName,
                subtitle: meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: meta.isActive,
                badgeCount: pane.activityBadgeCount,
                terminalText: terminalText,
                location: location,
                agentName: meta.agentName
            )

        case .agentChat:
            let session = AgentChatRegistry.shared.existingSession(for: pane.id)
            let messages = includeHeavyContent ? session.map { agentMessages(from: $0) } : nil
            return PaneSnapshot(
                id: pane.id,
                kind: .agentChat,
                title: title,
                systemImageName: pane.kind.systemImageName,
                subtitle: meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: meta.isActive,
                badgeCount: meta.extraBadges,
                location: shortenedPath(session?.workingDirectory ?? pane.currentDirectory),
                agentName: meta.agentName,
                agentMessages: messages,
                pendingApprovalCount: session?.permissionQueue.count ?? 0
            )

        case .browser:
            let state = pane.browserState
            let pageTitle = state?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let urlText = state?.urlText.trimmingCharacters(in: .whitespacesAndNewlines)
            return PaneSnapshot(
                id: pane.id,
                kind: .browser,
                title: title,
                systemImageName: pane.kind.systemImageName,
                subtitle: pageTitle?.isEmpty == false ? boundedInline(pageTitle!, limit: 120) : meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: meta.isActive,
                urlString: urlText?.isEmpty == false ? urlText : nil,
                loadProgress: state?.isLoading == true ? state?.estimatedProgress : nil
            )

        case .editor:
            let path = pane.editorState?.filePath ?? ""
            let preview = (includeHeavyContent && !path.isEmpty)
                ? WalkieEditorPreviewCache.shared.preview(forPath: path)
                : nil
            return PaneSnapshot(
                id: pane.id,
                kind: .editor,
                title: title,
                systemImageName: pane.kind.systemImageName,
                subtitle: meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: false,
                location: shortenedPath(path),
                editorText: preview
            )

        case .device, .simulator, .android:
            return PaneSnapshot(
                id: pane.id,
                kind: pane.kind.walkieKind,
                title: title,
                systemImageName: pane.kind.systemImageName,
                subtitle: meta.subtitle,
                statusText: meta.statusText,
                droneName: meta.droneName, droneStatus: meta.droneStatus,
                isActive: meta.isActive
            )
        }
    }

    private static func agentMessages(from session: AgentChatSession) -> [WalkieAgentMessage] {
        var mapped: [WalkieAgentMessage] = []
        let recentItems = session.transcript.items.suffix(maxAgentMessages)
        mapped.reserveCapacity(recentItems.count + 1)
        for item in recentItems {
            switch item.content {
            case .user(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .user,
                    body: boundedMultiline(trimmed, maxCharacters: maxAgentBodyCharacters)
                ))
            case .assistant(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .assistant,
                    body: boundedMultiline(trimmed, maxCharacters: maxAgentBodyCharacters)
                ))
            case .tool(let tool):
                let detail = tool.errorSummary ?? tool.subject ?? ""
                let body = detail.isEmpty
                    ? (tool.isRunning ? "Running…" : "Completed")
                    : boundedInline(detail, limit: 240)
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .tool,
                    title: boundedInline(tool.title, limit: maxTitleCharacters),
                    body: body,
                    isRunning: tool.isRunning
                ))
            case .thought(let thought):
                if thought.endedAt == nil {
                    let preview = boundedInline(thought.text, limit: 180)
                    mapped.append(WalkieAgentMessage(
                        id: item.key,
                        role: .status,
                        title: "Thinking",
                        body: preview.isEmpty ? "Reasoning…" : preview,
                        isRunning: true
                    ))
                }
            case .plan(let entries):
                let summary = entries.prefix(5).map { entry in
                    let mark = entry.status == "completed" ? "✓" : (entry.status == "in_progress" ? "▸" : "○")
                    return "\(mark) \(boundedInline(entry.content, limit: 100))"
                }.joined(separator: "\n")
                if !summary.isEmpty {
                    mapped.append(WalkieAgentMessage(
                        id: item.key,
                        role: .status,
                        title: "Plan",
                        body: summary
                    ))
                }
            case .subagent(let subagent):
                let detail = subagent.error ?? subagent.detail ?? subagent.lifecycle.rawValue.capitalized
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .tool,
                    title: boundedInline(subagent.title, limit: maxTitleCharacters),
                    body: boundedInline(detail, limit: 200),
                    isRunning: subagent.isRunning
                ))
            case .notice(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .status,
                    body: boundedInline(trimmed, limit: 240)
                ))
            case .approval(let approval):
                let stateText: String = switch approval.decision {
                case .pending: "Waiting for approval in Pilot"
                case .chose(_, let name, _): name
                case .cancelledByUser: "Cancelled"
                case .withdrawnByAgent: "Withdrawn"
                case .autoCancelled: "Cancelled"
                case .agentStopped: "Stopped"
                }
                let subject = approval.subject.map { "\($0) — \(stateText)" } ?? stateText
                mapped.append(WalkieAgentMessage(
                    id: item.key,
                    role: .approval,
                    title: boundedInline(approval.title, limit: maxTitleCharacters),
                    body: boundedInline(subject, limit: 240),
                    isRunning: approval.decision == .pending
                ))
            }
        }
        let draft = session.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {
            mapped.append(WalkieAgentMessage(
                id: "walkie-draft",
                role: .status,
                title: "Draft (hold Volume Up to send)",
                body: boundedMultiline(draft, maxCharacters: 400)
            ))
        }
        return mapped
    }

    private static func remoteDesktopStatus(for connectionID: UUID) -> (label: String, isActive: Bool) {
        switch RemoteDesktopSessionManager.shared.existingSession(for: connectionID)?.status {
        case .connected: ("Connected", true)
        case .connecting: ("Connecting…", true)
        case .disconnected: ("Disconnected", false)
        case .failed(let message): (boundedInline(message, limit: 60), false)
        case .idle, .none: ("Idle", false)
        }
    }

    // MARK: - Sanitization & Bounding

    nonisolated static func boundedTerminalText(
        _ raw: String,
        maxLines: Int = maxTerminalLines,
        maxBytes: Int = maxTerminalBytes
    ) -> String {
        let stripped = stripANSIEscapes(raw)
        var lines = stripped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var text = String(line)
                while text.last == " " || text.last == "\t" {
                    text.removeLast()
                }
                return text
            }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        if lines.count > maxLines {
            lines = Array(lines.suffix(maxLines))
        }
        let joined = lines.joined(separator: "\n")
        return boundedTailUTF8(joined, maxBytes: maxBytes)
    }

    nonisolated static func boundedHeadText(_ raw: String, maxLines: Int, maxBytes: Int) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(maxLines)
        let joined = lines.joined(separator: "\n")
        guard joined.utf8.count > maxBytes else { return joined }
        var end = joined.startIndex
        var bytes = 0
        for index in joined.indices {
            let charBytes = joined[index].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            end = joined.index(after: index)
        }
        return String(joined[..<end])
    }

    nonisolated private static func boundedTailUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var start = text.endIndex
        var bytes = 0
        var index = text.endIndex
        while index > text.startIndex {
            let prev = text.index(before: index)
            let charBytes = text[prev].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            start = prev
            index = prev
        }
        let slice = text[start...]
        if let newline = slice.firstIndex(of: "\n") {
            return String(slice[text.index(after: newline)...])
        }
        return String(slice)
    }

    nonisolated static func stripANSIEscapes(_ text: String) -> String {
        DroneTerminalOutputSanitizer.stripANSIEscapesAndBiDi(text)
    }

    private static func boundedInline(_ text: String, limit: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(max(1, limit - 1))) + "…"
    }

    private static func boundedMultiline(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(max(1, maxCharacters - 1))) + "…"
    }

    private static func shortenedPath(_ path: String?) -> String? {
        guard let path else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let home = NSHomeDirectory()
        if trimmed == home { return "~" }
        if trimmed.hasPrefix(home + "/") {
            return "~" + trimmed.dropFirst(home.count)
        }
        return trimmed
    }
}

extension WorkspaceStore {
    /// A transport-only workspace representing the Mac's remote desktop tabs.
    /// It never becomes a persisted Workspace or replaces the local selection.
    static let remoteDesktopWorkspaceID = UUID(uuid: (
        0x8E, 0xA1, 0x8C, 0xC4, 0xB4, 0xF0, 0x4E, 0xAF,
        0x89, 0x80, 0x94, 0x1B, 0xC8, 0x69, 0x99, 0x21
    ))

    var syncSummaries: [WorkspaceSummary] {
        let workspaceSummaries = summaries
        let connections = remoteConnections
        // A Remote Desktop hidden from the sidebar is not offered to Walkie either.
        guard isSidebarFeatureVisible(.remoteDesktop), !connections.isEmpty || isRemoteDesktopMode else { return workspaceSummaries }
        let remoteDesktop = WorkspaceSummary(
            id: Self.remoteDesktopWorkspaceID,
            name: "Remote Desktop",
            isPinned: true,
            tabs: WalkiePaneSnapshotBuilder.remoteDesktopTabSummaries(connections: connections),
            selectedTabID: selectedRemoteConnectionID
        )
        return [remoteDesktop] + workspaceSummaries
    }

    var selectedSyncWorkspaceID: UUID? {
        isRemoteDesktopMode ? Self.remoteDesktopWorkspaceID : selectedWorkspaceID
    }

    func walkieDetailSnapshot(
        for workspaceID: UUID,
        focusedPaneID: UUID? = nil,
        terminalContents: (Pane) -> String? = { $0.terminalSession.visibleContents() }
    ) -> WorkspaceDetailSnapshot? {
        if workspaceID == Self.remoteDesktopWorkspaceID {
            guard isSidebarFeatureVisible(.remoteDesktop) else { return nil }
            return WalkiePaneSnapshotBuilder.remoteDesktopDetailSnapshot(
                connections: remoteConnections,
                selectedConnectionID: selectedRemoteConnectionID
            )
        }
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return nil }
        return WalkiePaneSnapshotBuilder.detailSnapshot(
            for: workspace,
            focusedPaneID: focusedPaneID,
            terminalContents: terminalContents
        )
    }

    func captureWalkieDetail(
        for workspaceID: UUID,
        focusedPaneID: UUID? = nil
    ) -> WalkiePaneSnapshotBuilder.RawDetailCapture? {
        guard workspaceID != Self.remoteDesktopWorkspaceID,
              let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return nil }
        return WalkiePaneSnapshotBuilder.captureForDetail(
            for: workspace,
            focusedPaneID: focusedPaneID
        )
    }

    @discardableResult
    func selectRemoteDesktopTab(_ id: UUID) -> Bool {
        guard isSidebarFeatureVisible(.remoteDesktop), remoteConnections.contains(where: { $0.id == id }) else { return false }
        selectedRemoteConnectionID = id
        enterRemoteDesktopMode()
        return true
    }
}
