import AppKit
import Testing
@testable import RecordingKit

@Suite("Recording window capture")
struct RecordingWindowCaptureTests {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)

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
