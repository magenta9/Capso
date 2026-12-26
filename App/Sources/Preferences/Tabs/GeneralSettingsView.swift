// App/Sources/Preferences/Tabs/GeneralSettingsView.swift
import SwiftUI
import LaunchAtLogin
import AppKit
import KeyboardShortcuts
import SharedKit

struct GeneralSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: PreferencesViewModel
    let updateManager: UpdateManager?
    @State private var showHideMenuBarConfirmation = false
    @State private var showingAutomationURLs = false
    @State private var showingMenuBarItems = false

    private var menuBarToggleBinding: Binding<Bool> {
        Binding(
            get: { viewModel.showMenuBarIcon },
            set: { newValue in
                if newValue {
                    viewModel.showMenuBarIcon = true
                } else {
                    showHideMenuBarConfirmation = true
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("General")
                .font(.system(size: 20, weight: .bold))

            languageGroup

            SettingGroup(title: "Startup") {
                SettingCard {
                    SettingRow(.launchAtLogin) {
                        LaunchAtLogin.Toggle { Text("") }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .accessibilityLabel(Text("Launch at Login"))
                    }
                    SettingToggleRow(
                        .showMenuBarIcon,
                        showDivider: true,
                        isOn: menuBarToggleBinding
                    )
                }
            }

            SettingGroup(title: "Menu Bar Icon Click") {
                SettingCard {
                    SettingRow(.menuBarLeftClickAction) {
                        MenuBarClickActionPicker(selection: $viewModel.menuBarLeftClickAction)
                    }
                    SettingRow(.menuBarRightClickAction, showDivider: true) {
                        MenuBarClickActionPicker(selection: $viewModel.menuBarRightClickAction)
                    }
                    SettingRow(.menuBarItems, showDivider: true) {
                        Button("Customize…") {
                            showingMenuBarItems = true
                        }
                        .controlSize(.small)
                    }
                }
                .disabled(!viewModel.showMenuBarIcon)
            }

            SettingGroup(title: "Automation") {
                SettingCard {
                    SettingToggleRow(
                        .automationURLsEnabled,
                        isOn: $viewModel.automationURLsEnabled
                    )
                    SettingRow(.supportedURLs, showDivider: true) {
                        Button("View Commands…") {
                            showingAutomationURLs = true
                        }
                        .controlSize(.small)
                    }
                }
            }

            SettingGroup(title: "Sound") {
                SettingCard {
                    SettingToggleRow(
                        .playShutterSound,
                        isOn: $viewModel.playShutterSound
                    )
                }
            }

            SettingGroup(title: "Privacy") {
                SettingCard {
                    SettingToggleRow(
                        .offlineMode,
                        sublabel: viewModel.isOfflineModeManaged
                            ? "Managed by your organization"
                            : nil,
                        isOn: $viewModel.offlineMode,
                        isDisabled: viewModel.isOfflineModeManaged
                    )
                    if viewModel.offlineModeRequiresRelaunch {
                        Divider()
                            .background(PreferencesGlassPalette.forScheme(colorScheme).divider.color)
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.clockwise.circle")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Text("Restart Capso for this change to take effect")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Relaunch") {
                                AppDelegate.shared?.relaunchApplication()
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .settingsTarget(.item(.offlineRelaunch))
                    }
                }
            }

            if let updateManager {
                UpdatesSettingsSection(updateManager: updateManager)
            }

            SettingGroup(title: "Diagnostics") {
                SettingCard {
                    SettingToggleRow(
                        .diagnosticLoggingEnabled,
                        isOn: $viewModel.diagnosticLoggingEnabled
                    )
                    SettingRow(.diagnosticLogs, showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "folder") {
                            openDiagnosticLogs()
                        }
                    }
                    SettingRow(.crashReports, showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "doc.text.magnifyingglass") {
                            openCrashReports()
                        }
                    }
                }
            }

            SettingGroup(title: "About") {
                SettingCard {
                    SettingRow(.version) {
                        Text(viewModel.appVersion)
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .fontDesign(.monospaced)
                    }
                    SettingRow(.reportBug, showDivider: true) {
                        ExternalLinkButton(title: "Report", icon: "ladybug") {
                            openURL("https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml&labels=bug")
                        }
                    }
                    SettingRow(.requestFeature, showDivider: true) {
                        ExternalLinkButton(title: "Request", icon: "lightbulb") {
                            openURL("https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml&labels=enhancement")
                        }
                    }
                    SettingRow(.sourceCode, showDivider: true) {
                        ExternalLinkButton(title: "Open", icon: "chevron.left.forwardslash.chevron.right") {
                            openURL("https://github.com/lzhgus/Capso")
                        }
                    }
                    SettingRow(.followOnX, showDivider: true) {
                        ExternalLinkButton(title: "Follow", icon: "at") {
                            openURL("https://x.com/lzhgus")
                        }
                    }
                }
            }

            MoreAppsSection()
        }
        .sheet(isPresented: $showingAutomationURLs) {
            AutomationURLsSheetView(isPresented: $showingAutomationURLs)
        }
        .sheet(isPresented: $showingMenuBarItems) {
            MenuBarItemsSheetView(isPresented: $showingMenuBarItems)
        }
        .alert("Hide menu bar icon?", isPresented: $showHideMenuBarConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Hide Icon", role: .destructive) {
                viewModel.showMenuBarIcon = false
            }
        } message: {
            Text(hideMenuBarMessage)
        }
    }

    private var languageGroup: some View {
        let language = viewModel.interfaceLanguage
        return SettingGroup(title: "Language") {
            SettingCard {
                SettingRow(.interfaceLanguage) {
                    Picker("Interface Language", selection: Binding(
                        get: { language.selection },
                        set: { language.select($0) }
                    )) {
                        Text("System Default").tag(nil as String?)
                        ForEach(InterfaceLanguage.options, id: \.code) { option in
                            Text(verbatim: option.name).tag(option.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
                if language.requiresRelaunch {
                    Label("Restart Capso for this change to take effect", systemImage: "arrow.clockwise.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }
            }
        }
        .onAppear { language.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            language.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)) { _ in
            language.refresh()
        }
    }

    private var hideMenuBarMessage: String {
        let screenshot = shortcutDescription(for: .captureAllInOne) ?? String(localized: "not set")
        let recordScreen = shortcutDescription(for: .recordScreen) ?? String(localized: "not set")
        return String(
            format: String(localized: "Capso will keep running, and your global shortcuts still work:\n\n• Smart Screenshot: %@\n• Smart Recording: %@\n\nTo open Preferences again, launch Capso from Spotlight, Launchpad, or Finder — even while it's still running."),
            screenshot, recordScreen
        )
    }

    private func shortcutDescription(for name: KeyboardShortcuts.Name) -> String? {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: name) else { return nil }
        return shortcut.description
    }

    private func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    private func openDiagnosticLogs() {
        let logFileURL = DiagnosticLogger.prepareLogFile()
        NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    }

    private func openCrashReports() {
        let directory = DiagnosticLogger.diagnosticReportDirectories.first!
        NSWorkspace.shared.open(directory)
    }
}

struct MenuBarClickActionPicker: View {
    /// The retired library click action still falls back to the menu. Recent
    /// screenshots have a separate, configurable item in that menu.
    static let configurableActions: [MenuBarClickAction] = MenuBarClickAction.allCases.filter {
        $0 != .showMenu && $0 != .screenshotHistory
    }

    @Binding var selection: MenuBarClickAction

    private var sanitizedSelection: Binding<MenuBarClickAction> {
        Binding(
            get: { selection == .screenshotHistory ? .showMenu : selection },
            set: { selection = $0 }
        )
    }

    var body: some View {
        Picker("", selection: sanitizedSelection) {
            Text(MenuBarClickAction.showMenu.localizedTitle).tag(MenuBarClickAction.showMenu)
            Divider()
            ForEach(Self.configurableActions, id: \.self) { action in
                Text(action.localizedTitle).tag(action)
            }
        }
        .frame(width: 220)
    }
}

struct ExternalLinkButton: View {
    let title: LocalizedStringKey
    let icon: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 12))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .preferencesGlassActionBackground(isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { isHovered = $0 }
    }
}
