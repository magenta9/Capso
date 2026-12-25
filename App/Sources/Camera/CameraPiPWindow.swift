// App/Sources/Camera/CameraPiPWindow.swift
import AppKit
import QuartzCore
import SwiftUI
import CameraKit
import SharedKit

@MainActor
final class CameraPiPWindow: NSPanel {
    private let cameraManager: CameraManager
    private let settings: AppSettings
    private var menuBuilder: CameraMenuBuilder?
    /// Invoked when the user switches cameras or picks "None" from the PiP context menu.
    var onCameraSelected: ((String?) -> Void)?
    /// Gate for `CameraPiPWindow`'s own presentation-mode Escape monitor so coordinator-level
    /// Escape routing (e.g. during toolbar/countdown) takes priority without double handling.
    var shouldHandlePresentationEscape: (() -> Bool)?

    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?
    private var pendingResizeShorterDimension: CGFloat?
    private var isResizing = false
    private var containerView: CameraPiPContainerView?
    private var pipView: CameraPiPView?
    private var recordingFrame: CGRect?
    private var lastAppliedShape: CameraShape
    private var lastAppliedRequestedSize: CGSize
    private var isAutomaticallyScaled = false
    private var isPresentationMode = false
    private var isPresentationTransitioning = false
    private var allowsPresentationFrameOutsideVisibleArea = false
    private var storedPiPFrame: CGRect?
    private var mouseDownPoint: NSPoint?
    private var mouseDownClickCount = 0
    /// The press that may start a window drag once the pointer passes `clickThreshold`.
    private var dragStartEvent: NSEvent?
    private var isWindowDragging = false
    private var isSuppressingCornerSnap = false
    private var isPointerInside = false
    private var isPointerInsideQuickPill = false
    private var isOptionModifierHeld = false
    private var isContextMenuOpen = false
    private var quickPillWindow: CameraPiPQuickPillWindow?
    /// Stored as `nonisolated(unsafe)` so deinit can cancel without MainActor hops.
    nonisolated(unsafe) private var quickPillHideGraceWorkItem: DispatchWorkItem?
    var quickPillHideGraceDuration: TimeInterval = 0.25
    /// Stored as `nonisolated(unsafe)` so deinit can tear monitors down without MainActor hops.
    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?
    nonisolated(unsafe) private var presentationEscapeGlobalMonitor: Any?
    nonisolated(unsafe) private var presentationEscapeLocalMonitor: Any?
    private var presentationEscapeMonitorActive = false
    private var isHandlingPresentationEscapeCallback = false
    private let clickThreshold: CGFloat = 5
    static let defaultWindowLevel: NSWindow.Level = .floating
    /// Strictly below `RecordingBorderWindow` (`.statusBar`) and `RecordingControlsWindow` /
    /// `TeleprompterWindow` (`.statusBar + 1`) so controls and teleprompter are never buried.
    static let presentationWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
    private let defaultCollectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .transient]
    private let presentationCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .transient
    ]

    var presentationModeActive: Bool {
        isPresentationMode
    }

    var isPresentationTransitioningForTesting: Bool {
        isPresentationTransitioning
    }

    /// Pre-created non-activating quick pill window (`sharingType = .none`) exposed for
    /// ScreenCaptureKit `excludeWindowIDs` registration before stream start.
    var quickPillWindowForExclusion: NSWindow? {
        quickPillWindow
    }

    var quickPillWindowForTesting: CameraPiPQuickPillWindow? {
        quickPillWindow
    }

    var isQuickPillVisibleForTesting: Bool {
        quickPillWindow?.isRevealed ?? false
    }

    var hasPendingQuickPillHideGraceForTesting: Bool {
        quickPillHideGraceWorkItem != nil
    }

    var isExitFullScreenButtonVisibleForTesting: Bool {
        containerView?.isExitFullScreenButtonVisible ?? false
    }

    var isExpandButtonVisibleForTesting: Bool {
        containerView?.isExpandButtonVisible ?? false
    }

    var isResizeHandleVisibleForTesting: Bool {
        containerView?.isResizeHandleVisible ?? false
    }

    func triggerExitFullScreenButtonForTesting() {
        containerView?.triggerExitFullScreen()
    }

    func triggerExpandButtonForTesting() {
        containerView?.triggerTogglePresentation()
    }

    private var isInteractingWithPiP: Bool {
        isWindowDragging || isResizing || isContextMenuOpen
    }

    /// Returns whether `point` (in window-local coordinates) lies within the visible masked shape.
    /// For circular PiP, transparent corners outside the circular disc are excluded.
    static func isPointInsideVisibleShape(
        _ point: CGPoint,
        in size: CGSize,
        shape: CameraShape,
        isPresentationMode: Bool
    ) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let bounds = CGRect(origin: .zero, size: size)
        guard bounds.contains(point) else { return false }
        guard !isPresentationMode, shape == .circle else { return true }
        let radius = min(size.width, size.height) / 2
        let dx = point.x - size.width / 2
        let dy = point.y - size.height / 2
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    /// Bottom-right resize handle rect placed inside the visible shape boundary.
    /// For `.circle`, sits on the visible lower-right perimeter rather than the transparent corner.
    static func resizeHandleRect(in size: CGSize, shape: CameraShape) -> CGRect {
        let handleSize: CGFloat = 22
        if shape == .circle {
            let radius = min(size.width, size.height) / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radialOffset = max(0, radius - handleSize * 0.72)
            let offset = radialOffset * (CGFloat(2.0).squareRoot() / 2)
            return CGRect(
                x: center.x + offset - handleSize / 2,
                y: center.y - offset - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
        }
        let inset: CGFloat = 6
        return CGRect(
            x: max(0, size.width - handleSize - inset),
            y: inset,
            width: handleSize,
            height: handleSize
        )
    }

    /// Click-through is temporarily suspended while holding Option (`⌥`) or actively interacting
    /// (dragging, resizing, or using the context menu) so the user can never lock themselves out.
    static func effectiveShouldClickThrough(
        clickThroughEnabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool,
        optionHeld: Bool,
        isInteracting: Bool
    ) -> Bool {
        guard !optionHeld, !isInteracting else { return false }
        return CameraPiPPlacement.shouldClickThrough(
            clickThroughEnabled: clickThroughEnabled,
            presentationModeActive: presentationModeActive,
            pointerInside: pointerInside
        )
    }

    static func effectiveFadeAlpha(
        fadeEnabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool,
        optionHeld: Bool,
        isInteracting: Bool
    ) -> CGFloat {
        guard !optionHeld, !isInteracting else { return CameraPiPPlacement.fadeFullAlpha }
        return CameraPiPPlacement.fadeAlpha(
            enabled: fadeEnabled,
            presentationModeActive: presentationModeActive,
            pointerInside: pointerInside
        )
    }

    var restartRestorationState: CameraPiPRestorationState {
        CameraPiPPlacement.restorationState(
            currentFrame: frame,
            storedPiPFrame: storedPiPFrame,
            presentationModeActive: isPresentationMode
        )
    }

    init(
        cameraManager: CameraManager,
        settings: AppSettings,
        recordingFrame: CGRect? = nil,
        restorationState: CameraPiPRestorationState? = nil
    ) {
        self.cameraManager = cameraManager
        self.settings = settings
        self.recordingFrame = recordingFrame

        let initialSize = Self.windowSize(shape: settings.cameraShape, settings: settings)
        self.lastAppliedShape = settings.cameraShape
        self.lastAppliedRequestedSize = initialSize

        let screen = Self.placementScreen(for: restorationState?.restoredFrame ?? recordingFrame)
            ?? NSScreen.main
            ?? NSScreen.screens.first!
        let fittedInitialSize = Self.fittedSize(initialSize, in: screen.visibleFrame)
        let initialFrame: CGRect
        if restorationState == nil, let recordingFrame {
            initialFrame = Self.repositionedFrame(
                size: initialSize,
                shape: settings.cameraShape,
                recordingFrame: recordingFrame,
                visibleFrame: screen.visibleFrame
            )
        } else {
            initialFrame = CameraPiPPlacement.initialFrame(
                restorationState: restorationState,
                defaultSize: fittedInitialSize,
                recordingFrame: recordingFrame,
                visibleFrame: screen.visibleFrame
            )
        }
        let shouldRestorePresentation = restorationState?.presentationModeActive == true && recordingFrame != nil
        let restoredStoredPiPFrame: CGRect? = shouldRestorePresentation
            ? CameraPiPPlacement.frame(
                restoredFrame: restorationState?.restoredFrame,
                defaultSize: fittedInitialSize,
                recordingFrame: recordingFrame,
                visibleFrame: screen.visibleFrame
            )
            : nil
        self.isAutomaticallyScaled = Self.isSmaller(
            (restoredStoredPiPFrame ?? initialFrame).size,
            than: initialSize
        )

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = Self.defaultWindowLevel
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = defaultCollectionBehavior
        self.isMovableByWindowBackground = true
        self.hidesOnDeactivate = false
        if shouldRestorePresentation {
            self.isPresentationMode = true
            self.storedPiPFrame = restoredStoredPiPFrame
            applyPresentationWindowMode()
        }

        installContentView()
        installQuickPillWindow()
        // Start fully solid; fade / click-through only kick in once the pointer enters the PiP.
        isPointerInside = false
        updateHoverInteraction(animated: false)

        // Snap to corners when dragged near screen edges
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowMoved),
            name: NSWindow.didMoveNotification,
            object: self
        )

        // Preferences / menu bar can toggle fade mid-session; re-apply only for these keys.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHoverOptionsChanged),
            name: .cameraPiPHoverOptionsChanged,
            object: settings
        )
    }

    func show() {
        orderFrontRegardless()
        attachAndOrderQuickPillIfNeeded()
        repositionQuickPill()
        updateHoverInteraction(animated: false)
    }

    override func close() {
        cancelQuickPillHideGrace()
        stopClickThroughMouseMonitors()
        stopPresentationEscapeMonitors()
        if let pill = quickPillWindow {
            if pill.parent === self {
                removeChildWindow(pill)
            }
            pill.orderOut(nil)
            pill.close()
        }
        pipView?.detachSession()
        super.close()
    }

    func togglePresentationMode() {
        guard !isPresentationTransitioning else { return }

        if isPresentationMode {
            exitPresentationMode()
            return
        }

        guard let targetFrame = presentationFrame() else { return }

        storedPiPFrame = frame
        isPresentationMode = true
        isPresentationTransitioning = true
        applyPresentationWindowMode()
        // Fullscreen presentation must stay fully opaque and interactive.
        updateHoverInteraction(animated: true)

        // Animate to fill the recording area.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().setFrame(targetFrame, display: false)
        } completionHandler: {
            MainActor.assumeIsolated {
                self.isPresentationTransitioning = false
                if self.isPresentationMode, let latestFrame = self.recordingFrame, self.frame != latestFrame {
                    self.setFrame(latestFrame, display: false, animate: false)
                }
                self.updateContentAppearance()
                self.updateHoverInteraction(animated: false)
            }
        }
    }

    func exitPresentationMode() {
        guard !isPresentationTransitioning else { return }
        guard isPresentationMode else { return }
        stopPresentationEscapeMonitors()
        guard let storedPiPFrame else {
            isPresentationMode = false
            updateContentAppearance()
            restoreDefaultWindowMode()
            updateHoverInteraction(animated: true)
            return
        }

        isPresentationMode = false
        isPresentationTransitioning = true
        // Restore fade / click-through behavior as soon as we leave presentation chrome.
        updateHoverInteraction(animated: true)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().setFrame(storedPiPFrame, display: false)
        } completionHandler: {
            MainActor.assumeIsolated {
                self.updateContentAppearance()
                self.storedPiPFrame = nil
                self.isPresentationTransitioning = false
                self.restoreDefaultWindowMode()
                self.updateHoverInteraction(animated: false)
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let local = event.locationInWindow
        guard Self.isPointInsideVisibleShape(
            local,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        ) else { return }
        showContextMenu(at: local)
    }

    private func showContextMenu(at point: NSPoint) {
        isContextMenuOpen = true
        updateHoverInteraction(animated: false)
        defer {
            isContextMenuOpen = false
            isOptionModifierHeld = NSEvent.modifierFlags.contains(.option)
            updateHoverInteraction(animated: true)
        }
        let menu = makeContextMenu()
        menu.appearance = NSAppearance(named: .darkAqua)
        menu.popUp(positioning: nil, at: point, in: self.contentView)
    }

    private func showMoreMenuFromQuickPill() {
        isContextMenuOpen = true
        updateHoverInteraction(animated: false)
        defer {
            isContextMenuOpen = false
            isOptionModifierHeld = NSEvent.modifierFlags.contains(.option)
            updateHoverInteraction(animated: true)
        }
        let menu = makeContextMenu()
        menu.appearance = NSAppearance(named: .darkAqua)
        if let pill = quickPillWindow, let pillContent = pill.contentView {
            let anchor = NSPoint(x: max(0, pillContent.bounds.maxX - 18), y: 0)
            menu.popUp(positioning: nil, at: anchor, in: pillContent)
        } else {
            menu.popUp(positioning: nil, at: NSPoint(x: frame.width / 2, y: 0), in: self.contentView)
        }
    }

    func makeContextMenu() -> NSMenu {
        let builder = CameraMenuBuilder(settings: settings)
        builder.selectedCameraID = cameraManager.selectedDeviceID
        builder.onShapeSelected = { [weak self] _ in self?.applySettings(forceGeometryRecalculation: true) }
        builder.onSizeSelected = { [weak self] _ in self?.applySettings(forceGeometryRecalculation: true) }
        builder.onMirrorToggled = { [weak self] _ in self?.applySettings() }
        builder.onHoverOptionsChanged = { [weak self] in self?.updateHoverInteraction(animated: true) }
        builder.onCameraSelected = { [weak self] deviceID in
            self?.handleCameraSelection(deviceID)
        }
        builder.onMenuClosed = { [weak self] in self?.menuBuilder = nil }
        self.menuBuilder = builder
        return builder.buildMenu()
    }

    private func handleCameraSelection(_ deviceID: String?) {
        if let onCameraSelected {
            onCameraSelected(deviceID)
            return
        }
        if let deviceID {
            cameraManager.selectedDeviceID = deviceID
            try? cameraManager.start()
        } else {
            cameraManager.stop()
            orderOut(nil)
            close()
        }
    }

    override func mouseDown(with event: NSEvent) {
        isResizing = false
        resizeStartFrame = nil
        resizeStartMouse = nil
        pendingResizeShorterDimension = nil
        dragStartEvent = nil
        isWindowDragging = false
        mouseDownPoint = nil
        mouseDownClickCount = 0

        let local = event.locationInWindow
        guard Self.isPointInsideVisibleShape(
            local,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        ) else {
            return
        }

        mouseDownPoint = NSEvent.mouseLocation
        mouseDownClickCount = event.clickCount
        let handleZone = Self.resizeHandleRect(in: frame.size, shape: settings.cameraShape)
        if !isPresentationMode && handleZone.contains(local) {
            isResizing = true
            resizeStartFrame = self.frame
            resizeStartMouse = NSEvent.mouseLocation
            updateHoverInteraction(animated: false)
            return
        }
        dragStartEvent = event
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isResizing,
              let startFrame = resizeStartFrame,
              let startMouse = resizeStartMouse else {
            beginWindowDragIfNeeded()
            return
        }

        let currentMouse = NSEvent.mouseLocation
        // Drag right to grow width, drag down to grow height (window y is bottom-up)
        let dx = currentMouse.x - startMouse.x
        let dy = startMouse.y - currentMouse.y

        // Use the larger of dx or dy to determine new shorter dimension
        let aspect = settings.cameraShape.aspectRatio
        let oldShorter: CGFloat
        if aspect >= 1 {
            oldShorter = startFrame.height
        } else {
            oldShorter = startFrame.width
        }

        let delta = max(dx, dy)
        let newShorter = max(80, min(400, oldShorter + delta))

        pendingResizeShorterDimension = newShorter
        let newSize: CGSize = aspect >= 1
            ? CGSize(width: newShorter * aspect, height: newShorter)
            : CGSize(width: newShorter, height: newShorter / aspect)

        var newFrame = self.frame
        // Keep top-left fixed while resizing without view teardown or synchronous redraw.
        newFrame.origin.y += newFrame.size.height - newSize.height
        newFrame.size = newSize

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.setFrame(newFrame, display: false, animate: false)
        CATransaction.commit()
    }

    /// Hand window dragging to the window server once the pointer has moved
    /// past `clickThreshold` so clicks still track cleanly.
    private func beginWindowDragIfNeeded() {
        guard !isPresentationMode, !isWindowDragging,
              let dragStartEvent, let mouseDownPoint else { return }
        let current = NSEvent.mouseLocation
        guard hypot(current.x - mouseDownPoint.x, current.y - mouseDownPoint.y) > clickThreshold else { return }
        isWindowDragging = true
        updateHoverInteraction(animated: false)
        performDrag(with: dragStartEvent)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartEvent = nil
        if isWindowDragging {
            isWindowDragging = false
            mouseDownPoint = nil
            mouseDownClickCount = 0
            // Snap once on release; snapping mid-drag fights the window server.
            handleWindowMoved()
            updateHoverInteraction(animated: true)
            return
        }

        if isResizing {
            isResizing = false
            resizeStartFrame = nil
            resizeStartMouse = nil
            mouseDownPoint = nil
            mouseDownClickCount = 0
            if let finalShorter = pendingResizeShorterDimension {
                pendingResizeShorterDimension = nil
                settings.cameraCustomSizePt = Double(finalShorter)
                lastAppliedShape = settings.cameraShape
                lastAppliedRequestedSize = Self.windowSize(shape: settings.cameraShape, settings: settings)
                isAutomaticallyScaled = false
            }
            updateHoverInteraction(animated: true)
            return
        }

        let clickCount = max(event.clickCount, mouseDownClickCount)
        defer {
            mouseDownPoint = nil
            mouseDownClickCount = 0
        }

        guard let mouseDownPoint else {
            super.mouseUp(with: event)
            return
        }

        let mouseUpPoint = NSEvent.mouseLocation
        let dx = mouseUpPoint.x - mouseDownPoint.x
        let dy = mouseUpPoint.y - mouseDownPoint.y
        let movedDistance = sqrt(dx * dx + dy * dy)

        // Require an intentional double-click (not an accidental single tap) to toggle fullscreen presentation.
        if movedDistance <= clickThreshold, clickCount >= 2 {
            togglePresentationMode()
            return
        }

        super.mouseUp(with: event)
    }

    @objc private func handleWindowMoved() {
        guard !isPresentationMode && !isPresentationTransitioning && !isWindowDragging && !isSuppressingCornerSnap else { return }
        defer { repositionQuickPill() }

        // Skip snap if Cmd is held
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.command) { return }

        guard let screen = self.screen else { return }
        let screenFrame = screen.visibleFrame
        let windowFrame = self.frame
        let snapRadius: CGFloat = 60
        let margin: CGFloat = 16

        // Compute distances from each screen corner
        let topLeft = NSPoint(x: screenFrame.minX, y: screenFrame.maxY)
        let topRight = NSPoint(x: screenFrame.maxX, y: screenFrame.maxY)
        let bottomLeft = NSPoint(x: screenFrame.minX, y: screenFrame.minY)
        let bottomRight = NSPoint(x: screenFrame.maxX, y: screenFrame.minY)

        // The window's matching corner for each screen corner
        let windowTopLeft = NSPoint(x: windowFrame.minX, y: windowFrame.maxY)
        let windowTopRight = NSPoint(x: windowFrame.maxX, y: windowFrame.maxY)
        let windowBottomLeft = NSPoint(x: windowFrame.minX, y: windowFrame.minY)
        let windowBottomRight = NSPoint(x: windowFrame.maxX, y: windowFrame.minY)

        let dTL = distance(windowTopLeft, topLeft)
        let dTR = distance(windowTopRight, topRight)
        let dBL = distance(windowBottomLeft, bottomLeft)
        let dBR = distance(windowBottomRight, bottomRight)

        let minDist = min(dTL, dTR, dBL, dBR)
        guard minDist <= snapRadius else { return }

        var newOrigin = windowFrame.origin
        if minDist == dTL {
            newOrigin = NSPoint(x: screenFrame.minX + margin, y: screenFrame.maxY - windowFrame.height - margin)
        } else if minDist == dTR {
            newOrigin = NSPoint(x: screenFrame.maxX - windowFrame.width - margin, y: screenFrame.maxY - windowFrame.height - margin)
        } else if minDist == dBL {
            newOrigin = NSPoint(x: screenFrame.minX + margin, y: screenFrame.minY + margin)
        } else if minDist == dBR {
            newOrigin = NSPoint(x: screenFrame.maxX - windowFrame.width - margin, y: screenFrame.minY + margin)
        }

        if newOrigin != windowFrame.origin {
            self.setFrameOrigin(newOrigin)
        }
    }

    private func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return sqrt(dx * dx + dy * dy)
    }

    deinit {
        quickPillHideGraceWorkItem?.cancel()
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        if let presentationEscapeGlobalMonitor {
            NSEvent.removeMonitor(presentationEscapeGlobalMonitor)
        }
        if let presentationEscapeLocalMonitor {
            NSEvent.removeMonitor(presentationEscapeLocalMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    /// Posted from `AppSettings` when fade / click-through toggles change. Run synchronously when
    /// already on the main thread so turning off Click-Through restores `ignoresMouseEvents = false`
    /// immediately.
    @objc nonisolated private func handleHoverOptionsChanged() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.updateHoverInteraction(animated: true)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.updateHoverInteraction(animated: true)
            }
        }
    }

    override var canBecomeKey: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if allowsPresentationFrameOutsideVisibleArea {
            return frameRect
        }

        return super.constrainFrameRect(frameRect, to: screen)
    }

    private static func isSmaller(_ size: CGSize, than reference: CGSize) -> Bool {
        size.width + 0.5 < reference.width || size.height + 0.5 < reference.height
    }

    /// Proportionally scales `size` down only when it exceeds `visibleFrame` (respecting
    /// `margin` on each edge when `visibleFrame` is large enough), so oversized presets never
    /// escape the visible screen after `CameraPiPPlacement.clampedFrame`.
    static func fittedSize(
        _ size: CGSize,
        in visibleFrame: CGRect,
        margin: CGFloat = CameraPiPPlacement.visibleMargin
    ) -> CGSize {
        guard size.width > 0, size.height > 0,
              visibleFrame.width > 0, visibleFrame.height > 0 else {
            return size
        }
        let maxWidth = visibleFrame.width > margin * 2
            ? visibleFrame.width - margin * 2
            : visibleFrame.width
        let maxHeight = visibleFrame.height > margin * 2
            ? visibleFrame.height - margin * 2
            : visibleFrame.height
        guard size.width > maxWidth || size.height > maxHeight else {
            return size
        }
        let scale = min(maxWidth / size.width, maxHeight / size.height)
        return CGSize(
            width: max(1, floor(size.width * scale)),
            height: max(1, floor(size.height * scale))
        )
    }

    static func adjustedFrameForGeometryChange(
        from baseFrame: CGRect,
        requestedShape: CameraShape,
        requestedSize: CGSize,
        recordingFrame: CGRect?,
        visibleFrame: CGRect?
    ) -> CGRect {
        let fittedRequestedSize = visibleFrame.map { fittedSize(requestedSize, in: $0) } ?? requestedSize
        var newFrame = baseFrame
        // Keep top-left fixed when resizing
        newFrame.origin.y += newFrame.size.height - fittedRequestedSize.height
        newFrame.size = fittedRequestedSize
        guard let visibleFrame else {
            return newFrame
        }
        newFrame = CameraPiPPlacement.clampedFrame(newFrame, in: visibleFrame)
        guard let recordingFrame else {
            return newFrame
        }
        let minimumOverlap = substantiveOverlapThreshold(
            size: newFrame.size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        if !visibleShape(
            newFrame,
            shape: requestedShape,
            intersects: recordingFrame,
            minimumPenetration: minimumOverlap
        ) || !visibleFrame.contains(newFrame) {
            return repositionedFrame(
                size: fittedRequestedSize,
                shape: requestedShape,
                recordingFrame: recordingFrame,
                visibleFrame: visibleFrame
            )
        }
        return newFrame
    }

    /// Re-read settings and update the window's size + content appearance.
    func applySettings(forceGeometryRecalculation: Bool = false) {
        let requestedShape = settings.cameraShape
        let requestedSize = Self.windowSize(shape: requestedShape, settings: settings)
        let geometryChanged = forceGeometryRecalculation
            || requestedShape != lastAppliedShape
            || requestedSize != lastAppliedRequestedSize
        lastAppliedShape = requestedShape
        lastAppliedRequestedSize = requestedSize

        // Presentation mode fills the recording area — don't shrink to the PiP preset size.
        // Non-geometry changes (e.g. toggling Mirror) must preserve the current size and
        // position, including corner-scaled PiP frames.
        if !isPresentationMode && geometryChanged {
            let targetScreen = Self.placementScreen(for: recordingFrame)
                ?? self.screen
                ?? Self.placementScreen(for: self.frame)
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let newFrame = Self.adjustedFrameForGeometryChange(
                from: self.frame,
                requestedShape: requestedShape,
                requestedSize: requestedSize,
                recordingFrame: recordingFrame,
                visibleFrame: targetScreen?.visibleFrame
            )
            isAutomaticallyScaled = Self.isSmaller(newFrame.size, than: requestedSize)
            isSuppressingCornerSnap = true
            defer { isSuppressingCornerSnap = false }
            let shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            self.setFrame(newFrame, display: false, animate: shouldAnimate)
        } else if isPresentationMode && geometryChanged, let saved = storedPiPFrame {
            let targetScreen = Self.placementScreen(for: recordingFrame)
                ?? self.screen
                ?? Self.placementScreen(for: saved)
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let adjusted = Self.adjustedFrameForGeometryChange(
                from: saved,
                requestedShape: requestedShape,
                requestedSize: requestedSize,
                recordingFrame: recordingFrame,
                visibleFrame: targetScreen?.visibleFrame
            )
            storedPiPFrame = adjusted
            isAutomaticallyScaled = Self.isSmaller(adjusted.size, than: requestedSize)
        }
        updateContentAppearance()
        updateHoverInteraction(animated: true)
    }

    /// Returns whether the visible masked camera shape (circle or 12 pt rounded rectangle)
    /// inside `frame` overlaps `recordingRect` by at least `minimumPenetration` points (or
    /// any positive visible area when `minimumPenetration <= 0`).
    static func visibleShape(
        _ frame: CGRect,
        shape: CameraShape,
        intersects recordingRect: CGRect,
        minimumPenetration: CGFloat = 0
    ) -> Bool {
        let overlap = frame.intersection(recordingRect)
        guard !overlap.isNull else { return false }
        let minExtent = max(0, minimumPenetration)
        if minExtent > 0 {
            guard overlap.width >= minExtent, overlap.height >= minExtent else { return false }
        } else {
            guard overlap.width > 0, overlap.height > 0 else { return false }
        }
        let radius: CGFloat = (shape == .circle)
            ? min(frame.width, frame.height) / 2
            : min(12, frame.width / 2, frame.height / 2)
        guard radius > 0 else { return true }
        let inner = frame.insetBy(dx: radius, dy: radius)
        let dx = max(0, max(inner.minX - overlap.maxX, overlap.minX - inner.maxX))
        let dy = max(0, max(inner.minY - overlap.maxY, overlap.minY - inner.maxY))
        if minExtent > 0 {
            if dx == 0, dy == 0 {
                return true
            }
            guard radius > minExtent else { return false }
            let effectiveRadius = radius - minExtent
            return dx * dx + dy * dy <= effectiveRadius * effectiveRadius
        }
        return dx * dx + dy * dy < radius * radius
    }

    /// Minimum inward penetration (in points) required for a PiP window to count as
    /// substantively visible inside `recordingFrame` (bounded to its visible portion when
    /// `visibleFrame` is provided, e.g. selections partially overlapping the Dock or menu bar).
    static func substantiveOverlapThreshold(
        size: CGSize,
        recordingFrame: CGRect,
        visibleFrame: CGRect? = nil
    ) -> CGFloat {
        let targetRect: CGRect
        if let visibleFrame {
            let visibleIntersection = recordingFrame.intersection(visibleFrame)
            targetRect = visibleIntersection.isNull ? .zero : visibleIntersection
        } else {
            targetRect = recordingFrame
        }
        guard targetRect.width > 0, targetRect.height > 0 else { return 0 }
        return min(
            16,
            min(targetRect.width, targetRect.height) * 0.4,
            min(size.width, size.height) * 0.4
        )
    }

    /// Computes a clamped PiP frame inside `visibleFrame` whose visible masked shape is guaranteed
    /// to overlap `recordingFrame` with substantive visible area, preserving default bottom-center
    /// placement whenever it already intersects `recordingFrame`.
    static func repositionedFrame(
        size: CGSize,
        shape: CameraShape,
        recordingFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let size = fittedSize(size, in: visibleFrame)
        let minimumOverlap = substantiveOverlapThreshold(
            size: size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        let defaultCandidate = CameraPiPPlacement.frame(
            restoredFrame: nil,
            defaultSize: size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        if visibleShape(defaultCandidate, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return defaultCandidate
        }
        let centeredOrigin = CGPoint(
            x: recordingFrame.midX - size.width / 2,
            y: recordingFrame.midY - size.height / 2
        )
        let centeredClamped = CameraPiPPlacement.clampedFrame(
            CGRect(origin: centeredOrigin, size: size),
            in: visibleFrame
        )
        if visibleShape(centeredClamped, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return centeredClamped
        }
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - size.width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - size.height)
        let edgeClamped = CGRect(
            x: min(max(centeredOrigin.x, minX), maxX),
            y: min(max(centeredOrigin.y, minY), maxY),
            width: size.width,
            height: size.height
        )
        if visibleShape(edgeClamped, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return edgeClamped
        }
        // Geometrically impossible at fixed `size` inside `visibleFrame` (e.g., 400x400 circle
        // vs a 40x40 recording area flush against a screen corner): scale down proportionally
        // to the largest size whose edge-clamped visible shape maintains `minimumOverlap`
        // points of visible camera penetration inside `recordingFrame`.
        let clampedToVisible: (CGSize) -> CGRect = { candidateSize in
            let originX = recordingFrame.midX - candidateSize.width / 2
            let originY = recordingFrame.midY - candidateSize.height / 2
            let xMax = max(visibleFrame.minX, visibleFrame.maxX - candidateSize.width)
            let yMax = max(visibleFrame.minY, visibleFrame.maxY - candidateSize.height)
            return CGRect(
                x: min(max(originX, visibleFrame.minX), xMax),
                y: min(max(originY, visibleFrame.minY), yMax),
                width: candidateSize.width,
                height: candidateSize.height
            )
        }
        let minDimension = max(1, min(size.width, size.height))
        let minScale = min(1, ceil(minimumOverlap) / minDimension)
        let minScaledSize = CGSize(
            width: min(size.width, max(1, ceil(size.width * minScale))),
            height: min(size.height, max(1, ceil(size.height * minScale)))
        )
        let minCandidate = clampedToVisible(minScaledSize)
        let targetPenetration: CGFloat
        var lo: CGFloat
        var best: CGRect
        if visibleShape(minCandidate, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            targetPenetration = minimumOverlap
            lo = minScale
            best = minCandidate
        } else {
            targetPenetration = 0
            lo = 0
            best = edgeClamped
        }
        var hi: CGFloat = 1
        for _ in 0..<18 {
            let mid = (lo + hi) * 0.5
            let scaled = CGSize(
                width: max(1, floor(size.width * mid)),
                height: max(1, floor(size.height * mid))
            )
            let candidate = clampedToVisible(scaled)
            if visibleShape(candidate, shape: shape, intersects: recordingFrame, minimumPenetration: targetPenetration) {
                best = candidate
                lo = mid
            } else {
                hi = mid
            }
        }
        return best
    }

    /// Returns whether the PiP's non-presentation frame falls outside `recordingRect` or `visibleFrame`
    /// and must be repositioned so native ScreenCaptureKit capture includes the camera cleanly.
    func needsReposition(for recordingRect: CGRect, visibleFrame: CGRect?) -> Bool {
        let effectiveFrame = restartRestorationState.restoredFrame
        let minimumOverlap = Self.substantiveOverlapThreshold(
            size: effectiveFrame.size,
            recordingFrame: recordingRect,
            visibleFrame: visibleFrame
        )
        if !Self.visibleShape(
            effectiveFrame,
            shape: settings.cameraShape,
            intersects: recordingRect,
            minimumPenetration: minimumOverlap
        ) {
            return true
        }
        if let visibleFrame, !visibleFrame.contains(effectiveFrame) {
            return true
        }
        if isAutomaticallyScaled, let visibleFrame {
            let restored = Self.repositionedFrame(
                size: lastAppliedRequestedSize,
                shape: settings.cameraShape,
                recordingFrame: recordingRect,
                visibleFrame: visibleFrame
            )
            if restored.width > effectiveFrame.width + 0.5
                || restored.height > effectiveFrame.height + 0.5 {
                return true
            }
        }
        return false
    }

    /// Updates the associated recording area when the user reselects or resizes the recording region
    /// while keeping the Camera PiP live across `Change Area`.
    func updateRecordingFrame(_ newFrame: CGRect?, reposition: Bool = true) {
        let targetScreen = Self.placementScreen(for: newFrame)
            ?? self.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let needsRepositionIntoFrame = reposition && newFrame.map {
            needsReposition(for: $0, visibleFrame: targetScreen?.visibleFrame)
        } == true
        guard recordingFrame != newFrame || needsRepositionIntoFrame else { return }
        recordingFrame = newFrame

        guard let newFrame else {
            if isPresentationMode {
                if isAutomaticallyScaled,
                   let saved = storedPiPFrame,
                   let visibleFrame = targetScreen?.visibleFrame {
                    let restored = Self.adjustedFrameForGeometryChange(
                        from: saved,
                        requestedShape: settings.cameraShape,
                        requestedSize: lastAppliedRequestedSize,
                        recordingFrame: nil,
                        visibleFrame: visibleFrame
                    )
                    storedPiPFrame = restored
                    isAutomaticallyScaled = Self.isSmaller(restored.size, than: lastAppliedRequestedSize)
                }
                exitPresentationMode()
            } else {
                if isAutomaticallyScaled, let visibleFrame = targetScreen?.visibleFrame {
                    let restoredFrame = Self.adjustedFrameForGeometryChange(
                        from: self.frame,
                        requestedShape: settings.cameraShape,
                        requestedSize: lastAppliedRequestedSize,
                        recordingFrame: nil,
                        visibleFrame: visibleFrame
                    )
                    isAutomaticallyScaled = Self.isSmaller(restoredFrame.size, than: lastAppliedRequestedSize)
                    if restoredFrame != self.frame {
                        isSuppressingCornerSnap = true
                        defer { isSuppressingCornerSnap = false }
                        setFrame(restoredFrame, display: false, animate: false)
                    }
                }
                updateContentAppearance()
            }
            return
        }

        if isPresentationMode {
            if reposition, let visibleFrame = targetScreen?.visibleFrame {
                let baseSize = isAutomaticallyScaled
                    ? lastAppliedRequestedSize
                    : (storedPiPFrame?.size ?? lastAppliedRequestedSize)
                let nextStored = Self.repositionedFrame(
                    size: baseSize,
                    shape: settings.cameraShape,
                    recordingFrame: newFrame,
                    visibleFrame: visibleFrame
                )
                storedPiPFrame = nextStored
                isAutomaticallyScaled = Self.isSmaller(nextStored.size, than: lastAppliedRequestedSize)
            }
            if !isPresentationTransitioning {
                setFrame(newFrame, display: false, animate: false)
            }
            updateContentAppearance()
            return
        }

        if reposition, let visibleFrame = targetScreen?.visibleFrame {
            let baseSize = isAutomaticallyScaled ? lastAppliedRequestedSize : frame.size
            let targetFrame = Self.repositionedFrame(
                size: baseSize,
                shape: settings.cameraShape,
                recordingFrame: newFrame,
                visibleFrame: visibleFrame
            )
            isAutomaticallyScaled = Self.isSmaller(targetFrame.size, than: lastAppliedRequestedSize)
            if targetFrame != frame {
                isSuppressingCornerSnap = true
                defer { isSuppressingCornerSnap = false }
                setFrame(targetFrame, display: false, animate: false)
            }
            syncPointerAndModifiers(optionHeld: NSEvent.modifierFlags.contains(.option))
        }
        updateContentAppearance()
    }

    /// Compute the window content size for the given shape, honoring custom size override.
    static func windowSize(shape: CameraShape, settings: AppSettings) -> CGSize {
        let shorter: CGFloat
        if settings.cameraCustomSizePt > 0 {
            shorter = CGFloat(settings.cameraCustomSizePt)
        } else {
            shorter = settings.cameraSize.shorterDimension
        }
        if shape.aspectRatio >= 1 {
            return CGSize(width: shorter * shape.aspectRatio, height: shorter)
        } else {
            return CGSize(width: shorter, height: shorter / shape.aspectRatio)
        }
    }

    private static func placementScreen(for restoredFrame: CGRect?) -> NSScreen? {
        guard let restoredFrame else { return nil }
        return NSScreen.screens
            .compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
                let intersection = restoredFrame.intersection(screen.visibleFrame)
                guard !intersection.isNull, !intersection.isEmpty else { return nil }
                return (screen, intersection.width * intersection.height)
            }
            .max { $0.area < $1.area }?
            .screen
    }

    private func presentationFrame() -> CGRect? {
        recordingFrame
    }

    private func applyPresentationWindowMode() {
        level = Self.presentationWindowLevel
        collectionBehavior = presentationCollectionBehavior
        allowsPresentationFrameOutsideVisibleArea = true
        startPresentationEscapeMonitorsIfNeeded()
        updateOverlayControls()
    }

    private func restoreDefaultWindowMode() {
        level = Self.defaultWindowLevel
        collectionBehavior = defaultCollectionBehavior
        allowsPresentationFrameOutsideVisibleArea = false
        stopPresentationEscapeMonitors()
        updateOverlayControls()
    }

    private func installContentView() {
        let view = CameraPiPView(
            cameraManager: cameraManager,
            shape: isPresentationMode ? .square : settings.cameraShape,
            mirror: settings.cameraMirror,
            usePresentationChrome: isPresentationMode,
            frame: NSRect(origin: .zero, size: frame.size)
        )
        let container = CameraPiPContainerView(
            pipView: view,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil,
            frame: NSRect(origin: .zero, size: frame.size)
        )
        container.onPointerInsideChange = { [weak self] inside in
            self?.handlePointerInsideChange(inside)
        }
        container.onTogglePresentation = { [weak self] in
            self?.togglePresentationMode()
        }
        container.onExitPresentation = { [weak self] in
            self?.exitPresentationMode()
        }
        self.pipView = view
        self.containerView = container
        self.contentView = container
        updateOverlayControls()
    }

    private func updateContentAppearance() {
        guard let pipView, let containerView else {
            installContentView()
            return
        }
        pipView.configure(
            shape: isPresentationMode ? .square : settings.cameraShape,
            mirror: settings.cameraMirror,
            usePresentationChrome: isPresentationMode
        )
        containerView.configure(
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil
        )
        syncQuickPillState()
        repositionQuickPill()
        updateOverlayControls()
    }

    private func updateOverlayControls() {
        let showsPiPHoverControls = isPointerInside && !ignoresMouseEvents && !isPresentationMode
        containerView?.updateOverlayControls(
            isPresentationMode: isPresentationMode,
            canEnterPresentationMode: recordingFrame != nil,
            showsPiPHoverControls: showsPiPHoverControls,
            isPointerInside: isPointerInside
        )
    }

    private func handlePointerInsideChange(_ inside: Bool) {
        if inside {
            isOptionModifierHeld = NSEvent.modifierFlags.contains(.option)
        }
        guard isPointerInside != inside else { return }
        isPointerInside = inside
        updateHoverInteraction(animated: true)
    }

    func setPointerInsideForTesting(_ inside: Bool) {
        isPointerInside = inside
        updateHoverInteraction(animated: false)
    }

    func setPointerInsideQuickPillForTesting(_ inside: Bool) {
        isPointerInsideQuickPill = inside
        updateHoverInteraction(animated: false)
    }

    func expireQuickPillHideGraceForTesting() {
        guard let workItem = quickPillHideGraceWorkItem else { return }
        quickPillHideGraceWorkItem = nil
        workItem.cancel()
        completeQuickPillHideGrace(animated: false)
    }

    func setWindowDraggingForTesting(_ dragging: Bool) {
        isWindowDragging = dragging
        updateHoverInteraction(animated: false)
    }

    func setResizingForTesting(_ resizing: Bool) {
        isResizing = resizing
        updateHoverInteraction(animated: false)
    }

    func setContextMenuOpenForTesting(_ open: Bool) {
        isContextMenuOpen = open
        updateHoverInteraction(animated: false)
    }

    func updateOptionModifierHeld(_ held: Bool) {
        guard isOptionModifierHeld != held else { return }
        isOptionModifierHeld = held
        updateHoverInteraction(animated: true)
    }

    /// Applies fade opacity and optional click-through from current pointer / settings / modifier state.
    private func updateHoverInteraction(animated: Bool) {
        let fadeEnabled = settings.cameraPiPFadeOnHover
        let clickThroughEnabled = settings.cameraPiPClickThrough

        let target = Self.effectiveFadeAlpha(
            fadeEnabled: fadeEnabled,
            presentationModeActive: isPresentationMode,
            pointerInside: isPointerInside,
            optionHeld: isOptionModifierHeld,
            isInteracting: isInteractingWithPiP
        )

        if abs(alphaValue - target) > 0.001 {
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.animator().alphaValue = target
                }
            } else {
                alphaValue = target
            }
        }

        let shouldClickThrough = Self.effectiveShouldClickThrough(
            clickThroughEnabled: clickThroughEnabled,
            presentationModeActive: isPresentationMode,
            pointerInside: isPointerInside,
            optionHeld: isOptionModifierHeld,
            isInteracting: isInteractingWithPiP
        )
        updateQuickPillVisibility(animated: animated)
        let quickPillActive = (quickPillWindow?.isRevealed == true) || (quickPillHideGraceWorkItem != nil)
        let needsMonitor = (clickThroughEnabled && !isPresentationMode && (shouldClickThrough || isPointerInside || isOptionModifierHeld))
            || (!isPresentationMode && quickPillActive)
        applyClickThrough(shouldClickThrough, keepMonitorActive: needsMonitor)
        updateOverlayControls()
    }

    private func applyClickThrough(_ enabled: Bool, keepMonitorActive: Bool) {
        if ignoresMouseEvents != enabled {
            ignoresMouseEvents = enabled
        }
        // Tracking areas stop receiving enter/exit while the window ignores mouse events,
        // and we also monitor Option (`⌥`) presses so users can temporarily override Click-Through
        // to drag, resize, or open the context menu.
        if enabled || keepMonitorActive {
            startClickThroughMouseMonitorsIfNeeded()
        } else {
            stopClickThroughMouseMonitors()
        }
    }

    private func startClickThroughMouseMonitorsIfNeeded() {
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }

        let handler: (NSEvent) -> Void = { [weak self] event in
            let optionHeld = event.modifierFlags.contains(.option)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncPointerAndModifiers(optionHeld: optionHeld)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.syncPointerAndModifiers(optionHeld: optionHeld)
                }
            }
        }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .flagsChanged]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: mask,
            handler: handler
        )
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: mask
        ) { event in
            handler(event)
            return event
        }
    }

    private func stopClickThroughMouseMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func syncPointerAndModifiers(optionHeld: Bool) {
        let mouseLocation = NSEvent.mouseLocation
        let localPoint = CGPoint(x: mouseLocation.x - frame.minX, y: mouseLocation.y - frame.minY)
        let insidePiP = Self.isPointInsideVisibleShape(
            localPoint,
            in: frame.size,
            shape: settings.cameraShape,
            isPresentationMode: isPresentationMode
        )
        let insidePill: Bool
        if let pill = quickPillWindow, pill.isRevealed {
            insidePill = pill.frame.contains(mouseLocation)
        } else {
            insidePill = false
        }
        let changed = (isPointerInside != insidePiP)
            || (isPointerInsideQuickPill != insidePill)
            || (isOptionModifierHeld != optionHeld)
        isPointerInside = insidePiP
        isPointerInsideQuickPill = insidePill
        isOptionModifierHeld = optionHeld
        if changed {
            updateHoverInteraction(animated: true)
        }
    }

    // MARK: - Minimal Floating Quick Pill

    /// Suppresses the hover quick pill when a Camera PiP is opened mid-recording after
    /// `SCContentFilter` was already constructed without its quick-pill window ID.
    var suppressQuickPillForUnexcludedRecording: Bool = false {
        didSet { updateQuickPillVisibility(animated: false) }
    }

    private var isQuickPillSuppressed: Bool {
        isPresentationMode || isPresentationTransitioning || isInteractingWithPiP || suppressQuickPillForUnexcludedRecording
    }

    private func installQuickPillWindow() {
        let pillState = CameraPiPQuickPillState(
            selectedShape: settings.cameraShape,
            isMirrored: settings.cameraMirror,
            canEnterPresentationMode: recordingFrame != nil,
            isPresentationMode: isPresentationMode
        )
        let pill = CameraPiPQuickPillWindow(state: pillState)
        pill.onSelectShape = { [weak self] shape in
            self?.selectShapeFromQuickPill(shape)
        }
        pill.onToggleMirror = { [weak self] in
            self?.toggleMirrorFromQuickPill()
        }
        pill.onTogglePresentation = { [weak self] in
            self?.togglePresentationMode()
        }
        pill.onOpenMoreMenu = { [weak self] in
            self?.showMoreMenuFromQuickPill()
        }
        pill.onHoverChanged = { [weak self] inside in
            self?.handleQuickPillHoverChanged(inside)
        }
        self.quickPillWindow = pill
        repositionQuickPill()
    }

    private func attachAndOrderQuickPillIfNeeded() {
        guard let pill = quickPillWindow else { return }
        if pill.parent !== self {
            addChildWindow(pill, ordered: .above)
        } else if !pill.isVisible, windowNumber > 0 {
            pill.order(.above, relativeTo: windowNumber)
        }
    }

    private func syncQuickPillState() {
        guard let pill = quickPillWindow else { return }
        pill.state.selectedShape = settings.cameraShape
        pill.state.isMirrored = settings.cameraMirror
        pill.state.canEnterPresentationMode = recordingFrame != nil
        pill.state.isPresentationMode = isPresentationMode
    }

    private func repositionQuickPill() {
        guard let pill = quickPillWindow else { return }
        let targetScreen = self.screen
            ?? Self.placementScreen(for: self.frame)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visibleFrame = targetScreen?.visibleFrame else { return }
        pill.updatePosition(pipFrame: self.frame, visibleFrame: visibleFrame)
    }

    private func updateQuickPillVisibility(animated: Bool) {
        guard let pill = quickPillWindow else { return }
        syncQuickPillState()

        if isQuickPillSuppressed {
            cancelQuickPillHideGrace()
            isPointerInsideQuickPill = false
            pill.setRevealed(false, animated: false)
            return
        }

        if isPointerInside || isPointerInsideQuickPill {
            cancelQuickPillHideGrace()
            repositionQuickPill()
            if isVisible {
                attachAndOrderQuickPillIfNeeded()
            }
            pill.setRevealed(true, animated: animated)
            return
        }

        guard pill.isRevealed else {
            cancelQuickPillHideGrace()
            return
        }

        if quickPillHideGraceDuration <= 0 {
            cancelQuickPillHideGrace()
            pill.setRevealed(false, animated: animated)
            return
        }

        scheduleQuickPillHideGraceIfNeeded()
    }

    private func handleQuickPillHoverChanged(_ inside: Bool) {
        guard isPointerInsideQuickPill != inside else { return }
        isPointerInsideQuickPill = inside
        updateHoverInteraction(animated: true)
    }

    private func scheduleQuickPillHideGraceIfNeeded() {
        guard quickPillHideGraceWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.quickPillHideGraceWorkItem = nil
                self.completeQuickPillHideGrace(animated: true)
            }
        }
        quickPillHideGraceWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + quickPillHideGraceDuration,
            execute: workItem
        )
    }

    private func cancelQuickPillHideGrace() {
        quickPillHideGraceWorkItem?.cancel()
        quickPillHideGraceWorkItem = nil
    }

    private func completeQuickPillHideGrace(animated: Bool) {
        guard !isPointerInside, !isPointerInsideQuickPill else { return }
        quickPillWindow?.setRevealed(false, animated: animated)
        let shouldClickThrough = Self.effectiveShouldClickThrough(
            clickThroughEnabled: settings.cameraPiPClickThrough,
            presentationModeActive: isPresentationMode,
            pointerInside: isPointerInside,
            optionHeld: isOptionModifierHeld,
            isInteracting: isInteractingWithPiP
        )
        let needsMonitor = settings.cameraPiPClickThrough
            && !isPresentationMode
            && (shouldClickThrough || isPointerInside || isOptionModifierHeld)
        applyClickThrough(shouldClickThrough, keepMonitorActive: needsMonitor)
    }

    private func selectShapeFromQuickPill(_ shape: CameraShape) {
        guard settings.cameraShape != shape else { return }
        settings.cameraShape = shape
        applySettings()
    }

    private func toggleMirrorFromQuickPill() {
        settings.cameraMirror.toggle()
        applySettings()
    }

    // MARK: - Fullscreen Presentation Escape Handling

    @discardableResult
    func handlePresentationEscapeEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat else { return false }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return false }
        guard exitPresentationFromEscapeIfAllowed() else { return false }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        return true
    }

    @discardableResult
    private func exitPresentationFromEscapeIfAllowed() -> Bool {
        guard isPresentationMode, !isPresentationTransitioning else { return false }
        guard NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else {
            return false
        }
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            return false
        }
        guard shouldHandlePresentationEscape?() ?? true else { return false }
        exitPresentationMode()
        return true
    }

    private func startPresentationEscapeMonitorsIfNeeded() {
        presentationEscapeMonitorActive = true
        if presentationEscapeGlobalMonitor == nil {
            presentationEscapeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, !event.isARepeat else { return }
                let modifiers = event.modifierFlags
                    .intersection(.deviceIndependentFlagsMask)
                    .intersection([.command, .option, .control, .shift])
                guard modifiers.isEmpty else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        _ = self?.handlePresentationEscapeEvent(event)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        _ = self?.exitPresentationFromEscapeIfAllowed()
                    }
                }
            }
        }
        if presentationEscapeLocalMonitor == nil {
            presentationEscapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.presentationEscapeMonitorActive else { return event }
                self.isHandlingPresentationEscapeCallback = true
                defer { self.isHandlingPresentationEscapeCallback = false }
                return self.handlePresentationEscapeEvent(event) ? nil : event
            }
        }
    }

    private func stopPresentationEscapeMonitors() {
        presentationEscapeMonitorActive = false
        if let presentationEscapeGlobalMonitor {
            NSEvent.removeMonitor(presentationEscapeGlobalMonitor)
            self.presentationEscapeGlobalMonitor = nil
        }
        guard presentationEscapeLocalMonitor != nil else { return }
        if isHandlingPresentationEscapeCallback {
            // Don't remove the local monitor from inside its own callback.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.removePresentationEscapeLocalMonitorIfInactive()
                }
            }
        } else {
            removePresentationEscapeLocalMonitorIfInactive()
        }
    }

    private func removePresentationEscapeLocalMonitorIfInactive() {
        guard !presentationEscapeMonitorActive else { return }
        if let presentationEscapeLocalMonitor {
            NSEvent.removeMonitor(presentationEscapeLocalMonitor)
            self.presentationEscapeLocalMonitor = nil
        }
    }
}

