// App/Sources/Translation/TranslationResultView.swift
import SwiftUI
import Translation
import NaturalLanguage
import AppKit
import Observation
import OCRKit
import SharedKit
import TranslationKit

/// Shared observable state for the unified `TranslationPanel`, allowing in-place
/// transitions across `.compose`, `.recognizing`, `.ocrEmpty`, `.ocrFailed`,
/// `.permissionRequired`, and `.translating` without tearing down the panel.
@MainActor
@Observable
final class TranslationPanelState {
    enum Mode: Equatable {
        case compose
        case recognizing
        case ocrEmpty
        case ocrFailed(String)
        case permissionRequired(String)
        case translating
    }

    enum Phase {
        case loading
        case streaming(TranslatedRegion)
        case done([TranslatedRegion])
        case cancelled
        case failed(String)

        var isInFlight: Bool {
            switch self {
            case .loading, .streaming:
                return true
            case .done, .cancelled, .failed:
                return false
            }
        }
    }

    var mode: Mode = .recognizing
    var phase: Phase = .loading
    var parsedTranslationBlocks: [TranslationTextBlock] = []
    var runConfig: TranslationSession.Configuration?
    var manualCopyShown: Bool = false
    var composeText: String = ""
    var target: String
    var provider: TranslationProviderKind
    var providerConfig: TranslationProviderConfiguration
    var autoCopy: Bool
    var showOriginal: Bool
    var showExternalProviderNotice: Bool
    var isPinned: Bool = false
    var isLanguagePickerPresented: Bool = false {
        didSet {
            guard isLanguagePickerPresented != oldValue else { return }
            onLanguagePickerPresentedChanged?(isLanguagePickerPresented)
        }
    }
    var height: CGFloat = 160
    var availableLanguageCodes: [String] = LanguagePreference.fallbackLanguageCodes
    /// Retained screenshot source image for image-initiated translation flows so the
    /// user can switch to the full editable `OCRWindow` at any time (`.recognizing` / `.translating`).
    /// Cleared on non-image flows and on window close.
    var sourceImage: CGImage?

    var showsHeaderOpenInOCR: Bool {
        sourceImage != nil && (mode == .recognizing || mode == .translating)
    }

