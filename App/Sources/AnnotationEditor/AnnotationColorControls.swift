import AppKit
import SwiftUI
import AnnotationKit

extension AnnotationColor {
    var localizedDisplayName: String {
        switch self {
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .white: String(localized: "White")
        case .black: String(localized: "Black")
        default: displayName
        }
    }
}

struct AnnotationColorControls: View {
    enum Layout {
        case horizontal
        case inspector
    }

    @Binding var currentColor: AnnotationColor

    var swatchSize: CGFloat = 19
    var spacing: CGFloat = 3
    var selectedRingColor: Color = .accentColor
    /// Raise this when the controls sit in a window above the system color panel's own level.
    var colorPanelLevel: NSWindow.Level = .floating
    var layout: Layout = .horizontal

    @Environment(\.isEnabled) private var isEnabled
    @State private var sampler: NSColorSampler?
    @State private var hexDraft = ""
    @StateObject private var colorPanel = AnnotationColorPanelController()

    var body: some View {
        Group {
            switch layout {
            case .horizontal:
                HStack(spacing: spacing) {
                    swatchesRow
                    customColorButton
                    eyedropperButton
                    hexControls(fieldWidth: 62)
                }
            case .inspector:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 0) {
                        ForEach(AnnotationColor.allCases, id: \.self) { color in
                            swatchButton(for: color)
                                .frame(maxWidth: .infinity)
                        }
                    }

                    HStack(spacing: 6) {
                        customColorButton
                        eyedropperButton
                        Spacer(minLength: 4)
                        hexControls(fieldWidth: 82)
                    }
                }
            }
        }
        .opacity(isEnabled ? 1 : 0.4)
        .onAppear {
            hexDraft = currentColor.hexRGB
        }
        .onChange(of: currentColor) { _, newColor in
            if hexDraft.uppercased() != newColor.hexRGB.uppercased() {
                hexDraft = newColor.hexRGB
            }
        }
    }

    private var swatchesRow: some View {
        ForEach(AnnotationColor.allCases, id: \.self) { color in
            swatchButton(for: color)
        }
    }

    private func swatchButton(for color: AnnotationColor) -> some View {
        Button(action: { applyColor(color) }) {
            Circle()
                .fill(Color(cgColor: color.cgColor))
                .frame(width: swatchSize, height: swatchSize)
                .overlay(Circle().stroke(currentColor == color ? selectedRingColor : Color.clear, lineWidth: 2))
                .overlay(Circle().stroke(Color.black.opacity(0.24), lineWidth: 0.5))
                .padding(2)
                .background(
                    Circle()
                        .fill(currentColor == color ? selectedRingColor.opacity(0.12) : Color.clear)
                )
                .frame(minWidth: 24, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(color.localizedDisplayName)
        .floatingHelp(verbatim: color.localizedDisplayName)
    }

    private var customColorButton: some View {
        Button(action: showCustomColorPanel) {
            ZStack {
                Circle()
                    .fill(Color(nsColor: currentColor.nsColor))
                    .overlay(Circle().stroke(Color.black.opacity(0.28), lineWidth: 0.5))
                    .overlay(Circle().stroke(selectedRingColor.opacity(0.55), lineWidth: 1.5))

                Image(systemName: "paintpalette.fill")
                    .font(.system(size: max(10, swatchSize - 8), weight: .semibold))
                    .foregroundStyle(readableGlyphColor(for: currentColor.nsColor))
            }
            .frame(width: max(24, swatchSize + 8), height: max(24, swatchSize + 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .floatingHelp("Custom Color")
    }

    private var eyedropperButton: some View {
        Button(action: pickScreenColor) {
            Image(systemName: "eyedropper")
                .font(.system(size: max(12, swatchSize - 6), weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.88))
                .frame(width: max(24, swatchSize + 8), height: max(24, swatchSize + 8))
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .floatingHelp("Pick Color From Screen")
    }

    private func hexControls(fieldWidth: CGFloat) -> some View {
        HStack(spacing: 4) {
            TextField("#FF3B30", text: $hexDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .frame(width: fieldWidth, height: swatchSize + 8)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.black.opacity(0.24)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                .onSubmit(commitHexDraft)
                .accessibilityLabel("HEX Color")
                .accessibilityIdentifier("inspector-hex-field")

            Button(action: copyCurrentHex) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: max(24, swatchSize + 8))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .floatingHelp("Copy HEX Color")
        }
    }

    private func applyColor(_ color: AnnotationColor) {
        currentColor = color
        hexDraft = color.hexRGB
    }

    private func commitHexDraft() {
        if let parsed = AnnotationColor(rawValue: hexDraft) {
            applyColor(parsed)
        } else {
            hexDraft = currentColor.hexRGB
        }
    }

    private func showCustomColorPanel() {
        colorPanel.show(initialColor: currentColor.nsColor, level: colorPanelLevel) { color in
            applyColor(AnnotationColor(nsColor: color))
        }
    }

    private func pickScreenColor() {
        let sampler = NSColorSampler()
        self.sampler = sampler
        sampler.show { color in
            if let color {
                applyColor(AnnotationColor(nsColor: color))
            }
            self.sampler = nil
        }
    }

    static func copyHex(_ color: AnnotationColor) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(color.hexRGB, forType: .string)
    }

    private func copyCurrentHex() {
        Self.copyHex(currentColor)
    }

    private func readableGlyphColor(for color: NSColor) -> Color {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        let luminance = (0.299 * rgb.redComponent) + (0.587 * rgb.greenComponent) + (0.114 * rgb.blueComponent)
        return luminance > 0.62 ? Color.black.opacity(0.72) : Color.white.opacity(0.92)
    }
}

@MainActor
final class AnnotationColorPanelController: NSObject, ObservableObject {
    private static weak var activeOwner: AnnotationColorPanelController?
    private var onChange: ((NSColor) -> Void)?
    private var savedWindowLevel: NSWindow.Level?

    func show(
        initialColor: NSColor,
        level: NSWindow.Level? = nil,
        onChange: @escaping (NSColor) -> Void
    ) {
        self.onChange = onChange

        let panel = NSColorPanel.shared
        if let level {
            if savedWindowLevel == nil {
                savedWindowLevel = panel.level
            }
            panel.level = level
        }
        panel.showsAlpha = false
        panel.color = initialColor
        Self.activeOwner = self
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        // Only an active app can give this panel the keyboard, so activate first.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func detach(orderOutIfElevated: Bool = false) {
        onChange = nil
        let panel = NSColorPanel.shared
        if Self.activeOwner === self {
            Self.activeOwner = nil
            panel.setTarget(nil)
            panel.setAction(nil)
        }
        if let savedWindowLevel {
            panel.level = savedWindowLevel
            self.savedWindowLevel = nil
            if orderOutIfElevated {
                panel.orderOut(nil)
            }
        }
    }

    @objc private func colorChanged(_ sender: NSColorPanel) {
        onChange?(sender.color)
    }
}
