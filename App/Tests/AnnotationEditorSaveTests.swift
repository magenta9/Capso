import AnnotationKit
import AppKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class AnnotationEditorSaveTests: XCTestCase {
    private let suite = "AnnotationEditorSave.\(UUID())"
    private lazy var settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
    private lazy var board = NSPasteboard(name: .init(suite))
    private lazy var capture = CaptureCoordinator(settings: settings, capturePasteboard: board)
    private lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)

    override func setUp() async throws {
        capture.presentAnnotationEditor = { _ in }
        capture.toastPresenter = nil
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settings.setExportLocation(directory)
        settings.screenshotMonthlyFolders = false
        settings.screenshotOutputFormat = .png
        settings.screenshotFilenameTemplate = "Edited"
        settings.playShutterSound = false
    }

    override func tearDown() async throws {
        capture.annotationWindow?.close()
        board.releaseGlobally()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    func testClearWhilePreparingAnnotationDeliversFileWithoutRestoringHistory() async throws {
        let source = try screenshot()
        capture.rememberScreenshot(source)
        let pending = capture.deliverCaptureResultAsync(source, action: .annotate, imagePreparation: { $0 })
        // The editor cannot be created until we yield the main actor.
        XCTAssertNil(capture.annotationWindow)
        capture.clearScreenshotHistory()
        await pending.value
        let window = try XCTUnwrap(capture.annotationWindow)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        try view(window).onSave(.init(image: source.image, edits: nil), { true })
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(ImageFileReader.image(at: directory.appendingPathComponent("Edited.png"))?.width, source.image.width)
        XCTAssertFalse(capture.hasScreenshotHistory)
        let current = capture.rememberScreenshot(try screenshot())
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.id), [current.id])
    }

    func testOrdinarySaveKeepsTheOldRevisionAndLocksTheDraftUntilFileIsLinked() async throws {
        let original = try savedScreenshot()
        let data = try Data(contentsOf: previous)
        let window = try open(original)
        let editor = try view(window)
        let output = try edit(window, original: original)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)

        editor.onSave(output, { true })
        XCTAssertTrue(window.exportController.isInteractionLocked)
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.exportID, original.exportID)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.preferredFileURL, previous)
        XCTAssertFalse(window.windowShouldClose(window))
        window.requestClose()
        window.discardAndClose()
        window.close()
        editor.onSave(output, { true })
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)

        await fulfillment(of: [closed], timeout: 5)
        let revision = try XCTUnwrap(capture.screenshotHistory[original.id])
        XCTAssertNotEqual(revision.exportID, original.exportID)
        XCTAssertTrue(revision.result.image === output.image)
        XCTAssertEqual(revision.edits?.makeDocument().objects.count, 1)
        XCTAssertEqual(revision.preferredFileURL, directory.appendingPathComponent("Edited.png"))
        XCTAssertEqual(try Data(contentsOf: previous), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["Edited.png", "previous.png"])
        XCTAssertNil(capture.annotationWindow)
    }

    func testClosingOneOfTwoNewDraftsDoesNotDropTheOther() throws {
        let source = try screenshot()
        weak var older: AnnotationEditorWindow?
        autoreleasepool {
            capture.deliverCaptureResultAsync(source, action: .annotate)
            older = capture.annotationWindow
            older?.document.addObject(RectangleObject(rect: source.captureRect))
        }
        autoreleasepool { _ = capture.deliverCaptureResultAsync(source, action: .annotate) }
        let newer = try XCTUnwrap(capture.annotationWindow)
        XCTAssertEqual(older?.document.objects.count, 1)
        older?.discardAndClose()
        XCTAssertTrue(capture.annotationWindow === newer)
        XCTAssertFalse(capture.hasScreenshotHistory)
    }

    func testFirstDraftAndPendingSaveAsSurviveSwitchingToHistory() async throws {
        let original = capture.rememberScreenshot(try screenshot())
        let first = try screenshot()
        let second = try screenshot()
        let destination = directory.appendingPathComponent("redacted.png")
        var pending: (@MainActor () -> Void)?
        weak var draft: AnnotationEditorWindow?
        weak var other: AnnotationEditorWindow?
        defer {
            pending?()
            draft?.discardAndClose()
            other?.discardAndClose()
        }
        let flattened = try autoreleasepool {
            capture.deliverCaptureResultAsync(first, action: .annotate)
            let window = try XCTUnwrap(capture.annotationWindow)
            draft = window
            let image = try annotatedImage(window, source: first)
            window.savePanelPresentation = SavePanelPresentation(schedule: { pending = $0 }, chooseURL: { _ in destination })
            try view(window).onSaveAs(.init(image: image, edits: nil), { true })
            return image
        }
        autoreleasepool {
            capture.deliverCaptureResultAsync(second, action: .annotate)
            other = capture.annotationWindow
            other?.document.addObject(RectangleObject(rect: second.captureRect))
        }
        autoreleasepool { capture.annotateScreenshot(original.id, on: nil) }
        let active = try XCTUnwrap(capture.annotationWindow)
        XCTAssertEqual(draft?.document.objects.count, 1)
        XCTAssertEqual(other?.document.objects.count, 1)
        XCTAssertEqual(capture.screenshotHistory.entries.count, 1)

        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: try XCTUnwrap(draft))
        try XCTUnwrap(pending)()
        pending = nil
        await fulfillment(of: [closed], timeout: 5)
        let saved = try XCTUnwrap(capture.screenshotHistory.entries.first { $0.id != original.id })
        XCTAssertEqual(saved.preferredFileURL, destination)
        XCTAssertNil(saved.edits)
        XCTAssertTrue(saved.result.image === flattened)
        XCTAssertFalse(saved.result.image === first.image)
        other?.discardAndClose()
        XCTAssertTrue(capture.annotationWindow === active)
    }

    func testReentryPresentsTheSameDraftWithoutRecentering() throws {
        let original = capture.rememberScreenshot(try screenshot())
        var presented: [ObjectIdentifier] = []
        capture.presentAnnotationEditor = { presented.append(ObjectIdentifier($0)) }
        let window = try open(original)
        window.document.addObject(RectangleObject(rect: original.result.captureRect))
        window.setFrameOrigin(CGPoint(x: window.frame.minX + 12, y: window.frame.minY - 12))
        let frame = window.frame
        capture.annotateScreenshot(original.id, on: nil)
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertEqual(presented, [ObjectIdentifier(window), ObjectIdentifier(window)])
    }

    func testWriteFailureKeepsPriorExportAndUndoForRetry() async throws {
        let original = try savedScreenshot()
        let data = try Data(contentsOf: previous)
        settings.setExportLocation(previous.appendingPathComponent("not-a-directory"))
        let window = try open(original)
        let editor = try view(window)
        let output = try edit(window, original: original)
        editor.onSave(output, { true })
        await waitForWrite(window)
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertTrue(window.document.canUndo)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.preferredFileURL, previous)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.exportID, original.exportID)
        XCTAssertNil(capture.screenshotHistory[original.id]?.edits)
        XCTAssertEqual(try Data(contentsOf: previous), data)
        settings.setExportLocation(directory)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        editor.onSave(output, { true })
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.preferredFileURL, directory.appendingPathComponent("Edited.png"))
    }

    func testLateSaveCannotReplaceOrCloseAReopenedCaptureAfterClear() async throws {
        let original = capture.rememberScreenshot(try screenshot())
        let old = try open(original)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: old)
        try view(old).onSave(edit(old, original: original), { true })
        capture.clearScreenshotHistory()
        let replacement = capture.rememberScreenshot(try screenshot(), id: original.id)
        let active = try open(replacement)
        XCTAssertFalse(active === old)

        await fulfillment(of: [closed], timeout: 5)
        XCTAssertTrue(capture.annotationWindow === active)
        XCTAssertTrue(capture.screenshotHistory[original.id]?.result.image === replacement.result.image)
        XCTAssertNil(capture.screenshotHistory[original.id]?.preferredFileURL)
        XCTAssertNotNil(ImageFileReader.image(at: directory.appendingPathComponent("Edited.png")))
    }

    func testToolbarDragSourceFollowsPendingSaveLock() throws {
        let original = capture.rememberScreenshot(try screenshot())
        let window = try open(original)
        let host = try XCTUnwrap(window.contentView)
        window.setContentSize(.init(width: 1240, height: 680))
        func isDragDisabled() throws -> Bool {
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(host.firstSubview(of: AnnotationDragSourceNSView.self)).isDragDisabled
        }
        XCTAssertFalse(try isDragDisabled())
        window.beginExternalSave()
        XCTAssertTrue(try isDragDisabled())
        window.endExternalSave()
        XCTAssertFalse(try isDragDisabled())
    }

    func testEditingDuringAnOrdinaryWriteKeepsTheNewDraftAndPriorHistory() async throws {
        let original = capture.rememberScreenshot(try screenshot())
        let window = try open(original)
        let submitted = try edit(window, original: original)
        try view(window).onSave(submitted, { window.document.objects.count == 1 })
        window.document.addObject(RectangleObject(rect: original.result.captureRect))
        await waitForWrite(window)
        XCTAssertNotNil(ImageFileReader.image(at: directory.appendingPathComponent("Edited.png")))
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertEqual(window.document.objects.count, 2)
        XCTAssertTrue(window.document.canUndo)
        XCTAssertEqual(capture.screenshotHistory[original.id]?.exportID, original.exportID)
    }

    func testOpenedDocumentCancelKeepsDraftAndOverwriteClosesOnlyItsEditor() async throws {
        let original = try screenshot()
        let file = directory.appendingPathComponent("Open.png")
        let data = try XCTUnwrap(ImageUtilities.pngData(from: original.image))
        try data.write(to: file)
        settings.openedImageSaveBehavior = .ask
        let opened = await capture.openImageFiles([file]).value
        XCTAssertTrue(opened)
        let window = try XCTUnwrap(capture.annotationWindow)
        let editor = try view(window)
        let output = try annotatedImage(window, source: original)
        capture.saveChoicePrompt = { _ in .cancel }
        editor.onSave(.init(image: output, edits: nil), { true })
        XCTAssertFalse(window.exportController.isInteractionLocked)
        XCTAssertTrue(capture.annotationWindow === window)
        XCTAssertEqual(try Data(contentsOf: file), data)

        capture.saveChoicePrompt = { _ in .overwrite }
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        editor.onSave(.init(image: output, edits: nil), { true })
        XCTAssertTrue(window.exportController.isInteractionLocked)
        capture.deliverCaptureResultAsync(try screenshot(), action: .annotate)
        let other = try XCTUnwrap(capture.annotationWindow)
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertTrue(capture.annotationWindow === other)
        XCTAssertNotEqual(try Data(contentsOf: file), data)
        XCTAssertFalse(capture.hasScreenshotHistory)
    }

    private var previous: URL { directory.appendingPathComponent("previous.png") }

    private func savedScreenshot() throws -> ScreenshotHistory.Entry {
        let source = try screenshot()
        try XCTUnwrap(ImageUtilities.pngData(from: source.image)).write(to: previous)
        return capture.rememberScreenshot(source, savedFile: SavedScreenshotFile(previous))
    }

    private func open(_ entry: ScreenshotHistory.Entry) throws -> AnnotationEditorWindow {
        capture.annotateScreenshot(entry.id, on: nil)
        return try XCTUnwrap(capture.annotationWindow)
    }

    private func waitForWrite(_ window: AnnotationEditorWindow) async {
        guard window.exportController.isExternalSaveInProgress else {
            return XCTFail("Expected a pending write")
        }
        let finished = expectation(description: "release editor save lock")
        withObservationTracking {
            _ = window.exportController.isExternalSaveInProgress
        } onChange: {
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertFalse(window.exportController.isInteractionLocked)
    }

    private func view(_ window: AnnotationEditorWindow) throws -> AnnotationEditorView {
        try XCTUnwrap((window.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
    }

    private func edit(_ window: AnnotationEditorWindow, original: ScreenshotHistory.Entry) throws -> AnnotationEditorOutput {
        let image = try annotatedImage(window, source: original.result)
        return AnnotationEditorOutput(image: image, edits: ScreenshotEdits(
            sourceImage: original.result.image, document: window.document, beautify: .init(), outputSize: nil
        ))
    }

    private func annotatedImage(_ window: AnnotationEditorWindow, source: CaptureResult) throws -> CGImage {
        window.document.addObject(PixelateObject(rect: source.captureRect, mode: .solid))
        return try XCTUnwrap(AnnotationRenderer.render(
            sourceImage: source.image, objects: window.document.objects, cropRect: nil, expandsCanvas: true
        ))
    }

    private func screenshot() throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
        return CaptureResult(image: try XCTUnwrap(context.makeImage()), mode: .area,
                             captureRect: CGRect(x: 0, y: 0, width: 80, height: 40))
    }
}
