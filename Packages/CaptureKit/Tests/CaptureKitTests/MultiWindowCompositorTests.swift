import CapsoTestSupport
import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("MultiWindowCompositor")
struct MultiWindowCompositorTests {

    @Test("unionBounds returns nil for empty input")
    func unionEmpty() {
        #expect(MultiWindowCompositor.unionBounds(of: []) == nil)
    }

    @Test("unionBounds unions overlapping and disjoint frames")
    func unionFrames() {
        let a = CGRect(x: 0, y: 0, width: 100, height: 80)
        let b = CGRect(x: 50, y: 40, width: 100, height: 80)
        let union = MultiWindowCompositor.unionBounds(of: [a, b])
        #expect(union == CGRect(x: 0, y: 0, width: 150, height: 120))

        let c = CGRect(x: 200, y: 200, width: 50, height: 50)
        let disjoint = MultiWindowCompositor.unionBounds(of: [a, c])
        #expect(disjoint == CGRect(x: 0, y: 0, width: 250, height: 250))
    }

    @Test("composite draws frontmost layer on top")
    func compositeZOrder() throws {
        // Back layer: opaque red 40x40 at (0,0)
        let back = try makeSolidImage(width: 40, height: 40, rgba: .red)
        // Front layer: opaque blue 40x40 overlapping at (20,20)
        let front = try makeSolidImage(width: 40, height: 40, rgba: .blue)

        let layers = [
            MultiWindowCompositor.Layer(
                image: front,
                frame: CGRect(x: 20, y: 20, width: 40, height: 40)
            ),
            MultiWindowCompositor.Layer(
                image: back,
                frame: CGRect(x: 0, y: 0, width: 40, height: 40)
            ),
        ]

        // Disable corner masking so solid test rects stay fully opaque.
        let image = try #require(MultiWindowCompositor.composite(layers: layers, cornerRadiusPoints: 0))

        // Canvas is 60x60 points at 1x (images are 40px for 40pt frames).
        #expect(image.width == 60)
        #expect(image.height == 60)

        // Overlap center (30, 30) in top-left coordinates.
        let overlapPixel = samplePixel(image, x: 30, y: 30)
        #expect(overlapPixel.b > overlapPixel.r)
        #expect(overlapPixel.b > 128)

        // Non-overlapping top-left corner of the back layer at (5, 5).
        let backOnly = samplePixel(image, x: 5, y: 5)
        #expect(backOnly.r > 128)
        #expect(backOnly.b < 128)
    }

