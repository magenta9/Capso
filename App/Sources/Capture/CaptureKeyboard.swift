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
