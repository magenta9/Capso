import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotHistoryTests: XCTestCase {
    func testOutOfOrderCapturesSortNewestFirstWithMostRecentInsertionBreakingTies() throws {
        let history = ScreenshotHistory()
        let first = try entry(at: 20)
        let earlier = try entry(at: 10)
        let tied = try entry(at: 20)
        history.record(first)
        history.record(earlier)
        history.record(tied)

        XCTAssertEqual(history.entries.map(\.id), [tied.id, first.id, earlier.id])
        XCTAssertEqual(history[first.id]?.exportID, first.id)
    }

    func testRecordingARevisionReplacesTheCaptureInPlace() throws {
        let history = ScreenshotHistory()
        let original = try entry(at: 10)
        let tied = try entry(at: 10)
        history.record(original)
        history.record(tied)
        history.record(original)
        XCTAssertEqual(history.entries.map(\.id), [tied.id, original.id])

        let edit = try entry(at: 10)
        let file = try savedFile()
        let url = try XCTUnwrap(file.currentURL)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let revision = ScreenshotHistory.Entry(
            id: original.id,
            result: edit.result,
            thumbnail: edit.thumbnail,
            savedFile: file,
            pasteboard: pasteboard,
            dragFileStore: QuickAccessDragFileStore(),
            exportID: UUID()
        )
        history.record(revision)

        XCTAssertEqual(history.entries.map(\.id), [tied.id, original.id])
        let stored = try XCTUnwrap(history[original.id])
        XCTAssertTrue(stored.result.image === edit.result.image)
        XCTAssertTrue(stored.thumbnail === edit.thumbnail)
        XCTAssertEqual(stored.preferredFileURL, url)
        XCTAssertEqual(stored.exportID, revision.exportID)
        XCTAssertTrue(stored.pasteboard === pasteboard)
        XCTAssertTrue(stored.dragFileStore === revision.dragFileStore)

        try Data([2]).write(to: url, options: .atomic)
        XCTAssertNil(history[original.id]?.preferredFileURL)
        history.updateSavedFile(try XCTUnwrap(SavedScreenshotFile(url)), for: original.id, exportID: revision.exportID)
        XCTAssertEqual(history[original.id]?.preferredFileURL, url)
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(history[original.id]?.preferredFileURL)
    }

    func testSaveCompletionOnlyUpdatesTheMatchingExportOfTheCapture() throws {
        let history = ScreenshotHistory()
        let original = try entry(at: 10)
        history.record(original)
        let revision = ScreenshotHistory.Entry(
            id: original.id, result: original.result, thumbnail: original.thumbnail, exportID: UUID()
        )
        history.record(revision)

        let saved = try savedFile()
        let url = try XCTUnwrap(saved.currentURL)
        history.updateSavedFile(saved, for: revision.id, exportID: revision.exportID)
        history.updateSavedFile(nil, for: original.id, exportID: original.exportID)
        history.updateSavedFile(nil, for: UUID(), exportID: revision.exportID)
        XCTAssertEqual(history[original.id]?.preferredFileURL, url)

        history.updateSavedFile(nil, for: revision.id, exportID: revision.exportID)
        XCTAssertNil(history[revision.id]?.preferredFileURL)
    }

    func testOnlyReopeningTheLastClosedCaptureConsumesTheShortcut() throws {
        let history = ScreenshotHistory()
        let first = try entry(at: 10)
        let second = try entry(at: 20)
        history.record(first)
        history.record(second)
        history.markClosed(second.id)
        history.markClosed(first.id)
        history.markClosed(UUID())
        history.markReopened(second.id)
        XCTAssertEqual(history.lastClosedID, first.id)

        history.markReopened(first.id)
        XCTAssertNil(history.lastClosedID)
        XCTAssertEqual(history.entries.map(\.id), [second.id, first.id])
    }

    func testCountLimitEvictsTheOldestCaptureAndIgnoresItsLateCallbacks() throws {
        let history = ScreenshotHistory(limit: 2)
        let oldest = try entry(at: 10)
        let newest = try entry(at: 30)
        let delayed = try entry(at: 20)
        history.record(newest)
        history.record(oldest)
        history.markClosed(oldest.id)
        history.record(delayed)

        XCTAssertNil(history.lastClosedID)
        history.markClosed(oldest.id)
        history.updateSavedFile(try savedFile(), for: oldest.id, exportID: oldest.exportID)
        XCTAssertNil(history.lastClosedID)
        XCTAssertNil(history[oldest.id])
        XCTAssertEqual(history.entries.map(\.id), [newest.id, delayed.id])
    }

    func testByteLimitCountsPaddedRowsAndThumbnailsAgainAfterARevision() throws {
        // Each entry starts with four image rows and one thumbnail row, all padded to 64 bytes.
        let history = ScreenshotHistory(byteLimit: 640)
        let older = try entry(at: 10)
        let newer = try entry(at: 20)
        history.record(older)
        history.markClosed(older.id)
        history.record(newer)
        XCTAssertEqual(history.entries.map(\.id), [newer.id, older.id])
        XCTAssertEqual(history.lastClosedID, older.id)

        let larger = try entry(at: 20, id: newer.id, height: 5)
        history.record(larger)
        XCTAssertEqual(history.entries.map(\.id), [newer.id])
        XCTAssertNil(history.lastClosedID)
    }

    func testFinishingAnOlderEditKeepsItsLayersWhenTheyFitAlongsideTheLatestCapture() throws {
        // Three 320-byte captures fit. The retained source of an edit needs 256 more bytes.
        let history = ScreenshotHistory(byteLimit: 960)
        let oldest = try entry(at: 10)
        let middle = try entry(at: 20)
        let newest = try entry(at: 30)
        history.record(oldest)
        history.record(middle)
        history.record(newest)
        history.markClosed(middle.id)

        let document = AnnotationDocument(imageSize: oldest.result.captureRect.size)
        document.addObject(RectangleObject(rect: CGRect(x: 1, y: 1, width: 5, height: 2)))
        let edits = ScreenshotEdits(
            sourceImage: oldest.result.image, document: document, beautify: BeautifySettings.saved(), outputSize: nil
        )
        let rendered = try entry(at: 10)
        history.record(.init(
            id: oldest.id, result: rendered.result, thumbnail: rendered.thumbnail, exportID: UUID(), edits: edits
        ))

        XCTAssertEqual(history.entries.map(\.id), [newest.id, oldest.id])
        XCTAssertNil(history.lastClosedID)
        XCTAssertEqual(history[oldest.id]?.edits?.makeDocument().objects.count, 1)
    }

    func testOversizedCaptureSurvivesOnlyWhileItIsNewestAndAlone() throws {
        let history = ScreenshotHistory(byteLimit: 640)
        history.record(try entry(at: 10))
        history.record(try entry(at: 20))
        let oversized = try entry(at: 40, height: 12)
        history.record(oversized)
        history.record(try entry(at: 30))
        XCTAssertEqual(history.entries.map(\.id), [oversized.id])

        let latest = try entry(at: 50)
        history.record(latest)
        XCTAssertEqual(history.entries.map(\.id), [latest.id])
    }

    func testClearForgetsCapturesAndTheReopenShortcutDespiteLateCallbacks() throws {
        let history = ScreenshotHistory()
        let closed = try entry(at: 10)
        history.record(closed)
        history.record(try entry(at: 20))
        history.markClosed(closed.id)
        history.clear()
        history.updateSavedFile(try savedFile(), for: closed.id, exportID: closed.exportID)
        history.markClosed(closed.id)

        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertNil(history[closed.id])
        XCTAssertNil(history.lastClosedID)
    }

    private func savedFile() throws -> SavedScreenshotFile {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try XCTUnwrap(SavedScreenshotFile(url))
    }

    private func entry(at time: TimeInterval, id: UUID = UUID(), height: Int = 4) throws -> ScreenshotHistory.Entry {
        let result = CaptureResult(
            image: try image(height: height),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 8, height: height),
            timestamp: Date(timeIntervalSince1970: time),
            pixelScale: 1
        )
        return ScreenshotHistory.Entry(id: id, result: result, thumbnail: try image(height: 1))
    }

    private func image(height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: height, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
