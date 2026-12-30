import OCRKit
import SwiftUI

@MainActor
@Observable
final class OCRSession {
    enum State: Equatable {
        case recognizing
        case ready
        case empty
        case failed(String)
    }

    var state: State = .recognizing
    private(set) var regions: [TextRegion] = []
    private(set) var links: [OCRContent.Link] = []
    var text = ""
    @ObservationIgnored var onCopy: ((String) -> Void)?
    @ObservationIgnored var onTranslate: ((String) -> Void)?
    @ObservationIgnored var onRetry: (() -> Void)?
    @ObservationIgnored var onOpen: ((URL) -> Void)?

    var canCopy: Bool {
        state == .ready && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canTranslate: Bool {
        state == .ready
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && onTranslate != nil
    }

    func copy() {
        guard canCopy else { return }
        onCopy?(text)
    }

    func translate() {
        guard canTranslate else { return }
        onTranslate?(text)
    }

    func retry() {
        guard case .failed = state else { return }
        state = .recognizing
        onRetry?()
    }

    func open(_ link: OCRContent.Link) {
        guard links.contains(where: { $0.url == link.url }) else { return }
        onOpen?(link.url)
    }

    func display(_ regions: [TextRegion], separator: String, links: [OCRContent.Link]) {
        self.links = links
        self.regions = regions
        text = OCRContent.joinedText(regions, separator: separator)
        state = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .ready
    }
}

struct OCRWindowView: View {
    let image: CGImage
    let session: OCRSession

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                OCRSourceImage(image: image, regions: session.regions)
                    .frame(width: floor(proxy.size.width / 2))
                Divider()
                result(compact: proxy.size.width <= 670)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
            }
        }
    }

    @ViewBuilder private func result(compact: Bool) -> some View {
        switch session.state {
        case .recognizing:
            ProgressView("Recognizing text…")
        case .ready:
            OCRTranscript(session: session, compact: compact)
                .background(PaperTextEditor.background(for: scheme))
        case .empty:
            ContentUnavailableView("No text detected", systemImage: "text.viewfinder")
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(verbatim: message).multilineTextAlignment(.center).textSelection(.enabled)
                Button("Retry", action: session.retry)
                    .buttonStyle(.bordered)
            }
            .padding(24)
        }
    }
}

struct OCRSourceImage: View {
    let image: CGImage
    let regions: [TextRegion]
    @State private var originalSize = false

    static func fittedScale(image: CGSize, viewport: CGSize) -> CGFloat {
        let width = viewport.width / image.width
        let height = viewport.height / image.height
        // A scrolling screenshot or a subtitle strip can be tens of screens tall.
        // Keep it readable at the pane width and let the user scroll down.
        return width > 1.5 * height ? width : min(width, height)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = CGSize(width: image.width, height: image.height)
            let fitted = Self.fittedScale(image: size, viewport: proxy.size)
            let scale = originalSize ? 1 : fitted
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: size.width * scale, height: size.height * scale)
                    .overlay {
                        Canvas { context, _ in
                            var outlines = Path()
                            let transform = CGAffineTransform(scaleX: scale, y: scale)
                            for region in regions {
                                outlines.addRoundedRect(
                                    in: region.boundingBox.applying(transform),
                                    cornerSize: CGSize(width: 3, height: 3)
                                )
                            }
                            context.stroke(outlines, with: .color(.blue.opacity(0.6)), lineWidth: 1)
                        }
                    }
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                    .onTapGesture(count: 2) { originalSize.toggle() }
            }
            .overlay(alignment: .bottomTrailing) {
                if fitted < 1 || originalSize {
                    let title = originalSize ? String(localized: "Fit") : String(localized: "Original Size")
                    Button { originalSize.toggle() } label: {
                        Image(systemName: originalSize ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass")
                            .frame(width: 28, height: 28)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(title)
                    .accessibilityLabel(Text(title))
                    .padding(8)
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct OCRTranscript: View {
    let session: OCRSession
    let compact: Bool

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(); counts }
                VStack(alignment: .leading, spacing: 3) { title; counts }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            PaperTextEditor(initialText: session.text, label: String(localized: "Recognized Text"), compact: compact) {
                session.text = $0
            }
            .padding(.horizontal, compact ? 12 : 15)
            .padding(.top, 1)
            .padding(.bottom, compact ? 14 : 16)
            if !session.links.isEmpty {
                linkActions
            }
            ViewThatFits(in: .horizontal) {
                actions
                actions.labelStyle(.titleOnly).controlSize(.small)
                actions.labelStyle(.iconOnly)
            }
            .padding(12)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if session.onTranslate != nil {
                Button(action: session.translate) {
                    Label("Translate", systemImage: "character.bubble")
                }
                .buttonStyle(.bordered)
                .disabled(!session.canTranslate)
                .help(String(localized: "Translate") + " (⌘T)")
                Text(verbatim: "⌘T")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer()
            Text(verbatim: "⌘↩")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Button(action: session.copy) {
                Label("Copy & Close", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!session.canCopy)
            .help(String(localized: "Copy & Close") + " (⌘↩)")
        }
    }

    private var title: some View {
        Text("Recognized Text").font(.headline)
    }

    private var counts: some View {
        Text("\(session.regions.count) regions · \(session.text.count) chars")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private var linkActions: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(session.links) { link in
                    Button {
                        session.open(link)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: link.isQRCode ? "qrcode" : "link")
                            Text(verbatim: link.url.absoluteString)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 186)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2)
                        }
                        .font(.callout)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .help(link.url.absoluteString)
                    .accessibilityLabel(link.isQRCode ? Text("QR Code") : Text("Open Link"))
                    .accessibilityValue(Text(verbatim: link.url.absoluteString))
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 28)
        .padding(.bottom, 10)
    }
}
