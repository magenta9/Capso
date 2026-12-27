import CaptureKit
import Foundation
import SharedKit

/// One immutable history export can have several successive cards. Only requests
/// made before completion receive the result, even when it is too large to cache.
@MainActor
final class QuickAccessInitialOutput {
    struct Output: Sendable {
        let png: Data?
    }

    private var file: ScreenshotOutputOptions?
    private var preparesPNG = false
    private var waiters: [UUID: (owner: UUID, receiver: AsyncStream<Output>.Continuation)] = [:]

    func begin(file: ScreenshotOutputOptions?, clipboardPNG: Bool) {
        self.file = file
        preparesPNG = clipboardPNG || file?.format == .png
    }

    /// Subscribe at the moment of the action, before the caller schedules its worker.
    func subscribe(owner: UUID, drag: ScreenshotOutputOptions? = nil) -> (@Sendable () async -> Output?)? {
        guard (drag?.format ?? .png) == .png ? preparesPNG : file == drag else { return nil }
        let id = UUID()
        let (stream, receiver) = AsyncStream<Output>.makeStream(bufferingPolicy: .bufferingNewest(1))
        receiver.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { @MainActor in self?.waiters[id] = nil }
        }
        waiters[id] = (owner, receiver)
        return {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
    }

    func cancel(owner: UUID) {
        for (id, waiter) in waiters where waiter.owner == owner {
            waiters.removeValue(forKey: id)?.receiver.finish()
        }
    }

    func finish(png: Data?) {
        file = nil
        preparesPNG = false
        for waiter in waiters.values {
            waiter.receiver.yield(Output(png: png))
            waiter.receiver.finish()
        }
        waiters.removeAll()
    }
}

/// A single action's candidates. A card-owned drag may lend verified bytes,
/// but its private file must never become a saved or clipboard path.
struct QuickAccessPNGSource: Sendable {
    var prepared: Data?
    var privateDragID: UUID?

    func data(
        for result: CaptureResult, id: UUID, file: SavedScreenshotFile?, store: QuickAccessDragFileStore
    ) -> Data? {
        if let prepared { return prepared }
        if let data = store.savedPNGData(file, for: result.image, id: id, pixelScale: result.pixelScale) {
            return data
        }
        guard let privateDragID else { return nil }
        return store.savedPNGData(nil, for: result.image, id: privateDragID, pixelScale: result.pixelScale)
    }
}
