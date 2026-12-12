import AppKit

/// A template-sized version of the range ring, contacts and beam in Drone.icon.
@MainActor
enum DroneRadar {
    static let frameCount = 36
    private static let sweep = (0..<frameCount).map { draw(.sweeping, frame: $0) }

    static func image(_ glyph: DroneMenuStatus.Glyph, frame: Int = 0) -> NSImage {
        glyph == .sweeping ? sweep[frame % frameCount] : draw(glyph, frame: 0)
    }

    private static func draw(_ glyph: DroneMenuStatus.Glyph, frame: Int) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: 10, y: 10)
            context.setLineCap(.round)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setFillColor(NSColor.black.cgColor)
            func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                context.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            func line(_ start: CGPoint, _ end: CGPoint, width: CGFloat) {
                context.setLineWidth(width)
                context.move(to: start)
                context.addLine(to: end)
                context.strokePath()
            }
            context.setLineWidth(1.55)
            context.strokeEllipse(in: CGRect(x: -8, y: -8, width: 16, height: 16))
            if glyph == .attention {
                line(CGPoint(x: 0, y: 4), .zero, width: 2)
                dot(0, -3.3, 1.15)
                return true
            }
            context.setLineWidth(1.15)
            context.addArc(center: .zero, radius: 4.3, startAngle: 1.8, endAngle: 6.2, clockwise: false)
            context.strokePath()
            dot(0, 0, 1.4)
            if glyph == .standby {
                context.setBlendMode(.clear)
                line(CGPoint(x: -7, y: 7), CGPoint(x: 7, y: -7), width: 4)
                context.setBlendMode(.normal)
                line(CGPoint(x: -6.8, y: 6.8), CGPoint(x: 6.8, y: -6.8), width: 1.6)
                return true
            }
            dot(2, 4.6, 1.15)
            let angle = CGFloat(27 - frame * 10) * .pi / 180
            if glyph == .sweeping {
                context.move(to: .zero)
                context.addArc(center: .zero, radius: 7.8, startAngle: angle, endAngle: angle + 1.35, clockwise: false)
                context.closePath()
                context.setAlpha(0.48)
                context.fillPath()
                context.setAlpha(1)
                dot(-4, -2, 1.6)
            }
            line(.zero, CGPoint(x: cos(angle) * 7.8, y: sin(angle) * 7.8), width: 1.5)
            if glyph == .pairing {
                context.setBlendMode(.clear)
                dot(5.9, -5.9, 4.3)
                context.setBlendMode(.normal)
                dot(5.9, -5.9, 3)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
