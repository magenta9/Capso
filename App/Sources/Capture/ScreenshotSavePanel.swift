import AppKit
import SharedKit

/// "Save As…" for screenshots: the user picks the name and folder each time.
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
        let fileFormat = output.format.fileFormat
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FileNaming.generateFileName(
            for: .screenshot,
            format: fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: template
        )
        panel.allowedContentTypes = [fileFormat.contentType]
        panel.canCreateDirectories = true

        presentation.present(panel, retrying: destination) { url in
            guard let url else {
                completion(nil)
                return
            }

            onConfirm?()
            let destination = ScreenshotFileDestination(chosen: url)
            Task { @MainActor in
                do {
                    let written = try await Task.detached(priority: .userInitiated) {
                        try encodeAndWrite(image, output: output, pixelScale: pixelScale, to: destination)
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
