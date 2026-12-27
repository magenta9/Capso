import AVFoundation
@testable import CameraKit
import CaptureKit
import os
@testable import RecordingKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class RecordingToolbarDiscoveryTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let suite = "RecordingToolbarDiscoveryTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeSettings(mic: String? = nil) throws -> AppSettings {
        let settings = AppSettings(defaults: try makeDefaults())
        if let mic {
            settings.recordingMicEnabled = true
            settings.recordingMicDeviceID = mic
        }
        return settings
    }

    private func showToolbar(
        settings: AppSettings, state: RecordingToolbarState, catalog: CaptureDeviceCatalog,
        disappeared: XCTestExpectation? = nil
    ) async -> NSWindow {
        let appeared = expectation(description: "Toolbar appeared")
        let toolbar = RecordingToolbarView(
            settings: settings, state: state, deviceCatalog: catalog, onRecord: { _ in },
            onChangeArea: {}, onCancel: {}, onCameraSettingsChanged: {}, onToggleTeleprompter: {}
        )
        .onAppear { appeared.fulfill() }
        .onDisappear { disappeared?.fulfill() }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 44), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.animationBehavior = .none
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: toolbar)
        window.orderBack(nil)
        await fulfillment(of: [appeared], timeout: 3)
        return window
    }

    private func makePanel(
        settings: AppSettings, catalog: CaptureDeviceCatalog,
        onRecord: @escaping (RecordingRequest) -> Void
    ) throws -> RecordingCockpitPanel {
        let panel = RecordingCockpitPanel(
            screen: try XCTUnwrap(NSScreen.main), settings: settings, recorder: ScreenRecorder(),
            deviceCatalog: catalog, onRecord: onRecord
        )
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.orderBack(nil)
        return panel
    }

    private func makeCoordinator(settings: AppSettings, catalog: CaptureDeviceCatalog) throws -> RecordingCoordinator {
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.showKeyPressesWhileRecording = false
        settings.hideDesktopIconsWhileRecording = false
        let manager = CameraManager(backend: RecordingTestCameraSession(), deviceCatalog: catalog)
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
        coordinator.requestCameraAccessAndStartForTesting = {}
        coordinator.stubRecorderStart { _, _, _ in XCTFail("Unexpected recording") }
        coordinator.preflightLowDiskConfirmationForTesting = {
            XCTFail("Unexpected preflight")
            return false
        }
        XCTAssertTrue(coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 100, y: 100, width: 400, height: 300), screen: try XCTUnwrap(NSScreen.main)
        ))
        return coordinator
    }

    private func pressKey(in panel: RecordingCockpitPanel, escape: Bool = false, modifiers: NSEvent.ModifierFlags = []) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            let key = escape ? "\u{1B}" : "\r"
            return try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: escape ? 53 : 36
            ))
        }
        panel.keyDown(with: try event(.keyDown))
        _ = EscapeKeyPressSwallower.shared.handle(try event(.keyUp))
    }

    func testReturnWaitsForSavedMicDuringCameraHotPlug() async throws {
        try await checkRecordWaitsForSavedMic { try self.pressKey(in: $0) }
    }

    func testRecordButtonWaitsForSavedMicDuringCameraHotPlug() async throws {
        try await checkRecordWaitsForSavedMic(press: clickRecord)
    }

    private func clickRecord(in panel: RecordingCockpitPanel) throws {
        // Record sits immediately before the trailing Cancel button.
        try clickToolbar(in: panel, trailingInset: 64)
    }

    private func clickToolbar(in panel: NSWindow, trailingInset: CGFloat) throws {
        let view = try XCTUnwrap(panel.contentView)
        view.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        let point = NSPoint(x: view.bounds.maxX - trailingInset, y: view.bounds.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            panel.sendEvent(event)
        }
    }

    private func nativeButtons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { nativeButtons(in: $0) }
    }

    private func checkToolbarBounds(in panel: NSWindow) throws {
        let view = try XCTUnwrap(panel.contentView)
        view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(view.bounds.width, RecordingCockpitLayout.maxSetupWidth)
        XCTAssertEqual(view.bounds.height, RecordingCockpitLayout.barHeight)
        let buttons = nativeButtons(in: view)
        XCTAssertFalse(buttons.isEmpty)
        for button in buttons {
            XCTAssertTrue(view.bounds.contains(button.convert(button.bounds, to: view)))
        }
    }

    func testCockpitRemeasuresBothSetupPhasesAfterNarrowing() async throws {
        let settings = try makeSettings()
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { .empty }
        var cancellations = 0
        let panel = RecordingCockpitPanel(
            selectionRect: CGRect(x: 100, y: 100, width: 32, height: 24),
            screen: try XCTUnwrap(NSScreen.main), settings: settings, recorder: ScreenRecorder(),
            deviceCatalog: catalog, onRecord: { _ in XCTFail("Cancel hit Record") }, onCancel: { cancellations += 1 }
        )
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.orderBack(nil)
        defer { panel.close() }
        await Task.yield()
        try checkToolbarBounds(in: panel)
        try clickToolbar(in: panel, trailingInset: 22)
        XCTAssertEqual(cancellations, 1)

        panel.updateSelectionRect(CGRect(x: 0, y: 0, width: 3840, height: 2160), screen: try XCTUnwrap(NSScreen.main))
        let size = panel.frame.size
        for phase in [RecordingCockpitState.Phase.preflighting, .setup] {
            panel.setContentSize(NSSize(width: 360, height: size.height))
            panel.setPhase(phase)
            try checkToolbarBounds(in: panel)
            XCTAssertEqual(panel.frame.size, size)
        }
        try clickToolbar(in: panel, trailingInset: 22)
        XCTAssertEqual(cancellations, 2)
    }

    func testLocalizedToolbarFitsBothEdgesAtItsMeasuredWidth() throws {
        let settings = try makeSettings()
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { .empty }
        let state = RecordingToolbarState(
            settings: settings, sourceSize: CGSize(width: 3840, height: 2160), deviceCatalog: catalog
        )
        for language in ["de", "fr"] {
            var cancellations = 0
            let toolbar = RecordingToolbarView(
                settings: settings, state: state, deviceCatalog: catalog,
                onRecord: { _ in XCTFail("Cancel hit Record") }, onChangeArea: {}, onCancel: { cancellations += 1 },
                onCameraSettingsChanged: {}, onToggleTeleprompter: {}
            )
            .environment(\.locale, Locale(identifier: language))
            let host = NSHostingView(rootView: toolbar)
            host.sizingOptions = [.intrinsicContentSize]
            let size = host.fittingSize
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: ceil(size.width), height: size.height),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.animationBehavior = .none
            panel.alphaValue = 0
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.close() }
            try checkToolbarBounds(in: panel)
            // Both edges of the 28 pt Cancel target must fit inside the 8 pt padding.
            try clickToolbar(in: panel, trailingInset: 10)
            try clickToolbar(in: panel, trailingInset: 34)
            XCTAssertEqual(cancellations, 2, language)
        }
    }

    func testCancelOnRecreatedCockpitRestoresPreviousRecordingDuringPreflight() async throws {
        let settings = try makeSettings()
        settings.showCountdown = false
        settings.recordingMicEnabled = false
        settings.hideDesktopIconsWhileRecording = false
        let coordinator = RecordingCoordinator(settings: settings)
        let arbiter = OverlaySessionArbiter()
        coordinator.overlaySessionArbiter = arbiter
        let url = try RecordingVideoFixture.make()
        let bytes = try Data(contentsOf: url)
        let gate = AsyncStream<Bool>.makeStream()
        defer {
            gate.continuation.finish()
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
            arbiter.release(arbiter.activeHandle)
            try? FileManager.default.removeItem(at: url)
        }
        let waiting = expectation(description: "Restart preflight")
        coordinator.preflightLowDiskConfirmationAsyncForTesting = {
            waiting.fulfill()
            var iterator = gate.stream.makeAsyncIterator()
            return await iterator.next() ?? false
        }
        coordinator.stubRecorderStart { _, _, _ in XCTFail("Restart was cancelled") }
        XCTAssertTrue(coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 120, y: 120, width: 360, height: 260), screen: try XCTUnwrap(NSScreen.main)
        ))
        let original = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let previous = RecordingResult(fileURL: url, duration: 0.4, format: .video, size: .zero)
        coordinator.restartAfterStop(previous, request: original.toolbarState.request())
        let check = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await fulfillment(of: [waiting], timeout: 3)
        let panel = try XCTUnwrap(coordinator.cockpitPanelForTesting)
        XCTAssertFalse(original === panel)
        XCTAssertEqual(panel.state.phase, .preflighting)
        try clickToolbar(in: panel, trailingInset: 22)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
        XCTAssertNil(arbiter.activeKind)
        gate.continuation.yield(true)
        await check.value
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.recordingPreviewWindow == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(coordinator.recordingPreviewWindow)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testOnlyCancelIsClickableWhilePreflightIsSuspended() async throws {
        let settings = try makeSettings()
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
            .inputs(mics: ["mic"], cameras: ["camera"])
        }
        _ = await catalog.snapshotAsync()
        let waiting = expectation(description: "Preflight waiting for a decision")
        let (decisions, release) = AsyncStream<Bool>.makeStream()
        defer { release.finish() }
        var pending: Task<Bool, Never>?
        var cancellations = 0
        let panel = RecordingCockpitPanel(
            screen: try XCTUnwrap(NSScreen.main), settings: settings, recorder: ScreenRecorder(),
            initialCameraEnabled: true, initialCameraDeviceID: "camera", deviceCatalog: catalog,
            onRecord: { _ in
                guard pending == nil else { return XCTFail("Record submitted twice") }
                pending = Task { @MainActor in
                    var iterator = decisions.makeAsyncIterator()
                    waiting.fulfill()
                    return await iterator.next() ?? false
                }
            },
            onCancel: {
                cancellations += 1
                pending?.cancel()
            },
            onToggleTeleprompter: { XCTFail("Teleprompter toggled during preflight") }
        )
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.orderBack(nil)
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        try clickRecord(in: panel)
        let preflight = try XCTUnwrap(pending)
        let frame = panel.frame
        let camera = try XCTUnwrap(nativeButtons(in: view).first { !($0 is NSPopUpButton) })
        XCTAssertTrue(camera.isEnabled)

        panel.setPhase(.preflighting)
        await fulfillment(of: [waiting], timeout: 3)
        try checkToolbarBounds(in: panel)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(nativeButtons(in: view).contains(where: \.isEnabled))
        try clickRecord(in: panel)
        // The 28 pt teleprompter button follows the camera with a 3 pt gap.
        let teleprompterX = camera.convert(camera.bounds, to: view).midX + 31
        try clickToolbar(in: panel, trailingInset: view.bounds.maxX - teleprompterX)
        XCTAssertFalse(preflight.isCancelled)
        try clickToolbar(in: panel, trailingInset: 22)
        XCTAssertEqual(cancellations, 1)
        XCTAssertTrue(preflight.isCancelled)
        release.yield(true)
        let approved = await preflight.value
        XCTAssertFalse(approved)
        panel.setPhase(.setup)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(camera.isEnabled)
    }

    /// Freeze discovery while the user edits a submitted request. Exercise both toolbar entry points.
    private func checkQueuedRecording(
        settings: AppSettings, useButton: Bool, change: String, shouldCancel: Bool,
        window: WindowInfo? = nil,
        edit: (RecordingCoordinator, RecordingCockpitPanel) throws -> Void
    ) async throws {
        let detail = "\(useButton ? "Record" : "Return"), \(change)"
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A"], cameras: window == nil ? [] : ["mock-cam"]))
        let coordinator: RecordingCoordinator
        if let window {
            let manager = CameraManager(backend: RecordingTestCameraSession(), deviceCatalog: discovery.catalog, authorizationStatus: { .authorized })
            coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
            coordinator.stubRecorderStart { _, _, _ in XCTFail("Unexpected recording") }
            coordinator.selectWindowForRecordingForTesting(window)
        } else {
            coordinator = try makeCoordinator(settings: settings, catalog: discovery.catalog)
        }
        defer { coordinator.hideRecordingUIForTesting() }
        var submissions = 0
        coordinator.preflightLowDiskConfirmationForTesting = {
            submissions += 1
            return false
        }
        let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        if useButton { try clickRecord(in: panel) } else { try pressKey(in: panel) }
        let queued = try XCTUnwrap(panel.toolbarState.pendingRecording, detail)
        try edit(coordinator, panel)
        let format = settings.recordingFormat
        let profile = settings.recordingProfile(for: .mp4)
        let completion = settings.recordingCompletion
        let audio = settings.recordingSystemAudioEnabled
        XCTAssertEqual(queued.isCancelled, shouldCancel, detail)
        XCTAssertEqual(panel.toolbarState.pendingRecording == nil, shouldCancel, detail)
        discovery.resume()
        await queued.value
        XCTAssertEqual(submissions, shouldCancel ? 0 : 1, detail)
        XCTAssertNil(panel.toolbarState.pendingRecording, detail)
        XCTAssertEqual(settings.recordingFormat, format, detail)
        XCTAssertEqual(settings.recordingProfile(for: .mp4), profile, detail)
        XCTAssertEqual(settings.recordingCompletion, completion, detail)
        XCTAssertEqual(settings.recordingSystemAudioEnabled, audio, detail)
    }

    func testQueuedRecordIsBoundToTheOriginalDisplayArea() async throws {
        enum Edit: CaseIterable { case move, resize, display, unchanged }
        let screen = try XCTUnwrap(NSScreen.main)
        let area = CGRect(x: 100, y: 100, width: 400, height: 300)
            .offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        for edit in Edit.allCases {
            try await checkQueuedRecording(
                settings: makeSettings(mic: "A"), useButton: false,
                change: "\(edit)", shouldCancel: edit != .unchanged
            ) { coordinator, _ in
                let border = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
                switch edit {
                case .move:
                    border.onSelectionRectChanged?(area.offsetBy(dx: 12, dy: 0))
                case .resize:
                    var resized = area
                    resized.size.width += 12
                    border.onSelectionRectChangeEnded?(resized)
                case .display:
                    coordinator.handleInteractiveSelectionBorderChanged(
                        area, on: AlternateRecordingScreen(screen), persistLastArea: false
                    )
                case .unchanged:
                    border.onSelectionRectChanged?(area)
                    border.onSelectionRectChangeEnded?(area)
                }
            }
        }
    }

    func testQueuedWindowRecordingRequiresTheSameCropAndCaptureOptions() async throws {
        enum Edit: CaseIterable { case clicks, keyPresses, secondOverlay, roundTrip, unrelated }
        let bounds = CGDisplayBounds(try XCTUnwrap(NSScreen.main).displayID)
        let frame = CGRect(x: bounds.maxX - 400, y: bounds.minY + 80, width: 520, height: 300)
        let window = WindowInfo(id: 95_091, title: "Partly visible window", appName: "Demo", frame: frame)
        for edit in Edit.allCases {
            let settings = try makeSettings(mic: "A")
            settings.highlightClicks = edit == .secondOverlay
            settings.showKeyPressesWhileRecording = false
            try await checkQueuedRecording(
                settings: settings, useButton: true, change: "\(edit)", shouldCancel: edit != .unrelated, window: window
            ) { _, panel in
                XCTAssertEqual(panel.toolbarState.sourceSize.width, edit == .secondOverlay ? 400 : 520)
                switch edit {
                case .clicks:
                    settings.highlightClicks = true
                case .keyPresses, .secondOverlay:
                    settings.showKeyPressesWhileRecording = true
                case .roundTrip:
                    settings.highlightClicks = true
                    settings.highlightClicks = false
                case .unrelated:
                    settings.highlightClicks = false
                    settings.playShutterSound.toggle()
                }
                XCTAssertEqual(panel.toolbarState.sourceSize.width, edit == .unrelated || edit == .roundTrip ? 520 : 400)
            }
        }
    }

    func testQueuedVideoDoesNotOverwriteRecordingPreferencesChangedDuringDiscovery() async throws {
        enum Edit: CaseIterable { case frameRate, format, completion, resolution, defaultQuality, systemAudio, unchanged }
        for edit in Edit.allCases {
            let defaults = try makeDefaults()
            let settings = AppSettings(defaults: defaults)
            settings.recordingMicEnabled = true
            settings.recordingMicDeviceID = "A"
            settings.recordingFPS = 30
            settings.recordingFormat = .mp4
            settings.recordingCompletion = .preview
            if edit == .unchanged {
                settings.saveRecordingProfile(RecordingProfile(format: .mp4, resolution: .hd1080, fps: 30))
            }
            try await checkQueuedRecording(
                settings: settings, useButton: false, change: "\(edit)", shouldCancel: edit != .unchanged
            ) { _, _ in
                switch edit {
                case .frameRate: settings.recordingFPS = 60
                case .format: settings.recordingFormat = .gif
                case .completion: settings.recordingCompletion = .save
                case .resolution:
                    settings.saveRecordingProfile(RecordingProfile(format: .mp4, resolution: .hd720, fps: 30))
                case .defaultQuality: settings.exportQuality = .web
                case .systemAudio: settings.recordingSystemAudioEnabled.toggle()
                case .unchanged:
                    // An explicit resolution makes the default quality irrelevant to this video.
                    settings.exportQuality = .web
                    defaults.set(20, forKey: "recordingFPS.gif")
                    settings.recordingFPS = 30
                }
            }
        }
    }

    func testQueuedVideoRechecksTheSavedProfileFromAnotherDefaultsHandle() async throws {
        let suite = "RecordingToolbarDiscoveryTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let other = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.recordingMicEnabled = true
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A"]))
        let state = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog)
        state.startRecording { _ in XCTFail("Submitted after the saved profile changed") }
        let queued = try XCTUnwrap(state.pendingRecording)
        let changed = RecordingProfile(format: .mp4, resolution: .original, fps: 24)
        other.saveRecordingProfile(changed)
        discovery.resume()
        await queued.value
        XCTAssertNil(state.pendingRecording)
        XCTAssertEqual(other.recordingProfile(for: .mp4), changed)
    }

    func testDeviceResolutionRechecksOnlyTheSettingsUsedByThePendingRequest() async throws {
        let edits: [(String, (AppSettings, RecordingToolbarState) -> Void)] = [
            ("cursor", { settings, _ in settings.showCursor.toggle() }),
            ("countdown", { settings, _ in settings.showCountdown.toggle() }),
            ("desktop", { settings, _ in settings.hideDesktopIconsWhileRecording.toggle() }),
            ("clicks", { settings, _ in settings.highlightClicks.toggle() }),
            ("keys", { settings, _ in settings.showKeyPressesWhileRecording.toggle() }),
            ("export folder", { settings, _ in settings.setExportLocation(FileManager.default.temporaryDirectory) }),
            ("microphone", { settings, _ in settings.recordingMicDeviceID = "B" }),
            ("capture size", { _, state in state.sourceSize.width += 1 }),
            ("display scale", { _, state in state.displayScale += 1 }),
        ]
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A", "B"]))
        var pending: [(RecordingToolbarState, Task<Void, Never>)] = []
        for (name, edit) in edits {
            let settings = try makeSettings(mic: "A")
            let state = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog)
            state.startRecording { _ in XCTFail("Submitted after changing \(name)") }
            pending.append((state, try XCTUnwrap(state.pendingRecording)))
            edit(settings, state)
        }
        let settings = try makeSettings(mic: "A")
        let resolved = RecordingToolbarState(
            settings: settings, availableMicDeviceIDs: ["A", "B"], deviceCatalog: discovery.catalog
        )
        var requests: [RecordingRequest] = []
        resolved.startRecording { requests.append($0) }
        pending.append((resolved, try XCTUnwrap(resolved.pendingRecording)))
        settings.recordingMicDeviceID = "B"
        discovery.resume()
        for (state, task) in pending {
            await task.value
            XCTAssertNil(state.pendingRecording)
        }
        XCTAssertEqual(requests.map(\.microphoneDeviceID), ["A"])
    }

    private func checkRecordWaitsForSavedMic(press: (RecordingCockpitPanel) throws -> Void) async throws {
        let settings = try makeSettings(mic: "A")
        let center = NotificationCenter()
        let queries = OSAllocatedUnfairLock(initialState: 0)
        let started = expectation(description: "Unrelated camera discovery started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            if queries.withLock({ $0 += 1; return $0 }) == 2 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return .inputs(mics: ["A", "B"], cameras: ["camera"])
        }
        _ = await catalog.snapshotAsync()
        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        await fulfillment(of: [started], timeout: 3)
        let recorded = expectation(description: "Recording request resolved")
        var requests: [RecordingRequest] = []
        let panel = try makePanel(settings: settings, catalog: catalog) {
            requests.append($0)
            recorded.fulfill()
        }
        defer { panel.close() }
        await Task.yield()
        try press(panel)
        await Task.yield()
        XCTAssertTrue(requests.isEmpty)
        release.signal()
        await fulfillment(of: [recorded], timeout: 3)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.micEnabled, true)
        XCTAssertEqual(requests.first?.microphoneDeviceID, "A")
        XCTAssertEqual(queries.withLock { $0 }, 2)
    }

    func testEscapeCloseOrChangingFormatCancelsThePendingVideoRequest() async throws {
        let settings = try makeSettings(mic: "A")
        let started = expectation(description: "Microphone discovery started")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A"]), started: started)
        let escaped = try makePanel(settings: settings, catalog: discovery.catalog) { _ in XCTFail("Recorded after Escape") }
        let closed = try makePanel(settings: settings, catalog: discovery.catalog) { _ in XCTFail("Recorded after close") }
        let edited = try makePanel(settings: settings, catalog: discovery.catalog) { _ in XCTFail("Recorded after format change") }
        defer {
            escaped.close()
            edited.close()
        }
        await fulfillment(of: [started], timeout: 3)
        try pressKey(in: escaped)
        try pressKey(in: closed)
        try pressKey(in: edited)
        let queued = try [escaped, closed, edited].map { try XCTUnwrap($0.toolbarState.pendingRecording) }
        await Task.yield()
        try pressKey(in: escaped, escape: true)
        closed.close()
        edited.toolbarState.format = .gif
        discovery.resume()
        for task in queued { await task.value }
        XCTAssertTrue(queued.allSatisfy(\.isCancelled))
        let snapshot = await discovery.catalog.snapshotForSelection()
        XCTAssertEqual(snapshot?.defaultMicrophoneID, "A")
        XCTAssertEqual(settings.recordingFormat, .mp4)
    }

    func testSilentGIFAndExplicitlyDisabledMicrophoneDoNotWaitForDiscovery() async throws {
        let settings = try makeSettings()
        settings.recordingMicEnabled = true
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A"]))
        var requests: [RecordingRequest] = []
        let panel = try makePanel(settings: settings, catalog: discovery.catalog) { requests.append($0) }
        defer { panel.close() }
        try pressKey(in: panel)
        XCTAssertTrue(requests.isEmpty)
        try pressKey(in: panel, modifiers: .option)
        panel.toolbarState.format = .gif
        try pressKey(in: panel)
        panel.toolbarState.format = .mp4
        panel.toolbarState.markUserModifiedMicSelection()
        panel.toolbarState.micEnabled = false
        try pressKey(in: panel)
        XCTAssertEqual(requests.map(\.profile.format), [.gif, .gif, .mp4])
        XCTAssertTrue(requests.allSatisfy { !$0.micEnabled })
        discovery.resume()
        _ = await discovery.catalog.snapshotForSelection()
        XCTAssertEqual(requests.count, 3)
        XCTAssertFalse(panel.toolbarState.micEnabled)
    }

    func testGIFWaitsForTheSelectedCameraButIgnoresMicrophoneChanges() async throws {
        for forceGIF in [false, true] {
            for connected in [false, true] {
                let settings = try makeSettings(mic: "missing")
                let discovery = PausedDeviceDiscovery(.inputs(mics: ["mic"], cameras: connected ? ["A"] : ["B"]))
                let state = RecordingToolbarState(
                    settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "A",
                    deviceCatalog: discovery.catalog
                )
                state.format = forceGIF ? .mp4 : .gif
                var requests: [RecordingRequest] = []
                state.startRecording(forceGIF: forceGIF) { requests.append($0) }
                XCTAssertTrue(requests.isEmpty)
                let pending = try XCTUnwrap(state.pendingRecording)
                settings.recordingMicEnabled = false
                state.cancelPendingRecordingIfSettingsChanged()
                discovery.resume()
                await pending.value
                XCTAssertEqual(state.cameraEnabled, connected)
                XCTAssertEqual(requests.map(\.profile.format), connected ? [.gif] : [])
                if connected {
                    let request = try XCTUnwrap(requests.first)
                    XCTAssertTrue(request.cameraEnabled)
                    XCTAssertEqual(request.cameraDeviceID, "A")
                    XCTAssertFalse(request.micEnabled || request.systemAudioEnabled)
                }
            }
        }
    }

    func testForcedGIFDoesNotOverwriteProfileChangedWhileWaitingForCamera() async throws {
        let settings = try makeSettings()
        settings.recordingFormat = .mp4
        let discovery = PausedDeviceDiscovery(.inputs(mics: [], cameras: ["A"]))
        let state = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "A", deviceCatalog: discovery.catalog
        )
        state.startRecording(forceGIF: true) { _ in XCTFail("Queued GIF overwrote a newer profile") }
        let pending = try XCTUnwrap(state.pendingRecording)
        var updated = settings.recordingProfile(for: .gif)
        updated.resolution = updated.resolution == .gif720 ? .gif1080 : .gif720
        settings.saveRecordingProfile(updated)
        settings.recordingFormat = .mp4
        discovery.resume()
        await pending.value
        XCTAssertEqual(settings.recordingProfile(for: .gif), updated)
        XCTAssertEqual(settings.recordingFormat, .mp4)
    }

    func testEditingAQueuedVideoRequestRequiresAnotherRecordAction() async throws {
        let settings = try makeSettings(mic: "A")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A", "B"], cameras: ["first", "second"]))
        let edits: [(String, (RecordingToolbarState) -> Void)] = [
            ("system audio", { $0.systemAudioEnabled.toggle() }),
            ("camera", { $0.setCameraSelectionFromAction(enabled: true, deviceID: "second") }),
            ("camera off", { $0.setCameraSelectionFromAction(enabled: false, deviceID: nil) }),
            ("resolution", { $0.profile.resolution = $0.profile.resolution == .hd720 ? .hd1080 : .hd720 }),
            ("frame rate", { $0.profile.fps = $0.profile.fps == 60 ? 30 : 60 }),
            ("completion", { $0.completion = $0.completion == .save ? .preview : .save }),
            ("codec", { $0.codec = .hevc }),
        ]
        var pending: [(RecordingToolbarState, Task<Void, Never>)] = []
        for (name, edit) in edits {
            let state = RecordingToolbarState(
                settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "first",
                deviceCatalog: discovery.catalog, isHEVCSupported: true
            )
            state.startRecording { _ in XCTFail("Recorded after changing \(name)") }
            pending.append((state, try XCTUnwrap(state.pendingRecording)))
            edit(state)
        }
        discovery.resume()
        for (state, task) in pending {
            await task.value
            XCTAssertNil(state.pendingRecording)
        }
    }

    func testEscapeMonitorCancelsQueuedRecordingBeforeExitingTeleprompterOrPiP() async throws {
        let settings = try makeSettings(mic: "A")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["A"], cameras: ["camera"]))
        let coordinator = try makeCoordinator(settings: settings, catalog: discovery.catalog)
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "camera")
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        pip.togglePresentationMode()
        let deadline = ContinuousClock.now + .seconds(2)
        while pip.isPresentationTransitioningForTesting && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(pip.presentationModeActive)
        coordinator.toggleTeleprompter()
        let teleprompter = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        teleprompter.state.isEditing = true
        let monitor = coordinator.escapeMonitorForTesting
        monitor.isModalOrSheetActive = { false }
        monitor.isIMEComposing = { false }
        var tasks: [Task<Void, Never>] = []
        for editing in [true, false] {
            try pressKey(in: panel)
            tasks.append(try XCTUnwrap(panel.toolbarState.pendingRecording))
            let code = RecordingEscapeMonitor.escapeKeyCode
            XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: code, isRepeat: false), .consumeAndCancel)
            XCTAssertNil(panel.toolbarState.pendingRecording, "Escape must win over an already queued discovery result")
            XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: code, isRepeat: false), .swallow)
            let deadline = ContinuousClock.now + .seconds(1)
            while (editing ? teleprompter.state.isEditing : pip.presentationModeActive),
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertFalse(teleprompter.state.isEditing)
            XCTAssertEqual(pip.presentationModeActive, editing)
            XCTAssertTrue(coordinator.toolbarWindowForTesting === panel)
        }
        discovery.resume()
        for task in tasks { await task.value }
        XCTAssertTrue(coordinator.toolbarWindowForTesting === panel)
    }

    func testResolvingADefaultCameraDoesNotCancelInitialMicrophoneFallback() async throws {
        let settings = try makeSettings(mic: "missing")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["B"], cameras: ["camera"]))
        let automatic = RecordingToolbarState(settings: settings, initialCameraEnabled: true, deviceCatalog: discovery.catalog)
        let edited = RecordingToolbarState(settings: settings, initialCameraEnabled: true, deviceCatalog: discovery.catalog)
        var requests: [RecordingRequest] = []
        automatic.startRecording { requests.append($0) }
        edited.startRecording { _ in XCTFail("Recorded after a user camera choice") }
        let tasks = try [XCTUnwrap(automatic.pendingRecording), XCTUnwrap(edited.pendingRecording)]
        automatic.syncCameraSelectionFromLiveState(enabled: true, deviceID: "camera")
        edited.setCameraSelectionFromAction(enabled: true, deviceID: "camera")
        discovery.resume()
        for task in tasks { await task.value }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.cameraDeviceID, "camera")
        XCTAssertEqual(requests.first?.microphoneDeviceID, "B")
    }

    func testStartupRejectsLostExplicitMicrophoneButPreservesLiveAndDefaultInputs() async throws {
        for (id, remainsConnected) in [("A" as String?, false), ("A", true), (nil, false)] {
            let settings = try makeSettings()
            let devices = OSAllocatedUnfairLock(initialState: CaptureDeviceSnapshot.inputs(mics: ["A", "B"]))
            let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { devices.withLock { $0 } }
            _ = await catalog.snapshotAsync()
            let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
            defer { coordinator.hideRecordingUIForTesting() }
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            panel.toolbarState.markUserModifiedMicSelection()
            panel.toolbarState.micEnabled = true
            panel.toolbarState.selectedMicID = id
            coordinator.preflightLowDiskConfirmationForTesting = {
                // The device is gone even if no hot-plug notification has reached the warm catalog yet.
                if !remainsConnected { devices.withLock { $0 = .inputs(mics: ["B"]) } }
                return true
            }
            var starts = 0
            coordinator.stubRecorderStart { config, _, _ in
                starts += 1
                XCTAssertTrue(config.captureMicrophone)
                XCTAssertEqual(config.microphoneDeviceID, id)
            }
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            await coordinator.recordingStartupTaskForTesting?.value
            if id != nil && !remainsConnected {
                XCTAssertEqual(starts, 0)
                XCTAssertTrue(coordinator.toolbarWindowForTesting === panel)
                XCTAssertFalse(coordinator.isStartingRecording)
            } else {
                XCTAssertEqual(starts, 1)
            }
        }
    }

    func testLosingTheSelectedMicrophoneDuringCountdownRestoresSetup() async throws {
        let settings = try makeSettings(mic: "A")
        let devices = OSAllocatedUnfairLock(initialState: CaptureDeviceSnapshot.inputs(mics: ["A", "B"]))
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { devices.withLock { $0 } }
        _ = await catalog.snapshotAsync()
        let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
        defer { coordinator.hideRecordingUIForTesting() }
        settings.showCountdown = true
        coordinator.preflightLowDiskConfirmationForTesting = { true }
        let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        XCTAssertEqual(panel.state.phase, .countdown)
        let finished = expectation(description: "Countdown completed")
        withObservationTracking {
            _ = panel.state.phase
        } onChange: {
            finished.fulfill()
        }
        devices.withLock { $0 = .inputs(mics: ["B"]) }
        await fulfillment(of: [finished], timeout: 6)
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertTrue(coordinator.toolbarWindowForTesting === panel)
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertEqual(settings.recordingMicDeviceID, "A")
    }

    func testDisconnectSupersedesAnInFlightMicrophoneCheck() async throws {
        let center = NotificationCenter()
        let checking = expectation(description: "Checking explicit microphone")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                checking.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return .inputs(mics: ["A", "B"])
            }
            return .inputs(mics: ["B"])
        }
        let validation = Task { await catalog.isMicrophoneAvailable("A") }
        await fulfillment(of: [checking], timeout: 3)
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "A"))
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "C"))
        release.signal()
        let available = await validation.value
        XCTAssertFalse(available)
    }

    func testPiPReselectionUsesTheReconnectedCameraAndRejectsFailedStarts() async throws {
        enum Scenario: CaseIterable { case standalone, setup, preflight, recording, failedReconnect }
        for scenario in Scenario.allCases {
            let settings = try makeSettings()
            settings.showCountdown = false
            settings.hideDesktopIconsWhileRecording = false
            settings.highlightClicks = false
            settings.showKeyPressesWhileRecording = false
            let center = NotificationCenter()
            let cameras = OSAllocatedUnfairLock(initialState: ["A", "B"])
            let catalog = CaptureDeviceCatalog(notificationCenter: center) {
                .inputs(mics: [], cameras: cameras.withLock { $0 })
            }
            let backend = RecordingTestCameraSession()
            let manager = CameraManager(backend: backend, deviceCatalog: catalog, authorizationStatus: { .authorized })
            let coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
            defer {
                coordinator.recorder.state = .idle
                coordinator.hideRecordingUIForTesting()
            }
            _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
            await manager.waitForPendingOperations()
            XCTAssertTrue(manager.isSessionRunning)
            let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
            let previous = try XCTUnwrap(manager.activationConnection)
            if scenario == .setup || scenario == .preflight || scenario == .recording {
                let screen = try XCTUnwrap(NSScreen.main)
                XCTAssertTrue(coordinator.startRecordingFlow(
                    withSelectedArea: CGRect(x: 80, y: 80, width: 400, height: 300), screen: screen
                ))
                let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
                if scenario == .preflight { panel.setPhase(.preflighting) }
                if scenario == .recording {
                    coordinator.preflightLowDiskConfirmationForTesting = { true }
                    coordinator.stubRecorderStart { [weak coordinator] _, _, _ in coordinator?.recorder.state = .recording }
                    coordinator.startRecordingForTesting(panel.toolbarState.request())
                    await coordinator.recordingStartupTaskForTesting?.value
                    XCTAssertTrue(coordinator.isRecording)
                }
            }

            cameras.withLock { $0 = ["B"] }
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "A"))
            if scenario == .standalone || scenario == .recording {
                let unplugged = await catalog.snapshotForSelection()
                XCTAssertEqual(unplugged?.cameras.map(\.id), ["B"])
            }
            // During setup, coalesce the two notifications before the toolbar can see an empty slot.
            cameras.withLock { $0 = ["A", "B"] }
            center.post(name: AVCaptureDevice.wasConnectedNotification, object: FakeDevice(uniqueID: "A"))
            await manager.refreshDevicesAsync()
            XCTAssertEqual(manager.availableDevices.map(\.id), ["A", "B"])
            XCTAssertTrue(catalog.hasDisconnected(previous))
            backend.canConfigure.withLock { $0 = scenario != .failedReconnect }
            pip.onCameraSelected?("A")
            await coordinator.cockpitPanelForTesting?.cameraToggleTask?.value
            await manager.waitForPendingOperations()
            let detail = String(describing: scenario)
            if scenario == .failedReconnect {
                XCTAssertFalse(manager.isRunning, detail)
                XCTAssertFalse(manager.isSessionRunning, detail)
                XCTAssertNil(coordinator.cameraPiPWindowForTesting, detail)
                XCTAssertFalse(pip.isVisible, detail)
            } else {
                XCTAssertEqual(manager.activationConnection.map { catalog.hasDisconnected($0) }, false, detail)
                XCTAssertEqual(manager.selectedDeviceID, "A", detail)
                XCTAssertTrue(manager.isSessionRunning, detail)
                XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip, detail)
                XCTAssertTrue(pip.isVisible, detail)
            }
        }
    }

    func testCameraActivationResultsRespectQueuedSwitchesAndDisconnects() async throws {
        enum Result: CaseIterable { case success, activationFailure, hardwareFailure }
        enum Edit: CaseIterable { case none, switchToB, reselectA, disconnectA }
        for result in Result.allCases {
            for edit in Edit.allCases {
                let settings = try makeSettings()
                let center = NotificationCenter()
                let catalog = CaptureDeviceCatalog(notificationCenter: center) {
                    .inputs(mics: [], cameras: ["A", "B"])
                }
                _ = await catalog.snapshotAsync()
                let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
                defer { coordinator.hideRecordingUIForTesting() }
                let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
                let detail = "result=\(result), edit=\(edit)"
                func editBeforeCompletion() {
                    switch edit {
                    case .none:
                        break
                    case .switchToB:
                        panel.setCameraSelection(enabled: true, deviceID: "B")
                    case .reselectA:
                        panel.setCameraSelection(enabled: false, deviceID: nil)
                        panel.setCameraSelection(enabled: true, deviceID: "A")
                    case .disconnectA:
                        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "A"))
                        panel.toolbarState.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: ["B"])
                    }
                }
                var attempts: [String] = []
                coordinator.requestCameraAccessAndStartForTesting = { [weak coordinator] in
                    let id = try XCTUnwrap(coordinator?.cameraManager.selectedDeviceID)
                    attempts.append(id)
                    guard attempts.count == 1, result != .hardwareFailure else { return }
                    editBeforeCompletion()
                    if result == .activationFailure { throw CancellationError() }
                }
                panel.setCameraSelection(enabled: true, deviceID: "A")
                await panel.cameraToggleTask?.value
                if result == .hardwareFailure {
                    XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
                    editBeforeCompletion()
                    coordinator.cameraManager.onSessionStartFailed?()
                }
                await panel.cameraToggleTask?.value
                let expected: (attempts: [String], selectedID: String?) = switch edit {
                case .none: (["A"], result == .success ? "A" : nil)
                case .switchToB: (["A", "B"], "B")
                case .reselectA: (["A", "A"], "A")
                case .disconnectA: (["A"], nil)
                }
                XCTAssertEqual(attempts, expected.attempts, detail)
                XCTAssertEqual(panel.toolbarState.selectedCameraID, expected.selectedID, detail)
                XCTAssertEqual(panel.toolbarState.cameraEnabled, expected.selectedID != nil, detail)
                XCTAssertEqual(coordinator.cameraPiPWindowForTesting != nil, expected.selectedID != nil, detail)
            }
        }
    }

    func testMenuBarCancellationSupersedesQueuedCameraActionsButAllowsANewerChoice() async throws {
        enum Order: CaseIterable { case switchThenCancel, switchThenCancelAndFail, cancelThenSwitch, switchCancelReselect }
        for order in Order.allCases {
            let settings = try makeSettings()
            let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
                .inputs(mics: [], cameras: ["A", "B"])
            }
            _ = await catalog.snapshotAsync()
            let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
            defer { coordinator.hideRecordingUIForTesting() }
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            var starts: [String] = []
            var superseded: Task<Void, Never>?
            coordinator.requestCameraAccessAndStartForTesting = { [weak coordinator, weak panel] in
                guard let coordinator, let panel else { return XCTFail("Missing camera setup") }
                starts.append(try XCTUnwrap(coordinator.cameraManager.selectedDeviceID))
                guard starts.count == 1 else { return }
                if order != .cancelThenSwitch {
                    panel.setCameraSelection(enabled: true, deviceID: "B")
                    superseded = panel.cameraToggleTask
                }
                coordinator.toggleStandaloneCameraOverlay()
                if order == .switchThenCancelAndFail { throw CancellationError() }
                if order == .cancelThenSwitch || order == .switchCancelReselect {
                    panel.setCameraSelection(enabled: true, deviceID: "B")
                }
            }
            panel.setCameraSelection(enabled: true, deviceID: "A")
            await panel.cameraToggleTask?.value
            await superseded?.value
            await panel.cameraToggleTask?.value
            let choseB = order == .cancelThenSwitch || order == .switchCancelReselect
            let detail = String(describing: order)
            XCTAssertEqual(starts, choseB ? ["A", "B"] : ["A"], detail)
            XCTAssertEqual(panel.toolbarState.cameraEnabled, choseB, detail)
            XCTAssertEqual(panel.toolbarState.selectedCameraID, choseB ? "B" : nil, detail)
            XCTAssertEqual(coordinator.cameraPiPWindowForTesting != nil, choseB, detail)
        }
    }

    func testPreflightRestoreDoesNotOverwriteAQueuedDisconnectOrANewerPiPChoice() async throws {
        enum Order: CaseIterable { case disconnectA, switchThenDisconnectA, disconnectAThenSwitch, switchThenDisconnectB }
        for order in Order.allCases {
            let settings = try makeSettings()
            let center = NotificationCenter()
            let devices = OSAllocatedUnfairLock(initialState: CaptureDeviceSnapshot.inputs(mics: [], cameras: ["A", "B"]))
            let catalog = CaptureDeviceCatalog(notificationCenter: center) { devices.withLock { $0 } }
            _ = await catalog.snapshotAsync()
            let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
            defer { coordinator.hideRecordingUIForTesting() }
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            let manager = coordinator.cameraManager
            coordinator.requestCameraAccessAndStartForTesting = { try manager.start() }
            _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
            await manager.waitForPendingOperations()
            XCTAssertTrue(manager.isSessionRunning)
            let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
            let decision = expectation(description: "Immediate preflight return")
            var disconnect: Task<Void, Never>?
            coordinator.preflightLowDiskConfirmationForTesting = nil
            coordinator.preflightLowDiskConfirmationAsyncForTesting = { [weak panel, weak pip] in
                defer { decision.fulfill() }
                guard let panel, let pip else { return false }
                if order == .switchThenDisconnectA || order == .switchThenDisconnectB {
                    pip.onCameraSelected?("B")
                }
                let lost = order == .switchThenDisconnectB ? "B" : "A"
                let remaining = lost == "A" ? ["B"] : ["A"]
                devices.withLock { $0 = .inputs(mics: [], cameras: remaining) }
                center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: lost))
                panel.toolbarState.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: remaining)
                disconnect = panel.cameraToggleTask
                if order == .disconnectAThenSwitch { pip.onCameraSelected?("B") }
                // Return on this turn, before the queued disconnect can run.
                return false
            }
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            await fulfillment(of: [decision], timeout: 3)
            await disconnect?.value
            await manager.waitForPendingOperations()
            let keepB = order == .switchThenDisconnectA || order == .disconnectAThenSwitch
            let detail = String(describing: order)
            XCTAssertEqual(disconnect != nil, order != .switchThenDisconnectA, detail)
            XCTAssertEqual(panel.state.phase, .setup, detail)
            XCTAssertEqual(panel.toolbarState.cameraEnabled, keepB, detail)
            XCTAssertEqual(panel.toolbarState.selectedCameraID, keepB ? "B" : nil, detail)
            XCTAssertEqual(manager.isSessionRunning, keepB, detail)
            if keepB {
                XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip, detail)
            } else {
                XCTAssertNil(coordinator.cameraPiPWindowForTesting, detail)
                XCTAssertFalse(pip.isVisible, detail)
            }
        }
    }

    func testSupersededDisconnectCannotMaskFailureOfTheNewCamera() async throws {
        let settings = try makeSettings()
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
            .inputs(mics: [], cameras: ["A", "B"])
        }
        _ = await catalog.snapshotAsync()
        let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        panel.setPhase(.preflighting)
        panel.toolbarState.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: ["B"])
        let queued = try XCTUnwrap(panel.cameraToggleTask)
        pip.onCameraSelected?("B")
        panel.setPhase(.setup)
        XCTAssertEqual(panel.toolbarState.selectedCameraID, "B")
        var stops = 0
        coordinator.onCameraStopForTesting = { stops += 1 }
        coordinator.cameraManager.onSessionStartFailed?()
        await queued.value
        XCTAssertFalse(panel.toolbarState.cameraEnabled)
        XCTAssertNil(panel.toolbarState.selectedCameraID)
        XCTAssertNil(coordinator.cameraPiPWindowForTesting)
        XCTAssertEqual(stops, 1)
    }

    func testPreflightSwitchKeepsNewPiPWhenOldCameraDisconnectsBeforeOrAfterSelection() async throws {
        for disconnectFirst in [true, false] {
            let settings = try makeSettings()
            let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
                .inputs(mics: [], cameras: ["A", "B"])
            }
            _ = await catalog.snapshotAsync()
            let coordinator = try makeCoordinator(settings: settings, catalog: catalog)
            defer { coordinator.hideRecordingUIForTesting() }
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
            let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
            let checked = expectation(description: "Preflight switch completed")
            coordinator.preflightLowDiskConfirmationForTesting = nil
            coordinator.preflightLowDiskConfirmationAsyncForTesting = { [weak coordinator, weak panel, weak pip] in
                defer { checked.fulfill() }
                guard let coordinator, let panel, let pip else {
                    XCTFail("Expected live PiP")
                    return false
                }
                if !disconnectFirst { pip.onCameraSelected?("B") }
                panel.toolbarState.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: ["B"])
                if disconnectFirst { pip.onCameraSelected?("B") }
                await panel.cameraToggleTask?.value
                XCTAssertEqual(panel.toolbarState.selectedCameraID, "B")
                XCTAssertEqual(coordinator.cameraManager.selectedDeviceID, "B")
                XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)
                return false
            }
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            await fulfillment(of: [checked], timeout: 3)
        }
    }

    func testUnrelatedDisconnectAllowsColdFallbackButCannotMaskALostMicrophone() async throws {
        let settings = try makeSettings(mic: "A")
        for events in [["C"], ["A", "C"], ["C", "A"]] {
            let center = NotificationCenter()
            let discovery = PausedDeviceDiscovery(.inputs(mics: ["B"]), center: center)
            let draft = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog).draftSnapshot()
            for id in events {
                center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: id))
            }
            let state = RecordingToolbarState(settings: settings, initialDraft: draft, deviceCatalog: discovery.catalog)
            var requests: [RecordingRequest] = []
            state.startRecording { requests.append($0) }
            let pending = state.pendingRecording
            discovery.resume()
            await pending?.value
            XCTAssertEqual(requests.compactMap(\.microphoneDeviceID), events.contains("A") ? [] : ["B"])
            XCTAssertEqual(state.micEnabled, !events.contains("A"))
            XCTAssertEqual(settings.recordingMicDeviceID, "A")
            let next = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog)
            XCTAssertEqual(next.selectedMicID, "B")
        }
    }

    func testDisconnectDuringInitialDiscoveryDoesNotSelectTheOtherMicrophone() async throws {
        let settings = try makeSettings(mic: "A")
        let center = NotificationCenter()
        let queries = OSAllocatedUnfairLock(initialState: 0)
        let started = expectation(description: "Initial discovery started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            if queries.withLock({ $0 += 1; return $0 }) == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return .inputs(mics: ["A", "B"], cameras: ["camera"])
            }
            return .inputs(mics: ["B"])
        }
        let state = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "camera", deviceCatalog: catalog
        )
        let disarmed = expectation(description: "Latest devices applied")
        state.onCameraSelectionAction = { _, _ in disarmed.fulfill() }
        let window = await showToolbar(settings: settings, state: state, catalog: catalog)
        defer { window.close() }
        await fulfillment(of: [started], timeout: 3)
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        release.signal()
        await fulfillment(of: [disarmed], timeout: 3)
        XCTAssertFalse(state.micEnabled)
        XCTAssertNil(state.selectedMicID)
        XCTAssertEqual(settings.recordingMicDeviceID, "A")
        XCTAssertTrue(settings.recordingMicEnabled)
    }

    func testRebuiltToolbarChecksDraftInputsEvenIfDisconnectHappenedBetweenViews() async throws {
        let settings = try makeSettings(mic: "A")
        let center = NotificationCenter()
        let devices = OSAllocatedUnfairLock(initialState: CaptureDeviceSnapshot.inputs(
            mics: ["A", "B"], cameras: ["camera"]
        ))
        let catalog = CaptureDeviceCatalog(notificationCenter: center) { devices.withLock { $0 } }
        _ = await catalog.snapshotAsync()
        let original = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        original.markUserModifiedMicSelection()
        let draft = original.draftSnapshot()
        XCTAssertEqual(draft.microphone?.deviceID, "A")
        devices.withLock { $0 = .inputs(mics: ["B"]) }
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        _ = await catalog.snapshotAsync()
        let rebuilt = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "camera",
            initialDraft: draft, deviceCatalog: catalog
        )
        var actions: [Bool] = []
        rebuilt.onCameraSelectionAction = { enabled, _ in actions.append(enabled) }
        XCTAssertEqual(actions, [false])
        let restored = rebuilt.request()
        XCTAssertFalse(restored.micEnabled)
        XCTAssertNil(restored.microphoneDeviceID)
        XCTAssertFalse(restored.cameraEnabled)
        XCTAssertNil(restored.cameraDeviceID)
        XCTAssertEqual(settings.recordingMicDeviceID, "A")
    }

    func testInitialCameraChecksWarmAndDelayedRostersWithoutStartingAnotherCamera() async throws {
        let settings = try makeSettings()
        let cases: [(selected: String?, cameras: [String], enabled: Bool)] = [
            ("A", ["A", "B"], true), ("A", ["B"], false), ("A", [], false),
            (nil, ["B"], true), (nil, [], false),
        ]
        for warm in [true, false] {
            for item in cases {
                let release = DispatchGroup()
                if !warm { release.enter() }
                let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
                    _ = release.wait(timeout: .now() + 5)
                    return .inputs(mics: [], cameras: item.cameras)
                }
                if warm { _ = await catalog.snapshotAsync() }
                let state = RecordingToolbarState(
                    settings: settings, initialCameraEnabled: true, initialCameraDeviceID: item.selected,
                    deviceCatalog: catalog
                )
                var actions: [Bool] = []
                state.onCameraSelectionAction = { enabled, _ in actions.append(enabled) }
                var requests: [RecordingRequest] = []
                state.startRecording { requests.append($0) }
                if !warm {
                    let pending = state.pendingRecording
                    XCTAssertTrue(requests.isEmpty)
                    release.leave()
                    await pending?.value
                }
                state.applyInitialDeviceSnapshotIfNeeded(await catalog.snapshotAsync())
                XCTAssertEqual(actions, item.enabled ? [] : [false])
                XCTAssertEqual(state.cameraEnabled, item.enabled)
                XCTAssertEqual(state.selectedCameraID, item.enabled ? item.selected : nil)
                if warm || item.enabled {
                    XCTAssertEqual(requests.map(\.cameraEnabled), [item.enabled])
                    XCTAssertEqual(requests.first?.cameraDeviceID, state.selectedCameraID)
                } else {
                    XCTAssertTrue(requests.isEmpty, "A queued start must not silently lose its requested camera")
                }
            }
        }
    }

    func testLiveCameraOutranksAnOlderRosterUntilDisconnectedBetweenAreaSelections() async throws {
        let settings = try makeSettings()
        let center = NotificationCenter()
        let catalog = CaptureDeviceCatalog(notificationCenter: center) { .inputs(mics: [], cameras: ["B"]) }
        _ = await catalog.snapshotAsync()
        let manager = CameraManager(
            backend: RecordingTestCameraSession(), deviceCatalog: catalog, authorizationStatus: { .authorized }
        )
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }
        await Task.yield()
        _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
        await manager.waitForPendingOperations()
        let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
        XCTAssertTrue(manager.isSessionRunning)
        XCTAssertEqual(manager.selectedDeviceID, "A")
        let screen = try XCTUnwrap(NSScreen.main)
        let area = CGRect(x: 80, y: 80, width: 400, height: 300)
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: area, screen: screen))
        let first = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        await first.cameraToggleTask?.value
        XCTAssertTrue(first.toolbarState.cameraEnabled)
        XCTAssertEqual(first.toolbarState.selectedCameraID, "A")
        XCTAssertTrue(coordinator.cameraPiPWindowForTesting === pip)

        for id in ["other", "A"] {
            coordinator.triggerChangeAreaForTesting()
            let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: id))
            _ = await catalog.snapshotForSelection()
            overlay.onAreaSelected?(area, screen)
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            await panel.cameraToggleTask?.value
            XCTAssertEqual(panel.toolbarState.cameraEnabled, id != "A")
            XCTAssertEqual(panel.toolbarState.selectedCameraID, id == "A" ? nil : "A")
            XCTAssertEqual(coordinator.cameraPiPWindowForTesting === pip, id != "A")
        }
        XCTAssertFalse(manager.isRunning)
    }

    func testToolbarCanReopenTheSameCameraAfterReconnectAcrossAreaSelection() async throws {
        enum Scenario: CaseIterable { case setup, rebuild, cancelPreflight, selectInPiPThenCancel }
        for scenario in Scenario.allCases {
            let rebuild = scenario != .setup
            let settings = try makeSettings()
            settings.showCountdown = false
            let center = NotificationCenter()
            let catalog = CaptureDeviceCatalog(notificationCenter: center) { .inputs(mics: [], cameras: ["A"]) }
            let backend = RecordingTestCameraSession()
            let manager = CameraManager(backend: backend, deviceCatalog: catalog, authorizationStatus: { .authorized })
            let coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
            defer { coordinator.cancelPendingRecordingFlowForTesting() }
            _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
            await manager.waitForPendingOperations()
            let previous = try XCTUnwrap(manager.activationConnection)
            let screen = try XCTUnwrap(NSScreen.main)
            let area = CGRect(x: 80, y: 80, width: 400, height: 300)
            XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: area, screen: screen))
            let first = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            first.setCameraSelection(enabled: true, deviceID: "A")
            await first.cameraToggleTask?.value
            await manager.waitForPendingOperations()
            XCTAssertEqual(backend.configuredDeviceIDs, ["A"])
            if rebuild { coordinator.triggerChangeAreaForTesting() }
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "A"))
            center.post(name: AVCaptureDevice.wasConnectedNotification, object: FakeDevice(uniqueID: "A"))
            await manager.refreshDevicesAsync()
            if rebuild {
                let overlay = try XCTUnwrap(coordinator.overlayWindowsForTesting.first)
                overlay.onAreaSelected?(area, screen)
            }
            let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
            panel.toolbarState.applyInitialDeviceSnapshotIfNeeded(await catalog.snapshotAsync())
            XCTAssertTrue(catalog.hasDisconnected(previous))
            if scenario == .cancelPreflight || scenario == .selectInPiPThenCancel {
                let pip = try XCTUnwrap(coordinator.cameraPiPWindowForTesting)
                var checked = false
                coordinator.preflightLowDiskConfirmationForTesting = { [weak pip] in
                    checked = true
                    if scenario == .selectInPiPThenCancel { pip?.onCameraSelected?("A") }
                    return false
                }
                coordinator.startRecordingForTesting(panel.toolbarState.request())
                await coordinator.recordingStartupTaskForTesting?.value
                await manager.waitForPendingOperations()
                XCTAssertTrue(checked)
                XCTAssertEqual(panel.state.phase, .setup)
                XCTAssertEqual(backend.configuredDeviceIDs, scenario == .cancelPreflight ? ["A"] : ["A", "A"])
            }
            for _ in 0..<2 {
                panel.setCameraSelection(enabled: true, deviceID: "A")
                await panel.cameraToggleTask?.value
                await manager.waitForPendingOperations()
                XCTAssertEqual(backend.configuredDeviceIDs, ["A", "A"])
                XCTAssertEqual(manager.activationConnection.map { catalog.hasDisconnected($0) }, false)
                XCTAssertTrue(manager.isSessionRunning)
            }
        }
    }

    func testMenuBarCameraPermissionIsBoundToTheOriginalDefaultConnection() async throws {
        for disconnectedID in ["A", "B"] {
            let center = NotificationCenter()
            let catalog = CaptureDeviceCatalog(notificationCenter: center) { .inputs(mics: [], cameras: ["A", "B"]) }
            let requested = expectation(description: "Menu bar camera requested permission")
            let (permission, grant) = AsyncStream<Bool>.makeStream()
            defer { grant.finish() }
            let backend = RecordingTestCameraSession()
            var authorized = false
            let manager = CameraManager(
                backend: backend, deviceCatalog: catalog,
                authorizationStatus: { authorized ? .authorized : .notDetermined },
                requestVideoAccess: {
                    requested.fulfill()
                    var response = permission.makeAsyncIterator()
                    return await response.next() ?? false
                }
            )
            let coordinator = RecordingCoordinator(settings: try makeSettings(), cameraManager: manager)
            defer { coordinator.hideRecordingUIForTesting() }
            coordinator.toggleStandaloneCameraOverlay()
            let activation = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)
            await fulfillment(of: [requested], timeout: 3)
            XCTAssertEqual(manager.selectedDeviceID, "A")
            let unplugged = FakeDevice(uniqueID: disconnectedID)
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: unplugged)
            center.post(name: AVCaptureDevice.wasConnectedNotification, object: unplugged)
            await manager.refreshDevicesAsync()
            authorized = true
            grant.yield(true)
            await activation.value
            await manager.waitForPendingOperations()
            if disconnectedID == "A" {
                XCTAssertEqual(backend.configuredDeviceIDs, [])
                XCTAssertFalse(manager.isRunning)
                XCTAssertNil(coordinator.cameraPiPWindowForTesting)
                coordinator.toggleStandaloneCameraOverlay()
                let retry = try XCTUnwrap(coordinator.standaloneCameraOverlayTaskForTesting)
                await retry.value
                await manager.waitForPendingOperations()
            }
            XCTAssertEqual(backend.configuredDeviceIDs, ["A"])
            XCTAssertTrue(manager.isSessionRunning)
            XCTAssertTrue(coordinator.isStandaloneCameraOverlayVisible)
        }
    }

    func testSelectionWhileAwaitingCameraPermissionSurvivesRefreshButNotDisconnection() async throws {
        for disconnect in [false, true] {
            let center = NotificationCenter()
            let catalog = CaptureDeviceCatalog(notificationCenter: center) { .inputs(mics: [], cameras: ["B"]) }
            let requested = expectation(description: "Camera permission requested")
            let (permission, grant) = AsyncStream<Bool>.makeStream()
            defer { grant.finish() }
            let manager = CameraManager(
                backend: RecordingTestCameraSession(), deviceCatalog: catalog, authorizationStatus: { .notDetermined },
                requestVideoAccess: {
                    requested.fulfill()
                    var response = permission.makeAsyncIterator()
                    return await response.next() ?? false
                }
            )
            let coordinator = RecordingCoordinator(settings: try makeSettings(), cameraManager: manager)
            defer { coordinator.cancelPendingRecordingFlowForTesting() }
            let activation = Task { await coordinator.handleCameraToggled(enabled: true, deviceID: "A") }
            await fulfillment(of: [requested], timeout: 3)
            if disconnect {
                center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "A"))
            }
            await manager.refreshDevicesAsync()
            XCTAssertEqual(manager.availableDevices.map(\.id), ["B"])
            grant.yield(true)
            let activated = await activation.value
            await manager.waitForPendingOperations()
            XCTAssertEqual(activated, !disconnect)
            XCTAssertEqual(manager.isSessionRunning, !disconnect)
            XCTAssertEqual(coordinator.cameraPiPWindowForTesting != nil, !disconnect)
            if !disconnect { XCTAssertEqual(manager.selectedDeviceID, "A") }
        }
    }

    func testDelayedDiscoveryCannotReplaceTheRunningCameraOrSubmitAnEditedRequest() async throws {
        let settings = try makeSettings()
        let discovery = PausedDeviceDiscovery(.empty)
        let manager = CameraManager(
            backend: RecordingTestCameraSession(), deviceCatalog: discovery.catalog, authorizationStatus: { .authorized }
        )
        let coordinator = RecordingCoordinator(settings: settings, cameraManager: manager)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }
        _ = await coordinator.handleCameraToggled(enabled: true, deviceID: "A")
        await manager.waitForPendingOperations()
        XCTAssertTrue(manager.isSessionRunning)
        XCTAssertTrue(coordinator.startRecordingFlow(
            withSelectedArea: CGRect(x: 80, y: 80, width: 400, height: 300), screen: try XCTUnwrap(NSScreen.main)
        ))
        let panel = try XCTUnwrap(coordinator.toolbarWindowForTesting)
        let state = panel.toolbarState
        state.startRecording { _ in XCTFail("Unrequested start after editing audio") }
        let first = try XCTUnwrap(state.pendingRecording)
        state.systemAudioEnabled.toggle()
        var requests: [RecordingRequest] = []
        state.startRecording { requests.append($0) }
        let second = try XCTUnwrap(state.pendingRecording)
        discovery.resume()
        await first.value
        await second.value
        await manager.refreshDevicesAsync()
        await panel.cameraToggleTask?.value
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.systemAudioEnabled, state.systemAudioEnabled)
        XCTAssertEqual(requests.first?.cameraDeviceID, "A")
        XCTAssertEqual(manager.selectedDeviceID, "A")
        XCTAssertEqual(state.selectedCameraID, "A")
        XCTAssertNotNil(coordinator.cameraPiPWindowForTesting)
    }

    func testPendingRecordValidatesResolvedDraftWithoutOverwritingNewUserSelection() async throws {
        let settings = try makeSettings(mic: "A")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["B"], cameras: ["other"]))
        let draft = RecordingToolbarState(
            settings: settings, availableMicDeviceIDs: ["A", "B"], deviceCatalog: discovery.catalog
        ).draftSnapshot()
        let rebuilt = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "camera",
            initialDraft: draft, deviceCatalog: discovery.catalog
        )
        XCTAssertEqual(rebuilt.selectedMicID, "A")
        let disarmed = expectation(description: "Disconnected camera removed")
        rebuilt.onCameraSelectionAction = { enabled, _ in
            XCTAssertFalse(enabled)
            disarmed.fulfill()
        }
        rebuilt.startRecording { _ in XCTFail("Should not submit after losing the requested inputs") }
        let edited = RecordingToolbarState(settings: settings, initialDraft: draft, deviceCatalog: discovery.catalog)
        edited.markUserModifiedMicSelection()
        edited.selectedMicID = "B"
        discovery.resume()
        await fulfillment(of: [disarmed], timeout: 3)
        XCTAssertFalse(rebuilt.micEnabled)
        XCTAssertNil(rebuilt.selectedMicID)
        XCTAssertNil(rebuilt.selectedCameraID)
        edited.applyInitialDeviceSnapshotIfNeeded(await discovery.catalog.snapshotAsync())
        XCTAssertTrue(edited.micEnabled)
        XCTAssertEqual(edited.selectedMicID, "B")
        XCTAssertEqual(settings.recordingMicDeviceID, "A")
    }

    func testChangeAreaKeepsPendingCameraUntilALaterDisconnect() async throws {
        let settings = try makeSettings()
        let center = NotificationCenter()
        let catalog = CaptureDeviceCatalog(notificationCenter: center) { .inputs(mics: [], cameras: ["old"]) }
        _ = await catalog.snapshotAsync()
        let initial = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        initial.setCameraSelectionFromAction(enabled: true, deviceID: "starting")
        let rebuilt = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "starting",
            initialDraft: initial.draftSnapshot(), deviceCatalog: catalog
        )
        var requests: [RecordingRequest] = []
        rebuilt.startRecording { requests.append($0) }
        XCTAssertEqual(requests.first?.cameraDeviceID, "starting")
        XCTAssertEqual(requests.first?.cameraEnabled, true)

        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: FakeDevice(uniqueID: "other"))
        rebuilt.applyInitialDeviceSnapshotIfNeeded(await catalog.snapshotAsync())
        XCTAssertTrue(rebuilt.cameraEnabled)
        XCTAssertEqual(rebuilt.selectedCameraID, "starting")

        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        rebuilt.applyInitialDeviceSnapshotIfNeeded(await catalog.snapshotAsync())
        XCTAssertFalse(rebuilt.cameraEnabled)
        XCTAssertNil(rebuilt.selectedCameraID)
    }

    func testMissingSavedMicFallsBackOnlyWhenItWasMissingBeforeSetup() async throws {
        let settings = try makeSettings(mic: "A")
        let center = NotificationCenter()
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["B"]), center: center)
        let unresolved = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog).draftSnapshot()
        XCTAssertNil(unresolved.microphone)
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        discovery.resume()
        _ = await discovery.catalog.snapshotForSelection()

        let rebuilt = RecordingToolbarState(settings: settings, initialDraft: unresolved, deviceCatalog: discovery.catalog)
        XCTAssertFalse(rebuilt.micEnabled)
        XCTAssertNil(rebuilt.selectedMicID)
        let newSetup = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog)
        XCTAssertTrue(newSetup.micEnabled)
        XCTAssertEqual(newSetup.selectedMicID, "B")
        XCTAssertEqual(settings.recordingMicDeviceID, "A")
    }

    func testDisconnectCleanupUsesTheLatestDiscoveryWhenAConnectionSupersedesIt() async throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "old"
        let center = NotificationCenter()
        let queries = OSAllocatedUnfairLock(initialState: 0)
        let discovering = expectation(description: "Disconnect discovery started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let number = queries.withLock { $0 += 1; return $0 }
            if number == 2 {
                discovering.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            let device = CaptureDeviceDescriptor(id: number < 3 ? "old" : "new", name: "USB", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [device], defaultMicrophoneID: device.id, cameras: [device],
                camerasIncludingContinuity: [device]
            )
        }
        _ = await catalog.snapshotAsync()
        func unexpectedHEVCQuery() -> Bool {
            XCTFail("Displaying the H.264 toolbar must not query HEVC support")
            return false
        }
        let state = RecordingToolbarState(
            settings: settings, initialCameraEnabled: true, initialCameraDeviceID: "old", deviceCatalog: catalog,
            isHEVCSupported: unexpectedHEVCQuery()
        )
        let disarmed = expectation(description: "Removed disconnected inputs")
        state.onCameraSelectionAction = { enabled, _ in
            XCTAssertFalse(enabled)
            disarmed.fulfill()
        }
        let window = await showToolbar(settings: settings, state: state, catalog: catalog)
        defer { window.close() }

        await Task.detached {
            center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        }.value
        await fulfillment(of: [discovering], timeout: 3)
        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        release.signal()
        await fulfillment(of: [disarmed], timeout: 3)
        XCTAssertEqual(queries.withLock { $0 }, 3)
        XCTAssertFalse(state.micEnabled)
        XCTAssertNil(state.selectedMicID)
        XCTAssertNil(state.selectedCameraID)
        XCTAssertEqual(settings.recordingMicDeviceID, "old")
        XCTAssertTrue(settings.recordingMicEnabled)
    }

    func testClosingToolbarIgnoresLateInitialDiscovery() async throws {
        let settings = try makeSettings()
        settings.recordingMicEnabled = true
        let started = expectation(description: "Initial discovery started")
        let discovery = PausedDeviceDiscovery(.inputs(mics: ["mic"]), started: started)
        let state = RecordingToolbarState(settings: settings, deviceCatalog: discovery.catalog)
        let disappeared = expectation(description: "Toolbar disappeared")
        let window = await showToolbar(settings: settings, state: state, catalog: discovery.catalog, disappeared: disappeared)
        defer { window.close() }
        await fulfillment(of: [started], timeout: 3)
        window.contentView = nil
        await fulfillment(of: [disappeared], timeout: 3)

        discovery.resume()
        let current = await discovery.catalog.snapshotForSelection()
        XCTAssertEqual(current?.defaultMicrophoneID, "mic")
        XCTAssertNil(state.draftSnapshot().microphone)
        XCTAssertFalse(state.micEnabled)
        XCTAssertNil(state.selectedMicID)
    }

    func testDefaultAndH264DoNotQueryHardwareUntilTheCodecPickerNeedsIt() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults)
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { .empty }
        var queries = 0
        func supportsHEVC() -> Bool {
            queries += 1
            return true
        }

        for stored in [nil, "h264"] {
            defaults.set(stored, forKey: "recordingVideoCodec")
            let state = RecordingToolbarState(
                settings: settings, availableMicDeviceIDs: [], deviceCatalog: catalog,
                isHEVCSupported: supportsHEVC()
            )
            state.syncCodecFromSettings()
            XCTAssertEqual(state.codec, .h264)
            XCTAssertEqual(queries, 0)
            XCTAssertTrue(state.isHEVCSupported)
            XCTAssertEqual(queries, 1)
            queries = 0
        }
    }

    func testHEVCDraftIsGatedWithoutOverwritingTheSavedChoice() throws {
        let defaults = try makeDefaults()
        defaults.set("h264", forKey: "recordingVideoCodec")
        let settings = AppSettings(defaults: defaults)
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { .empty }
        let draft = RecordingToolbarDraft(
            videoProfile: settings.recordingProfile(for: .mp4), gifProfile: settings.recordingProfile(for: .gif),
            format: .mp4, codec: .hevc, completion: .preview, systemAudioEnabled: false,
            microphone: .init(enabled: false, deviceID: nil)
        )

        for supported in [true, false] {
            let state = RecordingToolbarState(
                settings: settings, initialDraft: draft, availableMicDeviceIDs: [], deviceCatalog: catalog,
                isHEVCSupported: supported
            )
            XCTAssertEqual(state.request().codec, supported ? .hevc : .h264)
            XCTAssertEqual(defaults.string(forKey: "recordingVideoCodec"), "h264")
            state.syncCodecFromSettings()
            XCTAssertEqual(state.codec, .h264)
        }
    }

    func testDirtyCacheCannotCommitTheInitialMicrophoneChoice() async throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicEnabled = true
        settings.recordingMicDeviceID = "new"
        let id = OSAllocatedUnfairLock(initialState: "old")
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
            let mic = CaptureDeviceDescriptor(id: id.withLock { $0 }, name: "Mic", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [mic], defaultMicrophoneID: mic.id, cameras: [], camerasIncludingContinuity: []
            )
        }
        _ = await catalog.snapshotAsync()
        id.withLock { $0 = "new" }
        catalog.invalidate()

        let state = RecordingToolbarState(settings: settings, deviceCatalog: catalog)
        XCTAssertNil(state.draftSnapshot().microphone)
        state.applyInitialDeviceSnapshotIfNeeded(await catalog.snapshotAsync())
        XCTAssertEqual(state.selectedMicID, "new")
    }

    func testDisconnectDisarmsAnEnabledDefaultCameraOnlyWhenNoCameraRemains() throws {
        let defaults = try makeDefaults()
        let state = RecordingToolbarState(
            settings: AppSettings(defaults: defaults), initialCameraEnabled: true, availableMicDeviceIDs: [],
            deviceCatalog: CaptureDeviceCatalog(notificationCenter: NotificationCenter()) { .empty }
        )
        var actions: [Bool] = []
        state.onCameraSelectionAction = { enabled, _ in actions.append(enabled) }
        state.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: ["other"])
        XCTAssertTrue(state.cameraEnabled)
        state.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: [])
        state.removeDisconnectedInputs(microphoneIDs: [], cameraIDs: [])
        XCTAssertFalse(state.cameraEnabled)
        XCTAssertEqual(actions, [false])
    }
}

