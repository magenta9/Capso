// Packages/SharedKit/Sources/SharedKit/Utilities/FrostedBackdropRenderer.swift
import Accelerate
import CoreGraphics
import Foundation

/// High-throughput CPU SIMD (`CoreGraphics` + `vImage`) renderer for frosted / liquid-glass
/// blurred backdrops. Downsamples directly via CoreGraphics's vectorized `.high` resampler
/// (avoiding full-resolution Metal texture upload and `CGDataProviderCopyData` copies),
/// applies saturation and contrast followed by three box blurs, and scales the result
/// with `vImageScale_ARGB8888`.
public enum FrostedBackdropRenderer {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private struct WorkingBuffer {
        let data: UnsafeMutableRawPointer
        let width: Int
        let height: Int
        let bytesPerRow: Int
    }

    /// For a reduced frame, pass the original blur radius and the unrounded
    /// scaled size to preserve the full-resolution color sampling grid.
    public static func render(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat,
        fullResolutionBlurRadius: CGFloat? = nil
    ) -> CGImage? {
        let colorSpace = resolvedColorSpace(for: image)
        guard let working = makeBlurredWorkingBuffer(
            from: image,
            colorSpace: colorSpace,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius,
            fullResolutionBlurRadius: fullResolutionBlurRadius,
            matchWorkSize: false
        ) else {
            return nil
        }

        let targetW = max(1, Int(targetSize.width.rounded()))
        let targetH = max(1, Int(targetSize.height.rounded()))
        if working.width == targetW && working.height == targetH {
            return makeCGImageTakingOwnership(
                data: working.data,
                width: working.width,
                height: working.height,
                bytesPerRow: working.bytesPerRow,
                colorSpace: colorSpace
            )
        }

        defer { working.data.deallocate() }
        return scaleBufferToCGImage(
            working.data,
            srcWidth: working.width,
            srcHeight: working.height,
            srcBytesPerRow: working.bytesPerRow,
            dstWidth: targetW,
            dstHeight: targetH,
            colorSpace: colorSpace
        )
    }

    /// Renders the frosted backdrop at the downsampled working resolution
    /// (up to 4× smaller per axis). Pass the corresponding blur radii for
    /// the target and the original frame when rendering a reduced image.
    /// Callers drawing directly into a target `CGContext` can let Core Graphics
    /// upscale in a single draw pass instead of materializing a full-resolution
    /// intermediate `CGImage`. Pass the compositing color space to apply
    /// saturation and contrast in that space when sampling a raw source.
    public static func renderWorkingImage(
        from image: CGImage,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat,
        workingColorSpace: CGColorSpace? = nil,
        fullResolutionBlurRadius: CGFloat = 120
    ) -> CGImage? {
        let colorSpace = workingColorSpace ?? resolvedColorSpace(for: image)
        guard let working = makeBlurredWorkingBuffer(
            from: image,
            colorSpace: colorSpace,
            targetSize: targetSize,
            overshoot: overshoot,
            saturation: saturation,
            contrast: contrast,
            blurRadius: blurRadius,
            fullResolutionBlurRadius: fullResolutionBlurRadius,
            matchWorkSize: true
        ) else {
            return nil
        }

        return makeCGImageTakingOwnership(
            data: working.data,
            width: working.width,
            height: working.height,
            bytesPerRow: working.bytesPerRow,
            colorSpace: colorSpace
        )
    }

    private static func scaleBufferToCGImage(
        _ srcPtr: UnsafeMutableRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int,
        dstWidth: Int,
        dstHeight: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let outBytesPerRow = alignedBytesPerRow(width: dstWidth)
        let outByteCount = outBytesPerRow * dstHeight
        let outPtr = UnsafeMutableRawPointer.allocate(byteCount: outByteCount, alignment: 64)

        var srcBuf = vImage_Buffer(
            data: srcPtr,
            height: vImagePixelCount(srcHeight),
            width: vImagePixelCount(srcWidth),
            rowBytes: srcBytesPerRow
        )
        var dstBuf = vImage_Buffer(
            data: outPtr,
            height: vImagePixelCount(dstHeight),
            width: vImagePixelCount(dstWidth),
            rowBytes: outBytesPerRow
        )

        let err = vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
        guard err == kvImageNoError else {
            outPtr.deallocate()
            return nil
        }

        return makeCGImageTakingOwnership(
            data: outPtr,
            width: dstWidth,
            height: dstHeight,
            bytesPerRow: outBytesPerRow,
            colorSpace: colorSpace
        )
    }

