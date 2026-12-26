import CoreGraphics

/// One visible segment in display-local points, with the origin at bottom left.
struct SelectionSnapEdge: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        case display
        case window(CGWindowID)
        case content
    }

    let source: Source
    let side: CGRectEdge
    let position: CGFloat
    let span: ClosedRange<CGFloat>
}

extension CGRectEdge {
    var isX: Bool { self == .minXEdge || self == .maxXEdge }
}

/// The targets that were available at mouse-down. A late source belongs to the next drag.
public struct SelectionSnapField: Sendable {
    let screenSize: CGSize
    let imageSize: CGSize
    let geometry: [SelectionSnapEdge]
    let content: (@Sendable (CGRectEdge, CGFloat, CGRect) -> [SelectionSnapEdge])?

    init(
        screenSize: CGSize,
        imageSize: CGSize,
        geometry: [SelectionSnapEdge],
        content: (@Sendable (CGRectEdge, CGFloat, CGRect) -> [SelectionSnapEdge])? = nil
    ) {
        self.screenSize = screenSize
        self.imageSize = imageSize
        self.geometry = geometry
        self.content = content
    }
}

extension SelectionSnapField {
    public init(
        displayBounds: CGRect,
        imageSize: CGSize,
        windows: SelectionSnapWindows,
        excluding ids: Set<CGWindowID> = [],
        pixels: SelectionSnapPixels? = nil
    ) {
        self.init(
            screenSize: displayBounds.size,
            imageSize: imageSize,
            geometry: windows.edges(in: displayBounds, excluding: ids),
            content: pixels?.edges(near:position:in:)
        )
    }
}
