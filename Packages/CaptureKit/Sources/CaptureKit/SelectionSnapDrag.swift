import Foundation

public struct SelectionSnapResult: Sendable, Equatable {
    /// The corrected point-space rectangle, ready to display when an initial preview was supplied.
    public let rect: CGRect
    /// Only sides that will survive alignment and cropping exactly.
    public let guides: [CGRectEdge]
}

/// A single gesture against the targets frozen at mouse-down.
public struct SelectionSnapDrag {
    public enum Operation {
        case move, resize(CaptureSelectionResizeHandle), create
    }

    private static let entryDistance: CGFloat = 4
    private static let holdDistance: CGFloat = 5
    private static let releaseDistance: CGFloat = 8
    private static let tolerance: CGFloat = 1e-6

    private let field: SelectionSnapField
    private let operation: Operation
    private let start: CGPoint
    private let minimumSize: CGFloat
    private var last: Sample
    private var hasDragged = false
    private var locks: [Hit] = []

    private struct Sample {
        let pointer: CGPoint
        let timestamp: TimeInterval
        var rawRect: CGRect?
        var bypassed = false
    }

    public init(
        field: SelectionSnapField,
        operation: Operation,
        start: CGPoint,
        timestamp: TimeInterval,
        minimumSize: CGFloat,
        initialRect: CGRect? = nil
    ) {
        self.field = field
        self.operation = operation
        self.start = start
        self.minimumSize = minimumSize
        // Clamping a drag to the minimum size or display can consume pointer travel.
        // Start edits at the actual edges and redraws at the new anchor.
        let anchor = CGRect(origin: start, size: .zero)
        let rawRect: CGRect? = switch operation {
        case .create: anchor
        case .resize: initialRect ?? anchor
        case .move: initialRect
        }
        last = Sample(pointer: start, timestamp: timestamp, rawRect: rawRect)
    }

    /// Measure motion on the raw rectangle. Initial capture supplies its free-drag preview
    /// so only the corrected sides adopt the editor grid, including while easing out.
    public mutating func update(
        rawRect: CGRect,
        pointer: CGPoint,
        timestamp: TimeInterval,
        bypassed: Bool,
        allowsAcquisition: Bool = true,
        initialPreview: CGRect? = nil,
        align: (CGRect) -> CGRect
    ) -> SelectionSnapResult {
        if pointer != last.pointer || rawRect != last.rawRect || bypassed != last.bypassed {
            hasDragged = hasDragged || pointer != start
            if hasDragged, !bypassed, isAllowed(rawRect) {
                locks = solve(
                    in: rawRect, pointer: pointer, timestamp: timestamp,
                    allowsAcquisition: allowsAcquisition, align: align
                )
            } else {
                locks.removeAll()
            }
            last = Sample(pointer: pointer, timestamp: timestamp, rawRect: rawRect, bypassed: bypassed)
        }
        let rect: CGRect
        if let initialPreview {
            rect = validatedPreview(initialPreview, raw: rawRect, align: align)
        } else {
            rect = applying(locks, to: rawRect)
        }
        return SelectionSnapResult(rect: rect, guides: locks.compactMap { $0.exact ? $0.side : nil })
    }

    private mutating func validatedPreview(_ free: CGRect, raw: CGRect, align: (CGRect) -> CGRect) -> CGRect {
        // Dropping one of two corrections changes the other edge's span. Rebuild it from free drag.
        while !locks.isEmpty {
            let aligned = align(applying(locks, to: raw))
            let preview = locks.reduce(free) { rect, hit in
                setting(hit.side, to: hit.side.position(in: aligned), in: rect)
            }
            let editor = align(preview)
            guard isAllowed(preview), isAllowed(editor) else {
                locks.removeAll()
                break
            }
            let count = locks.count
            locks = locks.compactMap { hit in
                guard let quick = projectedHit(hit, in: preview) else { return nil }
                return preview == editor ? quick : projectedHit(quick, in: editor)
            }
            if locks.count == count { return preview }
        }
        return free
    }

