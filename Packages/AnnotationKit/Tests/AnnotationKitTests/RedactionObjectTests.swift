import CapsoTestSupport
import Testing
import Foundation
import CoreGraphics
@testable import AnnotationKit

@Suite("Redaction object", .serialized)
struct RedactionObjectTests {
    @Test("Pixelate object copy preserves redaction mode")
    func copyPreservesRedactionMode() {
        let original = PixelateObject(
            rect: CGRect(x: 10, y: 12, width: 40, height: 30),
            blockSize: 16,
            mode: .blur
        )

        let copied = original.copy()
        guard let redactionCopy = copied as? PixelateObject else {
            Issue.record("copy() did not return PixelateObject")
            return
        }

        #expect(redactionCopy.id != original.id)
        #expect(redactionCopy.rect == original.rect)
        #expect(redactionCopy.blockSize == original.blockSize)
        #expect(redactionCopy.mode == .blur)
    }

    @Test("Solid redaction renders a flat filled region")
    func solidRedactionRendersFill() throws {
        let source = try makeSolidImage(width: 8, height: 8, rgba: .white)
        let redaction = PixelateObject(
            rect: CGRect(x: 2, y: 2, width: 4, height: 4),
            blockSize: 12,
            mode: .solid
        )
        redaction.style = StrokeStyle(color: .black, lineWidth: 1, opacity: 1)

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))

        #expect(sampleRGBA(rendered, x: 3, y: 3) == .black)
        #expect(sampleRGBA(rendered, x: 0, y: 0) == .white)
    }

    @Test("Blur redaction changes source pixels inside the selected region")
    func blurRedactionChangesInteriorPixels() throws {
        let source = try makeSplitImage(width: 16, height: 16)
        let redaction = PixelateObject(
            rect: CGRect(x: 4, y: 4, width: 8, height: 8),
            blockSize: 12,
            mode: .blur
        )

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))

        #expect(sampleRGBA(rendered, x: 7, y: 7) != sampleRGBA(source, x: 7, y: 7))
        #expect(sampleRGBA(rendered, x: 1, y: 1) == sampleRGBA(source, x: 1, y: 1))
    }

    @Test("Blur keeps nothing finer than a block, so it can't be reversed")
    func blurDropsDetailInsideBlocks() throws {
        let size = 192
        func blurred(squareAt origin: CGPoint) throws -> CGImage {
            let context = try makeBitmapContext(width: size, height: size)
            context.setFillColor(TestRGBA.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.setFillColor(TestRGBA.white.cgColor)
            context.fill(CGRect(origin: origin, size: CGSize(width: 12, height: 12)))
            let source = try #require(context.makeImage())
            let redaction = PixelateObject(rect: CGRect(x: 0, y: 0, width: size, height: size), blockSize: 12, mode: .blur)
            return try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        }
        // Opposite corners of the same 24 px block.
        let a = try blurred(squareAt: CGPoint(x: 96, y: 96))
        let b = try blurred(squareAt: CGPoint(x: 108, y: 108))
        var largest = 0
        for y in stride(from: 48, to: 160, by: 4) {
            for x in stride(from: 48, to: 160, by: 4) {
                largest = max(largest, abs(Int(sampleRGBA(a, x: x, y: y).r) - Int(sampleRGBA(b, x: x, y: y).r)))
            }
        }
        #expect(largest <= 2)
    }

    @Test("Pixelate redaction renders repeated block pixels")
    func pixelateRedactionRendersBlockPixels() throws {
        let source = try makeHorizontalGradientImage(width: 16, height: 16)
        let redaction = PixelateObject(
            rect: CGRect(x: 0, y: 0, width: 16, height: 16),
            blockSize: 4,
            mode: .pixelate
        )

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))

        #expect(sampleRGBA(rendered, x: 1, y: 8) == sampleRGBA(rendered, x: 6, y: 8))
        #expect(sampleRGBA(rendered, x: 1, y: 8) != sampleRGBA(rendered, x: 10, y: 8))
    }

    @Test("Pixelate samples the selected top-left source region")
    func pixelateSamplesSelectedTopLeftSourceRegion() throws {
        let source = try makeQuadrantImage(width: 16, height: 16)
        let redaction = PixelateObject(
            rect: CGRect(x: 0, y: 0, width: 8, height: 8),
            blockSize: 4,
            mode: .pixelate
        )

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        let sampled = sampleRGBA(rendered, x: 3, y: 3)

        #expect(sampled.r > 200)
        #expect(sampled.b < 80)
    }

    @Test("Pixelate samples the selected top-right source region")
    func pixelateSamplesSelectedTopRightSourceRegion() throws {
        let source = try makeQuadrantImage(width: 16, height: 16)
        let redaction = PixelateObject(
            rect: CGRect(x: 8, y: 0, width: 8, height: 8),
            blockSize: 4,
            mode: .pixelate
        )

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        let sampled = sampleRGBA(rendered, x: 11, y: 3)

        #expect(sampled.g > 180)
        #expect(sampled.r < 100)
        #expect(sampled.b < 100)
    }

    @Test("Pixelate draws inside the selected region in a flipped scaled canvas")
    func pixelateDrawsInsideSelectedRegionInFlippedScaledCanvas() throws {
        let source = try makeQuadrantImage(width: 16, height: 16)
        let redaction = PixelateObject(
            rect: CGRect(x: 8, y: 0, width: 8, height: 8),
            blockSize: 4,
            mode: .pixelate
        )

        let rendered = try #require(renderFlippedCanvas(source: source, objects: [redaction], zoomScale: 2))
        let sampled = sampleRGBA(rendered, x: 22, y: 6)

        #expect(sampled.g > 180)
        #expect(sampled.r < 100)
        #expect(sampled.b < 100)
    }

    @Test("Blur caches a downsampled image while rendering full target region")
    func blurUsesDownsampledCacheImage() throws {
        let source = try makeSplitImage(width: 240, height: 160)
        let redaction = PixelateObject(
            rect: CGRect(x: 20, y: 20, width: 200, height: 120),
            blockSize: 12,
            mode: .blur
        )

        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        #expect(rendered.width == 240)
        #expect(rendered.height == 160)

        let cached = try #require(redaction.cachedRedactedImage)
        #expect(cached.width > 0)
        #expect(cached.height > 0)
        #expect(cached.width <= 200 / 4)
        #expect(cached.height <= 120 / 4)
        #expect(redaction.cachedCropRect == CGRect(x: 20, y: 20, width: 200, height: 120))
        // Exterior pixels stay untouched.
        #expect(sampleRGBA(rendered, x: 5, y: 5) == sampleRGBA(source, x: 5, y: 5))
        // Boundary inside the blur region blends white and black halves.
        let seam = sampleRGBA(rendered, x: 120, y: 80)
        #expect(seam.r > 20 && seam.r < 235)
    }

    @Test("Pixelate and blur normalize sub-pixel cropRect jitter to hit cache")
    func subPixelCropRectJitterHitsCache() throws {
        let source = try makeHorizontalGradientImage(width: 128, height: 128)
        for mode in [RedactionMode.pixelate, RedactionMode.blur] {
            let redaction = PixelateObject(
                rect: CGRect(x: 16.1, y: 24.2, width: 64.1, height: 48.2),
                blockSize: 8,
                mode: mode
            )
            let firstRender = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
            #expect(firstRender.width == 128)
            #expect(firstRender.height == 128)
            let firstCached = try #require(redaction.cachedRedactedImage)
            #expect(redaction.cachedCropRect == CGRect(x: 16, y: 24, width: 64, height: 48))

            // Jitter within ±0.4 px should normalize to the exact same integer pixel rect and reuse cache.
            redaction.rect = CGRect(x: 16.4, y: 23.8, width: 63.9, height: 48.3)
            _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
            let secondCached = try #require(redaction.cachedRedactedImage)
            #expect(firstCached === secondCached)

            // Moving by >= 1 integer pixel must miss and regenerate cache.
            redaction.rect = CGRect(x: 20, y: 24, width: 64, height: 48)
            _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
            let movedCached = try #require(redaction.cachedRedactedImage)
            #expect(movedCached !== firstCached)
            #expect(redaction.cachedCropRect == CGRect(x: 20, y: 24, width: 64, height: 48))

            // Changing blockSize must miss and regenerate cache.
            redaction.blockSize = 16
            _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
            let resizedBlockCached = try #require(redaction.cachedRedactedImage)
            #expect(resizedBlockCached !== movedCached)
        }
    }

    @Test("Releasing a crop only evicts its own exact or slider entries and preserves render snapshots")
    func releaseCachedSourceImageByIdentity() throws {
        let source = try makeSplitImage(width: 128, height: 96)
        let other = try makeSplitImage(width: 128, height: 96)
        let context = try makeBitmapContext(width: 128, height: 96)
        let redaction = PixelateObject(rect: CGRect(x: 20, y: 10, width: 80, height: 60), mode: .blur)
        redaction.renderWithSource(in: context, sourceImage: source)
        let exact = try #require(redaction.cachedRedactedImage)
        let snapshot = try #require(redaction.copyForRendering() as? PixelateObject)
        redaction.renderWithSource(in: context, sourceImage: other, isAdjustingIntensity: true)
        #expect(redaction.blurFilterInvocationCount == 2)

        redaction.releaseCachedSourceImage(other)
        #expect(redaction.cachedRedactedImage === exact)
        redaction.renderWithSource(in: context, sourceImage: other, isAdjustingIntensity: true)
        #expect(redaction.blurFilterInvocationCount == 3)

        redaction.releaseCachedSourceImage(source)
        #expect(redaction.cachedRedactedImage == nil)
        #expect(snapshot.cachedRedactedImage === exact)
        redaction.renderWithSource(in: context, sourceImage: other, isAdjustingIntensity: true)
        #expect(redaction.blurFilterInvocationCount == 3)
        redaction.renderWithSource(in: context, sourceImage: source)
        #expect(redaction.blurFilterInvocationCount == 4)
    }

    @Test("Interactive blur drag and resize runs CIGaussianBlur once and renders without black edges")
    func interactiveBlurReusesPreblurredBackdropWithoutBlackEdges() throws {
        let source = try makeSplitImage(width: 240, height: 160)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }

        let redaction = PixelateObject(
            rect: CGRect(x: 80, y: 20, width: 80, height: 60),
            blockSize: 12,
            mode: .blur
        )

        // First interactive frame populates the pre-blurred full backdrop (1 blur execution).
        let first = try #require(renderFlippedCanvas(
            source: source,
            objects: [redaction],
            zoomScale: 1,
            isInteractive: true
        ))
        #expect(redaction.blurFilterInvocationCount == 1)
        #expect(redaction.cachedRedactedImage == nil)

        // Continuous moves and resizes across many frames must incur 0 additional blur executions.
        let frames: [CGRect] = [
            CGRect(x: 81, y: 20, width: 80, height: 60),
            CGRect(x: 85, y: 24, width: 84, height: 64),
            CGRect(x: 92, y: 30, width: 96, height: 72),
            CGRect(x: 60, y: 40, width: 120, height: 80),
            CGRect(x: 0, y: 0, width: 140, height: 100),
            CGRect(x: 70, y: 30, width: 100, height: 90),
        ]
        var lastRendered = first
        for rect in frames {
            redaction.rect = rect
            lastRendered = try #require(renderFlippedCanvas(
                source: source,
                objects: [redaction],
                zoomScale: 1,
                isInteractive: true
            ))
        }
        #expect(redaction.blurFilterInvocationCount == 1)

        // Output inside the blur box blends across the vertical white/black seam,
        // while exterior pixels remain untouched.
        let seam = sampleRGBA(lastRendered, x: 120, y: 75)
        #expect(seam.a == 255)
        #expect(seam.r > 20 && seam.r < 235)
        #expect(sampleRGBA(lastRendered, x: 5, y: 5) == sampleRGBA(source, x: 5, y: 5))

        // Another blur object on the same source & blockSize reuses the shared pre-blurred backdrop.
        let second = PixelateObject(
            rect: CGRect(x: 40, y: 40, width: 100, height: 60),
            blockSize: 12,
            mode: .blur
        )
        _ = try #require(renderFlippedCanvas(
            source: source,
            objects: [second],
            zoomScale: 1,
            isInteractive: true
        ))
        #expect(second.blurFilterInvocationCount == 0)

        // Verify no black fringe on bright edge pixels (including canvas border).
        let brightSource = try makeSolidImage(width: 160, height: 120, rgba: .white)
        defer { PixelateObject.clearInteractiveBlurCache(for: brightSource) }
        let edgeBlur = PixelateObject(
            rect: CGRect(x: 0, y: 0, width: 80, height: 60),
            blockSize: 12,
            mode: .blur
        )
        let brightRendered = try #require(renderFlippedCanvas(
            source: brightSource,
            objects: [edgeBlur],
            zoomScale: 1,
            isInteractive: true
        ))
        for point in [(0, 0), (79, 0), (0, 59), (79, 59), (40, 30)] {
            let px = sampleRGBA(brightRendered, x: point.0, y: point.1)
            #expect(px.a == 255)
            #expect(px.r >= 245 && px.g >= 245 && px.b >= 245)
        }

        // Settling / exporting (non-interactive) builds the exact cropped blur cache.
        _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        #expect(redaction.blurFilterInvocationCount == 2)
        #expect(redaction.cachedCropRect == CGRect(x: 70, y: 30, width: 100, height: 90))
    }

    @Test("Interactive blur pre-rendered backdrop cache stays bounded by LRU capacity")
    func interactiveBlurCacheIsBounded() throws {
        let cap = PixelateObject.maxInteractiveBlurCacheEntries
        var sources: [CGImage] = []
        defer {
            for src in sources {
                PixelateObject.clearInteractiveBlurCache(for: src)
            }
        }

        for i in 0..<(cap + 3) {
            let shade = CGFloat(i + 1) / CGFloat(cap + 4)
            let src = try makeSolidImage(width: 96, height: 96, red: shade, green: shade, blue: shade)
            sources.append(src)
            let obj = PixelateObject(
                rect: CGRect(x: 10, y: 10, width: 40, height: 40),
                blockSize: 8,
                mode: .blur
            )
            _ = try #require(renderFlippedCanvas(source: src, objects: [obj], zoomScale: 1, isInteractive: true))
            #expect(PixelateObject.interactiveBlurCacheCount <= cap)
        }
    }

    @Test("copy() stays bitmap-free for undo stacks while copyForRendering() reuses exact cache")
    func copyAndCopyForRenderingCacheSeparation() throws {
        let source = try makeSplitImage(width: 200, height: 160)
        let original = PixelateObject(
            rect: CGRect(x: 20, y: 20, width: 120, height: 80),
            blockSize: 12,
            mode: .blur
        )

        _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [original]))
        let cached = try #require(original.cachedRedactedImage)
        #expect(original.blurFilterInvocationCount == 1)

        // Regular copy() must NOT retain bitmap cache so undo stacks stay small.
        let undoCopy = try #require(original.copy() as? PixelateObject)
        #expect(undoCopy.cachedRedactedImage == nil)

        // copyForRendering() carries forward the exact cached image when parameters match.
        let renderCopy = try #require(original.copyForRendering() as? PixelateObject)
        #expect(renderCopy.cachedRedactedImage === cached)
        _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [renderCopy]))
        #expect(renderCopy.blurFilterInvocationCount == 0)

        // Mutating blockSize / mode / rect prevents copyForRendering() from carrying stale cache.
        original.blockSize = 20
        let staleBlockCopy = try #require(original.copyForRendering() as? PixelateObject)
        #expect(staleBlockCopy.cachedRedactedImage == nil)

        original.blockSize = 12
        original.rect = CGRect(x: 40, y: 20, width: 120, height: 80)
        let staleRectCopy = try #require(original.copyForRendering() as? PixelateObject)
        #expect(staleRectCopy.cachedRedactedImage == nil)
    }

    @Test("Intensity slider scrubbing quantizes local blur without populating full-image cache or leaking into export")
    func intensitySliderScrubbingUsesLocalQuantizedPreviewOnly() throws {
        let source = try makeSplitImage(width: 240, height: 160)
        PixelateObject.clearInteractiveBlurCache()
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }

        let blur = PixelateObject(
            rect: CGRect(x: 40, y: 30, width: 120, height: 80),
            blockSize: 12,
            mode: .blur
        )

        // Scrubbing within the same quantized bucket (12 -> 13) reuses preview with 1 local blur and 0 full-image preblurs.
        for step in [CGFloat(12), 13] {
            blur.blockSize = step
            let ctx = try makeBitmapContext(width: 240, height: 160)
            ctx.translateBy(x: 0, y: 160)
            ctx.scaleBy(x: 1, y: -1)
            blur.renderWithSource(in: ctx, sourceImage: source, isInteractive: false, isAdjustingIntensity: true)
        }
        #expect(PixelateObject.interactiveBlurCacheCount == 0)
        #expect(blur.blurFilterInvocationCount == 1)
        // Exact cache remains empty and never leaks approximate slider previews into copyForRendering().
        #expect(blur.cachedRedactedImage == nil)
        let renderSnapshot = try #require(blur.copyForRendering() as? PixelateObject)
        #expect(renderSnapshot.cachedRedactedImage == nil)

        // Settling on release computes the exact cache for blockSize 13.
        _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [blur]))
        #expect(blur.cachedRedactedImage != nil)
        #expect(blur.blurFilterInvocationCount == 2)
    }

    @Test("Pixelate intensity slider renders exact block sizes without 4px quantization jumps")
    func pixelateIntensitySliderAvoids4pxQuantization() throws {
        let source = try makeHorizontalGradientImage(width: 192, height: 128)
        let pixelate = PixelateObject(
            rect: CGRect(x: 0, y: 0, width: 192, height: 128),
            blockSize: 6,
            mode: .pixelate
        )

        func renderSliderStep(_ blockSize: CGFloat) throws -> CGImage {
            pixelate.blockSize = blockSize
            let ctx = try makeBitmapContext(width: 192, height: 128)
            ctx.translateBy(x: 0, y: 128)
            ctx.scaleBy(x: 1, y: -1)
            pixelate.renderWithSource(in: ctx, sourceImage: source, isInteractive: false, isAdjustingIntensity: true)
            return try #require(ctx.makeImage())
        }

        // Block sizes 6 and 8 would both quantize to 8 under 4px quantization.
        // In `.pixelate` mode they must produce distinct exact downsampled grids.
        _ = try renderSliderStep(6)
        let cached6 = try #require(pixelate.cachedRedactedImage)
        _ = try renderSliderStep(8)
        let cached8 = try #require(pixelate.cachedRedactedImage)

        #expect(cached6 !== cached8)
        #expect(cached6.width > cached8.width)
        #expect(cached6.height > cached8.height)
    }

    @Test("Interactive blur cache enforces byte budget by evicting oldest entries")
    @MainActor
    func interactiveBlurCacheEnforcesByteBudget() throws {
        let previousLimit = PixelateObject.maxInteractiveBlurCacheBytes
        PixelateObject.clearInteractiveBlurCache()
        defer {
            PixelateObject.maxInteractiveBlurCacheBytes = previousLimit
            PixelateObject.clearInteractiveBlurCache()
        }

        // Each 160x160 RGBA8 source is ~102 KiB; cap budget at 180 KiB so only 1 distinct source fits.
        PixelateObject.maxInteractiveBlurCacheBytes = 180 * 1024

        let src1 = try makeSolidImage(width: 160, height: 160, rgba: .red)
        let src2 = try makeSolidImage(width: 160, height: 160, rgba: .green)
        let src3 = try makeSolidImage(width: 160, height: 160, rgba: .blue)

        for src in [src1, src2, src3] {
            let obj = PixelateObject(rect: CGRect(x: 10, y: 10, width: 60, height: 60), blockSize: 8, mode: .blur)
            _ = try #require(renderFlippedCanvas(source: src, objects: [obj], zoomScale: 1, isInteractive: true))
            #expect(PixelateObject.interactiveBlurCacheCount == 1)
            #expect(PixelateObject.interactiveBlurCacheBytes <= PixelateObject.maxInteractiveBlurCacheBytes)
        }
    }

    enum CacheClear: CaseIterable {
        case image, identifier, all
    }

    @Test("Only matching prewarms are discarded when a source closes", arguments: CacheClear.allCases)
    func clearWhilePrewarming(_ clear: CacheClear) throws {
        let first = try makeSplitImage(width: 128, height: 96)
        let second = try makeSplitImage(width: 128, height: 96)
        defer {
            PixelateObject.clearInteractiveBlurCache(for: first)
            PixelateObject.clearInteractiveBlurCache(for: second)
        }

        // Registration is synchronous. Hold the jobs until the clear has completed.
        let queue = DispatchQueue(label: "redaction.prewarm.clear")
        queue.suspend()
        PixelateObject.prewarmInteractiveCache(for: first, blockSize: 8, mode: .pixelate, on: queue)
        PixelateObject.prewarmInteractiveCache(for: first, blockSize: 8, mode: .blur, on: queue)
        PixelateObject.prewarmInteractiveCache(for: second, blockSize: 8, mode: .pixelate, on: queue)
        switch clear {
        case .image: PixelateObject.clearInteractiveBlurCache(for: first)
        case .identifier: PixelateObject.clearInteractiveBlurCache(sourceIdentifier: ObjectIdentifier(first))
        case .all: PixelateObject.clearInteractiveBlurCache()
        }
        queue.resume()
        queue.sync {}

        let firstMosaic = try firstDragFilterCount(for: first, mode: .pixelate)
        let firstBlur = try firstDragFilterCount(for: first, mode: .blur)
        let secondMosaic = try firstDragFilterCount(for: second, mode: .pixelate)
        #expect(firstMosaic == 1)
        #expect(firstBlur == 1)
        #expect(secondMosaic == (clear == .all ? 1 : 0))
    }

    @Test("Finishing a revoked prewarm cannot consume a replacement for the same source and filter")
    func clearingPrewarmAllowsImmediateReplacement() throws {
        let source = try makeSplitImage(width: 128, height: 96)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }
        let old = DispatchQueue(label: "redaction.prewarm.old")
        let replacement = DispatchQueue(label: "redaction.prewarm.replacement")
        old.suspend()
        replacement.suspend()
        PixelateObject.prewarmInteractiveCache(for: source, blockSize: 8, mode: .pixelate, on: old)
        PixelateObject.clearInteractiveBlurCache(for: source)
        let countAfterClear = PixelateObject.interactiveBlurCacheCount
        PixelateObject.prewarmInteractiveCache(for: source, blockSize: 8, mode: .pixelate, on: replacement)
        old.resume()
        old.sync {}
        let countAfterOldJob = PixelateObject.interactiveBlurCacheCount
        replacement.resume()
        replacement.sync {}

        #expect(countAfterOldJob == countAfterClear)
        let firstDrag = try firstDragFilterCount(for: source, mode: .pixelate)
        #expect(firstDrag == 0)
    }

    private func firstDragFilterCount(for source: CGImage, mode: RedactionMode) throws -> Int {
        let redaction = PixelateObject(rect: CGRect(x: 20, y: 10, width: 80, height: 60), blockSize: 8, mode: mode)
        let context = try makeBitmapContext(width: source.width, height: source.height)
        redaction.renderWithSource(in: context, sourceImage: source, isInteractive: true)
        return redaction.pixelateFilterInvocationCount + redaction.blurFilterInvocationCount
    }

    @Test("Interactive pixelate drag reuses cached full-source mosaic and async prewarm avoids first-frame miss")
    func interactivePixelateCacheAndAsyncPrewarm() async throws {
        let source = try makeQuadrantImage(width: 160, height: 160)
        PixelateObject.clearInteractiveBlurCache(for: source)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }

        // Prewarm off-main-thread before dragging.
        PixelateObject.prewarmInteractiveCache(for: source, blockSize: 8, mode: .pixelate)
        let warmed = try await waitUntil(timeout: .seconds(2), pollInterval: .milliseconds(10)) {
            PixelateObject.interactiveBlurCacheCount > 0
        }
        #expect(warmed)
        #expect(PixelateObject.interactiveBlurCacheCount >= 1)

        let redaction = PixelateObject(
            rect: CGRect(x: 10, y: 10, width: 60, height: 60),
            blockSize: 8,
            mode: .pixelate
        )

        // Interactive drag frames hit the prewarmed cache with 0 filter executions.
        for x in stride(from: 10, through: 90, by: 20) {
            redaction.rect = CGRect(x: x, y: 10, width: 60, height: 60)
            _ = try #require(renderFlippedCanvas(
                source: source,
                objects: [redaction],
                zoomScale: 1,
                isInteractive: true
            ))
        }
        #expect(redaction.pixelateFilterInvocationCount == 0)
        #expect(redaction.cachedRedactedImage == nil)

        // Settling (non-interactive) builds the exact cropped pixelate cache.
        _ = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        #expect(redaction.pixelateFilterInvocationCount == 1)
        #expect(redaction.cachedRedactedImage != nil)
    }

    @Test("Transparent filter samples cannot leave ink visible in exports, previews or the loupe",
          arguments: [RedactionMode.blur, .pixelate])
    func transparentInk(mode: RedactionMode) throws {
        let canvas = try makeBitmapContext(width: 64, height: 64)
        canvas.setFillColor(TestRGBA.white.cgColor)
        canvas.fill(CGRect(x: 25, y: 30, width: 1, height: 4))
        let image = try #require(canvas.makeImage())
        defer { PixelateObject.clearInteractiveBlurCache(for: image) }
        let rect = CGRect(x: 8, y: 8, width: 48, height: 48)
        let mask = PixelateObject(rect: rect, blockSize: 36, mode: mode)
        let result = try #require(AnnotationRenderer.render(sourceImage: image, objects: [mask]))
        #expect(sampleRGBA(image, x: 25, y: 32) == .white)
        #expect(sampleRGBA(result, x: 25, y: 32) == sampleRGBA(result, x: 26, y: 32))
        #expect(sampleRGBA(result, x: 25, y: 32).a == 255)
        #expect(sampleRGBA(result, x: 5, y: 32) == .clear)
        let loupe = LoupeObject(center: CGPoint(x: 25, y: 32), radius: 24)
        let zoom = try #require(AnnotationRenderer.render(sourceImage: image, objects: [mask, loupe]))
        #expect(sampleRGBA(zoom, x: 25, y: 32) == sampleRGBA(zoom, x: 30, y: 32))
        for (dragging, adjusting) in [(false, false), (true, false), (false, true)] {
            let overlay = try makeBitmapContext(width: 64, height: 64)
            overlay.translateBy(x: 0, y: 64)
            overlay.scaleBy(x: 1, y: -1)
            mask.renderWithSource(in: overlay, sourceImage: image, isInteractive: dragging, isAdjustingIntensity: adjusting)
            let drawn = try #require(overlay.makeImage())
            #expect(sampleRGBA(drawn, x: 25, y: 32).a == 255)
            #expect(sampleRGBA(drawn, x: 5, y: 32) == .clear)
        }
    }

    @Test("Partial alpha is obscured while an entirely empty crop stays transparent",
          arguments: [RedactionMode.blur, .pixelate])
    func transparentCropBoundaries(mode: RedactionMode) throws {
        let canvas = try makeBitmapContext(width: 257, height: 515)
        canvas.setFillColor(CGColor(gray: 1, alpha: 0.5))
        canvas.fill(CGRect(x: 0, y: 514, width: 1, height: 1))
        let source = try #require(canvas.makeImage())
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }
        let whole = CGRect(x: 0, y: 0, width: 257, height: 515)
        let mask = PixelateObject(rect: whole, blockSize: 48, mode: mode)
        let rendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [mask]))
        #expect(sampleRGBA(rendered, x: 0, y: 0).a == 255)
        #expect(sampleRGBA(rendered, x: 256, y: 514).a == 255)

        mask.rect = CGRect(x: 1, y: 0, width: 256, height: 515)
        let empty = try #require(AnnotationRenderer.render(sourceImage: source, objects: [mask]))
        #expect(maxChannelDifference(empty, source) == 0)
        let overlay = try makeBitmapContext(width: 257, height: 515)
        mask.renderWithSource(in: overlay, sourceImage: source, isInteractive: true)
        let preview = try #require(overlay.makeImage())
        #expect(sampleRGBA(preview, x: 120, y: 256) == .clear)

        let translucent = try makeSolidImage(width: 64, height: 64, rgba: TestRGBA(r: 255, g: 20, b: 30, a: 128))
        mask.rect = CGRect(x: 4, y: 4, width: 50, height: 50)
        let mixed = try #require(AnnotationRenderer.render(sourceImage: translucent, objects: [mask]))
        #expect(sampleRGBA(mixed, x: 24, y: 24).a == 255)
        #expect(sampleRGBA(mixed, x: 60, y: 60) == sampleRGBA(translucent, x: 60, y: 60))
    }

    @Test("Moving a transparent crop across one visible pixel checks all four edges and the source identity",
          arguments: [RedactionMode.blur, .pixelate])
    func movingSparseCrop(mode: RedactionMode) throws {
        let width = 521, height = 601
        let input = try makeBitmapContext(width: width, height: height)
        let clear = try #require(input.makeImage())
        let pixel = CGPoint(x: 246, y: 339)
        input.setFillColor(CGColor(gray: 1, alpha: 0.5))
        input.fill(CGRect(x: pixel.x, y: CGFloat(height) - 1 - pixel.y, width: 1, height: 1))
        let ink = try #require(input.makeImage())
        defer { PixelateObject.clearInteractiveBlurCache(for: ink) }
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        let mask = PixelateObject(rect: whole, blockSize: 48, mode: mode)
        let overlay = try makeBitmapContext(width: width, height: height)
        overlay.translateBy(x: 0, y: CGFloat(height))
        overlay.scaleBy(x: 1, y: -1)
        func check(_ rect: CGRect, source: CGImage) throws {
            overlay.clear(whole)
            mask.rect = rect
            mask.renderWithSource(in: overlay, sourceImage: source, isInteractive: true)
            let image = try #require(overlay.makeImage())
            let alpha = sampleRGBA(image, x: Int(rect.midX), y: Int(rect.midY)).a
            #expect(alpha == (source === ink && rect.contains(pixel) ? 255 : 0))
        }
        for empty in [
            CGRect(x: 0, y: 0, width: pixel.x, height: whole.height),
            CGRect(x: pixel.x + 1, y: 0, width: 240, height: whole.height),
            CGRect(x: 0, y: 0, width: whole.width, height: pixel.y),
            CGRect(x: 0, y: pixel.y + 1, width: whole.width, height: 255),
        ] {
            try check(whole, source: clear)
            try check(empty, source: ink)
            try check(empty.insetBy(dx: 1, dy: 1), source: ink)
            try check(empty.insetBy(dx: -1, dy: -1).intersection(whole), source: ink)
            try check(empty, source: ink)
            try check(whole, source: ink)
        }
    }

    @Test("ASTRA2-PKG-7: failed redaction generation fails closed with an opaque solid block in CPU, loupe, and interactive paths")
    func redactionFailureFailsClosedAndObscuresSourcePixels() throws {
        // Bright red source so any unredacted pixel leak is immediately visible.
        let source = try makeSolidImage(width: 120, height: 120, rgba: .red)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }

        for mode in [RedactionMode.blur, RedactionMode.pixelate] {
            let redaction = PixelateObject(
                rect: CGRect(x: 30, y: 30, width: 60, height: 60),
                blockSize: 12,
                mode: mode
            )
            redaction.redactedImageFactoryForTesting = { _, _, _, _ in nil }

            // 1. CPU render path must obscure interior pixels and leave exterior untouched.
            let cpuRendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
            let cpuInterior = sampleRGBA(cpuRendered, x: 60, y: 60)
            #expect(cpuInterior == .black)
            #expect(sampleRGBA(cpuRendered, x: 5, y: 5).r > 240)

            // 2. Loupe sampling the redacted region must also fail closed.
            let loupe = LoupeObject(center: CGPoint(x: 60, y: 60), radius: 24, magnification: 2)
            let loupeRendered = try #require(AnnotationRenderer.render(sourceImage: source, objects: [loupe, redaction]))
            let loupeInterior = sampleRGBA(loupeRendered, x: 60, y: 60)
            #expect(loupeInterior.r < 10 && loupeInterior.g < 10 && loupeInterior.b < 10 && loupeInterior.a == 255)
            #expect(sampleRGBA(loupeRendered, x: 5, y: 5).r > 240)

            // 3. Interactive drag/resize path must also fail closed.
            let interactiveRendered = try #require(renderFlippedCanvas(
                source: source,
                objects: [redaction],
                zoomScale: 1,
                isInteractive: true
            ))
            #expect(sampleRGBA(interactiveRendered, x: 60, y: 60) == .black)
        }

        // 4. Intensity-slider preview path (isAdjustingIntensity && .blur) must also fail closed.
        let sliderBlur = PixelateObject(
            rect: CGRect(x: 20, y: 20, width: 80, height: 80),
            blockSize: 16,
            mode: .blur
        )
        sliderBlur.redactedImageFactoryForTesting = { _, _, _, _ in nil }
        let ctx = try makeBitmapContext(width: 120, height: 120)
        ctx.translateBy(x: 0, y: 120)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setFillColor(TestRGBA.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        sliderBlur.renderWithSource(in: ctx, sourceImage: source, isInteractive: false, isAdjustingIntensity: true)
        let sliderImg = try #require(ctx.makeImage())
        #expect(sampleRGBA(sliderImg, x: 60, y: 60) == .black)
        #expect(sampleRGBA(sliderImg, x: 5, y: 5).r > 240)
    }
}

