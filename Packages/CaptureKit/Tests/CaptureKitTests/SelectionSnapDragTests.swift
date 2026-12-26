import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("SelectionSnapDrag")
struct SelectionSnapDragTests {
    private let screen = CGSize(width: 400, height: 300)

    @Test("Moving aligns one edge per axis and returns the unrounded size")
    func move() {
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
            .init(source: .window(1), side: .maxXEdge, position: 100, span: 50...200),
            .init(source: .window(2), side: .minYEdge, position: 145, span: 50...200),
        ])
        var drag = SelectionSnapDrag(
            field: field, operation: .move, start: CGPoint(x: 125, y: 130), timestamp: 0, minimumSize: 24
        )
        let result = drag.update(
            rawRect: CGRect(x: 96, y: 102.25, width: 70.25, height: 45.75),
            pointer: CGPoint(x: 130, y: 125), timestamp: 0, bypassed: false
        ) { CaptureDisplayGeometry.pixelAlignedRect($0, backingScale: 1) }

        #expect(result.rect == CGRect(x: 100, y: 99.25, width: 70.25, height: 45.75))
        #expect(result.guides == [.minXEdge, .maxYEdge])
    }

    @Test("Each resize handle moves only its own edges, leaving opposite edges fixed")
    func resizeHandles() {
        let raw = CGRect(x: 52, y: 62, width: 96, height: 76)
        let cases: [(CaptureSelectionResizeHandle, CGPoint, CGRect, [CGRectEdge])] = [
            (.left, .init(x: 52, y: 100), .init(x: 50, y: 62, width: 98, height: 76), [.minXEdge]),
            (.right, .init(x: 148, y: 100), .init(x: 52, y: 62, width: 98, height: 76), [.maxXEdge]),
            (.bottom, .init(x: 100, y: 62), .init(x: 52, y: 60, width: 96, height: 78), [.minYEdge]),
            (.top, .init(x: 100, y: 138), .init(x: 52, y: 62, width: 96, height: 78), [.maxYEdge]),
            (.bottomLeft, .init(x: 52, y: 62), .init(x: 50, y: 60, width: 98, height: 78), [.minXEdge, .minYEdge]),
            (.bottomRight, .init(x: 148, y: 62), .init(x: 52, y: 60, width: 98, height: 78), [.maxXEdge, .minYEdge]),
            (.topLeft, .init(x: 52, y: 138), .init(x: 50, y: 62, width: 98, height: 78), [.minXEdge, .maxYEdge]),
            (.topRight, .init(x: 148, y: 138), .init(x: 52, y: 62, width: 98, height: 78), [.maxXEdge, .maxYEdge]),
        ]
        for (handle, point, expected, guides) in cases {
            var drag = SelectionSnapDrag(
                field: window, operation: .resize(handle), start: .init(x: 100, y: 100), timestamp: 0, minimumSize: 24
            )
            let result = drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: false, align: wholePoints)
            #expect(result.rect == expected, "\(handle)")
            #expect(result.guides == guides, "\(handle)")
        }
    }

    private var window: SelectionSnapField {
        SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
            .init(source: .window(1), side: .minXEdge, position: 50, span: 60...140),
            .init(source: .window(1), side: .maxXEdge, position: 150, span: 60...140),
            .init(source: .window(1), side: .minYEdge, position: 60, span: 50...150),
            .init(source: .window(1), side: .maxYEdge, position: 140, span: 50...150),
        ])
    }

    private func wholePoints(_ rect: CGRect) -> CGRect {
        CaptureDisplayGeometry.pixelAlignedRect(rect, backingScale: 1, in: CGRect(origin: .zero, size: screen))
    }

    @Test("Drawing in all four directions fixes the mouse-down corner")
    func create() {
        let anchor = CGPoint(x: 100, y: 100)
        let cases: [(CGPoint, CGPoint, [CGRectEdge])] = [
            (.init(x: 52, y: 62), .init(x: 50, y: 60), [.minXEdge, .minYEdge]),
            (.init(x: 148, y: 62), .init(x: 100, y: 60), [.maxXEdge, .minYEdge]),
            (.init(x: 52, y: 138), .init(x: 50, y: 100), [.minXEdge, .maxYEdge]),
            (.init(x: 148, y: 138), .init(x: 100, y: 100), [.maxXEdge, .maxYEdge]),
        ]
        for (point, origin, guides) in cases {
            var drag = SelectionSnapDrag(
                field: window, operation: .create, start: anchor, timestamp: 0, minimumSize: CGFloat(5).nextUp
            )
            let raw = CaptureSelectionGeometry.rect(
                from: anchor, to: point, in: CGRect(origin: .zero, size: screen), minSize: .zero
            )
            let result = drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: false, align: wholePoints)
            #expect(result.rect == CGRect(origin: origin, size: CGSize(width: 50, height: 40)))
            #expect(result.guides == guides)
        }
    }

    @Test("Neither raw nor corrected rectangles may violate minimum size or display bounds")
    func constraints() {
        let cases: [(SelectionSnapDrag.Operation, CGPoint, CGPoint, CGRect, CGFloat)] = [
            (.create, .init(x: 42, y: 70), .init(x: 47, y: 120),
             .init(x: 42, y: 70, width: 5, height: 50), CGFloat(5).nextUp),
            (.resize(.left), .init(x: 44, y: 90), .init(x: 48, y: 90),
             .init(x: 48, y: 70, width: 25, height: 50), 24),
            (.move, .init(x: 35, y: 90), .init(x: 30, y: 90),
             .init(x: 1, y: 70, width: 52, height: 50), 24),
        ]
        for (operation, start, pointer, raw, minimum) in cases {
            var drag = SelectionSnapDrag(
                field: window, operation: operation, start: start, timestamp: 0, minimumSize: minimum
            )
            let result = drag.update(rawRect: raw, pointer: pointer, timestamp: 0, bypassed: false, align: wholePoints)
            #expect(result.rect == raw)
            #expect(result.guides.isEmpty)
        }
    }

    @Test(
        "A first resize clamped to the minimum width does not snap back to its starting edge",
        arguments: [CaptureSelectionResizeHandle.left, .right]
    )
    func minimumWidthDeparture(handle: CaptureSelectionResizeHandle) {
        let right = handle == .right
        let initial = CGRect(x: 100, y: 65, width: 27, height: 90)
        let edge = right ? initial.maxX : initial.minX
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
            .init(source: .window(1), side: right ? .maxXEdge : .minXEdge, position: edge, span: 0...200),
        ])
        let direction: CGFloat = right ? -1 : 1
        for (slop, distances) in [(0, [8]), (0, [1, 8]), (4, [8])] {
            let start = CGPoint(x: edge - direction * CGFloat(slop), y: initial.midY)
            var drag = SelectionSnapDrag(
                field: field, operation: .resize(handle), start: start, timestamp: 0,
                minimumSize: 24, initialRect: initial
            )
            for distance in distances {
                let point = CGPoint(x: edge + direction * CGFloat(distance), y: start.y)
                let raw = CaptureSelectionGeometry.resize(
                    initial, handle: handle, to: point, in: CGRect(origin: .zero, size: screen),
                    minSize: CGSize(width: 24, height: 24)
                )
                let result = drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: false, align: wholePoints)
                #expect(result.rect == raw)
                #expect(result.guides.isEmpty)
                #expect(result.rect.width == max(24, initial.width - CGFloat(distance)))
            }
        }
    }

    @Test("Only an approaching side can acquire a target, including on the first drag event")
    func approach() {
        let raw = CGRect(x: 53, y: 70, width: 60, height: 40)
        for start in [CGPoint(x: 75, y: 90), CGPoint(x: 75, y: 84), CGPoint(x: 73, y: 90)] {
            var drag = SelectionSnapDrag(field: window, operation: .move, start: start, timestamp: 0, minimumSize: 24)
            let result = drag.update(
                rawRect: raw, pointer: CGPoint(x: 75, y: 90), timestamp: 0, bypassed: false, align: wholePoints
            )
            #expect(result.rect == raw)
            #expect(result.guides.isEmpty)
        }
    }

    @Test("A fast pass skips only its own axis and requires reliable elapsed time")
    func velocity() {
        for (distance, interval, snapsX) in [(17.0, 0.01, false), (17, 0.03, true), (8, 0.001, true), (17, 0, true)] {
            var drag = SelectionSnapDrag(
                field: window, operation: .move, start: CGPoint(x: 75 + distance, y: 94), timestamp: 1, minimumSize: 24
            )
            let result = drag.update(
                rawRect: CGRect(x: 53, y: 62, width: 60, height: 40),
                pointer: CGPoint(x: 75, y: 90), timestamp: 1 + interval, bypassed: false, align: wholePoints
            )
            #expect(result.rect.origin == CGPoint(x: snapsX ? 50 : 53, y: 60))
            #expect(result.guides == (snapsX ? [.minXEdge, .minYEdge] : [.minYEdge]))
        }
    }

    @Test("Option restores the raw rectangle and release re-evaluates a stationary drag, never a click")
    func bypass() {
        let raw = CGRect(x: 53, y: 70, width: 60, height: 40)
        let point = CGPoint(x: 75, y: 90)
        var drag = SelectionSnapDrag(
            field: window, operation: .move, start: CGPoint(x: 81, y: 90), timestamp: 0, minimumSize: 24
        )
        func update(_ bypassed: Bool) -> SelectionSnapResult {
            drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: bypassed, align: wholePoints)
        }
        #expect(update(true).rect == raw)
        let reapplied = update(false)
        #expect(reapplied.rect.minX == 50)
        #expect(reapplied.guides == [.minXEdge])
        #expect(update(false) == reapplied)
        #expect(update(true).guides.isEmpty)
        #expect(update(false) == reapplied)

        drag = SelectionSnapDrag(field: window, operation: .move, start: point, timestamp: 0, minimumSize: 24)
        #expect(update(true).rect == raw)
        #expect(update(false).guides.isEmpty)
    }

    @Test("Opposite sides compete for one translation and ambiguous window corrections are skipped")
    func competingEdges() {
        let raw = CGRect(x: 46, y: 70, width: 100, height: 50)
        for (farSide, expectedX, guides) in [
            (147.0, 47.0, [CGRectEdge.maxXEdge]),
            (149, 46, []),
            (150, 50, [.minXEdge]),
        ] {
            let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
                .init(source: .window(1), side: .minXEdge, position: 50, span: 0...250),
                .init(source: .window(2), side: .maxXEdge, position: farSide, span: 0...250),
            ])
            var drag = SelectionSnapDrag(
                field: field, operation: .move, start: CGPoint(x: 80, y: 100), timestamp: 0, minimumSize: 24
            )
            let result = drag.update(
                rawRect: raw, pointer: CGPoint(x: 85, y: 100), timestamp: 0, bypassed: false, align: wholePoints
            )
            #expect(result.rect == CGRect(x: expectedX, y: 70, width: 100, height: 50))
            #expect(result.guides == guides)
        }
    }

    @Test("Distance wins across sources, with visible geometry winning an equal correction")
    func geometryAndContent() {
        let cases: [(CGFloat, CGFloat, CGRectEdge)] = [(49, 49, .minXEdge), (50, 50, .maxXEdge)]
        for (pixel, expected, guide) in cases {
            let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
                .init(source: .window(1), side: .maxXEdge, position: 150, span: 0...200),
            ]) { side, _, rect in
                guard side == .minXEdge else { return [] }
                return [.init(source: .content, side: side, position: pixel, span: rect.minY...rect.maxY)]
            }
            var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
            let result = drag.update(
                rawRect: CGRect(x: 48, y: 70, width: 100, height: 50),
                pointer: .init(x: 3, y: 0), timestamp: 0, bypassed: false, align: wholePoints
            )
            #expect(result.rect.minX == expected)
            #expect(result.guides == [guide])
        }
    }

    @Test("A near tie or dense set of peaks in the full search radius disqualifies the content edge",
          arguments: [[CGFloat(52), 53], [49, 51, 54]])
    func pixelAmbiguity(peaks: [CGFloat]) {
        let raw = CGRect(x: 48, y: 70, width: 70, height: 50)
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: []) { side, _, rect in
            guard side == .minXEdge else { return [] }
            return peaks.map { .init(source: .content, side: side, position: $0, span: rect.minY...rect.maxY) }
        }
        var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
        let result = drag.update(
            rawRect: raw, pointer: .init(x: 3, y: 0), timestamp: 0, bypassed: false, align: wholePoints
        )
        #expect(result.rect == raw)
        #expect(result.guides.isEmpty)
    }

    @Test("Initial Retina alignment followed by whole-point editing discards only the odd-pixel edge")
    func retinaHandoff() {
        let image = CGSize(width: 800, height: 600)
        let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: [
            .init(source: .window(1), side: .minYEdge, position: 140, span: 0...300),
        ]) { side, _, rect in
            guard side == .minXEdge else { return [] }
            return [.init(source: .content, side: side, position: 50.5, span: rect.minY...rect.maxY)]
        }
        var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
        let result = drag.update(
            rawRect: CGRect(x: 48.25, y: 72.25, width: 80.5, height: 65.25),
            pointer: .init(x: 4, y: 4), timestamp: 0, bypassed: false
        ) {
            let preview = CaptureDisplayGeometry.pixelAlignedRect($0, backingScale: 2)
            return CaptureDisplayGeometry.editorAlignedRect(preview, screenSize: screen, imageSize: image)
        }

        #expect(result.rect == CGRect(x: 48.25, y: 74.75, width: 80.5, height: 65.25))
        #expect(result.guides == [.maxYEdge])
    }

    @Test("Fractional X and Y scales must each land exactly on a frozen image boundary")
    func fractionalCrop() {
        let image = CGSize(width: 600, height: 525)
        let raw = CGRect(x: 98.25, y: 105.4, width: 120, height: 67)
        func move(x: CGFloat, y: CGFloat, align: (CGRect) -> CGRect) -> SelectionSnapResult {
            let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: [
                .init(source: .window(1), side: .maxXEdge, position: x, span: 0...250),
                .init(source: .window(2), side: .minYEdge, position: y, span: 0...300),
            ])
            var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
            return drag.update(
                rawRect: raw, pointer: .init(x: 4, y: 4), timestamp: 0, bypassed: false, align: align
            )
        }
        func alignNative(_ rect: CGRect) -> CGRect {
            CaptureDisplayGeometry.editorAlignedRect(rect, screenSize: screen, imageSize: image)
        }

        let result = move(x: 101 + 1 / 3, y: 175 + 3 / 7, align: alignNative)
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: alignNative(result.rect), screenSize: screen, imageSize: image
        )
        #expect(result.guides == [.minXEdge, .maxYEdge])
        #expect(crop.origin == CGPoint(x: 152, y: 218))
        #expect(result.rect.size == raw.size)

        // 101 pt survives point alignment but falls at 151.5 source pixels.
        let offGrid = move(x: 101, y: 176, align: wholePoints)
        #expect(offGrid.guides == [.maxYEdge])
        #expect(offGrid.rect.minX == raw.minX)
    }

    @Test("Final perpendicular overlap must cover 24 points and half of the shorter segment")
    func finalOverlap() {
        let cases: [(ClosedRange<CGFloat>, Bool)] = [
            (70...93, false), (70...94, true), (0...90, false), (0...93, true),
        ]
        for (span, snapsX) in cases {
            let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
                .init(source: .window(1), side: .minXEdge, position: 50, span: span),
                .init(source: .window(2), side: .minYEdge, position: 63, span: 0...200),
            ])
            var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
            let result = drag.update(
                rawRect: CGRect(x: 48, y: 60, width: 60, height: 60),
                pointer: .init(x: 2, y: 3), timestamp: 0, bypassed: false, align: wholePoints
            )
            #expect(result.rect.origin == CGPoint(x: snapsX ? 50 : 48, y: 63))
            #expect(result.guides == (snapsX ? [.minXEdge, .minYEdge] : [.minYEdge]))
        }
    }

    @Test("A rejected perpendicular preview must not release a held edge",
          arguments: [CGFloat(299.5), 300], [false, true])
    func initialPreviewOverlap(anchor: CGFloat, transposed: Bool) {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let image = CGSize(width: 1600, height: 1200)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            transposed ? CGPoint(x: y, y: x) : CGPoint(x: x, y: y)
        }
        func window(_ id: CGWindowID, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> WindowInfo {
            let origin = point(x, y), size = point(w, h)
            let frame = CGRect(x: origin.x, y: bounds.height - origin.y - size.y, width: size.x, height: size.y)
            return WindowInfo(id: id, title: "", appName: "Test", frame: frame)
        }
        let field = SelectionSnapField(displayBounds: bounds, imageSize: image, windows: .init(selectable: [
            window(1, 200, 50, 300, 300), window(2, 250, 400, 250, 150),
        ]))
        let start = point(anchor, 100)
        var drag = SelectionSnapDrag(
            field: field, operation: .create, start: start, timestamp: 0, minimumSize: CGFloat(5).nextUp
        )
        func draw(_ x: CGFloat, _ y: CGFloat, bypass: Bool = false, release: Bool = false) -> SelectionSnapResult {
            let end = point(x, y)
            let raw = CaptureSelectionGeometry.rect(from: start, to: end, in: bounds, minSize: .zero)
            return drag.update(
                rawRect: raw, pointer: end, timestamp: 0, bypassed: bypass, allowsAcquisition: !release,
                initialPreview: CaptureDisplayGeometry.pixelAlignedRect(raw, backingScale: 2)
            ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: bounds.size, imageSize: image) }
        }
        let held: CGRectEdge = transposed ? .minYEdge : .minXEdge
        let both: [CGRectEdge] = transposed ? [.maxXEdge, .minYEdge] : [.minXEdge, .maxYEdge]
        #expect(draw(205, 395).guides.isEmpty)
        #expect(draw(204, 395).guides == [held])
        // The editor overlaps 50 of 100 pt. A half-point anchor leaves only 49.5 of 99.5 in quick capture.
        let result = draw(204, 396)
        #expect(result.guides == (anchor == 300 ? both : [held]))
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: result.rect, screenSize: bounds.size, imageSize: image
        )
        #expect((transposed ? image.height - crop.maxY : crop.minX) == 400)
        #expect((transposed ? image.height - crop.minY : crop.maxX) == anchor * 2)
        #expect((transposed ? result.rect.maxX : result.rect.maxY) == (anchor == 300 ? 400 : 396))
        let free = draw(204, 396, bypass: true)
        #expect(free.guides.isEmpty)
        #expect((transposed ? free.rect.minY : free.rect.minX) == 204)
        #expect(draw(204, 396) == result)
        #expect(draw(205, 396, release: true) == result)
    }

    @Test("A conflicting corner keeps the independently valid lock even if the new edge fits",
          arguments: [false, true], [CGFloat(249), 250])
    func heldCorner(transposed: Bool, otherSpan: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let image = CGSize(width: 1600, height: 1200)
        let xSpan = transposed ? otherSpan : 250
        let ySpan = transposed ? 250 : otherSpan
        let field = SelectionSnapField(displayBounds: bounds, imageSize: image, windows: .init(selectable: [
            WindowInfo(id: 1, title: "", appName: "Front", frame: CGRect(x: 200, y: 300 - xSpan, width: 300, height: 300)),
            WindowInfo(id: 2, title: "", appName: "Back", frame: CGRect(x: ySpan, y: 250, width: 250, height: 150)),
        ]))
        let start = CGPoint(x: 299.5, y: 299.5)
        var drag = SelectionSnapDrag(
            field: field, operation: .create, start: start, timestamp: 0, minimumSize: CGFloat(5).nextUp
        )
        func draw(_ x: CGFloat, _ y: CGFloat, release: Bool = false) -> SelectionSnapResult {
            let end = transposed ? CGPoint(x: y, y: x) : CGPoint(x: x, y: y)
            let raw = CaptureSelectionGeometry.rect(from: start, to: end, in: bounds, minSize: .zero)
            return drag.update(
                rawRect: raw, pointer: end, timestamp: 1, bypassed: false, allowsAcquisition: !release,
                initialPreview: CaptureDisplayGeometry.pixelAlignedRect(raw, backingScale: 2)
            ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: bounds.size, imageSize: image) }
        }
        let held: CGRectEdge = transposed ? .minYEdge : .minXEdge
        #expect(draw(205, 205).guides.isEmpty)
        #expect(draw(204, 205).guides == [held])
        let result = draw(204, 204)
        #expect(result.guides == [held])
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: result.rect, screenSize: bounds.size, imageSize: image
        )
        #expect((transposed ? image.height - crop.maxY : crop.minX) == 400)
        #expect((transposed ? image.height - crop.minY : crop.maxX) == 599)
        #expect((transposed ? result.rect.minX : result.rect.minY) == 204)
        #expect(draw(204, 204, release: true) == result)
    }

    @Test("Initial projection tries only eligible edges, in lock order, and rechecks the final span",
          arguments: [false, true])
    func initialProjectionChoices(rejectInEditor: Bool) {
        let axes: [[CGRectEdge]] = [[], [.minXEdge], [.minYEdge], [.minXEdge, .minYEdge]]
        let anchor = CGPoint(x: 299.5, y: 299.5)
        let image = CGSize(width: 800, height: 600)
        for previous in axes {
            // With both edges held, ease by different distances to change both voting intervals.
            let easing = previous.count == 2
            let pointer = easing ? CGPoint(x: 206, y: 207) : CGPoint(x: 204, y: 204)
            let corner = easing ? CGPoint(x: 203, y: 205) : CGPoint(x: 200, y: 200)
            for joint in axes {
                for single in axes {
                    let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: []) { side, _, rect in
                        let span = side.isX ? rect.minY...rect.maxY : rect.minX...rect.maxX
                        let editor = span.upperBound == 300
                        if span.lowerBound == (side.isX ? corner.y : corner.x) {
                            if editor == rejectInEditor && !joint.contains(side) { return [] }
                        } else if editor && span.lowerBound == (side.isX ? pointer.y : pointer.x),
                                  !single.contains(side) { return [] }
                        return [.init(source: .content, side: side, position: 200, span: span)]
                    }
                    var drag = SelectionSnapDrag(
                        field: field, operation: .create, start: anchor, timestamp: 0, minimumSize: CGFloat(5).nextUp
                    )
                    var projections = 0
                    func draw(_ p: CGPoint) -> SelectionSnapResult {
                        let raw = CGRect(x: p.x, y: p.y, width: anchor.x - p.x, height: anchor.y - p.y)
                        return drag.update(rawRect: raw, pointer: p, timestamp: 0, bypassed: false, initialPreview: raw) {
                            projections += 1
                            return CaptureDisplayGeometry.editorAlignedRect($0, screenSize: screen, imageSize: image)
                        }
                    }
                    let first = draw(CGPoint(x: previous.contains(.minXEdge) ? 204 : 205,
                                             y: previous.contains(.minYEdge) ? 204 : 205))
                    #expect(first.guides == previous)
                    projections = 0
                    let result = draw(pointer)
                    let expected: [CGRectEdge]
                    if joint.count == 2 { expected = joint }
                    else if previous.count == 1, single.contains(previous[0]) { expected = previous }
                    else if joint.count == 1, single.contains(joint[0]) { expected = joint }
                    else { expected = easing ? Array(single.prefix(1)) : [] }
                    let label = "previous \(previous), joint \(joint), single \(single)"
                    #expect(result.guides == (easing ? [] : expected), Comment(rawValue: label))
                    #expect(result.rect.minX == (expected.contains(.minXEdge) ? corner.x : pointer.x), Comment(rawValue: label))
                    #expect(result.rect.minY == (expected.contains(.minYEdge) ? corner.y : pointer.y), Comment(rawValue: label))
                    #expect(result.rect.maxX == anchor.x && result.rect.maxY == anchor.y)
                    // Two reachability checks, then at most one joint and two single two-grid projections.
                    #expect(projections <= (joint.count == 2 ? 4 : 8))
                }
            }
        }
    }

    @Test("Enter at 4, hold through 5, then ease out to 8 without accumulating corrections")
    func softRelease() {
        var drag = SelectionSnapDrag(
            field: window, operation: .move, start: .init(x: 78, y: 90), timestamp: 0, minimumSize: 24
        )
        let steps: [(CGFloat, CGFloat, Bool)] = [
            (55, 55, false), (54, 50, true), (55, 50, true), (53, 50, true),
            (56, 53, false), (57, 55, false), (55, 50, true), (58, 58, false),
            (57, 57, false), (54, 50, true), (45, 50, true), (44, 47, false), (42, 42, false),
        ]
        for (x, expected, exact) in steps {
            let result = drag.update(
                rawRect: CGRect(x: x, y: 70, width: 60, height: 50),
                pointer: .init(x: x + 20, y: 90), timestamp: 0, bypassed: false, align: wholePoints
            )
            #expect(wholePoints(result.rect).minX == expected, "raw x = \(x)")
            #expect(result.guides == (exact ? [.minXEdge] : []), "raw x = \(x)")
        }
    }

    @Test("A held pixel edge follows its new span and disappears when a different peak replaces it")
    func recheckContent() {
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: []) { side, center, rect in
            let peak: CGFloat = rect.minY >= 160 ? 52 : 50
            guard side == .minXEdge, abs(center - peak) <= 6 else { return [] }
            return [.init(source: .content, side: side, position: peak, span: rect.minY...rect.maxY)]
        }
        var drag = SelectionSnapDrag(
            field: field, operation: .move, start: .init(x: 80, y: 90), timestamp: 0, minimumSize: 24
        )
        func move(_ x: CGFloat, _ y: CGFloat) -> SelectionSnapResult {
            drag.update(
                rawRect: CGRect(x: x, y: y, width: 60, height: 50),
                pointer: .init(x: x + 20, y: y + 20), timestamp: 0, bypassed: false, align: wholePoints
            )
        }
        #expect(move(53, 70).guides == [.minXEdge])
        #expect(wholePoints(move(57, 130).rect).minX == 55)
        #expect(move(54, 135).rect.minX == 50)
        #expect(move(53, 160).rect.minX == 53)
        #expect(move(53, 160).guides.isEmpty)
        #expect(move(53, 165).guides.isEmpty)
        #expect(move(52, 165).guides == [.minXEdge])
    }

    @Test("Losing a side or a visible window segment gives one raw update before another acquisition")
    func adjacentTargets() {
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: [
            .init(source: .window(1), side: .minXEdge, position: 50, span: 65...130),
            .init(source: .window(2), side: .minXEdge, position: 122, span: 65...130),
            .init(source: .window(2), side: .minXEdge, position: 122, span: 170...250),
        ])
        var drag = SelectionSnapDrag(
            field: field, operation: .move, start: .init(x: 80, y: 90), timestamp: 0, minimumSize: 24
        )
        func move(_ x: CGFloat, _ y: CGFloat, _ time: Double) -> SelectionSnapResult {
            drag.update(
                rawRect: CGRect(x: x, y: y, width: 60, height: 50),
                pointer: .init(x: x + 20, y: y + 20), timestamp: time, bypassed: false, align: wholePoints
            )
        }
        #expect(move(53, 70, 0).guides == [.minXEdge])
        #expect(move(55, 70, 1).rect.minX == 50)
        let released = move(58, 70, 2)
        #expect(released.rect.minX == 58)
        #expect(released.guides.isEmpty)
        #expect(move(58, 70, 3) == released)
        #expect(move(59, 70, 4).guides == [.maxXEdge])
        #expect(move(60, 180, 5).guides.isEmpty)
        #expect(move(61, 180, 6).rect.maxX == 122)
    }

    @Test("A fractional-scale translation shared by both sides is one correction")
    func matchingFractionalCorrections() {
        let image = CGSize(width: 600, height: 525)
        let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: [
            .init(source: .window(1), side: .minXEdge, position: 100 / 1.5, span: 0...250),
            .init(source: .window(1), side: .maxXEdge, position: 256 / 1.5, span: 0...250),
        ])
        var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
        let result = drag.update(
            rawRect: CGRect(x: 64, y: 60, width: 104, height: 80),
            pointer: .init(x: 4, y: 0), timestamp: 0, bypassed: false
        ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: screen, imageSize: image) }
        #expect(result.guides.count == 1)
        #expect(result.rect.minX == CGFloat(100) / 1.5)
        #expect(result.rect.width == 104)
    }

    @Test("Moving away from the nearest pixel peak does not jump to a more distant peak")
    func departingNearestPeak() {
        let field = SelectionSnapField(screenSize: screen, imageSize: screen, geometry: []) { side, _, rect in
            guard side == .minXEdge else { return [] }
            return [47, 51].map { .init(source: .content, side: side, position: $0, span: rect.minY...rect.maxY) }
        }
        var drag = SelectionSnapDrag(field: field, operation: .move, start: .zero, timestamp: 0, minimumSize: 24)
        let raw = CGRect(x: 48, y: 70, width: 70, height: 50)
        let result = drag.update(
            rawRect: raw, pointer: .init(x: 1, y: 0), timestamp: 0, bypassed: false, align: wholePoints
        )
        #expect(result.rect == raw)
        #expect(result.guides.isEmpty)
    }

    @Test("Snapping to the right and bottom of a display allows the last image boundaries")
    func displayBoundaries() {
        let image = CGSize(width: 800, height: 600)
        let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: [
            .init(source: .display, side: .maxXEdge, position: 400, span: 0...300),
            .init(source: .display, side: .minYEdge, position: 0, span: 0...400),
        ])
        var drag = SelectionSnapDrag(
            field: field, operation: .move, start: .init(x: 350, y: 40), timestamp: 0, minimumSize: 24
        )
        let result = drag.update(
            rawRect: CGRect(x: 316, y: 3, width: 80, height: 70),
            pointer: .init(x: 353, y: 38), timestamp: 0, bypassed: false, align: wholePoints
        )
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: wholePoints(result.rect), screenSize: screen, imageSize: image
        )
        #expect(result.rect == CGRect(x: 320, y: 0, width: 80, height: 70))
        #expect(result.guides == [.maxXEdge, .minYEdge])
        #expect(crop == CGRect(x: 640, y: 460, width: 160, height: 140))
    }

    @Test("Fractional display endpoints survive a one-ULP round trip, never a full pixel beyond the display")
    func fractionalDisplayBoundaries() {
        let size = CGSize(width: 1680, height: 1050)
        let image = CGSize(width: 2880, height: 1800)
        let field = SelectionSnapField(
            displayBounds: CGRect(origin: .zero, size: size), imageSize: image, windows: .init(selectable: [])
        )
        let anchor = CGPoint(x: 2779 / (image.width / size.width), y: 2 / (image.height / size.height))
        func aligned(_ rect: CGRect) -> CGRect {
            CaptureDisplayGeometry.editorAlignedRect(rect, screenSize: size, imageSize: image)
        }
        func resize(to point: CGPoint) -> SelectionSnapResult {
            let raw = CGRect(x: anchor.x, y: anchor.y, width: point.x - anchor.x, height: point.y - anchor.y)
            var drag = SelectionSnapDrag(
                field: field, operation: .resize(.topRight), start: CGPoint(x: point.x - 2, y: point.y - 2),
                timestamp: 0, minimumSize: 24
            )
            return drag.update(rawRect: raw, pointer: point, timestamp: 0, bypassed: false, align: aligned)
        }
        let point = CGPoint(x: size.width - 3, y: size.height - 3)
        let result = resize(to: point)
        #expect(result.guides == [.maxXEdge, .maxYEdge])
        let crop = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: aligned(result.rect), screenSize: size, imageSize: image
        )
        #expect(crop.maxX == image.width)
        #expect(crop.minY == 0)

        let beyondRight = CGPoint(x: size.width + size.width / image.width, y: point.y)
        let beyondTop = CGPoint(x: point.x, y: size.height + size.height / image.height)
        #expect(resize(to: beyondRight).guides.isEmpty)
        #expect(resize(to: beyondTop).guides.isEmpty)
    }

    @Test("A correction must leave more than five points after the free anchor is rounded")
    func initialPreviewMinimum() {
        let image = CGSize(width: 600, height: 450)
        let edge = CGFloat(302) / 1.5
        let field = SelectionSnapField(screenSize: screen, imageSize: image, geometry: [
            .init(source: .window(1), side: .maxXEdge, position: edge, span: 0...300)
        ])
        for x: CGFloat in [196, 196.3] {
            var drag = SelectionSnapDrag(
                field: field, operation: .create, start: CGPoint(x: x, y: 50), timestamp: 0,
                minimumSize: CGFloat(5).nextUp
            )
            let raw = CGRect(x: x, y: 50, width: 203 - x, height: 100)
            let free = CaptureDisplayGeometry.pixelAlignedRect(raw, backingScale: 2)
            let result = drag.update(
                rawRect: raw, pointer: CGPoint(x: 203, y: 150), timestamp: 1, bypassed: false, initialPreview: free
            ) { CaptureDisplayGeometry.editorAlignedRect($0, screenSize: screen, imageSize: image) }
            #expect(result.guides == (x == 196 ? [.maxXEdge] : []))
            #expect(result.rect.minX == free.minX)
            #expect(abs(result.rect.maxX - (x == 196 ? edge : free.maxX)) < 1e-6)
        }
    }

    @Test("Crossing the draw anchor releases the old side without disturbing the orthogonal lock")
    func reverseWhileDrawing() {
        let anchor = CGPoint(x: 100.5, y: 100.5)
        var drag = SelectionSnapDrag(
            field: window, operation: .create, start: anchor, timestamp: 0, minimumSize: CGFloat(5).nextUp
        )
        func draw(to x: CGFloat) -> SelectionSnapResult {
            let point = CGPoint(x: x, y: 138)
            let raw = CaptureSelectionGeometry.rect(
                from: anchor, to: point, in: CGRect(origin: .zero, size: screen), minSize: .zero
            )
            return drag.update(
                rawRect: raw, pointer: point, timestamp: 0, bypassed: false, initialPreview: raw, align: wholePoints
            )
        }
        let forward = draw(to: 148)
        #expect(forward.guides == [.maxXEdge, .maxYEdge])
        #expect(forward.rect == CGRect(origin: anchor, size: CGSize(width: 49.5, height: 39.5)))
        let reversed = draw(to: 53)
        #expect(reversed.rect == CGRect(x: 53, y: 100.5, width: 47.5, height: 39.5))
        #expect(reversed.guides == [.maxYEdge])
        #expect(draw(to: 53) == reversed)
        let reacquired = draw(to: 52)
        #expect(reacquired.guides == [.minXEdge, .maxYEdge])
        #expect(reacquired.rect == CGRect(x: 50, y: 100.5, width: 50.5, height: 39.5))
    }
}
