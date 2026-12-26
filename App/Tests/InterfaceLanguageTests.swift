import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class InterfaceLanguageTests: XCTestCase {
    private let domain = "InterfaceLanguageTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: domain)!

    private func makeLanguage(_ global: [String], launch: String = "en") -> InterfaceLanguage {
        addTeardownBlock { [domain] in
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        return InterfaceLanguage(
            defaults: defaults, domain: domain, globalLanguages: { global }, launchLanguage: launch
        )
    }

    private var stored: [String]? {
        defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String]
    }

    func testGlobalLanguagesDoNotImplyAnAppOverride() {
        let language = makeLanguage(["fr-CA", "en-US"], launch: "fr")
        XCTAssertNil(stored)
        XCTAssertNil(language.selection)
        XCTAssertFalse(language.requiresRelaunch)
    }

    func testSelectionPreservesGlobalOrderAndVariantsWithoutDuplicates() {
        let language = makeLanguage(["en-US", "fr-CA", "nl-NL", "en-US", "fr-CA"])
        language.select("fr")
        XCTAssertEqual(stored, ["fr-CA", "en-US", "nl-NL"])
        XCTAssertEqual(language.selection, "fr")
        language.select("ja")
        XCTAssertEqual(stored, ["ja", "en-US", "fr-CA", "nl-NL"])
    }

    func testChineseScriptsStayDistinct() {
        let language = makeLanguage(["zh-Hant-TW", "en-US", "zh-Hans-US"])
        language.select("zh-Hans")
        XCTAssertEqual(stored, ["zh-Hans-US", "zh-Hant-TW", "en-US"])
        XCTAssertEqual(language.selection, "zh-Hans")
        language.select("zh-Hant")
        XCTAssertEqual(stored, ["zh-Hant-TW", "en-US", "zh-Hans-US"])
        XCTAssertEqual(language.selection, "zh-Hant")
    }

    func testEuropeanPortugueseDoesNotReplaceBrazilianPortuguese() {
        let language = makeLanguage(["pt-PT", "en-US"])
        language.select("pt-BR")
        XCTAssertEqual(stored, ["pt-BR", "pt-PT", "en-US"])
    }

    func testRefreshReadsExternalOverrideAndSystemDefaultRemovesIt() {
        let language = makeLanguage(["en-US"])
        defaults.set(["fr-CA"], forKey: "AppleLanguages")
        language.refresh()
        XCTAssertEqual(language.selection, "fr")
        XCTAssertTrue(language.requiresRelaunch)
        language.select(nil)
        XCTAssertNil(defaults.persistentDomain(forName: domain)?["AppleLanguages"])
        XCTAssertNil(language.selection)
        XCTAssertFalse(language.requiresRelaunch)
    }

    func testRelaunchComparesResolvedLanguageWithLaunchLanguage() {
        let language = makeLanguage(["nl-NL", "fr-CA"])
        XCTAssertTrue(language.requiresRelaunch)
        language.select("en")
        XCTAssertFalse(language.requiresRelaunch)
        language.select("fr")
        XCTAssertTrue(language.requiresRelaunch)
        language.select("en")
        XCTAssertFalse(language.requiresRelaunch)
        language.select(nil)
        XCTAssertTrue(language.requiresRelaunch)
    }

    func testRegionalLaunchAndExternalChangesCompareTheBundledLanguage() {
        let language = makeLanguage(["nl-NL", "fr-CA", "en-US"], launch: "fr-CA")
        XCTAssertFalse(language.requiresRelaunch)
        defaults.set(["fr-FR"], forKey: "AppleLanguages")
        language.refresh()
        XCTAssertEqual(language.selection, "fr")
        XCTAssertFalse(language.requiresRelaunch)
        defaults.set(["zh-HK"], forKey: "AppleLanguages")
        language.refresh()
        XCTAssertEqual(language.selection, "zh-Hant")
        XCTAssertTrue(language.requiresRelaunch)
        language.select(nil)
        XCTAssertNil(language.selection)
        XCTAssertFalse(language.requiresRelaunch)
    }

    func testSelectionOnlyChangesTheApplicationsLanguageList() throws {
        let language = makeLanguage(["zh-CN", "zh-HK", "en-US"])
        let settings = AppSettings(defaults: defaults)
        settings.translationTargetLanguage = "it"
        settings.ocrKeepLineBreaks = false
        settings.ocrDetectLinks = false
        let before = try XCTUnwrap(defaults.persistentDomain(forName: domain))
        language.select("zh-Hant")
        XCTAssertEqual(stored, ["zh-HK", "zh-CN", "en-US"])
        XCTAssertEqual(settings.translationTargetLanguage, "it")
        XCTAssertFalse(settings.ocrKeepLineBreaks)
        XCTAssertFalse(settings.ocrDetectLinks)
        language.select(nil)
        XCTAssertTrue(NSDictionary(dictionary: before).isEqual(to: try XCTUnwrap(defaults.persistentDomain(forName: domain))))
    }

    func testGeneralOffersSystemDefaultAndAllShippedInterfaceLanguages() throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = PreferencesViewModel(settings: AppSettings(defaults: defaults), permissionManager: PermissionManager())
        let host = NSHostingView(rootView: GeneralSettingsView(viewModel: model, updateManager: nil))
        host.frame = NSRect(x: 0, y: 0, width: 443, height: 2_000)
        host.layoutSubtreeIfNeeded()
        func menus(in view: NSView) -> [NSPopUpButton] {
            if let button = view as? NSPopUpButton { return [button] }
            return view.subviews.flatMap { menus(in: $0) }
        }
        let languages = try XCTUnwrap(menus(in: host).first { $0.numberOfItems == 13 })
        XCTAssertEqual(languages.itemTitles.first, String(localized: "System Default"))
        XCTAssertEqual(languages.itemTitles.last, "繁體中文")
    }

    func testInterfaceLanguageTranslations() throws {
        let codes = ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "tr", "zh-Hans", "zh-Hant"]
        XCTAssertEqual(InterfaceLanguage.options.map(\.code), ["en"] + codes)
        for code in codes {
            let url = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("\(code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in ["Language", "Interface Language", "System Default"] {
                let value = try XCTUnwrap(strings[key], "\(code): \(key)")
                XCTAssertFalse(value.isEmpty)
                XCTAssertNotEqual(value, key, code)
            }
        }
    }
}
