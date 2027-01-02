import AnnotationKit
import AppKit
import CaptureKit
import ImageIO
import SharedKit
import SubtitleKit
import XCTest
@testable import Capso

@MainActor
final class SubtitleCaptureIntegrationTests: XCTestCase {
    private let suite = "SubtitleCaptureIntegrationTests.\(UUID())"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var settings = AppSettings(defaults: defaults)
    private lazy var owner = CaptureCoordinator(settings: settings)
    private let pasteboard = NSPasteboard.withUniqueName()

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settings.setExportLocation(directory)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotAutoCopy = false
        owner.subtitleCapture.pasteboard = pasteboard
        owner.subtitleCapture.clipboardDirectory = directory.appendingPathComponent("Clipboard")
    }

    override func tearDown() async throws {
        owner.subtitleCapture.controller?.cancel()
        owner.annotationWindow?.close()
        owner.dismissAllInOneForTesting()
        owner.closeAllQuickAccess()
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func openMovie() async throws -> SubtitleCaptureController {
        let file = directory.appendingPathComponent("movie.mov")
        try FileManager.default.moveItem(at: SubtitleVideoFixture.make(), to: file)
        owner.openPanelURLsProvider = { [file] }
        owner.openSubtitleVideo()
        let opening = try XCTUnwrap(owner.subtitleCapture.opening)
        await opening.value
        return try XCTUnwrap(owner.subtitleCapture.controller)
    }

    private func image(_ size: CGSize, gray: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        return try XCTUnwrap(context.makeImage())
    }

    func testFrozenToolbarToScreenPreviewKeepsFirstFrameAndOnlyAppendsTheBand() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 120, y: 160, width: 320, height: 180)
        let frozen = try image(screen.frame.size, gray: 0)
        let white = try image(rect.size, gray: 1)
        owner.subtitleCapture.makeScreenSource = { id, selection in
            XCTAssertEqual(id, screen.displayID)
            XCTAssertEqual(selection.captureRect.minY, screen.frame.height - rect.maxY)
            return SubtitleSource(duration: nil, frameInterval: 0) { _ in white }
        }
        owner.showAllInOneToolbarForTesting(selectionRect: rect, screen: screen, frozenImage: frozen)
        let toolbar = try XCTUnwrap(owner.allInOneToolbarWindow)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 10, y: 12, width: 30, height: 46)))
        toolbar.perform(.subtitles)
        XCTAssertFalse(owner.subtitleCapture.isActive)
        document.undo()
        toolbar.perform(.subtitles)
        await owner.subtitleCapture.opening?.value

        let overlay = try XCTUnwrap(owner.subtitleCapture.overlay)
        let editor = try XCTUnwrap(owner.subtitleCapture.controller)
        let session = editor.session
        let first = session.stack.firstFrame
        XCTAssertEqual(first.width, 320)
        XCTAssertEqual(first.height, 180)
        XCTAssertTrue(overlay.bandIsInteractive)
        XCTAssertTrue(owner.blocksAgentCapture)
        XCTAssertNil(toolbar.onSubtitles)
        XCTAssertTrue(screen.visibleFrame.contains(overlay.controlsFrame))

        overlay.model.start()
        XCTAssertFalse(overlay.bandIsInteractive)
        XCTAssertTrue(overlay.model.usesAppendShortcut)
        editor.capture()
        await editor.operation?.value
        let originalBand = session.band
        overlay.model.adjustBand()
        XCTAssertTrue(overlay.bandIsInteractive)
        XCTAssertFalse(overlay.model.usesAppendShortcut)
        session.band = originalBand.dragged(from: 90, to: 40, previewHeight: 100)
        overlay.model.cancel()
        XCTAssertEqual(session.band, originalBand)
        XCTAssertFalse(overlay.bandIsInteractive)

        overlay.model.cancel()
        XCTAssertTrue(editor.isConfirmingDiscard)
        XCTAssertFalse(overlay.model.usesAppendShortcut)
        overlay.model.finish(.done)
        XCTAssertNil(owner.lastCaptureResult)
        overlay.model.cancel()
        XCTAssertFalse(editor.isConfirmingDiscard)
        settings.screenshotShowPreview = true
        overlay.model.finish(.done)
        await editor.operation?.value

        let result = try XCTUnwrap(owner.lastCaptureResult)
        XCTAssertFalse(owner.subtitleCapture.isActive)
        XCTAssertFalse(owner.blocksAgentCapture)
        XCTAssertTrue(owner.hasQuickAccess)
        XCTAssertEqual(result.displayID, screen.displayID)
        XCTAssertEqual(result.captureRect.minY, screen.frame.height - rect.maxY)
        XCTAssertEqual(result.image.height, first.height + originalBand.rows.count)
        let pixels = NSBitmapImageRep(cgImage: result.image)
        XCTAssertLessThan(try XCTUnwrap(pixels.colorAt(x: 50, y: 179)).redComponent, 0.1)
        XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: 50, y: 180)).redComponent, 0.9)
    }

    func testLivePermissionFailureReleasesStartupAndPreservesAnyFrozenFrame() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 120, y: 160, width: 320, height: 180)
        owner.subtitleCapture.makeScreenSource = { _, _ in
            SubtitleSource(duration: nil, frameInterval: 0) { _ in throw CaptureError.capturePermissionDenied }
        }
        owner.subtitleCapture.openScreen(rect: rect, screen: screen, frozenImage: nil)
        await owner.subtitleCapture.opening?.value
        XCTAssertFalse(owner.blocksAgentCapture)
        XCTAssertFalse(owner.subtitleCapture.isActive)

        let frozen = try image(screen.frame.size, gray: 0)
        owner.subtitleCapture.openScreen(rect: rect, screen: screen, frozenImage: frozen)
        await owner.subtitleCapture.opening?.value
        let overlay = try XCTUnwrap(owner.subtitleCapture.overlay)
        let editor = try XCTUnwrap(owner.subtitleCapture.controller)
        overlay.model.start()
        editor.capture()
        await editor.operation?.value
        XCTAssertEqual(editor.message, CaptureError.capturePermissionDenied.localizedDescription)
        XCTAssertTrue(editor.session.stack.strips.isEmpty)
        XCTAssertTrue(editor.canCapture)
        overlay.model.finish(.done)
        await editor.operation?.value
        XCTAssertEqual(owner.lastCaptureResult?.image.height, 180)
        XCTAssertFalse(owner.blocksAgentCapture)
    }

    func testCancelMoviePickerAndBrokenMovieLeaveNoBusySession() async throws {
        owner.openPanelURLsProvider = { [] }
        owner.openSubtitleVideo()
        XCTAssertFalse(owner.subtitleCapture.isActive)
        let bad = directory.appendingPathComponent("damaged.mov")
        try Data("invalid".utf8).write(to: bad)
        for url in [directory, bad, directory.appendingPathComponent("missing.mov")] {
            owner.openPanelURLsProvider = { [url] }
            owner.openSubtitleVideo()
            await owner.subtitleCapture.opening?.value
            XCTAssertFalse(owner.subtitleCapture.isActive)
            XCTAssertNil(owner.subtitleCapture.window)
        }
        let editor = try await openMovie()
        XCTAssertNotNil(editor.player)
    }

    func testMovieHasOneEditorAndBlocksASecondSubtitleRequest() async throws {
        let editor = try await openMovie()
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = try XCTUnwrap(owner.subtitleCapture.window?.panel)
        owner.openPanelURLsProvider = { XCTFail("Existing movie must be brought forward"); return [] }
        owner.openSubtitleVideo()
        XCTAssertTrue(owner.subtitleCapture.window?.panel === panel)
        let rect = CGRect(x: 100, y: 90, width: 320, height: 180)
        owner.showAllInOneToolbarForTesting(selectionRect: rect, screen: screen, frozenImage: nil)
        let busy = try XCTUnwrap(owner.allInOneToolbarWindow)
        XCTAssertNil(busy.onSubtitles)
        owner.dismissAllInOneForTesting()
        editor.cancel()
        owner.showAllInOneToolbarForTesting(selectionRect: rect, screen: screen, frozenImage: nil)
        let available = try XCTUnwrap(owner.allInOneToolbarWindow)
        XCTAssertNotNil(available.onSubtitles)
    }

    func testAutoSaveFailureKeepsEditorAndExplicitPNGRetryDoesNotSaveTwice() async throws {
        let editor = try await openMovie()
        settings.screenshotAutoSave = true
        settings.setExportLocation(directory.appendingPathComponent("movie.mov"))
        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(owner.subtitleCapture.controller === editor)
        XCTAssertNotNil(editor.message)
        XCTAssertEqual(editor.session.stack.strips.count, 1)
        editor.capture()
        await editor.operation?.value
        let destination = directory.appendingPathComponent("Chosen.png")
        settings.setExportLocation(directory)
        settings.screenshotAutoCopy = true
        settings.screenshotShowPreview = true
        let previous = pasteboard.changeCount
        editor.finish(.png(destination))
        await editor.operation?.value
        XCTAssertNil(owner.subtitleCapture.controller)
        XCTAssertNil(owner.subtitleCapture.window)
        XCTAssertFalse(owner.hasQuickAccess)
        XCTAssertEqual(pasteboard.changeCount, previous)
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(file) as String?, "public.png")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil))
        XCTAssertEqual(image.width, 160)
        XCTAssertEqual(image.height, 168)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), ["movie.mov", "Chosen.png"])
    }

    func testDoneSnapshotsPreferencesAndCopiesTheSingleSavedPath() async throws {
        let editor = try await openMovie()
        settings.screenshotAutoSave = true
        settings.screenshotAutoCopy = true
        settings.screenshotClipboardContent = .filePath
        settings.screenshotMonthlyFolders = false
        editor.finish(.done)
        settings.screenshotAutoCopy = false
        settings.screenshotClipboardContent = .image
        settings.setExportLocation(directory.appendingPathComponent("unused"))
        await editor.operation?.value
        XCTAssertNil(editor.message)
        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        let file = URL(fileURLWithPath: path)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertNotNil(ImageFileReader.image(at: file))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        XCTAssertFalse(owner.hasQuickAccess)
    }

    func testCopyProtectsNewerClipboardAndCanRetryWithoutSaving() async throws {
        let editor = try await openMovie()
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        editor.finish(.copy)
        pasteboard.clearContents()
        pasteboard.setString("newer", forType: .string)
        await editor.operation?.value
        XCTAssertEqual(pasteboard.string(forType: .string), "newer")
        XCTAssertTrue(owner.subtitleCapture.controller === editor)
        XCTAssertNotNil(editor.message)
        editor.finish(.copy)
        await editor.operation?.value
        XCTAssertNil(owner.subtitleCapture.controller)
        let png = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(NSBitmapImageRep(data: png)?.pixelsHigh, 120)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["movie.mov"])
    }

    func testDoneOpensEditorBeforeAutomaticSaveCopyAndPreview() async throws {
        let editor = try await openMovie()
        settings.openEditorAfterCapture = true
        settings.screenshotAutoSave = true
        settings.screenshotAutoCopy = true
        settings.screenshotShowPreview = true
        let previous = pasteboard.changeCount
        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertNotNil(owner.annotationWindow)
        XCTAssertNil(owner.subtitleCapture.window)
        XCTAssertEqual(owner.lastCaptureResult?.image.height, 144)
        XCTAssertFalse(owner.hasQuickAccess)
        XCTAssertEqual(pasteboard.changeCount, previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["movie.mov"])
    }

    func testSupersededPathCopyCleansUpAndKeepsEditorEvenWithAutoClosingPreview() async throws {
        let editor = try await openMovie()
        settings.screenshotAutoCopy = true
        settings.screenshotClipboardContent = .filePath
        settings.screenshotShowPreview = true
        settings.quickAccessAutoClose = true
        editor.finish(.done)
        pasteboard.clearContents()
        pasteboard.setString("other", forType: .string)
        await editor.operation?.value
        let folder = owner.subtitleCapture.clipboardDirectory
        XCTAssertEqual(pasteboard.string(forType: .string), "other")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertTrue(owner.subtitleCapture.controller === editor)
        XCTAssertFalse(owner.hasQuickAccess)
        XCTAssertNotNil(editor.message)

        editor.finish(.copy)
        await editor.operation?.value
        let imagePath = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertNotNil(ImageFileReader.image(at: URL(fileURLWithPath: imagePath)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
        XCTAssertNil(owner.subtitleCapture.controller)
    }

    func testNoOutputPreferencesStillPresentTheComposition() async throws {
        let editor = try await openMovie()
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(owner.hasQuickAccess)
    }
}
