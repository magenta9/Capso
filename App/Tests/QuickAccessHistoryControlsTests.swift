import AppKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class QuickAccessHistoryControlsTests: XCTestCase {
    func testHistoryAppearsAboveTheCardAndOffersBackOnlyOnOlderCaptures() throws {
        let settings = try makeSettings()
        let stack = CaptureResultStack(settings: settings)
        let window = try makeWindow(settings)
        window.historyID = UUID()
        var actions: [String] = []
        window.onShowHistory = { actions.append("history") }
        window.onBackToLatest = { actions.append("latest") }
        stack.present(window)
        defer { closeAll(stack) }
        let card = window.frame
        XCTAssertNil(window.accessoryPanel)

        window.updateHistory(count: 9, showsLatest: true)
        let accessory = try historyControls(on: window)
        XCTAssertTrue(accessory.isVisible)
        XCTAssertFalse(accessory.isKeyWindow)
        XCTAssertEqual(accessory.frame.minX, card.minX)
        XCTAssertEqual(accessory.frame.minY, card.maxY + 8)
        XCTAssertEqual(accessory.frame.height, 28)
        XCTAssertTrue(window.targetScreen.visibleFrame.contains(accessory.frame))
        try click(accessory, x: 16)
        try click(accessory, x: card.width - 16)
        XCTAssertEqual(actions, ["history"])
        window.updateHistory(count: 9, showsLatest: false)
        try click(accessory, x: card.width - 16)
        XCTAssertEqual(actions, ["history", "latest"])
        XCTAssertEqual(window.frame, card)
        window.delivery.begin(.save)
        try click(accessory, x: 16)
        window.delivery.fail()
        try click(accessory, x: card.width - 16)
        XCTAssertEqual(actions, ["history", "latest"])
        XCTAssertEqual(window.delivery.failed, .save)
        window.updateHistory(count: 0, showsLatest: false)
        XCTAssertNil(window.accessoryPanel)
        XCTAssertFalse(accessory.isVisible)
    }

    func testRevealExpandsThePageOfAnExistingCardWithoutReorderingOrReplacingIt() throws {
        let settings = try makeSettings()
        let stack = CaptureResultStack(settings: settings)
        let first = try makeWindow(settings)
        first.historyID = UUID()
        first.updateHistory(count: 2, showsLatest: false)
        stack.present(first)
        defer { closeAll(stack) }

        let capacity = QuickAccessStackGeometry.pageCapacity(
            visibleFrame: first.targetScreen.visibleFrame, windowSize: first.frame.size
        )
        try XCTSkipUnless(first.targetScreen.visibleFrame.height >= 444, "Requires room for two stacked cards.")
        // Fill the newest page and leave a neighbor immediately above the older screenshot.
        for _ in 0...capacity {
            let other = CaptureResultPanel(settings: settings, screen: first.targetScreen, allowsAutoDismiss: false)
            other.shouldReduceMotion = { true }
            stack.present(other)
        }
        let order = stack.panels.map(ObjectIdentifier.init)
        XCTAssertFalse(first.isVisible)
        stack.setCollapsed(true)
        stack.reveal(first)
        XCTAssertFalse(stack.isCollapsed)
        XCTAssertTrue(first.isVisible)
        XCTAssertFalse(first.isCollapsed)
        XCTAssertEqual(first.page.index, 1)
        XCTAssertEqual(stack.panels.filter(\.isVisible).count, 2)
        XCTAssertEqual(stack.panels.map(ObjectIdentifier.init), order)

        let controls = try historyControls(on: first)
        XCTAssertEqual(first.page.count, 2)
        XCTAssertTrue(first.frame.contains(controls.frame))
        XCTAssertLessThanOrEqual(controls.frame.maxY, first.frame.maxY - 39, "Keep both page arrows clear")
        XCTAssertLessThanOrEqual(controls.frame.maxX, first.frame.maxX - 41, "Keep Close clear")
    }

    func testOnlyTheForegroundScreenshotOffersHistoryAcrossCollapseAndCapture() throws {
        let settings = try makeSettings()
        settings.quickAccessCardSize = .small
        let stack = CaptureResultStack(settings: settings)
        defer { closeAll(stack) }
        let older = try makeWindow(settings)
        let latest = try makeWindow(settings)
        let recording = CaptureResultPanel(settings: settings, screen: older.targetScreen, allowsAutoDismiss: false)
        recording.shouldReduceMotion = { true }
        for window in [older, latest] {
            window.historyID = UUID()
            window.updateHistory(count: 20, showsLatest: window === latest)
            stack.present(window)
        }
        XCTAssertNil(older.accessoryPanel)
        XCTAssertNotNil(latest.accessoryPanel)
        stack.present(recording)
        stack.reveal(older)
        XCTAssertNil(latest.accessoryPanel)
        let controls = try historyControls(on: older)
        XCTAssertTrue(controls.isVisible)
        XCTAssertFalse(controls.frame.intersects(latest.frame))
        XCTAssertFalse(controls.frame.intersects(recording.frame))
        XCTAssertEqual(older.frame.size, CGSize(width: 180, height: 101))
        var back = false
        older.onBackToLatest = { back = true }
        try click(controls, x: controls.frame.width - 16)
        XCTAssertTrue(back)

        XCTAssertTrue(stack.beginCapture())
        stack.reveal(older)
        XCTAssertFalse(controls.isVisible)
        XCTAssertFalse(older.isVisible)
        XCTAssertTrue(stack.endCapture())
        XCTAssertTrue(controls.isVisible)
        stack.setCollapsed(true)
        XCTAssertFalse(controls.isVisible)
        stack.setCollapsed(false)
        XCTAssertNotNil(older.accessoryPanel)
        stack.remove(older)
        older.close()
        XCTAssertNotNil(latest.accessoryPanel)
    }

    func testHistoryAttachedAfterPresentationLandsAboveTheCard() throws {
        let settings = try makeSettings()
        for (size, position, reducedMotion) in [(QuickAccessCardSize.default, QuickAccessPosition.bottomRight, false),
                                                (.small, .bottomLeft, false), (.small, .bottomRight, true)] {
            settings.quickAccessCardSize = size
            settings.quickAccessPosition = position
            let stack = CaptureResultStack(settings: settings)
            let window = try makeWindow(settings)
            window.historyID = UUID()
            window.shouldReduceMotion = { reducedMotion }
            defer {
                window.orderOut(nil)
                closeAll(stack)
            }

            // Resolve the real stack slot, then run the entrance off screen.
            XCTAssertFalse(stack.beginCapture())
            stack.present(window)
            let slot = window.frame
            let dx = try XCTUnwrap(NSScreen.screens.map(\.frame.maxX).max()) + 100 - slot.minX
            window.setFrame(slot.offsetBy(dx: dx, dy: 0), display: false)
            try XCTSkipIf(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
            XCTAssertTrue(stack.endCapture())
            window.updateHistory(count: 2, showsLatest: false)
            let controls = try historyControls(on: window)
            if !reducedMotion {
                XCTAssertTrue(controls.ignoresMouseEvents)
                let landed = expectation(that: \.ignoresMouseEvents, on: controls, willEqual: false)
                if size == .small {
                    let resizing = expectation(forNotification: NSWindow.didResizeNotification, object: window)
                    wait(for: [resizing], timeout: 3)
                    window.updateHistory(count: 3, showsLatest: false)
                }
                wait(for: [landed], timeout: 3)
            }
            XCTAssertFalse(controls.ignoresMouseEvents)
            XCTAssertTrue(controls.parent === window)
            XCTAssertEqual(controls.alphaValue, 1)
            XCTAssertEqual(window.frame, slot.offsetBy(dx: dx, dy: 0))
            XCTAssertEqual(controls.frame.minX, window.frame.minX)
            XCTAssertEqual(controls.frame.minY, window.frame.maxY + 8)
            XCTAssertEqual(controls.frame.size, NSSize(width: slot.width, height: 28))
            XCTAssertTrue(window.targetScreen.visibleFrame.contains(controls.frame.offsetBy(dx: -dx, dy: 0)))
        }
    }

    func testHistoryWaitsForTheCurrentSlotWhenRepositionedDuringEntrance() throws {
        let settings = try makeSettings()
        for animated in [false, true] {
            let window = try makeWindow(settings)
            defer { window.orderOut(nil); window.close() }
            window.shouldReduceMotion = { false }
            window.historyPlacement = QuickAccessHistoryControls.placement(for: window, frame: window.frame, avoiding: [])
            let x = try XCTUnwrap(NSScreen.screens.map(\.frame.maxX).max()) + 100
            window.setFrameOrigin(NSPoint(x: x, y: window.frame.minY))
            try XCTSkipIf(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
            let target = window.frame.offsetBy(dx: 90, dy: 42)
            window.show()
            window.updateHistory(count: 2, showsLatest: false)
            let controls = try historyControls(on: window)
            window.applyResolvedFrame(target, animated: animated)
            if animated {
                let landed = expectation(that: \.ignoresMouseEvents, on: controls, willEqual: false)
                wait(for: [landed], timeout: 3)
            }
            XCTAssertFalse(controls.ignoresMouseEvents)
            XCTAssertEqual(window.frame, target)
            XCTAssertEqual(controls.frame.minX, target.minX)
            XCTAssertEqual(controls.frame.minY, target.maxY + 8)
        }
    }

    func testHistoryStaysWithTheCardThroughEntranceSwipeAndExternalDrag() async throws {
        let settings = try makeSettings()
        let stack = CaptureResultStack(settings: settings)
        defer { closeAll(stack) }
        let window = try makeWindow(settings)
        window.historyID = UUID()
        window.shouldReduceMotion = { false }
        window.updateHistory(count: 2, showsLatest: true)
        stack.present(window)
        let controls = try historyControls(on: window)
        XCTAssertTrue(!controls.isVisible || controls.alphaValue == 0)
        let deadline = ContinuousClock.now + .seconds(2)
        while !window.canFollowPointer, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(controls.isVisible)
        XCTAssertEqual(controls.alphaValue, 1)
        XCTAssertEqual(controls.frame.minY, window.frame.maxY + 8, accuracy: 1)
        window.shouldReduceMotion = { true }
        for phase in [CGScrollPhase.began, .cancelled] {
            let scroll = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 1, wheel3: 0
            ))
            scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: scroll)))
            XCTAssertEqual(controls.alphaValue, phase == .began ? 0 : 1)
        }
        window.hideDuringExternalDrag()
        XCTAssertTrue(!controls.isVisible || controls.alphaValue == 0)
        window.finishExternalDrag(dropped: false)
        XCTAssertTrue(controls.isVisible)
        XCTAssertEqual(controls.alphaValue, 1)
    }

    func testHistoryHoldsExistingAndIncomingShotsIndependentlyOfSaveAndHover() throws {
        let settings = try makeSettings(autoClose: true)
        let stack = CaptureResultStack(settings: settings)
        defer { closeAll(stack) }
        let saved = try makeWindow(settings)
        let hovered = try makeWindow(settings)
        let recording = CaptureResultPanel(settings: settings, screen: saved.targetScreen, allowsAutoDismiss: false)
        recording.shouldReduceMotion = { true }
        stack.present(saved)
        openHistory(in: stack)
        stack.present(hovered)
        stack.present(recording)
        saved.suspendAutoDismiss()
        saved.resumeAutoDismiss()
        XCTAssertFalse(saved.canFollowPointer)
        XCTAssertFalse(hovered.canFollowPointer)
        XCTAssertTrue(recording.canFollowPointer)

        let closed = expectation(description: "Only the released card times out")
        saved.onClose = { closed.fulfill() }
        hovered.onClose = { XCTFail("History must not clear the hover hold") }
        saved.suspendAutoDismiss()
        hovered.pointerLocation = { [unowned hovered] in NSPoint(x: hovered.frame.midX, y: hovered.frame.midY) }
        hovered.hoverChanged(true)
        stack.historyPanel?.close()
        XCTAssertFalse(saved.canFollowPointer)
        saved.resumeAutoDismiss()
        XCTAssertTrue(saved.canFollowPointer)
        wait(for: [closed], timeout: 3)
    }

    func testReturningFromHistoryWhileHoveringThePillKeepsTheCardOpen() throws {
        let settings = try makeSettings(autoClose: true)
        let stack = CaptureResultStack(settings: settings)
        defer { closeAll(stack) }
        let window = try makeWindow(settings)
        window.historyID = UUID()
        window.updateHistory(count: 1, showsLatest: true)
        stack.present(window)
        openHistory(in: stack)
        let controls = try historyControls(on: window)
        let point = NSPoint(x: controls.frame.minX + 16, y: controls.frame.midY)
        window.pointerLocation = { point }
        let dismissed = expectation(description: "The pointer is still over the history entry")
        dismissed.isInverted = true
        window.onClose = { dismissed.fulfill() }
        stack.historyPanel?.close()
        wait(for: [dismissed], timeout: 1.2)

        let released = expectation(description: "Clearing history releases the pill's hover hold")
        window.onClose = { released.fulfill() }
        window.updateHistory(count: 0, showsLatest: false)
        wait(for: [released], timeout: 2.5)
    }

    func testHistoryClosingDuringCaptureWaitsForTheCardToAppearBeforeStartingItsTimer() throws {
        let settings = try makeSettings(autoClose: true)
        let stack = CaptureResultStack(settings: settings)
        defer { closeAll(stack) }
        openHistory(in: stack)
        XCTAssertFalse(stack.beginCapture())
        let window = try makeWindow(settings)
        window.historyID = UUID()
        window.updateHistory(count: 1, showsLatest: true)
        let dismissed = expectation(description: "An unseen card cannot time out")
        dismissed.isInverted = true
        window.onClose = { dismissed.fulfill() }
        stack.present(window)
        stack.historyPanel?.close()
        XCTAssertFalse(window.isVisible)
        wait(for: [dismissed], timeout: 1.2)
        XCTAssertTrue(stack.endCapture())
        XCTAssertTrue(window.isVisible)
    }

    func testClosingOrEvictingRetiresHistoryActionsEvenWhenTheWindowIsRetained() throws {
        let settings = try makeSettings()
        for reducedMotion in [false, true] {
            let window = try makeWindow(settings)
            window.shouldReduceMotion = { reducedMotion }
            window.onShowHistory = {}
            window.onBackToLatest = {}
            window.onDismissedUnused = {}
            window.slideOffLeftAndClose()
            XCTAssertTrue(window.isClosing)
            XCTAssertNil(window.onShowHistory)
            XCTAssertNil(window.onBackToLatest)
            XCTAssertNil(window.onDismissedUnused)
        }
    }

    private func openHistory(in stack: CaptureResultStack) {
        stack.historyPanel = ScreenshotHistoryPanel(
            items: [], selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: { [weak stack] in stack?.historyPanel = nil }
        )
    }

    private func historyControls(on window: QuickAccessWindow) throws -> NSWindow {
        let controls = try XCTUnwrap(window.accessoryPanel)
        XCTAssertTrue(NSApp.window(withWindowNumber: controls.windowNumber) === controls)
        return controls
    }

    private func click(_ window: NSWindow, x: CGFloat) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: window.frame.height / 2), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
    }

    private func makeSettings(autoClose: Bool = false) throws -> AppSettings {
        let suite = "QuickAccessHistoryControlsTests.\(UUID())"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.quickAccessAutoClose = autoClose
        settings.quickAccessAutoCloseInterval = 1
        settings.quickAccessFollowsPointer = false
        return settings
    }

    private func makeWindow(_ settings: AppSettings) throws -> QuickAccessWindow {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let result = CaptureResult(
            image: try XCTUnwrap(context.makeImage()), mode: .area, captureRect: CGRect(x: 0, y: 0, width: 8, height: 6)
        )
        let window = QuickAccessWindow(result: result, settings: settings, screen: try XCTUnwrap(NSScreen.main))
        window.shouldReduceMotion = { true }
        window.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }
        return window
    }

    private func closeAll(_ stack: CaptureResultStack) {
        for panel in stack.panels {
            stack.remove(panel)
            panel.close()
        }
    }
}
