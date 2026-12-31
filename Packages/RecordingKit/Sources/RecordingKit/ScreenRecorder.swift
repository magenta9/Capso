// Packages/RecordingKit/Sources/RecordingKit/ScreenRecorder.swift

import Foundation
import SharedKit
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import os
@preconcurrency import ScreenCaptureKit

// MARK: - Debug Log

func capsoLog(_ msg: String) {
    #if DEBUG
    NSLog("[Capso] %@", msg)
    #endif
}

// MARK: - Errors

public enum RecordingError: Error, LocalizedError {
    case noMatchingDisplay, writerSetupFailed(String), writerFailedToStart
    case writerFailed(Error?), notRecording, alreadyRecording, cancelled, noFramesCaptured
    case windowNotFound(CGWindowID)

    public var errorDescription: String? {
        switch self {
        case .noMatchingDisplay: return "No matching display."
        case .writerSetupFailed(let r): return "Writer setup: \(r)"
        case .writerFailedToStart: return "Writer failed to start."
        case .writerFailed(let e): return "Writer: \(e?.localizedDescription ?? "?")"
        case .notRecording: return "Not recording."
        case .alreadyRecording: return "Already recording."
        case .cancelled: return "Cancelled."
        case .noFramesCaptured: return "No frames captured."
        case .windowNotFound(let id): return "Window not found: \(id)."
        }
    }
}

// MARK: - ScreenRecorder

@MainActor
@Observable
public final class ScreenRecorder {
    private static let excludedWindowLookupDelay: Duration = .milliseconds(30)
    private static let excludedWindowLookupAttempts = 8

    public internal(set) var state: RecordingState = .idle
    public private(set) var elapsedTime: TimeInterval = 0
    public private(set) var error: Error?
    public private(set) var videoPixelSize = CGSize.zero

    /// Checked against the actual window used to construct the single-window filter.
    @ObservationIgnored public var validateWindow: ((SCWindow) throws -> Void)?
    @ObservationIgnored public private(set) var pictureUnavailable = false

    /// Fires at most once per recording when ScreenCaptureKit stops the stream on its own.
    @ObservationIgnored
    public var onStreamInterrupted: (@MainActor (Error) -> Void)?

    /// Fires at most once per recording when free disk space drops below `DiskSpace.minimumToKeepRecording`.
    @ObservationIgnored
    public var onDiskSpaceLow: (@MainActor () -> Void)?

    /// Fires at most once per recording for each kind of audio problem.
    @ObservationIgnored
    public var onAudioIssue: (@MainActor (AudioIssue) -> Void)?

    /// Called off the main thread with the video origin in host seconds, even if the first image arrives late.
    @ObservationIgnored
    public var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?

    /// Called when the recording is paused or resumed, with the host time in seconds it happened at.
    @ObservationIgnored
    public var onPauseChanged: (@MainActor (_ isPaused: Bool, _ hostTime: TimeInterval) -> Void)?

    @ObservationIgnored
    private(set) var audioMonitor = AudioActivityMonitor()
    @ObservationIgnored
    private(set) var pauseTimeline = PauseTimeline()

