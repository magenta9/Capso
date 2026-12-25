import AppKit
import CameraKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class CameraPiPQuickPillTests: XCTestCase {
    private func makeSettings(suffix: String) throws -> (AppSettings, String) {
        let suite = "CameraPiPQuickPillTests.\(suffix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (AppSettings(defaults: defaults), suite)
    }

    // MARK: - CameraPiPQuickPillWindow Shell & Exclusion

    func testQuickPillPanelPropertiesAndExclusionWindowReadiness() throws {
        let (settings, suite) = try makeSettings(suffix: "Shell")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        defer { pip.close() }

        let initialPiPFrame = pip.frame
        let exclusionWindow = try XCTUnwrap(pip.quickPillWindowForExclusion)
        let pill = try XCTUnwrap(pip.quickPillWindowForTesting)
        XCTAssertTrue(exclusionWindow === pill)

        XCTAssertFalse(pill.canBecomeKey)
        XCTAssertFalse(pill.canBecomeMain)
        XCTAssertTrue(pill.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(pill.hidesOnDeactivate)
        XCTAssertEqual(pill.sharingType, .none)
        XCTAssertEqual(pill.appearance?.name, .darkAqua)
        XCTAssertGreaterThan(pill.windowNumber, 0)
        XCTAssertEqual(pill.alphaValue, 0, accuracy: 0.001)
        XCTAssertTrue(pill.ignoresMouseEvents)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting)

        pip.show()
        XCTAssertEqual(pip.frame, initialPiPFrame, "Showing PiP must not mutate CameraPiPWindow.frame")
        XCTAssertTrue(pill.parent === pip, "Quick pill should attach as child window when PiP is shown")
        XCTAssertTrue(pill.isVisible, "Quick pill should be ordered in for SCK exclusion while transparent")
        XCTAssertEqual(pill.sharingType, .none)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting, "Quick pill stays hidden until hovered")
    }

    // MARK: - Quick Pill Actions (4 Shapes, Mirror, Presentation)

    func testQuickPillShapeMirrorAndPresentationActions() throws {
        let (settings, suite) = try makeSettings(suffix: "Actions")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.cameraShape = .circle
        settings.cameraMirror = true

        let recordingFrame = CGRect(x: 120, y: 120, width: 640, height: 480)
        let pip = CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: settings,
            recordingFrame: recordingFrame
        )
        defer { pip.close() }

        let pill = try XCTUnwrap(pip.quickPillWindowForTesting)
        XCTAssertTrue(pill.state.canEnterPresentationMode)
        let widthWithPresentation = pill.preferredPillSize.width

        for shape in [CameraShape.square, .landscape, .portrait, .circle] {
            pill.triggerShape(shape)
            XCTAssertEqual(settings.cameraShape, shape)
            XCTAssertEqual(pill.state.selectedShape, shape)
            let expectedSize = CameraPiPWindow.windowSize(shape: shape, settings: settings)
            XCTAssertEqual(pip.frame.width, expectedSize.width, accuracy: 1.0)
            XCTAssertEqual(pip.frame.height, expectedSize.height, accuracy: 1.0)
        }

        pill.triggerMirrorToggle()
        XCTAssertFalse(settings.cameraMirror)
        XCTAssertFalse(pill.state.isMirrored)

        pill.triggerMirrorToggle()
        XCTAssertTrue(settings.cameraMirror)
        XCTAssertTrue(pill.state.isMirrored)

        // Removing recordingFrame hides the Presentation button and shrinks pill width cleanly.
        pip.updateRecordingFrame(nil, reposition: false)
        XCTAssertFalse(pill.state.canEnterPresentationMode)
        XCTAssertLessThan(pill.preferredPillSize.width, widthWithPresentation)
    }

    // MARK: - Click-Through Hover Safety & Grace Window

    func testQuickPillRevealsUnderClickThroughAndHonorsHoverGraceWindow() throws {
        let (settings, suite) = try makeSettings(suffix: "ClickThrough")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.cameraPiPClickThrough = true
        settings.cameraPiPFadeOnHover = true

        let pip = CameraPiPWindow(cameraManager: CameraManager(), settings: settings)
        defer { pip.close() }
        let pill = try XCTUnwrap(pip.quickPillWindowForTesting)

        // Hovering PiP engages PiP click-through while still revealing interactive quick pill.
        pip.setPointerInsideForTesting(true)
        XCTAssertTrue(pip.ignoresMouseEvents)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)
        XCTAssertEqual(pill.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertFalse(pill.ignoresMouseEvents, "Quick pill must remain clickable while PiP is click-through")

        // Leaving PiP starts hover grace so moving across the 8pt gap to the pill keeps it visible.
        pip.setPointerInsideForTesting(false)
        XCTAssertTrue(pip.hasPendingQuickPillHideGraceForTesting)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // Entering the pill cancels the grace timer and keeps the pill visible.
        pip.setPointerInsideQuickPillForTesting(true)
        XCTAssertFalse(pip.hasPendingQuickPillHideGraceForTesting)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // Leaving the pill starts grace again, and expiring grace hides the pill cleanly.
        pip.setPointerInsideQuickPillForTesting(false)
        XCTAssertTrue(pip.hasPendingQuickPillHideGraceForTesting)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        pip.expireQuickPillHideGraceForTesting()
        XCTAssertFalse(pip.hasPendingQuickPillHideGraceForTesting)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting)
        XCTAssertEqual(pill.alphaValue, 0.0, accuracy: 0.001)
        XCTAssertTrue(pill.ignoresMouseEvents)
    }

    // MARK: - Suppression During Presentation, Drag, Resize & Open Context Menu

    func testQuickPillSuppressedDuringPresentationDragResizeAndContextMenu() throws {
        let (settings, suite) = try makeSettings(suffix: "Suppression")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let recordingFrame = CGRect(x: 100, y: 100, width: 640, height: 480)
        let pip = CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: settings,
            recordingFrame: recordingFrame
        )
        defer { pip.close() }

        pip.setPointerInsideForTesting(true)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // 1. Suppresses during drag.
        pip.setWindowDraggingForTesting(true)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting)
        pip.setWindowDraggingForTesting(false)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // 2. Suppresses during resize.
        pip.setResizingForTesting(true)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting)
        pip.setResizingForTesting(false)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // 3. Suppresses while context menu is open.
        pip.setContextMenuOpenForTesting(true)
        XCTAssertFalse(pip.isQuickPillVisibleForTesting)
        pip.setContextMenuOpenForTesting(false)
        XCTAssertTrue(pip.isQuickPillVisibleForTesting)

        // 4. Suppresses in fullscreen presentation mode.
        let presentedPiP = CameraPiPWindow(
            cameraManager: CameraManager(),
            settings: settings,
            recordingFrame: recordingFrame,
            restorationState: CameraPiPRestorationState(
                restoredFrame: CGRect(x: 140, y: 140, width: 180, height: 180),
                presentationModeActive: true
            )
        )
        defer { presentedPiP.close() }
        presentedPiP.setPointerInsideForTesting(true)
        XCTAssertTrue(presentedPiP.presentationModeActive)
        XCTAssertFalse(presentedPiP.isQuickPillVisibleForTesting)
    }

    // MARK: - CaptureSelectionDimensionBadgePanel (Outside Top-Left + Top Exclusion Flip)

    func testDimensionBadgePanelAppearanceFormattingAndOutsideVsInsideFlip() {
        let panel = CaptureSelectionDimensionBadgePanel()
        defer { panel.close() }

        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.hidesOnDeactivate)

        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 875)
        let cockpitBottomY: CGFloat = 815

        // 1. Unclipped selection below top cockpit: places outside top-left (+8pt gap above selectionRect).
        let unclippedSelection = CGRect(x: 180, y: 200, width: 1_074, height: 503)
        panel.update(
            selectionRect: unclippedSelection,
            screenScale: 2.0,
            visibleFrame: visibleFrame,
            topExclusionY: cockpitBottomY
        )

        XCTAssertEqual(panel.displayedText, "1074 × 503 pt · 2148 × 1006 px")
        XCTAssertEqual(panel.frame.height, CaptureSelectionDimensionBadgePanel.badgeHeight)
        XCTAssertEqual(panel.frame.minX, unclippedSelection.minX)
        XCTAssertEqual(panel.frame.minY, unclippedSelection.maxY + 8)
        XCTAssertLessThanOrEqual(panel.frame.maxY, cockpitBottomY)

        // 2. Selection close to top cockpit (aboveY + 26 = 827 > 815): flips cleanly inside top-left.
        let clippedSelection = CGRect(x: 180, y: 290, width: 1_074, height: 503)
        panel.update(
            selectionRect: clippedSelection,
            screenScale: 2.0,
            visibleFrame: visibleFrame,
            topExclusionY: cockpitBottomY
        )

        XCTAssertEqual(panel.frame.minX, clippedSelection.minX + 10)
        XCTAssertEqual(panel.frame.minY, clippedSelection.maxY - CaptureSelectionDimensionBadgePanel.badgeHeight - 10)
        XCTAssertLessThanOrEqual(panel.frame.maxY, cockpitBottomY)

        // 3. Selection extending behind top cockpit: clamps strictly below topExclusionY.
        let overlappingCockpitSelection = CGRect(x: 180, y: 360, width: 1_074, height: 500)
        panel.update(
            selectionRect: overlappingCockpitSelection,
            screenScale: 2.0,
            visibleFrame: visibleFrame,
            topExclusionY: cockpitBottomY
        )

        XCTAssertEqual(panel.frame.minX, overlappingCockpitSelection.minX + 10)
        XCTAssertLessThanOrEqual(panel.frame.maxY, cockpitBottomY)
    }
}
