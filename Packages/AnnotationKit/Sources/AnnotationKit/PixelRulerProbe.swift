import Accelerate
import CoreGraphics

/// Measures color runs in the frozen screenshot, in top-left image coordinates.
public final class PixelRulerProbe {
    public enum Axis: CaseIterable, Sendable {
        case horizontal, vertical, automatic
    }

    private static let tolerance: UInt8 = 12
    private static let minimumEdgeContrast: UInt8 = 4
    private let pixels: vImage.PixelBuffer<vImage.Interleaved8x4>

    public init?(image: CGImage) {
        // Decode once to straight RGBA, preserving the screenshot's RGB gamut.
        let sourceSpace = image.colorSpace
        guard let space = sourceSpace?.model == .rgb ? sourceSpace : CGColorSpace(name: CGColorSpace.sRGB),
              var format = vImage_CGImageFormat(
                  bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
              ),
              let pixels = try? vImage.PixelBuffer(
                  cgImage: image, cgImageFormat: &format, pixelFormat: vImage.Interleaved8x4.self
              )
        else { return nil }
        self.pixels = pixels
    }

    /// Returns the outer pixel edges of the run containing the sample. The end
    /// is exclusive, so subtracting the endpoints gives the exact pixel count.
    public func measure(
        at point: CGPoint, axis: Axis, isVisible: (CGRect) -> Bool = { _ in true }
    ) -> (start: CGPoint, end: CGPoint)? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let width = pixels.width, height = pixels.height
        let x = Int(min(max(0, point.x), CGFloat(width - 1)))
        let y = Int(min(max(0, point.y), CGFloat(height - 1)))

        return pixels.withUnsafeVImageBuffer { buffer in
            // Crops can retain a byte stride that isn't a whole number of pixels.
            let rowBytes = buffer.rowBytes
            let bytes = UnsafeRawBufferPointer(start: buffer.data, count: (height - 1) * rowBytes + width * 4)
            var horizontal = axis == .vertical ? nil : scan(
                bytes, base: y * rowBytes, step: 4, position: x, limit: width
            )
            var vertical = axis == .horizontal ? nil : scan(
                bytes, base: x * 4, step: rowBytes, position: y, limit: height
            )
            // Include each sampled contrast pixel, except at an image edge where there is none.
            let image = CGRect(x: 0, y: 0, width: width, height: height)
            func isObscured(_ samples: CGRect) -> Bool {
                !isVisible(samples.intersection(image))
            }
            if let span = horizontal, isObscured(CGRect(x: span.lowerBound - 1, y: y, width: span.count + 2, height: 1)) {
                horizontal = nil
            }
            if let span = vertical, isObscured(CGRect(x: x, y: span.lowerBound - 1, width: 1, height: span.count + 2)) {
                vertical = nil
            }
            if let horizontal, prefersHorizontal(horizontal, over: vertical) {
                return (CGPoint(x: horizontal.lowerBound, y: y), CGPoint(x: horizontal.upperBound, y: y))
            }
            if let vertical {
                return (CGPoint(x: x, y: vertical.lowerBound), CGPoint(x: x, y: vertical.upperBound))
            }
            return nil
        }
    }

    private func prefersHorizontal(_ horizontal: Range<Int>, over vertical: Range<Int>?) -> Bool {
        guard let vertical else { return true }
        let touchesSide = horizontal.lowerBound == 0 || horizontal.upperBound == pixels.width
        let touchesTopOrBottom = vertical.lowerBound == 0 || vertical.upperBound == pixels.height
        if touchesSide != touchesTopOrBottom { return !touchesSide }
        return horizontal.count <= vertical.count
    }

    private func scan(
        _ bytes: UnsafeRawBufferPointer,
        base: Int, step: Int, position: Int, limit: Int
    ) -> Range<Int>? {
        func difference(_ i: Int, _ j: Int) -> UInt8 {
            let a = bytes.loadUnaligned(fromByteOffset: base + i * step, as: SIMD4<UInt8>.self)
            let b = bytes.loadUnaligned(fromByteOffset: base + j * step, as: SIMD4<UInt8>.self)
            if a == b { return 0 }
            return (pointwiseMax(a, b) &- pointwiseMin(a, b)).max()
        }

        var lower = position
        var upper = position + 1
        while lower > 0 && difference(lower - 1, position) <= Self.tolerance { lower -= 1 }
        while upper < limit && difference(upper, position) <= Self.tolerance { upper += 1 }
        // A gradual color drift can exceed the sample tolerance without a distinct edge.
        guard lower > 0 || upper < limit,
              lower == 0 || difference(lower - 1, lower) >= Self.minimumEdgeContrast,
              upper == limit || difference(upper - 1, upper) >= Self.minimumEdgeContrast else { return nil }
        return lower..<upper
    }
}
