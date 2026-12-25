import CoreGraphics

public enum OverlayHorizontalAlignment: Sendable, Equatable {
    case center
    case leading
}

/// Placement for the floating controls and preview of both screen-based long captures.
///
/// Coordinates are AppKit bottom-left. Bounds must be the screen's `visibleFrame`
/// so Dock and menu bar never cover the chrome.
public enum ScrollCaptureOverlayPlacement {
    public static let defaultControlsSize = CGSize(width: 300, height: 52)
    public static let defaultControlsGap: CGFloat = 10
    public static let defaultMargin: CGFloat = 8
    /// Margin shared with `CaptureAllInOneAnnotationOverlay` for the unified leading-anchored stage dock.
    public static let unifiedDockMargin: CGFloat = 12
    /// Vertical clearance budget shared with `CaptureAllInOneAnnotationOverlay` (44pt bar + 4pt gap + 48pt subbar)
    /// so Still, Scroll, and Subtitles choose the same vertical edge in the 66–117pt below-selection band.
    public static let unifiedDockDecisionHeight: CGFloat = 96
    public static let defaultPreviewWidth: CGFloat = 252
    public static let narrowPreviewWidth: CGFloat = 240
    public static let narrowDisplayWidthThreshold: CGFloat = 1_280
    public static let defaultPreviewGap: CGFloat = 12
    public static let defaultMaxPreviewHeight: CGFloat = 400

    /// Prefer below the selection, then above, then inside the visible area.
    public static func controlsFrame(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        controlsSize: CGSize = defaultControlsSize,
        preferTopInside: Bool = false,
        gap: CGFloat = defaultControlsGap,
        margin: CGFloat = defaultMargin,
        horizontalAlignment: OverlayHorizontalAlignment = .center,
        verticalDecisionHeight: CGFloat? = nil
    ) -> CGRect {
        let selection = selectionRect.standardized
        let visible = visibleFrame.standardized
        let width = max(0, min(controlsSize.width, max(0, visible.width - margin * 2)))
        let height = max(0, min(controlsSize.height, max(0, visible.height - margin * 2)))
        let decisionHeight = max(height, min(verticalDecisionHeight ?? height, max(0, visible.height - margin * 2)))

        let belowY = selection.minY - height - gap
        let aboveY = selection.maxY + gap
        let belowSpace = selection.minY - visible.minY
        let aboveSpace = visible.maxY - selection.maxY
        let requiredSpace = decisionHeight + gap + margin

        let y: CGFloat
        if belowSpace >= requiredSpace {
            y = belowY
        } else if aboveSpace >= requiredSpace {
            y = aboveY
        } else {
            y = OverlayPlacementMath.clampedOrigin(
                value: preferTopInside ? selection.maxY - height - margin : selection.minY + margin,
                lowerBound: visible.minY + margin,
                upperBound: visible.maxY - height - margin
            )
        }

        let preferredX: CGFloat = switch horizontalAlignment {
        case .center:
            selection.midX - width / 2
        case .leading:
            selection.minX
        }
        let x = OverlayPlacementMath.clampedOrigin(
            value: preferredX,
            lowerBound: visible.minX + margin,
            upperBound: visible.maxX - width - margin
        )

        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Prefer right side, then left side, then auto-collapse (`nil`).
    /// Only cover the selection when `allowInset` is explicitly requested.
    public static func previewFrame(
        selectionRect: CGRect,
        visibleFrame: CGRect,
        avoiding controls: CGRect? = nil,
        allowInset: Bool = false,
        previewWidth: CGFloat = defaultPreviewWidth,
        maxPreviewHeight: CGFloat = defaultMaxPreviewHeight,
        minimumHeight: CGFloat = 0,
        gap: CGFloat = defaultPreviewGap,
        margin: CGFloat = defaultMargin
    ) -> CGRect? {
        let selection = selectionRect.standardized
        let visible = visibleFrame.standardized
        let bounds = visible.insetBy(dx: margin, dy: margin)
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let targetWidth: CGFloat
        if previewWidth == defaultPreviewWidth && visible.width < narrowDisplayWidthThreshold {
            targetWidth = min(narrowPreviewWidth, bounds.width)
        } else {
            targetWidth = min(previewWidth, bounds.width)
        }
        guard targetWidth > 0 else { return nil }

        let adaptiveMinWidth = previewWidth > narrowPreviewWidth
            ? min(narrowPreviewWidth, bounds.width)
            : targetWidth
        let availableRight = bounds.maxX - (selection.maxX + gap)
        let availableLeft = (selection.minX - gap) - bounds.minX

        let x: CGFloat
        let width: CGFloat
        let inset: Bool

        if availableRight >= targetWidth {
            width = targetWidth
            x = selection.maxX + gap
            inset = false
        } else if availableRight >= adaptiveMinWidth {
            width = adaptiveMinWidth
            x = selection.maxX + gap
            inset = false
        } else if availableLeft >= targetWidth {
            width = targetWidth
            x = selection.minX - gap - width
            inset = false
        } else if availableLeft >= adaptiveMinWidth {
            width = adaptiveMinWidth
            x = selection.minX - gap - width
            inset = false
        } else {
            guard allowInset else { return nil }
            width = targetWidth
            x = bounds.minX
            inset = true
        }

        let preferredHeight = inset ? maxPreviewHeight : max(minimumHeight, selection.height)
        var height = min(preferredHeight, maxPreviewHeight, visible.height - 2 * margin)
        guard height > 0 else { return nil }
        var y = OverlayPlacementMath.clampedOrigin(
            value: inset ? bounds.maxY - height : selection.midY - height / 2,
            lowerBound: bounds.minY, upperBound: bounds.maxY - height
        )

        // A short selection can have a taller side preview and a wider toolbar.
        if let controls, controls.insetBy(dx: -gap, dy: -gap)
            .intersects(CGRect(x: x, y: y, width: width, height: height)) {
            let above = bounds.maxY - controls.maxY - gap
            let below = controls.minY - bounds.minY - gap
            let useAbove = min(above, below) >= height ? selection.midY >= controls.midY : above > below
            height = min(height, max(above, below))
            guard height > 0 else { return nil }
            y = useAbove ? controls.maxY + gap : controls.minY - gap - height
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
