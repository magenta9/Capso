import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import SharedKit
import VideoToolbox

extension BoundedBlockingExecutor {
    /// Dedicated executor for synchronous direct-export decode, scaling, and GIF encoding so
    /// Swift's cooperative thread pool is never starved.
    static let directExportMedia = BoundedBlockingExecutor(
        maxConcurrentOperations: 2,
        queueLabel: "com.capso.recordingkit.directexport.media.executor"
    )
}

/// Thread-safe, monotonically non-decreasing progress reporter (`0.0...1.0`).
final class DirectExportProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction: Double = 0.0
    private let progressHandler: (@Sendable (Double) -> Void)?

    init(progress: (@Sendable (Double) -> Void)?) {
        self.progressHandler = progress
    }

    func report(fraction: Double, forceEmit: Bool = false) {
        let clamped = min(1.0, max(0.0, fraction.isFinite ? fraction : 0.0))
        let emitted: Double?
        lock.lock()
        let next = max(lastFraction, clamped)
        if forceEmit || next > lastFraction || (lastFraction == 0.0 && clamped == 0.0) {
            lastFraction = next
            emitted = next
        } else {
            emitted = nil
        }
        lock.unlock()

        if let value = emitted {
            progressHandler?(value)
        }
    }

    func reportPTS(
        _ ptsSeconds: Double,
        startSeconds: Double = 0,
        totalDuration: Double,
        startFraction: Double = 0.05,
        endFraction: Double = 0.96,
        minStep: Double = 0.005
    ) {
        guard totalDuration > 0, ptsSeconds.isFinite else { return }
        let normalized = min(1.0, max(0.0, (ptsSeconds - startSeconds) / totalDuration))
        let mapped = startFraction + normalized * max(0.0, endFraction - startFraction)

        let emitted: Double?
        lock.lock()
        let next = max(lastFraction, min(1.0, mapped))
        if next - lastFraction >= minStep || lastFraction < startFraction {
            lastFraction = next
            emitted = next
        } else {
            emitted = nil
        }
        lock.unlock()

        if let value = emitted {
            progressHandler?(value)
        }
    }

    func finish() {
        lock.lock()
        lastFraction = 1.0
        lock.unlock()
        progressHandler?(1.0)
    }
}

/// Unchecked sendable box for reading thread-safe AVFoundation state across `@Sendable` boundaries.
final class DirectExportUncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) {
        self.value = value
    }
}

/// Thread-safe mutable slot for sharing a cancellation handle between a continuation body and
/// `withTaskCancellationHandler`'s `onCancel` closure.
final class DirectExportLockedSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value?
    private var cancelled = false

    func store(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        storage = value
        return cancelled
    }

    func markCancelledAndTake() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        return storage
    }
}

/// Safely stages export output in a hidden sibling folder in the destination's parent directory
/// and atomically commits it into place only after export finalization.
struct DirectExportStagingFile: Sendable {
    let destination: URL
    let stagingURL: URL
    private let stagingDirectory: URL

    static func prepare(
        for destination: URL,
        fallbackExtension: String? = nil
    ) throws -> DirectExportStagingFile {
        let fm = FileManager.default
        let parentDir = destination.deletingLastPathComponent()
        let folder = parentDir.appendingPathComponent(
            ".capso-export-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            throw DirectRecordingExportError.exportSessionFailed(
                "Could not prepare export directory: \(error.localizedDescription)"
            )
        }

        let rawExt = destination.pathExtension
        let ext = rawExt.isEmpty ? (fallbackExtension ?? "tmp") : rawExt
        let fileURL = folder.appendingPathComponent("export.\(ext)")
        return DirectExportStagingFile(
            destination: destination,
            stagingURL: fileURL,
            stagingDirectory: folder
        )
    }

    func commit() throws {
        let fm = FileManager.default
        let destinationPath = destination.path(percentEncoded: false)
        do {
            if fm.fileExists(atPath: destinationPath) {
                _ = try fm.replaceItemAt(destination, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: destination)
            }
        } catch {
            throw DirectRecordingExportError.exportSessionFailed(
                "Could not finalize exported file: \(error.localizedDescription)"
            )
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }
}

