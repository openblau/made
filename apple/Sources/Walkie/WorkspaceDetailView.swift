import SwiftUI
import UIKit

/// Pure swipe math for the root-level panel switcher capsule: 1:1 tracking
/// inside bounds, progressive rubber-band resistance past the first/last pane,
/// and velocity-aware index projection on release.
enum PanelSwipeResolver {
    static let commitFraction: CGFloat = 0.28
    static let minimumCommitDistance: CGFloat = 36

    static func visualOffset(
        translation: CGFloat,
        currentIndex: Int,
        count: Int,
        containerWidth: CGFloat
    ) -> CGFloat {
        guard count > 0, containerWidth > 0 else { return 0 }
        let atLeadingEdge = currentIndex <= 0 && translation > 0
        let atTrailingEdge = currentIndex >= count - 1 && translation < 0
        if atLeadingEdge || atTrailingEdge {
            return rubberband(overshoot: translation, dimension: max(containerWidth * 0.5, 120))
        }
        return translation
    }

    static func targetIndex(
        currentIndex: Int,
        count: Int,
        translation: CGFloat,
        predictedEndTranslation: CGFloat,
        containerWidth: CGFloat
    ) -> Int {
        guard count > 1 else { return max(0, min(currentIndex, count - 1)) }
        let threshold = max(minimumCommitDistance, containerWidth * commitFraction)
        let projected = abs(predictedEndTranslation) > abs(translation)
            ? predictedEndTranslation
            : translation
        if projected <= -threshold, currentIndex + 1 < count {
            return currentIndex + 1
        }
        if projected >= threshold, currentIndex - 1 >= 0 {
            return currentIndex - 1
        }
        return max(0, min(currentIndex, count - 1))
    }

    static func rubberband(
        overshoot: CGFloat,
        dimension: CGFloat,
        constant: CGFloat = 0.55
    ) -> CGFloat {
        guard dimension > 0 else { return 0 }
        return (overshoot * dimension * constant) / (dimension + constant * abs(overshoot))
    }
}

/// Pushed project screen in Walkie: hides the bottom trackpad/switcher deck so
/// the full viewport reflects every pane in the workspace as a horizontal
/// swipeable pager (terminals, agentic CLIs, Agent Chat, browsers, editors,
/// devices, and remote desktops).
struct WorkspaceDetailView: View {
    let workspace: WorkspaceSummary
    let detailSnapshot: WorkspaceDetailSnapshot?
    let isPeerConnected: Bool
    let transcription: TranscriptionService
    let walkie: WalkieTalkie
    let demoMode: Bool
    @Binding var selectedPaneID: UUID?
    let onSelectPane: (UUID) -> Void
    let onCancelLoad: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let paneSwitchHaptic = UISelectionFeedbackGenerator()

    private var panes: [PaneSnapshot] {
        if let detail = detailSnapshot, detail.workspaceID == workspace.id, !detail.panes.isEmpty {
            return detail.panes
        }
        return workspace.tabs.map { tab in
            PaneSnapshot(
                id: tab.id,
                kind: tab.kind ?? .terminal,
                title: tab.title,
                systemImageName: tab.systemImageName,
                subtitle: tab.subtitle,
                statusText: tab.statusText, droneName: tab.droneName, droneStatus: tab.droneStatus,
                isActive: tab.isActive,
                badgeCount: tab.badgeCount
            )
        }
    }

    private var resolvedSelection: UUID? {
        if let selectedPaneID, panes.contains(where: { $0.id == selectedPaneID }) {
            return selectedPaneID
        }
        if let workspaceSelected = workspace.selectedTabID,
           panes.contains(where: { $0.id == workspaceSelected }) {
            return workspaceSelected
        }
        return panes.first?.id
    }

    private var currentIndex: Int {
        guard let current = resolvedSelection,
              let index = panes.firstIndex(where: { $0.id == current }) else {
            return 0
        }
        return index
    }

