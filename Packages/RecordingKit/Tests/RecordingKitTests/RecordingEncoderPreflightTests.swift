import CapsoTestSupport
import Foundation
import os
import SharedKit
import Testing
@testable import RecordingKit

@Suite("Recording encoder preflight")
@MainActor
struct RecordingEncoderPreflightTests {
    private let size = RecordingVideoDimensions(w: 5120, h: 2880)
    private func config(codec: VideoCodec = .h264, fps: Int = 60) -> RecordingConfig {
        RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: fps),
            captureSystemAudio: true, captureMicrophone: true, showCursor: true, codec: codec
        )
    }

    @Test("The final pixel dimensions and requested frame rate are probed off main", arguments: [30, 60])
    func perConfigurationCheck(fps: Int) async throws {
        let checks = OSAllocatedUnfairLock(initialState: [VideoCodec]())
        let selected = try await RecordingEncoderWarning.resolve(
            config: config(fps: fps), dimensions: size,
            supportsHardware: { dimensions, frameRate, codec in
                #expect(!Thread.isMainThread)
                #expect(dimensions.w == 5120 && dimensions.h == 2880)
                #expect(frameRate == fps)
                checks.withLock { $0.append(codec) }
                return true
            },
            choose: { _ in
                Issue.record("A supported recording must start without a warning")
                return .cancel
            }
        )
        #expect(selected == .h264)
        #expect(checks.withLock { $0 } == [.h264])
    }

    @Test("Only an explicit choice may switch the current recording to HEVC")
    func choiceIsExplicit() async throws {
        let request = config()
        for choice in [RecordingEncoderWarning.Choice.recordAnyway, .useHEVC] {
            let selected = try await RecordingEncoderWarning.resolve(
                config: request, dimensions: size,
                supportsHardware: { _, _, codec in
                    #expect(!Thread.isMainThread)
                    return codec == .hevc
                },
                choose: { warning in
                    #expect(warning.codec == .h264)
                    #expect(warning.dimensions == size)
                    #expect(warning.fps == 60)
                    #expect(warning.canUseHEVC)
                    return choice
                }
            )
            #expect(selected == (choice == .recordAnyway ? .h264 : .hevc))
            #expect(request.codec == .h264)
        }
    }

    @Test("No response, cancellation and unsupported alternatives never start a different codec")
    func noImplicitFallback() async throws {
        for codec in VideoCodec.allCases {
            let request = config(codec: codec)
            do {
                _ = try await RecordingEncoderWarning.resolve(
                    config: request, dimensions: size, supportsHardware: { _, _, _ in false }, choose: nil
                )
                Issue.record("Missing consent must not start a recording")
            } catch let warning as RecordingEncoderWarning {
                #expect(warning.codec == codec)
            }
            let selected = try await RecordingEncoderWarning.resolve(
                config: request, dimensions: size, supportsHardware: { _, _, _ in false },
                choose: { _ in .recordAnyway }
            )
            #expect(selected == codec)
            for choice in [RecordingEncoderWarning.Choice.cancel, .useHEVC] {
                do {
                    _ = try await RecordingEncoderWarning.resolve(
                        config: request, dimensions: size,
                        supportsHardware: { _, _, _ in false },
                        choose: { warning in
                            #expect(!warning.canUseHEVC)
                            return choice
                        }
                    )
                    Issue.record("Unexpected automatic codec change")
                } catch let warning as RecordingEncoderWarning {
                    #expect(warning.codec == codec)
                }
            }
        }
    }

    @Test("Cancellation during the requested encoder probe skips the fallback probe")
    func cancelDuringProbe() async throws {
        let entered = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probes = OSAllocatedUnfairLock(initialState: [VideoCodec]())
        let decision = Task {
            try await RecordingEncoderWarning.resolve(
                config: config(), dimensions: size,
                supportsHardware: { _, _, codec in
                    probes.withLock { $0.append(codec) }
                    if codec == .h264 {
                        entered.signal()
                        guard !Thread.isMainThread else {
                            Issue.record("The encoder probe must not block cancellation on the main actor")
                            return false
                        }
                        #expect(release.wait(timeout: .now() + 5) == .success)
                    }
                    return false
                },
                choose: { _ in
                    Issue.record("A cancelled recording must not ask for a codec")
                    return .cancel
                }
            )
        }
        try #require(try await entered.wait(timeout: .seconds(2)))
        decision.cancel()
        release.signal()
        do {
            _ = try await decision.value
            Issue.record("A cancelled request returned a codec")
        } catch is CancellationError {}
        #expect(probes.withLock { $0 } == [.h264])
    }

    @Test("Cancelling while choosing a codec invalidates an otherwise valid response")
    func cancelledChoice() async throws {
        let decision = Task {
            try await RecordingEncoderWarning.resolve(
                config: config(), dimensions: size, supportsHardware: { _, _, codec in codec == .hevc },
                choose: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .useHEVC
                }
            )
        }
        do {
            _ = try await decision.value
            Issue.record("A cancelled recording accepted the sheet response")
        } catch is CancellationError {}
    }
}
