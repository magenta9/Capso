import AppKit
import Carbon.HIToolbox
import CaptureKit
import XCTest
@testable import Capso

@MainActor
final class ScreenshotHistoryPanelTests: XCTestCase {
    func testArrowKeysSelectWithoutWrappingAndReturnRestoresOnceAfterClosing() throws {
        let items = try [.fullscreen, .subtitles, .area].map(makeItem)
        var events: [String] = []
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: items[1].id,
            onRestore: { events.append($0.uuidString) },
            onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: { events.append("close") }
        )
        XCTAssertEqual(panel.selectedID, items[1].id)
        try send(kVK_RightArrow, to: panel)
        try send(kVK_RightArrow, to: panel)
        XCTAssertEqual(panel.selectedID, items.last?.id)
        try send(kVK_LeftArrow, to: panel)
        try send(kVK_LeftArrow, to: panel)
        try send(kVK_LeftArrow, to: panel)
        XCTAssertEqual(panel.selectedID, items.first?.id)
        try send(kVK_Return, to: panel, repeatKey: true)
        XCTAssertTrue(events.isEmpty)
        try send(kVK_Return, to: panel)
        panel.close()
        try send(kVK_ANSI_KeypadEnter, to: panel)
        XCTAssertEqual(events, ["close", items[0].id.uuidString])
    }

    func testMissingSelectionFallsBackToFirstAndEscapeDismissesOnlyOnce() throws {
        let item = try makeItem(.window)
        var closeCount = 0
        let panel = ScreenshotHistoryPanel(
            items: [item], selectedID: UUID(),
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: { closeCount += 1 }
        )
        XCTAssertEqual(panel.selectedID, item.id)
        try send(kVK_Escape, to: panel, repeatKey: true)
        XCTAssertEqual(closeCount, 0)
        try send(kVK_Escape, to: panel)
        XCTAssertEqual(closeCount, 1)
        panel.performClose(nil)
        try send(kVK_Return, to: panel)
        XCTAssertEqual(closeCount, 1)
    }

    func testHistoryUsesVisibleScreenAndResigningClosesWithoutChoosing() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var closeCount = 0
        let panel = ScreenshotHistoryPanel(
            items: [try makeItem(.area)], selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: { closeCount += 1 }
        )
        panel.show(on: screen)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertTrue(screen.visibleFrame.contains(panel.frame))
        XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.midY, screen.visibleFrame.midY, accuracy: 1)
        panel.resignKey()
        XCTAssertFalse(panel.isVisible)
        panel.close()
        XCTAssertEqual(closeCount, 1)
    }

    func testOutsideClickOnAnotherNonactivatingPanelClosesHistory() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let other = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        defer { other.close() }
        var closeCount = 0
        let panel = ScreenshotHistoryPanel(
            items: [try makeItem(.window)], selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: { closeCount += 1 }
        )
        defer { panel.close() }
        panel.show(on: screen)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: other.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        NSApp.sendEvent(click)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(closeCount, 1)
    }

    func testClearInContextMenuClosesBeforeClearingAndCannotRunTwice() throws {
        var events: [String] = []
        let panel = ScreenshotHistoryPanel(
            items: [try makeItem(.scrolling)], selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() },
            onClear: { events.append("clear") }, onClose: { events.append("close") }
        )
        defer { panel.close() }
        let menu = try XCTUnwrap(panel.contentView?.menu)
        let item = try XCTUnwrap(menu.item(withTitle: String(localized: "Clear History")))
        menu.performActionForItem(at: menu.index(of: item))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(events, ["close", "clear"])
    }

    func testFiltersKeepMatchingSelectionAndDisableMissingTypes() throws {
        let items = try [.fullscreen, .window, .area, .subtitles, .window].map(makeItem)
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: items[3].id,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() },
            onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        XCTAssertFalse(try button(String(localized: "Long Screenshot"), in: panel).isAccessibilityEnabled())
        _ = try button(String(localized: "Window"), in: panel).accessibilityPerformPress()
        XCTAssertEqual(panel.selectedID, items[1].id)
        XCTAssertTrue(try button(String(localized: "Window"), in: panel).isAccessibilitySelected())
        try send(kVK_RightArrow, to: panel)
        XCTAssertEqual(panel.selectedID, items[4].id)
        _ = try button(String(localized: "All"), in: panel).accessibilityPerformPress()
        XCTAssertEqual(panel.selectedID, items[4].id)
        try send(kVK_LeftArrow, to: panel)
        XCTAssertEqual(panel.selectedID, items[3].id)
        _ = try button(String(localized: "Area"), in: panel).accessibilityPerformPress()
        XCTAssertEqual(panel.selectedID, items[2].id)
    }

    func testRefreshFallsBackToAllAndRetiresActionsWhenLastMatchingThumbnailIsEvicted() throws {
        let window = try makeItem(.window), area = try makeItem(.area)
        var restored: UUID?, annotated: UUID?
        let panel = ScreenshotHistoryPanel(
            items: [window], selectedID: window.id,
            onRestore: { restored = $0 }, onAnnotate: { annotated = $0 }, onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        let filter = try button(String(localized: "Window"), in: panel)
        _ = filter.accessibilityPerformPress()
        let retired = try thumbnail(window, in: panel)
        let oldAction = try XCTUnwrap(retired.cell?.accessibilityCustomActions()?.first?.handler)
        let point = retired.convert(NSPoint(x: retired.bounds.midX, y: retired.bounds.midY), to: nil)
        try click(at: point, count: 1, in: panel)
        panel.updateItems([area])
        XCTAssertFalse(filter.isAccessibilityEnabled())
        XCTAssertTrue(try button(String(localized: "All"), in: panel).isAccessibilitySelected())
        XCTAssertTrue(try button(String(localized: "Area"), in: panel).isAccessibilityEnabled())
        XCTAssertEqual(panel.selectedID, area.id)
        try click(at: point, count: 2, in: panel)
        XCTAssertNil(annotated, "The replacement must not inherit the first click")
        XCTAssertFalse(withExtendedLifetime(retired) { oldAction() })
        try send(kVK_Return, to: panel)
        XCTAssertEqual(restored, area.id)
    }

    func testIncomingCaptureBetweenClicksKeepsTheSelectedNeighborUnderThePointer() throws {
        let items = try [.window, .area, .scrolling].map(makeItem)
        var annotated: UUID?
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: items[0].id,
            onRestore: { _ in XCTFail() }, onAnnotate: { annotated = $0 }, onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        let neighbor = try thumbnail(items[1], in: panel)
        let point = neighbor.convert(NSPoint(x: neighbor.bounds.midX, y: neighbor.bounds.midY), to: nil)
        try click(at: point, count: 1, in: panel)
        panel.updateItems(items)
        panel.updateItems([try makeItem(.fullscreen)] + items)
        XCTAssertEqual(panel.selectedID, items[1].id)
        XCTAssertTrue(try thumbnail(items[1], in: panel) === neighbor)
        try click(at: point, count: 2, in: panel)
        XCTAssertEqual(annotated, items[1].id)
    }

    func testRetainedButtonAnnotatesTheLatestRevisionOfItsOriginalID() throws {
        let original = try makeItem(.window)
        var annotated: UUID?
        let panel = ScreenshotHistoryPanel(
            items: [original], selectedID: original.id,
            onRestore: { _ in XCTFail() }, onAnnotate: { annotated = $0 }, onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        let button = try thumbnail(original, in: panel)
        let action = try XCTUnwrap(button.cell?.accessibilityCustomActions()?.first?.handler)
        XCTAssertTrue(panel.makeFirstResponder(button))
        var revision = original
        revision.pixelSize = CGSize(width: 123, height: 456)
        panel.updateItems([try makeItem(.area), revision])
        XCTAssertTrue(panel.firstResponder === button)
        XCTAssertTrue(button.toolTip?.contains("123 × 456 px") == true)
        XCTAssertTrue(action())
        XCTAssertEqual(annotated, original.id)
    }

    private func click(at point: NSPoint, count: Int, in panel: NSPanel) throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        let target = try XCTUnwrap(panel.contentView?.hitTest(point) as? NSButton)
        guard target.toolTip?.contains(String(localized: "Double-click to annotate")) == true else {
            return XCTFail("The pointer should still hit a history thumbnail")
        }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1
            ))
            if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
        }
    }

    private func thumbnail(_ item: ScreenshotHistoryItem, in panel: NSPanel) throws -> NSButton {
        panel.contentView?.layoutSubtreeIfNeeded()
        let elements = panel.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol }
        let frame = try XCTUnwrap(elements?.first { $0.accessibilityLabel()?.hasPrefix(item.title) == true }).accessibilityFrame()
        let point = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        return try XCTUnwrap(panel.contentView?.hitTest(point) as? NSButton)
    }

    private func button(_ title: String, in panel: NSPanel) throws -> NSAccessibilityProtocol {
        let buttons = panel.contentView?.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol }
        return try XCTUnwrap(buttons?.first { $0.accessibilityRole() == .button && $0.accessibilityLabel() == title })
    }

    func testNavigationControlsAndPrimaryButtonUseFilteredSelection() throws {
        let items = try [.scrolling, .window, .scrolling].map(makeItem)
        var events: [String] = []
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: nil,
            onRestore: { events.append($0.uuidString) },
            onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() }, onClose: { events.append("close") }
        )
        defer { panel.close() }
        _ = try button(String(localized: "Long Screenshot"), in: panel).accessibilityPerformPress()
        XCTAssertFalse(try button(String(localized: "Previous Screenshot"), in: panel).isAccessibilityEnabled())
        let next = try button(String(localized: "Next Screenshot"), in: panel)
        _ = next.accessibilityPerformPress()
        XCTAssertFalse(next.isAccessibilityEnabled())
        XCTAssertEqual(panel.selectedID, items[2].id)
        XCTAssertTrue(events.isEmpty)
        _ = try button(String(localized: "Reopen in Quick Access"), in: panel).accessibilityPerformPress()
        XCTAssertEqual(events, ["close", items[2].id.uuidString])
    }

    func testClickSelectsNeighborAndDoubleClickAtSamePointAnnotatesItAfterClose() throws {
        let items = try [.area, .scrolling, .window].map(makeItem)
        var events: [String] = []
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: items[1].id,
            onRestore: { _ in XCTFail() }, onAnnotate: { events.append($0.uuidString) },
            onClear: { XCTFail() }, onClose: { events.append("close") }
        )
        defer { panel.close() }
        panel.show(on: try XCTUnwrap(NSScreen.main))
        let buttons = panel.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol }
        let neighbor = try XCTUnwrap(buttons?.first { $0.accessibilityLabel()?.hasPrefix(items[2].title) == true })
        let frame = neighbor.accessibilityFrame()
        let point = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1
                )))
            }
            if count == 1 {
                XCTAssertEqual(panel.selectedID, items[2].id)
                XCTAssertTrue(events.isEmpty)
            }
        }
        XCTAssertEqual(events, ["close", items[2].id.uuidString])
    }

    func testWheelAndPreciseHorizontalScrollUpdateSelectionBeforeReturn() throws {
        let items = try [.area, .window, .subtitles].map(makeItem)
        var restored: UUID?
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: nil,
            onRestore: { restored = $0 }, onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        panel.show(on: try XCTUnwrap(NSScreen.main))

        func scroll(_ units: CGScrollEventUnit, x: Int32 = 0, y: Int32 = 0) throws {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0
            ))
            panel.sendEvent(try XCTUnwrap(NSEvent(cgEvent: event)))
        }

        try scroll(.line, y: -1)
        XCTAssertEqual(panel.selectedID, items[1].id)
        try scroll(.pixel, x: -200)
        XCTAssertEqual(panel.selectedID, items[2].id)
        try scroll(.pixel, x: -500)
        XCTAssertEqual(panel.selectedID, items[2].id)
        try scroll(.line, x: 1)
        XCTAssertEqual(panel.selectedID, items[1].id)
        try send(kVK_ANSI_KeypadEnter, to: panel)
        XCTAssertEqual(restored, items[1].id)
    }

    func testCompactPanelFitsLocalizedFiltersAndCloseButton() throws {
        var didClose = false
        let panel = ScreenshotHistoryPanel(
            items: try [.window, .area, .scrolling].map(makeItem), selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() },
            onClear: { XCTFail() }, onClose: { didClose = true }
        )
        defer { panel.close() }
        panel.setContentSize(NSSize(width: 266, height: 295))
        panel.contentView?.layoutSubtreeIfNeeded()
        let close = try button(String(localized: "Close"), in: panel)
        let filters = [
            String(localized: "All"), String(localized: "Area"),
            String(localized: "Window"), String(localized: "Long Screenshot")
        ]
        for label in filters {
            let frame = try button(label, in: panel).accessibilityFrame()
            XCTAssertTrue(panel.frame.contains(frame))
            XCTAssertFalse(close.accessibilityFrame().intersects(frame))
            let text = (label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
            XCTAssertGreaterThanOrEqual(frame.width, text.width + 8)
        }
        _ = close.accessibilityPerformPress()
        XCTAssertTrue(didClose)
    }

    func testDraggingAcrossTheStripSelectsWithoutTriggeringADoubleClick() throws {
        let items = try [.window, .area, .scrolling].map(makeItem)
        let panel = ScreenshotHistoryPanel(
            items: items, selectedID: items[1].id,
            onRestore: { _ in XCTFail() }, onAnnotate: { _ in XCTFail() },
            onClear: { XCTFail() }, onClose: {}
        )
        defer { panel.close() }
        panel.show(on: try XCTUnwrap(NSScreen.main))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let offset: CGFloat = type == .leftMouseDown ? 0 : 210
            let point = NSPoint(x: panel.frame.width / 2 + offset, y: panel.frame.height / 2)
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 2, pressure: 1
            )))
        }
        XCTAssertEqual(panel.selectedID, items.first?.id)
        XCTAssertTrue(panel.isVisible)
    }

    func testResponderReturnClosesBeforeNotifyingEvenWhenCloseReenters() throws {
        let item = try makeItem(.window)
        var events: [String] = []
        weak var presented: ScreenshotHistoryPanel?
        let panel = ScreenshotHistoryPanel(
            items: [item], selectedID: nil,
            onRestore: { events.append($0.uuidString) },
            onAnnotate: { _ in XCTFail() }, onClear: { XCTFail() },
            onClose: {
                XCTAssertFalse(presented?.isVisible == true)
                events.append("close")
                presented?.performClose(nil)
            }
        )
        defer { panel.close() }
        presented = panel
        panel.show(on: try XCTUnwrap(NSScreen.main))
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return)
        ))
        panel.keyDown(with: key)
        XCTAssertEqual(events, ["close", item.id.uuidString])
    }

    func testVoiceOverCanIdentifyAndAnnotateAnUnselectedLongScreenshot() throws {
        let first = try makeItem(.area)
        let long = try makeItem(.scrolling)
        var events: [String] = []
        let panel = ScreenshotHistoryPanel(
            items: [first, long], selectedID: nil,
            onRestore: { _ in XCTFail() }, onAnnotate: { events.append($0.uuidString) },
            onClear: { XCTFail() }, onClose: { events.append("close") }
        )
        defer { panel.close() }
        let buttons = panel.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol }
        let preview = try XCTUnwrap(buttons?.first { $0.accessibilityLabel()?.hasPrefix(long.title) == true })
        XCTAssertTrue(try XCTUnwrap(preview.accessibilityLabel()).contains(String(localized: "Long Screenshot")))
        let action = try XCTUnwrap(preview.accessibilityCustomActions()?.first { $0.name == String(localized: "Annotate") })
        XCTAssertEqual(action.handler?(), true)
        XCTAssertEqual(events, ["close", long.id.uuidString])
    }

    private func makeItem(_ mode: CaptureMode) throws -> ScreenshotHistoryItem {
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        return ScreenshotHistoryItem(id: UUID(), mode: mode, title: mode.rawValue, timestamp: .now, thumbnail: image)
    }

    private func send(_ key: Int, to panel: NSPanel, repeatKey: Bool = false) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: repeatKey, keyCode: UInt16(key)
        ))
        panel.sendEvent(event)
    }
}
