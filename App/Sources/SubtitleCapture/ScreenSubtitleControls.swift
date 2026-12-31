import AppKit
import SharedKit
import KeyboardShortcuts
import SubtitleKit
import SwiftUI

struct LongCaptureLayout {
    enum Mode { case scrolling, subtitles }

    static let barHeight: CGFloat = 44
    let controls: CGRect
    let preview: CGRect
    let previewOutside: Bool

    init(selection: CGRect, visibleFrame: CGRect, mode: Mode, error: String? = nil) {
        let margin = ScrollCaptureOverlayPlacement.defaultMargin
        let safe = visibleFrame.insetBy(dx: margin, dy: margin)
        let width = min(mode == .scrolling ? 560 : 680, safe.width)
        let extra = error.map {
            let text = NSAttributedString(string: $0, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            let bounds = text.boundingRect(
                with: CGSize(width: max(1, width - 32), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let lineHeight = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 12))
            return min(ceil(bounds.height), ceil(lineHeight) * 4) + 12
        } ?? 0
        var bar = ScrollCaptureOverlayPlacement.controlsFrame(
            selectionRect: selection, visibleFrame: visibleFrame,
            controlsSize: CGSize(width: width, height: Self.barHeight + extra)
        )
        // On a fullscreen movie, keep the bottom subtitle strip clear.
        if bar.intersects(selection) { bar.origin.y = safe.maxY - bar.height }
        controls = bar

        let gap = ScrollCaptureOverlayPlacement.defaultPreviewGap
        let minimumWidth = mode == .scrolling ? ScrollCaptureOverlayPlacement.defaultPreviewWidth : 240
        let right = safe.maxX - selection.maxX - gap
        let left = selection.minX - safe.minX - gap
        let maxWidth: CGFloat = mode == .scrolling ? minimumWidth : 296
        let x, previewWidth: CGFloat
        if right >= minimumWidth {
            previewWidth = min(maxWidth, safe.width, right)
            x = selection.maxX + gap
        } else if left >= minimumWidth {
            previewWidth = min(maxWidth, safe.width, left)
            x = selection.minX - gap - previewWidth
        } else {
            previewWidth = min(maxWidth, safe.width, 260)
            x = safe.maxX - previewWidth
        }
        let maxHeight = mode == .scrolling ? ScrollCaptureOverlayPlacement.defaultMaxPreviewHeight : safe.height
        let height = min(maxHeight, safe.height, max(232, selection.height))
        var panel = CGRect(
            x: min(max(x, safe.minX), safe.maxX - previewWidth),
            y: max(safe.minY, min(selection.maxY, safe.maxY) - height),
            width: previewWidth, height: height
        )
        if panel.intersects(bar) {
            let above = safe.maxY - bar.maxY - gap
            let below = bar.minY - safe.minY - gap
            let height = min(panel.height, max(0, above, below))
            panel.origin.y = below >= above ? bar.minY - gap - height : bar.maxY + gap
            panel.size.height = height
        }
        preview = panel
        previewOutside = max(right, left) >= minimumWidth
    }
}

struct ScreenSubtitleControls: View {
    let model: ScreenSubtitleModel
    private var controller: SubtitleCaptureController { model.controller }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                row(compact: false)
                row(compact: true)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: LongCaptureLayout.barHeight)
            if let message = controller.message {
                Text(verbatim: message)
                    .font(.system(size: 12))
                    .foregroundStyle(SubtitlePalette.darkWarning)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .help(message)
            }
        }
        .longCaptureHUD()
    }

    private var modeBinding: Binding<SubtitleCaptureController.Mode> {
        Binding(get: { controller.mode }, set: { model.setMode($0) })
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if controller.isConfirmingDiscard {
                if !compact { Text("Discard your edits?") }
                LongCaptureButton("Keep Editing", "arrow.uturn.backward", compact: compact, perform: model.cancel)
                LongCaptureButton("Discard", "trash", compact: compact, color: SubtitlePalette.destructiveRed, perform: controller.confirmDiscard)
            } else if model.isAdjusting {
                LongCaptureButton("Cancel", "xmark", compact: compact, perform: model.cancel)
                LongCaptureButton("Reset", "arrow.counterclockwise", compact: compact, perform: model.resetBand)
                LongCaptureButton("Apply", "checkmark", compact: compact, color: SubtitlePalette.darkAccent, perform: model.applyBand)
            } else {
                LongCaptureButton("Cancel", "xmark", compact: true, perform: model.cancel)
                    .disabled(controller.activity == .exporting || controller.activity == .choosingFile)
                LongCaptureButton(
                    "Preview", "photo.stack", compact: true,
                    color: model.previewVisible ? SubtitlePalette.darkAccent : nil, perform: model.togglePreview
                )
                .accessibilityValue(Text(model.previewVisible ? "On" : "Off"))
                if model.phase == .capturing {
                    HStack(spacing: 4) {
                        if compact {
                            Image(systemName: "captions.bubble")
                        } else {
                            Text("Subtitles")
                        }
                        Text(verbatim: "\(controller.session.stack.strips.count)")
                            .monospacedDigit()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Subtitles")
                    .accessibilityValue(Text(verbatim: "\(controller.session.stack.strips.count)"))
                } else if !compact {
                    Text("Subtitle Capture").font(.system(size: 12, weight: .semibold))
                }
                Spacer(minLength: 0)
                if !compact || model.phase == .ready {
                    SubtitleModePicker(options: [
                        .init(value: SubtitleCaptureController.Mode.manual, label: String(localized: "Manual")),
                        .init(value: .automatic, label: String(localized: "Auto")),
                    ], selection: modeBinding, controlHeight: 28)
                    .frame(width: 118)
                    .disabled(model.isBusy)
                }
                if !compact {
                    if model.phase == .ready {
                        LongCaptureButton("Reset", "arrow.counterclockwise", compact: true, perform: model.resetBand)
                            .disabled(model.isBusy)
                    } else {
                        LongCaptureButton("Subtitle Strip", "crop", compact: true, perform: model.adjustBand)
                            .disabled(controller.activity != .idle)
                    }
                }
                more(compact: compact)
                if model.phase == .ready {
                    LongCaptureButton(
                        "Start Capture", "play.fill", compact: compact, color: SubtitlePalette.startCaptureGreen, perform: model.start
                    )
                    .disabled(model.isBusy)
                } else {
                    if controller.mode == .manual {
                        LongCaptureButton("Append Subtitle", "plus", compact: compact, perform: controller.capture)
                            .help([String(localized: "Append Subtitle"), KeyboardShortcuts.getShortcut(for: .appendSubtitle)?.description]
                                .compactMap { $0 }.joined(separator: "  "))
                            .disabled(!controller.canCapture)
                    } else if controller.activity == .scanning {
                        LongCaptureButton("Pause", "pause.fill", compact: compact, perform: controller.capture)
                    } else {
                        LongCaptureButton("Resume", "play.fill", compact: compact, perform: controller.capture)
                            .disabled(!controller.canCapture)
                    }
                    LongCaptureButton("Done", "checkmark", compact: compact, color: SubtitlePalette.darkAccent) { model.finish(.done) }
                        .disabled(!model.canExport)
                }
                if model.isBusy { ProgressView().controlSize(.small) }
            }
        }
        .lineLimit(1)
    }

    private func more(compact: Bool) -> some View {
        Menu {
            if compact {
                if model.phase == .ready {
                    Button("Reset", systemImage: "arrow.counterclockwise", action: model.resetBand)
                } else {
                    Picker("Subtitle Capture", selection: modeBinding) {
                        Text("Manual").tag(SubtitleCaptureController.Mode.manual)
                        Text("Automatic").tag(SubtitleCaptureController.Mode.automatic)
                    }
                    Button("Subtitle Strip", systemImage: "crop", action: model.adjustBand)
                        .disabled(controller.activity != .idle)
                }
            }
            Button("Retake First Frame", systemImage: "photo.badge.plus", action: controller.replaceFirstFrame)
                .disabled(controller.activity != .idle || !controller.session.stack.strips.isEmpty)
            Divider()
            Button("Annotate", systemImage: "pencil.tip.crop.circle") { model.finish(.annotate) }
            Button("Copy", systemImage: "doc.on.doc") { model.finish(.copy) }
            Button("Save PNG…", systemImage: "square.and.arrow.down", action: model.savePNG)
        } label: {
            Image(systemName: "ellipsis").frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("More")
        .disabled(!model.canExport)
    }
}

