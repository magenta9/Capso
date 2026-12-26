import AnnotationKit
import AppKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class CapturePixelRulerTests: XCTestCase {
    func testSelectingAndCancellingExistingRulersPreserveRedoAndOriginalGeometry() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        session.selectSubtool(.ruler)
        try settle(window) { canvas.currentTool == .ruler }
        let doc = session.document
        let start = CGPoint(x: 60, y: 72)
        let end = CGPoint(x: 160, y: 72)
        try drawRuler(from: start, to: end, on: canvas)
        let object = try XCTUnwrap(doc.selectedObject as? RulerObject)
        session.confirmRuler()
        try drawRuler(from: CGPoint(x: 60, y: 140), to: CGPoint(x: 160, y: 140), on: canvas)
        doc.undo()
        session.markChanged()
        let center = CGPoint(x: 110, y: 72)
        try mouse(.leftMouseDown, at: center, on: canvas)
        try mouse(.leftMouseUp, at: center, on: canvas)
        XCTAssertTrue(doc.canRedo)
        XCTAssertEqual(doc.selectedObjectID, object.id)

        for origin in [center, end] {
            try mouse(.leftMouseDown, at: origin, on: canvas)
            try mouse(.leftMouseDragged, at: CGPoint(x: 214, y: 105), on: canvas)
            XCTAssertEqual(object.start, start)
            XCTAssertEqual(object.end, end)
            XCTAssertNil(toolbar.handleKeyboardEvent(try key("\u{1b}", code: 53, in: window)))
            try mouse(.leftMouseDragged, at: CGPoint(x: 218, y: 110), on: canvas)
            try mouse(.leftMouseUp, at: CGPoint(x: 218, y: 110), on: canvas)
            XCTAssertTrue(doc.canRedo)
            XCTAssertEqual(doc.selectedObjectID, object.id)
            XCTAssertEqual(object.start, start)
            XCTAssertEqual(object.end, end)
        }
        doc.redo()
        XCTAssertEqual(doc.objects.count, 2)
    }

    func testClickingAPartiallyCroppedEndpointPreservesLengthAndRedoEvenAfterJitter() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        session.switchTool(.ruler)
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 1 }
        let doc = session.document
        let mark = RulerObject(
            start: CGPoint(x: -1, y: 84), end: CGPoint(x: 79, y: 84),
            pixelsPerPoint: 1, unit: .pixels, imageSize: doc.imageSize
        )
        doc.addObject(mark)
        doc.addObject(RectangleObject(rect: CGRect(x: 95, y: 95, width: 20, height: 20)))
        doc.undo()
        session.markChanged()
        let point = CGPoint(x: 5, y: 84)
        for drag in [0, 1, 40] {
            try mouse(.leftMouseDown, at: point, on: canvas)
            if drag > 0 { try mouse(.leftMouseDragged, at: CGPoint(x: 5 + drag, y: 84), on: canvas) }
            let release = drag == 1 ? CGPoint(x: 6, y: 84) : point
            try mouse(.leftMouseUp, at: release, on: canvas)
            XCTAssertEqual(doc.selectedObjectID, mark.id)
            XCTAssertEqual(mark.start, CGPoint(x: -1, y: 84))
            XCTAssertEqual(mark.reading, "80 px")
            XCTAssertTrue(doc.canRedo)
        }
        doc.redo()
        XCTAssertEqual(doc.objects.count, 2)
    }

    func testAutoDirectionSurvivesKeepingAnAutomaticReadingAndMeasuringAgain() throws {
        let session = AllInOneAnnotationSession(sourceImage: try referenceImage(), displayScale: 1, initialTool: .ruler)
        let ruler = session.ruler
        ruler.setAxis(.automatic)
        ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertEqual(ruler.reading, "32 px")
        session.confirmRuler()
        XCTAssertEqual(ruler.axis, .automatic)
        session.switchTool(.ruler)
        ruler.hover(at: CGPoint(x: 45, y: 70))
        XCTAssertEqual(ruler.axis, .automatic)
        XCTAssertEqual(ruler.reading, "72 px")
    }

    func testRulerBehindARedactionIsNotSelectableAtAnyZoom() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let doc = session.document
        let mark = RulerObject(
            start: CGPoint(x: 120, y: 100), end: CGPoint(x: 200, y: 100),
            pixelsPerPoint: 1, unit: .pixels, imageSize: doc.imageSize
        )
        doc.addObject(mark)
        doc.addObject(PixelateObject(rect: CGRect(x: 96, y: 52, width: 128, height: 88), mode: .solid))
        session.switchTool(.ruler)
        let center = CGPoint(x: 160, y: 100)
        for zoom in [1, 2] {
            session.canvasGeometry.zoomRuler(to: CGFloat(zoom))
            try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == CGFloat(zoom) }
            try mouse(.leftMouseDown, at: center, on: canvas)
            try mouse(.leftMouseUp, at: center, on: canvas)
            XCTAssertNil(doc.selectedObjectID)
            XCTAssertNil(session.ruler.reading)
            XCTAssertEqual(doc.objects.count, 2)
        }
    }

    func testManualGestureStaysManualWhenReturningToOriginAndUsesUnclippedDirection() throws {
        let session = AllInOneAnnotationSession(sourceImage: try referenceImage(), displayScale: 1, initialTool: .ruler)
        let ruler = session.ruler
        let point = CGPoint(x: 90, y: 70)
        ruler.begin(at: point)
        XCTAssertEqual(ruler.reading, "48 px")
        ruler.drag(to: CGPoint(x: 102, y: 70))
        ruler.finish(at: point)
        XCTAssertTrue(session.document.objects.isEmpty)
        XCTAssertTrue(ruler.needsManualMeasurement)
        ruler.setAxis(.automatic)
        let start = CGPoint(x: 236, y: 110)
        ruler.begin(at: start)
        ruler.finish(at: CGPoint(x: 294, y: 120))
        let mark = try XCTUnwrap(session.document.objects.last as? RulerObject)
        XCTAssertEqual(mark.end, CGPoint(x: 240, y: 110))
    }

    func testRecropRefreshesEdgeStateAndReleasesAnExcludedMarkWithoutDeletingIt() throws {
        let size = CGSize(width: 120, height: 160)
        let session = AllInOneAnnotationSession(sourceImage: try image(size: size), displayScale: 1, initialTool: .ruler)
        session.ruler.begin(at: CGPoint(x: 60, y: 80))
        session.ruler.finish(at: CGPoint(x: 120, y: 80))
        session.markChanged()
        XCTAssertTrue(session.ruler.reachesImageEdge)
        session.replaceSourceImage(try image(size: CGSize(width: 140, height: 160)), displayScale: 1)
        XCTAssertFalse(session.ruler.reachesImageEdge)
        session.replaceSourceImage(try image(size: size), displayScale: 1)
        XCTAssertTrue(session.ruler.reachesImageEdge)
        session.replaceSourceImage(try image(size: CGSize(width: 40, height: 100)), displayScale: 1)
        XCTAssertNil(session.document.selectedObject)
        XCTAssertNil(session.ruler.reading)
        XCTAssertEqual(session.document.objects.count, 1)
        session.replaceSourceImage(try image(size: size), displayScale: 1)
        XCTAssertFalse(try XCTUnwrap(session.document.objects.first).bounds.isNull)
    }

    func testAutomaticAxisIgnoresDifferencesHiddenByRedactions() throws {
        for hiddenEdge in [false, true] {
            let source = try image(size: CGSize(width: 100, height: 100)) { ctx in
                ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                ctx.fill(CGRect(x: 40, y: 48, width: 20, height: 30))
                if hiddenEdge {
                    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                    ctx.fill(CGRect(x: 48, y: 60, width: 4, height: 8))
                }
            }
            let session = AllInOneAnnotationSession(sourceImage: source, displayScale: 1, initialTool: .ruler)
            session.document.addObject(PixelateObject(rect: CGRect(x: 47, y: 59, width: 7, height: 10), mode: .solid))
            session.document.clearSelection()
            session.markChanged()
            session.ruler.setAxis(.automatic)
            session.ruler.hover(at: CGPoint(x: 50, y: 51))
            XCTAssertEqual(session.ruler.reading, "20 px")
        }
    }

    func testLocalizedRulerControlsKeepAStableWidthAcrossReadings() throws {
        let session = AllInOneAnnotationSession(sourceImage: try referenceImage(), displayScale: 0.5, initialTool: .ruler)
        for compact in [true, false] {
            session.ruler.reset()
            let host = NSHostingView(rootView: PixelRulerControls(
                ruler: session.ruler, geometry: session.canvasGeometry,
                isMeasuring: true, compact: compact, onConfirm: { session.confirmRuler() }
            ))
            host.layoutSubtreeIfNeeded()
            let baseline = host.fittingSize
            // The group switcher, divider and bubble insets share the row.
            XCTAssertLessThanOrEqual(baseline.width + 130, compact ? 600 : 760)
            XCTAssertLessThanOrEqual(baseline.height, 32)
            for point in [CGPoint(x: 55, y: 22), CGPoint(x: 95, y: 70), CGPoint(x: 182, y: 70)] {
                session.ruler.hover(at: point)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, baseline.width, accuracy: 0.5)
            }
        }
    }

    func testNativeCanvasClickResizeManualDragAndDeleteAtRetinaScale() throws {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show(sourceImage: try referenceImage(), selectionRect: CGRect(x: 200, y: 280, width: 120, height: 80))
        let session = try XCTUnwrap(overlay.session)
        session.selectSubtool(.ruler)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        try settle(window) { canvas.currentTool == .ruler }
        XCTAssertEqual(canvas.zoomScale, 0.5)
        let doc = session.document
        let ruler = session.ruler
        let probe = CGPoint(x: 95, y: 70)
        try mouse(.mouseMoved, at: probe, on: canvas)
        XCTAssertEqual(ruler.reading, "24 pt")
        XCTAssertFalse(doc.canUndo)
        try mouse(.leftMouseDown, at: probe, on: canvas)
        try mouse(.leftMouseUp, at: probe, on: canvas)
        let mark = try XCTUnwrap(doc.selectedObject as? RulerObject)
        XCTAssertEqual(mark.start, CGPoint(x: 72, y: 70))
        XCTAssertEqual(mark.end, CGPoint(x: 120, y: 70))
        XCTAssertEqual(session.activeTool, .ruler)

        session.canvasGeometry.zoomRuler(to: 2, around: probe)
        try settle(window) { canvas.zoomScale == 1 && canvas.bounds.origin != .zero }
        let end = CGPoint(x: 132, y: 84)
        try mouse(.leftMouseDown, at: mark.end, on: canvas)
        try mouse(.leftMouseDragged, at: end, on: canvas)
        XCTAssertEqual(ruler.reading, "30 pt")
        try mouse(.leftMouseUp, at: end, on: canvas)
        XCTAssertEqual(mark.end, CGPoint(x: 132, y: 70))
        XCTAssertEqual(doc.objects.count, 1)
        doc.undo()
        session.markChanged()
        XCTAssertEqual((doc.objects.first as? RulerObject)?.reading, "24 pt")
        session.canvasGeometry.zoomRuler(to: 1)
        try settle(window) { canvas.zoomScale == 0.5 && canvas.bounds.origin == .zero }

        ruler.setAxis(.automatic)
        let a = CGPoint(x: 192, y: 28)
        let b = CGPoint(x: 184, y: 130)
        try mouse(.leftMouseDown, at: a, on: canvas)
        try mouse(.leftMouseDragged, at: b, on: canvas)
        XCTAssertEqual(ruler.reading, "51 pt")
        XCTAssertEqual(doc.objects.count, 1)
        try mouse(.leftMouseUp, at: b, on: canvas)
        let manual = try XCTUnwrap(doc.selectedObject as? RulerObject)
        XCTAssertEqual(manual.end, CGPoint(x: 192, y: 130))
        XCTAssertEqual(doc.objects.count, 2)
        canvas.keyDown(with: try key("\u{7F}", code: 51, in: window))
        XCTAssertEqual(doc.objects.count, 1)
        XCTAssertNil(ruler.reading)
        doc.undo()
        XCTAssertEqual((doc.objects.last as? RulerObject)?.reading, "51 pt")
    }

    func testRedactionSuppressesAutomaticMeasurementButAllowsExplicitGeometry() throws {
        let session = AllInOneAnnotationSession(sourceImage: try referenceImage(), displayScale: 1, initialTool: .ruler)
        session.document.addObject(PixelateObject(rect: CGRect(x: 73, y: 65, width: 10, height: 20), mode: .solid))
        session.document.clearSelection()
        session.markChanged()
        session.ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertNil(session.ruler.reading)
        session.ruler.begin(at: CGPoint(x: 60, y: 70))
        session.ruler.finish(at: CGPoint(x: 102, y: 70))
        XCTAssertEqual(session.ruler.reading, "42 px")
    }

    func testSlowMovementAtHighZoomPreservesSubpixelMotionAndNudgesBySourcePixel() throws {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show(sourceImage: try referenceImage(), selectionRect: CGRect(x: 240, y: 250, width: 120, height: 80))
        let session = try XCTUnwrap(overlay.session)
        session.selectSubtool(.ruler)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let center = CGPoint(x: 96, y: 70)
        session.ruler.hover(at: center)
        session.confirmRuler()
        let mark = try XCTUnwrap(session.document.selectedObject as? RulerObject)
        session.canvasGeometry.zoomRuler(to: 8, around: center)
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 4 }
        try mouse(.leftMouseDown, at: center, on: canvas)
        for i in 1...12 {
            try mouse(.leftMouseDragged, at: CGPoint(x: 96, y: 70 + CGFloat(i) / 4), on: canvas)
        }
        try mouse(.leftMouseUp, at: CGPoint(x: 96, y: 73), on: canvas)
        XCTAssertEqual(mark.start.y, 73)
        XCTAssertEqual(mark.end.y, 73)
        session.canvasGeometry.zoomRuler(to: 1)
        try settle(window) { canvas.zoomScale == 0.5 }
        canvas.keyDown(with: try key("\u{f703}", code: 124, in: window))
        XCTAssertEqual(mark.start.x, 73)
        XCTAssertEqual(mark.reading, "24 pt")
        session.document.undo()
        session.document.undo()
        XCTAssertEqual((session.document.objects.first as? RulerObject)?.start, CGPoint(x: 72, y: 70))
    }

    func testHoverReadsFrozenPixelsWithoutEditingAndOnlyCommittedMarksExport() throws {
        let source = try referenceImage()
        let session = AllInOneAnnotationSession(sourceImage: source, displayScale: 0.5, initialTool: .ruler)
        session.beautifyEnabled = false
        let ruler = session.ruler
        let before = try XCTUnwrap(session.renderedOutputImage(for: .copy))
        ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertEqual(ruler.reading, "24 pt")
        XCTAssertFalse(ruler.reachesImageEdge)
        XCTAssertTrue(session.document.objects.isEmpty)
        XCTAssertFalse(session.document.canUndo)
        let preview = try XCTUnwrap(session.renderedOutputImage(for: .copy))
        let baseline = try XCTUnwrap(NSBitmapImageRep(cgImage: before).tiffRepresentation)
        XCTAssertEqual(baseline, try XCTUnwrap(NSBitmapImageRep(cgImage: preview).tiffRepresentation))

        session.canvasGeometry.zoomRuler(to: 4)
        ruler.setUnit(.pixels)
        XCTAssertEqual(ruler.reading, "48 px")
        ruler.setAxis(.vertical)
        XCTAssertEqual(ruler.reading, "32 px")
        ruler.setAxis(.automatic)
        XCTAssertEqual(ruler.reading, "32 px")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        XCTAssertTrue(ruler.copyReading(to: clipboard))
        XCTAssertEqual(clipboard.string(forType: .string), "32 px")
        XCTAssertTrue(session.document.objects.isEmpty)

        session.confirmRuler()
        XCTAssertEqual(session.document.objects.count, 1)
        XCTAssertNil(ruler.preview)
        let object = try XCTUnwrap(session.document.selectedObject as? RulerObject)
        XCTAssertEqual(object.start, CGPoint(x: 95, y: 56))
        XCTAssertEqual(object.end, CGPoint(x: 95, y: 88))
        let rendered = try XCTUnwrap(session.renderedOutputImage(for: .save))
        XCTAssertEqual(rendered.width, source.width)
        XCTAssertNotEqual(baseline, try XCTUnwrap(NSBitmapImageRep(cgImage: rendered).tiffRepresentation))

        ruler.hover(at: .zero)
        XCTAssertEqual(ruler.reading, "32 px")
        ruler.setUnit(.points)
        XCTAssertEqual(object.reading, "16 pt")
        session.document.undo()
        session.markChanged()
        XCTAssertEqual((session.document.objects.first as? RulerObject)?.reading, "32 px")
        session.document.undo()
        session.markChanged()
        XCTAssertTrue(session.document.objects.isEmpty)
        XCTAssertNil(ruler.reading)
        XCTAssertFalse(session.document.canUndo)
        session.document.redo()
        session.markChanged()
        XCTAssertEqual((session.document.objects.first as? RulerObject)?.reading, "32 px")
        XCTAssertEqual(clipboard.string(forType: .string), "32 px")
    }

    func testAmbiguousPixelsManualFallbackAndRecropDiscardOnlyPreview() throws {
        let blank = try image(size: CGSize(width: 240, height: 160))
        let session = AllInOneAnnotationSession(sourceImage: blank, displayScale: 1, initialTool: .ruler)
        let ruler = session.ruler
        ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertNil(ruler.reading)
        XCTAssertTrue(ruler.needsManualMeasurement)
        session.confirmRuler()
        XCTAssertTrue(session.document.objects.isEmpty)
        let start = CGPoint(x: 20, y: 40)
        ruler.begin(at: start)
        ruler.finish(at: CGPoint(x: -30, y: 70))
        XCTAssertEqual(ruler.reading, "20 px")
        XCTAssertEqual(session.document.objects.count, 1)
        session.confirmRuler()
        XCTAssertNil(session.document.selectedObjectID)
        session.replaceSourceImage(try referenceImage(), displayScale: 1)
        ruler.hover(at: CGPoint(x: 40, y: 70))
        XCTAssertEqual(ruler.reading, "72 px")
        XCTAssertTrue(ruler.reachesImageEdge)
        ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertEqual(ruler.reading, "48 px")
        XCTAssertFalse(ruler.reachesImageEdge)
        session.replaceSourceImage(blank, displayScale: 1)
        XCTAssertNil(ruler.reading)
        ruler.hover(at: CGPoint(x: 95, y: 70))
        XCTAssertNil(ruler.reading)
        XCTAssertEqual(session.document.objects.count, 1)
    }

    func testSelectModeEditsTheFixedMeasurementWithoutInheritingItsStroke() throws {
        let session = AllInOneAnnotationSession(sourceImage: try referenceImage(), displayScale: 0.5, initialTool: .select)
        let previousStyle = session.style
        let mark = RulerObject(
            start: CGPoint(x: 72, y: 70), end: CGPoint(x: 120, y: 70),
            pixelsPerPoint: 2, unit: .pixels, imageSize: session.document.imageSize
        )
        session.document.addObject(mark)
        session.markChanged()
        XCTAssertEqual(session.subbarTool, .ruler)
        XCTAssertEqual(session.ruler.reading, "48 px")
        XCTAssertFalse(session.showsColorControls)
        XCTAssertFalse(session.showsSizeSlider)
        XCTAssertEqual(session.style, previousStyle)
        session.ruler.setUnit(.points)
        XCTAssertEqual(mark.reading, "24 pt")
        XCTAssertFalse(AnnotationToolbarChrome.showsColorControl(for: .select, isFontSizeMode: false, selectedObject: mark))
        XCTAssertFalse(AnnotationToolbarChrome.showsSizeControl(
            for: .select, isFontSizeMode: false, redactionMode: .blur, selectedObject: mark
        ))
        session.confirmRuler()
        XCTAssertEqual(session.activeTool, .ruler)
        XCTAssertEqual(session.displayedTool(for: .vector), .ruler)
        XCTAssertNil(session.document.selectedObject)
        XCTAssertEqual(session.document.objects.count, 1)
    }

    func testRulerZoomKeepsSourceScaleAndResetsOnRecropOrToolChange() throws {
        let source = try image(size: CGSize(width: 400, height: 240))
        let session = AllInOneAnnotationSession(sourceImage: source, displayScale: 0.5)
        session.switchTool(.ruler)
        let geometry = session.canvasGeometry
        geometry.zoomRuler(to: 2, around: CGPoint(x: 120, y: 150))
        XCTAssertEqual(geometry.canvasZoom, 1)
        XCTAssertEqual(geometry.canvasOrigin, CGPoint(x: 60, y: 75))
        XCTAssertEqual(session.displayScale, 0.5)
        XCTAssertEqual(session.document.imageSize, CGSize(width: 400, height: 240))
        geometry.panRuler(by: CGSize(width: 800, height: -800))
        XCTAssertEqual(geometry.canvasOrigin, CGPoint(x: 200, y: 0))
        session.replaceSourceImage(try image(size: CGSize(width: 200, height: 100)), displayScale: 0.5)
        XCTAssertEqual(geometry.canvasOrigin, .zero)
        XCTAssertEqual(geometry.canvasZoom, 0.5)

        geometry.zoomRuler(to: 4)
        XCTAssertEqual(geometry.canvasZoom, 2)
        session.deactivateTool()
        XCTAssertEqual(geometry.canvasOrigin, .zero)
        XCTAssertEqual(geometry.canvasZoom, 0.5)
        XCTAssertFalse(session.document.canUndo)
    }

    func testRulerKeysSwitchAxesCommitOnceAndEscapeInOrderWithoutClosingCapture() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 120, y: 180, width: 240, height: 160)
        let source = try image(size: screen.frame.size) { ctx in
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.fill(CGRect(x: rect.minX + 72, y: screen.frame.height - rect.maxY + 56, width: 48, height: 32))
        }
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: rect, screen: screen, presets: [.freeform], activePreset: .freeform, frozenImage: source
        )
        toolbar.show()
        defer { toolbar.close() }
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let initialFrame = window.frame
        let probe = CGPoint(x: 95, y: 70)
        let escape = try key("\u{1b}", code: 53, in: window)
        let shortcut = try key("u", code: 32, in: window)
        session.isEditingText = true
        XCTAssertNotNil(toolbar.handleKeyboardEvent(shortcut))
        XCTAssertNil(session.activeTool)
        session.isEditingText = false
        XCTAssertNil(toolbar.handleKeyboardEvent(shortcut))
        try settle(window) { canvas.currentTool == .ruler }
        try mouse(.mouseMoved, at: probe, on: canvas)
        XCTAssertEqual(session.ruler.reading, "48 px")
        XCTAssertNil(toolbar.handleKeyboardEvent(try key("\u{f701}", code: 125, in: window)))
        XCTAssertEqual(session.ruler.reading, "32 px")
        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertNil(toolbar.handleKeyboardEvent(try key("\r", code: 36, in: window)))
        XCTAssertNil(toolbar.handleKeyboardEvent(try key("\r", code: 36, in: window, repeatKey: true)))
        XCTAssertEqual(session.document.objects.count, 1)
        XCTAssertFalse(session.isExporting)
        XCTAssertNotNil(session.document.selectedObject)

        session.requestDiscardConfirmation()
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        XCTAssertFalse(session.isConfirmingDiscard)
        XCTAssertNotNil(session.document.selectedObject)
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        XCTAssertNil(session.document.selectedObject)
        let other = CGPoint(x: 155, y: 40)
        try mouse(.leftMouseDown, at: other, on: canvas)
        try mouse(.leftMouseDragged, at: CGPoint(x: 165, y: 115), on: canvas)
        XCTAssertEqual(session.ruler.reading, "75 px")
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        try mouse(.leftMouseUp, at: CGPoint(x: 165, y: 115), on: canvas)
        XCTAssertEqual(session.document.objects.count, 1)
        XCTAssertEqual(session.activeTool, .ruler)
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        XCTAssertNil(session.activeTool)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(session.isConfirmingDiscard)
    }

    func testSpaceDragPansZoomedPixelsWithoutMovingTheCaptureOrCreatingAMark() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 240, width: 320, height: 240),
            screen: screen, presets: [.freeform], activePreset: .freeform,
            frozenImage: try image(size: screen.frame.size)
        )
        toolbar.show()
        defer { toolbar.close() }
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let selection = try XCTUnwrap(toolbar.selectionOverlayView)
        let down = try key(" ", code: 49, in: window)
        let up = try key(" ", code: 49, in: window, type: .keyUp)
        let initialFrame = window.frame
        session.selectSubtool(.ruler)
        session.canvasGeometry.zoomRuler(to: 2)
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 2 }
        XCTAssertNil(toolbar.handleKeyboardEvent(down))
        XCTAssertFalse(selection.isSpaceHeld)
        try mouse(.leftMouseDown, at: CGPoint(x: 160, y: 120), on: canvas)
        try mouse(.leftMouseDragged, at: CGPoint(x: 136, y: 137), on: canvas)
        try mouse(.leftMouseUp, at: CGPoint(x: 136, y: 137), on: canvas)
        XCTAssertNil(toolbar.handleKeyboardEvent(up))
        XCTAssertEqual(session.canvasGeometry.canvasOrigin, CGPoint(x: 104, y: 43))
        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertFalse(session.document.canUndo)
        session.canvasGeometry.zoomRuler(to: 1)
        XCTAssertNil(toolbar.handleKeyboardEvent(down))
        XCTAssertTrue(selection.isSpaceHeld)
        XCTAssertNil(toolbar.handleKeyboardEvent(up))
        XCTAssertFalse(selection.isSpaceHeld)
    }

    func testRulerShortcutIsLocalToFrozenCaptureAndKeepsTheStudioTool() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 320, height: 220),
            screen: screen, presets: [.freeform], activePreset: .freeform,
            frozenImage: try image(size: screen.frame.size)
        )
        toolbar.show()
        defer { toolbar.close() }
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let studioTool = AnnotationStyleDefaults.loadTool()
        XCTAssertNil(toolbar.handleKeyboardEvent(try key("u", code: 32, in: window)))
        XCTAssertEqual(session.activeTool, .ruler)
        XCTAssertEqual(session.activeSlot, .vector)
        XCTAssertTrue(session.showsSubbar)
        XCTAssertFalse(session.showsSizeSlider)
        XCTAssertEqual(AnnotationStyleDefaults.loadTool(), studioTool)
        XCTAssertNil(AnnotationToolShortcut.tool(for: "u"))
        XCTAssertEqual(AllInOneToolSlot.vector.members, [.arrow, .line])
        XCTAssertEqual(AllInOneToolSlot.vector.captureMembers, [.arrow, .line, .ruler])
        XCTAssertFalse(AnnotationTool.toolbarLayout.defaultOrder.contains(.ruler))
        XCTAssertNil(toolbar.handleKeyboardEvent(try key("\u{1b}", code: 53, in: window)))
        XCTAssertNil(session.activeTool)
    }

    func testOwnedEscapeDuringExportCannotDeselectOrInvalidateTheDelivery() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        session.switchTool(.ruler)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        try settle(window) { canvas.currentTool == .ruler }
        try drawRuler(from: CGPoint(x: 20, y: 60), to: CGPoint(x: 84, y: 60), on: canvas)
        let id = try XCTUnwrap(session.document.selectedObjectID)
        let escape = try key("\u{1b}", code: 53, in: window)
        var delivered = 0
        session.renderImage(for: .pin) { image in
            XCTAssertNotNil(image)
            delivered += 1
        }
        XCTAssertTrue(session.isExporting)
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        toolbar.handleGlobalEscapeEvent(escape)
        XCTAssertEqual(session.document.selectedObjectID, id)
        XCTAssertEqual(session.activeTool, .ruler)
        try settle(window) { !session.isExporting }
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(session.document.selectedObjectID, id)
        XCTAssertNil(toolbar.handleKeyboardEvent(escape))
        XCTAssertNil(session.document.selectedObjectID)
    }

    func testRulerTransitionKeysRespectCompositionAndSwallowOnlyTheHandledPress() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        session.switchTool(.ruler)
        session.replaceSourceImage(try referenceImage(), displayScale: 1)
        let swallower = EscapeKeyPressSwallower.shared
        for (text, code) in [("\r", UInt16(36)), ("\u{3}", 76), ("\u{1b}", 53)] {
            session.switchTool(.ruler)
            session.ruler.hover(at: CGPoint(x: 95, y: 70))
            let down = try key(text, code: code, in: window)
            toolbar.hasActiveMarkedText = { true }
            XCTAssertNotNil(toolbar.handleKeyboardEvent(down))
            XCTAssertEqual(session.ruler.reading, "48 px")
            XCTAssertNotNil(session.ruler.preview)
            toolbar.hasActiveMarkedText = { false }
            XCTAssertNil(toolbar.handleKeyboardEvent(down))
            XCTAssertNil(session.ruler.preview)
            XCTAssertNil(swallower.handle(try key(text, code: code, in: other, repeatKey: true)))
            XCTAssertNil(swallower.handle(try key(text, code: code, in: other, type: .keyUp)))
            XCTAssertNotNil(swallower.handle(try key(text, code: code, in: other)))
        }
        XCTAssertEqual(session.document.objects.count, 2)
    }

    func testQueuedRulerReturnDoesNotRunWhileAnotherCapsoWindowIsKey() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        session.switchTool(.ruler)
        session.replaceSourceImage(try referenceImage(), displayScale: 1)
        session.ruler.hover(at: CGPoint(x: 95, y: 70))
        let down = try key("\r", code: 36, in: window)
        let other = NSWindow(
            contentRect: CGRect(x: 20, y: 50, width: 180, height: 90),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        defer { other.close() }
        // The key event was queued for the canvas before focus changed.
        toolbar.keyWindowProvider = { other }
        XCTAssertNotNil(toolbar.handleKeyboardEvent(down))
        XCTAssertNotNil(session.ruler.preview)
        XCTAssertTrue(session.document.objects.isEmpty)
    }

    func testZoomAndScrollCannotShiftAnActiveRulerGesture() throws {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show(sourceImage: try referenceImage(), selectionRect: CGRect(x: 220, y: 260, width: 120, height: 80))
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        let center = CGPoint(x: 95, y: 70)
        session.switchTool(.ruler)
        session.ruler.zoom(to: 2)
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 1 }
        XCTAssertEqual(canvas.sourceImageBackingLayer.magnificationFilter, .nearest)
        let origin = session.canvasGeometry.canvasOrigin
        let scroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: -10, wheel3: 0
        ))
        scroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        scroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        let event = try XCTUnwrap(NSEvent(cgEvent: scroll))
        for point in [center, center, CGPoint(x: 120, y: 70)] {
            try mouse(.leftMouseDown, at: point, on: canvas)
            canvas.scrollWheel(with: event)
            session.ruler.zoom(to: 4)
            XCTAssertEqual(session.canvasGeometry.canvasOrigin, origin)
            XCTAssertEqual(session.canvasGeometry.rulerZoom, 2)
            try mouse(.leftMouseUp, at: point, on: canvas)
            XCTAssertEqual(session.document.objects.count, 1)
            XCTAssertEqual(session.ruler.reading, "24 pt")
        }
        canvas.scrollWheel(with: event)
        XCTAssertNotEqual(session.canvasGeometry.canvasOrigin, origin)
        try mouse(.leftMouseDown, at: center, on: canvas)
        try mouse(.leftMouseDragged, at: CGPoint(x: 96, y: 84), on: canvas)
        session.switchTool(.line)
        try settle(window) { canvas.currentTool == .line && canvas.zoomScale == 0.5 }
        try mouse(.leftMouseUp, at: CGPoint(x: 120, y: 124), on: canvas)
        XCTAssertEqual(canvas.sourceImageBackingLayer.magnificationFilter, .linear)
        XCTAssertEqual(session.document.objects.count, 1)
        XCTAssertEqual((session.document.objects.first as? RulerObject)?.start, CGPoint(x: 72, y: 70))
    }

    func testZoomedLabelCanBeSelectedAtThePositionActuallyShown() throws {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show(sourceImage: try referenceImage(), selectionRect: CGRect(x: 200, y: 280, width: 120, height: 80))
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        session.switchTool(.ruler)
        session.ruler.setAxis(.vertical)
        let point = CGPoint(x: 95, y: 70)
        session.ruler.hover(at: point)
        session.confirmRuler()
        let mark = try XCTUnwrap(session.document.selectedObject as? RulerObject)
        session.switchTool(.ruler)
        session.ruler.setAxis(.horizontal)
        session.canvasGeometry.zoomRuler(to: 2, around: CGPoint(x: 40, y: 72))
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 1 && canvas.bounds.origin.x == 20 }
        let label = CGPoint(x: 54, y: 72)
        XCTAssertFalse(mark.hitTest(point: label, threshold: 4))
        XCTAssertTrue(canvas.renderBounds(for: mark).contains(label))
        try mouse(.mouseMoved, at: label, on: canvas)
        XCTAssertNil(session.ruler.preview)
        try mouse(.leftMouseDown, at: label, on: canvas)
        try mouse(.leftMouseUp, at: label, on: canvas)
        XCTAssertEqual(session.document.objects.count, 1)
        XCTAssertEqual(session.document.selectedObjectID, mark.id)
        XCTAssertEqual(session.ruler.axis, .vertical)
        session.confirmRuler()
        XCTAssertEqual(session.ruler.reading, "16 pt")
        XCTAssertNotNil(session.ruler.preview)
        session.ruler.setAxis(.horizontal)
        XCTAssertEqual(session.ruler.reading, "24 pt")
    }

    func testBlankClickKeepsTheManualHintAndKeyboardZoomPreservesTheCrop() throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let window = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        session.switchTool(.ruler)
        try settle(window) { canvas.currentTool == .ruler }
        let frame = window.frame
        let point = CGPoint(x: 95, y: 70)
        try mouse(.leftMouseDown, at: point, on: canvas)
        try mouse(.leftMouseUp, at: point, on: canvas)
        XCTAssertTrue(session.ruler.needsManualMeasurement)
        XCTAssertNil(session.ruler.reading)
        XCTAssertFalse(session.document.canUndo)
        for (character, code, zoom) in [("=", UInt16(24), 2), ("+", 24, 4), ("-", 27, 2), ("0", 29, 1)] {
            let modifiers: NSEvent.ModifierFlags = character == "+" ? [.command, .shift] : .command
            XCTAssertNil(toolbar.handleKeyboardEvent(try key(character, code: code, in: window, modifiers: modifiers)))
            XCTAssertEqual(session.canvasGeometry.rulerZoom, CGFloat(zoom))
        }
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(session.canvasGeometry.canvasOrigin, .zero)
        XCTAssertTrue(session.document.objects.isEmpty)
    }

    func testRetinaClipboardShortcutsKeepRulersVisibleNearTheImageBoundary() throws {
        let overlay = CaptureAllInOneAnnotationOverlay(screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show(sourceImage: try referenceImage(), selectionRect: CGRect(x: 210, y: 240, width: 120, height: 80))
        let session = try XCTUnwrap(overlay.session)
        let window = try XCTUnwrap(overlay.canvasWindow)
        let canvas = try XCTUnwrap(window.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.annotationClipboard = AnnotationClipboard()
        session.switchTool(.ruler)
        try settle(window) { canvas.currentTool == .ruler && canvas.zoomScale == 0.5 }
        try drawRuler(from: CGPoint(x: 30, y: 150), to: CGPoint(x: 120, y: 150), on: canvas)
        for (character, code) in [("c", UInt16(8)), ("d", 2), ("v", 9)] {
            let event = try key(character, code: code, in: window, modifiers: .command)
            XCTAssertTrue(canvas.performAnnotationClipboardShortcut(with: event))
        }
        XCTAssertEqual(session.document.objects.count, 3)
        for copy in session.document.objects.dropFirst() {
            let mark = try XCTUnwrap(copy as? RulerObject)
            XCTAssertFalse(mark.bounds.isNull)
            XCTAssertEqual(mark.start, CGPoint(x: 54, y: 160))
            XCTAssertEqual(mark.reading, "45 pt")
        }
    }

    private func makeToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 160, y: 260, width: 320, height: 200), screen: screen,
            presets: [.freeform], activePreset: .freeform, frozenImage: try image(size: screen.frame.size)
        )
        toolbar.show()
        return toolbar
    }

    private func settle(_ window: NSWindow, until condition: () -> Bool) throws {
        let deadline = Date(timeIntervalSinceNow: 2)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if condition() { return }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Canvas did not receive the updated capture state")
    }

    private func drawRuler(from start: CGPoint, to end: CGPoint, on canvas: AnnotationCanvasNSView) throws {
        try mouse(.leftMouseDown, at: start, on: canvas)
        try mouse(.leftMouseDragged, at: end, on: canvas)
        try mouse(.leftMouseUp, at: end, on: canvas)
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, on canvas: AnnotationCanvasNSView) throws {
        let window = try XCTUnwrap(canvas.window)
        let location = CGPoint(x: point.x * canvas.zoomScale, y: point.y * canvas.zoomScale)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: canvas.convert(location, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        switch type {
        case .mouseMoved: canvas.mouseMoved(with: event)
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        case .leftMouseUp: canvas.mouseUp(with: event)
        default: XCTFail("Unsupported mouse event")
        }
    }

    private func key(
        _ text: String, code: UInt16, in window: NSWindow, repeatKey: Bool = false,
        type: NSEvent.EventType = .keyDown, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code
        ))
    }

    private func referenceImage() throws -> CGImage {
        try image(size: CGSize(width: 240, height: 160)) { ctx in
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 72, y: 56, width: 48, height: 32))
        }
    }

    private func image(size: CGSize, draw: (CGContext) -> Void = { _ in }) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }
}
