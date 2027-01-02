import AppKit

enum SelectedTextReader {
    @MainActor private static var pendingCopy: Task<String?, Never>?
    private static let protectedTypes: Set<String> = [
        "com.apple.pasteboard.promised-file-url", "com.apple.pasteboard.promised-file-content-type",
        "com.apple.NSFilePromiseItemMetaData", "Apple files promise pasteboard type",
        "org.nspasteboard.ConcealedType", "com.apple.pasteboard.concealed",
    ]

    @MainActor
    static func readSelectedText() async -> String? {
        if let text = accessibilitySelectedText() {
            return text
        }
        return await copySelectedText()
    }

    @MainActor
    private static func accessibilitySelectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success else {
            return nil
        }
        guard let focusedValue else { return nil }
        let focused = focusedValue as! AXUIElement

        var selectedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            &selectedValue
        ) == .success else {
            return nil
        }
        return cleaned(selectedValue as? String)
    }

    @MainActor
    static func copySelectedText(
        pasteboard: NSPasteboard = .general,
        postCopy: @MainActor () -> Void = postCopyShortcut
    ) async -> String? {
        while let pendingCopy {
            _ = await pendingCopy.value
        }
        guard !Task.isCancelled else { return nil }
        let original = pasteboard.changeCount
        guard let savedItems = backup(pasteboard, version: original),
              !Task.isCancelled, pasteboard.changeCount == original else { return nil }
        postCopy()
        // The posted keystroke can still arrive after the translation is cancelled.
        // Finish restoring the clipboard before another request can use it.
        let copy = Task<String?, Never> { @MainActor in
            defer { pendingCopy = nil }
            try? await Task.sleep(for: .milliseconds(120))
            let expected = original + 1
            guard pasteboard.changeCount == expected,
                  let items = pasteboard.pasteboardItems, !items.isEmpty,
                  !items.contains(where: isProtected) else { return nil }
            let copied = cleaned(pasteboard.string(forType: .string))
            guard pasteboard.changeCount == expected else { return nil }
            pasteboard.clearContents()
            if !savedItems.isEmpty {
                pasteboard.writeObjects(savedItems)
            }
            return copied
        }
        pendingCopy = copy
        let text = await copy.value
        return Task.isCancelled ? nil : text
    }

    private static func isProtected(_ item: NSPasteboardItem) -> Bool {
        item.types.contains { protectedTypes.contains($0.rawValue) }
    }

    @MainActor
    private static func backup(_ pasteboard: NSPasteboard, version: Int) -> [NSPasteboardItem]? {
        let items = pasteboard.pasteboardItems ?? []
        guard !items.isEmpty || (pasteboard.types ?? []).isEmpty,
              !items.contains(where: isProtected) else { return nil }
        var remaining = 4 * 1024 * 1024
        var saved: [NSPasteboardItem] = []
        for item in items {
            let types = item.types
            guard !types.isEmpty else { return nil }
            let copy = NSPasteboardItem()
            for type in types {
                guard pasteboard.changeCount == version,
                      let data = item.data(forType: type), data.count <= remaining,
                      copy.setData(data, forType: type) else { return nil }
                remaining -= data.count
            }
            saved.append(copy)
        }
        return saved
    }

    private static func postCopyShortcut() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private static func cleaned(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
