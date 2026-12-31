import AVFoundation
import CoreMedia
import Foundation
import class SharedKit.RecordingOutputFile
import struct SharedKit.DeliveryFileSnapshot

/// Maps host clock times to times in the camera video, which starts when the screen
/// recording does and leaves out the same pauses.
struct CameraTimestampMapper: Sendable {
    static let timescale: CMTimeScale = 600

    private(set) var origin: TimeInterval?
    private var pauses: [(start: TimeInterval, end: TimeInterval?)] = []
    private var lastPTS: CMTime?

    /// The first origin wins.
    mutating func setOrigin(hostTime: TimeInterval) {
        if origin == nil { origin = hostTime }
    }

    /// Does nothing while already paused.
    mutating func pause(at hostTime: TimeInterval) {
        if let last = pauses.last, last.end == nil { return }
        pauses.append((hostTime, nil))
    }

    mutating func resume(at hostTime: TimeInterval) {
        guard let last = pauses.last, last.end == nil else { return }
        pauses[pauses.count - 1].end = max(last.start, hostTime)
    }

    func isPaused(at hostTime: TimeInterval) -> Bool {
        pauses.contains { $0.start <= hostTime && hostTime < ($0.end ?? .infinity) }
    }

    /// Records a timestamp written directly (e.g. a synthetic frame at `.zero`)
    /// so later frames cannot reuse the same PTS.
    mutating func markWritten(_ pts: CMTime) {
        if let lastPTS, pts <= lastPTS { return }
        lastPTS = pts
    }

    /// `nil` before the origin, inside a pause, or if it wouldn't come after the last time returned.
    mutating func adjustedPTS(for hostTime: TimeInterval) -> CMTime? {
        guard hostTime.isFinite, let origin, hostTime >= origin, !isPaused(at: hostTime) else { return nil }
        let paused = pauses.reduce(0) { total, pause in
            guard let end = pause.end, end <= hostTime else { return total }
            return total + max(0, end - max(pause.start, origin))
        }
        let pts = CMTime(seconds: hostTime - origin - paused, preferredTimescale: Self.timescale)
        if let lastPTS, pts <= lastPTS { return nil }
        lastPTS = pts
        return pts
    }
}