    private static var inProgressDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/InProgress", isDirectory: true)
    }

    /// Where recordings are written until they are finished. Unlike the temporary
    /// directory, the system never empties it between a crash and the next launch.
    public static var recordingDirectory: URL { recordingDirectory(preferred: inProgressDirectory) }

    static func recordingDirectory(preferred: URL) -> URL {
        do {
            try FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)
            return preferred
        } catch {
            capsoLog("Can't create \(preferred.path): \(error)")
            return FileManager.default.temporaryDirectory
        }
    }

    /// Deletes files that failed recordings left behind long enough ago that nothing can still use them.
    public static func removeStaleRecordings() {
        removeStaleRecordings(in: inProgressDirectory, before: Date(timeIntervalSinceNow: -3 * 24 * 60 * 60),
                              defaults: .standard)
    }

    static func removeStaleRecordings(in directory: URL, before cutoff: Date, defaults: UserDefaults = .standard) {
        InterruptedRecording.removeStaleRecordings(in: directory, before: cutoff, defaults: defaults)
    }

    static let diskSpaceCheckInterval: TimeInterval = 10

    @ObservationIgnored
    var availableDiskBytes: (URL) -> Int64? = DiskSpace.availableBytes(at:)
    private var lastDiskSpaceCheck: TimeInterval = 0
    private var diskSpaceLowReported = false

    private var stream: SCStream?
    private var streamOutput: StreamOutput?
    private var recordingQueue: DispatchQueue?
    @ObservationIgnored private var writer = RecordingWriter()
    /// Retain this through the UI handoff so a relaunch cannot recover a recording
    /// that is still awaiting its first delivery or an explicit discard.
    public var recordingOutput: RecordingOutputFile? { writer.output }
    private var elapsedTimer: Timer?
    private var recordingStartTime: TimeInterval = 0
    @ObservationIgnored private var foreground: ForegroundMedia?
    private var outputFileURL: URL?
    var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var streamInterrupted = false

    public init() {}

    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = []
    ) async throws {
        capsoLog("startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        if config.agentSource == nil { foreground = ForegroundMedia() }
        state = .preparing
        error = nil
        elapsedTime = 0
        recordingConfig = config
        pauseTimeline = PauseTimeline()
        // A stopped stream can still dispatch samples. Never let them into the next take.
        writer = RecordingWriter()
        audioMonitor = AudioActivityMonitor()

        var started = false
        do {
            try Task.checkCancellation()
            let fileURL = Self.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).mov")
            outputFileURL = fileURL

            // Set up SCStream first (creates the dispatch queue)
            let streamSetup = try await setupStream(config: config, excludeWindowIDs: excludeWindowIDs)
            try checkPreparation()
            guard let recordingQueue, let stream else { throw RecordingError.writerFailedToStart }
            recordingSourceSize = streamSetup.sourceSize
            videoPixelSize = CGSize(width: streamSetup.dimensions.w, height: streamSetup.dimensions.h)

            // Create writer ON the recording dispatch queue (thread affinity —
            // AVAssetWriter's AAC encoder must be created and used on same thread)
            let wr = writer
            let cfg = config
            let timeline = pauseTimeline
            let onFirstFrame = onFirstVideoFrame
            let w = streamSetup.dimensions.w; let h = streamSetup.dimensions.h; let url = fileURL
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                recordingQueue.async {
                    do {
                        try wr.setup(
                            outputURL: url, config: cfg, videoWidth: w, videoHeight: h,
                            pauseTimeline: timeline, onFirstVideoFrame: onFirstFrame
                        )
                        cont.resume()
                    } catch { cont.resume(throwing: error) }
                }
            }
            try checkPreparation()
            try await stream.startCapture()
            started = true
            try checkPreparation()
            guard writer.output?.isCurrent == true else { throw RecordingError.writerFailedToStart }
            InterruptedRecording.mark(
                fileURL,
                format: config.format,
                profile: config.recoveryProfile,
                fileID: writer.output?.id,
                cursorTelemetryURL: config.cursorTelemetryURL,
                cameraVideoURL: config.cameraVideoURL,
                showsCursor: config.drawsCursorOverlay,
                recordingAreaSize: streamSetup.sourceSize,
                agentSource: config.agentSource
            )
            recordingStartTime = await withCheckedContinuation { continuation in
                recordingQueue.async {
                    let now = CMClockGetTime(CMClockGetHostTimeClock())
                    wr.activate(at: now)
                    continuation.resume(returning: now.seconds)
                }
            }
            try checkPreparation()
            guard writer.output?.isCurrent == true else { throw RecordingError.writerFailedToStart }
            audioMonitor.start(
                expectMicrophone: config.captureMicrophone,
                expectSystemAudio: config.captureSystemAudio,
                at: Date()
            )

            state = .recording
            startElapsedTimer()
            capsoLog("Recording started")
        } catch {
            if started && !streamInterrupted { try? await stream?.stopCapture() }
            writer.discardOutput()
            state = .idle; self.error = error; cleanup(); throw error
        }
    }

    public func cancelPreparation() {
        guard state == .preparing, error == nil else { return }
        error = RecordingError.cancelled
    }

    private func checkPreparation() throws {
        try Task.checkCancellation()
        if let error { throw error }
        if let error = writer.error { throw RecordingError.writerFailed(error) }
    }

    public func pause() {
        guard state == .recording else { return }
        // The writer stays active: frames captured before this moment may still be on their way.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.pause(at: now)
        state = .paused; stopElapsedTimer()
        onPauseChanged?(true, now.seconds)
    }

    public func resume() {
        guard state == .paused else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.resume(at: now)
        state = .recording; startElapsedTimer()
        onPauseChanged?(false, now.seconds)
    }

    /// A deliberate delete or restart must never enter the recovery queue.
    public func discardRecording() async {
        guard state.isActive, recordingConfig?.agentSource == nil else { return }
        state = .stopping
        stopElapsedTimer()
        _ = writer.deactivate()
        if let outputFileURL { InterruptedRecording.clear(for: outputFileURL) }
        await stopStream()
        writer.discardOutput()
        cleanup()
        state = .idle
    }

    private func stopStream() async {
        guard let stream, !streamInterrupted else { return }
        do { try await stream.stopCapture() }
        catch { capsoLog("stopCapture failed: \(error)") }
    }

    public func stopRecording() async throws -> RecordingResult {
        capsoLog("stopRecording state=\(state.rawValue)")
        guard state == .recording || state == .paused else { throw RecordingError.notRecording }

        state = .stopping
        stopElapsedTimer()
        elapsedTime = writer.deactivate() ?? elapsedTime
        if let cfg = recordingConfig, cfg.agentSource != nil, let url = outputFileURL {
            defer { cleanup(); state = .idle }
            let hasFrames = writer.hasVideoFrames
            // The writer discards empty files. Only movies with video can pass to recovery.
            if !hasFrames { writer.discardOutput() }
            var result = RecordingResult(fileURL: url, duration: elapsedTime, config: cfg,
                                         size: recordingSourceSize ?? .zero)
            if result.sourceFile?.identity.id != writer.output?.id { result.sourceFile = nil }
            return try await AgentRecordingStop.finish(result, hasFrames: hasFrames, stopStream: { done in
                guard let stream, !streamInterrupted else { return done(true) }
                // Only this stop request can use the detached stream. A blocked
                // system call must not block the main actor or its deadline.
                nonisolated(unsafe) let stopping = stream
                DispatchQueue.global(qos: .userInitiated).async {
                    stopping.stopCapture { error in done(error == nil) }
                }
            }, finishWriter: writer.finishAgentWriting)
        }
        await stopStream()

        do { try await writer.finalize() }
        catch {
            if case RecordingError.writerFailed = error, let url = outputFileURL {
                InterruptedRecording.awaitUserRecovery(for: url, snapshot: writer.output?.snapshot)
            }
            cleanup(); state = .idle
            throw error
        }

        guard let url = outputFileURL, let cfg = recordingConfig, let sealed = writer.output?.identity else {
            cleanup(); state = .idle; throw RecordingError.notRecording
        }

        let directSave = cfg.recoveryProfile?.completion == .save && cfg.cameraVideoURL == nil
        if directSave { InterruptedRecording.awaitUserRecovery(for: url, snapshot: sealed) }
        let result = RecordingResult(
            fileURL: directSave ? url : Self.moveToTemporaryDirectory(url),
            duration: elapsedTime,
            config: cfg,
            size: recordingSourceSize ?? .zero
        )
        capsoLog("Done: \(url.lastPathComponent) \(elapsedTime)s")
        cleanup(); state = .idle
        guard result.sourceFile?.identity == sealed else { throw CocoaError(.fileReadNoSuchFile) }
        return result
    }

    /// A finished recording needs no crash protection, so it goes where the system cleans up after us.
    public static func moveToTemporaryDirectory(_ url: URL) -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        // Keep the original if a destination exists or the volumes differ.
        guard let file = DeliveryFileSnapshot(url) else { return url }
        if renamex_np(url.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
        if url.deletingLastPathComponent().path == inProgressDirectory.path {
            InterruptedRecording.registerLeftover(file)
        }
        return url
    }

    // MARK: - SCStream

    private func setupStream(config: RecordingConfig, excludeWindowIDs: [CGWindowID]) async throws -> RecordingStreamSetup {
        let excludeSet = Set(excludeWindowIDs)
        let content = try await shareableContent(excludingWindowIDs: excludeSet)
        let target = try makeStreamTarget(for: config.target, resolution: config.resolution, content: content, excludeSet: excludeSet)
        let sc = SCStreamConfiguration()

        sc.width = target.dimensions.w
        sc.height = target.dimensions.h
        if let sourceRect = target.sourceRect {
            sc.sourceRect = sourceRect
        }
        sc.minimumFrameInterval = RecordingVideoGeometry.minimumFrameInterval(forFPS: config.fps)
        sc.showsCursor = config.showCursor
        sc.queueDepth = config.fps > 30 ? 8 : 5
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange  // NV12
        sc.ignoreShadowsSingleWindow = true

        if config.captureSystemAudio {
            sc.capturesAudio = true
            sc.sampleRate = 48000
            sc.excludesCurrentProcessAudio = true
            // Don't set channelCount — use default (stereo).
        }
        if config.captureMicrophone {
            sc.captureMicrophone = true
            sc.microphoneCaptureDeviceID = config.microphoneDeviceID
        }

        capsoLog("Stream: \(target.dimensions.w)x\(target.dimensions.h) NV12")

        let output = StreamOutput()
        if config.agentSource != nil {
            pictureUnavailable = false
            output.onPictureChange = { [weak self, weak output] unavailable in
                Task { @MainActor in
                    guard let self, let output, self.streamOutput === output else { return }
                    self.pictureUnavailable = unavailable
                }
            }
        }
        let captureStream = SCStream(filter: target.filter, configuration: sc, delegate: output)

        let wr = writer
        output.onVideo = { buf in wr.appendVideo(buf) }
        let monitor = audioMonitor
        output.onSystemAudio = { buf in
            monitor.systemAudioBuffer(at: Date())
            wr.appendSystemAudio(buf)
        }
        output.onMicAudio = { buf in
            monitor.microphoneBuffer(peakDecibels: AudioLevel.peakDecibels(of: buf), at: Date())
            wr.appendMicAudio(buf)
        }
        let outputID = ObjectIdentifier(output)
        output.onStreamStopped = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.streamOutput.map(ObjectIdentifier.init) == outputID else { return }
                self.handleStreamStopped(error: error)
            }
        }

        let queue = DispatchQueue(label: "com.capso.recording", qos: .userInteractive)
        self.recordingQueue = queue
        try captureStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        if config.captureSystemAudio {
            try captureStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        }
        if config.captureMicrophone {
            try captureStream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)
        }

        self.stream = captureStream; self.streamOutput = output
        return RecordingStreamSetup(dimensions: target.dimensions, sourceSize: target.sourceSize)
    }

    private func makeStreamTarget(
        for target: RecordingTarget,
        resolution: RecordingResolution,
        content: SCShareableContent,
        excludeSet: Set<CGWindowID>
    ) throws -> RecordingResolvedTarget {
        switch target {
        case .displayArea(let displayID, let rect):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw RecordingError.noMatchingDisplay
            }

            // Two layers of window exclusion:
            // 1. Per-window `sharingType = .none` on Capso's recording chrome.
            // 2. `SCContentFilter(excludingWindows:)` for OS versions or
            //    windows not covered by sharingType.
            let excludedWindows = excludeSet.isEmpty
                ? []
                : content.windows.filter { excludeSet.contains($0.windowID) }
            if !excludeSet.isEmpty, excludedWindows.count != excludeSet.count {
                let missingIDs = excludeSet.subtracting(excludedWindows.map(\.windowID))
                capsoLog("Proceeding without excluding windows: \(missingIDs)")
            }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let dimensions = RecordingVideoGeometry.dimensions(
                for: rect,
                pointPixelScale: CGFloat(filter.pointPixelScale), resolution: resolution
            )
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: rect,
                dimensions: dimensions,
                sourceSize: rect.size
            )

        case .window(let windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw RecordingError.windowNotFound(windowID)
            }
            try validateWindow?(window)
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let sourceSize = filter.contentRect.size
            let dimensions = RecordingVideoGeometry.dimensions(
                for: CGRect(origin: .zero, size: sourceSize),
                pointPixelScale: CGFloat(filter.pointPixelScale), resolution: resolution
            )
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: nil,
                dimensions: dimensions,
                sourceSize: sourceSize
            )
        }
    }

    private func shareableContent(excludingWindowIDs excludeSet: Set<CGWindowID>) async throws -> SCShareableContent {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !excludeSet.isEmpty else { return content }

        for attempt in 1...Self.excludedWindowLookupAttempts {
            let matchedIDs = Set(content.windows.map(\.windowID)).intersection(excludeSet)
            if matchedIDs == excludeSet {
                if attempt > 1 {
                    capsoLog("Excluded windows became visible after \(attempt) attempts")
                }
                return content
            }

            if attempt == Self.excludedWindowLookupAttempts {
                let missingIDs = excludeSet.subtracting(matchedIDs)
                capsoLog("Timed out waiting for excluded windows: \(missingIDs)")
                return content
            }

            try? await Task.sleep(for: Self.excludedWindowLookupDelay)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        return content
    }

    func handleStreamStopped(error: Error) {
        if state == .preparing {
            streamInterrupted = true
            if self.error == nil { self.error = error }
            return
        }
        guard state.isActive, !streamInterrupted else {
            capsoLog("Ignoring stream stop in state=\(state.rawValue)")
            return
        }
        capsoLog("Stream stopped unexpectedly: \(error)")
        streamInterrupted = true
        guard self.error == nil else { return }
        reportInterruption(error)
    }

    func handleWriterFailure(_ error: Error) {
        guard state.isActive, self.error == nil, !streamInterrupted else { return }
        // The stream itself is still running and needs to be stopped by stopRecording.
        let failure = RecordingError.writerFailed(error)
        self.error = failure
        reportInterruption(failure)
    }

    private func reportInterruption(_ error: Error) {
        elapsedTime = writer.deactivate() ?? elapsedTime
        stopElapsedTimer()
        onStreamInterrupted?(error)
    }

    private func startElapsedTimer() {
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.elapsedTimer != nil else { return }
                if let error = self.writer.error {
                    self.handleWriterFailure(error)
                    return
                }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                self.elapsedTime = now - self.recordingStartTime - self.pauseTimeline.totalPausedDuration(upTo: now)
                self.checkDiskSpaceIfDue(elapsed: self.elapsedTime)
                self.reportAudioIssues(at: Date())
            }
        }
    }

    func reportAudioIssues(at now: Date) {
        guard state == .recording else { return }
        for issue in audioMonitor.newIssues(at: now) {
            capsoLog("Audio issue: \(issue)")
            onAudioIssue?(issue)
        }
    }

    func checkDiskSpaceIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        guard let available = DiskSpace.availableBytesForRecording(
                  exportingTo: recordingConfig?.exportDirectoryURL,
                  availableBytes: availableDiskBytes
              ),
              available < DiskSpace.minimumToKeepRecording else { return }
        capsoLog("Free disk space low (\(available) bytes), stopping recording")
        diskSpaceLowReported = true
        onDiskSpaceLow?()
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate(); elapsedTimer = nil
    }

    private func cleanup() {
        if let outputFileURL { InterruptedRecording.clear(for: outputFileURL) }
        outputFileURL = nil
        stream = nil; streamOutput = nil; recordingConfig = nil; recordingQueue = nil; recordingSourceSize = nil
        streamInterrupted = false
        lastDiskSpaceCheck = 0; diskSpaceLowReported = false
        writer.reset(); stopElapsedTimer()
        foreground = nil
    }
}

