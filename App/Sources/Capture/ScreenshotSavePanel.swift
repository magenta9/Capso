import AppKit
import SharedKit
import UniformTypeIdentifiers

/// "Save As…" for screenshots. The format choice applies only to this file.
@MainActor
enum ScreenshotSavePanel {
    /// Each accepted panel request has one outcome. Success and cancellation
    /// call completion with the written file or nil. A failed write calls
    /// onFailure with the chosen destination, or shows a recovery-warning toast
    /// and completes with nil if no error handler was supplied. Pending panels
    /// suppress new requests.
    static func save(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        allowedFormats: [ScreenshotOutputFormat] = ScreenshotOutputFormat.allCases,
        pixelScale: CGFloat = 1,
        date: Date,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        template: String,
        presentation: SavePanelPresentation = .live,
        retrying destination: URL? = nil,
        onConfirm: (@MainActor () -> Void)? = nil,
        onFailure: (@MainActor (Error, URL) -> Void)? = nil,
        completion: @escaping @MainActor (SavedScreenshotFile?) -> Void
    ) {
        let formats = allowedFormats.filter(\.isAvailable)
        guard let initial = formats.first(where: { $0 == output.format }) ?? formats.first else {
            completion(nil)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FileNaming.generateFileName(
            for: .screenshot,
            format: initial.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )
        panel.allowedContentTypes = formats.map(\.fileFormat.contentType)
        panel.showsContentTypes = formats.count > 1
        panel.currentContentType = initial.fileFormat.contentType
        panel.canCreateDirectories = true

        presentation.present(panel, retrying: destination) { url in
            guard let url else {
                completion(nil)
                return
            }

            // A typed extension wins. Never relabel the bytes or silently change the confirmed path.
            let requested = FileFormat(pathExtension: url.pathExtension)
                ?? formats.first { $0.fileFormat.contentType == panel.currentContentType }?.fileFormat
                ?? initial.fileFormat
            let options = formats.first { $0.fileFormat == requested }.map {
                ScreenshotOutputOptions(format: $0, quality: output.quality)
            }
            let destination = ScreenshotFileDestination(chosen: url)
            onConfirm?()
            Task { @MainActor in
                do {
                    guard let options else { throw CocoaError(.fileWriteInvalidFileName) }
                    let written = try await Task.detached(priority: .userInitiated) {
                        try encodeAndWrite(image, output: options, pixelScale: pixelScale, to: destination)
                    }.value
                    completion(written)
                } catch {
                    if let onFailure {
                        onFailure(error, url)
                    } else {
                        ToastPresenter.shared.show(
                            message: error.localizedDescription,
                            icon: "exclamationmark.triangle.fill",
                            iconColor: .recoveryWarning,
                            surface: .darkHUD,
                            autoDismissAfter: 4.0
                        )
                        completion(nil)
                    }
                }
            }
        }
    }

    nonisolated private static func encodeAndWrite(
        _ image: CGImage,
        output: ScreenshotOutputOptions,
        pixelScale: CGFloat,
        to destination: ScreenshotFileDestination
    ) throws -> SavedScreenshotFile {
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try destination.write(data)
    }
}
