import SwiftUI

extension EnvironmentValues {
    @Entry var settingsSearchTarget: SettingsSearch.Entry?
}

struct SettingHighlight: View {
    static let scrollID = "settings-search-highlight"

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.accentColor.opacity(0.22))
            .allowsHitTesting(false)
            .id(Self.scrollID)
    }
}

struct SettingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .preferencesGlassCard()
    }
}

struct SettingGroup<Content: View>: View {
    @Environment(\.settingsSearchTarget) private var target
    let title: LocalizedStringKey
    var isExpanded: Binding<Bool>? = nil
    @ViewBuilder let content: Content

    private var matches: Bool {
        target.map { LocalizedStringKey($0.group) == title } ?? false
    }

    var body: some View {
        if let isExpanded {
            DisclosureGroup(isExpanded: isExpanded) {
                rows.padding(.top, 8)
            } label: {
                heading
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                heading
                rows
            }
        }
    }

    private var heading: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.8)
            .padding(.leading, 2)
            .background {
                if matches && target?.targetsGroup == true {
                    SettingHighlight().padding(-4)
                }
            }
    }

    private var rows: some View {
        content.environment(\.settingsSearchTarget, matches ? target : nil)
    }
}
