import AppKit
import Combine
import Observation
import SharedKit

@MainActor
@Observable
final class CapturePreviewPage {
    var index = 0
    var count = 1
    var totalCardCount = 1
    var select: ((Int) -> Void)?
    var isVisible = true
    var isCollapsed = false
    var onExpand: (() -> Void)?
    @ObservationIgnored var onHeightChange: ((CGFloat) -> Void)?
    @ObservationIgnored var acceptsMeasuredHeights = true
    @ObservationIgnored private var pendingHeightChange: (() -> Void)?
    @ObservationIgnored private var heightChangeScheduled = false

    // SwiftUI can report several heights inside NSHostingView.layout. Resizing
    // the window there would lay out the same view again before it returns.
    func scheduleHeightChange(_ change: @escaping () -> Void) {
        guard acceptsMeasuredHeights else { return }
        pendingHeightChange = change
        guard !heightChangeScheduled else { return }
        heightChangeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let change = self.pendingHeightChange
            self.pendingHeightChange = nil
            self.heightChangeScheduled = false
            change?()
        }
    }

    func cancelPendingHeightChange() {
        pendingHeightChange = nil
    }
}

/// One chronological stack per display. Both capture modes participate in
/// placement and sampling exclusion, but keep ownership of their own files.
@MainActor
@Observable
final class CaptureResultStack {
    private struct CachedDisplay {
        let id: CGDirectDisplayID
        let frame: CGRect
        let screen: NSScreen
    }

    private(set) var panels: [CaptureResultPanel] = []
    var isSelecting: () -> Bool = { false }
    private let settings: AppSettings
    private let pointerLocation: () -> NSPoint
    @ObservationIgnored private var displayTimer: Timer?
    @ObservationIgnored private var displayChanges: AnyCancellable?
    @ObservationIgnored private var cachedDisplays: [CachedDisplay] = []
    @ObservationIgnored private var cachedFollowsPointer: Bool
    @ObservationIgnored private var lastPolledPointerLocation: NSPoint?
    private var captureDepth = 0
    var isHidingForCapture: Bool { captureDepth > 0 }
    @ObservationIgnored var historyPanel: ScreenshotHistoryPanel? {
        didSet {
            for case let window as QuickAccessWindow in panels {
                window.isHistoryOpen = historyPanel != nil
            }
        }
    }
    @ObservationIgnored private weak var foregroundScreenshot: QuickAccessWindow?
    private var pageIndices: [CGDirectDisplayID: Int] = [:]
    private var deferred: [(panel: CaptureResultPanel, sourceFrame: NSRect?)] = []
    /// The cards were swiped down out of the way.
    private(set) var isCollapsed = false