    private var copyableTranslation: String? {
        guard mode == .translating, case .done(let regions) = phase,
              let text = regions.first?.translation,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    var canCopyTranslation: Bool { copyableTranslation != nil }

    var isTranslationInFlight: Bool {
        mode == .translating && phase.isInFlight
    }

    private(set) var regions: [TextRegion] = []
    private(set) var composedSourceText: String = ""
    private(set) var primaryRegion: TextRegion?
    private(set) var parsedOriginalBlocks: [TranslationTextBlock] = []
    private(set) var translationRunID = UUID()

    @ObservationIgnored private var providerTask: Task<Void, Never>?
    @ObservationIgnored private var appleStartTask: Task<Void, Never>?
    @ObservationIgnored private var manualCopyResetTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration = TranslationRequestGeneration()
    @ObservationIgnored private var activeAppleGenerationID: UUID?
    @ObservationIgnored private var startedRunID: UUID?
    @ObservationIgnored private var completionReported = false

    @ObservationIgnored var streamTranslation: (
        _ text: String,
        _ target: String,
        _ provider: TranslationProviderKind,
        _ config: TranslationProviderConfiguration
    ) -> AsyncThrowingStream<ProviderTranslationResult, Error> = { text, target, provider, config in
        ProviderTranslationService.translationUpdates(
            text: text,
            target: target,
            provider: provider,
            config: config
        )
    }
    @ObservationIgnored var writeClipboard: (String) -> Void = { text in
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var onPinChanged: ((Bool) -> Void)?
    @ObservationIgnored var onTargetLanguageChanged: ((String) -> Void)?
    @ObservationIgnored var onSubmitCompose: ((String) -> Void)?
    @ObservationIgnored var onRetryOCR: (() -> Void)?
    @ObservationIgnored var onOpenInOCR: (() -> Void)?
    @ObservationIgnored var onOpenAccessibilitySettings: (() -> Void)?
    @ObservationIgnored var onRetryPermission: (() -> Void)?
    @ObservationIgnored var onDismissExternalNotice: (() -> Void)?
    @ObservationIgnored var onTranslationStarted: (() -> Void)?
    @ObservationIgnored var onTranslationCompleted: (() -> Void)?
    @ObservationIgnored var onLanguagePickerPresentedChanged: ((Bool) -> Void)?
    @ObservationIgnored var onWindowDragged: ((NSPoint) -> Void)?

    init(
        target: String,
        provider: TranslationProviderKind,
        providerConfig: TranslationProviderConfiguration,
        autoCopy: Bool,
        showOriginal: Bool,
        showExternalProviderNotice: Bool = false
    ) {
        self.target = target
        self.provider = provider
        self.providerConfig = providerConfig
        self.autoCopy = autoCopy
        self.showOriginal = showOriginal
        self.showExternalProviderNotice = showExternalProviderNotice
    }

    func setTranslation(
        regions: [TextRegion],
        options: TranslationRequestOptions,
        precomposedSourceText: String? = nil,
        height: CGFloat
    ) {
        cancelActiveTranslation(markCancelled: false)
        self.regions = regions
        self.target = options.target
        self.provider = options.connection.provider
        self.providerConfig = options.config
        self.autoCopy = options.autoCopy
        let source = precomposedSourceText ?? TranslationTextLayout.compose(regions.map {
            TranslationTextLine(text: $0.text, frame: $0.boundingBox)
        })
        self.composedSourceText = source
        self.primaryRegion = regions.first {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        self.parsedOriginalBlocks = showOriginal ? TranslationTextBlockParser.parse(source) : []
        self.parsedTranslationBlocks = []
        self.manualCopyShown = false
        self.completionReported = false
        self.phase = .loading
        self.height = height
        self.mode = .translating
        self.startedRunID = nil
        self.translationRunID = UUID()
        onTranslationStarted?()
    }

    func selectTargetLanguage(_ newCode: String) {
        guard newCode != target else {
            isLanguagePickerPresented = false
            return
        }
        target = newCode
        if mode == .translating {
            cancelActiveTranslation(markCancelled: false)
            phase = .loading
            parsedTranslationBlocks = []
            manualCopyShown = false
            completionReported = false
            startedRunID = nil
            translationRunID = UUID()
            onTranslationStarted?()
        }
        isLanguagePickerPresented = false
        onTargetLanguageChanged?(newCode)
    }

    /// Cancels any active translation task/session and invalidates the current generation token
    /// so late completions cannot mutate state or write to the clipboard.
    func cancelActiveTranslation(markCancelled: Bool = false) {
        requestGeneration.invalidate()
        activeAppleGenerationID = nil
        appleStartTask?.cancel()
        appleStartTask = nil
        providerTask?.cancel()
        providerTask = nil
        runConfig = nil
        if markCancelled && mode == .translating {
            startedRunID = translationRunID
            parsedTranslationBlocks = []
            phase = .cancelled
        }
    }

    /// Cancels an active translation when pinned without closing the panel.
    /// Returns `true` if an in-flight translation was cancelled.
    @discardableResult
    func cancelInFlightTranslationIfPinned() -> Bool {
        guard isPinned, isTranslationInFlight else { return false }
        cancelActiveTranslation(markCancelled: true)
        return true
    }

    func startTranslationIfNeeded() {
        guard mode == .translating, startedRunID != translationRunID else { return }
        startTranslation()
    }

    func startTranslation() {
        cancelActiveTranslation(markCancelled: false)
        startedRunID = translationRunID
        manualCopyShown = false
        completionReported = false
        parsedTranslationBlocks = []
        phase = .loading

        let generation = requestGeneration.begin()
        guard provider == .apple else {
            providerTask = Task { @MainActor [weak self] in
                await self?.runProviderTranslation(generation: generation)
            }
            return
        }

        // Reset runConfig cleanly so re-triggering with the same language pair still fires.
        appleStartTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  !Task.isCancelled,
                  self.mode == .translating,
                  self.requestGeneration.isCurrent(generation) else { return }
            self.buildAppleConfig(generation: generation)
        }
    }

    func retryTranslation() {
        onTranslationStarted?()
        startTranslation()
    }

    @discardableResult
    func copyTranslation() -> Bool {
        guard let text = copyableTranslation else { return false }
        copyText(text)
        return true
    }

    func copyText(_ text: String) {
        writeClipboard(text)
        manualCopyResetTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            manualCopyShown = true
        }
        manualCopyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                self.manualCopyShown = false
            }
        }
    }

    func runAppleTranslation(using session: TranslationSession) async {
        guard let generation = activeAppleGenerationID,
              requestGeneration.isCurrent(generation) else { return }
        let joinedOriginal = composedSourceText
        let activeTarget = target
        let shouldAutoCopy = autoCopy
        let merged = TextRegion(
            text: joinedOriginal,
            boundingBox: primaryRegion?.boundingBox ?? .zero,
            confidence: 1.0
        )
        guard !joinedOriginal.isEmpty else {
            guard requestGeneration.isCurrent(generation) else { return }
            phase = .failed(String(localized: "No text to translate."))
            return
        }

        nonisolated(unsafe) let s = session
        do {
            let response = try await s.translate(joinedOriginal)
            guard !Task.isCancelled, requestGeneration.isCurrent(generation) else { return }
            let translation = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            let detectedSource = response.sourceLanguage.languageCode?.identifier ?? ""

            if !detectedSource.isEmpty && detectedSource == activeTarget {
                let name = Locale.current.localizedString(forIdentifier: activeTarget) ?? activeTarget
                phase = .failed(String(localized: "This text is already in \(name). Choose another target language."))
                return
            }

            if translation.isEmpty {
                phase = .failed(String(localized: "Translation returned no results. Try changing the target language."))
                return
            }

            guard requestGeneration.isCurrent(generation) else { return }
            if shouldAutoCopy {
                writeClipboard(response.targetText)
            }

            let result = TranslatedRegion(
                original: merged,
                translation: response.targetText,
                detectedSource: Locale.Language(identifier: detectedSource.isEmpty ? "en" : detectedSource)
            )
            finishTranslation(with: result, generation: generation)
        } catch {
            guard requestGeneration.isCurrent(generation) else { return }
            if let message = TranslationResultView.visibleFailureMessage(for: error) {
                phase = .failed(message)
            }
        }
    }

    private func buildAppleConfig(generation: UUID) {
        guard requestGeneration.isCurrent(generation) else { return }
        let combined = composedSourceText
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)
        let detected = recognizer.dominantLanguage?.rawValue

        if let detected, detected.lowercased() == target.lowercased() {
            let name = Locale.current.localizedString(forIdentifier: target) ?? target
            phase = .failed(String(localized: "This text is already in \(name). Choose another target language."))
            activeAppleGenerationID = nil
            runConfig = nil
            return
        }

        let sourceLanguage = detected.map { Locale.Language(identifier: $0) }
        let targetLanguage = Locale.Language(identifier: target)
        activeAppleGenerationID = generation
