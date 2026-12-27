// App/Tests/RecordingConsolidationTests.swift
import AppKit
import CameraKit
import CaptureKit
@testable import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingConsolidationTests: XCTestCase {
    private func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline {
                return
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private func makeEscapeEvent(
        type: NSEvent.EventType,
        windowNumber: Int = 0,
        isARepeat: Bool = false
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: isARepeat,
            keyCode: 53
        ))
    }

    private func disarmEscapeSwallower() {
        if let escUp = try? makeEscapeEvent(type: .keyUp) {
            _ = EscapeKeyPressSwallower.shared.handle(escUp)
        }
    }

    func testRecordingCockpitHostsWarningsAndInlineDiscardWithoutStealingFocusOrVerticalShift() throws {
        let suite = "RecordingConsolidationTests.Cockpit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let recorder = ScreenRecorder()
        let window = RecordingCockpitPanel(
            phase: .active,
            selectionRect: CGRect(x: 200, y: 200, width: 400, height: 300),
            screen: screen,
            settings: settings,
            recorder: recorder
        )
        defer { window.close() }

        XCTAssertEqual(window.sharingType, .none)
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        let baseHeight = window.frame.height
        let baseWidth = window.frame.width
        let baseMinY = window.frame.minY
        XCTAssertEqual(baseHeight, RecordingCockpitLayout.barHeight, accuracy: 0.5)

        // Side-docked warning expands horizontally INSIDE cockpitPanel with 0pt vertical shift
        window.showWarning(
            message: "Microphone input silent",
            actions: [
                RecordingCockpitWarningAction(title: "Ignore", isProminent: false, perform: {}),
                RecordingCockpitWarningAction(title: "Stop", isProminent: true, perform: {}),
            ]
        )
        XCTAssertNotNil(window.state.activeWarning)
        XCTAssertGreaterThan(window.frame.width, baseWidth)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 0.5)
        XCTAssertEqual(window.frame.minY, baseMinY, accuracy: 0.5)

        window.dismissWarning()
        XCTAssertNil(window.state.activeWarning)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 0.5)
        XCTAssertEqual(window.frame.minY, baseMinY, accuracy: 0.5)

        // Inline discard confirmation replaces blocking modal NSAlert with 0pt vertical shift
        var confirmed = false
        var cancelled = false
        window.showDiscardConfirmation(
            for: .restart,
            onConfirm: { confirmed = true },
            onCancel: { cancelled = true }
        )
        XCTAssertEqual(window.state.pendingDiscard?.action, .restart)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 0.5)
        XCTAssertEqual(window.frame.minY, baseMinY, accuracy: 0.5)

        window.state.onCancelDiscard?()
        XCTAssertTrue(cancelled)
        XCTAssertFalse(confirmed)
        window.dismissDiscardConfirmation()
        XCTAssertNil(window.state.pendingDiscard)
        XCTAssertEqual(window.frame.height, baseHeight, accuracy: 0.5)
        XCTAssertEqual(window.frame.minY, baseMinY, accuracy: 0.5)
    }

    func testCameraMenuBuilderAndCameraPiPExposeDeviceSelection() throws {
        let suite = "RecordingConsolidationTests.Camera.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        let fakeCameras = [
            CaptureDeviceDescriptor(id: "cam-1", name: "Studio Display Camera", isBuiltIn: true),
            CaptureDeviceDescriptor(id: "cam-2", name: "Continuity Camera", isBuiltIn: false, isContinuityCamera: true),
        ]

        var selectedID: String? = "unset"
        let builder = CameraMenuBuilder(settings: settings)
        builder.camerasOverride = fakeCameras
        builder.selectedCameraID = "cam-1"
        builder.onCameraSelected = { selectedID = $0 }
        let menu = builder.buildMenu()
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains(String(localized: "None")))
        XCTAssertTrue(titles.contains("Studio Display Camera"))
        XCTAssertTrue(titles.contains("Continuity Camera"))

        let secondItem = try XCTUnwrap(menu.items.first { $0.title == "Continuity Camera" })
        _ = secondItem.target?.perform(secondItem.action, with: secondItem)
        XCTAssertEqual(selectedID, "cam-2")

        // CameraPiPWindow context menu exposes camera device selection
        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        defer { pip.close() }
        var pipSelected: String? = "unset"
        pip.onCameraSelected = { pipSelected = $0 }
        let pipMenu = pip.makeContextMenu()
        XCTAssertTrue(pipMenu.items.map(\.title).contains(String(localized: "Camera").uppercased()))
        let noneItem = try XCTUnwrap(pipMenu.items.first { $0.title == String(localized: "None") })
        _ = noneItem.target?.perform(noneItem.action, with: noneItem)
        XCTAssertNil(pipSelected)
    }

    func testTeleprompterOpacityPersistsAndClamps() throws {
        let suite = "RecordingConsolidationTests.Teleprompter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let standardBefore = UserDefaults.standard.object(forKey: "teleprompterOpacity") as? Double
        let settings = AppSettings(defaults: defaults)

        let first = TeleprompterState(settings: settings)
        XCTAssertEqual(first.backgroundOpacity, TeleprompterState.defaultOpacity, accuracy: 0.001)

        first.backgroundOpacity = 0.52
        XCTAssertEqual(settings.teleprompterOpacity, 0.52, accuracy: 0.001)
        XCTAssertEqual(AppSettings(defaults: defaults).teleprompterOpacity, 0.52, accuracy: 0.001)

        let reloaded = TeleprompterState(settings: AppSettings(defaults: defaults))
        XCTAssertEqual(reloaded.backgroundOpacity, 0.52, accuracy: 0.001)

        reloaded.backgroundOpacity = 2.0
        XCTAssertEqual(reloaded.backgroundOpacity, TeleprompterState.opacityRange.upperBound, accuracy: 0.001)
        XCTAssertEqual(settings.teleprompterOpacity, AppSettings.teleprompterOpacityRange.upperBound, accuracy: 0.001)

        // Isolated AppSettings suite must never leak writes into UserDefaults.standard.
        let standardAfter = UserDefaults.standard.object(forKey: "teleprompterOpacity") as? Double
        XCTAssertEqual(standardBefore, standardAfter)
    }

    func testCountdownWindowSupportsHoverClickCancelWithoutBecomingKey() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        var didCancel = false
        let countdown = CountdownWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 200),
            screen: screen,
            onCancel: { didCancel = true }
        )
        defer { countdown.cancel() }

        XCTAssertFalse(countdown.ignoresMouseEvents)
        XCTAssertTrue(countdown.acceptsMouseMovedEvents)
        XCTAssertFalse(countdown.canBecomeKey)
        XCTAssertFalse(countdown.canBecomeMain)

        countdown.cancelByUserClick()
        XCTAssertTrue(didCancel)
    }

    func testRecordingPreviewWindowCardSizeParityAndSaveGuard() throws {
        let suite = "RecordingConsolidationTests.Preview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessCardSize = .small

        let state = RecordingPreviewState()
        let window = RecordingPreviewWindow(
            thumbnail: nil,
            videoURL: nil,
            duration: "00:05",
            fileSize: "1.2 MB",
            state: state,
            settings: settings
        )
        defer { window.close() }

        XCTAssertEqual(window.cardSize, .small)
        XCTAssertEqual(window.frame.size.width, QuickAccessCardSize.small.panelSize.width, accuracy: 1.0)

        state.delivery.begin(.save)
        window.requestClose()
        XCTAssertFalse(state.isConfirmingDiscard)

        state.delivery.finish()
        window.requestClose()
        XCTAssertTrue(state.isConfirmingDiscard)
    }

    func testCameraPiPClickThroughAllowsOptionOverrideAndImmediateDisableRestore() throws {
        let suite = "RecordingConsolidationTests.PiPClickThrough.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.cameraPiPClickThrough = true
        settings.cameraPiPFadeOnHover = true

        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        defer { pip.close() }

        XCTAssertFalse(pip.ignoresMouseEvents)

        // Hovering activates click-through and fades opacity.
        pip.setPointerInsideForTesting(true)
        XCTAssertTrue(pip.ignoresMouseEvents)
        XCTAssertEqual(pip.alphaValue, CameraPiPPlacement.fadeHoverAlpha, accuracy: 0.01)

        // Holding Option temporarily suspends click-through and restores full opacity so user can interact / right-click.
        pip.updateOptionModifierHeld(true)
        XCTAssertFalse(pip.ignoresMouseEvents)
        XCTAssertTrue(pip.isResizeHandleVisibleForTesting)

        // Releasing Option re-engages click-through while pointer remains inside.
        pip.updateOptionModifierHeld(false)
        XCTAssertTrue(pip.ignoresMouseEvents)

        // Turning off Click-Through immediately restores ignoresMouseEvents = false.
        settings.cameraPiPClickThrough = false
        XCTAssertFalse(pip.ignoresMouseEvents)
    }

    func testCameraPiPCircleHitTestingDoubleClickFullscreenWindowLevelsAndEscapeExit() throws {
        let suite = "RecordingConsolidationTests.PiPFullscreen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.cameraShape = .circle

        // 1. Circle hit-testing excludes transparent corners outside the disc.
        let size = CGSize(width: 200, height: 200)
        XCTAssertTrue(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 100, y: 100), in: size, shape: .circle, isPresentationMode: false))
        XCTAssertFalse(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 5, y: 5), in: size, shape: .circle, isPresentationMode: false))
        XCTAssertFalse(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 195, y: 5), in: size, shape: .circle, isPresentationMode: false))
        XCTAssertFalse(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 5, y: 195), in: size, shape: .circle, isPresentationMode: false))
        XCTAssertFalse(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 195, y: 195), in: size, shape: .circle, isPresentationMode: false))
        // Presentation mode and rectangular shapes allow corner points.
        XCTAssertTrue(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 5, y: 5), in: size, shape: .circle, isPresentationMode: true))
        XCTAssertTrue(CameraPiPWindow.isPointInsideVisibleShape(CGPoint(x: 5, y: 5), in: size, shape: .square, isPresentationMode: false))

        // 2. Circular resize handle sits inside the visible circle boundary, not in the transparent corner.
        let circleHandle = CameraPiPWindow.resizeHandleRect(in: size, shape: .circle)
        let handleCenter = CGPoint(x: circleHandle.midX, y: circleHandle.midY)
        XCTAssertTrue(CameraPiPWindow.isPointInsideVisibleShape(handleCenter, in: size, shape: .circle, isPresentationMode: false))

        // 3. Window levels keep controls and teleprompter strictly above fullscreen camera presentation.
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let recordingFrame = CGRect(x: 100, y: 100, width: 640, height: 480)
        let controls = RecordingCockpitPanel(
            phase: .active,
            selectionRect: recordingFrame,
            screen: screen,
            settings: settings,
            recorder: ScreenRecorder()
        )
        let teleprompter = TeleprompterWindow(screen: screen, settings: settings)
        defer {
            controls.close()
            teleprompter.close()
        }
        XCTAssertLessThan(CameraPiPWindow.presentationWindowLevel.rawValue, controls.level.rawValue)
        XCTAssertLessThan(CameraPiPWindow.presentationWindowLevel.rawValue, teleprompter.level.rawValue)

        // 4. Single-click does NOT trigger fullscreen; double-click and expand button do.
        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings, recordingFrame: recordingFrame)
        defer { pip.close() }
        let centerInWindow = NSPoint(x: pip.frame.width / 2, y: pip.frame.height / 2)
        let singleDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: centerInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: pip.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let singleUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: centerInWindow,
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: pip.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0
        ))
        pip.mouseDown(with: singleDown)
        pip.mouseUp(with: singleUp)
        XCTAssertFalse(pip.presentationModeActive, "Single-click must not enter fullscreen presentation")

        // 5. Restored presentation mode shows Exit Full Screen button and exits on Escape even during recording.
        let presentedPiP = CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: settings,
            recordingFrame: recordingFrame,
            restorationState: CameraPiPRestorationState(
                restoredFrame: CGRect(x: 120, y: 120, width: 200, height: 200),
                presentationModeActive: true
            )
        )
        defer { presentedPiP.close() }
        XCTAssertTrue(presentedPiP.presentationModeActive)
        XCTAssertTrue(presentedPiP.isExitFullScreenButtonVisibleForTesting)
        XCTAssertEqual(presentedPiP.level, CameraPiPWindow.presentationWindowLevel)

        let escEvent = try makeEscapeEvent(type: .keyDown, windowNumber: presentedPiP.windowNumber)
        defer { disarmEscapeSwallower() }
        XCTAssertTrue(presentedPiP.handlePresentationEscapeEvent(escEvent))
        XCTAssertFalse(presentedPiP.presentationModeActive)
        XCTAssertFalse(presentedPiP.isExitFullScreenButtonVisibleForTesting)
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testCameraPiPPresentationEscapeYieldsWhenGatedAndSwallowsHeldRepeatsOnExit() throws {
        let suite = "RecordingConsolidationTests.PiPEscapePriority.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            disarmEscapeSwallower()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        let recordingFrame = CGRect(x: 100, y: 100, width: 640, height: 480)

        // 1. Coordinator gate blocks PiP presentation Escape while teleprompter is editing or escape routing is active.
        let coordinator = RecordingCoordinator(settings: settings)
        XCTAssertTrue(coordinator.shouldAllowCameraPiPPresentationEscape())

        coordinator.toggleTeleprompter()
        defer { coordinator.closeTeleprompter() }
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        teleprompter.state.isEditing = true
        XCTAssertFalse(
            coordinator.shouldAllowCameraPiPPresentationEscape(),
            "PiP presentation Escape must yield while teleprompter is editing"
        )
        teleprompter.state.isEditing = false
        XCTAssertTrue(coordinator.shouldAllowCameraPiPPresentationEscape())

        coordinator.escapeMonitorForTesting.start()
        defer { coordinator.escapeMonitorForTesting.stop() }
        XCTAssertFalse(
            coordinator.shouldAllowCameraPiPPresentationEscape(),
            "PiP presentation Escape must yield while coordinator escape routing is active"
        )
        coordinator.escapeMonitorForTesting.stop()
        XCTAssertTrue(coordinator.shouldAllowCameraPiPPresentationEscape())

        // 2. CameraPiPWindow respects shouldHandlePresentationEscape and arms EscapeKeyPressSwallower only when exiting.
        let presentedPiP = CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: settings,
            recordingFrame: recordingFrame,
            restorationState: CameraPiPRestorationState(
                restoredFrame: CGRect(x: 120, y: 120, width: 200, height: 200),
                presentationModeActive: true
            )
        )
        defer { presentedPiP.close() }

        var allowPresentationEscape = false
        presentedPiP.shouldHandlePresentationEscape = { allowPresentationEscape }

        let escDown = try makeEscapeEvent(type: .keyDown, windowNumber: presentedPiP.windowNumber)
        XCTAssertFalse(presentedPiP.handlePresentationEscapeEvent(escDown))
        XCTAssertTrue(presentedPiP.presentationModeActive)
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)

        allowPresentationEscape = true
        XCTAssertTrue(presentedPiP.handlePresentationEscapeEvent(escDown))
        XCTAssertFalse(presentedPiP.presentationModeActive)
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)

        let escRepeat = try makeEscapeEvent(type: .keyDown, windowNumber: presentedPiP.windowNumber, isARepeat: true)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escRepeat), "Held Escape autorepeat must be swallowed")

        let escUp = try makeEscapeEvent(type: .keyUp, windowNumber: presentedPiP.windowNumber)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escUp))
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testCaptureOverlayIgnoresUnmappedCShortcut() {
        XCTAssertNil(CaptureOverlayShortcutAction(keyCode: 8))
    }

    func testRecordingPreviewBlocksSaveSaveAsAndDiscardWhileCopyInProgress() async throws {
        let suite = "RecordingConsolidationTests.PreviewCopyGuard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("clip.mov")
        try Data("clip-bytes".utf8).write(to: source)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: source, duration: 2.0, format: .video, size: CGSize(width: 320, height: 240))
        _ = await coordinator.finishRecording(result, completion: .preview)

        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        defer { preview.close() }

        preview.state.delivery.begin(.copy)
        preview.onSave?()
        preview.onSaveAs?()
        preview.requestClose()
        preview.onDiscard?()

        XCTAssertEqual(coordinator.openPreviewCountForTesting, 1, "Preview must remain open while copy is active")
        XCTAssertEqual(preview.state.delivery.active, .copy, "Save must be blocked while copy is active")
        XCTAssertFalse(preview.state.isConfirmingDiscard, "Close/Discard must be blocked while copy is active")
    }

    func testWarningBannerOrdersSecondaryActionsLeftAndPrimaryActionRight() {
        let banner = RecordingCockpitState.WarningBanner(
            message: "Microphone input silent",
            actions: [
                RecordingCockpitWarningAction(title: "Stop", isProminent: true, perform: {}),
                RecordingCockpitWarningAction(title: "Don't Warn Again", isProminent: false, perform: {}),
                RecordingCockpitWarningAction(title: "Ignore", isProminent: false, perform: {}),
            ]
        )
        XCTAssertEqual(banner.orderedActions.map(\.title), ["Don't Warn Again", "Ignore", "Stop"])
    }

    func testRecordingToolbarCameraMenuIncludesDevicesAndPiPOptions() throws {
        let suite = "RecordingConsolidationTests.ToolbarCameraMenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let cameras = [
            CaptureDeviceDescriptor(id: "cam-1", name: "Studio Display Camera", isBuiltIn: true),
            CaptureDeviceDescriptor(id: "cam-2", name: "External Webcam", isBuiltIn: false),
        ]

        var picked: String?
        let pipBuilder = CameraMenuBuilder(settings: settings)
        pipBuilder.camerasOverride = cameras
        pipBuilder.selectedCameraID = "cam-1"
        pipBuilder.onCameraSelected = { picked = $0 }
        let pipMenu = pipBuilder.buildMenu()
        let pipTitles = pipMenu.items.map(\.title)
        XCTAssertTrue(pipTitles.contains(String(localized: "None")))
        XCTAssertTrue(pipTitles.contains("Studio Display Camera"))
        XCTAssertTrue(pipTitles.contains("External Webcam"))
        XCTAssertTrue(pipTitles.contains(String(localized: "Shape").uppercased()))
        XCTAssertTrue(pipTitles.contains(String(localized: "Size").uppercased()))
        XCTAssertTrue(pipTitles.contains(String(localized: "Mirror")))
        XCTAssertTrue(pipTitles.contains(String(localized: "Fade on Hover")))
        XCTAssertTrue(pipTitles.contains(String(localized: "Click Through PiP")))

        let externalItem = try XCTUnwrap(pipMenu.items.first { $0.title == "External Webcam" })
        _ = externalItem.target?.perform(externalItem.action, with: externalItem)
        XCTAssertEqual(picked, "cam-2")
    }

    func testTeleprompterIgnoresModifiedSpaceAndExitsEditingOnEscapeViaSendEvent() throws {
        let suite = "RecordingConsolidationTests.TeleprompterKeys.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            disarmEscapeSwallower()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = "Sample script text"

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let window = TeleprompterWindow(screen: screen, settings: settings)
        defer { window.close() }

        XCTAssertFalse(window.state.isEditing)
        XCTAssertFalse(window.state.isScrolling)

        // Modified Space (Cmd, Ctrl, Option, Shift) must NOT toggle scrolling.
        for modifier in [NSEvent.ModifierFlags.command, .control, .option, .shift] {
            let modifiedSpace = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifier, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
            ))
            XCTAssertFalse(window.shouldHandleSpaceToggle(for: modifiedSpace))
            window.sendEvent(modifiedSpace)
            XCTAssertFalse(window.state.isScrolling)
        }

        // Unmodified Space toggles scrolling when not editing.
        let plainSpace = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        XCTAssertTrue(window.shouldHandleSpaceToggle(for: plainSpace))
        window.sendEvent(plainSpace)
        XCTAssertTrue(window.state.isScrolling)

        // Escape exits editing cleanly through sendEvent even when recording escape monitor is inactive,
        // and arms EscapeKeyPressSwallower so held autorepeats do not bleed through.
        window.state.isEditing = true
        let escEvent = try makeEscapeEvent(type: .keyDown, windowNumber: window.windowNumber)
        XCTAssertTrue(window.shouldHandleEscapeExitEditing(for: escEvent))
        window.sendEvent(escEvent)
        XCTAssertFalse(window.state.isEditing)
        XCTAssertTrue(EscapeKeyPressSwallower.shared.isSwallowing)

        let escRepeat = try makeEscapeEvent(type: .keyDown, windowNumber: window.windowNumber, isARepeat: true)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escRepeat), "Held Escape repeat must be swallowed after exiting editing")

        let escUp = try makeEscapeEvent(type: .keyUp, windowNumber: window.windowNumber)
        XCTAssertNil(EscapeKeyPressSwallower.shared.handle(escUp))
        XCTAssertFalse(EscapeKeyPressSwallower.shared.isSwallowing)
    }

    func testRecordingIncludesCameraPiPAndAllowsLiveToggling() async throws {
        let suite = "RecordingConsolidationTests.LivePiP.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.showCountdown = false
        settings.showCursor = true
        settings.hideDesktopIconsWhileRecording = false
        let coordinator = RecordingCoordinator(
            settings: settings, cameraManager: RecordingTestCameraSession.makeManager()
        )
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        coordinator.requestCameraAccessAndStartForTesting = {}
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let screen = try XCTUnwrap(NSScreen.main)
        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 40, y: 40, width: 640, height: 480), screen: screen)
        let request = try XCTUnwrap(coordinator.toolbarWindowForTesting).toolbarState.request()
        XCTAssertTrue(request.cameraEnabled)
        coordinator.stubRecorderStart { [weak coordinator] config, excluded, _ in
            XCTAssertTrue(config.showCursor)
            XCTAssertTrue(pip.isVisible)
            XCTAssertGreaterThan(pip.windowNumber, 0)
            XCTAssertFalse(excluded.contains(CGWindowID(pip.windowNumber)))
            coordinator?.recorder.state = .recording
        }
        coordinator.startRecordingForTesting(request)
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertTrue(coordinator.isRecording)
        coordinator.toggleStandaloneCameraOverlay()
        XCTAssertFalse(pip.isVisible)
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        coordinator.toggleStandaloneCameraOverlay()
        await coordinator.standaloneCameraOverlayTaskForTesting?.value
        XCTAssertTrue(coordinator.isStandaloneCameraOverlayVisible)
    }

    func testCameraOverlaySessionTokenPreventsStaleAsyncTasksFromMutatingNewSessionOrReopeningPiP() async throws {
        let suite = "RecordingConsolidationTests.CameraToken.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let coordinator = RecordingCoordinator(
            settings: settings,
            cameraManager: RecordingTestCameraSession.makeManager()
        )
        defer { coordinator.hideRecordingUIForTesting() }

        var stopCount = 0
        coordinator.onCameraStopForTesting = { stopCount += 1 }

        var pendingStarts: [CheckedContinuation<Void, Error>] = []
        coordinator.requestCameraAccessAndStartForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                pendingStarts.append(continuation)
            }
        }

        // 1. Standalone overlay: start #1 -> cancel/dismiss -> start #2 while #1 is suspended.
        coordinator.toggleStandaloneCameraOverlay()
        try await waitUntil { pendingStarts.count == 1 }
        let staleTask = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)

        coordinator.toggleStandaloneCameraOverlay() // dismisses & cancels #1
        coordinator.toggleStandaloneCameraOverlay() // starts #2
        try await waitUntil { pendingStarts.count == 2 }
        let freshTask = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)
        let stopsBeforeStaleResume = stopCount

        // Resume stale task #1: must NOT stop new camera, clear freshTask, or open PiP.
        pendingStarts[0].resume()
        await staleTask.value
        XCTAssertEqual(stopCount, stopsBeforeStaleResume, "Stale task must not stop the new camera session")
        XCTAssertNotNil(coordinator.standaloneCameraOverlayTaskForTesting, "Stale task defer must not clear new task handle")
        XCTAssertNil(coordinator.cameraPiPWindowForTesting, "Stale task must not open PiP for an older token")

        // Resume fresh task #2: opens PiP cleanly.
        pendingStarts[1].resume()
        await freshTask.value
        XCTAssertTrue(coordinator.isStandaloneCameraOverlayVisible)
        XCTAssertNil(coordinator.standaloneCameraOverlayTaskForTesting)

        // 2. Dismissing while a standalone camera task is in flight must never let it re-open PiP.
        coordinator.toggleStandaloneCameraOverlay() // dismisses live PiP
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        coordinator.toggleStandaloneCameraOverlay() // starts #3
        try await waitUntil { pendingStarts.count == 3 }
        let dismissedTask = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)
        coordinator.hideRecordingUIForTesting() // invalidates token & tears down
        pendingStarts[2].resume()
        await dismissedTask.value
        XCTAssertNil(coordinator.cameraPiPWindowForTesting, "Stale standalone task must not re-open a dismissed PiP")

        // 3. onCameraToggled (handleCameraToggled): disabling & re-enabling while awaiting access
        // must not let stale task stop the new session or open/close PiP.
        let toggleTaskA = Task { await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-A") }
        try await waitUntil { pendingStarts.count == 4 }

        let disableResult = await coordinator.handleCameraToggled(enabled: false, deviceID: nil)
        XCTAssertTrue(disableResult)
        let toggleTaskB = Task { await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-B") }
        try await waitUntil { pendingStarts.count == 5 }

        let stopsBeforeToggleAResume = stopCount
        pendingStarts[3].resume()
        let resultA = await toggleTaskA.value
        XCTAssertFalse(resultA)
        XCTAssertEqual(stopCount, stopsBeforeToggleAResume, "Stale toggle task must not stop newer camera session")
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)

        pendingStarts[4].resume()
        let resultB = await toggleTaskB.value
        XCTAssertTrue(resultB)
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)

        // 4. Stale error after token advance must be ignored (no stop, no PiP close, no alert).
        let toggleTaskC = Task { await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-C") }
        try await waitUntil { pendingStarts.count == 6 }
        let toggleTaskD = Task { await coordinator.handleCameraToggled(enabled: true, deviceID: "cam-D") }
        try await waitUntil { pendingStarts.count == 7 }

        pendingStarts[6].resume()
        let resultD = await toggleTaskD.value
        XCTAssertTrue(resultD)
        let livePiP = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        let stopsBeforeStaleError = stopCount

        pendingStarts[5].resume(throwing: CameraError.permissionDenied)
        let resultC = await toggleTaskC.value
        XCTAssertFalse(resultC)
        XCTAssertEqual(stopCount, stopsBeforeStaleError, "Stale camera error must not stop active camera")
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === livePiP, "Stale camera error must not tear down active PiP")
    }

    func testExcludedWindowIDsNeverExcludesClickHighlightCameraPiPOrKeyPressOverlay() throws {
        let suite = "RecordingConsolidationTests.ExcludeGuard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)

        let clickHighlight = ClickHighlightWindow(displayID: screen.displayID)
        clickHighlight.showWindow()
        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        pip.show()
        let keyPress = KeyPressOverlayWindow(
            settings: settings,
            recordingFrame: CGRect(x: 100, y: 100, width: 400, height: 300)
        )
        keyPress.show()
        let teleprompter = TeleprompterWindow(screen: screen, settings: settings)
        teleprompter.show()
        defer {
            clickHighlight.hideWindow()
            clickHighlight.close()
            pip.close()
            keyPress.hideAndClose()
            teleprompter.close()
        }

        let excluded = RecordingCoordinator.excludedWindowIDs(
            for: [clickHighlight, pip, keyPress, teleprompter]
        )

        XCTAssertGreaterThan(clickHighlight.windowNumber, 0)
        XCTAssertFalse(excluded.contains(CGWindowID(clickHighlight.windowNumber)), "ClickHighlightWindow must never be excluded")
        XCTAssertFalse(excluded.contains(CGWindowID(pip.windowNumber)), "CameraPiPWindow must never be excluded")
        XCTAssertFalse(excluded.contains(CGWindowID(keyPress.windowNumber)), "KeyPressOverlayWindow must never be excluded")
        XCTAssertTrue(excluded.contains(CGWindowID(teleprompter.windowNumber)), "Control windows must still be excluded")
    }
}
