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
    private var position = 0
    private(set) var query = ""
    private(set) var selection = 0
    private(set) var destination: Destination?

    init(initialTab: PreferencesTab) {
        history = [initialTab]
    }

    var selectedTab: PreferencesTab { history[position] }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < history.count }
    var isSearching: Bool { query.contains { !$0.isWhitespace } }

    func search(_ text: String) {
        query = text
        selection = 0
        destination = nil
    }

    func moveSelection(by delta: Int, count: Int) {
        selection = max(0, min(selection + delta, count - 1))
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
