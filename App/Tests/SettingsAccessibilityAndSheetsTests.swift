import AnnotationKit
import AppKit
import SharedKit
import SwiftUI
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class SettingsAccessibilityAndSheetsTests: XCTestCase {
    private func makeViewModel(_ name: String) throws -> (PreferencesViewModel, AppSettings, UserDefaults, String) {
        let suite = "SettingsAccessibilityAndSheetsTests.\(name).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        let viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: PermissionManager(),
            networkPolicy: NetworkPolicy(isOffline: false)
        )
        return (viewModel, settings, defaults, suite)
    }

    private func hostView<V: View>(_ view: V, size: NSSize = NSSize(width: 540, height: 2200)) -> NSHostingView<V> {
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return hostingView
    }

    private func collectSwitches(in root: NSView) -> [NSSwitch] {
        var result: [NSSwitch] = []
        if let sw = root as? NSSwitch {
            result.append(sw)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectSwitches(in: subview))
        }
        return result
    }

    private var preferencesSourcesDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // App/Tests
            .deletingLastPathComponent() // App
            .appendingPathComponent("Sources/Preferences", isDirectory: true)
    }

    // MARK: - 1. Flexible minHeight 480-Safe Sheets

    func testSheetLayoutConstantsFitWithinMinHeight480SettingsWindow() {
        XCTAssertEqual(PreferencesSheetLayout.width, 520)
        XCTAssertEqual(PreferencesSheetLayout.minHeight, 360)
        XCTAssertEqual(PreferencesSheetLayout.maxHeight, 456)
        XCTAssertEqual(PreferencesSheetLayout.scrollMinHeight, 240)
        XCTAssertEqual(PreferencesSheetLayout.scrollMaxHeight, 360)
        XCTAssertLessThan(PreferencesSheetLayout.maxHeight, 480)
    }

    func testMenuBarItemsSheetFitsWithin456HeightAndRunsInitialMigration() throws {
        let suite = "SettingsAccessibilityAndSheetsTests.menuBarSheet.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let sheet = MenuBarItemsSheetView(isPresented: .constant(true), defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: AppSettings.menuBarOptionalItemsMigratedV1Key))
        XCTAssertEqual(
            MenuBarGroup.allInOne.layout.hidden(from: defaults.string(forKey: MenuBarGroup.allInOne.hiddenKey) ?? ""),
            [.captureText, .scrollingCapture, .selfTimer]
        )

        let hostingView = NSHostingView(rootView: sheet)
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        XCTAssertEqual(fitting.width, 520, accuracy: 1)
        XCTAssertGreaterThanOrEqual(fitting.height, 360)
        XCTAssertLessThanOrEqual(fitting.height, 456)
    }

    func testAnnotateToolbarSheetFitsWithin456HeightAndResetsDefaultsCleanly() throws {
        let suite = "SettingsAccessibilityAndSheetsTests.annotateSheet.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        XCTAssertFalse(AnnotateToolbarSheetView.canReset(orderRaw: "", hiddenRaw: ""))
        XCTAssertTrue(AnnotateToolbarSheetView.canReset(orderRaw: "text,arrow", hiddenRaw: ""))
        XCTAssertTrue(AnnotateToolbarSheetView.canReset(orderRaw: "", hiddenRaw: "loupe"))

        defaults.set("text,arrow", forKey: AppSettings.annotationToolOrderKey)
        defaults.set("loupe", forKey: AppSettings.annotationHiddenToolsKey)

        let sheet = AnnotateToolbarSheetView(isPresented: .constant(true), defaults: defaults)
        let hostingView = NSHostingView(rootView: sheet)
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        XCTAssertEqual(fitting.width, 520, accuracy: 1)
        XCTAssertGreaterThanOrEqual(fitting.height, 360)
        XCTAssertLessThanOrEqual(fitting.height, 456)

        AnnotateToolbarSheetView.resetDefaults(in: defaults)
        XCTAssertNil(defaults.string(forKey: AppSettings.annotationToolOrderKey))
        XCTAssertNil(defaults.string(forKey: AppSettings.annotationHiddenToolsKey))

        let source = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Components/AnnotateToolbarSheetView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("Reset to Defaults"))
        XCTAssertTrue(source.contains(".alert("))
        XCTAssertFalse(source.contains(".frame(height: 400)"))
    }

    // MARK: - 2. VoiceOver Accessibility Labels Across All 42 Preferences Toggles

    func testSettingToggleRowRendersCompactSwitchAndBindsState() throws {
        var value = false
        let binding = Binding(get: { value }, set: { value = $0 })
        let hostingView = hostView(
            SettingToggleRow(label: "Show Cursor", sublabel: "Include pointer", isOn: binding),
            size: NSSize(width: 440, height: 60)
        )

        let switches = collectSwitches(in: hostingView)
        XCTAssertEqual(switches.count, 1)
        let sw = try XCTUnwrap(switches.first)
        let baselineHost = hostView(
            Toggle("", isOn: .constant(false))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden(),
            size: NSSize(width: 200, height: 60)
        )
        let baselineSwitch = try XCTUnwrap(collectSwitches(in: baselineHost).first)
        XCTAssertEqual(
            sw.frame.width,
            baselineSwitch.frame.width,
            accuracy: 1.0,
            "labelsHidden switch width must match bare switch without rendering duplicate label text"
        )
        XCTAssertEqual(sw.state, .off)
        sw.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(value)
    }

    func testAllPreferencesSettingsViewsRenderSwitchesAndHaveZeroUnlabeledToggles() throws {
        let (viewModel, _, defaults, suite) = try makeViewModel("voiceOverToggles")
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        viewModel.capturePresetsEnabled = true

        let hostedChecks: [(String, Int, () -> Int)] = [
            ("GeneralSettingsView", 6, { self.collectSwitches(in: self.hostView(GeneralSettingsView(viewModel: viewModel, updateManager: nil))).count }),
            ("ScreenshotSettingsView", 15, { self.collectSwitches(in: self.hostView(ScreenshotSettingsView(viewModel: viewModel))).count }),
            ("RecordingSettingsView", 9, { self.collectSwitches(in: self.hostView(RecordingSettingsView(viewModel: viewModel))).count }),
            ("DeliverySettingsView", 5, { self.collectSwitches(in: self.hostView(DeliverySettingsView(viewModel: viewModel))).count }),
            ("TextAndTranslationSettingsView", 4, { self.collectSwitches(in: self.hostView(TextAndTranslationSettingsView(viewModel: viewModel))).count }),
            ("MenuBarItemsSheetView", 5, { self.collectSwitches(in: self.hostView(MenuBarItemsSheetView(isPresented: .constant(true), defaults: defaults), size: NSSize(width: 520, height: 456))).count }),
            ("AnnotateToolbarSheetView", 5, { self.collectSwitches(in: self.hostView(AnnotateToolbarSheetView(isPresented: .constant(true), defaults: defaults), size: NSSize(width: 520, height: 456))).count }),
        ]

        for (name, minExpected, countSwitches) in hostedChecks {
            let count = countSwitches()
            XCTAssertGreaterThanOrEqual(
                count,
                minExpected,
                "\(name) rendered fewer switches than expected (\(count) < \(minExpected))"
            )
        }

        // Structural invariant across ALL Preferences Swift files:
        // No raw `Toggle("", isOn:)` remains outside SettingToggleRow / ReorderableVisibilityList,
        // and both helpers + LaunchAtLogin.Toggle bind `.accessibilityLabel(...)`.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: preferencesSourcesDirectory,
            includingPropertiesForKeys: nil
        ))
        var rawEmptyToggles: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            if contents.contains("Toggle(\"\",") {
                rawEmptyToggles.append(fileURL.lastPathComponent)
            }
        }
        XCTAssertTrue(
            rawEmptyToggles.isEmpty,
            "Found raw unlabeled Toggle(\"\", ...) in Preferences files: \(rawEmptyToggles)"
        )

        let settingRowSource = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Components/SettingRow.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(settingRowSource.contains("struct SettingToggleRow"))
        XCTAssertTrue(settingRowSource.contains(".accessibilityLabel("))

        let reorderableSource = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Components/ReorderableVisibilityList.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(reorderableSource.contains(".accessibilityLabel("))

        let generalSource = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Tabs/GeneralSettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(generalSource.contains(".accessibilityLabel(Text(\"Launch at Login\"))"))
    }

    // MARK: - 3. Permissions Canonical Order & Localization-Safe Badge Width

    func testPermissionsCanonicalOrderAndNonTruncatingStatusBadgeWidth() throws {
        XCTAssertEqual(
            PermissionSettingsView.canonicalOrder,
            [.screenRecording, .accessibility, .microphone, .camera, .inputMonitoring]
        )

        // Long localized status text must expand past the retired hardcoded 96 pt width.
        let longBadge = PermissionSettingsView.statusBadgeView(
            isGranted: false,
            label: LocalizedStringKey("Autorisation requise dans Réglages")
        )
        let hostingView = NSHostingView(rootView: longBadge)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(
            hostingView.fittingSize.width,
            120,
            "Status badge must size naturally to localized text instead of clamping to 96 pt"
        )

        let source = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Tabs/PermissionSettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains("width: 96"))
        XCTAssertTrue(source.contains(".fixedSize(horizontal: true, vertical: false)"))
    }

    func testPermissionCardsFitTheNarrowestNativeDetailPane() throws {
        final class Measurement {
            var rowText = [Bool]()
            func record(_ items: Text.LayoutKey.Value) -> Color {
                rowText = items.map { $0.layout.isTruncated }
                return .clear
            }
        }
        let (viewModel, _, defaults, suite) = try makeViewModel("permissionLayout")
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = PermissionSettingsView(viewModel: viewModel)
        // 680 pt window minus the system sidebar and two 28 pt insets.
        for language in InterfaceLanguage.options.map(\.code) {
            let reading = Measurement()
            let card = page.permissionRows
                .frame(width: 436)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.locale, Locale(identifier: language))
                .overlayPreferenceValue(Text.LayoutKey.self) { reading.record($0) }
            let host = NSHostingView(rootView: card)
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(reading.rowText.count, 4 * PermissionSettingsView.canonicalOrder.count, language)
            XCTAssertFalse(reading.rowText.contains(true), language)
            XCTAssertEqual(host.fittingSize.width, 436, accuracy: 1, language)
        }
    }

    func testPermissionCardStrokeDoesNotInterceptTheMiddleButton() async throws {
        let suite = "SettingsAccessibilityAndSheetsTests.permissionHit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let opened = Mutex<[URL]>([])
        let manager = PermissionManager(client: PermissionSystemClient(
            preflightScreenRecording: { true }, screenRecordingStatus: { true },
            accessibilityStatus: { true }, inputMonitoringStatus: { true },
            cameraStatus: { .authorized }, requestCamera: { XCTFail("Unexpected request"); return false },
            microphoneStatus: { .authorized }, requestMicrophone: { XCTFail("Unexpected request"); return false },
            openSettingsURL: { url in opened.withLock { $0.append(url) } }
        ))
        manager.preflightPermissions()
        let model = PreferencesViewModel(settings: AppSettings(defaults: defaults), permissionManager: manager)
        // In Simplified Chinese all five rows are the same height at the minimum width.
        let card = PermissionSettingsView(viewModel: model).permissionRows
            .frame(width: 436)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        window.layoutIfNeeded()
        let point = host.convert(CGPoint(x: host.bounds.maxX - 48, y: host.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
        }
        for _ in 0..<100 where opened.withLock({ $0.isEmpty }) { await Task.yield() }
        XCTAssertEqual(opened.withLock { $0 }, [PermissionKind.microphone.settingsURL])
    }

    // MARK: - 4. Screenshots Preset Helper Copy & Preferences Toast Surface

    func testScreenshotPresetsHelperCopyReplacesObsoleteShortcutsAndPreferencesToastsStayAdaptive() throws {
        let screenshotSource = try String(
            contentsOf: preferencesSourcesDirectory.appendingPathComponent("Tabs/ScreenshotSettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(screenshotSource.contains("Press **R**"))
        XCTAssertFalse(screenshotSource.contains("Shift + R"))
        XCTAssertTrue(screenshotSource.contains("Click the **Preset** chip beside the selection dimensions to switch presets during capture"))

        // Verify any ToastPresenter.shared.show(...) in our owned Preferences files passes `surface: .adaptive`.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: preferencesSourcesDirectory,
            includingPropertiesForKeys: nil
        ))
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            if contents.contains("ToastPresenter.shared.show(") {
                XCTAssertTrue(
                    contents.contains("surface: .adaptive"),
                    "\(fileURL.lastPathComponent) must pass surface: .adaptive on ToastPresenter.shared.show(...)"
                )
            }
        }
    }
}
