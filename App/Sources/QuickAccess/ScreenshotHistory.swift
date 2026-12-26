import AppKit
import CaptureKit
import SharedKit

/// A filename can be reused by a later export while the first card is still open.
struct SavedScreenshotFile {
    private let url: URL
    private let identity: DeliveryFileIdentity

    init?(_ url: URL?) {
        guard let url, let identity = DeliveryFileIdentity.of(url) else { return nil }
        self.url = url
        self.identity = identity
    }

    var currentURL: URL? { DeliveryFileIdentity.of(url) == identity ? url : nil }
}

@MainActor
final class ScreenshotHistory {
    struct Entry: Identifiable {
        let id: UUID
        let result: CaptureResult
        let thumbnail: CGImage
        let edits: ScreenshotEdits?
        private var file: SavedScreenshotFile?
        var preferredFileURL: URL? {
            get { file?.currentURL }
            set { file = SavedScreenshotFile(newValue) }
        }
        let pasteboard: NSPasteboard
        let dragFileStore: QuickAccessDragFileStore
        /// Changes with the exported image while the capture's id stays fixed.
        let exportID: UUID

        @MainActor
        init(
            id: UUID,
            result: CaptureResult,
            thumbnail: CGImage,
            preferredFileURL: URL? = nil,
            pasteboard: NSPasteboard = .general,
            dragFileStore: QuickAccessDragFileStore = .shared,
            exportID: UUID? = nil,
            edits: ScreenshotEdits? = nil
        ) {
            self.id = id
            self.result = result
            self.thumbnail = thumbnail
            self.file = SavedScreenshotFile(preferredFileURL)
            self.pasteboard = pasteboard
            self.dragFileStore = dragFileStore
            self.exportID = exportID ?? id
            self.edits = edits
        }

        fileprivate var byteCount: Int {
            var bytes = result.image.bytesPerRow * result.image.height + thumbnail.bytesPerRow * thumbnail.height
            if let source = edits?.sourceImage, source !== result.image {
                bytes += source.bytesPerRow * source.height
            }
            return bytes
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var lastClosedID: UUID?
    private(set) var generation: UInt64 = 0
    private let limit: Int
    private let byteLimit: Int

    init(limit: Int = 20, byteLimit: Int = 192 * 1024 * 1024) {
        self.limit = max(0, limit)
        self.byteLimit = max(0, byteLimit)
    }

    subscript(id: UUID) -> Entry? {
        entries.first { $0.id == id }
    }

    func record(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            let index = entries.firstIndex { $0.result.timestamp <= entry.result.timestamp }
            entries.insert(entry, at: index ?? entries.endIndex)
        }

        // Even a single long screenshot can exceed the budget. Keep it if it is the newest.
        var bytes = entries.reduce(0) { $0 + $1.byteCount }
        while entries.count > limit || (entries.count > 1 && bytes > byteLimit) {
            // Retaining the source for undo can push an older edit over budget.
            // Keep that edit in its original position if it fits beside the latest shot.
            var index = entries.count - 1
            if entry.edits != nil, index > 1, entries[index].id == entry.id,
               entries[0].byteCount + entry.byteCount <= byteLimit {
                index -= 1
            }
            let removed = entries.remove(at: index)
            bytes -= removed.byteCount
            if lastClosedID == removed.id { lastClosedID = nil }
        }
    }

    func updatePreferredFileURL(_ url: URL?, for id: UUID, exportID: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.exportID == exportID }) else { return }
        entries[index].preferredFileURL = url
    }

    func markClosed(_ id: UUID) {
        guard self[id] != nil else { return }
        lastClosedID = id
    }

    func markReopened(_ id: UUID) {
        if lastClosedID == id { lastClosedID = nil }
    }

    func clear() {
        generation &+= 1
        entries.removeAll()
        lastClosedID = nil
    }
}
