import Foundation
import Observation

@MainActor
@Observable
final class PreferencesNavigation {
    struct Destination: Equatable {
        let target: SettingsSearch.Target
        // Visiting the same control again must restart its highlight.
        private let visit = UUID()
    }

    private var history: [PreferencesTab]
    private let onSearchStart: () -> Void
    private var position = 0
    private(set) var query = ""
    private(set) var selection: SettingsSearch.Target?
    private(set) var destination: Destination?

    init(initialTab: PreferencesTab, onSearchStart: @escaping () -> Void = {}) {
        history = [initialTab]
        self.onSearchStart = onSearchStart
    }

    var selectedTab: PreferencesTab { history[position] }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < history.count }
    var isSearching: Bool { query.contains { !$0.isWhitespace } }

    func search(_ text: String) {
        let wasSearching = isSearching
        query = text
        selection = nil
        destination = nil
        if !wasSearching && isSearching { onSearchStart() }
    }

    func moveSelection(by delta: Int, in entries: [SettingsSearch.Entry]) {
        guard !entries.isEmpty else {
            selection = nil
            return
        }
        let current = entries.firstIndex { $0.id == selection } ?? 0
        selection = entries[max(0, min(current + delta, entries.count - 1))].id
    }

    func openResult(_ target: SettingsSearch.Target?, in entries: [SettingsSearch.Entry]) {
        // A control can disappear between displaying the results and handling the event.
        guard let match = entries.first(where: { target == nil || $0.id == target }) else {
            moveSelection(by: 0, in: entries)
            return
        }
        open(match)
    }

    func open(_ result: SettingsSearch.Entry) {
        show(result.tab)
        destination = Destination(target: result.id)
    }

    func clearHighlight(_ visit: Destination) {
        if destination == visit { destination = nil }
    }

    func show(_ tab: PreferencesTab) {
        search("")
        guard tab != selectedTab else { return }
        history.removeSubrange((position + 1)...)
        history.append(tab)
        position += 1
    }

    func goBack() {
        guard canGoBack else { return }
        search("")
        position -= 1
    }

    func goForward() {
        guard canGoForward else { return }
        search("")
        position += 1
    }
}
