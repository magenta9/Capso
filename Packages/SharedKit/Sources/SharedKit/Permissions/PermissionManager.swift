import AppKit
import AVFoundation
import CoreGraphics
import Observation
@preconcurrency import ScreenCaptureKit

public enum PermissionAuthorizationStatus: String, Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted

    public var isGranted: Bool {
        self == .authorized
    }

    /// True when macOS will no longer present an in-app authorization prompt
    /// and the user must enable access in System Settings instead.
    public var requiresSystemSettings: Bool {
        self == .denied || self == .restricted
    }

    public init(avStatus: AVAuthorizationStatus) {
        switch avStatus {
        case .authorized:
            self = .authorized
        case .notDetermined:
            self = .notDetermined
        case .restricted:
            self = .restricted
        case .denied:
            self = .denied
        @unknown default:
            self = .denied
        }
    }
}

public enum PermissionAction: Equatable, Sendable {
    case request
    case openSettings
}

public enum PermissionKind: String, CaseIterable, Sendable {
    case screenRecording
    case accessibility
    case inputMonitoring
    case camera
    case microphone

    public var settingsURL: URL {
        switch self {
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .inputMonitoring:
            // Input Monitoring pane (ListenEvent) — required for global keystroke visualizer.
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        case .camera:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        }
    }

    /// Determines whether the primary Preferences button should invoke the system
    /// permission prompt or route directly to macOS System Settings.
    public func primaryAction(for status: PermissionAuthorizationStatus) -> PermissionAction {
        switch self {
        case .screenRecording, .accessibility, .inputMonitoring:
            return .openSettings
        case .camera, .microphone:
            switch status {
            case .notDetermined:
                return .request
            case .authorized, .denied, .restricted:
                return .openSettings
            }
        }
    }
}

public struct PermissionSystemClient: Sendable {
    public var preflightScreenRecording: @Sendable () -> Bool
    public var screenRecordingStatus: @Sendable () async -> Bool
    public var accessibilityStatus: @Sendable () -> Bool
    public var inputMonitoringStatus: @Sendable () -> Bool
    public var cameraStatus: @Sendable () -> PermissionAuthorizationStatus
    public var requestCamera: @Sendable () async -> Bool
    public var microphoneStatus: @Sendable () -> PermissionAuthorizationStatus
    public var requestMicrophone: @Sendable () async -> Bool
    public var openSettingsURL: @Sendable (URL) -> Void

    public init(
        preflightScreenRecording: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        screenRecordingStatus: @escaping @Sendable () async -> Bool = {
            // A live check reflects consent expirations that preflight alone can miss.
            (try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) != nil
        },
        accessibilityStatus: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
        inputMonitoringStatus: @escaping @Sendable () -> Bool = { CGPreflightListenEventAccess() },
        cameraStatus: @escaping @Sendable () -> PermissionAuthorizationStatus = {
            PermissionAuthorizationStatus(avStatus: AVCaptureDevice.authorizationStatus(for: .video))
        },
        requestCamera: @escaping @Sendable () async -> Bool = {
            await AVCaptureDevice.requestAccess(for: .video)
        },
        microphoneStatus: @escaping @Sendable () -> PermissionAuthorizationStatus = {
            PermissionAuthorizationStatus(avStatus: AVCaptureDevice.authorizationStatus(for: .audio))
        },
        requestMicrophone: @escaping @Sendable () async -> Bool = {
            await AVCaptureDevice.requestAccess(for: .audio)
        },
        openSettingsURL: @escaping @Sendable (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        }
    ) {
        self.preflightScreenRecording = preflightScreenRecording
        self.screenRecordingStatus = screenRecordingStatus
        self.accessibilityStatus = accessibilityStatus
        self.inputMonitoringStatus = inputMonitoringStatus
        self.cameraStatus = cameraStatus
        self.requestCamera = requestCamera
        self.microphoneStatus = microphoneStatus
        self.requestMicrophone = requestMicrophone
        self.openSettingsURL = openSettingsURL
    }

    public static let live = PermissionSystemClient()
}

@Observable
@MainActor
public final class PermissionManager {
    @ObservationIgnored private let client: PermissionSystemClient
    @ObservationIgnored private var screenRecordingCheckID = 0
    @ObservationIgnored private var appliedScreenRecordingCheckID = 0

    private var checked: Set<PermissionKind> = []
    public private(set) var screenRecordingGranted: Bool = false {
        didSet { checked.insert(.screenRecording) }
    }
    public private(set) var cameraGranted: Bool = false
    public private(set) var microphoneGranted: Bool = false
    public private(set) var accessibilityGranted: Bool = false {
        didSet { checked.insert(.accessibility) }
    }
    public private(set) var inputMonitoringGranted: Bool = false {
        didSet { checked.insert(.inputMonitoring) }
    }

    public private(set) var cameraStatus: PermissionAuthorizationStatus = .notDetermined {
        didSet { checked.insert(.camera) }
    }
    public private(set) var microphoneStatus: PermissionAuthorizationStatus = .notDetermined {
        didSet { checked.insert(.microphone) }
    }

    public init(client: PermissionSystemClient = .live) {
        self.client = client
    }

