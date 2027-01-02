// App/Sources/Recording/RecordingCoordinator.swift
import AppKit
import UniformTypeIdentifiers
import AgentKit
// AVFoundation's `AVAssetTrack` and related types aren't annotated as
// `Sendable` in the SDK yet. Without @preconcurrency, Swift 6 strict-
// concurrency builds (Xcode 17 CI) fail compiling `openEditor(…)` where
// `asset.loadTracks(withMediaType:)` returns `[AVAssetTrack]` across an
// async boundary. Local Debug builds may succeed due to DerivedData
// caching old artefacts; CI's clean build is authoritative.
@preconcurrency import AVFoundation
import Observation
import HistoryKit
import RecordingKit
import CameraKit
import CaptureKit
import SharedKit
import ExportKit
import EffectsKit
import EditorKit
import ShareKit

enum KeyPressOverlayPermissionDecision: Equatable {
    case showOverlay
    case continueWithoutOverlay
    case cancelRecording

    static func forAlertResponse(_ response: NSApplication.ModalResponse) -> Self {
        response == .alertFirstButtonReturn ? .cancelRecording : .continueWithoutOverlay
    }
}

/// Orchestrates recording flow:
/// 1. Click a window, drag an area, or press F for the display under the pointer
/// 2. Show recording toolbar (format, camera, mic, audio)
/// 3. User clicks Record → start recording with selected area
/// 4. Show controls (pause/stop/timer) + red border
/// 5. Stop → finalize MP4
@MainActor
@Observable
final class RecordingCoordinator {
    private let settings: AppSettings
    let recorder = ScreenRecorder()
    @ObservationIgnored lazy var startStream = recorder.startRecording
    @ObservationIgnored var microphoneAvailable: (String?) -> Bool = { id in
        let device = if let id { AVCaptureDevice(uniqueID: id) } else { AVCaptureDevice.default(for: .audio) }
        return device?.isConnected == true && device?.hasMediaType(.audio) == true
    }
    let cameraManager = CameraManager()
    var historyCoordinator: HistoryCoordinator?
    weak var captureCoordinator: CaptureCoordinator?
    var desktopIconsCover: DesktopIconsCover?

    private var agentRecording: AgentWindowRecording?
    weak var agentTools: RecordingTools?

    private var waitingForAgent = false
    private var interruptedAgentStop = false
    private(set) var recordingBusyToast: ToastWindow?

