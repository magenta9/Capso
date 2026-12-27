// App/Sources/Recording/RecordingToolbar.swift
import CameraKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI

import enum RecordingKit.RecordingVideoGeometry
import struct RecordingKit.RecordingVideoDimensions

struct RecordingRequest {
    let profile: RecordingProfile
    let completion: RecordingCompletion
    var cameraEnabled: Bool
    var cameraDeviceID: String?
    let micEnabled: Bool
    let microphoneDeviceID: String?
    let systemAudioEnabled: Bool
    var codec: VideoCodec = .h264
}

/// The preferences a queued request must recheck and a started preflight must freeze.
struct RecordingCaptureOptions: Equatable {
    let showCursor: Bool
    let showCountdown: Bool
    let hideDesktopIcons: Bool
    let highlightClicks: Bool
    let showKeyPresses: Bool
    let exportDirectory: URL

    init(_ settings: AppSettings) {
        showCursor = settings.showCursor
        showCountdown = settings.showCountdown
        hideDesktopIcons = settings.hideDesktopIconsWhileRecording
        highlightClicks = settings.highlightClicks
        showKeyPresses = settings.showKeyPressesWhileRecording
        exportDirectory = settings.recordingExportDirectory
    }
}

struct RecordingToolbarDraft: Equatable {
    let videoProfile: RecordingProfile
    let gifProfile: RecordingProfile
    let format: RecordingFormat
    let codec: VideoCodec
    let completion: RecordingCompletion
    let systemAudioEnabled: Bool
    /// nil means discovery is pending. A resolved, disabled microphone is an explicit choice.
    let microphone: RecordingMicSelection?
    var pendingMicConnection: CaptureDeviceCatalog.Connection?
    var pendingCameraActivation: CaptureDeviceCatalog.Connection?
}

@Observable
@MainActor
final class RecordingToolbarState {
    // Check the settings read at submission and the profile the draft would overwrite.
    private struct CaptureSettings: Equatable {
        let format: RecordingFormat
        let profile: RecordingProfile
        let completion: RecordingCompletion
        let systemAudioEnabled: Bool?
        let options: RecordingCaptureOptions
        let unresolvedMic: RecordingMicSelection?

        init(_ settings: AppSettings, target: RecordingFormat, includeMicPreference: Bool) {
            format = settings.recordingFormat
            profile = settings.recordingProfile(for: target)
            completion = settings.recordingCompletion
            systemAudioEnabled = target == .mp4 ? settings.recordingSystemAudioEnabled : nil
            options = RecordingCaptureOptions(settings)
            let enabled = includeMicPreference && settings.recordingMicEnabled
            unresolvedMic = includeMicPreference ? RecordingMicSelection(
                enabled: enabled, deviceID: enabled ? settings.recordingMicDeviceID : nil
            ) : nil
        }

        func matches(_ settings: AppSettings) -> Bool {
            self == CaptureSettings(settings, target: profile.format, includeMicPreference: unresolvedMic != nil)
        }
    }

