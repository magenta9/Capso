// App/Sources/AnnotationEditor/AnnotationCanvasNSView.swift
import AppKit
import CoreGraphics
import QuartzCore
import AnnotationKit
import SharedKit

/// Which visible handle is being dragged for resize or path adjustment.
private enum ResizeHandle {
    case topLeft, topRight, bottomLeft, bottomRight
    case pathStart, pathEnd, pathControl
    case counterTip

    var textResizeHandle: TextResizeHandle? {
        switch self {
        case .topLeft:
            .topLeft
        case .topRight:
            .topRight
        case .bottomLeft:
            .bottomLeft
        case .bottomRight:
            .bottomRight
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            nil
        }
    }
}

private enum SelectionAction {
    case delete
    case incrementCounter
    case decrementCounter
}

private struct CopyDrag {
    let press: CGPoint
    let zoomScale: CGFloat
    let ruler: RulerObject?
    var appliedOffset: CGSize?
}

/// The parts of a scroll `NSEvent` a canvas owner needs to route the gesture
/// itself. Used by surfaces with no enclosing `NSScrollView` (the inline
/// editor), which have to implement pan / ⌘-scroll zoom on their own.
struct CanvasScrollEvent {
    let deltaX: CGFloat
    let deltaY: CGFloat
    /// Pointer location in the canvas's flipped, top-left coordinates.
    let locationInView: CGPoint
    let commandHeld: Bool
    let isMomentum: Bool
    let hasPreciseDeltas: Bool
}

private protocol PathEditableAnnotation: AnnotationObject {
    var start: CGPoint { get set }
    var end: CGPoint { get set }
    var controlPoint: CGPoint? { get set }
}

extension LineObject: PathEditableAnnotation {}
extension ArrowObject: PathEditableAnnotation {}

/// Keep the live document and redo history untouched until a real edit ends.
/// Always measure from the press so fractional motion survives high zoom.
private struct RulerEdit {
    let original: RulerObject
    let draft: RulerObject
    let handle: ResizeHandle?
    var gesture: RulerDrag

    mutating func update(atWindowPoint point: CGPoint) {
        guard let delta = gesture.translation(toWindowPoint: point) else { return }
        let a = original.start, b = original.end
        guard let handle else {
            let offset = original.constrainedTranslation(delta)
            draft.setEndpoints(
                start: CGPoint(x: a.x + offset.width, y: a.y + offset.height),
                end: CGPoint(x: b.x + offset.width, y: b.y + offset.height)
            )
            return
        }
        let horizontal = a.y == b.y
        let origin = handle == .pathStart ? a : b
        let fixed = handle == .pathStart ? b : a
        let moving = CGPoint(
            x: horizontal ? min(original.imageSize.width, max(0, (origin.x + delta.width).rounded())) : fixed.x,
            y: horizontal ? fixed.y : min(original.imageSize.height, max(0, (origin.y + delta.height).rounded()))
        )
        let displacement = horizontal ? delta.width : delta.height
        if displacement.rounded() == 0 || moving == fixed {
            draft.setEndpoints(start: a, end: b)
        } else {
            draft.setEndpoints(start: handle == .pathStart ? moving : fixed, end: handle == .pathStart ? fixed : moving)
        }
    }
}

extension NSView {
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        if let view = self as? T {
            return view
        }
        for subview in subviews {
            if let match = subview.firstSubview(of: type) {
                return match
            }
        }
        return nil
    }
}

extension NSWindow {
    func routeAnnotationClipboardShortcutToCanvas(_ event: NSEvent) -> Bool {
        guard !(firstResponder is NSTextView),
              !(firstResponder is NSTextField),
              !(firstResponder is NSComboBox),
              let canvas = contentView?.firstSubview(of: AnnotationCanvasNSView.self) else {
            return false
        }
        return canvas.performAnnotationClipboardShortcut(with: event)
    }

    /// Keeps ⌘Z / ⇧⌘Z inside a focused text view so the toolbar's undo
    /// shortcut does not undo an annotation while the user is typing.
    func routeUndoShortcutToTextEditing(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 6,
              let undoManager = (firstResponder as? NSTextView)?.undoManager else {
            return false
        }
        switch event.modifierFlags.intersection([.command, .shift, .option, .control]) {
        case .command:
            if undoManager.canUndo { undoManager.undo() }
        case [.command, .shift]:
            if undoManager.canRedo { undoManager.redo() }
        default:
            return false
        }
        return true
    }
}

@MainActor
private final class AnnotationBackdropNSView: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class AnnotationOverlayNSView: NSView {
    weak var owner: AnnotationCanvasNSView?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        owner?.drawAnnotations(in: dirtyRect)
    }
}

@MainActor
private final class AnnotationDynamicInteractionNSView: NSView {
    weak var owner: AnnotationCanvasNSView?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        owner?.drawDynamicInteraction(in: dirtyRect)
    }
}

