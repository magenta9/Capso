// Packages/RecordingKit/Sources/RecordingKit/ScreenRecorder.swift

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Observation
import VideoToolbox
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
    case writerFailed(Error?), notRecording, alreadyRecording, noFramesCaptured
    case windowNotFound(CGWindowID)

    public var errorDescription: String? {
        switch self {
        case .noMatchingDisplay: return "No matching display."
        case .writerSetupFailed(let r): return "Writer setup: \(r)"
        case .writerFailedToStart: return "Writer failed to start."
        case .writerFailed(let e): return "Writer: \(e?.localizedDescription ?? "?")"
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

    nonisolated private static var inProgressDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/InProgress", isDirectory: true)
    }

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

    /// Deletes files that failed recordings left behind long enough ago that nothing can still use them.
    nonisolated public static func removeStaleRecordings() {
        removeStaleRecordings(in: inProgressDirectory, before: Date(timeIntervalSinceNow: -3 * 24 * 60 * 60))
    }

    nonisolated static func removeStaleRecordings(in directory: URL, before cutoff: Date) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static let diskSpaceCheckInterval: TimeInterval = 10
    static let audioIssueCheckInterval: TimeInterval = 1

    @ObservationIgnored
    var availableDiskBytes: @Sendable (URL) -> Int64? = DiskSpace.availableBytes(at:)
    @ObservationIgnored
    private let diskSpaceQueue = DispatchQueue(label: "com.capso.recording.diskspace", qos: .utility)
    @ObservationIgnored
    private var recordingSessionID: UInt64 = 0
    @ObservationIgnored
    private var diskSpaceCheckInFlight = false
    @ObservationIgnored
    private var pendingDiskSpaceCheckCount = 0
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
    private var recordingQueue: DispatchQueue?
    private let writer = RecordingWriter()
    private var elapsedTimer: Timer?
    @ObservationIgnored
    private var recordingStartUptime: TimeInterval?
    @ObservationIgnored
    private var elapsedTimeBase: TimeInterval = 0
    var outputFileURL: URL?
    var recordingConfig: RecordingConfig?
    private var recordingSourceSize: CGSize?
    private var streamInterrupted = false

    public init() {}

    /// Returns instantaneous monotonic elapsed recording time (excluding paused intervals).
    public func currentElapsedTime() -> TimeInterval {
        guard state == .recording, let startUptime = recordingStartUptime else {
            return elapsedTime
        }
        return elapsedTimeBase + max(0, ProcessInfo.processInfo.systemUptime - startUptime)
    }

    public func startRecording(
        config: RecordingConfig,
        excludeWindowIDs: [CGWindowID] = [],
        includeWindowIDs: [CGWindowID] = []
    ) async throws {
        capsoLog("startRecording target=\(config.target)")
        guard state == .idle else { throw RecordingError.alreadyRecording }

        state = .preparing
        elapsedTime = 0
        displayedElapsedSeconds = 0
        elapsedTimeBase = 0
        recordingSessionID &+= 1
        diskSpaceCheckInFlight = false
        recordingConfig = config
        pauseTimeline = PauseTimeline()

        do {
            let fileURL = Self.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).mov")
            outputFileURL = fileURL

            // Set up SCStream first (creates the dispatch queue)
            let streamSetup = try await setupStream(
                config: config, excludeWindowIDs: excludeWindowIDs, includeWindowIDs: includeWindowIDs
            )
            recordingSourceSize = streamSetup.sourceSize

            // Create writer ON the recording dispatch queue (thread affinity —
            // AVAssetWriter's AAC encoder must be created and used on same thread)
            let wr = writer
            let cfg = config
            let timeline = pauseTimeline
            let w = streamSetup.dimensions.w; let h = streamSetup.dimensions.h; let url = fileURL
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.recordingQueue!.async {
                    do {
                        try wr.setup(
                            outputURL: url, config: cfg, videoWidth: w, videoHeight: h,
                            pauseTimeline: timeline
                        )
                        cont.resume()
                    } catch { cont.resume(throwing: error) }
                }
            }
            try await stream?.startCapture()
            writer.activate()
            InterruptedRecording.mark(
                fileURL,
                format: config.format,
                recordingAreaSize: streamSetup.sourceSize
            )
            audioMonitor.start(
                expectMicrophone: config.captureMicrophone,
                expectSystemAudio: config.captureSystemAudio,
                at: Date()
            )

            state = .recording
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
            if streamSetup.hasMissingIncludedOverlays, case .window(let windowID) = config.target {
                pendingWindowOverlayRetry = true
                ensureWindowOverlayRetryTracking(windowID: windowID)
            }
            startElapsedTimer()
            capsoLog("Recording started")
        } catch {
            state = .idle; await cleanup(removeOutputFile: true); throw error
        }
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
        resetWindowCapture()
        stopElapsedTimer()
        writer.deactivate()
        if let s = stream, !streamInterrupted {
            do {
                try await s.stopCapture()
            } catch {
                capsoLog("stopCapture failed (continuing to finalize): \(error)")
            }
        }

        guard writer.hasWrittenFrames else {
            capsoLog("No frames written"); await cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.noFramesCaptured
        }

        await writer.finalize()

        if let e = writer.error {
            capsoLog("Writer error: \(e)"); await cleanup(removeOutputFile: true); state = .idle
            throw RecordingError.writerFailed(e)
        }

        guard let url = outputFileURL, let cfg = recordingConfig else {
            await cleanup(); state = .idle; throw RecordingError.notRecording
        }

        let result = RecordingResult(
            fileURL: Self.moveToTemporaryDirectory(url),
            duration: elapsedTime,
            format: cfg.format,
            size: recordingSourceSize ?? .zero
        )
        capsoLog("Done: \(url.lastPathComponent) \(elapsedTime)s")
        await cleanup(); state = .idle
        return result
    }

    /// A finished recording needs no crash protection, so it goes where the system cleans up after us.
    public static func moveToTemporaryDirectory(_ url: URL) -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        // `rename` fails rather than copying gigabytes when the directories are on different volumes.
        return rename(url.path, destination.path) == 0 ? destination : url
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
            hasMissingIncludedOverlays: target.hasMissingIncludedOverlays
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
            let hasMissingOverlays = RecordingWindowCaptureGeometry.hasMissingIncludedOverlays(
                requested: requestedOverlays,
                found: overlayWindows.map(\.windowID)
            )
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
                    displays: displays,
                    hasMissingIncludedOverlays: hasMissingOverlays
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
                RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
                    windowFrame: window.frame, displayFrames: displays.map(\.1)
                ).map { (window.frame, displays[$0.displayIndex].0) }
            return RecordingResolvedTarget(
                filter: filter,
                sourceRect: nil,
                dimensions: dimensions,
                sourceSize: sourceSize,
                initialWindowFrame: initialWindowFrame,
                displays: displays,
                hasMissingIncludedOverlays: !requestedOverlays.isEmpty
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
        pendingWindowOverlayRetry = true
        var missingRequestedOverlays = false
        let succeeded = await performWindowUpdate(on: stream) {
            let content = try await self.shareableContent(excludingWindowIDs: [], includeWindowIDs: ids)
            try Task.checkCancellation()
            guard self.activeIncludedOverlayWindowIDs == ids else { return }
            let target = try self.resolveTarget(for: config, content: content, excludeSet: [], includeWindowIDs: ids)
            missingRequestedOverlays = target.hasMissingIncludedOverlays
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
        guard self.stream === stream, state.isActive, !streamInterrupted else { return }
        if succeeded && !missingRequestedOverlays {
            if activeIncludedOverlayWindowIDs == ids {
                pendingWindowOverlayRetry = false
            }
        } else {
            ensureWindowOverlayRetryTracking(windowID: windowID)
        }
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

    private func ensureWindowOverlayRetryTracking(windowID: CGWindowID) {
        guard windowTrackingTask == nil, state.isActive, !streamInterrupted else { return }
        windowTrackingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let sample = await Self.windowPresence(windowID)
                let currentDisplays = Self.liveDisplays()
                guard !Task.isCancelled, let self, self.state.isActive, !self.streamInterrupted else { return }
                guard self.pendingWindowOverlayRetry else { return }
                guard self.windowUpdateTask == nil else { continue }
                if RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
                    pendingOverlayRetry: self.pendingWindowOverlayRetry,
                    windowIsOnScreen: sample.isOnScreen,
                    windowFrame: sample.frame,
                    displayFrames: currentDisplays.map(\.frame)
                ) {
                    await self.updateWindowRecordingOverlays(includeWindowIDs: self.activeIncludedOverlayWindowIDs)
                    if !self.pendingWindowOverlayRetry { return }
                }
            }
        }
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
        guard case .window(let windowID) = recordingConfig?.target else { return }
        let trackedDisplays = crop?.displays ?? displays
        guard crop != nil || initialWindowFrame != nil || !trackedDisplays.isEmpty else { return }
        windowTrackingTask = Task { [weak self] in
            var trackingState = RecordingWindowCaptureGeometry.TrackingState(
                lastFrame: crop?.windowFrame ?? initialWindowFrame?.frame ?? .zero,
                lastDisplayID: crop?.displayID ?? initialWindowFrame?.displayID,
                lastDisplays: trackedDisplays
            )
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                let sample = await Self.windowPresence(windowID)
                let liveDisplays = Self.liveDisplays()
                let effectiveDisplays = liveDisplays.isEmpty ? trackedDisplays : liveDisplays
                guard !Task.isCancelled, let self, self.state.isActive, let stream = self.stream else { return }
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
                if crop != nil, let displayID = self.activeWindowCaptureDisplayID {
                    switch trackingState.evaluateCropped(
                        frame: frame,
                        isOnScreen: sample.isOnScreen,
                        displays: effectiveDisplays,
                        displayID: displayID,
                        sourceRect: self.activeWindowSourceRect
                    ) {
                    case .unchanged:
                        if trackingState.commitUnchanged(frame: frame, displays: effectiveDisplays) {
                            self.onTrackedWindowFrameChanged?(frame, displayID)
                        }
                        continue
                    case .updateSourceRect(let rect):
                        _ = await self.performWindowUpdate(on: stream) {
                            try await self.updateWindowSourceRect(rect, on: stream)
                            trackingState.commit(frame: frame, displays: effectiveDisplays)
                            self.onTrackedWindowFrameChanged?(frame, displayID)
                        }
                    case .rebuildFilter:
                        await self.updateWindowRecordingOverlays(includeWindowIDs: self.activeIncludedOverlayWindowIDs)
                    }
                } else if let moved = trackingState.evaluateUncropped(
                    frame: frame,
                    isOnScreen: sample.isOnScreen,
                    displays: effectiveDisplays
                ) {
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
        pendingWindowOverlayRetry = false
        setWindowTracking(nil, appliedSourceRect: nil)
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

    func scheduleDiskSpaceCheckIfDue(elapsed: TimeInterval) {
        guard state == .recording, !diskSpaceLowReported, !diskSpaceCheckInFlight,
              elapsed - lastDiskSpaceCheck >= Self.diskSpaceCheckInterval else { return }
        lastDiskSpaceCheck = elapsed
        diskSpaceCheckInFlight = true
        pendingDiskSpaceCheckCount += 1
        let capturedSessionID = recordingSessionID
        let provider = availableDiskBytes
        let exportDirectory = recordingConfig?.exportDirectoryURL
        let recordingDirectory = Self.recordingDirectory
        diskSpaceQueue.async { [weak self] in
            let available = [exportDirectory, recordingDirectory]
                .compactMap { $0 }
                .compactMap(provider)
                .min()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.recordingSessionID == capturedSessionID {
                    self.diskSpaceCheckInFlight = false
                }
                self.applyDiskSpaceCheckResult(available: available, sessionID: capturedSessionID)
                self.finishPendingDiskSpaceCheck()
            }
        }
    }

    internal func waitForPendingDiskSpaceCheckForTesting() async {
        guard pendingDiskSpaceCheckCount > 0 else { return }
        await withCheckedContinuation { continuation in
            if pendingDiskSpaceCheckCount == 0 {
                continuation.resume()
            } else {
                diskSpaceCheckWaiters.append(continuation)
            }
        }
    }

    private func finishPendingDiskSpaceCheck() {
        pendingDiskSpaceCheckCount = max(0, pendingDiskSpaceCheckCount - 1)
        guard pendingDiskSpaceCheckCount == 0, !diskSpaceCheckWaiters.isEmpty else { return }
        let waiters = diskSpaceCheckWaiters
        diskSpaceCheckWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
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

    private func cleanup(removeOutputFile: Bool = false) async {
        recordingSessionID &+= 1
        resetWindowCapture()
        diskSpaceCheckInFlight = false
        if removeOutputFile, let url = outputFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputFileURL = nil
        stream = nil; streamOutput = nil; recordingConfig = nil; recordingQueue = nil; recordingSourceSize = nil
        streamInterrupted = false
        lastDiskSpaceCheck = 0; lastAudioIssueCheck = 0; diskSpaceLowReported = false
        elapsedTimeBase = 0
        writer.reset(); stopElapsedTimer()
        InterruptedRecording.clear()
    }
}

private struct RecordingStreamSetup: Sendable {
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
    let windowCrop: RecordingWindowCaptureGeometry.Crop?
    var initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? = nil
    var displays: [RecordingWindowCaptureGeometry.Display] = []
    var hasMissingIncludedOverlays: Bool = false
}

private struct RecordingResolvedTarget {
    let filter: SCContentFilter
    let sourceRect: CGRect?
    let dimensions: RecordingVideoDimensions
    let sourceSize: CGSize
    var windowCrop: RecordingWindowCaptureGeometry.Crop? = nil
    var initialWindowFrame: (frame: CGRect, displayID: CGDirectDisplayID)? = nil
    var displays: [RecordingWindowCaptureGeometry.Display] = []
    var hasMissingIncludedOverlays: Bool = false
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
        case rebuildFilter
    }

    static func overlayCrop(windowFrame: CGRect, displays: [Display], hasOverlays: Bool) -> Crop? {
        guard hasOverlays, let crop = resolveDisplayLocalSourceRect(
            windowFrame: windowFrame, displayFrames: displays.map(\.frame)
        ) else { return nil }
        return Crop(
            windowFrame: windowFrame, displays: displays,
            displayIndex: crop.displayIndex, sourceRect: crop.sourceRect
        )
    }

    struct TrackingState: Sendable {
        var lastFrame: CGRect
        var lastDisplayID: CGDirectDisplayID?
        var lastDisplays: [Display]

        mutating func commit(frame: CGRect? = nil, displays: [Display]) {
            if let frame { lastFrame = frame }
            lastDisplays = displays
        }

        /// Commits a settled `.unchanged` tick. Advances `lastFrame` whenever display topology
        /// shifted or the frame moved significantly (e.g. display origin + window moved together
        /// with identical local crop), while preserving `lastFrame` for sub-pixel jitter so
        /// cumulative drift still triggers an update.
        @discardableResult
        mutating func commitUnchanged(frame: CGRect, displays: [Display]) -> Bool {
            let topologyChanged = RecordingWindowCaptureGeometry.displaysChanged(
                from: lastDisplays, to: displays
            )
            let movedSignificantly = RecordingWindowCaptureGeometry.hasSignificantFrameChange(
                from: lastFrame, to: frame
            )
            if topologyChanged || movedSignificantly {
                lastFrame = frame
                lastDisplays = displays
                return true
            }
            return false
        }

        func evaluateCropped(
            frame: CGRect,
            isOnScreen: Bool,
            displays: [Display],
            displayID: CGDirectDisplayID,
            sourceRect: CGRect?
        ) -> TrackingUpdate {
            guard isOnScreen else { return .unchanged }
            let topologyChanged = RecordingWindowCaptureGeometry.displaysChanged(
                from: lastDisplays, to: displays
            )
            return RecordingWindowCaptureGeometry.trackingUpdate(
                from: lastFrame,
                to: frame,
                displays: displays,
                displayID: displayID,
                sourceRect: sourceRect,
                windowIsOnScreen: true,
                displaysChanged: topologyChanged
            )
        }

        mutating func evaluateUncropped(
            frame: CGRect,
            isOnScreen: Bool,
            displays: [Display]
        ) -> (frame: CGRect, displayID: CGDirectDisplayID)? {
            guard isOnScreen else { return nil }
            let topologyChanged = RecordingWindowCaptureGeometry.displaysChanged(
                from: lastDisplays, to: displays
            )
            guard topologyChanged || RecordingWindowCaptureGeometry.hasSignificantFrameChange(
                from: lastFrame, to: frame
            ) else {
                lastDisplays = displays
                return nil
            }
            lastFrame = frame
            lastDisplays = displays
            let resolvedDisplayID = RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
                windowFrame: frame, displayFrames: displays.map(\.frame)
            ).map { displays[$0.displayIndex].id } ?? lastDisplayID
            guard let resolvedDisplayID else { return nil }
            lastDisplayID = resolvedDisplayID
            return (frame, resolvedDisplayID)
        }
    }

    static func displaysChanged(from previous: [Display], to current: [Display]) -> Bool {
        guard previous.count == current.count else { return true }
        return zip(previous, current).contains { lhs, rhs in
            lhs.id != rhs.id || lhs.frame != rhs.frame
        }
    }

    static func hasSignificantFrameChange(from previous: CGRect, to frame: CGRect) -> Bool {
        abs(frame.minX - previous.minX) > 0.5 || abs(frame.minY - previous.minY) > 0.5 ||
            abs(frame.width - previous.width) > 0.5 || abs(frame.height - previous.height) > 0.5
    }

    static func trackingUpdate(
        from previous: CGRect,
        to frame: CGRect,
        displays: [Display],
        displayID: CGDirectDisplayID,
        sourceRect: CGRect?,
        windowIsOnScreen: Bool = true,
        displaysChanged: Bool = false
    ) -> TrackingUpdate {
        guard windowIsOnScreen else { return .unchanged }
        guard sourceRect == nil || displaysChanged || hasSignificantFrameChange(from: previous, to: frame)
        else { return .unchanged }
        guard let crop = overlayCrop(windowFrame: frame, displays: displays, hasOverlays: true),
              crop.displayID == displayID else { return .rebuildFilter }
        return crop.sourceRect == sourceRect ? .unchanged : .updateSourceRect(crop.sourceRect)
    }

    static func hasMissingIncludedOverlays(
        requested: [CGWindowID],
        found: [CGWindowID]
    ) -> Bool {
        guard !requested.isEmpty else { return false }
        return !Set(requested).isSubset(of: Set(found))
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

    /// Narrow lock protecting lightweight control/state flags (`active`, `sessionStarted`,
    /// `pauseTimeline`, and writer references). Never held across `AVAssetWriterInput.append`
    /// or `createCleanAudioBuffer` so `@MainActor` `deactivate()`/`hasWrittenFrames`
    /// never stall behind VideoToolbox encode or fragment flushes.
    private let stateLock = NSLock()
    /// Serializes `AVAssetWriterInput.append`, `setup`, `finalize` (`markAsFinished`), and `reset`.
    /// Lock ordering invariant: whenever both locks are acquired, always acquire `appendLock` first.
    private let appendLock = NSLock()
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var active = false
    private var _written = false
    private var _activeCodec: VideoCodec = .h264
    private var pauseTimeline = PauseTimeline()

    // Protected by `stateLock` (written under `appendLock` + `stateLock`):
    private var sessionStartPTS: CMTime = .invalid
    // Protected exclusively by `appendLock`:
    private var writtenFlag = false
    private var lastWrittenVideoPTS: CMTime = .invalid
    private var lastWrittenSysAudioPTS: CMTime = .invalid
    private var lastWrittenMicAudioPTS: CMTime = .invalid

    init() {}

    var hasWrittenFrames: Bool { stateLock.withLock { _written } }
    var activeCodec: VideoCodec { stateLock.withLock { _activeCodec } }
    var error: Error? {
        stateLock.withLock {
            assetWriter?.status == .failed ? assetWriter?.error : nil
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

        switch resolvedCodec {
        case .hevc:
            let hevcBitrate = Int((baseBitrate * hevcBitrateFactor).rounded())
            return [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: hevcBitrate,
                    AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                ] as [String: Any],
            ]
        case .h264:
            return [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(baseBitrate.rounded()),
                    AVVideoMaxKeyFrameIntervalKey: clampedFPS * 2,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ] as [String: Any],
            ]
        }
    }

    /// Set up the writer with ALL inputs, then startWriting.
    func setup(
        outputURL: URL,
        config: RecordingConfig,
        videoWidth: Int,
        videoHeight: Int,
        hevcSupported: Bool = VideoCodec.hevc.isHardwareSupported,
        pauseTimeline: PauseTimeline = PauseTimeline()
    ) throws {
        appendLock.lock(); defer { appendLock.unlock() }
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
        _activeCodec = resolvedCodec
        capsoLog("Writer started: \(videoWidth)x\(videoHeight) \(resolvedCodec.rawValue), sysAudio=\(sysAudioInput != nil), mic=\(micAudioInput != nil)")

        resetTimingLocked()
        self.pauseTimeline = pauseTimeline
    }

    private func resetTimingLocked() {
        sessionStarted = false
        active = false
        _written = false
        writtenFlag = false
        pauseTimeline = PauseTimeline()
        sessionStartPTS = .invalid
        lastWrittenVideoPTS = .invalid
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
        appendLock.withLock {
            let snapshot: (
                writer: AVAssetWriter,
                videoInput: AVAssetWriterInput,
                sessionStarted: Bool,
                sessionStartPTS: CMTime,
                pauseTimeline: PauseTimeline
            )? = stateLock.withLock {
                guard active, let w = assetWriter, let vi = videoInput else { return nil }
                return (w, vi, sessionStarted, sessionStartPTS, pauseTimeline)
            }
            guard let snapshot else { return }
            let w = snapshot.writer
            let vi = snapshot.videoInput
            guard w.status == .writing, vi.isReadyForMoreMediaData else { return }

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(buf)
            guard rawPTS.isValid, !rawPTS.isIndefinite else { return }

            guard let adjustedPTS = snapshot.pauseTimeline.adjustedTime(for: rawPTS),
                  adjustedPTS.isValid, !adjustedPTS.isIndefinite else { return }
            if snapshot.sessionStarted {
                if snapshot.sessionStartPTS.isValid, CMTimeCompare(adjustedPTS, snapshot.sessionStartPTS) < 0 {
                    return
                }
                if lastWrittenVideoPTS.isValid, CMTimeCompare(adjustedPTS, lastWrittenVideoPTS) <= 0 {
                    return
                }
            }
            // Skip CMSampleBufferCreateCopyWithNewTiming when no pause offset shifted PTS.
            let bufferToWrite: CMSampleBuffer
            if CMTimeCompare(adjustedPTS, rawPTS) == 0 {
                bufferToWrite = buf
            } else {
                guard let retimed = Self.copy(buf, presentationTime: adjustedPTS) else { return }
                bufferToWrite = retimed
            }

            if !snapshot.sessionStarted {
                let stillActive = stateLock.withLock { () -> Bool in
                    guard active else { return false }
                    sessionStarted = true
                    sessionStartPTS = adjustedPTS
                    return true
                }
                guard stillActive else { return }
                w.startSession(atSourceTime: adjustedPTS)

                if let pb = CMSampleBufferGetImageBuffer(buf) {
                    capsoLog("Session started: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) at \(adjustedPTS.seconds)s")
                }
            }

            if !vi.append(bufferToWrite) {
                capsoLog("Video append FAILED: \(String(describing: w.error))")
            } else {
                lastWrittenVideoPTS = adjustedPTS
                if !writtenFlag {
                    writtenFlag = true
                    stateLock.withLock { _written = true }
                }
            }
        }
    }

    private static func copy(_ buf: CMSampleBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(buf),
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

    func appendSystemAudio(_ buf: CMSampleBuffer) {
        appendLock.lock(); defer { appendLock.unlock() }
        appendAudio(
            buf,
            isMicrophone: false,
            lastWrittenPTS: &lastWrittenSysAudioPTS,
            label: "sys",
            logCount: &sysAudioLogCount
        )
    }

    func appendMicAudio(_ buf: CMSampleBuffer) {
        appendLock.lock(); defer { appendLock.unlock() }
        appendAudio(
            buf,
            isMicrophone: true,
            lastWrittenPTS: &lastWrittenMicAudioPTS,
            label: "mic",
            logCount: &micAudioLogCount
        )
    }

    private func appendAudio(
        _ buf: CMSampleBuffer,
        isMicrophone: Bool,
        lastWrittenPTS: inout CMTime,
        label: String,
        logCount: inout Int
    ) {
        // Drop audio before video starts the session or when the writer is inactive.
        let snapshot: (
            writer: AVAssetWriter,
            audioInput: AVAssetWriterInput,
            sessionStartPTS: CMTime,
            pauseTimeline: PauseTimeline
        )? = stateLock.withLock {
            guard active, sessionStarted,
                  let w = assetWriter,
                  let ai = isMicrophone ? micAudioInput : sysAudioInput else { return nil }
            return (w, ai, sessionStartPTS, pauseTimeline)
        }
        guard let snapshot else { return }
        let w = snapshot.writer
        let ai = snapshot.audioInput
        guard w.status == .writing else { return }

        guard let formatDesc = CMSampleBufferGetFormatDescription(buf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              asbd.mSampleRate > 0 else { return }
        let sampleCount = CMSampleBufferGetNumSamples(buf)
        if logCount == 0 {
            capsoLog("\(label) audio: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) samples=\(sampleCount)")
        }
        snapshot.pauseTimeline.forEachAudioSegment(
            pts: CMSampleBufferGetPresentationTimeStamp(buf),
            duration: CMTime(value: CMTimeValue(sampleCount), timescale: CMTimeScale(asbd.mSampleRate)),
            sampleCount: sampleCount
        ) { segment in
            if snapshot.sessionStartPTS.isValid, CMTimeCompare(segment.presentationTime, snapshot.sessionStartPTS) < 0 {
                return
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

    private struct Refs { let w: AVAssetWriter?; let v: AVAssetWriterInput?; let sa: AVAssetWriterInput?; let ma: AVAssetWriterInput? }
    private func refs() -> Refs {
        stateLock.withLock {
            Refs(w: assetWriter, v: videoInput, sa: sysAudioInput, ma: micAudioInput)
        }
    }

    func finalize() async {
        stateLock.withLock {
            active = false
        }
        // Acquire `appendLock` so any in-flight `appendVideo`/`appendAudio` finishes before
        // calling `markAsFinished()` on the inputs.
        let writerToFinish: AVAssetWriter? = appendLock.withLock {
            let r = refs()
            r.v?.markAsFinished(); r.sa?.markAsFinished(); r.ma?.markAsFinished()
            return r.w
        }
        if let w = writerToFinish, w.status == .writing { await w.finishWriting() }
    }

    func reset() {
        appendLock.lock(); defer { appendLock.unlock() }
        stateLock.lock(); defer { stateLock.unlock() }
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
