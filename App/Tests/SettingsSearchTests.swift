import AppKit
import SharedKit
import SwiftUI
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class SettingsSearchTests: XCTestCase {
    private func model(offline: Bool = false, managed: Bool = false) throws -> PreferencesViewModel {
        let suite = "SettingsSearchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return PreferencesViewModel(
            settings: AppSettings(defaults: defaults),
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: offline, isManaged: managed)
        )
    }

    func testLongCaptureAliasesTargetTheAdvancedRecorderInEveryLanguage() throws {
        let viewModel = try model()
        let aliases = [
            "滚动", "滚动截图", "长截图", "长截屏", "长图", "長截圖", "長截屏", "長圖",
            "gundong", "long screenshot", "full page", "capture scrolling", " sCrÓll\nCUSTOMIZABLE ", "ＳＣＲＯＬＬ",
        ]
        for code in InterfaceLanguage.options.map(\.code) {
            let bundle = try XCTUnwrap(Bundle.main.url(forResource: code, withExtension: "lproj").flatMap(Bundle.init(url:)))
            func localized(_ key: String) -> String { bundle.localizedString(forKey: key, value: nil, table: nil) }
            let localizedName = localized("Scrolling Capture")
            for query in aliases + [localizedName, localized("Shortcuts") + " SCROLL"] {
                let results = SettingsSearch.matches(query, viewModel: viewModel, updateManager: nil, localize: localized)
                XCTAssertEqual(results.first?.id, .shortcut("captureScrolling"), "\(code) \(query)")
                XCTAssertEqual(results.first?.tab, .shortcuts)
                XCTAssertEqual(results.first?.group, "Advanced Shortcuts")
            }
            let subtitles = SettingsSearch.matches(
                localized("Subtitle Capture"), viewModel: viewModel, updateManager: nil, localize: localized
            )
            XCTAssertEqual(subtitles.first?.id, .shortcut("captureSubtitles"), code)
            let language = SettingsSearch.matches(
                localized("Interface Language"), viewModel: viewModel, updateManager: nil, localize: localized
            )
            XCTAssertEqual(language.first?.id, .item(.interfaceLanguage), code)
        }
    }

    func testQueriesMatchLabelsBeforeDescriptionsAndCombineOriginalAndLocalizedTerms() throws {
        let viewModel = try model()
        func results(_ query: String) -> [SettingsSearch.Entry] {
            SettingsSearch.matches(query, viewModel: viewModel, updateManager: nil) {
                ["Launch at Login": "登录时启动", "Selection Snapping": "选择吸附", "Shortcuts": "快捷键"][$0] ?? $0
            }
        }
        XCTAssertEqual(results("  登录  general  log in ").first?.id, .item(.launchAtLogin))
        XCTAssertEqual(results("吸附   option").first?.id, .item(.selectionSnapping))
        XCTAssertEqual(results("快捷键\tSCROLL").first?.id, .shortcut("captureScrolling"))
        XCTAssertEqual(results("capture   area").first?.id, .shortcut("captureArea"))
        XCTAssertEqual(results("preview   delivery").first?.tab, .delivery)
        let captures = results("capture").map(\.label)
        XCTAssertLessThan(try XCTUnwrap(captures.firstIndex(of: "Capture Area")),
                          try XCTUnwrap(captures.firstIndex(of: "Scrolling Capture")))
        XCTAssertLessThan(try XCTUnwrap(captures.firstIndex(of: "Scrolling Capture")),
                          try XCTUnwrap(captures.firstIndex(of: "Show Preview")))
        for query in ["", " \n\t", "no-such-setting-123", "scroll microphone", "Cloud Share", "upload bucket",
                      "proxy", "save to history", "screenshot history", "open editor after recording", "MacWard"] {
            XCTAssertTrue(results(query).isEmpty, query)
        }
    }

    func testEveryResultHasAUniqueTargetIncludingMatchingPresetsAndRepeatedLabels() throws {
        let viewModel = try model()
        viewModel.capturePresetsEnabled = true
        let duplicate = CapturePreset.aspectRatio(width: 16, height: 9, name: "User 100%")
        viewModel.customCapturePresets = [duplicate, duplicate]
        let entries = SettingsSearch.entries(viewModel: viewModel, updateManager: nil)
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(Set(entries.map(\.tab)), Set(PreferencesTab.allCases))
        XCTAssertEqual(Set(entries.filter { $0.label == "Show Cursor" }.map(\.tab)), [.screenshots, .recording])
        let custom = SettingsSearch.matches("User 100%", viewModel: viewModel, updateManager: nil)
        XCTAssertEqual(custom.count, 2)
        XCTAssertEqual(Set(custom.map(\.id)).count, 2)
        XCTAssertTrue(custom.allSatisfy(\.verbatim))
        XCTAssertEqual(entries.compactMap { entry -> PermissionKind? in
            if case .permission(let kind) = entry.id { return kind }
            return nil
        }, PermissionSettingsView.canonicalOrder)
        XCTAssertEqual(entries.filter { if case .shortcut = $0.id { true } else { false } }.count, 21)
        XCTAssertTrue(entries.contains { $0.id == .item(.quickScreenshot) })
        XCTAssertTrue(entries.contains { $0.id == .item(.showMenuBarIcon) })
        XCTAssertTrue(entries.contains { $0.id == .item(.selectionSnapping) })
    }

    func testRepeatedQueryTracksLanguagePresetContentAndConditionalRows() throws {
        let vm = try model()
        let cache = SettingsSearch.MatchCache()
        func results(_ query: String, locale: String = "en") -> [SettingsSearch.Target] {
            SettingsSearch.matches(query, viewModel: vm, updateManager: nil, cache: cache,
                                   locale: Locale(identifier: locale)) { key in
                key == "Launch at Login" && locale == "zh-Hans" ? "登录时启动" : key
            }.map(\.id)
        }
        XCTAssertTrue(results("登录时启动").isEmpty)
        XCTAssertEqual(results("登录时启动", locale: "zh-Hans"), [.item(.launchAtLogin)])
        XCTAssertTrue(results("登录时启动").isEmpty)

        let preset = CapturePreset.fixedSize(width: 800, height: 600, name: "Demo 100%")
        vm.capturePresetsEnabled = true
        vm.customCapturePresets = [preset]
        XCTAssertEqual(results("Demo 100%"), [.customPreset(0, preset)])
        vm.customCapturePresets = [.fixedSize(width: 800, height: 600, name: "Renamed")]
        XCTAssertTrue(results("Demo 100%").isEmpty)
        vm.customCapturePresets.append(preset)
        XCTAssertEqual(results("Demo 100%"), [.customPreset(1, preset)])
        vm.capturePresetsEnabled = false
        XCTAssertTrue(results("Demo 100%").isEmpty)

        for enabled in [false, true, false] {
            vm.screenshotTimestampEnabled = enabled
            XCTAssertEqual(results("Timestamp Position").contains(.item(.screenshotTimestampPosition)), enabled)
        }
    }

    func testConditionalRowsFollowTheActualSettingsState() throws {
        let vm = try model()
        func has(_ item: SettingsItem) -> Bool {
            SettingsSearch.entries(viewModel: vm, updateManager: nil).contains { $0.id == .item(item) }
        }
        vm.screenshotClipboardContent = .image
        XCTAssertTrue(has(.screenshotClipboardFormat))
        vm.screenshotClipboardContent = .filePath
        XCTAssertFalse(has(.screenshotClipboardFormat))
        vm.screenshotOutputFormat = .png
        XCTAssertFalse(has(.screenshotOutputQualityPercent))
        vm.screenshotOutputFormat = .jpeg
        XCTAssertTrue(has(.screenshotOutputQualityPercent))
        for enabled in [true, false] {
            vm.screenshotTimestampEnabled = enabled
            vm.capturePresetsEnabled = enabled
            vm.quickAccessAutoClose = enabled
            vm.showMenuBarIcon = enabled
            for item in [SettingsItem.screenshotTimestampPosition, .screenshotTimestampFormat,
                         .screenshotTimestampColorHex, .screenshotTimestampFontSize, .addCapturePreset,
                         .quickAccessAutoCloseInterval, .menuBarItems, .menuBarLeftClickAction, .menuBarRightClickAction] {
                XCTAssertEqual(has(item), enabled, "\(item)")
            }
            XCTAssertTrue(has(.capturePresetsEnabled))
            XCTAssertTrue(has(.quickAccessAutoClose))
            XCTAssertTrue(has(.showMenuBarIcon))
        }
    }

    func testConditionalActionsAndPickerValuesRevealOnlyAvailableControls() throws {
        let vm = try model()
        func target(_ query: String) -> SettingsSearch.Target? {
            SettingsSearch.matches(query, viewModel: vm, updateManager: nil).first?.id
        }
        vm.offlineMode = false
        XCTAssertNil(target("Relaunch"))
        vm.offlineMode = true
        XCTAssertEqual(target("Relaunch"), .item(.offlineRelaunch))
        vm.offlineMode = false
        XCTAssertNil(target("Relaunch"))
        vm.screenshotTimestampEnabled = false
        XCTAssertNil(target("ISO 8601"))
        vm.screenshotTimestampEnabled = true
        XCTAssertEqual(target("ISO 8601"), .item(.screenshotTimestampFormat))
        XCTAssertEqual(target("timestamp top right"), .item(.screenshotTimestampPosition))
        XCTAssertEqual(target("Save Directly"), .item(.recordingCompletion))
        vm.showMenuBarIcon = true
        XCTAssertEqual(target("left click preferences"), .item(.menuBarLeftClickAction))
        vm.showMenuBarIcon = false
        XCTAssertNil(target("left click preferences"))
    }

    func testTranslationAvailabilityDoesNotExposeInactiveFieldsOrConnectionData() throws {
        let vm = try model()
        for provider in TranslationProviderKind.allCases {
            vm.translationProvider = provider
            vm.translationProviderEndpoint = "https://synthetic.invalid/private-field-marker"
            vm.translationProviderModel = "private-field-marker"
            let ids = Set(SettingsSearch.entries(viewModel: vm, updateManager: nil).map(\.id))
            XCTAssertEqual(ids.contains(.item(.translationAPIKey)), provider.requiresAPIKey)
            XCTAssertEqual(ids.contains(.item(.testProviderConnection)), provider.requiresAPIKey)
            XCTAssertEqual(ids.contains(.item(.translationProviderModel)), provider.requiresAPIKey && provider.supportsModel)
            XCTAssertEqual(ids.contains(.item(.translationProviderEndpoint)), provider.requiresAPIKey && provider.supportsEndpoint)
            XCTAssertTrue(SettingsSearch.matches("private-field-marker", viewModel: vm, updateManager: nil).isEmpty)
        }
        let offline = try model(offline: true, managed: true)
        offline.translationProvider = .custom
        let entries = SettingsSearch.entries(viewModel: offline, updateManager: nil)
        let ids = Set(entries.map(\.id))
        XCTAssertTrue(ids.contains(.item(.translationTargetLanguage)))
        XCTAssertTrue(ids.contains(.item(.ocrKeepLineBreaks)))
        for item in [SettingsItem.offlineMode, .translationProvider, .translationAPIKey, .testProviderConnection,
                     .translationProviderModel, .translationProviderEndpoint] {
            XCTAssertFalse(ids.contains(.item(item)))
        }
    }

    func testPermissionResultsFollowKnownStatusesBeforeVisitingThePage() throws {
        let suite = "SettingsSearchTests.permissions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = Mutex<PermissionAuthorizationStatus>(.authorized)
        let manager = PermissionManager(client: PermissionSystemClient(
            cameraStatus: { camera.withLock { $0 } },
            requestCamera: { XCTFail("Search requested camera access"); return false },
            microphoneStatus: { .notDetermined },
            requestMicrophone: { XCTFail("Search requested microphone access"); return false },
            openSettingsURL: { _ in XCTFail("Search opened System Settings") }
        ))
        let vm = PreferencesViewModel(settings: AppSettings(defaults: defaults), permissionManager: manager)
        func has(_ query: String, _ kind: PermissionKind) -> Bool {
            SettingsSearch.matches(query, viewModel: vm, updateManager: nil).contains { $0.id == .permission(kind) }
        }
        XCTAssertTrue(has("Screen Recording", .screenRecording))
        XCTAssertFalse(has("Screen Recording Needs Access", .screenRecording))
        XCTAssertFalse(has("Camera Request", .camera))
        manager.checkCameraPermission()
        manager.checkMicrophonePermission()
        XCTAssertTrue(has("Camera Allowed", .camera))
        XCTAssertTrue(has("Camera Open Settings", .camera))
        XCTAssertTrue(has("Microphone Request", .microphone))
        for status in [PermissionAuthorizationStatus.denied, .restricted, .notDetermined, .authorized] {
            camera.withLock { $0 = status }
            manager.checkCameraPermission()
            XCTAssertEqual(vm.permissionStatus(for: .camera), status)
            XCTAssertEqual(has("Camera Request", .camera), status == .notDetermined)
            XCTAssertEqual(has("Camera Allowed", .camera), status == .authorized)
            XCTAssertEqual(has("Camera Open Settings", .camera), status != .notDetermined)
        }
    }

    func testSearchReadsTheLegacyConnectionSummaryWithoutMigratingOrLeakingFields() throws {
        let suite = "SettingsSearchTests.connection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(TranslationProviderKind.openAICompatible.rawValue, forKey: "translationProvider")
        defaults.set("https://private-host.invalid/private-path", forKey: "translationProviderEndpoint")
        defaults.set("private-model", forKey: "translationProviderModel")
        let vm = PreferencesViewModel(
            settings: AppSettings(defaults: defaults), permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        let before = try XCTUnwrap(defaults.persistentDomain(forName: suite)) as NSDictionary
        XCTAssertEqual(SettingsSearch.matches("scroll", viewModel: vm, updateManager: nil).first?.id,
                       .shortcut("captureScrolling"))
        for query in ["private-host", "private-path", "private-model"] {
            XCTAssertTrue(SettingsSearch.matches(query, viewModel: vm, updateManager: nil).isEmpty)
        }
        let results = SettingsSearch.matches("Configured endpoint · Streaming", viewModel: vm, updateManager: nil)
        XCTAssertEqual(results.first?.id, .item(.translationProvider))
        XCTAssertEqual(try XCTUnwrap(defaults.persistentDomain(forName: suite)) as NSDictionary, before)
        XCTAssertEqual(vm.translationProviderEndpoint, "https://private-host.invalid/private-path")
        XCTAssertEqual(vm.translationProviderModel, "private-model")
        XCTAssertTrue(defaults.bool(forKey: "translationProviderSettingsMigrated"))
        vm.translationProviderEndpoint = ""
        XCTAssertEqual(vm.translationConnectionSummary, "Cloud API · Streaming")
    }

    func testTranslationProviderMatchesSourceAndLocalizedPickerOptions() throws {
        let vm = try model()
        for code in InterfaceLanguage.options.map(\.code) {
            let bundle = try XCTUnwrap(Bundle.main.url(forResource: code, withExtension: "lproj").flatMap(Bundle.init(url:)))
            func localized(_ key: String) -> String { bundle.localizedString(forKey: key, value: nil, table: nil) }
            for key in ["Apple Translation", "Custom Endpoint"] {
                for query in [key, localized(key)] {
                    let matches = SettingsSearch.matches(query, viewModel: vm, updateManager: nil, localize: localized)
                    XCTAssertTrue(matches.contains { $0.id == .item(.translationProvider) }, "\(code) \(query)")
                }
            }
        }
    }

    func testVideoCodecKeywordsMatchThePicker() throws {
        let vm = try model()
        for (name, codec) in [("H.264", VideoCodec.h264), ("H.265", .hevc)] {
            let results = SettingsSearch.matches(name, viewModel: vm, updateManager: nil)
            XCTAssertEqual(results.contains { $0.id == .item(.recordingVideoCodec) },
                           VideoCodec.availableCases.contains(codec), name)
        }
    }

    func testUpdateRowsRequireAnEnabledUpdaterAndEffectiveOnlinePolicy() throws {
        let online = try model()
        let offline = try model(offline: true)
        let updater = FakeSoftwareUpdater()
        let manager = UpdateManager(updater: updater, isOffline: false)
        func updateIDs(_ model: PreferencesViewModel, _ manager: UpdateManager?) -> Set<SettingsSearch.Target> {
            Set(SettingsSearch.entries(viewModel: model, updateManager: manager).filter { $0.group == "Updates" }.map(\.id))
        }
        XCTAssertTrue(updateIDs(online, nil).isEmpty)
        XCTAssertTrue(updateIDs(offline, manager).isEmpty)
        XCTAssertTrue(updateIDs(online, UpdateManager(updater: updater, isOffline: true)).isEmpty)
        XCTAssertEqual(updateIDs(online, manager).count, 4)
        manager.automaticallyChecksForUpdates = false
        XCTAssertEqual(updateIDs(online, manager), [.item(.checkAutomatically), .item(.checkForUpdates)])
        updater.canCheckForUpdates = false
        let unavailable = UpdateManager(updater: updater, isOffline: false)
        XCTAssertEqual(updateIDs(online, unavailable), [.item(.checkAutomatically)])
        XCTAssertEqual(updater.checkForUpdateInformationCount, 0)
        XCTAssertEqual(updater.checkForUpdatesCount, 0)
    }
}