    @Test("Display P3 windows retain their gamut, transparency and z-order across display scales")
    func compositeDisplayP3() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let front = try makeSolidImage(width: 80, height: 80, r: 242, g: 58, b: 16, a: 128, colorSpace: p3)
        let back = try makeSolidImage(width: 40, height: 40, rgba: .blue, colorSpace: p3)
        let image = try #require(MultiWindowCompositor.composite(layers: [
            .init(image: front, frame: CGRect(x: 0, y: -20, width: 40, height: 40)),
            .init(image: back, frame: CGRect(x: -20, y: 0, width: 40, height: 40)),
        ], cornerRadiusPoints: 0))

        #expect(image.colorSpace == p3)
        #expect(image.width == 120 && image.height == 120)
        let foreground = samplePixel(image, x: 100, y: 20)
        #expect(abs(Int(foreground.r) - 242) <= 2)
        #expect(abs(Int(foreground.g) - 58) <= 2)
        #expect(abs(Int(foreground.b) - 16) <= 2)
        #expect(foreground.a == 128)
        let overlap = samplePixel(image, x: 60, y: 60)
        #expect(abs(Int(overlap.r) - 121) <= 2)
        #expect(abs(Int(overlap.b) - 135) <= 2)
        #expect(overlap.a == 255)
        #expect(samplePixel(image, x: 20, y: 20).a == 0)
        #expect(samplePixel(image, x: 20, y: 100).b == 255)
    }

    @Test("Mixed color spaces keep the existing device RGB canvas regardless of window order")
    func compositeMixedColorSpaces() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let wide = try makeSolidImage(width: 40, height: 40, rgba: .green, colorSpace: p3)
        let standard = try makeSolidImage(width: 40, height: 40, rgba: .red)
        for (left, right) in [(wide, standard), (standard, wide)] {
            let image = try #require(MultiWindowCompositor.composite(layers: [
                .init(image: left, frame: CGRect(x: 0, y: 0, width: 40, height: 40)),
                .init(image: right, frame: CGRect(x: 50, y: 0, width: 40, height: 40)),
            ]))
            #expect(image.colorSpace == CGColorSpaceCreateDeviceRGB())
            #expect(samplePixel(image, x: left === wide ? 20 : 70, y: 20).g > 230)
            #expect(samplePixel(image, x: left === standard ? 20 : 70, y: 20).r > 230)
            #expect(samplePixel(image, x: 45, y: 20).a == 0)
            #expect(samplePixel(image, x: 0, y: 0).a == 0)
        }
    }

    @Test("prepareLayerImage clears soft fringe outside continuous corners")
    func prepareClearsCornerFringe() throws {
        // Opaque white square — after continuous masking, corner pixels that
        // sit outside the silhouette must become fully transparent.
        let square = try makeSolidImage(width: 100, height: 100, rgba: .white)
        let prepared = try #require(MultiWindowCompositor.prepareLayerImage(
            square,
            pointSize: CGSize(width: 100, height: 100),
            cornerRadiusPoints: 16,
            insetPoints: 0.75
        ))

        let corner = samplePixel(prepared, x: 1, y: 1)
        #expect(corner.a < 13)

        let center = samplePixel(prepared, x: 50, y: 50)
        #expect(center.a > 230)
        #expect(center.r > 230)
    }

    @Test("composite returns nil for empty layers")
    func compositeEmpty() {
        #expect(MultiWindowCompositor.composite(layers: []) == nil)
    }

    @Test("prepareLayerImage template mask matches full-size Retina corners, inset edges, and opaque interior")
    func prepareRetinaCornerMaskParity() throws {
        // 600x400 px at 2x (300x200 pt) exercises the cached corner-template fast path.
        let src = try makeSolidImage(width: 600, height: 400, red: 0.2, green: 0.6, blue: 0.9, alpha: 1)
        let prepared = try #require(MultiWindowCompositor.prepareLayerImage(
            src,
            pointSize: CGSize(width: 300, height: 200),
            cornerRadiusPoints: 16,
            insetPoints: 0.75
        ))

        // All 4 outer corners are fully transparent.
        for (x, y) in [(0, 0), (599, 0), (0, 399), (599, 399), (4, 4), (595, 395)] {
            let p = samplePixel(prepared, x: x, y: y)
            #expect(p.a < 13, "Expected transparent corner at (\(x), \(y)), got alpha=\(p.a)")
        }
        // Straight outer edge pixel (within 0.75pt = 1.5px inset) is clipped.
        #expect(samplePixel(prepared, x: 300, y: 0).a < 13)
        #expect(samplePixel(prepared, x: 300, y: 399).a < 13)
        #expect(samplePixel(prepared, x: 0, y: 200).a < 13)
        #expect(samplePixel(prepared, x: 599, y: 200).a < 13)
        // Interior pixels stay fully opaque with preserved RGB.
        for (x, y) in [(300, 200), (100, 100), (500, 300), (300, 10), (10, 200)] {
            let p = samplePixel(prepared, x: x, y: y)
            #expect(p.a > 250)
            #expect(abs(Int(p.r) - 51) <= 5)
            #expect(abs(Int(p.g) - 153) <= 5)
            #expect(abs(Int(p.b) - 230) <= 5)
        }
    }
}
