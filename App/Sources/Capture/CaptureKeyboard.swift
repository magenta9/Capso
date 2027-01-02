import AppKit

/// Nonactivating controls can respond while the user is in another app.
/// A key sent to a Capso window belongs to that window alone.
@MainActor
enum CaptureKeyboard {
    // Both taps are attached to the main run loop. Disable notifications carry no key.
    nonisolated static func isKeyDown(_ type: CGEventType, resume: @MainActor () -> Void) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MainActor.assumeIsolated { resume() }
        }
        return type == .keyDown
    }

    static func accepts(_ target: NSWindow?, for windows: NSWindow?...) -> Bool {
        guard let target else { return true }
        return windows.contains { $0 === target }
    }
}

/// Ignore each shortcut modifier until its first release, even if the release happens during freeze.
@MainActor
final class SelectionDragModifiers {
    private var held: NSEvent.ModifierFlags
    private var local: Any?
    private var global: Any?

    init(launchedWith modifiers: NSEvent.ModifierFlags) {
        held = modifiers.intersection([.shift, .option])
        guard !held.isEmpty else { return }
        // Catch a release followed by a second press while waiting for the overlay.
        local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.held.formIntersection(event.modifierFlags)
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.held.formIntersection(event.modifierFlags)
        }
    }

    isolated deinit { stopObserving() }

    private func stopObserving() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
    }

    func finishLaunch(with flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        held.formIntersection(flags)
        stopObserving()
    }

    func effective(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        held.formIntersection(flags)
        return flags.subtracting(held)
    }

    func squareLock(for flags: NSEvent.ModifierFlags) -> Bool {
        effective(flags).contains(.shift)
    }
}
