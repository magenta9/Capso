// App/Sources/QuickAccess/QuickAccessView.swift
import SwiftUI
import AppKit
import CaptureKit
import os
import SharedKit

extension QuickAccessCardSize {
    var thumbnailSize: CGSize {
        switch self {
        case .small: CGSize(width: 160, height: 85)
        case .default: CGSize(width: 268, height: 142)
        }
    }

    var panelSize: CGSize {
        let captionHeight: CGFloat = self == .small ? 0 : 34 + 8
        return CGSize(width: thumbnailSize.width + 20, height: thumbnailSize.height + 16 + captionHeight)
    }
}

struct QuickAccessView: View {
    let cardSize: QuickAccessCardSize
    let thumbnail: NSImage
    let captureImage: CGImage
    let pixelScale: CGFloat             // pixels per point, written to files as DPI
    let dimensions: String           // e.g. "1920×1080"
    let capturedAt: Date
    let sourceAppName: String?
    let sourceWindowTitle: String?
    let screenshotOutput: ScreenshotOutputOptions
    let screenshotFilenameTemplate: String
    let targetLanguageDisplay: String?  // e.g. "Simplified Chinese"
    let onCopy: () -> Void
    let onSave: () -> Void
    let onSaveAs: () -> Void
    let onRetrySaveAs: () -> Void
    let onAnnotate: () -> Void
    let onOCR: () -> Void
    let onTranslate: () -> Void
    let onPin: () -> Void
    let onPreview: () -> Void
    var onShowInFinder: (() -> Void)? = nil
    let onDragStarted: () -> Void
    let onDragEnded: (Bool) -> Void
    let onHoverChanged: (Bool) -> Void
    let onClose: () -> Void
    var dragFileStore: QuickAccessDragFileStore = .shared
    let preferredFileState: QuickAccessPreferredFileState

    var delivery = CaptureDelivery()
    var page: CapturePreviewPage?
    var onFailureDismissed: () -> Void = {}
    @State private var isCardHovered = false
    @State private var dragFileID: UUID?
    @State private var dragPreparationTask: Task<Void, Never>?
    @State private var cardHoverPreparationTask: Task<Void, Never>?
    @State private var dragError: QuickAccessDragFileStoreError?
    @State private var didDropDragFile = false

    private enum HoverAction: Hashable {
        case copy, save, annotate, pin
    }

    private var canShowInFinder: Bool {
        onShowInFinder != nil && preferredFileState.canShowInFinder && preferredFileState.file?.currentURL != nil
    }

