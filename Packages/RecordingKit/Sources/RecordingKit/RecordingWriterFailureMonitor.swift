import AVFoundation
import Foundation
import struct SharedKit.DeliveryFileIdentity

/// A failed writer may never see another video (or audio) sample. Observe its
/// lifetime directly, independently of the recoverable backpressure warning.
final class RecordingWriterFailureMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let output: RecordingOutputFile?
    private var failure: (error: Error, snapshot: DeliveryFileIdentity?)?
    private var observation: NSKeyValueObservation?
    private let onFailure: @Sendable (Error) -> Void

    var error: Error? { lock.withLock { failure?.error } }
    var snapshot: DeliveryFileIdentity? { lock.withLock { failure?.snapshot } }

    init(
        writer: AVAssetWriter, output: RecordingOutputFile? = nil, onFailure: @escaping @Sendable (Error) -> Void
    ) {
        self.output = output
        self.onFailure = onFailure
        observation = writer.observe(\.status, options: [.initial, .new]) { [weak self] writer, _ in
            guard writer.status == .failed else { return }
            self?.record(writer.error ?? CocoaError(.fileWriteUnknown))
        }
    }

    func record(_ error: Error) {
        let first = lock.withLock {
            guard failure == nil else { return false }
            // Read the pinned descriptor before notifying the main actor. Stopping
            // the stream can suspend long enough for another process to edit the file.
            failure = (error, output?.snapshot)
            return true
        }
        if first { onFailure(error) }
    }
}
