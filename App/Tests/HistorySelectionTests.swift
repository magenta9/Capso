import XCTest
import HistoryKit
@testable import Capso

final class HistorySelectionTests: XCTestCase {
    func testNewCaptureDoesNotStealFocusAndDeletionChoosesNeighbor() throws {
        let ids = (0..<60).map { _ in UUID() }
        var selection = HistorySelection()
        selection.reload(captures: ids, collections: [])
        XCTAssertEqual(selection.currentID, ids.first)
        selection.move(by: 42)
        XCTAssertEqual(selection.currentID, ids[42])
        let newer = [UUID()] + ids
        selection.reload(captures: newer, collections: [])
        XCTAssertEqual(selection.currentID, ids[42])
        selection.reload(captures: newer.filter { $0 != ids[42] }, collections: [])
        XCTAssertEqual(selection.currentID, ids[43])
        selection.move(by: 999)
        XCTAssertEqual(selection.currentID, ids.last)
        selection.reload(captures: Array(ids.dropLast()), collections: [])
        XCTAssertEqual(selection.currentID, ids[58])
        selection.reload(captures: [], collections: [])
        XCTAssertNil(selection.currentID)
        XCTAssertTrue(selection.selected.isEmpty)
    }
}

extension HistorySelectionTests {
    func testTogglingOffAnItemKeepsThePrimaryActionAndSelectionTogether() {
        let ids = (0..<4).map { _ in UUID() }
        var selection = HistorySelection()
        selection.reload(captures: ids, collections: [])
        selection.select(at: 2, toggling: true)
        selection.select(at: 2, toggling: true)
        XCTAssertEqual(selection.selected, [ids[0]])
        XCTAssertEqual(selection.currentID, ids[0])
        selection.move(by: 1, extending: true)
        XCTAssertEqual(selection.selected, Set(ids[0...1]))
        selection.select(at: 0, toggling: true)
        selection.select(at: 1, toggling: true)
        XCTAssertEqual(selection.currentID, ids[1])
        XCTAssertEqual(selection.selected, [ids[1]])
    }

    func testRangesTogglesAndCollectionsKeepBulkActionsOnVisibleCaptures() {
        let ids = (0..<7).map { _ in UUID() }
        let collection = UUID()
        var selection = HistorySelection()
        selection.reload(captures: ids, collections: [collection])
        selection.move(by: 3)
        selection.move(by: -2, extending: true)
        XCTAssertEqual(selection.selected, Set(ids[1...3]))
        selection.select(at: 2, toggling: true)
        XCTAssertEqual(selection.selected, [ids[1], ids[3]])
        selection.reload(captures: [ids[2], ids[3]], collections: [collection])
        XCTAssertEqual(selection.selected, [ids[3]])
        XCTAssertEqual(selection.currentID, ids[3])
        selection.reload(captures: [ids[2]], collections: [collection])
        XCTAssertEqual(selection.currentID, ids[2])
        XCTAssertEqual(selection.selected, [ids[2]])
        selection.focus(collection)
        XCTAssertEqual(selection.currentID, collection)
        XCTAssertTrue(selection.selected.isEmpty)
        selection.move(by: -1, extending: true)
        XCTAssertEqual(selection.selected, [ids[2]])
    }

    func testLargeLibraryOnlyBuildsNeighbors() {
        let layout = HistoryStripLayout(width: 964)
        XCTAssertEqual(layout.cardWidth, 256)
        XCTAssertEqual(layout.visibleIndices(center: 0, count: 0), 0..<0)
        XCTAssertEqual(layout.visibleIndices(center: 0, count: 1), 0..<1)
        let range = layout.visibleIndices(center: 14203, count: 20000)
        XCTAssertTrue(range.contains(14202) && range.contains(14204))
        XCTAssertLessThanOrEqual(range.count, 9)
        for width: CGFloat in [0, 80, 320, 500, 964] {
            let compact = HistoryStripLayout(width: width)
            XCTAssertGreaterThanOrEqual(compact.cardWidth, 0)
            XCTAssertLessThanOrEqual(compact.cardWidth, width)
            XCTAssertEqual(compact.visibleIndices(center: 15, count: 16).last, 15)
        }
    }
}
