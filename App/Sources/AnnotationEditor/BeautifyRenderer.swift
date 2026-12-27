import Accelerate
import AnnotationKit
import AppKit
import CoreGraphics
import SharedKit
import SwiftUI

enum BeautifyRenderer {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let deviceGrayColorSpace = CGColorSpaceCreateDeviceGray()
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()

    /// `precomputedBalanceRect` is the Auto Balance crop in `image` pixels (top-left origin);
    /// without one, the image is scanned here.
    static func render(
        image: CGImage,
        settings: BeautifySettings,
        precomputedBalanceRect: CGRect? = nil,
        outputSize: CGSize? = nil
    ) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if !settings.isEnabled {
            guard let outputSize else { return image }
            let size = CGSize(width: image.width, height: image.height)
            guard let plan = BeautifyRenderPlan(canvasSize: size, outputSize: outputSize) else { return nil }
            return resizedIfNeeded(image, to: plan.outputSize)
        }

        var contentImage = image
        if settings.autoBalance,
           let rect = precomputedBalanceRect ?? ImageAutoBalancer.balancedCropRect(in: image),
           let cropped = image.cropping(to: rect) {
            contentImage = cropped
        }

        let layout = BeautifyLayout.compute(
            contentSize: CGSize(width: contentImage.width, height: contentImage.height),
            settings: settings
        )
        guard !Task.isCancelled, settings.clampedCornerRadius.isFinite,
              let plan = BeautifyRenderPlan(canvasSize: layout.canvasSize, outputSize: outputSize) else { return nil }
        let outputWidth = Int(plan.bitmapSize.width)
        let outputHeight = Int(plan.bitmapSize.height)

        guard let ctx = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: outputWidth * 4,
            space: deviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // Keep the rounded path, gradient and centering in the preview's original
        // coordinate system, including when the user resizes the axes independently.
        let canvasRect = CGRect(origin: .zero, size: layout.canvasSize)
        if plan.bitmapSize != layout.canvasSize {
            ctx.scaleBy(x: plan.scale.width, y: plan.scale.height)
            ctx.interpolationQuality = .high
        }

