import AppKit
@testable import CameraKit
import CaptureKit
import Observation
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class PhaseCRecordingCountdownTests: XCTestCase {
    private func makeSettings(suitePrefix: String = "PhaseCRecordingCountdownTests") throws -> AppSettings {
        let suite = "\(suitePrefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playShutterSound = false
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = false
        settings.selfTimerPlayTickSound = false
        settings.selfTimerDurationSeconds = 5
        settings.hideDesktopIconsWhileRecording = false
        return settings
    }

    private func makeImage(width: Int = 400, height: Int = 300) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !predicate() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(predicate())
    }

    func testRecordingCountdownReusesBorderInPlaceDrawsOutsideSelectionAndClosesOnCancelOrPreflightFailure() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        settings.showCountdown = true

        let coordinator = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        coordinator.preflightLowDiskConfirmationForTesting = { true }
        coordinator.preflightKeyPressPermissionForTesting = { .continueWithoutOverlay }
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let viewRect = CGRect(x: 100, y: 120, width: 420, height: 280)
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)

        let stagingBorder = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let expectedGlobalRect = CGRect(
            x: screen.frame.origin.x + viewRect.origin.x,
            y: screen.frame.origin.y + viewRect.origin.y,
            width: viewRect.width,
            height: viewRect.height
        )
        XCTAssertEqual(stagingBorder.presentation, .liveInteractive(selectionRect: expectedGlobalRect))
        XCTAssertEqual(stagingBorder.sharingType, .none)

        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4),
            completion: .preview,
            cameraEnabled: false,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false
        )
        coordinator.startRecordingForTesting(request)

        let countdownBorder = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        XCTAssertTrue(stagingBorder === countdownBorder, "Recording countdown must reuse StageSelectionFrameWindow in place")
        XCTAssertTrue(countdownBorder.isVisible)
        XCTAssertTrue(countdownBorder.ignoresMouseEvents)
        XCTAssertEqual(countdownBorder.sharingType, .none)
        XCTAssertEqual(countdownBorder.level, OverlayWindowLevel.recordingBorder)
        XCTAssertGreaterThan(countdownBorder.level.rawValue, CameraPiPWindow.presentationWindowLevel.rawValue)
        XCTAssertLessThan(countdownBorder.level.rawValue, OverlayWindowLevel.countdownHUD.rawValue)
        XCTAssertEqual(countdownBorder.presentation, .countdownPassive(selectionRect: expectedGlobalRect))

        // Verify countdown stroke geometry sits strictly outside `expectedGlobalRect`.
        let halfStroke = StageSelectionFrameWindow.countdownLineWidth / 2
        let strokeGlobal = countdownBorder.strokeRectForTesting.offsetBy(
            dx: countdownBorder.frame.origin.x,
            dy: countdownBorder.frame.origin.y
        )
        let strokeInnerEdge = strokeGlobal.insetBy(dx: halfStroke, dy: halfStroke)
        XCTAssertEqual(strokeInnerEdge.minX, expectedGlobalRect.minX, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.minY, expectedGlobalRect.minY, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.maxX, expectedGlobalRect.maxX, accuracy: 0.5)
        XCTAssertEqual(strokeInnerEdge.maxY, expectedGlobalRect.maxY, accuracy: 0.5)

        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)

        // Preflight rejection from setup restores `.setup` cleanly; cancelling tears down border.
        coordinator.preflightLowDiskConfirmationForTesting = { false }
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)
        XCTAssertNotNil(coordinator.selectionBorderWindowForTesting)
        coordinator.startRecordingForTesting(request)
        XCTAssertEqual(coordinator.cockpitPanelForTesting?.state.phase, .setup)
        XCTAssertNotNil(coordinator.selectionBorderWindowForTesting)
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
    }

    func testRecordingStartupAtomicallySwapsCountdownBorderToRecordingBorderAndCleansUpOnThrow() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        settings.showCountdown = false

        let coordinator = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        coordinator.preflightLowDiskConfirmationForTesting = { true }
        coordinator.preflightKeyPressPermissionForTesting = { .continueWithoutOverlay }
        var didStartRecorder = false
        coordinator.stubRecorderStart { _, _, _ in
            didStartRecorder = true
        }
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
        }

        let viewRect = CGRect(x: 120, y: 140, width: 480, height: 320)
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)

        let request = RecordingRequest(
            profile: settings.recordingProfile(for: .mp4),
            completion: .preview,
            cameraEnabled: false,
            cameraDeviceID: nil,
            micEnabled: false,
            microphoneDeviceID: nil,
            systemAudioEnabled: false
        )
        coordinator.startRecordingForTesting(request)
        try await waitUntil { didStartRecorder && coordinator.recordingStartupTaskForTesting == nil }

        XCTAssertNotNil(coordinator.borderWindowForTesting)
        XCTAssertEqual(coordinator.borderWindowForTesting?.level, OverlayWindowLevel.recordingBorder)
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
        coordinator.hideRecordingUIForTesting()

        // Startup error must close the recording border and restore `.setup` on the cockpit.
        struct MockStartError: Error {}
        var didAttemptThrow = false
        coordinator.stubRecorderStart { _, _, _ in
            didAttemptThrow = true
            throw MockStartError()
        }
        coordinator.startRecordingFlow(withSelectedArea: viewRect, screen: screen)
        coordinator.startRecordingForTesting(request)
        try await waitUntil { didAttemptThrow && coordinator.recordingStartupTaskForTesting == nil }
        XCTAssertNil(coordinator.borderWindowForTesting)
        XCTAssertEqual(coordinator.cockpitPanelForTesting?.state.phase, .setup)
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.selectionBorderWindowForTesting)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
    }

    func testInPlaceAreaWindowSwitchReusesOverlayWindowsAndPreservesPointerOverPanel() throws {
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        coordinator.showAreaSelectionOverlayForTesting()
        let initialOverlays = coordinator.overlayWindowsForTesting
        let initialModeWindow = try XCTUnwrap(coordinator.selectionModeWindowForTesting)
        XCTAssertFalse(initialOverlays.isEmpty)
        XCTAssertEqual(initialModeWindow.level, OverlayWindowLevel.stageCanvas)
        XCTAssertEqual(initialModeWindow.sharingType, .none)

        // Simulate pointer resting over the floating mode rail before switching modes.
        initialOverlays.forEach { $0.setPointerOverPanel(true) }
        XCTAssertTrue(initialOverlays.allSatisfy(\.isPointerOverPanelForTesting))
        XCTAssertTrue(initialOverlays.allSatisfy { !$0.isCursorHiddenForTesting })

        let fakeWindow = WindowInfo(
            id: 99999,
            title: "Mock Window",
            appName: "MockApp",
            frame: CGRect(x: 100, y: 100, width: 400, height: 300),
            isOnScreen: true
        )
        coordinator.showWindowSelectionOverlayForTesting(windows: [fakeWindow])
        let windowModeOverlays = coordinator.overlayWindowsForTesting
        XCTAssertEqual(windowModeOverlays.count, initialOverlays.count)
        for (before, after) in zip(initialOverlays, windowModeOverlays) {
            XCTAssertTrue(before === after, "Area -> Window switch must reuse CaptureOverlayWindow in place")
            XCTAssertTrue(after.isPointerOverPanelForTesting)
        }
        XCTAssertTrue(coordinator.selectionModeWindowForTesting === initialModeWindow)

        coordinator.showAreaSelectionOverlayForTesting()
        let backToAreaOverlays = coordinator.overlayWindowsForTesting
        XCTAssertEqual(backToAreaOverlays.count, initialOverlays.count)
        for (before, after) in zip(initialOverlays, backToAreaOverlays) {
            XCTAssertTrue(before === after, "Window -> Area switch must reuse CaptureOverlayWindow in place")
            XCTAssertTrue(after.isPointerOverPanelForTesting)
            XCTAssertFalse(after.isCursorHiddenForTesting, "Cursor must stay visible while pointer remains over the mode rail")
        }
    }

    func testRecordingChangeAreaPreservesLiveCameraPiPAcrossModesAndYieldsEscape() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let initialRect = CGRect(x: 80, y: 80, width: 400, height: 300)
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        await coordinator.cameraManager.waitForPendingOperations()
        XCTAssertTrue(coordinator.cameraManager.isSessionRunning)
        XCTAssertEqual(coordinator.cameraManager.selectedDeviceID, "mock-cam")
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        coordinator.startRecordingFlow(withSelectedArea: initialRect, screen: screen)

        // Change Area must keep Camera PiP alive while entering area selection,
        // and CameraPiP presentation Escape must yield while selection overlays are active.
        coordinator.triggerChangeAreaForTesting()
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        XCTAssertNil(coordinator.toolbarWindowForTesting)
        XCTAssertFalse(coordinator.overlayWindowsForTesting.isEmpty)
        XCTAssertFalse(coordinator.shouldAllowCameraPiPPresentationEscape())

        // Selecting a new area re-mounts the toolbar with cameraEnabled synced to true
        // and updates the retained PiP frame without recreating the window.
        let updatedRect = CGRect(x: 200, y: 180, width: 520, height: 340)
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(updatedRect, screen)

        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        let toolbar = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        XCTAssertTrue(toolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(toolbar.level, OverlayWindowLevel.stageCanvas)
        XCTAssertEqual(toolbar.sharingType, .none)

        // Switching to Full Screen during Change Area must also preserve retained Camera PiP.
        coordinator.triggerChangeAreaForTesting()
        let fullScreenOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        fullScreenOverlay.onShortcutAction?(.selectFullScreen)
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
        XCTAssertEqual(coordinator.toolbarWindowForTesting?.toolbarState.cameraEnabled, true)

        // Entering Change Area again and cancelling via overlay must tear down retained PiP cleanly.
        coordinator.triggerChangeAreaForTesting()
        let secondOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        secondOverlay.onCancelled?()
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertNil(coordinator.toolbarWindowForTesting)
    }

    func testRecordingToolbarInitialCameraEnabledDoesNotRetriggerOnCameraToggledAndPiPUpdateAvoidsCornerSnap() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()

        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "mock-mic"
        let release = DispatchGroup()
        release.enter()
        let cameraManager = RecordingTestCameraSession.makeManager(microphones: ["mock-mic"]) {
            _ = release.wait(timeout: .now() + 5)
        }
        var toggleCount = 0
        let toolbar = RecordingCockpitPanel(
            phase: .setup,
            selectionRect: CGRect(x: screen.frame.origin.x + 120, y: screen.frame.origin.y + 120, width: 400, height: 300),
            screen: screen,
            settings: settings,
            recorder: ScreenRecorder(),
            initialCameraEnabled: true,
            initialCameraDeviceID: "mock-cam",
            deviceCatalog: cameraManager.deviceCatalog,
            onRecord: { _ in },
            onCameraToggled: { _, _ in
                toggleCount += 1
                return true
            },
            onChangeArea: {},
            onCancel: {},
            onCameraSettingsChanged: {}
        )
        defer { toolbar.close() }
        // The microphone is resolved only when the mounted toolbar applies its first snapshot.
        let applied = expectation(description: "Initial toolbar devices applied")
        withObservationTracking {
            _ = toolbar.toolbarState.selectedMicID
        } onChange: {
            applied.fulfill()
        }
        toolbar.show()
        XCTAssertNil(toolbar.toolbarState.selectedMicID)
        release.leave()
        await fulfillment(of: [applied], timeout: 3)
        await toolbar.cameraToggleTask?.value
        XCTAssertEqual(toolbar.toolbarState.selectedMicID, "mock-mic")
        XCTAssertTrue(toolbar.toolbarState.cameraEnabled)
        XCTAssertEqual(toolbar.toolbarState.selectedCameraID, "mock-cam")
        XCTAssertEqual(toggleCount, 0, "Mounting toolbar with initialCameraEnabled must not fire onCameraToggled")

        // Repositioning PiP near the bottom-left edge (within 60pt corner-snap radius) must honor
        // CameraPiPPlacement rather than being hijacked by handleWindowMoved corner snapping.
        let initialArea = CGRect(
            x: screen.visibleFrame.midX - 200,
            y: screen.visibleFrame.midY - 150,
            width: 400,
            height: 300
        )
        let pip = CameraPiPWindow(
            cameraManager: cameraManager,
            settings: settings,
            recordingFrame: initialArea
        )
        defer { pip.close() }
        pip.show()

        let nearCornerArea = CGRect(
            x: screen.visibleFrame.minX + 36,
            y: screen.visibleFrame.minY + 18,
            width: 220,
            height: 220
        )
        let expected = CameraPiPPlacement.frame(
            restoredFrame: nil,
            defaultSize: pip.frame.size,
            recordingFrame: nearCornerArea,
            visibleFrame: screen.visibleFrame
        )
        pip.updateRecordingFrame(nearCornerArea, reposition: true)
        XCTAssertEqual(pip.frame.origin.x, expected.origin.x, accuracy: 1.0)
        XCTAssertEqual(pip.frame.origin.y, expected.origin.y, accuracy: 1.0)
    }

    func testSelfTimerHUDUsesSharedCountdownFrameWithSharingTypeNoneAndSafeZOrder() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let hud = SelfTimerHUD()
        defer { hud.dismiss() }

        let rect = CGRect(x: 150, y: 150, width: 320, height: 220)
        hud.show(
            on: screen,
            selectionRect: rect,
            duration: 5,
            playTickSound: false,
            savedPosition: nil,
            persistPosition: { _ in },
            onComplete: {},
            onCancel: {}
        )

        let expectedGlobalRect = CGRect(
            x: screen.frame.origin.x + rect.origin.x,
            y: screen.frame.origin.y + rect.origin.y,
            width: rect.width,
            height: rect.height
        )
        let border = try XCTUnwrap(hud.borderWindowForTesting)
        XCTAssertEqual(hud.panelSharingTypeForTesting, NSWindow.SharingType.none)
        XCTAssertEqual(hud.panelLevelForTesting, OverlayWindowLevel.countdownHUD)
        XCTAssertEqual(hud.borderPanelAnimationBehaviorForTesting, NSWindow.AnimationBehavior.none)
        XCTAssertEqual(hud.borderPresentationForTesting, .countdownPassive(selectionRect: expectedGlobalRect))
        XCTAssertEqual(border.level, OverlayWindowLevel.recordingBorder)
        XCTAssertTrue(border.ignoresMouseEvents)
        XCTAssertEqual(border.sharingType, NSWindow.SharingType.none)
        XCTAssertGreaterThan(border.level.rawValue, CameraPiPWindow.presentationWindowLevel.rawValue)
        XCTAssertLessThan(border.level.rawValue, OverlayWindowLevel.countdownHUD.rawValue)
    }

    func testAllInOneSelfTimerCancelReturnsToStillStageAndRespectsModalGuard() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        var modalBlocked = false
        arbiter.isModalBlocked = { modalBlocked }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        capture.overlaySessionArbiter = arbiter
        var snapshotCalls = 0
        capture.captureLiveDisplaySnapshot = { targetScreen in
            snapshotCalls += 1
            return self.makeImage(width: Int(targetScreen.frame.width), height: Int(targetScreen.frame.height))
        }
        defer {
            capture.selfTimerHUDForTesting?.dismiss()
            capture.dismissAllInOneForTesting()
            arbiter.release(arbiter.activeHandle)
        }

        let rect = CGRect(x: 120, y: 120, width: 300, height: 200)
        let initialToolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: rect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))

        initialToolbar.onTimer?(rect)
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        let hud = try XCTUnwrap(capture.selfTimerHUDForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        _ = hud.handleLocalKeyEvent(esc)

        try await waitUntil { capture.allInOneToolbarWindowForTesting != nil }
        XCTAssertEqual(
            snapshotCalls,
            NSScreen.screens.count,
            "Cancelling Still-stage Self-Timer must capture fresh live snapshots across connected displays"
        )
        XCTAssertNil(capture.selfTimerHUDForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        // If a modal opens before the cancel fade finishes, returnToStillAfterSelfTimerCancel must NOT
        // mount freeze/toolbar over the modal and must release the arbiter cleanly.
        let secondToolbar = try XCTUnwrap(capture.allInOneToolbarWindowForTesting)
        XCTAssertNotNil(secondToolbar.selectionOverlayView?.snapSource?.field)
        secondToolbar.onTimer?(rect)
        let secondHUD = try XCTUnwrap(capture.selfTimerHUDForTesting)
        modalBlocked = true
        _ = secondHUD.handleLocalKeyEvent(esc)
        try await waitUntil { !capture.isCaptureSelectionActive && !arbiter.hasActiveSession }
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertFalse(arbiter.hasActiveSession)
    }

    func testAllInOneOnRecordingHandsOffAtomicallyAndPreservesStillWhenModalBlocked() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let settings = try makeSettings()
        let arbiter = OverlaySessionArbiter()
        var modalBlocked = false
        arbiter.isModalBlocked = { modalBlocked }

        let capture = CaptureCoordinator(settings: settings, capturePasteboard: .withUniqueName())
        let recording = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        capture.overlaySessionArbiter = arbiter
        recording.overlaySessionArbiter = arbiter
        capture.recordingCoordinator = recording
        defer {
            capture.dismissAllInOneForTesting()
            recording.cancelPendingRecordingFlowForTesting()
            arbiter.release(arbiter.activeHandle)
        }

        let rect = CGRect(x: 100, y: 100, width: 360, height: 240)
        let toolbar = try XCTUnwrap(capture.showAllInOneToolbarForTesting(
            selectionRect: rect,
            screen: screen,
            frozenImage: makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        XCTAssertEqual(arbiter.activeKind, .capture)

        // When modal-blocked, Recording rejects handoff and Still staging stays intact
        // while preserving Capture's arbiter lease.
        modalBlocked = true
        toolbar.onRecording?(rect)
        XCTAssertNotNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertNil(recording.toolbarWindowForTesting)
        XCTAssertEqual(arbiter.activeKind, .capture)

        // When unblocked, handoff transfers atomically from Capture to Recording.
        modalBlocked = false
        toolbar.onRecording?(rect)
        XCTAssertNil(capture.allInOneToolbarWindowForTesting)
        XCTAssertNotNil(recording.toolbarWindowForTesting)
        XCTAssertNotNil(recording.selectionBorderWindowForTesting)
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
    }

    func testCameraPiPApplySettingsClampsFrameToVisibleScreenAndShowToolbarPreservesInBoundsPosition() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let settings = try makeSettings(suitePrefix: "PhaseCCameraPiPClamp")
        settings.cameraShape = .circle
        settings.cameraSize = .small
        settings.cameraCustomSizePt = 0

        let coordinator = RecordingCoordinator(settings: settings, cameraManager: RecordingTestCameraSession.makeManager())
        defer { coordinator.cancelPendingRecordingFlowForTesting() }

        let initialRect = CGRect(x: 80, y: 80, width: 420, height: 300)
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        await coordinator.cameraManager.waitForPendingOperations()
        XCTAssertTrue(coordinator.cameraManager.isSessionRunning)
        XCTAssertEqual(coordinator.cameraManager.selectedDeviceID, "mock-cam")
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        coordinator.startRecordingFlow(withSelectedArea: initialRect, screen: screen)

        // 1. Place small circle flush against the bottom-right visible edge, then expand to large
        // landscape and portrait via applySettings(): frame must stay clamped inside visibleFrame.
        let smallSize = CameraPiPWindow.windowSize(shape: .circle, settings: settings)
        let bottomRightOrigin = NSPoint(
            x: visible.maxX - smallSize.width - 8,
            y: visible.minY + 8
        )
        pip.setFrameOrigin(bottomRightOrigin)

        settings.cameraShape = .landscape
        settings.cameraSize = .large
        pip.applySettings()
        XCTAssertTrue(
            visible.insetBy(dx: CameraPiPPlacement.visibleMargin - 1, dy: CameraPiPPlacement.visibleMargin - 1)
                .contains(pip.frame),
            "applySettings() must clamp expanded landscape PiP inside visibleFrame (got \(pip.frame), visible \(visible))"
        )

        settings.cameraShape = .portrait
        settings.cameraSize = .large
        pip.applySettings()
        XCTAssertTrue(
            visible.insetBy(dx: CameraPiPPlacement.visibleMargin - 1, dy: CameraPiPPlacement.visibleMargin - 1)
                .contains(pip.frame),
            "applySettings() must clamp expanded portrait PiP inside visibleFrame (got \(pip.frame), visible \(visible))"
        )

        // 2. Custom in-bounds position intersecting the recording area must be preserved across
        //    Change Area / showToolbar rebuild (not snapped back to bottom-center).
        settings.cameraShape = .circle
        settings.cameraSize = .small
        pip.applySettings()
        let nextArea = CGRect(x: 240, y: 200, width: 460, height: 320)
        let customOrigin = NSPoint(
            x: screen.frame.origin.x + nextArea.minX + 16,
            y: screen.frame.origin.y + nextArea.maxY - pip.frame.height - 16
        )
        pip.setFrameOrigin(customOrigin)
        let savedFrame = pip.frame
        XCTAssertTrue(visible.contains(savedFrame))

        coordinator.triggerChangeAreaForTesting()
        let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        overlay.onAreaSelected?(nextArea, screen)

        XCTAssertEqual(pip.frame.origin.x, savedFrame.origin.x, accuracy: 1.0)
        XCTAssertEqual(pip.frame.origin.y, savedFrame.origin.y, accuracy: 1.0)

        // 3. Disjoint or off-screen PiP frames must be repositioned back inside the recording area
        //    and visibleFrame by showToolbar so native ScreenCaptureKit capture includes the PiP.
        let offscreenOrigin = NSPoint(x: visible.maxX + 400, y: visible.maxY + 400)
        pip.setFrameOrigin(offscreenOrigin)
        if !visible.contains(pip.frame) {
            coordinator.triggerChangeAreaForTesting()
            let secondOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
            let secondArea = CGRect(x: 180, y: 160, width: 440, height: 300)
            secondOverlay.onAreaSelected?(secondArea, screen)
            let secondGlobalArea = CGRect(
                x: screen.frame.origin.x + secondArea.origin.x,
                y: screen.frame.origin.y + secondArea.origin.y,
                width: secondArea.width,
                height: secondArea.height
            )
            XCTAssertTrue(visible.contains(pip.frame))
            XCTAssertTrue(secondGlobalArea.intersects(pip.frame))
        }

        // 4. Interactive border drag completion to a disjoint area must reposition PiP inside
        //    the new area so native capture includes it, while preserving intersecting custom positions.
        let disjointArea = CGRect(
            x: visible.maxX - 360,
            y: visible.maxY - 260,
            width: 320,
            height: 220
        )
        let leftOrigin = NSPoint(x: visible.minX + 20, y: visible.minY + 20)
        pip.setFrameOrigin(leftOrigin)
        XCTAssertFalse(disjointArea.intersects(pip.frame))
        coordinator.handleInteractiveSelectionBorderChanged(disjointArea, on: screen, persistLastArea: true)
        XCTAssertTrue(
            disjointArea.intersects(pip.frame),
            "Interactive border drag completion to disjoint area must pull PiP (\(pip.frame)) inside \(disjointArea)"
        )

        // 5. Same-area reselection with a partially off-screen PiP must still reposition it back inside visibleFrame.
        let fullscreenArea = CGRect(origin: .zero, size: screen.frame.size)
        coordinator.triggerChangeAreaForTesting()
        let firstFullOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
        firstFullOverlay.onAreaSelected?(fullscreenArea, screen)
        let partiallyClippedOrigin = NSPoint(
            x: visible.maxX - pip.frame.width / 2,
            y: visible.minY + 40
        )
        pip.setFrameOrigin(partiallyClippedOrigin)
        if !visible.contains(pip.frame) {
            coordinator.triggerChangeAreaForTesting()
            let secondFullOverlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
            secondFullOverlay.onAreaSelected?(fullscreenArea, screen)
            XCTAssertTrue(
                visible.contains(pip.frame),
                "Same-area reselection must reposition partially off-screen PiP (\(pip.frame)) inside visibleFrame (\(visible))"
            )
        }

        // 6. Presentation mode: two-phase interactive border drag (live drag -> release with same rect)
        //    must update storedPiPFrame so exiting presentation lands inside the new disjoint area & visibleFrame.
        let presentationAreaA = CGRect(
            x: visible.minX + 20,
            y: visible.minY + 40,
            width: 320,
            height: 220
        )
        let presentationAreaB = CGRect(
            x: visible.maxX - 340,
            y: visible.maxY - 260,
            width: 320,
            height: 220
        )
        XCTAssertFalse(presentationAreaA.intersects(presentationAreaB))
        coordinator.handleInteractiveSelectionBorderChanged(presentationAreaA, on: screen, persistLastArea: true)
        XCTAssertTrue(presentationAreaA.intersects(pip.frame))

        pip.triggerExpandButtonForTesting()
        let enterDeadline = Date(timeIntervalSinceNow: 2.0)
        while pip.isPresentationTransitioningForTesting && Date() < enterDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pip.presentationModeActive)
        XCTAssertFalse(presentationAreaB.intersects(pip.restartRestorationState.restoredFrame))

        // Live drag updates presentation frame and recordingFrame without repositioning storedPiPFrame yet.
        coordinator.handleInteractiveSelectionBorderChanged(presentationAreaB, on: screen, persistLastArea: false)
        // Drag release passes the exact same rect with persistLastArea: true -> must reposition storedPiPFrame.
        coordinator.handleInteractiveSelectionBorderChanged(presentationAreaB, on: screen, persistLastArea: true)
        XCTAssertTrue(
            presentationAreaB.intersects(pip.restartRestorationState.restoredFrame),
            "Presentation drag completion must reposition storedPiPFrame (\(pip.restartRestorationState.restoredFrame)) into \(presentationAreaB)"
        )
        XCTAssertTrue(visible.contains(pip.restartRestorationState.restoredFrame))

        pip.exitPresentationMode()
        let exitDeadline = Date(timeIntervalSinceNow: 2.0)
        while pip.isPresentationTransitioningForTesting && Date() < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(pip.presentationModeActive)
        XCTAssertTrue(
            presentationAreaB.intersects(pip.frame),
            "Exiting presentation mode must restore PiP (\(pip.frame)) inside the moved area \(presentationAreaB)"
        )
        XCTAssertTrue(visible.contains(pip.frame))

        // 7. Circular PiP whose bounding box overlaps the recording area ONLY in a transparent corner
        //    (e.g. 160x160 circle at (500,500) vs (100,200,410,310) -> 10x10 corner) must require repositioning,
        //    while genuine overlap with the circular disc must be preserved.
        let circleRect = CGRect(x: 500, y: 500, width: 160, height: 160)
        let cornerOnlyRecording = CGRect(x: 100, y: 200, width: 410, height: 310)
        let genuineCircleRecording = CGRect(x: 100, y: 200, width: 440, height: 340)
        XCTAssertFalse(
            CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: cornerOnlyRecording),
            "10x10 transparent corner overlap must not count as visible circular PiP intersection"
        )
        XCTAssertTrue(
            CameraPiPPlacement.visibleShape(circleRect, shape: .circle, intersects: genuineCircleRecording),
            "Genuine circular disc overlap must count as visible intersection"
        )

        settings.cameraShape = .circle
        settings.cameraSize = .small
        pip.applySettings()
        let cornerArea = CGRect(
            x: visible.minX + 40,
            y: visible.minY + 40,
            width: 300,
            height: 240
        )
        let cornerOnlyOrigin = NSPoint(
            x: cornerArea.maxX - 8,
            y: cornerArea.maxY - 8
        )
        pip.setFrameOrigin(cornerOnlyOrigin)
        XCTAssertTrue(visible.contains(pip.frame))
        XCTAssertTrue(
            pip.needsReposition(for: cornerArea, visibleFrame: visible),
            "Circular PiP overlapping only in a transparent corner must request repositioning"
        )
        coordinator.handleInteractiveSelectionBorderChanged(cornerArea, on: screen, persistLastArea: true)
        XCTAssertTrue(
            CameraPiPPlacement.visibleShape(pip.frame, shape: .circle, intersects: cornerArea),
            "Repositioned circular PiP (\(pip.frame)) must have visible camera pixels inside \(cornerArea)"
        )

        // 8. Large circular PiP (220x220) repositioned onto a tiny edge-aligned recording area
        //    (40x40 at (0, 200) relative to visibleFrame) must fall back to centered intersecting
        //    placement rather than leaving the circle outside the recording area.
        let edgeSmallArea = CGRect(
            x: visible.minX,
            y: visible.minY + 200,
            width: 40,
            height: 40
        )
        let largeCircleRepositioned = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 220, height: 220),
            shape: .circle,
            recordingFrame: edgeSmallArea,
            visibleFrame: visible
        )
        XCTAssertTrue(
            visible.contains(largeCircleRepositioned),
            "Fallback placement (\(largeCircleRepositioned)) must stay within visibleFrame (\(visible))"
        )
        XCTAssertTrue(
            CameraPiPPlacement.visibleShape(largeCircleRepositioned, shape: .circle, intersects: edgeSmallArea),
            "Repositioned 220x220 circular PiP (\(largeCircleRepositioned)) must intersect edge area \(edgeSmallArea)"
        )

        settings.cameraShape = .circle
        settings.cameraSize = .large
        pip.applySettings()
        coordinator.handleInteractiveSelectionBorderChanged(edgeSmallArea, on: screen, persistLastArea: true)
        XCTAssertTrue(
            CameraPiPPlacement.visibleShape(pip.frame, shape: .circle, intersects: edgeSmallArea),
            "Live large circular PiP (\(pip.frame)) must visibly overlap tiny edge recording area \(edgeSmallArea)"
        )

        // 9. Maximum-size 400x400 circular PiP on a 40x40 corner recording area flush with
        //    the bottom-left visible corner is geometrically impossible at 400x400 and must
        //    scale down proportionally so visible camera pixels still overlap the corner area.
        let cornerSmallArea = CGRect(
            x: visible.minX,
            y: visible.minY,
            width: 40,
            height: 40
        )
        let maxCircleCornerFrame = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 400, height: 400),
            shape: .circle,
            recordingFrame: cornerSmallArea,
            visibleFrame: visible
        )
        XCTAssertTrue(
            visible.contains(maxCircleCornerFrame),
            "Corner fallback (\(maxCircleCornerFrame)) must remain inside visibleFrame (\(visible))"
        )
        XCTAssertTrue(
            CameraPiPPlacement.visibleShape(maxCircleCornerFrame, shape: .circle, intersects: cornerSmallArea),
            "Scaled-down 400x400 circular PiP (\(maxCircleCornerFrame)) must visibly overlap corner area \(cornerSmallArea)"
        )
        // Independently verify meaningful radial camera penetration (not sub-pixel 0.028pt grazing).
        let cornerOverlap = maxCircleCornerFrame.intersection(cornerSmallArea)
        let circleRadius = min(maxCircleCornerFrame.width, maxCircleCornerFrame.height) / 2
        let circleCenter = CGPoint(x: maxCircleCornerFrame.midX, y: maxCircleCornerFrame.midY)
        let closestX = min(max(circleCenter.x, cornerOverlap.minX), cornerOverlap.maxX)
        let closestY = min(max(circleCenter.y, cornerOverlap.minY), cornerOverlap.maxY)
        let radialPenetration = circleRadius - hypot(circleCenter.x - closestX, circleCenter.y - closestY)
        XCTAssertGreaterThanOrEqual(
            radialPenetration,
            12.0,
            "Corner fallback circular PiP must penetrate corner area by at least 12 pt (got \(radialPenetration) pt for \(maxCircleCornerFrame))"
        )
        // Also verify borderline grazing and IEEE-754 rounding-sensitive circular sizes
        // (273, 322, 347, 392) all scale down to >= 12 pt radial penetration.
        for side in [CGFloat(273), 322, 347, 392] {
            let scaledFrame = CameraPiPPlacement.repositionedFrame(
                size: CGSize(width: side, height: side),
                shape: .circle,
                recordingFrame: cornerSmallArea,
                visibleFrame: visible
            )
            XCTAssertTrue(visible.contains(scaledFrame))
            let overlap = scaledFrame.intersection(cornerSmallArea)
            let radius = min(scaledFrame.width, scaledFrame.height) / 2
            let closestX = min(max(scaledFrame.midX, overlap.minX), overlap.maxX)
            let closestY = min(max(scaledFrame.midY, overlap.minY), overlap.maxY)
            let penetration = radius - hypot(scaledFrame.midX - closestX, scaledFrame.midY - closestY)
            XCTAssertGreaterThanOrEqual(
                penetration,
                12.0,
                "Circular PiP of size \(side)x\(side) must scale down to >= 12 pt penetration (got \(penetration) pt for \(scaledFrame))"
            )
        }

        // 10. Live-path `needsReposition` rejects a grazing circular PiP (0.0284 pt penetration)
        //     and triggers repositioning into the selected recording area.
        settings.cameraShape = .circle
        let grazingPiP = CameraPiPWindow(cameraManager: RecordingTestCameraSession.makeManager(), settings: settings)
        defer { grazingPiP.close() }
        let grazingRect = CGRect(
            x: visible.minX + 100,
            y: visible.minY + 200,
            width: 440,
            height: 340
        )
        let grazingOrigin = CGPoint(x: grazingRect.maxX - 40, y: grazingRect.maxY - 40)
        grazingPiP.setFrame(CGRect(origin: grazingOrigin, size: CGSize(width: 273, height: 273)), display: false)
        XCTAssertTrue(
            grazingPiP.needsReposition(for: grazingRect, visibleFrame: visible),
            "Live needsReposition must reject a 0.0284 pt grazing circular PiP overlap"
        )
        grazingPiP.updateRecordingFrame(grazingRect, reposition: true)
        XCTAssertFalse(
            grazingPiP.needsReposition(for: grazingRect, visibleFrame: visible),
            "After live repositioning, circular PiP must satisfy substantive overlap without grazing"
        )

        // 11. Partially Dock-obscured corner selection (visible intersection 40x15 < 16pt):
        //     must derive a feasible positive threshold from the visible intersection (not fall back
        //     to 0.0545pt grazing) and keep `needsReposition` consistent with `repositionedFrame`.
        let dockVisible = CGRect(x: 0, y: 60, width: 1440, height: 800)
        let dockCornerArea = CGRect(x: 0, y: 35, width: 40, height: 40)
        let dockScaledFrame = CameraPiPPlacement.repositionedFrame(
            size: CGSize(width: 400, height: 400),
            shape: .circle,
            recordingFrame: dockCornerArea,
            visibleFrame: dockVisible
        )
        XCTAssertTrue(
            dockVisible.contains(dockScaledFrame),
            "Dock-obscured fallback (\(dockScaledFrame)) must stay inside visibleFrame (\(dockVisible))"
        )
        let dockOverlap = dockScaledFrame.intersection(dockCornerArea)
        let dockRadius = min(dockScaledFrame.width, dockScaledFrame.height) / 2
        let dockClosestX = min(max(dockScaledFrame.midX, dockOverlap.minX), dockOverlap.maxX)
        let dockClosestY = min(max(dockScaledFrame.midY, dockOverlap.minY), dockOverlap.maxY)
        let dockPenetration = dockRadius - hypot(dockScaledFrame.midX - dockClosestX, dockScaledFrame.midY - dockClosestY)
        XCTAssertGreaterThanOrEqual(
            dockPenetration,
            6.0,
            "Dock-obscured corner circular PiP must maintain >= 6 pt radial penetration (got \(dockPenetration) pt for \(dockScaledFrame))"
        )
        grazingPiP.setFrame(dockScaledFrame, display: false)
        XCTAssertFalse(
            grazingPiP.needsReposition(for: dockCornerArea, visibleFrame: dockVisible),
            "needsReposition must agree with repositionedFrame for partially Dock-obscured corner selections"
        )

        // 12. Live settings changes during recording:
        //     (a) Toggling Mirror must preserve the scaled corner PiP frame (never snap back to 400x400).
        //     (b) Changing shape/size must re-validate substantive overlap with recordingFrame.
        settings.cameraShape = .circle
        settings.cameraCustomSizePt = 400
        let liveCornerArea = CGRect(x: visible.minX, y: visible.minY, width: 40, height: 40)
        let cornerPiP = CameraPiPWindow(
            cameraManager: RecordingTestCameraSession.makeManager(),
            settings: settings,
            recordingFrame: liveCornerArea
        )
        defer { cornerPiP.close() }
        let scaledBeforeMirror = cornerPiP.frame
        XCTAssertLessThan(scaledBeforeMirror.width, 250, "Initial 400x400 circle on 40x40 corner must scale down")
        XCTAssertFalse(cornerPiP.needsReposition(for: liveCornerArea, visibleFrame: visible))

        settings.cameraMirror.toggle()
        cornerPiP.applySettings()
        XCTAssertEqual(
            cornerPiP.frame,
            scaledBeforeMirror,
            "Toggling Mirror during recording must preserve corner-scaled PiP size and position"
        )

        settings.cameraShape = .landscape
        cornerPiP.applySettings()
        XCTAssertTrue(visible.contains(cornerPiP.frame))
        XCTAssertFalse(
            cornerPiP.needsReposition(for: liveCornerArea, visibleFrame: visible),
            "Switching PiP shape during recording must maintain substantive overlap with recordingFrame"
        )

        settings.cameraShape = .circle
        cornerPiP.applySettings()
        XCTAssertTrue(visible.contains(cornerPiP.frame))
        XCTAssertFalse(
            cornerPiP.needsReposition(for: liveCornerArea, visibleFrame: visible),
            "Switching back to 400x400 circle during recording must rescale to maintain substantive overlap"
        )

        // 13. Astra R32-1: Oversized 400pt portrait PiP (400x711.11) on a constrained 1280x680 visible screen
        //     must scale down proportionally before clamping so it never escapes visibleFrame (normal & presentation).
        let constrainedVisible = CGRect(x: 0, y: 0, width: 1280, height: 680)
        let constrainedFullScreen = constrainedVisible
        let portrait400Size = CGSize(width: 400, height: 400 / CameraShape.portrait.aspectRatio)
        let adjustedConstrained = CameraPiPPlacement.adjustedFrameForGeometryChange(
            from: CGRect(x: 440, y: 140, width: 400, height: 400),
            requestedShape: .portrait,
            requestedSize: portrait400Size,
            recordingFrame: constrainedFullScreen,
            visibleFrame: constrainedVisible
        )
        XCTAssertTrue(
            constrainedVisible.contains(adjustedConstrained),
            "Oversized portrait PiP (\(adjustedConstrained)) must stay strictly inside constrained visibleFrame \(constrainedVisible)"
        )
        XCTAssertEqual(
            adjustedConstrained.width / adjustedConstrained.height,
            CameraShape.portrait.aspectRatio,
            accuracy: 0.02,
            "Oversized portrait PiP must preserve aspect ratio when proportionally fitted"
        )
        let repositionedConstrained = CameraPiPPlacement.repositionedFrame(
            size: portrait400Size,
            shape: .portrait,
            recordingFrame: constrainedFullScreen,
            visibleFrame: constrainedVisible
        )
        XCTAssertTrue(
            constrainedVisible.contains(repositionedConstrained),
            "repositionedFrame must fit oversized portrait PiP inside constrained visibleFrame"
        )

        // 14. Astra R32-2: Temporary corner scaling must NOT permanently shrink PiP when the
        //     recording area moves back to a large central region (in both normal and presentation modes).
        settings.cameraShape = .circle
        settings.cameraCustomSizePt = 0
        settings.cameraSize = .large // 220x220
        let largeCenterArea = CGRect(
            x: visible.minX + 160,
            y: visible.minY + 120,
            width: min(640, max(320, visible.width - 320)),
            height: min(440, max(280, visible.height - 240))
        )
        let tinyCorner8x8 = CGRect(x: visible.minX, y: visible.minY, width: 8, height: 8)
        let normalRecoverPiP = CameraPiPWindow(
            cameraManager: RecordingTestCameraSession.makeManager(),
            settings: settings,
            recordingFrame: largeCenterArea
        )
        defer { normalRecoverPiP.close() }
        XCTAssertEqual(normalRecoverPiP.frame.width, 220, accuracy: 1.0)

        normalRecoverPiP.updateRecordingFrame(tinyCorner8x8, reposition: true)
        XCTAssertLessThan(normalRecoverPiP.frame.width, 60, "Tiny 8x8 corner must temporarily scale down 220pt circle")

        normalRecoverPiP.updateRecordingFrame(largeCenterArea, reposition: true)
        XCTAssertEqual(
            normalRecoverPiP.frame.width,
            220,
            accuracy: 1.0,
            "Moving back from tiny 8x8 corner to large center area must restore requested 220pt PiP size"
        )
        XCTAssertTrue(visible.contains(normalRecoverPiP.frame))

        // Presentation mode: shrinking storedPiPFrame in 8x8 corner and moving back to large center
        // must also restore storedPiPFrame to 220x220.
        let presRecoverPiP = CameraPiPWindow(
            cameraManager: RecordingTestCameraSession.makeManager(),
            settings: settings,
            recordingFrame: largeCenterArea,
            restorationState: CameraPiPRestorationState(
                restoredFrame: CGRect(x: largeCenterArea.minX + 20, y: largeCenterArea.minY + 20, width: 220, height: 220),
                presentationModeActive: true
            )
        )
        defer { presRecoverPiP.close() }
        XCTAssertTrue(presRecoverPiP.presentationModeActive)

        presRecoverPiP.updateRecordingFrame(tinyCorner8x8, reposition: true)
        XCTAssertLessThan(
            presRecoverPiP.restartRestorationState.restoredFrame.width,
            60,
            "Presentation mode storedPiPFrame must scale down for tiny 8x8 corner"
        )

        presRecoverPiP.updateRecordingFrame(largeCenterArea, reposition: true)
        XCTAssertEqual(
            presRecoverPiP.restartRestorationState.restoredFrame.width,
            220,
            accuracy: 1.0,
            "Presentation mode storedPiPFrame must restore requested 220pt size when moving back to large center"
        )

        // 15. Consensus R33-1: Restarting directly into presentation mode with an auto-scaled
        //     `restoredFrame` (e.g. 39x39) while `recordingFrame` is larger than `initialSize`
        //     must derive `isAutomaticallyScaled` from `storedPiPFrame` (not `recordingFrame`)
        //     so the very first move to a large area restores the full requested 220x220 size.
        let restartedPresPiP = CameraPiPWindow(
            cameraManager: RecordingTestCameraSession.makeManager(),
            settings: settings,
            recordingFrame: largeCenterArea,
            restorationState: CameraPiPRestorationState(
                restoredFrame: CGRect(x: visible.minX + 20, y: visible.minY + 20, width: 39, height: 39),
                presentationModeActive: true
            )
        )
        defer { restartedPresPiP.close() }
        XCTAssertTrue(restartedPresPiP.presentationModeActive)
        let movedLargeArea = CGRect(
            x: largeCenterArea.minX + 20,
            y: largeCenterArea.minY + 20,
            width: largeCenterArea.width,
            height: largeCenterArea.height
        )
        XCTAssertTrue(
            restartedPresPiP.needsReposition(for: movedLargeArea, visibleFrame: visible),
            "Presentation-mode restart with auto-scaled storedPiPFrame must flag growth opportunity on larger area"
        )
        restartedPresPiP.updateRecordingFrame(movedLargeArea, reposition: true)
        XCTAssertEqual(
            restartedPresPiP.restartRestorationState.restoredFrame.width,
            220,
            accuracy: 1.0,
            "First move after presentation-mode restart must restore auto-scaled storedPiPFrame to requested 220pt size"
        )
    }

    func testCountdownWindowClampsToVisibleFrameNotFullScreenFrame() throws {
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Simulate 37pt top menu bar / notch, 70pt bottom Dock, and 60pt left Dock inset.
        let visibleFrame = CGRect(x: 60, y: 70, width: 1380, height: 793)
        let hudSize = CountdownView.size

        // Full-screen selection: HUD placed above selection would exceed top of screen/menu bar.
        let topClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 0, y: 0, width: 1440, height: 900),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertLessThanOrEqual(topClamped.maxY, visibleFrame.maxY - 8)
        XCTAssertGreaterThanOrEqual(topClamped.minY, visibleFrame.minY + 8)
        XCTAssertTrue(visibleFrame.contains(topClamped))

        // Bottom-left selection: HUD must clear both bottom Dock and left Dock.
        let bottomLeftClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 0, y: 860, width: 60, height: 40),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertGreaterThanOrEqual(bottomLeftClamped.minX, visibleFrame.minX + 8)
        XCTAssertGreaterThanOrEqual(bottomLeftClamped.minY, visibleFrame.minY + 8)
        XCTAssertTrue(visibleFrame.contains(bottomLeftClamped))

        // Right-edge selection: HUD must stay inside right visible edge.
        let rightClamped = CountdownWindow.targetFrame(
            forSelectionRect: CGRect(x: 1390, y: 400, width: 50, height: 100),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            size: hudSize
        )
        XCTAssertLessThanOrEqual(rightClamped.maxX, visibleFrame.maxX - 8)
        XCTAssertTrue(visibleFrame.contains(rightClamped))

        // Live CountdownWindow instantiation on NSScreen.main stays strictly within screen.visibleFrame.
        let screen = try XCTUnwrap(NSScreen.main)
        let countdown = CountdownWindow(
            selectionRect: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen
        )
        defer { countdown.cancel() }
        XCTAssertTrue(screen.visibleFrame.contains(countdown.frame))
    }
}
