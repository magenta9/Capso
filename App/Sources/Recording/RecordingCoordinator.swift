// App/Sources/Recording/RecordingCoordinator.swift
import AppKit
import AVFoundation
import Carbon.HIToolbox
import Observation
import RecordingKit
import CameraKit
import CaptureKit
import SharedKit
import UniformTypeIdentifiers

private extension RecordingKit.RecordingFormat {
    var fileFormat: FileFormat { self == .gif ? .gif : .mp4 }
}

enum KeyPressOverlayPermissionDecision: Equatable {
    case showOverlay
    case continueWithoutOverlay
    case cancelRecording

    static func forAlertResponse(_ response: NSApplication.ModalResponse) -> Self {
        response == .alertFirstButtonReturn ? .cancelRecording : .continueWithoutOverlay
    }
}

/// Coordinates selection, recording and the session's preview or save action.
@MainActor
@Observable
final class RecordingCoordinator {
    private let settings: AppSettings
    @ObservationIgnored private var defaultsObserver: DefaultsObservationToken?
    let recorder = ScreenRecorder()
    let cameraManager: CameraManager
    var desktopIconsCover: DesktopIconsCover?

    var isRecording: Bool {
        recorder.state != .idle
    }

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var selectionModeWindow: RecordingSelectionModeWindow?
    private var windowSelectionTask: Task<Void, Never>?
    private var selectionFlowToken: UInt64 = 0
    private var cockpitPanel: RecordingCockpitPanel?
    private enum FrameLossWarning { case none, pending, ignored }
    @ObservationIgnored private var frameLossWarning = FrameLossWarning.none
    private var selectionBorderWindow: StageSelectionFrameWindow?
    private var selectionDimensionBadgePanel: CaptureSelectionDimensionBadgePanel?
    private var teleprompterWindow: TeleprompterWindow?
    private var borderWindow: RecordingBorderWindow?
    private struct PreviewSession {
        let window: RecordingPreviewWindow
        let sourceURL: URL
    }