        switch settings.backgroundStyle {
        case .solid:
            let bgColor = NSColor(settings.backgroundColor).cgColor
            ctx.setFillColor(bgColor)
            ctx.fill(canvasRect)

        case .gradient:
            guard let gradient = CGGradient(
                colorsSpace: sRGBColorSpace,
                colors: settings.gradientPreset.cgColors as CFArray,
                locations: nil
            ) else { return nil }
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: canvasRect.maxY),
                end: CGPoint(x: canvasRect.maxX, y: 0),
                options: []
            )

        case .liquidGlass:
            guard let backdrop = liquidGlassBackdrop(from: contentImage, canvasSize: canvasRect.size, scale: plan.scale),
                  !Task.isCancelled else { return nil }
            // The source may be translucent. Keep a dark backing behind the glass.
            ctx.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 1).cgColor)
            ctx.fill(canvasRect)
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.draw(backdrop, in: canvasRect)
            ctx.restoreGState()

            // Subtle white sheen so the glass feels slightly brightened.
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.03).cgColor)
            ctx.fill(canvasRect)

        case .none:
            break
        }

        guard !Task.isCancelled else { return nil }
        // The layout has a top-left origin, the context a bottom-left one.
        let imageRect = CGRect(
            x: layout.imageRect.minX,
            y: layout.canvasSize.height - layout.imageRect.maxY,
            width: layout.imageRect.width,
            height: layout.imageRect.height
        )

        let cornerRadius = min(settings.clampedCornerRadius, min(imageRect.width, imageRect.height) / 2)
        let opaqueSource = isOpaque(contentImage)
        let shadowRadius = settings.clampedShadowRadius
        if shadowRadius > 0 {
            guard drawFastShadows(
                into: ctx,
                contentImage: contentImage,
                opaqueSource: opaqueSource,
                topLeftImageRect: layout.imageRect,
                imageRect: imageRect,
                scale: plan.scale,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius
            ) else { return nil }
        }

        guard !Task.isCancelled else { return nil }
        // Draw the clipped screenshot once with zero full-canvas transparency layers.
        drawClippedContentImage(
            contentImage,
            into: ctx,
            imageRect: imageRect,
            cornerRadius: cornerRadius,
            opaqueSource: opaqueSource
        )

        guard !Task.isCancelled, let rendered = ctx.makeImage() else { return nil }
        return resizedIfNeeded(rendered, to: plan.outputSize)
    }

    private static func resizedIfNeeded(_ image: CGImage, to size: CGSize) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let width = Int(size.width), height = Int(size.height)
        guard width != image.width || height != image.height else { return image }
        // A plain, unannotated resize can now receive a grayscale or CMYK
        // original directly. Match the editor's RGB compositing space.
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: deviceRGBColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Task.isCancelled ? nil : ctx.makeImage()
    }

    /// Draws `contentImage` into `imageRect` clipped to a continuous rounded rect.
    /// For large images with rounded corners, splits into top/bottom corner bands
    /// (clipped to the exact continuous squircle path) plus an unclipped middle band
    /// so CoreGraphics avoids per-scanline path masking across ~98% of the image.
    private static func drawClippedContentImage(
        _ contentImage: CGImage,
        into ctx: CGContext,
        imageRect: CGRect,
        cornerRadius: CGFloat,
        opaqueSource: Bool
    ) {
        if cornerRadius <= 0.001 {
            ctx.saveGState()
            if opaqueSource { ctx.setBlendMode(.copy) }
            ctx.draw(contentImage, in: imageRect)
            ctx.restoreGState()
            return
        }

        let clipPath = Path(
            roundedRect: imageRect, cornerRadius: cornerRadius, style: .continuous
        ).cgPath

        let imgW = contentImage.width
        let imgH = contentImage.height
        // Continuous squircle curvature extends slightly beyond circular `cornerRadius` (~1.53x).
        let bandH = Int(ceil(cornerRadius * 1.6)) + 2
        // A resampler needs the pixels on both sides of a band boundary.
        if ctx.ctm.isIdentity, imgH > bandH * 2 + 32,
           Int(imageRect.width) == imgW,
           Int(imageRect.height) == imgH,
           let topCrop = contentImage.cropping(to: CGRect(x: 0, y: 0, width: imgW, height: bandH)),
           let midCrop = contentImage.cropping(to: CGRect(x: 0, y: bandH, width: imgW, height: imgH - bandH * 2)),
           let botCrop = contentImage.cropping(to: CGRect(x: 0, y: imgH - bandH, width: imgW, height: bandH)) {
            let midH = CGFloat(imgH - bandH * 2)
            let bandHF = CGFloat(bandH)

            // Unclipped middle band (fast CoreGraphics blit without path mask).
            ctx.saveGState()
            if opaqueSource { ctx.setBlendMode(.copy) }
            ctx.draw(midCrop, in: CGRect(x: imageRect.minX, y: imageRect.minY + bandHF, width: imageRect.width, height: midH))
            ctx.restoreGState()

            // Clipped top and bottom corner bands.
            ctx.saveGState()
            ctx.addPath(clipPath)
            ctx.clip()
            ctx.draw(topCrop, in: CGRect(x: imageRect.minX, y: imageRect.maxY - bandHF, width: imageRect.width, height: bandHF))
            ctx.draw(botCrop, in: CGRect(x: imageRect.minX, y: imageRect.minY, width: imageRect.width, height: bandHF))
            ctx.restoreGState()
            return
        }

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.draw(contentImage, in: imageRect)
        ctx.restoreGState()
    }

    // MARK: - vImage Planar8 Dual-Layer Alpha Shadow Engine

    /// Renders both ambient and contact alpha-aware shadows using 1-byte-per-pixel
    /// Planar8 masks, SIMD-accelerated 3-pass `vImageBoxConvolve_Planar8` Gaussian
    /// approximation, `vImageTableLookUp_Planar8` opacity scaling, and L2-cache-resident
    /// strip-based `vImagePremultipliedAlphaBlend_BGRA8888` directly into `ctx.data`
    /// (bypassing CoreGraphics's slow full-canvas `CGContext.clip(to:mask:)` and
    /// `beginTransparencyLayer` buffers).
    private static func drawFastShadows(
        into ctx: CGContext,
        contentImage: CGImage,
        opaqueSource: Bool,
        topLeftImageRect: CGRect,
        imageRect: CGRect,
        scale: CGSize,
        cornerRadius: CGFloat,
        shadowRadius: CGFloat
    ) -> Bool {
        let ambient = BeautifyShadowLayer.ambient(radius: shadowRadius)
        let contact = BeautifyShadowLayer.contact(radius: shadowRadius)
        // The masks and vImage blend bypass the context transform. Allocate
        // them in bitmap coordinates and scale the two blur axes separately.
        let bitmapSize = CGSize(width: ctx.width, height: ctx.height)
        let maxDim = max(bitmapSize.width, bitmapSize.height)
        let minScale = min(scale.width, scale.height)
        let contactDownsample = shadowDownsampleFactor(blur: contact.blur * minScale, maxDimension: maxDim)
        let ambientDownsample = max(
            contactDownsample, shadowDownsampleFactor(blur: ambient.blur * minScale, maxDimension: maxDim)
        )

        guard let baseMask = makeAlphaMask(
            from: contentImage,
            opaqueSource: opaqueSource,
            imageRect: imageRect,
            canvasSize: bitmapSize,
            scale: scale,
            cornerRadius: cornerRadius,
            downsample: contactDownsample
        ), !Task.isCancelled else { return false }

        // Ambient shadow (wider, softer; can downsample the 1-channel base mask further).
        let ambientSource: Planar8Buffer
        if ambientDownsample > contactDownsample {
            let size = scaledDimensions(for: bitmapSize, downsample: ambientDownsample)
            guard let shrunk = scalePlanar8(baseMask, toSize: size) else { return false }
            ambientSource = shrunk
        } else {
            ambientSource = baseMask
        }

        guard !Task.isCancelled else { return false }
        let ambientScaleUsed = ambientSource.width == baseMask.width && ambientSource.height == baseMask.height
            ? contactDownsample : ambientDownsample
        guard let ambientBlurred = gaussianBlurPlanar8(
            ambientSource, blurRadius: ambient.blur, downsample: ambientScaleUsed, scale: scale
        ), !Task.isCancelled else { return false }
        guard let contactBlurred = gaussianBlurPlanar8(
            baseMask, blurRadius: contact.blur, downsample: contactDownsample, scale: scale
        ), !Task.isCancelled else { return false }

        // Compute the solid interior rect (in top-left canvas pixel coords) that will be
        // completely overwritten by an opaque screenshot, allowing us to skip ~85–90% of pixels.
        let skipInterior: (minX: Int, maxX: Int, minY: Int, maxY: Int)?
        if opaqueSource {
            let padX = Int(ceil(cornerRadius * 1.6 * scale.width)) + 2
            let padY = Int(ceil(cornerRadius * 1.6 * scale.height)) + 2
            let minX = Int(ceil(topLeftImageRect.minX * scale.width)) + padX
            let maxX = Int(floor(topLeftImageRect.maxX * scale.width)) - padX
            let minY = Int(ceil(topLeftImageRect.minY * scale.height)) + padY
            let maxY = Int(floor(topLeftImageRect.maxY * scale.height)) - padY
            if minX < maxX && minY < maxY {
                skipInterior = (minX, maxX, minY, maxY)
            } else {
                skipInterior = nil
            }
        } else {
            skipInterior = nil
        }

        // Reuse a BGRA strip across both shadows, limiting scratch space on wide canvases.
        let dstW = ctx.width
        let dstH = ctx.height
        let stripH = min(128, dstH, max(1, (4 * 1024 * 1024) / ctx.bytesPerRow))
        var scratchStrip = [UInt8](repeating: 0, count: dstW * stripH * 4)

        for (mask, layer) in [(ambientBlurred, ambient), (contactBlurred, contact)] {
            guard !Task.isCancelled, compositeShadowVImage(
                mask: mask,
                layer: layer,
                scaleY: scale.height,
                into: ctx,
                skipInterior: skipInterior,
                scratchStrip: &scratchStrip,
                stripHeight: stripH
            ) else { return false }
        }
        return true
    }

    private struct Planar8Buffer {
        let data: Data
        let width: Int
        let height: Int
    }

    private static func shadowDownsampleFactor(blur: CGFloat, maxDimension: CGFloat) -> Int {
        if maxDimension >= 1024, blur >= 14 {
            return 4
        }
        if maxDimension >= 512, blur >= 4 {
            return 2
        }
        return 1
    }

    private static func scaledDimensions(for canvasSize: CGSize, downsample: Int) -> (width: Int, height: Int) {
        let d = CGFloat(max(1, downsample))
        return (
            width: max(1, Int((canvasSize.width / d).rounded())),
            height: max(1, Int((canvasSize.height / d).rounded()))
        )
    }

    private static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            // A CGImage can carry an additional mask even if its pixel format lacks alpha.
            return image.colorSpace?.model == .rgb && CIImage(cgImage: image).isOpaque
        default:
            return false
        }
    }

    private static func makeAlphaMask(
        from contentImage: CGImage,
        opaqueSource: Bool,
        imageRect: CGRect,
        canvasSize: CGSize,
        scale: CGSize,
        cornerRadius: CGFloat,
        downsample: Int
    ) -> Planar8Buffer? {
        let dims = scaledDimensions(for: canvasSize, downsample: downsample)
        let scaleX = CGFloat(dims.width) / max(1, canvasSize.width)
        let scaleY = CGFloat(dims.height) / max(1, canvasSize.height)

        let scaledRect = CGRect(
            x: imageRect.minX * scaleX,
            y: imageRect.minY * scaleY,
            width: imageRect.width * scaleX,
            height: imageRect.height * scaleY
        )
        let scaledCorner = cornerRadius * min(scaleX, scaleY)
        let scaledPath = Path(
            roundedRect: scaledRect, cornerRadius: scaledCorner, style: .continuous
        ).cgPath

        var buffer = Data(count: dims.width * dims.height)

        let rendered: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return false }
            if opaqueSource {
                // Opaque screenshot: its alpha silhouette is identically the rounded-rect clip path.
                // Rasterize directly into 1-byte DeviceGray without touching source screenshot pixels.
                guard let maskCtx = CGContext(
                    data: ptr,
                    width: dims.width,
                    height: dims.height,
                    bitsPerComponent: 8,
                    bytesPerRow: dims.width,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                maskCtx.scaleBy(x: scale.width, y: scale.height)
                maskCtx.setFillColor(CGColor(gray: 1, alpha: 1))
                maskCtx.addPath(scaledPath)
                maskCtx.fillPath()
                return true
            } else {
                // Source has an alpha channel (window corners, cutouts, or translucent content):
                // extract only the 1-byte alpha channel at downsampled resolution.
                guard let alphaCtx = CGContext(
                    data: ptr,
                    width: dims.width,
                    height: dims.height,
                    bitsPerComponent: 8,
                    bytesPerRow: dims.width,
                    space: deviceGrayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
                ) else { return false }
                alphaCtx.scaleBy(x: scale.width, y: scale.height)
                alphaCtx.interpolationQuality = scale.width == 1 && scale.height == 1 ? .low : .high
                alphaCtx.addPath(scaledPath)
                alphaCtx.clip()
                alphaCtx.draw(contentImage, in: scaledRect)
                return true
            }
        }

        guard rendered else { return nil }
        return Planar8Buffer(data: buffer, width: dims.width, height: dims.height)
    }

    private static func scalePlanar8(
        _ source: Planar8Buffer,
        toSize size: (width: Int, height: Int)
    ) -> Planar8Buffer? {
        guard size.width > 0, size.height > 0 else { return nil }
        var dstData = Data(count: size.width * size.height)
        let err: vImage_Error = source.data.withUnsafeBytes { srcRaw in
            dstData.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(source.height),
                    width: vImagePixelCount(source.width),
                    rowBytes: source.width
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(size.height),
                    width: vImagePixelCount(size.width),
                    rowBytes: size.width
                )
                return vImageScale_Planar8(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        guard err == kvImageNoError else { return nil }
        return Planar8Buffer(data: dstData, width: size.width, height: size.height)
    }

    /// Three odd-width box kernels approximating a Gaussian along one axis.
    private static func boxKernels(sigma: CGFloat) -> [UInt32] {
        guard sigma >= 0.4 else { return [1, 1, 1] }
        let wIdeal = sqrt(4.0 * sigma * sigma + 1.0)
        var wLower = max(1, Int(floor(wIdeal)))
        if wLower.isMultiple(of: 2) { wLower = max(1, wLower - 1) }
        let wUpper = wLower + 2
        let denom = Double(-4 * wLower - 4)
        let num = 12.0 * Double(sigma * sigma) - Double(3 * wLower * wLower + 12 * wLower + 9)
        let m = max(0, min(3, Int((num / denom).rounded())))
        return [
            UInt32(0 < m ? wLower : wUpper),
            UInt32(1 < m ? wLower : wUpper),
            UInt32(2 < m ? wLower : wUpper),
        ]
    }

    private static func gaussianBlurPlanar8(
        _ source: Planar8Buffer,
        blurRadius: CGFloat,
        downsample: Int,
        scale: CGSize
    ) -> Planar8Buffer? {
        let sigma = (blurRadius * 0.5) / CGFloat(downsample)
        let widths = boxKernels(sigma: sigma * scale.width)
        let heights = boxKernels(sigma: sigma * scale.height)
        let maxWidth = widths.max() ?? 1
        let maxHeight = heights.max() ?? 1
        guard maxWidth >= 3 || maxHeight >= 3 else { return source }

        let width = source.width
        let height = source.height
        var bufA = source.data
        var bufB = Data(count: width * height)

        let flags = vImage_Flags(kvImageBackgroundColorFill)
        let success: Bool = bufA.withUnsafeMutableBytes { aRaw in
            bufB.withUnsafeMutableBytes { bRaw in
                guard let aPtr = aRaw.baseAddress, let bPtr = bRaw.baseAddress else { return false }
                var vA = vImage_Buffer(data: aPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                var vB = vImage_Buffer(data: bPtr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)

                for (kw, kh) in zip(widths, heights) {
                    guard !Task.isCancelled else { return false }
                    if kw == 1 && kh == 1 {
                        memcpy(vB.data, vA.data, width * height)
                    } else {
                        // Let vImage size its scratch space per pass. A rectangular
                        // kernel can require more storage than a larger square one.
                        guard vImageBoxConvolve_Planar8(
                            &vA, &vB, nil, 0, 0, kh, kw, 0, flags
                        ) == kvImageNoError else { return false }
                    }
                    swap(&vA, &vB)
                }
                return true
            }
        }

        guard success else { return nil }
        return Planar8Buffer(data: bufB, width: width, height: height)
    }

    /// Scales a Planar8 shadow mask by `layer.opacity` via SIMD `vImageTableLookUp_Planar8`
    /// at downsampled resolution, upscales to canvas dimensions via `vImageScale_Planar8`,
    /// and composites premultiplied black shadow `(0, 0, 0, alpha)` directly into `ctx`'s
    /// BGRA buffer using L2-cache-resident strips of `vImagePremultipliedAlphaBlend_BGRA8888`.
    /// Skips `skipInterior` (top/left/right/bottom bands only) when the source is opaque.
    private static func compositeShadowVImage(
        mask: Planar8Buffer,
        layer: BeautifyShadowLayer,
        scaleY: CGFloat,
        into ctx: CGContext,
        skipInterior: (minX: Int, maxX: Int, minY: Int, maxY: Int)?,
        scratchStrip: inout [UInt8],
        stripHeight: Int
    ) -> Bool {
        guard let rawDst = ctx.data else { return false }
        let dstW = ctx.width
        let dstH = ctx.height
        let dstRowBytes = ctx.bytesPerRow
        guard dstW > 0, dstH > 0, mask.width > 0, mask.height > 0, stripHeight > 0 else { return false }

        // Apply shadow opacity via SIMD table lookup at the smaller downsampled mask size.
        let opacity = max(0, min(1, layer.opacity))
        var opacityLUT = [Pixel_8](repeating: 0, count: 256)
        for m in 1..<256 {
            opacityLUT[m] = Pixel_8((Double(m) * Double(opacity)).rounded())
        }

        var scaledMask = Data(count: mask.width * mask.height)
        let lutErr: vImage_Error = mask.data.withUnsafeBytes { srcRaw in
            scaledMask.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(mask.height),
                    width: vImagePixelCount(mask.width),
                    rowBytes: mask.width
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(mask.height),
                    width: vImagePixelCount(mask.width),
                    rowBytes: mask.width
                )
                return opacityLUT.withUnsafeBufferPointer { lutBuf in
                    vImageTableLookUp_Planar8(&srcBuf, &dstBuf, lutBuf.baseAddress!, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard lutErr == kvImageNoError, !Task.isCancelled else { return false }

        let opaqueScaled = Planar8Buffer(data: scaledMask, width: mask.width, height: mask.height)
        let fullMaskData: Data
        if mask.width == dstW && mask.height == dstH {
            fullMaskData = scaledMask
        } else if let upscaled = scalePlanar8(opaqueScaled, toSize: (width: dstW, height: dstH)) {
            fullMaskData = upscaled.data
        } else {
            return false
        }

        let offsetY = Int((layer.offsetY.rounded() * scaleY).rounded())
        let startDstY = max(0, offsetY)
        let endDstY = min(dstH, dstH + offsetY)
        guard startDstY < endDstY else { return true }

        let stripRowBytes = dstW * 4
        let dstBase = rawDst.assumingMemoryBound(to: UInt8.self)
        return fullMaskData.withUnsafeBytes { maskRaw in
            guard let maskBase = maskRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            return scratchStrip.withUnsafeMutableBytes { stripRaw in
                guard let stripPtr = stripRaw.baseAddress else { return false }

                func blendBand(yStart: Int, yEnd: Int, xStart: Int, xEnd: Int) -> Bool {
                    let bandW = xEnd - xStart
                    guard bandW > 0, yStart < yEnd else { return true }
                    var y = yStart
                    while y < yEnd {
                        guard !Task.isCancelled else { return false }
                        let bh = min(stripHeight, yEnd - y)
                        let srcY = y - offsetY
                        var mBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: maskBase.advanced(by: srcY * dstW + xStart)),
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: dstW
                        )
                        // Fixed rowBytes = dstW * 4 guarantees B,G,R bytes stay 0 across all bands;
                        // copyMask 0x1 overwrites byte 3 (A in BGRA8888) only.
                        var sBuf = vImage_Buffer(
                            data: stripPtr,
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: stripRowBytes
                        )
                        var dBuf = vImage_Buffer(
                            data: dstBase.advanced(by: y * dstRowBytes + xStart * 4),
                            height: vImagePixelCount(bh),
                            width: vImagePixelCount(bandW),
                            rowBytes: dstRowBytes
                        )
                        let flags = vImage_Flags(kvImageNoFlags)
                        guard vImageOverwriteChannels_ARGB8888(&mBuf, &sBuf, &sBuf, 0x1, flags) == kvImageNoError,
                              vImagePremultipliedAlphaBlend_BGRA8888(&sBuf, &dBuf, &dBuf, flags) == kvImageNoError
                        else { return false }
                        y += bh
                    }
                    return true
                }

                if let skip = skipInterior {
                    let midStartY = max(startDstY, skip.minY)
                    let midEndY = min(endDstY, skip.maxY)
                    return blendBand(yStart: startDstY, yEnd: min(endDstY, skip.minY), xStart: 0, xEnd: dstW)
                        && blendBand(yStart: midStartY, yEnd: midEndY, xStart: 0, xEnd: skip.minX)
                        && blendBand(yStart: midStartY, yEnd: midEndY, xStart: skip.maxX, xEnd: dstW)
                        && blendBand(yStart: max(startDstY, skip.maxY), yEnd: endDstY, xStart: 0, xEnd: dstW)
                } else {
                    return blendBand(yStart: startDstY, yEnd: endDstY, xStart: 0, xEnd: dstW)
                }
            }
        }
    }

    /// Build a "liquid glass" backdrop at working resolution: an aspect-fill copy
    /// of the source image, saturation-boosted and heavily Gaussian-blurred.
    /// `CGContext.draw(_:in:)` upscales it directly into `canvasRect` in one pass.
    private static func liquidGlassBackdrop(from image: CGImage, canvasSize: CGSize, scale: CGSize) -> CGImage? {
        // Keep the original aspect-fill crop. The geometric mean gives this
        // uniformly scaled backdrop the same pixel count as the output bitmap.
        let factor = sqrt(scale.width * scale.height)
        let targetSize = CGSize(width: canvasSize.width * factor, height: canvasSize.height * factor)
        return FrostedBackdropRenderer.renderWorkingImage(
            from: image,
            targetSize: targetSize,
            overshoot: LiquidGlassPreviewRenderer.overshoot,
            saturation: LiquidGlassPreviewRenderer.saturation,
            contrast: LiquidGlassPreviewRenderer.contrast,
            blurRadius: LiquidGlassPreviewRenderer.fullResolutionBlurRadius * factor,
            workingColorSpace: factor < 1 ? deviceRGBColorSpace : nil,
            fullResolutionBlurRadius: LiquidGlassPreviewRenderer.fullResolutionBlurRadius
        )
    }
}
