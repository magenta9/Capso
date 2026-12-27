import AppKit
import CaptureKit
import SharedKit

extension CaptureCoordinator {
    var hasScreenshotHistory: Bool { !screenshotHistory.entries.isEmpty }
    var canReopenQuickAccess: Bool { screenshotHistory.lastClosedID != nil }

    func reopenQuickAccess() {
        guard let id = screenshotHistory.lastClosedID else { return }
        restoreScreenshot(id)
    }

    func showScreenshotHistory(from card: QuickAccessWindow? = nil) {
        guard let screen = card?.targetScreen ?? NSScreen.screens.first(where: {
            $0.frame.contains(NSEvent.mouseLocation)
        }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        prepareScreenshotHistory(on: screen, from: card)?.show(on: screen)
    }

    func prepareScreenshotHistory(on screen: NSScreen, from card: QuickAccessWindow? = nil) -> ScreenshotHistoryPanel? {
        // Recording setup handles Escape before a history panel can dismiss itself.
        guard hasScreenshotHistory, !isCaptureSelectionActive, !previewStack.isHidingForCapture,
              overlaySessionArbiter?.activeKind != .recordingPreFlight else { return nil }
        if let panel = previewStack.historyPanel { return panel }

        let panel = ScreenshotHistoryPanel(
            items: screenshotHistory.entries.map(\.item),
            selectedID: card?.historyID ?? screenshotHistory.lastClosedID ?? screenshotHistory.entries.first?.id,
            onRestore: { [weak self] id in self?.restoreScreenshot(id) },
            onAnnotate: { [weak self] id in self?.annotateScreenshot(id, on: screen) },
            onClear: { [weak self] in self?.clearScreenshotHistory() },
            onClose: { [weak previewStack] in previewStack?.historyPanel = nil }
        )
        previewStack.historyPanel = panel
        return panel
    }

    func clearScreenshotHistory() {
        previewStack.historyPanel?.close()
        screenshotHistory.clear()
        refreshHistoryControls()
    }

    func restoreScreenshot(_ id: UUID) {
        guard let entry = screenshotHistory[id] else { return }
        screenshotHistory.markReopened(id)
        if let existing = quickAccessWindows.first(where: { $0.historyID == id }) {
            previewStack.reveal(existing)
        } else {
            presentQuickAccess(entry)
        }
    }

    func annotateScreenshot(_ id: UUID, on screen: NSScreen?) {
        guard let entry = screenshotHistory[id] else { return }
        if let card = quickAccessWindows.first(where: { $0.historyID == id }) {
            guard !card.isProtectedFromEviction else {
                previewStack.reveal(card)
                return
            }
            card.requestAnnotate()
        } else {
            openHistoryEditor(entry.result, id: entry.id, exportID: entry.exportID, on: screen)
        }
    }

    func historyEditing(for result: CaptureResult, id: UUID) -> ScreenshotHistoryEditing {
        let entry = screenshotHistory[id]
        let exportID = entry?.exportID
        let generation = screenshotHistory.generation
        return ScreenshotHistoryEditing(
            original: entry.map { AnnotationEditorOutput(image: $0.result.image, edits: $0.edits) }
        ) { [weak self] output, destination in
            guard let self else { return }
            let current = self.screenshotHistory[id]
            let matchesOriginal = self.screenshotHistory.generation == generation && current?.exportID == exportID
            if case .delivered = destination, !matchesOriginal { return }
            let savedFile: SavedScreenshotFile? = switch destination {
            case .delivered(let file): file
            case .quickAccess: nil
            }
            if matchesOriginal, savedFile == nil, var current, current.result.image === output.image {
                current.edits = output.edits
                self.screenshotHistory.record(current)
                self.refreshHistoryControls()
                if case .quickAccess = destination { self.restoreScreenshot(id) }
                return
            }
            let updated = Self.replacingImage(result, with: output.image)
            let revision = ScreenshotHistory.Entry(
                id: matchesOriginal ? id : UUID(), result: updated,
                thumbnail: Self.historyThumbnail(for: updated),
                savedFile: savedFile,
                pasteboard: current?.pasteboard ?? self.capturePasteboard,
                dragFileStore: current?.dragFileStore ?? .shared,
                exportID: UUID(), edits: output.edits
            )
            // A cleared or evicted entry stays gone. An explicit Done still
            // delivers the work to its own temporary card.
            guard matchesOriginal else {
                self.presentQuickAccess(revision)
                return
            }
            self.screenshotHistory.record(revision)
            // A preview can be reopened independently while its editor is up.
            // Never let an old card overwrite this revision on a late save.
            if let oldCard = self.quickAccessWindows.first(where: { $0.historyID == id }) {
                if oldCard.isProtectedFromEviction {
                    oldCard.historyID = nil
                } else {
                    self.dismissQuickAccessWindow(oldCard)
                }
            }
            self.refreshHistoryControls()
            if case .quickAccess = destination {
                self.screenshotHistory.markReopened(id)
                self.presentQuickAccess(revision)
            }
        }
    }

    @discardableResult
    func rememberScreenshot(
        _ result: CaptureResult, id: UUID = UUID(), savedFile: SavedScreenshotFile? = nil,
        pasteboard: NSPasteboard? = nil, thumbnail: CGImage? = nil,
        dragFileStore: QuickAccessDragFileStore = .shared,
        exportID: UUID? = nil,
        generation: UInt64? = nil
    ) -> ScreenshotHistory.Entry {
        let entry = ScreenshotHistory.Entry(
            id: id, result: result,
            thumbnail: thumbnail ?? Self.historyThumbnail(for: result),
            savedFile: savedFile, pasteboard: pasteboard ?? capturePasteboard,
            dragFileStore: dragFileStore, exportID: exportID
        )
        guard generation == nil || generation == screenshotHistory.generation else { return entry }
        screenshotHistory.record(entry)
        refreshHistoryControls()
        return entry
    }

    func bindHistory(to window: QuickAccessWindow, id: UUID, exportID: UUID) {
        window.historyID = id
        window.onShowHistory = { [weak self, weak window] in
            guard let window, !window.isClosing else { return }
            self?.showScreenshotHistory(from: window)
        }
        window.onBackToLatest = { [weak self] in
            guard let self, let latest = self.screenshotHistory.entries.first else { return }
            self.restoreScreenshot(latest.id)
        }
        window.onDismissedUnused = { [weak self] in
            guard let self, let current = self.screenshotHistory[id], current.exportID == exportID else { return }
            self.screenshotHistory.markClosed(id)
        }
    }

    func refreshHistoryControls() {
        let entries = screenshotHistory.entries
        previewStack.historyPanel?.updateItems(entries.map(\.item))
        for window in quickAccessWindows {
            window.updateHistory(count: entries.count, showsLatest: window.historyID == entries.first?.id)
        }
    }

    nonisolated static func historyThumbnail(for result: CaptureResult, displayScale: CGFloat = 2) -> CGImage {
        let image = result.image
        // Long pages are easiest to identify by their header. A regular
        // Quick Access preview retains its own fit and extreme-aspect crop.
        if result.mode == .scrolling, image.height > image.width,
           let header = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.width)) {
            return QuickAccessWindow.makeThumbnail(from: header, displayScale: displayScale)
        }
        return QuickAccessWindow.makeThumbnail(from: image, displayScale: displayScale)
    }
}

private extension ScreenshotHistory.Entry {
    var item: ScreenshotHistoryItem {
        let title = [result.windowName, result.appName].compactMap { $0 }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return ScreenshotHistoryItem(
            id: id, mode: result.mode, title: title ?? result.mode.historyLabel,
            timestamp: result.timestamp, thumbnail: thumbnail,
            pixelSize: CGSize(width: result.image.width, height: result.image.height),
            isAnnotated: edits?.hasAnnotations == true
        )
    }
}
