// App/Sources/Preferences/PreferencesView.swift
import Combine
import SwiftUI

enum PreferencesTab: CaseIterable, Hashable, Sendable, RawRepresentable {
    case general
    case permissions
    case screenshots
    case recording
    case delivery
    case ocr
    case shortcuts

    // Backward-compatible static aliases for callers that still reference pre-consolidation tabs.
    static let quickAccess: PreferencesTab = .delivery
    static let export: PreferencesTab = .screenshots

    var rawValue: String {
        switch self {
        case .general: "general"
        case .permissions: "permissions"
        case .screenshots: "screenshots"
        case .recording: "recording"
        case .delivery: "delivery"
        case .ocr: "ocr"
        case .shortcuts: "shortcuts"
        }
    }

    init?(rawValue: String) {
        switch rawValue {
        case "general":
            self = .general
        case "permissions":
            self = .permissions
        case "screenshots", "export":
            self = .screenshots
        case "recording":
            self = .recording
        case "delivery", "deliveryAndCloud", "quickAccess":
            self = .delivery
        case "ocr":
            self = .ocr
        case "shortcuts":
            self = .shortcuts
        default:
            return nil
        }
    }

    var title: LocalizedStringKey { LocalizedStringKey(titleKey) }

    var titleKey: String {
        switch self {
        case .general: "General"
        case .permissions: "Permissions"
        case .screenshots: "Screenshots"
        case .recording: "Recording"
        case .delivery: "Delivery"
        case .ocr: "Text & Translation"
        case .shortcuts: "Shortcuts"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .permissions: "lock.shield"
        case .screenshots: "camera"
        case .recording: "record.circle"
        case .delivery: "tray.and.arrow.down"
        case .ocr: "text.viewfinder"
        case .shortcuts: "keyboard"
        }
    }
}

struct PreferencesView: View {
    @Environment(\.locale) private var locale
    private let searchCache = SettingsSearch.MatchCache()
    let navigation: PreferencesNavigation
    let viewModel: PreferencesViewModel
    let updateManager: UpdateManager?

    init(viewModel: PreferencesViewModel, updateManager: UpdateManager?, initialTab: PreferencesTab? = nil) {
        self.viewModel = viewModel
        self.updateManager = updateManager
        navigation = PreferencesNavigation(initialTab: initialTab ?? .general, onSearchStart: viewModel.preflightPermissions)
    }

    var body: some View {
        Group {
#if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                splitLayout
            } else {
                legacyLayout
            }
#else
            legacyLayout
#endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .openScreenshotSettings)) { notification in
            navigation.show(Self.resolveTab(from: notification.object) ?? .screenshots)
        }
        .onReceive(NotificationCenter.default.publisher(for: .preferencesSwitchTab)) { notification in
            if let tab = Self.resolveTab(from: notification.object) {
                navigation.show(tab)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.refreshShortcutAvailability()
            if navigation.isSearching {
                viewModel.preflightPermissions()
            } else if navigation.selectedTab == .permissions {
                Task { await viewModel.refreshPermissions() }
            }
        }
    }

    private static func resolveTab(from object: Any?) -> PreferencesTab? {
        if let tab = object as? PreferencesTab {
            return tab
        }
        if let rawValue = object as? String {
            return PreferencesTab(rawValue: rawValue)
        }
        return nil
    }

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    private var splitLayout: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding<PreferencesTab?>(
                get: { navigation.isSearching ? nil : navigation.selectedTab },
                set: { if let tab = $0 { navigation.show(tab) } }
            )) {
                ForEach(PreferencesTab.allCases, id: \.self) { tab in
                    Label(tab.title, systemImage: tab.icon)
                        .lineLimit(2)
                        .typeSelectEquivalent(Text(verbatim: ""))
                        .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) {
                searchField
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(180)
        } detail: {
            content
                .clipped()
                .toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        Button("Back", systemImage: "chevron.backward", action: navigation.goBack)
                            .disabled(!navigation.canGoBack)
                            .keyboardShortcut("[")
                            .help("Back")
                        Button("Forward", systemImage: "chevron.forward", action: navigation.goForward)
                            .disabled(!navigation.canGoForward)
                            .keyboardShortcut("]")
                            .help("Forward")
                    }
                }
        }
        .navigationTitle(Text("Capso Settings"))
    }
#endif

    var legacyLayout: some View {
        LegacySettingsLayout(navigation: navigation, searchField: searchField) { content }
    }

    private var searchField: SettingsSearchField {
        SettingsSearchField(navigation: navigation, results: searchResults)
    }

    private func searchResults() -> [SettingsSearch.Entry] {
        SettingsSearch.matches(navigation.query, viewModel: viewModel, updateManager: updateManager,
                               cache: searchCache, locale: locale)
    }

    @ViewBuilder
    private var content: some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 18) {
                scrollContent
            }
        } else {
            scrollContent
        }
#else
        scrollContent
#endif
    }

    private var scrollContent: some View {
        let searching = navigation.isSearching
        return SettingsContent(navigation: navigation) {
            switch navigation.selectedTab {
            case .general:
                GeneralSettingsView(viewModel: viewModel, updateManager: updateManager)
            case .permissions:
                PermissionSettingsView(viewModel: viewModel)
            case .screenshots:
                ScreenshotSettingsView(viewModel: viewModel)
            case .recording:
                RecordingSettingsView(viewModel: viewModel)
            case .delivery:
                DeliverySettingsView(viewModel: viewModel)
            case .ocr:
                TextAndTranslationSettingsView(viewModel: viewModel)
            case .shortcuts:
                ShortcutSettingsView(viewModel: viewModel)
            }
        }
        // Keep the current page mounted so clearing a search preserves in-progress edits.
        .opacity(searching ? 0 : 1)
        .disabled(searching)
        .allowsHitTesting(!searching)
        .accessibilityHidden(searching)
        .overlay {
            if searching {
                SettingsSearchResults(navigation: navigation, updateManager: updateManager, results: searchResults)
            }
        }
    }
}

private struct LegacySettingsLayout<Detail: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let navigation: PreferencesNavigation
    let searchField: SettingsSearchField
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(spacing: 0) {
            sidebarContent
            Divider()
                .background(PreferencesGlassPalette.forScheme(colorScheme).divider.color)
            detail()
        }
    }

    private var sidebarContent: some View {
        VStack(spacing: 2) {
            searchField
                .padding(.bottom, 6)
            ForEach(PreferencesTab.allCases, id: \.self) { tab in
                SidebarButton(tab: tab, isSelected: !navigation.isSearching && navigation.selectedTab == tab) {
                    navigation.show(tab)
                }
            }
            Spacer()
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .frame(width: 180)
        .background(PreferencesGlassPalette.forScheme(colorScheme).sidebarBackground.color)
    }
}

private struct SidebarButton: View {
    let tab: PreferencesTab
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon)
                    .frame(width: 20)
                    .font(.system(size: 14))
                    .opacity(isSelected ? 1 : 0.7)
                Text(tab.title)
                    .font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .preferencesSidebarSelectionBackground(isSelected: isSelected, isHovered: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? .primary : .secondary)
        .onHover { isHovered = $0 }
    }
}
