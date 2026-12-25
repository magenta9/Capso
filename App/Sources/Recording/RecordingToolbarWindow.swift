// App/Sources/Recording/RecordingToolbarWindow.swift
import AppKit
import CameraKit
import CaptureKit
import SharedKit
import SwiftUI

/// Deprecated legacy wrapper retained solely for source compatibility with out-of-slice test suites
/// until integration cleanup removes the remaining direct `RecordingToolbarWindow` references.
/// Production code uses `RecordingCockpitPanel` exclusively.
@available(*, deprecated, message: "Use RecordingCockpitPanel")
@MainActor
final class RecordingToolbarWindow: NSPanel {
    private let onCancelAction: () -> Void
    private let onRecordAction: (RecordingRequest) -> Void
    let toolbarState: RecordingToolbarState

    init(
        selectionRect: CGRect,
        windowSize: CGSize? = nil,
        screen: NSScreen,
        settings: AppSettings,
        isCameraOnly: Bool = false,
        initialCameraEnabled: Bool = false,
        initialCameraDeviceID: String? = nil,
        teleprompterEnabled: Bool = false,
        initialDraft: RecordingToolbarDraft? = nil,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        onRecord: @escaping (RecordingRequest) -> Void,
        onCameraToggled: @escaping (Bool, String?) async -> Bool,
        onChangeArea: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onCameraSettingsChanged: @escaping () -> Void,
        onToggleTeleprompter: (() -> Void)? = nil
    ) {
        let state = RecordingToolbarState(
            settings: settings,
            sourceSize: windowSize ?? selectionRect.size,
            isCameraOnly: isCameraOnly,
            initialCameraEnabled: initialCameraEnabled,
            initialCameraDeviceID: initialCameraDeviceID,
            teleprompterEnabled: teleprompterEnabled,
            initialDraft: initialDraft,
            deviceCatalog: deviceCatalog
        )
        self.toolbarState = state
        self.onCancelAction = onCancel
        self.onRecordAction = onRecord
        let view = RecordingToolbarView(
            displayScale: screen.backingScaleFactor,
            settings: settings,
            state: state,
            onRecord: onRecord,
            onCameraToggled: onCameraToggled,
            onChangeArea: onChangeArea,
            onCancel: onCancel,
            onCameraSettingsChanged: onCameraSettingsChanged,
            onToggleTeleprompter: onToggleTeleprompter ?? {}
        )
        let hosting = NSHostingView(rootView: view)
        let size = CGSize(
            width: min(RecordingCockpitLayout.maxSetupWidth, max(360, ceil(hosting.fittingSize.width))),
            height: RecordingCockpitLayout.barHeight
        )
        let frame = RecordingCockpitLayout.topCenterFrame(
            panelSize: size,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        applyCapsoTier(.darkHUD)
        level = OverlayWindowLevel.stageCanvas
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        installContent(hosting)
    }

    func show() {
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(contentView)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !event.isARepeat {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
                onCancelAction()
            }
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty || modifiers == .option {
            if toolbarState.canRecord, !event.isARepeat {
                EscapeKeyPressSwallower.shared.swallowPhaseTransitionRemainder(of: event)
                onRecordAction(toolbarState.request(forceGIF: modifiers == .option))
            }
            return
        }
        super.keyDown(with: event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
