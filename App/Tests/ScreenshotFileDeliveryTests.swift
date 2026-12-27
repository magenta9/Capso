import AnnotationKit
import AppKit
import CaptureKit
import Darwin
import ImageIO
import Observation
import os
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

    func testLingeringOverTheCardDoesNotPrepareADragFile() async throws {
        let encoded = expectation(description: "Hovering started the drag encoder")
        encoded.isInverted = true
        let dragStore = QuickAccessDragFileStore(directory: store.directory) { _ in
            encoded.fulfill()
            return nil
        }
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: dragStore))
        let hosting = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>)
        hosting.rootView.handleCardHoverChanged(true)
        // Cover the previous 250 ms hover delay without ever pressing the mouse.
        await fulfillment(of: [encoded], timeout: 0.5)
        hosting.rootView.handleCardHoverChanged(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dragStore.directory.path))
    }

    func testClickingTheThumbnailWithoutDraggingDoesNotPrepareAFile() throws {
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
        let source = try dragSource(card)
        source.readyFileURLProvider = { XCTFail("A click cannot request a file"); return nil }
        source.asyncFileURLProvider = { XCTFail("A click cannot start a drag"); return nil }
        source.mouseDown(with: try mouse(.leftMouseDown, in: card))
        source.mouseDragged(with: try mouse(.leftMouseDragged, in: card, x: 1))
        source.mouseUp(with: try mouse(.leftMouseUp, in: card, x: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
    }

    func testReleasingTheMouseCancelsAColdDragWhileEncodingIsBlocked() async throws {
        let gate = ScreenshotEncodingGate()
        let cancelled = expectation(description: "Drag stopped waiting for its file")
        defer { gate.resume.signal() }
        let slow = QuickAccessDragFileStore(directory: store.directory) { image in
            gate.pause()
            return ImageUtilities.pngData(from: image)
        }
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: slow))
        let source = try dragSource(card)
        let resolve = source.asyncFileURLProvider
        let ready = source.readyFileURLProvider
        var readyChecks = 0
        source.readyFileURLProvider = {
            readyChecks += 1
            return ready()
        }
        source.asyncFileURLProvider = {
            let file = await resolve()
            XCTAssertTrue(Task.isCancelled)
            XCTAssertNil(file)
            cancelled.fulfill()
            return file
        }
        source.onDragStarted = { _ in XCTFail("Cancelled drag started a session") }
        source.mouseDown(with: try mouse(.leftMouseDown, in: card, clickCount: 2))
        source.mouseDragged(with: try mouse(.leftMouseDragged, in: card, x: 5))
        source.mouseDragged(with: try mouse(.leftMouseDragged, in: card, x: 6))
        XCTAssertEqual(readyChecks, 1)
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertNil(source.readyFileURLProvider())
        source.onDoubleClick = { XCTFail("Releasing a pending drag opened the preview") }
        source.mouseUp(with: try mouse(.leftMouseUp, in: card, x: 6, clickCount: 2))
        await fulfillment(of: [cancelled], timeout: 3)
        gate.resume.signal()
        let retry = await resolve()
        XCTAssertEqual(try XCTUnwrap(retry), source.readyFileURLProvider())
        XCTAssertFalse(card.isClosing)
    }

    func testSaveReusesColdDragBytesWhenTheMouseWasReleasedBeforeEncoding() async throws {
        let result = try shot()
        let png = try taggedPNG(result)
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let slow = QuickAccessDragFileStore(directory: store.directory) { _ in
            gate.pause()
            return png
        }
        let entry = capture.rememberScreenshot(result, dragFileStore: slow)
        let card = capture.presentQuickAccess(entry)
        let source = try dragSource(card)
        source.onDragStarted = { _ in XCTFail("Cancelled drag started") }
        source.mouseDown(with: try mouse(.leftMouseDown, in: card))
        source.mouseDragged(with: try mouse(.leftMouseDragged, in: card, x: 6))
        await fulfillment(of: [gate.entered], timeout: 3)
        let id = try XCTUnwrap(card.preferredFileState.temporaryDragFile?.id)
        source.mouseUp(with: try mouse(.leftMouseUp, in: card, x: 6))
        gate.resume.signal()
        let output = settings.screenshotOutputOptions
        let written = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in slow.cachedFile(for: id, output: output) != nil }, object: nil
        )
        await fulfillment(of: [written], timeout: 3)
        let privateURL = try XCTUnwrap(slow.cachedFile(for: id, output: output)?.currentURL)
        card.onSave?()
        await waitForDelivery(card)
        let saved = try XCTUnwrap(capture.screenshotHistory[entry.id]?.preferredFileURL)
        XCTAssertNotEqual(saved, privateURL)
        XCTAssertEqual(try Data(contentsOf: saved), png)
    }

    func testCopyCannotStartWhenTheCardHasLostItsCoordinator() throws {
        var owner: CaptureCoordinator? = CaptureCoordinator(settings: settings, capturePasteboard: board)
        weak var reference: CaptureCoordinator?
        reference = owner
        let entry = try XCTUnwrap(owner?.rememberScreenshot(try shot(), dragFileStore: store))
        let card = try XCTUnwrap(owner?.presentQuickAccess(entry))
        defer { card.close() }
        owner = nil
        XCTAssertNil(reference)
        card.onCopy?()
        XCTAssertNil(card.delivery.active)
    }

    func testDraggingDuringClipboardPreparationBorrowsTheSingleExport() async throws {
        try await dragDuringClipboardPreparation(.borrow)
    }

    func testCancellingAPendingDragLeavesTheInitialClipboardWriterRunning() async throws {
        try await dragDuringClipboardPreparation(.cancel)
    }

    func testClosingWhileWaitingForTheFirstFileLeavesTheClipboardWriterRunning() async throws {
        try await dragDuringClipboardPreparation(.close)
    }

    func testFailedInitialClipboardExportLetsAPendingDragRetryPrivately() async throws {
        let temporary = try await dragDuringClipboardPreparation(.retry)
        await assertRemoved(try XCTUnwrap(temporary))
    }

    func testReopenedCardWaitsForTheOriginalClipboardPathBeforeDragging() async throws {
        try await dragDuringClipboardPreparation(.reopen)
    }

    private enum InitialDrag { case borrow, cancel, close, retry, reopen }

    @discardableResult
    private func dragDuringClipboardPreparation(_ action: InitialDrag) async throws -> URL? {
        let cancel = action == .cancel || action == .close
        let failFirst = action == .retry
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .filePath
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let encodes = OSAllocatedUnfairLock(initialState: 0)
        let pending = QuickAccessDragFileStore(directory: store.directory) { image in
            XCTAssertFalse(Thread.isMainThread)
            let count = encodes.withLock { value in
                value += 1
                return value
            }
            if count == 1 {
                gate.pause()
                if failFirst { return nil }
            }
            return ImageUtilities.pngData(from: image)
        }
        let id = UUID()
        let result = action == .borrow ? try shot(width: 3840, height: 2160) : try shot()
        let delivery = capture.deliverCaptureResultAsync(
            result, action: .default, captureID: id, dragFileStore: pending
        )
        await fulfillment(of: [gate.entered], timeout: 3)
        if action == .reopen {
            let first = try XCTUnwrap(capture.quickAccessWindows.first)
            first.requestClose()
            capture.restoreScreenshot(id)
            XCTAssertFalse(capture.quickAccessWindows.first === first)
        }
        let card = try XCTUnwrap(capture.quickAccessWindows.first)
        let source = try dragSource(card)
        XCTAssertNil(source.readyFileURLProvider())
        let started = expectation(description: "Drag requested a file while the clipboard encoder was blocked")
        let cancelled = cancel ? expectation(description: "Drag stopped waiting before the clipboard was ready") : nil
        let task = Task { @MainActor in
            started.fulfill()
            let file = await source.asyncFileURLProvider()
            cancelled?.fulfill()
            return file
        }
        await fulfillment(of: [started], timeout: 3)
        if let cancelled {
            if action == .close { card.requestClose() } else { task.cancel() }
            await fulfillment(of: [cancelled], timeout: 3)
        }
        gate.resume.signal()
        await delivery.value
        let dragged = await task.value
        XCTAssertEqual(encodes.withLock { $0 }, failFirst ? 2 : 1)
        let path = board.string(forType: .string)
        if failFirst {
            XCTAssertNil(path)
            XCTAssertNil(pending.cachedFileURL(for: id, output: settings.screenshotOutputOptions))
            let file = try XCTUnwrap(dragged)
            XCTAssertEqual(ImageFileReader.image(at: file)?.width, result.image.width)
            source.onDragStarted(file)
            source.onDragEnded(false)
            card.requestClose()
            return file
        }
        let borrowed = try XCTUnwrap(pending.cachedFileURL(for: id, output: settings.screenshotOutputOptions))
        XCTAssertEqual(path, borrowed.path)
        XCTAssertEqual(dragged, cancel ? nil : borrowed)
        XCTAssertEqual(source.readyFileURLProvider(), borrowed)
        let files = try FileManager.default.contentsOfDirectory(atPath: pending.directory.path)
        XCTAssertEqual(files, [borrowed.lastPathComponent])
        if !card.isClosing { card.requestClose() }
        XCTAssertEqual(ImageFileReader.image(at: borrowed)?.width, result.image.width)
        return nil
    }

    func testEarlyDragUsesOnlyAMatchingInitialDelivery() async throws {
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.screenshotShowPreview = true
        for autoSave in [false, true] {
            for changeFormat in [false, true] {
                settings.screenshotAutoSave = autoSave
                settings.screenshotOutputFormat = .png
                let gate = ScreenshotEncodingGate()
                defer { gate.resume.signal() }
                let encodes = OSAllocatedUnfairLock(initialState: 0)
                let store = QuickAccessDragFileStore(directory: directory.appendingPathComponent(UUID().uuidString)) { image in
                    encodes.withLock { $0 += 1 }
                    return ImageEncoders.default.encode(
                        image, format: changeFormat ? .jpeg : .png, quality: 0.85, pixelScale: 1
                    )
                }
                let id = UUID()
                let delivery = capture.deliverCaptureResultAsync(
                    try shot(), action: .default, captureID: id, dragFileStore: store,
                    prepareDelivery: { result, exportID, config in
                        gate.pause()
                        return CaptureCoordinator.prepareDeliveryPayload(
                            for: result, captureID: exportID, config: config, dragFileStore: store
                        )
                    }
                )
                // The pending capture has already frozen its PNG settings. The
                // newly presented card may use a different output for dragging.
                if changeFormat { settings.screenshotOutputFormat = .jpeg }
                await fulfillment(of: [gate.entered], timeout: 3)
                let card = try XCTUnwrap(capture.quickAccessWindows.first { $0.historyID == id })
                let source = try dragSource(card)
                let proceed = expectation(description: "An unrelated drag must not wait for the pending PNG")
                let task = Task { @MainActor in
                    if !changeFormat { proceed.fulfill() }
                    let url = await source.asyncFileURLProvider()
                    if changeFormat { proceed.fulfill() }
                    return url
                }
                await fulfillment(of: [proceed], timeout: 3)
                gate.resume.signal()
                await delivery.value
                let url = await task.value
                let file = try XCTUnwrap(url)
                XCTAssertEqual(encodes.withLock { $0 }, changeFormat ? 1 : 0)
                XCTAssertEqual(try imageType(at: file), changeFormat ? "public.jpeg" : "public.png")
                if !changeFormat {
                    XCTAssertEqual(try Data(contentsOf: file), board.data(forType: .png))
                    if autoSave { XCTAssertEqual(file, card.preferredFileURL) }
                }
                card.requestClose()
            }
        }
    }

    func testCardBorrowsItsClipboardFileWithoutOwningIt() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .filePath
        let store = self.store
        let id = UUID()
        let result = try shot()
        await capture.deliverCaptureResultAsync(
            result, action: .default, captureID: id, dragFileStore: store
        ).value
        let url = try XCTUnwrap(store.cachedFileURL(for: id, output: settings.screenshotOutputOptions))
        weak var closedCard: QuickAccessWindow?
        func cancelDragAndClose() async throws {
            let card = try XCTUnwrap(capture.quickAccessWindows.last)
            closedCard = card
            let source = try dragSource(card)
            XCTAssertEqual(source.readyFileURLProvider(), url)
            let borrowed = await source.asyncFileURLProvider()
            XCTAssertEqual(borrowed, url)
            source.onDragStarted(url)
            source.onDragEnded(false)
            card.requestClose()
        }
        try await cancelDragAndClose()
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in closedCard == nil }, object: nil)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertEqual(board.string(forType: .string), url.path)
        XCTAssertEqual(store.cachedFileURL(for: id, output: settings.screenshotOutputOptions), url)
        XCTAssertEqual(ImageFileReader.image(at: url)?.width, result.image.width)
    }

    func testDroppingALateClipboardFileRemovesTheEarlierCancelledDrag() async throws {
        settings.quickAccessCloseAfterDrag = true
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        weak var closed: QuickAccessWindow?
        func dragTwice() async throws -> (URL, URL) {
            let card = capture.presentQuickAccess(entry)
            closed = card
            let source = try dragSource(card)
            let resolved = await source.asyncFileURLProvider()
            let temporary = try XCTUnwrap(resolved)
            source.onDragStarted(temporary)
            source.onDragEnded(false)
            let clipboard = try await store.prepareFileURL(
                for: entry.result.image, id: entry.exportID, output: settings.screenshotOutputOptions,
                pixelScale: entry.result.pixelScale
            )
            XCTAssertNotEqual(temporary, clipboard)
            XCTAssertTrue(ScreenshotClipboard.writeFilePath(clipboard, to: board))
            XCTAssertEqual(source.readyFileURLProvider(), clipboard)
            source.onDragStarted(clipboard)
            source.onDragEnded(true)
            return (temporary, clipboard)
        }
        let (temporary, clipboard) = try await dragTwice()
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in closed == nil }, object: nil)
        await fulfillment(of: [released], timeout: 3)
        await assertRemoved(temporary)
        XCTAssertEqual(board.string(forType: .string), clipboard.path)
        XCTAssertEqual(ImageFileReader.image(at: clipboard)?.width, entry.result.image.width)
    }

    func testClosingDuringADragPreservesTheFileUntilTheDrop() async throws {
        try await checkClosingDuringDrag(dropped: true, evict: false)
    }

    func testCancellingASecondDragPreservesOnlyTheFileAlreadyDropped() async throws {
        settings.quickAccessCloseAfterDrag = false
        for replace in [false, true] {
            weak var closed: QuickAccessWindow?
            func dragTwice() async throws -> (URL, URL) {
                let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
                closed = card
                let source = try dragSource(card)
                let first = await source.asyncFileURLProvider()
                let dropped = try XCTUnwrap(first)
                source.onDragStarted(dropped)
                source.onDragEnded(true)
                if replace { try Data([42]).write(to: dropped, options: .atomic) }
                let second = await source.asyncFileURLProvider()
                let cancelled = try XCTUnwrap(second)
                source.onDragStarted(cancelled)
                source.onDragEnded(false)
                card.requestClose()
                return (dropped, cancelled)
            }
            let (dropped, cancelled) = try await dragTwice()
            let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in closed == nil }, object: nil)
            await fulfillment(of: [released], timeout: 3)
            if replace {
                XCTAssertNotEqual(dropped, cancelled)
                await assertRemoved(cancelled)
                XCTAssertEqual(try Data(contentsOf: dropped), Data([42]))
            } else {
                XCTAssertEqual(dropped, cancelled)
                XCTAssertNotNil(ImageFileReader.image(at: dropped))
            }
        }
    }

    func testEvictingDuringADragRemovesTheFileOnlyAfterCancellation() async throws {
        try await checkClosingDuringDrag(dropped: false, evict: true)
    }

    private func checkClosingDuringDrag(dropped: Bool, evict: Bool) async throws {
        weak var closed: QuickAccessWindow?
        func start() async throws -> (DragSourceNSView, URL) {
            let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
            closed = card
            let source = try dragSource(card)
            let file = await source.asyncFileURLProvider()
            let url = try XCTUnwrap(file)
            source.onDragStarted(url)
            if evict {
                for _ in 0..<5 {
                    capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
                }
            } else {
                capture.closeAllQuickAccess()
            }
            XCTAssertTrue(card.isClosing)
            return (source, url)
        }
        // The drag session keeps its source alive independently of the window.
        let (source, url) = try await start()
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in closed == nil }, object: nil)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path))
        source.onDragEnded(dropped)
        if dropped {
            XCTAssertNotNil(ImageFileReader.image(at: url))
        } else {
            await assertRemoved(url)
        }
    }

    private func assertRemoved(_ url: URL) async {
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !FileManager.default.fileExists(atPath: url.path) }, object: nil
        )
        await fulfillment(of: [removed], timeout: 3)
    }

    func testCardDoesNotBorrowAReplacedFileOrAnEarlierExport() async throws {
        let result = try shot()
        let entry = capture.rememberScreenshot(result, dragFileStore: store)
        let original = try await store.prepareFileURL(
            for: result.image, id: entry.exportID, output: settings.screenshotOutputOptions,
            pixelScale: result.pixelScale
        )
        let revision = ScreenshotHistory.Entry(
            id: entry.id, result: result, thumbnail: entry.thumbnail, pasteboard: board,
            dragFileStore: store, exportID: UUID()
        )
        let revisedCard = capture.presentQuickAccess(revision)
        XCTAssertNil(try dragSource(revisedCard).readyFileURLProvider())
        revisedCard.requestClose()

        let card = capture.presentQuickAccess(entry)
        let source = try dragSource(card)
        XCTAssertEqual(source.readyFileURLProvider(), original)
        let externalData = try XCTUnwrap(ImageUtilities.pngData(from: shot(width: 43).image))
        try externalData.write(to: original, options: .atomic)
        XCTAssertNil(source.readyFileURLProvider())
        let resolved = await source.asyncFileURLProvider()
        let regenerated = try XCTUnwrap(resolved)
        XCTAssertNotEqual(regenerated, original)
        XCTAssertEqual(ImageFileReader.image(at: regenerated)?.width, result.image.width)
        card.requestClose()
        XCTAssertEqual(try Data(contentsOf: original), externalData)
    }

    private func preparePNGDelivery(
        _ result: CaptureResult, id: UUID, autoSave: Bool, clipboard: ScreenshotClipboardContent
    ) async -> CaptureCoordinator.PreparedDeliveryPayload {
        let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
            autoSave: autoSave, clipboardContent: clipboard, clipboardFormat: .png,
            outputOptions: settings.screenshotOutputOptions, exportDirectory: directory, filenameTemplate: "Shot"
        )
        let store = self.store
        return await Task.detached {
            CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: id, config: config, dragFileStore: store)
        }.value
    }

    func testManualImageCopyReusesTheSameSavedPNGAtCaptureScale() async throws {
        let result = CaptureResult(image: try shot().image, mode: .area, captureRect: .zero, pixelScale: 2)
        let id = UUID()
        let first = await preparePNGDelivery(result, id: id, autoSave: true, clipboard: .image)
        let file = try XCTUnwrap(first.savedFile)
        let url = try XCTUnwrap(file.currentURL)
        let entry = capture.rememberScreenshot(result, id: id, savedFile: file, dragFileStore: store)
        try await assertImageCopy(entry, encodes: 0)
        XCTAssertEqual(try Data(contentsOf: url), ImageUtilities.pngData(from: result.image, pixelScale: 2))
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2)
    }

    func testImageCopyReusesThePNGFromAnEarlierFilePathCopyUntilReplaced() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let path = await preparePNGDelivery(entry.result, id: entry.exportID, autoSave: false, clipboard: .filePath)
        guard case .file(let file) = path.clipboardPayload else { return XCTFail("Missing file path") }
        XCTAssertNil(path.savedFile)
        let url = try XCTUnwrap(file.currentURL)
        XCTAssertTrue(ScreenshotClipboard.writeFilePath(url, to: board))
        try await assertImageCopy(entry, encodes: 0)
        await copyFromCard(capture.presentQuickAccess(entry), expected: try Data(contentsOf: url))
        try Data([42]).write(to: url, options: .atomic)
        try await assertImageCopy(entry, encodes: 1)
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
    }

    func testImageCopyRejectsSameSizeInPlaceEditsWithTheOriginalTimestamp() async throws {
        for profile in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let (result, replacement) = try equalSizePNGs(profile: profile)
            for autoSave in [true, false] {
                let id = UUID()
                let delivery = await preparePNGDelivery(result, id: id, autoSave: autoSave, clipboard: .filePath)
                guard case .file(let written) = delivery.clipboardPayload else { return XCTFail("Missing output") }
                let url = try XCTUnwrap(written.currentURL)
                let entry = capture.rememberScreenshot(result, id: id, savedFile: delivery.savedFile, dragFileStore: store)
                try await assertImageCopy(entry, encodes: 0)
                let original = try Data(contentsOf: url)
                XCTAssertEqual(original.count, replacement.count)
                XCTAssertNotEqual(original, replacement)
                try Self.rewritePreservingModificationTime(url, with: replacement)
                XCTAssertNil(written.currentURL)
                XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), result.pixelScale)
                try await assertImageCopy(entry, encodes: 1)
                let card = capture.presentQuickAccess(entry)
                let source = try dragSource(card)
                XCTAssertNil(source.readyFileURLProvider())
                let regenerated = await source.asyncFileURLProvider()
                let dragURL = try XCTUnwrap(regenerated)
                XCTAssertNotEqual(dragURL, url)
                XCTAssertEqual(try Data(contentsOf: dragURL), original)
                XCTAssertEqual(source.readyFileURLProvider(), dragURL)
                card.requestClose()
                XCTAssertEqual(try Data(contentsOf: url), replacement)
            }
        }
    }

    private nonisolated static func rewritePreservingModificationTime(_ url: URL, with data: Data) throws {
        let before = try XCTUnwrap(DeliveryFileIdentity.of(url))
        XCTAssertEqual(before.fileSize, Int64(data.count))
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: data)
        XCTAssertEqual(futimens(handle.fileDescriptor, [info.st_atimespec, info.st_mtimespec]), 0)
        try handle.close()
        XCTAssertEqual(DeliveryFileIdentity.of(url), before)
    }

    func testRewrittenFileIsNeverPublishedAsTheOriginalCapture() async throws {
        settings.screenshotClipboardContent = .filePath
        settings.screenshotShowPreview = true
        let (result, replacement) = try equalSizePNGs(profile: CGColorSpace.displayP3)
        let original = try XCTUnwrap(ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale))
        let store = self.store
        for autoSave in [true, false] {
            settings.screenshotAutoSave = autoSave
            let id = UUID()
            let name = autoSave ? "Saved" : "Temporary"
            settings.screenshotFilenameTemplate = name
            let target = (autoSave ? directory : store.directory).appendingPathComponent(name + ".png")
            await capture.deliverCaptureResultAsync(
                result, action: .default, captureID: id, dragFileStore: store,
                prepareDelivery: { result, exportID, config in
                    let payload = CaptureCoordinator.prepareDeliveryPayload(
                        for: result, captureID: exportID, config: config, dragFileStore: store
                    )
                    guard case .file(let file) = payload.clipboardPayload else {
                        XCTFail("Expected a prepared file")
                        return payload
                    }
                    XCTAssertEqual(file.currentURL, target)
                    XCTAssertEqual(try? Data(contentsOf: target), original)
                    do {
                        try Self.rewritePreservingModificationTime(target, with: replacement)
                    } catch {
                        XCTFail(error.localizedDescription)
                    }
                    return payload
                }
            ).value
            let path = try XCTUnwrap(board.string(forType: .string))
            XCTAssertNotEqual(path, target.path)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), original)
            let card = try XCTUnwrap(capture.quickAccessWindows.first { $0.historyID == id })
            XCTAssertNil(card.savedFile)
            XCTAssertNil(capture.screenshotHistory[id]?.savedFile)
            XCTAssertEqual(card.delivery.failed, autoSave ? .save : nil)
            XCTAssertEqual(card.isProtectedFromEviction, autoSave)
            XCTAssertEqual(try dragSource(card).readyFileURLProvider()?.path, path)
            card.requestClose()
            XCTAssertEqual(try Data(contentsOf: target), replacement)
        }
    }

    private func equalSizePNGs(profile: CFString) throws -> (CaptureResult, Data) {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: profile)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        var samples: [Int: (CGImage, Data)] = [:]
        var match: (CaptureResult, Data)?
        for red in 0..<32 {
            context.setFillColor(red: CGFloat(red) / 32, green: 0.5, blue: 0.75, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            let image = try XCTUnwrap(context.makeImage())
            let data = try XCTUnwrap(ImageUtilities.pngData(from: image, pixelScale: 2))
            if let (other, original) = samples[data.count], original != data {
                match = (CaptureResult(image: other, mode: .area, captureRect: .zero, pixelScale: 2), data)
                break
            }
            samples[data.count] = (image, data)
        }
        return try XCTUnwrap(match, "The PNG encoder did not produce two equal-length samples")
    }

    func testSaveOnlyReopensAtTheOriginalScaleWithoutEncodingAnotherPNG() async throws {
        settings.screenshotShowPreview = false
        let cases: [(ScreenshotOutputFormat, CGFloat)] = [(.png, 1), (.png, 2), (.jpeg, 2)]
        for (format, scale) in cases {
            settings.screenshotOutputFormat = format
            let change = board.changeCount
            let id = UUID()
            let result = CaptureResult(image: try shot().image, mode: .area, captureRect: .zero, pixelScale: scale)
            await capture.deliverCaptureResultAsync(result, action: .save, captureID: id, dragFileStore: store).value
            XCTAssertEqual(board.changeCount, change)
            XCTAssertFalse(capture.quickAccessWindows.contains { $0.historyID == id })
            let entry = try XCTUnwrap(capture.screenshotHistory[id])
            let file = try XCTUnwrap(entry.preferredFileURL)
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: file), scale, format.rawValue)
            capture.restoreScreenshot(id)
            let card = try XCTUnwrap(capture.quickAccessWindows.first { $0.historyID == id })
            XCTAssertEqual(card.savedFile, entry.savedFile)
            let restored = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>).rootView
            XCTAssertTrue(restored.captureImage === entry.result.image)
            XCTAssertEqual(restored.exportID, entry.exportID)
            try await assertImageCopy(entry, encodes: format == .png ? 0 : 1)
            let original = try XCTUnwrap(ImageUtilities.pngData(from: entry.result.image, pixelScale: scale))
            if format == .png { XCTAssertEqual(try Data(contentsOf: file), original) }
            await copyFromCard(card, expected: original)
            Self.replace(file)
            try await assertImageCopy(entry, encodes: 1)
            XCTAssertEqual(try Data(contentsOf: file), Data([42]))
        }
    }

    func testCardSavesItsPreparedRetinaPNGWithoutReadingTheChangedPasteboard() async throws {
        try await savePreparedPNG(retry: false)
    }

    func testRetrySavesItsPreparedRetinaPNGWithoutReadingTheChangedPasteboard() async throws {
        try await savePreparedPNG(retry: true)
    }

    func testCardEncodesJPEGWhenTheOutputChangesAfterPreparingPNG() async throws {
        try await savePreparedPNG(retry: false, output: .jpeg)
        try await savePreparedPNG(retry: true, output: .jpeg)
    }

    func testPreparedSaveCannotAttachToANewerExportOfTheSameCapture() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let id = UUID()
        await capture.deliverCaptureResultAsync(try shot(), action: .default, captureID: id, dragFileStore: store).value
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        let png = try XCTUnwrap(card.preparedPNG)
        card.onSave?()
        let newer = capture.rememberScreenshot(try shot(width: 17), id: id, dragFileStore: store, exportID: UUID())
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(card.preferredFileURL)), png)
        XCTAssertEqual(capture.screenshotHistory[id]?.exportID, newer.exportID)
        XCTAssertNil(capture.screenshotHistory[id]?.savedFile)
        XCTAssertNil(card.preparedPNG)
    }

    private func taggedPNG(_ result: CaptureResult) throws -> Data {
        let dpi = ImagePixelScale.standardDPI * result.pixelScale
        // A valid PNG with an ancillary tag distinguishes byte reuse from encoding the same pixels twice.
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "prepared"]
        ]
        CGImageDestinationAddImage(destination, result.image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let png = data as Data
        XCTAssertNotEqual(png, ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale))
        return png
    }

    func testCopyMenuReusesThePendingClipboardPNG() async throws {
        try await copyWhilePreparingPNG(.menu)
    }

    func testImageCopyWaitsForPNGDespiteJPEGFilePreference() async throws {
        settings.screenshotOutputFormat = .jpeg
        try await copyWhilePreparingPNG(.menu)
    }

    func testEarlyCopyCannotSupersedeALaterCopyOrAnExternalWrite() async throws {
        try await copyWhilePreparingPNG(.newer)
        try await copyWhilePreparingPNG(.external)
    }

    func testClosingTheCardDoesNotCancelAnAcceptedCopy() async throws {
        try await copyWhilePreparingPNG(.close)
    }

    private enum EarlyCopy { case menu, newer, external, close }

    private func copyWhilePreparingPNG(_ action: EarlyCopy) async throws {
        settings.screenshotShowPreview = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let result = try shot()
        let png = try taggedPNG(result)
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let delivery = deliver(result, taggedPNG: png, store: store, gate: gate)
        await fulfillment(of: [gate.entered], timeout: 3)
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertNil(card.preparedPNG)
        let menu = try XCTUnwrap(card.contentView?.menu)
        card.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Copy")))
        XCTAssertTrue(item.isEnabled)
        let change = board.changeCount
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(card.delivery.active, .copy)
        XCTAssertTrue(card.isAutoDismissHeld)
        card.requestClose()
        XCTAssertFalse(card.isClosing)
        switch action {
        case .menu:
            settings.screenshotClipboardFormat = .jpeg
        case .newer:
            await capture.copyRenderedImageAsync(try shot(width: 24).image).value
        case .external:
            board.clearContents()
            XCTAssertTrue(board.setString("external", forType: .string))
        case .close:
            capture.dismissQuickAccessWindow(card)
            await waitForImageCopy(since: change, type: .png)
            XCTAssertEqual(board.data(forType: .png), ImageUtilities.pngData(from: result.image))
        }
        let latest = board.changeCount
        gate.resume.signal()
        await delivery.value
        if action == .close {
            XCTAssertEqual(board.changeCount, latest)
            XCTAssertNil(card.preparedPNG)
            return
        }
        await waitForDelivery(card)
        if action == .newer || action == .external {
            XCTAssertEqual(board.changeCount, latest)
            if action == .external {
                XCTAssertEqual(board.string(forType: .string), "external")
            } else {
                XCTAssertEqual(board.data(forType: .png), ImageUtilities.pngData(from: try shot(width: 24).image))
            }
            XCTAssertEqual(card.delivery.failed, .copy)
            XCTAssertTrue(card.isProtectedFromEviction)
            card.delivery.retry(copy: { card.onCopy?() }, save: { XCTFail("Wrong retry action") }, saveAs: nil)
            await waitForDelivery(card)
        }
        XCTAssertEqual(card.delivery.succeeded, .copy)
        XCTAssertEqual(board.data(forType: .png), png)
    }

    private func waitForImageCopy(since change: Int, type: NSPasteboard.PasteboardType) async {
        let board = board
        let copied = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in board.changeCount != change && board.data(forType: type) != nil },
            object: nil
        )
        await fulfillment(of: [copied], timeout: 3)
    }

    private func pressPreviewKey(_ character: String, code: UInt16) throws {
        let preview = try XCTUnwrap(capture.quickAccessPreviewWindowForTesting)
        let window = try XCTUnwrap(preview.floatingControllerForTesting?.contentWindowForTesting)
        window.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: false, keyCode: code
        )))
    }

    func testEnlargedHistoryPreviewReusesTheRegisteredSubtitlePNG() async throws {
        try await checkSubtitlePreview(.original)
    }

    func testEnlargedPreviewLendsTheFileCreatedByItsSaveToTheNextCopy() async throws {
        settings.screenshotClipboardContent = .filePath
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let card = capture.presentQuickAccess(entry)
        XCTAssertNil(card.preferredFileURL)
        card.onPreview?()
        defer { capture.quickAccessPreviewWindowForTesting?.close() }
        try pressPreviewKey("s", code: 1)
        let deadline = ContinuousClock.now + .seconds(3)
        while capture.screenshotHistory[entry.id]?.preferredFileURL == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let file = try XCTUnwrap(capture.screenshotHistory[entry.id]?.preferredFileURL)
        XCTAssertEqual(card.preferredFileURL, file)
        let change = board.changeCount
        try pressPreviewKey("c", code: 8)
        await waitForImageCopy(since: change, type: .string)
        XCTAssertEqual(board.string(forType: .string), file.path)
        Self.replace(file)
        XCTAssertNil(card.preferredFileURL)
    }

    func testEnlargedPreviewRejectsWrongScaleChangedFormatAndReplacedFiles() async throws {
        for action in [PreviewCopy.retina, .jpeg, .replaced] {
            try await checkSubtitlePreview(action)
        }
    }

    private enum PreviewCopy { case original, retina, jpeg, replaced }

    private func checkSubtitlePreview(_ action: PreviewCopy) async throws {
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = action == .jpeg ? .jpeg : .png
        let result = CaptureResult(image: try shot().image, mode: .subtitles, captureRect: .zero, pixelScale: 1)
        let png = try taggedPNG(result)
        let exportID = UUID()
        let file = try ScreenshotFileDestination(suggested: directory.appendingPathComponent("Subtitle.png")).write(png)
        let store = store
        await Task.detached {
            store.recordSavedPNG(file, data: png, for: result.image, id: exportID, pixelScale: 1)
        }.value
        let restored = CaptureResult(
            image: result.image, mode: .subtitles, captureRect: .zero, pixelScale: action == .retina ? 2 : 1
        )
        let entry = capture.rememberScreenshot(restored, savedFile: file, dragFileStore: store, exportID: exportID)
        capture.restoreScreenshot(entry.id)
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertNil(card.preparedPNG)
        card.onPreview?()
        defer { capture.quickAccessPreviewWindowForTesting?.close() }
        card.requestClose()
        let original = try XCTUnwrap(file.currentURL)
        if action == .replaced { Self.replace(original) }
        let change = board.changeCount
        let type = ScreenshotClipboard.pasteboardType(for: settings.screenshotClipboardFormat)
        try pressPreviewKey("c", code: 8)
        await waitForImageCopy(since: change, type: type)
        let copied = try XCTUnwrap(board.data(forType: type))
        switch action {
        case .original:
            XCTAssertEqual(copied, png)
            let saved = directory.appendingPathComponent("Shot.png")
            try pressPreviewKey("s", code: 1)
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: saved.path) }, object: nil
            )
            await fulfillment(of: [ready], timeout: 3)
            XCTAssertEqual(try Data(contentsOf: saved), png)
        case .jpeg:
            XCTAssertTrue(copied.starts(with: [0xff, 0xd8]))
        case .retina, .replaced:
            XCTAssertEqual(copied, ImageUtilities.pngData(from: restored.image, pixelScale: restored.pixelScale))
        }
        XCTAssertEqual(try Data(contentsOf: original), action == .replaced ? Data([42]) : png)
    }

    func testFailedSaveKeepsTheLatestPNGForRetryEvenWithATIFFClipboard() async throws {
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .tiff
        settings.screenshotShowPreview = true
        let blocked = directory.appendingPathComponent("blocked")
        try Data([1]).write(to: blocked)
        let store = store
        for automatic in [false, true] {
            settings.screenshotAutoSave = automatic
            settings.setExportLocation(blocked)
            let result = try shot()
            let png = try taggedPNG(result)
            let id = UUID()
            await capture.deliverCaptureResultAsync(
                result, action: .default, captureID: id, dragFileStore: store,
                prepareDelivery: { result, exportID, config in
                    CaptureCoordinator.prepareDeliveryPayload(
                        for: result, captureID: exportID, config: config, dragFileStore: store,
                        encodeOutput: { _, _, _ in png }
                    )
                }
            ).value
            let card = try XCTUnwrap(capture.quickAccessWindows.last)
            if !automatic {
                XCTAssertNil(card.preparedPNG)
                card.onSave?()
                await waitForDelivery(card)
            }
            XCTAssertEqual(card.delivery.failed, .save)
            XCTAssertNotNil(board.data(forType: .tiff))
            let retained = try XCTUnwrap(card.preparedPNG)
            if automatic { XCTAssertEqual(retained, png) }
            let change = board.changeCount
            settings.setExportLocation(directory)
            card.delivery.retry(copy: { XCTFail("Wrong retry action") }, save: { card.onSave?() }, saveAs: nil)
            await waitForDelivery(card)
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(board.changeCount, change)
            let file = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
            XCTAssertEqual(try Data(contentsOf: file), retained)
            XCTAssertNil(card.preparedPNG)
        }
    }

    func testCancelledDragLendsOnlyVerifiedBytesToSaveAndCopy() async throws {
        for action in [AfterDrag.save, .replaced, .path] {
            let temp = try await deliverAfterCancelledDrag(action)
            if action == .replaced {
                XCTAssertEqual(try Data(contentsOf: temp), Data([42]))
            } else {
                await assertRemoved(temp)
            }
            if action == .path {
                let clipboard = URL(fileURLWithPath: try XCTUnwrap(board.string(forType: .string)))
                XCTAssertNotEqual(clipboard, temp)
                XCTAssertTrue(FileManager.default.fileExists(atPath: clipboard.path))
            }
        }
    }

    private enum AfterDrag { case save, replaced, path }

    private func deliverAfterCancelledDrag(_ action: AfterDrag) async throws -> URL {
        settings.screenshotClipboardContent = action == .path ? .filePath : .image
        let result = try shot()
        let png = try taggedPNG(result)
        let encodes = OSAllocatedUnfairLock(initialState: 0)
        let pending = QuickAccessDragFileStore(directory: store.directory) { _ in
            encodes.withLock { $0 += 1 }
            return png
        }
        let entry = capture.rememberScreenshot(result, dragFileStore: pending)
        let card = capture.presentQuickAccess(entry)
        let source = try dragSource(card)
        let ready = await source.asyncFileURLProvider()
        let temp = try XCTUnwrap(ready)
        source.onDragStarted(temp)
        source.onDragEnded(false)
        XCTAssertEqual(try Data(contentsOf: temp), png)
        if action == .replaced { Self.replace(temp) }
        if action == .path { card.onCopy?() } else { card.onSave?() }
        await waitForDelivery(card)
        let file: URL
        if action == .path {
            file = URL(fileURLWithPath: try XCTUnwrap(board.string(forType: .string)))
        } else {
            file = try XCTUnwrap(capture.screenshotHistory[entry.id]?.preferredFileURL)
        }
        let expected = action == .replaced ? ImageUtilities.pngData(from: result.image) : png
        XCTAssertEqual(try Data(contentsOf: file), expected)
        XCTAssertEqual(encodes.withLock { $0 }, 1)
        return temp
    }

    func testSavingAfterManualPathCopyUsesTheSamePNGAtANewDestination() async throws {
        settings.screenshotClipboardContent = .filePath
        let result = CaptureResult(
            image: try shot(width: 3840, height: 2160).image, mode: .area, captureRect: .zero, pixelScale: 2
        )
        let png = try taggedPNG(result)
        let encodes = OSAllocatedUnfairLock(initialState: 0)
        let store = QuickAccessDragFileStore(directory: self.store.directory) { _ in
            encodes.withLock { $0 += 1 }
            return png
        }
        let entry = capture.rememberScreenshot(result, dragFileStore: store)
        let first = capture.presentQuickAccess(entry)
        first.onCopy?()
        await waitForDelivery(first)
        XCTAssertEqual(first.delivery.succeeded, .copy)
        let temporary = URL(fileURLWithPath: try XCTUnwrap(board.string(forType: .string)))
        XCTAssertEqual(try Data(contentsOf: temporary), png)
        capture.restoreScreenshot(entry.id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertNil(reopened.preparedPNG)
        XCTAssertNil(reopened.savedFile)
        reopened.onSave?()
        await waitForDelivery(reopened)
        XCTAssertEqual(reopened.delivery.succeeded, .save)
        let saved = try XCTUnwrap(reopened.preferredFileURL)
        XCTAssertNotEqual(saved, temporary)
        XCTAssertEqual(encodes.withLock { $0 }, 1)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: saved), 2)
        XCTAssertEqual(board.string(forType: .string), saved.path)
        XCTAssertEqual(try Data(contentsOf: saved), png)
        XCTAssertEqual(try Data(contentsOf: temporary), png)
    }

    func testSaveMenuReusesTheInitialClipboardImageWhileItIsBeingPrepared() async throws {
        try await saveDuringInitialOutput(.image)
    }

    func testCancellingADragDoesNotCancelAnEarlySaveOfTheSamePath() async throws {
        try await saveDuringInitialOutput(.path)
    }

    func testSaveMenuStaysDisabledWhileAutoSaveIsRunning() async throws {
        try await saveDuringInitialOutput(.automatic)
    }

    func testAnEarlySaveFallsBackWhenTheInitialPNGWriterFails() async throws {
        try await saveDuringInitialOutput(.failed)
    }

    func testSavingJPEGDoesNotWaitForAnUnrelatedPNG() async throws {
        try await saveDuringInitialOutput(.jpeg)
    }

    func testClosingTheCardStopsWaitingWithoutCancellingAnExplicitSave() async throws {
        try await saveDuringInitialOutput(.close)
    }

    func testSaveWaiterReceivesThePNGAfterANewerCardAppears() async throws {
        try await saveDuringInitialOutput(.newer)
    }

    func testReopenedCardWaitsForTheOriginalClipboardPathBeforeSaving() async throws {
        try await saveDuringInitialOutput(.reopen)
    }

    private enum EarlySave { case image, path, automatic, failed, jpeg, close, newer, reopen }

    private func saveDuringInitialOutput(_ action: EarlySave) async throws {
        settings.screenshotAutoSave = action == .automatic
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = action == .image || action == .newer ? .image : .filePath
        settings.screenshotClipboardFormat = .png
        let id = UUID()
        let result = try shot()
        let png = try taggedPNG(result)
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let pending = QuickAccessDragFileStore(directory: store.directory) { _ in action == .failed ? nil : png }
        let delivery = deliver(result, id: id, taggedPNG: png, store: pending, gate: gate)
        await fulfillment(of: [gate.entered], timeout: 3)
        if action == .reopen {
            let first = try XCTUnwrap(capture.quickAccessWindows.last)
            first.requestClose()
            capture.restoreScreenshot(id)
            XCTAssertFalse(capture.quickAccessWindows.last === first)
        }
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertNil(card.preparedPNG)
        var drag: Task<URL?, Never>?
        if action == .path {
            let source = try dragSource(card)
            let waiting = expectation(description: "Drag requested the same pending path")
            drag = Task { @MainActor in
                waiting.fulfill()
                return await source.asyncFileURLProvider()
            }
            await fulfillment(of: [waiting], timeout: 3)
        }
        if action == .jpeg { settings.screenshotOutputFormat = .jpeg }
        let menu = try XCTUnwrap(card.contentView?.menu)
        card.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Save")))
        XCTAssertEqual(item.isEnabled, action != .automatic)
        if item.isEnabled {
            menu.performActionForItem(at: menu.index(of: item))
            XCTAssertEqual(card.delivery.active, .save)
            card.requestClose()
            XCTAssertFalse(card.isClosing)
        }
        if action == .newer {
            capture.presentQuickAccess(capture.rememberScreenshot(try shot(width: 23), dragFileStore: pending))
        }
        if let drag {
            drag.cancel()
            let cancelled = await drag.value
            XCTAssertNil(cancelled)
            settings.screenshotOutputFormat = .jpeg
            board.clearContents()
            XCTAssertTrue(board.setString("external", forType: .string))
        }
        if action == .jpeg { await waitForDelivery(card) }
        if action == .close {
            capture.dismissQuickAccessWindow(card)
            let saved = directory.appendingPathComponent("Shot.png")
            let published = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: saved.path) }, object: nil
            )
            await fulfillment(of: [published], timeout: 3)
            XCTAssertEqual(try Data(contentsOf: saved), ImageUtilities.pngData(from: result.image))
            gate.resume.signal()
            await delivery.value
            XCTAssertNil(capture.screenshotHistory[id]?.preferredFileURL)
            XCTAssertNil(board.string(forType: .string))
            return
        }
        gate.resume.signal()
        await delivery.value
        await waitForDelivery(card)
        let file = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
        if action == .jpeg {
            XCTAssertEqual(try imageType(at: file), UTType.jpeg.identifier)
        } else {
            let expected = action == .failed ? ImageUtilities.pngData(from: result.image) : png
            XCTAssertEqual(try Data(contentsOf: file), expected)
        }
        switch action {
        case .image, .newer: XCTAssertEqual(board.data(forType: .png), png)
        case .path: XCTAssertEqual(board.string(forType: .string), "external")
        default: XCTAssertEqual(board.string(forType: .string), file.path)
        }
    }

    func testRetryReusesTheTemporaryPathAfterAutoSaveFailure() async throws {
        try await saveFileBackedPNG(retry: true)
    }

    func testRestoredSaveReusesTheKnownPNGWithoutOverwritingIt() async throws {
        try await saveFileBackedPNG(retry: false)
    }

    func testSaveAndRetryRegenerateReplacedPNGsAndRespectJPEG() async throws {
        for retry in [false, true] {
            try await saveFileBackedPNG(retry: retry, replacing: true)
            try await saveFileBackedPNG(retry: retry, output: .jpeg)
        }
    }

    func testSavingAReopenedPNGMustMatchImageScaleAndExport() async throws {
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = false
        settings.screenshotClipboardContent = .filePath
        let (_, id, png) = try await deliverTaggedPNG(blockSave: false)
        let original = try XCTUnwrap(capture.screenshotHistory[id])
        let file = try XCTUnwrap(original.savedFile)
        let scaled = CaptureResult(image: original.result.image, mode: .area, captureRect: .zero, pixelScale: 1)
        let different = CaptureResult(image: try shot().image, mode: .area, captureRect: .zero, pixelScale: 2)
        let cases = [(original.result, UUID()), (scaled, original.exportID), (different, original.exportID)]
        for (result, exportID) in cases {
            let entry = capture.rememberScreenshot(
                result, id: id, savedFile: file, dragFileStore: store, exportID: exportID
            )
            let card = capture.presentQuickAccess(entry)
            card.onSave?()
            await waitForDelivery(card)
            XCTAssertEqual(card.delivery.succeeded, .save)
            let saved = try XCTUnwrap(card.preferredFileURL)
            let expected = ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale)
            XCTAssertEqual(try Data(contentsOf: saved), expected)
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: saved), result.pixelScale)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(file.currentURL)), png)
        }
    }

    private func saveFileBackedPNG(
        retry: Bool, replacing: Bool = false, output: ScreenshotOutputFormat = .png
    ) async throws {
        settings.screenshotOutputFormat = .png
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = retry
        settings.screenshotClipboardContent = .filePath
        let (_, id, png) = try await deliverTaggedPNG(blockSave: retry)
        let original = URL(fileURLWithPath: try XCTUnwrap(board.string(forType: .string)))
        XCTAssertEqual(try Data(contentsOf: original), png)
        let entry = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertEqual(entry.preferredFileURL, retry ? nil : original)
        if !retry { capture.restoreScreenshot(id) }
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertNil(card.preparedPNG)
        let replacement = try XCTUnwrap(ImageUtilities.pngData(from: shot(width: 17).image))
        if replacing { try replacement.write(to: original, options: .atomic) }
        settings.screenshotClipboardContent = .image
        settings.screenshotOutputFormat = output
        let change = board.changeCount
        if retry {
            XCTAssertEqual(card.delivery.failed, .save)
            settings.setExportLocation(directory)
            card.delivery.retry(copy: { XCTFail("Wrong retry action") }, save: { card.onSave?() }, saveAs: nil)
        } else {
            card.onSave?()
        }
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        let saved = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
        XCTAssertNotEqual(saved, original)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: saved), 2)
        if output == .png {
            let expected = replacing ? ImageUtilities.pngData(from: entry.result.image, pixelScale: 2) : png
            XCTAssertEqual(try Data(contentsOf: saved), expected)
        } else {
            XCTAssertEqual(try imageType(at: saved), UTType.jpeg.identifier)
        }
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(try Data(contentsOf: original), replacing ? replacement : png)
    }

    private func deliver(
        _ result: CaptureResult, id: UUID = UUID(), taggedPNG png: Data,
        store: QuickAccessDragFileStore, gate: ScreenshotEncodingGate? = nil
    ) -> Task<Void, Never> {
        capture.deliverCaptureResultAsync(
            result, action: .default, captureID: id, dragFileStore: store,
            prepareDelivery: { result, exportID, config in
                gate?.pause()
                return CaptureCoordinator.prepareDeliveryPayload(
                    for: result, captureID: exportID, config: config, dragFileStore: store,
                    encodeOutput: { _, _, _ in png }, encodeClipboard: { _, _ in
                        PreparedClipboardPayload(data: png, pasteboardType: .png)
                    }
                )
            }
        )
    }

    private func deliverTaggedPNG(blockSave: Bool) async throws -> (CaptureResult, UUID, Data) {
        if blockSave {
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            settings.setExportLocation(blocked)
        }
        let result = CaptureResult(image: try shot().image, mode: .area, captureRect: .zero, pixelScale: 2)
        let png = try taggedPNG(result)
        let id = UUID()
        await deliver(result, id: id, taggedPNG: png, store: store).value
        return (result, id, png)
    }

    private func savePreparedPNG(retry: Bool, output: ScreenshotOutputFormat = .png) async throws {
        settings.screenshotOutputFormat = .png
        settings.screenshotAutoSave = retry
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let (result, id, png) = try await deliverTaggedPNG(blockSave: retry)
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertTrue(capture.screenshotHistory[id]?.result.image === result.image)
        XCTAssertEqual(capture.screenshotHistory[id]?.exportID, id)
        XCTAssertEqual(card.preparedPNG, png)
        XCTAssertEqual(board.data(forType: .png), png)
        settings.screenshotOutputFormat = output
        if retry {
            settings.screenshotClipboardContent = .filePath
            XCTAssertEqual(card.delivery.failed, .save)
            settings.setExportLocation(directory)
            card.delivery.retry(copy: { XCTFail("Wrong retry action") }, save: { card.onSave?() }, saveAs: nil)
        }
        // Replace the clipboard before a normal save or while a path retry is in flight.
        board.clearContents()
        XCTAssertTrue(board.setString("external", forType: .string))
        let change = board.changeCount
        if !retry { card.onSave?() }
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        let file = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: file), 2)
        let saved = try Data(contentsOf: file)
        if output == .png {
            XCTAssertEqual(saved, png)
        } else {
            XCTAssertEqual(try imageType(at: file), UTType.jpeg.identifier)
            XCTAssertEqual(file.pathExtension, "jpeg")
        }
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(board.string(forType: .string), "external")
        XCTAssertNil(card.preparedPNG)
    }

    func testReopenedCardReusesAPNGWrittenByRetry() async throws {
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let card = capture.presentQuickAccess(entry)
        let blocked = directory.appendingPathComponent("blocked")
        try Data([1]).write(to: blocked)
        settings.setExportLocation(blocked)
        card.onSave?()
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failed, .save)
        settings.setExportLocation(directory)
        card.delivery.retry(copy: { XCTFail("Wrong retry action") }, save: { card.onSave?() }, saveAs: nil)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        let saved = try XCTUnwrap(capture.screenshotHistory[entry.id])
        XCTAssertNotNil(saved.preferredFileURL)
        capture.restoreScreenshot(entry.id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertTrue(reopened !== card)
        XCTAssertEqual(reopened.savedFile, saved.savedFile)
        try await assertImageCopy(saved, encodes: 0)
        await copyFromCard(reopened, expected: try Data(contentsOf: XCTUnwrap(saved.preferredFileURL)))
        try FileManager.default.removeItem(at: XCTUnwrap(saved.preferredFileURL))
        try await assertImageCopy(saved, encodes: 1)
    }

    private func copyFromCard(_ card: QuickAccessWindow, expected: Data) async {
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        XCTAssertNil(card.preparedPNG)
        card.onCopy?()
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .copy)
        XCTAssertEqual(board.data(forType: .png), expected)
    }

    private func assertImageCopy(_ entry: ScreenshotHistory.Entry, encodes expected: Int) async throws {
        let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
            autoSave: false, clipboardContent: .image, clipboardFormat: .png,
            outputOptions: settings.screenshotOutputOptions, exportDirectory: directory, filenameTemplate: "Shot"
        )
        let result = entry.result
        let id = entry.exportID
        let file = entry.savedFile
        let store = entry.dragFileStore
        let (payload, count) = await Task.detached {
            var encodes = 0
            let payload = CaptureCoordinator.prepareClipboardPayload(
                for: result, captureID: id, savedFile: file, config: config, dragFileStore: store,
                encodeClipboard: { _, _ in encodes += 1; return nil }
            )
            return (payload, encodes)
        }.value
        guard case .image(let png) = payload else { return XCTFail("Missing image") }
        XCTAssertEqual(count, expected)
        XCTAssertEqual(png.pasteboardType, .png)
        XCTAssertEqual(png.data, ImageUtilities.pngData(from: result.image, pixelScale: result.pixelScale))
    }

    func testPreparedClipboardPNGRespectsDragFormatAndLaterClipboardChanges() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        settings.screenshotOutputFormat = .jpeg
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let result = try shot()
        let id = UUID()
        await capture.deliverCaptureResultAsync(result, action: .default, captureID: id, dragFileStore: store).value
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        let png = try XCTUnwrap(card.preparedPNG)
        XCTAssertEqual(png, board.data(forType: .png))
        let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
            autoSave: false, clipboardContent: .image, clipboardFormat: .png,
            outputOptions: settings.screenshotOutputOptions, exportDirectory: directory, filenameTemplate: "Shot"
        )
        let copy = CaptureCoordinator.prepareClipboardPayload(
            for: result, captureID: id, quickAccessPNG: .init(prepared: png), config: config, dragFileStore: store,
            encodeClipboard: { _, _ in XCTFail("Re-encoded a prepared PNG"); return nil }
        )
        guard case .image(let payload) = copy else { return XCTFail("Missing PNG") }
        XCTAssertEqual(payload.data, png)
        let resolved = try await dragSource(card).asyncFileURLProvider()
        let jpeg = try XCTUnwrap(resolved)
        XCTAssertEqual(jpeg.pathExtension, "jpeg")
        XCTAssertTrue(try Data(contentsOf: jpeg).starts(with: [0xff, 0xd8]))

        settings.screenshotClipboardFormat = .tiff
        card.onCopy?()
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .copy)
        let tiff = try XCTUnwrap(board.data(forType: .tiff))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(tiff as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.tiff.identifier)
        XCTAssertNil(card.preparedPNG)
    }

    func testDelayedDeliveryCannotRepopulateAnOlderCardsPNG() async throws {
        settings.screenshotShowPreview = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let first = capture.deliverCaptureResultAsync(
            try shot(width: 80), action: .default, dragFileStore: store,
            prepareDelivery: { result, id, config in
                gate.pause()
                return CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: id, config: config)
            }
        )
        await fulfillment(of: [gate.entered], timeout: 3)
        let older = try XCTUnwrap(capture.quickAccessWindows.last)
        await capture.deliverCaptureResultAsync(try shot(width: 140), action: .default, dragFileStore: store).value
        let latest = try XCTUnwrap(capture.quickAccessWindows.last)
        XCTAssertFalse(older === latest)
        let data = try XCTUnwrap(latest.preparedPNG)
        gate.resume.signal()
        await first.value
        XCTAssertNil(older.preparedPNG)
        XCTAssertEqual(latest.preparedPNG, data)
        XCTAssertEqual(board.data(forType: .png), data)
    }

    func testManualImageCopyRejectsAnEarlierExportChangedScaleOrReplacedFile() async throws {
        let original = try shot()
        let id = UUID()
        let saved = await preparePNGDelivery(original, id: id, autoSave: true, clipboard: .image)
        let file = try XCTUnwrap(saved.savedFile)
        func assertReencoded(_ result: CaptureResult, exportID: UUID) async throws {
            let entry = capture.rememberScreenshot(result, id: exportID, savedFile: file, dragFileStore: store)
            try await assertImageCopy(entry, encodes: 1)
        }
        try await assertReencoded(original, exportID: UUID())
        try await assertReencoded(shot(), exportID: id)
        let retina = CaptureResult(image: original.image, mode: .area, captureRect: .zero, pixelScale: 2)
        try await assertReencoded(retina, exportID: id)
        let url = try XCTUnwrap(file.currentURL)
        let replacement = try XCTUnwrap(ImageUtilities.pngData(from: shot(width: 17).image))
        try replacement.write(to: url, options: .atomic)
        try await assertReencoded(original, exportID: id)
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    func testFailedCapturesKeepOnlyOnePreparedPNGAndCanRetryAfterHistoryIsCleared() async throws {
        let blocked = directory.appendingPathComponent("blocked")
        try Data([1]).write(to: blocked)
        settings.setExportLocation(blocked)
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        for width in 100...106 {
            await capture.deliverCaptureResultAsync(try shot(width: width), action: .default, dragFileStore: store).value
        }
        let cards = capture.quickAccessWindows
        XCTAssertEqual(cards.count, 7)
        XCTAssertTrue(cards.allSatisfy { $0.delivery.failed == .save && $0.isProtectedFromEviction })
        XCTAssertTrue(cards.dropLast().allSatisfy { $0.preparedPNG == nil })
        let latest = try XCTUnwrap(cards.last)
        XCTAssertEqual(try XCTUnwrap(latest.preparedPNG), board.data(forType: .png))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))

        capture.clearScreenshotHistory()
        let first = try XCTUnwrap(cards.first)
        settings.setExportLocation(directory)
        first.delivery.retry(copy: { XCTFail("Expected Save") }, save: { first.onSave?() }, saveAs: nil)
        await waitForDelivery(first)
        XCTAssertEqual(first.delivery.succeeded, .save)
        let savedURL = try XCTUnwrap(first.preferredFileURL)
        XCTAssertEqual(ImageFileReader.image(at: savedURL)?.width, 100)
        XCTAssertEqual(capture.quickAccessWindows.count, 6)
        XCTAssertTrue(capture.quickAccessWindows.allSatisfy(\.isProtectedFromEviction))
        latest.requestClose()
        XCTAssertNil(latest.preparedPNG)
    }

    func testPreparedCardDragRegeneratesReplacedAndRewrittenFiles() async throws {
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try shot(), dragFileStore: store))
        let source = try dragSource(card)
        let prepare = source.asyncFileURLProvider
        let ready = source.readyFileURLProvider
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
            let regenerated = await prepare()
            let file = try XCTUnwrap(regenerated)
            XCTAssertNotEqual(file, warm)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(source.readyFileURLProvider(), file)
            XCTAssertEqual(try Data(contentsOf: warm), replacement)
        }
    }

    func testBorrowedFileReplacementStartsBackgroundPreparationOnDrag() async throws {
        let result = try shot()
        let saved = directory.appendingPathComponent("Saved.png")
        try XCTUnwrap(ImageUtilities.pngData(from: result.image)).write(to: saved)
        let encoding = expectation(description: "Cold drag starts background encoding")
        let dragStore = QuickAccessDragFileStore(directory: store.directory) { image in
            encoding.fulfill()
            return ImageUtilities.pngData(from: image)
        }
        let card = capture.presentQuickAccess(capture.rememberScreenshot(
            result, savedFile: SavedScreenshotFile(saved), dragFileStore: dragStore
        ))
        let source = try dragSource(card)
        XCTAssertEqual(source.readyFileURLProvider(), saved)
        try Data([42]).write(to: saved, options: .atomic)
        let request = Task { await source.asyncFileURLProvider() }
        await fulfillment(of: [encoding], timeout: 2)
        let newURL = await request.value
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
        XCTAssertNil(live.savedFile)
        XCTAssertEqual(live.delivery.failed, .save)
        XCTAssertTrue(live.isProtectedFromEviction)
        XCTAssertNil(capture.screenshotHistory[id]?.savedFile)
        XCTAssertNil(capture.screenshotHistory[id]?.preferredFileURL)
        live.requestClose()
        capture.restoreScreenshot(id)
        let reopened = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertFalse(reopened.canShowInFinder())
        let url = await (try dragSource(reopened)).asyncFileURLProvider()
        XCTAssertEqual(ImageFileReader.image(at: try XCTUnwrap(url))?.width, result.image.width)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
    }

    func testReplacingTheFileWhileRetryPublishesKeepsTheCardRetryable() async throws {
        settings.screenshotClipboardContent = .filePath
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let card = capture.presentQuickAccess(entry, isAutoSavePending: true)
        card.finishAutoSave(file: nil, failureReason: nil)
        let target = directory.appendingPathComponent("Shot.png")
        let replaced = expectation(description: "Retry published a file")
        withObservationTracking { _ = card.savedFile } onChange: {
            XCTAssertNotNil(ImageFileReader.image(at: target))
            Self.replace(target)
            replaced.fulfill()
        }
        let originalChange = board.changeCount
        card.delivery.retry(copy: { XCTFail() }, save: { card.onSave?() }, saveAs: { XCTFail() })
        await fulfillment(of: [replaced], timeout: 3)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failed, .save)
        XCTAssertTrue(card.isProtectedFromEviction)
        XCTAssertFalse(card.isClosing)
        XCTAssertNil(card.savedFile)
        XCTAssertNil(capture.screenshotHistory[entry.id]?.savedFile)
        XCTAssertEqual(board.changeCount, originalChange)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))

        card.delivery.retry(copy: { XCTFail() }, save: { card.onSave?() }, saveAs: { XCTFail() })
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        let retried = try XCTUnwrap(capture.screenshotHistory[entry.id]?.preferredFileURL)
        XCTAssertNotEqual(retried, target)
        XCTAssertEqual(ImageFileReader.image(at: retried)?.width, entry.result.image.width)
        XCTAssertEqual(board.string(forType: .string), retried.path)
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
            XCTAssertNil(capture.screenshotHistory[id]?.savedFile)
            XCTAssertNil(capture.screenshotHistory[id]?.preferredFileURL)
            let path = try XCTUnwrap(board.string(forType: .string))
            let entry = try XCTUnwrap(capture.screenshotHistory[id])
            XCTAssertEqual(entry.id, id)
            XCTAssertNotEqual(entry.exportID, id)
            let file = store.cachedFileURL(for: entry.exportID, output: settings.screenshotOutputOptions)
            XCTAssertEqual(file?.path, path)
            XCTAssertEqual(ImageFileReader.image(at: URL(fileURLWithPath: path))?.width, result.image.width)
            XCTAssertEqual(try Data(contentsOf: target), Data([42]))
        }
    }

    func testClipboardPathUsesANewExportWithoutInvalidatingAnOlderCard() async throws {
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let old = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let original = try await store.prepareFileURL(
            for: old.result.image, id: old.exportID, output: settings.screenshotOutputOptions
        )
        let oldCard = capture.presentQuickAccess(old)
        await capture.deliverCaptureResultAsync(
            try shot(width: 17), action: .clipboard, captureID: old.id, dragFileStore: store
        ).value
        let entry = try XCTUnwrap(capture.screenshotHistory[old.id])
        let path = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(entry.id, old.id)
        XCTAssertNotEqual(entry.exportID, old.exportID)
        XCTAssertEqual(try dragSource(oldCard).readyFileURLProvider(), original)
        XCTAssertEqual(store.cachedFileURL(for: entry.exportID, output: settings.screenshotOutputOptions)?.path, path)
        try await assertImageCopy(entry, encodes: 0)
        oldCard.requestClose()
        let restored = capture.presentQuickAccess(entry)
        XCTAssertEqual(try dragSource(restored).readyFileURLProvider()?.path, path)
        capture.clearScreenshotHistory()
        restored.requestClose()
        XCTAssertEqual(board.string(forType: .string), path)
        XCTAssertEqual(ImageFileReader.image(at: URL(fileURLWithPath: path))?.width, 17)
        XCTAssertEqual(ImageFileReader.image(at: original)?.width, old.result.image.width)
    }

    func testSupersededClipboardPathDoesNotOutliveItsClearedHistory() async throws {
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let pending = QuickAccessDragFileStore(directory: store.directory) { image in
            gate.pause()
            return ImageUtilities.pngData(from: image)
        }
        let id = UUID()
        let first = capture.deliverCaptureResultAsync(
            try shot(), action: .clipboard, captureID: id, dragFileStore: pending
        )
        await fulfillment(of: [gate.entered], timeout: 3)
        capture.clearScreenshotHistory()
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        await capture.deliverCaptureResultAsync(try shot(width: 17), action: .clipboard, dragFileStore: store).value
        gate.resume.signal()
        await first.value
        XCTAssertNil(capture.screenshotHistory[id])
        XCTAssertEqual(ClipboardImageReader.image(from: board)?.width, 17)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending.directory.path), [])
    }

    func testSupersededHiddenPathNeverDeletesAReplacementOrOverwritesNewerHistory() async throws {
        try await supersedeHiddenPath(autoSave: false, conflict: .newerCapture, replace: true)
    }

    func testHiddenAutoSaveFailureReclaimsOnlyItsUnpublishedFallback() async throws {
        let blocked = directory.appendingPathComponent("Blocked")
        try Data([1]).write(to: blocked)
        settings.setExportLocation(blocked)
        for conflict in PathConflict.allCases {
            for replace in [false, true] {
                try await supersedeHiddenPath(autoSave: true, conflict: conflict, replace: replace)
            }
        }
    }

    private enum PathConflict: CaseIterable { case cleared, newerCapture, newerSave, cardSave, externalCopy }

    private func supersedeHiddenPath(autoSave: Bool, conflict: PathConflict, replace: Bool) async throws {
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = autoSave
        settings.screenshotClipboardContent = .filePath
        let store = QuickAccessDragFileStore(directory: directory.appendingPathComponent(UUID().uuidString))
        let id = UUID()
        if conflict == .newerSave || conflict == .cardSave {
            capture.rememberScreenshot(try shot(width: conflict == .cardSave ? 17 : 42), id: id, dragFileStore: store)
        }
        let gate = ScreenshotEncodingGate()
        defer { gate.resume.signal() }
        let target = store.directory.appendingPathComponent("Shot.png")
        let result = try shot()
        let first = capture.deliverCaptureResultAsync(
            result, action: .default, captureID: id, dragFileStore: store,
            prepareDelivery: { result, exportID, config in
                let payload = CaptureCoordinator.prepareDeliveryPayload(
                    for: result, captureID: exportID, config: config, dragFileStore: store
                )
                XCTAssertNil(payload.savedFile)
                XCTAssertEqual(payload.saveFailure != nil, autoSave)
                XCTAssertEqual(ImageFileReader.image(at: target)?.width, result.image.width)
                gate.pause()
                return payload
            }
        )
        await fulfillment(of: [gate.entered], timeout: 3)
        if replace { Self.replace(target) }
        if conflict == .newerCapture {
            await capture.deliverCaptureResultAsync(
                try shot(width: 17), action: .clipboard, captureID: id, dragFileStore: store
            ).value
        } else {
            if conflict == .cleared { capture.clearScreenshotHistory() }
            if conflict == .newerSave || conflict == .cardSave {
                let blocked = settings.exportLocation
                settings.setExportLocation(directory)
                if conflict == .cardSave {
                    settings.screenshotClipboardContent = .image
                    let card = capture.presentQuickAccess(try XCTUnwrap(capture.screenshotHistory[id]))
                    card.onSave?()
                    await waitForDelivery(card)
                    XCTAssertEqual(card.delivery.succeeded, .save)
                } else {
                    await capture.deliverCaptureResultAsync(
                        try shot(width: 17), action: .save, captureID: id, dragFileStore: store
                    ).value
                }
                settings.setExportLocation(blocked)
            }
            board.clearContents()
            XCTAssertTrue(board.setString("External", forType: .string))
        }
        let newer = capture.screenshotHistory[id]
        let path = try XCTUnwrap(board.string(forType: .string))
        gate.resume.signal()
        await first.value
        XCTAssertEqual(board.string(forType: .string), path)
        if replace {
            XCTAssertEqual(try Data(contentsOf: target), Data([42]))
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "\(conflict)")
        }
        switch conflict {
        case .cleared:
            XCTAssertNil(capture.screenshotHistory[id])
        case .newerSave, .cardSave:
            let saved = try XCTUnwrap(newer?.preferredFileURL)
            XCTAssertEqual(capture.screenshotHistory[id]?.preferredFileURL, saved)
            XCTAssertEqual(capture.screenshotHistory[id]?.result.image.width, 17)
            XCTAssertEqual(ImageFileReader.image(at: saved)?.width, 17)
        case .newerCapture:
            let newest = try XCTUnwrap(newer)
            XCTAssertEqual(capture.screenshotHistory[id]?.result.image.width, 17)
            XCTAssertEqual(capture.screenshotHistory[id]?.exportID, newest.exportID)
            XCTAssertEqual(store.cachedFileURL(for: newest.exportID, output: settings.screenshotOutputOptions)?.path, path)
            XCTAssertEqual(ImageFileReader.image(at: URL(fileURLWithPath: path))?.width, 17)
        case .externalCopy:
            let entry = try XCTUnwrap(capture.screenshotHistory[id])
            XCTAssertNil(entry.savedFile)
            XCTAssertEqual(ImageUtilities.pngData(from: entry.result.image), ImageUtilities.pngData(from: result.image))
        }
    }

    func testHiddenAutoSaveAndFallbackKeepTheDeliveredPNGAvailableToHistory() async throws {
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = false
        settings.screenshotClipboardContent = .filePath
        let store = self.store
        let blocked = directory.appendingPathComponent("Blocked")
        try Data([1]).write(to: blocked)
        for fails in [false, true] {
            let id = UUID()
            settings.setExportLocation(fails ? blocked : directory)
            await capture.deliverCaptureResultAsync(
                try shot(), action: .default, captureID: id, dragFileStore: store
            ).value
            let entry = try XCTUnwrap(capture.screenshotHistory[id])
            let path = try XCTUnwrap(board.string(forType: .string))
            let managed = store.cachedFileURL(for: entry.exportID, output: settings.screenshotOutputOptions)
            XCTAssertEqual(entry.preferredFileURL?.path, fails ? nil : path)
            XCTAssertEqual(managed?.path, fails ? path : nil)
            try await assertImageCopy(entry, encodes: 0)
            let card = capture.presentQuickAccess(entry)
            XCTAssertEqual(try dragSource(card).readyFileURLProvider()?.path, path)
            card.requestClose()
            capture.clearScreenshotHistory()
            XCTAssertEqual(ImageFileReader.image(at: URL(fileURLWithPath: path))?.width, entry.result.image.width)
        }
    }

    func testFailedClipboardPathStillLeavesTheOriginalInHistory() async throws {
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let failed = QuickAccessDragFileStore(directory: store.directory, encoder: { _ in nil })
        let id = UUID()
        let result = try shot()
        capture.rememberScreenshot(try shot(width: 40), id: id, dragFileStore: store)
        let originalChange = board.changeCount
        await capture.deliverCaptureResultAsync(result, action: .clipboard, captureID: id, dragFileStore: failed).value
        XCTAssertEqual(board.changeCount, originalChange)
        let entry = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertEqual(entry.exportID, id)
        XCTAssertEqual(ImageUtilities.pngData(from: entry.result.image), ImageUtilities.pngData(from: result.image))
        capture.restoreScreenshot(id)
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        await copyFromCard(card, expected: try XCTUnwrap(ImageUtilities.pngData(from: result.image)))
    }

    func testRetryStartsWithTheConfirmedJPEGAndStillAllowsPNG() async throws {
        settings.screenshotOutputFormat = .png
        settings.screenshotClipboardContent = .filePath
        for name in ["Chosen.jpg", "NoExtension"] {
            let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
            let card = capture.presentQuickAccess(entry)
            let target = directory.appendingPathComponent(name)
            let second = directory.appendingPathComponent(name + "-retry.png")
            let change = board.changeCount
            withObservationTracking { _ = card.savedFile } onChange: {
                let source = CGImageSourceCreateWithURL(target as CFURL, nil)
                XCTAssertEqual(source.flatMap(CGImageSourceGetType) as String?, "public.jpeg")
                Self.replace(target)
            }
            try chooseSaveAsFromMenu(card, destination: target)
            await waitForDelivery(card)
            XCTAssertNil(card.savedFile)
            XCTAssertNil(capture.screenshotHistory[entry.id]?.savedFile)
            XCTAssertEqual(card.delivery.failure?.destination, target)
            XCTAssertEqual(card.delivery.failed, .save)
            XCTAssertTrue(card.isProtectedFromEviction)
            XCTAssertEqual(board.changeCount, change)
            capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
                XCTAssertEqual(panel.currentContentType, .jpeg, name)
                XCTAssertEqual(panel.nameFieldStringValue, name)
                XCTAssertTrue(panel.showsContentTypes)
                XCTAssertTrue(panel.allowedContentTypes.contains(.png))
                panel.currentContentType = .png
                return second
            })
            try retrySaveAs(card)
            await waitForDelivery(card)
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(try imageType(at: second), "public.png")
            XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, second)
            XCTAssertEqual(board.string(forType: .string), second.path)
            XCTAssertEqual(try Data(contentsOf: target), Data([42]))
            XCTAssertEqual(settings.screenshotOutputFormat, .png)
        }
    }

    func testReplacingAConfirmedSaveAsWhilePublishingRetriesThePanel() async throws {
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let card = capture.presentQuickAccess(entry)
        let target = directory.appendingPathComponent("Chosen.png")
        let second = directory.appendingPathComponent("Retry.png")
        var choices = 0
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            if choices == 1 { return target }
            XCTAssertEqual(panel.nameFieldStringValue, target.lastPathComponent)
            return second
        })
        withObservationTracking { _ = card.savedFile } onChange: { Self.replace(target) }
        card.onSaveAs?()
        await waitForDelivery(card)
        XCTAssertTrue(card.isProtectedFromEviction)
        XCTAssertEqual(card.delivery.failure?.destination, target)
        XCTAssertNil(card.savedFile)
        XCTAssertNil(capture.screenshotHistory[entry.id]?.savedFile)
        try retrySaveAs(card)
        await waitForDelivery(card)
        XCTAssertEqual(choices, 2)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, second)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
    }

    func testSaveAsWithAnAlreadyMissingURLStillRetriesInThePanel() async throws {
        let entry = capture.rememberScreenshot(try shot(), dragFileStore: store)
        let card = capture.presentQuickAccess(entry)
        let target = directory.appendingPathComponent("Chosen.jpg")
        let second = directory.appendingPathComponent("Retry.png")
        XCTAssertNotNil(card.delivery.begin(.save))
        var choice: ScreenshotSavePanel.Confirmation?
        let saved: SavedScreenshotFile? = await withCheckedContinuation { continuation in
            ScreenshotSavePanel.save(
                entry.result.image, output: settings.screenshotOutputOptions,
                date: entry.result.timestamp, sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
                presentation: .init(schedule: { $0() }, chooseURL: { panel in
                    XCTAssertEqual(panel.currentContentType, .png)
                    panel.currentContentType = .jpeg
                    return target
                }),
                onConfirm: { choice = $0 }
            ) { written in
                Self.replace(target)
                continuation.resume(returning: written)
            }
        }
        let written = try XCTUnwrap(saved)
        XCTAssertNil(written.currentURL)
        let confirmation = try XCTUnwrap(choice)
        XCTAssertEqual(confirmation.output.format, .jpeg)
        XCTAssertFalse(card.acceptSavedFile(written, confirmation: confirmation))
        XCTAssertEqual(card.delivery.failure?.destination, target)
        XCTAssertEqual(card.delivery.failed, .save)
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertEqual(panel.currentContentType, .jpeg)
            XCTAssertTrue(panel.showsContentTypes)
            XCTAssertEqual(panel.nameFieldStringValue, target.lastPathComponent)
            return second
        })
        try retrySaveAs(card)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(capture.screenshotHistory[entry.id]?.preferredFileURL, second)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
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

    func testSaveAsUsesTheConfirmedPNGDespiteAJPEGMenuSelectionAndExternalCopy() async throws {
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        let (_, id, png) = try await deliverTaggedPNG(blockSave: false)
        let card = try XCTUnwrap(capture.quickAccessWindows.last)
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .jpeg
        let destination = directory.appendingPathComponent("Chosen.PnG")
        try chooseSaveAsFromMenu(card, destination: destination)
        board.clearContents()
        XCTAssertTrue(board.setString("external", forType: .string))
        let change = board.changeCount
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(capture.screenshotHistory[id]?.preferredFileURL, destination)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: destination), 2)
        XCTAssertEqual(try Data(contentsOf: destination), png)
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(board.string(forType: .string), "external")
        XCTAssertNil(card.preparedPNG)
    }

    func testSaveAsRechecksTheCancelledDragAfterFailureAndCancellation() async throws {
        settings.screenshotClipboardContent = .filePath
        let result = try shot()
        let png = try taggedPNG(result)
        let store = QuickAccessDragFileStore(directory: store.directory) { _ in png }
        let entry = capture.rememberScreenshot(result, dragFileStore: store)
        let card = capture.presentQuickAccess(entry)
        let drag = try dragSource(card)
        let ready = await drag.asyncFileURLProvider()
        let temporary = try XCTUnwrap(ready)
        drag.onDragStarted(temporary)
        drag.onDragEnded(false)
        let first = directory.appendingPathComponent("Missing/Failed.png")
        let final = directory.appendingPathComponent("Recovered.png")
        let change = board.changeCount
        try chooseSaveAsFromMenu(card, destination: first)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { _ in nil })
        try retrySaveAs(card)
        XCTAssertEqual(card.delivery.failure?.destination, first)
        XCTAssertEqual(board.changeCount, change)
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            XCTAssertEqual(panel.currentContentType, .png)
            XCTAssertEqual(panel.nameFieldStringValue, first.lastPathComponent)
            return final
        })
        try retrySaveAs(card)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(board.string(forType: .string), final.path)
        XCTAssertNotEqual(final, temporary)
        XCTAssertEqual(try Data(contentsOf: final), png)
    }

    func testSaveAsUsesOnlyTheLivePNGForThisExportImageAndScale() async throws {
        enum Source { case valid, otherExport, otherImage, otherScale, replaced }
        settings.screenshotClipboardContent = .image
        let store = store
        for source in [Source.valid, .otherExport, .otherImage, .otherScale, .replaced] {
            let original = CaptureResult(image: try shot().image, mode: .area, captureRect: .zero, pixelScale: 2)
            let png = try taggedPNG(original)
            let file = try ScreenshotFileDestination(suggested: directory.appendingPathComponent("Source.png")).write(png)
            let fileURL = try XCTUnwrap(file.currentURL)
            let id = UUID()
            await Task.detached {
                store.recordSavedPNG(file, data: png, for: original.image, id: id, pixelScale: 2)
            }.value
            let current = CaptureResult(
                image: source == .otherImage ? try shot().image : original.image, mode: .area,
                captureRect: .zero, pixelScale: source == .otherScale ? 1 : 2
            )
            let entry = capture.rememberScreenshot(
                current, savedFile: file, dragFileStore: store, exportID: source == .otherExport ? UUID() : id
            )
            capture.restoreScreenshot(entry.id)
            let card = try XCTUnwrap(capture.quickAccessWindows.last)
            let destination = directory.appendingPathComponent("New-\(source).png")
            try chooseSaveAsFromMenu(card, destination: destination)
            if source == .replaced { Self.replace(fileURL) }
            await waitForDelivery(card)
            XCTAssertEqual(card.delivery.succeeded, .save)
            let expected = source == .valid ? png : ImageUtilities.pngData(from: current.image, pixelScale: current.pixelScale)
            XCTAssertEqual(try Data(contentsOf: destination), expected)
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: destination), current.pixelScale)
            XCTAssertEqual(try Data(contentsOf: fileURL), source == .replaced ? Data([42]) : png)
        }
    }

    func testSaveAsFreezesTheDestinationBeforeWaitingForTheInitialPNG() async throws {
        try await saveAsDuringInitialPNG(.replaced)
    }

    func testSaveAsJPEGDoesNotWaitForTheInitialPNG() async throws {
        try await saveAsDuringInitialPNG(.jpeg)
    }

    func testSaveAsReceivesTheInitialPNGAfterANewerCardAppears() async throws {
        try await saveAsDuringInitialPNG(.newer)
    }

    private enum PendingSaveAs { case replaced, jpeg, newer }

    private func saveAsDuringInitialPNG(_ action: PendingSaveAs) async throws {
        settings.screenshotClipboardContent = .image
        let result = try shot()
        let png = try taggedPNG(result)
        let entry = capture.rememberScreenshot(result, dragFileStore: store)
        entry.initialOutput.begin(file: nil, clipboardPNG: true)
        let card = capture.presentQuickAccess(entry)
        if action == .jpeg {
            let destination = directory.appendingPathComponent("Immediate.JpEg")
            try chooseSaveAsFromMenu(card, destination: destination)
            await waitForDelivery(card)
            entry.initialOutput.finish(png: png)
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(try imageType(at: destination), UTType.jpeg.identifier)
            return
        }
        let chosen = directory.appendingPathComponent("Existing.png")
        try Data([1]).write(to: chosen)
        try chooseSaveAsFromMenu(card, destination: chosen)
        if action == .newer {
            capture.presentQuickAccess(capture.rememberScreenshot(try shot(width: 23), dragFileStore: store))
        } else {
            Self.replace(chosen)
        }
        entry.initialOutput.finish(png: png)
        await waitForDelivery(card)
        if action == .newer {
            XCTAssertEqual(card.delivery.succeeded, .save)
            XCTAssertEqual(try Data(contentsOf: chosen), png)
            return
        }
        XCTAssertEqual(card.delivery.failure?.destination, chosen)
        XCTAssertEqual(try Data(contentsOf: chosen), Data([42]))
        _ = try await store.prepareFileURL(
            for: result.image, id: entry.exportID, output: settings.screenshotOutputOptions, preEncodedData: png
        )
        let other = directory.appendingPathComponent("Different.png")
        capture.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { _ in other })
        try retrySaveAs(card)
        await waitForDelivery(card)
        XCTAssertEqual(card.delivery.succeeded, .save)
        XCTAssertEqual(try Data(contentsOf: other), png)
        XCTAssertEqual(try Data(contentsOf: chosen), Data([42]))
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

    private func mouse(
        _ type: NSEvent.EventType, in card: QuickAccessWindow, x: CGFloat = 0, clickCount: Int = 1
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 0), modifierFlags: [],
            timestamp: 0, windowNumber: card.windowNumber, context: nil,
            eventNumber: 0, clickCount: clickCount, pressure: 1
        ))
    }

    private nonisolated static func replace(_ target: URL) {
        XCTAssertNoThrow(try Data([42]).write(to: target, options: .atomic))
    }

    private func shot(width: Int = 160, height: Int = 80) throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()), mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: width, height: height), pixelScale: 1
        )
    }
}

struct ScreenshotEncodingGate: Sendable {
    let entered = XCTestExpectation(description: "Background encoder entered")
    let resume = DispatchSemaphore(value: 0)

    func pause() {
        entered.fulfill()
        guard !Thread.isMainThread else {
            XCTFail("Encoding must run off the main thread")
            return
        }
        XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
    }
}

extension XCTestCase {
    @MainActor
    func waitForDelivery(_ card: QuickAccessWindow) async {
        guard card.delivery.isBusy else { return }
        let finished = expectation(description: "Delivery finished")
        withObservationTracking { _ = card.delivery.active } onChange: { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertFalse(card.delivery.isBusy)
    }
}
