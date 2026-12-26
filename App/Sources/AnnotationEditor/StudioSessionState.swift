// App/Sources/AnnotationEditor/StudioSessionState.swift
import AppKit
import Observation
import SwiftUI
import AnnotationKit
import SharedKit

/// Responder and IME queries shared across the Image Studio topbar, inspector,
/// canvas, and crop overlay so inspector `TextField`s never lose focus or
/// leak Return / `⌘C` / digit shortcuts into canvas or export actions.
@MainActor
enum StudioTextInputFocus {
    /// True when the target window (or `NSApp.keyWindow`) has an AppKit text
    /// input control (`NSTextView`, `NSTextField`, or `NSComboBox`) focused.
    static func isTextInputFocused(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? NSApp.keyWindow
        guard let responder = targetWindow?.firstResponder else { return false }
        return responder is NSTextView
            || responder is NSTextField
            || responder is NSComboBox
    }

    /// True when a text field outside the canvas's inline `AnnotationTextEditor`
    /// (such as `#HEX`, Crop `W×H`, or Output `W×H` in the inspector) holds focus.
    static func isInspectorTextInputFocused(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? NSApp.keyWindow
        guard let responder = targetWindow?.firstResponder else { return false }
        guard responder is NSTextView
            || responder is NSTextField
            || responder is NSComboBox else {
            return false
        }
        if let textView = responder as? NSTextView,
           isDescendant(textView, of: AnnotationTextEditor.self) {
            return false
        }
        return true
    }

    /// True when the active AppKit text input client has uncommitted IME marked text.
    static func hasActiveMarkedText(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? NSApp.keyWindow
        guard let client = targetWindow?.firstResponder as? NSTextInputClient else {
            return false
        }
        return client.hasMarkedText()
    }

    private static func isDescendant<T: NSView>(_ view: NSView, of type: T.Type) -> Bool {
        var current: NSView? = view
        while let node = current {
            if node is T { return true }
            current = node.superview
        }
        return false
    }
}

/// Pure, deterministic width-folding plan for the Container 3 (`3B`) single-row
/// `48pt` zero-scroll Studio topbar down to `480pt` minimum window width.
struct StudioTopbarFoldingPlan: Equatable, Sendable {
    static let coreSlots: [AllInOneToolSlot] = [.select, .shape, .vector, .brush, .text]
    /// Progressive fold priority: Counter folds first, then Loupe, then Pixelate/Spotlight.
    static let foldablePriority: [AllInOneToolSlot] = [.counter, .loupe, .redact]

    let visibleSlots: [AllInOneToolSlot]
    let foldedSlots: [AllInOneToolSlot]
    let showsUndoRedoInTopbar: Bool
    let showsPinInTopbar: Bool
    let showsDragInTopbar: Bool
    let showsOCRInTopbar: Bool
    let usesCompactLabels: Bool
    let shouldAutoShowInspector: Bool

    var showsMoreMenu: Bool {
        !foldedSlots.isEmpty
            || !showsUndoRedoInTopbar
            || !showsPinInTopbar
            || !showsDragInTopbar
    }

    static func resolve(forWidth width: CGFloat, hasOCR: Bool = false) -> StudioTopbarFoldingPlan {
        let effectiveWidth = width > 0 ? width : StudioLayoutMetrics.defaultMinimumStudioWidth
        let shouldAutoShowInspector = effectiveWidth >= StudioLayoutMetrics.inspectorAutoCollapseThreshold

        let foldedSlots: [AllInOneToolSlot]
        if effectiveWidth >= 960 {
            foldedSlots = []
        } else if effectiveWidth >= 840 {
            foldedSlots = [.counter]
        } else if effectiveWidth >= 740 {
            foldedSlots = [.counter, .loupe]
        } else {
            foldedSlots = [.counter, .loupe, .redact]
        }

        let foldedSet = Set(foldedSlots)
        let visibleSlots = AllInOneToolSlot.allCases.filter { !foldedSet.contains($0) }

        let isVeryNarrow = effectiveWidth < StudioLayoutMetrics.compactFoldThreshold
        let showsUndoRedoInTopbar = !isVeryNarrow
        let showsPinInTopbar = !isVeryNarrow
        let showsDragInTopbar = effectiveWidth >= 960
        let showsOCRInTopbar = hasOCR && effectiveWidth >= 840
        let usesCompactLabels = effectiveWidth < 740

        return StudioTopbarFoldingPlan(
            visibleSlots: visibleSlots,
            foldedSlots: foldedSlots,
            showsUndoRedoInTopbar: showsUndoRedoInTopbar,
            showsPinInTopbar: showsPinInTopbar,
            showsDragInTopbar: showsDragInTopbar,
            showsOCRInTopbar: showsOCRInTopbar,
            usesCompactLabels: usesCompactLabels,
            shouldAutoShowInspector: shouldAutoShowInspector
        )
    }
}

