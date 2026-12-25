// App/Sources/Recording/RecordingCoordinator.swift
import AppKit
import Carbon.HIToolbox
import Darwin
// AVFoundation's `AVAssetTrack` and related types aren't annotated as
// `Sendable` in the SDK yet. Without @preconcurrency, Swift 6 strict-
// concurrency builds (Xcode 17 CI) fail compiling `openEditor(…)` where
// `asset.loadTracks(withMediaType:)` returns `[AVAssetTrack]` across an
// async boundary. Local Debug builds may succeed due to DerivedData
// caching old artefacts; CI's clean build is authoritative.
@preconcurrency import AVFoundation
import Observation
import os
import RecordingKit
import CameraKit
import CaptureKit
import SharedKit
import ExportKit
import EffectsKit
import EditorKit
import ShareKit
import KeyboardShortcuts
import UniformTypeIdentifiers

enum KeyPressOverlayPermissionDecision: Equatable {
    case showOverlay
    case continueWithoutOverlay
    case cancelRecording

    static func forAlertResponse(_ response: NSApplication.ModalResponse) -> Self {
        response == .alertFirstButtonReturn ? .cancelRecording : .continueWithoutOverlay
    }
}

/// Coordinates selection, recording and the session's preview, save or editor action.
@MainActor
@Observable
final class RecordingCoordinator {
    private let settings: AppSettings
    let recorder = ScreenRecorder()
    let cameraManager = CameraManager()
    var shareCoordinator: ShareCoordinator?
    var desktopIconsCover: DesktopIconsCover?

    var isRecording: Bool {
        recorder.state != .idle
    }

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var selectionModeWindow: RecordingSelectionModeWindow?
    private var windowSelectionTask: Task<Void, Never>?
    private var cameraSelectionTask: Task<Void, Never>?
    private var selectionFlowToken: UInt64 = 0
    private var cockpitPanel: RecordingCockpitPanel?
    private var selectionBorderWindow: StageSelectionFrameWindow?
    private var selectionDimensionBadgePanel: CaptureSelectionDimensionBadgePanel?
    private var teleprompterWindow: TeleprompterWindow?
    private var borderWindow: RecordingBorderWindow?
    private struct EditorSession {
        let window: RecordingEditorWindow
        let coordinator: EditorCoordinator
    }

    private struct PreviewSession {
        let window: RecordingPreviewWindow
        let sourceURL: URL
    }