    public func status(for kind: PermissionKind) -> PermissionAuthorizationStatus {
        switch kind {
        case .screenRecording:
            screenRecordingGranted ? .authorized : .denied
        case .accessibility:
            accessibilityGranted ? .authorized : .denied
        case .inputMonitoring:
            inputMonitoringGranted ? .authorized : .denied
        case .camera:
            cameraStatus
        case .microphone:
            microphoneStatus
        }
    }

    public func primaryAction(for kind: PermissionKind) -> PermissionAction {
        kind.primaryAction(for: status(for: kind))
    }

    /// A system-reported .notDetermined is distinct from a status never checked.
    public func knownStatus(for kind: PermissionKind) -> PermissionAuthorizationStatus? {
        checked.contains(kind) ? status(for: kind) : nil
    }

    /// Read cached authorization decisions without requesting access or listing windows.
    public func preflightPermissions() {
        // Preflight can miss expired consent. Use it only until a live check completes.
        if appliedScreenRecordingCheckID == 0 {
            screenRecordingGranted = client.preflightScreenRecording()
        }
        checkAccessibilityPermission()
        checkInputMonitoringPermission()
        checkCameraPermission()
        checkMicrophonePermission()
    }

    public func refreshAll() async {
        await checkScreenRecordingPermission()
        checkAccessibilityPermission()
        checkInputMonitoringPermission()
        checkCameraPermission()
        checkMicrophonePermission()
    }

    // MARK: - Screen Recording

    public func checkScreenRecordingPermission() async {
        screenRecordingCheckID += 1
        let checkID = screenRecordingCheckID
        let granted = await client.screenRecordingStatus()
        // A slow launch check must not overwrite a newer refresh.
        guard checkID > appliedScreenRecordingCheckID else { return }
        appliedScreenRecordingCheckID = checkID
        screenRecordingGranted = granted
    }

    // MARK: - Camera

    public func checkCameraPermission() {
        let status = client.cameraStatus()
        cameraStatus = status
        cameraGranted = status.isGranted
    }

    public func requestCameraPermission() async {
        let status = client.cameraStatus()
        switch status {
        case .authorized:
            cameraStatus = .authorized
            cameraGranted = true
        case .notDetermined:
            let granted = await client.requestCamera()
            if granted {
                cameraStatus = .authorized
                cameraGranted = true
            } else {
                let updated = client.cameraStatus()
                cameraStatus = updated == .restricted ? .restricted : .denied
                cameraGranted = false
            }
        case .denied, .restricted:
            cameraStatus = status
            cameraGranted = false
        }
    }

    // MARK: - Microphone

    public func checkMicrophonePermission() {
        let status = client.microphoneStatus()
        microphoneStatus = status
        microphoneGranted = status.isGranted
    }

    public func requestMicrophonePermission() async {
        let status = client.microphoneStatus()
        switch status {
        case .authorized:
            microphoneStatus = .authorized
            microphoneGranted = true
        case .notDetermined:
            let granted = await client.requestMicrophone()
            if granted {
                microphoneStatus = .authorized
                microphoneGranted = true
            } else {
                let updated = client.microphoneStatus()
                microphoneStatus = updated == .restricted ? .restricted : .denied
                microphoneGranted = false
            }
        case .denied, .restricted:
            microphoneStatus = status
            microphoneGranted = false
        }
    }

    // MARK: - Accessibility

    public func checkAccessibilityPermission() {
        accessibilityGranted = client.accessibilityStatus()
    }

    /// Prompt the user to grant Accessibility permission.
    /// Opens System Settings if not yet trusted.
    public func requestAccessibilityPermission() {
        // AXIsProcessTrustedWithOptions with prompt option
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Input Monitoring

    public func checkInputMonitoringPermission() {
        inputMonitoringGranted = client.inputMonitoringStatus()
    }

    /// Request Input Monitoring so global keystroke monitors can receive events.
    /// Returns whether access is currently granted after the request attempt.
    @discardableResult
    public func requestInputMonitoringPermission() -> Bool {
        if CGPreflightListenEventAccess() {
            inputMonitoringGranted = true
            return true
        }
        let granted = CGRequestListenEventAccess()
        inputMonitoringGranted = granted
        return granted
    }

    // MARK: - Interactive Preferences Action

    /// Handles a user-initiated permission action in Preferences:
    /// prompts when `.notDetermined`, and opens the corresponding macOS System Settings
    /// pane when access is `.denied`, `.restricted`, already `.authorized`, or managed in Settings.
    public func requestOrOpenSettings(for kind: PermissionKind) async {
        switch kind {
        case .screenRecording:
            openSettings(for: kind)
        case .accessibility:
            requestAccessibilityPermission()
            openSettings(for: kind)
        case .inputMonitoring:
            _ = requestInputMonitoringPermission()
            openSettings(for: kind)
        case .camera:
            checkCameraPermission()
            if cameraStatus == .notDetermined {
                await requestCameraPermission()
            } else {
                openSettings(for: kind)
            }
        case .microphone:
            checkMicrophonePermission()
            if microphoneStatus == .notDetermined {
                await requestMicrophonePermission()
            } else {
                openSettings(for: kind)
            }

        }
    }

    // MARK: - Open System Settings

    public func openInputMonitoringSettings() {
        openSettings(for: .inputMonitoring)
    }

    public func openSettings(for kind: PermissionKind) {
        client.openSettingsURL(kind.settingsURL)
    }
}
