import AppKit
import CaptureKit
import Observation
import SharedKit
import SwiftUI

@MainActor
@Observable
private final class CaptureSelectionDimensionBadgeState {
    var text: String = ""
}

private struct CaptureSelectionDimensionBadgeView: View {
    let state: CaptureSelectionDimensionBadgeState

    var body: some View {
        Text(state.text)
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, CaptureSelectionDimensionBadgePanel.horizontalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .capsoDarkHUDGlass(
                cornerRadius: CaptureSelectionDimensionBadgePanel.cornerRadius,
                shadowRadius: 0,
                shadowY: 0
            )
    }
}

/// Dedicated non-activating `NSPanel` displaying the C2 outside top-left selection
/// dimension badge (`W × H pt · PW × PH px`) without expanding or clipping
/// `StageSelectionFrameWindow`'s `SelectionBorderGeometry.windowFrame`.
@MainActor
final class CaptureSelectionDimensionBadgePanel: NSPanel {
    static let badgeHeight: CGFloat = 26
    static let cornerRadius: CGFloat = 6
    static let horizontalPadding: CGFloat = 8

    private let state = CaptureSelectionDimensionBadgeState()
    private let measurementFont = NSFont.safeMonospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private var cachedText: String = ""
    private var cachedBadgeSize = CGSize(width: 120, height: badgeHeight)

    private(set) var displayedText: String = ""

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(level: NSWindow.Level = OverlayWindowLevel.stageFrame) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: Self.badgeHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = level
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = true
        self.sharingType = .none
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        applyCapsoTier(.darkHUD)

        let host = NSHostingView(rootView: CaptureSelectionDimensionBadgeView(state: state))
        installContent(host)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Updates badge text (`pt · px`) and positions the panel outside top-left above
    /// `selectionRect`, flipping inside top-left only when constrained by `visibleFrame`
    /// or `topExclusionY` (such as the top-center `RecordingCockpitPanel`).
    func update(
        selectionRect: CGRect,
        screenScale: CGFloat,
        visibleFrame: CGRect,
        topExclusionY: CGFloat? = nil
    ) {
        let text = CaptureDimensions.selectionWithPixels(selectionRect.size, scale: screenScale)
        if text != cachedText {
            cachedText = text
            displayedText = text
            state.text = text
            cachedBadgeSize = measuredBadgeSize(for: text)
        }

        let constrainedBounds = Self.constrainedVisibleFrame(
            visibleFrame,
            topExclusionY: topExclusionY,
            minimumHeight: cachedBadgeSize.height
        )
        let origin = CaptureSelectionChromeLayout.dimensionHUDOrigin(
            selectionRect: selectionRect,
            hudSize: cachedBadgeSize,
            in: constrainedBounds
        )
        let targetFrame = CGRect(origin: origin, size: cachedBadgeSize)
        if targetFrame != frame {
            setFrame(targetFrame, display: false)
        }
    }

    func show() {
        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }

    static func constrainedVisibleFrame(
        _ visibleFrame: CGRect,
        topExclusionY: CGFloat?,
        minimumHeight: CGFloat = badgeHeight
    ) -> CGRect {
        guard let topExclusionY else { return visibleFrame }
        let clampedMaxY = max(
            visibleFrame.minY + minimumHeight,
            min(visibleFrame.maxY, topExclusionY)
        )
        return CGRect(
            x: visibleFrame.minX,
            y: visibleFrame.minY,
            width: visibleFrame.width,
            height: max(0, clampedMaxY - visibleFrame.minY)
        )
    }

    private func measuredBadgeSize(for text: String) -> CGSize {
        let attributes: [NSAttributedString.Key: Any] = [.font: measurementFont]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let width = ceil(textSize.width + Self.horizontalPadding * 2 + 2)
        return CGSize(width: width, height: Self.badgeHeight)
    }
}
