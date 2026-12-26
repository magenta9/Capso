import AppKit
import AnnotationKit
import CaptureKit
import Carbon.HIToolbox
import Observation
@testable import RecordingKit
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
        capture.previewStack.historyPanel?.close()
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
        XCTAssertNil(capture.previewStack.historyPanel)
        let id = UUID()
        let first = capture.showQuickAccess(for: try result(.window, at: 10), captureID: id)
        let second = capture.showQuickAccess(for: try result(.area, at: 20), captureID: UUID())
        first.onShowHistory?()
        let panel = try XCTUnwrap(capture.previewStack.historyPanel)
        XCTAssertEqual(panel.selectedID, id)
        panel.close()
        XCTAssertNil(capture.previewStack.historyPanel)
        second.requestClose()
        first.requestClose()
        capture.showScreenshotHistory()
        XCTAssertEqual(capture.previewStack.historyPanel?.selectedID, id)
        await capture.withQuickAccessHidden {
            XCTAssertNil(self.capture.previewStack.historyPanel)
            self.capture.showScreenshotHistory()
            XCTAssertNil(self.capture.previewStack.historyPanel)
        }
        capture.showScreenshotHistory()
        XCTAssertNotNil(capture.previewStack.historyPanel)
        capture.clearScreenshotHistory()
        XCTAssertNil(capture.previewStack.historyPanel)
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

    func testRestoredFailureResizesAfterLayoutAndKeepsHistoryAligned() throws {
        let id = UUID()
        let card = capture.showQuickAccess(
            for: try result(.window, at: 1), captureID: id, pasteboard: board, isAutoSavePending: true
        )
        let controls = try XCTUnwrap(card.accessoryPanel)
        let original = card.frame.size
        card.finishAutoSave(file: nil, failureReason: "disk")
        capture.restoreScreenshot(id)

        let resized = expectation(forNotification: NSWindow.didResizeNotification, object: card)
        card.contentView?.needsLayout = true
        card.layoutIfNeeded()
        XCTAssertEqual(card.frame.size, original)
        XCTAssertEqual(card.expandedSize, original)

        wait(for: [resized], timeout: 2)
        XCTAssertGreaterThan(card.frame.height, original.height)
        XCTAssertEqual(card.frame.size, card.expandedSize)
        XCTAssertTrue(controls.isVisible)
        XCTAssertEqual(controls.frame, card.accessoryFrame)
    }

    func testImmediateRecoverySkipsTheMeasuredFailureHeight() throws {
        let card = capture.showQuickAccess(
            for: try result(.window, at: 1), captureID: UUID(), pasteboard: board, isAutoSavePending: true
        )
        let original = card.frame
        let resize = try XCTUnwrap(card.onResize)
        card.onResize = {
            XCTFail("A recovered card must not expand for the previous failure")
            resize()
        }
        card.finishAutoSave(file: nil, failureReason: "disk")
        card.contentView?.needsLayout = true
        card.layoutIfNeeded()
        card.delivery.clearFailure()

        drainHeightChanges()
        XCTAssertEqual(card.frame, original)
        XCTAssertEqual(card.expandedSize, original.size)
    }

    func testRemovedCardIgnoresPendingAndLateHeightMeasurements() throws {
        for measureBeforeRemoval in [true, false] {
            let card = capture.showQuickAccess(
                for: try result(.window, at: 1), captureID: UUID(), pasteboard: board, isAutoSavePending: true
            )
            defer { card.close() }
            let original = card.frame
            card.finishAutoSave(file: nil, failureReason: "disk")
            if measureBeforeRemoval {
                card.contentView?.needsLayout = true
                card.layoutIfNeeded()
            }
            XCTAssertTrue(capture.previewStack.remove(card))
            card.orderOut(nil)
            card.contentView?.needsLayout = true
            card.layoutIfNeeded()
            drainHeightChanges()
            XCTAssertFalse(card.isVisible)
            XCTAssertEqual(card.frame, original)
            XCTAssertEqual(card.expandedSize, original.size)
        }
    }

    private func drainHeightChanges() {
        let drained = expectation(description: "Pending measurements delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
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

    func testOpenHistoryReconcilesSelectionWhenHiddenPreviewDeliveryEvictsTheOldestShot() async throws {
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        let oldest = capture.rememberScreenshot(try result(.window, at: 0))
        let remaining = capture.rememberScreenshot(try result(.window, at: 1))
        for index in 2..<20 {
            capture.rememberScreenshot(try result(.area, at: TimeInterval(index)))
        }
        let delivery = capture.deliverCaptureResultAsync(try result(.area, at: 20), action: .default)
        capture.screenshotHistory.markClosed(oldest.id)
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = try XCTUnwrap(capture.prepareScreenshotHistory(on: screen))
        let filter = try XCTUnwrap(panel.contentView?.accessibilityChildren()?.compactMap {
            $0 as? NSAccessibilityProtocol
        }.first { $0.accessibilityLabel() == String(localized: "Window") })
        _ = filter.accessibilityPerformPress()
        XCTAssertEqual(panel.selectedID, oldest.id)
        await delivery.value
        XCTAssertNil(capture.screenshotHistory[oldest.id])
        XCTAssertTrue(filter.isAccessibilitySelected())
        XCTAssertEqual(panel.selectedID, remaining.id)

        // Exercise the normal restore callback, keeping the resulting card off the desktop.
        XCTAssertFalse(capture.previewStack.beginCapture())
        defer {
            capture.closeAllQuickAccess()
            _ = capture.previewStack.endCapture()
        }
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return)
        )))
        XCTAssertNil(capture.previewStack.historyPanel)
        XCTAssertEqual(capture.quickAccessWindows.first?.historyID, remaining.id)
    }

    func testOpenHistoryRefreshesARevisionWithoutChangingTheSelection() throws {
        let original = capture.rememberScreenshot(try result(.window, at: 1))
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = try XCTUnwrap(capture.prepareScreenshotHistory(on: screen))
        capture.rememberScreenshot(try result(.area, at: 2))
        let editing = capture.historyEditing(for: original.result, id: original.id)
        let document = AnnotationDocument(imageSize: original.result.captureRect.size)
        document.addObject(RectangleObject(rect: CGRect(x: 1, y: 1, width: 10, height: 10)))
        let edits = ScreenshotEdits(
            sourceImage: original.result.image, document: document, beautify: BeautifySettings(), outputSize: nil
        )
        editing.commit(.init(image: try result(.window, at: 1, width: 441).image, edits: edits), .delivered(nil))
        XCTAssertEqual(panel.selectedID, original.id)
        let labels = try XCTUnwrap(panel.accessibilityChildren()?.compactMap {
            ($0 as? NSAccessibilityProtocol)?.accessibilityLabel()
        })
        XCTAssertTrue(labels.contains { $0.contains("441 × 200 px") && $0.contains(String(localized: "Annotated")) })
        XCTAssertTrue(labels.contains { $0.contains("320 × 200 px") })
        capture.clearScreenshotHistory()
        XCTAssertNil(capture.previewStack.historyPanel)
    }

    func testOpenHistoryRefreshesAnnotationStatusWhenEditsReuseTheExport() throws {
        let entry = capture.rememberScreenshot(try result(.area, at: 1))
        let panel = try XCTUnwrap(capture.prepareScreenshotHistory(on: XCTUnwrap(NSScreen.main)))
        let thumbnail = try XCTUnwrap(panel.accessibilityChildren()?.compactMap {
            $0 as? NSAccessibilityProtocol
        }.first { $0.accessibilityLabel()?.contains("320 × 200 px") == true })
        let annotated = String(localized: "Annotated")
        XCTAssertFalse(try XCTUnwrap(thumbnail.accessibilityLabel()).contains(annotated))

        let document = AnnotationDocument(imageSize: entry.result.captureRect.size)
        document.addObject(RectangleObject(rect: CGRect(x: 4, y: 6, width: 20, height: 30)))
        let edits = ScreenshotEdits(
            sourceImage: entry.result.image, document: document, beautify: .init(), outputSize: nil
        )
        let editing = capture.historyEditing(for: entry.result, id: entry.id)
        editing.commit(.init(image: entry.result.image, edits: edits), .delivered(nil))

        XCTAssertEqual(capture.screenshotHistory[entry.id]?.exportID, entry.exportID)
        XCTAssertEqual(panel.selectedID, entry.id)
        XCTAssertTrue(try XCTUnwrap(thumbnail.accessibilityLabel()).contains(annotated))
    }

    func testConfirmedRestartKeepsHistoryClosedUntilOneEscapeRestoresTheTake() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }
        capture.overlaySessionArbiter = arbiter
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        recording.overlaySessionArbiter = arbiter
        settings.showCountdown = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        settings.highlightClicks = false
        settings.recordingAutoCopy = false
        let source = try RecordingVideoFixture.make(timescale: 24)
        let original = try Data(contentsOf: source)
        defer {
            recording.recorder.state = .idle
            recording.cancelPendingRecordingFlowForTesting()
            recording.hideRecordingUIForTesting()
            try? FileManager.default.removeItem(at: source)
        }
        recording.copyRecordingFile = { _ in XCTFail("Restart must not copy the take"); return false }
        recording.preflightLowDiskConfirmationForTesting = { true }
        recording.startRecorderForTesting = { [weak recording] _, _ in recording?.recorder.state = .recording }
        recording.stopRecorderForTesting = { [weak recording] in
            recording?.recorder.state = .idle
            return RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        }
        XCTAssertTrue(recording.startRecordingFlow(
            withSelectedArea: CGRect(x: 40, y: 40, width: 640, height: 360), screen: screen
        ))
        let setup = try XCTUnwrap(recording.toolbarWindowForTesting)
        recording.startRecordingForTesting(setup.toolbarState.request())
        await recording.recordingStartupTaskForTesting?.value
        let controls = try XCTUnwrap(recording.controlsWindowForTesting)
        XCTAssertNil(arbiter.activeKind)
        let card = capture.presentQuickAccess(capture.rememberScreenshot(try result(.area, at: 1)))
        capture.showScreenshotHistory()
        let previous = try XCTUnwrap(capture.previewStack.historyPanel)

        settings.showCountdown = true
        let restarting = expectation(description: "Restart enters preflight")
        recording.preflightLowDiskConfirmationForTesting = { [weak capture] in
            XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
            XCTAssertNil(capture?.previewStack.historyPanel)
            restarting.fulfill()
            return true
        }
        recording.startRecorderForTesting = { _, _ in
            XCTFail("Escape should cancel the restart")
            throw CancellationError()
        }
        recording.confirmDiscardForTesting(.restart)
        try XCTUnwrap(controls.state.onConfirmDiscard)()
        await fulfillment(of: [restarting], timeout: 3)
        XCTAssertEqual(recording.cockpitPanelForTesting?.state.phase, .countdown)
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
        XCTAssertFalse(previous.isVisible)
        previous.close()
        capture.showScreenshotHistory()
        XCTAssertNil(capture.previewStack.historyPanel, "Menu must not reopen history")
        capture.previewStack.historyPanel?.close()
        try XCTUnwrap(card.onShowHistory)()
        XCTAssertNil(capture.previewStack.historyPanel, "Card must not reopen history")

        let restored = expectation(description: "Previous take returned to preview")
        withObservationTracking { _ = recording.recordingPreviewWindow } onChange: { restored.fulfill() }
        let token = recording.recordingSessionTokenForTesting
        let monitor = recording.escapeMonitorForTesting
        let key = RecordingEscapeMonitor.escapeKeyCode
        XCTAssertTrue(monitor.isRoutingActive)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: key, isRepeat: false), .consumeAndCancel)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: key, isRepeat: true), .swallow)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: key, isRepeat: false), .swallow)
        await fulfillment(of: [restored], timeout: 5)
        XCTAssertEqual(recording.recordingSessionTokenForTesting, token + 1)
        XCTAssertFalse(monitor.isRoutingActive)
        XCTAssertNil(arbiter.activeKind)
        XCTAssertEqual(recording.openPreviewCountForTesting, 1)
        let preview = try XCTUnwrap(recording.recordingPreviewWindow)
        XCTAssertEqual(try Data(contentsOf: source), original)
        capture.showScreenshotHistory()
        XCTAssertNotNil(capture.previewStack.historyPanel)
        preview.requestClose()
        preview.onDiscard?()
    }

    func testBlockedRestartReturnsThePreviousTakeWithoutDisplacingTheCurrentOwner() async throws {
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }
        let owner = try XCTUnwrap(arbiter.acquire(kind: .capture, canYield: { false }) {
            XCTFail("Restart must not preempt the current capture")
        })
        capture.overlaySessionArbiter = arbiter
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        recording.overlaySessionArbiter = arbiter
        settings.recordingAutoCopy = false
        let source = try RecordingVideoFixture.make(timescale: 24)
        let original = try Data(contentsOf: source)
        defer {
            recording.hideRecordingUIForTesting()
            try? FileManager.default.removeItem(at: source)
        }
        recording.preflightLowDiskConfirmationForTesting = {
            XCTFail("A refused restart must stop before preflight")
            return false
        }
        recording.startRecorderForTesting = { _, _ in throw CancellationError() }
        recording.toggleTeleprompter()
        XCTAssertNotNil(recording.teleprompterWindowForTesting)
        recording.requestCameraAccessAndStartForTesting = {}
        let cameraStarted = await recording.handleCameraToggled(enabled: true, deviceID: "mock-camera")
        XCTAssertTrue(cameraStarted)
        XCTAssertNotNil(recording.cameraPiPWindowForTesting)
        let restored = expectation(description: "Refused restart returns the previous take")
        withObservationTracking { _ = recording.recordingPreviewWindow } onChange: { restored.fulfill() }
        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4), completion: .preview, cameraEnabled: false,
            cameraDeviceID: nil, micEnabled: false, microphoneDeviceID: nil, systemAudioEnabled: false
        )
        let take = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))
        recording.restartAfterStop(take, request: request)
        await fulfillment(of: [restored], timeout: 5)
        XCTAssertTrue(arbiter.activeHandle === owner)
        XCTAssertNil(recording.cockpitPanelForTesting)
        XCTAssertNil(recording.teleprompterWindowForTesting)
        XCTAssertNil(recording.cameraPiPWindowForTesting)
        XCTAssertNil(recording.standaloneCameraOverlayTaskForTesting)
        XCTAssertFalse(recording.escapeMonitorForTesting.isRoutingActive)
        let preview = try XCTUnwrap(recording.recordingPreviewWindow)
        XCTAssertEqual(try Data(contentsOf: source), original)
        preview.requestClose()
        preview.onDiscard?()
    }

    func testRecordingPreflightClosesHistoryEvenWithoutAnOutsideClick() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let arbiter = OverlaySessionArbiter()
        arbiter.isModalBlocked = { false }
        capture.overlaySessionArbiter = arbiter
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        recording.overlaySessionArbiter = arbiter
        let original = capture.rememberScreenshot(try result(.window, at: 1))
        let card = QuickAccessWindow(result: original.result, settings: settings, screen: screen)
        defer { card.close() }
        let panel = try XCTUnwrap(capture.prepareScreenshotHistory(on: screen))
        arbiter.isModalBlocked = { true }
        recording.startRecordingFlow()
        XCTAssertTrue(capture.previewStack.historyPanel === panel)
        arbiter.isModalBlocked = { false }

        // Cancel synchronously, before the deferred selection UI can be presented.
        recording.startRecordingFlow()
        let active = arbiter.activeKind
        let previous = capture.previewStack.historyPanel
        let fromMenu = capture.prepareScreenshotHistory(on: screen)
        let fromCard = capture.prepareScreenshotHistory(on: screen, from: card)
        recording.cancelPendingRecordingFlowForTesting()

        XCTAssertEqual(active, .recordingPreFlight)
        XCTAssertNil(previous)
        XCTAssertNil(fromMenu)
        XCTAssertNil(fromCard)
        XCTAssertTrue(capture.hasScreenshotHistory)
        let reopened = try XCTUnwrap(capture.prepareScreenshotHistory(on: screen))
        XCTAssertFalse(reopened === panel)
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
