import CoreGraphics
import Testing
@testable import CaptureKit

@Suite("RecordingCockpitLayout")
struct RecordingCockpitLayoutTests {
    @Test("Notch-safe top-center origin clears notch and menu bar on built-in and external displays")
    func notchSafeTopCenterOrigin() {
        // 14" MacBook Pro with notch (37pt menu bar, visibleFrame.maxY = 945, screen.maxY = 982)
        let notchedScreen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notchedVisible = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let panelSize = CGSize(width: 540, height: RecordingCockpitLayout.barHeight)

        let notchedOrigin = RecordingCockpitLayout.topCenterOrigin(
            panelSize: panelSize,
            screenFrame: notchedScreen,
            visibleFrame: notchedVisible
        )
        // maxY = min(945 - 8, 982 - 44) = min(937, 938) = 937
        #expect(notchedOrigin.y + panelSize.height == 937)
        #expect(notchedOrigin.x == CGFloat((1512 - 540) / 2))

        // External display with standard 25pt menu bar (visibleFrame.maxY = 1055, screen.maxY = 1080)
        // screen.maxY - 44 = 1036 wins over visibleFrame.maxY - 8 = 1047.
        let externalScreen = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let externalVisible = CGRect(x: 1512, y: 0, width: 1920, height: 1055)
        let externalOrigin = RecordingCockpitLayout.topCenterOrigin(
            panelSize: panelSize,
            screenFrame: externalScreen,
            visibleFrame: externalVisible
        )
        #expect(externalOrigin.y + panelSize.height == 1036)
        #expect(externalOrigin.x == CGFloat(1512 + (1920 - 540) / 2))
    }

    @Test("Selection mode window and setup cockpit share exact 0pt vertical jump on handoff")
    func zeroVerticalJumpBetweenSelectionModeAndCockpit() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)

        let modeFrame = RecordingCockpitLayout.topCenterFrame(
            panelSize: CGSize(width: 480, height: RecordingCockpitLayout.barHeight),
            screenFrame: screen,
            visibleFrame: visible
        )
        let setupFrame = RecordingCockpitLayout.topCenterFrame(
            panelSize: CGSize(width: 540, height: RecordingCockpitLayout.barHeight),
            screenFrame: screen,
            visibleFrame: visible
        )

        #expect(modeFrame.maxY == setupFrame.maxY)
        #expect(modeFrame.minY == setupFrame.minY)
        #expect(modeFrame.midX == setupFrame.midX)
    }

    @Test("Cockpit width morphs and side-docked warning expansion shift teleprompter Y by exactly 0pt")
    func zeroVerticalShiftForDockedTeleprompterAcrossMorphAndWarning() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let teleprompterSize = CGSize(width: 540, height: 220)

        let setupFrame = RecordingCockpitLayout.topCenterFrame(
            panelSize: CGSize(width: 548, height: RecordingCockpitLayout.barHeight),
            screenFrame: screen,
            visibleFrame: visible
        )
        let activeFrame = RecordingCockpitLayout.resizedCockpitFrame(
            currentFrame: setupFrame,
            targetSize: CGSize(width: 380, height: RecordingCockpitLayout.barHeight),
            visibleFrame: visible,
            anchor: .center
        )
        let warningExpandedFrame = RecordingCockpitLayout.resizedCockpitFrame(
            currentFrame: activeFrame,
            targetSize: CGSize(width: 680, height: RecordingCockpitLayout.barHeight),
            visibleFrame: visible,
            anchor: .center
        )

        let teleprompterDuringSetup = RecordingCockpitLayout.dockedTeleprompterFrame(
            cockpitFrame: setupFrame,
            teleprompterSize: teleprompterSize,
            visibleFrame: visible
        )
        let teleprompterDuringActive = RecordingCockpitLayout.dockedTeleprompterFrame(
            cockpitFrame: activeFrame,
            teleprompterSize: teleprompterSize,
            visibleFrame: visible
        )
        let teleprompterDuringWarning = RecordingCockpitLayout.dockedTeleprompterFrame(
            cockpitFrame: warningExpandedFrame,
            teleprompterSize: teleprompterSize,
            visibleFrame: visible
        )

        // Exact 4pt flush gap beneath cockpitPanel.frame.minY across all states
        #expect(teleprompterDuringSetup.maxY == setupFrame.minY - RecordingCockpitLayout.teleprompterDockGap)
        #expect(teleprompterDuringActive.maxY == activeFrame.minY - RecordingCockpitLayout.teleprompterDockGap)
        #expect(teleprompterDuringWarning.maxY == warningExpandedFrame.minY - RecordingCockpitLayout.teleprompterDockGap)

        // Strictly 0pt Y shift across setup -> active -> side-docked silence warning
        #expect(setupFrame.minY == activeFrame.minY)
        #expect(activeFrame.minY == warningExpandedFrame.minY)
        #expect(teleprompterDuringSetup.minY == teleprompterDuringActive.minY)
        #expect(teleprompterDuringActive.minY == teleprompterDuringWarning.minY)
        #expect(teleprompterDuringSetup.maxY == teleprompterDuringWarning.maxY)
    }

    @Test("Teleprompter snap-dock threshold triggers at 16pt and detaches beyond 16pt")
    func teleprompterSnapThreshold() {
        let cockpit = CGRect(x: 500, y: 890, width: 400, height: 44)
        let dockedTopY = cockpit.minY - RecordingCockpitLayout.teleprompterDockGap // 886

        let withinSnap = CGRect(x: 430, y: dockedTopY - 16 - 220, width: 540, height: 220)
        #expect(RecordingCockpitLayout.shouldSnapTeleprompterToCockpit(
            teleprompterFrame: withinSnap,
            cockpitFrame: cockpit
        ))

        let beyondSnap = CGRect(x: 430, y: dockedTopY - 17 - 220, width: 540, height: 220)
        #expect(!RecordingCockpitLayout.shouldSnapTeleprompterToCockpit(
            teleprompterFrame: beyondSnap,
            cockpitFrame: cockpit
        ))

        let horizontallyFarAway = CGRect(x: 1100, y: dockedTopY - 220, width: 540, height: 220)
        #expect(!RecordingCockpitLayout.shouldSnapTeleprompterToCockpit(
            teleprompterFrame: horizontallyFarAway,
            cockpitFrame: cockpit
        ))
    }
}
