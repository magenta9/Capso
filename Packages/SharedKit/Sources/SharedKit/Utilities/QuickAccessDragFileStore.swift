// Packages/SharedKit/Sources/SharedKit/Utilities/QuickAccessDragFileStore.swift
import CoreGraphics
import Foundation
import Synchronization

public enum QuickAccessDragFileStoreError: Error, Equatable {
    case encodingFailed
    case storageUnavailable
}

public final class QuickAccessDragFileStore {
    public typealias Encoder = (CGImage) -> Data?

    public static let defaultStaleFileAge: TimeInterval = 24 * 60 * 60

    public let directory: URL
    public let staleFileAge: TimeInterval

    private let fileManager: FileManager
    private let encoder: Encoder?

    private struct CachedFile {
        weak var source: CGImage?
        let output: ScreenshotOutputOptions
        let pixelScale: CGFloat
        let file: SavedScreenshotFile
    }

    private var cachedFiles: [UUID: CachedFile] = [:]

    // Background preparations and clipboard copies use separate stores but share
    // one directory. A replacement must not inherit the previous file's expiry.
    private static let issued = Mutex<[String: [String: SavedScreenshotFile.Version]]>([:])

    public init(
        directory: URL? = nil,
        staleFileAge: TimeInterval = QuickAccessDragFileStore.defaultStaleFileAge,
        fileManager: FileManager = .default,
        encoder: Encoder? = nil
    ) {
        self.directory = directory ?? fileManager.temporaryDirectory
            .appendingPathComponent("com.lifeisgoodlabs.Capso", isDirectory: true)
            .appendingPathComponent("QuickAccessDragFiles", isDirectory: true)
        self.staleFileAge = staleFileAge
        self.fileManager = fileManager
        self.encoder = encoder
    }

    public func fileURL(
        for image: CGImage,
        id: UUID,
        output: ScreenshotOutputOptions = ScreenshotOutputOptions(format: .png, quality: 0.85),
        date: Date = Date(),
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        template: String? = nil,
        pixelScale: CGFloat = 1
    ) throws -> URL {
        let scale = ImagePixelScale.normalized(pixelScale)
        if let cached = cachedFiles[id], cached.source === image, cached.output == output,
           cached.pixelScale == scale, let url = cached.file.currentURL { return url }
        let file = try prepareFile(
            for: image, output: output, date: date, sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle, template: template, pixelScale: pixelScale
        )
        guard let url = file.currentURL else { throw QuickAccessDragFileStoreError.storageUnavailable }
        cachedFiles[id] = CachedFile(source: image, output: output, pixelScale: scale, file: file)
        return url
    }

    /// A background preparation transfers ownership of the file to its caller.
    public func prepareFile(
        for image: CGImage,
        output: ScreenshotOutputOptions,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String?,
        pixelScale: CGFloat
    ) throws -> SavedScreenshotFile {
        try prepareStorage()
        guard let data = encodedData(from: image, output: output, pixelScale: pixelScale) else {
            throw QuickAccessDragFileStoreError.encodingFailed
        }

        let preferredURL = FileNaming.generateFileURL(
            in: directory,
            type: .screenshot,
            format: output.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )

        do {
            let file = try ScreenshotFileDestination(suggested: preferredURL).write(data)
            let directoryKey = directory.resolvingSymlinksInPath().path
            Self.issued.withLock { $0[directoryKey, default: [:]][file.url.lastPathComponent] = file.version }
            return file
        } catch {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }
    }

    @discardableResult
    public func pruneStaleFiles(referenceDate: Date = Date()) throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }

        let preserved = Set(cachedFiles.values.map { $0.file.url.lastPathComponent })
        let cutoff = referenceDate.addingTimeInterval(-staleFileAge)
        let directoryKey = directory.resolvingSymlinksInPath().path
        let issued = Self.issued.withLock { $0[directoryKey] ?? [:] }
        let fileURLs = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )

        var missing = Set(issued.keys)
        var removed: [URL] = []
        for fileURL in fileURLs where Self.prunableExtensions.contains(fileURL.pathExtension.lowercased()) {
            let name = fileURL.lastPathComponent
            missing.remove(name)
            guard !preserved.contains(name), let file = SavedScreenshotFile(fileURL),
                  file.identity.modificationDate < cutoff,
                  issued[name] == nil || issued[name] == file.version,
                  try file.removeIfCurrent() else { continue }
            missing.insert(name)
            removed.append(fileURL)
        }
        Self.issued.withLock { directories in
            for name in missing where directories[directoryKey]?[name] == issued[name] {
                directories[directoryKey]?[name] = nil
            }
            if directories[directoryKey]?.isEmpty == true { directories[directoryKey] = nil }
        }
        return removed
    }

    public func removeFile(for id: UUID) throws {
        try cachedFiles.removeValue(forKey: id)?.file.removeIfCurrent()
    }

    private static let prunableExtensions: Set<String> = Set(
        ScreenshotOutputFormat.allCases.map { $0.fileFormat.rawValue }
    ).union(["jpg"])

    private func encodedData(from image: CGImage, output: ScreenshotOutputOptions, pixelScale: CGFloat) -> Data? {
        if let encoder {
            return encoder(image)
        }
        return ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        )
    }

    private func prepareStorage() throws {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = try pruneStaleFiles()
        } catch {
            throw QuickAccessDragFileStoreError.storageUnavailable
        }
    }
}