    init(settings: AppSettings, pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }) {
        self.settings = settings
        self.pointerLocation = pointerLocation
        self.cachedFollowsPointer = settings.quickAccessFollowsPointer
    }

    func targetScreen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        if settings.quickAccessFollowsPointer {
            let point = pointerLocation()
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) { return screen }
        }
        return NSScreen.screens.first { $0.displayID == displayID }
    }

    func present(_ panel: CaptureResultPanel, from sourceFrame: NSRect? = nil) {
        if let window = panel as? QuickAccessWindow {
            window.isHistoryOpen = historyPanel != nil
            foregroundScreenshot = window
        }
        panel.onCollapseRequested = { [weak self] collapsed in
            self?.setCollapsed(collapsed)
        }
        panel.onResize = { [weak self, weak panel] in
            self?.reposition(keepingVisible: panel?.page.isVisible == true ? panel : nil)
        }
        isCollapsed = false
        panels.append(panel)
        reposition(adding: panel)
        if captureDepth > 0 {
            deferred.append((panel, sourceFrame))
        } else {
            panel.show(from: sourceFrame)
        }
        if displayChanges == nil { observeDisplays() }
        refreshTracking()
    }

    func setCollapsed(_ collapsed: Bool) {
        guard isCollapsed != collapsed else { return }
        isCollapsed = collapsed
        reposition()
    }

    func reveal(_ panel: CaptureResultPanel) {
        guard panels.contains(where: { $0 === panel }), !panel.isClosing else { return }
        if let window = panel as? QuickAccessWindow { foregroundScreenshot = window }
        isCollapsed = false
        reposition(keepingVisible: panel)
        if captureDepth == 0, panel.isVisible {
            panel.orderFrontRegardless()
            panel.refreshAutoDismissAfterInteraction()
        }
    }

    @discardableResult
    func remove(_ panel: CaptureResultPanel) -> Bool {
        guard let index = panels.firstIndex(where: { $0 === panel }) else { return false }
        panels.remove(at: index)
        (panel as? QuickAccessWindow)?.historyPlacement = nil
        panel.page.select = nil
        panel.onCollapseRequested = nil
        panel.onResize = nil
        deferred.removeAll { $0.panel === panel }
        if panels.isEmpty {
            isCollapsed = false
            stopTracking()
        }
        reposition()
        return true
    }

    func beginCapture() -> Bool {
        captureDepth += 1
        let visible = panels.filter(\.isVisibleOrTransitioning)
        visible.forEach { $0.hideTemporarily() }
        return !visible.isEmpty
    }

    func endCapture() -> Bool {
        captureDepth -= 1
        guard captureDepth == 0 else { return false }
        let pending = deferred
        deferred.removeAll()
        for (panel, sourceFrame) in pending where panel.page.isVisible {
            panel.show(from: sourceFrame)
        }
        for panel in panels where panel.page.isVisible { panel.restoreIfHidden() }
        return true
    }

    private func reposition(
        adding newPanel: CaptureResultPanel? = nil,
        movingTo destination: NSScreen? = nil,
        keepingVisible preferredPanel: CaptureResultPanel? = nil
    ) {
        let screens = NSScreen.screens
        cachedDisplays = screens.map { CachedDisplay(id: $0.displayID, frame: $0.frame, screen: $0) }
        guard let fallback = NSScreen.main ?? screens.first else { return }
        let groups = Dictionary(grouping: panels) { panel in
            destination ?? screens.first { $0.displayID == panel.targetScreen.displayID } ?? fallback
        }
        pageIndices = pageIndices.filter { id, _ in groups.keys.contains { $0.displayID == id } }
        for (screen, group) in groups {
            let id = screen.displayID
            let pages = QuickAccessStackGeometry.layoutPages(
                cardSizes: group.map(\.expandedSize),
                position: settings.quickAccessPosition,
                visibleFrame: screen.visibleFrame
            )
            let pageCount = max(1, pages.count)
            let hasNewResult = group.contains { $0 === newPanel }
            var page = hasNewResult ? 0 : min(pageIndices[id] ?? 0, pageCount - 1)
            if let preferredPanel,
               let offset = group.firstIndex(where: { $0 === preferredPanel }),
               let owningPage = pages.firstIndex(where: { $0.indices.contains(offset) }) {
                page = owningPage
            }
            pageIndices[id] = page

            guard pages.indices.contains(page) else { continue }
            let activePage = pages[page]
            let shots = group[activePage.indices].compactMap { $0 as? QuickAccessWindow }
            let historyOwner = shots.first { $0 === foregroundScreenshot } ?? shots.last
            for (offset, panel) in group.enumerated() {
                panel.page.totalCardCount = group.count
                panel.page.isVisible = activePage.indices.contains(offset)
                if panel !== historyOwner || isCollapsed {
                    (panel as? QuickAccessWindow)?.historyPlacement = nil
                }
                guard panel.page.isVisible else {
                    panel.moveOffPage(on: screen)
                    continue
                }
                let index = offset - activePage.indices.lowerBound
                let resolvedFrame = activePage.frames[index]
                panel.page.count = index == 0 ? pageCount : 1
                panel.page.index = page
                panel.page.select = { [weak self] selected in
                    guard (0..<pageCount).contains(selected) else { return }
                    self?.pageIndices[id] = selected
                    self?.reposition()
                }
                if isCollapsed {
                    if panel.targetScreen !== screen {
                        panel.moveToDisplay(screen, frame: resolvedFrame)
                    }
                    panel.collapse(to: CaptureResultPanel.integralOriginFrame(QuickAccessStackGeometry.collapsedFrame(
                        position: settings.quickAccessPosition,
                        screenFrame: screen.frame,
                        visibleFrame: screen.visibleFrame,
                        windowSize: panel.cardSize.panelSize,
                        peekHeight: CaptureResultPanel.collapsedPeekHeight
                    )))
                } else if panel.targetScreen !== screen {
                    panel.moveToDisplay(screen, frame: resolvedFrame)
                } else {
                    panel.applyResolvedFrame(resolvedFrame, animated: panel !== newPanel && panel.isVisible && preferredPanel == nil)
                }
                if let historyOwner, panel === historyOwner, !isCollapsed {
                    historyOwner.historyPlacement = QuickAccessHistoryControls.placement(
                        for: historyOwner, frame: resolvedFrame, avoiding: activePage.frames
                    )
                }
                if captureDepth == 0 { panel.restoreIfHidden() }
            }
        }
    }

    private func observeDisplays() {
        let notifications = NotificationCenter.default
        displayChanges = notifications.publisher(for: .quickAccessPointerFollowingChanged, object: settings)
            .merge(with: notifications.publisher(for: NSApplication.didChangeScreenParametersNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reposition()
                    self?.refreshTracking()
                }
            }
    }

    private func refreshTracking() {
        cachedFollowsPointer = settings.quickAccessFollowsPointer
        lastPolledPointerLocation = nil
        let screens = NSScreen.screens
        cachedDisplays = screens.map { CachedDisplay(id: $0.displayID, frame: $0.frame, screen: $0) }
        // With one display left, keep tracking just long enough to bring back
        // cards whose display was disconnected.
        let needsReanchor = screens.count == 1
            && panels.contains { $0.targetScreen.displayID != screens[0].displayID }
        guard cachedFollowsPointer, !panels.isEmpty,
              screens.count > 1 || needsReanchor else {
            displayTimer?.invalidate()
            displayTimer = nil
            return
        }
        guard displayTimer == nil else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            let shouldRepeat = MainActor.assumeIsolated {
                guard let self else { return false }
                self.updateDisplay()
                return true
            }
            if !shouldRepeat {
                timer.invalidate()
            }
        }
        timer.tolerance = 0.05
        displayTimer = timer
    }

    private func stopTracking() {
        displayChanges = nil
        displayTimer?.invalidate()
        displayTimer = nil
        cachedDisplays.removeAll()
        lastPolledPointerLocation = nil
    }

    private func updateDisplay() {
        guard cachedFollowsPointer else { return }

        let pointer = pointerLocation()
        if let last = lastPolledPointerLocation,
           last == pointer,
           cachedDisplays.count > 1 {
            return
        }

        guard !isSelecting(),
              NSEvent.pressedMouseButtons == 0,
              panels.allSatisfy({ !$0.page.isVisible || $0.canFollowPointer }) else { return }

        lastPolledPointerLocation = pointer

        if cachedDisplays.isEmpty {
            let screens = NSScreen.screens
            cachedDisplays = screens.map { CachedDisplay(id: $0.displayID, frame: $0.frame, screen: $0) }
        }
        guard let target = cachedDisplays.first(where: { $0.frame.contains(pointer) }),
              panels.contains(where: { $0.targetScreen.displayID != target.id }) else { return }

        reposition(movingTo: target.screen)
        if cachedDisplays.count == 1 {
            refreshTracking()
        }
    }
}
