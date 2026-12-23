import SwiftUI
import UIKit

/// Isolates high-frequency download progress and live transcript observation
/// from root `ContentView` and `WorkspaceDetailView` so ticks never re-evaluate
/// the workspace list, panel switcher, pager, or trackpad.
struct WalkieTopInsetView: View {
    let transcription: TranscriptionService
    let walkie: WalkieTalkie
    let demoMode: Bool
    let onCancelLoad: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ModelLoadingBannerView(
                transcription: transcription,
                onCancelLoad: onCancelLoad
            )
            WalkieStatusHUDView(
                walkie: walkie,
                transcription: transcription,
                demoMode: demoMode
            )
        }
    }
}

/// Floating download status with its Cancel control beside it: two sibling
/// glass shapes in one container, never glass stacked on glass.
private struct ModelLoadingBannerView: View {
    let transcription: TranscriptionService
    let onCancelLoad: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            if transcription.isModelLoading {
                bannerContent
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(LiquidGlassMetrics.spring, value: transcription.isModelLoading)
    }

    private var bannerContent: some View {
        GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xSmall) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        progressIndicator
                        statusText
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(LiquidGlassMetrics.Spacing.medium)
                    .glassEffect(.regular, in: RoundedRectangle(
                        cornerRadius: LiquidGlassMetrics.Radius.panel, style: .continuous
                    ))
                    cancelButton(fullWidth: true)
                }
            } else {
                HStack(spacing: LiquidGlassMetrics.Spacing.small) {
                    HStack(spacing: LiquidGlassMetrics.Spacing.small) {
                        progressIndicator
                            .frame(width: transcription.modelLoadingFraction == nil ? nil : 56)
                        statusText
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, LiquidGlassMetrics.Spacing.large)
                    .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
                    .frame(maxHeight: .infinity)
                    .glassEffect(.regular, in: Capsule())

                    cancelButton(fullWidth: false)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
        .padding(.bottom, LiquidGlassMetrics.Spacing.xSmall)
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let fraction = transcription.modelLoadingFraction {
            ProgressView(value: fraction)
        } else {
            ProgressView()
        }
    }

    private var statusText: some View {
        Text(transcription.modelLoadingProgress)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func cancelButton(fullWidth: Bool) -> some View {
        Button(action: onCancelLoad) {
            Text("Cancel")
                .frame(maxWidth: fullWidth ? .infinity : nil, maxHeight: fullWidth ? nil : .infinity)
        }
        .liquidGlassButtonStyle()
        .buttonBorderShape(.capsule)
    }
}

/// Isolates live walkie-talkie phase, status copy, and streaming transcript
/// updates into a lightweight subview so partial tokens only redraw this HUD.
private struct WalkieStatusHUDView: View {
    let walkie: WalkieTalkie
    let transcription: TranscriptionService
    let demoMode: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !demoMode || WalkieDemoScenario.showsWalkieHUD,
               walkie.phase != .idle || walkie.statusMessage != nil {
                GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        statusPanel
                        if walkie.phase == .idle, !walkie.transcript.isEmpty {
                            ShareLink("Copy or Share Transcript", item: walkie.transcript)
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                                .liquidGlassButtonStyle()
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
                .padding(.bottom, LiquidGlassMetrics.Spacing.xSmall)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(LiquidGlassMetrics.spring, value: walkie.phase)
        .animation(LiquidGlassMetrics.spring, value: walkie.statusMessage)
    }

    private var statusPanel: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
            Group {
                switch walkie.phase {
                case .preparing:
                    Label("Preparing microphone…", systemImage: "mic")
                case .recording:
                    Label {
                        Text("Recording — release Volume Down to send")
                    } icon: {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(.red)
                            .symbolEffect(.pulse, options: .repeating)
                    }
                case .finishing:
                    Label("Finishing transcription…", systemImage: "waveform")
                case .idle:
                    if let message = walkie.statusMessage { Text(message) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            let text = walkie.displayedTranscript(liveText: transcription.combinedText)
            if !text.isEmpty || walkie.phase == .recording {
                WalkieTranscriptView(text: text, isRecording: walkie.phase == .recording)
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(LiquidGlassMetrics.Spacing.medium)
        .glassEffect(.regular, in: RoundedRectangle(
            cornerRadius: LiquidGlassMetrics.Radius.panel, style: .continuous
        ))
    }
}

/// Isolates `transcription.modelErrorMessage` observation out of root `ContentView`.
struct SpeechErrorAlertHost: View {
    let transcription: TranscriptionService
    @Binding var allowRestrictedNetwork: Bool
    @Binding var storageErrorMessage: String?
    @Binding var showSpeechStorage: Bool
    let onPrepareSpeechModel: (Bool) -> Void

    var body: some View {
        Color.clear
            .alert("Transcription Unavailable", isPresented: Binding(
                get: { transcription.modelErrorMessage != nil },
                set: { if !$0 { transcription.modelErrorMessage = nil } }
            )) {
                Button("Retry", role: .confirm) {
                    transcription.modelErrorMessage = nil
                    onPrepareSpeechModel(allowRestrictedNetwork)
                }
                .keyboardShortcut(.defaultAction)
                Button("Use Cellular") {
                    transcription.modelErrorMessage = nil
                    allowRestrictedNetwork = true
                    onPrepareSpeechModel(true)
                }
                Button("Manage Storage") {
                    storageErrorMessage = transcription.modelErrorMessage
                    transcription.modelErrorMessage = nil
                    showSpeechStorage = true
                }
                Button("Not Now", role: .cancel) { transcription.modelErrorMessage = nil }
            } message: {
                Text(transcription.modelErrorMessage ?? "")
            }
    }
}

/// Isolates `watchDelegate.isWatchReachable` observation so Watch reachability
/// flips only redraw the top-right status icons.
struct DeviceStatusToolbarIconsView: View {
    let watchDelegate: PhoneSessionDelegate
    let isPeerConnected: Bool
    let demoMode: Bool

    private var connectedDevices: [ConnectedDevice] {
        ConnectedDeviceCatalog.devices(
            for: .copilot,
            peerConnected: isPeerConnected,
            deviceStatus: DeviceStatus(
                isWatchConnected: demoMode ? true : watchDelegate.isWatchReachable
            )
        )
    }

    var body: some View {
        ForEach(connectedDevices) { device in
            Image(systemName: device.kind.systemImageName)
                .symbolVariant(device.kind.usesFillVariant ? .fill : .none)
                .foregroundStyle(device.isConnected ? .green : .secondary)
                .accessibilityLabel(device.name ?? device.kind.displayName)
                .accessibilityValue(device.isConnected ? "Connected" : "Disconnected")
                .help(device.name ?? device.kind.displayName)
        }
    }
}

/// Which storage controls the speech sheet offers. While a load runs, the
/// sheet covers the main banner, so it offers that banner's Cancel instead
/// of download actions a tap would silently join.
struct SpeechStorageControls: Equatable {
    let cancelTitle: String?
    let showsRemove: Bool
    let removeEnabled: Bool
    let showsDownload: Bool

    init(isLoading: Bool, isCachedLoad: Bool, hasStoredModel: Bool, isLoaded: Bool) {
        let stored = hasStoredModel || isLoaded
        cancelTitle = isLoading ? (isCachedLoad ? "Cancel Loading" : "Cancel Download") : nil
        showsRemove = stored
        removeEnabled = stored && !isLoading
        showsDownload = !stored && !isLoading
    }

    static func displayedError(service: String?, carried: String?) -> String? {
        service ?? carried
    }
}

struct SpeechModelStorageView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var transcription: TranscriptionService
    @Binding var errorMessage: String?
    let onCancelLoad: () -> Void

    private var controls: SpeechStorageControls {
        SpeechStorageControls(
            isLoading: transcription.isModelLoading,
            isCachedLoad: transcription.isLoadingFromCache,
            hasStoredModel: transcription.hasStoredModel,
            isLoaded: transcription.isModelLoaded
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let message = SpeechStorageControls.displayedError(
                        service: transcription.modelErrorMessage, carried: errorMessage
                    ) {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .font(.footnote)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    }
                    valueRow("Engine", SpeechModelCache.displayName)
                    valueRow("Language", transcription.localeDisplayName)
                    valueRow("Status", transcription.cachedModelSize)
                    if transcription.isModelLoading {
                        loadingRow
                    }
                    storageControls
                } header: {
                    Text("On-Device Speech")
                        .foregroundStyle(LegibleSecondaryText.color)
                } footer: {
                    Text("Speech recognition runs entirely on this iPhone using Apple's on-device Speech engine. Audio never leaves this device.")
                        .foregroundStyle(LegibleSecondaryText.color)
                }

                if let legacySize = transcription.legacyCacheSizeText {
                    Section {
                        valueRow("Legacy Parakeet files", legacySize)
                        Button("Remove Legacy Cache", role: .destructive) {
                            errorMessage = nil
                            Task { await transcription.removeLegacyParakeetCache() }
                        }
                    } header: {
                        Text("Legacy Speech Cache")
                            .foregroundStyle(LegibleSecondaryText.color)
                    } footer: {
                        Text("Unused speech weights from an earlier version of Walkie can be safely removed to free storage.")
                            .foregroundStyle(LegibleSecondaryText.color)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .panelBackground()
            .navigationTitle("Speech")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func valueRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value).foregroundStyle(LegibleSecondaryText.color)
        }
    }

    private var loadingRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.small))
            : AnyLayout(HStackLayout(spacing: LiquidGlassMetrics.Spacing.small))
        return layout {
            if let fraction = transcription.modelLoadingFraction {
                ProgressView(value: fraction)
                    .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 72)
            } else {
                ProgressView()
            }
            Text(transcription.modelLoadingProgress)
                .font(.footnote)
                .foregroundStyle(LegibleSecondaryText.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }

    @ViewBuilder
    private var storageControls: some View {
        let controls = controls
        if let cancelTitle = controls.cancelTitle {
            Button(cancelTitle) {
                errorMessage = nil
                onCancelLoad()
            }
        }
        if controls.showsRemove {
            Button("Release Speech Reservation", role: .destructive) {
                errorMessage = nil
                Task { await transcription.removeCachedModel() }
            }
            .disabled(!controls.removeEnabled)
        }
        if controls.showsDownload {
            Button("Download on Wi-Fi") {
                errorMessage = nil
                Task { _ = await transcription.loadModel(allowRestrictedNetwork: false) }
            }
            Button("Use Cellular") {
                errorMessage = nil
                Task { _ = await transcription.loadModel(allowRestrictedNetwork: true) }
            }
        }
    }
}

/// Root-level swipeable panel switcher above the trackpad: no left/right
/// arrows — swipe directly left or right across the Liquid Glass capsule with
/// 1:1 tracking, rubber-band boundaries, and momentum projection.
struct SwipeablePanelSwitcherBar: View {
    let workspace: WorkspaceSummary?
    /// (workspaceID, tabID)
    let onSelectTab: (UUID, UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0
    @State private var containerWidth: CGFloat = 320

    private static let selectHaptic = UIImpactFeedbackGenerator(style: .medium)

    /// Matches the trackpad's 32pt corner radius (`height / 2 = 32`).
    private let barHeight: CGFloat = 64

    private var tabs: [TabSummary] { workspace?.tabs ?? [] }

    private var currentIndex: Int {
        if let id = workspace?.selectedTabID,
           let index = tabs.firstIndex(where: { $0.id == id }) {
            return index
        }
        return 0
    }

    private var current: TabSummary? {
        tabs.indices.contains(currentIndex) ? tabs[currentIndex] : tabs.first
    }

    private var previousTab: TabSummary? {
        currentIndex > 0 ? tabs[currentIndex - 1] : nil
    }

    private var nextTab: TabSummary? {
        currentIndex + 1 < tabs.count ? tabs[currentIndex + 1] : nil
    }

    var body: some View {
        ZStack {
            if let current {
                if let previousTab, dragOffset > 0 {
                    panelLabel(for: previousTab)
                        .offset(x: dragOffset - containerWidth)
                        .opacity(min(1, Double(abs(dragOffset)) / Double(max(containerWidth * 0.45, 1))))
                }
                if let nextTab, dragOffset < 0 {
                    panelLabel(for: nextTab)
                        .offset(x: dragOffset + containerWidth)
                        .opacity(min(1, Double(abs(dragOffset)) / Double(max(containerWidth * 0.45, 1))))
                }

                panelLabel(for: current)
                    .offset(x: dragOffset)
                    .opacity(max(0.35, 1 - Double(abs(dragOffset)) / Double(max(containerWidth * 0.85, 1))))

                if tabs.count > 1 {
                    pageDots
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 7)
                        .allowsHitTesting(false)
                }
            } else {
                Text("No screens")
                    .font(.callout)
                    .foregroundStyle(.primary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: barHeight)
        .contentShape(Capsule())
        .clipShape(Capsule())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if width > 0 { containerWidth = width }
        }
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    dragOffset = PanelSwipeResolver.visualOffset(
                        translation: value.translation.width,
                        currentIndex: currentIndex,
                        count: tabs.count,
                        containerWidth: containerWidth
                    )
                }
                .onEnded { value in
                    let target = PanelSwipeResolver.targetIndex(
                        currentIndex: currentIndex,
                        count: tabs.count,
                        translation: value.translation.width,
                        predictedEndTranslation: value.predictedEndTranslation.width,
                        containerWidth: containerWidth
                    )
                    if target != currentIndex, let workspace, tabs.indices.contains(target) {
                        Self.selectHaptic.impactOccurred()
                        onSelectTab(workspace.id, tabs[target].id)
                    }
                    if reduceMotion {
                        dragOffset = 0
                    } else {
                        withAnimation(LiquidGlassMetrics.spring) {
                            dragOffset = 0
                        }
                    }
                }
        )
        .glassEffect(.regular.interactive(), in: Capsule())
        .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(tabs.count > 1 ? "Swipe left or right to switch panels" : "")
        .accessibilityAdjustableAction { direction in
            guard let workspace else { return }
            let delta = direction == .increment ? 1 : -1
            let target = currentIndex + delta
            guard tabs.indices.contains(target) else { return }
            Self.selectHaptic.impactOccurred()
            onSelectTab(workspace.id, tabs[target].id)
        }
    }

    private var accessibilityLabelText: String {
        guard let current else { return "No screens" }
        if let subtitle = current.subtitle, !subtitle.isEmpty {
            return "\(current.title), \(subtitle), screen \(currentIndex + 1) of \(tabs.count)"
        }
        return "\(current.title), screen \(currentIndex + 1) of \(tabs.count)"
    }

    private func panelLabel(for tab: TabSummary) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                Image(systemName: tab.systemImageName)
                    .font(.subheadline)
                Text(tab.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if tab.isActive {
                    Circle()
                        .fill(.green)
                        .frame(width: 6, height: 6)
                }
            }
            if let subtitle = tab.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.primary.opacity(0.75))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, LiquidGlassMetrics.Spacing.large)
        .padding(.bottom, tabs.count > 1 ? 8 : 0)
    }

    private var pageDots: some View {
        let dotCount = min(tabs.count, 7)
        let activeDot = tabs.count <= 7
            ? currentIndex
            : Int((Double(currentIndex) / Double(max(tabs.count - 1, 1)) * Double(dotCount - 1)).rounded())
        return HStack(spacing: 5) {
            ForEach(0..<dotCount, id: \.self) { index in
                Circle()
                    .fill(index == activeDot ? Color.primary : Color.primary.opacity(0.28))
                    .frame(width: index == activeDot ? 6 : 5, height: index == activeDot ? 6 : 5)
            }
        }
    }
}

