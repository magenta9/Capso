// App/Sources/Capture/CaptureCoordinator.swift
import AppKit
import CoreImage
import Darwin
import Observation
import os
import UniformTypeIdentifiers
import UserNotifications
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit

@MainActor
@Observable
final class CaptureCoordinator {
    private let settings: AppSettings
    let capturePasteboard: NSPasteboard
    private let shouldReduceMotion: () -> Bool
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var pendingWindowToggle: Task<Void, Never>?
    private var isSelectionFlowStarting = false
    private var pendingSelectionWorkItem: DispatchWorkItem?
    private var pendingSelectionTask: Task<Void, Never>?
    private var windowEnumerationTask: Task<Void, Never>?
    private var selectionGeneration: UInt64 = 0
    private var clipboardWrite: ClipboardWriteRequest?
    @ObservationIgnored private var clipboardPinTask: Task<Void, Never>?
    @ObservationIgnored private var clipboardPinGeneration: UInt64 = 0
    @ObservationIgnored private var hidePendingClipboardPin = false
    @ObservationIgnored private var clipboardPinsAwaitingFirstShow = Set<UUID>()
    @ObservationIgnored private var clipboardEditTask: Task<Void, Never>?
    @ObservationIgnored private var clipboardEditGeneration: UInt64 = 0
    let previewStack: CaptureResultStack
    var quickAccessWindows: [QuickAccessWindow] {
        previewStack.panels.compactMap { $0 as? QuickAccessWindow }
    }
    @ObservationIgnored private var quickAccessHideCommitTask: Task<Void, Never>?
    @ObservationIgnored private var quickAccessHideCommitGeneration: UInt64 = 0
    let screenshotHistory = ScreenshotHistory()
    /// Maximum previews kept on-screen. Oldest is evicted when exceeded.
    private let maxQuickAccessStackSize = 5
    private var quickAccessPreviewWindow: QuickAccessPreviewWindow?
    private(set) var annotationWindow: AnnotationEditorWindow?
    private enum EditorID: Hashable {
        case history(UUID, exportID: UUID, generation: UInt64)
        case draft(UUID)
    }
    @ObservationIgnored private var annotationEditors: [EditorID: AnnotationEditorWindow] = [:]
    @ObservationIgnored var presentAnnotationEditor: (AnnotationEditorWindow) -> Void = { $0.show() }
    private var allInOneToolbarWindow: CaptureAllInOneToolbarWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    /// Opaque freeze-screen windows (one per display) that replace the live desktop
    private var freezeWindows: [NSWindow] = []
    /// Frozen full-display screenshots currently backing `freezeWindows` (keyed by display ID).
    private var activeFrozenImagesByDisplayID: [CGDirectDisplayID: CGImage] = [:]
    @ObservationIgnored private var selectionSnapSession: SelectionSnapSession?
    /// Passive 0.38-alpha dimming overlays kept on non-active displays while All-in-One is active.
    private var secondaryDimWindows: [NSWindow] = []
    @ObservationIgnored private var needsOverlayDismissCommitWait = false
    private enum ScrollOutputAction {
        case done
        case annotate
        case copy
        case savePNG
    }

    private var scrollCaptureController: ScrollCaptureController?
    private var pendingScrollOutputAction: ScrollOutputAction = .done
    private(set) var longCaptureOverlay: LongCaptureOverlay?
    private(set) var captureStageController: CaptureStageController?
    @ObservationIgnored var captureLiveDisplaySnapshot: @MainActor (NSScreen) -> CGImage? = { screen in
        CaptureCoordinator.syncCaptureDisplay(screen.displayID)
    }
    @ObservationIgnored var snapshotWindowSnapCandidates: @MainActor () -> [WindowInfo] = {
        ContentEnumerator.windowsSnapshot()
    }
    @ObservationIgnored var makeScrollCaptureController: (ScrollCaptureConfig) -> ScrollCaptureController = {
        ScrollCaptureController(config: $0)
    }
    @ObservationIgnored var previewSavePresentation = SavePanelPresentation.live
    @ObservationIgnored var scheduleScrollUpdate: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { update in
        Task { @MainActor in update() }
    }
    private(set) var subtitleController: SubtitleCaptureController?
    private(set) var subtitleWindow: SubtitleCaptureWindow?
    private var isOpeningSubtitles = false
    private var isAllInOneActionInFlight = false
    private var isInAtomicWindowSwap = false
    private var selfTimerHUD: SelfTimerHUD?
    private var selfTimerReturnTask: Task<Void, Never>?
    private var selfTimerReturnToken: UInt64 = 0
    @ObservationIgnored var toastPresenter: ToastPresenter? = .shared
    private(set) var toastWindow: ToastWindow?

    var isCaptureSelectionActive: Bool {
        isSelectionFlowStarting
            || !overlayWindows.isEmpty
            || allInOneToolbarWindow != nil
            || selfTimerHUD != nil
            || selfTimerReturnTask != nil
            || longCaptureOverlay != nil
            || isOpeningSubtitles
    }

    struct LastCaptureMetadata: Equatable, Sendable {
        let mode: CaptureMode
        let captureRect: CGRect
        let pixelSize: CGSize
    }

    private(set) var lastCaptureMetadata: LastCaptureMetadata?
    weak var overlaySessionArbiter: OverlaySessionArbiter?
    private var arbiterHandle: OverlaySessionHandle?
    var ocrCoordinator: OCRCoordinator?
    var translationCoordinator: TranslationCoordinator?
    var recordingCoordinator: RecordingCoordinator?

    private func recordLastCaptureMetadata(for result: CaptureResult) {
        lastCaptureMetadata = LastCaptureMetadata(
            mode: result.mode,
            captureRect: result.captureRect,
            pixelSize: CGSize(width: result.image.width, height: result.image.height)
        )
    }

    /// Post-capture action override. When set, ignores Settings toggles.
    private(set) var pendingAction: PostCaptureAction = .default
    private var pendingSourceApplication: SourceApplication?

    struct SourceApplication: Equatable, Sendable {
        let name: String?
        let bundleIdentifier: String?
    }

    /// User's answer to the "Overwrite Original" / "Save as New Copy" prompt
    /// shown when saving a file opened from disk (see `handleOpenedFileSaveAsync`).
    enum OpenedImageSaveChoice {
        case overwrite
        case saveAsCopy
        case cancel
    }

    enum PostCaptureAction {
        case `default`    // Copy to clipboard + optional Show Preview / Auto Save
        case clipboard    // Copy to clipboard only, no preview
        case annotate     // Open the full annotation editor directly
        case ocr          // Open the OCR window directly
        case translate
        case pin          // Pin selected capture to screen
        case save         // Save to file only, no preview

        var playsShutterSound: Bool {
            switch self {
            case .annotate:
                false
            case .default, .clipboard, .ocr, .translate, .pin, .save:
                true
            }
        }

        // Text tools use transient input. An editor-first capture must never
        // publish its raw, potentially unredacted pixels before the user exports.
        var recordsScreenshot: Bool {
            switch self {
            case .default, .clipboard, .pin, .save: true
            case .annotate, .ocr, .translate: false
            }
        }

        /// The action a finished capture runs. With "Open Editor After
        /// Capture" on, a regular capture opens the editor instead of the
        /// usual flow, exactly like Capture Area & Annotate: no Quick Access,
        /// auto-copy or auto-save of the raw image, so nothing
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
        capturePasteboard: NSPasteboard = .general,
        pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        shouldReduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.settings = settings
        self.capturePasteboard = capturePasteboard
        self.shouldReduceMotion = shouldReduceMotion
        previewStack = CaptureResultStack(settings: settings, pointerLocation: pointerLocation)
        previewStack.isSelecting = { [weak self] in self?.isCaptureSelectionActive ?? false }
    }

    private func rememberSourceApplication() {
        pendingSourceApplication = currentSourceApplication()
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

    private func captureResult(_ result: CaptureResult, applying source: SourceApplication?) -> CaptureResult {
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
            pixelScale: result.pixelScale
        )
    }

    private func captureResultWithPendingSource(_ result: CaptureResult) -> CaptureResult {
        defer { pendingSourceApplication = nil }
        return captureResult(result, applying: pendingSourceApplication)
    }

    struct CaptureMetadataSnapshot: Equatable {
        let action: PostCaptureAction
        let sourceApplication: SourceApplication?
        let automatedCaptureDeadline: Date?

        func withAction(_ action: PostCaptureAction) -> Self {
            Self(action: action, sourceApplication: sourceApplication, automatedCaptureDeadline: automatedCaptureDeadline)
        }
    }

    /// Captures and resets capture-specific pending state synchronously before
    /// an async capture suspends, so a concurrent shortcut cannot have its
    /// `pendingAction` or `pendingSourceApplication` consumed or overwritten.
    func takeCaptureMetadataSnapshot(sourceApplication: SourceApplication? = nil) -> CaptureMetadataSnapshot {
        let snapshot = CaptureMetadataSnapshot(
            action: pendingAction,
            sourceApplication: sourceApplication ?? pendingSourceApplication ?? currentSourceApplication(),
            automatedCaptureDeadline: automatedCaptureDeadline
        )
        pendingAction = .default
        pendingSourceApplication = nil
        automatedCaptureDeadline = nil
        return snapshot
    }

    nonisolated static func shouldApplyTimestamp(
        for action: PostCaptureAction,
        options: ScreenshotTimestampOptions
    ) -> Bool {
        action != .ocr && action != .translate && options.isEnabled
    }

    nonisolated static func replacingImage(
        _ result: CaptureResult,
        with image: CGImage
    ) -> CaptureResult {
        CaptureResult(
            image: image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName,
            appBundleIdentifier: result.appBundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID,
            pixelScale: result.pixelScale
        )
    }

    nonisolated private static func timestampedResultIfNeeded(
        _ result: CaptureResult,
        options: ScreenshotTimestampOptions
    ) -> CaptureResult {
        guard options.isEnabled,
              let image = ScreenshotTimestampRenderer.render(
                image: result.image,
                date: result.timestamp,
                options: options
              ) else {
            return result
        }

        return replacingImage(result, with: image)
    }

    nonisolated private static func beautifiedResultIfNeeded(
        _ result: CaptureResult,
        style: BeautifySettings?
    ) -> (output: CaptureResult, failed: Bool) {
        guard let style else { return (result, false) }
        guard let image = BeautifyRenderer.render(image: result.image, settings: style) else { return (result, true) }
        return (replacingImage(result, with: image), false)
    }

    func resolvedBeautifyStyle(for action: PostCaptureAction) -> BeautifySettings? {
        // Editors start from the plain capture so Beautify stays adjustable there.
        guard settings.autoBeautifyScreenshots,
              ![.pin, .ocr, .translate, .annotate].contains(action) else { return nil }
        var style = BeautifySettings.saved(settings: settings)
        style.isEnabled = true
        return style.resolvedForBackgroundRendering()
    }

    private func showBeautifyWarning(for result: CaptureResult) {
        showToast(
            String(localized: "Could not apply Beautify. Using the screenshot without it."),
            icon: "exclamationmark.triangle", iconColor: .recoveryWarning, screen: screenFor(result: result)
        )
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

    func pinFromClipboard(
        pasteboard: NSPasteboard = .general,
        render: @escaping @MainActor (NSPasteboard, CGRect?) async -> ClipboardPinContentResult = {
            await ClipboardPinContentReader.renderAsync(from: $0, visibleFrame: $1)
        }
    ) {
        clipboardPinTask?.cancel()
        clipboardPinGeneration &+= 1
        // An explicit pin starts visible even if earlier pins are currently hidden.
        hidePendingClipboardPin = false
        let generation = clipboardPinGeneration
        let screen = NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        } ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame
        let anchorFrame = screen?.frame
        nonisolated(unsafe) let targetPasteboard = pasteboard

        clipboardPinTask = Task { @MainActor [weak self] in
            let result = await render(targetPasteboard, visibleFrame)
            guard !Task.isCancelled, let self, self.clipboardPinGeneration == generation else { return }
            self.clipboardPinTask = nil
            switch result {
            case let .image(image):
                self.pinRenderedImage(
                    image,
                    anchor: anchorFrame,
                    sourceAppName: String(localized: "Clipboard"),
                    activatesApp: false,
                    initiallyHidden: self.hidePendingClipboardPin
                )
            case .tooLarge:
                self.showToast(
                    String(localized: "Clipboard content is too large to pin"),
                    icon: "exclamationmark.triangle",
                    iconColor: .recoveryWarning
                )
            case .unsupported:
                self.showToast(
                    String(localized: "No supported content found on clipboard"),
                    icon: "doc.on.clipboard",
                    iconColor: .systemYellow
                )
            }
        }
    }

    func editClipboardImage(pasteboard: NSPasteboard = .general) {
        clipboardEditTask?.cancel()
        clipboardEditGeneration &+= 1
        let generation = clipboardEditGeneration
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        nonisolated(unsafe) let targetPasteboard = pasteboard

        clipboardEditTask = Task { @MainActor [weak self] in
            let decoded = await ClipboardImageReader.imageForEditing(from: targetPasteboard)
            guard !Task.isCancelled, let self, self.clipboardEditGeneration == generation else { return }
            self.clipboardEditTask = nil
            guard let (image, pixelScale) = decoded else {
                self.showToast(
                    String(localized: "No image found on clipboard"),
                    icon: "photo.on.rectangle.angled",
                    iconColor: .systemYellow
                )
                return
            }

            let result = CaptureResult(
                image: image,
                mode: .area,
                captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                appName: String(localized: "Clipboard"),
                displayID: screen?.displayID ?? CGMainDisplayID(),
                pixelScale: pixelScale
            )
            self.openAnnotationEditor(result, anchorScreen: screen)
        }
    }

    func waitForClipboardTasksForTesting() async {
        await clipboardPinTask?.value
        await clipboardEditTask?.value
    }

    /// Test seam — injected by tests so no real NSOpenPanel appears.
    var openPanelURLsProvider: (() -> [URL])?

