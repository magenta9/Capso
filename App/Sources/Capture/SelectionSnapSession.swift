import AppKit
import CaptureKit
import SharedKit

/// Ignore the launching shortcut's drag modifiers only until each key is released.
@MainActor
final class SelectionDragModifiers {
    private var launchMonitors: [OwnedEventMonitor] = []
    private var held: NSEvent.ModifierFlags

    init(launchedWith modifiers: NSEvent.ModifierFlags) {
        held = modifiers.intersection([.shift, .option])
    }

    // A release and second press can both arrive while the screenshot is freezing.
    // Only the inherited keys need this bridge to the overlay's own event monitors.
    func observeLaunch(using registrar: EventMonitorRegistrar = .live) {
        guard !held.isEmpty, launchMonitors.isEmpty else { return }
        let local = registrar.addLocal(.flagsChanged) { [weak self] event in
            self?.held.formIntersection(event.modifierFlags)
            return event
        }
        let global = registrar.addGlobal(.flagsChanged) { [weak self] event in
            self?.held.formIntersection(event.modifierFlags)
        }
        launchMonitors = [local, global].map { OwnedEventMonitor(token: $0, remove: registrar.remove) }
    }

    func finishLaunch(with flags: NSEvent.ModifierFlags) {
        held.formIntersection(flags)
        launchMonitors.forEach { $0.invalidate() }
        launchMonitors.removeAll()
    }

    func effective(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        held.formIntersection(flags)
        return flags.subtracting(held)
    }
}

@MainActor
struct SelectionSnapSource {
    fileprivate let session: SelectionSnapSession
    fileprivate let displayID: CGDirectDisplayID
    let bounds: CGRect
    fileprivate let image: CGImage

    var field: SelectionSnapField? {
        session.mode == .off ? nil : session.field(on: self)
    }

    @discardableResult
    func prepareForDrag() -> Task<Void, Never>? {
        session.prepare(on: self)
    }

    func alignedForEditor(_ rect: CGRect) -> CGRect {
        CaptureDisplayGeometry.editorAlignedRect(
            rect, screenSize: bounds.size, imageSize: CGSize(width: image.width, height: image.height)
        )
    }

    var modifiers: SelectionDragModifiers { session.modifiers }
}

/// The display layout and window list must refer to the same desktop as the frozen images.
@MainActor
struct SmartSelectionPreparation {
    private let bounds: [CGDirectDisplayID: CGRect]
    private let mode: SelectionSnappingMode
    private let exclusions: Set<CGWindowID>
    let enumeration: Task<SelectionSnapWindows, Error>

    init(mode: SelectionSnappingMode, excluding panels: [NSWindow]) {
        self.mode = mode
        bounds = Dictionary(uniqueKeysWithValues: NSScreen.screens.map { ($0.displayID, CGDisplayBounds($0.displayID)) })
        exclusions = Set(panels.compactMap { CGWindowID(exactly: $0.windowNumber) })
        enumeration = Task.detached(priority: .userInitiated) {
            if mode == .off {
                return SelectionSnapWindows(selectable: try await ContentEnumerator.windows())
            }
            return ContentEnumerator.selectionWindowsSnapshot()
        }
    }

    func session(
        for screens: [(NSScreen, CGImage)],
        modifiers: SelectionDragModifiers = SelectionDragModifiers(launchedWith: [])
    ) -> SelectionSnapSession? {
        SelectionSnapSession(mode: mode, displays: displays(for: screens), modifiers: modifiers)
    }

    func displays(for screens: [(NSScreen, CGImage)]) -> [CGDirectDisplayID: SelectionSnapSession.Display] {
        var displays: [CGDirectDisplayID: SelectionSnapSession.Display] = [:]
        for (screen, image) in screens {
            guard let bounds = bounds[screen.displayID] else { continue }
            displays[screen.displayID] = (bounds, image)
        }
        return displays
    }

    func deliverWindows(
        to session: SelectionSnapSession?,
        for screens: [(NSScreen, CGImage)],
        preloaded: SelectionSnapWindows? = nil,
        liveOverlays: [CaptureOverlayWindow] = [],
        excluding panels: [NSWindow]
    ) {
        guard let session, !screens.isEmpty || !liveOverlays.isEmpty else {
            enumeration.cancel()
            return
        }
        let displayIDs = Set(screens.map { $0.0.displayID })
        let ids = exclusions.union(panels.compactMap { CGWindowID(exactly: $0.windowNumber) })
        if let preloaded {
            session.install(preloaded, excluding: ids, on: displayIDs, liveOverlays: liveOverlays)
        } else {
            // A later retry on the same display may already have a different frozen image.
            let live = NSHashTable<CaptureOverlayWindow>.weakObjects()
            liveOverlays.forEach { live.add($0) }
            Task { [weak session, enumeration] in
                guard let snapshot = try? await enumeration.value else { return }
                session?.install(snapshot, excluding: ids, on: displayIDs, liveOverlays: live.allObjects)
            }
        }
    }
}

