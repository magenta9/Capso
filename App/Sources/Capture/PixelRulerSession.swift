import AnnotationKit
import AppKit
import Combine

/// One press can become a drag only once, whether creating or editing a ruler.
struct RulerDrag {
    let start: CGPoint
    let zoomScale: CGFloat
    private(set) var hasMoved = false

    mutating func translation(toImagePoint point: CGPoint) -> CGSize? {
        track(CGSize(width: point.x - start.x, height: point.y - start.y))
    }

    /// Studio can zoom from the keyboard while an existing ruler is pressed.
    /// Derive motion from the original window press and scale, independent of the live viewport.
    mutating func translation(toWindowPoint point: CGPoint) -> CGSize? {
        track(CGSize(width: (point.x - start.x) / zoomScale, height: (start.y - point.y) / zoomScale))
    }

    private mutating func track(_ delta: CGSize) -> CGSize? {
        guard hasMoved || hypot(delta.width, delta.height) * zoomScale > 2 else { return nil }
        hasMoved = true
        return delta
    }
}

/// A provisional measurement belongs to the frozen selection, never to the
/// document. Only a confirmed ruler participates in undo, copy, and export.
@MainActor
final class PixelRulerSession: ObservableObject {
    private let document: AnnotationDocument
    private let geometry: AllInOneCanvasGeometryState
    private var probe: PixelRulerProbe?
    private var lastPoint: CGPoint?
    private var panLocation: CGPoint?
    var isPanKeyHeld = false
    var isPanning: Bool { panLocation != nil }
    var isZoomed: Bool { geometry.rulerZoom > 1 }
    var isEditingMark = false
    private var drawing: RulerDrag?
    var isManualDrag: Bool { drawing?.hasMoved == true }
    private(set) var preview: RulerObject?
    var onPreviewChanged: ((RulerObject?, RulerObject?) -> Void)?
    var onEdit: (() -> Void)?
    var onCancelGesture: (() -> Void)?
    var acceptsCanvasInput: (AnnotationTool) -> Bool = { _ in true }
    var isInteracting: Bool { drawing != nil || isPanning || isEditingMark }

    @Published private(set) var axis: PixelRulerProbe.Axis = .horizontal
    @Published private(set) var unit: RulerUnit
    @Published private(set) var reading: String?
    @Published private(set) var needsManualMeasurement = false
    @Published private(set) var reachesImageEdge = false

    init(document: AnnotationDocument, geometry: AllInOneCanvasGeometryState) {
        self.document = document
        self.geometry = geometry
        unit = geometry.displayScale < 1 ? .points : .pixels
    }

    var selected: RulerObject? { document.selectedObject as? RulerObject }
    var focus: CGPoint? {
        guard let mark = selected ?? preview else { return lastPoint }
        return CGPoint(x: (mark.start.x + mark.end.x) / 2, y: (mark.start.y + mark.end.y) / 2)
    }

    func hover(at point: CGPoint, overMark: Bool = false) {
        guard document.selectedObjectID == nil else { return }
        if overMark {
            show(nil)
            return
        }
        lastPoint = point
        if probe == nil { probe = PixelRulerProbe(image: geometry.sourceImage) }
        guard let span = probe?.measure(at: point, axis: axis, isVisible: isVisible) else {
            show(nil, needsDrag: true)
            return
        }
        show(measurement(from: span.start, to: span.end))
    }

    private func isVisible(_ pixels: CGRect) -> Bool {
        document.objects.isEmpty || !document.objectsIntersecting(pixels).contains {
            ($0 as? PixelateObject)?.rect.intersects(pixels) == true
        }
    }

    func begin(at point: CGPoint) {
        drawing = RulerDrag(start: point, zoomScale: geometry.canvasZoom)
        hover(at: point)
    }

