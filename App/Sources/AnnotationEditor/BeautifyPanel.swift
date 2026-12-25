// App/Sources/AnnotationEditor/BeautifyPanel.swift
import SwiftUI

struct BeautifyPanel: View {
    @Binding var settings: BeautifySettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct PresetColorSwatch {
        let color: Color
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
    }

    // Curated palette: 4 neutrals + 4 soft pastels. Precomputed sRGB tuples
    // avoid 16 `NSColorSpace` conversions per SwiftUI body evaluation.
    private static let presetSwatches: [PresetColorSwatch] = {
        let colors: [Color] = [
            .white,
            Color(nsColor: NSColor(calibratedWhite: 0.96, alpha: 1)),
            Color(nsColor: NSColor(calibratedWhite: 0.18, alpha: 1)),
            .black,
            Color(nsColor: NSColor(srgbRed: 0.729, green: 0.902, blue: 0.992, alpha: 1)), // sky blue
            Color(nsColor: NSColor(srgbRed: 0.996, green: 0.843, blue: 0.663, alpha: 1)), // peach
            Color(nsColor: NSColor(srgbRed: 0.733, green: 0.969, blue: 0.816, alpha: 1)), // mint
            Color(nsColor: NSColor(srgbRed: 0.867, green: 0.839, blue: 0.996, alpha: 1)), // lavender
        ]
        return colors.map { color in
            let srgb = NSColor(color).usingColorSpace(.sRGB)
            return PresetColorSwatch(
                color: color,
                r: srgb?.redComponent ?? 0,
                g: srgb?.greenComponent ?? 0,
                b: srgb?.blueComponent ?? 0
            )
        }
    }()

    private static let styleOptions: [CapsoNeutralSegmentedControl<BeautifyBackgroundStyle>.Option] =
        BeautifyBackgroundStyle.allCases.map { style in
            .init(value: style, label: style.localizedTitle)
        }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                CapsoInspectorSectionHeader("Background")
                CapsoInspectorCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Enable background", isOn: $settings.isEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(CapsoPalette.darkAccent)

                        if settings.isEnabled {
                            CapsoNeutralSegmentedControl(
                                options: Self.styleOptions,
                                selection: $settings.backgroundStyle,
                                fontSize: 10.5,
                                controlHeight: 24
                            )

                            if settings.backgroundStyle == .solid {
                                let currentSRGB = NSColor(settings.backgroundColor).usingColorSpace(.sRGB)
                                HStack(spacing: 4) {
                                    ForEach(Array(Self.presetSwatches.enumerated()), id: \.offset) { _, swatchItem in
                                        colorSwatch(swatchItem, currentSRGB: currentSRGB)
                                    }
                                    Spacer(minLength: 2)
                                    ColorPicker("", selection: $settings.backgroundColor, supportsOpacity: false)
                                        .labelsHidden()
                                }
                            }

                            if settings.backgroundStyle == .gradient {
                                HStack(spacing: 6) {
                                    ForEach(BeautifyGradientPreset.allCases) { preset in
                                        gradientSwatch(preset)
                                            .frame(maxWidth: .infinity)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if settings.isEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    CapsoInspectorSectionHeader("Ratio")
                    CapsoInspectorCard {
                        VStack(alignment: .leading, spacing: 10) {
                            aspectRatioGrid

                            Toggle(isOn: $settings.autoBalance) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Auto Balance")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white)
                                    Text("Trim uneven borders")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(CapsoPalette.studioMutedText)
                                }
                            }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(CapsoPalette.darkAccent)

                            sliderRow("Padding", value: $settings.padding, range: 0...80)
                            sliderRow("Corners", value: $settings.cornerRadius, range: 0...24)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    CapsoInspectorSectionHeader("Shadow")
                    CapsoInspectorCard {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Toggle("Shadow", isOn: $settings.shadowEnabled)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .tint(CapsoPalette.darkAccent)
                                Spacer()
                                valueLabel(Int(settings.shadowRadius))
                            }

                            Slider(value: $settings.shadowRadius, in: 0...40, step: 1)
                                .tint(CapsoPalette.darkAccent)
                                .disabled(!settings.shadowEnabled)
                                .opacity(settings.shadowEnabled ? 1 : 0.45)
                        }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: settings.isEnabled)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: settings.backgroundStyle)
    }

    // MARK: - Reusable Components

    private var aspectRatioGrid: some View {
        let firstRow: [BeautifyAspectRatio] = [.auto, .square, .landscape4x3]
        let secondRow: [BeautifyAspectRatio] = [.widescreen16x9, .portrait4x5, .vertical9x16]

        return VStack(spacing: 4) {
            ratioRow(firstRow)
            ratioRow(secondRow)
        }
        .padding(2)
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

    private func ratioRow(_ ratios: [BeautifyAspectRatio]) -> some View {
        HStack(spacing: 2) {
            ForEach(ratios) { ratio in
                let isSelected = settings.aspectRatio == ratio
                Button {
                    settings.aspectRatio = ratio
                } label: {
                    Text(ratio.label)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : CapsoPalette.studioMutedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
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
    }

    private func sliderRow(
        _ title: LocalizedStringKey,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(CapsoPalette.studioMutedText)
                Spacer()
                valueLabel(Int(value.wrappedValue))
            }
            Slider(value: value, in: range, step: 1)
                .tint(CapsoPalette.darkAccent)
        }
    }

    private func valueLabel(_ value: Int) -> some View {
        Text("\(value)")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(CapsoPalette.studioMutedText)
            .frame(minWidth: 28, alignment: .trailing)
    }

    private func colorSwatch(_ item: PresetColorSwatch, currentSRGB: NSColor?) -> some View {
        let matched: Bool
        if let c = currentSRGB {
            matched = abs(item.r - c.redComponent) < 0.02
                && abs(item.g - c.greenComponent) < 0.02
                && abs(item.b - c.blueComponent) < 0.02
        } else {
            matched = false
        }
        return swatch(item.color, selected: matched) {
            settings.backgroundColor = item.color
        }
    }

    private func gradientSwatch(_ preset: BeautifyGradientPreset) -> some View {
        let selected = settings.gradientPreset == preset
        return swatch(preset.linearGradient, selected: selected, diameter: 22) {
            settings.gradientPreset = preset
        }
        .help(preset.label)
        .accessibilityLabel(preset.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func swatch(
        _ fill: some ShapeStyle,
        selected: Bool,
        diameter: CGFloat = 18,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Circle()
                .fill(fill)
                .frame(width: diameter, height: diameter)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                .padding(2)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white, lineWidth: selected ? 1.75 : 0)
                )
        }
        .buttonStyle(.plain)
    }
}