    var revealInFinder: (URL) -> Void = { url in
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @ObservationIgnored var readImageFile: @Sendable (URL) -> (image: CGImage, pixelScale: CGFloat)? = {
        ImageFileReader.imageForEditing(at: $0)
    }
    @ObservationIgnored private(set) var imageFileOpenTask: Task<Bool, Never>?

    /// Wait for the previous editor to open before starting the next batch.
    @discardableResult
    func openImageFiles(_ urls: [URL]) -> Task<Bool, Never> {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let task = Task { [weak self, previous = imageFileOpenTask, readImageFile] in
            _ = await previous?.value
            guard !urls.isEmpty, self != nil, !Task.isCancelled else { return false }
            let (count, opened) = await Task.detached(priority: .userInitiated) {
                let candidates = urls.filter(ImageFileReader.isSupported)
                var opened: (URL, CGImage, CGFloat)?
                for url in candidates {
                    if let (image, scale) = readImageFile(url) {
                        opened = (url, image, scale)
                        break
                    }
                }
                return (candidates.count, opened)
            }.value
            guard let self, !Task.isCancelled else { return false }
            guard let (url, image, pixelScale) = opened else {
                self.showToast(
                    String(localized: "Couldn't open image"),
                    icon: "photo.on.rectangle.angled",
                    iconColor: .systemYellow
                )
                return false
            }
            self.presentOpenedImage(image, pixelScale: pixelScale, url: url, screen: screen, candidateCount: count)
            return true
        }
        imageFileOpenTask = task
        return task
    }

    private func presentOpenedImage(
        _ image: CGImage, pixelScale: CGFloat, url: URL, screen: NSScreen?, candidateCount: Int
    ) {
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: url.deletingPathExtension().lastPathComponent,
            displayID: screen?.displayID ?? CGMainDisplayID(),
            pixelScale: pixelScale
        )

        if candidateCount > 1 {
            showToast(
                String(localized: "Opened 1 of \(candidateCount) images"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
        }

        openAnnotationEditor(result, anchorScreen: screen, openedFileURL: url)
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

    /// Test seam for verifying window-attached sheet presentation without showing a live modal sheet.
    var presentSaveChoiceSheet: ((NSAlert, NSWindow, @escaping @MainActor (NSApplication.ModalResponse) -> Void) -> Void)?

    private static func makeSaveChoiceAlert(for url: URL) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Save changes to \"\(url.lastPathComponent)\"?")
        alert.informativeText = String(localized: "You can overwrite the original file or save your annotations as a new file.")
        alert.addButton(withTitle: String(localized: "Save as New Copy"))
        alert.addButton(withTitle: String(localized: "Overwrite Original"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert
    }

    private static func saveChoice(for response: NSApplication.ModalResponse) -> OpenedImageSaveChoice {
        switch response {
        case .alertFirstButtonReturn:
            return .saveAsCopy
        case .alertSecondButtonReturn:
            return .overwrite
        default:
            return .cancel
        }
    }

    func resolveSaveChoiceHostWindow(for overwriteState: OverwriteOperationState) -> NSWindow? {
        if let editorWindow = overwriteState.editorWindow {
            return (editorWindow.isVisible || presentSaveChoiceSheet != nil) ? editorWindow : nil
        }
        if let annotationWindow,
           annotationWindow.isVisible || presentSaveChoiceSheet != nil {
            return annotationWindow
        }
        if let activeWindow = NSApp.keyWindow ?? NSApp.mainWindow,
           activeWindow.isVisible,
           activeWindow.attachedSheet == nil,
           !(activeWindow is ToastWindow) {
            return activeWindow
        }
        return NSApp.windows.first { window in
            window.isVisible
                && window.canBecomeKey
                && window.attachedSheet == nil
                && !(window is ToastWindow)
        }
    }

    private func promptSaveChoice(
        for url: URL,
        hostWindow: NSWindow,
        completion: @escaping @MainActor (OpenedImageSaveChoice) -> Void
    ) {
        let alert = Self.makeSaveChoiceAlert(for: url)
        NSApp.activate(ignoringOtherApps: true)
        if let presentSaveChoiceSheet {
            presentSaveChoiceSheet(alert, hostWindow) { response in
                completion(Self.saveChoice(for: response))
            }
        } else {
            alert.beginSheetModal(for: hostWindow) { response in
                MainActor.assumeIsolated {
                    completion(Self.saveChoice(for: response))
                }
            }
        }
    }

    private func promptSaveChoiceModalFallback(for url: URL) -> OpenedImageSaveChoice {
        // Never block the app with a raw `NSAlert.runModal()` when no window is available
        // to host a sheet; preserve the original file by saving a copy and notifying via toast.
        showToast(
            String(localized: "Save as New Copy"),
            icon: "square.and.arrow.down",
            iconColor: .systemGreen
        )
        return .saveAsCopy
    }

    @MainActor
    final class OverwriteOperationState {
        var isOverwriting = false
        var isSavingCopy = false
        var isPromptingSaveChoice = false
        weak var editorWindow: AnnotationEditorWindow?
    }

    /// Asynchronous opened-file save used by interactive editor actions so
    /// image encoding and atomic writes never block the main thread.
    ///
    /// Always returns `false` because opened-file saves either present a
    /// window-attached confirmation sheet or run disk encoding/writing
    /// asynchronously (`.overwrite` and `.saveAsCopy`), keeping the editor
    /// open and locked until persistence finishes, then invoking
    /// `onOverwriteCompleted` on `@MainActor` with `true` when the editor can
    /// close (or `false` on write/encoding failure, leaving the editor open).
    @discardableResult
    func handleOpenedFileSaveAsync(
        _ rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        overwriteState: OverwriteOperationState = OverwriteOperationState(),
        onOverwriteCompleted: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        guard !overwriteState.isOverwriting, !overwriteState.isSavingCopy, !overwriteState.isPromptingSaveChoice else {
            return false
        }

        switch settings.openedImageSaveBehavior {
        case .overwrite:
            return applyOpenedFileSaveChoice(
                .overwrite,
                rendered: rendered,
                originalURL: originalURL,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                overwriteState: overwriteState,
                holdsExternalSaveLock: false,
                onOverwriteCompleted: onOverwriteCompleted
            )
        case .copy:
            return applyOpenedFileSaveChoice(
                .saveAsCopy,
                rendered: rendered,
                originalURL: originalURL,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                overwriteState: overwriteState,
                holdsExternalSaveLock: false,
                onOverwriteCompleted: onOverwriteCompleted
            )
        case .ask:
            if let saveChoicePrompt {
                return applyOpenedFileSaveChoice(
                    saveChoicePrompt(originalURL),
                    rendered: rendered,
                    originalURL: originalURL,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    overwriteState: overwriteState,
                    holdsExternalSaveLock: false,
                    onOverwriteCompleted: onOverwriteCompleted
                )
            }

            if let hostWindow = resolveSaveChoiceHostWindow(for: overwriteState) {
                guard hostWindow.attachedSheet == nil else { return false }
                overwriteState.isPromptingSaveChoice = true
                overwriteState.editorWindow?.beginExternalSave()
                promptSaveChoice(for: originalURL, hostWindow: hostWindow) { [weak self] choice in
                    overwriteState.isPromptingSaveChoice = false
                    guard let self else {
                        overwriteState.editorWindow?.endExternalSave()
                        return
                    }
                    _ = self.applyOpenedFileSaveChoice(
                        choice,
                        rendered: rendered,
                        originalURL: originalURL,
                        sourceAppName: sourceAppName,
                        sourceWindowTitle: sourceWindowTitle,
                        date: date,
                        overwriteState: overwriteState,
                        holdsExternalSaveLock: true,
                        onOverwriteCompleted: onOverwriteCompleted
                    )
                }
                return false
            }

            return applyOpenedFileSaveChoice(
                promptSaveChoiceModalFallback(for: originalURL),
                rendered: rendered,
                originalURL: originalURL,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                overwriteState: overwriteState,
                holdsExternalSaveLock: false,
                onOverwriteCompleted: onOverwriteCompleted
            )
        }
    }

    private func applyOpenedFileSaveChoice(
        _ choice: OpenedImageSaveChoice,
        rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        overwriteState: OverwriteOperationState,
        holdsExternalSaveLock: Bool,
        onOverwriteCompleted: (@MainActor (Bool) -> Void)?
    ) -> Bool {
        switch choice {
        case .overwrite:
            overwriteState.isOverwriting = true
            if !holdsExternalSaveLock {
                overwriteState.editorWindow?.beginExternalSave()
            }
            overwriteOriginalFileAsync(rendered, at: originalURL) { didOverwrite in
                overwriteState.isOverwriting = false
                overwriteState.editorWindow?.endExternalSave()
                onOverwriteCompleted?(didOverwrite)
            }
            return false
        case .saveAsCopy:
            overwriteState.isSavingCopy = true
            if !holdsExternalSaveLock {
                overwriteState.editorWindow?.beginExternalSave()
            }
            saveRenderedImageAsync(
                rendered,
                sourceAppName: sourceAppName,
                sourceWindowTitle: sourceWindowTitle,
                date: date,
                pixelScale: ImagePixelScale.ofImageFile(at: originalURL)
            ) { file in
                overwriteState.isSavingCopy = false
                overwriteState.editorWindow?.endExternalSave()
                onOverwriteCompleted?(file != nil)
            }
            return false
        case .cancel:
            if holdsExternalSaveLock {
                overwriteState.editorWindow?.endExternalSave()
            }
            return false
        }
    }

    private func overwriteOriginalFileAsync(
        _ rendered: CGImage,
        at url: URL,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        Task { @MainActor [weak self] in
            let didOverwrite = await Task.detached(priority: .userInitiated) {
                Self.encodeAndOverwriteOriginalFile(rendered, at: url)
            }.value
            if !didOverwrite {
                self?.showToast(
                    String(localized: "Couldn't overwrite file"),
                    icon: "exclamationmark.triangle",
                    iconColor: .recoveryWarning
                )
            }
            completion?(didOverwrite)
        }
    }

    nonisolated private static func encodeAndOverwriteOriginalFile(_ rendered: CGImage, at url: URL) -> Bool {
        guard let data = ImageFileWriter.data(from: rendered, matchingFormatOf: url) else {
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func captureAllInOne(launchedWith modifiers: NSEvent.ModifierFlags = []) {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        let launch = SelectionDragModifiers(launchedWith: modifiers)
        launch.observeLaunch()
        scheduleSelectionStart { [weak self] in
            self?.showFrozenAllInOneOverlay(launchedWith: launch)
        }
    }

    private func startAreaCapture(action: PostCaptureAction) {
        guard !isCaptureSelectionActive else { return }
        pendingAction = action
        isSelectionFlowStarting = true
        rememberSourceApplication()
        // Always freeze the screen first, then show the selection overlay on top
        // of the frozen backdrop. Freezing captures the current frame (including
        // any open dropdowns/popovers/menus) BEFORE the overlay takes key-window
        // status and dismisses that transient UI. See showFrozenOverlay().
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay()
        }
    }

    private func scheduleSelectionStart(_ action: @escaping () -> Void) {
        guard acquireCaptureOverlayArbiterSlot() else {
            isSelectionFlowStarting = false
            pendingAction = .default
            pendingSourceApplication = nil
            return
        }
        pendingSelectionWorkItem?.cancel()
        let workItem = DispatchWorkItem(block: action)
        pendingSelectionWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    @discardableResult
    private func acquireCaptureOverlayArbiterSlot() -> Bool {
        guard let overlaySessionArbiter else { return true }
        guard let handle = overlaySessionArbiter.acquire(
            keeping: arbiterHandle,
            kind: .capture,
            canYield: { [weak self] in self?.canYieldCaptureOverlaySession() ?? true },
            onPreempt: { [weak self] in self?.preemptActiveCaptureSession() }
        ) else {
            return false
        }
        arbiterHandle = handle
        return true
    }

    private func canYieldCaptureOverlaySession() -> Bool {
        if isAllInOneActionInFlight || isOpeningSubtitles { return false }
        if let annotationOverlay = allInOneToolbarWindow?.annotationOverlay {
            if annotationOverlay.hasUnsavedChanges
                || annotationOverlay.session?.isExporting == true
                || annotationOverlay.session?.isEditingText == true
                || annotationOverlay.session?.isConfirmingDiscard == true {
                return false
            }
        }
        if let overlay = longCaptureOverlay {
            if overlay.model.phase != .ready || overlay.model.isBusy { return false }
            if let liveSubtitles = overlay.model.subtitles, liveSubtitles.activity != .idle {
                return false
            }
        }
        return true
    }

    private func preemptActiveCaptureSession() {
        arbiterHandle = nil
        pendingSelectionWorkItem?.cancel()
        pendingSelectionWorkItem = nil
        pendingAction = .default
        pendingSourceApplication = nil
        ColorPanelLease.dismissIfOwnedByStage()
        cancelSelfTimerReturnTask()
        selfTimerHUD?.dismiss()
        selfTimerHUD = nil
        if let liveSubtitles = longCaptureOverlay?.model.subtitles {
            liveSubtitles.onClose = nil
            liveSubtitles.cancel()
            if subtitleController === liveSubtitles {
                subtitleController = nil
            }
        }
        pendingScrollOutputAction = .done
        scrollCaptureController?.cancel()
        scrollCaptureController = nil
        closeLongCaptureOverlay()
        dismissAllInOneSession()
        dismissOverlay()
    }

    private func releaseCaptureOverlayArbiter() {
        guard let handle = arbiterHandle else { return }
        arbiterHandle = nil
        overlaySessionArbiter?.release(handle)
    }

    private func releaseCaptureOverlayArbiterIfInactive() {
        guard !isCaptureSelectionActive else { return }
        releaseCaptureOverlayArbiter()
    }

    func markOverlayDismissNeedsCommitWait() {
        needsOverlayDismissCommitWait = true
    }

    func captureFullscreen() {
        let metadataSnapshot = takeCaptureMetadataSnapshot(sourceApplication: currentSourceApplication())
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
        let screenFrameSize = targetScreen?.frame.size ?? .zero
        settings.lastCaptureSelection = .fullscreen(screenID: displayID)

        Task {
            // Freeze the display BEFORE any focus change so open
            // dropdowns/popovers/menus are baked into the capture. CGDisplayCreateImage
            // does not include the cursor, so we draw it back onto the frozen frame
            // when the user has opted into cursor-inclusive screenshots.
            if let image = await self.withQuickAccessHidden({
                await Task.detached(priority: .userInitiated) {
                    Self.syncCaptureDisplay(displayID)
                }.value
            }) {
                let fullScreenRect = CGRect(origin: .zero, size: screenFrameSize)
                let cursorSnapshot = targetScreen.flatMap {
                    self.captureCursorSnapshotIfNeeded(
                        selectionRect: fullScreenRect,
                        screen: $0,
                        targetPixelSize: CGSize(width: image.width, height: image.height)
                    )
                }
                let outputImage: CGImage
                if let cursorSnapshot {
                    outputImage = await Task.detached(priority: .userInitiated) {
                        CaptureImageProcessing.compositeCursor(cursorSnapshot, onto: image)
                    }.value
                } else {
                    outputImage = image
                }
                let result = CaptureResult(
                    image: outputImage,
                    mode: .fullscreen,
                    captureRect: CGDisplayBounds(displayID),
                    displayID: displayID
                )
                self.handleCaptureResult(result, metadataSnapshot: metadataSnapshot)
                return
            }

            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureFullscreen(
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                self.handleCaptureResult(result, metadataSnapshot: metadataSnapshot)
            } catch {
                print("Fullscreen capture failed: \(error)")
            }
        }
    }

    func captureScrolling() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the live scrolling capture on the real desktop.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen, _ in
                self?.startScrollingCapture(rect: rect, screen: screen)
            }
        }
    }

    private func beginSubtitleRequest() -> Bool {
        guard !isCaptureSelectionActive else { return false }
        if let subtitleWindow, let screen = NSScreen.main {
            subtitleWindow.show(on: screen)
            return false
        }
        return subtitleController == nil
    }

    func captureSubtitles() {
        guard beginSubtitleRequest() else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { [weak self] rect, screen, frozenImage in
                self?.startSubtitleCapture(rect: rect, screen: screen, frozenImage: frozenImage)
            }
        }
    }

    func openSubtitleVideo() {
        guard beginSubtitleRequest() else { return }
        let open: @MainActor ([URL]) -> Void = { [weak self] urls in
            guard let url = urls.first, let screen = NSScreen.main else { return }
            self?.openSubtitles(.video(url), on: screen)
        }
        if let openPanelURLsProvider {
            open(openPanelURLsProvider())
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        SavePanelPresentation.presentOpenPanel(panel, completion: open)
    }

    private enum SubtitleInput {
        case screen(CGRect, CGImage?, SourceApplication?)
        case video(URL)
    }

    private func startSubtitleCapture(rect: CGRect, screen: NSScreen, frozenImage: CGImage?) {
        let app = pendingSourceApplication
        pendingSourceApplication = nil
        openSubtitles(.screen(rect, frozenImage, app), on: screen)
    }

    @discardableResult
    private func openSubtitles(
        _ input: SubtitleInput,
        on screen: NSScreen,
        replacingLongCaptureOverlay: LongCaptureOverlay? = nil,
        dismissOutgoing: (@MainActor () -> Void)? = nil
    ) -> Bool {
        if let replacingLongCaptureOverlay {
            guard longCaptureOverlay === replacingLongCaptureOverlay,
                  replacingLongCaptureOverlay.model.phase == .ready,
                  !replacingLongCaptureOverlay.model.isBusy else { return false }
        } else {
            guard longCaptureOverlay == nil else { return false }
        }
        guard !isOpeningSubtitles else { return false }
        if let subtitleWindow {
            subtitleWindow.show(on: screen)
            return false
        }
        guard subtitleController == nil else { return false }
        isOpeningSubtitles = true
        replacingLongCaptureOverlay?.model.setTransitioning(true)
        let expectedToolbar = allInOneToolbarWindow
        let transitionStage: CaptureStageController?
        let transitionToken: UInt64?
        if case .screen = input, let stage = captureStageController {
            transitionStage = stage
            transitionToken = stage.nextTransitionToken()
        } else {
            transitionStage = nil
            transitionToken = nil
        }

        let task = Task { @MainActor [weak self, weak replacingLongCaptureOverlay, weak expectedToolbar] in
            guard let self else { return }
            var didCommit = false
            defer {
                self.isOpeningSubtitles = false
                if !didCommit {
                    replacingLongCaptureOverlay?.model.setTransitioning(false)
                    if dismissOutgoing != nil, let expectedToolbar, self.allInOneToolbarWindow === expectedToolbar {
                        self.isAllInOneActionInFlight = false
                        expectedToolbar.setInteractionEnabled(true)
                    }
                    self.closeCaptureStageIfUnused()
                }
            }

            @MainActor func isStillValid() -> Bool {
                guard !Task.isCancelled, self.subtitleController == nil else { return false }
                if let transitionStage, let transitionToken, !transitionStage.isCurrent(token: transitionToken) {
                    return false
                }
                if let replacingLongCaptureOverlay {
                    guard self.longCaptureOverlay === replacingLongCaptureOverlay,
                          replacingLongCaptureOverlay.model.phase == .ready else { return false }
                } else if dismissOutgoing != nil {
                    guard self.allInOneToolbarWindow === expectedToolbar else { return false }
                }
                return true
            }

            do {
                let session: SubtitleSession
                var currentCaptureRect: CGRect
                let sourceApp: SourceApplication?
                let displayID = screen.displayID
                switch input {
                case .screen(let rect, let providedFrozenImage, let app):
                    let resolvedDisplayImage: CGImage?
                    if let providedFrozenImage {
                        resolvedDisplayImage = providedFrozenImage
                    } else {
                        resolvedDisplayImage = await self.withQuickAccessHidden {
                            self.captureLiveDisplaySnapshot(screen)
                        }
                    }
                    guard isStillValid() else { return }
                    let prepared = try await CaptureStageController.prepareSubtitleSelection(
                        rect: rect,
                        screenSize: screen.frame.size,
                        displayImage: resolvedDisplayImage
                    )
                    guard isStillValid() else { return }
                    currentCaptureRect = prepared.selection.captureRect
                    session = try await SubtitleSession(
                        source: .screen(displayID: displayID, selection: prepared.selection),
                        firstFrame: prepared.compactFirstFrame
                    )
                    guard isStillValid() else { return }
                    sourceApp = app
                case .video(let url):
                    session = try await SubtitleSession(source: .video(url: url))
                    guard isStillValid() else { return }
                    currentCaptureRect = .zero
                    sourceApp = nil
                }
                let controller = SubtitleCaptureController(session: session)
                controller.onClose = { [weak self, weak controller] in
                    guard let self, let controller, self.subtitleController === controller else { return }
                    if self.longCaptureOverlay?.model.subtitles === controller {
                        self.closeLongCaptureOverlay()
                    }
                    self.subtitleWindow = nil
                    self.subtitleController = nil
                }
                var pendingOutput: SubtitleDelivery?
                controller.onBeginExport = { [weak self, weak controller] output in
                    guard let self, let controller, self.subtitleController === controller else { return nil }
                    let delivery = self.beginSubtitleDelivery(
                        output, captureID: session.stack.revisionID, captureRect: currentCaptureRect
                    )
                    pendingOutput = delivery
                    guard case .png = output else { return nil }
                    return { [store = delivery.dragFileStore, id = delivery.captureID] image, file, data in
                        // Explicit subtitle PNGs are encoded at 1×, even on a Retina display.
                        store.recordSavedPNG(file, data: data, for: image, id: id, pixelScale: 1)
                    }
                }
                controller.onOutput = { [weak self, weak controller] export, _ in
                    guard let self, let controller, let delivery = pendingOutput else { throw CancellationError() }
                    pendingOutput = nil
                    let result = CaptureResult(
                        image: export.image, mode: .subtitles, captureRect: delivery.captureRect,
                        appName: sourceApp?.name, appBundleIdentifier: sourceApp?.bundleIdentifier,
                        timestamp: delivery.capturedAt, displayID: displayID
                    )
                    try await self.deliverSubtitle(
                        result, savedFile: export.savedFile, delivery: delivery, controller: controller
                    )
                }
                self.subtitleController = controller
                switch input {
                case .screen(_, _, let app):
                    let previousStageMode = self.activeStagingMode(on: screen)
                    let overlay = LongCaptureOverlay(
                        subtitles: controller,
                        transitionFromMode: previousStageMode != .subtitles ? previousStageMode : nil
                    )
                    var currentSelection = CaptureDisplayGeometry.screenLocalRect(
                        fromTopLeftCaptureRect: currentCaptureRect, screenHeight: screen.frame.height
                    )
                    let switchMetadata = CaptureMetadataSnapshot(
                        action: .default, sourceApplication: app, automatedCaptureDeadline: nil
                    )
                    let stage = self.ensureCaptureStage(
                        mode: .subtitles,
                        selectionRect: currentSelection,
                        screen: screen
                    )
                    overlay.model.onStart = { [weak stage] in
                        stage?.beginCapturing()
                    }
                    overlay.model.onSelectionChanged = { [weak self, weak controller, weak stage, weak overlay] updatedRect, isFinal in
                        guard let self,
                              let controller,
                              let stage,
                              let overlay,
                              self.subtitleController === controller,
                              self.longCaptureOverlay === overlay,
                              self.captureStageController === stage else { return }
                        currentSelection = updatedRect
                        stage.updateSelectionRect(updatedRect)
                        guard isFinal,
                              overlay.model.phase == .ready,
                              controller.activity == .idle,
                              controller.session.stack.strips.isEmpty else { return }
                        self.settings.lastCaptureSelection = .area(rect: updatedRect, screenID: screen.displayID)
                        overlay.model.setTransitioning(true)
                        let refreshToken = stage.nextTransitionToken()
                        let refreshTask = Task { @MainActor [weak self, weak controller, weak stage, weak overlay] in
                            defer { overlay?.model.setTransitioning(false) }
                            guard let self, let controller, let stage, let overlay else { return }
                            let snapshot = await self.withQuickAccessHidden {
                                self.captureLiveDisplaySnapshot(screen)
                            }
                            guard !Task.isCancelled,
                                  stage.isCurrent(token: refreshToken),
                                  overlay.model.phase == .ready,
                                  controller.activity == .idle,
                                  self.subtitleController === controller,
                                  self.longCaptureOverlay === overlay,
                                  controller.session.stack.strips.isEmpty else { return }
                            do {
                                let prepared = try await CaptureStageController.prepareSubtitleSelection(
                                    rect: updatedRect,
                                    screenSize: screen.frame.size,
                                    displayImage: snapshot
                                )
                                let source = SubtitleSource.screen(displayID: displayID, selection: prepared.selection)
                                try await controller.session.refreshScreenSelection(
                                    source: source,
                                    firstFrame: prepared.compactFirstFrame
                                )
                                guard !Task.isCancelled,
                                      stage.isCurrent(token: refreshToken),
                                      overlay.model.phase == .ready,
                                      controller.activity == .idle,
                                      self.subtitleController === controller,
                                      self.longCaptureOverlay === overlay,
                                      controller.session.stack.strips.isEmpty else { return }
                                currentCaptureRect = prepared.selection.captureRect
                            } catch {
                                // Keep the existing selection if cropping or live frame refresh fails.
                            }
                        }
                        stage.trackTransitionTask(refreshTask)
                    }
                    overlay.model.onSwitchMode = { [weak self, weak controller, weak overlay] targetMode in
                        guard let self,
                              let controller,
                              let overlay,
                              self.subtitleController === controller,
                              self.longCaptureOverlay === overlay else { return }
                        switch targetMode {
                        case .scroll:
                            let clamped = ScrollCaptureGeometry.clampedScreenLocalSelection(
                                selectionRect: currentSelection,
                                screenFrame: screen.frame,
                                visibleFrame: screen.visibleFrame
                            )
                            guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
                                NSSound.beep()
                                return
                            }
                            self.withAtomicWindowSwap {
                                self.teardownLongCaptureForStageSwitch(replacingSubtitleController: controller)
                                _ = self.startScrollingCapture(
                                    rect: currentSelection,
                                    screen: screen,
                                    metadataSnapshot: switchMetadata
                                )
                            }
                        case .still:
                            self.returnToStillStage(
                                screen: screen,
                                metadata: switchMetadata,
                                replacingOverlay: overlay,
                                replacingSubtitleController: controller
                            )
                        case .subtitles:
                            break
                        }
                    }
                    didCommit = true
                    self.withAtomicWindowSwap {
                        if let replacingLongCaptureOverlay, self.longCaptureOverlay === replacingLongCaptureOverlay {
                            self.teardownLongCaptureForStageSwitch(replacingSubtitleController: nil)
                        }
                        self.longCaptureOverlay = overlay
                        overlay.show(selectionRect: currentSelection, screen: screen)
                        dismissOutgoing?()
                    }
                case .video:
                    didCommit = true
                    let window = SubtitleCaptureWindow(controller: controller)
                    self.subtitleWindow = window
                    window.show(on: screen)
                }
            } catch is CancellationError {
                return
            } catch {
                self.showToast(error.localizedDescription, icon: "exclamationmark.triangle", iconColor: .recoveryWarning, screen: screen)
            }
        }
        transitionStage?.trackTransitionTask(task)
        return true
    }

    /// Self-timer area capture: pick area, show countdown HUD, then capture.
    /// Uses `settings.selfTimerDurationSeconds` as the delay.
    func captureAreaWithSelfTimer() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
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
        pendingSourceApplication = nil
        scheduleSelectionStart { [weak self] in
            self?.startFrozenWindowSelection()
        }
    }

