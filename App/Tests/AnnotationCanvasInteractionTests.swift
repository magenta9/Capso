import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso
@testable import AnnotationKit

@MainActor
final class AnnotationCanvasInteractionTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        NSApp.activate(ignoringOtherApps: true)
        pumpRunLoop()
    }

    func testReopenedSelectionKeepsRedoAndInspectorEditsUndoToSavedStyle() throws {
        let (view, source) = makeCanvas(tool: .select)
        source.addObject(RectangleObject(
            rect: CGRect(x: 150, y: 220, width: 160, height: 160),
            style: StrokeStyle(color: .red, filled: true)
        ))
        source.addObject(RectangleObject(rect: CGRect(x: 0, y: 0, width: 30, height: 30)))
        source.undo()
        let reopened = source.copyForReopening()
        view.document = reopened
        let suite = "ReopenedSelection.\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let session = AnnotationToolSession(
            document: reopened, sourceImage: try makeImage(width: 800, height: 600),
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite))
        )
        session.currentTool = .select
        click(view, at: NSPoint(x: 220, y: 300))
        XCTAssertNotNil(reopened.selectedObject)
        XCTAssertFalse(reopened.hasUnsavedChanges)
        XCTAssertTrue(reopened.canRedo)
        session.style.color = .blue
        XCTAssertTrue(reopened.hasUnsavedChanges)
        XCTAssertFalse(reopened.canRedo)
        XCTAssertEqual(reopened.objects.first?.style.color, .blue)
        session.undo()
        XCTAssertFalse(reopened.hasUnsavedChanges)
        XCTAssertEqual(reopened.objects.first?.style.color, .red)

        reopened.selectObject(id: reopened.objects.first?.id)
        session.handleSizeSliderEditingChanged(true)
        session.sliderValue = 8
        session.sliderValue = 11
        session.handleSizeSliderEditingChanged(false)
        XCTAssertEqual(reopened.objects.first?.style.lineWidth, 11)
        session.undo()
        XCTAssertEqual(reopened.objects.first?.style.lineWidth, 3)
        XCTAssertFalse(reopened.hasUnsavedChanges)
    }

    func testShiftDragCommitsASquareRectangle() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        drag(view, from: NSPoint(x: 100, y: 400), to: NSPoint(x: 300, y: 320), modifierFlags: .shift)

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.width, 200, accuracy: 0.001)
    }

    func testFreeDragKeepsTheRectangleUnconstrained() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        drag(view, from: NSPoint(x: 100, y: 400), to: NSPoint(x: 300, y: 320))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, 200, accuracy: 0.001)
        XCTAssertEqual(rect.height, 80, accuracy: 0.001)
    }

    func testShiftDragCommitsACircularEllipse() throws {
        let (view, document) = makeCanvas(tool: .ellipse)

        drag(view, from: NSPoint(x: 120, y: 420), to: NSPoint(x: 260, y: 380), modifierFlags: .shift)

        let rect = try XCTUnwrap(document.objects.first as? EllipseObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.width, 140, accuracy: 0.001)
    }

    func testShiftDragSnapsANearHorizontalLineFlat() throws {
        let (view, document) = makeCanvas(tool: .line)

        drag(view, from: NSPoint(x: 100, y: 300), to: NSPoint(x: 280, y: 288), modifierFlags: .shift)

        let line = try XCTUnwrap(document.objects.first as? LineObject)
        XCTAssertEqual(line.end.y, line.start.y, accuracy: 0.001)
        // The 45° snap rotates the drag rather than projecting it, so the line
        // keeps the length the pointer implied.
        let length = hypot(line.end.x - line.start.x, line.end.y - line.start.y)
        XCTAssertEqual(length, hypot(180, 12), accuracy: 0.001)
    }

    func testTogglingShiftMidDragUpdatesThePreviewLive() throws {
        let (view, _) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))

        // The canvas is flipped, so the mouse-down at window y 400 anchors the
        // drag at image y 200 (view height 600).
        let anchor = CGPoint(x: 100, y: 200)

        let freeEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertNotEqual(abs(freeEnd.x - anchor.x), abs(freeEnd.y - anchor.y), accuracy: 0.001)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        let lockedEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertEqual(abs(lockedEnd.x - anchor.x), abs(lockedEnd.y - anchor.y), accuracy: 0.001)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: []))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), freeEnd)
    }

    func testShiftDoesNotConstrainThePreviewForFreehand() throws {
        let (view, _) = makeCanvas(tool: .freehand)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        let free = try XCTUnwrap(view.previewDragEnd)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), free, "Freehand strokes are not constrained by Shift")
    }

    func testShiftHeldBeforeMouseDownStillConstrainsTheDrag() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        // Shift is already down when the drag starts, so no flagsChanged arrives
        // during it — the lock has to come from mouseDown's modifier flags.
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400), modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
    }

    func testShiftPlusCCommitsARectangleCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 300, y: 320), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? RectangleObject).rect
        XCTAssertEqual(rect.origin.x, -100, accuracy: 0.001)
        XCTAssertEqual(rect.origin.y, 0, accuracy: 0.001)
        XCTAssertEqual(rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(rect.height, 400, accuracy: 0.001)
        XCTAssertEqual(rect.midX, 100, accuracy: 0.001)
        XCTAssertEqual(rect.midY, 200, accuracy: 0.001)
    }

    func testShiftPlusCCommitsACircularEllipseCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .ellipse)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 420), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 260, y: 380), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 260, y: 380), modifierFlags: .shift))

        let rect = try XCTUnwrap(document.objects.first as? EllipseObject).rect
        XCTAssertEqual(rect.width, rect.height, accuracy: 0.001)
        XCTAssertEqual(rect.midX, 120, accuracy: 0.001)
        XCTAssertEqual(rect.midY, 180, accuracy: 0.001)
    }

    func testShiftPlusCCommitsALineCenteredOnClick() throws {
        let (view, document) = makeCanvas(tool: .line)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 300), modifierFlags: .shift))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 280, y: 288), modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 280, y: 288), modifierFlags: .shift))

        let line = try XCTUnwrap(document.objects.first as? LineObject)
        let click = CGPoint(x: 100, y: 300)
        XCTAssertEqual((line.start.x + line.end.x) / 2, click.x, accuracy: 0.001)
        XCTAssertEqual((line.start.y + line.end.y) / 2, click.y, accuracy: 0.001)
        XCTAssertEqual(line.end.y, line.start.y, accuracy: 0.001)
    }

    func testStudioKeepsTheDrawingToolWhenShiftReleasesBeforeTheCenterKey() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }
        UserDefaults.standard.set(AnnotationTool.rectangle.rawValue, forKey: "annotationLastTool")
        let window = try makeEditor()
        defer { window.close() }
        window.show()
        XCTAssertTrue(waitUntil(window: window) {
            window.contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.currentTool == .rectangle
        })
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.centerLockForPress = { _, _ in CenterLockKeyTracker() }
        let shortcut = canvas.squareCenterLockShortcut
        let key = shortcut.displayCharacter.lowercased()
        let end = NSPoint(x: 160, y: 180)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 160), modifierFlags: .shift))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, modifierFlags: .shift))
        let corner = try XCTUnwrap(canvas.previewDragStart)
        NSApp.sendEvent(keyEvent(keyCode: shortcut.keyCode, characters: key.uppercased(), modifierFlags: .shift,
                                 windowNumber: window.windowNumber))
        XCTAssertNotEqual(canvas.previewDragStart, corner)
        NSApp.sendEvent(keyEvent(type: .flagsChanged, keyCode: 56, characters: "", modifierFlags: [],
                                 windowNumber: window.windowNumber))
        NSApp.sendEvent(keyEvent(keyCode: shortcut.keyCode, characters: key, modifierFlags: [],
                                 windowNumber: window.windowNumber, isRepeat: true))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(canvas.currentTool, .rectangle)
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertTrue(window.document.objects.first is RectangleObject)
        NSApp.sendEvent(keyEvent(keyCode: 1, characters: "s", modifierFlags: [], windowNumber: window.windowNumber))
        NSApp.sendEvent(keyEvent(type: .keyUp, keyCode: 1, characters: "s", modifierFlags: [],
                                 windowNumber: window.windowNumber))
        XCTAssertTrue(waitUntil(window: window) { canvas.currentTool == .select })
        XCTAssertTrue(window.firstResponder === canvas)
        NSApp.sendEvent(keyEvent(keyCode: shortcut.keyCode, characters: key, modifierFlags: [],
                                 windowNumber: window.windowNumber, isRepeat: true))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(canvas.currentTool, .select)
        NSApp.sendEvent(keyEvent(type: .keyUp, keyCode: shortcut.keyCode, characters: key, modifierFlags: [],
                                 windowNumber: window.windowNumber))
    }

    func testTogglingCMidDragRecentersThePreviewLive() throws {
        let (view, _) = makeCanvas(tool: .rectangle)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))

        let cornerStart = try XCTUnwrap(view.previewDragStart)
        XCTAssertEqual(cornerStart.x, 100, accuracy: 0.001)
        XCTAssertEqual(cornerStart.y, 200, accuracy: 0.001)

        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        let centeredStart = try XCTUnwrap(view.previewDragStart)
        let centeredEnd = try XCTUnwrap(view.previewDragEnd)
        XCTAssertEqual((centeredStart.x + centeredEnd.x) / 2, 100, accuracy: 0.001)
        XCTAssertEqual((centeredStart.y + centeredEnd.y) / 2, 200, accuracy: 0.001)

        view.handleCenterLockKeyEvent(keyEvent(type: .keyUp, keyCode: 8, characters: "c", modifierFlags: .shift))
        let restored = try XCTUnwrap(view.previewDragStart)
        XCTAssertEqual(restored.x, cornerStart.x, accuracy: 0.001)
        XCTAssertEqual(restored.y, cornerStart.y, accuracy: 0.001)
    }

    func testShiftPlusCDoesNotConstrainFreehand() throws {
        let (view, _) = makeCanvas(tool: .freehand)

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 400)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 320)))
        let free = try XCTUnwrap(view.previewDragEnd)

        view.flagsChanged(with: flagsChangedEvent(modifierFlags: .shift))
        view.handleCenterLockKeyEvent(keyEvent(keyCode: 8, characters: "c", modifierFlags: .shift))
        XCTAssertEqual(try XCTUnwrap(view.previewDragEnd), free)
    }

    func testAllDrawingToolsIncludingTextAreSticky() {
        for tool in AnnotationTool.allCases where tool != .select {
            XCTAssertTrue(
                AnnotationCanvasView.stickyTools.contains(tool),
                "Expected \(tool) to stay active after creating an annotation"
            )
        }
    }

    func testTextToolStaysActiveAcrossMultipleTextAnnotations() throws {
        let (view, document) = makeCanvas(tool: .text)
        var switchedToSelect = false
        view.onObjectCreated = {
            if !AnnotationCanvasView.stickyTools.contains(view.currentTool) {
                switchedToSelect = true
                view.currentTool = .select
            }
        }

        // First click opens inline text editor.
        click(view, at: NSPoint(x: 120, y: 460))
        XCTAssertTrue(view.isEditingText)
        let firstTextView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        firstTextView.insertText("First", replacementRange: NSRange(location: 0, length: 0))

        // Clicking outside commits the first label without spawning an empty box
        // on the same click and keeps the Text tool active.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertFalse(view.isEditingText)
        XCTAssertFalse(switchedToSelect)
        XCTAssertEqual(view.currentTool, .text)
        XCTAssertEqual(document.objects.count, 1)
        let firstObject = try XCTUnwrap(document.objects.first as? TextObject)
        XCTAssertEqual(firstObject.text, "First")
        XCTAssertEqual(document.selectedObjectID, firstObject.id)

        // Next click immediately opens a new text box without re-selecting the tool,
        // and clears the prior selection so toolbar edits don't mutate the first box.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertTrue(view.isEditingText)
        XCTAssertNil(document.selectedObjectID)
        let secondTextView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        secondTextView.insertText("Second", replacementRange: NSRange(location: 0, length: 0))

        view.commitTextEditingIfNeeded()
        XCTAssertFalse(view.isEditingText)
        XCTAssertFalse(switchedToSelect)
        XCTAssertEqual(view.currentTool, .text)
        XCTAssertEqual(document.objects.count, 2)
        XCTAssertEqual((document.objects.last as? TextObject)?.text, "Second")
    }

    func testOutsideClickWhileReeditingInSelectModeFallsThroughToSelectAnotherObject() throws {
        let (view, document) = makeCanvas(tool: .select)
        let text = TextObject(text: "Hello", origin: CGPoint(x: 100, y: 120), boxSize: CGSize(width: 140, height: 50))
        let rect = RectangleObject(
            rect: CGRect(x: 360, y: 300, width: 120, height: 80),
            style: StrokeStyle(filled: true)
        )
        document.addObject(text)
        document.addObject(rect)
        document.clearSelection()

        // Double-click text in flipped canvas coordinates (view height = 600 -> window y = 600 - imageY).
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 140, y: 460), clickCount: 2))
        XCTAssertTrue(view.isEditingText)

        // Click on the rectangle outside the text editor -> commits text AND selects rectangle.
        click(view, at: NSPoint(x: 420, y: 260))
        XCTAssertFalse(view.isEditingText)
        XCTAssertEqual(document.selectedObjectID, rect.id)
    }

    func testClosingAReopenedDocumentChecksUncommittedInlineText() throws {
        let document = AnnotationDocument(imageSize: CGSize(width: 600, height: 400))
        document.addObject(TextObject(text: "Before", origin: CGPoint(x: 80, y: 80), boxSize: CGSize(width: 240, height: 70)))
        let window = AnnotationEditorWindow(
            image: try makeImage(width: 600, height: 400), initialDocument: document.copyForReopening(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot", onSave: { _, didSave in didSave(nil) },
            onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
        defer { window.close() }
        window.show()
        _ = waitUntil(window: window) { window.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil }
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.currentTool = .select
        let point = canvas.convert(NSPoint(x: 100 * canvas.zoomScale, y: 95 * canvas.zoomScale), to: nil)
        click(canvas, at: point, clickCount: 2, windowNumber: window.windowNumber)
        let field = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        field.insertText("After", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual((window.document.objects.first as? TextObject)?.text, "After")
        window.document.undo()
        XCTAssertEqual((window.document.objects.first as? TextObject)?.text, "Before")
    }

    func testFullEditorKeepsTextToolActiveAcrossMultipleLabelsAndNextSession() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        let previousFontSize = UserDefaults.standard.object(forKey: "annotationTextFontSize")
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: "annotationLastTool")
        UserDefaults.standard.set(48.0, forKey: "annotationTextFontSize")
        defer {
            UserDefaults.standard.set(previousTool, forKey: "annotationLastTool")
            UserDefaults.standard.set(previousFontSize, forKey: "annotationTextFontSize")
        }

        let image = try makeImage(width: 600, height: 400)
        let window1 = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in didSave(nil) },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer {
            window1.close()
            window1.contentView = nil
            pumpRunLoop()
        }

        window1.show()
        _ = waitUntil(window: window1) {
            window1.windowNumber > 0
                && window1.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil
        }
        let canvas1 = try XCTUnwrap(window1.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas1.currentTool, .arrow)

        // Press 'T' shortcut through the live AnnotationToolShortcutMonitor.
        // AnnotationCanvasView lives inside ZoomableScrollContainer's nested NSHostingView,
        // so flushing layout while pumping ensures both SwiftUI update hops settle on CI.
        NSApp.sendEvent(keyEvent(keyCode: 17, characters: "t", modifierFlags: [], windowNumber: window1.windowNumber))
        _ = waitUntil(window: window1) {
            canvas1.currentTool == .text
                && UserDefaults.standard.string(forKey: "annotationLastTool") == AnnotationTool.text.rawValue
        }
        XCTAssertEqual(canvas1.currentTool, .text)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Place first text label and commit by clicking outside on the canvas.
        let point1 = canvas1.convert(NSPoint(x: 80, y: 80), to: nil)
        click(canvas1, at: point1, windowNumber: window1.windowNumber)
        _ = waitUntil(window: window1) { canvas1.isEditingText }
        XCTAssertTrue(canvas1.isEditingText)
        let textView1 = try XCTUnwrap(canvas1.firstSubview(of: NSTextView.self))
        textView1.insertText("First Label", replacementRange: NSRange(location: 0, length: 0))

        // Compute the outside click after layout/text sizing so it is guaranteed
        // outside the active text editor box regardless of backing scale or zoom.
        let editor1Frame = canvas1.firstSubview(of: AnnotationTextEditor.self)?.frame ?? .zero
        let outsideCanvasPoint = NSPoint(x: 320, y: max(220, editor1Frame.maxY + 40))
        let point2 = canvas1.convert(outsideCanvasPoint, to: nil)
        click(canvas1, at: point2, windowNumber: window1.windowNumber)
        _ = waitUntil(window: window1) { !canvas1.isEditingText }
        XCTAssertFalse(canvas1.isEditingText, "Outside click should commit without spawning an empty box")
        XCTAssertEqual(canvas1.currentTool, .text, "Text tool must remain active after committing")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)
        XCTAssertEqual((window1.document.objects.first as? TextObject)?.text, "First Label")

        // Immediately place a second label WITHOUT pressing T again.
        let point2ForSecondLabel = canvas1.convert(outsideCanvasPoint, to: nil)
        click(canvas1, at: point2ForSecondLabel, windowNumber: window1.windowNumber)
        _ = waitUntil(window: window1) { canvas1.isEditingText }
        XCTAssertTrue(canvas1.isEditingText)
        XCTAssertNil(window1.document.selectedObjectID)
        let textView2 = try XCTUnwrap(canvas1.firstSubview(of: NSTextView.self))
        textView2.insertText("Second Label", replacementRange: NSRange(location: 0, length: 0))
        window1.contentView?.layoutSubtreeIfNeeded()
        pumpRunLoop()

        // Commit via Esc — Text tool should still stay active.
        let escEvent = keyEvent(keyCode: 53, characters: "\u{1B}", modifierFlags: [], windowNumber: window1.windowNumber)
        if !window1.performKeyEquivalent(with: escEvent) {
            textView2.keyDown(with: escEvent)
        }
        _ = waitUntil(window: window1) { !canvas1.isEditingText }
        XCTAssertFalse(canvas1.isEditingText)
        XCTAssertEqual(canvas1.currentTool, .text)
        XCTAssertEqual(window1.document.objects.compactMap { ($0 as? TextObject)?.text }, ["First Label", "Second Label"])
        XCTAssertEqual(UserDefaults.standard.string(forKey: "annotationLastTool"), AnnotationTool.text.rawValue)

        // Open a second editor session: Text tool must still be active on reopen.
        let window2 = AnnotationEditorWindow(
            image: image,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in didSave(nil) },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: {}
        )
        defer {
            window2.close()
            window2.contentView = nil
            pumpRunLoop()
        }

        window2.show()
        _ = waitUntil(window: window2) {
            guard let canvas = window2.contentView?.firstSubview(of: AnnotationCanvasNSView.self) else {
                return false
            }
            return canvas.currentTool == .text
        }
        let canvas2 = try XCTUnwrap(window2.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertEqual(canvas2.currentTool, .text)

        let point3 = canvas2.convert(NSPoint(x: 120, y: 120), to: nil)
        click(canvas2, at: point3, windowNumber: window2.windowNumber)
        _ = waitUntil(window: window2) { canvas2.isEditingText }
        XCTAssertTrue(canvas2.isEditingText, "Clicking directly in a new session should start text editing without re-selecting T")
    }

    func testSourceImageLayerBindsContentsFrameOriginZoomAndOrientation() throws {
        let topRedBottomBlue = try makeTwoToneImage(width: 200, height: 100)
        let frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let document = AnnotationDocument(imageSize: frame.size)
        document.addObject(RectangleObject(
            rect: CGRect(x: 10, y: 10, width: 30, height: 20),
            style: StrokeStyle(color: .green, filled: true)
        ))
        document.clearSelection()
        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = topRedBottomBlue

        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        hostWindow.displayIfNeeded()

        let imageLayer = view.sourceImageBackingLayer
        XCTAssertFalse(imageLayer.isHidden)
        XCTAssertTrue((imageLayer.contents as AnyObject?) === (topRedBottomBlue as AnyObject))
        XCTAssertEqual(imageLayer.frame, CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertTrue(view.transparencyBackdropLayer.isHidden)

        // Verify upright rendering orientation AND pixel alignment between the
        // GPU sourceImageLayer and the annotationOverlayView in the same render:
        // green annotation at top-left (10..40, 10..30) sits inside the red top half,
        // while bottom half (y=80) stays blue.
        let rendered = try renderLayerPixels(try XCTUnwrap(view.layer), size: CGSize(width: 200, height: 100))
        let greenAnnotationPixel = pixelRGBA(in: rendered, width: 200, x: 25, y: 20)
        let topPixel = pixelRGBA(in: rendered, width: 200, x: 100, y: 20)
        let bottomPixel = pixelRGBA(in: rendered, width: 200, x: 100, y: 80)
        XCTAssertGreaterThan(greenAnnotationPixel.g, 150, "Top-left green annotation must align with top half")
        XCTAssertLessThan(greenAnnotationPixel.r, 100)
        XCTAssertGreaterThan(topPixel.r, 200, "Top half of sourceImageLayer must stay red (upright)")
        XCTAssertLessThan(topPixel.b, 50)
        XCTAssertGreaterThan(bottomPixel.b, 200, "Bottom half of sourceImageLayer must stay blue (upright)")
        XCTAssertLessThan(bottomPixel.r, 50)

        // Zoom + expanded negative canvasOrigin keeps sourceImageLayer pixel-aligned
        // and reveals the transparency checkerboard behind the grown area.
        view.setFrameSize(NSSize(width: 480, height: 240))
        view.zoomScale = 2.0
        view.canvasOrigin = CGPoint(x: -20, y: -10)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(imageLayer.frame, CGRect(x: 40, y: 20, width: 400, height: 200))
        XCTAssertFalse(view.transparencyBackdropLayer.isHidden)

        // Switching to a different-resolution image updates contents and geometry.
        let croppedImage = try makeImage(width: 120, height: 80)
        view.canvasOrigin = .zero
        view.zoomScale = 1.0
        view.setFrameSize(NSSize(width: 120, height: 80))
        view.sourceImage = croppedImage
        view.layoutSubtreeIfNeeded()

        XCTAssertTrue((imageLayer.contents as AnyObject?) === (croppedImage as AnyObject))
        XCTAssertEqual(imageLayer.frame, CGRect(x: 0, y: 0, width: 120, height: 80))

        // Clearing sourceImage hides the layer and releases contents.
        view.sourceImage = nil
        XCTAssertTrue(imageLayer.isHidden)
        XCTAssertNil(imageLayer.contents)
    }

    func testFullyClippedRulerReleasesTheNextDragAndSurvivesUndo() throws {
        let image = try makeImage(width: 240, height: 240)
        let session = AllInOneAnnotationSession(sourceImage: image, displayScale: 1, initialTool: .ruler)
        let document = session.document
        let (view, _) = makeCanvas(tool: .ruler)
        view.document = document
        view.rulerSession = session.ruler
        view.sourceImage = image
        view.onDocumentChanged = { session.markChanged() }
        func at(_ x: CGFloat) -> CGPoint { view.convert(CGPoint(x: x, y: 80), to: nil) }

        drag(view, from: at(120), to: at(200))
        let mark = try XCTUnwrap(document.selectedObject as? RulerObject)
        session.replaceSourceImage(try makeImage(width: 160, height: 240), displayScale: 1)
        view.sourceImage = session.sourceImage
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: at(114)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: at(153)))
        XCTAssertEqual(session.ruler.reading, "41 px")
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: at(154)))
        XCTAssertNil(session.ruler.reading)
        XCTAssertEqual(mark.start.x, 120)
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: at(154)))
        XCTAssertEqual(mark.start.x, 160)
        XCTAssertTrue(mark.bounds.isNull)
        XCTAssertNil(document.selectedObjectID)
        XCTAssertNil(session.selectedObjectID)
        XCTAssertNil(session.ruler.reading)

        drag(view, from: at(154), to: at(130))
        XCTAssertEqual(document.objects.count, 2)
        XCTAssertEqual(session.ruler.reading, "24 px")
        XCTAssertEqual(mark.start.x, 160)
        document.undo()
        XCTAssertEqual(document.objects.count, 1)
        document.undo()
        XCTAssertEqual((document.objects.first as? RulerObject)?.start.x, 120)
        document.redo()
        session.replaceSourceImage(image, displayScale: 1)
        let restored = try XCTUnwrap(document.objectAt(point: CGPoint(x: 180, y: 80)) as? RulerObject)
        XCTAssertEqual(restored.reading, "40 px")
    }

    func testPastedRulerOnlyPaintsAndResizesRealEndpointsInsideTheImage() throws {
        let source = AnnotationDocument(imageSize: CGSize(width: 500, height: 200))
        let clipboard = AnnotationClipboard()
        for length: CGFloat in [300, 440] {
            let (view, document) = makeCanvas(tool: .rectangle)
            document.updateImageSizePreservingObjects(size: CGSize(width: 300, height: 200))
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { view.convert(CGPoint(x: x, y: y), to: nil) }
            drag(view, from: at(255, 135), to: at(480, 178))
            source.addObject(RulerObject(
                start: CGPoint(x: 20, y: 68), end: CGPoint(x: 20 + length, y: 68),
                pixelsPerPoint: 1, unit: .pixels, imageSize: source.imageSize
            ))
            XCTAssertTrue(clipboard.copySelection(from: source))
            view.annotationClipboard = clipboard
            view.keyDown(with: keyEvent(keyCode: 9, characters: "v", modifierFlags: .command))
            let mark = try XCTUnwrap(document.selectedObject as? RulerObject)
            XCTAssertEqual(mark.end, CGPoint(x: length, y: 80))

            let area = CGRect(x: length - 5, y: 75, width: 10, height: 10)
            for dirty in [view.bounds, area] {
                let ctx = try XCTUnwrap(CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                ctx.translateBy(x: -mark.end.x, y: -mark.end.y)
                view.drawDynamicInteraction(in: dirty)
                let alpha = try XCTUnwrap(ctx.data).load(fromByteOffset: 3, as: UInt8.self)
                XCTAssertEqual(alpha > 0, length == 300)
            }

            if length == 300 {
                drag(view, from: at(300, 80), to: at(297, 80))
                XCTAssertEqual(mark.reading, "297 px")
            } else {
                drag(view, from: at(440, 80), to: at(428, 95))
                XCTAssertEqual(mark.reading, "440 px")
                let rect = try XCTUnwrap(document.objects.last as? RectangleObject)
                XCTAssertEqual(rect.rect, CGRect(x: 428, y: 80, width: 12, height: 15))
            }
        }
    }

    func testDirtyRectInvalidationIsLocalForDragAndFallsBackWithSpotlight() throws {
        let (view, document) = makeCanvas(tool: .select)
        view.sourceImage = try makeImage(width: 800, height: 600)

        let movedRect = RectangleObject(
            rect: CGRect(x: 60, y: 60, width: 80, height: 60),
            style: StrokeStyle(lineWidth: 4, filled: true)
        )
        let farEllipse = EllipseObject(
            rect: CGRect(x: 620, y: 460, width: 80, height: 60),
            style: StrokeStyle(lineWidth: 4, filled: true)
        )
        document.addObject(movedRect)
        document.addObject(farEllipse)
        document.selectObject(id: movedRect.id)
        view.resetInvalidationTracking()

        // Drag movedRect by (+20, +15) in flipped coordinates (window y = 600 - imageY).
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 510)))
        view.resetInvalidationTracking()
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 120, y: 495)))

        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertGreaterThan(view.partialInvalidationCount, 0)
        let dirtyRect = try XCTUnwrap(view.lastInvalidatedOverlayRect)
        XCTAssertTrue(dirtyRect.contains(CGRect(x: 60, y: 60, width: 80, height: 60)))
        XCTAssertTrue(dirtyRect.contains(movedRect.rect))
        XCTAssertLessThan(dirtyRect.width * dirtyRect.height, view.bounds.width * view.bounds.height * 0.25)
        XCTAssertFalse(dirtyRect.intersects(farEllipse.rect))

        // Drawing within dirtyRect culls out farEllipse while drawing movedRect.
        let bitmapRep = try XCTUnwrap(view.annotationDrawingView.bitmapImageRepForCachingDisplay(in: dirtyRect))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmapRep)
        view.drawAnnotations(in: dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertTrue(view.lastDrawnObjectIDs.contains(movedRect.id))
        XCTAssertFalse(view.lastDrawnObjectIDs.contains(farEllipse.id))

        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 120, y: 495)))

        // Adding the FIRST SpotlightObject requires full static invalidation, while
        // subsequent drags of regular objects or existing Spotlights stay local!
        let spotlight1 = SpotlightObject(rect: CGRect(x: 240, y: 180, width: 160, height: 120))
        document.addObject(spotlight1)
        XCTAssertTrue(view.hasSpotlightOverlay)
        let localMovedDirty = view.dirtyRectForImageMutation(
            previous: movedRect.rect,
            current: movedRect.rect.offsetBy(dx: 10, dy: 10)
        )
        XCTAssertNotEqual(localMovedDirty, view.bounds)
        XCTAssertTrue(localMovedDirty.contains(movedRect.rect))

        // Dragging a regular object with Spotlight active must use LOCAL invalidation (0 full-canvas invalidations).
        document.selectObject(id: movedRect.id)
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 495)))
        view.resetInvalidationTracking()
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 135, y: 485)))
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertGreaterThan(view.partialInvalidationCount, 0)
        let spotMovedDirty = try XCTUnwrap(view.lastInvalidatedOverlayRect)
        XCTAssertTrue(spotMovedDirty.contains(movedRect.rect))
        XCTAssertLessThan(spotMovedDirty.width * spotMovedDirty.height, view.bounds.width * view.bounds.height * 0.25)
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 135, y: 485)))

        // SpotlightObject must have non-null renderBounds so dragging a Spotlight hole invalidates old ∪ new locally without stale residue.
        let oldSpotlightBounds = view.renderBounds(for: spotlight1)
        XCTAssertFalse(oldSpotlightBounds.isNull)
        XCTAssertTrue(oldSpotlightBounds.contains(spotlight1.rect))
        document.selectObject(id: spotlight1.id)
        // Spotlight center (320, 240) -> flipped window y = 600 - 240 = 360.
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 320, y: 360)))
        view.resetInvalidationTracking()
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 340, y: 350)))
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertGreaterThan(view.partialInvalidationCount, 0)
        let spotlightDirty = try XCTUnwrap(view.lastInvalidatedOverlayRect)
        XCTAssertTrue(spotlightDirty.contains(oldSpotlightBounds))
        XCTAssertTrue(spotlightDirty.contains(view.renderBounds(for: spotlight1)))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 340, y: 350)))

        // Adding a SECOND Spotlight via drag stays local, deleting one of two stays local,
        // and deleting the LAST Spotlight triggers full static invalidation.
        view.currentTool = .spotlight
        view.resetInvalidationTracking()
        drag(view, from: NSPoint(x: 500, y: 450), to: NSPoint(x: 620, y: 350))
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0, "Adding a second Spotlight should invalidate locally")
        XCTAssertGreaterThan(view.partialInvalidationCount, 0)
        XCTAssertEqual(document.objects.filter { $0 is SpotlightObject }.count, 2)

        // Delete the newly selected second Spotlight -> 1 Spotlight remains -> local invalidation.
        view.resetInvalidationTracking()
        view.keyDown(with: keyEvent(keyCode: 51, characters: "", modifierFlags: []))
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0, "Deleting one of multiple Spotlights should invalidate locally")
        XCTAssertGreaterThan(view.partialInvalidationCount, 0)
        XCTAssertEqual(document.objects.filter { $0 is SpotlightObject }.count, 1)

        // Delete the LAST remaining Spotlight -> 0 Spotlights remain -> full static invalidation.
        document.selectObject(id: spotlight1.id)
        view.resetInvalidationTracking()
        view.keyDown(with: keyEvent(keyCode: 51, characters: "", modifierFlags: []))
        XCTAssertGreaterThan(view.fullCanvasInvalidationCount, 0, "Deleting the last Spotlight must invalidate full static canvas")
    }

    func testSpotlightLocalRedrawMatchesFullCanvasPixelForPixel() throws {
        let frame = NSRect(x: 0, y: 0, width: 300, height: 220)
        let source = try makeTwoToneImage(width: 300, height: 220)
        let document = AnnotationDocument(imageSize: frame.size)

        // Two overlapping Spotlights + a regular annotation crossing the hole edge.
        document.addObject(SpotlightObject(rect: CGRect(x: 40, y: 30, width: 100, height: 90)))
        document.addObject(SpotlightObject(rect: CGRect(x: 95, y: 65, width: 100, height: 90)))
        let rect = RectangleObject(
            rect: CGRect(x: 20, y: 50, width: 140, height: 40),
            style: StrokeStyle(color: .green, lineWidth: 4, filled: false)
        )
        document.addObject(rect)
        document.clearSelection()

        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = source

        func renderOverlay(dirtyRects: [CGRect]) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: Int(frame.width * frame.height) * 4)
            let ctx = try XCTUnwrap(CGContext(
                data: &pixels,
                width: Int(frame.width),
                height: Int(frame.height),
                bitsPerComponent: 8,
                bytesPerRow: Int(frame.width) * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.translateBy(x: 0, y: frame.height)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            for dirty in dirtyRects {
                view.drawAnnotations(in: dirty)
            }
            NSGraphicsContext.restoreGraphicsState()
            return pixels
        }

        let fullPixels = try renderOverlay(dirtyRects: [frame])
        let tiledPixels = try renderOverlay(dirtyRects: [
            CGRect(x: 0, y: 0, width: 150, height: 110),
            CGRect(x: 150, y: 0, width: 150, height: 110),
            CGRect(x: 0, y: 110, width: 150, height: 110),
            CGRect(x: 150, y: 110, width: 150, height: 110),
        ])

        var maxDiff = 0
        for i in 0..<fullPixels.count {
            maxDiff = max(maxDiff, abs(Int(fullPixels[i]) - Int(tiledPixels[i])))
        }
        XCTAssertLessThanOrEqual(maxDiff, 1, "Tiled Spotlight + annotation redraw diverged from full redraw by \(maxDiff)")
    }

    func testGeometrySyncGuardsAndBatchesRedundantInvalidations() throws {
        let (view, _) = makeCanvas(tool: .select)
        let image1 = try makeImage(width: 400, height: 300)
        let image2 = try makeImage(width: 400, height: 300)

        view.syncGeometry(sourceImage: image1, zoomScale: 1.0, canvasOrigin: .zero)
        view.resetInvalidationTracking()

        // Repeating identical geometry values must produce zero invalidations.
        let unchanged = view.syncGeometry(sourceImage: image1, zoomScale: 1.0, canvasOrigin: .zero)
        XCTAssertFalse(unchanged)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(view.dynamicInvalidationCount, 0)

        // Direct property setters with identical values must also no-op.
        view.sourceImage = image1
        view.zoomScale = 1.0
        view.canvasOrigin = .zero
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(view.dynamicInvalidationCount, 0)

        // Batched sync changing all three geometry properties must invalidate full canvas only once.
        let changed = view.syncGeometry(sourceImage: image2, zoomScale: 2.0, canvasOrigin: CGPoint(x: -10, y: -12))
        XCTAssertTrue(changed)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 1)
        XCTAssertEqual(view.dynamicInvalidationCount, 1)

        // A new crop can preserve the current origin with a single invalidation.
        view.resetInvalidationTracking()
        view.syncGeometry(sourceImage: image1, zoomScale: 1.5, canvasOrigin: view.canvasOrigin)
        XCTAssertEqual(view.canvasOrigin, CGPoint(x: -10, y: -12))
        XCTAssertEqual(view.zoomScale, 1.5)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 1)
        XCTAssertEqual(view.dynamicInvalidationCount, 1)
    }

    func testCoalescedSameFrameLocalInvalidationsEliminateThickToThinGhostAndFallbackOnSkippedToken() throws {
        let image = try makeImage(width: 600, height: 400)
        let document = AnnotationDocument(imageSize: CGSize(width: 600, height: 400))
        let rect = RectangleObject(
            rect: CGRect(x: 120, y: 120, width: 100, height: 80),
            style: StrokeStyle(color: .red, lineWidth: 28)
        )
        document.addObject(rect)
        document.selectObject(id: rect.id)

        let model = CanvasBridgeTestModel(document: document, sourceImage: image)
        let hostingView = NSHostingView(rootView: CanvasBridgeTestHostView(model: model))
        hostingView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        hostingView.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let canvas = try XCTUnwrap(hostingView.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.resetInvalidationTracking()

        // 1. Simulate multiple same-frame `.onChange` style mutations (thick red -> thin blue + fill)
        // before `updateNSView` runs. Mailbox must union old thick bounds with subsequent small bounds.
        let thickStaticBounds = AnnotationCanvasNSView.renderBounds(for: rect)
        let thickDynamicBounds = AnnotationCanvasNSView.interactiveBounds(for: rect, isSelected: true, zoomScale: 1.0)
        rect.style = StrokeStyle(color: .blue, lineWidth: 2, filled: true)
        let thinStaticBounds = AnnotationCanvasNSView.renderBounds(for: rect)
        let thinDynamicBounds = AnnotationCanvasNSView.interactiveBounds(for: rect, isSelected: true, zoomScale: 1.0)

        _ = model.invalidationMailbox.enqueue(
            staticPrevious: thickStaticBounds,
            staticCurrent: thinStaticBounds,
            dynamicPrevious: thickDynamicBounds,
            dynamicCurrent: thinDynamicBounds
        )
        let merged = model.invalidationMailbox.enqueue(
            staticPrevious: thinStaticBounds,
            staticCurrent: thinStaticBounds,
            dynamicPrevious: thinDynamicBounds,
            dynamicCurrent: thinDynamicBounds
        )
        XCTAssertEqual(merged.firstToken, 1)
        XCTAssertEqual(merged.token, 2)
        XCTAssertTrue(try XCTUnwrap(merged.staticPrevious).contains(thickStaticBounds))

        model.currentStyle = rect.style
        model.localInvalidation = merged
        XCTAssertTrue(waitUntil(window: window) { canvas.partialInvalidationCount > 0 })
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0, "Coalesced same-frame edits must stay local")
        let dirtyStatic = try XCTUnwrap(canvas.lastInvalidatedOverlayRect)
        XCTAssertTrue(
            dirtyStatic.contains(thickStaticBounds),
            "Dirty rect \(dirtyStatic) must cover the full previous thick stroke \(thickStaticBounds)"
        )

        // 2. Once consumed by updateNSView, the next invalidation starts a fresh batch without retaining old rects.
        canvas.resetInvalidationTracking()
        let farRect = CGRect(x: 450, y: 280, width: 40, height: 30)
        let fresh = model.invalidationMailbox.enqueue(staticPrevious: farRect, staticCurrent: farRect)
        XCTAssertEqual(fresh.firstToken, 3)
        XCTAssertEqual(fresh.token, 3)
        XCTAssertEqual(fresh.staticPrevious, farRect)
        model.localInvalidation = fresh
        XCTAssertTrue(waitUntil(window: window) { canvas.partialInvalidationCount > 0 })
        let freshDirty = try XCTUnwrap(canvas.lastInvalidatedOverlayRect)
        XCTAssertTrue(freshDirty.contains(farRect))
        XCTAssertFalse(freshDirty.intersects(thickStaticBounds))

        // 3. If a caller bypasses the mailbox and skips a token (`firstToken > previousToken + 1`),
        // updateNSView must fall back to a full-canvas redraw rather than leaving ghost pixels.
        canvas.resetInvalidationTracking()
        model.localInvalidation = AnnotationLocalInvalidation(
            token: 10,
            firstToken: 10,
            staticPrevious: farRect,
            staticCurrent: farRect
        )
        XCTAssertTrue(waitUntil(window: window) { canvas.fullCanvasInvalidationCount > 0 })
        XCTAssertGreaterThan(canvas.fullCanvasInvalidationCount, 0)
    }

    func testCounterDeselectionLocalInvalidationClearsDeleteButtonAndHandlesCompletely() throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let document = AnnotationDocument(imageSize: frame.size)
        let counter = CounterObject(
            center: CGPoint(x: 160, y: 140),
            tip: nil,
            number: 1,
            radius: 20,
            style: StrokeStyle(color: .red, lineWidth: 20)
        )
        document.addObject(counter)
        document.selectObject(id: counter.id)

        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = try makeImage(width: 400, height: 300)

        let width = Int(frame.width)
        let height = Int(frame.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: frame.height)
        ctx.scaleBy(x: 1, y: -1)

        func paintDynamic(in dirtyRect: CGRect, clearingFirst: Bool) {
            ctx.saveGState()
            ctx.clip(to: dirtyRect)
            if clearingFirst {
                ctx.clear(dirtyRect)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            view.drawDynamicInteraction(in: dirtyRect)
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        }

        // Render selected counter chrome onto dynamic buffer and verify the delete button
        // extends past bounds.maxX + 30pt (at x = 180 + 6 + 5 + 22 = 213).
        paintDynamic(in: frame, clearingFirst: true)
        let deleteButtonRightEdgePixel = pixelRGBA(in: pixels, width: width, x: 211, y: 114)
        XCTAssertGreaterThan(deleteButtonRightEdgePixel.a, 0, "Counter delete button should draw beyond +30pt from counter bounds")

        // Emit local invalidation using interactiveBounds (matching AnnotationEditorView.clearSelectionLocally).
        let previousDynamic = AnnotationCanvasNSView.interactiveBounds(
            for: counter,
            isSelected: true,
            zoomScale: 1.0
        )
        document.clearSelection()
        view.resetInvalidationTracking()
        view.applyLocalInvalidation(AnnotationLocalInvalidation(
            token: 1,
            dynamicPrevious: previousDynamic
        ))

        let dirtyDynamic = try XCTUnwrap(view.lastInvalidatedDynamicRect)
        XCTAssertGreaterThanOrEqual(dirtyDynamic.maxX, 213, "Dynamic dirty rect must cover the full 33pt delete button")

        // Repaint ONLY the locally invalidated dynamic rect and assert zero residual alpha pixels anywhere.
        paintDynamic(in: dirtyDynamic, clearingFirst: true)
        var nonZeroAlphaCount = 0
        for i in stride(from: 3, to: pixels.count, by: 4) where pixels[i] != 0 {
            nonZeroAlphaCount += 1
        }
        XCTAssertEqual(nonZeroAlphaCount, 0, "Counter deselection must leave zero ghost pixels in dynamic layer")
    }

    func testCrossToolPresetApplicationClearsDynamicSelectionLayerWithoutGhosts() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        let previousColor = UserDefaults.standard.object(forKey: "annotationLastColor")
        let previousFilled = UserDefaults.standard.object(forKey: "annotationFilled")
        let previousWidth = UserDefaults.standard.object(forKey: "annotationShapeWidth")
        UserDefaults.standard.set(AnnotationTool.counter.rawValue, forKey: "annotationLastTool")
        defer {
            UserDefaults.standard.set(previousTool, forKey: "annotationLastTool")
            UserDefaults.standard.set(previousColor, forKey: "annotationLastColor")
            UserDefaults.standard.set(previousFilled, forKey: "annotationFilled")
            UserDefaults.standard.set(previousWidth, forKey: "annotationShapeWidth")
        }

        let image = try makeImage(width: 500, height: 350)
        let document = AnnotationDocument(imageSize: CGSize(width: 500, height: 350))
        var applyPresetHandler: ((AnnotationStylePreset) -> Void)?

        let editorView = AnnotationEditorView(
            sourceImage: image,
            document: document,
            autoRedactor: AutoRedactor(screen: { nil }),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            captureDate: Date(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            initialZoomScale: 1.0,
            onSave: { _, _ in },
            onSaveAs: { _, _ in },
            onCopy: { _ in },
            onPin: { _ in },
            onDragStarted: {},
            onDragEnded: {},
            onCancel: {},
            onRegisterPresetApplier: { applyPresetHandler = $0 }
        )
        let hostingView = NSHostingView(rootView: editorView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 820, height: 520)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            pumpRunLoop()
        }

        XCTAssertTrue(waitUntil(window: window) {
            applyPresetHandler != nil
                && window.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil
        })
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let applyPreset = try XCTUnwrap(applyPresetHandler)

        // 1. Cross-tool preset while CounterObject is selected: applyPreset must call clearSelectionLocally()
        // so the dynamic layer invalidates the full CounterObject chrome (including the 33pt delete button).
        let counter = CounterObject(
            center: CGPoint(x: 180, y: 140),
            tip: nil,
            number: 1,
            radius: 20,
            style: StrokeStyle(color: .red, lineWidth: 20)
        )
        document.addObject(counter)
        document.selectObject(id: counter.id)
        canvas.invalidateFullCanvas()
        flushLayerDisplay(canvas)

        let expectedCounterInteractive = canvas.interactiveBounds(for: counter, isSelected: true)
        let arrowPreset = AnnotationStylePreset(
            tool: AnnotationTool.arrow.rawValue,
            color: .blue,
            lineWidth: 4,
            filled: false,
            pattern: .solid,
            arrowHead: .standard,
            textFill: false,
            textOutline: false,
            textStroke: true
        )

        canvas.resetInvalidationTracking()
        applyPreset(arrowPreset)
        XCTAssertTrue(waitUntil(window: window) {
            canvas.currentTool == .arrow && document.selectedObjectID == nil && canvas.dynamicInvalidationCount > 0
        })
        let dynamicDirty = try XCTUnwrap(canvas.lastInvalidatedDynamicRect)
        let expectedViewMaxX = expectedCounterInteractive.maxX * canvas.zoomScale
        XCTAssertGreaterThanOrEqual(
            dynamicDirty.maxX,
            expectedViewMaxX - 1,
            "Cross-tool applyPreset must clear CounterObject's full 33pt delete button"
        )

        // 2. Same-tool multi-attribute preset (thick red arrow -> thin green dashed arrow):
        // multiple `.onChange` callbacks in one frame must coalesce so the thick stroke's old bounds are not lost.
        let thickArrow = ArrowObject(
            start: CGPoint(x: 80, y: 80),
            end: CGPoint(x: 240, y: 160),
            style: StrokeStyle(color: .red, lineWidth: 26, pattern: .solid, arrowHead: .filled)
        )
        document.addObject(thickArrow)
        document.selectObject(id: thickArrow.id)
        let thickBounds = AnnotationCanvasNSView.renderBounds(for: thickArrow)
        canvas.invalidateFullCanvas()
        flushLayerDisplay(canvas)

        let thinGreenPreset = AnnotationStylePreset(
            tool: AnnotationTool.arrow.rawValue,
            color: .green,
            lineWidth: 2,
            filled: true,
            pattern: .dashed,
            arrowHead: .standard,
            textFill: false,
            textOutline: false,
            textStroke: true
        )
        canvas.resetInvalidationTracking()
        applyPreset(thinGreenPreset)
        XCTAssertTrue(waitUntil(window: window) {
            thickArrow.style.color == .green
                && thickArrow.style.lineWidth == 2
                && canvas.partialInvalidationCount > 0
        })
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
        let staticDirty = try XCTUnwrap(canvas.lastInvalidatedOverlayRect)
        let expectedThickViewRect = CGRect(
            x: thickBounds.origin.x * canvas.zoomScale,
            y: thickBounds.origin.y * canvas.zoomScale,
            width: thickBounds.width * canvas.zoomScale,
            height: thickBounds.height * canvas.zoomScale
        ).intersection(canvas.bounds)
        XCTAssertTrue(
            staticDirty.insetBy(dx: -1, dy: -1).contains(expectedThickViewRect),
            "Same-frame multi-attribute preset must retain thick-stroke old dirty bounds"
        )
    }

    func testCanvasViewUpdateNSViewSkipsTextRegionsRedrawAndUsesLocalInvalidationForStyles() throws {
        let image = try makeImage(width: 600, height: 400)
        let document = AnnotationDocument(imageSize: CGSize(width: 600, height: 400))
        let rect = RectangleObject(
            rect: CGRect(x: 50, y: 50, width: 80, height: 60),
            style: StrokeStyle(color: .red, lineWidth: 3)
        )
        document.addObject(rect)

        let model = CanvasBridgeTestModel(document: document, sourceImage: image)
        let hostingView = NSHostingView(rootView: CanvasBridgeTestHostView(model: model))
        hostingView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        hostingView.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let canvas = try XCTUnwrap(hostingView.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.resetInvalidationTracking()

        // 1. Updating OCR textRegions must update canvas.textRegions with ZERO repaints.
        let regions = [CGRect(x: 20, y: 20, width: 120, height: 18)]
        model.textRegions = regions
        XCTAssertTrue(waitUntil(window: window) { canvas.textRegions == regions })
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(canvas.partialInvalidationCount, 0)
        XCTAssertEqual(canvas.dynamicInvalidationCount, 0)

        // 2. Targeted style change emits localInvalidation without full-canvas redraw.
        let oldBounds = AnnotationCanvasNSView.renderBounds(for: rect)
        rect.style = StrokeStyle(color: .blue, lineWidth: 10)
        let newBounds = AnnotationCanvasNSView.renderBounds(for: rect)
        model.currentStyle = rect.style
        model.localInvalidation = AnnotationLocalInvalidation(
            token: 1,
            staticPrevious: oldBounds,
            staticCurrent: newBounds,
            dynamicPrevious: rect.bounds,
            dynamicCurrent: rect.bounds
        )
        XCTAssertTrue(waitUntil(window: window) { canvas.partialInvalidationCount > 0 })
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
        let dirty = try XCTUnwrap(canvas.lastInvalidatedOverlayRect)
        XCTAssertTrue(dirty.contains(rect.rect))
        XCTAssertLessThan(dirty.width * dirty.height, canvas.bounds.width * canvas.bounds.height * 0.25)

        // 3. Re-evaluating SwiftUI view body with unchanged refreshTrigger/localInvalidation causes ZERO invalidations.
        canvas.resetInvalidationTracking()
        model.unrelatedTick += 1
        pumpRunLoop()
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(canvas.partialInvalidationCount, 0)
        XCTAssertEqual(canvas.dynamicInvalidationCount, 0)
    }

    func testInlineTextTypingInvalidatesLocallyInsteadOfFullCanvas() throws {
        let (view, _) = makeCanvas(tool: .text)
        view.sourceImage = try makeImage(width: 800, height: 600)

        click(view, at: NSPoint(x: 100, y: 480))
        XCTAssertTrue(view.isEditingText)
        let textView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        view.resetInvalidationTracking()

        textView.insertText("Hello local dirty rect", replacementRange: NSRange(location: 0, length: 0))

        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        if let dirtyRect = view.lastInvalidatedOverlayRect {
            XCTAssertLessThan(dirtyRect.width * dirtyRect.height, view.bounds.width * view.bounds.height * 0.5)
        }
    }

    func testMouseMovedDeduplicatesRepeatedCursorUpdates() throws {
        let (view, document) = makeCanvas(tool: .rectangle)
        let rect = RectangleObject(
            rect: CGRect(x: 100, y: 100, width: 120, height: 80),
            style: StrokeStyle(filled: true)
        )
        document.addObject(rect)
        document.clearSelection()
        view.resetCursorTracking()

        // Multiple moves inside canvas in drawing tool should set crosshair only once.
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 20, y: 580)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 30, y: 570)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 40, y: 560)))
        XCTAssertEqual(view.cursorSetCount, 1)

        // Moving outside bounds switches to arrow once; repeated moves outside stay deduplicated.
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: -10, y: 700)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: -20, y: 710)))
        XCTAssertEqual(view.cursorSetCount, 2)

        // Switching to select mode over an object switches to openHand once.
        view.currentTool = .select
        // rect is at image (100..220, 100..180) -> flipped window y = 600 - imageY = 420..500.
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 140, y: 460)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 150, y: 455)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 160, y: 450)))
        XCTAssertEqual(view.cursorSetCount, 3)

        // Moving off the object switches to arrow once.
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 20, y: 580)))
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 25, y: 575)))
        XCTAssertEqual(view.cursorSetCount, 4)
    }

    func testDynamicInteractionLayerIsolatesCreationPreviewFreehandAndTextFromStaticLayerWithSpotlight() throws {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let document = AnnotationDocument(imageSize: frame.size)
        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = try makeTwoToneImage(width: 800, height: 600)

        document.addObject(RectangleObject(
            rect: CGRect(x: 80, y: 80, width: 160, height: 120),
            style: StrokeStyle(color: .red, lineWidth: 4, filled: true)
        ))
        document.addObject(EllipseObject(
            rect: CGRect(x: 360, y: 240, width: 180, height: 120),
            style: StrokeStyle(color: .blue, lineWidth: 4, filled: true)
        ))
        document.addObject(SpotlightObject(rect: CGRect(x: 200, y: 140, width: 220, height: 180)))
        document.clearSelection()

        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = view
        hostWindow.orderBack(nil)
        defer { hostWindow.orderOut(nil) }
        flushLayerDisplay(view)

        // Verify subview z-order: backdrop < static overlay < dynamic interaction layer.
        let backdropIdx = try XCTUnwrap(view.subviews.firstIndex(where: { $0 === view.backdropLayerView }))
        let staticIdx = try XCTUnwrap(view.subviews.firstIndex(where: { $0 === view.annotationDrawingView }))
        let dynamicIdx = try XCTUnwrap(view.subviews.firstIndex(where: { $0 === view.dynamicOverlayView }))
        XCTAssertLessThan(backdropIdx, staticIdx)
        XCTAssertLessThan(staticIdx, dynamicIdx)

        // 1. Creation preview drag across static objects + SpotlightObject must NOT draw static layer.
        view.currentTool = .rectangle
        view.resetInvalidationTracking()
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 500)))
        flushLayerDisplay(view)
        for step in 1...4 {
            view.mouseDragged(with: mouseEvent(
                .leftMouseDragged,
                at: NSPoint(x: 100 + CGFloat(step * 40), y: 500 - CGFloat(step * 30))
            ))
            flushLayerDisplay(view)
        }
        XCTAssertEqual(view.staticLayerDrawCount, 0, "Creation preview must not redraw static annotation layer")
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(view.partialInvalidationCount, 0)
        XCTAssertGreaterThan(view.dynamicInvalidationCount, 0)
        XCTAssertGreaterThan(view.dynamicLayerDrawCount, 0)

        // Releasing commits the new rectangle to the static layer.
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 260, y: 380)))
        flushLayerDisplay(view)
        XCTAssertGreaterThan(view.staticLayerDrawCount, 0)

        // 2. Live freehand drawing across static objects + SpotlightObject must NOT draw static layer.
        view.currentTool = .freehand
        view.resetInvalidationTracking()
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 420)))
        flushLayerDisplay(view)
        for step in 1...5 {
            view.mouseDragged(with: mouseEvent(
                .leftMouseDragged,
                at: NSPoint(x: 120 + CGFloat(step * 25), y: 420 - CGFloat(step * 18))
            ))
            flushLayerDisplay(view)
        }
        XCTAssertEqual(view.staticLayerDrawCount, 0, "Live freehand drawing must not redraw static annotation layer")
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(view.partialInvalidationCount, 0)
        XCTAssertGreaterThan(view.dynamicInvalidationCount, 0)
        XCTAssertGreaterThan(view.dynamicLayerDrawCount, 0)

        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 245, y: 330)))
        flushLayerDisplay(view)
        XCTAssertGreaterThan(view.staticLayerDrawCount, 0)

        // 3. Inline text editor sits above dynamicOverlayView and typing only refreshes dynamic layer.
        view.currentTool = .text
        click(view, at: NSPoint(x: 140, y: 460))
        XCTAssertTrue(view.isEditingText)
        let editor = try XCTUnwrap(view.firstSubview(of: AnnotationTextEditor.self))
        let editorIdx = try XCTUnwrap(view.subviews.firstIndex(where: { $0 === editor }))
        XCTAssertGreaterThan(editorIdx, dynamicIdx, "AnnotationTextEditor must stay above dynamicInteractionView")

        flushLayerDisplay(view)
        view.resetInvalidationTracking()
        let textView = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        textView.insertText("Dynamic text layer", replacementRange: NSRange(location: 0, length: 0))
        flushLayerDisplay(view)
        XCTAssertEqual(view.staticLayerDrawCount, 0)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        XCTAssertGreaterThan(view.dynamicLayerDrawCount, 0)
        view.commitTextEditingIfNeeded()

        // 4. Zoom and negative canvasOrigin keep dynamicOverlayView aligned with bounds.
        view.setFrameSize(NSSize(width: 1700, height: 1280))
        view.zoomScale = 2.0
        view.canvasOrigin = CGPoint(x: -25, y: -20)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.dynamicOverlayView.frame, view.bounds)
        XCTAssertEqual(view.dynamicOverlayView.bounds.origin, view.bounds.origin)
        XCTAssertEqual(view.annotationDrawingView.frame, view.bounds)
        XCTAssertEqual(view.annotationDrawingView.bounds.origin, view.bounds.origin)
    }

    func testDraggingBlurRedactionUsesInteractivePreblurredCacheAndSettlesOnRelease() throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let source = try makeTwoToneImage(width: 400, height: 300)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }

        let document = AnnotationDocument(imageSize: frame.size)
        let blur = PixelateObject(
            rect: CGRect(x: 60, y: 100, width: 100, height: 80),
            blockSize: 12,
            mode: .blur
        )
        document.addObject(blur)
        document.selectObject(id: blur.id)

        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = source
        view.currentTool = .select

        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = view
        hostWindow.orderBack(nil)
        defer { hostWindow.orderOut(nil) }
        flushLayerDisplay(view)

        let initialCount = blur.blurFilterInvocationCount
        XCTAssertGreaterThanOrEqual(initialCount, 1)

        // Start drag inside blur rect (image center (110, 140) -> flipped window y = 300 - 140 = 160).
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 110, y: 160)))
        for step in 1...6 {
            view.mouseDragged(with: mouseEvent(
                .leftMouseDragged,
                at: NSPoint(x: 110 + CGFloat(step * 10), y: 160 - CGFloat(step * 5))
            ))
            flushLayerDisplay(view)
        }

        // Async prewarm on mouseDown may finish before the first drag frame (0 main-thread builds)
        // or the first frame builds the shared backdrop once (at most 1 build) across all 6 drag steps.
        let countAfterDrag = blur.blurFilterInvocationCount
        XCTAssertLessThanOrEqual(countAfterDrag, initialCount + 1)

        // Release settles exact cropped blur once for the final rect.
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 170, y: 130)))
        flushLayerDisplay(view)
        XCTAssertEqual(blur.blurFilterInvocationCount, countAfterDrag + 1)
        XCTAssertEqual(blur.cachedCropRect, CGRect(x: 120, y: 130, width: 100, height: 80))
    }

    // MARK: - Loupe

    func testDraggingTheLoupeToolSetsItsRadiusFromTheCenter() throws {
        let (view, document) = makeCanvas(tool: .loupe)
        view.loupeMagnification = 3
        drag(view, from: NSPoint(x: 200, y: 400), to: NSPoint(x: 260, y: 320))

        let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
        XCTAssertEqual(loupe.center, CGPoint(x: 200, y: 200))
        XCTAssertEqual(loupe.radius, 100, accuracy: 0.001)
        XCTAssertEqual(loupe.magnification, 3)
        XCTAssertEqual(document.selectedObjectID, loupe.id)
    }

    func testClickingWithTheLoupeToolMakesAComfortableSize() throws {
        let (view, document) = makeCanvas(tool: .loupe)
        view.zoomScale = 0.5
        click(view, at: NSPoint(x: 200, y: 400))

        let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
        XCTAssertEqual(loupe.center, CGPoint(x: 400, y: 400))
        XCTAssertEqual(loupe.radius, 120, "60 pt on screen")
    }

    func testLoupeMovesResizesCopiesAndUndoes() throws {
        let (view, document) = makeCanvas(tool: .select)
        view.annotationClipboard = AnnotationClipboard()
        document.addObject(LoupeObject(center: CGPoint(x: 300, y: 300), radius: 80))

        drag(view, from: NSPoint(x: 300, y: 300), to: NSPoint(x: 340, y: 320))
        XCTAssertEqual((document.selectedObject as? LoupeObject)?.center, CGPoint(x: 340, y: 280))

        // Each handle sits on the round border: radius, half the ring, then 6 pt.
        let offset = (80 + 1.5 + 6) / 2.0.squareRoot()
        for (x, y) in [(-1.0, -1.0), (1, -1), (-1, 1), (1, 1)] {
            let loupe = try XCTUnwrap(document.objects.first as? LoupeObject)
            document.selectObject(id: loupe.id)
            let handle = NSPoint(x: 340 + x * offset, y: 600 - (280 + y * offset))
            drag(view, from: handle, to: NSPoint(x: handle.x + x * 20, y: handle.y - y * 20))
            XCTAssertEqual(loupe.radius, 80 + 20 * 2.0.squareRoot(), accuracy: 0.001)
            XCTAssertEqual(loupe.center, CGPoint(x: 340, y: 280))
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
            XCTAssertEqual((document.objects.first as? LoupeObject)?.radius, 80)
        }

        document.selectObject(id: document.objects.first?.id)
        view.keyDown(with: keyEvent(keyCode: 8, characters: "c", modifierFlags: .command))
        view.keyDown(with: keyEvent(keyCode: 9, characters: "v", modifierFlags: .command))
        XCTAssertEqual(document.objects.compactMap { ($0 as? LoupeObject)?.radius }, [80, 80])
        view.keyDown(with: keyEvent(keyCode: 51, characters: "\u{7F}", modifierFlags: []))
        XCTAssertEqual(document.objects.count, 1)
        view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
        XCTAssertEqual(document.objects.count, 2)
        view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: [.command, .shift]))
        XCTAssertEqual(document.objects.count, 1)
    }

    /// Checks what is on screen, during the drag and after it, not the export.
    func testLiveLoupeEnlargesContentButNotRedactedContent() throws {
        let secret = CGRect(x: 180, y: 180, width: 40, height: 40)
        for mode in [nil] + RedactionMode.allCases.map(Optional.some) {
            let (view, document) = makeCanvas(tool: .loupe)
            view.sourceImage = try makeImage(width: 800, height: 600, red: secret)
            if let mode {
                let redaction = PixelateObject(rect: secret, blockSize: 12, mode: mode)
                redaction.style = StrokeStyle(color: .black)
                document.addObject(redaction)
                document.clearSelection()
            }
            func isEnlarged() throws -> Bool {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
                // Outside the original, where only the enlarged copy can be red.
                let color = try XCTUnwrap(bitmap.colorAt(x: Int(170 * scale), y: Int(200 * scale))?.usingColorSpace(.deviceRGB))
                return color.redComponent > 0.6 && color.greenComponent < 0.5
            }
            // A uniform secret keeps its color when pixelated or blurred; only solid hides it.
            let expected = mode != .solid
            XCTAssertFalse(try isEnlarged())
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 200, y: 400)))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 280, y: 400)))
            XCTAssertEqual(try isEnlarged(), expected, "\(String(describing: mode)) while dragging")
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 280, y: 400)))
            XCTAssertEqual(try isEnlarged(), expected, "\(String(describing: mode))")
        }
    }

    func testEditorMagnificationControlUpdatesTheSelectedLoupe() throws {
        let keys = ["annotationLastTool", AnnotationToolbarLoupeMagnificationControl.storageKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        UserDefaults.standard.set(AnnotationTool.arrow.rawValue, forKey: keys[0])
        UserDefaults.standard.removeObject(forKey: keys[1])

        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        NSApp.sendEvent(keyEvent(keyCode: 46, characters: "m", modifierFlags: [], windowNumber: window.windowNumber))
        pumpRunLoop(until: { canvas.currentTool == .loupe })
        XCTAssertEqual(canvas.currentTool, .loupe)

        click(canvas, at: canvas.convert(NSPoint(x: 150, y: 100), to: nil), windowNumber: window.windowNumber)
        pumpRunLoop()
        let loupe = try XCTUnwrap(window.document.selectedObject as? LoupeObject)
        XCTAssertEqual(loupe.magnification, 2)
        for (index, magnification) in LoupeObject.magnifications.enumerated() {
            try clickMagnification(index, in: window)
            XCTAssertEqual(loupe.magnification, magnification)
            XCTAssertEqual(canvas.loupeMagnification, magnification)
            XCTAssertEqual(UserDefaults.standard.double(forKey: keys[1]), Double(magnification))
        }

        // Picked again with the Select tool; a choice equal to the stored one must still apply.
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: keys[0])
        pumpRunLoop(until: { canvas.currentTool == .select })
        loupe.magnification = 3
        window.document.selectObject(id: loupe.id)
        pumpRunLoop()
        try clickMagnification(3, in: window)
        XCTAssertEqual(loupe.magnification, 4)
    }

    // MARK: - Option-drag

    func testOptionCopyUsesTheReleasePointAndTheZoomAtPress() {
        let cases: [(drag: CGFloat?, release: CGFloat, zoom: CGFloat)] = [
            (153, 153, 1), (153, 154, 1), (160, 190, 1), (160, 190, 2), (nil, 154, 1),
        ]
        for sample in cases {
            let (canvas, document) = makeCanvas(tool: .select)
            canvas.zoomScale = sample.zoom
            let origin = CGPoint(x: 150 / sample.zoom, y: 200 / sample.zoom)
            document.addObject(CounterObject(center: origin, number: 1))
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
            if let x = sample.drag {
                canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: x, y: 400)))
            }
            canvas.zoomScale = 4
            canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: sample.release, y: 400)))

            let centers = { document.objects.compactMap { ($0 as? CounterObject)?.center } }
            if sample.release == 153 {
                XCTAssertEqual(centers(), [origin])
                document.undo()
                XCTAssertTrue(document.objects.isEmpty)
            } else {
                let final = CGPoint(x: sample.release / sample.zoom, y: origin.y)
                XCTAssertEqual(centers(), [origin, final], "\(sample)")
                XCTAssertEqual(document.selectedObjectID, document.objects.last?.id)
                document.undo()
                XCTAssertEqual(centers(), [origin])
                document.redo()
                XCTAssertEqual(centers(), [origin, final])
            }
        }
    }

    func testOptionCopyRestoresTheCopyCursorAndSettlesDirectlyOnTheHoverCursor() {
        let (canvas, document) = makeCanvas(tool: .select)
        document.addObject(CounterObject(center: CGPoint(x: 150, y: 200), number: 1))
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
        let end = NSPoint(x: 190, y: 400)
        NSCursor.arrow.set()
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        XCTAssertTrue(NSCursor.current === NSCursor.dragCopy)
        canvas.resetCursorTracking()
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
        XCTAssertTrue(NSCursor.current === NSCursor.openHand)
        XCTAssertEqual(canvas.cursorSetCount, 1)
    }

    func testShrinkingReopenedTextAboveViewportTrimsExportedFill() throws {
        let viewport = CGRect(x: 0, y: 0, width: 800, height: 480)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: viewport)
        window.contentView?.addSubview(scroll)
        let canvas = AnnotationCanvasNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 3200))
        let document = AnnotationDocument(imageSize: canvas.bounds.size)
        let image = try makeImage(width: 800, height: 3200)
        canvas.document = document
        canvas.sourceImage = image
        scroll.documentView = canvas
        canvas.currentTool = .text
        canvas.currentTextFontSize = 96
        canvas.currentTextFillColor = .blue
        let origin = CGPoint(x: 660, y: 12)
        click(canvas, at: canvas.convert(origin, to: nil), windowNumber: window.windowNumber)
        let input = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        input.insertText("A\nB\nHello world\nHi", replacementRange: NSRange(location: 0, length: 0))
        canvas.commitTextEditingIfNeeded()
        let originalSize = try XCTUnwrap((document.objects.first as? TextObject)?.boxSize)

        canvas.currentTool = .select
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 160))
        scroll.reflectScrolledClipView(scroll.contentView)
        let point = canvas.convert(CGPoint(x: 690, y: 220), to: nil)
        click(canvas, at: point, clickCount: 2, windowNumber: window.windowNumber)
        let editor = try XCTUnwrap(canvas.firstSubview(of: AnnotationTextEditor.self))
        let text = try XCTUnwrap(editor.documentView as? NSTextView)
        window.contentView?.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: text.bounds))
        text.cacheDisplay(in: text.bounds, to: bitmap)
        XCTAssertGreaterThan(text.visibleRect.minY, 0)
        canvas.currentTextFontSize = 48
        let storage = try XCTUnwrap(text.textStorage)
        let measured = storage.boundingRect(
            with: CGSize(width: 120, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let expected = CGSize(width: 128, height: ceil(measured.height) + 8)
        XCTAssertEqual(editor.boxSize, expected)
        canvas.commitTextEditingIfNeeded()
        let label = try XCTUnwrap(document.objects.first as? TextObject)
        XCTAssertEqual(label.boxSize, expected)
        try assertExportedFill(of: label, on: image, endsAt: origin.y + expected.height)
        document.undo()
        XCTAssertEqual((document.objects.first as? TextObject)?.boxSize, originalSize)
        document.redo()
        XCTAssertEqual((document.objects.first as? TextObject)?.boxSize, expected)
    }

    func testCommittedBoundaryParagraphPaintsOnlyItsMeasuredBackground() throws {
        let (canvas, document) = makeCanvas(tool: .text)
        let image = try makeImage(width: 800, height: 600)
        canvas.sourceImage = image
        canvas.currentTextFontSize = 22
        canvas.currentTextFillColor = .blue
        canvas.currentTextOutlineColor = .black
        click(canvas, at: NSPoint(x: 120, y: 520))
        let editor = try XCTUnwrap(canvas.firstSubview(of: AnnotationTextEditor.self))
        editor.resizeBox(to: CGRect(origin: editor.imageOrigin, size: CGSize(width: 128, height: 34)))
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        view.insertText("Address Edit\nAddress Edit", replacementRange: NSRange(location: 0, length: 0))
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        editor.fontSize = 21
        editor.fontSize = 22
        view.insertText("!", replacementRange: view.selectedRange())
        let measured = storage.boundingRect(
            with: CGSize(width: 120, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        canvas.commitTextEditingIfNeeded()
        let label = try XCTUnwrap(document.objects.first as? TextObject)
        let expected = CGSize(width: 128, height: ceil(measured.height) + 8)
        XCTAssertEqual(label.boxSize, expected)
        try assertExportedFill(of: label, on: image, endsAt: label.origin.y + expected.height)
    }

    private func assertExportedFill(
        of label: TextObject, on image: CGImage, endsAt y: CGFloat, line: UInt = #line
    ) throws {
        let rendered = try XCTUnwrap(AnnotationRenderer.render(sourceImage: image, objects: [label.copyForRendering()]))
        let data = try XCTUnwrap(ImageUtilities.pngData(from: rendered))
        let png = try XCTUnwrap(NSBitmapImageRep(data: data))
        let x = Int(label.origin.x + 8)
        XCTAssertGreaterThan(try XCTUnwrap(png.colorAt(x: x, y: Int(y) - 2)).alphaComponent, 0, line: line)
        XCTAssertEqual(try XCTUnwrap(png.colorAt(x: x, y: Int(y) + 12)).alphaComponent, 0, line: line)
    }

    func testCommittedWrappedTextExportsLastWordWithLoupeAndRedaction() throws {
        let secret = CGRect(x: 180, y: 180, width: 40, height: 40)
        let source = try makeImage(width: 800, height: 600, red: secret)
        for (fixed, scale) in [(false, CGFloat(1)), (true, 1), (true, 2)] {
            let (canvas, document) = makeCanvas(tool: .text)
            canvas.sourceImage = source
            canvas.currentTextFontSize = 22
            canvas.zoomScale = scale
            let mask = PixelateObject(rect: secret, mode: .solid)
            mask.style.color = .black
            document.addObjects([LoupeObject(center: CGPoint(x: 200, y: 200), radius: 160), mask])
            document.clearSelection()
            click(canvas, at: NSPoint(x: 660, y: 540))
            let editor = try XCTUnwrap(canvas.firstSubview(of: AnnotationTextEditor.self))
            if fixed {
                editor.resizeBox(to: CGRect(origin: editor.imageOrigin, size: CGSize(width: 128, height: 34)))
            }
            let view = try XCTUnwrap(editor.documentView as? NSTextView)
            view.insertText("Title\nAddress Edit", replacementRange: NSRange(location: 0, length: 0))
            let liveHeight = editor.boxSize.height
            canvas.commitTextEditingIfNeeded()
            let label = try XCTUnwrap(document.objects.last as? TextObject)
            XCTAssertEqual(label.text, "Title\nAddress Edit")
            XCTAssertEqual(label.boxSize?.width, 128)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(label.boxSize?.height), liveHeight)
            func render(_ text: TextObject) throws -> CGImage {
                let snapshot = (document.objects.dropLast() + [text]).map { $0.copyForRendering() }
                let output = try XCTUnwrap(AnnotationRenderer.render(sourceImage: source, objects: snapshot))
                let png = try XCTUnwrap(ImageUtilities.pngData(from: output))
                return try XCTUnwrap(NSBitmapImageRep(data: png)?.cgImage)
            }
            let actual = try render(label)
            let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: actual).colorAt(x: 170, y: 200)?.usingColorSpace(.deviceRGB))
            XCTAssertLessThan(pixel.redComponent, 0.01)
            XCTAssertLessThan(pixel.greenComponent, 0.01)
            XCTAssertLessThan(pixel.blueComponent, 0.01)
            XCTAssertEqual(pixel.alphaComponent, 1)
            let reference = try XCTUnwrap(label.copy() as? TextObject)
            reference.boxSize = CGSize(width: 128, height: 360)
            let complete = try render(reference)
            reference.text = "Title\nAddress"
            let missingWord = try render(reference)
            let bytes = try XCTUnwrap(actual.dataProvider?.data) as Data
            XCTAssertTrue(bytes == (try XCTUnwrap(complete.dataProvider?.data) as Data))
            XCTAssertFalse(bytes == (try XCTUnwrap(missingWord.dataProvider?.data) as Data))
        }
    }

    func testLoupeResizeSettlesAfterEscapeAndLockedRelease() throws {
        enum End: CaseIterable { case release, deselected, escape, lock, focusLoss }
        for end in End.allCases {
            let (canvas, document) = makeCanvas(tool: .select)
            let window = try XCTUnwrap(canvas.window)
            canvas.sourceImage = try makeTwoToneImage(width: 800, height: 600)
            let loupe = LoupeObject(center: CGPoint(x: 400, y: 300), radius: 260)
            document.addObject(loupe)
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            let release = try beginLoupeResize(loupe, on: canvas)
            let layer = try XCTUnwrap(canvas.annotationDrawingView.layer)
            func shadowAlpha() throws -> UInt8 {
                let pixels = try renderLayerPixels(layer, size: canvas.bounds.size)
                return pixelRGBA(in: pixels, width: 800, x: Int(400 + loupe.radius) + 5, y: 300).a
            }
            XCTAssertEqual(try shadowAlpha(), 0, "\(end)")
            canvas.resetInvalidationTracking()
            var changes = 0
            canvas.onDocumentChanged = { changes += 1 }
            switch end {
            case .release: break
            case .deselected: document.clearSelection()
            case .escape:
                XCTAssertFalse(canvas.handleEscapeDuringDrag())
                document.clearSelection()
            case .lock: canvas.isInteractionDisabled = true
            case .focusLoss: NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            }
            if end != .focusLoss { canvas.mouseUp(with: release) }
            flushLayerDisplay(canvas)
            XCTAssertTrue(canvas.canSwitchTool, "\(end)")
            XCTAssertEqual(canvas.lastDrawnObjectIDs, [loupe.id], "\(end)")
            XCTAssertGreaterThan(try shadowAlpha(), 0, "\(end)")
            XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
            canvas.isInteractionDisabled = false
            if end == .focusLoss { canvas.mouseUp(with: release) }
            XCTAssertEqual(changes, 1, "\(end)")
            document.undo()
            XCTAssertEqual((document.objects.first as? LoupeObject)?.radius, 260, "\(end)")
        }
    }

    func testInterruptedMaskMoveReplacesPreparedDragFileAfterSaveAsCancellation() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: "annotationLastTool")
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let image = try makeImage(width: 400, height: 300, red: frame)
        let window = try makeEditor(image: image)
        var present: (@MainActor () -> Void)?
        defer {
            present?()
            window.close()
        }
        window.savePanelPresentation = .init(schedule: { present = $0 }, chooseURL: { _ in nil })
        let original = CGRect(x: 60, y: 130, width: 40, height: 40)
        let mask = PixelateObject(rect: original, mode: .solid)
        mask.style.color = .black
        let lens = LoupeObject(center: CGPoint(x: 200, y: 150), radius: 76)
        window.document.addObjects([lens, mask])
        window.show()
        XCTAssertTrue(waitUntil(window: window) {
            window.contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.currentTool == .select
        })
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let source = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationDragSourceNSView.self))
        let controller = try XCTUnwrap(source.dragController)
        let locations = [80, 200, 230]
        source.onPrepareDrag()
        XCTAssertTrue(waitUntil(window: window) { controller.readyDragForCurrentRevision() != nil })
        let warm = try XCTUnwrap(controller.readyDragForCurrentRevision())
        let black = [0, 0, 0, 255]
        let before = try dragSamples(in: warm.fileURL, at: locations)
        XCTAssertEqual(before[0], black)
        XCTAssertEqual(before[1][0], 255)
        XCTAssertEqual(before[1], before[2])

        let zoom = canvas.zoomScale
        let press = canvas.convert(NSPoint(x: 80 * zoom, y: 150 * zoom), to: nil)
        let end = NSPoint(x: press.x + 120 * zoom, y: press.y)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: press, windowNumber: window.windowNumber))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, windowNumber: window.windowNumber))
        XCTAssertEqual(mask.rect.midX, 200, accuracy: 0.01)
        XCTAssertTrue(window.performKeyEquivalent(with: keyEvent(
            keyCode: 1, characters: "s", modifierFlags: [.command, .shift], windowNumber: window.windowNumber
        )))
        XCTAssertTrue(window.exportController.isInteractionLocked)
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end, windowNumber: window.windowNumber))
        XCTAssertTrue(waitUntil(window: window) { present != nil })
        try XCTUnwrap(present)()
        present = nil
        XCTAssertFalse(window.exportController.isInteractionLocked)

        let file = try beginPreparedDrag(from: source, in: window)
        defer { source.completeDragSession(didDrop: false) }
        XCTAssertNotEqual(file.fileID, warm.fileID)
        XCTAssertGreaterThan(file.revision, warm.revision)
        XCTAssertEqual(try dragSamples(in: file.fileURL, at: locations), [before[1], black, black])
        XCTAssertTrue(canvas.canSwitchTool)
        window.document.undo()
        XCTAssertEqual((window.document.objects.last as? PixelateObject)?.rect, original)
        window.document.redo()
        XCTAssertEqual((window.document.objects.last as? PixelateObject)?.rect, original.offsetBy(dx: 120, dy: 0))
    }

    func testInterruptedLoupeCreationDropsPreviewAndIgnoresLateMouseUp() throws {
        enum End: CaseIterable { case focusLoss, lock, escape, switchTool }
        for end in End.allCases {
            let (canvas, document) = makeCanvas(tool: .loupe)
            let window = try XCTUnwrap(canvas.window)
            canvas.sourceImage = try makeTwoToneImage(width: 800, height: 600)
            document.addObject(RectangleObject(rect: .zero))
            document.undo()
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            flushLayerDisplay(canvas)
            let layer = try XCTUnwrap(canvas.dynamicOverlayView.layer)
            let start = NSPoint(x: 400, y: 300)
            let release = NSPoint(x: 500, y: 300)
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
            canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: release))
            flushLayerDisplay(canvas)
            func previewAlpha() throws -> UInt8 {
                let pixels = try renderLayerPixels(layer, size: canvas.bounds.size)
                return pixelRGBA(in: pixels, width: 800, x: 400, y: 300).a
            }
            XCTAssertGreaterThan(try previewAlpha(), 0)
            canvas.resetInvalidationTracking()
            switch end {
            case .focusLoss: NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            case .lock: canvas.isInteractionDisabled = true
            case .escape: _ = canvas.handleEscapeDuringDrag()
            case .switchTool: canvas.currentTool = .select
            }
            canvas.isInteractionDisabled = false
            flushLayerDisplay(canvas)
            XCTAssertTrue(canvas.canSwitchTool)
            XCTAssertGreaterThan(canvas.dynamicInvalidationCount, 0)
            XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
            XCTAssertEqual(try previewAlpha(), 0)
            XCTAssertTrue(document.canRedo, "\(end)")
            XCTAssertFalse(document.canUndo, "\(end)")
            XCTAssertTrue(document.objects.isEmpty)
            canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: release))
            canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: release))
            XCTAssertTrue(document.canRedo, "\(end)")
            XCTAssertFalse(document.canUndo, "\(end)")
            XCTAssertTrue(document.objects.isEmpty)
        }
    }

    func testInterruptedSelectionWithoutMovementPreservesRedo() throws {
        let (canvas, document) = makeCanvas(tool: .select)
        let window = try XCTUnwrap(canvas.window)
        document.addObject(PixelateObject(rect: CGRect(x: 80, y: 80, width: 40, height: 40), mode: .solid))
        document.addObject(RectangleObject(rect: .zero))
        document.undo()
        let press = NSPoint(x: 100, y: 500)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: press))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: press))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertTrue(canvas.canSwitchTool)
        XCTAssertTrue(document.selectedObject is PixelateObject)
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 180, y: 500)))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: press))
        XCTAssertEqual((document.selectedObject as? PixelateObject)?.rect.midX, 100)
        XCTAssertTrue(document.canRedo)
        document.undo()
        XCTAssertTrue(document.objects.isEmpty)
    }

    func testCancellingSaveAsAfterLoupeResizeDoesNotLeaveThePreviewOnCanvas() throws {
        let image = try makeTwoToneImage(width: 800, height: 600)
        let window = try makeEditor(image: image)
        var present: (@MainActor () -> Void)?
        defer {
            present?()
            window.close()
        }
        window.savePanelPresentation = .init(schedule: { present = $0 }, chooseURL: { _ in nil })
        window.show()
        XCTAssertTrue(waitUntil(window: window) {
            window.contentView?.firstSubview(of: AnnotationCanvasNSView.self) != nil
        })
        let host = try XCTUnwrap(window.contentView as? NSHostingView<AnnotationEditorView>)
        let canvas = try XCTUnwrap(host.firstSubview(of: AnnotationCanvasNSView.self))
        let loupe = LoupeObject(center: CGPoint(x: 400, y: 300), radius: 260)
        window.document.addObject(loupe)
        canvas.currentTool = .select
        let release = try beginLoupeResize(loupe, on: canvas)
        canvas.resetInvalidationTracking()
        host.rootView.onSaveAs(AnnotationEditorOutput(image: image, edits: nil), { true })
        XCTAssertTrue(window.exportController.isInteractionLocked)
        canvas.mouseUp(with: release)
        try XCTUnwrap(present)()
        present = nil
        XCTAssertFalse(window.exportController.isInteractionLocked)
        flushLayerDisplay(canvas)
        XCTAssertTrue(canvas.canSwitchTool)
        XCTAssertTrue(canvas.lastDrawnObjectIDs.contains(loupe.id))
        window.document.undo()
        XCTAssertEqual((window.document.objects.first as? LoupeObject)?.radius, 260)
    }

    func testOptionCopyRedrawsTheSettledLoupeLocallyAfterLosingFocus() throws {
        let (canvas, document) = makeCanvas(tool: .select)
        canvas.sourceImage = try makeTwoToneImage(width: 800, height: 600)
        document.addObject(LoupeObject(center: CGPoint(x: 150, y: 200), radius: 60))
        let window = try XCTUnwrap(canvas.window)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 410, y: 400)))
        let copy = try XCTUnwrap(document.selectedObject as? LoupeObject)
        XCTAssertEqual(copy.center, CGPoint(x: 410, y: 200))
        flushLayerDisplay(canvas)
        canvas.resetInvalidationTracking()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        flushLayerDisplay(canvas)
        XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
        XCTAssertEqual(canvas.lastDrawnObjectIDs, [copy.id])
    }

    func testOptionCopySettlesBlurAndNotifiesOnceOnReleaseOrInterruption() throws {
        enum End: CaseIterable { case release, focusLoss, resignKey, disable, switchTool, deselect }
        let source = try makeTwoToneImage(width: 800, height: 600)
        defer { PixelateObject.clearInteractiveBlurCache(for: source) }
        for end in End.allCases {
            let (canvas, document) = makeCanvas(tool: .select)
            canvas.sourceImage = source
            let original = CGRect(x: 60, y: 100, width: 100, height: 80)
            document.addObject(PixelateObject(rect: original, blockSize: 12, mode: .blur))
            let window = try XCTUnwrap(canvas.window)
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            flushLayerDisplay(canvas)
            var changes = 0
            canvas.onDocumentChanged = { changes += 1 }
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 110, y: 460), modifierFlags: .option))
            let last = NSPoint(x: 310, y: 460)
            canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: last))
            let copy = try XCTUnwrap(document.selectedObject as? PixelateObject)
            flushLayerDisplay(canvas)
            let previewCount = copy.blurFilterInvocationCount
            let settled = original.offsetBy(dx: 200, dy: 0)
            XCTAssertEqual(copy.rect, settled)
            canvas.resetInvalidationTracking()
            switch end {
            case .release: canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: last))
            case .focusLoss: XCTAssertTrue(window.makeFirstResponder(nil))
            case .resignKey: NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            case .disable: canvas.isInteractionDisabled = true
            case .switchTool: canvas.currentTool = .rectangle
            case .deselect:
                document.clearSelection()
                canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 360, y: 460)))
            }
            flushLayerDisplay(canvas)
            XCTAssertEqual(changes, 1, "\(end)")
            XCTAssertEqual(copy.blurFilterInvocationCount, previewCount + 1, "\(end)")
            XCTAssertEqual(copy.cachedCropRect, settled, "\(end)")
            XCTAssertEqual(canvas.fullCanvasInvalidationCount, 0)
            XCTAssertTrue(canvas.canSwitchTool)
            canvas.isInteractionDisabled = false
            if end != .release {
                canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 410, y: 460)))
            }
            XCTAssertEqual(changes, 1)
            XCTAssertEqual(document.objects.count, 2)
            document.undo()
            XCTAssertEqual(document.objects.compactMap { ($0 as? PixelateObject)?.rect }, [original])
            document.redo()
            XCTAssertEqual(document.objects.compactMap { ($0 as? PixelateObject)?.rect }, [original, settled])
        }
    }

    func testOptionDragDuplicatesOnceWithFullOffsetAndOneUndo() throws {
        let objects: [any AnnotationObject] = [
            ArrowObject(start: CGPoint(x: 100, y: 200), end: CGPoint(x: 300, y: 200)),
            TextObject(text: "Hello", origin: CGPoint(x: 100, y: 180), boxSize: CGSize(width: 140, height: 50)),
            CounterObject(center: CGPoint(x: 150, y: 200), number: 7),
            FreehandObject(points: [CGPoint(x: 100, y: 200), CGPoint(x: 200, y: 200)]),
        ]
        for object in objects {
            let (view, document) = makeCanvas(tool: .select)
            document.addObject(object)
            document.clearSelection()
            let original = object.bounds
            let moved = original.offsetBy(dx: 40, dy: -20)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
            XCTAssertEqual(document.selectedObjectID, object.id)
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 152, y: 400), modifierFlags: .option))
            XCTAssertEqual(document.objects.count, 1)
            view.flagsChanged(with: flagsChangedEvent(modifierFlags: []))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 160, y: 400)))
            let copy = try XCTUnwrap(document.selectedObject)
            XCTAssertNotEqual(copy.id, object.id)
            XCTAssertEqual(copy.bounds, original.offsetBy(dx: 10, dy: 0))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 190, y: 420)))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 190, y: 420)))

            XCTAssertEqual(document.objects.map(\.bounds), [original, moved])
            XCTAssertEqual(document.selectedObjectID, document.objects.last?.id)
            XCTAssertNotEqual(document.selectedObjectID, object.id)
            if object is CounterObject {
                XCTAssertEqual((document.selectedObject as? CounterObject)?.number, 7)
            }
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
            XCTAssertEqual(document.objects.map(\.bounds), [original])
            view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: [.command, .shift]))
            XCTAssertEqual(document.objects.map(\.bounds), [original, moved])
        }
    }

    func testOptionClickAndSmallDragPreserveUndoHistoryAtDifferentZooms() {
        for zoom: CGFloat in [0.5, 1.3, 2, 3.5] {
            let (view, document) = makeCanvas(tool: .select)
            view.zoomScale = zoom
            let center = CGPoint(x: 100, y: 100)
            document.addObject(CounterObject(center: center, number: 1))
            let start = NSPoint(x: 100 * zoom, y: 600 - 100 * zoom)
            document.addObject(RectangleObject(rect: .zero))
            document.undo()
            click(view, at: start, modifierFlags: .option)
            drag(view, from: start, to: NSPoint(x: start.x + 3, y: start.y), modifierFlags: .option)
            XCTAssertTrue(document.canRedo)
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual((document.selectedObject as? CounterObject)?.center, center)
            document.undo()
            XCTAssertTrue(document.objects.isEmpty)
            document.redo()
            drag(view, from: start, to: NSPoint(x: start.x + 4, y: start.y), modifierFlags: .option)
            XCTAssertEqual(document.objects.count, 2)
            XCTAssertEqual((document.selectedObject as? CounterObject)?.center.x ?? 0, 100 + 4 / zoom, accuracy: 0.001)
            XCTAssertFalse(document.canRedo)
        }
    }

    func testOnlyOptionAtMouseDownEnablesDuplication() {
        let modifiers: [NSEvent.ModifierFlags] = [[], .shift, [.shift, .option], [.command, .option], [.control, .option], [.function, .option]]
        for flags in modifiers {
            let (view, document) = makeCanvas(tool: .select)
            let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
            document.addObject(counter)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: flags))
            view.flagsChanged(with: flagsChangedEvent(modifierFlags: .option))
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 190, y: 420), modifierFlags: .option))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 190, y: 420), modifierFlags: .option))
            XCTAssertEqual(document.objects.count, 1)
            XCTAssertEqual(counter.center, CGPoint(x: 190, y: 180))
        }
    }

    func testOptionDragRespectsHandlesAndDrawingTools() {
        let (view, document) = makeCanvas(tool: .select)
        let rect = RectangleObject(rect: CGRect(x: 100, y: 100, width: 100, height: 100), style: StrokeStyle(filled: true))
        document.addObject(rect)
        drag(view, from: NSPoint(x: 206, y: 394), to: NSPoint(x: 226, y: 384), modifierFlags: .option)
        XCTAssertEqual(rect.rect.size, CGSize(width: 120, height: 110))
        XCTAssertEqual(document.objects.count, 1)

        view.currentTool = .arrow
        drag(view, from: NSPoint(x: 150, y: 450), to: NSPoint(x: 300, y: 450), modifierFlags: .option)
        view.currentTool = .select
        drag(view, from: NSPoint(x: 300, y: 450), to: NSPoint(x: 320, y: 430), modifierFlags: .option)
        XCTAssertEqual((document.selectedObject as? ArrowObject)?.end, CGPoint(x: 320, y: 170))
        XCTAssertEqual(document.objects.count, 2)
    }

    func testOptionClickUsesCounterButtonsAndDoubleClickEditsText() {
        let (view, document) = makeCanvas(tool: .select)
        let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
        document.addObject(counter)
        click(view, at: NSPoint(x: 162, y: 362), modifierFlags: .option)
        XCTAssertEqual(counter.number, 2)
        click(view, at: NSPoint(x: 138, y: 362), modifierFlags: .option)
        XCTAssertEqual(counter.number, 1)
        click(view, at: NSPoint(x: 192, y: 426), modifierFlags: .option)
        XCTAssertTrue(document.objects.isEmpty)

        document.addObject(TextObject(text: "Hello", origin: CGPoint(x: 100, y: 180), boxSize: CGSize(width: 140, height: 50)))
        click(view, at: NSPoint(x: 150, y: 400), modifierFlags: .option, clickCount: 2)
        XCTAssertTrue(view.isEditingText)
        XCTAssertEqual(document.objects.count, 1)
    }

    func testShortcutsDuringOptionDragDoNotRestartDuplication() {
        let shortcuts = [
            keyEvent(keyCode: 2, characters: "d", modifierFlags: .command),
            keyEvent(keyCode: 9, characters: "v", modifierFlags: .command),
            keyEvent(keyCode: 51, characters: "\u{7F}", modifierFlags: []),
        ]
        for shortcut in shortcuts {
            for crossedThreshold in [false, true] {
                let (view, document) = makeCanvas(tool: .select)
                view.annotationClipboard = AnnotationClipboard()
                let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 1)
                document.addObject(counter)
                view.keyDown(with: keyEvent(keyCode: 8, characters: "c", modifierFlags: .command))
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 150, y: 400), modifierFlags: .option))
                if crossedThreshold {
                    view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 160, y: 400)))
                }
                view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
                let count = crossedThreshold ? 2 : 1
                XCTAssertEqual(document.objects.count, count)
                view.keyDown(with: shortcut)
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 180, y: 400)))
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 180, y: 400)))
                XCTAssertEqual(document.objects.count, count + (shortcut.keyCode == 51 ? -1 : 1))
                XCTAssertEqual(counter.center, CGPoint(x: 150, y: 200))
                document.undo()
                XCTAssertEqual(document.objects.count, count)
                if crossedThreshold { document.undo() }
                XCTAssertEqual(document.objects.count, 1)
                document.undo()
                XCTAssertTrue(document.objects.isEmpty)
            }
        }
    }

    func testEscapeDuringOptionDragDeselectsWithoutAnotherCopyOrUndo() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: "annotationLastTool")
        let window = try makeEditor()
        defer { window.close() }
        window.show()
        XCTAssertTrue(waitUntil(window: window) {
            window.contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.currentTool == .select
        })
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let center = CGPoint(x: 150, y: 100)
        window.document.addObject(CounterObject(center: center, number: 1))
        let start = canvas.convert(NSPoint(x: center.x * canvas.zoomScale, y: center.y * canvas.zoomScale), to: nil)
        let end = NSPoint(x: start.x + 40, y: start.y)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start, modifierFlags: .option))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: start.x + 20, y: start.y)))
        XCTAssertEqual(window.document.objects.count, 2)
        NSApp.sendEvent(keyEvent(keyCode: 53, characters: "\u{1B}", modifierFlags: [], windowNumber: window.windowNumber))
        XCTAssertTrue(waitUntil(window: window) { window.document.selectedObjectID == nil })
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
        XCTAssertNil(window.document.selectedObjectID)
        XCTAssertEqual(window.document.objects.count, 2)
        window.document.undo()
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertEqual((window.document.objects.first as? CounterObject)?.center, center)
    }

    func testEscapeAfterOptionCopyReplacesThePreparedStudioDragFileWithBothRedactions() throws {
        let previousTool = UserDefaults.standard.object(forKey: "annotationLastTool")
        defer { UserDefaults.standard.set(previousTool, forKey: "annotationLastTool") }
        UserDefaults.standard.set(AnnotationTool.select.rawValue, forKey: "annotationLastTool")
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let window = try makeEditor(image: makeImage(width: 400, height: 300, red: frame))
        defer { window.close() }
        let original = CGRect(x: 60, y: 130, width: 40, height: 40)
        let mask = PixelateObject(rect: original, mode: .solid)
        mask.style.color = .black
        window.document.addObject(mask)
        window.show()
        XCTAssertTrue(waitUntil(window: window) {
            window.contentView?.firstSubview(of: AnnotationCanvasNSView.self)?.currentTool == .select
        })
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let source = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationDragSourceNSView.self))
        let controller = try XCTUnwrap(source.dragController)
        let locations = [80, 180, 280]
        source.onPrepareDrag()
        XCTAssertTrue(waitUntil(window: window) { controller.readyDragForCurrentRevision() != nil })
        let warm = try XCTUnwrap(controller.readyDragForCurrentRevision())
        let black = [0, 0, 0, 255]
        let before = try dragSamples(in: warm.fileURL, at: locations)
        XCTAssertEqual(before[0], black)
        XCTAssertEqual(before[1][0], 255)
        XCTAssertEqual(before[1][3], 255)
        XCTAssertEqual(before[1], before[2])
        let scale = canvas.zoomScale
        let press = canvas.convert(NSPoint(x: 80 * scale, y: 150 * scale), to: nil)
        let last = NSPoint(x: press.x + 100 * scale, y: press.y)
        let late = NSPoint(x: press.x + 200 * scale, y: press.y)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: press, modifierFlags: .option))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: last))
        canvas.flagsChanged(with: flagsChangedEvent(modifierFlags: []))
        NSApp.sendEvent(keyEvent(keyCode: 53, characters: "\u{1B}", modifierFlags: [], windowNumber: window.windowNumber))
        XCTAssertTrue(waitUntil(window: window) { window.document.selectedObjectID == nil })
        XCTAssertTrue(canvas.canSwitchTool)
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: late))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: late))
        XCTAssertTrue(waitUntil(window: window) { controller.revision > warm.revision })
        let file = try beginPreparedDrag(from: source, in: window)
        defer { source.completeDragSession(didDrop: false) }
        XCTAssertNotEqual(file.fileID, warm.fileID)
        XCTAssertEqual(try dragSamples(in: file.fileURL, at: locations), [black, black, before[2]])
        window.document.undo()
        XCTAssertEqual(window.document.objects.map(\.id), [mask.id])
        window.document.redo()
        XCTAssertEqual(window.document.objects.compactMap { ($0 as? PixelateObject)?.rect }, [
            original, original.offsetBy(dx: 100, dy: 0),
        ])
    }

    func testOptionDragOnlyCopiesConfirmedRulerBodiesInSelectMode() throws {
        let (view, document) = makeCanvas(tool: .select)
        view.zoomScale = 4
        let mark = RulerObject(
            start: CGPoint(x: 20, y: 50), end: CGPoint(x: 140, y: 50),
            pixelsPerPoint: 2, unit: .points, imageSize: document.imageSize
        )
        document.addObject(mark)
        let press = NSPoint(x: 320, y: 400)
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: press, modifierFlags: .option))
        for x in 324...329 {
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: x, y: 400)))
        }
        let copy = try XCTUnwrap(document.selectedObject as? RulerObject)
        XCTAssertNotEqual(copy.id, mark.id)
        XCTAssertEqual(copy.start, CGPoint(x: 22, y: 50))
        let outside = NSPoint(x: -80, y: 400)
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: outside))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: outside))
        XCTAssertEqual(copy.start, CGPoint(x: 0, y: 50))
        XCTAssertEqual(copy.reading, mark.reading)
        XCTAssertEqual(mark.start, CGPoint(x: 20, y: 50))
        document.undo()
        XCTAssertEqual(document.objects.count, 1)

        document.selectObject(id: mark.id)
        drag(view, from: NSPoint(x: 80, y: 400), to: NSPoint(x: 120, y: 400), modifierFlags: .option)
        XCTAssertEqual(mark.start, CGPoint(x: 30, y: 50))
        XCTAssertEqual(mark.end, CGPoint(x: 140, y: 50))
        view.currentTool = .ruler
        drag(view, from: press, to: NSPoint(x: 360, y: 400), modifierFlags: .option)
        XCTAssertEqual(mark.start, CGPoint(x: 40, y: 50))
        XCTAssertEqual(mark.end, CGPoint(x: 150, y: 50))
        XCTAssertEqual(document.objects.count, 1)
    }

    func testOptionDragResetsOnLockAndDoesNotRearmOnLateMouseEvents() {
        let (view, document) = makeCanvas(tool: .select)
        let counter = CounterObject(center: CGPoint(x: 150, y: 200), number: 7)
        document.addObject(counter)
        let point = NSPoint(x: 150, y: 400)
        view.mouseMoved(with: mouseEvent(.mouseMoved, at: point, modifierFlags: .option))
        XCTAssertTrue(NSCursor.current === NSCursor.dragCopy)
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: point, modifierFlags: .option))
        view.isInteractionDisabled = true
        XCTAssertTrue(view.canSwitchTool)
        XCTAssertFalse(NSCursor.current === NSCursor.dragCopy)
        view.isInteractionDisabled = false
        let end = NSPoint(x: 190, y: 400)
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
        XCTAssertEqual(document.objects.count, 1)
        XCTAssertEqual(counter.center, CGPoint(x: 150, y: 200))

        view.mouseDown(with: mouseEvent(.leftMouseDown, at: point, modifierFlags: .option))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 153, y: 401)))
        XCTAssertEqual(document.objects.count, 2)
        view.window?.contentView = nil
        XCTAssertTrue(view.canSwitchTool)
        XCTAssertFalse(NSCursor.current === NSCursor.dragCopy)
        document.undo()
        XCTAssertTrue(document.objects.first === counter)
    }

    func testOptionDraggingSolidRedactionExportsBothMasksAtTheirFinalPositions() throws {
        let (view, document) = makeCanvas(tool: .select)
        let image = try makeImage(width: 800, height: 600, red: view.bounds)
        view.sourceImage = image
        let mask = PixelateObject(rect: CGRect(x: 100, y: 280, width: 40, height: 40), mode: .solid)
        mask.style.color = .black
        document.addObject(mask)
        view.resetInvalidationTracking()
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 120, y: 300), modifierFlags: .option))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 220, y: 300)))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 320, y: 300)))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: NSPoint(x: 320, y: 300)))
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)
        let rendered = try XCTUnwrap(AnnotationRenderer.render(
            sourceImage: image, objects: document.objects, cropRect: nil, expandsCanvas: true
        ))
        let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(ImageUtilities.pngData(from: rendered))))
        for x in [120, 220, 320] {
            let color = try XCTUnwrap(png.colorAt(x: x, y: 300)?.usingColorSpace(.deviceRGB))
            XCTAssertEqual(color.redComponent, x == 220 ? 1 : 0, accuracy: 0.01)
            XCTAssertEqual(color.alphaComponent, 1)
        }
    }

    // MARK: - Arrow keys

    func testArrowKeysNudgeTheSelectedObjectInScreenPoints() throws {
        for (zoom, small, large) in [(CGFloat(1), CGFloat(1), CGFloat(10)), (0.5, 2, 20), (4, 1, 2.5)] {
            let (view, document) = makeCanvas(tool: .rectangle)
            view.zoomScale = zoom
            var changes = 0
            view.onDocumentChanged = { changes += 1 }
            let start = CGRect(x: 100, y: 100, width: 50, height: 40)
            document.addObject(RectangleObject(rect: start))
            func rect() -> CGRect? { (document.objects.first as? RectangleObject)?.rect }

            for (key, dx, dy) in [(UInt16(123), CGFloat(-1), CGFloat(0)), (124, 1, 0), (125, 0, 1), (126, 0, -1)] {
                for (modifiers, step) in [(NSEvent.ModifierFlags(), small), (.shift, large)] {
                    document.selectObject(id: document.objects.first?.id)
                    sendArrow(key, modifiers, to: view)
                    XCTAssertEqual(rect(), start.offsetBy(dx: dx * step, dy: dy * step))
                    view.keyDown(with: keyEvent(keyCode: 6, characters: "z", modifierFlags: .command))
                    XCTAssertEqual(rect(), start)
                }
            }
            XCTAssertEqual(changes, 16)
        }
    }

    func testRepeatedNudgesUndoOneByOneAndRedo() throws {
        let (view, document) = makeCanvas(tool: .select)
        document.addObject(LoupeObject(center: CGPoint(x: 100, y: 100), radius: 40))
        for _ in 0..<3 { sendArrow(124, [], to: view) }
        func x() -> CGFloat? { (document.objects.first as? LoupeObject)?.center.x }
        XCTAssertEqual(x(), 103)
        document.undo()
        XCTAssertEqual(x(), 102)
        document.undo()
        document.undo()
        XCTAssertEqual(x(), 100)
        document.redo()
        XCTAssertEqual(x(), 101)
    }

    func testArrowKeysWithOtherModifiersOrWithoutASelectionDoNotNudge() throws {
        let (view, document) = makeCanvas(tool: .select)
        let object = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        document.addObject(object)
        for modifiers in [NSEvent.ModifierFlags.command, .option, .control, [.command, .shift]] {
            sendArrow(124, modifiers, to: view)
        }
        document.clearSelection()
        sendArrow(124, [], to: view)
        XCTAssertEqual(object.rect.minX, 100)
    }

    func testArrowKeysNudgeTheSelectedObjectInTheEditorWindow() throws {
        let window = try makeEditor()
        defer { window.close() }
        window.show()
        pumpRunLoop()
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let object = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
        window.document.addObject(object)
        let function = String(try XCTUnwrap(NSEvent.SpecialKey.rightArrow.unicodeScalar))
        NSApp.sendEvent(keyEvent(
            keyCode: 124, characters: function, modifierFlags: [.numericPad, .function], windowNumber: window.windowNumber
        ))
        XCTAssertEqual(object.rect.minX, 100 + max(1, 1 / canvas.zoomScale), accuracy: 0.001)
    }

    // MARK: - Helpers

    private func flushLayerDisplay(_ view: AnnotationCanvasNSView) {
        view.window?.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        view.annotationDrawingView.layer?.displayIfNeeded()
        view.dynamicOverlayView.layer?.displayIfNeeded()
        CATransaction.flush()
    }

    private func makeTwoToneImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // CGContext origin is bottom-left: y in [height/2, height) is TOP half, [0, height/2) is BOTTOM half.
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func renderLayerPixels(_ layer: CALayer, size: CGSize) throws -> [UInt8] {
        let width = Int(size.width)
        let height = Int(size.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Flip context to match top-down view coordinate space (row 0 = top of view).
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        layer.render(in: ctx)
        return pixels
    }

    private func pixelRGBA(in pixels: [UInt8], width: Int, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let offset = (y * width + x) * 4
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2], pixels[offset + 3])
    }

    private func sendArrow(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, to view: AnnotationCanvasNSView) {
        let key = [123: NSEvent.SpecialKey.leftArrow, 124: .rightArrow, 125: .downArrow, 126: .upArrow][Int(keyCode)]!
        view.keyDown(with: keyEvent(
            keyCode: keyCode, characters: String(key.unicodeScalar), modifierFlags: modifiers.union([.numericPad, .function])
        ))
    }

    private func dragSamples(in file: URL, at locations: [Int]) throws -> [[Int]] {
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
        XCTAssertEqual(image.pixelsWide, 400)
        XCTAssertEqual(image.pixelsHigh, 300)
        return try locations.map { x in
            let color = try XCTUnwrap(image.colorAt(x: x, y: 150)?.usingColorSpace(.deviceRGB))
            return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
                .map { Int((255 * $0).rounded()) }
        }
    }

    private func beginPreparedDrag(
        from source: AnnotationDragSourceNSView, in window: AnnotationEditorWindow
    ) throws -> AnnotationDragController.PreparedDrag {
        XCTAssertTrue(waitUntil(window: window) { !source.isDragDisabled })
        var delivered: AnnotationDragController.PreparedDrag?
        source.beginDragSessionHandler = { payload, _, _ in
            delivered = payload
            return true
        }
        source.isPrimaryMouseButtonPressed = { true }
        source.mouseDown(with: mouseEvent(.leftMouseDown, at: .zero, windowNumber: window.windowNumber))
        source.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 12, y: 0), windowNumber: window.windowNumber))
        XCTAssertTrue(waitUntil(window: window) { delivered != nil })
        return try XCTUnwrap(delivered)
    }

    private func makeEditor(image: CGImage? = nil) throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try image ?? makeImage(width: 400, height: 300),
            anchorScreen: try XCTUnwrap(NSScreen.main),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in didSave(nil) }, onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
    }

    private func clickMagnification(_ index: Int, in window: NSWindow) throws {
        let point = try loupeMagnificationSegment(index, in: window)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(mouseEvent(type, at: point, windowNumber: window.windowNumber))
        }
        pumpRunLoop()
    }

    private func pumpRunLoop(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
    }

    @discardableResult
    private func waitUntil(
        window: NSWindow? = nil,
        timeout: TimeInterval = 2.0,
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.displayIfNeeded()
            if condition() {
                return true
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.displayIfNeeded()
        return condition()
    }

    private func pumpRunLoop(until condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition(), Date() < deadline {
            pumpRunLoop(0.01)
        }
    }

    private func makeImage(width: Int, height: Int, red: CGRect? = nil) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if let red {
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(NSColor.red.cgColor)
            context.fill(CGRect(x: red.minX, y: CGFloat(height) - red.maxY, width: red.width, height: red.height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func makeCanvas(tool: AnnotationTool) -> (AnnotationCanvasNSView, AnnotationDocument) {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let document = AnnotationDocument(imageSize: frame.size)
        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.currentTool = tool
        view.centerLockForPress = { _, _ in CenterLockKeyTracker() }

        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        return (view, document)
    }

    // MARK: - Zoom Backing-Store & Dynamic Clipping Performance

    func testOverlayBackingScaleCapsHugeUnclippedCanvasAndTilesInsideScrollView() throws {
        // Hard safety cap for huge unclipped canvases (e.g. 5K @ 4x = 20480x11520).
        let hugeSize = CGSize(width: 20480, height: 11520)
        let capped = AnnotationCanvasNSView.cappedBackingScale(for: hugeSize, nativeScale: 2.0)
        XCTAssertLessThanOrEqual(hugeSize.width * capped, AnnotationCanvasNSView.maxOverlayBackingDimension + 1)
        XCTAssertLessThanOrEqual(
            (hugeSize.width * capped) * (hugeSize.height * capped),
            AnnotationCanvasNSView.maxOverlayBackingPixels + 1024
        )

        // Inside a viewport-clipped scroll view, overlay views tile to the visible
        // viewport (+ margin) instead of allocating a 5120x2880 backing store,
        // keeping native Retina crispness.
        let scrollView = FocalZoomScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 5120, height: 2880))
        let canvas = AnnotationCanvasNSView(frame: docView.bounds)
        canvas.document = AnnotationDocument(imageSize: CGSize(width: 5120, height: 2880))
        docView.addSubview(canvas)
        scrollView.documentView = docView

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        canvas.layoutSubtreeIfNeeded()

        XCTAssertLessThan(canvas.annotationDrawingView.frame.width, 2000)
        XCTAssertLessThan(canvas.annotationDrawingView.frame.height, 1500)
        XCTAssertEqual(canvas.annotationDrawingView.layerContentsRedrawPolicy, .onSetNeedsDisplay)
        XCTAssertEqual(canvas.dynamicOverlayView.layerContentsRedrawPolicy, .onSetNeedsDisplay)
    }

    func testLiveZoomDefersOverlayRedrawUntilSettleAndDrawsDynamicClippedToDirtyRect() throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let document = AnnotationDocument(imageSize: frame.size)
        let rect = RectangleObject(
            rect: CGRect(x: 40, y: 40, width: 120, height: 80),
            style: StrokeStyle(color: .red, lineWidth: 6)
        )
        document.addObject(rect)
        document.selectObject(id: rect.id)

        let view = AnnotationCanvasNSView(frame: frame)
        view.document = document
        view.sourceImage = try makeImage(width: 400, height: 300)

        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.displayIfNeeded()
        view.resetInvalidationTracking()

        // Prime initial static draw count so live zoom knows rendered contents exist.
        let initCtx = try XCTUnwrap(CGContext(
            data: nil,
            width: 400,
            height: 300,
            bitsPerComponent: 8,
            bytesPerRow: 400 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: initCtx, flipped: true)
        view.drawAnnotations(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        view.resetInvalidationTracking()

        // Rapid zoom-only steps defer full-canvas re-rasterization until settle.
        view.setFrameSize(NSSize(width: 440, height: 330))
        _ = view.syncGeometry(sourceImage: view.sourceImage, zoomScale: 1.1, canvasOrigin: .zero)
        view.setFrameSize(NSSize(width: 480, height: 360))
        _ = view.syncGeometry(sourceImage: view.sourceImage, zoomScale: 1.2, canvasOrigin: .zero)

        XCTAssertTrue(view.hasPendingZoomRasterization)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)

        // Settling commits one crisp full-canvas redraw.
        view.flushPendingZoomRasterizationForTesting()
        XCTAssertFalse(view.hasPendingZoomRasterization)
        XCTAssertEqual(view.fullCanvasInvalidationCount, 1)

        // Rapid zoom-only steps MUST ALSO defer full-canvas redraw when canvasOrigin != .zero.
        _ = view.syncGeometry(sourceImage: view.sourceImage, zoomScale: 1.0, canvasOrigin: CGPoint(x: -40, y: -30))
        view.setFrameSize(NSSize(width: 440, height: 330))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: initCtx, flipped: true)
        view.drawAnnotations(in: view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        view.resetInvalidationTracking()

        view.setFrameSize(NSSize(width: 484, height: 363))
        _ = view.syncGeometry(sourceImage: view.sourceImage, zoomScale: 1.1, canvasOrigin: CGPoint(x: -40, y: -30))
        XCTAssertTrue(view.hasPendingZoomRasterization, "Live zoom with non-zero canvasOrigin must still defer full redraw")
        XCTAssertEqual(view.fullCanvasInvalidationCount, 0)

        // Detaching from window cancels any pending deferred zoom settle work item.
        window.contentView = nil
        XCTAssertFalse(view.hasPendingZoomRasterization, "Detaching from window must cancel pending zoom settle")
        window.contentView = view
        _ = view.syncGeometry(sourceImage: view.sourceImage, zoomScale: 1.0, canvasOrigin: .zero)
        view.resetInvalidationTracking()

        // Verify drawDynamicInteraction clips strictly to dirtyRect.
        view.zoomScale = 1.0
        view.setFrameSize(frame.size)
        view.flushPendingZoomRasterizationForTesting()
        var pixels = [UInt8](repeating: 0, count: 400 * 300 * 4)
        let clipCtx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: 400,
            height: 300,
            bitsPerComponent: 8,
            bytesPerRow: 400 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        clipCtx.translateBy(x: 0, y: 300)
        clipCtx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: clipCtx, flipped: true)
        // Only dirty the top-left 60x60 corner; selection handle at bottom-right (166, 126) must stay untouched.
        view.drawDynamicInteraction(in: CGRect(x: 0, y: 0, width: 60, height: 60))
        NSGraphicsContext.restoreGraphicsState()

        let outsidePixel = pixelRGBA(in: pixels, width: 400, x: 166, y: 126)
        XCTAssertEqual(outsidePixel.a, 0, "drawDynamicInteraction must clip drawing to dirtyRect")
    }

    private func beginLoupeResize(_ loupe: LoupeObject, on canvas: AnnotationCanvasNSView) throws -> NSEvent {
        let number = try XCTUnwrap(canvas.window).windowNumber
        let zoom = canvas.zoomScale
        let radius = loupe.radius
        let offset = (radius + loupe.style.lineWidth / 2 + 6 / zoom) / 2.0.squareRoot()
        let handle = NSPoint(x: (loupe.center.x + offset) * zoom, y: (loupe.center.y + offset) * zoom)
        let start = canvas.convert(handle, to: nil)
        let last = NSPoint(x: start.x + 8 * zoom, y: start.y - 8 * zoom)
        flushLayerDisplay(canvas)
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start, windowNumber: number))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: last, windowNumber: number))
        flushLayerDisplay(canvas)
        XCTAssertGreaterThan(loupe.radius, radius + 10)
        return mouseEvent(.leftMouseUp, at: last, windowNumber: number)
    }

    private func click(
        _ view: AnnotationCanvasNSView,
        at point: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        windowNumber: Int = 0
    ) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: point, modifierFlags: modifierFlags, clickCount: clickCount, windowNumber: windowNumber))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: point, modifierFlags: modifierFlags, clickCount: clickCount, windowNumber: windowNumber))
    }

    private func drag(
        _ view: AnnotationCanvasNSView,
        from start: NSPoint,
        to end: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = []
    ) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: start, modifierFlags: modifierFlags))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, modifierFlags: modifierFlags))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: end, modifierFlags: modifierFlags))
    }

    private func mouseEvent(
        _ type: NSEvent.EventType,
        at location: NSPoint,
        modifierFlags: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        windowNumber: Int = 0
    ) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        )!
    }

    private func flagsChangedEvent(modifierFlags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        )!
    }

    private func keyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        characters: String,
        modifierFlags: NSEvent.ModifierFlags,
        windowNumber: Int = 0,
        isRepeat: Bool = false
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isRepeat,
            keyCode: keyCode
        )!
    }
}
@MainActor
private final class CanvasBridgeTestModel: ObservableObject {
    let document: AnnotationDocument
    let sourceImage: CGImage
    @Published var currentTool: AnnotationTool = .select
    @Published var currentStyle = StrokeStyle(color: .red, lineWidth: 3)
    @Published var textRegions: [CGRect] = []
    @Published var externalRedrawRevision = 0
    @Published var localInvalidation: AnnotationLocalInvalidation?
    let invalidationMailbox = AnnotationInvalidationMailbox()
    @Published var unrelatedTick = 0

