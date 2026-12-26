import AppKit
import SwiftUI

@MainActor
final class PinnedScreenshotChromeView: NSView {
    enum ActionBarMode: Equatable {
        case hidden
        case compact
        case full
    }

    static let horizontalActionBarInset: CGFloat = 10
    static let minActionBarHeight: CGFloat = 100

    private static let buttonSide: CGFloat = 32
    private static let inset: CGFloat = 12
    private static let step = buttonSide + 6
    private static let oneButton = 2 * inset + buttonSide
    private static let twoButtons = oneButton + step
    private static let threeButtons = twoButtons + step

    /// On a strip too thin for the controls, expand only the transparent child panel.
    static func chromeSize(for image: NSSize) -> NSSize {
        let minimumWidth: CGFloat
        if image.height >= threeButtons {
            minimumWidth = oneButton
        } else if image.height >= twoButtons {
            minimumWidth = twoButtons
        } else {
            minimumWidth = threeButtons
        }
        return NSSize(width: max(image.width, minimumWidth), height: max(image.height, oneButton))
    }

    let pinButton: NSButton = FloatingChromeButton()
    let lockButton: NSButton = FloatingChromeButton()
    let closeButton: NSButton = FloatingChromeButton()
    let zoomBadge = NSTextField(labelWithString: "100%")

    private let actionBarModel = FloatingScreenshotActionBarModel()
    internal let actionBarHost: NSHostingView<FloatingScreenshotActionBar>
    private var isHovered = false
    private var isKeyboardFocused = false
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var actionBarMode: ActionBarMode = .hidden

    override var isFlipped: Bool { true }

    var isLocked = false {
        didSet {
            actionBarModel.isLocked = isLocked
            updateLockButton()
            updateActionBarVisibility(animated: false)
        }
    }

    var isPinned = true {
        didSet {
            actionBarModel.isPinned = isPinned
            lockButton.isHidden = !isPinned
            updatePinButton()
            layoutControls()
            updateActionBarVisibility(animated: false)
        }
    }

    internal var isActionBarVisible: Bool {
        !actionBarHost.isHidden && actionBarHost.alphaValue > 0.01
    }

    var actionBarFrameForTesting: NSRect {
        actionBarHost.frame
    }

    var actionBarFittingSizeForTesting: NSSize {
        actionBarHost.fittingSize
    }

    static func estimatedActionBarWidth(
        secondaryCount: Int,
        compact: Bool
    ) -> CGFloat {
        if compact && secondaryCount > 0 {
            return 3 * 26 + 2 * 2 + 10
        }
        let buttonCount = 2 + secondaryCount
        let dividerCount = secondaryCount > 0 ? 1 : 0
        let itemCount = buttonCount + dividerCount
        return CGFloat(buttonCount) * 28 + CGFloat(dividerCount) * 5 + CGFloat(max(0, itemCount - 1)) * 2 + 10
    }

    static func preferredActionBarMode(
        boundsSize: CGSize,
        secondaryCount: Int
    ) -> ActionBarMode {
        guard boundsSize.height >= minActionBarHeight else { return .hidden }
        let availableWidth = boundsSize.width - horizontalActionBarInset * 2
        if availableWidth >= estimatedActionBarWidth(secondaryCount: secondaryCount, compact: false) {
            return .full
        }
        if secondaryCount > 0 && availableWidth >= estimatedActionBarWidth(secondaryCount: secondaryCount, compact: true) {
            return .compact
        }
        return .hidden
    }

    private var secondaryActionCount: Int {
        [
            actionBarModel.onAnnotate != nil,
            actionBarModel.onOCR != nil,
            actionBarModel.onTranslate != nil,
        ].filter { $0 }.count
    }

    func configureActions(
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onAnnotate: (() -> Void)?,
        onOCR: (() -> Void)?,
        onTranslate: (() -> Void)?
    ) {
        actionBarModel.onCopy = onCopy
        actionBarModel.onSave = onSave
        actionBarModel.onAnnotate = onAnnotate
        actionBarModel.onOCR = onOCR
        actionBarModel.onTranslate = onTranslate
        actionBarHost.rootView = FloatingScreenshotActionBar(model: actionBarModel)
        actionBarHost.invalidateIntrinsicContentSize()
        layoutActionBar()
        updateActionBarVisibility(animated: false)
    }

