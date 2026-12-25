import CoreGraphics

public struct CaptureSelectionHUDLayout: Equatable, Sendable {
    public let dimensionRect: CGRect
    public let presetChipRect: CGRect?

    public init(dimensionRect: CGRect, presetChipRect: CGRect?) {
        self.dimensionRect = dimensionRect
        self.presetChipRect = presetChipRect
    }
}

public enum CaptureSelectionChromeLayout {
    public static let minimumEdgeHandleDimension: CGFloat = 80
    public static let defaultPresetChipGap: CGFloat = 6

    public static func visibleHandles(
        for selectionSize: CGSize,
        isFixedSize: Bool
    ) -> [CaptureSelectionResizeHandle] {
        guard !isFixedSize else { return [] }
        let corners: [CaptureSelectionResizeHandle] = [
            .topLeft, .topRight, .bottomRight, .bottomLeft,
        ]
        guard min(selectionSize.width, selectionSize.height) >= minimumEdgeHandleDimension else {
            return corners
        }
        return [.topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left]
    }

    public static func dimensionText(for selectionSize: CGSize) -> String {
        "\(max(1, Int(selectionSize.width.rounded()))) × \(max(1, Int(selectionSize.height.rounded())))"
    }

    public static func dimensionHUDOrigin(
        selectionRect: CGRect,
        hudSize: CGSize,
        in bounds: CGRect,
        gap: CGFloat = 8,
        insideInset: CGFloat = 10
    ) -> CGPoint {
        let clampedX = min(max(selectionRect.minX, bounds.minX), bounds.maxX - hudSize.width)
        let aboveY = selectionRect.maxY + gap
        if aboveY + hudSize.height <= bounds.maxY {
            return CGPoint(x: clampedX.rounded(), y: aboveY.rounded())
        }
        return CGPoint(
            x: min(max(selectionRect.minX + insideInset, bounds.minX), bounds.maxX - hudSize.width).rounded(),
            y: min(max(selectionRect.maxY - hudSize.height - insideInset, bounds.minY), bounds.maxY - hudSize.height).rounded()
        )
    }

    /// Places the dimension pill and optional inline `Preset ▾` chip side-by-side
    /// as one bounded HUD row so neither pill clips at screen edges.
    public static func selectionHUDLayout(
        selectionRect: CGRect,
        dimensionSize: CGSize,
        presetChipSize: CGSize?,
        in bounds: CGRect,
        gap: CGFloat = 8,
        insideInset: CGFloat = 10,
        chipGap: CGFloat = defaultPresetChipGap
    ) -> CaptureSelectionHUDLayout {
        guard let presetChipSize, presetChipSize.width > 0, presetChipSize.height > 0 else {
            let origin = dimensionHUDOrigin(
                selectionRect: selectionRect,
                hudSize: dimensionSize,
                in: bounds,
                gap: gap,
                insideInset: insideInset
            )
            return CaptureSelectionHUDLayout(
                dimensionRect: CGRect(origin: origin, size: dimensionSize),
                presetChipRect: nil
            )
        }

        let combinedSize = CGSize(
            width: dimensionSize.width + chipGap + presetChipSize.width,
            height: max(dimensionSize.height, presetChipSize.height)
        )
        let origin = dimensionHUDOrigin(
            selectionRect: selectionRect,
            hudSize: combinedSize,
            in: bounds,
            gap: gap,
            insideInset: insideInset
        )
        let dimensionY = (origin.y + (combinedSize.height - dimensionSize.height) / 2).rounded()
        let presetY = (origin.y + (combinedSize.height - presetChipSize.height) / 2).rounded()
        let dimensionRect = CGRect(
            x: origin.x,
            y: dimensionY,
            width: dimensionSize.width,
            height: dimensionSize.height
        )
        let presetChipRect = CGRect(
            x: origin.x + dimensionSize.width + chipGap,
            y: presetY,
            width: presetChipSize.width,
            height: presetChipSize.height
        )
        return CaptureSelectionHUDLayout(
            dimensionRect: dimensionRect,
            presetChipRect: presetChipRect
        )
    }
}
