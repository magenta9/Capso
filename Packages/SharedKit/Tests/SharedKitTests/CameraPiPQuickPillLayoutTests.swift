import CoreGraphics
import Testing
@testable import SharedKit

@Suite("CameraPiPQuickPillLayout")
struct CameraPiPQuickPillLayoutTests {
    private let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
    private let pillSize = CGSize(width: 214, height: 34)

    @Test("Places pill centered below PiP with default 8pt gap when space allows")
    func placesCenteredBelowPiPByDefault() {
        let pipFrame = CGRect(x: 600, y: 300, width: 160, height: 160)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )
        let frame = CameraPiPQuickPillLayout.frame(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        let expected = CGRect(x: 573, y: 258, width: 214, height: 34)
        #expect(result.placement == .below)
        #expect(result.frame == expected)
        #expect(frame == expected)
    }

    @Test("Keeps pill below PiP on the exact bottom-edge threshold")
    func staysBelowOnExactBottomThreshold() {
        // minY (0) + edgeMargin (8) + pillHeight (34) + gap (8) = 50
        let pipFrame = CGRect(x: 600, y: 50, width: 160, height: 160)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        #expect(result.placement == .below)
        #expect(result.frame == CGRect(x: 573, y: 8, width: 214, height: 34))
    }

    @Test("Flips pill above PiP when bottom space is tighter than edge margin")
    func flipsAboveWhenClippedByBottomEdge() {
        // belowY = 49 - 34 - 8 = 7 < 8 (visibleFrame.minY + edgeMargin) -> flips above
        let pipFrame = CGRect(x: 600, y: 49, width: 160, height: 160)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        #expect(result.placement == .above)
        #expect(result.frame == CGRect(x: 573, y: 217, width: 214, height: 34))
    }

    @Test("Clamps pill horizontally inside the left visible edge")
    func clampsToLeftVisibleEdge() {
        let pipFrame = CGRect(x: 16, y: 300, width: 120, height: 120)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        #expect(result.placement == .below)
        #expect(result.frame == CGRect(x: 8, y: 258, width: 214, height: 34))
    }

    @Test("Clamps pill horizontally inside the right visible edge")
    func clampsToRightVisibleEdge() {
        let pipFrame = CGRect(x: 1_304, y: 300, width: 120, height: 120)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        // maxX = 1440 - 8 - 214 = 1218
        #expect(result.placement == .below)
        #expect(result.frame == CGRect(x: 1_218, y: 258, width: 214, height: 34))
    }

    @Test("Handles non-zero display origin and bottom-right flip with right clamping")
    func handlesNonZeroOriginFlipAndClamp() {
        let secondaryVisibleFrame = CGRect(x: 1_920, y: 40, width: 1_280, height: 760)
        // PiP snapped to bottom-right corner of secondary display
        let pipFrame = CGRect(x: 3_060, y: 56, width: 120, height: 120)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: secondaryVisibleFrame
        )

        // belowY = 56 - 34 - 8 = 14 < 40 + 8 (48) -> flips above: 176 + 8 = 184
        // maxX = 3200 - 8 - 214 = 2978
        #expect(result.placement == .above)
        #expect(result.frame == CGRect(x: 2_978, y: 184, width: 214, height: 34))
    }

    @Test("Clamps flipped pill vertically inside top visible edge when PiP spans display height")
    func clampsFlippedPillInsideTopVisibleEdge() {
        let pipFrame = CGRect(x: 600, y: 20, width: 160, height: 860)

        let result = CameraPiPQuickPillLayout.layout(
            pipFrame: pipFrame,
            pillSize: pillSize,
            visibleFrame: visibleFrame
        )

        // Flips above, clamped to maxY = 900 - 8 - 34 = 858
        #expect(result.placement == .above)
        #expect(result.frame == CGRect(x: 573, y: 858, width: 214, height: 34))
    }
}
