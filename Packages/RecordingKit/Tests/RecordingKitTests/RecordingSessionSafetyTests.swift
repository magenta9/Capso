import AVFoundation
import CapsoTestSupport
import Foundation
import Observation
import SharedKit
import Testing
import os
@testable import RecordingKit

@Suite("Recording startup and output ownership", .serialized)
struct RecordingSessionSafetyTests {
    private func config(audio: Bool = false) -> RecordingConfig {
        RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: audio, captureMicrophone: audio, showCursor: true
        )
    }

    private func pts(_ tick: Int) -> CMTime { CMTime(value: Int64(tick), timescale: 30) }

    @Test("Both audio tracks keep valid samples while the first video session is being established")
    func startupAudio() async throws {
        try await withTemporaryDirectory(prefix: "capso-startup-audio") { dir in
            let url = dir.url(named: "startup.mov")
            let starting = AsyncSignal()
            let finished = AsyncSignal()
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let writer = RecordingWriter(startSession: { asset, start in
                starting.signal()
                _ = release.wait(timeout: .now() + 5)
                asset.startSession(atSourceTime: start)
            })
            let timeline = PauseTimeline()
            timeline.pause(at: pts(32))
            timeline.resume(at: pts(34))
            try writer.setup(outputURL: url, config: config(audio: true), videoWidth: 160, videoHeight: 120, pauseTimeline: timeline)
            writer.activate()
            DispatchQueue.global().async {
                defer { finished.signal() }
                do { writer.appendVideo(try makeNV12VideoSampleBuffer(pts: pts(30), duration: pts(1))) }
                catch { Issue.record(error) }
            }
            try #require(try await starting.wait(timeout: .seconds(2)))
            // Includes a sample before start, four eligible buffers and two inside the pause.
            for i in 29..<36 {
                let sample = try makeAudioSampleBuffer(frameCount: 1600, pts: pts(i)) { index, _ in
                    0.5 * sin(Float(index) * .pi / 24)
                }
                writer.appendSystemAudio(sample)
                writer.appendMicAudio(sample)
            }
            release.signal()
            try #require(try await finished.wait(timeout: .seconds(2)))
            for i in 36..<42 {
                writer.appendVideo(try makeNV12VideoSampleBuffer(pts: pts(i), duration: pts(1)))
                let audio = try makeAudioSampleBuffer(frameCount: 1600, pts: pts(i))
                writer.appendSystemAudio(audio)
                writer.appendMicAudio(audio)
            }
            await writer.finalize()
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try #require(tracks.count == 2)
            for track in tracks {
                let range = try await track.load(.timeRange)
                #expect(abs(range.start.seconds) < 0.005)
                #expect(abs(range.duration.seconds - pts(10).seconds) < 0.025)
                let first = try #require(try readAudioSampleRanges(asset: asset, track: track).first)
                #expect(abs(first.start) < 0.005)
                // An AAC track can start at zero even if the encoder inserted silence.
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = CMTimeRange(start: .zero, duration: pts(2))
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
                ])
                reader.add(output)
                try #require(reader.startReading())
                var peak: Float = 0
                while let sample = output.copyNextSampleBuffer(), let block = sample.dataBuffer {
                    let bytes = CMBlockBufferGetDataLength(block)
                    var pcm = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
                    let status = pcm.withUnsafeMutableBytes { storage in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: storage.baseAddress!)
                    }
                    try #require(status == noErr)
                    peak = max(peak, pcm.map(abs).max() ?? 0)
                }
                #expect(reader.status == .completed)
                #expect(peak > 0.25)
            }
        }
    }

    @Test("A startup buffer straddling the first video frame keeps its in-session samples without later audio")
    func startupAudioOverlap() async throws {
        try await withTemporaryDirectory(prefix: "capso-startup-overlap") { dir in
            let url = dir.url(named: "overlap.mov")
            let writer = RecordingWriter()
            try writer.setup(outputURL: url, config: config(audio: true), videoWidth: 160, videoHeight: 120)
            writer.activate()
            let sample = try makeAudioSampleBuffer(
                frameCount: 4800, pts: CMTime(value: 19, timescale: 20), value: 0.4, interleaved: false
            )
            writer.appendSystemAudio(sample)
            writer.appendMicAudio(sample)
            writer.appendVideo(try makeNV12VideoSampleBuffer(pts: pts(30), duration: pts(3)))
            await writer.finalize()
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try #require(tracks.count == 2)
            for track in tracks {
                let range = try await track.load(.timeRange)
                #expect(abs(range.start.seconds) < 0.005)
                #expect(abs(range.duration.seconds - 0.05) < 0.005)
            }
        }
    }

    @Test("Startup audio storage is bounded in samples, bytes and time")
    func startupAudioBounds() throws {
        var queue = RecordingStartupAudio()
        for i in 0..<100 {
            queue.append(try makeAudioSampleBuffer(frameCount: 8, pts: CMTime(value: Int64(i), timescale: 1000)))
        }
        #expect(queue.samples.count == RecordingStartupAudio.maximumBuffers)
        queue.append(try makeAudioSampleBuffer(frameCount: 1600, pts: pts(30)))
        #expect(queue.samples.count == 1)
        for _ in 0..<10 { queue.append(try makeAudioSampleBuffer(frameCount: 16384, pts: pts(31))) }
        #expect(queue.bytes <= RecordingStartupAudio.maximumBytes)
        #expect(queue.take().count == 4)
        #expect(queue.samples.isEmpty)
        #expect(queue.bytes == 0)
    }

    @Test("Retry copies retain timing, image data and propagating color metadata")
    func retryCopyContent() throws {
        var pool = RecordingVideoBufferPool()
        let sample = try makeNV12VideoSampleBuffer(pts: pts(20), duration: pts(1), lumaFill: 123)
        let original = try #require(sample.imageBuffer)
        CVBufferSetAttachment(original, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        let detached = pool.copy(sample)
        let copy = try #require(detached)
        let image = try #require(copy.imageBuffer)
        #expect(image !== original)
        #expect(copy.presentationTimeStamp == sample.presentationTimeStamp)
        #expect(copy.duration == sample.duration)
        let color = CVBufferCopyAttachment(image, kCVImageBufferColorPrimariesKey, nil)
        #expect((color as? String) == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String))
        try #require(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        for plane in 0..<2 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(image, plane))
            let lastRow = CVPixelBufferGetHeightOfPlane(image, plane) - 1
            let offset = lastRow * CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            #expect(base.load(fromByteOffset: offset, as: UInt8.self) == (plane == 0 ? 123 : 128))
        }
    }

    @Test("A stalled writer gives leased video surfaces back to a finite capture pool", arguments: [5, 8])
    func finiteCapturePool(depth: Int) async throws {
        try await withTemporaryDirectory(prefix: "capso-video-pool") { dir in
            let url = dir.url(named: "finite.mov")
            let ready = OSAllocatedUnfairLock(initialState: false)
            let writer = RecordingWriter { input in ready.withLock { $0 } && input.isReadyForMoreMediaData }
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            writer.activate()
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            var optional: CVPixelBufferPool?
            try #require(CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &optional) == kCVReturnSuccess)
            let pool = try #require(optional)
            let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: depth] as CFDictionary
            func lease() -> CVPixelBuffer? {
                var image: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &image)
                return image
            }
            // Other capture/encoding work leaves three surfaces available.
            let busy = try (0..<(depth - 3)).map { _ in try #require(lease()) }
            defer { withExtendedLifetime(busy) {} }
            for i in 0..<3 {
                try autoreleasepool {
                    let image = try #require(lease())
                    let sample = try CMSampleBuffer(
                        imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
                        sampleTiming: .init(duration: pts(1), presentationTimeStamp: pts(i), decodeTimeStamp: .invalid)
                    )
                    writer.appendVideo(sample)
                }
            }
            #expect(lease() != nil)
            ready.withLock { $0 = true }
            await writer.finalize()
            let asset = AVURLAsset(url: url)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try readTrackPresentationTimestamps(asset: asset, track: track) == [pts(0), pts(1), pts(2)])
        }
    }

    @Test("KVO reports an asset writer's terminal state without another media callback")
    func terminalStatus() async throws {
        try await withTemporaryDirectory(prefix: "capso-writer-status") { dir in
            let url = dir.url(named: "occupied.mov")
            let original = Data([1, 2, 3])
            try original.write(to: url)
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120
            ])
            writer.add(input)
            let failed = AsyncSignal()
            let notifications = OSAllocatedUnfairLock(initialState: 0)
            let monitor = RecordingWriterFailureMonitor(writer: writer) { _ in
                notifications.withLock { $0 += 1 }
                failed.signal()
            }
            #expect(!writer.startWriting())
            #expect(writer.status == .failed)
            try #require(try await failed.wait(timeout: .seconds(2)))
            monitor.record(CocoaError(.fileWriteUnknown))
            #expect(notifications.withLock { $0 } == 1)
            #expect((monitor.error as NSError?)?.code == (writer.error as NSError?)?.code)
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test("A terminal writer failure only offers recovery for a playable movie fragment", arguments: [false, true])
    @MainActor
    func failureDuringAudio(hasFragment: Bool) async throws {
        try await withTemporaryDirectory(prefix: "capso-audio-failure") { dir in
            let url = dir.url(named: "interrupted.mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let defaults = settings.defaults
            let offered = try await stopFailedWriter(at: url, defaults: defaults, hasFragment: hasFragment)
            #expect(offered == hasFragment)
            let recovered = InterruptedRecording.take(defaults: defaults)
            #expect((recovered != nil) == hasFragment)
            let movie = AVURLAsset(url: url)
            if hasFragment {
                #expect(recovered?.sourceIdentity == DeliveryFileIdentity.of(url))
                #expect(try await movie.load(.isPlayable))
                let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
                #expect(try !readTrackPresentationTimestamps(asset: movie, track: track).isEmpty)
                let audio = try await movie.loadTracks(withMediaType: .audio)
                #expect(audio.count == 2)
                for track in audio {
                    #expect(try !readAudioSampleRanges(asset: movie, track: track).isEmpty)
                }
            } else {
                #expect((try? await movie.load(.isPlayable)) != true)
            }
        }
    }

    private func rewriteInPlace(_ url: URL) throws {
        let before = try #require(DeliveryFileIdentity.of(url))
        let bytes = try Data(contentsOf: url)
        let file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: bytes)
        try file.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: url.path
        )
        let after = try #require(DeliveryFileIdentity.of(url))
        #expect(after.id == before.id)
        #expect(after.fileSize == before.fileSize)
        #expect(after != before)
    }

    @Test("A playable failed movie cannot adopt a same-inode rewrite before stop or recovery", arguments: [true, false])
    @MainActor
    func editedFailedMovie(beforeStop: Bool) async throws {
        try await withTemporaryDirectory(prefix: "capso-failed-rewrite") { dir in
            let url = dir.url(named: "failed.mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let offered = try await stopFailedWriter(at: url, defaults: settings.defaults, hasFragment: true) { _ in
                if beforeStop { try rewriteInPlace(url) }
            }
            #expect(offered == !beforeStop)
            if !beforeStop { try rewriteInPlace(url) }
            #expect(try await AVURLAsset(url: url).load(.isPlayable))
            let identity = try #require(DeliveryFileIdentity.of(url))
            let relaunch = try #require(UserDefaults(suiteName: settings.suiteName))
            #expect(InterruptedRecording.take(defaults: relaunch) == nil)
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantFuture, defaults: relaunch)
            #expect(DeliveryFileIdentity.of(url) == identity)
        }
    }

    @Test("A writer failure pins the recovery marker before stop has a chance to run")
    @MainActor
    func recoveryBeforeStop() async throws {
        try await withTemporaryDirectory(prefix: "capso-failed-claim") { dir in
            let url = dir.url(named: "failed.mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let offered = try await stopFailedWriter(at: url, defaults: settings.defaults, hasFragment: true) { _ in
                try rewriteInPlace(url)
                let relaunched = try #require(UserDefaults(suiteName: settings.suiteName))
                #expect(InterruptedRecording.take(defaults: relaunched) == nil)
            }
            #expect(!offered)
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantFuture, defaults: settings.defaults)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    enum HeaderChange: CaseIterable, Sendable {
        case none, editBeforeStop, replaceBeforeStop, editAfterStop, replaceAfterStop, active
    }

    @Test("Only unchanged abandoned fragments without video expire", arguments: HeaderChange.allCases)
    @MainActor
    func failedHeader(_ change: HeaderChange) async throws {
        try await withTemporaryDirectory(prefix: "capso-failed-header") { dir in
            let url = dir.url(named: "failed.mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let offered = try await stopFailedWriter(at: url, defaults: settings.defaults, hasFragment: false) { _ in
                if change == .editBeforeStop { try rewriteInPlace(url) }
                if change == .replaceBeforeStop { try Data([4, 5, 6]).write(to: url, options: .atomic) }
            }
            #expect(!offered)
            let defaults = try #require(UserDefaults(suiteName: settings.suiteName))
            #expect(InterruptedRecording.take(defaults: defaults) == nil)
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantPast, defaults: defaults)
            try #require(FileManager.default.fileExists(atPath: url.path))
            switch change {
            case .editAfterStop: try rewriteInPlace(url)
            case .replaceAfterStop: try Data([10, 11, 12]).write(to: url, options: .atomic)
            case .active: InterruptedRecording.mark(url, defaults: defaults)
            case .none, .editBeforeStop, .replaceBeforeStop: break
            }
            let identity = try #require(DeliveryFileIdentity.of(url))
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantFuture, defaults: defaults)
            #expect(DeliveryFileIdentity.of(url) == (change == .none ? nil : identity))
        }
    }

    @Test("A temporary read failure cannot schedule playable footage for expiry", arguments: [false, true])
    @MainActor
    func unreadableRecording(replacedMarker: Bool) async throws {
        try await withTemporaryDirectory(prefix: "capso-unreadable-fragment") { dir in
            let url = dir.url(named: "recording.mov")
            let next = dir.url(named: "next.mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let defaults = settings.defaults
            let offered = try await stopFailedWriter(at: url, defaults: defaults, hasFragment: true) { _ in
                if replacedMarker {
                    try Data([1]).write(to: next)
                    InterruptedRecording.mark(next, defaults: defaults)
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
                try #require(!FileManager.default.isReadableFile(atPath: url.path))
            }
            #expect(!offered)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let movie = AVURLAsset(url: url)
            try #require(try await movie.load(.isPlayable))
            let identity = try #require(DeliveryFileIdentity.of(url))
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantFuture, defaults: defaults)
            #expect(DeliveryFileIdentity.of(url) == identity)
            #expect(defaults.string(forKey: InterruptedRecording.key) == (replacedMarker ? next.path : nil))
        }
    }

    enum Takeover: CaseIterable, Sendable { case beforeStop, duringCleanup }

    @Test("A failed writer cannot offer another recording or expire playable footage after a marker change",
          arguments: [false, true], Takeover.allCases)
    @MainActor
    func recoveryTakeover(hasFragment: Bool, takeover: Takeover) async throws {
        try await withTemporaryDirectory(prefix: "capso-recovery-takeover") { dir in
            let url = dir.url(named: "failed.mov")
            let next = dir.url(named: "next.mov")
            try Data([6, 7, 8]).write(to: next)
            let nextIdentity = try #require(DeliveryFileIdentity.of(next))
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let suite = settings.suiteName
            let markNext: @Sendable () -> Void = {
                guard let defaults = UserDefaults(suiteName: suite) else {
                    Issue.record("Unable to reopen isolated defaults")
                    return
                }
                InterruptedRecording.mark(next, defaults: defaults)
            }
            let offered = try await stopFailedWriter(
                at: url, defaults: settings.defaults, hasFragment: hasFragment
            ) { recorder in
                let snapshot = try #require(recorder.writer.failureSnapshot)
                #expect(DeliveryFileIdentity.of(url) == snapshot)
                try #require(InterruptedRecording.hasSealedMarker(for: url, snapshot: snapshot, defaults: settings.defaults))
                switch takeover {
                case .beforeStop: markNext()
                case .duringCleanup:
                    // The URL is cleared after checking playability and before awaiting writer reset.
                    withObservationTracking { _ = recorder.outputFileURL } onChange: { markNext() }
                }
            }
            #expect(!offered)
            let defaults = try #require(UserDefaults(suiteName: suite))
            try #require(defaults.string(forKey: InterruptedRecording.key) == next.path)
            let identity = try #require(DeliveryFileIdentity.of(url))
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantPast, defaults: defaults)
            #expect(DeliveryFileIdentity.of(url) == identity)
            ScreenRecorder.removeStaleRecordings(in: dir.url, before: .distantFuture, defaults: defaults)
            #expect(DeliveryFileIdentity.of(url) == (hasFragment ? identity : nil))
            #expect(InterruptedRecording.take(defaults: defaults)?.sourceIdentity == nextIdentity)
        }
    }

    @MainActor
    private func stopFailedWriter(
        at url: URL, defaults: UserDefaults, hasFragment: Bool, beforeStop: (ScreenRecorder) throws -> Void = { _ in }
    ) async throws -> Bool {
        let session = OSAllocatedUnfairLock(uncheckedState: AVAssetWriter?.none)
        let writer = RecordingWriter(startSession: { asset, start in
            session.withLockUnchecked { $0 = asset }
            asset.startSession(atSourceTime: start)
        })
        let recorder = ScreenRecorder(writer: writer)
        let config = config(audio: true)
        let failed = AsyncSignal()
        var messages: [NSError] = []
        recorder.onWriterFailure = { error in
            messages.append(error as NSError)
            failed.signal()
        }
        let handler = recorder.writerFailureHandler()
        try writer.setup(
            outputURL: url, config: config, videoWidth: 160, videoHeight: 120,
            onVideoFrameLoss: { Issue.record("Terminal errors cannot become ignorable frame loss") },
            onWriterFailure: { _ = handler($0) }
        )
        recorder.outputFileURL = url
        recorder.recordingConfig = config
        recorder.markForRecovery(
            try #require(writer.output), format: .video, size: .zero,
            defaults: defaults, inProgressDirectory: url.deletingLastPathComponent()
        )
        recorder.state = .recording
        writer.activate()
        writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero, duration: pts(1)))
        let asset = try #require(session.withLockUnchecked { $0 })
        let video = try #require(asset.inputs.first { $0.mediaType == .video })
        // Cross a five-second fragment boundary only in the recoverable case.
        let frames = hasFragment ? 210 : 2
        for i in 0..<(frames + 4) {
            try #require(try await waitUntil(pollInterval: .milliseconds(1)) {
                asset.inputs.allSatisfy(\.isReadyForMoreMediaData)
            })
            if i > 0 && i < frames {
                writer.appendVideo(try makeNV12VideoSampleBuffer(pts: pts(i), duration: pts(1)))
            }
            let sample = try makeAudioSampleBuffer(frameCount: 1600, pts: pts(i), value: 0.25)
            writer.appendSystemAudio(sample)
            writer.appendMicAudio(sample)
        }
        try #require(asset.status == .writing)
        try #require(writer.videoWriteReport.written == frames)
        // Bypass the timestamp filter at the AVFoundation input. A backwards
        // PTS fails the real writer without any further recorder callbacks.
        _ = video.append(try makeNV12VideoSampleBuffer(pts: .zero, duration: pts(1)))
        try #require(try await failed.wait(timeout: .seconds(2)))
        try #require(asset.status == .failed)
        let failure = try #require(asset.error as NSError?)
        #expect(messages.map(\.domain) == [failure.domain])
        #expect(messages.map(\.code) == [failure.code])
        #expect(try #require(DeliveryFileIdentity.of(url)).fileSize > 0)
        try beforeStop(recorder)
        let offered: Bool
        do {
            _ = try await recorder.stopRecording()
            Issue.record("A terminal error cannot be published as success")
            return false
        } catch RecordingError.writerFailed(let error, let canRecover) {
            #expect((error as NSError?)?.domain == failure.domain)
            #expect((error as NSError?)?.code == failure.code)
            offered = canRecover
        }
        #expect(asset.status == .failed)
        #expect(recorder.state == .idle)
        recorder.state = .recording
        await handler(CocoaError(.fileWriteUnknown)).value
        #expect(messages.count == 1)
        return offered
    }

    enum FinishedMovie: CaseIterable, Sendable {
        case unchanged, edited, replaced, active, outside, anotherRecording
    }

    @Test("Only a verified local movie left after a temporary name collision can expire",
          arguments: FinishedMovie.allCases)
    @MainActor
    func stopWithCollision(_ change: FinishedMovie) async throws {
        try await withTemporaryDirectory(prefix: "capso-write-collision") { dir in
            let directory = change == .outside ? try dir.makeSubdirectory(named: "outside") : dir.url
            let url = directory.appendingPathComponent("\(UUID().uuidString).mov")
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try Data([8, 9]).write(to: destination, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: destination) }
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let recorder = ScreenRecorder()
            let config = config()
            try recorder.writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
            recorder.outputFileURL = url
            recorder.recordingConfig = config
            recorder.markForRecovery(
                try #require(recorder.writer.output), format: .video, size: .zero,
                defaults: settings.defaults, inProgressDirectory: dir.url
            )
            recorder.state = .recording
            recorder.writer.activate()
            recorder.writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero, duration: pts(1)))
            let other = dir.url(named: "new-session.mov")
            if change == .anotherRecording {
                try Data([6, 7]).write(to: other)
                InterruptedRecording.mark(other, defaults: settings.defaults)
            }
            let result = try await recorder.stopRecording()
            #expect(result.fileURL == url)
            #expect(try Data(contentsOf: destination) == Data([8, 9]))
            let identity = try #require(result.sourceIdentity)
            #expect(identity == DeliveryFileIdentity.of(url))
            #expect(identity.fileSize > 0)
            let relaunched = try #require(UserDefaults(suiteName: settings.suiteName))
            let expectedMarker = change == .anotherRecording ? other.path : nil
            #expect(relaunched.string(forKey: InterruptedRecording.key) == expectedMarker)
            ScreenRecorder.removeStaleRecordings(in: directory, before: .distantPast, defaults: relaunched)
            try #require(DeliveryFileIdentity.of(url) == identity)
            switch change {
            case .edited: try rewriteInPlace(url)
            case .replaced:
                try Data([1, 2, 3]).write(to: url, options: .atomic)
                #expect(result.sourceIdentity != DeliveryFileIdentity.of(url))
            case .active: InterruptedRecording.mark(url, defaults: relaunched)
            case .unchanged, .outside, .anotherRecording: break
            }
            let current = try #require(DeliveryFileIdentity.of(url))
            ScreenRecorder.removeStaleRecordings(in: directory, before: .distantFuture, defaults: relaunched)
            let expires = change == .unchanged || change == .anotherRecording
            #expect(DeliveryFileIdentity.of(url) == (expires ? nil : current))
            #expect(try Data(contentsOf: destination) == Data([8, 9]))
            if change == .anotherRecording {
                #expect(InterruptedRecording.take(defaults: relaunched)?.videoURL == other)
            }
        }
    }

    enum Change: CaseIterable, Sendable { case none, editBeforeStop, edit, replace }

    @Test("The first frame times out during stop and only an unchanged empty movie can be deleted",
          arguments: Change.allCases, [false, true])
    @MainActor
    func changedDuringFinalization(change: Change, withAudio: Bool) async throws {
        try await withTemporaryDirectory(prefix: "capso-finalizing") { dir in
            let url = dir.url(named: "stalled.mov")
            let writer = RecordingWriter { _ in false }
            let recorder = ScreenRecorder(writer: writer)
            let replacement = Data([12, 34, 56])
            let config = config(audio: withAudio)
            @Sendable func edit() throws {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: replacement)
                try handle.close()
            }
            try writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120, onVideoFrameLoss: {
                // The retry task notifies before it returns to finalize().
                do {
                    switch change {
                    case .none, .editBeforeStop: return
                    case .edit: try edit()
                    case .replace: try replacement.write(to: url, options: .atomic)
                    }
                } catch { Issue.record(error) }
            })
            recorder.outputFileURL = url
            recorder.recordingConfig = config
            recorder.state = .recording
            writer.activate()
            writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero, duration: pts(1)))
            // A five-second audio fragment must not materialize during zero-frame cancellation.
            if withAudio {
                for i in 0..<150 {
                    let audio = try makeAudioSampleBuffer(frameCount: 1600, pts: pts(i))
                    writer.appendSystemAudio(audio)
                    writer.appendMicAudio(audio)
                }
            }
            #expect(!writer.hasWrittenFrames)
            if change == .editBeforeStop { try edit() }
            #expect(writer.cancellationIdentity == writer.output?.initialIdentity)
            do {
                _ = try await recorder.stopRecording()
                Issue.record("An empty movie was published")
            } catch RecordingError.noFramesCaptured {}
            #expect(recorder.state == .idle)
            #expect(recorder.lastVideoWriteReport.droppedForBackpressure == 1)
            if change == .none {
                #expect(!FileManager.default.fileExists(atPath: url.path))
            } else {
                #expect(try Data(contentsOf: url) == replacement)
            }
        }
    }

    @Test("An empty output edited in place cannot be cancelled by the asset writer", arguments: [false, true])
    func editedAfterCleanupSnapshot(explicitSnapshot: Bool) throws {
        try withTemporaryDirectory(prefix: "capso-cleanup-changed") { dir in
            let url = dir.url(named: "changed.mov")
            let writer = RecordingWriter()
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            let output = try #require(writer.output)
            let snapshot = try #require(output.identity)
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Data([10, 20, 30]))
            try handle.close()
            #expect(output.isCurrent)
            #expect(output.identity != snapshot)
            if explicitSnapshot { writer.reset(cancellingOutputMatching: snapshot) } else { writer.reset() }
            #expect(try Data(contentsOf: url) == Data([10, 20, 30]))
        }
    }

    @Test("A startup abort cannot cancel another file that replaced the writer's path")
    func replacedAtStartup() throws {
        try withTemporaryDirectory(prefix: "capso-start-replaced") { dir in
            let url = dir.url(named: "failed.mov")
            let writer = RecordingWriter()
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            let replacement = Data([42, 43, 44])
            try replacement.write(to: url, options: .atomic)
            writer.reset()
            #expect(try Data(contentsOf: url) == replacement)
        }
    }

    @Test("Stopping never deletes, publishes or clears a replacement's own recovery marker",
          arguments: [false, true], [false, true])
    @MainActor
    func replacedBeforeStop(hasFrame: Bool, replacementMarked: Bool) async throws {
        try await withTemporaryDirectory(prefix: "capso-stop-replaced") { dir in
            let url = dir.url(named: "\(UUID().uuidString).mov")
            let settings = try IsolatedUserDefaults()
            defer { settings.cleanup() }
            let recorder = ScreenRecorder()
            let config = config()
            try recorder.writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
            recorder.markForRecovery(
                try #require(recorder.writer.output), format: .video, size: .zero,
                defaults: settings.defaults, inProgressDirectory: dir.url
            )
            recorder.recordingConfig = config
            recorder.outputFileURL = url
            recorder.state = .recording
            recorder.writer.activate()
            if hasFrame {
                recorder.writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero, duration: pts(1)))
            }
            let replacement = Data([99, 100, 101])
            try replacement.write(to: url, options: .atomic)
            if replacementMarked { InterruptedRecording.mark(url, defaults: settings.defaults) }
            do {
                let unexpected = try await recorder.stopRecording()
                Issue.record("Published a replacement at \(unexpected.fileURL)")
                if unexpected.fileURL != url { try? FileManager.default.removeItem(at: unexpected.fileURL) }
            } catch is RecordingError {}
            #expect(recorder.state == .idle)
            #expect(try Data(contentsOf: url) == replacement)
            let claimed = InterruptedRecording.take(defaults: settings.defaults)
            #expect(claimed?.sourceIdentity == (replacementMarked ? DeliveryFileIdentity.of(url) : nil))
        }
    }

    @Test("An unowned path that failed writer creation is never claimed for cleanup")
    @MainActor
    func setupFailedOnOccupiedOutput() async throws {
        try await withTemporaryDirectory(prefix: "capso-occupied") { dir in
            let recorder = ScreenRecorder()
            let url = dir.url(named: "occupied.mov")
            let existing = Data([1, 2, 3])
            try existing.write(to: url)
            recorder.outputFileURL = url
            #expect(throws: RecordingError.self) {
                try recorder.writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            }
            recorder.state = .recording
            _ = try? await recorder.stopRecording()
            #expect(try Data(contentsOf: url) == existing)
        }
    }

    @Test("A replaced interrupted recording survives recovery and stale cleanup on subsequent launches")
    func replacedBeforeRelaunch() throws {
        try withTemporaryDirectory(prefix: "capso-marker-replaced") { dir in
            let suite = "capso-marker-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let cutoff = Date(timeIntervalSinceNow: -3 * 24 * 60 * 60)
            let attributes: [FileAttributeKey: Any] = [.modificationDate: cutoff.addingTimeInterval(-100)]
            let old = dir.url(named: "previous.mov")
            try Data([0]).write(to: old)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: old.path)
            InterruptedRecording.mark(old, defaults: defaults)
            try #require(InterruptedRecording.take(defaults: defaults)?.videoURL == old)
            let file = dir.url(named: "take.mov")
            try Data([1]).write(to: file)
            InterruptedRecording.mark(file, defaults: defaults)
            try #require(defaults.string(forKey: InterruptedRecording.key) == file.path)
            try Data([2, 3]).write(to: file, options: .atomic)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: file.path)
            let rejected = InterruptedRecording.take(defaults: defaults) {
                Issue.record("A replacement must not trigger stale-file cleanup")
            }
            #expect(rejected == nil)
            #expect(try Data(contentsOf: file) == Data([2, 3]))
            #expect(FileManager.default.fileExists(atPath: old.path))
            for _ in 0..<2 {
                let relaunched = try #require(UserDefaults(suiteName: suite))
                var pruned = false
                let result = InterruptedRecording.take(defaults: relaunched) {
                    pruned = true
                    ScreenRecorder.removeStaleRecordings(in: dir.url, before: cutoff, defaults: relaunched)
                }
                #expect(result == nil)
                #expect(pruned)
                #expect(!FileManager.default.fileExists(atPath: old.path))
                #expect(try Data(contentsOf: file) == Data([2, 3]))
            }
        }
    }
}
