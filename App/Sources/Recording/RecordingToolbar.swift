// App/Sources/Recording/RecordingToolbar.swift
import AVFoundation
import CameraKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI

import enum RecordingKit.RecordingVideoGeometry

struct RecordingRequest {
    let profile: RecordingProfile
    let completion: RecordingCompletion
    let cameraEnabled: Bool
    let cameraDeviceID: String?
    let micEnabled: Bool
    let microphoneDeviceID: String?
    let systemAudioEnabled: Bool
    let codec: VideoCodec

    init(
        profile: RecordingProfile,
        completion: RecordingCompletion,
        cameraEnabled: Bool,
        cameraDeviceID: String?,
        micEnabled: Bool,
        microphoneDeviceID: String?,
        systemAudioEnabled: Bool,
        codec: VideoCodec = .h264
    ) {
        self.profile = profile
        self.completion = completion
        self.cameraEnabled = cameraEnabled
        self.cameraDeviceID = cameraDeviceID
        self.micEnabled = micEnabled
        self.microphoneDeviceID = microphoneDeviceID
        self.systemAudioEnabled = systemAudioEnabled
        self.codec = codec
    }
}

struct RecordingToolbarDraft: Equatable {
    let videoProfile: RecordingProfile
    let gifProfile: RecordingProfile
    let format: RecordingFormat
    let codec: VideoCodec
    let completion: RecordingCompletion
    let systemAudioEnabled: Bool
    let micEnabled: Bool
    let selectedMicID: String?
    let userModifiedMicSelection: Bool
    let hasResolvedMicSelection: Bool
}

@Observable
@MainActor
final class RecordingToolbarState {
    private let settings: AppSettings
    private var video: RecordingProfile
    private var gif: RecordingProfile
    var sourceSize: CGSize
    var isCameraOnly: Bool
    let isHEVCSupported: Bool
    @ObservationIgnored private var nonCameraOnlyFormat: RecordingFormat
    @ObservationIgnored private var nonCameraOnlySystemAudioEnabled: Bool
    var format: RecordingFormat {
        didSet {
            if !isCameraOnly {
                nonCameraOnlyFormat = format
            }
        }
    }
    var codec: VideoCodec {
        didSet { settings.recordingVideoCodec = codec }
    }
    var completion: RecordingCompletion
    var cameraEnabled = false
    var selectedCameraID: String?
    var micEnabled: Bool
    var selectedMicID: String?
    var systemAudioEnabled: Bool {
        didSet {
            if !isCameraOnly {
                nonCameraOnlySystemAudioEnabled = systemAudioEnabled
            }
        }
    }
    var teleprompterEnabled: Bool = false
    @ObservationIgnored private var hasAppliedInitialMicCatalog = false
    @ObservationIgnored private var userModifiedMicSelection = false

