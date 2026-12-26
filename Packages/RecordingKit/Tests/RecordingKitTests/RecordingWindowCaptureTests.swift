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
        RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: frame, displays: displays, activeDisplayID: 11, activeSourceRect: initial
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
        #expect(move(to: moved) == .rebuildFilter(displayID: 42))
        let crop = try #require(RecordingWindowCaptureGeometry.overlayCrop(
            windowFrame: moved, displays: displays, hasOverlays: true
        ))
        #expect(crop.displayID == 42)
        #expect(crop.sourceRect == initial)
    }

    @Test("Tracking tolerates half-point jitter and measures accumulated motion from the last applied crop")
    func jitterAndCumulativeSubPixelDrift() {
        let jittered = CGRect(x: 99.5, y: 150.5, width: 800.25, height: 499.5)
        #expect(move(to: initial) == .unchanged)
        #expect(move(to: jittered) == .unchanged)

        // Two sub-threshold steps (0.3 + 0.3 = 0.6pt) accumulate against the un-advanced activeSourceRect.
        let activeSourceRect = initial
        let firstDrift = initial.offsetBy(dx: 0.3, dy: 0)
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: firstDrift, displays: displays, activeDisplayID: 11, activeSourceRect: activeSourceRect
        ) == .unchanged)
        let secondDrift = initial.offsetBy(dx: 0.6, dy: 0)
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: secondDrift, displays: displays, activeDisplayID: 11, activeSourceRect: activeSourceRect
        ) == .updateSourceRect(secondDrift))
    }

    @Test("Moving a clipped window without changing the visible rectangle skips the stream update")
    func unchangedVisibleCrop() {
        let update = RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: CGRect(x: 0, y: -120, width: 1440, height: 1200),
            displays: displays, activeDisplayID: 11, activeSourceRect: main
        )
        #expect(update == .unchanged)
    }

    @Test("A newly installed display filter retries an unapplied crop even when the window stays still")
    func pendingCrop() {
        let update = RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: initial, displays: displays, activeDisplayID: 11, activeSourceRect: nil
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
        #expect(move(to: offscreen) == .rebuildFilter(displayID: nil))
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

    @Test("Stationary window after hot-plug, including while minimized, rebuilds on restore without minimized thrash")
    func hotPluggingAndMinimizedRestore() {
        let spanningWindow = CGRect(x: 1100, y: 90, width: 800, height: 500)
        let rightDisplay = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let afterDisplays: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, rightDisplay)]
        let initialSourceRect = CGRect(x: 1100, y: 90, width: 340, height: 500)

        // Cropped path: minimized window during hot-plug must return .unchanged rather than thrashing.
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: spanningWindow,
            isOnScreen: false,
            displays: afterDisplays,
            activeDisplayID: 1,
            activeSourceRect: initialSourceRect
        ) == .unchanged)

        // Restoring at identical coordinates now intersects newly connected display 2 more (460px vs 340px).
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: spanningWindow,
            isOnScreen: true,
            displays: afterDisplays,
            activeDisplayID: 1,
            activeSourceRect: initialSourceRect
        ) == .rebuildFilter(displayID: 2))

        // Uncropped path: minimized during hot-plug emits nothing; restore emits newly connected display 2.
        #expect(RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: spanningWindow,
            isOnScreen: false,
            displays: afterDisplays,
            activeDisplayID: 1,
            lastNotifiedFrame: spanningWindow,
            lastNotifiedDisplayID: 1
        ) == nil)
        let restoredMove = RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: spanningWindow,
            isOnScreen: true,
            displays: afterDisplays,
            activeDisplayID: 1,
            lastNotifiedFrame: spanningWindow,
            lastNotifiedDisplayID: 1
        )
        #expect(restoredMove?.displayID == 2)
        #expect(restoredMove?.frame == spanningWindow)
    }

    @Test("Failed source-rect update retries on the next tick until activeSourceRect advances")
    func failedSourceRectUpdateRetriesUntilApplied() {
        let spanningWindow = CGRect(x: 1100, y: 90, width: 800, height: 500)
        let shrunkDisplays: [RecordingWindowCaptureGeometry.Display] = [
            (1, CGRect(x: 0, y: 0, width: 1300, height: 900)),
        ]
        var activeSourceRect = CGRect(x: 1100, y: 90, width: 340, height: 500)
        let expectedRect = CGRect(x: 1100, y: 90, width: 200, height: 500)

        let firstAttempt = RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: spanningWindow,
            displays: shrunkDisplays,
            activeDisplayID: 1,
            activeSourceRect: activeSourceRect
        )
        #expect(firstAttempt == .updateSourceRect(expectedRect))

        // Simulate failed updateWindowSourceRect: activeSourceRect stays unchanged -> next tick retries.
        let retryAttempt = RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: spanningWindow,
            displays: shrunkDisplays,
            activeDisplayID: 1,
            activeSourceRect: activeSourceRect
        )
        #expect(retryAttempt == .updateSourceRect(expectedRect))

        // Once updateWindowSourceRect succeeds and advances activeSourceRect, the next tick settles.
        activeSourceRect = expectedRect
        let afterSuccess = RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: spanningWindow,
            displays: shrunkDisplays,
            activeDisplayID: 1,
            activeSourceRect: activeSourceRect
        )
        #expect(afterSuccess == .unchanged)
    }

    @Test("Simultaneous display-origin shift and window move skips redundant crop update and tracks subsequent return")
    func simultaneousDisplayShiftAndWindowMove() {
        let secondaryBefore = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let secondaryAfter = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let displaysBefore: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, secondaryBefore)]
        let displaysAfter: [RecordingWindowCaptureGeometry.Display] = [(1, main), (2, secondaryAfter)]
        let initialFrame = CGRect(x: 1740, y: 100, width: 640, height: 420) // local x = 300
        let shiftedFrame = CGRect(x: 1580, y: 100, width: 640, height: 420) // local x = 300 on shifted display
        let localRect = CGRect(x: 300, y: 100, width: 640, height: 420)

        // Sub-pixel jitter on unchanged topology neither updates crop nor emits notification.
        let jitterFrame = CGRect(x: 1740.3, y: 100, width: 640, height: 420)
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: jitterFrame, displays: displaysBefore, activeDisplayID: 2, activeSourceRect: localRect
        ) == .unchanged)
        #expect(RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: jitterFrame,
            displays: displaysBefore,
            activeDisplayID: 2,
            lastNotifiedFrame: initialFrame,
            lastNotifiedDisplayID: 2
        ) == nil)

        // Display origin shifts 1440 -> 1280 and window shifts 1740 -> 1580: local crop stays 300 (.unchanged),
        // global frame notification still fires, and returning to 1740 updates sourceRect to local x = 460.
        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: shiftedFrame, displays: displaysAfter, activeDisplayID: 2, activeSourceRect: localRect
        ) == .unchanged)
        let shiftNotification = RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: shiftedFrame,
            displays: displaysAfter,
            activeDisplayID: 2,
            lastNotifiedFrame: initialFrame,
            lastNotifiedDisplayID: 2
        )
        #expect(shiftNotification?.frame == shiftedFrame)
        #expect(shiftNotification?.displayID == 2)

        #expect(RecordingWindowCaptureGeometry.croppedTrackingUpdate(
            windowFrame: initialFrame, displays: displaysAfter, activeDisplayID: 2, activeSourceRect: localRect
        ) == .updateSourceRect(CGRect(x: 460, y: 100, width: 640, height: 420)))
    }

    @Test("Same-display resolution change notifies stationary tracked window with updated display frame")
    func sameDisplayResolutionChangeNotifiesStationaryWindow() {
        let stationaryWindow = CGRect(x: 100, y: 100, width: 800, height: 500)
        let beforeDisplay = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let afterDisplay = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        // Unchanged resolution emits nothing.
        #expect(RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: stationaryWindow,
            displays: [(1, beforeDisplay)],
            activeDisplayID: 1,
            lastNotifiedFrame: stationaryWindow,
            lastNotifiedDisplayID: 1,
            lastNotifiedDisplayFrame: beforeDisplay
        ) == nil)

        // Resolution change 1440x900 -> 1920x1080 on the same display must still notify coordinator.
        let resized = RecordingWindowCaptureGeometry.trackedWindowNotification(
            windowFrame: stationaryWindow,
            displays: [(1, afterDisplay)],
            activeDisplayID: 1,
            lastNotifiedFrame: stationaryWindow,
            lastNotifiedDisplayID: 1,
            lastNotifiedDisplayFrame: beforeDisplay
        )
        #expect(resized?.frame == stationaryWindow)
        #expect(resized?.displayID == 1)
        #expect(resized?.displayFrame == afterDisplay)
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
