import SwiftUI

private final class SettingsSearchControl: NSSearchField {
    // Keep this a window key equivalent so shortcut recorders see key events first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let window, window.isKeyWindow, event.window === window,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.characters?.lowercased() == "k" else {
            return super.performKeyEquivalent(with: event)
        }
        guard currentEditor() != nil || window.makeFirstResponder(self) else { return false }
        currentEditor()?.selectAll(nil)
        return true
    }
}

struct SettingsSearchField: NSViewRepresentable {
    let navigation: PreferencesNavigation
    let results: () -> [SettingsSearch.Entry]

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = SettingsSearchControl()
        let placeholder = String(localized: "Search Settings…")
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 12)
        field.setAccessibilityLabel(placeholder)
        field.toolTip = placeholder + " (⌘K)"
        field.maximumRecents = 0
        field.sendsSearchStringImmediately = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchFieldAction(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if field.stringValue != navigation.query, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = navigation.query
        }
        if let visit = navigation.destination, coordinator.lastVisit != visit {
            coordinator.lastVisit = visit
            if field.currentEditor() == nil, let window = field.window, window.isKeyWindow {
                window.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SettingsSearchField
        var lastVisit: PreferencesNavigation.Destination?

        init(_ parent: SettingsSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.navigation.search(field.stringValue)
        }

        // Without a field editor the native cancel button sends only the control action.
        @objc func searchFieldAction(_ field: NSSearchField) {
            guard field.stringValue.isEmpty, !parent.navigation.query.isEmpty,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            parent.navigation.search("")
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let navigation = parent.navigation
            switch command {
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                guard navigation.isSearching else { return false }
                navigation.moveSelection(by: command == #selector(NSResponder.moveUp(_:)) ? -1 : 1,
                                         count: parent.results().count)
            case #selector(NSResponder.insertNewline(_:)):
                let results = parent.results()
                if results.indices.contains(navigation.selection) { navigation.open(results[navigation.selection]) }
            case #selector(NSResponder.cancelOperation(_:)):
                guard !navigation.query.isEmpty else { return false }
                navigation.search("")
            default:
                return false
            }
            return true
        }
    }
}