    init(
        settings: AppSettings,
        sourceSize: CGSize = .zero,
        isCameraOnly: Bool = false,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        teleprompterEnabled: Bool = false,
        initialDraft: RecordingToolbarDraft? = nil,
        availableMicDeviceIDs: [String]? = nil,
        defaultMicDeviceID: String? = nil,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        isHEVCSupported: Bool = VideoCodec.hevc.isHardwareSupported
    ) {
        self.settings = settings
        self.sourceSize = sourceSize
        self.isCameraOnly = isCameraOnly
        self.isHEVCSupported = isHEVCSupported
        self.teleprompterEnabled = teleprompterEnabled
        video = initialDraft?.videoProfile ?? settings.recordingProfile(for: .mp4)
        gif = initialDraft?.gifProfile ?? settings.recordingProfile(for: .gif)
        let restoredFormat = initialDraft?.format ?? settings.recordingFormat
        nonCameraOnlyFormat = restoredFormat
        format = isCameraOnly ? .mp4 : restoredFormat
        let storedCodec = initialDraft?.codec ?? settings.recordingVideoCodec
        codec = (storedCodec == .hevc && !isHEVCSupported) ? .h264 : storedCodec
        completion = initialDraft?.completion ?? settings.recordingCompletion
        let restoredSystemAudio = initialDraft?.systemAudioEnabled ?? settings.recordingSystemAudioEnabled
        nonCameraOnlySystemAudioEnabled = restoredSystemAudio
        systemAudioEnabled = isCameraOnly ? false : restoredSystemAudio
        if initialCameraEnabled || (isCameraOnly && initialCameraDeviceID != nil) {
            cameraEnabled = true
            selectedCameraID = initialCameraDeviceID
        }
        let availableMics: [String]
        let defaultMic: String?
        let hasMicCatalogSnapshot: Bool
        if let availableMicDeviceIDs {
            availableMics = availableMicDeviceIDs
            defaultMic = defaultMicDeviceID
            hasMicCatalogSnapshot = true
        } else if let cached = deviceCatalog.cachedSnapshot() {
            availableMics = cached.microphones.map(\.id)
            defaultMic = defaultMicDeviceID ?? cached.defaultMicrophoneID
            hasMicCatalogSnapshot = true
            deviceCatalog.prewarm()
        } else {
            availableMics = []
            defaultMic = defaultMicDeviceID
            hasMicCatalogSnapshot = false
            deviceCatalog.prewarm()
        }
        // Only treat a Change Area draft's microphone state as authoritative if either the user
        // explicitly changed it or the initial device catalog had already resolved; otherwise a
        // cold-discovery placeholder must not override the user's saved microphone intent.
        let hasAuthoritativeDraftMic = initialDraft.map {
            $0.hasResolvedMicSelection || $0.userModifiedMicSelection
        } ?? false
        let micSourceEnabled = hasAuthoritativeDraftMic
            ? (initialDraft?.micEnabled ?? settings.recordingMicEnabled)
            : settings.recordingMicEnabled
        let micSourceDeviceID = hasAuthoritativeDraftMic
            ? initialDraft?.selectedMicID
            : settings.recordingMicDeviceID
        if let initialDraft, hasAuthoritativeDraftMic, !hasMicCatalogSnapshot {
            micEnabled = initialDraft.micEnabled
            selectedMicID = initialDraft.selectedMicID
        } else {
            let mic = RecordingMicSelection.restored(
                enabled: micSourceEnabled,
                storedDeviceID: micSourceDeviceID,
                availableDeviceIDs: availableMics,
                defaultDeviceID: defaultMic
            )
            micEnabled = mic.enabled
            selectedMicID = mic.deviceID
        }
        hasAppliedInitialMicCatalog = hasMicCatalogSnapshot || (initialDraft?.hasResolvedMicSelection == true)
        if let initialDraft, initialDraft.userModifiedMicSelection {
            userModifiedMicSelection = true
        }
    }

    func draftSnapshot() -> RecordingToolbarDraft {
        RecordingToolbarDraft(
            videoProfile: video,
            gifProfile: gif,
            format: isCameraOnly ? nonCameraOnlyFormat : format,
            codec: codec,
            completion: completion,
            systemAudioEnabled: isCameraOnly ? nonCameraOnlySystemAudioEnabled : systemAudioEnabled,
            micEnabled: micEnabled,
            selectedMicID: selectedMicID,
            userModifiedMicSelection: userModifiedMicSelection,
            hasResolvedMicSelection: hasAppliedInitialMicCatalog || userModifiedMicSelection
        )
    }

    func applyInitialDeviceSnapshotIfNeeded(_ snapshot: CaptureDeviceSnapshot) {
        guard !hasAppliedInitialMicCatalog, !userModifiedMicSelection else { return }
        hasAppliedInitialMicCatalog = true
        let mic = RecordingMicSelection.restored(
            enabled: settings.recordingMicEnabled,
            storedDeviceID: settings.recordingMicDeviceID,
            availableDeviceIDs: snapshot.microphones.map(\.id),
            defaultDeviceID: snapshot.defaultMicrophoneID
        )
        micEnabled = mic.enabled
        selectedMicID = mic.deviceID
    }

    func markUserModifiedMicSelection() {
        userModifiedMicSelection = true
    }

    var profile: RecordingProfile {
        get { format == .mp4 ? video : gif }
        set {
            if newValue.format == .mp4 { video = newValue } else { gif = newValue }
        }
    }