// MARK: - Non-Activating Overlay Controls Container

@MainActor
private final class NonActivatingPiPButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class NonHitTestingPiPBadgeView: NSView {
    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        layer?.borderWidth = 0.75

        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
        iconView.image = NSImage(systemSymbolName: "arrow.down.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = .white
        iconView.imageScaling = .scaleNone
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        iconView.sizeToFit()
        iconView.frame = NSRect(
            x: round((bounds.width - iconView.bounds.width) / 2),
            y: round((bounds.height - iconView.bounds.height) / 2),
            width: iconView.bounds.width,
            height: iconView.bounds.height
        )
    }
}

@MainActor
private final class CameraPiPContainerView: NSView {
    var onPointerInsideChange: ((Bool) -> Void)?
    var onTogglePresentation: (() -> Void)?
    var onExitPresentation: (() -> Void)?

    private let pipView: CameraPiPView
    private var currentShape: CameraShape
    private var isPresentationMode: Bool
    private var canEnterPresentationMode: Bool

    private let expandButton = NonActivatingPiPButton()
    private let resizeHandleBadge = NonHitTestingPiPBadgeView()
    private let exitFullScreenButton = NonActivatingPiPButton()

    var isExitFullScreenButtonVisible: Bool { !exitFullScreenButton.isHidden }
    var isExpandButtonVisible: Bool { !expandButton.isHidden }
    var isResizeHandleVisible: Bool { !resizeHandleBadge.isHidden }

