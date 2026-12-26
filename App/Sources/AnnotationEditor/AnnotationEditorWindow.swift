// App/Sources/AnnotationEditor/AnnotationEditorWindow.swift
import AppKit
import Observation
import SwiftUI
import AnnotationKit
import SharedKit

extension NSWindow {
    /// Shared shortcut routing for annotation editor windows.
    /// Returns `true` when the event was handled.
    func handleAnnotationKeyEquivalent(_ event: NSEvent) -> Bool {
        if (self as? AnnotationEditorWindow)?.exportController.isInteractionLocked == true {
            return false
        }
        if event.isInjectedCopyShortcut {
            return true
        }
        return routeAnnotationClipboardShortcutToCanvas(event) || routeUndoShortcutToTextEditing(event)
    }

    /// Shared `sendEvent` pre-filter for annotation editor windows. Returns `true`
    /// when the event was consumed and should not be forwarded to `super.sendEvent`.
    func handleAnnotationSendEvent(_ event: NSEvent) -> Bool {
        if (self as? AnnotationEditorWindow)?.exportController.isInteractionLocked == true {
            return false
        }
        if event.isInjectedCopyShortcut {
            return true
        }
        return event.type == .keyDown && routeAnnotationClipboardShortcutToCanvas(event)
    }
}

/// Non-modal in-window close confirmation state for `AnnotationEditorWindow`.
@MainActor
@Observable
final class AnnotationEditorClosePromptState {
    var isShowingDiscardConfirmation = false
}

@MainActor
final class AnnotationEditorWindow: NSPanel, NSWindowDelegate {
    /// Internal (not private) so tests can assert on document state.
    let document: AnnotationDocument
    let outputState: AnnotationEditorOutputState
    /// Shared Container 3 (`3B`) studio session state owned jointly with `AnnotationEditorView`.
    let studioState: StudioSessionState
    private(set) lazy var autoRedactor = AutoRedactor(screen: { [weak self] in self?.screen })
    /// Centered frame for this capture, resolved deterministically from `StudioLayoutMetrics`.
    /// Re-applied on first `show()` because AppKit can still nudge `.titled` panels between
    /// init and presentation.
    private var preferredFrame: NSRect
    /// `visibleFrame` of the screen the editor was sized against.
    private let anchorVisibleFrame: NSRect
    private var hasAppliedPreferredFrame = false
    private var alphaValueBeforeDrag: CGFloat?
    private var onCloseCallback: (() -> Void)?
    /// Non-modal in-window discard confirmation banner state.
    let closePromptState = AnnotationEditorClosePromptState()
    /// Injectable IME composition hook for deterministic unit tests.
    var hasActiveMarkedTextProvider: (() -> Bool)?

