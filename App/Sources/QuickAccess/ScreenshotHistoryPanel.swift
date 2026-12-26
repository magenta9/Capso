import AppKit
import CaptureKit
import Carbon.HIToolbox

struct ScreenshotHistoryItem: Identifiable, Equatable {
    let id: UUID
    let mode: CaptureMode
    let title: String
    let timestamp: Date
    let thumbnail: CGImage
    var pixelSize: CGSize?
    var isAnnotated = false
}

@MainActor
final class ScreenshotHistoryPanel: NSPanel {
    private let history: ScreenshotHistoryView
    private var onRestore: ((UUID) -> Void)?
    private var onAnnotate: ((UUID) -> Void)?
    private var onClear: (() -> Void)?
    private var onClose: (() -> Void)?
    private var clickMonitors: [Any] = []

    var selectedID: UUID? { history.selectedID }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        items: [ScreenshotHistoryItem],
        selectedID: UUID?,
        onRestore: @escaping (UUID) -> Void,
        onAnnotate: @escaping (UUID) -> Void,
        onClear: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        history = ScreenshotHistoryView(items: items, selectedID: selectedID)
        self.onRestore = onRestore
        self.onAnnotate = onAnnotate
        self.onClear = onClear
        self.onClose = onClose
        super.init(contentRect: history.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = String(localized: "Screenshot History")
        applyCapsoTier(.darkHUD)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isRestorable = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        animationBehavior = .none
        contentView = history
        history.restoreButton.target = self
        history.restoreButton.action = #selector(restore)
        history.closeButton.target = self
        history.closeButton.action = #selector(performClose(_:))
        history.onAnnotate = { [weak self] id in
            guard let self, let onAnnotate = self.onAnnotate else { return }
            self.close()
            onAnnotate(id)
        }
        let menu = NSMenu()
        let clear = menu.addItem(withTitle: String(localized: "Clear History"), action: #selector(clearHistory), keyEquivalent: "")
        clear.target = self
        clear.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        history.menu = menu
    }

    func show(on screen: NSScreen) {
        guard onClose != nil else { return }
        if isVisible {
            makeKeyAndOrderFront(nil)
            return
        }
        let visible = screen.visibleFrame
        let size = history.fittedSize(in: visible.size)
        setFrame(NSRect(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2).rounded(),
            width: size.width, height: size.height
        ), display: true)
        history.layoutSubtreeIfNeeded()
        makeKeyAndOrderFront(nil)
        guard clickMonitors.isEmpty, onClose != nil else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        clickMonitors = [
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                if event.window !== self { self?.close() }
                return event
            },
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.close() }
        ].compactMap { $0 }
    }

    func updateItems(_ items: [ScreenshotHistoryItem]) {
        guard onClose != nil else { return }
        guard !items.isEmpty else { close(); return }
        history.updateItems(items)
    }

    override func resignKey() {
        super.resignKey()
        close()
    }

    override func sendEvent(_ event: NSEvent) {
        guard onClose != nil else { return }
        if event.type == .leftMouseDown, event.modifierFlags.contains(.control), let menu = history.menu {
            NSMenu.popUpContextMenu(menu, with: event, for: history)
        } else if event.type == .scrollWheel, !event.modifierFlags.contains(.control) {
            history.scrollWheel(with: event)
        } else if event.type != .keyDown || !handleKey(event) {
            super.sendEvent(event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKey(event) { super.keyDown(with: event) }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard onClose != nil else { return true }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        switch Int(event.keyCode) {
        case kVK_LeftArrow: history.move(by: -1)
        case kVK_RightArrow: history.move(by: 1)
        case kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter:
            guard !event.isARepeat else { return true }
            EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
            if Int(event.keyCode) == kVK_Escape { close() } else { restore() }
        default: return false
        }
        return true
    }

    override func performClose(_ sender: Any?) { close() }
    override func cancelOperation(_ sender: Any?) { close() }

    @objc private func clearHistory() {
        guard let onClear else { return }
        close()
        onClear()
    }

    @objc private func restore() {
        guard let selectedID, let onRestore else { return }
        close()
        onRestore(selectedID)
    }

    override func close() {
        guard let onClose else { return }
        self.onClose = nil
        onRestore = nil
        onAnnotate = nil
        onClear = nil
        history.stop()
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors.removeAll()
        super.close()
        onClose()
    }
}
