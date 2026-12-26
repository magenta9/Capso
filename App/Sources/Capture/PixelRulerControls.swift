import AnnotationKit
import SwiftUI

/// Only the readout and its neighboring actions observe hover changes.
struct PixelRulerControls: View {
    @ObservedObject var ruler: PixelRulerSession
    @ObservedObject var geometry: AllInOneCanvasGeometryState
    let isMeasuring: Bool
    let compact: Bool
    let onConfirm: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if isMeasuring {
                segments {
                    direction(.horizontal, symbol: "arrow.left.and.right", title: "Horizontal")
                    direction(.vertical, symbol: "arrow.up.and.down", title: "Vertical")
                    direction(.automatic, symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "Auto")
                }
            }
            segments {
                unitButton(.pixels, symbol: "px")
                unitButton(.points, symbol: "pt")
            }
            Group {
                if let reading = ruler.reading {
                    HStack(spacing: 4) {
                        if ruler.reachesImageEdge {
                            Image(systemName: "rectangle.dashed")
                                .foregroundStyle(.orange)
                                .accessibilityLabel(Text("Measured to the image edge"))
                                .floatingHelp("Measured to the image edge")
                        }
                        Text(verbatim: reading)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    }
                } else {
                    Text(ruler.needsManualMeasurement ? String(localized: "Drag to measure") : String(localized: "Hover or drag"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .frame(width: compact ? 70 : 98)
            .accessibilityIdentifier("ruler.reading")

            CaptureIconButton(
                symbol: "doc.on.doc", title: String(localized: "Copy Measurement"),
                shortcut: "⌥⌘C", action: { Self.copyReading(ruler) }
            )
            .disabled(ruler.reading == nil)
            .accessibilityIdentifier("ruler.copy")
            CaptureIconButton(
                symbol: ruler.selected == nil ? "checkmark" : "plus",
                title: ruler.selected == nil ? String(localized: "Keep Measurement") : String(localized: "Measure Again"),
                shortcut: ruler.selected == nil ? "⏎" : "U",
                fill: CapsoPalette.darkAccent, action: onConfirm
            )
            .disabled(ruler.reading == nil)
            .accessibilityIdentifier("ruler.confirm")

            if isMeasuring {
                if !compact {
                    Divider().frame(height: 18)
                    zoomButton("minus", title: "Zoom Out", factor: 0.5)
                        .disabled(geometry.rulerZoom <= 1)
                }
                Button {
                    ruler.zoom(to: 1)
                } label: {
                    Text(verbatim: "\(Int((geometry.rulerZoom * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .frame(width: 38, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Fit"))
                .floatingHelp("Fit")
                if !compact {
                    zoomButton("plus", title: "Zoom In", factor: 2)
                        .disabled(geometry.rulerZoom >= 8)
                }
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private func segments<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 2, content: content)
            .padding(2)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func direction(_ axis: PixelRulerProbe.Axis, symbol: String, title: LocalizedStringResource) -> some View {
        Button {
            ruler.setAxis(axis)
        } label: {
            Group {
                if compact {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26)
                } else {
                    Text(title)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .frame(height: 24)
            .contentShape(Rectangle())
            .modifier(ActiveChipChrome(isActive: ruler.axis == axis, cornerRadius: 6))
        }
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(ruler.axis == axis ? .isSelected : [])
        .floatingHelp(title)
    }

    private func unitButton(_ unit: RulerUnit, symbol: String) -> some View {
        Button {
            ruler.setUnit(unit)
        } label: {
            Text(verbatim: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
                .modifier(ActiveChipChrome(isActive: ruler.unit == unit, cornerRadius: 6))
        }
        .accessibilityAddTraits(ruler.unit == unit ? .isSelected : [])
    }

    private func zoomButton(_ symbol: String, title: LocalizedStringResource, factor: CGFloat) -> some View {
        Button {
            ruler.zoom(to: geometry.rulerZoom * factor)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 23, height: 24)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
        }
        .accessibilityLabel(Text(title))
        .floatingHelp(title)
    }

    static func copyReading(_ ruler: PixelRulerSession) {
        guard let reading = ruler.reading else { return }
        let success = ruler.copyReading()
        ToastPresenter.shared.show(
            message: success ? String(localized: "Copied \(reading)") : String(localized: "Copy failed"),
            icon: success ? "checkmark.circle.fill" : "exclamationmark.triangle",
            iconColor: success ? .systemGreen : .recoveryWarning,
            level: CaptureAllInOneToolbarWindow.colorPanelLevel, ignoresMouseEvents: true
        )
    }
}
