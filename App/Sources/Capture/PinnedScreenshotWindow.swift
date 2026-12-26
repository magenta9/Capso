// App/Sources/Capture/PinnedScreenshotWindow.swift
import AppKit
import CaptureKit
import Combine

@MainActor
final class PinnedScreenshotWindow: NSPanel, NSMenuDelegate {
    struct InitialLayout: Equatable {
        let frame: CGRect
        let minWidth: CGFloat
        let maxWidth: CGFloat
        let baseDisplayWidth: CGFloat
    }

    static let maxInitialLongSide: CGFloat = 800
    static let defaultMinWidth: CGFloat = 100
    static let maxDisplayWidth: CGFloat = 1400
    static let opacityPresets: [Double] = [1.0, 0.75, 0.5, 0.25]

    let windowID = UUID()
    private let image: CGImage
    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onAnnotate: ((CGImage, NSScreen?) -> Void)?
    private let onOCR: ((CGImage, NSScreen?) -> Void)?
    private let onTranslate: ((CGImage, NSScreen?) -> Void)?
    let activatesAppWhenShown: Bool
    var onDidClose: (UUID) -> Void
    private var screenshotView: PinnedScreenshotContentView!

    private let maxDisplayWidth: CGFloat
    let baseDisplayWidth: CGFloat
    private var imageHeightPerWidth: CGFloat { CGFloat(image.height) / CGFloat(image.width) }
    private var pendingAnimatedFrame: NSRect?
    private var animationGeneration: UInt64 = 0
    private var screenChanges: AnyCancellable?
    private let screenLayout: () -> WindowScreenPlacement
    private(set) var userOpacity: CGFloat = 1.0
    private(set) var isPinned: Bool
    private(set) var isLocked = false
    var onFrameChanged: ((CGRect) -> Void)?
    var onAnimateFrame: ((CGRect) -> Void)?
    var onScaleChanged: ((Int) -> Void)?
    var onFocusControls: ((_ backwards: Bool) -> Void)?
    var onOpacityChanged: ((CGFloat) -> Void)?
    var onPinToggled: (() -> Void)?
    var onLockToggled: (() -> Void)?
    private var dragStartWindowOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?
    private var isResizing = false
    private weak var pinMenuItem: NSMenuItem?
    private weak var lockMenuItem: NSMenuItem?
    private var opacityMenuItems: [NSMenuItem] = []

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func computeInitialLayout(
        imagePixelSize: CGSize,
        backingScaleFactor: CGFloat,
        anchorRect: CGRect?,
        visibleFrame: CGRect
    ) -> InitialLayout {
        let scaleFactor = max(backingScaleFactor, 1.0)
        let pixelWidth = max(1, imagePixelSize.width)
        let pixelHeight = max(1, imagePixelSize.height)
        let naturalWidth = max(1, pixelWidth / scaleFactor)
        let aspect = pixelHeight / pixelWidth

        let fittingWidth = max(1, min(visibleFrame.width, visibleFrame.height / aspect))
        let minWidth = max(1, min(defaultMinWidth, maxDisplayWidth / max(aspect, 1), fittingWidth))
        let maxWidth = max(minWidth, maxDisplayWidth)
        let maxInitialWidth = min(maxWidth, maxInitialLongSide / max(1, aspect), fittingWidth)
        let initialWidth = min(max(minWidth, min(naturalWidth, maxInitialWidth)), maxWidth)
        let initialHeight = min(initialWidth * aspect, visibleFrame.height)

        let target = anchorRect ?? visibleFrame
        let proposed = CGRect(
            x: target.midX - initialWidth / 2,
            y: target.midY - initialHeight / 2,
            width: initialWidth,
            height: initialHeight
        )

        return InitialLayout(
            frame: WindowScreenPlacement.constrained(proposed, to: visibleFrame),
            minWidth: minWidth,
            maxWidth: maxWidth,
            baseDisplayWidth: initialWidth
        )
    }

