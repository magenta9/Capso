import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotHistoryIntegrationTests: XCTestCase {
    private let suite = "ScreenshotHistory.\(UUID().uuidString)"
    private lazy var settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
    private lazy var board = NSPasteboard(name: .init(suite))
    private lazy var capture = CaptureCoordinator(
        settings: settings, capturePasteboard: board, shouldReduceMotion: { true }
    )

    override func tearDown() async throws {
        capture.screenshotHistoryPanel?.close()
        capture.annotationWindow?.close()
        capture.closeAllQuickAccess()
        board.releaseGlobally()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    func testRestoringAnOlderCardReusesItAndDoesNotReplayDelivery() throws {
        let old = UUID(), latest = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        settings.setExportLocation(directory)
        settings.screenshotAutoSave = true
        let destination = directory.appendingPathComponent("first.png")
        let existingData = Data("untouched".utf8)
        try existingData.write(to: destination)
        let first = capture.showQuickAccess(
            for: try result(.window, at: 10), captureID: old,
            savedFile: SavedScreenshotFile(destination), pasteboard: board
        )
        first.requestClose()
        let second = capture.showQuickAccess(for: try result(.area, at: 20), captureID: latest, pasteboard: board)
        board.clearContents()
        board.setString("untouched", forType: .string)
        let previousChangeCount = board.changeCount

        capture.restoreScreenshot(old)
        let restored = try XCTUnwrap(capture.quickAccessWindows.first { $0.historyID == old })
        XCTAssertEqual(restored.preferredFileURL, destination)
        XCTAssertFalse(capture.canReopenQuickAccess)
        capture.previewStack.setCollapsed(true)
        capture.restoreScreenshot(old)
        XCTAssertFalse(capture.previewStack.isCollapsed)
        XCTAssertTrue(capture.quickAccessWindows.contains { $0 === restored })
        XCTAssertEqual(capture.quickAccessWindows.count, 2)
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.id), [latest, old])
        XCTAssertEqual(board.changeCount, previousChangeCount)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["first.png"])
        XCTAssertEqual(try Data(contentsOf: destination), existingData)
        XCTAssertTrue(capture.quickAccessWindows.contains { $0 === second })
    }

    func testHistoryRecordsFinalImageWithoutAPreviewAndExcludesTextOnlyActions() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = false
        settings.playShutterSound = false
        let id = UUID()
        let transformed = try result(.area, at: 5).image
        await capture.deliverCaptureResultAsync(
            try result(.window, at: 30), action: .default, captureID: id, imagePreparation: { _ in transformed }
        ).value
        let remembered = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertTrue(remembered.result.image === transformed)
        XCTAssertEqual(remembered.result.mode, .window)
        XCTAssertEqual(remembered.result.pixelScale, 2)
        XCTAssertEqual(remembered.result.windowName, "Report 100% %@")
        XCTAssertFalse(capture.hasQuickAccess)

        await capture.deliverCaptureResultAsync(try result(.scrolling, at: 31), action: .clipboard).value
        await capture.deliverCaptureResultAsync(try result(.area, at: 32), action: .ocr).value
        await capture.deliverCaptureResultAsync(try result(.area, at: 33), action: .translate).value
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.result.mode), [.scrolling, .window])
    }

    func testOldCardNeverHandsOutAReplacementAtTheSameFilePath() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("first".utf8).write(to: url)
        let id = UUID()
        let original = capture.showQuickAccess(
            for: try result(.area, at: 1), captureID: id, savedFile: SavedScreenshotFile(url), pasteboard: board
        )
        XCTAssertTrue(original.canShowInFinder())
        original.requestClose()
        try Data("second".utf8).write(to: url, options: .atomic)
        capture.restoreScreenshot(id)
        let restored = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertNil(restored.preferredFileURL)
        XCTAssertFalse(restored.canShowInFinder())

        let live = capture.showQuickAccess(
            for: try result(.window, at: 2), captureID: UUID(), savedFile: SavedScreenshotFile(url), pasteboard: board
        )
        XCTAssertTrue(live.canShowInFinder())
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" updated".utf8))
        try handle.close()
        XCTAssertFalse(live.canShowInFinder())
        settings.screenshotClipboardContent = .filePath
        live.onCopy?()
        let deadline = ContinuousClock.now + .seconds(3)
        while live.delivery.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let path = try XCTUnwrap(board.string(forType: .string))
        XCTAssertNotEqual(path, url.path)
        if path != url.path {
            defer { try? FileManager.default.removeItem(atPath: path) }
            XCTAssertEqual(NSImage(contentsOfFile: path)?.representations.first?.pixelsWide, 320)
        }
        XCTAssertEqual(try Data(contentsOf: url), Data("second updated".utf8))
    }

    func testSavingAReopenedCardDoesNotOverwriteAnotherFileAtItsOriginalPath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        settings.setExportLocation(directory)
        settings.screenshotMonthlyFolders = false
        settings.screenshotFilenameTemplate = "Capture"
        settings.screenshotOutputFormat = .png
        settings.playShutterSound = false
        let id = UUID()
        await capture.deliverCaptureResultAsync(try result(.window, at: 10), action: .save, captureID: id).value
        let first = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
        let replacement = Data("other content".utf8)
        try replacement.write(to: first, options: .atomic)
        capture.restoreScreenshot(id)
        let card = try XCTUnwrap(capture.quickAccessWindows.first)
        card.onSave?()
        let deadline = ContinuousClock.now + .seconds(4)
        while card.delivery.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try XCTUnwrap(capture.screenshotHistory[id]?.preferredFileURL)
        XCTAssertNotEqual(saved, first)
        XCTAssertEqual(try Data(contentsOf: first), replacement)
        XCTAssertEqual(ImageFileReader.image(at: saved)?.width, 320)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testSaveAllPublishesEveryReopenedCardWhenTheirFilenamesCollide() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        settings.setExportLocation(directory)
        settings.screenshotMonthlyFolders = false
        settings.screenshotFilenameTemplate = "Stack"
        settings.screenshotOutputFormat = .png
        let previous = directory.appendingPathComponent("Stack.png")
        try Data([7]).write(to: previous)
        let shots = try (0..<5).map { index in
            capture.rememberScreenshot(try result(.area, at: TimeInterval(index), width: 300 + index))
        }
        shots.forEach { capture.restoreScreenshot($0.id) }
        let cards = capture.quickAccessWindows
        XCTAssertEqual(cards.count, shots.count)
        capture.saveAllQuickAccess()
        let deadline = ContinuousClock.now + .seconds(5)
        while cards.contains(where: { $0.delivery.isBusy }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let urls = try shots.map { try XCTUnwrap(capture.screenshotHistory[$0.id]?.preferredFileURL) }
        XCTAssertEqual(Set(urls).count, shots.count)
        for (shot, url) in zip(shots, urls) {
            XCTAssertEqual(ImageFileReader.image(at: url)?.width, shot.result.image.width)
        }
        XCTAssertEqual(try Data(contentsOf: previous), Data([7]))
    }

    func testHistoryOpensFromCardOrMenuAndCannotLeakIntoTheNextCapture() async throws {
        capture.showScreenshotHistory()
        XCTAssertNil(capture.screenshotHistoryPanel)
        let id = UUID()
        let first = capture.showQuickAccess(for: try result(.window, at: 10), captureID: id)
        let second = capture.showQuickAccess(for: try result(.area, at: 20), captureID: UUID())
        first.onShowHistory?()
        let panel = try XCTUnwrap(capture.screenshotHistoryPanel)
        XCTAssertEqual(panel.selectedID, id)
        panel.close()
        XCTAssertNil(capture.screenshotHistoryPanel)
        second.requestClose()
        first.requestClose()
        capture.showScreenshotHistory()
        XCTAssertEqual(capture.screenshotHistoryPanel?.selectedID, id)
        await capture.withQuickAccessHidden {
            XCTAssertNil(self.capture.screenshotHistoryPanel)
            self.capture.showScreenshotHistory()
            XCTAssertNil(self.capture.screenshotHistoryPanel)
        }
        capture.showScreenshotHistory()
        XCTAssertNotNil(capture.screenshotHistoryPanel)
        capture.clearScreenshotHistory()
        XCTAssertNil(capture.screenshotHistoryPanel)
        XCTAssertFalse(capture.hasScreenshotHistory)
        XCTAssertFalse(capture.canReopenQuickAccess)
        capture.restoreScreenshot(id)
        XCTAssertFalse(capture.hasQuickAccess)
    }

    func testHistoryCannotDiscardInFlightOrFailedDelivery() throws {
        let id = UUID()
        let pending = capture.showQuickAccess(
            for: try result(.window, at: 1), captureID: id, isAutoSavePending: true
        )
        capture.annotateScreenshot(id, on: nil)
        XCTAssertNil(capture.annotationWindow)
        pending.finishAutoSave(file: nil, failureReason: "disk")
        capture.restoreScreenshot(id)
        capture.annotateScreenshot(id, on: nil)
        XCTAssertTrue(pending.isProtectedFromEviction)
        XCTAssertTrue(capture.quickAccessWindows.first === pending)
        XCTAssertNil(capture.annotationWindow)
    }

    func testClearInvalidatesPendingCaptureButDoesNotCancelDelivery() async throws {
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = true
        settings.playShutterSound = false
        let id = UUID()
        let delivery = capture.deliverCaptureResultAsync(try result(.area, at: 10), action: .default, captureID: id)
        capture.clearScreenshotHistory()
        await delivery.value
        XCTAssertFalse(capture.hasScreenshotHistory)
        XCTAssertTrue(capture.hasQuickAccess)
        XCTAssertFalse(board.types?.isEmpty ?? true)
        capture.quickAccessWindows.first?.requestClose()
        XCTAssertFalse(capture.canReopenQuickAccess)
        await capture.deliverCaptureResultAsync(try result(.window, at: 15), action: .clipboard).value
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.result.mode), [.window])
    }

    func testHiddenPreviewDoesNotExposeAPendingAutoSave() async throws {
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = false
        settings.playShutterSound = false
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".png")
        try Data([1]).write(to: saved)
        defer { try? FileManager.default.removeItem(at: saved) }
        let id = UUID()
        let task = capture.deliverCaptureResultAsync(
            try result(.area, at: 2), action: .default, captureID: id, prepareDelivery: { _, _, _ in
                started.signal()
                _ = resume.wait(timeout: .now() + 5)
                return .init(savedFile: SavedScreenshotFile(saved), clipboardPayload: nil)
            }
        )
        let waitForSave: @Sendable () -> Bool = { started.wait(timeout: .now() + 5) == .success }
        let isSaving = await Task.detached { waitForSave() }.value
        XCTAssertTrue(isSaving)
        capture.restoreScreenshot(id)
        XCTAssertFalse(capture.hasQuickAccess)
        resume.signal()
        await task.value
        capture.restoreScreenshot(id)
        XCTAssertEqual(capture.quickAccessWindows.first?.preferredFileURL, saved)
    }

    func testReenteringAnEarlierEditorPreservesItsDraftAndOtherWindows() throws {
        let first = capture.rememberScreenshot(try result(.area, at: 3))
        let second = capture.rememberScreenshot(try result(.window, at: 4))
        capture.annotateScreenshot(first.id, on: nil)
        let a = try XCTUnwrap(capture.annotationWindow)
        defer { if a.isVisible { a.discardAndClose() } }
        a.document.addObject(RectangleObject(rect: CGRect(x: 2, y: 2, width: 40, height: 30)))
        capture.annotateScreenshot(second.id, on: nil)
        let b = try XCTUnwrap(capture.annotationWindow)
        defer { b.discardAndClose() }
        XCTAssertFalse(a === b)
        capture.annotateScreenshot(first.id, on: nil)
        XCTAssertTrue(capture.annotationWindow === a)
        XCTAssertEqual(capture.annotationWindow?.document.objects.count, 1)
        XCTAssertTrue(b.isVisible)
        a.discardAndClose()
        capture.annotateScreenshot(first.id, on: nil)
        XCTAssertFalse(try XCTUnwrap(capture.annotationWindow) === a)
        XCTAssertTrue(b.isVisible)
    }

    private func escapeToCard(from editor: AnnotationEditorWindow) throws {
        editor.contentView?.layoutSubtreeIfNeeded()
        // A drawing tool and an active selection get priority over the idle shortcut.
        for _ in 0..<3 where editor.isVisible && !editor.exportController.isExporting {
            let escape = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: editor.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
            ))
            _ = editor.performKeyEquivalent(with: escape)
        }
    }

    func testIdleEscapeReturnsUneditedScreenshotWithoutChangingFileOrRevision() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".png")
        try Data([2]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let entry = capture.rememberScreenshot(try result(.window, at: 11), savedFile: SavedScreenshotFile(url))
        capture.annotateScreenshot(entry.id, on: nil)
        try escapeToCard(from: XCTUnwrap(capture.annotationWindow))
        XCTAssertNil(capture.annotationWindow)
        let card = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertEqual(card.preferredFileURL, url)
        XCTAssertEqual(capture.screenshotHistory[entry.id]?.exportID, entry.exportID)
        XCTAssertNil(capture.screenshotHistory[entry.id]?.edits)
        card.requestClose()
        XCTAssertTrue(capture.canReopenQuickAccess)
    }

    func testSameImageDeliveryReplacesRedoHistoryWithoutReplacingTheExport() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".png")
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let entry = capture.rememberScreenshot(try result(.area, at: 10), savedFile: SavedScreenshotFile(url))
        let editing = capture.historyEditing(for: entry.result, id: entry.id)
        let document = AnnotationDocument(imageSize: entry.result.captureRect.size)
        let rect = CGRect(x: 100, y: 20, width: 30, height: 40)
        document.addObject(RectangleObject(rect: rect))
        document.undo()
        let edits = ScreenshotEdits(
            sourceImage: entry.result.image, document: document, beautify: .saved(), outputSize: nil
        )
        editing.commit(.init(image: entry.result.image, edits: edits), .delivered(nil))

        let updated = try XCTUnwrap(capture.screenshotHistory[entry.id])
        XCTAssertEqual(updated.exportID, entry.exportID)
        XCTAssertEqual(updated.preferredFileURL, url)
        XCTAssertTrue(updated.thumbnail === entry.thumbnail)
        XCTAssertTrue(updated.result.image === entry.result.image)
        let reopened = try XCTUnwrap(updated.edits?.makeDocument())
        reopened.redo()
        XCTAssertEqual((reopened.objects.first as? RectangleObject)?.rect, rect)
    }

    func testCompletedEditsRetainObjectsWithoutChangingTheCaptureOrderOrReusingAnOldFile() async throws {
        let id = UUID(), latest = UUID()
        let source = try result(.window, at: 3)
        let originalURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).png")
        try Data([1]).write(to: originalURL)
        defer { try? FileManager.default.removeItem(at: originalURL) }
        let card = capture.showQuickAccess(
            for: source, captureID: id, savedFile: SavedScreenshotFile(originalURL), pasteboard: board
        )
        card.requestClose()
        let newest = capture.showQuickAccess(for: try result(.area, at: 10), captureID: latest, pasteboard: board)
        newest.requestClose()
        let changeCount = board.changeCount
        capture.annotateScreenshot(id, on: nil)
        let firstEditor = try XCTUnwrap(capture.annotationWindow)
        firstEditor.document.addObject(RectangleObject(rect: CGRect(x: 20, y: 10, width: 100, height: 70)))
        try escapeToCard(from: firstEditor)
        let deadline = ContinuousClock.now + .seconds(5)
        while capture.annotationWindow != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(capture.annotationWindow)
        XCTAssertEqual(board.changeCount, changeCount)
        XCTAssertEqual(try Data(contentsOf: originalURL), Data([1]))

        let revision = try XCTUnwrap(capture.screenshotHistory[id])
        XCTAssertEqual(capture.screenshotHistory.entries.map(\.id), [latest, id])
        XCTAssertNotEqual(revision.exportID, id)
        XCTAssertNil(revision.preferredFileURL)
        XCTAssertFalse(revision.result.image === source.image)
        XCTAssertEqual(revision.result.timestamp, source.timestamp)
        XCTAssertTrue(revision.edits?.sourceImage === source.image)
        let updated = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertNil(updated.preferredFileURL)
        updated.onBackToLatest?()
        XCTAssertTrue(capture.quickAccessWindows.contains { $0.historyID == latest })
        capture.annotateScreenshot(id, on: nil)
        let editor = try XCTUnwrap(capture.annotationWindow)
        XCTAssertEqual(editor.document.objects.count, 1)
        XCTAssertFalse(editor.document.hasUnsavedChanges)
        editor.document.undo()
        XCTAssertTrue(editor.document.objects.isEmpty)
        editor.discardAndClose()
        capture.annotateScreenshot(id, on: nil)
        XCTAssertEqual(capture.annotationWindow?.document.objects.count, 1)
    }

    func testClearHistoryDoesNotRepublishFromInFlightEditsOrAnOldCardClosing() throws {
        let image = try result(.area, at: 10)
        let id = UUID()
        let card = capture.showQuickAccess(for: image, captureID: id, pasteboard: board)
        let editing = capture.historyEditing(for: image, id: id)
        capture.clearScreenshotHistory()
        card.requestClose()
        editing.commit(AnnotationEditorOutput(image: image.image, edits: nil), .delivered(nil))
        XCTAssertFalse(capture.canReopenQuickAccess)
        XCTAssertFalse(capture.hasScreenshotHistory)
    }

    func testAProtectedOldCardAnnotatesItsOwnPixelsAfterARevision() throws {
        let old = capture.rememberScreenshot(try result(.window, at: 1))
        let edit = capture.historyEditing(for: old.result, id: old.id)
        capture.restoreScreenshot(old.id)
        let card = try XCTUnwrap(capture.quickAccessWindows.first)
        _ = card.delivery.begin(.save)
        card.delivery.fail("disk")
        let document = AnnotationDocument(imageSize: old.result.captureRect.size)
        document.addObject(RectangleObject(rect: CGRect(x: 2, y: 3, width: 11, height: 12)))
        let edits = ScreenshotEdits(
            sourceImage: old.result.image, document: document, beautify: BeautifySettings.saved(), outputSize: nil
        )
        edit.commit(.init(image: try result(.area, at: 2).image, edits: edits), .quickAccess)
        XCTAssertNil(card.historyID)
        card.requestAnnotate()
        let untracked = try XCTUnwrap(capture.annotationWindow)
        XCTAssertTrue(untracked.document.objects.isEmpty)
        untracked.close()
        capture.annotateScreenshot(old.id, on: nil)
        XCTAssertEqual(capture.annotationWindow?.document.objects.count, 1)
    }

    func testLongScreenshotHistoryUsesTheHeaderWhileKeepingAllPixelsForReopening() throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 2000)
        ctx.setFillColor(NSColor.blue.cgColor)
        ctx.fill(bounds)
        ctx.setFillColor(NSColor.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 1900, width: 100, height: 100))
        let result = CaptureResult(image: try XCTUnwrap(ctx.makeImage()), mode: .scrolling, captureRect: bounds)
        let entry = capture.rememberScreenshot(result)
        let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: entry.thumbnail).colorAt(x: 5, y: 5))
        XCTAssertGreaterThan(pixel.redComponent, pixel.blueComponent)
        XCTAssertEqual(capture.screenshotHistory[entry.id]?.result.image.height, 2000)
    }

    func testFinishingAfterClearReturnsTheEditedCardWithoutRecreatingTheArchive() throws {
        let id = UUID()
        let source = try result(.window, at: 4)
        capture.rememberScreenshot(source, id: id)
        let editing = capture.historyEditing(for: source, id: id)
        capture.clearScreenshotHistory()
        let output = AnnotationEditorOutput(image: try result(.area, at: 7).image, edits: nil)
        editing.commit(output, .quickAccess)

        let card = try XCTUnwrap(capture.quickAccessWindows.first)
        XCTAssertFalse(capture.hasScreenshotHistory)
        card.requestClose()
        XCTAssertFalse(capture.canReopenQuickAccess)
    }

    private func result(_ mode: CaptureMode, at seconds: TimeInterval, width: Int = 320) throws -> CaptureResult {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let rect = CGRect(x: 0, y: 0, width: width, height: 200)
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(rect)
        return CaptureResult(
            image: try XCTUnwrap(ctx.makeImage()), mode: mode, captureRect: rect,
            windowName: "Report 100% %@", appName: "Capso",
            timestamp: Date(timeIntervalSince1970: seconds), pixelScale: 2
        )
    }
}
