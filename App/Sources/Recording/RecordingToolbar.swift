// App/Sources/Recording/RecordingToolbar.swift
import SwiftUI
import AVFoundation
import SharedKit

extension RecordingResolution {
    var title: String {
        switch self {
        case .original: String(localized: "Original Size")
        case .uhd4K: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        case .gif1920: "1920 px"
        case .gif1080: "1080 px"
        case .gif720: "720 px"
        }
    }
}

extension RecordingCompletion {
    var title: String {
        switch self {
        case .preview: String(localized: "Show Preview")
        case .save: String(localized: "Save Directly")
        case .editor: String(localized: "Open Editor")
        }
    }

    var shortTitle: String {
        switch self {
        case .preview: String(localized: "Preview")
        case .save: String(localized: "Save")
        case .editor: String(localized: "Edit")
        }
    }
}

struct RecordingPanelBackground: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        shape.fill(.ultraThinMaterial)
            .overlay(shape.fill(Color(white: 0.09).opacity(0.82)))
            .overlay(shape.strokeBorder(.white.opacity(0.28), lineWidth: 0.75))
            .environment(\.colorScheme, .dark)
    }
}

/// Microphone choice shown in the recording toolbar, restored from settings.
struct RecordingMicSelection: Equatable {
    var enabled: Bool
    var deviceID: String?

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices.filter(\.isConnected)
    }

    static func initial(settings: AppSettings) -> Self {
        restored(
            enabled: settings.recordingMicEnabled,
            storedDeviceID: settings.recordingMicDeviceID,
            availableDeviceIDs: devices().map(\.uniqueID),
            defaultDeviceID: AVCaptureDevice.default(for: .audio)?.uniqueID
        )
    }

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

struct RecordingToolbarView: View {
    static let panelSize = CGSize(width: 446, height: 146)
    let outputSize: CGSize
    @Binding var format: RecordingFormat
    @Binding var profile: RecordingProfile
    @Binding var cameraEnabled: Bool
    @Binding var selectedCameraID: String?
    @Binding var micEnabled: Bool
    @Binding var selectedMicID: String?
    @Binding var systemAudioEnabled: Bool
    let settings: SharedKit.AppSettings
    let onRecord: () -> Void
    let onChangeArea: () -> Void
    let onCancel: () -> Void
    let onCameraSettingsChanged: () -> Void

