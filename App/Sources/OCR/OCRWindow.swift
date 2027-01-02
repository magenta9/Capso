import AppKit
import Combine
import SwiftUI

@MainActor
final class OCRWindow: NSPanel {
    let session = OCRSession()
    var onClose: (() -> Void)?
    private var screenChanges: AnyCancellable?

    static func initialFrame(in visible: NSRect) -> NSRect {
        let size = NSSize(width: min(900, visible.width), height: min(550, visible.height))
        return NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    init(image: CGImage, anchorScreen: NSScreen?) {
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first
        let frame = Self.initialFrame(in: screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 550))
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        super.init(
            contentRect: Self.contentRect(forFrameRect: frame, styleMask: style),
            styleMask: style, backing: .buffered, defer: false
        )

        title = String(localized: "OCR — Text Recognition")
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        minSize = NSSize(width: 600, height: 400)
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        contentView = NSHostingView(rootView: OCRWindowView(image: image, session: session))
        setFrame(frame, display: false)
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let screen = NSScreen.main,
                          !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(self.frame) }) else { return }
                    self.setFrame(Self.initialFrame(in: screen.visibleFrame), display: true)
                }
            }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !handleShortcut(event) { super.sendEvent(event) }
    }

    override func cancelOperation(_ sender: Any?) {
        // A text input context that didn't consume Escape can pass it on to NSPanel.
        if let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
            return
        }
        super.cancelOperation(sender)
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let escape = modifiers.isEmpty && event.keyCode == 53
        let copy = modifiers == .command && (event.keyCode == 36 || event.keyCode == 76)
        let translate = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "t"
        guard escape || copy || translate else { return false }
        // The input method owns Escape, Return, and shortcuts while composing a character.
        guard (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        guard !event.isARepeat else { return true }
        if escape {
            close()
        } else if translate {
            session.translate()
            return true
        } else {
            session.copy()
            guard !isVisible else { return true }
        }
        EscapeKeyPressSwallower.shared.swallowRemainder(of: event)
        return true
    }

    override func close() {
        screenChanges = nil
        onClose?()
        onClose = nil
        super.close()
    }
}
