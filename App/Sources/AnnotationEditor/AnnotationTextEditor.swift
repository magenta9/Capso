// App/Sources/AnnotationEditor/AnnotationTextEditor.swift
import AppKit
import SharedKit

@MainActor
protocol AnnotationTextEditorDelegate: AnyObject {
    func textEditor(_ editor: AnnotationTextEditor, didCommitText text: String)
}

@MainActor
final class AnnotationTextEditor: NSScrollView {
    private static let liveGlyphTraceStrokeWidth: CGFloat = 2.0
    private static let canvasChromeOutset: CGFloat = 12.0

    weak var editorDelegate: AnnotationTextEditorDelegate?

    var imageOrigin: CGPoint = .zero {
        didSet {
            guard !isBatchingGeometryUpdate, imageOrigin != oldValue else { return }
            updateFrameFromImageGeometry()
        }
    }
    var boxSize: CGSize = .zero {
        didSet {
            guard !isBatchingGeometryUpdate, boxSize != oldValue else { return }
            updateFrameFromImageGeometry()
        }
    }

    var zoomScale: CGFloat = 1.0 {
        didSet {
            guard zoomScale != oldValue else { return }
            applyAttributes()
            updateFrameFromImageGeometry()
        }
    }

    var fontSize: CGFloat = 48 {
        didSet {
            guard fontSize != oldValue else { return }
            applyAttributes()
        }
    }

    var fontName: String = ".AppleSystemUIFont" {
        didSet {
            guard fontName != oldValue else { return }
            applyAttributes()
        }
    }

    var textColor: NSColor = .red {
        didSet {
            guard textColor != oldValue else { return }
            applyAttributes()
        }
    }

    var fillColor: NSColor?
    var boxOutlineColor: NSColor?
    var glyphStrokeColor: NSColor? {
        didSet {
            applyAttributes()
            invalidateCanvasTrace()
        }
    }

    var text: String { textView.string }
    var viewBoxFrame: CGRect { frame }

    static func canvasChromeDirtyRect(for viewFrame: CGRect) -> CGRect {
        guard !viewFrame.isEmpty else { return .null }
        return viewFrame.insetBy(dx: -canvasChromeOutset, dy: -canvasChromeOutset).integral
    }

    var currentCanvasChromeDirtyRect: CGRect {
        let current = Self.canvasChromeDirtyRect(for: frame)
        if lastInvalidatedCanvasRect.isNull {
            return current
        }
        if current.isNull {
            return lastInvalidatedCanvasRect
        }
        return lastInvalidatedCanvasRect.union(current)
    }

    private var layoutCache = AnnotationTextLayoutCache()
    private let textView: InlineTextView
    private let textInset: CGFloat = 4
    private var manuallySizedWidth = false
    private var hasBegunEditing = false
    private var isBatchingGeometryUpdate = false
    private var lastInvalidatedCanvasRect: CGRect = .null

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        self.textView = InlineTextView(frame: .zero)
        super.init(frame: frameRect)

        configureScrollView()
        configureTextView()
        documentView = textView

