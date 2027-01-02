import AVFoundation
import EditorKit
import ExportKit
import XCTest
@testable import Capso

@MainActor
final class EditorAudioNormalizationTests: XCTestCase {
    private var directory: URL!
    private var video: URL!

    /// Quiet (-29 dBFS) for the first second, louder (-9 dBFS) after it.
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-normalize-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2, audio: { @Sendable _, time in
            let phase: Double = 2 * .pi * 440 * time
            return Float((time < 1 ? 0.05 : 0.5) * sin(phase))
        })
        video = directory.appendingPathComponent("rec.mov")
        try FileManager.default.moveItem(at: fixture, to: video)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Only the quiet second is kept.
    private func makeCoordinator(
        normalizeAudio: Bool = false, trims: [TrimRegion] = [TrimRegion(startTime: 1, endTime: 2)],
        tracks: [AudioTrackMix] = [AudioTrackMix(id: 0, label: "Audio")]
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: video,
                showsCursor: false,
                videoDuration: 2,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trims,
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: tracks,
                normalizeAudio: normalizeAudio,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            outputFormat: .mp4
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    private func waitForAnalysis(_ coordinator: EditorCoordinator) async throws {
        try await waitUntil { !coordinator.isAnalyzingNormalization && !coordinator.waveformData.isEmpty }
    }

    func testTogglingIsUndoable() async throws {
        let coordinator = makeCoordinator()
        XCTAssertFalse(coordinator.project.normalizeAudio)
        coordinator.setNormalizeAudio(true)
        XCTAssertTrue(coordinator.project.normalizeAudio)
        XCTAssertTrue(coordinator.isAnalyzingNormalization)

        coordinator.undo()
        XCTAssertFalse(coordinator.project.normalizeAudio)
        XCTAssertFalse(coordinator.isAnalyzingNormalization)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        XCTAssertTrue(coordinator.project.normalizeAudio)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.gainDecibels, 12, accuracy: 0.1)
    }

    func testWaveformFollowsTheSettingAndTheMix() async throws {
        let coordinator = makeCoordinator()
        try await waitForAnalysis(coordinator)
        let original = coordinator.displayedWaveformAmplitudes
        XCTAssertEqual(original.count, 240)
        XCTAssertEqual(original[60], 0.05, accuracy: 0.01)
        XCTAssertNil(coordinator.playerItem.audioMix)

        coordinator.setNormalizeAudio(true)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.displayedWaveformAmplitudes[60], 0.2, accuracy: 0.03)
        XCTAssertLessThanOrEqual(try XCTUnwrap(coordinator.displayedWaveformAmplitudes.max()), AudioGainLimiter.ceilingLinear)

        coordinator.setNormalizeAudio(false)
        XCTAssertEqual(coordinator.displayedWaveformAmplitudes, original)
        XCTAssertEqual(coordinator.normalizationPlan, .identity)
        XCTAssertNil(coordinator.playerItem.audioMix)

        coordinator.setAudioTrackMuted(id: 0, isMuted: true)
        XCTAssertTrue(coordinator.displayedWaveformAmplitudes.allSatisfy { $0 == 0 })
    }

    func testOnlyAudibleAudioIsMeasured() async throws {
        let coordinator = makeCoordinator(normalizeAudio: true)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -29, accuracy: 0.5)

        coordinator.removeTrimRegion(id: coordinator.project.trimRegions[0].id)
        XCTAssertTrue(coordinator.isAnalyzingNormalization)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -12, accuracy: 0.5)

        coordinator.setAudioTrackVolume(id: 0, volume: 0.5)
        try await waitForAnalysis(coordinator)
        XCTAssertEqual(coordinator.normalizationPlan.activeRMSDecibels, -18, accuracy: 0.5)
    }

    /// Verifies the coordinator attaches a gain tap and that the tap applies gain and limiting.
    func testPlayerMixAppliesTheGainAndLimit() async throws {
        let coordinator = makeCoordinator(normalizeAudio: true)
        defer { coordinator.closeEditor() }
        try await waitForAnalysis(coordinator)
        let playerMix = try XCTUnwrap(coordinator.playerItem.audioMix)
        XCTAssertNotNil(playerMix.inputParameters.first?.audioTapProcessor)

        // Use a dedicated asset and tap for AVAssetReader so it never shares an
        // MTAudioProcessingTap concurrently with AVPlayer's audio pipeline.
        let asset = AVURLAsset(url: video)
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let tap = try XCTUnwrap(AudioGainTap.makeTap(gain: coordinator.normalizationPlan.linearGain))
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.setVolume(1, at: .zero)
        parameters.audioTapProcessor = tap
        let readerMix = AVMutableAudioMix()
        readerMix.inputParameters = [parameters]

        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.audioMix = readerMix
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        var quietPeak: Float = 0
        var loudPeak: Float = 0
        while let buffer = output.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let samples = try data.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let peak = samples.map(abs).max() ?? 0
            if (0.2..<0.7).contains(time) { quietPeak = max(quietPeak, peak) }
            if time > 1.2 { loudPeak = max(loudPeak, peak) }
        }
        XCTAssertEqual(quietPeak, 0.2, accuracy: 0.02)
        XCTAssertGreaterThan(loudPeak, 0.85)
        XCTAssertLessThanOrEqual(loudPeak, AudioGainLimiter.ceilingLinear + 0.001)
    }

    func testSettingIsKeptInProjectBundles() async throws {
        let coordinator = makeCoordinator()
        coordinator.setNormalizeAudio(true)
        let bundle = directory.appendingPathComponent("Loud.capso")
        try coordinator.saveProjectBundle(to: bundle)

        let loaded = try CapsoProjectBundle.loadBundle(at: bundle)
        XCTAssertTrue(loaded.project.normalizeAudio)
        let reopened = EditorCoordinator(
            project: loaded.project, outputFormat: .mp4, persistenceTarget: .projectBundle(bundle)
        )
        try await waitForAnalysis(reopened)
        XCTAssertEqual(reopened.normalizationPlan.gainDecibels, 12, accuracy: 0.1)

        reopened.setNormalizeAudio(false)
        XCTAssertTrue(reopened.saveCurrentProjectInPlace())
        XCTAssertFalse(try CapsoProjectBundle.loadBundle(at: bundle).project.normalizeAudio)
    }

    private func makeTwoTrackCoordinator() async throws -> EditorCoordinator {
        // Peaks reinforce each other at 0.5 s and partially cancel at 1.5 s.
        let source = try await DualAudioFixture.make(durationSeconds: 2, audio: { @Sendable track, time in
            var amplitude = 0.02
            if (0.48..<0.52).contains(time) { amplitude = 0.52 }
            if (1.48..<1.52).contains(time) { amplitude = track == 0 ? 0.76 : -0.58 }
            return Float(amplitude * sin(2 * .pi * 440 * time))
        })
        video = directory.appendingPathComponent("two.mov")
        try FileManager.default.moveItem(at: source, to: video)
        return makeCoordinator(trims: [], tracks: [
            AudioTrackMix(id: 0, label: "System"), AudioTrackMix(id: 1, label: "Mic", volume: 0.9)
        ])
    }

    private func peaks(in asset: AVAsset) async throws -> [Float] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var peaks: [Float] = [0, 0]
        while let buffer = output.copyNextSampleBuffer() {
            let index = buffer.presentationTimeStamp.seconds < 1 ? 0 : 1
            let block = try XCTUnwrap(buffer.dataBuffer)
            let peak = try block.dataBytes().withUnsafeBytes { $0.bindMemory(to: Float.self).map(abs).max() ?? 0 }
            peaks[index] = max(peaks[index], peak)
        }
        XCTAssertEqual(reader.status, .completed)
        return peaks
    }

    func testNormalizedPreviewSumsTracksBeforeLimitingJustLikeExport() async throws {
        let coordinator = try await makeTwoTrackCoordinator()
        defer { coordinator.closeEditor() }
        try await waitForAnalysis(coordinator)
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        coordinator.playerItem.add(videoOutput)
        coordinator.seek(to: 0.35)
        coordinator.setNormalizeAudio(true)
        try await waitForAnalysis(coordinator)
        XCTAssertFalse(coordinator.normalizationPlan.isIdentity)
        try await waitUntil {
            coordinator.playerItem.status == .readyToPlay && abs(coordinator.player.currentTime().seconds - 0.35) < 0.02
        }
        XCTAssertTrue(coordinator.player.currentItem === coordinator.playerItem)
        XCTAssertTrue(coordinator.playerItem.outputs.contains(videoOutput))
        XCTAssertEqual(coordinator.currentTime, 0.35, accuracy: 0.01)
        XCTAssertNil(coordinator.playerItem.audioMix)
        let actual = try await peaks(in: coordinator.playerItem.asset)
        let exported = try await VideoExporter.export(source: video, options: ExportOptions(
            format: .mp4, quality: .maximum, destination: directory.appendingPathComponent("expected.mp4"),
            audioMix: coordinator.project.audioTracks, normalizeAudio: true
        ))
        let expected = try await peaks(in: AVURLAsset(url: exported))
        XCTAssertGreaterThan(expected[0], 0.8)
        XCTAssertGreaterThan(expected[1], 0.15)
        XCTAssertLessThan(expected[1], 0.7)
        XCTAssertEqual(actual[0], expected[0], accuracy: 0.02)
        XCTAssertEqual(actual[1], expected[1], accuracy: 0.02)
    }

    func testChangingMixDuringPlaybackRestoresSourceAndRemovesTemporaryAudio() async throws {
        let coordinator = try await makeTwoTrackCoordinator()
        defer { coordinator.closeEditor() }
        coordinator.player.volume = 0
        try await waitForAnalysis(coordinator)
        let source = coordinator.playerItem
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        source.add(output)

        func previewURL() async throws -> URL {
            let tracks = try await coordinator.playerItem.asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(tracks.first as? AVCompositionTrack)
            let segments = try await track.load(.segments)
            return try XCTUnwrap(segments.compactMap { ($0 as? AVCompositionTrackSegment)?.sourceURL }.first)
        }

        coordinator.setNormalizeAudio(true)
        try await waitForAnalysis(coordinator)
        let first = try await previewURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        coordinator.play()
        coordinator.setAudioTrackMuted(id: 1, isMuted: true)
        XCTAssertTrue(coordinator.playerItem === source)
        XCTAssertTrue(source.outputs.contains(output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        try await waitUntil { coordinator.isPlaying && coordinator.player.rate > 0 }
        coordinator.pause()
        try await waitForAnalysis(coordinator)
        XCTAssertTrue(coordinator.playerItem === source)

        coordinator.undo()
        try await waitForAnalysis(coordinator)
        let second = try await previewURL()
        XCTAssertNotEqual(first, second)
        coordinator.closeEditor()
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
    }
}
