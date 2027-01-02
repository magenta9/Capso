import SwiftUI

enum SubtitlePalette {
    static let darkHUDFill = Color(red: 24 / 255, green: 28 / 255, blue: 36 / 255).opacity(0.90)
    static let darkHUDRim = Color.white.opacity(0.20)
    static let studioCanvas = Color(red: 31 / 255, green: 31 / 255, blue: 31 / 255)      // #1F1F1F
    static let studioChrome = Color(red: 38 / 255, green: 39 / 255, blue: 43 / 255)      // #26272B
    static let studioHairline = Color.white.opacity(0.09)
    static let studioCardBorder = Color.white.opacity(0.08)
    static let studioMutedText = Color(red: 179 / 255, green: 180 / 255, blue: 187 / 255) // #B3B4BB
    static let studioNeutralThumb = Color.white.opacity(0.20)
    static let darkAccent = Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255)      // #0A84FF
    static let darkWarning = Color(red: 255 / 255, green: 148 / 255, blue: 0 / 255)      // #FF9400
    static let destructiveRed = Color(red: 255 / 255, green: 59 / 255, blue: 48 / 255)   // #FF3B30
    static let startCaptureGreen = Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)// #30D158
    static let subtitleGuideCyan = Color(red: 0 / 255, green: 214 / 255, blue: 255 / 255)// #00D6FF
    static let nsStudioCanvas = NSColor(srgbRed: 31 / 255, green: 31 / 255, blue: 31 / 255, alpha: 1)
}

struct SubtitleInspectorHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.8)
            .foregroundStyle(SubtitlePalette.studioMutedText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
    }
}

struct SubtitleModePicker<Selection: Hashable>: View {
    struct Option: Identifiable {
        let value: Selection
        let label: String

        var id: Selection { value }

        init(value: Selection, label: String) {
            self.value = value
            self.label = label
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
                    Text(option.label)
                        .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(isSelected ? Color.white : SubtitlePalette.studioMutedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: controlHeight - 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? SubtitlePalette.studioNeutralThumb : Color.clear)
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

extension NSPanel {
    /// AppKit owns the panel size. A root NSHostingView would replace its size limits during layout.
    func installSubtitleContent<Content: View>(_ host: NSHostingView<Content>) {
        let container = NSView(frame: CGRect(origin: .zero, size: contentLayoutRect.size))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        contentView = container
    }
}
