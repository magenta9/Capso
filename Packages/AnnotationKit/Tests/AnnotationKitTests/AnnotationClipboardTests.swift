import CoreGraphics
import Testing

@testable import AnnotationKit

@Suite("AnnotationClipboard")
@MainActor
struct AnnotationClipboardTests {
    @Test("Ruler duplication and cross-document paste keep the full reading on a visible segment")
    func rulerInsertion() throws {
        let source = AnnotationDocument(imageSize: CGSize(width: 240, height: 160))
        let mark = RulerObject(
            start: CGPoint(x: 218, y: 150), end: CGPoint(x: 138, y: 150),
            pixelsPerPoint: 2, unit: .points, imageSize: source.imageSize
        )
        source.addObject(mark)
        let clipboard = AnnotationClipboard()
        #expect(clipboard.copySelection(from: source))
        let offset = CGSize(width: 24, height: 24)
        #expect(source.duplicateSelected(by: offset))
        let duplicate = try #require(source.selectedObject as? RulerObject)
        #expect(duplicate.start == CGPoint(x: 240, y: 160))
        #expect(duplicate.end == CGPoint(x: 160, y: 160))
        #expect(!duplicate.bounds.isNull)
        #expect(mark.start == CGPoint(x: 218, y: 150))

        for width in [100, 40] {
            let destination = AnnotationDocument(imageSize: CGSize(width: width, height: 60))
            #expect(clipboard.paste(into: destination, offset: offset))
            destination.undo()
            #expect(destination.objects.isEmpty)
            destination.redo()
            let pasted = try #require(destination.objects.first as? RulerObject)
            #expect(pasted.reading == "40 pt")
            #expect(!pasted.bounds.isNull)
            let visible = min(pasted.start.x, CGFloat(width)) - max(0, pasted.end.x)
            #expect(visible == min(80, CGFloat(width)))
            #expect(pasted.end.y == 60)
            #expect(pasted.hitTest(point: .init(x: width - 5, y: 60), threshold: 1))
        }
    }

    @Test("Copied selection pastes as a detached offset object and can be undone")
    func copyAndPaste() throws {
        let clipboard = AnnotationClipboard()
        let sourceDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        sourceDocument.addObject(source)

        #expect(clipboard.copySelection(from: sourceDocument))
        source.move(by: CGSize(width: 100, height: 100))

        let destinationDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        #expect(clipboard.paste(
            into: destinationDocument,
            offset: CGSize(width: 12, height: 12)
        ))

        let pasted = try #require(destinationDocument.objects.first as? RectangleObject)
        #expect(pasted.rect == CGRect(x: 32, y: 42, width: 80, height: 50))
        #expect(pasted.id != source.id)
        #expect(destinationDocument.selectedObjectID == pasted.id)

        destinationDocument.undo()
        #expect(destinationDocument.objects.isEmpty)
    }

    @Test("Duplicate selection leaves clipboard contents untouched")
    func duplicateSelection() throws {
        let clipboard = AnnotationClipboard()

        let copiedDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let copied = RectangleObject(rect: CGRect(x: 10, y: 20, width: 30, height: 40))
        copiedDocument.addObject(copied)
        #expect(clipboard.copySelection(from: copiedDocument))

        let duplicatedDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let source = RectangleObject(rect: CGRect(x: 100, y: 120, width: 60, height: 50))
        duplicatedDocument.addObject(source)
        #expect(duplicatedDocument.duplicateSelected(by: CGSize(width: 12, height: 12)))

        let duplicate = try #require(duplicatedDocument.objects.last as? RectangleObject)
        #expect(duplicate.rect == CGRect(x: 112, y: 132, width: 60, height: 50))
        #expect(duplicate.id != source.id)
        #expect(duplicatedDocument.selectedObjectID == duplicate.id)

        duplicatedDocument.undo()
        #expect(duplicatedDocument.objects.count == 1)

        let pastedDocument = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        #expect(clipboard.paste(into: pastedDocument, offset: .zero))
        let pasted = try #require(pastedDocument.objects.first as? RectangleObject)
        #expect(pasted.rect == copied.rect)
    }
}