private final class AlternateRecordingScreen: NSScreen {
    private let original: NSScreen

    init(_ screen: NSScreen) {
        original = screen
        super.init()
    }

    override var frame: NSRect { original.frame }
    override var visibleFrame: NSRect { original.visibleFrame }
    override var backingScaleFactor: CGFloat { original.backingScaleFactor }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): original.displayID &+ 1]
    }
}

private final class PausedDeviceDiscovery {
    let catalog: CaptureDeviceCatalog
    private var gate: DispatchGroup?

    init(_ devices: CaptureDeviceSnapshot, center: NotificationCenter = .init(), started: XCTestExpectation? = nil) {
        let gate = DispatchGroup()
        gate.enter()
        self.gate = gate
        catalog = CaptureDeviceCatalog(notificationCenter: center) {
            started?.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 10), .success)
            return devices
        }
    }

    func resume() {
        gate?.leave()
        gate = nil
    }

    deinit { gate?.leave() }
}

private struct FakeDevice: CaptureDeviceIdentifying {
    let uniqueID: String
}

final class RecordingTestCameraSession: CameraSessionControlling, @unchecked Sendable {
    @MainActor
    static func makeManager(
        cameras: [String] = ["mock-cam"], microphones: [String] = [],
        beforeDiscovery: @escaping @Sendable () -> Void = {}
    ) -> CameraManager {
        let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
            beforeDiscovery()
            return .inputs(mics: microphones, cameras: cameras)
        }
        return CameraManager(backend: RecordingTestCameraSession(), deviceCatalog: catalog, authorizationStatus: { .authorized })
    }

    let captureSession = AVCaptureSession()
    var isRunningOnSessionQueue = false
    let canConfigure = OSAllocatedUnfairLock(initialState: true)
    private let configured = OSAllocatedUnfairLock(initialState: [String]())
    var configuredDeviceIDs: [String] { configured.withLock { $0 } }
    func configure(deviceID: String) -> Bool {
        configured.withLock { $0.append(deviceID) }
        let ready = canConfigure.withLock { $0 }
        if !ready { isRunningOnSessionQueue = false }
        return ready
    }
    func startRunning() { isRunningOnSessionQueue = true }
    func stopRunningAndTeardown() { isRunningOnSessionQueue = false }
}

private extension CaptureDeviceSnapshot {
    static func inputs(mics: [String], cameras: [String] = []) -> Self {
        func descriptor(_ id: String) -> CaptureDeviceDescriptor {
            CaptureDeviceDescriptor(id: id, name: id, isBuiltIn: false)
        }
        return Self(
            microphones: mics.map(descriptor), defaultMicrophoneID: mics.last,
            cameras: cameras.map(descriptor), camerasIncludingContinuity: cameras.map(descriptor)
        )
    }

    static var empty: Self {
        Self(microphones: [], defaultMicrophoneID: nil, cameras: [], camerasIncludingContinuity: [])
    }
}
