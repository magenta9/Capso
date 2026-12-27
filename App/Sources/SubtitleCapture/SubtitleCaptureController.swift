import AppKit
import AVFoundation
import CaptureKit
import Observation
import SharedKit

/// Pure state & media controller for subtitle capture (used directly by live
/// screen `LongCaptureOverlay` and hosted inside `SubtitleCaptureWindow` for
/// local video files).
@MainActor
@Observable
final class SubtitleCaptureController {
    enum Mode { case manual, automatic }
    enum Activity { case idle, reading, scanning, choosingFile, exporting, closed }
    enum Output: Equatable { case done, annotate, copy, png(URL) }

    let session: SubtitleSession
    let player: AVPlayer?
    @ObservationIgnored var onBeginExport: ((Output) -> SubtitleSession.PNGPublication?)?
    @ObservationIgnored var onOutput: (@MainActor (SubtitleSession.Export, Output) async throws -> Void)?
    var onClose: (() -> Void)?
    @ObservationIgnored var onRequestCloseWindow: (() -> Void)?
    var mode: Mode = .manual {
        didSet {
            if mode != oldValue, activity == .scanning { stopCapture() }
        }
    }
    private(set) var activity: Activity = .idle
    /// Monotonically increasing revision counter incremented whenever frames or strips mutate.
    private(set) var stackRevision: UInt64 = 0
    private(set) var message: String?
    /// Discrete playback state separated from 10Hz `playhead` updates so root
    /// `SubtitleCaptureView` only re-evaluates on play/pause/end transitions.
    private(set) var isPlaying = false
    private(set) var isPlaybackAtEnd = false
    private(set) var playhead: TimeInterval?
    /// Aligned inline discard confirmation state shared by local video window
    /// and live screen subtitle flows.
    var isConfirmingDiscard = false
    @ObservationIgnored var savePanelPresentation = SavePanelPresentation.live
    @ObservationIgnored var pngEncoder: any ImageEncoding = ImageEncoders.default
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private var observedStackRevisionID: UUID
    @ObservationIgnored private var timeObserver: Any?

    init(session: SubtitleSession) {
        self.session = session
        self.observedStackRevisionID = session.stack.revisionID
        let source = session.source
        if let asset = source.videoAsset, let duration = source.duration {
            let item = AVPlayerItem(asset: asset)
            item.forwardPlaybackEndTime = source.videoStart + CMTime(seconds: duration, preferredTimescale: 60_000)
            self.player = AVPlayer(playerItem: item)
        } else {
            self.player = nil
        }
    }

    var currentStackRevision: UInt64 {
        session.stack.revisionID == observedStackRevisionID ? stackRevision : stackRevision &+ 1
    }

    @discardableResult
    func syncStackRevision() -> UInt64 {
        let latestID = session.stack.revisionID
        if latestID != observedStackRevisionID {
            observedStackRevisionID = latestID
            stackRevision &+= 1
        }
        return stackRevision
    }

    var canCapture: Bool {
        !isConfirmingDiscard && (activity == .scanning || (activity == .idle && (mode == .manual || !isAtEnd)))
    }

    var isAtEnd: Bool {
        guard let duration = session.source.duration else { return false }
        if isPlaying {
            return isPlaybackAtEnd
        }
        return session.position >= duration
    }

    func capture() {
        guard canCapture else { return }
        if activity == .scanning {
            stopCapture()
        } else if mode == .manual {
            let time = currentPlayerTime
            perform(.reading) { [session] in
                if let time { try await session.syncPlayback(at: time) }
                try await session.append()
            }
        } else {
            let time = stopPlayer()
            perform(.scanning) { [session] in
                try await session.scan(startingAt: time) { strip in
                    try await OCRProcessFallback.recognize(image: strip, detectURLs: false)
                        .map(\.text).joined(separator: "\n")
                }
            }
        }
    }

    func stopCapture() {
        guard activity == .scanning || activity == .reading else { return }
        operation?.cancel()
        operation = nil
        activity = .idle
        syncStackRevision()
    }

    func moveStrip(id: UUID, by offset: Int) {
        guard activity == .idle else { return }
        session.stack.move(id: id, by: offset)
        syncStackRevision()
    }

    func removeStrip(id: UUID) {
        guard activity == .idle else { return }
        session.stack.remove(id: id)
        syncStackRevision()
    }

    func replaceFirstFrame() {
        let time = stopPlayer()
        perform(.reading) { [session] in
            if let time { try await session.syncPlayback(at: time) }
            try await session.replaceFirstFrame()
        }
    }

    func pausePlayback(at time: TimeInterval) {
        stopPlayer()
        perform(.reading) { [session] in try await session.syncPlayback(at: time) }
    }

    func seek(to time: TimeInterval) {
        stopPlayer()
        perform(.reading) { [session] in try await session.seek(to: time) }
    }

    func stepFrame(by direction: Int) {
        let time = currentPlayerTime ?? session.position
        guard activity == .idle, let target = session.source.steppedTime(from: time, by: direction) else { return }
        seek(to: target)
    }

    private var currentPlayerTime: TimeInterval? {
        guard playhead != nil, let player else { return nil }
        let time = (player.currentTime() - session.source.videoStart).seconds
        return time.isFinite ? max(0, time) : playhead
    }

