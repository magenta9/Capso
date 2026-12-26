import AppKit
import CoreGraphics
import CoreText
import Foundation
import SharedKit
import Synchronization

public enum RulerUnit: CaseIterable, Sendable {
    case pixels, points
}

/// A measurement between source pixel edges. Preview zoom never changes its scale.
public final class RulerObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    internal var lastCapturedDragSessionID: UInt64 = 0
    private let revision = Atomic<UInt64>(0)
    internal var mutationRevision: UInt64 { revision.load(ordering: .relaxed) }

    private func didMutate() {
        revision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    private struct Segment: Sendable {
        let start: CGPoint
        let end: CGPoint

        var length: CGFloat { max(abs(end.x - start.x), abs(end.y - start.y)) }

        var frame: CGRect {
            CGRect(
                x: min(start.x, end.x), y: min(start.y, end.y),
                width: abs(end.x - start.x), height: abs(end.y - start.y)
            )
        }

        init(start: CGPoint, end: CGPoint) {
            let a = CGPoint(x: start.x.rounded(), y: start.y.rounded())
            let b = CGPoint(x: end.x.rounded(), y: end.y.rounded())
            self.start = a
            self.end = abs(b.x - a.x) >= abs(b.y - a.y)
                ? CGPoint(x: b.x, y: a.y)
                : CGPoint(x: a.x, y: b.y)
        }

        func reading(in unit: RulerUnit, pixelsPerPoint: CGFloat) -> String {
            let value = unit == .pixels ? length : length / pixelsPerPoint
            let number = Double(value).formatted(
                .number.locale(Locale(identifier: "en_US_POSIX"))
                    .grouping(.never).precision(.fractionLength(0...2)).rounded(rule: .toNearestOrAwayFromZero)
            )
            return number + (unit == .pixels ? " px" : " pt")
        }
    }

    private var segment: Segment {
        willSet { AnnotationMutationTracker.willMutate(self) }
        didSet {
            if segment.length != oldValue.length {
                reading = segment.reading(in: unit, pixelsPerPoint: pixelsPerPoint)
            }
            didMutate()
        }
    }
    public var start: CGPoint { segment.start }
    public var end: CGPoint { segment.end }
    public let pixelsPerPoint: CGFloat
    public private(set) var reading: String
    public var unit: RulerUnit {
        willSet { AnnotationMutationTracker.willMutate(self) }
        didSet {
            reading = segment.reading(in: unit, pixelsPerPoint: pixelsPerPoint)
            didMutate()
        }
    }
    public var imageSize: CGSize {
        willSet { AnnotationMutationTracker.willMutate(self) }
        didSet { didMutate() }
    }
    public var style: StrokeStyle {
        willSet { AnnotationMutationTracker.willMutate(self) }
        didSet { didMutate() }
    }

    public init(
        start: CGPoint, end: CGPoint, pixelsPerPoint: CGFloat, unit: RulerUnit,
        imageSize: CGSize, style: StrokeStyle = StrokeStyle()
    ) {
        self.segment = Segment(start: start, end: end)
        self.pixelsPerPoint = Self.validDensity(pixelsPerPoint) ?? 1
        self.unit = unit
        self.imageSize = imageSize
        self.style = style
        self.reading = segment.reading(in: unit, pixelsPerPoint: self.pixelsPerPoint)
    }

    private static func validDensity(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    public func setEndpoints(start: CGPoint, end: CGPoint) {
        segment = Segment(start: start, end: end)
    }

    public var reachesImageEdge: Bool {
        let frame = segment.frame
        if start.y == end.y {
            return frame.minX == 0 || frame.maxX == imageSize.width
        }
        return frame.minY == 0 || frame.maxY == imageSize.height
    }

    /// Layout in source pixels for a context already scaled by screen points per image pixel.
    public func presentation(in viewport: CGRect, zoomScale: CGFloat) -> Presentation {
        Presentation(self, viewport: viewport, pixelsPerPoint: 1 / zoomScale)
    }

    private var fullPresentation: Presentation {
        Presentation(self, viewport: nil, pixelsPerPoint: pixelsPerPoint)
    }

    public var bounds: CGRect { fullPresentation.bounds }

    /// A clipped shaft can remain visible without either of its real endpoints.
    public func visibleEndpoints(in viewport: CGRect? = nil) -> (start: CGPoint?, end: CGPoint?) {
        let layout = Presentation(self, viewport: viewport, pixelsPerPoint: pixelsPerPoint)
        guard layout.isVisible else { return (nil, nil) }
        return (layout.isOnCanvas(start) ? start : nil, layout.isOnCanvas(end) ? end : nil)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        fullPresentation.hitTest(point: point, threshold: threshold)
    }

    public func render(in context: CGContext) {
        fullPresentation.render(in: context)
    }

    public struct Presentation: Sendable {
        private let segment: Segment
        private let reading: String
        private let style: StrokeStyle
        private let canvas: CGRect
        private let isPreview: Bool
        private let pixelsPerPoint: CGFloat

        fileprivate init(_ ruler: RulerObject, viewport: CGRect?, pixelsPerPoint: CGFloat) {
            segment = ruler.segment
            reading = ruler.reading
            style = ruler.style
            let image = CGRect(origin: .zero, size: ruler.imageSize)
            canvas = viewport?.intersection(image) ?? image
            isPreview = viewport != nil
            self.pixelsPerPoint = pixelsPerPoint
        }
    }

    /// Constrain user moves and insertions only. A recrop can legitimately take
    /// a ruler outside the image, and must preserve its full measurement.
    public func constrainedTranslation(_ proposed: CGSize, within destination: CGSize? = nil) -> CGSize {
        let size = destination ?? imageSize
        func clamped(_ value: CGFloat, _ a: CGFloat, _ b: CGFloat, limit: CGFloat) -> CGFloat {
            let leading = -min(a, b)
            let trailing = limit - max(a, b)
            // Preserve length even when pasting into a smaller image. Moving a
            // partially cropped mark must not snap its hidden end into view.
            let lower = destination == nil ? min(0, leading) : min(leading, trailing)
            let upper = destination == nil ? max(0, trailing) : max(leading, trailing)
            return min(upper, max(lower, value.rounded()))
        }
        return CGSize(
            width: clamped(proposed.width, start.x, end.x, limit: size.width),
            height: clamped(proposed.height, start.y, end.y, limit: size.height)
        )
    }

    public func move(by delta: CGSize) {
        let dx = delta.width.rounded()
        let dy = delta.height.rounded()
        setEndpoints(
            start: CGPoint(x: start.x + dx, y: start.y + dy),
            end: CGPoint(x: end.x + dx, y: end.y + dy)
        )
    }

    public func copy() -> any AnnotationObject {
        copy(for: imageSize, pixelsPerPoint: nil)
    }

    func copy(for imageSize: CGSize, pixelsPerPoint: CGFloat?) -> RulerObject {
        RulerObject(
            start: start, end: end, pixelsPerPoint: Self.validDensity(pixelsPerPoint) ?? self.pixelsPerPoint,
            unit: unit, imageSize: imageSize, style: style
        )
    }
}

extension RulerObject.Presentation {
    private var start: CGPoint { segment.start }
    private var end: CGPoint { segment.end }
    private var horizontal: Bool { start.y == end.y }
    private var tickRadius: CGFloat { 7 * pixelsPerPoint }

    private func tick(at point: CGPoint) -> (start: CGPoint, end: CGPoint) {
        let dx = horizontal ? 0 : tickRadius
        let dy = horizontal ? tickRadius : 0
        return (
            CGPoint(x: point.x - dx, y: point.y - dy),
            CGPoint(x: point.x + dx, y: point.y + dy)
        )
    }

    fileprivate var isVisible: Bool {
        guard pixelsPerPoint.isFinite, pixelsPerPoint > 0, !canvas.isEmpty else { return false }
        let clipped = canvas.intersection(segment.frame)
        return horizontal ? clipped.width > 0 : clipped.height > 0
    }

    fileprivate func isOnCanvas(_ point: CGPoint) -> Bool {
        // Source pixel edges include the right and bottom boundaries.
        point.x >= canvas.minX && point.x <= canvas.maxX
            && point.y >= canvas.minY && point.y <= canvas.maxY
    }

    private static let labelHeight: CGFloat = 24
    private static let shadowBlur: CGFloat = 5
    private static let shadowOffset: CGFloat = 2

    private var labelRect: CGRect? {
        let frame = segment.frame
        guard !isPreview || isOnCanvas(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
        // Reserve one 12 pt monospaced cell per ASCII character without shaping text on hit tests.
        let naturalWidth = 18 + 7.5 * CGFloat(reading.utf8.count)
        let top = frame.minY
        let bottom = frame.maxY
        let above = top - canvas.minY
        let below = canvas.maxY - bottom
        let left = start.x - canvas.minX
        let right = canvas.maxX - start.x
        // Reserve two points at the image edge and at least four toward the shaft.
        let stackedScale = min(
            pixelsPerPoint, canvas.width / (naturalWidth + 4),
            max(above, below) / (Self.labelHeight + 6)
        )
        let sideScale = min(
            pixelsPerPoint, canvas.height / (Self.labelHeight + 4), max(left, right) / (naturalWidth + 6)
        )
        // A narrow selection may have more room above a vertical span than beside it.
        let minimumSideScale = isPreview ? pixelsPerPoint : 1
        let stacked = horizontal || (sideScale < minimumSideScale && stackedScale > sideScale)
        let scale = stacked ? stackedScale : sideScale
        let width = naturalWidth * scale
        let height = Self.labelHeight * scale
        var x = (start.x + end.x - width) / 2
        var y = (top + bottom - height) / 2
        if stacked {
            y = top - height - 13 * scale
            if y < canvas.minY + 3 * scale && above <= below { y = bottom + 13 * scale }
        } else {
            x = start.x + 14 * scale
            if x + width > canvas.maxX - 3 * scale && left > right { x = start.x - 14 * scale - width }
        }
        let inset = 2 * scale
        x = max(canvas.minX + inset, min(x, canvas.maxX - inset - width))
        y = max(canvas.minY + inset, min(y, canvas.maxY - inset - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    public var bounds: CGRect {
        guard isVisible else { return .null }
        let padding = 2 * pixelsPerPoint
        let dx = padding + (horizontal ? 0 : tickRadius)
        let dy = padding + (horizontal ? tickRadius : 0)
        let strokes = segment.frame.insetBy(dx: -dx, dy: -dy)
        guard let label = labelRect else { return strokes.intersection(canvas) }
        let scale = label.height / Self.labelHeight
        let blur = Self.shadowBlur * scale
        let shadow = label.insetBy(dx: -blur, dy: -blur).offsetBy(dx: 0, dy: Self.shadowOffset * scale)
        return strokes.union(shadow).intersection(canvas)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        guard isVisible, isOnCanvas(point) else { return false }
        let radius = 2 * pixelsPerPoint + threshold
        func hits(_ line: (start: CGPoint, end: CGPoint)) -> Bool {
            AnnotationGeometry.distanceSquaredToSegment(point: point, start: line.start, end: line.end) <= radius * radius
        }
        return hits((start, end)) || hits(tick(at: start)) || hits(tick(at: end))
            || labelRect?.insetBy(dx: -threshold, dy: -threshold).contains(point) == true
    }

    public func render(in context: CGContext) {
        guard isVisible, let rgb = style.color.cgColor.components, rgb.count >= 3 else { return }
        context.saveGState()
        context.clip(to: canvas)
        context.setLineCap(.round)
        context.setAlpha(style.opacity)
        // The annotation swatches specify sRGB components, including tomato red #FF3B30.
        let color = CGColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        let brightness = 0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]
        let contrast = CGColor(gray: brightness > 0.54 ? 0.07 : 1, alpha: 1)
        let halo = CGColor(gray: brightness > 0.8 ? 0.07 : 1, alpha: 0.92)
        func stroke(_ line: (start: CGPoint, end: CGPoint), width: CGFloat) {
            context.setStrokeColor(halo)
            context.setLineWidth((width + 1.55) * pixelsPerPoint)
            context.move(to: line.start)
            context.addLine(to: line.end)
            context.strokePath()
            context.setStrokeColor(color)
            context.setLineWidth(width * pixelsPerPoint)
            context.move(to: line.start)
            context.addLine(to: line.end)
            context.strokePath()
        }
        stroke((start, end), width: 2)
        stroke(tick(at: start), width: 2.2)
        stroke(tick(at: end), width: 2.2)
        if let labelRect {
            drawLabel(in: context, rect: labelRect, color: color, contrast: contrast)
        }
        context.restoreGState()
    }

    private func drawLabel(in context: CGContext, rect: CGRect, color: CGColor, contrast: CGColor) {
        let scale = rect.height / Self.labelHeight
        let radius = 6 * scale
        let capsule = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let deviceScale = scale * context.ctm.d
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: Self.shadowOffset * deviceScale),
            blur: Self.shadowBlur * abs(deviceScale), color: CGColor(gray: 0, alpha: 0.26)
        )
        context.addPath(capsule)
        context.setFillColor(color)
        context.fillPath()
        context.restoreGState()
        context.addPath(capsule)
        context.setLineWidth(scale)
        context.setStrokeColor(contrast.copy(alpha: 0.7) ?? contrast)
        context.strokePath()

        let font = NSFont.safeMonospacedSystemFont(ofSize: 12 * scale, weight: .semibold)
        let text = NSAttributedString(string: reading, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): contrast,
        ])
        let line = CTLineCreateWithAttributedString(text)
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        // CGContext does not include its text matrix in saveGState().
        let previousMatrix = context.textMatrix
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let baseline = rect.midY + ink.midY
        context.textPosition = CGPoint(x: rect.midX - ink.midX, y: isPreview ? baseline : baseline.rounded())
        CTLineDraw(line, context)
        context.textMatrix = previousMatrix
    }
}
