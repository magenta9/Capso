import AppKit
import OCRKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class OCRReviewTests: XCTestCase {
    private func context() throws -> (OCRCoordinator, AppSettings, CGImage) {
        let suite = "OCRReviewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = AppSettings(defaults: defaults)
        settings.ocrOnboardingShown = true
        let owner = OCRCoordinator(settings: settings, ocrPrewarmer: .shared)
        addTeardownBlock { @MainActor in
            owner.window?.close()
            owner.ocrOverlayWindow?.close()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 220, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )?.makeImage())
        return (owner, settings, image)
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<200 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }

    func testTallSubtitlesUseFullPaneWidthAndNormalImagesFit() {
        let pane = CGSize(width: 400, height: 500)
        XCTAssertEqual(OCRSourceImage.fittedScale(image: .init(width: 1200, height: 9000), viewport: pane),
                       1.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(OCRSourceImage.fittedScale(image: .init(width: 1200, height: 1800), viewport: pane),
                       500.0 / 1800, accuracy: 0.001)
        XCTAssertEqual(OCRSourceImage.fittedScale(image: .init(width: 800, height: 420), viewport: pane), 0.5)
    }

    private func send(_ key: UInt16, in window: NSWindow, characters: String = "") throws {
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: key == 53 ? [] : .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key
        )))
    }

    func testEditUndoTranslateCopyFailureAndRetryUseTheLiveTranscript() async throws {
        let (owner, settings, image) = try context()
        XCTAssertEqual(settings.ocrResultMode, .review)
        owner.recognize = { _, _ in [TextRegion(text: "wrong", boundingBox: .zero, confidence: 1)] }
        var copies = [String]()
        owner.writeClipboard = { copies.append($0); return copies.count == 2 }
        var translation: String?
        owner.onTranslateText = { text, _ in translation = text }
        owner.startOCR(image: image)
        let window = try XCTUnwrap(owner.window)
        XCTAssertEqual(window.session.state, .recognizing)
        func editor(_ root: NSView?) -> NSTextView? {
            if let view = root as? NSTextView { return view }
            return root?.subviews.compactMap { editor($0) }.first
        }
        try await waitFor { editor(window.contentView) != nil }
        let text = try XCTUnwrap(editor(window.contentView))
        text.insertText("fixed", replacementRange: NSRange(location: 0, length: 5))
        XCTAssertEqual(window.session.text, "fixed")
        let pasteboard = NSPasteboard(name: .init("OCRReviewTests.\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        text.setSelectedRange(NSRange(location: 1, length: 3))
        XCTAssertTrue(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "ixe")
        XCTAssertTrue(owner.window === window)
        XCTAssertTrue(copies.isEmpty)
        text.breakUndoCoalescing()
        let manager = try XCTUnwrap(text.undoManager)
        XCTAssertTrue(manager.canUndo)
        manager.undo()
        XCTAssertEqual(text.string, "wrong")
        XCTAssertEqual(window.session.text, "wrong")
        text.insertText("新的文字", replacementRange: NSRange(location: 0, length: 5))
        try send(17, in: window, characters: "t")
        XCTAssertEqual(translation, "新的文字")
        XCTAssertTrue(copies.isEmpty)
        try send(36, in: window)
        XCTAssertTrue(owner.window === window)
        try send(76, in: window)
        XCTAssertEqual(copies, ["新的文字", "新的文字"])
        XCTAssertNil(owner.window)
    }

    func testFailedRecognitionRetriesOriginalImageAndSettingsThenEscapeLeavesClipboardAlone() async throws {
        let (owner, settings, image) = try context()
        var attempts = 0
        owner.recognize = { frame, links in
            XCTAssertTrue(frame === image)
            XCTAssertTrue(links)
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadUnknown) }
            return ["one", "two"].map { TextRegion(text: $0, boundingBox: .zero, confidence: 1) }
        }
        owner.writeClipboard = { _ in XCTFail("Unexpected copy"); return false }
        owner.startOCR(image: image)
        let window = try XCTUnwrap(owner.window)
        try await waitFor { if case .failed = window.session.state { return true }; return false }
        settings.ocrKeepLineBreaks = false
        settings.ocrDetectLinks = false
        window.session.retry()
        window.session.retry()
        try await waitFor { window.session.state == .ready }
        XCTAssertEqual(window.session.text, "one\ntwo")
        XCTAssertEqual(attempts, 2)
        try send(53, in: window)
        XCTAssertNil(owner.window)
        window.session.copy()
    }

    func testCopyAndVisualSelectionDoNotOpenReviewOrPublishStaleRequests() async throws {
        let (owner, settings, image) = try context()
        var copied = [String]()
        owner.writeClipboard = { copied.append($0); return true }
        var suspended: CheckedContinuation<[TextRegion], Never>?
        owner.recognize = { _, _ in await withCheckedContinuation { suspended = $0 } }
        settings.ocrResultMode = .copy
        owner.startOCR(image: image)
        try await waitFor { suspended != nil }
        let line = TextRegion(text: "hello", boundingBox: .zero, confidence: 1)
        owner.recognize = { _, _ in [line] }
        settings.ocrResultMode = .visual
        owner.startOCR(image: image)
        suspended?.resume(returning: [line])
        try await waitFor { owner.ocrOverlayWindow != nil }
        XCTAssertTrue(copied.isEmpty)
        settings.ocrResultMode = .copy
        owner.startOCR(image: image)
        try await waitFor { copied.count == 1 }
        XCTAssertEqual(copied, ["hello"])
        XCTAssertNil(owner.window)
        XCTAssertNil(owner.ocrOverlayWindow)
        settings.ocrResultMode = .review
        owner.recognize = { _, _ in [] }
        owner.startOCR(image: image)
        try await waitFor { owner.window?.session.state == .empty }
        XCTAssertFalse(try XCTUnwrap(owner.window).session.canCopy)
    }

    func testQRAndPrintedLinksUseSafeWebAddressesAndKeepPayloadsInTheTranscript() async {
        let printed = TextRegion(text: "See https://example.com/help now", boundingBox: .zero, confidence: 1, isURL: true)
        let codes = ["https://example.com/help", "file:///tmp/example", "a note"].map {
            TextRegion(text: $0, boundingBox: .zero, confidence: 1, isQRCode: true)
        }
        let links = await OCRContent.links(in: [printed] + codes)
        XCTAssertEqual(links.map(\.url.absoluteString), ["https://example.com/help"])
        XCTAssertEqual(links.first?.isQRCode, true)
        XCTAssertEqual(OCRContent.joinedText([printed] + codes, separator: "\n"),
                       "See https://example.com/help now\nfile:///tmp/example\na note")
    }
}