    func drag(to end: CGPoint) {
        guard let delta = drawing?.translation(toImagePoint: end), let start = drawing?.start else { return }
        let size = document.imageSize
        func clamped(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(size.width, max(0, p.x.rounded())), y: min(size.height, max(0, p.y.rounded())))
        }
        let a = clamped(start)
        var b = clamped(end)
        let horizontal = axis == .horizontal || (axis == .automatic && abs(delta.width) >= abs(delta.height))
        if horizontal { b.y = a.y } else { b.x = a.x }
        show(a == b ? nil : measurement(from: a, to: b), needsDrag: a == b)
    }

    func finish(at end: CGPoint) {
        guard drawing != nil else { return }
        drag(to: end)
        drawing = nil
        commit()
    }

    private func cancelPreview() {
        drawing = nil
        show(nil)
    }

    func beginPan(at point: CGPoint) -> Bool {
        guard isPanKeyHeld, isZoomed else { return false }
        lastPoint = nil
        cancelPreview()
        panLocation = point
        return true
    }

    func pan(to point: CGPoint) {
        guard let previous = panLocation else { return }
        // AppKit window coordinates increase upwards, image coordinates downwards.
        geometry.panRuler(by: CGSize(
            width: (previous.x - point.x) / geometry.canvasZoom,
            height: (point.y - previous.y) / geometry.canvasZoom
        ))
        panLocation = point
    }

    func endPan() { panLocation = nil }

    private struct Viewport {
        let origin: CGPoint
        let scale: CGFloat

        /// Map the same window location back into the source after zoom and origin clamping.
        func preserves(_ sample: CGPoint, from previous: Self) -> Bool {
            let ratio = previous.scale / scale
            let x = origin.x + (sample.x - previous.origin.x) * ratio
            let y = origin.y + (sample.y - previous.origin.y) * ratio
            return abs(x - sample.x) < 1e-6 && abs(y - sample.y) < 1e-6
        }
    }

    private var viewport: Viewport { Viewport(origin: geometry.canvasOrigin, scale: geometry.canvasZoom) }

    private func updateViewport(_ change: () -> Void) {
        guard !isInteracting, acceptsCanvasInput(.ruler) else { return }
        let previous = viewport
        change()
        guard let lastPoint, !viewport.preserves(lastPoint, from: previous) else { return }
        // AppKit need not send a mouseMoved. Neither axis changes nor U may revive the old sample.
        self.lastPoint = nil
        show(nil)
    }

    func scroll(_ event: CanvasScrollEvent) {
        updateViewport { geometry.scrollRuler(event) }
    }

    func magnify(by delta: CGFloat, at point: CGPoint) {
        updateViewport { geometry.magnifyRuler(by: delta, at: point) }
    }

    func zoom(to factor: CGFloat) {
        updateViewport { geometry.zoomRuler(to: factor, around: focus) }
    }

    func handleZoomShortcut(_ key: String?) -> Bool {
        switch key {
        case "=", "+": zoom(to: geometry.rulerZoom * 2)
        case "-": zoom(to: geometry.rulerZoom / 2)
        case "0", "1": zoom(to: 1)
        default: return false
        }
        return true
    }

    var pixelsPerPoint: CGFloat { 1 / geometry.displayScale }

    private func measurement(from start: CGPoint, to end: CGPoint) -> RulerObject {
        RulerObject(
            start: start, end: end, pixelsPerPoint: pixelsPerPoint,
            unit: unit, imageSize: document.imageSize
        )
    }

    func setAxis(_ newAxis: PixelRulerProbe.Axis) {
        guard !isInteracting else { return }
        if axis != newAxis { axis = newAxis }
        if let selected {
            let horizontal = selected.start.y == selected.end.y
            if newAxis == (horizontal ? .horizontal : .vertical) { return }
            document.clearSelection()
            onEdit?()
        }
        if let lastPoint { hover(at: lastPoint) }
    }

    func setUnit(_ newUnit: RulerUnit) {
        guard !isInteracting, unit != newUnit else { return }
        unit = newUnit
        if let selected {
            document.beginDrag()
            selected.unit = newUnit
            document.endDrag()
            onEdit?()
        } else if let preview {
            show(measurement(from: preview.start, to: preview.end))
        }
    }

    @discardableResult
    func commit() -> Bool {
        guard !isInteracting, let preview, document.selectedObjectID == nil else { return false }
        document.addObject(preview)
        show(nil)
        return true
    }

    func resume() {
        cancelGesture()
        if let lastPoint { hover(at: lastPoint) }
    }

    /// Only picking an existing ruler changes direction. Keeping an automatic
    /// reading leaves Auto active for the next gap.
    func selectMark(_ mark: RulerObject) {
        let direction: PixelRulerProbe.Axis = mark.start.y == mark.end.y ? .horizontal : .vertical
        if axis != direction { axis = direction }
        syncSelection()
    }

    func syncSelection(draft: RulerObject? = nil) {
        if let selected, unit != selected.unit { unit = selected.unit }
        show(nil, draft: draft)
    }

    func cancelGesture() {
        // The canvas also owns Option copies. Settle those before a tool change
        // or suspension reaches SwiftUI's updateNSView.
        onCancelGesture?()
        endPan()
        cancelPreview()
    }

    /// Keep Editing can remeasure an idle hover, never a cancelled press or draft.
    func suspend() {
        if isInteracting || preview == nil { lastPoint = nil }
        cancelGesture()
    }

    func reset() {
        probe = nil
        lastPoint = nil
        isPanKeyHeld = false
        cancelGesture()
    }

    private func show(_ next: RulerObject?, needsDrag: Bool = false, draft: RulerObject? = nil) {
        let old = preview
        preview = next
        if old != nil || next != nil { onPreviewChanged?(old, next) }
        let mark = draft?.bounds.isNull == true ? nil : (draft ?? selected ?? next)
        let value = mark?.reading
        if reading != value { reading = value }
        if needsManualMeasurement != needsDrag { needsManualMeasurement = needsDrag }
        let atEdge = mark?.reachesImageEdge ?? false
        if reachesImageEdge != atEdge { reachesImageEdge = atEdge }
    }

    @discardableResult
    func copyReading(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let reading else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(reading, forType: .string)
    }
}