    var body: some View {
        Group {
            if panes.isEmpty {
                ContentUnavailableView(
                    "No Open Screens",
                    systemImage: "rectangle.on.rectangle.slash",
                    description: Text("Open a terminal, Agent Chat, browser, or editor in Pilot.")
                        .foregroundStyle(LegibleSecondaryText.color)
                )
            } else {
                VStack(spacing: 0) {
                    if panes.count > 1 {
                        paneChipStrip
                            .padding(.top, LiquidGlassMetrics.Spacing.xSmall)
                            .padding(.bottom, LiquidGlassMetrics.Spacing.xSmall)
                    }
                    TabView(selection: Binding(
                        get: { resolvedSelection ?? panes.first?.id ?? UUID() },
                        set: { newID in
                            guard newID != selectedPaneID else { return }
                            selectedPaneID = newID
                            Self.paneSwitchHaptic.selectionChanged()
                            onSelectPane(newID)
                        }
                    )) {
                        ForEach(panes) { pane in
                            WalkiePaneSurfaceView(
                                pane: pane,
                                hasLiveDetail: detailSnapshot?.workspaceID == workspace.id
                                    && (pane.kind != .terminal || pane.terminalText != nil),
                                isPeerConnected: isPeerConnected
                            )
                            .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
                            .padding(.top, panes.count > 1 ? LiquidGlassMetrics.Spacing.xxSmall : LiquidGlassMetrics.Spacing.small)
                            .padding(.bottom, LiquidGlassMetrics.Spacing.medium)
                            .tag(pane.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
            }
        }
        .panelBackground()
        .navigationTitle(workspace.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !panes.isEmpty {
                    HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        Circle()
                            .fill(isPeerConnected ? Color.green : Color.secondary)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        Text("\(currentIndex + 1)/\(panes.count)")
                            .font(.footnote.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(LegibleSecondaryText.color)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        isPeerConnected
                            ? "Live, screen \(currentIndex + 1) of \(panes.count)"
                            : "Offline, screen \(currentIndex + 1) of \(panes.count)"
                    )
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .safeAreaInset(edge: .top) {
            WalkieTopInsetView(
                transcription: transcription,
                walkie: walkie,
                demoMode: demoMode,
                onCancelLoad: onCancelLoad
            )
        }
        .onAppear {
            Self.paneSwitchHaptic.prepare()
            if selectedPaneID == nil || !panes.contains(where: { $0.id == selectedPaneID }) {
                selectedPaneID = resolvedSelection
            }
        }
    }

    private var paneChipStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xxSmall) {
                    HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        ForEach(panes) { pane in
                            let isSelected = pane.id == resolvedSelection
                            Button {
                                guard pane.id != selectedPaneID else { return }
                                if reduceMotion {
                                    selectedPaneID = pane.id
                                } else {
                                    withAnimation(LiquidGlassMetrics.spring) {
                                        selectedPaneID = pane.id
                                    }
                                }
                                Self.paneSwitchHaptic.selectionChanged()
                                onSelectPane(pane.id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: pane.systemImageName)
                                        .font(.caption.weight(.semibold))
                                    Text(pane.title)
                                        .font(.footnote.weight(isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                    if pane.pendingApprovalCount > 0 {
                                        Circle()
                                            .fill(.orange)
                                            .frame(width: 6, height: 6)
                                    } else if pane.isActive {
                                        Circle()
                                            .fill(.green)
                                            .frame(width: 6, height: 6)
                                    } else if pane.badgeCount > 0 {
                                        Text("\(pane.badgeCount)")
                                            .font(.caption2.weight(.bold))
                                            .monospacedDigit()
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.red, in: Capsule())
                                    }
                                }
                                .padding(.horizontal, LiquidGlassMetrics.Spacing.small)
                                .frame(minHeight: 44)
                                .foregroundStyle(.primary)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.tint(isSelected ? Color.accentColor.opacity(0.25) : nil).interactive(),
                                         in: Capsule())
                            .overlay {
                                if isSelected {
                                    Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5)
                                        .allowsHitTesting(false)
                                }
                            }
                            .id(pane.id)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
                .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
            }
            .onChange(of: resolvedSelection) { _, next in
                guard let next else { return }
                if reduceMotion {
                    proxy.scrollTo(next, anchor: .center)
                } else {
                    withAnimation(LiquidGlassMetrics.spring) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
        }
    }
}

// MARK: - Individual Pane Surface Views

private struct WalkiePaneSurfaceView: View {
    let pane: PaneSnapshot
    let hasLiveDetail: Bool
    let isPeerConnected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.small) {
            paneHeader
            paneBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var paneHeader: some View {
        HStack(alignment: .center, spacing: LiquidGlassMetrics.Spacing.small) {
            Image(systemName: pane.systemImageName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(
                    cornerRadius: LiquidGlassMetrics.Radius.control, style: .continuous
                ))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    Text(pane.title)
                        .font(.headline)
                        .lineLimit(1)
                    if let agentName = pane.agentName {
                        Text(agentName)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                }
                if let detailLine = headerDetailLine {
                    Text(detailLine)
                        .font(.caption)
                        .foregroundStyle(LegibleSecondaryText.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 4)

            if let host = pane.droneName {
                Label(host, systemImage: "server.rack").font(.caption).lineLimit(1)
            }
            if let statusText = pane.droneStatus ?? pane.statusText, !statusText.isEmpty {
                statusPill(text: statusText, isActive: pane.isActive, needsAttention: pane.pendingApprovalCount > 0)
            }
        }
    }

    private var headerDetailLine: String? {
        if let location = pane.location, !location.isEmpty {
            return location
        }
        if let subtitle = pane.subtitle, !subtitle.isEmpty, subtitle != pane.agentName {
            return subtitle
        }
        return nil
    }

    private func statusPill(text: String, isActive: Bool, needsAttention: Bool) -> some View {
        let dotColor: Color = if needsAttention {
            .orange
        } else if isActive {
            .green
        } else {
            .secondary
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, LiquidGlassMetrics.Spacing.xSmall)
        .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
    }

    @ViewBuilder
    private var paneBody: some View {
        switch pane.kind {
        case .terminal:
            TerminalSnapshotSurface(
                text: pane.terminalText,
                hasLiveDetail: hasLiveDetail,
                isPeerConnected: isPeerConnected,
                agentName: pane.agentName
            )
        case .agentChat:
            AgentChatSnapshotSurface(
                messages: pane.agentMessages ?? [],
                pendingApprovalCount: pane.pendingApprovalCount,
                hasLiveDetail: hasLiveDetail,
                isPeerConnected: isPeerConnected,
                agentName: pane.agentName ?? "Agent"
            )
        case .browser:
            BrowserSnapshotSurface(pane: pane)
        case .editor:
            EditorSnapshotSurface(pane: pane, hasLiveDetail: hasLiveDetail)
        case .device, .simulator, .android, .remoteDesktop:
            StatusCardSnapshotSurface(pane: pane, isPeerConnected: isPeerConnected)
        }
    }
}

private struct TerminalSnapshotSurface: View {
    let text: String?
    let hasLiveDetail: Bool
    let isPeerConnected: Bool
    let agentName: String?

    var body: some View {
        Group {
            if let text, !text.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                            Color.clear
                                .frame(height: 1)
                                .id("terminalBottom")
                        }
                        .padding(LiquidGlassMetrics.Spacing.small)
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: text) {
                        proxy.scrollTo("terminalBottom", anchor: .bottom)
                    }
                }
            } else {
                VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    Image(systemName: "terminal")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(emptyMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if isPeerConnected {
                        Text("Hold Volume Down to dictate · Volume Up to press Enter")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(LiquidGlassMetrics.Spacing.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(.rect(cornerRadius: LiquidGlassMetrics.Radius.card))
        .groupedSurface()
    }

    private var emptyMessage: String {
        if !isPeerConnected {
            return "Connect to Pilot to view live terminal output."
        }
        if !hasLiveDetail {
            return "Syncing terminal screen…"
        }
        if let agentName {
            return "\(agentName) session ready."
        }
        return "Terminal viewport is empty."
    }
}

private struct AgentChatSnapshotSurface: View {
    let messages: [WalkieAgentMessage]
    let pendingApprovalCount: Int
    let hasLiveDetail: Bool
    let isPeerConnected: Bool
    let agentName: String

    var body: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
            if pendingApprovalCount > 0 {
                Label {
                    Text(
                        pendingApprovalCount == 1
                            ? "1 action waiting for approval in Pilot"
                            : "\(pendingApprovalCount) actions waiting for approval in Pilot"
                    )
                    .font(.footnote.weight(.medium))
                } icon: {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(LiquidGlassMetrics.Spacing.small)
                .background(.orange.opacity(0.14), in: RoundedRectangle(
                    cornerRadius: LiquidGlassMetrics.Radius.field, style: .continuous
                ))
            }

            Group {
                if messages.isEmpty {
                    VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.title2)
                            .foregroundStyle(LegibleSecondaryText.color)
                        Text(hasLiveDetail ? "\(agentName) is ready for a prompt." : "Syncing Agent Chat…")
                            .font(.subheadline)
                            .foregroundStyle(LegibleSecondaryText.color)
                        if isPeerConnected {
                            Text("Hold Volume Down to dictate · Volume Up to send")
                                .font(.caption)
                                .foregroundStyle(LegibleSecondaryText.color)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(LiquidGlassMetrics.Spacing.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.small) {
                                ForEach(messages) { message in
                                    agentMessageRow(message)
                                }
                                Color.clear.frame(height: 1).id("chatBottom")
                            }
                            .padding(LiquidGlassMetrics.Spacing.small)
                        }
                        .defaultScrollAnchor(.bottom)
                        .onChange(of: messages) {
                            proxy.scrollTo("chatBottom", anchor: .bottom)
                        }
                    }
                }
            }
            .clipShape(.rect(cornerRadius: LiquidGlassMetrics.Radius.card))
            .groupedSurface()
        }
    }

    @ViewBuilder
    private func agentMessageRow(_ message: WalkieAgentMessage) -> some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: LiquidGlassMetrics.Spacing.xxLarge)
                Text(message.body)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(.horizontal, LiquidGlassMetrics.Spacing.small)
                    .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(
                        cornerRadius: LiquidGlassMetrics.Radius.field, style: .continuous
                    ))
            }
        case .assistant:
            Text(message.body)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(LiquidGlassMetrics.Spacing.small)
                .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(
                    cornerRadius: LiquidGlassMetrics.Radius.field, style: .continuous
                ))
        case .tool:
            HStack(alignment: .top, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                Image(systemName: message.isRunning ? "gearshape.2.fill" : "wrench.and.screwdriver")
                    .font(.caption)
                    .foregroundStyle(message.isRunning ? .green : LegibleSecondaryText.color)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    if let title = message.title, !title.isEmpty {
                        Text(title)
                            .font(.caption.weight(.semibold))
                    }
                    Text(message.body)
                        .font(.caption)
                        .foregroundStyle(LegibleSecondaryText.color)
                        .lineLimit(3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LiquidGlassMetrics.Spacing.small)
            .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
            .background(.fill.quaternary, in: RoundedRectangle(
                cornerRadius: LiquidGlassMetrics.Radius.control, style: .continuous
            ))
        case .approval:
            HStack(alignment: .top, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                Image(systemName: "hand.raised.fill")
                    .font(.caption)
                    .foregroundStyle(message.isRunning ? .orange : LegibleSecondaryText.color)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    if let title = message.title, !title.isEmpty {
                        Text(title).font(.caption.weight(.semibold))
                    }
                    Text(message.body)
                        .font(.caption)
                        .foregroundStyle(LegibleSecondaryText.color)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LiquidGlassMetrics.Spacing.small)
            .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
            .background(.orange.opacity(0.12), in: RoundedRectangle(
                cornerRadius: LiquidGlassMetrics.Radius.control, style: .continuous
            ))
        case .status:
            VStack(alignment: .leading, spacing: 2) {
                if let title = message.title, !title.isEmpty {
                    HStack(spacing: 5) {
                        if message.isRunning {
                            Circle().fill(.green).frame(width: 6, height: 6)
                        }
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LegibleSecondaryText.color)
                    }
                }
                Text(message.body)
                    .font(.footnote)
                    .foregroundStyle(LegibleSecondaryText.color)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LiquidGlassMetrics.Spacing.xSmall)
            .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
        }
    }
}

