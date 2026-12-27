import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class CaptureAllInOneAnnotationShortcutTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(50))
    }

    func testCommandShiftCCopiesTheRenderedAnnotationImage() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Rendered annotation image copied")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: [.command, .shift],
            windowNumber: targetWindow.windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testCommandCFallsBackToCopyRenderedImageWhenNoAnnotationIsSelected() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        // Frozen All-in-One always has an annotation overlay, but with no
        // object selected ⌘C should fall back to copy-image-and-close (Issue #237).
        let copied = expectation(description: "Rendered annotation image copied with ⌘C fallback")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: targetWindow.windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testCommandCCopiesSelectedAnnotationObjectFromFrozenOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        document.addObject(source)

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        // Selected object → consume ⌘C as annotation clipboard (no image fallback).
        XCTAssertTrue(overlay.performAnnotationClipboardShortcut(with: event))

        let destination = AnnotationDocument(imageSize: CGSize(width: 400, height: 300))
        XCTAssertTrue(AnnotationClipboard.shared.paste(into: destination, offset: .zero))
        let pasted = try XCTUnwrap(destination.objects.first as? RectangleObject)
        XCTAssertEqual(pasted.rect, source.rect)
    }

    func testCommandCReturnsFalseFromFrozenOverlayWhenNothingIsSelected() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        // No selection → do not consume; toolbar falls back to copy-image-and-close.
        XCTAssertFalse(overlay.performAnnotationClipboardShortcut(with: event))
    }

    func testCommandCStillCopiesASelectionWithoutAnAnnotationOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Live selection copied")
        toolbar.onCopy = { _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: try XCTUnwrap(toolbar.selectionOverlayWindow).windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testUnavailableAnnotationSessionDoesNotDeliverTheUnannotatedSelection() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let actions = try XCTUnwrap(overlay.session?.actions)
        toolbar.onCopy = { _ in XCTFail("Copied the original selection") }
        toolbar.onSave = { _ in XCTFail("Saved the original selection") }
        toolbar.onPin = { _ in XCTFail("Pinned the original selection") }

        // An attached overlay without a session completes renderImage synchronously with nil.
        overlay.close()
        XCTAssertTrue(toolbar.annotationOverlay === overlay)
        XCTAssertNil(overlay.session)
        actions.onCopy()
        actions.onSave()
        actions.onPin()
    }

    func testReturnCopiesTheRenderedAnnotationImage() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Rendered annotation image copied with Return")
        toolbar.onCopyRendered = { _, _ in copied.fulfill() }
        toolbar.show()

        let targetWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: targetWindow.windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 1)
    }

    func testFrozenOverlayRoutesCommandDToTheAnnotationCanvas() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 240, height: 160)),
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160)
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let source = RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50))
        document.addObject(source)

        let event = try commandEvent(
            character: "d",
            keyCode: 2,
            modifiers: .command,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0
        )
        XCTAssertTrue(overlay.performAnnotationClipboardShortcut(with: event))

        let duplicate = try XCTUnwrap(document.objects.last as? RectangleObject)
        XCTAssertEqual(duplicate.rect, CGRect(x: 32, y: 42, width: 80, height: 50))
        XCTAssertEqual(document.selectedObjectID, duplicate.id)

        document.undo()
        XCTAssertEqual(document.objects.count, 1)
    }

    func testReturnDoesNothingWithoutAnAnnotationOverlay() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform
        )
        defer { toolbar.close() }

        let copied = expectation(description: "Live selection is not copied with Return")
        copied.isInverted = true
        toolbar.onCopy = { _ in copied.fulfill() }
        toolbar.show()

        let event = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: try XCTUnwrap(toolbar.selectionOverlayWindow).windowNumber
        )
        NSApp.sendEvent(event)

        wait(for: [copied], timeout: 0.1)
    }

    func testEscapeWhileEditingTextInAllInOneCommitsTextWithoutCancellingCapture() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        defer { toolbar.close() }

        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()

        for window in NSApp.windows {
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let canvasWindow = try XCTUnwrap(
            NSApp.windows.first { $0.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil }
        )
        // Activate Text tool via 't' from the default idle single-row state.
        NSApp.sendEvent(try commandEvent(character: "t", keyCode: 17, modifiers: [], windowNumber: canvasWindow.windowNumber))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas.currentTool, .text)

        let clickPoint = NSPoint(x: 80, y: 100)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        XCTAssertTrue(canvas.isEditingText)

        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))

        let escapeEvent = try commandEvent(
            character: "\u{1B}",
            keyCode: 53,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )
        NSApp.sendEvent(escapeEvent)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertFalse(cancelled, "Esc should commit the text edit instead of cancelling capture")
        XCTAssertFalse(canvas.isEditingText)
        XCTAssertEqual(canvas.currentTool, .text)
        XCTAssertEqual((canvas.document?.objects.first as? TextObject)?.text, "Label")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Next click immediately starts a second text box without pressing T again.
        let secondClick = NSPoint(x: 200, y: 140)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: secondClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: secondClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(canvas.isEditingText)
        let secondTextView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        secondTextView.insertText("Label 2", replacementRange: NSRange(location: 0, length: 0))

        // Outside click commits without spawning a third empty box and keeps Text active.
        let outsideClick = NSPoint(x: 40, y: 40)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: outsideClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: outsideClick,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(canvas.isEditingText)
        XCTAssertEqual(canvas.currentTool, .text)
        XCTAssertEqual(canvas.document?.objects.compactMap { ($0 as? TextObject)?.text }, ["Label", "Label 2"])
    }

    func testAllInOneStartsIdleAndRemembersGroupedSlotSelectionAcrossSessions() throws {
        let shapeKey = AllInOneToolSlot.shape.defaultsKey
        let previousShape = UserDefaults.standard.object(forKey: shapeKey)
        UserDefaults.standard.removeObject(forKey: shapeKey)
        defer { UserDefaults.standard.set(previousShape, forKey: shapeKey) }

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)

        // Session 1: starts idle (no active tool, subbar collapsed).
        let toolbar1 = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        toolbar1.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let overlay1 = try XCTUnwrap(toolbar1.annotationOverlay)
        let session1 = try XCTUnwrap(overlay1.session)
        XCTAssertNil(toolbar1.toolbarWindow, "Frozen capture uses the unified bottom toolbar without a separate side rail")
        XCTAssertNil(session1.activeTool)
        XCTAssertFalse(session1.showsSubbar)

        // Tap shape slot → activates default (.rectangle) and shows subbar.
        session1.tapSlot(.shape)
        XCTAssertEqual(session1.activeTool, .rectangle)
        XCTAssertTrue(session1.showsSubbar)

        // Switch subtool inside subbar to .ellipse.
        session1.selectSubtool(.ellipse)
        XCTAssertEqual(session1.activeTool, .ellipse)
        XCTAssertEqual(session1.displayedTool(for: .shape), .ellipse)

        // Re-tapping active grouped slot deactivates and collapses subbar.
        session1.tapSlot(.shape)
        XCTAssertNil(session1.activeTool)
        XCTAssertFalse(session1.showsSubbar)

        // Tapping .select activates select mode without opening the subbar.
        session1.tapSlot(.select)
        XCTAssertEqual(session1.activeTool, .select)
        XCTAssertFalse(session1.showsSubbar)

        toolbar1.close()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Session 2: starts idle again, and tapping .shape restores remembered .ellipse.
        let toolbar2 = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar2.close() }
        toolbar2.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let session2 = try XCTUnwrap(toolbar2.annotationOverlay?.session)
        XCTAssertNil(session2.activeTool)
        XCTAssertFalse(session2.showsSubbar)
        session2.tapSlot(.shape)
        XCTAssertEqual(session2.activeTool, .ellipse)
        XCTAssertTrue(session2.showsSubbar)
    }

    func testSelectModeShowsStyleSubbarForSelectedAnnotationsAndTextEditing() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        let document = session.document

        // Switch to Select with nothing selected → subbar remains collapsed.
        session.tapSlot(.select)
        XCTAssertEqual(session.activeTool, .select)
        XCTAssertFalse(session.showsSubbar)

        // Selecting an existing rectangle reveals rectangle style controls anchored to .select.
        let rectObj = RectangleObject(
            rect: CGRect(x: 20, y: 20, width: 100, height: 60),
            style: AnnotationKit.StrokeStyle(color: .blue, lineWidth: 6, filled: false)
        )
        document.addObject(rectObj)
        session.markChanged()

        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .rectangle)
        XCTAssertEqual(session.subbarAnchorSlot, .select)
        XCTAssertTrue(session.isStylingSelectedObject)
        XCTAssertEqual(session.currentColor, .blue)
        XCTAssertEqual(session.lineWidth, 6)

        // Updating style mutates the selected object live (including scroll-wheel size steps).
        session.setColor(.green)
        session.handleSizeScroll(deltaY: 1)
        session.toggleFilled()
        XCTAssertEqual(rectObj.style.color, .green)
        XCTAssertEqual(rectObj.style.lineWidth, 7)
        XCTAssertTrue(rectObj.style.filled)

        // Selecting a TextObject enables font-size controls and updates TextObject.fontSize live.
        let textObj = TextObject(
            text: "Hello",
            origin: CGPoint(x: 40, y: 40),
            fontSize: 28,
            style: AnnotationKit.StrokeStyle(color: .red)
        )
        document.addObject(textObj)
        session.markChanged()

        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .text)
        XCTAssertTrue(session.isFontSizeMode)
        XCTAssertEqual(session.textFontSize, 28)

        session.handleSizeScroll(deltaY: 1)
        XCTAssertEqual(textObj.fontSize, 29)

        // Clearing selection collapses subbar back to single-row .select.
        document.clearSelection()
        session.markChanged()
        XCTAssertFalse(session.showsSubbar)

        // Starting text edit in .select (e.g. double-click) shows text subbar anchored to .text.
        session.handleTextEditingStarted(fontSize: 32, hasFill: false, hasOutline: false, hasStroke: true)
        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.subbarTool, .text)
        XCTAssertEqual(session.subbarAnchorSlot, .text)

        session.handleTextEditingEnded()
        XCTAssertFalse(session.showsSubbar)
    }

    func testRepositionToolbarBeforeUpdatePreservesAnnotationObjectOffset() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        let initialRect = CGRect(x: 100, y: 100, width: 200, height: 150)
        overlay.show(
            sourceImage: try makeImage(size: initialRect.size),
            selectionRect: initialRect
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let rectObj = RectangleObject(rect: CGRect(x: 40, y: 30, width: 60, height: 40))
        document.addObject(rectObj)

        // Mimic CaptureAllInOneToolbarWindow.updateSelection(): layoutChrome() runs
        // repositionToolbar() BEFORE updateAnnotationOverlayIfPossible() calls update().
        let movedRect = CGRect(x: 120, y: 110, width: 200, height: 150)
        overlay.repositionToolbar(selectionRect: movedRect)
        overlay.update(
            sourceImage: try makeImage(size: movedRect.size),
            selectionRect: movedRect
        )

        // Moving selection right by +20 and up by +10 (top increases by +10) shifts
        // object coordinates by (-20, +10) to remain anchored to the same screen content.
        XCTAssertEqual(rectObj.rect.origin.x, 20, accuracy: 0.5)
        XCTAssertEqual(rectObj.rect.origin.y, 40, accuracy: 0.5)
    }

    func testResizedSelectedTextKeepsNewFontSizeWhenStyleChanges() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        session.tapSlot(.select)

        let textObj = TextObject(
            text: "Resize me",
            origin: CGPoint(x: 40, y: 40),
            fontSize: 24,
            style: AnnotationKit.StrokeStyle(color: .red)
        )
        session.document.addObject(textObj)
        session.markChanged()
        XCTAssertEqual(session.textFontSize, 24)

        // Simulate canvas handle resize mutating fontSize while selectedObjectID stays unchanged.
        textObj.fontSize = 44
        session.markChanged()
        XCTAssertEqual(session.textFontSize, 44)

        // Changing color afterward must preserve the resized 44pt font size.
        session.setColor(.blue)
        XCTAssertEqual(textObj.style.color, .blue)
        XCTAssertEqual(textObj.fontSize, 44)
    }

    func testSelectingPixelateInSelectModeDoesNotOverwriteSavedShapeWidth() throws {
        let previousWidth = UserDefaults.standard.object(forKey: "annotationShapeWidth")
        UserDefaults.standard.set(4.0, forKey: "annotationShapeWidth")
        defer { UserDefaults.standard.set(previousWidth, forKey: "annotationShapeWidth") }

        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 400, height: 260)),
            selectionRect: CGRect(x: 100, y: 100, width: 400, height: 260)
        )

        let session = try XCTUnwrap(overlay.session)
        session.tapSlot(.select)

        let pixelate = PixelateObject(
            rect: CGRect(x: 20, y: 20, width: 100, height: 60),
            blockSize: 24,
            mode: .pixelate
        )
        session.document.addObject(pixelate)
        session.markChanged()
        XCTAssertEqual(session.lineWidth, 24)

        // Switching to Rectangle or deactivating Select must not persist 24px as shape width.
        session.switchTool(.rectangle)
        XCTAssertEqual(session.lineWidth, 4)
        XCTAssertEqual(UserDefaults.standard.double(forKey: "annotationShapeWidth"), 4.0)
    }

    func testElevatedColorPanelRendersAboveCaptureStackAndDetachesOnClose() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let originalLevel = NSColorPanel.shared.level
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        overlay.show(
            sourceImage: try makeImage(size: CGSize(width: 320, height: 220)),
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220)
        )

        let session = try XCTUnwrap(overlay.session)
        session.showElevatedColorPanel()
        XCTAssertGreaterThan(NSColorPanel.shared.level.rawValue, NSWindow.Level.screenSaver.rawValue + 3)

        overlay.close()
        XCTAssertEqual(NSColorPanel.shared.level, originalLevel)
    }

    func testAllInOneCommandCCopiesRenderedCaptureToClipboard() async throws {
        let suite = "CaptureAllInOneAnnotationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.screenshotClipboardContent = .image
        settings.screenshotClipboardFormat = .png
        let pasteboard = NSPasteboard.withUniqueName()
        let captureCoordinator = CaptureCoordinator(settings: settings, capturePasteboard: pasteboard)

        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(size: screen.frame.size)
        let toolbar = captureCoordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 100, width: 240, height: 160),
            screen: screen,
            frozenImage: frozenImage
        )
        defer { captureCoordinator.dismissAllInOneForTesting() }

        let targetWindow = try XCTUnwrap(toolbar?.annotationOverlay?.canvasWindow ?? NSApp.keyWindow)
        let event = try commandEvent(
            character: "c",
            keyCode: 8,
            modifiers: .command,
            windowNumber: targetWindow.windowNumber
        )
        NSApp.sendEvent(event)

        let deadline = Date(timeIntervalSinceNow: 5.0)
        while Date() < deadline {
            if pasteboard.data(forType: .png) != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    // MARK: - Center lock

    func testCenterLockTogglesMidAnnotationDrag() throws {
        for shortcut in [SquareCenterLockShortcut.default, SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")] {
            try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { toolbar, canvas in
                let down = try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas)
                let drag = try mouse(.leftMouseDragged, at: NSPoint(x: 140, y: 60), in: canvas)
                let up = try mouse(.leftMouseUp, at: NSPoint(x: 140, y: 60), in: canvas)
                canvas.mouseDown(with: down)
                canvas.mouseDragged(with: drag)
                let corner = try XCTUnwrap(canvas.previewDragStart)
                try sendLockKey(.keyDown, shortcut, in: canvas)
                try sendLockKey(.keyDown, shortcut, in: canvas, isRepeat: true)
                let preview = try XCTUnwrap(canvas.previewDrag)
                XCTAssertEqual((preview.start.x + preview.end.x) / 2, corner.x, accuracy: 0.001)
                XCTAssertEqual((preview.start.y + preview.end.y) / 2, corner.y, accuracy: 0.001)
                XCTAssertEqual(toolbar.annotationOverlay?.session?.currentTool, .rectangle)
                try sendLockKey(.keyUp, shortcut, in: canvas)
                XCTAssertEqual(canvas.previewDragStart, corner)

                try sendLockKey(.keyDown, shortcut, in: canvas)
                try sendLockKey(.flagsChanged, shortcut, in: canvas, modifiers: [])
                try sendLockKey(.keyUp, shortcut, in: canvas, modifiers: [])
                try sendLockKey(.flagsChanged, shortcut, in: canvas)
                XCTAssertEqual(canvas.previewDragStart, corner)
                canvas.mouseUp(with: up)
                canvas.document?.clearSelection()
                canvas.mouseDown(with: down)
                canvas.mouseDragged(with: drag)
                XCTAssertEqual(canvas.previewDragStart, corner)
                canvas.mouseUp(with: up)
                XCTAssertEqual(canvas.document?.objects.count, 2)
            }
        }
    }

    func testCenterLockRepeatsAfterShiftReleaseDoNotSwitchTools() throws {
        let custom = SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")
        let cases: [(SquareCenterLockShortcut, Bool)] = [(.default, false), (.default, true), (custom, false), (custom, true)]
        for (shortcut, reinstallToolbar) in cases {
            try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { toolbar, canvas in
                let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
                let window = try XCTUnwrap(canvas.window)
                if reinstallToolbar {
                    // Reinstall the toolbar monitor after SwiftUI has installed the tool monitor.
                    toolbar.setInteractionEnabled(false)
                    toolbar.setInteractionEnabled(true)
                }
                let end = NSPoint(x: 140, y: 60)
                canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas))
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas))
                let corner = try XCTUnwrap(canvas.previewDragStart)
                try sendLockKey(.keyDown, shortcut, in: canvas)
                XCTAssertNotEqual(canvas.previewDragStart, corner)
                try sendLockKey(.flagsChanged, shortcut, in: canvas, modifiers: [])
                try sendLockKey(.keyDown, shortcut, in: canvas, modifiers: [], isRepeat: true)
                window.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(session.activeTool, .rectangle)
                XCTAssertEqual(canvas.previewDragStart, corner)
                canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas, modifiers: []))
                XCTAssertEqual(session.document.objects.count, 1)
                XCTAssertTrue(session.document.objects.first is RectangleObject)
                try sendLockKey(.keyDown, shortcut, in: canvas, modifiers: [], isRepeat: true)
                XCTAssertEqual(session.activeTool, .rectangle)

                let panel = try XCTUnwrap(toolbar.annotationOverlay?.toolbarWindow)
                XCTAssertFalse(panel.canBecomeKey)
                XCTAssertTrue(window.firstResponder === canvas)
                let observation = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification, object: window, queue: nil
                ) { _ in XCTFail("The toolbar tap must preserve canvas focus") }
                defer { NotificationCenter.default.removeObserver(observation) }
                session.tapSlot(.select)
                window.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(canvas.currentTool, .select)
                XCTAssertTrue(window.firstResponder === canvas)
                try sendLockKey(.keyDown, shortcut, in: canvas, modifiers: [], isRepeat: true)
                XCTAssertEqual(session.activeTool, .select, "key=\(shortcut.displayCharacter), reinstall=\(reinstallToolbar)")
                try sendLockKey(.keyUp, shortcut, in: canvas, modifiers: [])
                try sendLockKey(.keyDown, shortcut, in: canvas, modifiers: [])
                XCTAssertEqual(session.activeTool, shortcut == .default ? .counter : .arrow)
                try sendLockKey(.keyUp, shortcut, in: canvas, modifiers: [])
            }
        }
    }

    func testConsumedCenterKeySurvivesAnotherModifiedPressOnEitherSurface() throws {
        let cases = [(false, false), (true, true), (false, true), (true, false)]
        for (fromSelection, toSelection) in cases {
            try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
                let selection = try XCTUnwrap(toolbar.selectionOverlayView)
                let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
                try finishDragHoldingCenterKey(in: fromSelection ? selection : canvas, keyboard: canvas)
                XCTAssertEqual(session.activeTool, .rectangle)

                // Option excludes the physical key from the new gesture's geometry.
                let next: NSView = toSelection ? selection : canvas
                let point = NSPoint(x: 15, y: 15)
                next.mouseDown(with: try mouse(.leftMouseDown, at: point, in: next, modifiers: .option))
                try sendLockKey(.keyDown, .default, in: canvas, modifiers: [], isRepeat: true)
                XCTAssertEqual(session.activeTool, .rectangle, "selection=\(fromSelection) → \(toSelection)")
                next.mouseUp(with: try mouse(.leftMouseUp, at: point, in: next, modifiers: []))
                try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
                try sendLockKey(.keyDown, .default, in: canvas, modifiers: [])
                XCTAssertEqual(session.activeTool, .counter)
                try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
            }
        }
    }

    func testCenterKeyProtectionEndsOnFocusLossDisableOrSessionReplacement() throws {
        enum Boundary: CaseIterable { case focusLoss, disable, replace }
        for boundary in Boundary.allCases {
            for fromSelection in [false, true] {
                try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
                    let selection = try XCTUnwrap(toolbar.selectionOverlayView)
                    try finishDragHoldingCenterKey(in: fromSelection ? selection : canvas, keyboard: canvas)
                    try sendLockKey(.keyDown, .default, in: canvas, modifiers: [], isRepeat: true)
                    XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .rectangle)

                    switch boundary {
                    case .focusLoss:
                        let window = try XCTUnwrap(canvas.window)
                        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                    case .disable:
                        toolbar.setInteractionEnabled(false)
                        toolbar.setInteractionEnabled(true)
                    case .replace:
                        toolbar.close()
                        toolbar.show()
                        toolbar.annotationOverlay?.session?.selectSubtool(.rectangle)
                    }
                    let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
                    window.contentView?.layoutSubtreeIfNeeded()
                    let target = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
                    XCTAssertTrue(window.makeFirstResponder(target))
                    XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .rectangle)
                    try sendLockKey(.keyDown, .default, in: target, modifiers: [], isRepeat: true)
                    XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .counter,
                                   "\(boundary), selection=\(fromSelection)")
                    try sendLockKey(.keyUp, .default, in: target, modifiers: [])
                }
            }
        }
    }

    func testSelectionCenterKeyReleasedInTextDoesNotBlockANewUnconsumedRepeat() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let selection = try XCTUnwrap(toolbar.selectionOverlayView)
            let window = try XCTUnwrap(canvas.window)
            try finishDragHoldingCenterKey(in: selection, keyboard: canvas)
            let text = RecordingTextView(frame: canvas.bounds)
            canvas.addSubview(text)
            defer { text.removeFromSuperview() }
            XCTAssertTrue(window.makeFirstResponder(text))
            try sendLockKey(.keyUp, .default, in: text, modifiers: [])
            XCTAssertEqual(text.releasedKeyCodes, [SquareCenterLockShortcut.default.keyCode])
            try sendLockKey(.keyDown, .default, in: text, modifiers: [])
            XCTAssertEqual(text.string, "c")
            XCTAssertTrue(window.makeFirstResponder(canvas))
            try sendLockKey(.keyDown, .default, in: canvas, modifiers: [], isRepeat: true)
            XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .counter)
            try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
        }
    }

    func testShiftCReachesFocusedAnnotationText() throws {
        try withCenterLockToolbar(tool: .text) { toolbar, canvas in
            let window = try XCTUnwrap(canvas.window)
            let point = NSPoint(x: 60, y: 80)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: point, in: canvas, modifiers: []))
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: point, in: canvas, modifiers: []))
            let text = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
            XCTAssertTrue(window.firstResponder === text)
            XCTAssertEqual(toolbar.annotationOverlay?.isEditingText, true)
            try sendLockKey(.keyDown, .default, in: canvas)
            try sendLockKey(.keyUp, .default, in: canvas)
            XCTAssertEqual(text.string, "C")
            XCTAssertEqual(canvas.currentTool, .text)

            text.setMarkedText(
                "中文", selectedRange: NSRange(location: 2, length: 0),
                replacementRange: NSRange(location: 1, length: 0)
            )
            XCTAssertTrue(text.hasMarkedText())
            let event = try commandEvent(
                character: "C", keyCode: 8, modifiers: .shift, windowNumber: window.windowNumber
            )
            XCTAssertTrue(toolbar.handleKeyboardEvent(event) === event)
            XCTAssertTrue(text.hasMarkedText())
            XCTAssertEqual(text.string, "C中文")
            text.unmarkText()
        }
    }

    func testCenterLockStillTogglesDuringSelectionCreation() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let selection = try XCTUnwrap(toolbar.selectionOverlayView)
            var preview: CGRect?
            selection.onSelectionPreviewChanged = { preview = $0 }
            let end = NSPoint(x: 90, y: 70)
            selection.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 50, y: 50), in: selection))
            try sendLockKey(.keyUp, .default, in: canvas)
            selection.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: selection))
            let corner = CGRect(x: 50, y: 50, width: 40, height: 40)
            XCTAssertEqual(preview, corner)
            try sendLockKey(.keyDown, .default, in: canvas)
            XCTAssertEqual(preview, CGRect(x: 10, y: 10, width: 80, height: 80))
            try sendLockKey(.flagsChanged, .default, in: canvas, modifiers: [])
            try sendLockKey(.keyDown, .default, in: canvas, modifiers: [], isRepeat: true)
            XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .rectangle)
            try sendLockKey(.flagsChanged, .default, in: canvas)
            try sendLockKey(.keyUp, .default, in: canvas)
            XCTAssertEqual(preview, corner)
            try sendLockKey(.keyDown, .default, in: canvas)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: try XCTUnwrap(selection.window))
            XCTAssertNotEqual(preview, corner)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: try XCTUnwrap(canvas.window))
            XCTAssertEqual(preview, corner)
            selection.mouseUp(with: try mouse(.leftMouseUp, at: end, in: selection))
        }
    }

    private func finishDragHoldingCenterKey(in surface: NSView, keyboard: AnnotationCanvasNSView) throws {
        let end = NSPoint(x: 240, y: 180)
        surface.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 50, y: 50), in: surface))
        try sendLockKey(.keyUp, .default, in: keyboard)
        surface.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: surface))
        try sendLockKey(.keyDown, .default, in: keyboard)
        try sendLockKey(.flagsChanged, .default, in: keyboard, modifiers: [])
        surface.mouseUp(with: try mouse(.leftMouseUp, at: end, in: surface, modifiers: []))
    }

    func testSelectionMouseUpDoesNotReleaseAHeldCenterKey() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let selection = try XCTUnwrap(toolbar.selectionOverlayView)
            let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
            try finishDragHoldingCenterKey(in: selection, keyboard: canvas)
            XCTAssertEqual(session.activeTool, .rectangle)
            try sendLockKey(.keyDown, .default, in: canvas, modifiers: [], isRepeat: true)
            XCTAssertEqual(session.activeTool, .rectangle)
            try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
            try sendLockKey(.keyDown, .default, in: canvas, modifiers: [])
            XCTAssertEqual(session.activeTool, .counter)
            try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
        }
    }

    func testCenterLockRepeatsReachUnrelatedTextAndActiveComposition() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let other = NSPanel(
                contentRect: canvas.bounds, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
            )
            other.isReleasedWhenClosed = false
            other.hidesOnDeactivate = false
            defer { other.close() }
            let text = RecordingTextView(frame: canvas.bounds)
            other.contentView = text
            try sendLockKey(.keyDown, .default, in: canvas)
            try sendLockKey(.flagsChanged, .default, in: canvas, modifiers: [])
            other.orderBack(nil)
            other.makeKey()
            XCTAssertTrue(other.makeFirstResponder(text))
            XCTAssertTrue(other.firstResponder === text)
            try sendLockKey(.keyDown, .default, in: text, modifiers: [], isRepeat: true)
            XCTAssertEqual(text.keyCodes, [SquareCenterLockShortcut.default.keyCode])
            XCTAssertEqual(text.string, "c")

            let input = RecordingTextView(frame: canvas.bounds)
            canvas.addSubview(input)
            defer { input.removeFromSuperview() }
            let window = try XCTUnwrap(canvas.window)
            window.makeKey()
            XCTAssertTrue(window.makeFirstResponder(input))
            input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                                replacementRange: NSRange(location: 0, length: 0))
            try sendLockKey(.keyDown, .default, in: input, modifiers: [], isRepeat: true)
            XCTAssertEqual(input.keyCodes, [SquareCenterLockShortcut.default.keyCode])
            XCTAssertTrue(input.hasMarkedText())
            XCTAssertEqual(input.string, "中文")
            input.unmarkText()
            XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .rectangle)
        }
    }

    private final class RecordingTextView: NSTextView {
        var keyCodes: [UInt16] = []
        var releasedKeyCodes: [UInt16] = []
        override func keyUp(with event: NSEvent) {
            releasedKeyCodes.append(event.keyCode)
            super.keyUp(with: event)
        }
        override func keyDown(with event: NSEvent) {
            keyCodes.append(event.keyCode)
            if !hasMarkedText() { super.keyDown(with: event) }
        }
    }

    func testCenterLockResetsOnFocusLossAndIgnoresReplayedAndModifiedEvents() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let window = try XCTUnwrap(canvas.window)
            let end = NSPoint(x: 140, y: 60)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas))
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas))
            let corner = try XCTUnwrap(canvas.previewDragStart)
            for modifiers: NSEvent.ModifierFlags in [[], .option, .control, [.option, .shift]] {
                let event = try commandEvent(
                    character: "c", keyCode: 8, modifiers: modifiers, windowNumber: window.windowNumber
                )
                XCTAssertNotNil(toolbar.handleKeyboardEvent(event))
                XCTAssertEqual(canvas.previewDragStart, corner)
            }
            try sendLockKey(.keyDown, .default, in: canvas)
            XCTAssertNotEqual(canvas.previewDragStart, corner)
            XCTAssertTrue(window.makeFirstResponder(nil))
            XCTAssertEqual(canvas.previewDragStart, corner)
            XCTAssertTrue(window.makeFirstResponder(canvas))
            try sendLockKey(.keyDown, .default, in: canvas, isRepeat: true)
            XCTAssertEqual(canvas.previewDragStart, corner)
            try sendLockKey(.keyDown, .default, in: canvas)
            XCTAssertNotEqual(canvas.previewDragStart, corner)
            try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
            XCTAssertEqual(canvas.previewDragStart, corner)
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas))
        }
    }

    func testDisablingAllInOneEndsPendingOptionDragBeforeTheNextPointerEvent() throws {
        try withCenterLockToolbar(tool: .select) { toolbar, canvas in
            let document = try XCTUnwrap(canvas.document)
            let center = CGPoint(x: 100, y: 80)
            let counter = CounterObject(center: center, number: 7)
            document.addObject(counter)
            let start = canvas.convert(
                NSPoint(x: center.x * canvas.zoomScale, y: center.y * canvas.zoomScale), to: nil
            )
            let end = NSPoint(x: start.x + 30, y: start.y)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: start, in: canvas, modifiers: .option))
            XCTAssertFalse(canvas.canSwitchTool)
            toolbar.setInteractionEnabled(false)
            XCTAssertTrue(canvas.canSwitchTool)
            toolbar.setInteractionEnabled(true)
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas, modifiers: .option))
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas, modifiers: .option))
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual(counter.center, center)
        }
    }

    func testAllInOneTracksTheInsertedOptionCopyEvenWhenTheDragIsInterrupted() throws {
        enum End: CaseIterable { case release, focusLoss, disable, escape, switchTool, discardPrompt }
        for end in End.allCases {
            try withCenterLockToolbar(tool: .select) { toolbar, canvas in
                let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
                let document = session.document
                let window = try XCTUnwrap(canvas.window)
                let center = CGPoint(x: 100, y: 80)
                let original = CounterObject(center: center, number: 7)
                document.addObject(original)
                session.markChanged()
                let scale = canvas.zoomScale
                let start = canvas.convert(NSPoint(x: center.x * scale, y: center.y * scale), to: nil)
                let last = NSPoint(x: start.x + 40 * scale, y: start.y)
                let late = NSPoint(x: start.x + 80 * scale, y: start.y)
                canvas.mouseDown(with: try mouse(.leftMouseDown, at: start, in: canvas, modifiers: .option))
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: last, in: canvas, modifiers: .option))
                let copy = try XCTUnwrap(document.selectedObject as? CounterObject)
                XCTAssertNotEqual(copy.id, original.id)
                switch end {
                case .release: canvas.mouseUp(with: try mouse(.leftMouseUp, at: last, in: canvas, modifiers: []))
                case .focusLoss: XCTAssertTrue(window.makeFirstResponder(nil))
                case .disable: toolbar.setInteractionEnabled(false)
                case .escape: try sendEscape(window: window)
                case .switchTool:
                    session.switchTool(.rectangle)
                    window.contentView?.layoutSubtreeIfNeeded()
                case .discardPrompt: session.requestDiscardConfirmation()
                }
                XCTAssertTrue(canvas.canSwitchTool, "\(end)")
                XCTAssertEqual(session.selectedObjectID, end == .escape || end == .switchTool ? nil : copy.id, "\(end)")
                XCTAssertEqual(session.selectedObjectID, document.selectedObjectID, "\(end)")
                if end == .disable { toolbar.setInteractionEnabled(true) }
                if end == .discardPrompt { session.dismissDiscardConfirmation() }
                if end != .release {
                    canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: late, in: canvas, modifiers: []))
                    canvas.mouseUp(with: try mouse(.leftMouseUp, at: late, in: canvas, modifiers: []))
                }
                XCTAssertEqual(document.objects.map(\.id), [original.id, copy.id])
                XCTAssertEqual(copy.center, CGPoint(x: 140, y: 80))
                document.undo()
                XCTAssertEqual(document.objects.map(\.id), [original.id])
                document.redo()
                XCTAssertEqual((document.objects.last as? CounterObject)?.center, CGPoint(x: 140, y: 80))
            }
        }
    }

    func testSelectionReleasesTheCenterKeyHeldAtPressWhenItsKeyboardWindowResigns() throws {
        let shortcut = SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")
        try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { toolbar, canvas in
            let selection = try XCTUnwrap(toolbar.selectionOverlayView)
            XCTAssertEqual(selection.squareCenterLockShortcut, shortcut)
            selection.centerLockForPress = heldCenterKey
            var preview: CGRect?
            selection.onSelectionPreviewChanged = { preview = $0 }
            let end = NSPoint(x: 90, y: 70)
            selection.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 50, y: 50), in: selection))
            selection.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: selection))
            let centered = CGRect(x: 10, y: 10, width: 80, height: 80)
            XCTAssertEqual(preview, centered)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: try XCTUnwrap(selection.window))
            XCTAssertEqual(preview, centered)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: try XCTUnwrap(canvas.window))
            XCTAssertEqual(preview, CGRect(x: 50, y: 50, width: 40, height: 40))
            selection.mouseUp(with: try mouse(.leftMouseUp, at: end, in: selection))
            try sendLockKey(.keyDown, shortcut, in: canvas, modifiers: [])
            XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .arrow)
            try sendLockKey(.keyUp, shortcut, in: canvas, modifiers: [])
        }
    }

    private func heldCenterKey(
        _ flags: NSEvent.ModifierFlags, _ shortcut: SquareCenterLockShortcut
    ) -> CenterLockKeyTracker {
        var state = CenterLockKeyTracker()
        _ = state.handle(
            keyCode: shortcut.keyCode, isKeyUp: false, isRepeat: false,
            modifiers: flags, shortcut: shortcut
        )
        return state
    }

    func testCenterLockAlreadyHeldAtMouseDown() throws {
        let shortcut = SquareCenterLockShortcut(keyCode: 0, displayCharacter: "A")
        try withCenterLockToolbar(tool: .rectangle, shortcut: shortcut) { _, canvas in
            canvas.centerLockForPress = heldCenterKey
            let end = NSPoint(x: 140, y: 60)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas))
            let origin = try XCTUnwrap(canvas.previewDragStart)
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas))
            let preview = try XCTUnwrap(canvas.previewDrag)
            XCTAssertNotEqual(preview.start, origin)
            XCTAssertEqual((preview.start.x + preview.end.x) / 2, origin.x, accuracy: 0.001)
            XCTAssertEqual((preview.start.y + preview.end.y) / 2, origin.y, accuracy: 0.001)
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas))
        }
    }

    func testCenterLockReleasesOnlyWhenItsOwnWindowLosesKeyFocus() throws {
        try withCenterLockToolbar(tool: .rectangle) { toolbar, canvas in
            let window = try XCTUnwrap(canvas.window)
            let other = try XCTUnwrap(toolbar.selectionOverlayView?.window)
            let end = NSPoint(x: 140, y: 60)
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 100, y: 80), in: canvas))
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: canvas))
            let corner = try XCTUnwrap(canvas.previewDragStart)
            try sendLockKey(.keyDown, .default, in: canvas)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: other)
            XCTAssertNotEqual(canvas.previewDragStart, corner)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            XCTAssertEqual(canvas.previewDragStart, corner)
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, in: canvas))
            try sendLockKey(.keyDown, .default, in: canvas, modifiers: [])
            XCTAssertEqual(toolbar.annotationOverlay?.session?.activeTool, .counter)
            try sendLockKey(.keyUp, .default, in: canvas, modifiers: [])
        }
    }

    private func withCenterLockToolbar(
        tool: AnnotationTool, shortcut: SquareCenterLockShortcut = .default,
        perform: (CaptureAllInOneToolbarWindow, AnnotationCanvasNSView) throws -> Void
    ) throws {
        let keys = [
            "annotationLastTool", "squareCenterLockKeyCode", "squareCenterLockDisplayCharacter",
            AllInOneToolSlot.shape.defaultsKey, AllInOneToolSlot.vector.defaultsKey,
        ]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        AppSettings().squareCenterLockShortcut = shortcut
        let toolbar = try makeFrozenToolbar()
        toolbar.eventMonitorRegistrar.addGlobal = { _, _ in nil }
        defer { toolbar.close() }
        toolbar.show()
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        toolbar.annotationOverlay?.session?.selectSubtool(tool)
        window.contentView?.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        window.makeKey()
        XCTAssertTrue(window.makeFirstResponder(canvas))
        XCTAssertEqual(canvas.currentTool, tool)
        XCTAssertEqual(canvas.squareCenterLockShortcut, shortcut)
        canvas.centerLockForPress = { _, _ in CenterLockKeyTracker() }
        toolbar.selectionOverlayView?.centerLockForPress = canvas.centerLockForPress
        try perform(toolbar, canvas)
    }

    private func mouse(
        _ type: NSEvent.EventType, at point: NSPoint, in view: NSView, modifiers: NSEvent.ModifierFlags = .shift
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: 0,
            windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func sendLockKey(
        _ type: NSEvent.EventType, _ shortcut: SquareCenterLockShortcut, in view: NSView,
        modifiers: NSEvent.ModifierFlags = .shift, isRepeat: Bool = false
    ) throws {
        let key = modifiers.contains(.shift) ? shortcut.displayCharacter : shortcut.displayCharacter.lowercased()
        let character = type == .flagsChanged ? "" : key
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: isRepeat, keyCode: type == .flagsChanged ? 56 : shortcut.keyCode
        )))
    }

    // MARK: - Escape

    func testEscapeLadderOrder() {
        func resolve(
            editing: Bool = false,
            colorPanel: Bool = false,
            external: Bool = false,
            selected: Bool = false,
            unsaved: Bool = false,
            confirmingDiscard: Bool = false
        ) -> AllInOneEscapeAction {
            .resolve(
                isEditingText: editing,
                isColorPanelVisible: colorPanel,
                isExternalWindowKey: external,
                hasSelectedObject: selected,
                hasUnsavedChanges: unsaved,
                isConfirmingDiscard: confirmingDiscard
            )
        }
        XCTAssertEqual(resolve(editing: true, colorPanel: true, external: true, selected: true), .commitText)
        XCTAssertEqual(resolve(editing: true), .commitText)
        XCTAssertEqual(resolve(colorPanel: true, external: true, selected: true), .closeColorPanel)
        // The color panel is open but never became key.
        XCTAssertEqual(resolve(colorPanel: true, selected: true), .closeColorPanel)
        XCTAssertEqual(resolve(colorPanel: true), .closeColorPanel)
        XCTAssertEqual(resolve(external: true, selected: true), .passThrough)
        XCTAssertEqual(resolve(external: true), .passThrough)
        XCTAssertEqual(resolve(selected: true), .clearSelection)
        XCTAssertEqual(resolve(unsaved: true, confirmingDiscard: false), .promptDiscard)
        XCTAssertEqual(resolve(unsaved: true, confirmingDiscard: true), .dismissDiscardPrompt)
        XCTAssertEqual(resolve(editing: true, confirmingDiscard: true), .dismissDiscardPrompt)
        XCTAssertEqual(resolve(external: true, confirmingDiscard: true), .passThrough)
        XCTAssertEqual(resolve(), .cancelCapture)
    }

    func testEscapeClosesAVisibleColorPanelWhileTheCanvasIsKey() throws {
        for hasSelection in [false, true] {
            let toolbar = try makeFrozenToolbar()
            defer { toolbar.close() }
            var cancelCount = 0
            toolbar.onCancel = { cancelCount += 1 }
            toolbar.show()
            let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
            document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
            if !hasSelection { document.clearSelection() }

            let colorPanel = NSColorPanel.shared
            colorPanel.level = CaptureAllInOneToolbarWindow.colorPanelLevel
            colorPanel.orderFront(nil)
            let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
            canvasWindow.makeKey()
            XCTAssertTrue(colorPanel.isVisible)
            if NSApp.isActive {
                XCTAssertTrue(canvasWindow.isKeyWindow)
            }

            try sendEscape(window: canvasWindow)
            XCTAssertFalse(colorPanel.isVisible)
            XCTAssertEqual(cancelCount, 0)
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual(document.selectedObject != nil, hasSelection)
            if NSApp.isActive {
                XCTAssertTrue(canvasWindow.isKeyWindow)
            }
        }
    }

    func testEscapeDeselectsBeforeCancellingCapture() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var cancelCount = 0
        toolbar.onCancel = { cancelCount += 1 }
        toolbar.show()

        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))

        try sendEscape()
        XCTAssertNil(document.selectedObject)
        XCTAssertEqual(document.objects.count, 1)
        XCTAssertEqual(cancelCount, 0)

        try sendEscape(isRepeat: true)
        XCTAssertEqual(cancelCount, 0, "Holding Esc must not go on to cancel the capture")

        // Dirty capture prompts inline discard confirmation instead of silently dropping annotations.
        try sendEscape()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertTrue(toolbar.annotationOverlay?.isConfirmingDiscard == true)

        // Pressing Esc again dismisses the discard confirmation.
        try sendEscape()
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(toolbar.annotationOverlay?.isConfirmingDiscard == true)

        // Clean capture cancels immediately on Esc.
        document.undo()
        try sendEscape()
        XCTAssertEqual(cancelCount, 1)
    }

    func testEscapeInTheColorPanelDoesNotCancelCapture() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var cancelled = false
        toolbar.onCancel = { cancelled = true }
        toolbar.show()

        let colorPanel = NSColorPanel.shared
        colorPanel.level = CaptureAllInOneToolbarWindow.colorPanelLevel
        NSApp.activate(ignoringOtherApps: true)
        colorPanel.makeKeyAndOrderFront(nil)
        let deadline = Date(timeIntervalSinceNow: 2)
        while !colorPanel.isKeyWindow, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        try XCTSkipUnless(colorPanel.isKeyWindow, "The test host could not be activated")

        try sendEscape()
        XCTAssertFalse(cancelled)
        XCTAssertFalse(colorPanel.isVisible, "Esc closes the color panel")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)

        toolbar.close()
        XCTAssertEqual(colorPanel.level, .floating)
    }

    // MARK: - Arrow keys

    func testArrowNudgeRules() {
        func delta(
            _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = [], editing: Bool = false,
            selected: Bool = false, colorPanel: Bool = false, external: Bool = false
        ) -> CGPoint? {
            AllInOneArrowNudge.delta(
                keyCode: keyCode, modifiers: modifiers, isEditingText: editing, hasSelectedObject: selected,
                isColorPanelVisible: colorPanel, isExternalWindowKey: external
            )
        }
        XCTAssertEqual(delta(123), CGPoint(x: -1, y: 0))
        XCTAssertEqual(delta(124), CGPoint(x: 1, y: 0))
        XCTAssertEqual(delta(125), CGPoint(x: 0, y: -1))
        XCTAssertEqual(delta(126), CGPoint(x: 0, y: 1))
        XCTAssertEqual(delta(126, .shift), CGPoint(x: 0, y: 10))
        // Real arrow events carry these flags too.
        XCTAssertEqual(delta(123, [.shift, .numericPad, .function]), CGPoint(x: -10, y: 0))
        for modifier in [NSEvent.ModifierFlags.command, .option, .control, [.command, .shift]] {
            XCTAssertNil(delta(123, modifier))
        }
        XCTAssertNil(delta(0))
        XCTAssertNil(delta(123, editing: true))
        XCTAssertNil(delta(123, selected: true))
        XCTAssertNil(delta(123, colorPanel: true))
        XCTAssertNil(delta(123, external: true))
    }

    func testArrowKeysMoveTheSelectionCanvasAndToolbar() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let panel = try XCTUnwrap(toolbar.annotationOverlay?.toolbarWindow)
        let panelStart = panel.frame

        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
        // Back to back, as when the key is held.
        for _ in 0..<5 { try sendArrow(126, isRepeat: true) }
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 5))
        // Only vertically: on a narrow display the wide panel is held at the side margin.
        XCTAssertEqual(panel.frame.minY, panelStart.minY + 5)
        try sendArrow(125, modifiers: .shift)
        try sendArrow(123, modifiers: .shift)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: -9, dy: -5))
        XCTAssertEqual(panel.frame.minY, panelStart.minY - 5)
    }

    func testArrowKeysStopAtTheScreenEdgeWithoutResizing() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 14)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        for _ in 0..<3 { try sendArrow(123, modifiers: .shift) }
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: -14, dy: 0))
    }

    func testArrowKeysMoveTheSelectedObjectUntilEscapeDeselectsIt() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let point = max(1, 1 / session.displayScale)
        let origin = CGRect(x: 60, y: 60, width: 80, height: 50)
        session.document.addObject(RectangleObject(rect: origin))
        func rect() -> CGRect? { (session.document.objects.first as? RectangleObject)?.rect }

        try sendArrow(124)
        XCTAssertEqual(rect(), origin.offsetBy(dx: point, dy: 0))
        try sendArrow(126, modifiers: .shift)
        let moved = origin.offsetBy(dx: point, dy: -max(1, 10 / session.displayScale))
        XCTAssertEqual(rect(), moved)
        XCTAssertEqual(canvasWindow.frame, start)

        NSApp.sendEvent(try commandEvent(
            character: "z", keyCode: 6, modifiers: .command, windowNumber: canvasWindow.windowNumber
        ))
        XCTAssertEqual(rect(), origin.offsetBy(dx: point, dy: 0))
        session.document.selectObject(id: session.document.objects.first?.id)
        try sendEscape()
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
    }

    func testArrowKeysLeaveTheSelectionAloneWhileAnObjectIsSelected() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        let start = canvasWindow.frame
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(RectangleObject(rect: CGRect(x: 20, y: 30, width: 80, height: 50)))
        XCTAssertNotNil(document.selectedObject)
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start)

        document.clearSelection()
        try sendArrow(124)
        XCTAssertEqual(canvasWindow.frame, start.offsetBy(dx: 1, dy: 0))
    }

    func testArrowKeysMoveTheTextCaretWhileEditing() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        UserDefaults.standard.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }

        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }
        toolbar.annotationOverlay?.session?.selectSubtool(.text)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let start = canvasWindow.frame
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 60, y: 80), modifierFlags: [], timestamp: 0,
                windowNumber: canvasWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
        }
        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        textView.insertText("Label", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.selectedRange().location, 5)

        try sendArrow(123)
        XCTAssertEqual(textView.selectedRange().location, 4)
        XCTAssertEqual(canvasWindow.frame, start)
    }

    // MARK: - Redaction stays on its content (2x display)

    func testSolidRedactionCoversItsContentAfterArrowNudges() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        try assertRedacted(fixture)

        for _ in 0..<4 { try sendArrow(124, modifiers: .shift) }
        try assertRedacted(fixture)
        for _ in 0..<3 { try sendArrow(126, modifiers: .shift) }
        try assertRedacted(fixture)
        try sendArrow(123)
        try sendArrow(125)
        try assertRedacted(fixture)
    }

    func testSolidRedactionCoversItsContentAfterTheSelectionChanges() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        let start = fixture.selection

        fixture.selectionView.onSelectionChanged?(start.offsetBy(dx: 40, dy: 0))
        try assertRedacted(fixture)
        fixture.selectionView.onSelectionChanged?(start.offsetBy(dx: 40, dy: 30))
        try assertRedacted(fixture)
        // Resizing from the left and top edges moves the image origin too.
        fixture.selectionView.onSelectionChanged?(
            CGRect(x: start.minX + 20, y: start.minY, width: start.width - 20, height: start.height + 15)
        )
        try assertRedacted(fixture)
    }

    func testSolidRedactionDoesNotDriftWithFractionalSelections() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        var selection = fixture.selection
        selection.size = CGSize(width: 380.3, height: 260.3)
        for step in 0..<60 {
            let direction: CGFloat = step < 30 ? 1 : -1
            selection = selection.offsetBy(dx: 1.3 * direction, dy: 0.7 * direction)
            fixture.selectionView.onSelectionChanged?(selection)
            try assertRedacted(fixture)
        }
    }

    func testUndoAfterMovingTheSelectionKeepsTheRedactionInPlace() throws {
        let fixture = try makeRedactedToolbar()
        defer { fixture.toolbar.close() }
        let document = try XCTUnwrap(fixture.toolbar.annotationOverlay?.annotationDocument)
        // Off to the side, so removing it leaves only the redaction.
        document.addObject(RectangleObject(rect: CGRect(x: 10, y: 10, width: 20, height: 20)))
        document.clearSelection()
        for _ in 0..<4 { try sendArrow(124, modifiers: .shift) }

        document.undo()
        XCTAssertEqual(document.objects.count, 1)
        try assertRedacted(fixture)
    }

    private struct RedactionFixture {
        let toolbar: CaptureAllInOneToolbarWindow
        let selectionView: AllInOneSelectionOverlayView
        let selection: CGRect
    }

    private static let redactedPixelSize = CGSize(width: 120, height: 88)

    /// A white 2x desktop with a red secret, covered exactly by a black solid redaction.
    private func makeRedactedToolbar() throws -> RedactionFixture {
        let screen = try XCTUnwrap(NSScreen.main)
        let pixels = CGSize(width: screen.frame.width * 2, height: screen.frame.height * 2)
        let selection = CGRect(
            x: 200, y: screen.visibleFrame.minY - screen.frame.minY + 130, width: 380, height: 260
        )
        // Top-left pixel coordinates inside the selection.
        let block = CGRect(origin: CGPoint(x: 300, y: 200), size: Self.redactedPixelSize)

        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: pixels))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(
            x: selection.minX * 2 + block.minX, y: selection.maxY * 2 - block.maxY,
            width: block.width, height: block.height
        ))

        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selection, screen: screen, presets: [.freeform], activePreset: .freeform,
            frozenImage: try XCTUnwrap(context.makeImage())
        )
        toolbar.show()
        let redaction = PixelateObject(rect: block, mode: .solid)
        redaction.style = AnnotationKit.StrokeStyle(color: .black)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        document.addObject(redaction)
        document.clearSelection()
        let selectionView = try XCTUnwrap(NSApp.windows.lazy
            .filter(\.isVisible)
            .compactMap { $0.contentView as? AllInOneSelectionOverlayView }.first)
        return RedactionFixture(toolbar: toolbar, selectionView: selectionView, selection: selection)
    }

    /// The export shows none of the secret, and the block covers nothing else.
    private func assertRedacted(
        _ fixture: RedactionFixture, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let session = try XCTUnwrap(fixture.toolbar.annotationOverlay?.session)
        let image = try XCTUnwrap(session.renderedOutputImage(for: .pin))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var leaked = 0
        var covered = 0
        for index in stride(from: 0, to: image.width * image.height * 4, by: 4) where bytes[index + 1] < 250 {
            if bytes[index] > 5 { leaked += 1 } else { covered += 1 }
        }
        XCTAssertEqual(leaked, 0, "Pixels of the secret are visible", file: file, line: line)
        XCTAssertEqual(
            covered, Int(Self.redactedPixelSize.width * Self.redactedPixelSize.height), file: file, line: line
        )
    }

    private func showNudgeToolbar(x: CGFloat) throws -> (CaptureAllInOneToolbarWindow, NSWindow) {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let toolbar = CaptureAllInOneToolbarWindow(
            // Leaves room for the tool panel below, even on a small CI display.
            selectionRect: CGRect(x: x, y: visible.minY + 130, width: 400, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
        toolbar.show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        return (toolbar, try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow))
    }

    private func activeTargetWindow() throws -> NSWindow {
        if let keyWindow = NSApp.keyWindow {
            return keyWindow
        }
        return try XCTUnwrap(
            NSApp.windows.first {
                $0.isVisible && $0.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil
            }
        )
    }

    private func sendArrow(
        _ keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false
    ) throws {
        let key = [123: NSEvent.SpecialKey.leftArrow, 124: .rightArrow, 125: .downArrow, 126: .upArrow][Int(keyCode)]
        let characters = String(try XCTUnwrap(key).unicodeScalar)
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers.union([.numericPad, .function]), timestamp: 0,
            windowNumber: try activeTargetWindow().windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: keyCode
        )))
    }

    private func sendEscape(isRepeat: Bool = false, window: NSWindow? = nil) throws {
        let targetWindow = try window ?? activeTargetWindow()
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: targetWindow.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: isRepeat,
            keyCode: 53
        )))
    }

    private func makeFrozenToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        return CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 300, width: 320, height: 220),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(size: screen.frame.size)
        )
    }

    private func makeImage(size: CGSize) throws -> CGImage {
        let width = max(1, Int(size.width))
        let height = max(1, Int(size.height))
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func commandEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testSavingDuringTextCommitSupersedesDeferredStudioHandoff() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let suite = "CaptureAllInOneAnnotationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        defer {
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 200, width: 320, height: 220), screen: screen,
            frozenImage: try makeImage(size: screen.frame.size)
        ))
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let actions = try XCTUnwrap(session.actions)
        let completed = expectation(description: "The first action completes")
        let openStudio = try XCTUnwrap(toolbar.onOpenStudio)
        toolbar.onOpenStudio = { image, document, rect in
            openStudio(image, document, rect)
            completed.fulfill()
        }
        var saved = false
        toolbar.onSaveRendered = { _, _ in
            saved = true
            completed.fulfill()
        }

        session.handleTextEditingStarted(fontSize: 24, hasFill: false, hasOutline: false, hasStroke: false)
        overlay.openInStudio()
        XCTAssertNil(coordinator.annotationWindow)
        actions.onSave()
        XCTAssertTrue(session.isExporting)
        wait(for: [completed], timeout: 2)

        XCTAssertTrue(saved)
        XCTAssertNil(coordinator.annotationWindow)
        XCTAssertFalse(session.isInvalidated)
    }

    func testClosingToolbarCancelsDeferredStudioHandoff() throws {
        let toolbar = try makeFrozenToolbar()
        var opened = false
        toolbar.onOpenStudio = { _, _, _ in opened = true }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.handleTextEditingStarted(fontSize: 24, hasFill: false, hasOutline: false, hasStroke: false)
        session.openInStudio()
        toolbar.close()

        let drained = expectation(description: "Pending text commit callbacks ran")
        DispatchQueue.main.async { drained.fulfill() }
        withExtendedLifetime(toolbar) { wait(for: [drained], timeout: 2) }
        XCTAssertTrue(session.isInvalidated)
        XCTAssertFalse(opened)
    }

    func testDeferredStudioHandoffStillOpensAfterTextCommit() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        let opened = expectation(description: "Studio receives the committed text document")
        toolbar.onOpenStudio = { _, _, _ in opened.fulfill() }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.handleTextEditingStarted(fontSize: 24, hasFill: false, hasOutline: false, hasStroke: false)
        let commit = session.commitEditingTrigger
        session.openInStudio()
        XCTAssertEqual(session.commitEditingTrigger, commit + 1)
        wait(for: [opened], timeout: 2)
    }

    func testStudioHandoffPassesLiveVectorDocumentIntoAnnotationEditorWindow() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let suite = "CaptureAllInOneAnnotationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let coordinator = CaptureCoordinator(settings: settings)
        defer {
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(screen.frame.width), height: Int(screen.frame.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let selection = CGRect(x: 100, y: 200, width: 320, height: 220)
        context.clear(CGRect(origin: .zero, size: screen.frame.size))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [1, 0, 0, 0.5])))
        context.fill(CGRect(x: selection.minX, y: selection.minY, width: 80, height: 60))
        let frozenImage = try XCTUnwrap(context.makeImage())
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: selection,
            screen: screen,
            frozenImage: frozenImage
        ))

        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let doc = try XCTUnwrap(overlay.annotationDocument)
        let rectObj = RectangleObject(rect: CGRect(x: 20, y: 20, width: 80, height: 60))
        doc.addObject(rectObj)

        overlay.openInStudio()

        let studio = try XCTUnwrap(coordinator.annotationWindow)
        studio.contentView?.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(studio.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let source = try XCTUnwrap(canvas.sourceImage)
        XCTAssertEqual(source.width, 320)
        XCTAssertEqual(source.height, 220)
        XCTAssertLessThan(source.bytesPerRow, frozenImage.bytesPerRow, "The editor must not keep a display-sized crop stride")
        XCTAssertEqual(source.colorSpace?.name, CGColorSpace.displayP3)
        let bitmap = NSBitmapImageRep(cgImage: source)
        let lowerLeft = try XCTUnwrap(bitmap.colorAt(x: 10, y: 210))
        XCTAssertEqual(lowerLeft.alphaComponent, 0.5, accuracy: 0.01)
        XCTAssertEqual(lowerLeft.redComponent, 1, accuracy: 0.01)
        XCTAssertEqual(bitmap.colorAt(x: 10, y: 10)?.alphaComponent, 0)
        XCTAssertTrue(studio.document === doc)
        XCTAssertEqual(studio.document.objects.count, 1)
        XCTAssertTrue(studio.document.canUndo)
        studio.document.undo()
        XCTAssertTrue(studio.document.objects.isEmpty)
        studio.document.redo()
        XCTAssertEqual((studio.document.objects.first as? RectangleObject)?.rect, rectObj.rect)
    }

    func testStudioHandoffReleasesFrozenImageWhileSolidRedactionRemainsEditable() throws {
        try assertStudioReleasesRedactionSource(moveSelection: false)
    }

    func testStudioHandoffReleasesEarlierRedactionCropAfterSelectionMoves() throws {
        try assertStudioReleasesRedactionSource(moveSelection: true)
    }

    private func makeTrackedFrozenImage(size: CGSize, released: XCTestExpectation) throws -> CGImage {
        let width = Int(size.width)
        let height = Int(size.height)
        let byteCount = width * height * 4
        let bytes = try XCTUnwrap(malloc(byteCount))
        memset(bytes, 255, byteCount)
        let pixels = NSData(bytesNoCopy: bytes, length: byteCount) { buffer, _ in
            free(buffer)
            released.fulfill()
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func assertStudioReleasesRedactionSource(moveSelection: Bool) throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let suite = "CaptureAllInOneAnnotationShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        defer {
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
        }

        let released = expectation(description: "The frozen display's data provider releases its pixels")
        let redaction = PixelateObject(rect: CGRect(x: 20, y: 20, width: 80, height: 60), mode: .pixelate)
        weak var previousToolbar: CaptureAllInOneToolbarWindow?
        let document = try autoreleasepool {
            let frozen = try makeTrackedFrozenImage(size: screen.frame.size, released: released)
            let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
                selectionRect: CGRect(x: 100, y: 200, width: 320, height: 220), screen: screen, frozenImage: frozen
            ))
            previousToolbar = toolbar
            let overlay = try XCTUnwrap(toolbar.annotationOverlay)
            let session = try XCTUnwrap(overlay.session)
            session.document.addObject(redaction)
            PixelateObject.prewarmInteractiveCache(
                for: session.sourceImage, blockSize: redaction.blockSize, mode: redaction.mode
            )
            _ = try XCTUnwrap(session.renderedOutputImage(for: .pin))
            session.document.beginDrag()
            redaction.mode = .solid
            session.document.endDrag()
            if moveSelection {
                let previous = session.sourceImage
                session.document.clearSelection()
                try sendArrow(124)
                XCTAssertFalse(session.sourceImage === previous)
            }
            overlay.openInStudio()
            return session.document
        }

        let studio = try XCTUnwrap(coordinator.annotationWindow)
        XCTAssertNil(previousToolbar)
        XCTAssertTrue(studio.document === document)
        XCTAssertTrue(document.objects.first === redaction)
        XCTAssertEqual(redaction.mode, .solid)
        wait(for: [released], timeout: 2)
        XCTAssertTrue(coordinator.annotationWindow === studio)
        document.undo()
        XCTAssertEqual((document.objects.first as? PixelateObject)?.mode, .pixelate)
        document.redo()
        XCTAssertEqual((document.objects.first as? PixelateObject)?.mode, .solid)
    }

    func testDiscardConfirmationBlocksShortcutsAndArrowNudgingInAllInOneHUD() throws {
        let (toolbar, canvasWindow) = try showNudgeToolbar(x: 200)
        defer { toolbar.close() }

        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let doc = try XCTUnwrap(overlay.annotationDocument)
        doc.addObject(RectangleObject(rect: CGRect(x: 20, y: 20, width: 60, height: 40)))
        doc.clearSelection()

        var copyCount = 0
        var saveCount = 0
        var pinCount = 0
        toolbar.onCopyRendered = { _, _ in copyCount += 1 }
        toolbar.onSaveRendered = { _, _ in saveCount += 1 }
        toolbar.onPinRendered = { _, _ in pinCount += 1 }

        overlay.promptDiscardConfirmation()
        XCTAssertTrue(overlay.isConfirmingDiscard)
        XCTAssertNil(AllInOneArrowNudge.delta(
            keyCode: 124,
            modifiers: [],
            isEditingText: false,
            hasSelectedObject: false,
            isColorPanelVisible: false,
            isExternalWindowKey: false,
            isConfirmingDiscard: true
        ))

        let startFrame = canvasWindow.frame
        try sendArrow(124)
        NSApp.sendEvent(try commandEvent(character: "\r", keyCode: 36, modifiers: [], windowNumber: canvasWindow.windowNumber))
        NSApp.sendEvent(try commandEvent(character: "c", keyCode: 8, modifiers: .command, windowNumber: canvasWindow.windowNumber))
        NSApp.sendEvent(try commandEvent(character: "c", keyCode: 8, modifiers: [.command, .shift], windowNumber: canvasWindow.windowNumber))
        NSApp.sendEvent(try commandEvent(character: "s", keyCode: 1, modifiers: .command, windowNumber: canvasWindow.windowNumber))
        NSApp.sendEvent(try commandEvent(character: "p", keyCode: 35, modifiers: .command, windowNumber: canvasWindow.windowNumber))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        XCTAssertEqual(canvasWindow.frame, startFrame)
        XCTAssertEqual(copyCount, 0)
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(pinCount, 0)
        XCTAssertTrue(overlay.isConfirmingDiscard)

        try sendEscape()
        XCTAssertFalse(overlay.isConfirmingDiscard)
    }

    func testStillModeSwitcherImmediatelyForwardsCleanSelections() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var switches: [CaptureStageMode] = []
        toolbar.onScrolling = { _ in switches.append(.scroll) }
        toolbar.onSubtitles = { _ in switches.append(.subtitles) }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        session.selectCaptureMode(.still)
        session.selectCaptureMode(.scroll)
        session.selectCaptureMode(.subtitles)

        XCTAssertEqual(switches, [.scroll, .subtitles])
        XCTAssertFalse(session.isConfirmingDiscard)
    }

    func testStillModeSwitchConfirmsInlineAndPreservesEditsUntilDiscard() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        var switches: [CaptureStageMode] = []
        var cancellations = 0
        toolbar.onScrolling = { _ in switches.append(.scroll) }
        toolbar.onSubtitles = { _ in switches.append(.subtitles) }
        toolbar.onCancel = { cancellations += 1 }
        toolbar.show()
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let panel = try XCTUnwrap(overlay.toolbarWindow)
        let initialFrame = panel.frame
        session.tapSlot(.shape)
        let object = RectangleObject(rect: CGRect(x: 20, y: 20, width: 80, height: 60))
        session.document.addObject(object)

        session.selectCaptureMode(.scroll)
        XCTAssertTrue(overlay.isConfirmingDiscard)
        XCTAssertTrue(overlay.toolbarWindow === panel)
        XCTAssertFalse(session.showsSubbar)
        XCTAssertEqual(panel.frame.height - 2 * CaptureAllInOneAnnotationOverlay.shadowPadding.height, 44)
        XCTAssertEqual(panel.frame.minY, initialFrame.minY, accuracy: 0.5)
        XCTAssertTrue(switches.isEmpty)

        overlay.dismissDiscardConfirmation()
        XCTAssertFalse(overlay.isConfirmingDiscard)
        XCTAssertTrue(session.showsSubbar)
        XCTAssertEqual(session.document.objects.first?.id, object.id)
        XCTAssertTrue(session.document.hasUnsavedChanges)
        XCTAssertTrue(switches.isEmpty)

        session.selectCaptureMode(.scroll)
        let escape = try commandEvent(
            character: "\u{1B}", keyCode: 53, modifiers: [],
            windowNumber: try XCTUnwrap(overlay.canvasWindow).windowNumber
        )
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        XCTAssertFalse(overlay.isConfirmingDiscard)
        XCTAssertEqual(session.document.objects.first?.id, object.id)
        XCTAssertTrue(switches.isEmpty)

        session.selectCaptureMode(.subtitles)
        XCTAssertTrue(overlay.isConfirmingDiscard)
        overlay.confirmDiscard()
        XCTAssertFalse(overlay.isConfirmingDiscard)
        XCTAssertEqual(switches, [.subtitles])
        XCTAssertEqual(cancellations, 0)

        overlay.promptDiscardConfirmation()
        overlay.confirmDiscard()
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(switches, [.subtitles])
    }

    func testDestructiveModeSwitchesPromptDiscardWhenAnnotationsExist() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }

        var scrollCount = 0
        var subtitleCount = 0
        var timerCount = 0
        var recordingCount = 0
        var windowCount = 0
        var areaCount = 0
        toolbar.onScrolling = { _ in scrollCount += 1 }
        toolbar.onSubtitles = { _ in subtitleCount += 1 }
        toolbar.onTimer = { _ in timerCount += 1 }
        toolbar.onRecording = { _ in recordingCount += 1 }
        toolbar.onWindow = { windowCount += 1 }
        toolbar.onArea = { _ in areaCount += 1 }
        toolbar.show()

        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let actions = try XCTUnwrap(overlay.session?.actions)
        let doc = try XCTUnwrap(overlay.annotationDocument)
        doc.addObject(RectangleObject(rect: CGRect(x: 20, y: 20, width: 80, height: 60)))

        let cases: [(name: String, trigger: () -> Void, count: () -> Int)] = [
            ("scrolling", { actions.onLongCapture(.scrolling) }, { scrollCount }),
            ("subtitles", { actions.onLongCapture(.subtitles) }, { subtitleCount }),
            ("timer", { actions.onTimer() }, { timerCount }),
            ("recording", { actions.onRecording() }, { recordingCount }),
            ("window", { actions.onWindow() }, { windowCount }),
            ("area", { actions.onArea() }, { areaCount }),
        ]

        for item in cases {
            let before = item.count()
            item.trigger()
            XCTAssertTrue(overlay.isConfirmingDiscard, "\(item.name) should prompt discard")
            XCTAssertEqual(item.count(), before, "\(item.name) must not run before confirmation")

            overlay.dismissDiscardConfirmation()
            XCTAssertFalse(overlay.isConfirmingDiscard)
            XCTAssertEqual(item.count(), before, "Keep Editing must cancel pending \(item.name)")

            item.trigger()
            XCTAssertTrue(overlay.isConfirmingDiscard)
            overlay.confirmDiscard()
            XCTAssertFalse(overlay.isConfirmingDiscard)
            XCTAssertEqual(item.count(), before + 1, "Confirming discard should execute \(item.name)")
        }
    }

    func testEscapePreservesActiveIMEMarkedTextBeforeDismissingInlineDiscardPrompt() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }
        toolbar.show()

        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        canvasWindow.contentView?.layoutSubtreeIfNeeded()

        session.tapSlot(.text)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let canvas = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))

        let clickPoint = NSPoint(x: 80, y: 100)
        canvas.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        canvas.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: canvasWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let textView = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        canvasWindow.makeFirstResponder(textView)
        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        // Open inline discard prompt while IME composition is active.
        overlay.promptDiscardConfirmation()
        XCTAssertTrue(overlay.isConfirmingDiscard)

        let escapeWhileComposing = try commandEvent(
            character: "\u{1B}",
            keyCode: 53,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )
        XCTAssertNotNil(
            toolbar.handleKeyboardEvent(escapeWhileComposing),
            "Esc must pass through to the text input client while IME marked text is active"
        )
        XCTAssertTrue(overlay.isConfirmingDiscard)

        // Once IME composition ends, Esc regains discard-prompt priority.
        textView.unmarkText()
        XCTAssertFalse(textView.hasMarkedText())
        let escapeAfterComposition = try commandEvent(
            character: "\u{1B}",
            keyCode: 53,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )
        XCTAssertNil(toolbar.handleKeyboardEvent(escapeAfterComposition))
        XCTAssertFalse(overlay.isConfirmingDiscard)
    }

    func testReturnAndGlobalEscapeHonorIMEMarkedTextAndUnrelatedTextInputGuards() throws {
        let toolbar = try makeFrozenToolbar()
        defer { toolbar.close() }

        var copied = 0
        var cancelled = 0
        toolbar.onCopyRendered = { _, _ in copied += 1 }
        toolbar.onCancel = { cancelled += 1 }
        toolbar.show()

        let canvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        var markedText = true
        var unrelatedTextInput = false
        toolbar.hasActiveMarkedText = { markedText }
        toolbar.hasUnrelatedCapsoTextInput = { unrelatedTextInput }

        toolbar.selectionOverlayView?.squareCenterLockShortcut = .default
        let centerKey = try commandEvent(
            character: "C", keyCode: 8, modifiers: .shift, windowNumber: canvasWindow.windowNumber
        )
        let returnEvent = try commandEvent(
            character: "\r",
            keyCode: 36,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )
        let escapeEvent = try commandEvent(
            character: "\u{1B}",
            keyCode: 53,
            modifiers: [],
            windowNumber: canvasWindow.windowNumber
        )

        // Active composition owns character keys as well as Return and Escape.
        XCTAssertNotNil(toolbar.handleKeyboardEvent(centerKey))
        XCTAssertNotNil(toolbar.handleKeyboardEvent(returnEvent))
        toolbar.handleGlobalEscapeEvent(escapeEvent)
        XCTAssertEqual(copied, 0)
        XCTAssertEqual(cancelled, 0)

        // Unrelated Capso text input must also block Return and global Escape.
        markedText = false
        unrelatedTextInput = true
        XCTAssertNotNil(toolbar.handleKeyboardEvent(centerKey))
        XCTAssertNotNil(toolbar.handleKeyboardEvent(returnEvent))
        toolbar.handleGlobalEscapeEvent(escapeEvent)
        XCTAssertEqual(copied, 0)
        XCTAssertEqual(cancelled, 0)

        // Clearing guards restores global Escape, while stale session tokens stay ignored.
        unrelatedTextInput = false
        XCTAssertNil(toolbar.handleKeyboardEvent(centerKey))
        toolbar.handleGlobalEscapeEvent(escapeEvent, sessionToken: 999_999)
        XCTAssertEqual(cancelled, 0)
        toolbar.handleGlobalEscapeEvent(escapeEvent)
        XCTAssertEqual(cancelled, 1)
    }
}
