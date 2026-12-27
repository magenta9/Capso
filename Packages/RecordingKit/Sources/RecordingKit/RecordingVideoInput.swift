import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Counts complete video samples received by the writer. A sparse desktop can have
/// large PTS gaps even when no sample was lost.
public struct RecordingVideoWriteReport: Sendable, Equatable {
    public fileprivate(set) var received = 0
    public fileprivate(set) var filtered = 0
    public fileprivate(set) var notReady = 0
    public fileprivate(set) var droppedForBackpressure = 0
    public fileprivate(set) var failed = 0
    public fileprivate(set) var written = 0
    public fileprivate(set) var longestWrittenInterval: TimeInterval = 0

    public var dropped: Int { droppedForBackpressure + failed }
}

/// One per recording. Only this input's lock is held during a video append or
/// retry. Audio is free to make progress while the video encoder is saturated.
final class RecordingVideoInput: @unchecked Sendable {
    // Bounded independently of ScreenCaptureKit's 5/8-surface queue.
    static let maximumPendingFrames = 3
    static let maximumPendingBytes = 64 * 1024 * 1024
    static let maximumWait: Duration = .milliseconds(500)

    private struct PendingFrame {
        let sample: CMSampleBuffer
        let deadline: ContinuousClock.Instant
    }

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let timeline: PauseTimeline
    private let isReady: @Sendable (AVAssetWriterInput) -> Bool
    private let startSession: @Sendable (AVAssetWriter, CMTime) -> Void
    private let firstFrameWritten: @Sendable () -> Void
    private let frameLoss: @Sendable () -> Void
    private let lock = NSLock()
    private var accepting = true
    private var pending: [PendingFrame] = []
    private var retryBuffers = RecordingVideoBufferPool()
    private var retryTask: Task<Void, Never>?
    private var lastAcceptedPTS: CMTime = .invalid
    private var lastWrittenPTS: CMTime = .invalid
    private var counts = RecordingVideoWriteReport()

    init(
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        timeline: PauseTimeline,
        isReady: @escaping @Sendable (AVAssetWriterInput) -> Bool,
        startSession: @escaping @Sendable (AVAssetWriter, CMTime) -> Void,
        firstFrameWritten: @escaping @Sendable () -> Void,
        frameLoss: @escaping @Sendable () -> Void
    ) {
        self.writer = writer
        self.input = input
        self.timeline = timeline
        self.isReady = isReady
        self.startSession = startSession
        self.firstFrameWritten = firstFrameWritten
        self.frameLoss = frameLoss
    }

    var report: RecordingVideoWriteReport { lock.withLock { counts } }

    // The observer may inspect the report. Deliver the first loss after unlocking.
    private func withLossNotification<T>(_ update: () -> T) -> T {
        let (result, notify) = lock.withLock {
            let previous = counts.dropped
            let result = update()
            return (result, previous == 0 && counts.dropped > 0 && writer.status != .failed)
        }
        if notify { frameLoss() }
        return result
    }

    func append(_ sample: CMSampleBuffer) {
        withLossNotification {
            guard accepting else { return }
            counts.received += 1
            let rawPTS = sample.presentationTimeStamp
            guard rawPTS.isNumeric, let pts = timeline.adjustedTime(for: rawPTS), pts.isNumeric,
                  !lastAcceptedPTS.isValid || pts > lastAcceptedPTS else {
                counts.filtered += 1
                return
            }
            guard writer.status == .writing,
                  let timed = Self.retime(sample, from: rawPTS, to: pts) else {
                counts.failed += 1
                return
            }
            if !lastAcceptedPTS.isValid {
                startSession(writer, pts)
            }
            lastAcceptedPTS = pts

            drain()
            if pending.isEmpty, isReady(input) {
                write(timed)
                return
            }

            counts.notReady += 1
            // Keep recent frames so a sustained stall cannot leave the video far
            // behind narration. The pool bounds all copies, including those already
            // handed to the encoder, by the actual allocated size of a surface.
            if pending.count >= retryBuffers.limit {
                pending.removeFirst()
                counts.droppedForBackpressure += 1
            }
            guard let detached = retryBuffers.copy(timed) else {
                counts.droppedForBackpressure += 1
                return
            }
            pending.append(PendingFrame(sample: detached, deadline: .now + Self.maximumWait))
            scheduleRetry()
        }
    }

    private static func retime(_ sample: CMSampleBuffer, from rawPTS: CMTime, to pts: CMTime) -> CMSampleBuffer? {
        if pts == rawPTS { return sample }
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sample,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &copy
        ) == noErr else { return nil }
        return copy
    }

    private func write(_ sample: CMSampleBuffer) {
        guard input.append(sample) else {
            counts.failed += 1
            return
        }
        let pts = sample.presentationTimeStamp
        if lastWrittenPTS.isValid {
            counts.longestWrittenInterval = max(counts.longestWrittenInterval, (pts - lastWrittenPTS).seconds)
        } else {
            firstFrameWritten()
        }
        lastWrittenPTS = pts
        counts.written += 1
    }

    private func drain() {
        while let first = pending.first {
            if writer.status != .writing {
                counts.failed += 1
            } else if isReady(input) {
                write(first.sample)
            } else if first.deadline <= .now {
                counts.droppedForBackpressure += 1
            } else {
                return
            }
            pending.removeFirst()
        }
    }

    // The next screen update may be minutes away. Only a stalled input needs
    // a retry task, and each retained sample has its own finite deadline.
    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                guard let self, self.retry() else { return }
            }
        }
    }

    private func retry() -> Bool {
        withLossNotification {
            drain()
            if pending.isEmpty { retryTask = nil }
            return !pending.isEmpty
        }
    }

    func stopAccepting() -> Task<Void, Never>? {
        withLossNotification {
            accepting = false
            drain()
            return retryTask
        }
    }

    func markAsFinished() { input.markAsFinished() }

    func cancel() {
        lock.withLock {
            accepting = false
            retryTask?.cancel()
            retryTask = nil
            pending.removeAll()
        }
    }
}