    private let settings: AppSettings
    private let deviceCatalog: CaptureDeviceCatalog
    @ObservationIgnored private var pendingMicConnection: CaptureDeviceCatalog.Connection?
    @ObservationIgnored private var pendingRequest: (task: Task<Void, Never>, settings: CaptureSettings)?
    var pendingRecording: Task<Void, Never>? { pendingRequest?.task }
    private var video: RecordingProfile
    private var gif: RecordingProfile
    var sourceSize: CGSize {
        didSet { if oldValue != sourceSize { cancelPendingRecording() } }
    }
    var displayScale: CGFloat {
        didSet { if oldValue != displayScale { cancelPendingRecording() } }
    }
    private let hevcSupport: () -> Bool
    var isHEVCSupported: Bool { hevcSupport() }
    var format: RecordingFormat {
        didSet {
            if oldValue != format { cancelPendingRecording() }
        }
    }
    private var selectedCodec: VideoCodec {
        didSet { if oldValue != selectedCodec { cancelPendingRecording() } }
    }
    var codec: VideoCodec {
        get { selectedCodec }
        set {
            selectedCodec = newValue
            settings.recordingVideoCodec = newValue
        }
    }
    var completion: RecordingCompletion {
        didSet { if oldValue != completion { cancelPendingRecording() } }
    }
    var cameraEnabled = false
    var selectedCameraID: String?
    @ObservationIgnored private var cameraConnection: CaptureDeviceCatalog.Connection?
    @ObservationIgnored private var awaitingCameraDiscovery = false
    @ObservationIgnored private var pendingCameraDisconnect = false
    @ObservationIgnored var onCameraSelectionAction: (@MainActor (Bool, String?) -> Void)? {
        didSet {
            if let onCameraSelectionAction, pendingCameraDisconnect {
                pendingCameraDisconnect = false
                onCameraSelectionAction(false, nil)
            }
        }
    }
    var micEnabled = false
    var selectedMicID: String?
    var systemAudioEnabled: Bool {
        didSet { if oldValue != systemAudioEnabled { cancelPendingRecording() } }
    }
    var teleprompterEnabled: Bool = false
    @ObservationIgnored private var hasResolvedMicSelection = false

    init(
        settings: AppSettings,
        sourceSize: CGSize = .zero,
        displayScale: CGFloat = 1,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        initialCameraConnection: CaptureDeviceCatalog.Connection? = nil,
        teleprompterEnabled: Bool = false,
        initialDraft: RecordingToolbarDraft? = nil,
        availableMicDeviceIDs: [String]? = nil,
        defaultMicDeviceID: String? = nil,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        isHEVCSupported: @autoclosure @escaping () -> Bool = VideoCodec.hevc.isHardwareSupported
    ) {
        self.settings = settings
        self.deviceCatalog = deviceCatalog
        if initialDraft?.microphone == nil, settings.recordingMicEnabled,
           let savedID = settings.recordingMicDeviceID {
            pendingMicConnection = initialDraft?.pendingMicConnection ?? deviceCatalog.trackConnection(to: savedID)
        }
        self.sourceSize = sourceSize
        self.displayScale = displayScale
        self.hevcSupport = isHEVCSupported
        self.teleprompterEnabled = teleprompterEnabled
        video = initialDraft?.videoProfile ?? settings.recordingProfile(for: .mp4)
        gif = initialDraft?.gifProfile ?? settings.recordingProfile(for: .gif)
        format = initialDraft?.format ?? settings.recordingFormat
        let storedCodec = initialDraft?.codec ?? settings.recordingVideoCodec
        selectedCodec = (storedCodec == .hevc && !isHEVCSupported()) ? .h264 : storedCodec
        completion = initialDraft?.completion ?? settings.recordingCompletion
        systemAudioEnabled = initialDraft?.systemAudioEnabled ?? settings.recordingSystemAudioEnabled
        if initialCameraEnabled {
            cameraEnabled = true
            selectedCameraID = initialCameraDeviceID
            cameraConnection = initialCameraConnection ?? initialDraft?.pendingCameraActivation
            awaitingCameraDiscovery = cameraConnection != nil
        }
        if let microphone = initialDraft?.microphone {
            micEnabled = microphone.enabled
            selectedMicID = microphone.deviceID
            hasResolvedMicSelection = true
        }
        if let availableMicDeviceIDs {
            restoreMicrophoneIfNeeded(ids: availableMicDeviceIDs, defaultID: defaultMicDeviceID)
            removeDisconnectedMic(ids: availableMicDeviceIDs)
        } else if let cached = deviceCatalog.cachedSnapshot(allowStale: false) {
            applyInitialDeviceSnapshotIfNeeded(cached, defaultMicDeviceID: defaultMicDeviceID)
            // The panel installs its camera callback after constructing the toolbar.
            pendingCameraDisconnect = initialCameraEnabled && !cameraEnabled
        } else {
            deviceCatalog.prewarm()
        }
    }

