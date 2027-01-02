import AppKit
import CaptureKit
import HistoryKit
import KeyboardShortcuts
import RecordingKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class SmartCaptureTests: XCTestCase {
    func testFreshInstallBindsOnlyScreenshotAndRecording() throws {
        let defaults = try makeDefaults()

        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: []) { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings, [
            .captureAllInOne: .init(.one, modifiers: [.option, .shift]),
            .recordScreen: .init(.two, modifiers: [.option, .shift]),
        ])
    }

    func testUpgradeAndRelaunchNeverOverwriteCustomOrDisabledShortcuts() throws {
        let defaults = try makeDefaults()
        let custom = KeyboardShortcuts.Shortcut(.k, modifiers: [.option, .command])
        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [.captureArea: custom]

        // The library includes explicitly disabled keys in storedNames.
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: [.captureArea, .recordScreen]) {
            bindings[$0] = $1
        }
        XCTAssertEqual(bindings, [.captureArea: custom])

        // The user removed every binding, including both new defaults.
        bindings.removeAll()
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: []) { bindings[$0] = $1 }
        XCTAssertTrue(bindings.isEmpty)

        let legacy = try makeDefaults()
        legacy.set(true, forKey: "shortcutsMigratedToOptionShift")
        CaptureShortcuts.installIfNeeded(defaults: legacy, storedNames: []) { bindings[$0] = $1 }
        XCTAssertTrue(bindings.isEmpty)
    }

    func testFreshInstallIgnoresAppendSubtitleAndResetPreservesIt() throws {
        let defaults = try makeDefaults()

        var bindings: [KeyboardShortcuts.Name: KeyboardShortcuts.Shortcut] = [:]
        CaptureShortcuts.installIfNeeded(defaults: defaults, storedNames: [.appendSubtitle]) { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings, CaptureShortcuts.primary)

        let subtitleShortcut = KeyboardShortcuts.Shortcut(.return, modifiers: [.option, .shift])
        bindings[.appendSubtitle] = subtitleShortcut
        bindings[.captureArea] = .init(.k, modifiers: [.option, .command])
        bindings[.screenshotHistory] = .init(.nine, modifiers: [.option, .shift])
        bindings[.captureAreaAndShare] = .init(.zero, modifiers: [.option, .shift])
        CaptureShortcuts.applyTwoShortcuts { name, shortcut in
            bindings[name] = shortcut
        }
        XCTAssertEqual(bindings[.appendSubtitle], subtitleShortcut)
        XCTAssertNil(bindings[.captureArea])
        XCTAssertNil(bindings[.captureAreaAndShare])
        XCTAssertNil(bindings[.screenshotHistory])
        XCTAssertEqual(bindings.count, 3)
        XCTAssertEqual(bindings[.captureAllInOne], CaptureShortcuts.primary[.captureAllInOne])
        XCTAssertEqual(bindings[.recordScreen], CaptureShortcuts.primary[.recordScreen])
    }

    func testShortcutSettingsShowTwoPrimaryRecordersAndRevealAdvancedSearchResults() throws {
        let model = PreferencesViewModel(settings: try makeSettings(), permissionManager: PermissionManager())
        func root(target: SettingsSearch.Entry?) -> some View {
            ShortcutSettingsView(viewModel: model)
                .environment(\.settingsSearchTarget, target)
                .frame(width: 443)
                .fixedSize(horizontal: false, vertical: true)
        }
        let host = NSHostingView(rootView: root(target: nil))
        func recorders(in view: NSView) -> [KeyboardShortcuts.RecorderCocoa] {
            if view.isHidden { return [] }
            if let recorder = view as? KeyboardShortcuts.RecorderCocoa { return [recorder] }
            return view.subviews.flatMap { recorders(in: $0) }
        }
        func layout() {
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
        }
        layout()
        XCTAssertEqual(Set(recorders(in: host).map(\.shortcutName)), [.captureAllInOne, .recordScreen])
        let collapsedHeight = host.bounds.height
        host.rootView = root(target: try XCTUnwrap(SettingsSearch.index.first { $0.label == "Append Subtitle" }))
        layout()
        let advanced = recorders(in: host)
        XCTAssertGreaterThan(host.bounds.height, collapsedHeight)
        XCTAssertTrue(advanced.contains { $0.shortcutName == .appendSubtitle })
        XCTAssertEqual(advanced.contains { $0.shortcutName == .captureAreaAndShare }, CloudShareAvailability.shared.isAvailable)
        for recorder in advanced {
            let bounds = host.convert(recorder.bounds, from: recorder)
            XCTAssertGreaterThanOrEqual(bounds.minX, 0)
            XCTAssertLessThanOrEqual(bounds.maxX, host.bounds.width)
        }
    }

    func testSmartClickSnapsScreenshotButTracksWindowForRecordingAndDragAlwaysSelectsArea() throws {
        let settings = try makeSettings()
        let screen = try XCTUnwrap(NSScreen.main)
        let bounds = CGDisplayBounds(screen.displayID)
        let candidate = WindowInfo(
            id: 88, title: "Window", appName: "Example",
            frame: CGRect(x: bounds.minX - 60, y: bounds.maxY - 310, width: 360, height: 240)
        )
        for kind in [SmartSelection.screenshot, .recording] {
            let window = CaptureOverlayWindow(
                screen: screen, settings: settings, handlesGlobalKeyEvents: true, smartSelection: kind
            )
            defer { window.deactivate() }
            let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
            window.setWindowSnapCandidates([candidate])
            var areas: [CGRect] = []
            var windows: [CGWindowID] = []
            window.onAreaSelected = { rect, _ in areas.append(rect) }
            window.onWindowSelected = { selected in
                windows.append(selected.id)
                XCTAssertEqual(selected.frame, candidate.frame)
            }
            let start = CGPoint(x: 80, y: 90)
            let end = CGPoint(x: 280, y: 190)
            view.mouseDown(with: try mouse(.leftMouseDown, at: start, in: window))
            view.mouseUp(with: try mouse(.leftMouseUp, at: start, in: window))
            XCTAssertEqual(windows, kind == .recording ? [88] : [])
            XCTAssertEqual(areas, kind == .screenshot ? [CGRect(x: 0, y: 70, width: 300, height: 240)] : [])
            areas.removeAll()
            windows.removeAll()
            view.mouseDown(with: try mouse(.leftMouseDown, at: start, in: window))
            view.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: window))
            view.mouseUp(with: try mouse(.leftMouseUp, at: end, in: window))
            XCTAssertEqual(areas, [CGRect(x: 80, y: 90, width: 200, height: 100)])
            XCTAssertTrue(windows.isEmpty)
        }
    }

    func testFSelectsTheDisplayUnderThePointerWithoutTakingOverPresetKeys() throws {
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let settings = try makeSettings()
        settings.squareCenterLockShortcut = SquareCenterLockShortcut(keyCode: 3, displayCharacter: "F")
        let window = CaptureOverlayWindow(
            screen: NSScreen.screens.last ?? screen,
            settings: settings,
            handlesGlobalKeyEvents: true, smartSelection: .screenshot
        )
        defer { window.deactivate() }
        var selections: [CGRect] = []
        window.onAreaSelected = { rect, target in
            XCTAssertEqual(target.displayID, screen.displayID)
            selections.append(rect)
        }
        XCTAssertNotNil(window.handleLocalKeyEvent(try key(15, in: window)))
        XCTAssertNotNil(window.handleLocalKeyEvent(try key(3, in: window, flags: .command)))
        XCTAssertNil(window.handleLocalKeyEvent(try key(3, in: window)))
        XCTAssertEqual(selections, [CGRect(origin: .zero, size: screen.frame.size)])
    }

    func testBothLongCapturesReuseCurrentSelectionIncludingFullScreen() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let original = CGRect(x: 40, y: 50, width: 360, height: 210)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: original, screen: screen, presets: [.freeform], activePreset: .freeform
        )
        defer { toolbar.close() }
        var scroll: [CGRect] = []
        var subtitles: [CGRect] = []
        toolbar.onScrolling = { scroll.append($0) }
        toolbar.onSubtitles = { subtitles.append($0) }
        toolbar.perform(.scrolling)
        toolbar.perform(.subtitles)
        toolbar.perform(.fullscreen)
        toolbar.perform(.scrolling)
        toolbar.perform(.subtitles)
        let expected = [original, CGRect(origin: .zero, size: screen.frame.size)]
        XCTAssertEqual(scroll, expected)
        XCTAssertEqual(subtitles, expected)
    }

    func testLaunchingShiftIsIgnoredUntilReleasedThenCanLockADrag() {
        let launch = SelectionDragModifiers(launchedWith: [.option, .shift])
        XCTAssertFalse(launch.squareLock(for: [.option, .shift]))
        XCTAssertFalse(launch.squareLock(for: .shift))
        XCTAssertFalse(launch.squareLock(for: []))
        XCTAssertTrue(launch.squareLock(for: .shift))
        XCTAssertTrue(SelectionDragModifiers(launchedWith: []).squareLock(for: .shift))
    }

    func testQuickScreenshotUsesReleaseModifiersAndCopiesTheReselectedFrozenAreaOnce() async throws {
        let settings = try makeSettings()
        let model = PreferencesViewModel(settings: settings, permissionManager: PermissionManager())
        XCTAssertFalse(model.quickScreenshot)
        model.quickScreenshot = true
        settings.playShutterSound = false
        settings.screenshotAutoCopy = false
        settings.openEditorAfterCapture = true
        settings.historyEnabled = true
        settings.selectionSnapping = .windows
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let frame = try frozenFrame(for: screen)
        let board = NSPasteboard.withUniqueName()
        let capture = CaptureCoordinator(settings: settings, capturePasteboard: board)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }
        let history = HistoryCoordinator(settings: settings, store: try HistoryStore(directory: directory))
        capture.historyCoordinator = history
        capture.captureDisplay = { _ in frame }
        capture.captureAllInOne()
        let first = try await overlay(for: .screenshot, screen: screen)
        let view = try XCTUnwrap(first.contentView as? CaptureOverlayView)
        capture.captureDisplay = { _ in XCTFail("Reselection must reuse the frozen image"); return nil }
        let end = CGPoint(x: 320, y: 250)
        view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 80, y: 70), in: first))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: first))
        view.mouseUp(with: try mouse(.leftMouseUp, at: end, in: first, flags: .command))
        let toolbar = try XCTUnwrap(capture.allInOneToolbarWindow)
        XCTAssertNotNil(toolbar.onSubtitles)
        XCTAssertNotNil(toolbar.onScrolling)
        XCTAssertNil(capture.lastCaptureResult)
        XCTAssertNil(board.data(forType: .png))
        toolbar.perform(.area)

        let next = try await overlay(for: .screenshot, screen: screen)
        let selection = try XCTUnwrap(next.contentView as? CaptureOverlayView)
        XCTAssertTrue(selection.frozenBackground === frame)
        let ended = expectation(forNotification: .capsoCaptureDidEnd, object: nil)
        selection.mouseDown(with: try mouse(.leftMouseDown, at: end, in: next, flags: .command))
        selection.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 0, y: 70), in: next))
        let release = CGPoint(x: 3, y: 70)
        selection.mouseDragged(with: try mouse(.leftMouseDragged, at: release, in: next, flags: .command))
        let rect = selection.selectionRect
        XCTAssertEqual(rect.minX, 0)
        selection.mouseUp(with: try mouse(.leftMouseUp, at: release, in: next))
        XCTAssertFalse(capture.isCaptureSelectionActive)
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertNil(capture.annotationWindow)
        XCTAssertNil(capture.activeSnapSession)
        XCTAssertEqual(settings.lastCaptureSelection, .area(rect: rect, screenID: screen.displayID))
        let data = try XCTUnwrap(board.data(forType: .png))
        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(image.pixelsWide, Int(rect.width))
        XCTAssertEqual(image.pixelsHigh, Int(rect.height))
        let copied = board.changeCount
        next.onAreaSelected?(rect, screen)
        XCTAssertEqual(board.changeCount, copied)
        await fulfillment(of: [ended], timeout: 1)
        for _ in 0..<200 where history.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        history.loadEntries()
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries.first?.imageWidth, image.pixelsWide)
        XCTAssertEqual(history.entries.first?.imageHeight, image.pixelsHigh)
    }

    func testQuickScreenshotCopiesClickedWindowOrPointerDisplayAndRespectsClipboardFormat() async throws {
        let (capture, settings, board) = try makeQuickCapture()
        settings.screenshotClipboardFormat = .tiff
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let frame = try frozenFrame(for: screen)
        capture.captureDisplay = { _ in frame }
        capture.captureAllInOne()
        let window = try await overlay(for: .screenshot, screen: screen)
        let bounds = CGDisplayBounds(screen.displayID)
        window.setWindowSnapCandidates([WindowInfo(
            id: 88, title: "Window", appName: "Example",
            frame: CGRect(x: bounds.minX - 60, y: bounds.maxY - 310, width: 360, height: 240)
        )])
        let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
        let click = CGPoint(x: 80, y: 90)
        view.mouseDown(with: try mouse(.leftMouseDown, at: click, in: window))
        view.mouseUp(with: try mouse(.leftMouseUp, at: click, in: window))
        XCTAssertFalse(capture.isCaptureSelectionActive)
        let image = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: .tiff))))
        XCTAssertEqual(image.pixelsWide, 300)
        XCTAssertEqual(image.pixelsHigh, 240)
        XCTAssertFalse(capture.hasQuickAccess)

        capture.captureAllInOne()
        let full = try await overlay(for: .screenshot, screen: screen)
        XCTAssertNil(full.handleLocalKeyEvent(try key(3, in: full)))
        XCTAssertFalse(capture.isCaptureSelectionActive)
        let display = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: .tiff))))
        XCTAssertEqual(display.pixelsWide, frame.width)
        XCTAssertEqual(display.pixelsHigh, frame.height)
        XCTAssertEqual(capture.lastCaptureResult?.displayID, screen.displayID)
    }

    func testQuickScreenshotFixedPresetHonorsCommandOnPressAndCancelDoesNotCopy() async throws {
        let (capture, settings, board) = try makeQuickCapture()
        settings.capturePresetsEnabled = true
        settings.capturePreset = .fixedSize(width: 160, height: 120, name: nil)
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let frame = try frozenFrame(for: screen)
        capture.captureDisplay = { _ in frame }
        let original = board.changeCount
        let point = CGPoint(x: 250, y: 170)
        capture.captureAllInOne()
        let first = try await overlay(for: .screenshot, screen: screen)
        let view = try XCTUnwrap(first.contentView as? CaptureOverlayView)
        view.mouseDown(with: try mouse(.leftMouseDown, at: point, in: first, flags: .command))
        try XCTUnwrap(capture.allInOneToolbarWindow).perform(.cancel)
        XCTAssertEqual(board.changeCount, original)
        XCTAssertNil(capture.lastCaptureResult)
        capture.captureAllInOne()
        let next = try await overlay(for: .screenshot, screen: screen)
        let selection = try XCTUnwrap(next.contentView as? CaptureOverlayView)
        selection.mouseDown(with: try mouse(.leftMouseDown, at: point, in: next))
        XCTAssertFalse(capture.isCaptureSelectionActive)
        XCTAssertEqual(capture.lastCaptureResult?.image.width, 160)
        XCTAssertEqual(capture.lastCaptureResult?.image.height, 120)
        XCTAssertNotNil(board.data(forType: .png))
    }

    func testQuickScreenshotWithoutFrozenImageCopiesLiveAreaAndIgnoresCancelledOverlay() async throws {
        let (capture, settings, board) = try makeQuickCapture()
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let id = screen.displayID
        let rect = CGRect(x: 40, y: 50, width: 240, height: 160)
        let expected = CGRect(x: 40, y: screen.frame.height - 210, width: 240, height: 160)
        let image = try XCTUnwrap(frozenFrame(for: screen).cropping(to: expected))
        settings.screenshotShowsCursor = true
        capture.captureDisplay = { _ in nil }
        capture.captureLiveArea = { area, display, cursor in
            XCTAssertEqual(area, expected)
            XCTAssertEqual(display, id)
            XCTAssertTrue(cursor)
            return CaptureResult(image: image, mode: .area, captureRect: area, displayID: display)
        }
        capture.captureAllInOne()
        let cancelled = try await overlay(for: .screenshot, screen: screen)
        cancelled.onCancelled?()
        capture.captureAllInOne()
        let current = try await overlay(for: .screenshot, screen: screen)
        cancelled.onAreaSelected?(rect, screen)
        XCTAssertNil(settings.lastCaptureSelection)
        XCTAssertTrue(current.isVisible)
        current.onAreaSelected?(rect, screen)
        XCTAssertFalse(capture.isCaptureSelectionActive)
        XCTAssertEqual(capture.pendingAction, .default)
        for _ in 0..<100 where capture.lastCaptureResult == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(capture.lastCaptureResult?.captureRect, expected)
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertFalse(capture.hasQuickAccess)
    }

    func testSmartScreenshotFullScreenKeepsFrozenFrameAndBlocksRecordingUntilCancelled() async throws {
        let settings = try makeSettings()
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings)
        capture.recordingCoordinator = recording
        recording.captureCoordinator = capture
        let image = try frozenFrame(for: screen)
        capture.captureDisplay = { _ in image }
        capture.captureAllInOne()
        recording.startRecordingFlow()
        XCTAssertFalse(recording.isPreparingRecording)
        let window = try await overlay(for: .screenshot, screen: screen)
        defer {
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
        }
        capture.captureDisplay = { _ in XCTFail("Selecting a display or reselecting should keep the frozen frame"); return nil }
        XCTAssertNil(window.handleLocalKeyEvent(try key(3, in: window)))
        let toolbar = try XCTUnwrap(capture.allInOneToolbarWindow)
        let source = try XCTUnwrap(toolbar.annotationOverlay?.session?.sourceImage)
        XCTAssertEqual(source.width, image.width)
        XCTAssertEqual(source.height, image.height)
        XCTAssertEqual(toolbar.screen.displayID, screen.displayID)
        XCTAssertTrue(capture.overlayWindows.isEmpty)
        XCTAssertTrue(capture.isCaptureSelectionActive)
        XCTAssertNotNil(toolbar.onSubtitles)
        XCTAssertNotNil(toolbar.onScrolling)
        toolbar.perform(.area)
        XCTAssertNil(capture.allInOneToolbarWindow)
        let reselected = try await overlay(for: .screenshot, screen: screen)
        let view = try XCTUnwrap(reselected.contentView as? CaptureOverlayView)
        XCTAssertTrue(view.frozenBackground === image)
        XCTAssertNil(reselected.handleLocalKeyEvent(try key(3, in: reselected)))
        let second = try XCTUnwrap(capture.allInOneToolbarWindow)
        XCTAssertFalse(second === toolbar)
        XCTAssertNotNil(second.annotationOverlay?.session)
        toolbar.perform(.cancel)
        XCTAssertTrue(capture.allInOneToolbarWindow === second)
        second.perform(.cancel)
        XCTAssertFalse(capture.isCaptureSelectionActive)
    }

    func testSnappingFollowsTheFrozenDesktopThroughEditingAndReselection() async throws {
        let settings = try makeSettings()
        settings.selectionSnapping = .windows
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let image = try frozenFrame(for: screen)
        let capture = CaptureCoordinator(settings: settings)
        capture.captureDisplay = { _ in image }
        defer {
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
        }

        func selectEdge(in window: CaptureOverlayWindow) throws -> CaptureOverlayView {
            let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
            view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 320, y: 110), in: window))
            // Approach the physical edge, then back off three points while still dragging.
            view.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 0, y: 410), in: window))
            view.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 3, y: 410), in: window))
            return view
        }

        capture.captureAllInOne()
        let window = try await overlay(for: .screenshot, screen: screen)
        let session = try XCTUnwrap(capture.activeSnapSession)
        let initial = try selectEdge(in: window)
        XCTAssertEqual(initial.selectionRect.minX, 0)
        XCTAssertTrue(initial.snapGuides.sides.contains(.minXEdge))
        initial.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 3, y: 410), in: window))
        let toolbar = try XCTUnwrap(capture.allInOneToolbarWindow)
        let editor = try XCTUnwrap(toolbar.selectionOverlayView)
        XCTAssertEqual(toolbar.annotationOverlay?.session?.sourceImage.width, 320)
        XCTAssertNotNil(editor.snapSource?.field)
        settings.selectionSnapping = .off
        toolbar.perform(.area)
        let next = try await overlay(for: .screenshot, screen: screen)
        XCTAssertTrue(capture.activeSnapSession === session)
        XCTAssertEqual(try selectEdge(in: next).selectionRect.minX, 0)

        session.updateLayout(.init(bounds: [:], scales: [:]))
        XCTAssertFalse(capture.isCaptureSelectionActive)
        XCTAssertTrue(capture.overlayWindows.isEmpty)
        XCTAssertNil(capture.activeSnapSession)
        capture.captureAllInOne()
        let disabledWindow = try await overlay(for: .screenshot, screen: screen)
        let disabled = try selectEdge(in: disabledWindow)
        XCTAssertNil(disabled.snapSource?.field)
        XCTAssertTrue(disabled.snapGuides.sides.isEmpty)
        XCTAssertEqual(disabled.selectionRect.minX, 3)
    }

    func testLayoutChangeEndsAnEditorDragWithoutClosingTheDocument() async throws {
        let settings = try makeSettings()
        settings.selectionSnapping = .windows
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let image = try frozenFrame(for: screen)
        let capture = CaptureCoordinator(settings: settings)
        capture.captureDisplay = { _ in image }
        defer {
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
        }
        capture.captureAllInOne()
        let window = try await overlay(for: .screenshot, screen: screen)
        let session = try XCTUnwrap(capture.activeSnapSession)
        window.onAreaSelected?(CGRect(x: 100, y: 100, width: 300, height: 200), screen)
        let toolbar = try XCTUnwrap(capture.allInOneToolbarWindow)
        let editor = try XCTUnwrap(toolbar.selectionOverlayView)
        let document = try XCTUnwrap(toolbar.annotationOverlay?.annotationDocument)
        let panel = try XCTUnwrap(editor.window)
        editor.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 100, y: 200), in: panel))
        editor.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 0, y: 200), in: panel))
        XCTAssertTrue(editor.snapGuides.sides.contains(.minXEdge))
        session.updateLayout(.init(bounds: [:], scales: [:]))
        XCTAssertTrue(capture.allInOneToolbarWindow === toolbar)
        XCTAssertTrue(toolbar.annotationOverlay?.annotationDocument === document)
        XCTAssertEqual(toolbar.annotationOverlay?.session?.sourceImage.width, 400)
        XCTAssertNil(editor.snapSource?.field)
        XCTAssertTrue(editor.snapGuides.sides.isEmpty)
        editor.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 15, y: 200), in: panel))
        XCTAssertEqual(editor.selectionRect.minX, 0)
    }

    func testSmartRecordingTracksClickedWindowAndDragUsesDisplayCoordinates() async throws {
        let settings = try makeSettings()
        settings.quickScreenshot = true
        settings.recordingSelectsWindow = true
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let bounds = CGDisplayBounds(screen.displayID)
        let candidate = WindowInfo(
            id: 88, title: "Example", appName: "App",
            frame: CGRect(x: bounds.minX + 20, y: bounds.maxY - 360, width: 450, height: 300)
        )
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings)
        capture.recordingCoordinator = recording
        recording.captureCoordinator = capture
        for drag in [false, true] {
            recording.startRecordingFlow()
            recording.startRecordingFlow()
            capture.captureAllInOne()
            XCTAssertTrue(recording.blocksAgentCapture)
            XCTAssertFalse(capture.isCaptureSelectionActive)
            let window = try await overlay(for: .recording, screen: screen)
            defer { if window.isVisible { window.onCancelled?() } }
            guard case .area = window.selectionMode else { return XCTFail("Smart selection must allow click and drag") }
            window.setWindowSnapCandidates([candidate])
            let view = try XCTUnwrap(window.contentView as? CaptureOverlayView)
            let start = CGPoint(x: 80, y: 90)
            let end = drag ? CGPoint(x: 300, y: 210) : start
            view.mouseDown(with: try mouse(.leftMouseDown, at: start, in: window))
            if drag { view.mouseDragged(with: try mouse(.leftMouseDragged, at: end, in: window)) }
            view.mouseUp(with: try mouse(.leftMouseUp, at: end, in: window))
            if drag {
                let rect = CGRect(x: 80, y: screen.frame.height - 210, width: 220, height: 120)
                XCTAssertEqual(recording.selectedTarget, .displayArea(displayID: screen.displayID, rect: rect))
            } else {
                XCTAssertEqual(recording.selectedTarget, .window(windowID: candidate.id))
                XCTAssertNil(settings.lastRecordingArea)
            }
            XCTAssertTrue(recording.isPreparingRecording)
            XCTAssertFalse(recording.canAcceptCaptureSelection)
            XCTAssertFalse(recording.isRecording)
            try cancelRecordingSetup()
            XCTAssertNil(recording.selectedTarget)
            XCTAssertFalse(recording.blocksAgentCapture)
            XCTAssertTrue(recording.canAcceptCaptureSelection)
        }
    }

    func testLiveFallbackCanHandOffCurrentSelectionToRecordingAndIgnoresStaleEvents() async throws {
        let settings = try makeSettings()
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings)
        capture.recordingCoordinator = recording
        recording.captureCoordinator = capture
        capture.captureDisplay = { _ in nil }
        capture.captureAllInOne()
        defer {
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
        }
        let old = try await overlay(for: .screenshot, screen: screen)
        old.onCancelled?()
        XCTAssertFalse(capture.isCaptureSelectionActive)
        capture.captureAllInOne()
        let current = try await overlay(for: .screenshot, screen: screen)
        old.onCancelled?()
        old.onAreaSelected?(screen.frame, screen)
        XCTAssertTrue(current.isVisible)
        XCTAssertNil(capture.allInOneToolbarWindow)
        let rect = CGRect(x: 50, y: 100, width: 320, height: 180)
        current.onAreaSelected?(rect, screen)
        let toolbar = try XCTUnwrap(capture.allInOneToolbarWindow)
        toolbar.perform(.recording)
        XCTAssertFalse(capture.isCaptureSelectionActive)
        let expected = CGRect(x: 50, y: screen.frame.height - 280, width: 320, height: 180)
        XCTAssertEqual(recording.selectedTarget, .displayArea(displayID: screen.displayID, rect: expected))
        try cancelRecordingSetup()
        XCTAssertFalse(recording.isPreparingRecording)
    }

    func testRecordingFullScreenPreservesLastAreaAndIgnoresPreviousOverlay() async throws {
        let settings = try makeSettings()
        let screen = try XCTUnwrap(CaptureOverlayWindow.screenUnderPointer)
        let rect = CGRect(x: 55, y: 110, width: 320, height: 175)
        settings.lastRecordingArea = .area(rect: rect, screenID: screen.displayID)
        let recording = RecordingCoordinator(settings: settings)
        recording.startRecordingFlow()
        let old = try await overlay(for: .recording, screen: screen)
        old.onCancelled?()
        recording.startRecordingFlow()
        let current = try await overlay(for: .recording, screen: screen)
        defer { current.onCancelled?() }
        old.onShortcutAction?(.reuseLastArea)
        old.onCancelled?()
        XCTAssertTrue(current.isVisible)
        XCTAssertNil(recording.selectedTarget)
        XCTAssertNil(current.handleLocalKeyEvent(try key(3, in: current)))
        let full = CGRect(origin: .zero, size: screen.frame.size)
        XCTAssertEqual(recording.selectedTarget, .displayArea(displayID: screen.displayID, rect: full))
        try cancelRecordingSetup()
        settings.rememberLastRecordingArea = true
        recording.startRecordingFlow()
        for _ in 0..<100 {
            if recording.selectedTarget != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let expected = CGRect(x: 55, y: screen.frame.height - 285, width: 320, height: 175)
        XCTAssertEqual(recording.selectedTarget, .displayArea(displayID: screen.displayID, rect: expected))
        try cancelRecordingSetup()
        XCTAssertFalse(recording.isPreparingRecording)
    }

    private func cancelRecordingSetup() throws {
        let toolbar = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingToolbarWindow }.first { $0.isVisible })
        toolbar.keyDown(with: try key(53, in: toolbar))
    }

    private func frozenFrame(for screen: NSScreen) throws -> CGImage {
        try XCTUnwrap(CGContext(
            data: nil, width: Int(screen.frame.width), height: Int(screen.frame.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
    }

    private func makeQuickCapture() throws -> (CaptureCoordinator, AppSettings, NSPasteboard) {
        let settings = try makeSettings()
        settings.quickScreenshot = true
        settings.playShutterSound = false
        let board = NSPasteboard.withUniqueName()
        let capture = CaptureCoordinator(settings: settings, capturePasteboard: board)
        addTeardownBlock { @MainActor in
            capture.overlayWindows.first?.onCancelled?()
            capture.dismissAllInOneForTesting()
            board.releaseGlobally()
        }
        return (capture, settings, board)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "SmartCaptureTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeSettings() throws -> AppSettings {
        let settings = AppSettings(defaults: try makeDefaults())
        settings.rememberLastRecordingArea = false
        settings.capturePresetsEnabled = false
        return settings
    }

    private func overlay(for kind: SmartSelection, screen: NSScreen) async throws -> CaptureOverlayWindow {
        func current() -> CaptureOverlayWindow? {
            NSApp.windows.compactMap { $0 as? CaptureOverlayWindow }.first {
                $0.isVisible && $0.screen?.displayID == screen.displayID
                    && ($0.contentView as? CaptureOverlayView)?.smartSelection == kind
            }
        }
        for _ in 0..<100 {
            if let overlay = current() { return overlay }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(current(), "Expected the smart selection overlay")
    }

    private func mouse(
        _ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow, flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: flags, timestamp: 1,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    private func key(_ code: UInt16, in window: NSWindow, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: code
        ))
    }
}
