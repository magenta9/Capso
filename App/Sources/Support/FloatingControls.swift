import AppKit
import SwiftUI

extension NSColor {
    static let recoveryWarning = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 1, green: 148/255, blue: 0, alpha: 1)
        }
        return NSColor(srgbRed: 199/255, green: 102/255, blue: 0, alpha: 1)
    }

    static let floatingChromeInk = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor.white.withAlphaComponent(0.94)
        }
        return NSColor(srgbRed: 54/255, green: 60/255, blue: 68/255, alpha: 1)
    }

    static let floatingChromeFill = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 34/255, green: 36/255, blue: 40/255, alpha: 0.84)
        }
        return NSColor.white.withAlphaComponent(0.93)
    }

    static let floatingChromeHoverFill = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 48/255, green: 51/255, blue: 56/255, alpha: 0.94)
        }
        return NSColor.white
    }

    static let floatingChromeBorder = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor.white.withAlphaComponent(0.20)
        }
        return NSColor.black.withAlphaComponent(0.14)
    }
}

struct FloatingCloseButton: View {
    var label = String(localized: "Close")
    var hitSize: CGFloat = 24
    var circleSize: CGFloat = 24
    var overImage = false
    var style: FloatingChromeStyle = .adaptive
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        let dark = style == .darkHUD || scheme == .dark
        let ink = Color(red: 54/255, green: 60/255, blue: 68/255)
        let fill: Color = if style == .darkHUD {
            hovered ? CapsoPalette.darkHUDControlHoverFill : CapsoPalette.darkHUDControlFill
        } else if dark && overImage {
            Color(red: 34/255, green: 36/255, blue: 40/255).opacity(hovered ? 0.94 : 0.84)
        } else if dark {
            Color.white.opacity(hovered ? 0.21 : 0.12)
        } else {
            Color.white.opacity(hovered ? 1 : 0.93)
        }
        let border: Color = if style == .darkHUD {
            CapsoPalette.darkHUDRim
        } else {
            dark ? .white.opacity(0.18) : .black.opacity(0.14)
        }

        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: circleSize >= 30 ? 16 : 12, weight: .semibold))
                .foregroundStyle(dark ? .white : ink)
                .frame(width: circleSize, height: circleSize)
                .background(fill, in: Circle())
                .overlay(Circle().strokeBorder(border, lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? ((overImage || style == .darkHUD) ? 0.30 : 0) : 0.12), radius: 2, y: 1)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

/// Dark-mode-adaptive AppKit circular chrome button matching `FloatingCloseButton`
/// while preserving native `NSButton` focus rings and keyboard Tab/Space handling.
@MainActor
final class FloatingChromeButton: NSButton {
    private var isHovered = false
    var chromeStyle: FloatingChromeStyle = .adaptive {
        didSet { updateAppearanceColors() }
    }
    var customTintColor: NSColor? {
        didSet { updateAppearanceColors() }
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }
    override var wantsUpdateLayer: Bool { true }

    override func drawFocusRingMask() {
        NSBezierPath(ovalIn: bounds).fill()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .circular
        isBordered = false
        focusRingType = .exterior
        wantsLayer = true
        layer?.cornerRadius = min(frameRect.width, frameRect.height) / 2
        layer?.borderWidth = 0.5
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        ))
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func updateLayer() {
        super.updateLayer()
        updateAppearanceColors()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearanceColors()
    }

    func updateAppearanceColors() {
        switch chromeStyle {
        case .darkHUD:
            let fill = isHovered ? CapsoPalette.nsDarkHUDControlHoverFill : CapsoPalette.nsDarkHUDControlFill
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = CapsoPalette.nsDarkHUDRim.cgColor
            contentTintColor = customTintColor ?? .white
        case .adaptive:
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let fill = isHovered ? NSColor.floatingChromeHoverFill : NSColor.floatingChromeFill
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = NSColor.floatingChromeBorder.cgColor
                contentTintColor = customTintColor ?? NSColor.floatingChromeInk
            }
        }
    }
}

struct RecoveryButtonStyle: ButtonStyle {
    var primary = true
    var compact = false
    var surface: CapsoRecoverySurface = .adaptive

    func makeBody(configuration: Configuration) -> some View {
        RecoveryButtonBody(
            configuration: configuration,
            primary: primary,
            compact: compact,
            surface: surface
        )
    }
}

private struct RecoveryButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let primary: Bool
    let compact: Bool
    let surface: CapsoRecoverySurface

    @Environment(\.colorScheme) private var colorScheme

    private var isDarkSurface: Bool {
        surface == .darkHUD || colorScheme == .dark
    }

    private var primaryFill: Color {
        isDarkSurface ? CapsoPalette.darkAccent : CapsoPalette.lightAccent
    }

    private var secondaryFill: Color {
        surface == .darkHUD ? Color.white.opacity(0.12) : Color.primary.opacity(0.09)
    }

    private var secondaryInk: Color {
        surface == .darkHUD ? Color.white : Color.primary
    }

    var body: some View {
        configuration.label
            .font(.system(size: compact ? 11 : 13, weight: primary ? .medium : .regular))
            .foregroundStyle(primary ? Color.white : secondaryInk)
            .padding(.horizontal, compact ? 7 : 12)
            .frame(minHeight: compact ? 23 : 24)
            .background(primary ? primaryFill : secondaryFill,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct FailureReason: View {
    let message: String
    var alignment: TextAlignment = .leading

    var body: some View {
        let detail = Text(verbatim: message)
            .multilineTextAlignment(alignment)
            .fixedSize(horizontal: false, vertical: true)
        ViewThatFits(in: .vertical) {
            detail
            ScrollView { detail.frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading) }
        }
    }
}
