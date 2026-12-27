// Packages/AnnotationKit/Sources/AnnotationKit/Objects/LoupeObject.swift
import CoreGraphics
import Foundation
import os
import Synchronization

/// A round magnifier that enlarges what lies under its center.
///
/// It never samples the screenshot by itself: `AnnotationRenderer.drawObjects` hands it
/// pixels that already include every redaction, so hidden content can't reappear enlarged.
public final class LoupeObject: AnnotationObject, TrackedAnnotationObject, @unchecked Sendable {
    public static let minimumRadius: CGFloat = 24
    /// The choices offered in the toolbars. The ends are also the allowed range.
    public static let magnifications: [CGFloat] = [1.5, 2, 3, 4]
    public static let defaultMagnification: CGFloat = 2

    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()
    private static let shadowColor = CGColor(gray: 0, alpha: 0.45)
    private static let glassFillColor = CGColor(gray: 0.14, alpha: 1)
    private static let innerRingColor = CGColor(gray: 1, alpha: 0.5)

    private struct GlassSpriteKey: Hashable {
        let radiusQuarterPx: Int
        let scaleHundredths: Int
    }

    private struct RingSpriteKey: Hashable {
        let radiusQuarterPx: Int
        let lineWidthQuarterPx: Int
        let colorRaw: String
        let opacityHundredths: Int
        let scaleHundredths: Int
    }

    private typealias Sprite = (image: CGImage, pad: CGFloat)

    // At a 512 px diameter each new radius would allocate two bitmaps over 1 MiB each.
    private static let directDrawingDiameter: CGFloat = 512

    // Each cache can hold a 2× sprite at the maximum cached radius. Apply the
    // same allowance to full-resolution composites before clipping them.
    private static let bitmapByteBudget = 16 * 1024 * 1024

    private struct SpriteCache<Key: Equatable & Sendable>: Sendable {
        private struct State: Sendable {
            var entries: [(key: Key, sprite: Sprite, bytes: Int)] = []
            var bytes = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        let countLimit: Int

        var bytes: Int { state.withLock { $0.bytes } }

        func sprite(for key: Key, render: () -> Sprite?) -> Sprite? {
            if let hit = state.withLock({ $0.entries.first { $0.key == key }?.sprite }) {
                return hit
            }

            // Draw outside the lock. Oversized images are still drawn at the requested precision.
            guard let sprite = render() else { return nil }
            let (cost, overflow) = sprite.image.bytesPerRow.multipliedReportingOverflow(by: sprite.image.height)
            guard !overflow, cost > 0, cost <= bitmapByteBudget else { return sprite }
            state.withLock { state in
                guard !state.entries.contains(where: { $0.key == key }) else { return }
                while state.entries.count >= countLimit || state.bytes > bitmapByteBudget - cost {
                    state.bytes -= state.entries.removeFirst().bytes
                }
                state.entries.append((key, sprite, cost))
                state.bytes += cost
            }
            return sprite
        }
    }

    private static let glassSpriteCache = SpriteCache<GlassSpriteKey>(countLimit: 16)
    private static let ringSpriteCache = SpriteCache<RingSpriteKey>(countLimit: 24)

    internal static var cachedSpriteBytes: (glass: Int, ring: Int) {
        (glassSpriteCache.bytes, ringSpriteCache.bytes)
    }

    public let id = ObjectID()
    internal let spatialTag = AnnotationMutationTracker.allocateTag()
    private let _mutationRevision = Atomic<UInt64>(0)
    internal var lastCapturedDragSessionID: UInt64 = 0

    internal var mutationRevision: UInt64 {
        _mutationRevision.load(ordering: .relaxed)
    }

    @inline(__always)
    private func willMutate() {
        AnnotationMutationTracker.willMutate(self)
    }

    @inline(__always)
    private func didMutate() {
        _mutationRevision.wrappingAdd(1, ordering: .relaxed)
        AnnotationMutationTracker.didMutate(tag: spatialTag)
    }

    public var style: StrokeStyle {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var center: CGPoint {
        willSet { willMutate() }
        didSet { didMutate() }
    }
    public var radius: CGFloat {
        willSet { willMutate() }
        didSet {
            radius = Self.clampedRadius(radius)
            didMutate()
        }
    }
    public var magnification: CGFloat {
        willSet { willMutate() }
        didSet {
            magnification = Self.clampedMagnification(magnification)
            didMutate()
        }
    }

    public init(
        center: CGPoint,
        radius: CGFloat,
        magnification: CGFloat = LoupeObject.defaultMagnification,
        style: StrokeStyle = StrokeStyle()
    ) {
        self.center = center
        self.radius = Self.clampedRadius(radius)
        self.magnification = Self.clampedMagnification(magnification)
        self.style = style
    }

    private static func clampedRadius(_ value: CGFloat) -> CGFloat {
        max(minimumRadius, value)
    }

    private static func clampedMagnification(_ value: CGFloat) -> CGFloat {
        min(max(value, magnifications.first!), magnifications.last!)
    }

    private var circle: CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    public var bounds: CGRect {
        circle.insetBy(dx: -style.lineWidth / 2, dy: -style.lineWidth / 2)
    }

    /// Whole pixels needed to fill the circle, with room for interpolation at the edge.
    public var sampleRect: CGRect {
        let half = radius / magnification + 2
        return CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2).integral
    }

