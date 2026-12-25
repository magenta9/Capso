import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import Foundation
import os
import SharedKit
import Testing

@testable import RecordingKit

@Suite("DirectRecordingExporter MP4", .serialized)
struct DirectRecordingExporterTests {
    private static func stagingEntries(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasPrefix(".capso-export-") }
    }

    private static func firstAudioFormatDetails(url: URL) async throws -> (channels: UInt32, sampleRate: Double) {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(audioTracks.first)
        let descriptions = try await track.load(.formatDescriptions)
        let format = try #require(descriptions.first)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        return (channels: asbd.mChannelsPerFrame, sampleRate: asbd.mSampleRate)
    }

    @Test("Every direct export error has a description and preserves external diagnostics")
    func exportErrorDescriptions() throws {
        let errors: [DirectRecordingExportError] = [
            .sourceFileNotFound, .frameExtractionFailed, .gifCreationFailed, .cancelled,
        ]
        let descriptions = try errors.map { error in
            let message = try #require(error.errorDescription)
            #expect(!message.isEmpty)
            #expect(error.localizedDescription == message)
            return message
        }
        #expect(Set(descriptions).count == errors.count)
        for reason in ["disk full", "100% %@\nDisk unavailable"] {
            let error = DirectRecordingExportError.exportSessionFailed(reason)
            #expect(error.errorDescription == reason)
            #expect(error.localizedDescription == reason)
        }
    }

    @Test("An audio track load failure or cancellation never exports a silent MP4", arguments: [false, true])
    func audioLoadFailure(cancel: Bool) async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-audio-failure") { dir in
            let source = try await makeVideoFile(url: dir.url(named: "source.mov"), audioConfig: .stereo())
            let original = try Data(contentsOf: source)
            let destination = dir.url(named: "out.mp4")
            let loadAttempted = AsyncSignal()
            let expected = cancel ? DirectRecordingExportError.cancelled : .frameExtractionFailed
            await #expect(throws: expected) {
                try await DirectMP4Exporter.export(
                    source: source, quality: .web, codec: .h264, destination: destination,
                    loadAudioTracks: { _ in
                        loadAttempted.signal()
                        if cancel { throw CancellationError() }
                        throw CocoaError(.fileReadCorruptFile)
                    }
                )
            }
            #expect(loadAttempted.isSignaled)
            #expect(try Data(contentsOf: source) == original)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Cancellation during MP4 sample delivery rolls back the staged file", .timeLimit(.minutes(1)))
    func midFlightCancellation() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-in-flight") { dir in
            let source = try await DirectExportDualAudioFixture.make(in: dir.url, audioTrackCount: 2)
            let destination = dir.url(named: "existing.mp4")
            let original = Data("original".utf8)
            try original.write(to: destination)
            let started = AsyncSignal()
            let resumeDrain = DispatchSemaphore(value: 0)
            let task = Task {
                try await DirectRecordingExporter.export(
                    source: source, options: .init(format: .mp4, destination: destination),
                    progress: { fraction in
                        // The drainer reports PTS on its own serial queue after appending video.
                        if fraction > 0.08, fraction < 0.96, !started.isSignaled {
                            started.signal()
                            resumeDrain.wait()
                        }
                    }
                )
            }
            defer {
                task.cancel()
                resumeDrain.signal()
            }
            try #require(try await started.wait(timeout: .seconds(5)))
            #expect(Self.stagingEntries(in: dir.url).count == 1)
            task.cancel()
            resumeDrain.signal()
            await #expect(throws: DirectRecordingExportError.cancelled) { try await task.value }
            #expect(try Data(contentsOf: destination) == original)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    // Keep AVFoundation's real status notification, but simulate a write failure without filling the disk.
    private final class FailingWriter: AVAssetWriter {
        override var status: AVAssetWriter.Status {
            super.status == .cancelled ? .failed : super.status
        }

        override var error: Error? {
            status == .failed ? CocoaError(.fileWriteOutOfSpace) : super.error
        }
    }

    enum DrainInterruption: CaseIterable {
        case writerFailure, writerCancellation, taskCancellation
    }

    @Test("Writer KVO and task cancellation wake a backpressured drainer",
          .timeLimit(.minutes(1)), arguments: DrainInterruption.allCases)
    func wakeBlockedDrainer(interruption: DrainInterruption) async throws {
        try await withTemporaryDirectory(prefix: "direct-drainer") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"), duration: 10, audioConfig: .stereo(), frameTimestamps: [0, 9]
            )
            let asset = AVURLAsset(url: source)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderAudioMixOutput(
                audioTracks: try await asset.loadTracks(withMediaType: .audio),
                audioSettings: DirectExportAudioSettings.pcmMixSettings
            )
            reader.add(output)
            let destination = dir.url(named: "out.mp4")
            let writer = try interruption == .writerFailure
                ? FailingWriter(outputURL: destination, fileType: .mp4)
                : AVAssetWriter(outputURL: destination, fileType: .mp4)
            let input = AVAssetWriterInput(
                mediaType: .audio, outputSettings: DirectExportAudioSettings.aacOutputSettings(for: .web)
            )
            writer.add(input)
            // No video is supplied. The writer must stop requesting audio to interleave the tracks.
            writer.add(AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120,
            ]))
            try #require(reader.startReading())
            try #require(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            let delivered = AsyncSignal()
            let finished = AsyncSignal()
            let media = DirectExportUncheckedSendableBox((reader, writer, output, input))
            let drain = Task {
                defer { finished.signal() }
                let (reader, writer, output, input) = media.value
                try await DirectExportDrainer.drain(
                    reader: reader, writer: writer, videoPair: nil, audioPair: (output, input),
                    totalDuration: 10, tracker: DirectExportProgressTracker { _ in delivered.signal() }
                )
            }
            defer { drain.cancel() }
            try #require(try await delivered.wait(timeout: .seconds(5)))
            try #require(try await waitUntil { !input.isReadyForMoreMediaData })
            try #require(!finished.isSignaled && writer.status == .writing)
            if interruption == .taskCancellation {
                drain.cancel()
            } else {
                writer.cancelWriting()
            }
            try #require(try await finished.wait(timeout: .seconds(5)))
            let expected: DirectRecordingExportError = interruption == .writerFailure
                ? .exportSessionFailed(CocoaError(.fileWriteOutOfSpace).localizedDescription) : .cancelled
            await #expect(throws: expected) { try await drain.value }
        }
    }

    @Test("A cancelled queued operation releases its place without taking a permit", .timeLimit(.minutes(1)))
    func queuedCancellation() async throws {
        let executor = BoundedBlockingExecutor(maxConcurrentOperations: 1)
        let started = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        let active = Task {
            try await executor.run { _ in
                started.signal()
                release.wait()
            }
        }
        defer { release.signal() }
        try #require(try await started.wait(timeout: .seconds(5)))
        let cancelled = Task {
            try await executor.run { _ in Issue.record("Cancelled waiter ran") }
        }
        try #require(try await waitUntil { await executor.stats().queuedWaiters == 1 })
        cancelled.cancel()
        try #require(try await waitUntil { await executor.stats().queuedWaiters == 0 })
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let next = Task { try await executor.run { _ in 42 } }
        try #require(try await waitUntil { await executor.stats().queuedWaiters == 1 })
        release.signal()
        try await active.value
        #expect(try await next.value == 42)
        #expect(await executor.stats() == .init(
            activeOperations: 0, peakConcurrentOperations: 1, totalExecutedOperations: 2, queuedWaiters: 0
        ))
    }

    @Test("Merges dual audio tracks into one stereo AAC track preserving audible energy from both tracks", .timeLimit(.minutes(1)))
    func mergesDualAudioTracksWithAudibleEnergyFromBothTracks() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-dual-audio") { dir in
            // Track 0 (system audio) plays a 440 Hz tone in [0.0, 0.45];
            // Track 1 (microphone) plays an 880 Hz tone in [0.55, 1.0].
            let source = try await DirectExportDualAudioFixture.make(
                in: dir.url,
                audioTrackCount: 2,
                durationSeconds: 1.0,
                width: 320,
                height: 240,
                audio: { trackIndex, t in
                    if trackIndex == 0 && t < 0.45 {
                        return 0.45 * Float(sin(2.0 * Double.pi * 440.0 * t))
                    }
                    if trackIndex == 1 && t >= 0.55 {
                        return 0.45 * Float(sin(2.0 * Double.pi * 880.0 * t))
                    }
                    return 0
                }
            )
            let dest = dir.url(named: "merged.mp4")

            let progressLog = OSAllocatedUnfairLock(initialState: [Double]())
            let exported = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, codec: .h264, destination: dest),
                progress: { value in progressLog.withLock { $0.append(value) } }
            )

            #expect(exported == dest)
            let info = try await videoTrackInfo(url: exported)
            #expect(info.videoTrackCount == 1)
            #expect(info.audioTrackCount == 1)

            let audioDetails = try await Self.firstAudioFormatDetails(url: exported)
            #expect(audioDetails.channels == 2)
            #expect(audioDetails.sampleRate == 48_000)

            let track0Window = CMTimeRange(
                start: CMTime(seconds: 0.1, preferredTimescale: 600),
                duration: CMTime(seconds: 0.25, preferredTimescale: 600)
            )
            let track1Window = CMTimeRange(
                start: CMTime(seconds: 0.65, preferredTimescale: 600),
                duration: CMTime(seconds: 0.25, preferredTimescale: 600)
            )
            let track0RMS = try await measureAudioRMS(url: exported, timeRange: track0Window, requireSamples: true)
            let track1RMS = try await measureAudioRMS(url: exported, timeRange: track1Window, requireSamples: true)
            #expect(track0RMS > 0.05, "Expected audible energy from track 0, got RMS \(track0RMS)")
            #expect(track1RMS > 0.05, "Expected audible energy from track 1, got RMS \(track1RMS)")

            let values = progressLog.withLock { $0 }
            #expect(!values.isEmpty)
            #expect(values.last == 1.0)
            for idx in 1..<values.count {
                #expect(values[idx] >= values[idx - 1])
            }
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Preserves single-track passthrough MP4 export and video-only MP4 export", .timeLimit(.minutes(1)))
    func exportsSingleTrackPassthroughAndVideoOnly() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-passthrough") { dir in
            let singleSource = try await makeVideoFile(
                url: dir.url(named: "single.mov"),
                duration: 0.6,
                audioConfig: .stereo(frequency: 440, amplitude: 0.4)
            )
            let singleDest = dir.url(named: "single.mp4")

            let singleOut = try await DirectRecordingExporter.export(
                source: singleSource,
                options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, codec: .h264, destination: singleDest)
            )
            let singleInfo = try await videoTrackInfo(url: singleOut)
            #expect(singleInfo.videoTrackCount == 1)
            #expect(singleInfo.audioTrackCount == 1)
            let rms = try await measureAudioRMS(url: singleOut, requireSamples: true)
            #expect(rms > 0.05)

            let silentSource = try await DirectExportDualAudioFixture.make(
                in: dir.url,
                audioTrackCount: 0,
                durationSeconds: 0.4
            )
            let silentDest = dir.url(named: "video-only.mp4")
            let silentOut = try await DirectRecordingExporter.export(
                source: silentSource,
                options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, codec: .h264, destination: silentDest)
            )
            let silentInfo = try await videoTrackInfo(url: silentOut)
            #expect(silentInfo.videoTrackCount == 1)
            #expect(silentInfo.audioTrackCount == 0)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Downscales MP4 for .web and .social presets while merging dual audio tracks", .timeLimit(.minutes(1)))
    func downscalesMP4ForWebAndSocialPresets() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-downscale") { dir in
            let source = try await DirectExportDualAudioFixture.make(
                in: dir.url,
                audioTrackCount: 2,
                durationSeconds: 0.5,
                width: 2560,
                height: 1440,
                frameTimes: [0.0, 0.2, 0.4],
                color: { _ in (0.0, 0.0, 1.0) },
                audio: { trackIndex, t in
                    if trackIndex == 0 && t < 0.25 {
                        return 0.4 * Float(sin(2.0 * Double.pi * 440.0 * t))
                    }
                    if trackIndex == 1 && t >= 0.25 {
                        return 0.4 * Float(sin(2.0 * Double.pi * 880.0 * t))
                    }
                    return 0
                }
            )

            let webDest = dir.url(named: "web.mp4")
            let webOut = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .mp4, quality: .web, codec: .h264, destination: webDest)
            )
            let webInfo = try await videoTrackInfo(url: webOut)
            #expect(Int(webInfo.displaySize.width.rounded()) == 1280)
            #expect(Int(webInfo.displaySize.height.rounded()) == 720)
            #expect(webInfo.audioTrackCount == 1)

            let socialDest = dir.url(named: "social.mp4")
            let socialOut = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .mp4, quality: .social, codec: .h264, destination: socialDest)
            )
            let socialInfo = try await videoTrackInfo(url: socialOut)
            #expect(Int(socialInfo.displaySize.width.rounded()) == 1920)
            #expect(Int(socialInfo.displaySize.height.rounded()) == 1080)
            #expect(socialInfo.audioTrackCount == 1)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Honors preferredTransform on rotated portrait video during MP4 re-encode", .timeLimit(.minutes(1)))
    func preservesRotatedPortraitOrientationOnDownscale() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-rotated") { dir in
            // 1600x900 buffer rotated 90 degrees -> 900x1600 upright portrait.
            let rotated = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 900, ty: 0)
            let source = try await makeVideoFile(
                url: dir.url(named: "rotated.mov"),
                width: 1600,
                height: 900,
                duration: 0.4,
                color: .green,
                frameTimestamps: [0.0, 0.2, 0.35],
                transform: rotated
            )
            let dest = dir.url(named: "rotated-web.mp4")

            let exported = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .mp4, quality: .web, codec: .h264, destination: dest)
            )

            let info = try await videoTrackInfo(url: exported)
            #expect(info.displaySize.height > info.displaySize.width)
            #expect(Int(info.displaySize.height.rounded()) == 720)

            let frame = try await extractFrame(from: exported, at: 0.1)
            #expect(frame.height > frame.width)
            #expect(frame.height == 720)
        }
    }

    @Test("Throws sourceFileNotFound and preserves pre-existing destination without staging leaks")
    func throwsSourceFileNotFoundAndPreservesExistingDestination() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-missing") { dir in
            let missing = dir.url(named: "nonexistent.mov")
            let dest = dir.url(named: "existing.mp4")
            let sentinel = Data("PRE-EXISTING-DESTINATION".utf8)
            try sentinel.write(to: dest)

            do {
                _ = try await DirectRecordingExporter.export(
                    source: missing,
                    options: DirectRecordingExportOptions(format: .mp4, destination: dest)
                )
                Issue.record("Expected DirectRecordingExportError.sourceFileNotFound")
            } catch let error as DirectRecordingExportError {
                #expect(error == .sourceFileNotFound)
            }

            let preserved = try Data(contentsOf: dest)
            #expect(preserved == sentinel)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Handles task cancellation cleanly without corrupting destination or leaving staging folders", .timeLimit(.minutes(1)))
    func cancellationPreservesDestinationAndCleansStaging() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-cancel") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 640,
                height: 360,
                duration: 0.5,
                color: .red
            )
            let dest = dir.url(named: "existing.mp4")
            let sentinel = Data("KEEP-ME-INTACT".utf8)
            try sentinel.write(to: dest)

            let cancelledTask = Task<URL, Error> {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await DirectRecordingExporter.export(
                    source: source,
                    options: DirectRecordingExportOptions(format: .mp4, quality: .web, destination: dest)
                )
            }

            do {
                _ = try await cancelledTask.value
                Issue.record("Expected DirectRecordingExportError.cancelled")
            } catch let error as DirectRecordingExportError {
                #expect(error == .cancelled)
            }

            let preserved = try Data(contentsOf: dest)
            #expect(preserved == sentinel)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Falls back from HEVC to H.264 when HEVC encoder is unavailable")
    func fallsBackFromHEVCToH264WhenUnavailable() {
        #expect(DirectExportVideoCodecSettings.resolvedCodec(for: .hevc, hevcEncoderAvailable: { false }) == .h264)
        #expect(DirectExportVideoCodecSettings.resolvedCodec(for: .hevc, hevcEncoderAvailable: { true }) == .hevc)
        #expect(DirectExportVideoCodecSettings.resolvedCodec(for: .h264, hevcEncoderAvailable: { false }) == .h264)
    }

    @Test("Re-encodes H.264 source to HEVC when HEVC encoding is supported", .timeLimit(.minutes(1)))
    func reencodesToHEVCWhenSupported() async throws {
        guard VideoCodec.isHardwareHEVCSupported else { return }
        try await withTemporaryDirectory(prefix: "direct-mp4-hevc") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 320,
                height: 240,
                duration: 0.3,
                color: .blue,
                audioConfig: .stereo()
            )
            let dest = dir.url(named: "out-hevc.mp4")

            let exported = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, codec: .hevc, destination: dest)
            )

            let asset = AVURLAsset(url: exported)
            let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let descriptions = try await videoTrack.load(.formatDescriptions)
            let format = try #require(descriptions.first)
            #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Atomically replaces an existing destination on success and preserves it on corrupt source failure", .timeLimit(.minutes(1)))
    func atomicStagingReplaceAndFailurePreservation() async throws {
        try await withTemporaryDirectory(prefix: "direct-mp4-atomic") { dir in
            let dest = dir.url(named: "target.mp4")
            let sentinel = Data("STALE-DESTINATION-CONTENT".utf8)
            try sentinel.write(to: dest)

            let corrupt = dir.url(named: "corrupt.mov")
            try Data("not-a-valid-quicktime-movie".utf8).write(to: corrupt)

            do {
                _ = try await DirectRecordingExporter.export(
                    source: corrupt,
                    options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, destination: dest)
                )
                Issue.record("Expected failure for corrupt source")
            } catch let error as DirectRecordingExportError {
                #expect(error == .frameExtractionFailed)
            }
            #expect(try Data(contentsOf: dest) == sentinel)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)

            // Now export a valid movie over the pre-existing destination and verify atomic replace.
            let valid = try await makeVideoFile(
                url: dir.url(named: "valid.mov"),
                width: 160,
                height: 120,
                duration: 0.3,
                color: .red
            )
            let exported = try await DirectRecordingExporter.export(
                source: valid,
                options: DirectRecordingExportOptions(format: .mp4, quality: .maximum, destination: dest)
            )
            #expect(exported == dest)
            let info = try await videoTrackInfo(url: exported)
            #expect(info.videoTrackCount == 1)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }
}