/// Runs an `AVAssetExportSession` while polling `.progress` and staging output atomically.
enum DirectExportSessionRunner {
    static func export(
        session: AVAssetExportSession,
        to destination: URL,
        as fileType: AVFileType,
        startFraction: Double = 0.08,
        endFraction: Double = 0.98,
        pollIntervalMilliseconds: UInt64 = 150,
        tracker: DirectExportProgressTracker
    ) async throws {
        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        let fallbackExtension: String? = switch fileType {
        case .mp4: "mp4"
        case .mov: "mov"
        default: nil
        }
        let staging = try DirectExportStagingFile.prepare(
            for: destination,
            fallbackExtension: fallbackExtension
        )
        defer { staging.cleanup() }

        tracker.report(fraction: startFraction, forceEmit: true)

        let sessionBox = DirectExportUncheckedSendableBox(session)
        let pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
                guard !Task.isCancelled else { break }
                let raw = Double(sessionBox.value.progress)
                if raw.isFinite, raw > 0 {
                    let mapped = startFraction + min(1.0, max(0.0, raw)) * (endFraction - startFraction)
                    tracker.report(fraction: mapped)
                }
            }
        }
        defer { pollTask.cancel() }

        do {
            try await session.export(to: staging.stagingURL, as: fileType)
        } catch is CancellationError {
            throw DirectRecordingExportError.cancelled
        } catch {
            if Task.isCancelled {
                throw DirectRecordingExportError.cancelled
            }
            throw DirectRecordingExportError.exportSessionFailed(error.localizedDescription)
        }

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        try staging.commit()
    }
}

/// Audio settings for mixing multi-track recordings into a single stereo 48 kHz AAC stream.
enum DirectExportAudioSettings {
    static let standardSampleRate: Double = 48_000
    static let standardChannelCount: Int = 2

    static var pcmMixSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: standardSampleRate,
            AVNumberOfChannelsKey: standardChannelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    static func aacOutputSettings(for quality: ExportQuality) -> [String: Any] {
        let bitRate: Int = switch quality {
        case .maximum: 256_000
        case .social: 192_000
        case .web: 128_000
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: standardSampleRate,
            AVNumberOfChannelsKey: standardChannelCount,
            AVEncoderBitRateKey: bitRate,
        ]
    }
}

/// Video encoding geometry, bitrate, and safe HEVC -> H.264 fallback settings.
enum DirectExportVideoCodecSettings {
    private static let maxEncodedPixels: CGFloat = 35_000_000
    private static let maxEncodedEdge: CGFloat = 8192

    static func isHEVCEncoderAvailable() -> Bool {
        if VideoCodec.isHardwareHEVCSupported {
            return true
        }
        var encoderList: CFArray?
        let status = VTCopyVideoEncoderList(nil, &encoderList)
        guard status == noErr, let entries = encoderList as? [[String: Any]] else {
            return false
        }
        let codecKey = kVTVideoEncoderList_CodecType as String
        return entries.contains { entry in
            guard let entryCodec = entry[codecKey] as? NSNumber else { return false }
            return CMVideoCodecType(entryCodec.uint32Value) == kCMVideoCodecType_HEVC
        }
    }

    static func resolvedCodec(
        for requested: VideoCodec,
        hevcEncoderAvailable: () -> Bool = isHEVCEncoderAvailable
    ) -> VideoCodec {
        switch requested {
        case .h264:
            return .h264
        case .hevc:
            return hevcEncoderAvailable() ? .hevc : .h264
        }
    }