/// Writes camera frames to their own movie, in sync with a screen recording.
public final class CameraTrackRecorder: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    // Guarded by `lock`.
    private var mapper = CameraTimestampMapper()
    private var writer: AVAssetWriter?
    private var output: RecordingOutputFile?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    /// The newest frame from before the origin was known.
    private var earlyFrame: CVPixelBuffer?
    private var hasWrittenFrames = false
    private var isClosed = false

    private let onStart: (@Sendable (DeliveryFileSnapshot) -> Void)?

    public init(url: URL, onStart: (@Sendable (DeliveryFileSnapshot) -> Void)? = nil) {
        self.onStart = onStart
        self.url = url
    }

    // MARK: - Timeline

    /// Sets the host time, in seconds, at which the camera video starts.
    public func setOrigin(hostTime: TimeInterval) {
        lock.withLock {
            mapper.setOrigin(hostTime: hostTime)
            if let earlyFrame, !hasWrittenFrames, !isClosed {
                write(earlyFrame, at: .zero)
            }
            earlyFrame = nil
        }
    }

    public func pause(at hostTime: TimeInterval) {
        lock.withLock { mapper.pause(at: hostTime) }
    }

    public func resume(at hostTime: TimeInterval) {
        lock.withLock { mapper.resume(at: hostTime) }
    }

    // MARK: - Frames

    /// - Parameter clock: The clock the buffer's timestamps are on; `nil` means the host clock.
    func append(_ sampleBuffer: CMSampleBuffer, clock: CMClock?) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let hostClock = CMClockGetHostTimeClock()
        if let clock, clock !== hostClock {
            time = CMSyncConvertTime(time, from: clock, to: hostClock)
        }
        guard time.isNumeric else { return }
        append(pixelBuffer, hostTime: time.seconds)
    }

    func append(_ pixelBuffer: CVPixelBuffer, hostTime: TimeInterval) {
        lock.withLock {
            guard !isClosed else { return }
            // Set up on the first frame, so that the recording's first frame isn't held up by it.
            if writer == nil, !startWriter(matching: pixelBuffer) {
                isClosed = true
                return
            }
            guard mapper.origin != nil else {
                earlyFrame = pixelBuffer
                return
            }
            if hasWrittenFrames {
                guard let pts = mapper.adjustedPTS(for: hostTime) else { return }
                write(pixelBuffer, at: pts)
            } else if !mapper.isPaused(at: hostTime) {
                // Covers the moment before the camera's first frame, which would otherwise have no picture.
                write(pixelBuffer, at: .zero)
            }
        }
    }

    private func write(_ pixelBuffer: CVPixelBuffer, at time: CMTime) {
        guard let input, input.isReadyForMoreMediaData, let adaptor else { return }
        if adaptor.append(pixelBuffer, withPresentationTime: time) {
            hasWrittenFrames = true
            mapper.markWritten(time)
        } else {
            NSLog("[Capso] Camera track append failed: %@", String(describing: writer?.error))
        }
    }

    private func startWriter(matching pixelBuffer: CVPixelBuffer) -> Bool {
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            // Keeps the file readable if the app quits before the recording is finished.
            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: max(2, CVPixelBufferGetWidth(pixelBuffer) & ~1),
                AVVideoHeightKey: max(2, CVPixelBufferGetHeight(pixelBuffer) & ~1),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 6_000_000,
                    AVVideoMaxKeyFrameIntervalDurationKey: 1,
                    AVVideoAllowFrameReorderingKey: false,
                ] as [String: Any],
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            guard let output = RecordingOutputFile(url) else { throw CocoaError(.fileWriteUnknown) }
            self.output = output
            if let file = DeliveryFileSnapshot(url), file.identity.id == output.id { onStart?(file) }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            return true
        } catch {
            NSLog("[Capso] Camera track setup failed: %@", String(describing: error))
            return false
        }
    }

    // MARK: - Finishing

    /// Returns the finished movie, or `nil` if there is nothing worth keeping.
    public func finish() async -> URL? {
        await finishFile()?.currentURL
    }

    func finishFile() async -> DeliveryFileSnapshot? {
        guard let (writer, output) = close(keepingFrames: true) else { return nil }
        if writer.status == .writing { await writer.finishWriting() }
        guard let file = DeliveryFileSnapshot(url), file.identity.id == output.id else { return nil }
        if writer.status == .completed { return file }

        NSLog("[Capso] Camera track didn't finish: %@", String(describing: writer.error))
        // What was written before a failure can usually still be played.
        if (try? await AVURLAsset(url: url).load(.isPlayable)) == true, file.currentURL != nil { return file }
        file.removeIfCurrent()
        return nil
    }

    /// Stops recording and deletes the movie.
    public func discard() {
        _ = close(keepingFrames: false)
    }

    /// Returns the writer if it still has to be finished.
    private func close(keepingFrames: Bool) -> (AVAssetWriter, RecordingOutputFile)? {
        lock.withLock {
            isClosed = true
            earlyFrame = nil
            defer { writer = nil; output = nil; input = nil; adaptor = nil }
            guard let writer, let output, output.isCurrent else { return nil }
            guard keepingFrames, hasWrittenFrames else {
                guard hasWrittenFrames || output.identity == output.initialIdentity else { return nil }
                if writer.status == .writing { writer.cancelWriting() }
                if let identity = output.identity { _ = try? identity.removeIfCurrent(at: url) }
                return nil
            }
            if writer.status == .writing { input?.markAsFinished() }
            return (writer, output)
        }
    }
}
