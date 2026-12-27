// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import Observation
import SwiftUI
import CaptureKit
import SharedKit

@MainActor
@Observable
final class QuickAccessPreferredFileState {
    struct TemporaryDragFile {
        enum State { case ready, dragging, closing, dropped }

        let id = UUID()
        var url: URL?
        var state = State.ready
    }

    var file: SavedScreenshotFile?
    var canShowInFinder: Bool = false
    @ObservationIgnored var preparedPNG: Data?
    // AppKit can keep the drag source alive after the hosting view disappears.
    @ObservationIgnored var temporaryDragFile: TemporaryDragFile?
    let initialOutput: QuickAccessInitialOutput
    private let owner = UUID()

    init(file: SavedScreenshotFile?, initialOutput: QuickAccessInitialOutput = QuickAccessInitialOutput()) {
        self.file = file
        self.initialOutput = initialOutput
    }

    func requestPNG() -> @Sendable () async -> QuickAccessPNGSource {
        let receive = initialOutput.subscribe(owner: owner)
        let prepared = preparedPNG
        // The store can finish a cancelled drag after the URL waiter has gone away.
        let dragID = temporaryDragFile?.id
        return {
            let output = await receive?()
            return QuickAccessPNGSource(prepared: output?.png ?? prepared, privateDragID: dragID)
        }
    }

    func waitForDrag(matching output: ScreenshotOutputOptions) async -> QuickAccessInitialOutput.Output? {
        guard let receive = initialOutput.subscribe(owner: owner, drag: output) else {
            return .init(png: preparedPNG)
        }
        return await receive()
    }

    func close() {
        preparedPNG = nil
        initialOutput.cancel(owner: owner)
    }
}

@MainActor
final class QuickAccessWindow: CaptureResultPanel, NSMenuDelegate {
    var onSaveAs: (() -> Void)?
    var onRetrySaveAs: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onOCR: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onPin: (() -> Void)?
    var onPreview: (() -> Void)?
    var canShowInFinder: () -> Bool = { true } {
        didSet { syncShowInFinderAvailability() }
    }
    var onShowInFinder: (() -> Void)? {
        didSet { syncShowInFinderAvailability() }
    }
    var onDismissedUnused: (() -> Void)?
    var historyID: UUID?
    var onShowHistory: (() -> Void)?
    var onBackToLatest: (() -> Void)?
    private var historyCount = 0
    private var showsLatest = true
    var historyPlacement: NSRect? {
        didSet { if historyPlacement != oldValue { syncHistoryControls() } }
    }

    func updateHistory(count: Int, showsLatest: Bool) {
        guard count != historyCount || showsLatest != self.showsLatest else { return }
        historyCount = count
        self.showsLatest = showsLatest
        syncHistoryControls()
    }

