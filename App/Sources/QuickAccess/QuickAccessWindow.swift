// App/Sources/QuickAccess/QuickAccessWindow.swift
import AppKit
import Observation
import SwiftUI
import CaptureKit
import SharedKit

@MainActor
@Observable
final class QuickAccessPreferredFileState {
    private var file: SavedScreenshotFile?
    var url: URL? {
        get { file?.currentURL }
        set { file = SavedScreenshotFile(newValue) }
    }
    var isAutoSavePending: Bool
    var canShowInFinder: Bool = false
    var dragPreparationRequestCount: UInt64 = 0

    init(url: URL?, isAutoSavePending: Bool) {
        self.file = SavedScreenshotFile(url)
        self.isAutoSavePending = isAutoSavePending
    }
}

@MainActor
final class QuickAccessWindow: CaptureResultPanel, NSMenuDelegate {
    var onSaveAs: (() -> Void)?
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

    private func syncHistoryControls() {
        guard historyCount > 0, let historyPlacement, !isClosing else {
            accessoryPanel = nil
            return
        }
        let controls = accessoryPanel as? QuickAccessHistoryControls ?? QuickAccessHistoryControls(card: self)
        let target = historyPlacement.offsetBy(dx: frame.minX, dy: frame.minY)
        controls.setFrame(target, display: false)
        controls.update(card: self, count: historyCount, showsLatest: showsLatest)
        accessoryPanel = controls
    }

    override func beginClosing() -> UUID? {
        historyPlacement = nil
        onShowHistory = nil
        onBackToLatest = nil
        onDismissedUnused = nil
        return super.beginClosing()
    }

    let delivery = CaptureDelivery()
    private let preferredFileState: QuickAccessPreferredFileState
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

    var preferredFileURL: URL? {
        get { preferredFileState.url }
        set {
            preferredFileState.url = newValue
            syncShowInFinderAvailability()
        }
    }

    func finishAutoSave(url: URL?, failureReason: String?) {
        preferredFileState.isAutoSavePending = false
        guard !isClosing else { return }
        if let url {
            preferredFileURL = url
            delivery.finish(showSuccess: false)
            resumeAutoDismiss()
        } else {
            delivery.fail(failureReason)
            preferredFileState.dragPreparationRequestCount &+= 1
        }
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
        preferredFileURL: URL? = nil,
        isAutoSavePending: Bool = false,
        dragFileStore: QuickAccessDragFileStore = .shared
    ) {
        let resolvedCardSize = stackCardSize ?? settings.quickAccessCardSize
        self.targetLanguageDisplay = Self.targetLanguageDisplay(settings: settings)
        self.preferredFileState = QuickAccessPreferredFileState(
            url: preferredFileURL,
            isAutoSavePending: isAutoSavePending
        )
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
            preferredFileState: preferredFileState,
            preferredFileURLProvider: { [preferredFileState] in preferredFileState.url },
            isAutoSavePendingProvider: { [preferredFileState] in preferredFileState.isAutoSavePending },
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