    private func updatePinButton() {
        let name = isPinned ? "pin.fill" : "pin"
        let label = isPinned ? String(localized: "Unpin") : String(localized: "Pin to Screen")
        pinButton.image = Self.symbol(name)
        if let chromeButton = pinButton as? FloatingChromeButton {
            chromeButton.chromeStyle = .darkHUD
            chromeButton.customTintColor = isPinned ? CapsoPalette.nsDarkAccent : nil
        } else {
            pinButton.contentTintColor = isPinned ? CapsoPalette.nsDarkAccent : .white
        }
        pinButton.toolTip = label
        pinButton.setAccessibilityLabel(label)
    }

    private func updateLockButton() {
        let name = isLocked ? "lock.fill" : "lock.open.fill"
        let action = isLocked
            ? String(localized: "Disable Click-Through")
            : String(localized: "Enable Click-Through")
        let tooltip = isLocked
            ? String(localized: "Disable Click-Through — interact with this pin again")
            : String(localized: "Enable Click-Through — let clicks pass through this pin")
        let state = isLocked
            ? String(localized: "Click-Through On")
            : String(localized: "Click-Through Off")
        lockButton.image = Self.symbol(name)
        if let chromeButton = lockButton as? FloatingChromeButton {
            chromeButton.chromeStyle = .darkHUD
            chromeButton.customTintColor = isLocked ? CapsoPalette.nsDarkAccent : nil
        } else {
            lockButton.contentTintColor = isLocked ? CapsoPalette.nsDarkAccent : .white
        }
        lockButton.toolTip = tooltip
        lockButton.setAccessibilityLabel(action)
        lockButton.setAccessibilityValue(state)
    }

