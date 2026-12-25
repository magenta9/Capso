import Foundation
import SharedKit

public enum DirectRecordingExportFormat: String, Sendable {
    case mp4
    case gif
}

public struct DirectRecordingExportOptions: Sendable {
    public let format: DirectRecordingExportFormat
    public let quality: ExportQuality
    public let codec: VideoCodec
    public let destination: URL

    public init(
        format: DirectRecordingExportFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec = .h264,
        destination: URL
    ) {
        self.format = format
        self.quality = quality
        self.codec = codec
        self.destination = destination
    }
}

public enum DirectRecordingExportError: Error, Sendable, Equatable {
    case sourceFileNotFound
    case exportSessionFailed(String)
    case frameExtractionFailed
    case gifCreationFailed
    case cancelled
}

public enum DirectRecordingExporter {
    public static func export(
        source: URL,
        options: DirectRecordingExportOptions,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw DirectRecordingExportError.sourceFileNotFound
        }
        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        switch options.format {
        case .mp4:
            return try await DirectMP4Exporter.export(
                source: source,
                quality: options.quality,
                codec: options.codec,
                destination: options.destination,
                progress: progress
            )
        case .gif:
            return try await DirectGIFExporter.export(
                source: source,
                quality: options.quality,
                destination: options.destination,
                progress: progress
            )
        }
    }
}