        textView.commitHandler = { [weak self] in
            guard let self else { return }
            self.editorDelegate?.textEditor(self, didCommitText: self.textView.string)
        }
        textView.sizeChangeHandler = { [weak self] in
            guard let self else { return }
            let frameBefore = self.frame
            self.resizeToFit()
            // `resizeToFit` already invalidates the canvas when `frame` changes.
            // If the frame stayed the same, only repaint behind the editor when
            // live glyph trace strokes are drawn on the canvas.
            if self.frame == frameBefore, self.glyphStrokeColor != nil {
                self.invalidateCanvasTrace()
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Undo can restore the storage without invoking NSTextView.didChangeText().
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let notifications = NotificationCenter.default
        for name: Notification.Name in [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            notifications.removeObserver(self, name: name, object: nil)
            if let undo = window?.undoManager {
                notifications.addObserver(self, selector: #selector(didUndoOrRedo(_:)), name: name, object: undo)
            }
        }
    }

    @objc private func didUndoOrRedo(_ notification: Notification) {
        guard notification.object as? UndoManager === textView.undoManager else { return }
        textView.sizeChangeHandler?()
    }

    private func configureScrollView() {
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        contentView.drawsBackground = false
        wantsLayer = true
        layer?.masksToBounds = true
        contentView.wantsLayer = true
        contentView.layer?.masksToBounds = true
    }

    private func configureTextView() {
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.isFieldEditor = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesFindBar = false
        textView.importsGraphics = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.smartInsertDeleteEnabled = false

        textView.textContainerInset = NSSize(width: textInset, height: textInset)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.insertionPointColor = .white
    }

    func beginEditing(initialText: String) {
        textView.string = initialText
        if boxSize == .zero {
            boxSize = defaultBoxSize()
        }
        hasBegunEditing = true
        applyAttributes()
        let len = (textView.string as NSString).length
        textView.setSelectedRange(initialText.isEmpty ? NSRange(location: 0, length: 0) : NSRange(location: 0, length: len))
    }

    func focusTextView() {
        window?.makeFirstResponder(textView)
    }

    func containsCanvasPoint(_ pointInCanvas: CGPoint) -> Bool {
        frame.contains(pointInCanvas)
    }

    func resizeBox(to rect: CGRect) {
        manuallySizedWidth = true
        let previousChrome = Self.canvasChromeDirtyRect(for: frame)
        isBatchingGeometryUpdate = true
        imageOrigin = rect.origin
        boxSize = rect.size
        isBatchingGeometryUpdate = false
        updateFrameFromImageGeometry(previousChromeOverride: previousChrome)
    }

    private func attributes(at scale: CGFloat) -> [NSAttributedString.Key: Any] {
        let effective = max(1, fontSize * scale)
        let font = NSFont(name: fontName, size: effective)
            ?? NSFont.safeSystemFont(ofSize: effective, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
        ]
        return attrs
    }

    func drawGlyphTraceBehindText() {
        guard let glyphStrokeColor, !text.isEmpty else { return }
        let effective = max(1, fontSize * zoomScale)
        let font = NSFont(name: fontName, size: effective)
            ?? NSFont.safeSystemFont(ofSize: effective, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.clear,
            .strokeColor: glyphStrokeColor,
            .strokeWidth: Self.liveGlyphTraceStrokeWidth,
        ]
        (text as NSString).draw(
            with: frame.insetBy(dx: textInset, dy: textInset),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
    }

    private func applyAttributes() {
        layoutCache = AnnotationTextLayoutCache()
        let attrs = attributes(at: zoomScale)
        textView.typingAttributes = attrs
        if let storage = textView.textStorage, storage.length > 0 {
            storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
        }
        if hasBegunEditing {
            resizeToFit()
        }
    }

    private func defaultBoxSize() -> CGSize {
        CGSize(width: min(220, maxAutoWidth()), height: max(28, fontSize + 12))
    }

    private func minBoxSize() -> CGSize {
        CGSize(width: 60, height: max(28, fontSize + 12))
    }

    private func maxAutoWidth() -> CGFloat {
        guard let superview else { return 420 }
        let remaining = (superview.bounds.maxX - imageOrigin.x * zoomScale - 12) / max(zoomScale, 0.1)
        return max(minBoxSize().width, remaining)
    }

    private func resizeToFit() {
        guard hasBegunEditing, let storage = textView.textStorage else { return }

        let scale = max(zoomScale, 0.1)
        let minimum = minBoxSize()
        let inset = textInset * 2 / scale
        let limit = maxAutoWidth()
        let autoFit = !manuallySizedWidth && storage.length > 0
        let natural = autoFit ? naturalSize(storage, widthLimit: limit * scale) : nil
        let desired = natural.map { ceil($0.width / scale) + (textInset * 2 + 2) / scale }
            ?? (autoFit ? limit : boxSize.width)
        let width = manuallySizedWidth
            ? max(minimum.width, desired)
            : min(limit, max(minimum.width, desired))
        let height: CGFloat
        if storage.length == 0 {
            layoutCache = AnnotationTextLayoutCache()
            height = fontSize + inset
        } else if let natural, width >= desired {
            height = ceil(natural.height / scale) + inset
        } else {
            let contentWidth = max(1, width * scale - textInset * 2)
            height = ceil(wrappedHeight(storage, width: contentWidth) / scale) + inset
        }
        let fitted = CGSize(width: width, height: max(minimum.height, height))
        if boxSize == fitted {
            layoutTextView()
        } else {
            boxSize = fitted
        }
    }

    private func naturalSize(_ storage: NSTextStorage, widthLimit: CGFloat) -> CGSize? {
        // Rounding happens after conversion to image coordinates. Even a small
        // difference between layout engines can change the result by a point.
        func draw(_ text: NSAttributedString) -> CGSize {
            text.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).size
        }
        guard !needsEmptyLineMeasurement(storage) else { return draw(storage) }
        let caret = min(NSMaxRange(textView.selectedRange()), storage.length)
        return layoutCache.naturalSize(storage, caret: caret, widthLimit: widthLimit, draw: draw)
    }

    private func wrappedHeight(_ storage: NSTextStorage, width: CGFloat) -> CGFloat {
        let size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        func draw(_ text: NSAttributedString) -> CGFloat {
            text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        }

        // TextKit may break ligatures in narrow columns or choose a different empty-line font.
        guard storage.length <= AnnotationTextLayoutCache.maximumLocalLength,
              width >= 2 * max(1, fontSize * zoomScale), !needsEmptyLineMeasurement(storage) else {
            return draw(storage)
        }
        let caret = min(NSMaxRange(textView.selectedRange()), storage.length)
        return layoutCache.wrappedHeight(storage, caret: caret, width: width) {
            let used = isolatedSize(storage, size: size)
            // TextKit can clamp a fractional overflow to the column width
            // where NSString moves the final word to a new line.
            return used.width < width ? used.height : draw(storage)
        } local: { draw($0) }
    }

    private func isolatedSize(_ storage: NSAttributedString, size: CGSize) -> CGSize {
        // The live layout can retain old heights for lines outside the viewport,
        // even after ensureLayout. Measure a snapshot without disturbing marked text.
        let content = NSTextContentStorage()
        content.textStorage = nil
        content.attributedString = storage
        let layout = NSTextLayoutManager()
        let container = NSTextContainer(size: size)
        container.lineFragmentPadding = 0
        layout.textContainer = container
        content.addTextLayoutManager(layout)
        return withExtendedLifetime(content) {
            layout.ensureLayout(for: layout.documentRange)
            return layout.usageBoundsForTextContainer.size
        }
    }

    private func needsEmptyLineMeasurement(_ storage: NSTextStorage) -> Bool {
        let text = storage.string
        if text.first?.isNewline == true { return true }
        guard let newline = text.last, newline.isNewline else { return false }
        guard text.dropLast().last?.isNewline == false else { return true }
        // A fallback font on the final glyph may differ from the newline's font.
        var run = NSRange()
        _ = storage.attribute(.font, at: storage.length - 1, effectiveRange: &run)
        return run.location >= storage.length - newline.utf16.count
    }

    /// TextObject draws the trimmed text at image scale, with a fixed four-point
    /// inset. Check that exact layout once before discarding the live editor.
    func boxSizeForCommit(text: String) -> CGSize {
        guard !text.isEmpty else { return boxSize }
        let drawn = (text as NSString).boundingRect(
            with: CGSize(width: max(1, boxSize.width - textInset * 2), height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes(at: 1)
        )
        return CGSize(width: boxSize.width, height: max(boxSize.height, ceil(drawn.height) + textInset * 2))
    }

    private func updateFrameFromImageGeometry(previousChromeOverride: CGRect? = nil) {
        guard boxSize.width > 0, boxSize.height > 0 else { return }
        let scale = max(zoomScale, 0.1)
        let newFrame = CGRect(
            x: imageOrigin.x * scale,
            y: imageOrigin.y * scale,
            width: boxSize.width * scale,
            height: boxSize.height * scale
        )
        let previousChrome = previousChromeOverride ?? Self.canvasChromeDirtyRect(for: frame)
        if frame != newFrame {
            frame = newFrame
            layoutTextView()
            invalidateCanvasTrace(previousChromeOverride: previousChrome)
        }
    }

    private func layoutTextView() {
        let frame = CGRect(origin: .zero, size: bounds.size)
        if textView.frame != frame { textView.frame = frame }
        let size = NSSize(width: max(1, bounds.width - textInset * 2), height: CGFloat.greatestFiniteMagnitude)
        if textView.textContainer?.size != size { textView.textContainer?.size = size }
    }

    func invalidateCanvasTrace(previousChromeOverride: CGRect? = nil) {
        let currentChrome = Self.canvasChromeDirtyRect(for: frame)
        let previousChrome = previousChromeOverride ?? lastInvalidatedCanvasRect
        let dirtyRect: CGRect
        if previousChrome.isNull {
            dirtyRect = currentChrome
        } else if currentChrome.isNull {
            dirtyRect = previousChrome
        } else {
            dirtyRect = previousChrome.union(currentChrome)
        }
        lastInvalidatedCanvasRect = currentChrome
        guard !dirtyRect.isNull, !dirtyRect.isEmpty else { return }
        if let canvas = superview as? AnnotationCanvasNSView {
            canvas.invalidateLiveTextEditorRect(dirtyRect)
        } else {
            superview?.setNeedsDisplay(dirtyRect)
        }
    }
}

/// Reuse drawing metrics while the attributed paragraphs around the edit stay unchanged.
struct AnnotationTextLayoutCache {
    // Beyond this UTF-16 length AppKit's full drawing can differ from both a
    // paragraph slice and an isolated TextKit layout, even on the first edit.
    static let maximumLocalLength = 10_240

    private struct NaturalReference {
        let surroundingHeight: CGFloat
        var otherWidthBound: CGFloat
        var hasExactOtherWidth: Bool
    }

    private struct HeightReference {
        let width: CGFloat
        let surroundingHeight: CGFloat
    }

    private var before: NSAttributedString?
    private var after: NSAttributedString?
    private var natural: NaturalReference?
    private var wrapped: HeightReference?

    private mutating func context(
        _ text: NSAttributedString, caret: Int
    ) -> (paragraph: NSRange, slice: NSAttributedString)? {
        let string = text.string as NSString
        var start = 0, end = 0, contentsEnd = 0
        string.getParagraphStart(
            &start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: caret, length: 0)
        )
        // NSString can wrap a standalone paragraph differently at the exact
        // column boundary. Include the preceding nonempty line and the
        // next line so the slice keeps the same line-breaking context.
        let previous = string.rangeOfCharacter(
            from: .newlines.inverted, options: .backwards, range: NSRange(location: 0, length: start)
        )
        let left = previous.location == NSNotFound ? 0 : previous.location
        let right = min(text.length, end + 1)
        let context = string.lineRange(for: NSRange(location: left, length: right - left))
        guard context.length < text.length else { return nil }

        let prefix = text.attributedSubstring(from: NSRange(location: 0, length: start))
        let suffix = text.attributedSubstring(from: NSRange(location: contentsEnd, length: text.length - contentsEnd))
        if before?.isEqual(to: prefix) != true || after?.isEqual(to: suffix) != true {
            before = prefix
            after = suffix
            natural = nil
            wrapped = nil
        }

        return (NSRange(location: start, length: end - start), text.attributedSubstring(from: context))
    }

    mutating func wrappedHeight(
        _ text: NSAttributedString, caret: Int, width: CGFloat,
        full: () -> CGFloat, local: (NSAttributedString) -> CGFloat
    ) -> CGFloat {
        guard let part = context(text, caret: caret) else { return full() }
        let measured = local(part.slice)
        if let reference = wrapped, reference.width == width {
            return reference.surroundingHeight + measured
        }
        let exact = full()
        wrapped = exact >= measured ? HeightReference(width: width, surroundingHeight: exact - measured) : nil
        return exact
    }

    mutating func naturalSize(
        _ text: NSAttributedString, caret: Int, widthLimit: CGFloat = .greatestFiniteMagnitude,
        draw: (NSAttributedString) -> CGSize
    ) -> CGSize? {
        guard text.length <= Self.maximumLocalLength, let part = context(text, caret: caret) else { return draw(text) }
        let local = draw(part.slice)
        // A complete line already exceeds the available width. Only the wrapped layout will be used.
        guard local.width <= widthLimit else { return nil }
        if var cached = natural {
            // The original width is an upper bound for the unchanged lines.
            // Only a shrinking widest paragraph needs their exact width.
            if !cached.hasExactOtherWidth, local.width < cached.otherWidthBound {
                let others = NSMutableAttributedString(attributedString: text)
                others.deleteCharacters(in: part.paragraph)
                guard others.string.first?.isNewline != true else { return draw(text) }
                cached.otherWidthBound = draw(others).width
                cached.hasExactOtherWidth = true
                natural = cached
            }
            return CGSize(
                width: max(cached.otherWidthBound, local.width),
                height: cached.surroundingHeight + local.height
            )
        }
        let full = draw(text)
        guard full.height >= local.height else { return full }
        natural = NaturalReference(
            surroundingHeight: full.height - local.height,
            otherWidthBound: full.width, hasExactOtherWidth: local.width < full.width
        )
        return full
    }
}

@MainActor
private final class InlineTextView: NSTextView {
    var commitHandler: (() -> Void)?
    var sizeChangeHandler: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 {
            commitHandler?()
            return
        }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        sizeChangeHandler?()
    }
}
