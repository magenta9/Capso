import Darwin
import Foundation
import struct SharedKit.DeliveryFileIdentity

/// The movie keeps growing until finishWriting. Pin the inode from the successful
/// start so a path replacement cannot become the output of this recording.
final class RecordingOutputFile: Sendable {
    let url: URL
    let initialIdentity: DeliveryFileIdentity
    private let descriptor: Int32

    init?(_ url: URL) {
        guard let id = DeliveryFileIdentity.of(url)?.id else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        guard let opened = DeliveryFileIdentity.of(fileDescriptor: descriptor), opened.id == id,
              DeliveryFileIdentity.of(url)?.id == id else {
            close(descriptor)
            return nil
        }
        self.url = url
        self.initialIdentity = opened
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    var id: DeliveryFileIdentity.ID { initialIdentity.id }
    var isCurrent: Bool { identity != nil }

    /// The descriptor follows the original file even after its path is replaced.
    var snapshot: DeliveryFileIdentity? { DeliveryFileIdentity.of(fileDescriptor: descriptor) }

    var identity: DeliveryFileIdentity? {
        guard let current = DeliveryFileIdentity.of(url), current.id == id else { return nil }
        return current
    }
}
