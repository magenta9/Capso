import AppKit

/// Nonactivating controls can respond while the user is in another app.
/// A key sent to a Capso window belongs to that window alone.
@MainActor
enum CaptureKeyboard {
    static func accepts(_ target: NSWindow?, for windows: NSWindow?...) -> Bool {
        guard let target else { return true }
        return windows.contains { $0 === target }
    }
}

/// The Shift that launched capture must be released before it can constrain a drag.
@MainActor
final class SelectionDragModifiers {
    private var inheritedShift: Bool
    private var local: Any?
    private var global: Any?

    init(launchedWith modifiers: NSEvent.ModifierFlags) {
        inheritedShift = modifiers.contains(.shift)
        guard inheritedShift else { return }
        // Catch a release followed by a second press while waiting for the overlay.
        local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observe(event.modifierFlags)
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observe(event.modifierFlags)
        }
    }

    isolated deinit { stopObserving() }

    private func stopObserving() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
    }

    func finishLaunch() {
        observe(NSEvent.modifierFlags)
        stopObserving()
    }

    private func observe(_ flags: NSEvent.ModifierFlags) {
        if !flags.contains(.shift) { inheritedShift = false }
    }

    func squareLock(for flags: NSEvent.ModifierFlags) -> Bool {
        observe(flags)
        return !inheritedShift && flags.contains(.shift)
    }
}