/// Keeps the newest words visible without expanding the workspace list inset.
struct WalkieTranscriptView: View {
    let text: String
    let isRecording: Bool
    @ScaledMetric(relativeTo: .body) private var scaledTranscriptHeight = 96.0

    private var transcriptHeight: CGFloat { min(scaledTranscriptHeight, 160) }

    var body: some View {
        if isRecording {
            scrollingTranscript
                .frame(height: transcriptHeight)
        } else {
            CappedHeightLayout(maxHeight: transcriptHeight) {
                scrollingTranscript
            }
        }
    }

    private var transcriptText: some View {
        VStack(alignment: .leading, spacing: 0) {
            if text.isEmpty && isRecording {
                Label {
                    Text("Listening…")
                } icon: {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                }
            } else {
                Text(text)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("walkie.transcript")
            }
            Color.clear.frame(height: 1).id("transcriptEnd")
        }
        .font(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scrollingTranscript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptText
            }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            .contentMargins(.top, LiquidGlassMetrics.Spacing.xSmall, for: .scrollContent)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: LiquidGlassMetrics.Spacing.xSmall)
                    Color.black
                }
            }
            .padding(.top, -LiquidGlassMetrics.Spacing.xSmall)
            .onChange(of: text) {
                proxy.scrollTo("transcriptEnd", anchor: .bottom)
            }
        }
    }
}

/// Sizes its single child to the child's ideal height, capped at `maxHeight`
/// (a scroll view's ideal height is its content's), and fills the offered width.
private struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = min(ideal.height, maxHeight, proposal.height ?? .infinity)
        return CGSize(width: proposal.width ?? ideal.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
