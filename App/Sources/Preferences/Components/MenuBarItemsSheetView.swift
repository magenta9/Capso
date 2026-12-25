import SwiftUI

enum PreferencesSheetLayout {
    static let width: CGFloat = 520
    static let minHeight: CGFloat = 360
    static let maxHeight: CGFloat = 456
    static let scrollMinHeight: CGFloat = 240
    static let scrollMaxHeight: CGFloat = 360
}

struct MenuBarItemsSheetView: View {
    @Binding var isPresented: Bool
    private let defaults: UserDefaults
    @State private var showingResetAllConfirmation = false

    init(isPresented: Binding<Bool>, defaults: UserDefaults = .standard) {
        self._isPresented = isPresented
        self.defaults = defaults
        MenuBarGroup.migrateOptionalItemsIfNeeded(in: defaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Menu Bar Items")
                .font(.system(size: 16, weight: .semibold))

            ScrollView {
                VStack(spacing: 14) {
                    ForEach(MenuBarGroup.allCases, id: \.self) { group in
                        MenuBarGroupList(group: group, defaults: defaults)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(minHeight: PreferencesSheetLayout.scrollMinHeight, maxHeight: PreferencesSheetLayout.scrollMaxHeight)

            HStack {
                Button("Reset All") {
                    showingResetAllConfirmation = true
                }
                Spacer()
                Button("Done", systemImage: "checkmark") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: PreferencesSheetLayout.width)
        .frame(minHeight: PreferencesSheetLayout.minHeight, maxHeight: PreferencesSheetLayout.maxHeight)
        .alert("Reset All Menu Bar Items?", isPresented: $showingResetAllConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset All", role: .destructive) {
                MenuBarGroup.resetAll(in: defaults)
            }
        } message: {
            Text("Restore the default order and visibility for all menu bar sections.")
        }
    }
}

private struct MenuBarGroupList: View {
    let group: MenuBarGroup
    @AppStorage private var orderRaw: String
    @AppStorage private var hiddenRaw: String

    init(group: MenuBarGroup, defaults: UserDefaults) {
        self.group = group
        _orderRaw = AppStorage(wrappedValue: "", group.orderKey, store: defaults)
        _hiddenRaw = AppStorage(wrappedValue: group.layout.defaultHiddenRaw, group.hiddenKey, store: defaults)
    }

    private var title: LocalizedStringKey {
        switch group {
        case .allInOne: "Capture"
        case .recording: "Record"
        case .screenshots: "Open & Edit"
        case .other: "Workspace"
        }
    }

    var body: some View {
        ReorderableVisibilityList(
            layout: group.layout,
            orderRaw: Binding(
                get: { group.layout.rawOrder(group.order(from: orderRaw)) },
                set: { orderRaw = $0 }
            ),
            hiddenRaw: $hiddenRaw,
            hint: title,
            accessibilityLabel: { $0.localizedTitle }
        ) { item in
            Text(item.localizedTitle)
                .font(.system(size: 13))
        }
    }
}