    init(
        pipView: CameraPiPView,
        shape: CameraShape,
        isPresentationMode: Bool,
        canEnterPresentationMode: Bool,
        frame: NSRect
    ) {
        self.pipView = pipView
        self.currentShape = shape
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode
        super.init(frame: frame)

        wantsLayer = true
        autoresizingMask = [.width, .height]

        pipView.frame = bounds
        pipView.autoresizingMask = [.width, .height]
        addSubview(pipView)

        setupControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard CameraPiPWindow.isPointInsideVisibleShape(
            local,
            in: bounds.size,
            shape: currentShape,
            isPresentationMode: isPresentationMode
        ) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        notifyPointerLocation(event)
        super.mouseEntered(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        notifyPointerLocation(event)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onPointerInsideChange?(false)
        super.mouseExited(with: event)
    }

    private func notifyPointerLocation(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inside = CameraPiPWindow.isPointInsideVisibleShape(
            local,
            in: bounds.size,
            shape: currentShape,
            isPresentationMode: isPresentationMode
        )
        onPointerInsideChange?(inside)
    }

    func configure(shape: CameraShape, isPresentationMode: Bool, canEnterPresentationMode: Bool) {
        self.currentShape = shape
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode
        needsLayout = true
    }

    func updateOverlayControls(
        isPresentationMode: Bool,
        canEnterPresentationMode: Bool,
        showsPiPHoverControls: Bool,
        isPointerInside: Bool
    ) {
        self.isPresentationMode = isPresentationMode
        self.canEnterPresentationMode = canEnterPresentationMode

        exitFullScreenButton.isHidden = !isPresentationMode
        exitFullScreenButton.alphaValue = isPointerInside ? 1.0 : 0.88

        expandButton.isHidden = isPresentationMode || !canEnterPresentationMode || !showsPiPHoverControls
        resizeHandleBadge.isHidden = isPresentationMode || !showsPiPHoverControls
        needsLayout = true
    }

    func triggerTogglePresentation() {
        onTogglePresentation?()
    }

    func triggerExitFullScreen() {
        onExitPresentation?()
    }

    private func setupControls() {
        let expandConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        expandButton.isBordered = false
        expandButton.wantsLayer = true
        expandButton.imagePosition = .imageOnly
        expandButton.image = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: String(localized: "Enter Full Screen")
        )?.withSymbolConfiguration(expandConfig)
        expandButton.contentTintColor = .white
        expandButton.toolTip = String(localized: "Enter Full Screen")
        expandButton.setAccessibilityLabel(String(localized: "Enter Full Screen"))
        expandButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        expandButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        expandButton.layer?.borderWidth = 0.75
        expandButton.layer?.cornerRadius = 13
        expandButton.target = self
        expandButton.action = #selector(handleExpandClicked)
        expandButton.isHidden = true
        addSubview(expandButton)

        resizeHandleBadge.isHidden = true
        addSubview(resizeHandleBadge)

        let exitConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let exitTitle = String(localized: "Exit Full Screen")
        exitFullScreenButton.isBordered = false
        exitFullScreenButton.wantsLayer = true
        exitFullScreenButton.imagePosition = .imageLeading
        exitFullScreenButton.imageHugsTitle = true
        exitFullScreenButton.image = NSImage(
            systemSymbolName: "arrow.down.right.and.arrow.up.left",
            accessibilityDescription: exitTitle
        )?.withSymbolConfiguration(exitConfig)
        exitFullScreenButton.contentTintColor = .white
        exitFullScreenButton.attributedTitle = NSAttributedString(
            string: " " + exitTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        )
        exitFullScreenButton.toolTip = exitTitle
        exitFullScreenButton.setAccessibilityLabel(exitTitle)
        exitFullScreenButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        exitFullScreenButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        exitFullScreenButton.layer?.borderWidth = 0.75
        exitFullScreenButton.target = self
        exitFullScreenButton.action = #selector(handleExitClicked)
        exitFullScreenButton.isHidden = true
        addSubview(exitFullScreenButton)
    }