    /// Output pixel size fitted to the quality's box (never upscaled, always even).
    static func targetDimensions(sourceSize: CGSize, quality: ExportQuality) -> CGSize {
        let absWidth = abs(sourceSize.width)
        let absHeight = abs(sourceSize.height)
        guard absWidth > 0, absHeight > 0 else {
            return CGSize(width: 2, height: 2)
        }
        let box = switch quality {
        case .maximum: CGSize(width: maxEncodedEdge, height: maxEncodedEdge)
        case .social: CGSize(width: 1920, height: 1080)
        case .web: CGSize(width: 1280, height: 720)
        }
        var scale = min(1, box.width / absWidth, box.height / absHeight)
        if quality == .maximum {
            scale = min(scale, (maxEncodedPixels / (absWidth * absHeight)).squareRoot())
        }
        let rounding: FloatingPointRoundingRule =
            scale < 1 && quality != .maximum ? .toNearestOrAwayFromZero : .down
        func even(_ value: CGFloat) -> CGFloat {
            max(2, (value * scale / 2).rounded(rounding) * 2)
        }
        return CGSize(width: even(absWidth), height: even(absHeight))
    }

    static func orientedSize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: abs(transformed.width), height: abs(transformed.height))
    }

    static func isIdentityTransform(_ transform: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-4
        return abs(transform.a - 1) <= eps
            && abs(transform.b) <= eps
            && abs(transform.c) <= eps
            && abs(transform.d - 1) <= eps
            && abs(transform.tx) <= eps
            && abs(transform.ty) <= eps
    }

    static func videoBitrate(
        outputSize: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec
    ) -> Int {
        let pixels = Double(abs(outputSize.width) * abs(outputSize.height))
        let effectiveFPS = max(1, min(120, fps.isFinite && fps > 0 ? fps : 30))
        let bitsPerPixel = switch quality {
        case .maximum: 0.14
        case .social: 0.10
        case .web: 0.075
        }
        let codecFactor = switch codec {
        case .h264: 1.0
        case .hevc: 0.62
        }
        let bitrate = pixels * 30 * pow(effectiveFPS / 30, 0.75) * bitsPerPixel * codecFactor
        return Int(max(500_000, min(50_000_000, bitrate)))
    }

    static func videoOutputSettings(
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        codec: VideoCodec
    ) -> [String: Any] {
        let evenW = max(2, Int((abs(size.width) / 2.0).rounded()) * 2)
        let evenH = max(2, Int((abs(size.height) / 2.0).rounded()) * 2)
        let effectiveFPS = max(1.0, min(120.0, fps.isFinite && fps > 0 ? fps : 30.0))

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: videoBitrate(
                outputSize: CGSize(width: evenW, height: evenH),
                fps: effectiveFPS,
                quality: quality,
                codec: codec
            ),
            AVVideoExpectedSourceFrameRateKey: max(1, Int(effectiveFPS.rounded())),
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        } else {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        }

        return [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    static func makeVideoWriterInput(
        for writer: AVAssetWriter,
        size: CGSize,
        fps: Double,
        quality: ExportQuality,
        requestedCodec: VideoCodec,
        hevcEncoderAvailable: () -> Bool = isHEVCEncoderAvailable
    ) throws -> (input: AVAssetWriterInput, resolvedCodec: VideoCodec) {
        let initialCodec = resolvedCodec(
            for: requestedCodec,
            hevcEncoderAvailable: hevcEncoderAvailable
        )
        let initialSettings = videoOutputSettings(
            size: size,
            fps: fps,
            quality: quality,
            codec: initialCodec
        )
        if writer.canApply(outputSettings: initialSettings, forMediaType: .video) {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: initialSettings)
            input.expectsMediaDataInRealTime = false
            return (input, initialCodec)
        }

        if initialCodec != .h264 {
            let fallbackSettings = videoOutputSettings(
                size: size,
                fps: fps,
                quality: quality,
                codec: .h264
            )
            if writer.canApply(outputSettings: fallbackSettings, forMediaType: .video) {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: fallbackSettings)
                input.expectsMediaDataInRealTime = false
                return (input, .h264)
            }
        }

        throw DirectRecordingExportError.exportSessionFailed(
            "Could not configure video encoder settings for \(requestedCodec.displayName)."
        )
    }

    static func sourceTrack(_ track: AVAssetTrack, matches requestedCodec: VideoCodec) async -> Bool {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let first = descriptions.first else {
            return requestedCodec == .h264
        }
        let subType = CMFormatDescriptionGetMediaSubType(first)
        switch requestedCodec {
        case .h264:
            return subType == kCMVideoCodecType_H264
        case .hevc:
            return subType == kCMVideoCodecType_HEVC || subType == kCMVideoCodecType_HEVCWithAlpha
        }
    }
}