#if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            runConfig = TranslationSession.Configuration(
                source: sourceLanguage,
                target: targetLanguage,
                preferredStrategy: .highFidelity
            )
            return
        }
#endif
        runConfig = TranslationSession.Configuration(
            source: sourceLanguage,
            target: targetLanguage
        )
    }

    private func runProviderTranslation(generation: UUID) async {
        let joinedOriginal = composedSourceText
        let activeTarget = target
        let activeProvider = provider
        let activeConfig = providerConfig
        let shouldAutoCopy = autoCopy
        guard !joinedOriginal.isEmpty else {
            guard requestGeneration.isCurrent(generation) else { return }
            phase = .failed(String(localized: "No text to translate."))
            return
        }
        let merged = TextRegion(
            text: joinedOriginal,
            boundingBox: primaryRegion?.boundingBox ?? .zero,
            confidence: 1.0
        )
        do {
            var response: ProviderTranslationResult?
            var lastUIUpdateUptime: TimeInterval = 0
            let streamUpdateInterval: TimeInterval = 1.0 / 30.0
            for try await update in streamTranslation(
                joinedOriginal,
                activeTarget,
                activeProvider,
                activeConfig
            ) {
                try Task.checkCancellation()
                guard requestGeneration.isCurrent(generation) else { return }
                response = update
                let now = ProcessInfo.processInfo.systemUptime
                if lastUIUpdateUptime == 0 || now - lastUIUpdateUptime >= streamUpdateInterval {
                    lastUIUpdateUptime = now
                    phase = .streaming(TranslatedRegion(
                        original: merged,
                        translation: update.text,
                        detectedSource: Locale.Language(identifier: update.detectedSource ?? "und")
                    ))
                }
            }
            guard !Task.isCancelled, requestGeneration.isCurrent(generation) else { return }
            guard let response, !response.text.isEmpty else {
                phase = .failed(String(localized: "Translation returned no results. Try changing the target language."))
                return
            }

            if shouldAutoCopy {
                writeClipboard(response.text)
            }

            let result = TranslatedRegion(
                original: merged,
                translation: response.text,
                detectedSource: Locale.Language(identifier: response.detectedSource ?? "und")
            )
            finishTranslation(with: result, generation: generation)
        } catch {
            guard requestGeneration.isCurrent(generation) else { return }
            if let message = TranslationResultView.visibleFailureMessage(for: error) {
                phase = .failed(message)
            }
        }
    }

    private func finishTranslation(with result: TranslatedRegion, generation: UUID) {
        guard requestGeneration.isCurrent(generation) else { return }
        parsedTranslationBlocks = TranslationTextBlockParser.parse(result.translation)
        phase = .done([result])
        guard !completionReported else { return }
        completionReported = true
        onTranslationCompleted?()
    }
}

