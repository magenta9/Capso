import AnnotationKit
import CoreGraphics
import Foundation
import Observation
import SharedKit

/// The canvas and its objects stay in the same coordinate system even when
/// the flattened output was cropped, expanded, beautified or resized.
struct ScreenshotEdits {
    let sourceImage: CGImage
    let beautify: BeautifySettings
    let outputSize: CGSize?
    let hasAnnotations: Bool
    private let document: AnnotationDocument

    @MainActor
    init(sourceImage: CGImage, document: AnnotationDocument, beautify: BeautifySettings, outputSize: CGSize?) {
        self.sourceImage = sourceImage
        self.document = document.copyForReopening()
        self.hasAnnotations = !document.objects.isEmpty
        self.beautify = beautify
        self.outputSize = outputSize
    }

    @MainActor
    func makeDocument() -> AnnotationDocument { document.copyForReopening() }
}

struct AnnotationEditorOutput {
    let image: CGImage
    let edits: ScreenshotEdits?
}

@MainActor
@Observable
final class AnnotationEditorOutputState {
    private let original: AnnotationEditorOutput?
    private let initialBeautify: BeautifySettings
    var beautify: BeautifySettings
    var outputSize: CGSize?

    init(original: AnnotationEditorOutput? = nil) {
        self.original = original
        let initial = original?.edits?.beautify ?? .saved()
        self.initialBeautify = initial
        self.beautify = initial
        self.outputSize = original?.edits?.outputSize
    }

    func hasUnsavedChanges(in document: AnnotationDocument) -> Bool {
        document.hasUnsavedChanges || beautify != initialBeautify || outputSize != original?.edits?.outputSize
    }

    func reusableOutput(for document: AnnotationDocument) -> AnnotationEditorOutput? {
        guard let original, !hasUnsavedChanges(in: document) else { return nil }
        guard document.hasNewUndoSteps else { return original }
        return makeOutput(
            image: original.image, sourceImage: original.edits?.sourceImage ?? original.image, document: document
        )
    }

    func makeOutput(image: CGImage, sourceImage: CGImage, document: AnnotationDocument) -> AnnotationEditorOutput {
        // A first delivery must not retain the unredacted source or undo history.
        let edits = original == nil ? nil : ScreenshotEdits(
            sourceImage: sourceImage, document: document, beautify: beautify, outputSize: outputSize
        )
        return AnnotationEditorOutput(image: image, edits: edits)
    }
}

struct ScreenshotHistoryEditing {
    enum Destination {
        case quickAccess
        case delivered(SavedScreenshotFile?)
    }

    let original: AnnotationEditorOutput?
    let commit: @MainActor (AnnotationEditorOutput, Destination) -> Void
}
