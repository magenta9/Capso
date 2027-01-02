import AppKit
import AVKit
import SharedKit

@MainActor
final class QuickAccessPreviewWindow: NSPanel {
    var onClose: (() -> Void)?

    convenience init(image: CGImage, anchorScreen: NSScreen?) {
        self.init(imageSize: CGSize(width: image.width, height: image.height), anchorScreen: anchorScreen)
        let imageView = NSImageView(frame: contentView?.bounds ?? .zero)
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.black.cgColor
        contentView = imageView
    }

    convenience init(recording: RecordingCard, anchorScreen: NSScreen?) {
        self.init(imageSize: recording.size, anchorScreen: anchorScreen)
        let playerView = AVPlayerView(frame: contentView?.bounds ?? .zero)
        playerView.player = AVPlayer(url: recording.source)
        playerView.controlsStyle = .floating
        playerView.autoresizingMask = [.width, .height]
        contentView = playerView
    }

    private init(imageSize: CGSize, anchorScreen: NSScreen?) {
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let previewSize = QuickAccessPreviewGeometry.contentSize(
            imagePixelSize: imageSize,
            availableSize: screen.visibleFrame.size,
            maxViewportFraction: 0.82
        )
        let contentWidth = max(320, previewSize.width)
        let contentHeight = max(220, previewSize.height)
        let contentRect = NSRect(
            x: screen.visibleFrame.midX - contentWidth / 2,
            y: screen.visibleFrame.midY - contentHeight / 2,
            width: contentWidth,
            height: contentHeight
        )

        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        // AppKit creates titled windows on the main screen, whatever the rect says.
        setFrameOrigin(contentRect.origin)

        self.title = String(localized: "Preview")
        self.level = .normal
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.isRestorable = false
        self.minSize = NSSize(width: 320, height: 220)
        self.collectionBehavior = [.canJoinAllSpaces]
    }

    func show() {
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        (contentView as? AVPlayerView)?.player?.play()
    }

    override func close() {
        (contentView as? AVPlayerView)?.player?.pause()
        onClose?()
        super.close()
    }
}