@MainActor
final class AnnotationCanvasNSView: NSView {
    private static let disabledLayerActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "contentsGravity": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "sublayers": NSNull(),
        "backgroundColor": NSNull(),
    ]

    /// Maximum backing-store pixel dimension / pixel count per overlay layer.
    /// Viewport-sized overlay framing normally keeps layers at full native Retina
    /// `backingScale`; this hard cap acts as a safety net if an unclipped canvas
    /// is ever sized larger than a single screen.
    internal static let maxOverlayBackingDimension: CGFloat = 4096
    internal static let maxOverlayBackingPixels: CGFloat = 16_777_216
    /// Canvases whose point area exceeds this threshold tile their overlay views
    /// to `visibleRect` (+ `viewportTileMargin`) instead of allocating full-canvas
    /// backing stores.
    internal static let viewportTileThresholdArea: CGFloat = 2_500_000
    private static let viewportTileMargin: CGFloat = 160
    private static let zoomSettleInterval: TimeInterval = 0.085

    internal static func cappedBackingScale(for size: CGSize, nativeScale: CGFloat) -> CGFloat {
        let w = max(size.width, 1)
        let h = max(size.height, 1)
        let maxDimScale = maxOverlayBackingDimension / max(w, h)
        let maxAreaScale = sqrt(maxOverlayBackingPixels / (w * h))
        return max(0.1, min(nativeScale, min(maxDimScale, maxAreaScale)))
    }

    private let sourceImageBackdropView = AnnotationBackdropNSView(frame: .zero)
    private let transparencyCheckerLayer = CALayer()
    private let sourceImageLayer = CALayer()
    private let annotationOverlayView = AnnotationOverlayNSView(frame: .zero)
    private let dynamicInteractionView = AnnotationDynamicInteractionNSView(frame: .zero)
    private nonisolated(unsafe) var trackedSourceImageID: ObjectIdentifier?
    private var isBatchSyncingGeometry = false
    private var hasRenderedOverlayContents = false
    private var overlayRenderedImageRect: CGRect?
    private var overlayRenderedZoomScale: CGFloat?
    private var isDeferringZoomRasterization = false
    private nonisolated(unsafe) var zoomSettleWorkItem: DispatchWorkItem?
    private weak var observedScrollClipView: NSClipView?
    private nonisolated(unsafe) var clipBoundsObserver: NSObjectProtocol?

    internal var sourceImageBackingLayer: CALayer { sourceImageLayer }
    internal var transparencyBackdropLayer: CALayer { transparencyCheckerLayer }
    internal var annotationDrawingView: NSView { annotationOverlayView }
    internal var dynamicOverlayView: NSView { dynamicInteractionView }
    internal var backdropLayerView: NSView { sourceImageBackdropView }
    internal var hasPendingZoomRasterization: Bool { isDeferringZoomRasterization }
    internal func flushPendingZoomRasterizationForTesting() {
        commitPendingZoomRasterization(forceRedraw: true)
    }

    /// Test hooks for observing partial vs full invalidation, static vs dynamic layer draws,
    /// and cursor deduplication.
    internal private(set) var lastInvalidatedOverlayRect: CGRect?
    internal private(set) var lastInvalidatedDynamicRect: CGRect?
    internal private(set) var fullCanvasInvalidationCount = 0
    internal private(set) var partialInvalidationCount = 0
    internal private(set) var dynamicInvalidationCount = 0
    internal private(set) var staticLayerDrawCount = 0
    internal private(set) var dynamicLayerDrawCount = 0
    internal private(set) var cursorSetCount = 0
    internal private(set) var lastDrawnObjectIDs: [ObjectID] = []

    internal func resetInvalidationTracking() {
        lastInvalidatedOverlayRect = nil
        lastInvalidatedDynamicRect = nil
        fullCanvasInvalidationCount = 0
        partialInvalidationCount = 0
        dynamicInvalidationCount = 0
        staticLayerDrawCount = 0
        dynamicLayerDrawCount = 0
        lastDrawnObjectIDs = []
    }

    internal func resetCursorTracking() {
        cursorSetCount = 0
    }

    var document: AnnotationDocument? {
        willSet {
            if document !== newValue { resetModifierGestures(keepingConsumedKey: true) }
        }
    }
    var annotationClipboard = AnnotationClipboard.shared
    var imagePixelScale: CGFloat?
    var sourceImage: CGImage? {
        didSet {
            guard !isBatchSyncingGeometry else { return }
            guard oldValue !== sourceImage else { return }
            if let oldValue {
                PixelateObject.clearInteractiveBlurCache(for: oldValue)
            }
            hasRenderedOverlayContents = false
            overlayRenderedImageRect = nil
            overlayRenderedZoomScale = nil
            trackedSourceImageID = sourceImage.map(ObjectIdentifier.init)
            syncBackingLayers()
            invalidateFullCanvas()
        }
    }

    /// When true (All-in-One frozen capture overlay), keeps the backdrop view
    /// transparent and hides the dark-gray fill and checkerboard layer so live
    /// resizes never flash gray/checkerboard over `freezeWindows`.
    var usesTransparentBackdrop: Bool = false {
        didSet {
            guard usesTransparentBackdrop != oldValue else { return }
            syncBackingLayers()
        }
    }

    /// Synchronously applies `sourceImage`, `zoomScale`, and `canvasOrigin` in a
    /// single batched geometry pass with identity/equality guards, eliminating
    /// redundant layer syncs and duplicate full-canvas invalidations.
    @discardableResult
    func syncGeometry(
        sourceImage newSourceImage: CGImage?,
        zoomScale newZoomScale: CGFloat,
        canvasOrigin newCanvasOrigin: CGPoint
    ) -> Bool {
        let imageChanged = sourceImage !== newSourceImage
        let zoomChanged = zoomScale != newZoomScale
        let originChanged = canvasOrigin != newCanvasOrigin
        guard imageChanged || zoomChanged || originChanged else { return false }

        isBatchSyncingGeometry = true
        if imageChanged {
            hasRenderedOverlayContents = false
            overlayRenderedImageRect = nil
            overlayRenderedZoomScale = nil
            if let oldImage = sourceImage {
                PixelateObject.clearInteractiveBlurCache(for: oldImage)
            }
        }
        sourceImage = newSourceImage
        trackedSourceImageID = newSourceImage.map(ObjectIdentifier.init)
        zoomScale = newZoomScale
        canvasOrigin = newCanvasOrigin
        isBatchSyncingGeometry = false

        let canDeferZoomOnly = zoomChanged && !imageChanged && !originChanged
        let originUpdated = updateBoundsOrigin(invalidate: false, syncLayers: !canDeferZoomOnly)
        if zoomChanged, let editor = textEditor {
            editor.zoomScale = newZoomScale
            repositionEditor()
        }

        if canDeferZoomOnly {
            handleZoomOnlyChange()
            return true
        }

        cancelPendingZoomRasterization()
        if !originUpdated {
            syncBackingLayers(forceSnapOverlays: true)
        }
        invalidateFullCanvas()
        return true
    }

    deinit {
        zoomSettleWorkItem?.cancel()
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
        }
        if let trackedSourceImageID {
            PixelateObject.clearInteractiveBlurCache(sourceIdentifier: trackedSourceImageID)
        }
    }
    var currentTool: AnnotationTool = .select {
        willSet {
            if currentTool != newValue { resetModifierGestures(keepingConsumedKey: true) }
        }
        didSet {
            guard oldValue != currentTool else { return }
            sourceImageLayer.magnificationFilter = currentTool == .ruler ? .nearest : .linear
            cancelStudioRulerEdit()
        }
    }
    private var rulerEdit: RulerEdit?
    weak var rulerSession: PixelRulerSession? {
        didSet {
            rulerSession?.onPreviewChanged = { [weak self] previous, current in
                guard let self else { return }
                self.invalidateDynamicImageMutation(
                    previous: previous.map { self.renderBounds(for: $0) },
                    current: current.map { self.renderBounds(for: $0) },
                    extraViewPadding: 38
                )
            }
            rulerSession?.onCancelGesture = { [weak self] in self?.resetRulerDrag() }
        }
    }
    var currentStyle: StrokeStyle = StrokeStyle() {
        didSet {
            guard currentStyle != oldValue else { return }
            syncEditorStyle()
        }
    }
    var redactionMode: RedactionMode = .pixelate
    /// True while the user is actively scrubbing a toolbar style/size slider.
    var isAdjustingStyle: Bool = false
    /// Magnification of newly drawn loupes.
    var loupeMagnification = LoupeObject.defaultMagnification
    /// Font size used for newly created TextObjects and propagated live to
    /// the inline editor. Pushed from SwiftUI by AnnotationCanvasView.
    var currentTextFontSize: CGFloat = 48 {
        didSet {
            guard currentTextFontSize != oldValue else { return }
            textEditor?.fontSize = currentTextFontSize
        }
    }
    /// Optional text effects for newly created text and active inline edits.
    var currentTextFillColor: AnnotationColor? {
        didSet {
            guard currentTextFillColor != oldValue else { return }
            textEditor?.fillColor = currentTextFillColor?.nsColor.withAlphaComponent(0.5)
            invalidateForLiveTextEffectChange()
        }
    }
    var currentTextOutlineColor: AnnotationColor? {
        didSet {
            guard currentTextOutlineColor != oldValue else { return }
            textEditor?.boxOutlineColor = currentTextOutlineColor?.nsColor
            invalidateForLiveTextEffectChange()
        }
    }
    var currentTextGlyphStrokeColor: AnnotationColor? {
        didSet {
            guard currentTextGlyphStrokeColor != oldValue else { return }
            textEditor?.glyphStrokeColor = currentTextGlyphStrokeColor?.nsColor
            invalidateForLiveTextEffectChange()
        }
    }
    var onDocumentChanged: (() -> Void)?
    var isInteractionDisabled: Bool = false {
        didSet {
            if isInteractionDisabled {
                resetModifierGestures()
                cancelStudioRulerEdit()
            }
        }
    }
    /// Reflects both the SwiftUI-bridged flag and the hosting editor window's
    /// live export/save lock so mutations are blocked immediately even before
    /// SwiftUI finishes its next update pass.
    private var isEffectivelyInteractionDisabled: Bool {
        isInteractionDisabled || (window as? AnnotationEditorWindow)?.exportController.isInteractionLocked == true
    }

    /// AppKit can deliver input before SwiftUI bridges a tool change, export or discard prompt.
    private var acceptsPointerInput: Bool {
        !isEffectivelyInteractionDisabled && rulerSession?.acceptsCanvasInput(currentTool) != false
    }
    var onObjectCreated: (() -> Void)?
    /// Fired when an inline text edit begins. Passes the effective fontSize
    /// and text effect states, so SwiftUI can sync toolbar state.
    var onTextEditingStarted: ((CGFloat, Bool, Bool, Bool) -> Void)?
    /// Fired on commit / cancel.
    var onTextEditingEnded: (() -> Void)?
    /// Fired for each trackpad pinch step. Passes the per-event magnification
    /// delta and the focal location in this view's (flipped, top-left) coords.
    /// The inline editor and capture ruler own zoom. Studio delegates to its scroll view.
    var onMagnify: ((_ magnification: CGFloat, _ locationInView: CGPoint) -> Void)?
    /// Fired for each two-finger scroll / ⌘-scroll step. Owners that supply this
    /// route the gesture themselves (pan vs zoom) via `CanvasScrollGesture`.
    /// With no owner, hand off to the enclosing scroll view.
    var onScroll: ((CanvasScrollEvent) -> Void)?

    var isEditingText: Bool { textEditor != nil }

    func commitTextEditingIfNeeded() {
        commitTextEditing()
    }

    var zoomScale: CGFloat = 1.0 {
        didSet {
            guard !isBatchSyncingGeometry else { return }
            guard zoomScale != oldValue else { return }
            _ = updateBoundsOrigin(invalidate: false, syncLayers: false)
            if let editor = textEditor {
                editor.zoomScale = zoomScale
                repositionEditor()
            }
            handleZoomOnlyChange()
        }
    }

    private var effectiveZoomScale: CGFloat {
        zoomScale > 0 ? zoomScale : 1
    }

    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?
    private var lastPreviewDirtyImageRect: CGRect?
    private var lastAppliedCursor: NSCursor?
    /// Whether Shift is held, constraining the creation drag: box tools lock to
    /// 1:1 and line tools snap to 45°. Seeded on mouse down so a Shift press
    /// that precedes the drag is honored.
    private var squareLock = false
    private var centerLock = AnnotationCenterLock()
    var heldCenterKey: UInt16? { centerLock.heldKey(for: squareCenterLockShortcut) }
    /// A press can arrive before the key-down event. Sample the keyboard only at this boundary.
    var centerLockForPress: AnnotationCenterLock.Sampler = AnnotationCenterLock.sample
    /// Extra key that, with Shift, grows a constrained creation from the click.
    var squareCenterLockShortcut = SquareCenterLockShortcut.default
    private var isDragging = false
    private var copyDrag: CopyDrag?
    private var dragObjectID: ObjectID?
    private var hasBegunObjectDrag = false
    private var dragObjectRef: (any AnnotationObject)?
    private var lastHoveredObjectRef: (any AnnotationObject)?
    private var lastHoveredObjectIndex: Int = -1
    private var activeResizeHandle: ResizeHandle?
    private var resizeOriginalBounds: CGRect?
    private var resizeOriginalFreehandPoints: [CGPoint]?
    private var resizeOriginalEndpoints: (start: CGPoint, end: CGPoint)?
    private var resizeOriginalLineControlPoint: CGPoint?
    /// Original fontSize captured when a TextObject resize drag begins.
    /// Text uses intrinsic sizing (bounds derived from fontSize), so we scale
    /// fontSize from this original value — not the live one, which drifts each tick.
    private var resizeOriginalTextFontSize: CGFloat?
    private var activeFreehand: FreehandObject?
    /// Cached text regions from OCR for smart highlighter snapping.
    var textRegions: [CGRect] = []
    /// When the highlighter starts on a text line, stores the line's
    /// bounding box so the stroke is constrained to a horizontal band.
    private var highlighterSnapRect: CGRect?

    // MARK: - Inline text editing state

    /// The currently-visible inline editor, if any.
    private var textEditor: AnnotationTextEditor?
    /// When re-editing an existing TextObject (double-click), holds it so we
    /// can mutate it on commit rather than creating a new object.
    private var editingOriginalObject: TextObject?
    private var isResizingTextEditor = false
    private var textEditorResizeHandle: ResizeHandle?
    private var textEditorResizeStart: CGPoint?
    private var textEditorOriginalBounds: CGRect?

    private let handleRadius: CGFloat = 5  // in image coords (adjusted by zoom in drawing)

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        resetModifierGestures()
        return true
    }

    func resetModifierGestures(keepingConsumedKey: Bool = false) {
        finishInterruptedDrag()
        let wasHeld = centerLock.gesture.isHeld
        if keepingConsumedKey {
            centerLock.gesture.reset()
        } else {
            centerLock = AnnotationCenterLock()
        }
        if wasHeld { refreshConstrainedPreview() }
    }

    @objc private func canvasWindowDidResignKey(_ notification: Notification) {
        resetModifierGestures()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        sourceImageBackdropView.wantsLayer = true
        sourceImageBackdropView.layerContentsRedrawPolicy = .onSetNeedsDisplay

        transparencyCheckerLayer.backgroundColor = Self.transparencyCheckerColor
        transparencyCheckerLayer.actions = Self.disabledLayerActions
        transparencyCheckerLayer.isHidden = true

        sourceImageLayer.contentsGravity = .resize
        sourceImageLayer.actions = Self.disabledLayerActions
        sourceImageLayer.isHidden = true

        attachBackdropSublayersIfNeeded()

        annotationOverlayView.owner = self
        annotationOverlayView.wantsLayer = true
        annotationOverlayView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        annotationOverlayView.layerContentsPlacement = .scaleAxesIndependently
        annotationOverlayView.layer?.actions = Self.disabledLayerActions
        annotationOverlayView.layer?.backgroundColor = nil

        dynamicInteractionView.owner = self
        dynamicInteractionView.wantsLayer = true
        dynamicInteractionView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        dynamicInteractionView.layerContentsPlacement = .scaleAxesIndependently
        dynamicInteractionView.layer?.actions = Self.disabledLayerActions
        dynamicInteractionView.layer?.backgroundColor = nil

        addSubview(sourceImageBackdropView)
        addSubview(annotationOverlayView)
        addSubview(dynamicInteractionView)
        syncBackingLayers()
    }

    private func attachBackdropSublayersIfNeeded() {
        guard let backdropLayer = sourceImageBackdropView.layer else { return }
        backdropLayer.actions = Self.disabledLayerActions
        if transparencyCheckerLayer.superlayer !== backdropLayer {
            transparencyCheckerLayer.removeFromSuperlayer()
            backdropLayer.addSublayer(transparencyCheckerLayer)
        }
        if sourceImageLayer.superlayer !== backdropLayer {
            sourceImageLayer.removeFromSuperlayer()
            backdropLayer.addSublayer(sourceImageLayer)
        }
    }

    override var needsDisplay: Bool {
        get {
            super.needsDisplay
                || annotationOverlayView.needsDisplay
                || dynamicInteractionView.needsDisplay
        }
        set {
            super.needsDisplay = newValue
            annotationOverlayView.needsDisplay = newValue
            dynamicInteractionView.needsDisplay = newValue
            if newValue {
                fullCanvasInvalidationCount += 1
                lastInvalidatedOverlayRect = bounds
                dynamicInvalidationCount += 1
                lastInvalidatedDynamicRect = bounds
            }
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        invalidateCanvasRect(invalidRect)
        invalidateDynamicRect(invalidRect)
    }

    override func updateLayer() {
        syncBackingLayers()
    }

    override func layout() {
        super.layout()
        syncBackingLayers()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncBackingLayers()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        handleViewportChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingLayers(forceSnapOverlays: !isDeferringZoomRasterization)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateScrollClipViewObserver()
    }

    // Ensure we become first responder when added to a window so that
    // keyDown events (e.g. Delete to remove selected annotation) are delivered.
    // Without this, the NSView hosted inside SwiftUI's NSHostingView never
    // receives key events and the system just beeps.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            resetModifierGestures()
        }
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPendingZoomRasterization()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lastAppliedCursor = nil
        updateScrollClipViewObserver()
        guard let window else {
            cancelPendingZoomRasterization()
            return
        }
        // A window can lose key status without changing its first responder.
        NotificationCenter.default.addObserver(
            self, selector: #selector(canvasWindowDidResignKey(_:)),
            name: NSWindow.didResignKeyNotification, object: window
        )
        syncBackingLayers(forceSnapOverlays: !isDeferringZoomRasterization)
        if !StudioTextInputFocus.isInspectorTextInputFocused(in: window) {
            window.makeFirstResponder(self)
        }
    }

    /// Mouse-up must finish the gesture using the tool that received mouse-down.
    var canSwitchTool: Bool { !isDragging && rulerSession?.isInteracting != true }

    /// Hold the image-to-window transform steady from a ruler press through release.
    private var isRulerViewportLocked: Bool {
        if rulerEdit != nil { return true }
        return currentTool == .ruler && (isDragging || !acceptsPointerInput || rulerSession?.isPanning == true)
    }

    override func magnify(with event: NSEvent) {
        guard !isRulerViewportLocked else { return }
        guard let onMagnify else {
            // No gesture owner (main editor). Hand off to an
            // enclosing scroll view when there is one — the responder chain does
            // not reliably forward `magnify` up through the SwiftUI hosting views,
            // so without this an over-image pinch is swallowed.
            if let scrollView = enclosingScrollView {
                scrollView.magnify(with: event)
            } else {
                super.magnify(with: event)
            }
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        onMagnify(event.magnification, location)
    }

    // Two-finger scroll (pan) and ⌘-scroll (zoom). Like `magnify`, the SwiftUI
    // hosting views don't reliably forward `scrollWheel` up the responder chain,
    // so an over-image two-finger drag never reaches the enclosing scroll view.
    // Hand it off explicitly so panning works over the image, not just the
    // margins. The canvas itself has no use for scroll events.
    override func scrollWheel(with event: NSEvent) {
        guard !isRulerViewportLocked else { return }
        // An owner that routes the gesture itself (the inline editor, which has
        // no scroll view to fall back on) gets it first.
        if let onScroll {
            onScroll(CanvasScrollEvent(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                locationInView: convert(event.locationInWindow, from: nil),
                commandHeld: event.modifierFlags.contains(.command),
                isMomentum: event.momentumPhase != [],
                hasPreciseDeltas: event.hasPreciseScrollingDeltas
            ))
            return
        }
        if let scrollView = enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    var canvasOrigin: CGPoint = .zero {
        didSet {
            guard !isBatchSyncingGeometry else { return }
            guard canvasOrigin != oldValue else { return }
            _ = updateBoundsOrigin()
        }
    }

    /// Shifting the bounds keeps view coordinates equal to image coordinates × zoom,
    /// so a canvas grown past the image's top-left needs no other conversions.
    @discardableResult
    private func updateBoundsOrigin(invalidate: Bool = true, syncLayers: Bool = true) -> Bool {
        let origin = CGPoint(x: canvasOrigin.x * effectiveZoomScale, y: canvasOrigin.y * effectiveZoomScale)
        guard bounds.origin != origin else { return false }
        setBoundsOrigin(origin)
        if syncLayers {
            syncBackingLayers()
        }
        if invalidate {
            invalidateFullCanvas()
        }
        return true
    }

    private func updateScrollClipViewObserver() {
        let clipView = enclosingScrollView?.contentView
        guard clipView !== observedScrollClipView else { return }
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
            self.clipBoundsObserver = nil
        }
        observedScrollClipView = clipView
        guard let clipView else { return }
        clipView.postsBoundsChangedNotifications = true
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleViewportChanged()
            }
        }
    }

    private func handleViewportChanged() {
        let currentBounds = bounds
        guard !currentBounds.isEmpty else { return }
        let visible = visibleRect.intersection(currentBounds)
        guard !visible.isNull, !visible.isEmpty else { return }

        if isDeferringZoomRasterization {
            if !annotationOverlayView.frame.insetBy(dx: -1, dy: -1).contains(visible) {
                commitPendingZoomRasterization(forceRedraw: true)
            }
            return
        }

        let area = currentBounds.width * currentBounds.height
        guard area > Self.viewportTileThresholdArea else { return }
        if !annotationOverlayView.frame.insetBy(dx: -1, dy: -1).contains(visible) {
            syncBackingLayers(forceSnapOverlays: true)
            invalidateFullCanvas()
        }
    }

    private func desiredOverlayRect(for currentBounds: CGRect) -> CGRect {
        guard !currentBounds.isEmpty else { return currentBounds }
        let area = currentBounds.width * currentBounds.height
        guard area > Self.viewportTileThresholdArea else {
            return currentBounds
        }
        let visible = visibleRect.intersection(currentBounds)
        guard !visible.isNull, !visible.isEmpty else {
            return currentBounds
        }
        let padded = visible
            .insetBy(dx: -Self.viewportTileMargin, dy: -Self.viewportTileMargin)
            .intersection(currentBounds)
            .integral
            .intersection(currentBounds)
        return padded.isEmpty ? currentBounds : padded
    }

    private func handleZoomOnlyChange() {
        let newScale = effectiveZoomScale
        if canDeferZoomRasterization(to: newScale),
           let renderedImageRect = overlayRenderedImageRect {
            isDeferringZoomRasterization = true
            let scaledFrame = CGRect(
                x: renderedImageRect.minX * newScale,
                y: renderedImageRect.minY * newScale,
                width: renderedImageRect.width * newScale,
                height: renderedImageRect.height * newScale
            )
            syncBackingLayers(forceSnapOverlays: false, gpuScaledOverlayFrame: scaledFrame)
            scheduleZoomSettleRasterization()
            return
        }

        cancelPendingZoomRasterization()
        syncBackingLayers(forceSnapOverlays: true)
        invalidateFullCanvas()
    }

    private func canDeferZoomRasterization(to newScale: CGFloat) -> Bool {
        guard window != nil,
              let renderedImageRect = overlayRenderedImageRect,
              let renderedScale = overlayRenderedZoomScale,
              renderedScale > 0,
              !renderedImageRect.isEmpty,
              (hasRenderedOverlayContents || annotationOverlayView.layer?.contents != nil) else {
            return false
        }
        let ratio = newScale / renderedScale
        guard ratio >= 0.4 && ratio <= 2.5 else { return false }

        let currentBounds = bounds
        let scaledFrame = CGRect(
            x: renderedImageRect.minX * newScale,
            y: renderedImageRect.minY * newScale,
            width: renderedImageRect.width * newScale,
            height: renderedImageRect.height * newScale
        )
        let visible = visibleRect.intersection(currentBounds)
        let requiredRect = (!visible.isNull && !visible.isEmpty) ? visible : currentBounds
        return scaledFrame.insetBy(dx: -1, dy: -1).contains(requiredRect)
    }

    private func scheduleZoomSettleRasterization() {
        zoomSettleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { return }
                self.commitPendingZoomRasterization(forceRedraw: true)
            }
        }
        zoomSettleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.zoomSettleInterval, execute: item)
    }

    private func cancelPendingZoomRasterization() {
        zoomSettleWorkItem?.cancel()
        zoomSettleWorkItem = nil
        isDeferringZoomRasterization = false
    }

    private func commitPendingZoomRasterization(forceRedraw: Bool) {
        let wasDeferring = isDeferringZoomRasterization
        cancelPendingZoomRasterization()
        guard wasDeferring || forceRedraw else { return }
        syncBackingLayers(forceSnapOverlays: true)
        if forceRedraw {
            invalidateFullCanvas()
        }
    }

    /// Keeps the GPU-backed `sourceImageLayer`, checkerboard layer, static
    /// annotation overlay view, and dynamic interaction overlay view
    /// pixel-aligned with `bounds`, `zoomScale`, `canvasOrigin`, and backing
    /// scale without implicit animations.
    private func syncBackingLayers(
        forceSnapOverlays: Bool = false,
        gpuScaledOverlayFrame: CGRect? = nil
    ) {
        let currentBounds = bounds
        if sourceImageBackdropView.frame != currentBounds {
            sourceImageBackdropView.frame = currentBounds
        }

        let scale = effectiveZoomScale
        let nativeBackingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        let targetOverlayFrame: CGRect
        let updateOverlayBounds: Bool
        if let gpuScaledOverlayFrame {
            targetOverlayFrame = gpuScaledOverlayFrame
            updateOverlayBounds = false
        } else if isDeferringZoomRasterization, let renderedImageRect = overlayRenderedImageRect {
            targetOverlayFrame = CGRect(
                x: renderedImageRect.minX * scale,
                y: renderedImageRect.minY * scale,
                width: renderedImageRect.width * scale,
                height: renderedImageRect.height * scale
            )
            updateOverlayBounds = false
        } else {
            let desired = desiredOverlayRect(for: currentBounds)
            if !forceSnapOverlays,
               !annotationOverlayView.frame.isEmpty,
               currentBounds.width * currentBounds.height > Self.viewportTileThresholdArea,
               let visible = Optional(visibleRect.intersection(currentBounds)),
               !visible.isNull, !visible.isEmpty,
               annotationOverlayView.frame.insetBy(dx: -1, dy: -1).contains(visible),
               annotationOverlayView.frame.width <= desired.width * 1.5,
               annotationOverlayView.frame.height <= desired.height * 1.5,
               currentBounds.insetBy(dx: -1, dy: -1).contains(annotationOverlayView.frame) {
                targetOverlayFrame = annotationOverlayView.frame
            } else {
                targetOverlayFrame = desired
            }
            updateOverlayBounds = true
        }

        let overlayFrameChanged = annotationOverlayView.frame != targetOverlayFrame
        if overlayFrameChanged {
            annotationOverlayView.frame = targetOverlayFrame
        }
        if dynamicInteractionView.frame != targetOverlayFrame {
            dynamicInteractionView.frame = targetOverlayFrame
        }
        if updateOverlayBounds {
            if annotationOverlayView.bounds != targetOverlayFrame {
                annotationOverlayView.bounds = targetOverlayFrame
            }
            if dynamicInteractionView.bounds != targetOverlayFrame {
                dynamicInteractionView.bounds = targetOverlayFrame
            }
        }

        attachBackdropSublayersIfNeeded()

        let overlayBackingScale = Self.cappedBackingScale(
            for: targetOverlayFrame.size,
            nativeScale: nativeBackingScale
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        sourceImageBackdropView.layer?.backgroundColor = usesTransparentBackdrop
            ? nil
            : CGColor(gray: 0.12, alpha: 1)
        if updateOverlayBounds {
            if let overlayLayer = annotationOverlayView.layer, overlayLayer.contentsScale != overlayBackingScale {
                overlayLayer.contentsScale = overlayBackingScale
            }
            if let dynamicLayer = dynamicInteractionView.layer, dynamicLayer.contentsScale != overlayBackingScale {
                dynamicLayer.contentsScale = overlayBackingScale
            }
        }

        let checkerFrame = CGRect(origin: .zero, size: currentBounds.size)
        if transparencyCheckerLayer.frame != checkerFrame {
            transparencyCheckerLayer.frame = checkerFrame
        }
        if transparencyCheckerLayer.contentsScale != nativeBackingScale {
            transparencyCheckerLayer.contentsScale = nativeBackingScale
        }

        if let img = sourceImage {
            let imageRectInCanvas = CGRect(
                x: 0,
                y: 0,
                width: CGFloat(img.width) * scale,
                height: CGFloat(img.height) * scale
            )
            let imageFrameInBackdrop = CGRect(
                x: -currentBounds.origin.x,
                y: -currentBounds.origin.y,
                width: imageRectInCanvas.width,
                height: imageRectInCanvas.height
            )
            let needsChecker = !usesTransparentBackdrop
                && !imageRectInCanvas.insetBy(dx: -0.5, dy: -0.5).contains(currentBounds)
            if transparencyCheckerLayer.isHidden == needsChecker {
                transparencyCheckerLayer.isHidden = !needsChecker
            }

            let existingImage = sourceImageLayer.contents.map { $0 as AnyObject }
            if existingImage !== (img as AnyObject) {
                sourceImageLayer.contents = img
            }
            if sourceImageLayer.frame != imageFrameInBackdrop {
                sourceImageLayer.frame = imageFrameInBackdrop
            }
            if sourceImageLayer.contentsScale != nativeBackingScale {
                sourceImageLayer.contentsScale = nativeBackingScale
            }
            if sourceImageLayer.isHidden {
                sourceImageLayer.isHidden = false
            }
        } else {
            if !transparencyCheckerLayer.isHidden {
                transparencyCheckerLayer.isHidden = true
            }
            if sourceImageLayer.contents != nil {
                sourceImageLayer.contents = nil
            }
            if !sourceImageLayer.isHidden {
                sourceImageLayer.isHidden = true
            }
        }
    }

    private func toImagePoint(_ viewPoint: CGPoint) -> CGPoint {
        CGPoint(x: viewPoint.x / effectiveZoomScale, y: viewPoint.y / effectiveZoomScale)
    }

    private func nextCounterNumber() -> Int {
        guard let doc = document else { return 1 }
        let maxNumber = doc.objects
            .compactMap { ($0 as? CounterObject)?.number }
            .max() ?? 0
        return maxNumber + 1
    }

    // MARK: - Handle Hit Testing

    private func handleHitTest(point: CGPoint, object: any AnnotationObject) -> ResizeHandle? {
        if let counter = object as? CounterObject,
           let handle = counterHandleHitTest(point: point, counter: counter) {
            return handle
        }

        if let pathObject = object as? any PathEditableAnnotation {
            return pathHandleHitTest(point: point, object: pathObject)
        }

        if let ruler = object as? RulerObject {
            let ends = ruler.visibleEndpoints(in: rulerViewport)
            let a = ends.start.map { hypot(point.x - $0.x, point.y - $0.y) } ?? .infinity
            let b = ends.end.map { hypot(point.x - $0.x, point.y - $0.y) } ?? .infinity
            guard min(a, b) <= 8 / effectiveZoomScale else { return nil }
            return a < b ? .pathStart : .pathEnd
        }

        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        for (handle, corner) in selectionHandleCenters(for: object) {
            if hypot(point.x - corner.x, point.y - corner.y) <= r {
                return handle
            }
        }
        return nil
    }

    private func counterHandleHitTest(point: CGPoint, counter: CounterObject) -> ResizeHandle? {
        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        let center = counterTipHandleCenter(for: counter)
        if hypot(point.x - center.x, point.y - center.y) <= r {
            return .counterTip
        }
        return nil
    }

    private func pathHandleHitTest(point: CGPoint, object: any PathEditableAnnotation) -> ResizeHandle? {
        let r = max(10 / max(zoomScale, 0.1), handleRadius + 4)
        for (handle, center) in pathHandleCenters(for: object) {
            if hypot(point.x - center.x, point.y - center.y) <= r {
                return handle
            }
        }
        return nil
    }

    // MARK: - Cursor Management

    override func hitTest(_ point: NSPoint) -> NSView? {
        if liveTextHandleHitTest(pointInView: point) != nil {
            return self
        }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        discardCursorRects()
        lastAppliedCursor = nil
        let cursor: NSCursor = currentTool == .select ? .arrow : .crosshair
        addCursorRect(visibleRect, cursor: cursor)
    }

    private func applyCursorIfNeeded(_ cursor: NSCursor) {
        if lastAppliedCursor === cursor && NSCursor.current === cursor {
            return
        }
        lastAppliedCursor = cursor
        cursorSetCount += 1
        cursor.set()
    }

    private func canCopyDrag(with flags: NSEvent.ModifierFlags) -> Bool {
        currentTool == .select && !isEditingText && acceptsPointerInput
            && flags.intersection([.command, .shift, .option, .control, .function]) == .option
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDragging else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil), flags: event.modifierFlags)
    }

    private func updateCursor(at pointInView: CGPoint, flags: NSEvent.ModifierFlags) {
        // Mouse-moved events can still reach this first-responder canvas while
        // the pointer is over SwiftUI toolbar controls. Do not let the canvas
        // leak its drawing cursor into non-canvas chrome.
        guard visibleRect.contains(pointInView) else {
            applyCursorIfNeeded(.arrow)
            return
        }

        if let handle = liveTextHandleHitTest(pointInView: pointInView) {
            applyCursorIfNeeded(cursorForHandle(handle))
            return
        }

        let point = toImagePoint(pointInView)
        guard let doc = document else { return }

        if let selected = doc.selectedObject {
            if let handle = handleHitTest(point: point, object: selected) {
                applyCursorIfNeeded(cursorForHandle(handle))
                return
            }
            if currentTool == .select, let counter = selected as? CounterObject,
               counterSelectionAction(at: point, counter: counter) != nil {
                applyCursorIfNeeded(.arrow)
                return
            }
        }

        if currentTool == .ruler {
            guard !isDragging, acceptsPointerInput else { return }
            if rulerSession?.isPanKeyHeld == true {
                applyCursorIfNeeded(.openHand)
                return
            }
            let hitsRuler = rulerAt(point, in: doc) != nil
            rulerSession?.hover(at: point, overMark: hitsRuler)
            applyCursorIfNeeded(hitsRuler ? .openHand : .crosshair)
        } else if currentTool == .select {
            let objects = doc.objects
            func cursor(for object: any AnnotationObject) -> NSCursor {
                if let mark = object as? RulerObject, let handle = handleHitTest(point: point, object: mark) {
                    return cursorForHandle(handle)
                }
                return canCopyDrag(with: flags) ? .dragCopy : .openHand
            }
            if let hovered = lastHoveredObjectRef,
               lastHoveredObjectIndex >= 0,
               lastHoveredObjectIndex < objects.count,
               objects[lastHoveredObjectIndex] === hovered,
               hovered.hitTest(point: point, threshold: 8) {
                applyCursorIfNeeded(cursor(for: hovered))
            } else if let hit = doc.objectAt(point: point) {
                lastHoveredObjectRef = hit
                lastHoveredObjectIndex = objects.lastIndex(where: { $0 === hit }) ?? -1
                applyCursorIfNeeded(cursor(for: hit))
            } else {
                lastHoveredObjectRef = nil
                lastHoveredObjectIndex = -1
                applyCursorIfNeeded(.arrow)
            }
        } else {
            lastHoveredObjectRef = nil
            lastHoveredObjectIndex = -1
            applyCursorIfNeeded(.crosshair)
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard copyDrag == nil else { return }
        applyCursorIfNeeded(.arrow)
        lastAppliedCursor = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    private static let diagonalNWSECursor: NSCursor = {
        if let img = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
            return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
        }
        return NSCursor.crosshair
    }()

    private static let diagonalNESWCursor: NSCursor = {
        if let img = NSImage(systemSymbolName: "arrow.up.right.and.arrow.down.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
            return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
        }
        return NSCursor.crosshair
    }()

    private static let transparencyCheckerColor: CGColor = {
        let tile: CGFloat = 8
        let patternSize = NSSize(width: tile * 2, height: tile * 2)
        let image = NSImage(size: patternSize, flipped: false) { _ in
            NSColor(white: 1.0, alpha: 1.0).setFill()
            NSRect(origin: .zero, size: patternSize).fill()
            NSColor(white: 0.85, alpha: 1.0).setFill()
            NSRect(x: 0, y: 0, width: tile, height: tile).fill()
            NSRect(x: tile, y: tile, width: tile, height: tile).fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }()

    private var activeCounterPreviewNumber: Int?

    private func cursorForHandle(_ handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            return NSCursor.openHand
        case .topLeft, .bottomRight:
            return Self.diagonalNWSECursor
        case .topRight, .bottomLeft:
            return Self.diagonalNESWCursor
        }
    }

    // MARK: - Dirty-Rect Invalidation & Drawing

    internal var hasSpotlightOverlay: Bool {
        if currentTool == .spotlight {
            return true
        }
        return document?.hasSpotlights ?? false
    }

    /// Converts an image-space mutation (`previous ∪ current`) into a clipped
    /// view-space dirty rect without Spotlight full-canvas fallback.
    private func viewDirtyRect(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?,
        extraViewPadding: CGFloat = 0
    ) -> CGRect {
        var combined = CGRect.null
        if let prev = previousImageRect, !prev.isNull, !prev.isEmpty {
            combined = combined.union(prev)
        }
        if let curr = currentImageRect, !curr.isNull, !curr.isEmpty {
            combined = combined.union(curr)
        }
        guard !combined.isNull, !combined.isEmpty else { return .zero }

        let scale = effectiveZoomScale
        let viewRect = CGRect(
            x: combined.origin.x * scale,
            y: combined.origin.y * scale,
            width: combined.size.width * scale,
            height: combined.size.height * scale
        )
        let pad = extraViewPadding + 2
        return viewRect.insetBy(dx: -pad, dy: -pad).integral.intersection(bounds)
    }

    /// Computes the view-space dirty rect for a static-layer mutation transitioning
    /// from `previousImageRect` to `currentImageRect`. Regular object edits and
    /// existing Spotlight hole adjustments stay local; pass `requiresFullCanvas: true`
    /// only for global transitions (first Spotlight added, last Spotlight removed, etc.).
    internal func dirtyRectForImageMutation(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?,
        extraViewPadding: CGFloat = 0,
        requiresFullCanvas: Bool = false
    ) -> CGRect {
        if requiresFullCanvas {
            return bounds
        }
        let expanded = expandedStaticImageRect(previous: previousImageRect, current: currentImageRect)
        return viewDirtyRect(
            previous: expanded.isNull ? nil : expanded,
            current: nil,
            extraViewPadding: extraViewPadding
        )
    }

    private func expandedStaticImageRect(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?
    ) -> CGRect {
        if let doc = document, doc.hasLoupes {
            return AnnotationRenderer.loupeAwareInvalidationRect(
                previous: previousImageRect,
                current: currentImageRect,
                in: doc.objects
            )
        }
        var combined = CGRect.null
        if let prev = previousImageRect, !prev.isNull, !prev.isEmpty {
            combined = combined.union(prev)
        }
        if let curr = currentImageRect, !curr.isNull, !curr.isEmpty {
            combined = combined.union(curr)
        }
        return combined
    }

    internal func applyLocalInvalidation(_ request: AnnotationLocalInvalidation) {
        if isDeferringZoomRasterization {
            commitPendingZoomRasterization(forceRedraw: true)
            return
        }
        if request.requiresFullStaticCanvas {
            invalidateStaticFullCanvas()
        } else if request.staticPrevious != nil || request.staticCurrent != nil {
            invalidateStaticImageMutation(
                previous: request.staticPrevious,
                current: request.staticCurrent
            )
        }
        if request.requiresFullDynamicCanvas {
            invalidateDynamicFullCanvas()
        } else if request.dynamicPrevious != nil || request.dynamicCurrent != nil {
            invalidateDynamicImageMutation(
                previous: request.dynamicPrevious,
                current: request.dynamicCurrent
            )
        }
    }

    internal func invalidateFullCanvas() {
        if isDeferringZoomRasterization {
            cancelPendingZoomRasterization()
            syncBackingLayers(forceSnapOverlays: true)
        }
        invalidateStaticFullCanvas()
        invalidateDynamicFullCanvas()
    }

    internal func invalidateDynamicFullCanvas() {
        dynamicInvalidationCount += 1
        lastInvalidatedDynamicRect = dynamicInteractionView.bounds.isEmpty ? bounds : dynamicInteractionView.bounds
        dynamicInteractionView.needsDisplay = true
    }

    internal func invalidateStaticFullCanvas() {
        fullCanvasInvalidationCount += 1
        lastInvalidatedOverlayRect = annotationOverlayView.bounds.isEmpty ? bounds : annotationOverlayView.bounds
        annotationOverlayView.needsDisplay = true
    }

    internal func invalidateCanvasRect(_ viewRect: CGRect) {
        if isDeferringZoomRasterization {
            commitPendingZoomRasterization(forceRedraw: true)
            return
        }
        let targetBounds = annotationOverlayView.bounds.isEmpty ? bounds : annotationOverlayView.bounds
        let clipped = viewRect.integral.intersection(targetBounds)
        guard !clipped.isNull, !clipped.isEmpty else { return }
        partialInvalidationCount += 1
        lastInvalidatedOverlayRect = clipped
        annotationOverlayView.setNeedsDisplay(clipped)
    }

    internal func invalidateDynamicRect(_ viewRect: CGRect) {
        if isDeferringZoomRasterization {
            commitPendingZoomRasterization(forceRedraw: true)
            return
        }
        let targetBounds = dynamicInteractionView.bounds.isEmpty ? bounds : dynamicInteractionView.bounds
        let clipped = viewRect.integral.intersection(targetBounds)
        guard !clipped.isNull, !clipped.isEmpty else { return }
        dynamicInvalidationCount += 1
        lastInvalidatedDynamicRect = clipped
        dynamicInteractionView.setNeedsDisplay(clipped)
    }

    internal func invalidateLiveTextEditorRect(_ viewRect: CGRect) {
        // Live text chrome & glyph trace live on `dynamicInteractionView` above
        // the static layer (and above any Spotlight dim), so typing/resizing
        // never needs to repaint static committed annotations.
        invalidateDynamicRect(viewRect)
    }

    private func invalidateForLiveTextEffectChange() {
        guard let editor = textEditor else { return }
        editor.invalidateCanvasTrace()
    }

    private func invalidateStaticImageMutation(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?,
        extraViewPadding: CGFloat = 0,
        requiresFullCanvas: Bool = false
    ) {
        if requiresFullCanvas {
            invalidateStaticFullCanvas()
            return
        }
        let expanded = expandedStaticImageRect(previous: previousImageRect, current: currentImageRect)
        let dirtyRect = viewDirtyRect(
            previous: expanded.isNull ? nil : expanded,
            current: nil,
            extraViewPadding: extraViewPadding
        )
        guard !dirtyRect.isNull, !dirtyRect.isEmpty else { return }
        invalidateCanvasRect(dirtyRect)
    }

    private func invalidateDynamicImageMutation(
        previous previousImageRect: CGRect?,
        current currentImageRect: CGRect?,
        extraViewPadding: CGFloat = 0
    ) {
        let dirtyRect = viewDirtyRect(
            previous: previousImageRect,
            current: currentImageRect,
            extraViewPadding: extraViewPadding
        )
        guard !dirtyRect.isNull, !dirtyRect.isEmpty else { return }
        invalidateDynamicRect(dirtyRect)
    }

    /// Conservative image-coordinate bounding rect covering every pixel
    /// `object.render(in:)` (or `SpotlightObject.renderDim`) can affect.
    internal static func renderBounds(for object: any AnnotationObject) -> CGRect {
        AnnotationRenderer.renderBounds(for: object)
    }

    private var rulerViewport: CGRect? {
        guard currentTool == .ruler, rulerSession?.isZoomed == true else { return nil }
        let scale = 1 / effectiveZoomScale
        return bounds.applying(CGAffineTransform(scaleX: scale, y: scale))
    }

    private func presentation(for ruler: RulerObject) -> RulerObject.Presentation? {
        rulerViewport.map { ruler.presentation(in: $0, zoomScale: effectiveZoomScale) }
    }

    private func rulerAt(_ point: CGPoint, in document: AnnotationDocument) -> RulerObject? {
        let threshold = 4 / effectiveZoomScale
        guard let viewport = rulerViewport else {
            return document.objectAt(point: point, threshold: threshold) as? RulerObject
        }
        // A label can change sides at a viewport boundary. The spatial index
        // contains export bounds, so query the viewport before testing the HUD.
        for object in document.objectsIntersecting(viewport).reversed() {
            if let ruler = object as? RulerObject {
                let visible = ruler.presentation(in: viewport, zoomScale: effectiveZoomScale)
                if visible.hitTest(point: point, threshold: threshold) { return ruler }
            } else if object.hitTest(point: point, threshold: threshold) {
                return nil
            }
        }
        return nil
    }

    private func drawRuler(_ mark: RulerObject, in ctx: CGContext) {
        if let visible = presentation(for: mark) {
            visible.render(in: ctx)
        } else {
            mark.render(in: ctx)
        }
    }

    internal func renderBounds(for object: any AnnotationObject) -> CGRect {
        if let ruler = object as? RulerObject, let visible = presentation(for: ruler) { return visible.bounds }
        return Self.renderBounds(for: object)
    }

    /// Image-coordinate bounds covering an object plus its selection chrome
    /// (dashed frame, corner/path handles, and counter action buttons) at the
    /// given `zoomScale`.
    internal static func interactiveBounds(
        for object: any AnnotationObject,
        isSelected: Bool,
        zoomScale: CGFloat
    ) -> CGRect {
        let base = renderBounds(for: object)
        guard isSelected, !base.isNull else { return base }

        let scale = max(zoomScale > 0 ? zoomScale : 1, 0.1)
        let chromeOutset = 16 / scale
        var result = base.union(
            selectionFrame(for: object.bounds, zoomScale: scale)
                .insetBy(dx: -chromeOutset, dy: -chromeOutset)
        )

        if let counter = object as? CounterObject {
            let tipCenter = counterTipHandleCenter(for: counter, zoomScale: scale)
            let tipRadius = 10 / scale
            result = result.union(CGRect(
                x: tipCenter.x - tipRadius,
                y: tipCenter.y - tipRadius,
                width: tipRadius * 2,
                height: tipRadius * 2
            ))
            result = result.union(
                counterDeleteButtonRect(for: counter, zoomScale: scale)
                    .insetBy(dx: -4 / scale, dy: -4 / scale)
            )
            result = result.union(
                counterStepButtonRect(for: counter, increment: false, zoomScale: scale)
                    .insetBy(dx: -4 / scale, dy: -4 / scale)
            )
            result = result.union(
                counterStepButtonRect(for: counter, increment: true, zoomScale: scale)
                    .insetBy(dx: -4 / scale, dy: -4 / scale)
            )
        } else if let pathObject = object as? any PathEditableAnnotation {
            let handlePad = 10 / scale
            for (_, center) in pathHandleCenters(for: pathObject) {
                result = result.union(CGRect(
                    x: center.x - handlePad,
                    y: center.y - handlePad,
                    width: handlePad * 2,
                    height: handlePad * 2
                ))
            }
        }

        return result
    }

    internal func interactiveBounds(for object: any AnnotationObject, isSelected: Bool) -> CGRect {
        if let ruler = object as? RulerObject, let visible = presentation(for: ruler) {
            let pad = isSelected ? 8 / effectiveZoomScale : 0
            return visible.bounds.insetBy(dx: -pad, dy: -pad)
        }
        return Self.interactiveBounds(for: object, isSelected: isSelected, zoomScale: effectiveZoomScale)
    }

    private func previewDirtyImageBounds(from start: CGPoint, to end: CGPoint) -> CGRect {
        if currentTool == .loupe {
            return renderBounds(for: makeLoupe(from: start, to: end))
        }
        if currentTool == .counter {
            let radius = currentStyle.lineWidth
            let tip = counterTip(from: start, to: end, radius: radius)
            let preview = CounterObject(
                center: start,
                tip: tip,
                number: activeCounterPreviewNumber ?? nextCounterNumber(),
                radius: radius,
                style: currentStyle
            )
            return renderBounds(for: preview)
        }

        let rect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        let pad = max(currentStyle.lineWidth, 4) + 6
        return rect.insetBy(dx: -pad, dy: -pad)
    }

    /// Renders only committed static annotations (plus Spotlight dimming) inside
    /// `dirtyRect`. High-resolution `sourceImage` is composited on GPU by
    /// `sourceImageLayer`; live previews, freehand strokes, selection handles, and
    /// inline text chrome render independently on `dynamicInteractionView`.
    internal func drawAnnotations(in dirtyRect: NSRect) {
        staticLayerDrawCount += 1
        let scale = effectiveZoomScale
        let overlayBounds = annotationOverlayView.bounds.isEmpty ? bounds : annotationOverlayView.bounds
        if !overlayBounds.isEmpty {
            hasRenderedOverlayContents = true
            overlayRenderedImageRect = CGRect(
                x: overlayBounds.minX / scale,
                y: overlayBounds.minY / scale,
                width: overlayBounds.width / scale,
                height: overlayBounds.height / scale
            )
            overlayRenderedZoomScale = scale
        }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.clip(to: dirtyRect)
        ctx.scaleBy(x: scale, y: scale)

        let dirtyImageRect = CGRect(
            x: dirtyRect.origin.x / scale,
            y: dirtyRect.origin.y / scale,
            width: dirtyRect.size.width / scale,
            height: dirtyRect.size.height / scale
        ).insetBy(dx: -2 / scale, dy: -2 / scale)

        lastDrawnObjectIDs.removeAll(keepingCapacity: true)

        if let doc = document {
            if doc.hasSpotlights, let img = sourceImage {
                SpotlightObject.renderDim(
                    for: doc.objects,
                    canvas: CGRect(
                        origin: canvasOrigin,
                        size: CGSize(width: bounds.width / scale, height: bounds.height / scale)
                    ).union(CGRect(x: 0, y: 0, width: img.width, height: img.height)),
                    in: ctx
                )
            }

            // Query the document's spatial index so partial dirty-rect redraws only visit
            // objects near `dirtyImageRect` in exact bottom-to-top z-order.
            let renderPad = doc.maxRenderOutset
            let candidates = doc.objectsIntersecting(
                (rulerViewport ?? dirtyImageRect).insetBy(dx: -renderPad, dy: -renderPad)
            )

            // Lazily materialize `visibleObjects` only when a LoupeObject actually intersects
            // `dirtyImageRect`, avoiding per-draw array allocations on the common path.
            var cachedVisibleObjects: [any AnnotationObject]?
            for object in candidates {
                if let text = object as? TextObject, text === editingOriginalObject {
                    continue
                }
                if object is SpotlightObject || object.id == rulerEdit?.original.id {
                    continue
                }

                guard renderBounds(for: object).intersects(dirtyImageRect) else {
                    continue
                }
                lastDrawnObjectIDs.append(object.id)
                if let pixelate = object as? PixelateObject, let src = sourceImage {
                    let isInteractive = isDragging && dragObjectID == pixelate.id
                    let isAdjustingIntensity = isAdjustingStyle && doc.selectedObjectID == pixelate.id
                    pixelate.renderWithSource(
                        in: ctx,
                        sourceImage: src,
                        isInteractive: isInteractive,
                        isAdjustingIntensity: isAdjustingIntensity
                    )
                } else if let loupe = object as? LoupeObject, let src = sourceImage {
                    let visibleObjects: [any AnnotationObject]
                    if let cached = cachedVisibleObjects {
                        visibleObjects = cached
                    } else {
                        let built = doc.objects.filter { candidate in
                            if let text = candidate as? TextObject, text === editingOriginalObject {
                                return false
                            }
                            return !(candidate is SpotlightObject)
                        }
                        cachedVisibleObjects = built
                        visibleObjects = built
                    }
                    let currentVisibleIndex = visibleObjects.firstIndex(where: { $0 === loupe }) ?? visibleObjects.count
                    AnnotationRenderer.drawLoupe(
                        loupe,
                        at: currentVisibleIndex,
                        in: visibleObjects,
                        sourceImage: src,
                        in: ctx,
                        isInteractive: isDragging && dragObjectID == loupe.id
                    )
                } else if let ruler = object as? RulerObject {
                    drawRuler(ruler, in: ctx)
                } else {
                    object.render(in: ctx)
                }
            }
        }

        ctx.restoreGState()
    }

    /// Renders transient interaction elements on the dedicated transparent
    /// `dynamicInteractionView` above committed static annotations:
    /// active freehand / smart-highlighter stroke, selection frame & handles,
    /// creation drag previews, and live inline text chrome.
    internal func drawDynamicInteraction(in dirtyRect: NSRect) {
        dynamicLayerDrawCount += 1
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = effectiveZoomScale

        ctx.saveGState()
        ctx.clip(to: dirtyRect)
        ctx.scaleBy(x: scale, y: scale)

        let dirtyImageRect = CGRect(
            x: dirtyRect.origin.x / scale,
            y: dirtyRect.origin.y / scale,
            width: dirtyRect.size.width / scale,
            height: dirtyRect.size.height / scale
        ).insetBy(dx: -2 / scale, dy: -2 / scale)

        if let doc = document {
            if let freehand = activeFreehand,
               renderBounds(for: freehand).intersects(dirtyImageRect) {
                freehand.render(in: ctx)
            }

            if currentTool == .ruler, let preview = rulerSession?.preview {
                drawRulerPreview(preview, in: ctx, scale: scale)
            }

            if let edit = rulerEdit {
                drawRuler(edit.draft, in: ctx)
                drawEndpointHandles(ctx: ctx, endpoints: edit.draft.visibleEndpoints(in: rulerViewport))
            } else if let selected = doc.selectedObject {
                if let text = selected as? TextObject, text === editingOriginalObject {
                    // The live inline editor draws matching selection chrome below.
                } else if interactiveBounds(for: selected, isSelected: true).intersects(dirtyImageRect) {
                    if let counter = selected as? CounterObject {
                        drawCounterSelectionChrome(ctx: ctx, counter: counter)
                    } else if let pathObject = selected as? any PathEditableAnnotation {
                        drawPathSelectionHandles(ctx: ctx, object: pathObject)
                    } else if let ruler = selected as? RulerObject {
                        drawEndpointHandles(ctx: ctx, endpoints: ruler.visibleEndpoints(in: rulerViewport))
                    } else {
                        drawSelectionHandles(ctx: ctx, object: selected)
                    }
                }
            }

            if let drag = previewDrag,
               isDragging, activeResizeHandle == nil,
               currentTool != .select, currentTool != .ruler, currentTool != .freehand, currentTool != .text, currentTool != .highlighter {
                let previewRect = previewDirtyImageBounds(from: drag.start, to: drag.end)
                if previewRect.intersects(dirtyImageRect) {
                    drawPreview(ctx: ctx, from: drag.start, to: drag.end)
                }
            }
        }

        ctx.restoreGState()

        if let editor = textEditor,
           AnnotationTextEditor.canvasChromeDirtyRect(for: editor.viewBoxFrame).intersects(dirtyRect) {
            drawLiveTextEditorChrome()
        }
    }

    private func drawLiveTextEditorChrome() {
        guard let editor = textEditor else { return }
        let boxFrame = editor.viewBoxFrame
        guard !boxFrame.isEmpty else { return }

        let pillRect = boxFrame.insetBy(dx: -4, dy: -4)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
        if let fillColor = editor.fillColor {
            fillColor.setFill()
            path.fill()
        } else {
            NSColor.black.withAlphaComponent(0.08).setFill()
            path.fill()
        }

        if let outlineColor = editor.boxOutlineColor {
            outlineColor.setStroke()
            path.lineWidth = 2
            path.stroke()
        }

        editor.drawGlyphTraceBehindText()

        NSColor.controlAccentColor.withAlphaComponent(0.82).setStroke()
        let selection = NSBezierPath(rect: boxFrame)
        selection.lineWidth = 1
        selection.setLineDash([4, 3], count: 2, phase: 0)
        selection.stroke()

        let handleSize: CGFloat = 8
        for (_, center) in liveTextHandleCenters(boxFrame: boxFrame) {
            let rect = CGRect(
                x: center.x - handleSize / 2,
                y: center.y - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1.5
            border.stroke()
        }
    }

    private func drawRulerPreview(_ mark: RulerObject, in ctx: CGContext, scale: CGFloat) {
        defer { drawRuler(mark, in: ctx) }
        guard rulerSession?.isManualDrag != true else { return }
        ctx.saveGState()
        let horizontal = mark.start.y == mark.end.y
        let dx: CGFloat = horizontal ? 0 : 36 / scale
        let dy: CGFloat = horizontal ? 36 / scale : 0
        ctx.setLineDash(phase: 0, lengths: [3 / scale, 3 / scale])
        ctx.setLineWidth(1 / scale)
        ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.8).cgColor)
        for p in [mark.start, mark.end] {
            ctx.move(to: CGPoint(x: p.x - dx, y: p.y - dy))
            ctx.addLine(to: CGPoint(x: p.x + dx, y: p.y + dy))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawEndpointHandles(ctx: CGContext, endpoints: (start: CGPoint?, end: CGPoint?)) {
        ctx.saveGState()
        let scale = max(zoomScale, 0.1)
        let endpointSize: CGFloat = 8 / scale
        let lw: CGFloat = 1.5 / scale
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        for case let center? in [endpoints.start, endpoints.end] {
            let rect = CGRect(
                x: center.x - endpointSize / 2,
                y: center.y - endpointSize / 2,
                width: endpointSize,
                height: endpointSize
            )
            ctx.setFillColor(accent)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(lw)
            ctx.strokeEllipse(in: rect.insetBy(dx: lw / 2, dy: lw / 2))
        }
        ctx.restoreGState()
    }

    private func drawPathSelectionHandles(ctx: CGContext, object: any PathEditableAnnotation) {
        ctx.saveGState()

        let scale = max(zoomScale, 0.1)
        let controlSize: CGFloat = 7 / scale
        let lw: CGFloat = 1.5 / scale
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        let controlFill = NSColor.white.withAlphaComponent(0.92).cgColor

        if let controlPoint = object.controlPoint {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
            ctx.setLineWidth(1 / scale)
            ctx.setLineDash(phase: 0, lengths: [3 / scale, 4 / scale])
            ctx.move(to: object.start)
            ctx.addLine(to: controlPoint)
            ctx.addLine(to: object.end)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        drawEndpointHandles(ctx: ctx, endpoints: (object.start, object.end))

        let controlPoint = object.controlPoint ?? pathMidpoint(object)
        let controlRect = CGRect(
            x: controlPoint.x - controlSize / 2,
            y: controlPoint.y - controlSize / 2,
            width: controlSize,
            height: controlSize
        )
        ctx.setFillColor(controlFill)
        ctx.fillEllipse(in: controlRect)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(lw)
        ctx.strokeEllipse(in: controlRect.insetBy(dx: lw / 2, dy: lw / 2))

        ctx.restoreGState()
    }

    private func drawCounterSelectionChrome(ctx: CGContext, counter: CounterObject) {
        drawSelectionHandles(ctx: ctx, object: counter)

        ctx.saveGState()
        let scale = max(zoomScale, 0.1)
        let handleSize: CGFloat = 8 / scale
        let lw: CGFloat = 1.5 / scale
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        let fill = NSColor.white.withAlphaComponent(0.92).cgColor
        let tipCenter = counterTipHandleCenter(for: counter)

        if !counter.hasArrow {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
            ctx.setLineWidth(1 / scale)
            ctx.setLineDash(phase: 0, lengths: [3 / scale, 4 / scale])
            ctx.move(to: counter.center)
            ctx.addLine(to: tipCenter)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        let tipRect = CGRect(
            x: tipCenter.x - handleSize / 2,
            y: tipCenter.y - handleSize / 2,
            width: handleSize,
            height: handleSize
        )
        ctx.setFillColor(fill)
        ctx.fillEllipse(in: tipRect)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(lw)
        ctx.strokeEllipse(in: tipRect.insetBy(dx: lw / 2, dy: lw / 2))

        drawActionButton(ctx: ctx, rect: counterDeleteButtonRect(for: counter), kind: .xmark)
        drawActionButton(
            ctx: ctx,
            rect: counterStepButtonRect(for: counter, increment: false),
            kind: .minus,
            enabled: counter.number > 1
        )
        drawActionButton(ctx: ctx, rect: counterStepButtonRect(for: counter, increment: true), kind: .plus)
        ctx.restoreGState()
    }

    private static func pathHandleCenters(for object: any PathEditableAnnotation) -> [(ResizeHandle, CGPoint)] {
        [
            (.pathStart, object.start),
            (.pathEnd, object.end),
            (.pathControl, object.controlPoint ?? pathMidpoint(object)),
        ]
    }

    private func pathHandleCenters(for object: any PathEditableAnnotation) -> [(ResizeHandle, CGPoint)] {
        Self.pathHandleCenters(for: object)
    }

    private static func pathMidpoint(_ object: any PathEditableAnnotation) -> CGPoint {
        CGPoint(x: (object.start.x + object.end.x) / 2, y: (object.start.y + object.end.y) / 2)
    }

    private func pathMidpoint(_ object: any PathEditableAnnotation) -> CGPoint {
        Self.pathMidpoint(object)
    }

    private static func counterTipHandleCenter(for counter: CounterObject, zoomScale: CGFloat) -> CGPoint {
        if let tip = counter.tip {
            return tip
        }
        let offset = counter.radius + CounterObject.arrowClearance + 4 / max(zoomScale, 0.1)
        return CGPoint(x: counter.center.x, y: counter.center.y - offset)
    }

    private func counterTipHandleCenter(for counter: CounterObject) -> CGPoint {
        Self.counterTipHandleCenter(for: counter, zoomScale: zoomScale)
    }

    private func drawSelectionHandles(ctx: CGContext, object: any AnnotationObject) {
        ctx.saveGState()

        let scale = max(zoomScale, 0.1)
        let hs: CGFloat = 4 / scale
        let lw: CGFloat = 1 / scale
        let selColor = NSColor.controlAccentColor.withAlphaComponent(0.78).cgColor
        let frame = selectionFrame(for: object.bounds)

        // Selection border
        ctx.setStrokeColor(selColor)
        ctx.setLineWidth(lw)
        ctx.setLineDash(phase: 0, lengths: [4 / scale, 3 / scale])
        if object is LoupeObject {
            ctx.strokeEllipse(in: frame)
        } else {
            ctx.stroke(frame)
        }
        ctx.setLineDash(phase: 0, lengths: [])

        // Corner handles
        for (_, corner) in selectionHandleCenters(for: object) {
            let r = CGRect(x: corner.x - hs, y: corner.y - hs, width: hs * 2, height: hs * 2)
            ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor)
            ctx.fillEllipse(in: r)
            ctx.setStrokeColor(selColor)
            ctx.setLineWidth(lw)
            ctx.strokeEllipse(in: r)
        }

        ctx.restoreGState()
    }

    private static func selectionFrame(for bounds: CGRect, zoomScale: CGFloat) -> CGRect {
        let outset = 6 / max(zoomScale, 0.1)
        return bounds.insetBy(dx: -outset, dy: -outset)
    }

    private func selectionFrame(for bounds: CGRect) -> CGRect {
        Self.selectionFrame(for: bounds, zoomScale: zoomScale)
    }

    private func selectionHandleCenters(for object: any AnnotationObject) -> [(ResizeHandle, CGPoint)] {
        var frame = selectionFrame(for: object.bounds)
        if object is LoupeObject {
            // On the round selection border, at its diagonals.
            let inset = frame.width / 2 * (1 - 0.5.squareRoot())
            frame = frame.insetBy(dx: inset, dy: inset)
        }
        return [
            (.topLeft, CGPoint(x: frame.minX, y: frame.minY)),
            (.topRight, CGPoint(x: frame.maxX, y: frame.minY)),
            (.bottomLeft, CGPoint(x: frame.minX, y: frame.maxY)),
            (.bottomRight, CGPoint(x: frame.maxX, y: frame.maxY)),
        ]
    }

    private static func counterDeleteButtonRect(for counter: CounterObject, zoomScale: CGFloat) -> CGRect {
        let scale = max(zoomScale, 0.1)
        let size = 22 / scale
        let frame = selectionFrame(for: counter.bounds, zoomScale: scale)
        return CGRect(
            x: frame.maxX + 5 / scale,
            y: frame.minY - size / 2,
            width: size,
            height: size
        )
    }

    private func counterDeleteButtonRect(for counter: CounterObject) -> CGRect {
        Self.counterDeleteButtonRect(for: counter, zoomScale: zoomScale)
    }

    private static func counterStepButtonRect(
        for counter: CounterObject,
        increment: Bool,
        zoomScale: CGFloat
    ) -> CGRect {
        let scale = max(zoomScale, 0.1)
        let size = 20 / scale
        let gap = 4 / scale
        let centerX = increment
            ? counter.center.x + gap / 2 + size / 2
            : counter.center.x - gap / 2 - size / 2
        let centerY = counter.center.y + counter.radius + 8 / scale + size / 2
        return CGRect(x: centerX - size / 2, y: centerY - size / 2, width: size, height: size)
    }

    private func counterStepButtonRect(for counter: CounterObject, increment: Bool) -> CGRect {
        Self.counterStepButtonRect(for: counter, increment: increment, zoomScale: zoomScale)
    }

    private enum CounterActionButtonKind {
        case xmark, plus, minus
    }

    private func drawActionButton(
        ctx: CGContext,
        rect: CGRect,
        kind: CounterActionButtonKind,
        enabled: Bool = true
    ) {
        let scale = max(zoomScale, 0.1)
        let alpha: CGFloat = enabled ? 1 : 0.4
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = rect.width / 2

        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0.12, alpha: 0.94 * alpha).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9 * alpha).cgColor)
        ctx.setLineWidth(1.4 / scale)
        ctx.strokeEllipse(in: rect.insetBy(dx: 0.7 / scale, dy: 0.7 / scale))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96 * alpha).cgColor)
        ctx.setLineWidth(1.7 / scale)
        ctx.setLineCap(.round)

        let glyph = radius * 0.42
        switch kind {
        case .xmark:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y + glyph))
            ctx.move(to: CGPoint(x: center.x + glyph, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x - glyph, y: center.y + glyph))
        case .plus:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y))
            ctx.move(to: CGPoint(x: center.x, y: center.y - glyph))
            ctx.addLine(to: CGPoint(x: center.x, y: center.y + glyph))
        case .minus:
            ctx.move(to: CGPoint(x: center.x - glyph, y: center.y))
            ctx.addLine(to: CGPoint(x: center.x + glyph, y: center.y))
        }

        ctx.strokePath()
        ctx.restoreGState()
    }

    private func counterSelectionAction(at point: CGPoint, counter: CounterObject) -> SelectionAction? {
        if counterDeleteButtonRect(for: counter).contains(point) {
            return .delete
        }
        if counterStepButtonRect(for: counter, increment: false).contains(point) {
            return .decrementCounter
        }
        if counterStepButtonRect(for: counter, increment: true).contains(point) {
            return .incrementCounter
        }
        return nil
    }

    private func liveTextHandleCenters(boxFrame: CGRect) -> [(ResizeHandle, CGPoint)] {
        [
            (.topLeft, CGPoint(x: boxFrame.minX, y: boxFrame.minY)),
            (.topRight, CGPoint(x: boxFrame.maxX, y: boxFrame.minY)),
            (.bottomLeft, CGPoint(x: boxFrame.minX, y: boxFrame.maxY)),
            (.bottomRight, CGPoint(x: boxFrame.maxX, y: boxFrame.maxY)),
        ]
    }

    private func liveTextHandleHitTest(pointInView: CGPoint) -> ResizeHandle? {
        guard let editor = textEditor else { return nil }
        let hitRadius: CGFloat = 12
        for (handle, center) in liveTextHandleCenters(boxFrame: editor.viewBoxFrame) {
            if hypot(pointInView.x - center.x, pointInView.y - center.y) <= hitRadius {
                return handle
            }
        }
        return nil
    }

    /// The start and end of a creation drag after Shift / center-lock
    /// constraints. Both the live preview and the committed object go through
    /// this, so a centered square preview can never commit as a corner square.
    private func constrainedCreationDrag(
        from start: CGPoint,
        to end: CGPoint
    ) -> (start: CGPoint, end: CGPoint) {
        guard squareLock else { return (start: start, end: end) }
        return AnnotationDragConstraint.constrainedDrag(
            from: start,
            to: end,
            tool: currentTool,
            centerLock: centerLock.gesture.isHeld
        )
    }

    /// The endpoint the in-progress preview is drawn to: the live pointer
    /// position with the active tool's Shift constraint applied. Internal so
    /// interaction tests can assert on what the user sees mid-drag.
    var previewDrag: (start: CGPoint, end: CGPoint)? {
        guard let start = dragStart, let current = dragCurrent else { return nil }
        return constrainedCreationDrag(from: start, to: current)
    }

    var previewDragStart: CGPoint? { previewDrag?.start }

    var previewDragEnd: CGPoint? { previewDrag?.end }

    /// The loupe being drawn, shown live with its enlarged content.
    private var previewLoupe: LoupeObject? {
        guard currentTool == .loupe, isDragging, activeResizeHandle == nil, let drag = previewDrag else { return nil }
        return makeLoupe(from: drag.start, to: drag.end)
    }

    /// A loupe centered where the drag began and reaching to the pointer. A click, or a drag
    /// too short to give a usable circle, makes one of a comfortable size instead.
    private func makeLoupe(from start: CGPoint, to end: CGPoint) -> LoupeObject {
        let dragged = hypot(end.x - start.x, end.y - start.y)
        let isTooSmall = dragged < max(LoupeObject.minimumRadius, 12 / max(zoomScale, 0.1))
        return LoupeObject(
            center: start,
            radius: isTooSmall ? 60 / max(zoomScale, 0.1) : dragged,
            magnification: loupeMagnification,
            style: currentStyle
        )
    }

    private func drawPreview(ctx: CGContext, from start: CGPoint, to end: CGPoint) {
        ctx.saveGState()
        ctx.setStrokeColor(currentStyle.color.cgColor)
        ctx.setLineWidth(currentStyle.lineWidth)
        ctx.setAlpha(0.6)

        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))

        switch currentTool {
        case .arrow, .line: ctx.move(to: start); ctx.addLine(to: end); ctx.strokePath()
        case .rectangle, .spotlight: ctx.stroke(rect)
        case .ellipse: ctx.strokeEllipse(in: rect)
        case .pixelate: ctx.setFillColor(CGColor(gray: 0.5, alpha: 0.3)); ctx.fill(rect)
        case .counter:
            let tip = counterTip(from: start, to: end, radius: currentStyle.lineWidth)
            let number = activeCounterPreviewNumber ?? nextCounterNumber()
            CounterObject(center: start, tip: tip, number: number, radius: currentStyle.lineWidth, style: currentStyle)
                .render(in: ctx)
        case .loupe:
            if let loupe = previewLoupe, let src = sourceImage, let doc = document {
                let visibleObjects = doc.objects.filter { object in
                    if let text = object as? TextObject, text === editingOriginalObject {
                        return false
                    }
                    return !(object is SpotlightObject)
                }
                ctx.setAlpha(1.0)
                AnnotationRenderer.drawLoupe(
                    loupe,
                    at: visibleObjects.count,
                    in: visibleObjects + [loupe],
                    sourceImage: src,
                    in: ctx,
                    isInteractive: true
                )
            }
        default: break
        }
        ctx.restoreGState()
    }

    private func counterTip(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> CGPoint? {
        let distance = hypot(end.x - start.x, end.y - start.y)
        return distance >= radius + CounterObject.arrowClearance ? end : nil
    }

    // MARK: - Mouse Handling

    private func beginRulerEdit(
        _ mark: RulerObject, handle: ResizeHandle?, atWindowPoint press: CGPoint, in doc: AnnotationDocument
    ) {
        guard let draft = mark.copy() as? RulerObject else { return }
        let previous = doc.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
        let selectionChanged = doc.selectedObjectID != mark.id
        doc.selectObject(id: mark.id)
        rulerEdit = RulerEdit(
            original: mark, draft: draft, handle: handle,
            gesture: RulerDrag(start: press, zoomScale: effectiveZoomScale)
        )
        rulerSession?.isEditingMark = true
        rulerSession?.selectMark(mark)
        if selectionChanged { onDocumentChanged?() }
        invalidateStaticImageMutation(previous: renderBounds(for: mark), current: nil)
        invalidateDynamicImageMutation(previous: previous, current: interactiveBounds(for: draft, isSelected: true))
        applyCursorIfNeeded(handle.map(cursorForHandle) ?? .closedHand)
    }

    private func updateRulerEdit(atWindowPoint point: CGPoint) {
        guard let draft = rulerEdit?.draft else { return }
        let previous = interactiveBounds(for: draft, isSelected: true)
        rulerEdit?.update(atWindowPoint: point)
        rulerSession?.syncSelection(draft: draft)
        invalidateDynamicImageMutation(previous: previous, current: interactiveBounds(for: draft, isSelected: true))
    }

    private func finishRulerEdit(_ edit: RulerEdit, commit: Bool) {
        let original = edit.original, draft = edit.draft
        let previous = interactiveBounds(for: draft, isSelected: true)
        rulerEdit = nil
        rulerSession?.isEditingMark = false
        isDragging = false
        dragStart = nil
        dragCurrent = nil
        if commit, let document, document.selectedObject === original,
           draft.start != original.start || draft.end != original.end {
            document.beginDrag()
            original.setEndpoints(start: draft.start, end: draft.end)
            document.endDrag()
            if original.bounds.isNull { document.clearSelection() }
            onDocumentChanged?()
        }
        rulerSession?.syncSelection()
        invalidateStaticImageMutation(previous: nil, current: renderBounds(for: original))
        invalidateDynamicImageMutation(previous: previous, current: interactiveBounds(for: original, isSelected: true))
    }

    func handleEscapeDuringDrag() -> Bool {
        guard !isEffectivelyInteractionDisabled else { return false }
        // The drag is already reflected in the document. Escape can still deselect it.
        finishInterruptedDrag()
        guard rulerEdit != nil else { return false }
        if let rulerSession {
            rulerSession.cancelGesture()
        } else {
            resetRulerDrag()
        }
        return true
    }

    /// Capture cancels in its session before updateNSView. Only Studio owns a local draft here.
    private func cancelStudioRulerEdit() {
        if rulerSession == nil, let rulerEdit { finishRulerEdit(rulerEdit, commit: false) }
    }

    private func resetRulerDrag() {
        endCopyDrag()
        if let rulerEdit {
            finishRulerEdit(rulerEdit, commit: false)
        } else if rulerSession?.isInteracting == true {
            isDragging = false
            dragStart = nil
            dragCurrent = nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        finishInterruptedDrag()
        guard acceptsPointerInput else { return }
        let wantsCopy = canCopyDrag(with: event.modifierFlags)
        if isDeferringZoomRasterization {
            commitPendingZoomRasterization(forceRedraw: true)
        }
        // If we're currently editing a text object, any click *outside* the
        // editor commits the edit; clicks inside are forwarded to the editor.
        if let editor = textEditor {
            let pointInSelf = convert(event.locationInWindow, from: nil)
            if let handle = liveTextHandleHitTest(pointInView: pointInSelf) {
                isResizingTextEditor = true
                isDragging = true
                textEditorResizeHandle = handle
                textEditorResizeStart = toImagePoint(pointInSelf)
                textEditorOriginalBounds = CGRect(origin: editor.imageOrigin, size: editor.boxSize)
                applyCursorIfNeeded(cursorForHandle(handle))
                editor.invalidateCanvasTrace()
                return
            }
            if editor.containsCanvasPoint(pointInSelf) {
                editor.focusTextView()
                return
            } else {
                let wasEditingWithTextTool = currentTool == .text
                commitTextEditing()
                if wasEditingWithTextTool {
                    // Clicking outside while using the sticky Text tool commits
                    // the active box without immediately spawning an empty box
                    // on the same click. The tool stays `.text` so the next
                    // click starts a fresh text annotation.
                    window?.makeKey()
                    return
                }
                // Fall through for non-text tools (e.g. double-click re-edit
                // in `.select` mode, or after switching tools mid-edit) so the
                // click still selects or starts drawing immediately.
            }
        }

        // Make sure we own keyboard focus so subsequent keyDown events
        // (Delete, etc.) actually reach us. Safe to call even if we already are.
        window?.makeKey()
        window?.makeFirstResponder(self)

        guard let doc = document else { return }
        if currentTool == .ruler, rulerSession?.beginPan(at: event.locationInWindow) == true {
            applyCursorIfNeeded(.closedHand)
            return
        }
        let point = toImagePoint(convert(event.locationInWindow, from: nil))
        dragStart = point
        dragCurrent = point
        squareLock = event.modifierFlags.contains(.shift)
        centerLock.gesture = centerLockForPress(event.modifierFlags, squareCenterLockShortcut)
        isDragging = true
        lastPreviewDirtyImageRect = nil
        hasBegunObjectDrag = false
        activeResizeHandle = nil
        resizeOriginalTextFontSize = nil
        resizeOriginalFreehandPoints = nil
        resizeOriginalEndpoints = nil
        resizeOriginalLineControlPoint = nil

        if let selected = doc.selectedObject,
           let handle = handleHitTest(point: point, object: selected) {
            if let mark = selected as? RulerObject {
                beginRulerEdit(mark, handle: handle, atWindowPoint: event.locationInWindow, in: doc)
                return
            }
            activeResizeHandle = handle
            resizeOriginalBounds = selected.bounds
            resizeOriginalFreehandPoints = (selected as? FreehandObject)?.points
            if let arrow = selected as? ArrowObject {
                resizeOriginalEndpoints = (arrow.start, arrow.end)
                resizeOriginalLineControlPoint = arrow.controlPoint ?? pathMidpoint(arrow)
            } else if let line = selected as? LineObject {
                resizeOriginalEndpoints = (line.start, line.end)
                resizeOriginalLineControlPoint = line.controlPoint ?? pathMidpoint(line)
            }
            if let text = selected as? TextObject {
                resizeOriginalTextFontSize = text.fontSize
            } else if let pixelate = selected as? PixelateObject, let src = sourceImage {
                PixelateObject.prewarmInteractiveCache(
                    for: src,
                    blockSize: pixelate.blockSize,
                    mode: pixelate.mode
                )
            }
            dragObjectID = selected.id
            dragObjectRef = selected
            applyCursorIfNeeded(cursorForHandle(handle))
            invalidateDynamicImageMutation(
                previous: interactiveBounds(for: selected, isSelected: true),
                current: nil
            )
            return
        }

        if let selected = doc.selectedObject as? CounterObject,
           let action = counterSelectionAction(at: point, counter: selected) {
            let oldStaticRect = renderBounds(for: selected)
            let oldRect = interactiveBounds(for: selected, isSelected: true)
            isDragging = false
            dragStart = nil
            dragCurrent = nil
            switch action {
            case .delete:
                doc.removeSelected()
                invalidateStaticImageMutation(previous: oldStaticRect, current: nil)
                invalidateDynamicImageMutation(previous: oldRect, current: nil)
            case .incrementCounter:
                doc.beginDrag()
                selected.number += 1
                doc.endDrag()
                invalidateStaticImageMutation(previous: oldStaticRect, current: renderBounds(for: selected))
                invalidateDynamicImageMutation(previous: oldRect, current: interactiveBounds(for: selected, isSelected: true))
            case .decrementCounter:
                guard selected.number > 1 else {
                    invalidateDynamicImageMutation(previous: oldRect, current: oldRect)
                    return
                }
                doc.beginDrag()
                selected.number -= 1
                doc.endDrag()
                invalidateStaticImageMutation(previous: oldStaticRect, current: renderBounds(for: selected))
                invalidateDynamicImageMutation(previous: oldRect, current: interactiveBounds(for: selected, isSelected: true))
            }
            onDocumentChanged?()
            return
        }

        let previousSelectedRect = doc.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }

        if currentTool == .ruler || currentTool == .select {
            let hit: (any AnnotationObject)? = currentTool == .ruler ? rulerAt(point, in: doc) : doc.objectAt(point: point)
            if let mark = hit as? RulerObject {
                let handle = handleHitTest(point: point, object: mark)
                if !wantsCopy || handle != nil {
                    beginRulerEdit(mark, handle: handle, atWindowPoint: event.locationInWindow, in: doc)
                    return
                }
            }
            // Double-click a TextObject → enter inline edit mode.
            if event.clickCount == 2, let text = hit as? TextObject {
                isDragging = false
                beginTextEditing(at: text.origin, existing: text)
                return
            }

            // Then check object body for move
            if let obj = hit {
                doc.selectObject(id: obj.id)
                dragObjectID = obj.id
                dragObjectRef = obj
                if wantsCopy {
                    let ruler = obj as? RulerObject
                    copyDrag = CopyDrag(press: event.locationInWindow, zoomScale: effectiveZoomScale, ruler: ruler)
                    if let ruler { rulerSession?.selectMark(ruler) }
                }
                if let pixelate = obj as? PixelateObject, let src = sourceImage {
                    PixelateObject.prewarmInteractiveCache(
                        for: src,
                        blockSize: pixelate.blockSize,
                        mode: pixelate.mode
                    )
                }
                applyCursorIfNeeded(wantsCopy ? .dragCopy : .closedHand)
                invalidateDynamicImageMutation(
                    previous: previousSelectedRect,
                    current: interactiveBounds(for: obj, isSelected: true)
                )
            } else {
                doc.clearSelection()
                dragObjectID = nil
                dragObjectRef = nil
                invalidateDynamicImageMutation(previous: previousSelectedRect, current: nil)
                if currentTool == .ruler {
                    if previousSelectedRect != nil { onDocumentChanged?() }
                    rulerSession?.begin(at: point)
                }
            }
        } else if currentTool == .freehand || currentTool == .highlighter {
            // Smart highlighter: if starting on a text line, snap to it.
            highlighterSnapRect = nil
            if currentTool == .highlighter {
                // Use a slightly expanded region for easier hit detection
                for region in textRegions {
                    let expanded = region.insetBy(dx: 0, dy: -region.height * 0.3)
                    if expanded.contains(point) {
                        highlighterSnapRect = region
                        break
                    }
                }
            }
            let startPoint: CGPoint
            if let snap = highlighterSnapRect {
                startPoint = CGPoint(x: point.x, y: snap.midY)
            } else {
                startPoint = point
            }
            let freehand = FreehandObject(points: [startPoint], style: currentStyle)
            activeFreehand = freehand
            invalidateDynamicImageMutation(previous: nil, current: renderBounds(for: freehand))
        } else if currentTool == .counter {
            activeCounterPreviewNumber = nextCounterNumber()
            let previewRect = previewDirtyImageBounds(from: point, to: point)
            lastPreviewDirtyImageRect = previewRect
            invalidateDynamicImageMutation(previous: nil, current: previewRect)
        } else {
            activeCounterPreviewNumber = nil
            if currentTool != .text {
                let previewRect = previewDirtyImageBounds(from: point, to: point)
                lastPreviewDirtyImageRect = previewRect
                invalidateDynamicImageMutation(previous: nil, current: previewRect)
            }
        }
    }

    private func updateCopyDrag(_ drag: CopyDrag, at point: CGPoint) {
        guard acceptsPointerInput, let document, let target = document.selectedObject, target === dragObjectRef else {
            endCopyDrag()
            return
        }
        let dx = point.x - drag.press.x, dy = drag.press.y - point.y
        guard drag.appliedOffset != nil || hypot(dx, dy) > 3 else { return }
        let delta = CGSize(width: dx / drag.zoomScale, height: dy / drag.zoomScale)
        let offset = drag.ruler?.constrainedTranslation(delta, within: document.imageSize) ?? delta
        guard drag.appliedOffset != offset else { return }
        let oldStatic = renderBounds(for: target)
        let oldSelection = interactiveBounds(for: target, isSelected: true)
        let copy: any AnnotationObject
        if let previous = drag.appliedOffset {
            copy = target
            copy.move(by: CGSize(width: offset.width - previous.width, height: offset.height - previous.height))
        } else {
            // The insertion owns the whole undo step, including all subsequent movement.
            guard document.duplicateSelected(by: offset), let inserted = document.selectedObject else { return }
            copy = inserted
            dragObjectID = copy.id
            dragObjectRef = copy
        }
        copyDrag?.appliedOffset = offset
        if drag.ruler != nil { rulerSession?.syncSelection() }
        invalidateStaticImageMutation(previous: oldStatic, current: renderBounds(for: copy))
        invalidateDynamicImageMutation(previous: oldSelection, current: interactiveBounds(for: copy, isSelected: true))
    }

    private func finishInterruptedDrag() {
        if endCopyDrag() { return }
        if let target = dragObjectRef {
            // Seal any movement and invalidate prepared exports even if a sheet swallows mouseUp.
            finishObjectDrag(target)
        } else if currentTool == .loupe, let preview = lastPreviewDirtyImageRect {
            // Creation has no document edit until release. Discard the draft and any late release.
            clearDragTracking()
            invalidateDynamicImageMutation(previous: preview, current: nil)
        } else {
            return
        }
        applyCursorIfNeeded(.arrow)
    }

    private func clearDragTracking() {
        isDragging = false
        dragStart = nil
        dragCurrent = nil
        dragObjectID = nil
        dragObjectRef = nil
        lastPreviewDirtyImageRect = nil
    }

    private func finishObjectDrag(_ target: any AnnotationObject) {
        let wasResizing = activeResizeHandle != nil
        if hasBegunObjectDrag { document?.endDrag() }
        hasBegunObjectDrag = false
        clearDragTracking()
        activeResizeHandle = nil
        resizeOriginalBounds = nil
        resizeOriginalTextFontSize = nil
        resizeOriginalFreehandPoints = nil
        resizeOriginalEndpoints = nil
        resizeOriginalLineControlPoint = nil

        if wasResizing {
            invalidateStaticImageMutation(previous: nil, current: renderBounds(for: target))
        } else {
            redrawSettledObject(target)
        }
        invalidateDynamicImageMutation(
            previous: interactiveBounds(for: target, isSelected: true),
            current: document?.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
        )
        onDocumentChanged?()
    }

    private func redrawSettledObject(_ object: (any AnnotationObject)?) {
        // Only these objects trade rendering quality for speed during a drag.
        guard let object, object is PixelateObject || object is LoupeObject else { return }
        invalidateStaticImageMutation(previous: nil, current: renderBounds(for: object))
    }

    /// Selection happens on press and insertion beyond the drag threshold. Both survive interruption.
    @discardableResult
    func endCopyDrag(release: NSEvent? = nil) -> Bool {
        guard copyDrag != nil else { return false }
        let target = dragObjectRef
        copyDrag = nil
        clearDragTracking()
        redrawSettledObject(target)
        if let target, target !== document?.selectedObject {
            invalidateDynamicImageMutation(
                previous: interactiveBounds(for: target, isSelected: true),
                current: document?.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
            )
        }
        if let release {
            updateCursor(at: convert(release.locationInWindow, from: nil), flags: release.modifierFlags)
        } else {
            applyCursorIfNeeded(.arrow)
        }
        onDocumentChanged?()
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isEffectivelyInteractionDisabled else {
            finishInterruptedDrag()
            return
        }
        if rulerSession?.isPanning == true {
            rulerSession?.pan(to: event.locationInWindow)
            return
        }
        guard isDragging else { return }
        if let copyDrag {
            applyCursorIfNeeded(.dragCopy)
            updateCopyDrag(copyDrag, at: event.locationInWindow)
            return
        }
        if rulerEdit != nil {
            updateRulerEdit(atWindowPoint: event.locationInWindow)
            return
        }
        let point = toImagePoint(convert(event.locationInWindow, from: nil))
        let previousPreviewRect = lastPreviewDirtyImageRect
        dragCurrent = point
        squareLock = event.modifierFlags.contains(.shift)

        if isResizingTextEditor,
           let editor = textEditor,
           let handle = textEditorResizeHandle?.textResizeHandle,
           let start = textEditorResizeStart,
           let originalBounds = textEditorOriginalBounds {
            let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
            let rect = TextResizeGeometry.rect(
                originalBounds: originalBounds,
                handle: handle,
                dragDelta: delta,
                minSize: CGSize(width: 60, height: max(28, editor.fontSize + 12))
            )
            editor.resizeBox(to: rect)
            return
        }

        // A click that only selects an object must leave the redo stack intact.
        if dragObjectID != nil, !hasBegunObjectDrag {
            guard point != dragStart else { return }
            document?.beginDrag()
            hasBegunObjectDrag = true
        }

        if let handle = activeResizeHandle, let objID = dragObjectID,
           let origBounds = resizeOriginalBounds, let start = dragStart {
            let targetObj: (any AnnotationObject)?
            if let ref = dragObjectRef, ref.id == objID {
                targetObj = ref
            } else {
                targetObj = document?.objects.first(where: { $0.id == objID })
                dragObjectRef = targetObj
            }
            let oldStaticRect = targetObj.map { renderBounds(for: $0) }
            let oldInteractiveRect = targetObj.map { interactiveBounds(for: $0, isSelected: true) }
            // Resize handles remain active even while a drawing tool is selected.
            resizeObject(id: objID, object: targetObj, handle: handle, originalBounds: origBounds,
                         dragStart: start, dragCurrent: point)
            let newStaticRect = targetObj.map { renderBounds(for: $0) }
            let newInteractiveRect = targetObj.map { interactiveBounds(for: $0, isSelected: true) }
            invalidateStaticImageMutation(previous: oldStaticRect, current: newStaticRect)
            invalidateDynamicImageMutation(previous: oldInteractiveRect, current: newInteractiveRect)
            return
        }

        if currentTool == .ruler {
            rulerSession?.drag(to: point)
            return
        }

        if currentTool == .select {
            if let objID = dragObjectID, let start = dragStart {
                let targetObj: (any AnnotationObject)?
                if let ref = dragObjectRef, ref.id == objID {
                    targetObj = ref
                } else {
                    targetObj = document?.objects.first(where: { $0.id == objID })
                    dragObjectRef = targetObj
                }
                let oldStaticRect = targetObj.map { renderBounds(for: $0) }
                let oldInteractiveRect = targetObj.map { interactiveBounds(for: $0, isSelected: true) }
                let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
                dragStart = point
                if let targetObj {
                    targetObj.move(by: delta)
                } else {
                    document?.moveObject(id: objID, by: delta)
                }
                let newStaticRect = targetObj.map { renderBounds(for: $0) }
                let newInteractiveRect = targetObj.map { interactiveBounds(for: $0, isSelected: true) }
                invalidateStaticImageMutation(previous: oldStaticRect, current: newStaticRect)
                invalidateDynamicImageMutation(previous: oldInteractiveRect, current: newInteractiveRect)
            }
            return
        }

        if currentTool == .freehand || currentTool == .highlighter {
            let targetPoint: CGPoint
            if let snap = highlighterSnapRect {
                // Constrain to horizontal line at the text's vertical center
                targetPoint = CGPoint(x: point.x, y: snap.midY)
            } else {
                targetPoint = point
            }
            let minDistance = FreehandObject.minimumPointDistance(forZoomScale: effectiveZoomScale)
            if let dirtyImageRect = activeFreehand?.addPointReturningDirtyRect(
                targetPoint,
                minimumDistance: minDistance
            ) {
                invalidateDynamicImageMutation(previous: nil, current: dirtyImageRect)
            }
            return
        }

        if let drag = previewDrag, currentTool != .text {
            let newPreviewRect = previewDirtyImageBounds(from: drag.start, to: drag.end)
            lastPreviewDirtyImageRect = newPreviewRect
            invalidateDynamicImageMutation(previous: previousPreviewRect, current: newPreviewRect)
        }
    }

    private func resizeObject(id: ObjectID, object: (any AnnotationObject)? = nil, handle: ResizeHandle,
                              originalBounds: CGRect, dragStart: CGPoint, dragCurrent: CGPoint) {
        let dx = dragCurrent.x - dragStart.x
        let dy = dragCurrent.y - dragStart.y

        guard let obj = object ?? document?.objects.first(where: { $0.id == id }) else { return }
        if let counter = obj as? CounterObject, handle == .counterTip {
            counter.tip = counterTip(from: counter.center, to: dragCurrent, radius: counter.radius)
            return
        }

        if let pathObject = obj as? any PathEditableAnnotation {
            guard let endpoints = resizeOriginalEndpoints else { return }
            switch handle {
            case .pathStart:
                pathObject.start = CGPoint(x: endpoints.start.x + dx, y: endpoints.start.y + dy)
            case .pathEnd:
                pathObject.end = CGPoint(x: endpoints.end.x + dx, y: endpoints.end.y + dy)
            case .pathControl:
                let original = resizeOriginalLineControlPoint ?? CGPoint(
                    x: (endpoints.start.x + endpoints.end.x) / 2,
                    y: (endpoints.start.y + endpoints.end.y) / 2
                )
                pathObject.controlPoint = CGPoint(x: original.x + dx, y: original.y + dy)
            default:
                break
            }
            return
        }

        if let loupe = obj as? LoupeObject {
            // Resized around its center, so it keeps showing the same spot.
            let outward: CGFloat
            switch handle {
            case .topLeft: outward = -dx - dy
            case .topRight: outward = dx - dy
            case .bottomLeft: outward = dy - dx
            case .bottomRight: outward = dx + dy
            case .pathStart, .pathEnd, .pathControl, .counterTip: return
            }
            loupe.radius = (originalBounds.width - loupe.style.lineWidth) / 2 + outward / 2.0.squareRoot()
            return
        }

        var newRect = originalBounds
        switch handle {
        case .topLeft:
            newRect.origin.x = originalBounds.minX + dx
            newRect.origin.y = originalBounds.minY + dy
            newRect.size.width = originalBounds.width - dx
            newRect.size.height = originalBounds.height - dy
        case .topRight:
            newRect.origin.y = originalBounds.minY + dy
            newRect.size.width = originalBounds.width + dx
            newRect.size.height = originalBounds.height - dy
        case .bottomLeft:
            newRect.origin.x = originalBounds.minX + dx
            newRect.size.width = originalBounds.width - dx
            newRect.size.height = originalBounds.height + dy
        case .bottomRight:
            newRect.size.width = originalBounds.width + dx
            newRect.size.height = originalBounds.height + dy
        case .pathStart, .pathEnd, .pathControl, .counterTip:
            return
        }

        // Enforce minimum size
        if newRect.width < 10 { newRect.size.width = 10 }
        if newRect.height < 10 { newRect.size.height = 10 }

        // Apply to the object
        if let rect = obj as? RectangleObject { rect.rect = newRect }
        else if let spotlight = obj as? SpotlightObject { spotlight.rect = newRect }
        else if let ellipse = obj as? EllipseObject { ellipse.rect = newRect }
        else if let pixelate = obj as? PixelateObject { pixelate.rect = newRect }
        else if let text = obj as? TextObject {
            if text.boxSize != nil, let textHandle = handle.textResizeHandle {
                let rect = TextResizeGeometry.rect(
                    originalBounds: originalBounds,
                    handle: textHandle,
                    dragDelta: CGSize(width: dx, height: dy),
                    minSize: CGSize(width: 60, height: max(28, text.fontSize + 12))
                )
                text.origin = rect.origin
                text.boxSize = rect.size
                return
            }

            // Text has intrinsic bounds derived from fontSize, so we scale fontSize
            // uniformly and then reposition origin so the corner opposite the dragged
            // handle stays fixed.
            guard let origFontSize = resizeOriginalTextFontSize,
                  let textHandle = handle.textResizeHandle else { return }
            text.fontSize = TextResizeGeometry.fontSize(
                originalBounds: originalBounds,
                originalFontSize: origFontSize,
                handle: textHandle,
                dragDelta: CGSize(width: dx, height: dy)
            )

            // Intrinsic size after fontSize change.
            text.origin = TextResizeGeometry.origin(
                originalBounds: originalBounds,
                resizedSize: text.bounds.size,
                handle: textHandle
            )
        }
        else if let arrow = obj as? ArrowObject {
            guard let endpoints = resizeOriginalEndpoints else { return }
            arrow.start = scaledPoint(endpoints.start, from: originalBounds, to: newRect)
            arrow.end = scaledPoint(endpoints.end, from: originalBounds, to: newRect)
        } else if let line = obj as? LineObject {
            guard let endpoints = resizeOriginalEndpoints else { return }
            line.start = scaledPoint(endpoints.start, from: originalBounds, to: newRect)
            line.end = scaledPoint(endpoints.end, from: originalBounds, to: newRect)
        } else if let freehand = obj as? FreehandObject {
            // Scale all points from original bounds to new bounds in one batched mutation.
            guard let originalPoints = resizeOriginalFreehandPoints else { return }
            freehand.scalePoints(from: originalPoints, originalBounds: originalBounds, to: newRect)
        }
    }

    private func scaledPoint(_ point: CGPoint, from originalBounds: CGRect, to newRect: CGRect) -> CGPoint {
        guard originalBounds.width > 0, originalBounds.height > 0 else { return point }
        return CGPoint(
            x: newRect.origin.x + (point.x - originalBounds.origin.x) * (newRect.width / originalBounds.width),
            y: newRect.origin.y + (point.y - originalBounds.origin.y) * (newRect.height / originalBounds.height)
        )
    }

    override func mouseUp(with event: NSEvent) {
        if let copyDrag {
            updateCopyDrag(copyDrag, at: event.locationInWindow)
            endCopyDrag(release: event)
            return
        }
        guard !isEffectivelyInteractionDisabled else {
            finishInterruptedDrag()
            isDragging = false
            return
        }
        activeCounterPreviewNumber = nil
        lastAppliedCursor = nil
        if rulerSession?.isPanning == true {
            rulerSession?.pan(to: event.locationInWindow)
            rulerSession?.endPan()
            applyCursorIfNeeded(rulerSession?.isPanKeyHeld == true ? .openHand : .crosshair)
            return
        }
        if let rulerEdit {
            updateRulerEdit(atWindowPoint: event.locationInWindow)
            finishRulerEdit(rulerEdit, commit: true)
            return
        }
        if isResizingTextEditor {
            isResizingTextEditor = false
            isDragging = false
            textEditorResizeHandle = nil
            textEditorResizeStart = nil
            textEditorOriginalBounds = nil
            textEditor?.focusTextView()
            textEditor?.invalidateCanvasTrace()
            return
        }

        guard let doc = document, let origin = dragStart else {
            isDragging = false; return
        }
        if let target = dragObjectRef {
            finishObjectDrag(target)
            return
        }
        let previousPreviewRect = lastPreviewDirtyImageRect
        lastPreviewDirtyImageRect = nil
        let previousSelectedRect = doc.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }

        squareLock = event.modifierFlags.contains(.shift)
        let drag = constrainedCreationDrag(
            from: origin,
            to: toImagePoint(convert(event.locationInWindow, from: nil))
        )
        let start = drag.start
        let end = drag.end

        let scale = effectiveZoomScale
        let objectCountBefore = doc.objects.count
        let hadSpotlightBefore = doc.hasSpotlights
        let finishedFreehandRect = activeFreehand.map { renderBounds(for: $0) }

        if currentTool != .select {
            switch currentTool {
            case .arrow:
                if hypot(end.x - start.x, end.y - start.y) > 5 / scale {
                    doc.addObject(ArrowObject(start: start, end: end, style: currentStyle))
                }
            case .line:
                if hypot(end.x - start.x, end.y - start.y) > 5 / scale {
                    doc.addObject(LineObject(start: start, end: end, style: currentStyle))
                }
            case .rectangle:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / scale && rect.height > 3 / scale {
                    doc.addObject(RectangleObject(rect: rect, style: currentStyle))
                }
            case .spotlight:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / scale && rect.height > 3 / scale {
                    doc.addObject(SpotlightObject(rect: rect, style: currentStyle))
                }
            case .ellipse:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 3 / scale && rect.height > 3 / scale {
                    doc.addObject(EllipseObject(rect: rect, style: currentStyle))
                }
            case .text:
                // Inline editor replaces the old NSAlert popup. Spawn at the
                // click point; commit happens on Esc or outside-click.
                beginTextEditing(at: end, existing: nil)
                // Skip the normal post-create path — creation is deferred to
                // commitTextEditing, and we do NOT want to switch back to
                // select tool yet (user hasn't typed anything).
                isDragging = false
                dragStart = nil
                dragCurrent = nil
                return
            case .freehand, .highlighter:
                if let freehand = activeFreehand, freehand.points.count > 1 {
                    doc.addObject(freehand)
                }
                activeFreehand = nil
                highlighterSnapRect = nil
            case .pixelate:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                if rect.width > 5 / scale && rect.height > 5 / scale {
                    let redaction = PixelateObject(
                        rect: rect,
                        blockSize: currentStyle.lineWidth,
                        mode: redactionMode
                    )
                    redaction.style = currentStyle
                    doc.addObject(redaction)
                    if let src = sourceImage {
                        PixelateObject.prewarmInteractiveCache(
                            for: src,
                            blockSize: redaction.blockSize,
                            mode: redaction.mode
                        )
                    }
                }
            case .counter:
                let number = nextCounterNumber()
                let tip = counterTip(from: start, to: end, radius: currentStyle.lineWidth)
                let counter = CounterObject(center: start, tip: tip, number: number, radius: currentStyle.lineWidth, style: currentStyle)
                doc.addObject(counter)
            case .loupe:
                doc.addObject(makeLoupe(from: start, to: end))
            case .ruler:
                rulerSession?.finish(at: end)
            case .select:
                break
            }
        }

        clearDragTracking()
        let newSelectedRect = doc.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
        var combinedPrevDynamic = CGRect.null
        if let prevPreview = previousPreviewRect, !prevPreview.isNull {
            combinedPrevDynamic = combinedPrevDynamic.union(prevPreview)
        }
        if let freehandRect = finishedFreehandRect, !freehandRect.isNull {
            combinedPrevDynamic = combinedPrevDynamic.union(freehandRect)
        }
        if let prevSel = previousSelectedRect, !prevSel.isNull {
            combinedPrevDynamic = combinedPrevDynamic.union(prevSel)
        }

        if doc.objects.count > objectCountBefore, let added = doc.objects.last {
            let needsFullStatic = (added is SpotlightObject) && !hadSpotlightBefore
            invalidateStaticImageMutation(
                previous: nil,
                current: renderBounds(for: added),
                requiresFullCanvas: needsFullStatic
            )
        }
        invalidateDynamicImageMutation(
            previous: combinedPrevDynamic.isNull ? nil : combinedPrevDynamic,
            current: newSelectedRect
        )
        if currentTool == .ruler, doc.objects.count == objectCountBefore { return }
        onDocumentChanged?()

        if currentTool != .select {
            onObjectCreated?()
        }
    }

    /// Holding or releasing Shift mid-drag re-runs the constraint against the
    /// last pointer location, so the preview locks and unlocks live. The preview
    /// is rebuilt from `dragStart`/`dragCurrent` on every draw, so a redraw is
    /// all this needs.
    override func flagsChanged(with event: NSEvent) {
        let nextSquareLock = event.modifierFlags.contains(.shift)
        if nextSquareLock != squareLock {
            squareLock = nextSquareLock
            refreshConstrainedPreview()
        }
        if currentTool == .select, !isDragging, !isEditingText, let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if visibleRect.contains(point) {
                updateCursor(at: point, flags: event.modifierFlags)
            }
        }
        super.flagsChanged(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !isEffectivelyInteractionDisabled else { return }
        if event.keyCode == 53, handleEscapeDuringDrag() { return }
        if handleCenterLockKeyEvent(event) {
            return
        }
        if performAnnotationClipboardShortcut(with: event) {
            return
        }
        if nudgeSelectedObject(with: event) {
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            guard rulerEdit == nil, rulerSession?.isInteracting != true else { return }
            let removed = document?.selectedObject
            let oldStaticRect = removed.map { renderBounds(for: $0) }
            let oldInteractiveRect = removed.map { interactiveBounds(for: $0, isSelected: true) }
            let wasSpotlight = removed is SpotlightObject
            document?.removeSelected()
            if removed != nil {
                let hasSpotlightAfter = document?.hasSpotlights ?? false
                let needsFullStatic = wasSpotlight && !hasSpotlightAfter
                invalidateStaticImageMutation(
                    previous: oldStaticRect,
                    current: nil,
                    requiresFullCanvas: needsFullStatic
                )
                invalidateDynamicImageMutation(previous: oldInteractiveRect, current: nil)
            }
            onDocumentChanged?()
        } else {
            super.keyDown(with: event)
        }
    }

    /// Arrow keys move by 1 or 10 screen points; rulers always step in source pixels.
    private func nudgeSelectedObject(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers.isEmpty || modifiers == .shift,
              textEditor == nil, let document, let id = document.selectedObjectID else { return false }

        let selected = document.selectedObject
        let amount: CGFloat = modifiers == .shift ? 10 : 1
        let step = selected is RulerObject ? amount : max(1, amount / max(zoomScale, 0.01))
        var delta: CGSize
        switch event.keyCode {
        case 123: delta = CGSize(width: -step, height: 0)
        case 124: delta = CGSize(width: step, height: 0)
        case 125: delta = CGSize(width: 0, height: step)
        case 126: delta = CGSize(width: 0, height: -step)
        default: return false
        }
        // A drag in progress already has its own undo step.
        guard !isDragging else { return true }
        if let ruler = selected as? RulerObject {
            delta = ruler.constrainedTranslation(delta)
            guard delta != .zero else { return true }
        }
        let oldStaticRect = selected.map { renderBounds(for: $0) }
        let oldInteractiveRect = selected.map { interactiveBounds(for: $0, isSelected: true) }
        document.beginDrag()
        if let selected {
            selected.move(by: delta)
        } else {
            document.moveObject(id: id, by: delta)
        }
        document.endDrag()
        let newStaticRect = selected.map { renderBounds(for: $0) }
        let newInteractiveRect = selected.map { interactiveBounds(for: $0, isSelected: true) }
        if oldStaticRect != nil || newStaticRect != nil {
            invalidateStaticImageMutation(previous: oldStaticRect, current: newStaticRect)
            invalidateDynamicImageMutation(previous: oldInteractiveRect, current: newInteractiveRect)
        } else {
            invalidateFullCanvas()
        }
        onDocumentChanged?()
        return true
    }

    override func keyUp(with event: NSEvent) {
        if handleCenterLockKeyEvent(event) {
            return
        }
        super.keyUp(with: event)
    }

    /// Shared entry for key-down/up so center lock toggles live. Returns `true`
    /// when the extra key was handled and should not propagate.
    @discardableResult
    func handleCenterLockKeyEvent(_ event: NSEvent) -> Bool {
        guard !isEffectivelyInteractionDisabled, !isEditingText else { return false }
        guard event.type != .keyUp || heldCenterKey == event.keyCode else { return false }
        let wasHeld = centerLock.gesture.isHeld
        let result = centerLock.handle(
            event, shortcut: squareCenterLockShortcut,
            isActiveDrag: isDragging && AnnotationDragConstraint.kind(for: currentTool) != .none
        )
        if result.shouldUpdateGeometry, wasHeld != centerLock.gesture.isHeld { refreshConstrainedPreview() }
        return result.consumed
    }

    private func refreshConstrainedPreview() {
        guard isDragging, AnnotationDragConstraint.kind(for: currentTool) != .none else { return }
        let next = previewDrag.map { previewDirtyImageBounds(from: $0.start, to: $0.end) }
        invalidateDynamicImageMutation(previous: lastPreviewDirtyImageRect, current: next)
        lastPreviewDirtyImageRect = next
    }

    /// Handles annotation-object shortcuts (⌘C / ⌘V / ⌘D / ⌘Z / ⇧⌘Z).
    ///
    /// - Returns: `true` when the event was consumed as an annotation action.
    ///   For ⌘C, returns `true` only when a selected object was actually copied
    ///   so callers can fall back to copy-image-and-close when nothing is selected.
    ///   ⌘V / ⌘D always consume the chord while the canvas is active (even if
    ///   the pasteboard/selection is empty), matching standard editor behavior.
    func performAnnotationClipboardShortcut(with event: NSEvent) -> Bool {
        guard !isEffectivelyInteractionDisabled else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard textEditor == nil, let document else { return false }

        if event.keyCode == 6, modifiers == .command || modifiers == [.command, .shift] {
            guard !isDragging else { return true }
            if modifiers.contains(.shift) {
                document.redo()
            } else {
                document.undo()
            }
            needsDisplay = true
            onDocumentChanged?()
            return true
        }

        guard modifiers == .command else { return false }
        if (event.keyCode == 2 || event.keyCode == 9), rulerEdit != nil || rulerSession?.isInteracting == true {
            return true
        }

        let scale = zoomScale > 0 ? zoomScale : 1
        let offset = CGSize(width: 12 / scale, height: 12 / scale)
        let previousSelectedRect = document.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
        let hadSpotlightBefore = document.hasSpotlights
        let countBefore = document.objects.count
        let changed: Bool

        switch event.keyCode {
        case 8: // C — only consume when a selection was copied; otherwise let callers fall back
            return annotationClipboard.copySelection(from: document)
        case 9: // V
            let density = rulerSession?.pixelsPerPoint ?? imagePixelScale
            changed = annotationClipboard.paste(into: document, offset: offset, pixelsPerPoint: density)
        case 2: // D
            changed = document.duplicateSelected(by: offset)
        default:
            return false
        }

        if changed {
            if document.objects.count == countBefore + 1, let added = document.objects.last {
                let needsFullStatic = (added is SpotlightObject) && !hadSpotlightBefore
                invalidateStaticImageMutation(
                    previous: nil,
                    current: renderBounds(for: added),
                    requiresFullCanvas: needsFullStatic
                )
                let newSelectedRect = document.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
                invalidateDynamicImageMutation(previous: previousSelectedRect, current: newSelectedRect)
            } else {
                invalidateFullCanvas()
            }
            onDocumentChanged?()
        }
        return true
    }

    // MARK: - Inline text editing

    /// Begin an inline text edit at `imagePoint` (image coordinates).
    /// Pass an `existing` TextObject for double-click re-edit; pass `nil` for
    /// a fresh text creation.
    private func beginTextEditing(at imagePoint: CGPoint, existing: TextObject?) {
        // If one is already up, finish it before opening a new one.
        if textEditor != nil { commitTextEditing() }

        let previousSelectedRect = document?.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }

        let editor = AnnotationTextEditor(frame: .zero)
        editor.editorDelegate = self
        editor.zoomScale = zoomScale
        editor.imageOrigin = imagePoint
        addSubview(editor)
        textEditor = editor

        if let existing {
            editor.fontSize = existing.fontSize
            editor.fontName = existing.fontName
            editor.textColor = existing.style.color.nsColor
                .withAlphaComponent(existing.style.opacity)
            editor.boxSize = existing.boxSize ?? existing.bounds.size
            editor.fillColor = existing.fillColor?.nsColor.withAlphaComponent(0.5)
            editor.boxOutlineColor = existing.outlineColor?.nsColor
            editor.glyphStrokeColor = existing.glyphStrokeColor?.nsColor
            editor.beginEditing(initialText: existing.text)
            editingOriginalObject = existing
        } else {
            document?.clearSelection()
            editor.fontSize = currentTextFontSize
            editor.textColor = currentStyle.color.nsColor
                .withAlphaComponent(currentStyle.opacity)
            editor.fillColor = currentTextFillColor?.nsColor.withAlphaComponent(0.5)
            editor.boxOutlineColor = currentTextOutlineColor?.nsColor
            editor.glyphStrokeColor = currentTextGlyphStrokeColor?.nsColor
            editor.beginEditing(initialText: "")
            editingOriginalObject = nil
        }

        repositionEditor()
        editor.focusTextView()
        if let existing {
            invalidateStaticImageMutation(previous: renderBounds(for: existing), current: nil)
        }
        if let previousSelectedRect {
            invalidateDynamicImageMutation(previous: previousSelectedRect, current: nil)
        }
        editor.invalidateCanvasTrace()

        // Notify SwiftUI so the toolbar can flip into font-size mode and
        // — for re-edits — sync the slider to the object's fontSize.
        onTextEditingStarted?(
            editor.fontSize,
            editor.fillColor != nil,
            editor.boxOutlineColor != nil,
            editor.glyphStrokeColor != nil
        )
    }

    /// Position the editor's frame based on its `imageOrigin` and the current
    /// zoom. Called on create, on zoom change, and on content resize.
    private func repositionEditor() {
        guard let editor = textEditor else { return }
        let viewOrigin = CGPoint(
            x: editor.imageOrigin.x * zoomScale,
            y: editor.imageOrigin.y * zoomScale
        )
        editor.setFrameOrigin(viewOrigin)
    }

    /// Finalize the edit: create / mutate / delete a TextObject depending on
    /// the combination of (editingOriginalObject, text) and tear down the
    /// inline editor.
    private func commitTextEditing() {
        guard let editor = textEditor, let doc = document else { return }

        let finalText = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = editor.imageOrigin
        let boxSize = editor.boxSizeForCommit(text: finalText)
        let editorFillColor = editor.fillColor.map(AnnotationColor.init(nsColor:))
        let editorOutlineColor = editor.boxOutlineColor.map(AnnotationColor.init(nsColor:))
        let editorGlyphStrokeColor = editor.glyphStrokeColor.map(AnnotationColor.init(nsColor:))

        let editorChromeRect = editor.currentCanvasChromeDirtyRect
        let existingStaticRect = editingOriginalObject.map { renderBounds(for: $0) }
        let existingRect = editingOriginalObject.map { interactiveBounds(for: $0, isSelected: true) }
        let didChangeStatic = editingOriginalObject != nil || !finalText.isEmpty

        if let existing = editingOriginalObject {
            if finalText.isEmpty {
                // Edited to empty → delete the original.
                doc.removeObject(id: existing.id)
            } else if finalText != existing.text
                || editor.fontSize != existing.fontSize
                || boxSize != existing.boxSize
                || editorFillColor != existing.fillColor
                || editorOutlineColor != existing.outlineColor
                || editorGlyphStrokeColor != existing.glyphStrokeColor {
                // Mutated text or fontSize — push one undo step, then update.
                doc.beginDrag()
                existing.text = finalText
                existing.boxSize = boxSize
                existing.fontSize = editor.fontSize
                existing.fillColor = editorFillColor
                existing.outlineColor = editorOutlineColor
                existing.glyphStrokeColor = editorGlyphStrokeColor
                doc.endDrag()
            }
        } else if !finalText.isEmpty {
            // Fresh edit with content → create a new TextObject using the
            // editor's current style (which reflects live toolbar changes).
            let newObj = TextObject(
                text: finalText,
                origin: origin,
                boxSize: boxSize,
                fontSize: editor.fontSize,
                fillColor: editorFillColor,
                outlineColor: editorOutlineColor,
                glyphStrokeColor: editorGlyphStrokeColor,
                style: currentStyle
            )
            doc.addObject(newObj)
        }
        // else: fresh edit with empty text → just discard.

        // Tear down the editor.
        editor.removeFromSuperview()
        textEditor = nil
        editingOriginalObject = nil

        let updatedStaticRect = doc.selectedObject.map { renderBounds(for: $0) }
        let updatedSelectedRect = doc.selectedObject.map { interactiveBounds(for: $0, isSelected: true) }
        if didChangeStatic {
            invalidateStaticImageMutation(previous: existingStaticRect, current: updatedStaticRect)
        }

        var dynamicDirtyRect = editorChromeRect
        let selectionDirtyRect = viewDirtyRect(previous: existingRect, current: updatedSelectedRect)
        if !selectionDirtyRect.isNull && !selectionDirtyRect.isEmpty {
            dynamicDirtyRect = dynamicDirtyRect.isNull ? selectionDirtyRect : dynamicDirtyRect.union(selectionDirtyRect)
        }
        if !dynamicDirtyRect.isNull && !dynamicDirtyRect.isEmpty {
            invalidateDynamicRect(dynamicDirtyRect)
        }
        if !StudioTextInputFocus.isInspectorTextInputFocused(in: window) {
            window?.makeFirstResponder(self)
        }
        onDocumentChanged?()
        onTextEditingEnded?()

        // Notify the canvas wrapper so non-sticky tools can switch back to select.
        if currentTool == .text {
            onObjectCreated?()
        }
    }

    /// When `currentStyle` changes (toolbar color / opacity) and we're mid-edit,
    /// push the new color into the editor so the typed text re-renders live.
    private func syncEditorStyle() {
        guard let editor = textEditor else { return }
        editor.textColor = currentStyle.color.nsColor
            .withAlphaComponent(currentStyle.opacity)
    }
}

// MARK: - AnnotationTextEditorDelegate

extension AnnotationCanvasNSView: AnnotationTextEditorDelegate {
    func textEditor(_ editor: AnnotationTextEditor, didCommitText text: String) {
        // Editor is asking us to finalize (Esc pressed). Outside-click commits
        // are handled directly in mouseDown.
        commitTextEditing()
    }
}
