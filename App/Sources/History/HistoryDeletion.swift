import AppKit
import HistoryKit
import ShareKit

@MainActor
enum HistoryDeletion {
    static func alert(title: String, message: String, action: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        let confirm = alert.addButton(withTitle: action)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        let escape = CancelHandler()
        escape.cancelButton = cancel
        alert.window.contentView?.addSubview(escape)
        return alert
    }

    // A borderless panel may have no default key view when the sheet opens.
    private final class CancelHandler: NSView {
        weak var cancelButton: NSButton?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard [36, 53, 76].contains(event.keyCode),
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let cancelButton else { return super.performKeyEquivalent(with: event) }
            cancelButton.performClick(nil)
            return true
        }
    }
}

extension HistoryCoordinator {
    func cloudKey(for entry: HistoryEntry, using sharing: ShareCoordinator) -> String? {
        guard let url = entry.cloudURL.flatMap(URL.init(string:)) else { return nil }
        let key = url.lastPathComponent
        guard !key.isEmpty, sharing.destination.publicURL(for: key) == url else { return nil }
        return key
    }

    func confirmDelete(_ entries: [HistoryEntry]) {
        guard !entries.isEmpty, let window = browserWindow else { return }
        let title = entries.count == 1
            ? String(localized: "Delete capture?")
            : String(localized: "Delete \(entries.count) captures?")
        let alert = HistoryDeletion.alert(
            title: title,
            message: String(localized: "Deleting captures from this Mac also removes them from PDF collections."),
            action: String(localized: "Delete")
        )
        let sharing = shareCoordinator
        let linked = entries.filter { $0.cloudURL != nil }
        let owned = sharing.map { service in linked.count { cloudKey(for: $0, using: service) != nil } } ?? 0
        if owned < linked.count {
            alert.informativeText += "\n" + String(localized: "Files outside the current cloud destination will be kept.")
        }
        let cloudBox = owned > 0
            ? NSButton(checkboxWithTitle: String(localized: "Also delete from cloud"), target: nil, action: nil)
            : nil
        cloudBox?.state = .on
        alert.accessoryView = cloudBox
        alert.beginSheetModal(for: window) { [self] response in
            guard response == .alertSecondButtonReturn else { return }
            deleteEntries(entries, deletingCloudCopiesUsing: cloudBox?.state == .on ? sharing : nil)
        }
    }

    func confirmDeleteCollection(_ summary: HistoryCollectionSummary) {
        guard let window = browserWindow else { return }
        let alert = HistoryDeletion.alert(
            title: String(localized: "Delete PDF collection \"\(summary.collection.title)\"?"),
            message: String(localized: "Imported PDF pages will be removed. Regular screenshots from your history will be kept."),
            action: String(localized: "Delete")
        )
        alert.beginSheetModal(for: window) { [self] response in
            if response == .alertSecondButtonReturn { deleteCollection(summary.id) }
        }
    }

    func confirmRemove(_ entries: [HistoryEntry], from collectionID: UUID) {
        guard !entries.isEmpty, let window = browserWindow else { return }
        let alert = HistoryDeletion.alert(
            title: String(localized: "Remove from PDF Collection"),
            message: String(localized: "Screenshots stay in history. Imported pages are deleted if no other collection uses them."),
            action: String(localized: "Remove")
        )
        alert.beginSheetModal(for: window) { [self] response in
            if response == .alertSecondButtonReturn { removeEntries(entries, fromCollection: collectionID) }
        }
    }
}
