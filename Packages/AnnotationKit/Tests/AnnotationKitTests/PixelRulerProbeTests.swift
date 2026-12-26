import AnnotationKit
import CapsoTestSupport
import CoreGraphics
import Foundation
import Testing

@Suite("Pixel ruler probe")
struct PixelRulerProbeTests {
    @Test("The gap between two cards spans exactly 48 source pixels")
    func cardGap() throws {
        let canvas = try makeFlippedWhiteCanvas(width: 1280, height: 800)
        canvas.setFillColor(TestRGBA.black.cgColor)
        canvas.fill(CGRect(x: 72, y: 176, width: 544, height: 264))
        canvas.fill(CGRect(x: 664, y: 176, width: 544, height: 264))
        let image = try #require(canvas.makeImage())
        let probe = try #require(PixelRulerProbe(image: image))

        let span = try #require(probe.measure(at: CGPoint(x: 640, y: 308), axis: .horizontal))
        #expect(span.start == CGPoint(x: 616, y: 308))
        #expect(span.end == CGPoint(x: 664, y: 308))
    }

    @Test("A cropped strip keeps its own top-left origin and row stride")
    func croppedStrip() throws {
        let canvas = try makeFlippedWhiteCanvas(width: 41, height: 23)
        canvas.setFillColor(TestRGBA.black.cgColor)
        canvas.fill(CGRect(x: 17, y: 14, width: 4, height: 3))
        let source = try #require(canvas.makeImage())
        let crop = try #require(source.cropping(to: CGRect(x: 14, y: 12, width: 9, height: 11)))
        #expect(crop.bytesPerRow > crop.width * 4)
        let probe = try #require(PixelRulerProbe(image: crop))

        let span = try #require(probe.measure(at: CGPoint(x: 4, y: 3), axis: .vertical))
        #expect(span.start == CGPoint(x: 4, y: 2))
        #expect(span.end == CGPoint(x: 4, y: 5))
    }