    override func layout() {
        super.layout()
        pipView.frame = bounds

        let expandSize: CGFloat = 26
        if currentShape == .circle {
            expandButton.frame = NSRect(
                x: round(bounds.midX - expandSize / 2),
                y: max(4, bounds.height - expandSize - 10),
                width: expandSize,
                height: expandSize
            )
        } else {
            expandButton.frame = NSRect(
                x: max(4, bounds.width - expandSize - 8),
                y: max(4, bounds.height - expandSize - 8),
                width: expandSize,
                height: expandSize
            )
        }

        resizeHandleBadge.frame = CameraPiPWindow.resizeHandleRect(in: bounds.size, shape: currentShape)

        let exitFitting = exitFullScreenButton.fittingSize
        let exitHeight: CGFloat = 30
        let exitWidth = max(126, ceil(exitFitting.width) + 24)
        exitFullScreenButton.frame = NSRect(
            x: max(12, bounds.width - exitWidth - 16),
            y: max(12, bounds.height - exitHeight - 16),
            width: exitWidth,
            height: exitHeight
        )
        exitFullScreenButton.layer?.cornerRadius = exitHeight / 2
    }

    @objc private func handleExpandClicked() {
        onTogglePresentation?()
    }

    @objc private func handleExitClicked() {
        onExitPresentation?()
    }
}

