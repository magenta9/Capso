import AppKit
import KeyboardShortcuts
import SharedKit
import SwiftUI
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class SettingsSearchInteractionTests: XCTestCase {
    func testUnrelatedDefaultsChangesDoNotReadShortcuts() throws {
        let suite = "SettingsSearchInteractionTests.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        for systemEnabled in [true, false] {
            var reads = 0
            var model: PreferencesViewModel? = PreferencesViewModel(
                settings: settings, permissionManager: PermissionManager(client: permissionClient()),
                shortcutDefaults: defaults,
                readShortcuts: {
                    ShortcutAvailability(systemShortcutsOn: systemEnabled, get: { _ in reads += 1; return nil })
                }
            )
            XCTAssertGreaterThan(reads, 0)
            reads = 0
            for i in 0..<100 { settings.teleprompterOpacity = 0.4 + Double(i) / 200 }
            defaults.set("unrelated", forKey: "KeyboardShortcuts_otherAppAction")
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
            XCTAssertEqual(reads, 0)
            defaults.set(false, forKey: "KeyboardShortcuts_appendSubtitle")
            XCTAssertGreaterThan(reads, 0)
            let weakModel = { [weak model] in model }
            XCTAssertNotNil(weakModel())
            model = nil
            XCTAssertNil(weakModel())
            reads = 0
            defaults.removeObject(forKey: "KeyboardShortcuts_appendSubtitle")
            XCTAssertEqual(reads, 0)
        }
    }

    func testMovingSelectionAndOpeningReuseTheDisplayedMatches() throws {
        let suite = "SettingsSearchInteractionTests.reuse.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PreferencesViewModel(
            settings: AppSettings(defaults: defaults), permissionManager: PermissionManager(client: permissionClient())
        )
        let navigation = PreferencesNavigation(initialTab: .general)
        navigation.search("capture")
        var lookups = 0
        let cache = SettingsSearch.MatchCache()
        let field = SettingsSearchField(navigation: navigation) {
            SettingsSearch.matches(navigation.query, viewModel: model, updateManager: nil, cache: cache) { key in
                lookups += 1
                return key
            }
        }
        let displayed = field.results()
        XCTAssertGreaterThan(lookups, 0)
        guard displayed.count > 1 else { return XCTFail("Expected at least two capture results") }
        lookups = 0
        let coordinator = field.makeCoordinator()
        let control = NSSearchField()
        let editor = NSTextView()
        for (command, index) in [(#selector(NSResponder.moveDown(_:)), 1), (#selector(NSResponder.moveUp(_:)), 0)] {
            XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: command))
            XCTAssertEqual(navigation.selection, displayed[index].id)
        }
        XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(navigation.destination?.target, displayed[0].id)
        XCTAssertEqual(lookups, 0)
    }

    func testRepeatedRevealDoesNotAddHistoryOrClearANewerHighlight() {
        let navigation = PreferencesNavigation(initialTab: .general)
        let entry = SettingsSearch.Entry(.shortcut("captureScrolling"), .shortcuts, "Advanced Shortcuts", "Scrolling Capture")
        navigation.search("   \n")
        XCTAssertFalse(navigation.isSearching)
        navigation.search("scroll")
        let entries = [entry, SettingsItem.quickScreenshot.entry]
        navigation.moveSelection(by: -1, in: entries)
        XCTAssertEqual(navigation.selection, entry.id)
        navigation.moveSelection(by: 2, in: entries)
        XCTAssertEqual(navigation.selection, .item(.quickScreenshot))
        navigation.search("长截图")
        XCTAssertNil(navigation.selection)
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

    private func permissionClient() -> PermissionSystemClient {
        PermissionSystemClient(
            preflightScreenRecording: { false },
            screenRecordingStatus: { XCTFail("Unexpected live screen check"); return false },
            accessibilityStatus: { true }, inputMonitoringStatus: { false },
            cameraStatus: { .denied }, requestCamera: { XCTFail("Unexpected camera request"); return false },
            microphoneStatus: { .notDetermined }, requestMicrophone: { XCTFail("Unexpected microphone request"); return false },
            openSettingsURL: { _ in XCTFail("Unexpected System Settings action") }
        )
    }

    private func makeSettings(
        tab: PreferencesTab, updates: UpdateManager? = nil, permissions: PermissionSystemClient? = nil
    ) throws -> (PreferencesView, NSWindow) {
        let suite = "SettingsSearchInteractionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = PreferencesViewModel(
            settings: AppSettings(defaults: defaults),
            permissionManager: PermissionManager(client: permissions ?? permissionClient()),
            networkPolicy: NetworkPolicy(isOffline: updates == nil)
        )
        let root = PreferencesView(viewModel: model, updateManager: updates, initialTab: tab)
        let window = PreferencesWindow.makeWindow(content: root)
        window.alphaValue = 0
        window.isRestorable = false
        window.animationBehavior = .none
        window.orderBack(nil)
        PreferencesWindow.applySizeLimits(to: window)
        window.setContentSize(window.minSize)
        return (root, window)
    }

    private func searchField(in window: NSWindow) async throws -> NSSearchField {
        let content = try XCTUnwrap(window.contentView)
        func field() -> NSSearchField? {
            descendants(content).compactMap { $0 as? NSSearchField }.first { !($0 is KeyboardShortcuts.RecorderCocoa) }
        }
        await layout(window) { field() != nil }
        return try XCTUnwrap(field())
    }

    func testCancelButtonClearsTheFieldAndResultsWithAndWithoutAnEditor() async throws {
        let (root, window) = try makeSettings(tab: .recording)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        func scrollViews() -> [NSScrollView] {
            descendants(content).compactMap { $0 as? NSScrollView }
        }
        let field = try await searchField(in: window)
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        let cancel = try XCTUnwrap(cell.cancelButtonCell)
        let initialCount = scrollViews().count
        for focused in [true, false] {
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("scroll", replacementRange: NSRange(location: 0, length: 0))
            await layout(window) { scrollViews().count > initialCount }
            XCTAssertEqual(root.navigation.query, "scroll")
            XCTAssertGreaterThan(scrollViews().count, initialCount)
            if !focused { XCTAssertTrue(window.makeFirstResponder(nil)) }
            XCTAssertEqual(field.currentEditor() != nil, focused)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(cancel.action), to: cancel.target, from: cancel))
            await layout(window) { scrollViews().count == initialCount }
            XCTAssertTrue(field.stringValue.isEmpty)
            XCTAssertTrue(root.navigation.query.isEmpty, "focused = \(focused)")
            XCTAssertFalse(root.navigation.isSearching)
            XCTAssertEqual(scrollViews().count, initialCount)
        }
    }

    func testRemovingARevealedTimestampRowEndsTheVisitBeforeItReappears() async throws {
        let (root, window) = try makeSettings(tab: .screenshots)
        defer { window.close() }
        let navigation = root.navigation
        let model = root.viewModel
        model.screenshotTimestampEnabled = true
        let entry = try XCTUnwrap(SettingsSearch.matches(
            "Timestamp Position", viewModel: model, updateManager: nil
        ).first)
        XCTAssertEqual(entry.id, .item(.screenshotTimestampPosition))
        let content = try XCTUnwrap(window.contentView)
        func detail() -> NSScrollView? {
            descendants(content).compactMap { $0 as? NSScrollView }.max { $0.bounds.width < $1.bounds.width }
        }
        await layout(window) { (detail()?.bounds.width ?? 0) > 300 }
        let scroll = try XCTUnwrap(detail())
        navigation.open(entry)
        await layout(window) { scroll.documentVisibleRect.minY > 0 }
        let first = try XCTUnwrap(navigation.destination)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
        model.screenshotTimestampEnabled = false
        await layout(window) { navigation.destination == nil }
        XCTAssertNil(navigation.destination)
        scroll.contentView.scroll(to: .zero)
        let collapsedHeight = scroll.documentView?.bounds.height ?? 0
        model.screenshotTimestampEnabled = true
        await layout(window) { (scroll.documentView?.bounds.height ?? 0) > collapsedHeight }
        XCTAssertNil(navigation.destination)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        navigation.open(entry)
        await layout(window) { scroll.documentVisibleRect.minY > 0 }
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
        XCTAssertNotEqual(navigation.destination, first)
        XCTAssertEqual(navigation.destination?.target, entry.id)
    }

    func testSystemShortcutBannerAndSearchFollowDeletionResetAndReassignment() async throws {
        let suite = "SettingsSearchInteractionTests.shortcuts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let external = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func assign(_ shortcut: KeyboardShortcuts.Shortcut?, to name: KeyboardShortcuts.Name) throws {
            let key = "KeyboardShortcuts_" + name.rawValue
            if let shortcut {
                external.set(String(decoding: try JSONEncoder().encode(shortcut), as: UTF8.self), forKey: key)
            } else {
                external.removeObject(forKey: key)
            }
        }
        try assign(.init(.four, modifiers: [.command, .shift]), to: .captureArea)
        var systemEnabled = false
        let vm = PreferencesViewModel(
            settings: AppSettings(defaults: defaults), permissionManager: PermissionManager(client: permissionClient()),
            networkPolicy: NetworkPolicy(isOffline: true),
            shortcutDefaults: defaults,
            readShortcuts: {
                ShortcutAvailability(systemShortcutsOn: systemEnabled) { name in
                    guard let raw = defaults.string(forKey: "KeyboardShortcuts_" + name.rawValue) else { return nil }
                    return try? JSONDecoder().decode(KeyboardShortcuts.Shortcut.self, from: Data(raw.utf8))
                }
            }
        )
        let host = NSHostingView(rootView: SystemScreenshotShortcutsCard(viewModel: vm)
            .frame(width: 436).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 436, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)

        let cache = SettingsSearch.MatchCache()
        func verify(_ title: String?, canSwap: Bool, line: UInt = #line) async {
            await layout(window) { (host.fittingSize.height > 0) == (title != nil) }
            let entries = SettingsSearch.matches("⇧⌘3", viewModel: vm, updateManager: nil, cache: cache)
            XCTAssertEqual(entries.first { $0.id == .systemShortcuts }?.label, title, line: line)
            XCTAssertEqual(host.fittingSize.height > 0, title != nil, line: line)
            let swap = SettingsSearch.matches("Swap Smart Screenshot", viewModel: vm, updateManager: nil)
            XCTAssertEqual(swap.contains { $0.id == .shortcut("captureAllInOne") }, canSwap, line: line)
        }
        await verify(nil, canSwap: true)
        try assign(nil, to: .captureArea)
        await verify("Use ⇧⌘3 / ⇧⌘4 / ⇧⌘5", canSwap: false)
        try assign(.init(.five, modifiers: [.command, .shift]), to: .captureScrolling)
        await verify(nil, canSwap: false)
        try assign(nil, to: .captureScrolling)
        for (name, shortcut) in CaptureShortcuts.primary { try assign(shortcut, to: name) }
        await verify("Use ⇧⌘3 / ⇧⌘4 / ⇧⌘5", canSwap: false)
        try assign(.init(.three, modifiers: [.command, .shift]), to: .captureArea)
        await verify(nil, canSwap: true)
        let root = PreferencesView(viewModel: vm, updateManager: nil, initialTab: .recording)
        let settings = PreferencesWindow.makeWindow(content: root)
        defer { settings.close() }
        settings.alphaValue = 0
        settings.orderBack(nil)
        _ = try await searchField(in: settings)
        systemEnabled = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await verify("Open Keyboard Settings", canSwap: true)
    }

    func testChangingUpdateOptionsPreservesTheSelectedSearchTarget() async throws {
        let updater = FakeSoftwareUpdater()
        updater.automaticallyChecksForUpdates = false
        let manager = UpdateManager(updater: updater, isOffline: false)
        let (root, window) = try makeSettings(tab: .recording, updates: manager)
        defer { window.close() }
        let field = try await searchField(in: window)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Updates", replacementRange: NSRange(location: 0, length: 0))
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(root.navigation.selection, .item(.checkForUpdates))
        manager.automaticallyChecksForUpdates = true
        let entries = SettingsSearch.matches("Updates", viewModel: root.viewModel, updateManager: manager)
        XCTAssertEqual(entries.firstIndex { $0.id == root.navigation.selection }, 2)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(root.navigation.destination?.target, .item(.checkForUpdates))
        XCTAssertEqual(updater.checkForUpdateInformationCount, 0)
        XCTAssertEqual(updater.checkForUpdatesCount, 0)
    }

    func testFirstSearchAndReactivationUsePassivePermissionChecks() async throws {
        let camera = Mutex<PermissionAuthorizationStatus>(.authorized)
        let checks = Mutex(0)
        let fullChecks = Mutex(0)
        var client = permissionClient()
        client.cameraStatus = {
            checks.withLock { $0 += 1 }
            return camera.withLock { $0 }
        }
        client.screenRecordingStatus = {
            fullChecks.withLock { $0 += 1 }
            return false
        }
        let (root, window) = try makeSettings(tab: .recording, permissions: client)
        defer { window.close() }
        let navigation = root.navigation
        let field = try await searchField(in: window)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Camera", replacementRange: NSRange(location: 0, length: 0))
        editor.insertText(" Allowed", replacementRange: NSRange(location: 6, length: 0))
        await layout(window) { navigation.selection == .permission(.camera) }
        XCTAssertEqual(navigation.selection, .permission(.camera))
        let allowed = SettingsSearch.matches("Allowed", viewModel: root.viewModel, updateManager: nil)
        XCTAssertEqual(allowed.compactMap { entry -> PermissionKind? in
            if case .permission(let kind) = entry.id { return kind }
            return nil
        }, [.accessibility, .camera])
        XCTAssertEqual(root.viewModel.permissionStatus(for: .camera), .authorized)
        XCTAssertEqual(checks.withLock { $0 }, 1)
        camera.withLock { $0 = .denied }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await layout(window) { navigation.selection == nil }
        XCTAssertNil(navigation.selection)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(navigation.selectedTab, .recording)
        XCTAssertEqual(navigation.query, "Camera Allowed")
        XCTAssertEqual(checks.withLock { $0 }, 2)
        XCTAssertEqual(fullChecks.withLock { $0 }, 0)
        editor.insertText("Camera Open Settings", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await layout(window) { navigation.selection == .permission(.camera) }
        XCTAssertEqual(checks.withLock { $0 }, 2)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await layout(window) { fullChecks.withLock { $0 } == 1 }
        XCTAssertEqual(fullChecks.withLock { $0 }, 1)
        XCTAssertEqual(navigation.selectedTab, .permissions)
        XCTAssertEqual(navigation.destination?.target, .permission(.camera))
        XCTAssertEqual(root.viewModel.permissionStatus(for: .camera), .denied)
    }

    func testSearchCannotUndoALiveScreenRecordingDenialOnThePermissionsPage() async throws {
        let liveChecks = Mutex(0)
        var client = permissionClient()
        client.preflightScreenRecording = { true }
        client.screenRecordingStatus = {
            liveChecks.withLock { $0 += 1 }
            return false
        }
        let (root, window) = try makeSettings(tab: .permissions, permissions: client)
        defer { window.close() }
        let model = root.viewModel
        let navigation = root.navigation
        let field = try await searchField(in: window)
        await layout(window) { model.knownPermissionStatus(for: .screenRecording) == .denied }
        XCTAssertEqual(model.knownPermissionStatus(for: .screenRecording), .denied)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func matches(_ suffix: String) -> Bool {
            SettingsSearch.matches("Screen Recording " + suffix, viewModel: model, updateManager: nil)
                .contains { $0.id == .permission(.screenRecording) }
        }

        editor.insertText("Screen Recording Allowed", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(navigation.isSearching)
        XCTAssertFalse(matches("Allowed"))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertFalse(matches("Allowed"))
        XCTAssertTrue(matches("Needs Access"))
        XCTAssertTrue(matches("Open Settings"))
        XCTAssertFalse(matches("Request"))
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await layout(window) { field.stringValue.isEmpty }
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertFalse(navigation.isSearching)
        XCTAssertEqual(model.permissionStatus(for: .screenRecording), .denied)

        editor.insertText("Screen Recording Needs Access", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await layout(window) { navigation.selection == .permission(.screenRecording) }
        XCTAssertEqual(navigation.selection, .permission(.screenRecording))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(navigation.destination?.target, .permission(.screenRecording))
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertEqual(model.permissionStatus(for: .screenRecording), .denied)
        XCTAssertEqual(liveChecks.withLock { $0 }, 1)
    }

    func testSearchIgnoresALateScreenRecordingResultAfterANewerRefresh() async throws {
        let responses = AsyncStream.makeStream(of: CheckedContinuation<Bool, Never>.self)
        defer { responses.continuation.finish() }
        var pending = responses.stream.makeAsyncIterator()
        var client = permissionClient()
        client.preflightScreenRecording = { true }
        client.screenRecordingStatus = {
            await withCheckedContinuation { responses.continuation.yield($0) }
        }
        let (root, window) = try makeSettings(tab: .recording, permissions: client)
        defer { window.close() }
        let model = root.viewModel
        let earlier = Task { await model.refreshPermissions() }
        let delayed = await pending.next()
        let later = Task { await model.refreshPermissions() }
        let latest = await pending.next()

        XCTAssertNil(model.knownPermissionStatus(for: .screenRecording))
        root.navigation.search("Screen Recording Allowed")
        await layout(window) { root.navigation.selection == .permission(.screenRecording) }
        XCTAssertEqual(root.navigation.selection, .permission(.screenRecording))
        latest?.resume(returning: false)
        await later.value
        await layout(window) { root.navigation.selection == nil }
        XCTAssertNil(root.navigation.selection)
        XCTAssertEqual(model.permissionStatus(for: .screenRecording), .denied)
        delayed?.resume(returning: true)
        await earlier.value
        XCTAssertEqual(model.permissionStatus(for: .screenRecording), .denied)

        let refresh = Task { await model.refreshPermissions() }
        await pending.next()?.resume(returning: true)
        await refresh.value
        await layout(window) { root.navigation.selection == .permission(.screenRecording) }
        XCTAssertEqual(root.navigation.query, "Screen Recording Allowed")
        XCTAssertEqual(root.navigation.selection, .permission(.screenRecording))
    }

    func testBusyAndIdleUpdatesRefreshVisibleResultsAndUseTheDisplayedTarget() async throws {
        for clickFirst in [false, true] {
            let updater = FakeSoftwareUpdater()
            updater.canCheckForUpdates = false
            let manager = UpdateManager(updater: updater, isOffline: false)
            let (root, window) = try makeSettings(tab: .recording, updates: manager)
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            let field = try await searchField(in: window)
            let initial = Set(descendants(content).compactMap { $0 as? NSScrollView })
            func results() -> NSView? {
                descendants(content).compactMap { $0 as? NSScrollView }
                    .first { !initial.contains($0) }?.documentView
            }
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("Check for Updates", replacementRange: NSRange(location: 0, length: 0))
            let navigation = root.navigation
            await layout(window) { navigation.selection == .item(.checkAutomatically) && results() != nil }
            XCTAssertEqual(navigation.selection, .item(.checkAutomatically))
            let list = try XCTUnwrap(results())
            let busyHeight = list.bounds.height
            XCTAssertGreaterThan(busyHeight, 0)
            for (phase, idle) in [true, false, true].enumerated() {
                updater.canCheckForUpdates = idle
                manager.refreshCheckAvailability()
                await layout(window) {
                    (list.bounds.height > busyHeight) == idle && navigation.selection == .item(.checkAutomatically)
                }
                XCTAssertEqual(list.bounds.height > busyHeight, idle)
                XCTAssertEqual(navigation.query, "Check for Updates")
                XCTAssertEqual(navigation.selection, .item(.checkAutomatically))
                if phase == 0 {
                    editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
                    XCTAssertEqual(navigation.selection, .item(.checkForUpdates))
                }
            }
            if clickFirst {
                let point = list.convert(CGPoint(x: list.bounds.midX, y: list.bounds.minY + 36), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                        pressure: type == .leftMouseDown ? 1 : 0
                    )))
                }
            } else {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
            await layout(window) { navigation.selectedTab == .general }
            XCTAssertEqual(navigation.destination?.target, clickFirst ? .item(.checkForUpdates) : .item(.checkAutomatically))
            XCTAssertEqual(updater.checkForUpdateInformationCount, 0)
            XCTAssertEqual(updater.checkForUpdatesCount, 0)
        }
    }

    func testReturnRevealsTheRealAdvancedRecorderAndClearingKeepsFocus() async throws {
        // Mounting the advanced recorders may register Append Subtitle's initial binding.
        let subtitle = try XCTUnwrap(KeyboardShortcuts.Name(rawValue: "appendSubtitle"))
        let hadSubtitle = KeyboardShortcuts.storedNames.contains(subtitle)
        defer {
            if !hadSubtitle { KeyboardShortcuts.setShortcut(nil, for: subtitle) }
        }
        let (root, window) = try makeSettings(tab: .recording)
        defer { window.close() }
        let model = root.viewModel
        let content = try XCTUnwrap(window.contentView)
        func recorder() -> KeyboardShortcuts.RecorderCocoa? {
            descendants(content).compactMap { $0 as? KeyboardShortcuts.RecorderCocoa }.first { $0.shortcutName == .captureScrolling }
        }

        let search = try await searchField(in: window)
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
        let matches = SettingsSearch.matches("capture", viewModel: model, updateManager: nil)
        guard matches.count >= 2 else { return XCTFail("Expected at least two capture results") }
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(root.navigation.selection, matches[1].id)
        editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(root.navigation.selection, matches[0].id)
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
