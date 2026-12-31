import AppKit
import KeyboardShortcuts
import SubtitleKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class ScreenSubtitleTests: XCTestCase {
    private let selection = CGRect(x: 80, y: 120, width: 400, height: 240)

    private func makeController() async throws -> SubtitleCaptureController {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let frame = try XCTUnwrap(context.makeImage())
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        return SubtitleCaptureController(session: session)
    }

    private func key(_ code: UInt16, down: Bool = true, repeating: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code
        ))
    }

    func testReturnStartsOnceThenBelongsToThePlayerAndEscapeRestoresTheStrip() async throws {
        let editor = try await makeController()
        let overlay = ScreenSubtitleOverlay(
            controller: editor, selection: selection, screen: try XCTUnwrap(NSScreen.main),
            shortcutEvents: { AsyncStream { $0.finish() } }
        )
        defer { overlay.close() }
        overlay.show()
        XCTAssertTrue(overlay.handleKey(try key(36)))
        XCTAssertTrue(overlay.handleKey(try key(36, repeating: true)))
        XCTAssertTrue(overlay.handleKey(try key(36, down: false)))
        XCTAssertFalse(overlay.handleKey(try key(36)))
        XCTAssertFalse(overlay.bandIsInteractive)
        overlay.model.adjustBand()
        let original = editor.session.band
        editor.session.band = original.dragged(from: 95, to: 60, previewHeight: 120)
        XCTAssertNotEqual(editor.session.band, original)
        XCTAssertTrue(overlay.handleKey(try key(53)))
        XCTAssertEqual(editor.session.band, original)
        XCTAssertFalse(overlay.bandIsInteractive)
        overlay.model.adjustBand()
        let changed = original.dragged(from: 95, to: 60, previewHeight: 120)
        editor.session.band = changed
        XCTAssertTrue(overlay.handleKey(try key(76)))
        XCTAssertEqual(editor.session.band, changed)
        XCTAssertFalse(overlay.bandIsInteractive)
    }

    func testOverlayLeavesOtherWindowsKeyboardEventsAlone() async throws {
        let editor = try await makeController()
        let overlay = ScreenSubtitleOverlay(controller: editor, selection: selection, screen: try XCTUnwrap(NSScreen.main))
        defer { overlay.close() }
        overlay.show()
        let other = NSWindow(contentRect: selection, styleMask: .titled, backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        for code: UInt16 in [36, 53] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: other.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            ))
            XCTAssertFalse(overlay.handleKey(event))
        }
        XCTAssertEqual(overlay.model.phase, .ready)
        XCTAssertEqual(editor.activity, .idle)
    }

    func testAppendShortcutIsScopedToManualPlaybackAndIgnoresHeldKeys() async throws {
        let editor = try await makeController()
        var events: [AsyncStream<KeyboardShortcuts.EventType>.Continuation] = []
        let overlay = ScreenSubtitleOverlay(
            controller: editor, selection: selection, screen: try XCTUnwrap(NSScreen.main)
        ) {
            AsyncStream { events.append($0) }
        }
        defer { overlay.close() }
        overlay.show()
        XCTAssertTrue(events.isEmpty)
        overlay.model.start()
        let first = try XCTUnwrap(events.first)
        first.yield(.keyDown)
        try await waitForStrips(1, editor: editor)
        first.yield(.keyDown)
        first.yield(.keyUp)
        first.yield(.keyDown)
        try await waitForStrips(2, editor: editor)
        overlay.model.adjustBand()
        first.yield(.keyUp)
        first.yield(.keyDown)
        overlay.model.applyBand()
        XCTAssertEqual(events.count, 2)
        let second = try XCTUnwrap(events.last)
        second.yield(.keyDown)
        try await waitForStrips(3, editor: editor)
        overlay.model.cancel()
        XCTAssertTrue(editor.isConfirmingDiscard)
        XCTAssertFalse(overlay.model.usesAppendShortcut)
        overlay.model.cancel()
        XCTAssertEqual(events.count, 3)
        let third = try XCTUnwrap(events.last)
        third.yield(.keyDown)
        overlay.close()
        await Task.yield()
        await editor.operation?.value
        XCTAssertEqual(editor.session.stack.strips.count, 3)
        XCTAssertFalse(overlay.previewIsVisible)
    }

    private func waitForStrips(_ count: Int, editor: SubtitleCaptureController) async throws {
        let timeout = ContinuousClock.now + .seconds(3)
        while editor.session.stack.strips.count < count, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        await editor.operation?.value
        XCTAssertEqual(editor.session.stack.strips.count, count)
    }

    func testChoosingAndCancellingPNGRestoresControlsAndPreview() async throws {
        let editor = try await makeController()
        let overlay = ScreenSubtitleOverlay(
            controller: editor, selection: selection, screen: try XCTUnwrap(NSScreen.main),
            shortcutEvents: { AsyncStream { $0.finish() } }
        )
        defer { overlay.close() }
        overlay.show()
        if !overlay.previewIsVisible { overlay.model.togglePreview() }
        var choose: (@MainActor () -> Void)?
        editor.savePanelPresentation = SavePanelPresentation(schedule: { choose = $0 }, chooseURL: { _ in nil })
        overlay.model.savePNG()
        XCTAssertFalse(overlay.handleKey(try key(53)))
        XCTAssertFalse(overlay.bandIsInteractive)
        XCTAssertFalse(overlay.previewIsVisible)
        XCTAssertEqual(editor.activity, .choosingFile)
        try XCTUnwrap(choose)()
        XCTAssertTrue(overlay.bandIsInteractive)
        XCTAssertTrue(overlay.previewIsVisible)
        XCTAssertEqual(editor.activity, .idle)
    }

    func testReadyManualAndAutomaticModesRespectPauseAndDiscard() async throws {
        let editor = try await makeController()
        let model = ScreenSubtitleModel(controller: editor, previewVisible: true)
        model.setMode(.automatic)
        XCTAssertEqual(editor.activity, .idle)
        model.start()
        XCTAssertEqual(editor.activity, .scanning)
        XCTAssertFalse(model.usesAppendShortcut)
        model.adjustBand()
        XCTAssertFalse(model.editingBand)
        editor.capture()
        XCTAssertEqual(editor.activity, .idle)
        model.adjustBand()
        XCTAssertTrue(model.editingBand)
        model.applyBand()
        model.setMode(.manual)
        XCTAssertTrue(model.usesAppendShortcut)
        model.setMode(.automatic)
        XCTAssertEqual(editor.activity, .scanning)
        model.setMode(.manual)
        XCTAssertEqual(editor.activity, .idle)
        editor.capture()
        await editor.operation?.value
        XCTAssertEqual(editor.session.stack.strips.count, 1)
        model.cancel()
        XCTAssertTrue(editor.isConfirmingDiscard)
        editor.confirmDiscard()
        XCTAssertEqual(editor.activity, .closed)
    }

    func testNarrowScrollingControlsKeepPreviewAndCaptureActionsAccessible() throws {
        let model = ScrollCaptureViewModel()
        let bar = CGRect(x: 100, y: 100, width: 304, height: 44)
        let panel = NSPanel(contentRect: bar, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { panel.orderOut(nil) }
        var actions: [String] = []
        var outputs: [ScrollCaptureOutput] = []
        panel.installSubtitleContent(NSHostingView(rootView: ScrollCaptureControlsView(
            viewModel: model,
            onStart: {
                actions.append("start")
                model.isCapturing = true
            },
            onCancel: { actions.append("cancel") },
            onFinish: { outputs.append($0) }
        )))
        panel.orderFrontRegardless()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        func click(x: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: bar.height / 2), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )))
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        try click(x: bar.width - 24)
        XCTAssertTrue(model.isCapturing)
        model.currentHeight = 30_000
        model.frameCount = 404
        try click(x: 60)
        XCTAssertTrue(model.previewVisible)
        try click(x: 60)
        XCTAssertFalse(model.previewVisible)
        try click(x: bar.width - 96)
        try click(x: bar.width - 60)
        try click(x: bar.width - 24)
        try click(x: 24)
        XCTAssertEqual(actions, ["start", "cancel"])
        XCTAssertEqual(outputs, [.copy, .savePNG, .done])
    }

    func testControlsAndPreviewStayOnTheSelectedDisplay() {
        let display = CGRect(x: -1440, y: -300, width: 1440, height: 870)
        let center = CGRect(x: -1020, y: -160, width: 600, height: 620)
        let right = CGRect(x: -960, y: -160, width: 900, height: 620)
        func check(_ layout: LongCaptureLayout, on screen: CGRect) {
            XCTAssertTrue(screen.contains(layout.preview))
            XCTAssertTrue(screen.contains(layout.controls))
            XCTAssertFalse(layout.preview.intersects(layout.controls))
        }
        for mode in [LongCaptureLayout.Mode.scrolling, .subtitles] {
            let preferred = LongCaptureLayout(selection: center, visibleFrame: display, mode: mode)
            XCTAssertTrue(preferred.previewOutside)
            XCTAssertGreaterThan(preferred.preview.minX, center.maxX)
            XCTAssertLessThan(preferred.controls.maxY, center.minY)
            XCTAssertEqual(preferred.controls.height, 44)
            check(preferred, on: display)

            let fallback = LongCaptureLayout(selection: right, visibleFrame: display, mode: mode)
            XCTAssertTrue(fallback.previewOutside)
            XCTAssertLessThan(fallback.preview.maxX, right.minX)
            check(fallback, on: display)

            for screen in [display, CGRect(x: 1440, y: -100, width: 320, height: 360)] {
                let full = LongCaptureLayout(selection: screen, visibleFrame: screen, mode: mode)
                XCTAssertFalse(full.previewOutside)
                XCTAssertGreaterThan(full.controls.minY, screen.midY)
                check(full, on: screen)
            }
        }
        let warning = LongCaptureLayout(
            selection: display, visibleFrame: display, mode: .subtitles, error: String(repeating: "Long error message ", count: 1000)
        )
        check(warning, on: display)
    }
}
