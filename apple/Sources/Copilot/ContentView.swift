#if DEBUG
import PencilKit
import UIKit

/// Minimal PencilKit-to-wire annotation canvas harness retained in DEBUG builds
/// for `CopilotAnnotationMirrorWiringTests.canvasStrokeReachesWire`. The legacy
/// Plotter SwiftUI mirror UI (`ContentView`, floating chrome, gestures, video
/// view) has been retired in favor of `CopilotSplitViewController`.
@MainActor
final class ZoomableMirrorUIView: UIView, PKCanvasViewDelegate {
    private let contentView = UIView()
    let canvasView = PKCanvasView()
    var onAnnotation: ((AnnotationMessage) -> Bool)?
    var videoSize: CGSize = .zero {
        didSet {
            guard videoSize != oldValue else { return }
            setNeedsLayout()
        }
    }

    private var pilotMirror = AnnotationMirrorSync()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(contentView)
        contentView.backgroundColor = .clear
        canvasView.delegate = self
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        contentView.addSubview(canvasView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        contentView.frame = bounds
        canvasView.frame = contentView.bounds
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        let contentRect = CopilotGeometry.aspectFitRect(contentSize: videoSize, in: canvasView.bounds)
        let appearance = canvasView.traitCollection.userInterfaceStyle
        let strokes = canvasView.drawing.strokes.compactMap {
            Self.annotationStroke(from: $0, contentRect: contentRect, appearance: appearance)
        }
        let send = onAnnotation ?? { _ in false }
        pilotMirror.sync(to: strokes, send: send)
    }

    private static func annotationStroke(
        from stroke: PKStroke,
        contentRect: CGRect,
        appearance: UIUserInterfaceStyle
    ) -> AnnotationStroke? {
        var points: [AnnotationPoint] = []
        points.reserveCapacity(stroke.path.count)
        var widthSum: CGFloat = 0
        for point in stroke.path {
            widthSum += max(point.size.width, point.size.height)
            guard let normalized = CopilotGeometry.normalizedPoint(
                point.location.applying(stroke.transform),
                in: contentRect
            ) else { continue }
            points.append(AnnotationPoint(x: normalized.x, y: normalized.y))
        }
        guard !points.isEmpty else { return nil }

        // PencilKit stores light-appearance ink. Pilot draws literal RGBA.
        let color = PKInkingTool.convertColor(stroke.ink.color, from: .light, to: appearance)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let averageWidth = widthSum / CGFloat(max(1, stroke.path.count))

        return AnnotationStroke(
            color: AnnotationColor.normalized(
                red: Double(red),
                green: Double(green),
                blue: Double(blue),
                alpha: Double(alpha)
            ),
            width: AnnotationStroke.normalizedWidth(
                penWidth: Double(averageWidth),
                contentWidth: Double(contentRect.width),
                contentHeight: Double(contentRect.height)
            ),
            points: points
        )
    }
}
#endif
