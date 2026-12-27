// App/Sources/AnnotationEditor/AnnotationToolbar.swift
import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

/// Single-row `48pt` zero-scroll Dark Studio topbar (Container 3 Locked Decision `3B`).
/// Left: `Annotate | Crop | Beautify` mode switcher (`#0A84FF` active segment).
/// Center (in `Annotate`): 8-slot grouped `AllInOneToolSlot` strip with `5pt` lower-right
/// group indicator + `Undo / Redo`.
/// Right: progressive `⋯` More menu, `⌘I` Inspector toggle, and pinned `28pt` (`6pt` radius)
/// `Copy · Pin · Save` outputs (`#0A84FF` primary `Save`).
struct AnnotationToolbar: View {
    let mode: StudioSessionState.Mode
    let onSelectMode: (StudioSessionState.Mode) -> Void
    @Binding var currentTool: AnnotationTool
    let isInspectorVisible: Bool
    let onToggleInspector: () -> Void
    let availableWidth: CGFloat

    var isEditingText: Bool = false
    var isInspectorTextInputFocused: Bool = false
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onSave: () -> Void
    var onSaveAs: () -> Void = {}
    let onCopy: () -> Void
    let onPin: () -> Void
    var onReturnToQuickAccess: (() -> Void)?
    var onOCR: (() -> Void)?
    let dragThumbnail: NSImage
    var dragController: AnnotationDragController? = nil
    var onPrepareDrag: () -> Void = {}
    let onDragStarted: (UUID) -> Void
    let onDragEnded: (Bool, UUID) -> Void
    let isDragDisabled: Bool
    var isTransformingImage: Bool = false
    var areActionShortcutsEnabled: Bool = true

    @State private var slotSelections: [AllInOneToolSlot: AnnotationTool] = Self.loadStoredSlotSelections()

    private var plan: StudioTopbarFoldingPlan {
        let reservedWidth: CGFloat = onReturnToQuickAccess == nil ? 0 : 36
        return StudioTopbarFoldingPlan.resolve(forWidth: availableWidth - reservedWidth, hasOCR: onOCR != nil)
    }

    private var activeSlot: AllInOneToolSlot {
        AllInOneToolSlot.slot(containing: currentTool)
    }

    var body: some View {
        HStack(spacing: plan.usesCompactLabels ? 6 : 8) {
            modeSwitcher

            if mode == .annotate {
                AnnotationToolbarDivider()
                toolSlotStrip
                if plan.showsUndoRedoInTopbar {
                    AnnotationToolbarDivider()
                    undoGroup
                }
            } else if mode == .crop && plan.showsUndoRedoInTopbar {
                AnnotationToolbarDivider()
                undoGroup
            }

            Spacer(minLength: 4)

            trailingCluster
        }
        .padding(.horizontal, plan.usesCompactLabels ? 8 : 12)
        .frame(height: StudioLayoutMetrics.topbarHeight)
        .annotationToolbarSurface()
        .background(foldedShortcutHandlers)
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
        .onChange(of: currentTool) { _, newTool in
            NSCursor.arrow.set()
            rememberSlotSelection(for: newTool)
        }
        .onAppear {
            rememberSlotSelection(for: currentTool)
        }
    }

    // MARK: - Left: Mode Switcher

