import AnnotationKit
import AppKit
import CaptureKit
import Observation
import QuartzCore
import SharedKit
import SwiftUI

/// What one press of Esc does while All-in-One is open.
enum AllInOneEscapeAction: Equatable {
    case commitText
    case closeColorPanel
    /// Another window has the keyboard: let it handle the key.
    case passThrough
    case dismissDiscardPrompt
    case clearSelection
    case promptDiscard
    case cancelCapture

    static func resolve(
        isEditingText: Bool,
        isColorPanelVisible: Bool,
        isExternalWindowKey: Bool,
        hasSelectedObject: Bool,
        hasUnsavedChanges: Bool = false,
        isConfirmingDiscard: Bool = false
    ) -> Self {
        if isConfirmingDiscard { return isExternalWindowKey ? .passThrough : .dismissDiscardPrompt }
        if isEditingText { return .commitText }
        if isColorPanelVisible { return .closeColorPanel }
        if isExternalWindowKey { return .passThrough }
        if hasSelectedObject { return .clearSelection }
        if hasUnsavedChanges { return .promptDiscard }
        return .cancelCapture
    }
}

/// Arrow keys move the selection by 1 pt, or 10 pt with Shift.
enum AllInOneArrowNudge {
    /// `nil` when the key belongs to something else: an annotation, text, or another window.
    static func delta(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isEditingText: Bool,
        hasSelectedObject: Bool,
        isColorPanelVisible: Bool,
        isExternalWindowKey: Bool,
        isConfirmingDiscard: Bool = false
    ) -> CGPoint? {
        let modifiers = modifiers.intersection([.command, .shift, .option, .control])
        guard modifiers.isEmpty || modifiers == .shift,
              !isEditingText, !hasSelectedObject, !isColorPanelVisible, !isExternalWindowKey,
              !isConfirmingDiscard else {
            return nil
        }
        let step: CGFloat = modifiers == .shift ? 10 : 1
        switch keyCode {
        case 123: return CGPoint(x: -step, y: 0)
        case 124: return CGPoint(x: step, y: 0)
        case 125: return CGPoint(x: 0, y: -step)
        case 126: return CGPoint(x: 0, y: step)
        default: return nil
        }
    }
}

/// Coordinates the All-in-One windows: the selection layer, the annotation
/// canvas (frozen captures only) and the single tool panel.
@MainActor
final class CaptureAllInOneToolbarWindow {
    /// Keeps the system color panel above the All-in-One windows.
    static let colorPanelLevel: NSWindow.Level = OverlayWindowLevel.stageColorPanel

    private static let minimumSelectionSize = CGSize(width: 24, height: 24)

    private(set) var selectionOverlayWindow: NSPanel?
    private(set) weak var selectionOverlayView: AllInOneSelectionOverlayView?
    /// Legacy live-selection fallback toolbar is retired; frozen captures use
    /// `annotationOverlay?.toolbarWindow` exclusively.
    var toolbarWindow: NSPanel? { nil }
    private(set) var annotationOverlay: CaptureAllInOneAnnotationOverlay?
    private var globalEscMonitor: OwnedEventMonitor?
    private var localEscMonitor: OwnedEventMonitor?
    private var localFlagsMonitor: OwnedEventMonitor?
    private var globalSelectionMouseMonitor: OwnedEventMonitor?
    private var localSelectionMouseMonitor: OwnedEventMonitor?
    private var monitorSessionToken: UInt64 = 0
    private var isMonitorSessionActive = false
    private var consumedPhaseKeys: Set<UInt16> = []
    var eventMonitorRegistrar = EventMonitorRegistrar.live
    var orderFront: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    var keyWindowProvider: () -> NSWindow? = { NSApp.keyWindow }
    var copyRulerReading: @MainActor (PixelRulerSession) -> Void = PixelRulerControls.copyReading
    /// Checks Capso-local IME composition (`NSTextInputClient.hasMarkedText()`).
    /// Injectable for deterministic tests.
    var hasActiveMarkedText: () -> Bool = {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
    /// Checks whether an unrelated Capso window currently owns an active text field.
    /// Injectable for deterministic tests; defaults to inspecting `externalKeyWindow`.
    var hasUnrelatedCapsoTextInput: (() -> Bool)?
    private var screenLocalSelectionRect: CGRect
    private let presets: [CapturePreset.Choice]
    private var activePreset: CapturePreset.Choice
    private let frozenImage: CGImage?
    private let snapSource: SelectionSnapSource?
    private let transitionFromMode: CaptureStageMode?

    let screen: NSScreen

    var onPresetChanged: ((CapturePreset.Choice) -> Void)?
    var onArea: ((CGRect) -> Void)?
    enum LongCapture { case scrolling, subtitles }
    var onTranslate: ((CGImage?, CGRect) -> Void)?
    var onWindow: (() -> Void)?
    var onScrolling: ((CGRect) -> Void)?
    var onSubtitles: ((CGRect) -> Void)?
    var onTimer: ((CGRect) -> Void)?
    var onOCR: ((CGRect) -> Void)?
    var onRecording: ((CGRect) -> Void)?
    var onAnnotate: ((CGRect) -> Void)?
    var onOpenStudio: ((CGImage, AnnotationDocument, CGRect) -> Void)?
    var onCopy: ((CGRect) -> Void)?
    var onCopyRendered: ((CGImage, CGRect) -> Void)?
    var onSave: ((CGRect) -> Void)?
    var onSaveRendered: ((CGImage, CGRect) -> Void)?
    var onPin: ((CGRect) -> Void)?
    var onPinRendered: ((CGImage, CGRect) -> Void)?
    var onCancel: (() -> Void)?

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        presets: [CapturePreset.Choice],
        activePreset: CapturePreset.Choice,
        frozenImage: CGImage? = nil,
        snapSource: SelectionSnapSource? = nil,
        transitionFromMode: CaptureStageMode? = nil
    ) {
        self.screenLocalSelectionRect = selectionRect.standardized
        let resolvedPresets = presets.isEmpty ? [CapturePreset.Choice.freeform] : presets
        self.presets = resolvedPresets
        self.activePreset = activePreset
        self.frozenImage = frozenImage
        self.snapSource = frozenImage == nil ? nil : snapSource
        self.transitionFromMode = transitionFromMode
        self.screen = screen
    }

    func show(flush: Bool = true) {
        if selectionOverlayWindow != nil || annotationOverlay != nil {
            close()
        }

        let clamped = CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
        screenLocalSelectionRect = alignedSelectionRect(clamped)

        monitorSessionToken &+= 1
        isMonitorSessionActive = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        showSelectionOverlay()
        showAnnotationOverlayIfPossible()
        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }

