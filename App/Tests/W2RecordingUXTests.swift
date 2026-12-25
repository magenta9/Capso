import AppKit
import AVFoundation
@testable import CameraKit
import CaptureKit
import os
@testable import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class W2RecordingUXTests: XCTestCase {

    // MARK: - 1. Interactive Selection Border Resize & Move

    func testSelectionBorderHitTestCornersEdgesRimAndClickThroughInterior() {
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        // 4 corners
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 400), selectionRect: rect), .resize(.topLeft))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 400), selectionRect: rect), .resize(.topRight))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 100), selectionRect: rect), .resize(.bottomRight))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 100), selectionRect: rect), .resize(.bottomLeft))

        // 4 edge midpoints
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 400), selectionRect: rect), .resize(.top))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 100), selectionRect: rect), .resize(.bottom))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 250), selectionRect: rect), .resize(.left))
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 500, y: 250), selectionRect: rect), .resize(.right))

        // Border rim between corner and midpoint triggers move
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 200, y: 400), selectionRect: rect), .move)
        XCTAssertEqual(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 100, y: 180), selectionRect: rect), .move)

        // Interior stays click-through (nil)
        XCTAssertNil(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 300, y: 250), selectionRect: rect))
        XCTAssertNil(SelectionBorderGeometry.hitTarget(at: CGPoint(x: 150, y: 150), selectionRect: rect))
    }

    func testSelectionBorderDragResizeAndMoveClampToScreenBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = CGRect(x: 100, y: 100, width: 400, height: 300)

        // Resize top-right outward
        let resized = SelectionBorderGeometry.applyDrag(
            target: .resize(.topRight),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 400),
            currentPoint: CGPoint(x: 620, y: 480),
            bounds: bounds
        )
        XCTAssertEqual(resized, CGRect(x: 100, y: 100, width: 520, height: 380))

        // Resize below minimum clamps to minSelectionSize
        let tiny = SelectionBorderGeometry.applyDrag(
            target: .resize(.right),
            initialRect: initial,
            startPoint: CGPoint(x: 500, y: 250),
            currentPoint: CGPoint(x: 105, y: 250),
            bounds: bounds
        )
        XCTAssertEqual(tiny.width, SelectionBorderGeometry.minSelectionSize.width)

        // Move rim past screen edge clamps within bounds
        let moved = SelectionBorderGeometry.applyDrag(
            target: .move,
            initialRect: initial,
            startPoint: CGPoint(x: 200, y: 400),
            currentPoint: CGPoint(x: 1600, y: 1200),
            bounds: bounds
        )
        XCTAssertEqual(moved.maxX, bounds.maxX)
        XCTAssertEqual(moved.maxY, bounds.maxY)
        XCTAssertEqual(moved.size, initial.size)
    }

    func testSelectionBorderUpdateSyncsCoordinatorRectTargetAndToolbar() throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)

        let initialViewRect = CGRect(x: 100, y: 100, width: 400, height: 300)
        coordinator.startRecordingFlow(withSelectedArea: initialViewRect, screen: screen)

        let border = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(border.ignoresMouseEvents)
        XCTAssertFalse(border.canBecomeKey)
        XCTAssertFalse(border.canBecomeMain)
        XCTAssertFalse(border.hidesOnDeactivate)

        let updatedGlobalRect = CGRect(
            x: screen.frame.origin.x + 140,
            y: screen.frame.origin.y + 160,
            width: 640,
            height: 360
        )
        coordinator.handleInteractiveSelectionBorderChanged(updatedGlobalRect, on: screen, persistLastArea: true)

        XCTAssertEqual(toolbar.toolbarState.sourceSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(coordinator.selectedRectForTesting.size, CGSize(width: 640, height: 360))
        XCTAssertEqual(
            coordinator.selectedTargetForTesting,
            .displayArea(displayID: screen.displayID, rect: coordinator.selectedRectForTesting)
        )
        XCTAssertEqual(
            settings.lastRecordingArea,
            .area(rect: CGRect(x: 140, y: 160, width: 640, height: 360), screenID: screen.displayID)
        )
    }

    // MARK: - 2. Teleprompter & Codec

    func testToolbarPersistsVideoCodecAndPassesCodecToRecorder() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false

        let state = RecordingToolbarState(
            settings: settings,
            availableMicDeviceIDs: [],
            defaultMicDeviceID: nil
        )
        let desiredCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
        state.codec = desiredCodec
        XCTAssertEqual(settings.recordingVideoCodec, desiredCodec)

        let req = state.request()
        XCTAssertEqual(req.codec, desiredCodec)

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )

        var capturedConfig: RecordingConfig?
        var capturedExcludes: [CGWindowID] = []
        coordinator.startRecorderForTesting = { config, excludeIDs in
            capturedConfig = config
            capturedExcludes = excludeIDs
        }

        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        XCTAssertEqual(teleprompter.sharingType, .none)

        let toolbarReq = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.startRecordingForTesting(toolbarReq)
        await coordinator.recordingStartupTaskForTesting?.value

        let config = try XCTUnwrap(capturedConfig)
        XCTAssertEqual(
            config.target,
            .displayArea(displayID: screen.displayID, rect: coordinator.selectedRectForTesting)
        )
        XCTAssertEqual(config.codec, desiredCodec)
        // Teleprompter sets `sharingType = .none`, AND must remain in `excludeWindowIDs`
        // so `SCContentFilter(excludingWindows:)` explicitly excludes it whenever ScreenCaptureKit
        // lists it (while `ScreenRecorder.retryableExcludedWindowIDs` skips futile startup retries).
        XCTAssertTrue(capturedExcludes.contains(CGWindowID(teleprompter.windowNumber)))
        coordinator.hideRecordingUIForTesting()
    }

    func testTeleprompterPersistenceSpacePauseResumeAndTopCenterSnap() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "Hello viewers, welcome to Capso."
        settings.teleprompterFontSize = 28
        settings.teleprompterSpeed = 60

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let window = TeleprompterWindow(screen: screen, settings: settings)
        defer { window.close() }

        XCTAssertEqual(window.sharingType, .none)
        XCTAssertEqual(window.minSize, TeleprompterWindow.minimumSize)
        for editing in [true, false] {
            window.state.isEditing = editing
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            window.setFrame(NSRect(x: 0, y: 0, width: 380, height: 1), display: true)
            XCTAssertEqual(window.contentMinSize, TeleprompterWindow.minimumSize)
            XCTAssertGreaterThanOrEqual(window.frame.height, TeleprompterWindow.minimumSize.height)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(window.contentView?.subviews.first).bounds.height, 150)
        }
        XCTAssertEqual(window.state.scriptText, "Hello viewers, welcome to Capso.")
        XCTAssertEqual(window.state.fontSize, 28)
        XCTAssertEqual(window.state.scrollSpeed, 60)
        XCTAssertFalse(window.state.isEditing)
        XCTAssertFalse(window.state.isScrolling)

        // Mutating state persists back to AppSettings
        window.state.scriptText = "Updated script line"
        window.state.fontSize = 32
        window.state.scrollSpeed = 80
        XCTAssertEqual(settings.teleprompterText, "Updated script line")
        XCTAssertEqual(settings.teleprompterFontSize, 32)
        XCTAssertEqual(settings.teleprompterSpeed, 80)

        // Space toggles scrolling when not editing
        let spaceEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))
        window.keyDown(with: spaceEvent)
        XCTAssertTrue(window.state.isScrolling)

        window.state.maxScrollOffset = 200
        window.state.advanceScroll(byDeltaTime: 1.0)
        XCTAssertEqual(window.state.scrollOffset, 80, accuracy: 0.01)

        // Space again pauses
        window.keyDown(with: spaceEvent)
        XCTAssertFalse(window.state.isScrolling)

        // Snap to top-center near webcam geometry
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let snapped = TeleprompterWindow.topCenterFrame(size: NSSize(width: 540, height: 220), visibleFrame: visible)
        XCTAssertEqual(snapped.midX, visible.midX, accuracy: 0.5)
        XCTAssertEqual(snapped.maxY, visible.maxY - 6, accuracy: 0.5)
    }

    func testRepeatedStopDoesNotClearTheTakeBeingFinalized() async throws {
        let suite = "Stopping.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let coordinator = RecordingCoordinator(settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }
        let token = coordinator.recordingSessionTokenForTesting
        coordinator.recorder.state = .stopping
        coordinator.stopRecording()
        await Task { @MainActor in }.value
        XCTAssertEqual(coordinator.recordingSessionTokenForTesting, token)
        XCTAssertEqual(coordinator.recorder.state, .stopping)
    }

    func testRecordingPreviewPlaybackToggle() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let source = try RecordingVideoFixture.make(timescale: 24)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: source, duration: 0.25, format: .video, size: CGSize(width: 160, height: 120))

        _ = await coordinator.finishRecording(result, completion: .preview)
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)

        // Inline AVPlayer playback toggle
        XCTAssertFalse(preview.state.isPlaying)
        preview.state.togglePlayback(url: source)
        XCTAssertTrue(preview.state.isPlaying)
        XCTAssertNotNil(preview.state.player)
        preview.state.togglePlayback(url: source)
        XCTAssertFalse(preview.state.isPlaying)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    // MARK: - Subtitle video selection

    func testSupportedLocalVideoFormatsForSubtitleCapture() {
        XCTAssertTrue(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/demo.mov")))
        XCTAssertTrue(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/demo.mp4")))
        XCTAssertTrue(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/demo.m4v")))
        XCTAssertTrue(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/DEMO.MP4")))
        XCTAssertFalse(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/photo.png")))
        XCTAssertFalse(ImageFileOpenRequest.isSupportedVideo(URL(fileURLWithPath: "/tmp/notes.txt")))
    }

    // MARK: - 6. Pause/Resume Coordination & HEVC Export Preservation

    func testControlsPauseResumeRoutesThroughCoordinatorAndUpdatesCockpit() async throws {
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecorderForTesting = { [weak coordinator] _, _ in
            coordinator?.recorder.state = .recording
        }

        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen)
        let request = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.startRecordingForTesting(request)
        await coordinator.recordingStartupTaskForTesting?.value

        let controls = try XCTUnwrap(coordinator.controlsWindowForTesting)
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertEqual(controls.state.phase, .active)

        controls.onPauseForTesting()
        XCTAssertEqual(coordinator.recorder.state, .paused)
        XCTAssertEqual(controls.state.phase, .paused)

        controls.onResumeForTesting()
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertEqual(controls.state.phase, .active)

        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()
    }

    func testExportOptionsPreserveHEVCCodecFromCurrentRequestAndSettings() async throws {
        try XCTSkipUnless(VideoCodec.hevc.isHardwareSupported, "Requires hardware HEVC support")
        let suite = "W2RecordingUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.recordingVideoCodec = .hevc

        let coordinator = RecordingCoordinator(settings: settings)

        // Falls back to settings.recordingVideoCodec when no active request exists
        XCTAssertEqual(coordinator.resolvedExportCodec(), .hevc)

        // Uses currentRequest.codec when set, even if settings changed afterward
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        coordinator.startRecorderForTesting = { _, _ in }

        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.codec = .hevc
        let req = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(req)
        await coordinator.recordingStartupTaskForTesting?.value

        settings.recordingVideoCodec = .h264
        XCTAssertEqual(coordinator.resolvedExportCodec(), .hevc)
        XCTAssertEqual(coordinator.resolvedExportCodec(override: .h264), .h264)

        coordinator.hideRecordingUIForTesting()
    }

    // MARK: - 7. Performance Fixes (Single-Flight Export, Border Outset, Camera Menu, KeyPress HUD, Teleprompter)

    func testFinishRecordingSingleFlightExportsOnceAcrossSaveAndClipboard() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.SingleFlight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("raw-recording-bytes".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = true

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir

        let exportCalls = OSAllocatedUnfairLock(initialState: 0)
        let exportedArtifactPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        coordinator.exportRecordingArtifact = { _, options, progress in
            exportCalls.withLock { $0 += 1 }
            try Data("exported-mp4-bytes".utf8).write(to: options.destination)
            exportedArtifactPaths.withLock { $0.append(options.destination.path) }
            progress?(1.0)
            return options.destination
        }

        var clipboardFiles: [URL] = []
        coordinator.copyRecordingFile = { url in
            clipboardFiles.append(url)
            // Verify clipboard received its own independent file inside test temp dir, never the shared staging artifact.
            XCTAssertTrue(url.path.hasPrefix(clipboardDir.path))
            let sharedPaths = exportedArtifactPaths.withLock { $0 }
            XCTAssertFalse(sharedPaths.contains(url.path))
            return FileManager.default.fileExists(atPath: url.path)
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 2.0,
            format: .video,
            size: CGSize(width: 1280, height: 720)
        )
        let savedURL = await coordinator.finishRecording(
            result,
            completion: .save
        )

        let unwrappedSaved = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.path))
        XCTAssertEqual(exportCalls.withLock { $0 }, 1, "Save + auto-copy must share a single export")
        XCTAssertEqual(clipboardFiles.count, 1)
        let clipboardFile = try XCTUnwrap(clipboardFiles.first)
        XCTAssertNotEqual(clipboardFile, unwrappedSaved)
        XCTAssertEqual(try Data(contentsOf: clipboardFile), try Data(contentsOf: unwrappedSaved))
        XCTAssertEqual(
            NSPasteboard.general.changeCount,
            initialPasteboardChangeCount,
            "Unit tests must never touch the developer's real system clipboard"
        )
    }

    // MARK: - 8. Cross-Review Fixes (STD-4, STD-5, STD-7, ARCH-3, ARCH-4, ARCH-5, ARCH-7, ARCH-15, Teleprompter Debounce)

    func testEscapeMonitorSuppressesHeldRepeatsUntilKeyUpAndTimeoutAndRespectsModals() async throws {
        var cancelCount = 0
        var modalActive = false
        var escapeHeld = true

        let monitor = RecordingEscapeMonitor {
            cancelCount += 1
        }
        monitor.isModalOrSheetActive = { modalActive }
        monitor.isEscapeKeyStillPressed = { escapeHeld }
        monitor.repeatSuppressionTimeout = 0.15
        monitor.repeatSuppressionPollInterval = 0.03

        // 1. STD-5: Active modal window or attached sheet always receives Escape.
        monitor.start()
        modalActive = true
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .passThrough
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(monitor.suppressingHeldEscape)

        // 2. STD-4: Consuming Escape arms held-repeat suppression across stop() until keyUp.
        modalActive = false
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .consumeAndCancel
        )
        XCTAssertTrue(monitor.suppressingHeldEscape)
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Transition phase: stop() ends active routing, but keeps repeat suppression alive while ESC is held.
        monitor.stop()
        XCTAssertFalse(monitor.isRoutingActive)
        XCTAssertTrue(monitor.suppressingHeldEscape)

        // Held autorepeats MUST be swallowed and MUST NOT trigger another cancellation.
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: true),
            .swallow
        )
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: true),
            .swallow
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Matching keyUp disarms suppression and is swallowed; subsequent fresh ESC passes through.
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: false, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .swallow
        )
        XCTAssertFalse(monitor.suppressingHeldEscape)
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .passThrough
        )

        // 3. Safety timeout disarms suppression if keyUp is ever lost.
        monitor.start()
        XCTAssertEqual(
            monitor.handleKeyEvent(isKeyDown: true, keyCode: RecordingEscapeMonitor.escapeKeyCode, isRepeat: false),
            .consumeAndCancel
        )
        monitor.stop()
        XCTAssertTrue(monitor.suppressingHeldEscape)
        escapeHeld = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(monitor.suppressingHeldEscape)
    }

    func testPreflightConfirmationPausesEscapeRoutingAndCountdownResumesPriority() throws {
        let suite = "W2RecordingUXTests.PreflightEsc.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = true

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen)
        XCTAssertTrue(coordinator.escapeMonitorForTesting.isRoutingActive)

        // Open teleprompter in edit mode so we can verify countdown still takes Escape priority over it.
        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        teleprompter.state.isEditing = true

        var routingDuringDiskCheck: Bool?
        var routingDuringInputCheck: Bool?
        coordinator.preflightLowDiskConfirmationForTesting = { [weak coordinator] in
            routingDuringDiskCheck = coordinator?.escapeMonitorForTesting.isRoutingActive
            return true
        }
        coordinator.preflightKeyPressPermissionForTesting = { [weak coordinator] in
            routingDuringInputCheck = coordinator?.escapeMonitorForTesting.isRoutingActive
            return .continueWithoutOverlay
        }

        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let request = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(request)

        XCTAssertEqual(routingDuringDiskCheck, false, "Escape routing must be paused during low-disk confirmation")
        XCTAssertEqual(routingDuringInputCheck, false, "Escape routing must be paused during Input Monitoring confirmation")
        XCTAssertTrue(
            coordinator.escapeMonitorForTesting.isRoutingActive,
            "Escape routing must resume once entering countdown"
        )

        // Pressing Escape during countdown cancels the countdown first instead of merely exiting teleprompter editing.
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertFalse(coordinator.escapeMonitorForTesting.isRoutingActive)
        XCTAssertNil(coordinator.selectedTargetForTesting)
    }

    func testStopRecordingFreezesDeliveryConfigurationBeforeAwaitingRecorderStop() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.FrozenStop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let dirBefore = tempDir.appendingPathComponent("before", isDirectory: true)
        let dirAfter = tempDir.appendingPathComponent("after", isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: dirBefore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirAfter, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("mov-bytes".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let expectedFrozenCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(dirBefore)
        settings.recordingCompletion = .save
        settings.recordingVideoCodec = expectedFrozenCodec
        settings.recordingAutoCopy = true

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir

        let exportedCodecs = OSAllocatedUnfairLock<[VideoCodec]>(initialState: [])
        coordinator.exportRecordingArtifact = { _, options, progress in
            exportedCodecs.withLock { $0.append(options.codec) }
            try Data("exported".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        var copiedFiles: [URL] = []
        coordinator.copyRecordingFile = { url in
            copiedFiles.append(url)
            return true
        }

        var resumeStop: CheckedContinuation<RecordingResult, Error>?
        coordinator.stopRecorderForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                resumeStop = continuation
            }
        }

        var afterStopCalled = false
        coordinator.stopRecording {
            afterStopCalled = true
        }

        // Wait until stopActiveRecording is suspended inside stopRecorderForTesting().
        let waitDeadline = Date(timeIntervalSinceNow: 2.0)
        while resumeStop == nil && Date() < waitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(resumeStop)

        // Mutate every delivery setting while stopRecording() is awaiting writer finalization.
        settings.setExportLocation(dirAfter)
        settings.recordingCompletion = .preview
        settings.recordingVideoCodec = .h264
        settings.recordingAutoCopy = false

        resumeStop?.resume(returning: RecordingResult(
            fileURL: source,
            duration: 1.5,
            format: .video,
            size: CGSize(width: 640, height: 360)
        ))

        let finishDeadline = Date(timeIntervalSinceNow: 3.0)
        while !afterStopCalled && Date() < finishDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(afterStopCalled)

        // Verify ALL delivery outputs used the pre-stop frozen configuration!
        let savedBeforeFiles = try FileManager.default.contentsOfDirectory(atPath: dirBefore.path)
        let savedAfterFiles = try FileManager.default.contentsOfDirectory(atPath: dirAfter.path)
        XCTAssertEqual(savedBeforeFiles.count, 1, "Saved recording must land in pre-stop frozen exportLocation")
        XCTAssertTrue(savedAfterFiles.isEmpty)
        XCTAssertEqual(exportedCodecs.withLock { $0 }, [expectedFrozenCodec])
        XCTAssertEqual(copiedFiles.count, 1, "Pre-stop auto-copy must still run")
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testDirectSaveCleansSourceWithoutAutomaticCopy() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.DirectSave.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("raw-recording".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.exportRecordingArtifact = { _, options, progress in
            try Data("exported-mp4".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 640, height: 360)
        )
        let savedURL = await coordinator.finishRecording(result, completion: .save)
        let unwrappedSaved = try XCTUnwrap(savedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: source.path),
            "Source MOV must be deleted after a successful direct save"
        )

        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testDeliverySessionCopiesOffMainThreadHoldsLeaseOnInvalidateAndMulticastsProgress() async throws {
        let suite = "W2RecordingUXTests.DeliverySession.\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("source-bytes".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Verify cloneOrCopyItemAsync executes off MainActor (ARCH-4).
        let asyncDest = tempDir.appendingPathComponent("cloned.mov")
        try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: asyncDest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: asyncDest.path))

        // 2. Verify multicast progress forwarding + invalidate cancels in-flight exports before deleting staging dir (ARCH-15).
        let exportEntered = OSAllocatedUnfairLock(initialState: false)
        let exportCancelled = OSAllocatedUnfairLock(initialState: false)
        let releaseExport = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

        let progressSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, progress in
                exportEntered.withLock { $0 = true }
                await withCheckedContinuation { continuation in
                    releaseExport.withLock { $0 = continuation }
                }
                progress?(0.25)
                progress?(0.75)
                try Data("shared-mp4".utf8).write(to: options.destination)
                progress?(1.0)
                return options.destination
            }
        )

        let progressA = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let progressB = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let callerA = Task {
            try await progressSession.sharedArtifactURL(format: .video, codec: .h264) { value in
                progressA.withLock { $0.append(value) }
            }
        }
        let enteredDeadline = Date(timeIntervalSinceNow: 2.0)
        while !exportEntered.withLock({ $0 }) && Date() < enteredDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let callerB = Task {
            try await progressSession.sharedArtifactURL(format: .video, codec: .h264) { value in
                progressB.withLock { $0.append(value) }
            }
        }
        await Task.yield()
        releaseExport.withLock { $0 }?.resume()

        func waitForStagingDirectoryRemoval(_ directory: URL) async throws {
            let deadline = Date(timeIntervalSinceNow: 2.0)
            while FileManager.default.fileExists(atPath: directory.path) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        let urlA = try await callerA.value
        let urlB = try await callerB.value
        XCTAssertEqual(urlA, urlB)
        XCTAssertEqual(progressA.withLock { $0 }, [0.25, 0.75, 1.0])
        XCTAssertEqual(progressB.withLock { $0 }, [0.25, 0.75, 1.0], "Coalesced caller must receive multicast progress updates")
        progressSession.invalidate()
        try await waitForStagingDirectoryRemoval(progressSession.stagingDirectoryForTesting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: progressSession.stagingDirectoryForTesting.path))

        // 3. Verify invalidate() cancels in-flight task AND waits for completion before removing stagingDirectory,
        // and verify materializeSharedArtifact holds staging lease across off-main copy.
        let copyEntered = OSAllocatedUnfairLock(initialState: false)
        let copyRanOnMain = OSAllocatedUnfairLock(initialState: true)
        let releaseCopy = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

        let leaseSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, _ in
                try Data("artifact".utf8).write(to: options.destination)
                return options.destination
            },
            fileCopier: { src, dst in
                try await Task.detached(priority: .userInitiated) {
                    copyRanOnMain.withLock { $0 = Thread.isMainThread }
                    copyEntered.withLock { $0 = true }
                    await withCheckedContinuation { continuation in
                        releaseCopy.withLock { $0 = continuation }
                    }
                    // Staging artifact MUST still exist while copy lease is active!
                    XCTAssertTrue(FileManager.default.fileExists(atPath: src.path))
                    try RecordingDeliverySession.cloneOrCopyItem(from: src, to: dst)
                }.value
            }
        )

        let materializedDest = tempDir.appendingPathComponent("materialized.mp4")
        let materializeTask = Task {
            try await leaseSession.materializeSharedArtifact(
                format: .video,
                codec: .h264,
                to: materializedDest,
                progress: nil
            )
        }
        let copyDeadline = Date(timeIntervalSinceNow: 2.0)
        while !copyEntered.withLock({ $0 }) && Date() < copyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(copyRanOnMain.withLock { $0 }, "Artifact copy must run off MainActor")

        // Call invalidate() while copy lease is active: staging directory MUST stay alive until copy finishes.
        leaseSession.invalidate()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(FileManager.default.fileExists(atPath: leaseSession.stagingDirectoryForTesting.path))

        releaseCopy.withLock { $0 }?.resume()
        try await materializeTask.value
        try await waitForStagingDirectoryRemoval(leaseSession.stagingDirectoryForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: materializedDest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaseSession.stagingDirectoryForTesting.path))

        // 4. Verify invalidate() cancels an in-flight export and waits for it before deleting staging directory.
        let cancelExportStarted = OSAllocatedUnfairLock(initialState: false)
        let cancelSession = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, _ in
                cancelExportStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    exportCancelled.withLock { $0 = true }
                    throw error
                }
                return options.destination
            }
        )
        let inFlightExport = Task {
            try await cancelSession.sharedArtifactURL(format: .video, codec: .h264, progress: nil)
        }
        let cancelStartDeadline = Date(timeIntervalSinceNow: 2.0)
        while !cancelExportStarted.withLock({ $0 }) && Date() < cancelStartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        cancelSession.invalidate()
        _ = await inFlightExport.result
        try await waitForStagingDirectoryRemoval(cancelSession.stagingDirectoryForTesting)
        XCTAssertTrue(exportCancelled.withLock { $0 }, "invalidate() must cancel in-flight export tasks")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelSession.stagingDirectoryForTesting.path))
    }

    func testPreviewCleansClipboardCopyTaskAndEvictsDeliverySessionOnDiscard() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.PreviewCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = try RecordingVideoFixture.make(timescale: 24)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: source)
        }

        let settings = AppSettings(defaults: defaults)
        settings.recordingAutoCopy = true

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir
        coordinator.exportRecordingArtifact = { _, options, progress in
            try Data("exported-preview-clip".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        coordinator.copyRecordingFile = { url in
            FileManager.default.fileExists(atPath: url.path)
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 0.5,
            format: .video,
            size: CGSize(width: 160, height: 120)
        )
        _ = await coordinator.finishRecording(result, completion: .preview)
        let stagingDir = try XCTUnwrap(coordinator.deliverySessionForTesting(for: source)).stagingDirectoryForTesting
        await coordinator.waitForAutomaticClipboardCopyTaskForTesting(for: source)

        XCTAssertFalse(
            coordinator.hasAutomaticClipboardCopyTaskForTesting(for: source),
            "Completed clipboard copy task handle must be cleared via defer"
        )
        XCTAssertTrue(
            coordinator.hasAutomaticClipboardCopyStateForTesting(for: source),
            "Completed clipboard copy state remains available for reuse"
        )
        XCTAssertTrue(coordinator.hasDeliverySessionForTesting(for: source))
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        preview.requestClose()
        preview.onDiscard?()
        XCTAssertFalse(coordinator.hasDeliverySessionForTesting(for: source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testToolbarStatePicksUpSwitchedSystemDefaultMicrophoneFromDeviceCatalog() async throws {
        let suite = "W2RecordingUXTests.DefaultMicSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = nil

        let activeDefaultMic = OSAllocatedUnfairLock<String?>(initialState: "mic-A")
        let catalog = CaptureDeviceCatalog(
            notificationCenter: NotificationCenter(),
            defaultMicrophoneIDProvider: { activeDefaultMic.withLock { $0 } }
        ) {
            CaptureDeviceSnapshot(
                microphones: [
                    CaptureDeviceDescriptor(id: "mic-A", name: "Built-in", isBuiltIn: true),
                    CaptureDeviceDescriptor(id: "mic-B", name: "USB Mic", isBuiltIn: false),
                ],
                defaultMicrophoneID: activeDefaultMic.withLock { $0 },
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        // Prime the stub catalog cache before constructing RecordingToolbarState.
        _ = await catalog.snapshotAsync()

        let firstToolbarState = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        XCTAssertEqual(firstToolbarState.selectedMicID, "mic-A")

        // Switch system default mic without unplugging anything.
        activeDefaultMic.withLock { $0 = "mic-B" }
        let secondToolbarState = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        XCTAssertEqual(secondToolbarState.selectedMicID, "mic-B")
    }

    func testTeleprompterDebouncesScriptPersistenceWhileEditingAndFlushesOnExitAndClose() async throws {
        let suite = "W2RecordingUXTests.TeleprompterDebounce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "Initial"

        // 1. Debounces rapid edits while editing, then commits immediately when exiting edit mode.
        let state = TeleprompterState(settings: settings, scriptPersistenceDebounceInterval: 0.25)
        state.isEditing = true
        state.scriptText = "Draft 1"
        state.scriptText = "Draft 2"
        state.scriptText = "Final Draft"
        XCTAssertEqual(settings.teleprompterText, "Initial", "Rapid keystrokes while editing must be debounced")

        state.isEditing = false
        XCTAssertEqual(settings.teleprompterText, "Final Draft", "Exiting editing must flush script immediately")

        // 2. Debounce timer commits automatically if user stays in edit mode.
        state.isEditing = true
        state.scriptText = "Auto Flushed Draft"
        XCTAssertEqual(settings.teleprompterText, "Final Draft")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(settings.teleprompterText, "Auto Flushed Draft")

        // 3. Closing TeleprompterWindow flushes pending edits immediately.
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let window = TeleprompterWindow(screen: screen, settings: settings)
        window.state.isEditing = true
        window.state.scriptText = "Saved On Close"
        XCTAssertEqual(settings.teleprompterText, "Auto Flushed Draft")
        window.close()
        XCTAssertEqual(settings.teleprompterText, "Saved On Close")
    }

    func testCameraMenuBuilderSkipsCameraSectionWhenSelectionHandlerIsNil() throws {
        let suite = "W2RecordingUXTests.CameraMenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let builder = CameraMenuBuilder(settings: settings)
        builder.onCameraSelected = nil
        let menu = builder.buildMenu()

        let titles = menu.items.map(\.title)
        XCTAssertFalse(titles.contains(String(localized: "Camera").uppercased()))
        XCTAssertFalse(titles.contains(String(localized: "None")))
        XCTAssertTrue(titles.contains(String(localized: "Shape").uppercased()))
    }

    func testTeleprompterStateCachesHasReadableTextAndKeyPressOverlayDoesNotPolluteOffsetOnAutoLayout() throws {
        let suite = "W2RecordingUXTests.HUD.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "   \n\t  "

        let teleprompterState = TeleprompterState(settings: settings)
        XCTAssertFalse(teleprompterState.hasReadableText)
        XCTAssertTrue(teleprompterState.isEditing)

        teleprompterState.scriptText = "  Hello Capso  "
        XCTAssertTrue(teleprompterState.hasReadableText)

        teleprompterState.scriptText = "\n  "
        XCTAssertFalse(teleprompterState.hasReadableText)

        // KeyPressOverlayWindow programmatic layout should not overwrite user's saved offset
        // and long continuous input should wrap onto new bezels within capture width.
        settings.keyPressOverlayOffsetX = 0.25
        settings.keyPressOverlayOffsetY = 0.25
        let recordingFrame = CGRect(x: 0, y: 0, width: 320, height: 240)
        let hud = KeyPressOverlayWindow(settings: settings, recordingFrame: recordingFrame)
        hud.show()
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.sharingType, .readOnly)
        defer { hud.hideAndClose() }

        for _ in 0..<40 {
            hud.appendChip("A", isCommand: false)
        }
        let bezelCount = hud.contentView?.subviews.count ?? 0
        XCTAssertGreaterThan(bezelCount, 1, "Rapid typing beyond single-line cap must wrap to a new bezel")
        XCTAssertLessThanOrEqual(hud.frame.width, recordingFrame.width)
        XCTAssertEqual(try XCTUnwrap(settings.keyPressOverlayOffsetX), 0.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(settings.keyPressOverlayOffsetY), 0.25, accuracy: 0.001)
    }

    // MARK: - 9. P0 #3 & #4 Regression Coverage (Active Discard Escape, IME Pass-Through, Change Area Draft, Teleprompter)

    func testEscapeDismissesActiveRecordingDiscardConfirmationAndResumesRecording() async throws {
        let suite = "W2RecordingUXTests.DiscardEsc.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startRecorderForTesting = { [weak coordinator] _, _ in
            coordinator?.recorder.state = .recording
        }

        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen)
        let request = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.startRecordingForTesting(request)
        await coordinator.recordingStartupTaskForTesting?.value

        let controls = try XCTUnwrap(coordinator.controlsWindowForTesting)
        let discardMonitor = coordinator.discardConfirmationEscapeMonitorForTesting
        discardMonitor.isModalOrSheetActive = { false }
        discardMonitor.isIMEComposing = { false }
        XCTAssertFalse(discardMonitor.isRoutingActive)
        XCTAssertEqual(coordinator.recorder.state, .recording)

        // Opening discard confirmation pauses recording and activates the scoped Escape monitor.
        coordinator.confirmDiscardForTesting(.restart)
        XCTAssertEqual(coordinator.recorder.state, .paused)
        XCTAssertNotNil(controls.state.pendingDiscard)
        XCTAssertTrue(discardMonitor.isRoutingActive)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Pressing Escape dismisses the confirmation bar, stops routing, keeps held-repeat suppression,
        // and resumes the paused recording.
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .consumeAndCancel
        )
        await Task.yield()

        XCTAssertNil(controls.state.pendingDiscard)
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertFalse(discardMonitor.isRoutingActive)
        XCTAssertTrue(discardMonitor.suppressingHeldEscape)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Held repeat is swallowed; keyUp disarms suppression and restores PiP presentation Escape eligibility.
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: true
            ),
            .swallow
        )
        XCTAssertEqual(
            discardMonitor.handleKeyEvent(
                isKeyDown: false,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .swallow
        )
        XCTAssertFalse(discardMonitor.suppressingHeldEscape)
        XCTAssertTrue(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Tearing down recording UI while confirmation is active stops the scoped Escape monitor cleanly.
        coordinator.confirmDiscardForTesting(.delete)
        XCTAssertTrue(discardMonitor.isRoutingActive)
        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()
        XCTAssertFalse(discardMonitor.isRoutingActive)
    }

    func testEscapeMonitorPassesThroughWhileIMEHasMarkedText() async throws {
        var cancelCount = 0
        var imeComposing = true
        let monitor = RecordingEscapeMonitor {
            cancelCount += 1
        }
        monitor.isModalOrSheetActive = { false }
        monitor.isIMEComposing = { imeComposing }
        monitor.start()
        defer { monitor.stop() }

        // While CJK IME composition is active (hasMarkedText() == true), Escape passes through untouched.
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: true
            ),
            .passThrough
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(monitor.suppressingHeldEscape)

        // Once composition commits or cancels (hasMarkedText() == false), Escape resumes normal routing.
        imeComposing = false
        XCTAssertEqual(
            monitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .consumeAndCancel
        )
        await Task.yield()
        XCTAssertEqual(cancelCount, 1)

        // Verify the default NSTextInputClient key-window predicate deterministically detects marked text
        // on a real NSTextView without depending on app activation / window.isKeyWindow in headless tests.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        window.contentView = textView
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(textView))

        var defaultCancelCount = 0
        let defaultMonitor = RecordingEscapeMonitor {
            defaultCancelCount += 1
        }
        defaultMonitor.isModalOrSheetActive = { false }
        defaultMonitor.keyWindowProvider = { window }
        defaultMonitor.start()
        defer { defaultMonitor.stop() }

        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(RecordingEscapeMonitor.hasActiveIMEComposition(in: window))
        XCTAssertTrue(defaultMonitor.isIMEComposing())
        XCTAssertEqual(
            defaultMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .passThrough
        )
        await Task.yield()
        XCTAssertEqual(defaultCancelCount, 0)

        textView.unmarkText()
        XCTAssertFalse(RecordingEscapeMonitor.hasActiveIMEComposition(in: window))
        XCTAssertFalse(defaultMonitor.isIMEComposing())
        XCTAssertEqual(
            defaultMonitor.handleKeyEvent(
                isKeyDown: true,
                keyCode: RecordingEscapeMonitor.escapeKeyCode,
                isRepeat: false
            ),
            .consumeAndCancel
        )
        _ = defaultMonitor.handleKeyEvent(
            isKeyDown: false,
            keyCode: RecordingEscapeMonitor.escapeKeyCode,
            isRepeat: false
        )
        await Task.yield()
        XCTAssertEqual(defaultCancelCount, 1)

        defaultMonitor.keyWindowProvider = { nil }
        XCTAssertFalse(RecordingEscapeMonitor.hasActiveIMEComposition(in: nil))
        XCTAssertFalse(defaultMonitor.isIMEComposing())
    }

    func testChangeAreaPreservesUnsavedToolbarStateAndTeleprompter() throws {
        let suite = "W2RecordingUXTests.ChangeAreaDraft.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.recordingFormat = .mp4
        settings.recordingCompletion = .preview
        settings.recordingSystemAudioEnabled = true

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        let initialToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let customVideoProfile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24)
        let customGIFProfile = RecordingProfile(format: .gif, resolution: .gif720, fps: 10)
        initialToolbar.toolbarState.format = .mp4
        initialToolbar.toolbarState.profile = customVideoProfile
        initialToolbar.toolbarState.systemAudioEnabled = false
        initialToolbar.toolbarState.format = .gif
        initialToolbar.toolbarState.profile = customGIFProfile
        initialToolbar.toolbarState.completion = .save

        // Unsaved edits must not have been written back to AppSettings yet.
        XCTAssertEqual(settings.recordingFormat, .mp4)
        XCTAssertEqual(settings.recordingCompletion, .preview)
        XCTAssertTrue(settings.recordingSystemAudioEnabled)

        // Change Area tears down and rebuilds the toolbar while preserving unsaved edits.
        coordinator.triggerChangeAreaForTesting()
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(CGRect(x: 140, y: 120, width: 520, height: 340), screen)

        let rebuiltToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(rebuiltToolbar.toolbarState.format, .gif)
        XCTAssertEqual(rebuiltToolbar.toolbarState.profile, customGIFProfile)
        XCTAssertEqual(rebuiltToolbar.toolbarState.completion, .save)
        XCTAssertFalse(rebuiltToolbar.toolbarState.systemAudioEnabled)
        rebuiltToolbar.toolbarState.format = .mp4
        XCTAssertEqual(rebuiltToolbar.toolbarState.profile, customVideoProfile)
        rebuiltToolbar.toolbarState.format = .gif

        // Open Teleprompter (with readable text so it starts in reading mode), then change area again:
        // Teleprompter must stay open and unsaved draft preserved.
        settings.teleprompterText = "Teleprompter script"
        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        XCTAssertFalse(teleprompter.state.isEditing)
        coordinator.triggerChangeAreaForTesting()
        let secondOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        secondOverlay.onAreaSelected?(CGRect(x: 160, y: 140, width: 480, height: 320), screen)

        XCTAssertTrue(coordinator.teleprompterWindowForTesting === teleprompter)
        let restoredAreaToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(restoredAreaToolbar.toolbarState.teleprompterEnabled)
        XCTAssertEqual(restoredAreaToolbar.toolbarState.format, .gif)
        XCTAssertEqual(restoredAreaToolbar.toolbarState.profile, customGIFProfile)
        XCTAssertEqual(restoredAreaToolbar.toolbarState.completion, .save)
        XCTAssertFalse(restoredAreaToolbar.toolbarState.systemAudioEnabled)

        // Cancelling discards the unsaved draft so a fresh flow reads defaults from AppSettings.
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.toolbarWindowForTesting)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        let freshToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(freshToolbar.toolbarState.format, .mp4)
        XCTAssertEqual(freshToolbar.toolbarState.completion, .preview)
        XCTAssertTrue(freshToolbar.toolbarState.systemAudioEnabled)
    }

    func testColdMicDiscoveryPlaceholderIsNotCapturedAsAuthoritativeDraftAcrossChangeArea() async throws {
        let suite = "W2RecordingUXTests.ColdMicDraft.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "mic-usb"

        let discoveryGate = DispatchSemaphore(value: 0)
        defer { discoveryGate.signal() }
        let expectedSnapshot = CaptureDeviceSnapshot(
            microphones: [
                CaptureDeviceDescriptor(id: "mic-builtin", name: "Built-in", isBuiltIn: true),
                CaptureDeviceDescriptor(id: "mic-usb", name: "USB Mic", isBuiltIn: false),
            ],
            defaultMicrophoneID: "mic-builtin",
            cameras: [],
            camerasIncludingContinuity: []
        )
        let catalog = CaptureDeviceCatalog(
            notificationCenter: NotificationCenter(),
            defaultMicrophoneIDProvider: { "mic-builtin" }
        ) {
            _ = discoveryGate.wait(timeout: .now() + 5)
            return expectedSnapshot
        }

        // 1. Cold start before discovery finishes: initial toolbar holds a disabled placeholder.
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.deviceCatalogForTesting = catalog
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300),
            screen: screen
        )
        let coldToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(coldToolbar.toolbarState.micEnabled, "Cold start placeholder starts disabled until discovery completes")
        XCTAssertNil(coldToolbar.toolbarState.selectedMicID)
        XCTAssertFalse(coldToolbar.toolbarState.draftSnapshot().hasResolvedMicSelection)

        // 2. User triggers Change Area while discovery is STILL pending; discovery completes DURING reselection.
        coordinator.triggerChangeAreaForTesting()
        discoveryGate.signal()
        let warmed = await catalog.snapshotAsync()
        XCTAssertEqual(warmed.microphones.map(\.id), ["mic-builtin", "mic-usb"])

        // 3. Rebuilt toolbar after area selection must restore the user's saved enabled microphone,
        // NOT the cold disabled placeholder.
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(CGRect(x: 120, y: 120, width: 420, height: 320), screen)
        let rebuiltToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(rebuiltToolbar.toolbarState.micEnabled)
        XCTAssertEqual(rebuiltToolbar.toolbarState.selectedMicID, "mic-usb")
        XCTAssertTrue(rebuiltToolbar.toolbarState.draftSnapshot().hasResolvedMicSelection)

        // 4. Discovery completing AFTER rebuild (still cold when rebuilt) also restores saved mic intent.
        let stillColdGate = DispatchSemaphore(value: 0)
        defer { stillColdGate.signal() }
        let stillColdCatalog = CaptureDeviceCatalog(
            notificationCenter: NotificationCenter(),
            defaultMicrophoneIDProvider: { "mic-builtin" }
        ) {
            _ = stillColdGate.wait(timeout: .now() + 5)
            return expectedSnapshot
        }
        let firstColdState = RecordingToolbarState(settings: settings, deviceCatalog: stillColdCatalog)
        let coldDraft = firstColdState.draftSnapshot()
        XCTAssertFalse(coldDraft.hasResolvedMicSelection)
        let rebuiltColdState = RecordingToolbarState(
            settings: settings,
            initialDraft: coldDraft,
            deviceCatalog: stillColdCatalog
        )
        XCTAssertFalse(rebuiltColdState.micEnabled)
        rebuiltColdState.applyInitialDeviceSnapshotIfNeeded(expectedSnapshot)
        XCTAssertTrue(rebuiltColdState.micEnabled)
        XCTAssertEqual(rebuiltColdState.selectedMicID, "mic-usb")

        // 5. Conversely, if the user explicitly disables the microphone during cold discovery,
        // that explicit choice IS authoritative and survives Change Area even after discovery completes.
        let explicitOffState = RecordingToolbarState(settings: settings, deviceCatalog: stillColdCatalog)
        explicitOffState.markUserModifiedMicSelection()
        explicitOffState.micEnabled = false
        explicitOffState.selectedMicID = nil
        let explicitOffDraft = explicitOffState.draftSnapshot()
        XCTAssertTrue(explicitOffDraft.userModifiedMicSelection)
        XCTAssertTrue(explicitOffDraft.hasResolvedMicSelection)

        let rebuiltAfterExplicitOff = RecordingToolbarState(
            settings: settings,
            initialDraft: explicitOffDraft,
            deviceCatalog: catalog
        )
        XCTAssertFalse(rebuiltAfterExplicitOff.micEnabled)
        XCTAssertNil(rebuiltAfterExplicitOff.selectedMicID)
    }

    // MARK: - 10. File Identity & Exported Destination Verification (CODING_STANDARDS.md §1)

    func testReplacingSourceAfterAutoCopyInvalidatesCacheAndPreventsDeletionOnSaveDiscardAndRestart() async throws {
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let suite = "W2RecordingUXTests.FileIdentity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(exportDir)
        settings.recordingAutoCopy = true
        settings.showCountdown = false

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir
        let exportCalls = OSAllocatedUnfairLock(initialState: 0)
        coordinator.exportRecordingArtifact = { sourceURL, options, progress in
            exportCalls.withLock { $0 += 1 }
            let input = try Data(contentsOf: sourceURL)
            let output = Data("exported:".utf8) + input
            try output.write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        coordinator.copyRecordingFile = { url in
            FileManager.default.fileExists(atPath: url.path)
        }

        // 1. Save path: replacing tempURL after auto-copy must invalidate stale cache AND keep tempURL on disk.
        let saveSource = tempDir.appendingPathComponent("save-take.mov")
        try Data("original-take-1".utf8).write(to: saveSource)
        let saveResult = RecordingResult(
            fileURL: saveSource,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 320, height: 240)
        )
        _ = await coordinator.finishRecording(saveResult, completion: .preview)
        await coordinator.waitForAutomaticClipboardCopyTaskForTesting(for: saveSource)
        XCTAssertEqual(exportCalls.withLock { $0 }, 1)

        // Atomically replace tempURL externally (new inode + size + mtime).
        let replacedPayload = Data("externally-replaced-take-content".utf8)
        try replacedPayload.write(to: saveSource, options: .atomic)

        let savePreview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        savePreview.onSave?()
        let saveDeadline = Date(timeIntervalSinceNow: 3.0)
        while coordinator.openPreviewCountForTesting > 0 && Date() < saveDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 0)
        XCTAssertEqual(
            exportCalls.withLock { $0 },
            2,
            "Save after source replacement must invalidate stale auto-copy cache and re-export"
        )
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDir,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 1)
        let savedData = try Data(contentsOf: try XCTUnwrap(savedFiles.first))
        XCTAssertEqual(savedData, Data("exported:".utf8) + replacedPayload)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: saveSource.path),
            "Replaced tempURL must NOT be deleted on Save"
        )
        XCTAssertEqual(try Data(contentsOf: saveSource), replacedPayload)

        // 2. Discard path: modifying tempURL externally prevents deletion on Discard.
        settings.recordingAutoCopy = false
        let discardSource = tempDir.appendingPathComponent("discard-take.mov")
        try Data("original-take-2".utf8).write(to: discardSource)
        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: discardSource, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let editedDiscardPayload = Data("externally-edited-discard-take".utf8)
        try editedDiscardPayload.write(to: discardSource, options: .atomic)

        let discardPreview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        discardPreview.requestClose()
        discardPreview.onDiscard?()
        let discardTask = try XCTUnwrap(coordinator.lastDiscardCleanupTaskForTesting)
        await discardTask.value
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: discardSource.path),
            "Modified tempURL must NOT be deleted on Discard"
        )
        XCTAssertEqual(try Data(contentsOf: discardSource), editedDiscardPayload)

        // 3. Restart path: replacing pendingRestart source prevents deletion when replacement take starts.
        let restartSource = tempDir.appendingPathComponent("restart-take.mov")
        try Data("original-take-3".utf8).write(to: restartSource)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 80, y: 80, width: 320, height: 240),
            screen: screen
        )
        let request = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        coordinator.hideRecordingUIForTesting()

        var releaseRestartStart: CheckedContinuation<Void, Never>?
        coordinator.startRecorderForTesting = { _, _ in
            await withCheckedContinuation { continuation in
                releaseRestartStart = continuation
            }
        }
        coordinator.restartAfterStop(
            RecordingResult(fileURL: restartSource, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            request: request
        )
        let restartWaitDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseRestartStart == nil && Date() < restartWaitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(releaseRestartStart)

        let replacedRestartPayload = Data("externally-replaced-restart-take".utf8)
        try replacedRestartPayload.write(to: restartSource, options: .atomic)

        releaseRestartStart?.resume()
        await coordinator.recordingStartupTaskForTesting?.value
        coordinator.hideRecordingUIForTesting()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: restartSource.path),
            "Replaced pendingRestart tempURL must NOT be deleted when new recording starts"
        )
        XCTAssertEqual(try Data(contentsOf: restartSource), replacedRestartPayload)
        XCTAssertEqual(NSPasteboard.general.changeCount, initialPasteboardChangeCount)
    }

    func testTruncatedOrMissingExportDestinationKeepsTempSourceAndPreviewIntact() async throws {
        let suite = "W2RecordingUXTests.TruncatedDest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("source.mov")
        try Data("valid-source-bytes".utf8).write(to: source)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(exportDir)
        settings.recordingAutoCopy = false

        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.exportRecordingArtifact = { _, options, progress in
            try Data("valid-staged-artifact".utf8).write(to: options.destination)
            progress?(1.0)
            return options.destination
        }
        // Simulate a truncated (0-byte) destination materialization.
        coordinator.cloneOrCopyArtifact = { _, destination in
            try Data().write(to: destination)
        }

        let result = RecordingResult(
            fileURL: source,
            duration: 1.2,
            format: .video,
            size: CGSize(width: 320, height: 240)
        )
        _ = await coordinator.finishRecording(result, completion: .preview)
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)

        preview.onSave?()
        let failDeadline = Date(timeIntervalSinceNow: 2.0)
        while preview.state.delivery.failed == nil && Date() < failDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(preview.state.delivery.failed, "0-byte destination must surface save failure")
        XCTAssertEqual(coordinator.openPreviewCountForTesting, 1, "Preview must remain open on truncated export")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Temp source must remain intact on truncated export")

        // Simulate missing exported artifact (exporter returns URL without creating a file) on a fresh take.
        let missingSource = tempDir.appendingPathComponent("missing-artifact-source.mov")
        try Data("valid-source-bytes-2".utf8).write(to: missingSource)
        let coordinator2 = RecordingCoordinator(settings: settings)
        coordinator2.exportRecordingArtifact = { _, options, _ in
            options.destination
        }
        _ = await coordinator2.finishRecording(
            RecordingResult(
                fileURL: missingSource,
                duration: 1.2,
                format: .video,
                size: CGSize(width: 320, height: 240)
            ),
            completion: .preview
        )
        let preview2 = try XCTUnwrap(coordinator2.recordingPreviewWindow)

        preview2.onSave?()
        let missingDeadline = Date(timeIntervalSinceNow: 2.0)
        while preview2.state.delivery.failed == nil && Date() < missingDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(preview2.state.delivery.failed, "Missing exported artifact must surface save failure")
        XCTAssertEqual(coordinator2.openPreviewCountForTesting, 1, "Preview must remain open on missing artifact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingSource.path), "Temp source must remain intact on missing artifact")
    }

    func testWindowRecordingPassesCameraPiPAndClickHighlightInIncludeWindowIDs() async throws {
        let suite = "W2RecordingUXTests.windowIncludeOverlays.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = true
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false

        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let windowFrame = CGRect(
            x: displayBounds.origin.x + 80,
            y: displayBounds.origin.y + 80,
            width: min(640, max(200, displayBounds.width - 160)),
            height: min(420, max(200, displayBounds.height - 160))
        )
        let targetWindowID: CGWindowID = 77_001

        coordinator.requestCameraAccessAndStartForTesting = {}
        defer {
            coordinator.hideRecordingUIForTesting()
            closeAllRecordingWindows()
        }

        coordinator.toggleStandaloneCameraOverlay()
        let pipDeadline = Date(timeIntervalSinceNow: 2.0)
        while coordinator.cameraPiPWindowForTesting == nil && Date() < pipDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pipWindow = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let pipWindowID = CGWindowID(pipWindow.windowNumber)
        XCTAssertGreaterThan(pipWindowID, 0)

        var capturedTarget: RecordingTarget?
        var capturedExcludeIDs: [CGWindowID] = []
        var capturedIncludeIDs: [CGWindowID] = []
        let started = expectation(description: "window recording started with overlay IDs")

        coordinator.startRecorderWithIncludedWindowsForTesting = { config, excludeIDs, includeIDs in
            capturedTarget = config.target
            capturedExcludeIDs = excludeIDs
            capturedIncludeIDs = includeIDs
            started.fulfill()
        }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(
                id: targetWindowID,
                title: "Demo Window",
                appName: "Demo",
                frame: windowFrame
            )
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.cameraEnabled = true
        let request = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(request)

        await fulfillment(of: [started], timeout: 2.0)

        XCTAssertEqual(capturedTarget, .window(windowID: targetWindowID))
        XCTAssertTrue(
            capturedIncludeIDs.contains(pipWindowID),
            "Window recording must pass visible CameraPiPWindow in includeWindowIDs"
        )
        XCTAssertFalse(
            capturedExcludeIDs.contains(pipWindowID),
            "CameraPiPWindow must never be excluded from capture"
        )
        XCTAssertGreaterThanOrEqual(
            capturedIncludeIDs.count,
            2,
            "Window recording with highlightClicks enabled must include both CameraPiPWindow and ClickHighlightWindow"
        )
    }

    func testPublishedDestinationMutatedDuringClipboardWaitFailsSaveAndKeepsTempSource() async throws {
        let suite = "W2RecordingUXTests.PublishedDestReverify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(exportDir)
        settings.recordingAutoCopy = false

        func runCase(name: String, mutateDestination: (URL) throws -> Void) async throws {
            let caseExportDir = exportDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: caseExportDir, withIntermediateDirectories: true)
            settings.setExportLocation(caseExportDir)

            let source = tempDir.appendingPathComponent("\(name)-source.mov")
            let originalBytes = Data("original-recording-\(name)".utf8)
            try originalBytes.write(to: source)

            let coordinator = RecordingCoordinator(settings: settings)
            coordinator.exportRecordingArtifact = { _, options, progress in
                try Data("exported-payload-\(name)".utf8).write(to: options.destination)
                progress?(1.0)
                return options.destination
            }

            _ = await coordinator.finishRecording(
                RecordingResult(
                    fileURL: source,
                    duration: 1.5,
                    format: .video,
                    size: CGSize(width: 320, height: 240)
                ),
                completion: .preview
            )
            let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)

            var releaseClipboardCopy: CheckedContinuation<Bool, Never>?
            let suspendedCopyTask = Task<Bool, Never> {
                await withCheckedContinuation { continuation in
                    releaseClipboardCopy = continuation
                }
            }
            coordinator.setAutomaticClipboardCopyTaskForTesting(suspendedCopyTask, for: source)

            preview.onSave?()

            // Wait until the staged file has been moved into its published destination URL
            // and exportRecording is suspended awaiting automaticClipboardCopyTasks[source].
            var publishedURL: URL?
            let publishDeadline = Date(timeIntervalSinceNow: 2.0)
            while publishedURL == nil && Date() < publishDeadline {
                let entries = (try? FileManager.default.contentsOfDirectory(
                    at: caseExportDir,
                    includingPropertiesForKeys: nil
                )) ?? []
                publishedURL = entries.first { !$0.lastPathComponent.hasPrefix(".") }
                if publishedURL == nil {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            let destination = try XCTUnwrap(publishedURL, "Expected published destination before clipboard wait")
            let waitContDeadline = Date(timeIntervalSinceNow: 2.0)
            while releaseClipboardCopy == nil && Date() < waitContDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }

            // Mutate/remove the published destination while waiting on the background clipboard copy.
            try mutateDestination(destination)

            releaseClipboardCopy?.resume(returning: true)

            let failDeadline = Date(timeIntervalSinceNow: 2.0)
            while preview.state.delivery.failed == nil && Date() < failDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertNotNil(preview.state.delivery.failed, "[\(name)] Save must fail when published destination is invalidated during clipboard wait")
            XCTAssertEqual(coordinator.openPreviewCountForTesting, 1, "[\(name)] Preview must remain open on destination verification failure")
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "[\(name)] tempURL must NOT be deleted when published destination is invalidated")
            XCTAssertEqual(try Data(contentsOf: source), originalBytes)

            preview.close()
        }

        try await runCase(name: "truncated") { destination in
            try Data().write(to: destination)
        }
        try await runCase(name: "removed") { destination in
            try FileManager.default.removeItem(at: destination)
        }
    }

    func testReplacingSourceMidFlightCancelsDisplacedExportAndInvalidateWaitsBeforeRemovingStaging() async throws {
        let suite = "W2RecordingUXTests.DisplacedExport.\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let source = tempDir.appendingPathComponent("take.mov")
        try Data("initial-source-bytes".utf8).write(to: source)

        let state = OSAllocatedUnfairLock(initialState: (
            callCount: 0,
            t1Started: false,
            t1Cancelled: false,
            releaseT1: nil as CheckedContinuation<Void, Never>?
        ))

        let session = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, progress in
                let invocation = state.withLock { s -> Int in
                    s.callCount += 1
                    return s.callCount
                }
                if invocation == 1 {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            state.withLock { s in
                                s.t1Started = true
                                s.releaseT1 = continuation
                            }
                        }
                    } onCancel: {
                        state.withLock { s in
                            s.t1Cancelled = true
                        }
                    }
                    throw CancellationError()
                }
                try Data("export-v2".utf8).write(to: options.destination)
                progress?(1.0)
                return options.destination
            }
        )

        let t1Caller = Task<URL, Error> {
            try await session.sharedArtifactURL(
                format: .video,
                quality: .maximum,
                codec: .h264,
                progress: nil
            )
        }

        let startDeadline = Date(timeIntervalSinceNow: 2.0)
        while !state.withLock({ $0.t1Started && $0.releaseT1 != nil }) && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(state.withLock { $0.t1Started }, "T1 must be running in-flight before replacing sourceURL")

        // Replace sourceURL atomically (new inode + size + mtime) while T1 is still running.
        try Data("replaced-source-bytes-with-different-length".utf8).write(to: source, options: .atomic)

        // T2 starts for the new source identity and completes immediately.
        let artifact2 = try await session.sharedArtifactURL(
            format: .video,
            quality: .maximum,
            codec: .h264,
            progress: nil
        )
        XCTAssertEqual(try Data(contentsOf: artifact2), Data("export-v2".utf8))
        XCTAssertTrue(
            state.withLock { $0.t1Cancelled },
            "Displaced in-flight export T1 must be cancelled when source identity changes"
        )

        // Calling invalidate() must wait for displaced T1 to exit before deleting stagingDirectory.
        let stagingDir = session.stagingDirectoryForTesting
        session.invalidate()
        let cleanupTask = try XCTUnwrap(
            session.stagingCleanupTaskForTesting,
            "invalidate() must schedule a cleanup task that awaits displaced T1"
        )
        await Task.yield()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: stagingDir.path),
            "invalidate() must not remove stagingDirectory while displaced task T1 is still winding down"
        )

        let releaseT1 = state.withLock { s -> CheckedContinuation<Void, Never>? in
            let cont = s.releaseT1
            s.releaseT1 = nil
            return cont
        }
        releaseT1?.resume()
        _ = await t1Caller.result
        await cleanupTask.value
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stagingDir.path),
            "stagingDirectory must be removed once displaced task T1 finishes"
        )
    }

    func testStaleCameraTaskStopsLeakedSessionOnDismissWithoutStoppingNewerSession() async throws {
        let suite = "W2RecordingUXTests.CameraStaleTask.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.hideRecordingUIForTesting() }

        var stopCount = 0
        coordinator.onCameraStopForTesting = {
            stopCount += 1
        }

        // 1. Standalone overlay dismissed during suspended permission prompt must stop late-started session.
        var standaloneContinuation: CheckedContinuation<Void, Error>?
        coordinator.requestCameraAccessAndStartForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                standaloneContinuation = continuation
            }
        }

        coordinator.toggleStandaloneCameraOverlay()
        let staleStandaloneTask = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)
        let standaloneStartDeadline = Date(timeIntervalSinceNow: 2.0)
        while standaloneContinuation == nil && Date() < standaloneStartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(standaloneContinuation)

        // Dismiss while permission request is still in-flight.
        coordinator.toggleStandaloneCameraOverlay()
        let stopsAfterDismiss = stopCount
        XCTAssertGreaterThanOrEqual(stopsAfterDismiss, 1)

        // Simulate late permission grant returning normally (starting AVCaptureSession after dismiss).
        standaloneContinuation?.resume()
        await staleStandaloneTask.value

        XCTAssertEqual(
            stopCount,
            stopsAfterDismiss + 1,
            "Stale standalone camera task must call stopCameraSession() when camera is no longer desired"
        )
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertNil(coordinator.standaloneCameraOverlayTaskForTesting)

        // 2. Cockpit toggle ON -> OFF while suspended must stop late-started session.
        var toggleOffContinuation: CheckedContinuation<Void, Error>?
        coordinator.requestCameraAccessAndStartForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                toggleOffContinuation = continuation
            }
        }
        let staleToggleTask = Task { @MainActor in
            await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-stale-off")
        }
        let toggleOffDeadline = Date(timeIntervalSinceNow: 2.0)
        while toggleOffContinuation == nil && Date() < toggleOffDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(toggleOffContinuation)

        let didDisable = await coordinator.handleCameraToggled(enabled: false, deviceID: nil)
        XCTAssertTrue(didDisable)
        let stopsAfterToggleOff = stopCount

        toggleOffContinuation?.resume()
        let staleToggleResult = await staleToggleTask.value
        XCTAssertFalse(staleToggleResult)
        XCTAssertEqual(
            stopCount,
            stopsAfterToggleOff + 1,
            "Stale handleCameraToggled(enabled: true) must stop late-started session after toggle OFF"
        )
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)

        // 3. Disable then re-enable while stale request is suspended must NOT stop the newer active session.
        var reenableStaleContinuation: CheckedContinuation<Void, Error>?
        var requestAttempt = 0
        coordinator.requestCameraAccessAndStartForTesting = {
            requestAttempt += 1
            if requestAttempt == 1 {
                try await withCheckedThrowingContinuation { continuation in
                    reenableStaleContinuation = continuation
                }
            }
        }

        let firstEnableTask = Task { @MainActor in
            await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-1")
        }
        let firstEnableDeadline = Date(timeIntervalSinceNow: 2.0)
        while reenableStaleContinuation == nil && Date() < firstEnableDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(reenableStaleContinuation)

        _ = await coordinator.handleCameraToggled(enabled: false, deviceID: nil)
        let secondEnableResult = await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-2")
        XCTAssertTrue(secondEnableResult)
        let activePiP = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let stopsAfterReenable = stopCount

        // Stale request #1 now completes while request #2's session is active and desired.
        reenableStaleContinuation?.resume()
        let firstEnableResult = await firstEnableTask.value
        XCTAssertFalse(firstEnableResult)
        XCTAssertEqual(
            stopCount,
            stopsAfterReenable,
            "Stale camera task must NOT stop a newer active camera session"
        )
        XCTAssertTrue(
            coordinator.cameraPiPWindowForTesting === activePiP,
            "Stale camera task must leave newer active CameraPiPWindow untouched"
        )
    }

    func testWindowRecordingCreatesKeyPressOverlayAndIncludesItInIncludeWindowIDs() async throws {
        let suite = "W2RecordingUXTests.windowKeyPressOverlay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = true
        settings.hideDesktopIconsWhileRecording = false

        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let windowFrame = CGRect(
            x: displayBounds.origin.x + 80,
            y: displayBounds.origin.y + 80,
            width: min(640, max(200, displayBounds.width - 160)),
            height: min(420, max(200, displayBounds.height - 160))
        )
        let targetWindowID: CGWindowID = 77_002

        coordinator.preflightKeyPressPermissionForTesting = { .showOverlay }
        coordinator.inputMonitoringGrantedProviderForTesting = { true }
        defer {
            coordinator.hideRecordingUIForTesting()
            closeAllRecordingWindows()
        }

        var capturedTarget: RecordingTarget?
        var capturedExcludeIDs: [CGWindowID] = []
        var capturedIncludeIDs: [CGWindowID] = []
        let started = expectation(description: "window recording started with key press overlay ID")

        coordinator.startRecorderWithIncludedWindowsForTesting = { config, excludeIDs, includeIDs in
            capturedTarget = config.target
            capturedExcludeIDs = excludeIDs
            capturedIncludeIDs = includeIDs
            started.fulfill()
        }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(
                id: targetWindowID,
                title: "Key HUD Window",
                appName: "Demo",
                frame: windowFrame
            )
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let request = toolbar.toolbarState.request()
        coordinator.startRecordingForTesting(request)

        await fulfillment(of: [started], timeout: 2.0)

        XCTAssertEqual(capturedTarget, .window(windowID: targetWindowID))
        let keyHUD = try XCTUnwrap(
            coordinator.keyPressOverlayWindowForTesting,
            "Window recording with showKeyPressesWhileRecording = true must create KeyPressOverlayWindow"
        )
        let keyHUDWindowID = CGWindowID(keyHUD.windowNumber)
        XCTAssertGreaterThan(keyHUDWindowID, 0)
        XCTAssertTrue(
            capturedIncludeIDs.contains(keyHUDWindowID),
            "Window recording must pass KeyPressOverlayWindow in includeWindowIDs"
        )
        XCTAssertFalse(
            capturedExcludeIDs.contains(keyHUDWindowID),
            "KeyPressOverlayWindow must never be excluded from capture"
        )
    }

    func testMidRecordingPiPToggleUpdatesActiveWindowRecordingOverlays() async throws {
        let suite = "W2RecordingUXTests.windowMidRecordingPiP.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false

        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let windowFrame = CGRect(
            x: displayBounds.origin.x + 80,
            y: displayBounds.origin.y + 80,
            width: min(640, max(200, displayBounds.width - 160)),
            height: min(420, max(200, displayBounds.height - 160))
        )

        coordinator.requestCameraAccessAndStartForTesting = {}
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            closeAllRecordingWindows()
        }

        let started = expectation(description: "window recording started")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            started.fulfill()
        }

        var overlayUpdates: [[CGWindowID]] = []
        coordinator.updateWindowRecordingOverlaysForTesting = { ids in
            overlayUpdates.append(ids)
        }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(
                id: 88_002,
                title: "Demo Window",
                appName: "Demo",
                frame: windowFrame
            )
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.cameraEnabled = false
        coordinator.startRecordingForTesting(toolbar.toolbarState.request())
        await fulfillment(of: [started], timeout: 2.0)

        // Open PiP mid-recording -> active window recording receives the new PiP window ID.
        coordinator.toggleStandaloneCameraOverlay()
        let pipDeadline = Date(timeIntervalSinceNow: 2.0)
        while coordinator.cameraPiPWindowForTesting == nil && Date() < pipDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pipWindow = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let pipID = CGWindowID(pipWindow.windowNumber)
        XCTAssertGreaterThan(pipID, 0)
        XCTAssertEqual(overlayUpdates.last, [pipID])

        // Close PiP mid-recording -> active window recording clears PiP from includeWindowIDs.
        coordinator.toggleStandaloneCameraOverlay()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertEqual(overlayUpdates.last, [])
    }

    func testTruncatedCachedArtifactIsEvictedAndReExported() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-cached-artifact-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let source = tempDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: source)

        let exportCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let session = RecordingDeliverySession(
            sourceURL: source,
            exporter: { _, options, _ in
                let call = exportCountLock.withLock { count -> Int in
                    count += 1
                    return count
                }
                let payload = Data("fresh-export-payload-\(call)".utf8)
                try payload.write(to: options.destination)
                return options.destination
            }
        )
        defer { session.invalidate() }

        let firstArtifact = try await session.sharedArtifactURL(
            format: .video,
            quality: .maximum,
            codec: .h264,
            progress: nil
        )
        XCTAssertEqual(exportCountLock.withLock { $0 }, 1)

        // Truncate the cached artifact to 1 non-empty byte; identity verification must evict it.
        try Data("x".utf8).write(to: firstArtifact)

        let secondArtifact = try await session.sharedArtifactURL(
            format: .video,
            quality: .maximum,
            codec: .h264,
            progress: nil
        )
        XCTAssertEqual(exportCountLock.withLock { $0 }, 2, "Corrupted cached artifact must trigger re-export")
        XCTAssertEqual(try Data(contentsOf: secondArtifact), Data("fresh-export-payload-2".utf8))
    }

    func testTrackedWindowMovementRepositionsKeyPressOverlayInsideMovedWindow() async throws {
        let suite = "W2RecordingUXTests.windowMoveHUD.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = true
        settings.hideDesktopIconsWhileRecording = false

        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let width: CGFloat = min(360, max(200, displayBounds.width * 0.35))
        let height: CGFloat = min(240, max(160, displayBounds.height * 0.35))
        let initialFrame = CGRect(
            x: displayBounds.origin.x + 20,
            y: displayBounds.origin.y + 20,
            width: width,
            height: height
        )
        let movedFrame = CGRect(
            x: displayBounds.maxX - width - 20,
            y: displayBounds.maxY - height - 20,
            width: width,
            height: height
        )

        coordinator.preflightKeyPressPermissionForTesting = { .showOverlay }
        coordinator.inputMonitoringGrantedProviderForTesting = { true }
        coordinator.requestCameraAccessAndStartForTesting = {}
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            closeAllRecordingWindows()
        }

        coordinator.toggleStandaloneCameraOverlay()
        let pipReadyDeadline = Date(timeIntervalSinceNow: 2.0)
        while coordinator.cameraPiPWindowForTesting == nil && Date() < pipReadyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)

        let started = expectation(description: "window recording started")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            started.fulfill()
        }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 91_001, title: "Movable Window", appName: "Demo", frame: initialFrame)
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.cameraEnabled = true
        coordinator.startRecordingForTesting(toolbar.toolbarState.request())
        await fulfillment(of: [started], timeout: 2.0)

        let hud = try XCTUnwrap(coordinator.keyPressOverlayWindowForTesting)
        let initialHUDFrame = hud.frame
        let initialPiPFrame = pip.frame
        let expectedInitialAppKitFrame = CGRect(
            x: screen.frame.origin.x + (initialFrame.origin.x - displayBounds.origin.x),
            y: screen.frame.origin.y + (screen.frame.height - (initialFrame.origin.y - displayBounds.origin.y) - initialFrame.height),
            width: initialFrame.width,
            height: initialFrame.height
        )
        XCTAssertTrue(
            expectedInitialAppKitFrame.intersects(initialPiPFrame),
            "Standalone CameraPiPWindow \(initialPiPFrame) must reposition into disjoint selected window \(expectedInitialAppKitFrame)"
        )

        coordinator.handleTrackedWindowMovedForTesting(globalCGFrame: movedFrame, displayID: screen.displayID)

        let expectedMovedAppKitFrame = CGRect(
            x: screen.frame.origin.x + (movedFrame.origin.x - displayBounds.origin.x),
            y: screen.frame.origin.y + (screen.frame.height - (movedFrame.origin.y - displayBounds.origin.y) - movedFrame.height),
            width: movedFrame.width,
            height: movedFrame.height
        )
        XCTAssertNotEqual(hud.frame, initialHUDFrame, "KeyPressOverlayWindow must move when tracked window moves")
        XCTAssertTrue(
            expectedMovedAppKitFrame.contains(hud.frame),
            "KeyPressOverlayWindow \(hud.frame) must remain inside moved window bounds \(expectedMovedAppKitFrame)"
        )
        XCTAssertNotEqual(pip.frame, initialPiPFrame, "CameraPiPWindow must move when tracked window moves")
        XCTAssertTrue(
            expectedMovedAppKitFrame.intersects(pip.frame),
            "CameraPiPWindow \(pip.frame) must follow moved window bounds \(expectedMovedAppKitFrame)"
        )

        // Dragging the key HUD and immediately moving the tracked window before the 150ms persistence
        // debounce fires must preserve the dragged relative offset rather than snapping back.
        let draggedOrigin = NSPoint(
            x: expectedMovedAppKitFrame.minX + 24,
            y: expectedMovedAppKitFrame.maxY - hud.frame.height - 24
        )
        hud.setFrameOrigin(draggedOrigin)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: hud)
        let draggedRelativeOffset = KeyPressOverlayPlacement.offset(
            windowOrigin: hud.frame.origin,
            recordingFrame: expectedMovedAppKitFrame
        )
        coordinator.handleTrackedWindowMovedForTesting(globalCGFrame: initialFrame, displayID: screen.displayID)
        let preservedRelativeOffset = KeyPressOverlayPlacement.offset(
            windowOrigin: hud.frame.origin,
            recordingFrame: expectedInitialAppKitFrame
        )
        XCTAssertEqual(preservedRelativeOffset.x, draggedRelativeOffset.x, accuracy: 2.0)
        XCTAssertEqual(preservedRelativeOffset.y, draggedRelativeOffset.y, accuracy: 2.0)
    }

    func testCorruptedClipboardCopyCacheIsEvictedAndReExportedOnCopy() async throws {
        let suite = "W2RecordingUXTests.ClipboardCopyIdentity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-clipboard-identity-\(UUID().uuidString)", isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: clipboardDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let source = tempDir.appendingPathComponent("take.mov")
        try Data("valid-recording-source".utf8).write(to: source)

        let settings = AppSettings(defaults: defaults)
        settings.recordingAutoCopy = true
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir

        let exportCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        coordinator.exportRecordingArtifact = { _, options, _ in
            let count = exportCountLock.withLock { c -> Int in
                c += 1
                return c
            }
            try Data("valid-mp4-export-\(count)".utf8).write(to: options.destination)
            return options.destination
        }
        var copiedURLs: [URL] = []
        coordinator.copyRecordingFile = { url in
            copiedURLs.append(url)
            return true
        }

        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: source, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        await coordinator.waitForAutomaticClipboardCopyTaskForTesting(for: source)
        let firstCopiedURL = try XCTUnwrap(copiedURLs.first)
        XCTAssertEqual(exportCountLock.withLock { $0 }, 1)

        // Corrupt/truncate the cached clipboard copy to 1 non-empty byte.
        try Data("z".utf8).write(to: firstCopiedURL)

        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        preview.onCopy?()
        let copyDeadline = Date(timeIntervalSinceNow: 2.0)
        while copiedURLs.count < 2 && Date() < copyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let secondCopiedURL = try XCTUnwrap(copiedURLs.last)
        XCTAssertNotEqual(
            try Data(contentsOf: secondCopiedURL),
            Data("z".utf8),
            "Preview Copy must not reuse a truncated 1-byte clipboard copy"
        )
        XCTAssertEqual(try Data(contentsOf: secondCopiedURL), Data("valid-mp4-export-1".utf8))

        // Overwrite the cached clipboard copy in-place with equal-length tampered bytes and restore its
        // original modification timestamp so metadata matches; Copy must still detect digest mismatch and rematerialize.
        var origStat = stat()
        XCTAssertEqual(lstat(secondCopiedURL.path, &origStat), 0)
        let tamperedBytes = Data(repeating: 0x51, count: Int(origStat.st_size))
        let fh = try FileHandle(forUpdating: secondCopiedURL)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: tamperedBytes)
        try fh.close()
        var times = [origStat.st_atimespec, origStat.st_mtimespec]
        _ = secondCopiedURL.path.withCString { utimensat(AT_FDCWD, $0, &times, 0) }

        preview.onCopy?()
        let thirdCopyDeadline = Date(timeIntervalSinceNow: 2.0)
        while copiedURLs.count < 3 && Date() < thirdCopyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let thirdCopiedURL = try XCTUnwrap(copiedURLs.last)
        XCTAssertEqual(
            try Data(contentsOf: thirdCopiedURL),
            Data("valid-mp4-export-1".utf8),
            "Preview Copy must reject an equal-length timestamp-preserving corrupted clipboard cache and rematerialize"
        )
    }

    func testTruncatedCopiedArtifactFailsSaveAndPreservesTempSource() async throws {
        let suite = "W2RecordingUXTests.TruncatedCopy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-truncated-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let source = tempDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: source)

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.exportRecordingArtifact = { _, options, _ in
            try Data("full-length-valid-export-bytes".utf8).write(to: options.destination)
            return options.destination
        }
        // Simulate a corrupted/truncated copy that writes only 1 non-empty byte.
        coordinator.cloneOrCopyArtifact = { _, destination in
            try Data("x".utf8).write(to: destination)
        }

        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: source, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        preview.onSave?()

        let failDeadline = Date(timeIntervalSinceNow: 2.0)
        while preview.state.delivery.failed == nil && Date() < failDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(preview.state.delivery.failed, "1-byte truncated copy must fail Save")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Temp source must remain intact when copy is truncated")
    }

    func testEqualLengthReplacedSharedArtifactFailsSaveAndPreservesTempSource() async throws {
        let suite = "W2RecordingUXTests.ReplacedArtifact.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-replaced-artifact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let source = tempDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: source)

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(tempDir)
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.exportRecordingArtifact = { _, options, _ in
            try Data("full-length-valid-export-bytes".utf8).write(to: options.destination)
            return options.destination
        }
        // Atomically replace the staged shared artifact with different equal-length bytes
        // before copying it to the publication destination.
        coordinator.cloneOrCopyArtifact = { stagedSource, destination in
            let originalData = try Data(contentsOf: stagedSource)
            let replacementURL = stagedSource.deletingLastPathComponent()
                .appendingPathComponent("atomic-replacement-\(UUID().uuidString).mp4")
            try Data(repeating: 0x58, count: originalData.count).write(to: replacementURL)
            _ = try FileManager.default.replaceItemAt(stagedSource, withItemAt: replacementURL)
            try FileManager.default.copyItem(at: stagedSource, to: destination)
        }

        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: source, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        preview.onSave?()

        let failDeadline = Date(timeIntervalSinceNow: 2.0)
        while preview.state.delivery.failed == nil && Date() < failDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(
            preview.state.delivery.failed,
            "Same-size atomic replacement of the staged shared artifact must fail Save"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.path),
            "Temp source must remain intact when shared artifact identity changes mid-copy"
        )

        // Destination-side equal-length replacement (sharedArtifact untouched, destination swapped
        // with different equal-length bytes before copier returns) must also fail SHA-256 verification.
        let destSuite = "W2RecordingUXTests.ReplacedDest.\(UUID().uuidString)"
        let destDefaults = try XCTUnwrap(UserDefaults(suiteName: destSuite))
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-replaced-dest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: destSuite)
            try? FileManager.default.removeItem(at: destDir)
        }
        let destSource = destDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: destSource)
        let destSettings = AppSettings(defaults: destDefaults)
        destSettings.setExportLocation(destDir)
        destSettings.recordingAutoCopy = false
        let destCoordinator = RecordingCoordinator(settings: destSettings)
        destCoordinator.exportRecordingArtifact = { _, options, _ in
            try Data("full-length-valid-export-bytes".utf8).write(to: options.destination)
            return options.destination
        }
        destCoordinator.cloneOrCopyArtifact = { stagedSource, destination in
            try FileManager.default.copyItem(at: stagedSource, to: destination)
            let originalData = try Data(contentsOf: stagedSource)
            let tamperedURL = destination.deletingLastPathComponent()
                .appendingPathComponent("tampered-dest-\(UUID().uuidString).mp4")
            try Data(repeating: 0x59, count: originalData.count).write(to: tamperedURL)
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: tamperedURL)
        }

        _ = await destCoordinator.finishRecording(
            RecordingResult(fileURL: destSource, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let destPreview = try XCTUnwrap(destCoordinator.recordingPreviewWindow)
        destPreview.onSave?()

        let destFailDeadline = Date(timeIntervalSinceNow: 2.0)
        while destPreview.state.delivery.failed == nil && Date() < destFailDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(
            destPreview.state.delivery.failed,
            "Same-size atomic replacement of the copied destination must fail SHA-256 verification"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: destSource.path),
            "Temp source must remain intact when destination content does not match exported digest"
        )

        // In-place equal-length corruption of a cached staged artifact WITH restored mtime
        // (matching inode, size, and timestamps) must fail SHA-256 verification AND evict
        // the poisoned cache entry so Retry re-exports from the intact source and succeeds.
        let retrySuite = "W2RecordingUXTests.DigestEvictRetry.\(UUID().uuidString)"
        let retryDefaults = try XCTUnwrap(UserDefaults(suiteName: retrySuite))
        let retryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-digest-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: retryDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: retrySuite)
            try? FileManager.default.removeItem(at: retryDir)
        }
        let retrySource = retryDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: retrySource)
        let retrySettings = AppSettings(defaults: retryDefaults)
        retrySettings.setExportLocation(retryDir)
        retrySettings.recordingAutoCopy = false
        let retryCoordinator = RecordingCoordinator(settings: retrySettings)
        let validPayload = Data("full-length-valid-export-bytes".utf8)
        let exportRuns = OSAllocatedUnfairLock<Int>(initialState: 0)
        retryCoordinator.exportRecordingArtifact = { _, options, _ in
            exportRuns.withLock { $0 += 1 }
            try validPayload.write(to: options.destination)
            return options.destination
        }
        let shouldCorruptCachedStagedInPlace = OSAllocatedUnfairLock<Bool>(initialState: true)
        retryCoordinator.cloneOrCopyArtifact = { stagedSource, destination in
            let corruptNow = shouldCorruptCachedStagedInPlace.withLock { flag -> Bool in
                guard flag else { return false }
                flag = false
                return true
            }
            if corruptNow {
                // Overwrite staged file in-place (same inode, same length) and restore original mtime.
                var origStat = stat()
                XCTAssertEqual(lstat(stagedSource.path, &origStat), 0)
                let fh = try FileHandle(forUpdating: stagedSource)
                try fh.seek(toOffset: 0)
                try fh.write(contentsOf: Data(repeating: 0x5A, count: validPayload.count))
                try fh.close()
                var times = [origStat.st_atimespec, origStat.st_mtimespec]
                _ = stagedSource.path.withCString { utimensat(AT_FDCWD, $0, &times, 0) }
            }
            try FileManager.default.copyItem(at: stagedSource, to: destination)
        }

        _ = await retryCoordinator.finishRecording(
            RecordingResult(fileURL: retrySource, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let retryPreview = try XCTUnwrap(retryCoordinator.recordingPreviewWindow)
        retryPreview.onSave?()

        let firstFailDeadline = Date(timeIntervalSinceNow: 2.0)
        while retryPreview.state.delivery.failed == nil && Date() < firstFailDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(retryPreview.state.delivery.failed, "In-place corrupted staged artifact must fail digest check")
        XCTAssertEqual(exportRuns.withLock { $0 }, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retrySource.path))

        // Retry Save: must evict poisoned cache, re-invoke exporter, publish valid bytes, and succeed.
        retryPreview.onSave?()
        let retrySuccessDeadline = Date(timeIntervalSinceNow: 2.0)
        while FileManager.default.fileExists(atPath: retrySource.path) && Date() < retrySuccessDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            exportRuns.withLock { $0 },
            2,
            "Retry after digest mismatch must evict poisoned cache entry and re-export"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: retrySource.path))

        // Published destination corrupted in-place with equal-length bytes + restored timestamp
        // while Save awaits automatic clipboard completion must fail Save and preserve temp source.
        let pubSuite = "W2RecordingUXTests.PublishedDigestWait.\(UUID().uuidString)"
        let pubDefaults = try XCTUnwrap(UserDefaults(suiteName: pubSuite))
        let pubDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-pub-digest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: pubDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: pubSuite)
            try? FileManager.default.removeItem(at: pubDir)
        }
        let pubSource = pubDir.appendingPathComponent("take.mov")
        try Data("original-recording-bytes".utf8).write(to: pubSource)
        let pubSettings = AppSettings(defaults: pubDefaults)
        pubSettings.setExportLocation(pubDir)
        pubSettings.recordingAutoCopy = false
        let pubCoordinator = RecordingCoordinator(settings: pubSettings)
        pubCoordinator.exportRecordingArtifact = { _, options, _ in
            try validPayload.write(to: options.destination)
            return options.destination
        }

        _ = await pubCoordinator.finishRecording(
            RecordingResult(fileURL: pubSource, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let pubPreview = try XCTUnwrap(pubCoordinator.recordingPreviewWindow)

        var releaseClipboardWait: CheckedContinuation<Void, Never>?
        let waitTask = Task<Bool, Never> { @MainActor in
            await withCheckedContinuation { continuation in
                releaseClipboardWait = continuation
            }
            return true
        }
        pubCoordinator.setAutomaticClipboardCopyTaskForTesting(waitTask, for: pubSource)
        pubPreview.onSave?()

        // Wait for Save to publish the destination file and suspend on `waitTask`.
        let publishedDeadline = Date(timeIntervalSinceNow: 2.0)
        var publishedMP4: URL?
        while publishedMP4 == nil && Date() < publishedDeadline {
            let files = (try? FileManager.default.contentsOfDirectory(at: pubDir, includingPropertiesForKeys: nil)) ?? []
            publishedMP4 = files.first(where: { $0.pathExtension == "mp4" && !$0.lastPathComponent.hasPrefix(".") })
            if publishedMP4 == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let publishedURL = try XCTUnwrap(publishedMP4)
        var pubStat = stat()
        XCTAssertEqual(lstat(publishedURL.path, &pubStat), 0)
        let pubFH = try FileHandle(forUpdating: publishedURL)
        try pubFH.seek(toOffset: 0)
        try pubFH.write(contentsOf: Data(repeating: 0x57, count: validPayload.count))
        try pubFH.close()
        var pubTimes = [pubStat.st_atimespec, pubStat.st_mtimespec]
        _ = publishedURL.path.withCString { utimensat(AT_FDCWD, $0, &pubTimes, 0) }

        releaseClipboardWait?.resume()
        releaseClipboardWait = nil

        let pubFailDeadline = Date(timeIntervalSinceNow: 2.0)
        while pubPreview.state.delivery.failed == nil && Date() < pubFailDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(
            pubPreview.state.delivery.failed,
            "Equal-length timestamp-preserving corruption of published destination during clipboard wait must fail Save"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: pubSource.path),
            "Intact temp source must be preserved when published destination digest fails before deletion"
        )

        // In-place equal-length overwrite of the temp source with restored timestamp after
        // automatic clipboard export must NOT reuse the stale cached artifact and must NOT
        // delete the externally modified source file on Save.
        let srcSuite = "W2RecordingUXTests.SourceTimestampOverwrite.\(UUID().uuidString)"
        let srcDefaults = try XCTUnwrap(UserDefaults(suiteName: srcSuite))
        let srcDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-src-overwrite-\(UUID().uuidString)", isDirectory: true)
        let srcClipboardDir = srcDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: srcSuite)
            try? FileManager.default.removeItem(at: srcDir)
        }
        let originalSrcData = Data("original-source-version-1".utf8)
        let modifiedSrcData = Data("modified-source-version-2".utf8)
        XCTAssertEqual(originalSrcData.count, modifiedSrcData.count)
        let srcFile = srcDir.appendingPathComponent("take.mov")
        try originalSrcData.write(to: srcFile)

        let srcSettings = AppSettings(defaults: srcDefaults)
        srcSettings.setExportLocation(srcDir)
        srcSettings.recordingAutoCopy = true
        let srcCoordinator = RecordingCoordinator(settings: srcSettings)
        srcCoordinator.clipboardExportDirectory = srcClipboardDir
        let srcExportCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        srcCoordinator.exportRecordingArtifact = { source, options, _ in
            srcExportCount.withLock { $0 += 1 }
            let bytes = try Data(contentsOf: source)
            try bytes.write(to: options.destination)
            return options.destination
        }
        srcCoordinator.copyRecordingFile = { _ in true }

        _ = await srcCoordinator.finishRecording(
            RecordingResult(fileURL: srcFile, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        await srcCoordinator.waitForAutomaticClipboardCopyTaskForTesting(for: srcFile)
        XCTAssertEqual(srcExportCount.withLock { $0 }, 1)

        // Overwrite temp source in-place with equal-length bytes and restore original mtime.
        var srcStat = stat()
        XCTAssertEqual(lstat(srcFile.path, &srcStat), 0)
        let srcFH = try FileHandle(forUpdating: srcFile)
        try srcFH.seek(toOffset: 0)
        try srcFH.write(contentsOf: modifiedSrcData)
        try srcFH.close()
        var srcTimes = [srcStat.st_atimespec, srcStat.st_mtimespec]
        _ = srcFile.path.withCString { utimensat(AT_FDCWD, $0, &srcTimes, 0) }

        let srcPreview = try XCTUnwrap(srcCoordinator.recordingPreviewWindow)
        srcPreview.onSave?()
        let srcSaveDeadline = Date(timeIntervalSinceNow: 2.0)
        var savedMP4: URL?
        while savedMP4 == nil && Date() < srcSaveDeadline {
            let files = (try? FileManager.default.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil)) ?? []
            savedMP4 = files.first(where: { $0.pathExtension == "mp4" && !$0.lastPathComponent.hasPrefix(".") })
            if savedMP4 == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let savedMP4URL = try XCTUnwrap(savedMP4)
        // Wait for Save completion to finish delivery state transition.
        let srcIdleDeadline = Date(timeIntervalSinceNow: 2.0)
        while srcPreview.state.delivery.isBusy && Date() < srcIdleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            srcExportCount.withLock { $0 },
            2,
            "Save must detect in-place equal-length timestamp-preserving source overwrite and re-export"
        )
        XCTAssertEqual(
            try Data(contentsOf: savedMP4URL),
            modifiedSrcData,
            "Save must publish the latest source content rather than a stale cached artifact"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: srcFile.path),
            "Externally modified temp source must NOT be deleted when its version no longer matches the recorded take"
        )

        // R27-2: Take A renamed away -> B placed at path -> Save exports B -> A restored during copy:
        // published export contains B, so cleanup must NOT delete restored original take A.
        let swapSuite = "W2RecordingUXTests.ABSwapExport.\(UUID().uuidString)"
        let swapDefaults = try XCTUnwrap(UserDefaults(suiteName: swapSuite))
        let swapDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-ab-swap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: swapDir, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: swapSuite)
            try? FileManager.default.removeItem(at: swapDir)
        }
        let takeAData = Data("original-take-A-precious-footage".utf8)
        let takeBData = Data("replacement-take-B-different-data".utf8)
        let takeURL = swapDir.appendingPathComponent("take.mov")
        let backupAURL = swapDir.appendingPathComponent("backup-A.mov")
        try takeAData.write(to: takeURL)

        let swapSettings = AppSettings(defaults: swapDefaults)
        swapSettings.setExportLocation(swapDir)
        swapSettings.recordingAutoCopy = false
        let swapCoordinator = RecordingCoordinator(settings: swapSettings)
        swapCoordinator.exportRecordingArtifact = { source, options, _ in
            let bytes = try Data(contentsOf: source)
            try bytes.write(to: options.destination)
            return options.destination
        }
        swapCoordinator.cloneOrCopyArtifact = { stagedSource, destination in
            // Restore original take A back to `takeURL` while artifact B is being copied.
            if FileManager.default.fileExists(atPath: backupAURL.path) {
                _ = try FileManager.default.replaceItemAt(takeURL, withItemAt: backupAURL)
            }
            try FileManager.default.copyItem(at: stagedSource, to: destination)
        }

        _ = await swapCoordinator.finishRecording(
            RecordingResult(fileURL: takeURL, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let swapPreview = try XCTUnwrap(swapCoordinator.recordingPreviewWindow)

        // Rename take A to backup and place take B at `takeURL` before clicking Save.
        try FileManager.default.moveItem(at: takeURL, to: backupAURL)
        try takeBData.write(to: takeURL)

        swapPreview.onSave?()
        let swapDoneDeadline = Date(timeIntervalSinceNow: 2.0)
        while swapPreview.state.delivery.isBusy && Date() < swapDoneDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: takeURL.path),
            "Original take A restored during copy of export B must NOT be deleted because exportedSourceVersion != targetVersion"
        )
        XCTAssertEqual(try Data(contentsOf: takeURL), takeAData)
    }

    func testPartiallyOffScreenWindowToolbarMatchesActualOverlayCropDimensionsAndUpdatesDisplayID() async throws {
        let suite = "W2RecordingUXTests.PartialWindowDims.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let fullWidth: CGFloat = min(800, max(300, bounds.width * 0.6))
        let offScreenOverflow: CGFloat = 120
        let visibleWidth = fullWidth - offScreenOverflow
        let windowHeight: CGFloat = min(500, max(200, bounds.height * 0.5))
        let partialFrame = CGRect(
            x: bounds.maxX - visibleWidth,
            y: bounds.origin.y + 80,
            width: fullWidth,
            height: windowHeight
        )

        // 1. With highlightClicks enabled, toolbar reports the visible crop width (matching SCContentFilter crop).
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = true
        settings.showKeyPressesWhileRecording = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.requestCameraAccessAndStartForTesting = {}
        defer { coordinator.hideRecordingUIForTesting() }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_001, title: "Partial Window", appName: "Demo", frame: partialFrame)
        )
        let overlayToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(overlayToolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)
        XCTAssertEqual(overlayToolbar.toolbarState.sourceSize.height, windowHeight, accuracy: 1.0)

        // 2. With all overlays disabled, toolbar reports the full independent window size,
        //    updates live when overlay preferences change in Settings during setup,
        //    and switches to visible crop size when camera PiP is toggled on in setup.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_002, title: "Partial Window", appName: "Demo", frame: partialFrame)
        )
        let plainToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, fullWidth, accuracy: 1.0)

        settings.highlightClicks = true
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)
        settings.highlightClicks = false
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, fullWidth, accuracy: 1.0)
        settings.showKeyPressesWhileRecording = true
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)
        settings.showKeyPressesWhileRecording = false
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, fullWidth, accuracy: 1.0)

        let enabled = await coordinator.handleCameraToggled(enabled: true, deviceID: nil)
        XCTAssertTrue(enabled)
        XCTAssertEqual(plainToolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)

        // 3. Tracked window move updates currentRecording.displayID from a stale pre-move display ID.
        let started = expectation(description: "started")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            started.fulfill()
        }
        coordinator.startRecordingForTesting(plainToolbar.toolbarState.request())
        await fulfillment(of: [started], timeout: 2.0)

        let staleDisplayID: CGDirectDisplayID = screen.displayID &+ 999
        coordinator.setCurrentRecordingDisplayIDForTesting(staleDisplayID)
        XCTAssertEqual(coordinator.currentRecordingDisplayIDForTesting, staleDisplayID)

        coordinator.handleTrackedWindowMovedForTesting(
            globalCGFrame: CGRect(x: bounds.origin.x + 40, y: bounds.origin.y + 40, width: 400, height: 300),
            displayID: screen.displayID
        )
        XCTAssertEqual(coordinator.currentRecordingDisplayIDForTesting, screen.displayID)
        XCTAssertEqual(coordinator.selectedDisplayIDForTesting, screen.displayID)
        coordinator.recorder.state = .idle

        // 4. Enabling highlightClicks while preflighting and cancelling restores `.setup` with visible crop width,
        //    and refreshes live window geometry + reconciles PiP dismissed via menu bar during preflight.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_003, title: "Partial Window Preflight", appName: "Demo", frame: partialFrame)
        )
        let preflightToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertEqual(preflightToolbar.toolbarState.sourceSize.width, fullWidth, accuracy: 1.0)
        let fullyOnScreenFrame = CGRect(
            x: bounds.origin.x + 20,
            y: bounds.origin.y + 80,
            width: fullWidth,
            height: windowHeight
        )
        let enabledBeforePreflight = await coordinator.handleCameraToggled(enabled: true, deviceID: nil)
        XCTAssertTrue(enabledBeforePreflight)
        preflightToolbar.toolbarState.cameraEnabled = true
        XCTAssertTrue(preflightToolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(preflightToolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)

        coordinator.windowFrameLookupForTesting = { id in
            id == 95_003 ? fullyOnScreenFrame : nil
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            // During preflight: dismiss PiP via menu bar, move window fully on-screen, and enable highlightClicks.
            coordinator.toggleStandaloneCameraOverlay()
            settings.highlightClicks = true
            return false
        }
        coordinator.startRecordingForTesting(preflightToolbar.toolbarState.request())
        let restoreDeadline = Date(timeIntervalSinceNow: 2.0)
        while preflightToolbar.state.phase != .setup && Date() < restoreDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(preflightToolbar.state.phase, .setup)
        XCTAssertFalse(
            preflightToolbar.toolbarState.cameraEnabled,
            "Restored setup toolbar must reconcile cameraEnabled with live PiP dismissed during preflight"
        )
        XCTAssertEqual(
            preflightToolbar.toolbarState.sourceSize.width,
            fullWidth,
            accuracy: 1.0,
            "Restored setup toolbar must refresh live window bounds (now fully on-screen)"
        )

        // 4b. Cancelling preflight after a window moves to a disjoint location with PiP enabled
        //     must refresh toolbar displayScale and reposition the live PiP into the new frame.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        let smallWidth: CGFloat = min(340, max(200, (bounds.width - 80) / 2))
        let smallHeight: CGFloat = min(260, max(180, bounds.height - 160))
        let leftFrame = CGRect(
            x: bounds.origin.x + 20,
            y: bounds.origin.y + 80,
            width: smallWidth,
            height: smallHeight
        )
        let rightFrame = CGRect(
            x: bounds.origin.x + bounds.width - smallWidth - 20,
            y: bounds.origin.y + 80,
            width: smallWidth,
            height: smallHeight
        )
        XCTAssertFalse(leftFrame.intersects(rightFrame))
        let pipEnabled = await coordinator.handleCameraToggled(enabled: true, deviceID: nil)
        XCTAssertTrue(pipEnabled)
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_004, title: "Disjoint Move Preflight", appName: "Demo", frame: leftFrame)
        )
        let pipPreflightToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        pipPreflightToolbar.toolbarState.profile.resolution = .original
        XCTAssertTrue(pipPreflightToolbar.toolbarState.cameraEnabled)
        let livePiP = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let expectedRestoredAppKitFrame = CGRect(
            x: screen.frame.origin.x + (rightFrame.origin.x - bounds.origin.x),
            y: screen.frame.origin.y + (screen.frame.height - ((rightFrame.origin.y - bounds.origin.y) + rightFrame.height)),
            width: rightFrame.width,
            height: rightFrame.height
        )
        XCTAssertFalse(
            expectedRestoredAppKitFrame.intersects(livePiP.frame),
            "Precondition: live PiP starts in leftFrame, disjoint from rightFrame"
        )
        // Simulate cockpit initialized on a display with a different scale factor (e.g. 2x -> 1x or 1x -> 2x).
        let staleScale: CGFloat = screen.backingScaleFactor == 2.0 ? 1.0 : 2.0
        pipPreflightToolbar.toolbarState.displayScale = staleScale
        XCTAssertEqual(pipPreflightToolbar.toolbarState.displayScale, staleScale, accuracy: 0.001)

        coordinator.windowFrameLookupForTesting = { id in
            id == 95_004 ? rightFrame : nil
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = { false }
        coordinator.startRecordingForTesting(pipPreflightToolbar.toolbarState.request())
        let pipRestoreDeadline = Date(timeIntervalSinceNow: 2.0)
        while pipPreflightToolbar.state.phase != .setup && Date() < pipRestoreDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(pipPreflightToolbar.state.phase, .setup)
        XCTAssertTrue(pipPreflightToolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(
            pipPreflightToolbar.toolbarState.displayScale,
            screen.backingScaleFactor,
            accuracy: 0.001,
            "Restored setup toolbar must update displayScale to the refreshed target screen's backingScaleFactor"
        )
        let expectedOutput = RecordingVideoGeometry.dimensions(
            for: CGRect(origin: .zero, size: rightFrame.size),
            pointPixelScale: screen.backingScaleFactor,
            resolution: .original
        )
        let displayedOutput = pipPreflightToolbar.toolbarState.displayedOutputDimensions
        XCTAssertEqual(displayedOutput.w, expectedOutput.w)
        XCTAssertEqual(displayedOutput.h, expectedOutput.h)
        XCTAssertTrue(
            coordinator.cameraPiPWindowForTesting === livePiP,
            "Existing live PiP window should remain alive across cancelled preflight"
        )
        XCTAssertTrue(
            expectedRestoredAppKitFrame.intersects(livePiP.frame),
            "Live PiP (\(livePiP.frame)) must reposition into the moved restored selection (\(expectedRestoredAppKitFrame))"
        )
        // Also verify scale change directly updates displayedOutputDimensions (800x500 @ 2x -> 1x).
        let scaleState = RecordingToolbarState(
            settings: settings,
            sourceSize: CGSize(width: 800, height: 500),
            displayScale: 2.0
        )
        scaleState.profile.resolution = .original
        XCTAssertEqual(scaleState.displayedOutputDimensions.w, 1600)
        XCTAssertEqual(scaleState.displayedOutputDimensions.h, 1000)
        scaleState.displayScale = 1.0
        XCTAssertEqual(scaleState.displayedOutputDimensions.w, 800)
        XCTAssertEqual(scaleState.displayedOutputDimensions.h, 500)

        // 4c. Dismissing PiP via menu bar during low-disk preflight and choosing "Record Anyway"
        //     must NOT reactivate the camera or include a PiP window in the started recording.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        let pipEnabledForContinue = await coordinator.handleCameraToggled(enabled: true, deviceID: nil)
        XCTAssertTrue(pipEnabledForContinue)
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_005, title: "Continue After PiP Dismiss", appName: "Demo", frame: leftFrame)
        )
        let continueToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(continueToolbar.toolbarState.cameraEnabled)
        let dismissedPiPID = CGWindowID(try XCTUnwrap(coordinator.cameraPiPWindowForTesting).windowNumber)

        var recordedIncludeIDs: [CGWindowID]?
        let startedAfterDismiss = expectation(description: "started after PiP dismiss during preflight")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, includeIDs in
            recordedIncludeIDs = includeIDs
            coordinator?.recorder.state = .recording
            startedAfterDismiss.fulfill()
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            coordinator.toggleStandaloneCameraOverlay()
            return true
        }
        coordinator.startRecordingForTesting(continueToolbar.toolbarState.request())
        await fulfillment(of: [startedAfterDismiss], timeout: 2.0)

        XCTAssertNil(
            coordinator.cameraPiPWindowForTesting,
            "Continuing after dismissing PiP during preflight must not restart CameraPiPWindow"
        )
        let finalIncludeIDs = try XCTUnwrap(recordedIncludeIDs)
        XCTAssertFalse(
            finalIncludeIDs.contains(dismissedPiPID),
            "Dismissed PiP window ID must not be passed in includeWindowIDs"
        )
        XCTAssertTrue(
            finalIncludeIDs.isEmpty,
            "With all overlays disabled and PiP dismissed during preflight, includeWindowIDs must be empty (got \(finalIncludeIDs))"
        )
        coordinator.recorder.state = .idle

        // 4d. Enabling PiP via menu bar during display-area preflight and continuing must bind
        //     the PiP inside the disjoint upper-left recording area (not leave it standalone at bottom-right).
        coordinator.hideRecordingUIForTesting()
        let upperLeftArea = CGRect(
            x: 20,
            y: max(40, screen.frame.height - 280),
            width: min(320, max(200, screen.frame.width / 3)),
            height: min(220, max(160, screen.frame.height / 3))
        )
        let upperLeftGlobalArea = CGRect(
            x: screen.frame.origin.x + upperLeftArea.origin.x,
            y: screen.frame.origin.y + upperLeftArea.origin.y,
            width: upperLeftArea.width,
            height: upperLeftArea.height
        )
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: upperLeftArea, screen: screen))
        let areaToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(areaToolbar.toolbarState.cameraEnabled)

        let startedWithMenuBarPiP = expectation(description: "started area recording after menu-bar PiP enable")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            startedWithMenuBarPiP.fulfill()
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            coordinator.toggleStandaloneCameraOverlay()
            await coordinator.standaloneCameraOverlayTaskForTesting?.value
            return true
        }
        coordinator.startRecordingForTesting(areaToolbar.toolbarState.request())
        await fulfillment(of: [startedWithMenuBarPiP], timeout: 2.0)

        let areaPiP = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        XCTAssertTrue(
            upperLeftGlobalArea.intersects(areaPiP.frame),
            "PiP enabled via menu bar during area preflight (\(areaPiP.frame)) must be positioned inside \(upperLeftGlobalArea)"
        )
        coordinator.recorder.state = .idle

        // 4e. Cancelling preflight back to `.setup` while menu-bar PiP startup is in flight must sync
        //     the toolbar toggle and window crop dimensions once startup finishes.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_006, title: "Abort While PiP Starting", appName: "Demo", frame: partialFrame)
        )
        let abortPiPToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(abortPiPToolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(abortPiPToolbar.toolbarState.sourceSize.width, fullWidth, accuracy: 1.0)

        var releasePendingMenuBarPiP: CheckedContinuation<Void, Never>?
        coordinator.requestCameraAccessAndStartForTesting = {
            await withCheckedContinuation { continuation in
                releasePendingMenuBarPiP = continuation
            }
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            coordinator.toggleStandaloneCameraOverlay()
            return false
        }
        coordinator.startRecordingForTesting(abortPiPToolbar.toolbarState.request())
        let abortDeadline = Date(timeIntervalSinceNow: 2.0)
        while (abortPiPToolbar.state.phase != .setup || releasePendingMenuBarPiP == nil) && Date() < abortDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(abortPiPToolbar.state.phase, .setup)
        releasePendingMenuBarPiP?.resume()
        releasePendingMenuBarPiP = nil
        await coordinator.standaloneCameraOverlayTaskForTesting?.value

        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertTrue(
            abortPiPToolbar.toolbarState.cameraEnabled,
            "Late menu-bar PiP completion after aborting to `.setup` must reconcile toolbar cameraEnabled"
        )
        XCTAssertEqual(
            abortPiPToolbar.toolbarState.sourceSize.width,
            visibleWidth,
            accuracy: 1.0,
            "Late menu-bar PiP completion after aborting to `.setup` must switch window toolbar width to overlay crop"
        )

        // 4f. If an in-flight toolbar `handleCameraToggled(enabled: true)` fails during preflight and
        //     the user clicks "Record Anyway", recording must not spawn an unbacked PiP window.
        coordinator.hideRecordingUIForTesting()
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_007, title: "Failed Camera During Preflight", appName: "Demo", frame: leftFrame)
        )
        let failCamToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        var failCameraContinuation: CheckedContinuation<Void, Error>?
        coordinator.requestCameraAccessAndStartForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                failCameraContinuation = continuation
            }
        }
        let inFlightToggleTask = Task { @MainActor in
            await coordinator.handleCameraToggled(enabled: true, deviceID: nil)
        }
        let toggleStartedDeadline = Date(timeIntervalSinceNow: 2.0)
        while failCameraContinuation == nil && Date() < toggleStartedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(failCameraContinuation)

        var failedCamIncludeIDs: [CGWindowID]?
        let startedAfterCamFail = expectation(description: "started after toolbar camera failure during preflight")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, includeIDs in
            failedCamIncludeIDs = includeIDs
            coordinator?.recorder.state = .recording
            startedAfterCamFail.fulfill()
        }
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            failCameraContinuation?.resume(throwing: CocoaError(.fileReadNoPermission))
            failCameraContinuation = nil
            _ = await inFlightToggleTask.value
            return true
        }
        let staleRequestWithCameraOn = RecordingRequest(
            profile: failCamToolbar.toolbarState.profile,
            completion: failCamToolbar.toolbarState.completion,
            cameraEnabled: true,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false,
            codec: failCamToolbar.toolbarState.codec
        )
        coordinator.startRecordingForTesting(staleRequestWithCameraOn)
        await fulfillment(of: [startedAfterCamFail], timeout: 2.0)

        XCTAssertNil(
            coordinator.cameraPiPWindowForTesting,
            "Continuing after toolbar camera startup failure during preflight must not spawn an unbacked PiP window"
        )
        XCTAssertEqual(failedCamIncludeIDs, [])
        coordinator.recorder.state = .idle
        coordinator.requestCameraAccessAndStartForTesting = {}

        // 4g. Real cockpit toolbar camera toggle surviving `.setup -> .preflighting -> .starting`
        //     (unmounting RecordingToolbarView) must NOT be cancelled by view `.onDisappear`,
        //     and completing after preflight cancellation must also reconcile toolbar `cameraEnabled`.
        coordinator.hideRecordingUIForTesting()
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_008, title: "Toolbar PiP Survives Unmount", appName: "Demo", frame: partialFrame)
        )
        let toolbarAbortCam = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        var releaseToolbarCamForAbort: CheckedContinuation<Void, Never>?
        coordinator.requestCameraAccessAndStartForTesting = {
            await withCheckedContinuation { continuation in
                releaseToolbarCamForAbort = continuation
            }
        }
        toolbarAbortCam.setCameraSelection(enabled: true, deviceID: "mock-cam-1")
        let toolbarCamStartedDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseToolbarCamForAbort == nil && Date() < toolbarCamStartedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(releaseToolbarCamForAbort)

        coordinator.preflightLowDiskConfirmationAsyncForTesting = { false }
        coordinator.startRecordingForTesting(toolbarAbortCam.toolbarState.request())
        let toolbarAbortDeadline = Date(timeIntervalSinceNow: 2.0)
        while toolbarAbortCam.state.phase != .setup && Date() < toolbarAbortDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(toolbarAbortCam.state.phase, .setup)
        releaseToolbarCamForAbort?.resume()
        releaseToolbarCamForAbort = nil
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertTrue(
            toolbarAbortCam.toolbarState.cameraEnabled,
            "Late toolbar camera startup completing after preflight abort must reconcile toolbar cameraEnabled"
        )
        XCTAssertEqual(toolbarAbortCam.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)

        // Now verify `.setup -> .starting` (unmounting RecordingToolbarView) does NOT cancel in-flight camera activation.
        coordinator.hideRecordingUIForTesting()
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 95_009, title: "Toolbar PiP Unmount Into Recording", appName: "Demo", frame: leftFrame)
        )
        let unmountToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        var releaseUnmountCam: CheckedContinuation<Void, Never>?
        coordinator.requestCameraAccessAndStartForTesting = {
            await withCheckedContinuation { continuation in
                releaseUnmountCam = continuation
            }
        }
        unmountToolbar.setCameraSelection(enabled: true, deviceID: "mock-cam-2")
        let unmountCamDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseUnmountCam == nil && Date() < unmountCamDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(releaseUnmountCam)

        let startedWhileCamPending = expectation(description: "recording started while toolbar camera activation in flight")
        coordinator.preflightLowDiskConfirmationAsyncForTesting = nil
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            startedWhileCamPending.fulfill()
        }
        coordinator.startRecordingForTesting(unmountToolbar.toolbarState.request())
        await fulfillment(of: [startedWhileCamPending], timeout: 2.0)
        XCTAssertEqual(unmountToolbar.state.phase, .active)

        releaseUnmountCam?.resume()
        releaseUnmountCam = nil
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertNotNil(
            coordinator.cameraPiPWindowForTesting,
            "Unmounting RecordingToolbarView on `.starting` must not cancel coordinator-owned camera activation"
        )

        // 4h. Restart after toggling PiP during recording must respect live camera state in both directions:
        //     enabled -> disabled (stays off on restart) and disabled -> enabled (stays on on restart).
        let tempTake1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("restart-cam-off-\(UUID().uuidString).mov")
        let tempTake2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("restart-cam-on-\(UUID().uuidString).mov")
        try Data("take-1".utf8).write(to: tempTake1)
        try Data("take-2".utf8).write(to: tempTake2)
        defer {
            try? FileManager.default.removeItem(at: tempTake1)
            try? FileManager.default.removeItem(at: tempTake2)
        }
        coordinator.requestCameraAccessAndStartForTesting = {}

        // Direction 1: started with PiP ON, disabled via menu bar during recording -> Restart keeps PiP OFF.
        coordinator.toggleStandaloneCameraOverlay()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        coordinator.recorder.state = .idle
        let restartOffStarted = expectation(description: "restarted with PiP staying off")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            restartOffStarted.fulfill()
        }
        coordinator.restartAfterStop(
            RecordingResult(fileURL: tempTake1, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            request: RecordingRequest(
                profile: unmountToolbar.toolbarState.profile,
                completion: .preview,
                cameraEnabled: true,
                cameraDeviceID: "mock-cam-2",
                micEnabled: false,
                microphoneDeviceID: nil,
                systemAudioEnabled: false,
                codec: .h264
            )
        )
        await fulfillment(of: [restartOffStarted], timeout: 2.0)
        XCTAssertNil(
            coordinator.cameraPiPWindowForTesting,
            "Restart must not reactivate camera after user explicitly disabled PiP during recording"
        )

        // Direction 2: started with PiP OFF, enabled via menu bar during recording -> Restart keeps PiP ON.
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
        coordinator.recorder.state = .idle
        let restartOnStarted = expectation(description: "restarted with PiP staying on")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            restartOnStarted.fulfill()
        }
        coordinator.restartAfterStop(
            RecordingResult(fileURL: tempTake2, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            request: RecordingRequest(
                profile: unmountToolbar.toolbarState.profile,
                completion: .preview,
                cameraEnabled: false,
                cameraDeviceID: nil,
                micEnabled: false,
                microphoneDeviceID: nil,
                systemAudioEnabled: false,
                codec: .h264
            )
        )
        await fulfillment(of: [restartOnStarted], timeout: 2.0)
        XCTAssertNotNil(
            coordinator.cameraPiPWindowForTesting,
            "Restart must preserve camera PiP enabled via menu bar during recording"
        )
        coordinator.recorder.state = .idle

        // 5. Starting a GIF recording never overwrites an external Settings codec change with a stale snapshot.
        if VideoCodec.hevc.isHardwareSupported {
            settings.recordingVideoCodec = .h264
            let gifToolbarState = RecordingToolbarState(settings: settings)
            gifToolbarState.format = .gif
            settings.recordingVideoCodec = .hevc
            _ = gifToolbarState.request()
            XCTAssertEqual(settings.recordingVideoCodec, .hevc)
        }
    }

    func testPendingCameraActivationSurvivesChangeAreaAndPreflightAbortBeforeImmediateRecord() async throws {
        let suite = "W2RecordingUXTests.PendingCameraImmediateRecord.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }

        let windowFrame = CGRect(
            x: bounds.origin.x + 60,
            y: bounds.origin.y + 80,
            width: min(500, max(240, bounds.width - 120)),
            height: min(360, max(200, bounds.height - 160))
        )

        // 1. Suspend camera activation -> abort preflight -> press Record BEFORE resuming activation.
        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 96_001, title: "Pending Cam Abort Retry", appName: "Demo", frame: windowFrame)
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        var releaseActivation: CheckedContinuation<Void, Never>?
        coordinator.requestCameraAccessAndStartForTesting = {
            await withCheckedContinuation { continuation in
                releaseActivation = continuation
            }
        }
        toolbar.setCameraSelection(enabled: true, deviceID: "mock-cam-pending")
        let waitStartDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseActivation == nil && Date() < waitStartDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(releaseActivation)

        coordinator.preflightLowDiskConfirmationAsyncForTesting = { false }
        coordinator.startRecordingForTesting(toolbar.toolbarState.request())
        let restoreDeadline = Date(timeIntervalSinceNow: 2.0)
        while toolbar.state.phase != .setup && Date() < restoreDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(
            toolbar.toolbarState.cameraEnabled,
            "Restored setup toolbar must preserve pending camera activation intent"
        )

        // Press Record BEFORE resuming activation: must NOT cancel activation.
        coordinator.preflightLowDiskConfirmationAsyncForTesting = nil
        let startedAfterRetry = expectation(description: "started before camera activation resolved")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            startedAfterRetry.fulfill()
        }
        coordinator.startRecordingForTesting(toolbar.toolbarState.request())
        await fulfillment(of: [startedAfterRetry], timeout: 2.0)

        releaseActivation?.resume()
        releaseActivation = nil
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertNotNil(
            coordinator.cameraPiPWindowForTesting,
            "Immediate Record after preflight abort must not cancel in-flight camera activation"
        )
        coordinator.recorder.state = .idle

        // 2. Suspend camera activation -> Change Area -> press Record BEFORE resuming activation.
        coordinator.hideRecordingUIForTesting()
        let areaA = CGRect(x: 40, y: 80, width: 320, height: 220)
        let areaB = CGRect(x: 120, y: 120, width: 340, height: 240)
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: areaA, screen: screen))
        let areaToolbarA = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        var releaseAreaActivation: CheckedContinuation<Void, Never>?
        coordinator.requestCameraAccessAndStartForTesting = {
            await withCheckedContinuation { continuation in
                releaseAreaActivation = continuation
            }
        }
        areaToolbarA.setCameraSelection(enabled: true, deviceID: "mock-cam-change-area")
        let waitAreaDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseAreaActivation == nil && Date() < waitAreaDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(releaseAreaActivation)

        coordinator.triggerChangeAreaForTesting()
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(areaB, screen)
        let areaToolbarB = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(
            areaToolbarB.toolbarState.cameraEnabled,
            "Rebuilt toolbar after Change Area must preserve pending camera activation intent"
        )

        let startedAfterChangeArea = expectation(description: "started after change area before camera resolved")
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
            startedAfterChangeArea.fulfill()
        }
        coordinator.startRecordingForTesting(areaToolbarB.toolbarState.request())
        await fulfillment(of: [startedAfterChangeArea], timeout: 2.0)

        releaseAreaActivation?.resume()
        releaseAreaActivation = nil
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertNotNil(
            coordinator.cameraPiPWindowForTesting,
            "Immediate Record after Change Area must not cancel in-flight camera activation"
        )
    }

    func testConcurrentClipboardDeliveriesDoNotDeleteEachOthersInFlightFiles() async throws {
        let suite = "W2RecordingUXTests.ConcurrentClipboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-concurrent-clipboard-\(UUID().uuidString)", isDirectory: true)
        let clipboardDir = tempDir.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let sourceA = tempDir.appendingPathComponent("takeA.mov")
        let sourceB = tempDir.appendingPathComponent("takeB.mov")
        try Data("source-A-bytes".utf8).write(to: sourceA)
        try Data("source-B-bytes".utf8).write(to: sourceB)

        let settings = AppSettings(defaults: defaults)
        settings.recordingAutoCopy = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.clipboardExportDirectory = clipboardDir
        coordinator.exportRecordingArtifact = { source, options, _ in
            let tag = source.lastPathComponent
            try Data("exported-\(tag)-payload".utf8).write(to: options.destination)
            return options.destination
        }

        // Suspend B inside cloneOrCopyArtifact AFTER writing its destination file so A finishes
        // and runs real `RecordingClipboard.copy(..., cleaningDirectory: clipboardDir)` while B is in flight.
        let bEnteredCopy = expectation(description: "B entered copy")
        let releaseBCopyLock = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        defer {
            releaseBCopyLock.withLock { cont in
                cont?.resume()
                cont = nil
            }
        }
        coordinator.cloneOrCopyArtifact = { stagedSource, destination in
            let payload = try Data(contentsOf: stagedSource)
            try payload.write(to: destination)
            if String(decoding: payload, as: UTF8.self).contains("takeB.mov") {
                await withCheckedContinuation { continuation in
                    releaseBCopyLock.withLock { $0 = continuation }
                    bEnteredCopy.fulfill()
                }
            }
        }
        var publishedPaths: [String] = []
        coordinator.copyRecordingFile = { url in
            let ok = RecordingClipboard.copy(
                fileURL: url,
                cleaningDirectory: url.deletingLastPathComponent(),
                write: { _, _ in true }
            )
            if ok {
                publishedPaths.append(url.path)
            }
            return ok
        }

        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: sourceB, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let previewB = try XCTUnwrap(coordinator.recordingPreviewWindow)

        _ = await coordinator.finishRecording(
            RecordingResult(fileURL: sourceA, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let previewA = try XCTUnwrap(coordinator.recordingPreviewWindow)

        // Start B's Copy and wait until B has written its staged file and paused mid-copy.
        previewB.onCopy?()
        await fulfillment(of: [bEnteredCopy], timeout: 2.0)

        // Run A's Copy to completion (cleaning `clipboardDir`).
        previewA.onCopy?()
        let aDeadline = Date(timeIntervalSinceNow: 2.0)
        while publishedPaths.count < 1 && Date() < aDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(publishedPaths.count, 1)

        // Release B: B's staged file must NOT have been deleted by A's clipboard cleanup.
        releaseBCopyLock.withLock { cont in
            cont?.resume()
            cont = nil
        }
        let bDeadline = Date(timeIntervalSinceNow: 2.0)
        while publishedPaths.count < 2 && Date() < bDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            publishedPaths.count,
            2,
            "Concurrent clipboard delivery A cleaning clipboardDir must not delete B's in-flight file"
        )
        XCTAssertNil(previewB.state.delivery.failed)
    }

    func testCameraHardwareStartFailureTearsDownPlaceholderPiPAndReconcilesToolbar() async throws {
        let suite = "W2RecordingUXTests.CameraStartFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let fullWidth: CGFloat = min(700, max(300, bounds.width * 0.6))
        let visibleWidth = fullWidth - 100
        let partialFrame = CGRect(
            x: bounds.maxX - visibleWidth,
            y: bounds.origin.y + 80,
            width: fullWidth,
            height: 360
        )

        let settings = AppSettings(defaults: defaults)
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.requestCameraAccessAndStartForTesting = {}
        defer { coordinator.hideRecordingUIForTesting() }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 96_002, title: "Hardware Start Failure", appName: "Demo", frame: partialFrame)
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let enabled = await coordinator.handleCameraToggled(enabled: true, deviceID: "mock-cam-broken")
        XCTAssertTrue(enabled)
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertTrue(toolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(toolbar.toolbarState.sourceSize.width, visibleWidth, accuracy: 1.0)

        // Simulate asynchronous AVCaptureSession hardware configuration failure callback.
        coordinator.cameraManager.onSessionStartFailed?()

        XCTAssertNil(
            coordinator.cameraPiPWindowForTesting,
            "Hardware start failure must close placeholder CameraPiPWindow"
        )
        XCTAssertFalse(
            toolbar.toolbarState.cameraEnabled,
            "Hardware start failure must reconcile setup toolbar cameraEnabled to false"
        )
        XCTAssertEqual(
            toolbar.toolbarState.sourceSize.width,
            fullWidth,
            accuracy: 1.0,
            "Hardware start failure must restore full window toolbar dimensions once placeholder PiP is removed"
        )
    }

    func testStandaloneCameraActivationRecoversAfterUSBHotPlug() async throws {
        let suite = "W2RecordingUXTests.HotPlugCamera.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let camerasState = OSAllocatedUnfairLock<[CaptureDeviceDescriptor]>(initialState: [])
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
            let cams = camerasState.withLock { $0 }
            return CaptureDeviceSnapshot(
                microphones: [],
                defaultMicrophoneID: nil,
                cameras: cams,
                camerasIncludingContinuity: cams
            )
        }
        let cameraManager = CameraManager(deviceCatalog: catalog)
        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: cameraManager)
        coordinator.deviceCatalogForTesting = catalog
        coordinator.requestCameraAccessAndStartForTesting = {}
        defer { coordinator.hideRecordingUIForTesting() }

        // 1. Initial discovery finds zero cameras -> hot-plug usb-cam-1 -> standalone toggle resolves it.
        await cameraManager.refreshDevicesAsync(force: true)
        XCTAssertNil(cameraManager.selectedDeviceID)

        camerasState.withLock {
            $0 = [CaptureDeviceDescriptor(id: "usb-cam-1", name: "USB Cam 1", isBuiltIn: false)]
        }
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value

        XCTAssertEqual(
            cameraManager.selectedDeviceID,
            "usb-cam-1",
            "Standalone camera activation must refresh devices and resolve a hot-plugged USB camera"
        )
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)

        // 2. Dismiss PiP, unplug usb-cam-1, plug usb-cam-2 (while CameraManager.availableDevices still holds usb-cam-1)
        //    -> standalone toggle must refresh and resolve usb-cam-2 instead of sticking on disconnected usb-cam-1.
        coordinator.toggleStandaloneCameraOverlay()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        camerasState.withLock {
            $0 = [CaptureDeviceDescriptor(id: "usb-cam-2", name: "USB Cam 2", isBuiltIn: false)]
        }
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value

        XCTAssertEqual(
            cameraManager.selectedDeviceID,
            "usb-cam-2",
            "Standalone camera activation must recover when USB camera A is replaced by USB camera B"
        )
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)

        // 3. Setup cockpit open: dismiss PiP, swap usb-cam-2 -> usb-cam-3 and invalidate catalog
        //    WITHOUT pre-refreshing (so cachedSnapshot() still returns stale usb-cam-2)
        //    -> menu-bar toggle must force-refresh and resolve usb-cam-3.
        coordinator.toggleStandaloneCameraOverlay()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        let screen = try XCTUnwrap(NSScreen.main)
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 40, y: 80, width: 320, height: 220), screen: screen))
        let setupToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        camerasState.withLock {
            $0 = [CaptureDeviceDescriptor(id: "usb-cam-3", name: "USB Cam 3", isBuiltIn: false)]
        }
        catalog.invalidate()
        coordinator.toggleStandaloneCameraOverlay()
        let setupCamDeadline = Date(timeIntervalSinceNow: 2.0)
        while coordinator.cameraPiPWindowForTesting == nil && Date() < setupCamDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await coordinator.standaloneCameraOverlayTaskForTesting?.value

        XCTAssertEqual(
            cameraManager.selectedDeviceID,
            "usb-cam-3",
            "Setup menu-bar camera toggle must refresh and resolve hot-swapped USB camera even with stale catalog cache"
        )
        XCTAssertEqual(setupToolbar.toolbarState.selectedCameraID, "usb-cam-3")
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
    }

    func testCancelledRecordingStartupTaskDoesNotTearDownReplacementFlowOrCamera() async throws {
        let suite = "W2RecordingUXTests.CancelledStartupIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            closeAllRecordingWindows()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }

        let screen = try XCTUnwrap(NSScreen.main)
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.requestCameraAccessAndStartForTesting = {}
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }

        let areaA = CGRect(x: 40, y: 80, width: 320, height: 220)
        let areaB = CGRect(x: 120, y: 120, width: 360, height: 240)
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: areaA, screen: screen))
        let toolbarA = try XCTUnwrap(coordinator.toolbarWindowForTesting)

        let enteredStart = expectation(description: "Session 1 entered startRecording")
        var releaseStart: CheckedContinuation<Void, Error>?
        coordinator.startRecorderWithIncludedWindowsForTesting = { _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                releaseStart = continuation
                enteredStart.fulfill()
            }
        }
        let cameraOnRequest = RecordingRequest(
            profile: toolbarA.toolbarState.profile,
            completion: .preview,
            cameraEnabled: true,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false,
            codec: .h264
        )
        coordinator.startRecordingForTesting(cameraOnRequest)
        await fulfillment(of: [enteredStart], timeout: 2.0)
        let staleStartupTask = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)

        // Cancel Session 1 while its startup task is still suspended.
        coordinator.cancelPendingRecordingFlowForTesting()

        // Immediately start a replacement recording flow + standalone camera BEFORE Session 1 unwinds.
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: areaB, screen: screen))
        let replacementToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let replacementBorder = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let replacementCamEnabled = await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-new")
        XCTAssertTrue(replacementCamEnabled)
        let replacementPiP = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)

        // Now let Session 1's cancelled startup task unwind with CancellationError.
        releaseStart?.resume(throwing: CancellationError())
        releaseStart = nil
        await staleStartupTask.value

        XCTAssertTrue(
            coordinator.toolbarWindowForTesting === replacementToolbar,
            "Cancelled startup task must not close replacement session's setup cockpit"
        )
        XCTAssertTrue(
            coordinator.selectionBorderWindowForTesting === replacementBorder,
            "Cancelled startup task must not close replacement session's selection border"
        )
        XCTAssertTrue(
            coordinator.cameraPiPWindowForTesting === replacementPiP,
            "Cancelled startup task must not dismiss replacement session's camera PiP"
        )

        // Also verify immediate cancellation before queued startup task runs does not hide desktop icons.
        coordinator.hideRecordingUIForTesting()
        settings.hideDesktopIconsWhileRecording = true
        let desktopCover = DesktopIconsCover(wallpaperProvider: { screens in
            screens.map { _ in nil }
        })
        coordinator.desktopIconsCover = desktopCover
        defer { desktopCover.setHiddenForRecording(false) }

        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: areaA, screen: screen))
        let desktopToolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        coordinator.startRecordingForTesting(desktopToolbar.toolbarState.request())
        let immediateCancelledTask = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        coordinator.cancelPendingRecordingFlowForTesting()
        await immediateCancelledTask.value

        XCTAssertFalse(
            desktopCover.areIconsHidden,
            "Immediately cancelled recording startup task must not hide desktop icons"
        )
    }

    func testPiPToggledDuringPreparingReconcilesWindowOverlaysOnceActive() async throws {
        let suite = "W2RecordingUXTests.preparingPiPReconcile.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false

        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let displayBounds = CGDisplayBounds(screen.displayID)
        let windowFrame = CGRect(
            x: displayBounds.origin.x + 80,
            y: displayBounds.origin.y + 80,
            width: min(640, max(200, displayBounds.width - 160)),
            height: min(420, max(200, displayBounds.height - 160))
        )

        coordinator.requestCameraAccessAndStartForTesting = {}
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            closeAllRecordingWindows()
        }

        var releaseStart: CheckedContinuation<Void, Never>?
        var initialIncludeIDs: [CGWindowID] = []
        coordinator.startRecorderWithIncludedWindowsForTesting = { [weak coordinator] _, _, includeIDs in
            initialIncludeIDs = includeIDs
            coordinator?.recorder.state = .preparing
            await withCheckedContinuation { continuation in
                releaseStart = continuation
            }
            coordinator?.recorder.state = .recording
        }

        var reconciledUpdates: [[CGWindowID]] = []
        coordinator.updateWindowRecordingOverlaysForTesting = { ids in
            reconciledUpdates.append(ids)
        }

        coordinator.selectWindowForRecordingForTesting(
            WindowInfo(id: 92_002, title: "Preparing Window", appName: "Demo", frame: windowFrame)
        )
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        toolbar.toolbarState.cameraEnabled = false
        coordinator.startRecordingForTesting(toolbar.toolbarState.request())

        let preparingDeadline = Date(timeIntervalSinceNow: 2.0)
        while releaseStart == nil && Date() < preparingDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(releaseStart)
        XCTAssertEqual(initialIncludeIDs, [])

        // Toggle PiP while recorder is still in `.preparing` (after includeIDs were captured).
        coordinator.toggleStandaloneCameraOverlay()
        let pipDeadline = Date(timeIntervalSinceNow: 2.0)
        while coordinator.cameraPiPWindowForTesting == nil && Date() < pipDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pipID = CGWindowID(try XCTUnwrap(coordinator.cameraPiPWindowForTesting).windowNumber)
        XCTAssertTrue(reconciledUpdates.isEmpty, "Updates must wait while recorder is still .preparing")

        // Finish startup -> coordinator must reconcile the PiP window ID into the active window stream.
        releaseStart?.resume()
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertEqual(reconciledUpdates.last, [pipID])
    }

    func testR28SourceSnapshotIdentityRestartAndSessionInvalidationSafety() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-r28-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            closeAllRecordingWindows()
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. R28-2: RecordingFileIdentity detects equal-length timestamp-restored in-place overwrite via st_ctimespec.
        let ctimeFile = tempDir.appendingPathComponent("ctime-check.mov")
        let initialBytes = Data("AAAAAAAAAAAAAAAA".utf8)
        let overwrittenBytes = Data("BBBBBBBBBBBBBBBB".utf8)
        try initialBytes.write(to: ctimeFile)
        let idBefore = try XCTUnwrap(RecordingFileIdentity.of(ctimeFile))
        var origStat = stat()
        XCTAssertEqual(lstat(ctimeFile.path, &origStat), 0)
        // Sleep 10ms so kernel ctime advances cleanly even on coarse clock ticks, then overwrite + restore mtime.
        try await Task.sleep(for: .milliseconds(10))
        let fh = try FileHandle(forUpdating: ctimeFile)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: overwrittenBytes)
        try fh.close()
        var restoreTimes = [origStat.st_atimespec, origStat.st_mtimespec]
        _ = ctimeFile.path.withCString { utimensat(AT_FDCWD, $0, &restoreTimes, 0) }
        let idAfter = try XCTUnwrap(RecordingFileIdentity.of(ctimeFile))
        XCTAssertNotEqual(
            idBefore,
            idAfter,
            "RecordingFileIdentity must include st_ctimespec so in-place equal-length mtime-restored overwrites are detected"
        )

        // 2. R28-1: Swapping sourceURL A -> B -> A inside exportRecordingArtifact cannot leak B into the exported artifact.
        let r28Suite = "W2RecordingUXTests.R28Snapshot.\(UUID().uuidString)"
        let r28Defaults = try XCTUnwrap(UserDefaults(suiteName: r28Suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: r28Suite) }
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let takeA = Data("authentic-take-A-payload-0001".utf8)
        let takeB = Data("swapped-in-take-B-payload-002".utf8)
        let sourceURL = tempDir.appendingPathComponent("snapshot-take.mov")
        let backupURL = tempDir.appendingPathComponent("snapshot-backup-A.mov")
        try takeA.write(to: sourceURL)

        let snapSettings = AppSettings(defaults: r28Defaults)
        snapSettings.setExportLocation(exportDir)
        snapSettings.recordingAutoCopy = false
        let snapCoordinator = RecordingCoordinator(settings: snapSettings)
        let receivedDifferentPath = OSAllocatedUnfairLock(initialState: false)
        snapCoordinator.exportRecordingArtifact = { stagedSource, options, _ in
            receivedDifferentPath.withLock { $0 = (stagedSource.standardizedFileURL != sourceURL.standardizedFileURL) }
            // Mutate the live `sourceURL` A -> B -> A while exporter reads `stagedSource`.
            try FileManager.default.moveItem(at: sourceURL, to: backupURL)
            try takeB.write(to: sourceURL)
            let readBytes = try Data(contentsOf: stagedSource)
            _ = try FileManager.default.replaceItemAt(sourceURL, withItemAt: backupURL)
            try readBytes.write(to: options.destination)
            return options.destination
        }

        _ = await snapCoordinator.finishRecording(
            RecordingResult(fileURL: sourceURL, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            completion: .preview
        )
        let snapPreview = try XCTUnwrap(snapCoordinator.recordingPreviewWindow)
        snapPreview.onSave?()
        let snapDeadline = Date(timeIntervalSinceNow: 3.0)
        var exportedMP4: URL?
        while (exportedMP4 == nil || snapPreview.state.delivery.isBusy) && Date() < snapDeadline {
            let files = (try? FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)) ?? []
            exportedMP4 = files.first(where: { $0.pathExtension == "mp4" && !$0.lastPathComponent.hasPrefix(".") })
            try await Task.sleep(for: .milliseconds(10))
        }
        let exportedMP4URL = try XCTUnwrap(exportedMP4)
        XCTAssertTrue(
            receivedDifferentPath.withLock { $0 },
            "Exporter must read from an isolated immutable staged snapshot rather than live sourceURL"
        )
        XCTAssertEqual(
            try Data(contentsOf: exportedMP4URL),
            takeA,
            "Swapping live sourceURL A->B->A during export must still export authentic snapshot A"
        )

        // 3. R28-3 & R28-5/Neon R28-1:
        //    (a) Atomically replacing result.fileURL inside synchronous preflight during restartAfterStop
        //        must NOT adopt or delete the replacement file B.
        //    (b) Restart unlocks `.active` immediately without blocking on old-take cleanup, and cancelling
        //        into a replacement `.setup` cockpit cannot be flipped to `.active` by detached cleanup.
        let restartSuite = "W2RecordingUXTests.R28Restart.\(UUID().uuidString)"
        let restartDefaults = try XCTUnwrap(UserDefaults(suiteName: restartSuite))
        defer { UserDefaults.standard.removePersistentDomain(forName: restartSuite) }
        let restartSettings = AppSettings(defaults: restartDefaults)
        restartSettings.showCountdown = false
        restartSettings.highlightClicks = false
        restartSettings.showKeyPressesWhileRecording = false
        restartSettings.hideDesktopIconsWhileRecording = false

        let restartCoordinator = RecordingCoordinator(settings: restartSettings)
        defer {
            restartCoordinator.recorder.state = .idle
            restartCoordinator.hideRecordingUIForTesting()
        }
        let screen = try XCTUnwrap(NSScreen.main)
        XCTAssertTrue(
            restartCoordinator.startRecordingFlow(
                withSelectedArea: CGRect(x: 40, y: 80, width: 320, height: 220),
                screen: screen
            )
        )
        let setupToolbar = try XCTUnwrap(restartCoordinator.toolbarWindowForTesting)
        let baseRequest = setupToolbar.toolbarState.request()

        let restartFile = tempDir.appendingPathComponent("restart-take.mov")
        let originalRestartBytes = Data("original-restart-take-1".utf8)
        let replacementRestartBytes = Data("externally-replaced-restart-take-2".utf8)
        try originalRestartBytes.write(to: restartFile)

        restartCoordinator.preflightLowDiskConfirmationForTesting = {
            // Synchronously replace `restartFile` BEFORE `restartAfterStop`'s queued versionTask runs.
            try? replacementRestartBytes.write(to: restartFile, options: .atomic)
            return true
        }
        let restartActive = expectation(description: "restarted recording reached active")
        restartCoordinator.startRecorderWithIncludedWindowsForTesting = { [weak restartCoordinator] _, _, _ in
            restartCoordinator?.recorder.state = .recording
            restartActive.fulfill()
        }
        restartCoordinator.restartAfterStop(
            RecordingResult(fileURL: restartFile, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            request: baseRequest
        )
        await fulfillment(of: [restartActive], timeout: 2.0)
        await restartCoordinator.recordingStartupTaskForTesting?.value
        XCTAssertEqual(
            restartCoordinator.cockpitPanelForTesting?.state.phase,
            .active,
            "Restart startup must unlock .active immediately after recorder starts"
        )
        await restartCoordinator.lastRestartCleanupTaskForTesting?.value
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: restartFile.path),
            "Replacement file placed synchronously during restart preflight must NOT be deleted"
        )
        XCTAssertEqual(try Data(contentsOf: restartFile), replacementRestartBytes)

        // Verify cancelling a restarted session and opening a replacement `.setup` cockpit stays `.setup`
        // even after detached restart cleanup finishes.
        restartCoordinator.recorder.state = .idle
        restartCoordinator.preflightLowDiskConfirmationForTesting = nil
        let secondTakeFile = tempDir.appendingPathComponent("restart-take-2.mov")
        try Data(repeating: 0x5A, count: 64 * 1024).write(to: secondTakeFile)
        let secondRestartActive = expectation(description: "second restart active")
        restartCoordinator.startRecorderWithIncludedWindowsForTesting = { [weak restartCoordinator] _, _, _ in
            restartCoordinator?.recorder.state = .recording
            secondRestartActive.fulfill()
        }
        restartCoordinator.restartAfterStop(
            RecordingResult(fileURL: secondTakeFile, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
            request: baseRequest
        )
        await fulfillment(of: [secondRestartActive], timeout: 2.0)
        await restartCoordinator.recordingStartupTaskForTesting?.value
        let detachedCleanup = restartCoordinator.lastRestartCleanupTaskForTesting
        restartCoordinator.recorder.state = .idle
        restartCoordinator.hideRecordingUIForTesting()
        XCTAssertTrue(
            restartCoordinator.startRecordingFlow(
                withSelectedArea: CGRect(x: 60, y: 100, width: 320, height: 220),
                screen: screen
            )
        )
        let replacementSetup = try XCTUnwrap(restartCoordinator.toolbarWindowForTesting)
        XCTAssertEqual(replacementSetup.state.phase, .setup)
        await detachedCleanup?.value
        XCTAssertEqual(
            replacementSetup.state.phase,
            .setup,
            "Detached restart cleanup finishing must never flip a replacement cockpit out of .setup"
        )

        // 4. Neon R28-2: Calling `invalidate()` during `sharedArtifact` source hashing must throw
        //    CancellationError and never re-create `stagingDirectory` or populate cache.
        let largeSource = tempDir.appendingPathComponent("invalidation-race.mov")
        try Data(repeating: 0x33, count: 4 * 1024 * 1024).write(to: largeSource)
        let exportCalled = OSAllocatedUnfairLock(initialState: false)
        let session = RecordingDeliverySession(
            sourceURL: largeSource,
            exporter: { _, options, _ in
                exportCalled.withLock { $0 = true }
                try Data("should-not-run".utf8).write(to: options.destination)
                return options.destination
            }
        )
        let raceTask = Task { @MainActor in
            try await session.sharedArtifactURL(format: .video, quality: .maximum, codec: .h264, progress: nil)
        }
        // Invalidate on the very next turn while `captureAsync` is hashing on the background file-I/O queue.
        await Task.yield()
        session.invalidate()
        do {
            _ = try await raceTask.value
            XCTFail("Expected CancellationError when session is invalidated during source hashing")
        } catch is CancellationError {
            // Expected
        }
        await session.stagingCleanupTaskForTesting?.value
        XCTAssertFalse(
            exportCalled.withLock { $0 },
            "Invalidated session must not start exporter after captureAsync completes"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: session.stagingDirectoryForTesting.path),
            "Invalidated session must not create or leak stagingDirectory"
        )

        // 5. R29-1: Failed restart after external replacement before `versionTask` must NEVER
        //    re-adopt or delete replacement B on either Preview Save (success) or failed Save -> Discard.
        for shouldFailSave in [false, true] {
            let r29Suite = "W2RecordingUXTests.R29UnverifiedPreview.\(shouldFailSave).\(UUID().uuidString)"
            let r29Defaults = try XCTUnwrap(UserDefaults(suiteName: r29Suite))
            defer { UserDefaults.standard.removePersistentDomain(forName: r29Suite) }
            let r29ExportDir = tempDir.appendingPathComponent("r29-exports-\(shouldFailSave)", isDirectory: true)
            try FileManager.default.createDirectory(at: r29ExportDir, withIntermediateDirectories: true)

            let r29Settings = AppSettings(defaults: r29Defaults)
            r29Settings.setExportLocation(r29ExportDir)
            r29Settings.showCountdown = false
            r29Settings.recordingAutoCopy = false
            r29Settings.highlightClicks = false
            r29Settings.showKeyPressesWhileRecording = false
            r29Settings.hideDesktopIconsWhileRecording = false

            let r29Coordinator = RecordingCoordinator(settings: r29Settings)
            defer {
                r29Coordinator.recorder.state = .idle
                r29Coordinator.hideRecordingUIForTesting()
            }
            XCTAssertTrue(
                r29Coordinator.startRecordingFlow(
                    withSelectedArea: CGRect(x: 40, y: 80, width: 320, height: 220),
                    screen: screen
                )
            )
            let r29Request = try XCTUnwrap(r29Coordinator.toolbarWindowForTesting).toolbarState.request()
            r29Coordinator.exportRecordingArtifact = { source, options, _ in
                if shouldFailSave {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                let bytes = try Data(contentsOf: source)
                try bytes.write(to: options.destination)
                return options.destination
            }

            let takeURL = tempDir.appendingPathComponent("r29-take-\(shouldFailSave).mov")
            let takeABytes = Data("r29-original-take-A".utf8)
            let takeBBytes = Data("r29-external-replacement-B".utf8)
            try takeABytes.write(to: takeURL)

            // Replace take A with B synchronously before `restartAfterStop`'s versionTask runs,
            // and cancel restart preflight so `restorePreviousRecording()` opens the preview card.
            r29Coordinator.preflightLowDiskConfirmationForTesting = {
                try? takeBBytes.write(to: takeURL, options: .atomic)
                return false
            }
            r29Coordinator.restartAfterStop(
                RecordingResult(fileURL: takeURL, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
                request: r29Request
            )
            let previewDeadline = Date(timeIntervalSinceNow: 3.0)
            while r29Coordinator.recordingPreviewWindow == nil && Date() < previewDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let restoredPreview = try XCTUnwrap(r29Coordinator.recordingPreviewWindow)

            restoredPreview.onSave?()
            let saveDeadline = Date(timeIntervalSinceNow: 3.0)
            while (shouldFailSave ? restoredPreview.state.delivery.failed == nil : r29Coordinator.recordingPreviewWindow != nil)
                    && Date() < saveDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }

            if shouldFailSave {
                XCTAssertNotNil(restoredPreview.state.delivery.failed)
                restoredPreview.requestClose()
                restoredPreview.onDiscard?()
                await r29Coordinator.lastDiscardCleanupTaskForTesting?.value
            }

            XCTAssertTrue(
                FileManager.default.fileExists(atPath: takeURL.path),
                "External replacement B (shouldFailSave=\(shouldFailSave)) must NOT be deleted after failed restart verification"
            )
            XCTAssertEqual(try Data(contentsOf: takeURL), takeBBytes)
        }

        // 6. R30-1: Failed initial source verification in ordinary `finishRecording` (e.g. A replaced by B
        //    during initial `captureAsync` hashing) must lock `.unverifiedDoNotDelete` across direct `.save`,
        //    `.preview` Save, and `.preview` Discard so replacement B is NEVER deleted.
        enum R30Scenario: String, CaseIterable {
            case directSave
            case previewSave
            case previewDiscard
        }
        for scenario in R30Scenario.allCases {
            let r30Suite = "W2RecordingUXTests.R30InitialVerify.\(scenario.rawValue).\(UUID().uuidString)"
            let r30Defaults = try XCTUnwrap(UserDefaults(suiteName: r30Suite))
            defer { UserDefaults.standard.removePersistentDomain(forName: r30Suite) }
            let r30ExportDir = tempDir.appendingPathComponent("r30-\(scenario.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: r30ExportDir, withIntermediateDirectories: true)

            let r30Settings = AppSettings(defaults: r30Defaults)
            r30Settings.setExportLocation(r30ExportDir)
            r30Settings.recordingAutoCopy = false

            let r30Coordinator = RecordingCoordinator(settings: r30Settings)
            defer { r30Coordinator.hideRecordingUIForTesting() }

            let takeURL = tempDir.appendingPathComponent("r30-initial-\(scenario.rawValue).mov")
            let takeABytes = Data("r30-original-take-A-\(scenario.rawValue)".utf8)
            let takeBBytes = Data("r30-replaced-take-B-\(scenario.rawValue)".utf8)
            try takeABytes.write(to: takeURL)

            // Simulate external replacement A -> B during initial `captureAsync` hash returning `nil`.
            r30Coordinator.captureInitialSourceVersionForTesting = { url in
                try? takeBBytes.write(to: url, options: .atomic)
                return nil
            }
            r30Coordinator.exportRecordingArtifact = { source, options, _ in
                let bytes = try Data(contentsOf: source)
                try bytes.write(to: options.destination)
                return options.destination
            }

            let completion: RecordingCompletion = (scenario == .directSave) ? .save : .preview
            let directSaved = await r30Coordinator.finishRecording(
                RecordingResult(fileURL: takeURL, duration: 1.0, format: .video, size: CGSize(width: 320, height: 240)),
                completion: completion
            )

            switch scenario {
            case .directSave:
                XCTAssertNotNil(directSaved)
            case .previewSave:
                let preview = try XCTUnwrap(r30Coordinator.recordingPreviewWindow)
                preview.onSave?()
                let deadline = Date(timeIntervalSinceNow: 3.0)
                while r30Coordinator.recordingPreviewWindow != nil && Date() < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertNil(r30Coordinator.recordingPreviewWindow)
            case .previewDiscard:
                let preview = try XCTUnwrap(r30Coordinator.recordingPreviewWindow)
                preview.requestClose()
                preview.onDiscard?()
                await r30Coordinator.lastDiscardCleanupTaskForTesting?.value
            }

            XCTAssertTrue(
                FileManager.default.fileExists(atPath: takeURL.path),
                "External replacement B must NOT be deleted on \(scenario.rawValue) when initial finishRecording verification failed"
            )
            XCTAssertEqual(try Data(contentsOf: takeURL), takeBBytes)
        }

        // 7. R31-1: Atomically replacing an interrupted recording synchronously after
        //    `recoverInterruptedRecording()` returns (before its async Task executes) must
        //    lock `.unverifiedDoNotDelete` so confirming Discard preserves replacement video B.
        let r31Suite = "W2RecordingUXTests.R31RecoveryRace.\(UUID().uuidString)"
        let r31Defaults = try XCTUnwrap(UserDefaults(suiteName: r31Suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: r31Suite) }
        let r31Settings = AppSettings(defaults: r31Defaults)
        r31Settings.recordingAutoCopy = false
        let r31Coordinator = RecordingCoordinator(settings: r31Settings)
        defer { r31Coordinator.hideRecordingUIForTesting() }

        let recoveredTakeA = try RecordingVideoFixture.make(timescale: 24)
        let replacementVideoB = try RecordingVideoFixture.make(timescale: 30)
        defer {
            try? FileManager.default.removeItem(at: recoveredTakeA)
            try? FileManager.default.removeItem(at: replacementVideoB)
        }
        let replacementVideoBBytes = try Data(contentsOf: replacementVideoB)
        InterruptedRecording.mark(recoveredTakeA, format: .video, defaults: r31Defaults)

        let recoveryTask = r31Coordinator.recoverInterruptedRecording(defaults: r31Defaults)
        // Atomically replace take A with valid video B BEFORE the recovery Task runs.
        _ = try FileManager.default.replaceItemAt(recoveredTakeA, withItemAt: replacementVideoB)
        await recoveryTask?.value

        let recoveredPreview = try XCTUnwrap(r31Coordinator.recordingPreviewWindow)
        recoveredPreview.requestClose()
        recoveredPreview.onDiscard?()
        await r31Coordinator.lastDiscardCleanupTaskForTesting?.value

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: recoveredTakeA.path),
            "External replacement video B placed before recovery Task ran must NOT be deleted on Discard"
        )
        XCTAssertEqual(try Data(contentsOf: recoveredTakeA), replacementVideoBBytes)
    }

    // MARK: - Helpers

    private func closeAllRecordingWindows() {
        for window in NSApp.windows where window is CaptureOverlayWindow
            || window is RecordingSelectionModeWindow
            || window is RecordingCockpitPanel
            || window is StageSelectionFrameWindow
            || window is TeleprompterWindow
            || window is RecordingPreviewWindow {
            window.close()
        }
    }
}
