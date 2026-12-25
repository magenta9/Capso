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
                    SettingToggleRow(label: "Show Cursor", isOn: $viewModel.showCursor)
                    SettingToggleRow(
                        label: "Highlight Clicks",
                        sublabel: "Radial pulse on mouse click",
                        showDivider: true,
                        isOn: $viewModel.highlightClicks
                    )
                    SettingToggleRow(
                        label: "Show Key Presses",
                        sublabel: "KeyCastr-style overlay of keys while recording. Requires Input Monitoring. Off by default.",
                        showDivider: true,
                        isOn: $viewModel.showKeyPressesWhileRecording
                    )
                }
            }

            SettingGroup(title: "Behavior") {
                SettingCard {
                    SettingRow(label: "Frame Rate", sublabel: "60 fps looks smoother but makes larger files. Doesn't apply to GIFs.") {
                        Picker("Frame Rate", selection: $viewModel.recordingFPS) {
                            Text("30 fps").tag(30)
                            Text("60 fps").tag(60)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                    SettingToggleRow(
                        label: "Show Countdown",
                        sublabel: "3-second countdown before recording",
                        showDivider: true,
                        isOn: $viewModel.showCountdown
                    )
                    SettingToggleRow(
                        label: "Hide Desktop Icons",
                        sublabel: "Cover desktop icons with the wallpaper while recording",
                        showDivider: true,
                        isOn: $viewModel.hideDesktopIconsWhileRecording
                    )
                    SettingRow(label: "After Recording", showDivider: true) {
                        Picker("", selection: $viewModel.recordingCompletion) {
                            ForEach(RecordingCompletion.allCases, id: \.self) { action in
                                Text(action.title).tag(action)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingToggleRow(
                        label: "Copy to Clipboard",
                        sublabel: "Copy the finished recording as an MP4 or GIF file",
                        showDivider: true,
                        isOn: $viewModel.recordingAutoCopy
                    )
                    SettingToggleRow(
                        label: "Remember Last Recording Area",
                        showDivider: true,
                        isOn: $viewModel.rememberLastRecordingArea
                    )
                }
            }

            SettingGroup(title: "Camera PiP") {
                SettingCard {
                    SettingToggleRow(
                        label: "Fade on Hover",
                        sublabel: "Solid until you hover — then nearly transparent so you can see behind it. Stays solid in fullscreen. Recorded output matches what you see.",
                        isOn: $viewModel.cameraPiPFadeOnHover
                    )
                    SettingToggleRow(
                        label: "Click Through PiP",
                        sublabel: "While the pointer is over the small camera view, clicks pass through to whatever is behind it. Independent of Fade on Hover. Never applies in fullscreen.",
                        showDivider: true,
                        isOn: $viewModel.cameraPiPClickThrough
                    )
                }
            }

            SettingGroup(title: "Format & Quality") {
                SettingCard {
                    SettingRow(label: "Default Recording Format", sublabel: "The toolbar remembers your last choice for each format.") {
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
                    SettingRow(
                        label: "Video Codec",
                        sublabel: "HEVC creates smaller files; H.264 is most compatible",
                        showDivider: true
                    ) {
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
