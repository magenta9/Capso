import AnnotationKit
import CoreGraphics
import Foundation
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

struct ScreenshotHistoryEditing {
    enum Destination {
        case quickAccess
        case delivered(URL?)
    }

    let original: AnnotationEditorOutput?
    let revisionID: UUID
    let commit: @MainActor (AnnotationEditorOutput, Destination) -> Void
}