private struct RecordingStreamSetup: Sendable {
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
}

private struct RecordingResolvedTarget {
    let filter: SCContentFilter
    let sourceRect: CGRect?
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
}

struct RecordingVideoDimensions: Sendable, Equatable {
    let w: Int
    let h: Int
}

enum RecordingVideoGeometry {
    static func dimensions(for rect: CGRect, pointPixelScale: CGFloat,
                           resolution: RecordingResolution = .original) -> RecordingVideoDimensions {
        let pixels = resolution.pixelSize(for: rect.size, scale: pointPixelScale)
        return RecordingVideoDimensions(w: Int(pixels.width), h: Int(pixels.height))
    }

    /// 10% under the frame duration: a frame that VSync jitter brings in slightly early
    /// would otherwise be dropped, costing a whole extra refresh.
    static func minimumFrameInterval(forFPS fps: Int) -> CMTime {
        CMTime(seconds: 0.9 / Double(max(1, fps)), preferredTimescale: 600)
    }
}

// MARK: - RecordingWriter

/// Writer architecture:
/// - All inputs added before startWriting
/// - .mov container
/// - AAC 48kHz 256kbps with quality + strategy keys
/// - The session starts at activation, independent of when the first complete frame arrives
/// - Paused time is cut out by PTS, so buffers may arrive late without being lost
final class RecordingWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var outputFile: RecordingOutputFile?
    var output: RecordingOutputFile? { lock.withLock { outputFile } }
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var startPTS: CMTime?
    private var endPTS: CMTime?
    private var earlyFrame: CMSampleBuffer?
    private var pauseTimeline = PauseTimeline()
    private var onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
    // Keep one image for both retry and the final hold. Its timestamp is
    // already adjusted for activation and pauses, even when queued.
    private var latestFrame: CMSampleBuffer?
    private var lastWrittenPTS: CMTime?
    private let videoReady: @Sendable (AVAssetWriterInput) -> Bool
    private var frameDuration = CMTime.invalid
    private var lastSystemAudioPTS = CMTime.negativeInfinity
    private var lastMicAudioPTS = CMTime.negativeInfinity
    private var startupSystem = RecordingStartupAudio()
    private var startupMic = RecordingStartupAudio()

    init(videoReady: @escaping @Sendable (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData }) {
        self.videoReady = videoReady
    }

    private var needsAppend: Bool { latestFrame?.presentationTimeStamp != lastWrittenPTS }
    var hasVideoFrames: Bool { lock.withLock { latestFrame != nil } }
    var hasWrittenFrames: Bool { lock.withLock { lastWrittenPTS != nil } }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return assetWriter?.status == .failed ? assetWriter?.error : nil
    }

    /// Set up the writer with ALL inputs, then startWriting.
    func setup(
        outputURL: URL, config: RecordingConfig, videoWidth: Int, videoHeight: Int,
        pauseTimeline: PauseTimeline, onFirstVideoFrame: (@Sendable (TimeInterval) -> Void)?
    ) throws {
        lock.lock(); defer { lock.unlock() }

        // .mov container (NOT .mp4)
        let w: AVAssetWriter
        do { w = try AVAssetWriter(outputURL: outputURL, fileType: .mov) }
        catch { throw RecordingError.writerSetupFailed(error.localizedDescription) }
        w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        // Video input: H.264, no B-frames
        let pixels = Float(videoWidth * videoHeight)
        let ref = Float(1920 * 1080)
        let fpsR = Float(min(config.fps, 60)) / 30.0
        let bitrate = 5_000_000 + pixels / ref * 2_000_000 + fpsR * 5_000_000

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: videoWidth,
            AVVideoHeightKey: videoHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: config.fps * 2,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]

        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vi.expectsMediaDataInRealTime = true
        guard w.canAdd(vi) else { throw RecordingError.writerSetupFailed("Can't add video input") }
        w.add(vi)
        videoInput = vi

        // Two separate audio inputs: one for system audio, one for the microphone.
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 256_000,
            AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
        ]

        if config.captureSystemAudio {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            ai.metadata = RecordingAudioTrackMetadata.systemAudio.items
            if w.canAdd(ai) { w.add(ai); sysAudioInput = ai }
        } else { sysAudioInput = nil }

        if config.captureMicrophone {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            ai.metadata = RecordingAudioTrackMetadata.microphone.items
            if w.canAdd(ai) { w.add(ai); micAudioInput = ai }
        } else { micAudioInput = nil }

        // Start writing — all inputs already added.
        assetWriter = w
        guard w.startWriting() else {
            capsoLog("startWriting FAILED: \(String(describing: w.error))")
            throw RecordingError.writerFailedToStart
        }
        guard let file = RecordingOutputFile(outputURL), file.tryLock() else { throw RecordingError.writerFailedToStart }
        outputFile = file
        capsoLog("Writer started: \(videoWidth)x\(videoHeight), sysAudio=\(sysAudioInput != nil), mic=\(micAudioInput != nil)")

        resetTiming()
        frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, config.fps)))
        self.pauseTimeline = pauseTimeline
        self.onFirstVideoFrame = onFirstVideoFrame
    }

    private func resetTiming() {
        startPTS = nil; endPTS = nil; earlyFrame = nil
        onFirstVideoFrame = nil
        latestFrame = nil; lastWrittenPTS = nil
        lastSystemAudioPTS = .negativeInfinity; lastMicAudioPTS = .negativeInfinity
        startupSystem = RecordingStartupAudio()
        startupMic = RecordingStartupAudio()
    }

    func activate(at time: CMTime) {
        let callback: (@Sendable (TimeInterval) -> Void)? = lock.withLock {
            guard startPTS == nil, let writer = assetWriter, writer.status == .writing else { return nil }
            startPTS = time
            writer.startSession(atSourceTime: time)
            if let earlyFrame { writeVideo(earlyFrame) }
            earlyFrame = nil
            return onFirstVideoFrame
        }
        callback?(time.seconds)
    }

    func deactivate(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> TimeInterval? {
        lock.withLock {
            guard let startPTS, endPTS == nil else { return nil }
            let paused = pauseTimeline.totalPausedDuration(upTo: time.seconds)
            let end = time - CMTime(seconds: paused, preferredTimescale: time.timescale)
            endPTS = end
            return (end - startPTS).seconds
        }
    }

    func appendVideo(_ buf: CMSampleBuffer) {
        lock.withLock {
            // A static window may send its only complete frame before startCapture returns.
            guard assetWriter != nil else { return }
            guard startPTS != nil else {
                earlyFrame = buf
                return
            }
            writeVideo(buf)
        }
    }

    private func writeVideo(_ buf: CMSampleBuffer) {
        guard let startPTS, endPTS == nil, let w = assetWriter, w.status == .writing,
              let vi = videoInput,
              let adjusted = pauseTimeline.adjustedTime(for: buf.presentationTimeStamp) else { return }
        if let latestFrame, adjusted <= latestFrame.presentationTimeStamp { return }

        // Try the previous change first, without waiting on the capture queue.
        // Under sustained pressure only the newest change survives.
        let canAppend = !needsAppend || appendLatest(to: vi)
        // A replacement still covers activation until the first append succeeds.
        let pts = lastWrittenPTS == nil ? startPTS : adjusted
        guard let retimed = Self.copy(buf, presentationTime: pts) else { return }
        latestFrame = retimed
        if canAppend { _ = appendLatest(to: vi) }
    }

    private func appendLatest(to input: AVAssetWriterInput) -> Bool {
        guard let latestFrame, videoReady(input) else { return false }
        guard input.append(latestFrame) else {
            capsoLog("Video append failed")
            return false
        }
        if lastWrittenPTS == nil {
            startupSystem.write(to: sysAudioInput)
            startupMic.write(to: micAudioInput)
            startupSystem = RecordingStartupAudio()
            startupMic = RecordingStartupAudio()
        }
        lastWrittenPTS = latestFrame.presentationTimeStamp
        return true
    }

    private static func copy(_ buf: CMSampleBuffer, presentationTime: CMTime, duration: CMTime? = nil) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: duration ?? CMSampleBufferGetDuration(buf),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: buf,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &copy
        ) == noErr else { return nil }
        return copy
    }

    private var sysAudioLogCount = 0
    private var micAudioLogCount = 0

    // A static window may never provide another image to unblock startup audio.
    private func retryFirstFrameIfNeeded() {
        guard lastWrittenPTS == nil, latestFrame != nil, endPTS == nil,
              assetWriter?.status == .writing, let videoInput else { return }
        _ = appendLatest(to: videoInput)
    }

    func appendSystemAudio(_ buf: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        retryFirstFrameIfNeeded()
        writeAudio(buf, to: sysAudioInput, startup: &startupSystem, lastPTS: &lastSystemAudioPTS,
                   logCount: &sysAudioLogCount, label: "sys")
    }

    func appendMicAudio(_ buf: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        retryFirstFrameIfNeeded()
        writeAudio(buf, to: micAudioInput, startup: &startupMic, lastPTS: &lastMicAudioPTS,
                   logCount: &micAudioLogCount, label: "mic")
    }

    private func writeAudio(
        _ buf: CMSampleBuffer,
        to input: AVAssetWriterInput?,
        startup: inout RecordingStartupAudio,
        lastPTS: inout CMTime,
        logCount: inout Int,
        label: String
    ) {
        guard let startPTS, endPTS == nil, let input, let w = assetWriter, w.status == .writing,
              let formatDesc = CMSampleBufferGetFormatDescription(buf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              asbd.mSampleRate > 0 else { return }

        let sampleCount = CMSampleBufferGetNumSamples(buf)
        if logCount == 0, lastWrittenPTS != nil {
            capsoLog("\(label) audio: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) samples=\(sampleCount)")
        }

        let segments = pauseTimeline.audioSegments(
            pts: CMSampleBufferGetPresentationTimeStamp(buf),
            duration: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(asbd.mSampleRate)),
            sampleCount: sampleCount
        )
        for segment in segments where segment.presentationTime >= startPTS && segment.presentationTime > lastPTS {
            guard lastWrittenPTS == nil || input.isReadyForMoreMediaData,
                  let clean = Self.createCleanAudioBuffer(buf, segment: segment, formatDesc: formatDesc, asbd: asbd)
            else { continue }
            if lastWrittenPTS == nil {
                startup.append(clean)
                lastPTS = segment.presentationTime
            } else if input.append(clean) {
                lastPTS = segment.presentationTime
                if logCount == 0 { capsoLog("\(label) append OK"); logCount += 1 }
            } else if logCount < 3 {
                capsoLog("\(label) append FAILED: \(String(describing: w.error))"); logCount += 1
            }
        }
    }

    /// Creates a clean CMSampleBuffer holding `segment` of the SCStream audio data,
    /// preserving the channel layout. We deep-copy the sample data so AVAssetWriter
    /// doesn't hold on to buffers owned by the SCStream lifecycle.
    static func createCleanAudioBuffer(
        _ buf: CMSampleBuffer,
        segment: PauseTimeline.AudioSegment,
        formatDesc: CMFormatDescription,
        asbd: AudioStreamBasicDescription
    ) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetDataBuffer(buf) else { return nil }

        // Non-interleaved audio stores each channel's samples one after the other.
        let isPlanar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let planes = isPlanar ? Int(asbd.mChannelsPerFrame) : 1
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        guard planes > 0, bytesPerFrame > 0 else { return nil }
        let sourceStride = CMBlockBufferGetDataLength(source) / planes
        let planeLength = segment.sampleRange.count * bytesPerFrame
        guard segment.sampleRange.upperBound * bytesPerFrame <= sourceStride else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: planeLength * planes,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: planeLength * planes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }

        var destination: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destination
        ) == noErr, let destination else { return nil }

        for plane in 0..<planes {
            guard CMBlockBufferCopyDataBytes(
                source,
                atOffset: plane * sourceStride + segment.sampleRange.lowerBound * bytesPerFrame,
                dataLength: planeLength,
                destination: destination + plane * planeLength
            ) == noErr else { return nil }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: segment.presentationTime,
            decodeTimeStamp: .invalid
        )
        var result: CMSampleBuffer?
        // sampleSize = 0 means "figure it out from the format description"
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDesc,
            sampleCount: segment.sampleRange.count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &result
        ) == noErr else { return nil }
        return result
    }

    private struct Refs: @unchecked Sendable {
        let w: AVAssetWriter?
        let output: RecordingOutputFile?
        let v: AVAssetWriterInput?
        let sa: AVAssetWriterInput?
        let ma: AVAssetWriterInput?
        let end: CMTime?
        let lastFrame: CMSampleBuffer?
        let frameDuration: CMTime
        let videoReady: @Sendable (AVAssetWriterInput) -> Bool
        let pending: Bool
        let hasWrittenFrames: Bool
        let startupSystem: RecordingStartupAudio
        let startupMic: RecordingStartupAudio

        private func append(_ sample: CMSampleBuffer, by deadline: ContinuousClock.Instant) async -> Bool {
            guard let w, let v else { return false }
            while w.status == .writing {
                let now = ContinuousClock.now
                guard now < deadline else {
                    Logger(subsystem: "com.awesomemacapps.capso", category: "Recording")
                        .warning("Video input stayed busy at stop. Finalizing the available frames.")
                    return false
                }
                if videoReady(v), v.append(sample) { return true }
                guard w.status == .writing else { return false }
                do { try await Task.sleep(until: min(deadline, now + .milliseconds(5)), clock: .continuous) }
                catch { return false }
            }
            return false
        }

        func finishInputs() async -> Bool {
            guard let w, w.status == .writing else { return hasWrittenFrames }
            var hasVideo = hasWrittenFrames
            let deadline = ContinuousClock.now + .seconds(2)
            if !hasVideo, let lastFrame, pending {
                guard await append(lastFrame, by: deadline) else { return false }
                hasVideo = true
                startupSystem.write(to: sa)
                startupMic.write(to: ma)
            }
            // Let the interleaver drain video even when an audio track is empty.
            sa?.markAsFinished()
            ma?.markAsFinished()
            if let end, let lastFrame {
                // Both writes share one deadline. Never append the hold ahead of a pending change.
                let ready = pending && hasWrittenFrames ? await append(lastFrame, by: deadline) : true
                let tailPTS = end - frameDuration
                if ready, tailPTS - lastFrame.presentationTimeStamp >= frameDuration,
                   let tail = RecordingWriter.copy(lastFrame, presentationTime: tailPTS, duration: frameDuration) {
                    _ = await append(tail, by: deadline)
                }
                guard w.status == .writing else { return hasVideo }
                if hasVideo { w.endSession(atSourceTime: end) }
            }
            if hasVideo { v?.markAsFinished() }
            return hasVideo
        }

        func discardOutput() {
            // cancelWriting can unlink the path itself.
            guard let w, let output, let identity = output.identity,
                  hasWrittenFrames || identity == output.initialIdentity else { return }
            if w.status == .writing { w.cancelWriting() }
            _ = try? output.identity?.removeIfCurrent(at: output.url)
        }

        func seal() async -> AgentRecordingStop.WriterResult {
            guard await finishInputs() else {
                discardOutput()
                return .noFrames
            }
            guard let w, w.status == .writing, let output, output.isCurrent else { return .unfinished }
            await w.finishWriting()
            return w.status == .completed && output.isCurrent ? .sealed : .unfinished
        }
    }

    private func refs() -> Refs {
        lock.lock(); defer { lock.unlock() }
        return Refs(w: assetWriter, output: outputFile, v: videoInput, sa: sysAudioInput, ma: micAudioInput,
                    end: endPTS, lastFrame: latestFrame, frameDuration: frameDuration,
                    videoReady: videoReady, pending: needsAppend, hasWrittenFrames: lastWrittenPTS != nil,
                    startupSystem: startupSystem, startupMic: startupMic)
    }

    func discardOutput() {
        _ = deactivate()
        refs().discardOutput()
    }

    func finishAgentWriting(_ done: @escaping AgentRecordingStop.WriterCompletion) {
        let inputs = refs()
        // Keep this session's writer alive independently of recorder cleanup.
        Task.detached(priority: .userInitiated) {
            done(await inputs.seal())
        }
    }

    func finalize() async throws {
        let inputs = refs()
        // A cancelled caller must still drain the last image within the same deadline.
        let result = await Task.detached { await inputs.seal() }.value
        switch result {
        case .sealed: return
        case .noFrames: throw RecordingError.noFramesCaptured
        case .unfinished: throw RecordingError.writerFailed(inputs.w?.error)
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        assetWriter = nil; videoInput = nil; sysAudioInput = nil; micAudioInput = nil
        outputFile = nil
        resetTiming()
        sysAudioLogCount = 0; micAudioLogCount = 0
    }
}

