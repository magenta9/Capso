import AppKit
import CaptureKit
import ImageIO
import os
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotClipboardContentTests: XCTestCase {
    func testTranslateShortcutStaysWithFocusedPreviewWhileAutoSaveIsBusy() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(),
            pasteboard: makePasteboard(), isAutoSavePending: true
        )
        defer { coordinator.closeAllQuickAccess() }
        var translated = 0
        window.onTranslate = { translated += 1 }
        XCTAssertFalse(coordinator.handleQuickAccessTranslation(keyWindow: nil))
        XCTAssertTrue(coordinator.handleQuickAccessTranslation(keyWindow: window))
        XCTAssertEqual(translated, 0)
        window.finishAutoSave(file: nil, failureReason: "Unavailable")
        XCTAssertTrue(coordinator.handleQuickAccessTranslation(keyWindow: window))
        XCTAssertEqual(translated, 1)
        coordinator.closeAllQuickAccess()
        XCTAssertFalse(coordinator.handleQuickAccessTranslation(keyWindow: window))
    }

    func testQuickAccessSaveFailureKeepsPreviewAvailableForRetry() async throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let exportRoot = try makeExportDirectory(for: settings)
        let blockedDirectory = exportRoot.appendingPathComponent("blocked")
        try Data([1]).write(to: blockedDirectory)
        settings.setExportLocation(blockedDirectory)
        let coordinator = CaptureCoordinator(settings: settings, shouldReduceMotion: { true })
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(), pasteboard: makePasteboard()
        )
        defer { coordinator.closeAllQuickAccess() }

        window.onSave?()
        XCTAssertEqual(window.delivery.active, .save)
        window.onSave?()
        await waitForDelivery(window)
        XCTAssertEqual(window.delivery.failed, .save)
        XCTAssertNotNil(window.delivery.failureReason)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.ignoresMouseEvents)

        settings.setExportLocation(exportRoot)
        window.onSave?()
        window.onSave?()
        XCTAssertNil(window.delivery.failed)
        await waitForDelivery(window)
        XCTAssertFalse(window.isVisible)
        let files = try FileManager.default.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "png" }.count, 1)
        XCTAssertEqual(window.delivery.succeeded, .save)
    }

    func testSaveAsRetryReopensTheFailedChoiceAndKeepsItOnCancel() async throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let root = try makeExportDirectory(for: settings)
        let blocked = root.appendingPathComponent("blocked")
        try Data([1]).write(to: blocked)
        let destination = root.appendingPathComponent("selected.png")
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), captureID: UUID(), pasteboard: makePasteboard()
        )
        defer { window.orderOut(nil) }
        var choices = 0
        coordinator.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            if choices == 1 { return blocked.appendingPathComponent("chosen.png") }
            XCTAssertEqual(panel.nameFieldStringValue, "chosen.png")
            return choices == 2 ? nil : destination
        })
        func retry() {
            window.delivery.retry(
                copy: { XCTFail("Unexpected copy") }, save: { XCTFail("Unexpected default save") },
                saveAs: window.onRetrySaveAs
            )
        }

        window.onSaveAs?()
        await waitForDelivery(window)
        XCTAssertEqual(window.delivery.failed, .save)
        let reason = try XCTUnwrap(window.delivery.failureReason)
        retry()
        XCTAssertEqual(choices, 2)
        XCTAssertEqual(window.delivery.failed, .save)
        XCTAssertEqual(window.delivery.failureReason, reason)
        XCTAssertFalse(window.isClosing)
        retry()
        await waitForDelivery(window)
        XCTAssertEqual(choices, 3)
        XCTAssertEqual(window.delivery.succeeded, .save)
        XCTAssertFalse(try Data(contentsOf: destination).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["blocked", "selected.png"])
    }

    func testFilePathContentCopiesReadableManagedFileWithoutPreview() async throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .png
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .clipboard).value
        XCTAssertTrue(coordinator.quickAccessWindows.isEmpty)

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(path.hasPrefix("/"))
        XCTAssertEqual((path as NSString).pathExtension, "png")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testDefaultPostCaptureAlwaysCopiesImageByDefault() async throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .default).value
        let entry = try XCTUnwrap(coordinator.screenshotHistory.entries.first)
        XCTAssertNil(entry.savedFile)
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    func testDefaultPostCaptureCopiesFilePathWhenPreviewIsDisabled() async throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .default).value
        XCTAssertTrue(coordinator.quickAccessWindows.isEmpty)

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testDefaultPostCaptureCopiesAutoSaveOutputPathWithoutDuplicateTemporaryFile() async throws {
        let settings = makeSettings()
        let exportDirectory = try makeExportDirectory(for: settings)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .default).value
        XCTAssertTrue(coordinator.quickAccessWindows.isEmpty)

        let copiedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer {
            if !copiedPath.hasPrefix(exportDirectory.path) {
                try? FileManager.default.removeItem(atPath: copiedPath)
            }
        }
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: copiedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: copiedPath))
    }

    func testAutoSaveRecordsTheCapturesPixelScaleAsDPI() async throws {
        let settings = makeSettings()
        try makeExportDirectory(for: settings)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        settings.screenshotShowPreview = false
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: makePasteboard())
        for scale: CGFloat in [2, 1] {
            let id = UUID()
            await coordinator.deliverCaptureResultAsync(
                try makeCaptureResult(pixelScale: scale), action: .default, captureID: id
            ).value
            let url = try XCTUnwrap(coordinator.screenshotHistory[id]?.preferredFileURL)
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), scale)
        }
    }

    func testQuickAccessCopyReusesAutoSaveOutputPath() async throws {
        let settings = makeSettings()
        try makeExportDirectory(for: settings)
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        settings.screenshotShowPreview = true
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        defer { coordinator.closeAllQuickAccess() }
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .default).value
        let window = try XCTUnwrap(coordinator.quickAccessWindows.last)
        let savedFileURL = try XCTUnwrap(window.preferredFileURL)
        pasteboard.clearContents()
        window.onCopy?()
        XCTAssertEqual(window.delivery.succeeded, .copy)

        XCTAssertEqual(
            URL(fileURLWithPath: try XCTUnwrap(pasteboard.string(forType: .string)))
                .resolvingSymlinksInPath(),
            savedFileURL.resolvingSymlinksInPath()
        )
    }

    func testQuickAccessSaveReplacesManagedTemporaryPathWithSavedPath() async throws {
        let settings = makeSettings()
        let exportDirectory = try makeExportDirectory(for: settings)
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        settings.screenshotShowPreview = true
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)
        defer { coordinator.closeAllQuickAccess() }
        await coordinator.deliverCaptureResultAsync(try makeCaptureResult(), action: .default).value
        let window = try XCTUnwrap(coordinator.quickAccessWindows.last)
        let temporaryPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }
        window.onSave?()
        await waitForDelivery(window)

        let savedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertNotEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            URL(fileURLWithPath: temporaryPath).resolvingSymlinksInPath()
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: savedPath))
    }

    func testAutoSaveAndImageClipboardReuseSingleEncodeWhenFormatsMatch() throws {
        let cases: [(ScreenshotOutputFormat, ScreenshotClipboardFormat, NSPasteboard.PasteboardType)] = [
            (.png, .png, .png),
            (.jpeg, .jpeg, NSPasteboard.PasteboardType("public.jpeg")),
        ]

        for (outputFormat, clipboardFormat, expectedType) in cases {
            let exportDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SingleEncodeTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: exportDirectory) }

            let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
                autoSave: true,
                clipboardContent: .image,
                clipboardFormat: clipboardFormat,
                outputOptions: ScreenshotOutputOptions(format: outputFormat, quality: 0.85),
                exportDirectory: exportDirectory,
                filenameTemplate: "SingleEncode"
            )

            var outputEncodeCount = 0
            var clipboardEncodeCount = 0
            let payload = CaptureCoordinator.prepareDeliveryPayload(
                for: try makeCaptureResult(),
                captureID: UUID(),
                config: config,
                encodeOutput: { image, format, quality in
                    outputEncodeCount += 1
                    return ImageEncoders.default.encode(image, format: format, quality: quality)
                },
                encodeClipboard: { _, _ in
                    clipboardEncodeCount += 1
                    return nil
                }
            )

            XCTAssertEqual(outputEncodeCount, 1)
            XCTAssertEqual(clipboardEncodeCount, 0, "Matching clipboard format must reuse the Auto-Save encoded bytes")
            let savedURL = try XCTUnwrap(payload.savedFile?.currentURL)
            let savedData = try Data(contentsOf: savedURL)
            guard case let .image(clipboardPayload)? = payload.clipboardPayload else {
                XCTFail("Expected image clipboard payload")
                return
            }
            XCTAssertEqual(clipboardPayload.pasteboardType, expectedType)
            XCTAssertEqual(clipboardPayload.data, savedData)
        }
    }

    func testAutoSaveAndImageClipboardEncodeSeparatelyWhenFormatsDiffer() throws {
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MismatchedEncodeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }

        let config = CaptureCoordinator.ScreenshotDeliveryConfiguration(
            autoSave: true,
            clipboardContent: .image,
            clipboardFormat: .tiff,
            outputOptions: ScreenshotOutputOptions(format: .png, quality: 0.85),
            exportDirectory: exportDirectory,
            filenameTemplate: "MismatchEncode"
        )

        var outputEncodeCount = 0
        var clipboardEncodeCount = 0
        let payload = CaptureCoordinator.prepareDeliveryPayload(
            for: try makeCaptureResult(),
            captureID: UUID(),
            config: config,
            encodeOutput: { image, format, quality in
                outputEncodeCount += 1
                return ImageEncoders.default.encode(image, format: format, quality: quality)
            },
            encodeClipboard: { image, format in
                clipboardEncodeCount += 1
                return ScreenshotClipboard.prepareImagePayload(from: image, format: format)
            }
        )

        XCTAssertEqual(outputEncodeCount, 1)
        XCTAssertEqual(clipboardEncodeCount, 1)
        XCTAssertNotNil(payload.savedFile?.currentURL)
        guard case let .image(clipboardPayload)? = payload.clipboardPayload else {
            XCTFail("Expected image clipboard payload")
            return
        }
        XCTAssertEqual(clipboardPayload.pasteboardType, .tiff)
        XCTAssertFalse(clipboardPayload.data.isEmpty)
    }

    func testAsyncOpenedFileOverwriteDefersCloseUntilSuccessAndGuardsReentry() throws {
        let settings = makeSettings()
        settings.openedImageSaveBehavior = .overwrite
        let coordinator = CaptureCoordinator(settings: settings)
        let rendered = try makeCaptureResult().image

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AsyncOverwrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Failure path: returns false immediately so editor stays open, then reports failure and clears re-entry guard.
        let missingURL = tempDir.appendingPathComponent("missing-subdir").appendingPathComponent("shot.png")
        let state = CaptureCoordinator.OverwriteOperationState()
        let failDone = expectation(description: "overwrite failure")
        var failResult: Bool?
        let shouldCloseOnFail = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: missingURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { didOverwrite in
            failResult = didOverwrite
            failDone.fulfill()
        }
        XCTAssertFalse(shouldCloseOnFail, "Async overwrite must not close editor before write succeeds")
        XCTAssertTrue(state.isOverwriting)

        // Re-entrant trigger while in flight is ignored without starting a second write.
        var reentrantCompletionCount = 0
        let shouldCloseReentrant = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: missingURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { _ in
            reentrantCompletionCount += 1
        }
        XCTAssertFalse(shouldCloseReentrant)

        wait(for: [failDone], timeout: 2.0)
        XCTAssertEqual(failResult, false)
        XCTAssertFalse(state.isOverwriting)
        XCTAssertEqual(reentrantCompletionCount, 0)

        // 2. Success path: returns false immediately, overwrites file on disk, and reports true on @MainActor.
        let targetURL = tempDir.appendingPathComponent("original.png")
        try Data([0x00]).write(to: targetURL)
        let successDone = expectation(description: "overwrite success")
        var successResult: Bool?
        let shouldCloseOnSuccess = coordinator.handleOpenedFileSaveAsync(
            rendered,
            originalURL: targetURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: state
        ) { didOverwrite in
            successResult = didOverwrite
            successDone.fulfill()
        }
        XCTAssertFalse(shouldCloseOnSuccess)
        wait(for: [successDone], timeout: 2.0)
        XCTAssertEqual(successResult, true)
        XCTAssertFalse(state.isOverwriting)
        let overwritten = try XCTUnwrap(ImageFileReader.image(at: targetURL))
        XCTAssertEqual(overwritten.width, 8)
        XCTAssertEqual(overwritten.height, 6)
    }

    private func makeAutoSaveCapture() throws -> (CaptureCoordinator, NSPasteboard, URL) {
        let settings = makeSettings()
        let directory = try makeExportDirectory(for: settings)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.screenshotOutputFormat = .png
        let board = makePasteboard()
        return (CaptureCoordinator(settings: settings, capturePasteboard: board), board, directory)
    }

    private func duringPendingSave(
        _ result: CaptureResult, on coordinator: CaptureCoordinator, perform: () async throws -> Void
    ) async rethrows {
        let gate = ScreenshotEncodingGate()
        let task = coordinator.deliverCaptureResultAsync(result, action: .default, prepareDelivery: { result, id, config in
            gate.pause()
            return CaptureCoordinator.prepareDeliveryPayload(for: result, captureID: id, config: config)
        })
        await fulfillment(of: [gate.entered], timeout: 3)
        do {
            try await perform()
        } catch {
            gate.resume.signal()
            await task.value
            throw error
        }
        gate.resume.signal()
        await task.value
    }

    func testStaleAsyncDeliveryDoesNotOverwriteNewerAsyncClipboardAndStillAutoSaves() async throws {
        let (coordinator, pasteboard, exportDirectory) = try makeAutoSaveCapture()
        let slowResult = try makeCaptureResult(width: 24, height: 14)
        let fastResult = try makeCaptureResult(width: 10, height: 6, timestamp: Date(timeIntervalSince1970: 1_801))

        try await duringPendingSave(slowResult, on: coordinator) {
            await coordinator.deliverCaptureResultAsync(fastResult, action: .default).value
            let image = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
            XCTAssertEqual(image.width, 10)
            XCTAssertEqual(image.height, 6)
        }

        // Slow capture must NOT clobber the newer fast capture on the clipboard.
        let finalPasteboardImage = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertEqual(finalPasteboardImage.width, 10)
        XCTAssertEqual(finalPasteboardImage.height, 6)

        // Auto-save for BOTH captures must still succeed on disk.
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 2, "Stale clipboard suppression must not cancel auto-save disk writes")
        let savedDimensions = Set(savedFiles.compactMap { url -> String? in
            guard let img = ImageFileReader.image(at: url) else { return nil }
            return "\(img.width)x\(img.height)"
        })
        XCTAssertEqual(savedDimensions, ["24x14", "10x6"])
    }

    func testStaleAsyncDeliveryDoesNotOverwriteManualCopyOrExternalPasteboardWrite() async throws {
        let (coordinator, pasteboard, exportDirectory) = try makeAutoSaveCapture()
        let slowResult = try makeCaptureResult(width: 20, height: 12, timestamp: Date(timeIntervalSince1970: 1_900))
        let manualImage = try makeCaptureResult(width: 12, height: 8).image
        await duringPendingSave(slowResult, on: coordinator) {
            await coordinator.copyRenderedImageAsync(manualImage).value
        }

        let afterManualImage = try XCTUnwrap(decodedImage(from: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertEqual(afterManualImage.width, 12)
        XCTAssertEqual(afterManualImage.height, 8)
        let savedAfterManual = try FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(savedAfterManual.count, 1)

        let second = try makeCaptureResult(width: 18, height: 10, timestamp: Date(timeIntervalSince1970: 1_901))
        await duringPendingSave(second, on: coordinator) {
            pasteboard.clearContents()
            pasteboard.setString("external-user-copy", forType: .string)
        }

        XCTAssertEqual(pasteboard.string(forType: .string), "external-user-copy")
        XCTAssertNil(pasteboard.data(forType: .png))
        let savedAfterExternal = try FileManager.default.contentsOfDirectory(at: exportDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(savedAfterExternal.count, 2)
    }

    func testResolvedBeautifyStyleResolvesDynamicColorsOnMainActorForBackgroundRendering() async throws {
        let settings = makeSettings()
        settings.autoBeautifyScreenshots = false
        let coordinator = CaptureCoordinator(settings: settings)
        XCTAssertNil(coordinator.resolvedBeautifyStyle(for: .default))

        settings.autoBeautifyScreenshots = true
        for excluded: CaptureCoordinator.PostCaptureAction in [.pin, .ocr, .translate, .annotate] {
            XCTAssertNil(coordinator.resolvedBeautifyStyle(for: excluded))
        }

        // Default BeautifySettings uses dynamic SwiftUI `.white`; resolvedBeautifyStyle must
        // convert it to a concrete sRGB color on @MainActor so background rendering is thread-safe.
        let resolved = try XCTUnwrap(coordinator.resolvedBeautifyStyle(for: .default))
        XCTAssertTrue(resolved.isEnabled)
        XCTAssertEqual(resolved.backgroundStyle, .solid)
        let nsColor = NSColor(resolved.backgroundColor)
        XCTAssertEqual(nsColor.colorSpace, .sRGB)

        let source = try makeCaptureResult(width: 32, height: 24).image
        let rendered = await Task.detached(priority: .userInitiated) {
            BeautifyRenderer.render(image: source, settings: resolved)
        }.value
        let output = try XCTUnwrap(rendered)
        XCTAssertGreaterThan(output.width, source.width)
        XCTAssertGreaterThan(output.height, source.height)
    }

    func testQuickAccessAutoSaveFailureKeepsRetryAndReusesClipboardPNGOnlyWhenDragged() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickAccessAutoSaveFailureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let blockedExportLocation = tempRoot.appendingPathComponent("blocked-file")
        try Data([1]).write(to: blockedExportLocation)

        let settings = makeSettings()
        settings.setExportLocation(blockedExportLocation)
        settings.screenshotShowPreview = true
        settings.screenshotAutoSave = true
        settings.screenshotOutputFormat = .png
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        settings.quickAccessAutoClose = false
        settings.playShutterSound = false

        let dragEncodeCount = OSAllocatedUnfairLock(initialState: 0)
        let dragStore = QuickAccessDragFileStore(
            directory: tempRoot.appendingPathComponent("drag", isDirectory: true)
        ) { image in
            dragEncodeCount.withLock { $0 += 1 }
            return ImageUtilities.pngData(from: image)
        }

        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard, shouldReduceMotion: { true })
        defer {
            coordinator.closeAllQuickAccess()
            pasteboard.releaseGlobally()
        }

        let result = try makeCaptureResult(width: 16, height: 12, pixelScale: 2)
        let task = coordinator.deliverCaptureResultAsync(
            result,
            action: .default,
            dragFileStore: dragStore
        )
        await task.value

        XCTAssertTrue(coordinator.hasQuickAccess)
        XCTAssertNotNil(coordinator.toastWindow, "Auto-save failure with Quick Access preview must show failure toast")
        let preview = try XCTUnwrap(coordinator.previewStack.panels.first as? QuickAccessWindow)
        XCTAssertEqual(preview.delivery.failed, .save)
        XCTAssertNotNil(preview.delivery.failureReason)
        XCTAssertFalse(preview.delivery.isBusy)

        preview.contentView?.layoutSubtreeIfNeeded()
        let source = try XCTUnwrap(preview.contentView?.firstSubview(of: DragSourceNSView.self))
        XCTAssertNil(source.readyFileURLProvider())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dragStore.directory.path))
        let resolved = await source.asyncFileURLProvider()
        let url = try XCTUnwrap(resolved)
        XCTAssertEqual(try Data(contentsOf: url), pasteboard.data(forType: .png))
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2)
        XCTAssertEqual(dragEncodeCount.withLock { $0 }, 0)
        XCTAssertEqual(preview.delivery.failed, .save)
        XCTAssertTrue(preview.isProtectedFromEviction)
    }

    func testAsyncOpenedFileOverwriteLocksEditorInteractionUntilCompletion() throws {
        let settings = makeSettings()
        settings.openedImageSaveBehavior = .overwrite
        let coordinator = CaptureCoordinator(settings: settings)
        let image = try makeCaptureResult(width: 20, height: 16).image
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let editorWindow = AnnotationEditorWindow(
            image: image,
            anchorScreen: screen,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { _, _ in },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { editorWindow.close() }

        let overwriteState = CaptureCoordinator.OverwriteOperationState()
        overwriteState.editorWindow = editorWindow

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverwriteLockTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let targetURL = tempDir.appendingPathComponent("sample.png")
        try Data(ImageUtilities.pngData(from: image)!).write(to: targetURL)

        let completed = expectation(description: "Async overwrite completes and unlocks editor")
        var observedLockedDuringOverwrite = false
        let shouldCloseImmediately = coordinator.handleOpenedFileSaveAsync(
            image,
            originalURL: targetURL,
            sourceAppName: nil,
            sourceWindowTitle: nil,
            date: Date(),
            overwriteState: overwriteState
        ) { didOverwrite in
            XCTAssertTrue(didOverwrite)
            XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
            completed.fulfill()
        }
        observedLockedDuringOverwrite = editorWindow.exportController.isInteractionLocked

        XCTAssertFalse(shouldCloseImmediately)
        XCTAssertTrue(observedLockedDuringOverwrite, "Editor editing must remain locked during async overwrite")
        wait(for: [completed], timeout: 3.0)
        XCTAssertFalse(editorWindow.exportController.isInteractionLocked)
    }

    func testFullscreenMetadataSnapshotDoesNotConsumeNewerPendingAction() throws {
        let settings = makeSettings()
        settings.screenshotAutoSave = false
        settings.screenshotShowPreview = false
        settings.playShutterSound = false
        let pasteboard = makePasteboard()
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        // Simulate fullscreen capture taking its metadata snapshot before suspending.
        let fullscreenSnapshot = coordinator.takeCaptureMetadataSnapshot(sourceApplication: nil)
        XCTAssertEqual(fullscreenSnapshot.action, .default)

        // While fullscreen capture is suspended, a newer area-annotate shortcut sets pendingAction.
        coordinator.captureAreaAndAnnotate()
        XCTAssertEqual(coordinator.pendingAction, .annotate)

        // When fullscreen finishes, delivering with its snapshot must leave the newer pendingAction intact.
        let fullscreenResult = try makeCaptureResult(width: 14, height: 10)
        coordinator.handleCaptureResult(fullscreenResult, metadataSnapshot: fullscreenSnapshot)

        XCTAssertEqual(
            coordinator.pendingAction,
            .annotate,
            "Completing a snapshotted fullscreen capture must not consume a newer pendingAction"
        )
    }

    private func decodedImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    @discardableResult
    private func makeExportDirectory(for settings: AppSettings) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        settings.setExportLocation(directory)
        return directory
    }

    private func makeSettings() -> AppSettings {
        let suite = "ScreenshotClipboardContentTests.\(UUID())"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.playShutterSound = false
        return settings
    }

    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        return pasteboard
    }

    private func makeCaptureResult(
        width: Int = 8,
        height: Int = 6,
        timestamp: Date = Date(timeIntervalSince1970: 1_800),
        pixelScale: CGFloat? = nil
    ) throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: width, height: height),
            windowName: "Terminal",
            appName: "Agent",
            timestamp: timestamp,
            displayID: 1,
            pixelScale: pixelScale
        )
    }
}
