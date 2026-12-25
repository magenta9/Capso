import AppKit
import SwiftUI

/// Boundary 2 — Three-Tier Material Architecture locked in `.stitch/DESIGN.md`.
enum CapsoMaterialTier: Sendable, Equatable {
    /// Tier 1: Always Dark Translucent HUD Glass (`C1`, `C2` Cockpit & Preview, `C5` Quick Access & Floating Pin, `C1–C5` Toasts).
    case darkHUD
    /// Tier 2: Unified Locked `.darkAqua` Dark Studio Ramp (`C3` Image/Subtitle Studio, `C4` Video Recording Editor).
    case darkStudio
    /// Tier 3: Adaptive Light/Dark Utilities (`C5` OCR & Translation, `C6` Settings & Cloud Share).
    case adaptiveUtility
}

/// Surface polarity for Tier-1 passive toasts (`ToastPresenter.shared`).
enum ToastSurface: Sendable, Equatable {
    /// Always Dark HUD Glass for C1–C5 overlays and editors.
    case darkHUD
    /// Adaptive Light/Dark glass for C6 Settings & Cloud Share.
    case adaptive
}

/// Surface polarity for circular floating chrome controls (`FloatingCloseButton` / `FloatingChromeButton`).
enum FloatingChromeStyle: Sendable, Equatable {
    case adaptive
    case darkHUD
}

/// Surface polarity for `RecoveryButtonStyle` (`Retry`, `Save As…`, `Back`, `Open Settings`).
enum CapsoRecoverySurface: Sendable, Equatable {
    case adaptive
    case darkHUD
}

/// Single-source visual tokens matching `.stitch/DESIGN.md` (`8c7e05e`).
enum CapsoPalette {
    // MARK: Tier 1 — Always Dark Translucent HUD Glass
    static let darkHUDFill = Color(red: 24 / 255, green: 28 / 255, blue: 36 / 255).opacity(0.90)
    static let darkHUDToastFill = Color(red: 24 / 255, green: 28 / 255, blue: 36 / 255).opacity(0.92)
    static let darkHUDControlFill = Color(red: 24 / 255, green: 28 / 255, blue: 36 / 255).opacity(0.90)
    static let darkHUDControlHoverFill = Color(red: 36 / 255, green: 40 / 255, blue: 48 / 255).opacity(0.96)
    static let darkHUDRim = Color.white.opacity(0.20)
    static let darkHUDControlHover = Color.white.opacity(0.14)

    // MARK: Tier 2 — Unified Locked Dark Studio Ramp (C3 & C4)
    static let studioCanvas = Color(red: 31 / 255, green: 31 / 255, blue: 31 / 255)      // #1F1F1F
    static let studioChrome = Color(red: 38 / 255, green: 39 / 255, blue: 43 / 255)      // #26272B
    static let studioTimeline = Color(red: 44 / 255, green: 46 / 255, blue: 51 / 255)    // #2C2E33
    static let studioHairline = Color.white.opacity(0.09)
    static let studioCardFill = Color.white.opacity(0.04)
    static let studioCardBorder = Color.white.opacity(0.08)
    static let studioMutedText = Color(red: 179 / 255, green: 180 / 255, blue: 187 / 255) // #B3B4BB
    static let studioNeutralThumb = Color.white.opacity(0.20)

