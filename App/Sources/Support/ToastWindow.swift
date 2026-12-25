// App/Sources/Support/ToastWindow.swift
import AppKit
import SwiftUI

/// Thin delegating shim over `ToastPresenter.shared` so all existing callers
/// automatically share a single non-overlapping toast presenter with adaptive
/// contrast, Reduce Motion support, VoiceOver announcements, and `.animationBehavior = .none`.
@MainActor
final class ToastWindow: NSPanel {
    /// Padding around the capsule inside the borderless panel so its drop shadow is not clipped.
    static let shadowInset: CGFloat = 12
    /// Target clearance between the screen's visible bottom edge and the visible toast capsule bottom.
    static let visualBottomOffset: CGFloat = 50

    let toastMessage: String
    let resolvedIconColor: NSColor
    let surface: ToastSurface
    private var suppressPresenterNotification = false

    init(
        message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil,
        surface: ToastSurface = .darkHUD
    ) {
        let normalizedColor = ToastPresenter.resolvedIconColor(iconColor)
        self.toastMessage = message
        self.resolvedIconColor = normalizedColor
        self.surface = surface

        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        let screenFrame = targetScreen.visibleFrame
        let view = ToastView(
            message: message,
            icon: icon,
            iconColor: Color(nsColor: normalizedColor),
            surface: surface
        )
        let hostingView = NSHostingView(rootView: view)
        let availableWidth = max(1, min(560, screenFrame.width - 24))
        var size = hostingView.fittingSize
        if size.width > availableWidth {
            hostingView.rootView.width = availableWidth
            size = hostingView.fittingSize
        }
        let origin = NSPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.minY + Self.visualBottomOffset - Self.shadowInset
        )

        super.init(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.applyCapsoTier(surface == .darkHUD ? .darkHUD : .adaptiveUtility)
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = false
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false

        installContent(hostingView)
    }

    func show(autoDismissAfter: TimeInterval = 1.5) {
        ToastPresenter.shared.present(self, autoDismissAfter: autoDismissAfter)
    }

    override func orderOut(_ sender: Any?) {
        if !suppressPresenterNotification {
            ToastPresenter.shared.dismissIfCurrent(self)
        }
        super.orderOut(sender)
    }

    override func close() {
        if !suppressPresenterNotification {
            ToastPresenter.shared.dismissIfCurrent(self)
        }
        super.close()
    }

    func orderOutWithoutNotifyingPresenter() {
        suppressPresenterNotification = true
        super.orderOut(nil)
        suppressPresenterNotification = false
    }

    func performShowPresentation(reduceMotion: Bool) {
        let finalFrame = frame
        if reduceMotion {
            alphaValue = 1
            orderFrontRegardless()
            return
        }

        var startFrame = finalFrame
        startFrame.origin.y -= 20
        setFrame(startFrame, display: false)
        alphaValue = 0
        orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(finalFrame, display: true)
            self.animator().alphaValue = 1
        }
    }

    func performDismissPresentation(
        reduceMotion: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        if reduceMotion {
            orderOutWithoutNotifyingPresenter()
            completion()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                self?.orderOutWithoutNotifyingPresenter()
                completion()
            }
        })
    }
}

private struct ToastView: View {
    let message: String
    let icon: String
    let iconColor: Color
    let surface: ToastSurface
    var width: CGFloat?

    var body: some View {
        let content = HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(iconColor)
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(surface == .darkHUD ? Color.white : Color.primary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .help(message)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)

        Group {
            switch surface {
            case .darkHUD:
                content
                    .background(CapsoPalette.darkHUDToastFill, in: Capsule())
                    .overlay(Capsule().stroke(CapsoPalette.darkHUDRim, lineWidth: 0.5).allowsHitTesting(false))
                    .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
                    .environment(\.colorScheme, .dark)
            case .adaptive:
                content
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false))
                    .shadow(color: .black.opacity(0.20), radius: 8, y: 4)
            }
        }
        .padding(ToastWindow.shadowInset)
        .frame(width: width)
        .fixedSize()
    }
}
