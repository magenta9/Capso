import AppKit
import QuartzCore

/// Feedback lives on the capture chrome, outside the frozen image and annotation document.
@MainActor
final class SelectionSnapGuides {
    private let stroke = CAShapeLayer()
    private(set) var sides: [CGRectEdge] = []
    private var lastRect = CGRect.null

    func attach(to root: CALayer) {
        stroke.fillColor = nil
        stroke.strokeColor = NSColor(CapsoPalette.subtitleGuideCyan).cgColor
        stroke.lineWidth = 2.5
        stroke.lineCap = .round
        stroke.shadowColor = NSColor.black.cgColor
        stroke.shadowOffset = .zero
        stroke.shadowOpacity = 0.85
        stroke.shadowRadius = 1.5
        stroke.actions = ["path": NSNull(), "contentsScale": NSNull()]
        root.addSublayer(stroke)
    }

    func clear() {
        guard !sides.isEmpty else { return }
        sides = []
        stroke.path = nil
    }

    func show(_ sides: [CGRectEdge], on rect: CGRect, scale: CGFloat) {
        guard !sides.isEmpty else { return clear() }
        guard self.sides != sides || lastRect != rect || stroke.contentsScale != scale else { return }
        self.sides = sides
        lastRect = rect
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
        stroke.contentsScale = scale
        stroke.path = path
    }
}