    private func solve(
        in rawRect: CGRect,
        pointer: CGPoint,
        timestamp: TimeInterval,
        allowsAcquisition: Bool,
        align: (CGRect) -> CGRect
    ) -> [Hit] {
        var hits: [Hit] = []
        let sides = activeSides(at: pointer)
        let reapply = last.bypassed && pointer == last.pointer
        let elapsed = timestamp - last.timestamp
        for isX in [true, false] {
            // Releasing an existing lock consumes this axis for the current event.
            if let prior = locks.first(where: { $0.side.isX == isX }) {
                if sides.contains(prior.side),
                   let held = validatedHit(on: prior.side, targeting: prior.target, in: rawRect, align: align) {
                    hits.append(held)
                }
                continue
            }
            // A moving mouse-up can retain a previewed edge but must never introduce a new one.
            guard allowsAcquisition else { continue }
            let delta = isX ? pointer.x - last.pointer.x : pointer.y - last.pointer.y
            let fast = elapsed > 0 && abs(delta) > max(8, 850 * elapsed)
            guard reapply || (delta != 0 && !fast) else { continue }
            if let hit = candidate(
                in: rawRect, sides: sides.filter { $0.isX == isX }, delta: delta, reapply: reapply, align: align
            ) {
                hits.append(hit)
            }
        }
        if hits.count == 2 {
            let projected = align(applying(hits, to: rawRect))
            let accepted = hits.compactMap { projectedHit($0, in: projected) }
            guard accepted.count == 1 else { return accepted }
            // Reuse only the survivor's original sample when projecting it alone.
            hits.removeAll { $0.side != accepted[0].side }
        }
        // Alignment alone can shift the sampled interval, including on the next drag event.
        guard let hit = hits.first, hit.target.source == .content else { return hits }
        let single = align(setting(hit.side, to: hit.position, in: rawRect))
        guard !hit.target.wasSampled(in: single) else { return hits }
        return projectedHit(hit, in: single).map { [$0] } ?? []
    }

    private func applying(_ hits: [Hit], to raw: CGRect) -> CGRect {
        hits.reduce(raw) { setting($1.side, to: $1.position, in: $0) }
    }

    private struct Hit {
        let side: CGRectEdge
        let target: SelectionSnapEdge
        let offset: CGFloat

        var distance: CGFloat { abs(offset) }
        var exact: Bool { distance <= holdDistance }

        var position: CGFloat {
            if exact { return target.position }
            let travel = (releaseDistance - distance) * holdDistance / (releaseDistance - holdDistance)
            return target.position - offset + (offset < 0 ? -travel : travel)
        }
    }

    private func validatedHit(
        on side: CGRectEdge, targeting edge: SelectionSnapEdge, in raw: CGRect, align: (CGRect) -> CGRect
    ) -> Hit? {
        let offset = edge.position - side.position(in: raw)
        guard abs(offset) < Self.releaseDistance else { return nil }
        var target = edge
        if edge.source == .content {
            guard let match = matchingContent(on: side, at: edge.position, in: raw) else { return nil }
            target = match
        }
        let hit = Hit(side: side, target: target, offset: offset)
        return canReach(hit, in: raw, align: align) ? hit : nil
    }

    private func projectedHit(_ hit: Hit, in rect: CGRect) -> Hit? {
        var checked = hit
        // A content span records the sampled interval. Only geometry has a fixed visible segment.
        if hit.target.source == .content, !hit.target.wasSampled(in: rect) {
            let prior = locks.first {
                $0.side == hit.side && $0.target.source == .content
                    && $0.target.position == hit.target.position && $0.target.wasSampled(in: rect)
            }
            guard let target = prior?.target ?? matchingContent(on: hit.side, at: hit.target.position, in: rect)
            else { return nil }
            checked = Hit(side: hit.side, target: target, offset: hit.offset)
        }
        guard checked.exact ? isExact(checked, in: rect) : checked.target.overlaps(rect) else { return nil }
        return checked
    }

    // A raw search can miss nearby competitors. Acquisition, holding and projection all require
    // the same unambiguous peak when searching from the target itself.
    private func matchingContent(on side: CGRectEdge, at position: CGFloat, in rect: CGRect) -> SelectionSnapEdge? {
        guard let match = contentTarget(near: side, position: position, in: rect),
              match.side == side, match.position == position else { return nil }
        return match
    }

    private func candidate(
        in raw: CGRect,
        sides: [CGRectEdge],
        delta: CGFloat,
        reapply: Bool,
        align: (CGRect) -> CGRect
    ) -> Hit? {
        var hits: [Hit] = []
        for side in sides {
            let position = side.position(in: raw)
            let before = last.rawRect.map { side.position(in: $0) } ?? (position - delta)
            func consider(_ target: SelectionSnapEdge) {
                let offset = target.position - position
                guard abs(offset) <= Self.entryDistance,
                      reapply || abs(offset) < abs(target.position - before) else { return }
                if let hit = validatedHit(on: side, targeting: target, in: raw, align: align) { hits.append(hit) }
            }
            for target in field.geometry where target.side.isX == side.isX { consider(target) }
            if let peak = contentTarget(near: side, position: position, in: raw) { consider(peak) }
        }
        guard let best = hits.min(by: { a, b in
            if abs(a.distance - b.distance) >= Self.tolerance { return a.distance < b.distance }
            return a.target.source != .content && b.target.source == .content
        }) else { return nil }
        let ambiguous = hits.contains {
            $0.distance - best.distance <= 1 && abs($0.offset - best.offset) >= Self.tolerance
                && $0.target.source.sameKind(as: best.target.source)
        }
        return ambiguous ? nil : best
    }

