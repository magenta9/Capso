import AppKit
import AVFoundation
@testable import CameraKit
@testable import RecordingKit
import SharedKit
import XCTest
import os
@testable import Capso

@MainActor
final class RecordingPreparationTests: XCTestCase {
    private func makeSettings() throws -> AppSettings {
        let suite = "RecordingPreparationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.showCountdown = false
        settings.highlightClicks = false
        settings.hideDesktopIconsWhileRecording = false
        settings.showKeyPressesWhileRecording = false
        settings.warnAboutLowDiskSpace = true
        settings.recordingAutoCopy = false
        return settings
    }

    private func makeExportFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func prepareStops(_ coordinator: RecordingCoordinator, sources: [URL]) throws {
        for source in sources { try Data([1, 2, 3]).write(to: source) }
        var recordings = sources.makeIterator()
        coordinator.stopRecorderForTesting = { [weak coordinator] in
            coordinator?.recorder.state = .idle
            return RecordingResult(fileURL: try XCTUnwrap(recordings.next()), duration: 1, format: .video, size: .zero)
        }
    }

    private func openSetup(
        _ coordinator: RecordingCoordinator,
        area: CGRect = CGRect(x: 120, y: 120, width: 320, height: 240),
        screen: NSScreen? = NSScreen.main,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> RecordingCockpitPanel {
        let screen = try XCTUnwrap(screen, file: file, line: line)
        XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: area, screen: screen), file: file, line: line)
        return try XCTUnwrap(coordinator.toolbarWindowForTesting, file: file, line: line)
    }

    private func assertCanRecordAgain(_ coordinator: RecordingCoordinator) async throws {
        let panel = try openSetup(coordinator, area: CGRect(x: 100, y: 120, width: 350, height: 230))
        coordinator.stubRecorderStart { [weak coordinator] _, _, _ in
            coordinator?.recorder.state = .recording
        }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await startup.value
        XCTAssertEqual(coordinator.recorder.state, .recording)
        XCTAssertTrue(coordinator.cockpitPanelForTesting === panel)
        XCTAssertEqual(panel.state.phase, .active)
        coordinator.recorder.state = .idle
        coordinator.hideRecordingUIForTesting()
    }

    func testLowDiskCheckDoesNotBlockCancellationOrAReplacementSession() async throws {
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.cancelPendingRecordingFlowForTesting() }
        let entered = expectation(description: "Capacity provider started")
        let release = DispatchSemaphore(value: 0)
        let export = settings.exportLocation
        coordinator.preflightAvailableBytes = { url in
            XCTAssertFalse(Thread.isMainThread)
            if url == export {
                entered.fulfill()
                if !Thread.isMainThread { _ = release.wait(timeout: .now() + 5) }
            }
            return 0
        }
        coordinator.stubRecorderStart { _, _, _ in XCTFail("Cancelled capture must not start") }
        let original = try openSetup(coordinator)
        coordinator.startRecordingForTesting(original.toolbarState.request())
        let check = coordinator.recordingStartupTaskForTesting
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertNil(original.attachedSheet)
        XCTAssertEqual(original.state.phase, .preflighting)
        coordinator.cancelPendingRecordingFlowForTesting()
        let replacement = try openSetup(coordinator)
        release.signal()
        await check?.value
        XCTAssertTrue(coordinator.toolbarWindowForTesting === replacement)
        XCTAssertNil(replacement.attachedSheet)
        XCTAssertEqual(replacement.state.phase, .setup)
        XCTAssertFalse(coordinator.isStartingRecording)
    }

    func testNoInterruptedRecordingSchedulesCleanupOffMain() async throws {
        let suite = "RecordingCleanupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        let cleaned = expectation(description: "Stale files checked")
        coordinator.recoverInterruptedRecording(defaults: defaults) {
            XCTAssertFalse(Thread.isMainThread)
            cleaned.fulfill()
        }
        await fulfillment(of: [cleaned], timeout: 3)
    }

    func testLowSpaceOffersTheExistingSheetAndRecordAnywayKeepsTheCheckedDirectory() async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        let export = folder.appendingPathComponent("original", isDirectory: true)
        let changed = folder.appendingPathComponent("changed", isDirectory: true)
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: changed, withIntermediateDirectories: true)
        settings.recordingCompletion = .save
        settings.setExportLocation(export)
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.hideRecordingUIForTesting() }
        let checked = OSAllocatedUnfairLock(initialState: [URL]())
        coordinator.preflightAvailableBytes = { url in
            checked.withLock { $0.append(url) }
            return url == export ? DiskSpace.recommendedToStartRecording - 1 : .max
        }
        let started = expectation(description: "Started after confirmation")
        coordinator.stubRecorderStart { [weak coordinator] config, _, _ in
            XCTAssertEqual(config.exportDirectoryURL, export)
            coordinator?.recorder.state = .recording
            started.fulfill()
        }
        try prepareStops(coordinator, sources: [folder.appendingPathComponent("original.mov")])
        coordinator.exportRecordingArtifact = { source, options, _ in
            XCTAssertTrue(checked.withLock { $0.contains(changed) })
            try FileManager.default.copyItem(at: source, to: options.destination)
            return options.destination
        }
        let panel = try openSetup(coordinator)
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value
        let sheet = try XCTUnwrap(panel.attachedSheet)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertEqual(panel.state.phase, .preflighting)
        settings.setExportLocation(changed)
        panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await fulfillment(of: [started], timeout: 3)
        XCTAssertTrue(settings.warnAboutLowDiskSpace)
        let delivered = expectation(description: "Saved to the checked stop destination")
        coordinator.stopRecording { delivered.fulfill() }
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.path).count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: changed.path).count, 1)
    }

    func testInterruptedTakeSkipsCleanupAndPreservesTheOneTimeCodecOnSave() async throws {
        let suite = "RecordingRecoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = try makeSettings()
        let export = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        settings.recordingVideoCodec = .h264
        settings.setExportLocation(export)
        let coordinator = RecordingCoordinator(settings: settings)
        let source = try RecordingVideoFixture.make(codec: .hevc)
        defer {
            coordinator.recordingPreviewWindow?.close()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: export)
        }
        coordinator.exportRecordingArtifact = { source, options, _ in
            XCTAssertEqual(options.codec, .hevc)
            try FileManager.default.copyItem(at: source, to: options.destination)
            return options.destination
        }
        InterruptedRecording.mark(source, defaults: defaults)
        let task = coordinator.recoverInterruptedRecording(defaults: defaults) {
            XCTFail("Do not prune when recovering an interrupted recording")
        }
        await task?.value
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let saved = expectation(forNotification: NSWindow.willCloseNotification, object: preview)
        preview.onSave?()
        await fulfillment(of: [saved], timeout: 5)
        XCTAssertEqual(settings.recordingVideoCodec, .h264)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.path).count, 1)
    }

    func testEncoderSheetOnlyOffersVerifiedChoicesAndPreservesTheUserPreference() async throws {
        let settings = try makeSettings()
        settings.recordingVideoCodec = .h264
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try openSetup(coordinator)
        panel.setPhase(.starting)
        let token = coordinator.recordingSessionTokenForTesting
        let cases: [(Bool, NSApplication.ModalResponse, RecordingEncoderWarning.Choice)] = [
            (false, .alertFirstButtonReturn, .cancel), (false, .alertSecondButtonReturn, .recordAnyway),
            (true, .alertSecondButtonReturn, .cancel), (true, .alertThirdButtonReturn, .recordAnyway),
            (true, .alertFirstButtonReturn, .useHEVC),
        ]
        for (supported, response, expected) in cases {
            let warning = RecordingEncoderWarning(
                dimensions: RecordingVideoDimensions(w: 5120, h: 2880), fps: 60, codec: .h264, canUseHEVC: supported
            )
            let displayed = expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel)
            let task = Task { await coordinator.chooseEncoder(for: warning, sessionToken: token) }
            await fulfillment(of: [displayed], timeout: 3)
            let sheet = try XCTUnwrap(panel.attachedSheet)
            XCTAssertNil(NSApp.modalWindow)
            panel.endSheet(sheet, returnCode: response)
            let choice = await task.value
            XCTAssertEqual(choice, expected)
        }
        XCTAssertEqual(settings.recordingVideoCodec, .h264)
        XCTAssertEqual(panel.toolbarState.codec, .h264)
    }

    func testEncoderConfirmationRejectsAnExplicitMicrophoneRemovedDuringTheSheet() async throws {
        let cases: [(NSApplication.ModalResponse, Bool, RecordingEncoderWarning.Choice)] = [
            (.alertFirstButtonReturn, false, .cancel), (.alertThirdButtonReturn, false, .cancel),
            (.alertFirstButtonReturn, true, .useHEVC), (.alertThirdButtonReturn, true, .recordAnyway),
            (.alertSecondButtonReturn, false, .cancel),
        ]
        for (response, connected, expected) in cases {
            let settings = try makeSettings()
            settings.warnAboutLowDiskSpace = false
            let selected = CaptureDeviceDescriptor(id: "A", name: "Selected", isBuiltIn: false)
            let other = CaptureDeviceDescriptor(id: "B", name: "System default", isBuiltIn: true)
            let inputs = OSAllocatedUnfairLock(initialState: [selected, other])
            let catalog = CaptureDeviceCatalog(notificationCenter: NotificationCenter()) {
                CaptureDeviceSnapshot(
                    microphones: inputs.withLock { $0 }, defaultMicrophoneID: other.id,
                    cameras: [], camerasIncludingContinuity: []
                )
            }
            _ = await catalog.snapshotAsync()
            let coordinator = RecordingCoordinator(settings: settings, cameraManager: CameraManager(deviceCatalog: catalog))
            defer { coordinator.hideRecordingUIForTesting() }
            let panel = try openSetup(coordinator, area: CGRect(x: 120, y: 120, width: 360, height: 240))
            panel.toolbarState.markUserModifiedMicSelection()
            panel.toolbarState.micEnabled = true
            panel.toolbarState.selectedMicID = selected.id
            let displayed = expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel)
            var failures = 0
            coordinator.showRecordingFailureForTesting = { failures += 1 }
            var choice: RecordingEncoderWarning.Choice?
            coordinator.stubRecorderStart { [weak coordinator] config, _, _ in
                let owner = try XCTUnwrap(coordinator)
                XCTAssertTrue(config.captureMicrophone)
                XCTAssertEqual(config.microphoneDeviceID, selected.id)
                owner.recorder.state = .preparing
                defer { owner.recorder.state = .idle }
                let warning = RecordingEncoderWarning(
                    dimensions: RecordingVideoDimensions(w: 5120, h: 2880), fps: 60, codec: .h264, canUseHEVC: true
                )
                choice = await owner.chooseEncoder(for: warning, sessionToken: owner.recordingSessionTokenForTesting)
                throw warning
            }
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            let task = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
            await fulfillment(of: [displayed], timeout: 3)
            if !connected { inputs.withLock { $0 = [other] } }
            panel.endSheet(try XCTUnwrap(panel.attachedSheet), returnCode: response)
            await task.value
            XCTAssertEqual(choice, expected)
            XCTAssertEqual(failures, !connected && response != .alertSecondButtonReturn ? 1 : 0)
            XCTAssertEqual(panel.state.phase, .setup)
        }
    }

    func testUseHEVCOnceExportsHEVCAndTheNextRecordingUsesTheH264Preference() async throws {
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        settings.recordingVideoCodec = .h264
        settings.recordingCompletion = .save
        let folder = try makeExportFolder()
        settings.setExportLocation(folder)
        let coordinator = RecordingCoordinator(settings: settings)
        var sources: [URL] = []
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
            for source in sources { try? FileManager.default.removeItem(at: source) }
        }
        var requests: [VideoCodec] = []
        coordinator.startRecorder = { [weak coordinator] config, _, _, canStart, choose in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            requests.append(config.codec)
            let first = requests.count == 1
            let codec = try await RecordingEncoderWarning.resolve(
                config: config, dimensions: .init(w: 5120, h: 2880),
                supportsHardware: { _, _, codec in !first || codec == .hevc }, choose: choose
            )
            XCTAssertTrue(canStart())
            let source = try RecordingVideoFixture.make(codec: codec == .hevc ? .hevc : .h264)
            sources.append(source)
            owner.stopRecorderForTesting = { [weak owner] in
                owner?.recorder.state = .idle
                return RecordingResult(fileURL: source, duration: 0.4, format: .video, size: .zero)
            }
            owner.recorder.state = .recording
            return codec
        }
        let exports = OSAllocatedUnfairLock(initialState: [VideoCodec]())
        let export = coordinator.exportRecordingArtifact
        coordinator.exportRecordingArtifact = { source, options, progress in
            exports.withLock { $0.append(options.codec) }
            return try await export(source, options, progress)
        }
        var saved = Set<URL>()
        for expected in [VideoCodec.hevc, .h264] {
            let panel = try openSetup(coordinator)
            XCTAssertEqual(panel.toolbarState.codec, .h264)
            let displayed = expected == .hevc
                ? expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel) : nil
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
            if let displayed {
                await fulfillment(of: [displayed], timeout: 3)
                let sheet = try XCTUnwrap(panel.attachedSheet)
                panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            }
            await startup.value
            XCTAssertEqual(coordinator.recorder.state, .recording)
            XCTAssertEqual(coordinator.resolvedExportCodec(), expected)
            XCTAssertEqual(settings.recordingVideoCodec, .h264)
            XCTAssertEqual(panel.toolbarState.codec, .h264)
            let stopped = expectation(description: "Published the selected codec")
            coordinator.stopRecording { stopped.fulfill() }
            await fulfillment(of: [stopped], timeout: 10)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, saved.count + 1)
            let movie = try XCTUnwrap(Set(files).subtracting(saved).first)
            XCTAssertEqual(movie.pathExtension, "mp4")
            saved.insert(movie)
            let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
            let descriptions = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            let subtype = CMFormatDescriptionGetMediaSubType(try XCTUnwrap(descriptions.first))
            XCTAssertEqual(subtype, expected == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
        }
        XCTAssertEqual(requests, [.h264, .h264])
        XCTAssertEqual(exports.withLock { $0 }, [.hevc, .h264])
        XCTAssertEqual(settings.recordingVideoCodec, .h264)
    }

    func testEscapeInTeleprompterCancelsOnlyTheRecordingEncoderSheetAfterModalAndIMEChecks() async throws {
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try openSetup(coordinator)
        coordinator.toggleTeleprompter()
        let prompt = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        let displayed = expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel)
        coordinator.stubRecorderStart { [weak coordinator] config, _, _ in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            defer { owner.recorder.state = .idle }
            _ = try await RecordingEncoderWarning.resolve(
                config: config, dimensions: .init(w: 5120, h: 2880), supportsHardware: { _, _, _ in false }
            ) { warning in
                let choice = await owner.chooseEncoder(for: warning, sessionToken: owner.recordingSessionTokenForTesting)
                XCTAssertEqual(choice, .cancel)
                return choice
            }
            XCTFail("The encoder warning was accepted")
        }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        let task = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await fulfillment(of: [displayed], timeout: 3)
        let sheet = try XCTUnwrap(panel.attachedSheet)
        let monitor = coordinator.escapeMonitorForTesting
        prompt.state.isEditing = true
        prompt.makeKey()
        monitor.keyWindowProvider = { [weak prompt] in prompt }
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: prompt.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        monitor.isIMEComposing = { true }
        XCTAssertNotNil(monitor.handleLocalEvent(escape))
        monitor.isIMEComposing = { false }
        let other = NSPanel()
        let modal = NSApp.beginModalSession(for: other)
        XCTAssertNotNil(monitor.handleLocalEvent(escape))
        NSApp.endModalSession(modal)
        let externalSheet = NSPanel()
        let dismissed = expectation(description: "External sheet closed")
        other.beginSheet(externalSheet) { _ in dismissed.fulfill() }
        XCTAssertTrue(other.attachedSheet === externalSheet)
        XCTAssertNotNil(monitor.handleLocalEvent(escape))
        other.endSheet(externalSheet)
        await fulfillment(of: [dismissed], timeout: 3)
        other.orderOut(nil)
        prompt.makeKey()
        XCTAssertTrue(panel.attachedSheet === sheet)
        let closed = expectation(forNotification: NSWindow.didEndSheetNotification, object: panel)
        let forwarded = monitor.handleLocalEvent(escape)
        XCTAssertNil(forwarded)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: 53, isRepeat: true), .swallow)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: 53, isRepeat: false), .swallow)
        await fulfillment(of: [closed], timeout: 3)
        if let stale = panel.attachedSheet { panel.endSheet(stale, returnCode: .cancel) }
        await task.value
        XCTAssertFalse(task.isCancelled)
        XCTAssertNil(panel.attachedSheet)
        XCTAssertTrue(coordinator.toolbarWindowForTesting === panel)
        XCTAssertEqual(panel.state.phase, .setup)
        XCTAssertTrue(prompt.state.isEditing)
        XCTAssertTrue(coordinator.teleprompterWindowForTesting === prompt)
    }

    func testTeleprompterEscapeWinsOverAQueuedEncoderConfirmationWithoutCancellingTheNextSheet() async throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try openSetup(coordinator)
        coordinator.toggleTeleprompter()
        let prompt = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        let monitor = coordinator.escapeMonitorForTesting
        monitor.keyWindowProvider = { [weak prompt] in prompt }
        monitor.isIMEComposing = { false }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: prompt.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        let warning = RecordingEncoderWarning(
            dimensions: .init(w: 5120, h: 2880), fps: 60, codec: .h264, canUseHEVC: true
        )
        let token = coordinator.recordingSessionTokenForTesting
        enum Press: CaseIterable { case local, global, globalThenRefocus, globalThenIME, globalThenOtherSheet, none }
        for press in Press.allCases {
            let displayed = expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel)
            let task = Task { await coordinator.chooseEncoder(for: warning, sessionToken: token) }
            await fulfillment(of: [displayed], timeout: 3)
            let sheet = try XCTUnwrap(panel.attachedSheet)
            var delivery: Task<Void, Never>?
            switch press {
            case .local:
                XCTAssertNil(monitor.handleLocalEvent(event))
                XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: 53, isRepeat: false), .swallow)
            case .global, .globalThenRefocus, .globalThenIME, .globalThenOtherSheet:
                let other = press == .globalThenOtherSheet ? NSPanel() : nil
                other?.orderFront(nil)
                delivery = try XCTUnwrap(monitor.handleGlobalEvent(event))
                if press == .globalThenRefocus {
                    monitor.keyWindowProvider = { [weak sheet] in sheet }
                    await delivery?.value
                    monitor.keyWindowProvider = { [weak prompt] in prompt }
                }
                if press == .globalThenIME { monitor.isIMEComposing = { true } }
                if let other {
                    let externalSheet = NSPanel()
                    let closed = expectation(description: "External sheet closed")
                    other.beginSheet(externalSheet) { _ in closed.fulfill() }
                    XCTAssertTrue(other.attachedSheet === externalSheet)
                    await delivery?.value
                    XCTAssertTrue(other.attachedSheet === externalSheet)
                    XCTAssertTrue(panel.attachedSheet === sheet)
                    other.endSheet(externalSheet)
                    await fulfillment(of: [closed], timeout: 3)
                    other.orderOut(nil)
                }
            case .none: break
            }
            // AppKit can deliver the click before the task ending the sheet gets a turn.
            if panel.attachedSheet === sheet { panel.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            let choice = await task.value
            await delivery?.value
            monitor.isIMEComposing = { false }
            let accept = press == .none || press == .globalThenIME || press == .globalThenOtherSheet
            XCTAssertEqual(choice, accept ? .useHEVC : .cancel, "\(press)")
            XCTAssertFalse(task.isCancelled)
            XCTAssertTrue(coordinator.cockpitPanelForTesting === panel)
        }
    }

    func testStoppingDuringEncoderConfirmationCancelsStartupAndDismissesTheSheet() async throws {
        try await checkEncoderStartupCancellation(.stop)
    }

    func testEscapeAfterEncoderSheetDetachesCancelsStartupBeforeTheChoiceResumes() async throws {
        try await checkEncoderStartupCancellation(.localAfterClick)
        try await checkEncoderStartupCancellation(.globalAfterClick)
    }

    private enum EncoderCancellation { case stop, localAfterClick, globalAfterClick }

    private func checkEncoderStartupCancellation(_ action: EncoderCancellation) async throws {
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = true
        let coordinator = RecordingCoordinator(settings: settings)
        let arbiter = OverlaySessionArbiter()
        coordinator.overlaySessionArbiter = arbiter
        var installations = 0
        coordinator.installKeyPressMonitor = { [weak coordinator] _ in
            XCTAssertEqual(coordinator?.recorder.state, .recording)
            installations += 1
        }
        coordinator.preflightKeyPressPermissionForTesting = { .showOverlay }
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try openSetup(coordinator)
        coordinator.toggleTeleprompter()
        let prompt = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        let displayed = expectation(forNotification: NSWindow.willBeginSheetNotification, object: panel)
        coordinator.stubRecorderStart { [weak coordinator] _, _, _ in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            defer { owner.recorder.state = .idle }
            let warning = RecordingEncoderWarning(
                dimensions: RecordingVideoDimensions(w: 5120, h: 2880), fps: 60, codec: .h264, canUseHEVC: true
            )
            let choice = await owner.chooseEncoder(for: warning, sessionToken: owner.recordingSessionTokenForTesting)
            XCTAssertEqual(choice, .cancel)
            // A cancellation-aware dependency can also return normally after unwinding.
            XCTAssertTrue(Task.isCancelled)
        }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await fulfillment(of: [displayed], timeout: 3)
        XCTAssertEqual(panel.state.phase, .starting)
        XCTAssertTrue(coordinator.cockpitPanelForTesting === panel)
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
        XCTAssertNil(arbiter.acquire(kind: .ocrSelection, onPreempt: {}))
        XCTAssertFalse(panel.state.isStopControlDisabled)
        XCTAssertTrue(panel.state.isActionControlsDisabled)
        let monitor = coordinator.escapeMonitorForTesting
        XCTAssertTrue(monitor.isRoutingActive)
        monitor.keyWindowProvider = { [weak panel] in panel?.attachedSheet }
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: 53, isRepeat: false), .passThrough)
        XCTAssertNotNil(panel.attachedSheet)
        XCTAssertNotNil(coordinator.keyPressOverlayWindowForTesting)
        if action == .stop {
            coordinator.stopRecording()
            XCTAssertTrue(startup.isCancelled)
            if !startup.isCancelled, let stale = panel.attachedSheet {
                panel.endSheet(stale, returnCode: .alertFirstButtonReturn)
            }
        } else {
            let sheet = try XCTUnwrap(panel.attachedSheet)
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: prompt.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
            ))
            monitor.keyWindowProvider = { [weak prompt] in prompt }
            monitor.isIMEComposing = { false }
            panel.endSheet(sheet, returnCode: .alertThirdButtonReturn)
            XCTAssertNil(sheet.sheetParent)
            if action == .localAfterClick {
                XCTAssertNil(monitor.handleLocalEvent(event))
                XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: 53, isRepeat: false), .swallow)
            } else {
                let delivery = try XCTUnwrap(monitor.handleGlobalEvent(event))
                await delivery.value
            }
        }
        await startup.value
        XCTAssertTrue(startup.isCancelled)
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertEqual(coordinator.recorder.state, .idle)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
        XCTAssertNil(coordinator.keyPressOverlayWindowForTesting)
        XCTAssertFalse(prompt.isVisible)
        XCTAssertNil(coordinator.teleprompterWindowForTesting)
        XCTAssertNil(coordinator.selectedTargetForTesting)
        XCTAssertNil(arbiter.activeKind)
        XCTAssertEqual(settings.recordingVideoCodec, .h264)
        XCTAssertEqual(installations, 0)
        try await assertCanRecordAgain(coordinator)
        XCTAssertEqual(installations, 1)
    }

    func testVideoLossOffersIgnoreAndStopWithoutHidingAnAudioWarning() throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try showActivePanel(coordinator)
        coordinator.recorder.onVideoFrameLoss?()
        let warning = try XCTUnwrap(panel.state.activeWarning)
        XCTAssertEqual(warning.message, String(localized: "Video frames dropped"))
        XCTAssertEqual(warning.orderedActions.map(\.title), [String(localized: "Ignore"), String(localized: "Stop")])
        warning.orderedActions[0].perform()
        XCTAssertNil(panel.state.activeWarning)
        coordinator.showAudioWarningForTesting(.microphoneStopped)
        coordinator.recorder.onVideoFrameLoss?()
        XCTAssertEqual(panel.state.activeWarning?.message, String(localized: "Microphone disconnected"))
        try XCTUnwrap(panel.state.activeWarning).orderedActions[0].perform()
        XCTAssertNil(panel.state.activeWarning)
        coordinator.recorder.onVideoFrameLoss?()
        XCTAssertNil(panel.state.activeWarning)
    }

    func testFrameLossWaitsForAudioAndOnlyResurfacesUntilIgnored() throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        defer { coordinator.hideRecordingUIForTesting() }
        for videoFirst in [false, true] {
            let panel = try showActivePanel(coordinator)
            if videoFirst { coordinator.recorder.onVideoFrameLoss?() }
            let interrupted = panel.state.activeWarning
            coordinator.showAudioWarningForTesting(.microphoneStopped)
            if !videoFirst { coordinator.recorder.onVideoFrameLoss?() }
            let audio = try XCTUnwrap(panel.state.activeWarning)
            XCTAssertEqual(audio.message, String(localized: "Microphone disconnected"))
            interrupted?.orderedActions[0].perform()
            XCTAssertEqual(panel.state.activeWarning?.id, audio.id)
            audio.orderedActions[0].perform()
            let video = try XCTUnwrap(panel.state.activeWarning)
            XCTAssertEqual(video.message, String(localized: "Video frames dropped"))
            video.orderedActions[0].perform()
            coordinator.recorder.onVideoFrameLoss?()
            XCTAssertNil(panel.state.activeWarning)
            coordinator.hideRecordingUIForTesting()
        }
    }

    private func showActivePanel(_ coordinator: RecordingCoordinator) throws -> RecordingCockpitPanel {
        let panel = try openSetup(coordinator)
        panel.setPhase(.active)
        return panel
    }

    func testPendingFrameLossAndOldWarningActionsNeverAffectTheNextRecording() throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        defer { coordinator.hideRecordingUIForTesting() }
        let original = try showActivePanel(coordinator)
        coordinator.showAudioWarningForTesting(.microphoneStopped)
        coordinator.recorder.onVideoFrameLoss?()
        let stale = try XCTUnwrap(original.state.activeWarning)
        coordinator.hideRecordingUIForTesting()
        let current = try showActivePanel(coordinator)
        coordinator.showAudioWarningForTesting(.systemAudioStopped)
        let audio = try XCTUnwrap(current.state.activeWarning)
        stale.orderedActions[0].perform()
        XCTAssertEqual(current.state.activeWarning?.id, audio.id)
        audio.orderedActions[0].perform()
        XCTAssertNil(current.state.activeWarning)
        coordinator.recorder.onVideoFrameLoss?()
        XCTAssertEqual(current.state.activeWarning?.message, String(localized: "Video frames dropped"))
    }

    func testConsumedEscapeWinsAtTheDiskCheckBoundary() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let area = CGRect(x: 100, y: 120, width: 350, height: 230)
        for countdown in [false, true] {
            for confirmed in [false, true] {
                let settings = try makeSettings()
                settings.showCountdown = countdown
                let coordinator = RecordingCoordinator(settings: settings)
                let arbiter = OverlaySessionArbiter()
                coordinator.overlaySessionArbiter = arbiter
                defer {
                    coordinator.hideRecordingUIForTesting()
                    arbiter.release(arbiter.activeHandle)
                }
                let panel = try openSetup(coordinator, area: area, screen: screen)
                let closed = expectation(forNotification: NSWindow.willCloseNotification, object: panel)
                let monitor = coordinator.escapeMonitorForTesting
                monitor.isModalOrSheetActive = { false }
                monitor.isIMEComposing = { false }
                coordinator.stubRecorderStart { _, _, _ in
                    XCTFail("A consumed Escape cannot start a recording")
                    throw CancellationError()
                }
                coordinator.preflightLowDiskConfirmationAsyncForTesting = {
                    XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: 53, isRepeat: false), .consumeAndCancel)
                    XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: 53, isRepeat: false), .swallow)
                    return confirmed
                }
                coordinator.startRecordingForTesting(panel.toolbarState.request())
                let task = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
                await task.value
                await fulfillment(of: [closed], timeout: 3)
                XCTAssertNil(coordinator.cockpitPanelForTesting)
                XCTAssertNil(coordinator.selectedTargetForTesting)
                XCTAssertFalse(coordinator.isStartingRecording)
                XCTAssertNil(arbiter.activeKind)
                XCTAssertTrue(coordinator.startRecordingFlow(withSelectedArea: area, screen: screen))
                XCTAssertNotNil(coordinator.toolbarWindowForTesting)
            }
        }
    }

    func testObservedEscapeCannotBeOvertakenByAReadyToolbarRequestOrDiskResult() async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        let screen = try XCTUnwrap(NSScreen.main)
        let area = CGRect(x: 100, y: 120, width: 350, height: 230)
        for priority in ["escape", "modal", "composition"] {
            for duringDiskCheck in [false, true] {
                let coordinator = RecordingCoordinator(settings: try makeSettings())
                defer { coordinator.hideRecordingUIForTesting() }
                let panel = try openSetup(coordinator, area: area, screen: screen)
                let monitor = coordinator.escapeMonitorForTesting
                monitor.isIMEComposing = { false }
                monitor.isModalOrSheetActive = { false }
                var delivery: Task<Void, Never>?
                func observe() {
                    delivery = monitor.handleGlobalEvent(event)
                    monitor.isIMEComposing = { priority == "composition" }
                    monitor.isModalOrSheetActive = { priority == "modal" }
                }
                var checked = false
                coordinator.stubRecorderStart { _, _, _ in
                    XCTFail("The disk check always declines")
                    throw CancellationError()
                }
                if duringDiskCheck {
                    coordinator.preflightLowDiskConfirmationAsyncForTesting = {
                        checked = true
                        observe()
                        return false
                    }
                } else {
                    coordinator.preflightLowDiskConfirmationForTesting = {
                        checked = true
                        return false
                    }
                    observe()
                }
                // Deliver the same callback as an already queued device result, without yielding.
                coordinator.startRecordingForTesting(panel.toolbarState.request())
                await coordinator.recordingStartupTaskForTesting?.value
                let routing = try XCTUnwrap(delivery)
                await routing.value
                XCTAssertEqual(checked, duringDiskCheck || priority != "escape")
                XCTAssertEqual(coordinator.toolbarWindowForTesting === panel, priority != "escape")
                XCTAssertEqual(coordinator.selectedTargetForTesting == nil, priority == "escape")
                XCTAssertFalse(coordinator.isStartingRecording)
            }
        }
    }

    func testObservedEscapeRechecksModalAndInputPriorityWithoutCancellingPendingWork() async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        var consumed = 0
        var routed = 0
        let monitor = RecordingEscapeMonitor(onConsume: { consumed += 1 }) { routed += 1 }
        monitor.start()
        defer { monitor.stop() }
        for modal in [false, true] {
            for composing in [false, true] {
                monitor.isModalOrSheetActive = { false }
                monitor.isIMEComposing = { false }
                let previous = routed
                let delivery = try XCTUnwrap(monitor.handleGlobalEvent(event))
                monitor.isModalOrSheetActive = { modal }
                monitor.isIMEComposing = { composing }
                await delivery.value
                XCTAssertEqual(consumed, 0)
                XCTAssertEqual(routed, previous + (modal || composing ? 0 : 1))
            }
        }
        monitor.isModalOrSheetActive = { false }
        monitor.isIMEComposing = { false }
        let stale = try XCTUnwrap(monitor.handleGlobalEvent(event))
        monitor.stop()
        monitor.start()
        await stale.value
        XCTAssertEqual(routed, 1)
        XCTAssertEqual(consumed, 0)

        let first = try XCTUnwrap(monitor.handleGlobalEvent(event))
        let second = try XCTUnwrap(monitor.handleGlobalEvent(event))
        await first.value
        await second.value
        XCTAssertEqual(routed, 3, "Two independent presses must exit two secondary modes")
        XCTAssertEqual(consumed, 0)
    }

    func testObservedEscapeBeatsStartupFailureUnlessInputTakesPriority() async throws {
        enum StartupFailure: Error { case unavailable }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        for composing in [false, true] {
            let settings = try makeSettings()
            settings.warnAboutLowDiskSpace = false
            settings.recordingMicEnabled = false
            let coordinator = RecordingCoordinator(settings: settings)
            let arbiter = OverlaySessionArbiter()
            coordinator.overlaySessionArbiter = arbiter
            defer {
                coordinator.hideRecordingUIForTesting()
                arbiter.release(arbiter.activeHandle)
            }
            let panel = try openSetup(coordinator, area: CGRect(x: 100, y: 120, width: 350, height: 230))
            let monitor = coordinator.escapeMonitorForTesting
            monitor.isModalOrSheetActive = { false }
            monitor.isIMEComposing = { false }
            var delivery: Task<Void, Never>?
            var warned = false
            coordinator.showRecordingFailureForTesting = { warned = true }
            coordinator.stubRecorderStart { _, _, _ in
                delivery = monitor.handleGlobalEvent(event)
                monitor.isIMEComposing = { composing }
                throw StartupFailure.unavailable
            }
            coordinator.startRecordingForTesting(panel.toolbarState.request())
            let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
            await startup.value
            let routed = try XCTUnwrap(delivery)
            await routed.value
            XCTAssertEqual(warned, composing)
            XCTAssertEqual(coordinator.toolbarWindowForTesting === panel, composing)
            XCTAssertEqual(coordinator.selectedTargetForTesting != nil, composing)
            XCTAssertEqual(arbiter.activeKind == .recordingPreFlight, composing)
            XCTAssertFalse(coordinator.isStartingRecording)
        }
    }

    func testOnlyTheCurrentWarningCanStopOnceWithFrameLossPendingOrVisible() async throws {
        for stopFromAudio in [true, false] {
            let coordinator = RecordingCoordinator(settings: try makeSettings())
            defer {
                coordinator.recorder.state = .idle
                coordinator.hideRecordingUIForTesting()
            }
            let old = try showActivePanel(coordinator)
            coordinator.recorder.onVideoFrameLoss?()
            let previous = try XCTUnwrap(old.state.activeWarning)
            coordinator.hideRecordingUIForTesting()

            let panel = try showActivePanel(coordinator)
            coordinator.recorder.state = .recording
            coordinator.recorder.onVideoFrameLoss?()
            let replaced = try XCTUnwrap(panel.state.activeWarning)
            coordinator.showAudioWarningForTesting(.microphoneStopped)
            let audio = try XCTUnwrap(panel.state.activeWarning)
            if !stopFromAudio { audio.orderedActions[0].perform() }
            let current = try XCTUnwrap(panel.state.activeWarning)
            XCTAssertEqual(current.message, stopFromAudio
                           ? String(localized: "Microphone disconnected") : String(localized: "Video frames dropped"))
            var stops = 0
            let finished = expectation(description: "The current warning stopped capture")
            coordinator.stopRecorderForTesting = { [weak coordinator] in
                stops += 1
                XCTAssertNil(panel.state.activeWarning)
                coordinator?.recorder.state = .idle
                throw RecordingError.noFramesCaptured
            }
            coordinator.showRecordingFailureForTesting = {
                if stops == 1 { finished.fulfill() }
            }
            previous.orderedActions[1].perform()
            replaced.orderedActions[1].perform()
            if !stopFromAudio { audio.orderedActions[1].perform() }
            XCTAssertEqual(panel.state.activeWarning?.id, current.id)
            current.orderedActions[1].perform()
            current.orderedActions[1].perform()
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(stops, 1)
            XCTAssertNil(coordinator.cockpitPanelForTesting)
        }
    }

    func testPreflightLocksSelectionAndCursorBeforeWaitingForCapacity() async throws {
        let settings = try makeSettings()
        settings.showCursor = true
        let coordinator = RecordingCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 105, y: 112, width: 321, height: 247)
        let entered = expectation(description: "Waiting for disk")
        let release = DispatchSemaphore(value: 0)
        let export = settings.exportLocation
        coordinator.preflightAvailableBytes = { url in
            if url == export {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return .max
        }
        defer {
            release.signal()
            coordinator.hideRecordingUIForTesting()
        }
        var started: RecordingConfig?
        coordinator.stubRecorderStart { config, _, _ in started = config }
        let panel = try openSetup(coordinator, area: rect, screen: screen)
        let border = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let staleDrag = try XCTUnwrap(border.onSelectionRectChangeEnded)
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        let task = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(border.ignoresMouseEvents)
        let moved = CGRect(x: 204, y: 340, width: 430, height: 300)
        staleDrag(moved.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY))
        settings.showCursor = false
        settings.highlightClicks = true
        release.signal()
        await task.value
        let config = try XCTUnwrap(started)
        XCTAssertTrue(config.showCursor)
        XCTAssertNil(coordinator.clickHighlightWindowForTesting)
        let target = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        XCTAssertEqual(config.target, .displayArea(displayID: screen.displayID, rect: target))
    }

    func testAbortingPreflightRestoresInteractiveSelectionAndRejectsTheOldDrag() async throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        let screen = try XCTUnwrap(NSScreen.main)
        defer { coordinator.hideRecordingUIForTesting() }
        let panel = try openSetup(coordinator, area: CGRect(x: 110, y: 110, width: 330, height: 250), screen: screen)
        let original = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        let stale = try XCTUnwrap(original.onSelectionRectChangeEnded)
        coordinator.preflightLowDiskConfirmationAsyncForTesting = { false }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertEqual(panel.state.phase, .setup)
        let restored = try XCTUnwrap(coordinator.selectionBorderWindowForTesting)
        XCTAssertFalse(restored.ignoresMouseEvents)
        let drag = try XCTUnwrap(restored.onSelectionRectChangeEnded)
        let rect = CGRect(x: 130, y: 123, width: 360, height: 264)
        drag(rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY))
        stale(rect.offsetBy(dx: screen.frame.minX + 90, dy: screen.frame.minY))
        coordinator.preflightLowDiskConfirmationAsyncForTesting = { true }
        var target: RecordingTarget?
        coordinator.stubRecorderStart { config, _, _ in target = config.target }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value
        let expected = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        XCTAssertEqual(target, .displayArea(displayID: screen.displayID, rect: expected))
    }

    func testEscapeDuringPreparationBlocksOCRUntilTheStreamHasUnwound() async throws {
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        let coordinator = RecordingCoordinator(settings: settings)
        let arbiter = OverlaySessionArbiter()
        coordinator.overlaySessionArbiter = arbiter
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            arbiter.release(arbiter.activeHandle)
        }
        let panel = try openSetup(coordinator, area: CGRect(x: 100, y: 120, width: 350, height: 230))
        coordinator.toggleTeleprompter()
        let prompt = try XCTUnwrap(coordinator.teleprompterWindowForTesting)
        prompt.state.isEditing = true
        let entered = expectation(description: "Preparing stream")
        let cancelled = expectation(description: "Escape cancelled the preparation")
        let pair = AsyncStream<Void>.makeStream()
        coordinator.stubRecorderStart { [weak coordinator] _, _, _ in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            defer { owner.recorder.state = .idle }
            entered.fulfill()
            await withTaskCancellationHandler {
                for await _ in pair.stream { break }
            } onCancel: {
                cancelled.fulfill()
            }
            XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
            XCTAssertTrue(Task.isCancelled)
            try Task.checkCancellation()
        }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(panel.state.phase, .starting)
        XCTAssertTrue(coordinator.cockpitPanelForTesting === panel)
        XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
        XCTAssertNil(arbiter.acquire(kind: .ocrSelection, onPreempt: {}))
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        let monitor = coordinator.escapeMonitorForTesting
        let forwarded = monitor.handleLocalEvent(event)
        XCTAssertNil(forwarded)
        if forwarded != nil { coordinator.stopRecording() }
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: true, keyCode: 53, isRepeat: true), .swallow)
        XCTAssertEqual(monitor.handleKeyEvent(isKeyDown: false, keyCode: 53, isRepeat: false), .swallow)
        await fulfillment(of: [cancelled], timeout: 3)
        pair.continuation.finish()
        await startup.value
        XCTAssertFalse(coordinator.isStartingRecording)
        XCTAssertFalse(monitor.isRoutingActive)
        XCTAssertFalse(prompt.isVisible)
        XCTAssertNil(coordinator.teleprompterWindowForTesting)
        XCTAssertNil(coordinator.selectedTargetForTesting)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
        XCTAssertNil(arbiter.activeKind)
        try await assertCanRecordAgain(coordinator)
        XCTAssertNotNil(arbiter.acquire(kind: .ocrSelection, onPreempt: {}))
    }

    func testKeyHUDDoesNotListenUntilCaptureIsActive() async throws {
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        settings.showKeyPressesWhileRecording = true
        let coordinator = RecordingCoordinator(settings: settings)
        let arbiter = OverlaySessionArbiter()
        coordinator.overlaySessionArbiter = arbiter
        var monitor: KeyPressMonitor?
        coordinator.installKeyPressMonitor = { monitor = $0 }
        coordinator.preflightKeyPressPermissionForTesting = { .showOverlay }
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }
        let panel = try openSetup(coordinator, area: CGRect(x: 120, y: 120, width: 360, height: 260))
        coordinator.stubRecorderStart { [weak coordinator] _, _, _ in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            let hud = try XCTUnwrap(owner.keyPressOverlayWindowForTesting)
            XCTAssertGreaterThan(hud.windowNumber, 0)
            XCTAssertNil(monitor)
            monitor?.onKeyDisplayDetailed?("Before", false)
            await Task.yield()
            XCTAssertTrue(hud.contentView?.subviews.isEmpty == true)
            owner.recorder.state = .recording
        }
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value
        XCTAssertEqual(panel.state.phase, .active)
        XCTAssertNil(arbiter.activeKind)
        XCTAssertFalse(coordinator.escapeMonitorForTesting.isRoutingActive)
        let hud = try XCTUnwrap(coordinator.keyPressOverlayWindowForTesting)
        XCTAssertTrue(hud.contentView?.subviews.isEmpty == true)
        let active = try XCTUnwrap(monitor)
        active.onKeyDisplayDetailed?("After", false)
        await Task.yield()
        XCTAssertEqual(hud.contentView?.subviews.count, 1)
        coordinator.hideRecordingUIForTesting()
        XCTAssertNil(coordinator.keyPressOverlayWindowForTesting)
    }

    func testWriterFailureStopsEvenAfterFrameLossWasIgnoredAndAudioIsWarning() async throws {
        let coordinator = RecordingCoordinator(settings: try makeSettings())
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
        }
        let panel = try showActivePanel(coordinator)
        coordinator.recorder.state = .recording
        coordinator.recorder.onVideoFrameLoss?()
        let warning = try XCTUnwrap(panel.state.activeWarning)
        warning.orderedActions[0].perform()
        XCTAssertNil(panel.state.activeWarning)
        coordinator.showAudioWarningForTesting(.microphoneStopped)
        XCTAssertNotNil(panel.state.activeWarning)
        let stopped = expectation(description: "Terminal failure stops the session immediately")
        coordinator.stopRecorderForTesting = { [weak coordinator] in
            coordinator?.recorder.state = .idle
            stopped.fulfill()
            throw RecordingError.writerFailed(CocoaError(.fileWriteOutOfSpace))
        }
        let failed = expectation(description: "Failure is communicated after stop")
        coordinator.showRecordingFailureForTesting = { failed.fulfill() }
        let sendFailure = coordinator.recorder.writerFailureHandler()
        await sendFailure(CocoaError(.fileWriteOutOfSpace)).value
        await fulfillment(of: [stopped, failed], timeout: 2, enforceOrder: true)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
    }

    func testReplacementBetweenFinishingAndDeliveryIsNotAdopted() async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        settings.setExportLocation(folder)
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.recordingPreviewWindow?.close() }
        coordinator.exportRecordingArtifact = { _, options, _ in
            XCTFail("Never export the replacement")
            try Data([1]).write(to: options.destination)
            return options.destination
        }
        let url = folder.appendingPathComponent("original.mov")
        for duringCheck in [false, true] {
            try Data([1, 2]).write(to: url, options: .atomic)
            let result = RecordingResult(fileURL: url, duration: 1, format: .video, size: .zero)
            let replacement = Data([3, 4])
            if !duringCheck { try replacement.write(to: url, options: .atomic) }
            coordinator.preflightAvailableBytes = { _ in
                XCTAssertTrue(duringCheck)
                try? replacement.write(to: url, options: .atomic)
                return .max
            }
            let saved = await coordinator.finishRecording(result, completion: .save)
            XCTAssertNil(saved)
            XCTAssertNil(coordinator.recordingPreviewWindow)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["original.mov"])
        }
    }

    func testObservedEscapeAtCaptureActivationPreservesThePreviousTake() async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        let settings = try makeSettings()
        settings.warnAboutLowDiskSpace = false
        settings.recordingMicEnabled = false
        let coordinator = RecordingCoordinator(settings: settings)
        let arbiter = OverlaySessionArbiter()
        coordinator.overlaySessionArbiter = arbiter
        let url = try RecordingVideoFixture.make()
        let original = try Data(contentsOf: url)
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
            arbiter.release(arbiter.activeHandle)
            try? FileManager.default.removeItem(at: url)
        }
        let request = try openSetup(coordinator, area: CGRect(x: 120, y: 120, width: 360, height: 260)).toolbarState.request()
        let monitor = coordinator.escapeMonitorForTesting
        monitor.isModalOrSheetActive = { false }
        monitor.isIMEComposing = { false }
        var observed: Task<Void, Never>?
        coordinator.showRecordingFailureForTesting = { XCTFail("Cancellation must restore the take without a warning") }
        coordinator.startRecorder = { [weak coordinator] _, _, _, canStart, _ in
            let owner = try XCTUnwrap(coordinator)
            owner.recorder.state = .preparing
            defer { owner.recorder.state = .idle }
            XCTAssertTrue(canStart())
            observed = monitor.handleGlobalEvent(event)
            XCTAssertFalse(canStart())
            XCTAssertTrue(Task.isCancelled)
            XCTAssertEqual(arbiter.activeKind, .recordingPreFlight)
            XCTAssertEqual(try Data(contentsOf: url), original)
            throw CancellationError()
        }
        let previous = RecordingResult(fileURL: url, duration: 0.4, format: .video, size: .zero)
        coordinator.restartAfterStop(previous, request: request)
        let startup = try XCTUnwrap(coordinator.recordingStartupTaskForTesting)
        await startup.value
        let delivery = try XCTUnwrap(observed)
        await delivery.value
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.recordingPreviewWindow == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(coordinator.recordingPreviewWindow)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertNil(coordinator.cockpitPanelForTesting)
        XCTAssertNil(arbiter.activeKind)
    }

    func testRestartRejectsAReplacementBeforeStartingOrRestoringTheOldTake() async throws {
        let settings = try makeSettings()
        let coordinator = RecordingCoordinator(settings: settings)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        defer {
            try? FileManager.default.removeItem(at: url)
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
        }
        for replacedBeforeRestart in [true, false] {
            let request = try openSetup(coordinator, area: CGRect(x: 120, y: 120, width: 360, height: 260)).toolbarState.request()
            try Data([1, 2]).write(to: url, options: .atomic)
            let result = RecordingResult(fileURL: url, duration: 1, format: .video, size: .zero)
            let replacement = Data([7, 8, 9])
            if replacedBeforeRestart { try replacement.write(to: url, options: .atomic) }
            coordinator.preflightLowDiskConfirmationForTesting = {
                XCTAssertFalse(replacedBeforeRestart)
                try? replacement.write(to: url, options: .atomic)
                return false
            }
            let failed = expectation(description: "Mismatched take rejected")
            coordinator.showRecordingFailureForTesting = { failed.fulfill() }
            coordinator.stubRecorderStart { _, _, _ in XCTFail("No restart after cancellation") }
            coordinator.restartAfterStop(result, request: request)
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertNil(coordinator.recordingPreviewWindow)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
        }
    }

    func testFullAutoSaveDestinationKeepsTheTakeAndAllowsManualSaveAs() async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        let full = folder.appendingPathComponent("full", isDirectory: true)
        let chosen = folder.appendingPathComponent("chosen.mp4")
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: true)
        settings.setExportLocation(full)
        let coordinator = RecordingCoordinator(settings: settings)
        defer { coordinator.recordingPreviewWindow?.close() }
        let source = folder.appendingPathComponent("take.mov")
        let original = Data([1, 2, 3])
        try original.write(to: source)
        coordinator.preflightAvailableBytes = { url in
            XCTAssertEqual(url, full)
            XCTAssertFalse(Thread.isMainThread)
            return 0
        }
        coordinator.exportRecordingArtifact = { source, options, _ in
            XCTFail("A full automatic destination should be rejected before writing")
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let result = RecordingResult(fileURL: source, duration: 1, format: .video, size: .zero)
        let saved = await coordinator.finishRecording(result, completion: .save)
        XCTAssertNil(saved)
        let preview = try XCTUnwrap(coordinator.recordingPreviewWindow)
        XCTAssertEqual(preview.state.delivery.failed, .save)
        XCTAssertEqual(try Data(contentsOf: source), original)
        coordinator.exportRecordingArtifact = { source, options, _ in
            try FileManager.default.copyItem(at: source, to: options.destination)
            return options.destination
        }
        coordinator.previewSavePresentation = .init(schedule: { $0() }, chooseURL: { _ in chosen })
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: preview)
        preview.onSaveAs?()
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(try Data(contentsOf: chosen), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: full.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testLowSpaceToastIsVisibleWhileAutomaticSaveWaitsForTheExportVolume() async throws {
        try await assertLowSpaceToastDuringSave(failCopy: false)
    }

    func testAutomaticCopyFailureKeepsTheStopReasonWhileSaveWaitsForTheExportVolume() async throws {
        try await assertLowSpaceToastDuringSave(failCopy: true)
    }

    func testLateCopyFailureCannotReplaceTheNextRecordingsStopReason() async throws {
        for firstWarns in [false, true] {
            try await assertLateCopyFailure(after: .warning, firstWarns: firstWarns)
        }
    }

    func testLateCopyFailureSurvivesCancelledSetupAndStopsWithoutAVisibleWarning() async throws {
        for next in [NextRecording.cancelledSetup, .saved, .dismissedWarning] {
            for firstWarns in [false, true] {
                try await assertLateCopyFailure(after: next, firstWarns: firstWarns)
            }
        }
    }

    func testLateCopyFailureCannotReferToAReplacementAtTheSamePath() async throws {
        for firstWarns in [false, true] {
            try await assertLateCopyFailure(after: .sourceReplaced, firstWarns: firstWarns)
        }
    }

    func testOnlyTheNewerCopyFailureCanReplaceAnotherRecordingsWarning() async throws {
        for order in [[0, 1], [1, 0]] {
            let settings = try makeSettings()
            let folder = try makeExportFolder()
            settings.setExportLocation(folder)
            settings.recordingCompletion = .save
            settings.recordingAutoCopy = true
            let sources = ["first.mov", "second.mov"].map { folder.appendingPathComponent($0) }
            let gates = sources.map { _ in AsyncStream<Void>.makeStream() }
            let entered = sources.map { expectation(description: "Exporting \($0.lastPathComponent)") }
            let saved = sources.map { expectation(description: "Saved \($0.lastPathComponent)") }
            let coordinator = RecordingCoordinator(settings: settings)
            let presenter = ToastPresenter.shared
            presenter.dismissCurrent(animated: false)
            defer {
                for gate in gates { gate.continuation.finish() }
                presenter.dismissCurrent(animated: false)
                coordinator.hideRecordingUIForTesting()
                coordinator.recordingPreviewWindow?.close()
            }
            var copies: [Int] = []
            coordinator.clipboardExportDirectory = folder.appendingPathComponent("clipboard", isDirectory: true)
            coordinator.preflightAvailableBytes = { _ in .max }
            coordinator.exportRecordingArtifact = { source, options, _ in
                let index = try XCTUnwrap(sources.firstIndex(of: source))
                entered[index].fulfill()
                for await _ in gates[index].stream { break }
                try Data([UInt8(index)]).write(to: options.destination)
                return options.destination
            }
            coordinator.copyRecordingFile = { file in
                if let index = try? Data(contentsOf: file).first { copies.append(Int(index)) }
                return false
            }
            try prepareStops(coordinator, sources: sources)
            for index in sources.indices {
                coordinator.recorder.state = .recording
                coordinator.stopRecording { saved[index].fulfill() }
                await fulfillment(of: [entered[index]], timeout: 3)
            }
            gates[order[0]].continuation.finish()
            await fulfillment(of: [saved[order[0]]], timeout: 3)
            let firstWarning = try XCTUnwrap(presenter.activeToast)
            gates[order[1]].continuation.finish()
            await fulfillment(of: [saved[order[1]]], timeout: 3)
            let current = try XCTUnwrap(presenter.activeToast)
            XCTAssertEqual(copies, order)
            XCTAssertEqual(current === firstWarning, order[0] == 1)
            XCTAssertTrue(current.toastMessage.contains(String(localized: "Couldn't copy recording")))
            XCTAssertNil(coordinator.recordingPreviewWindow)
        }
    }

    func testLateSaveFailureProtectsANewerStopReasonAndNeverPublishesAReplacement() async throws {
        for secondWarns in [true, false] {
            let settings = try makeSettings()
            let folder = try makeExportFolder()
            let other = folder.appendingPathComponent("next", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            settings.setExportLocation(folder)
            settings.recordingCompletion = .save
            let first = folder.appendingPathComponent("first.mov")
            let second = folder.appendingPathComponent("second.mov")
            let replacement = Data([7, 8, 9])
            let coordinator = RecordingCoordinator(settings: settings)
            try prepareStops(coordinator, sources: [first, second])
            let presenter = ToastPresenter.shared
            let previousAnnouncement = presenter.announceAccessibility
            var notices: [String] = []
            presenter.announceAccessibility = { notices.append($0) }
            presenter.dismissCurrent(animated: false)
            let release = DispatchSemaphore(value: 0)
            defer {
                release.signal()
                presenter.announceAccessibility = previousAnnouncement
                presenter.dismissCurrent(animated: false)
                coordinator.hideRecordingUIForTesting()
                coordinator.recordingPreviewWindow?.close()
            }
            let entered = expectation(description: "First volume check blocked")
            let failed = expectation(description: "First delivery rejected")
            let saved = expectation(description: "Second save completed")
            coordinator.preflightAvailableBytes = { directory in
                if directory == folder {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 6), .success)
                }
                return .max
            }
            coordinator.exportRecordingArtifact = { source, options, _ in
                XCTAssertEqual(source, second)
                try Data([4, 5]).write(to: options.destination)
                return options.destination
            }
            coordinator.recorder.state = .recording
            coordinator.stopRecording { failed.fulfill() }
            await fulfillment(of: [entered], timeout: 3)
            try replacement.write(to: first, options: .atomic)
            settings.setExportLocation(other)
            coordinator.recorder.state = .recording
            coordinator.stopRecording(diskSpaceLow: secondWarns) { saved.fulfill() }
            await fulfillment(of: [saved], timeout: 3)
            let warning = presenter.activeToast
            let lowSpace = String(localized: "Recording stopped because your disk is almost full")
            XCTAssertEqual(warning?.toastMessage, secondWarns ? lowSpace : nil)
            release.signal()
            await fulfillment(of: [failed], timeout: 3)
            let failure = String(localized: "Recording failed")
            XCTAssertEqual(notices.last, failure)
            if secondWarns { XCTAssertTrue(presenter.activeToast === warning) }
            else { XCTAssertEqual(presenter.activeToast?.toastMessage, failure) }
            XCTAssertEqual(try Data(contentsOf: first), replacement)
            XCTAssertNil(coordinator.recordingPreviewWindow)
        }
    }

    private enum NextRecording { case cancelledSetup, saved, warning, dismissedWarning, sourceReplaced }

    private func assertLateCopyFailure(after next: NextRecording, firstWarns: Bool) async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        settings.setExportLocation(folder)
        settings.recordingCompletion = .save
        settings.recordingAutoCopy = true
        let first = folder.appendingPathComponent("first.mov")
        let second = folder.appendingPathComponent("second.mov")
        let replacement = Data([10, 11, 12, 13])
        let lowSpace = String(localized: "Recording stopped because your disk is almost full")
        let copyFailure = String(localized: "Couldn't copy recording")
        let coordinator = RecordingCoordinator(settings: settings)
        try prepareStops(coordinator, sources: [first, second])
        let presenter = ToastPresenter.shared
        let gate = AsyncStream<Void>.makeStream()
        presenter.dismissCurrent(animated: false)
        defer {
            gate.continuation.finish()
            presenter.dismissCurrent(animated: false)
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
        }
        let entered = expectation(description: "First export suspended")
        let copied = expectation(description: "First clipboard attempt failed")
        let firstSaved = expectation(description: "First save completed")
        coordinator.preflightAvailableBytes = { _ in .max }
        coordinator.clipboardExportDirectory = folder.appendingPathComponent("clipboard", isDirectory: true)
        coordinator.exportRecordingArtifact = { source, options, _ in
            if source == first {
                entered.fulfill()
                for await _ in gate.stream { break }
            }
            try Data([4, 5]).write(to: options.destination)
            return options.destination
        }
        coordinator.copyRecordingFile = { _ in
            if next == .sourceReplaced {
                do { try replacement.write(to: first, options: .atomic) }
                catch { XCTFail(error.localizedDescription) }
            }
            copied.fulfill()
            return false
        }
        coordinator.recorder.state = .recording
        coordinator.stopRecording(diskSpaceLow: firstWarns) { firstSaved.fulfill() }
        await fulfillment(of: [entered], timeout: 3)
        let original = presenter.activeToast
        XCTAssertEqual(original?.toastMessage, firstWarns ? lowSpace : nil)
        let token = coordinator.recordingSessionTokenForTesting
        settings.recordingAutoCopy = false
        switch next {
        case .cancelledSetup:
            XCTAssertEqual(try openSetup(coordinator).state.phase, .setup)
            coordinator.cancelPendingRecordingFlowForTesting()
            XCTAssertNil(coordinator.cockpitPanelForTesting)
            XCTAssertNotEqual(coordinator.recordingSessionTokenForTesting, token)
        case .saved, .warning, .dismissedWarning:
            let secondSaved = expectation(description: "Second save completed")
            coordinator.recorder.state = .recording
            coordinator.stopRecording(diskSpaceLow: next != .saved) { secondSaved.fulfill() }
            await fulfillment(of: [secondSaved], timeout: 3)
            if next != .saved {
                let toast = try XCTUnwrap(presenter.activeToast)
                XCTAssertTrue(toast !== original)
                XCTAssertEqual(toast.toastMessage, lowSpace)
            }
            if next == .dismissedWarning { presenter.dismissCurrent(animated: false) }
        case .sourceReplaced: break
        }
        let visible = presenter.activeToast
        gate.continuation.finish()
        await fulfillment(of: [copied, firstSaved], timeout: 3)
        switch next {
        case .warning, .sourceReplaced:
            XCTAssertTrue(presenter.activeToast === visible)
            if next == .sourceReplaced { XCTAssertEqual(try Data(contentsOf: first), replacement) }
        case .cancelledSetup, .saved, .dismissedWarning:
            let message = presenter.activeToast?.toastMessage ?? ""
            XCTAssertTrue(message.contains(copyFailure), "Missing copy failure after \(next), firstWarns=\(firstWarns)")
            XCTAssertEqual(message.contains(lowSpace), firstWarns && next != .dismissedWarning)
        }
        XCTAssertNil(coordinator.recordingPreviewWindow)
    }

    private func assertLowSpaceToastDuringSave(failCopy: Bool) async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        settings.setExportLocation(folder)
        settings.recordingCompletion = .save
        settings.recordingAutoCopy = failCopy
        let source = folder.appendingPathComponent("take.mov")
        try Data([1, 2, 3]).write(to: source)
        let coordinator = RecordingCoordinator(settings: settings)
        let entered = expectation(description: "Network volume recheck started")
        let release = DispatchSemaphore(value: 0)
        let lowSpace = String(localized: "Recording stopped because your disk is almost full")
        let copyFailure = String(localized: "Couldn't copy recording")
        let announced = failCopy ? expectation(description: "Clipboard failure announced") : nil
        let presenter = ToastPresenter.shared
        let previousAnnouncement = presenter.announceAccessibility
        var notices: [String] = []
        presenter.announceAccessibility = { message in
            notices.append(message)
            if message.contains(copyFailure) { announced?.fulfill() }
        }
        ToastPresenter.shared.dismissCurrent(animated: false)
        defer {
            release.signal()
            presenter.announceAccessibility = previousAnnouncement
            ToastPresenter.shared.dismissCurrent(animated: false)
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
        }
        coordinator.recorder.state = .recording
        coordinator.clipboardExportDirectory = folder.appendingPathComponent("clipboard", isDirectory: true)
        coordinator.copyRecordingFile = { _ in
            XCTAssertTrue(failCopy)
            XCTAssertEqual(presenter.activeToast?.toastMessage, lowSpace)
            return false
        }
        coordinator.stopRecorderForTesting = { [weak coordinator] in
            XCTAssertNil(ToastPresenter.shared.activeToast)
            coordinator?.recorder.state = .idle
            return RecordingResult(fileURL: source, duration: 1, format: .video, size: .zero)
        }
        coordinator.preflightAvailableBytes = { url in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(url, folder)
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            return .max
        }
        coordinator.exportRecordingArtifact = { _, options, _ in
            try Data([4, 5]).write(to: options.destination)
            return options.destination
        }
        coordinator.recorder.onDiskSpaceLow?()
        await fulfillment(of: [entered], timeout: 3)
        if let announced { await fulfillment(of: [announced], timeout: 3) }
        XCTAssertEqual(coordinator.recorder.state, .idle)
        XCTAssertNil(coordinator.recordingPreviewWindow)
        XCTAssertEqual(notices.first, lowSpace)
        let message = try XCTUnwrap(presenter.activeToast?.toastMessage)
        XCTAssertTrue(message.contains(lowSpace))
        XCTAssertEqual(message.contains(copyFailure), failCopy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: source.path)
        }, object: nil)
        release.signal()
        await fulfillment(of: [delivered], timeout: 5)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "mp4" }.count, 1)
    }

    func testAutomaticSaveChecksTheVolumeFrozenAtStop() async throws {
        let settings = try makeSettings()
        let folder = try makeExportFolder()
        let dirs = ["initial", "at-stop", "later"].map { folder.appendingPathComponent($0, isDirectory: true) }
        for dir in dirs { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        settings.setExportLocation(dirs[0])
        settings.recordingCompletion = .save
        let coordinator = RecordingCoordinator(settings: settings)
        defer {
            coordinator.recorder.state = .idle
            coordinator.hideRecordingUIForTesting()
            coordinator.recordingPreviewWindow?.close()
        }
        let checks = OSAllocatedUnfairLock(initialState: [URL]())
        coordinator.preflightAvailableBytes = { url in
            XCTAssertFalse(Thread.isMainThread)
            checks.withLock { $0.append(url) }
            return .max
        }
        let source = folder.appendingPathComponent("take.mov")
        try Data([1, 2, 3]).write(to: source)
        coordinator.stubRecorderStart { [weak coordinator] config, _, _ in
            XCTAssertEqual(config.exportDirectoryURL, dirs[0])
            coordinator?.recorder.state = .recording
        }
        coordinator.stopRecorderForTesting = { [weak coordinator] in
            settings.setExportLocation(dirs[2])
            coordinator?.recorder.state = .idle
            return RecordingResult(fileURL: source, duration: 1, format: .video, size: .zero)
        }
        coordinator.exportRecordingArtifact = { _, options, _ in
            XCTAssertTrue(checks.withLock { $0.contains(dirs[1]) })
            try Data([5, 6]).write(to: options.destination)
            return options.destination
        }
        let panel = try openSetup(coordinator, area: CGRect(x: 120, y: 120, width: 360, height: 260))
        coordinator.startRecordingForTesting(panel.toolbarState.request())
        await coordinator.recordingStartupTaskForTesting?.value
        settings.setExportLocation(dirs[1])
        XCTAssertEqual(coordinator.recorder.exportDirectoryForDiskChecks?(), dirs[1])
        let saved = expectation(description: "Automatic save completed")
        coordinator.stopRecording { saved.fulfill() }
        await fulfillment(of: [saved], timeout: 5)
        XCTAssertTrue(checks.withLock { $0.contains(dirs[0]) && $0.contains(dirs[1]) && !$0.contains(dirs[2]) })
        XCTAssertEqual(try dirs.map { try FileManager.default.contentsOfDirectory(atPath: $0.path).count }, [0, 1, 0])
    }
}
