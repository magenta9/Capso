import CoreGraphics
import Testing
@testable import SharedKit

@Suite("QuickAccessStackGeometry")
struct QuickAccessStackGeometryTests {
    private let screenFrame = CGRect(x: 100, y: 50, width: 1200, height: 800)
    private let visibleFrame = CGRect(x: 100, y: 90, width: 1160, height: 740)
    private let previewSize = CGSize(width: 288, height: 200)

    @Test("Every full preview page fits on its display with no overlap")
    func pageCapacity() {
        for size in [CGSize(width: 640, height: 400), CGSize(width: 900, height: 630), visibleFrame.size] {
            let visible = CGRect(origin: CGPoint(x: -1250, y: 42), size: size)
            let count = QuickAccessStackGeometry.pageCapacity(visibleFrame: visible, windowSize: previewSize)
            #expect(count > 0)
            for position in [QuickAccessPosition.bottomLeft, .centerScreen, .bottomRight] {
                var frames: [CGRect] = []
                for index in 0..<count {
                    let frame = QuickAccessStackGeometry.frame(
                        position: position, screenFrame: visible, visibleFrame: visible,
                        windowSize: previewSize, stackIndex: index, stackCount: count
                    )
                    #expect(visible.contains(frame))
                    #expect(!frames.contains { $0.intersects(frame) })
                    frames.append(frame)
                }
            }
        }
    }

    @Test("A single center-screen preview sits below the visible center")
    func singlePreviewSitsBelowVisibleCenter() {
        let frame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 1
        )

