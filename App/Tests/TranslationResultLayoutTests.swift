import AppKit
import OCRKit
import SharedKit
import SwiftUI
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class TranslationResultLayoutTests: XCTestCase {
    func testWindowKeepsSelectedTextWhenTheProviderFinishesANormalizedParagraph() async throws {
        let suite = "TranslationSelection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.translationAutoDismiss = .manual
        settings.translationOnboardingShown = true
        let options = TranslationRequestOptions(
            connection: TranslationConnection(.custom, endpoint: ""),
            config: .init(apiKey: "", endpoint: "", model: ""), autoCopy: false, target: "he"
        )
        let window = TranslationResultWindow(settings: settings, anchor: nil, anchorScreen: nil, options: options)
        defer { window.close() }
        window.alphaValue = 0
        func copyShortcut(
            _ modifiers: NSEvent.ModifierFlags, characters: String = "C",
            ignoringModifiers: String? = nil, keyCode: UInt16 = 8, repeating: Bool = false
        ) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: ignoringModifiers ?? characters, isARepeat: repeating, keyCode: keyCode
            ))
            return window.performKeyEquivalent(with: event)
        }
        let state = window.panelState
        let view = try XCTUnwrap(window.contentView)
        let rtl = "אבג 👩‍💻 مرحبا"
        let lines = (1...80).map { "  \($0) \(rtl)\t " }.joined(separator: "\r\n")
        let fixtures: [(String, String, String, String, CGFloat)] = [
            ("Short", "A\r\nB", "B", "B", 240),
            (String(repeating: "Source ", count: 200), lines, "\(rtl)\t \r\n  12 אבג", "\(rtl)\n12 אבג", 520)
        ]
        for (source, snapshot, rawSelection, finalSelection, height) in fixtures {
            let stream = AsyncThrowingStream<ProviderTranslationResult, Error>.makeStream()
            defer { stream.continuation.finish() }
            state.streamTranslation = { _, _, _, _ in stream.stream }
            var copies = [String]()
            state.writeClipboard = { copies.append($0) }
            window.showTranslation(regions: [TextRegion(text: source, boundingBox: .zero, confidence: 1)], options: options)
            state.startTranslationIfNeeded()
            stream.continuation.yield(.init(text: snapshot, detectedSource: "en"))
            await layout(view) { view.firstSubview(of: NSTextView.self)?.string == snapshot }
            XCTAssertEqual(window.level, .floating)
            XCTAssertEqual(window.frame.height, height)
            XCTAssertFalse(window.isKeyWindow)
            let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))
            let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
            XCTAssertTrue(window.makeFirstResponder(output))
            output.setSelectedRange((snapshot as NSString).range(of: rawSelection))
            XCTAssertEqual(output.accessibilitySelectedText(), rawSelection)
            XCTAssertFalse(try copyShortcut([.shift, .command]))
            XCTAssertTrue(copies.isEmpty)
            let offset: CGFloat = height == 520 ? 140 : 0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            view.layoutSubtreeIfNeeded()

            let final = snapshot.trimmingCharacters(in: .whitespacesAndNewlines)
            stream.continuation.yield(.init(text: final, detectedSource: "en"))
            stream.continuation.finish()
            await layout(view) { state.canCopyTranslation && state.parsedTranslationBlocks == [.paragraph(output.string)] }
            XCTAssertTrue(view.firstSubview(of: NSTextView.self) === output)
            XCTAssertEqual(output.selectedRange(), (output.string as NSString).range(of: finalSelection))
            XCTAssertEqual(output.accessibilitySelectedText(), finalSelection)
            XCTAssertEqual(scroll.documentVisibleRect.minY, offset, accuracy: 1)
            XCTAssertTrue(window.firstResponder === output)
            XCTAssertFalse(try copyShortcut(.command, characters: "c"))
            // Dvorak–QWERTY ⌘ switches to QWERTY while Command is held.
            XCTAssertFalse(try copyShortcut(.command, characters: "c", ignoringModifiers: "j"))
            XCTAssertFalse(try copyShortcut([.shift, .command], characters: "I", ignoringModifiers: "C", keyCode: 34))
            XCTAssertTrue(copies.isEmpty)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            XCTAssertTrue(output.writeSelection(to: pasteboard, types: output.writablePasteboardTypes))
            XCTAssertEqual(pasteboard.string(forType: .string), finalSelection)
            XCTAssertTrue(try copyShortcut([.shift, .command]))
            XCTAssertTrue(try copyShortcut([.shift, .command], repeating: true))
            XCTAssertEqual(copies, [final])
            XCTAssertTrue(try copyShortcut([.shift, .command], characters: "C", ignoringModifiers: "J"))
            XCTAssertEqual(copies, [final, final])
            XCTAssertFalse(window.isKeyWindow)
        }
    }

    func testSelectionSurvivesFinalAppendWithOrWithoutAnIntermediateSnapshot() throws {
        for (initialTail, finalTail, publishLastSnapshot) in [
            ("", "C", false), ("", "C", true), ("e", "e\u{301}", false)
        ] {
            let state = makeState()
            state.phase = .streaming(region("A\r\nB" + initialTail))
            let panel = host(state)
            defer { panel.close() }
            let view = try XCTUnwrap(panel.contentView)
            let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
            output.setSelectedRange(NSRange(location: 3, length: 1))
            let final = region("A\r\nB" + finalTail)
            if publishLastSnapshot {
                state.phase = .streaming(final)
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(output.string, final.translation)
            }

            state.parsedTranslationBlocks = TranslationTextBlockParser.parse(final.translation)
            state.phase = .done([final])
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.firstSubview(of: NSTextView.self) === output)
            XCTAssertEqual(output.string, "A\nB" + finalTail)
            XCTAssertEqual(output.selectedRange(), NSRange(location: 2, length: 1))
            XCTAssertEqual(output.accessibilitySelectedText(), "B")
        }
    }

    func testRewritingContentDoesNotMoveASelectionToMatchingText() throws {
        let state = makeState()
        let panel = host(state)
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        for (snapshot, final) in [
            ("  First\r\n  same  word", "First\nsame word"),
            ("same word\nremoved", "same word"),
            ("First\r\nsame word", "Other\nsame word"),
            ("First\r\nsame e", "First\nsame f"),
            ("First\r\nsame", "First\nsame\u{301}"),
            ("First\r\nsame eX", "First\nsame e\u{301}X")
        ] {
            state.phase = .streaming(region(snapshot))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
            output.setSelectedRange((snapshot as NSString).range(of: "same"))
            state.parsedTranslationBlocks = TranslationTextBlockParser.parse(final)
            state.phase = .done([region(final)])
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(output.string, final)
            XCTAssertEqual(output.selectedRange().length, 0, snapshot)
        }
    }

    func testLanguageSwitchClearsSelectionEvenWhenTheNextResponseIsIdentical() throws {
        let state = makeState()
        let text = "First\nsecond"
        state.phase = .streaming(region(text))
        let panel = host(state)
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        output.setSelectedRange((text as NSString).range(of: "second"))
        state.selectTargetLanguage("ja")
        state.startTranslationIfNeeded()
        state.cancelActiveTranslation()
        // The new response can arrive before SwiftUI has laid out the loading state.
        state.phase = .streaming(region(text))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let next = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        XCTAssertEqual(next.string, text)
        XCTAssertEqual(next.selectedRange().length, 0)
    }

    func testFinishingAMultilineParagraphKeepsSelectionAndScrollPosition() throws {
        let state = makeState()
        let text = (1...100).map { "Line \($0) with 中文内容" }.joined(separator: "\n")
        let result = region(text)
        // The provider trims trailing whitespace when publishing its final snapshot.
        state.phase = .streaming(region(text + " \n"))
        let panel = host(state)
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))
        let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        let selection = (text as NSString).range(of: "中文内容\nLine 10")
        output.setSelectedRange(selection)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 140))
        scroll.reflectScrolledClipView(scroll.contentView)
        view.layoutSubtreeIfNeeded()

        state.parsedTranslationBlocks = TranslationTextBlockParser.parse(text)
        state.phase = .done([result])
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(state.canCopyTranslation)
        XCTAssertTrue(view.firstSubview(of: NSTextView.self) === output)
        XCTAssertEqual(output.string, text)
        XCTAssertEqual(output.selectedRange(), selection)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 140, accuracy: 1)
    }

    func testStreamingCompletesWithFormattedRowsAndExpandableOriginal() async throws {
        let source = (1...500).map { "\($0). Source \($0)" }.joined(separator: "\n")
        let options = TranslationRequestOptions(
            connection: TranslationConnection(.custom, endpoint: ""),
            config: .init(apiKey: "", endpoint: "", model: ""), autoCopy: false, target: "fr"
        )
        let state = TranslationPanelState(
            target: options.target, provider: .custom, providerConfig: options.config,
            autoCopy: false, showOriginal: true
        )
        let stream = AsyncThrowingStream<ProviderTranslationResult, Error>.makeStream()
        defer { stream.continuation.finish() }
        state.streamTranslation = { text, _, _, _ in
            XCTAssertEqual(text, source)
            return stream.stream
        }
        var copies = [String]()
        state.writeClipboard = { copies.append($0) }
        state.setTranslation(
            regions: [TextRegion(text: source, boundingBox: .zero, confidence: 1)],
            options: options, height: 420
        )
        let panel = host(state)
        defer { panel.close() }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        let view = try XCTUnwrap(panel.contentView)
        state.startTranslationIfNeeded()

        let first = "- Bonjour\r\n- Deux"
        stream.continuation.yield(.init(text: first, detectedSource: "en"))
        await layout(view) { view.firstSubview(of: NSTextView.self)?.string == first }
        XCTAssertFalse(state.canCopyTranslation)
        let copyTranslation = NSPoint(x: view.bounds.width - 58, y: view.bounds.height - 18)
        try click(panel, at: copyTranslation)
        XCTAssertTrue(copies.isEmpty)
        let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))

        let final = first + "\n\n12. 100% %@"
        stream.continuation.yield(.init(text: final, detectedSource: "en"))
        stream.continuation.finish()
        await layout(view) {
            state.canCopyTranslation && self.selectableFields(in: view).contains { $0.stringValue == "100% %@" }
        }
        XCTAssertTrue(view.firstSubview(of: NSScrollView.self) === scroll)
        XCTAssertNil(view.firstSubview(of: NSTextView.self))
        XCTAssertEqual(state.parsedTranslationBlocks, [
            .bulletList(["Bonjour", "Deux"]), .numberedList([.init(number: 12, text: "100% %@")])
        ])
        XCTAssertFalse(selectableFields(in: view).contains { $0.stringValue == "Source 1" })
        XCTAssertTrue(copies.isEmpty)
        let document = try XCTUnwrap(scroll.documentView)
        let originalRow = document.convert(NSPoint(x: 60, y: document.bounds.maxY - 16), to: nil)
        try click(panel, at: copyTranslation)
        try click(panel, at: originalRow)
        await layout(view) { self.selectableFields(in: view).contains { $0.stringValue == "Source 1" } }
        XCTAssertLessThan(selectableFields(in: view).count, 100)
        try click(panel, at: NSPoint(x: document.bounds.width - 28, y: originalRow.y))
        XCTAssertEqual(copies, [final, source])
    }

    func testLongListsMountOnlyVisibleSelectableRowsAndReachTheirLastItem() throws {
        for numbered in [false, true] {
            let state = makeState()
            let text = (1...500).map { i in
                numbered ? "\(i). Item \(i)" : "- Item \(i)"
            }.joined(separator: "\n")
            state.parsedTranslationBlocks = TranslationTextBlockParser.parse(text)
            XCTAssertEqual(state.parsedTranslationBlocks.count, 1)
            state.phase = .done([region(text)])
            let panel = host(state)
            defer { panel.close() }

            let view = try XCTUnwrap(panel.contentView)
            let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))
            let document = try XCTUnwrap(scroll.documentView)
            let rows = selectableFields(in: document)
            XCTAssertTrue(rows.contains { $0.stringValue == "Item 1" })
            XCTAssertLessThan(rows.count, 100)
            XCTAssertFalse(rows.contains { $0.stringValue == "Item 500" })

            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.height - scroll.contentSize.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let last = try XCTUnwrap(selectableFields(in: document).first { $0.stringValue == "Item 500" })
            XCTAssertTrue(scroll.documentVisibleRect.intersects(last.convert(last.bounds, to: document)))
        }
    }

    func testStreamingAppendsOnlyTheSuffixAndKeepsSelectionAndScrollPosition() throws {
        let state = makeState()
        let text = (0..<100).map { "• Bullet item \($0) with 中文内容" }.joined(separator: "\n")
        state.phase = .streaming(region(text))
        let panel = host(state)
        defer { panel.close() }

        let view = try XCTUnwrap(panel.contentView)
        let scroll = try XCTUnwrap(view.firstSubview(of: NSScrollView.self))
        let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        let storage = try XCTUnwrap(output.textStorage)
        XCTAssertTrue(output.isSelectable)
        XCTAssertFalse(output.isEditable)
        XCTAssertEqual(output.string, text)
        XCTAssertEqual(output.accessibilityRole(), .textArea)
        XCTAssertEqual(output.accessibilityLabel(), String(localized: "TRANSLATION"))
        XCTAssertEqual(output.accessibilityValue(), text)
        let originalHeight = output.bounds.height
        XCTAssertGreaterThan(originalHeight, scroll.contentSize.height)
        XCTAssertFalse(state.canCopyTranslation)

        let selectedText = "中文内容\n• Bullet item 10"
        let selection = (text as NSString).range(of: selectedText)
        output.setSelectedRange(selection)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 140))
        scroll.reflectScrolledClipView(scroll.contentView)
        view.layoutSubtreeIfNeeded()
        let offset = scroll.documentVisibleRect.minY
        XCTAssertGreaterThan(offset, 0)

        let recorder = EditRecorder()
        NotificationCenter.default.addObserver(
            recorder, selector: #selector(EditRecorder.didEdit(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: storage
        )
        defer { NotificationCenter.default.removeObserver(recorder) }

        let suffix = "👩‍💻\r\n\n100% %@\n"
        state.phase = .streaming(region(text + suffix))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.firstSubview(of: NSTextView.self) === output)
        XCTAssertEqual(recorder.ranges, [NSRange(location: text.utf16.count, length: suffix.utf16.count)])
        XCTAssertEqual(output.string, text + suffix)
        XCTAssertGreaterThan(output.bounds.height, originalHeight)
        XCTAssertEqual(output.selectedRange(), selection)
        XCTAssertEqual(output.accessibilitySelectedText(), selectedText)
        XCTAssertEqual(scroll.documentVisibleRect.minY, offset, accuracy: 1)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(output.writeSelection(to: pasteboard, types: output.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), selectedText)

        state.phase = .streaming(region("Revised\ntranslation"))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(output.string, "Revised\ntranslation")
        XCTAssertLessThan(output.bounds.height, originalHeight)
    }

    func testStreamingPreservesSplitCharactersLineBreaksAndExactRevisions() throws {
        let state = makeState()
        state.phase = .streaming(region("👩"))
        let panel = host(state)
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        let output = try XCTUnwrap(view.firstSubview(of: NSTextView.self))
        @discardableResult
        func display(_ snapshot: String) -> CGFloat {
            state.phase = .streaming(region(snapshot))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(Array(output.string.utf8), Array(snapshot.utf8))
            return output.bounds.height
        }
        let oneLine = display("👩‍💻")
        let afterCR = display("👩‍💻\r")
        XCTAssertGreaterThan(afterCR, oneLine)
        XCTAssertEqual(display("👩‍💻\r\n"), afterCR)
        XCTAssertGreaterThan(display("👩‍💻\r\n\n"), afterCR)
        display("e")
        display("e\u{301}")
        display("é")
    }

    private func selectableFields(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField, field.isSelectable {
            return [field]
        }
        return view.subviews.flatMap { selectableFields(in: $0) }
    }

    private func layout(
        _ view: NSView, until ready: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            if ready() { return }
        } while ContinuousClock.now < deadline
        XCTFail("The expected panel content did not appear", file: file, line: line)
    }

    private func click(_ panel: NSPanel, at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
        }
    }

    private final class EditRecorder: NSObject {
        var ranges: [NSRange] = []

        @objc func didEdit(_ notification: Notification) {
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            ranges.append(storage.editedRange)
        }
    }

    private func makeState() -> TranslationPanelState {
        let state = TranslationPanelState(
            target: "fr", provider: .custom, providerConfig: .init(apiKey: "", endpoint: "", model: ""),
            autoCopy: false, showOriginal: true
        )
        state.streamTranslation = { _, _, _, _ in AsyncThrowingStream { $0.finish() } }
        state.writeClipboard = { _ in XCTFail("Unexpected full-text copy") }
        state.mode = .translating
        state.height = 420
        state.startTranslation()
        state.cancelActiveTranslation()
        return state
    }

    private func region(_ text: String) -> TranslatedRegion {
        TranslatedRegion(
            original: TextRegion(text: "Fixture", boundingBox: .zero, confidence: 1),
            translation: text, detectedSource: Locale.Language(identifier: "en")
        )
    }

    private func host(_ state: TranslationPanelState) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: state.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: TranslationResultView(state: state))
        view.sizingOptions = []
        panel.contentView = view
        view.layoutSubtreeIfNeeded()
        return panel
    }
}