    var canRecord: Bool { !isCameraOnly || selectedCameraID != nil }

    /// Unplugging an input disarms this take without changing the saved preference.
    func removeDisconnectedInputs(microphoneIDs: [String], cameraIDs: [String]) {
        if microphoneIDs.isEmpty || selectedMicID.map({ !microphoneIDs.contains($0) }) == true {
            micEnabled = false
            selectedMicID = nil
        }
        if let selectedCameraID, !cameraIDs.contains(selectedCameraID) {
            cameraEnabled = false
            self.selectedCameraID = nil
        }
    }

    func recordingShortcutHelp(cameraAvailable: Bool) -> String {
        if !canRecord {
            return cameraAvailable ? String(localized: "Select a camera to start recording.") : String(localized: "No Camera Found")
        }
        if isCameraOnly { return String(localized: "Press Return to record the camera in MP4.") }
        if format == .gif { return String(localized: "Press Return to record a silent GIF.") }
        return String(localized: "Return to record the selected format · ⌥Return for GIF")
    }

    func request(forceGIF: Bool = false) -> RecordingRequest {
        let chosen = (forceGIF && !isCameraOnly) ? gif : profile
        let withAudio = chosen.format == .mp4
        settings.saveRecordingProfile(chosen)
        settings.recordingVideoCodec = codec
        settings.recordingCompletion = completion
        if withAudio && !isCameraOnly {
            settings.recordingSystemAudioEnabled = systemAudioEnabled
        }
        return RecordingRequest(
            profile: chosen,
            completion: completion,
            cameraEnabled: isCameraOnly ? true : cameraEnabled,
            cameraDeviceID: selectedCameraID,
            micEnabled: withAudio && micEnabled,
            microphoneDeviceID: withAudio && micEnabled ? selectedMicID : nil,
            systemAudioEnabled: withAudio && !isCameraOnly && systemAudioEnabled,
            codec: codec
        )
    }
}

/// Microphone choice shown in the recording toolbar, restored from settings.
struct RecordingMicSelection: Equatable {
    var enabled: Bool
    var deviceID: String?

    /// Restores the last microphone choice against the devices available now.
    /// - A remembered device that is still connected stays selected.
    /// - If it's gone, the mic stays on and the system default is marked.
    /// - With no microphones at all, the mic is turned off.
    static func restored(
        enabled: Bool,
        storedDeviceID: String?,
        availableDeviceIDs: [String],
        defaultDeviceID: String?
    ) -> RecordingMicSelection {
        guard enabled, !availableDeviceIDs.isEmpty else {
            return RecordingMicSelection(enabled: false, deviceID: nil)
        }
        if let storedDeviceID, availableDeviceIDs.contains(storedDeviceID) {
            return RecordingMicSelection(enabled: true, deviceID: storedDeviceID)
        }
        if let defaultDeviceID, availableDeviceIDs.contains(defaultDeviceID) {
            return RecordingMicSelection(enabled: true, deviceID: defaultDeviceID)
        }
        return RecordingMicSelection(enabled: true, deviceID: nil)
    }
}

extension RecordingCompletion {
    var title: LocalizedStringKey {
        switch self {
        case .preview: "Show Preview"
        case .save: "Save Directly"
        case .edit: "Open Editor"
        }
    }
}

extension RecordingResolution {
    var title: LocalizedStringKey {
        switch self {
        case .original: "Original Size"
        case .uhd4K: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        case .gif1920: "1920 px"
        case .gif1080: "1080 px"
        case .gif720: "720 px"
        }
    }

    var compactChipTitle: String {
        switch self {
        case .original: "Orig"
        case .uhd4K: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        case .gif1920: "1920"
        case .gif1080: "1080"
        case .gif720: "720"
        }
    }
}

struct RecordingInputControl {
    enum Device { case microphone, camera }

    let device: Device
    let available: Bool
    let enabled: Bool
    var isOn: Bool { available && enabled }

    var symbol: String {
        let icon = device == .microphone ? "mic" : "video"
        guard available else { return icon }
        return isOn ? "\(icon).fill" : "\(icon).slash.fill"
    }

