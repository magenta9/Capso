import CoreGraphics

/// Front-to-back windows from one WindowServer snapshot.
public struct SelectionSnapWindows: Sendable {
    /// Occlusion-only windows retain no title, owner, or application metadata.
    struct Surface: Sendable {
        enum Role: Sendable { case target, blocker, systemOverlay }

        let id: CGWindowID
        let frame: CGRect
        let role: Role
    }

    /// The same front-to-back hover candidates returned by `ContentEnumerator.windowsSnapshot()`.
    public let selectable: [WindowInfo]
    private let surfaces: [Surface]

    public init(selectable: [WindowInfo]) {
        self.selectable = selectable
        surfaces = selectable.compactMap(ContentEnumerator.selectionSurface)
    }

    init(selectable: [WindowInfo], surfaces: [Surface]) {
        self.selectable = selectable
        self.surfaces = surfaces
    }

    /// Converts Quartz global top-left bounds to display-local bottom-left points.
    func edges(in displayBounds: CGRect, excluding ids: Set<CGWindowID>) -> [SelectionSnapEdge] {
        guard displayBounds.hasUsableSnapBounds else { return [] }
        let display = CGRect(origin: .zero, size: displayBounds.size)
        var edges: [SelectionSnapEdge] = []
        var blockers: [CGRect] = []
        blockers.reserveCapacity(surfaces.count)

        func appendEdges(of frame: CGRect, visible: CGRect, source: SelectionSnapEdge.Source) {
            // A flush menu bar or tiled neighbor shares the edge without covering any of the window.
            let nearby = blockers.filter { !$0.intersection(visible).isEmpty }
            guard !nearby.contains(where: { $0.contains(visible) }) else { return }

            // Clip the span only. A display boundary cutting through a window is not a window edge.
            func append(_ side: CGRectEdge, at position: CGFloat) {
                guard position >= 0, position <= (side.isX ? display.width : display.height) else { return }
                var spans = RangeSet(side.isX ? visible.minY..<visible.maxY : visible.minX..<visible.maxX)
                for blocker in nearby {
                    let across = side.isX ? blocker.minX...blocker.maxX : blocker.minY...blocker.maxY
                    guard across.contains(position) else { continue }
                    spans.remove(contentsOf: side.isX ? blocker.minY..<blocker.maxY : blocker.minX..<blocker.maxX)
                    if spans.isEmpty { return }
                }
                for span in spans.ranges where span.upperBound - span.lowerBound >= 24 {
                    edges.append(.init(
                        source: source, side: side, position: position, span: span.lowerBound...span.upperBound
                    ))
                }
            }

            append(.minXEdge, at: frame.minX)
            append(.maxXEdge, at: frame.maxX)
            append(.minYEdge, at: frame.minY)
            append(.maxYEdge, at: frame.maxY)
        }

        appendEdges(of: display, visible: display, source: .display)
        for window in surfaces where !ids.contains(window.id) {
            guard window.id != kCGNullWindowID, window.frame.hasUsableSnapBounds else { continue }
            let frame = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: window.frame.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY),
                screenHeight: display.height
            )
            let visible = frame.intersection(display)
            guard !visible.isEmpty else { continue }
            // WindowServer's global alpha can't reveal transparent pixels. Treat system
            // hosts covering this display as transparent and smaller panels as solid.
            if window.role == .systemOverlay && visible == display { continue }
            if window.role == .target {
                appendEdges(of: frame, visible: visible, source: .window(window.id))
            }
            blockers.append(visible)
        }
        return edges
    }
}

private extension CGRect {
    var hasUsableSnapBounds: Bool {
        !isInfinite && size.width > 0 && size.height > 0
            && origin.x.isFinite && origin.y.isFinite && maxX.isFinite && maxY.isFinite
    }
}
