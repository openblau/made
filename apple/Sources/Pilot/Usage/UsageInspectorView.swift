import AppKit
import Observation

enum SettingsTab {
    static let storageKey = "settings.selectedTab"
    static let general = "general"
    static let sidebar = "sidebar"
    static let usage = "usage"
    static let drones = "drones"
}

enum UsageResetCountdown {
    static func text(until date: Date, now: Date) -> String {
        let remaining = Int(date.timeIntervalSince(now))
        guard remaining > 0 else { return "resetting…" }
        let days = remaining / 86400
        let hours = (remaining % 86400) / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        if days > 0 { return "resets in \(days)d \(hours)h" }
        if hours > 0 { return "resets in \(hours)h \(minutes)m" }
        return String(format: "resets in %dm %02ds", minutes, seconds)
    }
}
enum UsageRetryCountdown {
    static func text(until date: Date, now: Date) -> String {
        let remaining = Int(ceil(date.timeIntervalSince(now)))
        guard remaining > 0 else { return "Retrying usage update…" }
        let hours = remaining / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        if hours > 0 { return "Retrying in \(hours)h \(minutes)m." }
        return String(format: "Retrying in %dm %02ds.", minutes, seconds)
    }
}

/// Shared UI metadata, never credential contents.
enum UsageAccount: Int, CaseIterable, Sendable {
    case claude, codex, kimi, grok, cursor, gemini
    var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .kimi: "Kimi"
        case .grok: "Grok"
        case .cursor: "Cursor"
        case .gemini: "Gemini"
        }
    }
    var displayName: String {
        switch self {
        case .claude, .kimi: title + " Code"
        case .gemini: "the Antigravity CLI"
        default: title
        }
    }
    var creditTitle: String {
        switch self {
        case .claude: "Extra usage"
        case .codex: "Codex credits"
        case .kimi: "Booster credits"
        case .grok: "Prepaid & on-demand"
        case .cursor: "On-demand usage"
        case .gemini: "AI credits"
        }
    }
    var consentKey: String {
        switch self {
        case .claude: UsageConsent.claudeKey
        case .codex: UsageConsent.codexKey
        case .kimi: UsageConsent.kimiKey
        case .grok: UsageConsent.grokKey
        case .cursor: UsageConsent.cursorKey
        case .gemini: UsageConsent.geminiKey
        }
    }
    var symbol: String {
        switch self {
        case .claude: "BrandAnthropic"
        case .codex: "BrandOpenAI"
        case .kimi: "BrandMoonshot"
        case .grok: "BrandGrok"
        case .cursor: "BrandCursor"
        case .gemini: "BrandGemini"
        }
    }
    var tint: NSColor {
        switch self {
        case .claude: .systemOrange
        case .codex: .systemGreen
        case .kimi: .systemPurple
        case .grok: .systemYellow
        case .cursor: .systemBlue
        case .gemini: .systemTeal
        }
    }
    /// What enabling the card permits, shown on the card before opt-in.
    var consentPrompt: String {
        switch self {
        case .gemini: "Allow Pilot to run the Antigravity CLI and read the plan usage it reports."
        default: "Allow Pilot to read this CLI's credentials and request plan usage."
        }
    }
    var signInMessage: String {
        switch self {
        case .cursor: UsageSessions.CursorSession.LoadError.missingToken.message
        case .gemini: "Antigravity CLI not found or not signed in. Install it, run agy in a terminal to sign in, then refresh."
        case .kimi: "Not signed in. Run kimi login in a terminal to log in, then refresh."
        default: "Not signed in. Run \(title.lowercased()) in a terminal to log in, then refresh."
        }
    }
    var apiUsageDashboard: URL? {
        switch self {
        case .claude: URL(string: "https://platform.claude.com/usage")
        case .codex: URL(string: "https://platform.openai.com/usage")
        default: nil
        }
    }
    var documentationURL: URL {
        let string: String
        switch self {
        case .claude: string = "https://code.claude.com/docs/en/overview"
        case .codex: string = "https://developers.openai.com/codex/cli"
        case .kimi: string = "https://www.kimi.ai/help/kimi-code/cli-getting-started"
        case .grok: string = "https://docs.x.ai/build/overview"
        case .cursor: string = "https://cursor.com/docs"
        case .gemini: string = "https://antigravity.google/docs/cli"
        }
        return URL(string: string)!
    }
    var disclosure: String {
        switch self {
        case .claude:
            "When enabled, Pilot reads Claude Code's credential file or Keychain item and sends its bearer token only to Anthropic's usage endpoint. Keychain access may prompt once."
        case .codex:
            "When enabled, Pilot reads ~/.codex/auth.json and sends its bearer token only to ChatGPT's Codex usage endpoint."
        case .kimi:
            "When enabled, Pilot reads Kimi Code's credential file under $KIMI_CODE_HOME (or ~/.kimi-code), with legacy ~/.kimi fallback, and sends its bearer token only to Kimi's usage and sign-in endpoints. Kimi's fifteen-minute tokens rotate on refresh, so when the stored token has expired Pilot refreshes it and saves the rotated token back to Kimi Code's own credential file — keeping both Pilot and the kimi CLI signed in."
        case .grok:
            "When enabled, Pilot reads $GROK_HOME/auth.json (or ~/.grok/auth.json) and sends its bearer token only to xAI's usage and sign-in endpoints. Grok's six-hour tokens rotate on refresh, so when the stored token has expired Pilot refreshes it and saves the rotated token back to auth.json — keeping both Pilot and the grok CLI signed in."
        case .cursor:
            "When enabled, Pilot reads the Cursor desktop app's session and its Cursor Safe Storage Keychain item. macOS may ask for access. The session is sent only to cursor.com's usage endpoints; Pilot never rewrites it. Website and agent CLI logins are separate."
        case .gemini:
            "When enabled, Pilot runs the Antigravity CLI's own agy usage command and reads the limits it prints. Pilot never reads your Google sign-in: the CLI keeps it in its own Keychain item and contacts Google itself."
        }
    }
    @MainActor func state(in store: UsageStore) -> ProviderState {
        switch self {
        case .claude: store.anthropic
        case .codex: store.openAI
        case .kimi: store.moonshot
        case .grok: store.xAI
        case .cursor: store.anysphere
        case .gemini: store.google
        }
    }
}

