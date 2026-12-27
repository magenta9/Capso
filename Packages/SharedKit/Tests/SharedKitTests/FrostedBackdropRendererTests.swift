// Packages/SharedKit/Tests/SharedKitTests/FrostedBackdropRendererTests.swift
import CapsoTestSupport
import CoreGraphics
import Foundation
import Testing
@testable import SharedKit

@Suite("FrostedBackdropRenderer")
struct FrostedBackdropRendererTests {
    @Test("A separate alpha mask receives the same contrast as premultiplied pixels")
    func attachedMaskContrast() throws {
        let w = 96, h = 64
        let space = CGColorSpaceCreateDeviceRGB()
        let samples = Data((0..<(w * h * 4)).map { $0 % 4 == 3 ? UInt8(255) : UInt8(128) })
        let maskBytes = Data((0..<(w * h)).map { $0 % w >= w / 2 ? UInt8(255) : UInt8(0) })
        let colorProvider = try #require(CGDataProvider(data: samples as CFData))
        let maskProvider = try #require(CGDataProvider(data: maskBytes as CFData))
        let mask = try #require(CGImage(
            maskWidth: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
            provider: maskProvider, decode: nil, shouldInterpolate: false
        ))
        func pixels(_ alpha: CGImageAlphaInfo) throws -> Data {
            let source = try #require(CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: colorProvider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            let image = try #require(source.masking(mask))
            let result = try #require(FrostedBackdropRenderer.renderWorkingImage(
                from: image, targetSize: CGSize(width: 48, height: 32), overshoot: 1.15,
                saturation: 1.9, contrast: 0.95, blurRadius: 60, workingColorSpace: space
            ))
            return try #require(result.dataProvider?.data) as Data
        }
        let opaqueFormat = try pixels(.noneSkipLast)
        let withAlpha = try pixels(.premultipliedLast)
        #expect(opaqueFormat == withAlpha)
    }

    @Test("A reduced 480 × 1059 frame keeps its native glass sampling grid")
    func fractionalResizeKeepsWorkingGrid() throws {
        let image = try makeCGImage(width: 376, height: 955)
        let factor = sqrt(CGFloat(301) / 480 * (483 / 1059))
        let working = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: image, targetSize: CGSize(width: 480 * factor, height: 1059 * factor),
            overshoot: 1.15, saturation: 1.9, contrast: 0.95, blurRadius: 120 * factor
        ))
        #expect(working.width == 120)
        #expect(working.height == 265)
    }

    @Test("Reducing a frame keeps its color grid at native size and blur thresholds")
    func stableColorSampling() {
        let scales: [CGFloat] = [0.135, 0.27, 0.472, 0.488, 3 / 252, 1 / 3600, 6 / 120, 12 / 120, 16 / 120]
        for (width, height) in [(125, 320), (320, 32), (4096, 252), (6400, 3600), (8192, 3600), (16000, 768), (16000, 9000)] {
            let size = CGSize(width: width, height: height)
            let native = FrostedBackdropRenderer.Sampling(
                targetSize: size, blurRadius: 120, fullResolutionBlurRadius: 120
            )
            for scale in scales {
                let reduced = FrostedBackdropRenderer.Sampling(
                    targetSize: CGSize(width: size.width * scale, height: size.height * scale),
                    blurRadius: 120 * scale, fullResolutionBlurRadius: 120
                )
                #expect(reduced.width == native.width)
                #expect(reduced.height == native.height)
                #expect(abs(reduced.sigma - native.sigma) < 1e-8)
            }
        }
    }

    @Test("Long images bound color and blur buffers without allocating the full frame")
    func boundedColorSampling() {
        for size in [CGSize(width: 53600, height: 30150), CGSize(width: 120, height: 200000)] {
            var grid: CGSize?
            for edge: CGFloat in [1, 128, 511, 512, 513, 1280, 1365, 1366] {
                let scale = edge / max(size.width, size.height)
                let sample = FrostedBackdropRenderer.Sampling(
                    targetSize: CGSize(width: size.width * scale, height: size.height * scale),
                    blurRadius: 120 * scale, fullResolutionBlurRadius: 120
                )
                #expect(max(sample.workWidth, sample.workHeight) == Int(edge))
                let bytesPerRow = ((sample.width * 4 + 63) / 64) * 64
                #expect(bytesPerRow * sample.height <= 4 * 1024 * 1024)
                let current = CGSize(width: sample.width, height: sample.height)
                if let grid { #expect(current == grid) }
                grid = current
                #expect(sample.isReduced)
            }
        }
    }

    @Test("Changing a narrow crop does not halve the samples along its long edge")
    func narrowCropSampling() {
        for shortSide in [124, 252] {
            for horizontal in [false, true] {
                let grids = [shortSide, shortSide + 1].map { short in
                    let frame = horizontal ? CGSize(width: 2560, height: short) : CGSize(width: short, height: 2560)
                    return FrostedBackdropRenderer.Sampling(
                        targetSize: frame, blurRadius: 120, fullResolutionBlurRadius: 120
                    )
                }
                #expect(grids[0].width == grids[1].width)
                #expect(grids[0].height == grids[1].height)
                let radii = grids.map { horizontal ? $0.boxRadius.width : $0.boxRadius.height }
                #expect(radii[0] == radii[1])
            }
        }
    }

    @Test("A small requested blur keeps enough samples to convolve each axis")
    func smallReferenceRadius() {
        let grid = FrostedBackdropRenderer.Sampling(
            targetSize: CGSize(width: 320, height: 180), blurRadius: 3, fullResolutionBlurRadius: 6
        )
        #expect(grid.boxRadius.width > 0)
        #expect(grid.boxRadius.height > 0)
    }

    @Test("Increasing a tall crop by one pixel keeps the background edge in place")
    func tallCropAspectFill() throws {
        func edge(at width: Int) throws -> CGFloat {
            let height = 15_920
            let ctx = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height - 3_960))
            let source = try #require(ctx.makeImage())
            let frameWidth = CGFloat(width + 80)
            let scale = sqrt(128 / frameWidth * (8_000.0 / 16_000))
            let image = try #require(FrostedBackdropRenderer.renderWorkingImage(
                from: source, targetSize: CGSize(width: frameWidth * scale, height: 16_000 * scale),
                overshoot: 1.15, saturation: 1.9, contrast: 0.95, blurRadius: 120 * scale
            ))
            let pixels = try #require(image.dataProvider?.data) as Data
            let boundary = try #require((0..<image.height).first { pixels[$0 * image.bytesPerRow] > 127 })
            return CGFloat(boundary) * 8_000 / CGFloat(image.height)
        }
        let left = try edge(at: 176)
        let right = try edge(at: 177)
        #expect(abs(left - right) < 10)
    }

    @Test("A fractional source blur spreads a single bright column while zero keeps it sharp")
    func fractionalSourceRadius() throws {
        let ctx = try #require(CGContext(
            data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 1024,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 128))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 128, y: 0, width: 1, height: 128))
        let source = try #require(ctx.makeImage())
        func neighbor(radius: CGFloat) throws -> UInt8 {
            let scale = CGFloat(1023) / 1024
            let image = try #require(FrostedBackdropRenderer.render(
                from: source, targetSize: CGSize(width: 256 * scale, height: 128 * scale),
                overshoot: 1, saturation: 1, contrast: 1, blurRadius: radius * scale,
                fullResolutionBlurRadius: radius
            ))
            let pixels = try #require(image.dataProvider?.data) as Data
            return pixels[64 * image.bytesPerRow + 127 * 4]
        }
        #expect(try neighbor(radius: 0) == 0)
        #expect(try neighbor(radius: 0.75) > 0)
    }

    @Test("Fractional blur is calculated in the budgeted sampling grid")
    func fractionalRadiusAfterGridReduction() {
        let sampling = FrostedBackdropRenderer.Sampling(
            targetSize: CGSize(width: 1024, height: 1024), blurRadius: 0.1875, fullResolutionBlurRadius: 0.75
        )
        #expect(sampling.width == 1024)
        #expect(sampling.height == 1024)
        for r in [sampling.boxRadius.width, sampling.boxRadius.height] {
            let variance = 6 * r / (1 + 2 * r)
            #expect(abs(variance - 0.1875 * 0.1875) < 1e-10)
        }
    }

    @Test("One extra aligned row block does not shrink both axes of a budgeted frame")
    func colorBudgetBoundary() {
        // A 16:9 canvas around 12090 and 12091 px tall captures. Only plan the grids.
        let grids = [CGSize(width: 21760, height: 12240), CGSize(width: 21762, height: 12241)].map { frame in
            let scale = sqrt(1280 / frame.width * (720 / frame.height))
            return FrostedBackdropRenderer.Sampling(
                targetSize: CGSize(width: frame.width * scale, height: frame.height * scale),
                blurRadius: 120 * scale, fullResolutionBlurRadius: 120
            )
        }
        #expect(grids[0].width == 1360)
        #expect(grids[0].height == 765)
        #expect(grids[1].width == grids[0].width)
        #expect(grids[1].height == grids[0].height)
        #expect(abs(grids[1].boxRadius.width - grids[0].boxRadius.width) < 0.001)
        #expect(abs(grids[1].boxRadius.height - grids[0].boxRadius.height) < 0.001)
    }

    @Test("Reduced glass still softens stripes across the former kernel threshold")
    func reducedBlurAttenuatesStripes() throws {
        let width = 1280, height = 80
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(frame)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for x in stride(from: 0, to: width, by: 16) {
            context.fill(CGRect(x: x, y: 0, width: 8, height: height))
        }
        let stripes = try #require(context.makeImage())

        func row(blur: CGFloat) throws -> [Int] {
            let working = try #require(FrostedBackdropRenderer.renderWorkingImage(
                from: stripes, targetSize: frame.size, overshoot: 1,
                saturation: 1.9, contrast: 0.95, blurRadius: blur
            ))
            context.interpolationQuality = .high
            context.draw(working, in: frame)
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            return (128..<(width - 128)).map { Int(bytes[(height / 2 * width + $0) * 4]) }
        }
        let line = try row(blur: 120 * 1280 / 53_600)
        let brightest = try #require(line.max())
        let darkest = try #require(line.min())
        #expect(brightest - darkest < 200)
        // Check the neighboring full-resolution box-kernel steps as well.
        for radius: CGFloat in [0.795, 2.92, 3.19, 5.995, 11.995, 15.995, 29.995] {
            let before = try row(blur: radius)
            let after = try row(blur: radius + 0.01)
            let error = zip(before, after).reduce(0) { $0 + abs($1.0 - $1.1) }
            #expect(error < before.count * 2)
        }
    }

    @Test("returns nil for zero target size")
    func zeroTargetSizeReturnsNil() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let result = FrostedBackdropRenderer.render(
            from: source,
            targetSize: .zero,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        )

        #expect(result == nil)
    }

    @Test("produces exact target size for small inputs without downsampling")
    func smallTargetSize() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let small = try #require(FrostedBackdropRenderer.render(
            from: source,
            targetSize: CGSize(width: 120, height: 80),
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80
        ))

        #expect(small.width == 120)
        #expect(small.height == 80)
    }

    @Test("produces exact target size for large inputs using 4x downsampling")
    func largeTargetSizeDownsampled() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let large = try #require(FrostedBackdropRenderer.render(
            from: source,
            targetSize: CGSize(width: 400, height: 320),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))

        #expect(large.width == 400)
        #expect(large.height == 320)
    }

    @Test("renderWorkingImage returns downsampled working resolution for large targets and exact size for small targets")
    func renderWorkingImageDimensions() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let workingLarge = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 400, height: 320),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(workingLarge.width == 100)
        #expect(workingLarge.height == 80)

        let workingSmall = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 120, height: 80),
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80
        ))
        #expect(workingSmall.width == 120)
        #expect(workingSmall.height == 80)

        let workingZero = FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: .zero,
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        )
        #expect(workingZero == nil)
    }

    @Test("downsamples wide and tall banner strips when only one axis is >= 320")
    func bannerStripDownsamplesWhenSingleAxisExceedsThreshold() throws {
        let source = try makeCGImage(width: 64, height: 64)

        let wideStrip = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 1200, height: 120),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(wideStrip.width == 300)
        #expect(wideStrip.height == 30)

        let tallStrip = try #require(FrostedBackdropRenderer.renderWorkingImage(
            from: source,
            targetSize: CGSize(width: 100, height: 800),
            overshoot: 1.15,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 120
        ))
        #expect(tallStrip.width == 25)
        #expect(tallStrip.height == 200)
    }

    @Test("contrast adjustment preserves transparent (0,0,0,0) pixels and valid premultiplied alpha")
    func contrastPreservesTransparentPixels() throws {
        // 1. Fully transparent source image at contrast = 0.95 must stay (0,0,0,0), never RGB > A.
        let transparentSource = try makeSolidImage(width: 32, height: 32, rgba: .clear)

        let renderedTransparent = try #require(FrostedBackdropRenderer.render(
            from: transparentSource,
            targetSize: CGSize(width: 32, height: 32),
            overshoot: 1.0,
            saturation: 1.9,
            contrast: 0.95,
            blurRadius: 0
        ))
        let tData = try #require(renderedTransparent.dataProvider?.data)
        let tPtr = try #require(CFDataGetBytePtr(tData))
        let tBPR = renderedTransparent.bytesPerRow
        for y in 0..<renderedTransparent.height {
            for x in 0..<renderedTransparent.width {
                let off = y * tBPR + x * 4
                #expect(tPtr[off] == 0 && tPtr[off + 1] == 0 && tPtr[off + 2] == 0 && tPtr[off + 3] == 0)
            }
        }

        // 2. Opaque source (.noneSkipLast) with overshoot < 1.0 leaves transparent margin pixels
        //    which must also stay (0,0,0,0) at contrast = 0.95.
        let opaquePixels = [UInt8](repeating: 200, count: 32 * 32 * 4)
        let opaqueData = try #require(CFDataCreate(nil, opaquePixels, opaquePixels.count))
        let opaqueProvider = try #require(CGDataProvider(data: opaqueData))
        let opaqueSource = try #require(CGImage(
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 32 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: opaqueProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let renderedInset = try #require(FrostedBackdropRenderer.render(
            from: opaqueSource,
            targetSize: CGSize(width: 64, height: 64),
            overshoot: 0.5,
            saturation: 1.5,
            contrast: 0.95,
            blurRadius: 0
        ))
        let iData = try #require(renderedInset.dataProvider?.data)
        let iPtr = try #require(CFDataGetBytePtr(iData))
        let iBPR = renderedInset.bytesPerRow
        // Corner pixel (0, 0) is well inside the transparent margin.
        #expect(iPtr[0] == 0 && iPtr[1] == 0 && iPtr[2] == 0 && iPtr[3] == 0)
        // Center pixel (32, 32) is opaque.
        let centerOff = 32 * iBPR + 32 * 4
        #expect(iPtr[centerOff + 3] == 255)
    }

    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        try makeSolidImage(width: width, height: height, red: 0.2, green: 0.5, blue: 0.9)
    }
}
