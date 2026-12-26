import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class SettingsNavigationTests: XCTestCase {
    func testBackAndForwardFollowVisitsWithoutDuplicatingTheCurrentPage() {
        let navigation = PreferencesNavigation(initialTab: .recording)
        XCTAssertFalse(navigation.canGoBack)
        navigation.show(.quickAccess)
        navigation.show(.delivery)
        navigation.goBack()
        XCTAssertEqual(navigation.selectedTab, .recording)
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertTrue(navigation.canGoForward)
        navigation.goForward()
        XCTAssertEqual(navigation.selectedTab, .delivery)
        XCTAssertFalse(navigation.canGoForward)
    }

    func testOnlyANewVisitAfterGoingBackDiscardsTheForwardPath() {
        let navigation = PreferencesNavigation(initialTab: .general)
        navigation.show(.shortcuts)
        navigation.show(.recording)
        navigation.goBack()
        navigation.show(.shortcuts)
        XCTAssertTrue(navigation.canGoForward)
        navigation.show(.export)
        XCTAssertEqual(navigation.selectedTab, .screenshots)
        XCTAssertFalse(navigation.canGoForward)
        navigation.goForward()
        XCTAssertEqual(navigation.selectedTab, .screenshots)
        navigation.goBack()
        XCTAssertEqual(navigation.selectedTab, .shortcuts)
        navigation.goBack()
        navigation.goBack()
        XCTAssertEqual(navigation.selectedTab, .general)
    }

    func testLegacySidebarFitsAllSevenPagesAtTheMinimumWidth() throws {
        final class SidebarLayout {
            var labels = [Bool]()
            func measure(_ texts: Text.LayoutKey.Value, in geometry: GeometryProxy) -> Color {
                labels = texts.filter { geometry[$0.origin].x < 180 }.map { $0.layout.isTruncated }
                return .clear
            }
        }

        let domain = "SettingsNavigationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = PreferencesViewModel(settings: AppSettings(defaults: defaults), permissionManager: PermissionManager())
        let root = PreferencesView(viewModel: model, updateManager: nil, initialTab: .recording)
        let layout = SidebarLayout()
        let view = root.legacyLayout
            .frame(width: 680, height: 480)
            .environment(\.locale, Locale(identifier: "de"))
            .overlayPreferenceValue(Text.LayoutKey.self) { texts in
                GeometryReader { layout.measure(texts, in: $0) }
            }
        let host = NSHostingView(rootView: view)
        host.frame.size = NSSize(width: 680, height: 480)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(layout.labels.count, 7)
        XCTAssertFalse(layout.labels.contains(true))
    }

    func testNativeSidebarTracksNotificationsAndSelectionAtMinimumSize() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("System glass sidebar requires macOS 26") }
        let domain = "SettingsNavigationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = PreferencesViewModel(settings: AppSettings(defaults: defaults), permissionManager: PermissionManager())
        let root = PreferencesView(viewModel: model, updateManager: nil, initialTab: .recording)
        let window = PreferencesWindow.makeWindow(content: root)
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.alphaValue = 0
        window.isRestorable = false
        window.animationBehavior = .none
        window.orderBack(nil)
        PreferencesWindow.applySizeLimits(to: window)
        XCTAssertTrue(window.styleMask.contains([.resizable, .fullSizeContentView]))
        let content = try XCTUnwrap(window.contentView)

        func sidebar(in view: NSView) -> NSTableView? {
            if let list = view as? NSTableView, list.numberOfRows == 7 { return list }
            return view.subviews.lazy.compactMap { sidebar(in: $0) }.first
        }
        func checkSelection(_ expected: Int, line: UInt = #line) async {
            for _ in 0..<100 {
                await Task.yield()
                window.layoutIfNeeded()
                if sidebar(in: content)?.selectedRow == expected { return }
            }
            XCTAssertEqual(sidebar(in: content)?.selectedRow, expected, line: line)
        }

        await checkSelection(3)
        XCTAssertNotNil(window.toolbar)
        XCTAssertEqual(window.frame.size, NSSize(width: 720, height: 560))
        XCTAssertEqual(window.minSize, NSSize(width: 680, height: 480))
        XCTAssertEqual(window.maxSize, NSSize(width: 780, height: 860))
        window.setContentSize(window.minSize)
        let list = try XCTUnwrap(sidebar(in: content))
        NotificationCenter.default.post(name: .preferencesSwitchTab, object: "quickAccess")
        await checkSelection(4)
        NotificationCenter.default.post(name: .openScreenshotSettings, object: nil)
        await checkSelection(2)
        list.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        await checkSelection(3)
        XCTAssertEqual(root.navigation.selectedTab, .recording)
        root.navigation.goBack()
        await checkSelection(2)
        root.navigation.goForward()
        await checkSelection(3)
        XCTAssertTrue(window.makeFirstResponder(list))
        let arrow = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}",
            isARepeat: false, keyCode: 125
        ))
        list.keyDown(with: arrow)
        await checkSelection(4)
        XCTAssertEqual(root.navigation.selectedTab, .delivery)
        XCTAssertTrue(window.firstResponder === list)
    }
}
