import AppKit
import Observation
import SharedKit
import SwiftUI

enum CaptureResultMetrics {
    static let panelSize = CGSize(width: 288, height: 200)
    static let mediaSize = CGSize(width: 268, height: 142)
    static let radius: CGFloat = 14
}

@MainActor
@Observable
final class CaptureDelivery {
    enum Action {
        case copy, save

        var title: String {
            self == .copy ? String(localized: "Copying…") : String(localized: "Saving…")
        }

        var success: String {
            self == .copy ? String(localized: "Copied") : String(localized: "Saved")
        }

        var failure: String {
            self == .copy ? String(localized: "Copy failed") : String(localized: "Save failed")
        }
    }

    struct Failure {
        let action: Action
        let reason: String?
        let destination: URL?
    }

    private(set) var active: Action?
    private(set) var succeeded: Action?
    private(set) var failure: Failure?
    var failed: Action? { failure?.action }
    var failureReason: String? { failure?.reason }
    private(set) var progress: Double?
    private var attempt = 0
    var isBusy: Bool { active != nil }

    @discardableResult
    func begin(_ action: Action) -> Int? {
        guard active == nil else { return nil }
        clearFailure()
        succeeded = nil
        active = action
        progress = nil
        attempt += 1
        return attempt
    }

    func update(_ value: Double, for id: Int) {
        guard id == attempt, isBusy, value.isFinite else { return }
        progress = min(1, max(progress ?? 0, value))
    }

    func finish(showSuccess: Bool = true) {
        succeeded = showSuccess ? active : nil
        active = nil
        progress = nil
    }

    func fail(_ reason: String? = nil, destination: URL? = nil) {
        guard let active else { return }
        failure = Failure(action: active, reason: reason, destination: destination)
        finish(showSuccess: false)
    }

    func cancel(restoring previous: Failure?) {
        finish(showSuccess: false)
        failure = previous
    }

    func retry(copy: () -> Void, save: () -> Void, saveAs: (() -> Void)?) {
        guard let failure else { return }
        switch failure.action {
        case .copy: copy()
        case .save:
            // Ask again before replacing a file that may have changed since the failed write.
            if failure.destination != nil { saveAs?() } else { save() }
        }
    }

    func clearSuccess() {
        succeeded = nil
    }

    func clearFailure() {
        failure = nil
    }
}

