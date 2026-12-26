// App/Sources/AnnotationEditor/Crop/ImageTransforms.swift
import Accelerate
import CoreGraphics
import CoreImage
import Foundation

/// Crop previews, undo and redo all use the same top-left pixel coordinates.
enum ImageTransforms {
    static func apply(_ transform: CGAffineTransform, to image: CGImage) -> CGImage? {
        if transform.isIdentity { return image }
        let input = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let output = input.applying(transform)
        guard let operation = Operation(transform), output.origin == .zero else { return nil }
        // A file-backed provider can become unreadable after opening. vImage
        // can still report success with blank pixels in that case.
        guard image.dataProvider?.data != nil else { return nil }

        guard image.bitsPerPixel.isMultiple(of: 8), image.decode == nil, let space = image.colorSpace else {
            return draw(image, from: input, to: output, transform: transform)
        }
        return autoreleasepool {
            // Even a tightly packed provider can omit an attached mask. Materialize
            // the visible image in its own format, without changing gamut or alpha.
            guard let format = vImage_CGImageFormat(cgImage: image),
                  var source = try? vImage_Buffer(cgImage: image, format: format) else { return nil }
            defer { source.free() }

            let width = Int(output.width)
            let height = Int(output.height)
            let pixelBytes = image.bitsPerPixel / 8
            let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: pixelBytes)
            let (count, totalOverflow) = height.multipliedReportingOverflow(by: rowBytes)
            guard !rowOverflow, !totalOverflow, let data = NSMutableData(length: count) else { return nil }
            if !canRepresentAlpha(of: image, in: data.mutableBytes) {
                guard space.model == .rgb else { return nil }
                return draw(image, from: input, to: output, transform: transform)
            }

            var target = vImage_Buffer(
                data: data.mutableBytes, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes
            )
            if pixelBytes == 4 || pixelBytes == 8 {
                guard operation.apply(from: &source, to: &target, is64Bit: pixelBytes == 8) else { return nil }
            } else {
                copyPixels(from: source, to: target, pixelBytes: pixelBytes, transform: transform)
            }
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            guard let result = CGImage(
                width: width, height: height, bitsPerComponent: image.bitsPerComponent, bitsPerPixel: image.bitsPerPixel,
                bytesPerRow: rowBytes, space: space, bitmapInfo: image.bitmapInfo, provider: provider, decode: nil,
                shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent
            ) else { return nil }
            if image.contentHeadroom != result.contentHeadroom {
                return CGImageCreateCopyWithContentHeadroom(image.contentHeadroom, result)
            }
            return result
        }
    }

    // An opaque layout can still have a separate mask. Core Image recognizes
    // opaque RGB. For other models, check alpha in the unused output storage.
    private static func canRepresentAlpha(of image: CGImage, in scratch: UnsafeMutableRawPointer) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: break
        default: return true
        }
        if image.colorSpace?.model == .rgb { return CIImage(cgImage: image).isOpaque }
        guard let alpha = CGContext(
            data: scratch, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return false }
        alpha.setBlendMode(.copy)
        alpha.interpolationQuality = .none
        alpha.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let values = UnsafeRawBufferPointer(start: scratch, count: image.width * image.height)
        return values.allSatisfy { $0 == 255 }
    }

    // For other pixel sizes (e.g. 48-bit RGB), map the first pixel center
    // and walk the two integer axes in bytes without resampling.
    private static func copyPixels(
        from source: vImage_Buffer, to target: vImage_Buffer, pixelBytes: Int, transform: CGAffineTransform
    ) {
        let first = CGPoint(x: 0.5, y: 0.5).applying(transform)
        let origin = target.data + Int(first.y) * target.rowBytes + Int(first.x) * pixelBytes
        let dx = Int(transform.a) * pixelBytes + Int(transform.b) * target.rowBytes
        let dy = Int(transform.c) * pixelBytes + Int(transform.d) * target.rowBytes
        for y in 0..<Int(source.height) {
            let row = source.data + y * source.rowBytes
            let start = origin + y * dy
            for x in 0..<Int(source.width) {
                memcpy(start + x * dx, row + x * pixelBytes, pixelBytes)
            }
        }
    }

    private enum Operation {
        case horizontal, vertical, rotate(UInt8, reverseRows: Bool = false)

        init?(_ transform: CGAffineTransform) {
            switch (transform.a, transform.b, transform.c, transform.d) {
            case (-1, 0, 0, 1): self = .horizontal
            case (1, 0, 0, -1): self = .vertical
            case (0, -1, 1, 0): self = .rotate(UInt8(kRotate90DegreesCounterClockwise))
            case (0, 1, -1, 0): self = .rotate(UInt8(kRotate90DegreesClockwise))
            case (-1, 0, 0, -1): self = .rotate(UInt8(kRotate180DegreesClockwise))
            case (0, 1, 1, 0): self = .rotate(UInt8(kRotate90DegreesCounterClockwise), reverseRows: true)
            case (0, -1, -1, 0): self = .rotate(UInt8(kRotate90DegreesClockwise), reverseRows: true)
            default: return nil
            }
        }

        // These operations only move whole pixels. The 16U functions also preserve half-float bit patterns.
        func apply(from source: inout vImage_Buffer, to target: inout vImage_Buffer, is64Bit: Bool) -> Bool {
            let flags = vImage_Flags(kvImageNoFlags)
            switch self {
            case .horizontal:
                let error = is64Bit ? vImageHorizontalReflect_ARGB16U(&source, &target, flags)
                                    : vImageHorizontalReflect_ARGB8888(&source, &target, flags)
                return error == kvImageNoError
            case .vertical:
                let error = is64Bit ? vImageVerticalReflect_ARGB16U(&source, &target, flags)
                                    : vImageVerticalReflect_ARGB8888(&source, &target, flags)
                return error == kvImageNoError
            case let .rotate(angle, reverseRows):
                let error = is64Bit ? vImageRotate90_ARGB16U(&source, &target, angle, [0, 0, 0, 0], flags)
                                    : vImageRotate90_ARGB8888(&source, &target, angle, [0, 0, 0, 0], flags)
                guard error == kvImageNoError else { return false }
                if reverseRows { flipRows(in: target, scratch: source.data) }
                return true
            }
        }

        // A diagonal reflection is a quarter turn followed by a vertical flip.
        // Reuse the finished source buffer for a single row of scratch space.
        private func flipRows(in buffer: vImage_Buffer, scratch: UnsafeMutableRawPointer) {
            let row = buffer.rowBytes
            let height = Int(buffer.height)
            for y in 0..<(height / 2) {
                let upper = buffer.data + y * row
                let lower = buffer.data + (height - y - 1) * row
                memcpy(scratch, upper, row)
                memcpy(upper, lower, row)
                memcpy(lower, scratch, row)
            }
        }
    }

    // Let Quartz interpret sub-byte pixels, masks and custom decode arrays.
    private static func draw(
        _ image: CGImage, from input: CGRect, to output: CGRect, transform: CGAffineTransform
    ) -> CGImage? {
        let space = image.colorSpace?.baseColorSpace ?? image.colorSpace
        let rgb = space.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        // Baking a custom decode into an extended-range bitmap changes its SDR rendering.
        guard image.decode == nil || !CGColorSpaceUsesExtendedRange(rgb) else { return nil }
        let bits = max(8, image.bitsPerComponent)
        var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        if bits == 16 { info.insert(.byteOrder16Little) }
        if bits == 32 { info.insert(.byteOrder32Little) }
        if image.bitmapInfo.contains(.floatComponents) { info.insert(.floatComponents) }
        guard let context = CGContext(
            data: nil, width: Int(output.width), height: Int(output.height), bitsPerComponent: bits, bytesPerRow: 0,
            space: rgb, bitmapInfo: info.rawValue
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
}
