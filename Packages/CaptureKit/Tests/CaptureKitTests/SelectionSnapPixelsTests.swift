import CoreGraphics
import Foundation
import Testing
@testable import CaptureKit

@Suite("SelectionSnapPixels")
struct SelectionSnapPixelsTests {
    private let display = CGRect(x: 0, y: 0, width: 96, height: 80)

    private func image(
        width: Int = 96, height: Int = 80, padding: Int = 0,
        alpha: CGImageAlphaInfo = .last, order: CGBitmapInfo = .byteOrder32Big,
        space: CFString = CGColorSpace.sRGB,
        pixel: (Int, Int) -> SIMD4<UInt8>
    ) throws -> CGImage {
        let stride = width * 4 + padding
        var bytes = Data(count: stride * height)
        bytes.withUnsafeMutableBytes { buffer in
            for y in 0..<height {
                for x in 0..<width {
                    buffer.storeBytes(of: pixel(x, y), toByteOffset: y * stride + x * 4, as: SIMD4<UInt8>.self)
                }
            }
        }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let colorSpace = try #require(CGColorSpace(name: space))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
            space: colorSpace, bitmapInfo: order.union(CGBitmapInfo(rawValue: alpha.rawValue)),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    @Test("A held position finds the actual column boundary and keeps the full selection span")
    func verticalBoundary() throws {
        let source = try image { x, y in
            x >= 37 && (12..<62).contains(y) ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let selection = CGRect(x: 27, y: 18, width: 40, height: 50)
        #expect(pixels.edges(near: .minXEdge, position: 31, in: selection) == [
            SelectionSnapEdge(source: .content, side: .minXEdge, position: 37, span: 18...68)
        ])
    }

    private static let boundaries: [(Int, Int, Int, Int, CGFloat, CGFloat)] = [
        (96, 80, 37, 21, 37.0, 59.0),
        (192, 160, 75, 43, 37.5, 58.5),
        (288, 240, 112, 65, 37 + 1.0 / 3, 58 + 1.0 / 3),
        (384, 320, 149, 87, 37.25, 58.25),
        (120, 128, 47, 35, 37.6, 58.125),
    ]

    @Test("Pixel boundaries map through each display scale, including flipped rows", arguments: boundaries)
    func scaledBoundaries(width: Int, height: Int, column: Int, row: Int, x: CGFloat, y: CGFloat) throws {
        let source = try image(width: width, height: height) { x, y in
            x >= column && y >= row ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let rect = CGRect(x: 43, y: 12, width: 47, height: 41)
        let left = try #require(pixels.edges(near: .minXEdge, position: x + 6, in: rect).first)
        let top = try #require(pixels.edges(near: .maxYEdge, position: y - 6, in: rect).first)
        #expect(abs(left.position - x) < 1e-9)
        #expect(abs(top.position - y) < 1e-9)
        #expect(top.side == .maxYEdge && top.span == 43...90)
        #expect(pixels.edges(near: .minXEdge, position: x + 6.01, in: rect).isEmpty)
        #expect(pixels.edges(near: .maxYEdge, position: y - 6.01, in: rect).isEmpty)
    }

    @Test("Unusable display dimensions do not create a sampler")
    func invalidSize() throws {
        let image = try image(width: 8, height: 8) { _, _ in [255, 255, 255, 255] }
        for invalid in [CGFloat.zero, -1, .nan, .infinity] {
            #expect(SelectionSnapPixels(image: image, screenSize: CGSize(width: invalid, height: 80)) == nil)
            #expect(SelectionSnapPixels(image: image, screenSize: CGSize(width: 96, height: invalid)) == nil)
        }
    }

    @Test("Only a complete tangent span of at least 24 points can vote")
    func minimumSpan() throws {
        let image = try image { x, y in
            (x / 40 + y / 40).isMultiple(of: 2) ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: image, screenSize: display.size))
        func positions(y: CGFloat, height: CGFloat) -> [CGFloat] {
            let rect = CGRect(x: 8, y: y, width: 32, height: height)
            return pixels.edges(near: .maxXEdge, position: 40, in: rect).map(\.position)
        }
        #expect(positions(y: 0, height: 24) == [40])
        #expect(positions(y: 8.02, height: 24) == [40])
        #expect(positions(y: 0, height: 23.99).isEmpty)
        #expect(positions(y: -10, height: 24).isEmpty)
        #expect(positions(y: 65, height: 24).isEmpty)
    }

