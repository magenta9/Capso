import SwiftUI

struct SettingsSearchResults: View {
    let navigation: PreferencesNavigation
    let entries: [SettingsSearch.Entry]
    @State private var hovered: SettingsSearch.Target?

    var body: some View {
        if entries.isEmpty {
            Text("No matching settings")
                .foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            resultRow(entry, isSelected: index == navigation.selection)
                                .id(entry.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: navigation.selection) {
                    if entries.indices.contains(navigation.selection) {
                        proxy.scrollTo(entries[navigation.selection].id)
                    }
                }
                .onChange(of: entries) {
                    navigation.moveSelection(by: 0, count: entries.count)
                    if let first = entries.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }

    private func resultRow(_ entry: SettingsSearch.Entry, isSelected: Bool) -> some View {
        let label = entry.verbatim ? entry.label : NSLocalizedString(entry.label, comment: "")
        let tab = NSLocalizedString(entry.tab.titleKey, comment: "")
        let group = NSLocalizedString(entry.group, comment: "")
        return Button {
            navigation.open(entry)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label)
                    .font(.system(size: 13))
                Text(verbatim: "\(tab) › \(group)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .preferencesSidebarSelectionBackground(isSelected: isSelected, isHovered: hovered == entry.id)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? entry.id : nil }
        .accessibilityLabel(Text(verbatim: "\(label), \(tab), \(group)"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
