import AppKit
import XCTest
@testable import Capso

@MainActor
final class AnnotationTextEditorTests: XCTestCase {
    func testMultilineBoxMatchesDrawingAfterTypingWrappingAndZoom() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 720, height: 500))
        let editor = AnnotationTextEditor(frame: .zero)
        host.addSubview(editor)
        editor.imageOrigin = CGPoint(x: 24, y: 12)
        editor.fontSize = 22
        editor.beginEditing(initialText: "Header\n第一行 👩🏽‍💻\n")
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: storage.length))
        func append(_ text: String) {
            view.insertText(text, replacementRange: NSRange(location: storage.length, length: 0))
        }

        func checkBox(fixedWidth: CGFloat? = nil, line: UInt = #line) {
            let scale = editor.zoomScale
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            let natural = storage.boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: options
            )
            let available = (host.bounds.maxX - editor.imageOrigin.x * scale - 12) / scale
            let width = fixedWidth ?? min(available, max(60, ceil(natural.width / scale) + 10 / scale))
            let wrapped = storage.boundingRect(
                with: NSSize(width: width * scale - 8, height: CGFloat.greatestFiniteMagnitude), options: options
            )
            let height = max(28, editor.fontSize + 12, ceil(wrapped.height / scale) + 8 / scale)
            XCTAssertEqual(editor.boxSize, CGSize(width: width, height: height), line: line)
            XCTAssertEqual(editor.frame.size, CGSize(width: width * scale, height: height * scale), line: line)
            XCTAssertEqual(view.textContainer?.size.width, width * scale - 8, line: line)
        }

        checkBox()
        append("Trailing spaces       ")
        checkBox()
        append("שלום — Mixed 123\n\n")
        checkBox()
        append(String(repeating: "多行文字 🎨 Text in a label 123456789.\n", count: 12))
        checkBox()
        editor.zoomScale = 1.5
        checkBox()
        editor.resizeBox(to: CGRect(origin: editor.imageOrigin, size: CGSize(width: 184, height: 110)))
        append("A")
        checkBox(fixedWidth: 184)
        editor.fontSize = 25
        checkBox(fixedWidth: 184)
        editor.zoomScale = 0.75
        checkBox(fixedWidth: 184)
        append("\n\n")
        checkBox(fixedWidth: 184)
    }

    func testRestoringDeletedFirstLineRestoresFixedBoxHeight() throws {
        let editor = AnnotationTextEditor(frame: .zero)
        editor.fontSize = 22
        editor.beginEditing(initialText: "")
        editor.resizeBox(to: CGRect(x: 0, y: 0, width: 128, height: 34))
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        view.insertText("a\nb\nc", replacementRange: NSRange(location: 0, length: 0))
        let original = editor.boxSize
        view.setSelectedRange(NSRange(location: 1, length: 0))
        view.deleteBackward(nil)
        view.insertText("!", replacementRange: view.selectedRange())
        view.deleteBackward(nil)
        view.insertText("a", replacementRange: view.selectedRange())
        XCTAssertEqual(editor.text, "a\nb\nc")
        XCTAssertEqual(editor.boxSize, original)
        XCTAssertEqual(editor.boxSizeForCommit(text: editor.text), original)
    }

    func testZoomingOutRecomputesWrappedHeightAtTheNewScale() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 156, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = AnnotationTextEditor(frame: .zero)
        window.contentView?.addSubview(editor)
        editor.fontSize = 48
        editor.zoomScale = 2
        editor.beginEditing(initialText: "")
        editor.focusTextView()
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        view.insertText("A \nB\nHello world\nHi", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.boxSize.width, 72)
        editor.zoomScale = 1
        let storage = try XCTUnwrap(view.textStorage)
        let drawn = storage.boundingRect(
            with: CGSize(width: 136, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        XCTAssertEqual(editor.boxSize, CGSize(width: 144, height: ceil(drawn.height) + 8))
    }

    func testFractionalZoomUsesDrawingWidthBeforeRounding() throws {
        for text in ["x\n1234567890", "AA\na\tb"] {
            let editor = AnnotationTextEditor(frame: .zero)
            editor.fontSize = 16
            editor.fontName = "Times New Roman"
            editor.zoomScale = 0.35
            editor.beginEditing(initialText: text)
            let view = try XCTUnwrap(editor.documentView as? NSTextView)
            let storage = try XCTUnwrap(view.textStorage)
            let natural = storage.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let scale = editor.zoomScale
            XCTAssertEqual(editor.boxSize.width, ceil(natural.width / scale) + 10 / scale, text)
        }
    }

    func testMarkedTextAndUndoSurviveLiveSizing() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = AnnotationTextEditor(frame: .zero)
        window.contentView?.addSubview(editor)
        editor.beginEditing(initialText: "Start\n")
        editor.focusTextView()
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let undo = try XCTUnwrap(view.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let end = NSRange(location: editor.text.utf16.count, length: 0)
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: end)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), NSRange(location: end.location, length: 2))
        view.insertText("你", replacementRange: view.markedRange())
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(editor.text, "Start\n你")
        let previousSize = editor.boxSize
        view.breakUndoCoalescing()
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        view.insertText("\nNew line", replacementRange: view.selectedRange())
        view.breakUndoCoalescing()
        undo.endUndoGrouping()
        let expandedSize = editor.boxSize
        XCTAssertGreaterThan(expandedSize.height, previousSize.height)
        undo.undo()
        XCTAssertEqual(editor.text, "Start\n你")
        XCTAssertEqual(editor.boxSize, previousSize)
        undo.redo()
        XCTAssertEqual(editor.text, "Start\n你\nNew line")
        XCTAssertEqual(editor.boxSize, expandedSize)
    }

    func testWrappedHeightMatchesDrawingAcrossFractionalWidthBoundaries() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        for text in ["Title\nAddress Edit", "你好\nAddress Edit", "Name\nAddress Edit\nLast line"] {
            for fixed in [false, true] {
                for width in stride(from: CGFloat(126), through: 130, by: 0.25) {
                    let editor = AnnotationTextEditor(frame: .zero)
                    host.setFrameSize(CGSize(width: width + 12, height: 480))
                    host.addSubview(editor)
                    defer { editor.removeFromSuperview() }
                    editor.fontSize = 22
                    editor.beginEditing(initialText: "")
                    if fixed {
                        editor.resizeBox(to: CGRect(x: 0, y: 0, width: width, height: 34))
                    }
                    let view = try XCTUnwrap(editor.documentView as? NSTextView)
                    view.insertText(text, replacementRange: NSRange(location: 0, length: 0))
                    let storage = try XCTUnwrap(view.textStorage)
                    let drawn = storage.boundingRect(
                        with: CGSize(width: editor.boxSize.width - 8, height: CGFloat.greatestFiniteMagnitude),
                        options: options
                    )
                    XCTAssertEqual(editor.boxSize.height, ceil(drawn.height) + 8, "width \(width), fixed \(fixed)")
                }
            }
        }
    }

    func testSingleFinalNewlineAfterFontFallbackMatchesDrawing() throws {
        for (font, text) in [(".AppleSystemUIFont", "你\n"), ("Times New Roman", "你好\n")] {
            for fixed in [false, true] {
                let editor = AnnotationTextEditor(frame: .zero)
                editor.fontName = font
                editor.fontSize = 22
                editor.beginEditing(initialText: text)
                if fixed {
                    editor.resizeBox(to: CGRect(x: 0, y: 0, width: 128, height: 34))
                }
                let view = try XCTUnwrap(editor.documentView as? NSTextView)
                let storage = try XCTUnwrap(view.textStorage)
                let glyphs = NSRange(location: 0, length: storage.length - 1)
                let base = try XCTUnwrap(storage.attribute(.font, at: glyphs.length, effectiveRange: nil) as? NSFont)
                let fallback = CTFontCreateForString(
                    base as CTFont, text as CFString, CFRange(location: 0, length: glyphs.length)
                )
                storage.addAttribute(.font, value: fallback, range: glyphs)
                view.didChangeText()
                let drawn = storage.boundingRect(
                    with: CGSize(width: editor.boxSize.width - 8, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                XCTAssertEqual(editor.boxSize.height, ceil(drawn.height) + 8, "\(font), fixed \(fixed)")
            }
        }
    }

    func testBoundaryHeightTracksEditsInsideAndOutsideTheCurrentParagraph() throws {
        let editor = AnnotationTextEditor(frame: .zero)
        editor.fontSize = 22
        editor.beginEditing(initialText: Array(repeating: "Title\nAddress Edit", count: 50).joined(separator: "\n"))
        editor.resizeBox(to: CGRect(x: 0, y: 0, width: 128, height: 34))
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)

        func checkHeight(line: UInt = #line) {
            let drawn = storage.boundingRect(
                with: CGSize(width: editor.boxSize.width - 8, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            XCTAssertEqual(editor.boxSize.height, ceil(drawn.height) + 8, line: line)
        }

        view.didChangeText()
        checkHeight()
        view.setSelectedRange(NSRange(location: 5, length: 0))
        for text in [" 你好", " 👋🏽", " more text", "\nSecond line"] {
            view.insertText(text, replacementRange: view.selectedRange())
            checkHeight()
        }
        storage.addAttribute(
            .font, value: NSFont.systemFont(ofSize: 31),
            range: NSRange(location: storage.length - 4, length: 4)
        )
        view.didChangeText()
        checkHeight()
        editor.resizeBox(to: CGRect(x: 0, y: 0, width: 129, height: 34))
        view.insertText("!", replacementRange: view.selectedRange())
        checkHeight()
    }

    func testRepeatedBoundaryParagraphChangesKeepDrawingHeight() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 140, height: 480))
        func exercise(_ text: String, fixed: Bool) throws {
            let editor = AnnotationTextEditor(frame: .zero)
            host.addSubview(editor)
            defer { editor.removeFromSuperview() }
            editor.fontSize = 22
            editor.beginEditing(initialText: text)
            if fixed { editor.resizeBox(to: CGRect(x: 0, y: 0, width: 128, height: 34)) }
            let view = try XCTUnwrap(editor.documentView as? NSTextView)
            let storage = try XCTUnwrap(view.textStorage)
            view.setSelectedRange(NSRange(location: storage.length, length: 0))
            editor.fontSize = 21
            editor.fontSize = 22

            for (removed, added) in [(0, "!"), (1, ""), (1, ""), (0, "t"), (0, "!")] {
                let range = NSRange(location: storage.length - removed, length: removed)
                view.insertText(added, replacementRange: range)
                view.setSelectedRange(NSRange(location: storage.length, length: 0))
                let expected = storage.boundingRect(
                    with: CGSize(width: 120, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let size = CGSize(width: 128, height: ceil(expected.height) + 8)
                XCTAssertEqual(editor.boxSize, size, "fixed \(fixed), after \(storage.string)")
                XCTAssertEqual(editor.boxSizeForCommit(text: editor.text), size, "fixed \(fixed), after \(storage.string)")
            }
        }

        for fixed in [false, true] {
            try exercise("Address Edit\nAddress Edit", fixed: fixed)
            try exercise("Heading\nAddress Edit\nDetails\n\nAddress Edit", fixed: fixed)
            try exercise("Heading\nAddress Edit\n\u{2028}A\nAddress Edit", fixed: fixed)
        }
    }

    func testWideParagraphAvoidsMeasuringTheWholeDocumentBeforeWrapping() {
        let line = "这里是示例文本，调整字号 Text in a label 123456789.\n"
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22)]
        let text = NSAttributedString(string: String(repeating: line, count: 50), attributes: attributes)
        var cache = AnnotationTextLayoutCache()
        func measure(_ part: NSAttributedString) -> CGSize {
            part.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).size
        }
        let narrow = cache.naturalSize(text, caret: text.length, widthLimit: 308) { part in
            XCTAssertLessThan(part.length, 3 * line.utf16.count)
            return measure(part)
        }
        XCTAssertNil(narrow)
        let wide = cache.naturalSize(text, caret: text.length, widthLimit: 900, draw: measure)
        XCTAssertEqual(wide, measure(text))
    }

    func testTrailingSpaceKeepsNaturalAndWrappedMeasurementsLocalDuringEdits() {
        let line = "这里是示例文本，调整字号 Text in a label 123456789."
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22)]
        let text = NSMutableAttributedString(
            string: line + " \n" + String(repeating: line + "\n", count: 49), attributes: attributes
        )
        var cache = AnnotationTextLayoutCache()
        func check(expectLocalMeasurement: Bool) {
            func draw(_ part: NSAttributedString, width: CGFloat = .greatestFiniteMagnitude) -> CGSize {
                part.boundingRect(
                    with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                ).size
            }
            var measuredLengths: [Int] = []
            let natural = cache.naturalSize(text, caret: text.length) { part in
                measuredLengths.append(part.length)
                return draw(part)
            }
            let wrapped = cache.wrappedHeight(text, caret: text.length, width: 300) {
                measuredLengths.append(text.length)
                return draw(text, width: 300).height
            } local: { part in
                measuredLengths.append(part.length)
                return draw(part, width: 300).height
            }
            XCTAssertEqual(natural, draw(text))
            XCTAssertEqual(wrapped, draw(text, width: 300).height)
            if expectLocalMeasurement {
                XCTAssertTrue(measuredLengths.allSatisfy { $0 < 3 * line.utf16.count }, "\(measuredLengths)")
            }
        }

        for insertion in 0..<5 {
            text.append(NSAttributedString(string: "A", attributes: attributes))
            check(expectLocalMeasurement: insertion > 0)
        }
        text.append(NSAttributedString(string: String(repeating: "W", count: 36), attributes: attributes))
        cache = AnnotationTextLayoutCache()
        for deletion in 0..<5 {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
            check(expectLocalMeasurement: deletion > 1)
        }
    }

    func testNaturalWidthMatchesFullDrawingWhenEditingALongDocument() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 500))
        let editor = AnnotationTextEditor(frame: .zero)
        host.addSubview(editor)
        editor.fontSize = 22
        let paragraph = "这里是示例文本，调整字号 Text in a label 123456789."
        // Two edits cross the 10,240 UTF-16 unit boundary without changing the paragraph count.
        editor.beginEditing(initialText: Array(repeating: paragraph, count: 256).joined(separator: "\n"))
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        for _ in 0..<2 {
            view.insertText("A", replacementRange: NSRange(location: storage.length, length: 0))
            let drawn = storage.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            XCTAssertEqual(editor.boxSize.width, ceil(drawn.width) + 10)
        }
    }

    func testWrappedHeightMatchesDrawingAcrossLongDocumentBoundaryAndOnReopen() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 530, height: 500))
        func open(_ text: String) -> AnnotationTextEditor {
            let editor = AnnotationTextEditor(frame: .zero)
            host.addSubview(editor)
            editor.fontSize = 22
            editor.beginEditing(initialText: text)
            return editor
        }
        let paragraph = "这里是示例文本，调整字号 Text in a label 123456789."
        let editor = open(Array(repeating: paragraph, count: 256).joined(separator: "\n"))
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        func check(_ box: CGSize, line: UInt = #line) {
            let drawn = storage.boundingRect(
                with: CGSize(width: box.width - 8, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            XCTAssertEqual(box.height, ceil(drawn.height) + 8, line: line)
        }
        for _ in 0..<2 {
            view.insertText("A", replacementRange: NSRange(location: storage.length, length: 0))
            check(editor.boxSize)
        }
        XCTAssertEqual(storage.length, 10_241)
        check(open(editor.text).boxSize)
        view.insertText("", replacementRange: NSRange(location: storage.length - 1, length: 1))
        check(editor.boxSize)
    }

    func testNaturalWidthShrinksWhenEditingTheWidestParagraphAfterATrailingSpace() throws {
        let editor = AnnotationTextEditor(frame: .zero)
        editor.fontSize = 22
        editor.beginEditing(initialText: "Starting line \nLine 2\nMore\nA much longer final paragraph")
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        for replacement in ["A much longer final paragraph!", "Short", "Another long paragraph"] {
            let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: storage.length, length: 0))
            view.setSelectedRange(paragraph)
            view.insertText(replacement, replacementRange: paragraph)
            let expected = storage.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            XCTAssertEqual(editor.boxSize.width, ceil(expected.width) + 10)
            XCTAssertEqual(editor.boxSize.height, ceil(expected.height) + 8)
        }
    }

    func testNarrowBoxWrapsLigatureAtReducedZoom() throws {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 283, height: 500))
        let editor = AnnotationTextEditor(frame: .zero)
        host.addSubview(editor)
        editor.fontSize = 18
        editor.fontName = "Times New Roman"
        editor.zoomScale = 0.25
        editor.beginEditing(initialText: "ﬁ")
        let view = try XCTUnwrap(editor.documentView as? NSTextView)
        let storage = try XCTUnwrap(view.textStorage)
        view.insertText("A", replacementRange: NSRange(location: storage.length, length: 0))
        editor.resizeBox(to: CGRect(x: 0, y: 0, width: 61, height: editor.boxSize.height))
        view.insertText("!", replacementRange: NSRange(location: storage.length, length: 0))
        let measured = storage.boundingRect(
            with: CGSize(width: 61 * editor.zoomScale - 8, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        XCTAssertEqual(editor.boxSize.height, ceil(measured.height / editor.zoomScale) + 8 / editor.zoomScale)
    }
}