    @Test("One ULP at the far display edge keeps a tangent vote, a whole source pixel outside does not")
    func tangentBoundaryRoundoff() throws {
        let source = try image(width: 144, height: 120) { _, y in
            y < 60 ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        func peaks(_ end: CGFloat) -> [CGFloat] {
            let rect = CGRect(x: 0, y: 10, width: end, height: 30)
            return pixels.edges(near: .maxYEdge, position: 40, in: rect).map(\.position)
        }
        #expect(peaks(display.width.nextUp) == [40])
        #expect(peaks(display.width + display.width / CGFloat(source.width)).isEmpty)
    }

    @Test("Cropped, padded P3 rows preserve clipped greens and ignore changes in alpha or padding")
    func pixelFormats() throws {
        for (alpha, order) in [
            (CGImageAlphaInfo.last, CGBitmapInfo.byteOrder32Big),
            (.first, .byteOrder32Big), (.noneSkipFirst, .byteOrder32Little),
            (.noneSkipLast, .byteOrder32Big), (.premultipliedFirst, .byteOrder32Little),
            (.premultipliedLast, .byteOrder32Big),
        ] {
            let source = try image(
                width: 104, height: 87, padding: 3, alpha: alpha, order: order, space: CGColorSpace.displayP3
            ) { x, _ in
                let a: UInt8 = x < 44 ? 128 : 255
                let premultiplied = alpha == .premultipliedFirst || alpha == .premultipliedLast
                let red: UInt8 = premultiplied ? a : 255
                let green: UInt8 = x < 41 ? 0 : (premultiplied && a == 128 ? 4 : 8)
                if alpha == .first { return [a, red, green, 0] }
                if order == .byteOrder32Little { return [0, green, red, a] }
                return [red, green, 0, a]
            }
            let crop = try #require(source.cropping(to: CGRect(x: 4, y: 5, width: 96, height: 80)))
            let pixels = try #require(SelectionSnapPixels(image: crop, screenSize: display.size))
            #expect(pixels.edges(near: .minXEdge, position: 38, in: display).map(\.position) == [37], "\(alpha)")
        }
    }

    @Test("Seven agreeing samples support an edge, six against five do not")
    func opposingDirections() throws {
        for (split, accepted) in [(32, true), (36, false), (44, false), (48, true)] {
            let source = try image { x, y in
                let brighter = (x < 37) != (y < split)
                return [0, 0, brighter ? 8 : 0, 255]
            }
            let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
            let result = pixels.edges(near: .maxXEdge, position: 38, in: display)
            #expect(result.map(\.position) == (accepted ? [37] : []), "split at row \(split)")
        }
    }

    @Test("A rounded button's short side is judged away from the corners")
    func roundedCorners() throws {
        let button = CGRect(x: 18, y: 9, width: 62, height: 30)
        // Radius 7 around the inset rectangle in top-left pixel coordinates.
        let source = try image { x, y in
            let dx = max(0, 25 - x, x - 72)
            let dy = max(0, 48 - y, y - 63)
            return dx * dx + dy * dy <= 49 ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        #expect(pixels.edges(near: .maxXEdge, position: 81, in: button) == [
            SelectionSnapEdge(source: .content, side: .maxXEdge, position: 80, span: 9...39)
        ])
    }

    @Test("A horizontal step must persist two points each way in the same channel and direction")
    func tangentialContrast() throws {
        let selection = CGRect(x: 7, y: 55, width: 82, height: 24)
        // At 1.5x horizontally, the probe centers are 9 px apart and each neighbor is 3 px away.
        let cases: [(Int, SIMD4<UInt8>, [CGFloat])] = [
            (3, [130, 60, 60, 255], []), (6, [60, 60, 30, 255], []),
            (3, [60, 60, 67, 255], []), (6, [130, 60, 68, 255], [56]),
        ]
        for (phase, neighbor, expected) in cases {
            let source = try image(width: 144) { x, y in
                if y < 24 { return [60, 60, 60, 255] }
                return x % 9 == phase ? neighbor : [60, 60, 120, 255]
            }
            let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
            let result = pixels.edges(near: .minYEdge, position: 55, in: selection)
            #expect(result.map(\.position) == expected)
        }
    }

