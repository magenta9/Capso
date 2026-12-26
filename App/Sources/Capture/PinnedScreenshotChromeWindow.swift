// App/Sources/Capture/PinnedScreenshotChromeWindow.swift
import AppKit

@MainActor
final class PinnedScreenshotChromeWindow: NSPanel {
    let chromeView: PinnedScreenshotChromeView

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private static func chromeFrame(for image: NSRect) -> NSRect {
        let size = PinnedScreenshotChromeView.chromeSize(for: image.size)
        guard size != image.size else { return image }
        let expanded = NSRect(x: image.midX - size.width / 2, y: image.midY - size.height / 2,
                              width: size.width, height: size.height)
        guard let display = WindowScreenPlacement.current.screen(for: nil, near: image),
              display.visibleFrame.intersects(image) else { return expanded }
        return WindowScreenPlacement.constrained(expanded, to: display.visibleFrame)
    }

    init(frame: CGRect, activatesApp: Bool = true, initiallyPinned: Bool = true) {
        let frame = Self.chromeFrame(for: frame)
        chromeView = PinnedScreenshotChromeView(frame: NSRect(origin: .zero, size: frame.size))
        chromeView.isPinned = initiallyPinned

        super.init(
            contentRect: frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = initiallyPinned ? .floating : .normal
        applyCapsoTier(.darkHUD)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces]

        chromeView.autoresizingMask = [.width, .height]
        contentView = chromeView
        chromeView.pinButton.nextKeyView = chromeView.lockButton
        chromeView.lockButton.nextKeyView = chromeView.closeButton
        chromeView.closeButton.nextKeyView = chromeView.actionBarHost
        chromeView.actionBarHost.nextKeyView = chromeView.pinButton
    }

    func setPinned(_ pinned: Bool) {
        chromeView.isPinned = pinned
        level = pinned ? .floating : .normal
    }

    func focusControls(backwards: Bool) {
        makeKey()
        chromeView.setKeyboardFocused(true)
        if backwards {
            makeFirstResponder(chromeView.isActionBarVisible ? chromeView.actionBarHost : chromeView.closeButton)
        } else {
            makeFirstResponder(chromeView.pinButton)
        }
    }

    override func resignKey() {
        super.resignKey()
        chromeView.setKeyboardFocused(false)
    }

    override func cancelOperation(_ sender: Any?) {
        parent?.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let parent,
           event.keyCode == 53
            || event.modifierFlags.contains(.command)
            || (event.keyCode == 49 && flags.isEmpty && !(firstResponder is NSButton)) {
            parent.keyDown(with: event)
        } else {
            super.keyDown(with: event)
        }
    }

    func sync(to frame: CGRect, animated: Bool = false) {
        let frame = Self.chromeFrame(for: frame)
        // AppKit may already have moved this child with its parent.
        defer { chromeView.needsLayout = true }
        guard frame != self.frame else { return }
        if animated {
            animator().setFrame(frame, display: true)
        } else if frame.size == self.frame.size {
            setFrameOrigin(frame.origin)
        } else {
            setFrame(frame, display: true)
        }
    }
}
