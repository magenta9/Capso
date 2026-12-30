import AppKit
import ExportKit
import Observation
import RecordingKit
import SharedKit

/// Each card owns one rendered file. Drag, clipboard, upload and Save As can
/// wait for the same encode, even if a later recording has already started.
@MainActor @Observable
final class RecordingCard {
    typealias Render = @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL

    let source: URL
    let format: RecordingKit.RecordingFormat
    let duration: String
    let capturedAt: Date
    let thumbnail: CGImage?
    let fileName: String
    let size: CGSize
    private(set) var progress: Double?
    private(set) var renderedURL: URL?
    private(set) var fileSize: String?
    @ObservationIgnored private let render: Render
    @ObservationIgnored private var task: Task<URL, Error>?
    @ObservationIgnored private var renderID: UUID?
    @ObservationIgnored private var exportFolder: URL?
    @ObservationIgnored private var sharedExternally = false
    @ObservationIgnored var onDelivered: (() -> Void)?
    @ObservationIgnored var automaticCopy: Task<Bool, Never>?

    var label: String { format == .gif ? "GIF" : "MP4" }

    init(source: URL, format: RecordingKit.RecordingFormat, duration: String, size: CGSize,
         thumbnail: CGImage?, capturedAt: Date = Date(), render: @escaping Render) {
        self.source = source
        self.format = format
        self.duration = duration
        self.size = size
        self.thumbnail = thumbnail
        self.capturedAt = capturedAt
        self.render = render
        fileName = FileNaming.generateFileName(for: .recording, format: format == .gif ? .gif : .mp4, date: capturedAt)
    }

    func file() async throws -> URL {
        if let renderedURL, FileManager.default.isReadableFile(atPath: renderedURL.path) { return renderedURL }
        if let task { return try await task.value }
        let id = UUID()
        let folder = Self.directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(fileName)
        renderedURL = nil
        fileSize = nil
        renderID = id
        progress = 0
        let task = Task { [render, weak self] in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await render(destination) { [weak self] value in
                Task { @MainActor in
                    guard let self, self.renderID == id, value.isFinite else { return }
                    self.progress = max(self.progress ?? 0, min(1, value))
                }
            }
        }
        self.task = task
        defer {
            self.task = nil
            progress = nil
            renderID = nil
        }
        do {
            let url = try await task.value
            exportFolder = folder
            renderedURL = url
            fileSize = VideoThumbnail.formattedFileSize(VideoThumbnail.fileSize(at: url))
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @discardableResult
    func save(to destination: URL, replacing: Bool) async throws -> URL {
        let url = try await file()
        let directory = destination.deletingLastPathComponent()
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if replacing {
                try await ExportStaging.write(to: destination) { staged in
                    try fm.copyItem(at: url, to: staged)
                }
                return destination
            } else {
                // Simultaneous saves may have the same timestamp. Never overwrite an earlier recording.
                var target = destination
                var suffix = 2
                while true {
                    do {
                        try fm.copyItem(at: url, to: target)
                        return target
                    } catch CocoaError.fileWriteFileExists {
                        target = directory.appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent) \(suffix)")
                            .appendingPathExtension(destination.pathExtension)
                        suffix += 1
                    }
                }
            }
        }.value
    }

    func copy(to pasteboard: NSPasteboard = .general) async throws {
        let url = try await file()
        guard RecordingClipboard.copy(fileURL: url, pasteboard: pasteboard) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(localized: "Couldn't copy recording")])
        }
        sharedExternally = true
    }

    func didDropFile() {
        sharedExternally = true
    }

    private nonisolated static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("capso-recording-exports", isDirectory: true)
    }

    // A receiving app can still need a dropped/pasted file after the panel closes.
    nonisolated static func pruneOldExports(now: Date = .now) {
        let fm = FileManager.default
        let key = URLResourceKey.contentModificationDateKey
        let folders = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key])) ?? []
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            if let date = try? folder.resourceValues(forKeys: [key]).contentModificationDate,
               now.timeIntervalSince(date) > 48 * 60 * 60 {
                try? fm.removeItem(at: folder)
            }
        }
    }

    deinit {
        if !sharedExternally, let exportFolder {
            try? FileManager.default.removeItem(at: exportFolder)
        }
    }
}
