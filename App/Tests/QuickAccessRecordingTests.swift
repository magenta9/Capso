import AppKit
import CaptureKit
import ExportKit
import RecordingKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

private actor RecordingRenderProbe {
    private(set) var calls = 0
    private var failure: ExportError?
    var blocked = true

    func release() { blocked = false }
    func failNext(_ error: ExportError) { failure = error }

    func write(_ url: URL, progress: @Sendable (Double) -> Void) async throws -> URL {
        calls += 1
        if let failure {
            self.failure = nil
            throw failure
        }
        progress(0.45)
        while blocked { try await Task.sleep(for: .milliseconds(10)) }
        try Data("encoded".utf8).write(to: url)
        progress(1)
        return url
    }
}

@MainActor
final class QuickAccessRecordingTests: XCTestCase {
    private func settings() throws -> AppSettings {
        let suite = "QuickAccessRecordingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        settings.screenshotAutoCopy = false
        settings.quickAccessFollowsPointer = false
        return settings
    }

    private func card(_ probe: RecordingRenderProbe, format: RecordingKit.RecordingFormat = .gif) throws -> RecordingCard {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        try Data("source".utf8).write(to: source)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        return RecordingCard(source: source, format: format, duration: "0:05",
                             size: CGSize(width: 960, height: 540), thumbnail: nil) { url, progress in
            try await probe.write(url, progress: progress)
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    func testMixedStackUsesRecordingActionsAndPreservesExportAcrossPagingAndNestedCaptures() async throws {
        let settings = try settings()
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings)
        recording.captureCoordinator = capture
        let probe = RecordingRenderProbe()
        let gif = try card(probe)
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try XCTUnwrap(CGContext(data: nil, width: 24, height: 20, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let result = CaptureResult(image: image, mode: .area, captureRect: .zero, displayID: screen.displayID)
        let capacity = QuickAccessStackGeometry.pageCapacity(visibleHeight: screen.visibleFrame.height, cardHeight: 200)
        var edited = false
        let first = try XCTUnwrap(recording.presentRecordingCard(gif, entryID: UUID(), screen: screen) { _ in edited = true })
        defer { capture.closeAllQuickAccess() }
        let root = try XCTUnwrap(first.contentView as? NSHostingView<QuickAccessView>).rootView
        XCTAssertNil(root.captureImage)
        XCTAssertTrue(root.recording === gif)
        XCTAssertNil(root.shareCoordinator)
        let titles = try XCTUnwrap(first.contentView?.menu?.items.map(\.title))
        XCTAssertTrue(titles.contains(String(localized: "Play")))
        XCTAssertTrue(titles.contains(String(localized: "Open in Editor")))
        XCTAssertFalse(titles.contains(String(localized: "Extract Text")))
        try await waitFor { gif.progress == 0.45 }
        var last: QuickAccessWindow?
        for _ in 0..<max(capacity, 6) {
            last = capture.showQuickAccess(for: result, entryID: UUID(), autoUpload: false)
        }
        let newest = try XCTUnwrap(last)
        XCTAssertTrue(capture.resultCardWindows.contains(first))
        if capacity <= 5 {
            XCTAssertTrue(first.isOffPage)
            let pageCount = (6 + capacity - 1) / capacity
            XCTAssertEqual(newest.page.count, pageCount)
            newest.page.navigate?(pageCount - 1)
            XCTAssertTrue(first.isVisible)
            XCTAssertTrue(newest.isOffPage)
        }
        first.onCollapseRequested?(true)
        XCTAssertTrue(first.isCollapsed)
        first.onCollapseRequested?(false)
        XCTAssertFalse(first.isCollapsed)
        await capture.withQuickAccessHidden {
            XCTAssertFalse(first.isVisible)
            await probe.release()
            capture.withQuickAccessHidden { XCTAssertFalse(first.isVisible) }
            XCTAssertFalse(first.isVisible)
        }
        XCTAssertTrue(first.isVisible)
        try await waitFor { gif.renderedURL != nil }
        let rect = CGRect(x: 20, y: 30, width: 300, height: 240)
        let assertHidden: @MainActor @Sendable () -> Void = { XCTAssertFalse(first.isVisible) }
        capture.captureLiveArea = { area, display, showsCursor in
            XCTAssertEqual(rect, area)
            XCTAssertFalse(showsCursor)
            await assertHidden()
            throw CaptureError.captureFailed("text area capture")
        }
        do {
            _ = try await capture.captureTextArea(rect, displayID: screen.displayID)
            XCTFail("Expected the simulated capture failure")
        } catch CaptureError.captureFailed(let reason) {
            XCTAssertEqual(reason, "text area capture")
        }
        XCTAssertTrue(first.isVisible)
        XCTAssertEqual(gif.renderedURL?.pathExtension, "gif")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(gif.renderedURL)), Data("encoded".utf8))
        first.onAnnotate?()
        XCTAssertTrue(edited)
        XCTAssertFalse(capture.resultCardWindows.contains(first))
        if !newest.isVisible {
            let pager = try XCTUnwrap(capture.resultCardWindows.compactMap { $0 as? QuickAccessWindow }
                .first { $0.isVisible && $0.page.count > 1 })
            pager.page.navigate?(0)
        }
        XCTAssertTrue(newest.isVisible)
    }

    func testFailedGIFPreparationShowsTheCauseAndRetriesFromTheOriginalMovie() async throws {
        let settings = try settings()
        let capture = CaptureCoordinator(settings: settings)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.captureCoordinator = capture
        defer { capture.closeAllQuickAccess() }
        let probe = RecordingRenderProbe()
        await probe.failNext(.gifCreationFailed)
        await probe.release()
        let gif = try card(probe)
        let window = try XCTUnwrap(coordinator.presentRecordingCard(gif, entryID: UUID(), screen: nil) { _ in })
        try await waitFor { window.delivery.failure != nil }
        XCTAssertEqual(window.delivery.failure, String(localized: "Couldn’t create the GIF."))
        XCTAssertNil(gif.renderedURL)
        XCTAssertEqual(try Data(contentsOf: gif.source), Data("source".utf8))
        window.delivery.retry()
        window.delivery.retry()
        try await waitFor { gif.renderedURL != nil }
        XCTAssertNil(window.delivery.failure)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(gif.renderedURL)), Data("encoded".utf8))
        let calls = await probe.calls
        XCTAssertEqual(calls, 2)
    }

    func testDuplicateSavesCannotLaunchAnotherExportAndFailedSaveCanRetry() async throws {
        let settings = try settings()
        let capture = CaptureCoordinator(settings: settings)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.captureCoordinator = capture
        let probe = RecordingRenderProbe()
        let mp4 = try card(probe, format: .video)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            capture.closeAllQuickAccess()
            try? FileManager.default.removeItem(at: folder)
        }
        settings.setExportLocation(mp4.source)
        let window = try XCTUnwrap(coordinator.presentRecordingCard(mp4, entryID: UUID(), screen: nil) { _ in })
        window.onSave?()
        window.onSave?()
        window.onCopy?()
        window.onClose?()
        capture.closeAllQuickAccess()
        XCTAssertTrue(capture.hasQuickAccess)
        XCTAssertEqual(window.delivery.action, .save)
        await probe.release()
        try await waitFor { window.delivery.failure != nil }
        let failure = try XCTUnwrap(window.delivery.failure)
        XCTAssertTrue(window.delivery.begin(.saveAs))
        XCTAssertNil(window.delivery.failure)
        window.delivery.cancelSaveAs()
        XCTAssertEqual(window.delivery.failure, failure)
        XCTAssertTrue(window.delivery.holdsCard)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp4.source.path))
        XCTAssertTrue(capture.hasQuickAccess)
        settings.setExportLocation(folder)
        let existing = folder.appendingPathComponent(mp4.fileName)
        try Data([42]).write(to: existing)
        window.delivery.retry()
        try await waitFor { !capture.hasQuickAccess }
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: existing), Data([42]))
        let saved = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 2)
        let second = try XCTUnwrap(saved.first { $0.lastPathComponent != existing.lastPathComponent })
        XCTAssertEqual(second.pathExtension, "mp4")
        XCTAssertEqual(try Data(contentsOf: second), Data("encoded".utf8))
    }

    func testSaveAsReplacesOnlyTheSelectedFileAndReportsThePublishedCopy() async throws {
        let probe = RecordingRenderProbe()
        await probe.release()
        let recording = try card(probe)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("take.gif")
        try Data([1]).write(to: target)
        let saved = try await recording.saveFile(to: target, replacing: true)
        XCTAssertEqual(saved.currentURL, target)
        XCTAssertEqual(try Data(contentsOf: target), Data("encoded".utf8))
        try Data([42]).write(to: target, options: .atomic)
        XCTAssertNil(saved.currentURL)
        let duplicate = try await recording.saveFile(to: target)
        XCTAssertNotEqual(duplicate.currentURL, target)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
        let other = directory.appendingPathComponent("other.gif", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try Data([2]).write(to: other.appendingPathComponent("keep"))
        do {
            _ = try await recording.saveFile(to: other, replacing: true)
            XCTFail("Save As must not replace a folder")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("keep")), Data([2]))
    }

    func testSaveDoesNotUseOrDeleteReplacedRenderOrSource() async throws {
        let probe = RecordingRenderProbe()
        await probe.release()
        var item: RecordingCard? = try card(probe)
        let cached = try await XCTUnwrap(item).file()
        let folder = cached.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let replacement = Data("unrelated".utf8)
        try replacement.write(to: cached, options: .atomic)
        let regenerated = try await XCTUnwrap(item).file()
        XCTAssertEqual(try Data(contentsOf: regenerated), Data("encoded".utf8))
        try FileManager.default.removeItem(at: regenerated)
        try replacement.write(to: XCTUnwrap(item).source, options: .atomic)
        do {
            _ = try await XCTUnwrap(item).file()
            XCTFail("A different movie at the same path must not be exported")
        } catch {}
        item = nil
        XCTAssertEqual(try Data(contentsOf: cached), replacement)
    }

    func testCopyAndDragUseTheSameRenderedGIFInsteadOfTheMovieOrPoster() async throws {
        let probe = RecordingRenderProbe()
        let gif = try card(probe)
        await probe.release()
        let board = NSPasteboard(name: NSPasteboard.Name("capso-test-\(UUID())"))
        defer { board.releaseGlobally() }
        try await gif.copy(to: board)
        let url = try XCTUnwrap(gif.renderedURL)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertNotEqual(url, gif.source)
        XCTAssertEqual(url.pathExtension, "gif")
        XCTAssertEqual(NSURL(from: board) as URL?, url)
        let again = try await gif.file()
        XCTAssertEqual(again, url)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }
}