/// Wrapping action row for `DeliveryFailureBar` so localized buttons never clip
/// on narrow widths (such as Compact `180×101`) or verbose locales (`de`, `fr`, `ru`, `pt-BR`).
struct DeliveryFailureActionFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 5
    var trailingAlignLastOnSingleRow = true

    struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        guard !rows.isEmpty else { return .zero }
        let totalHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        let measuredWidth = rows.map(\.width).max() ?? 0
        let width = maxWidth.isFinite ? maxWidth : measuredWidth
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        let splitSingleRow = trailingAlignLastOnSingleRow && rows.count == 1
        for row in rows {
            var x = bounds.minX
            for (offset, index) in row.indices.enumerated() {
                let size = row.sizes[offset]
                let isTrailingPinned = splitSingleRow
                    && row.indices.count >= 2
                    && offset == row.indices.count - 1
                let itemX = isTrailingPinned ? max(x, bounds.maxX - size.width) : x
                let itemY = y + (row.height - size.height) / 2
                subviews[index].place(
                    at: CGPoint(x: itemX, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        guard !subviews.isEmpty else { return [] }
        var rows: [Row] = []
        var current = Row()

        for (index, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            if maxWidth.isFinite && size.width > maxWidth {
                size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                size.width = min(size.width, maxWidth)
            }

            let candidateWidth = current.indices.isEmpty
                ? size.width
                : current.width + horizontalSpacing + size.width

            if !current.indices.isEmpty && candidateWidth > maxWidth {
                rows.append(current)
                current = Row(indices: [index], sizes: [size], width: size.width, height: size.height)
            } else {
                current.indices.append(index)
                current.sizes.append(size)
                current.width = candidateWidth
                current.height = max(current.height, size.height)
            }
        }

        if !current.indices.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

/// Unified inline delivery failure bar shared across Copy, Save, and Cloud Upload errors.
struct DeliveryFailureBar: View {
    struct Model {
        let title: String
        let reason: String?
        let secondaryTitle: String?
        let onSecondary: (() -> Void)?
        let onRetry: () -> Void
        let dismissLabel: String
        let usesCloseIconForDismiss: Bool
        let onDismiss: () -> Void
        var retryLabel: String = String(localized: "Retry")
    }

    let model: Model
    var maxReasonHeight: CGFloat = 52

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CapsoPalette.darkWarning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if let reason = model.reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        FailureReason(message: reason)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.76))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(maxHeight: maxReasonHeight)
                            .help(reason)
                    }
                }
            }

            DeliveryFailureActionFlowLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                if let secondaryTitle = model.secondaryTitle, let onSecondary = model.onSecondary {
                    Button(secondaryTitle, action: onSecondary)
                        .buttonStyle(RecoveryButtonStyle(primary: false, compact: true, surface: .darkHUD))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                Button(model.retryLabel, action: model.onRetry)
                    .buttonStyle(RecoveryButtonStyle(primary: true, compact: true, surface: .darkHUD))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if model.usesCloseIconForDismiss {
                    FloatingCloseButton(label: model.dismissLabel, style: .darkHUD, action: model.onDismiss)
                } else {
                    Button(model.dismissLabel, action: model.onDismiss)
                        .buttonStyle(RecoveryButtonStyle(primary: false, compact: true, surface: .darkHUD))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .capsoDarkHUDGlass(cornerRadius: 9, shadowRadius: 6, shadowY: 2)
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(CapsoPalette.darkWarning.opacity(0.38), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }
}

struct CaptureResultCard<Media: View, Caption: View, Actions: View>: View {
    var cardSize: QuickAccessCardSize = .default
    let delivery: CaptureDelivery
    var page: CapturePreviewPage?
    var confirmingDiscard = false
    var isUploading = false
    var uploadFailure: UploadFailureToast?
    var onSaveAs: (() -> Void)?
    var onBack: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
    let onCopy: () -> Void
    let onSave: () -> Void
    let onClose: () -> Void
    var onKeep: () -> Void = {}
    var onDiscard: () -> Void = {}
    @ViewBuilder let media: () -> Media
    @ViewBuilder let caption: () -> Caption
    @ViewBuilder let actions: () -> Actions

    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    private var isCollapsed: Bool { page?.isCollapsed ?? false }
    private var revealed: Bool { !isCollapsed && (isHovering || (appearsActive && isFocused) || voiceOver) }
    private let shape = RoundedRectangle(cornerRadius: CaptureResultMetrics.radius, style: .continuous)
    private let mediaShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

    private var deliveryFailureModel: DeliveryFailureBar.Model? {
        guard !confirmingDiscard, let failed = delivery.failed else { return nil }
        let showSaveAs = failed == .save && delivery.failure?.destination == nil && onSaveAs != nil
        return DeliveryFailureBar.Model(
            title: failed.failure,
            reason: delivery.failureReason,
            secondaryTitle: showSaveAs ? String(localized: "Save As…") : nil,
            onSecondary: showSaveAs ? onSaveAs : nil,
            onRetry: { delivery.retry(copy: onCopy, save: onSave, saveAs: onSaveAs) },
            dismissLabel: String(localized: "Back"),
            usesCloseIconForDismiss: false,
            onDismiss: {
                delivery.clearFailure()
                onBack()
            }
        )
    }

    private var uploadFailureModel: DeliveryFailureBar.Model? {
        guard !confirmingDiscard, deliveryFailureModel == nil, let uploadFailure, !delivery.isBusy else {
            return nil
        }
        return DeliveryFailureBar.Model(
            title: String(localized: "Upload failed"),
            reason: uploadFailure.message,
            secondaryTitle: nil,
            onSecondary: nil,
            onRetry: uploadFailure.onRetry,
            dismissLabel: String(localized: "Dismiss upload error"),
            usesCloseIconForDismiss: true,
            onDismiss: uploadFailure.onDismiss
        )
    }

    private var hasAnyActiveFailure: Bool {
        deliveryFailureModel != nil || uploadFailureModel != nil
    }

    private var belowThumbnailFailure: DeliveryFailureBar.Model? {
        if let deliveryFailureModel {
            return deliveryFailureModel
        }
        if cardSize == .small {
            return uploadFailureModel
        }
        return nil
    }

    private var overlaidUploadFailure: DeliveryFailureBar.Model? {
        guard cardSize == .default else { return nil }
        return uploadFailureModel
    }

    var body: some View {
        let mediaSize = cardSize.thumbnailSize
        let hasPages = (page?.count ?? 1) > 1
        VStack(spacing: 8) {
            media()
                .frame(width: mediaSize.width, height: mediaSize.height)
                .clipShape(mediaShape)
                .overlay(mediaShape.stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                .disabled(delivery.isBusy || confirmingDiscard)
                .overlay(alignment: .bottom) {
                    if let overlaidUploadFailure {
                        DeliveryFailureBar(model: overlaidUploadFailure, maxReasonHeight: 34)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                    } else if cardSize == .small && !confirmingDiscard && !delivery.isBusy && !hasAnyActiveFailure {
                        actions()
                            .padding(.bottom, 3)
                            .opacity((revealed || isUploading) ? 1 : 0)
                            .allowsHitTesting(revealed || isUploading)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let page, hasPages, !confirmingDiscard {
                        pageControls(page)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if confirmingDiscard {
                        discardPrompt
                    } else if revealed && !delivery.isBusy && !isUploading {
                        FloatingCloseButton(overImage: true, style: .darkHUD, action: onClose).padding(7)
                    }
                }
            if let belowThumbnailFailure {
                DeliveryFailureBar(model: belowThumbnailFailure)
                    .frame(width: mediaSize.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 34)
            } else if confirmingDiscard && cardSize == .small {
                compactDiscardFooter
                    .frame(width: mediaSize.width, height: 28)
            } else if cardSize == .default {
                footer.frame(height: 34)
            }
        }
        .padding(8)
        .accessibilityHidden(isCollapsed)
        .frame(width: cardSize.panelSize.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height in
            page?.onHeightChange?(height)
        }
        .capsoDarkHUDGlass(cornerRadius: CaptureResultMetrics.radius)
        .overlay(alignment: .top) {
            if isCollapsed {
                collapsedGrabber
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: revealed)
        .onHover {
            isHovering = $0
            onHoverChanged($0)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .background {
            if !delivery.isBusy && !isUploading {
                Button {
                    EscapeKeyPressSwallower.shared.swallowRemainder(of: NSApp.currentEvent)
                    confirmingDiscard ? onKeep() : onClose()
                } label: { EmptyView() }
                .keyboardShortcut(.escape, modifiers: [])
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private var collapsedGrabber: some View {
        let count = max(1, page?.totalCardCount ?? 1)
        let label = count == 1
            ? String(localized: "1 capture")
            : String(localized: "\(count) captures")
        return Button {
            page?.onExpand?()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.75))
                Text(label)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 18)
            .capsoDarkHUDGlass(cornerRadius: 999, shadowRadius: 3, shadowY: 1)
            .frame(maxWidth: .infinity)
            .frame(height: CaptureResultPanel.collapsedPeekHeight, alignment: .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click or swipe up to show")
        .accessibilityLabel(Text(label))
    }

    private func pageControls(_ page: CapturePreviewPage) -> some View {
        HStack(spacing: 0) {
            Button { page.select?(page.index - 1) } label: {
                Label("Newer previews", systemImage: "chevron.left").frame(width: 24, height: 24)
            }
            .disabled(page.index == 0)
            Text("\(page.index + 1) / \(page.count)").monospacedDigit()
            Button { page.select?(page.index + 1) } label: {
                Label("Older previews", systemImage: "chevron.right").frame(width: 24, height: 24)
            }
            .disabled(page.index == page.count - 1)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Color.white)
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .capsoDarkHUDGlass(cornerRadius: 999, shadowRadius: 4, shadowY: 1)
        .padding(.leading, 7)
        .padding(.top, cardSize == .small ? 0 : 7)
    }

    private var discardPrompt: some View {
        VStack(spacing: cardSize == .small ? 3 : 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(cardSize == .small ? .caption : .body)
                .foregroundStyle(CapsoPalette.darkWarning)
            Text("Discard unsaved recording?")
                .font(cardSize == .small ? .caption.weight(.semibold) : .headline)
                .minimumScaleFactor(0.85)
            Text("This will delete the original recording.")
                .font(cardSize == .small ? .caption2 : .callout)
                .minimumScaleFactor(0.85)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(cardSize == .small ? 6 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.8), in: mediaShape)
    }

    private var compactDiscardFooter: some View {
        HStack(spacing: 4) {
            Button("Discard", role: .destructive, action: onDiscard)
            Spacer(minLength: 0)
            Button("Keep", action: onKeep)
                .keyboardShortcut(.defaultAction)
            Button("Save", action: onSave)
                .keyboardShortcut("s", modifiers: .command)
        }
        .controlSize(.mini)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    @ViewBuilder
    private var footer: some View {
        if confirmingDiscard {
            HStack(spacing: 8) {
                Button("Discard", role: .destructive, action: onDiscard)
                Spacer(minLength: 0)
                Button("Keep", action: onKeep).keyboardShortcut(.defaultAction)
                Button("Save", action: onSave)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .controlSize(.small)
        } else if let active = delivery.active {
            HStack(spacing: 8) {
                if let progress = delivery.progress {
                    Text(active.title)
                    ProgressView(value: progress).progressViewStyle(.linear)
                    Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text(active.title)
                }
            }
            .font(.callout)
            .padding(.horizontal, 6)
        } else if let succeeded = delivery.succeeded {
            Label(succeeded.success, systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
                .task {
                    try? await Task.sleep(for: .seconds(1.2))
                    if !Task.isCancelled { delivery.clearSuccess() }
                }
        } else {
            ZStack {
                caption()
                    .opacity((revealed || isUploading) ? 0 : 1)
                    .accessibilityHidden((revealed || isUploading) && !voiceOver)
                actions()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .opacity((revealed || isUploading) ? 1 : 0)
                    .allowsHitTesting(revealed || isUploading)
            }
        }
    }
}

struct CaptureResultCaption: View {
    let saved: Bool
    let metadata: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Label {
                Text(saved ? String(localized: "Captured") : String(localized: "Unsaved"))
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: saved ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(saved ? Color.green : CapsoPalette.darkWarning)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text(metadata)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .fixedSize()
                Text(metadata)
                    .font(.system(size: 10, weight: .medium).monospacedDigit().width(.condensed))
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(.secondary)
            .help(metadata)
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }
}

struct CaptureResultTool: View {
    let icon: String
    var primary = false
    var succeeded = false
    var hovered = false
    var buttonSize: CGSize = CGSize(width: 29, height: 28)

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: buttonSize.width < 27 ? 12 : 14, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(primary ? Color.white : succeeded ? Color.green : Color.white.opacity(hovered ? 0.98 : 0.84))
            .frame(width: buttonSize.width, height: buttonSize.height)
            .background(
                primary ? CapsoPalette.darkAccent.opacity(hovered ? 1.0 : 0.92) : (hovered ? CapsoPalette.darkHUDControlHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
    }
}
