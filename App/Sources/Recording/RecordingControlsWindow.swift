// App/Sources/Recording/RecordingControlsWindow.swift
import AppKit
import SwiftUI
import RecordingKit

@MainActor
final class RecordingControlsWindow: NSPanel {
    init(recordingFrame: CGRect, screen: NSScreen, recorder: ScreenRecorder, onStop: @escaping () -> Void,
         onRestart: @escaping () -> Void, onDelete: @escaping () -> Void, recordingLabel: String? = nil) {
        let width: CGFloat = recordingLabel == nil ? 250 : 390
        let height: CGFloat = 52

        let screenFrame = screen.visibleFrame
        var x = recordingFrame.midX - width / 2
        var y = recordingFrame.minY - height - 18

        // If there isn't enough room below, place above the selection instead.
        if y < screenFrame.minY + 8 {
            y = recordingFrame.maxY + 18
        }

        // Clamp horizontally and vertically to the visible screen.
        x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - width - 8))
        y = max(screenFrame.minY + 8, min(y, screenFrame.maxY - height - 8))

        super.init(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.isMovableByWindowBackground = true
        self.sharingType = .none

        let view = RecordingControlsView(recorder: recorder, onStop: onStop, onRestart: onRestart, onDelete: onDelete, recordingLabel: recordingLabel)
        self.contentView = NSHostingView(rootView: view)
    }

    func show() { makeKeyAndOrderFront(nil) }
}

private struct RecordingControlsView: View {
    let recorder: ScreenRecorder
    let onStop: () -> Void
    let onRestart: () -> Void
    let onDelete: () -> Void
    let recordingLabel: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var paused: Bool { recorder.state == .paused }
    private var accent: Color { paused ? .orange : Color(red: 1, green: 0.32, blue: 0.35) }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 32, height: 32)
                    .background(Color(red: 0.79, green: 0.12, blue: 0.18), in: Circle())
            }
            .disabled(!recorder.state.isActive && !(recordingLabel == nil && recorder.state == .preparing))
            .accessibilityLabel(Text("Stop recording"))
            .help("Stop recording")

            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(formatTime(recorder.elapsedTime))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .foregroundStyle(accent)
            .frame(minWidth: 59)

            Divider().frame(height: 18)
            if let recordingLabel {
                Text(recordingLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(recordingLabel)
            } else {
                control(paused ? "play.fill" : "pause.fill", paused ? "Resume recording" : "Pause recording",
                        highlighted: paused) {
                    if recorder.state == .recording { recorder.pause() }
                    else if paused { recorder.resume() }
                }
                control("arrow.counterclockwise", "Restart recording", action: onRestart)
                control("trash", "Delete recording", action: onDelete)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(height: 50)
        .background(RecordingPanelBackground())
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: paused)
    }

    private func control(_ symbol: String, _ label: LocalizedStringKey, highlighted: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background(highlighted ? Color.orange.opacity(0.38) : .white.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .disabled(!recorder.state.isActive)
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
