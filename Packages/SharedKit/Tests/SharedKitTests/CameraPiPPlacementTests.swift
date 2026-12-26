import CoreGraphics
import Testing
@testable import SharedKit

@Suite("CameraPiPPlacement")
struct CameraPiPPlacementTests {
    private let visibleFrame = CGRect(x: 0, y: 0, width: 1_000, height: 800)
    private let defaultSize = CGSize(width: 160, height: 120)

    @Test("Restored frame takes precedence over default placement")
    func restoredFrameTakesPrecedence() {
        let restoredFrame = CGRect(x: 100, y: 200, width: 220, height: 180)
        let recordingFrame = CGRect(x: 200, y: 100, width: 400, height: 300)

        let frame = CameraPiPPlacement.frame(
            restoredFrame: restoredFrame,
            defaultSize: defaultSize,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )

        #expect(frame == restoredFrame)
    }

    @Test("Restored dimensions are preserved while origin is clamped")
    func restoredDimensionsArePreserved() {
        let restoredFrame = CGRect(x: 950, y: 760, width: 220, height: 180)

        let frame = CameraPiPPlacement.frame(
            restoredFrame: restoredFrame,
            defaultSize: defaultSize,
            recordingFrame: nil,
            visibleFrame: visibleFrame
        )

        #expect(frame.size == restoredFrame.size)
        #expect(frame.origin == CGPoint(x: 772, y: 612))
    }

    @Test("Default fallback uses existing recording-relative placement")
    func defaultFallbackUsesRecordingPlacement() {
        let recordingFrame = CGRect(x: 100, y: 50, width: 500, height: 300)

        let frame = CameraPiPPlacement.frame(
            restoredFrame: nil,
            defaultSize: defaultSize,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )

        #expect(frame == CGRect(x: 270, y: 70, width: 160, height: 120))
    }

    @Test("Default fallback uses screen placement without recording frame")
    func defaultFallbackUsesScreenPlacement() {
        let frame = CameraPiPPlacement.frame(
            restoredFrame: nil,
            defaultSize: defaultSize,
            recordingFrame: nil,
            visibleFrame: visibleFrame
        )

        #expect(frame == CGRect(x: 808, y: 32, width: 160, height: 120))
    }

    @Test("Frames are clamped inside visible bounds")
    func framesAreClampedInsideVisibleBounds() {
        let restoredFrame = CGRect(x: -40, y: -30, width: 160, height: 120)

        let frame = CameraPiPPlacement.frame(
            restoredFrame: restoredFrame,
            defaultSize: defaultSize,
            recordingFrame: nil,
            visibleFrame: visibleFrame
        )

        #expect(frame == CGRect(x: 8, y: 8, width: 160, height: 120))
    }

    @Test("Restart restoration keeps the stored PiP frame when presentation is active")
    func restartRestorationKeepsStoredPiPFrameWhenPresentationIsActive() {
        let presentationFrame = CGRect(x: 50, y: 50, width: 700, height: 500)
        let storedPiPFrame = CGRect(x: 120, y: 140, width: 160, height: 120)

        let state = CameraPiPPlacement.restorationState(
            currentFrame: presentationFrame,
            storedPiPFrame: storedPiPFrame,
            presentationModeActive: true
        )

        #expect(state.restoredFrame == storedPiPFrame)
        #expect(state.presentationModeActive)
    }

    @Test("Restart restoration keeps the current frame when presentation is inactive")
    func restartRestorationKeepsCurrentFrameWhenPresentationIsInactive() {
        let currentFrame = CGRect(x: 120, y: 140, width: 160, height: 120)

        let state = CameraPiPPlacement.restorationState(
            currentFrame: currentFrame,
            storedPiPFrame: CGRect(x: 40, y: 40, width: 700, height: 500),
            presentationModeActive: false
        )

        #expect(state.restoredFrame == currentFrame)
        #expect(!state.presentationModeActive)
    }