@MainActor
private final class UsageInspectorRootView: NSView {
    var onWindowChange: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?()
    }
}

@MainActor
final class UsageViewController: NSViewController {
    let store: UsageStore
    let defaults: UserDefaults
    var onOpenSettings: (() -> Void)?
    private let header = InspectorSectionHeader()
    private let stack = InspectorNativeUI.vertical()
    private var cards: [UsageAccount: NativeProviderUsageCard] = [:]
    private var isActive = false
    private var generation = 0
    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var preferencesObserver: NSObjectProtocol?
    private var zoomObserver: NSObjectProtocol?
    private var lastConsentMask: UInt8 = 0
    private var lastZoom: Double = 0

    init(store: UsageStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        let root = UsageInspectorRootView()
        root.onWindowChange = { [weak self] in self?.syncCountdownTimer() }
        view = root
        let scroll = NSScrollView()
        stack.fillsWidth = true
        for account in UsageAccount.allCases {
            let card = NativeProviderUsageCard(account: account, defaults: defaults)
            card.identifier = .init("usage.card.\(account.title.lowercased())")
            card.enable = { [weak self] in
                guard let self else { return }
                self.defaults.set(true, forKey: account.consentKey)
                NotificationCenter.default.post(name: UsageConsent.changedNotification, object: nil)
            }
            card.openSettings = { [weak self] in
                guard let self else { return }
                self.defaults.set(SettingsTab.usage, forKey: SettingsTab.storageKey)
                self.onOpenSettings?()
            }
            cards[account] = card
            stack.addArrangedSubview(card)
        }
        InspectorNativeUI.scrollDocument(stack, in: scroll, inset: 8)
        let layout = InspectorNativeUI.vertical([header, scroll], spacing: 0)
        layout.fillsWidth = true
        InspectorNativeUI.pin(layout, in: view)
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        header.refresh = { [weak self] in self?.store.reload() }
        lastConsentMask = currentConsentMask()
        lastZoom = InspectorNativeUI.zoom(defaults: defaults)
        render()
    }
    override func viewDidAppear() { super.viewDidAppear(); setPresentationActive(true) }
    override func viewWillDisappear() { setPresentationActive(false); super.viewWillDisappear() }
    isolated deinit { setPresentationActive(false) }

