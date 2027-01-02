import AppKit
import Quartz
import SwiftUI

@MainActor
final class HistoryWindow: NSObject, NSWindowDelegate {
    private let window: HistoryPanel
    private let preview = HistoryPreview()

    init(coordinator: HistoryCoordinator) {
        let panel = HistoryPanel(
            contentRect: .zero, styleMask: [.borderless, .closable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        window = panel
        super.init()
        panel.delegate = self
        panel.history = coordinator
        panel.autorecalculatesKeyViewLoop = true
        panel.title = String(localized: "Screenshot History")
        panel.level = .floating
        panel.sharingType = .none
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .none
        coordinator.browserWindow = panel

        let content = NSHostingView(rootView: HistoryView(coordinator: coordinator) { [weak preview] urls in
            preview?.toggle(for: urls)
        })
        content.sizingOptions = []
        panel.contentView = content
    }

    var captureExclusions: [NSWindow] {
        [window, window.attachedSheet, preview.controlledPanel].compactMap { $0 }
    }

    func show(on screen: NSScreen?) {
        if !window.isVisible || screen != nil {
            let target = screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            resize(forCollection: window.history?.activeCollectionID != nil, on: target)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func resize(forCollection: Bool, on target: NSScreen? = nil) {
        preview.dismiss()
        guard let visible = (target ?? window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let center = target == nil && window.isVisible ? window.frame : visible
        let width = min(964, max(1, visible.width - 24))
        let height = min(forCollection ? 600 : 318, max(1, visible.height - 24))
        let x = min(max(visible.minX, center.midX - width / 2), visible.maxX - width)
        let y = min(max(visible.minY, center.midY - height / 2), visible.maxY - height)
        window.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height), display: true)
    }

    func windowWillClose(_ notification: Notification) {
        preview.dismiss()
        window.history?.windowDidClose()
    }

#if DEBUG
    var isVisibleForTesting: Bool { window.isVisible }
#endif
}

private final class HistoryPanel: NSPanel {
    weak var history: HistoryCoordinator?
    private var wheelSum: CGFloat = 0
    private var lastWheel: TimeInterval = 0

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, let history, history.activeCollectionID == nil,
           attachedSheet == nil, history.pendingFocus == nil,
           (78...boundsTop).contains(event.locationInWindow.y) {
            let x = event.scrollingDeltaX
            let y = event.scrollingDeltaY
            let delta = abs(x) > abs(y) ? x : y
            if event.timestamp - lastWheel > 0.25 || event.phase == .began || delta * wheelSum < 0 {
                wheelSum = 0
            }
            lastWheel = event.timestamp
            wheelSum += delta
            let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 70 : 1
            if abs(wheelSum) >= threshold {
                history.selection.move(by: wheelSum > 0 ? -1 : 1)
                wheelSum = 0
            }
            return
        }
        super.sendEvent(event)
    }

    private var boundsTop: CGFloat { max(78, frame.height - 60) }
}

// Quick Look takes the key window. A nonactivating panel can't then serve as
// the main window, so keep the preview owner in the application responder chain.
private final class HistoryPreview: NSResponder, QLPreviewPanelDataSource {
    private var previewURLs: [URL] = []

    var controlledPanel: QLPreviewPanel? {
        guard !previewURLs.isEmpty, let panel = QLPreviewPanel.shared(), panel.dataSource === self else { return nil }
        return panel
    }

    func toggle(for urls: [URL]) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, panel.dataSource === self {
            dismiss()
            return
        }
        if previewURLs.isEmpty {
            nextResponder = NSApp.nextResponder
            NSApp.nextResponder = self
            NotificationCenter.default.addObserver(
                self, selector: #selector(releasePreview(_:)), name: NSWindow.willCloseNotification, object: panel
            )
        }
        previewURLs = urls
        panel.makeKeyAndOrderFront(nil)
        panel.updateController()
        guard panel.dataSource === self else { return }
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
    }

    func dismiss() {
        guard !previewURLs.isEmpty else { return }
        let panel = controlledPanel
        releasePreview()
        if let panel {
            panel.orderOut(nil)
            panel.dataSource = nil
            panel.updateController()
        }
    }

    @objc private func releasePreview(_ notification: Notification? = nil) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        previewURLs.removeAll()
        if NSApp.nextResponder === self {
            NSApp.nextResponder = nextResponder
            nextResponder = nil
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { !previewURLs.isEmpty }
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // Older SDKs don't mark these callbacks main-actor, though AppKit calls them there.
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = nil }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let url: URL? = MainActor.assumeIsolated { previewURLs.indices.contains(index) ? previewURLs[index] : nil }
        return url as NSURL?
    }
}
