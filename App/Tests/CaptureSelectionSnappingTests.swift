import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class CaptureSelectionSnappingTests: XCTestCase {
    func testShortcutKeysAreIgnoredOnlyUntilTheirFirstRelease() {
        let held = SelectionDragModifiers(launchedWith: [.shift, .option, .command])
        XCTAssertEqual(held.effective([.shift, .option, .command]), [.command])
        XCTAssertEqual(held.effective([.option]), [])
        XCTAssertEqual(held.effective([.shift, .option]), [.shift])
        XCTAssertEqual(held.effective([]), [])
        XCTAssertEqual(held.effective([.option]), [.option])
    }

    private let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let target = WindowInfo(
        id: 71, title: "Test", appName: "Test",
        frame: CGRect(x: 300, y: 150, width: 240, height: 300)
    )

    private func makeImage(
        size: CGSize = CGSize(width: 800, height: 600), divider: CGFloat? = nil, scale: CGFloat = 2
    ) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        if let divider {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: divider * scale, y: 0, width: size.width * scale, height: size.height * scale))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func source(
        windows: [WindowInfo]? = nil, launching: NSEvent.ModifierFlags = [], scale: CGFloat = 2
    ) throws -> SelectionSnapSource {
        let image = try makeImage(scale: scale)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [1: (bounds, image)], modifiers: SelectionDragModifiers(launchedWith: launching)
        ))
        session.install(SelectionSnapWindows(selectable: windows ?? [target]), excluding: [], on: [1])
        return try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: image))
    }

    private func mouse(
        _ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat,
        flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: y), modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func flags(_ value: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: value, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 58
        ))
    }

    private func initialView(_ source: SelectionSnapSource, settings: AppSettings = AppSettings()) -> CaptureOverlayView {
        let view = CaptureOverlayView(
            frame: bounds, settings: settings, safeAreaTopInset: 0,
            presetsDisabled: true, smartSelection: .screenshot
        )
        view.snapSource = source
        return view
    }

    func testInitialSelectionCommitsPreviewAndLetsOptionBypassWithoutAnotherMouseMove() throws {
        let view = initialView(try source())
        defer { view.restoreCursorIfNeeded() }
        var committed: CGRect?
        view.onSelectionComplete = { committed = $0 }
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 188, height: 180))
        XCTAssertEqual(view.snapGuides.sides, [.maxXEdge])
        view.handleFlagsChanged(try flags(.option))
        XCTAssertEqual(view.selectionRect.maxX, 297)
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.handleFlagsChanged(try flags([]))
        let preview = view.selectionRect
        XCTAssertEqual(preview.maxX, 300)
        view.mouseUp(with: try mouse(.leftMouseUp, 297, 380))
        XCTAssertEqual(committed, preview)
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    private func editingView(
        _ source: SelectionSnapSource?,
        rect: CGRect = CGRect(x: 140, y: 180, width: 120, height: 160),
        preset: CapturePreset = .freeform
    ) -> AllInOneSelectionOverlayView {
        let view = AllInOneSelectionOverlayView(
            frame: bounds, selectionRect: rect,
            minSelectionSize: CGSize(width: 24, height: 24), activePreset: preset
        )
        view.snapSource = source
        view.alignSelectionRect = { rect in source?.alignedForEditor(rect) ?? rect }
        return view
    }

    func testMoveKeepsSizeAndCommitsTheLastPreviewEvenWhenReleaseMoved() throws {
        let view = editingView(try source())
        var previews: [CGRect] = []
        var commits: [CGRect] = []
        view.onSelectionPreviewChanged = { previews.append($0) }
        view.onSelectionChanged = { commits.append($0) }
        view.mouseDown(with: try mouse(.leftMouseDown, 200, 260))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 237, 260))
        let snapped = CGRect(x: 180, y: 180, width: 120, height: 160)
        XCTAssertEqual(previews, [snapped])
        XCTAssertEqual(view.snapGuides.sides, [.maxXEdge])
        view.mouseDragged(with: try mouse(.leftMouseDragged, 239, 260))
        XCTAssertEqual(previews, [snapped])
        view.handleFlagsChanged(try flags(.option))
        XCTAssertEqual(previews.last, CGRect(x: 179, y: 180, width: 120, height: 160))
        view.handleFlagsChanged(try flags([]))
        XCTAssertEqual(previews.last, snapped)
        view.mouseUp(with: try mouse(.leftMouseUp, 265, 300))
        XCTAssertEqual(commits, [snapped])
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    func testAllResizeHandlesChangeOnlyTheirOwnSides() throws {
        let source = try source()
        let original = CGRect(x: 315, y: 165, width: 210, height: 270)
        let cases: [(CGFloat, CGFloat, CGFloat, CGFloat, CGRect)] = [
            (315, 300, 303, 300, CGRect(x: 300, y: 165, width: 225, height: 270)),
            (525, 300, 537, 300, CGRect(x: 315, y: 165, width: 225, height: 270)),
            (420, 435, 420, 447, CGRect(x: 315, y: 165, width: 210, height: 285)),
            (420, 165, 420, 153, CGRect(x: 315, y: 150, width: 210, height: 285)),
            (315, 435, 303, 447, CGRect(x: 300, y: 165, width: 225, height: 285)),
            (525, 435, 537, 447, CGRect(x: 315, y: 165, width: 225, height: 285)),
            (315, 165, 303, 153, CGRect(x: 300, y: 150, width: 225, height: 285)),
            (525, 165, 537, 153, CGRect(x: 315, y: 150, width: 225, height: 285))
        ]
        for (x, y, endX, endY, expected) in cases {
            let view = editingView(source, rect: original)
            view.mouseDown(with: try mouse(.leftMouseDown, x, y))
            view.mouseDragged(with: try mouse(.leftMouseDragged, endX, endY))
            XCTAssertEqual(view.currentSelectionRect, expected, "Handle at \(x), \(y)")
            view.mouseUp(with: try mouse(.leftMouseUp, endX, endY))
            XCTAssertTrue(view.snapGuides.sides.isEmpty)
        }
    }

    func testDrawingInEitherDirectionKeepsThePressPointAndOptionAloneDoesNotDraw() throws {
        let source = try source()
        for (x, y, expected) in [
            (303, 447, CGRect(x: 300, y: 300, width: 120, height: 150)),
            (537, 447, CGRect(x: 420, y: 300, width: 120, height: 150)),
            (303, 153, CGRect(x: 300, y: 150, width: 120, height: 150)),
            (537, 153, CGRect(x: 420, y: 150, width: 120, height: 150))
        ] {
            let initial = initialView(source)
            defer { initial.restoreCursorIfNeeded() }
            let editor = editingView(source)
            let original = editor.currentSelectionRect
            let down = try mouse(.leftMouseDown, 420, 300)
            let drag = try mouse(.leftMouseDragged, CGFloat(x), CGFloat(y))
            initial.mouseDown(with: down)
            editor.mouseDown(with: down)
            editor.handleFlagsChanged(try flags(.option))
            editor.handleFlagsChanged(try flags([]))
            XCTAssertEqual(editor.currentSelectionRect, original)
            initial.mouseDragged(with: drag)
            editor.mouseDragged(with: drag)
            XCTAssertEqual(initial.selectionRect, expected)
            XCTAssertEqual(editor.currentSelectionRect, expected)
        }
    }

    func testOnlyExistingFixedSizeSelectionMovesSnap() throws {
        let view = editingView(try source(), preset: .fixedSize(width: 120, height: 160, name: nil))
        view.mouseDown(with: try mouse(.leftMouseDown, 200, 260))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 237, 260))
        XCTAssertEqual(view.currentSelectionRect, CGRect(x: 180, y: 180, width: 120, height: 160))
        view.mouseUp(with: try mouse(.leftMouseUp, 237, 260))
        view.mouseDown(with: try mouse(.leftMouseDown, 380, 220))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 363, 220))
        XCTAssertEqual(view.currentSelectionRect, CGRect(x: 303, y: 140, width: 120, height: 160))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    func testLateWindowCandidatesAreOnlyAvailableOnTheNextPress() throws {
        let image = try makeImage()
        let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [1: (bounds, image)]))
        let source = try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: image))
        let view = initialView(source)
        defer { view.restoreCursorIfNeeded() }
        let down = try mouse(.leftMouseDown, 112, 200)
        let drag = try mouse(.leftMouseDragged, 297, 380)
        view.mouseDown(with: down)
        session.install(SelectionSnapWindows(selectable: [target]), excluding: [], on: [1])
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 297)
        view.mouseUp(with: try mouse(.leftMouseUp, 297, 380))
        view.mouseDown(with: down)
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 300)
        view.resetSelection()
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    func testOnlyTheMatchingSmartScreenshotFreezeCanSupplyTargets() throws {
        let image = try makeImage()
        XCTAssertNil(SelectionSnapSession(mode: .windowsAndContent, displays: [:]))
        let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [1: (bounds, image)]))
        XCTAssertNil(session.source(displayID: 1, bounds: bounds, image: try makeImage()))
        XCTAssertNil(session.source(displayID: 2, bounds: bounds, image: image))
        let recording = CaptureOverlayView(
            frame: bounds, settings: AppSettings(), safeAreaTopInset: 0,
            presetsDisabled: true, smartSelection: .recording
        )
        defer { recording.restoreCursorIfNeeded() }
        recording.snapSource = try source()
        recording.mouseDown(with: try mouse(.leftMouseDown, 112, 200))
        recording.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(recording.selectionRect.maxX, 297)
        XCTAssertTrue(recording.snapGuides.sides.isEmpty)
    }

    func testWindowClickAndMinimumAreaUseRawTravel() throws {
        let view = initialView(try source())
        defer { view.restoreCursorIfNeeded() }
        view.setWindowSnapCandidates([target])
        var commits: [CGRect] = []
        view.onSelectionComplete = { commits.append($0) }
        view.mouseDown(with: try mouse(.leftMouseDown, 320, 200))
        view.mouseUp(with: try mouse(.leftMouseUp, 323, 200))
        XCTAssertEqual(commits, [target.frame])
        view.mouseDown(with: try mouse(.leftMouseDown, 320, 200))
        view.mouseUp(with: try mouse(.leftMouseUp, 324, 200))
        view.mouseDown(with: try mouse(.leftMouseDown, 292, 200))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(view.selectionRect.width, 5)
        view.mouseUp(with: try mouse(.leftMouseUp, 297, 380))
        XCTAssertEqual(commits, [target.frame])
    }

    func testLaunchingModifiersDoNotInterfereWithFirstDragAndShiftKeepsItsConstraint() throws {
        let keys: NSEvent.ModifierFlags = [.shift, .option]
        let view = initialView(try source(launching: keys))
        defer { view.restoreCursorIfNeeded() }
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200, flags: keys))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380, flags: keys))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 188, height: 180))
        view.handleFlagsChanged(try flags([]))
        view.handleFlagsChanged(try flags(.shift))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 185, height: 185))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.handleFlagsChanged(try flags([]))
        XCTAssertEqual(view.selectionRect.maxX, 300)
        view.handleFlagsChanged(try flags(.option))
        XCTAssertEqual(view.selectionRect.maxX, 297)
    }

    func testPresetRatioKeepsItsConstraintNearWindowEdge() throws {
        let view = editingView(try source(), preset: .aspectRatio(width: 1, height: 1, name: nil))
        view.mouseDown(with: try mouse(.leftMouseDown, 420, 300))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 537, 410))
        XCTAssertEqual(view.currentSelectionRect, CGRect(x: 420, y: 300, width: 117, height: 117))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    func testRetinaEditorMovePreservesAnnotationAndHistoryOnOriginalPixels() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = CGDisplayBounds(screen.displayID)
        let image = try makeImage(size: screen.frame.size)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [screen.displayID: (display, image)]
        ))
        let window = WindowInfo(
            id: 73, title: "Editor", appName: "Example",
            frame: CGRect(x: display.minX + 420, y: display.maxY - 400, width: 200, height: 320)
        )
        session.install(SelectionSnapWindows(selectable: [window]), excluding: [], on: [screen.displayID])
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 300, height: 180),
            screen: screen, presets: [.freeform], activePreset: .freeform, frozenImage: image,
            snapSource: try XCTUnwrap(session.source(for: screen, image: image))
        )
        defer { toolbar.close() }
        toolbar.show()
        let view = try XCTUnwrap(toolbar.selectionOverlayView)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        let annotation = RectangleObject(rect: CGRect(x: 80, y: 60, width: 120, height: 80))
        let mask = PixelateObject(rect: CGRect(x: 240, y: 140, width: 64, height: 64))
        document.addObjects([annotation, mask])
        view.mouseDown(with: try mouse(.leftMouseDown, 250, 190))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 267, 190))
        XCTAssertEqual(view.currentSelectionRect, CGRect(x: 120, y: 100, width: 300, height: 180))
        XCTAssertEqual(view.snapGuides.sides, [.maxXEdge])
        XCTAssertEqual(annotation.rect.origin, CGPoint(x: 40, y: 60))
        XCTAssertEqual(mask.rect.origin, CGPoint(x: 200, y: 140))
        view.mouseUp(with: try mouse(.leftMouseUp, 267, 190))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        let cropped = try XCTUnwrap(toolbar.annotationOverlay?.session?.sourceImage)
        XCTAssertEqual(cropped.width, 600)
        XCTAssertEqual(cropped.height, 360)
        document.undo()
        XCTAssertTrue(document.objects.isEmpty)
        document.redo()
        let restored = try XCTUnwrap(document.objects.first as? RectangleObject)
        XCTAssertEqual(restored.rect.origin, CGPoint(x: 40, y: 60))
        let restoredMask = try XCTUnwrap(document.objects.last as? PixelateObject)
        XCTAssertEqual(restoredMask.rect.origin, CGPoint(x: 200, y: 140))
    }

    func testCyanGuideDrawsOnlyAtTheAlignedSideAndClearsImmediately() throws {
        let root = CALayer()
        root.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let guides = SelectionSnapGuides()
        guides.attach(to: root)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        func painted(_ x: Int) -> Bool {
            context.clear(root.bounds)
            root.render(in: context)
            let data = context.data!.assumingMemoryBound(to: UInt8.self)
            let i = 50 * 400 + x * 4
            return data[i + 1] > data[i] && data[i + 2] > data[i] && data[i + 3] > 100
        }
        guides.show([.maxXEdge], on: CGRect(x: 25, y: 25, width: 50, height: 50), scale: 1)
        XCTAssertTrue(painted(75))
        XCTAssertFalse(painted(25))
        guides.clear()
        XCTAssertFalse(painted(75))
    }

    func testContentPreparationIsScopedToOneDisplayAndNeverChangesAnActiveDrag() async throws {
        let first = try makeImage(divider: 300)
        let second = try makeImage(divider: 340)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windowsAndContent, displays: [1: (bounds, first), 2: (bounds.offsetBy(dx: -800, dy: 150), second)]
        ))
        let a = try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: first))
        let b = try XCTUnwrap(session.source(
            displayID: 2, bounds: bounds.offsetBy(dx: -800, dy: 150), image: second
        ))
        let firstJob = try XCTUnwrap(a.prepareForDrag())
        let secondJob = try XCTUnwrap(b.prepareForDrag())
        let view = initialView(b)
        defer { view.restoreCursorIfNeeded() }
        let down = try mouse(.leftMouseDown, 112, 200)
        let drag = try mouse(.leftMouseDragged, 337, 380)
        view.mouseDown(with: down)
        await firstJob.value
        await secondJob.value
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 337)
        view.mouseUp(with: try mouse(.leftMouseUp, 337, 380))
        view.mouseDown(with: down)
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(view.selectionRect.maxX, 297)
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 340)
        XCTAssertEqual(view.snapGuides.sides, [.maxXEdge])
        let geometry = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [2: (bounds, second)]))
        let geometrySource = try XCTUnwrap(geometry.source(displayID: 2, bounds: bounds, image: second))
        XCTAssertNil(geometrySource.prepareForDrag())
        let editor = editingView(geometrySource)
        editor.mouseDown(with: try mouse(.leftMouseDown, 200, 260))
        editor.mouseDragged(with: try mouse(.leftMouseDragged, 277, 260))
        XCTAssertEqual(editor.currentSelectionRect.maxX, 337)
    }

    private func draggedRightEdge(_ source: SelectionSnapSource) throws -> CGFloat {
        let rect = CGRect(x: 112, y: 200, width: 185, height: 180)
        var drag = SelectionSnapDrag(
            field: try XCTUnwrap(source.field), operation: .create, start: rect.origin, timestamp: 0, minimumSize: 5
        )
        return drag.update(
            rawRect: rect, pointer: CGPoint(x: rect.maxX, y: rect.maxY), timestamp: 0.5,
            bypassed: false, align: source.alignedForEditor
        ).rect.maxX
    }

    func testRearrangedDisplayCannotShiftFrozenWindowEdges() throws {
        let image = try makeImage()
        let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [1: (bounds, image)]))
        session.install(SelectionSnapWindows(selectable: [target]), excluding: [], on: [1])
        let moved = try XCTUnwrap(session.source(displayID: 1, bounds: bounds.offsetBy(dx: 100, dy: -50), image: image))
        XCTAssertEqual(moved.bounds, bounds)
        XCTAssertEqual(try draggedRightEdge(moved), 300)
        XCTAssertNil(session.source(displayID: 1, bounds: bounds.insetBy(dx: 50, dy: 0), image: image))
    }

    func testChangedResolutionOrRemovedDisplayCancelsFrozenSelectionBeforeHandoff() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let live = CGDisplayBounds(screen.displayID)
        for (id, frozen) in [(screen.displayID, live.insetBy(dx: -100, dy: -50)), (CGDirectDisplayID.max, live)] {
            let image = try makeImage(size: frozen.size)
            let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [id: (frozen, image)]))
            let source = try XCTUnwrap(session.source(displayID: id, bounds: frozen, image: image))
            let overlay = CaptureOverlayWindow(
                screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
                smartSelection: .screenshot, snapSource: source, displayID: id
            )
            defer { overlay.deactivate() }
            let view = try XCTUnwrap(overlay.contentView as? CaptureOverlayView)
            var cancelled = false
            overlay.onCancelled = { cancelled = true }
            overlay.onAreaSelected = { _, _ in XCTFail("A stale selection reached the capture destination") }
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            XCTAssertNil(source.field)
            view.onSelectionComplete?(CGRect(x: 0, y: 200, width: 300, height: 180))
            XCTAssertTrue(cancelled)
        }
    }

    func testTranslationUpdatesAdjacentDisplaysAndScaleChangeRetiresTheFreeze() throws {
        let first = try makeImage()
        let second = try makeImage()
        let right = bounds.offsetBy(dx: bounds.width, dy: 0)
        let original = SelectionDisplayLayout(bounds: [1: bounds, 2: right], scales: [1: 2, 2: 1])
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [1: (bounds, first), 2: (right, second)], layout: original
        ))
        let source = try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: first))
        var invalidations = 0
        session.onInvalidation = { invalidations += 1 }
        var moved = original
        moved.bounds[2] = bounds.offsetBy(dx: -bounds.width, dy: -100)
        session.updateLayout(moved)
        XCTAssertEqual(session.displayBounds, moved.bounds)
        XCTAssertNotNil(source.field)
        let other = try XCTUnwrap(session.source(displayID: 2, bounds: try XCTUnwrap(moved.bounds[2]), image: second))
        XCTAssertEqual(other.bounds, right)

        moved.scales[1] = 1
        session.updateLayout(moved)
        session.updateLayout(original)
        XCTAssertEqual(invalidations, 1)
        XCTAssertTrue(session.displayBounds.isEmpty)
        XCTAssertNil(source.field)
        XCTAssertNil(other.field)
        XCTAssertEqual(session.frozenSize(on: 1), bounds.size)
        XCTAssertEqual(session.frozenScale(on: 1), 2)
    }

    func testFrozenPinPreservesSourceWidthAndResetWithoutChangingOrdinaryPinSizing() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let sourceScale: CGFloat = screen.backingScaleFactor == 1 ? 2 : 1
        let anchor = CGRect(x: 120, y: 180, width: 240, height: 150)
        let image = try makeImage(size: CGSize(
            width: anchor.width * sourceScale / 2, height: anchor.height * sourceScale / 2
        ))
        let ordinary = PinnedScreenshotWindow(
            image: image, anchorRect: anchor, anchorScreen: screen, onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        let frozen = PinnedScreenshotWindow(
            image: image, anchorRect: anchor, anchorScreen: screen, sourcePixelScale: sourceScale,
            onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        defer {
            ordinary.close()
            frozen.close()
        }
        XCTAssertEqual(ordinary.baseDisplayWidth, CGFloat(image.width) / screen.backingScaleFactor)
        XCTAssertEqual(frozen.baseDisplayWidth, anchor.width)
        frozen.adjustScale(by: 1.5, animate: false)
        frozen.resetScale(animate: false)
        XCTAssertEqual(frozen.frame.width, anchor.width)
    }

    func testLateFreezeBackdropCannotStealDocumentClickOrHideItsEdge() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = CGDisplayBounds(screen.displayID)
        let image = try makeImage(size: display.size)
        let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [screen.displayID: (display, image)]))
        let source = try XCTUnwrap(session.source(for: screen, image: image))
        let document = NSWindow(contentRect: target.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let backdrop = CaptureFreezeWindow(screen: screen, image: image)
        document.isReleasedWhenClosed = false
        backdrop.isReleasedWhenClosed = false
        defer { document.close(); backdrop.close() }
        let front = WindowInfo(
            id: try XCTUnwrap(CGWindowID(exactly: backdrop.windowNumber)), title: "", appName: "Capso",
            frame: display, windowLayer: backdrop.level.rawValue
        )
        let behind = WindowInfo(
            id: try XCTUnwrap(CGWindowID(exactly: document.windowNumber)), title: "Document", appName: "Capso",
            frame: CGRect(x: display.minX + 300, y: display.maxY - 450, width: 240, height: 300)
        )
        let overlay = CaptureOverlayWindow(
            screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
            presetsDisabled: true, smartSelection: .screenshot, snapSource: source
        )
        defer { overlay.deactivate() }
        let controls = WindowInfo(
            id: try XCTUnwrap(CGWindowID(exactly: overlay.windowNumber)), title: "", appName: "Capso",
            frame: display, windowLayer: overlay.level.rawValue
        )
        session.install(SelectionSnapWindows(selectable: [controls, front, behind]), excluding: [], on: [screen.displayID])
        session.attach(to: [overlay])
        XCTAssertEqual(overlay.windowSnapCandidatesForTesting.map(\.id), [behind.id])
        let view = try XCTUnwrap(overlay.contentView as? CaptureOverlayView)
        var selected: CGRect?
        overlay.onAreaSelected = { rect, _ in selected = rect }
        view.mouseDown(with: try mouse(.leftMouseDown, 330, 300))
        view.mouseUp(with: try mouse(.leftMouseUp, 330, 300))
        XCTAssertEqual(selected, target.frame)
        XCTAssertEqual(try draggedRightEdge(source), 300)
    }

    func testRecordingBorderLeavesUnderlyingEdgeVisibleAndForeignPanelStillOccludesIt() throws {
        let border = RecordingBorderWindow(frame: bounds, screen: try XCTUnwrap(NSScreen.main))
        border.isReleasedWhenClosed = false
        defer { border.close() }
        let borderID = try XCTUnwrap(CGWindowID(exactly: border.windowNumber))
        XCTAssertEqual(border.sharingType, .none)
        for level in [border.level, OverlayWindowLevel.stageControls] {
            border.level = level
            for (id, expected) in [(borderID, CGFloat(300)), (CGWindowID.max, 297)] {
                let panel = WindowInfo(id: id, title: "", appName: "", frame: bounds, windowLayer: level.rawValue)
                XCTAssertEqual(try draggedRightEdge(source(windows: [panel, target])), expected)
            }
        }
    }

    func testClosedStagePanelDoesNotBlockLateTargetsAfterReselection() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let image = try makeImage(size: bounds.size)
        let session = try XCTUnwrap(SelectionSnapSession(mode: .windows, displays: [screen.displayID: (bounds, image)]))
        let stage = try autoreleasepool {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.sharingType = .none
            panel.level = OverlayWindowLevel.stageFrame
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            XCTAssertTrue(session.prepareForReselection())
            return WindowInfo(
                id: try XCTUnwrap(CGWindowID(exactly: panel.windowNumber)), title: "", appName: "",
                frame: bounds, windowLayer: panel.level.rawValue
            )
        }
        let document = WindowInfo(
            id: target.id, title: "", appName: "Editor",
            frame: CGRect(x: bounds.minX + 300, y: bounds.maxY - 450, width: 240, height: 300)
        )
        session.install(SelectionSnapWindows(selectable: [stage, document]), excluding: [], on: [screen.displayID])
        let source = try XCTUnwrap(session.source(for: screen, image: image))
        XCTAssertEqual(try draggedRightEdge(source), 300)
    }

    func testRecordingPreservesWindowClickWhenOnlyMouseUpMovesFourPoints() throws {
        let view = CaptureOverlayView(
            frame: bounds, settings: AppSettings(), safeAreaTopInset: 0,
            presetsDisabled: true, smartSelection: .recording
        )
        defer { view.restoreCursorIfNeeded() }
        var selectedID: CGWindowID?
        view.setWindowSnapCandidates([target])
        view.onWindowSelected = { selectedID = $0 }
        view.mouseDown(with: try mouse(.leftMouseDown, 320, 200))
        view.mouseUp(with: try mouse(.leftMouseUp, 324, 200))
        XCTAssertEqual(selectedID, target.id)
    }

    func testExternalNudgeClearsTheOldLockWithoutRestoringItOnRelease() throws {
        let view = editingView(try source())
        view.mouseDown(with: try mouse(.leftMouseDown, 200, 260))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 237, 260))
        XCTAssertEqual(view.snapGuides.sides, [.maxXEdge])
        let nudged = view.currentSelectionRect.offsetBy(dx: 1, dy: 0)
        view.setSelectionRect(nudged)
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.handleFlagsChanged(try flags(.option))
        view.mouseUp(with: try mouse(.leftMouseUp, 237, 260))
        XCTAssertEqual(view.currentSelectionRect, nudged)
    }

    func testFractionalPixelMustSurviveBothTheQuickCropAndEditorGrid() async throws {
        let edge = CGFloat(302) / 1.5
        let image = try makeImage(divider: edge, scale: 1.5)
        let imageSize = CGSize(width: image.width, height: image.height)
        let candidate = WindowInfo(
            id: 77, title: "Fractional", appName: "Example",
            frame: CGRect(x: edge - 200, y: 150, width: 200, height: 300)
        )
        let host = RetinaWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        for mode in [SelectionSnappingMode.windows, .windowsAndContent] {
            let session = try XCTUnwrap(SelectionSnapSession(mode: mode, displays: [1: (bounds, image)]))
            let windows = mode == .windows ? [candidate] : []
            session.install(SelectionSnapWindows(selectable: windows), excluding: [], on: [1])
            let source = try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: image))
            await source.prepareForDrag()?.value
            for forward in [true, false] {
                let view = initialView(source)
                host.contentView = view
                defer { view.restoreCursorIfNeeded(); host.contentView = nil }
                var committed: CGRect?
                view.onSelectionComplete = { committed = $0 }
                let end: CGFloat = forward ? 198 : 204
                let side: CGRectEdge = forward ? .maxXEdge : .minXEdge
                view.mouseDown(with: try mouse(.leftMouseDown, forward ? 100 : 420, 200))
                view.mouseDragged(with: try mouse(.leftMouseDragged, end, 447))
                let preview = view.selectionRect
                XCTAssertEqual(view.snapGuides.sides, mode == .windows && forward ? [side, .maxYEdge] : [side])
                XCTAssertEqual(forward ? preview.maxX : preview.minX, edge, accuracy: 1e-6)
                XCTAssertEqual(preview.maxY, mode == .windows && forward ? 450 : 447)
                view.mouseUp(with: try mouse(.leftMouseUp, end, 447))
                let quick = try XCTUnwrap(committed)
                XCTAssertEqual(quick, preview)
                for rect in [quick, source.alignedForEditor(quick)] {
                    let crop = CaptureDisplayGeometry.frozenImageCropRect(
                        screenLocalRect: rect, screenSize: bounds.size, imageSize: imageSize
                    )
                    XCTAssertEqual(forward ? crop.maxX : crop.minX, 302)
                    let cut = try XCTUnwrap(image.cropping(to: crop))
                    let x = forward ? cut.width - 1 : 0
                    let sample = try XCTUnwrap(CaptureMagnifier.samplePixel(in: cut, x: x, y: cut.height / 2))
                    XCTAssertEqual(sample.r, forward ? 0 : 255)
                }
            }
        }
    }

    func testSnappedReticleFollowsAlignedPreviewOnBothAxes() throws {
        let view = initialView(try source())
        defer { view.restoreCursorIfNeeded() }
        view.mouseDown(with: try mouse(.leftMouseDown, 100, 200))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380.32))
        let preview = view.selectionRect
        XCTAssertEqual(view.reticleLayer.position, CGPoint(x: preview.maxX, y: preview.maxY))
    }

    func testTouchingTopOrRightEdgeKeepsBothSnapGuidesAndCommitsThePreview() throws {
        let source = try source()
        let cases: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(297, 600, 300, 600), (800, 447, 800, 450)]
        for (x, y, right, top) in cases {
            let initial = initialView(source)
            defer { initial.restoreCursorIfNeeded() }
            let editor = editingView(source)
            var captured: CGRect?
            var edited: CGRect?
            initial.onSelectionComplete = { captured = $0 }
            editor.onSelectionChanged = { edited = $0 }
            let expected = CGRect(x: 112, y: 200, width: right - 112, height: top - 200)
            for view in [initial as NSView, editor] {
                view.mouseDown(with: try mouse(.leftMouseDown, 112, 200))
                view.mouseDragged(with: try mouse(.leftMouseDragged, min(x, 799), min(y, 599)))
                view.mouseDragged(with: try mouse(.leftMouseDragged, x, y))
            }
            XCTAssertEqual(initial.selectionRect, expected)
            XCTAssertEqual(editor.currentSelectionRect, expected)
            XCTAssertEqual(initial.snapGuides.sides, [.maxXEdge, .maxYEdge])
            XCTAssertEqual(editor.snapGuides.sides, [.maxXEdge, .maxYEdge])
            let up = try mouse(.leftMouseUp, x, y)
            initial.mouseUp(with: up)
            editor.mouseUp(with: up)
            XCTAssertEqual(captured, expected)
            XCTAssertEqual(edited, expected)
        }
    }

    func testASeamOwnedByTheAdjacentDisplayClearsTheLock() throws {
        let image = try makeImage()
        // Quartz's origin is at the top left. The screen below starts at local y = 0 in AppKit.
        let frame = bounds.offsetBy(dx: -800, dy: -120)
        let right = frame.offsetBy(dx: frame.width, dy: 0)
        let below = frame.offsetBy(dx: 0, dy: frame.height)
        let window = WindowInfo(
            id: target.id, title: "Test", appName: "Test",
            frame: target.frame.offsetBy(dx: frame.minX, dy: frame.minY)
        )
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [1: (frame, image), 2: (right, image), 3: (below, image)]
        ))
        session.install(SelectionSnapWindows(selectable: [window]), excluding: [], on: [1])
        let source = try XCTUnwrap(session.source(displayID: 1, bounds: frame, image: image))
        for end in [CGPoint(x: 800, y: 447), CGPoint(x: 297, y: 0)] {
            let initial = initialView(source)
            defer { initial.restoreCursorIfNeeded() }
            let editor = editingView(source)
            let views = [initial as NSView, editor]
            for view in views {
                view.mouseDown(with: try mouse(.leftMouseDown, 112, 500))
                view.mouseDragged(with: try mouse(.leftMouseDragged, min(end.x, 799), max(end.y, 1)))
            }
            XCTAssertEqual(initial.snapGuides.sides.count, 2)
            XCTAssertEqual(editor.snapGuides.sides.count, 2)
            for view in views {
                view.mouseDragged(with: try mouse(.leftMouseDragged, end.x, end.y))
            }
            XCTAssertTrue(initial.snapGuides.sides.isEmpty)
            XCTAssertTrue(editor.snapGuides.sides.isEmpty)
            let raw = CGRect(x: 112, y: end.y, width: end.x - 112, height: 500 - end.y)
            XCTAssertEqual(initial.selectionRect, raw)
            XCTAssertEqual(editor.currentSelectionRect, raw)
        }
    }

    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    func testInitialSnapAndReleasePreserveTheFreeDragPixelsOnEveryOtherEdge() throws {
        let host = RetinaWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let source = try source()
        let imageSize = CGSize(width: 1600, height: 1200)
        for forward in [true, false] {
            let view = initialView(source)
            host.contentView = view
            defer { view.restoreCursorIfNeeded(); host.contentView = nil }
            let anchor: CGFloat = forward ? 112.5 : 420.5
            let direction: CGFloat = forward ? 1 : -1
            let side: CGRectEdge = forward ? .maxXEdge : .minXEdge
            var committed: CGRect?
            view.onSelectionComplete = { committed = $0 }
            view.mouseDown(with: try mouse(.leftMouseDown, anchor, 200.5))
            func check(_ expected: CGFloat, locked: Bool) {
                let rect = view.selectionRect
                XCTAssertEqual(view.snapGuides.sides, locked ? [side] : [])
                XCTAssertEqual(forward ? rect.minX : rect.maxX, anchor)
                XCTAssertEqual(forward ? rect.maxX : rect.minX, expected)
                XCTAssertEqual(rect.minY, 200.5)
                XCTAssertEqual(rect.maxY, 380.5)
                for output in [rect, source.alignedForEditor(rect)] {
                    let crop = CaptureDisplayGeometry.frozenImageCropRect(
                        screenLocalRect: output, screenSize: bounds.size, imageSize: imageSize
                    )
                    XCTAssertEqual(forward ? crop.maxX : crop.minX, expected * 2)
                }
            }
            for (raw, expected) in [(-5, -5), (-3, 0), (5, 0), (6, 3), (7, 5), (8, 8)] {
                let end = 300 + direction * CGFloat(raw)
                view.mouseDragged(with: try mouse(.leftMouseDragged, end, 380.5))
                check(300 + direction * CGFloat(expected), locked: expected == 0)
                if raw == -3 {
                    view.handleFlagsChanged(try flags(.option))
                    check(end, locked: false)
                    view.handleFlagsChanged(try flags([]))
                    check(300, locked: true)
                }
            }
            view.mouseUp(with: try mouse(.leftMouseUp, 300 + direction * 8, 380.5))
            XCTAssertEqual(committed, view.selectionRect)
        }
    }

    func testEasedReleaseHasTheSameSourcePixelsInPreviewQuickCaptureAndEditor() throws {
        let host = RetinaWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let cases: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            // Frozen image scale, raw pointer, anchored side, released edge in source pixels.
            (2, 306, 112, 606), (2, 307, 112, 610), (2, 294, 420, 594), (2, 293, 420, 590),
            (1.5, 306, 112, 454), (1.5, 307, 112, 458), (1.5, 294, 420, 446), (1.5, 293, 420, 442)
        ]
        for (scale, end, anchor, expected) in cases {
            let imageSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let source = try source(scale: scale)
            let view = initialView(source)
            host.contentView = view
            defer {
                view.restoreCursorIfNeeded()
                host.contentView = nil
            }
            var committed: CGRect?
            view.onSelectionComplete = { committed = $0 }
            let forward = end > anchor
            let y: CGFloat = forward ? 380 : 447
            view.mouseDown(with: try mouse(.leftMouseDown, anchor, 200))
            view.mouseDragged(with: try mouse(.leftMouseDragged, forward ? 297 : 303, y))
            XCTAssertTrue(view.snapGuides.sides.contains(forward ? .maxXEdge : .minXEdge))
            view.mouseDragged(with: try mouse(.leftMouseDragged, end, y))
            let preview = view.selectionRect
            XCTAssertEqual(view.snapGuides.sides, forward ? [] : [.maxYEdge])
            XCTAssertEqual((forward ? preview.maxX : preview.minX) * scale, expected, accuracy: 1e-6)
            XCTAssertEqual(view.reticleLayer.position.x * scale, expected, accuracy: 1e-6)
            XCTAssertEqual(view.selectionFrameLayer.frame.midX, preview.midX, accuracy: 1e-6)
            view.mouseUp(with: try mouse(.leftMouseUp, end, y))
            let quick = try XCTUnwrap(committed)
            XCTAssertEqual(quick, preview)
            func crop(_ rect: CGRect) -> CGRect {
                CaptureDisplayGeometry.frozenImageCropRect(
                    screenLocalRect: rect, screenSize: bounds.size, imageSize: imageSize
                )
            }
            let pixels = crop(quick)
            XCTAssertEqual(pixels, crop(source.alignedForEditor(quick)))
            XCTAssertEqual(forward ? pixels.maxX : pixels.minX, expected)
            XCTAssertEqual(forward ? pixels.minX : pixels.maxX, anchor * scale)
        }
    }

    func testCenterLockUsesEffectiveModifiersAfterRepressingShift() throws {
        let launch: NSEvent.ModifierFlags = [.option, .shift]
        let suite = "SelectionCenterLock.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        func key(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: "C", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
            ))
        }

        let initial = initialView(try source(launching: launch), settings: settings)
        defer { initial.restoreCursorIfNeeded() }
        let editor = editingView(try source(launching: launch))
        for view in [initial as NSView, editor] {
            view.flagsChanged(with: try flags(.option))
            view.flagsChanged(with: try flags(launch))
            view.mouseDown(with: try mouse(.leftMouseDown, 350, 280, flags: launch))
            view.mouseDragged(with: try mouse(.leftMouseDragged, 430, 320, flags: launch))
        }
        for handle in [initial.handleCenterLockKeyEvent, editor.handleCenterLockKeyEvent] {
            XCTAssertFalse(try handle(key(.keyDown, launch.union(.command))))
            XCTAssertFalse(try handle(key(.keyDown, launch.union(.control))))
            XCTAssertTrue(try handle(key(.keyDown, launch)))
        }
        let centered = CGRect(x: 270, y: 200, width: 160, height: 160)
        XCTAssertEqual(initial.selectionRect, centered)
        XCTAssertEqual(editor.currentSelectionRect, centered)
        for view in [initial as NSView, editor] {
            view.keyUp(with: try key(.keyUp, launch))
            view.flagsChanged(with: try flags(.shift))
            view.flagsChanged(with: try flags(launch))
        }
        XCTAssertFalse(initial.handleCenterLockKeyEvent(try key(.keyDown, launch)))
        XCTAssertFalse(editor.handleCenterLockKeyEvent(try key(.keyDown, launch)))
        let corner = CGRect(x: 350, y: 280, width: 80, height: 80)
        XCTAssertEqual(initial.selectionRect, corner)
        XCTAssertEqual(editor.currentSelectionRect, corner)
    }

    func testLeavingTheActiveDisplayDropsTheWindowLockInBothStages() throws {
        let nearEdge = WindowInfo(
            id: 89, title: "Example", appName: "Example",
            frame: CGRect(x: 500, y: 150, width: 298, height: 300)
        )
        let source = try source(windows: [nearEdge])
        let initial = initialView(source)
        defer { initial.restoreCursorIfNeeded() }
        let editor = editingView(source)
        for view in [initial as NSView, editor] {
            view.mouseDown(with: try mouse(.leftMouseDown, 420, 200))
            view.mouseDragged(with: try mouse(.leftMouseDragged, 795, 380))
        }
        XCTAssertEqual(initial.selectionRect.maxX, 798)
        XCTAssertEqual(editor.currentSelectionRect.maxX, 798)
        for view in [initial as NSView, editor] {
            view.mouseDragged(with: try mouse(.leftMouseDragged, 820, 380))
        }
        XCTAssertEqual(initial.selectionRect.maxX, 800)
        XCTAssertEqual(editor.currentSelectionRect.maxX, 800)
        XCTAssertTrue(initial.snapGuides.sides.isEmpty)
        XCTAssertTrue(editor.snapGuides.sides.isEmpty)
    }

    func testDisabledSnappingStillFiltersInheritedShortcutModifiers() throws {
        let image = try makeImage()
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .off, displays: [1: (bounds, image)],
            modifiers: SelectionDragModifiers(launchedWith: [.shift, .option])
        ))
        session.install(SelectionSnapWindows(selectable: [target]), excluding: [], on: [1])
        let source = try XCTUnwrap(session.source(displayID: 1, bounds: bounds, image: image))
        XCTAssertNil(source.prepareForDrag())
        let view = initialView(source)
        defer { view.restoreCursorIfNeeded() }
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200, flags: [.shift, .option]))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380, flags: [.shift, .option]))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 185, height: 180))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
    }

    func testShortcutReleaseDuringFreezeAndRepressAreNotInherited() throws {
        let tracker = SelectionDragModifiers(launchedWith: [.option, .shift])
        var local: ((NSEvent) -> NSEvent?)?
        var global: ((NSEvent) -> Void)?
        var removed = [Int]()
        tracker.observeLaunch(using: EventMonitorRegistrar(
            addGlobal: { mask, handler in
                XCTAssertEqual(mask, .flagsChanged)
                global = handler
                return 1
            },
            addLocal: { mask, handler in
                XCTAssertEqual(mask, .flagsChanged)
                local = handler
                return 2
            },
            remove: { if let token = $0 as? Int { removed.append(token) } }
        ))
        let release = try flags(.shift)
        XCTAssertTrue(local?(release) === release)
        global?(try flags(.option))
        tracker.finishLaunch(with: [.option, .shift])
        XCTAssertEqual(removed.sorted(), [1, 2])
        XCTAssertEqual(tracker.effective([.option, .shift, .command]), [.option, .shift, .command])
    }

    func testLateWindowListBindsOnlyToCurrentReselectionAndKeepsTheActiveGestureStable() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = CGDisplayBounds(screen.displayID)
        let image = try makeImage(size: display.size)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [screen.displayID: (display, image)]
        ))
        func makeWindow() -> CaptureOverlayWindow {
            CaptureOverlayWindow(
                screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
                presetsDisabled: true, smartSelection: .screenshot,
                snapSource: session.source(for: screen, image: image)
            )
        }
        let old = makeWindow()
        let replacement = makeWindow()
        defer {
            old.deactivate()
            replacement.deactivate()
        }
        session.attach(to: [old])
        old.activate(mode: .area, makeKey: false)
        session.attach(to: [replacement])
        replacement.activate(mode: .area, makeKey: false)
        let view = try XCTUnwrap(replacement.contentView as? CaptureOverlayView)
        let down = try mouse(.leftMouseDown, 112, 200)
        let drag = try mouse(.leftMouseDragged, 297, 380)
        view.mouseDown(with: down)
        let window = WindowInfo(
            id: 80, title: "Example", appName: "Example",
            frame: CGRect(x: display.minX + 300, y: display.maxY - 450, width: 240, height: 300)
        )
        session.install(SelectionSnapWindows(selectable: [target, window]), excluding: [target.id], on: [screen.displayID])
        XCTAssertTrue(old.windowSnapCandidatesForTesting.isEmpty)
        XCTAssertEqual(replacement.windowSnapCandidatesForTesting.map(\.id), [window.id])
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 297)
        view.resetSelection()
        view.mouseDown(with: down)
        view.mouseDragged(with: drag)
        XCTAssertEqual(view.selectionRect.maxX, 300)
    }

    func testInitialReleaseKeepsThePreviewUnlessThePointerMoved() throws {
        let view = initialView(try source())
        defer { view.restoreCursorIfNeeded() }
        var committed: CGRect?
        view.onSelectionComplete = { committed = $0 }
        let down = try mouse(.leftMouseDown, 112, 200)
        let drag = try mouse(.leftMouseDragged, 297, 380)
        view.mouseDown(with: down)
        view.mouseDragged(with: drag)
        let preview = view.selectionRect
        view.mouseUp(with: try mouse(.leftMouseUp, 297, 380, flags: .option))
        XCTAssertEqual(committed, preview)
        view.resetSelection()
        view.mouseDown(with: down)
        view.mouseDragged(with: drag)
        view.mouseUp(with: try mouse(.leftMouseUp, 313, 380))
        XCTAssertEqual(committed?.maxX, 313)
    }

    func testReleaseCanRetainButCannotAcquireAnUnpreviewedTarget() throws {
        let view = initialView(try source())
        defer { view.restoreCursorIfNeeded() }
        var committed: CGRect?
        view.onSelectionComplete = { committed = $0 }
        let down = try mouse(.leftMouseDown, 112, 200)
        view.mouseDown(with: down)
        view.mouseDragged(with: try mouse(.leftMouseDragged, 295, 380))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.mouseUp(with: try mouse(.leftMouseUp, 297, 380))
        XCTAssertEqual(committed?.maxX, 297)
        view.resetSelection()
        view.mouseDown(with: down)
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        view.mouseUp(with: try mouse(.leftMouseUp, 299, 380))
        XCTAssertEqual(committed?.maxX, 300)
    }

    func testAlreadyOpenOverlayKeepsFrozenCoordinatesOnScreenRearrangement() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let live = CGDisplayBounds(screen.displayID)
        let frozen = live.offsetBy(dx: -100, dy: 0)
        let image = try makeImage(size: live.size)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [screen.displayID: (frozen, image)]
        ))
        let candidate = WindowInfo(
            id: 100, title: "Example", appName: "Example",
            frame: CGRect(x: frozen.minX + 300, y: frozen.maxY - 450, width: 240, height: 300)
        )
        session.install(SelectionSnapWindows(selectable: [candidate]), excluding: [], on: [screen.displayID])
        let overlay = CaptureOverlayWindow(
            screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
            presetsDisabled: true, smartSelection: .screenshot,
            snapSource: session.source(displayID: screen.displayID, bounds: frozen, image: image)
        )
        defer { overlay.deactivate() }
        session.attach(to: [overlay])
        let view = try XCTUnwrap(overlay.contentView as? CaptureOverlayView)
        var committed: CGRect?
        overlay.onAreaSelected = { rect, _ in committed = rect }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        view.mouseMoved(with: try mouse(.mouseMoved, 490, 220))
        XCTAssertFalse(view.windowHighlightsContainerLayer.isHidden)
        view.mouseDown(with: try mouse(.leftMouseDown, 490, 220))
        view.mouseUp(with: try mouse(.leftMouseUp, 490, 220))
        XCTAssertEqual(committed, CGRect(x: 300, y: 150, width: 240, height: 300))
        view.resetSelection()
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(view.selectionRect.maxX, 300)
    }

    func testMissingFreezeKeepsFreeFormUntilShortcutKeysAreReleased() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let launch = SelectionDragModifiers(launchedWith: [.shift, .option])
        let overlay = CaptureOverlayWindow(
            screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
            presetsDisabled: true, smartSelection: .screenshot, launchModifiers: launch
        )
        defer { overlay.deactivate() }
        let view = try XCTUnwrap(overlay.contentView as? CaptureOverlayView)
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200, flags: [.shift, .option]))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380, flags: [.shift, .option]))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 185, height: 180))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.handleFlagsChanged(try flags([]))
        view.handleFlagsChanged(try flags(.shift))
        XCTAssertEqual(view.selectionRect.width, view.selectionRect.height)
    }

    func testReselectionAddsOnlyTheMissingScreenEvenWhenItsWindowsArriveFirst() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = CGDisplayBounds(screen.displayID)
        let firstID = CGDirectDisplayID.max
        let firstImage = try makeImage()
        let secondImage = try makeImage(size: display.size)
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windows, displays: [firstID: (bounds, firstImage)]
        ))
        let first = try XCTUnwrap(session.source(displayID: firstID, bounds: bounds, image: firstImage))
        session.addDisplays([screen.displayID: (display, secondImage)])
        let second = try XCTUnwrap(session.source(for: screen, image: secondImage))
        let window = WindowInfo(
            id: 100, title: "Supplement", appName: "Example",
            frame: CGRect(x: display.minX + 400, y: display.maxY - 450, width: 240, height: 300)
        )
        session.install(SelectionSnapWindows(selectable: [window]), excluding: [], on: [screen.displayID])
        let overlay = CaptureOverlayWindow(
            screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
            presetsDisabled: true, smartSelection: .screenshot, snapSource: second
        )
        defer { overlay.deactivate() }
        session.attach(to: [overlay])
        session.install(SelectionSnapWindows(selectable: [target]), excluding: [], on: [firstID])
        XCTAssertEqual(overlay.windowSnapCandidatesForTesting.map(\.id), [window.id])
        let view = try XCTUnwrap(overlay.contentView as? CaptureOverlayView)
        var committed: CGRect?
        view.onSelectionComplete = { committed = $0 }
        view.mouseDown(with: try mouse(.leftMouseDown, 490, 220))
        view.mouseUp(with: try mouse(.leftMouseUp, 490, 220))
        XCTAssertEqual(committed, CGRect(x: 400, y: 150, width: 240, height: 300))
        view.resetSelection()
        let down = try mouse(.leftMouseDown, 112, 200)
        view.mouseDown(with: down)
        view.mouseDragged(with: try mouse(.leftMouseDragged, 397, 380))
        XCTAssertEqual(view.selectionRect.maxX, 400)

        let original = initialView(first)
        defer { original.restoreCursorIfNeeded() }
        original.mouseDown(with: down)
        original.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(original.selectionRect.maxX, 300)
    }

    func testStillUnavailableScreenKeepsClickAndLaunchKeysButHasNoDragTargets() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = CGDisplayBounds(screen.displayID)
        let id = CGDirectDisplayID.max
        let image = try makeImage()
        let session = try XCTUnwrap(SelectionSnapSession(
            mode: .windowsAndContent, displays: [id: (bounds, image)],
            modifiers: SelectionDragModifiers(launchedWith: [.shift, .option])
        ))
        session.install(SelectionSnapWindows(selectable: [target]), excluding: [], on: [id])
        let live = CaptureOverlayWindow(
            screen: screen, settings: AppSettings(), handlesGlobalKeyEvents: false,
            presetsDisabled: true, smartSelection: .screenshot, launchModifiers: session.modifiers
        )
        defer { live.deactivate() }
        session.attach(to: [live])
        live.activate(mode: .area, makeKey: false)
        let window = WindowInfo(
            id: 100, title: "Live", appName: "Example",
            frame: CGRect(x: display.minX + 400, y: display.maxY - 450, width: 240, height: 300)
        )
        session.install(
            SelectionSnapWindows(selectable: [target, window]), excluding: [target.id], on: [], liveOverlays: [live]
        )
        XCTAssertEqual(live.windowSnapCandidatesForTesting.map(\.id), [window.id])
        let view = try XCTUnwrap(live.contentView as? CaptureOverlayView)
        var committed: CGRect?
        view.onSelectionComplete = { committed = $0 }
        let held: NSEvent.ModifierFlags = [.shift, .option]
        view.mouseDown(with: try mouse(.leftMouseDown, 490, 220, flags: held))
        view.mouseUp(with: try mouse(.leftMouseUp, 490, 220, flags: held))
        XCTAssertEqual(committed, CGRect(x: 400, y: 150, width: 240, height: 300))
        view.resetSelection()
        view.mouseDown(with: try mouse(.leftMouseDown, 112, 200, flags: held))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 397, 380, flags: held))
        XCTAssertEqual(view.selectionRect, CGRect(x: 112, y: 200, width: 285, height: 180))
        XCTAssertTrue(view.snapGuides.sides.isEmpty)
        view.handleFlagsChanged(try flags([]))
        view.handleFlagsChanged(try flags(.shift))
        XCTAssertEqual(view.selectionRect.width, view.selectionRect.height)
        view.handleFlagsChanged(try flags([]))

        let original = initialView(try XCTUnwrap(session.source(displayID: id, bounds: bounds, image: image)))
        defer { original.restoreCursorIfNeeded() }
        original.mouseDown(with: try mouse(.leftMouseDown, 112, 200))
        original.mouseDragged(with: try mouse(.leftMouseDragged, 297, 380))
        XCTAssertEqual(original.selectionRect.maxX, 300)
    }
}