    func setPresentationActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        generation += 1
        if active {
            _ = view
            lastConsentMask = currentConsentMask()
            lastZoom = InspectorNativeUI.zoom(defaults: defaults)
            preferencesObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleDefaultsChanged() }
            }
            zoomObserver = NotificationCenter.default.addObserver(
                forName: .cockpitUIZoomDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    let zoom = InspectorNativeUI.zoom(defaults: self.defaults)
                    guard zoom != self.lastZoom else { return }
                    self.lastZoom = zoom
                    self.render(force: true)
                }
            }
            observe(generation: generation)
        } else {
            stopCountdownTimer()
            if let preferencesObserver { NotificationCenter.default.removeObserver(preferencesObserver) }
            preferencesObserver = nil
            if let zoomObserver { NotificationCenter.default.removeObserver(zoomObserver) }
            zoomObserver = nil
        }
    }

    func refresh() {
        if isViewLoaded {
            lastConsentMask = currentConsentMask()
            lastZoom = InspectorNativeUI.zoom(defaults: defaults)
            render()
        }
    }

    private func currentConsentMask() -> UInt8 {
        var mask: UInt8 = 0
        for account in UsageAccount.allCases where defaults.bool(forKey: account.consentKey) {
            mask |= (1 << UInt8(account.rawValue))
        }
        return mask
    }

    private func handleDefaultsChanged() {
        guard isActive else { return }
        let mask = currentConsentMask()
        let zoom = InspectorNativeUI.zoom(defaults: defaults)
        let zoomChanged = zoom != lastZoom
        guard mask != lastConsentMask || zoomChanged else { return }
        lastConsentMask = mask
        lastZoom = zoom
        render(force: zoomChanged)
    }

    private func observe(generation: Int) {
        guard isActive, generation == self.generation else { return }
        withObservationTracking { render() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, generation == self.generation else { return }
                self.observe(generation: generation)
            }
        }
    }

    private func render(force: Bool = false) {
        guard isViewLoaded else { return }
        header.update(title: "Usage & Credits", symbol: "chart.bar.xaxis", loading: store.isLoading,
                      refreshHelp: "Refresh usage", defaults: defaults)
        for account in UsageAccount.allCases {
            let enabled = defaults.bool(forKey: account.consentKey)
            guard let card = cards[account] else { continue }
            card.isHidden = !enabled
            // Skip building hidden/disabled cards until the user enables them.
            guard enabled else { continue }
            let state = account.state(in: store)
            card.update(state: state, force: force)
        }
        syncCountdownTimer()
    }

    private func syncCountdownTimer() {
        guard isActive, isViewLoaded, view.window != nil else {
            stopCountdownTimer()
            return
        }
        let now = Date()
        var nearestRemaining: TimeInterval?
        for card in cards.values where !card.isHidden {
            if let rem = card.nearestCountdownRemaining(now: now) {
                nearestRemaining = nearestRemaining.map { min($0, rem) } ?? rem
            }
        }
        guard let nearestRemaining else {
            stopCountdownTimer()
            return
        }
        // Only tick at 1 Hz when a visible countdown displays seconds (< 1 hour).
        let desiredInterval: TimeInterval = nearestRemaining < 3_600 ? 1 : 30
        if timer == nil || timerInterval != desiredInterval {
            stopCountdownTimer()
            timerInterval = desiredInterval
            let scheduled = Timer.scheduledTimer(withTimeInterval: desiredInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, self.view.window != nil else { return }
                    let tickNow = Date()
                    for card in self.cards.values where !card.isHidden {
                        card.updateCountdowns(now: tickNow)
                    }
                    self.syncCountdownTimer()
                }
            }
            if desiredInterval > 1 { scheduled.tolerance = 5 }
            timer = scheduled
        }
    }

    private func stopCountdownTimer() {
        timer?.invalidate()
        timer = nil
        timerInterval = 0
    }
}

