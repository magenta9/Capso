// App/Sources/AnnotationEditor/AnnotationEditorView.swift
import AppKit
import SwiftUI
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit

struct AnnotationEditorView: View {
    let document: AnnotationDocument
    let autoRedactor: AutoRedactor
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let captureDate: Date
    let pixelScale: CGFloat
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    typealias SaveAction = @MainActor (_ output: AnnotationEditorOutput, _ isCurrent: @escaping () -> Bool) -> Void
    let onSave: SaveAction
    let onSaveAs: SaveAction
    let onCopy: (AnnotationEditorOutput) -> Void
    let onPin: (AnnotationEditorOutput) -> Void
    let onReturnToQuickAccess: ((AnnotationEditorOutput) -> Void)?
    private let outputState: AnnotationEditorOutputState
    let beginOCR: ((NSScreen?) -> (CGImage) -> Void)?
    let onDragStarted: () -> Void
    let onDragEnded: () -> Void
    let onCancel: () -> Void
    var onConfirmDiscard: (() -> Void)? = nil
    let closePromptState: AnnotationEditorClosePromptState
    let studioState: StudioSessionState
    /// Internal test seam allowing tests to invoke `applyPreset(_:)` directly.
    var onRegisterPresetApplier: ((@escaping (AnnotationStylePreset) -> Void) -> Void)? = nil
    /// Internal test seam exposing the created session without retaining it.
    var onSessionCreated: ((AnnotationToolSession) -> Void)? = nil
    /// Internal test seam exposing the live crop draft state without retaining it.
    var onCropDraftCreated: ((StudioCropDraft) -> Void)? = nil

    private var sourceImage: CGImage { session.sourceImage }
    @State private var cachedDragFallbackImage: NSImage
    @State private var session: AnnotationToolSession
    @State private var cropDraft: StudioCropDraft

    init(
        sourceImage: CGImage,
        document: AnnotationDocument,
        autoRedactor: AutoRedactor,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        captureDate: Date,
        pixelScale: CGFloat = 1,
        screenshotOutput: ScreenshotOutputOptions,
        screenshotFilenameTemplate: String,
        exportController: AnnotationExportController? = nil,
        closePromptState: AnnotationEditorClosePromptState = AnnotationEditorClosePromptState(),
        studioState: StudioSessionState = StudioSessionState(),
        initialZoomScale: CGFloat? = nil,
        outputState: AnnotationEditorOutputState = .init(),
        onSave: @escaping SaveAction,
        onSaveAs: @escaping SaveAction,
        onCopy: @escaping (AnnotationEditorOutput) -> Void,
        onPin: @escaping (AnnotationEditorOutput) -> Void,
        onReturnToQuickAccess: ((AnnotationEditorOutput) -> Void)? = nil,
        beginOCR: ((NSScreen?) -> (CGImage) -> Void)? = nil,
        onDragStarted: @escaping () -> Void,
        onDragEnded: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onConfirmDiscard: (() -> Void)? = nil,
        onRegisterPresetApplier: ((@escaping (AnnotationStylePreset) -> Void) -> Void)? = nil,
        onSessionCreated: ((AnnotationToolSession) -> Void)? = nil,
        onCropDraftCreated: ((StudioCropDraft) -> Void)? = nil
    ) {
        self.document = document
        self.autoRedactor = autoRedactor
        self.sourceAppName = sourceAppName
        self.sourceWindowTitle = sourceWindowTitle
        self.captureDate = captureDate
        self.pixelScale = pixelScale
        self.screenshotOutput = screenshotOutput
        self.screenshotFilenameTemplate = screenshotFilenameTemplate
        self.closePromptState = closePromptState
        self.studioState = studioState
        self.onSave = onSave
        self.onSaveAs = onSaveAs
        self.onCopy = onCopy
        self.onPin = onPin
        self.onReturnToQuickAccess = onReturnToQuickAccess
        self.beginOCR = beginOCR
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onCancel = onCancel
        self.onConfirmDiscard = onConfirmDiscard
        self.onRegisterPresetApplier = onRegisterPresetApplier
        self.onSessionCreated = onSessionCreated
        self.onCropDraftCreated = onCropDraftCreated
        self._cachedDragFallbackImage = State(
            initialValue: NSImage(size: NSSize(width: 1, height: 1))
        )
        self.outputState = outputState
        let seededZoom = initialZoomScale ?? Self.defaultInitialZoomScale(
            imageSize: CGSize(width: sourceImage.width, height: sourceImage.height),
            cropRect: document.cropRect,
            beautifySettings: outputState.beautify,
            isInspectorVisible: studioState.isInspectorVisible
        )
        let toolSession = AnnotationToolSession(document: document, sourceImage: sourceImage)
        toolSession.zoomScale = seededZoom
        self._session = State(initialValue: toolSession)
        self._cropDraft = State(initialValue: StudioCropDraft(
            sourceImage: sourceImage,
            initialCropRect: document.cropRect,
            initialOutputSize: outputState.outputSize,
            canTransformImage: document.objects.isEmpty
        ))
        let export = exportController ?? AnnotationExportController()
        self._exportController = State(initialValue: export)
        self._dragController = State(initialValue: AnnotationDragController(
            editRevision: { toolSession.editRevision },
            canDrag: {
                !toolSession.isEditingText && !autoRedactor.isRunning && !studioState.isCropMode
                    && !export.isInteractionLocked && !export.isClosed
                    && !closePromptState.isShowingDiscardConfirmation && !studioState.isShowingCropGuard
            }
        ))
        self._zoomScale = State(initialValue: seededZoom)
        self._cropZoomScale = State(initialValue: seededZoom)
    }