    override var accessoryFrame: NSRect? {
        historyPlacement?.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    private func syncHistoryControls() {
        guard historyCount > 0, let accessoryFrame, !isClosing else {
            accessoryPanel = nil
            return
        }
        let controls = accessoryPanel as? QuickAccessHistoryControls ?? QuickAccessHistoryControls(card: self)
        controls.setFrame(accessoryFrame, display: false)
        controls.update(card: self, count: historyCount, showsLatest: showsLatest)
        accessoryPanel = controls
    }

    override func beginClosing() -> UUID? {
        historyPlacement = nil
        preferredFileState.close()
        onSaveAs = nil
        onRetrySaveAs = nil
        onShowHistory = nil
        onBackToLatest = nil
        onDismissedUnused = nil
        return super.beginClosing()
    }

    let delivery = CaptureDelivery()
    let preferredFileState: QuickAccessPreferredFileState
    private let targetLanguageDisplay: String?

    var isHistoryOpen = false {
        didSet {
            guard isHistoryOpen != oldValue else { return }
            if isHistoryOpen {
                stopAutoDismissTimer()
            } else if isVisible {
                refreshAutoDismissAfterInteraction()
            }
        }
    }

    override var isAutoDismissHeld: Bool {
        super.isAutoDismissHeld || isHistoryOpen || isProtectedFromEviction
    }

    override var canDismissBySwipe: Bool {
        !isProtectedFromEviction
    }

    var isProtectedFromEviction: Bool {
        delivery.isBusy || delivery.failed != nil
    }

    func requestClose() {
        guard !isClosing, !delivery.isBusy else { return }
        onClose?()
    }

    func requestAnnotate() {
        guard !isClosing, !delivery.isBusy else { return }
        onAnnotate?()
    }

    override func performClose(_ sender: Any?) {
        requestClose()
    }

    var preferredFileURL: URL? { savedFile?.currentURL }

    var preparedPNG: Data? {
        get { preferredFileState.preparedPNG }
        set { preferredFileState.preparedPNG = newValue }
    }

    var savedFile: SavedScreenshotFile? {
        get { preferredFileState.file }
        set {
            preferredFileState.file = newValue
            syncShowInFinderAvailability()
        }
    }

    func acceptSavedFile(_ file: SavedScreenshotFile, confirmation: ScreenshotSavePanel.Confirmation? = nil) -> Bool {
        guard !isClosing else { return false }
        let destination = file.currentURL
        if destination != nil {
            let previous = savedFile
            savedFile = file
            // Updating the observed file can run callbacks before delivery commits.
            if file.currentURL != nil { return true }
            savedFile = previous?.currentURL == nil ? nil : previous
        }
        delivery.fail(String(localized: "Failed to save screenshot"), screenshot: confirmation)
        return false
    }

    func finishAutoSave(file: SavedScreenshotFile?, failureReason: String?) {
        guard !isClosing else { return }
        guard let file else {
            delivery.fail(failureReason)
            return
        }
        guard acceptSavedFile(file) else { return }
        delivery.finish(showSuccess: false)
        resumeAutoDismiss()
    }

    /// Preserve the full frame, including subtitles. Crop only extreme aspect
    /// ratios that would otherwise produce an unreadable strip.
    nonisolated static func makeThumbnail(
        from image: CGImage,
        displayScale: CGFloat,
        cardSize: QuickAccessCardSize = .default,
        interpolationQuality: CGInterpolationQuality = .high
    ) -> CGImage {
        let clampedScale = max(2, displayScale)
        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        guard imageWidth > 0, imageHeight > 0 else { return image }

        let media = cardSize.thumbnailSize
        let fit = min(media.width / imageWidth, media.height / imageHeight)
        let thumbnail: CGImage
        if min(imageWidth, imageHeight) * fit < 32 {
            let width = min(imageWidth, imageHeight * media.width / media.height)
            let height = min(imageHeight, imageWidth * media.height / media.width)
            thumbnail = image.cropping(to: CGRect(
                x: (imageWidth - width) / 2, y: (imageHeight - height) / 2, width: width, height: height
            )) ?? image
        } else {
            thumbnail = image
        }

        let maxWidth = Int(media.width * clampedScale)
        let maxHeight = Int(media.height * clampedScale)
        return ImageUtilities.scaled(
            thumbnail,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            interpolationQuality: interpolationQuality
        ) ?? thumbnail
    }

    init(
        result: CaptureResult,
        settings: AppSettings,
        stackCardSize: QuickAccessCardSize? = nil,
        screen: NSScreen?,
        precomputedThumbnail: CGImage? = nil,
        savedFile: SavedScreenshotFile? = nil,
        isAutoSavePending: Bool = false,
        exportID: UUID = UUID(),
        dragFileStore: QuickAccessDragFileStore = .shared,
        initialOutput: QuickAccessInitialOutput = QuickAccessInitialOutput()
    ) {
        let resolvedCardSize = stackCardSize ?? settings.quickAccessCardSize
        self.targetLanguageDisplay = Self.targetLanguageDisplay(settings: settings)
        self.preferredFileState = QuickAccessPreferredFileState(file: savedFile, initialOutput: initialOutput)
        super.init(settings: settings, screen: screen, allowsAutoDismiss: true, cardSize: resolvedCardSize)
        let displayScale = max(2, targetScreen.backingScaleFactor)
        let thumbnail = precomputedThumbnail ?? Self.makeThumbnail(
            from: result.image,
            displayScale: displayScale,
            cardSize: resolvedCardSize,
            interpolationQuality: .low
        )
        let nsImage = NSImage(cgImage: thumbnail, size: NSSize(
            width: thumbnail.width,
            height: thumbnail.height
        ))

        let dimensions = "\(result.image.width) × \(result.image.height) px"

        let view = QuickAccessView(
            cardSize: resolvedCardSize,
            thumbnail: nsImage,
            captureImage: result.image,
            pixelScale: result.pixelScale,
            dimensions: dimensions,
            capturedAt: result.timestamp,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            targetLanguageDisplay: targetLanguageDisplay,
            onCopy:      { [weak self] in self?.onCopy?() },
            onSave:      { [weak self] in self?.onSave?() },
            onSaveAs:    { [weak self] in self?.onSaveAs?() },
            onRetrySaveAs: { [weak self] in self?.onRetrySaveAs?() },
            onAnnotate:  { [weak self] in self?.requestAnnotate() },
            onOCR:       { [weak self] in self?.onOCR?() },
            onTranslate: { [weak self] in self?.onTranslate?() },
            onPin:       { [weak self] in self?.onPin?() },
            onPreview:   { [weak self] in self?.onPreview?() },
            onShowInFinder: { [weak self] in self?.onShowInFinder?() },
            onDragStarted: { [weak self] in self?.hideDuringExternalDrag() },
            onDragEnded:   { [weak self] dropped in self?.finishExternalDrag(dropped: dropped) },
            onHoverChanged: { [weak self] hovering in self?.hoverChanged(hovering) },
            onClose:     { [weak self] in self?.requestClose() },
            dragFileStore: dragFileStore,
            exportID: exportID,
            preferredFileState: preferredFileState,
            delivery: delivery,
            page: page,
            onFailureDismissed: { [weak self] in self?.resumeAutoDismiss() }
        )

        if isAutoSavePending {
            delivery.begin(.save)
            suspendAutoDismiss()
        }
        host(view)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        contentView?.menu = menu
        rebuildContextMenu()
    }

    private func syncShowInFinderAvailability() {
        preferredFileState.canShowInFinder = onShowInFinder != nil && canShowInFinder()
        rebuildContextMenu()
    }

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        let canReveal = onShowInFinder != nil && canShowInFinder()
        preferredFileState.canShowInFinder = canReveal
        let sections = QuickAccessMenuAction.contextMenuSections(
            canShowInFinder: canReveal
        )

        let actionsEnabled = !delivery.isBusy

        menu.removeAllItems()
        for (sectionIndex, section) in sections.enumerated() {
            if sectionIndex > 0 {
                menu.addItem(.separator())
            }
            for action in section {
                let item = NSMenuItem(
                    title: action.title(targetLanguageDisplay: targetLanguageDisplay, includeTargetLanguage: false),
                    action: selector(for: action),
                    keyEquivalent: action.keyEquivalent
                )
                item.keyEquivalentModifierMask = action.nsModifiers
                item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
                item.target = self
                item.isEnabled = actionsEnabled
                menu.addItem(item)
            }
        }
    }

