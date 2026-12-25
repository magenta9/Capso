import AppKit
import SwiftUI
import SharedKit

struct PermissionSettingsView: View {
    static let canonicalOrder: [PermissionKind] = [
        .screenRecording,
        .accessibility,
        .microphone,
        .camera,
        .inputMonitoring,
        .speechRecognition,
    ]

    @Bindable var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("Permissions")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Button(action: refresh) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            SettingGroup(title: "Privacy & Security") {
                SettingCard {
                    ForEach(Array(Self.canonicalOrder.enumerated()), id: \.element) { index, kind in
                        permissionRow(
                            kind: kind,
                            title: Self.rowTitle(for: kind),
                            subtitle: Self.rowSubtitle(for: kind),
                            status: viewModel.permissionStatus(for: kind),
                            showDivider: index > 0
                        )
                    }
                }
            }
        }
        .task {
            await viewModel.refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func permissionRow(
        kind: PermissionKind,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        status: PermissionAuthorizationStatus,
        showDivider: Bool = false
    ) -> some View {
        let isGranted = status.isGranted
        let action = kind.primaryAction(for: status)
        return SettingRow(label: title, sublabel: subtitle, showDivider: showDivider) {
            HStack(spacing: 10) {
                statusBadge(isGranted)
                Button(action: {
                    if isGranted {
                        viewModel.openPermissionSettings(kind)
                    } else {
                        request(kind)
                    }
                }) {
                    Label(Self.actionTitle(for: kind, status: status), systemImage: Self.actionIcon(for: kind, status: status))
                }
                .controlSize(.small)
                .help(action == .openSettings ? "Open System Settings" : "Request or manage access in System Settings")
            }
        }
    }

    private func statusBadge(_ isGranted: Bool) -> some View {
        Self.statusBadgeView(
            isGranted: isGranted,
            label: isGranted ? "Allowed" : "Needs Access"
        )
    }

    static func statusBadgeView(isGranted: Bool, label: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isGranted ? Color.green : Color(nsColor: .recoveryWarning))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isGranted ? .secondary : .primary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private static func rowTitle(for kind: PermissionKind) -> LocalizedStringKey {
        switch kind {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .inputMonitoring: "Input Monitoring"
        case .speechRecognition: "Speech Recognition"
        }
    }

    private static func rowSubtitle(for kind: PermissionKind) -> LocalizedStringKey {
        switch kind {
        case .screenRecording: "Required for screenshots and recording"
        case .accessibility: "Required for selected text translation"
        case .microphone: "Required for microphone recording"
        case .camera: "Required for camera overlay"
        case .inputMonitoring: "Required to show key presses while recording"
        case .speechRecognition: "Required for on-device subtitle transcription"
        }
    }

    static func actionTitle(for kind: PermissionKind, status: PermissionAuthorizationStatus) -> LocalizedStringKey {
        switch kind.primaryAction(for: status) {
        case .request:
            return "Request"
        case .openSettings:
            return "Open Settings"
        }
    }

    static func actionIcon(for kind: PermissionKind, status: PermissionAuthorizationStatus) -> String {
        switch kind.primaryAction(for: status) {
        case .request:
            return "hand.tap"
        case .openSettings:
            return "gearshape"
        }
    }

    private func request(_ kind: PermissionKind) {
        Task { await viewModel.requestPermission(kind) }
    }

    private func refresh() {
        Task { await viewModel.refreshPermissions() }
    }
}
