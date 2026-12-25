import CoreGraphics

public struct QuickAccessPageLayout: Equatable, Sendable {
    /// Chronological (oldest-to-newest) card index range placed on this page.
    /// Pages themselves are ordered newest-first (`pages[0]` holds the newest cards).
    public let indices: Range<Int>
    /// Exact panel frame for each card in `indices` (`frames[i]` maps to `indices.lowerBound + i`).
    public let frames: [CGRect]

    public init(indices: Range<Int>, frames: [CGRect]) {
        self.indices = indices
        self.frames = frames
    }
}

public enum QuickAccessStackGeometry {
    private static let edgeInset: CGFloat = 16
    private static let stackSpacing: CGFloat = 12

    public static func pageCapacity(visibleFrame: CGRect, windowSize: CGSize) -> Int {
        let grid = gridSize(visibleFrame: visibleFrame, windowSize: windowSize)
        return grid.rows * grid.columns
    }

    /// Single-owner variable-height multi-column page packer.
    /// Returns newest-first pages with exact frames for each card, preserving
    /// oldest-to-newest bottom-up ordering within each page, `.centerScreen`
    /// vertical centering, and mixed card widths/heights without stretching slots.
    public static func layoutPages(
        cardSizes: [CGSize],
        position: QuickAccessPosition,
        visibleFrame: CGRect
    ) -> [QuickAccessPageLayout] {
        guard !cardSizes.isEmpty else { return [] }
        let availableHeight = max(0, visibleFrame.height - 2 * edgeInset)
        let availableWidth = max(0, visibleFrame.width - 2 * edgeInset)

        var pages: [QuickAccessPageLayout] = []
        var end = cardSizes.count

        while end > 0 {
            var bestStart = end - 1
            var bestColumns = packColumns(for: cardSizes[bestStart..<end], availableHeight: availableHeight)
            var candidate = bestStart - 1
            while candidate >= 0 {
                let columns = packColumns(for: cardSizes[candidate..<end], availableHeight: availableHeight)
                if fitsOnPage(columns, availableWidth: availableWidth) {
                    bestStart = candidate
                    bestColumns = columns
                    candidate -= 1
                } else {
                    break
                }
            }
            let range = bestStart..<end
            let frames = buildFrames(
                columns: bestColumns,
                count: range.count,
                position: position,
                visibleFrame: visibleFrame
            )
            pages.append(QuickAccessPageLayout(indices: range, frames: frames))
            end = bestStart
        }

        return pages
    }

    private static func packColumns(
        for slice: ArraySlice<CGSize>,
        availableHeight: CGFloat
    ) -> [[(offset: Int, size: CGSize)]] {
        var columns: [[(offset: Int, size: CGSize)]] = []
        var currentColumn: [(offset: Int, size: CGSize)] = []
        var currentHeight: CGFloat = 0

        for (offset, size) in slice.enumerated() {
            let nextHeight = currentColumn.isEmpty ? size.height : currentHeight + stackSpacing + size.height
            if !currentColumn.isEmpty && nextHeight > availableHeight {
                columns.append(currentColumn)
                currentColumn = [(offset, size)]
                currentHeight = size.height
            } else {
                currentColumn.append((offset, size))
                currentHeight = nextHeight
            }
        }
        if !currentColumn.isEmpty {
            columns.append(currentColumn)
        }
        return columns
    }

    private static func fitsOnPage(
        _ columns: [[(offset: Int, size: CGSize)]],
        availableWidth: CGFloat
    ) -> Bool {
        if columns.count == 1 && columns[0].count == 1 {
            return true
        }
        let colWidths = columns.map { $0.map(\.size.width).max() ?? 0 }
        let totalWidth = colWidths.reduce(0, +) + CGFloat(max(0, columns.count - 1)) * stackSpacing
        return totalWidth <= availableWidth
    }

