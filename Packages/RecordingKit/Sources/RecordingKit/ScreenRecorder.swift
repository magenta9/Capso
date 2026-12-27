// Packages/RecordingKit/Sources/RecordingKit/ScreenRecorder.swift

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import VideoToolbox
import struct SharedKit.DeliveryFileIdentity
import enum SharedKit.RecordingResolution
import enum SharedKit.VideoCodec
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
    case writerFailed(Error?, canRecover: Bool = false), notRecording, alreadyRecording, noFramesCaptured
    case windowNotFound(CGWindowID)

    public var errorDescription: String? {
        switch self {
        case .noMatchingDisplay: return "No matching display."
        case .writerSetupFailed(let r): return "Writer setup: \(r)"
        case .writerFailedToStart: return "Writer failed to start."
        case .writerFailed(let e, _): return "Writer: \(e?.localizedDescription ?? "?")"
        case .notRecording: return "Not recording."
        case .alreadyRecording: return "Already recording."
        case .noFramesCaptured: return "No frames captured."
        case .windowNotFound(let id): return "Window not found: \(id)."
        }
    }
}

// MARK: - ScreenRecorder

@MainActor
@Observable
public final class ScreenRecorder {
    private static let windowLookupDelay: Duration = .milliseconds(30)
    private static let windowLookupAttempts = 8

    public internal(set) var state: RecordingState = .idle
    public private(set) var elapsedTime: TimeInterval = 0
    /// Whole-second elapsed time for UI labels so SwiftUI only refreshes on second transitions.
    public private(set) var displayedElapsedSeconds: Int = 0

    /// Fires at most once per recording when ScreenCaptureKit stops the stream on its own.
    @ObservationIgnored
    public var onStreamInterrupted: (@MainActor (Error) -> Void)?

    /// Fires at most once per recording when free disk space drops below `DiskSpace.minimumToKeepRecording`.
    @ObservationIgnored
    public var onDiskSpaceLow: (@MainActor () -> Void)?

    /// Delivery settings can change before the user stops the recording.
    @ObservationIgnored
    public var exportDirectoryForDiskChecks: (@MainActor () -> URL?)?

    /// Terminal encoder or file errors end the session even after a loss warning was dismissed.
    @ObservationIgnored
    public var onWriterFailure: (@MainActor (Error) -> Void)?

    /// Fires once on the first unrecoverable loss of an eligible video sample.
    @ObservationIgnored
    public var onVideoFrameLoss: (@MainActor () -> Void)?
    public private(set) var lastVideoWriteReport = RecordingVideoWriteReport()

    /// Fires at most once per recording for each kind of audio problem.
    @ObservationIgnored
    public var onAudioIssue: (@MainActor (AudioIssue) -> Void)?

    /// Called when the recording is paused or resumed, with the host time in seconds it happened at.
    @ObservationIgnored
    public var onPauseChanged: (@MainActor (_ isPaused: Bool, _ hostTime: TimeInterval) -> Void)?

    /// Called when a tracked `.window` recording moves to a new global top-left CG frame or display.
    @ObservationIgnored
    public var onTrackedWindowFrameChanged: (@MainActor (_ globalCGFrame: CGRect, _ displayID: CGDirectDisplayID) -> Void)?

    @ObservationIgnored
    let audioMonitor = AudioActivityMonitor()
    @ObservationIgnored
    private(set) var pauseTimeline = PauseTimeline()

    nonisolated private static let inProgressDirectory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Capso/InProgress", isDirectory: true)

    /// Where recordings are written until they are finished. Unlike the temporary
    /// directory, the system never empties it between a crash and the next launch.
    nonisolated public static var recordingDirectory: URL { recordingDirectory(preferred: inProgressDirectory) }

