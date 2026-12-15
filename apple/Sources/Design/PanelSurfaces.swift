import SwiftUI

/// One stationary wash behind a column or presentation. The controls above
/// it use the system glass styles, while data rows stay on a quiet surface.
struct PanelGlow: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if !reduceTransparency && contrast != .increased {
            RadialGradient(
                colors: [.accentColor.opacity(LiquidGlassMetrics.glowOpacity), .clear],
                center: .topLeading, startRadius: 0, endRadius: LiquidGlassMetrics.glowRadius
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct GroupedSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var fill: Color {
        #if os(iOS)
        let background = Color(uiColor: .secondarySystemGroupedBackground)
        return reduceTransparency || contrast == .increased ? background : background.opacity(0.86)
        #elseif os(macOS)
        return reduceTransparency || contrast == .increased
            ? Color(nsColor: .controlBackgroundColor) : Color.primary.opacity(0.045)
        #else
        return reduceTransparency || contrast == .increased ? Color(white: 0.14) : Color.white.opacity(0.09)
        #endif
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: LiquidGlassMetrics.Radius.card, style: .continuous)
        content
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.55 : 0.08))
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    /// For grouped data, separate from the interactive glass layer.
    func groupedSurface() -> some View {
        modifier(GroupedSurface())
    }

    #if os(iOS)
    func panelBackground() -> some View {
        background {
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                PanelGlow()
            }
            .ignoresSafeArea()
        }
    }
    #endif
}
