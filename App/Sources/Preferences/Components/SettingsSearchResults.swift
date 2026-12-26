import SwiftUI

struct SettingsSearchResults: View {
    let navigation: PreferencesNavigation
    let updateManager: UpdateManager?
    let results: () -> [SettingsSearch.Entry]
    @State private var hovered: SettingsSearch.Target?

    var body: some View {
        if let updateManager {
            ObservingUpdates(manager: updateManager) { resultList(results()) }
        } else {
            resultList(results())
        }
    }

    private func resultList(_ entries: [SettingsSearch.Entry]) -> some View {
        ScrollViewReader { proxy in
            Group {
                if entries.isEmpty {
                    Text("No matching settings")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(entries) { entry in
                                resultRow(entry, isSelected: entry.id == navigation.selection)
                                    .id(entry.id)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .onChange(of: navigation.selection) {
                if let selection = navigation.selection { proxy.scrollTo(selection) }
            }
            .onChange(of: entries, initial: true) {
                navigation.moveSelection(by: 0, in: entries)
                if let selection = navigation.selection { proxy.scrollTo(selection) }
            }
            .onChange(of: navigation.query) {
                navigation.moveSelection(by: 0, in: entries)
            }
        }
    }

    private func resultRow(_ entry: SettingsSearch.Entry, isSelected: Bool) -> some View {
        let label = entry.verbatim ? entry.label : NSLocalizedString(entry.label, comment: "")
        let tab = NSLocalizedString(entry.tab.titleKey, comment: "")
        let group = NSLocalizedString(entry.group, comment: "")
        return Button {
            navigation.openResult(entry.id, in: results())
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

// The Updates section is mounted only on General, but a search can start on any page.
private struct ObservingUpdates<Content: View>: View {
    @ObservedObject var manager: UpdateManager
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