    private static func buildFrames(
        columns: [[(offset: Int, size: CGSize)]],
        count: Int,
        position: QuickAccessPosition,
        visibleFrame: CGRect
    ) -> [CGRect] {
        let colWidths = columns.map { $0.map(\.size.width).max() ?? 0 }
        let colHeights = columns.map { col -> CGFloat in
            col.reduce(CGFloat(0)) { $0 + $1.size.height } + CGFloat(max(0, col.count - 1)) * stackSpacing
        }
        let totalWidth = colWidths.reduce(0, +) + CGFloat(max(0, columns.count - 1)) * stackSpacing
        let maxColumnHeight = colHeights.max() ?? 0

        let baseY: CGFloat = switch position {
        case .bottomLeft, .bottomRight:
            visibleFrame.minY + edgeInset
        case .centerScreen:
            {
                let centeredStackMinY = visibleFrame.midY - maxColumnHeight / 2 - 48
                let lowerY = visibleFrame.minY + edgeInset
                let upperY = max(lowerY, visibleFrame.maxY - edgeInset - maxColumnHeight)
                return min(max(centeredStackMinY, lowerY), upperY)
            }()
        }

        var frames = Array(repeating: CGRect.zero, count: count)
        var cursorX: CGFloat = switch position {
        case .bottomLeft:
            visibleFrame.minX + edgeInset
        case .bottomRight:
            visibleFrame.maxX - edgeInset
        case .centerScreen:
            visibleFrame.midX - totalWidth / 2
        }

        for (colIndex, col) in columns.enumerated() {
            let colWidth = colWidths[colIndex]
            let colMinX: CGFloat
            switch position {
            case .bottomLeft, .centerScreen:
                colMinX = cursorX
                cursorX += colWidth + stackSpacing
            case .bottomRight:
                colMinX = cursorX - colWidth
                cursorX = colMinX - stackSpacing
            }

            var y = baseY
            for (offset, size) in col {
                let cardX: CGFloat = switch position {
                case .bottomLeft:
                    colMinX
                case .bottomRight:
                    colMinX + colWidth - size.width
                case .centerScreen:
                    colMinX + (colWidth - size.width) / 2
                }
                frames[offset] = CGRect(x: cardX, y: y, width: size.width, height: size.height)
                y += size.height + stackSpacing
            }
        }

        return frames
    }

    private static func gridSize(visibleFrame: CGRect, windowSize: CGSize) -> (rows: Int, columns: Int) {
        func count(_ space: CGFloat, _ extent: CGFloat) -> Int {
            max(1, Int((space - 2 * edgeInset + stackSpacing) / (extent + stackSpacing)))
        }
        return (count(visibleFrame.height, windowSize.height), count(visibleFrame.width, windowSize.width))
    }

    public static func frame(
        position: QuickAccessPosition,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        windowSize: CGSize,
        stackIndex: Int,
        stackCount: Int
    ) -> CGRect {
        precondition(stackCount > 0, "A Quick Access stack must contain at least one preview")
        precondition(stackIndex >= 0 && stackIndex < stackCount, "Stack index must be within the stack")

        let availableHeight = visibleFrame.height - 2 * edgeInset
        let columnStep = windowSize.width + stackSpacing
        let grid = gridSize(visibleFrame: visibleFrame, windowSize: windowSize)
        let rows = max(grid.rows, (stackCount + grid.columns - 1) / grid.columns)
        let columns = (stackCount + rows - 1) / rows
        let column = stackIndex / rows
        let row = stackIndex % rows
        let gaps = CGFloat(min(rows, stackCount) - 1)
        let fittedStep = max(0, availableHeight - windowSize.height) / max(1, gaps)
        let stackStep = min(windowSize.height + stackSpacing, fittedStep)
        let stackHeight = windowSize.height + gaps * stackStep
        let offset = CGFloat(column) * columnStep
        let centeredStackMinY = visibleFrame.midY - stackHeight / 2 - 48
        let boundedCenteredStackMinY = min(
            max(centeredStackMinY, visibleFrame.minY + edgeInset),
            visibleFrame.maxY - edgeInset - stackHeight
        )

        let origin: CGPoint = switch position {
        case .bottomLeft:
            CGPoint(
                x: visibleFrame.minX + edgeInset + offset,
                y: visibleFrame.minY + edgeInset + CGFloat(row) * stackStep
            )
        case .centerScreen:
            CGPoint(
                x: visibleFrame.midX - (windowSize.width + CGFloat(columns - 1) * columnStep) / 2 + offset,
                y: boundedCenteredStackMinY + CGFloat(row) * stackStep
            )
        case .bottomRight:
            CGPoint(
                x: visibleFrame.maxX - windowSize.width - edgeInset - offset,
                y: visibleFrame.minY + edgeInset + CGFloat(row) * stackStep
            )
        }

        return CGRect(origin: origin, size: windowSize)
    }

    /// Where a collapsed stack is tucked away: a strip along the bottom of the
    /// visible frame, in the stack's usual column.
    public static func collapsedFrame(
        position: QuickAccessPosition,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        windowSize: CGSize,
        peekHeight: CGFloat
    ) -> CGRect {
        let column = frame(
            position: position,
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            windowSize: windowSize,
            stackIndex: 0,
            stackCount: 1
        )
        return CGRect(x: column.minX, y: visibleFrame.minY, width: windowSize.width, height: peekHeight)
    }
}