/// Single shared `@Observable` session state between `AnnotationEditorWindow` and
/// `AnnotationEditorView`, enforcing Container 3 (`3B`) mode switching, `⌘I`
/// inspector collapse, responder focus isolation, and explicit dirty-crop guards.
@MainActor
@Observable
final class StudioSessionState {
    enum Mode: String, CaseIterable, Identifiable, Hashable, Sendable {
        case annotate
        case crop
        case beautify

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .annotate: "pencil.tip"
            case .crop: "crop"
            case .beautify: "wand.and.stars"
            }
        }

        var localizedTitle: String {
            switch self {
            case .annotate: String(localized: "Annotate")
            case .crop: String(localized: "Crop")
            case .beautify: String(localized: "Beautify")
            }
        }
    }

    enum PendingAction: Equatable, Sendable {
        case switchMode(Mode)
        case copy
        case pin
        case save
        case saveAs
        case returnToQuickAccess
        case ocr
        case close
    }

    enum GuardDecision: Equatable, Sendable {
        case proceedNow
        case blockedTransforming
        case promptDirtyCrop(PendingAction)
    }

    var mode: Mode = .annotate
    var isInspectorVisible: Bool
    var hasUncommittedCropDraft: Bool = false
    var isTransformingImage: Bool = false
    var pendingCropGuardAction: PendingAction? = nil
    var isInspectorTextInputFocused: Bool = false
    var windowWidth: CGFloat

    @ObservationIgnored private var lastAutoShowInspector: Bool
    @ObservationIgnored private var userInspectorOverride: Bool?
    /// Exact modifier flags of the currently executing `performKeyEquivalent(with:)` event.
    @ObservationIgnored var activeKeyEquivalentModifiers: NSEvent.ModifierFlags?

    init(
        initialWindowWidth: CGFloat = StudioLayoutMetrics.defaultMinimumStudioWidth,
        isInspectorVisible: Bool? = nil
    ) {
        let autoShow = initialWindowWidth >= StudioLayoutMetrics.inspectorAutoCollapseThreshold
        self.windowWidth = initialWindowWidth
        self.lastAutoShowInspector = autoShow
        self.isInspectorVisible = isInspectorVisible ?? autoShow
    }

    var isCropMode: Bool { mode == .crop }
    var isShowingCropGuard: Bool { pendingCropGuardAction != nil }

    func foldingPlan(hasOCR: Bool = false) -> StudioTopbarFoldingPlan {
        StudioTopbarFoldingPlan.resolve(forWidth: windowWidth, hasOCR: hasOCR)
    }

    /// Hook registered by `AnnotationEditorView` to commit any in-flight W×H inspector text
    /// drafts and sync `hasUncommittedCropDraft` before evaluating mode/output/close guards.
    @ObservationIgnored var preparePendingCropDrafts: (() -> Void)?

    /// Evaluates whether `action` may run immediately, must be blocked during an
    /// active image transform, or must present the explicit `Apply Crop` / `Discard Crop` guard.
    @discardableResult
    func requestAction(_ action: PendingAction) -> GuardDecision {
        if case .switchMode(let target) = action, target == mode {
            return .proceedNow
        }
        if mode == .crop {
            preparePendingCropDrafts?()
        }
        if isTransformingImage {
            return .blockedTransforming
        }
        if mode == .crop && hasUncommittedCropDraft {
            pendingCropGuardAction = action
            return .promptDirtyCrop(action)
        }
        return .proceedNow
    }

    /// Consumes and clears `pendingCropGuardAction` after the user chooses
    /// `Apply Crop` or `Discard Crop`.
    func consumePendingCropGuardAction() -> PendingAction? {
        let action = pendingCropGuardAction
        pendingCropGuardAction = nil
        return action
    }

    func cancelPendingCropGuard() {
        pendingCropGuardAction = nil
    }

    func syncCropDraftState(hasUncommittedChanges: Bool, isTransformingImage: Bool) {
        if self.hasUncommittedCropDraft != hasUncommittedChanges {
            self.hasUncommittedCropDraft = hasUncommittedChanges
        }
        if self.isTransformingImage != isTransformingImage {
            self.isTransformingImage = isTransformingImage
        }
        if !hasUncommittedChanges && pendingCropGuardAction != nil {
            pendingCropGuardAction = nil
        }
    }

    func clearCropDraftFlags() {
        hasUncommittedCropDraft = false
        isTransformingImage = false
        pendingCropGuardAction = nil
    }

    func updateForWindowWidth(_ width: CGFloat) {
        guard width > 0 else { return }
        if abs(windowWidth - width) > 0.5 {
            windowWidth = width
        }
        let shouldAutoShow = width >= StudioLayoutMetrics.inspectorAutoCollapseThreshold
        if shouldAutoShow != lastAutoShowInspector {
            lastAutoShowInspector = shouldAutoShow
            userInspectorOverride = nil
            if isInspectorVisible != shouldAutoShow {
                isInspectorVisible = shouldAutoShow
            }
        } else if let override = userInspectorOverride {
            if isInspectorVisible != override {
                isInspectorVisible = override
            }
        } else if isInspectorVisible != shouldAutoShow {
            isInspectorVisible = shouldAutoShow
        }
    }

    func toggleInspector() {
        let next = !isInspectorVisible
        isInspectorVisible = next
        userInspectorOverride = next
    }
}