    func draftSnapshot() -> RecordingToolbarDraft {
        RecordingToolbarDraft(
            videoProfile: video,
            gifProfile: gif,
            format: format,
            codec: codec,
            completion: completion,
            systemAudioEnabled: systemAudioEnabled,
            microphone: hasResolvedMicSelection ? .init(enabled: micEnabled, deviceID: selectedMicID) : nil,
            pendingMicConnection: pendingMicConnection,
            pendingCameraActivation: awaitingCameraDiscovery ? cameraConnection : nil
        )
    }

    func applyInitialDeviceSnapshotIfNeeded(_ snapshot: CaptureDeviceSnapshot, defaultMicDeviceID: String? = nil) {
        let ids = snapshot.microphones.map(\.id)
        restoreMicrophoneIfNeeded(ids: ids, defaultID: defaultMicDeviceID ?? snapshot.defaultMicrophoneID)
        removeDisconnectedInputs(microphoneIDs: ids, cameraIDs: snapshot.cameras.map(\.id))
    }

    private func restoreMicrophoneIfNeeded(ids: [String], defaultID: String?) {
        guard !hasResolvedMicSelection else { return }
        hasResolvedMicSelection = true
        defer { pendingMicConnection = nil }
        let savedID = settings.recordingMicDeviceID
        // A missing preference can fall back at cold startup. Unplugging a selected
        // microphone during setup must never redirect this take to another input.
        if let pendingMicConnection, deviceCatalog.hasDisconnected(pendingMicConnection),
           let savedID, savedID == pendingMicConnection.deviceID, !ids.contains(savedID) { return }
        let mic = RecordingMicSelection.restored(
            enabled: settings.recordingMicEnabled, storedDeviceID: savedID,
            availableDeviceIDs: ids, defaultDeviceID: defaultID
        )
        micEnabled = mic.enabled
        selectedMicID = mic.deviceID
    }

    func markUserModifiedMicSelection() {
        cancelPendingRecording()
        pendingMicConnection = nil
        hasResolvedMicSelection = true
    }

    var profile: RecordingProfile {
        get { format == .mp4 ? video : gif }
        set {
            if newValue != profile { cancelPendingRecording() }
            if newValue.format == .mp4 { video = newValue } else { gif = newValue }
        }
    }

    var displayedOutputDimensions: RecordingVideoDimensions {
        RecordingVideoGeometry.dimensions(
            for: CGRect(origin: .zero, size: sourceSize),
            pointPixelScale: displayScale,
            resolution: profile.resolution
        )
    }

    /// Unplugging an input disarms this take without changing the saved preference.
    func removeDisconnectedInputs(microphoneIDs: [String], cameraIDs: [String]) {
        removeDisconnectedMic(ids: microphoneIDs)
        guard cameraIDs.isEmpty || selectedCameraID.map({ !cameraIDs.contains($0) }) == true else {
            // Discovery confirms the ID, but the connection must still distinguish a later reconnect.
            awaitingCameraDiscovery = false
            return
        }
        // The roster can predate a live PiP or an activation in progress across Change Area.
        // Reuse the original watch so a disconnect between panels still wins.
        if awaitingCameraDiscovery, let cameraConnection, cameraConnection.deviceID == selectedCameraID,
           !deviceCatalog.hasDisconnected(cameraConnection) { return }
        setCameraSelectionFromAction(enabled: false, deviceID: nil)
    }

    private func removeDisconnectedMic(ids: [String]) {
        if ids.isEmpty || selectedMicID.map({ !ids.contains($0) }) == true {
            micEnabled = false
            selectedMicID = nil
        }
    }

    func recordingShortcutHelp() -> String {
        if format == .gif { return String(localized: "Press Return to record a silent GIF.") }
        return String(localized: "Return to record the selected format · ⌥Return for GIF")
    }

