import AppKit
import CaptureKit
import Combine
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
        CaptureDisplayGeometry.editorAlignedRect(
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

/// The display layout and window list must refer to the same desktop as the frozen images.
@MainActor
struct SmartSelectionPreparation {
    private let layout = SelectionDisplayLayout.current
    private let mode: SelectionSnappingMode
    private let exclusions: Set<CGWindowID>
    let enumeration: Task<SelectionSnapWindows, Error>

    init(mode: SelectionSnappingMode, excluding panels: [NSWindow]) {
        self.mode = mode
        exclusions = Self.excludedWindowIDs(including: panels)
        enumeration = Task.detached(priority: .userInitiated) {
            if mode == .off {
                return SelectionSnapWindows(selectable: try await ContentEnumerator.windows())
            }
            return ContentEnumerator.selectionWindowsSnapshot()
        }
    }

    /// Capture UI can be created or dismissed while the window list is in flight.
    /// Match our own windows by ID so ordinary documents and other apps' blockers survive.
    static func excludedWindowIDs(including panels: [NSWindow] = []) -> Set<CGWindowID> {
        let captureUI = NSApp.windows.filter {
            $0.sharingType == .none || $0 is CaptureFreezeWindow || $0 is CaptureOverlayWindow
        }
        return Set((panels + captureUI).compactMap { CGWindowID(exactly: $0.windowNumber) })
    }

    func session(
        for screens: [(NSScreen, CGImage)],
        modifiers: SelectionDragModifiers = SelectionDragModifiers(launchedWith: [])
    ) -> SelectionSnapSession? {
        let current = SelectionDisplayLayout.current
        guard screens.allSatisfy({ current.matches(layout, on: $0.0.displayID) }) else { return nil }
        return SelectionSnapSession(mode: mode, displays: displays(for: screens), modifiers: modifiers, layout: current)
    }

    func displays(for screens: [(NSScreen, CGImage)]) -> [CGDirectDisplayID: SelectionSnapSession.Display] {
        var displays: [CGDirectDisplayID: SelectionSnapSession.Display] = [:]
        for (screen, image) in screens {
            guard let bounds = layout.bounds[screen.displayID] else { continue }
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
    private var layout: SelectionDisplayLayout
    private var screenChanges: AnyCancellable?
    private(set) var isValid = true
    var onInvalidation: (() -> Void)?
    var displayBounds: [CGDirectDisplayID: CGRect] { isValid ? layout.bounds : [:] }
    private let waitingOverlays = NSHashTable<CaptureOverlayWindow>.weakObjects()
    private var targets: [CGDirectDisplayID: Targets] = [:]
    private var retiredCaptureWindows: Set<CGWindowID> = []
    private var activeID: CGDirectDisplayID?
    private var cachedField: SelectionSnapField?
    private var pixels: SelectionSnapPixels?
    private var preparation: Task<Void, Never>?

    init?(
        mode: SelectionSnappingMode,
        displays: [CGDirectDisplayID: Display],
        modifiers: SelectionDragModifiers = SelectionDragModifiers(launchedWith: []),
        layout: SelectionDisplayLayout? = nil
    ) {
        guard !displays.isEmpty else { return nil }
        self.mode = mode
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
            targets.removeAll()
            waitingOverlays.removeAllObjects()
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

    func prepareForReselection() -> Bool {
        updateLayout(.current)
        guard isValid else { return false }
        // A pending window list may contain stage panels that Change Area is about to close.
        if targets.count < displays.count {
            retiredCaptureWindows.formUnion(SmartSelectionPreparation.excludedWindowIDs())
        }
        return true
    }

    /// Change Area may freeze a newly connected or previously unavailable display.
    func addDisplays(_ additional: [CGDirectDisplayID: Display]) {
        let current = SelectionDisplayLayout.current
        for (id, display) in additional where displays[id] == nil {
            displays[id] = display
            layout.bounds[id] = display.bounds
            layout.scales[id] = current.scales[id]
        }
    }

    func install(
        _ windows: SelectionSnapWindows, excluding ids: Set<CGWindowID>,
        on displayIDs: Set<CGDirectDisplayID>, liveOverlays: [CaptureOverlayWindow] = []
    ) {
        guard isValid else { return }
        let excluded = ids.union(retiredCaptureWindows).union(SmartSelectionPreparation.excludedWindowIDs())
        let targets = Targets(
            windows: windows, excluded: excluded, candidates: windows.selectable.filter { !excluded.contains($0.id) }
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
        guard isValid else { return }
        for overlay in overlays {
            guard displays[overlay.displayID]?.bounds.size == CGDisplayBounds(overlay.displayID).size else { continue }
            if let targets = targets[overlay.displayID] {
                overlay.setWindowSnapCandidates(targets.candidates, animated: false)
            } else {
                waitingOverlays.add(overlay)
            }
        }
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
