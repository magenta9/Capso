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

        let settings = AppSettings(defaults: defaults)
        settings.setExportLocation(dirBefore)
        settings.recordingCompletion = .save
        settings.recordingVideoCodec = .hevc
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
        XCTAssertEqual(exportedCodecs.withLock { $0 }, [.hevc])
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
        try await Task.sleep(for: .milliseconds(50))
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
        try await Task.sleep(for: .milliseconds(50))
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

        let cleanupDeadline = Date(timeIntervalSinceNow: 2.0)
        while FileManager.default.fileExists(atPath: stagingDir.path) && Date() < cleanupDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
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
