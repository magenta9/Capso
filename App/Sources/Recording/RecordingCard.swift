import AppKit
import ExportKit
import Observation
import RecordingKit
import SharedKit

/// The copy or move itself decides who won a name collision, including across processes.
nonisolated func writeUniqueRecording<Result>(to destination: URL, write: (URL) throws -> Result) throws -> Result {
    var target = destination
    var suffix = 2
    while true {
        do {
            return try write(target)
        } catch CocoaError.fileWriteFileExists {
            target = destination.deletingLastPathComponent()
                .appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent) \(suffix)")
                .appendingPathExtension(destination.pathExtension)
            suffix += 1
        }
    }
}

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
    var renderedURL: URL? { rendered?.currentURL }
    private(set) var fileSize: String?
    @ObservationIgnored private let render: Render
    let original: DeliveryFileSnapshot?
    private let tracks: [DeliveryFileSnapshot]
    private var rendered: DeliveryFileSnapshot?
    @ObservationIgnored private var task: Task<DeliveryFileSnapshot, Error>?
    @ObservationIgnored private var renderID: UUID?
    @ObservationIgnored private var sharedExternally = false
    @ObservationIgnored var onDelivered: (() -> Void)?
    @ObservationIgnored var automaticCopy: Task<Bool, Never>?

    var label: String { format == .gif ? "GIF" : "MP4" }

    convenience init(source: URL, format: RecordingKit.RecordingFormat, duration: String, size: CGSize,
                     thumbnail: CGImage?, capturedAt: Date = Date(), render: @escaping Render) {
        self.init(source: source, original: DeliveryFileSnapshot(source), format: format, duration: duration,
                  size: size, thumbnail: thumbnail, capturedAt: capturedAt, render: render)
    }

    init(source: URL, original: DeliveryFileSnapshot?, tracks: [DeliveryFileSnapshot] = [],
         format: RecordingKit.RecordingFormat, duration: String,
         size: CGSize, thumbnail: CGImage?, capturedAt: Date = Date(), render: @escaping Render) {
        self.source = source
        self.original = original
        self.tracks = tracks
        self.format = format
        self.duration = duration
        self.size = size
        self.thumbnail = thumbnail
        self.capturedAt = capturedAt
        self.render = render
        fileName = FileNaming.generateFileName(for: .recording, format: format == .gif ? .gif : .mp4, date: capturedAt)
    }

    func file() async throws -> URL {
        try await renderFile().url
    }

    private func renderFile() async throws -> DeliveryFileSnapshot {
        if let rendered, rendered.currentURL != nil { return rendered }
        if let task { return try await task.value }
        guard let original, original.currentURL != nil, tracks.allSatisfy({ $0.currentURL != nil }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let id = UUID()
        let folder = Self.directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(fileName)
        if let rendered { rmdir(rendered.url.deletingLastPathComponent().path) }
        rendered = nil
        fileSize = nil
        renderID = id
        progress = 0
        let task = Task { [render, tracks, weak self] in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = try await render(destination) { [weak self] value in
                Task { @MainActor in
                    guard let self, self.renderID == id, value.isFinite else { return }
                    self.progress = max(self.progress ?? 0, min(1, value))
                }
            }
            guard url == destination, let file = DeliveryFileSnapshot(url), file.identity.fileSize > 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard original.currentURL != nil, tracks.allSatisfy({ $0.currentURL != nil }) else {
                file.removeIfCurrent()
                throw CocoaError(.fileReadNoSuchFile)
            }
            return file
        }
        self.task = task
        defer {
            self.task = nil
            progress = nil
            renderID = nil
        }
        do {
            let file = try await task.value
            rendered = file
            fileSize = VideoThumbnail.formattedFileSize(file.identity.fileSize)
            return file
        } catch {
            rmdir(folder.path)
            throw error
        }
    }

    @discardableResult
    func save(to destination: URL, replacing: Bool) async throws -> URL {
        let receipt = try await saveFile(to: destination, replacing: replacing)
        guard let saved = receipt.currentURL else { throw CocoaError(.fileWriteUnknown) }
        return saved
    }

    func saveFile(to destination: URL, replacing: Bool = false) async throws -> DeliveryFileSnapshot {
        let selected = replacing ? DeliveryFileIdentity.of(destination) : nil
        let file = try await renderFile()
        let directory = destination.deletingLastPathComponent()
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if replacing {
                var written: DeliveryFileIdentity?
                try await ExportStaging.write(to: destination) { staged in
                    written = try file.copy(to: staged).identity
                    guard DeliveryFileIdentity.of(destination) == selected,
                          selected != nil || !fm.fileExists(atPath: destination.path) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                }
                guard let saved = DeliveryFileSnapshot(destination), saved.identity == written else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return saved
            }
            return try writeUniqueRecording(to: destination) { try file.copy(to: $0) }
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

    isolated deinit {
        if !sharedExternally, let rendered {
            rendered.removeIfCurrent()
            rmdir(rendered.url.deletingLastPathComponent().path)
        }
    }
}
