import Observation

@MainActor
@Observable
final class PreferencesNavigation {
    private var history: [PreferencesTab]
    private var position = 0

    init(initialTab: PreferencesTab) {
        history = [initialTab]
    }

    var selectedTab: PreferencesTab { history[position] }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < history.count }

    func show(_ tab: PreferencesTab) {
        guard tab != selectedTab else { return }
        history.removeSubrange((position + 1)...)
        history.append(tab)
        position += 1
    }

    func goBack() {
        guard canGoBack else { return }
        position -= 1
    }

    func goForward() {
        guard canGoForward else { return }
        position += 1
    }
}