    init(
        image: CGImage,
        anchorRect: CGRect?,
        anchorScreen: NSScreen? = nil,
        sourcePixelScale: CGFloat? = nil,
        initiallyPinned: Bool = true,
        activatesApp: Bool = true,
        screenLayout: @escaping () -> WindowScreenPlacement = { .current },
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onAnnotate: ((CGImage, NSScreen?) -> Void)? = nil,
        onOCR: ((CGImage, NSScreen?) -> Void)? = nil,
        onTranslate: ((CGImage, NSScreen?) -> Void)? = nil,
        onDidClose: @escaping (UUID) -> Void
    ) {
        self.image = image
        self.screenLayout = screenLayout
        self.isPinned = initiallyPinned
        self.onCopy = onCopy
        self.onSave = onSave
        self.onAnnotate = onAnnotate
        self.onOCR = onOCR
        self.onTranslate = onTranslate
        activatesAppWhenShown = activatesApp
        self.onDidClose = onDidClose

        let sourceID = anchorScreen?.displayID
        let screen = screenLayout().screen(for: sourceID, near: sourceID == nil ? anchorRect : nil)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let backingScale = sourcePixelScale ?? screen?.backingScaleFactor ?? 1.0
        let anchor = anchorRect.flatMap { rect -> NSRect? in
            guard let screen, sourceID == nil || sourceID == screen.displayID,
                  screen.frame.intersects(rect) else { return nil }
            return rect
        }
        let layout = Self.computeInitialLayout(
            imagePixelSize: CGSize(width: image.width, height: image.height),
            backingScaleFactor: backingScale,
            anchorRect: anchor,
            visibleFrame: visible
        )

        self.maxDisplayWidth = layout.maxWidth
        self.baseDisplayWidth = layout.baseDisplayWidth

        super.init(
            contentRect: layout.frame,
            styleMask: activatesApp ? [.borderless] : [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = initiallyPinned ? .floating : .normal
        applyCapsoTier(.darkHUD)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces]
        contentAspectRatio = NSSize(width: image.width, height: image.height)

        minSize = NSSize(width: layout.minWidth, height: min(layout.minWidth * imageHeightPerWidth, visible.height))
        maxSize = NSSize(width: maxDisplayWidth, height: maxDisplayWidth * imageHeightPerWidth)

        screenshotView = PinnedScreenshotContentView(
            image: image,
            frame: NSRect(origin: .zero, size: layout.frame.size)
        )
        screenshotView.autoresizingMask = [.width, .height]
        contentView = screenshotView
        contentView?.menu = makeContextMenu()
        refreshMenuStates()
        setFrame(layout.frame, display: false)
        screenChanges = WindowScreenPlacement.keepVisible(
            self, screens: screenLayout, imageHeightPerWidth: imageHeightPerWidth
        ) { [weak self] _ in
            guard let self else { return }
            pendingAnimatedFrame = nil
            animationGeneration &+= 1
            onFrameChanged?(frame)
        }
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        level = pinned ? .floating : .normal
        refreshMenuStates()
    }

    func setLocked(_ locked: Bool) {
        isLocked = locked
        refreshMenuStates()
    }

    func setUserOpacity(_ value: CGFloat) {
        let clamped = min(1.0, max(0.1, value))
        userOpacity = clamped
        alphaValue = clamped
        refreshMenuStates()
        onOpacityChanged?(clamped)
    }

    func show() {
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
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
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, flags.isDisjoint(with: [.command, .option, .control]),
           let onFocusControls {
            onFocusControls(event.modifierFlags.contains(.shift))
        } else if event.keyCode == 53 {
            close()
        } else if event.keyCode == 49, flags.isEmpty {
            guard !event.isARepeat else { return }
            close()
        } else if flags == .command, event.keyCode == 13 {
            close()
        } else if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            onCopy()
        } else if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "s" {
            onSave()
        } else if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "p" {
            onPinToggled?()
        } else if flags.contains(.command), event.charactersIgnoringModifiers == "=" || event.charactersIgnoringModifiers == "+" {
            adjustScale(by: 1.1)
        } else if flags.contains(.command), event.charactersIgnoringModifiers == "-" {
            adjustScale(by: 1 / 1.1)
        } else if flags == .command, event.charactersIgnoringModifiers == "0" {
            resetScale()
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        screenChanges = nil
        super.close()
        onDidClose(windowID)
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let pinItem = NSMenuItem(
            title: isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen"),
            action: #selector(togglePinFromMenu),
            keyEquivalent: "p"
        )
        pinItem.keyEquivalentModifierMask = [.command]
        pinItem.target = self
        menu.addItem(pinItem)
        pinMenuItem = pinItem

        let lockItem = NSMenuItem(
            title: isLocked ? String(localized: "Unlock") : String(localized: "Lock"),
            action: #selector(toggleLockFromMenu),
            keyEquivalent: ""
        )
        lockItem.target = self
        lockItem.isHidden = !isPinned
        menu.addItem(lockItem)
        lockMenuItem = lockItem

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: String(localized: "Copy"), action: #selector(copyImage), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.target = self
        menu.addItem(copyItem)

        if onAnnotate != nil {
            let annotateItem = NSMenuItem(title: String(localized: "Annotate"), action: #selector(annotateImage), keyEquivalent: "")
            annotateItem.target = self
            menu.addItem(annotateItem)
        }

        if onOCR != nil {
            let extract = NSMenuItem(title: String(localized: "Extract Text"), action: #selector(extractText), keyEquivalent: "")
            extract.target = self
            menu.addItem(extract)
        }

        if onTranslate != nil {
            let translateItem = NSMenuItem(title: String(localized: "Translate"), action: #selector(translateImage), keyEquivalent: "")
            translateItem.target = self
            menu.addItem(translateItem)
        }

        let saveItem = NSMenuItem(title: String(localized: "Save"), action: #selector(saveImage), keyEquivalent: "s")
        saveItem.keyEquivalentModifierMask = [.command]
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let opacityMenu = NSMenu()
        opacityMenu.delegate = self
        opacityMenuItems = Self.opacityPresets.map { value in
            let title = "\(Int(value * 100))%"
            let item = NSMenuItem(title: title, action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.representedObject = value
            item.target = self
            opacityMenu.addItem(item)
            return item
        }

        let opacityItem = NSMenuItem(title: String(localized: "Opacity"), action: nil, keyEquivalent: "")
        menu.addItem(opacityItem)
        menu.setSubmenu(opacityMenu, for: opacityItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: String(localized: "Close"), action: #selector(closeWindow), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuStates()
    }

    private func refreshMenuStates() {
        pinMenuItem?.title = isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen")
        lockMenuItem?.title = isLocked ? String(localized: "Unlock") : String(localized: "Lock")
        lockMenuItem?.isHidden = !isPinned
        for item in opacityMenuItems {
            guard let preset = item.representedObject as? Double else { continue }
            item.state = abs(Double(userOpacity) - preset) < 0.01 ? .on : .off
        }
    }

    @objc private func togglePinFromMenu() { onPinToggled?() }
    @objc private func toggleLockFromMenu() { onLockToggled?() }
    @objc private func copyImage() { onCopy() }
    @objc private func annotateImage() { onAnnotate?(image, screen) }
    @objc private func extractText() { onOCR?(image, screen) }
    @objc private func translateImage() { onTranslate?(image, screen) }
    @objc private func saveImage() { onSave() }
    @objc private func closeWindow() { close() }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        setUserOpacity(CGFloat(value))
    }

    func resetScale(animate: Bool = true) {
        let current = pendingAnimatedFrame ?? frame
        guard current.width > 0 else { return }
        let display = screenLayout().screen(for: screen?.displayID, near: current)
        let width = display.map {
            min(baseDisplayWidth, $0.visibleFrame.width, $0.visibleFrame.height / imageHeightPerWidth)
        } ?? baseDisplayWidth
        adjustScale(by: width / current.width, animate: animate)
    }

    func adjustScale(by factor: CGFloat, animate: Bool = true) {
        let oldFrame = pendingAnimatedFrame ?? frame
        let newWidth = min(max(minSize.width, oldFrame.width * factor), maxDisplayWidth)
        let newHeight = newWidth * imageHeightPerWidth

        let newOrigin = NSPoint(
            x: oldFrame.midX - newWidth / 2,
            y: oldFrame.midY - newHeight / 2
        )
        let proposed = NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight))
        let display = screenLayout().screen(for: screen?.displayID, near: oldFrame)
        let targetFrame = display.map { WindowScreenPlacement.constrained(proposed, to: $0.visibleFrame) } ?? proposed

        animationGeneration &+= 1
        let generation = animationGeneration

        if animate {
            pendingAnimatedFrame = targetFrame
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(targetFrame, display: true)
                if let onAnimateFrame = self.onAnimateFrame {
                    onAnimateFrame(targetFrame)
                } else {
                    self.onFrameChanged?(targetFrame)
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.animationGeneration == generation else { return }
                    self.pendingAnimatedFrame = nil
                    self.onFrameChanged?(self.frame)
                }
            })
        } else {
            pendingAnimatedFrame = nil
            setFrame(targetFrame, display: true)
            onFrameChanged?(frame)
        }

        onScaleChanged?(Int((newWidth / baseDisplayWidth * 100).rounded()))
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
        pendingAnimatedFrame = nil
        animationGeneration &+= 1
        let localInWindow = event.locationInWindow
        let localInScreenshot = screenshotView.convert(localInWindow, from: nil)

        if screenshotView.isPointInResizeHandle(localInScreenshot) {
            isResizing = true
            resizeStartFrame = frame
            resizeStartMouse = NSEvent.mouseLocation
            return
        }

        dragStartWindowOrigin = frame.origin
        dragStartMouse = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        if isResizing,
           let startFrame = resizeStartFrame,
           let startMouse = resizeStartMouse {
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouse.x
            let dy = startMouse.y - currentMouse.y
            let delta = max(dx, dy)

            let newWidth = min(max(minSize.width, startFrame.width + delta), maxDisplayWidth)
            let newHeight = newWidth * imageHeightPerWidth
            let newFrame = NSRect(
                x: startFrame.minX,
                y: startFrame.maxY - newHeight,
                width: newWidth,
                height: newHeight
            )
            setFrame(newFrame, display: true)
            onFrameChanged?(frame)
            onScaleChanged?(Int((newWidth / baseDisplayWidth * 100).rounded()))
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
