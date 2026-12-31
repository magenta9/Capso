// App/Sources/Capture/CaptureCoordinator.swift
import AgentKit
import AppKit
import Combine
import CoreImage
import Observation
import UserNotifications
import AnnotationKit
import HistoryKit
import CaptureKit
import ExportKit
import OCRKit
import SharedKit
import ShareKit

@MainActor
protocol ScrollingCapture: AnyObject, Sendable {
    nonisolated var currentMergedImage: CGImage? { get }
    func start(
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
        onComplete: @escaping @Sendable (CGImage?) -> Void
    )
    func stop()
}

extension ScrollCaptureController: ScrollingCapture {}

@MainActor
@Observable
final class CaptureCoordinator {
    private let settings: AppSettings
    private let networkPolicy: NetworkPolicy
    private let capturePasteboard: NSPasteboard
    private let pointerLocation: () -> NSPoint
    private(set) var overlayWindows: [CaptureOverlayWindow] = []
    @ObservationIgnored var captureDisplay = CaptureCoordinator.syncCaptureDisplay
    @ObservationIgnored var captureLiveArea = ScreenCaptureManager.captureArea
    @ObservationIgnored var savePanelPresentation = SavePanelPresentation.live
    private var pendingWindowToggle: Task<Void, Never>?
    private var isSelectionFlowStarting = false
    private var pendingSelectionWorkItem: DispatchWorkItem?
    /// Oldest to newest, including hidden pages on each display.
    private var quickAccessWindows: [QuickAccessWindow] = []
    private var quickAccessPages: [CGDirectDisplayID: Int] = [:]
    private var previewHideDepth = 0
    private var hiddenAuxiliaryPreviews: [NSWindow] = []
    /// The cards were swiped down out of the way.
    private var isQuickAccessCollapsed = false
    @ObservationIgnored private var quickAccessDisplayTimer: Timer?
    @ObservationIgnored private var quickAccessDisplayChanges: AnyCancellable?
    private var lastClosedCard: (id: UUID, revision: Int, restore: () -> Void)?
    /// Bound the number of idle full-resolution screenshots retained per display.
    private let maxQuickAccessStackSize = 5
    private var quickAccessPreview: (id: UUID, window: QuickAccessPreviewWindow)?
    private(set) var annotationWindow: AnnotationEditorWindow?
    private var inlineAnnotationWindow: InlineAnnotationEditorWindow?
    private(set) var allInOneToolbarWindow: CaptureAllInOneToolbarWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    /// Opaque freeze-screen windows (one per display) that replace the live desktop
    private var freezeWindows: [NSWindow] = []
    @ObservationIgnored private(set) weak var activeSnapSession: SelectionSnapSession?
    @ObservationIgnored var makeScrollCapture: (ScrollCaptureConfig) -> any ScrollingCapture = ScrollCaptureController.init
    private var scrollCaptureController: (any ScrollingCapture)?
    private(set) var scrollCaptureOverlay: ScrollCaptureOverlay?
    @ObservationIgnored lazy var subtitleCapture = SubtitleCaptureCoordinator(owner: self, settings: settings)
    private var selfTimerHUD: SelfTimerHUD?
    private var toastWindow: ToastWindow?

    var isCaptureSelectionActive: Bool {
        isSelectionFlowStarting
            || !overlayWindows.isEmpty
            || allInOneToolbarWindow != nil
            || selfTimerHUD != nil
            || scrollCaptureOverlay != nil
            || scrollCaptureController != nil
            || subtitleCapture.isCapturingScreen
    }

    var blocksAgentCapture: Bool {
        isCaptureSelectionActive
    }

    var lastCaptureResult: CaptureResult?
    var ocrCoordinator: OCRCoordinator?
    var translationCoordinator: TranslationCoordinator?
    var recordingCoordinator: RecordingCoordinator?
    var historyCoordinator: HistoryCoordinator? {
        didSet {
            oldValue?.onReopenScreenshot = nil
            oldValue?.onImageReplaced = nil
            historyCoordinator?.onReopenScreenshot = { [weak self] result, id, revision in
                self?.showQuickAccess(for: result, entryID: id, autoUpload: false, historyRevision: revision)
            }
            historyCoordinator?.onImageReplaced = { [weak self] id in self?.discardOriginalImage(for: id) }
        }
    }
    var shareCoordinator: ShareCoordinator?

    private struct CaptureRequest {
        var action: PostCaptureAction = .default
        var source: SourceApplication?
    }

    private var selectionRequest = CaptureRequest()
    var pendingAction: PostCaptureAction { selectionRequest.action }

    private struct SourceApplication: Sendable {
        let name: String?
        let bundleIdentifier: String?
    }

    /// User's answer to the "Overwrite Original" / "Save as New Copy" prompt
    /// shown when saving a file opened from disk (see `handleOpenedFileSave`).
    enum OpenedImageSaveChoice {
        case overwrite
        case saveAsCopy
        case cancel
    }

    enum PostCaptureAction {
        case `default`    // Use Settings (Show Preview / Copy / Auto Save)
        case clipboard    // Copy to clipboard only, no preview
        case annotate     // Open the full annotation editor directly
        case inlineAnnotate // Open the All-in-One inline annotation editor
        case ocr          // Open visual OCR directly
        case pin          // Pin selected capture to screen
        case save         // Save to file only, no preview
        case share        // Upload to cloud, skip Quick Access, save to history

        var playsShutterSound: Bool {
            switch self {
            case .annotate, .inlineAnnotate:
                false
            case .default, .clipboard, .ocr, .pin, .save, .share:
                true
            }
        }

        var savesOriginalCaptureToHistory: Bool {
            switch self {
            case .annotate, .inlineAnnotate, .pin:
                false
            case .default, .clipboard, .ocr, .save, .share:
                true
            }
        }

        /// The action a finished capture runs. With "Open Editor After
        /// Capture" on, a regular capture opens the editor instead of the
        /// usual flow, exactly like Capture Area & Annotate: no Quick Access,
        /// auto-copy, auto-save or auto-upload of the raw image, so nothing
        /// the user redacts leaks out first and the editor's Save never
        /// overwrites an auto-saved original. Captures started by another app
        /// through a `capso://` URL keep the usual flow, so they never take
        /// focus with an editor.
        static func resolved(
            _ pending: PostCaptureAction,
            opensEditorAfterCapture: Bool,
            isAutomated: Bool
        ) -> PostCaptureAction {
            guard pending == .default, opensEditorAfterCapture, !isAutomated else { return pending }
            return .annotate
        }
    }