private struct BrowserSnapshotSurface: View {
    let pane: PaneSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.medium) {
            if let progress = pane.loadProgress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
            VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                Text(pane.subtitle ?? "Start Page")
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let urlString = pane.urlString, !urlString.isEmpty {
                    Text(urlString)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(LegibleSecondaryText.color)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No active page URL.")
                        .font(.subheadline)
                        .foregroundStyle(LegibleSecondaryText.color)
                }
            }
            if let urlString = pane.urlString,
               let url = URL(string: urlString),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                ShareLink("Share Page URL", item: url)
                    .font(.footnote)
                    .liquidGlassButtonStyle()
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(LiquidGlassMetrics.Spacing.medium)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupedSurface()
    }
}

private struct EditorSnapshotSurface: View {
    let pane: PaneSnapshot
    let hasLiveDetail: Bool

    var body: some View {
        Group {
            if let code = pane.editorText, !code.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(code)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(LiquidGlassMetrics.Spacing.small)
                }
            } else {
                VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    Image(systemName: "curlybraces")
                        .font(.title2)
                        .foregroundStyle(LegibleSecondaryText.color)
                    Text(hasLiveDetail ? "No file open in Editor." : "Loading file preview…")
                        .font(.subheadline)
                        .foregroundStyle(LegibleSecondaryText.color)
                }
                .padding(LiquidGlassMetrics.Spacing.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(.rect(cornerRadius: LiquidGlassMetrics.Radius.card))
        .groupedSurface()
    }
}

private struct StatusCardSnapshotSurface: View {
    let pane: PaneSnapshot
    let isPeerConnected: Bool

    var body: some View {
        VStack(spacing: LiquidGlassMetrics.Spacing.small) {
            Image(systemName: pane.systemImageName)
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(pane.isActive ? Color.accentColor : LegibleSecondaryText.color)
            Text(pane.subtitle ?? pane.title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let status = pane.statusText, !status.isEmpty {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(LegibleSecondaryText.color)
                    .multilineTextAlignment(.center)
            }
            if pane.kind == .remoteDesktop, isPeerConnected {
                Text("Hold Volume Down to dictate · Volume Up to press Enter")
                    .font(.caption)
                    .foregroundStyle(LegibleSecondaryText.color)
                    .multilineTextAlignment(.center)
                    .padding(.top, LiquidGlassMetrics.Spacing.xSmall)
            }
        }
        .padding(LiquidGlassMetrics.Spacing.xLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupedSurface()
    }
}