    override init(frame frameRect: NSRect) {
        actionBarHost = NSHostingView(rootView: FloatingScreenshotActionBar(model: actionBarModel))
        actionBarHost.sizingOptions = []
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        for button in [pinButton, lockButton, closeButton] {
            button.setAccessibilityElement(true)
            button.setAccessibilityRole(.button)
        }
        updatePinButton()
        addSubview(pinButton)

        updateLockButton()
        addSubview(lockButton)

        if let closeChrome = closeButton as? FloatingChromeButton {
            closeChrome.chromeStyle = .darkHUD
        }
        closeButton.image = Self.symbol("xmark")
        closeButton.setAccessibilityLabel(String(localized: "Close"))
        closeButton.toolTip = String(localized: "Close")
        addSubview(closeButton)

        zoomBadge.alignment = .center
        zoomBadge.font = .systemFont(ofSize: 14, weight: .bold)
        zoomBadge.textColor = .white
        zoomBadge.backgroundColor = CapsoPalette.nsDarkHUDControlFill
        zoomBadge.drawsBackground = true
        zoomBadge.isBordered = false
        zoomBadge.isBezeled = false
        zoomBadge.isEditable = false
        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = 14
        zoomBadge.layer?.borderWidth = 0.5
        zoomBadge.layer?.borderColor = CapsoPalette.nsDarkHUDRim.cgColor
        zoomBadge.layer?.masksToBounds = true
        zoomBadge.alphaValue = 0
        addSubview(zoomBadge, positioned: .below, relativeTo: pinButton)

        actionBarHost.wantsLayer = true
        actionBarHost.layer?.backgroundColor = NSColor.clear.cgColor
        actionBarHost.alphaValue = 0
        actionBarHost.isHidden = true
        addSubview(actionBarHost)
        layoutControls()
        layoutActionBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func layout() {
        super.layout()
        layoutControls()
        updateActionBarVisibility(animated: false)
    }

    /// A manually zoomed image can extend beyond the display while locked.
    private var controlBounds: NSRect {
        guard let window, let visible = window.screen?.visibleFrame,
              !visible.contains(window.frame) else { return bounds }
        let clipped = bounds.intersection(convert(window.convertFromScreen(visible), from: nil))
        guard !clipped.isNull, Self.chromeSize(for: clipped.size) == clipped.size else { return bounds }
        return clipped
    }

    private func layoutControls() {
        let area = controlBounds
        let inset = Self.inset
        let step = Self.step
        let side = Self.buttonSide
        let stacked = area.width < Self.twoButtons
        let oneRow = area.width >= Self.threeButtons
        let top = area.minY + inset
        closeButton.frame = NSRect(x: area.maxX - inset - side, y: top, width: side, height: side)
        pinButton.frame = NSRect(x: area.minX + inset, y: stacked ? top + step : top, width: side, height: side)
        lockButton.frame = pinButton.frame.offsetBy(dx: oneRow ? step : 0, dy: oneRow ? 0 : step)

        let width = min(68, max(0, area.width - 4))
        var badge = NSRect(x: area.midX - width / 2, y: top + 2, width: width, height: 28)
        let leading = lockButton.isHidden ? pinButton.frame : pinButton.frame.union(lockButton.frame)
        if badge.intersects(leading) || badge.intersects(closeButton.frame) {
            let gap = closeButton.frame.minX - leading.maxX
            if oneRow && gap >= width {
                badge.origin.x = leading.maxX + (gap - width) / 2
            } else {
                badge.origin.y = leading.maxY + 6
            }
        }
        zoomBadge.frame = badge
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep transparent areas click-through so dragging, resizing, zoom, and
        // context menus pass straight to the screenshot panel underneath.
        // Pin stays visible and clickable even while locked so the user can always unpin.
        let localPoint = superview.map { convert(point, from: $0) } ?? point
        if !pinButton.isHidden, pinButton.frame.contains(localPoint) {
            return pinButton
        }
        if !lockButton.isHidden, lockButton.frame.contains(localPoint) {
            return lockButton
        }
        if !closeButton.isHidden, closeButton.frame.contains(localPoint) {
            return closeButton
        }
        if !actionBarHost.isHidden, actionBarHost.alphaValue > 0.01, actionBarHost.frame.contains(localPoint) {
            return actionBarHost.hitTest(localPoint)
        }
        return nil
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    func setHovered(_ hovered: Bool, animated: Bool? = nil) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateActionBarVisibility(animated: animated ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func setKeyboardFocused(_ focused: Bool, animated: Bool? = nil) {
        guard isKeyboardFocused != focused else { return }
        isKeyboardFocused = focused
        updateActionBarVisibility(animated: animated ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func setActionBarCompact(_ compact: Bool) {
        guard actionBarModel.isCompact != compact else { return }
        actionBarModel.isCompact = compact
        actionBarHost.rootView = FloatingScreenshotActionBar(model: actionBarModel)
        actionBarHost.invalidateIntrinsicContentSize()
    }

    @discardableResult
    private func layoutActionBar() -> ActionBarMode {
        let secondaryCount = secondaryActionCount
        let area = controlBounds
        let availableWidth = max(0, area.width - Self.horizontalActionBarInset * 2)
        var mode = Self.preferredActionBarMode(
            boundsSize: area.size,
            secondaryCount: secondaryCount
        )

        if mode != .hidden {
            setActionBarCompact(mode == .compact)
            actionBarHost.layoutSubtreeIfNeeded()
            var fitting = actionBarHost.fittingSize
            if mode == .full && fitting.width > availableWidth + 1 && secondaryCount > 0 {
                mode = .compact
                setActionBarCompact(true)
                actionBarHost.layoutSubtreeIfNeeded()
                fitting = actionBarHost.fittingSize
            }
            let height: CGFloat = 34
            let y = area.maxY - height - Self.inset
            let controlsBottom = isPinned ? lockButton.frame.maxY : pinButton.frame.maxY
            if fitting.width > availableWidth + 1 || y < controlsBottom + 6 {
                mode = .hidden
            } else {
                // A manually sized hosting view can report zero before its first layout.
                let width = fitting.width > 0 ? ceil(fitting.width)
                    : Self.estimatedActionBarWidth(secondaryCount: secondaryCount, compact: mode == .compact)
                let x = area.midX - width / 2
                actionBarHost.frame = NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
            }
        }

        actionBarMode = mode
        return mode
    }

    private func updateActionBarVisibility(animated: Bool) {
        let mode = layoutActionBar()
        let shouldShow = !isLocked && mode != .hidden && (isHovered || !isPinned || isKeyboardFocused)
        zoomBadge.isHidden = !controlBounds.contains(zoomBadge.frame)
            || (shouldShow && actionBarHost.frame.intersects(zoomBadge.frame))
        if shouldShow {
            actionBarHost.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    actionBarHost.animator().alphaValue = 1
                }
            } else {
                actionBarHost.alphaValue = 1
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.15
                    actionBarHost.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.actionBarHost.alphaValue < 0.05 else { return }
                        self.actionBarHost.isHidden = true
                    }
                })
            } else {
                actionBarHost.alphaValue = 0
                actionBarHost.isHidden = true
            }
        }
    }

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
    }

    func showZoom(_ scalePercent: Int) {
        zoomBadge.stringValue = "\(scalePercent)%"
        zoomBadge.alphaValue = 1

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                zoomBadge.animator().alphaValue = 1
            }
        }

        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideZoomBadge), object: nil)
        perform(#selector(hideZoomBadge), with: nil, afterDelay: 0.9)
    }

    @objc private func hideZoomBadge() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            zoomBadge.alphaValue = 0
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            zoomBadge.animator().alphaValue = 0
        }
    }
}