    nonisolated static func recordingDirectory(preferred: URL) -> URL {
        do {
            try FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)
            return preferred
        } catch {
            capsoLog("Can't create \(preferred.path): \(error)")
            return FileManager.default.temporaryDirectory
        }
    }

    /// Prune only verified leftovers in the local recording directory.
    nonisolated public static func removeStaleRecordings() {
        removeStaleRecordings(in: inProgressDirectory, before: Date(timeIntervalSinceNow: -3 * 24 * 60 * 60))
    }

    nonisolated static func removeStaleRecordings(
        in directory: URL, before cutoff: Date, defaults: UserDefaults = .standard
    ) {
        InterruptedRecording.removeStaleRecordings(in: directory, before: cutoff, defaults: defaults)
    }

    static let diskSpaceCheckInterval: TimeInterval = 10
    static let audioIssueCheckInterval: TimeInterval = 1

    @ObservationIgnored
    var availableDiskBytes: @Sendable (URL) -> Int64? = DiskSpace.availableBytes(at:)

    private enum DiskVolume { case recording, export }

    private struct DiskSpaceCheck {
        let directory: URL?
        var recheckSessionID: UInt64?
        var superseded = false
    }

    @ObservationIgnored
    private var recordingSessionID: UInt64 = 0
    @ObservationIgnored
    private var diskSpaceChecks: [DiskVolume: DiskSpaceCheck] = [:]
    @ObservationIgnored
    private var diskSpaceCheckWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastDiskSpaceCheck: TimeInterval = 0
    private var lastAudioIssueCheck: TimeInterval = 0
    private var diskSpaceLowReported = false

    private var stream: SCStream?
    @ObservationIgnored private var activeIncludedOverlayWindowIDs: [CGWindowID] = []
    @ObservationIgnored private var activeWindowCaptureDisplayID: CGDirectDisplayID?
    @ObservationIgnored private var activeWindowSourceRect: CGRect?
    @ObservationIgnored private var windowStreamConfiguration: SCStreamConfiguration?
    @ObservationIgnored private var windowTrackingTask: Task<Void, Never>?
    @ObservationIgnored private var windowUpdateTask: Task<Bool, Never>?
    @ObservationIgnored private var pendingWindowOverlayRetry = false
    private var streamOutput: StreamOutput?
    private(set) var writer: RecordingWriter
    private var elapsedTimer: Timer?
    @ObservationIgnored
    private var recordingStartUptime: TimeInterval?
    @ObservationIgnored
    private var elapsedTimeBase: TimeInterval = 0
    var outputFileURL: URL?
    var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var streamInterrupted = false
    @ObservationIgnored private var recovery: (defaults: UserDefaults, directory: URL)?

    public init() { writer = RecordingWriter() }

    init(writer: RecordingWriter) { self.writer = writer }

    /// Returns instantaneous monotonic elapsed recording time (excluding paused intervals).
    public func currentElapsedTime() -> TimeInterval {
        guard state == .recording, let startUptime = recordingStartUptime else {
            return elapsedTime
        }
        return elapsedTimeBase + max(0, ProcessInfo.processInfo.systemUptime - startUptime)
    }

    @discardableResult
    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = [],
        includeWindowIDs: [CGWindowID] = [],
        chooseEncoder: (@MainActor (RecordingEncoderWarning) async -> RecordingEncoderWarning.Choice)? = nil
    ) async throws -> VideoCodec {
        try await startRecording(
            config: config, excludeWindowIDs: excludeWindowIDs, includeWindowIDs: includeWindowIDs,
            canStartCapture: { true }, chooseEncoder: chooseEncoder
        )
    }

    /// Check permission immediately before starting the stream and again before accepting its samples.
    @discardableResult
    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = [],
        includeWindowIDs: [CGWindowID] = [],
        canStartCapture: @MainActor () -> Bool,
        chooseEncoder: (@MainActor (RecordingEncoderWarning) async -> RecordingEncoderWarning.Choice)? = nil
    ) async throws -> VideoCodec {
        capsoLog("startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        state = .preparing
        elapsedTime = 0
        displayedElapsedSeconds = 0
        elapsedTimeBase = 0
        recordingSessionID &+= 1
        lastVideoWriteReport = RecordingVideoWriteReport()
        recordingConfig = config
        writer = RecordingWriter()
        pauseTimeline = PauseTimeline()

        let streamSetup: RecordingStreamSetup
        let captureStream: SCStream
        do {
            try Task.checkCancellation()
            streamSetup = try await setupStream(
                config: config, excludeWindowIDs: excludeWindowIDs, includeWindowIDs: includeWindowIDs
            )
            recordingSourceSize = streamSetup.sourceSize
            try Task.checkCancellation()
            var resolved = config
            resolved.codec = try await RecordingEncoderWarning.resolve(
                config: config, dimensions: streamSetup.dimensions, choose: chooseEncoder
            )
            recordingConfig = resolved

            let fileURL = await Task.detached(priority: .userInitiated) {
                Self.recordingDirectory.appendingPathComponent("capso_recording_\(UUID().uuidString).mov")
            }.value
            try Task.checkCancellation()
            outputFileURL = fileURL

            // Create writer ON the recording dispatch queue (thread affinity —
            // AVAssetWriter's AAC encoder must be created and used on same thread)
            let wr = writer
            let sessionID = recordingSessionID
            let frameLoss: @Sendable () -> Void = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.recordingSessionID == sessionID, self.state.isActive else { return }
                    self.onVideoFrameLoss?()
                }
            }
            let failed = writerFailureHandler()
            let cfg = resolved
            let timeline = pauseTimeline
            let dimensions = streamSetup.dimensions
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                wr.audioQueue.async {
                    do {
                        try wr.setup(
                            outputURL: fileURL, config: cfg, videoWidth: dimensions.w, videoHeight: dimensions.h,
                            // The exact video configuration has already been checked or explicitly accepted.
                            hevcSupported: cfg.format == .video || VideoCodec.hevc.isHardwareSupported,
                            pauseTimeline: timeline, onVideoFrameLoss: frameLoss, onWriterFailure: { _ = failed($0) }
                        )
                        cont.resume()
                    } catch { cont.resume(throwing: error) }
                }
            }
            guard let stream else { throw RecordingError.writerFailedToStart }
            captureStream = stream
        } catch {
            await abortPreparation()
            throw error
        }

        try await startPreparedCapture(
            canStartCapture: canStartCapture,
            start: { try await captureStream.startCapture() },
            stop: { try await captureStream.stopCapture() }
        )
        pendingWindowOverlayRetry = streamSetup.overlayCropUnavailable
        setWindowTracking(
            streamSetup.windowCrop,
            appliedSourceRect: streamSetup.windowCrop?.sourceRect,
            initialWindowFrame: streamSetup.initialWindowFrame,
            displays: streamSetup.displays
        )
        if let crop = streamSetup.windowCrop {
            onTrackedWindowFrameChanged?(crop.windowFrame, crop.displayID)
        } else if let initialWindowFrame = streamSetup.initialWindowFrame {
            onTrackedWindowFrameChanged?(initialWindowFrame.frame, initialWindowFrame.displayID)
        }
        startElapsedTimer()
        capsoLog("Recording started")
        return writer.activeCodec
    }

    func startPreparedCapture(
        canStartCapture: @MainActor () -> Bool,
        start: @MainActor () async throws -> Void,
        stop: @MainActor () async throws -> Void,
        defaults: UserDefaults = .standard
    ) async throws {
        do {
            guard let config = recordingConfig, let output = writer.output else {
                throw RecordingError.writerFailedToStart
            }
            func validateStart() throws {
                try Task.checkCancellation()
                guard output.isCurrent, writer.error == nil else { throw RecordingError.writerFailedToStart }
                guard canStartCapture(), !Task.isCancelled else { throw CancellationError() }
            }

            try validateStart()
            try await start()
            // Permission may have been withdrawn while ScreenCaptureKit was starting.
            // Keep the writer inactive and the previous recovery marker intact until this succeeds.
            do {
                try validateStart()
            } catch {
                try? await stop()
                throw error
            }
            writer.activate()
            markForRecovery(output, format: config.format, size: recordingSourceSize ?? .zero, defaults: defaults)
            audioMonitor.start(
                expectMicrophone: config.captureMicrophone,
                expectSystemAudio: config.captureSystemAudio,
                at: Date()
            )
            state = .recording
        } catch {
            await abortPreparation()
            throw error
        }
    }

    private func abortPreparation() async {
        await cleanup(removingOutputMatching: writer.output?.initialIdentity)
        state = .idle
    }

    func markForRecovery(
        _ output: RecordingOutputFile, format: RecordingFormat, size: CGSize,
        defaults: UserDefaults = .standard, inProgressDirectory: URL = ScreenRecorder.inProgressDirectory
    ) {
        InterruptedRecording.mark(
            output.url, format: format, recordingAreaSize: size, fileID: output.id, defaults: defaults
        )
        recovery = (defaults, inProgressDirectory)
    }

    public func pause() {
        guard state == .recording else { return }
        // The writer stays active: frames captured before this moment may still be on their way,
        // and `pauseTimeline` cuts paused time accurately by PTS across video & audio tracks.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.pause(at: now)
        state = .paused
        audioMonitor.pause(at: Date())
        stopElapsedTimer()
        onPauseChanged?(true, now.seconds)
    }

    public func resume() {
        guard state == .paused else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        pauseTimeline.resume(at: now)
        state = .recording
        audioMonitor.resume(at: Date())
        startElapsedTimer()
        onPauseChanged?(false, now.seconds)
    }

    public func stopRecording() async throws -> RecordingResult {
        capsoLog("stopRecording state=\(state.rawValue)")
        guard state == .recording || state == .paused else { throw RecordingError.notRecording }

        state = .stopping
        defer { state = .idle }
        resetWindowCapture()
        stopElapsedTimer()
        writer.deactivate()
        // A stalled first frame may expire while stopping capture or draining
        // retries. Never adopt edits made during either wait as our empty file.
        let cancellationIdentity = writer.cancellationIdentity
        if let s = stream, !streamInterrupted {
            do {
                try await s.stopCapture()
            } catch {
                capsoLog("stopCapture failed (continuing to finalize): \(error)")
            }
        }

        await writer.finalize()
        lastVideoWriteReport = writer.videoWriteReport
        if let error = writer.error {
            capsoLog("Writer error: \(error)")
            let canRecover = await finishFailedMovie(cancellationIdentity: cancellationIdentity)
            throw RecordingError.writerFailed(error, canRecover: canRecover)
        }
        guard writer.hasWrittenFrames else {
            capsoLog("No frames written")
            await cleanup(removingOutputMatching: cancellationIdentity)
            throw RecordingError.noFramesCaptured
        }
        guard let output = writer.output, output.url == outputFileURL, let cfg = recordingConfig,
              let identity = output.identity else {
            await cleanup()
            throw RecordingError.writerFailed(CocoaError(.fileReadUnknown))
        }

        let destination = Self.moveToTemporaryDirectory(output.url)
        // A collision or cross-volume rename can leave the finished movie in InProgress.
        let leftover = destination == output.url ? output.snapshot : nil
        let result = RecordingResult(
            fileURL: destination,
            duration: elapsedTime,
            format: cfg.format,
            size: recordingSourceSize ?? .zero
        )
        await cleanup(leftover: result.sourceIdentity == identity ? leftover : nil)
        guard result.sourceIdentity == identity, DeliveryFileIdentity.of(result.fileURL) == identity else {
            throw RecordingError.writerFailed(CocoaError(.fileReadUnknown))
        }
        capsoLog("Done: \(result.fileURL.lastPathComponent) \(elapsedTime)s")
        return result
    }

    private func finishFailedMovie(cancellationIdentity: DeliveryFileIdentity?) async -> Bool {
        guard let output = writer.output, let snapshot = writer.failureSnapshot,
              DeliveryFileIdentity.of(output.url) == snapshot else {
            await cleanup()
            return false
        }
        guard writer.hasWrittenFrames, snapshot.fileSize > 0 else {
            await cleanup(removingOutputMatching: cancellationIdentity)
            return false
        }
        guard let recovery else {
            await cleanup()
            return false
        }
        let sealed = sealFailedMovie()
        let content = await Self.inspectFailedMovie(at: output.url)
        let canRecover = sealed && content == .playable && DeliveryFileIdentity.of(output.url) == snapshot
        await cleanup(preserveRecovery: canRecover, leftover: content == .incomplete ? snapshot : nil)
        // A different recording can take the marker while loading the asset or resetting the writer.
        guard canRecover, DeliveryFileIdentity.of(output.url) == snapshot else { return false }
        return InterruptedRecording.hasSealedMarker(for: output.url, snapshot: snapshot, defaults: recovery.defaults)
    }

    private enum FailedMovieContent { case playable, incomplete, unknown }

    private nonisolated static func inspectFailedMovie(at url: URL) async -> FailedMovieContent {
        let asset = AVURLAsset(url: url)
        do {
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            guard duration.isNumeric else { return .unknown }
            guard duration > .zero,
                  let track = try await asset.loadTracks(withMediaType: .video).first else { return .incomplete }
            let range = try await track.load(.timeRange)
            guard range.duration.isNumeric else { return .unknown }
            guard range.duration > .zero else { return .incomplete }
            return playable ? .playable : .unknown
        } catch let error as AVError where error.code == .fileFailedToParse {
            // The writer failed before the first complete movie fragment.
            return .incomplete
        } catch {
            // A temporary read failure must never authorize expiry of the movie.
            return .unknown
        }
    }

    /// A finished recording needs no crash protection, so it goes where the system cleans up after us.
    public static func moveToTemporaryDirectory(_ url: URL) -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        // Never overwrite a collision or copy gigabytes across volumes.
        return renamex_np(url.path, destination.path, UInt32(RENAME_EXCL)) == 0 ? destination : url
    }

    // MARK: - SCStream

    private func setupStream(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID],
        includeWindowIDs: [CGWindowID] = []
    ) async throws -> RecordingStreamSetup {
        let excludeSet = Set(excludeWindowIDs)
        let overlayIDs: [CGWindowID] = switch config.target {
        case .displayArea: []
        case .window(let id): includeWindowIDs.filter { $0 != id }
        }
        let content = try await shareableContent(excludingWindowIDs: excludeSet, includeWindowIDs: overlayIDs)
        let target = try resolveTarget(
            for: config, content: content, excludeSet: excludeSet, includeWindowIDs: overlayIDs
        )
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
        let captureStream = SCStream(filter: target.filter, configuration: sc, delegate: output)

        let wr = writer
        output.onVideo = { buf in wr.appendVideo(buf) }
        let monitor = audioMonitor
        output.onSystemAudio = { buf in
            monitor.systemAudioBuffer(at: Date())
            wr.appendSystemAudio(buf)
        }
        output.onMicAudio = { buf in
            let peak: AudioActivityMonitor.MicrophonePeakSample = monitor.needsMicrophonePeak
                ? (AudioLevel.peakDecibels(of: buf).map { .measured($0) } ?? .unknownFormat)
                : .skipped
            monitor.microphoneBuffer(peak: peak, at: Date())
            wr.appendMicAudio(buf)
        }
        let outputID = ObjectIdentifier(output)
        output.onStreamStopped = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.streamOutput.map(ObjectIdentifier.init) == outputID else { return }
                self.handleStreamStopped(error: error)
            }
        }

        let queue = wr.audioQueue
        let videoQueue = DispatchQueue(label: "com.capso.recording.video", qos: .userInteractive)
        try captureStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: videoQueue)
        if config.captureSystemAudio {
            try captureStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        }
        if config.captureMicrophone {
            try captureStream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)
        }

        self.stream = captureStream; self.streamOutput = output
        if case .window = config.target {
            activeIncludedOverlayWindowIDs = overlayIDs
            windowStreamConfiguration = sc
        }
        return RecordingStreamSetup(
            dimensions: target.dimensions,
            sourceSize: target.sourceSize,
            windowCrop: target.windowCrop,
            initialWindowFrame: target.initialWindowFrame,
            displays: target.displays,
            overlayCropUnavailable: target.overlayCropUnavailable
        )
    }

    private func resolveTarget(
        for config: RecordingConfig,
        content: SCShareableContent,
        excludeSet: Set<CGWindowID>,
        includeWindowIDs: [CGWindowID] = []
    ) throws -> RecordingResolvedTarget {
        switch config.target {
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
                pointPixelScale: CGFloat(filter.pointPixelScale),
                resolution: config.resolution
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
            let requestedOverlays = includeWindowIDs.filter { $0 != windowID }
            let overlayWindows = requestedOverlays.isEmpty
                ? []
                : content.windows.filter { requestedOverlays.contains($0.windowID) }
            let displays = content.displays.map { ($0.displayID, $0.frame) }
            if let crop = RecordingWindowCaptureGeometry.overlayCrop(
                windowFrame: window.frame, displays: displays,
                hasOverlays: !overlayWindows.isEmpty
            ) {
                let filter = SCContentFilter(
                    display: content.displays[crop.displayIndex], including: [window] + overlayWindows
                )
                return RecordingResolvedTarget(
                    filter: filter,
                    sourceRect: crop.sourceRect,
                    dimensions: RecordingVideoGeometry.dimensions(
                        for: crop.sourceRect,
                        pointPixelScale: CGFloat(filter.pointPixelScale),
                        resolution: config.resolution
                    ),
                    sourceSize: crop.sourceRect.size,
                    windowCrop: crop,
                    initialWindowFrame: (window.frame, crop.displayID),
                    displays: displays
                )
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let sourceSize = filter.contentRect.size
            let dimensions = RecordingVideoGeometry.dimensions(
                for: CGRect(origin: .zero, size: sourceSize),
                pointPixelScale: CGFloat(filter.pointPixelScale),
                resolution: config.resolution
            )
            let initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? =
                RecordingWindowCaptureGeometry.displayWithLargestIntersection(
                    for: window.frame, displays: displays
                ).map { (window.frame, $0.displayID) }
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: nil,
                dimensions: dimensions,
                sourceSize: sourceSize,
                initialWindowFrame: initialWindowFrame,
                displays: displays,
                overlayCropUnavailable: !overlayWindows.isEmpty
            )
        }
    }

    /// Switches between native window capture and a display crop containing the window and its overlays.
    public func updateWindowRecordingOverlays(includeWindowIDs: [CGWindowID]) async {
        guard state.isActive, !streamInterrupted, let stream, let config = recordingConfig,
              case .window(let windowID) = config.target else { return }
        let ids = includeWindowIDs.filter { $0 != windowID }
        activeIncludedOverlayWindowIDs = ids

        // A filter change and its matching crop must finish together, even if another toggle arrives.
        while let pending = windowUpdateTask, self.stream === stream {
            _ = await pending.value
        }
        guard self.stream === stream, state.isActive, !streamInterrupted,
              activeIncludedOverlayWindowIDs == ids else { return }
        var overlayCropUnavailable = false
        let succeeded = await performWindowUpdate(on: stream) {
            let content = try await self.shareableContent(excludingWindowIDs: [], includeWindowIDs: ids)
            try Task.checkCancellation()
            guard self.activeIncludedOverlayWindowIDs == ids else { return }
            let target = try self.resolveTarget(for: config, content: content, excludeSet: [], includeWindowIDs: ids)
            overlayCropUnavailable = target.overlayCropUnavailable
            try await stream.updateContentFilter(target.filter)
            try Task.checkCancellation()
            // The filter has changed. If configuration fails, tracking must retry even for a stationary window.
            self.setWindowTracking(
                target.windowCrop,
                appliedSourceRect: nil,
                initialWindowFrame: target.initialWindowFrame,
                displays: target.displays
            )
            try await self.updateWindowSourceRect(target.sourceRect ?? .zero, on: stream)
            if let crop = target.windowCrop {
                self.onTrackedWindowFrameChanged?(crop.windowFrame, crop.displayID)
            } else if let initialWindowFrame = target.initialWindowFrame {
                self.onTrackedWindowFrameChanged?(initialWindowFrame.frame, initialWindowFrame.displayID)
            }
        }
        guard self.stream === stream, state.isActive, !streamInterrupted,
              activeIncludedOverlayWindowIDs == ids else { return }
        pendingWindowOverlayRetry = !succeeded || overlayCropUnavailable
    }

    @discardableResult
    private func performWindowUpdate(on stream: SCStream, _ update: @escaping @MainActor () async throws -> Void) async -> Bool {
        let task = Task<Bool, Never> {
            defer {
                if self.stream === stream { windowUpdateTask = nil }
            }
            do {
                try Task.checkCancellation()
                try await update()
                return true
            } catch {
                if !Task.isCancelled { capsoLog("Window capture update failed: \(error)") }
                return false
            }
        }
        windowUpdateTask = task
        return await task.value
    }

    private func updateWindowSourceRect(_ rect: CGRect, on stream: SCStream) async throws {
        guard let configuration = windowStreamConfiguration else { throw RecordingError.notRecording }
        // Only the input crop changes. The writer requires the original output dimensions for every frame.
        configuration.sourceRect = rect
        try await stream.updateConfiguration(configuration)
        try Task.checkCancellation()
        activeWindowSourceRect = rect == .zero ? nil : rect
    }

    private func setWindowTracking(
        _ crop: RecordingWindowCaptureGeometry.Crop?,
        appliedSourceRect: CGRect?,
        initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? = nil,
        displays: [RecordingWindowCaptureGeometry.Display] = []
    ) {
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        activeWindowCaptureDisplayID = crop?.displayID ?? initialWindowFrame?.displayID
        activeWindowSourceRect = appliedSourceRect
        guard state.isActive, !streamInterrupted,
              case .window(let windowID) = recordingConfig?.target else { return }
        let trackedDisplays = crop?.displays ?? displays
        let isCropped = crop != nil
        windowTrackingTask = Task { [weak self] in
            var lastNotifiedFrame: CGRect? = crop?.windowFrame ?? initialWindowFrame?.frame
            var lastNotifiedDisplayID: CGDirectDisplayID? = crop?.displayID ?? initialWindowFrame?.displayID
            var lastNotifiedDisplayFrame: CGRect? = lastNotifiedDisplayID.flatMap { id in
                trackedDisplays.first(where: { $0.id == id })?.frame
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                let sample = await Self.windowPresence(windowID)
                let liveDisplays = Self.liveDisplays()
                let effectiveDisplays = liveDisplays.isEmpty ? trackedDisplays : liveDisplays
                guard !Task.isCancelled, let self, self.state.isActive, !self.streamInterrupted,
                      let stream = self.stream else { return }
                guard self.windowUpdateTask == nil else { continue }
                if self.pendingWindowOverlayRetry {
                    if RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
                        pendingOverlayRetry: true,
                        windowIsOnScreen: sample.isOnScreen,
                        windowFrame: sample.frame,
                        displayFrames: effectiveDisplays.map(\.frame)
                    ) {
                        await self.updateWindowRecordingOverlays(includeWindowIDs: self.activeIncludedOverlayWindowIDs)
                    }
                    continue
                }
                guard sample.isOnScreen, let frame = sample.frame else { continue }
                if isCropped, let displayID = self.activeWindowCaptureDisplayID {
                    switch RecordingWindowCaptureGeometry.croppedTrackingUpdate(
                        windowFrame: frame,
                        isOnScreen: sample.isOnScreen,
                        displays: effectiveDisplays,
                        activeDisplayID: displayID,
                        activeSourceRect: self.activeWindowSourceRect
                    ) {
                    case .unchanged:
                        if let moved = RecordingWindowCaptureGeometry.trackedWindowNotification(
                            windowFrame: frame,
                            isOnScreen: sample.isOnScreen,
                            displays: effectiveDisplays,
                            activeDisplayID: displayID,
                            lastNotifiedFrame: lastNotifiedFrame,
                            lastNotifiedDisplayID: lastNotifiedDisplayID,
                            lastNotifiedDisplayFrame: lastNotifiedDisplayFrame
                        ) {
                            lastNotifiedFrame = moved.frame
                            lastNotifiedDisplayID = moved.displayID
                            lastNotifiedDisplayFrame = moved.displayFrame
                            self.onTrackedWindowFrameChanged?(moved.frame, moved.displayID)
                        }
                    case .updateSourceRect(let rect):
                        let updated = await self.performWindowUpdate(on: stream) {
                            try await self.updateWindowSourceRect(rect, on: stream)
                        }
                        if updated, !Task.isCancelled, self.state.isActive, self.stream === stream {
                            lastNotifiedFrame = frame
                            lastNotifiedDisplayID = displayID
                            lastNotifiedDisplayFrame = effectiveDisplays.first(where: { $0.id == displayID })?.frame
                            self.onTrackedWindowFrameChanged?(frame, displayID)
                        }
                    case .rebuildFilter:
                        await self.updateWindowRecordingOverlays(includeWindowIDs: self.activeIncludedOverlayWindowIDs)
                    }
                } else if let moved = RecordingWindowCaptureGeometry.trackedWindowNotification(
                    windowFrame: frame,
                    isOnScreen: sample.isOnScreen,
                    displays: effectiveDisplays,
                    activeDisplayID: self.activeWindowCaptureDisplayID,
                    lastNotifiedFrame: lastNotifiedFrame,
                    lastNotifiedDisplayID: lastNotifiedDisplayID,
                    lastNotifiedDisplayFrame: lastNotifiedDisplayFrame
                ) {
                    lastNotifiedFrame = moved.frame
                    lastNotifiedDisplayID = moved.displayID
                    lastNotifiedDisplayFrame = moved.displayFrame
                    self.activeWindowCaptureDisplayID = moved.displayID
                    self.onTrackedWindowFrameChanged?(moved.frame, moved.displayID)
                }
            }
        }
    }

    private nonisolated static func liveDisplays() -> [RecordingWindowCaptureGeometry.Display] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    }

    private nonisolated static func windowPresence(_ id: CGWindowID) async -> (frame: CGRect?, isOnScreen: Bool) {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let entry = info.first else { return (nil, false) }
        let frame = (entry[kCGWindowBounds as String] as? [String: Any])
            .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
        return (frame, isOnScreen)
    }

    private func resetWindowCapture() {
        windowUpdateTask?.cancel()
        windowUpdateTask = nil
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        pendingWindowOverlayRetry = false
        activeWindowCaptureDisplayID = nil
        activeWindowSourceRect = nil
        windowStreamConfiguration = nil
        activeIncludedOverlayWindowIDs = []
    }

    private func shareableContent(
        excludingWindowIDs excludeSet: Set<CGWindowID>,
        includeWindowIDs: [CGWindowID] = []
    ) async throws -> SCShareableContent {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let requestedIDs = excludeSet.union(includeWindowIDs)
        guard !requestedIDs.isEmpty,
              let onScreen = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { return content }

        // Only wait for windows that are actually on-screen and shareable.
        // Windows with `sharingType == .none` or ordered out are omitted by ScreenCaptureKit
        // on macOS 14.2+/15+, so retrying on them would burn 8x IPC round-trips + sleeps.
        let retryableIDs = Self.retryableWindowIDs(from: requestedIDs, onScreenWindows: onScreen)
        guard !retryableIDs.isEmpty else { return content }

        for attempt in 1...Self.windowLookupAttempts {
            var missingIDs = retryableIDs
            for window in content.windows {
                if missingIDs.remove(window.windowID) != nil, missingIDs.isEmpty {
                    break
                }
            }
            if missingIDs.isEmpty {
                if attempt > 1 {
                    capsoLog("Requested windows became visible after \(attempt) attempts")
                }
                return content
            }

            if attempt == Self.windowLookupAttempts {
                capsoLog("Timed out waiting for requested windows: \(missingIDs)")
                return content
            }

            try await Task.sleep(for: Self.windowLookupDelay)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        return content
    }

    nonisolated static func retryableWindowIDs(
        from requestedIDs: Set<CGWindowID>, onScreenWindows: [[String: Any]]
    ) -> Set<CGWindowID> {
        var shareableOnScreen = Set<CGWindowID>()
        shareableOnScreen.reserveCapacity(requestedIDs.count)
        let sharingNone = Int(CGWindowSharingType.none.rawValue)
        for info in onScreenWindows {
            guard let rawNumber = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let windowID = CGWindowID(rawNumber.uint32Value)
            guard requestedIDs.contains(windowID) else { continue }
            if let sharingState = (info[kCGWindowSharingState as String] as? NSNumber)?.intValue,
               sharingState == sharingNone {
                continue
            }
            shareableOnScreen.insert(windowID)
        }
        return shareableOnScreen
    }

    @discardableResult
    private func sealFailedMovie() -> Bool {
        guard let output = writer.output, let snapshot = writer.failureSnapshot, let recovery else { return false }
        return InterruptedRecording.seal(output.url, snapshot: snapshot, defaults: recovery.defaults)
    }

    func writerFailureHandler() -> @Sendable (Error) -> Task<Void, Never> {
        let sessionID = recordingSessionID
        return { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.recordingSessionID == sessionID else { return }
                self.sealFailedMovie()
                guard self.state.isActive else { return }
                self.writer.deactivate()
                self.stopElapsedTimer()
                self.onWriterFailure?(error)
            }
        }
    }

    func handleStreamStopped(error: Error) {
        guard state.isActive, !streamInterrupted else {
            capsoLog("Ignoring stream stop in state=\(state.rawValue)")
            return
        }
        capsoLog("Stream stopped unexpectedly: \(error)")
        streamInterrupted = true
        resetWindowCapture()
        writer.deactivate()
        stopElapsedTimer()
        onStreamInterrupted?(error)
    }

    private func startElapsedTimer() {
        recordingStartUptime = ProcessInfo.processInfo.systemUptime
        elapsedTimeBase = elapsedTime
        let wholeSeconds = max(0, Int(elapsedTime))
        if displayedElapsedSeconds != wholeSeconds {
            displayedElapsedSeconds = wholeSeconds
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recordingStartUptime != nil else { return }
                let elapsed = self.currentElapsedTime()
                let whole = max(0, Int(elapsed))
                if self.displayedElapsedSeconds != whole {
                    self.displayedElapsedSeconds = whole
                    self.elapsedTime = elapsed
                }
                self.scheduleDiskSpaceCheckIfDue(elapsed: elapsed)
                if elapsed - self.lastAudioIssueCheck >= Self.audioIssueCheckInterval {
                    self.lastAudioIssueCheck = elapsed
                    self.reportAudioIssues(at: Date())
                }
            }
        }
        timer.tolerance = 0.05
        elapsedTimer = timer
    }

    func reportAudioIssues(at now: Date) {
        guard state == .recording else { return }
        for issue in audioMonitor.newIssues(at: now) {
            capsoLog("Audio issue: \(issue)")
            onAudioIssue?(issue)
        }
    }

    private var currentExportDirectory: URL? {
        if let exportDirectoryForDiskChecks { return exportDirectoryForDiskChecks() }
        return recordingConfig?.exportDirectoryURL
    }

    func scheduleDiskSpaceCheckIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        checkDiskSpace(.recording)
        checkDiskSpace(.export)
    }

    private func checkDiskSpace(_ volume: DiskVolume) {
        guard state == .recording, !diskSpaceLowReported else { return }
        let directory = volume == .recording ? outputFileURL?.deletingLastPathComponent() : currentExportDirectory
        // A network lookup may outlive several timer ticks or even a recording.
        // Keep one lookup per volume and coalesce missed checks for the newest session.
        if var running = diskSpaceChecks[volume] {
            running.recheckSessionID = recordingSessionID
            if running.directory != directory { running.superseded = true }
            diskSpaceChecks[volume] = running
            return
        }
        guard volume == .recording || directory != nil else { return }
        diskSpaceChecks[volume] = DiskSpaceCheck(directory: directory)
        let sessionID = recordingSessionID
        let provider = availableDiskBytes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let available = provider(directory ?? Self.recordingDirectory)
            Task { @MainActor [weak self] in
                self?.finishDiskSpaceCheck(volume, sessionID: sessionID, available: available)
            }
        }
    }

    private func finishDiskSpaceCheck(_ volume: DiskVolume, sessionID: UInt64, available: Int64?) {
        guard let check = diskSpaceChecks.removeValue(forKey: volume) else { return }
        let changed = sessionID == recordingSessionID && volume == .export
            && (check.superseded || check.directory != currentExportDirectory)
        if !changed {
            applyDiskSpaceCheckResult(available: available, sessionID: sessionID)
        }
        if changed || check.recheckSessionID == recordingSessionID {
            checkDiskSpace(volume)
        }
        guard diskSpaceChecks.isEmpty, !diskSpaceCheckWaiters.isEmpty else { return }
        let waiters = diskSpaceCheckWaiters
        diskSpaceCheckWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitForPendingDiskSpaceCheckForTesting() async {
        guard !diskSpaceChecks.isEmpty else { return }
        await withCheckedContinuation { diskSpaceCheckWaiters.append($0) }
    }

    private func applyDiskSpaceCheckResult(available: Int64?, sessionID: UInt64) {
        guard recordingSessionID == sessionID,
              state == .recording,
              !diskSpaceLowReported,
              let available,
              available < DiskSpace.minimumToKeepRecording else { return }
        capsoLog("Free disk space low (\(available) bytes), stopping recording")
        diskSpaceLowReported = true
        onDiskSpaceLow?()
    }

    private func stopElapsedTimer() {
        if let start = recordingStartUptime {
            let finalElapsed = elapsedTimeBase + max(0, ProcessInfo.processInfo.systemUptime - start)
            elapsedTime = finalElapsed
            displayedElapsedSeconds = max(0, Int(finalElapsed))
        }
        elapsedTimer?.invalidate(); elapsedTimer = nil; recordingStartUptime = nil
    }

    private func cleanup(
        removingOutputMatching identity: DeliveryFileIdentity? = nil, preserveRecovery: Bool = false,
        leftover: DeliveryFileIdentity? = nil
    ) async {
        recordingSessionID &+= 1
        resetWindowCapture()
        let output = writer.output
        let recovery = self.recovery
        self.recovery = nil
        outputFileURL = nil
        stream = nil; streamOutput = nil; recordingConfig = nil; recordingSourceSize = nil
        streamInterrupted = false
        lastDiskSpaceCheck = 0; lastAudioIssueCheck = 0; diskSpaceLowReported = false
        elapsedTimeBase = 0
        stopElapsedTimer()
        await Task.detached(priority: .userInitiated) { [writer] in
            writer.reset(cancellingOutputMatching: identity)
            if let output, let identity, output.identity == identity {
                _ = unlink(output.url.path)
            }
        }.value
        if let recovery, let output, !preserveRecovery {
            InterruptedRecording.finish(output, in: recovery.directory, leftover: leftover, defaults: recovery.defaults)
        }
    }
}