    private var cameraPiPWindow: CameraPiPWindow?
    private var excludedCameraPiPWindowID: CGWindowID?
    private var standaloneCameraOverlayTask: Task<Void, Never>?
    private let previewStack: CaptureResultStack
    private var previewSessions: [PreviewSession] = []
    var recordingPreviewWindow: RecordingPreviewWindow? { previewSessions.last?.window }
    var openPreviewCountForTesting: Int { previewSessions.count }
    private var editorSessions: [EditorSession] = []
    var editorWindow: RecordingEditorWindow? { editorSessions.last?.window }
    var editorCoordinator: EditorCoordinator? { editorSessions.last?.coordinator }
    var openEditorCountForTesting: Int { editorSessions.count }
    private var clickMonitor: ClickMonitor?
    private var cursorTelemetry: CursorTelemetry?
    /// Copy of the cursor data kept up to date during a recording, for recovery after a crash.
    private var inProgressTelemetryURL: URL?
    private var clickHighlightWindow: ClickHighlightWindow?
    private var keyPressMonitor: KeyPressMonitor?
    private var keyPressOverlayWindow: KeyPressOverlayWindow?
    private var countdownWindow: CountdownWindow?
    private var pendingRecordingFlowWorkItem: DispatchWorkItem?
    private var pendingRecordingFlowToken: UInt64 = 0
    weak var overlaySessionArbiter: OverlaySessionArbiter?
    private var arbiterHandle: OverlaySessionHandle?
    @ObservationIgnored private lazy var escapeMonitor = RecordingEscapeMonitor { [weak self] in
        self?.cancelPendingRecordingFlow()
    }
    @ObservationIgnored private lazy var discardConfirmationEscapeMonitor = RecordingEscapeMonitor { [weak self] in
        self?.cancelActiveDiscardConfirmation()
    }
    private var deliverySessions: [URL: RecordingDeliverySession] = [:]
    private var automaticUploadLeaseTasks: [URL: Task<URL?, Never>] = [:]
    private var automaticUploadNetworkTasks: [URL: Task<Void, Never>] = [:]
    private var activeExportCounts: [URL: Int] = [:]
    private var pendingPresentationURLs: Set<URL> = []
    @ObservationIgnored var copyRecordingFile: (URL) -> Bool = { url in
        RecordingClipboard.copy(fileURL: url, cleaningDirectory: url.deletingLastPathComponent())
    }
    @ObservationIgnored var copyCloudShareURL: @MainActor (URL) -> Void = { cloudURL in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cloudURL.absoluteString, forType: .string)
    }
    @ObservationIgnored var clipboardExportDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("capso-clipboard-exports", isDirectory: true)
    @ObservationIgnored var uploadLeaseDirectory: URL = FileManager.default.temporaryDirectory
    @ObservationIgnored var uploadRecordingFile: @MainActor (ShareCoordinator, URL, String) async throws -> URL = { shareCoordinator, fileURL, contentType in
        try await shareCoordinator.upload(file: fileURL, contentType: contentType)
    }
    @ObservationIgnored var cloneOrCopyArtifact: @Sendable (URL, URL) async throws -> Void = { source, destination in
        try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: destination)
    }
    @ObservationIgnored
    var exportRecordingArtifact: @Sendable (URL, ExportOptions, (@Sendable (Double) -> Void)?) async throws -> URL = { source, options, progress in
        try await VideoExporter.export(source: source, options: options, progress: progress)
    }
    private var automaticClipboardCopyTasks: [URL: Task<Bool, Never>] = [:]
    private var automaticClipboardCopyState: [URL: RecordingClipboardState] = [:]

    // Selection state
    private var selectedRect: CGRect = .zero
    private var selectedScreen: NSScreen?
    private var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var selectedTarget: RecordingTarget?
    private var activeSelectionMode: RecordingSelectionMode?
    private var currentSelectionStoresAsLastArea = true
    private var pendingToolbarDraft: RecordingToolbarDraft?
    private(set) var recordedMarkers: [RecordingMarker] = []

    // Current recording inputs (used by restart)
    private enum RecordingDestination {
        case editor(showsCursor: Bool)
        case preview(displayID: CGDirectDisplayID)
    }

    private var currentRecording: (request: RecordingRequest, destination: RecordingDestination)?
    private var currentRequest: RecordingRequest? { currentRecording?.request }
    @ObservationIgnored var previewSavePresentation = SavePanelPresentation.live

    private struct RecordedTake {
        let result: RecordingResult
        let telemetry: URL?
        let telemetrySnapshot: CursorTelemetryData?
        let cameraVideoURL: URL?
        let markers: [RecordingMarker]
        let codec: VideoCodec
        let destination: RecordingDestination
    }

    private struct RecordingDeliveryConfiguration {
        let completion: RecordingCompletion
        let destination: RecordingDestination
        let codec: VideoCodec
        let quality: ExportQuality
        let exportLocation: URL
        let autoCopyEnabled: Bool
        let autoUploadEnabled: Bool
        let shareCoordinator: ShareCoordinator?
    }

    private var pendingRestart: RecordedTake?
    private var isConfirmingDiscard = false
    private(set) var isStartingRecording = false
    private var recordingStartupTask: Task<Void, Never>?
    private var recordingSessionToken: UInt64 = 0
    private var launchedFromSetupCockpit = false
    private var lowDiskPreflightTask: Task<Void, Never>?
    @ObservationIgnored
    var startRecorderForTesting: (@MainActor (RecordingConfig, [CGWindowID]) async throws -> Void)?
    @ObservationIgnored
    var stopRecorderForTesting: (@MainActor () async throws -> RecordingResult)?
    @ObservationIgnored
    var preflightLowDiskConfirmationForTesting: (@MainActor () -> Bool)?
    @ObservationIgnored
    var preflightLowDiskConfirmationAsyncForTesting: (@MainActor () async -> Bool)?
    @ObservationIgnored
    var preflightKeyPressPermissionForTesting: (@MainActor () -> KeyPressOverlayPermissionDecision)?
    @ObservationIgnored
    var openVideoPanelURLsProvider: (() -> [URL])?
    @ObservationIgnored
    var availableCameraDeviceIDsProviderForTesting: (() -> [String])?
    @ObservationIgnored
    var deviceCatalogForTesting: CaptureDeviceCatalog?
    @ObservationIgnored
    var requestCameraAccessAndStartForTesting: (@MainActor () async throws -> Void)?
    @ObservationIgnored
    var showDiskSpaceLowToastForTesting: (@MainActor () -> Void)?
    @ObservationIgnored
    var additionalExcludedRecordingWindowsProvider: (@MainActor () -> [NSWindow?])?
    var escapeMonitorForTesting: RecordingEscapeMonitor { escapeMonitor }
    var discardConfirmationEscapeMonitorForTesting: RecordingEscapeMonitor { discardConfirmationEscapeMonitor }
    var recordingStartupTaskForTesting: Task<Void, Never>? { recordingStartupTask }
    var recordingSessionTokenForTesting: UInt64 { recordingSessionToken }
    var cameraPiPWindowForTesting: CameraPiPWindow? { cameraPiPWindow }

    func installExcludedCameraPiPForTesting(_ window: CameraPiPWindow) {
        cameraPiPWindow = window
        excludedCameraPiPWindowID = window.windowNumber > 0 ? CGWindowID(window.windowNumber) : nil
    }
    var teleprompterWindowForTesting: TeleprompterWindow? { teleprompterWindow }
    var selectionModeWindowForTesting: RecordingSelectionModeWindow? { selectionModeWindow }
    var selectionBorderWindowForTesting: StageSelectionFrameWindow? { selectionBorderWindow }
    var selectionDimensionBadgePanelForTesting: CaptureSelectionDimensionBadgePanel? { selectionDimensionBadgePanel }
    var borderWindowForTesting: RecordingBorderWindow? { borderWindow }
    var overlayWindowsForTesting: [CaptureOverlayWindow] { overlayWindows }
    var cockpitPanelForTesting: RecordingCockpitPanel? { cockpitPanel }
    var toolbarWindowForTesting: RecordingCockpitPanel? {
        cockpitPanel?.state.phase == .setup ? cockpitPanel : nil
    }
    var controlsWindowForTesting: RecordingCockpitPanel? {
        guard let phase = cockpitPanel?.state.phase, phase == .active || phase == .paused else {
            return nil
        }
        return cockpitPanel
    }
    @ObservationIgnored
    var showNoCameraAvailableAlertForTesting: (@MainActor () -> Void)?
    var cursorTelemetryForTesting: CursorTelemetry? {
        get { cursorTelemetry }
        set { cursorTelemetry = newValue }
    }
    var selectedRectForTesting: CGRect { selectedRect }
    var selectedTargetForTesting: RecordingTarget? { selectedTarget }

    init(settings: AppSettings, previewStack: CaptureResultStack? = nil) {
        self.settings = settings
        self.previewStack = previewStack ?? CaptureResultStack(settings: settings)
        CaptureDeviceCatalog.shared.prewarm()
        Task { @MainActor [weak self] in
            await self?.cameraManager.refreshDevicesAsync()
        }
        recorder.onStreamInterrupted = { [weak self] error in
            self?.handleRecordingInterrupted(error: error)
        }
        recorder.onDiskSpaceLow = { [weak self] in
            self?.handleDiskSpaceLow()
        }
        recorder.onAudioIssue = { [weak self] issue in
            self?.showAudioWarning(for: issue)
        }
        recorder.onPauseChanged = { [weak self] isPaused, hostTime in
            if isPaused {
                self?.cursorTelemetry?.pause(at: hostTime)
                self?.cameraManager.pauseRecording(at: hostTime)
                if self?.cockpitPanel?.state.phase == .active {
                    self?.cockpitPanel?.setPhase(.paused)
                }
            } else {
                self?.cursorTelemetry?.resume(at: hostTime)
                self?.cameraManager.resumeRecording(at: hostTime)
                if self?.cockpitPanel?.state.phase == .paused {
                    self?.cockpitPanel?.setPhase(.active)
                }
            }
        }
    }

    deinit {
        // RecordingEscapeMonitor cleans up its own tap/monitors in its deinit.
    }

    /// Whether the floating camera PiP overlay is currently shown.
    var isStandaloneCameraOverlayVisible: Bool {
        cameraPiPWindow?.isVisible == true
    }

    /// Toggles the floating camera PiP overlay on/off from the menu bar.
    func toggleStandaloneCameraOverlay() {
        if let pendingTask = standaloneCameraOverlayTask {
            pendingTask.cancel()
            standaloneCameraOverlayTask = nil
            dismissStandaloneCameraOverlay()
            return
        }

        if let pip = cameraPiPWindow {
            if pip.isVisible {
                if let cockpitPanel, cockpitPanel.state.phase == .setup {
                    cockpitPanel.setCameraSelection(enabled: false, deviceID: nil)
                    return
                }
                if isExcludedRecordingCameraPiP(pip) {
                    if pip.presentationModeActive {
                        pip.exitPresentationMode()
                    }
                    pip.orderOut(nil)
                    return
                }
                dismissStandaloneCameraOverlay()
                return
            }

            // Re-show the existing excluded PiP window so ScreenCaptureKit keeps excluding its window ID.
            pip.show()
            return
        }

        // Camera-only recording owns the hardware camera session directly via ScreenRecorder.
        if isRecording, case .cameraOnly = selectedTarget {
            return
        }

        if let cockpitPanel, cockpitPanel.state.phase == .setup {
            let preferredID = cameraManager.selectedDeviceID
                ?? CaptureDeviceCatalog.shared.cachedSnapshot()?.cameras.first?.id
            cockpitPanel.setCameraSelection(enabled: true, deviceID: preferredID)
            return
        }

        standaloneCameraOverlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.standaloneCameraOverlayTask = nil }
            do {
                if let startOverride = self.requestCameraAccessAndStartForTesting {
                    try await startOverride()
                } else {
                    try await self.cameraManager.requestAccessAndStart()
                }
                guard !Task.isCancelled else {
                    if self.excludedCameraPiPWindowID == nil {
                        self.cameraManager.stop()
                    }
                    return
                }
                self.showCameraPiP(standalone: !self.isRecording)
            } catch {
                guard !Task.isCancelled else { return }
                self.dismissStandaloneCameraOverlay()
                if error is CameraError {
                    self.showCameraPermissionDeniedAlert()
                }
            }
        }
    }

    private func isExcludedRecordingCameraPiP(_ window: CameraPiPWindow) -> Bool {
        guard let excludedID = excludedCameraPiPWindowID, window.windowNumber > 0 else {
            return false
        }
        return CGWindowID(window.windowNumber) == excludedID
    }

    private func dismissStandaloneCameraOverlay() {
        let hasActiveSidecarCameraRecording = excludedCameraPiPWindowID != nil
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        excludedCameraPiPWindowID = nil
        if !hasActiveSidecarCameraRecording {
            cameraManager.stop()
        }
    }

    // MARK: - Public API

    var canStartRecordingFlow: Bool {
        recorder.state == .idle
            && !isStartingRecording
            && countdownWindow == nil
            && cockpitPanel == nil
            && overlayWindows.isEmpty
    }

    /// Start the recording flow: show overlay for area selection.
    func startRecordingFlow() {
        guard canStartRecordingFlow, acquireRecordingPreFlightArbiterSlot() else { return }
        schedulePendingRecordingFlow { [weak self] in
            guard let self else { return }
            guard self.canStartRecordingFlow else {
                self.releaseRecordingPreFlightArbiterSlot()
                return
            }
            if self.showRememberedRecordingArea() {
                return
            }
            self.showAreaSelectionOverlay()
        }
    }

    /// Start a full-screen recording flow for the display under the pointer.
    /// The recording toolbar still appears before capture begins so the user
    /// can confirm camera, microphone, system audio, format, and countdown.
    func startFullScreenRecordingFlow() {
        guard canStartRecordingFlow, acquireRecordingPreFlightArbiterSlot() else { return }
        schedulePendingRecordingFlow { [weak self] in
            guard let self else { return }
            guard self.canStartRecordingFlow else {
                self.releaseRecordingPreFlightArbiterSlot()
                return
            }
            self.selectFullScreenForRecording()
        }
    }

    @discardableResult
    func startRecordingFlow(withSelectedArea rect: CGRect, screen: NSScreen) -> Bool {
        guard canStartRecordingFlow, acquireRecordingPreFlightArbiterSlot() else { return false }
        cancelPendingRecordingFlowWorkItem()
        handleAreaSelected(rect: rect, screen: screen)
        return true
    }

    private func cancelPendingRecordingFlowWorkItem() {
        pendingRecordingFlowToken &+= 1
        pendingRecordingFlowWorkItem?.cancel()
        pendingRecordingFlowWorkItem = nil
    }

    private func schedulePendingRecordingFlow(_ action: @escaping @MainActor () -> Void) {
        cancelPendingRecordingFlowWorkItem()
        let token = pendingRecordingFlowToken
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingRecordingFlowToken == token else { return }
                self.pendingRecordingFlowWorkItem = nil
                action()
            }
        }
        pendingRecordingFlowWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    @discardableResult
    private func acquireRecordingPreFlightArbiterSlot() -> Bool {
        guard let overlaySessionArbiter else { return true }
        guard let handle = overlaySessionArbiter.acquire(
            keeping: arbiterHandle,
            kind: .recordingPreFlight,
            canYield: { [weak self] in
                guard let self else { return true }
                return self.recorder.state == .idle && !self.isStartingRecording
            },
            onPreempt: { [weak self] in
                self?.preemptPendingRecordingFlow()
            }
        ) else {
            return false
        }
        arbiterHandle = handle
        return true
    }

    private func releaseRecordingPreFlightArbiterSlot() {
        guard let handle = arbiterHandle else { return }
        arbiterHandle = nil
        overlaySessionArbiter?.release(handle)
    }

    private func preemptPendingRecordingFlow() {
        arbiterHandle = nil
        cancelPendingRecordingFlowWorkItem()
        dismissOverlay()
        cancelPendingRecordingFlow(allowSoftExit: false)
    }

    // MARK: - Step 1: Area Selection

    private func showAreaSelectionOverlay() {
        cancelPendingSelectionTasks()
        presentSelectionOverlay(mode: .area, selectedMode: .area)
    }

    private func cancelPendingSelectionTasks() {
        selectionFlowToken &+= 1
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
        cameraSelectionTask?.cancel()
        cameraSelectionTask = nil
    }

    private var floatingSelectionPanels: [NSWindow] {
        [selectionModeWindow, cameraPiPWindow, teleprompterWindow].compactMap { $0 }
    }

    private func requestWindowSelectionOverlay() {
        cancelPendingSelectionTasks()
        let flowToken = selectionFlowToken
        let fallbackMode = Self.windowEnumerationFallbackMode(
            activeMode: activeSelectionMode ?? cockpitPanel?.state.selectionMode
        )
        windowSelectionTask = Task { [weak self] in
            guard let self else { return }
            let excludedWindows: [NSWindow] = self.overlayWindows + self.floatingSelectionPanels
            let excludedIDs = Set(excludedWindows.map { CGWindowID($0.windowNumber) })
            do {
                let windows = try await ContentEnumerator.windows()
                    .filter { !excludedIDs.contains($0.id) }
                guard !Task.isCancelled, self.selectionFlowToken == flowToken else { return }
                guard !windows.isEmpty else {
                    fallBackFromWindowSelection(to: fallbackMode)
                    return
                }
                showWindowSelectionOverlay(windows: windows)
            } catch {
                guard !Task.isCancelled, self.selectionFlowToken == flowToken else { return }
                fallBackFromWindowSelection(to: fallbackMode)
                print("Window enumeration failed: \(error)")
            }
        }
    }

    private func fallBackFromWindowSelection(to mode: RecordingSelectionMode) {
        if activeSelectionMode == nil {
            showAreaSelectionOverlay()
        } else {
            selectionModeWindow?.setSelectedMode(mode)
            CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        }
    }

    private func showWindowSelectionOverlay(windows: [WindowInfo]) {
        presentSelectionOverlay(mode: .windowSelection(windows), selectedMode: .window)
    }

    private func presentSelectionOverlay(
        mode: CaptureOverlayMode,
        selectedMode: RecordingSelectionMode
    ) {
        let currentDisplayIDs = NSScreen.screens.map(\.displayID)
        let existingDisplayIDs = overlayWindows.map(\.displayID)

        if !overlayWindows.isEmpty && existingDisplayIDs == currentDisplayIDs {
            activeSelectionMode = selectedMode
            for overlay in overlayWindows {
                overlay.switchSelectionMode(to: mode)
            }
            if let selectionModeWindow {
                selectionModeWindow.setSelectedMode(selectedMode)
            } else {
                showSelectionModeWindow(selectedMode: selectedMode)
            }
            CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
            if selectedMode == .area {
                CaptureOverlayWindow.attachWindowSnapCandidates(
                    to: overlayWindows, excluding: floatingSelectionPanels
                )
            }
            return
        }

        dismissOverlay()
        activeSelectionMode = selectedMode

        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true,
                allowsMultiWindowSelection: false,
                smartSelection: .recording
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.handleAreaSelected(rect: rect, screen: screen)
            }
            overlay.onWindowSelected = { [weak self] window in
                self?.dismissOverlay()
                self?.handleWindowSelected(window)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
                self?.dismissToolbarUI()
                self?.selectedTarget = nil
                self?.releaseRecordingPreFlightArbiterSlot()
            }
            overlay.onSpaceToggle = { [weak self] in
                guard let self else { return }
                if self.activeSelectionMode == .window {
                    self.showAreaSelectionOverlay()
                } else {
                    self.requestWindowSelectionOverlay()
                }
            }
            overlay.onShortcutAction = { [weak self] action in
                self?.handleRecordingModeRequest(RecordingSelectionMode(action: action))
            }
            overlay.activate(mode: mode, makeKey: false)
            overlayWindows.append(overlay)
        }

        CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
        showSelectionModeWindow(selectedMode: selectedMode)
        if selectedMode == .area {
            CaptureOverlayWindow.attachWindowSnapCandidates(
                to: overlayWindows, excluding: floatingSelectionPanels
            )
        }
    }

    private func showRememberedRecordingArea() -> Bool {
        guard settings.rememberLastRecordingArea else { return false }
        return selectLastRecordingArea()
    }

    @discardableResult
    private func selectLastRecordingArea() -> Bool {
        guard let selection = settings.lastRecordingArea else { return false }

        guard case let .area(x, y, width, height, screenID) = selection,
              width > 5,
              height > 5,
              let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
            return false
        }

        let screenBounds = CGRect(origin: .zero, size: screen.frame.size)
        let rect = CaptureSelectionGeometry.move(
            CGRect(x: x, y: y, width: width, height: height),
            by: .zero,
            in: screenBounds
        )
        dismissOverlay()
        if let draft = cockpitPanel?.toolbarState.draftSnapshot() {
            pendingToolbarDraft = draft
        }
        dismissToolbarUI(keepCamera: true, keepTeleprompter: true, keepToolbarDraft: true)
        handleAreaSelected(rect: rect, screen: screen, selectionMode: .lastArea)
        return true
    }

    private var canUseLastRecordingArea: Bool {
        guard let selection = settings.lastRecordingArea,
              case let .area(_, _, width, height, screenID) = selection else {
            return false
        }
        return width > 5
            && height > 5
            && NSScreen.screens.contains(where: { $0.displayID == screenID })
    }

    private func handleRecordingModeRequest(_ mode: RecordingSelectionMode) {
        switch mode {
        case .area:
            showAreaSelectionOverlay()
        case .window:
            requestWindowSelectionOverlay()
        case .fullScreen:
            selectFullScreenForRecording()
        case .lastArea:
            if !selectLastRecordingArea() {
                selectionModeWindow?.setSelectedMode(Self.windowEnumerationFallbackMode(activeMode: activeSelectionMode))
                NSSound.beep()
            }
        case .cameraOnly:
            selectCameraOnlyForRecording()
        }
    }

    func selectCameraOnlyForRecording() {
        cancelPendingSelectionTasks()
        let flowToken = selectionFlowToken
        let fallbackMode = Self.windowEnumerationFallbackMode(
            activeMode: activeSelectionMode ?? cockpitPanel?.state.selectionMode
        )
        let preferredDeviceID = cameraManager.selectedDeviceID
        let targetScreen = CaptureOverlayWindow.screenUnderPointer ?? NSScreen.main ?? NSScreen.screens.first

        if let provider = availableCameraDeviceIDsProviderForTesting {
            completeCameraOnlySelection(
                availableIDs: provider(),
                preferredDeviceID: preferredDeviceID,
                targetScreen: targetScreen,
                fallbackMode: fallbackMode
            )
            return
        }

        if let cached = CaptureDeviceCatalog.shared.cachedSnapshot(), !cached.cameras.isEmpty {
            cameraManager.refreshDevices(force: false)
            completeCameraOnlySelection(
                availableIDs: cached.cameras.map(\.id),
                preferredDeviceID: preferredDeviceID,
                targetScreen: targetScreen,
                fallbackMode: fallbackMode
            )
            return
        }

        cameraSelectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = await CaptureDeviceCatalog.shared.snapshotAsync(forceRefresh: false)
            guard !Task.isCancelled, self.selectionFlowToken == flowToken else { return }
            await self.cameraManager.refreshDevicesAsync(force: false)
            guard !Task.isCancelled, self.selectionFlowToken == flowToken else { return }
            let availableIDs: [String]
            if !snapshot.cameras.isEmpty {
                availableIDs = snapshot.cameras.map(\.id)
            } else if let defaultID = await CaptureDeviceCatalog.shared.defaultCameraIDAsync() {
                guard !Task.isCancelled, self.selectionFlowToken == flowToken else { return }
                availableIDs = [defaultID]
            } else {
                availableIDs = []
            }
            guard self.selectionFlowToken == flowToken else { return }
            self.cameraSelectionTask = nil
            self.completeCameraOnlySelection(
                availableIDs: availableIDs,
                preferredDeviceID: preferredDeviceID,
                targetScreen: targetScreen,
                fallbackMode: fallbackMode
            )
        }
    }

    private func completeCameraOnlySelection(
        availableIDs: [String],
        preferredDeviceID: String?,
        targetScreen: NSScreen?,
        fallbackMode: RecordingSelectionMode
    ) {
        let resolvedDeviceID: String?
        if let selectedID = preferredDeviceID, availableIDs.contains(selectedID) {
            resolvedDeviceID = selectedID
        } else {
            resolvedDeviceID = availableIDs.first
        }

        guard let deviceID = resolvedDeviceID else {
            selectionModeWindow?.setSelectedMode(fallbackMode)
            cockpitPanel?.state.selectionMode = fallbackMode
            showNoCameraAvailableAlert()
            CaptureOverlayWindow.focusOverlayUnderPointer(overlayWindows)
            return
        }

        guard let screen = targetScreen ?? NSScreen.main ?? NSScreen.screens.first else {
            selectionModeWindow?.setSelectedMode(fallbackMode)
            return
        }

        dismissOverlay()
        if let draft = cockpitPanel?.toolbarState.draftSnapshot() {
            pendingToolbarDraft = draft
        }
        dismissToolbarUI(keepTeleprompter: true, keepToolbarDraft: true)
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        currentSelectionStoresAsLastArea = false
        selectedRect = CGRect(origin: .zero, size: screen.frame.size)
        selectedTarget = .cameraOnly(deviceID: deviceID)
        cameraManager.selectedDeviceID = deviceID

        // Center the toolbar nicely on the lower third of the visible screen.
        let visible = screen.visibleFrame
        let anchorGlobalRect = CGRect(
            x: visible.midX - 250,
            y: visible.minY + 140,
            width: 500,
            height: 200
        )
        let anchorViewRect = CGRect(
            x: anchorGlobalRect.origin.x - screen.frame.origin.x,
            y: anchorGlobalRect.origin.y - screen.frame.origin.y,
            width: anchorGlobalRect.width,
            height: anchorGlobalRect.height
        )
        showToolbar(
            selectionViewRect: anchorViewRect,
            screen: screen,
            selectionMode: .cameraOnly,
            isCameraOnly: true,
            initialCameraDeviceID: deviceID
        )
    }

    private func showNoCameraAvailableAlert() {
        if let showNoCameraAvailableAlertForTesting {
            showNoCameraAvailableAlertForTesting()
            return
        }
        ToastPresenter.shared.show(
            message: String(localized: "No Camera Found") + " — " + String(localized: "Connect or enable a camera to use Camera Only recording mode."),
            icon: "exclamationmark.triangle.fill",
            iconColor: .recoveryWarning,
            screen: selectedScreen ?? CaptureOverlayWindow.screenUnderPointer,
            level: OverlayWindowLevel.stageControls,
            surface: .darkHUD,
            autoDismissAfter: 4.0
        )
    }

    private func selectFullScreenForRecording() {
        guard let screen = CaptureOverlayWindow.screenUnderPointer else {
            dismissToolbarUI()
            selectedTarget = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }

        dismissOverlay()
        if let draft = cockpitPanel?.toolbarState.draftSnapshot() {
            pendingToolbarDraft = draft
        }
        dismissToolbarUI(keepCamera: true, keepTeleprompter: true, keepToolbarDraft: true)
        handleAreaSelected(
            rect: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            storesAsLastArea: false,
            selectionMode: .fullScreen
        )
    }

    private func showSelectionModeWindow(selectedMode: RecordingSelectionMode) {
        guard let screen = CaptureOverlayWindow.screenUnderPointer else {
            return
        }

        let window = RecordingSelectionModeWindow(
            screen: screen,
            selectedMode: selectedMode,
            canUseLastArea: canUseLastRecordingArea,
            onSelect: { [weak self] mode in
                self?.handleRecordingModeRequest(mode)
            },
            onCancel: { [weak self] in
                self?.dismissOverlay()
                self?.dismissToolbarUI()
                self?.selectedTarget = nil
                self?.releaseRecordingPreFlightArbiterSlot()
            },
            onHover: { [weak self] isOver in
                self?.overlayWindows.forEach { $0.setPointerOverPanel(isOver) }
            }
        )
        window.show()
        selectionModeWindow = window
    }

    static func windowEnumerationFallbackMode(
        activeMode: RecordingSelectionMode?
    ) -> RecordingSelectionMode {
        activeMode ?? .area
    }

    private func handleAreaSelected(
        rect: CGRect,
        screen: NSScreen,
        storesAsLastArea: Bool = true,
        selectionMode: RecordingSelectionMode = .area
    ) {
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        currentSelectionStoresAsLastArea = storesAsLastArea
        if storesAsLastArea {
            settings.lastRecordingArea = .area(rect: rect, screenID: screen.displayID)
        }

        // `rect` comes from the overlay view in view-local coordinates:
        // (0,0) at the screen's bottom-left, width/height = screen dimensions.
        // Convert to the display-local top-down coord system that every
        // downstream consumer expects (ScreenCaptureKit, CountdownWindow,
        // RecordingCockpitPanel, showBorder — all of them do `+ origin` to
        // turn this back into global AppKit coords).
        let screenFrame = screen.frame
        let flippedY = screenFrame.height - rect.maxY
        selectedRect = CGRect(
            x: rect.origin.x,
            y: flippedY,
            width: rect.width,
            height: rect.height
        )
        selectedTarget = .displayArea(displayID: screen.displayID, rect: selectedRect)

        showToolbar(selectionViewRect: rect, screen: screen, selectionMode: selectionMode)
    }

    private func handleWindowSelected(_ window: WindowInfo) {
        guard let screen = screenWithLargestIntersection(forGlobalTopLeftRect: window.frame) else {
            dismissToolbarUI()
            selectedTarget = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }
        // Place the controls on the visible portion. ScreenCaptureKit records the entire window.
        let visible = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame, displayBounds: CGDisplayBounds(screen.displayID)
        )
        guard !visible.isNull, !visible.isEmpty else {
            dismissToolbarUI()
            selectedTarget = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        selectedRect = visible
        selectedTarget = .window(windowID: window.id)
        var viewRect = visible
        viewRect.origin.y = screen.frame.height - visible.maxY
        showToolbar(selectionViewRect: viewRect, screen: screen, windowSize: window.frame.size, selectionMode: .window)
    }

    private func screenWithLargestIntersection(forGlobalTopLeftRect rect: CGRect) -> NSScreen? {
        let screensByVisibleArea = NSScreen.screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let intersection = rect.intersection(CGDisplayBounds(screen.displayID))
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return (screen, intersection.width * intersection.height)
        }
        return screensByVisibleArea.max { $0.area < $1.area }?.screen
    }

    // MARK: - Step 2: Recording Cockpit

    private func showToolbar(
        selectionViewRect: CGRect,
        screen: NSScreen,
        windowSize: CGSize? = nil,
        selectionMode: RecordingSelectionMode = .area,
        isCameraOnly: Bool = false,
        initialCameraDeviceID: String? = nil
    ) {
        // `selectionViewRect` is view-local (0-based, bottom-left origin on
        // the given screen). Convert to GLOBAL AppKit screen coordinates for
        // `StageSelectionFrameWindow` and `CameraPiPWindow`.
        let globalSelectionRect = CGRect(
            x: selectionViewRect.origin.x + screen.frame.origin.x,
            y: selectionViewRect.origin.y + screen.frame.origin.y,
            width: selectionViewRect.width,
            height: selectionViewRect.height
        )

        closeSelectionBorderWindow()
        if !isCameraOnly {
            showInteractiveSelectionBorder(globalSelectionRect: globalSelectionRect, screen: screen)
        }

        let hasLiveCameraPiP = !isCameraOnly && cameraPiPWindow != nil
        if hasLiveCameraPiP, let pip = cameraPiPWindow {
            let currentPiPFrame = pip.restartRestorationState.restoredFrame
            let isInBounds = screen.visibleFrame.contains(currentPiPFrame)
            pip.updateRecordingFrame(globalSelectionRect, reposition: !isInBounds)
        }
        let resolvedInitialCameraID = initialCameraDeviceID
            ?? (hasLiveCameraPiP ? cameraManager.selectedDeviceID : nil)
        let initialDraft = pendingToolbarDraft
        pendingToolbarDraft = nil

        cockpitPanel?.close()
        let panel = RecordingCockpitPanel(
            phase: .setup,
            selectionMode: selectionMode,
            canUseLastArea: canUseLastRecordingArea,
            selectionRect: globalSelectionRect,
            windowSize: windowSize,
            screen: screen,
            settings: settings,
            recorder: recorder,
            isCameraOnly: isCameraOnly,
            initialCameraEnabled: hasLiveCameraPiP,
            initialCameraDeviceID: resolvedInitialCameraID,
            teleprompterEnabled: teleprompterWindow != nil,
            initialDraft: initialDraft,
            deviceCatalog: deviceCatalogForTesting ?? .shared,
            onSelectMode: { [weak self] mode in
                self?.handleCockpitModeSelected(mode)
            },
            onRecord: { [weak self] request in
                self?.handleToolbarRecord(request, isCameraOnly: isCameraOnly)
            },
            onCameraToggled: { [weak self] enabled, deviceID in
                guard let self else { return false }
                if case .cameraOnly = self.selectedTarget {
                    if enabled, let deviceID {
                        self.cameraManager.selectedDeviceID = deviceID
                        self.selectedTarget = .cameraOnly(deviceID: deviceID)
                    }
                    return enabled
                }
                if enabled {
                    if let deviceID {
                        self.cameraManager.selectedDeviceID = deviceID
                    }
                    self.cameraManager.stop()
                    do {
                        try await self.cameraManager.requestAccessAndStart()
                        self.showCameraPiP()
                        return true
                    } catch {
                        self.cameraPiPWindow?.close()
                        self.cameraPiPWindow = nil
                        self.cameraManager.stop()
                        if error is CameraError {
                            self.showCameraPermissionDeniedAlert()
                        }
                        return false
                    }
                } else {
                    self.cameraPiPWindow?.close()
                    self.cameraPiPWindow = nil
                    self.cameraManager.stop()
                    return true
                }
            },
            onChangeArea: { [weak self] in
                self?.enterAreaReselection()
            },
            onCancel: { [weak self] in
                self?.cancelPendingRecordingFlow()
            },
            onCameraSettingsChanged: { [weak self] in
                self?.cameraPiPWindow?.applySettings()
            },
            onToggleTeleprompter: { [weak self] in
                self?.toggleTeleprompter()
            },
            onStop: { [weak self] in self?.stopRecording() },
            onPause: { [weak self] in self?.pauseRecording() },
            onResume: { [weak self] in self?.resumeRecording() },
            onRestart: { [weak self] in self?.confirmDiscard(.restart) },
            onDelete: { [weak self] in self?.confirmDiscard(.delete) },
            onAddMarker: { [weak self] in self?.addRecordingMarker() }
        )
        panel.onFrameDidChange = { [weak self, weak panel] frame in
            guard let self, let panel else { return }
            self.teleprompterWindow?.syncToCockpitFrame(frame)
            if !isCameraOnly,
               panel.state.phase == .setup,
               let activeScreen = self.selectedScreen,
               let rect = self.appKitRecordingFrame() {
                self.updateSelectionDimensionBadge(globalSelectionRect: rect, screen: activeScreen)
            }
        }
        cockpitPanel = panel
        panel.show()
        if !isCameraOnly {
            updateSelectionDimensionBadge(globalSelectionRect: globalSelectionRect, screen: screen)
        }
        teleprompterWindow?.cockpitFrameProvider = { [weak self] in
            guard let cockpit = self?.cockpitPanel, cockpit.isVisible else { return nil }
            return cockpit.frame
        }
        teleprompterWindow?.syncToCockpitFrame(panel.frame)

        installEscapeMonitors()
    }

    private func showInteractiveSelectionBorder(globalSelectionRect: CGRect, screen: NSScreen) {
        let border = StageSelectionFrameWindow(
            screen: screen,
            dragBounds: screen.frame,
            level: OverlayWindowLevel.selectionOverlay
        )
        if case .displayArea = selectedTarget {
            border.onSelectionRectChanged = { [weak self] updatedGlobalRect in
                self?.handleInteractiveSelectionBorderChanged(updatedGlobalRect, on: screen, persistLastArea: false)
            }
            border.onSelectionRectChangeEnded = { [weak self] finalGlobalRect in
                self?.handleInteractiveSelectionBorderChanged(finalGlobalRect, on: screen, persistLastArea: true)
            }
            border.apply(.liveInteractive(selectionRect: globalSelectionRect), dragBounds: screen.frame)
        } else {
            border.apply(.livePassive(selectionRect: globalSelectionRect), dragBounds: screen.frame)
        }
        selectionBorderWindow = border
        updateSelectionDimensionBadge(globalSelectionRect: globalSelectionRect, screen: screen)
    }

    private func updateSelectionDimensionBadge(globalSelectionRect: CGRect, screen: NSScreen) {
        let badge = selectionDimensionBadgePanel ?? CaptureSelectionDimensionBadgePanel(
            level: OverlayWindowLevel.stageFrame
        )
        badge.update(
            selectionRect: globalSelectionRect,
            screenScale: screen.backingScaleFactor,
            visibleFrame: screen.visibleFrame,
            topExclusionY: cockpitPanel?.frame.minY
        )
        badge.show()
        selectionDimensionBadgePanel = badge
    }

    private func closeSelectionDimensionBadgePanel() {
        selectionDimensionBadgePanel?.orderOut(nil)
        selectionDimensionBadgePanel?.close()
        selectionDimensionBadgePanel = nil
    }

    private func handleCockpitModeSelected(_ mode: RecordingSelectionMode) {
        if let draft = cockpitPanel?.toolbarState.draftSnapshot() {
            pendingToolbarDraft = draft
        }
        if mode == .cameraOnly {
            // Preserve the active selection border & cockpit until camera availability succeeds;
            // `activateCameraOnlyMode` tears them down once a camera device is resolved.
            handleRecordingModeRequest(mode)
            return
        }
        dismissToolbarUI(
            keepCamera: true,
            keepTeleprompter: true,
            keepToolbarDraft: true
        )
        handleRecordingModeRequest(mode)
    }

    func handleInteractiveSelectionBorderChanged(
        _ globalRect: CGRect,
        on screen: NSScreen,
        persistLastArea: Bool
    ) {
        let viewRect = CGRect(
            x: globalRect.origin.x - screen.frame.origin.x,
            y: globalRect.origin.y - screen.frame.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
        let flippedY = screen.frame.height - viewRect.maxY
        selectedRect = CGRect(
            x: viewRect.origin.x,
            y: flippedY,
            width: viewRect.width,
            height: viewRect.height
        )
        selectedTarget = .displayArea(displayID: screen.displayID, rect: selectedRect)
        cockpitPanel?.updateSelectionRect(globalRect, screen: screen)
        updateSelectionDimensionBadge(globalSelectionRect: globalRect, screen: screen)
        cameraPiPWindow?.updateRecordingFrame(globalRect, reposition: false)
        if persistLastArea && currentSelectionStoresAsLastArea {
            settings.lastRecordingArea = .area(rect: viewRect, screenID: screen.displayID)
        }
    }

    func toggleTeleprompter() {
        if teleprompterWindow != nil {
            closeTeleprompter()
            return
        }
        guard let screen = selectedScreen ?? CaptureOverlayWindow.screenUnderPointer ?? NSScreen.main ?? NSScreen.screens.first else {
            return
        }
        let cockpitFrame = cockpitPanel?.isVisible == true ? cockpitPanel?.frame : nil
        let window = TeleprompterWindow(
            screen: screen,
            settings: settings,
            dockedBelowCockpitFrame: cockpitFrame
        )
        window.cockpitFrameProvider = { [weak self] in
            guard let cockpit = self?.cockpitPanel, cockpit.isVisible else { return nil }
            return cockpit.frame
        }
        window.onClose = { [weak self] in
            self?.teleprompterWindow = nil
            self?.cockpitPanel?.setTeleprompterEnabled(false)
        }
        teleprompterWindow = window
        cockpitPanel?.setTeleprompterEnabled(true)
        window.show()
    }

    func closeTeleprompter() {
        teleprompterWindow?.onClose = nil
        teleprompterWindow?.cockpitFrameProvider = nil
        teleprompterWindow?.close()
        teleprompterWindow = nil
        cockpitPanel?.setTeleprompterEnabled(false)
    }

    private func installEscapeMonitors() {
        escapeMonitor.start()
    }

    private func removeEscapeMonitors() {
        escapeMonitor.stop()
    }

    private func cancelPendingRecordingFlow(allowSoftExit: Bool = true) {
        // The countdown and startup preflight promise one Escape to cancel, even during a restart.
        if allowSoftExit && countdownWindow == nil && recordingStartupTask == nil && !isStartingRecording {
            if let teleprompterWindow, teleprompterWindow.isVisible, teleprompterWindow.state.isEditing {
                teleprompterWindow.state.isEditing = false
                return
            }
            if cameraPiPWindow?.presentationModeActive == true {
                cameraPiPWindow?.exitPresentationMode()
                return
            }
        }

        guard recorder.state == .idle else { return }

        recordingSessionToken &+= 1
        lowDiskPreflightTask?.cancel()
        lowDiskPreflightTask = nil
        if let sheet = cockpitPanel?.attachedSheet {
            cockpitPanel?.endSheet(sheet, returnCode: .cancel)
        }
        isStartingRecording = false
        launchedFromSetupCockpit = false

        cancelPendingRecordingFlowWorkItem()
        cancelPendingSelectionTasks()
        dismissOverlay()
        recordingStartupTask?.cancel()
        countdownWindow?.cancel()
        countdownWindow = nil
        restorePreviousRecording()
        desktopIconsCover?.setHiddenForRecording(false)
        dismissToolbarUI()
        selectedTarget = nil
        releaseRecordingPreFlightArbiterSlot()
    }

    private func enterAreaReselection() {
        if let draft = cockpitPanel?.toolbarState.draftSnapshot() {
            pendingToolbarDraft = draft
        }
        dismissToolbarUI(keepCamera: true, keepTeleprompter: true, keepToolbarDraft: true)
        showAreaSelectionOverlay()
    }

    private func handleToolbarRecord(_ request: RecordingRequest, isCameraOnly: Bool) {
        if case .cameraOnly(let existingID) = selectedTarget {
            selectedTarget = .cameraOnly(deviceID: request.cameraDeviceID ?? existingID)
        }
        let keepCameraPiP = !isCameraOnly && request.cameraEnabled
        if !keepCameraPiP {
            standaloneCameraOverlayTask?.cancel()
            standaloneCameraOverlayTask = nil
            cameraPiPWindow?.close()
            cameraPiPWindow = nil
            cameraManager.stop()
        }
        if isCameraOnly {
            closeSelectionBorderWindow()
        }
        // Pause recording Escape routing before running preflight confirmations
        // (low disk space, Input Monitoring permission). Routing is explicitly re-installed
        // when entering the countdown or restoring `.setup`.
        removeEscapeMonitors()
        if let cameraDeviceID = request.cameraDeviceID {
            cameraManager.selectedDeviceID = cameraDeviceID
        }
        startRecording(request, fromSetupCockpit: cockpitPanel != nil)
    }

    private func closeSelectionBorderWindow() {
        selectionBorderWindow?.apply(.hidden)
        selectionBorderWindow?.close()
        selectionBorderWindow = nil
        closeSelectionDimensionBadgePanel()
    }

    private func showCountdownSelectionBorderIfNeeded(on screen: NSScreen) {
        closeSelectionDimensionBadgePanel()
        guard let globalFrame = appKitRecordingFrame() else { return }
        let border = selectionBorderWindow ?? StageSelectionFrameWindow(
            screen: screen,
            dragBounds: screen.frame,
            level: OverlayWindowLevel.recordingBorder
        )
        border.level = OverlayWindowLevel.recordingBorder
        border.onSelectionRectChanged = nil
        border.onSelectionRectChangeEnded = nil
        border.apply(.countdownPassive(selectionRect: globalFrame), dragBounds: screen.frame)
        selectionBorderWindow = border
    }

    private func dismissToolbarUI(
        keepCamera: Bool = false,
        keepTeleprompter: Bool = false,
        keepSelectionBorder: Bool = false,
        keepToolbarDraft: Bool = false,
        removeEscapeMonitors shouldRemoveEscapeMonitors: Bool = true
    ) {
        cancelPendingSelectionTasks()
        if let sheet = cockpitPanel?.attachedSheet {
            cockpitPanel?.endSheet(sheet, returnCode: .cancel)
        }
        cockpitPanel?.close()
        cockpitPanel = nil
        if !keepToolbarDraft {
            pendingToolbarDraft = nil
        }
        if !keepSelectionBorder {
            closeSelectionBorderWindow()
        }
        if !keepCamera {
            standaloneCameraOverlayTask?.cancel()
            standaloneCameraOverlayTask = nil
            cameraPiPWindow?.close()
            cameraPiPWindow = nil
            cameraManager.stop()
        }
        if !keepTeleprompter {
            closeTeleprompter()
        }
        if shouldRemoveEscapeMonitors {
            removeEscapeMonitors()
        }
    }

    private func ensureCockpitPanelForRecording(
        phase: RecordingCockpitState.Phase,
        request: RecordingRequest
    ) -> RecordingCockpitPanel? {
        if let existing = cockpitPanel {
            existing.setPhase(phase)
            existing.orderFrontRegardless()
            return existing
        }
        guard let screen = selectedScreen ?? CaptureOverlayWindow.screenUnderPointer ?? NSScreen.main ?? NSScreen.screens.first else {
            return nil
        }
        let isCameraOnly: Bool
        if case .cameraOnly = selectedTarget {
            isCameraOnly = true
        } else {
            isCameraOnly = false
        }
        let panel = RecordingCockpitPanel(
            phase: phase,
            selectionMode: isCameraOnly ? .cameraOnly : .area,
            canUseLastArea: canUseLastRecordingArea,
            selectionRect: appKitRecordingFrame() ?? .zero,
            screen: screen,
            settings: settings,
            recorder: recorder,
            isCameraOnly: isCameraOnly,
            initialCameraEnabled: !isCameraOnly && request.cameraEnabled,
            initialCameraDeviceID: request.cameraDeviceID,
            teleprompterEnabled: teleprompterWindow != nil,
            deviceCatalog: deviceCatalogForTesting ?? .shared,
            onStop: { [weak self] in self?.stopRecording() },
            onPause: { [weak self] in self?.pauseRecording() },
            onResume: { [weak self] in self?.resumeRecording() },
            onRestart: { [weak self] in self?.confirmDiscard(.restart) },
            onDelete: { [weak self] in self?.confirmDiscard(.delete) },
            onAddMarker: { [weak self] in self?.addRecordingMarker() }
        )
        panel.onFrameDidChange = { [weak self] frame in
            self?.teleprompterWindow?.syncToCockpitFrame(frame)
        }
        cockpitPanel = panel
        panel.orderFrontRegardless()
        teleprompterWindow?.cockpitFrameProvider = { [weak self] in
            guard let cockpit = self?.cockpitPanel, cockpit.isVisible else { return nil }
            return cockpit.frame
        }
        teleprompterWindow?.syncToCockpitFrame(panel.frame)
        return panel
    }

    /// Hook allowing sibling modules (such as `CameraPiPWindow`'s quick pill) to register
    /// auxiliary recording windows for ScreenCaptureKit exclusion before `startRecording` runs.
    func additionalExcludedRecordingWindows() -> [NSWindow?] {
        var windows = additionalExcludedRecordingWindowsProvider?() ?? []
        if let quickPill = cameraPiPWindow?.quickPillWindowForExclusion {
            windows.append(quickPill)
        }
        return windows
    }

    // MARK: - Step 3: Start Recording

    private func startRecording(
        _ request: RecordingRequest,
        restoredCameraPiPState: CameraPiPRestorationState? = nil,
        fromSetupCockpit: Bool = false
    ) {
        guard !isStartingRecording, countdownWindow == nil, recorder.state == .idle else {
            closeSelectionBorderWindow()
            restorePreviousRecording()
            return
        }

        cancelPendingSelectionTasks()
        dismissOverlay()

        recordingSessionToken &+= 1
        let sessionToken = recordingSessionToken
        launchedFromSetupCockpit = fromSetupCockpit && cockpitPanel != nil
        isStartingRecording = true

        // Enter `.preflighting`: cockpit drops key status, disables action buttons,
        // and stays ordered-in (`windowNumber > 0`, `sharingType = .none`).
        let panel = ensureCockpitPanelForRecording(phase: .preflighting, request: request)

        if let syncConfirm = preflightLowDiskConfirmationForTesting {
            guard syncConfirm() else {
                handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                return
            }
            continueRecordingAfterLowDiskPreflight(
                request: request,
                restoredCameraPiPState: restoredCameraPiPState,
                sessionToken: sessionToken
            )
            return
        }

        if let asyncConfirm = preflightLowDiskConfirmationAsyncForTesting {
            lowDiskPreflightTask?.cancel()
            lowDiskPreflightTask = Task { @MainActor [weak self] in
                let confirmed = await asyncConfirm()
                guard let self, self.recordingSessionToken == sessionToken else { return }
                self.lowDiskPreflightTask = nil
                if confirmed {
                    self.continueRecordingAfterLowDiskPreflight(
                        request: request,
                        restoredCameraPiPState: restoredCameraPiPState,
                        sessionToken: sessionToken
                    )
                } else {
                    self.handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                }
            }
            return
        }

        if settings.warnAboutLowDiskSpace,
           let available = DiskSpace.availableBytesForRecording(exportingTo: settings.exportLocation),
           available < DiskSpace.recommendedToStartRecording,
           let panel {
            presentNonModalLowDiskConfirmation(
                on: panel,
                availableBytes: available,
                request: request,
                restoredCameraPiPState: restoredCameraPiPState,
                sessionToken: sessionToken
            )
            return
        }

        continueRecordingAfterLowDiskPreflight(
            request: request,
            restoredCameraPiPState: restoredCameraPiPState,
            sessionToken: sessionToken
        )
    }

    private func presentNonModalLowDiskConfirmation(
        on panel: RecordingCockpitPanel,
        availableBytes: Int64,
        request: RecordingRequest,
        restoredCameraPiPState: CameraPiPRestorationState?,
        sessionToken: UInt64
    ) {
        // Ensure the pre-recording selection frame never occludes the attached disk-space sheet.
        selectionBorderWindow?.apply(.hidden)
        closeSelectionDimensionBadgePanel()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Your disk is almost full")
        let free = ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
        alert.informativeText = String(localized: "Only \(free) is free. The recording will be stopped automatically if space runs out.")
        alert.addButton(withTitle: String(localized: "Record Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't warn me again")

        alert.beginSheetModal(for: panel) { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, self.recordingSessionToken == sessionToken else { return }
                if alert.suppressionButton?.state == .on {
                    self.settings.warnAboutLowDiskSpace = false
                }
                if response == .alertFirstButtonReturn {
                    self.continueRecordingAfterLowDiskPreflight(
                        request: request,
                        restoredCameraPiPState: restoredCameraPiPState,
                        sessionToken: sessionToken
                    )
                } else {
                    self.handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                }
            }
        }
    }

    private func handlePreflightCancelledOrFailed(sessionToken: UInt64) {
        guard recordingSessionToken == sessionToken else { return }
        isStartingRecording = false
        lowDiskPreflightTask?.cancel()
        lowDiskPreflightTask = nil

        if launchedFromSetupCockpit, let cockpitPanel {
            restoreSetupCockpitAfterAbort(cockpitPanel)
        } else {
            launchedFromSetupCockpit = false
            dismissToolbarUI(keepTeleprompter: pendingRestart != nil)
            closeSelectionBorderWindow()
            selectedTarget = nil
            restorePreviousRecording()
            releaseRecordingPreFlightArbiterSlot()
        }
    }

    private func restoreSetupCockpitAfterAbort(_ panel: RecordingCockpitPanel) {
        panel.setPhase(.setup)
        if let screen = selectedScreen, let globalFrame = appKitRecordingFrame() {
            let isCameraOnly: Bool
            if case .cameraOnly = selectedTarget {
                isCameraOnly = true
            } else {
                isCameraOnly = false
            }
            if !isCameraOnly {
                closeSelectionBorderWindow()
                showInteractiveSelectionBorder(globalSelectionRect: globalFrame, screen: screen)
            }
        }
        _ = acquireRecordingPreFlightArbiterSlot()
        installEscapeMonitors()
    }

    private func continueRecordingAfterLowDiskPreflight(
        request: RecordingRequest,
        restoredCameraPiPState: CameraPiPRestorationState?,
        sessionToken: UInt64
    ) {
        guard recordingSessionToken == sessionToken, recorder.state == .idle else {
            isStartingRecording = false
            return
        }

        let isCameraOnly: Bool
        if case .cameraOnly = selectedTarget {
            isCameraOnly = true
        } else {
            isCameraOnly = false
        }

        let keyPressOverlayDecision = isCameraOnly ? .continueWithoutOverlay : prepareKeyPressOverlayPermission()
        guard keyPressOverlayDecision != .cancelRecording else {
            handlePreflightCancelledOrFailed(sessionToken: sessionToken)
            return
        }
        let keyPressOverlayReady = keyPressOverlayDecision == .showOverlay

        currentRecording = (request, destination(for: request.completion))
        recordedMarkers = []
        let cameraEnabled = !isCameraOnly && request.cameraEnabled
        // Editor flow renders cursor, camera, and keystrokes non-destructively from sidecar data,
        // so keep them out of the raw capture. Quick-preview/save records them directly into the video.
        let rendersOverlaysInEditor = Self.shouldRenderOverlaysInEditor(
            isCameraOnly: isCameraOnly,
            completion: request.completion
        )
        var config = RecordingConfig(
            target: selectedTarget ?? .displayArea(displayID: selectedDisplayID, rect: selectedRect),
            profile: request.profile,
            captureSystemAudio: !isCameraOnly && request.systemAudioEnabled,
            captureMicrophone: request.micEnabled,
            showCursor: !isCameraOnly && !rendersOverlaysInEditor && settings.showCursor,
            codec: request.codec
        )
        config.exportDirectoryURL = settings.exportLocation
        config.showsCursorInEditor = !isCameraOnly && settings.showCursor
        if !isCameraOnly {
            config.cursorTelemetryURL = ScreenRecorder.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).cursor.json")
        }
        if cameraEnabled, rendersOverlaysInEditor {
            config.cameraVideoURL = ScreenRecorder.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).camera.mov")
        }
        if config.captureMicrophone {
            config.microphoneDeviceID = request.microphoneDeviceID
                .flatMap { AVCaptureDevice(uniqueID: $0)?.uniqueID }
        }

        // Start camera PiP if not already running from toolbar preview (screen recordings only).
        // Camera-only mode lets ScreenRecorder's CameraCapturePipeline own the camera AVCaptureSession directly.
        if cameraEnabled && cameraPiPWindow == nil {
            try? cameraManager.start()
            showCameraPiP(restorationState: restoredCameraPiPState)
        }

        if !isCameraOnly && settings.hideDesktopIconsWhileRecording {
            desktopIconsCover?.setHiddenForRecording(true)
        }

        if !isCameraOnly, let screen = selectedScreen {
            showCountdownSelectionBorderIfNeeded(on: screen)
        } else {
            closeSelectionBorderWindow()
        }

        if settings.showCountdown, let screen = selectedScreen {
            isStartingRecording = false
            _ = ensureCockpitPanelForRecording(phase: .countdown, request: request)
            installEscapeMonitors()
            let cd = CountdownWindow(selectionRect: selectedRect, screen: screen) { [weak self] in
                self?.cancelPendingRecordingFlow()
            }
            countdownWindow = cd
            cd.runCountdown { [weak self] in
                guard let self, self.recordingSessionToken == sessionToken else { return }
                self.countdownWindow = nil
                self.removeEscapeMonitors()
                if !self.beginRecordingStartup(
                    request: request,
                    config: config,
                    cameraEnabled: cameraEnabled,
                    keyPressOverlayReady: keyPressOverlayReady,
                    rendersOverlaysInEditor: rendersOverlaysInEditor,
                    sessionToken: sessionToken
                ) {
                    self.handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                }
            }
        } else {
            if !beginRecordingStartup(
                request: request,
                config: config,
                cameraEnabled: cameraEnabled,
                keyPressOverlayReady: keyPressOverlayReady,
                rendersOverlaysInEditor: rendersOverlaysInEditor,
                sessionToken: sessionToken
            ) {
                handlePreflightCancelledOrFailed(sessionToken: sessionToken)
            }
        }
    }

    @discardableResult
    private func beginRecordingStartup(
        request: RecordingRequest,
        config: RecordingConfig,
        cameraEnabled: Bool,
        keyPressOverlayReady: Bool,
        rendersOverlaysInEditor: Bool,
        sessionToken: UInt64
    ) -> Bool {
        guard recordingStartupTask == nil,
              recorder.state == .idle,
              recordingSessionToken == sessionToken else {
            return false
        }

        // Mark startup pending synchronously before any await so repeated
        // shortcuts cannot open a second setup flow while awaiting wallpaper
        // capture or stream setup. Release the pre-flight overlay arbiter slot
        // now so active recording never blocks screenshots, OCR, or translation.
        releaseRecordingPreFlightArbiterSlot()
        isStartingRecording = true

        // Ensure cockpit panel exists, is ordered-in (`windowNumber > 0`, `sharingType = .none`),
        // non-key, and disabled BEFORE `recorder.startRecording` runs (including restart-without-setup).
        _ = ensureCockpitPanelForRecording(phase: .starting, request: request)

        recordingStartupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isStartingRecording = false
                self.recordingStartupTask = nil
                self.restorePreviousRecording()
            }
            do {
                let isCameraOnly: Bool
                if case .cameraOnly = config.target {
                    isCameraOnly = true
                } else {
                    isCameraOnly = false
                }
                if !isCameraOnly && self.settings.hideDesktopIconsWhileRecording {
                    await self.desktopIconsCover?.setHiddenForRecordingAndWait(true)
                }
                try Task.checkCancellation()
                guard self.recordingSessionToken == sessionToken, self.recorder.state == .idle else {
                    self.closeSelectionBorderWindow()
                    return
                }
                // Show the red border before starting the stream so its
                // window ID can be passed to SCContentFilter — otherwise
                // it gets composited into the first captured frames.
                // Atomically swap out the passive countdown frame in the same
                // transaction so there is zero blank flash between countdown and recording.
                if !isCameraOnly {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.showBorder()
                    self.borderWindow?.displayIfNeeded()
                    self.closeSelectionBorderWindow()
                    CATransaction.commit()
                } else {
                    self.closeSelectionBorderWindow()
                }
                let keystrokePolicy = Self.keystrokeCapturePolicy(
                    openEditorAfterRecording: rendersOverlaysInEditor
                )
                if !isCameraOnly {
                    // Started first so they are listening when the first frame sets their zero point.
                    self.startCursorTelemetry(savingTo: config.cursorTelemetryURL)
                    if keyPressOverlayReady {
                        self.startKeyPressOverlay(recordTelemetry: keystrokePolicy.recordTelemetry)
                    }
                }
                var excludedWindows: [NSWindow?] = [
                    self.cockpitPanel,
                    self.borderWindow,
                    self.teleprompterWindow,
                ]
                excludedWindows.append(contentsOf: self.additionalExcludedRecordingWindows())
                if keystrokePolicy.excludeHUDFromCapture {
                    excludedWindows.append(self.keyPressOverlayWindow)
                }
                if config.cameraVideoURL != nil {
                    excludedWindows.append(self.cameraPiPWindow)
                    if let pipWindow = self.cameraPiPWindow, pipWindow.windowNumber > 0 {
                        self.excludedCameraPiPWindowID = CGWindowID(pipWindow.windowNumber)
                    }
                } else {
                    self.excludedCameraPiPWindowID = nil
                }
                let excludeIDs = Self.excludedWindowIDs(for: excludedWindows)
                if let cameraVideoURL = config.cameraVideoURL {
                    self.cameraManager.startRecording(to: cameraVideoURL)
                }
                if let startRecorderForTesting = self.startRecorderForTesting {
                    try await startRecorderForTesting(config, excludeIDs)
                } else {
                    try await self.recorder.startRecording(config: config, excludeWindowIDs: excludeIDs)
                }
                guard self.recordingSessionToken == sessionToken else {
                    return
                }
                if let previous = self.pendingRestart {
                    self.pendingRestart = nil
                    try? FileManager.default.removeItem(at: previous.result.fileURL)
                    if let telemetry = previous.telemetry { CursorTelemetry.removeTelemetryFiles(at: telemetry) }
                    if let camera = previous.cameraVideoURL { try? FileManager.default.removeItem(at: camera) }
                }
                if !isCameraOnly, self.recorder.state.isActive {
                    self.startClickHighlight()
                } else if self.recorder.state == .idle {
                    self.discardCursorTelemetry()
                }
                // Unlock active controls ONLY after `startRecording` succeeds.
                self.launchedFromSetupCockpit = false
                self.cockpitPanel?.setPhase(.active)
                self.installMarkerShortcut()
            } catch {
                if !(error is CancellationError) {
                    print("Recording failed to start: \(error)")
                }
                if self.recorder.state == .idle {
                    self.stopKeyPressOverlay()
                    self.discardCursorTelemetry()
                    self.cameraManager.discardRecording()
                    self.desktopIconsCover?.setHiddenForRecording(false)
                    self.closeSelectionBorderWindow()
                    self.borderWindow?.hide()
                    self.borderWindow = nil

                    let isCancelled = (error is CancellationError) || self.recordingSessionToken != sessionToken
                    if !isCancelled, self.launchedFromSetupCockpit, let cockpitPanel = self.cockpitPanel {
                        self.restoreSetupCockpitAfterAbort(cockpitPanel)
                    } else {
                        self.launchedFromSetupCockpit = false
                        self.cockpitPanel?.close()
                        self.cockpitPanel = nil
                        if cameraEnabled {
                            self.cameraPiPWindow?.close()
                            self.cameraPiPWindow = nil
                            self.excludedCameraPiPWindowID = nil
                            self.cameraManager.stop()
                        }
                    }
                }
            }
        }
        return true
    }

    /// Returns deduplicated IDs of visible windows to pass to `SCContentFilter(excludingWindows:)`.
    /// Preserves `sharingType == .none` windows (such as `RecordingCockpitPanel`, `RecordingBorderWindow`,
    /// and `TeleprompterWindow`) so ScreenCaptureKit explicitly excludes them whenever present;
    /// `ScreenRecorder.retryableExcludedWindowIDs` separately avoids retrying for windows
    /// ScreenCaptureKit omits.
    static func excludedWindowIDs(for windows: [NSWindow?]) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        var result: [CGWindowID] = []
        for window in windows {
            guard let window,
                  window.isVisible,
                  window.windowNumber > 0 else {
                continue
            }
            let id = CGWindowID(window.windowNumber)
            if seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    private func installMarkerShortcut() {
        KeyboardShortcuts.removeHandler(for: .addRecordingMarker)
        KeyboardShortcuts.onKeyDown(for: .addRecordingMarker) { [weak self] in
            self?.addRecordingMarker()
        }
    }

    private func removeMarkerShortcut() {
        KeyboardShortcuts.removeHandler(for: .addRecordingMarker)
    }

    func addRecordingMarker() {
        guard recorder.state.isActive else { return }
        _ = recordMarker(at: recorder.currentElapsedTime())
    }

    @discardableResult
    func recordMarker(at time: TimeInterval) -> RecordingMarker {
        let clampedTime = max(0, time)
        let index = recordedMarkers.count + 1
        let marker = RecordingMarker(time: clampedTime, label: String(localized: "Marker \(index)"))
        recordedMarkers.append(marker)
        flashMarkerHUD(index: index, timestamp: clampedTime)
        return marker
    }

    private func flashMarkerHUD(index: Int, timestamp: TimeInterval) {
        cockpitPanel?.flashMarker(index: index, timestamp: timestamp)
    }

    func startRecordingForTesting(_ request: RecordingRequest) {
        let isCameraOnly: Bool
        if case .cameraOnly = selectedTarget {
            isCameraOnly = true
        } else {
            isCameraOnly = false
        }
        handleToolbarRecord(request, isCameraOnly: isCameraOnly)
    }

    func cancelPendingRecordingFlowForTesting() {
        cancelPendingRecordingFlow()
    }

    func hideRecordingUIForTesting() {
        hideRecordingUI()
    }

    func triggerChangeAreaForTesting() {
        enterAreaReselection()
    }

    func confirmDiscardForTesting(_ action: DiscardAction) {
        confirmDiscard(action)
    }

    func showWindowSelectionOverlayForTesting(windows: [WindowInfo]) {
        showWindowSelectionOverlay(windows: windows)
    }

    func showAreaSelectionOverlayForTesting() {
        showAreaSelectionOverlay()
    }

    // MARK: - Step 4: During Recording

    func pauseRecording() {
        guard recorder.state == .recording else { return }
        let now = CACurrentMediaTime()
        recorder.pause()
        cursorTelemetry?.pause()
        cameraManager.pauseRecording(at: now)
        cockpitPanel?.setPhase(.paused)
    }

    func resumeRecording() {
        guard recorder.state == .paused else { return }
        let now = CACurrentMediaTime()
        recorder.resume()
        cursorTelemetry?.resume()
        cameraManager.resumeRecording(at: now)
        cockpitPanel?.setPhase(.active)
    }

    /// Calls the completion once capture stops and the selected delivery has been attempted.
    func stopRecording(afterStop: (@MainActor () -> Void)? = nil) {
        if isStartingRecording, recorder.state == .idle {
            cancelPendingRecordingFlow()
            return
        }
        // Freeze immutable delivery configuration synchronously BEFORE awaiting `recorder.stopRecording()`
        // so concurrent settings or cloud share changes during writer finalization cannot mutate delivery.
        let frozenConfig = captureDeliveryConfiguration()
        stopActiveRecording { [self] result in
            // Only merge recorder result, final telemetry snapshot, and recorded markers after stop finishes.
            let telemetrySnapshot = captureCursorTelemetrySnapshot()
            let cameraVideoURL = await cameraManager.stopRecording()
                .map(ScreenRecorder.moveToTemporaryDirectory)
            let markers = recordedMarkers
            hideRecordingUI()
            let saved = await finishRecording(
                result,
                cursorTelemetryURL: nil,
                cursorTelemetrySnapshot: telemetrySnapshot,
                cameraVideoURL: cameraVideoURL,
                configuration: frozenConfig,
                markers: markers
            )
            if let saved {
                CaptureCoordinator.postNotification(title: String(localized: "Recording saved"), body: saved.path)
            }
            afterStop?()
        }
    }

    private func stopActiveRecording(_ deliver: @escaping @MainActor (RecordingResult) async -> Void) {
        Task {
            // The first stop sets .stopping before suspending. Only that task owns
            // the markers and telemetry until the writer finishes.
            let result: RecordingResult
            do {
                if let stopRecorderForTesting {
                    result = try await stopRecorderForTesting()
                } else {
                    guard recorder.state.isActive else { return }
                    result = try await recorder.stopRecording()
                }
                await deliver(result)
            } catch {
                NSLog("[Capso] Could not stop recording: %@", error.localizedDescription)
                hideRecordingUI()
            }
        }
    }

    private func captureDeliveryConfiguration(
        completion: RecordingCompletion? = nil,
        codecOverride: VideoCodec? = nil,
        destinationOverride: RecordingDestination? = nil
    ) -> RecordingDeliveryConfiguration {
        let resolvedCompletion = completion ?? currentRequest?.completion ?? settings.recordingCompletion
        let resolvedDestination = destinationOverride ?? currentRecording?.destination ?? destination(for: resolvedCompletion)
        let resolvedCodec = resolvedExportCodec(override: codecOverride)
        return RecordingDeliveryConfiguration(
            completion: resolvedCompletion,
            destination: resolvedDestination,
            codec: resolvedCodec,
            quality: .maximum,
            exportLocation: settings.exportLocation,
            autoCopyEnabled: settings.recordingAutoCopy,
            autoUploadEnabled: settings.cloudShareAutoUploadEnabled,
            shareCoordinator: shareCoordinator
        )
    }

    private func destination(for completion: RecordingCompletion) -> RecordingDestination {
        if completion == .edit {
            if case .cameraOnly = selectedTarget { return .editor(showsCursor: false) }
            return .editor(showsCursor: settings.showCursor)
        }
        // A failed direct save is also returned to this display as a preview.
        return .preview(displayID: selectedDisplayID)
    }

    /// Only direct save produces a final file here. A failed export keeps the source available for retry.
    func finishRecording(
        _ result: RecordingResult,
        cursorTelemetryURL: URL?,
        completion: RecordingCompletion,
        markers: [RecordingMarker] = []
    ) async -> URL? {
        let frozenConfig = captureDeliveryConfiguration(completion: completion)
        return await finishRecording(
            result,
            cursorTelemetryURL: cursorTelemetryURL,
            cursorTelemetrySnapshot: nil,
            cameraVideoURL: nil,
            configuration: frozenConfig,
            markers: markers
        )
    }

    private func finishRecording(
        _ result: RecordingResult,
        cursorTelemetryURL: URL?,
        cursorTelemetrySnapshot: CursorTelemetryData?,
        cameraVideoURL: URL?,
        configuration: RecordingDeliveryConfiguration,
        markers: [RecordingMarker]
    ) async -> URL? {
        let url = result.fileURL
        let format = result.format
        pendingPresentationURLs.insert(url)
        var didLeavePendingPresentation = false
        let leavePendingPresentation = {
            guard !didLeavePendingPresentation else { return }
            didLeavePendingPresentation = true
            self.pendingPresentationURLs.remove(url)
        }
        defer {
            leavePendingPresentation()
            cleanupDeliverySessionIfIdle(for: url)
        }

        startAutomaticClipboardCopyIfNeeded(url: url, format: format, configuration: configuration)
        startAutomaticUploadIfNeeded(url: url, format: format, configuration: configuration)
        var saveFailure: String?
        if configuration.completion == .save {
            do {
                let saved = try await exportRecording(
                    url,
                    format: format,
                    codec: configuration.codec,
                    quality: configuration.quality,
                    exportLocationOverride: configuration.exportLocation
                )
                if let cursorTelemetryURL { CursorTelemetry.removeTelemetryFiles(at: cursorTelemetryURL) }
                leavePendingPresentation()
                cleanupDeliverySessionIfIdle(for: url)
                return saved
            } catch {
                saveFailure = error.localizedDescription
            }
        }
        let take = RecordedTake(
            result: result,
            telemetry: cursorTelemetryURL,
            telemetrySnapshot: cursorTelemetrySnapshot,
            cameraVideoURL: cameraVideoURL,
            markers: markers,
            codec: configuration.codec,
            destination: configuration.destination
        )
        await presentRecording(take, saveFailure: saveFailure)
        return nil
    }

    private func handleRecordingInterrupted(error: Error) {
        NSLog("[Capso] Recording stream stopped unexpectedly: %@", String(describing: error))
        stopRecording()
    }

    private func showAudioWarning(for issue: AudioIssue) {
        guard let cockpitPanel else { return }
        let message: String
        let actions: [RecordingCockpitWarningAction] = [
            .init(title: String(localized: "Ignore"), isProminent: false) { [weak self] in
                self?.dismissAudioWarning()
            },
            .init(title: String(localized: "Stop"), isProminent: true) { [weak self] in
                self?.dismissAudioWarning()
                self?.stopRecording()
            },
        ]
        switch issue {
        case .microphoneSilent:
            guard settings.warnAboutMutedMicrophone else { return }
            message = String(localized: "Microphone input silent")
        case .microphoneStopped:
            message = String(localized: "Microphone disconnected")
        case .systemAudioStopped:
            message = String(localized: "System audio stopped")
        }

        cockpitPanel.showWarning(message: message, actions: actions)
    }

    func showAudioWarningForTesting(_ issue: AudioIssue) {
        showAudioWarning(for: issue)
    }

    private func dismissAudioWarning() {
        cockpitPanel?.dismissWarning()
    }

    private func handleDiskSpaceLow() {
        stopRecording(afterStop: { [weak self] in self?.showDiskSpaceLowToast() })
    }

    func showDiskSpaceLowToast() {
        if let showDiskSpaceLowToastForTesting {
            showDiskSpaceLowToastForTesting()
            return
        }
        ToastPresenter.shared.show(
            message: String(localized: "Recording stopped because your disk is almost full"),
            icon: "exclamationmark.triangle.fill",
            iconColor: .recoveryWarning,
            screen: selectedScreen,
            surface: .darkHUD,
            autoDismissAfter: 4.0
        )
    }

    enum DiscardAction { case restart, delete }

    static func discardPrompt(for action: DiscardAction) -> RecordingCockpitState.DiscardPrompt {
        RecordingCockpitState.DiscardPrompt.make(for: action)
    }

    private func confirmDiscard(_ action: DiscardAction) {
        guard let request = currentRequest, recorder.state.isActive, !isConfirmingDiscard else { return }
        guard let cockpitPanel else { return }
        isConfirmingDiscard = true
        let wasRecording = recorder.state == .recording
        if wasRecording { pauseRecording() }
        cockpitPanel.showDiscardConfirmation(
            for: action,
            onConfirm: { [weak self] in
                guard let self else { return }
                self.discardConfirmationEscapeMonitor.stop()
                self.cockpitPanel?.dismissDiscardConfirmation()
                self.isConfirmingDiscard = false
                guard self.recorder.state.isActive else { return }
                self.executeConfirmedDiscard(action, request: request)
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.discardConfirmationEscapeMonitor.stop()
                self.cockpitPanel?.dismissDiscardConfirmation()
                self.isConfirmingDiscard = false
                guard self.recorder.state.isActive else { return }
                if wasRecording { self.resumeRecording() }
            }
        )
        discardConfirmationEscapeMonitor.start()
    }

    private func cancelActiveDiscardConfirmation() {
        guard isConfirmingDiscard else {
            discardConfirmationEscapeMonitor.stop()
            return
        }
        if let cancel = cockpitPanel?.state.onCancelDiscard {
            cancel()
        } else {
            discardConfirmationEscapeMonitor.stop()
            cockpitPanel?.dismissDiscardConfirmation()
            isConfirmingDiscard = false
        }
    }

    func executeConfirmedDiscard(_ action: DiscardAction, request: RecordingRequest) {
        stopActiveRecording { [self] result in
            switch action {
            case .delete:
                self.cameraManager.discardRecording()
                self.discardCursorTelemetry()
                try? FileManager.default.removeItem(at: result.fileURL)
                hideRecordingUI()
            case .restart:
                let snapshot = captureCursorTelemetrySnapshot()
                let cameraVideoURL = await cameraManager.stopRecording()
                    .map(ScreenRecorder.moveToTemporaryDirectory)
                restartAfterStop(
                    result,
                    request: request,
                    cursorTelemetryURL: nil,
                    cursorTelemetrySnapshot: snapshot,
                    cameraVideoURL: cameraVideoURL
                )
            }
        }
    }

    func restartAfterStop(
        _ result: RecordingResult,
        request: RecordingRequest,
        cursorTelemetryURL: URL? = nil,
        cursorTelemetrySnapshot: CursorTelemetryData? = nil,
        cameraVideoURL: URL? = nil
    ) {
        let camera = request.cameraEnabled ? cameraPiPWindow?.restartRestorationState : nil
        pendingRestart = RecordedTake(
            result: result,
            telemetry: cursorTelemetryURL,
            telemetrySnapshot: cursorTelemetrySnapshot,
            cameraVideoURL: cameraVideoURL,
            markers: recordedMarkers,
            codec: request.codec,
            destination: currentRecording?.destination ?? destination(for: request.completion)
        )
        teleprompterWindow?.state.resetScroll()
        hideRecordingUI(keepTeleprompter: true)
        startRecording(request, restoredCameraPiPState: camera, fromSetupCockpit: false)
    }

    /// A cancelled countdown or failed startup must not destroy the last take.
    /// Return it to the user without triggering automatic upload or clipboard copy.
    private func restorePreviousRecording() {
        guard let previous = pendingRestart else { return }
        pendingRestart = nil
        Task { await presentRecording(previous) }
    }

    func resolvedExportCodec(override codec: VideoCodec? = nil) -> VideoCodec {
        codec ?? currentRequest?.codec ?? settings.recordingVideoCodec
    }

    private func deliverySession(for sourceURL: URL) -> RecordingDeliverySession {
        if let existing = deliverySessions[sourceURL] {
            return existing
        }
        let session = RecordingDeliverySession(
            sourceURL: sourceURL,
            exporter: exportRecordingArtifact,
            fileCopier: cloneOrCopyArtifact
        )
        deliverySessions[sourceURL] = session
        return session
    }

    private func cleanupDeliverySessionIfIdle(for sourceURL: URL) {
        guard automaticUploadLeaseTasks[sourceURL] == nil,
              automaticClipboardCopyTasks[sourceURL] == nil,
              (activeExportCounts[sourceURL] ?? 0) == 0,
              !pendingPresentationURLs.contains(sourceURL) else {
            return
        }
        let hasPreview = previewSessions.contains { $0.sourceURL == sourceURL }
        guard !hasPreview else { return }

        deliverySessions.removeValue(forKey: sourceURL)?.invalidate()
        if !FileManager.default.fileExists(atPath: sourceURL.path) {
            automaticClipboardCopyState[sourceURL] = nil
        }
    }

    private func exportRecording(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        codec: VideoCodec? = nil,
        quality: ExportQuality = .maximum,
        exportLocationOverride: URL? = nil,
        destinationOverride: URL? = nil,
        deleteSourceOnSuccess: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let fileFormat: FileFormat = format == .gif ? .gif : .mp4
        let destURL = destinationOverride ?? FileNaming.generateFileURL(
            in: exportLocationOverride ?? settings.exportLocation, type: .recording, format: fileFormat
        )
        guard destURL.resolvingSymlinksInPath() != tempURL.resolvingSymlinksInPath() else {
            throw CocoaError(.fileWriteFileExists)
        }
        let exportDir = destURL.deletingLastPathComponent()
        // Both encoders may replace their destination. Publish only a completed file.
        let stagingURL = exportDir.appendingPathComponent(".capso-\(UUID().uuidString)")
            .appendingPathExtension(destURL.pathExtension)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        let resolvedCodec = resolvedExportCodec(override: codec)

        activeExportCounts[tempURL, default: 0] += 1
        var didDecrementActiveExport = false
        let decrementActiveExport = {
            guard !didDecrementActiveExport else { return }
            didDecrementActiveExport = true
            let remaining = (self.activeExportCounts[tempURL] ?? 1) - 1
            self.activeExportCounts[tempURL] = remaining > 0 ? remaining : nil
        }
        defer { decrementActiveExport() }

        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let session = deliverySession(for: tempURL)
            try await session.materializeSharedArtifact(
                format: format,
                quality: quality,
                codec: resolvedCodec,
                to: stagingURL,
                progress: progress
            )
            var result = destURL
            var suffix = 2
            while true {
                do {
                    try FileManager.default.moveItem(at: stagingURL, to: result)
                    break
                } catch CocoaError.fileWriteFileExists {
                    if destinationOverride != nil, deleteSourceOnSuccess {
                        // The save panel has already confirmed replacement.
                        _ = try FileManager.default.replaceItemAt(result, withItemAt: stagingURL)
                        break
                    }
                    let name = destURL.deletingPathExtension().lastPathComponent
                    result = exportDir.appendingPathComponent("\(name) \(suffix)")
                        .appendingPathExtension(destURL.pathExtension)
                    suffix += 1
                }
            }
            decrementActiveExport()
            if deleteSourceOnSuccess {
                await waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
            } else {
                cleanupDeliverySessionIfIdle(for: tempURL)
            }
            return result
        } catch {
            // Use NSLog so the error is visible in Console.app — `print` only
            // surfaces under Xcode-attached debugging.
            NSLog("[Capso] Recording export FAILED (format=%@, dest=%@): %@",
                  String(describing: format), destURL.path,
                  String(describing: error))
            throw error
        }
    }

    func recoverInterruptedRecording(defaults: UserDefaults = .standard) {
        guard let interrupted = InterruptedRecording.take(defaults: defaults) else {
            // Defer stale-file cleanup past the synchronous launch critical path
            // so the menu bar and global shortcuts become live first.
            DispatchQueue.main.async {
                ScreenRecorder.removeStaleRecordings()
            }
            return
        }
        let url = interrupted.videoURL
        Task {
            let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            guard duration > 0 else {
                for file in [url, interrupted.cameraVideoURL].compactMap(\.self) {
                    try? FileManager.default.removeItem(at: file)
                }
                if let cursorTelemetryURL = interrupted.cursorTelemetryURL {
                    CursorTelemetry.removeTelemetryFiles(at: cursorTelemetryURL)
                }
                return
            }
            // Editor-mode recordings exclude cursor, keystrokes, and camera PiP from the raw
            // video and capture them as crash-recoverable sidecars; reopen them in the editor so
            // none of those overlays are lost on recovery.
            if interrupted.cursorTelemetryURL != nil || interrupted.cameraVideoURL != nil {
                openEditor(
                    tempURL: url,
                    cursorTelemetryURL: interrupted.cursorTelemetryURL,
                    cameraVideoURL: interrupted.cameraVideoURL,
                    showsCursor: interrupted.showsCursor ?? settings.showCursor,
                    recordingAreaSize: interrupted.recordingAreaSize ?? .zero,
                    outputFormat: .mp4,
                    ownsSourceFile: true
                )
                CaptureCoordinator.postNotification(
                    title: String(localized: "Recording recovered"),
                    body: String(localized: "Capso quit unexpectedly during a recording. What was captured has been opened in the editor.")
                )
                return
            }
            guard let savedURL = try? await exportRecording(url, format: .video) else { return }
            CaptureCoordinator.postNotification(
                title: String(localized: "Recording recovered"),
                body: String(localized: "Capso quit unexpectedly during a recording. What was captured has been saved to \(savedURL.deletingLastPathComponent().path).")
            )
        }
    }

    private func showRecordingCopyFailure(
        for sourceURL: URL,
        format: RecordingKit.RecordingFormat
    ) {
        let kind = format == .gif ? String(localized: "GIF") : String(localized: "video")
        let reason = String(localized: "Copying the \(kind) to the clipboard failed. Try saving or exporting it again.")
        if let preview = previewSessions.first(where: { $0.sourceURL == sourceURL })?.window,
           !preview.state.delivery.isBusy,
           preview.state.delivery.failed == nil {
            _ = preview.state.delivery.begin(.copy)
            preview.state.delivery.fail(reason)
        } else {
            ToastPresenter.shared.show(
                message: String(localized: "Couldn't copy recording") + " — " + reason,
                icon: "exclamationmark.triangle.fill",
                iconColor: .recoveryWarning,
                screen: selectedScreen,
                surface: .darkHUD,
                autoDismissAfter: 4.0
            )
        }
    }

    // MARK: - Open Local Video

    private struct LoadedLocalVideoMetadata: Sendable {
        let duration: TimeInterval
        let orientedSize: CGSize
        let preferredTransform: CGAffineTransform
    }

    static var supportedLocalVideoContentTypes: [UTType] {
        ImageFileOpenRequest.supportedVideoContentTypes
    }

    static func isSupportedLocalVideoURL(_ url: URL) -> Bool {
        ImageFileOpenRequest.isSupportedVideo(url)
    }

    private static func isReadableRegularVideoFile(at url: URL) -> Bool {
        guard isSupportedLocalVideoURL(url) else { return false }
        let resolved = url.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey]),
              values.isRegularFile == true,
              values.isReadable == true else {
            return false
        }
        return true
    }

    private static func loadValidatedLocalVideoMetadata(at url: URL) async -> LoadedLocalVideoMetadata? {
        guard isReadableRegularVideoFile(at: url) else { return nil }
        let asset = AVURLAsset(url: url)
        guard let isReadable = try? await asset.load(.isReadable), isReadable else {
            return nil
        }
        guard let rawDuration = try? await asset.load(.duration),
              rawDuration.isNumeric,
              !rawDuration.isIndefinite,
              rawDuration.seconds.isFinite,
              rawDuration.seconds > 0 else {
            return nil
        }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let firstTrack = tracks.first,
              let naturalSize = try? await firstTrack.load(.naturalSize),
              let preferredTransform = try? await firstTrack.load(.preferredTransform) else {
            return nil
        }
        let orientedSize = MetalPreviewRenderer.orientedVideoSize(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform
        )
        guard orientedSize.width.isFinite, orientedSize.height.isFinite,
              orientedSize.width > 0, orientedSize.height > 0 else {
            return nil
        }
        return LoadedLocalVideoMetadata(
            duration: rawDuration.seconds,
            orientedSize: orientedSize,
            preferredTransform: preferredTransform
        )
    }

    @discardableResult
    func openVideoFiles(_ urls: [URL]) -> Task<Bool, Never> {
        Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.openVideoFilesAsync(urls)
        }
    }

    @discardableResult
    func openVideoFilesAsync(_ urls: [URL]) async -> Bool {
        for url in urls {
            guard let metadata = await Self.loadValidatedLocalVideoMetadata(at: url) else {
                continue
            }
            let project = RecordingProject(
                sourceVideoURL: url,
                cursorTelemetryURL: nil,
                showsCursor: false,
                videoDuration: metadata.duration,
                videoSize: metadata.orientedSize,
                recordingAreaSize: metadata.orientedSize,
                markers: [],
                ownsSourceFile: false
            )
            presentEditor(
                project: project,
                outputFormat: .mp4,
                quality: settings.exportQuality,
                codec: settings.videoExportCodec,
                persistenceTarget: nil,
                videoPreferredTransform: metadata.preferredTransform
            )
            return true
        }
        return false
    }

    func openVideoFileWithPanel() {
        if let openVideoPanelURLsProvider {
            let urls = openVideoPanelURLsProvider()
            if !urls.isEmpty {
                openVideoFiles(urls)
            }
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.supportedLocalVideoContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.openVideoFiles(urls)
        }
    }

    @discardableResult
    func openLocalVideo(at url: URL) -> Bool {
        guard Self.isReadableRegularVideoFile(at: url) else {
            return false
        }
        openVideoFiles([url])
        return true
    }

    func openEditor(
        tempURL: URL,
        cursorTelemetryURL: URL?,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool,
        recordingAreaSize: CGSize,
        outputFormat: EditorOutputFormat,
        markers: [RecordingMarker] = [],
        ownsSourceFile: Bool = true,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget? = nil,
        on screen: NSScreen? = nil
    ) {
        Task {
            let asset = AVURLAsset(url: tempURL)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            let naturalSize = (try? await tracks?.first?.load(.naturalSize)) ?? .zero
            let preferredTransform = (try? await tracks?.first?.load(.preferredTransform)) ?? .identity
            let orientedSize = MetalPreviewRenderer.orientedVideoSize(
                naturalSize: naturalSize,
                preferredTransform: preferredTransform
            )

            let project = RecordingProject(
                sourceVideoURL: tempURL,
                cursorTelemetryURL: cursorTelemetryURL,
                cameraVideoURL: cameraVideoURL,
                showsCursor: showsCursor,
                videoDuration: duration,
                videoSize: orientedSize,
                recordingAreaSize: recordingAreaSize == .zero ? orientedSize : recordingAreaSize,
                markers: markers,
                cameraOverlay: CameraOverlayStyle(
                    cameraShape: settings.cameraShape,
                    mirrored: settings.cameraMirror,
                    enabled: cameraVideoURL != nil
                ),
                ownsSourceFile: ownsSourceFile
            )
            presentEditor(
                project: project,
                outputFormat: outputFormat,
                quality: settings.exportQuality,
                codec: settings.videoExportCodec,
                persistenceTarget: persistenceTarget,
                videoPreferredTransform: preferredTransform,
                on: screen
            )
        }
    }

    private func presentEditor(
        project: RecordingProject,
        outputFormat: EditorOutputFormat,
        quality: ExportQuality,
        codec: VideoCodec,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget?,
        videoPreferredTransform: CGAffineTransform? = nil,
        on screen: NSScreen? = nil
    ) {
        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: outputFormat,
            initialQuality: quality,
            initialCodec: codec,
            persistenceTarget: persistenceTarget,
            videoPreferredTransform: videoPreferredTransform
        )
        let window = RecordingEditorWindow(coordinator: coordinator)
        let sessionID = ObjectIdentifier(window)
        let tempURL = project.sourceVideoURL
        let cursorTelemetryURL = project.cursorTelemetryURL
        let cameraVideoURL = project.cameraVideoURL
        var didCleanUp = false
        coordinator.onClose = { [weak self, weak window] in
            guard !didCleanUp else { return }
            didCleanUp = true
            coordinator.flushPendingProjectSave()
            if let self {
                self.editorSessions.removeAll { ObjectIdentifier($0.window) == sessionID }
                if project.ownsSourceFile {
                    Task { [weak self] in
                        await self?.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
                    }
                }
            } else if project.ownsSourceFile {
                try? FileManager.default.removeItem(at: tempURL)
            }
            if project.ownsSourceFile {
                if let cursorTelemetryURL {
                    CursorTelemetry.removeTelemetryFiles(at: cursorTelemetryURL)
                }
                if let cameraVideoURL {
                    try? FileManager.default.removeItem(at: cameraVideoURL)
                }
            }
            if let window, window.isVisible {
                window.close()
            }
        }
        self.editorSessions.append(EditorSession(window: window, coordinator: coordinator))
        window.showCentered(on: screen)
    }

    private func presentEditor(
        restoring manifest: CapsoProjectManifest,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget
    ) {
        var project = manifest.project
        project.ownsSourceFile = false
        presentEditor(
            project: project,
            outputFormat: manifest.outputFormat == EditorOutputFormat.gif.fileExtension ? .gif : .mp4,
            quality: manifest.exportQualityRawValue.flatMap(ExportQuality.init) ?? settings.exportQuality,
            codec: manifest.videoCodecRawValue.flatMap(VideoCodec.init) ?? settings.videoExportCodec,
            persistenceTarget: persistenceTarget
        )
    }

    /// Two editors saving to the same place would overwrite each other's edits.
    private func focusEditor(savingTo url: URL) -> Bool {
        let targetPath = url.standardizedFileURL.path
        guard let session = editorSessions.first(where: {
            ($0.window.isVisible || $0.window.isMiniaturized)
                && $0.coordinator.persistenceTarget?.url.standardizedFileURL.path == targetPath
        }) else { return false }
        NSApp.activate(ignoringOtherApps: true)
        session.window.makeKeyAndOrderFront(nil)
        return true
    }

    private func presentRecording(_ take: RecordedTake, saveFailure: String? = nil) async {
        let resolvedTelemetryURL: URL?
        if let existingURL = take.telemetry {
            resolvedTelemetryURL = existingURL
        } else if let snapshot = take.telemetrySnapshot {
            resolvedTelemetryURL = await persistCursorTelemetrySnapshot(snapshot)
        } else {
            resolvedTelemetryURL = nil
        }
        let materializedTake = RecordedTake(
            result: take.result,
            telemetry: resolvedTelemetryURL,
            telemetrySnapshot: nil,
            cameraVideoURL: take.cameraVideoURL,
            markers: take.markers,
            codec: take.codec,
            destination: take.destination
        )
        switch materializedTake.destination {
        case .editor(let showsCursor):
            editRecording(materializedTake, showsCursor: showsCursor)
        case .preview(let displayID):
            await showRecordingPreview(materializedTake, displayID: displayID, saveFailure: saveFailure)
        }
    }

    private func editRecording(_ take: RecordedTake, showsCursor: Bool) {
        openEditor(
            tempURL: take.result.fileURL,
            cursorTelemetryURL: take.telemetry,
            cameraVideoURL: take.cameraVideoURL,
            showsCursor: showsCursor,
            recordingAreaSize: take.result.size,
            outputFormat: EditorOutputFormat(recordingFormat: take.result.format),
            markers: take.markers,
            on: selectedScreen
        )
    }

    private func showRecordingPreview(
        _ take: RecordedTake, displayID: CGDirectDisplayID, saveFailure: String?
    ) async {
        let result = take.result
        let codec = take.codec
        let cursorTelemetryURL = take.telemetry
        let tempURL = result.fileURL
        let format = result.format
        let thumbnail = await VideoThumbnail.extractThumbnail(from: tempURL)
        let state = RecordingPreviewState()
        if let saveFailure {
            state.delivery.begin(.save)
            state.delivery.fail(saveFailure)
        }
        // Never auto-dismiss an unsaved recording preview: without History,
        // dismissing deletes the only local copy of the recording.
        let window = RecordingPreviewWindow(
            thumbnail: thumbnail.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) },
            videoURL: tempURL,
            duration: VideoThumbnail.formattedDuration(result.duration),
            fileSize: VideoThumbnail.formattedFileSize(VideoThumbnail.fileSize(at: tempURL)),
            state: state,
            settings: settings,
            screen: previewStack.targetScreen(for: displayID),
            supportsUpload: shareCoordinator != nil
        )

        var didClose = false

        window.onUpload = { [weak self] in
            guard let self, !didClose, !state.isSaving, !state.isUploading, !state.isConfirmingDiscard,
                  let shareCoordinator = self.shareCoordinator else { return }
            state.uploadState = .uploading
            let fileExtension = format == .gif ? "gif" : "mp4"
            let contentType = format == .gif ? "image/gif" : "video/mp4"
            let leaseDirectory = self.uploadLeaseDirectory
            let session = self.deliverySession(for: tempURL)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let uploadLeaseURL = leaseDirectory
                    .appendingPathComponent("capso_preview_upload_\(UUID().uuidString)")
                    .appendingPathExtension(fileExtension)
                defer { try? FileManager.default.removeItem(at: uploadLeaseURL) }
                do {
                    try FileManager.default.createDirectory(at: leaseDirectory, withIntermediateDirectories: true)
                    try await session.materializeSharedArtifact(
                        format: format,
                        quality: .maximum,
                        codec: codec,
                        to: uploadLeaseURL,
                        progress: nil
                    )
                    _ = try await self.uploadRecordingFile(shareCoordinator, uploadLeaseURL, contentType)
                    state.uploadState = .succeeded
                    try? await Task.sleep(for: .seconds(3))
                    if state.uploadState == .succeeded {
                        state.uploadState = .idle
                    }
                } catch let err as ShareError {
                    state.uploadState = .failed(err)
                } catch {
                    state.uploadState = .failed(.unknown(error.localizedDescription))
                }
            }
        }

        window.onEdit = { [weak self, weak window] in
            guard let self, !didClose, !state.isSaving, !state.isUploading, !state.isConfirmingDiscard else { return }
            didClose = true
            state.stopPlayback()
            if let window {
                self.removeRecordingPreview(window)
                window.close()
            }
            // Preview captures already include the system cursor.
            self.editRecording(take, showsCursor: false)
        }

        let deliver: (CaptureDelivery.Action, URL?) -> Void = { [weak self, weak window] action, destination in
            guard let self, let window, !didClose, !window.isClosing,
                  !(action == .save && state.isUploading),
                  !state.isConfirmingDiscard || action == .save,
                  let attempt = state.delivery.begin(action) else { return }
            state.isConfirmingDiscard = false
            state.stopPlayback()
            let progress: @Sendable (Double) -> Void = { value in
                Task { @MainActor in state.delivery.update(value, for: attempt) }
            }
            Task { @MainActor in
                switch action {
                case .copy:
                    guard await self.copyRecordingToClipboard(
                        tempURL, format: format, codec: codec, progress: progress
                    ) else {
                        state.delivery.fail(String(localized: "The clipboard could not be updated."))
                        return
                    }
                    // A future copy can clean up this clipboard file. The original
                    // stays available until Save, Edit, or an explicit Discard.
                    state.delivery.finish()
                    return
                case .save:
                    do {
                        _ = try await self.exportRecording(
                            tempURL, format: format, codec: codec, destinationOverride: destination, progress: progress
                        )
                    } catch {
                        state.delivery.fail(error.localizedDescription, destination: destination)
                        return
                    }
                }
                didClose = true
                state.delivery.finish()
                if let cursorTelemetryURL { CursorTelemetry.removeTelemetryFiles(at: cursorTelemetryURL) }
                self.removeRecordingPreview(window)
                window.close()
            }
        }
        window.onCopy = { deliver(.copy, nil) }
        window.onSave = { deliver(.save, nil) }
        window.onSaveAs = { [weak self] in
            guard let self, !didClose, !state.isSaving, !state.isUploading, !SavePanelPresentation.isPresenting else { return }
            let output = EditorOutputFormat(recordingFormat: format)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [output.contentType]
            panel.nameFieldStringValue = output.defaultFilename
            panel.canCreateDirectories = true
            self.previewSavePresentation.present(panel, retrying: state.delivery.failure?.destination) { url in
                if let url { deliver(.save, url) }
            }
        }
        window.onDiscard = { [weak self, weak window] in
            guard !didClose, !state.isSaving, !state.isUploading, state.isConfirmingDiscard else { return }
            didClose = true
            state.stopPlayback()
            if let window {
                self?.removeRecordingPreview(window)
                window.close()
            }
            if let cursorTelemetryURL {
                CursorTelemetry.removeTelemetryFiles(at: cursorTelemetryURL)
            }
            Task { [weak self] in
                await self?.waitForBackgroundSourceCopiesThenDeleteSource(tempURL)
            }
        }

        previewSessions.append(PreviewSession(window: window, sourceURL: tempURL))
        previewStack.present(window)
    }

    private func removeRecordingPreview(_ window: RecordingPreviewWindow) {
        let removedSourceURLs = previewSessions.filter { $0.window === window }.map(\.sourceURL)
        previewSessions.removeAll { $0.window === window }
        previewStack.remove(window)
        for sourceURL in removedSourceURLs {
            cleanupDeliverySessionIfIdle(for: sourceURL)
        }
    }

    private func startAutomaticClipboardCopyIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat,
        configuration: RecordingDeliveryConfiguration
    ) {
        guard configuration.autoCopyEnabled else { return }

        let copyTask = Task(priority: .utility) { [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                self.automaticClipboardCopyTasks[url] = nil
                self.cleanupDeliverySessionIfIdle(for: url)
            }
            return await self.copyRecordingToClipboard(
                url,
                format: format,
                codec: configuration.codec,
                quality: configuration.quality,
                reuseExisting: false
            )
        }
        automaticClipboardCopyTasks[url] = copyTask

        Task { [weak self] in
            let copied = await copyTask.value
            guard let self else { return }
            if !copied {
                showRecordingCopyFailure(
                    for: url,
                    format: format
                )
            }
        }
    }

    private func exportRecordingToClipboard(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        codec: VideoCodec? = nil,
        quality: ExportQuality = .maximum,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        let fileFormat: FileFormat = format == .gif ? .gif : .mp4
        let clipboardDir = clipboardExportDirectory
        let destinationURL = clipboardDir
            .appendingPathComponent("capso_clipboard_\(UUID().uuidString).\(FileNaming.fileExtension(for: fileFormat))")

        do {
            try FileManager.default.createDirectory(at: clipboardDir, withIntermediateDirectories: true)
            let session = deliverySession(for: tempURL)
            // Always give RecordingClipboard an independent file copy/clone because
            // RecordingClipboard deletes the file on pasteboard failure and cleans
            // sibling files in its directory on success.
            try await session.materializeSharedArtifact(
                format: format,
                quality: quality,
                codec: resolvedExportCodec(override: codec),
                to: destinationURL,
                progress: progress
            )
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            return nil
        }
    }

    private func copyRecordingToClipboard(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        codec: VideoCodec? = nil,
        quality: ExportQuality = .maximum,
        reuseExisting: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> Bool {
        if reuseExisting {
            _ = await automaticClipboardCopyTasks[tempURL]?.value
            if let url = automaticClipboardCopyState[tempURL]?.copiedFileURL,
               copyRecordingFile(url) { return true }
        }

        guard let url = await exportRecordingToClipboard(
            tempURL, format: format, codec: codec, quality: quality, progress: progress
        ), copyRecordingFile(url) else { return false }
        automaticClipboardCopyState[tempURL] = RecordingClipboardState(copiedFileURL: url)
        return true
    }

    private func waitForBackgroundSourceCopiesThenDeleteSource(_ tempURL: URL) async {
        // Wait only for upload lease preparation (not the network upload itself) and clipboard copy.
        if let leaseTask = automaticUploadLeaseTasks[tempURL] {
            _ = await leaseTask.value
        }
        if let copyTask = automaticClipboardCopyTasks[tempURL] {
            _ = await copyTask.value
            if automaticClipboardCopyTasks[tempURL] == copyTask {
                automaticClipboardCopyTasks[tempURL] = nil
            }
        }
        try? FileManager.default.removeItem(at: tempURL)
        cleanupDeliverySessionIfIdle(for: tempURL)
    }

    func setAutomaticClipboardCopyTaskForTesting(
        _ task: Task<Bool, Never>,
        for url: URL
    ) {
        automaticClipboardCopyTasks[url] = task
    }

    func waitForAutomaticUploadNetworkTaskForTesting(for url: URL) async {
        await automaticUploadNetworkTasks[url]?.value
    }

    func waitForAutomaticClipboardCopyTaskForTesting(for url: URL) async {
        _ = await automaticClipboardCopyTasks[url]?.value
    }

    func hasDeliverySessionForTesting(for url: URL) -> Bool {
        deliverySessions[url] != nil
    }

    func deliverySessionForTesting(for url: URL) -> RecordingDeliverySession? {
        deliverySessions[url]
    }

    func hasAutomaticClipboardCopyTaskForTesting(for url: URL) -> Bool {
        automaticClipboardCopyTasks[url] != nil
    }

    func hasAutomaticClipboardCopyStateForTesting(for url: URL) -> Bool {
        automaticClipboardCopyState[url] != nil
    }

    // MARK: - UI Helpers

    private func dismissOverlay() {
        cancelPendingSelectionTasks()
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
        selectionModeWindow?.close()
        selectionModeWindow = nil
        activeSelectionMode = nil
    }

    private func startClickHighlight() {
        guard settings.highlightClicks else { return }

        let window = ClickHighlightWindow(displayID: selectedDisplayID)
        window.showWindow()
        clickHighlightWindow = window

        let monitor = ClickMonitor()
        monitor.onClick = { [weak self] point in
            Task { @MainActor in
                self?.clickHighlightWindow?.showClick(at: point)
            }
        }
        monitor.start()
        clickMonitor = monitor
    }

    private func stopClickHighlight() {
        clickMonitor?.stop()
        clickMonitor = nil
        clickHighlightWindow?.hideWindow()
        clickHighlightWindow?.close()
        clickHighlightWindow = nil
    }

    /// Ensures Input Monitoring is available when the key HUD is enabled.
    /// Must run **before** capture starts so permission UI is not recorded.
    /// Returns whether this attempt should show the overlay, continue without
    /// it, or stop so the user can grant access and start recording again.
    private func prepareKeyPressOverlayPermission() -> KeyPressOverlayPermissionDecision {
        if let preflightKeyPressPermissionForTesting {
            return preflightKeyPressPermissionForTesting()
        }
        guard settings.showKeyPressesWhileRecording else { return .continueWithoutOverlay }

        // Window-target recordings don't show or record keystrokes yet.
        if case .window = selectedTarget {
            return .continueWithoutOverlay
        }

        let permissions = PermissionManager()
        if permissions.requestInputMonitoringPermission() {
            return .showOverlay
        }

        return showInputMonitoringNeededAlert(permissions: permissions)
    }

    /// Whether non-destructive overlays (cursor, camera, keystrokes) will be rendered in the editor
    /// instead of burned directly into the raw recording.
    nonisolated static func shouldRenderOverlaysInEditor(
        isCameraOnly: Bool,
        completion: RecordingCompletion
    ) -> Bool {
        !isCameraOnly && completion == .edit
    }

    /// Keeps HUD exclusion and telemetry capture in lockstep so keystrokes are never both
    /// burned into the raw video and recorded for editor re-rendering.
    nonisolated static func keystrokeCapturePolicy(
        openEditorAfterRecording: Bool
    ) -> (excludeHUDFromCapture: Bool, recordTelemetry: Bool) {
        (excludeHUDFromCapture: openEditorAfterRecording, recordTelemetry: openEditorAfterRecording)
    }

    private func startKeyPressOverlay(recordTelemetry: Bool) {
        guard settings.showKeyPressesWhileRecording else { return }
        if case .window = selectedTarget { return }
        guard let recordingFrame = appKitRecordingFrame() else { return }

        // Permission was preflighted before capture; never create the HUD without access.
        let permissions = PermissionManager()
        permissions.checkInputMonitoringPermission()
        guard permissions.inputMonitoringGranted else { return }

        stopKeyPressOverlay()

        let window = KeyPressOverlayWindow(settings: settings, recordingFrame: recordingFrame)
        window.show()
        keyPressOverlayWindow = window

        let monitor = KeyPressMonitor()
        // Only record keystrokes to telemetry when the HUD is excluded from raw capture.
        let telemetryToRecord = recordTelemetry ? cursorTelemetry : nil
        // Prefer detailed callback so command-ish keys (⌘/⌃) start a new bezel line (KeyCastr).
        monitor.onKeyDisplayDetailed = { [weak self, weak telemetry = telemetryToRecord] label, isCommand in
            telemetry?.recordKeystroke(label: label, isCommand: isCommand)
            Task { @MainActor in
                self?.keyPressOverlayWindow?.appendChip(label, isCommand: isCommand)
            }
        }
        monitor.start()
        keyPressMonitor = monitor
    }

    /// Recording selection as an AppKit global frame (bottom-left origin).
    /// Shared by controls, border, PiP, and the key-press HUD.
    private func appKitRecordingFrame() -> CGRect? {
        guard let screen = selectedScreen else { return nil }
        let screenFrame = screen.frame
        let viewY = screenFrame.height - selectedRect.origin.y - selectedRect.height
        return CGRect(
            x: selectedRect.origin.x + screenFrame.origin.x,
            y: viewY + screenFrame.origin.y,
            width: selectedRect.width,
            height: selectedRect.height
        )
    }

    private func stopKeyPressOverlay() {
        keyPressMonitor?.stop()
        keyPressMonitor = nil
        keyPressOverlayWindow?.hideAndClose()
        keyPressOverlayWindow = nil
    }

    private func showInputMonitoringNeededAlert(
        permissions: PermissionManager
    ) -> KeyPressOverlayPermissionDecision {
        selectionBorderWindow?.apply(.hidden)
        closeSelectionDimensionBadgePanel()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Input Monitoring Needed")
        alert.informativeText = String(localized: "To show key presses while recording, enable Capso in System Settings > Privacy & Security > Input Monitoring, then start recording again.")
        alert.addButton(withTitle: String(localized: "Open Input Monitoring Settings"))
        alert.addButton(withTitle: String(localized: "Continue Without Overlay"))
        alert.window.level = .screenSaver + 2
        let response = alert.runModal()
        let decision = KeyPressOverlayPermissionDecision.forAlertResponse(response)
        if decision == .cancelRecording {
            permissions.openInputMonitoringSettings()
        }
        return decision
    }

    private func startCursorTelemetry(savingTo inProgressURL: URL?) {
        // CursorTelemetry normalizes CGEvent positions, which are in global
        // TOP-LEFT origin. `selectedRect` is in display-local top-left origin
        // (see handleAreaSelected), so the correct global-top-left origin of
        // the recording rect is `CGDisplayBounds(displayID).origin + selectedRect.origin`.
        //
        // Do NOT use NSScreen.frame here — that is in AppKit BOTTOM-LEFT origin
        // and would require flipping CGEvent positions to match, which is what
        // downstream code does NOT do. Using the bottom-left rect against a
        // top-left event position produces an overlay cursor drawn at the
        // wrong on-screen location.
        let displayBounds = CGDisplayBounds(selectedDisplayID)
        let globalRect = CGRect(
            x: displayBounds.origin.x + selectedRect.origin.x,
            y: displayBounds.origin.y + selectedRect.origin.y,
            width: selectedRect.width,
            height: selectedRect.height
        )
        let telemetry = CursorTelemetry(recordingRect: globalRect)
        recorder.onFirstVideoFrame = { [weak telemetry, cameraManager] hostTime in
            telemetry?.alignOrigin(toHostTime: hostTime)
            cameraManager.setRecordingOrigin(hostTime: hostTime)
        }
        telemetry.start(incrementalSaveURL: inProgressURL)
        cursorTelemetry = telemetry
        inProgressTelemetryURL = inProgressURL
    }

    private func discardCursorTelemetry() {
        cursorTelemetry?.stop()
        cursorTelemetry = nil
        if let inProgressTelemetryURL {
            CursorTelemetry.removeTelemetryFiles(at: inProgressTelemetryURL)
        }
        inProgressTelemetryURL = nil
    }

    private func captureCursorTelemetrySnapshot() -> CursorTelemetryData? {
        guard let telemetry = cursorTelemetry else { return nil }
        let snapshot = telemetry.stopAndExportData()
        cursorTelemetry = nil
        if let inProgressTelemetryURL {
            CursorTelemetry.removeTelemetryFiles(at: inProgressTelemetryURL)
        }
        inProgressTelemetryURL = nil
        return snapshot
    }

    private func persistCursorTelemetrySnapshot(_ snapshot: CursorTelemetryData) async -> URL? {
        let recordingsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/Recordings", isDirectory: true)
        let telemetryURL = recordingsDir.appendingPathComponent("\(UUID().uuidString).cursor.json")
        do {
            try await CursorTelemetry.saveAsync(snapshot, to: telemetryURL)
            return telemetryURL
        } catch {
            NSLog("[Capso] Failed to persist cursor telemetry: %@", error.localizedDescription)
            return nil
        }
    }

    private func showBorder() {
        guard let screen = selectedScreen,
              let recordingFrame = appKitRecordingFrame() else { return }
        // `RecordingBorderWindow` owns the outward outset (borderWidth + safetyMargin)
        // so the red border sits cleanly outside the capture area without double expansion.
        borderWindow = RecordingBorderWindow(frame: recordingFrame, screen: screen)
        borderWindow?.show()
    }

    private func showCameraPiP(
        restorationState: CameraPiPRestorationState? = nil,
        standalone: Bool = false
    ) {
        // Close existing PiP first to prevent duplicates
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil

        let pipWindow = CameraPiPWindow(
            cameraManager: cameraManager,
            settings: settings,
            recordingFrame: standalone ? nil : appKitRecordingFrame(),
            restorationState: restorationState
        )
        pipWindow.onCameraSelected = { [weak self] deviceID in
            self?.handlePiPCameraSelected(deviceID)
        }
        pipWindow.shouldHandlePresentationEscape = { [weak self] in
            self?.shouldAllowCameraPiPPresentationEscape() ?? false
        }
        pipWindow.suppressQuickPillForUnexcludedRecording = isRecording && excludedCameraPiPWindowID == nil
        cameraPiPWindow = pipWindow
        pipWindow.show()
    }

    func shouldAllowCameraPiPPresentationEscape() -> Bool {
        overlayWindows.isEmpty
            && !escapeMonitor.isRoutingActive
            && !discardConfirmationEscapeMonitor.isRoutingActive
            && !discardConfirmationEscapeMonitor.suppressingHeldEscape
            && !isConfirmingDiscard
            && teleprompterWindow?.state.isEditing != true
    }

    private func handlePiPCameraSelected(_ deviceID: String?) {
        if let cockpitPanel, cockpitPanel.state.phase == .setup {
            cockpitPanel.setCameraSelection(enabled: deviceID != nil, deviceID: deviceID)
            return
        }
        if let deviceID {
            cameraManager.selectedDeviceID = deviceID
            try? cameraManager.start()
        } else {
            if let pip = cameraPiPWindow, isExcludedRecordingCameraPiP(pip) {
                if pip.presentationModeActive {
                    pip.exitPresentationMode()
                }
                pip.orderOut(nil)
            } else {
                dismissStandaloneCameraOverlay()
            }
        }
    }

    private func showCameraPermissionDeniedAlert() {
        let shouldRestoreCockpit = cockpitPanel?.isVisible == true && cockpitPanel?.state.phase == .setup
        if shouldRestoreCockpit {
            cockpitPanel?.orderOut(nil)
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Camera Access Needed")
        alert.informativeText = String(localized: "Camera access is turned off. Enable Capso in System Settings > Privacy & Security > Camera, then try again.")
        alert.addButton(withTitle: String(localized: "Open Camera Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .screenSaver + 2

        let response = alert.runModal()
        if shouldRestoreCockpit {
            cockpitPanel?.show()
        }
        guard response == .alertFirstButtonReturn,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func hideRecordingUI(keepTeleprompter: Bool = false) {
        recordingSessionToken &+= 1
        lowDiskPreflightTask?.cancel()
        lowDiskPreflightTask = nil
        launchedFromSetupCockpit = false
        removeMarkerShortcut()
        discardConfirmationEscapeMonitor.stop()
        isConfirmingDiscard = false
        recordedMarkers = []
        if !keepTeleprompter {
            closeTeleprompter()
        }
        stopClickHighlight()
        stopKeyPressOverlay()
        discardCursorTelemetry()
        // Does nothing once the camera video was finished.
        cameraManager.discardRecording()
        if let sheet = cockpitPanel?.attachedSheet {
            cockpitPanel?.endSheet(sheet, returnCode: .cancel)
        }
        cockpitPanel?.close()
        cockpitPanel = nil
        desktopIconsCover?.setHiddenForRecording(false)
        dismissAudioWarning()
        closeSelectionBorderWindow()
        borderWindow?.hide()
        borderWindow = nil
        // Force PiP window off screen before closing
        standaloneCameraOverlayTask?.cancel()
        standaloneCameraOverlayTask = nil
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        excludedCameraPiPWindowID = nil
        cameraManager.stop()
    }

    func openProjectBundle(at url: URL) {
        guard !focusEditor(savingTo: url) else { return }
        do {
            let manifest = try CapsoProjectBundle.loadBundle(at: url)
            presentEditor(restoring: manifest, persistenceTarget: .projectBundle(url))
        } catch {
            NSLog("[Capso] Couldn't open project: %@", String(describing: error))
            EditorCoordinator.showProjectAlert(String(localized: "Failed to Open Project"), error: error)
        }
    }

    func openProjectBundleWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.capsoProject]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let url = urls.first else { return }
            self?.openProjectBundle(at: url)
        }
    }

    private func startAutomaticUploadIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat,
        configuration: RecordingDeliveryConfiguration
    ) {
        guard configuration.autoUploadEnabled,
              let shareCoordinator = configuration.shareCoordinator else {
            return
        }
        let exportCodec = configuration.codec
        let exportQuality = configuration.quality
        let session = deliverySession(for: url)
        let fileExtension = format == .gif ? "gif" : "mp4"
        let contentType = format == .gif ? "image/gif" : "video/mp4"
        let leaseDirectory = uploadLeaseDirectory
        let clipboardCopyTask = automaticClipboardCopyTasks[url]
        let hadAutoCopy = configuration.autoCopyEnabled

        // Phase 1: Prepare an independent upload file lease on the background file I/O queue.
        // Direct save and source MOV cleanup wait only on this lease, never on network upload.
        let leaseTask = Task<URL?, Never> { [weak self] in
            defer {
                self?.automaticUploadLeaseTasks[url] = nil
                self?.cleanupDeliverySessionIfIdle(for: url)
            }
            guard self != nil else { return nil }

            let uploadLeaseURL = leaseDirectory
                .appendingPathComponent("capso_upload_\(UUID().uuidString)")
                .appendingPathExtension(fileExtension)
            do {
                try FileManager.default.createDirectory(at: leaseDirectory, withIntermediateDirectories: true)
                try await session.materializeSharedArtifact(
                    format: format,
                    quality: exportQuality,
                    codec: exportCodec,
                    to: uploadLeaseURL,
                    progress: nil
                )
                return uploadLeaseURL
            } catch {
                try? FileManager.default.removeItem(at: uploadLeaseURL)
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: error.localizedDescription
                )
                return nil
            }
        }
        automaticUploadLeaseTasks[url] = leaseTask

        // Phase 2: Perform network upload independently using the owned lease file.
        let networkTask = Task<Void, Never> { [weak self] in
            defer {
                self?.automaticUploadNetworkTasks[url] = nil
            }
            guard let uploadLeaseURL = await leaseTask.value else { return }
            defer { try? FileManager.default.removeItem(at: uploadLeaseURL) }
            guard let self else { return }

            do {
                let cloudURL = try await self.uploadRecordingFile(
                    shareCoordinator,
                    uploadLeaseURL,
                    contentType
                )
                if hadAutoCopy {
                    _ = await clipboardCopyTask?.value
                    self.copyCloudShareURL(cloudURL)
                }
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share ready"),
                    body: String(localized: "Link copied to clipboard.")
                )
            } catch let error as ShareError {
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: error.localizedSummary
                )
            } catch {
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share failed"),
                    body: error.localizedDescription
                )
            }
        }
        automaticUploadNetworkTasks[url] = networkTask
    }
}

