import CoreGraphics

@MainActor
public final class AnnotationClipboard {
    public static let shared = AnnotationClipboard()

    private var copiedObject: (any AnnotationObject)?

    public init() {}

    @discardableResult
    public func copySelection(from document: AnnotationDocument) -> Bool {
        guard let selectedObject = document.selectedObject else { return false }
        copiedObject = selectedObject.copy()
        return true
    }

    /// A known destination image density sets the ruler's point scale. Omit it to keep the copied scale.
    @discardableResult
    public func paste(into document: AnnotationDocument, offset: CGSize, pixelsPerPoint: CGFloat? = nil) -> Bool {
        guard let copiedObject else { return false }
        document.insertCopy(of: copiedObject, offset: offset, pixelsPerPoint: pixelsPerPoint)
        return true
    }
}