    init(document: AnnotationDocument, sourceImage: CGImage) {
        self.document = document
        self.sourceImage = sourceImage
    }
}

private struct CanvasBridgeTestHostView: View {
    @ObservedObject var model: CanvasBridgeTestModel

    var body: some View {
        let _ = model.unrelatedTick
        AnnotationCanvasView(
            document: model.document,
            sourceImage: model.sourceImage,
            currentTool: model.currentTool,
            currentStyle: model.currentStyle,
            redactionMode: .pixelate,
            loupeMagnification: LoupeObject.defaultMagnification,
            textFontSize: 48,
            textFillColor: nil,
            textOutlineColor: nil,
            textGlyphStrokeColor: .white,
            zoomScale: 1.0,
            refreshTrigger: model.externalRedrawRevision,
            textRegions: model.textRegions,
            localInvalidation: model.localInvalidation,
            invalidationMailbox: model.invalidationMailbox
        )
        .frame(width: 600, height: 400)
    }
}

/// Center of a magnification button, scrolled into view in case the toolbar doesn't fit the display.
@MainActor
func loupeMagnificationSegment(
    _ index: Int, in window: NSWindow, file: StaticString = #filePath, line: UInt = #line
) throws -> NSPoint {
    func anchors(_ view: NSView) -> [NSView] {
        (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
    }
    func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
    let content = try XCTUnwrap(window.contentView, file: file, line: line)
    content.layoutSubtreeIfNeeded()
    let segments = anchors(content).filter { $0.bounds.width == 38 }.sorted { frame($0).minX < frame($1).minX }
    XCTAssertEqual(segments.count, LoupeObject.magnifications.count, file: file, line: line)
    let segment = try XCTUnwrap(segments.indices.contains(index) ? segments[index] : nil, file: file, line: line)
    segment.scrollToVisible(segment.bounds)
    content.layoutSubtreeIfNeeded()
    let clip = segment.enclosingScrollView.map(frame) ?? frame(content)
    XCTAssertTrue(clip.insetBy(dx: -1, dy: -1).contains(frame(segment)), file: file, line: line)
    return NSPoint(x: frame(segment).midX, y: frame(segment).midY)
}
