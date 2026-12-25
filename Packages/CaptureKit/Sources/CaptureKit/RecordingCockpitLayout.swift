import CoreGraphics

/// Pure, display-aware geometry shared by `RecordingSelectionModeWindow`,
/// `RecordingCockpitPanel`, and docked `TeleprompterWindow`.
public enum RecordingCockpitLayout {
    public static let barHeight: CGFloat = 44
    public static let maxSetupWidth: CGFloat = 560
    public static let maxActiveWidth: CGFloat = 400
    public static let topVisibleInset: CGFloat = 8
    public static let notchSafeTopInset: CGFloat = 44
    public static let horizontalScreenMargin: CGFloat = 12
    public static let teleprompterDockGap: CGFloat = 4
    public static let teleprompterSnapDistance: CGFloat = 16
    public static let teleprompterScreenMargin: CGFloat = 8

    public enum HorizontalResizeAnchor: Equatable, Sendable {
        /// Keeps horizontal midpoint stable (setup ↔ active morph).
        case center
        /// Keeps leading edge stable while extending toward trailing edge (side-docked warnings).
        case leading
    }

    /// Notch-safe top-center origin shared by BOTH `RecordingSelectionModeWindow`
    /// and `RecordingCockpitPanel` so handoff produces an exact `0 pt` jump.
    public static func topCenterOrigin(
        panelSize: CGSize,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        horizontalMargin: CGFloat = horizontalScreenMargin
    ) -> CGPoint {
        let topLimit = min(
            visibleFrame.maxY - topVisibleInset,
            screenFrame.maxY - notchSafeTopInset
        )
        let minY = visibleFrame.minY + topVisibleInset
        let maxOriginY = max(minY, topLimit - panelSize.height)
        let y = max(minY, maxOriginY)

        let minX = visibleFrame.minX + horizontalMargin
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - horizontalMargin)
        let centeredX = visibleFrame.midX - panelSize.width / 2
        let x = max(minX, min(centeredX, maxX))

        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// Convenience helper returning the clamped notch-safe top-center frame.
    public static func topCenterFrame(
        panelSize: CGSize,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        horizontalMargin: CGFloat = horizontalScreenMargin
    ) -> CGRect {
        let maxWidth = max(1, visibleFrame.width - horizontalMargin * 2)
        let clampedSize = CGSize(
            width: min(panelSize.width, maxWidth),
            height: panelSize.height
        )
        let origin = topCenterOrigin(
            panelSize: clampedSize,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            horizontalMargin: horizontalMargin
        )
        return CGRect(origin: origin, size: clampedSize)
    }

    /// Computes a resized cockpit frame while keeping `minY` strictly locked
    /// (`0 pt` vertical shift) when width morphs or expands horizontally.
    public static func resizedCockpitFrame(
        currentFrame: CGRect,
        targetSize: CGSize,
        visibleFrame: CGRect,
        anchor: HorizontalResizeAnchor = .center,
        horizontalMargin: CGFloat = horizontalScreenMargin
    ) -> CGRect {
        let maxWidth = max(1, visibleFrame.width - horizontalMargin * 2)
        let width = min(targetSize.width, maxWidth)
        let height = targetSize.height

        let minX = visibleFrame.minX + horizontalMargin
        let maxX = max(minX, visibleFrame.maxX - width - horizontalMargin)
        let rawX: CGFloat = switch anchor {
        case .center:
            currentFrame.midX - width / 2
        case .leading:
            currentFrame.minX
        }
        let x = max(minX, min(rawX, maxX))

        // Preserve `minY` strictly so docked TeleprompterWindow's reading guide never shifts.
        let minY = visibleFrame.minY + topVisibleInset
        let maxY = max(minY, visibleFrame.maxY - height - topVisibleInset)
        let y = max(minY, min(currentFrame.minY, maxY))

        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Places `TeleprompterWindow` flush `4 pt` below `cockpitFrame.minY`, horizontally
    /// centered under `cockpitFrame` (or optional `horizontalCenterX`) and clamped inside `visibleFrame`.
    public static func dockedTeleprompterFrame(
        cockpitFrame: CGRect,
        teleprompterSize: CGSize,
        visibleFrame: CGRect,
        horizontalCenterX: CGFloat? = nil,
        gap: CGFloat = teleprompterDockGap,
        screenMargin: CGFloat = teleprompterScreenMargin
    ) -> CGRect {
        let maxWidth = max(1, visibleFrame.width - screenMargin * 2)
        let maxHeight = max(1, visibleFrame.height - screenMargin * 2)
        let width = min(teleprompterSize.width, maxWidth)
        let height = min(teleprompterSize.height, maxHeight)

        let minX = visibleFrame.minX + screenMargin
        let maxX = max(minX, visibleFrame.maxX - width - screenMargin)
        let centerX = horizontalCenterX ?? cockpitFrame.midX
        let x = max(minX, min(centerX - width / 2, maxX))

        let desiredY = cockpitFrame.minY - gap - height
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - height - screenMargin)
        let y = max(minY, min(desiredY, maxY))

        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Returns true when a user-dragged `TeleprompterWindow` is within the `16 pt` snap-dock
    /// threshold beneath `cockpitFrame` and horizontally overlapping the cockpit footprint.
    public static func shouldSnapTeleprompterToCockpit(
        teleprompterFrame: CGRect,
        cockpitFrame: CGRect,
        gap: CGFloat = teleprompterDockGap,
        threshold: CGFloat = teleprompterSnapDistance
    ) -> Bool {
        let targetTopY = cockpitFrame.minY - gap
        let verticalDistance = abs(teleprompterFrame.maxY - targetTopY)
        guard verticalDistance <= threshold else { return false }
        let horizontallyAligned = teleprompterFrame.maxX >= cockpitFrame.minX - threshold
            && teleprompterFrame.minX <= cockpitFrame.maxX + threshold
        return horizontallyAligned
    }
}