        installKeyboardMonitor()
    }

    /// Freeze pointer & keyboard interaction on All-in-One panels while an async
    /// destination handoff runs so repeated clicks cannot fire duplicate actions.
    func setInteractionEnabled(_ enabled: Bool) {
        selectionOverlayWindow?.ignoresMouseEvents = !enabled
        annotationOverlay?.setInteractionEnabled(enabled)
        if !enabled {
            selectionOverlayView?.resetInteraction()
            isMonitorSessionActive = false
            monitorSessionToken &+= 1
            removeKeyboardMonitor()
            removeSelectionMouseMonitor()
        } else if selectionOverlayWindow != nil {
            monitorSessionToken &+= 1
            isMonitorSessionActive = true
            installKeyboardMonitor()
            syncSelectionMouseMonitorForPassThrough()
        }
    }

    func close() {
        isMonitorSessionActive = false
        monitorSessionToken &+= 1
        removeKeyboardMonitor()
        dismissColorPanel()
        annotationOverlay?.close()
        annotationOverlay = nil
        removeSelectionMouseMonitor()
        selectionOverlayView?.resetInteraction()
        selectionOverlayWindow?.close()
        selectionOverlayWindow?.contentView = nil
        selectionOverlayWindow = nil
        selectionOverlayView = nil
    }

    private var screenLocalBounds: CGRect {
        CGRect(origin: .zero, size: snapSource?.bounds.size ?? screen.frame.size)
    }

    private var globalSelectionRect: CGRect {
        CGRect(
            x: screenLocalSelectionRect.origin.x + screen.frame.origin.x,
            y: screenLocalSelectionRect.origin.y + screen.frame.origin.y,
            width: screenLocalSelectionRect.width,
            height: screenLocalSelectionRect.height
        )
    }

    private func showSelectionOverlay() {
        let panel = AllInOnePanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.applyCapsoTier(.darkHUD)
        panel.allowsKey = frozenImage == nil
        panel.level = frozenImage == nil ? OverlayWindowLevel.selectionOverlay : OverlayWindowLevel.stageFrame
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let overlayView = AllInOneSelectionOverlayView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            selectionRect: screenLocalSelectionRect,
            minSelectionSize: Self.minimumSelectionSize,
            activePreset: activePreset.preset,
            presets: presets,
            activePresetChoice: activePreset
        )
        // Start idle (no tool selected): dragging inside moves the selection directly.
        // Switches to pass-through once the user activates any annotation tool.
        overlayView.passesThroughSelectionBody = false
        overlayView.snapSource = snapSource
        overlayView.squareCenterLockShortcut = AppSettings().squareCenterLockShortcut
        overlayView.annotationKeyboardWindow = { [weak self] in self?.annotationOverlay?.canvasWindow }
        overlayView.alignSelectionRect = { [weak self] rect in
            self?.alignedSelectionRect(rect) ?? rect
        }
        overlayView.onSelectionPreviewChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .live)
        }
        overlayView.onSelectionChanged = { [weak self] selectionRect in
            self?.updateSelection(selectionRect, phase: .final)
        }
        overlayView.onPresetSelected = { [weak self] preset in
            self?.applyPreset(preset)
        }
        overlayView.onManagePresets = { [weak self] in
            self?.openPresetSettings()
        }
        panel.contentView = overlayView
        overlayView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        selectionOverlayView = overlayView
        selectionOverlayWindow = panel
        orderFront(panel)
        panel.makeKey()
    }

    private enum SelectionUpdatePhase {
        case live
        case final
    }

    var onSelectionRectDidChange: ((CGRect) -> Void)?

    private func updateSelection(_ selectionRect: CGRect, phase: SelectionUpdatePhase = .final) {
        let clamped = CaptureSelectionGeometry.move(
            selectionRect.standardized,
            by: .zero,
            in: screenLocalBounds
        )
        let aligned = alignedSelectionRect(clamped)
        let rectChanged = aligned != screenLocalSelectionRect
        if phase == .live && !rectChanged && annotationOverlay != nil {
            return
        }

        screenLocalSelectionRect = aligned
        if selectionOverlayView?.currentSelectionRect != aligned {
            selectionOverlayView?.setSelectionRect(aligned)
        }

        let isLive = phase == .live
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !rectChanged, let annotationOverlay {
            annotationOverlay.repositionToolbar(
                selectionRect: screenLocalSelectionRect,
                isLiveDrag: isLive
            )
            if !isLive {
                annotationOverlay.finishSelectionInteraction()
            }
        } else {
            _ = updateAnnotationOverlayIfPossible(isLiveDrag: isLive)
        }
        CATransaction.commit()
        updateSelectionMouseHandling()
        onSelectionRectDidChange?(screenLocalSelectionRect)
    }

    private func nudgeSelection(by delta: CGPoint) {
        let nudged = CaptureSelectionGeometry.nudge(screenLocalSelectionRect, delta: delta, in: screenLocalBounds)
        guard nudged != screenLocalSelectionRect else { return }
        selectionOverlayView?.setSelectionRect(nudged)
        updateSelection(nudged, phase: .final)
    }

    func selectFullScreen() {
        activePreset = .freeform
        selectionOverlayView?.setActivePresetChoice(.freeform)
        selectionOverlayView?.setSelectionRect(screenLocalBounds)
        updateSelection(screenLocalBounds)
    }

    func startLongCapture(_ mode: LongCapture) {
        switch mode {
        case .scrolling: onScrolling?(screenLocalSelectionRect)
        case .subtitles: onSubtitles?(screenLocalSelectionRect)
        }
    }

    private func performTranslation() {
        let rect = screenLocalSelectionRect
        guard let annotationOverlay else {
            onTranslate?(nil, rect)
            return
        }
        annotationOverlay.renderImage { [weak self] image in
            // Never translate the unredacted original if rendering annotations failed.
            guard let image else { NSSound.beep(); return }
            self?.onTranslate?(image, rect)
        }
    }

    private func applyPreset(_ preset: CapturePreset.Choice) {
        activePreset = preset
        selectionOverlayView?.setActivePresetChoice(preset)

        let fittedRect = alignedSelectionRect(fittedSelectionRect(for: preset.preset))
        screenLocalSelectionRect = fittedRect
        selectionOverlayView?.setSelectionRect(fittedRect)
        annotationOverlay?.updateActions(makeUnifiedToolbarActions())

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        _ = updateAnnotationOverlayIfPossible(isLiveDrag: false)
        CATransaction.commit()
        onSelectionRectDidChange?(screenLocalSelectionRect)
        onPresetChanged?(preset)
    }

    private func openPresetSettings() {
        guardUnsavedChangesThen { [weak self] in
            self?.onCancel?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NotificationCenter.default.post(name: .openScreenshotSettings, object: nil)
            }
        }
    }

    func owns(window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === selectionOverlayWindow
            || annotationOverlay?.owns(window: window) == true
    }

    private func guardUnsavedChangesThen(_ action: @escaping () -> Void) {
        if let annotationOverlay, annotationOverlay.hasUnsavedChanges {
            annotationOverlay.promptDiscardConfirmation(onConfirm: action)
            return
        }
        action()
    }

    private func makeUnifiedToolbarActions() -> CaptureAllInOneToolbarActions {
        CaptureAllInOneToolbarActions(
            presets: presets,
            activePreset: activePreset,
            canCaptureSubtitles: onSubtitles != nil,
            canRecordSelection: onRecording != nil,
            onLongCapture: { [weak self] mode in
                self?.guardUnsavedChangesThen { self?.startLongCapture(mode) }
            },
            onOCR: { [weak self] in self?.performOutput(.ocr) },
            onTranslate: { [weak self] in self?.performTranslation() },
            onTimer: { [weak self] in
                self?.guardUnsavedChangesThen {
                    guard let self else { return }
                    self.onTimer?(self.screenLocalSelectionRect)
                }
            },
            onRecording: { [weak self] in
                self?.guardUnsavedChangesThen {
                    guard let self else { return }
                    self.onRecording?(self.screenLocalSelectionRect)
                }
            },
            onFullscreen: { [weak self] in self?.selectFullScreen() },
            onWindow: { [weak self] in
                self?.guardUnsavedChangesThen { self?.onWindow?() }
            },
            onArea: { [weak self] in
                self?.guardUnsavedChangesThen {
                    guard let self else { return }
                    self.onArea?(self.screenLocalSelectionRect)
                }
            },
            onPresetSelected: { [weak self] preset in
                self?.applyPreset(preset)
            },
            onOpenStudio: onOpenStudio == nil ? nil : { [weak self] image, document in
                guard let self else { return }
                self.onOpenStudio?(image, document, self.screenLocalSelectionRect)
            },
            onPin: { [weak self] in self?.performOutput(.pin) },
            onSave: { [weak self] in self?.performOutput(.save) },
            onCopy: { [weak self] in self?.performOutput(.copy) },
            onCancel: { [weak self] in self?.onCancel?() }
        )
    }

    private func makeAnnotationOverlay() -> CaptureAllInOneAnnotationOverlay {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        overlay.orderFront = orderFront
        overlay.additionalShortcutWindowCheck = { [weak self] window in
            guard let self else { return false }
            return window === self.selectionOverlayWindow
        }
        overlay.heldSelectionCenterKey = { [weak self] in
            self?.selectionOverlayView?.heldCenterKey
        }
        overlay.onActiveToolChanged = { [weak self] activeTool in
            guard let self else { return }
            self.setSelectionBodyPassThrough(activeTool != nil)
        }
        return overlay
    }

    private func setSelectionBodyPassThrough(_ passesThrough: Bool) {
        selectionOverlayView?.passesThroughSelectionBody = passesThrough
        syncSelectionMouseMonitorForPassThrough()
        updateSelectionMouseHandling()
    }

    private func syncSelectionMouseMonitorForPassThrough() {
        if frozenImage != nil,
           isMonitorSessionActive,
           selectionOverlayView?.passesThroughSelectionBody == true {
            installSelectionMouseMonitorIfNeeded()
        } else {
            removeSelectionMouseMonitor()
            if selectionOverlayWindow?.ignoresMouseEvents == true {
                selectionOverlayWindow?.ignoresMouseEvents = false
            }
        }
    }

    private func showAnnotationOverlayIfPossible() {
        guard let cropped = croppedFrozenImage(for: screenLocalSelectionRect) else { return }
        let overlay = makeAnnotationOverlay()
        annotationOverlay = overlay
        overlay.show(
            sourceImage: cropped.image,
            selectionRect: screenLocalSelectionRect,
            actions: makeUnifiedToolbarActions(),
            cropOrigin: cropped.cropOrigin,
            transitionFromMode: transitionFromMode
        )
        setSelectionBodyPassThrough(overlay.isAnnotationActive)
    }

    @discardableResult
    private func updateAnnotationOverlayIfPossible(isLiveDrag: Bool) -> Bool {
        guard let cropped = croppedFrozenImage(for: screenLocalSelectionRect) else { return false }
        if annotationOverlay == nil {
            let overlay = makeAnnotationOverlay()
            annotationOverlay = overlay
            overlay.show(
                sourceImage: cropped.image,
                selectionRect: screenLocalSelectionRect,
                actions: makeUnifiedToolbarActions(),
                cropOrigin: cropped.cropOrigin
            )
            setSelectionBodyPassThrough(overlay.isAnnotationActive)
        } else {
            annotationOverlay?.update(
                sourceImage: cropped.image,
                selectionRect: screenLocalSelectionRect,
                cropOrigin: cropped.cropOrigin,
                shouldRepositionToolbar: true,
                isLiveDrag: isLiveDrag
            )
        }
        return true
    }

    private func alignedSelectionRect(_ rect: CGRect) -> CGRect {
        CaptureDisplayGeometry.editorAlignedRect(
            rect, screenSize: screenLocalBounds.size,
            imageSize: frozenImage.map { CGSize(width: $0.width, height: $0.height) }
        )
    }

    private func croppedFrozenImage(for selectionRect: CGRect) -> (image: CGImage, cropOrigin: CGPoint)? {
        guard let frozenImage else { return nil }
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: selectionRect,
            screenSize: screenLocalBounds.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty,
              let image = frozenImage.cropping(to: cropRect) else {
            return nil
        }
        return (image: image, cropOrigin: cropRect.origin)
    }

    private func fittedSelectionRect(for preset: CapturePreset) -> CGRect {
        if let fixedSize = preset.fixedPointSize {
            return CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: CGPoint(x: screenLocalSelectionRect.midX, y: screenLocalSelectionRect.midY),
                in: screenLocalBounds
            )
        }

        if let ratio = preset.ratio {
            return CaptureSelectionGeometry.fit(
                screenLocalSelectionRect,
                aspectRatio: ratio,
                in: screenLocalBounds,
                minSize: Self.minimumSelectionSize
            )
        }

        return CaptureSelectionGeometry.move(
            screenLocalSelectionRect,
            by: .zero,
            in: screenLocalBounds
        )
    }

    private func performOutput(_ purpose: AllInOneAnnotationSession.RenderPurpose) {
        let onLive: ((CGRect) -> Void)?
        let onRendered: ((CGImage, CGRect) -> Void)?
        switch purpose {
        case .copy: (onLive, onRendered) = (onCopy, onCopyRendered)
        case .save: (onLive, onRendered) = (onSave, onSaveRendered)
        case .pin: (onLive, onRendered) = (onPin, onPinRendered)
        case .ocr:
            // The OCR session must start before asynchronous annotation rendering.
            onOCR?(screenLocalSelectionRect)
            return
        }

        guard let annotationOverlay else {
            onLive?(screenLocalSelectionRect)
            return
        }
        annotationOverlay.renderImage(for: purpose, afterCommit: { [weak self] image in
            guard let self else { return }
            // Falling back to the original selection could expose redacted pixels.
            guard let image else { NSSound.beep(); return }
            onRendered?(image, self.screenLocalSelectionRect)
        })
    }

    /// The key window when it isn't one of the All-in-One windows.
    private var externalKeyWindow: NSWindow? {
        guard let keyWindow = keyWindowProvider() else { return nil }
        return owns(window: keyWindow) ? nil : keyWindow
    }

    /// Whether the system color panel was opened from the tool panel. One left
    /// open by an editor window sits below All-in-One and is not ours to close.
    private var isColorPanelVisible: Bool {
        ColorPanelLease.isElevatedForStage
    }

    private func dismissColorPanel() {
        ColorPanelLease.dismissIfOwnedByStage()
    }

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        let sessionToken = monitorSessionToken
        let registrar = eventMonitorRegistrar

        let globalEscToken = registrar.addGlobal(.keyDown) { [weak self] event in
            guard event.keyCode == 53,
                  !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return }
            Task { @MainActor in
                self?.handleGlobalEscapeEvent(event, sessionToken: sessionToken)
            }
        }
        globalEscMonitor = OwnedEventMonitor(token: globalEscToken, remove: registrar.remove)

        let localEscToken = registrar.addLocal([.keyDown, .keyUp]) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            return self.handleKeyboardEvent(event)
        }
        localEscMonitor = OwnedEventMonitor(token: localEscToken, remove: registrar.remove)

        // The toolbar panel can be key while the selection is being dragged, so
        // route flags changes to the selection view here too. Double delivery
        // (view + monitor) is a no-op.
        let localFlagsToken = registrar.addLocal(.flagsChanged) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken,
                  self.owns(window: event.window) else { return event }
            self.selectionOverlayView?.handleFlagsChanged(event)
            return event
        }
        localFlagsMonitor = OwnedEventMonitor(token: localFlagsToken, remove: registrar.remove)
    }

    private func removeKeyboardMonitor() {
        selectionOverlayView?.isSpaceHeld = false
        annotationOverlay?.session?.ruler.isPanKeyHeld = false
        consumedPhaseKeys.removeAll()
        globalEscMonitor?.invalidate()
        globalEscMonitor = nil
        localEscMonitor?.invalidate()
        localEscMonitor = nil
        localFlagsMonitor?.invalidate()
        localFlagsMonitor = nil
    }

    /// Returns `false` when the key belongs to another window.
    private func handleEscape(swallowing event: NSEvent? = nil) -> Bool {
        let isExternalTarget = externalKeyWindow != nil
            || (event?.window != nil && !owns(window: event?.window))
        let action = AllInOneEscapeAction.resolve(
            isEditingText: annotationOverlay?.isEditingText == true,
            // Checked apart from the key window: the color panel may not become
            // key when it opens while another app is active.
            isColorPanelVisible: isColorPanelVisible,
            isExternalWindowKey: isExternalTarget,
            hasSelectedObject: annotationOverlay?.hasSelectedObject == true,
            hasUnsavedChanges: annotationOverlay?.hasUnsavedChanges == true,
            isConfirmingDiscard: annotationOverlay?.isConfirmingDiscard == true
        )
        if action != .passThrough, let session = annotationOverlay?.session {
            let ownsRuler = session.activeTool == .ruler || session.ruler.selected != nil
            if ownsRuler || session.isExporting {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
            }
            if session.isExporting { return true }
            if ownsRuler, action == .clearSelection || action == .promptDiscard || action == .cancelCapture {
                if session.ruler.isInteracting || session.ruler.preview != nil {
                    session.ruler.cancelGesture()
                    return true
                }
                if action != .clearSelection {
                    session.deactivateTool()
                    return true
                }
            }
        }
        switch action {
        case .commitText:
            annotationOverlay?.commitTextEditing()
        case .closeColorPanel:
            dismissColorPanel()
            annotationOverlay?.focusCanvas()
        case .passThrough:
            return false
        case .dismissDiscardPrompt:
            annotationOverlay?.dismissDiscardConfirmation()
        case .clearSelection:
            annotationOverlay?.clearSelection()
        case .promptDiscard:
            annotationOverlay?.promptDiscardConfirmation()
        case .cancelCapture:
            if let event {
                EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
            }
            onCancel?()
        }
        return true
    }

    func handleGlobalEscapeEvent(_ event: NSEvent, sessionToken: UInt64? = nil) {
        guard isMonitorSessionActive,
              sessionToken == nil || monitorSessionToken == sessionToken,
              event.keyCode == 53,
              !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              !isMarkedTextActive(for: event),
              isColorPanelVisible || !isUnrelatedCapsoTextInputActive(for: event) else {
            return
        }
        _ = handleEscape(swallowing: event)
    }

    private func isMarkedTextActive(for event: NSEvent?) -> Bool {
        if let client = event?.window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            return true
        }
        return hasActiveMarkedText()
    }

    private func isUnrelatedCapsoTextInputActive(for event: NSEvent?) -> Bool {
        if let hasUnrelatedCapsoTextInput {
            return hasUnrelatedCapsoTextInput()
        }
        if let eventWindow = event?.window, !owns(window: eventWindow), eventWindow.firstResponder is NSText {
            return true
        }
        return externalKeyWindow?.firstResponder is NSText
    }

    private func canUseCanvasShortcut(_ event: NSEvent) -> Bool {
        externalKeyWindow == nil && !isColorPanelVisible && !isMarkedTextActive(for: event)
            && annotationOverlay?.isEditingText != true && annotationOverlay?.isTextViewFocused != true
    }

    private func handleCenterLock(_ event: NSEvent) -> Bool {
        guard let selectionOverlayView else { return false }
        let canvas = annotationOverlay?.canvasWindow?.firstResponder as? AnnotationCanvasNSView
        let selectionHeld = selectionOverlayView.heldCenterKey == event.keyCode
        let canvasHeld = canvas?.heldCenterKey == event.keyCode
        if event.type == .keyUp, selectionHeld || canvasHeld {
            // Release both gestures even if a text client now needs the key-up.
            if selectionHeld { _ = selectionOverlayView.handleCenterLockKeyEvent(event) }
            if canvasHeld { _ = canvas?.handleCenterLockKeyEvent(event) }
            return !(event.window?.firstResponder is NSText) && canUseCanvasShortcut(event)
        }
        guard event.keyCode == selectionOverlayView.squareCenterLockShortcut.keyCode
                || event.keyCode == canvas?.squareCenterLockShortcut.keyCode,
              !(event.window?.firstResponder is NSText), canUseCanvasShortcut(event) else { return false }

        if event.isARepeat, canvasHeld || selectionHeld { return true }

        // The two panels can retain different first responders. A new selection
        // owns its drag even when the annotation canvas still has keyboard focus.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if !selectionOverlayView.isCreateDrag, let canvas,
           event.keyCode == canvas.squareCenterLockShortcut.keyCode,
           event.type == .keyUp || modifiers == .shift {
            return event.isARepeat || canvas.handleCenterLockKeyEvent(event)
        }
        return selectionOverlayView.handleCenterLockKeyEvent(event)
    }

    func handleKeyboardEvent(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 {
            if event.type == .keyUp {
                return consumedPhaseKeys.remove(53) != nil ? nil : event
            }
            // Preserve active IME composition and unrelated Capso text inputs first;
            // once composition ends, the inline discard prompt takes priority over text-view Esc handling.
            guard event.type == .keyDown,
                  !isMarkedTextActive(for: event),
                  isColorPanelVisible || !isUnrelatedCapsoTextInputActive(for: event),
                  annotationOverlay?.isConfirmingDiscard == true || annotationOverlay?.isTextViewFocused != true
            else { return event }
            // Holding Esc must not run through every step and cancel the capture.
            if event.isARepeat, externalKeyWindow == nil { return nil }
            guard handleEscape(swallowing: event) else { return event }
            consumedPhaseKeys.insert(53)
            return nil
        }
        if event.type == .keyUp, event.keyCode == 49, consumedPhaseKeys.remove(49) != nil {
            annotationOverlay?.session?.ruler.isPanKeyHeld = false
            if selectionOverlayView?.isSpaceHeld == true {
                selectionOverlayView?.isSpaceHeld = false
                updateSelectionMouseHandling()
            }
            return nil
        }
        // Typing in another Capso window, e.g. a HEX value in the color panel or Settings search.
        if isUnrelatedCapsoTextInputActive(for: event) { return event }
        guard owns(window: event.window) else { return event }
        if event.type == .keyUp {
            if handleCenterLock(event) { return nil }
            return consumedPhaseKeys.remove(event.keyCode) != nil ? nil : event
        }
        guard event.type == .keyDown else { return event }

        // While the discard confirmation bar is visible, block Return, arrow nudging,
        // Space, ⌘C/⌘⇧C/⌘S/⌘P, and annotation clipboard shortcuts (Esc was handled above).
        if annotationOverlay?.isConfirmingDiscard == true {
            return nil
        }

        if handleCenterLock(event) { return nil }
        if event.isARepeat, consumedPhaseKeys.contains(event.keyCode) { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 49, let selectionOverlayView {
            guard modifiers.isEmpty, !event.isARepeat, canUseCanvasShortcut(event) else { return event }
            // A zoom change while Space is down must not transfer the press between the two panels.
            if let session = annotationOverlay?.session, session.activeTool == .ruler, session.ruler.isZoomed {
                guard !session.isExporting else { return event }
                session.ruler.isPanKeyHeld = true
            } else {
                selectionOverlayView.isSpaceHeld = true
                updateSelectionMouseHandling()
            }
            consumedPhaseKeys.insert(49)
            return nil
        }

        if let annotationOverlay, let session = annotationOverlay.session, !session.isExporting {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if modifiers.isEmpty, key == "u", canUseCanvasShortcut(event) {
                guard !event.isARepeat else { return nil }
                consumedPhaseKeys.insert(event.keyCode)
                if annotationOverlay.canSwitchTool { session.switchTool(.ruler) }
                return nil
            }
            if modifiers == [.option, .command], event.keyCode == 8, session.subbarTool == .ruler,
               session.ruler.reading != nil, canUseCanvasShortcut(event) {
                guard !event.isARepeat else { return nil }
                consumedPhaseKeys.insert(event.keyCode)
                copyRulerReading(session.ruler)
                return nil
            }
            if session.activeTool == .ruler, modifiers == .command || (modifiers == [.command, .shift] && key == "+"),
               canUseCanvasShortcut(event), session.ruler.handleZoomShortcut(key) {
                return nil
            }
        }

        if let delta = AllInOneArrowNudge.delta(
            keyCode: event.keyCode,
            modifiers: modifiers,
            isEditingText: annotationOverlay?.isEditingText == true || annotationOverlay?.isTextViewFocused == true,
            hasSelectedObject: annotationOverlay?.hasSelectedObject == true,
            isColorPanelVisible: isColorPanelVisible,
            isExternalWindowKey: externalKeyWindow != nil,
            isConfirmingDiscard: annotationOverlay?.isConfirmingDiscard == true
        ) {
            if let session = annotationOverlay?.session, session.activeTool == .ruler {
                guard !session.isExporting, !isMarkedTextActive(for: event) else { return event }
                session.ruler.setAxis(delta.x == 0 ? .vertical : .horizontal)
            } else {
                nudgeSelection(by: delta)
            }
            return nil
        }

        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            guard let annotationOverlay, canUseCanvasShortcut(event) else { return event }
            guard !event.isARepeat else { return nil }
            consumedPhaseKeys.insert(event.keyCode)
            EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
            if let session = annotationOverlay.session, session.activeTool == .ruler {
                if session.ruler.preview != nil { session.confirmRuler() }
                return nil
            }
            performOutput(.copy)
            return nil
        }

        if modifiers == [.command, .shift], event.keyCode == 8 {
            if event.isInjectedCopyShortcut { return nil }
            performOutput(.copy)
            return nil
        }

        guard modifiers.contains(.command) else { return event }

        // Prefer annotation-object clipboard when a canvas object is selected.
        // ⌘C returns false when nothing is selected so we can fall back below.
        if annotationOverlay?.performAnnotationClipboardShortcut(with: event) == true {
            return nil
        }

        guard modifiers == .command else { return event }

        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c":
            if event.isInjectedCopyShortcut { return nil }
            // Fall back to copy-image-and-close when no annotation object is
            // selected. While editing text, leave ⌘C to the native text field.
            if annotationOverlay?.isEditingText == true {
                return event
            }
            performOutput(.copy)
            return nil
        case "s":
            performOutput(.save)
            return nil
        case "p":
            performOutput(.pin)
            return nil
        default:
            return event
        }
    }

    private func installSelectionMouseMonitorIfNeeded() {
        guard frozenImage != nil,
              selectionOverlayView?.passesThroughSelectionBody == true else {
            removeSelectionMouseMonitor()
            return
        }
        guard globalSelectionMouseMonitor == nil && localSelectionMouseMonitor == nil else {
            updateSelectionMouseHandling()
            return
        }

        let sessionToken = monitorSessionToken
        let registrar = eventMonitorRegistrar
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let globalMouseToken = registrar.addGlobal(mask) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self,
                          self.isMonitorSessionActive,
                          self.monitorSessionToken == sessionToken else { return }
                    self.updateSelectionMouseHandling()
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isMonitorSessionActive,
                          self.monitorSessionToken == sessionToken else { return }
                    self.updateSelectionMouseHandling()
                }
            }
        }
        globalSelectionMouseMonitor = OwnedEventMonitor(token: globalMouseToken, remove: registrar.remove)

        let localMouseToken = registrar.addLocal(mask) { [weak self] event in
            guard let self,
                  self.isMonitorSessionActive,
                  self.monitorSessionToken == sessionToken else { return event }
            self.updateSelectionMouseHandling()
            return event
        }
        localSelectionMouseMonitor = OwnedEventMonitor(token: localMouseToken, remove: registrar.remove)
        updateSelectionMouseHandling()
    }

    private func removeSelectionMouseMonitor() {
        globalSelectionMouseMonitor?.invalidate()
        globalSelectionMouseMonitor = nil
        localSelectionMouseMonitor?.invalidate()
        localSelectionMouseMonitor = nil
    }

    private func updateSelectionMouseHandling() {
        guard frozenImage != nil,
              let selectionOverlayWindow,
              let selectionOverlayView else {
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        let screenLocalPoint = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        let shouldIgnore = !selectionOverlayView.wantsMouseEvents(at: screenLocalPoint)
        if selectionOverlayWindow.ignoresMouseEvents != shouldIgnore {
            selectionOverlayWindow.ignoresMouseEvents = shouldIgnore
        }
    }
}

