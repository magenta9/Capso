import AVKit
import CaptureKit
import SwiftUI

struct SubtitleCaptureView: View {
    private enum WorkspaceView: Hashable {
        case framePicker
        case stitchedPreview
    }

    @Bindable var controller: SubtitleCaptureController
    @State private var workspaceView: WorkspaceView = .framePicker

    private var session: SubtitleSession { controller.session }
    private var idle: Bool { controller.activity == .idle }
    private var scanning: Bool { controller.activity == .scanning }
    private var stack: SubtitleStack { session.stack }

    var body: some View {
        VStack(spacing: 0) {
            topbar
            hairlineHorizontal
            if controller.isConfirmingDiscard {
                discardConfirmationBar
                hairlineHorizontal
            }
            HStack(spacing: 0) {
                mainCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(CapsoPalette.studioCanvas)
                hairlineVertical
                rightInspectorPane
                    .frame(minWidth: 264, idealWidth: 286, maxWidth: 320)
                    .background(CapsoPalette.studioChrome)
            }
        }
        .background(CapsoPalette.studioCanvas)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Unified 48pt Dark Studio Topbar

    private var topbar: some View {
        HStack(spacing: 8) {
            workspaceModeSwitcher
            topbarSeparator
            CapsoNeutralSegmentedControl(
                options: [
                    .init(value: SubtitleCaptureController.Mode.manual, label: String(localized: "Manual")),
                    .init(value: SubtitleCaptureController.Mode.automatic, label: String(localized: "Auto")),
                ],
                selection: $controller.mode,
                fontSize: 11.5,
                controlHeight: 26
            )
            .frame(width: 108)
            .disabled((!idle && !scanning) || controller.isConfirmingDiscard)

            setFirstFrameButton

            Spacer(minLength: 6)

            outputActionGroup
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(CapsoPalette.studioChrome)
    }

    private var workspaceModeSwitcher: some View {
        HStack(spacing: 2) {
            workspaceTabButton(title: String(localized: "Frame Picker"), view: .framePicker)
            workspaceTabButton(title: String(localized: "Stitched Preview"), view: .stitchedPreview)
        }
        .padding(2)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.28))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func workspaceTabButton(title: String, view: WorkspaceView) -> some View {
        let isSelected = workspaceView == view
        return Button {
            workspaceView = view
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.74))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? CapsoPalette.darkAccent : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var setFirstFrameButton: some View {
        let isDisabled = !idle || !stack.strips.isEmpty || controller.isConfirmingDiscard
        return ViewThatFits(in: .horizontal) {
            Button(action: controller.replaceFirstFrame) {
                HStack(spacing: 5) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                    Text("Set First Frame")
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .disabled(isDisabled)
            .help("Set the first frame before adding any subtitles.")

            Button(action: controller.replaceFirstFrame) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .disabled(isDisabled)
            .accessibilityLabel("Set First Frame")
            .help("Set the first frame before adding any subtitles.")
        }
    }

    private var outputActionGroup: some View {
        let outputsDisabled = !idle || controller.isConfirmingDiscard || controller.isUploading
        return HStack(spacing: 6) {
            Button {
                controller.finish(.annotate)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "pencil.tip.crop.circle")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Annotate")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .disabled(outputsDisabled)

            Button {
                controller.finish(.copy)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Copy")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut("c", modifiers: .command)
            .disabled(outputsDisabled)

            uploadOutputControl

            Button {
                controller.savePNG()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Save PNG")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: true))
            .keyboardShortcut("s", modifiers: .command)
            .disabled(outputsDisabled)
        }
    }

    @ViewBuilder
    private var uploadOutputControl: some View {
        if controller.isUploading {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
            }
            .frame(minWidth: 92)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.09))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .accessibilityElement()
            .accessibilityLabel("Uploading…")
        } else {
            Button(action: controller.upload) {
                HStack(spacing: 5) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Upload")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(verbatim: "⌘U")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.86))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.black.opacity(0.38))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        )
                }
                .padding(.horizontal, 8)
                .frame(minWidth: 92)
            .frame(height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut("u", modifiers: .command)
            .disabled(!controller.canUpload)
            .help("Upload to Cloud (⌘U)")
        }
    }

    private var topbarSeparator: some View {
        Rectangle()
            .fill(CapsoPalette.studioHairline)
            .frame(width: 1, height: 18)
    }

    private var hairlineHorizontal: some View {
        Rectangle()
            .fill(CapsoPalette.studioHairline)
            .frame(height: 1)
    }

    private var hairlineVertical: some View {
        Rectangle()
            .fill(CapsoPalette.studioHairline)
            .frame(width: 1)
    }

    // MARK: - Inline Discard Confirmation

    private var discardConfirmationBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(CapsoPalette.darkWarning)
            Text("Discard this subtitle capture?")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
            Spacer()
            Button(action: controller.keepEditing) {
                Text("Keep Editing")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut(.cancelAction)

            Button(role: .destructive, action: controller.confirmDiscard) {
                Text("Discard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(CapsoPalette.destructiveRed)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(
            CapsoPalette.studioChrome
                .overlay(CapsoPalette.darkWarning.opacity(0.08))
        )
    }

    // MARK: - Main Canvas (Frame Picker / Stitched Preview)

    @ViewBuilder
    private var mainCanvas: some View {
        switch workspaceView {
        case .framePicker:
            sourcePane
        case .stitchedPreview:
            stitchedPreviewCanvas
        }
    }

    private var sourcePane: some View {
        VStack(spacing: 12) {
            ZStack {
                Color.black
                Image(decorative: session.currentFrame, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        if let player = controller.player, controller.isPlaying {
                            SubtitlePlayerView(player: player)
                                .onReceive(NotificationCenter.default.publisher(
                                    for: .AVPlayerItemDidPlayToEndTime, object: player.currentItem
                                )) { _ in
                                    controller.pausePlayback(at: session.source.duration ?? 0)
                                }
                        }
                    }
                    .overlay {
                        SubtitleBandOverlayHost(session: session, editable: idle && !controller.isConfirmingDiscard)
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(CapsoPalette.studioHairline, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)

            HStack(spacing: 10) {
                if let duration = session.source.duration {
                    SubtitlePlaybackControls(controller: controller, duration: duration)
                        .disabled(!idle || controller.isConfirmingDiscard)
                } else {
                    Spacer()
                }
                captureButton
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(CapsoPalette.studioChrome)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(CapsoPalette.studioHairline, lineWidth: 1)
                    .allowsHitTesting(false)
            )

            HStack(spacing: 8) {
                Text("Drag to select the subtitle strip. Drag its edges to resize.")
                    .foregroundStyle(CapsoPalette.studioMutedText)
                Spacer()
                Button("Reset") {
                    session.band = SubtitleBand(frameHeight: session.currentFrame.height)
                }
                .buttonStyle(.link)
                .tint(CapsoPalette.darkAccent)
                .disabled(!idle || controller.isConfirmingDiscard)
            }
            .font(.system(size: 11.5))

            Text(status)
                .font(.system(size: 11.5))
                .foregroundStyle(controller.message == nil ? CapsoPalette.studioMutedText : CapsoPalette.destructiveRed)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                .lineLimit(2)
                .help(status)
        }
        .padding(18)
    }

    private var stitchedPreviewCanvas: some View {
        ScrollView {
            VStack(spacing: 12) {
                VStack(spacing: 0) {
                    Image(decorative: stack.firstFrame, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .accessibilityLabel("First Frame")
                    ForEach(stack.strips) { strip in
                        Image(decorative: strip.image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .accessibilityLabel("Subtitle Strip")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(CapsoPalette.studioHairline, lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)

                Text(verbatim: "\(stack.firstFrame.width) × \(stack.height) px")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    private var status: String {
        if let message = controller.message { return message }
        if controller.mode == .manual {
            return String(localized: "The first frame is included. Append a strip when the next subtitle appears.")
        }
        if controller.isAtEnd {
            return stack.strips.isEmpty
                ? String(localized: "No new subtitles found. Check the strip and seek back to try again.")
                : String(localized: "Scan complete. Review the image before saving.")
        }
        return String(localized: "Scan visible subtitles from the current position to the end of the video.")
    }

    private var captureButton: some View {
        Button(action: controller.capture) {
            HStack(spacing: 5) {
                if controller.mode == .manual {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .bold))
                    Text("Append Subtitle")
                        .font(.system(size: 12, weight: .semibold))
                } else if scanning {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Pause")
                        .font(.system(size: 12, weight: .semibold))
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Start Scan")
                        .font(.system(size: 12, weight: .semibold))
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
        }
        .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
        .keyboardShortcut(.return, modifiers: [])
        .disabled(!controller.canCapture)
    }

    // MARK: - Right Inspector Pane

    private var rightInspectorPane: some View {
        VStack(spacing: 0) {
            SubtitlePreview(
                session: session,
                editable: idle && !controller.isConfirmingDiscard,
                onMoveStrip: controller.moveStrip(id:by:),
                onRemoveStrip: controller.removeStrip(id:)
            )
            hairlineHorizontal
            inspectorFooter
        }
    }

    private var inspectorFooter: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: "\(stack.firstFrame.width) × \(stack.height) px")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                Spacer()
                if !idle {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }
            }

            HStack(spacing: 8) {
                cancelButton
                Button {
                    controller.finish(.done)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Done")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                }
                .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
                .disabled(!idle || controller.isConfirmingDiscard || controller.isUploading)
                .help("Use your usual screenshot actions.")
            }
        }
        .padding(12)
        .background(CapsoPalette.studioChrome)
    }

    @ViewBuilder
    private var cancelButton: some View {
        let base = Button(action: controller.requestCancel) {
            Text("Cancel")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 28)
        }
        .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
        .disabled(controller.activity == .exporting || controller.activity == .choosingFile || controller.isUploading)

        if controller.isConfirmingDiscard {
            base
        } else {
            base.keyboardShortcut(.cancelAction)
        }
    }
}

private struct SubtitleStudioOutputButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if prominent {
            configuration.isPressed ? CapsoPalette.darkAccent.opacity(0.84) : CapsoPalette.darkAccent
        } else {
            configuration.isPressed ? Color.white.opacity(0.16) : Color.white.opacity(0.09)
        }
        let border: Color = prominent ? Color.white.opacity(0.24) : Color.white.opacity(0.10)
        configuration.label
            .foregroundStyle(Color.white)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(border, lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .opacity(isEnabled ? 1 : 0.38)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Isolated leaf host for `SubtitleBandOverlay` so 60-120Hz strip drags do not
/// invalidate the surrounding video pane or preview strip list.
private struct SubtitleBandOverlayHost: View {
    @Bindable var session: SubtitleSession
    let editable: Bool

    var body: some View {
        SubtitleBandOverlay(band: $session.band)
            .allowsHitTesting(editable)
    }
}

/// Placement of the subtitle strip drag hint badge using its measured height.
/// Returns `nil` when neither above nor below the cyan strip has enough clearance.
enum SubtitleDragHintPlacement: Equatable {
    case above(y: CGFloat)
    case below(y: CGFloat)

    static let minimumOverlayWidth: CGFloat = 160
    static let edgeGap: CGFloat = 8
    static let stripGap: CGFloat = 8

    var offsetY: CGFloat {
        switch self {
        case .above(let y), .below(let y): y
        }
    }

    static func resolve(
        containerSize: CGSize,
        bandTop: CGFloat,
        bandBottom: CGFloat,
        hintHeight: CGFloat
    ) -> Self? {
        guard containerSize.width >= minimumOverlayWidth, hintHeight > 0 else { return nil }
        let requiredClearance = hintHeight + edgeGap + stripGap
        let canPlaceAbove = bandTop >= requiredClearance
        if canPlaceAbove {
            return .above(y: bandTop - hintHeight - stripGap)
        }
        let canPlaceBelow = (containerSize.height - bandBottom) >= requiredClearance
        if canPlaceBelow {
            return .below(y: bandBottom + stripGap)
        }
        return nil
    }
}

struct SubtitleBandOverlay: View {
    @Binding var band: SubtitleBand
    var showsDragHint: Bool = false
    @State private var initialBand: SubtitleBand?
    @State private var measuredHintHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let scale = size.height / CGFloat(band.frameHeight)
            let top = CGFloat(band.rows.lowerBound) * scale
            let bottom = CGFloat(band.rows.upperBound) * scale
            let hintPlacement = showsDragHint
                ? SubtitleDragHintPlacement.resolve(
                    containerSize: size,
                    bandTop: top,
                    bandBottom: bottom,
                    hintHeight: measuredHintHeight
                )
                : nil
            ZStack(alignment: .top) {
                Color.black.opacity(0.38).frame(height: top)
                Color.black.opacity(0.38).frame(height: max(0, size.height - bottom)).offset(y: bottom)
                Rectangle().strokeBorder(CapsoPalette.subtitleGuideCyan, lineWidth: 2)
                    .frame(height: bottom - top).offset(y: top)
                ForEach(0..<2) { index in
                    let edge = index == 0 ? top : bottom
                    Capsule().fill(.white).frame(width: 38, height: 5)
                        .shadow(radius: 2).offset(y: max(0, min(edge - 2.5, size.height - 5)))
                }
                if showsDragHint, size.width >= SubtitleDragHintPlacement.minimumOverlayWidth {
                    dragHintBadge(maxWidth: max(120, size.width - 20))
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { newHeight in
                            if abs(measuredHintHeight - newHeight) > 0.5 {
                                measuredHintHeight = newHeight
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 10)
                        .offset(y: hintPlacement?.offsetY ?? 0)
                        .opacity(hintPlacement == nil ? 0 : 1)
                        .accessibilityHidden(hintPlacement == nil)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                if initialBand == nil { initialBand = band }
                band = (initialBand ?? band).dragged(
                    from: value.startLocation.y, to: value.location.y, previewHeight: size.height
                )
            }.onEnded { _ in initialBand = nil })
        }
        .accessibilityElement()
        .accessibilityLabel("Subtitle Strip")
        .accessibilityValue(Text(verbatim: "\(band.rows.lowerBound) – \(band.rows.upperBound) px"))
    }

    private func dragHintBadge(maxWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text("Drag to select the subtitle strip. Drag its edges to resize.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle()
                .fill(Color.white.opacity(0.22))
                .frame(width: 1, height: 11)
            Text(verbatim: "\(band.rows.count) px")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(CapsoPalette.subtitleGuideCyan)
                .fixedSize()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: min(maxWidth, 420), alignment: .leading)
        .background(Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.90), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(CapsoPalette.subtitleGuideCyan.opacity(0.55), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 6, y: 2)
    }
}

/// Two-step inline delete guard so an accidental tap on the subtitle strip
/// trash button never permanently discards a captured frame.
struct SubtitleStripDeleteConfirmation: Equatable {
    private(set) var pendingStripID: UUID?

    func isConfirming(_ stripID: UUID?) -> Bool {
        guard let stripID else { return false }
        return pendingStripID == stripID
    }

    mutating func requestDelete(id: UUID?) {
        pendingStripID = id
    }

    mutating func cancel() {
        pendingStripID = nil
    }

    /// Consumes and returns the strip ID only when confirmation matches `id`.
    mutating func confirmDelete(id: UUID?) -> UUID? {
        guard let id, pendingStripID == id else { return nil }
        pendingStripID = nil
        return id
    }

    mutating func sync(selection: UUID?, editable: Bool) {
        guard editable, let selection, pendingStripID == selection else {
            pendingStripID = nil
            return
        }
    }
}

struct SubtitlePreview: View {
    let session: SubtitleSession
    let editable: Bool
    var compact = false
    var onMoveStrip: ((UUID, Int) -> Void)? = nil
    var onRemoveStrip: ((UUID) -> Void)? = nil
    @State private var selection: UUID?
    @State private var deleteConfirmation = SubtitleStripDeleteConfirmation()

    private var strips: [SubtitleStack.Strip] { session.stack.strips }
    private var index: Int? { strips.firstIndex { $0.id == selection } }
    private var isConfirmingDelete: Bool { editable && deleteConfirmation.isConfirming(selection) }

    var body: some View {
        VStack(spacing: compact ? 6 : 10) {
            if !compact {
                HStack(spacing: 6) {
                    CapsoInspectorSectionHeader("Preview")
                    Text(verbatim: "\(strips.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CapsoPalette.subtitleGuideCyan)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(
                            Capsule()
                                .fill(CapsoPalette.subtitleGuideCyan.opacity(0.16))
                        )
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Image(decorative: session.stack.firstFrame, scale: 1)
                            .resizable().aspectRatio(contentMode: .fit)
                            .accessibilityLabel("First Frame")
                        ForEach(strips) { strip in
                            Button { selection = strip.id } label: {
                                Image(decorative: strip.image, scale: 1)
                                    .resizable().aspectRatio(contentMode: .fit)
                                    .overlay {
                                        if selection == strip.id && editable {
                                            Rectangle().strokeBorder(CapsoPalette.darkAccent, lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Subtitle Strip")
                            .id(strip.id)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .padding(compact ? 0 : 6)
                .background {
                    if !compact {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.black.opacity(0.32))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(CapsoPalette.studioCardBorder, lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            )
                    }
                }
                .onAppear {
                    if compact, let last = strips.last { selection = last.id }
                }
                .onChange(of: strips.count) { previous, current in
                    if current > previous || index == nil { selection = strips.last?.id }
                    deleteConfirmation.sync(selection: selection, editable: editable)
                }
                .onChange(of: selection) { _, id in
                    deleteConfirmation.sync(selection: id, editable: editable)
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: editable) { _, isEditable in
                    deleteConfirmation.sync(selection: selection, editable: isEditable)
                }
                .onChange(of: index) { _, _ in
                    if let selection { proxy.scrollTo(selection) }
                }
            }

            if compact && strips.isEmpty {
                Label("First Frame", systemImage: "photo")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                stripControlRow
                    .padding(.top, compact ? 2 : 0)
                    .padding(.bottom, compact ? 4 : 0)
                    .disabled(!editable)
            }
        }
        .padding(compact ? 8 : 12)
    }

    @ViewBuilder
    private var stripControlRow: some View {
        if isConfirmingDelete {
            HStack(spacing: compact ? 6 : 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: compact ? 11 : 12))
                    .foregroundStyle(CapsoPalette.darkWarning)
                    .accessibilityHidden(true)
                Button {
                    deleteConfirmation.cancel()
                } label: {
                    if compact {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .accessibilityLabel("Cancel")
                    } else {
                        Text("Cancel")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                }
                .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
                .help("Cancel")

                Spacer(minLength: 4)

                Button(role: .destructive) {
                    if let id = deleteConfirmation.confirmDelete(id: selection) {
                        remove(id: id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Delete")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(CapsoPalette.destructiveRed)
                    )
                }
                .buttonStyle(.plain)
                .help("Delete")
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(CapsoPalette.darkWarning.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(CapsoPalette.darkWarning.opacity(0.38), lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
        } else {
            HStack(spacing: compact ? 6 : 8) {
                Button { move(-1) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
                .disabled(index == nil || index == 0)
                .help("Move Up")

                Button { move(1) } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
                .disabled(index == nil || index == strips.count - 1)
                .help("Move Down")

                Spacer()

                Button(role: .destructive) {
                    deleteConfirmation.requestDelete(id: selection)
                } label: {
                    if compact {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 24)
                            .accessibilityLabel("Delete")
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Delete")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                    }
                }
                .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
                .help("Delete")
                .disabled(selection == nil)
            }
        }
    }

    private func move(_ offset: Int) {
        guard let selection else { return }
        if let onMoveStrip {
            onMoveStrip(selection, offset)
        } else {
            session.stack.move(id: selection, by: offset)
        }
    }

    private func remove(id: UUID) {
        if let onRemoveStrip {
            onRemoveStrip(id)
        } else {
            session.stack.remove(id: id)
        }
    }
}

private struct SubtitlePlaybackControls: View {
    let controller: SubtitleCaptureController
    let duration: TimeInterval
    @State private var scrub: TimeInterval?

    private var time: TimeInterval { scrub ?? controller.playhead ?? controller.session.position }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: controller.togglePlayback) {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut(.space, modifiers: [])

            Button { controller.stepFrame(by: -1) } label: {
                Image(systemName: "backward.frame.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut(.leftArrow, modifiers: [])
            .help("Previous Frame")
            .disabled(time <= 0)

            Button { controller.stepFrame(by: 1) } label: {
                Image(systemName: "forward.frame.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(SubtitleStudioOutputButtonStyle(prominent: false))
            .keyboardShortcut(.rightArrow, modifiers: [])
            .help("Next Frame")
            .disabled(time >= duration)

            Slider(value: Binding(get: { time }, set: { scrub = $0 }), in: 0...duration) { editing in
                if !editing, let scrub {
                    controller.seek(to: scrub)
                    self.scrub = nil
                }
            }
            .tint(CapsoPalette.darkAccent)
            .accessibilityLabel("Video Position")

            Text(verbatim: "\(label(time)) / \(label(duration))")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(CapsoPalette.studioMutedText)
        }
    }

    private func label(_ value: TimeInterval) -> String {
        String(format: "%02d:%05.2f", Int(value) / 60, value.truncatingRemainder(dividingBy: 60))
    }
}

private struct SubtitlePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
