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

    func scroll(_ event: CanvasScrollEvent) {
        guard !isInteracting else { return }
        let origin = geometry.canvasOrigin
        let zoom = geometry.rulerZoom
        geometry.scrollRuler(event)
        guard geometry.canvasOrigin != origin || geometry.rulerZoom != zoom else { return }
        // AppKit can scroll without a mouseMoved. Axis changes and U must not revive the old sample.
        lastPoint = nil
        show(nil)
    }

    func zoom(to factor: CGFloat) {
        guard !isInteracting else { return }
        geometry.zoomRuler(to: factor, around: focus)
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
        if isInteracting { onCancelGesture?() }
        endPan()
        cancelPreview()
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
        let mark = draft ?? selected ?? next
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
