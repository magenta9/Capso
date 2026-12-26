import AppKit
import Combine

/// A capture can outlive its NSScreen. Use the current display's geometry and scale.
@MainActor
struct WindowScreenPlacement {
    let screens: [NSScreen]
    let main: NSScreen?

    static var current: Self { Self(screens: NSScreen.screens, main: NSScreen.main) }

    func screen(containingCenterOf frame: NSRect) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return screens.first { $0.frame.contains(center) }
    }

    func screen(
        for displayID: CGDirectDisplayID?,
        near anchor: NSRect? = nil,
        fallback: NSScreen? = nil
    ) -> NSScreen? {
        func online(_ id: CGDirectDisplayID?) -> NSScreen? {
            guard let id else { return nil }
            return screens.first { $0.displayID == id }
        }

        if let source = online(displayID) { return source }
        if let anchor {
            if let match = screen(containingCenterOf: anchor)
                ?? screens.first(where: { $0.visibleFrame.intersects(anchor) }) {
                return match
            }
        }
        return online(fallback?.displayID) ?? online(main?.displayID) ?? screens.first
    }

    static func centered(size: NSSize, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        return NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
    }

    /// Keep the user's zoom and move only the axes that can fit inside the display.
    static func constrained(_ proposed: NSRect, to visible: NSRect) -> NSRect {
        var frame = proposed
        // Dividing by the image aspect and multiplying back can overshoot by one representable value.
        if frame.width <= visible.width.nextUp {
            frame.size.width = min(frame.width, visible.width)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        }
        if frame.height <= visible.height.nextUp {
            frame.size.height = min(frame.height, visible.height)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        return frame
    }

    /// Screen notifications also fire for unrelated changes. Leave a user's placement alone
    /// as long as the window's center is still on a display.
    static func keepVisible(
        _ window: NSWindow,
        screens: @escaping () -> Self = { .current },
        imageHeightPerWidth: CGFloat? = nil,
        onRecovery: @escaping (NSScreen) -> Void = { _ in }
    ) -> AnyCancellable {
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak window] _ in
                MainActor.assumeIsolated {
                    guard let window else { return }
                    let layout = screens()
                    let frame = window.frame
                    guard layout.screen(containingCenterOf: frame) == nil,
                          let screen = layout.screen(for: window.screen?.displayID, near: frame) else { return }
                    let visible = screen.visibleFrame
                    var size = frame.size
                    if let imageHeightPerWidth, size.width > visible.width || size.height > visible.height {
                        // AppKit can round a window to whole points. Fit the original image instead.
                        let width = min(visible.width, visible.height / imageHeightPerWidth)
                        size = NSSize(width: width, height: min(visible.height, width * imageHeightPerWidth))
                        let minimum = window.minSize
                        if size.width < minimum.width || size.height < minimum.height {
                            // A subpoint short side must not raise the minimum on the other axis.
                            window.minSize = NSSize(width: min(minimum.width, size.width),
                                                    height: min(minimum.height, size.height))
                        }
                    }
                    window.setFrame(centered(size: size, in: visible), display: window.isVisible)
                    onRecovery(screen)
                }
            }
    }
}
