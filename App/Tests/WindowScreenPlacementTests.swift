import AppKit
import OCRKit
import Observation
import SharedKit
import TranslationKit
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

    func testPinsDiscardDetachedAnchorsAndKeepConnectedAnchors() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let visible = screen.visibleFrame
        let image = try makeImage(width: 200, height: 120)
        let detached = ScreenSnapshot(
            id: kCGNullDirectDisplay, frame: NSRect(x: -8000, y: -4000, width: 1440, height: 900), scale: 1
        )
        let anchor = NSRect(x: visible.minX + 32, y: visible.minY + 48, width: 200, height: 120)
        func pin(_ source: NSScreen?, _ rect: NSRect) -> NSRect {
            let window = PinnedScreenshotWindow(
                image: image, anchorRect: rect, anchorScreen: source, sourcePixelScale: 1,
                activatesApp: false, onCopy: {}, onSave: {}, onDidClose: { _ in }
            )
            defer { window.close() }
            return window.frame
        }
        for frame in [pin(detached, detached.frame), pin(detached, anchor), pin(nil, detached.frame)] {
            XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
            XCTAssertEqual(frame.midY, visible.midY, accuracy: 1)
        }
        XCTAssertEqual(pin(screen, anchor), anchor)
        XCTAssertEqual(pin(nil, anchor), anchor)
    }

    func testPinRecoveryUpdatesZoomLimitsWithoutChangingTheFrozenScale() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let large = ScreenSnapshot(
            id: screen.displayID, frame: NSRect(x: -20, y: -32, width: 1480, height: 1164), scale: 1
        )
        let small = ScreenSnapshot(
            id: kCGNullDirectDisplay, frame: NSRect(x: -20, y: -32, width: 1480, height: 864), scale: 2
        )
        var current = large
        let pin = PinnedScreenshotWindow(
            image: try makeImage(width: 200, height: 2000), anchorRect: nil, anchorScreen: screen,
            sourcePixelScale: 2, activatesApp: false,
            screenLayout: { WindowScreenPlacement(screens: [current], main: current) },
            onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        let chrome = PinnedScreenshotChromeWindow(frame: pin.frame, activatesApp: false)
        defer {
            chrome.close()
            pin.close()
        }
        pin.onFrameChanged = { chrome.sync(to: $0) }
        XCTAssertEqual(pin.baseDisplayWidth, 100)
        XCTAssertEqual(pin.minSize, NSSize(width: 100, height: 1000))
        pin.setFrameOrigin(NSPoint(x: -1800, y: 0))
        current = small
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let fitted = NSRect(x: 680, y: 0, width: 80, height: 800)
        XCTAssertEqual(pin.frame, fitted)
        XCTAssertEqual(chrome.frame, fitted)
        XCTAssertLessThanOrEqual(pin.minSize.width, fitted.width)
        XCTAssertLessThanOrEqual(pin.minSize.height, fitted.height)
        pin.adjustScale(by: 0.9, animate: false)
        XCTAssertLessThanOrEqual(pin.frame.width, fitted.width)
        XCTAssertTrue(small.visibleFrame.contains(pin.frame))
        pin.adjustScale(by: 1.5, animate: false)
        XCTAssertGreaterThan(pin.frame.width, fitted.width)
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame, fitted)
        XCTAssertEqual(chrome.frame, fitted)
        XCTAssertEqual(pin.baseDisplayWidth, 100)
        current = large
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame.width, 100)
        XCTAssertEqual(chrome.frame, pin.frame)
    }

    func testPinRecoveryUsesTheImageAspectEvenWhenTheOldWindowRoundedToPoints() throws {
        let display = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let full = ScreenSnapshot(id: display.displayID, frame: NSRect(x: 0, y: 0, width: 1480, height: 1164), scale: 2)
        let short = ScreenSnapshot(id: kCGNullDirectDisplay, frame: NSRect(x: 0, y: 0, width: 1480, height: 864), scale: 1)
        var current = full
        let pin = PinnedScreenshotWindow(
            image: try makeImage(width: 200, height: 2000), anchorRect: nil, sourcePixelScale: 2, activatesApp: false,
            screenLayout: { WindowScreenPlacement(screens: [current], main: current) },
            onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        defer { pin.close() }
        pin.setFrame(NSRect(x: -1800, y: 0, width: 100, height: 999), display: false)
        current = short
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        XCTAssertLessThanOrEqual(pin.minSize.width, 80)
        pin.adjustScale(by: 0.9, animate: false)
        XCTAssertTrue(short.visibleFrame.contains(pin.frame), "\(pin.frame)")
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame.height, 800)
        XCTAssertTrue(short.visibleFrame.contains(pin.frame), "\(pin.frame)")
    }

    func testSubpointPinMaintainsItsImageScaleAcrossFineScrollAndRecovery() throws {
        let short = pinDisplay(height: 949)
        let tall = pinDisplay(height: 1100, left: true)
        // At 12 px the image crosses one point in width between the two displays.
        for (pixels, initial) in [(8, short), (8, tall), (12, tall)] {
            var current = initial
            let pin = try makeZoomPin(width: pixels, height: 12000) { [current] }
            let chrome = PinnedScreenshotChromeWindow(frame: pin.frame, activatesApp: false)
            defer {
                chrome.close()
                pin.close()
            }
            let controls = chrome.chromeView
            pin.onFrameChanged = { chrome.sync(to: $0) }
            pin.onScaleChanged = { controls.showZoom($0) }
            let sourceHeight = initial.visibleFrame.height
            XCTAssertEqual(pin.baseDisplayWidth, sourceHeight * CGFloat(pixels) / 12000, accuracy: 0.000001)
            if initial === tall {
                current = short
                NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            }
            let fitted = pin.frame
            XCTAssertEqual(fitted.size, NSSize(width: 1, height: 949))
            let scroll = FineScrollEvent()
            func check(_ phase: String, height: CGFloat) {
                controls.layoutSubtreeIfNeeded()
                let hint = Int((height / sourceHeight * 100).rounded())
                XCTAssertEqual(pin.frame.height, height, accuracy: 1, phase)
                XCTAssertGreaterThanOrEqual(pin.minSize.width, 1)
                XCTAssertEqual(pin.contentView?.bounds.size, pin.frame.size)
                XCTAssertEqual(controls.zoomBadge.stringValue, "\(hint)%")
                XCTAssertFalse(controls.zoomBadge.isHiddenOrHasHiddenAncestor)
                XCTAssertEqual(chrome.frame.height, pin.frame.height)
                XCTAssertEqual(chrome.frame.midX, pin.frame.midX, accuracy: 1)
                XCTAssertGreaterThanOrEqual(chrome.frame.width, 56)
                for button in [controls.pinButton, controls.lockButton, controls.closeButton] {
                    let point = NSPoint(x: button.frame.midX, y: button.frame.midY)
                    XCTAssertTrue(controls.bounds.contains(button.frame))
                    XCTAssertFalse(controls.zoomBadge.frame.intersects(button.frame))
                    XCTAssertTrue(controls.hitTest(point) === button)
                }
            }
            scroll.vertical = -0.5
            pin.scrollWheel(with: scroll)
            check("down", height: 949)
            XCTAssertEqual(pin.frame, fitted)
            XCTAssertTrue(short.visibleFrame.contains(pin.frame))
            pin.resetScale(animate: false)
            check("reset", height: 949)
            scroll.vertical = 0.5
            pin.scrollWheel(with: scroll)
            check("up", height: 949 * exp(0.006))
            XCTAssertGreaterThan(pin.frame.height, 949)
            scroll.vertical = -0.5
            pin.scrollWheel(with: scroll)
            check("reverse", height: 949)
            XCTAssertEqual(pin.frame, fitted)
            if initial === tall {
                current = tall
                pin.setFrameOrigin(NSPoint(x: -600, y: 30))
                pin.resetScale(animate: false)
                check("back", height: 1100)
                XCTAssertTrue(tall.visibleFrame.contains(pin.frame))
            }
        }
    }

    func testTransposedSubpointPinAllowsShrinkingAndResetsToTheSource() throws {
        let screen = pinDisplay(height: 949)
        let narrow = ScreenSnapshot(id: .max, frame: NSRect(x: -660, y: -32, width: 640, height: 1013), scale: 1)
        var current = screen
        let pin = try makeZoomPin(width: 12000, height: 8) { [current] }
        defer { pin.close() }
        var percent: Int?
        pin.onScaleChanged = { percent = $0 }
        let first = pin.frame
        XCTAssertEqual(first.size, NSSize(width: 800, height: 1))
        XCTAssertGreaterThanOrEqual(pin.minSize.height, 1)
        let scroll = FineScrollEvent()
        scroll.vertical = -0.5
        pin.scrollWheel(with: scroll)
        XCTAssertLessThan(pin.frame.width, first.width)
        XCTAssertEqual(pin.frame.height, 1)
        XCTAssertEqual(percent, 99)
        pin.resetScale(animate: false)
        pin.adjustScale(by: 1.5, animate: false)
        XCTAssertEqual(pin.frame.size, NSSize(width: 1200, height: 1))
        XCTAssertEqual(percent, 150)
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame, first)
        XCTAssertEqual(percent, 100)
        current = narrow
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        XCTAssertEqual(pin.frame.size, NSSize(width: 600, height: 1))
        pin.scrollWheel(with: scroll)
        XCTAssertLessThan(pin.frame.width, 600)
        XCTAssertEqual(pin.frame.height, 1)
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame.width, 600)
        XCTAssertEqual(percent, 75)
    }

    func testRecoveryUsesLandedSizeAfterExternalResizeOrInterruptedZoom() throws {
        let left = pinDisplay(height: 1100, left: true)
        let right = pinDisplay(height: 949)
        for animating in [false, true] {
            var current = left
            let pin = try makeZoomPin(width: 600, height: 400) { [current] }
            defer { pin.close() }
            var percent: Int?
            pin.onScaleChanged = { percent = $0 }
            if animating {
                try sendZoomKey("=", to: pin)
            } else {
                pin.setFrame(NSRect(x: -800, y: 300, width: 180, height: 120), display: false)
            }
            let previous = pin.frame
            current = right
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            let landed = pin.frame
            XCTAssertEqual(landed.size, previous.size)
            XCTAssertTrue(right.visibleFrame.contains(landed))
            let scroll = FineScrollEvent()
            scroll.vertical = -0.5
            pin.scrollWheel(with: scroll)
            let width = min(landed.width, landed.height * 1.5) * exp(-0.006)
            XCTAssertLessThanOrEqual(pin.frame.width, landed.width)
            XCTAssertEqual(pin.frame.width, width, accuracy: 1)
            XCTAssertEqual(percent, Int((width / 300 * 100).rounded()))
        }
    }

    func testFineScrollOnTallPinKeepsItsDirectionAtOpenAndAfterRecovery() throws {
        let short = pinDisplay(height: 949)
        let tall = pinDisplay(height: 1100, left: true)
        for initial in [short, tall] {
            var current = initial
            let pin = try makeZoomPin { [current] }
            let chrome = PinnedScreenshotChromeWindow(frame: pin.frame, activatesApp: false)
            defer {
                chrome.close()
                pin.close()
            }
            pin.onFrameChanged = { chrome.sync(to: $0) }
            pin.onScaleChanged = { chrome.chromeView.showZoom($0) }
            if initial === tall {
                current = short
                NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            }
            let fitted = pin.frame
            let baseHeight = initial.visibleFrame.height
            XCTAssertEqual(fitted.height, 949)
            XCTAssertEqual(pin.baseDisplayWidth, baseHeight / 32)
            let scroll = FineScrollEvent()
            func step(_ delta: CGFloat, expectedSteps: Int) {
                let previous = pin.frame.height
                scroll.vertical = delta
                pin.scrollWheel(with: scroll)
                // Evaluate the net gesture against the source, independent of AppKit's intermediate frames.
                let height = 949 * exp(0.006 * CGFloat(expectedSteps))
                let percent = Int((height / baseHeight * 100).rounded())
                XCTAssertEqual(pin.frame.height, height, accuracy: 1)
                XCTAssertEqual(chrome.chromeView.zoomBadge.stringValue, "\(percent)%")
                XCTAssertEqual(chrome.frame.height, pin.frame.height)
                if expectedSteps == 0 {
                    XCTAssertEqual(pin.frame, fitted)
                    XCTAssertTrue(short.visibleFrame.contains(pin.frame))
                }
                if delta < 0 {
                    XCTAssertLessThanOrEqual(pin.frame.height, previous)
                } else {
                    XCTAssertGreaterThan(pin.frame.height, previous)
                }
            }
            for _ in 0..<3 { step(-0.5, expectedSteps: 0) }
            for index in 1...8 { step(0.5, expectedSteps: index) }
            for index in (0...7).reversed() { step(-0.5, expectedSteps: index) }
            pin.adjustScale(by: 1.5, animate: false)
            XCTAssertEqual(pin.frame.height, 949 * 1.5, accuracy: 1)
            XCTAssertEqual(chrome.frame.height, pin.frame.height)
            XCTAssertEqual(chrome.chromeView.zoomBadge.stringValue, initial === tall ? "129%" : "150%")
            pin.resetScale(animate: false)
            XCTAssertEqual(pin.frame, fitted)
            XCTAssertEqual(chrome.chromeView.zoomBadge.stringValue, initial === tall ? "86%" : "100%")
        }
    }

    func testPinResetFitsAtANoncentralOriginAfterFractionalRecovery() throws {
        let tall = pinDisplay(height: 1100, left: true)
        let short = pinDisplay(height: 768)
        var current = tall
        let pin = try makeZoomPin(width: 255, height: 4516) { [current] }
        defer { pin.close() }
        current = short
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        XCTAssertEqual(pin.frame.height, 768)
        pin.setFrame(NSRect(x: 400, y: -376, width: 65, height: 1152), display: false)
        XCTAssertEqual(pin.frame.width, 65)
        XCTAssertEqual(pin.frame.midY, 200)
        pin.resetScale(animate: false)
        XCTAssertTrue(short.visibleFrame.contains(pin.frame), "\(pin.frame)")
        XCTAssertEqual(pin.frame.height, 768)
        XCTAssertEqual(pin.frame.minY, 0)
    }

    func testPinResetOnAShorterDisplayWithoutDisconnectingTheSource() throws {
        let tall = pinDisplay(height: 1100, left: true)
        let short = pinDisplay(height: 800)
        let pin = try makeZoomPin(width: 200, height: 2000) { [tall, short] }
        defer { pin.close() }
        XCTAssertEqual(pin.frame.height, 1000)
        pin.setFrameOrigin(NSPoint(x: 450, y: -100))
        var target: NSRect?
        pin.onAnimateFrame = { target = $0 }
        try sendZoomKey("0", to: pin)
        XCTAssertEqual(try XCTUnwrap(target), NSRect(x: 460, y: 0, width: 80, height: 800))
        pin.resetScale(animate: false)
        XCTAssertTrue(short.visibleFrame.contains(pin.frame), "\(pin.frame)")
        XCTAssertEqual(pin.frame.height, 800)
        XCTAssertEqual(pin.minSize, NSSize(width: 80, height: 800))
        XCTAssertEqual(pin.baseDisplayWidth, 100)
        pin.setFrameOrigin(NSPoint(x: -500, y: 120))
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame.size, NSSize(width: 100, height: 1000))
        XCTAssertTrue(tall.visibleFrame.contains(pin.frame))
    }

    func testAnimatedPinZoomComposesKeyTargetsAndResetsTheChrome() async throws {
        let short = pinDisplay(height: 949)
        let pin = try makeZoomPin { [short] }
        let chrome = PinnedScreenshotChromeWindow(frame: pin.frame, activatesApp: false)
        defer {
            chrome.close()
            pin.close()
        }
        let fitted = pin.frame
        let settled = expectation(description: "Latest zoom completed")
        var targets: [NSRect] = []
        var percentages: [Int] = []
        pin.onAnimateFrame = { target in
            targets.append(target)
            chrome.sync(to: target, animated: true)
        }
        pin.onScaleChanged = { percentages.append($0) }
        pin.onFrameChanged = { frame in
            chrome.sync(to: frame)
            settled.fulfill()
        }

        for key in ["=", "=", "-", "0"] { try sendZoomKey(key, to: pin) }
        XCTAssertEqual(percentages, [110, 121, 110, 100])
        XCTAssertEqual(targets.count, 4)
        for (target, height) in zip(targets, [CGFloat(1043.9), 1148.29, 1043.9, 949]) {
            XCTAssertEqual(target.height, height, accuracy: 0.0001)
            XCTAssertEqual(target.width * 32, target.height, accuracy: 0.0001)
        }
        await fulfillment(of: [settled], timeout: 3)
        XCTAssertEqual(pin.frame, fitted)
        XCTAssertEqual(chrome.frame.height, fitted.height)
        XCTAssertEqual(chrome.frame.midX, fitted.midX, accuracy: 1)
    }

    func testManualPinResizeKeepsTheImageScaleForTheNextFineScroll() throws {
        let short = pinDisplay(height: 949)
        let pin = try makeZoomPin { [short] }
        defer { pin.close() }
        var percent: Int?
        pin.onScaleChanged = { percent = $0 }
        let corner = pin.convertPoint(toScreen: NSPoint(x: pin.frame.width - 10, y: 10))
        func resize(_ type: NSEvent.EventType, dx: CGFloat) throws -> NSEvent {
            let point = pin.convertPoint(fromScreen: NSPoint(x: corner.x + dx, y: corner.y))
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point,
                modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        pin.mouseDown(with: try resize(.leftMouseDown, dx: 0))
        pin.mouseDragged(with: try resize(.leftMouseDragged, dx: 1))
        XCTAssertEqual(pin.frame.height, 981)
        pin.mouseDragged(with: try resize(.leftMouseDragged, dx: 2))
        pin.mouseUp(with: try resize(.leftMouseUp, dx: 2))
        XCTAssertEqual(pin.frame.height, 1013)
        XCTAssertEqual(pin.frame.maxY, 949)
        XCTAssertEqual(percent, 107)
        let scroll = FineScrollEvent()
        scroll.vertical = -0.5
        pin.scrollWheel(with: scroll)
        XCTAssertEqual(pin.frame.height, 1007, accuracy: 1)
        XCTAssertEqual(percent, 106)
        pin.setFrame(NSRect(x: 400, y: 0, width: 30, height: 949), display: false)
        pin.scrollWheel(with: scroll)
        XCTAssertEqual(pin.frame.height, 949)
        XCTAssertEqual(percent, 100)
        pin.resetScale(animate: false)
        XCTAssertEqual(pin.frame.height, 949)
        XCTAssertEqual(percent, 100)
    }

    private func pinDisplay(height: CGFloat, left: Bool = false) -> ScreenSnapshot {
        let visible = NSRect(x: left ? -1480 : 0, y: 0, width: 1440, height: height)
        return ScreenSnapshot(
            id: left ? .max : kCGNullDirectDisplay,
            frame: visible.insetBy(dx: -20, dy: -32), scale: left ? 1 : 2
        )
    }

    private func makeZoomPin(
        width: Int = 80, height: Int = 2560, screens: @escaping () -> [NSScreen]
    ) throws -> PinnedScreenshotWindow {
        PinnedScreenshotWindow(
            image: try makeImage(width: width, height: height), anchorRect: nil, sourcePixelScale: 2,
            activatesApp: false, screenLayout: {
                let displays = screens()
                return WindowScreenPlacement(screens: displays, main: displays.first)
            },
            onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
    }

    private func sendZoomKey(_ key: String, to pin: PinnedScreenshotWindow) throws {
        let code = try XCTUnwrap(["0": UInt16(29), "-": 27, "=": 24][key])
        pin.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: pin.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: code
        )))
    }

    func testPairingAcrossOffsetDisplaysKeepsTheCompanionWhereTheUserMovedIt() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let originX = screen.frame.minX
        let originY = min(screen.frame.minY, screen.visibleFrame.maxY - 900)
        let firstFrame = NSRect(x: originX, y: originY, width: 1440, height: 900)
        let first = ScreenSnapshot(id: screen.displayID, frame: firstFrame, scale: 2)
        let next = ScreenSnapshot(id: kCGNullDirectDisplay, frame: firstFrame.offsetBy(dx: 1440, dy: 480), scale: 1)
        let ocr = OCRWindow(image: try makeImage(), anchorScreen: screen)
        defer { ocr.close() }
        ocr.show()
        let moved = NSRect(x: originX + 1000, y: originY + 320, width: 900, height: 550)
        XCTAssertGreaterThan(moved.intersection(first.frame).width * moved.intersection(first.frame).height,
                             moved.intersection(next.frame).width * moved.intersection(next.frame).height)
        XCTAssertTrue(next.frame.contains(NSPoint(x: moved.midX, y: moved.midY)))
        ocr.setFrame(moved, display: true)
        XCTAssertEqual(ocr.frame, moved)
        let panel = TranslationResultWindow(
            settings: try makeSettings(), anchor: nil, anchorScreen: screen, companionWindow: ocr,
            screenLayout: { WindowScreenPlacement(screens: [first, next], main: first) }
        )
        defer { panel.close() }
        panel.showRecognizing()
        panel.showOCREmpty()
        XCTAssertEqual(ocr.frame, moved)
        XCTAssertEqual(panel.frame.maxX, moved.minX - 12)
        XCTAssertTrue(first.visibleFrame.contains(panel.frame))
    }

    func testLongTranslationFitsAShortDisplayInEveryPlacementMode() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let short = ScreenSnapshot(id: screen.displayID, frame: NSRect(x: 0, y: 0, width: 1440, height: 504), scale: 2)
        let settings = try makeSettings()
        let text = String(repeating: "Test line\n", count: 32)
        let region = TextRegion(text: text, boundingBox: .zero, confidence: 1)
        let remembered = TranslationResultWindow.lastRememberedOrigin
        defer { TranslationResultWindow.lastRememberedOrigin = remembered }
        TranslationResultWindow.lastRememberedOrigin = NSPoint(x: 80, y: 200)
        for position in [TranslationCardPosition.centerScreen, .rememberLast, .belowSelection] {
            settings.translationCardPosition = position
            let panel = TranslationResultWindow(
                settings: settings, anchor: NSRect(x: 300, y: 130, width: 30, height: 40), anchorScreen: screen,
                screenLayout: { WindowScreenPlacement(screens: [short], main: short) }
            )
            defer { panel.close() }
            panel.showTranslation(regions: [region], options: TranslationRequestOptions(settings: settings))
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(short.visibleFrame.contains(panel.frame), "\(position): \(panel.frame)")
            XCTAssertEqual(panel.frame.height, short.visibleFrame.height)
            XCTAssertEqual(panel.panelState.height, panel.frame.height)
            XCTAssertEqual(panel.contentView?.bounds.height, panel.frame.height)
        }
        let pair = TranslationResultWindow.pairedSideBySidePlacement(
            companionFrame: NSRect(x: 40, y: 44, width: 900, height: 400),
            panelSize: NSSize(width: 420, height: 520), visibleFrame: short.visibleFrame
        )
        XCTAssertTrue(short.visibleFrame.contains(pair.panelFrame), "\(pair.panelFrame)")
    }

    func testShortTranslationKeepsScrollableTextBetweenTheHeaderAndFooter() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let short = ScreenSnapshot(
            id: screen.displayID, frame: NSRect(x: 0, y: 0, width: 1440, height: 464), scale: 2
        )
        let settings = try makeSettings()
        let panel = TranslationResultWindow(
            settings: settings, anchor: nil, anchorScreen: screen,
            screenLayout: { WindowScreenPlacement(screens: [short], main: short) }
        )
        defer { panel.close() }
        var closed = false
        panel.onClose = { closed = true }
        let text = String(repeating: "Sample text on a short display.\n", count: 40)
        let source = TextRegion(text: text, boundingBox: .zero, confidence: 1)
        panel.showTranslation(regions: [source], options: TranslationRequestOptions(settings: settings))
        panel.panelState.cancelActiveTranslation(markCancelled: true)
        panel.panelState.parsedTranslationBlocks = TranslationTextBlockParser.parse(text)
        panel.panelState.phase = .done([
            TranslatedRegion(original: source, translation: text, detectedSource: Locale.Language(identifier: "en"))
        ])
        let view = try XCTUnwrap(panel.contentView)
        view.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))
        let body = scroll.convert(scroll.bounds, to: nil)
        XCTAssertEqual(panel.frame.height, 400)
        XCTAssertEqual(panel.panelState.height, panel.frame.height)
        XCTAssertGreaterThanOrEqual(body.minY, 24)
        XCTAssertLessThanOrEqual(body.maxY, panel.frame.height - 37)
        XCTAssertGreaterThan(body.height, 0)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, body.height)
        let close = NSPoint(x: panel.frame.width - 25, y: panel.frame.height - 18)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: close, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        XCTAssertTrue(closed)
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

    private func makeImage(width: Int = 600, height: Int = 400) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}

// Core Graphics' pixel scroll constructor only accepts whole points.
private final class FineScrollEvent: NSEvent {
    var vertical: CGFloat = 0
    override var scrollingDeltaY: CGFloat { vertical }
    override var scrollingDeltaX: CGFloat { 0 }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var momentumPhase: NSEvent.Phase { [] }
}

// Supplies display geometry without changing the host's NSScreen list.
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
