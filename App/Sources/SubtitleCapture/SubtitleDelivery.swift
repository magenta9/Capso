import AppKit
import CaptureKit
import SharedKit
import SubtitleKit

struct SubtitleOrigin: Sendable {
    let displayID: CGDirectDisplayID
    var appName: String?
    var appBundleIdentifier: String?
    var selection: CGRect?
    var screenHeight: CGFloat = 0

    func result(_ image: CGImage, capturedAt: Date) -> CaptureResult {
        let rect = selection.map {
            ScrollCaptureGeometry.topLeftCaptureRect(screenLocalSelection: $0, screenHeight: screenHeight)
        } ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        // Use the host's area history category. A composition has its own pixel dimensions.
        return CaptureResult(
            image: image, mode: .area, captureRect: rect, appName: appName,
            appBundleIdentifier: appBundleIdentifier, timestamp: capturedAt, displayID: displayID,
            pixelScale: 1, longCaptureSource: .subtitles
        )
    }
}

/// Snapshot preferences and clipboard ownership at the click, before rendering the long image.
@MainActor
struct SubtitleDelivery {
    private let output: SubtitleCaptureController.Output
    private let showPreview: Bool
    private let playSound: Bool
    private let pasteboard: NSPasteboard
    private let clipboardVersion: Int?
    private let job: Job

    init(
        _ requested: SubtitleCaptureController.Output, origin: SubtitleOrigin,
        settings: AppSettings, pasteboard: NSPasteboard, clipboardDirectory: URL
    ) {
        let output: SubtitleCaptureController.Output = requested == .done && settings.openEditorAfterCapture
            ? .annotate : requested
        let copy = output == .copy || (output == .done && settings.screenshotAutoCopy)
        let save = output == .done && settings.screenshotAutoSave
        let date = Date()
        let folder = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation, date: date)
            : settings.exportLocation
        var style: BeautifySettings?
        if output == .done && settings.autoBeautifyScreenshots {
            style = .saved(settings: settings)
            style?.isEnabled = true
        }
        self.output = output
        self.showPreview = output == .done && (settings.screenshotShowPreview || (!copy && !save))
        self.playSound = requested == .done && settings.playShutterSound
        self.pasteboard = pasteboard
        self.clipboardVersion = copy ? pasteboard.changeCount : nil
        self.job = Job(
            origin: origin, date: date, folder: save ? folder : nil,
            template: settings.screenshotFilenameTemplate, options: settings.screenshotOutputOptions,
            timestamp: output == .done || output == .annotate ? settings.screenshotTimestampOptions : nil,
            style: style, clipboard: copy ? settings.screenshotClipboardContent : nil,
            clipboardFormat: settings.screenshotClipboardFormat, clipboardDirectory: clipboardDirectory
        )
    }

    func deliver(
        _ export: SubtitleSession.Export, to owner: CaptureCoordinator,
        session: SubtitleSession, revision: UUID
    ) async throws {
        let prepared = try await job.prepare(export, session: session, revision: revision)
        var copied = false
        defer {
            if !copied, prepared.savedFile == nil {
                _ = try? prepared.clipboardFile?.removeIfCurrent()
            }
        }
        try session.checkPublication(for: revision)
        if let file = prepared.savedFile, file.currentURL == nil { throw CocoaError(.fileWriteUnknown) }
        if case .png = output, prepared.savedFile == nil { throw CocoaError(.fileWriteUnknown) }
        if let clipboardVersion {
            copied = pasteboard.changeCount == clipboardVersion && prepared.copy(to: pasteboard)
            if !copied {
                let failure = ClipboardFailure()
                // A preview may auto-close before the user has a chance to retry.
                if prepared.savedFile == nil { throw failure }
                owner.showToast(failure.localizedDescription, icon: "clipboard", iconColor: .systemOrange)
            }
        }

        let result = prepared.result
        owner.lastCaptureResult = result
        if playSound { CaptureCoordinator.playShutterSound() }
        if output == .annotate {
            owner.openAnnotationEditor(result)
            return
        }
        let entryID = UUID()
        if showPreview {
            owner.showQuickAccess(
                for: result, entryID: entryID, autoUpload: false,
                preferredFileURL: (prepared.savedFile ?? prepared.clipboardFile)?.currentURL, pasteboard: pasteboard
            )
        }
        owner.historyCoordinator?.saveCapture(result: result, entryID: entryID)
    }

    private struct ClipboardFailure: LocalizedError {
        var errorDescription: String? { String(localized: "The clipboard could not be updated.") }
    }

    private struct Prepared: Sendable {
        var result: CaptureResult
        var savedFile: SavedScreenshotFile?
        var clipboardFile: SavedScreenshotFile?
        var imageData: Data?
        var imageFormat: ScreenshotClipboardFormat

        @MainActor
        func copy(to pasteboard: NSPasteboard) -> Bool {
            let item = NSPasteboardItem()
            if let clipboardFile {
                guard let path = clipboardFile.currentURL?.path, item.setString(path, forType: .string) else { return false }
            } else {
                let type: NSPasteboard.PasteboardType = switch imageFormat {
                case .png: .png
                case .jpeg: .init("public.jpeg")
                case .tiff: .tiff
                }
                guard let imageData, item.setData(imageData, forType: type) else { return false }
            }
            pasteboard.clearContents()
            return pasteboard.writeObjects([item])
        }
    }

    private struct Job: Sendable {
        let origin: SubtitleOrigin
        let date: Date
        let folder: URL?
        let template: String
        let options: ScreenshotOutputOptions
        let timestamp: ScreenshotTimestampOptions?
        let style: BeautifySettings?
        let clipboard: ScreenshotClipboardContent?
        let clipboardFormat: ScreenshotClipboardFormat
        let clipboardDirectory: URL

        nonisolated func prepare(
            _ export: SubtitleSession.Export, session: SubtitleSession, revision: UUID
        ) async throws -> Prepared {
            try session.checkPublication(for: revision)
            var image = export.image
            if let timestamp, timestamp.isEnabled {
                image = ScreenshotTimestampRenderer.render(image: image, date: date, options: timestamp) ?? image
            }
            if let style { image = BeautifyRenderer.render(image: image, settings: style) ?? image }
            var result = Prepared(
                result: origin.result(image, capturedAt: date), savedFile: export.savedFile, imageFormat: clipboardFormat
            )
            let temporary = folder == nil && clipboard == .filePath
            if let directory = folder ?? (temporary ? clipboardDirectory : nil) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if temporary { _ = try? QuickAccessDragFileStore(directory: directory).pruneStaleFiles() }
                let url = FileNaming.generateFileURL(
                    in: directory, type: .screenshot, format: options.format.fileFormat,
                    date: date, sourceAppName: origin.appName, template: template
                )
                guard let data = ImageEncoders.default.encode(image, format: options.format, quality: options.quality)
                else { throw CocoaError(.fileWriteUnknown) }
                let file = try ScreenshotFileDestination(suggested: url).write(data) {
                    try session.checkPublication(for: revision)
                }
                if !temporary { result.savedFile = file }
                if clipboard == .filePath { result.clipboardFile = file }
                if clipboard == .image && options.format == .png && clipboardFormat == .png { result.imageData = data }
            }
            if clipboard == .image, result.imageData == nil {
                result.imageData = switch clipboardFormat {
                case .png: ImageUtilities.pngData(from: image)
                case .jpeg: ImageUtilities.jpegData(from: image)
                case .tiff: ImageUtilities.tiffData(from: image)
                }
            }
            return result
        }
    }
}