    var body: some View {
        CaptureResultCard(
            cardSize: cardSize,
            delivery: delivery,
            page: page,
            onSaveAs: onSaveAs,
            onRetrySaveAs: onRetrySaveAs,
            onBack: onFailureDismissed,
            onHoverChanged: { hovering in
                isCardHovered = hovering
                onHoverChanged(hovering)
                handleCardHoverChanged(hovering)
            },
            onCopy: onCopy,
            onSave: onSave,
            onClose: onClose
        ) {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFit()
                .frame(width: cardSize.thumbnailSize.width, height: cardSize.thumbnailSize.height)
                .background(Color.black)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onPreview)
                .overlay {
                    if dragError == nil {
                        dragSource(onDoubleClick: onPreview)
                    }
                }
                .overlay(alignment: .bottom) {
                    if isCardHovered && dragError == nil && cardSize == .default {
                        Capsule()
                            .fill(Color.white.opacity(0.65))
                            .frame(width: 28, height: 3)
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .padding(.bottom, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(Text(dragError == nil
                    ? "Drag into another app, or double-click to preview"
                    : "Double-click to preview"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Screenshot preview"))
                .accessibilityHint(Text(dragError == nil
                    ? "Double-click to enlarge preview, or drag it into another app"
                    : "Double-click to enlarge preview"))
                .accessibilityAction(named: Text("Preview"), onPreview)
        } caption: {
            if page?.isVisible ?? true {
                TimelineView(.periodic(from: capturedAt, by: 15)) { context in
                    let time = Self.relativeTime(for: capturedAt, now: context.date)
                    CaptureResultCaption(saved: true, metadata: "\(dimensions) · \(time)")
                }
            } else {
                let time = Self.relativeTime(for: capturedAt, now: Date())
                CaptureResultCaption(saved: true, metadata: "\(dimensions) · \(time)")
            }
        } actions: {
            if cardSize == .small {
                compactToolbar
            } else {
                toolbar
            }
        }
        .onAppear {
            if preferredFileState.dragPreparationRequestCount > 0 {
                prepareDragFileIfNeeded()
            }
        }
        .onChange(of: preferredFileState.dragPreparationRequestCount) { _, count in
            if count > 0 {
                prepareDragFileIfNeeded()
            }
        }
        .onDisappear {
            cleanupPreparedDragFile()
        }
    }

    private struct RelativeTimeCacheKey: Hashable, Sendable {
        let localeID: String
        let unitKind: UInt8
        let value: Int
    }

    private struct RelativeTimeCacheState {
        let formatter: RelativeDateTimeFormatter
        var entries: [RelativeTimeCacheKey: String] = [:]
    }

    private nonisolated static let relativeTimeCache = OSAllocatedUnfairLock<RelativeTimeCacheState>(
        uncheckedState: {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            return RelativeTimeCacheState(formatter: formatter)
        }()
    )

    static func relativeTime(for date: Date, now: Date) -> String {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 15 else { return String(localized: "Just now") }

        let totalSeconds = Int(elapsed)
        let unitKind: UInt8
        let bucketValue: Int
        let quantizedDelta: TimeInterval
        if totalSeconds < 60 {
            unitKind = 0
            bucketValue = totalSeconds
            quantizedDelta = TimeInterval(totalSeconds)
        } else if totalSeconds < 3600 {
            unitKind = 1
            bucketValue = totalSeconds / 60
            quantizedDelta = TimeInterval(bucketValue * 60)
        } else if totalSeconds < 86_400 {
            unitKind = 2
            bucketValue = totalSeconds / 3600
            quantizedDelta = TimeInterval(bucketValue * 3600)
        } else {
            unitKind = 3
            bucketValue = totalSeconds / 86_400
            quantizedDelta = TimeInterval(bucketValue * 86_400)
        }

        let key = RelativeTimeCacheKey(
            localeID: Locale.current.identifier,
            unitKind: unitKind,
            value: bucketValue
        )
        return relativeTimeCache.withLockUnchecked { state in
            if let cached = state.entries[key] {
                return cached
            }
            if state.entries.count >= 256 {
                state.entries.removeAll(keepingCapacity: true)
            }
            let formatted = state.formatter.localizedString(fromTimeInterval: -quantizedDelta)
            state.entries[key] = formatted
            return formatted
        }
    }

    private var compactToolbar: some View {
        let compactSize = CGSize(width: 26, height: 26)
        return HStack(spacing: 1) {
            ForEach(visibleActions, id: \.self) { visibleTool($0, buttonSize: compactSize) }
            overflowMenu(buttonSize: compactSize)
        }
        .padding(2)
        .capsoDarkHUDGlass(cornerRadius: 8, shadowRadius: 4, shadowY: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Quick Access actions"))
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            ForEach(visibleActions, id: \.self) { action in
                if action == .pin {
                    toolDivider
                }
                visibleTool(action)
            }
            toolDivider
            overflowMenu()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Quick Access actions"))
    }

    private var visibleActions: [QuickAccessActionKind] {
        QuickAccessMenuAction.visibleToolbarActions
    }

    @ViewBuilder
    private func visibleTool(
        _ action: QuickAccessActionKind,
        buttonSize: CGSize = CGSize(width: 29, height: 28)
    ) -> some View {
        switch action {
        case .copy:
            toolButton(.copy, icon: "doc.on.doc", buttonSize: buttonSize) {
                onCopy()
            }
        case .save:
            toolButton(.save, icon: "square.and.arrow.down", isPrimary: true, buttonSize: buttonSize) {
                NSEvent.modifierFlags.contains(.option) ? onSaveAs() : onSave()
            }
        case .annotate:
            toolButton(.annotate, icon: "pencil.tip.crop.circle", buttonSize: buttonSize) {
                onAnnotate()
            }
        case .pin:
            toolButton(.pin, icon: "pin", buttonSize: buttonSize) {
                onPin()
            }
        case .drag, .ocr, .translate:
            EmptyView()
        }
    }

    private func overflowMenu(buttonSize: CGSize = CGSize(width: 29, height: 28)) -> some View {
        let sections = QuickAccessMenuAction.overflowMenuSections(
            canShowInFinder: canShowInFinder
        )
        return QuickAccessHoverMenu(
            icon: "ellipsis",
            helpText: String(localized: "More actions"),
            buttonSize: buttonSize
        ) {
            ForEach(Array(sections.enumerated()), id: \.offset) { sectionIndex, section in
                if sectionIndex > 0 {
                    Divider()
                }
                ForEach(section) { action in
                    overflowItem(for: action)
                }
            }
        }
    }

    @ViewBuilder
    private func overflowItem(for action: QuickAccessMenuAction) -> some View {
        let title = action.title(
            targetLanguageDisplay: targetLanguageDisplay,
            includeTargetLanguage: action == .translate
        )
        let button = Button {
            performMenuAction(action)
        } label: {
            Label(title, systemImage: action.symbol)
        }
        if let shortcut = action.swiftUIShortcut {
            button.keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
        } else {
            button
        }
    }

    private func performMenuAction(_ action: QuickAccessMenuAction) {
        switch action {
        case .copy: onCopy()
        case .save: onSave()
        case .saveAs: onSaveAs()
        case .annotate:
            onAnnotate()
        case .ocr: onOCR()
        case .translate: onTranslate()
        case .pin: onPin()
        case .showInFinder: onShowInFinder?()
        case .close:
            onClose()
        }
    }

    private func dragSource(onDoubleClick: (() -> Void)? = nil) -> QuickAccessDragSourceView {
        QuickAccessDragSourceView(
            thumbnail: thumbnail,
            dragImageSize: cardSize.thumbnailSize,
            fileURLProvider: dragFileURL,
            readyFileURLProvider: readyDragFileURL,
            asyncFileURLProvider: asyncDragFileURL,
            onPrepareDrag: { prepareDragFileIfNeeded() },
            dragImageProvider: { thumbnail },
            onDoubleClick: onDoubleClick,
            onDragStarted: onDragStarted,
            onDragEnded: { dropped in
                if dropped { didDropDragFile = true }
                onDragEnded(dropped)
            }
        )
    }

    private func handleCardHoverChanged(_ hovering: Bool) {
        cardHoverPreparationTask?.cancel()
        cardHoverPreparationTask = nil
        // Keep disk validation off the hover transition. Even a warm file
        // may have been replaced since the previous hover.
        guard hovering, dragPreparationTask == nil else { return }
        cardHoverPreparationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            cardHoverPreparationTask = nil
            prepareDragFileIfNeeded()
        }
    }

    private func readyDragFileURL() -> URL? {
        if let url = preferredFileState.file?.currentURL,
           QuickAccessDragFileStore.fileURLMatchesOutput(url, output: screenshotOutput) {
            return url
        }
        guard let dragFileID else { return nil }
        return dragFileStore.cachedFileURL(for: dragFileID, output: screenshotOutput)
    }

    private func asyncDragFileURL() async -> URL? {
        if let ready = readyDragFileURL() { return ready }
        prepareDragFileIfNeeded(ignoreAutoSavePending: true)
        await dragPreparationTask?.value
        // The file may have changed while this caller was suspended.
        return Task.isCancelled ? nil : readyDragFileURL()
    }

    private func managedDragFileID() -> UUID {
        if let dragFileID { return dragFileID }
        let id = UUID()
        dragFileID = id
        return id
    }

    private func dragFileURL() -> URL? {
        if let ready = readyDragFileURL() { return ready }
        do {
            _ = try dragFileStore.fileURL(
                for: captureImage, id: managedDragFileID(), output: screenshotOutput,
                date: capturedAt, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle,
                template: screenshotFilenameTemplate, pixelScale: pixelScale
            )
            dragError = nil
            return readyDragFileURL()
        } catch {
            dragError = error as? QuickAccessDragFileStoreError ?? .storageUnavailable
            return nil
        }
    }

    private func prepareDragFileIfNeeded(ignoreAutoSavePending: Bool = false) {
        if readyDragFileURL() != nil {
            dragError = nil
            return
        }
        guard ignoreAutoSavePending || !preferredFileState.isAutoSavePending,
              dragPreparationTask == nil else { return }

        let id = managedDragFileID()
        dragPreparationTask = Task { @MainActor in
            defer { if dragFileID == id { dragPreparationTask = nil } }
            do {
                _ = try await dragFileStore.prepareFileURL(
                    for: captureImage, id: id, output: screenshotOutput,
                    date: capturedAt, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle,
                    template: screenshotFilenameTemplate, pixelScale: pixelScale
                )
                guard !Task.isCancelled else { return }
                dragError = nil
            } catch {
                guard !Task.isCancelled else { return }
                dragError = error as? QuickAccessDragFileStoreError ?? .storageUnavailable
            }
        }
    }

    private func cleanupPreparedDragFile() {
        cardHoverPreparationTask?.cancel()
        cardHoverPreparationTask = nil
        dragPreparationTask?.cancel()
        dragPreparationTask = nil
        guard let id = dragFileID else { return }
        dragFileID = nil
        if didDropDragFile {
            dragFileStore.releaseCacheEntry(for: id)
        } else {
            let store = dragFileStore
            Task(priority: .utility) {
                try? await store.removeFileAsync(for: id)
            }
        }
    }

    @ViewBuilder
    private func toolButton(
        _ kind: HoverAction,
        icon: String,
        isPrimary: Bool = false,
        buttonSize: CGSize = CGSize(width: 29, height: 28),
        action: @escaping () -> Void
    ) -> some View {
        let button = QuickAccessToolButton(
            icon: icon,
            isPrimary: isPrimary,
            buttonSize: buttonSize,
            helpText: label(kind),
            accessibilityHintText: hintForAccessibility(kind),
            action: action
        )

        // Apply local keyboard shortcuts so pressing the hinted key activates the action
        // once the user explicitly clicks or focuses the Quick Access panel.
        if let shortcut = shortcut(for: kind) {
            button.keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
        } else {
            button
        }
    }

    private func shortcut(for kind: HoverAction) -> (key: KeyEquivalent, modifiers: EventModifiers)? {
        switch kind {
        case .copy:      return QuickAccessMenuAction.copy.swiftUIShortcut
        case .save:      return QuickAccessMenuAction.save.swiftUIShortcut
        case .annotate:  return QuickAccessMenuAction.annotate.swiftUIShortcut
        case .pin:       return QuickAccessMenuAction.pin.swiftUIShortcut
        }
    }

    private var toolDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(width: 1, height: 14)
    }

    private func label(_ kind: HoverAction) -> String {
        switch kind {
        case .copy: return String(localized: "Copy")
        case .save: return String(localized: "Save")
        case .annotate: return String(localized: "Annotate")
        case .pin: return String(localized: "Pin")
        }
    }

    private func hintForAccessibility(_ kind: HoverAction) -> String {
        switch kind {
        case .copy: return String(localized: "Copy to clipboard")
        case .save: return String(localized: "Save screenshot")
        case .annotate: return String(localized: "Open annotation editor")
        case .pin: return String(localized: "Pin to screen")
        }
    }
}

// MARK: - Leaf Hover Controls

/// Leaf toolbar button owning its own hover `@State` so moving the cursor across
/// Quick Access actions does not re-evaluate `QuickAccessView`, `CaptureResultCard`,
/// `Image(nsImage: thumbnail)`, `TimelineView`, or `QuickAccessDragSourceView`.
private struct QuickAccessToolButton: View {
    let icon: String
    let isPrimary: Bool
    var buttonSize: CGSize = CGSize(width: 29, height: 28)
    let helpText: String
    let accessibilityHintText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            CaptureResultTool(
                icon: icon,
                primary: isPrimary,
                hovered: isHovered,
                buttonSize: buttonSize
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(helpText))
        .accessibilityLabel(Text(helpText))
        .accessibilityHint(Text(accessibilityHintText))
    }
}

private struct QuickAccessHoverMenu<Content: View>: View {
    let icon: String
    let helpText: String
    var buttonSize: CGSize = CGSize(width: 29, height: 28)
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Menu {
            content()
        } label: {
            CaptureResultTool(
                icon: icon,
                primary: false,
                hovered: isHovered,
                buttonSize: buttonSize
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(Text(helpText))
        .accessibilityLabel(Text(helpText))
    }
}