    // MARK: Surface-Scoped Accents & Semantics
    static let darkAccent = Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255)      // #0A84FF
    static let lightAccent = Color(red: 0 / 255, green: 122 / 255, blue: 255 / 255)      // #007AFF
    static let darkWarning = Color(red: 255 / 255, green: 148 / 255, blue: 0 / 255)      // #FF9400
    static let lightWarning = Color(red: 199 / 255, green: 102 / 255, blue: 0 / 255)     // #C76600
    static let destructiveRed = Color(red: 255 / 255, green: 59 / 255, blue: 48 / 255)   // #FF3B30
    static let startCaptureGreen = Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)// #30D158
    static let recordActionRed = Color(red: 201 / 255, green: 38 / 255, blue: 51 / 255)  // #C92633
    static let recordStatusCoral = Color(red: 255 / 255, green: 115 / 255, blue: 115 / 255) // #FF7373
    static let playheadYellow = Color(red: 255 / 255, green: 214 / 255, blue: 10 / 255)  // #FFD60A
    static let trimHandleAmber = Color(red: 255 / 255, green: 159 / 255, blue: 10 / 255) // #FF9F0A (video trim ONLY)
    static let subtitleGuideCyan = Color(red: 0 / 255, green: 214 / 255, blue: 255 / 255)// #00D6FF
    static let lightFloatingBorder = Color(red: 24 / 255, green: 34 / 255, blue: 48 / 255).opacity(0.16)

    // MARK: AppKit NSColor Equivalents
    static let nsDarkHUDControlFill = NSColor(srgbRed: 24 / 255, green: 28 / 255, blue: 36 / 255, alpha: 0.90)
    static let nsDarkHUDControlHoverFill = NSColor(srgbRed: 36 / 255, green: 40 / 255, blue: 48 / 255, alpha: 0.96)
    static let nsDarkHUDRim = NSColor.white.withAlphaComponent(0.20)
    static let nsDarkAccent = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 255 / 255, alpha: 1)
    static let nsLightAccent = NSColor(srgbRed: 0 / 255, green: 122 / 255, blue: 255 / 255, alpha: 1)
    static let nsStudioChrome = NSColor(srgbRed: 38 / 255, green: 39 / 255, blue: 43 / 255, alpha: 1)
    static let nsStudioCanvas = NSColor(srgbRed: 31 / 255, green: 31 / 255, blue: 31 / 255, alpha: 1)
}

@MainActor
extension NSWindow {
    /// Locks window, titlebar, and AppKit `NSMenu`/`NSButton` appearance to the container's Boundary 2 tier.
    func applyCapsoTier(_ tier: CapsoMaterialTier) {
        switch tier {
        case .darkHUD, .darkStudio:
            appearance = NSAppearance(named: .darkAqua)
        case .adaptiveUtility:
            appearance = nil
        }
    }
}

extension View {
    /// Tier 1 Always Dark Translucent HUD Glass (`rgba(24,28,36,0.90)` + `0.5pt white@20%` specular rim).
    func capsoDarkHUDGlass(
        cornerRadius: CGFloat = 13,
        fill: Color = CapsoPalette.darkHUDFill,
        shadowRadius: CGFloat = 9,
        shadowY: CGFloat = 4
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(shape.fill(fill))
            .overlay(shape.stroke(CapsoPalette.darkHUDRim, lineWidth: 0.5).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.28), radius: shadowRadius, y: shadowY)
            .environment(\.colorScheme, .dark)
    }
}

/// Uppercase inspector section kicker placed OUTSIDE/ABOVE `CapsoInspectorCard` in both C3 and C4.
struct CapsoInspectorSectionHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.8)
            .foregroundStyle(CapsoPalette.studioMutedText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
    }
}

/// Unified `8pt`-corner Dark Studio inspector card shared by C3 Image Studio and C4 Video Editor.
struct CapsoInspectorCard<Content: View>: View {
    var padding: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content()
            .padding(padding)
            .background(CapsoPalette.studioCardFill, in: shape)
            .overlay(shape.stroke(CapsoPalette.studioCardBorder, lineWidth: 0.5).allowsHitTesting(false))
    }
}

/// Secondary Dark Studio inspector segmented control using macOS-native neutral elevated thumbs (`white@20%`)
/// rather than `#0A84FF` blue fills, reserving blue strictly for top-level mode switchers and primary CTAs.
struct CapsoNeutralSegmentedControl<Selection: Hashable>: View {
    struct Option: Identifiable {
        let value: Selection
        let label: String
        let systemImage: String?

        var id: Selection { value }

        init(value: Selection, label: String, systemImage: String? = nil) {
            self.value = value
            self.label = label
            self.systemImage = systemImage
        }
    }

    let options: [Option]
    @Binding var selection: Selection
    var fontSize: CGFloat = 11
    var controlHeight: CGFloat = 24

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    HStack(spacing: 4) {
                        if let systemImage = option.systemImage {
                            Image(systemName: systemImage)
                                .font(.system(size: fontSize, weight: .medium))
                        }
                        if !option.label.isEmpty {
                            Text(option.label)
                                .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.white : CapsoPalette.studioMutedText)
                    .frame(maxWidth: .infinity)
                    .frame(height: controlHeight - 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSelected ? CapsoPalette.studioNeutralThumb : Color.clear)
                            .shadow(color: isSelected ? .black.opacity(0.28) : .clear, radius: 1.5, y: 0.5)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: controlHeight)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.black.opacity(0.26))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }
}
