import AppKit
import KeyboardShortcuts
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class SettingsSearchInteractionTests: XCTestCase {
    func testRepeatedRevealDoesNotAddHistoryOrClearANewerHighlight() {
        let navigation = PreferencesNavigation(initialTab: .general)
        let entry = SettingsSearch.Entry(.shortcut("captureScrolling"), .shortcuts, "Advanced Shortcuts", "Scrolling Capture")
        navigation.search("   \n")
        XCTAssertFalse(navigation.isSearching)
        navigation.search("scroll")
        navigation.moveSelection(by: -1, count: 2)
        XCTAssertEqual(navigation.selection, 0)
        navigation.moveSelection(by: 2, count: 2)
        XCTAssertEqual(navigation.selection, 1)
        navigation.search("长截图")
        XCTAssertEqual(navigation.selection, 0)
        navigation.open(entry)
        XCTAssertEqual(navigation.selectedTab, .shortcuts)
        XCTAssertTrue(navigation.query.isEmpty)
        guard let first = navigation.destination else { return XCTFail("Missing initial reveal") }
        navigation.open(entry)
        XCTAssertNotEqual(first, navigation.destination)
        navigation.clearHighlight(first)
        XCTAssertEqual(navigation.destination?.target, entry.id)
        navigation.goBack()
        XCTAssertEqual(navigation.selectedTab, .general)
        XCTAssertNil(navigation.destination)
        navigation.search("scroll")
        navigation.goForward()
        XCTAssertEqual(navigation.selectedTab, .shortcuts)
        XCTAssertTrue(navigation.query.isEmpty)
        navigation.search("query")
        navigation.show(.shortcuts)
        XCTAssertTrue(navigation.query.isEmpty)
    }

    func testSearchLeavesMarkedTextCommandsToTheInputMethod() {
        let navigation = PreferencesNavigation(initialTab: .recording)
        navigation.search("gun")
        let field = SettingsSearchField(navigation: navigation) {
            XCTFail("Input method requested a candidate, not search results")
            return []
        }
        let coordinator = field.makeCoordinator()
        let editor = NSTextView()
        editor.setMarkedText("gun", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let control = NSSearchField()
        for command in [#selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)),
                        #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:))] {
            XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: command))
        }
        XCTAssertEqual(navigation.query, "gun")
        editor.unmarkText()
        XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertTrue(navigation.query.isEmpty)
    }

    func testCommandKIsWindowScopedAndDoesNotTakeRecordingKeystrokes() throws {
        final class TestWindow: NSWindow {
            var simulatedKey = false
            override var isKeyWindow: Bool { simulatedKey }
        }
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                                styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let navigation = PreferencesNavigation(initialTab: .recording)
        navigation.search("scroll")
        let host = NSHostingView(rootView: SettingsSearchField(navigation: navigation, results: { [] }))
        host.frame = NSRect(x: 0, y: 65, width: 280, height: 24)
        let other = NSTextField(frame: NSRect(x: 0, y: 35, width: 280, height: 24))
        let recorder = KeyboardShortcuts.RecorderCocoa(shortcut: nil)
        recorder.conflictPolicy = .allowAll
        window.contentView?.addSubview(host)
        window.contentView?.addSubview(other)
        window.contentView?.addSubview(recorder)
        window.contentView?.layoutSubtreeIfNeeded()

        func key(_ flags: NSEvent.ModifierFlags, ignoringModifiers: String = "k") throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: flags.contains(.capsLock) ? "K" : "k",
                charactersIgnoringModifiers: ignoringModifiers, isARepeat: false, keyCode: 40
            ))
        }

        XCTAssertFalse(host.performKeyEquivalent(with: try key(.command)))
        window.simulatedKey = true
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertFalse(window.performKeyEquivalent(with: try key([.shift, .command])))
        for event in try [key(.command, ignoringModifiers: "л"), key([.command, .capsLock]), key(.command)] {
            XCTAssertTrue(window.makeFirstResponder(other))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, "scroll")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 6))
        }
        XCTAssertTrue(window.makeFirstResponder(recorder))
        NSApp.sendEvent(try key(.command))
        XCTAssertEqual(recorder.shortcut, KeyboardShortcuts.Shortcut(.k, modifiers: .command))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func layout(_ window: NSWindow, until ready: () -> Bool) async {
        for _ in 0..<100 {
            await Task.yield()
            window.layoutIfNeeded()
            if ready() { return }
        }
    }

    func testReturnRevealsTheRealAdvancedRecorderAndClearingKeepsFocus() async throws {
        let suite = "SettingsSearchInteractionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Mounting the advanced recorders may register Append Subtitle's initial binding.
        let subtitle = try XCTUnwrap(KeyboardShortcuts.Name(rawValue: "appendSubtitle"))
        let hadSubtitle = KeyboardShortcuts.storedNames.contains(subtitle)
        defer {
            if !hadSubtitle { KeyboardShortcuts.setShortcut(nil, for: subtitle) }
        }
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
        window.setContentSize(window.minSize)
        let content = try XCTUnwrap(window.contentView)
        func field() -> NSSearchField? {
            descendants(content).compactMap { $0 as? NSSearchField }.first { !($0 is KeyboardShortcuts.RecorderCocoa) }
        }
        func recorder() -> KeyboardShortcuts.RecorderCocoa? {
            descendants(content).compactMap { $0 as? KeyboardShortcuts.RecorderCocoa }.first { $0.shortcutName == .captureScrolling }
        }

        await layout(window) { field() != nil }
        let search = try XCTUnwrap(field())
        XCTAssertTrue(window.makeFirstResponder(search))
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        func type(_ query: String) {
            editor.insertText(query, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        type("no-such-setting-123")
        await layout(window) { root.navigation.isSearching }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(root.navigation.query, "no-such-setting-123")
        XCTAssertEqual(root.navigation.selectedTab, .recording)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await layout(window) { search.stringValue.isEmpty }
        XCTAssertTrue(root.navigation.query.isEmpty)
        XCTAssertTrue(search.currentEditor() === editor)
        type("capture")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(root.navigation.selection, 1)
        editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(root.navigation.selection, 0)
        type("长截图")
        await layout(window) { root.navigation.query == "长截图" }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await layout(window) {
            guard let target = recorder() else { return false }
            let frame = target.convert(target.bounds, to: nil)
            return !frame.isEmpty && window.contentLayoutRect.contains(frame) && root.navigation.selectedTab == .shortcuts
        }
        XCTAssertEqual(root.navigation.destination?.target, .shortcut("captureScrolling"))
        XCTAssertEqual(root.navigation.selectedTab, .shortcuts)
        XCTAssertTrue(search.stringValue.isEmpty)
        XCTAssertTrue(search.currentEditor() === editor)
        let target = try XCTUnwrap(recorder())
        XCTAssertGreaterThan(target.bounds.height, 0)
        XCTAssertTrue(window.contentLayoutRect.contains(target.convert(target.bounds, to: nil)))
        let indexed = SettingsSearch.entries(viewModel: model, updateManager: nil).compactMap { entry -> String? in
            guard case .shortcut(let name) = entry.id else { return nil }
            return name
        }
        XCTAssertEqual(Set(indexed), Set(KeyboardShortcuts.Name.allCapso.map(\.rawValue)))
        type("capture")
        NotificationCenter.default.post(name: .preferencesSwitchTab, object: "quickAccess")
        await layout(window) { search.stringValue.isEmpty }
        XCTAssertEqual(root.navigation.selectedTab, .delivery)
        XCTAssertTrue(root.navigation.query.isEmpty)
        XCTAssertNil(root.navigation.destination)
    }
}
