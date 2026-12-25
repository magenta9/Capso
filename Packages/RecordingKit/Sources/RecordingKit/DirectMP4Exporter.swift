import AVFoundation
import CoreMedia
import Foundation
import SharedKit

/// Lightweight single-pass direct MP4 exporter:
/// 1. Fast zero-reencode passthrough (`AVAssetExportPresetPassthrough`) when codec & size match
///    and at most 1 audio track is present.
/// 2. Compressed video passthrough + stereo 48 kHz AAC single-track audio merge when codec & size
///    match and multiple audio tracks (e.g. system audio + microphone) are present.
/// 3. Video re-encode (`AVAssetReader` + `AVAssetWriter`, honoring `preferredTransform`, quality
///    target dimensions, and safe HEVC -> H.264 fallback) + stereo AAC audio merge when downscale
///    or codec change is required.
enum DirectMP4Exporter {
    static func export(
        source: URL,
        quality: ExportQuality,
        codec: VideoCodec,
        destination: URL,
        hevcEncoderAvailable: () -> Bool = DirectExportVideoCodecSettings.isHEVCEncoderAvailable,
        loadAudioTracks: (AVAsset) async throws -> [AVAssetTrack] = {
            try await $0.loadTracks(withMediaType: .audio)
        },
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        let tracker = DirectExportProgressTracker(progress: progress)
        tracker.report(fraction: 0.0, forceEmit: true)

        let asset = AVURLAsset(url: source)
        let duration: CMTime
        do {
            duration = try await asset.load(.duration)
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }
        guard duration.isValid, !duration.isIndefinite, duration > .zero else {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let video = try await DirectExportSourceVideo.load(from: asset)
        let audioTracks: [AVAssetTrack]
        do {
            audioTracks = try await loadAudioTracks(asset)
        } catch is CancellationError {
            throw DirectRecordingExportError.cancelled
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        let targetSize = DirectExportVideoCodecSettings.targetDimensions(
            sourceSize: video.displaySize,
            quality: quality
        )
        let maxSize = DirectExportVideoCodecSettings.targetDimensions(
            sourceSize: video.displaySize,
            quality: .maximum
        )
        let codecMatchesRequested = await DirectExportVideoCodecSettings.sourceTrack(
            video.track,
            matches: codec
        )
        let canPassThroughVideo = codecMatchesRequested && targetSize == maxSize

        // Path 1: Zero-reencode passthrough when video matches and <= 1 audio track.
        if canPassThroughVideo && audioTracks.count <= 1 {
            guard let session = AVAssetExportSession(
                asset: asset,
                presetName: AVAssetExportPresetPassthrough
            ) else {
                throw DirectRecordingExportError.exportSessionFailed(
                    "Could not create passthrough export session."
                )
            }
            session.shouldOptimizeForNetworkUse = true

            try await DirectExportSessionRunner.export(
                session: session,
                to: destination,
                as: .mp4,
                startFraction: 0.08,
                endFraction: 0.98,
                tracker: tracker
            )
            tracker.finish()
            return destination
        }

        let staging = try DirectExportStagingFile.prepare(
            for: destination,
            fallbackExtension: "mp4"
        )
        defer { staging.cleanup() }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: staging.stagingURL, fileType: .mp4)
        } catch {
            throw DirectRecordingExportError.exportSessionFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true

        // Configure video reader output + writer input (Path 2: passthrough, Path 3: re-encode).
        let videoOutput: AVAssetReaderOutput
        let videoInput: AVAssetWriterInput
        if canPassThroughVideo {
            let trackOutput = AVAssetReaderTrackOutput(track: video.track, outputSettings: nil)
            trackOutput.alwaysCopiesSampleData = false
            videoOutput = trackOutput

            let passInput = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: nil,
                sourceFormatHint: video.formatDescription
            )
            passInput.transform = video.preferredTransform
            passInput.expectsMediaDataInRealTime = false
            videoInput = passInput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(
                track: video.track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            trackOutput.alwaysCopiesSampleData = false
            videoOutput = trackOutput

            let (encodedSize, transform) = video.encodingGeometry(forDisplaySize: targetSize)
            let (encodedInput, _) = try DirectExportVideoCodecSettings.makeVideoWriterInput(
                for: writer,
                size: encodedSize,
                fps: video.fps,
                quality: quality,
                requestedCodec: codec,
                hevcEncoderAvailable: hevcEncoderAvailable
            )
            encodedInput.transform = transform
            encodedInput.expectsMediaDataInRealTime = false
            videoInput = encodedInput
        }

        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw DirectRecordingExportError.exportSessionFailed(
                "Unsupported video media configuration."
            )
        }
        reader.add(videoOutput)
        writer.add(videoInput)

        // Mix all source audio tracks into a single stereo 48 kHz AAC track when present.
        var audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        if !audioTracks.isEmpty {
            let audioOutput = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: DirectExportAudioSettings.pcmMixSettings
            )
            audioOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(audioOutput) else {
                throw DirectRecordingExportError.exportSessionFailed(
                    "Could not add audio mix output."
                )
            }
            reader.add(audioOutput)

            let audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: DirectExportAudioSettings.aacOutputSettings(for: quality)
            )
            audioInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(audioInput) else {
                throw DirectRecordingExportError.exportSessionFailed(
                    "Could not add audio writer input."
                )
            }
            writer.add(audioInput)
            audioPair = (audioOutput, audioInput)
        }

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        guard reader.startReading() else {
            throw DirectRecordingExportError.exportSessionFailed(
                reader.error?.localizedDescription ?? "Reader failed to start."
            )
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw DirectRecordingExportError.exportSessionFailed(
                writer.error?.localizedDescription ?? "Writer failed to start."
            )
        }
        writer.startSession(atSourceTime: .zero)
        tracker.report(fraction: 0.08, forceEmit: true)

        let totalDuration = max(0.001, duration.seconds.isFinite ? duration.seconds : 0.001)
        do {
            try await DirectExportDrainer.drain(
                reader: reader,
                writer: writer,
                videoPair: (videoOutput, videoInput),
                audioPair: audioPair,
                totalDuration: totalDuration,
                tracker: tracker
            )
        } catch is CancellationError {
            reader.cancelReading()
            writer.cancelWriting()
            throw DirectRecordingExportError.cancelled
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw DirectRecordingExportError.cancelled
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw DirectRecordingExportError.exportSessionFailed(
                reader.error?.localizedDescription ?? "Reader failed."
            )
        }

        writer.endSession(atSourceTime: duration)
        tracker.report(fraction: 0.97)
        await writer.finishWriting()

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }
        guard writer.status == .completed else {
            throw DirectRecordingExportError.exportSessionFailed(
                writer.error?.localizedDescription ?? "Writer did not complete."
            )
        }

        try staging.commit()
        tracker.finish()
        return destination
    }
}
