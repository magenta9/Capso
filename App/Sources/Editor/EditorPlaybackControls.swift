import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MotionKit
import SharedKit
import ExportKit

struct EditorPlaybackLayoutSnapshot: Equatable {
    enum ExportMode: Equatable {
        case inlinePickers
        case compactMenu
        case compactMenuIconOnly
    }

    var exportMode: ExportMode?
    var estimatedSizeFrame: CGRect = .zero
    var copyButtonFrame: CGRect = .zero
    var saveButtonFrame: CGRect = .zero
}

struct EditorPlaybackLayoutSnapshotKey: PreferenceKey {
    static let defaultValue = EditorPlaybackLayoutSnapshot()

    static func reduce(value: inout EditorPlaybackLayoutSnapshot, nextValue: () -> EditorPlaybackLayoutSnapshot) {
        let next = nextValue()
        if let mode = next.exportMode {
            value.exportMode = mode
        }
        if next.estimatedSizeFrame != .zero {
            value.estimatedSizeFrame = next.estimatedSizeFrame
        }
        if next.copyButtonFrame != .zero {
            value.copyButtonFrame = next.copyButtonFrame
        }
        if next.saveButtonFrame != .zero {
            value.saveButtonFrame = next.saveButtonFrame
        }
    }
}

struct EditorPlaybackControls: View {
    struct LayoutMetrics: Equatable {
        let outerSpacing: CGFloat
        let transportGroupSpacing: CGFloat
        let stepButtonMinWidth: CGFloat
        let playButtonWidth: CGFloat
        let undoRedoSpacing: CGFloat
        let undoRedoButtonMinWidth: CGFloat
        let spacerMinLength: CGFloat
        let timecodeSpacing: CGFloat
        let timecodeFontSize: CGFloat
        let timecodeSlashFontSize: CGFloat
        let estimatedSizeFontSize: CGFloat
        let inlineExportSpacing: CGFloat
        let compactExportSpacing: CGFloat
        let compactIconOnlyExportSpacing: CGFloat
        let showsEstimatedSizeInCompactMenu: Bool
        let formatPickerWidth: CGFloat
        let codecPickerWidth: CGFloat
        let qualityPickerWidth: CGFloat

        static func forMode(ownsSourceFile: Bool) -> LayoutMetrics {
            if ownsSourceFile {
                LayoutMetrics(
                    outerSpacing: 5,
                    transportGroupSpacing: 1,
                    stepButtonMinWidth: 20,
                    playButtonWidth: 24,
                    undoRedoSpacing: 1,
                    undoRedoButtonMinWidth: 20,
                    spacerMinLength: 2,
                    timecodeSpacing: 3,
                    timecodeFontSize: 11,
                    timecodeSlashFontSize: 10.5,
                    estimatedSizeFontSize: 10.5,
                    inlineExportSpacing: 4,
                    compactExportSpacing: 5,
                    compactIconOnlyExportSpacing: 4,
                    showsEstimatedSizeInCompactMenu: true,
                    formatPickerWidth: 54,
                    codecPickerWidth: 62,
                    qualityPickerWidth: 74
                )
            } else {
                LayoutMetrics(
                    outerSpacing: 8,
                    transportGroupSpacing: 2,
                    stepButtonMinWidth: 24,
                    playButtonWidth: 28,
                    undoRedoSpacing: 2,
                    undoRedoButtonMinWidth: 24,
                    spacerMinLength: 8,
                    timecodeSpacing: 4,
                    timecodeFontSize: 12,
                    timecodeSlashFontSize: 11,
                    estimatedSizeFontSize: 11,
                    inlineExportSpacing: 6,
                    compactExportSpacing: 6,
                    compactIconOnlyExportSpacing: 6,
                    showsEstimatedSizeInCompactMenu: false,
                    formatPickerWidth: 68,
                    codecPickerWidth: 72,
                    qualityPickerWidth: 86
                )
            }
        }
    }

    @Bindable var coordinator: EditorCoordinator

    private var isRecording: Bool { coordinator.ownsSourceFile }
    private var usesCompactRecordingLayout: Bool { coordinator.ownsSourceFile }
    private var layout: LayoutMetrics { .forMode(ownsSourceFile: usesCompactRecordingLayout) }