private struct RecordingStreamSetup: Sendable {
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
    let windowCrop: RecordingWindowCaptureGeometry.Crop?
    var initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? = nil
    var displays: [RecordingWindowCaptureGeometry.Display] = []
    var overlayCropUnavailable: Bool = false
}

private struct RecordingResolvedTarget {
    let filter: SCContentFilter
    let sourceRect: CGRect?
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
    var windowCrop: RecordingWindowCaptureGeometry.Crop? = nil
    var initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? = nil
    var displays: [RecordingWindowCaptureGeometry.Display] = []
    var overlayCropUnavailable: Bool = false
}

enum RecordingWindowCaptureGeometry {
    typealias Display = (id: CGDirectDisplayID, frame: CGRect)

    struct Crop: Sendable {
        let windowFrame: CGRect
        let displays: [Display]
        let displayIndex: Int
        let sourceRect: CGRect
        var displayID: CGDirectDisplayID { displays[displayIndex].id }
    }

    enum TrackingUpdate: Equatable {
        case unchanged
        case updateSourceRect(CGRect)
        case rebuildFilter(displayID: CGDirectDisplayID?)
    }

    static func overlayCrop(windowFrame: CGRect, displays: [Display], hasOverlays: Bool) -> Crop? {
        guard hasOverlays, let best = displayWithLargestIntersection(
            for: windowFrame, displays: displays
        ) else { return nil }
        return Crop(
            windowFrame: windowFrame, displays: displays,
            displayIndex: best.displayIndex, sourceRect: best.sourceRect
        )
    }

