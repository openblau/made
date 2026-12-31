import AppKit

@MainActor
final class AgentChatAttachmentStrip: NSView {
    var onRemove: ((UUID) -> Void)?
    private var attachments: [AgentChatAttachment] = []
    private var chips: [AgentChatAttachmentChip] = []
    private var measuredHeight: CGFloat = 0
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight) }
    override var isFlipped: Bool { true }

    func update(_ attachments: [AgentChatAttachment]) {
        guard self.attachments != attachments else { return }
        self.attachments = attachments
        chips.forEach { $0.removeFromSuperview() }
        chips = attachments.map { attachment in
            let chip = AgentChatAttachmentChip(attachment: attachment)
            chip.onRemove = { [weak self] in self?.onRemove?(attachment.id) }
            addSubview(chip)
            return chip
        }
        if attachments.isEmpty { measuredHeight = 0 }
        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 0
        var y: CGFloat = 0
        for chip in chips {
            let width = min(bounds.width, chip.preferredWidth)
            if x > 0, x + width > bounds.width { x = 0; y += 40 }
            chip.frame = NSRect(x: x, y: y, width: max(0, width), height: 34)
            x += width + 6
        }
        let height: CGFloat = chips.isEmpty ? 0 : y + 34
        if measuredHeight != height { measuredHeight = height; invalidateIntrinsicContentSize() }
    }
}

@MainActor
private final class AgentChatAttachmentChip: NSView {
    var onRemove: (() -> Void)?
    private let preview = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let remove = NSButton()
    var preferredWidth: CGFloat { min(240, name.intrinsicContentSize.width + 70) }

    init(attachment: AgentChatAttachment) {
        super.init(frame: .zero)
        name.stringValue = attachment.name
        name.font = PilotTypography.font(size: 12)
        name.textColor = AgentChatPalette.color(.textPrimary)
        name.lineBreakMode = .byTruncatingMiddle
        preview.image = attachment.thumbnail.flatMap(NSImage.init(data:))
            ?? NSImage(systemSymbolName: attachment.isImage ? "photo" : "film", accessibilityDescription: nil)
        preview.imageScaling = .scaleProportionallyUpOrDown
        remove.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove attachment")
        remove.imagePosition = .imageOnly
        remove.isBordered = false
        remove.contentTintColor = AgentChatPalette.color(.textMuted)
        remove.target = self
        remove.action = #selector(removeAttachment)
        remove.toolTip = "Remove \(attachment.name)"
        remove.setAccessibilityLabel("Remove \(attachment.name)")
        setAccessibilityIdentifier("agent-chat.attachment.\(attachment.id)")
        toolTip = attachment.name
        for child in [preview, name, remove] { addSubview(child) }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        preview.frame = NSRect(x: 8, y: 6, width: 24, height: 22)
        name.frame = NSRect(x: 38, y: (bounds.height - name.intrinsicContentSize.height) / 2,
                            width: max(0, bounds.width - 64), height: name.intrinsicContentSize.height)
        remove.frame = NSRect(x: bounds.width - 24, y: 7, width: 18, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        AgentChatPalette.color(.hover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 17, yRadius: 17).fill()
    }

    @objc private func removeAttachment() { onRemove?() }
}