    var body: some View {
        let playback = coordinator.playbackSlice
        HStack(spacing: layout.outerSpacing) {
            // Transport Controls
            HStack(spacing: layout.transportGroupSpacing) {
                Button {
                    coordinator.stepFrame(forward: false)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .frame(minWidth: layout.stepButtonMinWidth, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(coordinator.recordingText("Previous Frame (←)"))

                Button(action: { coordinator.togglePlayback() }) {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: layout.playButtonWidth, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])

                Button {
                    coordinator.stepFrame(forward: true)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .frame(minWidth: layout.stepButtonMinWidth, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(coordinator.recordingText("Next Frame (→)"))
            }

            if isRecording {
                timecode
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            } else {
                timecode
            }

            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(width: 1, height: 16)

            undoRedo
            if isRecording {
                ViewThatFits(in: .horizontal) {
                    addMenu(compact: false)
                    addMenu(compact: true)
                }
                .layoutPriority(1)
            } else {
                addMenu(compact: false)
            }
            Spacer(minLength: layout.spacerMinLength)

            ViewThatFits(in: .horizontal) {
                exportInlineBar
                    .fixedSize()
                exportMenuBar(iconOnlyActions: false)
                    .fixedSize()
                exportMenuBar(iconOnlyActions: true)
            }
        }
        .disabled(coordinator.isExporting)
    }

    var exportInlineBar: some View {
        HStack(spacing: layout.inlineExportSpacing) {
            estimatedSizeBadge
            exportPickers
            copyButton
            saveButton
        }
        .background(
            Color.clear.preference(
                key: EditorPlaybackLayoutSnapshotKey.self,
                value: EditorPlaybackLayoutSnapshot(exportMode: .inlinePickers)
            )
        )
    }

    func exportMenuBar(iconOnlyActions: Bool) -> some View {
        HStack(spacing: iconOnlyActions ? layout.compactIconOnlyExportSpacing : layout.compactExportSpacing) {
            if layout.showsEstimatedSizeInCompactMenu {
                estimatedSizeBadge
            }
            exportMenu
            if iconOnlyActions {
                copyButton.labelStyle(.iconOnly).help("Copy")
                saveButton.labelStyle(.iconOnly).help("Save")
            } else {
                copyButton
                saveButton
            }
        }
        .background(
            Color.clear.preference(
                key: EditorPlaybackLayoutSnapshotKey.self,
                value: EditorPlaybackLayoutSnapshot(
                    exportMode: iconOnlyActions ? .compactMenuIconOnly : .compactMenu
                )
            )
        )
    }

    private var timecode: some View {
        HStack(spacing: layout.timecodeSpacing) {
            PlaybackCurrentTimeText(coordinator: coordinator, fontSize: layout.timecodeFontSize)
            Text("/")
                .font(.system(size: layout.timecodeSlashFontSize))
                .foregroundStyle(.tertiary)
            Text(coordinator.formatTime(coordinator.playbackDuration))
                .font(.system(size: layout.timecodeFontSize, weight: .medium, design: .monospaced))
                .foregroundStyle(isRecording ? .secondary : .tertiary)
        }
    }

    private var undoRedo: some View {
        HStack(spacing: layout.undoRedoSpacing) {
            Button {
                coordinator.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .medium))
                    .frame(minWidth: layout.undoRedoButtonMinWidth, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!coordinator.canUndo)
            .opacity(coordinator.canUndo ? 1 : 0.35)
            .help(coordinator.recordingText("Undo (⌘Z)"))

            Button {
                coordinator.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 11, weight: .medium))
                    .frame(minWidth: layout.undoRedoButtonMinWidth, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!coordinator.canRedo)
            .opacity(coordinator.canRedo ? 1 : 0.35)
            .help(coordinator.recordingText("Redo (⇧⌘Z)"))
        }
    }

    private func addMenu(compact: Bool) -> some View {
        Menu {
            Section(coordinator.recordingText("Timeline")) {
                Button {
                    coordinator.addCut(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Cut Region"), systemImage: "scissors")
                }

                Button {
                    coordinator.addSpeedSegment(at: coordinator.currentTime, rate: 2.0)
                } label: {
                    Label(coordinator.recordingText("Speed (2x)"), systemImage: "gauge.with.needle")
                }

                Button {
                    coordinator.addFreezeFrame(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Freeze Frame"), systemImage: "snowflake")
                }

                Button {
                    coordinator.addMarker(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Marker"), systemImage: isRecording ? "flag.fill" : "diamond")
                }
            }

            Section(coordinator.recordingText("Visual Effects")) {
                Button {
                    coordinator.addZoomSegment(at: coordinator.currentTime)
                } label: {
                    Label("Zoom", systemImage: "magnifyingglass")
                }

                Button {
                    coordinator.addMotion3DEffect(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("3D Motion"), systemImage: "cube")
                }

                Button {
                    coordinator.addBlurEffect(at: coordinator.currentTime)
                } label: {
                    Label("Blur", systemImage: "drop.fill")
                }
                Button {
                    coordinator.addSpotlightEffect(at: coordinator.currentTime)
                } label: {
                    Label("Spotlight", systemImage: "light.max")
                }
            }

            Section(coordinator.recordingText("Overlays & Captions")) {
                Button {
                    coordinator.addStickerEffect(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Sticker"), systemImage: "face.smiling")
                }

                Button {
                    if let first = BuiltInMotionTemplates.all.first {
                        coordinator.addHTMLOverlay(template: first, at: coordinator.currentTime)
                    }
                } label: {
                    Label(coordinator.recordingText("HTML Motion"), systemImage: "sparkles.rectangle.stack")
                }

                Button {
                    coordinator.addSubtitleCue(at: coordinator.currentTime)
                } label: {
                    Label(coordinator.recordingText("Subtitle Cue"), systemImage: "captions.bubble")
                }
            }
        } label: {
            if compact {
                Label("Add", systemImage: "plus").labelStyle(.iconOnly)
            } else {
                Label("Add", systemImage: "plus").labelStyle(.titleAndIcon)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var estimatedSizeBadge: some View {
        Text(verbatim: coordinator.estimatedExportSizeText)
            .font(.system(size: layout.estimatedSizeFontSize, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .help("Estimated Size")
            .accessibilityIdentifier("editor.playback.estimatedSize")
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: EditorPlaybackLayoutSnapshotKey.self,
                        value: EditorPlaybackLayoutSnapshot(estimatedSizeFrame: geo.frame(in: .global))
                    )
                }
            )
    }

    @ViewBuilder
    private var exportPickers: some View {
        Picker("Format", selection: $coordinator.outputFormat) {
            ForEach(EditorOutputFormat.allCases) { fmt in
                Text(fmt.displayName).tag(fmt)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .frame(width: layout.formatPickerWidth)
        .help(coordinator.recordingText("Output format"))

        if coordinator.outputFormat.supportsVideoCodecSelection {
            Picker(coordinator.recordingText("Codec"), selection: $coordinator.exportCodec) {
                codecOptions
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: layout.codecPickerWidth)
            .help(coordinator.recordingText("Video codec"))
        }

        if coordinator.outputFormat.supportsQualitySelection {
            Picker("Quality", selection: $coordinator.exportQuality) {
                qualityOptions
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: layout.qualityPickerWidth)
            .help(coordinator.gifBudgetAdjustmentNotice ?? coordinator.recordingText("Export quality preset"))
        }
    }

    private var exportMenu: some View {
        Menu {
            Picker("Format", selection: $coordinator.outputFormat) {
                ForEach(EditorOutputFormat.allCases) { format in
                    Text(format.displayName).tag(format)
                }
            }
            .pickerStyle(.inline)
            if coordinator.outputFormat.supportsVideoCodecSelection {
                Picker(coordinator.recordingText("Codec"), selection: $coordinator.exportCodec) {
                    codecOptions
                }
            }
            if coordinator.outputFormat.supportsQualitySelection {
                Picker("Quality", selection: $coordinator.exportQuality) {
                    qualityOptions
                }
            }
        } label: {
            Text(coordinator.outputFormat.displayName)
        }
        .controlSize(.small)
        .fixedSize()
        .help(coordinator.recordingText("Export options"))
        .accessibilityLabel(Text(coordinator.recordingText("Export options")))
        .accessibilityValue(coordinator.outputFormat.displayName)
    }

    @ViewBuilder
    private var codecOptions: some View {
        Text("H.264").tag(VideoCodec.h264)
        Text("HEVC").tag(VideoCodec.hevc)
    }

    @ViewBuilder
    private var qualityOptions: some View {
        Text("Maximum").tag(ExportQuality.maximum)
        Text("Social").tag(ExportQuality.social)
        Text("Web").tag(ExportQuality.web)
    }

    private var saveButton: some View {
        Button(action: { coordinator.saveExport() }) {
            Label("Save", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(EditorTransportActionButtonStyle(prominent: true))
        .accessibilityIdentifier("editor.playback.saveButton")
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: EditorPlaybackLayoutSnapshotKey.self,
                    value: EditorPlaybackLayoutSnapshot(saveButtonFrame: geo.frame(in: .global))
                )
            }
        )
    }

    private var copyButton: some View {
        Button(action: exportToClipboard) {
            Label("Copy", systemImage: "doc.on.doc")
        }
        .buttonStyle(EditorTransportActionButtonStyle(prominent: false))
        .accessibilityIdentifier("editor.playback.copyButton")
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: EditorPlaybackLayoutSnapshotKey.self,
                    value: EditorPlaybackLayoutSnapshot(copyButtonFrame: geo.frame(in: .global))
                )
            }
        )
    }

    private func exportToClipboard() {
        let outputFormat = coordinator.outputFormat
        let codec = coordinator.exportCodec
        let quality = coordinator.exportQuality

        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(outputFormat.fileExtension)

        Task {
            do {
                guard !coordinator.isExporting else { return }
                _ = try await coordinator.exportVideo(
                    format: outputFormat.exportFormat,
                    quality: quality,
                    codec: codec,
                    destination: tempURL,
                    copyToClipboard: { url in
                        NSPasteboard.general.clearContents()
                        return NSPasteboard.general.writeObjects([url as NSURL])
                    }
                )
            } catch {
                coordinator.showExportError(error)
            }
        }
    }
}

extension EditorCoordinator {
    func saveExport(
        format: EditorOutputFormat? = nil,
        presentation: SavePanelPresentation = .live,
        onSaved: @escaping @MainActor () -> Void = {}
    ) {
        guard !isExporting, !SavePanelPresentation.isPresenting else { return }
        let outputFormat = format ?? self.outputFormat
        let codec = exportCodec
        let quality = exportQuality

        let panel = NSSavePanel()
        panel.allowedContentTypes = [outputFormat.contentType]
        panel.nameFieldStringValue = outputFormat.defaultFilename
        panel.canCreateDirectories = true

        presentation.present(panel) { [self] url in
            onRestoreFocus?()
            guard let url else { return }
            Task {
                guard !isExporting else { return }
                do {
                    _ = try await self.exportVideo(
                        format: outputFormat.exportFormat,
                        quality: quality,
                        codec: codec,
                        destination: url
                    )
                    onSaved()
                } catch {
                    self.showExportError(error)
                }
            }
        }
    }

    @MainActor
    func showExportError(
        _ error: Error,
        in window: NSWindow? = nil,
        toastPresenter: ToastPresenter = .shared
    ) {
        if error is CancellationError { return }
        if case ExportError.cancelled = error { return }
        let title = String(localized: "Export Failed")
        let message = project.ownsSourceFile ? editorErrorMessage(error) : String(describing: error)
        let hostWindow = window ?? RecordingEditorWindow.hostWindow(for: self)
        if let hostWindow, hostWindow.isVisible, hostWindow.attachedSheet == nil {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "OK"))
            alert.beginSheetModal(for: hostWindow)
        } else {
            let toastMessage = message.isEmpty ? title : "\(title): \(message)"
            toastPresenter.show(
                message: toastMessage,
                icon: "exclamationmark.triangle.fill",
                iconColor: .recoveryWarning,
                surface: .darkHUD,
                autoDismissAfter: 4.0
            )
        }
    }
}

private struct EditorTransportActionButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .font(.system(size: 11.5, weight: prominent ? .semibold : .medium))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                shape.fill(prominent ? CapsoPalette.darkAccent : Color.white.opacity(0.12))
            )
            .overlay(
                shape.stroke(Color.white.opacity(prominent ? 0.14 : 0.12), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
    }
}

private struct PlaybackCurrentTimeText: View {
    let coordinator: EditorCoordinator
    let fontSize: CGFloat

    var body: some View {
        Text(coordinator.formatTime(coordinator.playbackSlice.currentTime))
            .font(.system(size: fontSize, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
    }
}