    static func hasSignificantFrameChange(from previous: CGRect, to frame: CGRect) -> Bool {
        abs(frame.minX - previous.minX) > 0.5 || abs(frame.minY - previous.minY) > 0.5 ||
            abs(frame.width - previous.width) > 0.5 || abs(frame.height - previous.height) > 0.5
    }

    static func croppedTrackingUpdate(
        windowFrame: CGRect,
        isOnScreen: Bool = true,
        displays: [Display],
        activeDisplayID: CGDirectDisplayID,
        activeSourceRect: CGRect?
    ) -> TrackingUpdate {
        guard isOnScreen else { return .unchanged }
        guard let crop = overlayCrop(windowFrame: windowFrame, displays: displays, hasOverlays: true) else {
            return .rebuildFilter(displayID: nil)
        }
        guard crop.displayID == activeDisplayID else {
            return .rebuildFilter(displayID: crop.displayID)
        }
        guard let activeSourceRect else {
            return .updateSourceRect(crop.sourceRect)
        }
        return hasSignificantFrameChange(from: activeSourceRect, to: crop.sourceRect)
            ? .updateSourceRect(crop.sourceRect)
            : .unchanged
    }

    static func trackedWindowNotification(
        windowFrame: CGRect,
        isOnScreen: Bool = true,
        displays: [Display],
        activeDisplayID: CGDirectDisplayID?,
        lastNotifiedFrame: CGRect?,
        lastNotifiedDisplayID: CGDirectDisplayID?,
        lastNotifiedDisplayFrame: CGRect? = nil
    ) -> (frame: CGRect, displayID: CGDirectDisplayID, displayFrame: CGRect?)? {
        guard isOnScreen else { return nil }
        let selectedDisplay = displayWithLargestIntersection(for: windowFrame, displays: displays)
        guard let displayID = selectedDisplay?.displayID ?? activeDisplayID else { return nil }
        let displayFrame = selectedDisplay.map { displays[$0.displayIndex].frame }
            ?? displays.first(where: { $0.id == displayID })?.frame
        let displayChanged = displayID != lastNotifiedDisplayID
        let frameChanged = lastNotifiedFrame.map {
            hasSignificantFrameChange(from: $0, to: windowFrame)
        } ?? true
        let displayFrameChanged: Bool
        if let displayFrame, let lastNotifiedDisplayFrame {
            displayFrameChanged = hasSignificantFrameChange(from: lastNotifiedDisplayFrame, to: displayFrame)
        } else {
            displayFrameChanged = false
        }
        guard displayChanged || frameChanged || displayFrameChanged else { return nil }
        return (windowFrame, displayID, displayFrame)
    }

