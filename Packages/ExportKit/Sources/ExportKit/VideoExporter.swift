// Packages/ExportKit/Sources/ExportKit/VideoExporter.swift
import EditorKit
import Foundation

/// A temporary stereo mix in source time. Keep it alive while the player is using it.
public final class NormalizedAudioPreview: Sendable {
    public let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("capso-audio-preview-\(UUID().uuidString).m4a")

    private init() {}

    public static func render(source: URL, mix: [AudioTrackMix], gain: Float) async throws -> NormalizedAudioPreview {
        let preview = NormalizedAudioPreview()
        try await SinglePassMP4Pipeline.renderPreviewAudio(source: source, mix: mix, gain: gain, to: preview.url)
        return preview
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

public enum VideoExporter {
    /// Export a source .mov recording to the specified format with quality preset.
    /// Returns the URL of the exported file.
    public static func export(
        source: URL,
        options: ExportOptions,
        progress: (@Sendable (Double) -> Void)? = nil,
        status: (@Sendable (ExportStatus) -> Void)? = nil
    ) async throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
            throw ExportError.exportSessionFailed("Source file not found at: \(source.path(percentEncoded: false))")
        }

        switch options.format {
        case .mp4:
            return try await MP4Exporter.export(
                source: source,
                quality: options.quality,
                codec: options.codec,
                destination: options.destination,
                timeRange: options.timeRange,
                audioMix: options.audioMix,
                normalizeAudio: options.normalizeAudio,
                progress: progress,
                status: status
            )
        case .gif:
            return try await GIFExporter.export(
                source: source,
                quality: options.quality,
                frameRate: options.gifFrameRate,
                destination: options.destination,
                progress: progress,
                status: status
            )
        }
    }
}
