import Darwin
import Foundation

/// The movie keeps growing until finishWriting. Pin the inode from the successful
/// start so a path replacement cannot become the output of this recording.
public final class RecordingOutputFile: Sendable {
    public let url: URL
    public let initialIdentity: DeliveryFileIdentity
    private let descriptor: Int32

    public init?(_ url: URL) {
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

    /// Closing the descriptor releases the claim, including on process termination.
    public func tryLock() -> Bool { flock(descriptor, LOCK_EX | LOCK_NB) == 0 }

    public var id: DeliveryFileIdentity.ID { initialIdentity.id }
    public var isCurrent: Bool { identity != nil }

    /// The descriptor follows the original file even after its path is replaced.
    public var snapshot: DeliveryFileIdentity? { DeliveryFileIdentity.of(fileDescriptor: descriptor) }

    public var identity: DeliveryFileIdentity? {
        guard let current = DeliveryFileIdentity.of(url), current.id == id else { return nil }
        return current
    }
}
