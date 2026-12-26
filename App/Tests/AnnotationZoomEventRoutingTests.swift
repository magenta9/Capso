import AppKit
import XCTest
@testable import Capso
import AnnotationKit
import CaptureKit

/// Event-routing coverage for the annotator's zoomable surfaces: the main
/// editor's scroll container must never let a ⌘-scroll leak into a pan, and the
/// inline editor (which has no scroll view) must receive scroll events itself.
@MainActor
final class AnnotationZoomEventRoutingTests: XCTestCase {

    // MARK: - Main editor scroll container

    func testCommandScrollMomentumNeitherZoomsNorPans() throws {
        let (scrollView, _) = makeScrollView()
        var zoomRequests: [CGFloat] = []
        scrollView.onZoomRequest = { scale, _ in zoomRequests.append(scale) }
        let originBefore = scrollView.contentView.bounds.origin

        scrollView.scrollWheel(with: try scrollEvent(deltaY: 12, command: true, momentum: true))

        XCTAssertTrue(zoomRequests.isEmpty, "momentum must not zoom")
        XCTAssertEqual(scrollView.contentView.bounds.origin, originBefore, "momentum must not pan")
    }

    func testMostlyHorizontalCommandScrollNeitherZoomsNorPans() throws {
        let (scrollView, _) = makeScrollView()
        var zoomRequests: [CGFloat] = []
        scrollView.onZoomRequest = { scale, _ in zoomRequests.append(scale) }
        let originBefore = scrollView.contentView.bounds.origin

        scrollView.scrollWheel(with: try scrollEvent(deltaY: 3, deltaX: 40, command: true))

        XCTAssertTrue(zoomRequests.isEmpty)
        XCTAssertEqual(scrollView.contentView.bounds.origin, originBefore)
    }

    func testCommandScrollWithUsableDeltaRequestsZoomWithoutPanning() throws {
        let (scrollView, _) = makeScrollView()
        var zoomRequests: [CGFloat] = []
        scrollView.onZoomRequest = { scale, _ in zoomRequests.append(scale) }
        let originBefore = scrollView.contentView.bounds.origin

        scrollView.scrollWheel(with: try scrollEvent(deltaY: 12, command: true))

        XCTAssertEqual(zoomRequests.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(zoomRequests.first), scrollView.currentScale)
        XCTAssertEqual(scrollView.contentView.bounds.origin, originBefore, "zooming must not also pan")
    }

    func testPlainScrollStillPans() throws {
        let (scrollView, _) = makeScrollView()
        var zoomRequests: [CGFloat] = []
        scrollView.onZoomRequest = { scale, _ in zoomRequests.append(scale) }
        let originBefore = scrollView.contentView.bounds.origin

        scrollView.scrollWheel(with: try scrollEvent(deltaY: -40))

        XCTAssertTrue(zoomRequests.isEmpty, "a plain scroll must not zoom")
        XCTAssertNotEqual(scrollView.contentView.bounds.origin, originBefore, "a plain scroll must pan")
    }

    // MARK: - Canvas hand-off

