import SwiftUI

extension EnvironmentValues {
    @Entry var settingsDestination: PreferencesNavigation.Destination?
}

/// Wait until the matching row exists. Advanced shortcuts are initially collapsed.
private struct RevealedSetting: PreferenceKey {
    static var defaultValue: PreferencesNavigation.Destination? { nil }
    static func reduce(value: inout PreferencesNavigation.Destination?, nextValue: () -> PreferencesNavigation.Destination?) {
        value = value ?? nextValue()
    }
}

private struct SettingsTarget: ViewModifier {
    @Environment(\.settingsDestination) private var destination
    let target: SettingsSearch.Target

    func body(content: Content) -> some View {
        content
            .id(target)
            .overlay {
                if let destination, destination.target == target {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.10))
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .preference(key: RevealedSetting.self, value: destination)
                }
            }
    }
}

extension View {
    @ViewBuilder
    func settingsTarget(_ target: SettingsSearch.Target?) -> some View {
        if let target {
            modifier(SettingsTarget(target: target))
        } else {
            self
        }
    }
}

struct SettingsContent<Content: View>: View {
    let navigation: PreferencesNavigation
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    content
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.settingsDestination, navigation.destination)
            }
            .overlayPreferenceValue(RevealedSetting.self) { visit in
                Color.clear
                    .allowsHitTesting(false)
                    .task(id: visit) {
                        guard let visit, navigation.destination == visit else { return }
                        // Removing or collapsing a revealed row cancels its task.
                        defer { navigation.clearHighlight(visit) }
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(visit.target, anchor: .center)
                        try? await Task.sleep(for: .milliseconds(1500))
                    }
            }
        }
        .id(navigation.selectedTab)
    }
}
