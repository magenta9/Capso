import CoreGraphics

/// Pure geometry for placing `CameraPiPQuickPillWindow` centered beneath `CameraPiPWindow`,
/// automatically flipping above when the bottom screen edge would clip the pill.
public enum CameraPiPQuickPillLayout {
    public enum Placement: Equatable, Sendable {
        case below
        case above
    }

    public struct Result: Equatable, Sendable {
        public let frame: CGRect
        public let placement: Placement

        public init(frame: CGRect, placement: Placement) {
            self.frame = frame
            self.placement = placement
        }
    }

    public static let defaultGap: CGFloat = 8
    public static let defaultEdgeMargin: CGFloat = 8

    public static func layout(
        pipFrame: CGRect,
        pillSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = defaultGap,
        edgeMargin: CGFloat = defaultEdgeMargin
    ) -> Result {
        let minX = visibleFrame.minX + edgeMargin
        let maxX = visibleFrame.maxX - edgeMargin - pillSize.width
        let clampedX = OverlayPlacementMath.clampedOrigin(
            value: pipFrame.midX - pillSize.width / 2,
            lowerBound: minX,
            upperBound: maxX
        )

        let minY = visibleFrame.minY + edgeMargin
        let maxY = visibleFrame.maxY - edgeMargin - pillSize.height
        let belowY = pipFrame.minY - pillSize.height - gap
        let aboveY = pipFrame.maxY + gap

        let placement: Placement
        let rawY: CGFloat
        if belowY >= minY {
            placement = .below
            rawY = belowY
        } else {
            placement = .above
            rawY = aboveY
        }

        let clampedY = OverlayPlacementMath.clampedOrigin(
            value: rawY,
            lowerBound: minY,
            upperBound: maxY
        )

        return Result(
            frame: CGRect(
                x: clampedX.rounded(),
                y: clampedY.rounded(),
                width: pillSize.width,
                height: pillSize.height
            ),
            placement: placement
        )
    }

    public static func frame(
        pipFrame: CGRect,
        pillSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = defaultGap,
        edgeMargin: CGFloat = defaultEdgeMargin
    ) -> CGRect {
        layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame,
            gap: gap,
            edgeMargin: edgeMargin
        ).frame
    }
}