    func yieldToUser(timeout: Duration = ScreenRecorder.agentHandoffLimit,
                     _ resume: @escaping @MainActor () -> Void) -> Bool {
        if waitingForAgent { return true }
        if agentTools?.isBusy == true { agentTools?.interrupt(.user) }
        // Once the recorder is free, history insertion need not delay the user's shortcut.
        guard let session = agentRecording else { return false }
        waitingForAgent = true
        let deadline = ContinuousClock.now.advanced(by: timeout)
        Task {
            while agentRecording === session && ContinuousClock.now < deadline {
                let wake = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25)))
                try? await Task.sleep(until: wake, clock: .continuous)
            }
            waitingForAgent = false
            guard !isRecording else { return showRecordingBusyToast() }
            resume()
        }
        return true
    }

    private func showRecordingBusyToast() {
        recordingBusyToast?.close()
        let message = String(localized: "Capso couldn’t start recording. Wait a moment and try again.")
        recordingBusyToast = ToastWindow(message: message, icon: "exclamationmark.triangle.fill", iconColor: .systemOrange)
        recordingBusyToast?.show(autoDismissAfter: 4, withoutActivation: true)
    }

    private var finishingUserRecording = false

    var isRecording: Bool {
        finishingUserRecording || agentRecording != nil || recorder.state != .idle
    }

    private var selectionScheduled = false

    var isPreparingRecording: Bool {
        selectionScheduled || waitingForAgent || activeSelectionMode != nil || windowSelectionTask != nil
            || !overlayWindows.isEmpty || toolbarWindow != nil || countdownWindow != nil
    }

    var canAcceptCaptureSelection: Bool {
        !isPreparingRecording && !finishingUserRecording && recorder.state == .idle
    }

    var blocksAgentCapture: Bool {
        isRecording || isPreparingRecording || borderWindow != nil
    }

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var selectionModeWindow: RecordingSelectionModeWindow?
    private var windowSelectionTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var toolbarWindow: RecordingToolbarWindow?
    private var selectionBorderWindow: SelectionBorderWindow?
    private var controlsWindow: RecordingControlsWindow?
    private var audioWarningPanel: RecordingWarningPanel?
    private var borderWindow: RecordingBorderWindow?
    private var cameraPiPWindow: CameraPiPWindow?
    private var editorWindows: [RecordingEditorWindow] = []
    private var clickMonitor: ClickMonitor?
    private var cursorTelemetry: CursorTelemetry?
    /// Copy of the cursor data kept up to date during a recording, for recovery after a crash.
    private var inProgressTelemetryURL: URL?
    private var clickHighlightWindow: ClickHighlightWindow?
    private var keyPressMonitor: KeyPressMonitor?
    private var keyPressOverlayWindow: KeyPressOverlayWindow?
    var countdownWindow: CountdownWindow?
    private var escGlobalMonitor: Any?
    private var escLocalMonitor: Any?
    private var escEventTap: CFMachPort?
    private var escEventTapRunLoopSource: CFRunLoopSource?

    // Selection state
    private var selectedRect: CGRect = .zero
    private var selectedScreen: NSScreen?
    private var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var selectedTarget: RecordingTarget?
    private var activeSelectionMode: RecordingSelectionMode?

    // Current recording inputs (used by restart)
    private var currentRecordingRequest: RecordingStartRequest?

    private let recoveryDefaults: UserDefaults

    init(settings: AppSettings, recoveryDefaults: UserDefaults = .standard) {
        self.recoveryDefaults = recoveryDefaults
        self.settings = settings
        cameraManager.refreshDevices()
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
            } else {
                self?.cursorTelemetry?.resume(at: hostTime)
                self?.cameraManager.resumeRecording(at: hostTime)
            }
        }
    }

    // MARK: - Public API

    /// Reserve the recording slot across startup and finalization. The caller receives
    /// both explicit stops and interruptions through the same completion.
    func startAgentRecording(
        windowID: CGWindowID, size: CGSize, source: AgentRecordingSource,
        driver: any WindowRecordingDriver = ScreenRecorder(),
        onFinish: @escaping (AgentWindowRecording.Outcome) -> Void
    ) async throws -> AgentWindowRecording {
        guard !blocksAgentCapture else { throw RecordingError.alreadyRecording }
        let session = AgentWindowRecording(size: size, driver: driver)
        agentRecording = session
        do {
            try await session.start(windowID: windowID, source: source) { [weak self, weak session] outcome in
                guard let self, self.agentRecording === session else { return }
                self.agentRecording = nil
                if case .interrupted = outcome.reason { self.interruptedAgentStop = true }
                onFinish(outcome)
            }
            return session
        } catch {
            if agentRecording === session { agentRecording = nil }
            throw error
        }
    }

    /// Opening the setup UI would take the camera and selection away from a recording in progress.
    private var canStartNewRecording: Bool {
        guard !isRecording, countdownWindow == nil else {
            NSSound.beep()
            return false
        }
        return true
    }

    func startRecordingFlow(launchedWith modifiers: NSEvent.ModifierFlags = []) {
        scheduleSelection(fullScreen: false, launch: SelectionDragModifiers(launchedWith: modifiers))
    }

    func startFullScreenRecordingFlow() {
        scheduleSelection(fullScreen: true)
    }

    private func scheduleSelection(fullScreen: Bool, launch: SelectionDragModifiers? = nil) {
        guard !isPreparingRecording, captureCoordinator?.isCaptureSelectionActive != true else { return }
        if yieldToUser({ [weak self] in self?.scheduleSelection(fullScreen: fullScreen, launch: launch) }) { return }
        selectionScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            defer { launch?.finishLaunch() }
            self.selectionScheduled = false
            guard self.canStartNewRecording, self.captureCoordinator?.isCaptureSelectionActive != true else { return }
            if fullScreen {
                self.selectFullScreenForRecording()
            } else if !self.showRememberedRecordingArea() {
                self.showAreaSelectionOverlay(launch: launch)
            }
        }
    }

    func startRecordingFlow(withSelectedArea rect: CGRect, screen: NSScreen) {
        guard !isPreparingRecording else { return }
        if yieldToUser({ [weak self] in self?.startRecordingFlow(withSelectedArea: rect, screen: screen) }) { return }
        guard canStartNewRecording else { return }
        dismissOverlay()
        dismissToolbarUI()
        handleAreaSelected(rect: rect, screen: screen)
    }

    // MARK: - Step 1: Area Selection

    private func showAreaSelectionOverlay(launch: SelectionDragModifiers? = nil) {
        presentSelectionOverlay(mode: .area, selectedMode: .area, launch: launch)
    }

    private func requestWindowSelectionOverlay() {
        windowSelectionTask?.cancel()
        let fallbackMode = Self.windowEnumerationFallbackMode(activeMode: activeSelectionMode)
        windowSelectionTask = Task { [weak self] in
            guard let self else { return }
            let panels: [NSWindow] = overlayWindows + [selectionModeWindow].compactMap { $0 }
            let overlayIDs = Set(panels.map { CGWindowID($0.windowNumber) })
            do {
                let windows = try await ContentEnumerator.windows()
                    .filter { !overlayIDs.contains($0.id) }
                guard !Task.isCancelled else { return }
                windowSelectionTask = nil
                guard !windows.isEmpty, !overlayWindows.contains(where: \.isDraggingSelection) else {
                    fallBackFromWindowSelection(to: fallbackMode)
                    return
                }
                showWindowSelectionOverlay(windows: windows)
            } catch {
                guard !Task.isCancelled else { return }
                windowSelectionTask = nil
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
        }
    }

    private func showWindowSelectionOverlay(windows: [WindowInfo]) {
        presentSelectionOverlay(mode: .windowSelection(windows), selectedMode: .window)
    }

    private func presentSelectionOverlay(
        mode: CaptureOverlayMode,
        selectedMode: RecordingSelectionMode,
        launch: SelectionDragModifiers? = nil
    ) {
        dismissOverlay()
        activeSelectionMode = selectedMode
        let candidates = selectedMode == .area ? ContentEnumerator.windowsSnapshot() : []

        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true,
                allowsMultiWindowSelection: false,
                smartSelection: .recording,
                launchModifiers: launch
            )
            if case .area = mode { overlay.setWindowSnapCandidates(candidates) }
            // A mode switch can retire an overlay while a key or click is still in flight.
            let activeCoordinator = { [weak self, weak overlay] () -> RecordingCoordinator? in
                guard let self, self.overlayWindows.contains(where: { $0 === overlay }) else { return nil }
                return self
            }
            overlay.onAreaSelected = { rect, screen in
                guard let coordinator = activeCoordinator() else { return }
                coordinator.dismissOverlay()
                coordinator.handleAreaSelected(rect: rect, screen: screen)
            }
            overlay.onWindowSelected = { window in
                guard let coordinator = activeCoordinator() else { return }
                coordinator.dismissOverlay()
                coordinator.handleWindowSelected(window)
            }
            overlay.onCancelled = {
                guard let coordinator = activeCoordinator() else { return }
                coordinator.dismissOverlay()
                coordinator.selectedTarget = nil
            }
            overlay.onSpaceToggle = {
                activeCoordinator()?.handleRecordingModeRequest(selectedMode == .window ? .area : .window)
            }
            overlay.onShortcutAction = { action in
                activeCoordinator()?.handleRecordingModeRequest(RecordingSelectionMode(action: action))
            }
            overlayWindows.append(overlay)
            overlay.activate(mode: mode)
        }

        guard !overlayWindows.isEmpty else { dismissOverlay(); return }
        showSelectionModeWindow(selectedMode: selectedMode)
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
        dismissToolbarUI()
        handleAreaSelected(rect: rect, screen: screen)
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
        guard !overlayWindows.contains(where: \.isDraggingSelection) else {
            if let activeSelectionMode { selectionModeWindow?.setSelectedMode(activeSelectionMode) }
            return
        }
        switch mode {
        case .area:
            showAreaSelectionOverlay()
        case .window:
            requestWindowSelectionOverlay()
        case .fullScreen:
            selectFullScreenForRecording()
        case .lastArea:
            if !selectLastRecordingArea() {
                NSSound.beep()
            }
        }
    }

    private func selectFullScreenForRecording() {
        guard let screen = screenUnderPointer else {
            return
        }

        dismissOverlay()
        dismissToolbarUI()
        handleAreaSelected(
            rect: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            storesAsLastArea: false
        )
    }

    private func showSelectionModeWindow(selectedMode: RecordingSelectionMode) {
        guard let screen = screenUnderPointer else {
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
                self?.selectedTarget = nil
            },
            onHover: { [weak self] isOver in
                self?.overlayWindows.forEach { $0.setPointerOverPanel(isOver) }
            }
        )
        window.show()
        selectionModeWindow = window
    }

    private var screenUnderPointer: NSScreen? {
        CaptureOverlayWindow.screenUnderPointer
    }

    static func windowEnumerationFallbackMode(
        activeMode: RecordingSelectionMode?
    ) -> RecordingSelectionMode {
        activeMode ?? .area
    }

    private func handleAreaSelected(
        rect: CGRect,
        screen: NSScreen,
        storesAsLastArea: Bool = true
    ) {
        selectedScreen = screen
        selectedDisplayID = screen.displayID
        if storesAsLastArea {
            settings.lastRecordingArea = .area(rect: rect, screenID: screen.displayID)
        }

        // `rect` comes from the overlay view in view-local coordinates:
        // (0,0) at the screen's bottom-left, width/height = screen dimensions.
        // Convert to the display-local top-down coord system that every
        // downstream consumer expects (ScreenCaptureKit, CountdownWindow,
        // showRecordingControls, showBorder — all of them do `+ origin` to
        // turn this back into global AppKit coords).
        //
        // Previously this code subtracted `screenFrame.origin.x` from a
        // view-local X, which mixed coordinate systems and happened to work
        // only for the primary screen (whose origin is (0,0)). On a
        // secondary display, the resulting rect ended up on the primary
        // screen after downstream conversion, so the recording border and
        // controls toolbar both landed on the wrong display.
        let screenFrame = screen.frame
        let flippedY = screenFrame.height - rect.maxY
        selectedRect = CGRect(
            x: rect.origin.x,
            y: flippedY,
            width: rect.width,
            height: rect.height
        )
        selectedTarget = .displayArea(displayID: screen.displayID, rect: selectedRect)

        // Show the recording toolbar below the selected area
        showToolbar(selectionViewRect: rect, screen: screen)
    }

    private func handleWindowSelected(_ window: WindowInfo) {
        guard canStartNewRecording else { return }

        guard let screen = screenWithLargestIntersection(forGlobalTopLeftRect: window.frame)
                ?? NSScreen.main ?? NSScreen.screens.first else {
            return
        }
        let pickedDisplayID = screen.displayID
        selectedScreen = screen
        selectedDisplayID = pickedDisplayID

        let displayBounds = CGDisplayBounds(pickedDisplayID)
        let displayLocalRect = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame,
            displayBounds: displayBounds
        )
        guard !displayLocalRect.isNull, !displayLocalRect.isEmpty else { return }
        selectedRect = displayLocalRect
        selectedTarget = .window(windowID: window.id)

        let screenFrame = screen.frame
        let viewY = screenFrame.height - selectedRect.origin.y - selectedRect.height
        let viewRect = CGRect(
            x: selectedRect.origin.x,
            y: viewY,
            width: selectedRect.width,
            height: selectedRect.height
        )
        showToolbar(selectionViewRect: viewRect, screen: screen)
    }

    func screenWithLargestIntersection(forGlobalTopLeftRect rect: CGRect) -> NSScreen? {
        let screensByVisibleArea = NSScreen.screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let intersection = rect.intersection(CGDisplayBounds(screen.displayID))
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return (screen, intersection.width * intersection.height)
        }
        return screensByVisibleArea.max { $0.area < $1.area }?.screen
    }

    // MARK: - Step 2: Recording Toolbar

    private func showToolbar(selectionViewRect: CGRect, screen: NSScreen) {
        // `selectionViewRect` is view-local (0-based, bottom-left origin on
        // the given screen). Both `SelectionBorderWindow` and
        // `RecordingToolbarWindow` position themselves in GLOBAL AppKit
        // screen coordinates, so convert before handing off. Without this,
        // everything lines up by accident only on the primary display.
        let globalSelectionRect = CGRect(
            x: selectionViewRect.origin.x + screen.frame.origin.x,
            y: selectionViewRect.origin.y + screen.frame.origin.y,
            width: selectionViewRect.width,
            height: selectionViewRect.height
        )

        // Show selection border with corner handles (persists while toolbar is visible)
        selectionBorderWindow = SelectionBorderWindow(selectionRect: globalSelectionRect, screen: screen)
        selectionBorderWindow?.show()

        toolbarWindow = RecordingToolbarWindow(
            selectionRect: globalSelectionRect,
            screen: screen,
            settings: settings,
            onRecord: { [weak self] request in
                guard let self, self.canStartNewRecording else { return }
                // Return can arrive while the camera permission prompt or a device switch is pending.
                if request.cameraEnabled && (!self.cameraManager.isRunning ||
                    self.cameraManager.selectedDeviceID != request.cameraID || self.cameraPiPWindow == nil) {
                    NSSound.beep()
                    return
                }
                guard self.checkMicrophone(request) else { return }
                // Keep the user's draft until the inputs pass the final check.
                self.toolbarWindow?.orderOut(nil)
                self.selectionBorderWindow?.orderOut(nil)
                if !request.cameraEnabled { self.stopCameraPreview() }
                if let device = request.cameraID { self.cameraManager.selectedDeviceID = device }
                self.startRecording(request)
            },
            onCameraToggled: { [weak self] enabled, deviceID in
                guard let self, let toolbar = self.toolbarWindow else { return false }
                if enabled {
                    if let deviceID {
                        self.cameraManager.selectedDeviceID = deviceID
                    }
                    self.cameraManager.stop()
                    do {
                        try await self.cameraManager.requestAccessAndStart()
                        guard !Task.isCancelled, self.toolbarWindow === toolbar,
                              toolbar.toolbarState.usesCamera, toolbar.toolbarState.selectedCameraID == deviceID else {
                            if self.cameraPiPWindow == nil { self.cameraManager.stop() }
                            return false
                        }
                        self.showCameraPiP()
                        return true
                    } catch {
                        guard !Task.isCancelled, self.toolbarWindow === toolbar else { return false }
                        self.cameraPiPWindow?.close()
                        self.cameraPiPWindow = nil
                        self.cameraManager.stop()
                        if error is CameraError {
                            self.showCameraPermissionDeniedAlert()
                        } else {
                            self.captureCoordinator?.showToast(error.localizedDescription, icon: "camera.fill",
                                                               iconColor: .systemOrange, screen: screen)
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
                guard let self else { return }
                self.dismissToolbarUI()
                self.showAreaSelectionOverlay()
            },
            onCancel: { [weak self] in
                self?.cancelPendingRecordingFlow()
            },
            onCameraSettingsChanged: { [weak self] in
                self?.cameraPiPWindow?.applySettings()
            }
        )
        toolbarWindow?.show()

        installEscapeMonitors()
    }

    private func handlesEscape(in window: NSWindow?) -> Bool {
        CaptureKeyboard.accepts(window, for: toolbarWindow, countdownWindow, selectionBorderWindow, cameraPiPWindow)
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()

        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // ESC
                Task { @MainActor in
                    guard let self, self.handlesEscape(in: NSApp.keyWindow) else { return }
                    self.cancelPendingRecordingFlow()
                }
            }
        }
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.handlesEscape(in: event.window ?? NSApp.keyWindow)
            else { return event }
            Task { @MainActor in self.cancelPendingRecordingFlow() }
            return nil
        }

        installEscapeEventTap()
    }

    private func removeEscapeMonitors() {
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let source = escEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            escEventTapRunLoopSource = nil
        }
        if let tap = escEventTap {
            escEventTap = nil
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    private func installEscapeEventTap() {
        // Keep ESC working even if focus moves away from the setup toolbar.
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let coordinator = Unmanaged<RecordingCoordinator>.fromOpaque(refcon).takeUnretainedValue()
                guard CaptureKeyboard.isKeyDown(type, resume: {
                    if let tap = coordinator.escEventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                }), event.getIntegerValueField(.keyboardEventKeycode) == 53 else {
                    return Unmanaged.passUnretained(event)
                }

                guard MainActor.assumeIsolated({ coordinator.handlesEscape(in: NSApp.keyWindow) }) else {
                    return Unmanaged.passUnretained(event)
                }
                Task { @MainActor in
                    coordinator.cancelPendingRecordingFlow()
                }
                return nil
            },
            userInfo: refcon
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        escEventTap = tap
        escEventTapRunLoopSource = source
    }

    private func cancelPendingRecordingFlow() {
        if cameraPiPWindow?.presentationModeActive == true {
            cameraPiPWindow?.exitPresentationMode()
            return
        }

        countdownWindow?.cancel()
        countdownWindow = nil
        desktopIconsCover?.setHiddenForRecording(false)
        dismissToolbarUI()
        selectedTarget = nil
    }

    private func dismissToolbarUI(keepCamera: Bool = false) {
        toolbarWindow?.close()
        toolbarWindow = nil
        selectionBorderWindow?.close()
        selectionBorderWindow = nil
        if !keepCamera { stopCameraPreview() }
        removeEscapeMonitors()
    }

    private func stopCameraPreview() {
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        cameraManager.stop()
    }

    // MARK: - Step 3: Start Recording

    private func checkMicrophone(_ request: RecordingStartRequest) -> Bool {
        guard request.micEnabled, !microphoneAvailable(request.micID) else { return true }
        captureCoordinator?.showToast(
            String(localized: "Microphone unavailable. Reconnect it or choose another input."),
            icon: "mic.slash.fill", iconColor: .systemOrange, screen: selectedScreen
        )
        return false
    }

    private func returnToSetup(_ request: RecordingStartRequest) {
        desktopIconsCover?.setHiddenForRecording(false)
        if let toolbarWindow {
            selectionBorderWindow?.show()
            toolbarWindow.show()
            installEscapeMonitors()
        } else if let screen = selectedScreen, let frame = appKitRecordingFrame() {
            // A restart has no existing setup panel.
            showToolbar(selectionViewRect: frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY), screen: screen)
            toolbarWindow?.toolbarState.micEnabled = request.micEnabled
            toolbarWindow?.toolbarState.selectedMicID = request.micID
        }
    }

    private func makeRecordingConfig(
        format: RecordingKit.RecordingFormat,
        fps: Int,
        captureSystemAudio: Bool,
        captureMicrophone: Bool
    ) -> RecordingConfig {
        switch selectedTarget ?? .displayArea(displayID: selectedDisplayID, rect: selectedRect) {
        case .displayArea(let displayID, let rect):
            return RecordingConfig(
                captureRect: rect,
                displayID: displayID,
                format: format,
                fps: fps,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            )
        case .window(let windowID):
            return RecordingConfig(
                windowID: windowID,
                format: format,
                fps: fps,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            )
        }
    }

    private func startRecording(
        _ request: RecordingStartRequest,
        restoredCameraPiPState: CameraPiPRestorationState? = nil
    ) {
        guard canStartNewRecording else { return }
        // A selection left open from a second start would replace the area being recorded.
        dismissOverlay()

        // Resolve Input Monitoring before creating any recording UI. Opening
        // System Settings cancels this attempt, as the alert instructs the user
        // to grant access and start recording again.
        guard confirmStartDespiteLowDiskSpace() else {
            dismissToolbarUI()
            selectedTarget = nil
            return
        }

        let keyPressOverlayDecision = prepareKeyPressOverlayPermission()
        guard keyPressOverlayDecision != .cancelRecording else {
            dismissToolbarUI()
            selectedTarget = nil
            return
        }
        let keyPressOverlayReady = keyPressOverlayDecision == .showOverlay

        let profile = request.profile
        let cameraEnabled = request.cameraEnabled
        let rendersOverlaysInEditor = profile.completion == .editor
        var config = makeRecordingConfig(
            format: profile.format == .gif ? .gif : .video,
            fps: profile.fps,
            captureSystemAudio: request.systemAudioEnabled,
            captureMicrophone: request.micEnabled
        )
        config.resolution = profile.resolution
        config.recoveryProfile = profile
        config.exportDirectoryURL = settings.exportLocation
        config.configureCursor(visible: settings.showCursor, openEditorAfterRecording: rendersOverlaysInEditor)
        config.cursorTelemetryURL = ScreenRecorder.recordingDirectory
            .appendingPathComponent("capso_recording_\(UUID().uuidString).cursor.json")
        if cameraEnabled, rendersOverlaysInEditor {
            config.cameraVideoURL = ScreenRecorder.recordingDirectory
                .appendingPathComponent("capso_recording_\(UUID().uuidString).camera.mov")
        }
        config.microphoneDeviceID = request.micID

        if settings.hideDesktopIconsWhileRecording {
            desktopIconsCover?.setHiddenForRecording(true)
        }

        let actuallyStart: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // Another recording may have started during the countdown; its UI and cursor data must survive.
                guard !self.isRecording, self.selectedTarget != nil else { return }
                guard self.checkMicrophone(request) else {
                    self.returnToSetup(request)
                    return
                }
                self.dismissToolbarUI(keepCamera: cameraEnabled)
                self.currentRecordingRequest = request
                do {
                    if cameraEnabled {
                        // Recheck the device after the countdown, including a restart without a preview.
                        try self.cameraManager.start()
                        if self.cameraPiPWindow == nil {
                            self.showCameraPiP(restorationState: restoredCameraPiPState)
                        }
                    }
                    // Both panels must exist when the stream's exclusion filter is built.
                    // The controls can overlap a full-screen or tall selection.
                    self.showBorder()
                    self.borderWindow?.displayIfNeeded()
                    self.showRecordingControls()
                    self.controlsWindow?.displayIfNeeded()
                    // Started first so that they are listening when the first frame sets their zero point.
                    self.startCursorTelemetry(savingTo: config.cursorTelemetryURL)
                    let keystrokePolicy = Self.keystrokeCapturePolicy(
                        openEditorAfterRecording: rendersOverlaysInEditor
                    )
                    if keyPressOverlayReady {
                        self.startKeyPressOverlay(recordTelemetry: keystrokePolicy.recordTelemetry)
                    }
                    // When opening the editor, keystrokes are rendered non-destructively from telemetry,
                    // so keep the live HUD out of the raw capture. Quick-preview records it directly.
                    var excludedWindows: [NSWindow?] = [self.borderWindow, self.controlsWindow]
                    excludedWindows += self.historyCoordinator?.captureExclusions ?? []
                    excludedWindows += self.captureCoordinator?.resultCardWindows.filter(\.isVisible) ?? []
                    if keystrokePolicy.excludeHUDFromCapture {
                        excludedWindows.append(self.keyPressOverlayWindow)
                    }
                    if config.cameraVideoURL != nil {
                        excludedWindows.append(self.cameraPiPWindow)
                    }
                    let excludeIDs = excludedWindows
                        .compactMap { $0?.windowNumber }
                        .filter { $0 > 0 }
                        .map { CGWindowID($0) }
                    if let cameraVideoURL = config.cameraVideoURL {
                        self.cameraManager.startRecording(to: cameraVideoURL) { file in
                            Task { @MainActor in InterruptedRecording.trackWritten(file, writingCamera: true) }
                        }
                    }
                    try await self.startStream(config, excludeIDs)
                    self.interruptedAgentStop = false
                    self.startClickHighlight()
                } catch {
                    print("Recording failed to start: \(error)")
                    self.hideRecordingUI()
                    if case RecordingError.cancelled = error { return }
                    if self.interruptedAgentStop {
                        self.showRecordingBusyToast()
                    } else {
                        self.captureCoordinator?.showToast(
                            error.localizedDescription, icon: "exclamationmark.triangle.fill",
                            iconColor: .systemOrange, screen: self.selectedScreen
                        )
                    }
                    self.interruptedAgentStop = false
                }
            }
        }

        if settings.showCountdown, let screen = selectedScreen {
            let cd = CountdownWindow(selectionRect: selectedRect, screen: screen)
            countdownWindow = cd
            cd.runCountdown {
                self.countdownWindow = nil
                self.removeEscapeMonitors()
                actuallyStart()
            }
        } else {
            actuallyStart()
        }
    }

    // MARK: - Step 4: During Recording

    /// `afterStop` runs only once the recording was stopped and saved.
    func stopRecording(afterStop: (@MainActor () -> Void)? = nil) {
        if recorder.state == .preparing {
            recorder.cancelPreparation()
            return
        }
        Task {
            // Another stop is already finishing this recording and still needs its cursor data.
            guard recorder.state.isActive else { return }
            finishingUserRecording = true
            let output = recorder.recordingOutput
            defer { withExtendedLifetime(output) {} }
            var releasedControls = false
            let targetScreen = selectedScreen
            let profile = currentRecordingRequest?.profile
            let pixels = recorder.videoPixelSize
            do {
                let result = try await recorder.stopRecording()
                let cursor = stopCursorTelemetry(keepForRecovery: profile?.completion == .save)
                let camera = await cameraManager.stopRecordingFile()
                let cameraVideoURL = camera?.currentURL.map(ScreenRecorder.moveToTemporaryDirectory)
                let cameraFile = cameraVideoURL.flatMap(DeliveryFileSnapshot.init)
                hideRecordingUI()
                releasedControls = true
                guard let movie = result.sourceFile, let tempURL = movie.currentURL,
                      cameraFile?.identity == camera?.identity else { throw CocoaError(.fileReadNoSuchFile) }
                let cursorTelemetryURL = cursor?.currentURL

                // Save to history immediately (before user decides to Save/discard)
                let format = result.format as RecordingKit.RecordingFormat
                let entryID = UUID()
                let completion = Self.completion(for: profile, hasCameraTrack: cameraVideoURL != nil)
                let pending = completion == .save ? InterruptedRecording.retainForDelivery(
                    movie, format: format, profile: profile, entryID: entryID, defaults: recoveryDefaults
                ) : nil
                let historyTask = saveRecordingToHistory(
                    url: tempURL, format: format, entryID: entryID,
                    cursorTelemetryURL: cursorTelemetryURL, cameraVideoURL: cameraVideoURL,
                    info: HistoryRecordingInfo(
                        profile: profile, showsCursor: result.showsCursorInEditor,
                        recordingAreaWidth: result.size.width, recordingAreaHeight: result.size.height
                    )
                )
                let thumbnail = completion == .editor ? nil : await VideoThumbnail.extractThumbnail(from: tempURL)
                guard movie.currentURL != nil else { throw CocoaError(.fileReadNoSuchFile) }
                let card = makeRecordingCard(
                    result, thumbnail: thumbnail, pixels: pixels, profile: profile,
                    cursor: completion == .editor ? cursor : nil, camera: cameraFile
                )
                let originals = [movie, cursor].compactMap { $0 }
                card.onDelivered = {
                    Task.detached(priority: .utility) {
                        _ = await historyTask?.value
                        for file in originals { file.removeIfCurrent() }
                    }
                }
                if settings.recordingAutoCopy {
                    card.automaticCopy = Task {
                        do {
                            try await card.copy()
                            return true
                        } catch {
                            return false
                        }
                    }
                }
                let edit: (NSScreen?) -> Void = { [weak self] screen in
                    guard let self, movie.currentURL != nil else { return }
                    self.openEditor(
                        tempURL: tempURL, cursorTelemetryURL: cursor?.currentURL, cameraVideoURL: cameraFile?.currentURL,
                        showsCursor: result.showsCursorInEditor, recordingAreaSize: result.size,
                        outputFormat: EditorOutputFormat(recordingFormat: format), profile: profile,
                        persistenceTarget: self.historyCoordinator?.projectManifestURL(for: entryID)
                            .map { .historyManifest($0) },
                        on: screen
                    )
                }
                await finishRecording(card, completion: completion, profile: profile, entryID: entryID,
                                      screen: targetScreen, pending: pending, historyTask: historyTask, edit: edit)
                afterStop?()
                if pending != nil { _ = await historyTask?.value }
            } catch {
                print("Failed to stop/save recording: \(error)")
                if case RecordingError.writerFailed = error {
                    // Leave the incremental tracks beside the recoverable movie fragments.
                    cursorTelemetry?.stop()
                    if let url = inProgressTelemetryURL, let file = try? cursorTelemetry?.saveForRecovery(to: url) {
                        InterruptedRecording.trackWritten(file)
                    }
                    inProgressTelemetryURL = nil
                    if let file = await cameraManager.stopRecordingFile() { InterruptedRecording.trackWritten(file) }
                }
                if !releasedControls { hideRecordingUI() }
                captureCoordinator?.showToast(
                    error.localizedDescription, icon: "exclamationmark.triangle.fill",
                    iconColor: .systemOrange, screen: targetScreen
                )
            }
        }
    }

    private func handleRecordingInterrupted(error: Error) {
        NSLog("[Capso] Recording stream stopped unexpectedly: %@", String(describing: error))
        stopRecording()
    }

    private func showAudioWarning(for issue: AudioIssue) {
        guard let screen = selectedScreen, let anchor = controlsWindow?.frame else { return }
        let message: String
        var actions: [RecordingWarningPanel.Action] = [
            .init(title: String(localized: "Stop Recording"), isProminent: true) { [weak self] in
                self?.dismissAudioWarning()
                self?.stopRecording()
            },
            .init(title: String(localized: "Ignore"), isProminent: false) { [weak self] in
                self?.dismissAudioWarning()
            },
        ]
        switch issue {
        case .microphoneSilent:
            guard settings.warnAboutMutedMicrophone else { return }
            message = String(localized: "Your microphone might be muted. No sound has been picked up since the recording started.")
            actions.insert(.init(title: String(localized: "Don't Warn Again"), isProminent: false) { [weak self] in
                self?.settings.warnAboutMutedMicrophone = false
                self?.dismissAudioWarning()
            }, at: 1)
        case .microphoneStopped:
            message = String(localized: "The microphone stopped sending audio. It may have been disconnected.")
        case .systemAudioStopped:
            message = String(localized: "System audio stopped being captured. The rest of the recording may have no sound.")
        }

        dismissAudioWarning()
        audioWarningPanel = RecordingWarningPanel(message: message, actions: actions, above: anchor, screen: screen)
        audioWarningPanel?.show()
    }

    private func dismissAudioWarning() {
        audioWarningPanel?.close()
        audioWarningPanel = nil
    }

    private func handleDiskSpaceLow() {
        stopRecording(afterStop: { [weak self] in self?.showDiskSpaceLowAlert() })
    }

    private func showDiskSpaceLowAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Recording stopped because your disk is almost full")
        alert.informativeText = String(localized: "The recording was stopped and saved to prevent data loss. Free up disk space before recording again.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func confirmStartDespiteLowDiskSpace() -> Bool {
        guard settings.warnAboutLowDiskSpace,
              let available = DiskSpace.availableBytesForRecording(exportingTo: settings.exportLocation),
              available < DiskSpace.recommendedToStartRecording else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Your disk is almost full")
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
        alert.informativeText = String(localized: "Only \(free) is free. The recording will be stopped automatically if space runs out.")
        alert.addButton(withTitle: String(localized: "Record Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't warn me again")
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            settings.warnAboutLowDiskSpace = false
        }
        return response == .alertFirstButtonReturn
    }

    private func restartRecording() {
        guard let request = currentRecordingRequest, checkMicrophone(request) else { return }
        let restoredCameraPiPState = request.cameraEnabled ? cameraPiPWindow?.restartRestorationState : nil

        Task {
            guard recorder.state.isActive else { return }
            await recorder.discardRecording()
            hideRecordingUI()
            startRecording(request, restoredCameraPiPState: restoredCameraPiPState)
        }
    }

    private func confirmDeleteRecording() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete this recording?")
        alert.informativeText = String(localized: "The current recording will be permanently discarded.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        Task {
            guard recorder.state.isActive else { return }
            await recorder.discardRecording()
            hideRecordingUI()
        }
    }

    /// User-owned fallback when an Agent recording cannot be delivered to History.
    func exportRecording(_ result: RecordingResult, destinationOverride: URL? = nil) async -> URL? {
        let card = makeRecordingCard(result, thumbnail: nil, pixels: result.size, profile: nil)
        let target = destinationOverride ?? settings.exportLocation.appendingPathComponent(card.fileName)
        do {
            return try await card.save(to: target, replacing: false)
        } catch {
            NSLog("[Capso] Recording export failed (%@): %@", target.path, String(describing: error))
            return nil
        }
    }

    @discardableResult
    func recoverInterruptedRecording(
        defaults: UserDefaults = .standard,
        removeStale: @MainActor () -> Void = ScreenRecorder.removeStaleRecordings,
        notify: @escaping @MainActor (String, String) -> Void = CaptureCoordinator.postNotification
    ) -> Task<Void, Never> {
        if let recoveryTask { return recoveryTask }
        guard !isRecording else { return Task {} }
        let pending = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        let interrupted = InterruptedRecording.prepareUserRecovery(defaults: defaults)
        removeStale()
        let task = Task {
            defer { recoveryTask = nil }
            for recording in interrupted {
                await recoverUserRecording(recording, defaults: defaults, notify: notify)
            }
            if !pending.isEmpty {
                let destination = FileNaming.generateFileURL(in: settings.exportLocation, type: .recording, format: .mp4)
                await recoverAgentRecordings(pending, destination: destination, defaults: defaults, notify: notify)
            }
        }
        recoveryTask = task
        return task
    }

    private struct RecoveredMedia {
        let duration: Double
        let pixels: CGSize
        let cursor: URL?
        let camera: URL?

        func tracksMatch(_ recording: InterruptedRecording) -> Bool {
            (cursor == nil || cursor == recording.cursorTelemetryURL)
                && (camera == nil || camera == recording.cameraVideoURL)
        }
    }

    /// Only confirmed empty or malformed movies are disposable. I/O errors leave
    /// the source and its recovery marker intact for a later launch.
    fileprivate static func inspectMovie(_ url: URL) async throws -> (Double, CGSize)? {
        guard let file = DeliveryFileSnapshot(url) else { throw CocoaError(.fileReadNoSuchFile) }
        guard file.identity.fileSize >= 8 else { return nil }
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0,
                  let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let size = try await track.load(.naturalSize)
            guard size.width > 0, size.height > 0 else { return nil }
            return (duration, size)
        } catch let error as AVError where error.code == .fileFormatNotRecognized || error.code == .fileFailedToParse {
            return nil
        }
    }

    private static func inspectRecording(_ recording: InterruptedRecording) async throws -> RecoveredMedia? {
        guard let (duration, pixels) = try await inspectMovie(recording.videoURL) else { return nil }
        var camera: URL?
        if let url = recording.cameraVideoURL, try await inspectMovie(url) != nil,
           try await AVURLAsset(url: url).load(.isPlayable) {
            camera = recording.cameraVideoURL
        }
        var cursor: URL?
        if let url = recording.cursorTelemetryURL {
            let valid = try await Task.detached(priority: .utility) {
                do { _ = try CursorTelemetry.load(from: url); return true }
                catch is DecodingError { return false }
            }.value
            if valid { cursor = recording.cursorTelemetryURL }
        }
        return RecoveredMedia(duration: duration, pixels: pixels, cursor: cursor, camera: camera)
    }

    func recoverAgentRecordings(_ pending: [InterruptedRecording], destination: URL,
                                 defaults: UserDefaults = .standard,
                                 notify: @MainActor (String, String) -> Void = CaptureCoordinator.postNotification) async {
        for candidate in pending {
            guard candidate.agentSource != nil, let (recording, claim) = candidate.claim(defaults: defaults) else { continue }
            defer { withExtendedLifetime(claim) {} }
            let url = recording.videoURL
            func finishRecovery() {
                recording.finishAgentRecovery(defaults: defaults)
            }
            var recoveryHistory = historyCoordinator
            if let id = recording.entryID, let historyCoordinator {
                do {
                    if try historyCoordinator.containsRecording(id) { finishRecovery(); continue }
                } catch {
                    // The previous insert may have succeeded. Prefer a visible copy to losing it.
                    recoveryHistory = nil
                }
            }
            let media: RecoveredMedia
            do {
                guard let inspected = try await Self.inspectRecording(recording) else { finishRecovery(); continue }
                media = inspected
            } catch { continue }
            guard recording.isCurrent, media.tracksMatch(recording) else { continue }
            if let historyCoordinator = recoveryHistory, historyCoordinator.settings.historyEnabled,
               let source = recording.agentSource {
                let id = UUID()
                InterruptedRecording.associate(url, with: id, defaults: defaults)
                let size = recording.recordingAreaSize ?? .zero
                let info = HistoryRecordingInfo(showsCursor: true, recordingAreaWidth: size.width,
                                                recordingAreaHeight: size.height)
                if await historyCoordinator.saveAgentRecording(id: id, url: url, cursor: media.cursor,
                                                               info: info, source: source) != nil {
                    finishRecovery()
                    notify(String(localized: "Recording recovered"), String(localized: "The recording was recovered in History."))
                    continue
                }
            }
            let result = RecordingResult(fileURL: url, duration: media.duration, format: .video,
                                         size: recording.recordingAreaSize ?? .zero)
            guard recording.isCurrent,
                  let saved = await exportRecording(result, destinationOverride: destination) else { continue }
            finishRecovery()
            notify(String(localized: "Recording recovered"), String(localized: "The recording was recovered and saved to \(saved.path)."))
        }
    }

    private func recoverUserRecording(_ candidate: InterruptedRecording, defaults: UserDefaults,
                                      notify: @MainActor (String, String) -> Void) async {
        guard let (interrupted, claim) = candidate.claim(defaults: defaults) else { return }
        defer { withExtendedLifetime(claim) {} }
        let url = interrupted.videoURL
        guard interrupted.isCurrent else { return }
        if let id = interrupted.entryID, settings.historyEnabled {
            // An earlier insert may have committed just before a crash.
            guard let exists = try? historyCoordinator?.containsRecording(id) else { return }
            if exists {
                interrupted.finishUserRecovery(defaults: defaults)
                return
            }
        }
        let media: RecoveredMedia
        do {
            guard let inspected = try await Self.inspectRecording(interrupted) else {
                interrupted.finishUserRecovery(defaults: defaults)
                return
            }
            media = inspected
        } catch { return }
        guard interrupted.isCurrent else { return }
        let size = interrupted.recordingAreaSize ?? .zero
        let result = RecordingResult(fileURL: url, duration: media.duration, format: interrupted.format, size: size)
        let id = UUID()
        let receipt: DeliveryFileSnapshot
        do {
            if let exported = interrupted.exportedFile, exported.currentURL != nil {
                receipt = exported
            } else {
                let card = makeRecordingCard(result, thumbnail: nil, pixels: media.pixels, profile: interrupted.profile)
                let destination = settings.exportLocation.appendingPathComponent(card.fileName)
                receipt = try await card.saveFile(to: destination)
            }
            guard interrupted.recordExport(receipt, entryID: id, defaults: defaults),
                  media.tracksMatch(interrupted) else { return }
            if !settings.historyEnabled, media.camera != nil || media.cursor != nil {
                try await saveRecoveredProject(interrupted, media: media, alongside: receipt.url)
            }
        } catch {
            notify(String(localized: "Couldn't save recording"), Self.deliveryError(error))
            return
        }
        if settings.historyEnabled {
            let info = HistoryRecordingInfo(profile: interrupted.profile, showsCursor: interrupted.showsCursor ?? true,
                                            recordingAreaWidth: size.width, recordingAreaHeight: size.height)
            guard await saveRecordingToHistory(
                url: url, format: interrupted.format, entryID: id, cursorTelemetryURL: media.cursor,
                cameraVideoURL: media.camera, info: info, recovering: true
            )?.value != nil else {
                notify(String(localized: "Couldn't save recording"),
                       String(localized: "The recording couldn’t be saved to History. The file is still here. Reopen Capso to recover it."))
                return
            }
        }
        guard let savedURL = receipt.currentURL else { return }
        interrupted.finishUserRecovery(defaults: defaults)
        notify(String(localized: "Recording recovered"),
               String(localized: "Capso quit unexpectedly during a recording. What was captured has been saved to \(savedURL.deletingLastPathComponent().path)."))
    }

    /// A flat MP4 or GIF cannot keep separate camera and pointer tracks when History is off.
    private func saveRecoveredProject(_ recording: InterruptedRecording, media: RecoveredMedia,
                                      alongside movie: URL) async throws {
        let project = InitialRecordingProject(
            video: recording.videoURL, cursor: media.cursor, camera: media.camera,
            showsCursor: recording.showsCursor ?? true, area: recording.recordingAreaSize ?? .zero,
            profile: recording.profile, settings: settings
        ).makeProject(duration: media.duration, pixels: media.pixels)
        let manifest = CapsoProjectManifest(
            outputFormat: movie.pathExtension,
            exportQualityRawValue: (recording.profile?.exportQuality ?? settings.exportQuality).rawValue,
            videoCodecRawValue: settings.videoExportCodec.rawValue, project: project
        )
        try await Task.detached(priority: .utility) {
            let target = movie.deletingPathExtension().appendingPathExtension(CapsoProjectBundle.fileExtension)
            let staged = movie.deletingLastPathComponent().appendingPathComponent(".capso-recovery-\(UUID())")
            let fm = FileManager.default
            try CapsoProjectBundle.saveBundle(manifest, to: staged)
            defer { try? fm.removeItem(at: staged) }
            let saved = try CapsoProjectBundle.loadBundle(at: staged).project
            guard recording.isCurrent, media.tracksMatch(recording),
                  project.cameraVideoURL == nil || saved.cameraVideoURL != nil,
                  project.cursorTelemetryURL == nil || saved.cursorTelemetryURL != nil else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            try writeUniqueRecording(to: target) { try fm.moveItem(at: staged, to: $0) }
        }.value
    }

    private func showRecordingCopyFailureAlert(format: RecordingKit.RecordingFormat) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn't copy recording")
        let kind = format == .gif ? String(localized: "GIF") : String(localized: "video")
        alert.informativeText = String(localized: "Copying the \(kind) to the clipboard failed. Try Copy from History, or export it again from the editor.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    func openEditor(
        tempURL: URL,
        cursorTelemetryURL: URL?,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool,
        recordingAreaSize: CGSize,
        outputFormat: EditorOutputFormat,
        profile: RecordingProfile? = nil,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget? = nil,
        on screen: NSScreen? = nil
    ) {
        guard let movie = DeliveryFileSnapshot(tempURL) else { return }
        let cursor = cursorTelemetryURL.flatMap(DeliveryFileSnapshot.init)
        let camera = cameraVideoURL.flatMap(DeliveryFileSnapshot.init)
        Task {
            let asset = AVURLAsset(url: tempURL)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            let naturalSize = (try? await tracks?.first?.load(.naturalSize)) ?? .zero

            guard movie.currentURL != nil else { return }
            let project = InitialRecordingProject(
                video: tempURL, cursor: cursor?.currentURL, camera: camera?.currentURL, showsCursor: showsCursor,
                area: recordingAreaSize, profile: profile, settings: settings
            ).makeProject(duration: duration, pixels: naturalSize)
            presentEditor(
                project: project,
                outputFormat: outputFormat,
                quality: profile?.exportQuality ?? settings.exportQuality,
                codec: settings.videoExportCodec,
                persistenceTarget: persistenceTarget,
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
        on screen: NSScreen? = nil
    ) {
        if let persistenceTarget, focusEditor(savingTo: persistenceTarget.url) { return }
        let coordinator = EditorCoordinator(
            project: project,
            outputFormat: outputFormat,
            initialQuality: quality,
            initialCodec: codec,
            persistenceTarget: persistenceTarget
        )
        let window = RecordingEditorWindow(coordinator: coordinator)
        coordinator.isProjectOpenElsewhere = { [weak self, weak coordinator] url in
            self?.editor(savingTo: url, excluding: coordinator) != nil
        }
        window.onClosed = { [weak self] closed in
            self?.editorWindows.removeAll { $0 === closed }
        }
        editorWindows.append(window)
        window.showCentered(on: screen)
    }

    private func presentEditor(
        restoring manifest: CapsoProjectManifest,
        persistenceTarget: EditorCoordinator.ProjectPersistenceTarget
    ) {
        presentEditor(
            project: manifest.project,
            outputFormat: manifest.outputFormat == EditorOutputFormat.gif.fileExtension ? .gif : .mp4,
            quality: manifest.exportQualityRawValue.flatMap(ExportQuality.init) ?? settings.exportQuality,
            codec: manifest.videoCodecRawValue.flatMap(VideoCodec.init) ?? settings.videoExportCodec,
            persistenceTarget: persistenceTarget
        )
    }

    private func editor(savingTo url: URL, excluding owner: EditorCoordinator? = nil) -> RecordingEditorWindow? {
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        return editorWindows.first { window in
            guard window.coordinator !== owner, let target = window.coordinator.persistenceTarget else { return false }
            let current = target.url.standardizedFileURL.resolvingSymlinksInPath()
            if current.path == destination.path { return true }
            // Different spellings may still name the same package on a case-insensitive volume.
            guard let id = try? current.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
                  let other = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            else { return false }
            return id.isEqual(other)
        }
    }

    /// Two editors saving to the same place would overwrite each other's edits.
    private func focusEditor(savingTo url: URL) -> Bool {
        guard let editorWindow = editor(savingTo: url) else { return false }
        NSApp.activate(ignoringOtherApps: true)
        editorWindow.makeKeyAndOrderFront(nil)
        return true
    }

    static func completion(for profile: RecordingProfile?, hasCameraTrack: Bool) -> RecordingCompletion {
        // Only the editor can composite a separately recorded camera.
        hasCameraTrack ? .editor : profile?.completion ?? .preview
    }

    func finishRecording(_ card: RecordingCard, completion: RecordingCompletion, profile: RecordingProfile?,
                         entryID: UUID, screen: NSScreen?, pending: InterruptedRecording? = nil,
                         historyTask: Task<URL?, Never>? = nil, edit: @escaping (NSScreen?) -> Void) async {
        guard let captureCoordinator else {
            edit(screen)
            return
        }
        switch completion {
        case .editor:
            startAutomaticUploadIfNeeded(format: card.format, entryID: entryID, profile: profile,
                                         copy: card.automaticCopy) { try await card.file() }
            if let copy = card.automaticCopy {
                Task {
                    let copied = await copy.value
                    if !copied { showRecordingCopyFailureAlert(format: card.format) }
                }
            }
            edit(screen)
        case .preview:
            presentRecordingCard(card, entryID: entryID, screen: screen, edit: edit)
        case .save:
            let defaults = recoveryDefaults
            let retry = pending ?? card.original.flatMap {
                InterruptedRecording.retainForDelivery($0, format: card.format, profile: profile,
                                                       entryID: entryID, defaults: defaults)
            }
            if let retry {
                let delivered = card.onDelivered
                card.onDelivered = {
                    retry.finishUserRecovery(keepingFiles: true, defaults: defaults)
                    delivered?()
                }
                if let historyTask {
                    Task {
                        if await historyTask.value != nil {
                            retry.finishUserRecovery(keepingFiles: true, defaults: defaults)
                        }
                    }
                }
            }
            let destination = settings.exportLocation.appendingPathComponent(card.fileName)
            do {
                let saved = try await card.save(to: destination, replacing: false)
                card.onDelivered?()
                let copied = await card.automaticCopy?.value
                startAutomaticUploadIfNeeded(url: saved, format: card.format, entryID: entryID, profile: profile)
                captureCoordinator.showToast(String(localized: "Saved"), screen: screen)
                if copied == false { showRecordingCopyFailureAlert(format: card.format) }
            } catch {
                let window = presentRecordingCard(card, entryID: entryID, screen: screen,
                                                  failure: Self.deliveryError(error), edit: edit)
                window?.onDismissedUnused = card.onDelivered
            }
        }
    }

    func makeRecordingCard(_ result: RecordingResult, thumbnail: CGImage?, pixels: CGSize,
                           profile: RecordingProfile?, cursor: DeliveryFileSnapshot? = nil,
                           camera: DeliveryFileSnapshot? = nil) -> RecordingCard {
        let quality = profile?.exportQuality ?? settings.exportQuality
        let codec = settings.videoExportCodec
        let tracks = [cursor, camera].compactMap { $0 }
        let initial = tracks.isEmpty ? nil : InitialRecordingProject(
            video: result.fileURL, cursor: cursor?.url, camera: camera?.url, showsCursor: result.showsCursorInEditor,
            area: result.size, profile: profile, settings: settings
        )
        return RecordingCard(
            source: result.fileURL, original: result.sourceFile, tracks: tracks, format: result.format,
            duration: VideoThumbnail.formattedDuration(result.duration),
            size: pixels, thumbnail: thumbnail
        ) { destination, progress in
            let format: ExportFormat = result.format == .gif ? .gif : .mp4
            if let initial {
                let project = try await initial.load()
                return try await RecordingProjectExporter(project: project).export(
                    format: format, quality: quality, codec: codec, destination: destination,
                    progress: progress, status: { progress($0.fractionCompleted) }
                )
            }
            let options = ExportOptions(format: format, quality: quality, codec: codec, destination: destination,
                                        gifFrameRate: profile?.gifFrameRate)
            return try await VideoExporter.export(source: result.fileURL, options: options, progress: progress)
        }
    }

    @discardableResult
    func presentRecordingCard(_ card: RecordingCard, entryID: UUID, screen: NSScreen?,
                              failure: String? = nil, edit: @escaping (NSScreen?) -> Void) -> QuickAccessWindow? {
        guard let captureCoordinator else { return nil }
        let window = captureCoordinator.showRecordingQuickAccess(card, entryID: entryID, screen: screen, onEdit: edit)
        window.onCopy = { [weak self, weak window] in
            guard let self, let window, window.delivery.begin(.copy) else { return }
            self.deliver(card, from: window, savingTo: nil)
        }
        window.onSave = { [weak self, weak window] in
            guard let self, let window, window.delivery.begin(.save) else { return }
            let url = self.settings.exportLocation.appendingPathComponent(card.fileName)
            self.deliver(card, from: window, savingTo: url)
        }
        window.onSaveAs = { [weak self, weak window] in
            guard let self, let window, !SavePanelPresentation.isPresenting,
                  window.delivery.begin(.saveAs) else { return }
            window.suspendAutoDismiss()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [card.format == .gif ? .gif : .mpeg4Movie]
            panel.nameFieldStringValue = card.fileName
            panel.canCreateDirectories = true
            SavePanelPresentation.present(panel) { [weak self, weak window] url in
                guard let self, let window else { return }
                guard let url else {
                    window.delivery.cancelSaveAs()
                    window.resumeAutoDismiss()
                    return
                }
                self.deliver(card, from: window, savingTo: url, replacing: true)
            }
        }
        if let failure {
            window.delivery.fail(failure) { [weak window] in window?.onSave?() }
        } else {
            prepareRecordingForDrag(card, window: window)
        }
        return window
    }

    private func prepareRecordingForDrag(_ card: RecordingCard, window: QuickAccessWindow) {
        Task { [weak window, weak self] in
            do {
                if let copy = card.automaticCopy {
                    guard await copy.value else {
                        if let window, !window.delivery.holdsCard {
                            window.delivery.fail(String(localized: "Couldn't copy recording")) { [weak window] in window?.onCopy?() }
                        }
                        return
                    }
                } else {
                    _ = try await card.file()
                }
                window?.refreshAutoDismissAfterInteraction()
            } catch {
                guard let window, !window.delivery.holdsCard else { return }
                window.delivery.fail(Self.deliveryError(error)) { [weak self, weak window] in
                    guard let window else { return }
                    window.delivery.clear()
                    self?.prepareRecordingForDrag(card, window: window)
                }
            }
        }
    }

    private func deliver(_ card: RecordingCard, from window: QuickAccessWindow,
                         savingTo destination: URL?, replacing: Bool = false) {
        Task {
            do {
                if let destination {
                    try await card.save(to: destination, replacing: replacing)
                } else {
                    _ = await card.automaticCopy?.value
                    try await card.copy()
                }
                card.onDelivered?()
                captureCoordinator?.finishDelivery(
                    of: window, message: destination == nil ? String(localized: "Copied") : String(localized: "Saved")
                )
            } catch {
                window.delivery.fail(Self.deliveryError(error)) { [weak window] in
                    guard let window else { return }
                    if replacing { window.onSaveAs?() }
                    else if destination != nil { window.onSave?() }
                    else { window.onCopy?() }
                }
            }
        }
    }

    static func deliveryError(_ error: Error) -> String {
        guard let export = error as? ExportError else { return error.localizedDescription }
        switch export {
        case .sourceFileNotFound: return String(localized: "The recording file is missing.")
        case .exportSessionFailed(let reason): return reason
        case .frameExtractionFailed: return String(localized: "Couldn’t read the video frames.")
        case .gifCreationFailed: return String(localized: "Couldn’t create the GIF.")
        case .cancelled: return String(localized: "Export cancelled.")
        }
    }

    // MARK: - UI Helpers

    private func dismissOverlay() {
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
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
        let telemetry = CursorTelemetry(recordingRect: globalRect) { file in
            Task { @MainActor in InterruptedRecording.trackWritten(file) }
        }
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
        if inProgressTelemetryURL != nil { cursorTelemetry?.recoveryFile?.removeIfCurrent() }
        cursorTelemetry = nil
        inProgressTelemetryURL = nil
    }

    private func stopCursorTelemetry(keepForRecovery: Bool) -> DeliveryFileSnapshot? {
        guard let telemetry = cursorTelemetry else { return nil }
        telemetry.stop()
        defer { discardCursorTelemetry() }
        if keepForRecovery, let url = inProgressTelemetryURL {
            let file = (try? telemetry.saveForRecovery(to: url)) ?? telemetry.recoveryFile
            if let file { InterruptedRecording.trackWritten(file, defaults: recoveryDefaults) }
            inProgressTelemetryURL = nil
            return file
        }

        let recordingsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Capso/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let telemetryURL = recordingsDir.appendingPathComponent("\(UUID().uuidString).cursor.json")
        do {
            try telemetry.save(to: telemetryURL)
            return DeliveryFileSnapshot(telemetryURL)
        } catch {
            return nil
        }
    }

    private func showRecordingControls() {
        guard let screen = selectedScreen,
              let recordingFrame = appKitRecordingFrame() else { return }

        controlsWindow = RecordingControlsWindow(
            recordingFrame: recordingFrame,
            screen: screen,
            recorder: recorder,
            onStop: { [weak self] in self?.stopRecording() },
            onRestart: { [weak self] in self?.restartRecording() },
            onDelete: { [weak self] in self?.confirmDeleteRecording() }
        )
        controlsWindow?.show()
    }

    private func showBorder() {
        guard let screen = selectedScreen,
              let recordingFrame = appKitRecordingFrame() else { return }
        // Expand the border frame outward by the border width (3pt) so the
        // border is drawn entirely OUTSIDE the capture area. This prevents
        // ScreenCaptureKit from capturing the red border in the recording.
        let borderInset: CGFloat = 3
        let borderFrame = recordingFrame.insetBy(dx: -borderInset, dy: -borderInset)
        borderWindow = RecordingBorderWindow(frame: borderFrame, screen: screen)
        borderWindow?.show()
    }

    private func showCameraPiP(restorationState: CameraPiPRestorationState? = nil) {
        // Close existing PiP first to prevent duplicates
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil

        cameraPiPWindow = CameraPiPWindow(
            cameraManager: cameraManager,
            settings: settings,
            recordingFrame: appKitRecordingFrame(),
            restorationState: restorationState
        )
        cameraPiPWindow?.show()
    }

    private func showCameraPermissionDeniedAlert() {
        let shouldRestoreToolbar = toolbarWindow?.isVisible == true
        toolbarWindow?.orderOut(nil)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Camera Access Needed")
        alert.informativeText = String(localized: "Camera access is turned off. Enable Capso in System Settings > Privacy & Security > Camera, then try again.")
        alert.addButton(withTitle: String(localized: "Open Camera Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .screenSaver + 2

        let response = alert.runModal()
        if shouldRestoreToolbar {
            toolbarWindow?.show()
        }
        guard response == .alertFirstButtonReturn,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func hideRecordingUI() {
        finishingUserRecording = false
        stopClickHighlight()
        stopKeyPressOverlay()
        discardCursorTelemetry()
        // Does nothing once the camera video was finished.
        cameraManager.discardRecording()
        controlsWindow?.close()
        controlsWindow = nil
        desktopIconsCover?.setHiddenForRecording(false)
        dismissAudioWarning()
        borderWindow?.hide()
        borderWindow = nil
        // Force PiP window off screen before closing
        cameraPiPWindow?.orderOut(nil)
        cameraPiPWindow?.close()
        cameraPiPWindow = nil
        cameraManager.stop()
    }

    @discardableResult
    private func saveRecordingToHistory(
        url: URL,
        format: RecordingKit.RecordingFormat,
        entryID: UUID,
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        info: HistoryRecordingInfo? = nil,
        recovering: Bool = false
    ) -> Task<URL?, Never>? {
        let mode: HistoryCaptureMode = format == .gif ? .gif : .recording
        return historyCoordinator?.enqueueRecording(
            url: url,
            mode: mode,
            entryID: entryID,
            cursorTelemetryURL: cursorTelemetryURL,
            cameraVideoURL: cameraVideoURL,
            info: info,
            agentSource: nil,
            recovering: recovering
        )
    }

    func flushHistoryEdits(at url: URL) -> Bool {
        guard let editorCoordinator = editor(savingTo: url)?.coordinator else { return true }
        editorCoordinator.endEditTransaction()
        return editorCoordinator.flushPendingProjectSave()
    }

    /// Reopens a recording saved in history in the editor, with its earlier edits.
    func openEditor(for source: HistoryRecordingSource) {
        let manifestURL = source.projectManifestURL
        guard !focusEditor(savingTo: manifestURL) else { return }

        var persistenceTarget: EditorCoordinator.ProjectPersistenceTarget? = .historyManifest(manifestURL)
        if source.hasSavedProject {
            do {
                let manifest = try CapsoProjectBundle.loadManifest(
                    from: manifestURL,
                    rebindingVideoURL: source.videoURL,
                    cursorTelemetryURL: source.cursorTelemetryURL,
                    cameraVideoURL: source.cameraVideoURL
                )
                presentEditor(restoring: manifest, persistenceTarget: .historyManifest(manifestURL))
                return
            } catch {
                NSLog("[Capso] Couldn't restore saved project: %@", String(describing: error))
                if !source.setAsideSavedProject() { persistenceTarget = nil }
            }
        }

        openEditor(
            tempURL: source.videoURL,
            cursorTelemetryURL: source.cursorTelemetryURL,
            cameraVideoURL: source.cameraVideoURL,
            showsCursor: source.showsCursor,
            recordingAreaSize: source.recordingAreaSize,
            outputFormat: source.mode == .gif ? .gif : .mp4,
            profile: source.info?.profile,
            persistenceTarget: persistenceTarget
        )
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

    func startAutomaticUploadIfNeeded(
        url: URL,
        format: RecordingKit.RecordingFormat,
        entryID: UUID,
        profile: RecordingProfile? = nil
    ) {
        startAutomaticUploadIfNeeded(format: format, entryID: entryID, profile: profile, copy: nil) { url }
    }

    private func startAutomaticUploadIfNeeded(
        format: RecordingKit.RecordingFormat, entryID: UUID, profile: RecordingProfile?,
        copy: Task<Bool, Never>?, source: @escaping @Sendable () async throws -> URL
    ) {
        guard settings.cloudShareAutoUploadEnabled,
              let historyCoordinator,
              historyCoordinator.shareCoordinator != nil else {
            return
        }

        let mode: HistoryCaptureMode = format == .gif ? .gif : .recording
        let handle = historyCoordinator.recordingUploadHandle(for: entryID, version: "raw")
        guard handle.activity == nil else { return }
        let sourceTask = Task.detached(priority: .utility) { () throws -> (UploadStaging, URL)? in
            // The card owns its render until the staging directory has a link or copy.
            defer { withExtendedLifetime(source) {} }
            let url = try await source()
            guard let staging = try? UploadStaging() else { return nil }
            let stagedURL = staging.directory.appending(path: "source").appendingPathExtension(url.pathExtension)
            do {
                try FileManager.default.linkItem(at: url, to: stagedURL)
            } catch {
                do { try FileManager.default.copyItem(at: url, to: stagedURL) }
                catch { return nil }
            }
            return (staging, stagedURL)
        }
        handle.start { activity in
            do {
                guard let (staging, stagedURL) = try await sourceTask.value else {
                    throw ShareError.unknown(String(localized: "Couldn't prepare recording for upload."))
                }
                defer { withExtendedLifetime(staging) {} }
                try Task.checkCancellation()
                let link = try await historyCoordinator.uploadRecording(
                    url: stagedURL, mode: mode, entryID: entryID, profile: profile, progress: activity.report,
                    waitForCopy: { _ = await copy?.value }
                )
                CaptureCoordinator.postNotification(
                    title: String(localized: "Cloud share ready"),
                    body: String(localized: "Link copied to clipboard.")
                )
                return link
            } catch {
                if let message = CaptureCoordinator.uploadFailureMessage(error) {
                    CaptureCoordinator.postNotification(title: String(localized: "Cloud share failed"), body: message)
                }
                throw error
            }
        }
    }
}

/// The editor and history must start with the same tracks even before the first edit is saved.
struct InitialRecordingProject: Sendable {
    let video: URL
    let cursor: URL?
    let camera: URL?
    let showsCursor: Bool
    let area: CGSize
    let gifFrameRate: Int?
    let cameraOverlay: CameraOverlayStyle

    init(video: URL, cursor: URL?, camera: URL?, showsCursor: Bool, area: CGSize,
         profile: RecordingProfile?, settings: AppSettings) {
        self.video = video
        self.cursor = cursor
        self.camera = camera
        self.showsCursor = showsCursor
        self.area = area
        gifFrameRate = profile?.gifFrameRate
        cameraOverlay = CameraOverlayStyle(cameraShape: settings.cameraShape, mirrored: settings.cameraMirror,
                                           enabled: camera != nil)
    }

    func load() async throws -> RecordingProject {
        guard let (duration, pixels) = try await RecordingCoordinator.inspectMovie(video) else {
            throw RecordingDeliveryError.missing
        }
        return makeProject(duration: duration, pixels: pixels)
    }

    func makeProject(duration: Double, pixels: CGSize) -> RecordingProject {
        var project = RecordingProject(
            sourceVideoURL: video, cursorTelemetryURL: cursor, cameraVideoURL: camera,
            showsCursor: showsCursor, videoDuration: duration, videoSize: pixels,
            recordingAreaSize: area == .zero ? pixels : area, cameraOverlay: cameraOverlay
        )
        project.gifFrameRate = gifFrameRate
        return project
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
