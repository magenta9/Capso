import AppKit
import CaptureKit
@testable import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingCockpitTests: XCTestCase {
    private func makeSettings(prefix: String = "RecordingCockpitTests") throws -> AppSettings {
        let suite = "\(prefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        settings.highlightClicks = false
        settings.recordingAutoCopy = false
        return settings
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    // MARK: - 1. Complete SCK Exclusion Pre-Registration & Safe Startup Unlock

    func testCockpitTeleprompterBorderAndAuxiliaryHookArePreRegisteredInSCKExcludeWindowIDs() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = try makeSettings()
        settings.teleprompterText = "Opening line for script"

        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
        }

        // Auxiliary window hook (used for CameraPiP quick pill during Stage 2 integration)
        let auxiliaryPill = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 120, height: 32),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        auxiliaryPill.sharingType = .none
        auxiliaryPill.orderFrontRegardless()
        defer { auxiliaryPill.close() }
        let hud = KeyPressOverlayWindow(settings: settings, recordingFrame: screen.frame)
        hud.show()
        defer { hud.hideAndClose() }
        coordinator.additionalExcludedRecordingWindowsProvider = { [auxiliaryPill, hud] }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 120, y: 120, width: 480, height: 320),
            screen: screen
        )
        coordinator.toggleTeleprompter()

        let cockpit = try XCTUnwrap(coordinator.cockpitPanelForTesting)
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        XCTAssertEqual(cockpit.state.phase, .setup)
        XCTAssertEqual(cockpit.sharingType, .none)
        XCTAssertLessThanOrEqual(cockpit.frame.width, RecordingCockpitLayout.maxSetupWidth)
        XCTAssertEqual(cockpit.frame.height, RecordingCockpitLayout.barHeight, accuracy: 0.5)

        var capturedExcludeIDs: [CGWindowID] = []
        var phaseDuringStart: RecordingCockpitState.Phase?
        var controlsDisabledDuringStart: Bool?
        var canBecomeKeyDuringStart: Bool?
        var borderWindowIDDuringStart: CGWindowID = 0

        coordinator.startRecorderForTesting = { [weak coordinator] _, excludeIDs in
            capturedExcludeIDs = excludeIDs
            phaseDuringStart = coordinator?.cockpitPanelForTesting?.state.phase
            controlsDisabledDuringStart = coordinator?.cockpitPanelForTesting?.state.isActionControlsDisabled
            canBecomeKeyDuringStart = coordinator?.cockpitPanelForTesting?.canBecomeKey
            if let borderNum = coordinator?.borderWindowForTesting?.windowNumber, borderNum > 0 {
                borderWindowIDDuringStart = CGWindowID(borderNum)
            }
            coordinator?.recorder.state = .recording
        }

        let request = cockpit.toolbarState.request()
        coordinator.startRecordingForTesting(request)
        await coordinator.recordingStartupTaskForTesting?.value

        // During `startRecording`, cockpit is already ordered-in (`.starting`), non-key, disabled, and excluded.
        XCTAssertEqual(phaseDuringStart, .starting)
        XCTAssertEqual(controlsDisabledDuringStart, true)
        XCTAssertEqual(canBecomeKeyDuringStart, false)

        XCTAssertGreaterThan(cockpit.windowNumber, 0)
        XCTAssertGreaterThan(teleprompter.windowNumber, 0)
        XCTAssertGreaterThan(borderWindowIDDuringStart, 0)
        XCTAssertGreaterThan(auxiliaryPill.windowNumber, 0)

        XCTAssertTrue(capturedExcludeIDs.contains(CGWindowID(cockpit.windowNumber)))
        XCTAssertTrue(capturedExcludeIDs.contains(CGWindowID(teleprompter.windowNumber)))
        XCTAssertTrue(capturedExcludeIDs.contains(borderWindowIDDuringStart))
        XCTAssertTrue(capturedExcludeIDs.contains(CGWindowID(auxiliaryPill.windowNumber)))
        XCTAssertGreaterThan(hud.windowNumber, 0)
        XCTAssertFalse(capturedExcludeIDs.contains(CGWindowID(hud.windowNumber)))

        // Active controls unlock ONLY after `startRecording` succeeds.
        XCTAssertEqual(cockpit.state.phase, .active)
        XCTAssertFalse(cockpit.state.isActionControlsDisabled)
        XCTAssertFalse(cockpit.canBecomeKey)
        XCTAssertLessThanOrEqual(cockpit.frame.width, RecordingCockpitLayout.maxActiveWidth)

        coordinator.recorder.state = .idle
    }

    // MARK: - 2. Async Preflighting, Session Token Guard, Restart-Without-Setup & Failure Restoration

    func testAsyncLowDiskPreflightHoldsDisabledCockpitAndRestoresSetupOrHonorsSessionToken() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
        }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 420, height: 280),
            screen: screen
        )
        let cockpit = try XCTUnwrap(coordinator.cockpitPanelForTesting)
        let request = cockpit.toolbarState.request()

        // 1. Cancel during async low-disk preflight restores `.setup`.
        var continuation1: CheckedContinuation<Bool, Never>?
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            await withCheckedContinuation { continuation1 = $0 }
        }
        coordinator.startRecordingForTesting(request)
        try await waitUntil { continuation1 != nil }

        XCTAssertEqual(cockpit.state.phase, .preflighting)
        XCTAssertFalse(cockpit.canBecomeKey)
        XCTAssertTrue(cockpit.state.isActionControlsDisabled)
        XCTAssertTrue(cockpit.isVisible)
        XCTAssertGreaterThan(cockpit.windowNumber, 0)

        continuation1?.resume(returning: false)
        continuation1 = nil
        try await waitUntil { cockpit.state.phase == .setup }
        XCTAssertTrue(cockpit.canBecomeKey)
        XCTAssertFalse(cockpit.state.isActionControlsDisabled)

        // 2. Stale async preflight completion after cancel is ignored via `recordingSessionToken`.
        var startCalled = false
        coordinator.startRecorderForTesting = { _, _ in startCalled = true }
        var continuation2: CheckedContinuation<Bool, Never>?
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            await withCheckedContinuation { continuation2 = $0 }
        }
        coordinator.startRecordingForTesting(request)
        try await waitUntil { continuation2 != nil }

        coordinator.cancelPendingRecordingFlowForTesting()
        continuation2?.resume(returning: true)
        continuation2 = nil
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(startCalled, "Stale preflight completion must be ignored after session token advances")
        XCTAssertNil(coordinator.cockpitPanelForTesting)
    }

    func testRestartWithoutSetupPreRegistersStartingCockpitAndTearsDownOnFailure() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = try makeSettings()
        let tempSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("cockpit-restart-\(UUID().uuidString).mov")
        try Data("video".utf8).write(to: tempSource)
        defer { try? FileManager.default.removeItem(at: tempSource) }

        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
        }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 420, height: 280),
            screen: screen
        )
        let request = try XCTUnwrap(coordinator.cockpitPanelForTesting).toolbarState.request()
        coordinator.cancelPendingRecordingFlowForTesting()
        XCTAssertNil(coordinator.cockpitPanelForTesting)

        // Restart succeeds: cockpit is created in `.starting` BEFORE `startRecording` and excluded.
        var restartCockpitID: CGWindowID = 0
        var restartExcludedIDs: [CGWindowID] = []
        var restartPhaseBeforeUnlock: RecordingCockpitState.Phase?
        coordinator.startRecorderForTesting = { [weak coordinator] _, excludeIDs in
            restartExcludedIDs = excludeIDs
            restartPhaseBeforeUnlock = coordinator?.cockpitPanelForTesting?.state.phase
            if let num = coordinator?.cockpitPanelForTesting?.windowNumber, num > 0 {
                restartCockpitID = CGWindowID(num)
            }
            coordinator?.recorder.state = .recording
        }

        let previousResult = RecordingResult(
            fileURL: tempSource,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 420, height: 280)
        )
        coordinator.restartAfterStop(previousResult, request: request)
        await coordinator.recordingStartupTaskForTesting?.value

        XCTAssertEqual(restartPhaseBeforeUnlock, .starting)
        XCTAssertGreaterThan(restartCockpitID, 0)
        XCTAssertTrue(restartExcludedIDs.contains(restartCockpitID))
        XCTAssertEqual(coordinator.cockpitPanelForTesting?.state.phase, .active)

        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()

        // Restart failure tears down cockpit (does NOT restore `.setup` since restart had no setup).
        struct RestartStartFailure: Error {}
        let tempSource2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("cockpit-restart-fail-\(UUID().uuidString).mov")
        try Data("video2".utf8).write(to: tempSource2)
        defer { try? FileManager.default.removeItem(at: tempSource2) }

        coordinator.startRecorderForTesting = { _, _ in throw RestartStartFailure() }
        let previousResult2 = RecordingResult(
            fileURL: tempSource2,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 420, height: 280)
        )
        coordinator.restartAfterStop(previousResult2, request: request)
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertNil(coordinator.cockpitPanelForTesting)
    }

    // MARK: - 3. 0pt Teleprompter Reading-Guide Shift During Silence Warning + Detached Key Focus

    func testDockedTeleprompterShiftsZeroPtDuringActiveMorphAndSilenceWarningAndDetachesWithKeyFocus() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let settings = try makeSettings()
        settings.teleprompterText = "Hello world reading line"
        settings.warnAboutMutedMicrophone = true

        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.cancelPendingRecordingFlowForTesting()
            coordinator.hideRecordingUIForTesting()
        }

        coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 120, y: 120, width: 480, height: 320),
            screen: screen
        )
        coordinator.toggleTeleprompter()

        let cockpit = try XCTUnwrap(coordinator.cockpitPanelForTesting)
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)

        XCTAssertTrue(teleprompter.isDockedToCockpit)
        XCTAssertEqual(
            teleprompter.frame.maxY,
            cockpit.frame.minY - RecordingCockpitLayout.teleprompterDockGap,
            accuracy: 0.5
        )
        let initialCockpitMinY = cockpit.frame.minY
        let initialTeleprompterMinY = teleprompter.frame.minY
        let initialTeleprompterMaxY = teleprompter.frame.maxY

        // Start recording -> morphs from setup (<=560pt) to active (<=400pt)
        coordinator.startRecorderForTesting = { [weak coordinator] _, _ in
            coordinator?.recorder.state = .recording
        }
        coordinator.startRecordingForTesting(cockpit.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value

        XCTAssertEqual(cockpit.state.phase, .active)
        XCTAssertEqual(cockpit.frame.minY, initialCockpitMinY, accuracy: 0.5)
        XCTAssertEqual(teleprompter.frame.minY, initialTeleprompterMinY, accuracy: 0.5)
        XCTAssertEqual(teleprompter.frame.maxY, initialTeleprompterMaxY, accuracy: 0.5)

        // Trigger side-docked silence warning INSIDE cockpitPanel
        let widthBeforeWarning = cockpit.frame.width
        let cockpitWindowNumber = cockpit.windowNumber
        coordinator.showAudioWarningForTesting(.microphoneSilent)

        let warning = try XCTUnwrap(cockpit.state.activeWarning)
        XCTAssertEqual(warning.message, String(localized: "Microphone input silent"))
        let titles = warning.orderedActions.map(\.title)
        XCTAssertEqual(titles, [String(localized: "Ignore"), String(localized: "Stop")])
        XCTAssertFalse(titles.contains { $0.localizedCaseInsensitiveContains("unmute") })

        // Same windowNumber (SCK-excluded), horizontal expansion only, 0pt vertical shift for cockpit & teleprompter!
        XCTAssertEqual(cockpit.windowNumber, cockpitWindowNumber)
        XCTAssertGreaterThan(cockpit.frame.width, widthBeforeWarning)
        XCTAssertEqual(cockpit.frame.height, RecordingCockpitLayout.barHeight, accuracy: 0.5)
        XCTAssertEqual(cockpit.frame.minY, initialCockpitMinY, accuracy: 0.5)
        XCTAssertEqual(teleprompter.frame.minY, initialTeleprompterMinY, accuracy: 0.5)
        XCTAssertEqual(teleprompter.frame.maxY, initialTeleprompterMaxY, accuracy: 0.5)

        // Drag teleprompter beyond 16pt to detach; verify independent key focus while cockpit stays non-key.
        let detachedFrame = teleprompter.frame.offsetBy(dx: 0, dy: -60)
        teleprompter.applyUserDraggedFrame(detachedFrame)
        XCTAssertFalse(teleprompter.isDockedToCockpit)
        XCTAssertTrue(teleprompter.canBecomeKey)
        XCTAssertFalse(cockpit.canBecomeKey)

        // Editing works while detached
        teleprompter.state.isEditing = true
        XCTAssertTrue(teleprompter.state.isEditing)
        teleprompter.state.isEditing = false

        // Dragging back within 16pt snaps flush 4pt below cockpit
        let nearDockFrame = CGRect(
            x: cockpit.frame.midX - teleprompter.frame.width / 2,
            y: cockpit.frame.minY - RecordingCockpitLayout.teleprompterDockGap - 12 - teleprompter.frame.height,
            width: teleprompter.frame.width,
            height: teleprompter.frame.height
        )
        teleprompter.applyUserDraggedFrame(nearDockFrame)
        XCTAssertTrue(teleprompter.isDockedToCockpit)
        XCTAssertEqual(
            teleprompter.frame.maxY,
            cockpit.frame.minY - RecordingCockpitLayout.teleprompterDockGap,
            accuracy: 0.5
        )

        coordinator.recorder.state = .idle
    }

    // MARK: - 4. Retired Non-Permission Alerts, Opacity Range & Countdown Polish

    func testRetiredRecordingAlertsUseDarkHUDToastOrDeliveryFailureBarWithoutModalAlert() async throws {
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            ToastPresenter.shared.dismissCurrent(animated: false)
            coordinator.recordingPreviewWindow?.close()
        }

        // 1. No Camera Found uses darkHUD warning Toast instead of NSAlert.runModal()
        coordinator.availableCameraDeviceIDsProviderForTesting = { [] }
        coordinator.selectCameraOnlyForRecording()
        XCTAssertNil(NSApp.modalWindow)
        let noCamToast = try XCTUnwrap(ToastPresenter.shared.activeToast)
        XCTAssertEqual(noCamToast.appearance?.name, .darkAqua)
        XCTAssertTrue(noCamToast.toastMessage.contains(String(localized: "No Camera Found")))

        // 2. Post-stop Disk Space Low uses darkHUD warning Toast
        coordinator.showDiskSpaceLowToast()
        XCTAssertNil(NSApp.modalWindow)
        let diskToast = try XCTUnwrap(ToastPresenter.shared.activeToast)
        XCTAssertEqual(diskToast.appearance?.name, .darkAqua)
        XCTAssertEqual(diskToast.toastMessage, String(localized: "Recording stopped because your disk is almost full"))

        // 3. Auto-copy failure routes to RecordingPreviewWindow DeliveryFailureBar when preview exists
        let tempSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-fail-\(UUID().uuidString).mov")
        try Data("clip".utf8).write(to: tempSource)
        defer { try? FileManager.default.removeItem(at: tempSource) }

        settings.recordingAutoCopy = true
        coordinator.copyRecordingFile = { _ in false }
        coordinator.exportRecordingArtifact = { _, options, _ in
            try Data("clip".utf8).write(to: options.destination)
            return options.destination
        }
        let result = RecordingResult(
            fileURL: tempSource,
            duration: 1.0,
            format: .video,
            size: CGSize(width: 320, height: 240)
        )
        _ = await coordinator.finishRecording(result, completion: .preview)
        defer { coordinator.recordingPreviewWindow?.close() }
        await coordinator.waitForAutomaticClipboardCopyTaskForTesting(for: tempSource)
        // Allow the copy-failure observation task to run on MainActor.
        try await waitUntil { coordinator.recordingPreviewWindow?.state.delivery.failed == .copy }
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertEqual(coordinator.recordingPreviewWindow?.state.delivery.failed, .copy)
    }

    func testTeleprompterOpacityReaches100PercentAndCountdownUsesCoralDarkHUD() throws {
        let settings = try makeSettings()
        XCTAssertEqual(AppSettings.teleprompterOpacityRange, 0.30...1.0)
        settings.teleprompterOpacity = 1.0
        XCTAssertEqual(settings.teleprompterOpacity, 1.0, accuracy: 0.001)

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let countdown = CountdownWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 200),
            screen: screen
        )
        defer { countdown.cancel() }
        XCTAssertEqual(countdown.appearance?.name, .darkAqua)
        XCTAssertFalse(countdown.canBecomeKey)

        let recordingCountdownView = CountdownView(value: 3, isRecording: true, showCancel: true)
        XCTAssertEqual(recordingCountdownView.ringStrokeColor, CapsoPalette.recordStatusCoral)
        let selfTimerView = CountdownView(value: 3, isRecording: false, showCancel: true)
        XCTAssertEqual(selfTimerView.ringStrokeColor, CapsoPalette.darkAccent)
    }
}
