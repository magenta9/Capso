import AnnotationKit
import AppKit
import Observation
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class AnnotationTransformHistoryTests: XCTestCase {
    private let size = CGSize(width: 160, height: 80)
    private let suite = "AnnotationTransformHistory.\(UUID())"
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testReopeningAndUndoingFlipRestoresRedactionOverTheOriginalPixels() async throws {
        let (editor, reference) = try editorAfterRemovingMask()
        let draft = cropDraft(for: editor)
        draft.flipHorizontal()
        await finishTransform(draft)
        draft.commit(to: editor)

        let reopened = reopen(editor)
        try assertPixel(.red, in: png(reopened), x: 139, y: 40)
        for _ in 0..<3 { reopened.undo() }
        XCTAssertEqual(reopened.document.objects.count, 1)
        try assertPixel(.red, in: reopened.sourceImage, x: 20, y: 40)
        let masked = try png(reopened)
        try assertPixel(.black, in: masked, x: 20, y: 40)
        try assertPixel(.blue, in: masked, x: 139, y: 40)
        XCTAssertEqual(try maskedPixels(masked), reference)

        let restored = reopen(reopened)
        for _ in 0..<3 { restored.redo() }
        let redone = reopen(restored)
        XCTAssertTrue(redone.document.objects.isEmpty)
        try assertPixel(.blue, in: redone.sourceImage, x: 20, y: 40)
        try assertPixel(.red, in: png(redone), x: 139, y: 40)
        // The canvas shortcut calls the document directly.
        for _ in 0..<3 { redone.document.undo() }
        let maskedAgain = try png(redone)
        XCTAssertEqual(try maskedPixels(maskedAgain), reference)
    }

    func testRotatedCropTracksTheSamePixelsAcrossUndoAndRedo() async throws {
        let (packed, decoded) = try rotationSources()
        let fast = try await checkRotatedCropHistory(packed)
        let fallback = try await checkRotatedCropHistory(decoded)
        XCTAssertEqual(fast, fallback)
    }

    private func checkRotatedCropHistory(_ source: CGImage) async throws -> Data {
        let crop = CGRect(x: 5, y: 20, width: 60, height: 40)
        let (editor, reference) = try editorAfterRemovingMask(crop: crop, source: source)
        let draft = cropDraft(for: editor)
        draft.rotateCCW()
        await finishTransform(draft)
        draft.commit(to: editor)
        let reopened = reopen(editor)
        XCTAssertEqual(reopened.document.imageSize, CGSize(width: 80, height: 160))
        XCTAssertEqual(reopened.document.cropRect, CGRect(x: 20, y: 95, width: 40, height: 60))
        let first = try png(reopened)
        try assertPixel(.red, in: first, x: 20, y: 44)
        try assertPixel(.red, in: first, x: 10, y: 44)
        try assertPixel(.blue, in: first, x: 26, y: 44)

        for _ in 0..<3 { reopened.undo() }
        XCTAssertEqual(reopened.document.imageSize, size)
        XCTAssertEqual(reopened.document.cropRect, crop)
        try assertPixel(.red, in: reopened.sourceImage, x: 20, y: 40)
        let masked = try png(reopened)
        try assertPixel(.black, in: masked, x: 15, y: 20)
        XCTAssertEqual(try maskedPixels(masked), reference)
        for _ in 0..<3 { reopened.redo() }
        let redone = reopen(reopened)
        XCTAssertEqual(try rgbaPixels(png(redone)), try rgbaPixels(first))

        // The red patch now occupies x: 29..<45, y: 130..<150 before cropping.
        let mask = PixelateObject(rect: CGRect(x: 28, y: 126, width: 24, height: 28), mode: .solid)
        mask.style.color = .black
        redone.document.addObject(mask)
        redone.document.addObject(RectangleObject(
            rect: CGRect(x: 35, y: 101, width: 8, height: 8),
            style: StrokeStyle(color: AnnotationColor(nsColor: .green), filled: true)
        ))
        let annotated = reopen(redone)
        let guarded = cropDraft(for: annotated)
        guarded.rotateCCW()
        XCTAssertFalse(guarded.isTransformingImage)
        let result = try png(annotated)
        XCTAssertEqual(result.width, 40)
        XCTAssertEqual(result.height, 60)
        try assertPixel(.green, in: result, x: 19, y: 10)
        try assertPixel(.black, in: result, x: 20, y: 44)
        try assertPixel(.blue, in: result, x: 7, y: 44)
        return try maskedPixels(result)
    }

    func testFourLeftTurnsRestoreAllPixelsAndCropWithoutAddingAnUndoStep() async throws {
        let crop = CGRect(x: 7, y: 12, width: 61, height: 42)
        let (packed, decoded) = try rotationSources()
        for source in [packed, decoded] {
            let document = AnnotationDocument(imageSize: size)
            document.setCropRect(crop)
            let editor = AnnotationToolSession(document: document, sourceImage: source, defaults: defaults)
            let draft = cropDraft(for: editor)
            for turn in 1...4 {
                draft.rotateCCW()
                await finishTransform(draft, transformed: turn != 4)
            }
            XCTAssertEqual(draft.cropRect, crop)
            XCTAssertEqual(draft.imageSize, size)
            XCTAssertEqual(try rgbaPixels(draft.displayImage), try rgbaPixels(source))
            draft.commit(to: editor)
            XCTAssertTrue(editor.sourceImage === source)
            editor.undo()
            XCTAssertNil(document.cropRect)
            XCTAssertFalse(document.canUndo)
        }
    }

    func testFlipThenRotateUsesTheVisibleSubimageOriginAndReversesAsOneTransform() async throws {
        let rect = CGRect(x: 8, y: 4, width: 140, height: 64)
        let source = try XCTUnwrap(sourceImage().cropping(to: rect))
        let editor = AnnotationToolSession(
            document: AnnotationDocument(imageSize: rect.size), sourceImage: source, defaults: defaults
        )
        let draft = cropDraft(for: editor)
        draft.flipHorizontal()
        await finishTransform(draft)
        draft.rotateCCW()
        await finishTransform(draft)
        draft.commit(to: editor)
        let reopened = reopen(editor)
        try assertPixel(.red, in: reopened.sourceImage, x: 36, y: 12)
        reopened.undo() // Crop
        reopened.undo() // Both operations
        XCTAssertFalse(reopened.document.canUndo)
        XCTAssertEqual(reopened.document.imageSize, rect.size)
        try assertPixel(.red, in: reopened.sourceImage, x: 12, y: 36)
        reopened.redo()
        try assertPixel(.red, in: reopened.sourceImage, x: 36, y: 12)
    }

    func testOutputOnlyCommitLeavesDocumentHistoryAlone() throws {
        let editor = reopen(try editorAfterRemovingMask().editor)
        let draft = cropDraft(for: editor)
        draft.resizeOutputEnabled = true
        draft.outputWidthDraft = "80"
        draft.outputHeightDraft = "40"
        draft.commit(to: editor)
        XCTAssertEqual(draft.committedOutputSize, CGSize(width: 80, height: 40))
        XCTAssertFalse(editor.document.hasUnsavedChanges)
        editor.undo()
        XCTAssertEqual(editor.document.objects.count, 1)
    }

    private func sourceImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 10, y: 35, width: 20, height: 16))
        return try XCTUnwrap(context.makeImage())
    }

    private func rotationSources() throws -> (CGImage, CGImage) {
        // Packed RGBA uses vImage. Mapping alpha to 0.5...1 keeps all opaque pixels identical
        // while requiring Quartz to honor a non-default decode array.
        let source = try sourceImage()
        XCTAssertEqual(source.bitsPerPixel, 32)
        XCTAssertNil(source.decode)
        let decoded = try XCTUnwrap(CGImage(
            width: source.width, height: source.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: source.bytesPerRow, space: try XCTUnwrap(source.colorSpace), bitmapInfo: source.bitmapInfo,
            provider: try XCTUnwrap(source.dataProvider), decode: [0, 1, 0, 1, 0, 1, 0.5, 1],
            shouldInterpolate: false, intent: .defaultIntent
        ))
        XCTAssertNotNil(decoded.decode)
        XCTAssertEqual(try rgbaPixels(source), try rgbaPixels(decoded))
        return (source, decoded)
    }

    private func editorAfterRemovingMask(
        crop: CGRect? = nil, source: CGImage? = nil
    ) throws -> (editor: AnnotationToolSession, reference: Data) {
        let document = AnnotationDocument(imageSize: size)
        if let crop { document.setCropRect(crop) }
        let mask = PixelateObject(rect: CGRect(x: 6, y: 28, width: 28, height: 24), mode: .solid)
        mask.style.color = .black
        document.addObject(mask)
        let original = AnnotationToolSession(document: document, sourceImage: try source ?? sourceImage(), defaults: defaults)
        let reference = try maskedPixels(png(original))
        let editor = reopen(original)
        editor.document.removeObject(id: try XCTUnwrap(editor.document.objects.first?.id))
        return (editor, reference)
    }

    private func cropDraft(for editor: AnnotationToolSession) -> StudioCropDraft {
        StudioCropDraft(
            sourceImage: editor.sourceImage, initialCropRect: editor.document.cropRect,
            initialOutputSize: nil, canTransformImage: editor.document.objects.isEmpty
        )
    }

    private func finishTransform(_ draft: StudioCropDraft, transformed: Bool = true) async {
        let finished = expectation(description: "crop transform finished")
        withObservationTracking {
            XCTAssertTrue(draft.isTransformingImage)
        } onChange: {
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(draft.didTransformImage, transformed)
    }

    private func reopen(_ editor: AnnotationToolSession) -> AnnotationToolSession {
        let edits = ScreenshotEdits(
            sourceImage: editor.sourceImage, document: editor.document, beautify: .init(), outputSize: nil
        )
        return AnnotationToolSession(document: edits.makeDocument(), sourceImage: edits.sourceImage, defaults: defaults)
    }

    private func png(_ editor: AnnotationToolSession) throws -> CGImage {
        let rendered = try XCTUnwrap(AnnotationRenderer.render(
            sourceImage: editor.sourceImage, objects: editor.document.objects,
            cropRect: editor.document.cropRect, expandsCanvas: true
        ))
        let data = try XCTUnwrap(ImageUtilities.pngData(from: rendered))
        return try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage)
    }

    private func rgbaPixels(_ image: CGImage) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * image.height)
    }

    private func maskedPixels(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let bytes = try rgbaPixels(image)
        let exposed = stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] > 127 }
        XCTAssertFalse(exposed, "A red pixel escaped the mask", file: file, line: line)
        return bytes
    }

    private func assertPixel(
        _ color: NSColor, in image: CGImage, x: Int, y: Int, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let expected = try XCTUnwrap(color.usingColorSpace(.sRGB))
        let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        // Device RGB and decoded PNG profiles can differ. Require an opaque black
        // mask and discriminate the two primaries independently of the reference.
        let tolerance: CGFloat = color == .black ? 0.01 : 0.25
        XCTAssertEqual(pixel.redComponent, expected.redComponent, accuracy: tolerance, file: file, line: line)
        XCTAssertEqual(pixel.greenComponent, expected.greenComponent, accuracy: tolerance, file: file, line: line)
        XCTAssertEqual(pixel.blueComponent, expected.blueComponent, accuracy: tolerance, file: file, line: line)
        XCTAssertEqual(pixel.alphaComponent, 1, accuracy: 0.01, file: file, line: line)
    }
}
