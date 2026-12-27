import AppKit
import SharedKit
import UniformTypeIdentifiers

/// "Save As…" for screenshots. The format choice applies only to this file.
@MainActor
enum ScreenshotSavePanel {
    /// Freeze the source at confirmation. The returned provider runs on the file worker.
    typealias PNGProvider = @Sendable () async -> Data?

    struct Confirmation: Sendable {
        let destination: URL
        let output: ScreenshotOutputOptions
        let allowedFormats: [ScreenshotOutputFormat]
    }

    /// Each accepted panel request has one outcome. Success and cancellation
    /// call completion with the written file or nil. A failed write calls
    /// onFailure with the confirmed choices, or shows a recovery-warning toast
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
        preparePNG: (@MainActor () -> PNGProvider)? = nil,
        onConfirm: (@MainActor (Confirmation) -> Void)? = nil,
        onFailure: (@MainActor (Error, Confirmation) -> Void)? = nil,
        completion: @escaping @MainActor (SavedScreenshotFile?) -> Void
    ) {
        let formats = allowedFormats.filter(\.isAvailable)
        guard let initial = formats.first(where: { $0 == output.format }) ?? formats.first else {
            completion(nil)
            return
        }
        let panel = NSSavePanel()
        // AppKit resets the selected type when an extensionless name is set.
        if let destination { panel.directoryURL = destination.deletingLastPathComponent() }
        panel.nameFieldStringValue = destination?.lastPathComponent ?? FileNaming.generateFileName(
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

        presentation.present(panel) { url in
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
            let confirmation = Confirmation(destination: url, output: options ?? output, allowedFormats: allowedFormats)
            onConfirm?(confirmation)
            let png = options?.format == .png ? preparePNG?() : nil
            Task { @MainActor in
                do {
                    guard let options else { throw CocoaError(.fileWriteInvalidFileName) }
                    let written = try await Task.detached(priority: .userInitiated) {
                        let prepared = await png?()
                        return try encodeAndWrite(
                            image, output: options, pixelScale: pixelScale, to: destination, preparedPNG: prepared
                        )
                    }.value
                    completion(written)
                } catch {
                    if let onFailure {
                        onFailure(error, confirmation)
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
        to destination: ScreenshotFileDestination,
        preparedPNG: Data?
    ) throws -> SavedScreenshotFile {
        guard let data = preparedPNG ?? ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality, pixelScale: pixelScale
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try destination.write(data)
    }
}