/// Video track properties loaded once from a source recording.
struct DirectExportSourceVideo {
    let track: AVAssetTrack
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let fps: Double
    let formatDescription: CMFormatDescription?

    static func load(from asset: AVAsset) async throws -> DirectExportSourceVideo {
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }
        guard let track = tracks.first else {
            throw DirectRecordingExportError.frameExtractionFailed
        }
        let (naturalSize, transform, rate, formats) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions
        )
        let fps = rate > 0 ? Double(rate) : 30.0
        return DirectExportSourceVideo(
            track: track,
            naturalSize: naturalSize,
            preferredTransform: transform,
            fps: fps,
            formatDescription: formats.first
        )
    }

    var displaySize: CGSize {
        DirectExportVideoCodecSettings.orientedSize(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform
        )
    }

    /// Writer inputs take pre-rotation dimensions plus a transform whose translation scales
    /// proportionally with the downscaled frame.
    func encodingGeometry(forDisplaySize target: CGSize) -> (size: CGSize, transform: CGAffineTransform) {
        let display = displaySize
        var transform = preferredTransform
        if display.width > 0, display.height > 0 {
            transform.tx *= target.width / display.width
            transform.ty *= target.height / display.height
        }
        let isQuarterTurn = abs(transform.a) < 0.01 && abs(transform.d) < 0.01
        let size = isQuarterTurn ? CGSize(width: target.height, height: target.width) : target
        return (size, transform)
    }
}

/// Event-driven `AVAssetReader` -> `AVAssetWriter` sample drainer with responsive cancellation
/// and writer status monitoring.
enum DirectExportDrainer {
    private final class DrainState: @unchecked Sendable {
        let queue: DispatchQueue
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        let audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?
        let totalDuration: Double
        let tracker: DirectExportProgressTracker
        let continuation: CheckedContinuation<Void, Error>
        let cancellationFlag = BlockingCancellationFlag()
        var videoDone: Bool
        var audioDone: Bool
        var completed = false
        var statusObservation: NSKeyValueObservation?

        init(
            queueLabel: String,
            reader: AVAssetReader,
            writer: AVAssetWriter,
            videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
            totalDuration: Double,
            tracker: DirectExportProgressTracker,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.queue = DispatchQueue(label: queueLabel)
            self.reader = reader
            self.writer = writer
            self.videoPair = videoPair
            self.audioPair = audioPair
            self.totalDuration = totalDuration
            self.tracker = tracker
            self.continuation = continuation
            self.videoDone = videoPair == nil
            self.audioDone = audioPair == nil
        }

        deinit {
            statusObservation?.invalidate()
        }