    init(
        settings: AppSettings,
        networkPolicy: NetworkPolicy = .process,
        capturePasteboard: NSPasteboard = .general,
        pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }
    ) {
        self.settings = settings
        self.networkPolicy = networkPolicy
        self.capturePasteboard = capturePasteboard
        self.pointerLocation = pointerLocation
    }

    /// Take the selected action before any asynchronous capture can yield to the next shortcut.
    private func takeSelectionRequest() -> CaptureRequest {
        defer { selectionRequest = CaptureRequest() }
        return selectionRequest
    }

    private func cancelSelection() {
        selectionRequest = CaptureRequest()
        dismissOverlay()
    }

    private func currentSourceApplication() -> SourceApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleIdentifier = app.bundleIdentifier
        guard !(name?.isEmpty ?? true) || bundleIdentifier != nil else { return nil }
        return SourceApplication(name: name, bundleIdentifier: bundleIdentifier)
    }

    private func captureResult(_ result: CaptureResult, source: SourceApplication?) -> CaptureResult {
        guard let source,
              result.appName == nil || result.appBundleIdentifier == nil else {
            return result
        }

        return CaptureResult(
            image: result.image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName ?? source.name,
            appBundleIdentifier: result.appBundleIdentifier ?? source.bundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID,
            pixelScale: result.pixelScale, longCaptureSource: result.longCaptureSource
        )
    }

    private func timestampedResultIfNeeded(_ result: CaptureResult) -> CaptureResult {
        let options = settings.screenshotTimestampOptions
        guard options.isEnabled,
              let image = ScreenshotTimestampRenderer.render(
                image: result.image,
                date: result.timestamp,
                options: options
              ) else {
            return result
        }

        return result.replacingImage(image)
    }

    private func beautifiedResultIfNeeded(_ result: CaptureResult, action: PostCaptureAction) -> CaptureResult {
        // Editors start from the plain capture so Beautify stays adjustable there.
        guard settings.autoBeautifyScreenshots,
              ![.pin, .ocr, .annotate, .inlineAnnotate].contains(action) else { return result }
        var style = BeautifySettings.saved(settings: settings)
        style.isEnabled = true
        guard let image = BeautifyRenderer.render(image: result.image, settings: style) else { return result }

        return result.replacingImage(image)
    }

    func captureArea() {
        startAreaCapture(action: .default)
    }

    func captureAreaToClipboard() {
        startAreaCapture(action: .clipboard)
    }

    func captureAreaAndAnnotate() {
        startAreaCapture(action: .annotate)
    }

    func captureAreaAndPin() {
        startAreaCapture(action: .pin)
    }

    func pinFromClipboard(pasteboard: NSPasteboard = .general) {
        let screen = NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        } ?? NSScreen.main

        switch ClipboardPinContentReader.render(
            from: pasteboard,
            visibleFrame: screen?.visibleFrame
        ) {
        case let .image(image):
            pinRenderedImage(
                image,
                anchor: screen?.frame,
                sourceAppName: String(localized: "Clipboard"),
                activatesApp: false
            )
        case .tooLarge:
            showToast(
                String(localized: "Clipboard content is too large to pin"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        case .unsupported:
            showToast(
                String(localized: "No supported content found on clipboard"),
                icon: "doc.on.clipboard",
                iconColor: .systemYellow
            )
        }
    }

    func editClipboardImage() {
        guard let image = ClipboardImageReader.image() else {
            showToast(
                String(localized: "No image found on clipboard"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
            return
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: String(localized: "Clipboard"),
            displayID: screen?.displayID ?? CGMainDisplayID(),
            pixelScale: 1
        )
        openAnnotationEditor(result, anchorScreen: screen, isCapture: false)
    }

    /// Test seam — injected by tests so no real NSOpenPanel appears.
    var openPanelURLsProvider: (() -> [URL])?

    var revealInFinder: (URL) -> Void = { url in
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @discardableResult
    func openImageFiles(_ urls: [URL]) -> Bool {
        let candidates = urls.filter(ImageFileReader.isSupported)
        guard let (url, image) = candidates.lazy
            .compactMap({ candidateURL in ImageFileReader.image(at: candidateURL).map { (candidateURL, $0) } })
            .first
        else {
            if !urls.isEmpty {
                showToast(
                    String(localized: "Couldn't open image"),
                    icon: "photo.on.rectangle.angled",
                    iconColor: .systemYellow
                )
            }
            return false
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: url.deletingPathExtension().lastPathComponent,
            displayID: screen?.displayID ?? CGMainDisplayID(),
            pixelScale: ImagePixelScale.ofImageFile(at: url)
        )

        if candidates.count > 1 {
            showToast(
                String(localized: "Opened 1 of \(candidates.count) images"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
        }

        openAnnotationEditor(result, anchorScreen: screen, openedFileURL: url, isCapture: false)
        return true
    }

    func openImageFilesWithPanel() {
        if let openPanelURLsProvider {
            let urls = openPanelURLsProvider()
            if !urls.isEmpty { openImageFiles(urls) }
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImageFileReader.supportedContentTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // Presented on a later turn (it can be invoked from a menu action);
        // prepareForModalSession activates this LSUIElement app first.
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.openImageFiles(urls)
        }
    }

    /// Test seam — injected by tests so no real NSAlert appears.
    var saveChoicePrompt: ((URL) -> OpenedImageSaveChoice)?

    /// Save handler for a file opened from disk (vs. a fresh capture).
    /// Returns `false` when the user cancels (window should stay open).
    @discardableResult
    func handleOpenedFileSave(
        _ rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date
    ) -> Bool {
        switch settings.openedImageSaveBehavior {
        case .overwrite:
            return overwriteOriginalFile(rendered, at: originalURL)
        case .copy:
            saveRenderedImage(
                rendered,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                pixelScale: ImagePixelScale.ofImageFile(at: originalURL)
            )
            return true
        case .ask:
            let choice = saveChoicePrompt?(originalURL) ?? promptSaveChoice(for: originalURL)
            switch choice {
            case .overwrite:
                return overwriteOriginalFile(rendered, at: originalURL)
            case .saveAsCopy:
                saveRenderedImage(
                    rendered,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: ImagePixelScale.ofImageFile(at: originalURL)
                )
                return true
            case .cancel:
                return false
            }
        }
    }

    private func promptSaveChoice(for url: URL) -> OpenedImageSaveChoice {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Save changes to \"\(url.lastPathComponent)\"?")
        alert.informativeText = String(localized: "You can overwrite the original file or save your annotations as a new file.")
        alert.addButton(withTitle: String(localized: "Save as New Copy"))
        alert.addButton(withTitle: String(localized: "Overwrite Original"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .saveAsCopy
        case .alertSecondButtonReturn:
            return .overwrite
        default:
            return .cancel
        }
    }

    @discardableResult
    private func overwriteOriginalFile(_ rendered: CGImage, at url: URL) -> Bool {
        guard let data = ImageFileWriter.data(from: rendered, matchingFormatOf: url) else {
            showToast(
                String(localized: "Couldn't overwrite file"),
                icon: "exclamationmark.triangle",
                iconColor: .systemRed
            )
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            showToast(
                String(localized: "Couldn't overwrite file"),
                icon: "exclamationmark.triangle",
                iconColor: .systemRed
            )
            return false
        }
    }

    func captureAreaAndShare() {
        logDiagnostic("Capture and Share shortcut invoked")
        guard !networkPolicy.isOffline else {
            logDiagnostic("Cloud Share shortcut blocked: Offline Mode enabled")
            showToast(
                String(localized: "Cloud Share is disabled in Offline Mode"),
                icon: "wifi.slash",
                iconColor: .systemOrange
            )
            return
        }
        // Gate: Cloud Share not configured → ask AppDelegate (via notification) to
        // open Preferences → Cloud Share tab. We avoid `NSApp.delegate as? AppDelegate`
        // because the cast fails under SwiftUI's @NSApplicationDelegateAdaptor proxying.
        guard shareCoordinator != nil else {
            logDiagnostic("Cloud Share shortcut blocked: coordinator not configured")
            NotificationCenter.default.post(
                name: .openScreenshotSettings,
                object: PreferencesTab.cloudShare
            )
            return
        }

        // Upload requests are serialized by ShareCoordinator, so a capture made
        // during another upload waits in FIFO order instead of being dropped.
        startAreaCapture(action: .share)
    }

    func captureAllInOne(launchedWith modifiers: NSEvent.ModifierFlags = []) {
        guard !isCaptureSelectionActive, recordingCoordinator?.isPreparingRecording != true else { return }
        isSelectionFlowStarting = true
        selectionRequest = CaptureRequest(source: currentSourceApplication())
        let launch = SelectionDragModifiers(launchedWith: modifiers)
        scheduleSelectionStart { [weak self] in
            self?.showFrozenAllInOneOverlay(launch: launch)
        }
    }

    private func startAreaCapture(action: PostCaptureAction) {
        guard !isCaptureSelectionActive else { return }
        selectionRequest = CaptureRequest(action: action, source: currentSourceApplication())
        isSelectionFlowStarting = true
        // Always freeze the screen first, then show the selection overlay on top
        // of the frozen backdrop. Freezing captures the current frame (including
        // any open dropdowns/popovers/menus) BEFORE the overlay takes key-window
        // status and dismisses that transient UI. See showFrozenOverlay().
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay()
        }
    }

    private func scheduleSelectionStart(_ action: @escaping () -> Void) {
        pendingSelectionWorkItem?.cancel()
        let workItem = DispatchWorkItem(block: action)
        pendingSelectionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    func captureFullscreen() {
        guard !isCaptureSelectionActive else { return }
        let request = CaptureRequest(source: currentSourceApplication())
        // Capture the display the user is currently looking at (the one
        // containing the mouse cursor), not unconditionally the primary.
        // For keyboard-shortcut invocations this matches where attention is;
        // for menu-bar clicks the mouse is on the screen whose menu bar was
        // clicked. Fall back to `NSScreen.main` then the primary CGDisplay
        // so we never end up with no target at all.
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
        let displayID = targetScreen?.displayID ?? CGMainDisplayID()
        settings.lastCaptureSelection = .fullscreen(screenID: displayID)

        // Freeze the display synchronously BEFORE any focus change so open
        // dropdowns/popovers/menus are baked into the capture. CGDisplayCreateImage
        // does not include the cursor, so we draw it back onto the frozen frame
        // when the user has opted into cursor-inclusive screenshots.
        if let image = withQuickAccessHidden({ captureDisplay(displayID) }) {
            let fullScreenRect = CGRect(origin: .zero, size: targetScreen?.frame.size ?? .zero)
            let outputImage = targetScreen.flatMap {
                cursorCompositedIfNeeded(on: image, selectionRect: fullScreenRect, screen: $0)
            } ?? image
            let result = CaptureResult(
                image: outputImage,
                mode: .fullscreen,
                captureRect: CGDisplayBounds(displayID),
                displayID: displayID
            )
            handleCaptureResult(result, request: request)
            return
        }

        Task {
            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureFullscreen(
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result, request: request)
            } catch {
                print("Fullscreen capture failed: \(error)")
            }
        }
    }

    func openSubtitleVideo() {
        guard !isCaptureSelectionActive else { return }
        subtitleCapture.chooseMovie(using: openPanelURLsProvider)
    }

    func captureSubtitles() {
        guard !isCaptureSelectionActive, subtitleCapture.canBegin() else { return }
        isSelectionFlowStarting = true
        selectionRequest = CaptureRequest(source: currentSourceApplication())
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { [weak self] rect, screen, frozen in
                self?.startSubtitleCapture(rect: rect, screen: screen, frozenImage: frozen)
            }
        }
    }

    private func startSubtitleCapture(rect: CGRect, screen: NSScreen, frozenImage: CGImage?) {
        let app = takeSelectionRequest().source
        subtitleCapture.openScreen(
            rect: rect, screen: screen, frozenImage: frozenImage,
            appName: app?.name, appBundleIdentifier: app?.bundleIdentifier
        )
    }

    func captureScrolling() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        selectionRequest = CaptureRequest(source: currentSourceApplication())
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the live scrolling capture on the real desktop.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen, _ in
                self?.startScrollingCapture(rect: rect, screen: screen)
            }
        }
    }

    /// Self-timer area capture: pick area, show countdown HUD, then capture.
    /// Uses `settings.selfTimerDurationSeconds` as the delay.
    func captureAreaWithSelfTimer() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        selectionRequest = CaptureRequest(source: currentSourceApplication())
        let seconds = settings.selfTimerDurationSeconds
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the self-timer countdown + live capture.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen, _ in
                self?.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
            }
        }
    }

    func captureWindow() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        selectionRequest = CaptureRequest()
        // Enumerate windows first (async, no focus change), then freeze the
        // screen and show the window-selection overlay on the frozen backdrop.
        // Freezing happens AFTER enumeration but BEFORE the overlay takes key
        // status, so any open dropdown/popover is baked into the frozen frame
        // and won't disappear when our overlay becomes key.
        Task {
            do {
                let windows = try await selectableWindows()

                guard !windows.isEmpty else {
                    isSelectionFlowStarting = false
                    print("No windows found to capture")
                    return
                }

                showFrozenOverlay(mode: .windowSelection(windows))
            } catch {
                isSelectionFlowStarting = false
                print("Window enumeration failed: \(error)")
            }
        }
    }

    /// Set by automation commands that capture with no on-screen step. A capture
    /// that completes before it expires posts a notification; a failed or
    /// skipped capture just lets it lapse.
    private var automatedCaptureDeadline: Date?

    func markNextCaptureAsAutomated() {
        automatedCaptureDeadline = Date().addingTimeInterval(10)
    }

    /// Replay the last area or display without starting a new selection.
    func replayLastCapture() {
        guard !isCaptureSelectionActive, let selection = settings.lastCaptureSelection else { return }
        selectionRequest = CaptureRequest()
        switch selection {
        case let .area(x, y, width, height, screenID):
            guard let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
                return
            }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            performAreaCapture(rect: rect, screen: screen)
        case let .fullscreen(screenID):
            let request = takeSelectionRequest()
            Task {
                do {
                    let result = try await self.withQuickAccessHidden {
                        try await ScreenCaptureManager.captureFullscreen(
                            displayID: screenID,
                            showsCursor: self.settings.screenshotShowsCursor
                        )
                    }
                    handleCaptureResult(result, request: request)
                } catch {
                    print("Fullscreen replay failed: \(error)")
                }
            }
        }
    }

    private func showOverlay(
        mode: CaptureOverlayMode = .area,
        isScrollingCapture: Bool = false,
        selfTimerSeconds: Int? = nil,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        dismissOverlay()
        dismissAllInOneToolbar()
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                if let areaSelected {
                    self?.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    areaSelected(rect, screen, nil)
                } else if isScrollingCapture {
                    self?.startScrollingCapture(rect: rect, screen: screen)
                } else if let seconds = selfTimerSeconds {
                    self?.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
                } else {
                    self?.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self?.performAreaCapture(rect: rect, screen: screen)
                }
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                // Window captures are intentionally not persisted for replay;
                // see `StoredCaptureSelection` docs for the rationale.
                self?.performWindowCapture(windowID: window.id)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in self?.cancelSelection() }
            overlay.activate(mode: mode)
            overlayWindows.append(overlay)
        }

        guard !overlayWindows.isEmpty else { cancelSelection(); return }
        if areaSelected == nil, !isScrollingCapture, selfTimerSeconds == nil {
            enableSpaceToggle()
        }
    }

    private struct SmartCaptureDesktop {
        let images: [CGDirectDisplayID: CGImage]
        let windows: [WindowInfo]
        let snapping: SelectionSnapSession?

        @MainActor func source(for screen: NSScreen) -> SelectionSnapSource? {
            images[screen.displayID].flatMap { snapping?.source(for: screen, image: $0) }
        }
    }

    private func showFrozenAllInOneOverlay(launch: SelectionDragModifiers) {
        defer { launch.finishLaunch() }
        dismissOverlay(notifyingCaptureEnd: false)
        let layout = SelectionDisplayLayout.current
        let captureUI = NSApp.windows.filter { $0.sharingType == .none }
        let excluded = Set((previewWindows + captureUI).compactMap { CGWindowID(exactly: $0.windowNumber) })
        let windows = ContentEnumerator.selectionWindowsSnapshot(excluding: excluded)
        let frozenScreens = captureFrozenScreens()
        NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
        showFreezeWindows(frozenScreens)
        let images = Dictionary(uniqueKeysWithValues: frozenScreens.map { ($0.0.displayID, $0.1) })
        var displays: [CGDirectDisplayID: SelectionSnapSession.Display] = [:]
        for (id, image) in images {
            if let bounds = layout.bounds[id] { displays[id] = (bounds, image) }
        }
        let session = SelectionSnapSession(
            mode: settings.selectionSnapping, displays: displays, windows: windows, modifiers: launch, layout: layout
        )
        activeSnapSession = session
        session?.onInvalidation = { [weak self, weak session] in
            guard let self, let session, self.activeSnapSession === session else { return }
            if let toolbar = self.allInOneToolbarWindow {
                // Keep the document on its original pixels when displays change mid-edit.
                toolbar.selectionOverlayView?.endSelectionDrag()
            } else {
                self.cancelSelection()
            }
        }
        session?.updateLayout(.current)
        guard session?.isValid != false else { return }
        let desktop = SmartCaptureDesktop(images: images, windows: windows.selectable, snapping: session)
        presentSmartSelection(desktop, launch: launch)
    }

    private func presentSmartSelection(_ desktop: SmartCaptureDesktop, launch: SelectionDragModifiers? = nil) {
        // A display that couldn't be frozen still gets the live selection tools.
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen, settings: settings, handlesGlobalKeyEvents: overlayWindows.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting, smartSelection: .screenshot,
                launchModifiers: launch ?? desktop.snapping?.modifiers,
                snapSource: desktop.source(for: screen)
            )
            overlay.onAreaSelected = { [weak self, weak overlay] rect, target in
                guard let self, let overlay, self.overlayWindows.contains(where: { $0 === overlay }),
                      !self.overlayWindows.contains(where: \.isDraggingSelection) else { return }
                if self.settings.quickScreenshot && !overlay.selectionModifiers.contains(.command) {
                    // F can target another display, bypassing the mouse overlay's geometry check.
                    let image = desktop.images[target.displayID]
                    if let image, let snapping = desktop.snapping, snapping.source(for: target, image: image) == nil {
                        self.cancelSelection()
                        return
                    }
                    self.copySmartSelection(rect: rect, screen: target, frozenImage: image)
                    return
                }
                self.dismissSelectionOverlays()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: target.displayID)
                self.showAllInOneToolbar(selectionRect: rect, screen: target, desktop: desktop)
            }
            overlay.onCancelled = { [weak self, weak overlay] in
                guard let self, self.overlayWindows.contains(where: { $0 === overlay }) else { return }
                self.cancelSelection()
            }
            if let image = desktop.images[screen.displayID] {
                enableMagnifier(on: overlay, screen: screen, frozenImage: image)
            }
            overlay.setWindowSnapCandidates(desktop.windows)
            overlayWindows.append(overlay)
            overlay.activate()
        }
        if overlayWindows.isEmpty { cancelSelection() }
    }

    private func showAllInOneToolbar(
        selectionRect: CGRect,
        screen: NSScreen,
        desktop: SmartCaptureDesktop
    ) {
        dismissAllInOneToolbar()
        let frozenImage = desktop.images[screen.displayID]
        let pixelScale = desktop.snapping?.frozenScale(on: screen.displayID) ?? ImagePixelScale.ofDisplay(screen.displayID)
        let visiblePresets = settings.capturePresetsEnabled ? settings.visiblePresets : [.freeform]
        let activePreset = settings.capturePresetsEnabled ? settings.capturePreset : .freeform
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selectionRect,
            screen: screen,
            presets: visiblePresets,
            activePreset: activePreset,
            frozenImage: frozenImage,
            snapSource: desktop.source(for: screen)
        )
        let captureDate = Date()
        toolbar.includeAnnotations = historyCoordinator?.recordsAnnotations == true
        toolbar.onPresetChanged = { [weak self] preset in
            guard let self, self.settings.capturePresetsEnabled else { return }
            self.settings.capturePreset = preset
        }
        toolbar.onArea = { [weak self, weak toolbar] _ in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
            // Re-select against the original frame, including any menus that have since closed.
            desktop.snapping?.updateLayout(.current)
            if frozenImage != nil, desktop.snapping?.isValid != false {
                self.dismissAllInOneToolbar(notifyingCaptureEnd: false)
                self.presentSmartSelection(desktop)
            } else {
                self.dismissAllInOneToolbar()
                self.dismissFreezeWindows()
                self.captureAllInOne()
            }
        }
        toolbar.onWindow = { [weak self] in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.captureWindow()
        }
        if !subtitleCapture.isActive, scrollCaptureOverlay == nil {
            toolbar.onSubtitles = { [weak self, weak toolbar] rect in
                guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
                self.dismissAllInOneToolbar()
                self.dismissFreezeWindows()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                self.startSubtitleCapture(rect: rect, screen: screen, frozenImage: frozenImage)
            }
        }
        toolbar.onScrolling = { [weak self] rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.startScrollingCapture(rect: rect, screen: screen)
        }
        toolbar.onTimer = { [weak self] rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.runSelfTimerThenCapture(
                rect: rect,
                screen: screen,
                seconds: self.settings.selfTimerDurationSeconds
            )
        }
        toolbar.onOCR = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .ocr
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.selectionRequest.action = .ocr
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onOCRRendered = { [weak self] export, _ in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.selectionRequest = CaptureRequest()
            self.ocrCoordinator?.startOCR(image: export.renderedImage, anchorScreen: screen)
        }
        if let recording = recordingCoordinator, recording.canAcceptCaptureSelection {
            toolbar.onRecording = { [weak self, weak toolbar, weak recording] rect in
                guard let self, let toolbar, self.allInOneToolbarWindow === toolbar,
                      let recording, recording.canAcceptCaptureSelection else { return }
                self.dismissAllInOneToolbar()
                self.dismissFreezeWindows()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                self.selectionRequest = CaptureRequest()
                recording.startRecordingFlow(withSelectedArea: rect, screen: screen)
            }
        }
        toolbar.onCopy = { [weak self, weak toolbar] rect in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
            self.copySmartSelection(rect: rect, screen: screen, frozenImage: frozenImage)
        }
        toolbar.onCopyRendered = { [weak self] export, rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            let sourceApp = self.takeSelectionRequest().source
            self.copyRenderedImage(export.renderedImage, pixelScale: pixelScale)
            self.saveRenderedAllInOneCaptureToHistory(
                export: export, rect: rect, screen: screen, sourceApp: sourceApp, date: captureDate
            )
        }
        toolbar.onSave = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .save
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.selectionRequest.action = .save
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onSaveRendered = { [weak self] export, rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            let sourceApp = self.takeSelectionRequest().source
            self.saveRenderedImage(
                export.renderedImage,
                sourceAppName: sourceApp?.name,
                pixelScale: pixelScale
            )
            self.saveRenderedAllInOneCaptureToHistory(
                export: export, rect: rect, screen: screen, sourceApp: sourceApp, date: captureDate
            )
        }
        toolbar.onPin = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .pin
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.selectionRequest.action = .pin
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onPinRendered = { [weak self] export, rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.pinRenderedImage(
                export.renderedImage,
                anchor: self.globalRect(fromScreenLocalRect: rect, screen: screen),
                sourceAppName: self.selectionRequest.source?.name,
                pixelScale: pixelScale
            )
            if self.historyCoordinator?.recordsAnnotations == true {
                self.saveRenderedAllInOneCaptureToHistory(
                    export: export, rect: rect, screen: screen, sourceApp: self.selectionRequest.source, date: captureDate
                )
            }
            self.selectionRequest = CaptureRequest()
        }
        toolbar.onUploadRendered = { [weak self, weak toolbar] export, rect in
            guard let self else { return false }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            let result = self.renderedAllInOneResult(
                image: export.renderedImage,
                rect: rect,
                screen: screen,
                sourceApp: self.selectionRequest.source, date: captureDate
            )
            return await self.uploadEditedImage(
                export.renderedImage, from: result, editor: toolbar?.toolbarWindow, snapshot: export.snapshot,
                handle: toolbar?.annotationOverlay?.session?.uploadHandle ?? .init()
            )
        }
        let dismiss = { [weak self, weak toolbar] in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
            self.selectionRequest = CaptureRequest()
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
        }
        toolbar.onUploadFinished = dismiss
        toolbar.onCancel = dismiss

        allInOneToolbarWindow = toolbar
        toolbar.show()
    }

