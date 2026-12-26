// Packages/AnnotationKit/Tests/AnnotationKitTests/AnnotationDocumentTests.swift
import Testing
import Foundation
import CoreGraphics
@testable import AnnotationKit

@Suite("AnnotationDocument")
struct AnnotationDocumentTests {
    @Test("Reopening isolates changes and keeps the previous edits undoable")
    @MainActor
    func reopenWithEditableHistory() throws {
        let original = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let frame = CGRect(x: 20, y: 30, width: 100, height: 50)
        original.addObject(RectangleObject(rect: frame))
        original.setCropRect(CGRect(x: 0, y: 0, width: 400, height: 200))

        let reopened = original.copyForReopening()
        #expect(!reopened.hasUnsavedChanges)
        #expect(reopened.canUndo)
        #expect(reopened.selectedObjectID == nil)
        reopened.undo()
        #expect(reopened.cropRect == nil)
        #expect(reopened.hasUnsavedChanges)
        reopened.redo()
        #expect(reopened.cropRect == original.cropRect)
        #expect(!reopened.hasUnsavedChanges)
        #expect(!reopened.hasNewUndoSteps)
        reopened.undo()
        let shape = try #require(reopened.objects.first as? RectangleObject)
        reopened.beginDrag()
        shape.move(by: CGSize(width: 40, height: 20))
        reopened.endDrag()
        #expect(reopened.hasUnsavedChanges)
        #expect(reopened.hasNewUndoSteps)
        #expect((original.objects.first as? RectangleObject)?.rect == frame)
        #expect(original.cropRect != nil)
        #expect(original.hasUnsavedChanges)
        reopened.undo()
        #expect((reopened.objects.first as? RectangleObject)?.rect == frame)
    }

    @Test("Reopening an empty checkpoint preserves redo and resets branch tracking")
    @MainActor
    func undoToEmptyCheckpoint() {
        let original = AnnotationDocument(imageSize: CGSize(width: 120, height: 60))
        #expect(!original.hasNewUndoSteps)
        original.addObject(RectangleObject(rect: CGRect(x: 20, y: 10, width: 15, height: 25)))
        original.undo()
        #expect(!original.hasUnsavedChanges)
        #expect(original.hasNewUndoSteps)
        let reopened = original.copyForReopening()
        #expect(!reopened.hasNewUndoSteps)
        #expect(reopened.canRedo)
        reopened.redo()
        reopened.undo()
        #expect(!reopened.hasUnsavedChanges)
        #expect(!reopened.hasNewUndoSteps)
    }

