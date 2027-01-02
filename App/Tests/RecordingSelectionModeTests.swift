import AppKit
import enum RecordingKit.RecordingError
import XCTest
@testable import Capso
import SharedKit

@MainActor
final class RecordingSelectionModeTests: XCTestCase {
    func testLetterShortcutsMapToEveryRecordingSelectionMode() {
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 0), .selectArea)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 13), .selectWindow)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 3), .selectFullScreen)
        XCTAssertEqual(CaptureOverlayShortcutAction(keyCode: 15), .reuseLastArea)
        XCTAssertNil(CaptureOverlayShortcutAction(keyCode: 12))
    }

    func testOverlayRoutesARecordingModeShortcutExactlyOnce() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            presetsDisabled: true,
            allowsMultiWindowSelection: false
        )
        var requestedActions: [CaptureOverlayShortcutAction] = []
        window.onShortcutAction = { requestedActions.append($0) }

        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))

        XCTAssertNil(window.handleLocalKeyEvent(event))
        XCTAssertEqual(requestedActions, [.selectWindow])
    }

    func testOverlayLeavesModifiedLetterShortcutsUntouched() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        let window = CaptureOverlayWindow(
            screen: screen,
            settings: settings,
            handlesGlobalKeyEvents: true,
            presetsDisabled: true,
            allowsMultiWindowSelection: false
        )
        var requestedActions: [CaptureOverlayShortcutAction] = []
        window.onShortcutAction = { requestedActions.append($0) }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))

        XCTAssertTrue(window.handleLocalKeyEvent(event) === event)
        XCTAssertTrue(requestedActions.isEmpty)
    }

    func testSpaceTogglesAreaModeToWindowInFocusedHUD() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }

        window.keyDown(with: try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber))

        XCTAssertEqual(requestedModes, [.window])
    }

    func testRepeatedSpaceCancelsPendingWindowModeRequest() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }
        let event = try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber)

        window.keyDown(with: event)
        window.keyDown(with: event)

        XCTAssertEqual(requestedModes, [.window, .area])
    }

    func testHUDCanRestoreAreaAfterWindowEnumerationFailure() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var requestedModes: [RecordingSelectionMode] = []
        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: .area,
            canUseLastArea: false,
            onSelect: { requestedModes.append($0) },
            onCancel: {}
        )
        defer { window.close() }
        let event = try makeKeyEvent(" ", keyCode: 49, windowNumber: window.windowNumber)

        window.keyDown(with: event)
        window.setSelectedMode(.area)
        window.keyDown(with: event)

        XCTAssertEqual(requestedModes, [.window, .window])
    }

    func testWindowEnumerationFailurePreservesTheActiveOverlayMode() {
        XCTAssertEqual(
            RecordingCoordinator.windowEnumerationFallbackMode(activeMode: .area),
            .area
        )
        XCTAssertEqual(
            RecordingCoordinator.windowEnumerationFallbackMode(activeMode: .window),
            .window
        )
    }

    func testSelectedAreaIsRememberedWhenAutomaticReuseIsOff() throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.rememberLastRecordingArea = false
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 80, y: 90, width: 640, height: 360)
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow(withSelectedArea: rect, screen: screen)

        XCTAssertEqual(
            settings.lastRecordingArea,
            .area(rect: rect, screenID: screen.displayID)
        )
    }

    func testLastAreaShortcutWorksWithoutAutomaticReuse() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let screen = try XCTUnwrap(NSScreen.main)
        settings.rememberLastRecordingArea = false
        settings.lastRecordingArea = .area(
            rect: CGRect(x: 100, y: 120, width: 640, height: 360),
            screenID: screen.displayID
        )
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
        let modeWindow = try XCTUnwrap(
            NSApp.windows.first { $0 is RecordingSelectionModeWindow && $0.isVisible }
                as? RecordingSelectionModeWindow
        )
        modeWindow.keyDown(with: try makeKeyEvent("r", keyCode: 15, windowNumber: modeWindow.windowNumber))

        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testFullScreenShortcutShowsRecordingToolbar() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))
        let modeWindow = try XCTUnwrap(
            NSApp.windows.first { $0 is RecordingSelectionModeWindow && $0.isVisible }
                as? RecordingSelectionModeWindow
        )
        modeWindow.keyDown(with: try makeKeyEvent("f", keyCode: 3, windowNumber: modeWindow.windowNumber))

        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testDirectFullScreenRecordingSkipsSelectionAndShowsToolbar() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        defer {
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let coordinator = RecordingCoordinator(settings: settings)

        coordinator.startFullScreenRecordingFlow()
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertFalse(NSApp.windows.contains { $0 is RecordingSelectionModeWindow && $0.isVisible })
        XCTAssertFalse(NSApp.windows.contains { $0 is CaptureOverlayWindow && $0.isVisible })
        XCTAssertTrue(NSApp.windows.contains { $0 is RecordingToolbarWindow && $0.isVisible })
    }

    func testEscapeCancelsSetupOnlyWhenSentToTheRecordingWindow() async throws {
        let suiteName = "RecordingSelectionModeTests.\(UUID().uuidString)"
        let other = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 40, height: 40),
                            styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        defer {
            other.orderOut(nil)
            closeRecordingSelectionWindows()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.startFullScreenRecordingFlow()
        func toolbar() -> RecordingToolbarWindow? {
            NSApp.windows.compactMap { $0 as? RecordingToolbarWindow }.first { $0.isVisible }
        }
        for _ in 0..<100 where toolbar() == nil { try await Task.sleep(for: .milliseconds(20)) }
        let window = try XCTUnwrap(toolbar())
        other.orderFrontRegardless()
        NSApp.sendEvent(try makeKeyEvent("\u{1b}", keyCode: 53, windowNumber: other.windowNumber))
        await Task.yield()
        XCTAssertTrue(coordinator.isPreparingRecording)
        NSApp.sendEvent(try makeKeyEvent("\u{1b}", keyCode: 53, windowNumber: window.windowNumber))
        for _ in 0..<100 where coordinator.isPreparingRecording { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(coordinator.isPreparingRecording)
        XCTAssertFalse(window.isVisible)
    }

    func testLostMicrophoneDuringCountdownReturnsToSetupAndAllowsReconnection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = true
        settings.showKeyPressesWhileRecording = false
        settings.warnAboutLowDiskSpace = false
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "usb"
        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        var devices: Set<String> = ["usb", "built-in"]
        coordinator.microphoneAvailable = { id in devices.contains(id ?? "built-in") }
        var starts: [String?] = []
        coordinator.startStream = { config, _ in
            starts.append(config.microphoneDeviceID)
            throw RecordingError.cancelled
        }

        coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 640, height: 480), screen: screen)
        let target = try XCTUnwrap(coordinator.selectedTarget)
        let toolbar = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingToolbarWindow }.first { $0.isVisible })
        defer {
            coordinator.countdownWindow?.cancel()
            if let esc = try? makeKeyEvent("\u{1b}", keyCode: 53, windowNumber: toolbar.windowNumber) {
                toolbar.keyDown(with: esc)
            }
        }
        toolbar.toolbarState.micEnabled = true
        toolbar.toolbarState.selectedMicID = "usb"
        toolbar.toolbarState.profile.fps = 24
        let start = try makeKeyEvent("\r", keyCode: 36, windowNumber: toolbar.windowNumber)
        toolbar.keyDown(with: start)
        XCTAssertNotNil(coordinator.countdownWindow)
        devices.remove("usb")
        let deadline = ContinuousClock.now + .seconds(6)
        while !toolbar.isVisible && starts.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertTrue(coordinator.isPreparingRecording)
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertEqual(coordinator.selectedTarget, target)
        XCTAssertEqual(settings.recordingMicDeviceID, "usb")
        XCTAssertEqual(toolbar.toolbarState.selectedMicID, "usb")
        XCTAssertEqual(toolbar.toolbarState.profile.fps, 24)

        guard toolbar.isVisible else { return }
        settings.showCountdown = false
        devices.insert("usb")
        toolbar.keyDown(with: start)
        let retryDeadline = ContinuousClock.now + .seconds(2)
        while starts.isEmpty && ContinuousClock.now < retryDeadline { await Task.yield() }
        XCTAssertEqual(starts, ["usb"])
    }

    func testMissingMicRequiresReselectionOrTurningItOffEvenWithoutCountdown() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        for replacement in ["built-in", nil] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            settings.showCountdown = false
            settings.showKeyPressesWhileRecording = false
            settings.warnAboutLowDiskSpace = false
            let coordinator = RecordingCoordinator(settings: settings)
            coordinator.microphoneAvailable = { $0 == "built-in" }
            var starts: [String?] = []
            coordinator.startStream = { config, _ in
                XCTAssertEqual(config.captureMicrophone, replacement != nil)
                starts.append(config.microphoneDeviceID)
                throw RecordingError.cancelled
            }
            coordinator.startRecordingFlow(withSelectedArea: CGRect(x: 100, y: 100, width: 640, height: 480), screen: screen)
            let toolbar = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingToolbarWindow }.first { $0.isVisible })
            let start = try makeKeyEvent("\r", keyCode: 36, windowNumber: toolbar.windowNumber)
            let state = toolbar.toolbarState
            state.micEnabled = true
            state.selectedMicID = "usb"
            toolbar.keyDown(with: start)
            XCTAssertTrue(toolbar.isVisible)
            XCTAssertTrue(starts.isEmpty)

            state.micEnabled = replacement != nil
            state.selectedMicID = replacement
            toolbar.keyDown(with: start)
            let deadline = ContinuousClock.now + .seconds(2)
            while starts.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(starts, [replacement])
            XCTAssertFalse(coordinator.isPreparingRecording)
        }
    }

    private func makeKeyEvent(_ characters: String, keyCode: UInt16, windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func closeRecordingSelectionWindows() {
        for window in NSApp.windows where window is CaptureOverlayWindow
            || window is RecordingSelectionModeWindow
            || window is RecordingToolbarWindow {
            window.close()
        }
    }
}