    private var modeSwitcher: some View {
        ViewThatFits(in: .horizontal) {
            modeButtons(labels: true)
            if onReturnToQuickAccess != nil { modeButtons(labels: false) }
        }
        .padding(2)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.28))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func modeButtons(labels: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(StudioSessionState.Mode.allCases) { targetMode in
                let isSelected = mode == targetMode
                Button {
                    onSelectMode(targetMode)
                } label: {
                    Group {
                        if labels {
                            Text(targetMode.localizedTitle)
                                .font(.system(size: plan.usesCompactLabels ? 11 : 12, weight: isSelected ? .semibold : .medium))
                        } else {
                            Image(systemName: targetMode.symbolName)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 15)
                        }
                    }
                        .foregroundStyle(isSelected ? Color.white : CapsoPalette.studioMutedText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, plan.usesCompactLabels ? 7 : 10)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? CapsoPalette.darkAccent : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isTransformingImage && targetMode != mode)
                .help(targetMode.localizedTitle)
                .accessibilityLabel(targetMode.localizedTitle)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    // MARK: - Center: 8-Slot Grouped Tool Strip

    private var toolSlotStrip: some View {
        let slotWidth: CGFloat = plan.usesCompactLabels ? 26 : 30
        return HStack(spacing: plan.usesCompactLabels ? 2 : 3) {
            ForEach(plan.visibleSlots) { slot in
                slotButton(slot, width: slotWidth)
            }
        }
    }

    private func slotButton(_ slot: AllInOneToolSlot, width: CGFloat) -> some View {
        let displayedTool = displayedTool(for: slot)
        let isActive = activeSlot == slot
        return Button {
            tapSlot(slot)
        } label: {
            ZStack {
                AnnotationToolGlyph(tool: displayedTool)
                    .foregroundStyle(.white)

                if slot.isGrouped {
                    StudioSlotGroupTriangle()
                        .fill(Color.white.opacity(isActive ? 0.92 : 0.55))
                        .frame(width: 5, height: 5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(3)
                }
            }
            .frame(width: width, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? CapsoPalette.darkAccent.opacity(0.45) : Color.white.opacity(0.001))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(isActive ? CapsoPalette.darkAccent.opacity(0.75) : Color.clear, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(displayedTool.localizedToolName)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .floatingHelp(verbatim: displayedTool.localizedShortcutHelpTitle)
        .contextMenu {
            if slot.isGrouped {
                ForEach(slot.members, id: \.self) { member in
                    Button {
                        selectTool(member)
                    } label: {
                        HStack {
                            Text(member.localizedToolName)
                            if currentTool == member {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    private func displayedTool(for slot: AllInOneToolSlot) -> AnnotationTool {
        if activeSlot == slot {
            return currentTool
        }
        return slotSelections[slot] ?? slot.defaultTool
    }

    private func tapSlot(_ slot: AllInOneToolSlot) {
        if activeSlot == slot, slot.isGrouped, let currentIndex = slot.members.firstIndex(of: currentTool) {
            let nextIndex = (currentIndex + 1) % slot.members.count
            selectTool(slot.members[nextIndex])
        } else {
            selectTool(slotSelections[slot] ?? slot.defaultTool)
        }
    }

    private func selectTool(_ tool: AnnotationTool) {
        rememberSlotSelection(for: tool)
        currentTool = tool
    }

    private func rememberSlotSelection(for tool: AnnotationTool) {
        let slot = AllInOneToolSlot.slot(containing: tool)
        if slotSelections[slot] != tool {
            slotSelections[slot] = tool
            UserDefaults.standard.set(tool.rawValue, forKey: slot.defaultsKey)
        }
    }

    private static func loadStoredSlotSelections() -> [AllInOneToolSlot: AnnotationTool] {
        var result: [AllInOneToolSlot: AnnotationTool] = [:]
        for slot in AllInOneToolSlot.allCases {
            if let raw = UserDefaults.standard.string(forKey: slot.defaultsKey),
               let tool = AnnotationTool(rawValue: raw),
               slot.members.contains(tool) {
                result[slot] = tool
            } else {
                result[slot] = slot.defaultTool
            }
        }
        return result
    }

    private var undoGroup: some View {
        AnnotationToolbarUndoRedoGroup(
            canUndo: canUndo,
            canRedo: canRedo,
            onUndo: onUndo,
            onRedo: onRedo
        )
    }

    // MARK: - Right: More, Inspector Toggle, Pinned Outputs

    private var trailingCluster: some View {
        HStack(spacing: plan.usesCompactLabels ? 4 : 6) {
            if plan.showsMoreMenu {
                moreMenuButton
            }

            inspectorToggleButton

            AnnotationToolbarDivider()

            if plan.showsDragInTopbar {
                dragActionButton
            }

            if plan.showsOCRInTopbar, let onOCR {
                AnnotationToolbarIconButton(systemName: "text.viewfinder", help: "Extract Text", action: onOCR)
                    .accessibilityLabel("Extract Text")
            }

            AnnotationToolbarCopyActionButton(
                isEditingText: isEditingText,
                isInspectorTextInputFocused: isInspectorTextInputFocused,
                isPrimary: false,
                showsLabel: !plan.usesCompactLabels,
                areShortcutsEnabled: areActionShortcutsEnabled,
                isReturnShortcutEnabled: mode != .crop,
                action: onCopy
            )

            if plan.showsPinInTopbar {
                AnnotationToolbarIconButton(systemName: "pin", help: "Pin", action: onPin)
                    .keyboardShortcut("p", modifiers: .command)
            }

            saveActionButton

            if let onReturnToQuickAccess {
                AnnotationToolbarIconButton(
                    systemName: "checkmark", help: "Return to Quick Access", action: onReturnToQuickAccess
                )
                .accessibilityLabel("Return to Quick Access")
                .accessibilityIdentifier("studio-return-to-quick-access")
            }
        }
    }

    private var moreMenuButton: some View {
        Menu {
            if mode == .annotate && !plan.foldedSlots.isEmpty {
                Section("Toolbar Tools") {
                    ForEach(plan.foldedSlots) { slot in
                        ForEach(slot.members, id: \.self) { tool in
                            Button {
                                selectTool(tool)
                            } label: {
                                HStack {
                                    Text(tool.localizedToolName)
                                    if currentTool == tool {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if !plan.showsUndoRedoInTopbar {
                Divider()
                Button("Undo", action: onUndo)
                    .disabled(!canUndo)
                Button("Redo", action: onRedo)
                    .disabled(!canRedo)
            }

            if !plan.showsPinInTopbar || (!plan.showsOCRInTopbar && onOCR != nil) {
                Divider()
                if !plan.showsOCRInTopbar, let onOCR {
                    Button("Extract Text", action: onOCR)
                }
                if !plan.showsPinInTopbar {
                    Button("Pin", action: onPin)
                }
            }

            Divider()
            Button("Save As…", action: onSaveAs)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(plan.foldedSlots.contains(activeSlot) && mode == .annotate
                            ? CapsoPalette.darkAccent.opacity(0.45)
                            : Color.white.opacity(0.09))
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .accessibilityIdentifier("studio-more-menu")
        .floatingHelp("More actions")
    }

    private var inspectorToggleButton: some View {
        Button(action: onToggleInspector) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isInspectorVisible ? .white : CapsoPalette.studioMutedText)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isInspectorVisible ? CapsoPalette.studioNeutralThumb : Color.white.opacity(0.09))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("i", modifiers: .command)
        .accessibilityLabel("Toggle Inspector")
        .accessibilityIdentifier("studio-inspector-toggle")
        .floatingHelp("Toggle Inspector")
    }

    private var saveActionButton: some View {
        Button(action: onSave) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                if !plan.usesCompactLabels {
                    Text("Save")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, plan.usesCompactLabels ? 0 : 10)
            .frame(minWidth: 30, minHeight: 28)
            .frame(height: 28)
            .background(CapsoPalette.darkAccent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("s", modifiers: .command)
        .accessibilityLabel("Save")
        .floatingHelp("Save")
    }

    private var dragActionButton: some View {
        ZStack {
            AnnotationToolbarIconFace(systemName: "hand.draw", isEnabled: !isDragDisabled)

            AnnotationDragSourceView(
                thumbnail: dragThumbnail,
                dragImageSize: CGSize(width: 240, height: 160),
                isDragDisabled: isDragDisabled,
                dragController: dragController,
                onPrepareDrag: onPrepareDrag,
                onDragStarted: onDragStarted,
                onDragEnded: onDragEnded
            )
            .frame(width: 30, height: 28)
            .disabled(isDragDisabled)
            .accessibilityHidden(true)
        }
        .floatingHelp(isDragDisabled ? "Finish text editing before dragging" : "Drag Edited Image")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Drag Edited Image")
    }

    /// Preserves keyboard shortcuts when actions fold into `⋯` More at `< 640pt`.
    @ViewBuilder
    private var foldedShortcutHandlers: some View {
        if areActionShortcutsEnabled {
            ZStack {
                if !plan.showsUndoRedoInTopbar {
                    hiddenActionShortcut("z", modifiers: .command, enabled: canUndo, action: onUndo)
                    hiddenActionShortcut("z", modifiers: [.command, .shift], enabled: canRedo, action: onRedo)
                }
                if !plan.showsPinInTopbar {
                    hiddenActionShortcut("p", modifiers: .command, enabled: true, action: onPin)
                }
            }
        }
    }

    private func hiddenActionShortcut(
        _ key: KeyEquivalent,
        modifiers: EventModifiers,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { EmptyView() }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(!enabled)
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

private struct StudioSlotGroupTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

extension AnnotationTool {
    var localizedShortcutHelpTitle: String {
        AnnotationToolShortcut.helpTitle(localizedToolName, for: self)
    }

    var localizedToolName: String {
        switch self {
        case .select: return String(localized: "Select")
        case .arrow: return String(localized: "Arrow")
        case .line: return String(localized: "Line")
        case .ruler: return String(localized: "Pixel Ruler")
        case .rectangle: return String(localized: "Rectangle")
        case .ellipse: return String(localized: "Ellipse")
        case .text: return String(localized: "Text")
        case .freehand: return String(localized: "Draw")
        case .pixelate: return String(localized: "Pixelate / Blur")
        case .counter: return String(localized: "Counter")
        case .highlighter: return String(localized: "Highlighter")
        case .spotlight: return String(localized: "Spotlight")
        case .loupe: return String(localized: "Magnifier")
        }
    }
}

extension ArrowHeadStyle {
    var localizedName: String {
        switch self {
        case .standard: return String(localized: "Standard Arrow")
        case .filled: return String(localized: "Filled Arrow")
        case .double: return String(localized: "Double Arrow")
        case .tapered: return String(localized: "Tapered Arrow")
        }
    }
}

/// Segmented pickers on macOS only draw `Image` / `Text` labels, so glyphs are
/// rendered into template images (tinted for light and dark mode by the system)
/// and cached statically so SwiftUI body re-evaluations don't redraw them.
private func makeTemplateGlyphImage(width: CGFloat, height: CGFloat, draw: @escaping (CGContext, CGSize) -> Void) -> NSImage {
    let size = NSSize(width: width, height: height)
    let image = NSImage(size: size, flipped: true) { _ in
        if let ctx = NSGraphicsContext.current?.cgContext { draw(ctx, size) }
        return true
    }
    image.isTemplate = true
    return image
}

/// A small sample arrow drawn with the real renderer, so the picker matches the canvas.
struct ArrowHeadGlyph: View {
    let style: ArrowHeadStyle

    @MainActor private static var imageCache: [ArrowHeadStyle: NSImage] = [:]

    private static func image(for style: ArrowHeadStyle) -> NSImage {
        if let cached = imageCache[style] {
            return cached
        }
        let rendered = makeTemplateGlyphImage(width: 24, height: 14) { ctx, size in
            let arrow = ArrowObject(
                start: CGPoint(x: 3, y: size.height / 2),
                end: CGPoint(x: size.width - 3, y: size.height / 2),
                style: AnnotationKit.StrokeStyle(color: .black, lineWidth: 2, arrowHead: style)
            )
            arrow.headLength = 6
            arrow.render(in: ctx)
        }
        imageCache[style] = rendered
        return rendered
    }

    var body: some View {
        Image(nsImage: Self.image(for: style))
    }
}

struct StrokePatternGlyph: View {
    let pattern: StrokePattern

    @MainActor private static var imageCache: [StrokePattern: NSImage] = [:]

    private static func image(for pattern: StrokePattern) -> NSImage {
        if let cached = imageCache[pattern] {
            return cached
        }
        let rendered = makeTemplateGlyphImage(width: 22, height: 14) { ctx, size in
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            switch pattern {
            case .solid:
                ctx.setLineWidth(2)
            case .dashed:
                ctx.setLineWidth(2)
                ctx.setLineDash(phase: 0, lengths: [7, 5])
            case .dotted:
                ctx.setLineWidth(2.4)
                ctx.setLineDash(phase: 0, lengths: [0, 5])
            }
            ctx.move(to: CGPoint(x: 3, y: size.height / 2))
            ctx.addLine(to: CGPoint(x: size.width - 3, y: size.height / 2))
            ctx.strokePath()
        }
        imageCache[pattern] = rendered
        return rendered
    }

    var body: some View {
        Image(nsImage: Self.image(for: pattern))
    }
}

/// Non-blocking drag handle for `AnnotationToolbar`.
/// Starts asynchronous rendering + disk encoding on hover or mouseDown, never
/// blocks `mouseDragged` on the main thread, and begins the AppKit dragging
/// session as soon as the prepared file for the pressed revision is ready.
struct AnnotationDragSourceView: NSViewRepresentable {
    let thumbnail: NSImage
    let dragImageSize: CGSize
    let isDragDisabled: Bool
    let dragController: AnnotationDragController?
    let onPrepareDrag: () -> Void
    let onDragStarted: (UUID) -> Void
    let onDragEnded: (Bool, UUID) -> Void

    func makeNSView(context: Context) -> AnnotationDragSourceNSView {
        let view = AnnotationDragSourceNSView(
            thumbnail: thumbnail,
            dragImageSize: dragImageSize,
            isDragDisabled: isDragDisabled,
            dragController: dragController,
            onPrepareDrag: onPrepareDrag,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded
        )
        bindControllerCallback(view)
        return view
    }

    func updateNSView(_ nsView: AnnotationDragSourceNSView, context: Context) {
        nsView.thumbnail = thumbnail
        nsView.dragImageSize = dragImageSize
        nsView.isDragDisabled = isDragDisabled
        nsView.dragController = dragController
        nsView.onPrepareDrag = onPrepareDrag
        nsView.onDragStarted = onDragStarted
        nsView.onDragEnded = onDragEnded
        bindControllerCallback(nsView)
        if nsView.hasPendingPressState,
           let ready = dragController?.readyDragForCurrentRevision() {
            nsView.tryCompletePendingDrag(with: ready)
        }
    }

    private func bindControllerCallback(_ view: AnnotationDragSourceNSView) {
        dragController?.onPreparedReady = { [weak view] payload in
            view?.tryCompletePendingDrag(with: payload)
        }
        dragController?.onPreparationFailed = { [weak view] failure in
            view?.failPendingDrag(failure)
        }
    }
}

@MainActor
final class AnnotationDragSourceNSView: NSView, NSDraggingSource {
    private static let dragStartThreshold: CGFloat = 4
    private static let hoverPrepareDelay: TimeInterval = 0.2

    var thumbnail: NSImage
    var dragImageSize: CGSize
    var isDragDisabled: Bool {
        didSet {
            if isDragDisabled {
                cancelPendingHoverPrepare()
                clearPressState()
            }
        }
    }
    weak var dragController: AnnotationDragController?
    var onPrepareDrag: () -> Void
    var onDragStarted: (UUID) -> Void
    var onDragEnded: (Bool, UUID) -> Void

    /// Injectable for unit tests that synthesize mouse events without physical hardware button state.
    internal var isPrimaryMouseButtonPressed: () -> Bool = {
        (NSEvent.pressedMouseButtons & 1) != 0
    }

    /// Injectable hook for unit tests to observe drag session initiation without entering AppKit's nested drag loop.
    /// Returns `true` when the session started, or `false` to simulate a failed start and exercise rollback.
    internal var beginDragSessionHandler: ((AnnotationDragController.PreparedDrag, NSEvent, NSImage) -> Bool)?

    internal var isDraggingActive: Bool { isDragging }
    internal var currentActiveDragFileID: UUID? { activeDragFileID }
    internal var hasPendingPressState: Bool {
        mouseDownEvent != nil || mouseDownRevision != nil || pendingDragStart
    }

    private var mouseDownEvent: NSEvent?
    private var mouseDownRevision: Int?
    private var pendingDragStart = false
    private var startedPreparationOnPress = false
    private var isDragging = false
    private var activeDragFileID: UUID?
    private var dragPreviewCache = DragPreviewCache()
    private nonisolated(unsafe) var hoverPrepareWorkItem: DispatchWorkItem?

    deinit {
        hoverPrepareWorkItem?.cancel()
    }

    init(
        thumbnail: NSImage,
        dragImageSize: CGSize,
        isDragDisabled: Bool,
        dragController: AnnotationDragController?,
        onPrepareDrag: @escaping () -> Void,
        onDragStarted: @escaping (UUID) -> Void,
        onDragEnded: @escaping (Bool, UUID) -> Void
    ) {
        self.thumbnail = thumbnail
        self.dragImageSize = dragImageSize
        self.isDragDisabled = isDragDisabled
        self.dragController = dragController
        self.onPrepareDrag = onPrepareDrag
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPendingHoverPrepare()
            clearPressState()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isDragDisabled else { return }
        scheduleHoverPrepare()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        cancelPendingHoverPrepare()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isDragDisabled, !isDragging else { return }
        cancelPendingHoverPrepare()
        mouseDownEvent = event
        mouseDownRevision = dragController?.revision ?? 0
        pendingDragStart = false
        startedPreparationOnPress = dragController?.isPreparing != true
        onPrepareDrag()
    }

    private func scheduleHoverPrepare() {
        hoverPrepareWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isDragDisabled, self.window != nil else { return }
                self.hoverPrepareWorkItem = nil
                self.onPrepareDrag()
            }
        }
        hoverPrepareWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverPrepareDelay, execute: item)
    }

    private func cancelPendingHoverPrepare() {
        hoverPrepareWorkItem?.cancel()
        hoverPrepareWorkItem = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragDisabled,
              !isDragging,
              let downEvent = mouseDownEvent,
              let downRevision = mouseDownRevision else {
            return
        }
        guard DragPreviewCache.dragDistance(from: downEvent, to: event) >= Self.dragStartThreshold else {
            return
        }
        let currentRevision = dragController?.revision ?? downRevision
        guard currentRevision == downRevision else {
            clearPressState()
            return
        }

        if let ready = dragController?.readyDragForCurrentRevision(),
           ready.revision == downRevision {
            clearPressState()
            beginDrag(for: ready, from: downEvent)
            return
        }

        // File is still rendering/encoding off the main thread. Remember drag
        // intent without blocking the UI thread; `tryCompletePendingDrag` will
        // launch the drag session once ready if the press and revision still match.
        guard !pendingDragStart else { return }
        pendingDragStart = true
        if let failure = dragController?.preparationFailure {
            failPendingDrag(failure)
            return
        }
        onPrepareDrag()
    }

    override func mouseUp(with event: NSEvent) {
        clearPressState()
    }

    func failPendingDrag(_ failure: AnnotationDragController.PreparationFailure) {
        guard pendingDragStart, mouseDownRevision == dragController?.revision else { return }
        clearPressState()
        let message = failure == .tooLarge
            ? BeautifyRenderPlan.sizeError
            : String(localized: "Drag unavailable because the temporary screenshot file could not be created")
        ToastPresenter.shared.show(
            message: message, icon: "exclamationmark.triangle.fill", iconColor: .recoveryWarning,
            screen: window?.screen, autoDismissAfter: 4
        )
    }

    func tryCompletePendingDrag(with payload: AnnotationDragController.PreparedDrag) {
        guard pendingDragStart else { return }

        guard !isDragDisabled,
              !isDragging,
              let downEvent = mouseDownEvent,
              let downRevision = mouseDownRevision,
              let window,
              window.isVisible,
              isPrimaryMouseButtonPressed(),
              (dragController?.revision ?? downRevision) == downRevision,
              payload.revision == downRevision else {
            clearPressState()
            return
        }
        clearPressState()
        beginDrag(for: payload, from: downEvent)
    }

    private func clearPressState() {
        // A click can overlap hover preheating. Only abandon the current press's
        // work, including a preheated job adopted by an actual drag.
        if startedPreparationOnPress || pendingDragStart,
           mouseDownRevision == dragController?.revision {
            dragController?.cancelPreparation()
        }
        mouseDownEvent = nil
        mouseDownRevision = nil
        pendingDragStart = false
        startedPreparationOnPress = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        completeDragSession(didDrop: !operation.isEmpty)
    }

    internal func completeDragSession(didDrop: Bool) {
        guard isDragging, let fileID = activeDragFileID else { return }
        isDragging = false
        activeDragFileID = nil
        onDragEnded(didDrop, fileID)
    }

    private func beginDrag(for payload: AnnotationDragController.PreparedDrag, from event: NSEvent) {
        guard !isDragging,
              !isDragDisabled,
              dragController?.canDeliver(revision: payload.revision) == true,
              let window,
              window.isVisible else {
            return
        }

        let preview = dragPreviewCache.dragImage(
            previewImage: payload.thumbnail,
            size: dragImageSize,
            window: window
        )

        // Pre-register active drag state identically across production and test
        // paths before calling into AppKit so synchronous reentrant teardown
        // callbacks see consistent ownership and cannot be dropped or clobbered.
        isDragging = true
        activeDragFileID = payload.fileID
        onDragStarted(payload.fileID)

        // Roll back if `onDragStarted` reentrantly disabled dragging, hid/closed
        // the window, or ended the session.
        guard isDragging,
              activeDragFileID == payload.fileID,
              !isDragDisabled,
              dragController?.canDeliver(revision: payload.revision) == true,
              self.window === window,
              window.isVisible else {
            rollbackDragSessionIfStillActive(fileID: payload.fileID)
            return
        }

        if let beginDragSessionHandler {
            let started = beginDragSessionHandler(payload, event, preview)
            if !started {
                rollbackDragSessionIfStillActive(fileID: payload.fileID)
            }
            return
        }

        let draggingItem = NSDraggingItem(pasteboardWriter: payload.fileURL as NSURL)
        draggingItem.setDraggingFrame(
            DragPreviewCache.draggingFrame(in: bounds, size: dragImageSize),
            contents: preview
        )

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    private func rollbackDragSessionIfStillActive(fileID: UUID) {
        guard isDragging, activeDragFileID == fileID else { return }
        isDragging = false
        activeDragFileID = nil
        onDragEnded(false, fileID)
    }
}