    var help: String {
        guard available else {
            return device == .microphone ? String(localized: "No Microphone Found") : String(localized: "No Camera Found")
        }
        let name = device == .microphone ? String(localized: "Microphone") : String(localized: "Camera")
        return name + " · " + (isOn ? String(localized: "On") : String(localized: "Off"))
    }
}

private extension View {
    func recordingInputMenu(_ input: RecordingInputControl) -> some View {
        menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 28)
            .background(input.isOn ? CapsoPalette.darkAccent.opacity(0.32) : Color.clear)
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(input.isOn ? CapsoPalette.darkAccent.opacity(0.65) : Color.clear, lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .disabled(!input.available)
            .help(input.help)
            .accessibilityLabel(Text(input.help))
    }
}

/// Compact `<= 560 pt` single-row setup strip hosted inside `RecordingCockpitPanel`.
struct RecordingToolbarView: View {
    let displayScale: CGFloat
    let settings: AppSettings
    @Bindable var state: RecordingToolbarState
    var deviceCatalog: CaptureDeviceCatalog = .shared
    var selectionMode: RecordingSelectionMode = .area
    var canUseLastArea: Bool = false
    var controlsDisabled: Bool = false
    let onRecord: (RecordingRequest) -> Void
    let onCameraToggled: (Bool, String?) async -> Bool
    var onSelectMode: ((RecordingSelectionMode) -> Void)? = nil
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void
    let onToggleTeleprompter: () -> Void

    @State private var showsOutputPopover = false
    @State private var cameraToggleTask: Task<Void, Never>?
    @State private var deviceRefreshTask: Task<Void, Never>?
    @State private var pendingRemoveDisconnected = false
    @State private var availableMics: [CaptureDeviceDescriptor] = []
    @State private var availableCameras: [CaptureDeviceDescriptor] = []

    var body: some View {
        HStack(spacing: 6) {
            modeDimensionChip

            cockpitDivider

            HStack(spacing: 3) {
                micMenuButton
                systemAudioButton
                cameraMenuButton
                teleprompterButton
            }

            cockpitDivider

            outputSummaryButton

            cockpitDivider

            recordButton

            cancelButton
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: RecordingCockpitLayout.barHeight)
        .disabled(controlsDisabled)
        .opacity(controlsDisabled ? 0.65 : 1.0)
        .onChange(of: state.cameraEnabled) { _, enabled in
            guard !state.isCameraOnly else { return }
            updateCamera(enabled: enabled, deviceID: state.selectedCameraID)
        }
        .onChange(of: state.selectedCameraID) { _, deviceID in
            if state.cameraEnabled {
                updateCamera(enabled: true, deviceID: deviceID)
            }
        }
        .onChange(of: controlsDisabled) { _, disabled in
            if disabled {
                showsOutputPopover = false
            }
        }
        .onAppear { refreshAvailableDevices(forceRefresh: false, removeDisconnected: false) }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshAvailableDevices(forceRefresh: true, removeDisconnected: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshAvailableDevices(forceRefresh: true, removeDisconnected: true)
        }
        .onDisappear {
            cameraToggleTask?.cancel()
            deviceRefreshTask?.cancel()
        }
    }