// MARK: - Minimal Floating Quick Pill Panel

@MainActor
final class CameraPiPQuickPillWindow: NSPanel {
    let state: CameraPiPQuickPillState
    var onSelectShape: ((CameraShape) -> Void)?
    var onToggleMirror: (() -> Void)?
    var onTogglePresentation: (() -> Void)?
    var onOpenMoreMenu: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private(set) var isRevealed = false
    private(set) var lastPlacement: CameraPiPQuickPillLayout.Placement = .below

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var preferredPillSize: CGSize {
        CameraPiPQuickPillView.preferredSize(canEnterPresentationMode: state.canEnterPresentationMode)
    }

    init(state: CameraPiPQuickPillState) {
        self.state = state
        let initialSize = CameraPiPQuickPillView.preferredSize(
            canEnterPresentationMode: state.canEnterPresentationMode
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = CameraPiPWindow.defaultWindowLevel
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.sharingType = .none
        self.ignoresMouseEvents = true
        self.alphaValue = 0
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.animationBehavior = .none
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        applyCapsoTier(.darkHUD)

        let rootView = CameraPiPQuickPillView(
            state: state,
            onSelectShape: { [weak self] shape in self?.triggerShape(shape) },
            onToggleMirror: { [weak self] in self?.triggerMirrorToggle() },
            onTogglePresentation: { [weak self] in self?.triggerPresentationToggle() },
            onOpenMoreMenu: { [weak self] in self?.triggerMoreMenu() }
        )
        let host = CameraPiPQuickPillHostingView(rootView: rootView)
        host.onHoverChanged = { [weak self] inside in
            self?.onHoverChanged?(inside)
        }
        installContent(host)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    func updatePosition(pipFrame: CGRect, visibleFrame: CGRect) {
        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: preferredPillSize,
            visibleFrame: visibleFrame
        )
        lastPlacement = result.placement
        if result.frame != frame {
            setFrame(result.frame, display: false)
        }
    }

    func setRevealed(_ revealed: Bool, animated: Bool) {
        isRevealed = revealed
        ignoresMouseEvents = !revealed
        let targetAlpha: CGFloat = revealed ? 1.0 : 0.0
        guard abs(alphaValue - targetAlpha) > 0.001 else { return }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().alphaValue = targetAlpha
            }
        } else {
            alphaValue = targetAlpha
        }
    }

    func triggerShape(_ shape: CameraShape) {
        onSelectShape?(shape)
    }

    func triggerMirrorToggle() {
        onToggleMirror?()
    }

    func triggerPresentationToggle() {
        onTogglePresentation?()
    }

    func triggerMoreMenu() {
        onOpenMoreMenu?()
    }
}

private final class CameraPiPQuickPillHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        super.mouseExited(with: event)
    }
}
