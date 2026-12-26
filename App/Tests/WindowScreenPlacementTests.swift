import AppKit
import OCRKit
import Observation
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class WindowScreenPlacementTests: XCTestCase {
    func testWindowsOpenOnTheirSourceDisplay() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        try checkOpening(from: screen, on: screen)
    }

    func testWindowsOpenOnASecondaryDisplay() throws {
        let screens = NSScreen.screens
        try XCTSkipUnless(screens.count > 1, "Requires an extended desktop with two displays.")
        let source = try XCTUnwrap(screens.first { $0.displayID != NSScreen.main?.displayID })
        try checkOpening(from: source, on: source)
    }

    func testSelectedTextKeepsTheRequestLocationDuringAsynchronousReading() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let visible = screen.visibleFrame
        let initial = NSPoint(x: visible.minX + 250, y: visible.maxY - 80)
        let destination = NSScreen.screens.first { $0.displayID != screen.displayID } ?? screen
        var pointer = initial
        let settings = try makeSettings()
        settings.translationCardPosition = .belowSelection
        let coordinator = TranslationCoordinator(settings: settings, pointerLocation: { pointer })
        defer { coordinator.resultWindow?.close() }
        coordinator.isAccessibilityTrusted = { true }
        coordinator.readSelectedText = {
            pointer = NSPoint(x: destination.visibleFrame.maxX - 60, y: destination.visibleFrame.minY + 20)
            return "Sample text"
        }

        coordinator.translateSelectedText()
        let presented = expectation(description: "Selected text opened in the translation panel")
        withObservationTracking { _ = coordinator.resultWindow } onChange: { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 3)
        let panel = try XCTUnwrap(coordinator.resultWindow)
        XCTAssertEqual(panel.screen?.displayID, screen.displayID)
        XCTAssertEqual(panel.frame.midX, initial.x, accuracy: 1)
        XCTAssertEqual(panel.frame.maxY, initial.y - 12, accuracy: 1)
    }

    func testDetachedOrReconfiguredSourceUsesCurrentGeometryAndScale() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        for id in [kCGNullDirectDisplay, screen.displayID] {
            let snapshot = ScreenSnapshot(
                id: id, frame: NSRect(x: -8000, y: -4000, width: 1440, height: 900),
                scale: screen.backingScaleFactor == 2 ? 1 : 2
            )
            try checkOpening(from: snapshot, on: screen)
        }
    }

    func testNegativeOriginAndMixedScalesUseDisplayPointsForAllThreeWindows() throws {
        let primary = ScreenSnapshot(id: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
        let left = ScreenSnapshot(id: 2, frame: NSRect(x: -1600, y: -240, width: 1600, height: 1000), scale: 1)
        let layout = WindowScreenPlacement(screens: [primary, left], main: primary)
        let source = try XCTUnwrap(layout.screen(for: 2, near: primary.frame))
        let fallback = try XCTUnwrap(WindowScreenPlacement(screens: [primary], main: primary).screen(for: 2))
        XCTAssertTrue(source === left)
        XCTAssertTrue(fallback === primary)
        XCTAssertTrue(layout.screen(for: nil, near: NSRect(x: -70, y: 0, width: 90, height: 120)) === left)

        func preview(on screen: NSScreen) -> NSRect {
            PinnedScreenshotWindow.computeInitialLayout(
                imagePixelSize: NSSize(width: 600, height: 400),
                backingScaleFactor: screen.backingScaleFactor,
                anchorRect: nil, visibleFrame: screen.visibleFrame
            ).frame
        }
        XCTAssertEqual(preview(on: source), NSRect(x: -1100, y: 60, width: 600, height: 400))
        XCTAssertEqual(preview(on: fallback), NSRect(x: 570, y: 350, width: 300, height: 200))
        let ocr = OCRWindow.initialFrame(in: source.visibleFrame)
        XCTAssertEqual(ocr, NSRect(x: -1250, y: -15, width: 900, height: 550))
        let panelSize = NSSize(width: 420, height: 300)
        let pair = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: ocr, panelSize: panelSize, visibleFrame: source.visibleFrame
        )
        XCTAssertEqual(pair.companionFrame.minX, -1466)
        XCTAssertEqual(pair.panelFrame, NSRect(x: -554, y: 235, width: 420, height: 300))
        let panel = TranslationResultWindow.positionedFrame(
            size: panelSize, anchor: NSRect(x: -1575, y: -180, width: 30, height: 18),
            anchorScreen: source, position: .belowSelection
        )
        XCTAssertEqual(panel, NSRect(x: -1568, y: -150, width: 420, height: 300))
    }

    func testScreenChangeRecoversStrandedWindowsAndLeavesMovedWindowsAlone() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let image = try makeImage()
        let ocr = OCRWindow(image: image, anchorScreen: screen)
        let preview = QuickAccessPreviewWindow(image: image, anchorScreen: screen)
        let panel = TranslationResultWindow(settings: try makeSettings(), anchor: nil, anchorScreen: screen)
        defer {
            panel.close()
            preview.close()
            ocr.close()
        }
        ocr.show()
        preview.show()
        panel.showRecognizing()
        let controller = try XCTUnwrap(preview.floatingControllerForTesting)
        let content = controller.contentWindowForTesting
        content.adjustScale(by: 1.2, animate: false)
        let windows: [NSWindow] = [ocr, content, panel]
        let sizes = windows.map(\.frame.size)
        let leftEdge = try XCTUnwrap(NSScreen.screens.map(\.frame.minX).min())
        for window in windows {
            window.setFrameOrigin(NSPoint(x: leftEdge - window.frame.width - 100, y: screen.visibleFrame.minY + 40))
            // AppKit can leave the last 40 points of a titled panel on the desktop.
            let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
            XCTAssertFalse(NSScreen.screens.contains { $0.frame.contains(center) })
        }

        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        for window in windows {
            XCTAssertTrue(NSScreen.screens.contains { $0.visibleFrame.contains(window.frame) },
                          "\(type(of: window)) stranded at \(window.frame)")
        }
        XCTAssertEqual(windows.map(\.frame.size), sizes)
        XCTAssertEqual(controller.chromeWindowForTesting.frame, content.frame)

        let moved = NSPoint(x: screen.visibleFrame.minX + 37, y: screen.visibleFrame.minY + 76)
        for window in windows { window.setFrameOrigin(moved) }
        ocr.setFrame(NSRect(origin: moved, size: ocr.minSize), display: true)
        let movedFrames = windows.map(\.frame)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        ocr.session.display(
            [TextRegion(text: "Sample text", boundingBox: .zero, confidence: 1)], separator: "\n", detectLinks: false
        )
        ocr.show()
        ocr.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(windows.map(\.frame), movedFrames)
    }

    func testDetachedOCRAndTranslationReturnAsAPairUntilThePanelIsMoved() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let ocr = OCRWindow(image: try makeImage(), anchorScreen: screen)
        ocr.show()
        let panel = TranslationResultWindow(
            settings: try makeSettings(), anchor: nil, anchorScreen: screen, companionWindow: ocr
        )
        defer {
            panel.close()
            ocr.close()
        }
        panel.showRecognizing()
        let leftEdge = try XCTUnwrap(NSScreen.screens.map(\.frame.minX).min())
        for window in [ocr, panel] as [NSWindow] {
            window.setFrameOrigin(NSPoint(x: leftEdge - 1800, y: screen.visibleFrame.minY + 60))
        }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let visible = try XCTUnwrap(ocr.screen?.visibleFrame)
        XCTAssertTrue(visible.contains(ocr.frame))
        XCTAssertTrue(visible.contains(panel.frame))
        if visible.width >= ocr.frame.width + 12 + panel.frame.width + 24 {
            XCTAssertFalse(panel.frame.intersects(ocr.frame))
        }

        panel.setFrameOrigin(NSPoint(x: visible.minX + 45, y: visible.maxY - 250))
        let moved = panel.frame
        panel.showOCREmpty()
        XCTAssertEqual(panel.frame.minX, moved.minX, accuracy: 1)
        XCTAssertEqual(panel.frame.maxY, moved.maxY, accuracy: 1)
    }

    func testContentGrowthAfterMovingToAnEdgeStaysOnTheCurrentDisplay() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let visible = screen.visibleFrame
        let settings = try makeSettings()
        let preview = QuickAccessPreviewWindow(image: try makeImage(), anchorScreen: screen)
        let panel = TranslationResultWindow(settings: settings, anchor: nil, anchorScreen: screen)
        defer {
            panel.close()
            preview.close()
        }
        preview.show()
        panel.showRecognizing()
        let controller = try XCTUnwrap(preview.floatingControllerForTesting)
        let content = controller.contentWindowForTesting
        let moved = NSPoint(x: visible.minX + 2, y: visible.minY + 2)
        content.setFrameOrigin(moved)
        panel.setFrameOrigin(moved)
        content.adjustScale(by: 1.2, animate: false)
        panel.showCompose(options: TranslationRequestOptions(settings: settings))

        XCTAssertTrue(visible.contains(content.frame), "Preview grew off screen to \(content.frame)")
        XCTAssertEqual(content.frame.minX, visible.minX, accuracy: 1)
        XCTAssertEqual(content.frame.minY, visible.minY, accuracy: 1)
        XCTAssertEqual(controller.chromeWindowForTesting.frame, content.frame)
        XCTAssertTrue(visible.contains(panel.frame), "Translation grew off screen to \(panel.frame)")
        XCTAssertEqual(panel.frame.minX, moved.x, accuracy: 1)
        XCTAssertEqual(panel.frame.minY, visible.minY, accuracy: 1)
        let top = panel.frame.maxY
        panel.showOCREmpty()
        XCTAssertEqual(panel.frame.maxY, top, accuracy: 1)
    }

    private func checkOpening(from source: NSScreen, on screen: NSScreen) throws {
        let image = try makeImage()
        let settings = try makeSettings()
        let ocr = OCRWindow(image: image, anchorScreen: source)
        let preview = QuickAccessPreviewWindow(image: image, anchorScreen: source)
        let panel = TranslationResultWindow(settings: settings, anchor: nil, anchorScreen: source)
        defer {
            panel.close()
            preview.close()
            ocr.close()
        }

        let controller = try XCTUnwrap(preview.floatingControllerForTesting)
        let content = controller.contentWindowForTesting
        let visible = screen.visibleFrame
        let windows: [NSWindow] = [ocr, content, panel]
        for window in windows {
            guard visible.contains(window.frame) else {
                return XCTFail("\(type(of: window)) would open outside \(visible) at \(window.frame)")
            }
        }

        ocr.show()
        preview.show()
        panel.showCompose(options: TranslationRequestOptions(settings: settings))
        for window in windows {
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.screen?.displayID, screen.displayID, "\(type(of: window))")
            XCTAssertTrue(visible.contains(window.frame), "\(type(of: window)) \(window.frame) outside \(visible)")
            XCTAssertEqual(window.frame.midX, visible.midX, accuracy: 1, "\(type(of: window))")
            XCTAssertEqual(window.frame.midY, visible.midY, accuracy: 1, "\(type(of: window))")
        }
        XCTAssertEqual(content.frame.width, 600 / screen.backingScaleFactor, accuracy: 1)
        XCTAssertEqual(controller.chromeWindowForTesting.frame, content.frame)
    }

    private func makeSettings() throws -> AppSettings {
        let suite = "WindowScreenPlacementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.translationCardPosition = .centerScreen
        settings.translationAutoDismiss = .manual
        settings.translationAutoCopy = false
        return settings
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}

// Represents an old NSScreen retained by a capture. The host's display list stays untouched.
private final class ScreenSnapshot: NSScreen {
    let id: CGDirectDisplayID
    let bounds: NSRect
    let scale: CGFloat

    init(id: CGDirectDisplayID, frame: NSRect, scale: CGFloat) {
        self.id = id
        bounds = frame
        self.scale = scale
        super.init()
    }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds.insetBy(dx: 20, dy: 32) }
    override var backingScaleFactor: CGFloat { scale }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): id]
    }
}
