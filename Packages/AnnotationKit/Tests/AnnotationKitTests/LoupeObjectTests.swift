import CapsoTestSupport
import CoreGraphics
import Testing
@testable import AnnotationKit

@Suite("Loupe object")
struct LoupeObjectTests {
    private final class SampleProbe: AnnotationObject, @unchecked Sendable {
        let id = ObjectID()
        var style = StrokeStyle()
        var bounds: CGRect
        var canvases: [CGSize] = []

        init(bounds: CGRect) { self.bounds = bounds }

        func render(in context: CGContext) {
            canvases.append(CGSize(width: context.width, height: context.height))
        }

        func hitTest(point: CGPoint, threshold: CGFloat) -> Bool { false }
        func move(by delta: CGSize) { bounds = bounds.offsetBy(dx: delta.width, dy: delta.height) }
        func copy() -> any AnnotationObject { SampleProbe(bounds: bounds) }
    }

    private let white = TestRGBA.white.cgColor
    private let red = TestRGBA.red.cgColor
    private let green = TestRGBA.green.cgColor

    /// An image with filled rects given in top-left coordinates.
    private func image(
        _ width: Int, _ height: Int, _ rects: [(CGRect, CGColor)], colorSpace: CGColorSpace? = nil
    ) throws -> CGImage {
        let ctx = try makeBitmapContext(width: width, height: height, colorSpace: colorSpace)
        ctx.setFillColor(white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (rect, color) in rects {
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
        }
        return try #require(ctx.makeImage())
    }

    /// Rows from the top.
    private func pixels(_ image: CGImage) throws -> [[TestRGBA]] {
        let ctx = try makeBitmapContext(width: image.width, height: image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).map { y in
            (0..<image.width).map { x in
                let i = (y * image.width + x) * 4
                return TestRGBA(r: bytes[i], g: bytes[i + 1], b: bytes[i + 2], a: bytes[i + 3])
            }
        }
    }

    private func render(_ source: CGImage, _ objects: [any AnnotationObject], expands: Bool = false) throws -> [[TestRGBA]] {
        try pixels(#require(AnnotationRenderer.render(sourceImage: source, objects: objects, expandsCanvas: expands)))
    }

    private func isReddish(_ pixel: TestRGBA) -> Bool { Int(pixel.r) > Int(pixel.g) + 8 }

    private func loupe(_ x: CGFloat, _ y: CGFloat, radius: CGFloat = 60, magnification: CGFloat = 2) -> LoupeObject {
        LoupeObject(center: CGPoint(x: x, y: y), radius: radius, magnification: magnification,
                    style: StrokeStyle(color: .blue, lineWidth: 3))
    }

    // MARK: - Model

    @Test("Radius and magnification stay within their limits")
    func limits() {
        let object = loupe(0, 0, radius: 1, magnification: 9)
        #expect(object.radius == 24)
        #expect(object.magnification == 4)
        object.radius = -5
        object.magnification = 0
        #expect(object.radius == 24)
        #expect(object.magnification == 1.5)
        #expect(LoupeObject(center: .zero, radius: 50).magnification == 2)
    }

    @Test("Bounds hold the circle and half its border")
    func bounds() {
        #expect(loupe(100, 80).bounds == CGRect(x: 38.5, y: 18.5, width: 123, height: 123))
    }

    @Test("Hit testing follows the circle, not its bounding box")
    func hitTest() {
        let object = loupe(100, 100)
        #expect(object.hitTest(point: CGPoint(x: 100, y: 100), threshold: 0))
        #expect(object.hitTest(point: CGPoint(x: 165, y: 100), threshold: 5))
        #expect(!object.hitTest(point: CGPoint(x: 166, y: 100), threshold: 5))
        #expect(!object.hitTest(point: CGPoint(x: 150, y: 150), threshold: 5))
    }

    @Test("A copy keeps every property and is independent")
    func copyAndMove() throws {
        let original = loupe(100, 80, radius: 45, magnification: 3)
        let copy = try #require(original.copy() as? LoupeObject)
        copy.move(by: CGSize(width: 10, height: -20))
        #expect(copy.id != original.id)
        #expect(copy.center == CGPoint(x: 110, y: 60))
        #expect(original.center == CGPoint(x: 100, y: 80))
        #expect(copy.radius == 45)
        #expect(copy.magnification == 3)
        #expect(copy.style.color == .blue)
        #expect(copy.style.lineWidth == 3)
    }

    @Test("M picks the loupe, and Shift doesn't constrain it")
    func tool() {
        #expect(AnnotationToolShortcut.tool(for: "m") == .loupe)
        #expect(AnnotationToolShortcut.displayKey(for: .loupe) == "M")
        #expect(AnnotationDragConstraint.kind(for: .loupe) == .none)
    }

    // MARK: - Sampling

    @Test("Content grows around the center by the magnification", arguments: LoupeObject.magnifications)
    func magnifiesAroundTheCenter(magnification: CGFloat) throws {
        let source = try image(200, 200, [(CGRect(x: 94, y: 96, width: 12, height: 8), red)])
        let rows = try render(source, [loupe(100, 100, magnification: magnification)])
        let red = TestRGBA.red
        let halfWidth = Int(6 * magnification), halfHeight = Int(4 * magnification)
        for (x, y) in [(100 - halfWidth + 2, 100), (99 + halfWidth - 2, 100), (100, 100 - halfHeight + 2), (100, 99 + halfHeight - 2)] {
            #expect(rows[y][x] == red, "\(x), \(y)")
        }
        for (x, y) in [(100 - halfWidth - 3, 100), (99 + halfWidth + 3, 100), (100, 100 - halfHeight - 3), (100, 99 + halfHeight + 3)] {
            #expect(!isReddish(rows[y][x]), "\(x), \(y)")
        }
    }

    @Test("Enlarged content is neither upside down nor mirrored")
    func orientation() throws {
        let source = try image(200, 200, [
            (CGRect(x: 90, y: 85, width: 20, height: 10), red),
            (CGRect(x: 80, y: 95, width: 10, height: 10), green),
        ])
        let rows = try render(source, [loupe(100, 100)])
        #expect(rows[80][100] == .red)
        #expect(rows[120][100] == .white)
        #expect(rows[100][70] == .green)
        #expect(rows[100][130] == .white)
    }

    @Test("At the image edge content keeps its scale and the rest of the glass is dark", arguments: [false, true])
    func edges(expands: Bool) throws {
        let source = try image(200, 200, [(CGRect(x: 10, y: 10, width: 10, height: 10), red)])
        // The top-left corner of the image lands 10 px up and left of the center.
        let object = loupe(5, 5)
        let rows = try render(source, [object], expands: expands)
        let origin = expands ? AnnotationRenderer.canvasRect(
            imageSize: CGSize(width: 200, height: 200), objects: [object]
        ).origin : .zero
        func pixel(_ x: Int, _ y: Int) -> TestRGBA { rows[y - Int(origin.y)][x - Int(origin.x)] }

        // The red square spans 10..<20, so it is drawn at 15..<35.
        #expect(pixel(17, 17) == .red)
        #expect(pixel(32, 32) == .red)
        #expect(!isReddish(pixel(12, 25)))
        #expect(!isReddish(pixel(38, 25)))
        if expands {
            let glass = pixel(-20, -20)
            #expect(glass.a == 255)
            #expect(glass.r < 60 && glass.g < 60 && glass.b < 60)
        }
    }

    @Test("The ring uses the style, and pixels away from the loupe don't change")
    func ring() throws {
        let rows = try render(image(300, 300, []), [loupe(150, 150)])
        let ring = rows[150][90]
        #expect(ring.b > 200 && ring.r < 40)
        #expect(rows[150][60] == .white)
    }

    @Test("Large settled loupes respect both bitmap budgets, including oversized single sprites")
    func spriteByteBudgets() throws {
        let ctx = try makeBitmapContext(width: 128, height: 128)
        ctx.scaleBy(x: 2, y: 2)
        for radius: CGFloat in [350, 352, 354, 356] {
            loupe(32, radius, radius: radius).render(in: ctx)
        }
        let resized = LoupeObject.cachedSpriteBytes
        #expect(resized.glass > 0 && resized.ring > 0)
        #expect(resized.glass <= 16 * 1024 * 1024)
        #expect(resized.ring <= 16 * 1024 * 1024)

        ctx.scaleBy(x: 1.5, y: 1.5)
        loupe(20, 360, radius: 360).render(in: ctx)
        let oversized = LoupeObject.cachedSpriteBytes
        #expect(oversized.glass <= 16 * 1024 * 1024)
        #expect(oversized.ring <= 16 * 1024 * 1024)
    }

    @Test("A large live loupe keeps the ring and redactions, then restores the soft shadow", arguments: [2, 4])
    func largePreviewAndSettledRendering(scale: Int) throws {
        let secret = CGRect(x: 170, y: 170, width: 20, height: 20)
        let source = try image(360, 360, [(secret, red)])
        let mask = PixelateObject(rect: secret, mode: .solid)
        mask.style = StrokeStyle(color: .black)
        let object = loupe(180, 180, radius: 160)
        func draw(_ objects: [any AnnotationObject], interactive: Bool, image: CGImage? = nil) throws -> CGImage {
            let ctx = try makeBitmapContext(width: 360 * scale, height: 360 * scale)
            ctx.translateBy(x: 0, y: CGFloat(360 * scale))
            ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            let index = try #require(objects.firstIndex { $0 === object })
            AnnotationRenderer.drawLoupe(
                object, at: index, in: objects, sourceImage: image ?? source, in: ctx, isInteractive: interactive
            )
            return try #require(ctx.makeImage())
        }
        func pixel(_ image: CGImage, at x: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            samplePixel(image, x: x * scale, y: 180 * scale)
        }
        let clear = try draw([object], interactive: true)
        #expect(pixel(clear, at: 165).r > 240)
        let outside = try draw([object], interactive: true, image: image(16, 16, []))
        let glass = pixel(outside, at: 180)
        #expect(glass.a == 255 && glass.r < 60 && glass.g < 60 && glass.b < 60)
        #expect(pixel(outside, at: 343).a == 0)
        for objects: [any AnnotationObject] in [[mask, object], [object, mask]] {
            let preview = try draw(objects, interactive: true)
            #expect(pixel(preview, at: 165).r < 10)
            #expect(pixel(preview, at: 340).b > 200)
            #expect(pixel(preview, at: 343).a == 0)
            let settled = try draw(objects, interactive: false)
            #expect(pixel(settled, at: 165).r < 10)
            #expect(pixel(settled, at: 343).a > 0)
        }
    }

    // MARK: - Privacy

    @Test("An ordinary cropped loupe keeps its original sampling geometry")
    func ordinaryCroppedLoupe() {
        let lens = loupe(156.8, 238, radius: 143.1, magnification: 1.5)
        let crop = CGRect(x: 24, y: 125, width: 203, height: 53)
        #expect(lens.sampleRect(visibleIn: crop) == lens.sampleRect)
    }

    @Test("A cropped loupe composites only the visible sample and still masks secrets", arguments: [false, true])
    func croppedLoupeSample(redactedFirst: Bool) throws {
        let crop = CGRect(x: 100, y: 2155, width: 150, height: 95)
        let secret = CGRect(x: 170, y: 2190, width: 20, height: 20)
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let source = try image(360, 4400, [
            (secret, red),
            (CGRect(x: 205, y: 2185, width: 10, height: 10), green),
            (CGRect(x: 140, y: 2225, width: 80, height: 1), TestRGBA.black.cgColor),
        ], colorSpace: p3)
        let probe = SampleProbe(bounds: secret)
        let lens = loupe(secret.midX, secret.midY, radius: 2100)
        let mask = PixelateObject(rect: secret, mode: .solid)
        mask.style.color = .black
        let objects: [any AnnotationObject] = redactedFirst ? [probe, mask, lens] : [probe, lens, mask]
        let output = try #require(AnnotationRenderer.render(sourceImage: source, objects: objects, cropRect: crop))
        let rows = try pixels(output)

        // The sample includes interpolation and color-conversion margins.
        #expect(probe.canvases == [crop.size, CGSize(width: 79, height: 84)])
        #expect(rows[45][65] == .black) // Inside the enlargement but outside the original mask.
        #expect(rows[25][140].g > 245 && rows[25][140].r < 10)
        #expect(!rows.joined().contains(where: isReddish))

        // Both circles fill the crop. The smaller one uses the uncut sample.
        lens.radius = 240
        let reference = try #require(AnnotationRenderer.render(sourceImage: source, objects: objects, cropRect: crop))
        let expected = try pixels(reference)
        let differences = zip(rows.joined(), expected.joined()).count { $0 != $1 }
        #expect(differences == 0)
    }

    /// Compares with a loupe over an image that never contained the secret in the first place.
    @Test("Redacted content never shows up in a loupe, whatever the order", arguments: RedactionMode.allCases, [false, true])
    func redactionsStayHidden(mode: RedactionMode, redactedFirst: Bool) throws {
        let secret = CGRect(x: 126, y: 126, width: 48, height: 48)
        let source = try image(300, 300, stride(from: secret.minX, to: secret.maxX, by: 4).map {
            (CGRect(x: $0, y: secret.minY, width: 2, height: secret.height), red)
        })
        let redaction = PixelateObject(rect: secret, blockSize: 12, mode: mode)
        redaction.style = StrokeStyle(color: .black)
        let redacted = try #require(AnnotationRenderer.render(sourceImage: source, objects: [redaction]))
        let redactedRows = try pixels(redacted)

        for magnification in LoupeObject.magnifications {
            for x in [CGFloat(125), 150, 180] {
                let object = loupe(x, 150, radius: 70, magnification: magnification)
                var expected = try render(redacted, [object])
                if !redactedFirst {
                    // The later redaction also covers the loupe itself.
                    for y in 126..<174 { expected[y].replaceSubrange(126..<174, with: redactedRows[y][126..<174]) }
                }
                func difference(_ rows: [[TestRGBA]]) -> Int {
                    zip(rows.joined(), expected.joined()).map {
                        max(abs(Int($0.r) - Int($1.r)), abs(Int($0.g) - Int($1.g)), abs(Int($0.b) - Int($1.b)))
                    }.max() ?? 0
                }
                // Proves that a leak would be noticed.
                #expect(try difference(render(source, [object])) > 100)
                let leak = try difference(render(source, redactedFirst ? [redaction, object] : [object, redaction]))
                #expect(leak <= 1, "\(mode) \(magnification) \(x)")
            }
        }
    }

    @Test("A shape covering content keeps it covered in a loupe above")
    func filledShapesStayOpaque() throws {
        let secret = CGRect(x: 130, y: 130, width: 40, height: 40)
        let cover = RectangleObject(rect: secret.insetBy(dx: -2, dy: -2), style: StrokeStyle(color: .black, filled: true))
        let rows = try render(image(300, 300, [(secret, red)]), [cover, loupe(150, 150)])
        #expect(!rows.joined().contains(where: isReddish))
    }

    @Test("A moved, resized or restyled redaction is applied again")
    func redactionCacheFollowsChanges() throws {
        let source = try image(300, 300, [(CGRect(x: 140, y: 140, width: 20, height: 20), red)])
        let redaction = PixelateObject(rect: CGRect(x: 0, y: 0, width: 60, height: 60), blockSize: 12)
        let objects: [any AnnotationObject] = [redaction, loupe(150, 150)]
        let before = try render(source, objects)
        #expect(before[150][150] == .red)

        redaction.rect = CGRect(x: 90, y: 90, width: 120, height: 120)
        let pixelated = try render(source, objects)
        #expect(pixelated != before)
        redaction.mode = .blur
        let blurred = try render(source, objects)
        #expect(blurred != pixelated)
        redaction.blockSize = 40
        let fresh: [any AnnotationObject] = objects.map { $0.copy() }
        #expect(try render(source, objects) == render(source, fresh))
        // Another image, e.g. after the selection moved.
        #expect(try render(image(300, 300, []), objects) == render(image(300, 300, []), fresh))
    }
}