struct TranslationResultView: View {
    typealias Phase = TranslationPanelState.Phase

    @Bindable var state: TranslationPanelState

    /// Read-only accessors kept for source and test compatibility.
    var provider: TranslationProviderKind { state.provider }
    var target: String { state.target }
    var autoCopy: Bool { state.autoCopy }

    @Environment(\.colorScheme) private var scheme
    @State private var originalExpanded: Bool = false
    @State private var didLoadSupportedLanguages = false

    init(state: TranslationPanelState) {
        self.state = state
    }

    /// Convenience initializer for direct view usage/previews.
    init(
        regions: [TextRegion],
        target: String,
        provider: TranslationProviderKind,
        providerConfig: TranslationProviderConfiguration,
        autoCopy: Bool,
        showOriginal: Bool,
        onClose: @escaping () -> Void,
        onPinChanged: @escaping (Bool) -> Void,
        onTranslationCompleted: @escaping () -> Void,
        height: CGFloat,
        precomposedSourceText: String? = nil
    ) {
        let model = TranslationPanelState(
            target: target,
            provider: provider,
            providerConfig: providerConfig,
            autoCopy: autoCopy,
            showOriginal: showOriginal
        )
        let options = TranslationRequestOptions(
            connection: TranslationConnection(provider, endpoint: providerConfig.endpoint),
            config: providerConfig,
            autoCopy: autoCopy,
            target: target
        )
        model.setTranslation(
            regions: regions,
            options: options,
            precomposedSourceText: precomposedSourceText,
            height: height
        )
        model.onClose = onClose
        model.onPinChanged = onPinChanged
        model.onTranslationCompleted = onTranslationCompleted
        self.state = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(detectedCode: currentRegion?.detectedSource.languageCode?.identifier)

            if state.showExternalProviderNotice && state.provider != .apple {
                externalProviderNoticeBanner
            }

            middleContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            footer(copiedMessage: shouldShowCopied ? "Copied" : nil)
        }
        .frame(width: 420, height: state.height)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    scheme == .light ? CapsoPalette.lightFloatingBorder : Color.white.opacity(0.12),
                    lineWidth: scheme == .light ? 1 : 0.5
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: scheme == .light ? Color(red: 24 / 255, green: 34 / 255, blue: 48 / 255).opacity(0.14) : .clear,
            radius: scheme == .light ? 12 : 0,
            y: scheme == .light ? 4 : 0
        )
        .onAppear {
            if state.mode == .translating {
                originalExpanded = false
                state.startTranslationIfNeeded()
            }
        }
        .onChange(of: state.mode) { _, newMode in
            if newMode == .translating {
                originalExpanded = false
                state.startTranslationIfNeeded()
            } else {
                state.cancelActiveTranslation(markCancelled: false)
            }
        }
        .onChange(of: state.translationRunID) { _, _ in
            if state.mode == .translating {
                originalExpanded = false
                state.startTranslationIfNeeded()
            }
        }
        .onDisappear { state.cancelActiveTranslation(markCancelled: false) }
        .translationTask(state.runConfig) { session in
            await state.runAppleTranslation(using: session)
        }
    }

    private var externalProviderNoticeBanner: some View {
        let connection = TranslationConnection(state.provider, endpoint: state.providerConfig.endpoint)
        return HStack(spacing: 8) {
            Image(systemName: connection.usesCustomEndpoint ? "network" : "cloud")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(String(localized: "Text is sent to \(connection.displayName)"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                state.showExternalProviderNotice = false
                state.onDismissExternalNotice?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
        .overlay(Divider().padding(.horizontal, 12), alignment: .bottom)
    }

    @ViewBuilder
    private var middleContent: some View {
        switch state.mode {
        case .compose:
            composeSection
        case .recognizing:
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Recognizing text…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ocrEmpty:
            ocrRecoveryView(
                symbol: "text.viewfinder",
                symbolColor: .secondary,
                message: String(localized: "No text detected")
            )
        case .ocrFailed(let message):
            ocrRecoveryView(
                symbol: "exclamationmark.triangle",
                symbolColor: Color(nsColor: .recoveryWarning),
                message: message
            )
        case .permissionRequired(let message):
            permissionRecoveryView(message: message)
        case .translating:
            translationContent
        }
    }

    private var composeInput: TypedTranslationInput {
        TypedTranslationInput(rawText: state.composeText)
    }

    private var composeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Original")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(1.0)
                .padding(.top, 10)

            PaperTextEditor(
                initialText: state.composeText,
                label: String(localized: "Original"),
                compact: true
            ) {
                state.composeText = $0
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    state.onClose?()
                }

                Button {
                    submitCompose()
                } label: {
                    Label("Translate", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!composeInput.canSubmit)
            }
            .padding(.bottom, 10)
        }
        .padding(.horizontal, 14)
        .background(PaperTextEditor.background(for: scheme).opacity(0.65))
    }

    private func submitCompose() {
        guard composeInput.canSubmit else { return }
        state.onSubmitCompose?(state.composeText)
    }

    private func ocrRecoveryView(symbol: String, symbolColor: Color, message: String) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(symbolColor)
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let onOpenInOCR = state.onOpenInOCR {
                    Button("Open in OCR", action: onOpenInOCR)
                        .buttonStyle(RecoveryButtonStyle(primary: false))
                }
                if let onRetryOCR = state.onRetryOCR {
                    Button("Retry", action: onRetryOCR)
                        .buttonStyle(RecoveryButtonStyle())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func permissionRecoveryView(message: String) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let onRetryPermission = state.onRetryPermission {
                    Button("Retry", action: onRetryPermission)
                        .buttonStyle(RecoveryButtonStyle(primary: false))
                }
                if let onOpenAccessibilitySettings = state.onOpenAccessibilitySettings {
                    Button("Open Settings", action: onOpenAccessibilitySettings)
                        .buttonStyle(RecoveryButtonStyle())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var translationContent: some View {
        switch state.phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text("Translating…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
        case .done, .streaming:
            ScrollView {
                resultSections
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .cancelled:
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Translation cancelled.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 315, alignment: .leading)
                }
                HStack(spacing: 8) {
                    if let onOpenInOCR = state.onOpenInOCR {
                        Button("Open in OCR", action: onOpenInOCR)
                            .buttonStyle(RecoveryButtonStyle(primary: false))
                    }
                    Button("Retry") {
                        originalExpanded = false
                        state.retryTranslation()
                    }
                    .buttonStyle(RecoveryButtonStyle())
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            TranslationFailureView(
                message: message,
                onOpenInOCR: state.onOpenInOCR,
                onRetry: {
                    originalExpanded = false
                    state.retryTranslation()
                },
                onSettings: openTranslationSettings
            )
        }
    }

    private var resultSections: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let region = currentRegion {
                sectionLabel("TRANSLATION")
                translatedText
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)

                if isDone {
                    Divider().padding(.horizontal, 12)
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Translating…")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }

                if isDone && state.showOriginal {
                    HStack(spacing: 8) {
                        Button(action: toggleOriginal) {
                            HStack(spacing: 8) {
                                Text("ORIGINAL")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .tracking(1.0)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(originalExpanded ? 90 : 0))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)

                        Button(action: { state.copyText(region.original.text) }) {
                            Image(systemName: "doc.on.doc")
                                .frame(width: 24, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Copy original")
                        .help("Copy original")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)

                    if originalExpanded {
                        renderedBlocks(
                            state.parsedOriginalBlocks,
                            bodyFont: .system(size: 13),
                            bodyColor: .secondary,
                            markerColor: .tertiary
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                        .transition(.opacity)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var translatedText: some View {
        if let text = translationParagraph {
            TranslationParagraphView(text: text)
                .id(state.translationRunID)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            renderedBlocks(
                state.parsedTranslationBlocks,
                bodyFont: .system(size: 15, weight: .medium),
                bodyColor: .primary,
                markerColor: .tertiary
            )
        }
    }

    // Keep the same text view and selection when a stream finishes as one paragraph.
    private var translationParagraph: String? {
        if case .streaming(let region) = state.phase { return region.translation }
        let blocks = state.parsedTranslationBlocks
        guard blocks.count == 1, case .paragraph(let text) = blocks[0] else { return nil }
        return text
    }

    @ViewBuilder
    private func renderedBlocks<BC: ShapeStyle, MC: ShapeStyle>(
        _ blocks: [TranslationTextBlock],
        bodyFont: Font,
        bodyColor: BC,
        markerColor: MC
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { blockIndex in
                switch blocks[blockIndex] {
                case .paragraph(let body):
                    Text(body)
                        .font(bodyFont)
                        .foregroundStyle(bodyColor)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                case .bulletList(let items):
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(items.indices, id: \.self) { index in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("•")
                                    .font(bodyFont)
                                    .foregroundStyle(markerColor)
                                    .frame(width: 10, alignment: .center)
                                Text(items[index])
                                    .font(bodyFont)
                                    .foregroundStyle(bodyColor)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                case .numberedList(let items):
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(item.number).")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(markerColor)
                                    .fixedSize()
                                    .frame(minWidth: 22, alignment: .trailing)
                                Text(item.text)
                                    .font(bodyFont)
                                    .foregroundStyle(bodyColor)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Header & Footer

    var canCopyTranslation: Bool {
        state.canCopyTranslation
    }

    private func header(detectedCode: String?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button(action: togglePin) {
                    Image(systemName: state.isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(state.isPinned ? Color(nsColor: .systemBlue) : Color.primary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.isPinned ? "Unpin" : "Pin to screen")
                .help(state.isPinned ? "Unpin" : "Pin to screen")

                if state.showsHeaderOpenInOCR, let onOpenInOCR = state.onOpenInOCR {
                    Button(action: onOpenInOCR) {
                        Image(systemName: "text.viewfinder")
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in OCR")
                    .help("Open in OCR")
                }
            }

            Spacer(minLength: 0)

            Button {
                state.copyTranslation()
            } label: {
                Image(systemName: "doc.on.doc")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCopyTranslation)
            .opacity(canCopyTranslation ? 1 : 0.35)
            .accessibilityLabel("Copy translation")
            .help(String(localized: "Copy translation") + " (⇧⌘C)")
            .accessibilityHint(Text(verbatim: "⇧⌘C"))

            FloatingCloseButton {
                state.onClose?()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 37)
        .overlay {
            Button {
                state.isLanguagePickerPresented.toggle()
                loadSupportedLanguagesIfNeeded()
            } label: {
                HStack(spacing: 4) {
                    Text(languagePair(detectedCode: detectedCode))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 250)
            .popover(isPresented: $state.isLanguagePickerPresented, arrowEdge: .bottom) {
                TranslationLanguagePickerPopover(
                    current: state.target,
                    available: state.availableLanguageCodes,
                    onPick: { newCode in
                        state.selectTargetLanguage(newCode)
                    },
                    onOpenSettings: {
                        state.isLanguagePickerPresented = false
                        openTranslationSettings()
                    }
                )
            }
        }
        .overlay(Divider().padding(.horizontal, 12), alignment: .bottom)
        .background(WindowDragHandle(onDragEnded: { origin in
            state.onWindowDragged?(origin)
        }))
    }

    private func loadSupportedLanguagesIfNeeded() {
        guard !didLoadSupportedLanguages else { return }
        didLoadSupportedLanguages = true
        Task { @MainActor in
            let codes = await LanguagePreference.loadSupportedLanguageCodes()
            if !codes.isEmpty {
                state.availableLanguageCodes = codes
            }
        }
    }

    private func footer(copiedMessage: String?) -> some View {
        HStack {
            Text(TranslationConnection(state.provider, endpoint: state.providerConfig.endpoint).displayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            if let copiedMessage {
                Circle().fill(Color.green).frame(width: 4, height: 4)
                Text(LocalizedStringKey(copiedMessage))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text(footerShortcutHint)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.02))
        .overlay(Divider().padding(.horizontal, 12), alignment: .top)
    }

    private var footerShortcutHint: String {
        switch state.mode {
        case .compose:
            return "⌘↩  Esc"
        case .translating:
            return (state.autoCopy || !canCopyTranslation) ? "Esc" : "⇧⌘C  Esc"
        case .recognizing, .ocrEmpty, .ocrFailed, .permissionRequired:
            return "Esc"
        }
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .tracking(1.0)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }

    private func languagePair(detectedCode: String?) -> String {
        let source = detectedCode?.uppercased() ?? "Auto"
        let targetName = Locale.current.localizedString(forIdentifier: state.target) ?? state.target
        return "\(source) → \(targetName)"
    }

    private func toggleOriginal() {
        withAnimation(.easeOut(duration: 0.22)) {
            originalExpanded.toggle()
        }
    }

    private func togglePin() {
        state.isPinned.toggle()
        state.onPinChanged?(state.isPinned)
    }

    // MARK: - Derived state

    private var currentRegion: TranslatedRegion? {
        guard state.mode == .translating else { return nil }
        switch state.phase {
        case .done(let regions): return regions.first
        case .streaming(let region): return region
        default: return nil
        }
    }

    private var isDone: Bool {
        guard state.mode == .translating else { return false }
        if case .done = state.phase { return true }
        return false
    }

    private var shouldShowCopied: Bool {
        if state.autoCopy && isDone { return true }
        return state.manualCopyShown
    }

    // MARK: - Logic

    private func openTranslationSettings() {
        NotificationCenter.default.post(name: .openPreferencesTab, object: PreferencesTab.ocr)
    }

    static func visibleFailureMessage(for error: Error) -> String? {
        if error is CancellationError {
            return nil
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return nil
        }
        return error.localizedDescription
    }
}

struct TranslationFailureView: View {
    let message: String
    var onOpenInOCR: (() -> Void)? = nil
    let onRetry: () -> Void
    let onSettings: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(nsColor: .recoveryWarning))
                    .accessibilityHidden(true)
                FailureReason(message: message)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .frame(maxWidth: 315, alignment: .leading)
            }
            HStack(spacing: 8) {
                if let onOpenInOCR {
                    Button("Open in OCR", action: onOpenInOCR)
                        .buttonStyle(RecoveryButtonStyle(primary: false))
                }
                Button("Open Settings", action: onSettings)
                    .buttonStyle(RecoveryButtonStyle(primary: false))
                Button("Retry", action: onRetry)
                    .buttonStyle(RecoveryButtonStyle())
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
