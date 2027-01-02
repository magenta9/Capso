import AppKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class PinnedScreenshotWindowPresentationTests: XCTestCase {
    func testClipboardPinUsesNonactivatingPanel() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testExistingPinDefaultsToActivatingWindow() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(window.activatesAppWhenShown)
    }

    func testCoordinatorRoutesClipboardContentToANonactivatingPin() throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        pasteboard.setString("Pinned clipboard text", forType: .string)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))

        coordinator.pinFromClipboard(pasteboard: pasteboard)

        let window = try XCTUnwrap(NSApp.windows.first {
            $0 is PinnedScreenshotWindow && !existingWindows.contains(ObjectIdentifier($0))
        } as? PinnedScreenshotWindow)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testThinPinsKeepTheirAspectRatioAndZoomInTheRequestedDirection() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        for (width, height) in [(56, 672), (672, 56), (80, 2560), (2560, 80)] {
            let window = PinnedScreenshotWindow(
                image: try makeImage(width: width, height: height), anchorRect: screen.visibleFrame,
                activatesApp: false, onCopy: {}, onSave: {}, onDidClose: { _ in }
            )
            defer { window.close() }
            let initial = window.frame
            let ratio = CGFloat(min(width, height)) / CGFloat(max(width, height))
            func checkFrame() {
                let size = window.frame.size
                XCTAssertEqual(min(size.width, size.height), max(size.width, size.height) * ratio, accuracy: 1)
                XCTAssertTrue(screen.visibleFrame.contains(window.frame))
            }
            func zoom(_ delta: Int32) throws {
                let event = try XCTUnwrap(CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0
                ))
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                window.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
            }
            checkFrame()
            var percent: Int?
            window.onScaleChanged = { percent = $0 }
            try zoom(-10)
            checkFrame()
            XCTAssertLessThan(window.frame.height, initial.height)
            XCTAssertLessThan(window.frame.width, initial.width)
            XCTAssertLessThan(try XCTUnwrap(percent), 100)
            try zoom(10)
            checkFrame()
            XCTAssertEqual(window.frame.width, initial.width, accuracy: 1)
            XCTAssertEqual(window.frame.height, initial.height, accuracy: 1)
            XCTAssertEqual(percent, 100)
            for _ in 0..<4 {
                try zoom(-5)
                try zoom(5)
            }
            XCTAssertEqual(window.frame.midX, initial.midX, accuracy: 0.5)
            XCTAssertEqual(window.frame.midY, initial.midY, accuracy: 0.5)
        }
    }

    func testThinPinFitsShortScreensAndResizesAroundItsTopLeftCorner() throws {
        let visible = NSRect(x: -1100, y: -80, width: 1100, height: 440)
        for pixels in [NSSize(width: 56, height: 672), NSSize(width: 8, height: 12000), NSSize(width: 12000, height: 8)] {
            let size = PinnedScreenshotWindow.initialSize(for: pixels, in: visible)
            XCTAssertLessThanOrEqual(size.height, visible.height)
            XCTAssertLessThanOrEqual(size.width, visible.width)
            XCTAssertEqual(size.width / size.height, pixels.width / pixels.height, accuracy: 0.00001)
        }

        let window = PinnedScreenshotWindow(
            image: try makeImage(width: 56, height: 672), anchorRect: nil, activatesApp: false,
            onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        defer { window.close() }
        let frame = window.frame
        let corner = NSPoint(x: frame.maxX - 10, y: frame.minY + 10)
        func mouse(_ type: NSEvent.EventType, dx: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: window.convertPoint(fromScreen: NSPoint(x: corner.x + dx, y: corner.y)),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        window.mouseDown(with: try mouse(.leftMouseDown, dx: 0))
        window.mouseDragged(with: try mouse(.leftMouseDragged, dx: -2))
        window.mouseDragged(with: try mouse(.leftMouseDragged, dx: -4))
        window.mouseUp(with: try mouse(.leftMouseUp, dx: -4))
        XCTAssertEqual(window.frame.width, frame.width - 4, accuracy: 1)
        XCTAssertEqual(window.frame.height, frame.height - 48, accuracy: 1)
        XCTAssertEqual(window.frame.minX, frame.minX)
        XCTAssertEqual(window.frame.maxY, frame.maxY)
    }

    func testPinControlsHaveSeparateHitTargetsOnThinImagesAndAfterResizing() {
        let panel = PinnedScreenshotChromeWindow(frame: NSRect(x: 120, y: 140, width: 56, height: 672))
        defer { panel.close() }
        let view = panel.chromeView
        for (width, height) in [(56, 672), (100, 67), (18, 600), (640, 22), (180, 140), (90, 132)] {
            panel.sync(to: NSRect(x: 120, y: 140, width: width, height: height))
            view.layoutSubtreeIfNeeded()
            let close = view.closeButton.frame
            let lock = view.lockButton.frame
            XCTAssertTrue(view.bounds.contains(close))
            XCTAssertTrue(view.bounds.contains(lock))
            XCTAssertFalse(close.intersects(lock))
            for button in [view.closeButton, view.lockButton] {
                let point = CGPoint(x: button.frame.midX, y: button.frame.midY)
                XCTAssertTrue(view.hitTest(view.convert(point, to: view.superview)) === button)
                if !view.zoomBadge.isHidden {
                    XCTAssertFalse(button.frame.intersects(view.zoomBadge.frame))
                    XCTAssertTrue(view.bounds.contains(view.zoomBadge.frame))
                }
            }
        }
    }

    private func makeImage(width: Int = 12, height: Int = 8) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
