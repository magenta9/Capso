import AppKit
import Testing
@testable import RecordingKit

@Suite("Recording window capture")
struct RecordingWindowCaptureTests {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let initial = CGRect(x: 100, y: 150, width: 800, height: 500)
    private var displays: [RecordingWindowCaptureGeometry.Display] {
        [(11, main), (42, CGRect(x: -1920, y: -200, width: 1920, height: 1080))]
    }

    private func move(to frame: CGRect) -> RecordingWindowCaptureGeometry.TrackingUpdate {
        RecordingWindowCaptureGeometry.trackingUpdate(
            from: initial, to: frame, displays: displays, displayID: 11, sourceRect: initial
        )
    }

    @Test("Moving or resizing on the same display updates only the source rectangle")
    func sameDisplayMovement() {
        let moved = initial.offsetBy(dx: 80, dy: -50)
        #expect(move(to: moved) == .updateSourceRect(moved))
        let resized = CGRect(x: 100, y: 150, width: 800, height: 600)
        #expect(move(to: resized) == .updateSourceRect(resized))
        #expect(move(to: initial.offsetBy(dx: 700, dy: 0)) == .updateSourceRect(
            CGRect(x: 800, y: 150, width: 640, height: 500)
        ))
    }

    @Test("Crossing displays rebuilds the filter even when the new local rectangle is identical")
    func crossDisplayMovement() throws {
        let moved = initial.offsetBy(dx: -1920, dy: -200)
        #expect(move(to: moved) == .rebuildFilter)
        let crop = try #require(RecordingWindowCaptureGeometry.overlayCrop(
            windowFrame: moved, displays: displays, hasOverlays: true
        ))
        #expect(crop.displayID == 42)
        #expect(crop.sourceRect == initial)
    }

    @Test("Tracking tolerates half-point jitter and measures accumulated motion from the last applied frame")
    func jitter() {
        let jittered = CGRect(x: 99.5, y: 150.5, width: 800.25, height: 499.5)
        #expect(move(to: initial) == .unchanged)
        #expect(move(to: jittered) == .unchanged)
        let moved = initial.offsetBy(dx: 0, dy: 0.75)
        #expect(move(to: moved) == .updateSourceRect(moved))
    }

    @Test("Moving a clipped window without changing the visible rectangle skips the stream update")
    func unchangedVisibleCrop() {
        let update = RecordingWindowCaptureGeometry.trackingUpdate(
            from: CGRect(x: 0, y: -100, width: 1440, height: 1200),
            to: CGRect(x: 0, y: -120, width: 1440, height: 1200),
            displays: displays, displayID: 11, sourceRect: main
        )
        #expect(update == .unchanged)
    }

    @Test("A newly installed display filter retries an unapplied crop even when the window stays still")
    func pendingCrop() {
        let update = RecordingWindowCaptureGeometry.trackingUpdate(
            from: initial, to: initial, displays: displays, displayID: 11, sourceRect: nil
        )
        #expect(update == .updateSourceRect(initial))
    }

    @Test("Adding and removing shareable overlays switches between display crop and native window tracking")
    func overlayTransitions() throws {
        let frame = initial.offsetBy(dx: -1800, dy: -200)
        func crop(hasOverlays: Bool) -> RecordingWindowCaptureGeometry.Crop? {
            RecordingWindowCaptureGeometry.overlayCrop(
                windowFrame: frame, displays: displays, hasOverlays: hasOverlays
            )
        }
        #expect(crop(hasOverlays: false) == nil)
        let included = try #require(crop(hasOverlays: true))
        #expect(included.displayID == 42)
        #expect(included.sourceRect == initial.offsetBy(dx: 120, dy: 0))
        #expect(crop(hasOverlays: false) == nil)

        let offscreen = initial.offsetBy(dx: 2000, dy: 0)
        #expect(move(to: offscreen) == .rebuildFilter)
        #expect(RecordingWindowCaptureGeometry.overlayCrop(
            windowFrame: offscreen, displays: displays, hasOverlays: true
        ) == nil)
    }

    @Test("ScreenCaptureKit can share the live click highlight")
    @MainActor
    func clickHighlightSharing() {
        _ = NSApplication.shared
        let window = ClickHighlightWindow(displayID: CGMainDisplayID())
        #expect(window.sharingType == .readOnly)
    }

    @Test("A fully visible window keeps its bounds on the main display")
    func singleDisplay() throws {
        let frame = CGRect(x: 100, y: 150, width: 800, height: 500)
        let crop = try #require(RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
            windowFrame: frame, displayFrames: [main]
        ))
        #expect(crop.displayIndex == 0)
        #expect(crop.sourceRect == frame)
    }

    @Test("A spanning window crops to the larger intersection in display-local coordinates")
    func offsetDisplay() throws {
        let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let crop = try #require(RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
            windowFrame: CGRect(x: -500, y: 80, width: 700, height: 400), displayFrames: [main, left]
        ))
        #expect(crop.displayIndex == 1)
        #expect(crop.sourceRect == CGRect(x: 1420, y: 280, width: 500, height: 400))
    }

    @Test("Partially off-screen windows are clipped to the display")
    func partialWindow() throws {
        let crop = try #require(RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
            windowFrame: CGRect(x: -50, y: 800, width: 500, height: 300), displayFrames: [main]
        ))
        #expect(crop.sourceRect == CGRect(x: 0, y: 800, width: 450, height: 100))
    }

    @Test("Missing or sub-two-point intersections fall back to independent capture", arguments: [
        CGRect(x: 1500, y: 0, width: 20, height: 30),
        CGRect(x: 1439, y: 0, width: 20, height: 30),
        CGRect(x: 60, y: 899, width: 20, height: 30),
    ])
    func invalidCrop(window: CGRect) {
        let crop = RecordingWindowCaptureGeometry.resolveDisplayLocalSourceRect(
            windowFrame: window, displayFrames: [main]
        )
        #expect(crop == nil)
    }

    @Test("Only requested, on-screen windows with sharing enabled are retried")
    func retryableWindows() {
        let id = kCGWindowNumber as String
        let sharing = kCGWindowSharingState as String
        let onScreen: [[String: Any]] = [
            [id: 1, sharing: CGWindowSharingType.readOnly.rawValue],
            [id: 2, sharing: CGWindowSharingType.none.rawValue],
            [id: 3, sharing: CGWindowSharingType.readWrite.rawValue],
            [id: 4, sharing: CGWindowSharingType.readOnly.rawValue],
        ]
        let retryable = ScreenRecorder.retryableWindowIDs(from: [1, 2, 3, 5], onScreenWindows: onScreen)
        #expect(retryable == [1, 3])
    }
}
