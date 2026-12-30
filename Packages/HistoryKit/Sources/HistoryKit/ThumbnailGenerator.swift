// Packages/HistoryKit/Sources/HistoryKit/ThumbnailGenerator.swift
import AppKit
import CoreGraphics

/// Generates JPEG thumbnails from full-resolution CGImages.
public enum ThumbnailGenerator {
    /// Target thumbnail width in pixels (2× for Retina).
    private static let thumbnailWidth = 640

    /// Generate a JPEG thumbnail from a full-resolution image.
    /// Returns nil if the image cannot be resized or encoded.
    public static func generateThumbnail(from image: CGImage, quality: Double = 0.7) -> Data? {
        // A stitched capture may be thousands of times taller than it is wide.
        let scale = min(Double(thumbnailWidth) / Double(image.width), 1280 / Double(image.height), 1)
        let thumbWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let thumbHeight = max(1, Int((Double(image.height) * scale).rounded()))

        guard let context = CGContext(
            data: nil,
            width: thumbWidth,
            height: thumbHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))

        guard let thumbImage = context.makeImage() else { return nil }

        let rep = NSBitmapImageRep(cgImage: thumbImage)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
