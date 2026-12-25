import CaptureKit
import KeyboardShortcuts
import SwiftUI

private struct LongCapturePlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1) : 0.4)
                .brightness(isEnabled && isHovered ? 0.06 : 0)
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { isHovered = false }
                }
        }
    }
}

struct LongCaptureControls: View {
    let model: LongCaptureModel
    let availableWidth: CGFloat
    var transitionFromMode: CaptureStageMode? = nil
    var onSizeChange: (CGSize) -> Void

    private var compact: Bool { availableWidth < 840 }
    private var narrow: Bool { availableWidth < 560 }
    private var subtitles: SubtitleCaptureController? { model.subtitles }

    private var trayMotionKey: String {
        let phaseKey: String = switch model.phase {
        case .ready: "ready"
        case .capturing: "capturing"
        case .adjusting: "adjusting"
        case .confirmingDiscard: "confirmingDiscard"
        case .finishing: "finishing"
        case .closed: "closed"
        }
        return "\(model.captureMode.rawValue)-\(phaseKey)-\(subtitles?.mode == .automatic ? "auto" : "manual")"
    }

    private var trayMotionDirection: CaptureStageTransitionDirection {
        if model.phase == .ready {
            return .between(from: transitionFromMode, to: model.captureMode)
        }
        return .forward
    }

