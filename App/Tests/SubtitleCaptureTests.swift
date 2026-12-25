import AppKit
import AVFoundation
import CaptureKit
import ImageIO
import Observation
import SharedKit
import ShareKit
import XCTest
@testable import Capso

@MainActor
final class SubtitleCaptureTests: XCTestCase {
    private func openMovie(_ movie: URL, on coordinator: CaptureCoordinator) async throws -> SubtitleCaptureController {
        coordinator.openPanelURLsProvider = { [movie] }
        coordinator.openSubtitleVideo()
        let deadline = Date(timeIntervalSinceNow: 3)
        while coordinator.subtitleController == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(coordinator.subtitleController)
    }

    func testFailedAutoSaveKeepsEditorOpenAndAllowsPNGRetry() async throws {
        let movie = try EditorVideoFixture.make()
        let png = movie.deletingPathExtension().appendingPathExtension("png")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: movie)
            try? FileManager.default.removeItem(at: png)
            defaults.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults)
        settings.screenshotShowPreview = false
        settings.screenshotAutoSave = true
        settings.playShutterSound = false
        settings.setExportLocation(movie) // A regular file cannot be a destination directory.
        let coordinator = CaptureCoordinator(settings: settings, capturePasteboard: NSPasteboard.withUniqueName())
        let editor = try await openMovie(movie, on: coordinator)
        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleController === editor)
        XCTAssertNotNil(editor.message)
        XCTAssertEqual(editor.session.stack.strips.count, 1)

        editor.capture()
        await editor.operation?.value
        editor.finish(.done)
        await editor.operation?.value
        XCTAssertTrue(coordinator.subtitleController === editor)
        editor.finish(.png(png))
        await editor.operation?.value
        XCTAssertNil(coordinator.subtitleController)
        XCTAssertNil(coordinator.subtitleWindow)
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(file) as String?, "public.png")
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil))
        XCTAssertEqual(exported.width, 160)
        XCTAssertEqual(exported.height, 168)
    }

    func testAllInOneDoesNotAcceptAnotherRegionWhileEditingAMovie() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }
        let coordinator = CaptureCoordinator(settings: AppSettings())
        let editor = try await openMovie(movie, on: coordinator)
        defer { coordinator.dismissAllInOneForTesting() }
        let rect = CGRect(x: 100, y: 100, width: 240, height: 160)
        let busy = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: screen, frozenImage: nil
        ))
        XCTAssertNil(busy.onSubtitles)
        coordinator.dismissAllInOneForTesting()
        editor.cancel()
        let ready = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: rect, screen: screen, frozenImage: nil
        ))
        XCTAssertNotNil(ready.onSubtitles)
    }

    func testSavePanelReservesTheCompositionAndReleasesItAfterCancel() async throws {
        let frame = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let window = SubtitleCaptureController(session: session)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        var completions: [@MainActor () -> Void] = []
        var chosen: URL?
        window.savePanelPresentation = SavePanelPresentation(
            schedule: { completions.append($0) }, chooseURL: { _ in chosen }
        )
        var outputs: [Int] = []
        window.onOutput = { image, _ in outputs.append(image.height) }
        window.savePNG()
        window.capture()
        try XCTUnwrap(completions.first)()
        XCTAssertTrue(window.canCapture)
        XCTAssertTrue(outputs.isEmpty)
        window.capture()
        await window.operation?.value

        chosen = file
        window.savePNG()
        window.capture()
        window.seek(to: 1)
        window.finish(.done)
        try XCTUnwrap(completions.last)()
        await window.operation?.value
        XCTAssertEqual(outputs, [120])
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(saved, 0, nil)?.height, 120)
    }

    func testSteppingBackFromVideoEndCapturesThePreviousFrame() async throws {
        let black = makeFrame(0)
        let white = makeFrame(1)
        let source = SubtitleSource(duration: 1, frameInterval: 0.25) { $0 < 0.75 ? black : white }
        let session = try await SubtitleSession(source: source)
        try await session.seek(to: 1)
        let window = SubtitleCaptureController(session: session)
        window.stepFrame(by: -1)
        await window.operation?.value
        window.capture()
        await window.operation?.value
        XCTAssertEqual(session.position, 0.5)
        let strip = try XCTUnwrap(session.stack.strips.last)
        XCTAssertEqual(NSBitmapImageRep(cgImage: strip.image).colorAt(x: 0, y: 0)?.redComponent, 0)
    }

    func testPausingPlaybackOrCancellingSavePreservesDeletedManualCueWhenScanning() async throws {
        let movie = try EditorVideoFixture.make(frames: [(0, 0), (1, 128), (2, 128), (3, 255)], timescale: 1)
        defer { try? FileManager.default.removeItem(at: movie) }
        for cancelSave in [false, true] {
            let session = try await SubtitleSession(source: .video(url: movie))
            let window = SubtitleCaptureController(session: session)
            let player = try XCTUnwrap(window.player)
            window.togglePlayback()
            // Hold the playhead on the second cue for both capture and pause.
            player.pause()
            await player.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
            window.capture()
            await window.operation?.value
            let captured = try XCTUnwrap(session.stack.strips.last)
            if cancelSave {
                window.savePanelPresentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { _ in nil })
                window.savePNG()
            } else {
                window.togglePlayback()
            }
            await window.operation?.value
            XCTAssertNil(window.playhead)
            XCTAssertEqual(session.position, 1, accuracy: 0.01)
            session.stack.remove(id: captured.id)
            try await session.scan { strip in
                let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: strip).colorAt(x: 5, y: 5))
                return pixel.redComponent < 0.2 ? "首句" : pixel.redComponent < 0.8 ? "已删除" : "下一句"
            }
            XCTAssertEqual(session.stack.strips.count, 1)
            let next = try XCTUnwrap(session.stack.strips.first)
            XCTAssertGreaterThan(try XCTUnwrap(NSBitmapImageRep(cgImage: next.image).colorAt(x: 5, y: 5)).redComponent, 0.8)
        }
    }

    private func makeFrame(_ shade: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        return context.makeImage()!
    }

    func testVariableRateMovieStepsToTheAdjacentSamplesInBothDirections() async throws {
        let movie = try EditorVideoFixture.make(
            frames: [(0, 0), (1, 255), (2, 32), (10, 0)], timescale: 10
        )
        defer { try? FileManager.default.removeItem(at: movie) }
        let session = try await SubtitleSession(source: .video(url: movie))
        let window = SubtitleCaptureController(session: session)
        for (step, target) in [(1, 0.1), (1, 0.2), (1, 1.0), (-1, 0.2), (-1, 0.1)] {
            window.stepFrame(by: step)
            await window.operation?.value
            XCTAssertNil(window.message)
            XCTAssertEqual(session.position, target, accuracy: 0.001)
        }
        let pixels = NSBitmapImageRep(cgImage: session.currentFrame)
        XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: 5, y: 5)).redComponent, 0.9)
    }

    func testMovieScanAfterManualCaptureSkipsTheLastStripAcrossABlank() async throws {
        // Luminance encodes a subtitle cue so this exercises real movie decoding
        // without making the assertion depend on a particular Vision model.
        let movie = try EditorVideoFixture.make(
            frames: [(0, 32), (1, 32), (2, 128), (3, 0), (4, 128), (5, 245)], timescale: 3
        )
        defer { try? FileManager.default.removeItem(at: movie) }
        let session = try await SubtitleSession(source: .video(url: movie))
        try await session.seek(to: 2.0 / 3)
        XCTAssertEqual(session.position, 2.0 / 3, accuracy: 0.001)
        try await session.append()
        try await session.scan { strip in
            let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: strip).colorAt(x: 5, y: 5))
            switch pixel.redComponent {
            case ..<0.05: return ""
            case ..<0.3: return "第一句"
            case ..<0.8: return "第二句"
            default: return "第三句"
            }
        }
        let image = NSBitmapImageRep(cgImage: try await session.render())
        XCTAssertEqual(image.pixelsHigh, 168)
        XCTAssertLessThan(try XCTUnwrap(image.colorAt(x: 5, y: 100)).redComponent, 0.3)
        XCTAssertEqual(try XCTUnwrap(image.colorAt(x: 5, y: 126)).redComponent, 0.5, accuracy: 0.15)
        XCTAssertGreaterThan(try XCTUnwrap(image.colorAt(x: 5, y: 150)).redComponent, 0.8)
    }

    func testVideoSubtitleControllerUsesAlignedInlineDiscardConfirmation() async throws {
        let frame = makeFrame(1)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let controller = SubtitleCaptureController(session: session)
        var closeCount = 0
        controller.onClose = { closeCount += 1 }

        try await session.append()
        XCTAssertEqual(session.stack.strips.count, 1)

        controller.requestCancel()
        XCTAssertTrue(controller.isConfirmingDiscard)
        XCTAssertEqual(closeCount, 0)
        XCTAssertFalse(controller.canCapture)

        controller.keepEditing()
        XCTAssertFalse(controller.isConfirmingDiscard)
        XCTAssertTrue(controller.canCapture)

        controller.requestCancel()
        controller.confirmDiscard()
        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(controller.isConfirmingDiscard)
    }

    func testSubtitleStripDeleteRequiresTwoStepConfirmationAndResetsOnContextChange() {
        var guardState = SubtitleStripDeleteConfirmation()
        let first = UUID()
        let second = UUID()

        // Direct confirmation without first requesting delete does nothing.
        XCTAssertNil(guardState.confirmDelete(id: first))
        XCTAssertFalse(guardState.isConfirming(first))

        // First tap arms confirmation for the selected strip only.
        guardState.requestDelete(id: first)
        XCTAssertTrue(guardState.isConfirming(first))
        XCTAssertFalse(guardState.isConfirming(second))
        XCTAssertNil(guardState.confirmDelete(id: second))

        // Changing selection or leaving editable mode disarms confirmation.
        guardState.sync(selection: second, editable: true)
        XCTAssertFalse(guardState.isConfirming(first))

        guardState.requestDelete(id: first)
        guardState.sync(selection: first, editable: false)
        XCTAssertFalse(guardState.isConfirming(first))

        guardState.requestDelete(id: first)
        guardState.cancel()
        XCTAssertFalse(guardState.isConfirming(first))

        // Second tap on the armed strip consumes and returns its ID once.
        guardState.requestDelete(id: first)
        XCTAssertEqual(guardState.confirmDelete(id: first), first)
        XCTAssertFalse(guardState.isConfirming(first))
        XCTAssertNil(guardState.confirmDelete(id: first))
    }

    func testSubtitleDragHintPlacementHandlesWrappedAndCrampedSelections() {
        // 1. Standard 1-line hint sits 8pt above the cyan strip when space allows.
        XCTAssertEqual(
            SubtitleDragHintPlacement.resolve(
                containerSize: CGSize(width: 600, height: 400),
                bandTop: 320,
                bandBottom: 400,
                hintHeight: 26
            ),
            .above(y: 286)
        )

        // 2. Wrapped 2-line hint (42pt) rejects 50pt top clearance (would overlap under old 44pt
        // hardcode) and flips 8pt below the strip when bottom clearance >= 42 + 16 = 58pt.
        XCTAssertEqual(
            SubtitleDragHintPlacement.resolve(
                containerSize: CGSize(width: 240, height: 150),
                bandTop: 50,
                bandBottom: 76,
                hintHeight: 42
            ),
            .below(y: 84)
        )

        // 3. Cramped 200×24 selection has neither above nor below clearance: suppress cleanly.
        XCTAssertNil(
            SubtitleDragHintPlacement.resolve(
                containerSize: CGSize(width: 200, height: 24),
                bandTop: 4,
                bandBottom: 20,
                hintHeight: 26
            )
        )

        // 4. Wrapped 2-line hint with insufficient clearance on both sides is suppressed.
        XCTAssertNil(
            SubtitleDragHintPlacement.resolve(
                containerSize: CGSize(width: 220, height: 120),
                bandTop: 50,
                bandBottom: 80,
                hintHeight: 42
            )
        )

        // 5. Overlays narrower than minimum width suppress the hint.
        XCTAssertNil(
            SubtitleDragHintPlacement.resolve(
                containerSize: CGSize(width: 150, height: 300),
                bandTop: 220,
                bandBottom: 280,
                hintHeight: 26
            )
        )
    }

    func testSubtitleCaptureWindowAppliesDarkStudioAppearanceToInternalPanel() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }

        let session = try await SubtitleSession(source: .video(url: movie))
        let window = SubtitleCaptureWindow(session: session)
        window.show(on: screen)
        defer { window.forceClose() }

        let panel = try XCTUnwrap(window.panel)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertEqual(panel.backgroundColor, CapsoPalette.nsStudioCanvas)
    }

    func testStackRevisionIncrementsMonotonicallyOnMutations() async throws {
        let frame = makeFrame(0.5)
        let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
        let controller = SubtitleCaptureController(session: session)

        XCTAssertEqual(controller.stackRevision, 0)
        XCTAssertEqual(controller.currentStackRevision, 0)

        controller.replaceFirstFrame()
        await controller.operation?.value
        XCTAssertEqual(controller.stackRevision, 1)

        controller.capture()
        await controller.operation?.value
        XCTAssertEqual(controller.stackRevision, 2)

        controller.capture()
        await controller.operation?.value
        XCTAssertEqual(controller.stackRevision, 3)

        let secondID = try XCTUnwrap(session.stack.strips.last?.id)
        controller.moveStrip(id: secondID, by: -1)
        XCTAssertEqual(controller.stackRevision, 4)

        controller.removeStrip(id: secondID)
        XCTAssertEqual(controller.stackRevision, 5)

        let remainingID = try XCTUnwrap(session.stack.strips.first?.id)
        session.stack.remove(id: remainingID)
        XCTAssertEqual(controller.currentStackRevision, 6)
        XCTAssertEqual(controller.syncStackRevision(), 6)
    }

    func testCommandUUploadReentrancyLockAndClosesWindowWhenRevisionUnchanged() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }

        let session = try await SubtitleSession(source: .video(url: movie))
        let controller = SubtitleCaptureController(session: session)
        let uploadGate = PendingSubtitleUpload()
        controller.onUpload = { _, _ in await uploadGate.run() }
        var closeCount = 0
        controller.onClose = { closeCount += 1 }

        let window = SubtitleCaptureWindow(controller: controller)
        window.show(on: screen)
        defer { window.forceClose() }
        let panel = try XCTUnwrap(window.panel)

        try pressCommandU(in: panel)
        try await waitUntil { uploadGate.count == 1 }
        XCTAssertTrue(controller.isUploading)
        XCTAssertFalse(controller.canUpload)
        XCTAssertEqual(closeCount, 0)
        XCTAssertNotNil(window.panel)

        // Second ⌘U and direct upload() are both rejected while uploading.
        try pressCommandU(in: panel)
        controller.upload()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(uploadGate.count, 1)
        XCTAssertEqual(closeCount, 0)

        uploadGate.finish(URL(string: "https://example.com/stitched.png"))
        try await waitUntil { closeCount == 1 }
        XCTAssertFalse(controller.isUploading)
        XCTAssertNil(window.panel)
    }

    func testUploadFailureKeepsSubtitleWindowOpenAndAllowsRetry() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }

        let session = try await SubtitleSession(source: .video(url: movie))
        let controller = SubtitleCaptureController(session: session)
        controller.capture()
        await controller.operation?.value
        XCTAssertEqual(session.stack.strips.count, 1)

        let uploadGate = PendingSubtitleUpload()
        controller.onUpload = { _, _ in await uploadGate.run() }
        var closeCount = 0
        controller.onClose = { closeCount += 1 }

        let window = SubtitleCaptureWindow(controller: controller)
        window.show(on: screen)
        defer { window.forceClose() }
        let panel = try XCTUnwrap(window.panel)

        try pressCommandU(in: panel)
        try await waitUntil { uploadGate.count == 1 }
        uploadGate.finish(nil)
        try await waitUntil { !controller.isUploading }

        XCTAssertEqual(closeCount, 0)
        XCTAssertNotNil(window.panel)
        XCTAssertEqual(session.stack.strips.count, 1)

        // Retry succeeds and closes window.
        try pressCommandU(in: panel)
        try await waitUntil { uploadGate.count == 2 }
        uploadGate.finish(URL(string: "https://example.com/retry.png"))
        try await waitUntil { closeCount == 1 }
        XCTAssertNil(window.panel)
    }

    func testMidUploadStripMutationKeepsSubtitleWindowOpenEvenOnUploadSuccess() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let movie = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }

        let session = try await SubtitleSession(source: .video(url: movie))
        let controller = SubtitleCaptureController(session: session)
        controller.capture()
        await controller.operation?.value
        XCTAssertEqual(session.stack.strips.count, 1)

        let uploadGate = PendingSubtitleUpload()
        controller.onUpload = { _, _ in await uploadGate.run() }
        var closeCount = 0
        controller.onClose = { closeCount += 1 }

        let window = SubtitleCaptureWindow(controller: controller)
        window.show(on: screen)
        defer { window.forceClose() }
        let panel = try XCTUnwrap(window.panel)

        // 1. Append a strip while upload is in flight -> window stays open on success.
        try pressCommandU(in: panel)
        try await waitUntil { uploadGate.count == 1 }

        controller.capture()
        await controller.operation?.value
        XCTAssertEqual(session.stack.strips.count, 2)

        uploadGate.finish(URL(string: "https://example.com/first.png"))
        try await waitUntil { !controller.isUploading }
        XCTAssertEqual(closeCount, 0)
        XCTAssertNotNil(window.panel)
        XCTAssertEqual(session.stack.strips.count, 2)

        // 2. Remove a strip while upload is in flight -> window also stays open on success.
        try pressCommandU(in: panel)
        try await waitUntil { uploadGate.count == 2 }

        let stripID = try XCTUnwrap(session.stack.strips.last?.id)
        controller.removeStrip(id: stripID)
        XCTAssertEqual(session.stack.strips.count, 1)

        uploadGate.finish(URL(string: "https://example.com/second.png"))
        try await waitUntil { !controller.isUploading }
        XCTAssertEqual(closeCount, 0)
        XCTAssertNotNil(window.panel)
        XCTAssertEqual(session.stack.strips.count, 1)
    }

    func testCoordinatorFreezesUploadConfigurationAndKeepsWindowOpenOnOfflineFailure() async throws {
        let movie = try EditorVideoFixture.make()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let savedClipboard = NSPasteboard.general.string(forType: .string)
        defer {
            try? FileManager.default.removeItem(at: movie)
            defaults.removePersistentDomain(forName: suite)
            if let savedClipboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(savedClipboard, forType: .string)
            }
        }

        // 1. Frozen config captured before render/await survives mid-upload settings/coordinator mutation.
        let settings = AppSettings(defaults: defaults)
        settings.screenshotFormat = .png
        let onlinePolicy = NetworkPolicy(isOffline: false)
        let coordinator = CaptureCoordinator(settings: settings, networkPolicy: onlinePolicy)
        let uploadGate = PendingSubtitleUpload()
        let destination = StubSubtitleShareDestination(gate: uploadGate)
        coordinator.shareCoordinator = ShareCoordinator(destination: destination, networkPolicy: onlinePolicy)

        let editor = try await openMovie(movie, on: coordinator)
        editor.capture()
        await editor.operation?.value
        editor.upload()
        try await waitUntil { uploadGate.count == 1 }

        // Mutate live settings & share coordinator while upload is in flight.
        settings.screenshotFormat = .jpeg
        coordinator.shareCoordinator = nil

        uploadGate.finish(URL(string: "https://example.com/frozen.png"))
        try await waitUntil { coordinator.subtitleWindow == nil && coordinator.subtitleController == nil }
        XCTAssertEqual(destination.receivedContentTypes, ["image/png"])

        // 2. Offline failure returns nil and keeps SubtitleCaptureWindow open with edits intact.
        let offlineCoordinator = CaptureCoordinator(
            settings: settings,
            networkPolicy: NetworkPolicy(isOffline: true)
        )
        let offlineEditor = try await openMovie(movie, on: offlineCoordinator)
        defer { offlineEditor.cancel() }
        offlineEditor.capture()
        await offlineEditor.operation?.value
        offlineEditor.upload()
        await offlineEditor.uploadTask?.value
        XCTAssertNotNil(offlineCoordinator.subtitleWindow)
        XCTAssertTrue(offlineCoordinator.subtitleController === offlineEditor)
        XCTAssertEqual(offlineEditor.session.stack.strips.count, 1)
    }

    // MARK: - Upload Test Helpers

    private func pressCommandU(in window: NSWindow) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "u",
            charactersIgnoringModifiers: "u",
            isARepeat: false,
            keyCode: 32
        ))
        _ = window.performKeyEquivalent(with: event)
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<150 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }
}

@MainActor
private final class PendingSubtitleUpload {
    private(set) var count = 0
    private var continuation: CheckedContinuation<URL?, Never>?

    func run() async -> URL? {
        count += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ url: URL?) {
        continuation?.resume(returning: url)
        continuation = nil
    }
}

@MainActor
private final class StubSubtitleShareDestination: @unchecked Sendable, ShareDestination {
    let gate: PendingSubtitleUpload
    private(set) var receivedContentTypes: [String] = []

    init(gate: PendingSubtitleUpload) {
        self.gate = gate
    }

    nonisolated func publicURL(for key: String) -> URL {
        URL(string: "https://example.com")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String) async throws -> URL {
        receivedContentTypes.append(contentType)
        guard let url = await gate.run() else {
            throw ShareError.invalidCredentials
        }
        return url
    }

    nonisolated func delete(key: String) async throws {}
    nonisolated func validateConfig() async throws {}
}