    @Test("Only the strongest boundary survives an antialiased ramp")
    func softEdge() throws {
        let source = try image { x, _ in
            let red: UInt8 = switch x {
            case ..<34: 0
            case 34: 18
            case 35: 43
            case 36: 100
            case 37: 125
            default: 134
            }
            return [red, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        #expect(pixels.edges(near: .minXEdge, position: 33, in: display).map(\.position) == [36])
        #expect(pixels.edges(near: .maxXEdge, position: 39, in: display).map(\.position) == [36])
        #expect(pixels.edges(near: .minXEdge, position: 29, in: display).isEmpty)
    }

    @Test("A one-pixel divider uses the outer face on every side, even at the search limit")
    func thinStrokes() throws {
        let source = try image { x, y in
            x == 37 || y == 24 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        func positions(_ side: CGRectEdge, near position: CGFloat) -> [CGFloat] {
            pixels.edges(near: side, position: position, in: display).map(\.position)
        }
        #expect(positions(.minXEdge, near: 43) == [37])
        #expect(positions(.maxXEdge, near: 32) == [38])
        #expect(positions(.minYEdge, near: 61) == [55])
        #expect(positions(.maxYEdge, near: 50) == [56])
        #expect(positions(.maxXEdge, near: 31).isEmpty)
        #expect(positions(.minYEdge, near: 62).isEmpty)
    }

    @Test("Two competing peaks reach the drag solver, three in range suppress snapping")
    func competingEdges() throws {
        let source = try image { x, _ in
            (34..<38).contains(x) || x >= 44 ? [0, 90, 0, 255] : [0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        func positions(_ position: CGFloat) -> [CGFloat] {
            pixels.edges(near: .maxXEdge, position: position, in: display).map(\.position).sorted()
        }
        #expect(positions(36) == [34, 38])
        #expect(positions(37.99) == [34, 38])
        #expect(positions(38).isEmpty)
        #expect(positions(40).isEmpty)
        #expect(positions(43) == [38, 44])
    }

    @Test(
        "Approaching or sliding along a content edge never alternates between raw and locked",
        arguments: [1, 2, 3], [false, true]
    )
    func continuousDrag(peakCount: Int, reversed: Bool) throws {
        let boundaries = [48, 52, 54].prefix(peakCount)
        let source = try image(width: 192, height: 160) { x, _ in
            let column = (reversed ? 191 - x : x) / 2
            let bands = boundaries.prefix { $0 <= column }.count
            return bands.isMultiple(of: 2) ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let field = SelectionSnapField(
            displayBounds: display, imageSize: CGSize(width: 192, height: 160),
            windows: .init(selectable: []), pixels: pixels
        )
        let initial = CGRect(x: reversed ? 53 : 11, y: 16, width: 32, height: 40)
        let handle: CaptureSelectionResizeHandle = reversed ? .left : .right
        let side: CGRectEdge = reversed ? .minXEdge : .maxXEdge
        let edge = reversed ? initial.minX : initial.maxX
        for move in [true, false] {
            let start = CGPoint(x: move ? initial.midX : edge, y: initial.midY)
            var drag = SelectionSnapDrag(
                field: field, operation: move ? .move : .resize(handle), start: start, timestamp: 0,
                minimumSize: 24, initialRect: initial
            )
            for (step, distance) in [1, 2, 2, 3, 4].enumerated() {
                let delta = CGVector(dx: reversed ? -distance : distance, dy: step)
                let point = CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)
                let raw = move ? CaptureSelectionGeometry.move(initial, by: delta, in: display)
                    : CaptureSelectionGeometry.resize(
                        initial, handle: handle, to: point, in: display, minSize: CGSize(width: 24, height: 24)
                    )
                let result = drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: false) {
                    CaptureDisplayGeometry.pixelAlignedRect($0, backingScale: 2)
                }
                if peakCount == 3 {
                    #expect(result.guides.isEmpty)
                    #expect(result.rect == raw)
                } else {
                    #expect(result.guides == [side])
                    #expect((reversed ? result.rect.minX : result.rect.maxX) == display.midX)
                }
            }
        }
    }

    private func moves(
        _ initial: CGRect, over pixels: SelectionSnapPixels, by offsets: [CGVector]
    ) -> [SelectionSnapResult] {
        let field = SelectionSnapField(
            displayBounds: display, imageSize: CGSize(width: 192, height: 160),
            windows: .init(selectable: []), pixels: pixels
        )
        let start = CGPoint(x: initial.midX, y: initial.midY)
        var drag = SelectionSnapDrag(
            field: field, operation: .move, start: start, timestamp: 0, minimumSize: 24, initialRect: initial
        )
        return offsets.enumerated().map { step, delta in
            let raw = CaptureSelectionGeometry.move(initial, by: delta, in: display)
            let point = CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)
            return drag.update(rawRect: raw, pointer: point, timestamp: Double(step + 1) / 120, bypassed: false) {
                CaptureDisplayGeometry.editorAlignedRect($0, screenSize: display.size, imageSize: field.imageSize)
            }
        }
    }

    @Test("A perpendicular snap keeps a short side on the same content edge", arguments: [false, true], [false, true])
    func perpendicularSnap(transposed: Bool, reversed: Bool) throws {
        let source = try image(width: 192, height: 160) { x, y in
            [x >= 96 ? 255 : 0, y < 80 ? 255 : 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let sign: CGFloat = reversed ? -1 : 1
        let right = transposed == reversed
        let xSide: CGRectEdge = right ? .maxXEdge : .minXEdge
        let ySide: CGRectEdge = right ? .minYEdge : .maxYEdge
        let cases: [(length: CGFloat, travel: CGFloat)] = [(24, 1), (24, 1.5), (27, 1), (28, 1)]
        for (length, travel) in cases {
            let width = transposed ? length : 32
            let height = transposed ? 32 : length
            let corner = CGRect(
                x: display.midX - (right ? width : 0), y: display.midY - (right ? 0 : height),
                width: width, height: height
            )
            let initial = corner.offsetBy(dx: -5 * sign, dy: -5 * sign)
            let results = moves(initial, over: pixels, by: [
                .init(dx: transposed ? 0 : 2 * sign, dy: transposed ? 2 * sign : 0),
                .init(dx: (transposed ? travel : 2) * sign, dy: (transposed ? 2 : travel) * sign),
            ])
            #expect(results[0].guides == [transposed ? ySide : xSide])
            #expect(results[1].guides == [xSide, ySide])
            #expect(results[1].rect == corner)
        }
    }

    @Test("Half-point motion rechecks the aligned span even when only one axis snaps", arguments: [57, 58])
    func alignedContentSpan(firstRow: Int) throws {
        let source = try image(width: 192, height: 160) { x, y in
            [x >= 96 && y >= firstRow ? 255 : 0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let initial = CGRect(x: 11, y: 35, width: 32, height: 24)
        let raw = initial.offsetBy(dx: 2, dy: 0.5)
        let aligned = initial.offsetBy(dx: 2, dy: 1)
        let keepX = firstRow == 57
        #expect(pixels.edges(near: .maxXEdge, position: 48, in: raw).map(\.position) == [48])
        #expect(pixels.edges(near: .maxXEdge, position: 48, in: aligned).map(\.position) == (keepX ? [48] : []))
        let results = moves(initial, over: pixels, by: [.init(dx: 2, dy: 0), .init(dx: 2, dy: 0.5)])
        #expect(results[0].guides == [.maxXEdge])
        #expect(results[1].rect == (keepX ? raw.offsetBy(dx: 3, dy: 0) : raw))
        #expect(results[1].guides == (keepX ? [.maxXEdge] : []))
    }

    @Test("A shifted content span releases a missing, replaced or ambiguous peak without switching targets")
    func shiftedContentSpan() throws {
        let initial = CGRect(x: 11, y: 35, width: 32, height: 28)
        let projected = CGRect(x: 16, y: 40, width: 32, height: 28)
        // At 2×, the shifted vote loses the red edge ending at row 50 and gains blue above row 64.
        let cases: [(endRow: Int, newColumn: Int, peaks: [CGFloat])] = [
            (50, 192, []), (50, 100, [50]), (0, 98, [48, 49]),
        ]
        for (endRow, newColumn, peaks) in cases {
            let source = try image(width: 192, height: 160) { x, y in
                [x >= 96 && y >= endRow ? 255 : 0, y < 80 ? 255 : 0, x >= newColumn && y < 64 ? 255 : 0, 255]
            }
            let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
            #expect(pixels.edges(near: .maxXEdge, position: 48, in: projected).map(\.position) == peaks)
            let results = moves(initial, over: pixels, by: [
                .init(dx: 2, dy: 0), .init(dx: 2, dy: 1), .init(dx: 2, dy: 2),
            ])
            #expect(results[0].guides == [.maxXEdge])
            for result in results.dropFirst() {
                #expect(result.rect == initial.offsetBy(dx: 2, dy: 5))
                #expect(result.guides == [.minYEdge])
            }
        }
    }

    @Test("After one axis releases, the other peak must survive alignment on its own", arguments: [143, 144])
    func survivingContentEdge(endColumn: Int) throws {
        // With X released, the editor rounds 51.5 pt to 52. The seventh Y vote then needs pixel 143.
        let source = try image(width: 192, height: 160) { x, y in
            [x >= 96 && y >= 50 ? 255 : 0, y < 80 && x < endColumn ? 255 : 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let initial = CGRect(x: 53, y: 35, width: 32, height: 28)
        let results = moves(initial, over: pixels, by: [
            .init(dx: -1.5, dy: 0), .init(dx: -1.5, dy: 1), .init(dx: -1.5, dy: 2),
        ])
        #expect(results[0].guides == [.minXEdge])
        for step in 1...2 {
            let keepY = endColumn == 144
            #expect(results[step].rect == initial.offsetBy(dx: -1.5, dy: keepY ? 5 : CGFloat(step)))
            #expect(results[step].guides == (keepY ? [.minYEdge] : []))
        }
    }

    @Test("A surviving preview edge must still have a peak after the other axis returns to free drag",
          arguments: [78, 79])
    func initialPreviewContentSpan(firstRow: Int) throws {
        let source = try image(width: 192, height: 160) { x, y in
            [x >= 32 && y >= firstRow ? 255 : 0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        let field = SelectionSnapField(screenSize: display.size, imageSize: CGSize(width: 192, height: 160), geometry: [
            .init(source: .window(1), side: .minYEdge, position: 49, span: 42...96),
        ], content: pixels.edges(near:position:in:))
        let raw = CGRect(x: 20, y: 20.5, width: 47.5, height: 32)
        var drag = SelectionSnapDrag(
            field: field, operation: .create, start: CGPoint(x: raw.maxX, y: raw.minY),
            timestamp: 0, minimumSize: CGFloat(5).nextUp
        )
        // Y loses window overlap at 67.5 pt. Returning the top to 52.5 pt puts the editor's seventh vote at row 78.
        let result = drag.update(
            rawRect: raw, pointer: CGPoint(x: raw.minX, y: raw.maxY), timestamp: 1,
            bypassed: false, initialPreview: raw
        ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: display.size, imageSize: field.imageSize) }
        #expect(result.guides == (firstRow == 78 ? [.minXEdge] : []))
        #expect(result.rect == (firstRow == 78 ? CGRect(x: 16, y: 20.5, width: 51.5, height: 32) : raw))
    }

    @Test("A held content edge must still win its own votes when a new window edge conflicts")
    func heldContentAtCorner() throws {
        let cases: [(firstRow: Int, blueEnd: Int, jointPeaks: [CGFloat], expected: [CGRectEdge])] = [
            (75, 0, [16], [.minXEdge, .maxYEdge]),
            (78, 0, [], [.minXEdge]),
            (79, 0, [], [.maxYEdge]),
            (78, 92, [17], [.minXEdge]),
            (0, 92, [16, 17], [.minXEdge]),
            (0, 94, [16, 17], [.maxYEdge]),
        ]
        for (firstRow, blueEnd, jointPeaks, expected) in cases {
            let source = try image(width: 192, height: 160) { x, y in
                [x >= 32 && y >= firstRow ? 255 : 0, 0, x >= 34 && y < blueEnd ? 255 : 0, 255]
            }
            let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
            let field = SelectionSnapField(screenSize: display.size, imageSize: CGSize(width: 192, height: 160), geometry: [
                .init(source: .window(1), side: .minYEdge, position: 56, span: 0...96),
            ], content: pixels.edges(near:position:in:))
            let joint = CGRect(x: 16, y: 20.5, width: 51.5, height: 35.5)
            #expect(pixels.edges(near: .minXEdge, position: 16, in: joint).map(\.position) == jointPeaks)
            var drag = SelectionSnapDrag(
                field: field, operation: .create, start: CGPoint(x: 67.5, y: 20.5),
                timestamp: 0, minimumSize: CGFloat(5).nextUp
            )
            func draw(_ y: CGFloat) -> SelectionSnapResult {
                let raw = CGRect(x: 20, y: 20.5, width: 47.5, height: y - 20.5)
                return drag.update(
                    rawRect: raw, pointer: CGPoint(x: 20, y: y), timestamp: 0, bypassed: false, initialPreview: raw
                ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: display.size, imageSize: field.imageSize) }
            }
            #expect(draw(51).guides == [.minXEdge])
            let result = draw(52.5)
            #expect(result.guides == expected)
            #expect(result.rect.minX == (expected.contains(.minXEdge) ? 16 : 20))
            #expect(result.rect.maxY == (expected.contains(.maxYEdge) ? 56 : 52.5))
        }
    }

    @Test("Short text strokes, texture, slow gradients and flat fills give no target")
    func nonEdges() throws {
        var seed: UInt32 = 17
        let source = try image(width: 128) { x, y in
            let intensity: UInt8
            switch x {
            case ..<32:
                let column = (x + 3 * (y / 12)) % 8, row = y % 12
                let ink = (column == 1 && row < 8) || (column < 6 && (row == 1 || row == 4))
                intensity = ink ? 16 : 240
            case 32..<64:
                seed = seed &* 1664525 &+ 1013904223
                intensity = UInt8(seed >> 24)
            case 64..<96:
                intensity = UInt8((x - 64) * 7)
            default:
                intensity = 128
            }
            return [intensity, intensity, intensity, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: CGSize(width: 128, height: 80)))
        for x in [0, 32, 64, 96] {
            let rect = CGRect(x: x, y: 0, width: 32, height: 80)
            #expect(pixels.edges(near: .minXEdge, position: rect.midX, in: rect).isEmpty)
            #expect(pixels.edges(near: .maxYEdge, position: rect.midY, in: rect).isEmpty)
        }
    }

    @Test("Search at display limits only compares pixels that exist on both sides")
    func displayLimits() throws {
        let source = try image { x, y in
            x == 0 || x == 95 || y == 0 || y == 79 ? [255, 0, 0, 255] : [0, 0, 0, 255]
        }
        let pixels = try #require(SelectionSnapPixels(image: source, screenSize: display.size))
        for (side, center, boundary) in [
            (CGRectEdge.minXEdge, CGFloat(0), CGFloat(1)), (.maxXEdge, 96, 95),
            (.maxYEdge, 80, 79), (.minYEdge, 0, 1)
        ] {
            #expect(pixels.edges(near: side, position: center, in: display).map(\.position) == [boundary])
        }
        for invalid in [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            #expect(pixels.edges(near: .minXEdge, position: invalid, in: display).isEmpty)
        }
        #expect(pixels.edges(near: .minYEdge, position: 0, in: .null).isEmpty)
    }
}
