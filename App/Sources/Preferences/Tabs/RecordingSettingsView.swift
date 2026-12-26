// App/Sources/Preferences/Tabs/RecordingSettingsView.swift
import SwiftUI
import SharedKit

struct RecordingSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Recording")
                .font(.system(size: 20, weight: .bold))

            SettingGroup(title: "Cursor") {
                SettingCard {
                    SettingToggleRow(.showCursor, isOn: $viewModel.showCursor)
                    SettingToggleRow(
                        .highlightClicks,
                        showDivider: true,
                        isOn: $viewModel.highlightClicks
                    )
                    SettingToggleRow(
                        .showKeyPressesWhileRecording,
                        showDivider: true,
                        isOn: $viewModel.showKeyPressesWhileRecording
                    )
                }
            }

            SettingGroup(title: "Behavior") {
                SettingCard {
                    SettingRow(.recordingFPS) {
                        Picker("Frame Rate", selection: $viewModel.recordingFPS) {
                            Text("30 fps").tag(30)
                            Text("60 fps").tag(60)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                    SettingToggleRow(
                        .showCountdown,
                        showDivider: true,
                        isOn: $viewModel.showCountdown
                    )
                    SettingToggleRow(
                        .hideDesktopIconsWhileRecording,
                        showDivider: true,
                        isOn: $viewModel.hideDesktopIconsWhileRecording
                    )
                    SettingRow(.recordingCompletion, showDivider: true) {
                        Picker("", selection: $viewModel.recordingCompletion) {
                            ForEach(RecordingCompletion.allCases, id: \.self) { action in
                                Text(action.title).tag(action)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingToggleRow(
                        .recordingAutoCopy,
                        showDivider: true,
                        isOn: $viewModel.recordingAutoCopy
                    )
                    SettingToggleRow(
                        .rememberLastRecordingArea,
                        showDivider: true,
                        isOn: $viewModel.rememberLastRecordingArea
                    )
                }
            }

            SettingGroup(title: "Camera PiP") {
                SettingCard {
                    SettingToggleRow(
                        .cameraPiPFadeOnHover,
                        isOn: $viewModel.cameraPiPFadeOnHover
                    )
                    SettingToggleRow(
                        .cameraPiPClickThrough,
                        showDivider: true,
                        isOn: $viewModel.cameraPiPClickThrough
                    )
                }
            }

            SettingGroup(title: "Format & Quality") {
                SettingCard {
                    SettingRow(.recordingFormat) {
                        Picker("", selection: $viewModel.recordingFormat) {
                            Text("MP4").tag(RecordingFormat.mp4)
                            Text("GIF").tag(RecordingFormat.gif)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                    Divider()
                        .background(PreferencesGlassPalette.forScheme(colorScheme).divider.color)
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export Quality")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                            Text("Sets the initial recording size. The recording toolbar remembers later choices.")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Picker("", selection: $viewModel.exportQuality) {
                            Text("Maximum").tag(ExportQuality.maximum)
                            Text("Social").tag(ExportQuality.social)
                            Text("Web").tag(ExportQuality.web)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .settingsTarget(.item(.exportQuality))
                    SettingRow(.recordingVideoCodec, showDivider: true) {
                        Picker("", selection: $viewModel.recordingVideoCodec) {
                            ForEach(VideoCodec.availableCases, id: \.self) { codec in
                                Text(verbatim: codec.displayName).tag(codec)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 140)
                    }
                }
            }
        }
    }
}
