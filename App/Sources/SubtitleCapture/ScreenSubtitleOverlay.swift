import AppKit
import CaptureKit
import KeyboardShortcuts
import SubtitleKit
import SwiftUI

/// Only the band editor receives pointer events over the movie. During playback
/// the border is passive and the player owns its keyboard and mouse again.
@MainActor
final class ScreenSubtitleOverlay {
    let model: ScreenSubtitleModel
    private let selection: CGRect
    private let visibleFrame: CGRect
    private let controls: SubtitleControlsPanel
    private let border: NSPanel
    private let band: NSPanel
    private let preview: NSPanel
    private var closed = false
    private let shortcutEvents: () -> AsyncStream<KeyboardShortcuts.EventType>
    private var shortcutTask: Task<Void, Never>?
    private var globalEscape: Any?
    private var localKeys: Any?
    private var consumedKeys = Set<UInt16>()

    init(
        controller: SubtitleCaptureController, selection: CGRect, screen: NSScreen,
        shortcutEvents: @escaping () -> AsyncStream<KeyboardShortcuts.EventType> = {
            KeyboardShortcuts.events(for: .appendSubtitle)
        }
    ) {
        self.shortcutEvents = shortcutEvents
        let rect = selection.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        self.selection = rect
        visibleFrame = screen.visibleFrame
        let layout = LongCaptureLayout(selection: rect, visibleFrame: screen.visibleFrame, mode: .subtitles)
        model = ScreenSubtitleModel(controller: controller, previewVisible: layout.previewOutside)
        controls = SubtitleControlsPanel(contentRect: layout.controls, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
        border = Self.makePanel(rect.insetBy(dx: -3, dy: -3))
        band = Self.makePanel(rect)
        preview = Self.makePanel(layout.preview)
        Self.configure(controls)
        border.ignoresMouseEvents = true
        border.hasShadow = false
        border.contentView = ScrollCaptureBorderView(frame: CGRect(origin: .zero, size: border.frame.size))
        band.hasShadow = false
        @Bindable var session = controller.session
        band.installSubtitleContent(SubtitleHost(rootView: SubtitleBandOverlay(band: $session.band, showsDragHint: true)))
        preview.installSubtitleContent(SubtitleHost(rootView: ScreenSubtitlePreview(model: model)))
        controls.installSubtitleContent(SubtitleHost(rootView: ScreenSubtitleControls(model: model)))
        model.onChange = { [weak self] in self?.update() }
        controller.onActivityChange = { [weak self] in self?.update() }
    }

    isolated deinit { close() }

    private static func makePanel(_ rect: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configure(panel)
        return panel
    }

    private static func configure(_ panel: NSPanel) {
        panel.level = .floating
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    var bandIsInteractive: Bool { band.isVisible }
    var previewIsVisible: Bool { preview.isVisible }
    var controlsFrame: CGRect { controls.frame }

    func show() {
        guard !closed, localKeys == nil else { return }
        localKeys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, handleKey(event) else { return event }
            return nil
        }
        globalEscape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty else { return }
            self?.cancelIfActive()
        }
        update()
    }

    private func update() {
        guard !closed else { return }
        updateShortcut()
        guard model.controller.activity != .choosingFile, model.controller.activity != .closed else {
            hide()
            return
        }
        let layout = LongCaptureLayout(
            selection: selection, visibleFrame: visibleFrame, mode: .subtitles, error: model.controller.message
        )
        if controls.frame != layout.controls { controls.setFrame(layout.controls, display: true) }
        if !border.isVisible { border.orderFrontRegardless() }
        // Keep the stacking order stable across repeated reads from the player.
        let showingBand = model.editingBand && !band.isVisible
        if showingBand { band.orderFrontRegardless() }
        if !model.editingBand && band.isVisible { band.orderOut(nil) }
        if model.previewVisible {
            if preview.frame != layout.preview { preview.setFrame(layout.preview, display: true) }
            if !preview.isVisible || showingBand { preview.orderFrontRegardless() }
        } else if preview.isVisible {
            preview.orderOut(nil)
        }
        if !controls.isVisible || showingBand { controls.orderFrontRegardless() }
        controls.acceptsCaptureKeys = model.editingBand || model.controller.isConfirmingDiscard
        if controls.acceptsCaptureKeys {
            controls.makeKey()
        } else if controls.isKeyWindow {
            controls.resignKey()
        }
    }

    private func updateShortcut() {
        guard model.usesAppendShortcut else {
            shortcutTask?.cancel()
            shortcutTask = nil
            return
        }
        guard shortcutTask == nil else { return }
        let events = shortcutEvents()
        shortcutTask = Task { @MainActor [weak model] in
            var held = false
            for await event in events {
                guard !Task.isCancelled, let model else { return }
                if event == .keyUp {
                    held = false
                } else if !held {
                    held = true
                    guard model.usesAppendShortcut, model.controller.canCapture else { continue }
                    model.controller.capture()
                }
            }
        }
    }

    private var acceptsKeys: Bool {
        !closed && controls.isVisible && !SavePanelPresentation.isPresenting
            && NSApp.modalWindow == nil && RunLoop.current.currentMode != .eventTracking
            && model.controller.activity != .exporting
    }

    private func cancelIfActive() {
        guard acceptsKeys else { return }
        model.cancel()
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let code = event.keyCode
        guard code == 53 || code == 36 || code == 76 else { return false }
        if event.type == .keyUp { return consumedKeys.remove(code) != nil }
        if event.isARepeat { return consumedKeys.contains(code) }
        consumedKeys.remove(code)
        let target = event.window ?? NSApp.keyWindow
        guard CaptureKeyboard.accepts(target, for: controls, preview, band) else { return false }
        guard acceptsKeys, event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty,
              !(target?.firstResponder is NSText),
              (target?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        guard code == 53 || (controls.acceptsCaptureKeys && !model.isBusy) else { return false }
        consumedKeys.insert(code)
        if code == 53 || model.controller.isConfirmingDiscard {
            model.cancel()
        } else if model.phase == .ready {
            model.start()
        } else {
            model.applyBand()
        }
        return true
    }

    private func hide() {
        for panel in [border, band, preview, controls] { panel.orderOut(nil) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        model.onChange = nil
        model.controller.onActivityChange = nil
        shortcutTask?.cancel()
        shortcutTask = nil
        if let localKeys { NSEvent.removeMonitor(localKeys) }
        if let globalEscape { NSEvent.removeMonitor(globalEscape) }
        localKeys = nil
        globalEscape = nil
        hide()
    }
}

private final class SubtitleControlsPanel: NSPanel {
    var acceptsCaptureKeys = true
    override var canBecomeKey: Bool { acceptsCaptureKeys }
}

private final class SubtitleHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