    /// Keep the original bitmap geometry for ordinary samples to preserve
    /// Quartz's interpolation and color conversion at the edges of a crop.
    func sampleRect(visibleIn clip: CGRect) -> CGRect {
        let visible = circle.intersection(clip)
        guard !visible.isEmpty else { return .null }
        let full = sampleRect
        guard visible != circle, full.width * full.height * 4 > CGFloat(Self.bitmapByteBudget) else { return full }
        let source = CGRect(
            x: center.x + (visible.minX - center.x) / magnification,
            y: center.y + (visible.minY - center.y) / magnification,
            width: visible.width / magnification,
            height: visible.height / magnification
        )
        // In addition to the two-pixel interpolation margin, keep 16 source
        // rows on either side to avoid changing the outer Display P3 scanlines.
        let extraRows: CGFloat = 16
        return source.insetBy(dx: -2, dy: -(2 + extraRows)).integral.intersection(full)
    }

    public func hitTest(point: CGPoint, threshold: CGFloat) -> Bool {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let limit = radius + threshold
        return dx * dx + dy * dy <= limit * limit
    }

    /// Without pixels to enlarge, only the dark glass and its ring are drawn.
    public func render(in ctx: CGContext) {
        render(in: ctx, isInteractive: false)
    }

    func render(in ctx: CGContext, isInteractive: Bool) {
        let preview = isInteractive && deviceDiameter(in: ctx) >= Self.directDrawingDiameter
        drawGlass(in: ctx, preview: preview)
        drawRing(in: ctx, preview: preview)
    }

    private func deviceDiameter(in ctx: CGContext) -> CGFloat {
        let ctm = ctx.ctm
        return radius * 2 * hypot(ctm.a, ctm.b)
    }

    /// Draws the magnifier. `sourceOrigin` is where the top-left corner of `sourceImage` sits
    /// in image coordinates. Like the other objects, this expects a flipped context.
    /// During live drags, large loupes draw the base and ring directly and defer the shadow
    /// until the canvas redraws the settled object. The largest previews show individual source pixels.
    public func renderWithSource(
        in ctx: CGContext,
        sourceImage: CGImage,
        sourceOrigin: CGPoint = .zero,
        isInteractive: Bool = false
    ) {
        let previewDiameter = isInteractive ? deviceDiameter(in: ctx) : 0
        let preview = previewDiameter >= Self.directDrawingDiameter
        drawGlass(in: ctx, preview: preview)

        ctx.saveGState()
        ctx.addEllipse(in: circle)
        ctx.clip()
        if previewDiameter >= 1024 {
            ctx.interpolationQuality = .none
        } else {
            ctx.interpolationQuality = isInteractive ? .medium : .high
        }
        // Scaling the whole image around `center` keeps proportions right past its edges too.
        let height = CGFloat(sourceImage.height) * magnification
        ctx.translateBy(
            x: center.x + (sourceOrigin.x - center.x) * magnification,
            y: center.y + (sourceOrigin.y - center.y) * magnification + height
        )
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(sourceImage, in: CGRect(
            x: 0, y: 0, width: CGFloat(sourceImage.width) * magnification, height: height
        ))
        ctx.restoreGState()

        drawRing(in: ctx, preview: preview)
    }

