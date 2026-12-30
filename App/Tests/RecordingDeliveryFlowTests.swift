import AppKit
import AVFoundation
import AVKit
import EditorKit
import HistoryKit
import ImageIO
import RecordingKit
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
        let coordinator = RecordingCoordinator(settings: settings)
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
        let coordinator = RecordingCoordinator(settings: settings)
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
        settings.setExportLocation(folder)
        window.delivery.retry()
        let deadline = ContinuousClock.now + .seconds(6)
        while capture.hasQuickAccess, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertEqual(card.renderedURL, ready)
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
