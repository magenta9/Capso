import AppKit
import SharedKit
import KeyboardShortcuts
import SubtitleKit
import SwiftUI

struct ScreenSubtitleLayout {
    let controls: CGRect
    let preview: CGRect
    let previewOutside: Bool

    init(selection: CGRect, visibleFrame: CGRect, error: String? = nil) {
        let safe = visibleFrame.insetBy(dx: 8, dy: 8)
        let width = min(680, safe.width)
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
            controlsSize: CGSize(width: width, height: 44 + extra)
        )
        // On a fullscreen movie, keep the bottom subtitle strip clear.
        if bar.intersects(selection) { bar.origin.y = safe.maxY - bar.height }
        controls = bar

        let gap: CGFloat = 12
        let right = safe.maxX - selection.maxX - gap
        let left = selection.minX - safe.minX - gap
        let outside = max(right, left) >= 240
        let useRight = right >= 240
        let previewWidth = min(296, outside ? (useRight ? right : left) : min(260, safe.width))
        let x = useRight ? selection.maxX + gap : (outside ? selection.minX - gap - previewWidth : safe.maxX - previewWidth)
        var panel = CGRect(
            x: x, y: max(safe.minY, min(selection.maxY, safe.maxY) - max(232, selection.height)),
            width: previewWidth, height: min(safe.height, max(232, selection.height))
        )
        panel.origin.y = min(panel.minY, safe.maxY - panel.height)
        if panel.intersects(bar) {
            let above = safe.maxY - bar.maxY - gap
            let below = bar.minY - safe.minY - gap
            let height = min(panel.height, max(above, below))
            panel.origin.y = below >= above ? bar.minY - gap - height : bar.maxY + gap
            panel.size.height = height
        }
        preview = panel
        previewOutside = outside
    }
}

struct ScreenSubtitleControls: View {
    let model: ScreenSubtitleModel
    private var controller: SubtitleCaptureController { model.controller }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                row(compact: false).fixedSize(horizontal: true, vertical: false)
                row(compact: true)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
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
        .subtitleHUD()
    }

    private var modeBinding: Binding<SubtitleCaptureController.Mode> {
        Binding(get: { controller.mode }, set: { model.setMode($0) })
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if controller.isConfirmingDiscard {
                if !compact { Text("Discard your edits?") }
                action("Keep Editing", "arrow.uturn.backward", compact: compact, perform: model.cancel)
                action("Discard", "trash", compact: compact, color: SubtitlePalette.destructiveRed, perform: controller.confirmDiscard)
            } else if model.isAdjusting {
                action("Cancel", "xmark", compact: compact, perform: model.cancel)
                action("Reset", "arrow.counterclockwise", compact: compact, perform: model.resetBand)
                action("Apply", "checkmark", compact: compact, color: SubtitlePalette.darkAccent, perform: model.applyBand)
            } else {
                action("Cancel", "xmark", compact: true, perform: model.cancel)
                    .disabled(controller.activity == .exporting || controller.activity == .choosingFile)
                if !compact {
                    HStack(spacing: 4) {
                        Text("Subtitles")
                        Text(verbatim: "· \(controller.session.stack.strips.count)")
                            .monospacedDigit()
                    }
                    .font(.system(size: 12, weight: .semibold))
                }
                action("Preview", "photo.stack", compact: true, color: model.previewVisible ? SubtitlePalette.darkAccent : nil,
                       perform: model.togglePreview)
                if !compact {
                    SubtitleModePicker(options: [
                        .init(value: SubtitleCaptureController.Mode.manual, label: String(localized: "Manual")),
                        .init(value: .automatic, label: String(localized: "Auto")),
                    ], selection: modeBinding, controlHeight: 28)
                    .frame(width: 118)
                    .disabled(model.isBusy)
                    if model.phase == .ready {
                        action("Reset", "arrow.counterclockwise", compact: true, perform: model.resetBand)
                            .disabled(model.isBusy)
                    } else {
                        action("Subtitle Strip", "crop", compact: true, perform: model.adjustBand)
                            .disabled(controller.activity != .idle)
                    }
                }
                more(compact: compact)
                if model.phase == .ready {
                    action("Start Capture", "play.fill", compact: compact,
                           color: SubtitlePalette.startCaptureGreen, perform: model.start)
                        .disabled(model.isBusy)
                } else {
                    if controller.mode == .manual {
                        action("Append Subtitle", "plus", compact: compact, perform: controller.capture)
                            .help([String(localized: "Append Subtitle"), KeyboardShortcuts.getShortcut(for: .appendSubtitle)?.description]
                                .compactMap { $0 }.joined(separator: "  "))
                            .disabled(!controller.canCapture)
                    } else if controller.activity == .scanning {
                        action("Pause", "pause.fill", compact: compact, perform: controller.capture)
                    } else {
                        action("Resume", "play.fill", compact: compact, perform: controller.capture)
                            .disabled(!controller.canCapture)
                    }
                    action("Done", "checkmark", compact: compact, color: SubtitlePalette.darkAccent) { model.finish(.done) }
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
                Picker("Subtitle Capture", selection: modeBinding) {
                    Text("Manual").tag(SubtitleCaptureController.Mode.manual)
                    Text("Automatic").tag(SubtitleCaptureController.Mode.automatic)
                }
                if model.phase == .ready {
                    Button("Reset", systemImage: "arrow.counterclockwise", action: model.resetBand)
                } else {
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

    private func action(
        _ title: LocalizedStringKey, _ icon: String, compact: Bool,
        color: Color? = nil, perform: @escaping () -> Void
    ) -> some View {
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
        .subtitleHUD()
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

private extension View {
    func subtitleHUD() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return background(SubtitlePalette.darkHUDFill, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(SubtitlePalette.darkHUDRim, lineWidth: 0.5).allowsHitTesting(false))
            .environment(\.colorScheme, .dark)
            .environment(\.appearsActive, true)
    }
}