// MARK: - Bounded Background File I/O Executor

private enum RecordingFileIOExecutor {
    private static let queue = DispatchQueue(
        label: "com.capso.recording.file-io",
        qos: .userInitiated
    )

    static func run<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Single-Flight Recording Delivery Session

@MainActor
final class RecordingDeliverySession {
    struct ExportKey: Hashable, Sendable {
        let format: ExportFormat
        let quality: ExportQuality
        let codec: VideoCodec
    }

    typealias ArtifactExporter = @Sendable (URL, ExportOptions, (@Sendable (Double) -> Void)?) async throws -> URL
    typealias ArtifactCopier = @Sendable (URL, URL) async throws -> Void

    private final class ProgressMulticaster: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[UUID: @Sendable (Double) -> Void]>(initialState: [:])

        @discardableResult
        func add(_ observer: @escaping @Sendable (Double) -> Void) -> UUID {
            let id = UUID()
            lock.withLock { $0[id] = observer }
            return id
        }

        func remove(_ id: UUID) {
            lock.withLock { $0[id] = nil }
        }

        func broadcast(_ value: Double) {
            let observers = lock.withLock { Array($0.values) }
            for observer in observers {
                observer(value)
            }
        }
    }

    private struct InFlightEntry {
        let task: Task<URL, Error>
        let progress: ProgressMulticaster
    }