    enum WindowEnumerationBudgetResult<Snapshot: Sendable>: Sendable {
        case completed(Snapshot)
        case failed
        case timedOut
    }

    private final class WindowEnumerationBudgetRace<Snapshot: Sendable>: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<WindowEnumerationBudgetResult<Snapshot>, Never>?
            var pendingResult: WindowEnumerationBudgetResult<Snapshot>?
            var isFinished = false
            var timeoutTask: Task<Void, Never>?
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())

        func attachContinuation(
            _ continuation: CheckedContinuation<WindowEnumerationBudgetResult<Snapshot>, Never>
        ) -> Bool {
            let immediate: WindowEnumerationBudgetResult<Snapshot>? = lock.withLock { state in
                if state.isFinished {
                    let result = state.pendingResult ?? .timedOut
                    state.pendingResult = nil
                    return result
                }
                state.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return false
            }
            return true
        }

        func setTimeoutTask(_ timeoutTask: Task<Void, Never>) {
            let shouldCancel = lock.withLock { state -> Bool in
                if state.isFinished {
                    return true
                }
                state.timeoutTask = timeoutTask
                return false
            }
            if shouldCancel {
                timeoutTask.cancel()
            }
        }

        func finish(with result: WindowEnumerationBudgetResult<Snapshot>) {
            let (continuation, timeoutTask): (
                CheckedContinuation<WindowEnumerationBudgetResult<Snapshot>, Never>?,
                Task<Void, Never>?
            ) = lock.withLock { state in
                guard !state.isFinished else { return (nil, nil) }
                state.isFinished = true
                let cont = state.continuation
                state.continuation = nil
                if cont == nil {
                    state.pendingResult = result
                }
                let timer = state.timeoutTask
                state.timeoutTask = nil
                return (cont, timer)
            }
            timeoutTask?.cancel()
            continuation?.resume(returning: result)
        }
    }

    nonisolated static func awaitWindowEnumeration<Snapshot: Sendable>(
        _ task: Task<Snapshot, Error>,
        budgetMilliseconds: Int = 120
    ) async -> WindowEnumerationBudgetResult<Snapshot> {
        if Task.isCancelled {
            return .timedOut
        }
        let race = WindowEnumerationBudgetRace<Snapshot>()
        let budget = max(budgetMilliseconds, 0)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.attachContinuation(continuation) else { return }

                Task.detached(priority: .userInitiated) {
                    do {
                        let windows = try await task.value
                        race.finish(with: .completed(windows))
                    } catch {
                        race.finish(with: .failed)
                    }
                }

                let timeoutTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(for: .milliseconds(budget))
                        race.finish(with: .timedOut)
                    } catch {
                        // Timer cancelled after enumeration completed or caller cancelled.
                    }
                }
                race.setTimeoutTask(timeoutTask)
            }
        } onCancel: {
            race.finish(with: .timedOut)
        }
    }

    private var quickAccessExclusionWindows: [NSWindow] {
        var windows: [NSWindow] = previewStack.panels
        windows += previewStack.panels.compactMap(\.activeTransitionWindow)
        windows += quickAccessWindows.compactMap(\.accessoryPanel)
        if let historyPanel = previewStack.historyPanel { windows.append(historyPanel) }
        return windows
    }

    private func startFrozenWindowSelection() {
        let generation = beginSelectionFlow()
        // Start enumerating windows concurrently in the background (no focus
        // change), while immediately freezing the screen and presenting the
        // window-selection overlay. Freezing MUST finish and show before the
        // overlay takes key status so open dropdowns/popovers stay intact in
        // the frozen frame.
        let initialQuickAccessIDs = Set(quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
        let enumerationTask = Task.detached(priority: .userInitiated) {
            try await ContentEnumerator.windows()
        }

        pendingSelectionTask = Task { @MainActor [weak self] in
            guard let self else {
                enumerationTask.cancel()
                return
            }
            var delayedWindowEnumeration = false
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                let budgetResult = await Self.awaitWindowEnumeration(enumerationTask)
                guard !Task.isCancelled, self.selectionGeneration == generation else {
                    enumerationTask.cancel()
                    return
                }

                switch budgetResult {
                case .completed(let enumeratedWindows):
                    let preExcluded = initialQuickAccessIDs
                        .union(self.quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
                    let filtered = enumeratedWindows.filter { !preExcluded.contains($0.id) }
                    guard !filtered.isEmpty else {
                        self.isSelectionFlowStarting = false
                        self.releaseCaptureOverlayArbiterIfInactive()
                        print("No windows found to capture")
                        return
                    }
                    NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                    self.presentFrozenOverlay(
                        frozenScreens: frozenScreens,
                        mode: .windowSelection(filtered),
                        areaSelected: nil
                    )
                    self.isSelectionFlowStarting = false

                case .failed:
                    self.isSelectionFlowStarting = false
                    self.releaseCaptureOverlayArbiterIfInactive()
                    print("Window enumeration failed")

                case .timedOut:
                    NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                    self.presentFrozenOverlay(
                        frozenScreens: frozenScreens,
                        mode: .windowSelection([]),
                        areaSelected: nil
                    )
                    self.isSelectionFlowStarting = false
                    delayedWindowEnumeration = true
                }
            }

            guard delayedWindowEnumeration,
                  !Task.isCancelled,
                  self.selectionGeneration == generation else {
                enumerationTask.cancel()
                return
            }

            let excludedIDs = initialQuickAccessIDs
                .union(self.overlayWindows.map { CGWindowID($0.windowNumber) })
                .union(self.freezeWindows.map { CGWindowID($0.windowNumber) })
                .union(self.quickAccessExclusionWindows.map { CGWindowID($0.windowNumber) })
            let targetOverlays = self.overlayWindows

            self.windowEnumerationTask = Task { @MainActor [weak self] in
                defer { enumerationTask.cancel() }
                do {
                    let windows = try await enumerationTask.value
                        .filter { !excludedIDs.contains($0.id) }
                    guard let self,
                          !Task.isCancelled,
                          self.selectionGeneration == generation else { return }
                    guard !windows.isEmpty else {
                        self.dismissOverlay()
                        print("No windows found to capture")
                        return
                    }
                    self.applyWindowSelectionCandidates(windows, to: targetOverlays)
                } catch {
                    guard let self,
                          !Task.isCancelled,
                          self.selectionGeneration == generation else { return }
                    self.dismissOverlay()
                    print("Window enumeration failed: \(error)")
                }
            }
        }
    }

    private func applyWindowSelectionCandidates(
        _ windows: [WindowInfo],
        to overlays: [CaptureOverlayWindow]
    ) {
        let mouseLocation = NSEvent.mouseLocation
        for overlay in overlays where overlay.isVisible {
            guard let overlayView = overlay.contentView as? CaptureOverlayView else { continue }
            overlayView.setMode(.windowSelection(windows))
            if overlay.frame.contains(mouseLocation) {
                let windowPoint = overlay.convertPoint(fromScreen: mouseLocation)
                if let moveEvent = NSEvent.mouseEvent(
                    with: .mouseMoved,
                    location: windowPoint,
                    modifierFlags: NSEvent.modifierFlags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: overlay.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 0,
                    pressure: 0
                ) {
                    overlayView.mouseMoved(with: moveEvent)
                }
            }
        }
    }

    private func beginSelectionFlow() -> UInt64 {
        selectionGeneration &+= 1
        pendingSelectionTask?.cancel()
        pendingSelectionTask = nil
        cancelSelfTimerReturnTask()
        windowEnumerationTask?.cancel()
        windowEnumerationTask = nil
        dismissSelectionOverlays()
        dismissFreezeWindows()
        dismissAllInOneToolbar()
        dismissSecondaryDimWindows()
        isSelectionFlowStarting = true
        return selectionGeneration
    }

    /// Replay the last area or fullscreen capture without showing the
    /// selection overlay. Bound to the user-assignable "Capture Previous
    /// Area" global shortcut. Silent no-op when nothing has been captured
    /// yet, or when the saved display is no longer connected.
    ///
    /// `pendingAction` is reset to `.default` on every branch so a previous
    /// `Capture Area & Annotate` (or any other mode-specific entry point)
    /// that left `pendingAction` non-default can't leak into the replay.
    /// Set by automation commands that capture with no on-screen step. A capture
    /// that completes before it expires posts a notification; a failed or
    /// skipped capture just lets it lapse.
    private var automatedCaptureDeadline: Date?

    func markNextCaptureAsAutomated() {
        automatedCaptureDeadline = Date().addingTimeInterval(10)
    }

    func replayLastCapture() {
        guard let selection = settings.lastCaptureSelection else { return }
        switch selection {
        case let .area(x, y, width, height, screenID):
            guard let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
                return
            }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            pendingAction = .default
            performAreaCapture(rect: rect, screen: screen)
        case let .fullscreen(screenID):
            pendingAction = .default
            Task {
                do {
                    let result = try await self.withQuickAccessHidden {
                        try await ScreenCaptureManager.captureFullscreen(
                            displayID: screenID,
                            showsCursor: self.settings.screenshotShowsCursor
                        )
                    }
                    handleCaptureResult(result)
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
        resettingSelectionFlow: Bool = true,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        if resettingSelectionFlow {
            dismissOverlay()
        } else {
            dismissSelectionOverlays()
            dismissFreezeWindows()
        }
        dismissAllInOneToolbar()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var newOverlays: [CaptureOverlayWindow] = []
        newOverlays.reserveCapacity(NSScreen.screens.count)
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: newOverlays.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self else { return }
                if let areaSelected {
                    self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self.withAtomicWindowSwap {
                        areaSelected(rect, screen, nil)
                        self.dismissOverlay(flush: false)
                    }
                } else if isScrollingCapture {
                    self.withAtomicWindowSwap {
                        self.startScrollingCapture(rect: rect, screen: screen)
                        self.dismissOverlay(flush: false)
                    }
                } else if let seconds = selfTimerSeconds {
                    self.withAtomicWindowSwap {
                        self.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
                        self.dismissOverlay(flush: false)
                    }
                } else {
                    self.dismissOverlay()
                    self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self.performAreaCapture(rect: rect, screen: screen)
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
            overlay.onCancelled = { [weak self] in
                self?.pendingSourceApplication = nil
                self?.dismissOverlay()
            }
            newOverlays.append(overlay)
        }
        for overlay in newOverlays {
            overlay.activate(mode: mode, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        CATransaction.commit()
        CATransaction.flush()

        if areaSelected == nil, !isScrollingCapture, selfTimerSeconds == nil {
            enableSpaceToggle()
        }
    }

    private func showFrozenAllInOneOverlay(launchedWith modifiers: SelectionDragModifiers) {
        let generation = beginSelectionFlow()
        let preparation = SmartSelectionPreparation(mode: settings.selectionSnapping, excluding: quickAccessExclusionWindows)
        pendingSelectionTask = Task { @MainActor [weak self] in
            defer { modifiers.finishLaunch(with: NSEvent.modifierFlags) }
            guard let self else {
                preparation.enumeration.cancel()
                return
            }
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                let budgetResult = await Self.awaitWindowEnumeration(preparation.enumeration)
                guard !Task.isCancelled, self.selectionGeneration == generation else { return }
                let preloadedCandidates: SelectionSnapWindows?
                switch budgetResult {
                case .completed(let windows):
                    preloadedCandidates = windows
                case .failed:
                    preloadedCandidates = SelectionSnapWindows(selectable: [])
                case .timedOut:
                    preloadedCandidates = nil
                }
                self.presentFrozenAllInOneOverlay(
                    frozenScreens: frozenScreens, preparation: preparation, modifiers: modifiers,
                    preloadedWindowSnapCandidates: preloadedCandidates
                )
                self.isSelectionFlowStarting = false
            }
            if Task.isCancelled || self.selectionGeneration != generation {
                preparation.enumeration.cancel()
            }
        }
    }

    private func presentFrozenAllInOneOverlay(
        frozenScreens: [(NSScreen, CGImage)],
        preparation: SmartSelectionPreparation,
        modifiers: SelectionDragModifiers,
        preloadedWindowSnapCandidates: SelectionSnapWindows?
    ) {
        let session = preparation.session(for: frozenScreens, modifiers: modifiers)
        guard frozenScreens.isEmpty || session != nil else {
            preparation.enumeration.cancel()
            pendingSourceApplication = nil
            dismissOverlay()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        showFreezeWindows(frozenScreens, flush: false)
        bindSelectionSnapSession(session)
        let overlays = makeSmartSelectionOverlays(
            screens: frozenScreens.isEmpty ? NSScreen.screens : frozenScreens.map(\.0),
            images: activeFrozenImagesByDisplayID, launchModifiers: modifiers
        )
        preparation.deliverWindows(
            to: selectionSnapSession, for: frozenScreens, preloaded: preloadedWindowSnapCandidates,
            excluding: freezeWindows + overlays + quickAccessExclusionWindows
        )
        activateSmartSelectionOverlays(overlays, fallbackCandidates: preloadedWindowSnapCandidates?.selectable)
        CATransaction.commit()
        CATransaction.flush()
    }

    private func bindSelectionSnapSession(_ session: SelectionSnapSession?) {
        selectionSnapSession = session
        session?.onInvalidation = { [weak self, weak session] in
            guard let self, let session, self.selectionSnapSession === session else { return }
            if let toolbar = self.allInOneToolbarWindow {
                // Keep edits on the original image, but retire the in-progress drag and its guides.
                toolbar.selectionOverlayView?.endSelectionDrag()
            } else if !self.overlayWindows.isEmpty {
                self.pendingSourceApplication = nil
                self.dismissOverlay()
            }
        }
    }

    private func makeSmartSelectionOverlays(
        screens: [NSScreen], images: [CGDirectDisplayID: CGImage],
        launchModifiers: SelectionDragModifiers?
    ) -> [CaptureOverlayWindow] {
        screens.enumerated().map { index, screen in
            let frozenImage = images[screen.displayID]
            let overlay = CaptureOverlayWindow(
                screen: screen, settings: settings, handlesGlobalKeyEvents: index == 0,
                dimAreaSelection: settings.dimScreenWhileSelecting, smartSelection: .screenshot,
                snapSource: frozenImage.flatMap { selectionSnapSession?.source(for: screen, image: $0) },
                launchModifiers: launchModifiers
            )
            overlay.onAreaSelected = { [weak self, weak overlay] rect, selectedScreen in
                guard let self, self.overlayWindows.contains(where: { $0 === overlay }) else { return }
                self.finishSmartSelection(
                    rect: rect, screen: selectedScreen, frozenImage: images[selectedScreen.displayID],
                    modifiers: NSEvent.modifierFlags
                )
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                self?.performWindowCapture(windowID: window.id)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self, weak overlay] in
                guard let self, self.overlayWindows.contains(where: { $0 === overlay }) else { return }
                self.pendingSourceApplication = nil
                self.dismissOverlay()
            }
            if let frozenImage { enableMagnifier(on: overlay, screen: screen, frozenImage: frozenImage) }
            return overlay
        }
    }

    private func activateSmartSelectionOverlays(
        _ overlays: [CaptureOverlayWindow], fallbackCandidates: [WindowInfo]? = nil
    ) {
        if let selectionSnapSession {
            selectionSnapSession.attach(to: overlays)
        } else {
            let excluded = SmartSelectionPreparation.excludedWindowIDs(including: quickAccessExclusionWindows)
            let candidates = (fallbackCandidates ?? snapshotWindowSnapCandidates()).filter { !excluded.contains($0.id) }
            for overlay in overlays { overlay.setWindowSnapCandidates(candidates) }
        }
        for overlay in overlays {
            overlay.activate(mode: .area, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
    }

    private func takeAllInOneMetadata(for action: PostCaptureAction = .default) -> CaptureMetadataSnapshot {
        // This selection is interactive. A pending automation deadline belongs to a separate capture.
        defer { pendingSourceApplication = nil }
        return CaptureMetadataSnapshot(
            action: action, sourceApplication: pendingSourceApplication, automatedCaptureDeadline: nil
        )
    }

    func finishSmartSelection(
        rect: CGRect, screen: NSScreen, frozenImage: CGImage?, modifiers: NSEvent.ModifierFlags
    ) {
        if let selectionSnapSession, let frozenImage,
           selectionSnapSession.source(for: screen, image: frozenImage) == nil {
            pendingSourceApplication = nil
            dismissOverlay()
            return
        }
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        if settings.quickScreenshot && !modifiers.contains(.command) {
            dismissSelectionOverlays()
            let metadata = takeAllInOneMetadata(for: .clipboard)
            if !handleFrozenAllInOneAction(rect: rect, screen: screen, frozenImage: frozenImage, metadata: metadata) {
                dismissFreezeWindows()
                closeCaptureStageIfUnused()
                CATransaction.flush()
                performAreaCapture(rect: rect, screen: screen, metadataSnapshot: metadata)
            }
            return
        }

        // Live-selection fallback toolbar is retired: if screen freeze failed,
        // fall back cleanly to standard area capture instead of mounting a
        // degraded second toolbar.
        guard let frozenImage else {
            dismissSelectionOverlays()
            dismissFreezeWindows()
            closeCaptureStageIfUnused()
            CATransaction.flush()
            performAreaCapture(rect: rect, screen: screen, metadataSnapshot: takeAllInOneMetadata(for: .default))
            return
        }

        // Swap All-in-One windows + secondary display dimmers in and outgoing
        // selection overlays out inside ONE disabled-actions CATransaction
        // before a single flush so neither a bright gap nor a 0.38+0.38
        // double-dimmed dark flash can composite.
        withAtomicWindowSwap {
            showAllInOneToolbar(selectionRect: rect, screen: screen, frozenImage: frozenImage, flush: false)
            showSecondaryDimOverlays(excluding: screen)
            dismissSelectionOverlays()
        }
    }

    private func showAllInOneToolbar(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage? = nil,
        flush: Bool = true,
        metadataOverride: CaptureMetadataSnapshot? = nil,
        transitionFromMode: CaptureStageMode? = nil
    ) {
        dismissAllInOneToolbar()
        isAllInOneActionInFlight = false

        // A discarded OCR render leaves this toolbar open. Its source belongs to the
        // selection, even if another screenshot finishes before the user chooses Save.
        let metadata = metadataOverride ?? takeAllInOneMetadata()
        _ = acquireCaptureOverlayArbiterSlot()
        let effectivePreviousMode = transitionFromMode ?? {
            let previous = activeStagingMode(on: screen)
            return previous != .still ? previous : nil
        }()
        let stage = ensureCaptureStage(mode: .still, selectionRect: selectionRect, screen: screen)
        let visiblePresets = settings.capturePresetsEnabled ? settings.visiblePresetChoices : [.freeform]
        let activePreset = settings.capturePresetsEnabled ? settings.capturePresetChoice : .freeform
        let snapSource = frozenImage.flatMap { selectionSnapSession?.source(for: screen, image: $0) }
        snapSource?.prepareForDrag()
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selectionRect,
            screen: screen,
            presets: visiblePresets,
            activePreset: activePreset,
            frozenImage: frozenImage,
            snapSource: snapSource,
            transitionFromMode: effectivePreviousMode
        )
        toolbar.onSelectionRectDidChange = { [weak self, weak stage] updatedRect in
            guard let self, let stage, self.captureStageController === stage else { return }
            stage.updateSelectionRect(updatedRect)
        }
        toolbar.onPresetChanged = { [weak self] preset in
            guard let self, self.settings.capturePresetsEnabled else { return }
            self.settings.capturePresetChoice = preset
        }
        toolbar.onArea = { [weak self] _ in
            guard let self, !self.isAllInOneActionInFlight else { return }
            if let frozenImage {
                self.reselectAreaOnCurrentFreeze(screen: screen, frozenImage: frozenImage, metadata: metadata)
            } else {
                self.dismissAllInOneSession()
                self.captureAllInOne()
            }
        }
        toolbar.onTranslate = { [weak self] image, rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            let delivery = metadata.withAction(.translate)
            if let image {
                self.isAllInOneActionInFlight = true
                self.allInOneToolbarWindow?.setInteractionEnabled(false)
                let dismissOutgoing = self.makeOutgoingAllInOneDismissHandler()
                let height = snapSource?.bounds.height ?? screen.frame.height
                let topDown = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
                self.handleCaptureResult(
                    CaptureResult(
                        image: image, mode: .area, captureRect: topDown, displayID: screen.displayID,
                        pixelScale: self.selectionSnapSession?.frozenScale(on: screen.displayID)
                    ),
                    metadataSnapshot: delivery,
                    onDestinationPresented: dismissOutgoing
                )
            } else {
                self.dismissAllInOneSession()
                self.performAreaCapture(rect: rect, screen: screen, metadataSnapshot: delivery)
            }
        }
        toolbar.onWindow = { [weak self] in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.dismissAllInOneSession()
            self.captureWindow()
        }
        toolbar.onScrolling = { [weak self] rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            let clamped = ScrollCaptureGeometry.clampedScreenLocalSelection(
                selectionRect: rect,
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
            guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
                NSSound.beep()
                return
            }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            ColorPanelLease.dismissIfOwnedByStage()
            self.withAtomicWindowSwap {
                if self.startScrollingCapture(rect: rect, screen: screen, metadataSnapshot: metadata) {
                    self.dismissAllInOneSession(flush: false, clearStage: false)
                }
            }
        }
        if subtitleController == nil, subtitleWindow == nil, !isOpeningSubtitles {
            toolbar.onSubtitles = { [weak self] rect in
                guard let self, !self.isAllInOneActionInFlight else { return }
                let dismissOutgoing = self.makeOutgoingAllInOneDismissHandler(flush: false, clearStage: false)
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                ColorPanelLease.dismissIfOwnedByStage()
                if self.openSubtitles(
                    .screen(rect, frozenImage, metadata.sourceApplication),
                    on: screen,
                    dismissOutgoing: dismissOutgoing
                ) {
                    self.isAllInOneActionInFlight = true
                    self.allInOneToolbarWindow?.setInteractionEnabled(false)
                }
            }
        }
        toolbar.onTimer = { [weak self] rect in
            guard let self, !self.isAllInOneActionInFlight else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.withAtomicWindowSwap {
                self.runSelfTimerThenCapture(
                    rect: rect,
                    screen: screen,
                    seconds: self.settings.selfTimerDurationSeconds,
                    metadataSnapshot: metadata,
                    returnToStillOnCancel: true
                )
                self.dismissAllInOneSession(flush: false)
            }
        }
        func areaAction(_ action: PostCaptureAction) -> (CGRect) -> Void {
            { [weak self, weak toolbar] rect in
                guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
                self.performAllInOneAreaAction(
                    rect: rect, screen: screen, frozenImage: frozenImage, metadata: metadata.withAction(action)
                )
            }
        }
        let captureForOCR = areaAction(.ocr)
        toolbar.onOCR = { [weak self, weak toolbar] rect in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar,
                  !self.isAllInOneActionInFlight, toolbar.annotationOverlay?.session?.isExporting != true,
                  let ocr = self.ocrCoordinator else { return }
            guard let overlay = toolbar.annotationOverlay else {
                captureForOCR(rect)
                return
            }
            guard overlay.session?.canStartOutput() == true else { return }
            let receive = ocr.beginImageOCR(anchorScreen: screen)
            overlay.renderImage(for: .ocr) { [weak self, weak toolbar] image in
                guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
                guard let image else { NSSound.beep(); return }
                self.withAtomicWindowSwap {
                    receive(image)
                    self.dismissAllInOneSession(flush: false)
                }
            }
        }
        if recordingCoordinator?.canStartRecordingFlow == true {
            toolbar.onRecording = { [weak self] rect in
                guard let self, !self.isAllInOneActionInFlight,
                      let recordingCoordinator = self.recordingCoordinator,
                      recordingCoordinator.canStartRecordingFlow,
                      self.overlaySessionArbiter?.isModalBlocked() != true else { return }
                self.withAtomicWindowSwap {
                    self.releaseCaptureOverlayArbiter()
                    let didStartRecording = recordingCoordinator.startRecordingFlow(
                        withSelectedArea: rect,
                        screen: screen
                    )
                    if didStartRecording {
                        self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                        self.dismissAllInOneSession(flush: false)
                    } else {
                        _ = self.acquireCaptureOverlayArbiterSlot()
                    }
                }
            }
        }
        toolbar.onAnnotate = areaAction(.annotate)
        let frozenPixelArea = frozenImage.map { $0.width * $0.height }
        toolbar.onOpenStudio = { [weak self, weak toolbar] image, document, rect in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar,
                  !self.isAllInOneActionInFlight else { return }
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            // Keep drag previews zero-copy and detach small crops for the long-lived Studio draft.
            let studioImage = CaptureImageProcessing.compactImageIfNeeded(image, parentPixelArea: frozenPixelArea)
            if studioImage !== image {
                for case let redaction as PixelateObject in document.objects {
                    redaction.releaseCachedSourceImage(image)
                }
                PixelateObject.clearInteractiveBlurCache(for: image)
            }
            let result = self.renderedAllInOneResult(
                image: studioImage,
                rect: rect,
                screen: screen,
                sourceApp: metadata.sourceApplication
            )
            self.withAtomicWindowSwap {
                self.openAnnotationEditor(result, anchorScreen: screen, initialDocument: document, historyID: UUID())
                self.dismissAllInOneSession(flush: false)
            }
        }
        func renderedAction(
            _ deliver: @escaping (CaptureCoordinator, ScreenshotHistory.Entry, CGRect) -> Void
        ) -> (CGImage, CGRect) -> Void {
            { [weak self, weak toolbar] image, rect in
                guard let self, let toolbar, self.allInOneToolbarWindow === toolbar,
                      !self.isAllInOneActionInFlight else { return }
                let result = self.renderedAllInOneResult(
                    image: image, rect: rect, screen: screen, sourceApp: metadata.sourceApplication
                )
                deliver(self, self.rememberScreenshot(result), rect)
            }
        }
        toolbar.onCopy = areaAction(.clipboard)
        toolbar.onCopyRendered = renderedAction { coordinator, entry, rect in
            coordinator.dismissAllInOneSession()
            coordinator.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            coordinator.copyRenderedImageAsync(entry.result.image, pixelScale: entry.result.pixelScale)
        }
        toolbar.onSave = areaAction(.save)
        toolbar.onSaveRendered = renderedAction { coordinator, entry, rect in
            coordinator.dismissAllInOneSession()
            coordinator.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            coordinator.saveRenderedImageAsync(
                entry.result.image, sourceAppName: entry.result.appName,
                pixelScale: entry.result.pixelScale,
                historyExport: (entry.id, entry.exportID)
            )
        }
        toolbar.onPin = areaAction(.pin)
        toolbar.onPinRendered = renderedAction { coordinator, entry, rect in
            coordinator.withAtomicWindowSwap {
                coordinator.pinRenderedImage(
                    entry.result.image,
                    anchor: coordinator.globalRect(fromScreenLocalRect: rect, screen: screen),
                    sourceAppName: entry.result.appName,
                    pixelScale: entry.result.pixelScale,
                    preserveSourceSize: snapSource != nil
                )
                coordinator.dismissAllInOneSession(flush: false)
            }
        }
        let dismiss = { [weak self, weak toolbar] in
            guard let self, let toolbar, self.allInOneToolbarWindow === toolbar else { return }
            self.dismissAllInOneSession()
        }
        toolbar.onCancel = dismiss

        allInOneToolbarWindow = toolbar
        toolbar.show(flush: flush)
    }

    private func performAllInOneAreaAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        metadata: CaptureMetadataSnapshot
    ) {
        if handleFrozenAllInOneAction(
            rect: rect,
            screen: screen,
            frozenImage: frozenImage,
            metadata: metadata
        ) {
            return
        }
        dismissAllInOneSession()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        if metadata.action == .ocr {
            ocrCoordinator?.startOCR(in: rect, on: screen)
            return
        }
        performAreaCapture(rect: rect, screen: screen, metadataSnapshot: metadata)
    }

#if DEBUG
    @discardableResult
    func showAllInOneToolbarForTesting(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        sourceApplication: SourceApplication? = nil
    ) -> CaptureAllInOneToolbarWindow? {
        if let sourceApplication { pendingSourceApplication = sourceApplication }
        showAllInOneToolbar(selectionRect: selectionRect, screen: screen, frozenImage: frozenImage)
        return allInOneToolbarWindow
    }

    func dismissAllInOneForTesting() {
        dismissAllInOneSession()
    }

    var selfTimerHUDForTesting: SelfTimerHUD? { selfTimerHUD }
    var allInOneToolbarWindowForTesting: CaptureAllInOneToolbarWindow? { allInOneToolbarWindow }
    var overlayWindowsForTesting: [CaptureOverlayWindow] { overlayWindows }
#endif

    private func cancelSelfTimerReturnTask() {
        selfTimerReturnToken &+= 1
        selfTimerReturnTask?.cancel()
        selfTimerReturnTask = nil
    }

    /// Show the Self-Timer HUD on the screen the user just selected an area
    /// on, then fire the capture once the countdown finishes. Esc / click on
    /// the HUD cancels the capture (or returns to editable Still staging when
    /// launched from the All-in-One Still stage).
    private func runSelfTimerThenCapture(
        rect: CGRect,
        screen: NSScreen,
        seconds: Int,
        metadataSnapshot: CaptureMetadataSnapshot? = nil,
        returnToStillOnCancel: Bool = false
    ) {
        // Tear down any stale HUD or return task first (defensive — there shouldn't be one).
        cancelSelfTimerReturnTask()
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
                self?.releaseCaptureOverlayArbiterIfInactive()
                self?.performAreaCapture(rect: rect, screen: screen, metadataSnapshot: metadataSnapshot)
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.selfTimerHUD = nil
                if returnToStillOnCancel {
                    self.returnToStillAfterSelfTimerCancel(
                        rect: rect,
                        screen: screen,
                        metadataSnapshot: metadataSnapshot
                    )
                    return
                }
                if metadataSnapshot == nil { self.pendingAction = .default }
                self.releaseCaptureOverlayArbiterIfInactive()
            }
        )
    }

    /// Re-enters editable All-in-One Still staging with a fresh live snapshot after
    /// the user cancels a Self-Timer that was started from Still staging.
    private func returnToStillAfterSelfTimerCancel(
        rect: CGRect,
        screen: NSScreen,
        metadataSnapshot: CaptureMetadataSnapshot?
    ) {
        cancelSelfTimerReturnTask()
        let returnToken = selfTimerReturnToken
        let expectedGeneration = selectionGeneration
        selfTimerReturnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.selfTimerReturnToken == returnToken {
                    self.selfTimerReturnTask = nil
                    self.releaseCaptureOverlayArbiterIfInactive()
                }
            }
            guard let (capturedScreens, session) = await self.captureFreshStill(primaryScreen: screen),
                  !Task.isCancelled,
                  self.selfTimerReturnToken == returnToken,
                  self.selectionGeneration == expectedGeneration,
                  !self.isSelectionFlowStarting,
                  !self.isOpeningSubtitles,
                  self.allInOneToolbarWindow == nil,
                  self.longCaptureOverlay == nil,
                  self.overlayWindows.isEmpty,
                  self.selfTimerHUD == nil else { return }
            guard let (freshScreen, freshSnapshot) = capturedScreens.first(where: { $0.0.displayID == screen.displayID }) else { return }
            guard self.acquireCaptureOverlayArbiterSlot() else { return }
            self.withAtomicWindowSwap {
                self.showFreezeWindows(capturedScreens, flush: false)
                self.bindSelectionSnapSession(session)
                self.showAllInOneToolbar(
                    selectionRect: rect,
                    screen: freshScreen,
                    frozenImage: freshSnapshot,
                    flush: false,
                    metadataOverride: metadataSnapshot
                )
                self.showSecondaryDimOverlays(excluding: freshScreen)
            }
        }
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
    /// scrolling capture or the self-timer.
    private func showFrozenOverlay(
        mode: CaptureOverlayMode = .area,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)? = nil
    ) {
        // Starting a replacement overlay is not the end of capture. In
        // particular, posting `capsoCaptureDidEnd` here would briefly resume a
        // parked discard alert before the next freeze parks it again.
        let generation = beginSelectionFlow()
        pendingSelectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.captureAndPresentFrozenScreens(generation: generation) { frozenScreens in
                // Freeze first so an open system alert remains visible in the image
                // being selected. Only then end its modal event loop, which releases
                // pointer events for the overlay without removing the alert from the
                // already-frozen desktop.
                NotificationCenter.default.post(name: .capsoCaptureDidFreezeDesktop, object: nil)
                self.presentFrozenOverlay(
                    frozenScreens: frozenScreens,
                    mode: mode,
                    areaSelected: areaSelected
                )
                self.isSelectionFlowStarting = false
            }
        }
    }

    private func presentFrozenOverlay(
        frozenScreens: [(NSScreen, CGImage)],
        mode: CaptureOverlayMode,
        areaSelected: ((CGRect, NSScreen, CGImage?) -> Void)?
    ) {
        guard !frozenScreens.isEmpty else {
            showOverlay(mode: mode, resettingSelectionFlow: false, areaSelected: areaSelected)
            return
        }

        let generation = selectionGeneration
        var didCommitSelection = false
        let dismissOutgoing: @MainActor () -> Void = { [weak self] in
            guard let self, self.selectionGeneration == generation else { return }
            self.dismissOverlay()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        showFreezeWindows(frozenScreens, flush: false)

        // Step 2: Create transparent overlay windows (top layer) for selection
        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                dimAreaSelection: settings.dimScreenWhileSelecting
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self, !didCommitSelection else { return }
                didCommitSelection = true
                self.lockSelectionOverlaysForHandoff()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                if let areaSelected {
                    self.withAtomicWindowSwap {
                        areaSelected(rect, screen, frozenImage)
                        dismissOutgoing()
                    }
                } else if let prepared = self.frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) {
                    self.handleCaptureResult(
                        prepared.result,
                        imagePreparation: prepared.imagePreparation,
                        onDestinationPresented: dismissOutgoing
                    )
                } else {
                    dismissOutgoing()
                }
            }
            overlay.onWindowSelected = { [weak self] window in
                guard let self, !didCommitSelection else { return }
                didCommitSelection = true
                self.lockSelectionOverlaysForHandoff()
                if Self.shouldUseFrozenWindowCapture(windowLayer: window.windowLayer),
                   let prepared = self.frozenWindowResult(
                       window: window,
                       screen: screen,
                       frozenImage: frozenImage
                   ) {
                    self.handleCaptureResult(
                        prepared.result,
                        imagePreparation: prepared.imagePreparation,
                        onDestinationPresented: dismissOutgoing
                    )
                } else {
                    self.dismissOverlay()
                    self.performWindowCapture(windowID: window.id)
                }
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.pendingSourceApplication = nil
                self?.dismissOverlay()
            }
            enableMagnifier(on: overlay, screen: screen, frozenImage: frozenImage)
            overlay.activate(mode: mode, makeKey: false, flush: false)
            overlayWindows.append(overlay)
        }
        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)

        CATransaction.commit()
        CATransaction.flush()

        if areaSelected == nil { enableSpaceToggle() }
    }

    private func enableMagnifier(on overlay: CaptureOverlayWindow, screen: NSScreen, frozenImage: CGImage) {
        overlay.setFrozenBackground(frozenImage)
        overlay.onColorPicked = { [weak self] value, color in
            self?.pendingSourceApplication = nil
            self?.dismissOverlay()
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
        let excluded = Set((overlayWindows + freezeWindows + quickAccessExclusionWindows).map { CGWindowID($0.windowNumber) })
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

    /// Keeps Quick Access hidden across BOTH display freeze capture and freeze
    /// window presentation so cards never blink back on screen right before the
    /// opaque freeze windows cover them.
    private func captureAndPresentFrozenScreens(
        generation: UInt64,
        onCaptured: @MainActor ([(NSScreen, CGImage)]) async -> Void
    ) async {
        await withQuickAccessHidden {
            let frozenScreens = await self.captureDisplaysForFreeze()
            guard !Task.isCancelled, self.selectionGeneration == generation else { return }
            await onCaptured(frozenScreens)
        }
    }

    /// Exposed for `FrozenAreaSelector` (OCR / Translation) so external area
    /// selectors share the exact same multi-display freeze capture implementation.
    func captureDisplaysForExternalFreeze() async -> [(NSScreen, CGImage)] {
        await captureDisplaysForFreeze()
    }

    private func captureDisplaysForFreeze() async -> [(NSScreen, CGImage)] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return [] }
        let displayIDs = screens.map(\.displayID)

        let capturedImages = await Task.detached(priority: .userInitiated) {
            Self.captureDisplaysConcurrently(displayIDs)
        }.value

        var frozen: [(NSScreen, CGImage)] = []
        frozen.reserveCapacity(screens.count)
        for (screen, image) in zip(screens, capturedImages) {
            if let image {
                frozen.append((screen, image))
            }
        }
        return frozen
    }

    nonisolated private static func captureDisplaysConcurrently(
        _ displayIDs: [CGDirectDisplayID]
    ) -> [CGImage?] {
        guard displayIDs.count > 1 else {
            return displayIDs.map { syncCaptureDisplay($0) }
        }
        let images = OSAllocatedUnfairLock(initialState: [CGImage?](repeating: nil, count: displayIDs.count))
        DispatchQueue.concurrentPerform(iterations: displayIDs.count) { index in
            let captured = syncCaptureDisplay(displayIDs[index])
            images.withLock { $0[index] = captured }
        }
        return images.withLock { $0 }
    }

    /// Quick Access previews show the preceding capture and must be absent
    /// from any new screenshot. Reference-count hiding across overlapping
    /// captures so cards remain hidden until every active sampling interval
    /// finishes, and defer any newly created cards until then.
    func withQuickAccessHidden<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let hidHistory = previewStack.historyPanel?.isVisible == true
        previewStack.historyPanel?.close()
        let hidPanels = previewStack.beginCapture()
        defer {
            if previewStack.endCapture() { quickAccessHideCommitTask = nil }
        }

        if hidPanels || hidHistory {
            needsOverlayDismissCommitWait = false
            CATransaction.flush()
            // Wait one display frame asynchronously so WindowServer commits the
            // orderOut before display capture runs, without blocking the main thread.
            quickAccessHideCommitGeneration &+= 1
            let generation = quickAccessHideCommitGeneration
            let commitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(16))
                if let self, self.quickAccessHideCommitGeneration == generation {
                    self.quickAccessHideCommitTask = nil
                }
            }
            quickAccessHideCommitTask = commitTask
            await commitTask.value
        } else if let pendingCommitTask = quickAccessHideCommitTask {
            // An earlier overlapping capture just ordered Quick Access out and
            // is still waiting for WindowServer to commit that frame.
            await pendingCommitTask.value
        } else if needsOverlayDismissCommitWait {
            // A capture overlay or freeze window was just dismissed; flush and
            // wait one frame so live screen capture never samples it.
            needsOverlayDismissCommitWait = false
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(16))
        }

        return try await operation()
    }

    private func showFreezeWindows(_ frozenScreens: [(NSScreen, CGImage)], flush: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (screen, frozenImage) in frozenScreens {
            activeFrozenImagesByDisplayID[screen.displayID] = frozenImage
            let freezeWin = CaptureFreezeWindow(screen: screen, image: frozenImage)
            freezeWin.orderFrontRegardless()
            freezeWindows.append(freezeWin)
        }
        CATransaction.commit()
        if flush {
            CATransaction.flush()
        }
    }

    private func showSecondaryDimOverlays(excluding activeScreen: NSScreen) {
        dismissSecondaryDimWindows()
        let otherScreens = NSScreen.screens.filter { $0.displayID != activeScreen.displayID }
        guard !otherScreens.isEmpty else { return }

        let dimColor = NSColor.black.withAlphaComponent(0.38)
        for screen in otherScreens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = OverlayWindowLevel.selectionOverlay
            panel.isOpaque = false
            panel.sharingType = .none
            panel.backgroundColor = dimColor
            panel.hasShadow = false
            panel.animationBehavior = .none
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            panel.hidesOnDeactivate = false
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
            secondaryDimWindows.append(panel)
        }
    }

    private func dismissSecondaryDimWindows() {
        let hadVisible = secondaryDimWindows.contains(where: \.isVisible)
        secondaryDimWindows.forEach { $0.orderOut(nil) }
        secondaryDimWindows.removeAll()
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func performWindowCapture(windowID: CGWindowID) {
        let showsCursor = settings.screenshotShowsCursor
        let captureWindowShadow = settings.captureWindowShadow
        Task {
            do {
                // Always capture without system shadow — we generate our own
                // uniform padding + frosted glass backdrop when the setting is on.
                // Uses a single SCShareableContent query and runs window +
                // desktop-backdrop captures concurrently.
                let bundle = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureWindowWithDesktopBackground(
                        windowID: windowID,
                        includeShadow: false,
                        showsCursor: showsCursor,
                        captureDesktopBackground: captureWindowShadow
                    )
                }
                if let desktopBg = bundle.desktopBackground {
                    let windowImage = bundle.result.image
                    let composited = await Task.detached(priority: .userInitiated) {
                        Self.compositeWindowWithFrostedGlass(
                            windowImage: windowImage,
                            desktopBackground: desktopBg
                        )
                    }.value
                    if let composited {
                        let enhanced = CaptureResult(
                            image: composited,
                            mode: bundle.result.mode,
                            captureRect: bundle.result.captureRect,
                            windowName: bundle.result.windowName,
                            appName: bundle.result.appName,
                            appBundleIdentifier: bundle.result.appBundleIdentifier,
                            timestamp: bundle.result.timestamp,
                            displayID: bundle.result.displayID
                        )
                        handleCaptureResult(enhanced)
                        return
                    }
                }
                handleCaptureResult(bundle.result)
            } catch {
                print("Window capture failed: \(error)")
            }
        }
    }

    /// Capture multiple windows and composite them at their screen positions.
    /// Skips the single-window frosted-glass treatment — it doesn't apply to a scene.
    private func performMultiWindowCapture(windowIDs: [CGWindowID]) {
        Task {
            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureWindows(
                        windowIDs: windowIDs,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result)
            } catch {
                print("Multi-window capture failed: \(error)")
            }
        }
    }

    /// Composite a window screenshot over a frosted-glass version of the real
    /// desktop background, with uniform padding, rounded corners, and a soft
    /// drop shadow.
    nonisolated private static func compositeWindowWithFrostedGlass(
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
            color: CGColor(gray: 0, alpha: 0.25)
        )
        ctx.addPath(roundedPath)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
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
    nonisolated private static func frostedGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        FrostedBackdropRenderer.render(
            from: image,
            targetSize: targetSize,
            overshoot: 1.05,
            saturation: 1.4,
            contrast: 0.98,
            blurRadius: 80.0
        )
    }

    private func withAtomicWindowSwap(_ body: () -> Void) {
        let wasInSwap = isInAtomicWindowSwap
        isInAtomicWindowSwap = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
        isInAtomicWindowSwap = wasInSwap
        if !wasInSwap {
            CATransaction.flush()
        }
    }

    private func lockSelectionOverlaysForHandoff() {
        for window in overlayWindows {
            window.lockForHandoff()
        }
    }

    private func dismissOverlay(notifyingCaptureEnd: Bool = true, flush: Bool = true) {
        selectionGeneration &+= 1
        pendingSelectionWorkItem?.cancel()
        pendingSelectionWorkItem = nil
        pendingSelectionTask?.cancel()
        pendingSelectionTask = nil
        cancelSelfTimerReturnTask()
        windowEnumerationTask?.cancel()
        windowEnumerationTask = nil
        isSelectionFlowStarting = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dismissSelectionOverlays()
        dismissSecondaryDimWindows()
        dismissFreezeWindows()
        CATransaction.commit()
        if flush && !isInAtomicWindowSwap && needsOverlayDismissCommitWait {
            CATransaction.flush()
        }
        if notifyingCaptureEnd {
            NotificationCenter.default.post(name: .capsoCaptureDidEnd, object: nil)
        }
        closeCaptureStageIfUnused()
        releaseCaptureOverlayArbiterIfInactive()
    }

    private func dismissSelectionOverlays() {
        pendingWindowToggle?.cancel()
        pendingWindowToggle = nil
        let hadVisible = overlayWindows.contains(where: \.isVisible)
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func dismissFreezeWindows() {
        // Fading a display-sized window blends through black instead of the
        // windows behind it; the frozen frame matches the live screen, so cut.
        let hadVisible = freezeWindows.contains(where: \.isVisible)
        freezeWindows.forEach { $0.orderOut(nil) }
        freezeWindows.removeAll()
        activeFrozenImagesByDisplayID.removeAll()
        selectionSnapSession = nil
        if hadVisible {
            needsOverlayDismissCommitWait = true
        }
    }

    private func dismissAllInOneToolbar() {
        isAllInOneActionInFlight = false
        let hadToolbar = allInOneToolbarWindow != nil
        allInOneToolbarWindow?.close()
        allInOneToolbarWindow = nil
        dismissSecondaryDimWindows()
        if hadToolbar {
            needsOverlayDismissCommitWait = true
            closeCaptureStageIfUnused()
        }
    }

    private func dismissOutgoingAllInOne(
        toolbar outgoingToolbar: CaptureAllInOneToolbarWindow?,
        secondaryDimWindows outgoingSecondaryDimWindows: [NSWindow],
        freezeWindows outgoingFreezeWindows: [NSWindow],
        flush: Bool = true
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let outgoingToolbar {
            if allInOneToolbarWindow === outgoingToolbar {
                allInOneToolbarWindow = nil
                isAllInOneActionInFlight = false
            }
            outgoingToolbar.close()
            needsOverlayDismissCommitWait = true
        } else if allInOneToolbarWindow == nil {
            isAllInOneActionInFlight = false
        }
        if !outgoingSecondaryDimWindows.isEmpty {
            let hadVisible = outgoingSecondaryDimWindows.contains(where: \.isVisible)
            outgoingSecondaryDimWindows.forEach { $0.orderOut(nil) }
            secondaryDimWindows.removeAll { win in
                outgoingSecondaryDimWindows.contains { $0 === win }
            }
            if hadVisible {
                needsOverlayDismissCommitWait = true
            }
        }
        if !outgoingFreezeWindows.isEmpty {
            let hadVisible = outgoingFreezeWindows.contains(where: \.isVisible)
            outgoingFreezeWindows.forEach { $0.orderOut(nil) }
            freezeWindows.removeAll { win in
                outgoingFreezeWindows.contains { $0 === win }
            }
            if freezeWindows.isEmpty {
                activeFrozenImagesByDisplayID.removeAll()
                selectionSnapSession = nil
            }
            if hadVisible {
                needsOverlayDismissCommitWait = true
            }
        }
        CATransaction.commit()
        if flush && !isInAtomicWindowSwap {
            CATransaction.flush()
        }
    }

    private func dismissAllInOneSession(flush: Bool = true, clearStage: Bool = true) {
        dismissOutgoingAllInOne(
            toolbar: allInOneToolbarWindow,
            secondaryDimWindows: secondaryDimWindows,
            freezeWindows: freezeWindows,
            flush: flush
        )
        if clearStage {
            closeCaptureStageIfUnused()
            releaseCaptureOverlayArbiterIfInactive()
        }
    }

    // MARK: - Unified Screenshot Stage Helpers

    private func activeStagingMode(on screen: NSScreen) -> CaptureStageMode? {
        guard let existing = captureStageController,
              existing.screen.displayID == screen.displayID,
              existing.state.phase == .staging else { return nil }
        return existing.mode
    }

    @discardableResult
    private func ensureCaptureStage(
        mode: CaptureStageMode,
        selectionRect: CGRect,
        screen: NSScreen
    ) -> CaptureStageController {
        if let existing = captureStageController,
           existing.screen.displayID == screen.displayID,
           existing.state.phase == .staging {
            existing.updateSelectionRect(selectionRect)
            _ = existing.requestModeSwitch(to: mode)
            return existing
        }
        captureStageController?.close()
        let stage = CaptureStageController(mode: mode, selectionRect: selectionRect, screen: screen)
        captureStageController = stage
        return stage
    }

    private func closeCaptureStageIfUnused() {
        guard allInOneToolbarWindow == nil,
              longCaptureOverlay == nil,
              overlayWindows.isEmpty,
              !isOpeningSubtitles else { return }
        captureStageController?.close()
        captureStageController = nil
        releaseCaptureOverlayArbiterIfInactive()
    }

    private func teardownLongCaptureForStageSwitch(
        replacingSubtitleController: SubtitleCaptureController?
    ) {
        if let replacingSubtitleController {
            replacingSubtitleController.onClose = nil
            replacingSubtitleController.cancel()
            if subtitleController === replacingSubtitleController {
                subtitleController = nil
            }
        } else {
            pendingScrollOutputAction = .done
            scrollCaptureController?.cancel()
            scrollCaptureController = nil
        }
        closeLongCaptureOverlay(clearStage: false)
    }

    /// After a timer or live capture mode, both the image and its window coordinates are new.
    private func captureFreshStill(
        primaryScreen: NSScreen
    ) async -> ([(NSScreen, CGImage)], SelectionSnapSession?)? {
        let connected = NSScreen.screens
        guard let primary = connected.first(where: { $0.displayID == primaryScreen.displayID }) else { return nil }
        let preparation = SmartSelectionPreparation(mode: settings.selectionSnapping, excluding: quickAccessExclusionWindows)
        let ordered = [primary] + connected.filter { $0.displayID != primary.displayID }
        let screens = await withQuickAccessHidden {
            ordered.compactMap { screen -> (NSScreen, CGImage)? in
                guard let image = captureLiveDisplaySnapshot(screen) else { return nil }
                return (screen, image)
            }
        }
        let session = preparation.session(for: screens)
        preparation.deliverWindows(to: session, for: screens, excluding: quickAccessExclusionWindows)
        guard screens.isEmpty || session != nil else { return nil }
        return (screens, session)
    }

    /// Re-enters area selection on top of the existing frozen desktop frame(s) so
    /// transient menus and hover states stay intact when clicking Change Area.
    /// Captures any unfrozen displays and restores window snap candidates so
    /// multi-monitor reselection and click-to-snap window selection stay intact.
    private func reselectAreaOnCurrentFreeze(
        screen: NSScreen,
        frozenImage: CGImage,
        metadata: CaptureMetadataSnapshot
    ) {
        if selectionSnapSession?.prepareForReselection() == false {
            dismissAllInOneSession()
            return
        }
        let outgoingToolbar = allInOneToolbarWindow
        let outgoingSecondaryDims = secondaryDimWindows
        var targetScreens = NSScreen.screens
        if !targetScreens.contains(where: { $0.displayID == screen.displayID }) {
            targetScreens.append(screen)
        }
        var frozenByDisplay = activeFrozenImagesByDisplayID
        frozenByDisplay[screen.displayID] = frozenImage

        let missing = targetScreens.filter { frozenByDisplay[$0.displayID] == nil }
        let supplement = missing.isEmpty ? nil : selectionSnapSession.map {
            SmartSelectionPreparation(mode: $0.mode, excluding: freezeWindows + quickAccessExclusionWindows)
        }
        var missingFrozenScreens: [(NSScreen, CGImage)] = []
        for candidate in missing {
            if let snapshot = captureLiveDisplaySnapshot(candidate) {
                frozenByDisplay[candidate.displayID] = snapshot
                missingFrozenScreens.append((candidate, snapshot))
            }
        }
        let resolvedFrozenByDisplay = frozenByDisplay
        pendingSourceApplication = metadata.sourceApplication

        withAtomicWindowSwap {
            dismissOutgoingAllInOne(
                toolbar: outgoingToolbar,
                secondaryDimWindows: outgoingSecondaryDims,
                freezeWindows: [],
                flush: false
            )
            if !missingFrozenScreens.isEmpty {
                showFreezeWindows(missingFrozenScreens, flush: false)
            }
            if let supplement {
                selectionSnapSession?.addDisplays(supplement.displays(for: missingFrozenScreens))
            }
            let overlays = makeSmartSelectionOverlays(
                screens: targetScreens, images: resolvedFrozenByDisplay, launchModifiers: selectionSnapSession?.modifiers
            )
            supplement?.deliverWindows(
                to: selectionSnapSession, for: missingFrozenScreens,
                liveOverlays: overlays.filter { resolvedFrozenByDisplay[$0.displayID] == nil },
                excluding: freezeWindows + overlays + quickAccessExclusionWindows
            )
            activateSmartSelectionOverlays(overlays)
        }
    }

    /// Switches from live `Scroll` or `Subtitles` staging back to editable `Still`
    /// staging by capturing fresh real-time desktop snapshots across connected displays
    /// (all stage windows have `sharingType = .none` and Quick Access is hidden) and
    /// atomically mounting the frozen backdrop and All-in-One editor at `selectionRect`.
    private func returnToStillStage(
        screen: NSScreen,
        metadata: CaptureMetadataSnapshot,
        replacingOverlay: LongCaptureOverlay,
        replacingSubtitleController: SubtitleCaptureController?
    ) {
        guard replacingOverlay.model.phase == .ready, !replacingOverlay.model.isBusy else { return }
        let targetRect = replacingOverlay.screenLocalSelectionRect
        replacingOverlay.model.setTransitioning(true)
        let stage = ensureCaptureStage(mode: replacingOverlay.model.captureMode, selectionRect: targetRect, screen: screen)
        let token = stage.nextTransitionToken()
        let task = Task { @MainActor [weak self, weak stage, weak replacingOverlay, weak replacingSubtitleController] in
            var didCommit = false
            defer {
                if !didCommit {
                    replacingOverlay?.model.setTransitioning(false)
                }
            }
            guard let self, let stage, let replacingOverlay else { return }
            guard let (capturedScreens, session) = await self.captureFreshStill(primaryScreen: screen),
                  !Task.isCancelled,
                  stage.isCurrent(token: token),
                  stage.state.phase == .staging,
                  replacingOverlay.model.phase == .ready,
                  self.longCaptureOverlay === replacingOverlay else { return }
            if let replacingSubtitleController, self.subtitleController !== replacingSubtitleController {
                return
            }

            didCommit = true
            self.settings.lastCaptureSelection = .area(rect: targetRect, screenID: screen.displayID)

            guard let (freshScreen, freshSnapshot) = capturedScreens.first(where: { $0.0.displayID == screen.displayID }) else {
                // Rare fallback if live display snapshot is unavailable.
                self.teardownLongCaptureForStageSwitch(replacingSubtitleController: replacingSubtitleController)
                self.closeCaptureStageIfUnused()
                self.performAreaCapture(rect: targetRect, screen: screen, metadataSnapshot: metadata)
                return
            }

            self.withAtomicWindowSwap {
                self.teardownLongCaptureForStageSwitch(replacingSubtitleController: replacingSubtitleController)
                self.showFreezeWindows(capturedScreens, flush: false)
                self.bindSelectionSnapSession(session)
                self.showAllInOneToolbar(
                    selectionRect: targetRect,
                    screen: freshScreen,
                    frozenImage: freshSnapshot,
                    flush: false,
                    metadataOverride: metadata
                )
                self.showSecondaryDimOverlays(excluding: freshScreen)
            }
        }
        stage.trackTransitionTask(task)
    }

    private func makeOutgoingAllInOneDismissHandler(
        flush: Bool = true,
        clearStage: Bool = true
    ) -> @MainActor () -> Void {
        let outgoingToolbar = allInOneToolbarWindow
        let outgoingFreezeWindows = freezeWindows
        let outgoingSecondaryDimWindows = secondaryDimWindows
        return { [weak self] in
            guard let self else { return }
            self.dismissOutgoingAllInOne(
                toolbar: outgoingToolbar,
                secondaryDimWindows: outgoingSecondaryDimWindows,
                freezeWindows: outgoingFreezeWindows,
                flush: flush
            )
            if clearStage {
                self.closeCaptureStageIfUnused()
            }
        }
    }

    // MARK: - Scrolling Capture

    @discardableResult
    private func startScrollingCapture(
        rect: CGRect, screen: NSScreen, metadataSnapshot: CaptureMetadataSnapshot? = nil
    ) -> Bool {
        guard longCaptureOverlay == nil else { return false }
        let metadata = metadataSnapshot ?? takeCaptureMetadataSnapshot()
        var currentSelection = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: rect, screenFrame: screen.frame, visibleFrame: screen.visibleFrame
        )
        guard !currentSelection.isNull, currentSelection.width >= 2, currentSelection.height >= 2 else { return false }

        let previousStageMode = activeStagingMode(on: screen)
        let stage = ensureCaptureStage(mode: .scroll, selectionRect: currentSelection, screen: screen)
        let overlay = LongCaptureOverlay(
            transitionFromMode: previousStageMode != .scroll ? previousStageMode : nil
        )
        overlay.model.canSwitchToSubtitles = (subtitleWindow == nil && subtitleController == nil)
        longCaptureOverlay = overlay
        pendingScrollOutputAction = .done
        overlay.model.onSelectionChanged = { [weak self, weak stage] updatedRect, isFinal in
            guard let self, let stage, self.captureStageController === stage else { return }
            currentSelection = updatedRect
            stage.updateSelectionRect(updatedRect)
            if isFinal {
                self.settings.lastCaptureSelection = .area(rect: updatedRect, screenID: screen.displayID)
            }
        }
        overlay.model.onStart = { [weak self, weak stage] in
            guard let self else { return }
            stage?.beginCapturing()
            let config = ScrollCaptureConfig(
                captureRect: ScrollCaptureGeometry.topLeftCaptureRect(
                    screenLocalSelection: currentSelection, screenHeight: screen.frame.height
                ),
                displayID: screen.displayID
            )
            self.beginScrollingCaptureLoop(config: config, metadata: metadata)
        }
        overlay.model.onPreviewVisibilityChanged = { [weak self, weak overlay] isVisible in
            guard isVisible, let self, let overlay,
                  let controller = self.scrollCaptureController,
                  let image = controller.currentPreviewImage else { return }
            overlay.model.updatePreview(
                image: image,
                height: overlay.model.currentHeight,
                frameCount: overlay.model.frameCount
            )
        }
        overlay.model.onAnnotate = { [weak self] in
            self?.pendingScrollOutputAction = .annotate
            self?.scrollCaptureController?.stop()
        }
        overlay.model.onCopy = { [weak self] in
            self?.pendingScrollOutputAction = .copy
            self?.scrollCaptureController?.stop()
        }
        overlay.model.onSavePNG = { [weak self] in
            self?.pendingScrollOutputAction = .savePNG
            self?.scrollCaptureController?.stop()
        }
        overlay.model.onDone = { [weak self] in
            self?.pendingScrollOutputAction = .done
            self?.scrollCaptureController?.stop()
        }
        overlay.model.onCancel = { [weak self] in
            self?.pendingScrollOutputAction = .done
            self?.scrollCaptureController?.cancel()
            self?.scrollCaptureController = nil
            self?.closeLongCaptureOverlay()
        }
        overlay.model.onSwitchMode = { [weak self, weak overlay] targetMode in
            guard let self, let overlay, self.longCaptureOverlay === overlay else { return }
            switch targetMode {
            case .subtitles:
                _ = self.openSubtitles(
                    .screen(currentSelection, nil, metadata.sourceApplication),
                    on: screen,
                    replacingLongCaptureOverlay: overlay
                )
            case .still:
                self.returnToStillStage(
                    screen: screen,
                    metadata: metadata,
                    replacingOverlay: overlay,
                    replacingSubtitleController: nil
                )
            case .scroll:
                break
            }
        }
        overlay.show(selectionRect: currentSelection, screen: screen)
        return true
    }

    private func beginScrollingCaptureLoop(config: ScrollCaptureConfig, metadata: CaptureMetadataSnapshot) {
        let controller = makeScrollCaptureController(config)
        let schedule = scheduleScrollUpdate
        scrollCaptureController = controller
        controller.start(
            onProgress: { [weak self] progress in
                schedule { [weak self] in
                    guard let self, self.scrollCaptureController === controller,
                          let overlay = self.longCaptureOverlay else { return }
                    let image: CGImage?
                    if overlay.model.previewVisible {
                        image = progress.previewImage
                            ?? (overlay.model.previewImage == nil ? controller.currentPreviewImage : nil)
                    } else {
                        image = nil
                    }
                    overlay.model.updatePreview(
                        image: image, height: progress.currentHeight, frameCount: progress.frameCount
                    )
                }
            },
            onComplete: { [weak self] image in
                schedule { [weak self] in
                    // A cancelled worker can have a callback queued when another capture starts.
                    guard let self, self.scrollCaptureController === controller else { return }
                    let outputAction = self.pendingScrollOutputAction
                    self.pendingScrollOutputAction = .done
                    self.scrollCaptureController = nil
                    self.closeLongCaptureOverlay()
                    guard let image else {
                        self.showToast(
                            String(localized: "Could not capture the screen. Try again."),
                            icon: "exclamationmark.triangle", iconColor: .recoveryWarning,
                            screen: NSScreen.screens.first { $0.displayID == config.displayID }
                        )
                        return
                    }
                    let result = CaptureResult(
                        image: image, mode: .scrolling,
                        captureRect: config.captureRect,
                        appName: metadata.sourceApplication?.name,
                        appBundleIdentifier: metadata.sourceApplication?.bundleIdentifier,
                        displayID: config.displayID
                    )
                    switch outputAction {
                    case .done:
                        self.handleCaptureResult(result, metadataSnapshot: metadata)
                    case .annotate:
                        self.handleCaptureResult(result, metadataSnapshot: metadata.withAction(.annotate))
                    case .copy:
                        self.recordLastCaptureMetadata(for: result)
                        self.rememberScreenshot(result)
                        self.copyRenderedImageAsync(
                            image,
                            pixelScale: ImagePixelScale.ofDisplay(config.displayID)
                        )
                    case .savePNG:
                        self.recordLastCaptureMetadata(for: result)
                        let generation = self.screenshotHistory.generation
                        let output = ScreenshotOutputOptions(format: .png, quality: 1)
                        let saveDisplayScreen = NSScreen.screens.first { $0.displayID == config.displayID }
                            ?? NSScreen.main
                            ?? NSScreen.screens.first
                        ScreenshotSavePanel.save(
                            image,
                            output: output,
                            allowedFormats: [output.format],
                            pixelScale: ImagePixelScale.ofDisplay(config.displayID),
                            date: result.timestamp,
                            sourceAppName: metadata.sourceApplication?.name,
                            sourceWindowTitle: result.windowName,
                            template: self.settings.screenshotFilenameTemplate,
                            presentation: self.previewSavePresentation,
                            onFailure: { [weak self] error, confirmation in
                                guard let self else { return }
                                let window = self.showQuickAccess(
                                    for: result,
                                    captureID: UUID(),
                                    pasteboard: self.capturePasteboard,
                                    generation: generation
                                )
                                _ = window.delivery.begin(.save)
                                window.delivery.fail(error.localizedDescription, screenshot: confirmation)
                                window.suspendAutoDismiss()
                            },
                            completion: { [weak self] savedFile in
                                guard let self else { return }
                                if let savedFile {
                                    self.rememberScreenshot(result, savedFile: savedFile, generation: generation)
                                    self.showToast(
                                        String(localized: "Saved"),
                                        icon: "checkmark.circle.fill",
                                        screen: saveDisplayScreen
                                    )
                                } else {
                                    // Preserve the completed scrolling capture in Quick Access when the
                                    // user cancels the save panel so it is never lost.
                                    _ = self.showQuickAccess(
                                        for: result,
                                        captureID: UUID(),
                                        generation: generation
                                    )
                                }
                            }
                        )
                    }
                }
            }
        )
    }

    private func closeLongCaptureOverlay(clearStage: Bool = true) {
        longCaptureOverlay?.close()
        longCaptureOverlay = nil
        if clearStage {
            captureStageController?.close()
            captureStageController = nil
            releaseCaptureOverlayArbiterIfInactive()
        }
    }

    private func performAreaCapture(
        rect: CGRect, screen: NSScreen, metadataSnapshot: CaptureMetadataSnapshot? = nil
    ) {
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
                    try await ScreenCaptureManager.captureArea(
                        rect: screenRect,
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result, metadataSnapshot: metadataSnapshot)
            } catch {
                print("Area capture failed: \(error)")
            }
        }
    }

    private func quickAccessAnimationSourceFrame(for result: CaptureResult) -> NSRect? {
        guard let screen = screenFor(result: result) else { return nil }

        switch result.mode {
        case .area, .scrolling, .subtitles:
            // Region captures store a display-local, top-left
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

    private struct PreparedFrozenCapture {
        let result: CaptureResult
        let imagePreparation: (@Sendable (CGImage) -> CGImage)?
    }

    private func handleFrozenAllInOneAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        metadata: CaptureMetadataSnapshot
    ) -> Bool {
        if isAllInOneActionInFlight {
            return true
        }
        guard let frozenImage,
              let prepared = frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) else {
            return false
        }

        isAllInOneActionInFlight = true
        allInOneToolbarWindow?.setInteractionEnabled(false)
        let dismissOutgoing = makeOutgoingAllInOneDismissHandler()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        handleCaptureResult(
            prepared.result,
            metadataSnapshot: metadata,
            imagePreparation: prepared.imagePreparation,
            onDestinationPresented: dismissOutgoing
        )
        return true
    }

    private func frozenAreaResult(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> PreparedFrozenCapture? {
        let screenSize = selectionSnapSession?.frozenSize(on: screen.displayID) ?? screen.frame.size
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
        let cursorSnapshot = captureCursorSnapshotIfNeeded(
            selectionRect: rect,
            screen: screen,
            targetPixelSize: CGSize(width: cropped.width, height: cropped.height)
        )
        // Retaining any subimage can pin the entire frozen display in session history.
        let needsCompact = cropped.width != frozenImage.width || cropped.height != frozenImage.height

        let imagePreparation: (@Sendable (CGImage) -> CGImage)?
        if cursorSnapshot != nil || needsCompact {
            // Single background rasterization pass handles both compact parent-image
            // decoupling and optional cursor compositing off the main actor.
            imagePreparation = { image in
                CaptureImageProcessing.compactCopy(of: image, cursorOverlay: cursorSnapshot) ?? image
            }
        } else {
            imagePreparation = nil
        }

        let result = CaptureResult(
            image: cropped,
            mode: .area,
            captureRect: captureRect,
            displayID: screen.displayID,
            pixelScale: selectionSnapSession?.frozenScale(on: screen.displayID)
        )
        return PreparedFrozenCapture(result: result, imagePreparation: imagePreparation)
    }

    private func frozenWindowResult(
        window: WindowInfo,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> PreparedFrozenCapture? {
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

        let result = CaptureResult(
            image: frozenResult.result.image,
            mode: .window,
            captureRect: window.frame,
            windowName: window.title,
            appName: window.appName.isEmpty ? nil : window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            displayID: screen.displayID
        )
        return PreparedFrozenCapture(result: result, imagePreparation: frozenResult.imagePreparation)
    }

    private func captureCursorSnapshotIfNeeded(
        selectionRect: CGRect,
        screen: NSScreen,
        targetPixelSize: CGSize
    ) -> CaptureImageProcessing.CursorOverlaySnapshot? {
        guard settings.screenshotShowsCursor else { return nil }

        let mouseLocation = NSEvent.mouseLocation
        guard screen.frame.contains(mouseLocation) else { return nil }

        let screenLocalMouse = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        guard selectionRect.contains(screenLocalMouse) else { return nil }

        let cursor = NSCursor.arrow
        var cursorImageRect = NSRect(origin: .zero, size: cursor.image.size)
        guard let cursorImage = cursor.image.cgImage(
            forProposedRect: &cursorImageRect,
            context: nil,
            hints: nil
        ) else {
            return nil
        }

        return CaptureImageProcessing.CursorOverlaySnapshot.make(
            cursorImage: cursorImage,
            cursorSize: cursor.image.size,
            hotSpot: cursor.hotSpot,
            cursorLocation: screenLocalMouse,
            selectionRect: selectionRect,
            targetPixelSize: targetPixelSize
        )
    }

    static func shouldDeferDismissalUntilDestinationPresented(
        for action: PostCaptureAction,
        showPreview: Bool
    ) -> Bool {
        _ = showPreview
        switch action {
        case .annotate, .pin, .ocr, .translate:
            return true
        case .default, .clipboard, .save:
            return false
        }
    }

    func handleCaptureResult(
        _ capturedResult: CaptureResult,
        metadataSnapshot: CaptureMetadataSnapshot? = nil,
        imagePreparation: (@Sendable (CGImage) -> CGImage)? = nil,
        onDestinationPresented: (@MainActor () -> Void)? = nil
    ) {
        let deadline: Date?
        let result: CaptureResult
        let requestedAction: PostCaptureAction

        if let metadataSnapshot {
            deadline = metadataSnapshot.automatedCaptureDeadline
            result = captureResult(capturedResult, applying: metadataSnapshot.sourceApplication)
            requestedAction = metadataSnapshot.action
        } else {
            deadline = automatedCaptureDeadline
            automatedCaptureDeadline = nil
            result = captureResultWithPendingSource(capturedResult)
            requestedAction = pendingAction
            pendingAction = .default
        }

        let isAutomated = deadline.map { Date() < $0 } ?? false
        if isAutomated {
            Self.postNotification(
                title: String(localized: "Screenshot taken by another app"),
                body: String(localized: "Another app used Capso to capture your screen.")
            )
        }

        let action = PostCaptureAction.resolved(
            requestedAction,
            opensEditorAfterCapture: settings.openEditorAfterCapture,
            isAutomated: isAutomated
        )

        deliverCaptureResultAsync(
            result,
            action: action,
            requestedAction: requestedAction,
            imagePreparation: imagePreparation,
            onDestinationPresented: onDestinationPresented
        )
    }

    typealias DeliveryPreparation = @Sendable (
        CaptureResult, UUID, ScreenshotDeliveryConfiguration
    ) -> PreparedDeliveryPayload

    @discardableResult
    func deliverCaptureResultAsync(
        _ result: CaptureResult,
        action: PostCaptureAction,
        requestedAction: PostCaptureAction? = nil,
        captureID: UUID = UUID(),
        dragFileStore: QuickAccessDragFileStore = .shared,
        imagePreparation: (@Sendable (CGImage) -> CGImage)? = nil,
        onDestinationPresented: (@MainActor () -> Void)? = nil,
        renderTimestamp: @escaping @Sendable (
            CaptureResult,
            ScreenshotTimestampOptions
        ) -> CaptureResult = { result, options in
            CaptureCoordinator.timestampedResultIfNeeded(result, options: options)
        },
        prepareDelivery: DeliveryPreparation? = nil
    ) -> Task<Void, Never> {
        let requestedAction = requestedAction ?? action
        if imagePreparation == nil {
            recordLastCaptureMetadata(for: result)
        }

        // A regular capture that opens the editor still sounds like one.
        if settings.playShutterSound, requestedAction.playsShutterSound {
            Self.shutterSound?.stop()
            Self.shutterSound?.play()
        }

        let timestampOptions = settings.screenshotTimestampOptions
        let appliesTimestamp = Self.shouldApplyTimestamp(for: action, options: timestampOptions)
        let beautifyStyle = resolvedBeautifyStyle(for: action)
        let needsImageTransform = appliesTimestamp || beautifyStyle != nil || imagePreparation != nil

        // Fast path for immediate UI-only actions that need no image encoding
        // or disk I/O (and no timestamp/beautify/compact/cursor transform).
        if !needsImageTransform {
            switch action {
            case .annotate:
                openAnnotationEditor(result, anchorScreen: screenFor(result: result), historyID: captureID)
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .translate:
                translationCoordinator?.translate(image: result.image, anchorScreen: screenFor(result: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .ocr:
                ocrCoordinator?.startOCR(image: result.image, anchorScreen: screenFor(result: result))
                CATransaction.flush()
                onDestinationPresented?()
                return Task {}
            case .pin:
                pinToScreen(result, anchor: anchorRect(for: result))
                CATransaction.flush()
                onDestinationPresented?()
                rememberScreenshot(result, id: captureID, dragFileStore: dragFileStore)
                return Task {}
            case .default, .clipboard, .save:
                break
            }
        }

        let receiveOCR = action == .ocr ? ocrCoordinator?.beginImageOCR(anchorScreen: screenFor(result: result)) : nil
        let deliveryConfig = currentDeliveryConfiguration()
        let showPreview = settings.screenshotShowPreview
        let recordsScreenshot = action.recordsScreenshot
        let historyGeneration = screenshotHistory.generation
        let historyOnly = action == .clipboard || action == .save || (action == .default && !showPreview)
        let targetDisplayScale = previewStack.targetScreen(for: result.displayID)?.backingScaleFactor ?? 2
        let pasteboard = capturePasteboard
        let willWriteClipboard = action == .clipboard || action == .default
        let clipboardRequest = willWriteClipboard ? beginClipboardWriteRequest(for: pasteboard) : nil
        // Even an automatic save can fall back to a temporary clipboard path.
        // A hidden export has no borrowers until the clipboard accepts it.
        let hiddenPath = (action == .clipboard || (action == .default && !showPreview))
            && deliveryConfig.clipboardContent == .filePath
        let privateFileID = hiddenPath ? UUID() : nil
        let clipboardExportID = privateFileID ?? captureID
        let previous = hiddenPath ? screenshotHistory[captureID] : nil

        let deferredDismissal: (@MainActor () -> Void)?
        if Self.shouldDeferDismissalUntilDestinationPresented(for: action, showPreview: showPreview) {
            deferredDismissal = onDestinationPresented
        } else {
            onDestinationPresented?()
            deferredDismissal = nil
        }

        return Task { @MainActor [weak self, weak previousImage = previous?.result.image, previousFile = previous?.savedFile] in
            var didDismissOutgoing = false
            let dismissOutgoingOnce: @MainActor () -> Void = {
                guard !didDismissOutgoing else { return }
                didDismissOutgoing = true
                deferredDismissal?()
            }
            defer { dismissOutgoingOnce() }

            guard let self, beautifyStyle == nil || !Task.isCancelled else { return }

            let transform = Task.detached(priority: .userInitiated) { () -> (CaptureResult, CaptureResult, CGImage?, Bool)? in
                guard !Task.isCancelled else { return nil }
                let prepared = imagePreparation.map { Self.replacingImage(result, with: $0(result.image)) } ?? result
                guard !Task.isCancelled else { return nil }
                let timestamped = appliesTimestamp ? renderTimestamp(prepared, timestampOptions) : prepared
                let beautified = Self.beautifiedResultIfNeeded(timestamped, style: beautifyStyle)
                guard !Task.isCancelled else { return nil }
                var transformed = beautified.output
                // With no card or pin, a raw crop should never keep its frozen
                // display buffer alive just for history. Rendered outputs own their pixels.
                if historyOnly, transformed.image === result.image,
                   let compact = CaptureImageProcessing.compactCopy(of: transformed.image) {
                    transformed = Self.replacingImage(transformed, with: compact)
                }
                let thumbnail: CGImage? = recordsScreenshot
                    ? Self.historyThumbnail(for: transformed, displayScale: targetDisplayScale)
                    : nil
                return (prepared, transformed, thumbnail, beautified.failed)
            }
            let transformed = await withTaskCancellationHandler {
                await transform.value
            } onCancel: {
                if beautifyStyle != nil { transform.cancel() }
            }
            guard let (preparedResult, outputResult, precomputedThumbnail, beautifyFailed) = transformed,
                  beautifyStyle == nil || !Task.isCancelled else { return }
            if beautifyFailed { self.showBeautifyWarning(for: outputResult) }
            if imagePreparation != nil {
                self.recordLastCaptureMetadata(for: preparedResult)
            }

            @MainActor @discardableResult
            func publish(_ savedFile: SavedScreenshotFile? = nil, exportID: UUID? = nil) -> ScreenshotHistory.Entry? {
                guard let precomputedThumbnail else { return nil }
                return self.rememberScreenshot(
                    outputResult, id: captureID, savedFile: savedFile, thumbnail: precomputedThumbnail,
                    dragFileStore: dragFileStore, exportID: exportID, generation: historyGeneration
                )
            }
            @MainActor func writeClipboard(
                _ payload: DeliveryClipboardPayload?, savedFile: SavedScreenshotFile? = nil
            ) async {
                let copied = await self.writePreparedClipboardPayload(
                    payload, to: pasteboard, request: clipboardRequest,
                    result: outputResult, captureID: clipboardExportID, config: deliveryConfig, dragFileStore: dragFileStore
                )
                guard let privateFileID else { return }
                // A newer save can replace this history entry without touching the clipboard.
                let current = self.screenshotHistory[captureID]
                let unchanged = current?.result.image === previousImage && current?.savedFile == previousFile
                if current == nil || (unchanged && self.clipboardWrite?.generation == clipboardRequest?.generation) {
                    let saved = savedFile?.currentURL == nil ? nil : savedFile
                    publish(saved, exportID: copied || saved != nil ? privateFileID : nil)
                }
                if !copied {
                    try? await dragFileStore.removeFileAsync(for: privateFileID)
                }
            }
            switch action {
            case .annotate:
                let canRecord = self.screenshotHistory.generation == historyGeneration
                self.openAnnotationEditor(
                    outputResult, anchorScreen: self.screenFor(result: result), historyID: canRecord ? captureID : nil
                )
                CATransaction.flush()
                dismissOutgoingOnce()
            case .translate:
                self.translationCoordinator?.translate(image: preparedResult.image, anchorScreen: self.screenFor(result: result))
                CATransaction.flush()
                dismissOutgoingOnce()
            case .ocr:
                receiveOCR?(preparedResult.image)
                CATransaction.flush()
                dismissOutgoingOnce()
            case .pin:
                self.pinToScreen(outputResult, anchor: self.anchorRect(for: result))
                publish()
                CATransaction.flush()
                dismissOutgoingOnce()
            case .clipboard:
                let clipboard = await Task.detached(priority: .userInitiated) {
                    Self.prepareClipboardPayload(
                        for: outputResult, captureID: clipboardExportID, config: deliveryConfig, dragFileStore: dragFileStore
                    )
                }.value
                await writeClipboard(clipboard)
                if privateFileID == nil { publish() }
            case .save:
                let savedFile = await Task.detached(priority: .userInitiated) {
                    Self.encodeAndSaveScreenshot(
                        for: outputResult, exportID: captureID, config: deliveryConfig, dragFileStore: dragFileStore
                    ).savedFile
                }.value
                if let savedFile, savedFile.currentURL != nil {
                    publish(savedFile)
                } else {
                    publish()
                    self.showToast(
                        String(localized: "Failed to save screenshot"),
                        icon: "exclamationmark.triangle",
                        iconColor: .recoveryWarning,
                        screen: self.screenFor(result: result)
                    )
                }
            case .default:
                // Show the prepared image before automatic delivery finishes.
                // Restoring a history entry uses only the presentation step.
                let window: QuickAccessWindow?
                if showPreview, let entry = publish() {
                    let writesFile = deliveryConfig.autoSave || deliveryConfig.clipboardContent == .filePath
                    entry.initialOutput.begin(
                        file: writesFile ? deliveryConfig.outputOptions : nil,
                        clipboardPNG: deliveryConfig.clipboardContent == .image && deliveryConfig.clipboardFormat == .png
                    )
                    window = self.presentQuickAccess(
                        entry,
                        animationSourceFrame: self.quickAccessAnimationSourceFrame(for: outputResult),
                        isAutoSavePending: deliveryConfig.autoSave
                    )
                    CATransaction.flush()
                    dismissOutgoingOnce()
                } else {
                    window = nil
                }
                let payload = await Task.detached(priority: .userInitiated) {
                    prepareDelivery?(outputResult, clipboardExportID, deliveryConfig) ?? Self.prepareDeliveryPayload(
                        for: outputResult, captureID: clipboardExportID, config: deliveryConfig, dragFileStore: dragFileStore
                    )
                }.value
                defer { window?.preferredFileState.initialOutput.finish(png: payload.png) }
                self.retainQuickAccessPNG(payload.previewPNG, for: window)
                if deliveryConfig.autoSave {
                    window?.finishAutoSave(file: payload.savedFile, failureReason: payload.saveFailure)
                    let savedFile = payload.savedFile?.currentURL == nil ? nil : payload.savedFile
                    if showPreview {
                        self.screenshotHistory.updateSavedFile(savedFile, for: captureID, exportID: captureID)
                    } else if privateFileID == nil {
                        publish(savedFile)
                    }
                    if savedFile == nil {
                        self.showToast(
                            String(localized: "Failed to save screenshot"),
                            icon: "exclamationmark.triangle",
                            iconColor: .recoveryWarning,
                            screen: window?.targetScreen ?? self.screenFor(result: result)
                        )
                    }
                } else if !showPreview, privateFileID == nil {
                    publish()
                }
                await writeClipboard(payload.clipboardPayload, savedFile: payload.savedFile)
            }
        }
    }

    struct SubtitleEncoders: Sendable {
        var willPublishAutoSave: (@Sendable () -> Void)?
        var clipboard: (@Sendable (CaptureResult, ScreenshotClipboardFormat) -> PreparedClipboardPayload?)?
        var output: @Sendable (CaptureResult, ScreenshotOutputOptions) -> Data? = { result, options in
            ImageEncoders.default.encode(
                result.image, format: options.format, quality: options.quality, pixelScale: result.pixelScale
            )
        }
    }

    @ObservationIgnored var subtitleEncoders = SubtitleEncoders()
    @ObservationIgnored var subtitleDragFileStore = QuickAccessDragFileStore.shared
    @ObservationIgnored var subtitleCaptureDate: () -> Date = Date.init

    private struct SubtitleDelivery {
        let captureID: UUID
        let captureRect: CGRect
        let capturedAt: Date
        let historyGeneration: UInt64
        let output: SubtitleCaptureController.Output
        let timestamp: ScreenshotTimestampOptions
        let beautify: BeautifySettings?
        let config: ScreenshotDeliveryConfiguration
        let clipboardRequest: ClipboardWriteRequest?
        let showPreview: Bool
        let playShutterSound: Bool
        let encoders: SubtitleEncoders
        let dragFileStore: QuickAccessDragFileStore
        // A retry can have different pixels while retaining the same history ID.
        private let temporaryFileID = UUID()

        var autoSave: Bool { output == .done && config.autoSave }
        var fileExportID: UUID? { config.clipboardContent == .filePath ? temporaryFileID : nil }
        var clipboardID: UUID { fileExportID ?? captureID }
    }

    private struct SubtitleDeliveryError: LocalizedError {
        let errorDescription: String?
    }

    // Reserve clipboard ownership before rendering, including on every retry.
    private func beginSubtitleDelivery(
        _ requested: SubtitleCaptureController.Output, captureID: UUID, captureRect: CGRect
    ) -> SubtitleDelivery {
        let opensEditor = PostCaptureAction.resolved(
            .default, opensEditorAfterCapture: settings.openEditorAfterCapture, isAutomated: false
        ) == .annotate
        let output: SubtitleCaptureController.Output = requested == .done && opensEditor ? .annotate : requested
        let writesClipboard = output == .copy || output == .done
        let capturedAt = subtitleCaptureDate()
        return SubtitleDelivery(
            captureID: captureID, captureRect: captureRect, capturedAt: capturedAt,
            historyGeneration: screenshotHistory.generation,
            output: output,
            timestamp: output == .done || output == .annotate ? settings.screenshotTimestampOptions : .init(),
            beautify: output == .done ? resolvedBeautifyStyle(for: .default) : nil,
            config: currentDeliveryConfiguration(at: capturedAt),
            clipboardRequest: writesClipboard ? beginClipboardWriteRequest(for: capturePasteboard) : nil,
            showPreview: output == .done && settings.screenshotShowPreview,
            playShutterSound: output == .done && settings.playShutterSound,
            encoders: subtitleEncoders, dragFileStore: subtitleDragFileStore
        )
    }

    private func deliverSubtitle(
        _ result: CaptureResult, savedFile: SavedScreenshotFile?,
        delivery: SubtitleDelivery, controller: SubtitleCaptureController
    ) async throws {
        let id = delivery.captureID
        let isCurrent = { @MainActor in
            !Task.isCancelled && self.subtitleController === controller && controller.session.stack.revisionID == id
        }
        guard isCurrent() else { throw CancellationError() }

        if case .png = delivery.output {
            let thumbnail = await Task.detached(priority: .userInitiated) {
                Self.historyThumbnail(for: result)
            }.value
            guard isCurrent() else { throw CancellationError() }
            guard let savedFile, savedFile.currentURL != nil else { throw CocoaError(.fileWriteUnknown) }
            recordLastCaptureMetadata(for: result)
            rememberScreenshot(
                result, id: id, savedFile: savedFile, thumbnail: thumbnail,
                dragFileStore: delivery.dragFileStore, generation: delivery.historyGeneration
            )
            return
        }

        let targetScale = previewStack.targetScreen(for: result.displayID)?.backingScaleFactor ?? 2
        let transform = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let timestamped = Self.timestampedResultIfNeeded(result, options: delivery.timestamp)
            try Task.checkCancellation()
            let (output, failed) = Self.beautifiedResultIfNeeded(timestamped, style: delivery.beautify)
            try Task.checkCancellation()
            let thumbnail = delivery.output == .annotate ? nil : Self.historyThumbnail(for: output, displayScale: targetScale)
            return (output, thumbnail, failed)
        }
        let (output, thumbnail, beautifyFailed) = try await withTaskCancellationHandler {
            try await transform.value
        } onCancel: {
            transform.cancel()
        }
        guard isCurrent() else { throw CancellationError() }
        if beautifyFailed { showBeautifyWarning(for: output) }

        if delivery.output == .annotate {
            recordLastCaptureMetadata(for: result)
            let historyID = screenshotHistory.generation == delivery.historyGeneration ? id : nil
            openAnnotationEditor(output, anchorScreen: screenFor(result: result), historyID: historyID)
            return
        }

        if delivery.playShutterSound {
            Self.shutterSound?.stop()
            Self.shutterSound?.play()
        }
        // Revalidate after encoding and before committing the automatic file.
        // Save As PNG already has its own explicitly chosen destination.
        let encodedOutput: Data?
        var config = delivery.config
        if delivery.autoSave {
            encodedOutput = await Task.detached(priority: .userInitiated) {
                delivery.encoders.output(output, delivery.config.outputOptions)
            }.value
            guard isCurrent(), let operation = controller.operation else { throw CancellationError() }
            // The detached writer does not inherit cancellation of the editor's task.
            config.checkBeforePublishing = { [session = controller.session, willPublish = delivery.encoders.willPublishAutoSave] in
                willPublish?()
                guard !operation.isCancelled else { throw CancellationError() }
                try session.checkPublication(for: id)
            }
        } else {
            encodedOutput = nil
        }
        // Copy and failed encodes must not start a second save.
        config.autoSave = encodedOutput != nil
        var payload = await Task.detached(priority: .userInitiated) { [config] in
            Self.prepareDeliveryPayload(
                for: output, captureID: delivery.clipboardID, config: config, dragFileStore: delivery.dragFileStore,
                preEncodedData: encodedOutput,
                encodeClipboard: { _, format in delivery.encoders.clipboard?(output, format) }
            )
        }.value
        let copied = await writePreparedClipboardPayload(
            payload.clipboardPayload, to: capturePasteboard, request: delivery.clipboardRequest,
            result: output, captureID: delivery.clipboardID, config: delivery.config,
            dragFileStore: delivery.dragFileStore, isCurrent: isCurrent
        )
        if !copied, let fileID = delivery.fileExportID {
            // Each attempt owns a fresh ID. The store verifies file identity on its I/O queue.
            try? await delivery.dragFileStore.removeFileAsync(for: fileID)
        }
        var retainedExportID: UUID?
        defer {
            // A published path must remain readable even if a failed save
            // keeps the editor open or the user cleared history mid-export.
            if let fileID = delivery.fileExportID, fileID != retainedExportID {
                delivery.dragFileStore.releaseCacheEntry(for: fileID)
            }
        }
        guard isCurrent() else {
            if !copied, let file = payload.savedFile {
                // Automatic saves create a new file. The path may now belong
                // to a different writer, so check its identity at cleanup.
                await Task.detached {
                    if let url = file.currentURL { _ = unlink(url.path) }
                }.value
            }
            throw CancellationError()
        }

        if delivery.autoSave, payload.savedFile?.currentURL == nil {
            let failure = encodedOutput == nil
                ? String(localized: "Could not encode the screenshot.")
                : payload.saveFailure ?? String(localized: "Failed to save screenshot")
            var clipboard = payload.clipboardPayload
            if !copied, case .file = clipboard { clipboard = nil }
            payload = .init(
                savedFile: nil, clipboardPayload: clipboard,
                saveFailure: failure, encodedPNG: payload.encodedPNG
            )
        }

        // Only a failed save protects its preview from automatic dismissal.
        if let failure = payload.saveFailure {
            guard delivery.showPreview else { throw SubtitleDeliveryError(errorDescription: failure) }
        } else if !copied, payload.savedFile == nil {
            throw SubtitleDeliveryError(errorDescription: String(localized: "The clipboard could not be updated."))
        }

        recordLastCaptureMetadata(for: result)
        let entry = rememberScreenshot(
            output, id: id, savedFile: payload.savedFile, thumbnail: thumbnail,
            dragFileStore: delivery.dragFileStore,
            exportID: copied || payload.savedFile != nil ? delivery.fileExportID : nil,
            generation: delivery.historyGeneration
        )
        if delivery.showPreview || screenshotHistory[id]?.exportID == entry.exportID {
            retainedExportID = entry.exportID
        }
        if delivery.showPreview {
            let window = presentQuickAccess(
                entry, animationSourceFrame: quickAccessAnimationSourceFrame(for: output),
                isAutoSavePending: payload.saveFailure != nil
            )
            retainQuickAccessPNG(payload.previewPNG, for: window)
            if let failure = payload.saveFailure {
                window.finishAutoSave(file: nil, failureReason: failure)
            }
        }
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
        captureID: UUID,
        savedFile: SavedScreenshotFile? = nil,
        pasteboard: NSPasteboard = .general,
        animationSourceFrame: NSRect? = nil,
        isAutoSavePending: Bool = false,
        generation: UInt64? = nil
    ) -> QuickAccessWindow {
        let entry = rememberScreenshot(
            result, id: captureID, savedFile: savedFile, pasteboard: pasteboard,
            generation: generation
        )
        return presentQuickAccess(entry, animationSourceFrame: animationSourceFrame, isAutoSavePending: isAutoSavePending)
    }

    private func retainQuickAccessPNG(_ data: Data?, for window: QuickAccessWindow?) {
        guard let window, !window.isClosing, quickAccessWindows.last === window,
              let data, data.count <= 16 * 1024 * 1024 else { return }
        window.preparedPNG = data
    }

    @discardableResult
    func presentQuickAccess(
        _ entry: ScreenshotHistory.Entry,
        animationSourceFrame: NSRect? = nil,
        isAutoSavePending: Bool = false
    ) -> QuickAccessWindow {
        let result = entry.result
        let captureID = entry.exportID
        let historyID = entry.id
        let pasteboard = entry.pasteboard
        let dragFileStore = entry.dragFileStore
        // Only the newest live card may keep its immutable PNG. Failed
        // cards can outnumber the stack limit and must remain retryable.
        quickAccessWindows.last?.preparedPNG = nil
        while quickAccessWindows.count >= maxQuickAccessStackSize,
              let oldest = quickAccessWindows.first(where: { !$0.isProtectedFromEviction }) {
            previewStack.remove(oldest)
            oldest.onDismissedUnused?()
            oldest.slideOffLeftAndClose()
        }

        let previewScreen = previewStack.targetScreen(for: result.displayID)
        let cardSize = quickAccessWindows.first?.cardSize ?? settings.quickAccessCardSize
        let window = QuickAccessWindow(
            result: result,
            settings: settings,
            stackCardSize: cardSize,
            screen: previewScreen,
            precomputedThumbnail: cardSize == .default && result.mode != .scrolling ? entry.thumbnail : nil,
            savedFile: entry.savedFile,
            isAutoSavePending: isAutoSavePending,
            exportID: captureID,
            dragFileStore: dragFileStore,
            initialOutput: entry.initialOutput
        )
        window.shouldReduceMotion = shouldReduceMotion
        bindHistory(to: window, id: historyID, exportID: captureID)

        let files = window.preferredFileState
        let copy = { @MainActor [weak self] (finish: @escaping @MainActor (Bool) -> Void) in
            guard let self else { return }
            let clipboardRequest = self.beginClipboardWriteRequest(for: pasteboard)
            let config = self.currentDeliveryConfiguration()
            let preferred = files.file
            if config.clipboardContent == .filePath, let preferred, preferred.currentURL != nil {
                finish(self.writeClipboardPayload(.file(preferred), to: pasteboard, request: clipboardRequest))
                return
            }
            let wantsPNG = config.clipboardContent == .image
                ? config.clipboardFormat == .png : config.outputOptions.format == .png
            let requestPNG = wantsPNG ? files.requestPNG() : nil
            Task { @MainActor in
                let payload = await Task.detached(priority: .userInitiated) {
                    let source = await requestPNG?()
                    return Self.prepareClipboardPayload(
                        for: result, captureID: captureID, savedFile: preferred,
                        quickAccessPNG: source ?? .init(), config: config, dragFileStore: dragFileStore
                    )
                }.value
                let copied = await self.writePreparedClipboardPayload(
                    payload, to: pasteboard, request: clipboardRequest,
                    result: result, captureID: captureID, config: config, dragFileStore: dragFileStore
                )
                finish(copied)
            }
        }
        window.onCopy = { [weak self, weak window] in
            guard self != nil, let window, !window.isClosing, window.delivery.begin(.copy) != nil else { return }
            window.suspendAutoDismiss()
            copy { [weak self, weak window] copied in
                guard let window, !window.isClosing else { return }
                if copied {
                    window.delivery.finish()
                    self?.dismissQuickAccessWindow(window)
                } else {
                    window.delivery.fail(String(localized: "The clipboard could not be updated."))
                }
            }
        }
        let preparePNG = { @MainActor () -> ScreenshotSavePanel.PNGProvider in
            let preferred = files.file
            let request = files.requestPNG()
            return {
                let source = await request()
                return source.data(for: result, id: captureID, file: preferred, store: dragFileStore)
            }
        }
        let save = { @MainActor [weak self, weak window] (
            config: ScreenshotDeliveryConfiguration, finish: @escaping @MainActor (SavedScreenshotFile?, String?) -> Void
        ) in
            let png = config.outputOptions.format == .png ? preparePNG() : nil
            Task { @MainActor [weak self, weak window] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.encodeAndSaveScreenshot(
                        for: result, exportID: captureID, config: config, dragFileStore: dragFileStore,
                        preEncodedData: await png?()
                    )
                }.value
                if outcome.savedFile == nil, config.outputOptions.format == .png {
                    self?.retainQuickAccessPNG(outcome.encodedData, for: window)
                }
                finish(outcome.savedFile, outcome.failure)
            }
        }
        let finishSave = { @MainActor [weak self, weak window] (
            file: SavedScreenshotFile, request: ClipboardWriteRequest?
        ) in
            guard let self, let window, !window.isClosing else { return }
            self.screenshotHistory.updateSavedFile(file, for: historyID, exportID: captureID)
            if let request {
                self.writeClipboardPayload(.file(file), to: pasteboard, request: request)
            }
            window.delivery.finish()
            self.dismissQuickAccessWindow(window)
        }
        window.onSave = { [weak self, weak window] in
            guard let self, let window, !window.isClosing, window.delivery.begin(.save) != nil else { return }
            window.suspendAutoDismiss()
            let config = self.currentDeliveryConfiguration()
            let clipboardRequest = (config.clipboardContent == .filePath)
                ? self.beginClipboardWriteRequest(for: pasteboard)
                : nil
            save(config) { [weak window] savedFile, failure in
                guard let window, !window.isClosing else { return }
                guard let savedFile else {
                    window.delivery.fail(failure)
                    return
                }
                guard window.acceptSavedFile(savedFile) else { return }
                finishSave(savedFile, clipboardRequest)
            }
        }
        let saveAs = { @MainActor [weak self, weak window] (retry: ScreenshotSavePanel.Confirmation?) in
            guard let self, let window, !window.isClosing, !SavePanelPresentation.isPresenting else { return }
            let previousFailure = window.delivery.failure
            var confirmation: ScreenshotSavePanel.Confirmation?
            guard window.delivery.begin(.save) != nil else { return }
            // The card's auto-dismiss timer does not fire during the modal
            // session, then becomes overdue and closes the card the moment
            // the panel returns. Hold it across Save As so Cancel leaves the
            // card up.
            window.suspendAutoDismiss()
            let config = self.currentDeliveryConfiguration()
            // Opening the panel does not supersede a copy that is still preparing.
            let generation = self.clipboardWrite?.generation
            let changeCount = config.clipboardContent == .filePath ? pasteboard.changeCount : nil
            var clipboardRequest: ClipboardWriteRequest?
            ScreenshotSavePanel.save(
                result.image,
                output: retry?.output ?? config.outputOptions,
                allowedFormats: retry?.allowedFormats ?? ScreenshotOutputFormat.allCases,
                pixelScale: result.pixelScale,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: config.filenameTemplate,
                presentation: self.previewSavePresentation,
                retrying: retry?.destination,
                preparePNG: preparePNG,
                onConfirm: { [weak self] choice in
                    confirmation = choice
                    guard let self, let changeCount else { return }
                    let currentCount = pasteboard.changeCount
                    guard ClipboardWriteRequest.canConfirmSaveAs(
                        generationAtOpen: generation, changeCountAtOpen: changeCount,
                        current: self.clipboardWrite, pasteboard: pasteboard.name, changeCount: currentCount
                    ) else { return }
                    clipboardRequest = self.beginClipboardWriteRequest(for: pasteboard, changeCount: currentCount)
                },
                onFailure: { [weak window] error, choice in
                    window?.delivery.fail(error.localizedDescription, screenshot: choice)
                }
            ) { [weak window] savedFile in
                guard let window, !window.isClosing else { return }
                guard let savedFile else {
                    window.delivery.cancel(restoring: previousFailure)
                    if previousFailure == nil { window.resumeAutoDismiss() }
                    return
                }
                guard window.acceptSavedFile(savedFile, confirmation: confirmation) else { return }
                finishSave(savedFile, clipboardRequest)
            }
        }
        window.onSaveAs = { saveAs(nil) }
        window.onRetrySaveAs = { [weak window] in
            guard let confirmation = window?.delivery.failure?.screenshot else { return }
            saveAs(confirmation)
        }
        window.onAnnotate = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.openHistoryEditor(result, id: historyID, exportID: captureID, on: anchor)
        }
        window.onPreview = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            self.openQuickAccessPreview(
                result, historyID: historyID, exportID: captureID, anchorScreen: window.targetScreen,
                onCopy: { copy { _ in } },
                onSave: { [weak self, weak window] in
                    guard let self else { return }
                    save(self.currentDeliveryConfiguration()) { [weak self, weak window] file, _ in
                        guard let file, file.currentURL != nil else {
                            self?.showToast(
                                String(localized: "Failed to save screenshot"),
                                icon: "exclamationmark.triangle", iconColor: .recoveryWarning
                            )
                            return
                        }
                        if let window, !window.isClosing {
                            guard window.acceptSavedFile(file) else { return }
                        } else {
                            // The enlarged preview can outlive its card.
                            files.file = file
                        }
                        self?.screenshotHistory.updateSavedFile(file, for: historyID, exportID: captureID)
                    }
                }
            )
        }
        window.onPin = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            let anchor = window.frame
            self.dismissQuickAccessWindow(window)
            self.pinToScreen(result, anchor: anchor)
        }
        window.onOCR = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            let anchor = self.screenFor(result: result) ?? window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.ocrCoordinator?.startOCR(image: result.image, anchorScreen: anchor)
        }
        window.onTranslate = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.translationCoordinator?.translate(image: result.image, anchorScreen: anchor)
        }
        window.canShowInFinder = { [weak window] in window?.preferredFileURL != nil }
        window.onShowInFinder = { [weak self, weak window] in
            guard let self, let window,
                  !window.delivery.isBusy, !window.isClosing,
                  let url = window.preferredFileURL else { return }
            self.revealInFinder(url)
            self.dismissQuickAccessWindow(window)
        }
        window.onClose = { [weak self, weak window] in
            guard let self, let window, !window.delivery.isBusy, !window.isClosing else { return }
            window.onDismissedUnused?()
            self.dismissQuickAccessWindow(window)
        }

        let sourceFrame = previewScreen?.displayID == result.displayID ? animationSourceFrame : nil
        previewStack.present(window, from: sourceFrame)
        refreshHistoryControls()
        return window
    }

    var hasQuickAccess: Bool { !quickAccessWindows.isEmpty }

    func saveAllQuickAccess() {
        quickAccessWindows.forEach { $0.onSave?() }
    }

    func closeAllQuickAccess() {
        for window in quickAccessWindows where !window.delivery.isBusy {
            dismissQuickAccessWindow(window)
        }
    }

    internal var quickAccessPreviewWindowForTesting: QuickAccessPreviewWindow? {
        quickAccessPreviewWindow
    }

    private func openQuickAccessPreview(
        _ result: CaptureResult, historyID: UUID, exportID: UUID, anchorScreen: NSScreen?,
        onCopy: @escaping () -> Void, onSave: @escaping () -> Void
    ) {
        quickAccessPreviewWindow?.close()
        let previewWindow = QuickAccessPreviewWindow(
            image: result.image,
            anchorScreen: anchorScreen,
            onCopy: onCopy,
            onSave: onSave,
            onAnnotate: { [weak self] _, screen in
                self?.openHistoryEditor(result, id: historyID, exportID: exportID, on: screen ?? anchorScreen)
            },
            onOCR: ocrCoordinator?.startOCR(image:anchorScreen:),
            onTranslate: translationCoordinator?.translate(image:anchorScreen:)
        )
        previewWindow.onClose = { [weak self, weak previewWindow] in
            guard let self, self.quickAccessPreviewWindow === previewWindow else { return }
            self.quickAccessPreviewWindow = nil
        }
        previewWindow.onPromoteToPin = { [weak self, weak previewWindow] controller in
            guard let self, self.quickAccessPreviewWindow === previewWindow else { return }
            self.quickAccessPreviewWindow = nil
            controller.onPinChanged = nil
            controller.onDidClose = { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
            self.pinnedControllers.append(controller)
        }
        quickAccessPreviewWindow = previewWindow
        previewWindow.show()
    }

    /// Remove a specific preview from the stack and close it, then slide the
    /// remaining previews on the same screen down to collapse the gap.
    func dismissQuickAccessWindow(_ window: QuickAccessWindow) {
        guard previewStack.remove(window) else { return }
        window.close()
    }

    func openHistoryEditor(_ result: CaptureResult, id: UUID, exportID: UUID, on screen: NSScreen?) {
        let historyID = screenshotHistory[id]?.exportID == exportID ? id : nil
        openAnnotationEditor(result, anchorScreen: screen, historyID: historyID)
    }

    private func openAnnotationEditor(
        _ result: CaptureResult,
        anchorScreen: NSScreen? = nil,
        openedFileURL: URL? = nil,
        initialDocument: AnnotationDocument? = nil,
        historyID: UUID? = nil
    ) {
        let editorID: EditorID
        if let historyID, let entry = screenshotHistory[historyID] {
            editorID = .history(historyID, exportID: entry.exportID, generation: screenshotHistory.generation)
            if let editor = annotationEditors[editorID] {
                annotationWindow = editor
                presentAnnotationEditor(editor)
                return
            }
        } else {
            // A new capture or opened file owns its draft until its own window closes.
            editorID = .draft(UUID())
        }
        let screen = anchorScreen ?? screenFor(result: result)
        let overwriteState = OverwriteOperationState()
        let history = historyID.map { historyEditing(for: result, id: $0) }
        let editorWindow = AnnotationEditorWindow(
            image: result.image,
            initialDocument: initialDocument,
            history: history,
            anchorScreen: screen,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            captureDate: result.timestamp,
            pixelScale: result.pixelScale,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            onSave: { [weak self] rendered, didSave in
                guard let self, let editor = overwriteState.editorWindow else { return }
                if let openedFileURL {
                    self.handleOpenedFileSaveAsync(
                        rendered,
                        originalURL: openedFileURL,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp,
                        overwriteState: overwriteState
                    ) { saved in
                        if saved { didSave(nil) }
                    }
                    return
                }

                editor.beginExternalSave()
                self.saveRenderedImageAsync(
                    rendered,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp,
                    pixelScale: result.pixelScale
                ) { [weak editor] file in
                    guard let editor, editor.exportController.isExternalSaveInProgress else { return }
                    editor.endExternalSave()
                    if let file { didSave(file) }
                }
            },
            onCopy: { [weak self] rendered in
                self?.copyRenderedImageAsync(rendered, pixelScale: result.pixelScale)
            },
            onPin: { [weak self] (rendered: CGImage, anchor: CGRect?) in
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp,
                    pixelScale: result.pixelScale
                )
            },
            beginOCR: ocrCoordinator?.beginImageOCR(anchorScreen:),
            onClose: { [weak self] in
                guard let self, let editor = overwriteState.editorWindow else { return }
                if self.annotationEditors[editorID] === editor {
                    self.annotationEditors[editorID] = nil
                }
                if self.annotationWindow === editor {
                    self.annotationWindow = nil
                }
            }
        )
        overwriteState.editorWindow = editorWindow
        annotationEditors[editorID] = editorWindow
        annotationWindow = editorWindow
        presentAnnotationEditor(editorWindow)
    }

    /// Look up the NSScreen whose displayID matches the capture. Returns nil
    /// if the originating display is no longer connected (rare — user
    /// unplugged the monitor between capture and action).
    private func screenFor(result: CaptureResult) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == result.displayID }
    }

    func anchorRect(for result: CaptureResult) -> CGRect {
        guard let screen = screenFor(result: result) else {
            return result.captureRect
        }
        return Self.anchorRect(
            for: result,
            screenFrame: screen.frame,
            displayBounds: CGDisplayBounds(screen.displayID)
        )
    }

    nonisolated static func anchorRect(
        for result: CaptureResult,
        screenFrame: CGRect,
        displayBounds: CGRect
    ) -> CGRect {
        switch result.mode {
        case .area, .scrolling, .subtitles:
            let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: result.captureRect,
                screenHeight: screenFrame.height
            )
            return CGRect(
                x: screenLocalRect.origin.x + screenFrame.origin.x,
                y: screenLocalRect.origin.y + screenFrame.origin.y,
                width: screenLocalRect.width,
                height: screenLocalRect.height
            )

        case .fullscreen:
            return screenFrame

        case .window:
            let localTopLeftRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: result.captureRect,
                displayBounds: displayBounds
            )
            guard !localTopLeftRect.isNull, !localTopLeftRect.isEmpty else {
                return screenFrame
            }
            let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: localTopLeftRect,
                screenHeight: displayBounds.height
            )
            return CGRect(
                x: screenLocalRect.origin.x + screenFrame.origin.x,
                y: screenLocalRect.origin.y + screenFrame.origin.y,
                width: screenLocalRect.width,
                height: screenLocalRect.height
            )
        }
    }

    private func globalRect(fromScreenLocalRect rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(
            x: rect.origin.x + screen.frame.origin.x,
            y: rect.origin.y + screen.frame.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    /// The global shortcut wins over SwiftUI's local shortcut. A busy preview
    /// still owns the keystroke, so it must not start a new capture.
    func handleQuickAccessTranslation(keyWindow: NSWindow?) -> Bool {
        guard let key = keyWindow as? QuickAccessWindow,
              quickAccessWindows.contains(where: { $0 === key }) else { return false }
        if !key.delivery.isBusy { key.onTranslate?() }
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
        preserveSourceSize: Bool = false,
        activatesApp: Bool = true,
        initiallyHidden: Bool = false
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            sourcePixelScale: preserveSourceSize ? pixelScale : nil,
            activatesApp: activatesApp,
            onCopy: { [weak self] in
                self?.copyRenderedImageAsync(image, pixelScale: pixelScale)
            },
            onSave: { [weak self] in
                self?.saveRenderedImageAsync(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: pixelScale
                )
            },
            onAnnotate: { [weak self] pinnedImage, screen in
                guard let self else { return }
                let editorResult = CaptureResult(
                    image: pinnedImage,
                    mode: .area,
                    captureRect: CGRect(x: 0, y: 0, width: pinnedImage.width, height: pinnedImage.height),
                    windowName: sourceWindowTitle,
                    appName: sourceAppName,
                    timestamp: date,
                    displayID: screen?.displayID ?? CGMainDisplayID(),
                    pixelScale: pixelScale
                )
                self.openAnnotationEditor(editorResult, anchorScreen: screen)
            },
            onOCR: ocrCoordinator?.startOCR(image:anchorScreen:),
            onTranslate: translationCoordinator?.translate(image:anchorScreen:),
            onDidClose: { [weak self] controllerID in
                self?.clipboardPinsAwaitingFirstShow.remove(controllerID)
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        if initiallyHidden {
            clipboardPinsAwaitingFirstShow.insert(controller.id)
        } else {
            controller.show()
        }
    }

    var hasPins: Bool { !pinnedControllers.isEmpty }
    var arePinsHidden: Bool { !pinnedControllers.isEmpty && pinnedControllers.allSatisfy(\.isHidden) }

    /// Hides every pin if any is showing, otherwise shows them all again.
    func togglePinsVisibility() {
        guard hasPins else {
            // The global shortcut can arrive before the first pin has a window.
            if clipboardPinTask != nil { hidePendingClipboardPin.toggle() }
            return
        }
        let hide = !arePinsHidden
        if clipboardPinTask != nil { hidePendingClipboardPin = hide }
        for controller in pinnedControllers {
            // The initial show attaches the controls to the content window.
            if !hide, clipboardPinsAwaitingFirstShow.remove(controller.id) != nil {
                controller.show()
            } else {
                controller.setHidden(hide)
            }
        }
    }

    struct ScreenshotDeliveryConfiguration: Sendable {
        var autoSave: Bool
        let clipboardContent: ScreenshotClipboardContent
        let clipboardFormat: ScreenshotClipboardFormat
        let outputOptions: ScreenshotOutputOptions
        let exportDirectory: URL
        let filenameTemplate: String
        var checkBeforePublishing: @Sendable () throws -> Void = {}
    }

    enum DeliveryClipboardPayload: Sendable {
        case image(PreparedClipboardPayload)
        case file(SavedScreenshotFile)

        var png: Data? {
            guard case .image(let image) = self, image.pasteboardType == .png else { return nil }
            return image.data
        }
    }

    struct PreparedDeliveryPayload: Sendable {
        let savedFile: SavedScreenshotFile?
        let clipboardPayload: DeliveryClipboardPayload?
        var saveFailure: String?
        var encodedPNG: Data?

        var png: Data? { clipboardPayload?.png ?? encodedPNG }
        // Existing files already back the PNG. Only retain bytes the card would need to re-encode.
        var previewPNG: Data? {
            if case .file = clipboardPayload { return nil }
            return savedFile == nil ? png : clipboardPayload?.png
        }
    }

    struct ClipboardWriteRequest {
        let generation: UInt64
        let pasteboard: NSPasteboard.Name
        let initialChangeCount: Int
        var writtenChangeCount: Int?

        static func canConfirmSaveAs(
            generationAtOpen: UInt64?, changeCountAtOpen: Int,
            current: Self?, pasteboard: NSPasteboard.Name, changeCount: Int
        ) -> Bool {
            guard generationAtOpen == current?.generation else { return false }
            if changeCountAtOpen == changeCount { return true }
            // Only a successful write by the pending request can explain a changed count.
            return current?.pasteboard == pasteboard
                && current?.initialChangeCount == changeCountAtOpen
                && current?.writtenChangeCount == changeCount
        }
    }

    private func beginClipboardWriteRequest(
        for pasteboard: NSPasteboard, changeCount: Int? = nil
    ) -> ClipboardWriteRequest {
        let request = ClipboardWriteRequest(
            generation: (clipboardWrite?.generation ?? 0) &+ 1,
            pasteboard: pasteboard.name, initialChangeCount: changeCount ?? pasteboard.changeCount
        )
        clipboardWrite = request
        return request
    }

    private func isClipboardWriteRequestCurrent(
        _ request: ClipboardWriteRequest,
        for pasteboard: NSPasteboard
    ) -> Bool {
        request.generation == clipboardWrite?.generation
            && request.pasteboard == pasteboard.name
            && pasteboard.changeCount == request.initialChangeCount
    }

    private func currentDeliveryConfiguration(at date: Date = Date()) -> ScreenshotDeliveryConfiguration {
        let directory = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation, date: date)
            : settings.exportLocation
        return ScreenshotDeliveryConfiguration(
            autoSave: settings.screenshotAutoSave,
            clipboardContent: settings.screenshotClipboardContent,
            clipboardFormat: settings.screenshotClipboardFormat,
            outputOptions: settings.screenshotOutputOptions,
            exportDirectory: directory,
            filenameTemplate: settings.screenshotFilenameTemplate
        )
    }

    private struct ScreenshotSaveOutcome: Sendable {
        var savedFile: SavedScreenshotFile?
        var encodedData: Data?
        var failure: String?
        var cancelled = false
    }

    nonisolated private static func encodeAndSaveScreenshot(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        pixelScale: CGFloat = 1,
        config: ScreenshotDeliveryConfiguration,
        preEncodedData: Data? = nil,
        encodeOutput: ((CGImage, ScreenshotOutputFormat, Double) -> Data?)? = nil
    ) -> ScreenshotSaveOutcome {
        let encoded = preEncodedData ?? (
            encodeOutput?(image, config.outputOptions.format, config.outputOptions.quality)
                ?? ImageEncoders.default.encode(
                    image,
                    format: config.outputOptions.format,
                    quality: config.outputOptions.quality,
                    pixelScale: pixelScale
                )
        )
        guard let data = encoded else {
            return .init(failure: String(localized: "Could not encode the screenshot."))
        }
        let url = FileNaming.generateFileURL(
            in: config.exportDirectory,
            type: .screenshot,
            format: config.outputOptions.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: config.filenameTemplate
        )
        do {
            try FileManager.default.createDirectory(at: config.exportDirectory, withIntermediateDirectories: true)
            let saved = try ScreenshotFileDestination(suggested: url).write(
                data, checkBeforePublishing: config.checkBeforePublishing
            )
            return .init(savedFile: saved, encodedData: data)
        } catch is CancellationError {
            return .init(cancelled: true)
        } catch {
            return .init(encodedData: data, failure: error.localizedDescription)
        }
    }

    nonisolated private static func encodeAndSaveScreenshot(
        for result: CaptureResult, exportID: UUID, config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore,
        preEncodedData: Data? = nil,
        encodeOutput: ((CGImage, ScreenshotOutputFormat, Double) -> Data?)? = nil
    ) -> ScreenshotSaveOutcome {
        let saved = encodeAndSaveScreenshot(
            result.image, sourceAppName: result.appName, sourceWindowTitle: result.windowName,
            date: result.timestamp, pixelScale: result.pixelScale, config: config,
            preEncodedData: preEncodedData, encodeOutput: encodeOutput
        )
        if config.outputOptions.format == .png, let file = saved.savedFile, let data = saved.encodedData {
            dragFileStore.recordSavedPNG(
                file, data: data, for: result.image, id: exportID, pixelScale: result.pixelScale
            )
        }
        return saved
    }

    nonisolated static func prepareClipboardPayload(
        for result: CaptureResult,
        captureID: UUID,
        savedFile: SavedScreenshotFile? = nil,
        preEncodedOutputData: Data? = nil,
        quickAccessPNG: QuickAccessPNGSource = .init(),
        config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore = .shared,
        encodeClipboard: ((CGImage, ScreenshotClipboardFormat) -> PreparedClipboardPayload?)? = nil
    ) -> DeliveryClipboardPayload? {
        switch config.clipboardContent {
        case .image:
            if let preEncodedOutputData,
               let matchingType = ScreenshotClipboard.matchingPasteboardType(
                forEncodedFormat: config.outputOptions.format,
                clipboardFormat: config.clipboardFormat
               ) {
                return .image(PreparedClipboardPayload(data: preEncodedOutputData, pasteboardType: matchingType))
            }
            if config.clipboardFormat == .png,
               let data = quickAccessPNG.data(for: result, id: captureID, file: savedFile, store: dragFileStore) {
                return .image(PreparedClipboardPayload(data: data, pasteboardType: .png))
            }
            let payload = encodeClipboard?(result.image, config.clipboardFormat)
                ?? ScreenshotClipboard.prepareImagePayload(
                    from: result.image,
                    format: config.clipboardFormat,
                    pixelScale: result.pixelScale
                )
            guard let payload else {
                return nil
            }
            return .image(payload)
        case .filePath:
            if let savedFile, savedFile.currentURL != nil { return .file(savedFile) }
            let png = config.outputOptions.format == .png && quickAccessPNG.privateDragID != nil
                ? quickAccessPNG.data(for: result, id: captureID, file: savedFile, store: dragFileStore)
                : quickAccessPNG.prepared
            guard let fileURL = try? dragFileStore.fileURL(
                for: result.image,
                id: captureID,
                output: config.outputOptions,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: config.filenameTemplate,
                preEncodedData: preEncodedOutputData ?? (config.outputOptions.format == .png ? png : nil),
                pixelScale: result.pixelScale
            ),
                  let file = dragFileStore.cachedFile(
                    for: captureID, output: config.outputOptions, matching: result.image, pixelScale: result.pixelScale
                  ),
                  file.currentURL == fileURL else { return nil }
            return .file(file)
        }
    }

    /// Runs auto-save and prepares the clipboard payload off the main actor,
    /// encoding at most once when Auto-Save and Clipboard `.image` (or
    /// `.filePath`) share the same output format.
    nonisolated static func prepareDeliveryPayload(
        for result: CaptureResult,
        captureID: UUID,
        config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore = .shared,
        preEncodedData: Data? = nil,
        encodeOutput: ((CGImage, ScreenshotOutputFormat, Double) -> Data?)? = nil,
        encodeClipboard: ((CGImage, ScreenshotClipboardFormat) -> PreparedClipboardPayload?)? = nil
    ) -> PreparedDeliveryPayload {
        let save = config.autoSave
            ? encodeAndSaveScreenshot(
                for: result, exportID: captureID, config: config, dragFileStore: dragFileStore,
                preEncodedData: preEncodedData, encodeOutput: encodeOutput
            )
            : ScreenshotSaveOutcome()
        // Cancellation must not fall back to creating another clipboard file.
        guard !save.cancelled else { return .init(savedFile: nil, clipboardPayload: nil) }
        let clipboard = prepareClipboardPayload(
            for: result, captureID: captureID, savedFile: save.savedFile, preEncodedOutputData: save.encodedData,
            config: config, dragFileStore: dragFileStore, encodeClipboard: encodeClipboard
        )
        return PreparedDeliveryPayload(
            savedFile: save.savedFile, clipboardPayload: clipboard, saveFailure: save.failure,
            encodedPNG: config.outputOptions.format == .png ? save.encodedData : nil
        )
    }

    /// File paths can go stale while a prepared payload waits for the main actor.
    /// Rebuild once off the main actor and recheck clipboard ownership at the write.
    @discardableResult
    private func writePreparedClipboardPayload(
        _ payload: DeliveryClipboardPayload?,
        to pasteboard: NSPasteboard,
        request: ClipboardWriteRequest?,
        result: CaptureResult,
        captureID: UUID,
        config: ScreenshotDeliveryConfiguration,
        dragFileStore: QuickAccessDragFileStore,
        isCurrent: @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard isCurrent() else { return false }
        if writeClipboardPayload(payload, to: pasteboard, request: request) { return true }
        guard case .file(let file) = payload, file.currentURL == nil else { return false }
        if let request, !isClipboardWriteRequestCurrent(request, for: pasteboard) { return false }
        let replacement = await Task.detached(priority: .userInitiated) {
            Self.prepareClipboardPayload(
                for: result, captureID: captureID, config: config, dragFileStore: dragFileStore
            )
        }.value
        guard isCurrent() else { return false }
        return writeClipboardPayload(replacement, to: pasteboard, request: request)
    }

    @discardableResult
    private func writeClipboardPayload(
        _ payload: DeliveryClipboardPayload?,
        to pasteboard: NSPasteboard,
        request: ClipboardWriteRequest? = nil
    ) -> Bool {
        if let request, !isClipboardWriteRequestCurrent(request, for: pasteboard) {
            return false
        }
        guard let payload else { return false }
        let ownership: Int?
        switch payload {
        case .image(let imagePayload):
            ownership = ScreenshotClipboard.publishPreparedPayload(imagePayload, to: pasteboard)
        case .file(let file):
            guard let url = file.currentURL else { return false }
            ownership = ScreenshotClipboard.publishFilePath(url, to: pasteboard)
        }
        guard let ownership else { return false }
        if let request, clipboardWrite?.generation == request.generation {
            clipboardWrite?.writtenChangeCount = ownership
        }
        return true
    }

    private func saveRenderedImageAsync(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        pixelScale: CGFloat = 1,
        historyExport: (id: UUID, exportID: UUID)? = nil,
        completion: (@MainActor (SavedScreenshotFile?) -> Void)? = nil
    ) {
        let config = currentDeliveryConfiguration()
        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.encodeAndSaveScreenshot(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date,
                    pixelScale: pixelScale,
                    config: config
                )
            }.value
            if let savedFile = outcome.savedFile {
                if let historyExport {
                    self?.screenshotHistory.updateSavedFile(
                        savedFile, for: historyExport.id, exportID: historyExport.exportID
                    )
                }
            } else {
                self?.showToast(
                    String(localized: "Failed to save screenshot"),
                    icon: "exclamationmark.triangle",
                    iconColor: .recoveryWarning
                )
            }
            completion?(outcome.savedFile)
        }
    }

    private func renderedAllInOneResult(
        image: CGImage,
        rect: CGRect,
        screen: NSScreen,
        sourceApp: SourceApplication?
    ) -> CaptureResult {
        let height = selectionSnapSession?.frozenSize(on: screen.displayID)?.height ?? screen.frame.height
        let captureRect = CGRect(
            x: rect.origin.x,
            y: height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: captureRect,
            appName: sourceApp?.name,
            appBundleIdentifier: sourceApp?.bundleIdentifier,
            displayID: screen.displayID,
            pixelScale: selectionSnapSession?.frozenScale(on: screen.displayID) ?? screen.backingScaleFactor
        )
    }

    @discardableResult
    func copyRenderedImageAsync(
        _ image: CGImage,
        pixelScale: CGFloat = 1
    ) -> Task<Void, Never> {
        let config = currentDeliveryConfiguration()
        let pasteboard = capturePasteboard
        let clipboardRequest = beginClipboardWriteRequest(for: pasteboard)
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            displayID: CGMainDisplayID(),
            pixelScale: pixelScale
        )
        let id = UUID()
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let payload = await Task.detached(priority: .userInitiated) {
                Self.prepareClipboardPayload(for: result, captureID: id, config: config)
            }.value
            await self.writePreparedClipboardPayload(
                payload, to: pasteboard, request: clipboardRequest,
                result: result, captureID: id, config: config, dragFileStore: .shared
            )
        }
    }

    private func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        toastWindow = toastPresenter?.show(
            message: message,
            icon: icon,
            iconColor: iconColor,
            screen: screen
        )
    }

    /// Post a macOS user notification. Requests authorization on the first call.
    static func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request, withCompletionHandler: nil)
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

    nonisolated private static let cgDisplayCreateImage: CGDisplayCreateImageFunc? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGDisplayCreateImage") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGDisplayCreateImageFunc.self)
    }()

    nonisolated private static func syncCaptureDisplay(_ displayID: CGDirectDisplayID) -> CGImage? {
        cgDisplayCreateImage?(displayID)?.takeRetainedValue()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? CGMainDisplayID()
    }
}
