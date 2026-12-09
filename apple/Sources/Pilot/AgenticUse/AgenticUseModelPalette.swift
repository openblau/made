import AppKit

/// Fixed model-to-color mapping shared by the chart color scale, legend,
/// hero list, and breakdown table.
///
/// Each provider uses a standard system color — Claude orange, Codex green,
/// Kimi purple, Grok yellow, Cursor blue, Gemini teal — and each model gets
/// its own shade.
/// The flagship uses the system accent; adjacent models alternate lightness. Color
/// follows the canonical model id — never chart order — so a model keeps its
/// shade when the range filter changes which series are visible. Gray is
/// reserved for unknown models and always travels with the "unpriced" badge,
/// never color alone.
enum AgenticUseModelPalette {
    @MainActor private static var markerCache: [AgenticProvider: NSImage] = [:]

    @MainActor static func providerMarker(for provider: AgenticProvider) -> NSImage? {
        if let cached = markerCache[provider] { return cached }
        let symbol = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [providerColor(for: provider)]))
        symbol?.size = NSSize(width: 7, height: 7)
        if let symbol { markerCache[provider] = symbol }
        return symbol
    }

    static func color(for canonicalModel: String) -> NSColor {
        guard let provider = provider(for: canonicalModel) else { return .gray }
        // Newly discovered priced models also get a stable provider color.
        let index: Int
        if let rank = familyRankByModel[canonicalModel] {
            index = rank
        } else {
            let familyCount = familyCountByProvider[provider] ?? 0
            index = canonicalModel.utf8.reduce(0) { ($0 * 31 + Int($1)) % 16 } + familyCount
        }
        if index == 0 { return providerColor(for: provider) }
        return shade(provider: provider, step: index)
    }

    /// Standard system accent, shared by brand marks and Plan Usage cards.
    static func providerColor(for provider: AgenticProvider) -> NSColor {
        switch provider {
        case .claude: .systemOrange
        case .codex: .systemGreen
        case .kimi: .systemPurple
        case .grok: .systemYellow
        case .cursor: .systemBlue
        case .gemini: .systemTeal
        }
    }

    /// Which provider's hue family a canonical model id belongs to.
    static func provider(for canonicalModel: String) -> AgenticProvider? {
        if canonicalModel.hasPrefix("cursor/") { return .cursor }
        if canonicalModel.hasPrefix("gemini-") || canonicalModel.hasPrefix("antigravity/") { return .gemini }
        if canonicalModel.hasPrefix("claude-") { return .claude }
        if canonicalModel.hasPrefix("gpt-") { return .codex }
        if canonicalModel.hasPrefix("grok") { return .grok }
        if kimiModels.contains(canonicalModel) || canonicalModel.contains("kimi") { return .kimi }
        return nil
    }

    // MARK: - Families

    private static let kimiModels: Set<String> = [
        "k3", "k3-256k", "k3-max", "moonshot-ai/kimi-k3", "kimi-for-coding",
    ]

    private static let familyIndexData: (ranks: [String: Int], counts: [AgenticProvider: Int]) = {
        var ranks: [String: Int] = [:]
        var counts: [AgenticProvider: Int] = [:]
        ranks.reserveCapacity(AgenticModel.presentationOrder.count)
        for model in AgenticModel.presentationOrder {
            guard let provider = Self.provider(for: model) else { continue }
            let rank = counts[provider] ?? 0
            ranks[model] = rank
            counts[provider] = rank + 1
        }
        return (ranks, counts)
    }()

    private static var familyRankByModel: [String: Int] { familyIndexData.ranks }
    private static var familyCountByProvider: [AgenticProvider: Int] { familyIndexData.counts }

    /// Alternate high-contrast shades instead of spreading tiny increments
    /// across the entire catalog. The busiest adjacent models must remain
    /// distinguishable even when a provider has many older models.
    private static func shade(provider: AgenticProvider, step: Int) -> NSColor {
        let color = providerColor(for: provider)
        let cycle = Double(step / 4) * 0.035
        let white: Double
        let black: Double
        switch step % 4 {
        case 0: (white, black) = (0, min(0.22, cycle))
        case 1: (white, black) = (min(0.7, 0.42 + cycle), 0)
        case 2: (white, black) = (min(0.34, 0.18 + cycle), 0)
        default: (white, black) = (0, min(0.45, 0.25 + cycle))
        }
        return color.blended(withFraction: max(white, black), of: white > 0 ? .white : .black) ?? color
    }
}
