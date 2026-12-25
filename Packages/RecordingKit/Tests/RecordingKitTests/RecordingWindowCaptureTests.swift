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

    @Test("Pending overlay retry waits while target is minimized or has <2pt visible crop and triggers once usable")
    func pendingOverlayRetryPredicate() {
        let validFrame = CGRect(x: 100, y: 100, width: 640, height: 420)
        let onePointVisibleFrame = CGRect(x: 1439, y: 0, width: 20, height: 30)
        #expect(!RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
            pendingOverlayRetry: false, windowIsOnScreen: true, windowFrame: validFrame, displayFrames: [main]
        ))
        #expect(!RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
            pendingOverlayRetry: true, windowIsOnScreen: false, windowFrame: validFrame, displayFrames: [main]
        ))
        #expect(!RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
            pendingOverlayRetry: true, windowIsOnScreen: true, windowFrame: nil, displayFrames: [main]
        ))
        #expect(!RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
            pendingOverlayRetry: true, windowIsOnScreen: true, windowFrame: onePointVisibleFrame, displayFrames: [main]
        ))
        #expect(RecordingWindowCaptureGeometry.shouldRetryPendingOverlayUpdate(
            pendingOverlayRetry: true, windowIsOnScreen: true, windowFrame: validFrame, displayFrames: [main]
        ))
    }

    @Test("Incomplete overlay enumeration keeps pending retry armed until all requested IDs are found")
    func missingIncludedOverlaysPredicate() {
        #expect(!RecordingWindowCaptureGeometry.hasMissingIncludedOverlays(requested: [], found: []))
        #expect(!RecordingWindowCaptureGeometry.hasMissingIncludedOverlays(requested: [10, 20], found: [10, 20]))
        #expect(RecordingWindowCaptureGeometry.hasMissingIncludedOverlays(requested: [10, 20], found: [10]))
        #expect(RecordingWindowCaptureGeometry.hasMissingIncludedOverlays(requested: [10], found: []))
    }

    @Test("Hot-plugged display rebuilds filter even for a stationary window, and minimized windows never thrash")
    func hotPluggingAndMinimizedTracking() {
        let spanningWindow = CGRect(x: 1100, y: 90, width: 800, height: 500)
        let rightDisplay = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let beforeDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, main)]
        let afterDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, rightDisplay)]

        #expect(RecordingWindowCaptureGeometry.displaysChanged(from: beforeDisplays, to: afterDisplays))
        #expect(!RecordingWindowCaptureGeometry.displaysChanged(from: afterDisplays, to: afterDisplays))

        // Stationary window now has more area on newly attached display 2 (460px vs 340px) -> rebuildFilter.
        let hotPlugUpdate = RecordingWindowCaptureGeometry.trackingUpdate(
            from: spanningWindow,
            to: spanningWindow,
            displays: afterDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 340, height: 500),
            windowIsOnScreen: true,
            displaysChanged: true
        )
        #expect(hotPlugUpdate == .rebuildFilter)

        // Minimized window (off-screen) must return .unchanged rather than repeatedly requesting .rebuildFilter.
        let minimizedUpdate = RecordingWindowCaptureGeometry.trackingUpdate(
            from: CGRect(x: 100, y: 100, width: 640, height: 420),
            to: CGRect(x: 1600, y: 100, width: 640, height: 420),
            displays: afterDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 100, y: 100, width: 640, height: 420),
            windowIsOnScreen: false,
            displaysChanged: false
        )
        #expect(minimizedUpdate == .unchanged)
    }

    @Test("Display topology change observed while minimized or during failed crop update is retained until settled on-screen")
    func minimizedHotPlugAndFailedCropRetainTopologyChange() {
        let spanningWindow = CGRect(x: 1100, y: 90, width: 800, height: 500)
        let rightDisplay = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let beforeDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, main)]
        let afterDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, rightDisplay)]

        // 1. Cropped path: hot-plug while minimized must NOT consume topology change before restore.
        let croppedState = RecordingWindowCaptureGeometry.TrackingState(
            lastFrame: spanningWindow,
            lastDisplayID: 1,
            lastDisplays: beforeDisplays
        )
        let whileMinimized = croppedState.evaluateCropped(
            frame: spanningWindow,
            isOnScreen: false,
            displays: afterDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 340, height: 500)
        )
        #expect(whileMinimized == .unchanged)
        // Because the minimized sample did not settle, restoring at the identical coordinates must trigger rebuildFilter.
        let afterRestore = croppedState.evaluateCropped(
            frame: spanningWindow,
            isOnScreen: true,
            displays: afterDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 340, height: 500)
        )
        #expect(afterRestore == .rebuildFilter)

        // 2. Transient updateSourceRect failure on topology change: skipping commit preserves retry on next poll.
        let shrunkMain = CGRect(x: 0, y: 0, width: 1300, height: 900)
        let shrunkDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, shrunkMain)]
        var retryState = RecordingWindowCaptureGeometry.TrackingState(
            lastFrame: spanningWindow,
            lastDisplayID: 1,
            lastDisplays: beforeDisplays
        )
        let firstAttempt = retryState.evaluateCropped(
            frame: spanningWindow,
            isOnScreen: true,
            displays: shrunkDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 340, height: 500)
        )
        #expect(firstAttempt == .updateSourceRect(CGRect(x: 1100, y: 90, width: 200, height: 500)))
        // Simulate failure (no commit); next poll with stationary frame must still request the updated crop.
        let secondAttempt = retryState.evaluateCropped(
            frame: spanningWindow,
            isOnScreen: true,
            displays: shrunkDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 340, height: 500)
        )
        #expect(secondAttempt == .updateSourceRect(CGRect(x: 1100, y: 90, width: 200, height: 500)))
        retryState.commit(frame: spanningWindow, displays: shrunkDisplays)
        let afterCommit = retryState.evaluateCropped(
            frame: spanningWindow,
            isOnScreen: true,
            displays: shrunkDisplays,
            displayID: 1,
            sourceRect: CGRect(x: 1100, y: 90, width: 200, height: 500)
        )
        #expect(afterCommit == .unchanged)

        // 3. Uncropped path: hot-plug while minimized preserves topology change until window restores on-screen.
        var uncroppedState = RecordingWindowCaptureGeometry.TrackingState(
            lastFrame: spanningWindow,
            lastDisplayID: 1,
            lastDisplays: beforeDisplays
        )
        #expect(uncroppedState.evaluateUncropped(frame: spanningWindow, isOnScreen: false, displays: afterDisplays) == nil)
        let restoredMove = uncroppedState.evaluateUncropped(frame: spanningWindow, isOnScreen: true, displays: afterDisplays)
        #expect(restoredMove?.displayID == 2)
        #expect(restoredMove?.frame == spanningWindow)
    }

    @Test("Topology shift with unchanged local crop commits lastFrame while preserving sub-pixel drift accumulation")
    func topologyShiftWithIdenticalLocalCropCommitsLastFrame() {
        let secondaryBefore = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let secondaryAfter = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let displaysBefore: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, secondaryBefore)]
        let displaysAfter: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, secondaryAfter)]
        let initialFrame = CGRect(x: 1740, y: 100, width: 640, height: 420) // local x = 300
        let shiftedFrame = CGRect(x: 1580, y: 100, width: 640, height: 420) // local x = 300 on shifted display
        let localRect = CGRect(x: 300, y: 100, width: 640, height: 420)

        var state = RecordingWindowCaptureGeometry.TrackingState(
            lastFrame: initialFrame,
            lastDisplayID: 2,
            lastDisplays: displaysBefore
        )

        // Sub-pixel jitter on unchanged topology must NOT advance lastFrame (cumulative drift preserved).
        let jitterFrame = CGRect(x: 1740.3, y: 100, width: 640, height: 420)
        #expect(state.evaluateCropped(
            frame: jitterFrame, isOnScreen: true, displays: displaysBefore, displayID: 2, sourceRect: localRect
        ) == .unchanged)
        let jitterCommitted = state.commitUnchanged(frame: jitterFrame, displays: displaysBefore)
        #expect(!jitterCommitted)
        #expect(state.lastFrame == initialFrame)

        // Display origin shifts 1440 -> 1280 and window shifts 1740 -> 1580: local crop stays 300 (.unchanged),
        // but commitUnchanged must advance lastFrame to 1580 so returning to 1740 updates sourceRect to 460.
        #expect(state.evaluateCropped(
            frame: shiftedFrame, isOnScreen: true, displays: displaysAfter, displayID: 2, sourceRect: localRect
        ) == .unchanged)
        let shiftedCommitted = state.commitUnchanged(frame: shiftedFrame, displays: displaysAfter)
        #expect(shiftedCommitted)
        #expect(state.lastFrame == shiftedFrame)

        let returnedTo1740 = state.evaluateCropped(
            frame: initialFrame, isOnScreen: true, displays: displaysAfter, displayID: 2, sourceRect: localRect
        )
        #expect(returnedTo1740 == .updateSourceRect(CGRect(x: 460, y: 100, width: 640, height: 420)))
    }

    @Test("ClickHighlightWindow updates its frame and contentView bounds when display resolution changes")
    @MainActor
    func clickHighlightUpdatesScreenFrame() {
        let window = ClickHighlightWindow(displayID: CGMainDisplayID())
        defer { window.close() }
        let resized = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        window.updateScreenFrame(resized)
        #expect(window.frame == resized)
        #expect(window.contentView?.frame == NSRect(origin: .zero, size: resized.size))
    }
}