/// Live Crop draft state shared between the center Crop canvas and the `286pt`
/// right-hand Crop inspector tab. Tracks uncommitted rect edits, rotate/flip
/// transforms, and output-only `W × H` resize drafts for `StudioSessionState`.
@MainActor
@Observable
final class StudioCropDraft {
    enum OutputField: Hashable { case width, height }
    enum CropDimensionField: Hashable { case width, height }

    private(set) var sourceImage: CGImage
    private(set) var baselineCropRect: CGRect
    private(set) var baselineOutputSize: CGSize?
    var canTransformImage: Bool

    var displayImage: CGImage
    var cropRect: CGRect {
        didSet {
            guard cropRect != oldValue else { return }
            if !isApplyingTransform {
                transformCoordinator.recordUserCropEdit()
            }
            if !isEditingCropDimensionDrafts {
                syncCropDimensionDrafts()
            }
        }
    }
    var resizeOutputEnabled: Bool {
        didSet {
            guard resizeOutputEnabled != oldValue else { return }
            if resizeOutputEnabled {
                syncOutputDraftsToCrop()
            }
        }
    }
    var outputWidthDraft: String {
        didSet {
            guard !isSyncingOutputDrafts, outputWidthDraft != oldValue else { return }
            lastEditedOutputField = .width
        }
    }
    var outputHeightDraft: String {
        didSet {
            guard !isSyncingOutputDrafts, outputHeightDraft != oldValue else { return }
            lastEditedOutputField = .height
        }
    }
    var outputAspectLocked: Bool = true
    var cropWidthDraft: String
    var cropHeightDraft: String
    var preset: CropPreset {
        didSet {
            guard preset != oldValue else { return }
            UserDefaults.standard.set(preset.rawValue, forKey: Self.lastPresetDefaultsKey)
            guard !isApplyingHistory, !isTransformingImage else { return }
            transformCoordinator.recordUserCropEdit()
            pushHistory(rect: cropRect, preset: oldValue)
            applyRatio(preset.ratio(imageSize: imageSize))
        }
    }
    var snapEnabled: Bool {
        didSet {
            UserDefaults.standard.set(snapEnabled, forKey: Self.snapEnabledDefaultsKey)
        }
    }
    var selectedCustom: CustomCropRatio? {
        didSet {
            guard selectedCustom != oldValue else { return }
            guard !isApplyingHistory, !isTransformingImage else { return }
            if let selectedCustom {
                transformCoordinator.recordUserCropEdit()
                applyRatio(selectedCustom.ratio)
            }
        }
    }
    private var imageTransform = CGAffineTransform.identity
    var didTransformImage: Bool { !imageTransform.isIdentity }
    let transformCoordinator: CropTransformCoordinator

