// App/Sources/Capture/PinnedScreenshotWindow.swift
import AppKit
import CaptureKit

@MainActor
final class PinnedScreenshotWindow: NSPanel {
    let windowID = UUID()
    private let baseSize: NSSize
    private let onCopy: () -> Void
    private let onSave: () -> Void
    let activatesAppWhenShown: Bool
    var onDidClose: (UUID) -> Void
    private var screenshotView: PinnedScreenshotContentView!

    private var currentScale: CGFloat = 1.0
    var onFrameChanged: ((CGRect) -> Void)?
    var onScaleChanged: ((Int) -> Void)?
    private var dragStartWindowOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?
    private var resizeStartScale: CGFloat = 1
    private var isResizing = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func initialSize(for pixels: NSSize, in visible: NSRect) -> NSSize {
        let longSide = max(pixels.width, pixels.height)
        let scale = min(
            max(100 / longSide, min(1, 800 / longSide)),
            max(1, visible.width - 32) / pixels.width,
            max(1, visible.height - 32) / pixels.height
        )
        return NSSize(width: pixels.width * scale, height: pixels.height * scale)
    }

    // Keep the unrounded image dimensions for the next zoom step, even for sub-point widths.
    private static func panelSize(_ size: NSSize, scale: CGFloat) -> NSSize {
        NSSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    init(
        image: CGImage,
        anchorRect: CGRect?,
        activatesApp: Bool = true,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onDidClose: @escaping (UUID) -> Void
    ) {
        self.onCopy = onCopy
        self.onSave = onSave
        activatesAppWhenShown = activatesApp
        self.onDidClose = onDidClose

        let screen = anchorRect
            .flatMap { anchor in NSScreen.screens.first(where: { $0.visibleFrame.intersects(anchor) }) }
            ?? NSScreen.main
            ?? NSScreen.screens.first!
        let visible = screen.visibleFrame
        let pixels = NSSize(width: image.width, height: image.height)
        baseSize = Self.initialSize(for: pixels, in: visible)
        let size = Self.panelSize(baseSize, scale: 1)
        let origin = NSPoint(x: floor(visible.midX - size.width / 2), y: floor(visible.midY - size.height / 2))

        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces]
        contentAspectRatio = pixels
        minSize = Self.panelSize(baseSize, scale: minimumScale)

        screenshotView = PinnedScreenshotContentView(
            image: image,
            frame: NSRect(origin: .zero, size: size)
        )
        screenshotView.autoresizingMask = [.width, .height]
        contentView = screenshotView
        contentView?.menu = makeContextMenu()
    }

    func show() {
        if activatesAppWhenShown {
            makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            orderFrontRegardless()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            close()
        } else if event.keyCode == 13 && event.modifierFlags.contains(.command) {
            close()
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "=" {
            adjustScale(by: 1.1)
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "-" {
            adjustScale(by: 1 / 1.1)
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        super.close()
        onDidClose(windowID)
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: "Copy", action: #selector(copyImage), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: "Save", action: #selector(saveImage), keyEquivalent: "")
        saveItem.target = self
        menu.addItem(saveItem)

        let closeItem = NSMenuItem(title: "Close", action: #selector(closeWindow), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        menu.addItem(.separator())

        let opacityMenu = NSMenu()
        [1.0, 0.75, 0.5, 0.25].forEach { value in
            let title = "\(Int(value * 100))%"
            let item = NSMenuItem(title: title, action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.representedObject = value
            item.target = self
            opacityMenu.addItem(item)
        }

        let opacityItem = NSMenuItem(title: "Opacity", action: nil, keyEquivalent: "")
        menu.addItem(opacityItem)
        menu.setSubmenu(opacityMenu, for: opacityItem)
        return menu
    }

    @objc private func copyImage() { onCopy() }
    @objc private func saveImage() { onSave() }
    @objc private func closeWindow() { close() }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        alphaValue = value
    }

    private var minimumScale: CGFloat {
        min(1, 100 / max(baseSize.width, baseSize.height))
    }

    private func adjustScale(by factor: CGFloat, animate: Bool = true) {
        applyScale(currentScale * factor, animate: animate)
    }

    private func applyScale(_ scale: CGFloat, resizingFrom start: NSRect? = nil, animate: Bool = false) {
        currentScale = min(max(minimumScale, scale), 1400 / max(1, baseSize.width))
        let size = Self.panelSize(baseSize, scale: currentScale)
        let origin: NSPoint
        if let start {
            origin = NSPoint(x: start.minX, y: start.maxY - size.height)
        } else {
            // Reuse the same whole-point center when alternating between odd and even sizes.
            origin = NSPoint(x: floor(frame.midX) - floor(size.width / 2), y: floor(frame.midY) - floor(size.height / 2))
        }
        setFrame(NSRect(origin: origin, size: size), display: true, animate: animate)
        onFrameChanged?(frame)
        onScaleChanged?(Int((currentScale * 100).rounded()))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase == [] else { return }
        guard let factor = ScrollZoomBehavior.scaleFactor(
            verticalDelta: event.scrollingDeltaY,
            horizontalDelta: event.scrollingDeltaX,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas
        ) else {
            super.scrollWheel(with: event)
            return
        }

        adjustScale(by: factor, animate: false)
    }

    override func mouseDown(with event: NSEvent) {
        let localInWindow = event.locationInWindow
        let localInScreenshot = screenshotView.convert(localInWindow, from: nil)

        if screenshotView.isPointInResizeHandle(localInScreenshot) {
            isResizing = true
            resizeStartFrame = frame
            resizeStartMouse = convertPoint(toScreen: localInWindow)
            resizeStartScale = currentScale
            return
        }

        dragStartWindowOrigin = frame.origin
        dragStartMouse = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        if isResizing,
           let startFrame = resizeStartFrame,
           let startMouse = resizeStartMouse {
            let currentMouse = convertPoint(toScreen: event.locationInWindow)
            let dx = currentMouse.x - startMouse.x
            let dy = startMouse.y - currentMouse.y
            let delta = abs(dx) > abs(dy) ? dx / baseSize.width : dy / baseSize.height
            applyScale(resizeStartScale + delta, resizingFrom: startFrame)
            return
        }

        if let startOrigin = dragStartWindowOrigin,
           let startMouse = dragStartMouse {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouse.x
            let dy = currentMouse.y - startMouse.y
            setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
            onFrameChanged?(frame)
        }
    }

    override func mouseUp(with event: NSEvent) {
        isResizing = false
        resizeStartFrame = nil
        resizeStartMouse = nil
        dragStartWindowOrigin = nil
        dragStartMouse = nil
        super.mouseUp(with: event)
    }
}
