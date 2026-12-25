// App/Sources/Recording/RecordingCockpitPanel.swift
import AppKit
import CameraKit
import CaptureKit
import KeyboardShortcuts
import Observation
import RecordingKit
import SharedKit
import SwiftUI

struct RecordingCockpitWarningAction {
    let title: String
    let isProminent: Bool
    let perform: () -> Void
}

@MainActor
@Observable
final class RecordingCockpitState {
    enum Phase: Equatable {
        case setup
        case preflighting
        case countdown
        case starting
        case active
        case paused
    }

    struct MarkerPill: Equatable {
        let index: Int
        let timestamp: TimeInterval
    }

    struct WarningBanner: Identifiable {
        let id = UUID()
        let message: String
        let actions: [RecordingCockpitWarningAction]

        /// Secondary/dismiss actions on the left, primary/destructive action on the right.
        var orderedActions: [RecordingCockpitWarningAction] {
            actions.filter { !$0.isProminent } + actions.filter { $0.isProminent }
        }
    }

    struct DiscardPrompt: Equatable {
        let action: RecordingCoordinator.DiscardAction
        let title: String
        let detail: String
        let confirmTitle: String
        let cancelTitle: String

        static func make(for action: RecordingCoordinator.DiscardAction) -> DiscardPrompt {
            DiscardPrompt(
                action: action,
                title: action == .restart
                    ? String(localized: "Discard and restart recording?")
                    : String(localized: "Delete this recording?"),
                detail: action == .restart
                    ? String(localized: "This recording will be discarded when the new recording starts.")
                    : String(localized: "The current recording will be permanently discarded."),
                confirmTitle: action == .restart
                    ? String(localized: "Restart")
                    : String(localized: "Delete"),
                cancelTitle: String(localized: "Cancel")
            )
        }
    }

    var phase: Phase
    let toolbarState: RecordingToolbarState
    var selectionMode: RecordingSelectionMode
    var canUseLastArea: Bool
    var activeMarker: MarkerPill?
    var activeWarning: WarningBanner?
    var pendingDiscard: DiscardPrompt?
    @ObservationIgnored var onConfirmDiscard: (() -> Void)?
    @ObservationIgnored var onCancelDiscard: (() -> Void)?

    var isActionControlsDisabled: Bool {
        phase == .preflighting || phase == .countdown || phase == .starting
    }

    init(
        phase: Phase = .setup,
        toolbarState: RecordingToolbarState,
        selectionMode: RecordingSelectionMode = .area,
        canUseLastArea: Bool = false
    ) {
        self.phase = phase
        self.toolbarState = toolbarState
        self.selectionMode = selectionMode
        self.canUseLastArea = canUseLastArea
    }
}

/// Unified Always-Dark HUD Glass recording cockpit hosting both pre-recording setup
/// (`<= 560 pt`) and active recording controls (`<= 400 pt` base) plus in-panel
/// trailing horizontal silence warnings (`0 pt` vertical shift so flush-docked
/// `TeleprompterWindow` stays completely stationary).
@MainActor
final class RecordingCockpitPanel: NSPanel {
    let state: RecordingCockpitState
    var toolbarState: RecordingToolbarState { state.toolbarState }

    var onFrameDidChange: ((CGRect) -> Void)?
    let onPauseForTesting: () -> Void
    let onResumeForTesting: () -> Void

    private let targetScreen: NSScreen
    private let onCancelAction: () -> Void
    private let onRecordAction: (RecordingRequest) -> Void
    private let hostingView: NSHostingView<RecordingCockpitView>
    private var markerDismissTask: Task<Void, Never>?
    private var isApplyingProgrammaticFrame = false
    private var moveObserver: NSObjectProtocol?

    override var canBecomeKey: Bool { state.phase == .setup }
    override var canBecomeMain: Bool { false }