// MARK: - StreamOutput

private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onPictureChange: (@Sendable (Bool) -> Void)?
    private var missingPicture = false
    var onVideo: ((CMSampleBuffer) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    var onMicAudio: ((CMSampleBuffer) -> Void)?
    var onStreamStopped: (@Sendable (Error) -> Void)?
    private var sysAudioCount = 0
    private var micAudioCount = 0

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        capsoLog("SCStream error: \(error)")
        onStreamStopped?(error)
    }

    func stream(_ s: SCStream, didOutputSampleBuffer buf: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buf.isValid else { return }
        switch type {
        case .screen:
            guard let att = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let sv = att.first?[.status] as? Int,
                  let st = SCFrameStatus(rawValue: sv) else { return }
            if let onPictureChange {
                // An idle frame means the content has not changed.
                let missing = st == .blank || st == .suspended
                if missing != missingPicture {
                    missingPicture = missing
                    onPictureChange(missing)
                }
            }
            guard st == .complete else { return }
            onVideo?(buf)
        case .audio:
            sysAudioCount += 1
            if sysAudioCount <= 3 { capsoLog("System audio frame #\(sysAudioCount)") }
            onSystemAudio?(buf)
        case .microphone:
            micAudioCount += 1
            if micAudioCount <= 3 { capsoLog("Mic audio frame #\(micAudioCount)") }
            onMicAudio?(buf)
        @unknown default: break
        }
    }
}
