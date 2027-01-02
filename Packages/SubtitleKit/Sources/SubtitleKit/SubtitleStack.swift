import CoreGraphics
import Darwin
import Foundation

/// The first frame stays intact. Each subsequent capture contributes only its
/// selected horizontal band, in top-left image coordinates.
public struct SubtitleStack: Sendable {
    public struct Strip: Identifiable, Sendable {
        public let id = UUID()
        public let image: CGImage
    }

    public enum Failure: Error {
        case invalidFrame
        case limitReached
        case renderingFailed
    }

    public let firstFrame: CGImage
    /// Re-exporting the same composition keeps its identity until an edit.
    public private(set) var revisionID = UUID()
    public private(set) var strips: [Strip] = [] {
        didSet { revisionID = UUID() }
    }
    public private(set) var height: Int

    public init(firstFrame: CGImage) {
        self.firstFrame = firstFrame
        self.height = firstFrame.height
    }

    public func crop(frame: CGImage, rows: Range<Int>) throws -> CGImage {
        guard frame.width == firstFrame.width, frame.height == firstFrame.height,
              !rows.isEmpty, rows.lowerBound >= 0, rows.upperBound <= frame.height,
              let crop = frame.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: frame.width, height: rows.count))
        else { throw Failure.invalidFrame }
        return crop
    }

    public var maxHeight: Int {
        guard firstFrame.width > 0 else { return 0 }
        return min(30_000, 64_000_000 / firstFrame.width)
    }

    public func validateCanAppend(cropHeight: Int) throws {
        guard cropHeight > 0 else { throw Failure.invalidFrame }
        // Match the scroll capture height cap and bound the RGBA canvas on wide displays.
        guard height + cropHeight <= maxHeight else {
            throw Failure.limitReached
        }
    }

    public mutating func append(frame: CGImage, rows: Range<Int>) throws {
        let crop = try crop(frame: frame, rows: rows)
        try appendCropped(crop)
    }

    mutating func appendCropped(_ crop: CGImage) throws {
        try validateCanAppend(cropHeight: crop.height)
        let strip = try Self.makeCompactStrip(from: crop, colorSpace: firstFrame.colorSpace)
        try appendPreparedStrip(strip)
    }

    /// Creates a tightly-sized compact copy of `crop` so it does not retain the
    /// full source frame buffer. Safe to run off the main actor.
    nonisolated static func makeCompactStrip(
        from crop: CGImage,
        colorSpace: CGColorSpace?
    ) throws -> Strip {
        let width = crop.width
        let height = crop.height
        let image = try makeBitmap(width: width, height: height, colorSpace: colorSpace, shouldInterpolate: false) {
            $0.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Strip(image: image)
    }

    private static func makeBitmap(
        width: Int, height: Int, colorSpace: CGColorSpace?, shouldInterpolate: Bool,
        draw: (CGContext) -> Void
    ) throws -> CGImage {
        guard width > 0, height > 0 else { throw Failure.invalidFrame }
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        guard let rawBuffer = calloc(height, bytesPerRow) else { throw Failure.renderingFailed }
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let context = CGContext(
            data: rawBuffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: bitmapInfo
        ) else {
            free(rawBuffer)
            throw Failure.renderingFailed
        }
        context.setBlendMode(.copy)
        draw(context)

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rawBuffer,
            size: byteCount,
            releaseData: { _, data, _ in
                free(UnsafeMutableRawPointer(mutating: data))
            }
        ) else {
            free(rawBuffer)
            throw Failure.renderingFailed
        }
        // `provider` now owns `rawBuffer`; releasing `provider` frees it if `CGImage` fails.
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: shouldInterpolate,
            intent: .defaultIntent
        ) else {
            throw Failure.renderingFailed
        }
        return image
    }

    mutating func appendPreparedStrip(_ strip: Strip) throws {
        guard strip.image.width == firstFrame.width, strip.image.height > 0 else {
            throw Failure.invalidFrame
        }
        try validateCanAppend(cropHeight: strip.image.height)
        strips.append(strip)
        height += strip.image.height
    }

    public mutating func move(id: UUID, by offset: Int) {
        guard let index = strips.firstIndex(where: { $0.id == id }),
              offset >= -index, offset < strips.count - index else { return }
        strips.insert(strips.remove(at: index), at: index + offset)
    }

    public mutating func remove(id: UUID) {
        var removedHeight = 0
        strips.removeAll { strip in
            guard strip.id == id else { return false }
            removedHeight += strip.image.height
            return true
        }
        height -= removedHeight
    }

    public func render() throws -> CGImage {
        guard !strips.isEmpty else { return firstFrame }
        return try Self.makeBitmap(
            width: firstFrame.width, height: height, colorSpace: firstFrame.colorSpace, shouldInterpolate: true
        ) { context in
            var row = firstFrame.height
            context.draw(firstFrame, in: CGRect(x: 0, y: height - row, width: firstFrame.width, height: row))
            for strip in strips {
                let image = strip.image
                if !Self.copyStripPages(image, into: context, at: row) {
                    let y = height - row - image.height
                    context.draw(image, in: CGRect(x: 0, y: y, width: image.width, height: image.height))
                }
                row += image.height
            }
        }
    }

    /// A whole-page copy lets Darwin share the immutable strip's backing pages
    /// with the result until written. Never round into an adjacent strip.
    private static func copyStripPages(_ image: CGImage, into context: CGContext, at row: Int) -> Bool {
        let pageSize = Int(getpagesize())
        let length = context.bytesPerRow * image.height
        guard length.isMultiple(of: pageSize),
              image.bytesPerRow == context.bytesPerRow,
              image.bitsPerComponent == context.bitsPerComponent, image.bitsPerPixel == context.bitsPerPixel,
              image.bitmapInfo == context.bitmapInfo, image.colorSpace == context.colorSpace,
              image.decode == nil, let base = context.data else { return false }

        let destination = UInt(bitPattern: base + row * context.bytesPerRow)
        guard destination.isMultiple(of: UInt(pageSize)),
              let data = image.dataProvider?.data, CFDataGetLength(data) == length,
              let bytes = CFDataGetBytePtr(data) else { return false }
        let source = UInt(bitPattern: bytes)
        guard source.isMultiple(of: UInt(pageSize)) else { return false }
        return withExtendedLifetime(data) {
            vm_copy(mach_task_self_, source, vm_size_t(length), destination) == KERN_SUCCESS
        }
    }
}
