import AVFoundation
import CapsoTestSupport
import Foundation
import os
import SharedKit
import Testing
import VideoToolbox
@testable import RecordingKit

@Suite("Real-time recording backpressure", .serialized)
struct RecordingBackpressureTests {
    private func config(audio: Bool = false) -> RecordingConfig {
        RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: audio,
            captureMicrophone: audio,
            showCursor: true
        )
    }

    private func time(_ index: Int) -> CMTime { CMTime(value: Int64(index), timescale: 30) }

    private func frame(_ index: Int) throws -> CMSampleBuffer {
        try makeNV12VideoSampleBuffer(pts: time(index), duration: time(1))
    }

    private func readFrames(_ url: URL) async throws -> [CMTime] {
        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        return try readTrackPresentationTimestamps(asset: asset, track: video)
    }

    @Test("The encoder receives the requested cadence and hardware preference without changing the profile")
    func encoderSettings() throws {
        for codec in VideoCodec.allCases {
            for fps in [30, 60] {
                let settings = RecordingWriter.videoOutputSettings(
                    width: 5120, height: 2880, fps: fps, codec: codec, hevcSupported: true
                )
                #expect(settings[AVVideoCodecKey] as? AVVideoCodecType == (codec == .h264 ? .h264 : .hevc))
                #expect(settings[AVVideoWidthKey] as? Int == 5120)
                #expect(settings[AVVideoHeightKey] as? Int == 2880)
                let props = try #require(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
                #expect(props[AVVideoExpectedSourceFrameRateKey] as? Int == fps)
                let spec = settings[AVVideoEncoderSpecificationKey] as? [String: Bool]
                #expect(spec?[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String] == true)
            }
        }
    }

    @Test("A short input stall preserves every eligible video PTS across a pause and both audio tracks")
    func temporaryBackpressure() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-stall") { dir in
            let url = dir.url(named: "stall.mov")
            let ready = OSAllocatedUnfairLock(initialState: true)
            let writer = RecordingWriter { input in
                ready.withLock { $0 } && input.isReadyForMoreMediaData
            }
            let timeline = PauseTimeline()
            timeline.pause(at: time(2))
            timeline.resume(at: time(4))
            try writer.setup(outputURL: url, config: config(audio: true), videoWidth: 160, videoHeight: 120, pauseTimeline: timeline)
            writer.activate()
            for i in 0..<8 {
                ready.withLock { $0 = i == 0 || i >= 5 }
                let buffer = try frame(i)
                writer.appendVideo(buffer)
                if i == 1 { writer.appendVideo(buffer) }
                let audio = try makeAudioSampleBuffer(frameCount: 1600, pts: time(i))
                writer.appendSystemAudio(audio)
                writer.appendMicAudio(audio)
            }
            writer.deactivate()
            await writer.finalize()
            #expect(writer.error == nil)
            #expect(try await readFrames(url) == (0..<6).map(time))
            let report = writer.videoWriteReport
            #expect(report.received == 9)
            #expect(report.filtered == 3)
            #expect(report.dropped == 0)
            #expect(report.notReady >= 2)
            #expect(report.written == 6)
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            #expect(try await audioTrackTitles(of: tracks) == ["System Audio", "Microphone"])
            for track in tracks {
                let range = try await track.load(.timeRange)
                #expect(abs(range.duration.seconds - time(6).seconds) < 0.03)
            }
        }
    }

    @Test("Stopping drains a trailing stalled frame even when no later video arrives")
    func trailingBackpressure() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-tail") { dir in
            let url = dir.url(named: "tail.mov")
            let ready = OSAllocatedUnfairLock(initialState: true)
            let writer = RecordingWriter { input in
                ready.withLock { $0 } && input.isReadyForMoreMediaData
            }
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try frame(0))
            ready.withLock { $0 = false }
            writer.appendVideo(try frame(1))
            writer.deactivate()
            writer.appendVideo(try frame(2))
            ready.withLock { $0 = true }
            await writer.finalize()
            #expect(try await readFrames(url) == [time(0), time(1)])
        }
    }

    @Test("An initially stalled frame retries on a static screen, without waiting for stop")
    func firstFrameRetry() async throws {
        try await withTemporaryDirectory(prefix: "capso-static-screen") { dir in
            let url = dir.url(named: "static.mov")
            let ready = OSAllocatedUnfairLock(initialState: false)
            let retried = AsyncSignal()
            let writer = RecordingWriter { input in
                guard ready.withLock({ $0 }), input.isReadyForMoreMediaData else { return false }
                retried.signal()
                return true
            }
            try writer.setup(outputURL: url, config: config(audio: true), videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try frame(0))
            #expect(!writer.hasWrittenFrames)
            let audio = try makeAudioSampleBuffer(frameCount: 1600, pts: .zero)
            writer.appendSystemAudio(audio)
            writer.appendMicAudio(audio)
            ready.withLock { $0 = true }
            try #require(try await retried.wait(timeout: .seconds(2)))
            #expect(writer.videoWriteReport.written == 1)
            await writer.finalize()
            #expect(try await readFrames(url) == [.zero])
            #expect(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count == 2)
        }
    }

    @Test("Cancellation discards queued frames before a different recording starts")
    func resetWithPendingFrames() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-reset") { dir in
            let ready = OSAllocatedUnfairLock(initialState: false)
            let writer = RecordingWriter { input in
                ready.withLock { $0 } && input.isReadyForMoreMediaData
            }
            try writer.setup(outputURL: dir.url(named: "cancelled.mov"), config: config(), videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try frame(50))
            #expect(writer.videoWriteReport.notReady == 1)
            writer.reset()
            #expect(writer.videoWriteReport.received == 0)
            ready.withLock { $0 = true }
            let url = dir.url(named: "next.mov")
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try frame(0))
            await writer.finalize()
            #expect(try await readFrames(url) == [.zero])
            #expect(writer.videoWriteReport.written == 1)
        }
    }

    @Test("Sustained overload retains at most three recent frames, reports once and preserves original PTS")
    func sustainedBackpressure() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-overload") { dir in
            let url = dir.url(named: "overload.mov")
            let ready = OSAllocatedUnfairLock(initialState: true)
            let notifications = OSAllocatedUnfairLock(initialState: 0)
            let writer = RecordingWriter { input in
                ready.withLock { $0 } && input.isReadyForMoreMediaData
            }
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120) { [weak writer] in
                #expect(writer?.videoWriteReport.droppedForBackpressure == 1)
                notifications.withLock { $0 += 1 }
            }
            writer.activate()
            writer.appendVideo(try frame(0))
            ready.withLock { $0 = false }
            for i in 1...30 { writer.appendVideo(try frame(i)) }
            #expect(notifications.withLock { $0 } == 1)
            #expect(writer.videoWriteReport.droppedForBackpressure == 27)
            ready.withLock { $0 = true }
            await writer.finalize()
            #expect(try await readFrames(url) == [0, 28, 29, 30].map(time))
            let report = writer.videoWriteReport
            #expect(report.notReady == 30)
            #expect(report.received == report.written + report.dropped + report.filtered)
            #expect(report.failed == 0)
            #expect(report.longestWrittenInterval == time(28).seconds)
            #expect(notifications.withLock { $0 } == 1)
        }
    }

    @Test("An unready final frame expires, leaving a playable clip and a loss report")
    func stopWhilePermanentlyStalled() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-timeout") { dir in
            let url = dir.url(named: "timeout.mov")
            let ready = OSAllocatedUnfairLock(initialState: true)
            let writer = RecordingWriter { input in
                ready.withLock { $0 } && input.isReadyForMoreMediaData
            }
            try writer.setup(outputURL: url, config: config(), videoWidth: 160, videoHeight: 120)
            writer.activate()
            writer.appendVideo(try frame(0))
            ready.withLock { $0 = false }
            writer.appendVideo(try frame(1))
            let finished = AsyncSignal()
            Task {
                await writer.finalize()
                finished.signal()
            }
            try #require(try await finished.wait(timeout: .seconds(3)))
            #expect(writer.videoWriteReport.droppedForBackpressure == 1)
            #expect(try await readFrames(url) == [time(0)])
        }
    }

    @Test("A blocked video input cannot hold up either audio input")
    func audioMakesProgressIndependently() async throws {
        try await withTemporaryDirectory(prefix: "capso-video-audio") { dir in
            let url = dir.url(named: "concurrent.mov")
            let entered = AsyncSignal(), videoDone = AsyncSignal(), audioDone = AsyncSignal()
            let release = DispatchSemaphore(value: 0)
            let writer = RecordingWriter { input in
                if !entered.isSignaled {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
                return input.isReadyForMoreMediaData
            }
            try writer.setup(outputURL: url, config: config(audio: true), videoWidth: 160, videoHeight: 120)
            writer.activate()
            DispatchQueue.global().async {
                defer { videoDone.signal() }
                do { writer.appendVideo(try frame(0)) } catch { Issue.record(error) }
            }
            try #require(try await entered.wait(timeout: .seconds(2)))
            DispatchQueue.global().async {
                defer { audioDone.signal() }
                do {
                    let audio = try makeAudioSampleBuffer(frameCount: 1600, pts: .zero)
                    writer.appendSystemAudio(audio)
                    writer.appendMicAudio(audio)
                } catch { Issue.record(error) }
            }
            #expect(try await audioDone.wait(timeout: .seconds(2)))
            release.signal()
            try #require(try await videoDone.wait(timeout: .seconds(2)))
            await writer.finalize()
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            #expect(try await audioTrackTitles(of: tracks) == ["System Audio", "Microphone"])
        }
    }
}
