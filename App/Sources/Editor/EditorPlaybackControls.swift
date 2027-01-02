import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SharedKit
import ExportKit

struct EditorPlaybackControls: View {
    @Bindable var coordinator: EditorCoordinator

    var body: some View {
        HStack(spacing: 12) {
            // Play/Pause
            Button(action: { coordinator.togglePlayback() }) {
                Image(systemName: coordinator.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])

            // Time display
            Text(coordinator.formatTime(coordinator.effectiveCurrentTime))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)

            Text("/")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Text(coordinator.formatTime(coordinator.project.effectiveDuration))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)

            Divider()
                .frame(height: 18)

            Menu {
                Button {
                    coordinator.addCut(at: coordinator.currentTime)
                } label: {
                    Label("Cut", systemImage: "scissors")
                }

                Button {
                    coordinator.addZoomSegment(at: coordinator.currentTime)
                } label: {
                    Label("Zoom", systemImage: "magnifyingglass")
                }

                Button {
                    coordinator.addBlurEffect(at: coordinator.currentTime)
                } label: {
                    Label("Blur", systemImage: "drop.fill")
                }

                Button {
                    coordinator.addSpeedSegment(at: coordinator.currentTime)
                } label: {
                    Label("Speed", systemImage: "speedometer")
                }
            } label: {
                Label("Add Effect", systemImage: "plus")
                    .labelStyle(.titleAndIcon)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)

            HStack(spacing: 4) {
                Button { coordinator.undo() } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!coordinator.canUndo)
                .help("Undo")

                Button { coordinator.redo() } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!coordinator.canRedo)
                .help("Redo")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            if coordinator.isExporting {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(coordinator.exportStatusMessage ?? "Exporting…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ProgressView(value: coordinator.exportProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 160)
                            .controlSize(.small)
                        Text("\(Int(coordinator.exportProgress * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            } else {
                Text(verbatim: coordinator.estimatedExportSizeText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help("Estimated Size")

                Button(action: { exportToFile() }) {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(action: { exportToClipboard() }) {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func exportToFile() {
        let outputFormat = coordinator.outputFormat
        let panel = NSSavePanel()
        panel.allowedContentTypes = [outputFormat.contentType]
        panel.nameFieldStringValue = outputFormat.defaultFilename
        panel.canCreateDirectories = true

        SavePanelPresentation.present(panel) { url in
            coordinator.onRestoreFocus?()
            guard let url else { return }
            Task {
                do {
                    _ = try await coordinator.exportVideo(
                        format: outputFormat.exportFormat,
                        quality: coordinator.exportQuality,
                        codec: coordinator.videoCodec,
                        destination: url
                    )
                    // Close the editor window on successful export
                    coordinator.closeEditor()
                } catch {
                    showExportError(error)
                }
            }
        }
    }

    private func exportToClipboard() {
        let pasteboard = NSPasteboard.general
        let version = pasteboard.changeCount
        Task {
            do {
                try await coordinator.copyExport(to: pasteboard, ifUnchangedSince: version)
            } catch {
                showExportError(error)
            }
        }
    }

    @MainActor
    private func showExportError(_ error: Error) {
        guard !coordinator.isClosed else { return }
        if error is CancellationError { return }
        if case ExportError.cancelled = error { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Export Failed")
        alert.informativeText = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        alert.alertStyle = .warning
        alert.runModal()
    }
}

extension EditorCoordinator {
    func copyExport(
        to pasteboard: NSPasteboard, ifUnchangedSince version: Int,
        directory: URL = FileManager.default.temporaryDirectory
    ) async throws {
        guard pasteboard.changeCount == version else { throw CancellationError() }
        let destination = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(outputFormat.fileExtension)
        let url = try await exportVideo(
            format: outputFormat.exportFormat, quality: exportQuality, codec: videoCodec,
            destination: destination
        )
        guard let file = DeliveryFileSnapshot(url) else { throw RecordingDeliveryError.copyFailed }
        guard !isClosed, !Task.isCancelled, pasteboard.changeCount == version else {
            file.removeIfCurrent()
            throw CancellationError()
        }
        guard RecordingClipboard.copy(fileURL: url, pasteboard: pasteboard) else {
            file.removeIfCurrent()
            throw RecordingDeliveryError.copyFailed
        }
        closeEditor()
    }
}