struct LongCaptureButton: View {
    let title: LocalizedStringKey
    let icon: String
    let compact: Bool
    let color: Color?
    let perform: () -> Void

    init(
        _ title: LocalizedStringKey, _ icon: String, compact: Bool,
        color: Color? = nil, perform: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.compact = compact
        self.color = color
        self.perform = perform
    }

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Image(systemName: icon).frame(width: 14)
                if !compact { Text(title) }
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, compact ? 7 : 10)
            .frame(height: 28)
            .foregroundStyle(color == SubtitlePalette.startCaptureGreen ? Color.black : .white)
            .background(color ?? .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}

struct ScreenSubtitlePreview: View {
    let model: ScreenSubtitleModel
    private var controller: SubtitleCaptureController { model.controller }

    var body: some View {
        let stack = controller.session.stack
        VStack(spacing: 0) {
            SubtitlePreview(
                session: controller.session,
                editable: model.phase == .capturing && controller.activity == .idle && !controller.isConfirmingDiscard,
                compact: true, onMoveStrip: controller.moveStrip(id:by:), onRemoveStrip: controller.removeStrip(id:)
            )
            Divider()
            VStack(spacing: 6) {
                Text(verbatim: "\(stack.firstFrame.width) × \(stack.height) px")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack {
                    output("Annotate", "pencil.tip.crop.circle") { model.finish(.annotate) }
                    output("Copy", "doc.on.doc") { model.finish(.copy) }
                    output("Save PNG…", "square.and.arrow.down", perform: model.savePNG)
                }
                .disabled(!model.canExport)
            }
            .padding(8)
        }
        .longCaptureHUD()
    }

    private func output(_ title: LocalizedStringKey, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}

extension View {
    func longCaptureHUD() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return background(SubtitlePalette.darkHUDFill, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(SubtitlePalette.darkHUDRim, lineWidth: 0.5).allowsHitTesting(false))
            .environment(\.colorScheme, .dark)
            .environment(\.appearsActive, true)
    }
}