    @ObservationIgnored private var undoStack: [(CGRect, CropPreset)] = []
    @ObservationIgnored private var redoStack: [(CGRect, CropPreset)] = []
    @ObservationIgnored private var isApplyingHistory = false
    @ObservationIgnored private var isApplyingTransform = false
    @ObservationIgnored private var isSyncingOutputDrafts = false
    @ObservationIgnored private var committedOutputWidthDraft: String
    @ObservationIgnored private var committedOutputHeightDraft: String
    @ObservationIgnored private var lastEditedOutputField: OutputField?
    @ObservationIgnored var isEditingCropDimensionDrafts = false
    private(set) var rotateTransformRevision: Int = 0

    private static let lastPresetDefaultsKey = "annotationLastCropPreset"
    private static let snapEnabledDefaultsKey = "annotationCropSnapEnabled"

    init(
        sourceImage: CGImage,
        initialCropRect: CGRect?,
        initialOutputSize: CGSize?,
        canTransformImage: Bool,
        transformCoordinator: CropTransformCoordinator = CropTransformCoordinator()
    ) {
        let size = CGSize(width: sourceImage.width, height: sourceImage.height)
        let resolvedCrop = initialCropRect ?? CGRect(origin: .zero, size: size)
        let initialOut = initialOutputSize ?? resolvedCrop.size
        let storedPreset = UserDefaults.standard.string(forKey: Self.lastPresetDefaultsKey)
            .flatMap(CropPreset.init(rawValue:)) ?? .freeform
        let storedSnap = UserDefaults.standard.object(forKey: Self.snapEnabledDefaultsKey) as? Bool ?? true

        self.sourceImage = sourceImage
        self.baselineCropRect = resolvedCrop
        self.baselineOutputSize = initialOutputSize
        self.canTransformImage = canTransformImage
        self.displayImage = sourceImage
        self.cropRect = resolvedCrop
        self.resizeOutputEnabled = initialOutputSize != nil
        let initialOutW = "\(Int(Self.safeScaledDimension(initialOut.width)))"
        let initialOutH = "\(Int(Self.safeScaledDimension(initialOut.height)))"
        self.outputWidthDraft = initialOutW
        self.outputHeightDraft = initialOutH
        self.committedOutputWidthDraft = initialOutW
        self.committedOutputHeightDraft = initialOutH
        self.lastEditedOutputField = nil
        self.cropWidthDraft = "\(max(1, Int(resolvedCrop.width.rounded())))"
        self.cropHeightDraft = "\(max(1, Int(resolvedCrop.height.rounded())))"
        self.preset = storedPreset
        self.snapEnabled = storedSnap
        self.transformCoordinator = transformCoordinator
    }

    func reset(
        sourceImage: CGImage,
        initialCropRect: CGRect?,
        initialOutputSize: CGSize?,
        canTransformImage: Bool
    ) {
        transformCoordinator.cancelPendingTransform()
        let size = CGSize(width: sourceImage.width, height: sourceImage.height)
        let resolvedCrop = initialCropRect ?? CGRect(origin: .zero, size: size)
        let initialOut = initialOutputSize ?? resolvedCrop.size

        self.isApplyingHistory = true
        self.isApplyingTransform = true
        self.sourceImage = sourceImage
        self.baselineCropRect = resolvedCrop
        self.baselineOutputSize = initialOutputSize
        self.canTransformImage = canTransformImage
        self.displayImage = sourceImage
        self.cropRect = resolvedCrop
        self.imageTransform = .identity
        self.selectedCustom = nil
        self.resizeOutputEnabled = initialOutputSize != nil
        self.setCommittedOutputDrafts(
            width: "\(Int(Self.safeScaledDimension(initialOut.width)))",
            height: "\(Int(Self.safeScaledDimension(initialOut.height)))"
        )
        self.cropWidthDraft = "\(max(1, Int(resolvedCrop.width.rounded())))"
        self.cropHeightDraft = "\(max(1, Int(resolvedCrop.height.rounded())))"
        self.undoStack.removeAll()
        self.redoStack.removeAll()
        self.isApplyingHistory = false
        self.isApplyingTransform = false
    }

    var imageSize: CGSize {
        CGSize(width: displayImage.width, height: displayImage.height)
    }

    var isTransformingImage: Bool {
        transformCoordinator.isTransformingImage
    }

    var canUndo: Bool { !undoStack.isEmpty && !isTransformingImage }
    var canRedo: Bool { !redoStack.isEmpty && !isTransformingImage }