    @State private var cameraMenuRevision = 0
    @State private var microphones: [AVCaptureDevice] = []

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 7) {
                Button(action: onChangeArea) {
                    HStack(spacing: 9) {
                        Image(systemName: "viewfinder").font(.system(size: 15, weight: .semibold))
                        Text(verbatim: "\(Int(outputSize.width)) × \(Int(outputSize.height)) px")
                            .font(.system(size: 14, weight: .bold)).monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Change Area")
                .accessibilityHint(Text("Change Area"))
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    micMenuButton
                    toolbarToggle(
                        icon: systemAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                        isOn: $systemAudioEnabled,
                        tooltip: "System Audio"
                    )
                    cameraMenuButton
                }
                .disabled(format == .gif)
                .opacity(format == .gif ? 0.35 : 1)
                Divider().frame(height: 16)
                Button(action: onCancel) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel"))
                .help("Cancel")
            }
            .frame(height: 30)

            HStack(spacing: 15) {
                Picker("Recording Format", selection: $format) {
                    Text("MP4").tag(RecordingFormat.mp4)
                    Text("GIF").tag(RecordingFormat.gif)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 103)
                optionMenu("Output Size", items: format.resolutions, selection: $profile.resolution,
                           title: { $0.title })
                    .frame(width: 135)
                optionMenu("Frame Rate", items: format.frameRates, selection: $profile.fps,
                           title: { "\($0) fps" })
                    .frame(width: 93)
            }
            Rectangle().fill(.white.opacity(0.17)).frame(height: 1)
            HStack(spacing: 9) {
                Text("After Recording").font(.system(size: 12, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.78)
                optionMenu("After Recording", items: RecordingCompletion.allCases, selection: $profile.completion,
                           title: { $0.title }, shortTitle: profile.completion.shortTitle)
                    .frame(width: 132)
                Spacer(minLength: 0)
                Button(action: onRecord) {
                    HStack(spacing: 7) {
                        Circle().frame(width: 9, height: 9)
                        Text("Start Recording")
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.75)
                        Image(systemName: "return").font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .frame(width: 161, height: 32)
                    .background(Color(red: 0.79, green: 0.12, blue: 0.18),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Start Recording"))
                .help("Start Recording")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .background(RecordingPanelBackground())
        .environment(\.colorScheme, .dark)
        .onAppear { microphones = RecordingMicSelection.devices() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .receive(on: RunLoop.main)) { _ in
            microphones = RecordingMicSelection.devices()
        }
    }

    private func optionMenu<Value: Hashable>(
        _ label: LocalizedStringKey, items: [Value], selection: Binding<Value>,
        title: @escaping (Value) -> String, shortTitle: String? = nil
    ) -> some View {
        Menu {
            ForEach(items, id: \.self) { item in
                Button { selection.wrappedValue = item } label: {
                    if item == selection.wrappedValue {
                        Label(title(item), systemImage: "checkmark")
                    } else {
                        Text(title(item))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                if let shortTitle {
                    ViewThatFits(in: .horizontal) {
                        Text(title(selection.wrappedValue)).fixedSize()
                        Text(shortTitle).lineLimit(1).minimumScaleFactor(0.8)
                    }
                } else {
                    Text(title(selection.wrappedValue))
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 11)
            .frame(height: 25)
            .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(title(selection.wrappedValue)))
        .help(Text(label))
    }

    // MARK: - Mic Menu

    private var micMenuButton: some View {
        Menu {
            Button {
                micEnabled = false
                selectedMicID = nil
                persistMicSelection()
            } label: {
                if !micEnabled {
                    Label("Do Not Record Microphone", systemImage: "checkmark")
                } else {
                    Text("Do Not Record Microphone")
                }
            }

            Divider()

            ForEach(microphones, id: \.uniqueID) { device in
                Button {
                    micEnabled = true
                    selectedMicID = device.uniqueID
                    persistMicSelection()
                } label: {
                    if micEnabled && selectedMicID == device.uniqueID {
                        Label(device.localizedName, systemImage: "checkmark")
                    } else {
                        Text(device.localizedName)
                    }
                }
            }
        } label: {
            Image(systemName: micEnabled ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 14))
                .foregroundStyle(micEnabled ? .white : .white.opacity(0.4))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 36, height: 30)
        .background(micEnabled ? .white.opacity(0.15) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel(Text("Microphone"))
        .help("Microphone")
    }

    private func persistMicSelection() {
        settings.recordingMicEnabled = micEnabled
        settings.recordingMicDeviceID = micEnabled ? selectedMicID : nil
    }

    // MARK: - Camera Menu

    private var cameraMenuButton: some View {
        Menu {
            cameraDeviceMenuItems

            Divider()

            cameraShapeMenuItems

            Divider()

            cameraSizeMenuItems

            Divider()

            Button {
                settings.cameraMirror.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraMirror {
                    Label("Mirror", systemImage: "checkmark")
                } else {
                    Text("Mirror")
                }
            }

            Divider()

            Button {
                settings.cameraPiPFadeOnHover.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraPiPFadeOnHover {
                    Label("Fade on Hover", systemImage: "checkmark")
                } else {
                    Text("Fade on Hover")
                }
            }

            Button {
                settings.cameraPiPClickThrough.toggle()
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraPiPClickThrough {
                    Label("Click Through PiP", systemImage: "checkmark")
                } else {
                    Text("Click Through PiP")
                }
            }
        } label: {
            Image(systemName: cameraEnabled ? "camera.fill" : "camera")
                .font(.system(size: 14))
                .foregroundStyle(cameraEnabled ? .white : .white.opacity(0.4))
        }
        .id(cameraMenuRevision)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 36, height: 30)
        .background(cameraEnabled ? .white.opacity(0.15) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel(Text("Camera"))
        .help("Camera")
    }

    @ViewBuilder
    private var cameraDeviceMenuItems: some View {
        Button {
            cameraEnabled = false
            selectedCameraID = nil
        } label: {
            if !cameraEnabled || selectedCameraID == nil {
                Label("None", systemImage: "checkmark")
            } else {
                Text("None")
            }
        }

        ForEach(cameraDevices(), id: \.uniqueID) { device in
            Button {
                cameraEnabled = true
                selectedCameraID = device.uniqueID
            } label: {
                if cameraEnabled && selectedCameraID == device.uniqueID {
                    Label(device.localizedName, systemImage: "checkmark")
                } else {
                    Text(device.localizedName)
                }
            }
        }
    }

    @ViewBuilder
    private var cameraShapeMenuItems: some View {
        Text("SHAPE")

        ForEach(CameraShape.allCases, id: \.rawValue) { shape in
            Button {
                settings.cameraShape = shape
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraShape == shape {
                    Label(shape.displayName, systemImage: "checkmark")
                } else {
                    Label(shape.displayName, systemImage: shape.iconName)
                }
            }
        }
    }

    @ViewBuilder
    private var cameraSizeMenuItems: some View {
        Text("SIZE")

        ForEach(SharedKit.CameraSize.allCases, id: \.rawValue) { size in
            Button {
                settings.cameraSize = size
                settings.cameraCustomSizePt = 0
                cameraMenuRevision += 1
                onCameraSettingsChanged()
            } label: {
                if settings.cameraCustomSizePt <= 0 && settings.cameraSize == size {
                    Label(size.displayName, systemImage: "checkmark")
                } else {
                    Text(size.displayName)
                }
            }
        }
    }

    // MARK: - Helpers

    private func toolbarToggle(icon: String, isOn: Binding<Bool>, tooltip: LocalizedStringKey) -> some View {
        Button(action: { isOn.wrappedValue.toggle() }) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(isOn.wrappedValue ? .white : .white.opacity(0.4))
                .frame(width: 36, height: 30)
                .background(isOn.wrappedValue ? .white.opacity(0.15) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tooltip))
        .help(tooltip)
    }

    private func cameraDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices
    }
}

private extension CameraShape {
    var displayName: LocalizedStringKey {
        switch self {
        case .circle: "Circle"
        case .square: "Square"
        case .landscape: "Landscape (16:9)"
        case .portrait: "Portrait (9:16)"
        }
    }

    var iconName: String {
        switch self {
        case .circle: "circle"
        case .square: "square"
        case .landscape: "rectangle"
        case .portrait: "rectangle.portrait"
        }
    }
}

private extension SharedKit.CameraSize {
    var displayName: LocalizedStringKey {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }
}
