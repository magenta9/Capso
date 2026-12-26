import AppKit
import CaptureKit
import Observation
import SharedKit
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
            let retry = directory.appendingPathComponent("\(name)-retry.png")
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

            card.delivery.retry(copy: { XCTFail() }, save: { XCTFail() }, saveAs: card.onSaveAs)
            await waitForDelivery(card)
            XCTAssertEqual(choices, 2)
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, retry)
            let path = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath(), retry.resolvingSymlinksInPath())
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

    private func dragSource(_ card: QuickAccessWindow) throws -> DragSourceNSView {
        card.contentView?.layoutSubtreeIfNeeded()
        return try XCTUnwrap(card.contentView?.firstSubview(of: DragSourceNSView.self))
    }

    private nonisolated static func replace(_ target: URL) {
        XCTAssertNoThrow(try Data([42]).write(to: target, options: .atomic))
    }

    private func shot() throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()), mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 160, height: 80), pixelScale: 1
        )
    }
}
