import AppKit

@MainActor
final class AgenticUseInsightsView: AgenticUseCardView {
    private var entries: [AgenticUseInsightRow] = []
    init(insights: [AgenticUseInsight]) {
        super.init(title: "Insights")
        update(insights: insights)
    }
    required init?(coder: NSCoder) { nil }
    func update(insights: [AgenticUseInsight]) {
        entries.forEach { $0.removeFromSuperview() }
        entries = insights.map(AgenticUseInsightRow.init)
        entries.forEach(addSubview)
        needsLayout = true
    }
    private func columns(for width: CGFloat) -> Int {
        max(1, min(entries.count, Int(max(0, width - 32) / (208 * AgenticUseLayout.zoom))))
    }
    override func preferredHeight(for width: CGFloat) -> CGFloat {
        let columns = columns(for: width)
        let cellWidth = max(1, (width - 32 - CGFloat(columns - 1) * 16) / CGFloat(columns))
        let rows = stride(from: 0, to: entries.count, by: columns)
        return 48 * AgenticUseLayout.zoom + rows.reduce(CGFloat(0)) { height, start in
            height + (entries[start..<min(entries.count, start + columns)].map { $0.height(for: cellWidth) }.max() ?? 0) + 12
        }
    }
    override func layout() {
        super.layout()
        let columns = columns(for: bounds.width)
        let width = max(1, (bounds.width - 32 - CGFloat(columns - 1) * 16) / CGFloat(columns))
        var y = 44 * AgenticUseLayout.zoom
        for start in stride(from: 0, to: entries.count, by: columns) {
            let end = min(entries.count, start + columns)
            let height = entries[start..<end].map { $0.height(for: width) }.max() ?? 0
            for index in start..<end {
                entries[index].frame = NSRect(x: 16 + CGFloat(index - start) * (width + 16), y: y, width: width, height: height)
            }
            y += height + 12
        }
    }
    static func symbol(for kind: AgenticUseInsight.Kind) -> String {
        switch kind {
        case .cacheHitRate: "arrow.triangle.2.circlepath"
        case .spike: "waveform.path.ecg"
        case .costChange: "dollarsign"
        case .topModel: "crown.fill"
        }
    }
    static func tint(for kind: AgenticUseInsight.Kind) -> NSColor {
        switch kind {
        case .cacheHitRate: .systemGreen
        case .spike: .systemOrange
        case .costChange: .systemBlue
        case .topModel: .systemPurple
        }
    }
}

@MainActor
private final class AgenticUseInsightRow: AgenticUseFlippedView {
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let icon = NSImageView()
    private let tint: NSColor
    private var measuredWidth: CGFloat = -1
    private var measuredZoom: CGFloat = -1
    private var cachedTitleHeight: CGFloat = 0
    private var cachedDetailHeight: CGFloat = 0

    private static var iconCache: [AgenticUseInsight.Kind: NSImage] = [:]

    private static func iconImage(for kind: AgenticUseInsight.Kind) -> NSImage? {
        if let cached = iconCache[kind] { return cached }
        guard let image = NSImage(systemSymbolName: AgenticUseInsightsView.symbol(for: kind), accessibilityDescription: nil) else {
            return nil
        }
        iconCache[kind] = image
        return image
    }

    init(_ insight: AgenticUseInsight) {
        tint = AgenticUseInsightsView.tint(for: insight.kind)
        super.init(frame: .zero)
        title.stringValue = insight.title
        detail.stringValue = insight.detail
        detail.textColor = .secondaryLabelColor
        icon.image = Self.iconImage(for: insight.kind)
        icon.contentTintColor = tint
        icon.setAccessibilityElement(false)
        [title, detail, icon].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(insight.title). \(insight.detail)")
    }
    required init?(coder: NSCoder) { nil }
    private func measureIfNeeded(textWidth: CGFloat, zoom: CGFloat) {
        let clamped = max(1, textWidth)
        guard measuredWidth != clamped || measuredZoom != zoom else { return }
        measuredWidth = clamped
        measuredZoom = zoom
        let titleFont = AgenticUseLayout.font(.body, weight: .semibold)
        let detailFont = AgenticUseLayout.font(.meta)
        title.font = titleFont
        detail.font = detailFont
        let box = NSSize(width: clamped, height: .greatestFiniteMagnitude)
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        cachedTitleHeight = ceil((title.stringValue as NSString).boundingRect(with: box, options: opts, attributes: [.font: titleFont]).height) + 4
        cachedDetailHeight = ceil((detail.stringValue as NSString).boundingRect(with: box, options: opts, attributes: [.font: detailFont]).height) + 4
    }
    func height(for width: CGFloat) -> CGFloat {
        let z = AgenticUseLayout.zoom
        measureIfNeeded(textWidth: width - 40 * z, zoom: z)
        return max(36 * z, cachedTitleHeight + cachedDetailHeight + 4)
    }
    override func layout() {
        super.layout()
        let z = AgenticUseLayout.zoom
        icon.frame = NSRect(x: 7 * z, y: 7 * z, width: 18 * z, height: 18 * z)
        let x = 40 * z
        let width = max(1, bounds.width - x)
        measureIfNeeded(textWidth: width, zoom: z)
        title.frame = NSRect(x: x, y: 0, width: width, height: cachedTitleHeight)
        detail.frame = NSRect(x: x, y: cachedTitleHeight + 4, width: width, height: max(0, bounds.height - cachedTitleHeight - 4))
    }
    override func draw(_ dirtyRect: NSRect) {
        tint.withAlphaComponent(0.16).setFill()
        let size = 32 * AgenticUseLayout.zoom
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size), xRadius: PilotPageCard.insetRadius, yRadius: PilotPageCard.insetRadius).fill()
    }
}