    static func shouldRetryPendingOverlayUpdate(
        pendingOverlayRetry: Bool,
        windowIsOnScreen: Bool,
        windowFrame: CGRect?,
        displayFrames: [CGRect]
    ) -> Bool {
        guard pendingOverlayRetry, windowIsOnScreen, let windowFrame else { return false }
        return resolveDisplayLocalSourceRect(windowFrame: windowFrame, displayFrames: displayFrames) != nil
    }

    static func displayWithLargestIntersection(
        for windowFrame: CGRect,
        displays: [Display]
    ) -> (displayIndex: Int, displayID: CGDirectDisplayID, sourceRect: CGRect)? {
        guard let best = resolveDisplayLocalSourceRect(
            windowFrame: windowFrame, displayFrames: displays.map(\.frame)
        ) else { return nil }
        return (best.displayIndex, displays[best.displayIndex].id, best.sourceRect)
    }

    static func resolveDisplayLocalSourceRect(
        windowFrame: CGRect, displayFrames: [CGRect]
    ) -> (displayIndex: Int, sourceRect: CGRect)? {
        var best: (displayIndex: Int, sourceRect: CGRect)?
        var largestArea: CGFloat = 0
        for (index, display) in displayFrames.enumerated() {
            let visible = display.intersection(windowFrame)
            let area = visible.width * visible.height
            guard area > largestArea else { continue }
            largestArea = area
            best = (index, visible.offsetBy(dx: -display.minX, dy: -display.minY))
        }
        guard let best, best.sourceRect.width >= 2, best.sourceRect.height >= 2 else { return nil }
        return best
    }
}

