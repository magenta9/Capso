import AppKit
import CaptureKit
import Observation
import os
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class SubtitleAsyncDeliveryTests: XCTestCase {
    private func withEditor(
        _ body: @MainActor (CaptureCoordinator, SubtitleCaptureController, AppSettings, NSPasteboard, URL) async throws -> Void
    ) async throws {
        let movie = try RecordingVideoFixture.make()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            pasteboard.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: movie)
        }
        let settings = AppSettings(defaults: defaults)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.openEditorAfterCapture = false
        settings.quickAccessAutoClose = false
        settings.playShutterSound = false
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        defer {
            coordinator.subtitleController?.cancel()
            coordinator.closeAllQuickAccess()
            coordinator.annotationWindow?.close()
        }
        coordinator.openPanelURLsProvider = { [movie] }
        let opened = expectation(description: "Subtitle controller created")
        withObservationTracking { _ = coordinator.subtitleController } onChange: { opened.fulfill() }
        coordinator.openSubtitleVideo()
        await fulfillment(of: [opened], timeout: 5)
        let editor = try XCTUnwrap(coordinator.subtitleController)
        coordinator.subtitleWindow?.panel?.orderOut(nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        settings.setExportLocation(directory)
        settings.screenshotMonthlyFolders = false
        settings.screenshotOutputFormat = .png
        try await body(coordinator, editor, settings, pasteboard, directory)
    }

    private func duringEncoding(
        _ gate: ScreenshotEncodingGate, _ editor: SubtitleCaptureController, _ action: SubtitleCaptureController.Output,
        check: () throws -> Void
    ) async throws {
        editor.finish(action)
        let pending = try XCTUnwrap(editor.operation)
        await fulfillment(of: [gate.entered], timeout: 5)
        XCTAssertEqual(editor.activity, .exporting)
        let checked = Result { try check() }
        gate.resume.signal()
        await pending.value
        try checked.get()
    }

    func testCopyAndDoneKeepMainThreadResponsiveDuringPNGEncoding() async throws {
        for action in [SubtitleCaptureController.Output.copy, .done] {
            try await withEditor { coordinator, editor, _, pasteboard, _ in
                let gate = ScreenshotEncodingGate()
                coordinator.subtitleEncoders.clipboard = gate.encodeClipboard
                let before = pasteboard.changeCount
                try await duringEncoding(gate, editor, action) {
                    XCTAssertEqual(pasteboard.changeCount, before)
                    XCTAssertFalse(coordinator.hasScreenshotHistory)
                }
                let result = try XCTUnwrap(coordinator.screenshotHistory.entries.first?.result)
                let expected = try XCTUnwrap(ScreenshotClipboard.prepareImagePayload(
                    from: result.image, format: .png, pixelScale: result.pixelScale
                ))
                XCTAssertEqual(pasteboard.data(forType: .png), expected.data)
                XCTAssertNil(coordinator.subtitleController)
            }
        }
    }

    func testCloseOrNewRevisionDuringEncodingDoesNotCommitAutoSave() async throws {
        for close in [true, false] {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.setExportLocation(directory.appendingPathComponent("should-not-be-created"))
                settings.screenshotAutoSave = true
                settings.screenshotShowPreview = true
                let gate = ScreenshotEncodingGate()
                coordinator.subtitleEncoders.output = gate.encodeOutput
                let before = pasteboard.changeCount
                editor.capture()
                await editor.operation?.value
                let strip = try XCTUnwrap(editor.session.stack.strips.first)
                try await duringEncoding(gate, editor, .done) {
                    if close {
                        coordinator.subtitleWindow?.forceClose()
                    } else {
                        editor.session.stack.remove(id: strip.id)
                    }
                }
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
                XCTAssertEqual(pasteboard.changeCount, before)
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                XCTAssertFalse(coordinator.hasQuickAccess)
                XCTAssertEqual(coordinator.subtitleController == nil, close)
                XCTAssertNil(editor.message)
            }
        }
    }

    func testStaleSubtitleAutoSaveNeverPublishesItsStagedFile() async throws {
        enum Interruption: CaseIterable { case none, close, edit, cancel }
        for interruption in Interruption.allCases {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.screenshotAutoSave = true
                settings.screenshotShowPreview = true
                if interruption == .close {
                    settings.screenshotClipboardContent = .filePath
                    coordinator.subtitleDragFileStore = QuickAccessDragFileStore(
                        directory: directory.appendingPathComponent("clipboard")
                    )
                }
                let gate = ScreenshotEncodingGate()
                coordinator.subtitleEncoders.willPublishAutoSave = gate.pause
                let before = pasteboard.changeCount
                editor.capture()
                await editor.operation?.value
                let strip = try XCTUnwrap(editor.session.stack.strips.first)
                // A rename followed by cleanup also changes the directory timestamp.
                let unchanged = Date(timeIntervalSince1970: 1_000_000_000)
                try await duringEncoding(gate, editor, .done) {
                    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
                    try FileManager.default.setAttributes([.modificationDate: unchanged], ofItemAtPath: directory.path)
                    switch interruption {
                    case .close: coordinator.subtitleWindow?.forceClose()
                    case .edit: editor.session.stack.remove(id: strip.id)
                    case .cancel: editor.operation?.cancel()
                    case .none: break
                    }
                }

                if interruption != .none {
                    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
                    XCTAssertEqual(attributes[.modificationDate] as? Date, unchanged, "\(interruption)")
                    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
                    XCTAssertEqual(pasteboard.changeCount, before)
                    XCTAssertFalse(coordinator.hasScreenshotHistory)
                    XCTAssertFalse(coordinator.hasQuickAccess)
                    XCTAssertNil(editor.message)
                    if interruption == .close {
                        XCTAssertNil(coordinator.subtitleController)
                        return
                    }
                    XCTAssertTrue(coordinator.subtitleController === editor)
                    guard editor.activity == .idle else {
                        return XCTFail("Cannot retry after \(interruption) while \(editor.activity)")
                    }
                    XCTAssertNil(editor.operation)
                    coordinator.subtitleEncoders = .init()
                    editor.finish(.done)
                    await editor.operation?.value
                }

                XCTAssertNil(coordinator.subtitleController)
                let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
                let url = try XCTUnwrap(entry.preferredFileURL)
                XCTAssertEqual(entry.id, editor.session.stack.revisionID)
                XCTAssertEqual(ImageFileReader.image(at: url)?.height, editor.session.stack.height)
                XCTAssertEqual(coordinator.quickAccessWindows.first?.preferredFileURL, url)
                XCTAssertEqual(pasteboard.data(forType: .png), try Data(contentsOf: url))
            }
        }
    }

    func testCloseAfterAutoSaveRemovesOnlyTheWritersFile() async throws {
        for replace in [false, true] {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.screenshotAutoSave = true
                settings.screenshotClipboardFormat = .tiff
                let gate = ScreenshotEncodingGate()
                coordinator.subtitleEncoders.clipboard = gate.encodeClipboard
                let before = pasteboard.changeCount
                let replacement = Data("external replacement".utf8)
                var output: URL?
                try await duringEncoding(gate, editor, .done) {
                    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    let file = try XCTUnwrap(files.first)
                    XCTAssertNotNil(ImageFileReader.image(at: file))
                    output = file
                    if replace { try replacement.write(to: file, options: .atomic) }
                    coordinator.subtitleWindow?.forceClose()
                }
                if replace {
                    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(output)), replacement)
                } else {
                    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
                }
                XCTAssertEqual(pasteboard.changeCount, before)
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                XCTAssertFalse(coordinator.hasQuickAccess)
                XCTAssertNil(coordinator.subtitleController)
            }
        }
    }

    func testSupersededFilePathCopyLeavesNoTemporaryFile() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            settings.screenshotClipboardContent = .filePath
            let gate = ScreenshotEncodingGate()
            coordinator.subtitleDragFileStore = QuickAccessDragFileStore(directory: directory) { image in
                gate.pause()
                return ImageUtilities.pngData(from: image)
            }
            try await duringEncoding(gate, editor, .copy) {
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("newer", forType: .string))
            }
            XCTAssertTrue(coordinator.subtitleController === editor)
            XCTAssertNotNil(editor.message)
            editor.cancel()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            XCTAssertEqual(pasteboard.string(forType: .string), "newer")
            XCTAssertFalse(coordinator.hasScreenshotHistory)
        }
    }

    func testCancellingFilePathRetryPreservesPreviouslyPublishedFile() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            settings.setExportLocation(blocked)
            settings.screenshotAutoSave = true
            settings.screenshotClipboardContent = .filePath
            let gate = ScreenshotEncodingGate()
            let managed = directory.appendingPathComponent("managed")
            coordinator.subtitleDragFileStore = QuickAccessDragFileStore(directory: managed) { image in
                gate.pause()
                return ImageUtilities.pngData(from: image)
            }
            // Failed auto-save still has encoded data for the first file path.
            editor.finish(.done)
            await editor.operation?.value
            let path = try XCTUnwrap(pasteboard.string(forType: .string))
            let original = try XCTUnwrap(SavedScreenshotFile(URL(fileURLWithPath: path)))
            let contents = try Data(contentsOf: XCTUnwrap(original.currentURL))
            let before = pasteboard.changeCount

            try await duringEncoding(gate, editor, .copy) {
                coordinator.subtitleWindow?.forceClose()
            }
            XCTAssertEqual(pasteboard.changeCount, before)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(original.currentURL)), contents)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: managed.path).count, 1)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertNil(coordinator.subtitleController)
        }
    }

    func testReplacedAutoSaveAndNewClipboardOwnerKeepOutputRecoverable() async throws {
        for preview in [false, true] {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.screenshotAutoSave = true
                settings.screenshotShowPreview = preview
                settings.screenshotClipboardFormat = .tiff
                let gate = ScreenshotEncodingGate()
                coordinator.subtitleEncoders.clipboard = gate.encodeClipboard
                let replacement = Data("external replacement".utf8)
                var replaced: URL?
                var originalPNG: Data?
                try await duringEncoding(gate, editor, .done) {
                    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    let url = try XCTUnwrap(files.first)
                    originalPNG = try Data(contentsOf: url)
                    try replacement.write(to: url, options: .atomic)
                    replaced = url
                    pasteboard.clearContents()
                    XCTAssertTrue(pasteboard.setString("newer", forType: .string))
                    coordinator.clearScreenshotHistory()
                }
                XCTAssertEqual(pasteboard.string(forType: .string), "newer")
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                if preview {
                    let card = try XCTUnwrap(coordinator.quickAccessWindows.first)
                    XCTAssertEqual(card.delivery.failed, .save)
                    XCTAssertTrue(card.isProtectedFromEviction)
                    XCTAssertNil(card.preferredFileURL)
                    XCTAssertEqual(card.preparedPNG, try XCTUnwrap(originalPNG))
                } else {
                    XCTAssertTrue(coordinator.subtitleController === editor)
                    XCTAssertNotNil(editor.message)
                    guard coordinator.subtitleController === editor else { return }
                    coordinator.subtitleEncoders = .init()
                    settings.screenshotClipboardFormat = .png
                    editor.finish(.done)
                    await editor.operation?.value
                    XCTAssertNil(coordinator.subtitleController)
                    let saved = try XCTUnwrap(coordinator.screenshotHistory.entries.first?.preferredFileURL)
                    XCTAssertEqual(try Data(contentsOf: saved), pasteboard.data(forType: .png))
                }
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replaced)), replacement)
            }
        }
    }

    func testAutoSaveEncodingFailureLeavesCopyAndRetryAvailable() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            settings.screenshotAutoSave = true
            coordinator.subtitleEncoders.output = { _, _ in nil }
            editor.finish(.done)
            await editor.operation?.value

            XCTAssertEqual(editor.message, String(localized: "Could not encode the screenshot."))
            XCTAssertTrue(coordinator.subtitleController === editor)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            XCTAssertNotNil(pasteboard.data(forType: .png))
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            coordinator.subtitleEncoders = .init()
            editor.finish(.done)
            await editor.operation?.value
            XCTAssertNil(coordinator.subtitleController)
            XCTAssertNotNil(coordinator.screenshotHistory.entries.first?.preferredFileURL)
        }
    }

    func testFailedOnlyCopyWithAutoClosingPreviewKeepsEditorForRetry() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, _ in
            settings.screenshotShowPreview = true
            settings.quickAccessAutoClose = true
            editor.capture()
            await editor.operation?.value
            let revision = editor.session.stack.revisionID
            let gate = ScreenshotEncodingGate()
            coordinator.subtitleEncoders.clipboard = gate.encodeClipboard
            try await duringEncoding(gate, editor, .done) {
                coordinator.clearScreenshotHistory()
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("new owner", forType: .string))
            }
            XCTAssertEqual(pasteboard.string(forType: .string), "new owner")
            XCTAssertFalse(coordinator.hasQuickAccess)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertEqual(editor.message, String(localized: "The clipboard could not be updated."))
            XCTAssertTrue(coordinator.subtitleController === editor)
            guard coordinator.subtitleController === editor else { return }

            coordinator.subtitleEncoders = .init()
            editor.finish(.done)
            await editor.operation?.value
            XCTAssertNil(coordinator.subtitleController)
            XCTAssertNotNil(pasteboard.data(forType: .png))
            XCTAssertEqual(coordinator.screenshotHistory.entries.map(\.id), [revision])
            XCTAssertTrue(coordinator.hasQuickAccess)
        }
    }

    func testFilePathCopyFromPreviewAndHistoryReusesPublishedExport() async throws {
        for preview in [true, false] {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.screenshotClipboardContent = .filePath
                settings.screenshotShowPreview = preview
                let encodes = OSAllocatedUnfairLock(initialState: 0)
                let store = QuickAccessDragFileStore(directory: directory) { image in
                    encodes.withLock { $0 += 1 }
                    return ImageUtilities.pngData(from: image)
                }
                coordinator.subtitleDragFileStore = store
                editor.finish(preview ? .done : .copy)
                await editor.operation?.value

                let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
                let path = try XCTUnwrap(pasteboard.string(forType: .string))
                let first = try XCTUnwrap(SavedScreenshotFile(URL(fileURLWithPath: path)))
                XCTAssertEqual(entry.id, editor.session.stack.revisionID)
                XCTAssertNotEqual(entry.exportID, entry.id)
                XCTAssertEqual(store.cachedFile(for: entry.exportID, output: settings.screenshotOutputOptions), first)
                if !preview { coordinator.restoreScreenshot(entry.id) }
                let card = try XCTUnwrap(coordinator.quickAccessWindows.first)
                card.onCopy?()
                await waitForDelivery(card)
                XCTAssertEqual(card.delivery.succeeded, .copy)
                XCTAssertEqual(pasteboard.string(forType: .string), path)
                XCTAssertNotNil(first.currentURL)
                XCTAssertEqual(encodes.withLock { $0 }, 1)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
            }
        }
    }

    func testUnpublishedPathIsDiscardedBeforeProtectedSaveRetry() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            settings.setExportLocation(blocked)
            settings.screenshotAutoSave = true
            settings.screenshotShowPreview = true
            settings.screenshotClipboardContent = .filePath
            let managed = directory.appendingPathComponent("managed")
            coordinator.subtitleDragFileStore = QuickAccessDragFileStore(directory: managed)
            editor.finish(.done)
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.setString("new owner", forType: .string))
            await editor.operation?.value

            XCTAssertEqual(pasteboard.string(forType: .string), "new owner")
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managed.path).isEmpty)
            let card = try XCTUnwrap(coordinator.quickAccessWindows.first)
            XCTAssertEqual(card.delivery.failed, .save)
            XCTAssertTrue(card.isProtectedFromEviction)
            let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
            XCTAssertEqual(entry.exportID, entry.id)
            XCTAssertNil(entry.savedFile)
            let png = try XCTUnwrap(card.preparedPNG)
            settings.setExportLocation(directory)
            card.onSave?()
            await waitForDelivery(card)
            let saved = try XCTUnwrap(coordinator.screenshotHistory[entry.id]?.preferredFileURL)
            XCTAssertEqual(try Data(contentsOf: saved), png)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managed.path).isEmpty)
        }
    }

    func testFinishFreezesMonthFilenameWatermarkAndHistoryOrder() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            settings.screenshotAutoSave = true
            settings.screenshotMonthlyFolders = true
            settings.screenshotFilenameTemplate = "Subtitle {timestamp}"
            settings.screenshotTimestampEnabled = true
            let click = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: DateComponents(
                year: 2030, month: 1, day: 31, hour: 23, minute: 59, second: 59
            )))
            let after = click.addingTimeInterval(2)
            let raw = editor.session.stack.firstFrame
            let revision = editor.session.stack.revisionID
            coordinator.subtitleCaptureDate = { click }
            editor.finish(.done)
            coordinator.subtitleCaptureDate = { after }
            let later = coordinator.rememberScreenshot(CaptureResult(
                image: raw, mode: .area, captureRect: .zero, timestamp: click.addingTimeInterval(1)
            ))
            await editor.operation?.value

            let entry = try XCTUnwrap(coordinator.screenshotHistory[revision])
            XCTAssertEqual(coordinator.screenshotHistory.entries.map(\.id), [later.id, revision])
            XCTAssertEqual(entry.result.timestamp, click)
            let target = FileNaming.generateFileURL(
                in: FileNaming.monthlyDirectory(in: directory, date: click),
                type: .screenshot, format: .png, date: click, template: settings.screenshotFilenameTemplate
            )
            XCTAssertEqual(entry.preferredFileURL?.standardizedFileURL, target.standardizedFileURL)
            let stamped = try XCTUnwrap(ScreenshotTimestampRenderer.render(
                image: raw, date: click, options: settings.screenshotTimestampOptions
            ))
            let expected = try XCTUnwrap(ImageUtilities.pngData(from: stamped, pixelScale: entry.result.pixelScale))
            XCTAssertEqual(pasteboard.data(forType: .png), expected)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(entry.preferredFileURL)), expected)
        }
    }

    private struct PausedPNGEncoder: ImageEncoding {
        let gate: ScreenshotEncodingGate

        func encode(_ image: CGImage, format: ScreenshotOutputFormat, quality: Double, pixelScale: CGFloat) -> Data? {
            gate.pause()
            return ImageEncoders.default.encode(image, format: format, quality: quality, pixelScale: pixelScale)
        }
    }

    func testExplicitPNGDoesNotOverwriteChosenFileAfterCloseOrRevisionChange() async throws {
        for close in [true, false] {
            try await withEditor { coordinator, editor, _, pasteboard, directory in
                let chosen = directory.appendingPathComponent("Chosen.png")
                let original = Data("existing file".utf8)
                try original.write(to: chosen)
                let before = pasteboard.changeCount
                editor.capture()
                await editor.operation?.value
                let strip = try XCTUnwrap(editor.session.stack.strips.first)
                let gate = ScreenshotEncodingGate()
                editor.pngEncoder = PausedPNGEncoder(gate: gate)
                try await duringEncoding(gate, editor, .png(chosen)) {
                    if close {
                        coordinator.subtitleWindow?.forceClose()
                    } else {
                        editor.session.stack.remove(id: strip.id)
                    }
                }
                XCTAssertEqual(try Data(contentsOf: chosen), original)
                XCTAssertEqual(pasteboard.changeCount, before)
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                XCTAssertEqual(coordinator.subtitleController == nil, close)
                XCTAssertNil(editor.message)
                if !close {
                    editor.pngEncoder = ImageEncoders.default
                    editor.finish(.png(chosen))
                    await editor.operation?.value
                    XCTAssertNil(coordinator.subtitleController)
                    XCTAssertEqual(coordinator.screenshotHistory.entries.first?.preferredFileURL, chosen)
                    XCTAssertEqual(ImageFileReader.image(at: chosen)?.height, editor.session.stack.height)
                }
            }
        }
    }

    func testExplicitPNGLinksThePublishedBytesToTheOriginalHistoryStore() async throws {
        try await withEditor { coordinator, editor, _, pasteboard, directory in
            let store = QuickAccessDragFileStore(directory: directory.appendingPathComponent("initial"))
            coordinator.subtitleDragFileStore = store
            let url = directory.appendingPathComponent("Subtitles.png")
            let before = pasteboard.changeCount
            editor.finish(.png(url))
            coordinator.subtitleDragFileStore = QuickAccessDragFileStore(directory: directory.appendingPathComponent("later"))
            await editor.operation?.value

            let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
            let file = try XCTUnwrap(entry.savedFile)
            XCTAssertTrue(entry.dragFileStore === store)
            XCTAssertEqual(file.currentURL, url)
            XCTAssertEqual(pasteboard.changeCount, before)
            let image = entry.result.image
            let id = entry.exportID
            let (original, retina) = await Task.detached {
                (store.savedPNGData(file, for: image, id: id, pixelScale: 1),
                 store.savedPNGData(file, for: image, id: id, pixelScale: 2))
            }.value
            XCTAssertEqual(original, try Data(contentsOf: url))
            XCTAssertNil(retina)
        }
    }

    func testReplacedExplicitPNGKeepsCompositionForAnotherSaveAs() async throws {
        try await withEditor { coordinator, editor, _, pasteboard, directory in
            let chosen = directory.appendingPathComponent("Chosen.png")
            let retry = directory.appendingPathComponent("Retry.png")
            let replacement = Data("new owner's file".utf8)
            let before = pasteboard.changeCount
            let output = try XCTUnwrap(editor.onOutput)
            editor.onOutput = { export, action in
                XCTAssertEqual(export.savedFile?.currentURL, chosen)
                try replacement.write(to: chosen, options: .atomic)
                try await output(export, action)
            }
            editor.finish(.png(chosen))
            await editor.operation?.value
            XCTAssertEqual(try Data(contentsOf: chosen), replacement)
            XCTAssertNil(coordinator.lastCaptureMetadata)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertNotNil(editor.message)
            XCTAssertTrue(coordinator.subtitleController === editor)
            guard coordinator.subtitleController === editor else { return }

            editor.onOutput = output
            editor.finish(.png(retry))
            await editor.operation?.value
            XCTAssertNil(coordinator.subtitleController)
            XCTAssertEqual(pasteboard.changeCount, before)
            XCTAssertEqual(try Data(contentsOf: chosen), replacement)
            XCTAssertEqual(coordinator.screenshotHistory.entries.first?.preferredFileURL, retry)
            XCTAssertNotNil(ImageFileReader.image(at: retry))
        }
    }

    func testNewClipboardOwnerDuringRenderKeepsStripsForRetry() async throws {
        for action in [SubtitleCaptureController.Output.copy, .done] {
            try await withEditor { coordinator, editor, _, pasteboard, _ in
                editor.capture()
                await editor.operation?.value
                let revision = editor.session.stack.revisionID
                editor.finish(action)
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("newer", forType: .string))
                coordinator.clearScreenshotHistory()
                await editor.operation?.value

                XCTAssertEqual(pasteboard.string(forType: .string), "newer")
                XCTAssertNil(pasteboard.data(forType: .png))
                XCTAssertTrue(coordinator.subtitleController === editor)
                XCTAssertEqual(editor.message, String(localized: "The clipboard could not be updated."))
                XCTAssertEqual(editor.activity, .idle)
                XCTAssertEqual(editor.session.stack.revisionID, revision)
                XCTAssertFalse(coordinator.hasScreenshotHistory)

                editor.finish(action)
                await editor.operation?.value
                XCTAssertNotNil(pasteboard.data(forType: .png))
                XCTAssertNil(coordinator.subtitleController)
                XCTAssertEqual(coordinator.screenshotHistory.entries.map(\.id), [revision])
            }
        }
    }

    func testSettingsAndHistoryAreCapturedAtFinish() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, _ in
            editor.finish(.done)
            settings.screenshotClipboardFormat = .tiff
            settings.screenshotShowPreview = true
            coordinator.clearScreenshotHistory()
            await editor.operation?.value

            XCTAssertNil(coordinator.subtitleController)
            XCTAssertNotNil(pasteboard.data(forType: .png))
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertFalse(coordinator.hasQuickAccess)
        }
    }

    func testClosingDuringDeliveryCancelsPublication() async throws {
        for action in [SubtitleCaptureController.Output.copy, .done] {
            try await withEditor { coordinator, editor, settings, pasteboard, _ in
                settings.screenshotShowPreview = true
                let output = try XCTUnwrap(editor.onOutput)
                var closed = false
                let before = pasteboard.changeCount
                editor.onOutput = { [weak editor, weak coordinator] export, action in
                    Task { @MainActor in
                        XCTAssertEqual(editor?.activity, .exporting)
                        coordinator?.subtitleWindow?.forceClose()
                        closed = true
                    }
                    try await output(export, action)
                }
                editor.finish(action)
                let pending = try XCTUnwrap(editor.operation)
                await pending.value

                XCTAssertTrue(closed)
                XCTAssertTrue(pending.isCancelled)
                XCTAssertNil(coordinator.subtitleController)
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                XCTAssertFalse(coordinator.hasQuickAccess)
                XCTAssertNil(coordinator.lastCaptureMetadata)
                XCTAssertEqual(pasteboard.changeCount, before)
            }
        }
    }

    func testStaleStackCannotPublishOrCloseOverANewerEdit() async throws {
        try await withEditor { coordinator, editor, _, pasteboard, _ in
            editor.capture()
            await editor.operation?.value
            let strip = try XCTUnwrap(editor.session.stack.strips.first)
            let output = try XCTUnwrap(editor.onOutput)
            let before = pasteboard.changeCount
            editor.onOutput = { [weak editor] export, action in
                Task { @MainActor in editor?.session.stack.remove(id: strip.id) }
                try await output(export, action)
            }
            editor.finish(.copy)
            await editor.operation?.value

            XCTAssertTrue(editor.session.stack.strips.isEmpty)
            XCTAssertNil(editor.message)
            XCTAssertEqual(editor.activity, .idle)
            XCTAssertTrue(coordinator.subtitleController === editor)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertEqual(pasteboard.changeCount, before)
        }
    }

    func testCopyIgnoresDefaultTransformsPreviewAndAutoSave() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            settings.screenshotAutoSave = true
            settings.screenshotShowPreview = true
            settings.openEditorAfterCapture = true
            settings.screenshotTimestampEnabled = true
            settings.autoBeautifyScreenshots = true
            let raw = editor.session.stack.firstFrame
            editor.finish(.copy)
            await editor.operation?.value

            let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
            let expected = try XCTUnwrap(ScreenshotClipboard.prepareImagePayload(
                from: raw, format: .png, pixelScale: entry.result.pixelScale
            ))
            XCTAssertEqual(pasteboard.data(forType: .png), expected.data)
            XCTAssertTrue(entry.result.image === raw)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            XCTAssertFalse(coordinator.hasQuickAccess)
            XCTAssertNil(coordinator.annotationWindow)
        }
    }

    func testDoneWarnsAndKeepsTheSubtitleImageWhenAutomaticBeautifyFails() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, _ in
            settings.autoBeautifyScreenshots = true
            settings.screenshotTimestampEnabled = false
            var style = BeautifySettings()
            style.padding = .greatestFiniteMagnitude
            style.saveStyle(settings: settings)
            let presenter = ToastPresenter()
            var alerts: [String] = []
            presenter.announceAccessibility = { alerts.append($0) }
            coordinator.toastPresenter = presenter
            defer { presenter.dismissCurrent() }

            let frame = editor.session.stack.firstFrame
            editor.finish(.done)
            await editor.operation?.value

            XCTAssertNil(coordinator.subtitleController)
            XCTAssertEqual(alerts, [String(localized: "Could not apply Beautify. Using the screenshot without it.")])
            let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
            XCTAssertTrue(entry.result.image === frame)
            let expected = try XCTUnwrap(ScreenshotClipboard.prepareImagePayload(
                from: frame, format: .png, pixelScale: entry.result.pixelScale
            ))
            XCTAssertEqual(pasteboard.data(forType: .png), expected.data)
        }
    }

    func testDonePreservesAutoSaveWhenClipboardChangesAndHistoryIsCleared() async throws {
        for content in [ScreenshotClipboardContent.image, .filePath] {
            try await withEditor { coordinator, editor, settings, pasteboard, directory in
                settings.screenshotAutoSave = true
                settings.screenshotClipboardContent = content
                editor.capture()
                await editor.operation?.value
                let source = editor.session.stack
                editor.finish(.done)
                settings.screenshotAutoSave = false
                settings.setExportLocation(directory.appendingPathComponent("late"))
                settings.screenshotOutputFormat = .jpeg
                coordinator.clearScreenshotHistory()
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("newer", forType: .string))
                await editor.operation?.value

                XCTAssertEqual(pasteboard.string(forType: .string), "newer")
                XCTAssertNil(coordinator.subtitleController)
                XCTAssertFalse(coordinator.hasScreenshotHistory)
                let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                XCTAssertEqual(files.count, 1)
                let saved = try XCTUnwrap(files.first)
                XCTAssertEqual(saved.pathExtension, "png")
                let image = try XCTUnwrap(ImageFileReader.image(at: saved))
                XCTAssertEqual(image.width, source.firstFrame.width)
                XCTAssertEqual(image.height, source.height)
                XCTAssertEqual(image.height, 144)
            }
        }
    }

    func testPreviewAndClipboardUseTheSameAutoSavedOutput() async throws {
        for content in [ScreenshotClipboardContent.image, .filePath] {
            try await withEditor { coordinator, editor, settings, pasteboard, _ in
                settings.screenshotClipboardContent = content
                settings.screenshotAutoSave = true
                settings.screenshotShowPreview = true
                settings.screenshotTimestampEnabled = true
                coordinator.subtitleEncoders.clipboard = { _, _ in
                    XCTFail("Auto-save already encoded the PNG")
                    return nil
                }
                editor.finish(.done)
                await editor.operation?.value

                XCTAssertNil(coordinator.subtitleController)
                let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
                let saved = try XCTUnwrap(entry.preferredFileURL)
                XCTAssertEqual(entry.id, editor.session.stack.revisionID)
                XCTAssertFalse(entry.result.image === editor.session.stack.firstFrame)
                let preview = try XCTUnwrap(coordinator.quickAccessWindows.first)
                XCTAssertEqual(preview.preferredFileURL, saved)
                XCTAssertFalse(preview.delivery.isBusy)
                XCTAssertNil(preview.delivery.failed)
                if content == .image {
                    XCTAssertEqual(pasteboard.data(forType: .png), try Data(contentsOf: saved))
                } else {
                    XCTAssertNotEqual(entry.exportID, entry.id)
                    XCTAssertEqual(pasteboard.string(forType: .string), saved.path)
                    pasteboard.clearContents()
                    preview.onCopy?()
                    XCTAssertEqual(preview.delivery.succeeded, .copy)
                    XCTAssertEqual(pasteboard.string(forType: .string), saved.path)
                }
            }
        }
    }

    func testFailedAutoSaveWithPreviewCanRetryFromQuickAccess() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            settings.setExportLocation(blocked)
            settings.screenshotAutoSave = true
            settings.screenshotShowPreview = true
            editor.finish(.done)
            await editor.operation?.value

            XCTAssertNil(coordinator.subtitleController)
            let preview = try XCTUnwrap(coordinator.quickAccessWindows.first)
            XCTAssertEqual(preview.delivery.failed, .save)
            XCTAssertTrue(preview.isProtectedFromEviction)
            let png = try XCTUnwrap(pasteboard.data(forType: .png))
            XCTAssertEqual(preview.preparedPNG, png)
            settings.setExportLocation(directory)
            preview.onSave?()
            await waitForDelivery(preview)
            XCTAssertEqual(preview.delivery.succeeded, .save)
            let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(entry.preferredFileURL)), png)
            XCTAssertEqual(coordinator.screenshotHistory.entries.count, 1)
        }
    }

    func testCopyAfterFailedAutoSaveUsesRawPixelsAndPreservesPreviousFilePath() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked)
            settings.setExportLocation(blocked)
            settings.screenshotAutoSave = true
            settings.screenshotClipboardContent = .filePath
            settings.screenshotTimestampEnabled = true
            let managed = directory.appendingPathComponent("managed")
            coordinator.subtitleDragFileStore = QuickAccessDragFileStore(directory: managed)
            func copiedURL() throws -> URL {
                URL(fileURLWithPath: try XCTUnwrap(pasteboard.string(forType: .string)))
            }
            editor.finish(.done)
            await editor.operation?.value
            XCTAssertTrue(coordinator.subtitleController === editor)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            let oldFile = try XCTUnwrap(SavedScreenshotFile(try copiedURL()))
            let timestamped = try Data(contentsOf: XCTUnwrap(oldFile.currentURL))

            editor.finish(.copy)
            await editor.operation?.value
            let raw = try Data(contentsOf: copiedURL())
            let result = try XCTUnwrap(coordinator.screenshotHistory.entries.first?.result)
            let expected = try XCTUnwrap(ScreenshotClipboard.prepareImagePayload(
                from: result.image, format: .png, pixelScale: result.pixelScale
            ))
            XCTAssertEqual(raw, expected.data)
            XCTAssertNotEqual(raw, timestamped)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(oldFile.currentURL)), timestamped)
        }
    }

    func testNewerCaptureRequestSupersedesCopyEvenBeforeThePasteboardChanges() async throws {
        try await withEditor { coordinator, editor, _, pasteboard, _ in
            let before = pasteboard.changeCount
            let otherID = UUID()
            let other = CaptureResult(image: editor.session.currentFrame, mode: .area, captureRect: .zero)
            editor.finish(.copy)
            let newer = coordinator.deliverCaptureResultAsync(
                other, action: .default, captureID: otherID, prepareDelivery: { _, _, _ in
                    .init(savedFile: nil, clipboardPayload: nil)
                }
            )
            await newer.value
            await editor.operation?.value
            XCTAssertEqual(pasteboard.changeCount, before)
            XCTAssertTrue(coordinator.subtitleController === editor)
            XCTAssertEqual(editor.message, String(localized: "The clipboard could not be updated."))
            XCTAssertEqual(coordinator.screenshotHistory.entries.map(\.id), [otherID])
        }
    }

    func testEditorFirstDoneNeverPublishesUnannotatedPixels() async throws {
        try await withEditor { coordinator, editor, settings, pasteboard, directory in
            coordinator.presentAnnotationEditor = { _ in }
            settings.openEditorAfterCapture = true
            settings.screenshotAutoSave = true
            settings.screenshotShowPreview = true
            let before = pasteboard.changeCount
            editor.finish(.done)
            settings.openEditorAfterCapture = false
            await editor.operation?.value

            XCTAssertNotNil(coordinator.annotationWindow)
            XCTAssertNil(coordinator.subtitleController)
            XCTAssertFalse(coordinator.hasQuickAccess)
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertEqual(pasteboard.changeCount, before)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testLatePNGChoiceCannotStartAnExportAfterClose() async throws {
        try await withEditor { coordinator, editor, _, pasteboard, directory in
            let png = directory.appendingPathComponent("closed.png")
            let before = pasteboard.changeCount
            var present: (@MainActor () -> Void)?
            editor.savePanelPresentation = .init(schedule: { present = $0 }, chooseURL: { _ in png })
            editor.savePNG()
            coordinator.subtitleWindow?.forceClose()
            try XCTUnwrap(present)()
            await editor.operation?.value

            XCTAssertNil(coordinator.subtitleController)
            XCTAssertFalse(FileManager.default.fileExists(atPath: png.path))
            XCTAssertFalse(coordinator.hasScreenshotHistory)
            XCTAssertEqual(pasteboard.changeCount, before)
        }
    }
}

private extension ScreenshotEncodingGate {
    func encodeClipboard(_ result: CaptureResult, _ format: ScreenshotClipboardFormat) -> PreparedClipboardPayload? {
        pause()
        return ScreenshotClipboard.prepareImagePayload(
            from: result.image, format: format, pixelScale: result.pixelScale
        )
    }

    func encodeOutput(_ result: CaptureResult, _ options: ScreenshotOutputOptions) -> Data? {
        pause()
        return ImageEncoders.default.encode(
            result.image, format: options.format, quality: options.quality, pixelScale: result.pixelScale
        )
    }
}