    @Test("A cropped RGBA image can have three padding bytes between rows")
    func bytePaddedRows() throws {
        let white: [UInt8] = [255, 255, 255, 255]
        let black: [UInt8] = [0, 0, 0, 255]
        let row = white + white + black + black + black + white + white + [77, 77, 77]
        let bytes = Data(Array(repeating: row, count: 5).joined())
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(
            width: 7, height: 5, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row.count,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let crop = try #require(image.cropping(to: CGRect(x: 1, y: 1, width: 5, height: 4)))
        let probe = try #require(PixelRulerProbe(image: crop))
        let span = try #require(probe.measure(at: CGPoint(x: 2, y: 3), axis: .horizontal))
        #expect(span.start == CGPoint(x: 1, y: 3))
        #expect(span.end == CGPoint(x: 4, y: 3))
    }

    private func row(_ colors: [TestRGBA]) throws -> PixelRulerProbe {
        let canvas = try makeBitmapContext(width: colors.count, height: 1)
        canvas.setBlendMode(.copy)
        for (x, color) in colors.enumerated() {
            canvas.setFillColor(color.cgColor)
            canvas.fill(CGRect(x: x, y: 0, width: 1, height: 1))
        }
        let image = try #require(canvas.makeImage())
        return try #require(PixelRulerProbe(image: image))
    }

    @Test("Each channel may vary by 12 from the sample, without drifting along a gradient")
    func colorTolerance() throws {
        let probe = try row([
            TestRGBA(r: 115, g: 128, b: 128),
            TestRGBA(r: 119, g: 128, b: 128),
            .gray,
            TestRGBA(r: 140, g: 140, b: 140),
            TestRGBA(r: 140, g: 144, b: 140),
        ])
        let span = try #require(probe.measure(at: CGPoint(x: 2, y: 0), axis: .horizontal))
        #expect(span.start == CGPoint(x: 1, y: 0))
        #expect(span.end == CGPoint(x: 4, y: 0))
    }

    @Test("A weak transition at either end makes the run ambiguous", arguments: [false, true])
    func ambiguousEdge(reversed: Bool) throws {
        let ramp: [TestRGBA] = [.black, .gray, TestRGBA(r: 128, g: 128, b: 140), TestRGBA(r: 128, g: 128, b: 143)]
        let probe = try row(reversed ? ramp.reversed() : ramp)
        let sample = CGPoint(x: reversed ? 2 : 1, y: 0)
        #expect(probe.measure(at: sample, axis: .horizontal) == nil)
    }

    @Test("A solid image gives no reading in any direction", arguments: PixelRulerProbe.Axis.allCases)
    func noEdges(axis: PixelRulerProbe.Axis) throws {
        let image = try makeSolidImage(width: 17, height: 11, rgba: .white)
        let probe = try #require(PixelRulerProbe(image: image))
        #expect(probe.measure(at: CGPoint(x: 8, y: 5), axis: axis) == nil)
    }

    @Test("An alpha-only edge bounds both runs, including at the far corner of the image")
    func alphaBoundary() throws {
        let probe = try row([.clear, .clear, .black, .black])
        let left = try #require(probe.measure(at: CGPoint(x: 1.75, y: 0), axis: .horizontal))
        #expect(left.start == .zero)
        #expect(left.end == CGPoint(x: 2, y: 0))

        let right = try #require(probe.measure(at: CGPoint(x: 4, y: 1), axis: .horizontal))
        #expect(right.start == CGPoint(x: 2, y: 0))
        #expect(right.end == CGPoint(x: 4, y: 0))
    }

    @Test("Visibility covers only the run and its real contrast pixels", arguments: [true, false])
    func edgeVisibility(horizontal: Bool) throws {
        func pixel(_ index: Int) -> CGRect {
            CGRect(x: horizontal ? index : 0, y: horizontal ? 0 : index, width: 1, height: 1)
        }
        let canvas = try makeFlippedWhiteCanvas(width: horizontal ? 8 : 1, height: horizontal ? 1 : 8)
        canvas.setFillColor(TestRGBA.black.cgColor)
        canvas.fill(pixel(0).union(pixel(3)))
        let image = try #require(canvas.makeImage())
        let probe = try #require(PixelRulerProbe(image: image))
        let axis: PixelRulerProbe.Axis = horizontal ? .horizontal : .vertical
        for direction in [axis, .automatic] {
            for (sample, outside, edge, contrast) in [(1, -1, 0, 4), (6, 8, 7, 3)] {
                func canMeasure(mask: Int) -> Bool {
                    probe.measure(at: pixel(sample).origin, axis: direction) { pixels in
                        !pixels.intersects(pixel(mask))
                    } != nil
                }
                #expect(canMeasure(mask: outside))
                #expect(!canMeasure(mask: edge))
                #expect(!canMeasure(mask: contrast))
            }
        }
    }

    @Test("Automatic uses the only measurable axis and compares unpremultiplied colors")
    func translucentRun() throws {
        let dark = TestRGBA(r: 0, g: 0, b: 0, a: 64)
        let light = TestRGBA(r: 0, g: 0, b: 32, a: 64)
        let probe = try row([dark, light, light, dark])
        let span = try #require(probe.measure(at: CGPoint(x: 1, y: 0), axis: .automatic))
        #expect(span.start == CGPoint(x: 1, y: 0))
        #expect(span.end == CGPoint(x: 3, y: 0))
    }

    @Test("Automatic prefers two internal edges, then shorter runs, then horizontal ties", arguments: [
        (CGRect(x: 0, y: 2, width: 5, height: 9), CGPoint(x: 4, y: 2), CGPoint(x: 4, y: 11)),
        (CGRect(x: 2, y: 0, width: 9, height: 5), CGPoint(x: 2, y: 4), CGPoint(x: 11, y: 4)),
        (CGRect(x: 4, y: 1, width: 9, height: 10), CGPoint(x: 4, y: 1), CGPoint(x: 4, y: 11)),
        (CGRect(x: 1, y: 4, width: 10, height: 9), CGPoint(x: 1, y: 4), CGPoint(x: 11, y: 4)),
        (CGRect(x: 0, y: 0, width: 9, height: 5), CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 5)),
        (CGRect(x: 2, y: 2, width: 9, height: 5), CGPoint(x: 4, y: 2), CGPoint(x: 4, y: 7)),
        (CGRect(x: 2, y: 2, width: 5, height: 9), CGPoint(x: 2, y: 4), CGPoint(x: 7, y: 4)),
        (CGRect(x: 2, y: 2, width: 5, height: 5), CGPoint(x: 2, y: 4), CGPoint(x: 7, y: 4)),
    ])
    func automaticAxis(rect: CGRect, start: CGPoint, end: CGPoint) throws {
        let canvas = try makeFlippedWhiteCanvas(width: 13, height: 13)
        canvas.setFillColor(TestRGBA.black.cgColor)
        canvas.fill(rect)
        let image = try #require(canvas.makeImage())
        let probe = try #require(PixelRulerProbe(image: image))
        let span = try #require(probe.measure(at: CGPoint(x: 4, y: 4), axis: .automatic))
        #expect(span.start == start)
        #expect(span.end == end)
    }

    @Test("Nearby Display P3 colors stay distinct even when both would clip to sRGB red")
    func sourceColorSpace() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try makeCheckerboardImage(
            width: 7, height: 1, squareSize: 2,
            light: .red, dark: TestRGBA(r: 255, g: 32, b: 0), colorSpace: space
        )
        let probe = try #require(PixelRulerProbe(image: image))
        let span = try #require(probe.measure(at: CGPoint(x: 2, y: 0), axis: .horizontal))
        #expect(span.start == CGPoint(x: 2, y: 0))
        #expect(span.end == CGPoint(x: 4, y: 0))
    }

    @Test("Invalid pointer positions do not disrupt the next measurement")
    func invalidCoordinates() throws {
        let probe = try row([.black, .white])
        for value in [CGFloat.nan, .infinity, -.infinity] {
            #expect(probe.measure(at: CGPoint(x: value, y: 0), axis: .automatic) == nil)
            #expect(probe.measure(at: CGPoint(x: 0, y: value), axis: .horizontal) == nil)
        }
        let farCorner = CGPoint(x: CGFloat.greatestFiniteMagnitude, y: -CGFloat.greatestFiniteMagnitude)
        let span = try #require(probe.measure(at: farCorner, axis: .automatic))
        #expect(span.start == CGPoint(x: 1, y: 0))
        #expect(span.end == CGPoint(x: 2, y: 0))
    }
}