private final class AllInOnePanel: NSPanel {
    /// Off while an annotation canvas is open, which then keeps the keyboard.
    var allowsKey = true
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        onEscape?()
    }
}

extension CapturePreset.Choice {
    var localizedDisplayName: String { preset.localizedDisplayName(isBuiltIn: isBuiltIn) }
}

extension CapturePreset {
    func localizedDisplayName(isBuiltIn: Bool) -> String {
        switch self {
        case .freeform:
            return String(localized: "Free")
        case .aspectRatio(1, 1, "Square") where isBuiltIn:
            return "1:1 (\(String(localized: "Square")))"
        case .aspectRatio:
            return displayName
        case .fixedSize(let width, let height, let name):
            let size = "\(width) × \(height) pt"
            if let name { return "\(size) (\(name))" }
            return size
        }
    }
}

/// Builds the shared grouped capture preset `NSMenu` (`ASPECT RATIOS`, `FIXED SIZES`,
/// `Manage Presets…`) used by both `CaptureOverlayView` and `AllInOneSelectionOverlayView`.
@MainActor
enum CapturePresetMenuBuilder {
    static func makeMenu(
        presets: [CapturePreset.Choice],
        activeChoice: CapturePreset.Choice?,
        target: AnyObject,
        selectAction: Selector,
        manageAction: Selector
    ) -> (menu: NSMenu, tagMap: [Int: CapturePreset.Choice]) {
        let menu = NSMenu(title: "")
        var tagMap: [Int: CapturePreset.Choice] = [:]
        var tagCounter = 1

        let ratioPresets = presets.filter { !$0.preset.isFixedSize }
        let fixedPresets = presets.filter { $0.preset.isFixedSize }

        if !ratioPresets.isEmpty {
            menu.addItem(makeHeaderItem(String(localized: "ASPECT RATIOS")))
            for preset in ratioPresets {
                let item = NSMenuItem(
                    title: preset.localizedDisplayName,
                    action: selectAction,
                    keyEquivalent: ""
                )
                item.target = target
                item.tag = tagCounter
                if preset == activeChoice {
                    item.state = .on
                }
                tagMap[tagCounter] = preset
                tagCounter += 1
                menu.addItem(item)
            }
        }

        if !fixedPresets.isEmpty {
            if !ratioPresets.isEmpty {
                menu.addItem(.separator())
            }
            menu.addItem(makeHeaderItem(String(localized: "FIXED SIZES")))
            for preset in fixedPresets {
                let item = NSMenuItem(
                    title: preset.localizedDisplayName,
                    action: selectAction,
                    keyEquivalent: ""
                )
                item.target = target
                item.tag = tagCounter
                if preset == activeChoice {
                    item.state = .on
                }
                tagMap[tagCounter] = preset
                tagCounter += 1
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let manageItem = NSMenuItem(
            title: String(localized: "Manage Presets\u{2026}"),
            action: manageAction,
            keyEquivalent: ""
        )
        manageItem.target = target
        menu.addItem(manageItem)

        return (menu, tagMap)
    }

    private static func makeHeaderItem(_ title: String) -> NSMenuItem {
        let font = NSFont.safeSystemFont(ofSize: 10, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let attributed = NSAttributedString(string: title.uppercased(), attributes: attrs)
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = attributed
        item.isEnabled = false
        return item
    }
}

/// Internal rather than file-private so interaction tests can drive its
/// mouse/flags handling directly.
final class AllInOneSelectionOverlayView: NSView {
    internal static let backdropDimAlpha: CGFloat = 0.38

    private static let disabledLayerActions: [String: CAAction] = [
        "path": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "contentsScale": NSNull(),
        "string": NSNull(),
        "fillColor": NSNull(),
        "strokeColor": NSNull(),
        "borderColor": NSNull(),
        "shadowPath": NSNull(),
        "sublayers": NSNull(),
    ]

    var onSelectionPreviewChanged: ((CGRect) -> Void)?
    var onSelectionChanged: ((CGRect) -> Void)?
    var onPresetSelected: ((CapturePreset.Choice) -> Void)?
    var onManagePresets: (() -> Void)?
    /// Optional test hook invoked before `NSMenu.popUp`; return `false` to skip presenting modal menu.
    var onPresetMenuWillOpen: ((NSMenu, CGPoint) -> Bool)?
    var onCancel: (() -> Void)?
    /// Aligns live drag rects to the backing-pixel / frozen-image grid before
    /// syncing layers so `updateSelection` does not trigger a second layer sync.
    var alignSelectionRect: ((CGRect) -> CGRect)?
    var snapSource: SelectionSnapSource?
    let snapGuides = SelectionSnapGuides()
    private var snapDrag: SelectionSnapDrag?
    private var optionHeld = false
    private var hasDragMotion = false
    var passesThroughSelectionBody = false {
        didSet {
            lastAppliedCursor = nil
            window?.invalidateCursorRects(for: self)
        }
    }

    private enum DragOperation {
        case none
        case move(startRect: CGRect, startPoint: CGPoint)
        case resize(handle: CaptureSelectionResizeHandle, startRect: CGRect)
        case create(startPoint: CGPoint)
    }

    private var selectionRect: CGRect {
        didSet {
            syncLayers()
            if case .none = dragOperation {
                window?.invalidateCursorRects(for: self)
                updateAccessibilityValue(postNotification: true)
            }
        }
    }

    internal var currentSelectionRect: CGRect { selectionRect }

    private let dimBackdropContainerLayer = CALayer()
    private let dimStripLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private let innerBorderLayer = CALayer()
    private let outerBorderLayer = CALayer()
    private let dimensionPillLayer = CAShapeLayer()
    private let dimensionTextLayer = CATextLayer()
    private let presetChipLayer = CAShapeLayer()
    private let presetChipTextLayer = CATextLayer()
    private let handleLayers: [CAShapeLayer] = (0..<8).map { _ in CAShapeLayer() }
    private var cachedOuterShadowSize: CGSize?
    private var lastAppliedCursor: NSCursor?
    private(set) var presetChipRect: CGRect = .zero
    private var isHoveringPresetChip = false
    private var presetMenuMap: [Int: CapturePreset.Choice] = [:]

    internal var dimBackdropLayer: CALayer { dimBackdropContainerLayer }
    internal var dimBackdropStripLayers: [CALayer] { dimStripLayers }
    internal var selectionOuterBorderLayer: CALayer { outerBorderLayer }
    internal var selectionInnerBorderLayer: CALayer { innerBorderLayer }
    internal var selectionHandleLayers: [CAShapeLayer] { handleLayers }
    internal var dimensionHUDTextForTesting: String? { cachedDimensionHUDText }
    internal var presetChipTitleForTesting: String? { cachedPresetChipTitle }

    private static let handleDiameter: CGFloat = 7
    private static let handleBounds = CGRect(origin: .zero, size: CGSize(width: handleDiameter, height: handleDiameter))
    private static let handleCirclePath = CGPath(ellipseIn: handleBounds, transform: nil)
    private let dimensionHUDFont = NSFont.safeMonospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private lazy var dimensionHUDAttributes: [NSAttributedString.Key: Any] = [
        .font: dimensionHUDFont,
        .foregroundColor: NSColor.white,
    ]
    private let presetChipFont = NSFont.safeSystemFont(ofSize: 12, weight: .semibold)
    private lazy var presetChipAttributes: [NSAttributedString.Key: Any] = [
        .font: presetChipFont,
        .foregroundColor: NSColor.white,
    ]
    private var cachedDimensionHUDText: String?
    private var cachedDimensionHUDTextSize: CGSize = .zero
    private var cachedDimensionHUDSize: CGSize = .zero
    private var cachedDimensionHUDAttributedString: NSAttributedString?
    private var cachedDimensionPillSize: CGSize = .zero
    private var cachedPresetChipTitle: String?
    private var cachedPresetChipTextSize: CGSize = .zero
    private var cachedPresetChipSize: CGSize = .zero
    private var cachedPresetChipAttributedString: NSAttributedString?
    private var cachedPresetChipLayerSize: CGSize = .zero

    private let minSelectionSize: CGSize
    private var activePreset: CapturePreset
    private var presets: [CapturePreset.Choice]
    private var activePresetChoice: CapturePreset.Choice?
    private let hitSlop: CGFloat = 26
    /// Resize hot-zone reach while annotating (`passesThroughSelectionBody`).
    /// The inner reach stays thin so a drag starting near—but inside—the edge
    /// begins an annotation instead of a resize; it still covers the 3.5pt
    /// inner radius of the drawn handle dots so clicking a visible handle
    /// always resizes. The outer reach stays generous because nothing outside
    /// the selection competes for those points.
    private let annotationInnerHitSlop: CGFloat = 4
    private let annotationOuterHitSlop: CGFloat = 12
    private var dragOperation: DragOperation = .none
    /// Holding Space lets a drag inside the selection move it, even while annotating.
    var isSpaceHeld = false {
        didSet {
            guard isSpaceHeld != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            if let window {
                updateCursor(for: convert(window.mouseLocationOutsideOfEventStream, from: nil))
            }
        }
    }
    private var trackingArea: NSTrackingArea?
    /// Whether Shift is currently held, locking the drag to a 1:1 square.
    private var squareLock = false
    private var centerLock = AnnotationCenterLock()
    fileprivate var heldCenterKey: UInt16? { centerLock.heldKey(for: squareCenterLockShortcut) }
    fileprivate var annotationKeyboardWindow: (() -> NSWindow?)?
    var centerLockForPress: AnnotationCenterLock.Sampler = AnnotationCenterLock.sample
    /// Extra key that, with Shift, grows a create-drag from the click center.
    var squareCenterLockShortcut = SquareCenterLockShortcut.default
    /// Last pointer location during a drag, so a live Shift toggle can recompute.
    private var lastDragPoint: CGPoint = .zero

    init(
        frame: CGRect,
        selectionRect: CGRect,
        minSelectionSize: CGSize,
        activePreset: CapturePreset,
        presets: [CapturePreset.Choice] = [.freeform],
        activePresetChoice: CapturePreset.Choice? = nil
    ) {
        self.selectionRect = selectionRect.standardized
        self.minSelectionSize = minSelectionSize
        self.activePreset = activePreset
        let resolvedPresets = presets.isEmpty ? [.freeform] : presets
        self.presets = resolvedPresets
        self.activePresetChoice = activePresetChoice
            ?? resolvedPresets.first(where: { $0.preset == activePreset })
        super.init(frame: frame)
        setupLayers()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selection size")
        updateAccessibilityValue(postNotification: false)
        syncLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if passesThroughSelectionBody,
           !wantsMouseEvents(at: point) {
            return nil
        }

        return super.hitTest(point)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncLayers()
        window?.makeFirstResponder(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayers()
    }

    override func layout() {
        super.layout()
        syncLayers()
    }

    func setSelectionRect(_ selectionRect: CGRect) {
        if snapDrag != nil { cancelSelectionDrag() }
        self.selectionRect = selectionRect.standardized
    }

    private func updateAccessibilityValue(postNotification: Bool) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        setAccessibilityValue(CaptureDimensions.selectionWithPixels(selectionRect.size, scale: scale))
        if postNotification {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    func setActivePreset(_ preset: CapturePreset) {
        cancelSelectionDrag()
        activePreset = preset
        activePresetChoice = presets.first(where: { $0.preset == preset })
        syncLayers()
        window?.invalidateCursorRects(for: self)
    }

    func setActivePresetChoice(_ choice: CapturePreset.Choice) {
        cancelSelectionDrag()
        activePreset = choice.preset
        activePresetChoice = choice
        syncLayers()
        window?.invalidateCursorRects(for: self)
    }

    private func setupLayers() {
        wantsLayer = true
        guard let rootLayer = layer else { return }
        rootLayer.actions = Self.disabledLayerActions

        let dimColor = NSColor.black.withAlphaComponent(Self.backdropDimAlpha).cgColor
        dimBackdropContainerLayer.actions = Self.disabledLayerActions
        dimBackdropContainerLayer.masksToBounds = true
        for strip in dimStripLayers {
            strip.backgroundColor = dimColor
            strip.actions = Self.disabledLayerActions
            dimBackdropContainerLayer.addSublayer(strip)
        }
        rootLayer.addSublayer(dimBackdropContainerLayer)

        // Match CaptureOverlayView's selection border style (1pt subtle inner
        // white border + 1.5pt crisp white outer border with hollow dark glow)
        // so the mouse-up handoff from selection to All-in-One has zero border jump.
        innerBorderLayer.backgroundColor = nil
        innerBorderLayer.borderWidth = 1.0
        innerBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
        innerBorderLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(innerBorderLayer)

        outerBorderLayer.backgroundColor = nil
        outerBorderLayer.borderWidth = 1.5
        outerBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.90).cgColor
        outerBorderLayer.shadowColor = NSColor.black.cgColor
        outerBorderLayer.shadowOpacity = 0.5
        outerBorderLayer.shadowOffset = .zero
        outerBorderLayer.shadowRadius = 5.0
        outerBorderLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(outerBorderLayer)
        snapGuides.attach(to: rootLayer)

        dimensionPillLayer.fillColor = CapsoPalette.nsDarkHUDControlFill.cgColor
        dimensionPillLayer.strokeColor = CapsoPalette.nsDarkHUDRim.cgColor
        dimensionPillLayer.lineWidth = 0.5
        dimensionPillLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(dimensionPillLayer)

        dimensionTextLayer.alignmentMode = .center
        dimensionTextLayer.isWrapped = false
        dimensionTextLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(dimensionTextLayer)

        presetChipLayer.fillColor = CapsoPalette.nsDarkHUDControlFill.cgColor
        presetChipLayer.strokeColor = CapsoPalette.nsDarkHUDRim.cgColor
        presetChipLayer.lineWidth = 0.5
        presetChipLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(presetChipLayer)

        presetChipTextLayer.alignmentMode = .center
        presetChipTextLayer.isWrapped = false
        presetChipTextLayer.actions = Self.disabledLayerActions
        rootLayer.addSublayer(presetChipTextLayer)

        for handleLayer in handleLayers {
            handleLayer.bounds = Self.handleBounds
            handleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            handleLayer.path = Self.handleCirclePath
            handleLayer.fillColor = NSColor.white.cgColor
            handleLayer.strokeColor = NSColor.black.withAlphaComponent(0.65).cgColor
            handleLayer.lineWidth = 1
            handleLayer.shadowColor = NSColor.black.withAlphaComponent(0.55).cgColor
            handleLayer.shadowOpacity = 1
            handleLayer.shadowRadius = 4
            handleLayer.shadowOffset = .zero
            handleLayer.shadowPath = Self.handleCirclePath
            handleLayer.actions = Self.disabledLayerActions
            rootLayer.addSublayer(handleLayer)
        }
    }

    private func syncLayers() {
        guard let rootLayer = layer else { return }
        let rect = selectionRect.standardized
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        rootLayer.contentsScale = backingScale

        dimBackdropContainerLayer.frame = bounds
        dimBackdropContainerLayer.contentsScale = backingScale
        let clamped = rect.intersection(bounds)
        let stripRects: [CGRect]
        if clamped.isNull || clamped.width <= 0 || clamped.height <= 0 {
            stripRects = [bounds, .zero, .zero, .zero]
        } else {
            stripRects = [
                CGRect(x: bounds.minX, y: clamped.maxY, width: bounds.width, height: max(0, bounds.maxY - clamped.maxY)),
                CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, clamped.minY - bounds.minY)),
                CGRect(x: bounds.minX, y: clamped.minY, width: max(0, clamped.minX - bounds.minX), height: clamped.height),
                CGRect(x: clamped.maxX, y: clamped.minY, width: max(0, bounds.maxX - clamped.maxX), height: clamped.height)
            ]
        }
        for (strip, stripRect) in zip(dimStripLayers, stripRects) {
            if stripRect.width > 0 && stripRect.height > 0 {
                strip.isHidden = false
                if strip.frame != stripRect {
                    strip.frame = stripRect
                }
                if strip.contentsScale != backingScale {
                    strip.contentsScale = backingScale
                }
            } else {
                strip.isHidden = true
            }
        }

        let scale = max(backingScale, 1.0)
        if rect.width > 2 && rect.height > 2 {
            let innerInset = max(1.0 / scale, (0.5 * scale).rounded() / scale)
            innerBorderLayer.isHidden = false
            innerBorderLayer.frame = rect.insetBy(dx: innerInset, dy: innerInset)
            innerBorderLayer.contentsScale = scale
        } else {
            innerBorderLayer.isHidden = true
        }

        let borderWidth: CGFloat = 1.5
        let outerOutset = ((borderWidth / 2) * scale).rounded() / scale
        let outerFrame = rect.insetBy(dx: -outerOutset, dy: -outerOutset)
        let outerHidden = rect.width <= 0 || rect.height <= 0
        outerBorderLayer.isHidden = outerHidden
        outerBorderLayer.frame = outerFrame
        outerBorderLayer.contentsScale = scale
        if !outerHidden, cachedOuterShadowSize != outerFrame.size {
            cachedOuterShadowSize = outerFrame.size
            outerBorderLayer.shadowPath = CaptureOverlayView.hollowFrameShadowPath(
                for: CGRect(origin: .zero, size: outerFrame.size),
                borderWidth: borderWidth
            )
        }

        syncDimensionHUDLayers(selectionRect: rect, backingScale: backingScale)
        syncHandleLayers(rect: rect, backingScale: backingScale)
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea

        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        super.resetCursorRects()

        let rect = selectionRect.standardized
        guard rect.width > 0, rect.height > 0 else { return }

        if activePreset.isFixedSize {
            addCursorRect(rect, cursor: .openHand)
            return
        }

        // Match `hitTarget(at:)`: while annotating, the resize zones stay thin
        // inside the selection so they don't overlap the annotation area.
        let innerSlop = passesThroughSelectionBody ? annotationInnerHitSlop : hitSlop
        let outerSlop = passesThroughSelectionBody ? annotationOuterHitSlop : hitSlop
        let bandWidth = innerSlop + outerSlop
        let horizontalEdgeWidth = max(0, rect.width - innerSlop * 2)
        let verticalEdgeHeight = max(0, rect.height - innerSlop * 2)

        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topLeft
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.maxY - innerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.topRight
        )
        addCursorRect(
            CGRect(x: rect.maxX - innerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomRight
        )
        addCursorRect(
            CGRect(x: rect.minX - outerSlop, y: rect.minY - outerSlop, width: bandWidth, height: bandWidth),
            cursor: AllInOneResizeCursor.bottomLeft
        )

        if horizontalEdgeWidth > 0 {
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.maxY - innerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
            addCursorRect(
                CGRect(x: rect.minX + innerSlop, y: rect.minY - outerSlop, width: horizontalEdgeWidth, height: bandWidth),
                cursor: AllInOneResizeCursor.vertical
            )
        }

        if verticalEdgeHeight > 0 {
            addCursorRect(
                CGRect(x: rect.minX - outerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
            addCursorRect(
                CGRect(x: rect.maxX - innerSlop, y: rect.minY + innerSlop, width: bandWidth, height: verticalEdgeHeight),
                cursor: AllInOneResizeCursor.horizontal
            )
        }

        if !passesThroughSelectionBody || isSpaceHeld {
            let bodyRect = rect.insetBy(dx: innerSlop, dy: innerSlop)
            if bodyRect.width > 0, bodyRect.height > 0 {
                addCursorRect(bodyRect, cursor: .openHand)
            }
        }

        if !presetChipRect.isEmpty {
            addCursorRect(presetChipRect, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)

        let point = convert(event.locationInWindow, from: nil)
        if !presetChipRect.isEmpty, presetChipRect.contains(point) {
            showPresetMenu(at: CGPoint(x: presetChipRect.minX, y: presetChipRect.minY - 4))
            return
        }
        // Seed the pointer and Shift state before any early return (including
        // the fixed-size move path) so a Shift press that lands before the first
        // mouseDragged recomputes from this press point instead of `.zero` or the
        // previous drag's endpoint.
        cancelSelectionDrag()
        lastDragPoint = point
        let flags = dragModifiers(event)
        squareLock = flags.contains(.shift)
        optionHeld = flags.contains(.option)
        let previousKey = heldCenterKey
        centerLock.gesture = centerLockForPress(flags, squareCenterLockShortcut)
        if previousKey != heldCenterKey { observeCenterKeyWindow(annotationKeyboardWindow?() ?? window) }

        func beginSnap(_ operation: SelectionSnapDrag.Operation) {
            guard let field = snapSource?.field else { return }
            snapDrag = SelectionSnapDrag(
                field: field, operation: operation, start: point, timestamp: event.timestamp,
                minimumSize: minSelectionSize.width, initialRect: selectionRect
            )
        }

        if let fixedSize = activePreset.fixedPointSize {
            if hitTarget(at: point) != nil {
                beginSnap(.move)
                dragOperation = .move(startRect: selectionRect, startPoint: point)
                applyCursor(.closedHand)
                return
            }

            let rawFixedRect = CaptureSelectionGeometry.fixedSize(
                CGSize(width: fixedSize.width, height: fixedSize.height),
                centeredAt: point,
                in: bounds
            )
            let fixedRect = alignSelectionRect?(rawFixedRect) ?? rawFixedRect
            selectionRect = fixedRect
            dragOperation = .move(startRect: fixedRect, startPoint: point)
            onSelectionPreviewChanged?(selectionRect)
            applyCursor(.closedHand)
            return
        }

        switch hitTarget(at: point) {
        case .resize(let handle):
            beginSnap(.resize(handle))
            dragOperation = .resize(handle: handle, startRect: selectionRect)
            applyCursor(cursor(for: .resize(handle), at: point))
        case .move:
            beginSnap(.move)
            dragOperation = .move(startRect: selectionRect, startPoint: point)
            applyCursor(.closedHand)
        case nil:
            beginSnap(.create)
            dragOperation = .create(startPoint: point)
            applyCursor(.crosshair)
        }
    }

    private func dragModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        snapSource?.modifiers.effective(event.modifierFlags) ?? event.modifierFlags
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if point != lastDragPoint { hasDragMotion = true }
        lastDragPoint = point
        let flags = dragModifiers(event)
        squareLock = flags.contains(.shift)
        optionHeld = flags.contains(.option)
        updateSelectionForDrag(to: point, timestamp: event.timestamp)
    }

    override func flagsChanged(with event: NSEvent) {
        handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }

    /// Holding or releasing Shift mid-drag re-runs the current drag against the
    /// last pointer location so the square lock engages/releases live. Shared
    /// entry for the view's `flagsChanged` and the window's local flags monitor,
    /// so the toggle lands even when this view is not first responder.
    func handleFlagsChanged(_ event: NSEvent) {
        let flags = dragModifiers(event)
        let nextSquareLock = flags.contains(.shift)
        let option = flags.contains(.option)
        let shouldRecompute = nextSquareLock != squareLock
            || (snapDrag != nil && hasDragMotion && option != optionHeld)
        squareLock = nextSquareLock
        optionHeld = option
        if shouldRecompute {
            updateSelectionForDrag(to: lastDragPoint, timestamp: event.timestamp)
        }
    }

    /// Shared entry for key-down/up from the view and the window's local
    /// monitor. Returns `true` when the extra key was handled and should not
    /// propagate (so ⌘⇧C can still copy).
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        let previousKey = heldCenterKey
        let result = centerLock.handle(
            event,
            modifiers: dragModifiers(event),
            shortcut: squareCenterLockShortcut,
            isActiveDrag: isCreateDrag
        )
        if previousKey != heldCenterKey { observeCenterKeyWindow(event.window) }
        if result.shouldUpdateGeometry, case .create = dragOperation {
            updateSelectionForDrag(to: lastDragPoint, timestamp: event.timestamp)
        }
        return result.consumed
    }

    fileprivate var isCreateDrag: Bool {
        if case .create = dragOperation { return true }
        return false
    }

    private var isCenterLocked: Bool {
        squareLock && centerLock.gesture.isHeld
    }

    // The annotation panel owns keyboard focus while the selection panel tracks the mouse.
    private func observeCenterKeyWindow(_ owner: NSWindow?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard heldCenterKey != nil, let owner else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(centerLockWindowDidResignKey(_:)),
            name: NSWindow.didResignKeyNotification, object: owner
        )
    }

    private func resetCenterLock() {
        centerLock = AnnotationCenterLock()
        observeCenterKeyWindow(nil)
    }

    @objc private func centerLockWindowDidResignKey(_ notification: Notification) {
        resetCenterLock()
        if isCreateDrag, hasDragMotion, squareLock {
            updateSelectionForDrag(to: lastDragPoint, timestamp: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Applies the active drag operation for a pointer location, honoring the
    /// resolved aspect ratio (Shift locks to 1:1, otherwise the preset ratio).
    private func updateSelectionForDrag(to point: CGPoint, timestamp: TimeInterval) {
        let ratio = CaptureSelectionGeometry.selectionAspectRatio(
            presetRatio: activePreset.isFixedSize ? nil : activePreset.ratio,
            squareLock: squareLock
        )

        let rawRect: CGRect
        switch dragOperation {
        case .none:
            return
        case let .move(startRect, startPoint):
            rawRect = CaptureSelectionGeometry.move(
                startRect,
                by: CGVector(dx: point.x - startPoint.x, dy: point.y - startPoint.y),
                in: bounds
            )
        case let .resize(handle, startRect):
            if let ratio {
                rawRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio
                )
            } else {
                rawRect = CaptureSelectionGeometry.resize(
                    startRect,
                    handle: handle,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        case let .create(startPoint):
            if let ratio {
                rawRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize,
                    aspectRatio: ratio,
                    centered: isCenterLocked
                )
            } else {
                rawRect = CaptureSelectionGeometry.rect(
                    from: startPoint,
                    to: point,
                    in: bounds,
                    minSize: minSelectionSize
                )
            }
        }

        let align = alignSelectionRect ?? { $0 }
        let isMoving: Bool
        if case .move = dragOperation { isMoving = true } else { isMoving = false }
        let result = snapDrag?.update(
            rawRect: rawRect, pointer: point, timestamp: timestamp,
            bypassed: optionHeld || (!isMoving && ratio != nil) || snapSource?.ownsDragPoint(point, in: bounds) != true,
            align: align
        )
        let alignedRect = align(result?.rect ?? rawRect)
        if let result {
            snapGuides.show(result.guides, on: alignedRect, scale: window?.backingScaleFactor ?? 2)
        }
        guard alignedRect != selectionRect else { return }
        selectionRect = alignedRect
        onSelectionPreviewChanged?(selectionRect)
    }

    fileprivate func resetInteraction() {
        resetCenterLock()
        cancelSelectionDrag()
    }

    private func cancelSelectionDrag(keepingSample: Bool = false) {
        dragOperation = .none
        if !keepingSample, centerLock.gesture.isHeld {
            centerLock.gesture.reset()
            if heldCenterKey == nil { observeCenterKeyWindow(nil) }
        }
        hasDragMotion = false
        snapDrag = nil
        snapGuides.clear()
    }

    // A display change keeps the last preview, including its deferred highlighter OCR.
    func endSelectionDrag(at releasePoint: CGPoint? = nil) {
        if case .none = dragOperation { return }
        cancelSelectionDrag(keepingSample: releasePoint != nil)
        window?.invalidateCursorRects(for: self)
        updateAccessibilityValue(postNotification: true)
        onSelectionChanged?(selectionRect)
        updateCursor(for: releasePoint ?? lastDragPoint)
    }

    override func mouseUp(with event: NSEvent) {
        endSelectionDrag(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(for: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        setHoveringPresetChip(false)
        let shouldReset = lastAppliedCursor !== NSCursor.arrow
        lastAppliedCursor = nil
        if shouldReset {
            NSCursor.arrow.set()
        }
    }

    private func setHoveringPresetChip(_ hovering: Bool) {
        guard isHoveringPresetChip != hovering else { return }
        isHoveringPresetChip = hovering
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        presetChipLayer.fillColor = (hovering
            ? CapsoPalette.nsDarkHUDControlHoverFill
            : CapsoPalette.nsDarkHUDControlFill).cgColor
        CATransaction.commit()
    }

    private func showPresetMenu(at location: CGPoint) {
        let built = CapturePresetMenuBuilder.makeMenu(
            presets: presets,
            activeChoice: activePresetChoice,
            target: self,
            selectAction: #selector(presetMenuItemSelected(_:)),
            manageAction: #selector(openPresetSettings)
        )
        presetMenuMap = built.tagMap
        if let onPresetMenuWillOpen, !onPresetMenuWillOpen(built.menu, location) {
            return
        }
        built.menu.popUp(positioning: nil, at: location, in: self)
    }

    @objc private func presetMenuItemSelected(_ sender: NSMenuItem) {
        guard let preset = presetMenuMap[sender.tag] else { return }
        activePresetChoice = preset
        activePreset = preset.preset
        syncLayers()
        onPresetSelected?(preset)
    }

    @objc private func openPresetSettings() {
        onManagePresets?()
    }

    override func keyDown(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }

        onCancel?()
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    override func updateLayer() {
        syncLayers()
    }

    private func applyCursor(_ cursor: NSCursor) {
        guard cursor !== lastAppliedCursor else { return }
        lastAppliedCursor = cursor
        cursor.set()
    }

    private func updateCursor(for point: CGPoint) {
        let hoveringPreset = !presetChipRect.isEmpty && presetChipRect.contains(point)
        setHoveringPresetChip(hoveringPreset)
        if hoveringPreset {
            applyCursor(.pointingHand)
            return
        }

        guard wantsMouseEvents(at: point) else {
            lastAppliedCursor = nil
            return
        }

        if activePreset.isFixedSize {
            applyCursor(selectionRect.contains(point) ? .openHand : .arrow)
            return
        }

        applyCursor(cursor(for: hitTarget(at: point), at: point))
    }

    /// Hit test used by mouse handling, cursor feedback, and event pass-through.
    /// While annotating (`passesThroughSelectionBody`), the resize hot zone
    /// reaches only a few points inside the selection so near-edge drags can
    /// start an annotation; during initial selection the full `hitSlop` applies.
    private func hitTarget(at point: CGPoint) -> CaptureSelectionHitTarget? {
        if passesThroughSelectionBody {
            return CaptureSelectionGeometry.hitTarget(
                at: point,
                selectionRect: selectionRect,
                innerSlop: annotationInnerHitSlop,
                outerSlop: annotationOuterHitSlop
            )
        }
        return CaptureSelectionGeometry.hitTarget(
            at: point,
            selectionRect: selectionRect,
            hitSlop: hitSlop
        )
    }

    func wantsMouseEvents(at point: CGPoint) -> Bool {
        if !presetChipRect.isEmpty, presetChipRect.contains(point) {
            return true
        }
        guard passesThroughSelectionBody else { return true }
        // Keep capturing for the whole gesture once a drag starts: the window's
        // ignoresMouseEvents is re-evaluated on every event, so without this a
        // pointer that strays from the edge mid-resize (min-size clamping,
        // aspect ratio, fast movement) would flip the window to click-through
        // and the drag would lose its mouseUp.
        if case .none = dragOperation {} else { return true }

        switch hitTarget(at: point) {
        case .resize:
            return true
        case .move:
            return isSpaceHeld
        case nil:
            return true
        }
    }

    private func cursor(for target: CaptureSelectionHitTarget?, at point: CGPoint) -> NSCursor {
        switch target {
        case .move:
            return .openHand
        case .resize(.left), .resize(.right):
            return AllInOneResizeCursor.horizontal
        case .resize(.top), .resize(.bottom):
            return AllInOneResizeCursor.vertical
        case .resize(.topLeft):
            return AllInOneResizeCursor.topLeft
        case .resize(.topRight):
            return AllInOneResizeCursor.topRight
        case .resize(.bottomRight):
            return AllInOneResizeCursor.bottomRight
        case .resize(.bottomLeft):
            return AllInOneResizeCursor.bottomLeft
        case nil:
            return .arrow
        }
    }

    private func syncHandleLayers(rect: CGRect, backingScale: CGFloat) {
        let handles = CaptureSelectionChromeLayout.visibleHandles(
            for: rect.size,
            isFixedSize: activePreset.isFixedSize
        )
        for (index, handleLayer) in handleLayers.enumerated() {
            guard index < handles.count else {
                handleLayer.isHidden = true
                continue
            }
            let center = point(for: handles[index], in: rect)
            handleLayer.isHidden = false
            handleLayer.position = center
            if handleLayer.contentsScale != backingScale {
                handleLayer.contentsScale = backingScale
            }
        }
    }

    private func point(for handle: CaptureSelectionResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft:
            return CGPoint(x: rect.minX, y: rect.maxY)
        case .top:
            return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight:
            return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right:
            return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight:
            return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom:
            return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft:
            return CGPoint(x: rect.minX, y: rect.minY)
        case .left:
            return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func syncDimensionHUDLayers(selectionRect: CGRect, backingScale: CGFloat) {
        let text = CaptureDimensions.selectionWithPixels(selectionRect.size, scale: backingScale)
        let horizontalPadding: CGFloat = 8
        let verticalPadding: CGFloat = 5
        if text != cachedDimensionHUDText {
            let textSize = (text as NSString).size(withAttributes: dimensionHUDAttributes)
            cachedDimensionHUDText = text
            cachedDimensionHUDTextSize = textSize
            cachedDimensionHUDSize = CGSize(
                width: ceil(textSize.width + horizontalPadding * 2),
                height: max(26, ceil(textSize.height + verticalPadding * 2))
            )
            cachedDimensionHUDAttributedString = NSAttributedString(
                string: text,
                attributes: dimensionHUDAttributes
            )
            dimensionTextLayer.string = cachedDimensionHUDAttributedString
        }

        let presetLabel: String
        if activePreset == .freeform {
            presetLabel = String(localized: "Freeform")
        } else if let activePresetChoice {
            presetLabel = activePresetChoice.localizedDisplayName
        } else {
            presetLabel = activePreset.localizedDisplayName(isBuiltIn: true)
        }
        let presetTitle = "\(presetLabel) ▾"
        if presetTitle != cachedPresetChipTitle {
            let chipTextSize = (presetTitle as NSString).size(withAttributes: presetChipAttributes)
            cachedPresetChipTitle = presetTitle
            cachedPresetChipTextSize = chipTextSize
            cachedPresetChipSize = CGSize(
                width: ceil(chipTextSize.width + horizontalPadding * 2),
                height: max(26, ceil(chipTextSize.height + verticalPadding * 2))
            )
            cachedPresetChipAttributedString = NSAttributedString(
                string: presetTitle,
                attributes: presetChipAttributes
            )
            presetChipTextLayer.string = cachedPresetChipAttributedString
        }

        let textSize = cachedDimensionHUDTextSize
        let hudSize = cachedDimensionHUDSize
        let chipTextSize = cachedPresetChipTextSize
        let chipSize = cachedPresetChipSize

        let hudLayout = CaptureSelectionChromeLayout.selectionHUDLayout(
            selectionRect: selectionRect,
            dimensionSize: hudSize,
            presetChipSize: chipSize,
            in: bounds
        )
        let dimRect = hudLayout.dimensionRect
        let chipRect = hudLayout.presetChipRect ?? .zero
        presetChipRect = chipRect

        if cachedDimensionPillSize != hudSize {
            cachedDimensionPillSize = hudSize
            let pillBounds = CGRect(origin: .zero, size: hudSize)
            dimensionPillLayer.bounds = pillBounds
            dimensionPillLayer.path = CGPath(
                roundedRect: pillBounds,
                cornerWidth: 6,
                cornerHeight: 6,
                transform: nil
            )
        }
        dimensionPillLayer.position = CGPoint(x: dimRect.midX, y: dimRect.midY)
        if dimensionPillLayer.contentsScale != backingScale {
            dimensionPillLayer.contentsScale = backingScale
        }
        if dimensionTextLayer.contentsScale != backingScale {
            dimensionTextLayer.contentsScale = backingScale
        }
        dimensionTextLayer.frame = CGRect(
            x: dimRect.minX + horizontalPadding,
            y: dimRect.minY + floor((dimRect.height - textSize.height) / 2),
            width: ceil(textSize.width),
            height: ceil(textSize.height)
        )

        presetChipLayer.isHidden = chipRect.isEmpty
        presetChipTextLayer.isHidden = chipRect.isEmpty
        if !chipRect.isEmpty {
            if cachedPresetChipLayerSize != chipRect.size {
                cachedPresetChipLayerSize = chipRect.size
                let chipBounds = CGRect(origin: .zero, size: chipRect.size)
                presetChipLayer.bounds = chipBounds
                presetChipLayer.path = CGPath(
                    roundedRect: chipBounds,
                    cornerWidth: 6,
                    cornerHeight: 6,
                    transform: nil
                )
            }
            presetChipLayer.position = CGPoint(x: chipRect.midX, y: chipRect.midY)
            if presetChipLayer.contentsScale != backingScale {
                presetChipLayer.contentsScale = backingScale
            }
            if presetChipTextLayer.contentsScale != backingScale {
                presetChipTextLayer.contentsScale = backingScale
            }
            presetChipTextLayer.frame = CGRect(
                x: chipRect.minX + horizontalPadding,
                y: chipRect.minY + floor((chipRect.height - chipTextSize.height) / 2),
                width: ceil(chipTextSize.width),
                height: ceil(chipTextSize.height)
            )
        }
    }
}

@MainActor
private enum AllInOneResizeCursor {
    static let vertical = makeCursor(axis: CGVector(dx: 0, dy: 1))
    static let horizontal = makeCursor(axis: CGVector(dx: 1, dy: 0))
    static let topLeft = makeCursor(axis: CGVector(dx: -1, dy: 1))
    static let topRight = makeCursor(axis: CGVector(dx: 1, dy: 1))
    static let bottomRight = makeCursor(axis: CGVector(dx: 1, dy: -1))
    static let bottomLeft = makeCursor(axis: CGVector(dx: -1, dy: -1))

    private static func makeCursor(axis: CGVector) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()

        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: NSColor.black.withAlphaComponent(0.70),
            lineWidth: 2.8
        )
        drawCursorTriangles(
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            axis: axis,
            color: .white,
            lineWidth: 1.25
        )

        image.unlockFocus()
        return NSCursor(image: image, hotSpot: CGPoint(x: size.width / 2, y: size.height / 2))
    }

    private static func drawCursorTriangles(
        center: CGPoint,
        axis: CGVector,
        color: NSColor,
        lineWidth: CGFloat
    ) {
        let length = max(1, hypot(axis.dx, axis.dy))
        let ux = axis.dx / length
        let uy = axis.dy / length
        let px = -uy
        let py = ux
        let tipOffset: CGFloat = 6.2
        let baseOffset: CGFloat = 2.2
        let halfBase: CGFloat = 3.1
        let forward = CGPoint(x: center.x + ux * tipOffset, y: center.y + uy * tipOffset)
        let forwardBase = CGPoint(x: center.x + ux * baseOffset, y: center.y + uy * baseOffset)
        let backward = CGPoint(x: center.x - ux * tipOffset, y: center.y - uy * tipOffset)
        let backwardBase = CGPoint(x: center.x - ux * baseOffset, y: center.y - uy * baseOffset)

        color.setStroke()

        let path = NSBezierPath()
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth

        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x + px * halfBase, y: forwardBase.y + py * halfBase))
        path.move(to: forward)
        path.line(to: CGPoint(x: forwardBase.x - px * halfBase, y: forwardBase.y - py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x + px * halfBase, y: backwardBase.y + py * halfBase))
        path.move(to: backward)
        path.line(to: CGPoint(x: backwardBase.x - px * halfBase, y: backwardBase.y - py * halfBase))
        path.stroke()
    }
}
