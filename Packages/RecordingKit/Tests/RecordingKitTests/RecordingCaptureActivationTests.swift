import CapsoTestSupport
import Foundation
import SharedKit
import Testing
@testable import RecordingKit

@Suite("Recording capture activation", .serialized)
@MainActor
struct RecordingCaptureActivationTests {
    private struct CaptureError: Error {}

    @MainActor
    private struct PreparedCapture {
        let directory: TemporaryTestDirectory
        let settings: IsolatedUserDefaults
        let recorder = ScreenRecorder()
        let url: URL
        let previous: URL
        var defaults: UserDefaults { settings.defaults }

        init() throws {
            directory = try TemporaryTestDirectory(prefix: "capso-activation")
            settings = try IsolatedUserDefaults()
            url = directory.url(named: "\(UUID().uuidString).mov")
            previous = directory.url(named: "previous.mov")
            try Data([12, 34]).write(to: previous)
            InterruptedRecording.mark(previous, defaults: settings.defaults)
            let config = RecordingConfig(
                target: .window(windowID: 1), profile: .init(format: .mp4, resolution: .original, fps: 30),
                captureSystemAudio: false, captureMicrophone: false, showCursor: true
            )
            recorder.state = .preparing
            recorder.recordingConfig = config
            recorder.outputFileURL = url
            try recorder.writer.setup(outputURL: url, config: config, videoWidth: 160, videoHeight: 120)
        }

        func checkPreparing() throws {
            #expect(recorder.state == .preparing)
            #expect(recorder.writer.output != nil)
            #expect(defaults.string(forKey: InterruptedRecording.key) == previous.path)
            recorder.writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero))
            #expect(!recorder.writer.hasWrittenFrames)
        }

        func checkRollback(keeping replacement: Data? = nil) throws {
            #expect(recorder.state == .idle)
            #expect(recorder.writer.output == nil)
            #expect(recorder.outputFileURL == nil)
            #expect(InterruptedRecording.take(defaults: defaults)?.videoURL == previous)
            #expect(try Data(contentsOf: previous) == Data([12, 34]))
            if let replacement {
                #expect(try Data(contentsOf: url) == replacement)
            } else {
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    @Test("Permission is required before capture and again before accepting samples", arguments: [1, 2])
    func denied(at check: Int) async throws {
        let capture = try PreparedCapture()
        let replacement = Data([10, 20, 30])
        let stopEntered = AsyncSignal(), releaseStop = AsyncSignal()
        defer { releaseStop.signal() }
        var checks = 0, starts = 0, stops = 0
        let operation = Task {
            try await capture.recorder.startPreparedCapture(
                canStartCapture: {
                    checks += 1
                    return checks != check
                },
                start: {
                    starts += 1
                    try capture.checkPreparing()
                },
                stop: {
                    stops += 1
                    stopEntered.signal()
                    try #require(try await releaseStop.wait(timeout: .seconds(5)))
                    throw CaptureError()
                },
                defaults: capture.defaults
            )
        }
        if check == 2 {
            try #require(try await stopEntered.wait(timeout: .seconds(2)))
            try capture.checkPreparing()
            try #require(capture.recorder.state == .preparing)
            let config = try #require(capture.recorder.recordingConfig)
            do {
                try await capture.recorder.startRecording(config: config) { _ in .cancel }
                Issue.record("A second recording started while the first stream was stopping")
            } catch RecordingError.alreadyRecording {}
            try replacement.write(to: capture.url, options: .atomic)
            releaseStop.signal()
        }
        do {
            try await operation.value
            Issue.record("A rejected start activated the writer")
        } catch is CancellationError {}
        #expect(checks == check)
        #expect(starts == check - 1)
        #expect(stops == check - 1)
        try capture.checkRollback(keeping: check == 2 ? replacement : nil)
    }

    enum Failure: CaseIterable, Sendable {
        case cancelledBefore, cancelledDuring, startFailed, replacedBefore, replacedDuring, editedWhileStopping
    }

    @Test("Startup rolls back only the owned movie and stops only a started stream", arguments: Failure.allCases)
    func rollback(_ failure: Failure) async throws {
        let capture = try PreparedCapture()
        let replacement = Data([90, 91, 92])
        if failure == .replacedBefore { try replacement.write(to: capture.url, options: .atomic) }
        let entered = AsyncSignal(), resume = AsyncSignal()
        defer { resume.signal() }
        var starts = 0, stops = 0
        let operation = Task {
            try await capture.recorder.startPreparedCapture(
                canStartCapture: { true },
                start: {
                    starts += 1
                    try capture.checkPreparing()
                    switch failure {
                    case .cancelledDuring, .editedWhileStopping:
                        entered.signal()
                        // The stream can finish starting normally even after its caller cancels.
                        try? await resume.wait()
                    case .startFailed: throw CaptureError()
                    case .replacedDuring: try replacement.write(to: capture.url, options: .atomic)
                    default: break
                    }
                },
                stop: {
                    stops += 1
                    try capture.checkPreparing()
                    if failure == .editedWhileStopping {
                        let file = try FileHandle(forWritingTo: capture.url)
                        defer { try? file.close() }
                        try file.write(contentsOf: replacement)
                    }
                },
                defaults: capture.defaults
            )
        }
        if failure == .cancelledBefore { operation.cancel() }
        if failure == .cancelledDuring || failure == .editedWhileStopping {
            #expect(try await entered.wait(timeout: .seconds(2)))
            operation.cancel()
            resume.signal()
        }
        do {
            try await operation.value
            Issue.record("A failed start activated the writer")
        } catch is CancellationError {
            #expect([.cancelledBefore, .cancelledDuring, .editedWhileStopping].contains(failure))
        } catch is CaptureError {
            #expect(failure == .startFailed)
        } catch RecordingError.writerFailedToStart {
            #expect([.replacedBefore, .replacedDuring].contains(failure))
        }
        let started = ![.cancelledBefore, .replacedBefore].contains(failure)
        #expect(starts == (started ? 1 : 0))
        #expect(stops == (started && failure != .startFailed ? 1 : 0))
        let changed = [.replacedBefore, .replacedDuring, .editedWhileStopping].contains(failure)
        try capture.checkRollback(keeping: changed ? replacement : nil)
    }

    @Test("An approved stream activates the writer and recovery only after the second decision")
    func accepted() async throws {
        let capture = try PreparedCapture()
        var checks = 0, starts = 0
        try await capture.recorder.startPreparedCapture(
            canStartCapture: {
                checks += 1
                #expect(capture.recorder.state == .preparing)
                #expect(capture.defaults.string(forKey: InterruptedRecording.key) == capture.previous.path)
                return true
            },
            start: {
                starts += 1
                #expect(checks == 1)
                try capture.checkPreparing()
            },
            stop: { Issue.record("A successful start must not roll back") },
            defaults: capture.defaults
        )
        #expect(checks == 2)
        #expect(starts == 1)
        #expect(capture.recorder.state == .recording)
        #expect(capture.defaults.string(forKey: InterruptedRecording.key) == capture.url.path)
        capture.recorder.writer.appendVideo(try makeNV12VideoSampleBuffer(pts: .zero))
        let result = try await capture.recorder.stopRecording()
        defer { try? FileManager.default.removeItem(at: result.fileURL) }
        #expect((result.sourceIdentity?.fileSize ?? 0) > 0)
        #expect(capture.defaults.string(forKey: InterruptedRecording.key) == nil)
        #expect(try Data(contentsOf: capture.previous) == Data([12, 34]))
    }
}
