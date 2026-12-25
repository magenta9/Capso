import CaptureKit
import SwiftUI

enum CaptureDimensions {
    static func selection(_ size: CGSize) -> String {
        let dimensions = CaptureSelectionChromeLayout.dimensionText(for: size)
        return String(localized: "Selection \(dimensions) pt")
    }

    static func selectionWithPixels(_ size: CGSize, scale: CGFloat) -> String {
        let ptDimensions = CaptureSelectionChromeLayout.dimensionText(for: size)
        let normalizedScale = max(1, scale)
        let pxWidth = max(1, Int((size.width * normalizedScale).rounded()))
        let pxHeight = max(1, Int((size.height * normalizedScale).rounded()))
        return "\(ptDimensions) pt · \(pxWidth) × \(pxHeight) px"
    }

    static func output(width: Int, height: Int) -> String {
        let dimensions = "\(width) × \(height)"
        return String(localized: "Output \(dimensions) px")
    }
}

extension NSPanel {
    /// AppKit owns the panel size. A root NSHostingView would replace its size limits during layout.
    func installContent<Content: View>(_ host: NSHostingView<Content>) {
        let container = NSView(frame: CGRect(origin: .zero, size: contentLayoutRect.size))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        contentView = container
    }
}

extension View {
    func captureSurface(radius: CGFloat = 13) -> some View {
        capsoDarkHUDGlass(cornerRadius: radius)
    }
}

struct CaptureIconButton: View {
    let symbol: String
    let title: String
    var shortcut: String?
    var tint = Color.white
    var fill = Color.clear
    var usesFloatingHelp: Bool = true
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    private var helpText: String {
        shortcut.map { "\(title) (\($0))" } ?? title
    }

    var body: some View {
        let button = Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background((isEnabled && hovered) ? Color.white.opacity(0.17) : fill, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = isEnabled && $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { hovered = false }
        }
        .accessibilityLabel(Text(title))

        if usesFloatingHelp {
            button.floatingHelp(verbatim: helpText)
        } else {
            button.help(helpText)
        }
    }
}

/// The live selection cannot handle Return while the frozen canvas can.
struct SelectionResultActions: View {
    let hasCanvas: Bool
    let onPin: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void
    let onCopy: () -> Void
    var isUploading: Bool = false
    var onUpload: (() -> Void)? = nil

    @Environment(\.isEnabled) private var isEnabled
    @State private var hoveringCopy = false

    var copyTitle: String {
        hasCanvas ? String(localized: "Copy") : String(localized: "Copy Live Selection")
    }

    var copyHelp: String {
        let shortcuts = hasCanvas ? "⌘C · ⏎ · ⌘⇧C" : "⌘C · ⌘⇧C"
        return hasCanvas ? String(localized: "Copy selected area (\(shortcuts))") : "\(copyTitle) (\(shortcuts))"
    }

    var body: some View {
        HStack(spacing: 2) {
            CaptureIconButton(symbol: "xmark", title: String(localized: "Cancel"), shortcut: "Esc", action: onCancel)

            Rectangle()
                .fill(Color.white.opacity(0.15))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 3)

            CaptureIconButton(symbol: "pin", title: String(localized: "Pin selected area"), shortcut: "⌘P", action: onPin)
            if let onUpload {
                if isUploading {
                    AnnotationToolbarUploadProgress()
                } else {
                    CaptureIconButton(
                        symbol: "icloud.and.arrow.up",
                        title: String(localized: "Upload to Cloud"),
                        shortcut: "⌘U",
                        action: onUpload
                    )
                }
            }
            CaptureIconButton(symbol: "square.and.arrow.down", title: String(localized: "Save selected area"),
                              shortcut: "⌘S", action: onSave)
            Button(action: onCopy) {
                ViewThatFits(in: .horizontal) {
                    Label(copyTitle, systemImage: "doc.on.doc").fixedSize()
                    if !hasCanvas {
                        Label("Copy", systemImage: "doc.on.doc").fixedSize()
                        Image(systemName: "doc.on.doc")
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 32)
                .background(
                    CapsoPalette.darkAccent.opacity((isEnabled && hoveringCopy) ? 0.92 : 1),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.4)
            }
            .padding(.leading, 3)
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hoveringCopy = isEnabled && $0 }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { hoveringCopy = false }
            }
            .accessibilityLabel(copyTitle)
            .floatingHelp(verbatim: copyHelp)
        }
    }
}