    func testStudioRulerPressGuardsMomentumAndUsesTheOriginalScaleAcrossKeyboardZoom() throws {
        let (scroll, canvas) = makeScrollView(withCanvas: true)
        let view = try XCTUnwrap(canvas)
        let doc = try XCTUnwrap(view.document)
        let window = try XCTUnwrap(view.window)
        let mark = RulerObject(
            start: CGPoint(x: 510, y: 640), end: CGPoint(x: 650, y: 640),
            pixelsPerPoint: 1, unit: .pixels, imageSize: doc.imageSize
        )
        doc.addObject(mark)
        doc.addObject(RectangleObject(rect: CGRect(x: 60, y: 60, width: 40, height: 40)))
        doc.undo()
        view.currentTool = .select
        let origin = scroll.contentView.bounds.origin
        let momentum = try scrollEvent(deltaY: -20, deltaX: -15, momentum: true)
        func mouse(_ type: NSEvent.EventType, at location: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        for point in [CGPoint(x: 580, y: 640), mark.end] {
            let location = view.convert(point, to: nil)
            view.mouseDown(with: try mouse(.leftMouseDown, at: location))
            XCTAssertEqual(doc.selectedObjectID, mark.id)
            view.scrollWheel(with: momentum)
            XCTAssertEqual(scroll.contentView.bounds.origin, origin)
            // Studio's keyboard zoom changes the canvas directly, bypassing scrollWheel.
            view.zoomScale = 1.25
            view.mouseUp(with: try mouse(.leftMouseUp, at: location))
            XCTAssertTrue(doc.canRedo)
            XCTAssertEqual(mark.start, CGPoint(x: 510, y: 640))
            XCTAssertEqual(mark.end, CGPoint(x: 650, y: 640))
            view.zoomScale = 1
        }
        let press = view.convert(mark.end, to: nil)
        let release = CGPoint(x: press.x + 12, y: press.y - 7)
        view.mouseDown(with: try mouse(.leftMouseDown, at: press))
        view.zoomScale = 1.25
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: release))
        view.mouseUp(with: try mouse(.leftMouseUp, at: release))
        XCTAssertEqual(mark.end, CGPoint(x: 662, y: 640))
        XCTAssertFalse(doc.canRedo)
        view.zoomScale = 1
        view.scrollWheel(with: momentum)
        XCTAssertNotEqual(scroll.contentView.bounds.origin, origin)
    }

    func testCanvasForwardsScrollToTheOwnerWhenOneIsSet() throws {
        let view = makeCanvas()
        var received: [CanvasScrollEvent] = []
        view.onScroll = { received.append($0) }

        view.scrollWheel(with: try scrollEvent(deltaY: 12, deltaX: -3, command: true))

        let scroll = try XCTUnwrap(received.first)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(scroll.deltaY, 12, accuracy: 0.001)
        XCTAssertEqual(scroll.deltaX, -3, accuracy: 0.001)
        XCTAssertTrue(scroll.commandHeld)
        XCTAssertFalse(scroll.isMomentum)
        XCTAssertTrue(scroll.hasPreciseDeltas)
    }

    func testCanvasReportsMomentumSoOwnersCanSwallowIt() throws {
        let view = makeCanvas()
        var received: [CanvasScrollEvent] = []
        view.onScroll = { received.append($0) }

        view.scrollWheel(with: try scrollEvent(deltaY: 12, command: true, momentum: true))

        XCTAssertTrue(try XCTUnwrap(received.first).isMomentum)
    }

    func testCanvasHandsScrollToTheEnclosingScrollViewWhenNoOwnerIsSet() throws {
        let (scrollView, canvas) = makeScrollView(withCanvas: true)
        let view = try XCTUnwrap(canvas)
        XCTAssertNil(view.onScroll)
        let originBefore = scrollView.contentView.bounds.origin

        view.scrollWheel(with: try scrollEvent(deltaY: -40))

        XCTAssertNotEqual(
            scrollView.contentView.bounds.origin,
            originBefore,
            "with no owner the canvas must hand scrolling to the enclosing scroll view"
        )
    }

    // MARK: - Helpers

    /// A scroll view whose document is larger than the viewport, parked away from
    /// every edge so a stray pan in any direction moves the clip and is visible to
    /// the assertions. (Parked at the top-left, an unwanted upward pan clamps to a
    /// no-op and the test passes for the wrong reason.)
    private func makeScrollView(withCanvas: Bool = false) -> (FocalZoomScrollView, AnnotationCanvasNSView?) {
        let viewport = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scrollView = FocalZoomScrollView(frame: viewport)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true

        let document = NSView(frame: CGRect(x: 0, y: 0, width: 1600, height: 1200))
        var canvas: AnnotationCanvasNSView?
        if withCanvas {
            let view = AnnotationCanvasNSView(frame: document.bounds)
            view.document = AnnotationDocument(imageSize: document.bounds.size)
            document.addSubview(view)
            canvas = view
        }
        scrollView.documentView = document
        scrollView.layoutSubtreeIfNeeded()

        let hostWindow = NSWindow(
            contentRect: viewport,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView?.addSubview(scrollView)

        scrollView.contentView.scroll(to: CGPoint(x: 400, y: 400))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return (scrollView, canvas)
    }

    private func makeCanvas() -> AnnotationCanvasNSView {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let view = AnnotationCanvasNSView(frame: frame)
        view.document = AnnotationDocument(imageSize: frame.size)
        let hostWindow = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = view
        return view
    }

    /// Synthesizes a continuous (trackpad-style) scroll event. `NSEvent` has no
    /// public initializer for scroll events, so this goes through `CGEvent`.
    private func scrollEvent(
        deltaY: Int32,
        deltaX: Int32 = 0,
        command: Bool = false,
        momentum: Bool = false,
        precise: Bool = true
    ) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ))
        if command {
            cgEvent.flags = .maskCommand
        }
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        if momentum {
            // Any non-zero momentum phase marks a post-fling glide event.
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        }
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }
}
