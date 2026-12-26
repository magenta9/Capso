import CoreGraphics

public struct CameraPiPRestorationState: Equatable {
    public let restoredFrame: CGRect
    public let presentationModeActive: Bool

    public init(restoredFrame: CGRect, presentationModeActive: Bool) {
        self.restoredFrame = restoredFrame
        self.presentationModeActive = presentationModeActive
    }
}

public enum CameraPiPPlacement {
    public static let defaultScreenMargin: CGFloat = 32
    public static let recordingBottomOffset: CGFloat = 20
    public static let visibleMargin: CGFloat = 8

    /// Opacity applied to the camera PiP when fade-on-hover is enabled and the pointer is over it
    /// (so content behind the PiP is readable without moving the window).
    public static let fadeHoverAlpha: CGFloat = 0.18

    /// Full opacity for the camera PiP (idle, presentation mode, or feature disabled).
    public static let fadeFullAlpha: CGFloat = 1.0

    /// Target window opacity for optional fade-on-hover behavior.
    /// PiP stays fully solid until the pointer enters it, then becomes nearly transparent.
    /// Fullscreen / presentation mode always stays fully opaque.
    public static func fadeAlpha(
        enabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool
    ) -> CGFloat {
        guard enabled, !presentationModeActive else { return fadeFullAlpha }
        return pointerInside ? fadeHoverAlpha : fadeFullAlpha
    }

    /// Whether the small camera PiP should ignore mouse events so clicks hit content behind it.
    /// Independent of fade-on-hover. Requires click-through enabled, pointer over the PiP, and
    /// **not** fullscreen presentation mode (fullscreen always stays interactive).
    public static func shouldClickThrough(
        clickThroughEnabled: Bool,
        presentationModeActive: Bool,
        pointerInside: Bool
    ) -> Bool {
        // Fullscreen / presentation mode always receives clicks (never click-through).
        guard !presentationModeActive else { return false }
        guard clickThroughEnabled, pointerInside else { return false }
        return true
    }

    public static func frame(
        restoredFrame: CGRect?,
        defaultSize: CGSize,
        recordingFrame: CGRect?,
        visibleFrame: CGRect
    ) -> CGRect {
        if let restoredFrame {
            return clampedFrame(restoredFrame, in: visibleFrame)
        }

        return clampedFrame(
            defaultFrame(
                size: defaultSize,
                recordingFrame: recordingFrame,
                visibleFrame: visibleFrame
            ),
            in: visibleFrame
        )
    }

    public static func restorationState(
        currentFrame: CGRect,
        storedPiPFrame: CGRect?,
        presentationModeActive: Bool
    ) -> CameraPiPRestorationState {
        CameraPiPRestorationState(
            restoredFrame: presentationModeActive ? (storedPiPFrame ?? currentFrame) : currentFrame,
            presentationModeActive: presentationModeActive
        )
    }

