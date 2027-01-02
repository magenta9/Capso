import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import ShareKit
import SwiftUI
import XCTest
@testable import Capso

/// Drives the real tool panel with mouse events to check that it works without
/// ever taking the keyboard from the canvas.
@MainActor
final class CaptureAllInOneChromeTests: XCTestCase {
    private let keys = ["annotationLastTool", "annotationShapeWidth", "annotationTextFontSize", AnnotationToolbarLoupeMagnificationControl.storageKey, AppSettings.annotationToolOrderKey]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.removeObject(forKey: AppSettings.annotationToolOrderKey)
        UserDefaults.standard.set("arrow", forKey: "annotationLastTool")
        UserDefaults.standard.set(3.0, forKey: "annotationShapeWidth")
        UserDefaults.standard.removeObject(forKey: AnnotationToolbarLoupeMagnificationControl.storageKey)
        UserDefaults.standard.set(48.0, forKey: "annotationTextFontSize")
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
    }

    func testContentFitsTheWidthsUsedForPlacement() throws {
        func fittingWidth(session: AllInOneAnnotationSession?, visibleTools: Int) -> CGFloat {
            let state = CaptureAllInOneChromeState(
                presets: [.freeform], activePreset: .freeform, visibleToolCount: visibleTools
            )
            let view = CaptureAllInOneChromeView(
                state: state, session: session, onAction: { _ in }, onPresetSelected: { _ in }
            )
            return NSHostingView(rootView: view.fixedSize(horizontal: true, vertical: false)).fittingSize.width
        }

        XCTAssertLessThanOrEqual(
            fittingWidth(session: nil, visibleTools: AnnotationTool.allCases.count), CaptureChromeLayout.actionsOnlyBarWidth
        )
        let session = AllInOneAnnotationSession(sourceImage: try makeImage(size: CGSize(width: 8, height: 8)), displayScale: 1)
        let availability = CloudShareAvailability.shared
        defer { availability.update(with: nil) }
        let total = AnnotationTool.allCases.count
        for hasService in [false, true] {
            availability.update(with: hasService ? ShareCoordinator(destination: DelayedUploadDestination()) : nil)
            let regular = CaptureChromeLayout.mainBarWidth(visibleTools: total, totalTools: total, showsUpload: hasService)
            for tool in AnnotationTool.allCases {
                session.switchTool(tool)
                XCTAssertLessThanOrEqual(fittingWidth(session: session, visibleTools: total), regular - 14, "\(tool)")
            }
            session.switchTool(.select)
            let visible = CaptureChromeLayout.visibleToolCount(availableWidth: 619, totalTools: total, showsUpload: hasService)
            let width = CaptureChromeLayout.mainBarWidth(visibleTools: visible, totalTools: total, showsUpload: hasService)
            XCTAssertLessThanOrEqual(width, 619)
            XCTAssertLessThanOrEqual(fittingWidth(session: session, visibleTools: visible), width - 14)
        }
    }

    func testOpenSelectionReflowsWhenCloudSharingChangesAndRejectsUnavailableActions() throws {
        let availability = CloudShareAvailability.shared
        availability.update(with: nil)
        let toolbar = try makeToolbar()
        defer {
            toolbar.close()
            availability.update(with: nil)
        }
        var requests = 0
        toolbar.onUploadRendered = { _, _ in requests += 1; return false }
        toolbar.show()
        spin()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        func expectedWidth(showsUpload: Bool) -> CGFloat {
            let available = CaptureChromeLayout.availableWidth(visibleFrame: panel.screen?.visibleFrame ?? .zero)
            let total = AnnotationTool.allCases.count
            let count = CaptureChromeLayout.visibleToolCount(availableWidth: available, totalTools: total, showsUpload: showsUpload)
            return CaptureChromeLayout.mainBarWidth(visibleTools: count, totalTools: total, showsUpload: showsUpload)
        }
        XCTAssertEqual(panel.frame.width, expectedWidth(showsUpload: false))
        toolbar.perform(.upload)
        XCTAssertFalse(session.isUploading)
        spin()
        XCTAssertEqual(requests, 0)
        availability.update(with: ShareCoordinator(destination: DelayedUploadDestination()))
        spin()
        XCTAssertEqual(panel.frame.width, expectedWidth(showsUpload: true))
        session.isUploading = true
        availability.update(with: nil)
        spin()
        XCTAssertEqual(panel.frame.width, expectedWidth(showsUpload: true))
        session.isUploading = false
        spin()
        XCTAssertEqual(panel.frame.width, expectedWidth(showsUpload: false))
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "u", charactersIgnoringModifiers: "u",
            isARepeat: false, keyCode: 32
        ))
        NSApp.sendEvent(key)
        spin()
        XCTAssertEqual(requests, 0)
    }

    func testFrozenSelectionHasOneLongCaptureMenuForBothActions() throws {
        try checkLongCaptureMenu(frozen: true)
    }

    func testLiveSelectionHasOneLongCaptureMenuForBothActions() throws {
        try checkLongCaptureMenu(frozen: false)
    }

    private func checkLongCaptureMenu(frozen: Bool) throws {
        let toolbar = try makeToolbar(frozen: frozen)
        defer { toolbar.close() }
        var scrolling: [CGRect] = []
        var subtitles: [CGRect] = []
        toolbar.onScrolling = { scrolling.append($0) }
        toolbar.onSubtitles = { subtitles.append($0) }
        toolbar.show()
        spin()
        let modes = try XCTUnwrap(clickMenu(width: 72, in: toolbar))
        XCTAssertFalse(modes.titles.contains(String(localized: "Scrolling")))
        XCTAssertFalse(modes.titles.contains(String(localized: "Scrolling Capture")))
        XCTAssertFalse(modes.titles.contains(String(localized: "Subtitle Capture")))

        let menu = try XCTUnwrap(clickMenu(width: 90, in: toolbar))
        XCTAssertEqual(menu.titles, [String(localized: "Scrolling Capture"), String(localized: "Subtitle Capture")])
        XCTAssertEqual(menu.enabled, [true, true])
        for title in menu.titles { try menu.choose(title) }
        spin()
        XCTAssertEqual(scrolling, [try makeSelection()])
        XCTAssertEqual(subtitles, [try makeSelection()])

        toolbar.onSubtitles = nil
        spin()
        let scrollingOnly = try XCTUnwrap(clickMenu(width: 90, in: toolbar))
        XCTAssertEqual(scrollingOnly.enabled, [true, false])
        toolbar.close()
        try scrollingOnly.choose(String(localized: "Scrolling Capture"))
        spin()
        XCTAssertEqual(scrolling.count, 1)
    }

    func testLongCaptureActionsProtectAnnotationsUntilUndoneOrDeleted() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        var actions: [CaptureAllInOneAction] = []
        toolbar.onScrolling = { _ in actions.append(.scrolling) }
        toolbar.onSubtitles = { _ in actions.append(.subtitles) }
        toolbar.show()
        spin()
        func tryBothActions() {
            toolbar.perform(.scrolling)
            toolbar.perform(.subtitles)
        }
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
        spin()
        XCTAssertNil(try clickMenu(width: 90, in: toolbar))
        tryBothActions()
        XCTAssertTrue(actions.isEmpty)
        document.undo()
        spin()
        XCTAssertNotNil(try clickMenu(width: 90, in: toolbar))
        tryBothActions()
        XCTAssertEqual(actions, [.scrolling, .subtitles])
        document.redo()
        tryBothActions()
        XCTAssertEqual(actions, [.scrolling, .subtitles])
        document.removeObject(id: try XCTUnwrap(document.objects.first?.id))
        tryBothActions()
        XCTAssertEqual(actions, [.scrolling, .subtitles, .scrolling, .subtitles])

        document.setCropRect(CGRect(x: 10, y: 10, width: 60, height: 50))
        tryBothActions()
        XCTAssertEqual(actions.count, 4)
    }

    func testLongCaptureIsDisabledWhileEditingNewText() throws {
        UserDefaults.standard.set("text", forKey: "annotationLastTool")
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.onScrolling = { _ in XCTFail("Scrolling would discard the text being edited") }
        toolbar.onSubtitles = { _ in XCTFail("Subtitle capture would discard the text being edited") }
        toolbar.show()
        spin()
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let point = NSPoint(x: 80, y: 100)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: point, in: window))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: point, in: window))
        spin()
        XCTAssertTrue(session.isEditingText)
        XCTAssertTrue(session.document.objects.isEmpty)
        XCTAssertNil(try clickMenu(width: 90, in: toolbar))
        toolbar.perform(.scrolling)
        toolbar.perform(.subtitles)
        XCTAssertTrue(session.isEditingText)
    }

    func testPanelKeepsItsSizeAndMainBarPositionAcrossTools() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let frame = panel.frame
        XCTAssertEqual(frame.height, 92)
        for tool in AnnotationTool.allCases {
            toolbar.annotationOverlay?.session?.switchTool(tool)
            spin()
            XCTAssertEqual(panel.frame, frame, "\(tool)")
        }
    }

    func testOnlyTheCanvasTakesTheKeyboard() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        XCTAssertTrue(canvasWindow.isKeyWindow)
        for window in NSApp.windows where window.isVisible && window.level > .screenSaver && window !== canvasWindow {
            XCTAssertFalse(window.canBecomeKey, "\(window)")
        }
    }

    func testToolClickAndSliderDragWorkWhileTextStaysFocused() throws {
        UserDefaults.standard.set("text", forKey: "annotationLastTool")
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))

        canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 80, y: 100), in: canvasWindow))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 80, y: 100), in: canvasWindow))
        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))
        spin()
        XCTAssertTrue(session.isEditingText)

        // Press near the end of the font-size slider. The press alone sets the value:
        // sliders that track inside mouseDown ignore drags sent afterwards.
        let initialFontSize = session.textFontSize
        let track = try frameOfControl(width: 92, in: panel)
        let end = NSPoint(x: track.maxX - 4, y: track.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            NSApp.sendEvent(try mouse(type, at: end, in: panel))
            spin()
            assertTextKeepsFocus(textView, in: canvasWindow, canvas: canvas)
        }
        XCTAssertEqual(initialFontSize, 48)
        XCTAssertGreaterThan(session.textFontSize, 90)

        // Click the first tool button (Select) of the main bar.
        let button = try frameOfControl(width: 29, in: panel)
        let firstTool = NSPoint(x: button.midX, y: button.midY)
        NSApp.sendEvent(try mouse(.leftMouseDown, at: firstTool, in: panel))
        NSApp.sendEvent(try mouse(.leftMouseUp, at: firstTool, in: panel))
        spin()
        XCTAssertEqual(session.currentTool, .select)
        assertTextKeepsFocus(textView, in: canvasWindow, canvas: canvas)
    }

    func testArrowKeyStillMovesSelectionAfterUsingSlider() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvas = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let track = try frameOfControl(width: 92, in: panel)
        let point = NSPoint(x: track.midX, y: track.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try mouse(type, at: point, in: panel))
            spin()
        }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        XCTAssertGreaterThan(session.lineWidth, 3)
        let width = session.lineWidth
        let start = canvas.frame
        XCTAssertTrue(canvas.isKeyWindow)
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
            windowNumber: canvas.windowNumber, context: nil, characters: "\u{F703}",
            charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124
        )))
        XCTAssertEqual(canvas.frame, start.offsetBy(dx: 1, dy: 0))
        XCTAssertEqual(session.lineWidth, width)
    }

    func testMagnificationControlUpdatesTheSelectedLoupe() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        func choose(_ index: Int) throws {
            let point = try loupeMagnificationSegment(index, in: panel)
            NSApp.sendEvent(try mouse(.leftMouseDown, at: point, in: panel))
            NSApp.sendEvent(try mouse(.leftMouseUp, at: point, in: panel))
            spin()
        }

        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: canvasWindow.windowNumber, context: nil,
            characters: "m", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46
        )))
        spin()
        XCTAssertEqual(session.currentTool, .loupe)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 150, y: 80), in: canvasWindow))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 150, y: 80), in: canvasWindow))
        spin()
        let loupe = try XCTUnwrap(session.document.selectedObject as? LoupeObject)
        XCTAssertEqual(loupe.magnification, 2)
        for (index, magnification) in LoupeObject.magnifications.enumerated() {
            try choose(index)
            XCTAssertEqual(loupe.magnification, magnification)
            XCTAssertEqual(canvas.loupeMagnification, magnification)
            XCTAssertEqual(
                UserDefaults.standard.double(forKey: AnnotationToolbarLoupeMagnificationControl.storageKey),
                Double(magnification)
            )
        }

        // Picked again with the Select tool: shows and changes this loupe's own magnification.
        session.switchTool(.select)
        loupe.magnification = 3
        session.document.selectObject(id: loupe.id)
        spin()
        XCTAssertEqual(session.loupeMagnification, 3)
        try choose(3)
        XCTAssertEqual(loupe.magnification, 4)
    }

    func testPanelFollowsDragsAtOnceAndAnimatesOtherChangesWithoutBlocking() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let selectionView = try XCTUnwrap(toolbar.selectionOverlayView)
        let start = panel.frame
        let selection = try makeSelection()

        selectionView.onSelectionPreviewChanged?(selection.offsetBy(dx: 0, dy: 30))
        XCTAssertEqual(panel.frame, start.offsetBy(dx: 0, dy: 30))

        // Headless displays may apply the animated frame at once, so check that the call
        // doesn't block for the animation rather than where the panel is when it returns.
        let callStart = ProcessInfo.processInfo.systemUptime
        selectionView.onSelectionChanged?(selection.offsetBy(dx: 0, dy: 90))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - callStart, 0.12)

        // A drag that starts right away wins over the animation.
        selectionView.onSelectionPreviewChanged?(selection.offsetBy(dx: 0, dy: 10))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(panel.frame, start.offsetBy(dx: 0, dy: 10))

        selectionView.onSelectionChanged?(selection)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(panel.frame, start)
    }

    func testEscapeClosesTheColorPanelOpenedFromThePalette() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()
        spin()
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))

        let palette = try frameOfControl(width: 25, in: panel)
        let point = NSPoint(x: palette.midX, y: palette.midY)
        NSApp.sendEvent(try mouse(.leftMouseDown, at: point, in: panel))
        NSApp.sendEvent(try mouse(.leftMouseUp, at: point, in: panel))
        spin()
        XCTAssertTrue(NSColorPanel.shared.isVisible)
        XCTAssertEqual(NSColorPanel.shared.level, CaptureAllInOneToolbarWindow.colorPanelLevel)

        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        )))
        spin()
        XCTAssertFalse(NSColorPanel.shared.isVisible)
        XCTAssertFalse(cancelled)
        XCTAssertNotNil(document.selectedObject)
        XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)
    }

    func testHoverTrackingIsActiveInTheNonKeyPanel() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        spin()
        func areas(_ view: NSView) -> [NSTrackingArea] { view.trackingAreas + view.subviews.flatMap(areas) }
        let content = try XCTUnwrap(toolbar.toolbarWindow?.contentView)
        XCTAssertTrue(areas(content).contains {
            $0.options.contains(.activeAlways) && $0.options.contains(.mouseMoved)
        }, "\(areas(content))")
    }

    // AppKit can restore a pull-down title item after tracking ends.
    @MainActor private struct TrackedMenu {
        let menu: NSMenu
        let titles: [String]
        let enabled: [Bool]

        func choose(_ title: String) throws {
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
            menu.performActionForItem(at: index)
        }
    }

    private var trackedMenu: TrackedMenu?

    @objc private func menuBeganTracking(_ note: Notification) {
        guard let menu = note.object as? NSMenu else { return }
        trackedMenu = TrackedMenu(menu: menu, titles: menu.items.map(\.title), enabled: menu.items.map(\.isEnabled))
        menu.perform(#selector(NSMenu.cancelTrackingWithoutAnimation), with: nil, afterDelay: 0, inModes: [.eventTracking])
    }

    private func clickMenu(width: CGFloat, in toolbar: CaptureAllInOneToolbarWindow) throws -> TrackedMenu? {
        let panel = try XCTUnwrap(toolbar.toolbarWindow)
        let frame = try frameOfControl(width: width, in: panel)
        let point = NSPoint(x: frame.midX, y: frame.midY)
        let notification = NSMenu.didBeginTrackingNotification
        NotificationCenter.default.addObserver(self, selector: #selector(menuBeganTracking), name: notification, object: nil)
        defer {
            NotificationCenter.default.removeObserver(self, name: notification, object: nil)
            trackedMenu = nil
        }
        NSApp.sendEvent(try mouse(.leftMouseDown, at: point, in: panel))
        NSApp.sendEvent(try mouse(.leftMouseUp, at: point, in: panel))
        spin()
        return trackedMenu
    }

    private func assertTextKeepsFocus(
        _ textView: NSTextView, in window: NSWindow, canvas: AnnotationCanvasNSView,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(window.isKeyWindow, file: file, line: line)
        XCTAssertTrue(window.firstResponder === textView, file: file, line: line)
        XCTAssertTrue(canvas.isEditingText, file: file, line: line)
        XCTAssertEqual(textView.string, "Label", file: file, line: line)
    }

    /// Window frame of the first control with this width, found through its tooltip anchor.
    private func frameOfControl(width: CGFloat, in window: NSWindow) throws -> NSRect {
        func anchors(_ view: NSView) -> [NSView] {
            (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
        }
        let content = try XCTUnwrap(window.contentView)
        func match() -> NSView? { anchors(content).first { $0.bounds.width == width } }
        let deadline = Date(timeIntervalSinceNow: 0.8)
        while match() == nil && Date() < deadline {
            content.layoutSubtreeIfNeeded()
            spin()
        }
        let anchor = try XCTUnwrap(match())
        return anchor.convert(anchor.bounds, to: nil)
    }

    private func spin() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    /// Leaves room for the panel below and for moving up by 90 pt, even on a small CI display.
    private func makeSelection() throws -> CGRect {
        let screen = try XCTUnwrap(NSScreen.main)
        return CGRect(x: 200, y: screen.visibleFrame.minY - screen.frame.minY + 130, width: 400, height: 160)
    }

    private func makeToolbar(frozen: Bool = true) throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        return CaptureAllInOneToolbarWindow(
            selectionRect: try makeSelection(),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozen ? try makeImage(size: screen.frame.size) : nil
        )
    }

    private func makeImage(size: CGSize) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
