import AppKit

/// A number in a fixed width whose digits roll when it changes.
///
/// This is the motion of SwiftUI's numeric text transition, which AppKit does
/// not offer: only the digits that differ move, upward while the number grows.
@MainActor
final class RollingNumberView: NSView {
    private static let duration: TimeInterval = 0.4
    /// A label draws its text this far from its edges.
    private static let labelInset: CGFloat = 2

    private let digitCount: Int
    private let suffix: NSTextField
    private var digits: [NSTextField?]
    private(set) var value: Int?

    var font: NSFont {
        didSet {
            guard font != oldValue else { return }
            suffix.font = font
            digits.forEach { $0?.font = font }
            needsLayout = true
        }
    }

    init(digits digitCount: Int, suffix: String, font: NSFont) {
        self.digitCount = digitCount
        self.font = font
        self.suffix = NSTextField(labelWithString: suffix)
        digits = Array(repeating: nil, count: digitCount)
        super.init(frame: .zero)
        wantsLayer = true
        self.suffix.font = font
        addSubview(self.suffix)
        // The control it is part of already says the number.
        setAccessibilityElement(false)
        self.suffix.setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    /// Clicks belong to the control underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The same for every value, so nothing beside it ever moves.
    var size: NSSize {
        NSSize(width: ceil(suffixStart + textWidth(suffix.stringValue)), height: suffix.fittingSize.height)
    }

    override var intrinsicContentSize: NSSize { size }
    override var firstBaselineOffsetFromTop: CGFloat { suffix.firstBaselineOffsetFromTop }

    /// Shows the last digits of `value`, without leading zeros.
    func show(_ value: Int, animated: Bool) {
        guard value != self.value else { return }
        let isGrowing = value >= (self.value ?? 0)
        self.value = value
        let text = Array(String(max(0, value)).suffix(digitCount))
        layoutSubtreeIfNeeded()
        for slot in 0 ..< digitCount {
            let index = slot - (digitCount - text.count)
            replaceDigit(in: slot, with: index >= 0 ? String(text[index]) : nil, isGrowing: isGrowing, animated: animated)
        }
    }

    private func replaceDigit(in slot: Int, with text: String?, isGrowing: Bool, animated: Bool) {
        let old = digits[slot]
        guard old?.stringValue != text else { return }
        let new = text.map { text in
            let label = NSTextField(labelWithString: text)
            label.font = font
            label.alignment = .center
            label.setAccessibilityElement(false)
            label.frame = frame(ofSlot: slot)
            addSubview(label)
            return label
        }
        digits[slot] = new
        guard animated else { old?.removeFromSuperview(); return }
        let distance = (isGrowing ? 1 : -1) * font.pointSize * 0.75
        let home = frame(ofSlot: slot).origin
        new?.setFrameOrigin(NSPoint(x: home.x, y: home.y + distance))
        new?.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            // Fast at first with a long, soft end, like a well damped spring.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            new?.animator().setFrameOrigin(home)
            new?.animator().alphaValue = 1
            old?.animator().setFrameOrigin(NSPoint(x: home.x, y: home.y - distance))
            old?.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { old?.removeFromSuperview() }
        }
    }

    override func layout() {
        super.layout()
        for (slot, label) in digits.enumerated() { label?.frame = frame(ofSlot: slot) }
        suffix.frame = NSRect(x: suffixStart - Self.labelInset, y: 0,
                              width: ceil(textWidth(suffix.stringValue)) + 2 * Self.labelInset, height: suffix.fittingSize.height)
    }

    private func frame(ofSlot slot: Int) -> NSRect {
        NSRect(x: digitWidth * CGFloat(slot) - Self.labelInset, y: 0,
               width: digitWidth + 2 * Self.labelInset, height: suffix.fittingSize.height)
    }

    /// The widest digit's, so a 1 takes as much room as an 8.
    private var digitWidth: CGFloat { ceil((0 ... 9).map { textWidth(String($0)) }.max() ?? 0) }

    /// Digits of equal width sit closer to a "%" than normal text would.
    private var suffixStart: CGFloat { digitWidth * CGFloat(digitCount) + font.pointSize / 12 }

    private func textWidth(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
}