    func togglePlayback() {
        guard let player, activity == .idle, !isConfirmingDiscard else { return }
        if let time = currentPlayerTime {
            pausePlayback(at: time)
            return
        }
        let start = isAtEnd ? 0 : session.position
        isPlaying = true
        isPlaybackAtEnd = session.source.duration.map { start >= $0 } ?? false
        playhead = start
        let offset = session.source.videoStart
        let time = offset + CMTime(seconds: start, preferredTimescale: 60_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        let interval = CMTime(value: 1, timescale: 10)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, time.seconds.isFinite else { return }
                let next = max(0, (time - offset).seconds)
                self.playhead = next
                let atEnd = self.session.source.duration.map { next >= $0 } ?? false
                if self.isPlaybackAtEnd != atEnd {
                    self.isPlaybackAtEnd = atEnd
                }
            }
        }
        player.play()
    }

    @discardableResult
    private func stopPlayer() -> TimeInterval? {
        let time = currentPlayerTime
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        isPlaying = false
        isPlaybackAtEnd = false
        playhead = nil
        return time
    }

    func savePNG(onPanelChange: @escaping () -> Void = {}) {
        guard activity == .idle, !SavePanelPresentation.isPresenting else { return }
        isConfirmingDiscard = false
        let pausedAt = stopPlayer()
        activity = .choosingFile
        onPanelChange()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = FileNaming.generateFileName(for: .screenshot, format: .png)
        savePanelPresentation.present(panel) { [weak self] url in
            guard let self, activity == .choosingFile else { return }
            // Restoring activity can notify observers before onPanelChange runs.
            let destination = url.map(ScreenshotFileDestination.init(chosen:))
            activity = .idle
            onPanelChange()
            if let url {
                finish(.png(url), confirmedPNG: destination)
            } else if let pausedAt {
                pausePlayback(at: pausedAt)
            }
        }
    }

    func finish(_ output: Output) {
        finish(output, confirmedPNG: nil)
    }

    private func finish(_ output: Output, confirmedPNG: ScreenshotFileDestination?) {
        guard activity == .idle else { return }
        isConfirmingDiscard = false
        stopPlayer()
        let destination: ScreenshotFileDestination? = if case .png(let url) = output {
            confirmedPNG ?? .init(chosen: url)
        } else { nil }
        let revision = session.stack.revisionID
        let encoder = pngEncoder
        let onPNGPublished = onBeginExport?(output)
        perform(.exporting) { [weak self] in
            guard let self, !Task.isCancelled, session.stack.revisionID == revision else { return }
            let export = try await session.export(
                savingPNGTo: destination, encoder: encoder, onPNGPublished: onPNGPublished
            )
            guard !Task.isCancelled, session.stack.revisionID == revision else { return }
            try await onOutput?(export, output)
            guard !Task.isCancelled, session.stack.revisionID == revision else { return }
            closeSessionOrWindow()
        }
    }

    private func perform(_ action: Activity, work: @escaping @MainActor () async throws -> Void) {
        guard activity == .idle else { return }
        message = nil
        activity = action
        operation = Task { [weak self] in
            defer { self?.syncStackRevision() }
            do {
                try await work()
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    self?.message = Self.describe(error)
                }
            }
            // A cancelled export may be retried unless the editor has closed.
            if Task.isCancelled {
                guard action == .exporting, self?.activity == .exporting else { return }
            }
            self?.activity = .idle
            self?.operation = nil
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case SubtitleStack.Failure.limitReached:
            String(localized: "Image size limit reached. Save this image or remove some subtitles.")
        case SubtitleStack.Failure.invalidFrame:
            String(localized: "The video size changed. Select the video area again.")
        case SubtitleStack.Failure.renderingFailed:
            String(localized: "Could not create the image. Try removing some subtitles.")
        default:
            error.localizedDescription
        }
    }

    /// Interactive cancel request (shows inline discard confirmation when strips exist).
    func requestCancel() {
        guard activity != .exporting, activity != .choosingFile, activity != .closed else { return }
        if isConfirmingDiscard {
            keepEditing()
            return
        }
        if activity == .scanning { stopCapture() }
        if session.stack.strips.isEmpty {
            closeSessionOrWindow()
        } else {
            stopPlayer()
            isConfirmingDiscard = true
        }
    }

    func keepEditing() {
        isConfirmingDiscard = false
    }

    func confirmDiscard() {
        guard isConfirmingDiscard else { return }
        isConfirmingDiscard = false
        closeSessionOrWindow()
    }

    /// Direct programmatic cancel (e.g. after inline confirmation in `LongCaptureModel`).
    func cancel() {
        isConfirmingDiscard = false
        closeSessionOrWindow()
    }

    private func closeSessionOrWindow() {
        if let onRequestCloseWindow {
            onRequestCloseWindow()
        } else {
            endSession()
        }
    }

    func endSession() {
        guard activity != .closed else { return }
        activity = .closed
        isConfirmingDiscard = false
        operation?.cancel()
        operation = nil
        onBeginExport = nil
        onOutput = nil
        stopPlayer()
        onClose?()
        onClose = nil
    }
}
