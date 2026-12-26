import AnnotationKit
import AppKit
import CaptureKit
import ImageIO
import Observation
import SharedKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Capso

@MainActor
final class ScreenshotFileDeliveryTests: XCTestCase {
    private let suite = "ScreenshotFileDelivery.\(UUID())"
    private lazy var settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
    private lazy var board = NSPasteboard(name: .init(suite))
    private lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    private lazy var store = QuickAccessDragFileStore(directory: directory.appendingPathComponent("Drag"))
    private lazy var capture = CaptureCoordinator(
        settings: settings, capturePasteboard: board, shouldReduceMotion: { true }
    )

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        settings.setExportLocation(directory)
        settings.screenshotMonthlyFolders = false
        settings.screenshotFilenameTemplate = "Shot"
        settings.screenshotOutputFormat = .png
        settings.playShutterSound = false
        settings.quickAccessAutoClose = false
    }

    override func tearDown() async throws {
        capture.closeAllQuickAccess()
        board.releaseGlobally()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    func testPreparedCardDragRegeneratesReplacedAndRewrittenFiles() async throws {
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
        let source = try dragSource(card)
        let prepare = try XCTUnwrap(source.asyncFileURLProvider)
        let ready = try XCTUnwrap(source.readyFileURLProvider)
        let first = await prepare()
        let original = try Data(contentsOf: XCTUnwrap(first))
        let replacement = Data(repeating: 0xAA, count: original.count)
        for atomic in [true, false] {
            let warm = try XCTUnwrap(ready())
            if atomic {
                try replacement.write(to: warm, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: warm)
                try handle.write(contentsOf: replacement)
                try handle.close()
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: warm.path
                )
            }
            XCTAssertNil(ready())
            let regenerated = atomic ? await prepare() : source.fileURLProvider()
            let file = try XCTUnwrap(regenerated)
            XCTAssertNotEqual(file, warm)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(source.fileURLProvider(), file)
            XCTAssertEqual(try Data(contentsOf: warm), replacement)
        }
    }

    func testBorrowedFileReplacementRestartsPrewarmingBeforeDrag() async throws {
        let result = try shot()
        let saved = directory.appendingPathComponent("Saved.png")
        try XCTUnwrap(ImageUtilities.pngData(from: result.image)).write(to: saved)
        let encoding = expectation(description: "Prewarm starts without a synchronous drag request")
        let dragStore = QuickAccessDragFileStore(directory: store.directory) { image in
            encoding.fulfill()
            return ImageUtilities.pngData(from: image)
        }
        let card = capture.presentQuickAccess(capture.rememberScreenshot(
            result, savedFile: SavedScreenshotFile(saved), dragFileStore: dragStore
        ))
        let source = try dragSource(card)
        XCTAssertEqual(source.readyFileURLProvider?(), saved)
        try Data([42]).write(to: saved, options: .atomic)
        source.onPrepareDrag?()
        await fulfillment(of: [encoding], timeout: 2)
        let newURL = await source.asyncFileURLProvider?()
        XCTAssertEqual(ImageFileReader.image(at: try XCTUnwrap(newURL))?.width, result.image.width)
        XCTAssertEqual(try Data(contentsOf: saved), Data([42]))
    }

    func testEditorDragRebuildsTheSameRevisionAfterReplacement() async throws {
        let controller = AnnotationDragController(dragFileStore: store)
        defer { controller.close() }
        let image = try shot().image
        func prepare() async throws -> URL {
            let ready = expectation(description: "Editor drag prepared")
            controller.onPreparedReady = { _ in ready.fulfill() }
            controller.prepareIfNeeded(
                makeSnapshot: { image }, render: { $0 }, output: settings.screenshotOutputOptions,
                date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Editor"
            )
            await fulfillment(of: [ready], timeout: 3)
            return try XCTUnwrap(controller.readyDragForCurrentRevision()?.fileURL)
        }
        let first = try await prepare()
        let original = try Data(contentsOf: first)
        try Data([42]).write(to: first, options: .atomic)
        XCTAssertNil(controller.readyDragForCurrentRevision())
        let next = try await prepare()
        XCTAssertEqual(try Data(contentsOf: next), original)
        XCTAssertEqual(try Data(contentsOf: first), Data([42]))
    }

    func testReplacementDuringClipboardEncodingIsNeverAssociatedWithTheCardOrHistory() async throws {
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .tiff
        let id = UUID()
        let target = directory.appendingPathComponent("Shot.png")
        let result = try shot()
        await capture.deliverCaptureResultAsync(
            result, action: .default, captureID: id, dragFileStore: store,
            prepareDelivery: { result, id, config in
                CaptureCoordinator.prepareDeliveryPayload(
                    for: result, captureID: id, config: config, encodeClipboard: { _, _ in
                        XCTAssertEqual(ImageFileReader.image(at: target)?.width, result.image.width)
                        Self.replace(target)
                        return nil
                    }
                )
            }
        ).value
        XCTAssertEqual(ClipboardImageReader.image(from: board)?.width, result.image.width)
        let live = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertFalse(live.canShowInFinder())
        XCTAssertNil(capture.screenshotHistory[id]?.preferredFileURL)
        live.requestClose()
        capture.restoreScreenshot(id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertFalse(reopened.canShowInFinder())
        let url = await (try dragSource(reopened)).asyncFileURLProvider?()
        XCTAssertEqual(ImageFileReader.image(at: try XCTUnwrap(url))?.width, result.image.width)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
    }

    func testPathReplacedAfterPayloadPreparationIsNotCopiedToClipboard() async throws {
        settings.screenshotClipboardContent = .filePath
        settings.screenshotShowPreview = false
        let result = try shot()
        let store = self.store
        for autoSave in [false, true] {
            settings.screenshotAutoSave = autoSave
            board.clearContents()
            let id = UUID()
            let target = (autoSave ? directory : store.directory).appendingPathComponent("Shot.png")
            await capture.deliverCaptureResultAsync(
                result, action: .default, captureID: id, dragFileStore: store,
                prepareDelivery: { result, id, config in
                    let payload = CaptureCoordinator.prepareDeliveryPayload(
                        for: result, captureID: id, config: config, dragFileStore: store
                    )
                    XCTAssertEqual(ImageFileReader.image(at: target)?.width, result.image.width)
                    Self.replace(target)
                    return payload
                }
            ).value
            XCTAssertNil(capture.screenshotHistory[id]?.preferredFileURL)
            let path = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(ImageFileReader.image(at: URL(fileURLWithPath: path))?.width, result.image.width)
            XCTAssertEqual(try Data(contentsOf: target), Data([42]))
        }
    }

    func testScrollingSavePNGRemainsPNGOnlyWithAJPEGPreference() async throws {
        settings.screenshotOutputFormat = .jpeg
        let card = try await retainedScrollingCapture(choosing: nil)
        XCTAssertNil(card.delivery.failure)
        XCTAssertEqual(settings.screenshotOutputFormat, .jpeg)
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.result.mode), [.scrolling])
    }

    func testScrollingSavePNGRetryStaysPNGAfterCancelAndRejectedJPEG() async throws {
        try await checkScrollingSavePNGRetry(preference: .png, newerCopy: false)
    }

    func testScrollingSavePNGRetryWithJPEGPreferenceRespectsANewerCopy() async throws {
        try await checkScrollingSavePNGRetry(preference: .jpeg, newerCopy: true)
    }

    func testFailedScrollingSaveOffersMenuJPEGWithPNGPreference() async throws {
        try await saveJPEGFromFailedScrollingCard(preference: .png)
    }

    func testFailedScrollingSaveOffersMenuJPEGWithJPEGPreference() async throws {
        try await saveJPEGFromFailedScrollingCard(preference: .jpeg)
    }

    private func saveJPEGFromFailedScrollingCard(preference: ScreenshotOutputFormat) async throws {
        settings.screenshotOutputFormat = preference
        settings.screenshotOutputQualityPercent = 67
        let first = directory.appendingPathComponent("Missing/Locked.png")
        let card = try await retainedScrollingCapture(choosing: first)
        let id = try XCTUnwrap(card.historyID)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        let target = directory.appendingPathComponent("Menu.jpg")
        try chooseSaveAsFromMenu(card, destination: target)
        await waitForDelivery(card)

        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertNil(card.delivery.failure)
        XCTAssertEqual(capture.screenshotHistory[id]?.preferredFileURL, target)
        XCTAssertEqual(try imageType(at: target), "public.jpeg")
        XCTAssertEqual(ImageFileReader.image(at: target)?.width, 420)
        XCTAssertEqual(settings.screenshotOutputOptions, .init(format: preference, quality: 0.67))
    }

    func testFailedMenuSaveAsRetriesItsOwnDestinationAfterScrollingSaveFails() async throws {
        let first = directory.appendingPathComponent("Missing/Locked.png")
        let card = try await retainedScrollingCapture(choosing: first)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        let replacement = directory.appendingPathComponent("Other/Alternate.jpeg")
        try chooseSaveAsFromMenu(card, destination: replacement)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failure?.destination, replacement)
        try FileManager.default.createDirectory(
            at: replacement.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try chooseSaveAsFromMenu(card, destination: nil)
        XCTAssertEqual(card.delivery.failure?.destination, replacement)
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertTrue(panel.showsContentTypes)
            XCTAssertTrue(panel.allowedContentTypes.contains(.jpeg))
            XCTAssertEqual(panel.nameFieldStringValue, "Alternate.jpeg")
            XCTAssertEqual(
                panel.directoryURL?.resolvingSymlinksInPath().path,
                replacement.deletingLastPathComponent().resolvingSymlinksInPath().path
            )
            return replacement
        })
        try retrySaveAs(card)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(try imageType(at: replacement), "public.jpeg")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    func testCancellingMenuSaveAsAfterDefaultSaveFailsPreservesDefaultRetry() async throws {
        let blocked = directory.appendingPathComponent("Blocked")
        try Data([1]).write(to: blocked)
        settings.setExportLocation(blocked)
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
        card.onSave?()
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failed, .save)
        XCTAssertNil(card.delivery.failure?.destination)
        let reason = try XCTUnwrap(card.delivery.failureReason)
        try chooseSaveAsFromMenu(card, destination: nil)
        XCTAssertEqual(card.delivery.failureReason, reason)

        settings.setExportLocation(directory)
        let view = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>).rootView
        view.delivery.retry(copy: { XCTFail() }, save: view.onSave, saveAs: { XCTFail() })
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(try imageType(at: directory.appendingPathComponent("Shot.png")), "public.png")
    }

    func testBackFromScrollingFailureLeavesNoRetryToRestoreOnMenuCancellation() async throws {
        settings.screenshotOutputFormat = .jpeg
        let first = directory.appendingPathComponent("Missing/Locked.png")
        let card = try await retainedScrollingCapture(choosing: first)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        let view = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>).rootView
        view.delivery.clearFailure()
        view.onFailureDismissed()
        try chooseSaveAsFromMenu(card, destination: nil)
        XCTAssertNil(card.delivery.failure)
        XCTAssertFalse(card.isProtectedFromEviction)
        XCTAssertFalse(card.isClosing)
    }

    private func retrySaveAs(_ card: QuickAccessWindow) throws {
        let view = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>).rootView
        view.delivery.retry(copy: { XCTFail() }, save: { XCTFail() }, saveAs: view.onRetrySaveAs)
    }

    private func chooseSaveAsFromMenu(_ card: QuickAccessWindow, destination: URL?) throws {
        let menu = try XCTUnwrap(card.contentView?.menu)
        card.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Save As…")))
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.keyEquivalent, "s")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
        let target = try XCTUnwrap(item.target)
        XCTAssertTrue(target === card)
        let action = try XCTUnwrap(item.action)
        let preference = settings.screenshotOutputFormat
        var panels = 0
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            panels += 1
            XCTAssertTrue(panel.showsContentTypes)
            XCTAssertTrue(panel.allowedContentTypes.contains(.png))
            XCTAssertTrue(panel.allowedContentTypes.contains(.jpeg))
            XCTAssertEqual(panel.allowedContentTypes.contains(.heic), ScreenshotOutputFormat.heic.isAvailable)
            XCTAssertEqual(panel.currentContentType, preference.fileFormat.contentType)
            XCTAssertEqual(panel.nameFieldStringValue, "Shot.\(preference.rawValue)")
            if destination != nil, panel.allowedContentTypes.contains(.jpeg) { panel.currentContentType = .jpeg }
            return destination
        })
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: item))
        XCTAssertEqual(panels, 1)
    }

    private func checkScrollingSavePNGRetry(preference: ScreenshotOutputFormat, newerCopy: Bool) async throws {
        settings.screenshotOutputFormat = preference
        settings.screenshotOutputQualityPercent = 63
        settings.screenshotClipboardContent = .image
        let missing = directory.appendingPathComponent("Missing", isDirectory: true)
        let first = missing.appendingPathComponent("First.png")
        let card = try await retainedScrollingCapture(choosing: first)
        let id = try XCTUnwrap(card.historyID)
        let entry = try XCTUnwrap(capture.screenshotHistory[id])
        let reason = try XCTUnwrap(card.delivery.failureReason)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)

        func retry(from previous: URL, choosing next: URL?) throws {
            var opened = false
            capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
                opened = true
                XCTAssertEqual(panel.allowedContentTypes, [.png])
                XCTAssertFalse(panel.showsContentTypes)
                XCTAssertEqual(panel.currentContentType, .png)
                XCTAssertEqual(panel.nameFieldStringValue, previous.lastPathComponent)
                XCTAssertEqual(
                    panel.directoryURL?.resolvingSymlinksInPath().path,
                    previous.deletingLastPathComponent().resolvingSymlinksInPath().path
                )
                return next
            })
            try retrySaveAs(card)
            XCTAssertTrue(opened)
        }

        let initialCount = board.changeCount
        try chooseSaveAsFromMenu(card, destination: nil)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        XCTAssertEqual(card.delivery.failureReason, reason)
        XCTAssertEqual(board.changeCount, initialCount)
        try retry(from: first, choosing: nil)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        XCTAssertEqual(card.delivery.failureReason, reason)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))

        let protected = directory.appendingPathComponent("Existing.JpEg")
        let original = Data([42, 7])
        try original.write(to: protected)
        try retry(from: first, choosing: protected)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failure?.destination, protected)
        XCTAssertEqual(try Data(contentsOf: protected), original)
        XCTAssertNil(capture.screenshotHistory[id]?.savedFile)
        XCTAssertEqual(board.changeCount, initialCount)

        guard entry.pasteboard.name == board.name else { return XCTFail("Retry must use the capture pasteboard") }
        settings.screenshotClipboardContent = .filePath
        try retry(from: protected, choosing: nil)
        XCTAssertEqual(card.delivery.failure?.destination, protected)
        XCTAssertEqual(board.changeCount, initialCount)
        let target = directory.appendingPathComponent("Recovered.png")
        try retry(from: protected, choosing: target)
        if newerCopy {
            board.clearContents()
            XCTAssertTrue(board.setString("Newer copy", forType: .string))
        }
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.id), [id])
        let saved = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertEqual(saved.exportID, entry.exportID)
        XCTAssertTrue(saved.result.image === entry.result.image)
        XCTAssertEqual(saved.preferredFileURL, target)
        XCTAssertEqual(try imageType(at: target), "public.png")
        let decoded = try XCTUnwrap(ImageFileReader.image(at: target))
        XCTAssertEqual(decoded.width, entry.result.image.width)
        XCTAssertEqual(decoded.height, entry.result.image.height)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: target), entry.result.pixelScale)
        let clipboard = try XCTUnwrap(board.string(forType: .string))
        if newerCopy {
            XCTAssertEqual(clipboard, "Newer copy")
        } else {
            XCTAssertEqual(URL(fileURLWithPath: clipboard).resolvingSymlinksInPath(), target.resolvingSymlinksInPath())
        }

        capture.restoreScreenshot(id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.first)
        let ordinary = directory.appendingPathComponent("Ordinary.jpg")
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertTrue(panel.showsContentTypes)
            XCTAssertTrue(panel.allowedContentTypes.contains(.jpeg))
            XCTAssertEqual(panel.currentContentType, preference.fileFormat.contentType)
            return ordinary
        })
        reopened.onSaveAs?()
        await waitForDelivery(reopened)
        XCTAssertEqual(try imageType(at: ordinary), "public.jpeg")
        XCTAssertEqual(settings.screenshotOutputOptions, .init(format: preference, quality: 0.63))
    }

    private func retainedScrollingCapture(choosing destination: URL?) async throws -> QuickAccessWindow {
        let sample = try shot(width: 420).image
        capture.makeScrollCaptureController = { config in
            ScrollCaptureController(config: config, frameProvider: { sample })
        }
        defer {
            capture.longCaptureOverlay?.close()
            capture.dismissAllInOneForTesting()
        }
        let panelOpened = expectation(description: "Scrolling Save PNG")
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertEqual(panel.allowedContentTypes, [.png])
            XCTAssertFalse(panel.showsContentTypes)
            XCTAssertEqual(panel.currentContentType, .png)
            XCTAssertEqual(panel.nameFieldStringValue, "Shot.png")
            panelOpened.fulfill()
            return destination
        })
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 220, y: 180, width: 420, height: 240),
            screen: try XCTUnwrap(NSScreen.main), frozenImage: nil
        ))
        toolbar.startLongCapture(.scrolling)
        let model = try XCTUnwrap(capture.longCaptureOverlay?.model)
        let firstFrame = expectation(description: "Synthetic frame stitched")
        withObservationTracking { _ = model.frameCount } onChange: { firstFrame.fulfill() }
        model.start()
        await fulfillment(of: [firstFrame], timeout: 5)
        let retained = expectation(description: "Scrolling capture retained in Quick Access")
        withObservationTracking { _ = capture.quickAccessWindows } onChange: { retained.fulfill() }
        model.savePNG()
        await fulfillment(of: [panelOpened, retained], timeout: 15)
        return try XCTUnwrap(capture.quickAccessWindows.first)
    }

    func testReopenedCardSaveAsKeepsItsFormatAndClipboardWhileANewerCaptureAutoSaves() async throws {
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputQualityPercent = 61
        let store = self.store
        let old = capture.rememberScreenshot(try shot(width: 144), dragFileStore: store)
        let latest = UUID()
        let ready = expectation(description: "New capture awaits automatic delivery")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let pending = capture.deliverCaptureResultAsync(
            try shot(width: 216), action: .default, captureID: latest, dragFileStore: store,
            prepareDelivery: { result, id, config in
                ready.fulfill()
                resume.wait()
                return CaptureCoordinator.prepareDeliveryPayload(
                    for: result, captureID: id, config: config, dragFileStore: store
                )
            }
        )
        await fulfillment(of: [ready], timeout: 15)
        let automatic = try XCTUnwrap(capture.quickAccessWindows.first)
        capture.restoreScreenshot(old.id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.first { $0.historyID == old.id })
        let chosen = directory.appendingPathComponent("Older.jpg")
        var panels = 0
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            panels += 1
            XCTAssertEqual(panel.currentContentType, .png)
            panel.currentContentType = .jpeg
            return chosen
        })
        automatic.onSaveAs?()
        XCTAssertEqual(panels, 0)
        reopened.onSaveAs?()
        reopened.onSaveAs?()
        resume.signal()
        await pending.value
        await waitForDelivery(reopened)

        XCTAssertEqual(panels, 1)
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.id), [latest, old.id])
        let saved = try XCTUnwrap(capture.screenshotHistory[old.id])
        XCTAssertEqual(saved.preferredFileURL, chosen)
        XCTAssertEqual(saved.result.timestamp, old.result.timestamp)
        XCTAssertTrue(saved.result.image === old.result.image)
        XCTAssertEqual(try imageType(at: chosen), "public.jpeg")
        XCTAssertEqual(ImageFileReader.image(at: chosen)?.width, 144)
        let path = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath(), chosen.resolvingSymlinksInPath())
        let autosaved = try XCTUnwrap(capture.screenshotHistory[latest]?.preferredFileURL)
        XCTAssertEqual(try imageType(at: autosaved), "public.png")
        XCTAssertEqual(ImageFileReader.image(at: autosaved)?.width, 216)
        XCTAssertEqual(settings.screenshotOutputOptions, .init(format: .png, quality: 0.61))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { !$0.hasDirectoryPath }.map(\.lastPathComponent).sorted(), ["Older.jpg", "Shot.png"])
    }

    func testEditorSaveAsCommitsOnlyTheConfirmedFormatAndKeepsTheEditableSource() async throws {
        settings.screenshotOutputFormat = .jpeg
        settings.screenshotOutputQualityPercent = 67
        capture.presentAnnotationEditor = { _ in }
        let result = try shot()
        let original = directory.appendingPathComponent("Original.png")
        let data = try XCTUnwrap(ImageUtilities.pngData(from: result.image))
        try data.write(to: original)
        let entry = capture.rememberScreenshot(result, savedFile: SavedScreenshotFile(original), dragFileStore: store)
        capture.annotateScreenshot(entry.id, on: nil)
        let window = try XCTUnwrap(capture.annotationWindow)
        defer { window.discardAndClose() }
        let editor = try XCTUnwrap((window.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        window.document.addObject(RectangleObject(rect: CGRect(x: 10, y: 10, width: 40, height: 20)))
        let rendered = try XCTUnwrap(AnnotationRenderer.render(
            sourceImage: result.image, objects: window.document.objects, cropRect: nil, expandsCanvas: true
        ))
        let output = window.outputState.makeOutput(image: rendered, sourceImage: result.image, document: window.document)
        let chosen = directory.appendingPathComponent("Annotated.png")
        let changeCount = board.changeCount
        var choices = 0
        window.savePanelPresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            XCTAssertEqual(panel.currentContentType, .jpeg)
            panel.currentContentType = .png
            return choices == 1 ? nil : chosen
        })
        editor.onSaveAs(output, { true })
        XCTAssertTrue(window.document.canUndo)
        XCTAssertFalse(window.exportController.isInteractionLocked)
        XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))

        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        editor.onSaveAs(output, { true })
        XCTAssertTrue(window.exportController.isInteractionLocked)
        editor.onSaveAs(output, { true })
        await fulfillment(of: [closed], timeout: 5)
        let revision = try XCTUnwrap(capture.screenshotHistory[entry.id])
        XCTAssertEqual(choices, 2)
        XCTAssertEqual(revision.preferredFileURL, chosen)
        XCTAssertTrue(revision.result.image === rendered)
        XCTAssertTrue(revision.edits?.sourceImage === result.image)
        XCTAssertEqual(revision.edits?.makeDocument().objects.count, 1)
        XCTAssertEqual(try imageType(at: chosen), "public.png")
        XCTAssertEqual(try Data(contentsOf: original), data)
        XCTAssertEqual(board.changeCount, changeCount)
        XCTAssertEqual(settings.screenshotOutputOptions, .init(format: .jpeg, quality: 0.67))
    }

    func testSaveAsOnlySupersedesAnotherCardsPendingCopyWhenConfirmed() async throws {
        settings.screenshotClipboardContent = .filePath
        for confirm in [false, true] {
            let encoding = expectation(description: "Preparing the first card's path")
            let resume = DispatchSemaphore(value: 0)
            defer { resume.signal() }
            let slowStore = QuickAccessDragFileStore(directory: store.directory) { image in
                encoding.fulfill()
                resume.wait()
                return ImageUtilities.pngData(from: image)
            }
            let first = capture.rememberScreenshot(try shot(), dragFileStore: slowStore)
            let copy = capture.presentQuickAccess(first)
            let save = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
            let destination = directory.appendingPathComponent("Selected.png")
            capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { _ in
                XCTAssertEqual(copy.delivery.active, .copy)
                return confirm ? destination : nil
            })

            copy.onCopy?()
            await fulfillment(of: [encoding], timeout: 3)
            save.onSaveAs?()
            resume.signal()
            await waitForDelivery(copy)
            await waitForDelivery(save)

            let prepared = try XCTUnwrap(slowStore.cachedFileURL(for: first.exportID, output: settings.screenshotOutputOptions))
            XCTAssertEqual(ImageFileReader.image(at: prepared)?.width, first.result.image.width)
            let path = try XCTUnwrap(board.string(forType: .string))
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            XCTAssertEqual(ImageFileReader.image(at: url)?.width, first.result.image.width)
            if confirm {
                XCTAssertEqual(url, destination.resolvingSymlinksInPath())
                XCTAssertEqual(save.delivery.succeeded, .save)
                XCTAssertEqual(copy.delivery.failed, .copy)
            } else {
                XCTAssertEqual(copy.delivery.succeeded, .copy)
                XCTAssertFalse(save.isClosing)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                XCTAssertEqual(url, prepared.resolvingSymlinksInPath())
            }
            capture.closeAllQuickAccess()
        }
    }

    func testSaveAsRequiresEitherAnUnchangedBoardOrThePendingWritersOwnChange() {
        typealias Request = CaptureCoordinator.ClipboardWriteRequest
        let name = board.name
        let other = NSPasteboard.Name("Other")
        let pending = Request(generation: 3, pasteboard: name, initialChangeCount: 10)
        let written = Request(generation: 3, pasteboard: name, initialChangeCount: 10, writtenChangeCount: 11)
        let unrelated = Request(generation: 3, pasteboard: other, initialChangeCount: 10, writtenChangeCount: 11)
        let newer = Request(generation: 4, pasteboard: name, initialChangeCount: 10)
        let cases: [(String, UInt64?, Int, Request?, Int, Bool)] = [
            ("no previous copy", nil, 10, nil, 10, true),
            ("first copy started during choice", nil, 10, pending, 10, false),
            ("copy unfinished", 3, 10, pending, 10, true),
            ("copy completed before opening", 3, 11, written, 11, true),
            ("copy completed while choosing", 3, 10, written, 11, true),
            ("no successful write", 3, 10, pending, 11, false),
            ("same count on another board", 3, 10, unrelated, 11, false),
            ("external write after copy", 3, 10, written, 12, false),
            ("newer copy still preparing", 3, 10, newer, 10, false),
            ("earlier write began on a different version", 3, 9, written, 11, false),
        ]
        for (scenario, generation, initial, current, count, expected) in cases {
            XCTAssertEqual(Request.canConfirmSaveAs(
                generationAtOpen: generation, changeCountAtOpen: initial,
                current: current, pasteboard: name, changeCount: count
            ), expected, scenario)
        }
    }

    func testSaveAsCanReplaceAnEarlierCopyThatFinishesBeforeConfirmation() async throws {
        enum Choice: CaseIterable { case cancel, confirm, externalBeforeConfirm, externalAfterConfirm }
        settings.screenshotClipboardContent = .filePath
        for choice in Choice.allCases {
            let first = capture.rememberScreenshot(try shot(width: 120), dragFileStore: store)
            let second = capture.rememberScreenshot(try shot(width: 180), dragFileStore: store)
            let copy = capture.presentQuickAccess(first)
            let save = capture.presentQuickAccess(second)
            let destination = directory.appendingPathComponent("\(UUID()).png")
            var present: (@MainActor () -> Void)?
            capture.previewSavePresentation = .init(schedule: { present = $0 }, chooseURL: { _ in
                choice == .cancel ? nil : destination
            })

            let initialCount = board.changeCount
            copy.onCopy?()
            save.onSaveAs?()
            XCTAssertEqual(copy.delivery.active, .copy)
            XCTAssertEqual(save.delivery.active, .save)
            XCTAssertEqual(board.changeCount, initialCount)
            await waitForDelivery(copy)
            XCTAssertEqual(copy.delivery.succeeded, .copy)
            XCTAssertNil(copy.delivery.failure)
            guard let path = board.string(forType: .string) else {
                present?()
                return XCTFail("Expected the earlier card's file path")
            }
            let earlier = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            XCTAssertEqual(ImageFileReader.image(at: earlier)?.width, 120)
            XCTAssertNotEqual(board.changeCount, initialCount)
            if choice == .externalBeforeConfirm {
                // Identical content from a different owner must still be protected.
                board.clearContents()
                XCTAssertTrue(board.setString(path, forType: .string))
            }
            try XCTUnwrap(present)()
            if choice == .externalAfterConfirm {
                board.clearContents()
                XCTAssertTrue(board.setString("External", forType: .string))
            }
            let beforeDelivery = board.changeCount
            await waitForDelivery(save)
            XCTAssertFalse(save.delivery.isBusy)
            XCTAssertNil(save.delivery.failure)
            let finalValue = try XCTUnwrap(board.string(forType: .string))
            let saved = capture.screenshotHistory[second.id]?.preferredFileURL
            if choice == .cancel {
                XCTAssertFalse(save.isClosing)
                XCTAssertNil(saved)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            } else {
                XCTAssertEqual(save.delivery.succeeded, .save)
                XCTAssertEqual(saved, destination)
                XCTAssertEqual(ImageFileReader.image(at: destination)?.width, 180)
            }
            if choice == .confirm {
                let url = URL(fileURLWithPath: finalValue).resolvingSymlinksInPath()
                XCTAssertEqual(url, destination.resolvingSymlinksInPath())
                XCTAssertEqual(ImageFileReader.image(at: url)?.width, 180)
            } else {
                XCTAssertEqual(board.changeCount, beforeDelivery)
                XCTAssertEqual(finalValue, choice == .externalAfterConfirm ? "External" : path)
            }
            capture.closeAllQuickAccess()
        }
    }

    func testSaveAsRespectsClipboardChangesWhileChoosingAndWhileWriting() async throws {
        settings.screenshotClipboardContent = .filePath
        let board = self.board
        for duringChoice in [true, false] {
            for external in [true, false] {
                let first = capture.rememberScreenshot(try shot(), dragFileStore: store)
                let copy = capture.presentQuickAccess(first)
                let save = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
                let destination = directory.appendingPathComponent("\(UUID()).png")
                func updateClipboard() {
                    if external {
                        board.clearContents()
                        XCTAssertTrue(board.setString("External", forType: .string))
                    } else {
                        // The copy has claimed its turn but has not yet changed the pasteboard.
                        let count = board.changeCount
                        copy.onCopy?()
                        XCTAssertEqual(copy.delivery.active, .copy)
                        XCTAssertEqual(board.changeCount, count)
                    }
                }
                capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { _ in
                    if duringChoice { updateClipboard() }
                    return destination
                })
                save.onSaveAs?()
                if !duringChoice { updateClipboard() }
                await waitForDelivery(copy)
                await waitForDelivery(save)

                XCTAssertEqual(save.delivery.succeeded, .save)
                XCTAssertNotNil(ImageFileReader.image(at: destination))
                let value = try XCTUnwrap(board.string(forType: .string))
                if external {
                    XCTAssertEqual(value, "External")
                } else {
                    let file = store.cachedFileURL(for: first.exportID, output: settings.screenshotOutputOptions)
                    XCTAssertEqual(URL(fileURLWithPath: value).resolvingSymlinksInPath(), file?.resolvingSymlinksInPath())
                    XCTAssertEqual(copy.delivery.succeeded, .copy)
                }
                capture.closeAllQuickAccess()
            }
        }
    }

    private func waitForDelivery(_ card: QuickAccessWindow) async {
        guard card.delivery.isBusy else { return }
        let finished = expectation(description: "Card delivery completed")
        withObservationTracking { _ = card.delivery.active } onChange: { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 3)
    }

    func testSaveAsRejectsAChangedDestinationAndRetriesWithANewChoice() async throws {
        settings.screenshotClipboardContent = .filePath
        for exists in [true, false] {
            let name = exists ? "Existing" : "New"
            let selected = directory.appendingPathComponent("\(name).png")
            let retry = directory.appendingPathComponent("\(name)-retry.JpEg")
            if exists { try Data([1]).write(to: selected) }
            let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
            let card = capture.presentQuickAccess(entry)
            var choices = 0
            capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
                choices += 1
                if choices == 1 { return selected }
                XCTAssertEqual(panel.nameFieldStringValue, selected.lastPathComponent)
                return retry
            })

            let changeCount = board.changeCount
            card.onSaveAs?()
            // The panel has returned, but the encoding task has yet to start.
            try Data([42]).write(to: selected, options: .atomic)
            await waitForDelivery(card)
            XCTAssertEqual(card.delivery.failure?.destination, selected)
            XCTAssertNil(capture.screenshotHistory[entry.id]?.savedFile)
            XCTAssertEqual(board.changeCount, changeCount)
            XCTAssertEqual(try Data(contentsOf: selected), Data([42]))

            try retrySaveAs(card)
            await waitForDelivery(card)
            XCTAssertEqual(choices, 2)
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, retry)
            let path = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath(), retry.resolvingSymlinksInPath())
            XCTAssertEqual(try imageType(at: retry), "public.jpeg")
            XCTAssertEqual(ImageFileReader.image(at: retry)?.width, entry.result.image.width)
            XCTAssertEqual(try Data(contentsOf: selected), Data([42]))
        }
    }

    func testSaveAsResultRetainsItsIdentityUntilEditorCommit() async throws {
        let result = try shot()
        let id = UUID()
        let editing = capture.historyEditing(for: result, id: id)
        let target = directory.appendingPathComponent("Chosen.png")
        let done = expectation(description: "Save As committed")
        ScreenshotSavePanel.save(
            result.image, output: settings.screenshotOutputOptions, date: result.timestamp,
            sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
            presentation: .init(schedule: { $0() }, chooseURL: { _ in target })
        ) { saved in
            XCTAssertNotNil(saved)
            XCTAssertEqual(ImageFileReader.image(at: target)?.width, result.image.width)
            Self.replace(target)
            editing.commit(.init(image: result.image, edits: nil), .delivered(saved))
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        let entry = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertNil(entry.preferredFileURL)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
    }

    func testClosingOlderCardPreservesTheNewerSaveOfTheSameExport() throws {
        let a = directory.appendingPathComponent("A.png")
        let b = directory.appendingPathComponent("B.png")
        let result = try shot()
        let data = try XCTUnwrap(ImageUtilities.pngData(from: result.image))
        let first = try ScreenshotFileDestination(suggested: a).write(data)
        let entry = capture.rememberScreenshot(result, savedFile: first)
        let card = capture.presentQuickAccess(entry)
        let second = try ScreenshotFileDestination(suggested: b).write(data)
        capture.screenshotHistory.updateSavedFile(second, for: entry.id, exportID: entry.exportID)
        card.requestClose()
        try FileManager.default.removeItem(at: a)
        capture.reopenQuickAccess()
        let restored = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertEqual(restored.preferredFileURL, b)
        XCTAssertTrue(restored.canShowInFinder())
    }

    private func imageType(at url: URL) throws -> String {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceGetType(source) as String?)
    }

    private func dragSource(_ card: QuickAccessWindow) throws -> DragSourceNSView {
        card.contentView?.layoutSubtreeIfNeeded()
        return try XCTUnwrap(card.contentView?.firstSubview(of: DragSourceNSView.self))
    }

    private nonisolated static func replace(_ target: URL) {
        XCTAssertNoThrow(try Data([42]).write(to: target, options: .atomic))
    }

    private func shot(width: Int = 160) throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()), mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: width, height: 80), pixelScale: 1
        )
    }
}