    init(
        phase: RecordingCockpitState.Phase = .setup,
        selectionMode: RecordingSelectionMode = .area,
        canUseLastArea: Bool = false,
        selectionRect: CGRect = .zero,
        windowSize: CGSize? = nil,
        screen: NSScreen,
        settings: AppSettings,
        recorder: ScreenRecorder,
        isCameraOnly: Bool = false,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        teleprompterEnabled: Bool = false,
        initialDraft: RecordingToolbarDraft? = nil,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        onSelectMode: @escaping (RecordingSelectionMode) -> Void = { _ in },
        onRecord: @escaping (RecordingRequest) -> Void = { _ in },
        onCameraToggled: @escaping (Bool, String?) async -> Bool = { _, _ in false },
        onChangeArea: @escaping () -> Void = {},
        onCancel: @escaping () -> Void = {},
        onCameraSettingsChanged: @escaping () -> Void = {},
        onToggleTeleprompter: @escaping () -> Void = {},
        onStop: @escaping () -> Void = {},
        onPause: @escaping () -> Void = {},
        onResume: @escaping () -> Void = {},
        onRestart: @escaping () -> Void = {},
        onDelete: @escaping () -> Void = {},
        onAddMarker: @escaping () -> Void = {}
    ) {
        let toolbarState = RecordingToolbarState(
            settings: settings,
            sourceSize: windowSize ?? selectionRect.size,
            isCameraOnly: isCameraOnly,
            initialCameraEnabled: initialCameraEnabled,
            initialCameraDeviceID: initialCameraDeviceID,
            teleprompterEnabled: teleprompterEnabled,
            initialDraft: initialDraft,
            deviceCatalog: deviceCatalog
        )
        let cockpitState = RecordingCockpitState(
            phase: phase,
            toolbarState: toolbarState,
            selectionMode: selectionMode,
            canUseLastArea: canUseLastArea
        )
        self.state = cockpitState
        self.targetScreen = screen
        self.onCancelAction = onCancel
        self.onRecordAction = onRecord
        self.onPauseForTesting = onPause
        self.onResumeForTesting = onResume

        let rootView = RecordingCockpitView(
            displayScale: screen.backingScaleFactor,
            settings: settings,
            recorder: recorder,
            deviceCatalog: deviceCatalog,
            state: cockpitState,
            onSelectMode: onSelectMode,
            onRecord: onRecord,
            onCameraToggled: onCameraToggled,
            onChangeArea: onChangeArea,
            onCancel: onCancel,
            onCameraSettingsChanged: onCameraSettingsChanged,
            onToggleTeleprompter: onToggleTeleprompter,
            onStop: onStop,
            onPause: onPause,
            onResume: onResume,
            onRestart: onRestart,
            onDelete: onDelete,
            onAddMarker: onAddMarker
        )
        let host = NSHostingView(rootView: rootView)
        self.hostingView = host

        let initialWidth: CGFloat = (phase == .setup || phase == .preflighting)
            ? RecordingCockpitLayout.maxSetupWidth
            : RecordingCockpitLayout.maxActiveWidth
        let initialFrame = RecordingCockpitLayout.topCenterFrame(
            panelSize: CGSize(width: initialWidth, height: RecordingCockpitLayout.barHeight),
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        applyCapsoTier(.darkHUD)
        level = Self.windowLevel(for: phase)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        installContent(host)
        resizeToFitContent(recenterTop: true)

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isApplyingProgrammaticFrame else { return }
                self.onFrameDidChange?(self.frame)
            }
        }
    }

    private static func windowLevel(for phase: RecordingCockpitState.Phase) -> NSWindow.Level {
        switch phase {
        case .setup, .preflighting:
            OverlayWindowLevel.stageCanvas
        case .countdown, .starting, .active, .paused:
            OverlayWindowLevel.recordingControls
        }
    }

    func show() {
        orderFrontRegardless()
        if state.phase == .setup {
            makeKey()
            makeFirstResponder(contentView)
        }
    }

    func setPhase(_ newPhase: RecordingCockpitState.Phase) {
        let previousPhase = state.phase
        state.phase = newPhase

        if newPhase != .setup, isKeyWindow {
            resignKey()
        }

        level = Self.windowLevel(for: newPhase)

        if newPhase == .setup {
            markerDismissTask?.cancel()
            markerDismissTask = nil
            state.activeMarker = nil
            state.activeWarning = nil
            state.pendingDiscard = nil
            state.onConfirmDiscard = nil
            state.onCancelDiscard = nil
        }

        resizeToFitContent(recenterTop: false)

        if newPhase == .setup, previousPhase != .setup, isVisible {
            orderFrontRegardless()
            makeKey()
            makeFirstResponder(contentView)
        }
    }

    func updateSelectionRect(_ selectionRect: CGRect, screen: NSScreen) {
        if state.toolbarState.sourceSize != selectionRect.size {
            state.toolbarState.sourceSize = selectionRect.size
        }
        if state.phase == .setup {
            resizeToFitContent(recenterTop: false)
        }
    }

    func setTeleprompterEnabled(_ enabled: Bool) {
        state.toolbarState.teleprompterEnabled = enabled
    }

    func setCameraSelection(enabled: Bool, deviceID: String?) {
        state.toolbarState.cameraEnabled = enabled
        state.toolbarState.selectedCameraID = deviceID
    }

    /// Flashes a transient inline yellow marker pill inside the single-row active strip (`0 pt` height change).
    func flashMarker(index: Int, timestamp: TimeInterval, duration: TimeInterval = 1.6) {
        markerDismissTask?.cancel()
        state.activeMarker = RecordingCockpitState.MarkerPill(index: index, timestamp: timestamp)
        resizeToFitContent(recenterTop: false)

        markerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else { return }
            self.state.activeMarker = nil
            self.resizeToFitContent(recenterTop: false)
            self.markerDismissTask = nil
        }
    }

    /// Shows an in-panel trailing horizontal silence/audio warning extension (`0 pt` vertical shift).
    func showWarning(message: String, actions: [RecordingCockpitWarningAction]) {
        state.activeWarning = RecordingCockpitState.WarningBanner(message: message, actions: actions)
        resizeToFitContent(recenterTop: false)
    }

    func dismissWarning() {
        guard state.activeWarning != nil else { return }
        state.activeWarning = nil
        resizeToFitContent(recenterTop: false)
    }

    /// Shows an inline single-row Discard / Restart confirmation inside the cockpit (`0 pt` vertical shift).
    func showDiscardConfirmation(
        for action: RecordingCoordinator.DiscardAction,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        state.pendingDiscard = RecordingCockpitState.DiscardPrompt.make(for: action)
        state.onConfirmDiscard = onConfirm
        state.onCancelDiscard = onCancel
        resizeToFitContent(recenterTop: false)
    }

    func dismissDiscardConfirmation() {
        guard state.pendingDiscard != nil else { return }
        state.pendingDiscard = nil
        state.onConfirmDiscard = nil
        state.onCancelDiscard = nil
        resizeToFitContent(recenterTop: false)
    }

    /// Resizes width cleanly while locking `frame.minY` (`0 pt` vertical shift) so docked
    /// `TeleprompterWindow`'s reading guide never shifts.
    func resizeToFitContent(recenterTop: Bool = false) {
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let screenRef = screen ?? targetScreen
        let visible = screenRef.visibleFrame

        let measuredWidth = ceil(fitting.width)
        let targetWidth: CGFloat
        switch state.phase {
        case .setup, .preflighting:
            targetWidth = min(RecordingCockpitLayout.maxSetupWidth, max(360, measuredWidth))
        case .countdown, .starting, .active, .paused:
            if state.activeWarning != nil || state.pendingDiscard != nil {
                targetWidth = max(320, measuredWidth)
            } else {
                targetWidth = min(RecordingCockpitLayout.maxActiveWidth, max(240, measuredWidth))
            }
        }

        let targetSize = CGSize(width: targetWidth, height: RecordingCockpitLayout.barHeight)
        let targetFrame: CGRect
        if recenterTop {
            targetFrame = RecordingCockpitLayout.topCenterFrame(
                panelSize: targetSize,
                screenFrame: screenRef.frame,
                visibleFrame: visible
            )
        } else {
            targetFrame = RecordingCockpitLayout.resizedCockpitFrame(
                currentFrame: frame,
                targetSize: targetSize,
                visibleFrame: visible,
                anchor: .center
            )
        }

        if frame != targetFrame {
            isApplyingProgrammaticFrame = true
            setFrame(targetFrame, display: true, animate: false)
            invalidateShadow()
            isApplyingProgrammaticFrame = false
            onFrameDidChange?(frame)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard state.phase == .setup else { return }
        if let textInput = firstResponder as? NSTextInputClient, textInput.hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 {
            if !event.isARepeat {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
                onCancelAction()
            }
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty || modifiers == .option {
            if state.toolbarState.canRecord, !event.isARepeat {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
                onRecordAction(state.toolbarState.request(forceGIF: modifiers == .option))
            }
            return
        }
        super.keyDown(with: event)
    }

    override func close() {
        markerDismissTask?.cancel()
        markerDismissTask = nil
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
            self.moveObserver = nil
        }
        state.activeMarker = nil
        state.activeWarning = nil
        state.pendingDiscard = nil
        state.onConfirmDiscard = nil
        state.onCancelDiscard = nil
        onFrameDidChange = nil
        super.close()
    }
}

