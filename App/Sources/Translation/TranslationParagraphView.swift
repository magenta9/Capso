import AppKit
import SwiftUI

/// One selection spans the whole response, while TextKit can reuse the layout
/// of paragraphs before the edited range. The panel owns the scroll view.
struct TranslationParagraphView: NSViewRepresentable, Equatable {
    let text: String

    // SwiftUI must also deliver revisions that compare equal under Unicode normalization.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.count == rhs.text.utf8.count && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    private static let attributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
    }()

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityLabel(String(localized: "TRANSLATION"))
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        guard let storage = view.textStorage else { return }
        let previous = storage.string.utf8
        // Compare exact bytes: a delta can extend the last grapheme or complete a CRLF.
        if text.utf8.starts(with: previous) {
            guard text.utf8.count > previous.count else { return }
            let suffix = String(decoding: text.utf8.dropFirst(previous.count), as: UTF8.self)
            storage.append(NSAttributedString(string: suffix, attributes: Self.attributes))
        } else if previous.starts(with: text.utf8),
                  String(decoding: previous.dropFirst(text.utf8.count), as: UTF8.self).allSatisfy(\.isWhitespace) {
            let end = text.utf16.count
            storage.deleteCharacters(in: NSRange(location: end, length: storage.length - end))
        } else {
            let selection = normalizedSelection(view.selectedRange(), from: storage.string)
            storage.setAttributedString(NSAttributedString(string: text, attributes: Self.attributes))
            if let selection { view.setSelectedRange(selection) }
        }
        view.invalidateIntrinsicContentSize()
    }

    // The provider trims the response and the paragraph parser trims each line and
    // joins them with LF. Match all previously displayed content in order. The
    // final response may append more text before the next streaming layout.
    private func normalizedSelection(_ range: NSRange, from original: String) -> NSRange? {
        guard range.length > 0, let selection = Range(range, in: original) else { return nil }
        var remaining = text[...]
        var mapped = NSRange()
        for index in original.indices {
            let character = original[index]
            if let next = remaining.first,
               character.utf8.elementsEqual(next.utf8) || (character.isNewline && next == "\n") {
                if index < selection.lowerBound {
                    mapped.location += next.utf16.count
                } else if index < selection.upperBound {
                    mapped.length += next.utf16.count
                }
                remaining.removeFirst()
                continue
            }
            // An append can extend the last grapheme without changing the selection before it.
            if index >= selection.upperBound, original.index(after: index) == original.endIndex,
               remaining.first?.utf8.starts(with: character.utf8) == true {
                break
            }
            guard character.isWhitespace else { return nil }
            if remaining.isEmpty || remaining.startIndex == text.startIndex { continue }
            guard !character.isNewline,
                  remaining.first?.isNewline == true || text[text.index(before: remaining.startIndex)].isNewline
            else { return nil }
        }
        return mapped.length > 0 ? mapped : nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        if container.containerSize.width != width {
            container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
        let bottom = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: ceil(bottom))
    }
}