    private static func defaultInitialZoomScale(
        imageSize: CGSize,
        cropRect: CGRect?,
        beautifySettings: BeautifySettings,
        isInspectorVisible: Bool
    ) -> CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let backingScale = screen?.backingScaleFactor ?? 2
        let visibleSize = screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let metrics = StudioLayoutMetrics(isInspectorVisible: isInspectorVisible)
        let contentSize = AnnotationEditorWindowGeometry.studioContentSize(
            imagePixelSize: imageSize,
            backingScaleFactor: backingScale,
            visibleSize: visibleSize,
            metrics: metrics
        )
        let effectiveSize = cropRect?.size ?? imageSize
        let previewPixelSize = beautifySettings.isEnabled
            ? CGSize(
                width: effectiveSize.width + beautifySettings.outerInset * 2,
                height: effectiveSize.height + beautifySettings.outerInset * 2
            )
            : effectiveSize
        return AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: previewPixelSize,
            availableViewportSize: CGSize(
                width: max(contentSize.width - metrics.inspectorWidth, 1),
                height: max(contentSize.height - metrics.chromeHeight, 1)
            )
        )
    }

    private var beautifySettings: BeautifySettings { outputState.beautify }
    @State private var beautifyPersistence = BeautifyStylePersistenceDebouncer()
    @State private var zoomScale: CGFloat
    @State private var cropZoomScale: CGFloat
    @State private var canvasViewportSize: CGSize = .zero
    @State private var cropViewportSize: CGSize = .zero
    private var outputSize: CGSize? {
        get { outputState.outputSize }
        nonmutating set { outputState.outputSize = newValue }
    }
    @State private var dragController: AnnotationDragController
    @State private var liquidGlassBackdropCache: LiquidGlassBackdropCache?
    @State private var exportController: AnnotationExportController

    @State private var autoBalanceCache = AutoBalanceCache()

    /// Remembers the last border scan so the pixels are read once per image and crop, not per frame.
    @MainActor
    private final class AutoBalanceCache {
        private var image: CGImage?
        private var crop: CGRect?
        private var result: CGRect?

        /// The balanced crop of `image` (within `crop`, if any), in image coordinates.
        func rect(for image: CGImage, crop: CGRect?) -> CGRect? {
            if image === self.image, crop == self.crop { return result }
            self.image = image
            self.crop = crop
            let visible = crop.flatMap { image.cropping(to: $0) } ?? image
            result = ImageAutoBalancer.balancedCropRect(in: visible)?
                .offsetBy(dx: crop?.minX ?? 0, dy: crop?.minY ?? 0)
            return result
        }
    }

    private struct LiquidGlassBackdropCache {
        let sourceImage: CGImage
        let cropRect: CGRect?
        let backdrop: CGImage
    }

    private struct LiquidGlassPreviewTaskID: Equatable {
        let isNeeded: Bool
        let sourceImageID: ObjectIdentifier
        let cropRect: CGRect?
    }

    struct RenderSnapshot: Sendable {
        let sourceImage: CGImage
        let objects: [any AnnotationObject]
        let cropRect: CGRect?
        let beautifySettings: BeautifySettings
        let precomputedBalanceRect: CGRect?
        let outputSize: CGSize?

        private var sourceSize: CGSize { CGSize(width: sourceImage.width, height: sourceImage.height) }

        private var pixelCrop: CGRect? {
            cropRect.flatMap { AnnotationRenderer.pixelCropRect($0, imageSize: sourceSize) }
        }

        private var canResizeSourceDirectly: Bool {
            guard objects.isEmpty, let outputSize else { return false }
            let size = pixelCrop?.size ?? sourceSize
            return outputSize.width.rounded() < size.width || outputSize.height.rounded() < size.height
        }

        func fitsBitmapBudget(_ budget: UInt64 = BeautifyRenderPlan.workingMemory) -> Bool {
            if let outputSize, !BeautifyRenderPlan.fitsBitmapBudget(outputSize, budget: budget) { return false }
            if canResizeSourceDirectly { return true }
            let annotationSize: CGSize
            if cropRect != nil {
                annotationSize = pixelCrop?.size ?? sourceSize
            } else {
                annotationSize = AnnotationRenderer.canvasRect(imageSize: sourceSize, objects: objects).size
            }
            // A resized export can have a much larger logical frame than its bitmap.
            if outputSize != nil { return BeautifyRenderPlan.fitsBitmapBudget(annotationSize, budget: budget) }
            return BeautifyRenderPlan.fitsNaturalOutput(
                contentSize: annotationSize, settings: beautifySettings, balanceRect: precomputedBalanceRect, budget: budget
            )
        }

        func renderContent() -> CGImage? {
            if canResizeSourceDirectly {
                guard let pixelCrop else { return sourceImage }
                return sourceImage.cropping(to: pixelCrop)
            }
            // Resolve redactions, loupes and fine strokes before a backdrop or resize samples them.
            return AnnotationRenderer.render(
                sourceImage: sourceImage, objects: objects, cropRect: cropRect, expandsCanvas: true
            )
        }
    }

    private struct EditorExportExtra: Equatable {
        let cropRect: CGRect?
        let beautifySettings: BeautifySettings
        let outputSize: CGSize?
    }

    /// The image, grown to hold annotations drawn past its edges. A crop turns growing off.
    private var canvasRect: CGRect {
        _ = session.editRevision
        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        guard document.cropRect == nil else { return CGRect(origin: .zero, size: imageSize) }
        return AnnotationRenderer.canvasRect(imageSize: imageSize, objects: document.objects)
    }

    /// The committed crop in whole pixels, as the export applies it.
    private var pixelCropRect: CGRect? {
        document.cropRect.flatMap {
            AnnotationRenderer.pixelCropRect($0, imageSize: CGSize(width: sourceImage.width, height: sourceImage.height))
        }
    }

    /// What a plain export covers, before Auto Balance.
    private func exportRect(for resolvedCanvasRect: CGRect) -> CGRect {
        pixelCropRect ?? resolvedCanvasRect
    }

    /// The Auto Balance crop, grown to keep annotations. Nil when off or nothing needs trimming.
    private func autoBalanceRect(for resolvedExportRect: CGRect) -> CGRect? {
        guard beautifySettings.isEnabled, beautifySettings.autoBalance,
              let balanced = autoBalanceCache.rect(for: sourceImage, crop: pixelCropRect) else { return nil }
        return ImageAutoBalancer.expand(balanced, toInclude: document.objects, within: resolvedExportRect)
    }

    /// Region shown after the committed crop and Auto Balance, in image coordinates.
    private func visibleRect(for resolvedCanvasRect: CGRect) -> CGRect {
        let resolvedExportRect = exportRect(for: resolvedCanvasRect)
        return autoBalanceRect(for: resolvedExportRect) ?? resolvedExportRect
    }

    private func previewLayout(for resolvedVisibleRect: CGRect) -> BeautifyLayout {
        let size = resolvedVisibleRect.size
        return beautifySettings.isEnabled
            ? BeautifyLayout.compute(contentSize: size, settings: beautifySettings)
            : BeautifyLayout(canvasSize: size, imageRect: CGRect(origin: .zero, size: size))
    }

    private var previewContentSize: CGSize {
        previewLayout(for: visibleRect(for: canvasRect)).canvasSize
    }

    private var liquidGlassCropRect: CGRect? {
        let resolvedCanvasRect = canvasRect
        let resolvedVisible = visibleRect(for: resolvedCanvasRect)
        let fullImageRect = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        return resolvedVisible == fullImageRect ? document.cropRect : resolvedVisible
    }

    private var liquidGlassPreviewTaskID: LiquidGlassPreviewTaskID {
        LiquidGlassPreviewTaskID(
            isNeeded: beautifySettings.isEnabled && beautifySettings.backgroundStyle == .liquidGlass,
            sourceImageID: ObjectIdentifier(sourceImage),
            cropRect: liquidGlassCropRect
        )
    }

    private var activeLiquidGlassBackdrop: CGImage? {
        guard let cached = liquidGlassBackdropCache,
              cached.sourceImage === sourceImage,
              cached.cropRect == liquidGlassCropRect else {
            return nil
        }
        return cached.backdrop
    }

    /// Live preview of the Beautify background. Solid and gradient just fill a Rect.
    /// For liquid glass, renders a static frosted texture pre-generated off the
    /// main thread via SharedKit's downsampled `FrostedBackdropRenderer` and
    /// cached per source image / crop, avoiding live full-res SwiftUI blur.
    @ViewBuilder
    private var beautifyBackground: some View {
        switch beautifySettings.backgroundStyle {
        case .solid:
            Rectangle()
                .fill(beautifySettings.backgroundColor)
        case .gradient:
            Rectangle()
                .fill(beautifySettings.gradientPreset.linearGradient)
        case .liquidGlass:
            ZStack {
                Color(white: 0.1)
                if let backdrop = activeLiquidGlassBackdrop {
                    Image(decorative: backdrop, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                }
                Color.white.opacity(0.03)
            }
            .clipped()
        case .none:
            Color.clear
        }
    }

    private var isEditorLocked: Bool {
        exportController.isInteractionLocked
            || closePromptState.isShowingDiscardConfirmation
            || studioState.isShowingCropGuard
    }

    var body: some View {
        @Bindable var bindableSession = session
        return VStack(spacing: 0) {
            toolbar(areActionShortcutsEnabled: !isEditorLocked && !autoRedactor.isRunning)
                .disabled(isEditorLocked || autoRedactor.isRunning)

            if closePromptState.isShowingDiscardConfirmation {
                discardConfirmationBanner
            }

            if studioState.isShowingCropGuard {
                dirtyCropGuardBanner
            }

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if studioState.isCropMode {
                        cropCanvasArea
                            .allowsHitTesting(!isEditorLocked)
                    } else {
                        canvasArea
                            .allowsHitTesting(!isEditorLocked)
                    }
                    zoomBar
                        .disabled(isEditorLocked)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if studioState.isInspectorVisible {
                    AnnotationInspectorView(
                        mode: studioState.mode,
                        session: session,
                        cropDraft: cropDraft,
                        beautifySettings: beautifySettingsBinding,
                        isAutoRedacting: autoRedactor.isRunning,
                        onAutoRedact: autoRedact,
                        onApplyCrop: applyCropFromInspector,
                        onRevertCrop: { cropDraft.revertToOriginal() },
                        isDisabled: isEditorLocked
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(CapsoPalette.studioCanvas)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        studioState.updateForWindowWidth(geo.size.width)
                    }
                    .onChange(of: geo.size.width) { _, newWidth in
                        studioState.updateForWindowWidth(newWidth)
                    }
            }
        )
        .annotationToolShortcuts(
            currentTool: $bindableSession.currentTool,
            isEnabled: studioState.mode == .annotate
                && !session.isEditingText
                && !studioState.isInspectorTextInputFocused
                && !isEditorLocked
        )
        .background {
            if !isEditorLocked && !studioState.isInspectorTextInputFocused {
                AnnotationEscapeKeyHandler {
                    guard !StudioTextInputFocus.isInspectorTextInputFocused(),
                          !StudioTextInputFocus.hasActiveMarkedText() else { return }
                    if studioState.isCropMode {
                        selectMode(.annotate)
                    } else {
                        session.handleEscape(isCropMode: false, onIdle: requestReturnToQuickAccess)
                    }
                }
            }
        }
        .overlay(saveAsKeyHandler)
        .background(
            AnnotationWindowAccessor { window in
                exportController.attachWindow(window)
            }
        )
        .environment(\.colorScheme, .dark)
        .task(id: liquidGlassPreviewTaskID) {
            await refreshLiquidGlassBackdropIfNeeded()
        }
        .task(id: ObjectIdentifier(sourceImage)) {
            if !studioState.isCropMode, cropDraft.sourceImage !== sourceImage {
                resetCropDraft()
            }
            if let backdrop = liquidGlassBackdropCache, backdrop.sourceImage !== sourceImage {
                liquidGlassBackdropCache = nil
            }
            await refreshDragFallbackThumbnail(for: sourceImage)
        }
        .onAppear {
            exportController.markActive()
            dragController.markActive()
            session.zoomScale = zoomScale
            session.ocrLoader.markActive()
            onSessionCreated?(session)
            onCropDraftCreated?(cropDraft)
            studioState.preparePendingCropDrafts = { [weak studioState, weak cropDraft] in
                guard let cropDraft, cropDraft.hasPendingCropDimensionDraft else { return }
                cropDraft.commitPendingDimensionDrafts()
                studioState?.syncCropDraftState(
                    hasUncommittedChanges: cropDraft.hasUncommittedChanges,
                    isTransformingImage: cropDraft.isTransformingImage
                )
            }
            onRegisterPresetApplier? { [weak session] in session?.applyPreset($0) }
        }
        .onChange(of: cropDraft.rotateTransformRevision) { _, _ in
            if cropViewportSize.width > 0, cropViewportSize.height > 0 {
                fitCropToWindow(available: cropViewportSize)
            }
        }
        .onChange(of: zoomScale) { _, newZoom in
            session.zoomScale = newZoom
        }
        .onChange(of: session.editRevision) { _, _ in
            cropDraft.canTransformImage = document.objects.isEmpty
            dragController.synchronizeEdits()
        }
        .onChange(of: session.isEditingText) { _, isEditing in
            if !isEditing {
                invalidateDragCache()
            }
        }
        .onChange(of: cropDraft.hasUncommittedChanges) { _, isDirty in
            if studioState.isCropMode {
                studioState.syncCropDraftState(
                    hasUncommittedChanges: isDirty,
                    isTransformingImage: cropDraft.isTransformingImage
                )
            }
        }
        .onChange(of: cropDraft.isTransformingImage) { _, isTransforming in
            if studioState.isCropMode {
                studioState.syncCropDraftState(
                    hasUncommittedChanges: cropDraft.hasUncommittedChanges,
                    isTransformingImage: isTransforming
                )
            }
        }
        .onChange(of: closePromptState.isShowingDiscardConfirmation) { _, isShowing in
            if isShowing {
                exportController.hostWindow?.makeFirstResponder(nil)
            }
        }
        .onChange(of: studioState.pendingCropGuardAction) { _, pending in
            if pending != nil {
                exportController.hostWindow?.makeFirstResponder(nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if exportController.handleWindowWillClose(notification.object as? NSWindow) {
                cropDraft.cancelPendingTransform()
                flushPendingBeautifyChanges()
                session.stopObservingDefaults()
                session.ocrLoader.cancel()
                dragController.close()
            }
        }
        .onDisappear {
            cropDraft.cancelPendingTransform()
            exportController.cancel()
            session.handleDisappear()
            flushPendingBeautifyChanges()
            dragController.close()
        }
    }

    private var saveAsKeyHandler: some View {
        Group {
            if !isEditorLocked && !studioState.isTransformingImage && !autoRedactor.isRunning {
                Button {
                    let mods = studioState.activeKeyEquivalentModifiers
                        ?? NSApp.currentEvent?.modifierFlags
                        ?? NSEvent.modifierFlags
                    if mods.contains(.shift) {
                        saveAs()
                    } else {
                        save()
                    }
                } label: {
                    EmptyView()
                }
                .buttonStyle(.plain)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
        }
    }

    // MARK: - Banners

    private var discardConfirmationBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(CapsoPalette.darkWarning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Discard your edits?")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Your annotations haven't been saved and will be lost.")
                    .font(.system(size: 12))
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
            Spacer(minLength: 8)
            Button {
                closePromptState.isShowingDiscardConfirmation = false
            } label: {
                Text("Keep Editing")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep Editing")
            .keyboardShortcut(.cancelAction)

            Button(role: .destructive) {
                closePromptState.isShowingDiscardConfirmation = false
                if let onConfirmDiscard {
                    onConfirmDiscard()
                } else {
                    onCancel()
                }
            } label: {
                Text("Discard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(CapsoPalette.destructiveRed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard")
            .keyboardShortcut(.delete, modifiers: .command)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(CapsoPalette.studioChrome)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(height: 1)
        }
        .environment(\.colorScheme, .dark)
    }

    private var dirtyCropGuardBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(CapsoPalette.darkWarning)
            VStack(alignment: .leading, spacing: 2) {
                Text("You have unapplied crop changes.")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Apply or discard your crop changes before continuing.")
                    .font(.system(size: 12))
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
            Spacer(minLength: 8)
            Button {
                studioState.cancelPendingCropGuard()
            } label: {
                Text("Cancel")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel")
            .keyboardShortcut(.cancelAction)

            Button(role: .destructive) {
                resolveDirtyCropGuard(apply: false)
            } label: {
                Text("Discard Crop")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(CapsoPalette.destructiveRed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard Crop")

            Button {
                resolveDirtyCropGuard(apply: true)
            } label: {
                Text("Apply Crop")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(CapsoPalette.darkAccent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Apply Crop")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(CapsoPalette.studioChrome)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(height: 1)
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Topbar

    private func toolbar(areActionShortcutsEnabled: Bool = true) -> some View {
        @Bindable var bindableSession = session
        _ = session.editRevision
        let ocrAction: (() -> Void)? = beginOCR != nil ? { requestOCR() } : nil
        let returnAction: (() -> Void)? = onReturnToQuickAccess != nil ? { requestReturnToQuickAccess() } : nil
        return AnnotationToolbar(
            mode: studioState.mode,
            onSelectMode: { selectMode($0) },
            currentTool: $bindableSession.currentTool,
            isInspectorVisible: studioState.isInspectorVisible,
            onToggleInspector: { studioState.toggleInspector() },
            availableWidth: studioState.windowWidth,
            isEditingText: session.isEditingText,
            isInspectorTextInputFocused: studioState.isInspectorTextInputFocused,
            canUndo: studioState.isCropMode ? cropDraft.canUndo : document.canUndo,
            canRedo: studioState.isCropMode ? cropDraft.canRedo : document.canRedo,
            onUndo: {
                if studioState.isCropMode {
                    cropDraft.undo()
                } else {
                    session.undo()
                }
            },
            onRedo: {
                if studioState.isCropMode {
                    cropDraft.redo()
                } else {
                    session.redo()
                }
            },
            onSave: { save() },
            onSaveAs: { saveAs() },
            onCopy: { copy() },
            onPin: { pin() },
            onReturnToQuickAccess: returnAction,
            onOCR: ocrAction,
            dragThumbnail: dragFallbackImage,
            dragController: dragController,
            onPrepareDrag: prepareDragIfNeeded,
            onDragStarted: handleDragStarted,
            onDragEnded: handleDragEnded,
            isDragDisabled: !dragController.canDrag(),
            isTransformingImage: studioState.isTransformingImage,
            areActionShortcutsEnabled: areActionShortcutsEnabled
        )
    }

    // MARK: - Canvases

    private var cropCanvasArea: some View {
        @Bindable var draft = cropDraft
        let imageSize = draft.imageSize
        return GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                ZStack {
                    Image(decorative: draft.displayImage, scale: 1.0)
                        .resizable()
                        .frame(
                            width: imageSize.width * cropZoomScale,
                            height: imageSize.height * cropZoomScale
                        )
                    CropAreaView(
                        cropRect: $draft.cropRect,
                        imageSize: imageSize,
                        zoomScale: cropZoomScale,
                        aspectRatio: draft.activeAspectRatio,
                        snapEnabled: draft.snapEnabled,
                        isInteractionDisabled: draft.isTransformingImage || isEditorLocked,
                        onDragEnded: { oldRect in
                            guard !draft.isTransformingImage else { return }
                            draft.pushHistory(rect: oldRect, preset: draft.preset)
                        },
                        onCommit: applyCropFromInspector,
                        onCancel: { selectMode(.annotate) }
                    )
                    .allowsHitTesting(!draft.isTransformingImage && !isEditorLocked)
                    .frame(
                        width: imageSize.width * cropZoomScale,
                        height: imageSize.height * cropZoomScale
                    )
                }
                .frame(
                    width: imageSize.width * cropZoomScale,
                    height: imageSize.height * cropZoomScale
                )
                .frame(
                    minWidth: geo.size.width,
                    minHeight: geo.size.height,
                    alignment: .center
                )
            }
            .background(CapsoPalette.studioCanvas)
            .onAppear {
                cropViewportSize = geo.size
                fitCropToWindow(available: geo.size)
            }
            .onChange(of: geo.size) { _, newSize in
                cropViewportSize = newSize
                fitCropToWindow(available: newSize)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: ["r"]) { press in
            guard !StudioTextInputFocus.isTextInputFocused(),
                  !studioState.isInspectorTextInputFocused else { return .ignored }
            guard !cropDraft.isTransformingImage else { return .handled }
            cropDraft.cyclePreset(forward: !press.modifiers.contains(.shift))
            return .handled
        }
        .onKeyPress(keys: ["1", "2", "3", "4", "5", "6"]) { press in
            guard !StudioTextInputFocus.isTextInputFocused(),
                  !studioState.isInspectorTextInputFocused else { return .ignored }
            guard !cropDraft.isTransformingImage else { return .handled }
            cropDraft.selectPreset(byDigit: press.characters)
            return .handled
        }
        .onKeyPress(keys: ["z"]) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            guard !StudioTextInputFocus.isTextInputFocused(),
                  !studioState.isInspectorTextInputFocused else { return .ignored }
            guard !cropDraft.isTransformingImage else { return .handled }
            if press.modifiers.contains(.shift) {
                cropDraft.redo()
            } else {
                cropDraft.undo()
            }
            return .handled
        }
    }

    private var canvasArea: some View {
        let resolvedCanvasRect = canvasRect
        let resolvedVisibleRect = visibleRect(for: resolvedCanvasRect)
        let resolvedLayout = previewLayout(for: resolvedVisibleRect)
        let scaledPreviewSize = CGSize(
            width: resolvedLayout.canvasSize.width * zoomScale,
            height: resolvedLayout.canvasSize.height * zoomScale
        )
        return GeometryReader { geo in
            ZoomableScrollContainer(
                zoomScale: $zoomScale,
                contentSize: scaledPreviewSize,
                canvasOrigin: resolvedCanvasRect.origin
            ) {
                previewCanvas(
                    resolvedCanvasRect: resolvedCanvasRect,
                    resolvedVisibleRect: resolvedVisibleRect,
                    resolvedLayout: resolvedLayout,
                    scaledPreviewSize: scaledPreviewSize
                )
            }
            .background(CapsoPalette.studioCanvas)
            .onAppear {
                canvasViewportSize = geo.size
                fitToWindow(availableSize: geo.size)
                session.handleAppear()
            }
            .onChange(of: geo.size) { _, newSize in
                canvasViewportSize = newSize
            }
        }
    }

    private func previewCanvas(
        resolvedCanvasRect: CGRect,
        resolvedVisibleRect: CGRect,
        resolvedLayout: BeautifyLayout,
        scaledPreviewSize: CGSize
    ) -> some View {
        let imageOrigin = resolvedLayout.imageRect.origin
        return ZStack(alignment: .topLeading) {
            if beautifySettings.isEnabled {
                beautifyBackground
                    .frame(width: scaledPreviewSize.width, height: scaledPreviewSize.height)
                    .clipped()
            }

            annotationCanvas(
                resolvedCanvasRect: resolvedCanvasRect,
                resolvedVisibleRect: resolvedVisibleRect
            )
            .offset(x: imageOrigin.x * zoomScale, y: imageOrigin.y * zoomScale)
        }
        .frame(width: scaledPreviewSize.width, height: scaledPreviewSize.height, alignment: .topLeading)
    }

    private func annotationCanvas(
        resolvedCanvasRect: CGRect,
        resolvedVisibleRect: CGRect
    ) -> some View {
        let cropOffsetX = (resolvedCanvasRect.minX - resolvedVisibleRect.minX) * zoomScale
        let cropOffsetY = (resolvedCanvasRect.minY - resolvedVisibleRect.minY) * zoomScale
        return AnnotationCanvasView(
            session: session,
            sourceImage: sourceImage,
            imagePixelScale: pixelScale,
            zoomScale: zoomScale,
            canvasOrigin: resolvedCanvasRect.origin,
            isInteractionDisabled: exportController.isInteractionLocked
        )
        .frame(width: resolvedCanvasRect.width * zoomScale, height: resolvedCanvasRect.height * zoomScale)
        .offset(x: cropOffsetX, y: cropOffsetY)
        .frame(
            width: resolvedVisibleRect.width * zoomScale,
            height: resolvedVisibleRect.height * zoomScale,
            alignment: .topLeading
        )
        .clipped()
        .modifier(BeautifyCanvasDecorationModifier(
            isEnabled: beautifySettings.isEnabled,
            cornerRadius: canvasCornerRadius,
            shadowRadius: beautifySettings.isEnabled ? beautifySettings.clampedShadowRadius : 0,
            zoomScale: zoomScale
        ))
    }

    // MARK: - Bottom 28pt Dark Zoom Bar

    private var zoomBar: some View {
        let activeZoom = studioState.isCropMode ? cropZoomScale : zoomScale
        return HStack(spacing: 8) {
            Button(action: zoomOut) {
                Image(systemName: "minus.magnifyingglass")
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("-", modifiers: .command)

            Text("\(Int(activeZoom * 100))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(CapsoPalette.studioMutedText)
                .frame(width: 44)

            Button(action: zoomIn) {
                Image(systemName: "plus.magnifyingglass")
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("=", modifiers: .command)

            Button("Fit", action: refitToCurrentWindow)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .buttonStyle(.borderless)
                .keyboardShortcut("0", modifiers: .command)

            Spacer()

            if studioState.isCropMode && !studioState.isInspectorVisible {
                HStack(spacing: 6) {
                    Button("Cancel") {
                        selectMode(.annotate)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .buttonStyle(.plain)

                    Button("Apply Crop", action: applyCropFromInspector)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(height: 20)
                        .background(CapsoPalette.darkAccent, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .buttonStyle(.plain)
                        .disabled(cropDraft.isTransformingImage)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: StudioLayoutMetrics.zoomBarHeight)
        .background(CapsoPalette.studioChrome)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(height: 1)
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    // MARK: - Mode Switching & Dirty-Crop Guard

    private func selectMode(_ target: StudioSessionState.Mode) {
        guard !isEditorLocked, target != studioState.mode else { return }
        switch studioState.requestAction(.switchMode(target)) {
        case .blockedTransforming, .promptDirtyCrop:
            return
        case .proceedNow:
            transitionToMode(target)
        }
    }

    private func transitionToMode(_ target: StudioSessionState.Mode) {
        if target == .crop {
            autoRedactor.cancel()
            session.commitEditingTrigger += 1
            resetCropDraft()
            studioState.syncCropDraftState(
                hasUncommittedChanges: cropDraft.hasUncommittedChanges,
                isTransformingImage: cropDraft.isTransformingImage
            )
            studioState.mode = .crop
            if canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
                fitCropToWindow(available: canvasViewportSize)
            }
        } else {
            cropDraft.cancelPendingTransform()
            studioState.clearCropDraftFlags()
            studioState.mode = target
        }
    }

    private func applyCropFromInspector() {
        guard !cropDraft.isTransformingImage else { return }
        cropDraft.commitPendingDimensionDrafts()
        commitCrop()
        studioState.clearCropDraftFlags()
        studioState.mode = .annotate
    }

    private func resolveDirtyCropGuard(apply: Bool) {
        guard !cropDraft.isTransformingImage else { return }
        guard let pendingAction = studioState.consumePendingCropGuardAction() else { return }
        if apply {
            commitCrop()
        } else {
            resetCropDraft()
        }
        studioState.clearCropDraftFlags()

        switch pendingAction {
        case .switchMode(let target):
            transitionToMode(target)
        case .copy:
            studioState.mode = .annotate
            copy()
        case .pin:
            studioState.mode = .annotate
            pin()
        case .save:
            studioState.mode = .annotate
            performSave()
        case .saveAs:
            studioState.mode = .annotate
            performSave(asNewFile: true)
        case .returnToQuickAccess:
            studioState.mode = .annotate
            returnToQuickAccess()
        case .ocr:
            studioState.mode = .annotate
            performOCR()
        case .close:
            studioState.mode = .annotate
            flushPendingBeautifyChanges()
            onCancel()
        }
    }

    private var canvasCornerRadius: CGFloat {
        beautifySettings.isEnabled ? beautifySettings.clampedCornerRadius * zoomScale : 0
    }

    private var beautifySettingsBinding: Binding<BeautifySettings> {
        Binding(
            get: { beautifySettings },
            set: { newValue in
                guard newValue != beautifySettings else { return }
                let aspectRatioChanged = newValue.aspectRatio != beautifySettings.aspectRatio
                outputState.beautify = newValue
                // Bump drag revision immediately so persistence debouncing
                // never delays invalidating a stale drag cache.
                invalidateDragCache()
                beautifyPersistence.schedule(newValue)
                if aspectRatioChanged, canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
                    fitToWindow(availableSize: canvasViewportSize)
                }
            }
        )
    }

    private func flushPendingBeautifyChanges() {
        beautifyPersistence.flush()
    }

    private func refreshLiquidGlassBackdropIfNeeded() async {
        guard liquidGlassPreviewTaskID.isNeeded else { return }
        if activeLiquidGlassBackdrop != nil { return }
        let image = sourceImage
        let crop = liquidGlassCropRect
        let rendered = await Task.detached(priority: .userInitiated) {
            LiquidGlassPreviewRenderer.render(from: image, cropRect: crop)
        }.value
        guard !Task.isCancelled, let rendered else { return }
        guard sourceImage === image, liquidGlassCropRect == crop else { return }
        liquidGlassBackdropCache = LiquidGlassBackdropCache(
            sourceImage: image,
            cropRect: crop,
            backdrop: rendered
        )
    }

    private var dragFallbackImage: NSImage {
        cachedDragFallbackImage
    }

    private func refreshDragFallbackThumbnail(for image: CGImage) async {
        let renderedCG = await Task.detached(priority: .utility) {
            AnnotationDragController.makeThumbnailCGImage(
                from: image,
                maxPixelDimension: AnnotationDragController.maxThumbnailPixelDimension
            )
        }.value
        guard !Task.isCancelled, sourceImage === image else { return }
        let target = renderedCG ?? image
        cachedDragFallbackImage = NSImage(
            cgImage: target,
            size: NSSize(width: target.width, height: target.height)
        )
    }

    private func resetCropDraft() {
        cropDraft.reset(
            sourceImage: sourceImage,
            initialCropRect: document.cropRect,
            initialOutputSize: outputSize,
            canTransformImage: document.objects.isEmpty
        )
    }

    private func commitCrop() {
        cropDraft.commit(to: session)
        outputSize = cropDraft.committedOutputSize
    }

    private func autoRedact() {
        guard !isEditorLocked else { return }
        autoRedactor.run(
            image: { sourceImage },
            document: document,
            mode: session.style.redactionMode,
            style: session.currentStyle,
            onAdded: { session.handleExternalDocumentMutation() }
        )
    }

    private func refitToCurrentWindow() {
        if studioState.isCropMode {
            let viewport = cropViewportSize.width > 0 ? cropViewportSize : canvasViewportSize
            if viewport.width > 0, viewport.height > 0 {
                fitCropToWindow(available: viewport)
            }
            return
        }
        if canvasViewportSize.width > 0, canvasViewportSize.height > 0 {
            fitToWindow(availableSize: canvasViewportSize)
            return
        }
        if let window = NSApp.keyWindow {
            let metrics = StudioLayoutMetrics(isInspectorVisible: studioState.isInspectorVisible)
            let available = CGSize(
                width: max(1, (window.contentView?.bounds.width ?? 800) - metrics.inspectorWidth),
                height: max(1, (window.contentView?.bounds.height ?? 600) - metrics.chromeHeight)
            )
            fitToWindow(availableSize: available)
        }
    }

    private func fitCropToWindow(available: CGSize) {
        let size = cropDraft.imageSize
        guard size.width > 0, size.height > 0,
              available.width > 0, available.height > 0 else { return }
        cropZoomScale = CropEditorView.fitScale(imageSize: size, available: available)
    }

    private func fitScale(for size: CGSize) -> CGFloat {
        BeautifyLayout.fitScale(
            contentSize: previewContentSize,
            viewportSize: size
        )
    }

    private func fitToWindow(availableSize: CGSize) {
        zoomScale = fitScale(for: availableSize)
    }

    private func zoomIn() {
        if studioState.isCropMode {
            cropZoomScale = CanvasZoom.clampScale(cropZoomScale * 1.25, min: 0.1, max: 4.0)
        } else {
            zoomScale = CanvasZoom.clampScale(zoomScale * 1.25, min: 0.1, max: 4.0)
        }
    }

    private func zoomOut() {
        if studioState.isCropMode {
            cropZoomScale = CanvasZoom.clampScale(cropZoomScale / 1.25, min: 0.1, max: 4.0)
        } else {
            zoomScale = CanvasZoom.clampScale(zoomScale / 1.25, min: 0.1, max: 4.0)
        }
    }

    private func makeRenderSnapshot() -> RenderSnapshot {
        let resolvedExportRect = exportRect(for: canvasRect)
        let balanceRect = autoBalanceRect(for: resolvedExportRect)?
            .offsetBy(dx: -resolvedExportRect.minX, dy: -resolvedExportRect.minY)
        var resolvedBeautify = beautifySettings.resolvedForBackgroundRendering()
        resolvedBeautify.autoBalance = balanceRect != nil
        return RenderSnapshot(
            sourceImage: sourceImage,
            objects: document.objects.map { $0.copyForRendering() },
            cropRect: document.cropRect,
            beautifySettings: resolvedBeautify,
            precomputedBalanceRect: balanceRect,
            outputSize: outputSize
        )
    }

    nonisolated static func renderOutputImage(from snapshot: RenderSnapshot) -> CGImage? {
        guard !Task.isCancelled, snapshot.fitsBitmapBudget(),
              let annotated = snapshot.renderContent(), !Task.isCancelled else { return nil }

        return BeautifyRenderer.render(
            image: annotated,
            settings: snapshot.beautifySettings,
            precomputedBalanceRect: snapshot.precomputedBalanceRect,
            outputSize: snapshot.outputSize
        )
    }

    private func prepareDragIfNeeded() {
        guard dragController.canDrag() else { return }
        flushPendingBeautifyChanges()
        dragController.prepareIfNeeded(
            makeSnapshot: {
                let snapshot = makeRenderSnapshot()
                return snapshot.fitsBitmapBudget() ? snapshot : nil
            },
            render: { snapshot in Self.renderOutputImage(from: snapshot) },
            output: screenshotOutput,
            date: captureDate,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: screenshotFilenameTemplate,
            pixelScale: pixelScale
        )
    }

    private func handleDragStarted(_ fileID: UUID) {
        dragController.handleDragStarted(fileID: fileID)
        onDragStarted()
    }

    private func handleDragEnded(_ didDrop: Bool, _ fileID: UUID) {
        dragController.handleDragEnded(didDrop: didDrop, fileID: fileID)
        onDragEnded()
    }

    private func invalidateDragCache() {
        dragController.invalidate()
    }

    private func currentExportEditRevision() -> AnnotationExportEditRevision<EditorExportExtra> {
        AnnotationExportEditRevision(
            sourceImage: sourceImage,
            document: document,
            editRevision: session.editRevision,
            extra: EditorExportExtra(
                cropRect: document.cropRect,
                beautifySettings: beautifySettings,
                outputSize: outputSize
            )
        )
    }

    private func requestReturnToQuickAccess() {
        guard onReturnToQuickAccess != nil, !isEditorLocked,
              studioState.requestAction(.returnToQuickAccess) == .proceedNow else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 53 {
            EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
        }
        returnToQuickAccess()
    }

    private func returnToQuickAccess() {
        guard let onReturnToQuickAccess else { return }
        deliverCurrentOutput(onReturnToQuickAccess)
    }

    private func deliverCurrentOutput(_ completion: @escaping (AnnotationEditorOutput) -> Void) {
        guard !isEditorLocked, !exportController.isClosed, !autoRedactor.isRunning else { return }
        if !session.isEditingText, let output = outputState.reusableOutput(for: document) {
            flushPendingBeautifyChanges()
            completion(output)
        } else {
            performExportAction(completion)
        }
    }

    private func performExportAction(_ completion: @escaping (AnnotationEditorOutput) -> Void) {
        renderForExport { image in
            completion(outputState.makeOutput(image: image, sourceImage: sourceImage, document: document))
        }
    }

    private func renderForExport(_ completion: @escaping (CGImage) -> Void) {
        guard !autoRedactor.isRunning, !isEditorLocked else { return }
        exportController.export(
            beforeCommit: {
                flushPendingBeautifyChanges()
                session.commitEditingTrigger += 1
            },
            makeSnapshot: { makeRenderSnapshot() },
            captureEditGuard: {
                let snapshotRevision = currentExportEditRevision()
                return { currentExportEditRevision() == snapshotRevision }
            },
            render: { snapshot in Self.renderOutputImage(from: snapshot) },
            completion: { image in
                guard let image else {
                    showRenderFailure()
                    return
                }
                completion(image)
            }
        )
    }

    private func showRenderFailure() {
        let annotationSize = exportRect(for: canvasRect).size
        let tooLarge = !BeautifyRenderPlan.fitsBitmapBudget(outputSize ?? previewContentSize)
            || !BeautifyRenderPlan.fitsBitmapBudget(annotationSize)
        let message = tooLarge ? BeautifyRenderPlan.sizeError : String(localized: "Could not encode the screenshot.")
        ToastPresenter.shared.show(
            message: message, icon: "exclamationmark.triangle.fill", iconColor: .recoveryWarning,
            screen: exportController.hostWindow?.screen, autoDismissAfter: 4
        )
    }

    private func requestOCR() {
        guard !exportController.isInteractionLocked,
              !exportController.isClosed,
              !closePromptState.isShowingDiscardConfirmation else { return }
        guard studioState.requestAction(.ocr) == .proceedNow else { return }
        performOCR()
    }

    private func performOCR() {
        guard let beginOCR else { return }
        renderForExport(beginOCR(exportController.hostWindow?.screen))
    }

    private func save() {
        let eventMods = studioState.activeKeyEquivalentModifiers
            ?? NSApp.currentEvent?.modifierFlags
            ?? NSEvent.modifierFlags
        let wantsSaveAs = eventMods.contains(.option) || eventMods.contains(.shift)
        let action: StudioSessionState.PendingAction = wantsSaveAs ? .saveAs : .save
        guard studioState.requestAction(action) == .proceedNow else { return }
        performSave(asNewFile: wantsSaveAs)
    }

    private func saveAs() {
        guard studioState.requestAction(.saveAs) == .proceedNow else { return }
        performSave(asNewFile: true)
    }

    private func performSave(asNewFile: Bool = false) {
        guard !asNewFile || !SavePanelPresentation.isPresenting else { return }
        let submit = asNewFile ? onSaveAs : onSave
        performExportAction { rendered in
            let submitted = currentExportEditRevision()
            submit(rendered) { !autoRedactor.isRunning && currentExportEditRevision() == submitted }
        }
    }

    private func copy() {
        guard studioState.requestAction(.copy) == .proceedNow else { return }
        deliverCurrentOutput(onCopy)
    }

    private func pin() {
        guard studioState.requestAction(.pin) == .proceedNow else { return }
        deliverCurrentOutput(onPin)
    }
}

struct AnnotationRenderSnapshot: Sendable {
    let sourceImage: CGImage
    let objects: [any AnnotationObject]
}

/// Shared edit-version token used by all 3 annotation hosts to discard stale
/// async renders if the document or host parameters changed mid-flight.
struct AnnotationExportEditRevision<Extra: Equatable>: Equatable {
    let sourceImageID: ObjectIdentifier
    let objectIDs: [ObjectID]
    let canUndo: Bool
    let canRedo: Bool
    let editRevision: Int
    let extra: Extra

    @MainActor
    init(sourceImage: CGImage, document: AnnotationDocument, editRevision: Int, extra: Extra) {
        self.sourceImageID = ObjectIdentifier(sourceImage)
        self.objectIDs = document.objects.map(\.id)
        self.canUndo = document.canUndo
        self.canRedo = document.canRedo
        self.editRevision = editRevision
        self.extra = extra
    }
}

@MainActor
@Observable
final class AnnotationExportController {
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var isExporting = false
    private(set) var isExternalSaveInProgress = false
    private(set) var isClosed = false
    @ObservationIgnored private var exportTask: Task<Void, Never>?

    var isInteractionLocked: Bool {
        isExporting || isExternalSaveInProgress
    }

    func markActive() {
        isClosed = false
    }

    func beginExternalSave() {
        isExternalSaveInProgress = true
    }

    func endExternalSave() {
        isExternalSaveInProgress = false
    }

    func attachWindow(_ window: NSWindow?) {
        // SwiftUI can update its window accessor after the panel has closed.
        guard let window, hostWindow !== window else { return }
        hostWindow = window
        isClosed = false
    }

    func handleWindowWillClose(_ closingWindow: NSWindow?) -> Bool {
        guard let hostWindow, let closingWindow, closingWindow === hostWindow else {
            return false
        }
        cancel()
        return true
    }

    func cancel() {
        isClosed = true
        isExporting = false
        isExternalSaveInProgress = false
        exportTask?.cancel()
        exportTask = nil
    }

    func invalidate() {
        cancel()
    }

    /// Runs the commit-flush -> snapshot -> detached render -> main-actor callback pipeline.
    /// Prevents reentrancy while an export or external save is in flight, suppresses `completion`
    /// completely (including `nil`) once cancelled or invalidated, and discards stale renders if
    /// the optional `captureEditGuard` reports intervening edits while detached rendering was in flight.
    func export<Snapshot: Sendable>(
        beforeCommit: () -> Void,
        makeSnapshot: @escaping () -> Snapshot,
        captureEditGuard: (() -> () -> Bool)? = nil,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        completion: @escaping (CGImage?) -> Void
    ) {
        guard !isInteractionLocked, !isClosed else { return }
        isExporting = true
        beforeCommit()
        exportTask = Task { @MainActor [weak self] in
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
            guard let self, !Task.isCancelled, !self.isClosed else { return }
            let snapshot = makeSnapshot()
            let isUnchangedSinceSnapshot = captureEditGuard?()
            let renderWork = Task.detached(priority: .userInitiated) {
                render(snapshot)
            }
            let rendered = await withTaskCancellationHandler {
                await renderWork.value
            } onCancel: {
                renderWork.cancel()
            }
            guard !Task.isCancelled, !self.isClosed else { return }
            self.isExporting = false
            self.exportTask = nil
            if let isUnchangedSinceSnapshot, !isUnchangedSinceSnapshot() {
                return
            }
            completion(rendered)
        }
    }

    /// Non-optional convenience overload for Save/Copy/Pin actions.
    /// Never falls back to an unannotated image if rendering returns `nil`.
    func export<Snapshot: Sendable>(
        beforeCommit: () -> Void,
        makeSnapshot: @escaping () -> Snapshot,
        captureEditGuard: (() -> () -> Bool)? = nil,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        onRendered: @escaping (CGImage) -> Void
    ) {
        export(
            beforeCommit: beforeCommit,
            makeSnapshot: makeSnapshot,
            captureEditGuard: captureEditGuard,
            render: render,
            completion: { rendered in
                guard let rendered else { return }
                onRendered(rendered)
            }
        )
    }
}

private struct AnnotationWindowAccessor: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowObserverNSView {
        let view = WindowObserverNSView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: WindowObserverNSView, context: Context) {
        nsView.onWindowChange = onWindowChange
        if let window = nsView.window {
            onWindowChange(window)
        }
    }

    final class WindowObserverNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// Applies Beautify rounded-corner clipping and GPU-composited dual-layer `CALayer.shadowPath`
/// shadows only when Beautify is enabled, eliminating offscreen SwiftUI shadow rasterization
/// during interactive slider drags while keeping export parity with `BeautifyRenderer`.
private struct BeautifyCanvasDecorationModifier: ViewModifier {
    let isEnabled: Bool
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    let zoomScale: CGFloat

    func body(content: Content) -> some View {
        if isEnabled {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            if shadowRadius > 0 {
                content
                    .clipShape(shape)
                    .background {
                        BeautifyGPUShadowHostView(
                            cornerRadius: cornerRadius,
                            shadowRadius: shadowRadius,
                            zoomScale: zoomScale
                        )
                    }
            } else {
                content
                    .clipShape(shape)
            }
        } else {
            content
        }
    }
}

/// Zero-allocation Core Animation GPU shadow host using explicit continuous-squircle
/// `CALayer.shadowPath` for both contact and ambient shadow layers, avoiding offscreen
/// shadow blur passes during 5K Beautify slider scrubbing.
private struct BeautifyGPUShadowHostView: NSViewRepresentable {
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    let zoomScale: CGFloat

    func makeNSView(context: Context) -> BeautifyShadowCALayerNSView {
        let view = BeautifyShadowCALayerNSView()
        view.update(cornerRadius: cornerRadius, shadowRadius: shadowRadius, zoomScale: zoomScale)
        return view
    }

    func updateNSView(_ nsView: BeautifyShadowCALayerNSView, context: Context) {
        nsView.update(cornerRadius: cornerRadius, shadowRadius: shadowRadius, zoomScale: zoomScale)
    }

    @MainActor
    final class BeautifyShadowCALayerNSView: NSView {
        private static let disabledActions: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "path": NSNull(),
            "fillColor": NSNull(),
            "shadowPath": NSNull(),
            "shadowRadius": NSNull(),
            "shadowOffset": NSNull(),
            "shadowOpacity": NSNull(),
            "backgroundColor": NSNull(),
        ]
        private let ambientLayer = CALayer()
        private let contactLayer = CAShapeLayer()
        private var currentCornerRadius: CGFloat = 0
        private var currentShadowRadius: CGFloat = 0
        private var currentZoomScale: CGFloat = 1
        private var lastPathSize: CGSize = .zero
        private var lastPathCornerRadius: CGFloat = -1

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            layer?.actions = Self.disabledActions

            ambientLayer.masksToBounds = false
            ambientLayer.actions = Self.disabledActions
            ambientLayer.shadowColor = CGColor(gray: 0, alpha: 1)
            layer?.addSublayer(ambientLayer)

            contactLayer.masksToBounds = false
            contactLayer.actions = Self.disabledActions
            contactLayer.fillColor = CGColor(gray: 0.12, alpha: 1)
            contactLayer.shadowColor = CGColor(gray: 0, alpha: 1)
            layer?.addSublayer(contactLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func update(cornerRadius: CGFloat, shadowRadius: CGFloat, zoomScale: CGFloat) {
            let changed = currentCornerRadius != cornerRadius
                || currentShadowRadius != shadowRadius
                || currentZoomScale != zoomScale
            currentCornerRadius = cornerRadius
            currentShadowRadius = shadowRadius
            currentZoomScale = zoomScale
            if changed {
                syncLayers()
            }
        }

        override func layout() {
            super.layout()
            syncLayers()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            syncLayers()
        }

        private func syncLayers() {
            let rect = bounds
            guard rect.width > 0, rect.height > 0 else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            let needsPath = rect.size != lastPathSize || currentCornerRadius != lastPathCornerRadius
            if needsPath {
                lastPathSize = rect.size
                lastPathCornerRadius = currentCornerRadius
                let cgPath = Path(
                    roundedRect: rect,
                    cornerRadius: currentCornerRadius,
                    style: .continuous
                ).cgPath
                ambientLayer.frame = rect
                contactLayer.frame = rect
                ambientLayer.shadowPath = cgPath
                contactLayer.path = cgPath
                contactLayer.shadowPath = cgPath
            }

            let ambient = BeautifyShadowLayer.ambient(radius: currentShadowRadius)
            let contact = BeautifyShadowLayer.contact(radius: currentShadowRadius)
            let scale = currentZoomScale

            // Core Animation `shadowRadius` matches SwiftUI's half-CG-blur Gaussian sigma.
            // On macOS Core Animation, `CALayer.shadowOffset.height` is always +Y = UP
            // regardless of `NSView.isFlipped`, so negate `offsetY` to cast downward
            // (matching SwiftUI `.shadow(y: +offsetY)` and `BeautifyRenderer` export).
            ambientLayer.shadowRadius = ambient.blur * 0.5 * scale
            ambientLayer.shadowOffset = CGSize(width: 0, height: -ambient.offsetY * scale)
            ambientLayer.shadowOpacity = currentShadowRadius > 0 ? Float(ambient.opacity) : 0

            contactLayer.shadowRadius = contact.blur * 0.5 * scale
            contactLayer.shadowOffset = CGSize(width: 0, height: -contact.offsetY * scale)
            contactLayer.shadowOpacity = currentShadowRadius > 0 ? Float(contact.opacity) : 0
        }
    }
}

/// Manages cancellable off-main-thread rendering, disk encoding, thumbnail
/// generation, revision tracking, and drop-vs-cancel temporary file lifecycle
/// for `AnnotationEditorView`'s drag handle.
@MainActor
@Observable
final class AnnotationDragController {
    enum PreparationFailure {
        case tooLarge
        case temporary
    }

    struct PreparedDrag {
        let revision: Int
        let fileID: UUID
        let fileURL: URL
        let output: ScreenshotOutputOptions
        let thumbnail: NSImage
    }

    nonisolated static let maxThumbnailPixelDimension: CGFloat = 480

    @ObservationIgnored private let dragFileStore: QuickAccessDragFileStore
    @ObservationIgnored private let editRevision: () -> Int
    @ObservationIgnored private var synchronizedEditRevision: Int
    @ObservationIgnored let canDrag: () -> Bool
    private var invalidations = 0
    // AppKit can ask for a file before SwiftUI delivers onChange. The press,
    // cached payload and pending render must all see the live document version.
    var revision: Int { editRevision() + invalidations }
    private(set) var preparedDrag: PreparedDrag?
    @ObservationIgnored private var preparation: (revision: Int, fileID: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private(set) var preparationFailure: PreparationFailure?
    @ObservationIgnored var onPreparationFailed: ((PreparationFailure) -> Void)?
    var isPreparing: Bool { preparation?.revision == revision }
    @ObservationIgnored private var activeDragFileID: UUID?
    @ObservationIgnored private var isClosed = false
    /// Invoked directly on `@MainActor` when preparation finishes for the current
    /// revision so an in-progress mouse drag can start immediately without waiting
    /// for a SwiftUI layout pass.
    @ObservationIgnored var onPreparedReady: ((PreparedDrag) -> Void)?

    init(
        dragFileStore: QuickAccessDragFileStore = .shared,
        editRevision: @escaping () -> Int = { 0 },
        canDrag: @escaping () -> Bool = { true }
    ) {
        self.dragFileStore = dragFileStore
        self.editRevision = editRevision
        synchronizedEditRevision = editRevision()
        self.canDrag = canDrag
    }

    func markActive() {
        isClosed = false
    }

    func canDeliver(revision expected: Int) -> Bool {
        !isClosed && canDrag() && expected == revision
    }

    /// Returns the cached drag payload only when it matches the current revision
    /// and still refers to the file produced for that revision.
    func readyDragForCurrentRevision() -> PreparedDrag? {
        guard let preparedDrag,
              canDeliver(revision: preparedDrag.revision),
              dragFileStore.cachedFileURL(for: preparedDrag.fileID, output: preparedDrag.output) == preparedDrag.fileURL else {
            return nil
        }
        return preparedDrag
    }

    /// Starts (or reuses) a cancellable background preparation for the current
    /// revision. The full-resolution rendered `CGImage` is released immediately
    /// after encoding and thumbnail generation; only `revision + URL + thumbnail`
    /// are retained in memory. A nil snapshot means the size preflight
    /// rejected this revision. Only an edit can change that decision.
    func prepareIfNeeded<Snapshot: Sendable>(
        makeSnapshot: () -> Snapshot?,
        render: @escaping @Sendable (Snapshot) -> CGImage?,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String?,
        pixelScale: CGFloat = 1
    ) {
        guard !isClosed, canDrag() else { return }
        synchronizeEdits()
        guard preparationFailure != .tooLarge else { return }
        if let existing = readyDragForCurrentRevision() {
            onPreparedReady?(existing)
            return
        }
        guard !isPreparing else { return }
        guard let snapshot = makeSnapshot() else {
            preparationFailure = .tooLarge
            onPreparationFailed?(.tooLarge)
            return
        }
        preparationFailure = nil

        let targetRevision = revision
        let fileID = UUID()
        let store = dragFileStore

        cancelPreparation()
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { () -> (URL, CGImage)? in
                guard !Task.isCancelled else { return nil }
                guard let rendered = render(snapshot) else { return nil }
                guard !Task.isCancelled else { return nil }
                let thumbnailCG = Self.makeThumbnailCGImage(
                    from: rendered,
                    maxPixelDimension: Self.maxThumbnailPixelDimension
                ) ?? rendered
                guard !Task.isCancelled else { return nil }
                let fileURL = try? await store.prepareFileURL(
                    for: rendered,
                    id: fileID,
                    output: output,
                    date: date,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    template: template,
                    pixelScale: pixelScale,
                    priority: .userInitiated
                )
                guard let fileURL else { return nil }
                return (fileURL, thumbnailCG)
            }

            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
                // Each preparation owns a fresh ID until handoff. Cancelling the
                // waiter alone leaves the store's independent encoder running.
                store.markInFlightOperationsRemoved(for: fileID)
            }

            // This file is private until onPreparedReady hands it to the drag source.
            let isCurrent = !Task.isCancelled && self?.preparation?.fileID == fileID
                && self?.canDeliver(revision: targetRevision) == true
            if self?.preparation?.fileID == fileID { self?.preparation = nil }
            guard let self, isCurrent, let (fileURL, thumbnailCG) = result,
                  store.cachedFileURL(for: fileID, output: output) == fileURL else {
                if isCurrent {
                    self?.preparationFailure = .temporary
                    self?.onPreparationFailed?(.temporary)
                }
                try? await store.removeFileAsync(for: fileID)
                return
            }

            let thumbnail = NSImage(
                cgImage: thumbnailCG,
                size: NSSize(width: thumbnailCG.width, height: thumbnailCG.height)
            )
            let prepared = PreparedDrag(
                revision: targetRevision, fileID: fileID, fileURL: fileURL, output: output, thumbnail: thumbnail
            )
            self.preparedDrag = prepared
            self.onPreparedReady?(prepared)
        }
        preparation = (targetRevision, fileID, task)
    }

    func cancelPreparation() {
        preparation?.task.cancel()
        preparation = nil
    }

    func synchronizeEdits() {
        // A press can already have prepared the new edit before onChange runs.
        guard synchronizedEditRevision != editRevision() else { return }
        discardPreparation()
    }

    func invalidate() {
        invalidations += 1
        discardPreparation()
    }

    private func discardPreparation() {
        synchronizedEditRevision = editRevision()
        preparationFailure = nil
        cancelPreparation()
        if let existing = preparedDrag {
            preparedDrag = nil
            if existing.fileID != activeDragFileID { removeFile(existing.fileID) }
        }
    }

    private func removeFile(_ fileID: UUID) {
        Task.detached(priority: .utility) { [dragFileStore] in
            try? await dragFileStore.removeFileAsync(for: fileID)
        }
    }

    func handleDragStarted(fileID: UUID) {
        activeDragFileID = fileID
    }

    func handleDragEnded(didDrop: Bool, fileID: UUID) {
        // Consume each session once. No history of completed drags is needed.
        guard activeDragFileID == fileID else { return }
        activeDragFileID = nil
        if preparedDrag?.fileID == fileID { preparedDrag = nil }
        if didDrop {
            // Keep the file on disk for the receiving app.
            dragFileStore.releaseCacheEntry(for: fileID)
        } else {
            removeFile(fileID)
        }
    }

    func close() {
        isClosed = true
        invalidate()
    }

    nonisolated static func makeThumbnailCGImage(
        from image: CGImage,
        maxPixelDimension: CGFloat = maxThumbnailPixelDimension
    ) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0, maxPixelDimension > 0 else { return nil }
        let longest = max(srcW, srcH)
        let scale = longest > maxPixelDimension ? (maxPixelDimension / longest) : 1.0
        let dstW = max(1, Int((srcW * scale).rounded()))
        let dstH = max(1, Int((srcH * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }
}
