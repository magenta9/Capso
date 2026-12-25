import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("Capture selection chrome layout")
struct CaptureSelectionChromeLayoutTests {
    @Test("Regular selections expose all eight resize handles")
    func regularHandles() {
        #expect(CaptureSelectionChromeLayout.visibleHandles(
            for: CGSize(width: 320, height: 180),
            isFixedSize: false
        ).count == 8)
    }

    @Test("Small selections keep only corner handles")
    func smallHandles() {
        #expect(CaptureSelectionChromeLayout.visibleHandles(
            for: CGSize(width: 79, height: 180),
            isFixedSize: false
        ) == [.topLeft, .topRight, .bottomRight, .bottomLeft])
        #expect(CaptureSelectionChromeLayout.visibleHandles(
            for: CGSize(width: 180, height: 79),
            isFixedSize: false
        ) == [.topLeft, .topRight, .bottomRight, .bottomLeft])
    }

    @Test("The 80-by-80 boundary exposes all eight resize handles")
    func handleThresholdBoundary() {
        #expect(CaptureSelectionChromeLayout.visibleHandles(
            for: CGSize(width: 80, height: 80),
            isFixedSize: false
        ) == [.topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left])
    }

    @Test("Fixed-size selections hide resize handles")
    func fixedHandles() {
        #expect(CaptureSelectionChromeLayout.visibleHandles(
            for: CGSize(width: 320, height: 180),
            isFixedSize: true
        ).isEmpty)
    }

    @Test("Dimension text uses the multiplication sign")
    func dimensionText() {
        #expect(CaptureSelectionChromeLayout.dimensionText(
            for: CGSize(width: 1_139.6, height: 563.7)
        ) == "1140 × 564")
    }

    @Test("HUD prefers above and falls inside near the top edge")
    func hudPlacement() {
        let bounds = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let hud = CGSize(width: 92, height: 24)
        #expect(CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: CGRect(x: 100, y: 100, width: 500, height: 300),
            hudSize: hud,
            in: bounds
        ) == CGPoint(x: 100, y: 408))
        #expect(CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: CGRect(x: 100, y: 500, width: 500, height: 290),
            hudSize: hud,
            in: bounds
        ) == CGPoint(x: 110, y: 756))
    }

    @Test("Tiny selections at the top edge use the inside top-left fallback")
    func tinyTopEdgeHUDPlacement() {
        let bounds = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let hud = CGSize(width: 92, height: 24)
        let selection = CGRect(x: 100, y: 776, width: 120, height: 24)
        let origin = CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: selection,
            hudSize: hud,
            in: bounds
        )

        #expect(origin == CGPoint(x: 110, y: 766))
    }

    @Test("HUD falls inside when above does not fit")
    func insideHUDPlacement() {
        #expect(CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: CGRect(x: 100, y: 4, width: 500, height: 792),
            hudSize: CGSize(width: 92, height: 24),
            in: CGRect(x: 0, y: 0, width: 1_200, height: 800)
        ) == CGPoint(x: 110, y: 762))
    }

    @Test("Selection HUD layout places preset chip beside dimension pill and keeps both inside bounds")
    func selectionHUDLayoutPlacesPresetChipBesideDimensionPill() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let dimSize = CGSize(width: 190, height: 26)
        let chipSize = CGSize(width: 86, height: 26)

        let above = CaptureSelectionChromeLayout.selectionHUDLayout(
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            dimensionSize: dimSize,
            presetChipSize: chipSize,
            in: bounds
        )
        let aboveChip = try #require(above.presetChipRect)
        #expect(above.dimensionRect == CGRect(x: 100, y: 408, width: 190, height: 26))
        #expect(aboveChip == CGRect(x: 296, y: 408, width: 86, height: 26))
        #expect(bounds.contains(above.dimensionRect))
        #expect(bounds.contains(aboveChip))

        // Near right edge: combined row shifts left so the preset chip stays inside bounds.
        let rightEdge = CaptureSelectionChromeLayout.selectionHUDLayout(
            selectionRect: CGRect(x: 1_060, y: 100, width: 140, height: 300),
            dimensionSize: dimSize,
            presetChipSize: chipSize,
            in: bounds
        )
        let rightChip = try #require(rightEdge.presetChipRect)
        #expect(rightChip.maxX == bounds.maxX)
        #expect(rightChip.minX == rightEdge.dimensionRect.maxX + CaptureSelectionChromeLayout.defaultPresetChipGap)

        // Near top edge: both pills flip inside the top-left of the selection together.
        let topEdge = CaptureSelectionChromeLayout.selectionHUDLayout(
            selectionRect: CGRect(x: 100, y: 500, width: 500, height: 290),
            dimensionSize: dimSize,
            presetChipSize: chipSize,
            in: bounds
        )
        let topChip = try #require(topEdge.presetChipRect)
        #expect(topEdge.dimensionRect.minX == 110)
        #expect(topEdge.dimensionRect.maxY == 780)
        #expect(topChip.minX == topEdge.dimensionRect.maxX + CaptureSelectionChromeLayout.defaultPresetChipGap)
        #expect(topChip.minY == topEdge.dimensionRect.minY)
    }
}
