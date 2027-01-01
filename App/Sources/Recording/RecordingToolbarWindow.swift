import AppKit
import Observation
import SwiftUI
import SharedKit

struct RecordingStartRequest {
    let profile: RecordingProfile
    let cameraEnabled: Bool
    let cameraID: String?
    let micEnabled: Bool
    let micID: String?
    let systemAudioEnabled: Bool
}

@Observable @MainActor
final class RecordingToolbarState {
    var cameraEnabled = false
    var selectedCameraID: String?
    var micEnabled = false
    var selectedMicID: String?
    var systemAudioEnabled: Bool
    var format: RecordingFormat
    private var video: RecordingProfile
    private var gif: RecordingProfile
    let settings: AppSettings
    let selectionSize: CGSize
    let scale: CGFloat

    init(settings: AppSettings, selectionSize: CGSize, scale: CGFloat) {
        self.settings = settings
        self.selectionSize = selectionSize
        self.scale = scale
        selectedMicID = settings.recordingMicDeviceID
        systemAudioEnabled = settings.recordingSystemAudioEnabled
        format = settings.recordingFormat
        video = settings.recordingProfile(for: .mp4)
        gif = settings.recordingProfile(for: .gif)
    }

    var profile: RecordingProfile {
        get { format == .mp4 ? video : gif }
        set {
            if newValue.format == .mp4 { video = newValue } else { gif = newValue }
        }
    }

    var outputSize: CGSize { profile.resolution.pixelSize(for: selectionSize, scale: scale) }
    var usesCamera: Bool { format == .mp4 && cameraEnabled }

    func request(forceGIF: Bool = false) -> RecordingStartRequest {
        let chosen = forceGIF ? gif : profile
        settings.setRecordingProfile(chosen)
        let video = chosen.format == .mp4
        if video { settings.recordingSystemAudioEnabled = systemAudioEnabled }
        return RecordingStartRequest(
            profile: chosen,
            cameraEnabled: video && cameraEnabled,
            cameraID: video && cameraEnabled ? selectedCameraID : nil,
            micEnabled: video && micEnabled,
            micID: video && micEnabled ? selectedMicID : nil,
            systemAudioEnabled: video && systemAudioEnabled
        )
    }
}

/// Floating toolbar shown after area or window selection, before recording starts.
@MainActor
final class RecordingToolbarWindow: NSPanel {
    private let onCancelAction: () -> Void
    private let onRecordAction: (RecordingStartRequest) -> Void
    let toolbarState: RecordingToolbarState

    init(
        selectionRect: CGRect,
        screen: NSScreen,
        settings: AppSettings,
        onRecord: @escaping (RecordingStartRequest) -> Void,
        onCameraToggled: @escaping (Bool, String?) async -> Bool,
        onChangeArea: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onCameraSettingsChanged: @escaping () -> Void
    ) {
        self.onCancelAction = onCancel
        self.onRecordAction = onRecord
        toolbarState = RecordingToolbarState(
            settings: settings, selectionSize: selectionRect.size, scale: screen.backingScaleFactor
        )
        let microphone = RecordingMicSelection.initial(settings: settings)
        toolbarState.micEnabled = microphone.enabled
        toolbarState.selectedMicID = microphone.deviceID
        let size = RecordingToolbarView.panelSize
        let frame = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let x = max(frame.minX, min(selectionRect.midX - size.width / 2, frame.maxX - size.width))
        let y = max(frame.minY, min(selectionRect.midY - size.height / 2, frame.maxY - size.height))
        super.init(
            contentRect: NSRect(origin: NSPoint(x: x, y: y), size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver + 1
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .transient]
        isMovableByWindowBackground = true
        sharingType = .none
        contentView = NSHostingView(rootView: RecordingToolbarWrapper(
            state: toolbarState, onRecord: onRecord, onCameraToggled: onCameraToggled,
            onChangeArea: onChangeArea, onCancel: onCancel, onCameraSettingsChanged: onCameraSettingsChanged
        ))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }

    override func keyDown(with event: NSEvent) {
        // AppKit can forward a key from another nonactivating panel to this responder.
        guard CaptureKeyboard.accepts(event.window, for: self) else { return }
        if event.keyCode == 53 {
            onCancelAction()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard modifiers.isEmpty || modifiers == .option else {
                super.keyDown(with: event)
                return
            }
            if !event.isARepeat { onRecordAction(toolbarState.request(forceGIF: modifiers == .option)) }
            return
        }
        super.keyDown(with: event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct RecordingToolbarWrapper: View {
    @Bindable var state: RecordingToolbarState
    let onRecord: (RecordingStartRequest) -> Void
    let onCameraToggled: (Bool, String?) async -> Bool
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void

    var body: some View {
        RecordingToolbarView(
            outputSize: state.outputSize,
            format: $state.format,
            profile: $state.profile,
            cameraEnabled: $state.cameraEnabled,
            selectedCameraID: $state.selectedCameraID,
            micEnabled: $state.micEnabled,
            selectedMicID: $state.selectedMicID,
            systemAudioEnabled: $state.systemAudioEnabled,
            settings: state.settings,
            onRecord: { onRecord(state.request()) },
            onChangeArea: onChangeArea,
            onCancel: onCancel,
            onCameraSettingsChanged: onCameraSettingsChanged
        )
        .onChange(of: state.usesCamera ? state.selectedCameraID : nil) { _, deviceID in
            updateCamera(deviceID: deviceID)
        }
        .onDisappear { cameraToggleTask?.cancel() }
    }

    @State private var cameraToggleTask: Task<Void, Never>?

    private func updateCamera(deviceID: String?) {
        cameraToggleTask?.cancel()
        cameraToggleTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let didApply = await onCameraToggled(deviceID != nil, deviceID)
            guard !Task.isCancelled else { return }
            if deviceID != nil && !didApply {
                state.cameraEnabled = false
                state.selectedCameraID = nil
            }
        }
    }
}