private func makeSplitImage(width: Int, height: Int) throws -> CGImage {
    let context = try makeBitmapContext(width: width, height: height)
    context.setFillColor(TestRGBA.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(TestRGBA.black.cgColor)
    context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
    return try #require(context.makeImage())
}

private func makeHorizontalGradientImage(width: Int, height: Int) throws -> CGImage {
    let context = try makeBitmapContext(width: width, height: height)
    for x in 0..<width {
        let gray = CGFloat(x) / CGFloat(max(1, width - 1))
        context.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
        context.fill(CGRect(x: x, y: 0, width: 1, height: height))
    }
    return try #require(context.makeImage())
}

private func makeQuadrantImage(width: Int, height: Int) throws -> CGImage {
    let context = try makeBitmapContext(width: width, height: height)
    context.setFillColor(TestRGBA.blue.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
    context.setFillColor(TestRGBA.black.cgColor)
    context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height / 2))
    context.setFillColor(TestRGBA.red.cgColor)
    context.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
    context.setFillColor(TestRGBA.green.cgColor)
    context.fill(CGRect(x: width / 2, y: height / 2, width: width / 2, height: height / 2))
    return try #require(context.makeImage())
}

private func renderFlippedCanvas(
    source: CGImage,
    objects: [any AnnotationObject],
    zoomScale: CGFloat,
    isInteractive: Bool = false
) -> CGImage? {
    let width = Int(CGFloat(source.width) * zoomScale)
    let height = Int(CGFloat(source.height) * zoomScale)
    guard let context = try? makeFlippedWhiteCanvas(width: width, height: height) else { return nil }
    context.scaleBy(x: zoomScale, y: zoomScale)

    let imageRect = CGRect(x: 0, y: 0, width: source.width, height: source.height)
    context.saveGState()
    context.translateBy(x: 0, y: CGFloat(source.height))
    context.scaleBy(x: 1, y: -1)
    context.draw(source, in: imageRect)
    context.restoreGState()

    for object in objects {
        if let pixelate = object as? PixelateObject {
            pixelate.renderWithSource(in: context, sourceImage: source, isInteractive: isInteractive)
        } else {
            object.render(in: context)
        }
    }

    return context.makeImage()
}

private func sampleRGBA(_ image: CGImage, x: Int, y: Int) -> TestRGBA {
    let px = samplePixel(image, x: x, y: y)
    return TestRGBA(r: px.r, g: px.g, b: px.b, a: px.a)
}