    func syncCameraSelectionFromLiveState(
        enabled: Bool, deviceID: String?, connection: CaptureDeviceCatalog.Connection? = nil
    ) {
        if enabled, let connection, connection.deviceID == deviceID {
            // Restoring a session after preflight must preserve its actual connection, even if it was unplugged.
            if deviceID != selectedCameraID { awaitingCameraDiscovery = false }
            cameraConnection = connection
        } else if !enabled || deviceID != selectedCameraID || cameraConnection.map(deviceCatalog.hasDisconnected) != false {
            cameraConnection = enabled ? deviceCatalog.trackConnection(to: deviceID) : nil
            awaitingCameraDiscovery = false
        }
        cameraEnabled = enabled
        selectedCameraID = deviceID
    }

    func setCameraSelectionFromAction(enabled: Bool, deviceID: String?) {
        let wasEnabled = cameraEnabled
        let previousDeviceID = selectedCameraID
        if wasEnabled == enabled && previousDeviceID == deviceID {
            guard enabled, let cameraConnection, deviceCatalog.hasDisconnected(cameraConnection) else { return }
        }
        cancelPendingRecording()
        cameraConnection = enabled ? deviceCatalog.trackConnection(to: deviceID) : nil
        awaitingCameraDiscovery = enabled
        cameraEnabled = enabled
        selectedCameraID = deviceID
        guard enabled || wasEnabled else { return }
        onCameraSelectionAction?(enabled, deviceID)
    }

    func syncCodecFromSettings() {
        let storedCodec = settings.recordingVideoCodec
        let resolved: VideoCodec = (storedCodec == .hevc && !isHEVCSupported) ? .h264 : storedCodec
        if selectedCodec != resolved { selectedCodec = resolved }
    }

    func startRecording(forceGIF: Bool = false, onRecord: @escaping (RecordingRequest) -> Void) {
        cancelPendingRecording()
        let target = forceGIF ? RecordingFormat.gif : format
        let withAudio = target == .mp4
        let needsMic = withAudio && (hasResolvedMicSelection ? micEnabled : settings.recordingMicEnabled)
        let requestedMicID = selectedMicID
        let needsCamera = cameraEnabled
        let requestedCameraID = selectedCameraID
        guard needsMic || needsCamera else {
            onRecord(request(forceGIF: forceGIF))
            return
        }

        func submit(_ state: RecordingToolbarState, snapshot: CaptureDeviceSnapshot) {
            state.applyInitialDeviceSnapshotIfNeeded(snapshot)
            // Initial discovery may fill in a default ID, but never replace a resolved selection.
            guard state.cameraEnabled == needsCamera,
                  requestedCameraID == nil || state.selectedCameraID == requestedCameraID else { return }
            if withAudio {
                guard state.micEnabled == needsMic,
                      requestedMicID == nil || state.selectedMicID == requestedMicID else { return }
            }
            onRecord(state.request(forceGIF: forceGIF))
        }
        if let cached = deviceCatalog.cachedSnapshot(allowStale: false) {
            submit(self, snapshot: cached)
            return
        }
        let captureSettings = CaptureSettings(
            settings, target: target, includeMicPreference: withAudio && !hasResolvedMicSelection
        )
        let task = Task { [weak self, deviceCatalog] in
            guard let snapshot = await deviceCatalog.snapshotForSelection(), !Task.isCancelled, let self else { return }
            self.pendingRequest = nil
            guard captureSettings.matches(self.settings) else { return }
            submit(self, snapshot: snapshot)
        }
        pendingRequest = (task, captureSettings)
    }

    func cancelPendingRecordingIfSettingsChanged() {
        guard let pendingRequest, !pendingRequest.settings.matches(settings) else { return }
        cancelPendingRecording()
    }

    func cancelPendingRecording() {
        pendingRecording?.cancel()
        pendingRequest = nil
    }

