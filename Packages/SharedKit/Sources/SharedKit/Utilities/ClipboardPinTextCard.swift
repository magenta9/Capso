import AppKit
import CoreText

struct ClipboardPinTextCard: Sendable {
    // An AppKit call already in progress cannot be preempted. Reserve one
    // worker for short replacements while a cancelled long card finishes.
    struct Workers: Sendable {
        static let shared = Workers()
        private static let shortTextLimit = 64

        private let short = BoundedBlockingExecutor(
            maxConcurrentOperations: 1,
            queueLabel: "com.capso.sharedkit.clipboard-pin-text.short"
        )
        private let long = BoundedBlockingExecutor(
            maxConcurrentOperations: 1,
            queueLabel: "com.capso.sharedkit.clipboard-pin-text.long"
        )

        func executor(for text: String) -> BoundedBlockingExecutor {
            text.utf16.count <= Self.shortTextLimit ? short : long
        }
    }

    // Resolve the AppKit font on the main actor. Only the immutable, thread-safe
    // Core Text font crosses workers. Each worker owns its attributed string.
    private struct CardFont: @unchecked Sendable {
        let value: CTFont

        @MainActor
        init() {
            value = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular) as CTFont
        }
    }

    private static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    private static let cornerRadius: CGFloat = 14

    private let padding = NSEdgeInsets(top: 24, left: 26, bottom: 24, right: 26)
    private let maxContentSize: CGSize
    private let font: CardFont
    private let foreground: NSColor?
    private let background: NSColor?
    private let willLayout: (@Sendable (Int) -> Void)?

    @MainActor
    init(visibleFrame: CGRect?, willLayout: (@Sendable (Int) -> Void)? = nil) {
        self.willLayout = willLayout
        font = CardFont()
        let screenWidth = visibleFrame?.width ?? NSScreen.main?.visibleFrame.width ?? 1440
        maxContentSize = CGSize(
            width: max(320, min(760, screenWidth * 0.72)),
            height: 8_000 - padding.top - padding.bottom
        )
        foreground = NSColor.labelColor.usingColorSpace(.sRGB)
        background = NSColor.textBackgroundColor.usingColorSpace(.sRGB)
    }

    func renderAsync(_ text: String, workers: Workers = .shared) async -> CGImage? {
        let image = try? await workers.executor(for: text).run { cancellation in
            autoreleasepool { render(text, cancellation: cancellation) }
        }
        return Task.isCancelled ? nil : image
    }

    func render(_ text: String, cancellation: BlockingCancellationFlag? = nil) -> CGImage? {
        guard cancellation?.isCancelled != true, let foreground else { return nil }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        // AppKit needs the full writing and shaping context, even for repeated
        // paragraphs. Local mutable storage gives it direct UTF-16 access.
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: font.value as NSFont,
            .foregroundColor: foreground,
            .paragraphStyle: paragraph,
        ])
        willLayout?(attributed.length)
        return renderNative(attributed, cancellation: cancellation)
    }

    @MainActor
    func render(_ attributed: NSAttributedString) -> CGImage? {
        renderNative(attributed, cancellation: nil)
    }

    private func renderNative(_ attributed: NSAttributedString, cancellation: BlockingCancellationFlag?) -> CGImage? {
        guard cancellation?.isCancelled != true else { return nil }
        let measured = attributed.boundingRect(
            with: NSSize(width: maxContentSize.width, height: .greatestFiniteMagnitude),
            options: Self.options
        )
        guard cancellation?.isCancelled != true else { return nil }
        let size = CGSize(
            width: max(320, ceil(min(measured.width, maxContentSize.width) + padding.left + padding.right)),
            height: max(120, ceil(min(measured.height, maxContentSize.height) + padding.top + padding.bottom))
        )
        guard let context = makeContext(size: size) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }

        background?.setFill()
        NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: size),
            xRadius: Self.cornerRadius,
            yRadius: Self.cornerRadius
        ).fill()
        guard cancellation?.isCancelled != true else { return nil }
        attributed.draw(with: NSRect(
            x: padding.left,
            y: padding.top,
            width: size.width - padding.left - padding.right,
            height: size.height - padding.top - padding.bottom
        ), options: Self.options)
        guard cancellation?.isCancelled != true else { return nil }
        return context.makeImage()
    }

    private func makeContext(size: CGSize) -> CGContext? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: Int(size.width) * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        return context
    }
}
