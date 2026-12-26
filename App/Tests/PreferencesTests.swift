// App/Tests/PreferencesTests.swift
import AppKit
import Carbon.HIToolbox
import Foundation
import KeyboardShortcuts
import SharedKit
import SwiftUI
import Synchronization
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class PreferencesTests: XCTestCase {
    private func makeViewModel(_ name: String) throws -> (PreferencesViewModel, AppSettings, String) {
        let suite = "PreferencesTests.\(name).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        return (viewModel, settings, suite)
    }

    func testPreferencesTabConsolidatesToExactSevenTabsWithBackwardCompatibleRouting() {
        XCTAssertEqual(
            PreferencesTab.allCases,
            [.general, .permissions, .screenshots, .recording, .delivery, .ocr, .shortcuts]
        )

        // Legacy static aliases
        XCTAssertEqual(PreferencesTab.quickAccess, .delivery)
        XCTAssertEqual(PreferencesTab.export, .screenshots)

        // Legacy raw values map cleanly without breaking deep links or AppDelegate routing
        XCTAssertEqual(PreferencesTab(rawValue: "quickAccess"), .delivery)
        XCTAssertEqual(PreferencesTab(rawValue: "export"), .screenshots)
        XCTAssertEqual(PreferencesTab(rawValue: "delivery"), .delivery)
        XCTAssertEqual(PreferencesTab(rawValue: "deliveryAndCloud"), .delivery)
        XCTAssertEqual(PreferencesTab(rawValue: "general"), .general)
        XCTAssertEqual(PreferencesTab(rawValue: "permissions"), .permissions)
        XCTAssertEqual(PreferencesTab(rawValue: "screenshots"), .screenshots)
        XCTAssertEqual(PreferencesTab(rawValue: "recording"), .recording)
        XCTAssertEqual(PreferencesTab(rawValue: "ocr"), .ocr)
        XCTAssertEqual(PreferencesTab(rawValue: "shortcuts"), .shortcuts)
        XCTAssertNil(PreferencesTab(rawValue: "unknownTab"))
    }

    func testScreenshotFilenameTokenInsertion() {
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{date}", into: ""),
            "{date}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{time}", into: "Capso {date}"),
            "Capso {date} {time}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{random}", into: "Capso-"),
            "Capso-{random}"
        )
        XCTAssertEqual(
            ScreenshotSettingsView.insertingFilenameToken("{source}", into: "Screenshot"),
            "Screenshot{source}"
        )
    }

    // MARK: - P0-3: Denied permissions map to Open Settings

    func testDeniedCameraMicrophoneOpenSettingsViaPreferencesViewModel() async throws {
        let suite = "PreferencesTests.deniedPermissions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let openedURLs = Mutex<[URL]>([])
        let permissionManager = PermissionManager(
            client: PermissionSystemClient(
                cameraStatus: { .denied },
                microphoneStatus: { .restricted },
                openSettingsURL: { url in openedURLs.withLock { $0.append(url) } }
            )
        )
        let viewModel = PreferencesViewModel(
            settings: AppSettings(defaults: defaults),
            permissionManager: permissionManager,
            networkPolicy: NetworkPolicy(isOffline: false)
        )

        await viewModel.requestPermission(.camera)
        await viewModel.requestPermission(.microphone)

        XCTAssertEqual(viewModel.permissionStatus(for: .camera), .denied)
        XCTAssertEqual(viewModel.permissionStatus(for: .microphone), .restricted)
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .camera, status: .denied), "gearshape")
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .microphone, status: .restricted), "gearshape")
        XCTAssertEqual(PermissionSettingsView.actionIcon(for: .camera, status: .notDetermined), "hand.tap")
        XCTAssertEqual(openedURLs.withLock { $0 }, [
            PermissionKind.camera.settingsURL,
            PermissionKind.microphone.settingsURL,
        ])
    }

    // MARK: - P2-3: Custom capture preset dimension validation

    func testCustomCapturePresetDimensionValidationRejectsZeroAndNegativeValues() {
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "0", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "16", heightText: "0"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "-16", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "16", heightText: "-9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "", heightText: "9"))
        XCTAssertNil(ScreenshotSettingsView.validatedPresetDimensions(widthText: "abc", heightText: "9"))

        let valid = ScreenshotSettingsView.validatedPresetDimensions(widthText: " 16 ", heightText: " 9 ")
        XCTAssertEqual(valid?.width, 16)
        XCTAssertEqual(valid?.height, 9)
    }

    // MARK: - P1-6 + P2-3: Shortcut swap guard & SquareCenterLockKeyRecorder policy

    func testSwapSmartScreenshotGuardRequiresCaptureAreaShortcut() {
        let assigned = KeyboardShortcuts.Shortcut(.four, modifiers: [.command, .shift])
        XCTAssertFalse(ShortcutSettingsView.canSwapSmartScreenshotWithCaptureArea(get: { _ in nil }))
        XCTAssertTrue(
            ShortcutSettingsView.canSwapSmartScreenshotWithCaptureArea(get: { name in
                name == .captureArea ? assigned : nil
            })
        )
    }

    func testCenterLockKeyRecorderPassesThroughCommandShortcutsAndCancelsOnEscape() throws {
        func keyEvent(
            keyCode: UInt16,
            characters: String,
            modifiers: NSEvent.ModifierFlags
        ) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let cmdW = try keyEvent(keyCode: UInt16(kVK_ANSI_W), characters: "w", modifiers: .command)
        let cmdQ = try keyEvent(keyCode: UInt16(kVK_ANSI_Q), characters: "q", modifiers: .command)
        let escape = try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1B}", modifiers: [])
        let space = try keyEvent(keyCode: UInt16(kVK_Space), characters: " ", modifiers: [])
        let letterX = try keyEvent(keyCode: UInt16(kVK_ANSI_X), characters: "x", modifiers: [])

        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: cmdW), .cancelAndPassThrough)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: cmdQ), .cancelAndPassThrough)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: escape), .cancelAndConsume)
        XCTAssertEqual(CenterLockKeyRecorderPolicy.action(for: space), .ignoreAndConsume)
        if case .record(let recorded) = CenterLockKeyRecorderPolicy.action(for: letterX) {
            XCTAssertEqual(recorded.keyCode, UInt16(kVK_ANSI_X))
        } else {
            XCTFail("Expected .record for letter X")
        }
    }

    // MARK: - P1-2.5: OCR / Translation Save API Key gating & Test Connection without Keychain write

    func testTranslationAPIKeySaveGatingAndDraftConnectionTestWithoutKeychainWrite() async throws {
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "", saved: "", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "   ", saved: "", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-same", saved: "sk-same", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-updated", saved: "sk-old", isLoading: false, isOffline: false))
        XCTAssertTrue(TextAndTranslationSettingsView.canSaveAPIKey(draft: "", saved: "sk-old", isLoading: false, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: true, isOffline: false))
        XCTAssertFalse(TextAndTranslationSettingsView.canSaveAPIKey(draft: "sk-new", saved: "", isLoading: false, isOffline: true))

        let (viewModel, _, suite) = try makeViewModel("ocrDraftTest")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let draftConfig = TextAndTranslationSettingsView.testConfiguration(
            draftAPIKey: "  sk-unsaved-draft-key  ",
            endpoint: "https://api.example.com/v1",
            model: "gpt-4o-mini"
        )
        let capturedKey = Mutex<String?>(nil)

        try await viewModel.testTranslationProviderConnection(
            provider: .openAICompatible,
            config: draftConfig,
            targetLanguage: "en",
            translator: { _, _, _, config, _ in
                capturedKey.withLock { $0 = config.apiKey }
                return ProviderTranslationResult(text: "hello", detectedSource: "en")
            }
        )

        XCTAssertEqual(capturedKey.withLock { $0 }, "sk-unsaved-draft-key")
    }

    // MARK: - P0 #8 + #9a/9b: Light-mode Settings glass tokens, adaptive warning color, and bounded errors

    func testPreferencesGlassPaletteAdaptsLightAndDarkModesWithVisibleLightContrast() {
        let light = PreferencesGlassPalette.forScheme(.light)
        let dark = PreferencesGlassPalette.forScheme(.dark)

        XCTAssertNotEqual(light.cardFill, dark.cardFill)
        XCTAssertNotEqual(light.cardStroke, dark.cardStroke)
        XCTAssertNotEqual(light.sidebarSelectedFill, dark.sidebarSelectedFill)
        XCTAssertNotEqual(light.sidebarBackground, dark.sidebarBackground)
        XCTAssertNotEqual(light.divider, dark.divider)

        // Light mode uses visible translucent white card surface + dark slate hairline rgba(41, 45, 58, 0.10).
        XCTAssertEqual(light.cardFill, .white(0.56))
        XCTAssertEqual(light.cardStroke, .slate(0.10))
        XCTAssertEqual(light.cardGlassTint, .white(0.56))
        XCTAssertEqual(light.cardGlassStroke, .slate(0.10))
        XCTAssertEqual(light.divider, .slate(0.10))
        XCTAssertEqual(light.sidebarFill(isSelected: true, isHovered: false), .slate(0.10))
        XCTAssertEqual(light.sidebarFill(isSelected: false, isHovered: true), .slate(0.055))
        XCTAssertEqual(light.sidebarFill(isSelected: false, isHovered: false), .clear)

        // Dark mode preserves subtle white-tinted glass aesthetics.
        XCTAssertEqual(dark.cardFill, .white(0.04))
        XCTAssertEqual(dark.cardStroke, .white(0.08))
        XCTAssertEqual(dark.cardGlassStroke, .white(0.10))
        XCTAssertEqual(dark.sidebarFill(isSelected: true, isHovered: false), .white(0.12))
        XCTAssertEqual(dark.sidebarFill(isSelected: false, isHovered: true), .white(0.08))
    }

    func testRecoveryWarningColorMatchesLightAndDarkContrastTokens() throws {
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))

        var lightRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0, 0, 0)
        lightAppearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor.recoveryWarning.usingColorSpace(.sRGB)!
            lightRGB = (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
        }
        var darkRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0, 0, 0)
        darkAppearance.performAsCurrentDrawingAppearance {
            let resolved = NSColor.recoveryWarning.usingColorSpace(.sRGB)!
            darkRGB = (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
        }

        // #C76600 on light, #FF9400 on dark
        XCTAssertEqual(lightRGB.r, 199.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(lightRGB.g, 102.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(lightRGB.b, 0.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.r, 1.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.g, 148.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(darkRGB.b, 0.0, accuracy: 0.01)
    }

    func testPreferencesBoundedErrorTextCapsLongDiagnosticsEvenInsideOuterScrollView() {
        let shortHost = NSHostingView(
            rootView: PreferencesBoundedErrorText(text: "HTTP 502: Bad Gateway", maxHeight: 88)
                .frame(width: 360)
        )
        shortHost.layoutSubtreeIfNeeded()
        let shortHeight = shortHost.fittingSize.height
        XCTAssertGreaterThan(shortHeight, 0)
        XCTAssertLessThan(shortHeight, 40)

        let hugeBody = "HTTP 504: " + String(repeating: "<html><body>gateway timeout detail line</body></html>\n", count: 30)
        let longHost = NSHostingView(
            rootView: PreferencesBoundedErrorText(text: hugeBody, maxHeight: 88)
                .frame(width: 360)
        )
        longHost.layoutSubtreeIfNeeded()
        let longHeight = longHost.fittingSize.height
        XCTAssertLessThanOrEqual(longHeight, 89)
        XCTAssertGreaterThanOrEqual(longHeight, 72)
    }

    func testPreferencesViewModelBindsRecordingVideoCodecAndRespectsLegacyFallback() throws {
        let suite = "PreferencesTests.recordingVideoCodec.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // Legacy "videoExportCodec" key is respected when "recordingVideoCodec" is absent.
        defaults.set(VideoCodec.hevc.rawValue, forKey: "videoExportCodec")
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        let expectedHEVC: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
        XCTAssertEqual(viewModel.recordingVideoCodec, expectedHEVC)

        // Writing through PreferencesViewModel updates AppSettings.recordingVideoCodec directly.
        viewModel.recordingVideoCodec = .h264
        XCTAssertEqual(settings.recordingVideoCodec, .h264)
        XCTAssertEqual(defaults.string(forKey: "recordingVideoCodec"), VideoCodec.h264.rawValue)

        viewModel.recordingVideoCodec = .hevc
        XCTAssertEqual(settings.recordingVideoCodec, expectedHEVC)
        XCTAssertEqual(defaults.string(forKey: "recordingVideoCodec"), expectedHEVC.rawValue)

        // External change to AppSettings (e.g. from RecordingToolbar) reflects through the ViewModel.
        settings.recordingVideoCodec = .h264
        XCTAssertEqual(viewModel.recordingVideoCodec, .h264)
    }
}
