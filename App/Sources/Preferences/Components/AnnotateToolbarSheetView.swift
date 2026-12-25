// App/Sources/Preferences/Components/AnnotateToolbarSheetView.swift
import AnnotationKit
import SharedKit
import SwiftUI

struct AnnotateToolbarSheetView: View {
    @Binding var isPresented: Bool
    private let defaults: UserDefaults
    @AppStorage private var hiddenToolsRaw: String
    @AppStorage private var toolOrderRaw: String
    @State private var showingResetConfirmation = false

    init(isPresented: Binding<Bool>, defaults: UserDefaults = .standard) {
        self._isPresented = isPresented
        self.defaults = defaults
        _hiddenToolsRaw = AppStorage(wrappedValue: "", AppSettings.annotationHiddenToolsKey, store: defaults)
        _toolOrderRaw = AppStorage(wrappedValue: "", AppSettings.annotationToolOrderKey, store: defaults)
    }

    static func canReset(orderRaw: String, hiddenRaw: String) -> Bool {
        !orderRaw.isEmpty || !hiddenRaw.isEmpty
    }

    static func resetDefaults(in defaults: UserDefaults) {
        defaults.removeObject(forKey: AppSettings.annotationToolOrderKey)
        defaults.removeObject(forKey: AppSettings.annotationHiddenToolsKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Annotate Window Toolbar")
                .font(.system(size: 16, weight: .semibold))

            ScrollView {
                ReorderableVisibilityList(
                    layout: AnnotationTool.toolbarLayout,
                    orderRaw: $toolOrderRaw,
                    hiddenRaw: $hiddenToolsRaw,
                    hint: "Drag tools or use the arrows to reorder them. Hidden tools move under the chevron at the end of the tool group. You can also right-click a tool in the editor to hide or show it.",
                    accessibilityLabel: { $0.localizedToolName }
                ) { tool in
                    AnnotationToolGlyph(tool: tool)
                        .frame(width: 22)
                    Text(tool.localizedToolName)
                        .font(.system(size: 13))
                }
                .padding(.vertical, 4)
            }
            .frame(minHeight: PreferencesSheetLayout.scrollMinHeight, maxHeight: PreferencesSheetLayout.scrollMaxHeight)

            HStack {
                Button("Reset to Defaults") {
                    showingResetConfirmation = true
                }
                .disabled(!Self.canReset(orderRaw: toolOrderRaw, hiddenRaw: hiddenToolsRaw))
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
        .alert("Reset Annotate Toolbar?", isPresented: $showingResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset to Defaults", role: .destructive) {
                Self.resetDefaults(in: defaults)
            }
        } message: {
            Text("Restore the default order and visibility for all annotate toolbar tools.")
        }
    }
}
