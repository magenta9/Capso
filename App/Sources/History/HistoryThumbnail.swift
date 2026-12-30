import AppKit
import HistoryKit
import ImageIO

/// The same on-disk path can change after an edit, even when the JPEG size is unchanged.
struct HistoryThumbnail: Equatable {
    let id: UUID
    let revision: Int
    let sourceRevision: UUID?
    let fileSize: Int64

    @MainActor
    init(_ entry: HistoryEntry, coordinator: HistoryCoordinator) {
        id = entry.id
        revision = coordinator.imageRevision(for: entry.id)
        sourceRevision = entry.sourceRevision
        fileSize = entry.fileSize
    }

    @MainActor
    static func load(_ entry: HistoryEntry, coordinator: HistoryCoordinator) async -> NSImage? {
        guard let url = coordinator.thumbnailURL(for: entry) else { return nil }
        let key = HistoryThumbnail(entry, coordinator: coordinator)
        let load = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 640
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let image = await withTaskCancellationHandler { await load.value } onCancel: { load.cancel() }
        guard !Task.isCancelled, let image, coordinator.imageRevision(for: entry.id) == key.revision else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