    private var cameraPiPWindow: CameraPiPWindow?
    private var standaloneCameraOverlayTask: Task<Void, Never>?
    private var windowOverlayUpdateTask: Task<Void, Never>?
    private var cockpitSessionToken: UInt64 = 0
    private var cameraOverlaySessionToken: UInt64 = 0
    private var isCameraOverlayDesired = false
    private let previewStack: CaptureResultStack
    private var previewSessions: [PreviewSession] = []
    var recordingPreviewWindow: RecordingPreviewWindow? { previewSessions.last?.window }
    var openPreviewCountForTesting: Int { previewSessions.count }
    private var clickMonitor: ClickMonitor?
    private var clickHighlightWindow: ClickHighlightWindow?
    private var keyPressMonitor: KeyPressMonitor?
    private var keyPressOverlayWindow: KeyPressOverlayWindow?
    private var countdownWindow: CountdownWindow?
    private var pendingRecordingFlowWorkItem: DispatchWorkItem?
    private var pendingRecordingFlowToken: UInt64 = 0
    weak var overlaySessionArbiter: OverlaySessionArbiter?
    private var arbiterHandle: OverlaySessionHandle?
    @ObservationIgnored private lazy var escapeMonitor = RecordingEscapeMonitor(
        onConsume: { [weak self] in self?.acceptRecordingEscape() }
    ) { [weak self] in
        guard let self else { return }
        if !self.cancelCockpitSheet() { self.cancelPendingRecordingFlow() }
    }
    @ObservationIgnored private lazy var discardConfirmationEscapeMonitor = RecordingEscapeMonitor { [weak self] in
        self?.cancelActiveDiscardConfirmation()
    }
    private var deliverySessions: [URL: RecordingDeliverySession] = [:]
    private var expectedSourceIdentities: [URL: DeliveryFileIdentity] = [:]
    private var activeExportCounts: [URL: Int] = [:]
    private var pendingPresentationURLs: Set<URL> = []
    @ObservationIgnored var copyRecordingFile: (URL) -> Bool = { url in
        RecordingClipboard.copy(fileURL: url, cleaningDirectory: url.deletingLastPathComponent())
    }
    @ObservationIgnored var clipboardExportDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("capso-clipboard-exports", isDirectory: true)
    @ObservationIgnored var cloneOrCopyArtifact: @Sendable (URL, URL) async throws -> Void = { source, destination in
        try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: destination)
    }
    @ObservationIgnored
    var exportRecordingArtifact: RecordingDeliverySession.ArtifactExporter = { source, options, progress in
        try await DirectRecordingExporter.export(source: source, options: options, progress: progress)
    }
    private struct CachedClipboardCopy {
        let copiedURL: URL
        let sourceIdentity: DeliveryFileIdentity
        let copiedIdentity: DeliveryFileIdentity
    }
    private var automaticClipboardCopyTasks: [URL: Task<Bool, Never>] = [:]
    private var cachedClipboardCopies: [URL: CachedClipboardCopy] = [:]
    @ObservationIgnored private weak var recordingWarningToast: ToastWindow?
    @ObservationIgnored private var recordingWarningSession: UInt64 = 0

    // Selection state
    private var selectedRect: CGRect = .zero
    private var selectedScreen: NSScreen?
    private var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var selectedTarget: RecordingTarget?
    private var selectedWindowFullSize: CGSize?
    private var activeSelectionMode: RecordingSelectionMode?
    private var currentSelectionStoresAsLastArea = true
    private var pendingToolbarDraft: RecordingToolbarDraft?

    // Current recording inputs (used by restart)
    private var currentRecording: (request: RecordingRequest, displayID: CGDirectDisplayID)?
    private var currentRequest: RecordingRequest? { currentRecording?.request }
    @ObservationIgnored var previewSavePresentation = SavePanelPresentation.live

    private struct RecordedTake {
        let result: RecordingResult
        let codec: VideoCodec
        let displayID: CGDirectDisplayID
    }

    private struct RecordingPreparation {
        let sessionToken: UInt64
        let request: RecordingRequest
        let config: RecordingConfig
        let displayID: CGDirectDisplayID
        let restoredCamera: CameraPiPRestorationState?
        let cameraSession: UInt64
        let options: RecordingCaptureOptions
    }

    private struct RecordingDeliveryConfiguration {
        let completion: RecordingCompletion
        let displayID: CGDirectDisplayID
        let codec: VideoCodec
        let quality: ExportQuality
        let exportLocation: URL
        let autoCopyEnabled: Bool
    }

    private var pendingRestart: RecordedTake?
    private var isConfirmingDiscard = false
    private(set) var isStartingRecording = false
    private var recordingStartupTask: Task<Void, Never>?
    private var recordingSessionToken: UInt64 = 0
    @ObservationIgnored private var cancelledPreflightToken: UInt64?
    private var launchedFromSetupCockpit = false
    private var lowDiskPreflightTask: Task<Void, Never>?
    @ObservationIgnored
    var preflightAvailableBytes: @Sendable (URL) -> Int64? = DiskSpace.availableBytes(at:)
    @ObservationIgnored lazy var startRecorder: @MainActor (
        RecordingConfig, [CGWindowID], [CGWindowID], @MainActor () -> Bool,
        (@MainActor (RecordingEncoderWarning) async -> RecordingEncoderWarning.Choice)?
    ) async throws -> VideoCodec = recorder.startRecording
    @ObservationIgnored
    var updateWindowRecordingOverlaysForTesting: (@MainActor ([CGWindowID]) -> Void)?
    @ObservationIgnored
    var windowFrameLookupForTesting: (@MainActor (CGWindowID) -> CGRect?)?
    var lastDiscardCleanupTaskForTesting: Task<Void, Never>?
    var clickHighlightWindowForTesting: ClickHighlightWindow? { clickHighlightWindow }
    var selectedDisplayIDForTesting: CGDirectDisplayID { selectedDisplayID }
    var currentRecordingDisplayIDForTesting: CGDirectDisplayID? { currentRecording?.displayID }
    func setCurrentRecordingDisplayIDForTesting(_ displayID: CGDirectDisplayID) {
        if let current = currentRecording {
            currentRecording = (request: current.request, displayID: displayID)
        }
    }
    @ObservationIgnored
    var stopRecorderForTesting: (@MainActor () async throws -> RecordingResult)?
    @ObservationIgnored
    var preflightLowDiskConfirmationForTesting: (@MainActor () -> Bool)?
    @ObservationIgnored
    var preflightLowDiskConfirmationAsyncForTesting: (@MainActor () async -> Bool)?
    @ObservationIgnored
    var preflightKeyPressPermissionForTesting: (@MainActor () -> KeyPressOverlayPermissionDecision)?
    @ObservationIgnored
    var inputMonitoringGrantedProviderForTesting: (@MainActor () -> Bool)?
    @ObservationIgnored
    var installKeyPressMonitor: @MainActor (KeyPressMonitor) -> Void = { monitor in
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { monitor.start() }
    }
    @ObservationIgnored
    var requestCameraAccessAndStartForTesting: (@MainActor () async throws -> Void)?
    @ObservationIgnored
    var onCameraStopForTesting: (@MainActor () -> Void)?
    @ObservationIgnored
    var showDiskSpaceLowToastForTesting: (@MainActor () -> Void)?
    @ObservationIgnored
    var showRecordingFailureForTesting: (@MainActor () -> Void)?
    @ObservationIgnored
    var additionalExcludedRecordingWindowsProvider: (@MainActor () -> [NSWindow?])?
    var escapeMonitorForTesting: RecordingEscapeMonitor { escapeMonitor }
    var discardConfirmationEscapeMonitorForTesting: RecordingEscapeMonitor { discardConfirmationEscapeMonitor }
    var recordingStartupTaskForTesting: Task<Void, Never>? {
        guard let check = lowDiskPreflightTask else { return recordingStartupTask }
        let token = recordingSessionToken
        return Task { [weak self] in
            await check.value
            guard let self, self.recordingSessionToken == token else { return }
            await self.recordingStartupTask?.value
        }
    }
    var recordingSessionTokenForTesting: UInt64 { recordingSessionToken }
    var cameraPiPWindowForTesting: CameraPiPWindow? { cameraPiPWindow }
    var keyPressOverlayWindowForTesting: KeyPressOverlayWindow? { keyPressOverlayWindow }
    var standaloneCameraOverlayTaskForTesting: Task<Void, Never>? { standaloneCameraOverlayTask }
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
    var selectedRectForTesting: CGRect { selectedRect }
    var selectedTargetForTesting: RecordingTarget? { selectedTarget }

    init(
        settings: AppSettings,
        previewStack: CaptureResultStack? = nil,
        cameraManager: CameraManager? = nil
    ) {
        self.settings = settings
        self.cameraManager = cameraManager ?? CameraManager()
        self.previewStack = previewStack ?? CaptureResultStack(settings: settings)
        self.cameraManager.deviceCatalog.prewarm()
        Task { @MainActor [weak self] in
            await self?.cameraManager.refreshDevicesAsync()
        }
        self.cameraManager.onSessionStartFailed = { [weak self] in
            guard let self else { return }
            guard self.isCameraOverlayDesired || self.cameraPiPWindow != nil else { return }
            self.dismissStandaloneCameraOverlay()
            self.reconcileSetupToolbarCameraAfterFailure()
        }
        recorder.onStreamInterrupted = { [weak self] error in
            self?.handleRecordingInterrupted(error: error)
        }
        recorder.exportDirectoryForDiskChecks = { [weak settings] in settings?.recordingExportDirectory }
        recorder.onDiskSpaceLow = { [weak self] in
            self?.handleDiskSpaceLow()
        }
        recorder.onWriterFailure = { [weak self] _ in
            self?.stopRecording()
        }
        recorder.onVideoFrameLoss = { [weak self] in
            self?.showFrameLossWarning()
        }
        recorder.onAudioIssue = { [weak self] issue in
            self?.showAudioWarning(for: issue)
        }
        recorder.onPauseChanged = { [weak self] isPaused, _ in
            guard let panel = self?.cockpitPanel,
                  panel.state.phase == (isPaused ? .active : .paused) else { return }
            panel.setPhase(isPaused ? .paused : .active)
        }
        recorder.onTrackedWindowFrameChanged = { [weak self] globalCGFrame, displayID in
            self?.handleTrackedWindowMoved(globalCGFrame: globalCGFrame, displayID: displayID)
        }
        defaultsObserver = settings.observeDefaultsChanges { [weak self] in
            self?.syncSetupToolbarWindowSourceSizeIfNeeded()
            if let panel = self?.cockpitPanel, panel.state.phase == .setup {
                panel.toolbarState.syncCodecFromSettings()
                panel.toolbarState.cancelPendingRecordingIfSettingsChanged()
            }
        }
    }

    /// Whether a camera PiP is currently live or an activation task is in flight.
    private var hasActiveOrPendingCamera: Bool {
        cameraPiPWindow != nil || standaloneCameraOverlayTask != nil
    }

    /// Whether the floating camera PiP overlay is currently shown.
    var isStandaloneCameraOverlayVisible: Bool {
        cameraPiPWindow?.isVisible == true
    }

    /// Toggles the floating camera PiP overlay on/off from the menu bar.
    func toggleStandaloneCameraOverlay() {
        if standaloneCameraOverlayTask != nil || isStandaloneCameraOverlayVisible {
            dismissStandaloneCameraOverlay()
            if let panel = cockpitPanel, panel.state.phase == .setup || panel.state.phase == .preflighting {
                panel.syncCameraSelection(enabled: false, deviceID: nil, source: .userAction)
            }
            syncSetupToolbarWindowSourceSizeIfNeeded()
            return
        }

        if let pip = cameraPiPWindow {
            isCameraOverlayDesired = true
            advanceCameraOverlaySessionToken()
            pip.show()
            syncActiveWindowRecordingOverlaysIfNeeded()
            return
        }

        if let cockpitPanel, cockpitPanel.state.phase == .setup {
            cockpitPanel.setCameraSelection(enabled: true, deviceID: nil)
            return
        }

        _ = startCameraActivation(deviceID: nil, stopExistingSession: false)
    }

    @discardableResult
    private func startCameraActivation(
        deviceID: String?,
        stopExistingSession: Bool
    ) -> (token: UInt64, task: Task<Void, Never>) {
        standaloneCameraOverlayTask?.cancel()
        standaloneCameraOverlayTask = nil
        isCameraOverlayDesired = true
        let token = advanceCameraOverlaySessionToken()
        if stopExistingSession {
            stopCameraSession()
        }
        if let deviceID {
            cameraManager.selectForActivation(deviceID: deviceID)
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.cameraOverlaySessionToken == token {
                    self.standaloneCameraOverlayTask = nil
                }
            }
            do {
                if deviceID == nil {
                    await self.cameraManager.refreshDevicesAsync(force: true)
                    if self.abortStaleCameraActivation(token: token) { return }
                    if let resolvedID = self.cameraManager.selectedDeviceID {
                        self.cameraManager.selectForActivation(deviceID: resolvedID)
                    }
                }
                if let startOverride = self.requestCameraAccessAndStartForTesting {
                    try await startOverride()
                    if self.abortStaleCameraActivation(token: token, mayHaveStartedSession: true) { return }
                } else {
                    try await self.cameraManager.requestAccess()
                    if self.abortStaleCameraActivation(token: token) { return }
                    try self.cameraManager.start()
                    guard self.cameraManager.isRunning else {
                        self.dismissStandaloneCameraOverlay()
                        self.reconcileSetupToolbarCameraAfterFailure()
                        return
                    }
                }
                let hasActiveRecordingFlow = self.selectedTarget != nil
                    && (self.isRecording || self.isStartingRecording || self.countdownWindow != nil || self.cockpitPanel != nil)
                self.showCameraPiP(standalone: !hasActiveRecordingFlow)
                self.reconcileSetupToolbarCameraAfterLiveShow()
            } catch {
                if self.abortStaleCameraActivation(token: token) { return }
                self.dismissStandaloneCameraOverlay()
                self.reconcileSetupToolbarCameraAfterFailure()
                if error is CameraError {
                    self.showCameraPermissionDeniedAlert()
                }
            }
        }
        standaloneCameraOverlayTask = task
        return (token, task)
    }

    /// Returns `true` when the camera activation for `token` was cancelled or superseded,
    /// performing teardown before the caller exits.
    private func abortStaleCameraActivation(
        token: UInt64,
        mayHaveStartedSession: Bool = false
    ) -> Bool {
        guard cameraOverlaySessionToken != token || Task.isCancelled else {
            return false
        }
        if cameraOverlaySessionToken == token {
            dismissStandaloneCameraOverlay()
            reconcileSetupToolbarCameraAfterFailure()
        } else if mayHaveStartedSession && !isCameraOverlayDesired {
            stopCameraSession()
        }
        return true
    }

    private func reconcileSetupToolbarCameraAfterLiveShow() {
        if let panel = cockpitPanel, panel.state.phase == .setup {
            panel.syncCameraSelection(
                enabled: true,
                deviceID: cameraManager.selectedDeviceID,
                source: .sessionState(cameraManager.activationConnection)
            )
        }
        syncSetupToolbarWindowSourceSizeIfNeeded()
    }

    private func reconcileSetupToolbarCameraAfterFailure() {
        if let panel = cockpitPanel, panel.state.phase == .setup {
            panel.syncCameraSelection(enabled: false, deviceID: nil, source: .sessionState(nil))
        }
        syncSetupToolbarWindowSourceSizeIfNeeded()
    }

    @discardableResult
    private func advanceCameraOverlaySessionToken() -> UInt64 {
        cameraOverlaySessionToken &+= 1
        return cameraOverlaySessionToken
    }

    private func stopCameraSession() {
        cameraManager.stop()
        onCameraStopForTesting?()
    }

    private func dismissStandaloneCameraOverlay() {
        isCameraOverlayDesired = false
        advanceCameraOverlaySessionToken()
        standaloneCameraOverlayTask?.cancel()
        standaloneCameraOverlayTask = nil
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        stopCameraSession()
        syncActiveWindowRecordingOverlaysIfNeeded()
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
                return self.recorder.state == .idle && !self.isStartingRecording && self.countdownWindow == nil
            },
            onPreempt: { [weak self] in
                self?.preemptPendingRecordingFlow()
            }
        ) else {
            return false
        }
        arbiterHandle = handle
        previewStack.historyPanel?.close()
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
        dismissToolbarUI(.reselect)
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
        }
    }

    private func selectFullScreenForRecording() {
        guard let screen = CaptureOverlayWindow.screenUnderPointer else {
            dismissToolbarUI()
            selectedTarget = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }

        dismissOverlay()
        dismissToolbarUI(.reselect)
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
        selectedWindowFullSize = nil

        showToolbar(selectionViewRect: rect, screen: screen, selectionMode: selectionMode)
    }

    private func resolvedWindowToolbarSourceSize(cameraEnabled: Bool) -> CGSize? {
        guard let fullSize = selectedWindowFullSize else { return nil }
        let usesOverlayCrop = cameraEnabled
            || settings.highlightClicks
            || settings.showKeyPressesWhileRecording
        return usesOverlayCrop ? selectedRect.size : fullSize
    }

    private func syncSetupToolbarWindowSourceSizeIfNeeded() {
        guard let panel = cockpitPanel,
              panel.state.phase == .setup,
              case .window = selectedTarget,
              let size = resolvedWindowToolbarSourceSize(cameraEnabled: hasActiveOrPendingCamera) else {
            return
        }
        let scale = selectedScreen?.backingScaleFactor ?? panel.toolbarState.displayScale
        var changed = false
        if panel.toolbarState.sourceSize != size {
            panel.toolbarState.sourceSize = size
            changed = true
        }
        if panel.toolbarState.displayScale != scale {
            panel.toolbarState.displayScale = scale
            changed = true
        }
        if changed {
            panel.resizeToFitContent(recenterTop: false)
        }
    }

    private func handleWindowSelected(_ window: WindowInfo) {
        guard let screen = screenWithLargestIntersection(forGlobalTopLeftRect: window.frame) else {
            dismissToolbarUI()
            selectedTarget = nil
            selectedWindowFullSize = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }
        // Place the controls on the visible portion. When live overlays are enabled,
        // ScreenCaptureKit captures the visible display crop; otherwise it captures the full window.
        let visible = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame, displayBounds: CGDisplayBounds(screen.displayID)
        )
        guard !visible.isNull, !visible.isEmpty else {
            dismissToolbarUI()
            selectedTarget = nil
            selectedWindowFullSize = nil
            releaseRecordingPreFlightArbiterSlot()
            return
        }
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        selectedRect = visible
        selectedTarget = .window(windowID: window.id)
        selectedWindowFullSize = window.frame.size
        var viewRect = visible
        viewRect.origin.y = screen.frame.height - visible.maxY
        let toolbarSourceSize = resolvedWindowToolbarSourceSize(cameraEnabled: hasActiveOrPendingCamera)
        showToolbar(selectionViewRect: viewRect, screen: screen, windowSize: toolbarSourceSize, selectionMode: .window)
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
        selectionMode: RecordingSelectionMode = .area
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
        showInteractiveSelectionBorder(globalSelectionRect: globalSelectionRect, screen: screen)

        if let pip = cameraPiPWindow {
            pip.updateRecordingFrame(
                globalSelectionRect,
                reposition: pip.needsReposition(for: globalSelectionRect, visibleFrame: screen.visibleFrame)
            )
        }
        let hasActiveOrPendingCamera = self.hasActiveOrPendingCamera
        let resolvedInitialCameraID = hasActiveOrPendingCamera ? cameraManager.selectedDeviceID : nil
        let initialDraft = pendingToolbarDraft
        pendingToolbarDraft = nil

        cockpitPanel?.close()
        cockpitSessionToken &+= 1
        let panelToken = cockpitSessionToken
        let panel = RecordingCockpitPanel(
            phase: .setup,
            selectionMode: selectionMode,
            canUseLastArea: canUseLastRecordingArea,
            selectionRect: globalSelectionRect,
            windowSize: windowSize,
            screen: screen,
            settings: settings,
            recorder: recorder,
            initialCameraEnabled: hasActiveOrPendingCamera,
            initialCameraDeviceID: resolvedInitialCameraID,
            initialCameraConnection: cameraManager.activationConnection,
            teleprompterEnabled: teleprompterWindow != nil,
            initialDraft: initialDraft,
            deviceCatalog: cameraManager.deviceCatalog,
            onSelectMode: { [weak self] mode in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.handleCockpitModeSelected(mode)
            },
            onRecord: { [weak self] request in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.handleToolbarRecord(request)
            },
            onCameraToggled: { [weak self] enabled, deviceID in
                guard let self, self.cockpitSessionToken == panelToken else { return false }
                return await self.handleCameraToggled(enabled: enabled, deviceID: deviceID)
            },
            onChangeArea: { [weak self] in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.enterAreaReselection()
            },
            onCancel: { [weak self] in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.cancelPendingRecordingFlow()
            },
            onCameraSettingsChanged: { [weak self] in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.cameraPiPWindow?.applySettings()
            },
            onToggleTeleprompter: { [weak self] in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.toggleTeleprompter()
            },
            onStop: { [weak self] in self?.stopRecording() },
            onPause: { [weak self] in self?.pauseRecording() },
            onResume: { [weak self] in self?.resumeRecording() },
            onRestart: { [weak self] in self?.confirmDiscard(.restart) },
            onDelete: { [weak self] in self?.confirmDiscard(.delete) }
        )
        panel.onFrameDidChange = { [weak self, weak panel] frame in
            guard let self, let panel else { return }
            self.teleprompterWindow?.syncToCockpitFrame(frame)
            if panel.state.phase == .setup,
               let activeScreen = self.selectedScreen,
               let rect = self.appKitRecordingFrame() {
                self.updateSelectionDimensionBadge(globalSelectionRect: rect, screen: activeScreen)
            }
        }
        cockpitPanel = panel
        panel.show()
        updateSelectionDimensionBadge(globalSelectionRect: globalSelectionRect, screen: screen)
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
            border.onSelectionRectChanged = { [weak self, weak border] updatedGlobalRect in
                guard let self, let border, self.selectionBorderWindow === border else { return }
                self.handleInteractiveSelectionBorderChanged(updatedGlobalRect, on: screen, persistLastArea: false)
            }
            border.onSelectionRectChangeEnded = { [weak self, weak border] finalGlobalRect in
                guard let self, let border, self.selectionBorderWindow === border else { return }
                self.handleInteractiveSelectionBorderChanged(finalGlobalRect, on: screen, persistLastArea: true)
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
        dismissToolbarUI(.reselect)
        handleRecordingModeRequest(mode)
    }

    func handleInteractiveSelectionBorderChanged(
        _ globalRect: CGRect,
        on screen: NSScreen,
        persistLastArea: Bool
    ) {
        guard !isStartingRecording, cockpitPanel?.state.phase == .setup else { return }
        let viewRect = CGRect(
            x: globalRect.origin.x - screen.frame.origin.x,
            y: globalRect.origin.y - screen.frame.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
        let updatedRect = CGRect(
            x: viewRect.origin.x,
            y: screen.frame.height - viewRect.maxY,
            width: viewRect.width,
            height: viewRect.height
        )
        let updatedTarget = RecordingTarget.displayArea(displayID: screen.displayID, rect: updatedRect)
        if updatedTarget != selectedTarget {
            cockpitPanel?.toolbarState.cancelPendingRecording()
        }
        selectedRect = updatedRect
        selectedTarget = updatedTarget
        cockpitPanel?.updateSelectionRect(globalRect, screen: screen)
        updateSelectionDimensionBadge(globalSelectionRect: globalRect, screen: screen)
        let shouldRepositionPiP = persistLastArea
            && cameraPiPWindow?.needsReposition(for: globalRect, visibleFrame: screen.visibleFrame) == true
        cameraPiPWindow?.updateRecordingFrame(globalRect, reposition: shouldRepositionPiP)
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

    // The event tap must return before changing windows. A queued preflight result
    // or final countdown tick must not replace the monitor before it can dismiss them.
    private func acceptRecordingEscape() {
        cockpitPanel?.toolbarState.cancelPendingRecording()
        guard isStartingRecording || countdownWindow != nil else { return }
        cancelledPreflightToken = recordingSessionToken
        recordingStartupTask?.cancel()
    }

    private func canResumePreflight(_ token: UInt64) -> Bool {
        recordingSessionToken == token && cancelledPreflightToken != token
            && !escapeMonitor.routePendingGlobalEscapes()
    }

    private func cancelPendingRecordingFlow(allowSoftExit: Bool = true) {
        cockpitPanel?.toolbarState.cancelPendingRecording()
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

        if recorder.state == .preparing {
            // Keep the session reserved until ScreenRecorder has unwound its stream and writer.
            recordingStartupTask?.cancel()
            cancelCockpitSheet()
            return
        }
        guard recorder.state == .idle else { return }

        recordingSessionToken &+= 1
        lowDiskPreflightTask?.cancel()
        lowDiskPreflightTask = nil
        cancelCockpitSheet()
        isStartingRecording = false
        launchedFromSetupCockpit = false

        cancelPendingRecordingFlowWorkItem()
        cancelPendingSelectionTasks()
        dismissOverlay()
        recordingStartupTask?.cancel()
        recordingStartupTask = nil
        stopClickHighlight()
        stopKeyPressOverlay()
        borderWindow?.hide()
        borderWindow = nil
        countdownWindow?.cancel()
        countdownWindow = nil
        restorePreviousRecording()
        desktopIconsCover?.setHiddenForRecording(false)
        dismissToolbarUI()
        selectedTarget = nil
        releaseRecordingPreFlightArbiterSlot()
    }

    private func enterAreaReselection() {
        dismissToolbarUI(.reselect)
        showAreaSelectionOverlay()
    }

    func handleCameraToggled(enabled: Bool, deviceID: String?) async -> Bool {
        if enabled {
            let (token, task) = startCameraActivation(deviceID: deviceID, stopExistingSession: true)
            await task.value
            return cameraOverlaySessionToken == token && cameraPiPWindow != nil
        } else {
            dismissStandaloneCameraOverlay()
            syncSetupToolbarWindowSourceSizeIfNeeded()
            return true
        }
    }

    private func handleToolbarRecord(_ request: RecordingRequest) {
        guard !escapeMonitor.routePendingGlobalEscapes() else { return }
        if !request.cameraEnabled {
            dismissStandaloneCameraOverlay()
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

    @discardableResult
    private func cancelCockpitSheet() -> Bool {
        guard let panel = cockpitPanel, let sheet = panel.attachedSheet else { return false }
        panel.endSheet(sheet, returnCode: .cancel)
        return true
    }

    private func closeCockpit() {
        cancelCockpitSheet()
        cockpitSessionToken &+= 1
        cockpitPanel?.close()
        cockpitPanel = nil
    }

    private enum ToolbarDismissal { case exit, reselect, restart }

    private func dismissToolbarUI(_ reason: ToolbarDismissal = .exit) {
        // A mode change may pass through several selectors before the next toolbar exists.
        if reason == .reselect, let panel = cockpitPanel {
            pendingToolbarDraft = panel.toolbarState.draftSnapshot()
        }
        cancelPendingSelectionTasks()
        closeCockpit()
        if reason != .reselect { pendingToolbarDraft = nil }
        closeSelectionBorderWindow()
        if reason != .reselect { dismissStandaloneCameraOverlay() }
        if reason == .exit { closeTeleprompter() }
        removeEscapeMonitors()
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
        cockpitSessionToken &+= 1
        let panelToken = cockpitSessionToken
        let panel = RecordingCockpitPanel(
            phase: phase,
            selectionMode: .area,
            canUseLastArea: canUseLastRecordingArea,
            selectionRect: appKitRecordingFrame() ?? .zero,
            screen: screen,
            settings: settings,
            recorder: recorder,
            initialCameraEnabled: request.cameraEnabled,
            initialCameraDeviceID: request.cameraDeviceID,
            initialCameraConnection: cameraManager.activationConnection,
            teleprompterEnabled: teleprompterWindow != nil,
            deviceCatalog: cameraManager.deviceCatalog,
            onCancel: { [weak self] in
                guard let self, self.cockpitSessionToken == panelToken else { return }
                self.cancelPendingRecordingFlow()
            },
            onStop: { [weak self] in self?.stopRecording() },
            onPause: { [weak self] in self?.pauseRecording() },
            onResume: { [weak self] in self?.resumeRecording() },
            onRestart: { [weak self] in self?.confirmDiscard(.restart) },
            onDelete: { [weak self] in self?.confirmDiscard(.delete) }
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
        let cameraSession = cameraOverlaySessionToken
        launchedFromSetupCockpit = fromSetupCockpit && cockpitPanel != nil
        isStartingRecording = true

        // Enter `.preflighting`: cockpit drops key status, disables action buttons,
        // and stays ordered-in (`windowNumber > 0`, `sharingType = .none`).
        let panel = ensureCockpitPanelForRecording(phase: .preflighting, request: request)

        if let frame = appKitRecordingFrame(), let border = selectionBorderWindow {
            border.onSelectionRectChanged = nil
            border.onSelectionRectChangeEnded = nil
            border.apply(.livePassive(selectionRect: frame))
        }
        let options = RecordingCaptureOptions(settings)
        var config = RecordingConfig(
            target: selectedTarget ?? .displayArea(displayID: selectedDisplayID, rect: selectedRect),
            profile: request.profile, captureSystemAudio: request.systemAudioEnabled,
            captureMicrophone: request.micEnabled, showCursor: options.showCursor, codec: request.codec
        )
        config.exportDirectoryURL = options.exportDirectory
        if config.captureMicrophone {
            config.microphoneDeviceID = request.microphoneDeviceID
        }
        let preparation = RecordingPreparation(
            sessionToken: sessionToken, request: request, config: config, displayID: selectedDisplayID,
            restoredCamera: restoredCameraPiPState, cameraSession: cameraSession, options: options
        )
        if let syncConfirm = preflightLowDiskConfirmationForTesting {
            guard syncConfirm() else {
                handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                return
            }
        } else if settings.warnAboutLowDiskSpace || preflightLowDiskConfirmationAsyncForTesting != nil {
            let confirm = preflightLowDiskConfirmationAsyncForTesting
            let provider = preflightAvailableBytes
            installEscapeMonitors()
            lowDiskPreflightTask = Task { @MainActor [weak self, weak panel] in
                let confirmed: Bool
                let available: Int64?
                if let confirm {
                    confirmed = await confirm()
                    available = nil
                } else {
                    confirmed = true
                    available = await DiskSpace.availableBytesForRecording(
                        exportingTo: preparation.config.exportDirectoryURL, availableBytes: provider
                    )
                }
                guard let self, !Task.isCancelled, self.canResumePreflight(sessionToken) else { return }
                self.lowDiskPreflightTask = nil
                self.removeEscapeMonitors()
                guard confirmed else {
                    self.handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                    return
                }
                if let available, available < DiskSpace.recommendedToStartRecording {
                    guard let panel, self.cockpitPanel === panel else {
                        self.handlePreflightCancelledOrFailed(sessionToken: sessionToken)
                        return
                    }
                    self.presentNonModalLowDiskConfirmation(
                        on: panel,
                        availableBytes: available,
                        preparation: preparation
                    )
                    return
                }
                self.continueRecordingAfterLowDiskPreflight(preparation)
            }
            return
        }

        continueRecordingAfterLowDiskPreflight(preparation)
    }

    private func presentNonModalLowDiskConfirmation(
        on panel: RecordingCockpitPanel,
        availableBytes: Int64,
        preparation: RecordingPreparation
    ) {
        let sessionToken = preparation.sessionToken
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
                    self.continueRecordingAfterLowDiskPreflight(preparation)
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
            dismissToolbarUI(pendingRestart == nil ? .exit : .restart)
            selectedTarget = nil
            restorePreviousRecording()
            releaseRecordingPreFlightArbiterSlot()
        }
    }

    private func restoreSetupCockpitAfterAbort(_ panel: RecordingCockpitPanel) {
        if case .window(let windowID) = selectedTarget,
           let liveFrame = currentWindowFrame(for: windowID),
           let screen = screenWithLargestIntersection(forGlobalTopLeftRect: liveFrame) {
            let visible = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: liveFrame,
                displayBounds: CGDisplayBounds(screen.displayID)
            )
            if !visible.isNull, !visible.isEmpty {
                selectedScreen = screen
                selectedDisplayID = screen.displayID
                selectedRect = visible
                selectedWindowFullSize = liveFrame.size
            }
        } else if let refreshedScreen = NSScreen.screens.first(where: { $0.displayID == selectedDisplayID }) {
            selectedScreen = refreshedScreen
        }
        let hasActiveOrPendingCamera = self.hasActiveOrPendingCamera
        panel.syncCameraSelection(
            enabled: hasActiveOrPendingCamera,
            deviceID: hasActiveOrPendingCamera ? cameraManager.selectedDeviceID : nil,
            source: .sessionState(cameraManager.activationConnection)
        )
        panel.setPhase(.setup)
        if let screen = selectedScreen {
            panel.updateDisplayScale(screen.backingScaleFactor, screen: screen)
        }
        syncSetupToolbarWindowSourceSizeIfNeeded()
        panel.toolbarState.syncCodecFromSettings()
        if let screen = selectedScreen, let globalFrame = appKitRecordingFrame() {
            closeSelectionBorderWindow()
            showInteractiveSelectionBorder(globalSelectionRect: globalFrame, screen: screen)
            cameraPiPWindow?.updateRecordingFrame(globalFrame, reposition: true)
        }
        _ = acquireRecordingPreFlightArbiterSlot()
        installEscapeMonitors()
    }

    private func currentWindowFrame(for windowID: CGWindowID) -> CGRect? {
        if let lookup = windowFrameLookupForTesting {
            return lookup(windowID)
        }
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? [String: Any] else {
            return nil
        }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    private func requestWithLiveCamera(_ request: RecordingRequest) -> RecordingRequest {
        var updated = request
        updated.cameraEnabled = isCameraOverlayDesired || cameraPiPWindow != nil
        updated.cameraDeviceID = updated.cameraEnabled ? (cameraManager.selectedDeviceID ?? request.cameraDeviceID) : nil
        return updated
    }

    private func continueRecordingAfterLowDiskPreflight(_ preparation: RecordingPreparation) {
        let sessionToken = preparation.sessionToken
        let options = preparation.options
        guard recordingSessionToken == sessionToken, recorder.state == .idle else {
            isStartingRecording = false
            return
        }

        let keyPressOverlayDecision = prepareKeyPressOverlayPermission(enabled: options.showKeyPresses)
        guard keyPressOverlayDecision != .cancelRecording else {
            handlePreflightCancelledOrFailed(sessionToken: sessionToken)
            return
        }
        let keyPressOverlayReady = keyPressOverlayDecision == .showOverlay

        let effectiveRequest = cameraOverlaySessionToken == preparation.cameraSession
            ? preparation.request : requestWithLiveCamera(preparation.request)
        currentRecording = (effectiveRequest, preparation.displayID)
        let cameraEnabled = effectiveRequest.cameraEnabled

        // Start camera PiP if still requested and not already running or starting from toolbar/menu preview.
        if cameraEnabled && cameraPiPWindow == nil && standaloneCameraOverlayTask == nil {
            isCameraOverlayDesired = true
            advanceCameraOverlaySessionToken()
            if requestCameraAccessAndStartForTesting != nil {
                showCameraPiP(restorationState: preparation.restoredCamera)
            } else {
                try? cameraManager.start()
                if cameraManager.isRunning {
                    showCameraPiP(restorationState: preparation.restoredCamera)
                } else {
                    dismissStandaloneCameraOverlay()
                    reconcileSetupToolbarCameraAfterFailure()
                }
            }
        }
        let cameraSession = cameraOverlaySessionToken

        if options.hideDesktopIcons {
            desktopIconsCover?.setHiddenForRecording(true)
        }

        if let screen = selectedScreen {
            showCountdownSelectionBorderIfNeeded(on: screen)
        } else {
            closeSelectionBorderWindow()
        }

        if options.showCountdown, let screen = selectedScreen {
            isStartingRecording = false
            _ = ensureCockpitPanelForRecording(phase: .countdown, request: effectiveRequest)
            installEscapeMonitors()
            let cd = CountdownWindow(selectionRect: selectedRect, screen: screen) { [weak self] in
                self?.cancelPendingRecordingFlow()
            }
            countdownWindow = cd
            cd.runCountdown { [weak self] in
                guard let self, self.canResumePreflight(sessionToken) else { return }
                self.countdownWindow = nil
                let request = self.cameraOverlaySessionToken == cameraSession
                    ? effectiveRequest : self.requestWithLiveCamera(effectiveRequest)
                self.currentRecording = (request, preparation.displayID)
                self.beginRecordingStartup(preparation, request: request, keyPressOverlayReady: keyPressOverlayReady)
            }
        } else {
            beginRecordingStartup(preparation, request: effectiveRequest, keyPressOverlayReady: keyPressOverlayReady)
        }
    }

    private enum RecordingInputError: Error { case microphoneUnavailable }

    private func validateRecordingMicrophone(_ config: RecordingConfig) async throws {
        guard config.captureMicrophone, let id = config.microphoneDeviceID else { return }
        let available = await cameraManager.deviceCatalog.isMicrophoneAvailable(id)
        try Task.checkCancellation()
        guard available else { throw RecordingInputError.microphoneUnavailable }
    }

    private func beginRecordingStartup(
        _ preparation: RecordingPreparation,
        request: RecordingRequest,
        keyPressOverlayReady: Bool
    ) {
        let sessionToken = preparation.sessionToken
        let config = preparation.config
        let options = preparation.options
        guard recordingStartupTask == nil,
              recorder.state == .idle,
              recordingSessionToken == sessionToken else {
            handlePreflightCancelledOrFailed(sessionToken: sessionToken)
            return
        }

        // Keep the preflight slot and Escape priority through stream and encoder preparation.
        isStartingRecording = true
        installEscapeMonitors()

        // Ensure cockpit panel exists, is ordered-in (`windowNumber > 0`, `sharingType = .none`),
        // non-key, and disabled BEFORE `recorder.startRecording` runs (including restart-without-setup).
        _ = ensureCockpitPanelForRecording(phase: .starting, request: request)

        recordingStartupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.recordingSessionToken == sessionToken {
                    self.isStartingRecording = false
                    self.recordingStartupTask = nil
                    if self.cockpitPanel?.state.phase != .setup {
                        self.removeEscapeMonitors()
                        self.releaseRecordingPreFlightArbiterSlot()
                    }
                    self.restorePreviousRecording()
                }
            }
            do {
                try Task.checkCancellation()
                guard self.recordingSessionToken == sessionToken, self.recorder.state == .idle else {
                    return
                }
                if options.hideDesktopIcons {
                    await self.desktopIconsCover?.setHiddenForRecordingAndWait(true)
                    if self.recordingSessionToken != sessionToken {
                        if self.recorder.state == .idle && !self.isStartingRecording && self.countdownWindow == nil {
                            self.desktopIconsCover?.setHiddenForRecording(false)
                        }
                        return
                    }
                    try Task.checkCancellation()
                }
                // Low-disk confirmation, countdown and desktop preparation may all outlive an input.
                // An absent explicit ID must fail startup, never become the system default.
                try await self.validateRecordingMicrophone(config)
                try Task.checkCancellation()
                guard self.canResumePreflight(sessionToken), self.recorder.state == .idle else {
                    if self.recordingSessionToken == sessionToken {
                        self.closeSelectionBorderWindow()
                    }
                    return
                }
                if let pip = self.cameraPiPWindow,
                   let screen = self.selectedScreen,
                   let globalFrame = self.appKitRecordingFrame() {
                    pip.updateRecordingFrame(
                        globalFrame,
                        reposition: pip.needsReposition(for: globalFrame, visibleFrame: screen.visibleFrame)
                    )
                }
                // Show the red border before starting the stream so its
                // window ID can be passed to SCContentFilter — otherwise
                // it gets composited into the first captured frames.
                // Atomically swap out the passive countdown frame in the same
                // transaction so there is zero blank flash between countdown and recording.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.showBorder()
                self.borderWindow?.displayIfNeeded()
                self.closeSelectionBorderWindow()
                CATransaction.commit()
                if keyPressOverlayReady {
                    self.prepareKeyPressOverlay()
                }
                if options.highlightClicks {
                    self.prepareClickHighlightWindow()
                }
                // Capture PiP, click highlights, and keystrokes in the screen stream. Exclude only control windows.
                let excludeIDs = Self.excludedWindowIDs(
                    for: [self.cockpitPanel, self.borderWindow, self.teleprompterWindow] + self.additionalExcludedRecordingWindows()
                )
                let includeIDs: [CGWindowID]
                if case .window = config.target {
                    includeIDs = self.overlayWindowIDs
                } else {
                    includeIDs = []
                }
                let startedCodec = try await self.startRecorder(
                    config, excludeIDs, includeIDs,
                    { [weak self] in self?.canResumePreflight(sessionToken) == true }
                ) { [weak self] warning in
                    guard let self else { return .cancel }
                    return await self.chooseEncoder(for: warning, sessionToken: sessionToken)
                }
                guard self.recordingSessionToken == sessionToken else { return }
                if self.recorder.state == .idle {
                    try Task.checkCancellation()
                    guard self.canResumePreflight(sessionToken) else { return }
                }
                if config.format == .video, startedCodec != request.codec {
                    // Keep the one-time choice for export and restart only.
                    var take = request
                    take.codec = startedCodec
                    self.currentRecording = (take, self.currentRecording?.displayID ?? self.selectedDisplayID)
                }
                if let previous = self.pendingRestart {
                    self.pendingRestart = nil
                    self.removeSourceFileIfIdentityMatches(
                        previous.result.fileURL,
                        expectedIdentity: previous.result.sourceIdentity
                    )
                    self.cleanupDeliverySessionIfIdle(for: previous.result.fileURL)
                }
                if self.recorder.state.isActive {
                    self.startKeyPressMonitoring(sessionToken: sessionToken)
                    if options.highlightClicks { self.startClickHighlight() }
                    if case .window = config.target, self.overlayWindowIDs != includeIDs {
                        self.syncActiveWindowRecordingOverlaysIfNeeded()
                    }
                } else {
                    self.stopClickHighlight()
                }
                // Unlock active controls ONLY after `startRecording` succeeds.
                self.launchedFromSetupCockpit = false
                self.cockpitPanel?.setPhase(.active)
            } catch {
                guard self.recordingSessionToken == sessionToken else { return }
                if Task.isCancelled || error is CancellationError {
                    // Preparing kept the slot until ScreenRecorder returned to idle.
                    self.cancelPendingRecordingFlow(allowSoftExit: false)
                    return
                }
                guard self.canResumePreflight(sessionToken) else { return }
                if !(error is RecordingEncoderWarning) {
                    NSLog("[Capso] Could not start recording: %@", error.localizedDescription)
                    self.showRecordingFailure()
                }
                if self.recorder.state == .idle {
                    self.stopClickHighlight()
                    self.stopKeyPressOverlay()
                    self.desktopIconsCover?.setHiddenForRecording(false)
                    self.closeSelectionBorderWindow()
                    self.borderWindow?.hide()
                    self.borderWindow = nil

                    if self.launchedFromSetupCockpit, let cockpitPanel = self.cockpitPanel {
                        self.restoreSetupCockpitAfterAbort(cockpitPanel)
                    } else {
                        self.launchedFromSetupCockpit = false
                        self.cockpitPanel?.close()
                        self.cockpitPanel = nil
                        if request.cameraEnabled {
                            self.dismissStandaloneCameraOverlay()
                        }
                    }
                }
            }
        }
    }

    func chooseEncoder(
        for warning: RecordingEncoderWarning, sessionToken: UInt64
    ) async -> RecordingEncoderWarning.Choice {
        guard canResumePreflight(sessionToken), let panel = cockpitPanel,
              panel.attachedSheet == nil, !Task.isCancelled else { return .cancel }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "This recording may drop frames")
        let size = warning.dimensions
        let format = "\(warning.codec.displayName) · \(size.w)×\(size.h) · \(warning.fps) fps"
        alert.informativeText = String(localized: "Hardware encoding is unavailable for \(format). Try a lower resolution or frame rate.")
        if warning.canUseHEVC {
            alert.addButton(withTitle: String(localized: "Use HEVC Once"))
        }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1B}"
        alert.addButton(withTitle: String(localized: "Record Anyway"))
        let microphoneID = currentRequest.flatMap { $0.micEnabled ? $0.microphoneDeviceID : nil }
        let response = await escapeMonitor.presentConfirmation(alert, for: panel, editor: teleprompterWindow)
        guard canResumePreflight(sessionToken), cockpitPanel === panel, !Task.isCancelled else { return .cancel }
        let choice: RecordingEncoderWarning.Choice
        switch (response, warning.canUseHEVC) {
        case (.alertFirstButtonReturn, true): choice = .useHEVC
        case (.alertThirdButtonReturn, true), (.alertSecondButtonReturn, false): choice = .recordAnyway
        default: return .cancel
        }
        // The encoder sheet may outlive the input validated before preparing the stream.
        if let microphoneID {
            let available = await cameraManager.deviceCatalog.isMicrophoneAvailable(microphoneID)
            guard canResumePreflight(sessionToken), cockpitPanel === panel, !Task.isCancelled else { return .cancel }
            guard available else {
                showRecordingFailure()
                return .cancel
            }
        }
        return choice
    }

    private var overlayWindowIDs: [CGWindowID] {
        Self.includedOverlayWindowIDs(for: [cameraPiPWindow, keyPressOverlayWindow, clickHighlightWindow])
    }

    /// Exclude visible controls while keeping live overlays in the screen stream, even when
    /// an auxiliary window provider supplies both.
    /// Preserves `sharingType == .none` windows (such as `RecordingCockpitPanel`, `RecordingBorderWindow`,
    /// and `TeleprompterWindow`) so ScreenCaptureKit explicitly excludes them whenever present;
    /// `ScreenRecorder.retryableExcludedWindowIDs` separately avoids retrying for windows
    /// ScreenCaptureKit omits.
    static func excludedWindowIDs(for windows: [NSWindow?]) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        var result: [CGWindowID] = []
        for window in windows {
            guard let window,
                  !(window is CameraPiPWindow || window is KeyPressOverlayWindow || window is ClickHighlightWindow),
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

    /// Collect visible shareable live-overlay windows (Camera PiP, click highlights, key HUD)
    /// that window-target recordings pass to `SCContentFilter(display:including:)`.
    static func includedOverlayWindowIDs(for windows: [NSWindow?]) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        var result: [CGWindowID] = []
        for window in windows {
            guard let window,
                  window.isVisible,
                  window.windowNumber > 0,
                  window.sharingType != .none else {
                continue
            }
            let id = CGWindowID(window.windowNumber)
            if seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    func startRecordingForTesting(_ request: RecordingRequest) {
        handleToolbarRecord(request)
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

    func selectWindowForRecordingForTesting(_ window: WindowInfo) {
        handleWindowSelected(window)
    }

    func showAreaSelectionOverlayForTesting() {
        showAreaSelectionOverlay()
    }

    // MARK: - Step 4: During Recording

    func pauseRecording() {
        guard recorder.state == .recording else { return }
        recorder.pause()
    }

    func resumeRecording() {
        guard recorder.state == .paused else { return }
        recorder.resume()
    }

    /// Calls the completion once capture stops and the selected delivery has been attempted.
    func stopRecording(diskSpaceLow: Bool = false, afterStop: (@MainActor () -> Void)? = nil) {
        if isStartingRecording, recorder.state == .idle || recorder.state == .preparing {
            cancelPendingRecordingFlow()
            return
        }
        // Freeze immutable delivery configuration synchronously BEFORE awaiting `recorder.stopRecording()`
        // so concurrent settings changes during writer finalization cannot mutate delivery.
        let frozenConfig = captureDeliveryConfiguration()
        stopActiveRecording { [self] result in
            let dropped = recorder.lastVideoWriteReport.dropped
            hideRecordingUI()
            let frameLoss = dropped > 0 ? "\(String(localized: "Video frames dropped")) · \(dropped)" : nil
            if diskSpaceLow {
                showDiskSpaceLowToast(additionalWarning: frameLoss)
            } else if let frameLoss {
                showRecordingToast(frameLoss)
            }
            let saved = await finishRecording(result, configuration: frozenConfig)
            if let saved {
                CaptureCoordinator.postNotification(title: String(localized: "Recording saved"), body: saved.path)
            }
            afterStop?()
        }
    }

    private func stopActiveRecording(_ deliver: @escaping @MainActor (RecordingResult) async -> Void) {
        Task {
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
                showRecordingFailure()
                if case RecordingError.writerFailed(_, canRecover: true) = error {
                    recoverInterruptedRecording()
                }
            }
        }
    }

    private func captureDeliveryConfiguration(
        completion: RecordingCompletion? = nil
    ) -> RecordingDeliveryConfiguration {
        let resolvedCompletion = completion ?? currentRequest?.completion ?? settings.recordingCompletion
        return RecordingDeliveryConfiguration(
            completion: resolvedCompletion,
            displayID: currentRecording?.displayID ?? selectedDisplayID,
            codec: resolvedExportCodec(),
            quality: .maximum,
            exportLocation: settings.recordingExportDirectory,
            autoCopyEnabled: settings.recordingAutoCopy
        )
    }

    /// Only direct save produces a final file here. A failed export keeps the source available for retry.
    func finishRecording(
        _ result: RecordingResult,
        completion: RecordingCompletion
    ) async -> URL? {
        let frozenConfig = captureDeliveryConfiguration(completion: completion)
        return await finishRecording(result, configuration: frozenConfig)
    }

    private func finishRecording(
        _ result: RecordingResult,
        configuration: RecordingDeliveryConfiguration
    ) async -> URL? {
        let session = recordingSessionToken
        let url = result.fileURL
        let format = result.format
        guard let sourceIdentity = result.sourceIdentity, DeliveryFileIdentity.of(url) == sourceIdentity else {
            showRecordingFailure()
            return nil
        }
        expectedSourceIdentities[url] = sourceIdentity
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

        startAutomaticClipboardCopyIfNeeded(url: url, format: format, configuration: configuration, session: session)
        var saveFailure: String?
        if configuration.completion == .save {
            do {
                // The selected destination can change between preflight and stop.
                if let capacity = await DiskSpace.availableBytesForExport(
                    at: configuration.exportLocation, availableBytes: preflightAvailableBytes
                ), capacity <= 0 {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                guard DeliveryFileIdentity.of(url) == sourceIdentity else {
                    showRecordingFailure(session: session)
                    return nil
                }
                let saved = try await exportRecording(
                    url,
                    format: format,
                    codec: configuration.codec,
                    quality: configuration.quality,
                    exportLocationOverride: configuration.exportLocation,
                    expectedSourceIdentity: sourceIdentity
                )
                leavePendingPresentation()
                cleanupDeliverySessionIfIdle(for: url)
                return saved
            } catch {
                saveFailure = error.localizedDescription
            }
        }
        let take = RecordedTake(
            result: result,
            codec: configuration.codec,
            displayID: configuration.displayID
        )
        await showRecordingPreview(take, saveFailure: saveFailure, session: session)
        return nil
    }

    private func handleRecordingInterrupted(error: Error) {
        NSLog("[Capso] Recording stream stopped unexpectedly: %@", String(describing: error))
        stopRecording()
    }

    private func showAudioWarning(for issue: AudioIssue) {
        let message: String
        switch issue {
        case .microphoneSilent:
            guard settings.warnAboutMutedMicrophone else { return }
            message = String(localized: "Microphone input silent")
        case .microphoneStopped:
            message = String(localized: "Microphone disconnected")
        case .systemAudioStopped:
            message = String(localized: "System audio stopped")
        }

        showRecordingWarning(message)
    }

    private func showFrameLossWarning() {
        guard let cockpitPanel, frameLossWarning != .ignored else { return }
        // The writer reports once. Keep the warning pending if audio takes its place.
        frameLossWarning = .pending
        guard cockpitPanel.state.activeWarning == nil else { return }
        showRecordingWarning(String(localized: "Video frames dropped"), isFrameLoss: true)
    }

    private func showRecordingWarning(_ message: String, isFrameLoss: Bool = false) {
        guard let cockpitPanel else { return }
        let session = recordingSessionToken
        var warningID: UUID?
        let respond: (Bool) -> Void = { [weak self] stop in
            guard let self, self.recordingSessionToken == session, let warningID,
                  self.cockpitPanel?.state.activeWarning?.id == warningID else { return }
            self.dismissRecordingWarning()
            if stop {
                self.stopRecording()
            } else if isFrameLoss {
                self.frameLossWarning = .ignored
            } else if self.frameLossWarning == .pending {
                self.showFrameLossWarning()
            }
        }
        let actions: [RecordingCockpitWarningAction] = [
            .init(title: String(localized: "Ignore"), isProminent: false) { respond(false) },
            .init(title: String(localized: "Stop"), isProminent: true) { respond(true) },
        ]
        cockpitPanel.showWarning(message: message, actions: actions)
        warningID = cockpitPanel.state.activeWarning?.id
    }

    func showAudioWarningForTesting(_ issue: AudioIssue) {
        showAudioWarning(for: issue)
    }

    private func dismissRecordingWarning() {
        cockpitPanel?.dismissWarning()
    }

    private func handleDiskSpaceLow() {
        stopRecording(diskSpaceLow: true)
    }

    @discardableResult
    func showDiskSpaceLowToast(additionalWarning: String? = nil) -> ToastWindow? {
        if let showDiskSpaceLowToastForTesting {
            showDiskSpaceLowToastForTesting()
            return nil
        }
        let reason = String(localized: "Recording stopped because your disk is almost full")
        return showRecordingToast([reason, additionalWarning].compactMap { $0 }.joined(separator: "\n"))
    }

    private func showRecordingFailure(session: UInt64? = nil) {
        if let showRecordingFailureForTesting { return showRecordingFailureForTesting() }
        showRecordingToast(String(localized: "Recording failed"), session: session)
    }

    @discardableResult
    private func showRecordingToast(
        _ title: String, detail: String? = nil, session: UInt64? = nil
    ) -> ToastWindow {
        let presenter = ToastPresenter.shared
        var message = detail.map { title + " — " + $0 } ?? title
        // Compare with the visible warning. Opening setup alone also advances the session.
        if let session, let active = presenter.activeToast, active === recordingWarningToast {
            if session < recordingWarningSession {
                presenter.announceAccessibility(message)
                return active
            }
            if session == recordingWarningSession {
                message = active.toastMessage + "\n" + title
            }
        }
        let toast = presenter.show(
            message: message,
            icon: "exclamationmark.triangle.fill",
            iconColor: .recoveryWarning,
            screen: selectedScreen,
            surface: .darkHUD,
            autoDismissAfter: 4.0
        )
        recordingWarningToast = toast
        recordingWarningSession = session ?? recordingSessionToken
        return toast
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
                let url = result.fileURL
                hideRecordingUI()
                removeSourceFileIfIdentityMatches(url, expectedIdentity: result.sourceIdentity)
                cleanupDeliverySessionIfIdle(for: url)
            case .restart:
                restartAfterStop(result, request: request)
            }
        }
    }

    func restartAfterStop(
        _ result: RecordingResult,
        request: RecordingRequest
    ) {
        let restartRequest = requestWithLiveCamera(request)
        let camera = restartRequest.cameraEnabled ? cameraPiPWindow?.restartRestorationState : nil
        let url = result.fileURL
        guard let sourceIdentity = result.sourceIdentity, DeliveryFileIdentity.of(url) == sourceIdentity else {
            hideRecordingUI()
            showRecordingFailure()
            return
        }
        expectedSourceIdentities[url] = sourceIdentity
        pendingRestart = RecordedTake(
            result: result,
            codec: restartRequest.codec,
            displayID: currentRecording?.displayID ?? selectedDisplayID
        )
        guard acquireRecordingPreFlightArbiterSlot() else {
            hideRecordingUI()
            restorePreviousRecording()
            return
        }
        teleprompterWindow?.state.resetScroll()
        hideRecordingUI(keepTeleprompter: true)
        startRecording(restartRequest, restoredCameraPiPState: camera, fromSetupCockpit: false)
    }

    /// A cancelled countdown or failed startup must not destroy the last take.
    /// Return it to the user without triggering automatic clipboard copy.
    private func restorePreviousRecording() {
        guard let previous = pendingRestart else { return }
        pendingRestart = nil
        Task { await showRecordingPreview(previous) }
    }

    func resolvedExportCodec(override codec: VideoCodec? = nil) -> VideoCodec {
        codec ?? currentRequest?.codec ?? settings.recordingVideoCodec
    }

    @discardableResult
    private func removeSourceFileIfIdentityMatches(
        _ url: URL,
        expectedIdentity: DeliveryFileIdentity?
    ) -> Bool {
        guard let expectedIdentity,
              DeliveryFileIdentity.of(url) == expectedIdentity else {
            if FileManager.default.fileExists(atPath: url.path) {
                NSLog(
                    "[Capso] Skipping temp recording deletion at %@ due to file identity mismatch",
                    url.path
                )
            }
            return false
        }
        return unlink(url.path) == 0
    }

    private func deliverySession(for sourceURL: URL) -> RecordingDeliverySession {
        if let existing = deliverySessions[sourceURL] {
            return existing
        }
        let session = RecordingDeliverySession(
            sourceURL: sourceURL,
            sourceIdentity: expectedSourceIdentities[sourceURL],
            exporter: exportRecordingArtifact,
            fileCopier: cloneOrCopyArtifact
        )
        deliverySessions[sourceURL] = session
        return session
    }

    private func cleanupDeliverySessionIfIdle(for sourceURL: URL) {
        guard automaticClipboardCopyTasks[sourceURL] == nil,
              (activeExportCounts[sourceURL] ?? 0) == 0,
              !pendingPresentationURLs.contains(sourceURL),
              pendingRestart?.result.fileURL != sourceURL else {
            return
        }
        let hasPreview = previewSessions.contains { $0.sourceURL == sourceURL }
        guard !hasPreview else { return }

        deliverySessions.removeValue(forKey: sourceURL)?.invalidate()
        expectedSourceIdentities[sourceURL] = nil
        if !FileManager.default.fileExists(atPath: sourceURL.path) {
            cachedClipboardCopies[sourceURL] = nil
        }
    }

    private func exportRecording(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        codec: VideoCodec? = nil,
        quality: ExportQuality = .maximum,
        exportLocationOverride: URL? = nil,
        destinationOverride: URL? = nil,
        expectedSourceIdentity: DeliveryFileIdentity? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let destURL = destinationOverride ?? FileNaming.generateFileURL(
            in: exportLocationOverride ?? settings.recordingExportDirectory, type: .recording, format: format.fileFormat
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
            let exportedSourceIdentity = try await session.materializeSharedArtifact(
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
                    if destinationOverride != nil {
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
            guard let publishedIdentity = DeliveryFileIdentity.of(result),
                  publishedIdentity.fileSize > 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            decrementActiveExport()
            try await waitForBackgroundSourceCopiesThenDeleteSource(
                tempURL,
                expectedSourceIdentity: expectedSourceIdentity,
                exportedSourceIdentity: exportedSourceIdentity,
                publishedDestination: (url: result, expectedIdentity: publishedIdentity)
            )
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

    @discardableResult
    func recoverInterruptedRecording(
        defaults: UserDefaults = .standard,
        removeStaleRecordings: @escaping @Sendable () -> Void = ScreenRecorder.removeStaleRecordings
    ) -> Task<Void, Never>? {
        // A rejected recovery path might now hold a different, older movie.
        // Only prune on launches with no recovery marker.
        guard let interrupted = InterruptedRecording.take(defaults: defaults, whenUnmarked: {
            DispatchQueue.global(qos: .utility).async(execute: removeStaleRecordings)
        }) else { return nil }
        let url = interrupted.videoURL
        let initialIdentity = interrupted.sourceIdentity
        let displayID = selectedDisplayID
        let fallbackCodec = settings.recordingVideoCodec
        return Task {
            guard DeliveryFileIdentity.of(url) == initialIdentity else { return }
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration).seconds,
                  duration.isFinite, duration > 0 else { return }
            // A one-time encoder choice survives a crash in the recording itself.
            var codec = fallbackCodec
            if interrupted.format == .video,
               let track = try? await asset.loadTracks(withMediaType: .video).first,
               let description = try? await track.load(.formatDescriptions).first {
                switch CMFormatDescriptionGetMediaSubType(description) {
                case kCMVideoCodecType_H264: codec = .h264
                case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: codec = .hevc
                default: break
                }
            }
            let result = RecordingResult(
                fileURL: url, duration: duration, format: interrupted.format,
                size: interrupted.recordingAreaSize ?? .zero
            )
            guard result.sourceIdentity == initialIdentity else { return }
            await showRecordingPreview(RecordedTake(result: result, codec: codec, displayID: displayID))
        }
    }

    private func showRecordingCopyFailure(
        for sourceURL: URL,
        format: RecordingKit.RecordingFormat,
        session: UInt64
    ) {
        let kind = format == .gif ? String(localized: "GIF") : String(localized: "video")
        let reason = String(localized: "Copying the \(kind) to the clipboard failed. Try saving or exporting it again.")
        if let preview = previewSessions.first(where: { $0.sourceURL == sourceURL })?.window,
           !preview.state.delivery.isBusy,
           preview.state.delivery.failed == nil {
            _ = preview.state.delivery.begin(.copy)
            preview.state.delivery.fail(reason)
            return
        }
        showRecordingToast(String(localized: "Couldn't copy recording"), detail: reason, session: session)
    }

    private func showRecordingPreview(
        _ take: RecordedTake, saveFailure: String? = nil, session: UInt64? = nil
    ) async {
        let session = session ?? recordingSessionToken
        let result = take.result
        let codec = take.codec
        let tempURL = result.fileURL
        let format = result.format
        guard let takeSourceIdentity = result.sourceIdentity,
              DeliveryFileIdentity.of(tempURL) == takeSourceIdentity else {
            cleanupDeliverySessionIfIdle(for: tempURL)
            showRecordingFailure(session: session)
            return
        }
        expectedSourceIdentities[tempURL] = takeSourceIdentity
        let thumbnail = await RecordingThumbnail.extractThumbnail(from: tempURL)
        guard DeliveryFileIdentity.of(tempURL) == takeSourceIdentity else {
            cleanupDeliverySessionIfIdle(for: tempURL)
            showRecordingFailure(session: session)
            return
        }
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
            duration: RecordingThumbnail.formattedDuration(result.duration),
            fileSize: RecordingThumbnail.formattedFileSize(RecordingThumbnail.fileSize(at: tempURL)),
            state: state,
            settings: settings,
            screen: previewStack.targetScreen(for: take.displayID)
        )

        var didClose = false

        let deliver: (CaptureDelivery.Action, URL?) -> Void = { [weak self, weak window] action, destination in
            guard let self, let window, !didClose, !window.isClosing,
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
                    // stays available until Save or an explicit Discard.
                    state.delivery.finish()
                    return
                case .save:
                    do {
                        _ = try await self.exportRecording(
                            tempURL,
                            format: format,
                            codec: codec,
                            destinationOverride: destination,
                            expectedSourceIdentity: takeSourceIdentity,
                            progress: progress
                        )
                    } catch {
                        state.delivery.fail(error.localizedDescription, destination: destination)
                        return
                    }
                }
                didClose = true
                state.delivery.finish()
                self.removeRecordingPreview(window)
                window.close()
            }
        }
        window.onCopy = { deliver(.copy, nil) }
        window.onSave = { deliver(.save, nil) }
        window.onSaveAs = { [weak self] in
            guard let self, !didClose, !state.isSaving, !SavePanelPresentation.isPresenting else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [format.fileFormat.contentType]
            panel.nameFieldStringValue = "Recording.\(format.fileFormat.rawValue)"
            panel.canCreateDirectories = true
            self.previewSavePresentation.present(panel, retrying: state.delivery.failure?.destination) { url in
                if let url { deliver(.save, url) }
            }
        }
        window.onDiscard = { [weak self, weak window] in
            guard !didClose, !state.isSaving, state.isConfirmingDiscard else { return }
            didClose = true
            state.stopPlayback()
            if let window {
                self?.removeRecordingPreview(window)
                window.close()
            }
            let task = Task<Void, Never> { [weak self] in
                _ = try? await self?.waitForBackgroundSourceCopiesThenDeleteSource(
                    tempURL,
                    expectedSourceIdentity: takeSourceIdentity
                )
            }
            self?.lastDiscardCleanupTaskForTesting = task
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
        configuration: RecordingDeliveryConfiguration,
        session: UInt64
    ) {
        guard configuration.autoCopyEnabled, let sourceIdentity = expectedSourceIdentities[url] else { return }
        let copyTask = Task(priority: .utility) { [weak self] () -> Bool in
            guard let self else { return false }
            var copied = false
            defer {
                if !copied, self.expectedSourceIdentities[url] == sourceIdentity,
                   DeliveryFileIdentity.of(url) == sourceIdentity {
                    self.showRecordingCopyFailure(for: url, format: format, session: session)
                }
                self.automaticClipboardCopyTasks[url] = nil
                self.cleanupDeliverySessionIfIdle(for: url)
            }
            guard DeliveryFileIdentity.of(url) == sourceIdentity else { return false }
            copied = await self.copyRecordingToClipboard(
                url,
                format: format,
                codec: configuration.codec,
                quality: configuration.quality,
                reuseExisting: false
            )
            return copied
        }
        automaticClipboardCopyTasks[url] = copyTask
    }

    private func exportRecordingToClipboard(
        _ tempURL: URL,
        format: RecordingKit.RecordingFormat,
        codec: VideoCodec? = nil,
        quality: ExportQuality = .maximum,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async -> URL? {
        let clipboardDir = clipboardExportDirectory
        let fileName = "capso_clipboard_\(UUID().uuidString).\(FileNaming.fileExtension(for: format.fileFormat))"
        let destinationURL = clipboardDir.appendingPathComponent(fileName)
        let stagingDir = clipboardDir
            .deletingLastPathComponent()
            .appendingPathComponent(".capso-clipboard-staging-\(UUID().uuidString)", isDirectory: true)
        let stagedURL = stagingDir.appendingPathComponent(fileName)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let session = deliverySession(for: tempURL)
            // Materialize outside `clipboardDir` so a concurrent
            // `RecordingClipboard.copy(..., cleaningDirectory: clipboardDir)` cannot delete
            // this in-flight file before moving it atomically into place.
            _ = try await session.materializeSharedArtifact(
                format: format,
                quality: quality,
                codec: resolvedExportCodec(override: codec),
                to: stagedURL,
                progress: progress
            )
            try FileManager.default.createDirectory(at: clipboardDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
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
            if let currentSourceIdentity = DeliveryFileIdentity.of(tempURL),
               let cached = cachedClipboardCopies[tempURL],
               cached.sourceIdentity == currentSourceIdentity,
               cached.copiedIdentity.fileSize > 0,
               DeliveryFileIdentity.of(cached.copiedURL) == cached.copiedIdentity,
               copyRecordingFile(cached.copiedURL) {
                return true
            }
            cachedClipboardCopies[tempURL] = nil
        }

        let sourceIdentity = DeliveryFileIdentity.of(tempURL)
        guard let exportedURL = await exportRecordingToClipboard(
            tempURL, format: format, codec: codec, quality: quality, progress: progress
        ),
        let copiedIdentity = DeliveryFileIdentity.of(exportedURL),
        copiedIdentity.fileSize > 0,
        copyRecordingFile(exportedURL) else { return false }
        if let sourceIdentity, DeliveryFileIdentity.of(tempURL) == sourceIdentity {
            cachedClipboardCopies[tempURL] = CachedClipboardCopy(
                copiedURL: exportedURL,
                sourceIdentity: sourceIdentity,
                copiedIdentity: copiedIdentity
            )
        }
        return true
    }

    private func waitForBackgroundSourceCopiesThenDeleteSource(
        _ tempURL: URL,
        expectedSourceIdentity targetIdentity: DeliveryFileIdentity?,
        exportedSourceIdentity: DeliveryFileIdentity? = nil,
        publishedDestination: (url: URL, expectedIdentity: DeliveryFileIdentity)? = nil
    ) async throws {
        if let copyTask = automaticClipboardCopyTasks[tempURL] {
            _ = await copyTask.value
            if automaticClipboardCopyTasks[tempURL] == copyTask {
                automaticClipboardCopyTasks[tempURL] = nil
            }
        }
        if let published = publishedDestination {
            guard published.expectedIdentity.fileSize > 0,
                  DeliveryFileIdentity.of(published.url) == published.expectedIdentity else {
                cleanupDeliverySessionIfIdle(for: tempURL)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        if exportedSourceIdentity == nil || exportedSourceIdentity == targetIdentity {
            removeSourceFileIfIdentityMatches(tempURL, expectedIdentity: targetIdentity)
        } else if FileManager.default.fileExists(atPath: tempURL.path) {
            NSLog(
                "[Capso] Skipping temp recording deletion at %@ due to exported source identity mismatch",
                tempURL.path
            )
        }
        cleanupDeliverySessionIfIdle(for: tempURL)
    }

    func setAutomaticClipboardCopyTaskForTesting(
        _ task: Task<Bool, Never>,
        for url: URL
    ) {
        automaticClipboardCopyTasks[url] = task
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
        cachedClipboardCopies[url] != nil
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

    private func prepareClickHighlightWindow() {
        if let existing = clickHighlightWindow {
            existing.showWindow()
            return
        }
        let window = ClickHighlightWindow(displayID: selectedDisplayID)
        window.showWindow()
        clickHighlightWindow = window
    }

    private func startClickHighlight() {
        prepareClickHighlightWindow()
        guard let window = clickHighlightWindow else { return }

        clickMonitor?.stop()
        let monitor = ClickMonitor()
        monitor.onClick = { [weak window] point in
            Task { @MainActor in
                window?.showClick(at: point)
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
    private func prepareKeyPressOverlayPermission(enabled: Bool) -> KeyPressOverlayPermissionDecision {
        if let preflightKeyPressPermissionForTesting {
            return preflightKeyPressPermissionForTesting()
        }
        guard enabled else { return .continueWithoutOverlay }

        let permissions = PermissionManager()
        if permissions.requestInputMonitoringPermission() {
            return .showOverlay
        }

        return showInputMonitoringNeededAlert(permissions: permissions)
    }

    private func prepareKeyPressOverlay() {
        guard let recordingFrame = appKitRecordingFrame() else { return }

        // Permission was preflighted before capture; never create the HUD without access.
        let isInputMonitoringGranted: Bool
        if let inputMonitoringGrantedProviderForTesting {
            isInputMonitoringGranted = inputMonitoringGrantedProviderForTesting()
        } else if preflightKeyPressPermissionForTesting != nil {
            // Preflight hook already returned `.showOverlay` for this attempt.
            isInputMonitoringGranted = true
        } else {
            let permissions = PermissionManager()
            permissions.checkInputMonitoringPermission()
            isInputMonitoringGranted = permissions.inputMonitoringGranted
        }
        guard isInputMonitoringGranted else { return }

        stopKeyPressOverlay()

        let window = KeyPressOverlayWindow(settings: settings, recordingFrame: recordingFrame)
        window.show()
        keyPressOverlayWindow = window
    }

    private func startKeyPressMonitoring(sessionToken: UInt64) {
        guard let window = keyPressOverlayWindow else { return }
        let monitor = KeyPressMonitor()
        // Prefer detailed callback so command-ish keys (⌘/⌃) start a new bezel line (KeyCastr).
        monitor.onKeyDisplayDetailed = { [weak self, weak window] label, isCommand in
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.recordingSessionToken == sessionToken,
                      self.recorder.state == .recording, self.keyPressOverlayWindow === window else { return }
                window.appendChip(label, isCommand: isCommand)
            }
        }
        installKeyPressMonitor(monitor)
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
        keyPressMonitor?.onKeyDisplayDetailed = nil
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
        pipWindow.suppressQuickPillForUnexcludedRecording = isRecording
        cameraPiPWindow = pipWindow
        pipWindow.show()
        syncActiveWindowRecordingOverlaysIfNeeded()
    }

    func handleTrackedWindowMovedForTesting(globalCGFrame: CGRect, displayID: CGDirectDisplayID) {
        handleTrackedWindowMoved(globalCGFrame: globalCGFrame, displayID: displayID)
    }

    private func handleTrackedWindowMoved(globalCGFrame: CGRect, displayID: CGDirectDisplayID) {
        guard case .window = selectedTarget else { return }
        let matchedScreen = screenWithLargestIntersection(forGlobalTopLeftRect: globalCGFrame)
            ?? NSScreen.screens.first { $0.displayID == displayID }
        guard let screen = matchedScreen else { return }
        let visible = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: globalCGFrame,
            displayBounds: CGDisplayBounds(screen.displayID)
        )
        guard !visible.isNull, !visible.isEmpty else { return }

        let displayChanged = selectedDisplayID != screen.displayID
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        selectedRect = visible
        if let current = currentRecording {
            currentRecording = (request: current.request, displayID: screen.displayID)
        }

        if let globalAppKitFrame = appKitRecordingFrame() {
            borderWindow?.updateCaptureFrame(globalAppKitFrame)
            keyPressOverlayWindow?.updateRecordingFrame(globalAppKitFrame)
            cameraPiPWindow?.updateRecordingFrame(globalAppKitFrame, reposition: true)
        }

        if let clickHighlightWindow {
            if displayChanged {
                clickHighlightWindow.hideWindow()
                clickHighlightWindow.close()
                let replacement = ClickHighlightWindow(displayID: screen.displayID)
                replacement.showWindow()
                self.clickHighlightWindow = replacement
                clickMonitor?.onClick = { [weak replacement] point in
                    Task { @MainActor in
                        replacement?.showClick(at: point)
                    }
                }
                syncActiveWindowRecordingOverlaysIfNeeded()
            } else {
                clickHighlightWindow.updateScreenFrame(screen.frame)
            }
        }
    }

    private func syncActiveWindowRecordingOverlaysIfNeeded() {
        guard recorder.state.isActive, case .window = selectedTarget else { return }
        let includeIDs = overlayWindowIDs
        if let updateOverride = updateWindowRecordingOverlaysForTesting {
            updateOverride(includeIDs)
            return
        }
        windowOverlayUpdateTask?.cancel()
        windowOverlayUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.recorder.updateWindowRecordingOverlays(includeWindowIDs: includeIDs)
        }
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
            // A fast reconnect can leave the toolbar showing the same ID across both notifications.
            guard let connection = cameraManager.activationConnection,
                  connection.deviceID == deviceID, cameraManager.deviceCatalog.hasDisconnected(connection) else {
                cockpitPanel.setCameraSelection(enabled: deviceID != nil, deviceID: deviceID)
                return
            }
            cockpitPanel.toolbarState.cancelPendingRecording()
        }
        if let cockpitPanel, cockpitPanel.state.phase == .setup || cockpitPanel.state.phase == .preflighting {
            cockpitPanel.syncCameraSelection(enabled: deviceID != nil, deviceID: deviceID, source: .userAction)
        }
        if let deviceID {
            isCameraOverlayDesired = true
            advanceCameraOverlaySessionToken()
            standaloneCameraOverlayTask?.cancel()
            standaloneCameraOverlayTask = nil
            if cameraManager.switchCamera(to: deviceID) { return }
        }
        dismissStandaloneCameraOverlay()
        reconcileSetupToolbarCameraAfterFailure()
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
        if pendingRestart == nil { releaseRecordingPreFlightArbiterSlot() }
        recordingSessionToken &+= 1
        isStartingRecording = false
        removeEscapeMonitors()
        recordingStartupTask?.cancel()
        recordingStartupTask = nil
        lowDiskPreflightTask?.cancel()
        lowDiskPreflightTask = nil
        windowOverlayUpdateTask?.cancel()
        windowOverlayUpdateTask = nil
        launchedFromSetupCockpit = false
        discardConfirmationEscapeMonitor.stop()
        isConfirmingDiscard = false
        if !keepTeleprompter {
            closeTeleprompter()
        }
        stopClickHighlight()
        stopKeyPressOverlay()
        closeCockpit()
        desktopIconsCover?.setHiddenForRecording(false)
        frameLossWarning = .none
        dismissRecordingWarning()
        closeSelectionBorderWindow()
        borderWindow?.hide()
        borderWindow = nil
        // Force PiP window off screen before closing and invalidate any pending camera task
        dismissStandaloneCameraOverlay()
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

    private let onConsume: (@MainActor () -> Void)?
    private let onEscape: @MainActor () -> Void
    private let eventTap = MainRunLoopEventTap()
    private nonisolated(unsafe) var globalMonitor: Any?
    private nonisolated(unsafe) var localMonitor: Any?
    private var generation: UInt64 = 0
    private var pendingGlobalEscapes: [Confirmation?] = []
    private var resolvedPresses = 0
    private(set) var isRoutingActive = false
    private(set) var suppressingHeldEscape = false
    private var suppressionDeadline: TimeInterval = 0
    nonisolated(unsafe) private var suppressionTimeoutWorkItem: DispatchWorkItem?

    @MainActor
    private final class Confirmation {
        let sheet: NSWindow
        let parent: NSWindow
        weak var editor: NSWindow?
        var cancelled = false

        init(sheet: NSWindow, parent: NSWindow, editor: NSWindow?) {
            self.sheet = sheet
            self.parent = parent
            self.editor = editor
        }

        var isAttached: Bool {
            parent.attachedSheet === sheet && sheet.sheetParent === parent
        }

        func dismiss() {
            if isAttached { parent.endSheet(sheet, returnCode: .cancel) }
        }
    }

    private var confirmation: Confirmation?

    func presentConfirmation(_ alert: NSAlert, for panel: NSWindow, editor: NSWindow?) async -> NSApplication.ModalResponse {
        let token = generation
        let target = Confirmation(sheet: alert.window, parent: panel, editor: editor)
        confirmation = target
        defer { if confirmation === target { confirmation = nil } }
        let response = await alert.beginSheetModal(for: panel)
        // An affirmative click can detach the sheet before its queued Escape runs.
        guard token == generation, confirmation === target,
              !routePendingGlobalEscapes(), !target.cancelled else { return .cancel }
        return response
    }

    /// The independent editor can become key while our confirmation is open.
    /// In that case AppKit would send Escape to the editor instead of the sheet.
    private var routedConfirmation: Confirmation? {
        guard let confirmation, confirmation.isAttached,
              let editor = confirmation.editor, keyWindowProvider() === editor else { return nil }
        return confirmation
    }

    var isModalOrSheetActive: (@MainActor () -> Bool)?

    // The original target keeps the press even if it becomes key before delivery.
    // Only a different sheet, a modal or active text composition can take priority.
    private func inputTakesPriority(over target: Confirmation?) -> Bool {
        if isIMEComposing() { return true }
        if let isModalOrSheetActive { return isModalOrSheetActive() }
        return NSApp.modalWindow != nil || NSApp.windows.contains { window in
            guard let sheet = window.attachedSheet else { return false }
            return sheet !== target?.sheet
        }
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

    init(onConsume: (@MainActor () -> Void)? = nil, onEscape: @escaping @MainActor () -> Void) {
        self.onConsume = onConsume
        self.onEscape = onEscape
    }

    func start() {
        isRoutingActive = true
        generation &+= 1
        pendingGlobalEscapes.removeAll()
        confirmation = nil
        resolvedPresses = 0
        let expectedGeneration = generation

        // Reinstall listeners cleanly with the fresh session generation.
        teardownAllListeners()
        // Host tests feed synthetic events into the same routing function.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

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
            _ = self?.handleGlobalEvent(event, expectedGeneration: expectedGeneration)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event, expectedGeneration: expectedGeneration)
        }
    }

    func stop() {
        isRoutingActive = false
        generation &+= 1
        pendingGlobalEscapes.removeAll()
        confirmation = nil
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

    func handleGlobalEvent(_ event: NSEvent, expectedGeneration: UInt64? = nil) -> Task<Void, Never>? {
        let token = expectedGeneration ?? generation
        guard isRoutingActive, generation == token,
              event.type == .keyDown, event.keyCode == Self.escapeKeyCode, !event.isARepeat else { return nil }
        let target = routedConfirmation
        guard !inputTakesPriority(over: target) else { return nil }
        pendingGlobalEscapes.append(target)
        let press = resolvedPresses + pendingGlobalEscapes.count
        return Task { @MainActor [weak self] in
            guard let self, self.generation == token else { return }
            self.routePendingGlobalEscapes(through: press)
        }
    }

    func handleLocalEvent(_ event: NSEvent, expectedGeneration: UInt64? = nil) -> NSEvent? {
        let down = event.type == .keyDown
        let action = handleKeyEvent(
            isKeyDown: down, keyCode: event.keyCode, isRepeat: down && event.isARepeat,
            expectedGeneration: expectedGeneration
        )
        return action == .passThrough ? event : nil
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
            if isRoutingActive && !inputTakesPriority(over: routedConfirmation) {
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
        let token = expectedGeneration ?? generation
        let target = routedConfirmation
        guard generation == token, !inputTakesPriority(over: target) else { return .passThrough }

        armHeldEscapeSuppression()
        // Record consumption synchronously. AppKit dismissal must wait for the event tap to return.
        if let target { target.cancelled = true } else { onConsume?() }
        Task { @MainActor [weak self] in
            guard let self, self.isRoutingActive, self.generation == token else { return }
            if let target {
                if self.confirmation === target { target.dismiss() }
            } else {
                self.onEscape()
            }
        }
        return .consumeAndCancel
    }

    /// A result already queued on the main actor can advance to the next phase
    /// before the global monitor's task runs. Resolve the press once, while the
    /// original session still owns it, and preserve modal and IME priority.
    @discardableResult
    func routePendingGlobalEscapes(through press: Int? = nil) -> Bool {
        let token = generation
        let limit = press ?? (resolvedPresses + pendingGlobalEscapes.count)
        var routed = false
        while isRoutingActive, generation == token, resolvedPresses < limit, !pendingGlobalEscapes.isEmpty {
            let target = pendingGlobalEscapes.removeFirst()
            resolvedPresses += 1
            guard !inputTakesPriority(over: target) else { continue }
            if let target {
                guard confirmation === target else { continue }
                target.cancelled = true
                target.dismiss()
                continue
            }
            onEscape()
            routed = true
        }
        return routed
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