    private func contentTarget(near side: CGRectEdge, position: CGFloat, in rect: CGRect) -> SelectionSnapEdge? {
        guard let peaks = field.content?(side, position, rect), peaks.count < 3 else { return nil }
        guard peaks.count == 2 else { return peaks.first }
        let first = abs(peaks[0].position - position)
        let second = abs(peaks[1].position - position)
        guard abs(first - second) > 1 else { return nil }
        return first < second ? peaks[0] : peaks[1]
    }

    private func isAllowed(_ rect: CGRect) -> Bool {
        // Converting a pixel origin and extent separately can put their sum one ULP past the display.
        rect.size.width >= minimumSize && rect.size.height >= minimumSize
            && rect.minX >= 0 && rect.minY >= 0
            && rect.maxX <= field.screenSize.width.nextUp && rect.maxY <= field.screenSize.height.nextUp
    }

    private func canReach(_ hit: Hit, in raw: CGRect, align: (CGRect) -> CGRect) -> Bool {
        guard hit.target.overlaps(raw) else { return false }
        let proposed = setting(hit.side, to: hit.target.position, in: raw)
        return isAllowed(proposed) && isExact(hit, in: align(proposed))
    }

    private func isExact(_ hit: Hit, in projected: CGRect) -> Bool {
        let position = hit.target.position
        guard isAllowed(projected), hit.target.overlaps(projected),
              abs(hit.side.position(in: projected) - position) < Self.tolerance else { return false }
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: projected, screenSize: field.screenSize, imageSize: field.imageSize
        )
        guard !crop.isEmpty else { return false }
        if hit.side.isX {
            let pixel = position * (field.imageSize.width / field.screenSize.width)
            return abs(hit.side.position(in: crop) - pixel) < Self.tolerance
        }
        // Frozen pixels have a top-left origin; the lower screen edge maps to the crop's maximum Y.
        let pixel = (field.screenSize.height - position) * (field.imageSize.height / field.screenSize.height)
        return abs((hit.side == .minYEdge ? crop.maxY : crop.minY) - pixel) < Self.tolerance
    }

    private func activeSides(at point: CGPoint) -> [CGRectEdge] {
        switch operation {
        case .move: return [.minXEdge, .maxXEdge, .minYEdge, .maxYEdge]
        case .create:
            return [point.x < start.x ? .minXEdge : .maxXEdge, point.y < start.y ? .minYEdge : .maxYEdge]
        case let .resize(handle):
            switch handle {
            case .left: return [.minXEdge]
            case .right: return [.maxXEdge]
            case .bottom: return [.minYEdge]
            case .top: return [.maxYEdge]
            case .bottomLeft: return [.minXEdge, .minYEdge]
            case .bottomRight: return [.maxXEdge, .minYEdge]
            case .topLeft: return [.minXEdge, .maxYEdge]
            case .topRight: return [.maxXEdge, .maxYEdge]
            }
        }
    }

    private func setting(_ side: CGRectEdge, to position: CGFloat, in rect: CGRect) -> CGRect {
        if case .move = operation {
            let shift = position - side.position(in: rect)
            return rect.offsetBy(dx: side.isX ? shift : 0, dy: side.isX ? 0 : shift)
        }
        var result = rect
        switch side {
        case .minXEdge:
            result.origin.x = position
            result.size.width = rect.maxX - position
        case .maxXEdge:
            result.size.width = position - rect.minX
        case .minYEdge:
            result.origin.y = position
            result.size.height = rect.maxY - position
        case .maxYEdge:
            result.size.height = position - rect.minY
        @unknown default: break
        }
        return result
    }
}

private extension SelectionSnapEdge {
    func wasSampled(in rect: CGRect) -> Bool {
        span.lowerBound == (side.isX ? rect.minY : rect.minX)
            && span.upperBound == (side.isX ? rect.maxY : rect.maxX)
    }

    func overlaps(_ rect: CGRect) -> Bool {
        // A content edge needs a full voting interval. The final projection verifies its pixels.
        if source == .content { return (side.isX ? rect.height : rect.width) >= 24 }
        let low = side.isX ? rect.minY : rect.minX
        let high = side.isX ? rect.maxY : rect.maxX
        let overlap = min(high, span.upperBound) - max(low, span.lowerBound)
        return overlap >= max(24, min(high - low, span.upperBound - span.lowerBound) / 2)
    }
}

private extension SelectionSnapEdge.Source {
    func sameKind(as other: Self) -> Bool {
        if case .window = self, case .window = other { return true }
        return self == other
    }
}

private extension CGRectEdge {
    func position(in rect: CGRect) -> CGFloat {
        switch self {
        case .minXEdge: rect.minX
        case .maxXEdge: rect.maxX
        case .minYEdge: rect.minY
        case .maxYEdge: rect.maxY
        @unknown default: .nan
        }
    }
}
