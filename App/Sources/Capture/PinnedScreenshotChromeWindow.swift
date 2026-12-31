// App/Sources/Capture/PinnedScreenshotChromeWindow.swift
import AppKit

@MainActor
final class PinnedScreenshotChromeWindow: NSPanel {
    let chromeView: PinnedScreenshotChromeView

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Expand only the transparent controls panel, never the pinned image.
    private static func controlsFrame(for image: NSRect) -> NSRect {
        let size = PinnedScreenshotChromeView.minimumSize(for: image.size)
        guard size != image.size else { return image }
        var origin = NSPoint(x: floor(image.midX - size.width / 2), y: floor(image.midY - size.height / 2))
        if let visible = NSScreen.screens.first(where: { $0.visibleFrame.contains(image) })?.visibleFrame {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
            origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        }
        return NSRect(origin: origin, size: size)
    }

    init(frame: CGRect, activatesApp: Bool = true) {
        let frame = Self.controlsFrame(for: frame)
        chromeView = PinnedScreenshotChromeView(frame: NSRect(origin: .zero, size: frame.size))

        super.init(
            contentRect: frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces]

        chromeView.autoresizingMask = [.width, .height]
        contentView = chromeView
    }

    func sync(to frame: CGRect) {
        setFrame(Self.controlsFrame(for: frame), display: true)
        chromeView.needsLayout = true
    }
}
