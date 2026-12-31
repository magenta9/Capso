import AppKit
import XCTest
@testable import Capso

@MainActor
final class SelectedTextReaderTests: XCTestCase {
    func testSuccessfulCopyRestoresAllItemsAndRepresentations() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = NSPasteboardItem()
        first.setString("first", forType: .string)
        first.setString("<strong>first</strong>", forType: .html)
        let second = NSPasteboardItem()
        second.setString("second", forType: .string)
        XCTAssertTrue(board.writeObjects([first, second]))

        let text = await SelectedTextReader.copySelectedText(pasteboard: board) {
            board.clearContents()
            board.setString("  selection\n", forType: .string)
        }
        XCTAssertEqual(text, "selection")
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.compactMap { $0.string(forType: .string) }, ["first", "second"])
        XCTAssertEqual(items.first?.string(forType: .html), "<strong>first</strong>")
    }

    func testUnansweredCopyDoesNotReturnExistingTextOrChangeTheClipboard() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let version = board.changeCount
        let text = await SelectedTextReader.copySelectedText(pasteboard: board) {}
        XCTAssertNil(text)
        XCTAssertEqual(board.changeCount, version)
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    func testIncompleteOrOversizedBackupLeavesClipboardUntouched() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let unavailable = UnavailableDataProvider()
        let type = NSPasteboard.PasteboardType("org.capso.test.attachment")
        for oversized in [false, true] {
            let item = NSPasteboardItem()
            item.setString("keep", forType: .string)
            if oversized {
                item.setData(Data(count: 4 * 1024 * 1024), forType: type)
            } else {
                item.setDataProvider(unavailable, forTypes: [type])
            }
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            let version = board.changeCount
            let text = await SelectedTextReader.copySelectedText(pasteboard: board) {
                XCTFail("The original clipboard cannot be fully backed up")
            }
            XCTAssertNil(text)
            XCTAssertEqual(board.changeCount, version)
            XCTAssertEqual(board.string(forType: .string), "keep")
        }
    }

    func testCopyDoesNotReplaceAFilePromiseOrConcealedItem() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for marker in ["com.apple.NSFilePromiseItemMetaData", "org.nspasteboard.ConcealedType"] {
            let item = NSPasteboardItem()
            item.setString("keep", forType: .string)
            item.setData(Data(), forType: .init(marker))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            let version = board.changeCount
            let result = await SelectedTextReader.copySelectedText(pasteboard: board) {
                XCTFail("Cannot replace \(marker) with a simulated copy")
            }
            XCTAssertNil(result)
            XCTAssertEqual(board.changeCount, version)
        }
    }

    func testCancellingWithAPendingCopyKeepsTheNextSelectionSeparate() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let posted = expectation(description: "First copy requested")
        let first = Task { @MainActor in
            await SelectedTextReader.copySelectedText(pasteboard: board) {
                posted.fulfill()
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) {
                    board.clearContents()
                    board.setString("delayed", forType: .string)
                }
            }
        }
        await fulfillment(of: [posted], timeout: 2)
        first.cancel()
        let second = await SelectedTextReader.copySelectedText(pasteboard: board) {
            board.clearContents()
            board.setString("second selection", forType: .string)
        }
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(second, "second selection")
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    func testNewerCopyIsNeitherTranslatedNorOverwritten() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)

        let text = await SelectedTextReader.copySelectedText(pasteboard: board) {
            board.clearContents()
            board.setString("selection", forType: .string)
            board.clearContents()
            board.setString("new user copy", forType: .string)
        }

        XCTAssertNil(text)
        XCTAssertEqual(board.string(forType: .string), "new user copy")
    }

    func testConcealedCopyDuringFallbackIsNeverReadOrReplaced() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let text = await SelectedTextReader.copySelectedText(pasteboard: board) {
            let item = NSPasteboardItem()
            item.setString("private", forType: .string)
            item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
        }
        XCTAssertNil(text)
        XCTAssertEqual(board.string(forType: .string), "private")
    }
}

private final class UnavailableDataProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
}
