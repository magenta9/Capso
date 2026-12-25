import AppKit
import EditorKit
import ExportKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Capso

@MainActor
final class EditorDeDuplicationTests: XCTestCase {
    private func makeCoordinator(
        source: URL,
        duration: TimeInterval = 10,
        recording: Bool = true,
        audioTracks: [AudioTrackMix] = [],
        audioMix: AudioMixSettings = .default,
        normalizeAudio: Bool = false,
        aspectRatio: CanvasAspectRatio = .auto,
        backgroundAspectRatio: VideoAspectRatio = .auto,
        cursorScale: Double = 1.0,
        cursorStyleScale: Double = 1.0
    ) -> EditorCoordinator {
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source,
            showsCursor: true,
            cursorScale: cursorScale,
            videoDuration: duration,
            videoSize: size,
            recordingAreaSize: size,
            backgroundStyle: BackgroundStyle(enabled: true, aspectRatio: backgroundAspectRatio),
            aspectRatio: aspectRatio,
            cursorStyle: CursorStyleConfig(scale: cursorStyleScale),
            audioMix: audioMix,
            audioTracks: audioTracks,
            normalizeAudio: normalizeAudio,
            ownsSourceFile: recording
        )
        return EditorCoordinator(project: project, outputFormat: .mp4)
    }

    func testRecordingEditorWindowIsStandardNSWindowWithDockPresenceAndSaveProjectAccessory() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for recording in [true, false] {
            let coordinator = makeCoordinator(source: source, recording: recording)
            let window = RecordingEditorWindow(coordinator: coordinator)
            defer { window.close() }

            XCTAssertFalse(window is NSPanel, "RecordingEditorWindow must be a standard NSWindow, not an NSPanel")
            XCTAssertEqual(window.identifier, DockPresenceController.windowIdentifier)
            XCTAssertTrue(window.delegate === window)
            XCTAssertEqual(window.titlebarAccessoryViewControllers.count, 1)
            XCTAssertEqual(window.titlebarAccessoryViewControllers.first?.layoutAttribute, .trailing)
            XCTAssertEqual(
                window.appearance?.name,
                .darkAqua,
                "RecordingEditorWindow must lock to .darkAqua Dark Studio tier for recording=\(recording)"
            )
            XCTAssertFalse(
                window.contentView is NSVisualEffectView,
                "RecordingEditorWindow must replace behind-window vibrancy with flat studio chrome backing"
            )
            XCTAssertEqual(
                window.backgroundColor.usingColorSpace(.sRGB),
                CapsoPalette.nsStudioChrome.usingColorSpace(.sRGB)
            )
        }
    }

    func testCommandSAlwaysSavesProjectNeverHijacksForVideoExport() throws {
        let source = try EditorVideoFixture.make()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-cmd-s-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: dir)
        }

        func makeKeyS(modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "s",
                charactersIgnoringModifiers: "s",
                isARepeat: isRepeat,
                keyCode: 1
            ))
        }

        for recording in [true, false] {
            let coordinator = makeCoordinator(source: source, recording: recording)
            let window = RecordingEditorWindow(coordinator: coordinator)
            defer { window.close() }

            var panelCallCount = 0
            var panelAllowedContentTypes: [UTType] = []
            let bundleURL = dir.appendingPathComponent("project-\(recording).capso")
            window.saveProjectPanelPresentation = SavePanelPresentation(
                schedule: { $0() },
                chooseURL: { panel in
                    panelCallCount += 1
                    panelAllowedContentTypes = panel.allowedContentTypes
                    return bundleURL
                }
            )

            // Held repeat with no project bundle should not present duplicate save panels.
            XCTAssertTrue(window.performKeyEquivalent(with: try makeKeyS(modifiers: .command, isRepeat: true)))
            XCTAssertEqual(panelCallCount, 0)

            // First ⌘S with projectBundleURL == nil must open the .capso Save Project panel (NOT export!).
            XCTAssertTrue(window.performKeyEquivalent(with: try makeKeyS(modifiers: .command)))
            XCTAssertEqual(panelCallCount, 1, "⌘S must invoke Save Project panel for recording=\(recording)")
            XCTAssertEqual(panelAllowedContentTypes, [.capsoProject])
            XCTAssertEqual(coordinator.projectBundleURL, bundleURL)
            XCTAssertFalse(coordinator.isExporting)

            // Subsequent ⌘S with projectBundleURL != nil must save in place without opening a panel.
            coordinator.addCut(at: 2)
            XCTAssertTrue(window.performKeyEquivalent(with: try makeKeyS(modifiers: .command)))
            XCTAssertEqual(panelCallCount, 1, "Second ⌘S must save project in place without reopening panel")
            let loaded = try CapsoProjectBundle.loadBundle(at: bundleURL)
            XCTAssertEqual(loaded.project.trimRegions.count, 1)

            // ⇧⌘S always presents Save Project As panel even when a bundle is already attached.
            XCTAssertTrue(window.performKeyEquivalent(with: try makeKeyS(modifiers: [.command, .shift])))
            XCTAssertEqual(panelCallCount, 2, "⇧⌘S must open Save Project panel")
        }
    }

    func testProjectAndExportErrorsAttachSheetOrFallbackToDarkHUDToast() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }

        let presenter = ToastPresenter()
        presenter.shouldReduceMotion = { true }
        presenter.announceAccessibility = { _ in }
        defer { presenter.dismissCurrent(animated: false) }

        // 1. Nil window fallback -> .darkHUD toast with .recoveryWarning icon.
        EditorCoordinator.showProjectAlert(
            "Failed to Open Project",
            error: CapsoProjectError.missingMedia("media.mov"),
            in: nil,
            toastPresenter: presenter
        )
        let projectToast = try XCTUnwrap(presenter.activeToast)
        XCTAssertEqual(projectToast.surface, .darkHUD)
        XCTAssertEqual(projectToast.resolvedIconColor, .recoveryWarning)
        XCTAssertEqual(projectToast.appearance?.name, .darkAqua)
        presenter.dismissCurrent(animated: false)

        let coordinator = makeCoordinator(source: source, recording: true)
        defer { coordinator.closeEditor() }

        // Cancellation errors must be ignored silently.
        coordinator.showExportError(CancellationError(), in: nil, toastPresenter: presenter)
        coordinator.showExportError(ExportError.cancelled, in: nil, toastPresenter: presenter)
        XCTAssertNil(presenter.activeToast)

        // Export error without a host window falls back to .darkHUD toast.
        coordinator.showExportError(
            NSError(domain: "CapsoTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk full"]),
            in: nil,
            toastPresenter: presenter
        )
        let exportToast = try XCTUnwrap(presenter.activeToast)
        XCTAssertEqual(exportToast.surface, .darkHUD)
        XCTAssertEqual(exportToast.resolvedIconColor, .recoveryWarning)
        presenter.dismissCurrent(animated: false)

        // 2. Visible window -> attaches sheet via beginSheetModal(for:) instead of app-blocking runModal().
        let window = RecordingEditorWindow(coordinator: coordinator)
        window.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        window.orderFrontRegardless()
        defer {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
            window.close()
        }

        coordinator.showExportError(
            NSError(domain: "CapsoTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Export boom"]),
            in: window,
            toastPresenter: presenter
        )
        XCTAssertNotNil(window.attachedSheet, "Export error with visible editor window must attach a sheet")
        XCTAssertNil(presenter.activeToast)
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }

        EditorCoordinator.showProjectAlert(
            "Failed to Save Project",
            error: CapsoProjectError.invalidBundle,
            in: window,
            toastPresenter: presenter
        )
        XCTAssertNotNil(window.attachedSheet, "Project alert with visible editor window must attach a sheet")
        XCTAssertNil(presenter.activeToast)
    }

    func testUnifiedAspectRatioReconcilesLegacyVideoAspectRatioAndUndoesAtomically() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let coordinator = makeCoordinator(
            source: source,
            aspectRatio: .auto,
            backgroundAspectRatio: .portrait4x5
        )
        defer { coordinator.closeEditor() }

        // Legacy backgroundStyle.aspectRatio surfaces through unifiedAspectRatio.
        XCTAssertEqual(coordinator.unifiedAspectRatio, .custom(width: 4, height: 5))

        // Selecting a new ratio sets project.aspectRatio and clears legacy backgroundStyle.aspectRatio.
        coordinator.setUnifiedAspectRatio(.ratio16x9)
        XCTAssertEqual(coordinator.project.aspectRatio, .ratio16x9)
        XCTAssertEqual(coordinator.project.backgroundStyle.aspectRatio, .auto)
        XCTAssertEqual(coordinator.unifiedAspectRatio, .ratio16x9)

        // Resetting to Auto clears both so the legacy ratio cannot resurface.
        coordinator.setUnifiedAspectRatio(.auto)
        XCTAssertEqual(coordinator.project.aspectRatio, .auto)
        XCTAssertEqual(coordinator.project.backgroundStyle.aspectRatio, .auto)
        XCTAssertEqual(coordinator.unifiedAspectRatio, .auto)

        // Undo restores the prior state in one step per change.
        coordinator.undo()
        XCTAssertEqual(coordinator.project.aspectRatio, .ratio16x9)
        coordinator.undo()
        XCTAssertEqual(coordinator.project.aspectRatio, .auto)
        XCTAssertEqual(coordinator.project.backgroundStyle.aspectRatio, .portrait4x5)
    }

    func testUnifiedCursorScaleReconcilesLegacyStyleScaleAndCoalescesUndo() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let coordinator = makeCoordinator(
            source: source,
            cursorScale: 1.0,
            cursorStyleScale: 1.5
        )
        defer { coordinator.closeEditor() }

        XCTAssertEqual(coordinator.unifiedCursorScale, 1.5, accuracy: 1e-6)

        coordinator.handleUndoableSliderEditingChanged(true)
        coordinator.setUnifiedCursorScale(1.8)
        coordinator.setUnifiedCursorScale(2.1)
        coordinator.handleUndoableSliderEditingChanged(false)

        XCTAssertEqual(coordinator.project.cursorScale, 2.1, accuracy: 1e-6)
        XCTAssertEqual(coordinator.project.cursorStyle.scale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(coordinator.unifiedCursorScale, 2.1, accuracy: 1e-6)

        coordinator.undo()
        XCTAssertEqual(coordinator.project.cursorScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(coordinator.project.cursorStyle.scale, 1.5, accuracy: 1e-6)
        XCTAssertFalse(coordinator.canUndo)
    }

    func testUnifiedAudioChannelAndLoudnessReconcileLegacyCapsoOverrides() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let coordinator = makeCoordinator(
            source: source,
            audioTracks: [
                AudioTrackMix(id: 0, label: "System Audio", volume: 0.5, isMuted: false),
                AudioTrackMix(id: 1, label: "Microphone", volume: 1.0, isMuted: true),
                AudioTrackMix(id: 2, label: "Audio Track 3", volume: 0.8, isMuted: false),
            ],
            normalizeAudio: true
        )
        defer { coordinator.closeEditor() }

        // Legacy per-track overrides are reflected accurately without mutating on load.
        XCTAssertEqual(coordinator.effectiveAudioChannelVolume(role: .system, trackID: 0), 0.5, accuracy: 1e-6)
        XCTAssertTrue(coordinator.effectiveAudioChannelMuted(role: .microphone, trackID: 1))
        XCTAssertTrue(coordinator.unifiedNormalizeLoudness)

        // Adjusting volume migrates legacy track 0 override cleanly into audioMix.
        coordinator.handleAudioSliderEditingChanged(true)
        coordinator.setUnifiedAudioChannelVolume(role: .system, trackID: 0, volume: 1.4)
        coordinator.handleAudioSliderEditingChanged(false)
        XCTAssertEqual(coordinator.project.audioMix.systemVolume, 1.4, accuracy: 1e-6)
        XCTAssertEqual(coordinator.project.audioTracks[0].volume, 1.0, accuracy: 1e-6)

        // Unmuting migrates legacy track 1 mute cleanly so it is never stuck muted.
        coordinator.toggleUnifiedAudioChannelMute(role: .microphone, trackID: 1)
        XCTAssertFalse(coordinator.project.audioMix.microphoneMuted)
        XCTAssertFalse(coordinator.project.audioTracks[1].isMuted)
        XCTAssertFalse(coordinator.effectiveAudioChannelMuted(role: .microphone, trackID: 1))

        // Toggling Loudness Normalization off clears legacy normalizeAudio too.
        coordinator.setUnifiedNormalizeLoudness(false)
        XCTAssertFalse(coordinator.project.audioMix.normalizeLoudness)
        XCTAssertFalse(coordinator.project.normalizeAudio)
        XCTAssertFalse(coordinator.unifiedNormalizeLoudness)

        // Undo restores legacy normalizeAudio cleanly.
        coordinator.undo()
        XCTAssertTrue(coordinator.project.normalizeAudio)
        XCTAssertTrue(coordinator.unifiedNormalizeLoudness)

        // Verify AudioSettingsSectionView hosts dynamic 3-track layout without issues.
        let view = NSHostingView(rootView: AudioSettingsSectionView(coordinator: coordinator).frame(width: 282))
        XCTAssertGreaterThan(view.fittingSize.height, 0)

        // For 3 untagged audio tracks, muting Track 2 stays scoped to Track 2 and never mutes Track 3.
        let threeTrackCoordinator = makeCoordinator(
            source: source,
            audioTracks: [
                AudioTrackMix(id: 0, label: "Audio Track 1", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Audio Track 2", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 2, label: "Audio Track 3", volume: 1.0, isMuted: false),
            ]
        )
        defer { threeTrackCoordinator.closeEditor() }

        let resolved = RecordingProject.resolveAudioChannels(audioTracks: threeTrackCoordinator.project.audioTracks)
        XCTAssertEqual(resolved.count, 3)
        if case .extraTrack = resolved[1].kind {
            // Expected isolated per-track control for shared fallback role
        } else {
            XCTFail("Expected track 1 to use isolated .extraTrack when sharing fallback .microphone role with track 2")
        }
        threeTrackCoordinator.setAudioTrackMuted(id: 1, isMuted: true)
        XCTAssertFalse(threeTrackCoordinator.project.audioMix.microphoneMuted)
        XCTAssertTrue(threeTrackCoordinator.effectiveIsolatedAudioTrackMuted(id: 1))
        XCTAssertFalse(threeTrackCoordinator.effectiveIsolatedAudioTrackMuted(id: 2))

        // Boosted shared role gain (200%) is preserved on Track 3 when muting or scaling Track 2.
        let boostedCoordinator = makeCoordinator(
            source: source,
            audioTracks: [
                AudioTrackMix(id: 0, label: "Audio Track 1", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 1, label: "Audio Track 2", volume: 1.0, isMuted: false),
                AudioTrackMix(id: 2, label: "Audio Track 3", volume: 1.0, isMuted: false),
            ],
            audioMix: AudioMixSettings(systemVolume: 1.0, systemMuted: false, microphoneVolume: 2.0, microphoneMuted: false)
        )
        defer { boostedCoordinator.closeEditor() }

        boostedCoordinator.setAudioTrackMuted(id: 1, isMuted: true)
        XCTAssertEqual(boostedCoordinator.project.audioMix.microphoneVolume, 2.0, accuracy: 1e-6)
        XCTAssertEqual(boostedCoordinator.effectiveIsolatedAudioTrackVolume(id: 2), 2.0, accuracy: 1e-6)
        XCTAssertFalse(boostedCoordinator.effectiveIsolatedAudioTrackMuted(id: 2))
    }

    func testOpeningLegacyCapsoProjectMigratesCaptionsIntoSubtitleCuesAndPreventsGhostBurn() throws {
        let source = try EditorVideoFixture.make()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-legacy-captions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: source)
        }

        let legacyCues = [
            CaptionCue(startTime: 1.0, endTime: 2.5, text: "Hello legacy"),
            CaptionCue(startTime: 3.0, endTime: 4.5, text: "Second caption"),
        ]
        let size = CGSize(width: 160, height: 120)
        let legacyProject = RecordingProject(
            sourceVideoURL: source,
            videoDuration: 10,
            videoSize: size,
            recordingAreaSize: size,
            captions: legacyCues,
            captionStyle: CaptionStyle(enabled: true, position: .top, size: .large, appearance: .outline),
            ownsSourceFile: false
        )
        let bundleURL = dir.appendingPathComponent("Legacy.capso")
        try CapsoProjectBundle.saveBundle(
            CapsoProjectManifest(outputFormat: "mp4", project: legacyProject),
            to: bundleURL
        )
        let loaded = try CapsoProjectBundle.loadBundle(at: bundleURL)

        let coordinator = EditorCoordinator(
            project: loaded.project,
            outputFormat: .mp4,
            persistenceTarget: .projectBundle(bundleURL)
        )
        defer { coordinator.closeEditor() }

        // Legacy captions migrated into editable subtitleCues and cleared so preview/export never ghost-burns.
        XCTAssertTrue(coordinator.project.captions.isEmpty)
        XCTAssertTrue(coordinator.captionSlice.captions.isEmpty)
        XCTAssertTrue(coordinator.captionSlice.captionTimeline.isEmpty)
        XCTAssertFalse(coordinator.hasVisibleCaptions)
        XCTAssertEqual(coordinator.project.subtitleCues.map(\.primaryText), ["Hello legacy", "Second caption"])
        XCTAssertEqual(coordinator.captionSlice.subtitleCues.map(\.primaryText), ["Hello legacy", "Second caption"])
        XCTAssertEqual(coordinator.project.subtitleStyle.position, .top)
        XCTAssertEqual(coordinator.project.subtitleStyle.fontSize, 48.0, accuracy: 1e-6)
        XCTAssertFalse(coordinator.project.subtitleStyle.backgroundEnabled)

        // Migrated cues are deletable via the unified subtitle API.
        coordinator.removeSubtitleCue(id: legacyCues[0].id)
        XCTAssertEqual(coordinator.project.subtitleCues.map(\.primaryText), ["Second caption"])
    }

    func testPlaybackControlsFitInBothModesAndWhileExporting() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }

        for recording in [true, false] {
            let coordinator = makeCoordinator(source: source, duration: 125.4, recording: recording)
            defer { coordinator.closeEditor() }

            for exporting in [false, true] {
                coordinator.isExporting = exporting
                for format in EditorOutputFormat.allCases {
                    coordinator.outputFormat = format
                    let controller = NSHostingController(rootView: EditorPlaybackControls(coordinator: coordinator))
                    for width in [880, 960, 1080, 1340] {
                        let available = CGFloat(width - 343)
                        let size = controller.sizeThatFits(in: CGSize(width: available, height: 100))
                        XCTAssertLessThanOrEqual(
                            size.width,
                            available + 0.5,
                            "recording=\(recording) exporting=\(exporting) format=\(format) width=\(width)"
                        )
                        XCTAssertLessThanOrEqual(
                            size.height,
                            30,
                            "recording=\(recording) exporting=\(exporting) format=\(format) width=\(width)"
                        )
                    }
                }
            }
            coordinator.isExporting = false
        }
    }
}