public struct RecordingVideoDimensions: Sendable, Equatable {
    public let w: Int
    public let h: Int
}

public enum RecordingVideoGeometry {
    public static func dimensions(
        for rect: CGRect,
        pointPixelScale: CGFloat,
        resolution: RecordingResolution = .original
    ) -> RecordingVideoDimensions {
        let scale = max(pointPixelScale, 1)
        let width = rect.width * scale
        let height = rect.height * scale
        if let bounds = resolution.bounds {
            let maxWidth = width >= height ? bounds.width : bounds.height
            let maxHeight = width >= height ? bounds.height : bounds.width
            let ratio = min(maxWidth / max(width, 1), maxHeight / max(height, 1))
            if ratio < 1 {
                // Round each scaled side to the nearest even pixel for NV12 / H.264.
                return RecordingVideoDimensions(
                    w: max(2, Int((width * ratio / 2).rounded()) * 2),
                    h: max(2, Int((height * ratio / 2).rounded()) * 2)
                )
            }
        }
        return RecordingVideoDimensions(
            w: max(2, Int(ceil(width / 2)) * 2),
            h: max(2, Int(ceil(height / 2)) * 2)
        )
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
/// - .mov container with 5s movie fragments for crash resilience
/// - H.264 / HEVC (H.265) video with hardware support fallback
/// - AAC 48kHz 256kbps with quality + strategy keys
/// - startSession deferred to first frame PTS
/// - Paused time is cut out by PTS via `PauseTimeline`
final class RecordingWriter: @unchecked Sendable {
    static let hevcBitrateFactor: Float = 0.65
    static let systemAudioTrackTitle = "System Audio"
    static let microphoneTrackTitle = "Microphone"

    // The video input owns its append lock. Audio and lifecycle changes acquire
    // audioLock before stateLock and never hold stateLock during media writes.
    private let stateLock = NSLock()
    private let audioLock = NSLock()
    let audioQueue = DispatchQueue(label: "com.capso.recording.audio", qos: .userInteractive)
    private var startupSystemAudio = RecordingStartupAudio()
    private var startupMicAudio = RecordingStartupAudio()
    private var assetWriter: AVAssetWriter?
    private var outputFile: RecordingOutputFile?
    private var failureMonitor: RecordingWriterFailureMonitor?
    var failureSnapshot: DeliveryFileIdentity? { stateLock.withLock { failureMonitor?.snapshot } }
    var output: RecordingOutputFile? { stateLock.withLock { outputFile } }
    private var videoInput: RecordingVideoInput?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var active = false
    private var _written = false
    private var _activeCodec: VideoCodec = .h264
    private var pauseTimeline = PauseTimeline()
    private var sessionStartPTS: CMTime = .invalid
    private var lastWrittenSysAudioPTS: CMTime = .invalid
    private var lastWrittenMicAudioPTS: CMTime = .invalid

    private let isVideoReady: @Sendable (AVAssetWriterInput) -> Bool
    private let startSession: @Sendable (AVAssetWriter, CMTime) -> Void

    init(
        isVideoReady: @escaping @Sendable (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData },
        startSession: @escaping @Sendable (AVAssetWriter, CMTime) -> Void = { $0.startSession(atSourceTime: $1) }
    ) {
        self.startSession = startSession
        self.isVideoReady = isVideoReady
    }

    var videoWriteReport: RecordingVideoWriteReport {
        stateLock.withLock { videoInput }?.report ?? RecordingVideoWriteReport()
    }

    var hasWrittenFrames: Bool { stateLock.withLock { _written } }

    // Until the video input accepts a frame, the writer cannot account for
    // any edits to its newly created empty file.
    var cancellationIdentity: DeliveryFileIdentity? {
        let (file, hasVideo) = stateLock.withLock { (outputFile, _written) }
        return hasVideo ? file?.identity : file?.initialIdentity
    }

    var activeCodec: VideoCodec { stateLock.withLock { _activeCodec } }
    var error: Error? {
        stateLock.withLock {
            if let error = failureMonitor?.error { return error }
            guard assetWriter?.status == .failed else { return nil }
            return assetWriter?.error ?? CocoaError(.fileWriteUnknown)
        }
    }

    static func effectiveCodec(
        for requested: VideoCodec,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) -> VideoCodec {
        if requested == .hevc, hevcSupported {
            return .hevc
        }
        return .h264
    }

    static func videoOutputSettings(
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) -> [String: Any] {
        let resolvedCodec = effectiveCodec(for: codec, hevcSupported: hevcSupported)
        let clampedFPS = max(fps, 1)
        let pixels = Float(width * height)
        let ref = Float(1920 * 1080)
        let fpsR = Float(min(clampedFPS, 60)) / 30.0
        let baseBitrate = 5_000_000 + pixels / ref * 2_000_000 + fpsR * 5_000_000

        let hevc = resolvedCodec == .hevc
        let bitrate = hevc ? baseBitrate * hevcBitrateFactor : baseBitrate
        return [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate.rounded()),
                AVVideoExpectedSourceFrameRateKey: clampedFPS,
                AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: hevc ? kVTProfileLevel_HEVC_Main_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
    }

    /// Set up the writer with ALL inputs, then startWriting.
    func setup(
        outputURL: URL,
        config: RecordingConfig,
        videoWidth: Int,
        videoHeight: Int,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported,
        pauseTimeline: PauseTimeline = PauseTimeline(),
        onVideoFrameLoss: @escaping @Sendable () -> Void = {},
        onWriterFailure: @escaping @Sendable (Error) -> Void = { _ in }
    ) throws {
        audioLock.lock(); defer { audioLock.unlock() }
        stateLock.lock(); defer { stateLock.unlock() }

        // .mov container (NOT .mp4)
        let w: AVAssetWriter
        do { w = try AVAssetWriter(outputURL: outputURL, fileType: .mov) }
        catch { throw RecordingError.writerSetupFailed(error.localizedDescription) }
        w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let resolvedCodec = Self.effectiveCodec(for: config.codec, hevcSupported: hevcSupported)
        let videoSettings = Self.videoOutputSettings(
            width: videoWidth,
            height: videoHeight,
            fps: config.fps,
            codec: config.codec,
            hevcSupported: hevcSupported
        )

        guard w.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw RecordingError.writerSetupFailed("Unsupported video settings")
        }
        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vi.expectsMediaDataInRealTime = true
        guard w.canAdd(vi) else { throw RecordingError.writerSetupFailed("Can't add video input") }
        w.add(vi)
        videoInput = RecordingVideoInput(
            writer: w, input: vi, timeline: pauseTimeline, isReady: isVideoReady,
            startSession: { [weak self] writer, start in
                guard let self else { return }
                self.startSession(writer, start)
                self.stateLock.withLock { self.sessionStartPTS = start }
            },
            firstFrameWritten: { [weak self] in
                guard let self else { return }
                self.stateLock.withLock { self._written = true }
                if config.captureSystemAudio || config.captureMicrophone {
                    self.audioQueue.async { [weak self] in
                        self?.audioLock.withLock { self?.drainStartupAudio() }
                    }
                }
            },
            frameLoss: onVideoFrameLoss
        )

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
        guard let output = RecordingOutputFile(outputURL) else { throw RecordingError.writerFailedToStart }
        outputFile = output
        failureMonitor = RecordingWriterFailureMonitor(writer: w, output: output, onFailure: onWriterFailure)
        _activeCodec = resolvedCodec
        capsoLog("Writer started: \(videoWidth)x\(videoHeight) \(resolvedCodec.rawValue), sysAudio=\(sysAudioInput != nil), mic=\(micAudioInput != nil)")

        resetTimingLocked()
        self.pauseTimeline = pauseTimeline
    }

    private func resetTimingLocked() {
        active = false
        _written = false
        pauseTimeline = PauseTimeline()
        sessionStartPTS = .invalid
        startupSystemAudio = RecordingStartupAudio()
        startupMicAudio = RecordingStartupAudio()
        lastWrittenSysAudioPTS = .invalid
        lastWrittenMicAudioPTS = .invalid
        sysAudioLogCount = 0
        micAudioLogCount = 0
    }

    func activate() {
        stateLock.withLock {
            active = true
        }
    }

    func deactivate() {
        stateLock.withLock {
            active = false
        }
    }

    func appendVideo(_ buf: CMSampleBuffer) {
        let input = stateLock.withLock { active ? videoInput : nil }
        input?.append(buf)
    }

    private var sysAudioLogCount = 0
    private var micAudioLogCount = 0

    func appendSystemAudio(_ buf: CMSampleBuffer) {
        acceptAudio(buf, isMicrophone: false)
    }

    func appendMicAudio(_ buf: CMSampleBuffer) {
        acceptAudio(buf, isMicrophone: true)
    }

    private func acceptAudio(_ buf: CMSampleBuffer, isMicrophone: Bool) {
        audioLock.lock(); defer { audioLock.unlock() }
        // An audio-only fragment can change the file during cancellation. Keep
        // audio in the bounded startup buffers until the first video append succeeds.
        let (active, start) = stateLock.withLock { (self.active, _written ? sessionStartPTS : .invalid) }
        guard active, (isMicrophone ? micAudioInput : sysAudioInput) != nil else { return }
        guard start.isValid else {
            if isMicrophone { startupMicAudio.append(buf) } else { startupSystemAudio.append(buf) }
            return
        }
        // This callback may have overtaken the flush scheduled by the video queue.
        drainStartupAudio()
        writeAudio(buf, isMicrophone: isMicrophone, start: start)
    }

    private func drainStartupAudio() {
        guard !startupSystemAudio.samples.isEmpty || !startupMicAudio.samples.isEmpty else { return }
        let start = stateLock.withLock { _written ? sessionStartPTS : .invalid }
        guard start.isValid else { return }
        for sample in startupSystemAudio.take() { writeAudio(sample, isMicrophone: false, start: start) }
        for sample in startupMicAudio.take() { writeAudio(sample, isMicrophone: true, start: start) }
    }

    private func writeAudio(_ buf: CMSampleBuffer, isMicrophone: Bool, start: CMTime) {
        if isMicrophone {
            appendAudio(buf, input: micAudioInput, start: start, lastWrittenPTS: &lastWrittenMicAudioPTS,
                        label: "mic", logCount: &micAudioLogCount)
        } else {
            appendAudio(buf, input: sysAudioInput, start: start, lastWrittenPTS: &lastWrittenSysAudioPTS,
                        label: "sys", logCount: &sysAudioLogCount)
        }
    }

    private func appendAudio(
        _ buf: CMSampleBuffer,
        input: AVAssetWriterInput?,
        start: CMTime,
        lastWrittenPTS: inout CMTime,
        label: String,
        logCount: inout Int
    ) {
        guard let w = assetWriter, let ai = input, w.status == .writing else { return }
        guard let formatDesc = CMSampleBufferGetFormatDescription(buf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              asbd.mSampleRate > 0 else { return }
        let sampleCount = CMSampleBufferGetNumSamples(buf)
        if logCount == 0 {
            capsoLog("\(label) audio: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) samples=\(sampleCount)")
        }
        pauseTimeline.forEachAudioSegment(
            pts: CMSampleBufferGetPresentationTimeStamp(buf),
            duration: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(asbd.mSampleRate)),
            sampleCount: sampleCount
        ) { segment in
            var segment = segment
            if segment.presentationTime < start {
                let trim = CMTimeConvertScale(
                    start - segment.presentationTime, timescale: CMTimeScale(asbd.mSampleRate),
                    method: .roundTowardPositiveInfinity
                )
                guard trim.isNumeric, trim.value >= 0, trim.value < segment.sampleRange.count else { return }
                let first = segment.sampleRange.lowerBound + Int(trim.value)
                segment = PauseTimeline.AudioSegment(
                    sampleRange: first..<segment.sampleRange.upperBound,
                    presentationTime: segment.presentationTime + trim
                )
            }
            if lastWrittenPTS.isValid, CMTimeCompare(segment.presentationTime, lastWrittenPTS) <= 0 {
                return
            }
            guard ai.isReadyForMoreMediaData,
                  let clean = Self.createCleanAudioBuffer(buf, segment: segment, formatDesc: formatDesc, asbd: asbd)
            else { return }
            if ai.append(clean) {
                lastWrittenPTS = segment.presentationTime
                if logCount == 0 { capsoLog("\(label) append OK"); logCount += 1 }
            } else if logCount < 3 {
                capsoLog("\(label) append FAILED: \(String(describing: w.error))"); logCount += 1
            }
        }
    }

    /// Creates a clean CMSampleBuffer holding `segment` of the SCStream audio data,
    /// preserving the channel layout.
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
        let sourceTotalLength = CMBlockBufferGetDataLength(source)
        let sourceStride = sourceTotalLength / planes
        let planeLength = segment.sampleRange.count * bytesPerFrame
        guard segment.sampleRange.upperBound * bytesPerFrame <= sourceStride else { return nil }
        let totalCopyBytes = planeLength * planes
        guard totalCopyBytes > 0 else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalCopyBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalCopyBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }

        var destination: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: nil, dataPointerOut: &destination
        ) == noErr, let destination else { return nil }

        // Fast path: direct `memcpy` when source CMBlockBuffer is contiguous in memory.
        var srcLengthAtOffset = 0
        var srcPointer: UnsafeMutablePointer<CChar>?
        if CMBlockBufferGetDataPointer(
            source, atOffset: 0, lengthAtOffsetOut: &srcLengthAtOffset,
            totalLengthOut: nil, dataPointerOut: &srcPointer
        ) == noErr, let srcPointer, srcLengthAtOffset >= sourceTotalLength {
            if segment.sampleRange.lowerBound == 0 && planeLength == sourceStride {
                // Full buffer across all planes: single contiguous memcpy.
                memcpy(destination, srcPointer, totalCopyBytes)
            } else {
                let lowerOffset = segment.sampleRange.lowerBound * bytesPerFrame
                for plane in 0..<planes {
                    memcpy(
                        destination + plane * planeLength,
                        srcPointer + plane * sourceStride + lowerOffset,
                        planeLength
                    )
                }
            }
        } else {
            let lowerOffset = segment.sampleRange.lowerBound * bytesPerFrame
            for plane in 0..<planes {
                guard CMBlockBufferCopyDataBytes(
                    source,
                    atOffset: plane * sourceStride + lowerOffset,
                    dataLength: planeLength,
                    destination: destination + plane * planeLength
                ) == noErr else { return nil }
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: segment.presentationTime,
            decodeTimeStamp: .invalid
        )
        var result: CMSampleBuffer?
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

    func finalize() async {
        deactivate()
        let (writer, video) = stateLock.withLock { (assetWriter, videoInput) }
        let retry = video?.stopAccepting()
        guard let writer, writer.status == .writing, let output, output.isCurrent else {
            video?.cancel()
            await retry?.value
            return
        }
        // Cancellation can unlink the movie. Only reset may do that, using
        // the full identity captured before stopping.
        if !hasWrittenFrames {
            await retry?.value
            guard hasWrittenFrames else { return }
        }
        // Finish audio before waiting for a trailing video frame so interleaving
        // cannot stall a writer that is waiting for the other track to end.
        audioLock.withLock {
            drainStartupAudio()
            sysAudioInput?.markAsFinished()
            micAudioInput?.markAsFinished()
        }
        await retry?.value
        if writer.status == .writing, output.isCurrent {
            video?.markAsFinished()
            await writer.finishWriting()
        }
    }

    func reset() {
        reset(cancellingOutputMatching: cancellationIdentity)
    }

    func reset(cancellingOutputMatching identity: DeliveryFileIdentity?) {
        deactivate()
        stateLock.withLock { videoInput }?.cancel()
        audioLock.lock(); defer { audioLock.unlock() }
        // AVAssetWriter.cancelWriting unlinks its URL, including a replacement file.
        if let writer = stateLock.withLock({ assetWriter }), writer.status == .writing,
           let identity, output?.identity == identity {
            writer.cancelWriting()
        }
        stateLock.lock(); defer { stateLock.unlock() }
        outputFile = nil
        failureMonitor = nil
        assetWriter = nil; videoInput = nil; sysAudioInput = nil; micAudioInput = nil
        _activeCodec = .h264
        resetTimingLocked()
    }
}