    private func selector(for action: QuickAccessMenuAction) -> Selector {
        switch action {
        case .copy: #selector(menuCopy)
        case .save: #selector(menuSave)
        case .saveAs: #selector(menuSaveAs)
        case .annotate: #selector(menuAnnotate)
        case .ocr: #selector(menuOCR)
        case .translate: #selector(menuTranslate)
        case .pin: #selector(menuPin)
        case .showInFinder: #selector(menuShowInFinder)
        case .close: #selector(menuClose)
        }
    }

    @objc private func menuCopy() {
        guard !delivery.isBusy else { return }
        onCopy?()
    }
    @objc private func menuSave() {
        guard !delivery.isBusy else { return }
        onSave?()
    }
    @objc private func menuSaveAs() {
        guard !delivery.isBusy else { return }
        onSaveAs?()
    }
    @objc private func menuAnnotate() { requestAnnotate() }
    @objc private func menuOCR() {
        guard !delivery.isBusy else { return }
        onOCR?()
    }
    @objc private func menuTranslate() {
        guard !delivery.isBusy else { return }
        onTranslate?()
    }
    @objc private func menuPin() {
        guard !delivery.isBusy else { return }
        onPin?()
    }
    @objc private func menuShowInFinder() {
        guard !delivery.isBusy else { return }
        onShowInFinder?()
    }
    @objc private func menuClose() { requestClose() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildContextMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
        stopAutoDismissTimer()
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
        refreshAutoDismissAfterInteraction()
    }

    private static func targetLanguageDisplay(settings: AppSettings) -> String? {
        let target = settings.translationTargetLanguage
        return Locale.current.localizedString(forIdentifier: target) ?? target
    }
}
