import AppKit
import AVFoundation
import AVKit
import EditorKit
import EffectsKit
import HistoryKit
import ImageIO
@testable import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingDeliveryFlowTests: XCTestCase {
    private func fixture() async throws -> (AppSettings, URL, URL) {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        let settings = AppSettings(defaults: defaults)
        settings.recordingAutoCopy = false
        settings.historyEnabled = true
        settings.setExportLocation(folder)
        return (settings, url, folder)
    }

    func testDirectSaveCanResumeOnRelaunchWhenHistoryIsDisabled() async throws {
        let (settings, video, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.historyEnabled = false
        let size = CGSize(width: 160, height: 120)
        let profile = RecordingProfile(format: .mp4, resolution: .original, fps: 30, completion: .save)
        do {
            let capture = CaptureCoordinator(settings: settings)
            let first = RecordingCoordinator(settings: settings, recoveryDefaults: defaults)
            first.captureCoordinator = capture
            let result = RecordingResult(fileURL: video, duration: 2, format: .video, size: size)
            let card = first.makeRecordingCard(result, thumbnail: nil, pixels: size, profile: profile)
            settings.setExportLocation(video)
            await first.finishRecording(card, completion: .save, profile: profile, entryID: UUID(), screen: nil) { _ in XCTFail() }
            XCTAssertTrue(capture.hasQuickAccess)
            capture.closeAllQuickAccess()
        }
        XCTAssertEqual(InterruptedRecording.prepareUserRecovery(defaults: defaults).first?.profile, profile)
        settings.setExportLocation(folder)
        let owner = RecordingCoordinator(settings: settings, recoveryDefaults: defaults)
        for _ in 0..<2 {
            await owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in }).value
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "mp4" }.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertTrue(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
    }

    func testSealedMovieReplacedBeforeCardCreationIsNotDelivered() async throws {
        let (settings, video, folder) = try await fixture()
        let owner = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: video, duration: 2, format: .video, size: .zero)
        let replacement = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 1)
        defer { try? FileManager.default.removeItem(at: replacement) }
        let data = try Data(contentsOf: replacement)
        try data.write(to: video, options: .atomic)
        let url = await owner.exportRecording(result, destinationOverride: folder.appendingPathComponent("save.mp4"))
        XCTAssertNil(url)
        XCTAssertEqual(try Data(contentsOf: video), data)
    }

    func testRecoverySkipsBrokenTracksAndDropsOnlyConfirmedEmptyMovies() async throws {
        let (settings, video, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.historyEnabled = false
        let owner = RecordingCoordinator(settings: settings)
        let empty = folder.appendingPathComponent("empty.mov")
        let cursor = folder.appendingPathComponent("take.cursor.json")
        let camera = folder.appendingPathComponent("take.camera.mov")
        try Data().write(to: empty)
        InterruptedRecording.mark(empty, defaults: defaults)
        InterruptedRecording.awaitUserRecovery(for: empty, defaults: defaults)
        try Data("not a playable camera track".utf8).write(to: camera)
        try Data("[]".utf8).write(to: cursor)
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        await owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in }).value
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.pathExtension), ["mp4"])
        XCTAssertTrue(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
    }

    func testStopButtonCancelsPreparingUserRecording() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = RecordingCoordinator(settings: AppSettings(defaults: defaults))
        owner.recorder.state = .preparing
        let window = RecordingControlsWindow(recordingFrame: screen.visibleFrame, screen: screen,
            recorder: owner.recorder, onStop: { owner.stopRecording() }, onRestart: { XCTFail() }, onDelete: { XCTFail() })
        defer { window.close() }
        window.alphaValue = 0
        window.orderBack(nil)
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        // The leading stop button is 32 points wide, inset 12 points.
        let point = NSPoint(x: 30, y: view.bounds.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            NSApp.postEvent(event, atStart: true)
            let next = try XCTUnwrap(NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
                                                     until: .distantPast, inMode: .default, dequeue: true))
            XCTAssertEqual(next.windowNumber, window.windowNumber)
            NSApp.sendEvent(next)
        }
        await Task.yield()
        guard let error = owner.recorder.error, case RecordingError.cancelled = error else {
            return XCTFail("Stop did not cancel preparation")
        }
    }

    func testInterruptedLegacyGIFRetriesAfterUnavailableExportDirectoryAndRecoversOnce() async throws {
        let (settings, source, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(source.path, forKey: "inProgressRecordingPath")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "videoPath": source.path, "format": "gif", "recordingAreaWidth": 160, "recordingAreaHeight": 120
        ]), forKey: "inProgressRecordingDetails")
        let blocked = folder.appendingPathComponent("unavailable")
        try Data([42]).write(to: blocked)
        settings.setExportLocation(blocked)
        let store = try HistoryStore(directory: folder.appendingPathComponent("history"))
        func launch() async {
            let owner = RecordingCoordinator(settings: settings)
            owner.historyCoordinator = HistoryCoordinator(settings: settings, store: store)
            await owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in }).value
        }
        await launch()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: blocked), Data([42]))
        XCTAssertTrue(try store.fetchAll().isEmpty)
        settings.setExportLocation(folder)
        await launch()
        await launch()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let gifs = files.filter { $0.pathExtension == "gif" }
        XCTAssertEqual(gifs.count, 1)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(try XCTUnwrap(gifs.first) as CFURL, nil))
        XCTAssertGreaterThan(CGImageSourceGetCount(gif), 1)
        XCTAssertEqual(try store.fetchAll().map(\.captureMode), [.gif])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testConcurrentRecoveryKeepsOriginalGIFFrameRateAndInsertsOnce() async throws {
        let (settings, source, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = RecordingProfile(format: .gif, resolution: .gif720, fps: 10, completion: .save)
        settings.setRecordingProfile(RecordingProfile(format: .gif, resolution: .gif1920, fps: 25, completion: .preview))
        defaults.set(source.path, forKey: "inProgressRecordingPath")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "videoPath": source.path, "format": "gif", "recordingAreaWidth": 160, "recordingAreaHeight": 120,
            "profile": try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        ]), forKey: "inProgressRecordingDetails")
        let store = try HistoryStore(directory: folder.appendingPathComponent("history"))
        let owner = RecordingCoordinator(settings: settings)
        owner.historyCoordinator = HistoryCoordinator(settings: settings, store: store)
        let first = owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in })
        let second = owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in })
        let other = RecordingCoordinator(settings: settings)
        other.historyCoordinator = owner.historyCoordinator
        let third = other.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in })
        await first.value
        await second.value
        await third.value
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let gifs = files.filter { $0.pathExtension == "gif" }
        XCTAssertEqual(gifs.count, 1)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(try XCTUnwrap(gifs.first) as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 20, accuracy: 1)
        let entries = try store.fetchAll()
        XCTAssertEqual(entries.count, 1)
        let row = try XCTUnwrap(entries.first)
        let stored = store.entriesDirectory.appendingPathComponent(row.id.uuidString).appendingPathComponent(row.fullImageFileName)
        XCTAssertEqual(HistoryRecordingSource(entry: row, videoURL: stored).info?.profile, profile)
    }

    func testHistoryRetryReusesRecoveredExportAndCopiesTracksBeforeRemovingOriginals() async throws {
        let (settings, video, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fm = FileManager.default
        let cursor = folder.appendingPathComponent("take.cursor.json")
        let camera = folder.appendingPathComponent("take.camera.mov")
        try CursorTelemetry(recordingRect: .zero, reportsOnly: true).save(to: cursor)
        let cursorData = try Data(contentsOf: cursor)
        try fm.copyItem(at: video, to: camera)
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera,
                                  showsCursor: false, recordingAreaSize: CGSize(width: 160, height: 120), defaults: defaults)
        let store = try HistoryStore(directory: folder.appendingPathComponent("history"))
        let entries = store.entriesDirectory
        let owner = RecordingCoordinator(settings: settings)
        owner.historyCoordinator = HistoryCoordinator(settings: settings, store: store)
        func recover() async {
            await owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in }).value
        }
        func exports() throws -> [String] {
            try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".mp4") }
        }
        try fm.removeItem(at: entries)
        try Data([42]).write(to: URL(fileURLWithPath: entries.path))
        await recover()
        let first = try exports()
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(try store.fetchAll().isEmpty)
        XCTAssertTrue([video, cursor, camera].allSatisfy { fm.isReadableFile(atPath: $0.path) })
        try fm.removeItem(at: URL(fileURLWithPath: entries.path))
        try fm.createDirectory(at: entries, withIntermediateDirectories: false)
        await recover()
        await recover()
        XCTAssertEqual(try exports(), first)
        let rows = try store.fetchAll()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        let original = entries.appendingPathComponent(row.id.uuidString).appendingPathComponent(row.fullImageFileName)
        let history = HistoryRecordingSource(entry: row, videoURL: original)
        XCTAssertEqual(history.info?.showsCursor, false)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(history.cursorTelemetryURL)), cursorData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(history.cameraVideoURL)), try Data(contentsOf: original))
        XCTAssertTrue([video, cursor, camera].allSatisfy { !fm.fileExists(atPath: $0.path) })
    }

    func testRecoveryWithHistoryOffKeepsSeparateCameraAndCursorInAnEditableProject() async throws {
        let (settings, video, folder) = try await fixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = folder.appendingPathComponent("take.camera.mov")
        let cursor = folder.appendingPathComponent("take.cursor.json")
        let fm = FileManager.default
        try fm.copyItem(at: video, to: camera)
        try CursorTelemetry(recordingRect: .zero, reportsOnly: true).save(to: cursor)
        let cursorData = try Data(contentsOf: cursor)
        settings.historyEnabled = false
        let owner = RecordingCoordinator(settings: settings)
        let store = try HistoryStore(directory: folder.appendingPathComponent("history"))
        owner.historyCoordinator = HistoryCoordinator(settings: settings, store: store)
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        await owner.recoverInterruptedRecording(defaults: defaults, removeStale: {}, notify: { _, _ in }).value
        XCTAssertTrue(try store.fetchAll().isEmpty)
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let saved = try XCTUnwrap(files.first { $0.pathExtension == "mp4" })
        let project = try CapsoProjectBundle.loadBundle(at: saved.deletingPathExtension().appendingPathExtension("capso")).project
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(project.cameraVideoURL)), try Data(contentsOf: project.sourceVideoURL))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(project.cursorTelemetryURL)), cursorData)
        XCTAssertTrue([video, camera, cursor].allSatisfy { !fm.fileExists(atPath: $0.path) })
    }

    func testRecordingPreviewPlaysTheMovieAndRestoresAfterAnotherCapture() async throws {
        let (settings, url, _) = try await fixture()
        let capture = CaptureCoordinator(settings: settings)
        let owner = RecordingCoordinator(settings: settings)
        owner.captureCoordinator = capture
        let profile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24, completion: .preview)
        let pixels = CGSize(width: 160, height: 120)
        let result = RecordingResult(fileURL: url, duration: 2, format: .video, size: pixels)
        let card = owner.makeRecordingCard(result, thumbnail: nil, pixels: pixels, profile: profile)
        await owner.finishRecording(card, completion: .preview, profile: profile, entryID: UUID(), screen: nil) { _ in
            XCTFail("Playback should not open the editor")
        }
        defer { capture.closeAllQuickAccess() }
        let window = try XCTUnwrap(capture.resultCardWindows.first as? QuickAccessWindow)
        window.onPreview?()
        let preview = try XCTUnwrap(capture.resultCardWindows.compactMap { $0 as? QuickAccessPreviewWindow }.first)
        defer { if preview.isVisible { preview.close() } }
        let player = try XCTUnwrap((preview.contentView as? AVPlayerView)?.player)
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, url)
        XCTAssertTrue(preview.isVisible)
        capture.withQuickAccessHidden {
            XCTAssertFalse(preview.isVisible)
            XCTAssertFalse(window.isVisible)
        }
        XCTAssertTrue(preview.isVisible)
        XCTAssertTrue(window.isVisible)
        preview.close()
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(capture.resultCardWindows.count, 1)
        let exported = try await card.file()
        XCTAssertEqual(exported.pathExtension, "mp4")
    }

    func testDirectGIFUsesSelectedRateAndHistoryReexportKeepsItAfterPreferencesChange() async throws {
        let (settings, url, folder) = try await fixture()
        let capture = CaptureCoordinator(settings: settings)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.lastPathComponent))
        let coordinator = RecordingCoordinator(settings: settings, recoveryDefaults: defaults)
        coordinator.captureCoordinator = capture
        let profile = RecordingProfile(format: .gif, resolution: .gif720, fps: 10, completion: .save)
        let size = CGSize(width: 160, height: 120)
        let result = RecordingResult(fileURL: url, duration: 2, format: .gif, size: size)
        let card = coordinator.makeRecordingCard(result, thumbnail: nil, pixels: size, profile: profile)
        let id = UUID()
        await coordinator.finishRecording(card, completion: .save, profile: profile, entryID: id, screen: nil) { _ in
            XCTFail("Unexpected editor")
        }
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertTrue(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
        let file = folder.appendingPathComponent(card.fileName)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 20, accuracy: 1)

        let store = try HistoryStore(directory: folder.appendingPathComponent("history"))
        let history = HistoryCoordinator(settings: settings, store: store)
        let info = HistoryRecordingInfo(profile: profile, showsCursor: false, recordingAreaWidth: 160, recordingAreaHeight: 120)
        let task = try XCTUnwrap(history.enqueueRecording(
            url: url, mode: .gif, entryID: id, cursorTelemetryURL: nil, cameraVideoURL: nil, info: info, agentSource: nil
        ))
        let stored = await task.value
        let storedVideo = try XCTUnwrap(stored)
        let entry = try XCTUnwrap(history.entry(id: id))
        settings.setRecordingProfile(RecordingProfile(format: .gif, resolution: .gif1920, fps: 25, completion: .preview))
        let source = HistoryRecordingSource(entry: entry, videoURL: storedVideo)
        XCTAssertEqual(source.info, info)
        let snapshot = try HistoryRecordingExport(source: source, settings: settings, action: .save)
        XCTAssertEqual(snapshot.gifFrameRate, 10)
        XCTAssertEqual(snapshot.quality, .web)
        let target = folder.appendingPathComponent("reopened.gif")
        try await snapshot.render(to: target) { _ in }
        let reopened = try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(reopened), CGImageSourceGetCount(gif))
    }

    func testFailedDirectSaveRetainsMovieAndOffersWorkingRetryWithoutEncodingAgain() async throws {
        let (settings, source, folder) = try await fixture()
        let capture = CaptureCoordinator(settings: settings)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = RecordingCoordinator(settings: settings, recoveryDefaults: defaults)
        coordinator.captureCoordinator = capture
        let profile = RecordingProfile(format: .mp4, resolution: .original, fps: 30, completion: .save)
        let size = CGSize(width: 160, height: 120)
        let result = RecordingResult(fileURL: source, duration: 2, format: .video, size: size)
        let card = coordinator.makeRecordingCard(result, thumbnail: nil, pixels: size, profile: profile)
        settings.setExportLocation(source)
        await coordinator.finishRecording(card, completion: .save, profile: profile, entryID: UUID(), screen: nil) { _ in
            XCTFail("Unexpected editor")
        }
        let window = try XCTUnwrap(capture.resultCardWindows.first as? QuickAccessWindow)
        defer { capture.closeAllQuickAccess() }
        let ready = try XCTUnwrap(card.renderedURL)
        XCTAssertNotNil(window.delivery.failure)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: source.path))
        XCTAssertEqual(InterruptedRecording.prepareUserRecovery(defaults: defaults).first?.videoURL, source)
        settings.setExportLocation(folder)
        window.delivery.retry()
        let deadline = ContinuousClock.now + .seconds(6)
        while capture.hasQuickAccess, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertEqual(card.renderedURL, ready)
        XCTAssertTrue(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
        let movie = AVURLAsset(url: folder.appendingPathComponent(card.fileName))
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
    }

    func testIndependentCameraRequiresEditorAndEditorDoesNotOpenAResultCard() async throws {
        let (settings, source, _) = try await fixture()
        let capture = CaptureCoordinator(settings: settings)
        let coordinator = RecordingCoordinator(settings: settings)
        coordinator.captureCoordinator = capture
        let profile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24, completion: .save)
        let action = RecordingCoordinator.completion(for: profile, hasCameraTrack: true)
        XCTAssertEqual(action, .editor)
        XCTAssertEqual(RecordingCoordinator.completion(for: profile, hasCameraTrack: false), .save)
        let size = CGSize(width: 160, height: 120)
        let result = RecordingResult(fileURL: source, duration: 2, format: .video, size: size)
        let card = coordinator.makeRecordingCard(result, thumbnail: nil, pixels: size, profile: profile)
        var visits = 0
        await coordinator.finishRecording(card, completion: action, profile: profile, entryID: UUID(), screen: nil) { _ in
            visits += 1
        }
        XCTAssertEqual(visits, 1)
        XCTAssertNil(card.renderedURL)
        XCTAssertFalse(capture.hasQuickAccess)
    }
}
