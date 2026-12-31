import AppKit
import SharedKit
import UniformTypeIdentifiers

/// "Save As…" for screenshots: the user picks the name and folder each time.
@MainActor
enum ScreenshotSavePanel {
    struct Choice {
        let url: URL
        let output: ScreenshotOutputOptions
        let pngOnly: Bool
        private let destination: ScreenshotFileDestination
        private let folderPath: String

        init(url: URL, output: ScreenshotOutputOptions, pngOnly: Bool) {
            self.url = url
            self.output = output
            self.pngOnly = pngOnly
            destination = ScreenshotFileDestination(chosen: url)
            folderPath = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        }

        var suggestedName: String {
            guard pngOnly, url.pathExtension.lowercased() != "png" else { return url.lastPathComponent }
            return url.deletingPathExtension().appendingPathExtension("png").lastPathComponent
        }

        func write(_ image: CGImage, pixelScale: CGFloat) throws -> SavedScreenshotFile {
            if pngOnly, !url.pathExtension.isEmpty, url.pathExtension.lowercased() != "png" {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            func checkFolder() throws {
                guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == folderPath else {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
            try checkFolder()
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality, pixelScale: pixelScale
            ) else { throw CocoaError(.fileWriteUnknown) }
            return try destination.write(data, checkBeforePublishing: checkFolder)
        }
    }

    /// A custom failure handler takes the place of completion on write errors.
    /// Retrying a valid choice can complete synchronously.
    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat = 1,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        presentation: SavePanelPresentation = .live,
        pngOnly: Bool = false,
        retrying choice: Choice? = nil,
        onFailure: ((Error, Choice) -> Void)? = nil,
        completion: @escaping @MainActor (SavedScreenshotFile?) -> Void
    ) {
        // The original destination still guards against new or replaced files.
        // If it refuses the write, ask for a new confirmation with the same options.
        if let choice, let saved = try? choice.write(image, pixelScale: pixelScale) {
            completion(saved)
            return
        }
        let pngOnly = choice?.pngOnly ?? pngOnly
        let output = choice?.output ?? (pngOnly ? ScreenshotOutputOptions(format: .png, quality: 1) : output)
        let fileFormat = output.format.fileFormat
        let panel = NSSavePanel()
        if let choice { panel.directoryURL = choice.url.deletingLastPathComponent() }
        panel.nameFieldStringValue = choice?.suggestedName ?? FileNaming.generateFileName(
            for: .screenshot,
            format: fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )
        let formats = pngOnly ? [.png] : ScreenshotOutputFormat.allCases.filter { $0 == output.format || $0.isAvailable }
        panel.allowedContentTypes = formats.map(\.fileFormat.contentType)
        panel.showsContentTypes = !pngOnly
        panel.currentContentType = fileFormat.contentType
        panel.canCreateDirectories = true

        presentation.present(panel) { url in
            guard let url else {
                completion(nil)
                return
            }
            // A typed extension can differ from the selection. Match the final filename.
            let format = pngOnly ? .png : FileFormat(pathExtension: url.pathExtension).flatMap(ScreenshotOutputFormat.init)
                ?? formats.first { $0.fileFormat.contentType == panel.currentContentType }
                ?? output.format
            let options = ScreenshotOutputOptions(format: format, quality: output.quality)
            let choice = Choice(url: url, output: options, pngOnly: pngOnly)
            do {
                completion(try choice.write(image, pixelScale: pixelScale))
            } catch {
                if let onFailure {
                    onFailure(error, choice)
                } else {
                    NSAlert(error: error).runModal()
                    completion(nil)
                }
            }
        }
    }
}