        func start() {
            queue.async { [self] in
                guard !completed else { return }
                if cancellationFlag.isCancelled {
                    cancelOnQueue()
                    return
                }
                statusObservation = writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                    guard let self else { return }
                    self.queue.async { [self] in
                        guard !self.completed, self.writer.status != .writing else { return }
                        if self.writer.status == .cancelled || self.cancellationFlag.isCancelled {
                            self.cancelOnQueue()
                        } else {
                            self.fail(self.writer.error?.localizedDescription ?? "Writer failed while draining samples.")
                        }
                    }
                }
                if writer.status != .writing {
                    if writer.status == .cancelled || cancellationFlag.isCancelled {
                        cancelOnQueue()
                    } else {
                        fail(writer.error?.localizedDescription ?? "Writer stopped before draining samples.")
                    }
                    return
                }
                if let pair = videoPair {
                    pair.input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !self.videoDone, let pair = self.videoPair else { return }
                        self.drain(
                            output: pair.output,
                            input: pair.input,
                            isAudio: false,
                            failureMessage: "Failed to append video sample."
                        ) {
                            self.videoDone = true
                        }
                    }
                }
                if let pair = audioPair {
                    pair.input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !self.audioDone, let pair = self.audioPair else { return }
                        self.drain(
                            output: pair.output,
                            input: pair.input,
                            isAudio: true,
                            failureMessage: "Failed to append audio sample."
                        ) {
                            self.audioDone = true
                        }
                    }
                }
            }
        }

        func cancel() {
            cancellationFlag.cancel()
            queue.async { [self] in
                self.cancelOnQueue()
            }
        }

        private func cancelOnQueue() {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if !videoDone {
                if writer.status == .writing {
                    videoPair?.input.markAsFinished()
                }
                videoDone = true
            }
            if !audioDone {
                if writer.status == .writing {
                    audioPair?.input.markAsFinished()
                }
                audioDone = true
            }
            reader.cancelReading()
            writer.cancelWriting()
            continuation.resume(throwing: DirectRecordingExportError.cancelled)
        }

        private func drain(
            output: AVAssetReaderOutput,
            input: AVAssetWriterInput,
            isAudio: Bool,
            failureMessage: String,
            markDone: () -> Void
        ) {
            guard !completed else { return }
            while input.isReadyForMoreMediaData {
                if cancellationFlag.isCancelled {
                    cancelOnQueue()
                    return
                }
                guard writer.status == .writing else {
                    fail(writer.error?.localizedDescription ?? failureMessage)
                    return
                }
                let keepGoing: Bool = autoreleasepool {
                    if let buffer = output.copyNextSampleBuffer() {
                        if cancellationFlag.isCancelled {
                            cancelOnQueue()
                            return false
                        }
                        let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                        if !input.append(buffer) {
                            fail(writer.error?.localizedDescription ?? failureMessage)
                            return false
                        }
                        if (!isAudio || videoPair == nil), pts.isFinite {
                            tracker.reportPTS(
                                pts,
                                startSeconds: 0,
                                totalDuration: totalDuration,
                                startFraction: 0.08,
                                endFraction: 0.96
                            )
                        }
                        return true
                    } else {
                        input.markAsFinished()
                        markDone()
                        checkFinished()
                        return false
                    }
                }
                if !keepGoing { return }
            }
        }

        private func fail(_ message: String) {
            guard !completed else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            if !videoDone {
                if writer.status == .writing {
                    videoPair?.input.markAsFinished()
                }
                videoDone = true
            }
            if !audioDone {
                if writer.status == .writing {
                    audioPair?.input.markAsFinished()
                }
                audioDone = true
            }
            continuation.resume(throwing: DirectRecordingExportError.exportSessionFailed(message))
        }

        private func checkFinished() {
            guard !completed, videoDone, audioDone else { return }
            completed = true
            statusObservation?.invalidate()
            statusObservation = nil
            continuation.resume()
        }
    }

    static func drain(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        audioPair: (output: AVAssetReaderOutput, input: AVAssetWriterInput)?,
        totalDuration: Double,
        tracker: DirectExportProgressTracker,
        queueLabel: String = "com.capso.recordingkit.directexport.drain"
    ) async throws {
        let slot = DirectExportLockedSlot<DrainState>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = DrainState(
                    queueLabel: queueLabel,
                    reader: reader,
                    writer: writer,
                    videoPair: videoPair,
                    audioPair: audioPair,
                    totalDuration: totalDuration,
                    tracker: tracker,
                    continuation: cont
                )
                if slot.store(state) {
                    state.cancel()
                } else {
                    state.start()
                }
            }
        } onCancel: {
            slot.markCancelledAndTake()?.cancel()
        }
    }
}
