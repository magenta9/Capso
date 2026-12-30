import AppKit
import Observation

@MainActor @Observable
final class QuickAccessDelivery {
    enum Action {
        case copy, save, saveAs, export

        var title: String {
            switch self {
            case .copy: String(localized: "Copying…")
            case .save, .saveAs: String(localized: "Saving…")
            case .export: String(localized: "Exporting…")
            }
        }
    }

    private(set) var action: Action?
    private var failureMessage: String?
    var failure: String? { busy ? nil : failureMessage }
    var hasUploadFailure = false
    @ObservationIgnored private var retryAction: (() -> Void)?
    var busy: Bool { action != nil }
    var holdsCard: Bool { busy || failure != nil }

    func begin(_ action: Action) -> Bool {
        guard !busy else { return false }
        self.action = action
        return true
    }

    func cancelSaveAs() {
        // Choosing a different destination is optional. Cancel must leave the
        // previous failure and its original retry action available.
        if action == .saveAs { action = nil }
    }

    func clear() {
        action = nil
        failureMessage = nil
        retryAction = nil
    }

    func fail(_ message: String, retry: @escaping () -> Void) {
        action = nil
        failureMessage = message
        retryAction = retry
    }

    func retry() {
        guard let retryAction, !busy else { return }
        retryAction()
    }
}

@MainActor @Observable
final class QuickAccessPage {
    var index = 0
    var count = 1
    @ObservationIgnored var navigate: ((Int) -> Void)?
}