    private static func resolvedColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return sRGBColorSpace
    }

    @inline(__always)
    private static func alignedBytesPerRow(width: Int) -> Int {
        ((width * 4) + 63) & ~63
    }

    struct Sampling {
        let workWidth: Int
        let workHeight: Int
        let width: Int
        let height: Int
        let sigma: CGFloat
        let isReduced: Bool
        let spacing: CGSize
        let boxRadius: CGSize

        init(targetSize: CGSize, blurRadius: CGFloat, fullResolutionBlurRadius: CGFloat?) {
            // Evaluate the original renderer's reductions in full-resolution coordinates.
            // Saturation clips channels, so halving the input grid when the *output*
            // crosses a blur threshold would change colors even after a heavy blur.
            // Multiplying the frame and radius by the same scale can still turn
            // 320 into 319.99999999999994. Restore integer pixels before branching.
            func snap(_ value: CGFloat) -> CGFloat {
                let nearest = value.rounded()
                return abs(value - nearest) <= 2 * value.ulp ? nearest : value
            }
            let radius = blurRadius > 0 ? max(blurRadius, fullResolutionBlurRadius ?? blurRadius) : 0
            let scale = blurRadius > 0 ? blurRadius / radius : 1
            let frameWidth = snap(targetSize.width / scale)
            let frameHeight = snap(targetSize.height / scale)
            let canDownsample = fullResolutionBlurRadius == nil || blurRadius > 0
            let downsample: CGFloat = canDownsample && max(frameWidth, frameHeight) >= 320 ? 4 : 1
            func pixels(_ value: CGFloat) -> Int { max(1, Int(ceil(snap(value)))) }
            workWidth = pixels(min(targetSize.width, frameWidth / downsample))
            workHeight = pixels(min(targetSize.height, frameHeight / downsample))
            isReduced = scale < 1

            let studio = fullResolutionBlurRadius != nil && radius > 0
            let step: CGFloat
            if studio {
                // Keep at least four samples per blur radius where possible.
                // A narrower crop must not halve the samples on the other axis.
                step = min(16, max(1, floor(radius / 4)))
                func interval(_ side: CGFloat) -> CGFloat { min(step, max(1, side / 16)) }
                spacing = CGSize(width: interval(frameWidth), height: interval(frameHeight))
            } else {
                let workSigma = radius / downsample
                let shortSide = ceil(min(frameWidth, frameHeight) / downsample)
                if workSigma >= 8 && shortSide >= 64 {
                    step = downsample * min(4, floor(workSigma / 4))
                } else if workSigma >= 6 && shortSide >= 32 {
                    step = downsample * 2
                } else {
                    step = downsample
                }
                spacing = CGSize(width: step, height: step)
            }

            let nativeWidth = frameWidth / spacing.width
            let nativeHeight = frameHeight / spacing.height
            var colorScale: CGFloat = 1
            if studio {
                // Fit each color buffer in 4 MiB. When a new 64-byte row block
                // would cost several rows, also try keeping the previous stride.
                let maxBytes = 4 * 1024 * 1024
                let maxPixels = CGFloat(maxBytes / 4)
                let fit = min(1, sqrt(maxPixels / (nativeWidth * nativeHeight)), maxPixels / nativeWidth)
                let stride = alignedBytesPerRow(width: pixels(nativeWidth * fit))
                let narrower = max(64, stride - 64)
                let fitWidth = min(CGFloat(narrower / 4) / nativeWidth, CGFloat(maxBytes / narrower) / nativeHeight)
                colorScale = min(fit, max(fitWidth, CGFloat(maxBytes / stride) / nativeHeight))
            }
            width = pixels(nativeWidth * colorScale)
            height = pixels(nativeHeight * colorScale)
            sigma = radius / step
            // Preserve the blur's physical reach even when the two axes use
            // different sample spacing or the memory budget shrinks the grid.
            let standardRadius = CGFloat(gaussianBoxKernelWidth(sigma: sigma) / 2)
            func halfWidth(spacing: CGFloat) -> CGFloat {
                let gridSigma = radius * colorScale / spacing
                let variance = gridSigma * gridSigma
                // Three passes of [r, 1, r] normalized to unit sum have variance 6r / (1 + 2r).
                if studio && variance < 2 { return variance / (6 - 2 * variance) }
                return standardRadius * step * colorScale / spacing
            }
            boxRadius = CGSize(width: halfWidth(spacing: spacing.width), height: halfWidth(spacing: spacing.height))
        }
    }

    private static func makeBlurredWorkingBuffer(
        from image: CGImage,
        colorSpace: CGColorSpace,
        targetSize: CGSize,
        overshoot: CGFloat,
        saturation: CGFloat,
        contrast: CGFloat,
        blurRadius: CGFloat,
        fullResolutionBlurRadius: CGFloat?,
        matchWorkSize: Bool
    ) -> WorkingBuffer? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard !Task.isCancelled, srcW > 0, srcH > 0, targetSize.width > 0, targetSize.height > 0 else { return nil }

        let sampling = Sampling(
            targetSize: targetSize, blurRadius: blurRadius, fullResolutionBlurRadius: fullResolutionBlurRadius
        )
        let workW = sampling.workWidth
        let workH = sampling.workHeight
        let procW = sampling.width
        let procH = sampling.height
        let procWf = CGFloat(procW)
        let procHf = CGFloat(procH)

        let bytesPerRow = alignedBytesPerRow(width: procW)
        let byteCount = bytesPerRow * procH
        let primaryPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: primaryPtr,
            width: procW,
            height: procH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            primaryPtr.deallocate()
            return nil
        }

        // Studio's framing follows the unrounded canvas, independent of sampling-grid changes.
        let exactAspect = fullResolutionBlurRadius != nil
        let fillWidth = exactAspect ? targetSize.width : procWf * sampling.spacing.width
        let fillHeight = exactAspect ? targetSize.height : procHf * sampling.spacing.height
        let coverScale = max(fillWidth / srcW, fillHeight / srcH) * overshoot
        let drawnW = srcW * coverScale * (procWf / fillWidth)
        let drawnH = srcH * coverScale * (procHf / fillHeight)
        let tx = (procWf - drawnW) * 0.5
        let ty = (procHf - drawnH) * 0.5

        // Zero-initialize only when overshoot < 1 leaves margins around the drawn image.
        if tx > 0 || ty > 0 {
            memset(primaryPtr, 0, byteCount)
        }

        // CoreGraphics `.high` uses Apple Silicon's vectorized resampler directly on the backing
        // CGImage without copying full-res pixels via CGDataProviderCopyData or GPU upload.
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: tx, y: ty, width: drawnW, height: drawnH))
        guard !Task.isCancelled else {
            primaryPtr.deallocate()
            return nil
        }

        let needsContrast = abs(contrast - 1.0) > 1e-4
        let needsColorAdjust = abs(saturation - 1.0) > 1e-4 || needsContrast
        let sourceAlpha = image.alphaInfo
        let sourceIsOpaque = sourceAlpha == .none
            || sourceAlpha == .noneSkipFirst
            || sourceAlpha == .noneSkipLast
        // Studio may sample a raw CGImage with a separate mask even when
        // its pixel format has no alpha. Honor the alpha produced by the draw.
        let bufferIsGuaranteedOpaque = fullResolutionBlurRadius == nil
            && overshoot >= 1.0 && tx <= 0 && ty <= 0 && sourceIsOpaque
        let needsBlur = sampling.boxRadius.width > 0

        var finalPtr = primaryPtr
        if needsColorAdjust || needsBlur {
            let secondaryPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
            func discardBuffers() -> WorkingBuffer? {
                primaryPtr.deallocate()
                secondaryPtr.deallocate()
                return nil
            }
            var bufA = vImage_Buffer(data: primaryPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var bufB = vImage_Buffer(data: secondaryPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var currentIsA = true

            if needsColorAdjust {
                let s = Double(saturation)
                let c = Double(contrast)
                let invS = 1.0 - s
                let lr = 0.2126 * invS
                let lg = 0.7152 * invS
                let lb = 0.0722 * invS

                let divisor: Int32 = 4096
                let scale = Double(divisor)
                let r0 = Int16(clamping: Int((c * (lr + s) * scale).rounded()))
                let r1 = Int16(clamping: Int((c * lg * scale).rounded()))
                let r2 = Int16(clamping: Int((c * lb * scale).rounded()))

                let g0 = Int16(clamping: Int((c * lr * scale).rounded()))
                let g1 = Int16(clamping: Int((c * (lg + s) * scale).rounded()))
                let g2 = Int16(clamping: Int((c * lb * scale).rounded()))

                let b0 = Int16(clamping: Int((c * lr * scale).rounded()))
                let b1 = Int16(clamping: Int((c * lg * scale).rounded()))
                let b2 = Int16(clamping: Int((c * (lb + s) * scale).rounded()))

                let matrix: [Int16] = [
                    r0, g0, b0, 0,
                    r1, g1, b1, 0,
                    r2, g2, b2, 0,
                    0,  0,  0,  Int16(divisor),
                ]
                let bias = Int32((0.5 * (1.0 - c) * 255.0 * scale).rounded())
                let postBias: [Int32] = [bias, bias, bias, 0]

                if !needsContrast || bufferIsGuaranteedOpaque {
                    if vImageMatrixMultiply_ARGB8888(
                        &bufA, &bufB, matrix, divisor, nil, postBias, vImage_Flags(kvImageNoFlags)
                    ) == kvImageNoError {
                        currentIsA = false
                    }
                } else {
                    // Contrast adds a non-zero RGB bias; applying it directly to premultiplied
                    // RGBA corrupts transparent/translucent pixels (producing RGB > A). Unpremultiply
                    // to straight RGBA, apply the matrix + bias, then re-premultiply.
                    if vImageUnpremultiplyData_RGBA8888(&bufA, &bufB, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
                       vImageMatrixMultiply_ARGB8888(
                           &bufB, &bufA, matrix, divisor, nil, postBias, vImage_Flags(kvImageNoFlags)
                       ) == kvImageNoError,
                       vImagePremultiplyData_RGBA8888(&bufA, &bufB, vImage_Flags(kvImageNoFlags)) == kvImageNoError {
                        currentIsA = false
                    }
                }
                guard !currentIsA else { return discardBuffers() }
            }

            if needsBlur {
                // Always extend the edges on each of the three passes. A single
                // Gaussian pass gives a different result near the image border.
                let radius = sampling.boxRadius
                let fractional = radius.width != floor(radius.width) || radius.height != floor(radius.height)
                let horizontal = fractional ? boxWeights(radius: radius.width) : []
                let vertical = fractional ? boxWeights(radius: radius.height) : []
                func convolve(
                    _ src: inout vImage_Buffer, _ dst: inout vImage_Buffer,
                    _ temporary: UnsafeMutableRawPointer?, _ flags: vImage_Flags
                ) -> vImage_Error {
                    if fractional {
                        return vImageSepConvolve_ARGB8888(
                            &src, &dst, temporary, 0, 0,
                            horizontal, UInt32(horizontal.count), vertical, UInt32(vertical.count), 0, nil, flags
                        )
                    }
                    return vImageBoxConvolve_ARGB8888(
                        &src, &dst, temporary, 0, 0, UInt32(radius.height * 2 + 1), UInt32(radius.width * 2 + 1),
                        nil, flags
                    )
                }
                let flags = vImage_Flags(kvImageEdgeExtend)
                let tempSize = convolve(&bufA, &bufB, nil, flags | vImage_Flags(kvImageGetTempBufferSize))
                guard tempSize >= 0 else { return discardBuffers() }
                let tempBuf: UnsafeMutableRawPointer? = tempSize > 0
                    ? UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 64)
                    : nil
                defer { tempBuf?.deallocate() }

                for _ in 0..<3 {
                    var src = currentIsA ? bufA : bufB
                    var dst = currentIsA ? bufB : bufA
                    guard !Task.isCancelled, convolve(&src, &dst, tempBuf, flags) == kvImageNoError
                    else { return discardBuffers() }
                    currentIsA.toggle()
                }
            }

            if currentIsA {
                secondaryPtr.deallocate()
                finalPtr = primaryPtr
            } else {
                primaryPtr.deallocate()
                finalPtr = secondaryPtr
            }
        }

        if matchWorkSize && (procW != workW || procH != workH) {
            defer { finalPtr.deallocate() }
            let outRowBytes = alignedBytesPerRow(width: workW)
            let outPtr = UnsafeMutableRawPointer.allocate(byteCount: outRowBytes * workH, alignment: 64)
            var srcBuf = vImage_Buffer(data: finalPtr, height: vImagePixelCount(procH), width: vImagePixelCount(procW), rowBytes: bytesPerRow)
            var dstBuf = vImage_Buffer(data: outPtr, height: vImagePixelCount(workH), width: vImagePixelCount(workW), rowBytes: outRowBytes)
            guard vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                outPtr.deallocate()
                return nil
            }
            return WorkingBuffer(data: outPtr, width: workW, height: workH, bytesPerRow: outRowBytes)
        }

        return WorkingBuffer(data: finalPtr, width: procW, height: procH, bytesPerRow: bytesPerRow)
    }

    private static func boxWeights(radius: CGFloat) -> [Float] {
        // A fractional radius adds partial outer taps without rounding to a wider box.
        let edge = Int(ceil(radius))
        return (-edge...edge).map { index in
            Float(min(1, radius + 1 - CGFloat(abs(index))) / (2 * radius + 1))
        }
    }

    @inline(__always)
    private static func gaussianBoxKernelWidth(sigma: CGFloat) -> UInt32 {
        guard sigma > 0.25 else { return 1 }
        var k = UInt32(max(1, floor(Double(sigma) * 3.0 * sqrt(2.0 * .pi) / 4.0 + 0.5)))
        if (k & 1) == 0 {
            k += 1
        }
        return k
    }

    private static func makeCGImageTakingOwnership(
        data: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let byteCount = bytesPerRow * height
        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: data,
            size: byteCount,
            releaseData: { _, ptr, _ in
                ptr.deallocate()
            }
        ) else {
            data.deallocate()
            return nil
        }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