    private static let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]

    /// Shared export/save lock controller passed to `AnnotationEditorView` so
    /// asynchronous post-render saves (e.g. Overwrite Original) can keep
    /// editing disabled until disk persistence completes.
    let exportController = AnnotationExportController()
    var savePanelPresentation = SavePanelPresentation.live

    private var canDeliver: Bool {
        onCloseCallback != nil && !exportController.isClosed && !exportController.isInteractionLocked
            && !autoRedactor.isRunning && !studioState.isTransformingImage
            && !closePromptState.isShowingDiscardConfirmation && !studioState.isShowingCropGuard
    }

    func beginExternalSave() {
        exportController.beginExternalSave()
        contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.isInteractionDisabled = exportController.isInteractionLocked
    }

    func endExternalSave() {
        exportController.endExternalSave()
        contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.isInteractionDisabled = exportController.isInteractionLocked
    }

    init(
        image: CGImage,
        initialDocument: AnnotationDocument? = nil,
        history: ScreenshotHistoryEditing? = nil,
        anchorScreen: NSScreen? = nil,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        captureDate: Date = Date(),
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        onSave: @escaping (_ image: CGImage, _ didSave: @escaping @MainActor (SavedScreenshotFile?) -> Void) -> Void,
        onCopy: @escaping (CGImage) -> Void,
        onPin: @escaping (CGImage, CGRect?) -> Void,
        beginOCR: ((NSScreen?) -> (CGImage) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.outputState = AnnotationEditorOutputState(original: history?.original)
        let initialEdits = history?.original?.edits
        let image = initialEdits?.sourceImage ?? image
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        self.document = initialEdits?.makeDocument() ?? initialDocument
            ?? AnnotationDocument(imageSize: CGSize(width: imgW, height: imgH))
        self.onCloseCallback = onClose

        // Prefer the screen where the capture originated (the one the user was
        // focused on). Falling back to NSScreen.main unconditionally would
        // always open the editor on the primary display, even when the capture
        // came from a secondary one.
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first!
        let visibleFrame = screen.visibleFrame
        let initialInspectorVisible = visibleFrame.width >= StudioLayoutMetrics.inspectorAutoCollapseThreshold
        let metrics = StudioLayoutMetrics(isInspectorVisible: initialInspectorVisible)
        let resolvedContentSize = AnnotationEditorWindowGeometry.studioContentSize(
            imagePixelSize: CGSize(width: imgW, height: imgH),
            backingScaleFactor: screen.backingScaleFactor,
            visibleSize: visibleFrame.size,
            metrics: metrics
        )
        let initialFrame = Self.centeredFrame(
            contentSize: resolvedContentSize,
            in: visibleFrame
        )
        self.anchorVisibleFrame = visibleFrame
        self.preferredFrame = initialFrame
        self.studioState = StudioSessionState(
            initialWindowWidth: resolvedContentSize.width,
            isInspectorVisible: resolvedContentSize.width >= StudioLayoutMetrics.inspectorAutoCollapseThreshold
        )

        super.init(
            contentRect: Self.contentRect(forFrameRect: initialFrame, styleMask: Self.style),
            styleMask: Self.style,
            backing: .buffered,
            defer: false
        )
        identifier = DockPresenceController.windowIdentifier

        // Lock Tier 2 Unified Dark Studio appearance (`.darkAqua` + flat `#26272B`).
        applyCapsoTier(.darkStudio)
        backgroundColor = CapsoPalette.nsStudioChrome

        self.title = String(localized: "Annotate")
        self.isReleasedWhenClosed = false
        // Use .normal level so the window stays visible when app loses focus
        self.level = .normal
        // Keep the panel visible when the app loses focus — without this,
        // clicking another app's window hides the annotation editor.
        self.hidesOnDeactivate = false
        // Ensure tooltip tracking and key-window behaviour work correctly.
        self.becomesKeyOnlyIfNeeded = false
        self.acceptsMouseMovedEvents = true
        // AppKit re-applies window restoration + may snap `.titled` panels
        // back to main display on multi-monitor setups, ignoring the
        // contentRect passed to init. Disable restoration so the frame we
        // compute is the one that sticks.
        self.isRestorable = false

        self.delegate = self

        let initialBeautify = outputState.beautify
        let previewContentPixelSize = initialBeautify.isEnabled
            ? CGSize(width: imgW + initialBeautify.outerInset * 2, height: imgH + initialBeautify.outerInset * 2)
            : CGSize(width: imgW, height: imgH)
        let effectiveInspectorW = studioState.isInspectorVisible ? StudioLayoutMetrics.inspectorWidth : 0
        let initialCanvasViewport = CGSize(
            width: max(resolvedContentSize.width - effectiveInspectorW, 1),
            height: max(resolvedContentSize.height - metrics.chromeHeight, 1)
        )
        let initialZoomScale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: previewContentPixelSize,
            availableViewportSize: initialCanvasViewport
        )

        let returnToCard: ((AnnotationEditorOutput) -> Void)?
        if let history, history.original != nil {
            returnToCard = { [weak self] output in
                guard let self, self.canDeliver else { return }
                history.commit(output, .quickAccess)
                self.close()
            }
        } else {
            returnToCard = nil
        }
        let view = AnnotationEditorView(
            sourceImage: image,
            document: document,
            autoRedactor: autoRedactor,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            captureDate: captureDate,
            pixelScale: pixelScale,
            screenshotOutput: screenshotOutput,
            screenshotFilenameTemplate: screenshotFilenameTemplate,
            exportController: exportController,
            closePromptState: closePromptState,
            studioState: studioState,
            initialZoomScale: initialZoomScale,
            outputState: outputState,
            onSave: { [weak self] rendered, isCurrent in
                guard let self, self.canDeliver else { return }
                onSave(rendered.image) { [weak self] file in
                    guard let self, self.canDeliver, isCurrent() else { return }
                    history?.commit(rendered, .delivered(file))
                    self.close()
                }
            },
            onSaveAs: { [weak self] rendered, isCurrent in
                guard let self, self.canDeliver, !SavePanelPresentation.isPresenting else { return }
                self.beginExternalSave()
                ScreenshotSavePanel.save(
                    rendered.image,
                    output: screenshotOutput,
                    pixelScale: pixelScale,
                    date: captureDate,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: screenshotFilenameTemplate,
                    presentation: self.savePanelPresentation
                ) { [weak self] file in
                    guard let self, self.exportController.isExternalSaveInProgress,
                          !self.exportController.isClosed else { return }
                    self.endExternalSave()
                    guard let file, self.canDeliver, isCurrent() else { return }
                    history?.commit(rendered, .delivered(file))
                    self.close()
                }
            },
            onCopy: { [weak self] rendered in
                guard let self, self.canDeliver else { return }
                onCopy(rendered.image)
                history?.commit(rendered, .delivered(nil))
                self.close()
            },
            onPin: { [weak self] rendered in
                guard let self, self.canDeliver else { return }
                onPin(rendered.image, self.frame)
                history?.commit(rendered, .delivered(nil))
                self.close()
            },
            onReturnToQuickAccess: returnToCard,
            beginOCR: beginOCR,
            onDragStarted: { [weak self] in
                MainActor.assumeIsolated {
                    self?.hideDuringExternalDrag()
                }
            },
            onDragEnded: { [weak self] in
                MainActor.assumeIsolated {
                    self?.showAfterExternalDrag()
                }
            },
            onCancel: { [weak self] in
                self?.requestClose()
            },
            onConfirmDiscard: { [weak self] in
                self?.discardAndClose()
            }
        )

        let hostingView = NSHostingView(rootView: view)
        // AppKit owns this panel's frame and minSize; disabling hostingView
        // sizingOptions prevents SwiftUI from overriding window bounds or
        // dragging the panel off-center on a subsequent layout pass.
        hostingView.sizingOptions = []
        self.contentView = hostingView
        resizeAndCenter(
            contentSize: resolvedContentSize,
            hostingView: hostingView
        )
    }

    /// Sizes and centers the window using deterministic `StudioLayoutMetrics`
    /// without constructing a throwaway toolbar view.
    private func resizeAndCenter(
        contentSize: CGSize,
        hostingView: NSHostingView<AnnotationEditorView>
    ) {
        contentMinSize = NSSize(
            width: min(StudioLayoutMetrics.minimumWindowWidth, contentSize.width),
            height: min(StudioLayoutMetrics.minimumWindowHeight, contentSize.height)
        )
        preferredFrame = Self.centeredFrame(contentSize: contentSize, in: anchorVisibleFrame)
        setFrame(preferredFrame, display: false)
        studioState.updateForWindowWidth(contentSize.width)
        hostingView.layoutSubtreeIfNeeded()
    }

    /// Converts a content-area size into a full window frame (titlebar chrome
    /// included) centered inside `visibleFrame`, so what ends up mid-screen is
    /// the window the user sees rather than just its content rect.
    private static func centeredFrame(contentSize: CGSize, in visibleFrame: NSRect) -> NSRect {
        let frameSize = frameRect(
            forContentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: style
        ).size
        return AnnotationEditorWindowGeometry.centeredFrame(size: frameSize, in: visibleFrame)
    }

    /// Closes if there's nothing to lose, otherwise gates through `StudioSessionState`
    /// dirty-crop guard or shows the non-modal in-window discard confirmation banner.
    /// Used by the Close action and the red titlebar button — never by Save/Copy/Pin,
    /// which call `close()` directly and should never prompt.
    func requestClose() {
        guard canCloseOrPromptDiscard() else { return }
        close()
    }

    func discardAndClose() {
        guard !exportController.isInteractionLocked else { return }
        close()
    }

    override func close() {
        // A direct close can cancel a render, but must not abandon a submitted write.
        guard onCloseCallback != nil, !exportController.isExternalSaveInProgress else { return }
        super.close()
    }

    private func canCloseOrPromptDiscard() -> Bool {
        guard onCloseCallback != nil, !exportController.isInteractionLocked else { return false }
        switch studioState.requestAction(.close) {
        case .blockedTransforming:
            return false
        case .promptDirtyCrop:
            makeFirstResponder(nil)
            return false
        case .proceedNow:
            break
        }
        if let canvas = contentView?.firstSubview(of: AnnotationCanvasNSView.self), canvas.isEditingText {
            guard !hasActiveMarkedText() else { return false }
            canvas.commitTextEditingIfNeeded()
        }
        guard outputState.hasUnsavedChanges(in: document) else {
            closePromptState.isShowingDiscardConfirmation = false
            return true
        }
        closePromptState.isShowingDiscardConfirmation = true
        makeFirstResponder(nil)
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        canCloseOrPromptDiscard()
    }

    func windowWillClose(_ notification: Notification) {
        guard let onCloseCallback else { return }
        self.onCloseCallback = nil
        exportController.invalidate()
        closePromptState.isShowingDiscardConfirmation = false
        studioState.clearCropDraftFlags()
        autoRedactor.cancel()
        onCloseCallback()
    }

    func windowDidResize(_ notification: Notification) {
        let width = contentLayoutRect.width
        if width > 0 {
            studioState.updateForWindowWidth(width)
        }
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let result = super.makeFirstResponder(responder)
        syncInspectorTextInputFocus()
        return result
    }

    func syncInspectorTextInputFocus() {
        let focused = StudioTextInputFocus.isInspectorTextInputFocused(in: self)
        if studioState.isInspectorTextInputFocused != focused {
            studioState.isInspectorTextInputFocused = focused
        }
    }

    private func hideDuringExternalDrag() {
        guard alphaValueBeforeDrag == nil else { return }
        alphaValueBeforeDrag = alphaValue
        alphaValue = 0
        ignoresMouseEvents = true
    }

    private func showAfterExternalDrag() {
        alphaValue = alphaValueBeforeDrag ?? 1
        alphaValueBeforeDrag = nil
        ignoresMouseEvents = false
    }

    func show() {
        // Re-apply the centered frame on first presentation only. Some AppKit
        // path repositions titled panels between init and ordering front, which
        // left the Annotate window off-center (issue #236). Doing this on every
        // `show()` would yank a window the user has since moved back to center.
        if !hasAppliedPreferredFrame {
            hasAppliedPreferredFrame = true
            setFrame(preferredFrame, display: false)
        }
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func hasActiveMarkedText() -> Bool {
        if let provider = hasActiveMarkedTextProvider {
            return provider()
        }
        return StudioTextInputFocus.hasActiveMarkedText(in: self)
    }

    /// Handles Escape at window priority so IME composition is respected, held
    /// key repeats never bleed across state transitions, and open confirmation /
    /// dirty-crop guard banners always dismiss before Crop or Annotation escape
    /// handlers run.
    private func handleEscapeKeyEventIfNeeded(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 53,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              attachedSheet == nil else {
            return false
        }
        if hasActiveMarkedText() {
            return false
        }
        if event.isARepeat {
            return true
        }
        if closePromptState.isShowingDiscardConfirmation {
            closePromptState.isShowingDiscardConfirmation = false
            return true
        }
        if studioState.isShowingCropGuard {
            studioState.cancelPendingCropGuard()
            return true
        }
        if StudioTextInputFocus.isInspectorTextInputFocused(in: self) {
            makeFirstResponder(nil)
            return true
        }
        // Cancel the canvas draft before SwiftUI's Escape shortcut can clear its selection.
        return (firstResponder as? AnnotationCanvasNSView)?.cancelRulerEditIfNeeded() == true
    }

    private func isAppNavigationKeyEquivalent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command else { return false }
        // Keep system app-level chords (⌘H hide, ⌘M minimize, ⌘Q quit) reachable while locked.
        return event.keyCode == 4 || event.keyCode == 46 || event.keyCode == 12
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        studioState.activeKeyEquivalentModifiers = event.modifierFlags
        defer { studioState.activeKeyEquivalentModifiers = nil }
        syncInspectorTextInputFocus()
        if handleEscapeKeyEventIfNeeded(event) {
            return true
        }
        if exportController.isInteractionLocked {
            return !isAppNavigationKeyEquivalent(event)
        }
        if closePromptState.isShowingDiscardConfirmation || studioState.isShowingCropGuard {
            return super.performKeyEquivalent(with: event)
        }
        if StudioTextInputFocus.isInspectorTextInputFocused(in: self) {
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // Never let Copy-and-Close hidden Return / ⌘C hijack an active inspector TextField.
            if mods.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
                return false
            }
            if mods == .command && event.keyCode == 8 {
                _ = NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
                return true
            }
        }
        return handleAnnotationKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown || event.type == .leftMouseDown {
            syncInspectorTextInputFocus()
        }
        if handleEscapeKeyEventIfNeeded(event) {
            return
        }
        if exportController.isInteractionLocked {
            if event.type == .keyDown || event.type == .keyUp {
                if isAppNavigationKeyEquivalent(event) {
                    super.sendEvent(event)
                }
                return
            }
            super.sendEvent(event)
            return
        }
        if !closePromptState.isShowingDiscardConfirmation,
           !studioState.isShowingCropGuard,
           handleAnnotationSendEvent(event) {
            return
        }
        super.sendEvent(event)
    }
}
