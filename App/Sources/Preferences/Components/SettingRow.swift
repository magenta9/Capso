import SwiftUI

struct SettingRow<Control: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: LocalizedStringKey
    var verbatimLabel: String? = nil
    var sublabel: LocalizedStringKey? = nil
    var showDivider: Bool = false
    var searchTarget: SettingsSearch.Target?
    @ViewBuilder let control: Control

    var body: some View {
        VStack(spacing: 0) {
            if showDivider {
                Divider()
                    .background(PreferencesGlassPalette.forScheme(colorScheme).divider.color)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if let verbatimLabel {
                        Text(verbatim: verbatimLabel)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                    } else {
                        Text(label)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                    }
                    if let sublabel {
                        Text(sublabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                control
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
        }
        .settingsTarget(searchTarget)
    }
}

extension SettingRow {
    init(
        _ item: SettingsItem,
        sublabel: LocalizedStringKey? = nil,
        showDivider: Bool = false,
        @ViewBuilder control: () -> Control
    ) {
        let entry = item.entry
        self.init(
            label: LocalizedStringKey(entry.label),
            sublabel: sublabel ?? entry.sublabel.map { LocalizedStringKey($0) },
            showDivider: showDivider,
            searchTarget: entry.id,
            control: control
        )
    }
}

/// Standard preferences switch row that binds a VoiceOver `.accessibilityLabel`
/// directly onto its unlabeled macOS switch control.
struct SettingToggleRow: View {
    let label: LocalizedStringKey
    var sublabel: LocalizedStringKey? = nil
    var showDivider: Bool = false
    @Binding var isOn: Bool
    var isDisabled: Bool = false
    private let verbatimLabel: String?
    private var searchTarget: SettingsSearch.Target?

    init(
        _ item: SettingsItem,
        sublabel: LocalizedStringKey? = nil,
        showDivider: Bool = false,
        isOn: Binding<Bool>,
        isDisabled: Bool = false
    ) {
        let entry = item.entry
        self.init(
            label: LocalizedStringKey(entry.label),
            sublabel: sublabel ?? entry.sublabel.map { LocalizedStringKey($0) },
            showDivider: showDivider,
            isOn: isOn,
            isDisabled: isDisabled
        )
        searchTarget = entry.id
    }

    init(
        label: LocalizedStringKey,
        sublabel: LocalizedStringKey? = nil,
        showDivider: Bool = false,
        isOn: Binding<Bool>,
        isDisabled: Bool = false
    ) {
        self.label = label
        self.sublabel = sublabel
        self.showDivider = showDivider
        self._isOn = isOn
        self.isDisabled = isDisabled
        self.verbatimLabel = nil
    }

    init(
        verbatimLabel: String,
        sublabel: LocalizedStringKey? = nil,
        showDivider: Bool = false,
        isOn: Binding<Bool>,
        isDisabled: Bool = false
    ) {
        self.label = LocalizedStringKey(verbatimLabel)
        self.sublabel = sublabel
        self.showDivider = showDivider
        self._isOn = isOn
        self.isDisabled = isDisabled
        self.verbatimLabel = verbatimLabel
    }

    var body: some View {
        SettingRow(
            label: label,
            verbatimLabel: verbatimLabel,
            sublabel: sublabel,
            showDivider: showDivider,
            searchTarget: searchTarget
        ) {
            Toggle(isOn: $isOn) {
                accessibilityLabelText
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled(isDisabled)
            .accessibilityLabel(accessibilityLabelText)
        }
    }

    private var accessibilityLabelText: Text {
        if let verbatimLabel {
            Text(verbatim: verbatimLabel)
        } else {
            Text(label)
        }
    }
}
