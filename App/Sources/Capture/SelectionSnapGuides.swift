import AppKit

/// Draw on the selection overlay only, outside the frozen image and annotation document.
struct SelectionSnapGuides {
    var sides: [CGRectEdge] = []

    func draw(in context: CGContext, on rect: CGRect) {
        guard !sides.isEmpty else { return }
        let path = CGMutablePath()
        for side in sides {
            switch side {
            case .minXEdge, .maxXEdge:
                let x = side == .minXEdge ? rect.minX : rect.maxX
                let half = min(48, rect.height * 0.35)
                path.move(to: CGPoint(x: x, y: rect.midY - half))
                path.addLine(to: CGPoint(x: x, y: rect.midY + half))
            case .minYEdge, .maxYEdge:
                let y = side == .minYEdge ? rect.minY : rect.maxY
                let half = min(48, rect.width * 0.35)
                path.move(to: CGPoint(x: rect.midX - half, y: y))
                path.addLine(to: CGPoint(x: rect.midX + half, y: y))
            @unknown default:
                continue
            }
        }
        context.saveGState()
        context.setStrokeColor(NSColor(srgbRed: 0, green: 214 / 255, blue: 1, alpha: 1).cgColor)
        context.setLineWidth(2.5)
        context.setLineCap(.round)
        context.setShadow(offset: .zero, blur: 1.5, color: NSColor.black.withAlphaComponent(0.85).cgColor)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }
}