    private var cockpitDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.15))
            .frame(width: 1, height: 18)
    }

    // MARK: - Mode / Dimension Chip

    private var modeDimensionChip: some View {
        Menu {
            ForEach(RecordingSelectionMode.allCases, id: \.self) { mode in
                let unavailable = mode == .lastArea && !canUseLastArea
                Button {
                    if let onSelectMode {
                        onSelectMode(mode)
                    } else if mode == .area {
                        onChangeArea()
                    }
                } label: {
                    if selectionMode == mode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Label(mode.title, systemImage: mode.systemImage)
                    }
                }
                .disabled(unavailable)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: state.isCameraOnly ? "video.fill" : selectionMode.systemImage)
                    .font(.system(size: 12, weight: .semibold))
                if state.isCameraOnly {
                    Text("Camera Only")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                } else {
                    let size = RecordingVideoGeometry.dimensions(
                        for: CGRect(origin: .zero, size: state.sourceSize),
                        pointPixelScale: displayScale,
                        resolution: state.profile.resolution
                    )
                    Text(verbatim: "\(size.w)×\(size.h)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(state.isCameraOnly
              ? String(localized: "Switch Recording Mode")
              : String(localized: "Change Area") + " · " + CaptureDimensions.selection(state.sourceSize))
        .accessibilityLabel(state.isCameraOnly ? String(localized: "Camera Only") : String(localized: "Switch Recording Mode"))
    }

    // MARK: - Output Popover

    private var outputSummaryText: String {
        let fmt = state.format == .mp4 ? "MP4" : "GIF"
        return "\(fmt) · \(state.profile.resolution.compactChipTitle)"
    }

    private var outputSummaryButton: some View {
        Button {
            showsOutputPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: outputSummaryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                showsOutputPopover ? CapsoPalette.darkAccent.opacity(0.28) : Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.12))
        .fixedSize()
        .help(String(localized: "Output"))
        .accessibilityLabel(String(localized: "Output"))
        .popover(isPresented: $showsOutputPopover, arrowEdge: .bottom) {
            outputPopoverContent
        }
    }

    private var outputPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !state.isCameraOnly {
                HStack {
                    Text("Format")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 12)
                    Picker("Format", selection: $state.format) {
                        Text("MP4").tag(RecordingFormat.mp4)
                        Text("GIF").tag(RecordingFormat.gif)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 116)
                }
            }

            HStack {
                Text("Resolution")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 12)
                Picker("Resolution", selection: $state.profile.resolution) {
                    ForEach(state.format.resolutions, id: \.self) { resolution in
                        Text(resolution.title).tag(resolution)
                    }
                }
                .labelsHidden()
                .frame(width: 132)
            }

            if state.format == .mp4 {
                HStack {
                    Text("Video Codec")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 12)
                    Picker("Video Codec", selection: $state.codec) {
                        Text("H.264").tag(VideoCodec.h264)
                        if state.isHEVCSupported {
                            Text("HEVC").tag(VideoCodec.hevc)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 132)
                }
            }

            HStack {
                Text("Frame Rate")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 12)
                Picker("Frame Rate", selection: $state.profile.fps) {
                    ForEach(state.format.frameRates, id: \.self) { rate in
                        Text(verbatim: "\(rate) fps").tag(rate)
                    }
                }
                .labelsHidden()
                .frame(width: 132)
            }

            Divider().background(.white.opacity(0.12))

            HStack {
                Text("After Recording")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 12)
                Picker("After Recording", selection: $state.completion) {
                    ForEach(RecordingCompletion.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                .labelsHidden()
                .frame(width: 132)
                .help(state.completion == .save ? settings.exportLocation.path : String(localized: "After Recording"))
            }
        }
        .padding(12)
        .frame(width: 264)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Primary Record & Cancel

    private var recordButton: some View {
        Button {
            onRecord(state.request())
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(.white)
                    .frame(width: 7, height: 7)
                Text("Record")
                    .font(.system(size: 12, weight: .semibold))
            }
            .lineLimit(1)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(CapsoPalette.recordActionRed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 7, hoverOpacity: 0.14))
        .fixedSize()
        .disabled(!state.canRecord)
        .help(state.recordingShortcutHelp(cameraAvailable: !availableCameras.isEmpty))
        .accessibilityLabel(String(localized: "Start Recording"))
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.14))
        .help(String(localized: "Cancel") + " (Esc)")
        .accessibilityLabel(String(localized: "Cancel"))
    }

    // MARK: - Source Toggles (Mic, System Audio, Camera, Teleprompter)

    private var micMenuButton: some View {
        let supportsAudio = state.format == .mp4
        let input = RecordingInputControl(
            device: .microphone,
            available: supportsAudio && !availableMics.isEmpty,
            enabled: supportsAudio && state.micEnabled
        )
        return Menu {
            Button {
                state.markUserModifiedMicSelection()
                state.micEnabled = false
                state.selectedMicID = nil
                persistMicSelection()
            } label: {
                if !state.micEnabled {
                    Label("Do Not Record Microphone", systemImage: "checkmark")
                } else {
                    Text("Do Not Record Microphone")
                }
            }

            Divider()

            ForEach(availableMics) { device in
                Button {
                    state.markUserModifiedMicSelection()
                    state.micEnabled = true
                    state.selectedMicID = device.id
                    persistMicSelection()
                } label: {
                    if state.micEnabled && state.selectedMicID == device.id {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Text(device.name)
                    }
                }
            }
        } label: {
            Image(systemName: input.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(input.isOn ? .white : .white.opacity(0.6))
        }
        .recordingInputMenu(input)
    }

    private var systemAudioButton: some View {
        let available = state.format == .mp4 && !state.isCameraOnly
        let isOn = available && state.systemAudioEnabled
        return Button {
            guard available else { return }
            state.systemAudioEnabled.toggle()
        } label: {
            Image(systemName: isOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isOn ? .white : .white.opacity(0.6))
                .frame(width: 28, height: 28)
                .background(isOn ? CapsoPalette.darkAccent.opacity(0.32) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(isOn ? CapsoPalette.darkAccent.opacity(0.65) : Color.clear, lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.12))
        .disabled(!available)
        .help(available ? Text("System Audio") : Text("No audio"))
        .accessibilityLabel(Text("System Audio"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var cameraMenuButton: some View {
        let input = RecordingInputControl(device: .camera, available: !availableCameras.isEmpty, enabled: state.cameraEnabled)
        return CameraMenuToolbarButton(
            input: input,
            settings: settings,
            isCameraOnly: state.isCameraOnly,
            availableCameras: availableCameras,
            selectedCameraID: state.cameraEnabled ? state.selectedCameraID : nil,
            onCameraSelected: { deviceID in
                if let deviceID {
                    state.cameraEnabled = true
                    state.selectedCameraID = deviceID
                } else {
                    state.cameraEnabled = false
                    state.selectedCameraID = nil
                }
            },
            onCameraSettingsChanged: onCameraSettingsChanged
        )
        .frame(width: 28, height: 28)
        .background(input.isOn ? CapsoPalette.darkAccent.opacity(0.32) : Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(input.isOn ? CapsoPalette.darkAccent.opacity(0.65) : Color.clear, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .help(input.help)
        .accessibilityLabel(Text(input.help))
    }

    private var teleprompterButton: some View {
        Button(action: onToggleTeleprompter) {
            Image(systemName: "text.justify.left")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(state.teleprompterEnabled ? .white : .white.opacity(0.6))
                .frame(width: 28, height: 28)
                .background(state.teleprompterEnabled ? CapsoPalette.darkAccent.opacity(0.32) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(state.teleprompterEnabled ? CapsoPalette.darkAccent.opacity(0.65) : Color.clear, lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(RecordingToolbarButtonStyle(cornerRadius: 6, hoverOpacity: 0.12))
        .help("Teleprompter")
        .accessibilityLabel("Teleprompter")
        .accessibilityAddTraits(state.teleprompterEnabled ? .isSelected : [])
    }

    private func persistMicSelection() {
        settings.recordingMicEnabled = state.micEnabled
        settings.recordingMicDeviceID = state.micEnabled ? state.selectedMicID : nil
    }

    private func refreshAvailableDevices(forceRefresh: Bool, removeDisconnected: Bool) {
        if removeDisconnected {
            pendingRemoveDisconnected = true
        }
        if !forceRefresh, let cached = deviceCatalog.cachedSnapshot() {
            availableMics = cached.microphones
            availableCameras = cached.cameras
            state.applyInitialDeviceSnapshotIfNeeded(cached)
        }
        deviceRefreshTask?.cancel()
        let catalog = deviceCatalog
        deviceRefreshTask = Task { @MainActor in
            let snapshot = await catalog.snapshotAsync(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            availableMics = snapshot.microphones
            availableCameras = snapshot.cameras
            state.applyInitialDeviceSnapshotIfNeeded(snapshot)
            if pendingRemoveDisconnected {
                pendingRemoveDisconnected = false
                state.removeDisconnectedInputs(
                    microphoneIDs: snapshot.microphones.map(\.id),
                    cameraIDs: snapshot.cameras.map(\.id)
                )
            }
        }
    }

    private func updateCamera(enabled: Bool, deviceID: String?) {
        cameraToggleTask?.cancel()
        cameraToggleTask = Task { @MainActor in
            let didApply = await onCameraToggled(enabled, deviceID)
            guard !Task.isCancelled else { return }
            if enabled && !didApply {
                state.cameraEnabled = false
                state.selectedCameraID = nil
            }
        }
    }
}

private struct RecordingToolbarButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    var hoverOpacity: Double = 0.10

    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration, cornerRadius: cornerRadius, hoverOpacity: hoverOpacity)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let hoverOpacity: Double
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(isEnabled && isHovered ? hoverOpacity : 0))
                        .allowsHitTesting(false)
                )
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.42)
                .onHover { isHovered = isEnabled && $0 }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { isHovered = false }
                }
        }
    }
}

/// Pops up the recording toolbar's camera `NSMenu` directly below the toolbar camera button.
private struct CameraMenuToolbarButton: NSViewRepresentable {
    let input: RecordingInputControl
    let settings: AppSettings
    let isCameraOnly: Bool
    let availableCameras: [CaptureDeviceDescriptor]
    let selectedCameraID: String?
    let onCameraSelected: (String?) -> Void
    let onCameraSettingsChanged: () -> Void

    func makeNSView(context: Context) -> CameraMenuButtonNSView {
        let view = CameraMenuButtonNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: CameraMenuButtonNSView, context: Context) {
        nsView.configure(
            symbol: input.symbol,
            enabled: input.available,
            settings: settings,
            isCameraOnly: isCameraOnly,
            availableCameras: availableCameras,
            selectedCameraID: selectedCameraID,
            onCameraSelected: onCameraSelected,
            onCameraSettingsChanged: onCameraSettingsChanged
        )
    }
}

@MainActor
private final class CameraMenuButtonNSView: NSButton {
    private var settings: AppSettings?
    private var isCameraOnly = false
    private var availableCameras: [CaptureDeviceDescriptor] = []
    private var selectedCameraID: String?
    private var onCameraSelected: ((String?) -> Void)?
    private var onCameraSettingsChanged: (() -> Void)?
    private var activeMenuBuilder: CameraMenuBuilder?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        contentTintColor = .white
        target = self
        action = #selector(openMenu)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        symbol: String,
        enabled: Bool,
        settings: AppSettings,
        isCameraOnly: Bool,
        availableCameras: [CaptureDeviceDescriptor],
        selectedCameraID: String?,
        onCameraSelected: @escaping (String?) -> Void,
        onCameraSettingsChanged: @escaping () -> Void
    ) {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        isEnabled = enabled
        contentTintColor = enabled ? .white : NSColor.white.withAlphaComponent(0.35)
        self.settings = settings
        self.isCameraOnly = isCameraOnly
        self.availableCameras = availableCameras
        self.selectedCameraID = selectedCameraID
        self.onCameraSelected = onCameraSelected
        self.onCameraSettingsChanged = onCameraSettingsChanged
    }

    @objc private func openMenu() {
        guard let settings else { return }
        let builder = CameraMenuBuilder(settings: settings)
        builder.includesPiPOptions = !isCameraOnly
        builder.allowsNone = !isCameraOnly
        builder.camerasOverride = availableCameras
        builder.selectedCameraID = selectedCameraID
        builder.onCameraSelected = { [weak self] id in
            self?.onCameraSelected?(id)
        }
        builder.onShapeSelected = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onSizeSelected = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onMirrorToggled = { [weak self] _ in
            self?.onCameraSettingsChanged?()
        }
        builder.onHoverOptionsChanged = { [weak self] in
            self?.onCameraSettingsChanged?()
        }
        builder.onMenuClosed = { [weak self] in
            self?.activeMenuBuilder = nil
        }
        activeMenuBuilder = builder
        let menu = builder.buildMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }
}