/// A single Smart Screenshot freeze. Geometry may arrive after the overlay opens.
/// The mouse-down snapshot stays immutable even if the underlying cache changes.
@MainActor
final class SelectionSnapSession {
    typealias Display = (bounds: CGRect, image: CGImage)

    private struct Targets {
        let windows: SelectionSnapWindows
        let excluded: Set<CGWindowID>
        let candidates: [WindowInfo]
    }

    let modifiers: SelectionDragModifiers
    let mode: SelectionSnappingMode
    private var displays: [CGDirectDisplayID: Display]
    private let waitingOverlays = NSHashTable<CaptureOverlayWindow>.weakObjects()
    private var targets: [CGDirectDisplayID: Targets] = [:]
    private var activeID: CGDirectDisplayID?
    private var cachedField: SelectionSnapField?
    private var pixels: SelectionSnapPixels?
    private var preparation: Task<Void, Never>?

    init?(
        mode: SelectionSnappingMode,
        displays: [CGDirectDisplayID: Display],
        modifiers: SelectionDragModifiers = SelectionDragModifiers(launchedWith: [])
    ) {
        guard !displays.isEmpty else { return nil }
        self.mode = mode
        self.displays = displays
        self.modifiers = modifiers
    }

    deinit { preparation?.cancel() }

    func source(for screen: NSScreen, image: CGImage) -> SelectionSnapSource? {
        source(displayID: screen.displayID, bounds: CGDisplayBounds(screen.displayID), image: image)
    }

    func source(displayID: CGDirectDisplayID, bounds: CGRect, image: CGImage) -> SelectionSnapSource? {
        guard let display = displays[displayID],
              display.image === image, display.bounds == bounds, !bounds.isEmpty else { return nil }
        return SelectionSnapSource(session: self, displayID: displayID, bounds: bounds, image: image)
    }

    /// Change Area may freeze a newly connected or previously unavailable display.
    func addDisplays(_ additional: [CGDirectDisplayID: Display]) {
        displays.merge(additional) { original, _ in original }
    }

    func install(
        _ windows: SelectionSnapWindows, excluding ids: Set<CGWindowID>,
        on displayIDs: Set<CGDirectDisplayID>, liveOverlays: [CaptureOverlayWindow] = []
    ) {
        let targets = Targets(
            windows: windows, excluded: ids, candidates: windows.selectable.filter { !ids.contains($0.id) }
        )
        for id in displayIDs where displays[id] != nil && self.targets[id] == nil {
            self.targets[id] = targets
            if id == activeID { cachedField = nil }
        }
        // A failed freeze still supports window clicks, never drag targets.
        for overlay in liveOverlays where overlay.isVisible {
            overlay.setWindowSnapCandidates(targets.candidates, animated: true)
        }
        for overlay in waitingOverlays.allObjects {
            guard let targets = self.targets[overlay.displayID] else { continue }
            waitingOverlays.remove(overlay)
            if overlay.isVisible { overlay.setWindowSnapCandidates(targets.candidates, animated: true) }
        }
    }

    /// Change Area can replace the initial overlays before enumeration finishes.
    /// Keep only the current overlays, and never re-enumerate a frozen desktop.
    func attach(to overlays: [CaptureOverlayWindow]) {
        waitingOverlays.removeAllObjects()
        for overlay in overlays {
            guard displays[overlay.displayID]?.bounds == CGDisplayBounds(overlay.displayID) else { continue }
            if let targets = targets[overlay.displayID] {
                overlay.setWindowSnapCandidates(targets.candidates, animated: false)
            } else {
                waitingOverlays.add(overlay)
            }
        }
    }

    fileprivate func prepare(on source: SelectionSnapSource) -> Task<Void, Never>? {
        guard activeID != source.displayID else { return preparation }
        preparation?.cancel()
        cachedField = nil
        pixels = nil
        activeID = source.displayID
        guard mode == .windowsAndContent else { return nil }
        let image = source.image
        let size = source.bounds.size
        preparation = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled, let pixels = SelectionSnapPixels(image: image, screenSize: size) else { return }
            await self?.installPixels(pixels)
        }
        return preparation
    }

    fileprivate func field(on source: SelectionSnapSource) -> SelectionSnapField {
        _ = prepare(on: source)
        if let cachedField { return cachedField }
        let targets = targets[source.displayID]
        let field = SelectionSnapField(
            displayBounds: source.bounds,
            imageSize: CGSize(width: source.image.width, height: source.image.height),
            windows: targets?.windows ?? SelectionSnapWindows(selectable: []),
            excluding: targets?.excluded ?? [],
            pixels: pixels
        )
        cachedField = field
        return field
    }

    private func installPixels(_ pixels: SelectionSnapPixels) {
        guard !Task.isCancelled else { return }
        self.pixels = pixels
        cachedField = nil
    }
}
