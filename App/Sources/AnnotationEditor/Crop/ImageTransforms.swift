// App/Sources/AnnotationEditor/Crop/ImageTransforms.swift
import Accelerate
import CoreGraphics
import Foundation

/// Core Graphics / Accelerate vImage helpers for the one-click rotate / flip
/// operations in the crop editor. Each returns a newly-allocated CGImage; the
/// input is not modified. Returns nil on allocation failure (extremely rare).
enum ImageTransforms {
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Returns the raw pixel buffer ONLY when the image is guaranteed to be a tightly packed
    /// 8-bit 32bpp bitmap whose visible origin is byte 0 (no custom decode array, no row padding,
    /// and exact byte length == height * width * 4). This mathematically excludes parent-backed
    /// `CGImage.cropping(to:)` sub-images, whose data provider exposes the parent bitmap origin.
    private static func packedRawPixelData(for image: CGImage) -> (cfData: CFData, ptr: UnsafePointer<UInt8>, rowBytes: Int)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              !image.bitmapInfo.contains(.floatComponents),
              image.decode == nil else {
            return nil
        }
        let (packedRowBytes, rowOverflow) = w.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, image.bytesPerRow == packedRowBytes else { return nil }
        let (exactByteCount, totalOverflow) = h.multipliedReportingOverflow(by: packedRowBytes)
        guard !totalOverflow,
              let dataProvider = image.dataProvider,
              let cfData = dataProvider.data,
              CFDataGetLength(cfData) == exactByteCount,
              let srcPtr = CFDataGetBytePtr(cfData) else {
            return nil
        }
        return (cfData, srcPtr, packedRowBytes)
    }

    /// A crop transaction can combine any number of quarter turns and flips.
    /// Its integer matrix maps top-left image coordinates, including the origin.
    static func apply(_ transform: CGAffineTransform, to image: CGImage) -> CGImage? {
        if transform.isIdentity { return image }
        let input = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let output = input.applying(transform)
        guard output.origin == .zero,
              output.size == input.size || output.size == CGSize(width: input.height, height: input.width) else {
            return nil
        }
        let width = Int(output.width)
        let height = Int(output.height)
        if let operation = PackedOperation(transform),
           let packed = packedRawPixelData(for: image),
           let result = operation.apply(to: image, packed: packed, width: width, height: height) {
            return result
        }

        // Draw the visible image, not its provider's parent bitmap. Convert both
        // ends of the mapping between top-left image and bottom-left Quartz axes.
        let rgb = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: rgb ?? deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.translateBy(x: 0, y: output.height)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(transform)
        context.translateBy(x: 0, y: input.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: input)
        return context.makeImage()
    }

    private enum PackedOperation {
        case horizontal, vertical, rotate(UInt8)

        init?(_ transform: CGAffineTransform) {
            switch (transform.a, transform.b, transform.c, transform.d) {
            case (-1, 0, 0, 1): self = .horizontal
            case (1, 0, 0, -1): self = .vertical
            case (0, -1, 1, 0): self = .rotate(UInt8(kRotate90DegreesCounterClockwise))
            case (0, 1, -1, 0): self = .rotate(UInt8(kRotate90DegreesClockwise))
            case (-1, 0, 0, -1): self = .rotate(UInt8(kRotate180DegreesClockwise))
            default: return nil // Diagonal reflections use the single-pass Quartz path.
            }
        }

        func apply(
            to image: CGImage,
            packed: (cfData: CFData, ptr: UnsafePointer<UInt8>, rowBytes: Int),
            width: Int, height: Int
        ) -> CGImage? {
            let rowBytes = width * 4
            var data = Data(count: rowBytes * height)
            let error: vImage_Error = withExtendedLifetime(packed.cfData) {
                data.withUnsafeMutableBytes { bytes in
                    guard let destination = bytes.baseAddress else { return kvImageMemoryAllocationError }
                    var source = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: packed.ptr),
                        height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                        rowBytes: packed.rowBytes
                    )
                    var target = vImage_Buffer(
                        data: destination, height: vImagePixelCount(height), width: vImagePixelCount(width),
                        rowBytes: rowBytes
                    )
                    let flags = vImage_Flags(kvImageNoFlags)
                    switch self {
                    case .horizontal:
                        return vImageHorizontalReflect_ARGB8888(&source, &target, flags)
                    case .vertical:
                        return vImageVerticalReflect_ARGB8888(&source, &target, flags)
                    case let .rotate(angle):
                        var background: [UInt8] = [0, 0, 0, 0]
                        return vImageRotate90_ARGB8888(&source, &target, angle, &background, flags)
                    }
                }
            }
            guard error == kvImageNoError, let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: rowBytes, space: image.colorSpace ?? deviceRGBColorSpace,
                bitmapInfo: image.bitmapInfo, provider: provider, decode: nil,
                shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent
            )
        }
    }
}
