import AnnotationKit
import CapsoTestSupport
import CoreGraphics
import Testing

@Suite("Pixel ruler annotations")
struct RulerObjectTests {
    private func render(
        in viewport: CGRect, zoomScale: CGFloat, draw: (CGContext) -> Void
    ) throws -> CGImage {
        let context = try makeFlippedWhiteCanvas(
            width: Int(viewport.width * zoomScale), height: Int(viewport.height * zoomScale)
        )
        context.scaleBy(x: zoomScale, y: zoomScale)
        context.translateBy(x: -viewport.minX, y: -viewport.minY)
        draw(context)
        return try #require(context.makeImage())
    }

    @Test("At 200% on a 2× screenshot, the full 16 pt reading flips left of the viewport edge")
    func zoomedRightEdge() throws {
        let viewport = CGRect(x: 140, y: 46, width: 160, height: 128)
        let ruler = RulerObject(
            start: CGPoint(x: 292, y: 126), end: CGPoint(x: 292, y: 94),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 500, height: 300)
        )
        let preview = ruler.presentation(in: viewport, zoomScale: 1)
        let image = try render(in: viewport, zoomScale: 1, draw: preview.render)
        #expect(samplePixel(image, x: 88, y: 64).g < 100)
        #expect(samplePixel(image, x: 133, y: 64).g < 100)
        let unit = meanBrightness(image, in: CGRect(x: 114, y: 58, width: 14, height: 12))
        let fill = meanBrightness(image, in: CGRect(x: 114, y: 54, width: 14, height: 3))
        #expect(unit > fill + 15)
        let label = CGPoint(x: 250, y: 110)
        #expect(preview.bounds.contains(label))
        #expect(preview.hitTest(point: label, threshold: 0))
        #expect(!preview.hitTest(point: CGPoint(x: 350, y: 110), threshold: 0))
    }

    @Test("Horizontal labels stay inside the left, top, bottom and corner of a zoomed viewport", arguments: [
        (CGPoint(x: 140, y: 78), CGPoint(x: 30, y: 39)),
        (CGPoint(x: 180, y: 46), CGPoint(x: 80, y: 25)),
        (CGPoint(x: 180, y: 110), CGPoint(x: 80, y: 103)),
        (CGPoint(x: 220, y: 46), CGPoint(x: 130, y: 25)),
    ])
    func zoomedEdges(center: CGPoint, label: CGPoint) throws {
        let viewport = CGRect(x: 140, y: 46, width: 80, height: 64)
        let ruler = RulerObject(
            start: CGPoint(x: center.x + 16, y: center.y), end: CGPoint(x: center.x - 16, y: center.y),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 500, height: 300)
        )
        let preview = ruler.presentation(in: viewport, zoomScale: 2)
        let image = try render(in: viewport, zoomScale: 2, draw: preview.render)
        for offset in [-22, 22] {
            #expect(samplePixel(image, x: Int(label.x) + offset, y: Int(label.y)).g < 100)
        }
        let point = CGPoint(x: viewport.minX + label.x / 2, y: viewport.minY + label.y / 2)
        #expect(viewport.contains(preview.bounds))
        #expect(preview.bounds.contains(point))
        #expect(preview.hitTest(point: point, threshold: 0))
    }

    @Test("A narrow image intersection at fractional zoom keeps a full-size label above the span")
    func narrowZoomedCrop() throws {
        let viewport = CGRect(x: 144, y: 48, width: 192, height: 192)
        let ruler = RulerObject(
            start: CGPoint(x: 172, y: 128), end: CGPoint(x: 172, y: 160),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 240, height: 300)
        )
        let preview = ruler.presentation(in: viewport, zoomScale: 0.75)
        let image = try render(in: viewport, zoomScale: 0.75, draw: preview.render)
        #expect(samplePixel(image, x: 8, y: 35).g < 100)
        #expect(samplePixel(image, x: 52, y: 35).g < 100)
        #expect(samplePixel(image, x: 21, y: 72).g < 100)
        #expect(preview.bounds.maxX <= ruler.imageSize.width)
        #expect(preview.hitTest(point: CGPoint(x: 184, y: 95), threshold: 0))
    }

    @Test("Ruler handles belong to real endpoints of a positive visible span", arguments: [
        (159, 160, true, true), (159, 200, true, false), (160, 200, false, false),
        (-40, 1, false, true), (-40, 0, false, false), (-40, 200, false, false)
    ])
    func visibleEndpoints(low: Int, high: Int, lowerVisible: Bool, upperVisible: Bool) {
        let crop = CGRect(x: 0, y: 0, width: 160, height: 160)
        for vertical in [false, true] {
            func point(_ n: Int) -> CGPoint {
                vertical ? CGPoint(x: 160, y: n) : CGPoint(x: n, y: 160)
            }
            for reverse in [false, true] {
                let ruler = RulerObject(
                    start: point(reverse ? high : low), end: point(reverse ? low : high),
                    pixelsPerPoint: 2, unit: .pixels, imageSize: CGSize(width: 320, height: 320)
                )
                let zoomed = ruler.visibleEndpoints(in: crop)
                #expect(zoomed.start == ((reverse ? upperVisible : lowerVisible) ? ruler.start : nil))
                #expect(zoomed.end == ((reverse ? lowerVisible : upperVisible) ? ruler.end : nil))
                ruler.imageSize = crop.size
                let clipped = ruler.visibleEndpoints()
                #expect(clipped.start == zoomed.start && clipped.end == zoomed.end)
                #expect(ruler.bounds.isNull == (low >= 160 || high <= 0))
                if low == 160 {
                    ruler.move(by: vertical ? CGSize(width: 0, height: -60) : CGSize(width: -60, height: 0))
                    let restored = ruler.visibleEndpoints()
                    #expect(restored.start == ruler.start && restored.end == ruler.end)
                    #expect(ruler.reading == "40 px")
                }
            }
        }
    }

    @Test("Panning past the midpoint leaves only the visible shaft and tick selectable")
    func partiallyVisible() throws {
        let viewport = CGRect(x: 140, y: 46, width: 160, height: 128)
        let ruler = RulerObject(
            start: CGPoint(x: 270, y: 110), end: CGPoint(x: 390, y: 110),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 500, height: 300)
        )
        let preview = ruler.presentation(in: viewport, zoomScale: 1)
        let image = try render(in: viewport, zoomScale: 1, draw: preview.render)
        #expect(samplePixel(image, x: 158, y: 64).g < 100)
        #expect(samplePixel(image, x: 130, y: 58).g < 100)
        #expect(meanBrightness(image, in: CGRect(x: 0, y: 0, width: 160, height: 52)) == 255)
        #expect(preview.bounds.minY > 96)
        #expect(preview.bounds.maxX == viewport.maxX)
        #expect(preview.hitTest(point: CGPoint(x: 280, y: 110), threshold: 0))
        #expect(!preview.hitTest(point: CGPoint(x: 270, y: 85), threshold: 0))
        #expect(!preview.hitTest(point: CGPoint(x: 305, y: 110), threshold: 8))
    }

    @Test("The reading stays the same size and position on screen as the measured pixels grow")
    func zoomInvariantReading() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 288, y: 240), end: CGPoint(x: 320, y: 240),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 608, height: 480)
        )
        func label(at zoom: CGFloat) throws -> CGImage {
            let viewport = CGRect(x: 304 - 96 / zoom, y: 240 - 64 / zoom, width: 192 / zoom, height: 128 / zoom)
            let preview = ruler.presentation(in: viewport, zoomScale: zoom)
            let image = try render(in: viewport, zoomScale: zoom, draw: preview.render)
            #expect(samplePixel(image, x: 96, y: 64).g < 100)
            #expect(samplePixel(image, x: 96, y: 66).g > 245)
            let tickX = 96 - Int(16 * zoom)
            #expect(samplePixel(image, x: tickX, y: 58).g < 100)
            #expect(samplePixel(image, x: tickX, y: 54).g > 210)
            return try #require(image.cropping(to: CGRect(x: 64, y: 20, width: 64, height: 33)))
        }
        let original = try label(at: 1)
        let enlarged = try label(at: 4)
        #expect(maxChannelDifference(original, enlarged) == 0)
    }

    @Test("A preview leaves export untouched and keeps its reading when the ruler moves offscreen")
    func independentPresentation() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 192, y: 110), end: CGPoint(x: 224, y: 110),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 500, height: 300)
        )
        let canvas = CGRect(origin: .zero, size: ruler.imageSize)
        let before = try render(in: canvas, zoomScale: 1, draw: ruler.render)
        let viewport = CGRect(x: 140, y: 46, width: 160, height: 128)
        let preview = ruler.presentation(in: viewport, zoomScale: 1)
        let visible = try render(in: viewport, zoomScale: 1, draw: preview.render)
        let after = try render(in: canvas, zoomScale: 1, draw: ruler.render)
        #expect(maxChannelDifference(before, after) == 0)
        ruler.move(by: CGSize(width: 200, height: 0))
        ruler.unit = .pixels
        ruler.style.color = .blue
        let retained = try render(in: viewport, zoomScale: 1, draw: preview.render)
        #expect(maxChannelDifference(visible, retained) == 0)
        #expect(preview.hitTest(point: CGPoint(x: 208, y: 85), threshold: 0))
        let hidden = ruler.presentation(in: viewport, zoomScale: 1)
        let empty = try render(in: viewport, zoomScale: 1, draw: hidden.render)
        #expect(meanBrightness(empty) == 255)
        #expect(hidden.bounds.isNull)
        #expect(!hidden.hitTest(point: ruler.start, threshold: 0))
    }

    @Test("An invalid zoom cannot create a selection target", arguments: [CGFloat.zero, -1, .nan, .infinity])
    func invalidZoom(scale: CGFloat) {
        let ruler = RulerObject(
            start: CGPoint(x: 20, y: 60), end: CGPoint(x: 52, y: 60),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 100, height: 100)
        )
        let preview = ruler.presentation(in: CGRect(origin: .zero, size: ruler.imageSize), zoomScale: scale)
        #expect(preview.bounds.isNull)
        #expect(!preview.hitTest(point: ruler.start, threshold: 4))
    }

    @Test("Only a measurement endpoint at the image limit reaches an edge")
    func imageEdges() {
        let ruler = RulerObject(
            start: CGPoint(x: 150, y: 0), end: CGPoint(x: 100, y: 0),
            pixelsPerPoint: 2, unit: .pixels, imageSize: CGSize(width: 300, height: 210)
        )
        let viewport = CGRect(x: 100, y: 0, width: 100, height: 100)
        #expect(!ruler.presentation(in: viewport, zoomScale: 2).bounds.isNull)
        #expect(!ruler.reachesImageEdge)
        ruler.move(by: CGSize(width: -100, height: 20))
        #expect(ruler.reachesImageEdge)
        ruler.move(by: CGSize(width: 250, height: 0))
        #expect(ruler.reachesImageEdge)
        ruler.setEndpoints(start: CGPoint(x: 90, y: 210), end: CGPoint(x: 90, y: 165))
        #expect(ruler.reachesImageEdge)
        ruler.imageSize.height = 220
        #expect(!ruler.reachesImageEdge)
        ruler.move(by: CGSize(width: 0, height: -165))
        #expect(ruler.reachesImageEdge)
    }

    @MainActor
    @Test("A paste with unknown density keeps its reading and uses the new canvas", arguments: [
        CGFloat?.none, 0, -1, .nan, .infinity,
    ])
    func crossDocumentPaste(density: CGFloat?) throws {
        let original = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let destination = AnnotationDocument(imageSize: CGSize(width: 140, height: 120))
        let ruler = RulerObject(
            start: CGPoint(x: 124, y: 30), end: CGPoint(x: 124, y: 78),
            pixelsPerPoint: 2, unit: .points, imageSize: original.imageSize
        )
        original.addObject(ruler)
        let clipboard = AnnotationClipboard()
        #expect(clipboard.copySelection(from: original))
        #expect(clipboard.paste(into: destination, offset: .zero, pixelsPerPoint: density))
        let pasted = try #require(destination.selectedObject as? RulerObject)
        #expect(pasted.imageSize == destination.imageSize)
        #expect(pasted.reading == "24 pt")
        #expect(pasted.bounds.maxX <= destination.imageSize.width)
        #expect(ruler.imageSize == original.imageSize)
        destination.undo()
        destination.redo()
        #expect(destination.objects.first?.bounds == pasted.bounds)
    }

    @MainActor
    @Test("Pasted pixel lengths use destination points through edits, undo and export", arguments: [(2, 1), (1, 2)])
    func pastedRulerDensity(from: Int, to: Int) throws {
        let source = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let destination = AnnotationDocument(imageSize: CGSize(width: 240, height: 180))
        let ruler = RulerObject(
            start: CGPoint(x: 80, y: 120), end: CGPoint(x: 128, y: 120),
            pixelsPerPoint: CGFloat(from), unit: .pixels, imageSize: source.imageSize
        )
        source.addObject(ruler)
        let clipboard = AnnotationClipboard()
        #expect(clipboard.copySelection(from: source))
        #expect(clipboard.paste(into: destination, offset: .zero, pixelsPerPoint: CGFloat(to)))
        let pasted = try #require(destination.selectedObject as? RulerObject)
        #expect(pasted.reading == "48 px")
        destination.beginDrag()
        pasted.unit = .points
        pasted.setEndpoints(start: pasted.start, end: CGPoint(x: 152, y: 120))
        destination.endDrag()
        #expect(pasted.reading == "\(72 / to) pt")
        destination.undo()
        destination.undo()
        #expect(destination.objects.isEmpty)
        destination.redo()
        let restored = try #require(destination.objects.first as? RulerObject)
        #expect(restored.pixelsPerPoint == CGFloat(to))
        #expect(restored.reading == "48 px")
        destination.redo()
        let edited = try #require(destination.objects.first as? RulerObject)
        #expect(edited.reading == "\(72 / to) pt")
        #expect(ruler.reading == "48 px")
        #expect(ruler.pixelsPerPoint == CGFloat(from))

        let fresh = RulerObject(
            start: ruler.start, end: CGPoint(x: 152, y: 120),
            pixelsPerPoint: CGFloat(to), unit: .points, imageSize: destination.imageSize
        )
        let image = try makeSolidImage(width: 240, height: 180, rgba: .white)
        let expected = try #require(AnnotationRenderer.render(sourceImage: image, objects: [fresh]))
        let exported = try #require(AnnotationRenderer.render(sourceImage: image, objects: [edited.copyForRendering()]))
        #expect(maxChannelDifference(exported, expected) == 0)
    }

    @Test("The same 48 source pixels read as 24 points on a 2× screenshot")
    func sourceUnits() {
        let ruler = RulerObject(
            start: CGPoint(x: 616, y: 308), end: CGPoint(x: 664, y: 308),
            pixelsPerPoint: 2, unit: .pixels, imageSize: CGSize(width: 1280, height: 720)
        )
        #expect(ruler.reading == "48 px")
        ruler.unit = .points
        #expect(ruler.reading == "24 pt")
    }

    @Test("Dragging back up snaps to vertical pixel edges and rounds only the displayed points")
    func verticalReading() {
        let ruler = RulerObject(
            start: CGPoint(x: 111.8, y: 73.2), end: CGPoint(x: 108, y: 40.7),
            pixelsPerPoint: 3, unit: .points, imageSize: CGSize(width: 240, height: 120)
        )
        #expect(ruler.start == CGPoint(x: 112, y: 73))
        #expect(ruler.end == CGPoint(x: 112, y: 41))
        #expect(ruler.reading == "10.67 pt")
        ruler.unit = .pixels
        #expect(ruler.reading == "32 px")
    }

    @Test("Editing both endpoints changes axis without losing the half-point or reversing the drag")
    func endpointEdit() {
        let ruler = RulerObject(
            start: CGPoint(x: 80, y: 80), end: CGPoint(x: 80, y: 120),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 220, height: 200)
        )
        ruler.setEndpoints(start: CGPoint(x: 150, y: 82), end: CGPoint(x: 101, y: 85))
        #expect(ruler.start == CGPoint(x: 150, y: 82))
        #expect(ruler.end == CGPoint(x: 101, y: 82))
        #expect(ruler.reading == "24.5 pt")
    }

    @Test("A ruler can be selected, duplicated and moved independently, then restored in one undo step")
    @MainActor
    func documentEdits() throws {
        let size = CGSize(width: 360, height: 240)
        let document = AnnotationDocument(imageSize: size)
        let original = RulerObject(
            start: CGPoint(x: 60, y: 110), end: CGPoint(x: 108, y: 110),
            pixelsPerPoint: 2, unit: .points, imageSize: size
        )
        document.addObject(original)
        #expect(document.selectedObjectID == original.id)
        #expect(document.duplicateSelected(by: CGSize(width: 100, height: 40)))
        let duplicate = try #require(document.selectedObject as? RulerObject)
        #expect(duplicate.id != original.id)
        #expect(document.objectAt(point: CGPoint(x: 175, y: 150))?.id == duplicate.id)

        document.beginDrag()
        document.moveObject(id: duplicate.id, by: CGSize(width: 10, height: 4))
        duplicate.setEndpoints(start: duplicate.start, end: CGPoint(x: 230, y: 154))
        duplicate.unit = .pixels
        document.endDrag()
        #expect(duplicate.reading == "60 px")
        #expect(original.reading == "24 pt")
        #expect(original.start == CGPoint(x: 60, y: 110))

        document.undo()
        let restored = try #require(document.objects.last as? RulerObject)
        #expect(restored.start == CGPoint(x: 160, y: 150))
        #expect(restored.reading == "24 pt")
        document.redo()
        let edited = try #require(document.objects.last as? RulerObject)
        #expect(edited.end == CGPoint(x: 230, y: 154))
        #expect(edited.reading == "60 px")
    }

    @Test("Resizing the screenshot preserves the measurement and uses the new canvas across undo and redo")
    @MainActor
    func resizedSelection() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let ruler = RulerObject(
            start: CGPoint(x: 160, y: 100), end: CGPoint(x: 160, y: 150),
            pixelsPerPoint: 2, unit: .pixels, imageSize: document.imageSize
        )
        document.addObject(ruler)
        document.beginDrag()
        ruler.setEndpoints(start: ruler.start, end: CGPoint(x: 160, y: 161))
        document.endDrag()
        let smaller = CGSize(width: 180, height: 240)
        document.updateImageSizePreservingObjects(size: smaller)
        #expect(ruler.imageSize == smaller)

        let larger = CGSize(width: 320, height: 270)
        document.updateImageSizePreservingObjects(size: larger, objectOffset: CGSize(width: 24, height: 10))
        #expect(ruler.imageSize == larger)
        #expect(ruler.start == CGPoint(x: 184, y: 110))
        document.undo()
        let restored = try #require(document.objects.first as? RulerObject)
        #expect(restored.imageSize == larger)
        #expect(restored.end == CGPoint(x: 184, y: 160))
        document.redo()
        let edited = try #require(document.objects.first as? RulerObject)
        #expect(edited.imageSize == larger)
        #expect(edited.end == CGPoint(x: 184, y: 171))
    }

    @Test("The 2× export has a four-pixel red shaft, white halo and end ticks without preview guides")
    func horizontalExport() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 96, y: 130), end: CGPoint(x: 144, y: 130),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 240, height: 180)
        )
        let source = try makeSolidImage(width: 240, height: 180, rgba: .black)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        let srgb = try makeBitmapContext(width: 240, height: 180)
        srgb.draw(image, in: CGRect(x: 0, y: 0, width: 240, height: 180))
        let rendered = try #require(srgb.makeImage())
        for y in 128...131 {
            let shaft = samplePixel(rendered, x: 120, y: y)
            #expect(shaft.r >= 250 && (55...63).contains(shaft.g) && (44...52).contains(shaft.b))
        }
        #expect(samplePixel(image, x: 120, y: 132).g > 200)
        #expect(samplePixel(image, x: 120, y: 134).r == 0)
        for x in [96, 144] {
            #expect(samplePixel(image, x: x, y: 118).r > 225)
            #expect(samplePixel(image, x: x, y: 142).g < 100)
            #expect(samplePixel(image, x: x, y: 142).r > 225)
            #expect(samplePixel(image, x: x, y: 165).r == 0)
            let tick = CGPoint(x: x, y: 142)
            #expect(ruler.bounds.contains(tick))
            #expect(ruler.hitTest(point: tick, threshold: 0))
        }
    }

    @Test("A detached 2× export retains the original high-contrast reading above the line")
    @MainActor
    func renderSnapshot() async throws {
        let ruler = RulerObject(
            start: CGPoint(x: 96, y: 130), end: CGPoint(x: 144, y: 130),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 240, height: 180)
        )
        let label = CGPoint(x: 120, y: 80)
        #expect(ruler.bounds.contains(label))
        #expect(ruler.hitTest(point: label, threshold: 0))
        #expect(!ruler.hitTest(point: CGPoint(x: 120, y: 112), threshold: 0))

        let snapshot = try #require(ruler.copyForRendering() as? RulerObject)
        ruler.unit = .pixels
        ruler.style.color = .blue
        ruler.imageSize = CGSize(width: 60, height: 40)
        ruler.move(by: CGSize(width: 0, height: -110))
        #expect(snapshot.reading == "24 pt")
        let source = try makeSolidImage(width: 240, height: 180, rgba: .black)
        let output = await Task.detached {
            AnnotationRenderer.render(sourceImage: source, objects: [snapshot])
        }.value
        let image = try #require(output)
        let fill = samplePixel(image, x: 120, y: 60)
        #expect(fill.r > 215 && fill.g < 100 && fill.b < 100)
        #expect(samplePixel(image, x: 120, y: 101).r > 215)
        #expect(samplePixel(image, x: 120, y: 52).r == 0)
        let digits = meanBrightness(image, in: CGRect(x: 82, y: 69, width: 31, height: 22))
        let padding = meanBrightness(image, in: CGRect(x: 82, y: 60, width: 31, height: 6))
        #expect(digits > padding + 20)
    }

    @Test("A vertical ruler flips its label away from the right edge and reflows when the image grows")
    @MainActor
    func verticalEdge() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 200, height: 130))
        let ruler = RulerObject(
            start: CGPoint(x: 192, y: 24), end: CGPoint(x: 192, y: 56),
            pixelsPerPoint: 2, unit: .pixels, imageSize: document.imageSize
        )
        document.addObject(ruler)
        let source = try makeSolidImage(width: 200, height: 130, rgba: .white)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: document.objects))
        #expect(samplePixel(image, x: 192, y: 40).g < 100)
        #expect(samplePixel(image, x: 181, y: 24).g < 100)
        #expect(samplePixel(image, x: 192, y: 90).g > 240)
        #expect(samplePixel(image, x: 106, y: 22).g < 100)
        // Exercise the document's spatial index in a selection with many other marks.
        document.addObjects((0..<20).map { x in
            LineObject(start: CGPoint(x: x, y: 100), end: CGPoint(x: x, y: 120))
        })
        let leftLabel = CGPoint(x: 106, y: 40)
        #expect(document.objectAt(point: leftLabel, threshold: 0)?.id == ruler.id)
        document.updateImageSizePreservingObjects(size: CGSize(width: 400, height: 130))
        #expect(document.objectAt(point: leftLabel, threshold: 0) == nil)
        #expect(document.objectAt(point: CGPoint(x: 270, y: 40), threshold: 0)?.id == ruler.id)
    }

    @Test("Top-left and bottom-right rulers keep both labels inside the original canvas")
    func cornerExport() throws {
        let size = CGSize(width: 320, height: 220)
        let top = RulerObject(
            start: .zero, end: CGPoint(x: 48, y: 0), pixelsPerPoint: 2, unit: .points, imageSize: size
        )
        let bottom = RulerObject(
            start: CGPoint(x: 272, y: 220), end: CGPoint(x: 320, y: 220),
            pixelsPerPoint: 2, unit: .points, imageSize: size
        )
        let source = try makeSolidImage(width: 320, height: 220, rgba: .black)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [top, bottom]))
        #expect(top.hitTest(point: CGPoint(x: 104, y: 50), threshold: 0))
        #expect(bottom.hitTest(point: CGPoint(x: 216, y: 170), threshold: 0))
        #expect(samplePixel(image, x: 104, y: 50).r > 215)
        #expect(samplePixel(image, x: 216, y: 170).r > 215)
        #expect(samplePixel(image, x: 0, y: 50).r == 0)
        #expect(samplePixel(image, x: 319, y: 170).r == 0)
        #expect(AnnotationRenderer.canvasRect(imageSize: size, objects: [top, bottom]) == CGRect(origin: .zero, size: size))
    }

    @Test("Tiny selections fit the full label and leave the measured span visible")
    func smallSelections() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 0, y: 5), end: CGPoint(x: 48, y: 5),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 72, height: 42)
        )
        let source = try makeSolidImage(width: 72, height: 42, rgba: .black)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        #expect(samplePixel(image, x: 24, y: 5).g < 100)
        #expect(samplePixel(image, x: 24, y: 5).r > 225)
        #expect(samplePixel(image, x: 71, y: 26).r == 0)
        #expect(samplePixel(image, x: 32, y: 41).r == 0)
        let unit = meanBrightness(image, in: CGRect(x: 42, y: 18, width: 18, height: 14))
        let fill = meanBrightness(image, in: CGRect(x: 42, y: 13, width: 18, height: 4))
        #expect(unit > fill + 15)
    }

    @Test("Narrow selections use the space over a short vertical span for a readable unit")
    func narrowVerticalSelection() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 38, y: 60), end: CGPoint(x: 38, y: 108),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 86, height: 170)
        )
        let source = try makeSolidImage(width: 86, height: 170, rgba: .black)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        #expect(samplePixel(image, x: 12, y: 21).r > 215)
        #expect(samplePixel(image, x: 73, y: 36).r > 215)
        #expect(ruler.hitTest(point: CGPoint(x: 42, y: 24), threshold: 0))
        #expect(samplePixel(image, x: 38, y: 84).r > 225)
    }

    @Test("Light strokes on white still have a visible outline and dark label text")
    func lightInk() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 96, y: 130), end: CGPoint(x: 144, y: 130),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 240, height: 180),
            style: StrokeStyle(color: .white)
        )
        let source = try makeSolidImage(width: 240, height: 180, rgba: .white)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        #expect(samplePixel(image, x: 120, y: 132).g < 135)
        #expect(samplePixel(image, x: 120, y: 130).g > 235)
        let digits = meanBrightness(image, in: CGRect(x: 82, y: 69, width: 31, height: 22))
        #expect(digits < 220)
    }

    @Test("A crop must retain a positive length on the measured axis", arguments: [true, false], [true, false])
    @MainActor
    func croppedToEndpoint(horizontal: Bool, leading: Bool) throws {
        func point(_ position: CGFloat) -> CGPoint {
            horizontal ? CGPoint(x: position, y: 80) : CGPoint(x: 80, y: position)
        }
        func offset(_ distance: CGFloat) -> CGSize {
            horizontal ? CGSize(width: distance, height: 0) : CGSize(width: 0, height: distance)
        }
        let full = CGSize(width: 320, height: 320)
        let crop = CGSize(width: 160, height: 160)
        let document = AnnotationDocument(imageSize: full)
        let ruler = RulerObject(
            start: point(160), end: point(leading ? 80 : 240),
            pixelsPerPoint: 1, unit: .pixels, imageSize: full
        )
        document.addObject(ruler)
        document.updateImageSizePreservingObjects(size: crop, objectOffset: offset(leading ? -160 : 0))
        let source = try makeSolidImage(width: 160, height: 160, rgba: .clear)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: document.objects))
        #expect(maxChannelDifference(image, source) == 0)
        #expect(ruler.bounds.isNull)
        #expect(document.objectAt(point: ruler.start) == nil)

        document.updateImageSizePreservingObjects(size: crop, objectOffset: offset(leading ? 1 : -1))
        let visible = try #require(AnnotationRenderer.render(sourceImage: source, objects: document.objects))
        #expect(maxChannelDifference(visible, source) > 0)
        #expect(document.objectAt(point: ruler.start, threshold: 0)?.id == ruler.id)
        #expect(!ruler.reachesImageEdge)
        document.updateImageSizePreservingObjects(size: full, objectOffset: offset(leading ? 159 : 1))
        #expect(ruler.start == point(160))
        #expect(ruler.reading == "80 px")
    }

    @Test("A clipped shaft cannot be selected on transparent canvas with or without the index", arguments: [15, 16])
    @MainActor
    func expandedCanvasHitTesting(count: Int) throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 300, height: 200))
        let ruler = RulerObject(
            start: CGPoint(x: 440, y: 100), end: CGPoint(x: 0, y: 100),
            pixelsPerPoint: 1, unit: .pixels, imageSize: document.imageSize
        )
        document.addObject(ruler)
        document.addObjects((1..<count).map { y in
            RectangleObject(rect: CGRect(x: 260, y: 20 + y, width: 120, height: 10))
        })
        let canvas = AnnotationRenderer.canvasRect(imageSize: document.imageSize, objects: document.objects)
        let hidden = CGPoint(x: 345, y: 100)
        let source = try makeSolidImage(width: 300, height: 200, rgba: .white)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: document.objects, expandsCanvas: true))
        try #require(image.width > 345)
        #expect(samplePixel(image, x: 345, y: 100).a == 0)
        #expect(!ruler.hitTest(point: hidden, threshold: 8))
        #expect(!ruler.presentation(in: canvas, zoomScale: 2).hitTest(point: hidden, threshold: 8))
        #expect(document.objectAt(point: hidden) == nil)
        #expect(document.objectAt(point: CGPoint(x: 235, y: 100))?.id == ruler.id)
        #expect(document.objectAt(point: CGPoint(x: 300, y: 100))?.id == ruler.id)
        #expect(document.objectAt(point: CGPoint(x: 220, y: 75))?.id == ruler.id)

        document.updateImageSizePreservingObjects(size: CGSize(width: 360, height: 200))
        #expect(document.objectAt(point: hidden)?.id == ruler.id)
    }

    @Test("A ruler outside a resized selection leaves no floating label and returns on expansion")
    @MainActor
    func temporarilyOutsideSelection() throws {
        let large = CGSize(width: 320, height: 160)
        let document = AnnotationDocument(imageSize: large)
        let ruler = RulerObject(
            start: CGPoint(x: 220, y: 100), end: CGPoint(x: 268, y: 100),
            pixelsPerPoint: 2, unit: .points, imageSize: large
        )
        document.addObject(ruler)
        document.updateImageSizePreservingObjects(size: CGSize(width: 160, height: 160))
        let source = try makeSolidImage(width: 160, height: 160, rgba: .black)
        let cropped = try #require(AnnotationRenderer.render(sourceImage: source, objects: document.objects))
        #expect(maxChannelDifference(cropped, source) == 0)
        #expect(document.objectAt(point: CGPoint(x: 100, y: 50)) == nil)
        #expect(document.objectsIntersecting(CGRect(origin: .zero, size: document.imageSize)).isEmpty)
        document.updateImageSizePreservingObjects(size: large)
        #expect(document.objectAt(point: CGPoint(x: 244, y: 50))?.id == ruler.id)
        #expect(ruler.reading == "24 pt")
    }

    @Test("Invalid density falls back to a one-to-one scale", arguments: [CGFloat.zero, -1, .nan, .infinity])
    func invalidDensity(density: CGFloat) {
        let ruler = RulerObject(
            start: .zero, end: CGPoint(x: 1024, y: 0),
            pixelsPerPoint: density, unit: .points, imageSize: CGSize(width: 1024, height: 96)
        )
        #expect(ruler.pixelsPerPoint == 1)
        #expect(ruler.reading == "1024 pt")
        #expect(ruler.hitTest(point: CGPoint(x: 512, y: 25), threshold: 0))
    }

    @Test("Drawing a ruler leaves the text transform intact for the next annotation")
    func drawingState() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 24, y: 60), end: CGPoint(x: 72, y: 60),
            pixelsPerPoint: 1, unit: .pixels, imageSize: CGSize(width: 100, height: 100)
        )
        let context = try makeFlippedWhiteCanvas(width: 100, height: 100)
        let original = CGAffineTransform(translationX: 10, y: 20)
        context.textMatrix = original
        AnnotationRenderer.drawObjects([ruler], sourceImage: nil, in: context)
        #expect(context.textMatrix == original)
    }

    @Test("A fractional half-step rounds up to the second decimal place")
    func midpointRounding() {
        let ruler = RulerObject(
            start: CGPoint(x: 32, y: 42), end: CGPoint(x: 41, y: 42),
            pixelsPerPoint: 8, unit: .points, imageSize: CGSize(width: 300, height: 220)
        )
        #expect(ruler.reading == "1.13 pt")
    }

    @Test("At 1× the label has a soft edge on light content, clear of the shaft")
    func lightBackground() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 40, y: 72), end: CGPoint(x: 88, y: 72),
            pixelsPerPoint: 1, unit: .pixels, imageSize: CGSize(width: 128, height: 96)
        )
        let source = try makeSolidImage(width: 128, height: 96, rgba: .white)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        let belowLabel = samplePixel(image, x: 64, y: 61)
        #expect(belowLabel.r < 250 && belowLabel.r > 180)
        #expect(samplePixel(image, x: 64, y: 68).r > 250)
        #expect(samplePixel(image, x: 64, y: 72).g < 100)
    }

    @Test("The dirty rect covers the 2× label shadow so that moving a ruler leaves no residue")
    func shadowInvalidation() throws {
        let ruler = RulerObject(
            start: CGPoint(x: 164, y: 184), end: CGPoint(x: 164, y: 196),
            pixelsPerPoint: 2, unit: .points, imageSize: CGSize(width: 520, height: 440)
        )
        let source = try makeSolidImage(width: 520, height: 440, rgba: .white)
        let image = try #require(AnnotationRenderer.render(sourceImage: source, objects: [ruler]))
        let dirty = AnnotationRenderer.renderBounds(for: ruler).integral
        let below = CGRect(x: 0, y: dirty.maxY, width: 520, height: 440 - dirty.maxY)
        let outside = try #require(image.cropping(to: below))
        let original = try #require(source.cropping(to: below))
        #expect(maxChannelDifference(outside, original) == 0)
    }
}
