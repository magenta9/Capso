// App/Sources/Preferences/Tabs/DeliverySettingsView.swift
import AppKit
import SharedKit
import SwiftUI

struct DeliverySettingsView: View {
    @Bindable var viewModel: PreferencesViewModel

    private var displayedPath: String {
        viewModel.exportLocation.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Delivery")
                .font(.system(size: 20, weight: .bold))

            // MARK: Quick Access

            SettingGroup(title: "Quick Access") {
                SettingCard {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Preview Position")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                            Text("Applies to screenshot and recording previews")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Picker("", selection: $viewModel.quickAccessPosition) {
                            Text("↙ Bottom Left").tag(QuickAccessPosition.bottomLeft)
                            Text("◎ Center").tag(QuickAccessPosition.centerScreen)
                            Text("↘ Bottom Right").tag(QuickAccessPosition.bottomRight)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    SettingRow(label: "Card size", showDivider: true) {
                        Picker("Card size", selection: $viewModel.quickAccessCardSize) {
                            Text("Small").tag(QuickAccessCardSize.small)
                            Text("Default").tag(QuickAccessCardSize.default)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    SettingToggleRow(
                        label: "Follow Pointer Across Displays",
                        showDivider: true,
                        isOn: $viewModel.quickAccessFollowsPointer
                    )

                    SettingToggleRow(
                        label: "Swipe Gestures",
                        sublabel: "Swipe a preview toward the screen edge to close it, or down to tuck it away",
                        showDivider: true,
                        isOn: $viewModel.quickAccessSwipeGestures
                    )

                    SettingToggleRow(
                        label: "Auto-Close Preview",
                        sublabel: "Unsaved recordings stay open",
                        showDivider: true,
                        isOn: $viewModel.quickAccessAutoClose
                    )

                    SettingRow(label: "Close After", showDivider: true) {
                        Picker("", selection: $viewModel.quickAccessAutoCloseInterval) {
                            Text("5s").tag(5)
                            Text("10s").tag(10)
                            Text("15s").tag(15)
                            Text("30s").tag(30)
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .disabled(!viewModel.quickAccessAutoClose)
                    }

                    SettingToggleRow(
                        label: "Close After Dragging",
                        sublabel: "Close the preview once it's dropped into another app",
                        showDivider: true,
                        isOn: $viewModel.quickAccessCloseAfterDrag
                    )
                }
            }

            // MARK: Save Location

            SettingGroup(title: "Save Location") {
                SettingCard {
                    SettingRow(label: "Export To") {
                        HStack(spacing: 8) {
                            Text(displayedPath)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 200, alignment: .trailing)
                            Button("Choose…") {
                                chooseExportLocation()
                            }
                            .controlSize(.small)
                        }
                    }
                    SettingToggleRow(
                        label: "Monthly Screenshot Folders",
                        sublabel: "Save screenshots into yyyy-MM subfolders",
                        showDivider: true,
                        isOn: $viewModel.screenshotMonthlyFolders
                    )
                }
            }
        }
    }

    private func chooseExportLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Select")
        SavePanelPresentation.presentOpenPanel(panel) { urls in
            guard let url = urls.first else { return }
            viewModel.setExportLocation(url)
        }
    }
}
