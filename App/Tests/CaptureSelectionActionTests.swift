import KeyboardShortcuts
import CaptureKit
import SharedKit
import AppKit
@testable import ShareKit
import XCTest
@testable import Capso

@MainActor
final class CaptureSelectionActionTests: XCTestCase {
    private final class ScrollSource: ScrollingCapture {
        nonisolated var currentMergedImage: CGImage? { nil }
        private(set) var starts = 0
        private(set) var stops = 0
        var finish: (@Sendable (CGImage?) -> Void)?

        func start(
            onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
            onComplete: @escaping @Sendable (CGImage?) -> Void
        ) {
            starts += 1
            finish = onComplete
        }

        func stop() { stops += 1 }
    }

    private func makeCoordinator() throws -> (CaptureCoordinator, CGImage) {
        let suite = "CaptureSelectionActionTests.\(UUID())"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.screenshotShowPreview = false
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = false
        settings.cloudShareAutoUploadEnabled = false
        settings.playShutterSound = false
        settings.openEditorAfterCapture = false
        let owner = CaptureCoordinator(settings: settings)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        owner.captureDisplay = { _ in image }
        return (owner, image)
    }

    private func selection(in owner: CaptureCoordinator) async throws -> CaptureOverlayWindow {
        for _ in 0..<100 where owner.overlayWindows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(owner.overlayWindows.first)
    }

    func testCancelShareAndColorPickerNeverUploadTheNextFullscreenOrScrollingCapture() async throws {
        let (owner, image) = try makeCoordinator()
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 100, y: 100, width: 320, height: 180)
        let cloud = DelayedUploadDestination()
        let board = NSPasteboard.withUniqueName()
        owner.shareCoordinator = ShareCoordinator(pasteboard: board, destination: cloud)
        let source = ScrollSource()
        owner.makeScrollCapture = { _ in source }
        defer {
            owner.overlayWindows.first?.onCancelled?()
            owner.scrollCaptureOverlay?.onCancel?()
            cloud.releaseAll()
            board.releaseGlobally()
        }
        owner.captureAreaAndShare()
        try await selection(in: owner).onCancelled?()
        XCTAssertEqual(owner.pendingAction, .default)
        owner.captureFullscreen()
        XCTAssertEqual(owner.lastCaptureResult?.mode, .fullscreen)

        owner.captureAreaAndShare()
        try await selection(in: owner).onColorPicked?("#FF0000", .red)
        XCTAssertEqual(owner.pendingAction, .default)
        owner.captureScrolling()
        try await selection(in: owner).onAreaSelected?(rect, screen)
        let overlay = try XCTUnwrap(owner.scrollCaptureOverlay)
        overlay.onStart?()
        overlay.onDone?()
        source.finish?(image)
        try await cloud.waitFor("scroll result") { owner.lastCaptureResult?.mode == .scrolling }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(cloud.keys.isEmpty)
        XCTAssertNil(board.string(forType: .string))

        owner.captureAreaAndShare()
        try await selection(in: owner).onAreaSelected?(rect, screen)
        try await cloud.waitFor("explicit share") { !cloud.keys.isEmpty }
        XCTAssertEqual(cloud.keys.count, 1)
        XCTAssertEqual(owner.pendingAction, .default)
    }

    func testScrollControlsOwnOneCaptureUntilCancellationAndIgnoreLateFrames() async throws {
        let (owner, image) = try makeCoordinator()
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: 100, y: 100, width: 320, height: 180)
        let source = ScrollSource()
        owner.makeScrollCapture = { _ in source }
        defer {
            owner.dismissAllInOneForTesting()
            owner.scrollCaptureOverlay?.onCancel?()
            owner.overlayWindows.first?.onCancelled?()
        }
        owner.showAllInOneToolbarForTesting(selectionRect: rect, screen: screen, frozenImage: nil)
        owner.allInOneToolbarWindow?.perform(.scrolling)
        let controls = try XCTUnwrap(owner.scrollCaptureOverlay)
        XCTAssertTrue(owner.isCaptureSelectionActive)
        XCTAssertTrue(owner.blocksAgentCapture)
        let start = try XCTUnwrap(controls.onStart)
        start()
        start()
        XCTAssertEqual(source.starts, 1)
        owner.captureScrolling()
        owner.captureArea()
        owner.captureFullscreen()
        XCTAssertNil(owner.lastCaptureResult)
        controls.onCancel?()
        XCTAssertFalse(owner.isCaptureSelectionActive)
        XCTAssertFalse(owner.blocksAgentCapture)
        XCTAssertNil(controls.onStart)
        XCTAssertNil(controls.onCancel)
        XCTAssertEqual(source.stops, 1)
        source.finish?(image)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(owner.overlayWindows.isEmpty)
        XCTAssertNil(owner.lastCaptureResult)
        XCTAssertNil(owner.scrollCaptureOverlay)
    }

    func testSwapCaptureShortcutsPreservesBothKeysAndSupportsAnEmptyBinding() {
        let area = KeyboardShortcuts.Name("testArea-\(UUID())")
        let all = KeyboardShortcuts.Name("testAll-\(UUID())")
        defer {
            KeyboardShortcuts.setShortcut(nil, for: area)
            KeyboardShortcuts.setShortcut(nil, for: all)
        }
        let four = KeyboardShortcuts.Shortcut(.four, modifiers: [.command, .shift])
        let five = KeyboardShortcuts.Shortcut(.five, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(four, for: area)
        KeyboardShortcuts.setShortcut(five, for: all)
        ShortcutSettingsView.swapShortcuts(all, area)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: all), four)
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: area), five)

        KeyboardShortcuts.setShortcut(nil, for: area)
        ShortcutSettingsView.swapShortcuts(all, area)
        XCTAssertNil(KeyboardShortcuts.getShortcut(for: all))
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: area), four)
    }

    func testRejectedAreaShortcutsPreserveTheActiveCaptureAction() throws {
        let actions: [CaptureCoordinator.PostCaptureAction] = [.default, .clipboard, .annotate, .pin, .share]

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for activeAction in actions {
            for rejectedAction in actions {
                let suiteName = "CaptureSelectionActionTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
                coordinator.shareCoordinator = ShareCoordinator(pasteboard: board, destination: UnusedShareDestination())

                // Stay on the main actor without yielding: the selection start is
                // pending, and no real screen capture or selection UI is needed.
                start(activeAction, on: coordinator)
                XCTAssertTrue(coordinator.isCaptureSelectionActive)
                XCTAssertEqual(coordinator.pendingAction, activeAction)

                start(rejectedAction, on: coordinator)
                XCTAssertTrue(coordinator.isCaptureSelectionActive)
                XCTAssertEqual(
                    coordinator.pendingAction,
                    activeAction,
                    "Rejected \(rejectedAction) must preserve active \(activeAction)"
                )
            }
        }
    }

    private func start(_ action: CaptureCoordinator.PostCaptureAction, on coordinator: CaptureCoordinator) {
        switch action {
        case .default: coordinator.captureArea()
        case .clipboard: coordinator.captureAreaToClipboard()
        case .annotate: coordinator.captureAreaAndAnnotate()
        case .pin: coordinator.captureAreaAndPin()
        case .share: coordinator.captureAreaAndShare()
        default: XCTFail("Unsupported area shortcut: \(action)")
        }
    }
}

private struct UnusedShareDestination: ShareDestination {
    func publicURL(for key: String) -> URL? {
        URL(string: "https://example.invalid")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        throw URLError(.unsupportedURL)
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