    var isIdentityCrop: Bool {
        abs(cropRect.origin.x) < 0.5 &&
        abs(cropRect.origin.y) < 0.5 &&
        abs(cropRect.width - imageSize.width) < 0.5 &&
        abs(cropRect.height - imageSize.height) < 0.5
    }

    var activeAspectRatio: CGFloat? {
        selectedCustom?.ratio ?? preset.ratio(imageSize: imageSize)
    }

    var committedOutputSize: CGSize? {
        guard resizeOutputEnabled else { return nil }
        let trimmedW = outputWidthDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedH = outputHeightDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedW = Double(trimmedW), parsedW.isFinite, parsedW >= 1,
              let parsedH = Double(trimmedH), parsedH.isFinite, parsedH >= 1 else {
            return nil
        }
        let clampedW = CGFloat(min(Double(Self.maxDimensionInput), parsedW.rounded()))
        let clampedH = CGFloat(min(Double(Self.maxDimensionInput), parsedH.rounded()))
        return CGSize(width: clampedW, height: clampedH)
    }

    private var hasPendingOutputDraft: Bool {
        guard resizeOutputEnabled else { return false }
        if outputWidthDraft != committedOutputWidthDraft || outputHeightDraft != committedOutputHeightDraft {
            return true
        }
        let trimmedOutW = outputWidthDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutH = outputHeightDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedOutW == outputWidthDraft, trimmedOutH == outputHeightDraft,
              let parsedW = Double(trimmedOutW), parsedW.isFinite, parsedW >= 1, parsedW <= Double(Self.maxDimensionInput),
              let parsedH = Double(trimmedOutH), parsedH.isFinite, parsedH >= 1, parsedH <= Double(Self.maxDimensionInput) else {
            return true
        }
        return false
    }

    var hasPendingCropDimensionDraft: Bool {
        let currentW = "\(max(1, Int(cropRect.width.rounded())))"
        let currentH = "\(max(1, Int(cropRect.height.rounded())))"
        if cropWidthDraft.trimmingCharacters(in: .whitespacesAndNewlines) != currentW
            || cropHeightDraft.trimmingCharacters(in: .whitespacesAndNewlines) != currentH {
            return true
        }
        return hasPendingOutputDraft
    }

    /// True if crop rect, rotate/flip image transform, pending W×H text draft, OR output-only `W × H` resize differs from baseline.
    var hasUncommittedChanges: Bool {
        if didTransformImage || hasPendingCropDimensionDraft { return true }
        let rectChanged =
            abs(cropRect.origin.x - baselineCropRect.origin.x) >= 0.5 ||
            abs(cropRect.origin.y - baselineCropRect.origin.y) >= 0.5 ||
            abs(cropRect.width - baselineCropRect.width) >= 0.5 ||
            abs(cropRect.height - baselineCropRect.height) >= 0.5
        if rectChanged { return true }

        // Check output-only W×H resize changes (including toggling Resize output or editing drafts).
        let currentOutput = committedOutputSize
        switch (currentOutput, baselineOutputSize) {
        case (nil, nil):
            if resizeOutputEnabled {
                return true
            }
        case let (lhs?, rhs?):
            if abs(lhs.width - rhs.width) >= 0.5 || abs(lhs.height - rhs.height) >= 0.5 {
                return true
            }
        default:
            return true
        }
        return false
    }

    func commit(to session: AnnotationToolSession) {
        let document = session.document
        let newRect = isIdentityCrop ? nil : cropRect
        if didTransformImage {
            document.replaceImage(size: imageSize, transform: imageTransform)
            session.updateSourceImage(displayImage)
            document.setCropRect(newRect)
        } else if document.cropRect != newRect {
            document.setCropRect(newRect)
        }
        session.handleDocumentChanged()
    }

    func pushHistory(rect: CGRect, preset: CropPreset) {
        undoStack.append((rect, preset))
        redoStack.removeAll()
    }

    func undo() {
        guard !isTransformingImage, let snapshot = undoStack.popLast() else { return }
        transformCoordinator.recordUserCropEdit()
        redoStack.append((cropRect, preset))
        isApplyingHistory = true
        cropRect = snapshot.0
        preset = snapshot.1
        DispatchQueue.main.async { [weak self] in self?.isApplyingHistory = false }
    }

    func redo() {
        guard !isTransformingImage, let snapshot = redoStack.popLast() else { return }
        transformCoordinator.recordUserCropEdit()
        undoStack.append((cropRect, preset))
        isApplyingHistory = true
        cropRect = snapshot.0
        preset = snapshot.1
        DispatchQueue.main.async { [weak self] in self?.isApplyingHistory = false }
    }