// MARK: - StreamOutput

final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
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

    /// Immortal retained CFString pointer for `SCStreamFrameInfo.status.rawValue`
    /// so `CFDictionaryGetValue` runs without bridging or ARC traffic per frame.
    private nonisolated(unsafe) static let frameStatusKey: UnsafeRawPointer =
        UnsafeRawPointer(Unmanaged.passRetained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque())

    /// Zero-bridging CoreFoundation lookup of `SCStreamFrameInfo.status == .complete`,
    /// avoiding `CFArray -> [[SCStreamFrameInfo: Any]]` bridging on every 60fps video frame.
    @inline(__always)
    static func isCompleteVideoFrame(_ buf: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
            return false
        }
        let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
        guard let rawValue = CFDictionaryGetValue(dict, frameStatusKey) else {
            return false
        }
        var statusValue: Int = -1
        let cfNum = unsafeBitCast(rawValue, to: CFNumber.self)
        guard CFGetTypeID(cfNum) == CFNumberGetTypeID(),
              CFNumberGetValue(cfNum, .nsIntegerType, &statusValue) else {
            return false
        }
        return statusValue == SCFrameStatus.complete.rawValue
    }

    func stream(_ s: SCStream, didOutputSampleBuffer buf: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buf.isValid else { return }
        switch type {
        case .screen:
            guard Self.isCompleteVideoFrame(buf) else { return }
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