    var body: some View {
        VStack(spacing: 7) {
            if model.phase != .confirmingDiscard, let error = subtitles?.message {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(CapsoPalette.darkWarning)
                    .font(.callout)
                    .frame(width: min(availableWidth - 24, 400))
                    .fixedSize(horizontal: false, vertical: true)
            }
            LongCaptureRowLayout(availableWidth: availableWidth - 16) {
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .fixedSize()
        .captureSurface(radius: 13)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { onSizeChange($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: subtitles?.activity) { _, _ in
            model.clearActiveActionIfIdle()
        }
    }

    private var captureModeSwitcher: some View {
        CaptureStageModeSwitcher(
            activeMode: model.captureMode,
            isEnabled: model.canSwitchMode,
            canSelectSubtitles: model.canSwitchToSubtitles,
            liveStatus: model.liveStatus,
            initialHighlightMode: transitionFromMode,
            onSelect: { model.switchMode($0) }
        )
    }

    private var controls: some View {
        HStack(spacing: compact ? 6 : 9) {
            if model.showsLeadingModeSlot {
                captureModeSwitcher.fixedSize()
                Color.white.opacity(0.16).frame(width: 1, height: 18)
            }
            Group {
                if model.phase == .confirmingDiscard {
                    ViewThatFits(in: .horizontal) {
                        discardConfirmationTray(style: .full)
                        discardConfirmationTray(style: .compact)
                        discardConfirmationTray(style: .iconsOnly)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        actions(iconsOnly: false, foldSecondaryIntoMore: false)
                        actions(iconsOnly: true, foldSecondaryIntoMore: false)
                        actions(iconsOnly: true, foldSecondaryIntoMore: true)
                    }
                }
            }
            .captureStageRightTrayMotion(
                key: trayMotionKey,
                direction: trayMotionDirection,
                animateInitialAppear: transitionFromMode != nil
            )
            .clipped()
        }
    }

    private enum DiscardTrayStyle {
        case full
        case compact
        case iconsOnly
    }

    private func discardConfirmationTray(style: DiscardTrayStyle) -> some View {
        HStack(spacing: style == .full ? 8 : 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(CapsoPalette.darkWarning)
            if style == .full {
                Text("Discard your edits?")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            Button(action: model.cancel) {
                Group {
                    if style == .iconsOnly {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .semibold))
                    } else {
                        Text("Keep Editing")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, style == .iconsOnly ? 9 : 10)
                .frame(height: 28)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(LongCapturePlainButtonStyle())
            .focusEffectDisabled()
            .accessibilityLabel("Keep Editing")
            .help("Keep Editing")

            Button(action: model.discard) {
                Group {
                    if style == .iconsOnly {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .semibold))
                    } else {
                        Text("Discard")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, style == .iconsOnly ? 9 : 10)
                .frame(height: 28)
                .background(CapsoPalette.destructiveRed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(LongCapturePlainButtonStyle())
            .focusEffectDisabled()
            .accessibilityLabel("Discard")
            .help("Discard")
        }
        .frame(height: 32)
        .padding(.horizontal, 2)
        .fixedSize()
    }

    private func actions(iconsOnly: Bool, foldSecondaryIntoMore: Bool) -> some View {
        HStack(spacing: iconsOnly || narrow ? 2 : (compact ? 6 : 9)) {
            action(
                "Cancel", icon: "xmark", iconOnly: iconsOnly || narrow || (compact && subtitles != nil),
                perform: model.cancel
            )
                .disabled(subtitles?.activity == .exporting || subtitles?.activity == .choosingFile)
            if !foldSecondaryIntoMore {
                previewButton
            }
            if case .adjusting = model.phase {
                resetButton
                action("Apply", icon: "checkmark", color: CapsoPalette.darkAccent, perform: model.applyBand)
            } else {
                if let subtitles {
                    subtitleControls(
                        subtitles,
                        iconsOnly: iconsOnly || compact,
                        foldSecondaryIntoMore: foldSecondaryIntoMore
                    )
                } else if (model.phase == .capturing && !model.isPreviewDisplayed) || foldSecondaryIntoMore {
                    scrollOutputMenu(includePreviewToggle: foldSecondaryIntoMore)
                }
                if model.phase == .ready {
                    action(
                        "Start Capture", icon: "play.fill", color: CapsoPalette.startCaptureGreen,
                        foreground: .black.opacity(0.88),
                        iconOnly: iconsOnly, perform: model.start
                    )
                    .disabled(model.isBusy)
                } else {
                    action(
                        "Done", icon: "checkmark", color: CapsoPalette.darkAccent, iconOnly: iconsOnly,
                        inProgress: model.isExecuting(.done),
                        perform: { model.perform(.done) }
                    )
                    .disabled(model.isBusy)
                }
            }
        }
        .fixedSize()
    }

    private var isMoreExportInProgress: Bool {
        !model.isPreviewDisplayed && (
            model.isExecuting(.annotate)
                || model.isExecuting(.copy)
                || model.isExecuting(.savePNG)
        )
    }

    @ViewBuilder private var exportMenuItems: some View {
        Button("Annotate", systemImage: "pencil.tip.crop.circle") {
            model.perform(.annotate)
        }
        .disabled(!model.canExport)
        Button("Copy", systemImage: "doc.on.doc") {
            model.perform(.copy)
        }
        .disabled(!model.canExport)
        Button("Save PNG…", systemImage: "square.and.arrow.down") {
            model.perform(.savePNG)
        }
        .disabled(!model.canExport)
    }

    private var moreMenuLabel: some View {
        Image(systemName: "ellipsis.circle")
            .opacity(isMoreExportInProgress ? 0 : 1)
            .overlay { if isMoreExportInProgress { ProgressView().controlSize(.small) } }
            .frame(width: 26, height: 32)
            .contentShape(Rectangle())
    }

    private func scrollOutputMenu(includePreviewToggle: Bool) -> some View {
        Menu {
            if includePreviewToggle {
                Button(
                    model.isPreviewDisplayed ? String(localized: "Hide Preview") : String(localized: "Show Preview"),
                    systemImage: "photo.stack",
                    action: model.togglePreview
                )
            }
            if model.phase == .capturing && !model.isPreviewDisplayed {
                if includePreviewToggle { Divider() }
                exportMenuItems
            }
        } label: {
            moreMenuLabel
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("More")
        .disabled(!includePreviewToggle && !model.canExport)
    }

    private var previewButton: some View {
        Button(action: model.togglePreview) {
            HStack(spacing: 4) {
                Image(systemName: "photo.stack")
                if let subtitles {
                    Text(verbatim: "\(subtitles.session.stack.strips.count)").monospacedDigit()
                } else if !model.isPreviewDisplayed, model.currentHeight > 0 {
                    Text(verbatim: "\(model.currentHeight) px").monospacedDigit()
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 32)
            .background(.white.opacity(model.isPreviewDisplayed ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(LongCapturePlainButtonStyle())
        .help(model.isPreviewDisplayed ? String(localized: "Hide Preview") : String(localized: "Show Preview"))
        .accessibilityLabel("Preview")
        .accessibilityAddTraits(model.isPreviewDisplayed ? .isSelected : [])
    }

    private func modePicker(_ controller: SubtitleCaptureController) -> some View {
        Picker("Capture Mode", selection: Binding(get: { controller.mode }, set: { model.setMode($0) })) {
            Text("Manual").tag(SubtitleCaptureController.Mode.manual)
            Text("Automatic").tag(SubtitleCaptureController.Mode.automatic)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(model.isBusy)
        .fixedSize()
    }

    /// Subtitle `More` menu hides `Annotate` / `Copy` / `Save PNG…` while `LongCapturePreview`
    /// is actually displayed so export actions are not duplicated across both panels, while
    /// keeping exports reachable whenever preview is hidden OR auto-collapsed.
    static func showsSubtitleMoreExportActions(isPreviewDisplayed: Bool) -> Bool {
        !isPreviewDisplayed
    }

    @ViewBuilder private func subtitleControls(
        _ controller: SubtitleCaptureController,
        iconsOnly: Bool,
        foldSecondaryIntoMore: Bool
    ) -> some View {
        if !foldSecondaryIntoMore {
            modePicker(controller)
            if model.phase == .ready {
                resetButton
            } else {
                action("Subtitle Strip", icon: "crop", iconOnly: true, perform: model.adjustBand)
                    .disabled(controller.activity != .idle)
            }
        }
        Menu {
            if foldSecondaryIntoMore {
                Button(
                    model.isPreviewDisplayed ? String(localized: "Hide Preview") : String(localized: "Show Preview"),
                    systemImage: "photo.stack",
                    action: model.togglePreview
                )
                Button(
                    "Manual",
                    systemImage: controller.mode == .manual ? "checkmark" : "hand.tap"
                ) {
                    model.setMode(.manual)
                }
                .disabled(model.isBusy)
                Button(
                    "Automatic",
                    systemImage: controller.mode == .automatic ? "checkmark" : "sparkles"
                ) {
                    model.setMode(.automatic)
                }
                .disabled(model.isBusy)
                if model.phase == .ready {
                    Button("Reset", systemImage: "arrow.counterclockwise", action: model.resetBand)
                } else {
                    Button("Subtitle Strip", systemImage: "crop", action: model.adjustBand)
                        .disabled(controller.activity != .idle)
                }
                Divider()
            }
            Button("Retake First Frame", systemImage: "photo.badge.plus", action: model.retakeFirstFrame)
                .disabled(!model.canRetakeFirstFrame)
            if Self.showsSubtitleMoreExportActions(isPreviewDisplayed: model.isPreviewDisplayed) {
                Divider()
                exportMenuItems
            }
        } label: {
            moreMenuLabel
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("More")
        .disabled(model.isBusy)
        if model.phase == .capturing {
            if controller.mode == .manual {
                action(
                    "Append Subtitle", icon: "plus", iconOnly: iconsOnly,
                    shortcut: KeyboardShortcuts.getShortcut(for: .appendSubtitle)?.description,
                    perform: model.captureSubtitle
                )
                .disabled(!controller.canCapture)
            } else if controller.activity == .scanning {
                action("Pause", icon: "pause.fill", iconOnly: iconsOnly, perform: model.captureSubtitle)
            } else {
                action("Resume", icon: "play.fill", iconOnly: iconsOnly, perform: model.captureSubtitle)
                    .disabled(!controller.canCapture)
            }
        }
    }

    private var resetButton: some View {
        action("Reset", icon: "arrow.counterclockwise", iconOnly: true, perform: model.resetBand)
    }

    private func action(
        _ label: LocalizedStringKey, icon: String, color: Color = .white.opacity(0.15), foreground: Color = .white,
        iconOnly: Bool = false, shortcut: String? = nil, inProgress: Bool = false, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: iconOnly ? 13 : 11, weight: .semibold))
                    .opacity(inProgress ? 0 : 1)
                    .overlay { if inProgress { ProgressView().controlSize(.small) } }
                if !iconOnly {
                    Text(label).font(.system(size: 13, weight: .medium))
                    if let shortcut { Text(shortcut).font(.callout).foregroundStyle(.secondary) }
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, iconOnly ? 9 : (compact ? 10 : 14))
            .frame(height: 32)
            .background(color, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(LongCapturePlainButtonStyle())
        .accessibilityLabel(label)
        .help(label)
    }
}

/// Supply a finite proposal to ViewThatFits even when AppKit asks for the panel's intrinsic size.
private struct LongCaptureRowLayout: Layout {
    let availableWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: availableWidth, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct LongCapturePreview: View {
    let model: LongCaptureModel

    var body: some View {
        VStack(spacing: 0) {
            if let subtitles = model.subtitles {
                SubtitlePreview(
                    session: subtitles.session,
                    editable: model.phase == .capturing && subtitles.activity == .idle,
                    compact: true
                )
            } else if let image = model.previewImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                VStack(spacing: 7) {
                    Image(systemName: "arrow.down.doc").font(.system(size: 20))
                    Text(model.statusText)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if model.subtitles != nil || model.previewImage != nil {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)
                VStack(spacing: 6) {
                    Text(model.statusText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 5) {
                        previewActionButton(
                            String(localized: "Annotate"),
                            icon: "pencil.tip.crop.circle",
                            inProgress: model.isExecuting(.annotate),
                            perform: { model.perform(.annotate) }
                        )
                        .disabled(!model.canExport)
                        previewActionButton(
                            String(localized: "Copy"),
                            icon: "doc.on.doc",
                            inProgress: model.isExecuting(.copy),
                            perform: { model.perform(.copy) }
                        )
                        .disabled(!model.canExport)
                        previewActionButton(
                            String(localized: "Save PNG…"),
                            icon: "square.and.arrow.down",
                            inProgress: model.isExecuting(.savePNG),
                            perform: { model.perform(.savePNG) }
                        )
                        .disabled(!model.canExport)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.04))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .capsoDarkHUDGlass(cornerRadius: 15)
        .onChange(of: model.subtitles?.activity) { _, _ in
            model.clearActiveActionIfIdle()
        }
    }

    private func previewActionButton(
        _ title: String,
        icon: String,
        isPrimary: Bool = false,
        inProgress: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .opacity(inProgress ? 0 : 1)
                .overlay { if inProgress { ProgressView().controlSize(.small) } }
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(
                    isPrimary ? CapsoPalette.darkAccent : Color.white.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(LongCapturePlainButtonStyle())
        .accessibilityLabel(Text(title))
        .help(title)
    }
}
