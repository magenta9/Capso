import AnnotationKit
import CoreGraphics
import CoreText
import ImageIO
import OCRKit
import XCTest
@testable import Capso

@MainActor
final class AutoRedactCoverageTests: XCTestCase {
    private let target = CGRect(x: 0, y: 0, width: 960, height: 128)

    private func surface(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
    }

    private func makeSource() throws -> CGImage {
        let width = Int(target.width), height = Int(target.height)
        let context = try surface(width: width, height: height)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for offset in 0..<(width * height) {
            let gray: UInt8 = offset.isMultiple(of: 2) ? 64 : 224
            for channel in 0..<3 { bytes[offset * 4 + channel] = gray }
            bytes[offset * 4 + 3] = 255
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func solid(_ rect: CGRect, opacity: CGFloat = 1) -> PixelateObject {
        let object = PixelateObject(rect: rect, mode: .solid)
        object.style = StrokeStyle(color: .black, opacity: opacity)
        return object
    }

    private func scan(
        _ document: AnnotationDocument, source: CGImage, mode: RedactionMode,
        opacity: CGFloat = 1, rects: [CGRect]? = nil, strength: CGFloat = 4, color: AnnotationColor = .black
    ) async -> AutoRedactor.Outcome {
        let redactor = AutoRedactor(screen: { nil })
        let regions = (rects ?? [target]).map {
            SensitiveRegion(kind: .email, matchedText: "harbor@example.org", boundingBox: $0)
        }
        redactor.detect = { _ in regions }
        let outcome = await withCheckedContinuation { continuation in
            redactor.present = { continuation.resume(returning: $0) }
            redactor.run(
                image: { source }, document: document, mode: mode,
                style: StrokeStyle(color: color, lineWidth: strength, opacity: opacity), onAdded: {}
            )
        }
        XCTAssertFalse(redactor.isRunning)
        return outcome
    }

    private func export(_ document: AnnotationDocument, source: CGImage) throws -> [UInt8] {
        let image = try XCTUnwrap(AnnotationRenderer.render(sourceImage: source, objects: document.objects))
        let context = try surface(width: image.width, height: image.height)
        context.draw(image, in: target)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<(image.width * image.height)).map { bytes[$0 * 4] }
    }

    private func readPNG(_ doc: AnnotationDocument, source image: CGImage) throws -> [UInt8] {
        let rendered = try XCTUnwrap(AnnotationRenderer.render(sourceImage: image, objects: doc.objects))
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, rendered, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let decoder = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
        let png = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        let context = try surface(width: png.width, height: png.height)
        context.draw(png, in: CGRect(x: 0, y: 0, width: png.width, height: png.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: png.width * png.height * 4))
    }

    func testSolidPassOnlyColorsTheMissingPrefix() async throws {
        let rect = CGRect(x: 0, y: 0, width: 296, height: 37)
        let image = try XCTUnwrap(surface(width: 296, height: 37).makeImage())
        let doc = AnnotationDocument(imageSize: rect.size)
        let prior = solid(CGRect(x: 42, y: 0, width: 254, height: 37))
        prior.style.color = .red
        doc.addObject(prior)
        let before = try readPNG(doc, source: image)
        let first = await scan(doc, source: image, mode: .solid, rects: [rect], color: .blue)
        XCTAssertEqual(first, .redacted(1))
        let after = try readPNG(doc, source: image)
        let pixels = 0..<(image.width * image.height)
        let red = pixels.filter { $0 % image.width >= 42 }
        let prefix = pixels.filter { $0 % image.width < 42 }
        XCTAssertTrue(red.allSatisfy {
            let i = 4 * $0
            return before[i..<(i + 4)] == after[i..<(i + 4)]
        })
        XCTAssertTrue(prefix.allSatisfy { after[$0 * 4 + 2] > after[$0 * 4] && after[$0 * 4 + 3] == 255 })
        doc.addObject(solid(rect))
        doc.undo()
        let again = await scan(doc, source: image, mode: .solid, rects: [rect], color: .blue)
        XCTAssertEqual(again, .alreadyRedacted)
        XCTAssertTrue(doc.canRedo)
        doc.undo()
        XCTAssertEqual(doc.objects.map(\.id), [prior.id])
        XCTAssertTrue(try readPNG(doc, source: image) == before)
        doc.redo()
        XCTAssertTrue(try readPNG(doc, source: image) == after)
    }

    func testTransparentLetteringInExportedPNG() async throws {
        let source = try surface(width: 300, height: 100)
        let text = NSAttributedString(string: "a@b.co", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 16, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        source.textPosition = CGPoint(x: 40, y: 42)
        CTLineDraw(CTLineCreateWithAttributedString(text), source)
        let image = try XCTUnwrap(source.makeImage())
        let rect = CGRect(x: 33, y: 43, width: 68, height: 22)

        for mode in [RedactionMode.pixelate, .blur] {
            let doc = AnnotationDocument(imageSize: CGSize(width: image.width, height: image.height))
            doc.addObject(solid(CGRect(x: 33, y: 43, width: 6, height: 22)))
            let before = try readPNG(doc, source: image)
            let first = await scan(doc, source: image, mode: mode, rects: [rect], strength: 36)
            XCTAssertEqual(first, .redacted(1))
            let after = try readPNG(doc, source: image)
            var ink = 0, changedInk = 0
            var shades = Set<UInt8>()
            for y in 43..<65 {
                let row = y * image.width * 4
                let oldMask = (row + 33 * 4)..<(row + 39 * 4)
                XCTAssertEqual(before[oldMask], after[oldMask])
                for x in 39..<101 {
                    let pixel = row + x * 4
                    XCTAssertEqual(after[pixel + 3], 255)
                    shades.insert(after[pixel])
                    if before[pixel + 3] != 0 {
                        ink += 1
                        if before[pixel] != after[pixel] { changedInk += 1 }
                    }
                }
            }
            XCTAssertGreaterThan(ink, 50)
            XCTAssertGreaterThan(changedInk, 0)
            // At this strength the gap is a single block. No shape of a letter should remain.
            XCTAssertEqual(shades.count, 1)
            let again = await scan(doc, source: image, mode: mode, rects: [rect], strength: 48)
            XCTAssertEqual(again, .alreadyRedacted)
            XCTAssertTrue(try readPNG(doc, source: image) == after)
            doc.undo()
            XCTAssertTrue(try readPNG(doc, source: image) == before)
        }
    }

    func testCompleteSolidUnionPreservesColorsAndRedo() async throws {
        let image = try makeSource()
        let document = AnnotationDocument(imageSize: target.size)
        let left = solid(CGRect(x: 0, y: 0, width: 880, height: 128))
        let right = solid(CGRect(x: 864, y: 0, width: 96, height: 128))
        left.style.color = .red
        right.style.color = .blue
        document.addObjects([left, right])
        document.addObject(solid(target))
        document.undo()
        let before = try export(document, source: image)
        let result = await scan(document, source: image, mode: .solid)
        XCTAssertEqual(result, .alreadyRedacted)
        XCTAssertEqual(document.objects.map(\.id), [left.id, right.id])
        XCTAssertTrue(document.canRedo)
        XCTAssertTrue(try export(document, source: image) == before)
        document.redo()
        XCTAssertTrue(try export(document, source: image).allSatisfy { $0 == 0 })
    }

    func testFilterRescanPreservesOverlappingSolidMasksInExport() async throws {
        let image = try makeSource()
        for mode in [RedactionMode.pixelate, .blur] {
            for complete in [true, false] {
                let document = AnnotationDocument(imageSize: target.size)
                document.addObject(solid(CGRect(x: 0, y: 0, width: 880, height: 128)))
                if complete { document.addObject(solid(CGRect(x: 864, y: 0, width: 96, height: 128))) }
                document.clearSelection()
                let ids = document.objects.map(\.id)
                let before = try export(document, source: image)
                let outcome = await scan(document, source: image, mode: mode)
                let after = try export(document, source: image)
                let label = "\(mode) complete=\(complete)"
                XCTAssertEqual(before.filter { $0 == 0 }.count, (complete ? 960 : 880) * 128, label)
                XCTAssertEqual(zip(before, after).filter { $0 == 0 && $1 != 0 }.count, 0, label)
                XCTAssertEqual(outcome, complete ? .alreadyRedacted : .redacted(1), label)
                XCTAssertNil(document.selectedObjectID)
                if !complete {
                    let gap = CGRect(x: 880, y: 0, width: 80, height: 128)
                    let added = try XCTUnwrap(document.objects.last as? PixelateObject)
                    XCTAssertEqual(added.mode, mode)
                    XCTAssertEqual(added.blockSize, 4)
                    XCTAssertEqual(added.rect, gap)
                    let reference = AnnotationDocument(imageSize: target.size)
                    reference.addObjects([
                        solid(CGRect(x: 0, y: 0, width: 880, height: 128)),
                        PixelateObject(rect: gap, blockSize: 4, mode: mode),
                    ])
                    XCTAssertTrue(try export(reference, source: image) == after)
                }
                let rescan = await scan(document, source: image, mode: mode)
                XCTAssertEqual(rescan, .alreadyRedacted, label)
                XCTAssertTrue(try export(document, source: image) == after, label)
                if !complete { document.undo() }
                XCTAssertEqual(document.objects.map(\.id), ids)
            }
        }
    }

    func testFilterRescanFillsAroundAnIslandInOneUndoStep() async throws {
        let image = try makeSource()
        let island = CGRect(x: 280, y: 32, width: 140, height: 40)
        for mode in [RedactionMode.pixelate, .blur] {
            let document = AnnotationDocument(imageSize: target.size)
            document.addObject(solid(island))
            let before = try export(document, source: image)
            let outcome = await scan(document, source: image, mode: mode)
            XCTAssertEqual(outcome, .redacted(1))
            let added = document.objects.dropFirst().compactMap { $0 as? PixelateObject }
            XCTAssertTrue(added.allSatisfy { $0.mode == mode && $0.rect.intersection(island).isEmpty })
            let area = added.reduce(CGFloat.zero) { $0 + $1.rect.width * $1.rect.height }
            XCTAssertEqual(area, target.width * target.height - island.width * island.height)
            let after = try export(document, source: image)
            XCTAssertEqual(zip(before, after).filter { $0 == 0 && $1 != 0 }.count, 0)
            let rescan = await scan(document, source: image, mode: mode)
            XCTAssertEqual(rescan, .alreadyRedacted)
            document.undo()
            XCTAssertTrue(try export(document, source: image) == before)
            document.redo()
            XCTAssertTrue(try export(document, source: image) == after)
        }
    }

    func testOnlyOpaqueSolidsSuppressSourceFilters() async throws {
        let image = try makeSource()
        for opacity: CGFloat in [0, 0.25, 0.99] {
            let document = AnnotationDocument(imageSize: target.size)
            document.addObject(solid(target, opacity: opacity))
            let result = await scan(document, source: image, mode: .pixelate)
            XCTAssertEqual(result, .redacted(1))
            XCTAssertEqual((document.objects.last as? PixelateObject)?.mode, .pixelate)
            let rescan = await scan(document, source: image, mode: .blur)
            XCTAssertEqual(rescan, .alreadyRedacted)
        }
    }

    func testFractionalSolidEdgeIsSealedBeforeApplyingTheSelectedFilter() async throws {
        let image = try makeSource()
        for width: CGFloat in [880.25, 880.75] {
            for mode in [RedactionMode.pixelate, .blur] {
                let document = AnnotationDocument(imageSize: target.size)
                document.addObject(solid(CGRect(x: 0, y: 0, width: width, height: 128)))
                let result = await scan(document, source: image, mode: mode, opacity: 0.25)
                XCTAssertEqual(result, .redacted(1))
                let added = document.objects.dropFirst().compactMap { $0 as? PixelateObject }
                let gap = CGRect(x: 881, y: 0, width: 79, height: 128)
                XCTAssertEqual(added.filter { $0.mode == mode }.map(\.rect), [gap])
                let edge = try XCTUnwrap(added.first { $0.mode == .solid })
                XCTAssertEqual(edge.rect, CGRect(x: 880, y: 0, width: 1, height: 128))
                XCTAssertEqual(edge.style.opacity, 1)
                let after = try export(document, source: image)
                XCTAssertEqual(after.filter { $0 == 0 }.count, 881 * 128)
                let rescan = await scan(document, source: image, mode: mode)
                XCTAssertEqual(rescan, .alreadyRedacted)
            }
        }
    }

    func testFilterCropsAreRoundedAndOnePixelGapsStayConcealed() async throws {
        let image = try makeSource()
        for start: CGFloat in [480.49, 480.75] {
            let document = AnnotationDocument(imageSize: target.size)
            let left = CGRect(x: 0, y: 0, width: 480.25, height: 128)
            let right = CGRect(x: start, y: 0, width: 960 - start, height: 128)
            document.addObjects([PixelateObject(rect: left, mode: .blur), PixelateObject(rect: right, mode: .pixelate)])
            let before = try export(document, source: image)
            let result = await scan(document, source: image, mode: .blur)
            let after = try export(document, source: image)
            if start < 480.5 {
                XCTAssertEqual(result, .alreadyRedacted)
                XCTAssertTrue(before == after)
            } else {
                XCTAssertEqual(result, .redacted(1))
                let gap = try XCTUnwrap(document.objects.last as? PixelateObject)
                XCTAssertEqual(gap.mode, .solid)
                XCTAssertEqual(gap.rect, CGRect(x: 480, y: 0, width: 1, height: 128))
                XCTAssertEqual(after.filter { $0 == 0 }.count, 128)
            }
            let rescan = await scan(document, source: image, mode: .pixelate)
            XCTAssertEqual(rescan, .alreadyRedacted)
        }
    }

    func testOnePixelSourceSampleOnlyNeedsSealingWhenVisible() async throws {
        let image = try makeSource()
        for mode in [RedactionMode.pixelate, .blur] {
            for visible in [true, false] {
                let document = AnnotationDocument(imageSize: target.size)
                let tiny = PixelateObject(rect: CGRect(x: 12.1, y: 8.1, width: 0.2, height: 0.2), mode: mode)
                let opaque = solid(target)
                document.addObjects(visible ? [opaque, tiny] : [tiny, opaque])
                let before = try export(document, source: image)
                XCTAssertEqual(before.filter { $0 != 0 }.count, visible ? 1 : 0)
                let result = await scan(document, source: image, mode: mode)
                XCTAssertEqual(result, visible ? .redacted(1) : .alreadyRedacted)
                XCTAssertTrue(try export(document, source: image).allSatisfy { $0 == 0 })
                let rescan = await scan(document, source: image, mode: mode)
                XCTAssertEqual(rescan, .alreadyRedacted)
            }
        }
    }

    func testOverlappingFindsKeepOnePixelSealsAboveSourceFilters() async throws {
        let image = try makeSource()
        let rects = [CGRect(x: 959.25, y: 0, width: 2, height: 128), target]
        let document = AnnotationDocument(imageSize: target.size)
        let result = await scan(document, source: image, mode: .pixelate, rects: rects)
        XCTAssertEqual(result, .redacted(2))
        let after = try export(document, source: image)
        XCTAssertTrue(stride(from: 959, to: after.count, by: 960).allSatisfy { after[$0] == 0 })
        let rescan = await scan(document, source: image, mode: .blur, rects: rects)
        XCTAssertEqual(rescan, .alreadyRedacted)
        document.undo()
        XCTAssertTrue(document.objects.isEmpty)
    }

    func testFragmentedMasksBoundAddedObjectsAndRecognizeFullCoverage() async throws {
        let image = try makeSource()
        for complete in [false, true] {
            let document = AnnotationDocument(imageSize: target.size)
            let stripes = stride(from: 0, to: 960, by: 8)
            document.addObjects(stripes.map { solid(CGRect(x: $0, y: 0, width: 4, height: 128)) })
            if complete {
                document.addObjects(stripes.map { solid(CGRect(x: $0 + 4, y: 0, width: 4, height: 128)) })
            }
            let ids = document.objects.map(\.id)
            let result = await scan(document, source: image, mode: .pixelate, opacity: 0.25)
            XCTAssertEqual(result, complete ? .alreadyRedacted : .redacted(1))
            XCTAssertLessThanOrEqual(document.objects.count - ids.count, 64)
            XCTAssertTrue(try export(document, source: image).allSatisfy { $0 == 0 })
            let rescan = await scan(document, source: image, mode: .pixelate)
            XCTAssertEqual(rescan, .alreadyRedacted)
            if !complete { document.undo() }
            XCTAssertEqual(document.objects.map(\.id), ids)
        }
    }

    func testFragmentFallbackKeepsExistingColorsAndSealsExposedSamples() async throws {
        let image = try makeSource()
        let document = AnnotationDocument(imageSize: target.size)
        let stripes = stride(from: 0, to: 960, by: 8).map { x in
            let mask = solid(CGRect(x: x, y: 0, width: 4, height: 128))
            mask.style.color = x.isMultiple(of: 16) ? .red : .blue
            return mask
        }
        let sample = PixelateObject(rect: CGRect(x: 7, y: 0, width: 1, height: 1), mode: .blur)
        document.addObjects(stripes + [sample])
        let before = try export(document, source: image)
        let ids = document.objects.map(\.id)
        let result = await scan(document, source: image, mode: .pixelate)
        XCTAssertEqual(result, .redacted(1))
        XCTAssertLessThanOrEqual(document.objects.count - ids.count, 64)
        let after = try export(document, source: image)
        XCTAssertTrue(after.indices.allSatisfy { after[$0] == ($0 % 8 < 4 ? before[$0] : 0) })
        let again = await scan(document, source: image, mode: .blur)
        XCTAssertEqual(again, .alreadyRedacted)
        document.undo()
        XCTAssertEqual(document.objects.map(\.id), ids)
        document.redo()
        XCTAssertTrue(try export(document, source: image) == after)
    }
}