@MainActor
@Observable
final class FloatingScreenshotActionBarModel {
    var isPinned = true
    var isLocked = false
    var isCompact = false
    @ObservationIgnored var onCopy: (() -> Void)?
    @ObservationIgnored var onSave: (() -> Void)?
    @ObservationIgnored var onAnnotate: (() -> Void)?
    @ObservationIgnored var onOCR: (() -> Void)?
    @ObservationIgnored var onTranslate: (() -> Void)?

    var hasSecondaryActions: Bool {
        onAnnotate != nil || onOCR != nil || onTranslate != nil
    }
}

struct FloatingScreenshotActionBar: View {
    let model: FloatingScreenshotActionBarModel

    private var buttonWidth: CGFloat {
        model.isCompact ? 26 : 28
    }

    var body: some View {
        HStack(spacing: 2) {
            if !model.isCompact && model.hasSecondaryActions {
                if let onAnnotate = model.onAnnotate {
                    actionButton(
                        symbol: "pencil.tip.crop.circle",
                        label: String(localized: "Annotate"),
                        action: onAnnotate
                    )
                }
                if let onOCR = model.onOCR {
                    actionButton(
                        symbol: "text.viewfinder",
                        label: String(localized: "Extract Text"),
                        action: onOCR
                    )
                }
                if let onTranslate = model.onTranslate {
                    actionButton(
                        symbol: "character.bubble",
                        label: String(localized: "Translate"),
                        action: onTranslate
                    )
                }
                divider
            }

            actionButton(
                symbol: "doc.on.doc",
                label: String(localized: "Copy")
            ) {
                model.onCopy?()
            }
            actionButton(
                symbol: "square.and.arrow.down",
                label: String(localized: "Save"),
                primary: true
            ) {
                model.onSave?()
            }

            if model.isCompact && model.hasSecondaryActions {
                compactOverflowMenu
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .capsoDarkHUDGlass(cornerRadius: 999, shadowRadius: 6, shadowY: 2)
    }

    private var compactOverflowMenu: some View {
        FloatingBarOverflowMenu(width: buttonWidth) {
            if let onAnnotate = model.onAnnotate {
                Button(action: onAnnotate) {
                    Label(String(localized: "Annotate"), systemImage: "pencil.tip.crop.circle")
                }
            }
            if let onOCR = model.onOCR {
                Button(action: onOCR) {
                    Label(String(localized: "Extract Text"), systemImage: "text.viewfinder")
                }
            }
            if let onTranslate = model.onTranslate {
                Button(action: onTranslate) {
                    Label(String(localized: "Translate"), systemImage: "character.bubble")
                }
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    private func actionButton(
        symbol: String,
        label: String,
        primary: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        FloatingBarIconButton(
            symbol: symbol,
            label: label,
            width: buttonWidth,
            primary: primary,
            tint: tint,
            action: action
        )
    }
}

private struct FloatingBarIconButton: View {
    let symbol: String
    let label: String
    var width: CGFloat = 28
    var primary = false
    var tint: Color?
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: width < 28 ? 12 : 13, weight: .medium))
                .foregroundStyle(primary ? Color.white : (tint ?? Color.white.opacity(hovered ? 1 : 0.85)))
                .frame(width: width, height: 26)
                .background(
                    primary
                        ? CapsoPalette.darkAccent.opacity(hovered ? 1.0 : 0.90)
                        : (hovered ? CapsoPalette.darkHUDControlHover : Color.clear),
                    in: Capsule()
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

private struct FloatingBarOverflowMenu<Content: View>: View {
    let width: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Menu {
            content()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(hovered ? 1 : 0.85))
                .frame(width: width, height: 26)
                .background(hovered ? CapsoPalette.darkHUDControlHover : Color.clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .accessibilityLabel(Text("More actions"))
        .help(Text("More actions"))
    }
}