@MainActor
private final class NativeProviderUsageCard: NSView {
    private enum Row {
        case heading(icon: NSImageView, title: NSTextField, plan: NSTextField?)
        case singleLine(NSTextField)
        case wrapping(NSTextField)
        case pair(left: NSTextField, right: NSTextField)
        case spinner(NSProgressIndicator, NSTextField)
        case bar(UsageProgressBar)
        case action(NSButton)
        case links([NSButton])
    }

    let account: UsageAccount
    let defaults: UserDefaults
    var enable: (() -> Void)?
    var openSettings: (() -> Void)?

    private let material = PilotMaterialView(content: NSView(), cornerRadius: PilotCardStyle.cornerRadius)
    private var state: ProviderState?
    private var rows: [Row] = []
    private var countdowns: [(field: NSTextField, deadline: Date, retry: Bool)] = []
    private var laidOutWidth: CGFloat = 0
    private var computedHeight: CGFloat = 0
    private lazy var heightConstraint: NSLayoutConstraint = {
        let constraint = heightAnchor.constraint(equalToConstant: 0)
        constraint.priority = .defaultHigh
        constraint.isActive = true
        return constraint
    }()

    private static var iconCache: [UsageAccount: NSImage] = [:]
    private static let creditsNumberStyle = FloatingPointFormatStyle<Double>.number
        .grouping(.automatic).precision(.fractionLength(0...2))
    private static var currencyStyles: [String: FloatingPointFormatStyle<Double>.Currency] = [:]

    private static func brandIcon(for account: UsageAccount) -> NSImage {
        if let cached = iconCache[account] { return cached }
        let image = NSImage(named: account.symbol) ?? NSImage()
        iconCache[account] = image
        return image
    }