// MARK: - SwiftUI Cockpit Surface

private struct RecordingCockpitView: View {
    let displayScale: CGFloat
    let settings: AppSettings
    let recorder: ScreenRecorder
    let deviceCatalog: CaptureDeviceCatalog
    @Bindable var state: RecordingCockpitState
    let onSelectMode: (RecordingSelectionMode) -> Void
    let onRecord: (RecordingRequest) -> Void
    let onCameraToggled: (Bool, String?) async -> Bool
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void
    let onToggleTeleprompter: () -> Void
    let onStop: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onRestart: () -> Void
    let onDelete: () -> Void
    let onAddMarker: () -> Void

    var body: some View {
        Group {
            switch state.phase {
            case .setup, .preflighting:
                RecordingToolbarView(
                    displayScale: displayScale,
                    settings: settings,
                    state: state.toolbarState,
                    deviceCatalog: deviceCatalog,
                    selectionMode: state.selectionMode,
                    canUseLastArea: state.canUseLastArea,
                    controlsDisabled: state.isActionControlsDisabled,
                    onRecord: onRecord,
                    onCameraToggled: onCameraToggled,
                    onSelectMode: onSelectMode,
                    onChangeArea: onChangeArea,
                    onCancel: onCancel,
                    onCameraSettingsChanged: onCameraSettingsChanged,
                    onToggleTeleprompter: onToggleTeleprompter
                )
            case .countdown, .starting, .active, .paused:
                RecordingActiveCockpitRow(
                    recorder: recorder,
                    state: state,
                    onStop: onStop,
                    onPause: onPause,
                    onResume: onResume,
                    onRestart: onRestart,
                    onDelete: onDelete,
                    onAddMarker: onAddMarker
                )
            }
        }
        .frame(height: RecordingCockpitLayout.barHeight)
        .capsoDarkHUDGlass(cornerRadius: 13, shadowRadius: 0, shadowY: 0)
    }
}

