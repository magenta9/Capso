import AppKit
import SharedKit

@MainActor
final class RecordingPreviewWindow: CaptureResultPanel, NSMenuDelegate {
    var onEdit: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onDiscard: (() -> Void)?
    let state: RecordingPreviewState

    var isProtectedFromEviction: Bool {
        state.isSaving || state.delivery.failed != nil
    }

    override var canDismissBySwipe: Bool {
        !isProtectedFromEviction
    }

    init(
        thumbnail: NSImage?,
        videoURL: URL? = nil,
        duration: String,
        fileSize: String,
        state: RecordingPreviewState,
        settings: AppSettings,
        screen: NSScreen? = nil
    ) {
        self.state = state
        super.init(
            settings: settings,
            screen: screen,
            allowsAutoDismiss: false,
            cardSize: settings.quickAccessCardSize
        )
        onClose = { [weak self] in self?.requestClose() }
        host(RecordingPreviewView(
            cardSize: settings.quickAccessCardSize,
            thumbnail: thumbnail,
            videoURL: videoURL,
            duration: duration,
            fileSize: fileSize,
            state: state,
            onCopy: { [weak self] in self?.onCopy?() },
            onSave: { [weak self] in self?.onSave?() },
            onEdit: { [weak self] in self?.onEdit?() },
            onClose: { [weak self] in self?.requestClose() },
            onDiscard: { [weak self] in self?.onDiscard?() },
            page: page,
            onSaveAs: { [weak self] in self?.onSaveAs?() }
        ))
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        contentView?.menu = menu
        rebuildContextMenu()
    }

    func requestClose() {
        guard !isClosing, !state.isSaving else { return }
        state.stopPlayback()
        state.isConfirmingDiscard = true
    }

    override func performClose(_ sender: Any?) {
        requestClose()
    }

    override func moveOffPage(on screen: NSScreen) {
        state.stopPlayback()
        super.moveOffPage(on: screen)
    }

    override func close() {
        state.stopPlayback()
        super.close()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildContextMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
    }

    private func rebuildContextMenu() {
        guard let menu = contentView?.menu else { return }
        menu.removeAllItems()

        let busy = state.isSaving || state.isConfirmingDiscard

        let copyItem = makeMenuItem(
            title: String(localized: "Copy"),
            symbol: "doc.on.doc",
            action: #selector(menuCopy),
            keyEquivalent: "c",
            modifiers: [.command],
            enabled: !busy
        )
        let saveItem = makeMenuItem(
            title: String(localized: "Save"),
            symbol: "square.and.arrow.down",
            action: #selector(menuSave),
            keyEquivalent: "s",
            modifiers: [.command],
            enabled: !state.isSaving
        )
        let saveAsItem = makeMenuItem(
            title: String(localized: "Save As…"),
            symbol: "square.and.arrow.down.on.square",
            action: #selector(menuSaveAs),
            keyEquivalent: "s",
            modifiers: [.command, .shift],
            enabled: !state.isSaving
        )
        menu.addItem(copyItem)
        menu.addItem(saveItem)
        menu.addItem(saveAsItem)

        menu.addItem(.separator())
        menu.addItem(makeMenuItem(
            title: String(localized: "Edit"),
            symbol: "pencil.tip.crop.circle",
            action: #selector(menuEdit),
            keyEquivalent: "e",
            modifiers: [.command],
            enabled: !busy
        ))

        menu.addItem(.separator())
        menu.addItem(makeMenuItem(
            title: String(localized: "Close"),
            symbol: "xmark",
            action: #selector(menuClose),
            keyEquivalent: "",
            modifiers: [],
            enabled: !busy
        ))
    }

    private func makeMenuItem(
        title: String,
        symbol: String,
        action: Selector,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags,
        enabled: Bool
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.target = self
        item.isEnabled = enabled
        return item
    }

    @objc private func menuCopy() { onCopy?() }
    @objc private func menuSave() { onSave?() }
    @objc private func menuSaveAs() { onSaveAs?() }
    @objc private func menuEdit() { onEdit?() }
    @objc private func menuClose() { requestClose() }
}
