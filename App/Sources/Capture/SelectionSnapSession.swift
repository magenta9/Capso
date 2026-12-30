import AppKit
import CaptureKit
import Combine
import SharedKit

@MainActor
struct SelectionSnapSource {
    fileprivate let session: SelectionSnapSession
    fileprivate let displayID: CGDirectDisplayID
    let bounds: CGRect
    fileprivate let image: CGImage

    var field: SelectionSnapField? {
        session.mode == .off || !session.isValid ? nil : session.field(on: self)
    }

    func matches(_ screen: NSScreen) -> Bool {
        displayID == screen.displayID && session.source(for: screen, image: image) != nil
    }

    @discardableResult
    func prepareForDrag() -> Task<Void, Never>? {
        session.prepare(on: self)
    }

    func alignedForEditor(_ rect: CGRect) -> CGRect {
        guard session.mode != .off else { return rect }
        return CaptureDisplayGeometry.editorAlignedRect(
            rect, screenSize: bounds.size, imageSize: CGSize(width: image.width, height: image.height)
        )
    }

    func ownsDragPoint(_ point: CGPoint, in localBounds: CGRect) -> Bool {
        // Quartz includes the top and left. Keep the other two edges only at the outer desktop boundary.
        if NSMouseInRect(point, localBounds, false) { return true }
        guard (localBounds.minX...localBounds.maxX).contains(point.x),
              (localBounds.minY...localBounds.maxY).contains(point.y) else { return false }
        let displays = session.displayBounds
        guard let frame = displays[displayID] else { return false }
        let quartz = CGPoint(
            x: frame.minX + (point.x - localBounds.minX),
            y: frame.minY + (localBounds.maxY - point.y)
        )
        return !displays.contains { $0.key != displayID && $0.value.contains(quartz) }
    }

    var modifiers: SelectionDragModifiers { session.modifiers }
}

/// A display can move without changing the mapping of local points to frozen pixels.
struct SelectionDisplayLayout {
    var bounds: [CGDirectDisplayID: CGRect]
    var scales: [CGDirectDisplayID: CGFloat]

    @MainActor static var current: Self {
        var layout = Self(bounds: [:], scales: [:])
        for screen in NSScreen.screens {
            let id = screen.displayID
            layout.bounds[id] = CGDisplayBounds(id)
            layout.scales[id] = screen.backingScaleFactor
        }
        return layout
    }

    func matches(_ original: Self, on id: CGDirectDisplayID) -> Bool {
        guard let bounds = bounds[id], bounds.size == original.bounds[id]?.size else { return false }
        return scales[id] == original.scales[id]
    }
}

/// One Smart Screenshot freeze. The window list is already available before presentation.
/// Only the display under the pointer needs a pixel buffer.
@MainActor
final class SelectionSnapSession {
    typealias Display = (bounds: CGRect, image: CGImage)

    let modifiers: SelectionDragModifiers
    let mode: SelectionSnappingMode
    private let windows: SelectionSnapWindows
    private let displays: [CGDirectDisplayID: Display]
    private var layout: SelectionDisplayLayout
    private var screenChanges: AnyCancellable?
    private(set) var isValid = true
    var onInvalidation: (() -> Void)?
    var displayBounds: [CGDirectDisplayID: CGRect] { isValid ? layout.bounds : [:] }
    private var activeID: CGDirectDisplayID?
    private var cachedField: SelectionSnapField?
    private var pixels: SelectionSnapPixels?
    private var preparation: Task<Void, Never>?

    init?(
        mode: SelectionSnappingMode,
        displays: [CGDirectDisplayID: Display],
        windows: SelectionSnapWindows,
        modifiers: SelectionDragModifiers = SelectionDragModifiers(launchedWith: []),
        layout: SelectionDisplayLayout? = nil
    ) {
        guard !displays.isEmpty else { return nil }
        self.mode = mode
        self.windows = windows
        self.displays = displays
        self.modifiers = modifiers
        self.layout = layout ?? SelectionDisplayLayout(
            bounds: displays.mapValues(\.bounds), scales: SelectionDisplayLayout.current.scales
        )
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updateLayout(.current) }
            }
    }

    deinit { preparation?.cancel() }

    func updateLayout(_ current: SelectionDisplayLayout) {
        guard isValid else { return }
        guard displays.keys.allSatisfy({ current.matches(layout, on: $0) }) else {
            isValid = false
            screenChanges = nil
            preparation?.cancel()
            cachedField = nil
            pixels = nil
            onInvalidation?()
            return
        }
        layout = current
    }

    func source(for screen: NSScreen, image: CGImage) -> SelectionSnapSource? {
        let id = screen.displayID
        guard screen.frame.size == displays[id]?.bounds.size,
              layout.scales[id] == screen.backingScaleFactor else { return nil }
        return source(displayID: id, bounds: CGDisplayBounds(id), image: image)
    }

    func source(displayID: CGDirectDisplayID, bounds: CGRect, image: CGImage) -> SelectionSnapSource? {
        guard isValid, let display = displays[displayID],
              display.image === image, display.bounds.size == bounds.size, !bounds.isEmpty else { return nil }
        // WindowServer rows are in the original desktop's coordinate space even after a translation.
        return SelectionSnapSource(session: self, displayID: displayID, bounds: display.bounds, image: image)
    }

    func frozenSize(on id: CGDirectDisplayID) -> CGSize? {
        displays[id]?.bounds.size
    }

    func frozenScale(on id: CGDirectDisplayID) -> CGFloat? {
        layout.scales[id]
    }

    fileprivate func prepare(on source: SelectionSnapSource) -> Task<Void, Never>? {
        guard isValid else { return nil }
        guard activeID != source.displayID else { return preparation }
        preparation?.cancel()
        cachedField = nil
        pixels = nil
        activeID = source.displayID
        guard mode == .windowsAndContent else { return nil }
        let image = source.image
        let size = source.bounds.size
        let id = source.displayID
        preparation = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled, let pixels = SelectionSnapPixels(image: image, screenSize: size) else { return }
            await self?.installPixels(pixels, on: id)
        }
        return preparation
    }

    fileprivate func field(on source: SelectionSnapSource) -> SelectionSnapField {
        _ = prepare(on: source)
        if let cachedField { return cachedField }
        let field = SelectionSnapField(
            displayBounds: source.bounds,
            imageSize: CGSize(width: source.image.width, height: source.image.height),
            windows: windows,
            pixels: pixels
        )
        cachedField = field
        return field
    }

    private func installPixels(_ pixels: SelectionSnapPixels, on id: CGDirectDisplayID) {
        guard isValid, activeID == id, !Task.isCancelled else { return }
        self.pixels = pixels
        cachedField = nil
    }
}