    func request(forceGIF: Bool = false) -> RecordingRequest {
        let chosen = forceGIF ? gif : profile
        let withAudio = chosen.format == .mp4
        settings.saveRecordingProfile(chosen)
        settings.recordingCompletion = completion
        if withAudio {
            settings.recordingSystemAudioEnabled = systemAudioEnabled
        }
        return RecordingRequest(
            profile: chosen,
            completion: completion,
            cameraEnabled: cameraEnabled,
            cameraDeviceID: selectedCameraID,
            micEnabled: withAudio && micEnabled,
            microphoneDeviceID: withAudio && micEnabled ? selectedMicID : nil,
            systemAudioEnabled: withAudio && systemAudioEnabled,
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
    let settings: AppSettings
    @Bindable var state: RecordingToolbarState
    var deviceCatalog: CaptureDeviceCatalog = .shared
    var selectionMode: RecordingSelectionMode = .area
    var canUseLastArea: Bool = false
    var controlsDisabled: Bool = false
    let onRecord: (RecordingRequest) -> Void
    var onSelectMode: ((RecordingSelectionMode) -> Void)? = nil
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void
    let onToggleTeleprompter: () -> Void

    @State private var showsOutputPopover = false
    @State private var deviceRefreshID: UInt64 = 0
    @State private var availableMics: [CaptureDeviceDescriptor] = []
    @State private var availableCameras: [CaptureDeviceDescriptor] = []

    var body: some View {
        HStack(spacing: 6) {
            Group {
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
            }
            .disabled(controlsDisabled)
            .opacity(controlsDisabled ? 0.65 : 1.0)

            cancelButton
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: RecordingCockpitLayout.barHeight)
        .onChange(of: controlsDisabled) { _, disabled in
            if disabled {
                state.cancelPendingRecording()
                showsOutputPopover = false
            }
        }
        .onDisappear { state.cancelPendingRecording() }
        .onReceive(deviceCatalog.deviceChanges) { _ in deviceRefreshID &+= 1 }
        .task(id: deviceRefreshID) { await refreshAvailableDevices() }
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
                Image(systemName: selectionMode.systemImage)
                    .font(.system(size: 12, weight: .semibold))
                let size = state.displayedOutputDimensions
                Text(verbatim: "\(size.w)×\(size.h)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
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
        .help(String(localized: "Change Area") + " · " + CaptureDimensions.selection(state.sourceSize))
        .accessibilityLabel(String(localized: "Switch Recording Mode"))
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
                .help(state.completion == .save ? settings.recordingExportDirectory.path : String(localized: "After Recording"))
            }
        }
        .padding(12)
        .frame(width: 264)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Primary Record & Cancel

    private var recordButton: some View {
        Button {
            state.startRecording(onRecord: onRecord)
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
        .help(state.recordingShortcutHelp())
        .accessibilityLabel(String(localized: "Start Recording"))
    }

    private var cancelButton: some View {
        Button {
            state.cancelPendingRecording()
            onCancel()
        } label: {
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
        let available = state.format == .mp4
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
        let input = RecordingInputControl(
            device: .camera, available: state.cameraEnabled || !availableCameras.isEmpty, enabled: state.cameraEnabled
        )
        return CameraMenuToolbarButton(
            input: input,
            settings: settings,
            availableCameras: availableCameras,
            selectedCameraID: state.cameraEnabled ? state.selectedCameraID : nil,
            onCameraSelected: { deviceID in
                if let deviceID {
                    state.setCameraSelectionFromAction(enabled: true, deviceID: deviceID)
                } else {
                    state.setCameraSelectionFromAction(enabled: false, deviceID: nil)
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

    private func refreshAvailableDevices() async {
        guard let snapshot = await deviceCatalog.snapshotForSelection() else { return }
        availableMics = snapshot.microphones
        availableCameras = snapshot.cameras
        state.applyInitialDeviceSnapshotIfNeeded(snapshot)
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
            enabled: context.environment.isEnabled && input.available,
            settings: settings,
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
        self.availableCameras = availableCameras
        self.selectedCameraID = selectedCameraID
        self.onCameraSelected = onCameraSelected
        self.onCameraSettingsChanged = onCameraSettingsChanged
    }

    @objc private func openMenu() {
        guard let settings else { return }
        let builder = CameraMenuBuilder(settings: settings)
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