    func cyclePreset(forward: Bool) {
        guard !isTransformingImage else { return }
        let cases = CropPreset.allCases
        guard let idx = cases.firstIndex(of: preset) else { return }
        let next = forward
            ? (idx + 1) % cases.count
            : (idx - 1 + cases.count) % cases.count
        selectedCustom = nil
        preset = cases[next]
    }

    func selectPreset(byDigit digit: String) {
        guard !isTransformingImage else { return }
        guard let n = Int(digit), (1...CropPreset.allCases.count).contains(n) else { return }
        selectedCustom = nil
        preset = CropPreset.allCases[n - 1]
    }

    func revertToOriginal() {
        guard !isTransformingImage else { return }
        pushHistory(rect: cropRect, preset: preset)
        selectedCustom = nil
        isApplyingHistory = true
        preset = .freeform
        cropRect = CGRect(origin: .zero, size: imageSize)
        resizeOutputEnabled = false
        syncCropDimensionDrafts()
        syncOutputDraftsToCrop()
        DispatchQueue.main.async { [weak self] in self?.isApplyingHistory = false }
    }

    func syncCropDimensionDrafts() {
        let nextWidth = "\(max(1, Int(cropRect.width.rounded())))"
        let nextHeight = "\(max(1, Int(cropRect.height.rounded())))"
        if cropWidthDraft != nextWidth { cropWidthDraft = nextWidth }
        if cropHeightDraft != nextHeight { cropHeightDraft = nextHeight }
    }

    private static let maxDimensionInput: CGFloat = 16_384

    private static func safeClampedDimension(_ draft: String, fallback: CGFloat, maxEdge: CGFloat = maxDimensionInput) -> CGFloat {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Double(trimmed), parsed.isFinite else {
            return max(1, min(maxEdge, fallback))
        }
        return CGFloat(max(1, min(Double(maxEdge), parsed.rounded())))
    }

    private static func safeScaledDimension(_ value: CGFloat, maxEdge: CGFloat = maxDimensionInput) -> CGFloat {
        guard value.isFinite else { return maxEdge }
        return max(1, min(maxEdge, value.rounded()))
    }

    func commitPendingDimensionDrafts() {
        guard !isTransformingImage else { return }
        let currentW = "\(max(1, Int(cropRect.width.rounded())))"
        let currentH = "\(max(1, Int(cropRect.height.rounded())))"
        if cropWidthDraft.trimmingCharacters(in: .whitespacesAndNewlines) != currentW {
            commitCropDimensionDraft(for: .width)
        } else if cropHeightDraft.trimmingCharacters(in: .whitespacesAndNewlines) != currentH {
            commitCropDimensionDraft(for: .height)
        }
        if hasPendingOutputDraft {
            let field: OutputField
            if let lastEditedOutputField {
                field = lastEditedOutputField
            } else if outputHeightDraft != committedOutputHeightDraft,
                      outputWidthDraft == committedOutputWidthDraft {
                field = .height
            } else {
                field = .width
            }
            commitOutputDraft(for: field)
        }
    }

    func commitCropDimensionDraft(for field: CropDimensionField) {
        guard !isTransformingImage else { return }
        let minEdge: CGFloat = 10
        let maxW = max(minEdge, imageSize.width - cropRect.minX)
        let maxH = max(minEdge, imageSize.height - cropRect.minY)
        let rawW = Self.safeClampedDimension(cropWidthDraft, fallback: cropRect.width, maxEdge: maxW)
        let rawH = Self.safeClampedDimension(cropHeightDraft, fallback: cropRect.height, maxEdge: maxH)

        let (finalW, finalH): (CGFloat, CGFloat)
        if let ratio = activeAspectRatio, ratio > 0, ratio.isFinite {
            // Jointly bound both axes so locked ratios (e.g. 1:1 on 1920×1080) are never skewed by single-axis clamping.
            let jointMaxW = max(minEdge, min(maxW, (maxH * ratio).rounded(.down)))
            let jointMaxH = max(minEdge, min(maxH, (maxW / ratio).rounded(.down)))
            switch field {
            case .width:
                finalW = max(minEdge, min(rawW, jointMaxW))
                finalH = max(minEdge, min(Self.safeScaledDimension(finalW / ratio, maxEdge: jointMaxH), jointMaxH))
            case .height:
                finalH = max(minEdge, min(rawH, jointMaxH))
                finalW = max(minEdge, min(Self.safeScaledDimension(finalH * ratio, maxEdge: jointMaxW), jointMaxW))
            }
        } else {
            finalW = max(minEdge, min(rawW, maxW))
            finalH = max(minEdge, min(rawH, maxH))
        }

        let nextRect = CGRect(x: cropRect.minX, y: cropRect.minY, width: finalW, height: finalH)
        if nextRect != cropRect {
            pushHistory(rect: cropRect, preset: preset)
            cropRect = nextRect
        }
        syncCropDimensionDrafts()
    }