        #expect(frame.midX == visibleFrame.midX)
        #expect(frame.midY == visibleFrame.midY - 48)
    }

    @Test("A two-preview stack is centered as a group")
    func twoPreviewStackIsCentered() {
        let firstFrame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 2
        )
        let secondFrame = QuickAccessStackGeometry.frame(
            position: .centerScreen,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 1,
            stackCount: 2
        )

        let stackMidY = (firstFrame.minY + secondFrame.maxY) / 2
        #expect(firstFrame.midX == visibleFrame.midX)
        #expect(secondFrame.midX == visibleFrame.midX)
        #expect(stackMidY == visibleFrame.midY - 48)
        #expect(secondFrame.minY - firstFrame.maxY == 12)
    }

    @Test("Corner stacks retain their edge inset and bottom-up ordering")
    func bottomCornerPlacement() {
        let leftFrame = QuickAccessStackGeometry.frame(
            position: .bottomLeft,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 1,
            stackCount: 2
        )
        let rightFrame = QuickAccessStackGeometry.frame(
            position: .bottomRight,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: previewSize,
            stackIndex: 0,
            stackCount: 2
        )

        #expect(leftFrame.minX == visibleFrame.minX + 16)
        #expect(leftFrame.minY == visibleFrame.minY + previewSize.height + 28)
        #expect(rightFrame.maxX == visibleFrame.maxX - 16)
        #expect(rightFrame.minY == visibleFrame.minY + 16)
    }

    @Test("Five cards fit on a short destination display in every position", arguments: QuickAccessPosition.allCases)
    func shortDisplayKeepsWholeStackVisible(position: QuickAccessPosition) {
        let shortDisplay = CGRect(x: -1_200, y: -760, width: 1_200, height: 720)
        let frames = (0..<5).map { index in
            QuickAccessStackGeometry.frame(
                position: position,
                screenFrame: shortDisplay,
                visibleFrame: shortDisplay,
                windowSize: previewSize,
                stackIndex: index,
                stackCount: 5
            )
        }

        #expect(frames.allSatisfy { shortDisplay.insetBy(dx: 16, dy: 16).contains($0) })
        #expect(frames[0].minY < frames[1].minY && frames[1].minY < frames[2].minY)
        #expect(frames[3].minY == frames[0].minY)
        #expect(frames[4].minY == frames[1].minY)
        for (index, frame) in frames.enumerated() {
            #expect(!frames.dropFirst(index + 1).contains(where: { frame.intersects($0) }))
        }
    }

    @Test("A collapsed stack peeks out of the bottom of the visible frame in its column")
    func collapsedStackPeeksAtBottomEdge() {
        for position in QuickAccessPosition.allCases {
            let expanded = QuickAccessStackGeometry.frame(
                position: position,
                screenFrame: screenFrame,
                visibleFrame: visibleFrame,
                windowSize: previewSize,
                stackIndex: 0,
                stackCount: 1
            )
            let collapsed = QuickAccessStackGeometry.collapsedFrame(
                position: position,
                screenFrame: screenFrame,
                visibleFrame: visibleFrame,
                windowSize: previewSize,
                peekHeight: 22
            )
            #expect(collapsed == CGRect(x: expanded.minX, y: visibleFrame.minY, width: 288, height: 22))
        }
    }

    @Test("layoutPages packs variable-height cards newest-first without overlap or slot inflation", arguments: QuickAccessPosition.allCases)
    func layoutPagesVariableHeightPacking(position: QuickAccessPosition) {
        let singleColumnDisplay = CGRect(x: 0, y: 0, width: 340, height: 680)
        // Available height = 648.
        // Cards (oldest -> newest): [200, 200, 200, 320]
        // Page 0 (newest-first): [200, 320] => 200 + 12 + 320 = 532 <= 648 (indices 2..<4)
        // Page 1: [200, 200] => 200 + 12 + 200 = 412 <= 648 (indices 0..<2)
        let sizes: [CGSize] = [
            CGSize(width: 288, height: 200),
            CGSize(width: 288, height: 200),
            CGSize(width: 288, height: 200),
            CGSize(width: 288, height: 320),
        ]

        let pages = QuickAccessStackGeometry.layoutPages(
            cardSizes: sizes,
            position: position,
            visibleFrame: singleColumnDisplay
        )

        #expect(pages.count == 2)
        #expect(pages[0].indices == 2..<4)
        #expect(pages[1].indices == 0..<2)
        #expect(pages[0].frames.count == 2)
        #expect(pages[0].frames[0].height == 200)
        #expect(pages[0].frames[1].height == 320)
        #expect(pages[0].frames[1].minY - pages[0].frames[0].maxY == 12)
        for page in pages {
            for (index, rect) in page.frames.enumerated() {
                #expect(singleColumnDisplay.insetBy(dx: 16, dy: 16).contains(rect))
                #expect(!page.frames.dropFirst(index + 1).contains { rect.intersects($0) })
            }
        }
    }

    @Test("layoutPages supports multi-column grids and mixed widths with center-screen vertical centering", arguments: QuickAccessPosition.allCases)
    func layoutPagesMultiColumnAndMixedSizes(position: QuickAccessPosition) {
        let display = CGRect(x: 0, y: 0, width: 700, height: 500)
        // Available width = 668, available height = 468.
        // Mixed regular (288x200), compact (180x101), and failure-expanded (288x260) cards.
        let sizes: [CGSize] = [
            CGSize(width: 288, height: 200),
            CGSize(width: 180, height: 101),
            CGSize(width: 288, height: 260),
            CGSize(width: 180, height: 101),
            CGSize(width: 288, height: 200),
        ]

        let pages = QuickAccessStackGeometry.layoutPages(
            cardSizes: sizes,
            position: position,
            visibleFrame: display
        )

        #expect(pages.count >= 1)
        // Every index in 0..<sizes.count must be covered exactly once across pages (newest-first).
        var covered: [Int] = []
        for page in pages {
            #expect(page.frames.count == page.indices.count)
            for (offset, rect) in page.frames.enumerated() {
                let cardIndex = page.indices.lowerBound + offset
                #expect(rect.size == sizes[cardIndex])
                #expect(display.insetBy(dx: 16, dy: 16).contains(rect))
                #expect(!page.frames.dropFirst(offset + 1).contains { rect.intersects($0) })
                covered.append(cardIndex)
            }
        }
        #expect(Set(covered) == Set(0..<sizes.count))
        #expect(pages.first?.indices.upperBound == sizes.count)
        #expect(pages.last?.indices.lowerBound == 0)

        if position == .centerScreen, let firstPage = pages.first {
            let minX = firstPage.frames.map(\.minX).min() ?? 0
            let maxX = firstPage.frames.map(\.maxX).max() ?? 0
            #expect(abs((minX + maxX) / 2 - display.midX) <= 0.5)
        }
    }

    @Test("layoutPages matches uniform grid centering and spacing")
    func layoutPagesMatchesUniformCentering() {
        let pages = QuickAccessStackGeometry.layoutPages(
            cardSizes: [previewSize, previewSize],
            position: .centerScreen,
            visibleFrame: visibleFrame
        )
        #expect(pages.count == 1)
        let first = pages[0].frames[0]
        let second = pages[0].frames[1]
        #expect(first.midX == visibleFrame.midX)
        #expect(second.midX == visibleFrame.midX)
        #expect((first.minY + second.maxY) / 2 == visibleFrame.midY - 48)
        #expect(second.minY - first.maxY == 12)
    }
}
