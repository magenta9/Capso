import AppKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class MenuBarItemsTests: XCTestCase {
    private let menu = NSMenu()
    private let suite = "MenuBarItemsTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var content = MenuBarController.MenuContent(
        target: NSObject(),
        settings: AppSettings(defaults: defaults)
    )

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private var rows: [String] {
        content.update(menu, defaults: defaults)
        return rows(in: menu)
    }

    private var more: NSMenu? {
        menu.item(withTitle: String(localized: "More"))?.submenu
    }

    private func rows(in menu: NSMenu) -> [String] {
        menu.items.map { item in
            if item.isSeparatorItem { return "|" }
            if item.submenu != nil { return item.title == MenuBarItem.cameraPiP.localizedTitle ? "cameraPiP" : "more" }
            return item.action.map(NSStringFromSelector) ?? ""
        }
    }

    private let footer = ["openPreferences", "openAbout", "|", "quitApp"]

    func testGroupKeysAreUniqueAndContainNoDots() {
        let keys = MenuBarGroup.allCases.flatMap { [$0.orderKey, $0.hiddenKey] }
        XCTAssertTrue(keys.allSatisfy { !$0.contains(".") })
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testDefaultGroupsAndOrder() throws {
        content.hasPins = true
        content.hasQuickAccess = true
        content.canReopen = true
        XCTAssertEqual(rows, [
            "captureAllInOne", "|",
            "captureSubtitles", "reopenQuickAccess", "openImageFile", "openSubtitleVideo", "openProject", "|",
            "captureText", "captureAndTranslate", "|",
            "recordArea", "|",
            "openHistory", "|", "more", "|",
        ] + footer)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), [
            "captureArea", "captureFullscreen", "captureWindow", "captureScrolling",
            "pinFromClipboard", "togglePins", "saveAllQuickAccess", "closeAllQuickAccess", "editClipboardImage", "|",
            "translateSelectedText", "translateTypedText", "captureSelfTimer", "|",
            "recordFullscreen", "cameraPiP", "|", "toggleDesktopIcons",
        ])
    }

    func testOldToolsOrderKeepsScrollingOnlyInScreenshots() throws {
        defaults.set("scrollingCapture,captureText,selfTimer", forKey: MenuBarGroup.tools.orderKey)
        XCTAssertFalse(rows.contains("captureScrolling"))
        let actions = rows(in: try XCTUnwrap(more))
        XCTAssertEqual(actions.filter { $0 == "captureScrolling" }.count, 1)
        let window = try XCTUnwrap(actions.firstIndex(of: "captureWindow"))
        XCTAssertEqual(actions.firstIndex(of: "captureScrolling"), window + 1)
    }

    func testChangesApplyOnNextUpdateAndStayInsideGroup() throws {
        let original = rows
        let originalMore = rows(in: try XCTUnwrap(more))
        defaults.set("captureWindow,openImageFile", forKey: MenuBarGroup.screenshots.hiddenKey)
        let filtered = original.filter { $0 != "openImageFile" }
        XCTAssertEqual(rows, filtered)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), originalMore.filter { $0 != "captureWindow" })

        defaults.set("captureArea,cameraPiP,recordFullscreen", forKey: MenuBarGroup.recording.orderKey)
        var expected = filtered
        let index = try XCTUnwrap(expected.firstIndex(of: "recordArea"))
        expected.insert(contentsOf: ["cameraPiP", "recordFullscreen"], at: index)
        XCTAssertEqual(rows, expected)
        let updated = rows(in: try XCTUnwrap(more))
        XCTAssertFalse(updated.contains("cameraPiP"))
        XCTAssertFalse(updated.contains("recordFullscreen"))
        XCTAssertEqual(updated.filter { $0 == "captureArea" }.count, 1)

        MenuBarGroup.resetAll(in: defaults)
        XCTAssertEqual(rows, original)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), originalMore)
    }

    func testHiddenGroupsLeaveOnlySeparatorsBetweenVisibleGroups() throws {
        for group in [MenuBarGroup.allInOne, .screenshots, .tools, .other] {
            hideGroup(group)
        }
        XCTAssertEqual(rows, ["recordArea", "|", "more", "|"] + footer)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), ["recordFullscreen", "cameraPiP"])
        hideGroup(.recording)
        XCTAssertEqual(rows, footer)
    }

    func testConditionalItemsNeedBothVisibilityAndAvailability() throws {
        for group in MenuBarGroup.allCases where group != .screenshots {
            hideGroup(group)
        }
        let conditional: Set<MenuBarItem> = [.togglePins, .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess]
        let group = MenuBarGroup.screenshots
        let hidden = Set(group.layout.defaultOrder).subtracting(conditional)
        defaults.set(group.layout.rawHidden(hidden), forKey: group.hiddenKey)
        XCTAssertEqual(rows, footer)

        content.hasPins = true
        XCTAssertEqual(rows, ["more", "|"] + footer)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), ["togglePins"])
        content.hasQuickAccess = true
        content.canReopen = true
        defaults.set(group.layout.rawHidden(hidden.union([.togglePins, .saveAllQuickAccess])), forKey: group.hiddenKey)
        XCTAssertEqual(rows, ["reopenQuickAccess", "|", "more", "|"] + footer)
        XCTAssertEqual(rows(in: try XCTUnwrap(more)), ["closeAllQuickAccess"])
        hideGroup(group)
        XCTAssertEqual(rows, footer)
    }

    func testDynamicMenuDetails() throws {
        content.hasPins = true
        content.pinsHidden = true
        content.desktopIconsHidden = true
        content.settings.selfTimerDurationSeconds = 5
        defaults.set(true, forKey: "cameraPiPClickThrough")
        content.update(menu, defaults: defaults)
        let submenu = try XCTUnwrap(more)
        func item(_ name: String) throws -> NSMenuItem {
            let parent = rows(in: menu).contains(name) ? menu : submenu
            let index = try XCTUnwrap(rows(in: parent).firstIndex(of: name))
            return parent.items[index]
        }
        XCTAssertEqual(try item("togglePins").title, String(localized: "Show All Pins"))
        XCTAssertEqual(try item("toggleDesktopIcons").state, .on)
        XCTAssertEqual(try item("captureSelfTimer").attributedTitle?.string, String(localized: "Self-Timer") + "   5s")
        XCTAssertEqual(try item("cameraPiP").submenu?.items.map(\.state), [.off, .on])
        XCTAssertEqual(try item("openImageFile").keyEquivalent, "o")
        XCTAssertEqual(try item("openPreferences").keyEquivalent, ",")
        XCTAssertEqual(try item("quitApp").keyEquivalent, "q")
        XCTAssertNotNil(try item("pinFromClipboard").toolTip)
        XCTAssertNotNil(try item("editClipboardImage").toolTip)
        XCTAssertNotNil(try item("openImageFile").toolTip)
    }

    private func hideGroup(_ group: MenuBarGroup) {
        defaults.set(group.layout.rawHidden(Set(group.layout.defaultOrder)), forKey: group.hiddenKey)
    }
}
