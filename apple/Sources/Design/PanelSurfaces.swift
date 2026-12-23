import SwiftUI

private struct GroupedSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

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

    private var strokeOpacity: Double {
        if contrast == .increased {
            return LiquidGlassMetrics.Stroke.increasedContrastOpacity
        }
        return colorScheme == .dark
            ? LiquidGlassMetrics.Stroke.darkOpacity
            : LiquidGlassMetrics.Stroke.lightOpacity
    }

    private var strokeWidth: CGFloat {
        contrast == .increased
            ? LiquidGlassMetrics.Stroke.increasedContrastWidth
            : LiquidGlassMetrics.Stroke.width
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: LiquidGlassMetrics.Radius.card, style: .continuous)
        content
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(strokeOpacity), lineWidth: strokeWidth)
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
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
        }
    }
    #endif
}
