import AppKit
import SharedKit
import SwiftUI

@MainActor
final class QuickAccessHistoryControls: NSPanel {
    private let host: NSHostingView<HistoryPills>

    /// Child windows follow the card, so keep the placement in its local coordinates.
    static func placement(for card: QuickAccessWindow, frame: CGRect, avoiding frames: [CGRect]) -> CGRect {
        let above = CGRect(x: frame.minX, y: frame.maxY + 8, width: frame.width, height: 28)
        if card.targetScreen.visibleFrame.contains(above), !frames.contains(where: { $0.intersects(above) }) {
            return above.offsetBy(dx: -frame.minX, dy: -frame.minY)
        }
        // Leave Close on the trailing edge and place a second row below pagination.
        let top: CGFloat = card.page.count > 1 ? (card.cardSize == .small ? 34 : 43) : 15
        return CGRect(x: 17, y: frame.height - top - 24, width: frame.width - 64, height: 24)
    }

    // AppKit sends makeKey() to children when restoring a hidden parent. Keep keyboard focus on the card.
    override func makeKey() {}

    init(card: QuickAccessWindow) {
        host = NSHostingView(rootView: HistoryPills(card: card, count: 0, showsLatest: true))
        host.sizingOptions = []
        super.init(
            contentRect: NSRect(x: card.frame.minX, y: card.frame.maxY + 8, width: card.frame.width, height: 28),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        applyCapsoTier(.darkHUD)
        level = card.level
        collectionBehavior = card.collectionBehavior
        animationBehavior = .none
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        contentView = host
    }

    func update(card: QuickAccessWindow, count: Int, showsLatest: Bool) {
        host.rootView = HistoryPills(card: card, count: count, showsLatest: showsLatest, height: frame.height)
    }
}

private struct HistoryPills: View {
    weak var card: QuickAccessWindow?
    let count: Int
    let showsLatest: Bool
    var height: CGFloat = 28
    @State private var hovered: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            pills(historyLabel: true, backLabel: true)
            pills(historyLabel: true, backLabel: false)
            pills(historyLabel: false, backLabel: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(card?.isProtectedFromEviction ?? true)
        .onHover { card?.hoverChanged($0) }
    }

    private func pills(historyLabel: Bool, backLabel: Bool) -> some View {
        HStack(spacing: 0) {
            pill(String(localized: "Recent Screenshots"), icon: "clock.arrow.circlepath", labeled: historyLabel, count: count) {
                card?.onShowHistory?()
            }
            if !showsLatest {
                Spacer(minLength: 6)
                pill(String(localized: "Back to Latest"), icon: "arrow.uturn.backward", labeled: backLabel) {
                    card?.onBackToLatest?()
                }
            }
        }
    }

    private func pill(
        _ title: String, icon: String, labeled: Bool, count: Int? = nil, action: @escaping () -> Void
    ) -> some View {
        Button {
            guard let card, !card.isClosing, !card.isProtectedFromEviction else { return }
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                if labeled { Text(title) }
                if let count {
                    Text(count.formatted())
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(height: height)
            .fixedSize()
            .background(hovered == title ? CapsoPalette.darkHUDControlHoverFill : CapsoPalette.darkHUDFill, in: Capsule())
            .overlay { Capsule().strokeBorder(CapsoPalette.darkHUDRim, lineWidth: 0.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(count?.formatted() ?? "")
        .onHover { hovered = $0 ? title : nil }
    }
}
