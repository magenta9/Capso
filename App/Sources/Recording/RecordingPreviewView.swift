import AppKit
import AVFoundation
import Observation
import SharedKit
import SwiftUI

@MainActor
@Observable
final class RecordingPreviewState {
    let delivery = CaptureDelivery()
    var isSaving: Bool { delivery.isBusy }
    var isConfirmingDiscard = false
    var isPlaying: Bool = false
    private(set) var player: AVPlayer?

    @ObservationIgnored nonisolated(unsafe) private var playbackEndObserver: NSObjectProtocol?
    @ObservationIgnored private var loadedURL: URL?

    deinit {
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func togglePlayback(url: URL?) {
        guard !isSaving, !isConfirmingDiscard, let url else { return }

        if isPlaying {
            player?.pause()
            isPlaying = false
            return
        }

        if player == nil || loadedURL != url {
            stopPlayback()
            let item = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            loadedURL = url
            playbackEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.player?.seek(to: .zero)
                    self.isPlaying = false
                }
            }
        }

        player?.play()
        isPlaying = true
    }

    func stopPlayback() {
        player?.pause()
        isPlaying = false
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackEndObserver = nil
        }
        player = nil
        loadedURL = nil
    }
}

struct RecordingPreviewView: View {
    var cardSize: QuickAccessCardSize = .default
    let thumbnail: NSImage?
    var videoURL: URL? = nil
    let duration: String
    let fileSize: String
    let state: RecordingPreviewState
    let onCopy: () -> Void
    let onSave: () -> Void
    var onEdit: (() -> Void)? = nil
    let onClose: () -> Void

    var onDiscard: () -> Void = {}
    var page: CapturePreviewPage?
    var onSaveAs: (() -> Void)?

    @State private var isHoveringMedia = false
    @State private var hoveredIcon: String?

    var body: some View {
        CaptureResultCard(
            cardSize: cardSize,
            delivery: state.delivery,
            page: page,
            confirmingDiscard: state.isConfirmingDiscard,
            onSaveAs: onSaveAs,
            onCopy: onCopy,
            onSave: onSave,
            onClose: onClose,
            onKeep: { state.isConfirmingDiscard = false },
            onDiscard: onDiscard
        ) {
            if let videoURL, !state.isSaving, !state.isConfirmingDiscard {
                Button { state.togglePlayback(url: videoURL) } label: {
                    mediaPreview
                }
                .buttonStyle(.plain)
                .onHover { isHoveringMedia = $0 }
                .help(state.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
                .accessibilityLabel(state.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
                .keyboardShortcut(.space, modifiers: [])
            } else {
                mediaPreview
            }
        } caption: {
            CaptureResultCaption(saved: false, metadata: "\(duration) · \(fileSize)")
        } actions: {
            if cardSize == .small {
                compactActionRow
            } else {
                actionRow()
            }
        }
    }

    private func actionRow(buttonSize: CGSize = CGSize(width: 29, height: 28)) -> some View {
        HStack(spacing: 2) {
            if let onEdit {
                actionButton("Edit", icon: "pencil.tip.crop.circle", key: "e", buttonSize: buttonSize, action: onEdit)
            }
            actionButton("Copy", icon: "doc.on.doc", key: "c", buttonSize: buttonSize, action: onCopy)
            if let onSaveAs {
                actionButton(
                    "Save As…",
                    icon: "square.and.arrow.down.on.square",
                    key: "s",
                    modifiers: [.command, .shift],
                    buttonSize: buttonSize,
                    action: onSaveAs
                )
            }
            actionButton("Save", icon: "square.and.arrow.down", key: "s", primary: true, buttonSize: buttonSize) {
                if let onSaveAs, NSEvent.modifierFlags.contains(.option) {
                    onSaveAs()
                } else {
                    onSave()
                }
            }
        }
    }

    private var compactActionRow: some View {
        actionRow(buttonSize: CGSize(width: 24, height: 24))
            .padding(2)
            .capsoDarkHUDGlass(cornerRadius: 8, shadowRadius: 4, shadowY: 1)
    }

    private var mediaPreview: some View {
        ZStack {
            Color.black
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFit()
            } else if videoURL == nil {
                Image(systemName: "video.fill").font(.title).foregroundStyle(.white.opacity(0.6))
            }
            if let player = state.player {
                InlinePreviewPlayerView(player: player).allowsHitTesting(false)
            }
            if videoURL != nil && !state.isSaving && !state.isConfirmingDiscard && (!state.isPlaying || isHoveringMedia) {
                let playSize: CGFloat = cardSize == .small ? 28 : 34
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: cardSize == .small ? 11 : 13, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: state.isPlaying ? 0 : 1)
                    .frame(width: playSize, height: playSize)
                    .background(.black.opacity(0.58), in: Circle())
                    .offset(y: cardSize == .small ? -11 : 0)
            }
        }
        .contentShape(Rectangle())
    }

    private func actionButton(
        _ title: LocalizedStringKey,
        icon: String,
        key: KeyEquivalent,
        modifiers: EventModifiers = .command,
        primary: Bool = false,
        buttonSize: CGSize = CGSize(width: 29, height: 28),
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            CaptureResultTool(icon: icon, primary: primary, hovered: hoveredIcon == icon, buttonSize: buttonSize)
        }
        .buttonStyle(.plain)
        .onHover { hoveredIcon = $0 ? icon : nil }
        .help(Text(title))
        .accessibilityLabel(Text(title))
        .keyboardShortcut(key, modifiers: modifiers)
    }
}

private struct InlinePreviewPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PreviewPlayerLayerHostView {
        let view = PreviewPlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PreviewPlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class PreviewPlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