#if DEBUG
    func showAllInOneToolbarForTesting(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?
    ) {
        let desktop = SmartCaptureDesktop(
            images: frozenImage.map { [screen.displayID: $0] } ?? [:], windows: [], snapping: nil
        )
        showAllInOneToolbar(selectionRect: selectionRect, screen: screen, desktop: desktop)
    }

    func dismissAllInOneForTesting() {
        dismissAllInOneToolbar()
        dismissFreezeWindows()
    }
#endif

    /// Show the Self-Timer HUD on the screen the user just selected an area
    /// on, then fire the capture once the countdown finishes. Esc / click on
    /// the HUD cancels the capture entirely (no fallback capture).
    private func runSelfTimerThenCapture(rect: CGRect, screen: NSScreen, seconds: Int) {
        // Tear down any stale HUD first (defensive — there shouldn't be one).
        selfTimerHUD?.dismiss()

        let hud = SelfTimerHUD()
        selfTimerHUD = hud
        hud.show(
            on: screen,
            selectionRect: rect,
            duration: seconds,
            playTickSound: settings.selfTimerPlayTickSound,
            savedPosition: settings.selfTimerHUDPosition,
            persistPosition: { [weak self] origin in
                self?.settings.selfTimerHUDPosition = origin
            },
            onComplete: { [weak self] in
                self?.selfTimerHUD = nil
                self?.performAreaCapture(rect: rect, screen: screen)
            },
            onCancel: { [weak self] in
                self?.selfTimerHUD = nil
                self?.selectionRequest = CaptureRequest()
            }
        )
    }

    /// Two-window freeze architecture for preserving popups/dropdowns:
    ///
    /// 1. Bottom window: OPAQUE, shows frozen image, completely replaces the
    ///    live desktop. isOpaque=true means no compositing with what's behind
    ///    → no sub-pixel mismatch → no shaking. Pre-rendered before showing.
    ///
    /// 2. Top window: TRANSPARENT overlay for crosshair + selection + dark tint.
    ///
    /// `areaSelected` is invoked when the user confirms an area selection for
    /// flows that should use the live desktop after selection, such as
    /// scrolling capture, subtitle capture or the self-timer.
    private func showFrozenOverlay(
        mode: CaptureOverlayMode = .area,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        // Starting a replacement overlay is not the end of capture. In
        // particular, posting `capsoCaptureDidEnd` here would briefly resume a
        // parked discard alert before the next freeze parks it again.
        dismissOverlay(notifyingCaptureEnd: false)

        let frozenScreens = captureFrozenScreens()
        // Freeze first so an open system alert remains visible in the image
        // being selected. Only then end its modal event loop, which releases
        // pointer events for the overlay without removing the alert from the
        // already-frozen desktop.
        NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
        guard !frozenScreens.isEmpty else {
            showOverlay(mode: mode, areaSelected: areaSelected)
            return
        }

        showFreezeWindows(frozenScreens)

        // Step 2: Create transparent overlay windows (top layer) for selection
        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self else { return }
                self.dismissOverlay()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                if let areaSelected {
                    areaSelected(rect, screen, frozenImage)
                } else if let result = self.frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) {
                    self.handleCaptureResult(result, request: self.takeSelectionRequest())
                } else {
                    self.selectionRequest = CaptureRequest()
                }
            }
            overlay.onWindowSelected = { [weak self] window in
                guard let self else { return }
                self.dismissOverlay()
                if Self.shouldUseFrozenWindowCapture(windowLayer: window.windowLayer),
                   let result = self.frozenWindowResult(
                       window: window,
                       screen: screen,
                       frozenImage: frozenImage
                   ) {
                    self.handleCaptureResult(result, request: self.takeSelectionRequest())
                } else {
                    self.performWindowCapture(windowID: window.id)
                }
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in self?.cancelSelection() }
            enableMagnifier(on: overlay, screen: screen, frozenImage: frozenImage)
            overlay.activate(mode: mode)
            overlayWindows.append(overlay)
        }
        if areaSelected == nil { enableSpaceToggle() }
    }

    private func enableMagnifier(on overlay: CaptureOverlayWindow, screen: NSScreen, frozenImage: CGImage) {
        overlay.setFrozenBackground(frozenImage)
        overlay.onColorPicked = { [weak self] value, color in
            self?.cancelSelection()
            self?.showToast(
                String(localized: "Copied \(value)"),
                icon: "circle.fill",
                iconColor: color,
                screen: screen
            )
        }
    }

    private func selectableWindows() async throws -> [WindowInfo] {
        // Skip our capture chrome, but keep normal Capso windows such as Settings.
        let excluded = Set((overlayWindows + freezeWindows + previewWindows).map { CGWindowID($0.windowNumber) })
        return try await ContentEnumerator.windows().filter { !excluded.contains($0.id) }
    }

    private func enableSpaceToggle() {
        for overlay in overlayWindows {
            overlay.onSpaceToggle = { [weak self] in self?.toggleSelectionMode() }
        }
    }

    private func toggleSelectionMode() {
        guard let first = overlayWindows.first, !overlayWindows.contains(where: \.isDraggingSelection) else { return }
        if let pendingWindowToggle {
            pendingWindowToggle.cancel()
            self.pendingWindowToggle = nil
            return
        }
        if case .windowSelection = first.selectionMode {
            for overlay in overlayWindows { overlay.switchSelectionMode(to: .area) }
            return
        }

        // Keep the same frozen frames. A second Space or dismissal cancels the lookup.
        pendingWindowToggle = Task { [weak self] in
            guard let self else { return }
            let windows = try? await selectableWindows()
            guard !Task.isCancelled else { return }
            pendingWindowToggle = nil
            guard let windows, !windows.isEmpty, !overlayWindows.contains(where: \.isDraggingSelection) else { return }
            for overlay in overlayWindows { overlay.switchSelectionMode(to: .windowSelection(windows)) }
        }
    }

    nonisolated static func shouldUseFrozenWindowCapture(windowLayer: Int) -> Bool {
        windowLayer != 0
    }

    nonisolated static func frozenWindowCaptureRect(
        windowRect: CGRect,
        screenSize: CGSize,
        windowLayer: Int,
        appName: String,
        appBundleIdentifier: String?,
        captureWindowShadow: Bool
    ) -> CGRect {
        let hasIdentifiedApplication = !appName.isEmpty
            || !(appBundleIdentifier?.isEmpty ?? true)
        let includesNativeShadow = captureWindowShadow
            && hasIdentifiedApplication
            && windowLayer > 0
            && windowLayer < Int(CGWindowLevelForKey(.screenSaverWindow))
            && windowLayer != Int(CGWindowLevelForKey(.mainMenuWindow))
        guard includesNativeShadow else { return windowRect }

        let shorterSide = min(windowRect.width, windowRect.height)
        let padding = max(30, shorterSide * 0.04) + 20
        let screenBounds = CGRect(origin: .zero, size: screenSize)
        let paddedRect = windowRect
            .insetBy(dx: -padding, dy: -padding)
            .intersection(screenBounds)
        return paddedRect.isNull || paddedRect.isEmpty ? windowRect : paddedRect
    }

    private func captureFrozenScreens() -> [(NSScreen, CGImage)] {
        withQuickAccessHidden {
            NSScreen.screens.compactMap { screen in
                guard let image = captureDisplay(screen.displayID) else { return nil }
                return (screen, image)
            }
        }
    }

    var resultCardWindows: [NSWindow] {
        var windows: [NSWindow] = quickAccessWindows
        if let preview = quickAccessPreview?.window { windows.append(preview) }
        return windows
    }

    private var previewWindows: [NSWindow] {
        resultCardWindows + (historyCoordinator?.captureExclusions ?? [])
    }

    private func hidePreviews() -> Bool {
        previewHideDepth += 1
        let hidden = previewWindows.filter { $0.isVisible && !($0 is QuickAccessWindow) }
        // Dismissal removes a card from the stack before its animation ends.
        // Hide these windows too, without adding them to the restoration list.
        let closing = NSApp.windows.filter { ($0 as? QuickAccessWindow)?.isClosing == true && $0.isVisible }
        let hadCards = quickAccessWindows.contains { $0.isVisible || $0.hasEntranceTransition }
        quickAccessWindows.forEach { $0.setHiddenForCapture(true) }
        hiddenAuxiliaryPreviews += hidden
        hidePreviewsImmediately(hidden + closing)
        guard hadCards || !hidden.isEmpty || !closing.isEmpty else { return false }
        CATransaction.flush()
        return true
    }

    private func restorePreviews() {
        previewHideDepth -= 1
        guard previewHideDepth == 0 else { return }
        let current = previewWindows
        for window in hiddenAuxiliaryPreviews where current.contains(window) { window.orderFrontRegardless() }
        hiddenAuxiliaryPreviews.removeAll()
        quickAccessWindows.forEach { $0.setHiddenForCapture(false) }
    }

    func withQuickAccessHidden<T>(_ operation: () throws -> T) rethrows -> T {
        // Wait for WindowServer to composite the frame with the panels removed.
        if hidePreviews() { Thread.sleep(forTimeInterval: 1.0 / 60.0) }
        defer { restorePreviews() }
        return try operation()
    }

    func withQuickAccessHidden<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        if hidePreviews() { try? await Task.sleep(for: .milliseconds(20)) }
        defer { restorePreviews() }
        return try await operation()
    }

    /// OCR and translation select their own regions but share screenshot visibility rules.
    func captureTextArea(_ rect: CGRect, displayID: CGDirectDisplayID) async throws -> CGImage {
        try await withQuickAccessHidden {
            try Task.checkCancellation()
            return try await captureLiveArea(rect, displayID, false).image
        }
    }

    private func hidePreviewsImmediately(_ windows: [NSWindow]) {
        windows.forEach { window in
            let animationBehavior = window.animationBehavior
            window.animationBehavior = .none
            // Quick Look animates orderOut even with animationBehavior disabled.
            window.order(.out, relativeTo: 0)
            window.animationBehavior = animationBehavior
        }
    }

    private func showFreezeWindows(_ frozenScreens: [(NSScreen, CGImage)]) {
        for (screen, frozenImage) in frozenScreens {
            let freezeWin = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            freezeWin.level = .screenSaver - 1
            freezeWin.isOpaque = true
            freezeWin.hasShadow = false
            freezeWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            freezeWin.hidesOnDeactivate = false

            let imageView = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
            imageView.image = NSImage(cgImage: frozenImage, size: screen.frame.size)
            imageView.imageScaling = .scaleAxesIndependently
            freezeWin.contentView = imageView
            freezeWin.orderFrontRegardless()
            freezeWindows.append(freezeWin)
        }
    }

    private func performWindowCapture(windowID: CGWindowID) {
        let request = takeSelectionRequest()
        Task {
            do {
                // Always capture without system shadow — we generate our own
                // uniform padding + frosted glass backdrop when the setting is on.
                let (result, desktopBg) = try await self.withQuickAccessHidden {
                    let result = try await ScreenCaptureManager.captureWindow(
                        windowID: windowID,
                        includeShadow: false,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                    var desktopBg: CGImage?
                    if self.settings.captureWindowShadow {
                        // Capture the real desktop behind the window (excluding the
                        // window itself) for the frosted glass background.
                        // Padding = 4% of the shorter side, plus room for shadow blur.
                        let shorter = min(CGFloat(result.image.width), CGFloat(result.image.height))
                        let padding = max(30, shorter * 0.04) + 20
                        desktopBg = try await ScreenCaptureManager.captureDesktopBehindWindow(
                            windowID: windowID,
                            padding: padding
                        )
                    }
                    return (result, desktopBg)
                }
                if let desktopBg,
                   let composited = Self.compositeWindowWithFrostedGlass(
                       windowImage: result.image,
                       desktopBackground: desktopBg
                   ) {
                    let enhanced = CaptureResult(
                        image: composited,
                        mode: result.mode,
                        captureRect: result.captureRect,
                        windowName: result.windowName,
                        appName: result.appName,
                        appBundleIdentifier: result.appBundleIdentifier,
                        timestamp: result.timestamp,
                        displayID: result.displayID,
                        pixelScale: result.pixelScale
                    )
                    handleCaptureResult(enhanced, request: request)
                    return
                }
                handleCaptureResult(result, request: request)
            } catch {
                print("Window capture failed: \(error)")
            }
        }
    }

    /// Capture multiple windows and composite them at their screen positions.
    /// Skips the single-window frosted-glass treatment — it doesn't apply to a scene.
    private func performMultiWindowCapture(windowIDs: [CGWindowID]) {
        let request = takeSelectionRequest()
        Task {
            do {
                let result = try await ScreenCaptureManager.captureWindows(
                    windowIDs: windowIDs,
                    showsCursor: settings.screenshotShowsCursor
                )
                handleCaptureResult(result, request: request)
            } catch {
                print("Multi-window capture failed: \(error)")
            }
        }
    }

    /// Composite a window screenshot over a frosted-glass version of the real
    /// desktop background, with uniform padding, rounded corners, and a soft
    /// drop shadow.
    private static func compositeWindowWithFrostedGlass(
        windowImage: CGImage,
        desktopBackground: CGImage
    ) -> CGImage? {
        let outW = desktopBackground.width
        let outH = desktopBackground.height
        guard outW > 0, outH > 0 else { return nil }

        let imgW = CGFloat(windowImage.width)
        let imgH = CGFloat(windowImage.height)
        let canvasSize = CGSize(width: outW, height: outH)
        let shadowRadius: CGFloat = 20
        let cornerRadius: CGFloat = 12

        // Centre the window in the canvas
        let offsetX = (CGFloat(outW) - imgW) / 2
        let offsetY = (CGFloat(outH) - imgH) / 2
        let imageRect = CGRect(x: offsetX, y: offsetY, width: imgW, height: imgH)
        let roundedPath = CGPath(roundedRect: imageRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // --- Blur the desktop background via CoreImage ---
        guard let backdrop = frostedGlassBackdrop(from: desktopBackground, targetSize: canvasSize) else { return nil }

        // --- Composite ---
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outW, height: outH)

        // 1. Draw frosted desktop backdrop
        ctx.draw(backdrop, in: canvasRect)

        // 2. Draw soft shadow — clip to OUTSIDE the rounded rect so the
        //    white fill used to generate the shadow never bleeds into the
        //    corner area (which would show as white corner artifacts).
        ctx.saveGState()
        let outerPath = CGMutablePath()
        outerPath.addRect(canvasRect)
        outerPath.addPath(roundedPath)
        ctx.addPath(outerPath)
        ctx.clip(using: .evenOdd)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: shadowRadius,
            color: NSColor.black.withAlphaComponent(0.25).cgColor
        )
        ctx.addPath(roundedPath)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // 3. Draw window clipped to rounded corners
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.draw(windowImage, in: imageRect)
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// Blur and slightly saturate a desktop background image for the frosted
    /// glass effect behind window captures.
    private static func frostedGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0 else { return nil }

        var ci = CIImage(cgImage: image)

        // Aspect-fill to target size with slight overshoot to avoid blur edges.
        let coverScale = max(targetSize.width / srcW, targetSize.height / srcH) * 1.05
        ci = ci.transformed(by: CGAffineTransform(scaleX: coverScale, y: coverScale))
        let tx = (targetSize.width - ci.extent.width) / 2 - ci.extent.minX
        let ty = (targetSize.height - ci.extent.height) / 2 - ci.extent.minY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        // Boost saturation slightly for richer colours.
        if let f = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: 1.4,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 0.98,
        ]), let out = f.outputImage {
            ci = out
        }

        // Heavy Gaussian blur for frosted glass look.
        let clamped = ci.clampedToExtent()
        if let f = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: 80.0,
        ]), let out = f.outputImage {
            ci = out
        }

        let ciCtx = CIContext(options: nil)
        return ciCtx.createCGImage(ci, from: CGRect(origin: .zero, size: targetSize))
    }

    private func dismissOverlay(notifyingCaptureEnd: Bool = true) {
        pendingSelectionWorkItem?.cancel()
        pendingSelectionWorkItem = nil
        isSelectionFlowStarting = false
        dismissSelectionOverlays()
        dismissFreezeWindows()
        if notifyingCaptureEnd {
            NotificationCenter.default.post(name: .capsoCaptureDidEnd, object: nil)
        }
    }

    private func dismissSelectionOverlays() {
        pendingWindowToggle?.cancel()
        pendingWindowToggle = nil
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
    }

    private func dismissFreezeWindows() {
        activeSnapSession = nil
        // Fading a display-sized window blends through black instead of the
        // windows behind it; the frozen frame matches the live screen, so cut.
        freezeWindows.forEach { $0.orderOut(nil) }
        freezeWindows.removeAll()
    }

    private func dismissAllInOneToolbar(notifyingCaptureEnd: Bool = true) {
        guard let toolbar = allInOneToolbarWindow else { return }
        allInOneToolbarWindow = nil
        toolbar.close()
        if notifyingCaptureEnd {
            NotificationCenter.default.post(name: .capsoCaptureDidEnd, object: nil)
        }
    }

    // MARK: - Scrolling Capture

    /// Saved capture rect (ScreenCaptureKit coordinates) for deferred start.
    private var scrollCaptureRect: CGRect = .zero
    private var scrollCaptureDisplayID: CGDirectDisplayID = 0

    private func startScrollingCapture(rect: CGRect, screen: NSScreen) {
        guard scrollCaptureOverlay == nil, scrollCaptureController == nil else { return }
        let request = takeSelectionRequest()
        let screenFrame = screen.frame
        let clampedSelection = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: rect,
            screenFrame: screenFrame,
            visibleFrame: screen.visibleFrame
        )
        guard !clampedSelection.isNull,
              clampedSelection.width >= 2,
              clampedSelection.height >= 2 else {
            return
        }

        scrollCaptureRect = ScrollCaptureGeometry.topLeftCaptureRect(
            screenLocalSelection: clampedSelection,
            screenHeight: screenFrame.height
        )
        scrollCaptureDisplayID = screen.displayID

        // Show persistent overlay: selection border + controls + preview
        let overlay = ScrollCaptureOverlay()
        self.scrollCaptureOverlay = overlay

        overlay.onStart = { [weak self, weak overlay] in
            guard let self, let overlay, self.scrollCaptureOverlay === overlay else { return }
            self.beginScrollingCaptureLoop(request: request)
        }
        overlay.onStop = { [weak self, weak overlay] in
            guard let self, let overlay, self.scrollCaptureOverlay === overlay else { return }
            self.scrollCaptureController?.stop()
        }
        overlay.onCancel = { [weak self, weak overlay] in
            guard let self, let overlay, self.scrollCaptureOverlay === overlay else { return }
            self.cancelScrollingCapture()
        }

        overlay.show(selectionRect: clampedSelection, screen: screen)
    }

    /// Called when user clicks Start — begins the capture loop.
    private func beginScrollingCaptureLoop(request: CaptureRequest) {
        guard scrollCaptureController == nil else { return }
        let captureRect = scrollCaptureRect
        let displayID = scrollCaptureDisplayID

        let config = ScrollCaptureConfig(
            captureRect: captureRect,
            displayID: displayID,
            mode: .manual
        )
        let controller = makeScrollCapture(config)
        self.scrollCaptureController = controller

        scrollCaptureOverlay?.setCapturing(true)

        controller.start(
            onProgress: { [weak self, weak controller] progress in
                guard let controller, let image = controller.currentMergedImage else { return }
                Task { @MainActor in
                    guard let self, self.scrollCaptureController === controller else { return }
                    self.scrollCaptureOverlay?.updatePreview(
                        image: image, height: progress.currentHeight, frameCount: progress.frameCount
                    )
                }
            },
            onComplete: { [weak self, weak controller] image in
                guard let controller else { return }
                Task { @MainActor in
                    guard let self, self.scrollCaptureController === controller else { return }
                    let output = self.scrollCaptureOverlay?.output ?? .done
                    self.scrollCaptureOverlay?.close()
                    self.scrollCaptureOverlay = nil
                    self.scrollCaptureController = nil

                    if let image {
                        let result = CaptureResult(
                            image: image,
                            mode: .scrolling,
                            captureRect: captureRect,
                            displayID: displayID
                        )
                        self.finishScrollingCapture(result, request: request, output: output)
                    } else {
                        self.showToast(String(localized: "Scrolling capture failed. Select the area again and retry."),
                                       icon: "exclamationmark.triangle.fill", iconColor: .systemOrange)
                    }
                }
            }
        )
    }

    private func cancelScrollingCapture() {
        if scrollCaptureOverlay?.output == nil { scrollCaptureController?.stop() }
        scrollCaptureOverlay?.close()
        scrollCaptureOverlay = nil
        scrollCaptureController = nil
    }

    private func finishScrollingCapture(_ capture: CaptureResult, request: CaptureRequest, output: ScrollCaptureOutput) {
        guard output != .done else {
            handleCaptureResult(capture, request: request)
            return
        }

        // Direct actions use the final stitch and bypass the default editor, save and upload actions.
        let result = captureResult(capture, source: request.source)
        lastCaptureResult = result
        let entryID = UUID()
        historyCoordinator?.saveCapture(result: result, entryID: entryID)
        if output == .savePNG {
            saveScreenshotAs(result, from: nil, entryID: entryID, pasteboard: capturePasteboard, pngOnly: true)
        } else if copyScreenshotToClipboard(result, entryID: entryID, pasteboard: capturePasteboard) {
            showToast(String(localized: "Copied"), screen: screenFor(result: result))
        } else {
            let card = showQuickAccess(for: result, entryID: entryID, autoUpload: false, pasteboard: capturePasteboard)
            card.delivery.fail(String(localized: "Could not copy the screenshot. Try Copy again or use Save As.")) {
                [weak card] in card?.onCopy?()
            }
        }
    }

    private func performAreaCapture(rect: CGRect, screen: NSScreen, request: CaptureRequest? = nil) {
        let request = request ?? takeSelectionRequest()
        Task {
            do {
                let screenFrame = screen.frame
                // rect is already in view-local coords (0..screenWidth, 0..screenHeight, bottom-left origin)
                // Only flip Y for ScreenCaptureKit (top-left origin)
                let screenRect = CGRect(
                    x: rect.origin.x,
                    y: screenFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let displayID = screen.displayID
                let result = try await self.withQuickAccessHidden {
                    try await self.captureLiveArea(screenRect, displayID, self.settings.screenshotShowsCursor)
                }
                handleCaptureResult(result, request: request)
            } catch {
                print("Area capture failed: \(error)")
            }
        }
    }

    private func quickAccessAnimationSourceFrame(for result: CaptureResult) -> NSRect? {
        guard let screen = screenFor(result: result) else { return nil }

        switch result.mode {
        case .area, .scrolling:
            // Area and scrolling captures store a display-local, top-left
            // capture rect. Convert it back to AppKit's global bottom-left
            // coordinate space for the window animation.
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: result.captureRect,
                screenHeight: screen.frame.height
            )
            guard localRect.width > 0, localRect.height > 0 else { return nil }
            return globalRect(fromScreenLocalRect: localRect, screen: screen)

        case .fullscreen:
            // Fullscreen results carry a global display frame. The AppKit
            // screen frame is already the exact animation source rectangle.
            return screen.frame

        case .window:
            // Window and multi-window results carry global ScreenCaptureKit
            // coordinates. First make them local to the originating display;
            // treating them as local (as area captures are) double-applies
            // the display origin on secondary monitors.
            let displayBounds = CGDisplayBounds(screen.displayID)
            let localTopLeftRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: result.captureRect,
                displayBounds: displayBounds
            )
            guard !localTopLeftRect.isNull, !localTopLeftRect.isEmpty else { return nil }
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: localTopLeftRect,
                screenHeight: displayBounds.height
            )
            return globalRect(fromScreenLocalRect: localRect, screen: screen)
        }
    }

    private func copySmartSelection(rect: CGRect, screen: NSScreen, frozenImage: CGImage?) {
        // Crop before dismissing the overlays so the original display scale and geometry are still available.
        let result = frozenImage.flatMap { frozenAreaResult(rect: rect, screen: screen, frozenImage: $0) }
        var request = takeSelectionRequest()
        request.action = .clipboard
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        dismissAllInOneToolbar(notifyingCaptureEnd: false)
        dismissOverlay()
        if let result {
            handleCaptureResult(result, request: request)
        } else {
            CATransaction.flush()
            performAreaCapture(rect: rect, screen: screen, request: request)
        }
    }

    private func handleFrozenAllInOneAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        action: PostCaptureAction
    ) -> Bool {
        guard let frozenImage,
              let result = frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) else {
            return false
        }

        dismissAllInOneToolbar()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        var request = takeSelectionRequest()
        request.action = action
        handleCaptureResult(result, request: request)
        dismissFreezeWindows()
        return true
    }

    private func frozenAreaResult(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let screenSize = activeSnapSession?.frozenSize(on: screen.displayID) ?? screen.frame.size
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: rect,
            screenSize: screenSize,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty,
              let cropped = frozenImage.cropping(to: cropRect) else {
            return nil
        }

        let captureRect = CGRect(
            x: rect.origin.x,
            y: screenSize.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        let image = cursorCompositedIfNeeded(
            on: cropped,
            selectionRect: rect,
            screen: screen
        ) ?? cropped

        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: captureRect,
            displayID: screen.displayID,
            pixelScale: activeSnapSession?.frozenScale(on: screen.displayID)
        )
    }

    private func frozenWindowResult(
        window: WindowInfo,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let displayBounds = CGDisplayBounds(screen.displayID)
        let displayLocalRect = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame,
            displayBounds: displayBounds
        )
        guard !displayLocalRect.isNull, !displayLocalRect.isEmpty else {
            return nil
        }

        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: displayLocalRect,
            screenHeight: displayBounds.height
        )
        let captureRect = Self.frozenWindowCaptureRect(
            windowRect: screenLocalRect,
            screenSize: displayBounds.size,
            windowLayer: window.windowLayer,
            appName: window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            captureWindowShadow: settings.captureWindowShadow
        )
        guard let frozenResult = frozenAreaResult(
            rect: captureRect,
            screen: screen,
            frozenImage: frozenImage
        ) else {
            return nil
        }

        return CaptureResult(
            image: frozenResult.image,
            mode: .window,
            captureRect: window.frame,
            windowName: window.title,
            appName: window.appName.isEmpty ? nil : window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            displayID: screen.displayID
        )
    }

    private func cursorCompositedIfNeeded(
        on image: CGImage,
        selectionRect: CGRect,
        screen: NSScreen
    ) -> CGImage? {
        guard settings.screenshotShowsCursor else { return image }

        let mouseLocation = NSEvent.mouseLocation
        guard screen.frame.contains(mouseLocation) else { return image }

        let screenLocalMouse = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        guard selectionRect.contains(screenLocalMouse) else { return image }

        return Self.compositeCursor(
            on: image,
            cursorLocation: screenLocalMouse,
            selectionRect: selectionRect
        )
    }

    private static func compositeCursor(
        on image: CGImage,
        cursorLocation: CGPoint,
        selectionRect: CGRect
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, selectionRect.width > 0, selectionRect.height > 0 else {
            return nil
        }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: canvasRect)

        let cursor = NSCursor.arrow
        var cursorImageRect = NSRect(origin: .zero, size: cursor.image.size)
        guard let cursorImage = cursor.image.cgImage(
            forProposedRect: &cursorImageRect,
            context: nil,
            hints: nil
        ) else {
            return context.makeImage()
        }

        let scaleX = CGFloat(width) / selectionRect.width
        let scaleY = CGFloat(height) / selectionRect.height
        let cursorSize = cursor.image.size
        let cursorWidth = cursorSize.width * scaleX
        let cursorHeight = cursorSize.height * scaleY
        let pointX = (cursorLocation.x - selectionRect.minX) * scaleX
        let pointY = (cursorLocation.y - selectionRect.minY) * scaleY
        let hotSpot = cursor.hotSpot
        let drawRect = CGRect(
            x: pointX - hotSpot.x * scaleX,
            y: pointY - (cursorSize.height - hotSpot.y) * scaleY,
            width: cursorWidth,
            height: cursorHeight
        )

        context.draw(cursorImage, in: drawRect)
        return context.makeImage()
    }

    private func handleCaptureResult(_ capturedResult: CaptureResult, request: CaptureRequest) {
        let isAutomated = automatedCaptureDeadline.map { Date() < $0 } ?? false
        if isAutomated {
            Self.postNotification(
                title: String(localized: "Screenshot taken by another app"),
                body: String(localized: "Another app used Capso to capture your screen.")
            )
        }
        automatedCaptureDeadline = nil

        let result = captureResult(capturedResult, source: request.source)
        let requestedAction = request.action
        let action = PostCaptureAction.resolved(
            requestedAction,
            opensEditorAfterCapture: settings.openEditorAfterCapture,
            isAutomated: isAutomated
        )
        let outputResult = beautifiedResultIfNeeded(timestampedResultIfNeeded(result), action: action)
        lastCaptureResult = result

        // A regular capture that opens the editor still sounds like one.
        if settings.playShutterSound, requestedAction.playsShutterSound {
            Self.playShutterSound()
        }

        // Pre-generate the history entry ID so we can wire the cloud URL callback
        // before the async save completes.
        let entryID = UUID()

        switch action {
        case .clipboard:
            copyScreenshotToClipboard(outputResult, entryID: entryID, pasteboard: capturePasteboard)
        case .annotate:
            // Open the editor on the same screen the capture came from.
            openAnnotationEditor(outputResult, anchorScreen: screenFor(result: result))
        case .inlineAnnotate:
            openInlineAnnotationEditor(outputResult, anchorScreen: screenFor(result: result))
        case .ocr:
            ocrCoordinator?.startOCR(image: result.image, anchorScreen: screenFor(result: result))
        case .pin:
            pinToScreen(outputResult, anchor: anchorRect(for: result))
            if historyCoordinator?.recordsAnnotations == true {
                let snapshot = AnnotationSnapshot(annotatedImage: outputResult.image, annotations: [], crop: nil,
                                                  canvasOffset: .zero, hiddenRegions: [], masks: [])
                historyCoordinator?.saveCapture(result: outputResult, snapshot: snapshot)
            }
        case .save:
            saveImageToFile(outputResult)
        case .share:
            // Skip Quick Access, save to history, then upload in background.
            logDiagnostic("Cloud Share capture completed mode=\(outputResult.mode) displayID=\(outputResult.displayID)")
            historyCoordinator?.saveCapture(result: outputResult, entryID: entryID)
            if let coord = shareCoordinator {
                performShareAfterCapture(result: outputResult, entryID: entryID, coord: coord)
            } else {
                logDiagnostic("Cloud Share capture completed but coordinator is nil")
                Self.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: String(localized: "Cloud Share is not configured.")
                )
            }
            return  // history already saved above; skip the call below
        case .default:
            let shouldAutoUpload = settings.cloudShareAutoUploadEnabled && shareCoordinator != nil
            let savedFile = applyDefaultPostCaptureActions(outputResult, entryID: entryID)
            if settings.screenshotShowPreview {
                showQuickAccess(
                    for: outputResult,
                    entryID: entryID,
                    autoUpload: shouldAutoUpload,
                    preferredFile: savedFile,
                    animationSourceFrame: quickAccessAnimationSourceFrame(for: outputResult)
                )
            } else if shouldAutoUpload, let coord = shareCoordinator {
                performShareAfterCapture(result: outputResult, entryID: entryID, coord: coord)
            }
        }

        if action.savesOriginalCaptureToHistory {
            historyCoordinator?.saveCapture(result: action == .ocr ? result : outputResult, entryID: entryID)
        }
    }

    static func playShutterSound() {
        shutterSound?.stop()
        shutterSound?.play()
    }

    private static var agentToast: ToastWindow?

    @discardableResult
    static func announceAgentCapture(
        agent: String, app: String, displayID: CGDirectDisplayID, playSound: Bool,
        notify: (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0, withCompletionHandler: nil) }
    ) -> ToastWindow {
        let app = String(ApprovalCenter.cleanLabel(app).prefix(48))
        let message = String(localized: "\(agent) captured \(app)")
        let screen = NSScreen.screens.first { $0.displayID == displayID }
        let toast = ToastWindow(message: message, icon: "camera.fill", iconColor: .controlAccentColor, screen: screen)
        agentToast?.orderOut(nil)
        agentToast = toast
        toast.show(autoDismissAfter: 3, withoutActivation: true)
        if playSound { playShutterSound() }

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Screenshot taken by another app")
        content.body = String(localized: "\(agent) used Capso to capture a window of \(app).")
        content.interruptionLevel = .passive
        notify(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        return toast
    }

    /// The real camera-shutter sound macOS itself plays for Cmd+Shift+3/4.
    /// Loaded from the built-in CoreAudio system sounds bundle. If the file
    /// ever moves or is renamed in a future macOS release we fall back to a
    /// subtler "Pop" alert sound (which is at least not the "Tink" error
    /// ding we used to use).
    private static let shutterSound: NSSound? = {
        let shutterPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        if FileManager.default.fileExists(atPath: shutterPath),
           let sound = NSSound(contentsOf: URL(fileURLWithPath: shutterPath), byReference: true) {
            return sound
        }
        return NSSound(named: "Pop")
    }()

    @discardableResult
    func showQuickAccess(
        for result: CaptureResult,
        entryID: UUID,
        autoUpload: Bool,
        preferredFile: SavedScreenshotFile? = nil,
        pasteboard: NSPasteboard = .general,
        animationSourceFrame: NSRect? = nil,
        historyRevision: Int? = nil
    ) -> QuickAccessWindow {
        let revision = historyRevision ?? 0
        if let existing = quickAccessWindows.first(where: { $0.entryID == entryID }) {
            if existing.historyRevision >= revision {
                if historyRevision != nil { existing.reopenedFromHistory = true }
                isQuickAccessCollapsed = false
                let id = existing.targetScreen.displayID
                let newer = quickAccessWindows.reversed().prefix(while: { $0 !== existing })
                    .filter { $0.targetScreen.displayID == id }.count
                quickAccessPages[id] = newer / pageCapacity(for: existing)
                restackQuickAccessWindows()
                existing.resumeAutoDismiss()
                if previewHideDepth == 0 { existing.makeKeyAndOrderFront(nil) }
                return existing
            }
            dismissQuickAccessWindow(existing)
        }

        let (previewScreen, followsPointer) = quickAccessScreen(for: result.displayID)
        let window = QuickAccessWindow(
            media: .screenshot(result),
            settings: settings,
            stackCardSize: quickAccessWindows.first?.cardSize,
            screen: previewScreen,
            sharing: { [weak self] in self?.shareCoordinator },
            entryID: entryID,
            historyRevision: revision,
            reopenedFromHistory: historyRevision != nil,
            onHistory: quickAccessHistory(for: entryID),
            autoUpload: historyRevision == nil && autoUpload,
            uploadHandle: historyCoordinator?.uploadHandle(for: entryID, revision: revision) ?? .init(),
            onUploadSucceeded: { [weak historyCoordinator] link in
                historyCoordinator?.setCloudURL(id: entryID, url: link, imageRevision: revision)
            }
        )

        // All callbacks capture the specific `window` weakly so the right
        // stack slot gets dismissed — not whichever one happens to be newest.
        window.onCopy = { [weak self, weak window] in
            guard let self, let window, window.delivery.begin(.copy) else { return }
            guard self.copyScreenshotToClipboard(
                result,
                entryID: entryID,
                preferredFile: preferredFile,
                pasteboard: pasteboard
            ) else {
                window.delivery.fail(String(localized: "Could not copy the screenshot. Try Copy again or use Save As.")) {
                    [weak window] in window?.onCopy?()
                }
                return
            }
            self.finishDelivery(of: window, message: String(localized: "Copied"))
        }
        window.onSave = { [weak self, weak window] in
            guard let self, let window, window.delivery.begin(.save) else { return }
            let savedFile = ScreenshotExport.save(
                result.image, using: self.settings,
                sourceAppName: result.appName, sourceWindowTitle: result.windowName,
                date: result.timestamp, pixelScale: result.pixelScale
            ) { error in
                window.delivery.fail(error.localizedDescription) { [weak window] in window?.onSave?() }
            }
            guard let savedFile else { return }
            if self.settings.screenshotAutoCopy,
               self.settings.screenshotClipboardContent == .filePath {
                self.copyScreenshotToClipboard(
                    result,
                    entryID: entryID,
                    preferredFile: savedFile,
                    pasteboard: pasteboard
                )
            }
            self.finishDelivery(of: window, message: String(localized: "Saved"))
        }
        window.onSaveAs = { [weak self, weak window] in
            guard let self, let window else { return }
            self.saveScreenshotAs(result, from: window, entryID: entryID, pasteboard: pasteboard)
        }
        window.onAnnotate = { [weak self, weak window] in
            guard let self, let window else { return }
            if window.reopenedFromHistory {
                guard let history = self.historyCoordinator, let row = history.entry(id: entryID),
                      history.isCurrentImage(entryID, revision: revision), history.fullImageURL(for: row) != nil else {
                    self.showToast(String(localized: "This capture is unavailable in history."),
                                   icon: "exclamationmark.triangle.fill", iconColor: .systemOrange, screen: window.targetScreen)
                    return
                }
                window.suspendAutoDismiss()
                history.editEntry(row) { [weak self, weak window] shown in
                    guard let window else { return }
                    if shown { self?.dismissQuickAccessWindow(window) }
                    else { window.resumeAutoDismiss() }
                }
            } else {
                let anchor = window.targetScreen
                self.dismissQuickAccessWindow(window)
                self.openAnnotationEditor(result, anchorScreen: anchor, entryID: entryID)
            }
        }
        window.onPreview = { [weak self, weak window] in
            guard let self, let window else { return }
            self.openQuickAccessPreview(result, entryID: entryID, anchorScreen: window.targetScreen)
        }
        window.onPin = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.frame
            self.dismissQuickAccessWindow(window)
            self.pinToScreen(result, anchor: anchor)
        }
        window.onOCR = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.ocrCoordinator?.startOCR(image: result.image, anchorScreen: anchor)
        }
        window.onTranslate = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.translationCoordinator?.translate(image: result.image, anchorScreen: anchor)
        }
        if let preferredFile {
            window.canShowInFinder = { preferredFile.currentURL != nil }
            window.onShowInFinder = { [weak self, weak window] in
                guard let self, let window, let url = preferredFile.currentURL else { return }
                self.revealInFinder(url)
                self.dismissQuickAccessWindow(window)
            }
        }
        window.onDismissedUnused = { [weak self, weak window] in
            let storedRevision = window?.reopenedFromHistory == true ? revision : nil
            self?.lastClosedCard = (entryID, revision, { [weak self] in
                self?.showQuickAccess(for: result, entryID: entryID, autoUpload: false,
                                      preferredFile: preferredFile, pasteboard: pasteboard, historyRevision: storedRevision)
            })
        }
        presentQuickAccess(window, animationSourceFrame: followsPointer ? nil : animationSourceFrame)
        return window
    }

    @discardableResult
    func showRecordingQuickAccess(_ recording: RecordingCard, entryID: UUID, screen: NSScreen?,
                                  onEdit: @escaping (NSScreen) -> Void) -> QuickAccessWindow {
        let (target, _) = quickAccessScreen(for: screen?.displayID ?? CGMainDisplayID())
        let window = QuickAccessWindow(
            media: .recording(recording),
            settings: settings,
            stackCardSize: quickAccessWindows.first?.cardSize,
            screen: target,
            sharing: { [weak self] in self?.shareCoordinator },
            entryID: entryID,
            onHistory: quickAccessHistory(for: entryID),
            autoUpload: settings.cloudShareAutoUploadEnabled,
            uploadHandle: historyCoordinator?.recordingUploadHandle(for: entryID, version: "raw") ?? .init(),
            onUploadSucceeded: { [weak historyCoordinator] link in
                historyCoordinator?.setCloudURL(id: entryID, url: link, version: "raw")
            }
        )
        window.onPreview = { [weak self, weak window] in
            guard let self, let window, recording.original?.currentURL != nil else { return }
            let preview = QuickAccessPreviewWindow(recording: recording, anchorScreen: window.targetScreen)
            self.presentQuickAccessPreview(preview, entryID: entryID)
        }
        window.onAnnotate = { [weak self, weak window] in
            guard let self, let window, !window.delivery.busy else { return }
            onEdit(window.targetScreen)
            self.dismissQuickAccessWindow(window)
        }
        presentQuickAccess(window)
        return window
    }

    private func saveScreenshotAs(
        _ result: CaptureResult, from window: QuickAccessWindow?, entryID: UUID, pasteboard: NSPasteboard,
        pngOnly: Bool = false, retrying choice: ScreenshotSavePanel.Choice? = nil
    ) {
        // Direct PNG export has no card yet. Keep the stitch accessible if the panel cannot save it.
        let recoveryCard = { [weak self] in
            window ?? self?.showQuickAccess(for: result, entryID: entryID, autoUpload: false, pasteboard: pasteboard)
        }
        guard !SavePanelPresentation.isPresenting else {
            _ = recoveryCard()
            return
        }
        // Hold the card across the modal session so Cancel leaves it available.
        if let window {
            guard !window.isClosing, window.delivery.begin(.saveAs) else { return }
            window.suspendAutoDismiss()
        }
        ScreenshotSavePanel.save(
            result.image, output: settings.screenshotOutputOptions, pixelScale: result.pixelScale,
            date: result.timestamp, sourceAppName: result.appName, sourceWindowTitle: result.windowName,
            template: settings.screenshotFilenameTemplate, presentation: savePanelPresentation,
            pngOnly: pngOnly, retrying: choice,
            onFailure: { [weak self] error, failedChoice in
                guard let window = recoveryCard(), !window.isClosing else { return }
                window.delivery.fail(error.localizedDescription) { [weak self, weak window] in
                    guard let self, let window else { return }
                    self.saveScreenshotAs(result, from: window, entryID: entryID, pasteboard: pasteboard,
                                          pngOnly: failedChoice.pngOnly, retrying: failedChoice)
                }
                window.resumeAutoDismiss()
            }
        ) { [weak self] savedFile in
            guard let self, window?.isClosing != true else { return }
            guard let savedFile else {
                let card = recoveryCard()
                card?.delivery.cancelSaveAs()
                card?.resumeAutoDismiss()
                return
            }
            if !pngOnly, self.settings.screenshotAutoCopy, self.settings.screenshotClipboardContent == .filePath {
                self.copyScreenshotToClipboard(result, entryID: entryID, preferredFile: savedFile, pasteboard: pasteboard)
            }
            if let window {
                self.finishDelivery(of: window, message: String(localized: "Saved"))
            } else {
                self.showToast(String(localized: "Saved"), screen: self.screenFor(result: result))
            }
        }
    }

    func finishDelivery(of window: QuickAccessWindow, message: String) {
        guard quickAccessWindows.contains(window) else { return }
        window.delivery.clear()
        showToast(message, screen: window.targetScreen)
        dismissQuickAccessWindow(window)
    }

    private func quickAccessScreen(for displayID: CGDirectDisplayID) -> (NSScreen?, Bool) {
        let screens = NSScreen.screens
        let pointerDisplayID = settings.quickAccessFollowsPointer
            ? QuickAccessStackGeometry.destinationDisplayID(
                for: pointerLocation(),
                displays: screens.map { ($0.displayID, $0.frame) },
                currentDisplayIDs: [displayID]
            )
            : nil
        let previewDisplayID = pointerDisplayID ?? displayID
        let previewScreen = screens.first { $0.displayID == previewDisplayID }
        return (previewScreen, pointerDisplayID != nil)
    }

    private func quickAccessHistory(for entryID: UUID) -> ((QuickAccessWindow) -> Void)? {
        let showHistory: ((QuickAccessWindow) -> Void)?
        if let historyCoordinator, settings.historyEnabled || historyCoordinator.entry(id: entryID) != nil {
            showHistory = { [weak historyCoordinator] card in
                guard let historyCoordinator else { return }
                let screen = card.targetScreen
                historyCoordinator.showWindow(focusing: entryID, on: screen) { [weak card] in
                    card?.resumeAutoDismiss()
                }
                card.suspendAutoDismiss()
            }
        } else {
            showHistory = nil
        }
        return showHistory
    }

    private func presentQuickAccess(_ window: QuickAccessWindow, animationSourceFrame: NSRect? = nil) {
        // Bound full-resolution screenshot memory without evicting a video,
        // pending transfer, open save panel, or recoverable failure.
        let candidates = quickAccessWindows.filter {
            $0.targetScreen.displayID == window.targetScreen.displayID && !$0.isProtected
        }
        if window.recording == nil, candidates.count >= maxQuickAccessStackSize, let oldest = candidates.first {
            quickAccessWindows.removeAll { $0 === oldest }
            oldest.onDismissedUnused?()
            oldest.slideOffLeftAndClose()
        }
        window.onClose = { [weak self, weak window] in
            guard let self, let window, !window.delivery.busy else { return }
            window.onDismissedUnused?()
            self.dismissQuickAccessWindow(window)
        }

        window.onCollapseRequested = { [weak self] collapsed in
            self?.setQuickAccessCollapsed(collapsed)
        }

        isQuickAccessCollapsed = false
        quickAccessPages[window.targetScreen.displayID] = 0
        if previewHideDepth > 0 { window.setHiddenForCapture(true) }
        quickAccessWindows.append(window)
        restackQuickAccessWindows(excluding: window)
        // A card on another display should animate in place.
        window.show(from: animationSourceFrame)
        if quickAccessDisplayChanges == nil {
            observeQuickAccessDisplayChanges()
        }
        refreshQuickAccessDisplayTracking()
    }

    var hasQuickAccess: Bool { !quickAccessWindows.isEmpty }
    var canReopenQuickAccess: Bool {
        guard let card = lastClosedCard else { return false }
        return historyCoordinator?.isCurrentImage(card.id, revision: card.revision) ?? (card.revision == 0)
    }

    func saveAllQuickAccess() {
        quickAccessWindows.forEach { $0.onSave?() }
    }

    func closeAllQuickAccess() {
        let windows = quickAccessWindows.filter { !$0.delivery.busy }
        quickAccessWindows.removeAll { !$0.delivery.busy }
        if quickAccessWindows.isEmpty { stopTrackingQuickAccessDisplay() }
        windows.forEach { $0.close() }
        restackQuickAccessWindows()
    }

    private func setQuickAccessCollapsed(_ collapsed: Bool) {
        guard isQuickAccessCollapsed != collapsed else { return }
        isQuickAccessCollapsed = collapsed
        restackQuickAccessWindows()
    }

    func reopenQuickAccess() {
        guard canReopenQuickAccess, let card = lastClosedCard else { return }
        lastClosedCard = nil
        card.restore()
    }

    private func discardOriginalImage(for id: UUID) {
        if lastClosedCard?.id == id { lastClosedCard = nil }
        if quickAccessPreview?.id == id { quickAccessPreview?.window.close() }
        if let card = quickAccessWindows.first(where: { $0.entryID == id }) {
            dismissQuickAccessWindow(card)
        }
    }

    private func openQuickAccessPreview(_ result: CaptureResult, entryID: UUID, anchorScreen: NSScreen?) {
        presentQuickAccessPreview(QuickAccessPreviewWindow(image: result.image, anchorScreen: anchorScreen), entryID: entryID)
    }

    private func presentQuickAccessPreview(_ previewWindow: QuickAccessPreviewWindow, entryID: UUID) {
        quickAccessPreview?.window.close()
        previewWindow.onClose = { [weak self, weak previewWindow] in
            guard let self, self.quickAccessPreview?.window === previewWindow else { return }
            self.quickAccessPreview = nil
        }
        quickAccessPreview = (entryID, previewWindow)
        previewWindow.show()
    }

    /// Remove a specific preview from the stack and close it, then slide the
    /// remaining previews on the same screen down to collapse the gap.
    private func dismissQuickAccessWindow(_ window: QuickAccessWindow) {
        guard let idx = quickAccessWindows.firstIndex(where: { $0 === window }) else {
            return
        }
        quickAccessWindows.remove(at: idx)
        window.close()
        if quickAccessWindows.isEmpty {
            stopTrackingQuickAccessDisplay()
        }
        restackQuickAccessWindows()
    }

    private func observeQuickAccessDisplayChanges() {
        let notifications = NotificationCenter.default
        quickAccessDisplayChanges = notifications.publisher(for: .quickAccessPointerFollowingChanged, object: settings)
            .merge(with: notifications.publisher(for: NSApplication.didChangeScreenParametersNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reanchorQuickAccess()
                    self?.refreshQuickAccessDisplayTracking()
                }
            }
    }

    private func refreshQuickAccessDisplayTracking() {
        let screens = NSScreen.screens
        // With one display left, keep tracking just long enough to bring back
        // cards whose display was disconnected.
        let needsReanchor = screens.count == 1
            && quickAccessWindows.contains { $0.targetScreen.displayID != screens[0].displayID }
        guard settings.quickAccessFollowsPointer, !quickAccessWindows.isEmpty,
              screens.count > 1 || needsReanchor else {
            quickAccessDisplayTimer?.invalidate()
            quickAccessDisplayTimer = nil
            return
        }
        guard quickAccessDisplayTimer == nil else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            let shouldRepeat = MainActor.assumeIsolated {
                guard let self else { return false }
                self.updateQuickAccessDisplay()
                return true
            }
            if !shouldRepeat {
                timer.invalidate()
            }
        }
        timer.tolerance = 0.05
        quickAccessDisplayTimer = timer
    }

    private func reanchorQuickAccess() {
        let screens = NSScreen.screens
        guard let fallback = NSScreen.main ?? screens.first else { return }
        for card in quickAccessWindows {
            let screen = screens.first { $0.displayID == card.targetScreen.displayID } ?? fallback
            card.retarget(screen)
        }
        restackQuickAccessWindows(animated: false)
    }

    private func stopTrackingQuickAccessDisplay() {
        quickAccessPages.removeAll()
        quickAccessDisplayChanges = nil
        quickAccessDisplayTimer?.invalidate()
        quickAccessDisplayTimer = nil
    }

    private func updateQuickAccessDisplay() {
        guard settings.quickAccessFollowsPointer,
              !isCaptureSelectionActive,
              NSEvent.pressedMouseButtons == 0,
              quickAccessWindows.allSatisfy(\.canFollowPointer) else { return }

        let screens = NSScreen.screens
        guard let destinationID = QuickAccessStackGeometry.destinationDisplayID(
            for: pointerLocation(),
            displays: screens.map { ($0.displayID, $0.frame) },
            currentDisplayIDs: quickAccessWindows.map { $0.targetScreen.displayID }
        ), let destination = screens.first(where: { $0.displayID == destinationID }) else { return }
        quickAccessWindows.forEach { $0.retarget(destination) }
        quickAccessPages[destinationID] = 0
        restackQuickAccessWindows(animated: false)
        if screens.count == 1 {
            refreshQuickAccessDisplayTracking()
        }
    }

    private func pageCapacity(for card: QuickAccessWindow) -> Int {
        QuickAccessStackGeometry.pageCapacity(
            visibleHeight: card.targetScreen.visibleFrame.height, cardHeight: card.cardSize.panelSize.height
        )
    }

    private func restackQuickAccessWindows(excluding newCard: QuickAccessWindow? = nil, animated: Bool = true) {
        let groups = Dictionary(grouping: quickAccessWindows) { $0.targetScreen.displayID }
        quickAccessPages = quickAccessPages.filter { groups[$0.key] != nil }
        for (id, windows) in groups {
            guard let first = windows.first else { continue }
            let page = QuickAccessStackGeometry.page(
                count: windows.count, capacity: pageCapacity(for: first), requested: quickAccessPages[id] ?? 0
            )
            quickAccessPages[id] = page.index
            for (i, card) in windows.enumerated() {
                card.page.index = page.index
                card.page.count = i == page.range.last ? page.total : 1
                card.page.navigate = { [weak self] index in
                    self?.quickAccessPages[id] = index
                    self?.restackQuickAccessWindows(animated: false)
                }
                guard page.range.contains(i) else {
                    card.setOffPage(true)
                    continue
                }
                if isQuickAccessCollapsed {
                    card.collapse(to: QuickAccessWindow.integralOriginFrame(QuickAccessStackGeometry.collapsedFrame(
                        position: settings.quickAccessPosition,
                        screenFrame: card.targetScreen.frame,
                        visibleFrame: card.targetScreen.visibleFrame,
                        windowSize: card.cardSize.panelSize,
                        peekHeight: QuickAccessWindow.collapsedPeekHeight
                    )))
                } else if animated && !card.isOffPage {
                    card.repositionForStack(index: i - page.range.lowerBound, count: page.range.count, animated: card !== newCard)
                } else {
                    card.moveToDisplay(card.targetScreen, index: i - page.range.lowerBound, count: page.range.count)
                }
                card.setOffPage(false)
            }
        }
    }

    func openAnnotationEditor(
        _ result: CaptureResult,
        anchorScreen: NSScreen? = nil,
        openedFileURL: URL? = nil, isCapture: Bool = true, entryID: UUID? = nil
    ) {
        let screen = anchorScreen ?? screenFor(result: result)

        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = nil
        // Keep the parent ticket for upload validation even if Quick Access
        // outlives its row. A missing source cannot authorize a new agent copy.
        var sourceDeleted = false
        let edit = entryID.flatMap { id in
            historyCoordinator?.beginAnnotationEdit(id: id, onMissing: { sourceDeleted = true })
        }
        let includeAnnotations = isCapture && (edit != nil || historyCoordinator?.recordsAnnotations == true)
        let sequence = includeAnnotations && edit == nil ? HistoryExportSequence() : nil
        let localLongCapture = isCapture && entryID == nil && result.longCaptureSource != nil
            ? historyCoordinator.map { HistoryCoordinator.ImageEditSession(history: $0) } : nil
        let record: (AnnotationExport) -> Void = { [weak self] export in
            guard isCapture, !sourceDeleted else { return }
            if let localLongCapture, localLongCapture.usesLocalHistory(snapshot: export.snapshot) {
                localLongCapture.saveLongCapture(result.replacingImage(export.renderedImage))
            } else {
                self?.recordEditorExport(export, from: result, edit: edit, sequence: sequence)
            }
        }
        let source = entryID.flatMap { historyCoordinator?.uploadHandle(for: $0) }
            ?? localLongCapture.flatMap { historyCoordinator?.uploadHandle(for: $0.id).draft() }
        let transfers = EditorUploads(source: source ?? .init())
        let window = AnnotationEditorWindow(
            image: result.image,
            anchorScreen: screen,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            captureDate: result.timestamp,
            pixelScale: result.pixelScale,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            includeAnnotations: includeAnnotations,
            transfers: transfers,
            onExternalExport: record,
            onCloseUnchanged: { [weak self] in
                if !sourceDeleted { self?.historyCoordinator?.closeUnchanged(edit) }
            },
            onSave: { [weak self] export in
                let rendered = export.renderedImage
                guard let self else { return false }
                if let openedFileURL {
                    let didSave = self.handleOpenedFileSave(
                        rendered,
                        originalURL: openedFileURL,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp
                    )
                    if didSave {
                        self.annotationWindow = nil
                    }
                    return didSave
                } else {
                    guard self.saveRenderedImage(
                        rendered,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp,
                        pixelScale: result.pixelScale
                    ) != nil else {
                        EditedImageUpload.showFailure(
                            String(localized: "Could not save the screenshot. Use Save As to choose another folder."),
                            editor: self.annotationWindow
                        )
                        return false
                    }
                    record(export)
                    self.annotationWindow = nil
                    return true
                }
            },
            onCopy: { [weak self] export in
                record(export)
                let rendered = export.renderedImage
                self?.copyRenderedImage(rendered, pixelScale: result.pixelScale)
                self?.annotationWindow = nil
            },
            onPin: { [weak self] export, anchor in
                record(export)
                let rendered = export.renderedImage
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp,
                    pixelScale: result.pixelScale
                )
                self?.annotationWindow = nil
            },
            onUpload: { [weak self] rendered in
                guard let self else { return false }
                return await self.uploadEditedImage(
                    rendered.renderedImage, from: result, editor: self.annotationWindow,
                    snapshot: rendered.snapshot, edit: edit, sourceDeleted: sourceDeleted,
                    isCapture: isCapture, sequence: sequence, localLongCapture: localLongCapture, handle: transfers.selected
                )
            },
            onClose: { [weak self] in
                self?.annotationWindow = nil
            }
        )
        annotationWindow = window
        if let historyCoordinator, let edit {
            historyCoordinator.showEditor(window, editing: edit)
        } else {
            window.show()
        }
    }

    private func openInlineAnnotationEditor(_ result: CaptureResult, anchorScreen: NSScreen? = nil) {
        let screen = anchorScreen ?? screenFor(result: result)
        guard result.mode == .area,
              let screen,
              openInlineAnnotationEditor(result, screen: screen) else {
            openAnnotationEditor(result, anchorScreen: screen)
            return
        }
    }

    private func openInlineAnnotationEditor(_ result: CaptureResult, screen: NSScreen) -> Bool {
        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: result.captureRect,
            screenHeight: screen.frame.height
        )
        guard screenLocalRect.width > 0,
              screenLocalRect.height > 0,
              CaptureDisplayGeometry.displayScale(
                imageSize: CGSize(width: result.image.width, height: result.image.height),
                screenRect: screenLocalRect
              ) != nil else {
            return false
        }

        annotationWindow?.close()
        annotationWindow = nil
        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = InlineAnnotationEditorWindow(
            image: result.image,
            screen: screen,
            screenLocalRect: screenLocalRect,
            includeAnnotations: historyCoordinator?.recordsAnnotations == true,
            onSave: { [weak self] export in
                self?.recordEditorExport(export, from: result)
                let rendered = export.renderedImage
                self?.saveRenderedImage(
                    rendered,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp,
                    pixelScale: result.pixelScale
                )
                self?.inlineAnnotationWindow = nil
            },
            onCopy: { [weak self] export in
                self?.recordEditorExport(export, from: result)
                let rendered = export.renderedImage
                self?.copyRenderedImage(rendered, pixelScale: result.pixelScale)
                self?.inlineAnnotationWindow = nil
            },
            onPin: { [weak self] export, anchor in
                self?.recordEditorExport(export, from: result)
                let rendered = export.renderedImage
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp,
                    pixelScale: result.pixelScale
                )
                self?.inlineAnnotationWindow = nil
            },
            onClose: { [weak self] in
                self?.inlineAnnotationWindow = nil
            }
        )
        inlineAnnotationWindow?.show()
        return true
    }

    /// Look up the NSScreen whose displayID matches the capture. Returns nil
    /// if the originating display is no longer connected (rare — user
    /// unplugged the monitor between capture and action).
    private func screenFor(result: CaptureResult) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == result.displayID }
    }

    private func anchorRect(for result: CaptureResult) -> CGRect {
        guard let screen = screenFor(result: result) else {
            return result.captureRect
        }
        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: result.captureRect,
            screenHeight: screen.frame.height
        )
        return globalRect(fromScreenLocalRect: screenLocalRect, screen: screen)
    }

    private func globalRect(fromScreenLocalRect rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(
            x: rect.origin.x + screen.frame.origin.x,
            y: rect.origin.y + screen.frame.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    /// If the currently-focused Quick Access panel can handle the Translate
    /// action, fire it and return true. Otherwise return false so the caller
    /// (a global shortcut handler) can fall through to its default behavior.
    ///
    /// This exists because the `KeyboardShortcuts` package registers a
    /// SYSTEM-wide hotkey for the Capture & Translate shortcut, which always
    /// wins over a SwiftUI `.keyboardShortcut` attached to the Translate button
    /// in the Quick Access panel. Without this fall-through, pressing the
    /// global shortcut while hovering a Quick Access preview would trigger a
    /// fresh capture-and-translate flow instead of translating the capture the
    /// user was already looking at.
    @discardableResult
    func invokeQuickAccessTranslateIfKey() -> Bool {
        guard let key = NSApp.keyWindow as? QuickAccessWindow,
              quickAccessWindows.contains(where: { $0 === key }),
              let handler = key.onTranslate else {
            return false
        }
        handler()
        return true
    }

    private func pinToScreen(_ result: CaptureResult, anchor: CGRect) {
        pinRenderedImage(
            result.image,
            anchor: anchor,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp,
            pixelScale: result.pixelScale
        )
    }

    private func pinRenderedImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        pixelScale: CGFloat = 1,
        activatesApp: Bool = true
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            activatesApp: activatesApp,
            onCopy: { [weak self] in
                self?.copyRenderedScreenshotToClipboard(image, pixelScale: pixelScale)
            },
            onSave: { [weak self] in
                guard let self else { return }
                ScreenshotExport.save(
                    image, using: self.settings,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: pixelScale
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    var hasPins: Bool { !pinnedControllers.isEmpty }
    var arePinsHidden: Bool { !pinnedControllers.isEmpty && pinnedControllers.allSatisfy(\.isHidden) }

    /// Hides every pin if any is showing, otherwise shows them all again.
    func togglePinsVisibility() {
        let hide = !arePinsHidden
        pinnedControllers.forEach { $0.setHidden(hide) }
    }

    @ObservationIgnored lazy var editorPasteboard = NSPasteboard.general

    private func copyRenderedScreenshotToClipboard(_ image: CGImage, pixelScale: CGFloat) {
        let temporaryFileStore = QuickAccessDragFileStore()
        ScreenshotClipboard.copy(
            image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pixelScale: pixelScale,
            pasteboard: editorPasteboard
        ) {
            try temporaryFileStore.fileURL(
                for: image,
                id: UUID(),
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate,
                pixelScale: pixelScale
            )
        }
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ result: CaptureResult,
        entryID: UUID,
        preferredFile: SavedScreenshotFile? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let temporaryFileStore = QuickAccessDragFileStore()
        return ScreenshotClipboard.copy(
            result.image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pixelScale: result.pixelScale,
            pasteboard: pasteboard
        ) {
            if let url = preferredFile?.currentURL { return url }
            return try temporaryFileStore.fileURL(
                for: result.image,
                id: entryID,
                output: self.settings.screenshotOutputOptions,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: self.settings.screenshotFilenameTemplate,
                pixelScale: result.pixelScale
            )
        }
    }

    @discardableResult
    func applyDefaultPostCaptureActions(
        _ result: CaptureResult,
        entryID: UUID,
        pasteboard: NSPasteboard = .general
    ) -> SavedScreenshotFile? {
        if settings.screenshotAutoCopy,
           settings.screenshotClipboardContent == .image {
            copyScreenshotToClipboard(
                result,
                entryID: entryID,
                pasteboard: pasteboard
            )
        }
        let savedFile = settings.screenshotAutoSave
            ? saveImageToFile(result)
            : nil
        if settings.screenshotAutoCopy,
           settings.screenshotClipboardContent == .filePath {
            copyScreenshotToClipboard(
                result,
                entryID: entryID,
                preferredFile: savedFile,
                pasteboard: pasteboard
            )
        }
        return savedFile
    }

    @discardableResult
    private func saveImageToFile(_ result: CaptureResult) -> SavedScreenshotFile? {
        ScreenshotExport.save(
            result.image, using: settings,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp,
            pixelScale: result.pixelScale
        )
    }

    @discardableResult
    private func saveRenderedImage(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        pixelScale: CGFloat
    ) -> URL? {
        ScreenshotExport.save(
            image, using: settings,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            date: date,
            pixelScale: pixelScale
        )?.currentURL
    }

    private func copyRenderedImage(_ image: CGImage, pixelScale: CGFloat) {
        copyRenderedScreenshotToClipboard(image, pixelScale: pixelScale)
    }

    func recordEditorExport(
        _ export: AnnotationExport, from result: CaptureResult,
        edit: HistoryEdit? = nil, sequence: HistoryExportSequence? = nil
    ) {
        guard let historyCoordinator, historyCoordinator.recordsAnnotations, let snapshot = export.snapshot else { return }
        if let edit {
            historyCoordinator.recordExport(export, for: edit)
        } else {
            historyCoordinator.saveCapture(
                result: result.replacingImage(export.renderedImage), snapshot: snapshot, sequence: sequence
            )
        }
    }

    private func saveRenderedAllInOneCaptureToHistory(
        export: AnnotationExport,
        rect: CGRect,
        screen: NSScreen,
        sourceApp: SourceApplication?, date: Date
    ) {
        historyCoordinator?.saveCapture(
            result: renderedAllInOneResult(image: export.renderedImage, rect: rect, screen: screen,
                                           sourceApp: sourceApp, date: date),
            snapshot: export.snapshot, eligible: export.snapshot != nil
        )
    }

    private func renderedAllInOneResult(
        image: CGImage,
        rect: CGRect,
        screen: NSScreen,
        sourceApp: SourceApplication?, date: Date
    ) -> CaptureResult {
        let captureRect = CGRect(
            x: rect.origin.x,
            y: screen.frame.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: captureRect,
            appName: sourceApp?.name,
            appBundleIdentifier: sourceApp?.bundleIdentifier,
            timestamp: date, displayID: screen.displayID
        )
    }

    func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        toastWindow?.close()
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }

    // MARK: - Cloud Share Upload

    func performShareAfterCapture(result: CaptureResult, entryID: UUID, coord: ShareCoordinator) {
        let handle = historyCoordinator?.uploadHandle(for: entryID) ?? UploadRegistry.Handle()
        let output = settings.screenshotOutputOptions
        handle.start { [weak historyCoordinator] activity in
            do {
                return try await EditedImageUpload.upload(
                    result.image, pixelScale: result.pixelScale, output: output,
                    using: coord, progress: activity.report
                ) { url in
                    historyCoordinator?.setCloudURL(id: entryID, url: url.absoluteString)
                    Self.postNotification(
                        title: String(localized: "Cloud share ready"),
                        body: String(localized: "Link copied to clipboard.")
                    )
                }
            } catch {
                if let message = Self.uploadFailureMessage(error) {
                    Self.postNotification(title: String(localized: "Cloud share failed"), body: message)
                }
                throw error
            }
        }
    }

    /// The original capture keeps its own history entry, so the edited image gets a new
    /// one: a link to it must not end up on the original.
    func uploadEditedImage(
        _ image: CGImage, from result: CaptureResult, editor: NSWindow?,
        snapshot: AnnotationSnapshot? = nil, edit: HistoryEdit? = nil, sourceDeleted: Bool = false,
        isCapture: Bool = true, sequence: HistoryExportSequence? = nil,
        localLongCapture: HistoryCoordinator.ImageEditSession? = nil,
        handle: UploadRegistry.Handle = .init()
    ) async -> Bool {
        let previousExport = localLongCapture?.write
        guard let url = await EditedImageUpload.uploadFromEditor(
            image,
            pixelScale: result.pixelScale,
            output: settings.screenshotOutputOptions,
            using: shareCoordinator,
            networkPolicy: networkPolicy,
            editor: editor, handle: handle, session: localLongCapture
        ) else { return false }

        if let historyCoordinator {
            if let localLongCapture, localLongCapture.usesLocalHistory(snapshot: snapshot) {
                if localLongCapture.write == previousExport {
                    localLongCapture.saveLongCapture(result.replacingImage(image), cloudURL: url)
                }
                return true
            }
            if let edit, !sourceDeleted {
                historyCoordinator.recordExport(AnnotationExport(renderedImage: image, snapshot: snapshot), for: edit)
            }
            let entryID = historyCoordinator.saveCapture(
                result: result.replacingImage(image), snapshot: snapshot,
                eligible: isCapture && snapshot != nil, parent: edit, sequence: sequence
            )
            historyCoordinator.setCloudURL(id: entryID, url: url.absoluteString)
        }
        return true
    }

    private func logDiagnostic(_ message: String) {
        guard settings.diagnosticLoggingEnabled else { return }
        DiagnosticLogger.append(message, category: "Capture")
    }

    static func uploadFailureMessage(_ error: Error) -> String? {
        guard !Task.isCancelled, !(error is CancellationError),
              (error as? URLError)?.code != .cancelled else { return nil }
        if case ExportError.cancelled = error { return nil }
        if let error = error as? ShareError { return humanizeShareError(error) }
        return error.localizedDescription
    }

    static func humanizeShareError(_ err: ShareError) -> String {
        switch err {
        case .invalidCredentials:
            return String(localized: "Cloud credentials are invalid.")
        case .network(let underlying):
            return String(localized: "Network error: \(underlying)")
        case .quotaExceeded:
            return String(localized: "Cloud quota exceeded.")
        case .publicAccessUnreachable:
            return String(localized: "Upload OK but public URL unreachable.")
        case .invalidURLPrefix(let reason):
            return String(localized: "Invalid URL prefix: \(reason)")
        case .notConfigured:
            return String(localized: "Cloud Share is not configured.")
        case .offline:
            return String(localized: "Cloud Share is disabled in Offline Mode.")
        case .unknown(let detail):
            return detail
        }
    }

    /// Background agent requests must not open a system authorization dialog.
    static func postNotification(title: String, body: String) {
        @Sendable func deliver() {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { deliver() }
        }
    }

    // MARK: - Synchronous Display Capture

    /// Synchronously capture a display using CGDisplayCreateImage.
    /// Deprecated in macOS 14+ but still functional — loaded via dlsym
    /// to bypass the compile-time unavailability annotation.
    /// Required for freeze-screen: must capture before any window appears.
    // Create rule: the image comes back +1, and a function pointer carries no
    // ownership annotation, so it must be taken as retained or it leaks along
    // with its display-sized IOSurface.
    private typealias CGDisplayCreateImageFunc = @convention(c) (CGDirectDisplayID) -> Unmanaged<CGImage>?

    private static let cgDisplayCreateImage: CGDisplayCreateImageFunc? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGDisplayCreateImage") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGDisplayCreateImageFunc.self)
    }()

    private static func syncCaptureDisplay(_ displayID: CGDirectDisplayID) -> CGImage? {
        cgDisplayCreateImage?(displayID)?.takeRetainedValue()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? CGMainDisplayID()
    }
}

private extension CaptureResult {
    func replacingImage(_ image: CGImage) -> CaptureResult {
        CaptureResult(image: image, mode: mode, captureRect: captureRect, windowName: windowName,
                      appName: appName, appBundleIdentifier: appBundleIdentifier, timestamp: timestamp,
                      displayID: displayID, pixelScale: pixelScale, longCaptureSource: longCaptureSource)
    }
}