    private static func rasterizeGlassSprite(
        radius: CGFloat,
        scale: CGFloat
    ) -> Sprite? {
        guard radius > 0, radius.isFinite else { return nil }
        // Shadow blur is 10 user-space units (10 * scale device pixels); 24 units clears >99.9% of Gaussian tail.
        let pad: CGFloat = 24
        let logicalSpan = (radius + pad) * 2
        guard logicalSpan > 0, logicalSpan.isFinite else { return nil }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let pixelSpan = max(1, Int((logicalSpan * safeScale).rounded(.up)))
        guard let spriteCtx = CGContext(
            data: nil,
            width: pixelSpan,
            height: pixelSpan,
            bitsPerComponent: 8,
            bytesPerRow: pixelSpan * 4,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let actualScale = CGFloat(pixelSpan) / logicalSpan
        spriteCtx.scaleBy(x: actualScale, y: actualScale)
        spriteCtx.setShadow(offset: .zero, blur: 10 * actualScale, color: Self.shadowColor)
        spriteCtx.setFillColor(Self.glassFillColor)
        spriteCtx.fillEllipse(in: CGRect(x: pad, y: pad, width: radius * 2, height: radius * 2))
        guard let image = spriteCtx.makeImage() else { return nil }
        return (image, pad)
    }

    private static func rasterizeRingSprite(
        radius: CGFloat,
        style: StrokeStyle,
        scale: CGFloat
    ) -> Sprite? {
        guard radius > 0, radius.isFinite else { return nil }
        let pad: CGFloat = ceil(style.lineWidth * 0.5) + 3
        let logicalSpan = (radius + pad) * 2
        guard logicalSpan > 0, logicalSpan.isFinite else { return nil }

        let safeScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let pixelSpan = max(1, Int((logicalSpan * safeScale).rounded(.up)))
        guard let spriteCtx = CGContext(
            data: nil,
            width: pixelSpan,
            height: pixelSpan,
            bitsPerComponent: 8,
            bytesPerRow: pixelSpan * 4,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let actualScale = CGFloat(pixelSpan) / logicalSpan
        spriteCtx.scaleBy(x: actualScale, y: actualScale)
        let localCircle = CGRect(x: pad, y: pad, width: radius * 2, height: radius * 2)
        spriteCtx.setStrokeColor(Self.innerRingColor)
        spriteCtx.setLineWidth(0.5)
        let inset = min(style.lineWidth / 2 + 0.25, radius)
        spriteCtx.strokeEllipse(in: localCircle.insetBy(dx: inset, dy: inset))
        spriteCtx.setAlpha(style.opacity)
        spriteCtx.setStrokeColor(style.color.cgColor)
        spriteCtx.setLineWidth(style.lineWidth)
        spriteCtx.strokeEllipse(in: localCircle)
        guard let image = spriteCtx.makeImage() else { return nil }
        return (image, pad)
    }

    private static func cachedGlassSprite(radius: CGFloat, scale: CGFloat) -> Sprite? {
        guard radius > 0, radius <= 400, scale >= 0.25, scale <= 4 else { return nil }
        let key = GlassSpriteKey(
            radiusQuarterPx: Int((radius * 4).rounded()),
            scaleHundredths: Int((scale * 100).rounded())
        )
        return glassSpriteCache.sprite(for: key) {
            rasterizeGlassSprite(radius: radius, scale: scale)
        }
    }

    private static func cachedRingSprite(radius: CGFloat, style: StrokeStyle, scale: CGFloat) -> Sprite? {
        guard radius > 0, radius <= 400, scale >= 0.25, scale <= 4 else { return nil }
        let key = RingSpriteKey(
            radiusQuarterPx: Int((radius * 4).rounded()),
            lineWidthQuarterPx: Int((style.lineWidth * 4).rounded()),
            colorRaw: style.color.rawValue,
            opacityHundredths: Int((style.opacity * 100).rounded()),
            scaleHundredths: Int((scale * 100).rounded())
        )
        return ringSpriteCache.sprite(for: key) {
            rasterizeRingSprite(radius: radius, style: style, scale: scale)
        }
    }

    /// The soft shadow, and the dark base seen where the circle reaches past the image.
    private func drawGlass(in ctx: CGContext, preview: Bool) {
        let ctm = ctx.ctm
        let scale = (ctm.a * ctm.a + ctm.b * ctm.b).squareRoot()
        let isAxisAligned = abs(ctm.b) < 1e-4 && abs(ctm.c) < 1e-4
            && abs(abs(ctm.a) - abs(ctm.d)) < 0.01
        if !preview, isAxisAligned, let sprite = Self.cachedGlassSprite(radius: radius, scale: scale) {
            ctx.draw(sprite.image, in: circle.insetBy(dx: -sprite.pad, dy: -sprite.pad))
            return
        }

        ctx.saveGState()
        if !preview {
            // Shadows ignore the context's scale, so apply it here to match any zoom level.
            ctx.setShadow(offset: .zero, blur: 10 * scale, color: Self.shadowColor)
        }
        ctx.setFillColor(Self.glassFillColor)
        ctx.fillEllipse(in: circle)
        ctx.restoreGState()
    }

    private func drawRing(in ctx: CGContext, preview: Bool) {
        let ctm = ctx.ctm
        let scale = (ctm.a * ctm.a + ctm.b * ctm.b).squareRoot()
        let isAxisAligned = abs(ctm.b) < 1e-4 && abs(ctm.c) < 1e-4
            && abs(abs(ctm.a) - abs(ctm.d)) < 0.01
        if !preview, isAxisAligned, let sprite = Self.cachedRingSprite(radius: radius, style: style, scale: scale) {
            ctx.draw(sprite.image, in: circle.insetBy(dx: -sprite.pad, dy: -sprite.pad))
            return
        }

        ctx.saveGState()
        ctx.setStrokeColor(Self.innerRingColor)
        ctx.setLineWidth(0.5)
        let inset = min(style.lineWidth / 2 + 0.25, radius)
        ctx.strokeEllipse(in: circle.insetBy(dx: inset, dy: inset))
        ctx.setAlpha(style.opacity)
        ctx.setStrokeColor(style.color.cgColor)
        ctx.setLineWidth(style.lineWidth)
        ctx.strokeEllipse(in: circle)
        ctx.restoreGState()
    }

    public func move(by delta: CGSize) {
        center = CGPoint(x: center.x + delta.width, y: center.y + delta.height)
    }

    public func copy() -> any AnnotationObject {
        LoupeObject(center: center, radius: radius, magnification: magnification, style: style)
    }
}