    private func setCommittedOutputDrafts(width: String, height: String) {
        isSyncingOutputDrafts = true
        outputWidthDraft = width
        outputHeightDraft = height
        committedOutputWidthDraft = width
        committedOutputHeightDraft = height
        lastEditedOutputField = nil
        isSyncingOutputDrafts = false
    }

    func syncOutputDraftsToCrop() {
        setCommittedOutputDrafts(
            width: "\(Int(Self.safeScaledDimension(cropRect.width)))",
            height: "\(Int(Self.safeScaledDimension(cropRect.height)))"
        )
    }

    func commitOutputDraft(for field: OutputField) {
        let fallbackW = max(1, min(Self.maxDimensionInput, cropRect.width.rounded()))
        let fallbackH = max(1, min(Self.maxDimensionInput, cropRect.height.rounded()))
        let rawWidth = Self.safeClampedDimension(outputWidthDraft, fallback: fallbackW)
        let rawHeight = Self.safeClampedDimension(outputHeightDraft, fallback: fallbackH)

        guard outputAspectLocked, cropRect.width > 0, cropRect.height > 0 else {
            setCommittedOutputDrafts(width: "\(Int(rawWidth))", height: "\(Int(rawHeight))")
            return
        }

        let ratio = cropRect.width / cropRect.height
        switch field {
        case .width:
            setCommittedOutputDrafts(
                width: "\(Int(rawWidth))",
                height: "\(Int(Self.safeScaledDimension(rawWidth / ratio)))"
            )
        case .height:
            setCommittedOutputDrafts(
                width: "\(Int(Self.safeScaledDimension(rawHeight * ratio)))",
                height: "\(Int(rawHeight))"
            )
        }
    }

    func rotateCCW() {
        performImageTransform(.rotate90CCW)
    }

    func flipHorizontal() {
        performImageTransform(.flipHorizontal)
    }

    func cancelPendingTransform() {
        transformCoordinator.cancelPendingTransform()
    }

    private func performImageTransform(_ transform: CropImageTransform) {
        let mapping = transform.mapping(in: imageSize)
        transformCoordinator.startTransform(
            transform,
            canTransformImage: canTransformImage,
            inputImage: displayImage,
            inputSize: imageSize,
            inputCropRect: cropRect
        ) { [weak self] newImage, newCropRect in
            guard let self else { return }
            self.isApplyingTransform = true
            self.displayImage = newImage
            self.cropRect = newCropRect
            self.imageTransform = self.imageTransform.concatenating(mapping)
            self.selectedCustom = nil
            self.undoStack.removeAll()
            self.redoStack.removeAll()
            self.syncCropDimensionDrafts()
            if transform == .rotate90CCW {
                self.rotateTransformRevision += 1
            }
            DispatchQueue.main.async { [weak self] in self?.isApplyingTransform = false }
        }
    }

    private func applyRatio(_ ratio: CGFloat?) {
        guard let ratio else { return }
        let center = CGPoint(x: cropRect.midX, y: cropRect.midY)
        let currentRatio = cropRect.width / max(cropRect.height, 1)
        var newW = cropRect.width
        var newH = cropRect.height
        if currentRatio > ratio {
            newW = cropRect.height * ratio
        } else {
            newH = cropRect.width / ratio
        }
        var newRect = CGRect(x: center.x - newW / 2, y: center.y - newH / 2, width: newW, height: newH)
        if newRect.minX < 0 { newRect.origin.x = 0 }
        if newRect.minY < 0 { newRect.origin.y = 0 }
        if newRect.maxX > imageSize.width { newRect.origin.x = imageSize.width - newRect.width }
        if newRect.maxY > imageSize.height { newRect.origin.y = imageSize.height - newRect.height }
        cropRect = newRect
    }
}
