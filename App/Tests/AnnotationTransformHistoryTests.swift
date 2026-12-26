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
        let crop = CGRect(x: 5, y: 20, width: 60, height: 40)
        let (editor, reference) = try editorAfterRemovingMask(crop: crop)
        let draft = cropDraft(for: editor)
        draft.rotateCCW()
        await finishTransform(draft)
        draft.commit(to: editor)
        let reopened = reopen(editor)
        XCTAssertEqual(reopened.document.imageSize, CGSize(width: 80, height: 160))
        XCTAssertEqual(reopened.document.cropRect, CGRect(x: 20, y: 95, width: 40, height: 60))
        try assertPixel(.red, in: png(reopened), x: 20, y: 44)

        for _ in 0..<3 { reopened.undo() }
        XCTAssertEqual(reopened.document.imageSize, size)
        XCTAssertEqual(reopened.document.cropRect, crop)
        try assertPixel(.red, in: reopened.sourceImage, x: 20, y: 40)
        let masked = try png(reopened)
        try assertPixel(.black, in: masked, x: 15, y: 20)
        XCTAssertEqual(try maskedPixels(masked), reference)
        for _ in 0..<3 { reopened.redo() }
        try assertPixel(.red, in: png(reopen(reopened)), x: 20, y: 44)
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
        context.fill(CGRect(x: 10, y: 32, width: 20, height: 16))
        return try XCTUnwrap(context.makeImage())
    }

    private func editorAfterRemovingMask(crop: CGRect? = nil) throws -> (editor: AnnotationToolSession, reference: Data) {
        let document = AnnotationDocument(imageSize: size)
        if let crop { document.setCropRect(crop) }
        let mask = PixelateObject(rect: CGRect(x: 6, y: 28, width: 28, height: 24), mode: .solid)
        mask.style.color = .black
        document.addObject(mask)
        let original = AnnotationToolSession(document: document, sourceImage: try sourceImage(), defaults: defaults)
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

    private func finishTransform(_ draft: StudioCropDraft) async {
        let finished = expectation(description: "crop transform finished")
        withObservationTracking {
            XCTAssertTrue(draft.isTransformingImage)
        } onChange: {
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertTrue(draft.didTransformImage)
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

    private func maskedPixels(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * image.height)
        // Both the reference and the restored PNG must contain only black and blue.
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