    public static func initialFrame(
        restorationState: CameraPiPRestorationState?,
        defaultSize: CGSize,
        recordingFrame: CGRect?,
        visibleFrame: CGRect
    ) -> CGRect {
        if restorationState?.presentationModeActive == true, let recordingFrame {
            return recordingFrame
        }

        return frame(
            restoredFrame: restorationState?.restoredFrame,
            defaultSize: defaultSize,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
    }

    public static func defaultFrame(
        size: CGSize,
        recordingFrame: CGRect?,
        visibleFrame: CGRect
    ) -> CGRect {
        let origin: CGPoint
        if let recordingFrame {
            origin = CGPoint(
                x: recordingFrame.midX - size.width / 2,
                y: recordingFrame.minY + recordingBottomOffset
            )
        } else {
            origin = CGPoint(
                x: visibleFrame.maxX - size.width - defaultScreenMargin,
                y: visibleFrame.minY + defaultScreenMargin
            )
        }

        return CGRect(origin: origin, size: size)
    }

    public static func clampedFrame(
        _ frame: CGRect,
        in visibleFrame: CGRect,
        margin: CGFloat = visibleMargin
    ) -> CGRect {
        var clampedFrame = frame
        clampedFrame.origin.x = OverlayPlacementMath.clampedOrigin(
            value: frame.origin.x,
            lowerBound: visibleFrame.minX + margin,
            upperBound: visibleFrame.maxX - frame.width - margin
        )
        clampedFrame.origin.y = OverlayPlacementMath.clampedOrigin(
            value: frame.origin.y,
            lowerBound: visibleFrame.minY + margin,
            upperBound: visibleFrame.maxY - frame.height - margin
        )
        return clampedFrame
    }

    public static func size(for shape: CameraShape, shorterDimension: CGFloat) -> CGSize {
        if shape.aspectRatio >= 1 {
            return CGSize(width: shorterDimension * shape.aspectRatio, height: shorterDimension)
        } else {
            return CGSize(width: shorterDimension, height: shorterDimension / shape.aspectRatio)
        }
    }

    public static func isSmaller(_ size: CGSize, than reference: CGSize) -> Bool {
        size.width + 0.5 < reference.width || size.height + 0.5 < reference.height
    }

    /// Proportionally scales `size` down only when it exceeds `visibleFrame` (respecting
    /// `margin` on each edge when `visibleFrame` is large enough), so oversized presets never
    /// escape the visible screen after `clampedFrame`.
    public static func fittedSize(
        _ size: CGSize,
        in visibleFrame: CGRect,
        margin: CGFloat = visibleMargin
    ) -> CGSize {
        guard size.width > 0, size.height > 0,
              visibleFrame.width > 0, visibleFrame.height > 0 else {
            return size
        }
        let maxWidth = visibleFrame.width > margin * 2
            ? visibleFrame.width - margin * 2
            : visibleFrame.width
        let maxHeight = visibleFrame.height > margin * 2
            ? visibleFrame.height - margin * 2
            : visibleFrame.height
        guard size.width > maxWidth || size.height > maxHeight else {
            return size
        }
        let scale = min(maxWidth / size.width, maxHeight / size.height)
        return CGSize(
            width: max(1, floor(size.width * scale)),
            height: max(1, floor(size.height * scale))
        )
    }

    /// Returns whether the visible masked camera shape (circle or 12 pt rounded rectangle)
    /// inside `frame` overlaps `recordingRect` by at least `minimumPenetration` points (or
    /// any positive visible area when `minimumPenetration <= 0`).
    public static func visibleShape(
        _ frame: CGRect,
        shape: CameraShape,
        intersects recordingRect: CGRect,
        minimumPenetration: CGFloat = 0
    ) -> Bool {
        let overlap = frame.intersection(recordingRect)
        guard !overlap.isNull else { return false }
        let minExtent = max(0, minimumPenetration)
        if minExtent > 0 {
            guard overlap.width >= minExtent, overlap.height >= minExtent else { return false }
        } else {
            guard overlap.width > 0, overlap.height > 0 else { return false }
        }
        let radius: CGFloat = (shape == .circle)
            ? min(frame.width, frame.height) / 2
            : min(12, frame.width / 2, frame.height / 2)
        guard radius > 0 else { return true }
        let inner = frame.insetBy(dx: radius, dy: radius)
        let dx = max(0, max(inner.minX - overlap.maxX, overlap.minX - inner.maxX))
        let dy = max(0, max(inner.minY - overlap.maxY, overlap.minY - inner.maxY))
        if minExtent > 0 {
            if dx == 0, dy == 0 {
                return true
            }
            guard radius > minExtent else { return false }
            let effectiveRadius = radius - minExtent
            return dx * dx + dy * dy <= effectiveRadius * effectiveRadius
        }
        return dx * dx + dy * dy < radius * radius
    }

    /// Minimum inward penetration (in points) required for a PiP window to count as
    /// substantively visible inside `recordingFrame` (bounded to its visible portion when
    /// `visibleFrame` is provided, e.g. selections partially overlapping the Dock or menu bar).
    public static func substantiveOverlapThreshold(
        size: CGSize,
        recordingFrame: CGRect,
        visibleFrame: CGRect? = nil
    ) -> CGFloat {
        let targetRect: CGRect
        if let visibleFrame {
            let visibleIntersection = recordingFrame.intersection(visibleFrame)
            targetRect = visibleIntersection.isNull ? .zero : visibleIntersection
        } else {
            targetRect = recordingFrame
        }
        guard targetRect.width > 0, targetRect.height > 0 else { return 0 }
        return min(
            16,
            min(targetRect.width, targetRect.height) * 0.4,
            min(size.width, size.height) * 0.4
        )
    }

    /// Computes a clamped PiP frame inside `visibleFrame` whose visible masked shape is guaranteed
    /// to overlap `recordingFrame` with substantive visible area, preserving default bottom-center
    /// placement whenever it already intersects `recordingFrame`.
    public static func repositionedFrame(
        size: CGSize,
        shape: CameraShape,
        recordingFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let size = fittedSize(size, in: visibleFrame)
        let minimumOverlap = substantiveOverlapThreshold(
            size: size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        let defaultCandidate = frame(
            restoredFrame: nil,
            defaultSize: size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        if visibleShape(defaultCandidate, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return defaultCandidate
        }
        let centeredOrigin = CGPoint(
            x: recordingFrame.midX - size.width / 2,
            y: recordingFrame.midY - size.height / 2
        )
        let centeredClamped = clampedFrame(
            CGRect(origin: centeredOrigin, size: size),
            in: visibleFrame
        )
        if visibleShape(centeredClamped, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return centeredClamped
        }
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - size.width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - size.height)
        let edgeClamped = CGRect(
            x: min(max(centeredOrigin.x, minX), maxX),
            y: min(max(centeredOrigin.y, minY), maxY),
            width: size.width,
            height: size.height
        )
        if visibleShape(edgeClamped, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            return edgeClamped
        }
        // Geometrically impossible at fixed `size` inside `visibleFrame` (e.g., 400x400 circle
        // vs a 40x40 recording area flush against a screen corner): scale down proportionally
        // to the largest size whose edge-clamped visible shape maintains `minimumOverlap`
        // points of visible camera penetration inside `recordingFrame`.
        let clampedToVisible: (CGSize) -> CGRect = { candidateSize in
            let originX = recordingFrame.midX - candidateSize.width / 2
            let originY = recordingFrame.midY - candidateSize.height / 2
            let xMax = max(visibleFrame.minX, visibleFrame.maxX - candidateSize.width)
            let yMax = max(visibleFrame.minY, visibleFrame.maxY - candidateSize.height)
            return CGRect(
                x: min(max(originX, visibleFrame.minX), xMax),
                y: min(max(originY, visibleFrame.minY), yMax),
                width: candidateSize.width,
                height: candidateSize.height
            )
        }
        let minDimension = max(1, min(size.width, size.height))
        let minScale = min(1, ceil(minimumOverlap) / minDimension)
        let minScaledSize = CGSize(
            width: min(size.width, max(1, ceil(size.width * minScale))),
            height: min(size.height, max(1, ceil(size.height * minScale)))
        )
        let minCandidate = clampedToVisible(minScaledSize)
        let targetPenetration: CGFloat
        var lo: CGFloat
        var best: CGRect
        if visibleShape(minCandidate, shape: shape, intersects: recordingFrame, minimumPenetration: minimumOverlap) {
            targetPenetration = minimumOverlap
            lo = minScale
            best = minCandidate
        } else {
            targetPenetration = 0
            lo = 0
            best = edgeClamped
        }
        var hi: CGFloat = 1
        for _ in 0..<18 {
            let mid = (lo + hi) * 0.5
            let scaled = CGSize(
                width: max(1, floor(size.width * mid)),
                height: max(1, floor(size.height * mid))
            )
            let candidate = clampedToVisible(scaled)
            if visibleShape(candidate, shape: shape, intersects: recordingFrame, minimumPenetration: targetPenetration) {
                best = candidate
                lo = mid
            } else {
                hi = mid
            }
        }
        return best
    }

    public static func adjustedFrameForGeometryChange(
        from baseFrame: CGRect,
        requestedShape: CameraShape,
        requestedSize: CGSize,
        recordingFrame: CGRect?,
        visibleFrame: CGRect?
    ) -> CGRect {
        let fittedRequestedSize = visibleFrame.map { fittedSize(requestedSize, in: $0) } ?? requestedSize
        var newFrame = baseFrame
        // Keep top-left fixed when resizing
        newFrame.origin.y += newFrame.size.height - fittedRequestedSize.height
        newFrame.size = fittedRequestedSize
        guard let visibleFrame else {
            return newFrame
        }
        newFrame = clampedFrame(newFrame, in: visibleFrame)
        guard let recordingFrame else {
            return newFrame
        }
        let minimumOverlap = substantiveOverlapThreshold(
            size: newFrame.size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        if !visibleShape(
            newFrame,
            shape: requestedShape,
            intersects: recordingFrame,
            minimumPenetration: minimumOverlap
        ) || !visibleFrame.contains(newFrame) {
            return repositionedFrame(
                size: fittedRequestedSize,
                shape: requestedShape,
                recordingFrame: recordingFrame,
                visibleFrame: visibleFrame
            )
        }
        return newFrame
    }

    /// Returns whether the PiP's effective frame falls outside `recordingFrame` or `visibleFrame`,
    /// or can recover toward `requestedSize` after automatic scaling, requiring repositioning.
    public static func needsReposition(
        effectiveFrame: CGRect,
        shape: CameraShape,
        recordingFrame: CGRect,
        visibleFrame: CGRect?,
        isAutomaticallyScaled: Bool,
        requestedSize: CGSize
    ) -> Bool {
        let minimumOverlap = substantiveOverlapThreshold(
            size: effectiveFrame.size,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )
        if !visibleShape(
            effectiveFrame,
            shape: shape,
            intersects: recordingFrame,
            minimumPenetration: minimumOverlap
        ) {
            return true
        }
        if let visibleFrame, !visibleFrame.contains(effectiveFrame) {
            return true
        }
        if isAutomaticallyScaled, let visibleFrame {
            let restored = repositionedFrame(
                size: requestedSize,
                shape: shape,
                recordingFrame: recordingFrame,
                visibleFrame: visibleFrame
            )
            if restored.width > effectiveFrame.width + 0.5
                || restored.height > effectiveFrame.height + 0.5 {
                return true
            }
        }
        return false
    }
}

enum OverlayPlacementMath {
    static func clampedOrigin(
        value: CGFloat,
        lowerBound: CGFloat,
        upperBound: CGFloat
    ) -> CGFloat {
        guard lowerBound <= upperBound else { return lowerBound }
        return max(lowerBound, min(value, upperBound))
    }
}