private struct RecordingElapsedTimeView: View {
    let recorder: ScreenRecorder

    var body: some View {
        Text(Self.formatSeconds(recorder.displayedElapsedSeconds))
            .font(.system(size: 13, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .monospacedDigit()
    }

    static func formatSeconds(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        if clamped >= 3600 {
            return String(format: "%02d:%02d:%02d", clamped / 3600, clamped / 60 % 60, clamped % 60)
        }
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}

private struct RecordingActiveCockpitRow: View {
    let recorder: ScreenRecorder
    @Bindable var state: RecordingCockpitState
    let onStop: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onRestart: () -> Void
    let onDelete: () -> Void
    let onAddMarker: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseOpacity: Double = 1.0
    @State private var markerShortcutDescription: String? =
        KeyboardShortcuts.getShortcut(for: .addRecordingMarker)?.description
    @State private var lastMarkerShortcutRawValue: String? =
        UserDefaults.standard.string(forKey: "KeyboardShortcuts_addRecordingMarker")

    private var isPaused: Bool {
        state.phase == .paused || recorder.state == .paused
    }

    private var isStartingOrCountdown: Bool {
        state.phase == .countdown || state.phase == .starting
    }

    private var actionsDisabled: Bool {
        state.isActionControlsDisabled || state.pendingDiscard != nil || recorder.state == .stopping
    }

    var body: some View {
        HStack(spacing: 6) {
            if let discard = state.pendingDiscard {
                inlineDiscardConfirm(discard)
            } else {
                activeControlsStrip
                if let warning = state.activeWarning {
                    sideDockedWarningExtension(warning)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: RecordingCockpitLayout.barHeight)
        .foregroundStyle(.white)
        .onAppear { startPulseIfNeeded() }
        .onChange(of: state.phase) { _, _ in startPulseIfNeeded() }
        .onChange(of: reduceMotion) { _, _ in startPulseIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let raw = UserDefaults.standard.string(forKey: "KeyboardShortcuts_addRecordingMarker")
            guard raw != lastMarkerShortcutRawValue else { return }
            lastMarkerShortcutRawValue = raw
            let updated = KeyboardShortcuts.getShortcut(for: .addRecordingMarker)?.description
            if updated != markerShortcutDescription {
                markerShortcutDescription = updated
            }
        }
    }

    private var activeControlsStrip: some View {
        HStack(spacing: 5) {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(CapsoPalette.recordActionRed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Stop recording"))
            .accessibilityLabel(String(localized: "Stop recording"))

            HStack(spacing: 5) {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 7, height: 7)
                    .opacity(isPaused || isStartingOrCountdown ? 1.0 : pulseOpacity)

                if isStartingOrCountdown {
                    Text("Starting…")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Text(verbatim: isPaused ? "PAUSED" : "REC")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(statusIndicatorColor)
                        .fixedSize()
                    RecordingElapsedTimeView(recorder: recorder)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)

            Button(action: isPaused ? onResume : onPause) {
                Image(systemName: isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isPaused ? CapsoPalette.playheadYellow : .white)
                    .frame(width: 28, height: 28)
                    .background(
                        isPaused ? CapsoPalette.playheadYellow.opacity(0.16) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isPaused ? String(localized: "Resume recording") : String(localized: "Pause recording"))
            .accessibilityLabel(isPaused ? String(localized: "Resume recording") : String(localized: "Pause recording"))

            markerControl

            Rectangle()
                .fill(Color.white.opacity(0.15))
                .frame(width: 1, height: 18)

            Button(action: onRestart) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Discard and restart recording…"))
            .accessibilityLabel(String(localized: "Discard and restart recording…"))

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Delete recording…"))
            .accessibilityLabel(String(localized: "Delete recording…"))
        }
        .disabled(actionsDisabled)
        .opacity(actionsDisabled ? 0.55 : 1.0)
    }

    @ViewBuilder
    private var markerControl: some View {
        if let marker = state.activeMarker {
            Button(action: onAddMarker) {
                HStack(spacing: 4) {
                    Image(systemName: "flag.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(verbatim: "M\(marker.index) · \(Self.formatMarkerTimestamp(marker.timestamp))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                }
                .foregroundStyle(CapsoPalette.playheadYellow)
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(CapsoPalette.playheadYellow.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(CapsoPalette.playheadYellow.opacity(0.45), lineWidth: 0.5)
                )
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Marker \(marker.index)"))
        } else {
            Button(action: onAddMarker) {
                Image(systemName: "flag.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CapsoPalette.playheadYellow)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(markerShortcutDescription.map { "\(String(localized: "Add marker")) (\($0))" } ?? String(localized: "Add marker"))
            .accessibilityLabel(String(localized: "Add marker"))
        }
    }

    private func sideDockedWarningExtension(_ warning: RecordingCockpitState.WarningBanner) -> some View {
        HStack(spacing: 6) {
            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(width: 1, height: 20)

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CapsoPalette.darkWarning)

            Text(warning.message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()

            ForEach(warning.orderedActions.indices, id: \.self) { index in
                let action = warning.orderedActions[index]
                Button(action.title, action: action.perform)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: action.isProminent ? .semibold : .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        action.isProminent ? CapsoPalette.recordActionRed : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .fixedSize()
            }
        }
        .padding(.leading, 2)
    }

    private func inlineDiscardConfirm(_ prompt: RecordingCockpitState.DiscardPrompt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(CapsoPalette.darkWarning)

            Text(prompt.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()

            Button(prompt.cancelTitle) {
                state.onCancelDiscard?()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()

            Button(prompt.confirmTitle) {
                state.onConfirmDiscard?()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(CapsoPalette.destructiveRed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()
        }
    }

    private var statusIndicatorColor: Color {
        if isStartingOrCountdown { return .white.opacity(0.55) }
        return isPaused ? CapsoPalette.playheadYellow : CapsoPalette.recordStatusCoral
    }

    private func startPulseIfNeeded() {
        if reduceMotion || isPaused || isStartingOrCountdown {
            pulseOpacity = 1.0
            return
        }
        pulseOpacity = 1.0
        withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
            pulseOpacity = 0.35
        }
    }

    private static func formatMarkerTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}
