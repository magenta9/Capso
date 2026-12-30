import AppKit
import SharedKit
import struct SubtitleKit.ScreenshotFileDestination

/// Saves with a generated name. Only an explicit user choice may replace a file.
@MainActor
enum ScreenshotExport {
    @discardableResult
    static func save(
        _ image: CGImage, using settings: AppSettings,
        sourceAppName: String?, sourceWindowTitle: String?, date: Date, pixelScale: CGFloat,
        onFailure: ((Error) -> Void)? = nil
    ) -> URL? {
        let output = settings.screenshotOutputOptions
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        ) else {
            onFailure?(CocoaError(.fileWriteUnknown))
            return nil
        }
        let directory = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation)
            : settings.exportLocation
        let url = FileNaming.generateFileURL(
            in: directory, type: .screenshot, format: output.format.fileFormat, date: date,
            sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle,
            template: settings.screenshotFilenameTemplate
        )
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try ScreenshotFileDestination(suggested: url).write(data).currentURL
        } catch {
            onFailure?(error)
            return nil
        }
    }
}
