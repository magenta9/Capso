import CapsoTestSupport
import Testing
import Foundation
@testable import RecordingKit

@Suite("ScreenRecorder interruption")
@MainActor
struct ScreenRecorderInterruptionTests {
    private struct StreamStopped: Error {}

    @Test("Stream stop while idle is ignored")
    func streamStopWhileIdleIsIgnored() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }

        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 0)
        #expect(recorder.state == .idle)
    }

    @Test("Stream stop while recording notifies the owner once")
    func streamStopWhileRecordingNotifiesOnce() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .recording

        recorder.handleStreamStopped(error: StreamStopped())
        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 1)
    }

    @Test("Stream stop while paused notifies the owner")
    func streamStopWhilePausedNotifies() {
        let recorder = ScreenRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .paused

        recorder.handleStreamStopped(error: StreamStopped())

        #expect(interruptions == 1)
    }

    @Test("Stopping after an interruption always returns to idle")
    func stopAfterInterruptionResetsToIdle() async {
        let recorder = ScreenRecorder()
        recorder.onStreamInterrupted = { _ in }
        recorder.state = .recording
        recorder.handleStreamStopped(error: StreamStopped())

        do {
            _ = try await recorder.stopRecording()
            Issue.record("Expected stopRecording to throw when nothing was written")
        } catch RecordingError.noFramesCaptured {
            // Expected: no frames were captured before the stream stopped.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(recorder.state == .idle)

        // A fresh recording session can be interrupted (and reported) again.
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }
        recorder.state = .recording
        recorder.handleStreamStopped(error: StreamStopped())
        #expect(interruptions == 1)
    }

    @Test("Stopping with no captured frames removes the temporary output file")
    func stopWithNoFramesDeletesTempFile() async throws {
        try await withTemporaryDirectory(prefix: "capso-empty-stop") { dir in
            let recorder = ScreenRecorder()
            let tempFile = dir.url(named: "empty.mov")
            let config = RecordingConfig(
                target: .window(windowID: 1), profile: .init(format: .mp4, resolution: .original, fps: 30),
                captureSystemAudio: false, captureMicrophone: false, showCursor: true
            )
            try recorder.writer.setup(outputURL: tempFile, config: config, videoWidth: 160, videoHeight: 120)
            #expect(FileManager.default.fileExists(atPath: tempFile.path))

            recorder.state = .recording
            recorder.outputFileURL = tempFile

            do {
                _ = try await recorder.stopRecording()
                Issue.record("Expected stopRecording to throw noFramesCaptured")
            } catch RecordingError.noFramesCaptured {
                // Expected.
            }

            #expect(!FileManager.default.fileExists(atPath: tempFile.path))
            #expect(recorder.outputFileURL == nil)
            #expect(recorder.state == .idle)
        }
    }
}