    @Test("Reopening a document at its oldest retained undo step starts clean")
    @MainActor
    func reopenAtOldestRetainedStep() {
        let original = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        for _ in 0...50 {
            original.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 100, height: 50)))
        }
        while original.canUndo { original.undo() }
        let reopened = original.copyForReopening()
        #expect(!reopened.objects.isEmpty)
        #expect(!reopened.hasUnsavedChanges)
        reopened.redo()
        #expect(reopened.hasUnsavedChanges)
        reopened.undo()
        #expect(!reopened.hasUnsavedChanges)
        for _ in 0...50 {
            reopened.addObject(RectangleObject(rect: CGRect(x: 22, y: 30, width: 100, height: 50)))
        }
        while reopened.canUndo { reopened.undo() }
        #expect(reopened.hasUnsavedChanges)
    }

    @Test("Add and remove objects")
    @MainActor
    func addRemove() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100))
        doc.addObject(arrow)
        #expect(doc.objects.count == 1)
        doc.removeObject(id: arrow.id)
        #expect(doc.objects.count == 0)
    }

    @Test("Undo and redo add")
    @MainActor
    func undoRedo() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100))
        doc.addObject(arrow)
        #expect(doc.objects.count == 1)
        #expect(doc.canUndo)

        doc.undo()
        #expect(doc.objects.count == 0)
        #expect(doc.canRedo)

        doc.redo()
        #expect(doc.objects.count == 1)
    }

    @Test("Selection")
    @MainActor
    func selection() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100))
        doc.addObject(arrow)
        doc.selectObject(id: arrow.id)
        #expect(doc.selectedObjectID == arrow.id)
        doc.clearSelection()
        #expect(doc.selectedObjectID == nil)
    }

    @Test("cropRect starts nil")
    @MainActor
    func cropRectDefaultNil() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        #expect(doc.cropRect == nil)
    }

    @Test("setCropRect updates value and pushes undo")
    @MainActor
    func setCropRectUndo() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let rect = CGRect(x: 100, y: 50, width: 400, height: 300)
        doc.setCropRect(rect)
        #expect(doc.cropRect == rect)
        #expect(doc.canUndo)

        doc.undo()
        #expect(doc.cropRect == nil)
        #expect(doc.canRedo)

        doc.redo()
        #expect(doc.cropRect == rect)
    }

    @Test("setCropRect with nil clears the crop")
    @MainActor
    func clearCropRect() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.setCropRect(CGRect(x: 0, y: 0, width: 100, height: 100))
        doc.setCropRect(nil)
        #expect(doc.cropRect == nil)
    }

    @Test("undo restores objects AND cropRect together")
    @MainActor
    func undoRestoresBothObjectsAndCrop() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 50, y: 50))
        doc.addObject(arrow)
        doc.setCropRect(CGRect(x: 10, y: 10, width: 100, height: 100))

        #expect(doc.objects.count == 1)
        #expect(doc.cropRect != nil)

        doc.undo()
        #expect(doc.objects.count == 1)
        #expect(doc.cropRect == nil)

        doc.undo()
        #expect(doc.objects.count == 0)
        #expect(doc.cropRect == nil)
    }

    @Test("Update image size preserves and offsets objects without pushing undo")
    @MainActor
    func updateImageSizePreservesObjects() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        let line = LineObject(start: CGPoint(x: 20, y: 30), end: CGPoint(x: 120, y: 30))
        doc.addObject(line)
        doc.setCropRect(CGRect(x: 5, y: 5, width: 50, height: 50))
        doc.undo()
        #expect(doc.canUndo)

        doc.updateImageSizePreservingObjects(
            size: CGSize(width: 520, height: 380),
            objectOffset: CGSize(width: 15, height: 25)
        )

        #expect(doc.imageSize == CGSize(width: 520, height: 380))
        #expect(doc.cropRect == nil)
        let movedLine = doc.objects[0] as? LineObject
        #expect(movedLine?.start == CGPoint(x: 35, y: 55))
        #expect(movedLine?.end == CGPoint(x: 135, y: 55))

        doc.undo()
        #expect(doc.objects.count == 0)
    }

    @Test("Undo and redo keep objects on their content after the image shifts")
    @MainActor
    func undoAndRedoFollowImageShift() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        doc.addObject(RectangleObject(rect: CGRect(x: 100, y: 80, width: 50, height: 40)))
        doc.addObject(RectangleObject(rect: CGRect(x: 10, y: 20, width: 30, height: 30)))
        doc.undo()

        let size = CGSize(width: 420, height: 310)
        doc.updateImageSizePreservingObjects(size: size, objectOffset: CGSize(width: -80, height: 60))
        doc.redo()
        #expect(doc.objects.map(\.bounds.origin) == [CGPoint(x: 20, y: 140), CGPoint(x: -70, y: 80)])
        #expect(doc.imageSize == size)
        doc.updateImageSizePreservingObjects(size: size, objectOffset: CGSize(width: 5, height: 0))
        doc.undo()
        #expect(doc.objects.map(\.bounds.origin) == [CGPoint(x: 25, y: 140)])
        #expect(doc.imageSize == size)
    }

    @Test("Fresh document has no unsaved changes")
    @MainActor
    func freshDocumentIsClean() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        #expect(doc.hasUnsavedChanges == false)
    }

    @Test("Adding an object marks the document dirty")
    @MainActor
    func addObjectMarksDirty() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.addObject(ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100)))
        #expect(doc.hasUnsavedChanges == true)
    }

    @Test("Undoing back to the start is clean again")
    @MainActor
    func undoBackToCleanIsClean() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.addObject(ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100)))
        doc.undo()
        #expect(doc.hasUnsavedChanges == false)
    }

    @Test("Adding then removing the object stays dirty")
    @MainActor
    func addThenRemoveStaysDirty() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100))
        doc.addObject(arrow)
        doc.removeObject(id: arrow.id)
        #expect(doc.hasUnsavedChanges == true)
    }

    @Test("Setting a crop rect marks the document dirty")
    @MainActor
    func cropRectMarksDirty() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.setCropRect(CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(doc.hasUnsavedChanges == true)
        doc.undo()
        #expect(doc.hasUnsavedChanges == false)
    }

    @Test("Transform history binds to the reopened image and only advances after a successful replacement")
    @MainActor
    func transactionalImageTransform() {
        let size = CGSize(width: 160, height: 80)
        let crop = CGRect(x: 5, y: 12, width: 35, height: 60)
        let rotatedSize = CGSize(width: size.height, height: size.width)
        let rotation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: size.width)
        let original = AnnotationDocument(imageSize: size)
        original.setCropRect(crop)
        original.transformSourceImage = { _ in
            Issue.record("The reopened document used the original editor")
            return false
        }
        original.replaceImage(size: rotatedSize, transform: rotation)
        let reopened = original.copyForReopening()

        reopened.undo()
        #expect(!reopened.hasUnsavedChanges)
        #expect(reopened.imageSize == rotatedSize)

        var transforms: [CGAffineTransform] = []
        // Fail the first attempt in each direction, then let the retry proceed.
        reopened.transformSourceImage = {
            transforms.append($0)
            return transforms.count.isMultiple(of: 2)
        }
        reopened.undo()
        #expect(reopened.imageSize == rotatedSize)
        #expect(reopened.cropRect == nil)
        #expect(reopened.canUndo && !reopened.canRedo)
        #expect(!reopened.hasUnsavedChanges)
        reopened.undo()
        #expect(reopened.imageSize == size)
        #expect(reopened.cropRect == crop)
        #expect(reopened.hasUnsavedChanges)
        reopened.redo()
        #expect(reopened.canRedo)
        #expect(reopened.cropRect == crop)
        reopened.redo()
        #expect(reopened.imageSize == rotatedSize)
        #expect(reopened.cropRect == nil)
        #expect(!reopened.hasUnsavedChanges)
        #expect(transforms == [rotation.inverted(), rotation.inverted(), rotation, rotation])
        #expect(original.imageSize == rotatedSize)
    }

    @Test("Replacing the image (rotate/flip) marks the document dirty")
    @MainActor
    func replaceImageMarksDirty() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.replaceImage(size: CGSize(width: 600, height: 800))
        #expect(doc.hasUnsavedChanges == true)
    }

    @Test("Adding several objects is one undo step")
    @MainActor
    func addObjectsUndoesAtOnce() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100))
        doc.addObject(arrow)
        doc.addObjects((0..<3).map { PixelateObject(rect: CGRect(x: $0 * 100, y: 0, width: 80, height: 20)) })
        #expect(doc.objects.count == 4)
        #expect(doc.selectedObjectID == arrow.id)

        doc.undo()
        #expect(doc.objects.count == 1)
        doc.redo()
        #expect(doc.objects.count == 4)
        doc.undo()
        doc.undo()
        #expect(doc.objects.isEmpty)
        #expect(!doc.canUndo)
    }

    @Test("Adding no objects leaves the history alone")
    @MainActor
    func addNoObjects() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.addObject(ArrowObject(start: .zero, end: CGPoint(x: 100, y: 100)))
        doc.undo()
        doc.addObjects([])
        #expect(!doc.canUndo)
        #expect(doc.canRedo)
    }

    @Test("Rects an existing redaction already covers are dropped")
    @MainActor
    func rectsNotYetRedacted() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        doc.addObject(PixelateObject(rect: CGRect(x: 0, y: 0, width: 100, height: 20)))
        doc.addObject(RectangleObject(rect: CGRect(x: 0, y: 100, width: 100, height: 20)))
        let nearlySame = CGRect(x: 5, y: 0, width: 100, height: 20)
        let partlyCovered = CGRect(x: 50, y: 0, width: 100, height: 20)
        let underAShape = CGRect(x: 0, y: 100, width: 100, height: 20)
        #expect(doc.rectsNotYetRedacted([nearlySame, partlyCovered, underAShape]) == [partlyCovered, underAShape])
    }

    @Test("Only complete containment by a redaction suppresses a smaller rescan", arguments: RedactionMode.allCases)
    @MainActor
    func containedRescan(mode: RedactionMode) {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let covered = CGRect(x: 20, y: 40, width: 250, height: 80)
        doc.addObject(PixelateObject(rect: covered, mode: mode))
        doc.addObject(RectangleObject(rect: covered.offsetBy(dx: 320, dy: 0)))
        let small = CGRect(x: 20, y: 66, width: 206, height: 32)
        let partial = small.offsetBy(dx: -1, dy: 0)
        let larger = covered.insetBy(dx: -20, dy: -30)
        let elsewhere = small.offsetBy(dx: 320, dy: 0)
        let candidates = [small, partial, larger, elsewhere]
        #expect(doc.rectsNotYetRedacted(candidates) == [partial, larger, elsewhere])
        let needsSolid = doc.rectsNotYetRedacted([small, covered], requiredSolidOpacity: 1)
        #expect(needsSolid == (mode == .solid ? [] : [small, covered]))
    }

    @Test("Only a visible source filter above a solid mask requires another solid pass",
          arguments: [RedactionMode.blur, .pixelate], [0, 100, 206, 320])
    @MainActor
    func sourceFilterAboveSolid(mode: RedactionMode, offset: Int) {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let target = CGRect(x: 20, y: 66, width: 206, height: 32)
        let filter = PixelateObject(rect: target.offsetBy(dx: CGFloat(offset), dy: 0), mode: mode)
        let solid = PixelateObject(rect: target.insetBy(dx: -10, dy: -20), mode: .solid)
        doc.addObjects([filter, solid])
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1).isEmpty)
        doc.undo()

        doc.addObjects([solid, filter, RectangleObject(rect: target)])
        let expected = offset < 206 ? [target] : []
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1) == expected)
        #expect(doc.rectsNotYetRedacted([target]).isEmpty)
        doc.addObject(PixelateObject(rect: target, mode: .solid))
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1).isEmpty)
        doc.undo()
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1) == expected)
    }

    @Test("Only the visible part of the rounded filter crop can expose an earlier mask")
    @MainActor
    func partialSolidRepair() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let target = CGRect(x: 20, y: 40, width: 200, height: 40)
        doc.addObject(PixelateObject(rect: target, mode: .solid))
        doc.addObject(PixelateObject(rect: target.offsetBy(dx: 199.8, dy: 0), mode: .blur))
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1).isEmpty)
        doc.addObject(PixelateObject(rect: target.offsetBy(dx: 160, dy: 0), mode: .blur))
        doc.addObject(PixelateObject(rect: target.offsetBy(dx: -10, dy: 0), mode: .solid))
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1) == [target])
        doc.addObject(PixelateObject(rect: target.offsetBy(dx: 190, dy: 0), mode: .solid))
        #expect(doc.rectsNotYetRedacted([target], requiredSolidOpacity: 1).isEmpty)
    }

    @Test("A translucent mask cannot suppress a stronger solid redaction")
    @MainActor
    func translucentRescan() {
        let doc = AnnotationDocument(imageSize: CGSize(width: 800, height: 600))
        let mask = PixelateObject(rect: CGRect(x: 20, y: 40, width: 250, height: 80), mode: .solid)
        mask.style.opacity = 0.5
        doc.addObject(mask)
        let small = mask.rect.insetBy(dx: 20, dy: 20)
        #expect(doc.rectsNotYetRedacted([small], requiredSolidOpacity: 1) == [small])
        #expect(doc.rectsNotYetRedacted([small], requiredSolidOpacity: 0.5).isEmpty)
        mask.style.opacity = 0
        #expect(doc.rectsNotYetRedacted([small]) == [small])
    }
}
