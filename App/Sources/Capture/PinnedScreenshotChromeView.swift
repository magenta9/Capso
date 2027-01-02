import AppKit

@MainActor
final class PinnedScreenshotChromeView: NSView {
    private static let inset: CGFloat = 12
    private static let side: CGFloat = 32
    private static let step = side + 6
    private static let single = 2 * inset + side
    private static let pair = single + step

    static func minimumSize(for image: NSSize) -> NSSize {
        let stacked = image.width < pair && image.height >= pair
        return NSSize(width: max(image.width, stacked ? single : pair), height: max(image.height, single))
    }

    let closeButton = NSButton()
    let lockButton = NSButton()
    let zoomBadge = NSTextField(labelWithString: "100%")

    override var isFlipped: Bool { true }

    var isLocked = false {
        didSet {
            let imageName = isLocked ? "lock.fill" : "lock.open.fill"
            lockButton.image = NSImage(systemSymbolName: imageName, accessibilityDescription: nil)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        closeButton.bezelStyle = .circular
        closeButton.isBordered = false
        closeButton.contentTintColor = .black
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        closeButton.layer?.cornerRadius = 16
        addSubview(closeButton)

        lockButton.bezelStyle = .circular
        lockButton.isBordered = false
        lockButton.contentTintColor = .black
        lockButton.image = NSImage(systemSymbolName: "lock.open.fill", accessibilityDescription: nil)
        lockButton.wantsLayer = true
        lockButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        lockButton.layer?.cornerRadius = 16
        addSubview(lockButton)

        zoomBadge.alignment = .center
        zoomBadge.font = .systemFont(ofSize: 14, weight: .bold)
        zoomBadge.textColor = .white
        zoomBadge.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        zoomBadge.drawsBackground = true
        zoomBadge.isBordered = false
        zoomBadge.isBezeled = false
        zoomBadge.isEditable = false
        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = 14
        zoomBadge.layer?.masksToBounds = true
        zoomBadge.alphaValue = 0
        addSubview(zoomBadge)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var area = bounds
        if let window, let visible = window.screen?.visibleFrame {
            let clipped = bounds.intersection(convert(window.convertFromScreen(visible), from: nil))
            if !clipped.isNull, Self.minimumSize(for: clipped.size) == clipped.size { area = clipped }
        }
        let stacked = area.width < Self.pair
        let x = stacked ? area.midX - Self.side / 2 : area.minX + Self.inset
        closeButton.frame = NSRect(x: x, y: area.minY + Self.inset, width: Self.side, height: Self.side)
        lockButton.frame = closeButton.frame.offsetBy(dx: stacked ? 0 : area.width - Self.single, dy: stacked ? Self.step : 0)

        let width = min(68, area.width - 4)
        var badge = NSRect(x: area.midX - width / 2, y: closeButton.frame.minY + 2, width: width, height: 28)
        if badge.intersects(closeButton.frame) || badge.intersects(lockButton.frame) {
            badge.origin.y = lockButton.frame.maxY + 6
        }
        zoomBadge.frame = badge
        zoomBadge.isHidden = !area.contains(badge)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === closeButton || hit === lockButton ? hit : nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showZoom(_ scalePercent: Int) {
        zoomBadge.stringValue = "\(scalePercent)%"
        zoomBadge.alphaValue = 1

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            zoomBadge.animator().alphaValue = 1
        }

        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideZoomBadge), object: nil)
        perform(#selector(hideZoomBadge), with: nil, afterDelay: 0.9)
    }

    @objc private func hideZoomBadge() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            zoomBadge.animator().alphaValue = 0
        }
    }
}