    private let sourceURL: URL
    private let exporter: ArtifactExporter
    private let fileCopier: ArtifactCopier
    private let stagingDirectory: URL
    private var inFlightTasks: [ExportKey: InFlightEntry] = [:]
    private var completedArtifacts: [ExportKey: URL] = [:]
    private var isInvalidated = false
    private var activeLeaseCount = 0
    private var pendingCleanupTasks: [Task<URL, Error>] = []
    private nonisolated(unsafe) var stagingCleanupStarted = false

    var stagingDirectoryForTesting: URL { stagingDirectory }

    init(
        sourceURL: URL,
        exporter: @escaping ArtifactExporter,
        fileCopier: @escaping ArtifactCopier = { source, destination in
            try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: destination)
        }
    ) {
        self.sourceURL = sourceURL
        self.exporter = exporter
        self.fileCopier = fileCopier
        self.stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-delivery-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        if !stagingCleanupStarted {
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
    }

    /// Exports/reuses the shared artifact for `(format, quality, codec)` and clones/copies it
    /// to `destination` on the background file I/O executor while keeping the staging directory
    /// lease alive across the entire copy.
    func materializeSharedArtifact(
        format: RecordingKit.RecordingFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        guard !isInvalidated else { throw CancellationError() }
        activeLeaseCount += 1
        defer {
            activeLeaseCount -= 1
            scheduleStagingDirectoryRemovalIfReady()
        }
        let sharedArtifact = try await sharedArtifactURL(
            format: format,
            quality: quality,
            codec: codec,
            progress: progress
        )
        try await fileCopier(sharedArtifact, destination)
    }

    /// Single-flight export for `(format, quality, codec)`. Concurrent callers await the
    /// same task and receive multicast progress updates; subsequent callers reuse the
    /// immutable staged artifact; failures clear the slot so retries can run cleanly.
    func sharedArtifactURL(
        format: RecordingKit.RecordingFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard !isInvalidated else { throw CancellationError() }
        let exportFormat: ExportFormat = format == .gif ? .gif : .mp4
        let key = ExportKey(format: exportFormat, quality: quality, codec: codec)

        if let existing = completedArtifacts[key],
           FileManager.default.fileExists(atPath: existing.path) {
            progress?(1.0)
            return existing
        }

        if let running = inFlightTasks[key] {
            let observerID = progress.map { running.progress.add($0) }
            defer {
                if let observerID {
                    running.progress.remove(observerID)
                }
            }
            let artifact = try await running.task.value
            guard !isInvalidated else { throw CancellationError() }
            return artifact
        }

        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let ext = format == .gif ? "gif" : "mp4"
        let destination = stagingDirectory
            .appendingPathComponent("shared_\(codec.rawValue)_\(UUID().uuidString)")
            .appendingPathExtension(ext)
        let options = ExportOptions(
            format: exportFormat,
            quality: quality,
            destination: destination,
            codec: codec
        )
        let source = sourceURL
        let exportFn = exporter
        let multicaster = ProgressMulticaster()
        let observerID = progress.map { multicaster.add($0) }
        defer {
            if let observerID {
                multicaster.remove(observerID)
            }
        }

        let task = Task<URL, Error> {
            try await exportFn(source, options, { value in
                multicaster.broadcast(value)
            })
        }
        inFlightTasks[key] = InFlightEntry(task: task, progress: multicaster)

        do {
            let artifact = try await task.value
            if inFlightTasks[key]?.task == task {
                inFlightTasks[key] = nil
            }
            guard !isInvalidated else {
                try? FileManager.default.removeItem(at: destination)
                throw CancellationError()
            }
            completedArtifacts[key] = artifact
            return artifact
        } catch {
            if inFlightTasks[key]?.task == task {
                inFlightTasks[key] = nil
            }
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Cancels all in-flight export tasks and deletes `stagingDirectory` only after all
    /// cancelled tasks and active copy leases have finished.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        let runningEntries = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        completedArtifacts.removeAll()
        for entry in runningEntries {
            entry.task.cancel()
            pendingCleanupTasks.append(entry.task)
        }
        scheduleStagingDirectoryRemovalIfReady()
    }

    private func scheduleStagingDirectoryRemovalIfReady() {
        guard isInvalidated, activeLeaseCount == 0, !stagingCleanupStarted else { return }
        stagingCleanupStarted = true
        let tasksToDrain = pendingCleanupTasks
        pendingCleanupTasks.removeAll()
        let directory = stagingDirectory

        if tasksToDrain.isEmpty {
            try? FileManager.default.removeItem(at: directory)
            return
        }

        Task { @MainActor in
            for task in tasksToDrain {
                _ = await task.result
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Runs `cloneOrCopyItem(from:to:)` off `@MainActor` on the bounded file I/O queue so
    /// cross-volume multi-GB copies never block the UI.
    nonisolated static func cloneOrCopyItemAsync(from source: URL, to destination: URL) async throws {
        try await RecordingFileIOExecutor.run {
            try cloneOrCopyItem(from: source, to: destination)
        }
    }

    /// Prefers an instant APFS same-volume clone (`clonefile`) and falls back to `copyItem`
    /// across volumes or filesystems that do not support cloning.
    nonisolated static func cloneOrCopyItem(from source: URL, to destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }
}

// MARK: - Unified Recording Escape Monitor

@MainActor
final class RecordingEscapeMonitor {
    enum KeyEventAction: Equatable {
        case passThrough
        case swallow
        case consumeAndCancel
    }

    static let escapeKeyCode: UInt16 = UInt16(kVK_Escape)

    private let onEscape: @MainActor () -> Void
    private let eventTap = MainRunLoopEventTap()
    private nonisolated(unsafe) var globalMonitor: Any?
    private nonisolated(unsafe) var localMonitor: Any?
    private var generation: UInt64 = 0
    private(set) var isRoutingActive = false
    private(set) var suppressingHeldEscape = false
    private var suppressionDeadline: TimeInterval = 0
    nonisolated(unsafe) private var suppressionTimeoutWorkItem: DispatchWorkItem?

    /// Injectable modal/sheet priority check (STD-5): active modal windows and attached sheets
    /// always take priority over recording Escape routing.
    var isModalOrSheetActive: @MainActor () -> Bool = {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
    }

    /// Evaluates whether the supplied key window's active text input has marked (uncommitted IME) text.
    static func hasActiveIMEComposition(in keyWindow: NSWindow?) -> Bool {
        (keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    /// Injectable key-window lookup used by the default `isIMEComposing` predicate.
    var keyWindowProvider: @MainActor () -> NSWindow? = { NSApp.keyWindow }

    /// Injectable IME composition check: while the key window's active text input has marked
    /// (uncommitted CJK) text, Escape must pass through untouched so the IME can cancel composition.
    lazy var isIMEComposing: @MainActor () -> Bool = { [weak self] in
        Self.hasActiveIMEComposition(in: self?.keyWindowProvider())
    }

    /// Safety timeout for post-consumption held-Escape suppression if `keyUp` is ever lost.
    var repeatSuppressionTimeout: TimeInterval = 2.0
    var repeatSuppressionPollInterval: TimeInterval = 0.5
    var isEscapeKeyStillPressed: @MainActor () -> Bool = {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Escape))
    }

    init(onEscape: @escaping @MainActor () -> Void) {
        self.onEscape = onEscape
    }

    func start() {
        isRoutingActive = true
        generation &+= 1
        let expectedGeneration = generation

        // Reinstall listeners cleanly with the fresh session generation.
        teardownAllListeners()

        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let tapInstalled = eventTap.start(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask
        ) { [weak self] type, event, _ in
            guard let self, type == .keyDown || type == .keyUp else {
                return Unmanaged.passUnretained(event)
            }
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let isKeyDown = (type == .keyDown)
            let isRepeat = isKeyDown && (event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
            let action = self.handleKeyEvent(
                isKeyDown: isKeyDown,
                keyCode: keyCode,
                isRepeat: isRepeat,
                expectedGeneration: expectedGeneration
            )
            return action == .passThrough ? Unmanaged.passUnretained(event) : nil
        }

        // Only install NSEvent fallback monitors when the active CGEventTap could not be created
        // (e.g., Accessibility permission not granted), avoiding redundant listeners.
        guard !tapInstalled else { return }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Self.escapeKeyCode, !event.isARepeat else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.isRoutingActive,
                      self.generation == expectedGeneration,
                      !self.isModalOrSheetActive(),
                      !self.isIMEComposing() else { return }
                self.onEscape()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            let isKeyDown = (event.type == .keyDown)
            let isRepeat = isKeyDown && event.isARepeat
            let action = self.handleKeyEvent(
                isKeyDown: isKeyDown,
                keyCode: event.keyCode,
                isRepeat: isRepeat,
                expectedGeneration: expectedGeneration
            )
            return action == .passThrough ? event : nil
        }
    }

    func stop() {
        isRoutingActive = false
        generation &+= 1
        // Global monitor cannot swallow events; always remove immediately on stop.
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        // If an Escape keyDown was just consumed and its keyUp has not arrived yet, keep
        // the active tap / local monitor in repeat-suppression-only mode until keyUp or timeout.
        if suppressingHeldEscape {
            scheduleSuppressionTimeoutIfNeeded()
        } else {
            teardownAllListeners()
        }
    }

    /// Processes a keyDown/keyUp event for both EventTap and local NSEvent monitor fallback.
    /// Exposed as internal so unit tests can deterministically exercise every state transition.
    @discardableResult
    func handleKeyEvent(
        isKeyDown: Bool,
        keyCode: UInt16,
        isRepeat: Bool,
        expectedGeneration: UInt64? = nil
    ) -> KeyEventAction {
        guard keyCode == Self.escapeKeyCode else { return .passThrough }

        if !isKeyDown {
            guard suppressingHeldEscape else { return .passThrough }
            disarmHeldEscapeSuppression()
            scheduleTeardownIfIdle()
            return .swallow
        }

        if isRepeat {
            if suppressingHeldEscape {
                return .swallow
            }
            if isRoutingActive && !isModalOrSheetActive() && !isIMEComposing() {
                return .swallow
            }
            return .passThrough
        }

        // Fresh non-repeat Escape press recovers from any missed keyUp.
        if suppressingHeldEscape {
            disarmHeldEscapeSuppression()
        }

        guard isRoutingActive else {
            scheduleTeardownIfIdle()
            return .passThrough
        }

        // STD-5: Active modal alerts, attached sheets, and active IME composition always take Escape priority.
        if isModalOrSheetActive() || isIMEComposing() {
            return .passThrough
        }

        armHeldEscapeSuppression()
        let token = expectedGeneration ?? generation
        Task { @MainActor [weak self] in
            guard let self, self.isRoutingActive, self.generation == token else { return }
            self.onEscape()
        }
        return .consumeAndCancel
    }

    private func armHeldEscapeSuppression() {
        suppressingHeldEscape = true
        suppressionDeadline = ProcessInfo.processInfo.systemUptime + max(0.05, repeatSuppressionTimeout)
        scheduleSuppressionTimeoutIfNeeded()
    }

    private func disarmHeldEscapeSuppression() {
        suppressingHeldEscape = false
        suppressionTimeoutWorkItem?.cancel()
        suppressionTimeoutWorkItem = nil
    }

    private func scheduleSuppressionTimeoutIfNeeded() {
        guard suppressingHeldEscape else { return }
        suppressionTimeoutWorkItem?.cancel()
        let remaining = max(0, suppressionDeadline - ProcessInfo.processInfo.systemUptime)
        let delay = min(max(0.01, repeatSuppressionPollInterval), max(0.01, remaining))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.suppressingHeldEscape else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if now >= self.suppressionDeadline || !self.isEscapeKeyStillPressed() {
                    self.disarmHeldEscapeSuppression()
                    self.teardownListenersIfIdle()
                } else {
                    self.scheduleSuppressionTimeoutIfNeeded()
                }
            }
        }
        suppressionTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleTeardownIfIdle() {
        guard !isRoutingActive && !suppressingHeldEscape else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.teardownListenersIfIdle()
            }
        }
    }

    private func teardownListenersIfIdle() {
        guard !isRoutingActive && !suppressingHeldEscape else { return }
        teardownAllListeners()
    }

    private func teardownAllListeners() {
        eventTap.stop()
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
    }

    deinit {
        suppressionTimeoutWorkItem?.cancel()
        nonisolated(unsafe) let gm = globalMonitor
        nonisolated(unsafe) let lm = localMonitor
        guard gm != nil || lm != nil else { return }
        if Thread.isMainThread {
            if let gm { NSEvent.removeMonitor(gm) }
            if let lm { NSEvent.removeMonitor(lm) }
        } else {
            DispatchQueue.main.async {
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
            }
        }
    }
}

extension CameraOverlayStyle {
    /// Starts out looking like the floating camera window.
    init(cameraShape: CameraShape, mirrored: Bool, enabled: Bool) {
        let shape: CameraOverlayShape = switch cameraShape {
        case .circle: .circle
        case .square: .square
        case .landscape, .portrait: .roundedRect
        }
        self.init(enabled: enabled, shape: shape, mirrored: mirrored)
    }
}
