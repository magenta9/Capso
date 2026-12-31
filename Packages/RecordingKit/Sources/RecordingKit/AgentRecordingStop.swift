import Foundation
import os
import struct SharedKit.DeliveryFileIdentity
import struct SharedKit.DeliveryFileSnapshot

/// The movie is still owned by recovery. It must not be read as a finished file.
public struct UnfinishedAgentRecording: Error {
    public let fileURL: URL
    let fileID: DeliveryFileIdentity.ID?

    init(fileURL: URL, fileID: DeliveryFileIdentity.ID? = nil) {
        self.fileURL = fileURL
        self.fileID = fileID
    }
}

extension ScreenRecorder {
    /// Allow both stop phases to time out, then leave room for cursor data and the UI handoff.
    public static let agentHandoffLimit: Duration = AgentRecordingStop.phaseLimit * 2 + .seconds(2)
}

@MainActor
final class AgentRecordingStop {
    static let phaseLimit: Duration = .seconds(5)
    typealias Completion = @Sendable (Bool) -> Void

    enum WriterResult: Sendable { case sealed, unfinished, noFrames }
    typealias WriterCompletion = @Sendable (WriterResult) -> Void

    // A separate latch per operation. A late callback cannot resume the next
    // phase, touch a newer recorder or consume its recovery marker.
    @MainActor private final class Phase<Value: Sendable> {
        var waiter: CheckedContinuation<Value, Never>?

        func resolve(_ value: Value) {
            waiter?.resume(returning: value)
            waiter = nil
        }
    }

    private static func wait<Value: Sendable>(limit: Duration, timeout: Value,
        begin: (@escaping @Sendable (Value) -> Void) -> Void) async -> Value {
        let phase = Phase<Value>()
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            phase.resolve(timeout)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            phase.waiter = continuation
            begin { [weak phase] success in
                Task { @MainActor in phase?.resolve(success) }
            }
        }
    }

    static func finish(_ result: RecordingResult, hasFrames: Bool, limit: Duration = phaseLimit,
                       defaults: UserDefaults = .standard,
                       stopStream: (@escaping Completion) -> Void,
                       finishWriter: (@escaping WriterCompletion) -> Void) async throws -> RecordingResult {
        let timing = OSSignposter(subsystem: "com.awesomemacapps.capso", category: "AgentRecording")
        timing.emitEvent("Stop requested")
        let stopped = await wait(limit: limit, timeout: false, begin: stopStream)
        timing.emitEvent("Stream stopped")
        guard hasFrames else { throw RecordingError.noFramesCaptured }

        let written = await wait(limit: limit, timeout: WriterResult.unfinished, begin: finishWriter)
        guard written != .noFrames else {
            InterruptedRecording.clear(for: result.fileURL, defaults: defaults)
            throw RecordingError.noFramesCaptured
        }
        // Even a timed-out writer may have left playable movie fragments.
        InterruptedRecording.awaitHistoryInsert(for: result.fileURL, sealed: written == .sealed, defaults: defaults)
        guard written == .sealed, let sealed = DeliveryFileSnapshot(result.fileURL),
              sealed.identity.id == result.sourceFile?.identity.id else {
            throw UnfinishedAgentRecording(fileURL: result.fileURL, fileID: result.sourceFile?.identity.id)
        }
        timing.emitEvent("File finalized")
        var movie = result
        movie.sourceFile = sealed
        movie.stopInterrupted = !stopped
        return movie
    }
}