    @Test("Initial frame restores presentation mode to the recording frame")
    func initialFrameRestoresPresentationModeToRecordingFrame() {
        let recordingFrame = CGRect(x: 100, y: 80, width: 600, height: 420)
        let state = CameraPiPRestorationState(
            restoredFrame: CGRect(x: 120, y: 140, width: 160, height: 120),
            presentationModeActive: true
        )

        let frame = CameraPiPPlacement.initialFrame(
            restorationState: state,
            defaultSize: defaultSize,
            recordingFrame: recordingFrame,
            visibleFrame: visibleFrame
        )

        #expect(frame == recordingFrame)
    }

    @Test("Fade alpha stays full when feature is disabled")
    func fadeAlphaStaysFullWhenDisabled() {
        #expect(
            CameraPiPPlacement.fadeAlpha(
                enabled: false,
                presentationModeActive: false,
                pointerInside: true
            ) == CameraPiPPlacement.fadeFullAlpha
        )
    }

    @Test("Fade alpha stays full while idle and enabled")
    func fadeAlphaStaysFullWhileIdleAndEnabled() {
        #expect(
            CameraPiPPlacement.fadeAlpha(
                enabled: true,
                presentationModeActive: false,
                pointerInside: false
            ) == CameraPiPPlacement.fadeFullAlpha
        )
    }

    @Test("Fade alpha drops while pointer is over PiP")
    func fadeAlphaDropsWhilePointerInside() {
        #expect(
            CameraPiPPlacement.fadeAlpha(
                enabled: true,
                presentationModeActive: false,
                pointerInside: true
            ) == CameraPiPPlacement.fadeHoverAlpha
        )
    }

    @Test("Fade alpha stays full in presentation mode even when pointer is over PiP")
    func fadeAlphaStaysFullInPresentationMode() {
        #expect(
            CameraPiPPlacement.fadeAlpha(
                enabled: true,
                presentationModeActive: true,
                pointerInside: true
            ) == CameraPiPPlacement.fadeFullAlpha
        )
    }

    @Test("Click-through is independent of fade and only needs option + hover")
    func clickThroughRequiresOptionAndHover() {
        #expect(
            !CameraPiPPlacement.shouldClickThrough(
                clickThroughEnabled: false,
                presentationModeActive: false,
                pointerInside: true
            )
        )
        #expect(
            !CameraPiPPlacement.shouldClickThrough(
                clickThroughEnabled: true,
                presentationModeActive: false,
                pointerInside: false
            )
        )
        #expect(
            CameraPiPPlacement.shouldClickThrough(
                clickThroughEnabled: true,
                presentationModeActive: false,
                pointerInside: true
            )
        )
    }

    @Test("Click-through is never active in fullscreen presentation mode")
    func clickThroughDisabledInPresentationMode() {
        #expect(
            !CameraPiPPlacement.shouldClickThrough(
                clickThroughEnabled: true,
                presentationModeActive: true,
                pointerInside: true
            )
        )
        #expect(
            !CameraPiPPlacement.shouldClickThrough(
                clickThroughEnabled: true,
                presentationModeActive: true,
                pointerInside: false
            )
        )
    }

    @Test("Size computes aspect-correct dimensions for every camera shape")
    func sizeComputesAspectCorrectDimensions() {
        #expect(CameraPiPPlacement.size(for: .circle, shorterDimension: 150) == CGSize(width: 150, height: 150))
        #expect(CameraPiPPlacement.size(for: .square, shorterDimension: 180) == CGSize(width: 180, height: 180))

        let landscape = CameraPiPPlacement.size(for: .landscape, shorterDimension: 180)
        #expect(landscape.width == 320)
        #expect(landscape.height == 180)

        let portrait = CameraPiPPlacement.size(for: .portrait, shorterDimension: 180)
        #expect(portrait.width == 180)
        #expect(portrait.height == 320)
    }

    @Test("isSmaller uses a 0.5pt tolerance along either axis")
    func isSmallerUsesHalfPointTolerance() {
        let reference = CGSize(width: 200, height: 150)
        #expect(!CameraPiPPlacement.isSmaller(reference, than: reference))
        #expect(!CameraPiPPlacement.isSmaller(CGSize(width: 199.5, height: 149.5), than: reference))
        #expect(CameraPiPPlacement.isSmaller(CGSize(width: 199.49, height: 150), than: reference))
        #expect(CameraPiPPlacement.isSmaller(CGSize(width: 200, height: 149.49), than: reference))
        #expect(!CameraPiPPlacement.isSmaller(CGSize(width: 220, height: 160), than: reference))
    }

    @Test("fittedSize preserves sizes that fit within margins and scales oversized portrait proportionally")
    func fittedSizePreservesOrScalesProportionally() {
        let constrainedVisible = CGRect(x: 0, y: 0, width: 1280, height: 680)
        let smallSize = CGSize(width: 220, height: 220)
        #expect(CameraPiPPlacement.fittedSize(smallSize, in: constrainedVisible) == smallSize)

        let portrait400 = CameraPiPPlacement.size(for: .portrait, shorterDimension: 400)
        let fitted = CameraPiPPlacement.fittedSize(portrait400, in: constrainedVisible)
        // maxHeight = 680 - 16 = 664; scale = 664 / (400 / (9/16)) = 664 * 9 / 6400 = 0.93375
        // width = floor(400 * 0.93375) = 373, height = floor(711.111... * 0.93375) = 664
        #expect(fitted == CGSize(width: 373, height: 664))
        let clamped = CameraPiPPlacement.clampedFrame(
            CGRect(origin: .zero, size: fitted),
            in: constrainedVisible
        )
        #expect(constrainedVisible.contains(clamped))

        // When visibleFrame is narrower than 2 * margin, fallback uses full visibleFrame dimension.
        let tinyVisible = CGRect(x: 0, y: 0, width: 12, height: 12)
        let fittedTiny = CameraPiPPlacement.fittedSize(CGSize(width: 100, height: 50), in: tinyVisible)
        #expect(fittedTiny == CGSize(width: 12, height: 6))

        // Degenerate zero sizes pass through unchanged.
        #expect(CameraPiPPlacement.fittedSize(.zero, in: constrainedVisible) == .zero)
        #expect(CameraPiPPlacement.fittedSize(smallSize, in: .zero) == smallSize)
    }

    @Test("visibleShape distinguishes masked transparent corners, genuine overlap, and minimum penetration")
    func visibleShapeHandlesMaskedCornersAndPenetration() {
        let circleRect = CGRect(x: 500, y: 500, width: 160, height: 160)
        let disjointRecording = CGRect(x: 0, y: 0, width: 100, height: 100)
        let circleCornerOnly = CGRect(x: 100, y: 200, width: 410, height: 310) // 10x10 corner overlap
        let circleDiscOverlap = CGRect(x: 100, y: 200, width: 440, height: 340) // 40x40 corner overlap

        #expect(!CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: disjointRecording))
        #expect(!CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: circleCornerOnly))
        #expect(CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: circleDiscOverlap))

        // Grazing 273x273 circle over 40x40 corner: radius=136.5, distance from center=(136.5,136.5)
        // to (40,40) is hypot(96.5, 96.5) ≈ 136.4716, so radial penetration ≈ 0.0284 pt.
        let grazingCircle = CGRect(x: 0, y: 0, width: 273, height: 273)
        let corner40 = CGRect(x: 0, y: 0, width: 40, height: 40)
        #expect(CameraPiPPlacement.visibleShape(grazingCircle, shape: .circle, intersects: corner40, minimumPenetration: 0))
        #expect(!CameraPiPPlacement.visibleShape(grazingCircle, shape: .circle, intersects: corner40, minimumPenetration: 1))

        // Deep overlap passes substantive minimum penetration.
        #expect(CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: circleDiscOverlap, minimumPenetration: 16))

        // 12 pt rounded-rectangle shapes (.square, .landscape, .portrait):
        // 2x2 corner is outside the 12 pt corner arc (dist = sqrt(10^2 + 10^2) ≈ 14.14 > 12),
        // whereas 10x10 corner is inside (dist = sqrt(2^2 + 2^2) ≈ 2.83 < 12).
        let roundedRect = CGRect(x: 0, y: 0, width: 160, height: 160)
        let corner2x2 = CGRect(x: 0, y: 0, width: 2, height: 2)
        let corner10x10 = CGRect(x: 0, y: 0, width: 10, height: 10)
        for shape in [CameraShape.square, .landscape, .portrait] {
            #expect(!CameraPiPPlacement.visibleShape(roundedRect, shape: shape, intersects: corner2x2))
            #expect(CameraPiPPlacement.visibleShape(roundedRect, shape: shape, intersects: corner10x10))
            #expect(CameraPiPPlacement.visibleShape(roundedRect, shape: shape, intersects: corner10x10, minimumPenetration: 8))
            #expect(!CameraPiPPlacement.visibleShape(roundedRect, shape: shape, intersects: corner10x10, minimumPenetration: 10))
        }
    }

    @Test("substantiveOverlapThreshold clamps to 16pt, visible Dock intersection, and 0 when disjoint")
    func substantiveOverlapThresholdHandlesNormalDockClippedAndDisjoint() {
        let largeRecording = CGRect(x: 100, y: 100, width: 500, height: 400)
        let largeVisible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        #expect(
            CameraPiPPlacement.substantiveOverlapThreshold(
                size: CGSize(width: 220, height: 220),
                recordingFrame: largeRecording,
                visibleFrame: largeVisible
            ) == 16
        )
        #expect(
            CameraPiPPlacement.substantiveOverlapThreshold(
                size: CGSize(width: 25, height: 25),
                recordingFrame: largeRecording,
                visibleFrame: nil
            ) == 10
        )

        // Partially Dock-obscured corner: visible intersection is 40x15 -> 15 * 0.4 = 6.0 pt.
        let dockVisible = CGRect(x: 0, y: 60, width: 1440, height: 800)
        let dockCorner = CGRect(x: 0, y: 35, width: 40, height: 40)
        #expect(
            CameraPiPPlacement.substantiveOverlapThreshold(
                size: CGSize(width: 400, height: 400),
                recordingFrame: dockCorner,
                visibleFrame: dockVisible
            ) == 6.0
        )

        // Disjoint recording and visible frame -> 0.
        let offscreenRecording = CGRect(x: 0, y: 0, width: 40, height: 40)
        #expect(
            CameraPiPPlacement.substantiveOverlapThreshold(
                size: CGSize(width: 200, height: 200),
                recordingFrame: offscreenRecording,
                visibleFrame: dockVisible
            ) == 0
        )
        #expect(
            CameraPiPPlacement.substantiveOverlapThreshold(
                size: CGSize(width: 200, height: 200),
                recordingFrame: .zero,
                visibleFrame: nil
            ) == 0
        )
    }

    @Test("repositionedFrame preserves default placement, falls back to edges, and scales down for tiny corners")
    func repositionedFrameCascadeAndScaling() {
        let screenVisible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let largeRecording = CGRect(x: 200, y: 150, width: 800, height: 500)

        // Default bottom-center placement is preserved when it already overlaps substantively.
        let defaultResult = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 200, height: 200),
            shape: .circle,
            recordingFrame: largeRecording,
            visibleFrame: screenVisible
        )
        #expect(defaultResult == CGRect(x: 500, y: 170, width: 200, height: 200))

        // Large 220x220 circle on tiny edge recording area (40x40 at left edge) stays in bounds with visible overlap.
        let edgeSmallArea = CGRect(x: 0, y: 200, width: 40, height: 40)
        let edgeResult = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 220, height: 220),
            shape: .circle,
            recordingFrame: edgeSmallArea,
            visibleFrame: screenVisible
        )
        #expect(screenVisible.contains(edgeResult))
        #expect(
            CameraPiPPlacement.visibleShape(
                edgeResult,
                shape: .circle,
                intersects: edgeSmallArea,
                minimumPenetration: CameraPiPPlacement.substantiveOverlapThreshold(
                    size: edgeResult.size,
                    recordingFrame: edgeSmallArea,
                    visibleFrame: screenVisible
                )
            )
        )

        // 400x400 circle flush on 40x40 bottom-left corner must scale down with >= 12pt radial penetration.
        let cornerSmallArea = CGRect(x: 0, y: 0, width: 40, height: 40)
        let cornerResult = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 400, height: 400),
            shape: .circle,
            recordingFrame: cornerSmallArea,
            visibleFrame: screenVisible
        )
        #expect(screenVisible.contains(cornerResult))
        #expect(CameraPiPPlacement.isSmaller(cornerResult.size, than: CGSize(width: 400, height: 400)))
        #expect(Self.circleRadialPenetration(cornerResult, into: cornerSmallArea) >= 12.0)

        // Oversized 400pt portrait on constrained 1280x680 visible screen fits inside visibleFrame.
        let constrainedVisible = CGRect(x: 0, y: 0, width: 1280, height: 680)
        let portrait400 = CameraPiPPlacement.size(for: .portrait, shorterDimension: 400)
        let constrainedResult = CameraPiPPlacement.repositionedFrame(
            size: portrait400,
            shape: .portrait,
            recordingFrame: constrainedVisible,
            visibleFrame: constrainedVisible
        )
        #expect(constrainedVisible.contains(constrainedResult))
        #expect(constrainedResult.size == CameraPiPPlacement.fittedSize(portrait400, in: constrainedVisible))
    }

    @Test("adjustedFrameForGeometryChange anchors top-left, clamps, and repositions when overlap is lost")
    func adjustedFrameForGeometryChangeAnchorsClampsAndRepositions() {
        let screenVisible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let baseFrame = CGRect(x: 300, y: 400, width: 160, height: 160) // top-left = (300, 560)

        // Without visibleFrame or recordingFrame, keeps top-left anchored.
        let unconstrained = CameraPiPPlacement.adjustedFrameForGeometryChange(
            from: baseFrame,
            requestedShape: .landscape,
            requestedSize: CGSize(width: 320, height: 180),
            recordingFrame: nil,
            visibleFrame: nil
        )
        #expect(unconstrained == CGRect(x: 300, y: 380, width: 320, height: 180))

        // With visibleFrame but no recordingFrame, clamps inside visibleFrame.
        let clampedOnly = CameraPiPPlacement.adjustedFrameForGeometryChange(
            from: CGRect(x: 1300, y: 800, width: 100, height: 100),
            requestedShape: .square,
            requestedSize: CGSize(width: 200, height: 200),
            recordingFrame: nil,
            visibleFrame: screenVisible
        )
        #expect(screenVisible.contains(clampedOnly))
        #expect(clampedOnly == CGRect(x: 1232, y: 692, width: 200, height: 200))

        // With recordingFrame where top-left resize loses overlap (e.g. switching square -> circle at corner),
        // falls back to repositionedFrame with substantive overlap.
        let cornerRecording = CGRect(x: 0, y: 0, width: 40, height: 40)
        let repositioned = CameraPiPPlacement.adjustedFrameForGeometryChange(
            from: CGRect(x: 0, y: 0, width: 200, height: 200),
            requestedShape: .circle,
            requestedSize: CGSize(width: 400, height: 400),
            recordingFrame: cornerRecording,
            visibleFrame: screenVisible
        )
        #expect(screenVisible.contains(repositioned))
        #expect(Self.circleRadialPenetration(repositioned, into: cornerRecording) >= 12.0)

        // Oversized portrait on constrained 1280x680 visible screen scales proportionally and stays inside bounds.
        let constrainedVisible = CGRect(x: 0, y: 0, width: 1280, height: 680)
        let portrait400 = CameraPiPPlacement.size(for: .portrait, shorterDimension: 400)
        let adjustedConstrained = CameraPiPPlacement.adjustedFrameForGeometryChange(
            from: CGRect(x: 440, y: 140, width: 400, height: 400),
            requestedShape: .portrait,
            requestedSize: portrait400,
            recordingFrame: constrainedVisible,
            visibleFrame: constrainedVisible
        )
        #expect(constrainedVisible.contains(adjustedConstrained))
        let aspectRatio = adjustedConstrained.width / adjustedConstrained.height
        #expect(abs(aspectRatio - CameraShape.portrait.aspectRatio) <= 0.02)
    }

    @Test("needsReposition checks substantive overlap, visible bounds, and auto-scaled growth")
    func needsRepositionEvaluatesOverlapBoundsAndRecovery() {
        let screenVisible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let largeRecording = CGRect(x: 100, y: 200, width: 440, height: 340)

        // Clean overlap inside visible bounds does not need reposition.
        let validFrame = CGRect(x: 200, y: 260, width: 220, height: 220)
        #expect(
            !CameraPiPPlacement.needsReposition(
                effectiveFrame: validFrame,
                shape: .circle,
                recordingFrame: largeRecording,
                visibleFrame: screenVisible,
                isAutomaticallyScaled: false,
                requestedSize: CGSize(width: 220, height: 220)
            )
        )

        // Grazing 273x273 circular overlap (0.0284 pt) requires reposition.
        let grazingFrame = CGRect(
            x: largeRecording.maxX - 40,
            y: largeRecording.maxY - 40,
            width: 273,
            height: 273
        )
        #expect(
            CameraPiPPlacement.needsReposition(
                effectiveFrame: grazingFrame,
                shape: .circle,
                recordingFrame: largeRecording,
                visibleFrame: screenVisible,
                isAutomaticallyScaled: false,
                requestedSize: CGSize(width: 273, height: 273)
            )
        )

        // Frame protruding outside visibleFrame requires reposition even if overlapping recordingFrame.
        let protrudingFrame = CGRect(x: -10, y: 260, width: 220, height: 220)
        #expect(
            CameraPiPPlacement.needsReposition(
                effectiveFrame: protrudingFrame,
                shape: .circle,
                recordingFrame: CGRect(x: 0, y: 200, width: 440, height: 340),
                visibleFrame: screenVisible,
                isAutomaticallyScaled: false,
                requestedSize: CGSize(width: 220, height: 220)
            )
        )

        // Auto-scaled PiP that can now grow back toward requestedSize requires reposition,
        // while staying in the same tiny corner does not.
        let tinyCorner = CGRect(x: 0, y: 0, width: 8, height: 8)
        let requested220 = CGSize(width: 220, height: 220)
        let scaledCornerFrame = CameraPiPPlacement.repositionedFrame(
            size: requested220,
            shape: .circle,
            recordingFrame: tinyCorner,
            visibleFrame: screenVisible
        )
        #expect(CameraPiPPlacement.isSmaller(scaledCornerFrame.size, than: requested220))
        #expect(
            !CameraPiPPlacement.needsReposition(
                effectiveFrame: scaledCornerFrame,
                shape: .circle,
                recordingFrame: tinyCorner,
                visibleFrame: screenVisible,
                isAutomaticallyScaled: true,
                requestedSize: requested220
            )
        )
        #expect(
            CameraPiPPlacement.needsReposition(
                effectiveFrame: scaledCornerFrame,
                shape: .circle,
                recordingFrame: largeRecording,
                visibleFrame: screenVisible,
                isAutomaticallyScaled: true,
                requestedSize: requested220
            )
        )
    }

    /// Independent geometric check for a circle's inward radial penetration into `recordingRect`.
    private static func circleRadialPenetration(_ frame: CGRect, into recordingRect: CGRect) -> CGFloat {
        let overlap = frame.intersection(recordingRect)
        guard !overlap.isNull, !overlap.isEmpty else { return -.infinity }
        let radius = min(frame.width, frame.height) / 2
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let closestX = min(max(center.x, overlap.minX), overlap.maxX)
        let closestY = min(max(center.y, overlap.minY), overlap.maxY)
        return radius - hypot(center.x - closestX, center.y - closestY)
    }

    struct SweepViewport: Sendable, CustomTestStringConvertible {
        let name: String
        let visibleFrame: CGRect

        var testDescription: String { name }

        static let all: [SweepViewport] = [
            SweepViewport(name: "standard-1440x900", visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
            SweepViewport(name: "dock-inset-1440x800", visibleFrame: CGRect(x: 0, y: 60, width: 1440, height: 800)),
            SweepViewport(name: "constrained-1280x680", visibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 680)),
        ]
    }

    private struct SweepScenario: Sendable {
        let name: String
        let recordingFrame: CGRect
        let minimumCircleRadialPenetration: CGFloat?
    }

    private static func sweepScenarios(for visibleFrame: CGRect) -> [SweepScenario] {
        [
            SweepScenario(
                name: "corner-bottom-left-40x40",
                recordingFrame: CGRect(x: visibleFrame.minX, y: visibleFrame.minY, width: 40, height: 40),
                minimumCircleRadialPenetration: 12.0
            ),
            SweepScenario(
                name: "corner-top-right-40x40",
                recordingFrame: CGRect(x: visibleFrame.maxX - 40, y: visibleFrame.maxY - 40, width: 40, height: 40),
                minimumCircleRadialPenetration: 12.0
            ),
            SweepScenario(
                name: "edge-left-40x40",
                recordingFrame: CGRect(x: visibleFrame.minX, y: visibleFrame.minY + 200, width: 40, height: 40),
                minimumCircleRadialPenetration: nil
            ),
            SweepScenario(
                name: "tiny-corner-8x8",
                recordingFrame: CGRect(x: visibleFrame.minX, y: visibleFrame.minY, width: 8, height: 8),
                minimumCircleRadialPenetration: nil
            ),
            SweepScenario(
                name: "dock-obscured-40x15",
                recordingFrame: CGRect(x: visibleFrame.minX, y: visibleFrame.minY - 25, width: 40, height: 40),
                minimumCircleRadialPenetration: 6.0
            ),
            SweepScenario(
                name: "large-center",
                recordingFrame: CGRect(
                    x: visibleFrame.minX + 160,
                    y: visibleFrame.minY + 120,
                    width: visibleFrame.width - 320,
                    height: visibleFrame.height - 240
                ),
                minimumCircleRadialPenetration: nil
            ),
        ]
    }

    @Test(
        "Exhaustive sweep across all custom sizes 80...400, shapes, viewports, and challenging recording rects",
        arguments: CameraShape.allCases, SweepViewport.all
    )
    func exhaustiveGeometrySweep(shape: CameraShape, viewport: SweepViewport) {
        let visibleFrame = viewport.visibleFrame
        let scenarios = Self.sweepScenarios(for: visibleFrame)

        for shorter in 80...400 {
            let requestedSize = CameraPiPPlacement.size(for: shape, shorterDimension: CGFloat(shorter))

            for scenario in scenarios {
                let recordingFrame = scenario.recordingFrame
                let result = CameraPiPPlacement.repositionedFrame(
                    size: requestedSize,
                    shape: shape,
                    recordingFrame: recordingFrame,
                    visibleFrame: visibleFrame
                )

                #expect(
                    visibleFrame.contains(result),
                    "Out of bounds for shape=\(shape) shorter=\(shorter) viewport=\(viewport.name) scenario=\(scenario.name): result=\(result) visible=\(visibleFrame)"
                )

                let expectedThreshold = CameraPiPPlacement.substantiveOverlapThreshold(
                    size: result.size,
                    recordingFrame: recordingFrame,
                    visibleFrame: visibleFrame
                )
                #expect(
                    CameraPiPPlacement.visibleShape(
                        result,
                        shape: shape,
                        intersects: recordingFrame,
                        minimumPenetration: expectedThreshold
                    ),
                    "Missing substantive overlap for shape=\(shape) shorter=\(shorter) viewport=\(viewport.name) scenario=\(scenario.name): result=\(result) threshold=\(expectedThreshold)"
                )

                if shape == .circle, let minRadial = scenario.minimumCircleRadialPenetration {
                    let radial = Self.circleRadialPenetration(result, into: recordingFrame)
                    #expect(
                        radial >= minRadial,
                        "Insufficient radial penetration (\(radial) < \(minRadial)) for shorter=\(shorter) viewport=\(viewport.name) scenario=\(scenario.name): result=\(result)"
                    )
                }

                let autoScaled = CameraPiPPlacement.isSmaller(result.size, than: requestedSize)
                let needsAgain = CameraPiPPlacement.needsReposition(
                    effectiveFrame: result,
                    shape: shape,
                    recordingFrame: recordingFrame,
                    visibleFrame: visibleFrame,
                    isAutomaticallyScaled: autoScaled,
                    requestedSize: requestedSize
                )
                #expect(
                    !needsAgain,
                    "Non-idempotent reposition for shape=\(shape) shorter=\(shorter) viewport=\(viewport.name) scenario=\(scenario.name): result=\(result) autoScaled=\(autoScaled)"
                )
            }
        }
    }

    @Test(
        "Corner-to-center recovery restores fitted requested size across all custom sizes 80...400",
        arguments: CameraShape.allCases, SweepViewport.all
    )
    func cornerToCenterRecoverySweep(shape: CameraShape, viewport: SweepViewport) {
        let visibleFrame = viewport.visibleFrame
        let tinyCorner = CGRect(x: visibleFrame.minX, y: visibleFrame.minY, width: 8, height: 8)
        let largeCenter = CGRect(
            x: visibleFrame.minX + 160,
            y: visibleFrame.minY + 120,
            width: visibleFrame.width - 320,
            height: visibleFrame.height - 240
        )

        for shorter in 80...400 {
            let requestedSize = CameraPiPPlacement.size(for: shape, shorterDimension: CGFloat(shorter))
            let fittedRequested = CameraPiPPlacement.fittedSize(requestedSize, in: visibleFrame)

            let scaledInCorner = CameraPiPPlacement.repositionedFrame(
                size: requestedSize,
                shape: shape,
                recordingFrame: tinyCorner,
                visibleFrame: visibleFrame
            )

            if shape == .circle {
                #expect(
                    CameraPiPPlacement.isSmaller(scaledInCorner.size, than: fittedRequested),
                    "Circle shorter=\(shorter) viewport=\(viewport.name) should scale down in 8x8 corner"
                )
            }

            let autoScaled = CameraPiPPlacement.isSmaller(scaledInCorner.size, than: requestedSize)
            if CameraPiPPlacement.isSmaller(scaledInCorner.size, than: fittedRequested) {
                #expect(
                    CameraPiPPlacement.needsReposition(
                        effectiveFrame: scaledInCorner,
                        shape: shape,
                        recordingFrame: largeCenter,
                        visibleFrame: visibleFrame,
                        isAutomaticallyScaled: autoScaled,
                        requestedSize: requestedSize
                    ),
                    "Scaled PiP should trigger reposition on large center for shape=\(shape) shorter=\(shorter) viewport=\(viewport.name)"
                )
            }

            let recovered = CameraPiPPlacement.repositionedFrame(
                size: requestedSize,
                shape: shape,
                recordingFrame: largeCenter,
                visibleFrame: visibleFrame
            )
            #expect(
                recovered.size == fittedRequested,
                "Recovered size \(recovered.size) should equal fitted size \(fittedRequested) for shape=\(shape) shorter=\(shorter) viewport=\(viewport.name)"
            )
            #expect(visibleFrame.contains(recovered))
        }
    }
}