    private static func currencyStyle(for code: String) -> FloatingPointFormatStyle<Double>.Currency {
        if let cached = currencyStyles[code] { return cached }
        let style = FloatingPointFormatStyle<Double>.Currency(code: code).precision(.fractionLength(2))
        currencyStyles[code] = style
        return style
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: computedHeight) }

    init(account: UsageAccount, defaults: UserDefaults) {
        self.account = account
        self.defaults = defaults
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = PilotCardStyle.cornerRadius
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func nearestCountdownRemaining(now: Date) -> TimeInterval? {
        var nearest: TimeInterval?
        for item in countdowns {
            let remaining = item.deadline.timeIntervalSince(now)
            nearest = nearest.map { min($0, remaining) } ?? remaining
        }
        return nearest
    }

    func update(state newState: ProviderState, force: Bool) {
        guard force || state != newState else { return }
        state = newState
        subviews.filter { $0 !== material }.forEach { $0.removeFromSuperview() }
        rows.removeAll(keepingCapacity: true)
        countdowns.removeAll(keepingCapacity: true)

        let icon = NSImageView(image: Self.brandIcon(for: account))
        icon.contentTintColor = account.tint
        icon.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        icon.setAccessibilityElement(false)
        let titleField = singleLineLabel(account.title, weight: .semibold)
        let planField = newState.displayedUsage?.planLabel.map {
            singleLineLabel($0, size: 10, color: .secondaryLabelColor)
        }
        addSubview(icon)
        addSubview(titleField)
        if let planField { addSubview(planField) }
        rows.append(.heading(icon: icon, title: titleField, plan: planField))

        switch newState {
        case .disabled:
            appendWrapping(account.consentPrompt, color: .secondaryLabelColor)
            appendAction(InspectorActionButton("Enable Usage", symbol: "checkmark.circle") { [weak self] in self?.enable?() })
        case .loading:
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            spinner.setAccessibilityLabel("Loading usage")
            let text = singleLineLabel("Loading usage…", color: .secondaryLabelColor)
            addSubview(spinner)
            addSubview(text)
            rows.append(.spinner(spinner, text))
        case .notSignedIn: setup(account.signInMessage)
        case .error(let message): setup(message)
        case .usage(let usage): appendUsage(usage)
        case .rateLimited(let deadline, let usage):
            if let usage { appendUsage(usage) }
            appendWrapping(
                usage == nil ? "Usage updates temporarily rate limited."
                    : "Usage updates temporarily rate limited. Showing last available usage.",
                color: .secondaryLabelColor
            )
            appendCountdown(deadline, retry: true)
        }

        if let dashboard = account.apiUsageDashboard, newState != .disabled {
            let button = InspectorActionButton("API usage", symbol: "arrow.up.forward") {
                NSWorkspace.shared.open(dashboard)
            }
            button.isBordered = false
            button.toolTip = "Open the organization’s API usage dashboard"
            var links: [NSButton] = [button]
            if account == .claude, let billing = URL(string: "https://platform.claude.com/settings/billing") {
                let credits = InspectorActionButton("API credits", symbol: "arrow.up.forward") {
                    NSWorkspace.shared.open(billing)
                }
                credits.isBordered = false
                credits.toolTip = "View purchased credits, promotional credits, and expiration dates in Claude Console"
                links.append(credits)
            }
            links.forEach(addSubview)
            rows.append(.links(links))
        }
        updateCountdowns(now: Date())
        laidOutWidth = 0
        layoutRows(width: bounds.width > 0 ? bounds.width : 320)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width > 0 ? bounds.width : 320
        if abs(laidOutWidth - width) > 0.25 {
            layoutRows(width: width)
        }
    }

    private func layoutRows(width: CGFloat) {
        laidOutWidth = width
        let inset: CGFloat = 10
        let spacing: CGFloat = 8
        let inner = max(1, width - inset * 2)
        var y = inset

        for (index, row) in rows.enumerated() {
            if index > 0 { y += spacing }
            switch row {
            case .heading(let icon, let title, let plan):
                let titleSize = title.fittingSize
                let planSize = plan?.fittingSize ?? .zero
                let rowH = max(18, titleSize.height, planSize.height)
                icon.frame = NSRect(x: inset, y: y + (rowH - 18) / 2, width: 18, height: 18)
                let titleX = inset + 18 + 8
                let titleW = min(ceil(titleSize.width) + 2, max(0, width - inset - titleX))
                title.frame = NSRect(x: titleX, y: y + (rowH - titleSize.height) / 2, width: titleW, height: titleSize.height)
                if let plan {
                    let planX = title.frame.maxX + 8
                    let planW = max(0, width - inset - planX)
                    plan.frame = NSRect(x: planX, y: y + (rowH - planSize.height) / 2, width: planW, height: planSize.height)
                }
                y += rowH

            case .singleLine(let field):
                let h = ceil(field.fittingSize.height)
                field.frame = NSRect(x: inset, y: y, width: inner, height: h)
                y += h

            case .wrapping(let field):
                let h = ceil(field.sizeThatFits(NSSize(width: inner, height: .greatestFiniteMagnitude)).height)
                field.frame = NSRect(x: inset, y: y, width: inner, height: h)
                y += h

            case .pair(let left, let right):
                let leftSize = left.fittingSize
                let rightSize = right.fittingSize
                let rowH = ceil(max(leftSize.height, rightSize.height))
                let rightW = min(ceil(rightSize.width) + 2, inner)
                let leftW = max(0, inner - rightW - 8)
                left.frame = NSRect(x: inset, y: y + (rowH - leftSize.height) / 2, width: leftW, height: leftSize.height)
                right.frame = NSRect(x: inset + inner - rightW, y: y + (rowH - rightSize.height) / 2, width: rightW, height: rightSize.height)
                y += rowH

            case .spinner(let indicator, let label):
                let indSize = indicator.fittingSize
                let labelSize = label.fittingSize
                let rowH = ceil(max(indSize.height, labelSize.height))
                indicator.frame = NSRect(x: inset, y: y + (rowH - indSize.height) / 2, width: indSize.width, height: indSize.height)
                let lx = inset + indSize.width + 8
                label.frame = NSRect(x: lx, y: y + (rowH - labelSize.height) / 2, width: max(0, width - inset - lx), height: labelSize.height)
                y += rowH

            case .bar(let bar):
                bar.frame = NSRect(x: inset, y: y, width: inner, height: UsageProgressBar.height)
                y += UsageProgressBar.height

            case .action(let button):
                let size = button.fittingSize
                button.frame = NSRect(x: inset, y: y, width: min(inner, ceil(size.width)), height: ceil(size.height))
                y += ceil(size.height)

            case .links(let buttons):
                var x = inset
                var rowH: CGFloat = 0
                for button in buttons {
                    let size = button.fittingSize
                    rowH = max(rowH, ceil(size.height))
                    button.frame = NSRect(x: x, y: y, width: ceil(size.width), height: ceil(size.height))
                    x += ceil(size.width) + 8
                }
                y += rowH
            }
        }

        let total = y + inset
        if abs(computedHeight - total) > 0.25 {
            computedHeight = total
            heightConstraint.constant = total
            invalidateIntrinsicContentSize()
        }
    }

    func updateCountdowns(now: Date) {
        for item in countdowns {
            let next = item.retry ? UsageRetryCountdown.text(until: item.deadline, now: now)
                : UsageResetCountdown.text(until: item.deadline, now: now)
            if item.field.stringValue != next {
                item.field.stringValue = next
            }
        }
    }

    private func singleLineLabel(
        _ text: String,
        size: CGFloat = 12,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor
    ) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = InspectorNativeUI.font(size, weight: weight, defaults: defaults)
        field.textColor = color
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private func appendSingleLine(
        _ text: String,
        size: CGFloat = 12,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor
    ) {
        let field = singleLineLabel(text, size: size, weight: weight, color: color)
        addSubview(field)
        rows.append(.singleLine(field))
    }

    private func appendWrapping(
        _ text: String,
        size: CGFloat = 12,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor
    ) {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = InspectorNativeUI.font(size, weight: weight, defaults: defaults)
        field.textColor = color
        addSubview(field)
        rows.append(.wrapping(field))
    }

    private func appendAction(_ button: NSButton) {
        addSubview(button)
        rows.append(.action(button))
    }

    private func setup(_ message: String) {
        appendWrapping(message, color: .secondaryLabelColor)
        appendAction(InspectorActionButton("Set Up", symbol: "arrow.up.forward") { [weak self] in self?.openSettings?() })
    }

    private func appendUsage(_ usage: ProviderUsage) {
        if usage.windows.isEmpty && usage.credits == nil {
            appendSingleLine("No usage reported for this window.", color: .secondaryLabelColor)
        }
        if !usage.windows.isEmpty {
            appendSingleLine("Subscription", size: 11, weight: .semibold, color: .secondaryLabelColor)
        }
        for window in usage.windowsInDisplayOrder {
            let nameField = singleLineLabel(window.name, weight: .medium)
            let pctText = "\(Int((window.utilization * 100).rounded()))%"
            let valueField = singleLineLabel(pctText, weight: .semibold,
                                             color: window.utilization >= 0.9 ? .systemRed : .labelColor)
            valueField.alignment = .right
            addSubview(nameField)
            addSubview(valueField)
            rows.append(.pair(left: nameField, right: valueField))

            let level = UsageProgressBar(fraction: window.utilization,
                                         tint: window.utilization >= 0.9 ? .systemRed : account.tint)
            level.setAccessibilityLabel(window.name)
            level.setAccessibilityValue(pctText)
            addSubview(level)
            rows.append(.bar(level))
            if let reset = window.resetsAt { appendCountdown(reset, retry: false) }
        }
        if let credits = usage.credits, !credits.isEmpty {
            appendCredits(credits)
        }
    }

    private func appendCountdown(_ deadline: Date, retry: Bool) {
        let field = singleLineLabel("", color: .secondaryLabelColor)
        field.font = .monospacedDigitSystemFont(ofSize: InspectorNativeUI.font(defaults: defaults).pointSize, weight: .regular)
        countdowns.append((field, deadline, retry))
        addSubview(field)
        rows.append(.singleLine(field))
    }

    private func appendCredits(_ credits: CreditInfo) {
        let hasMonthly = credits.unlimited || credits.used != nil || credits.limit != nil || credits.utilization != nil
        if let balance = credits.balance { creditLine(hasMonthly ? "Balance" : "Credits", amount(balance, unit: credits.unit)) }
        if credits.unlimited {
            if let used = credits.used { creditLine("Used this month", amount(used, unit: credits.unit)) }
            creditLine(credits.balance == nil && credits.used == nil ? "Credits" : "Monthly limit", "Unlimited")
        } else if let used = credits.used, let limit = credits.limit {
            creditLine(credits.balance == nil ? "Credits" : "Monthly", "\(amount(used, unit: credits.unit)) / \(amount(limit, unit: credits.unit)) used")
        } else if let utilization = credits.utilization, utilization.isFinite {
            creditLine(credits.balance == nil ? "Credits" : "Monthly", "\(Int((utilization * 100).rounded()))% used")
        } else if let used = credits.used {
            creditLine(credits.balance == nil ? "Credits" : "Monthly", "\(amount(used, unit: credits.unit)) used")
        } else if let limit = credits.limit {
            creditLine(credits.balance == nil ? "Credits" : "Monthly", "\(amount(limit, unit: credits.unit)) limit")
        }
        if let fraction = credits.fractionUsed {
            let level = UsageProgressBar(fraction: fraction, tint: fraction >= 0.9 ? .systemRed : account.tint)
            level.identifier = .init("usage.credits.\(account.title.lowercased())")
            level.setAccessibilityLabel(account.creditTitle)
            level.setAccessibilityValue("\(Int((fraction * 100).rounded()))% used")
            addSubview(level)
            rows.append(.bar(level))
        }
    }

    private func creditLine(_ title: String, _ value: String) {
        let left = singleLineLabel(title, weight: .medium, color: .secondaryLabelColor)
        let right = singleLineLabel(value)
        right.alignment = .right
        addSubview(left)
        addSubview(right)
        rows.append(.pair(left: left, right: right))
    }

    private func amount(_ value: Double, unit: CreditUnit) -> String {
        guard value.isFinite else { return "Unavailable" }
        return switch unit {
        case .credits: "\(value.formatted(Self.creditsNumberStyle)) credits"
        case .currency(let code): value.formatted(Self.currencyStyle(for: code))
        }
    }
}

/// A slim capsule progress bar: a rounded track with a rounded fill.
@MainActor
final class UsageProgressBar: NSView {
    static let height: CGFloat = 8
    private let fraction: Double
    private let tint: NSColor

    init(fraction: Double, tint: NSColor) {
        self.fraction = min(max(fraction, 0), 1)
        self.tint = tint
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard fraction > 0 else { return }
        // Keep a visible dot for tiny values rather than a sliver.
        let width = max(bounds.height, bounds.width * fraction)
        tint.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
                     xRadius: radius, yRadius: radius).fill()
    }
}
