import EditorKit
import SpeechKit
import SwiftUI

enum SmartCutPopoverLayout {
    static let popoverWidth: CGFloat = 372
    static let maxPopoverHeight: CGFloat = 256
    static let candidateListMaxHeight: CGFloat = 108
    static let caretSize = CGSize(width: 12, height: 6)
    static let anchorGap: CGFloat = 8

    struct Placement: Equatable, Sendable {
        let originX: CGFloat
        let caretCenterX: CGFloat
    }

    static func horizontalPlacement(
        anchorMidX: CGFloat,
        containerWidth: CGFloat,
        popoverWidth: CGFloat = Self.popoverWidth
    ) -> Placement {
        let effectiveWidth = min(popoverWidth, max(0, containerWidth))
        let maxOriginX = max(0, containerWidth - effectiveWidth)
        let originX = min(max(0, anchorMidX - effectiveWidth / 2), maxOriginX)
        let caretInset: CGFloat = min(20, effectiveWidth / 2)
        let rawCaretX = anchorMidX - originX
        let caretCenterX = min(max(caretInset, rawCaretX), max(caretInset, effectiveWidth - caretInset))
        return Placement(originX: originX, caretCenterX: caretCenterX)
    }
}

struct AcousticTrimSheetView: View {
    @Bindable var coordinator: EditorCoordinator
    var caretCenterX: CGFloat? = nil

    @State private var lastFixedThresholdDBFS: Double = AcousticAnalysisOptions.defaultSilenceThresholdDBFS

    static let popoverWidth: CGFloat = SmartCutPopoverLayout.popoverWidth
    static let maxPopoverHeight: CGFloat = SmartCutPopoverLayout.maxPopoverHeight
    static let candidateListMaxHeight: CGFloat = SmartCutPopoverLayout.candidateListMaxHeight

    private var selectedCandidates: [AcousticCutCandidate] {
        coordinator.acousticCandidates.filter(\.isSelected)
    }

    private var isBusy: Bool {
        coordinator.isAnalyzingAcoustics || coordinator.isAcousticReanalysisPending
    }

    private var canApply: Bool {
        coordinator.canApplyAcousticCuts
    }

    private var totalSavedDuration: TimeInterval {
        selectedCandidates.reduce(0) { $0 + $1.duration }
    }

    private var isAdaptiveThreshold: Bool {
        coordinator.acousticOptions.silenceThresholdDBFS == nil
    }

    private var thresholdSliderBinding: Binding<Double> {
        Binding(
            get: {
                coordinator.acousticOptions.silenceThresholdDBFS ?? lastFixedThresholdDBFS
            },
            set: { newValue in
                let rounded = newValue.rounded()
                lastFixedThresholdDBFS = rounded
                var updated = coordinator.acousticOptions
                updated.silenceThresholdDBFS = rounded
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private var adaptiveToggleBinding: Binding<Bool> {
        Binding(
            get: { isAdaptiveThreshold },
            set: { useAdaptive in
                var updated = coordinator.acousticOptions
                if useAdaptive {
                    if let current = updated.silenceThresholdDBFS {
                        lastFixedThresholdDBFS = current
                    }
                    updated.silenceThresholdDBFS = nil
                } else {
                    updated.silenceThresholdDBFS = lastFixedThresholdDBFS
                }
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private var minPauseBinding: Binding<TimeInterval> {
        Binding(
            get: { coordinator.acousticOptions.minPauseDuration },
            set: { newValue in
                var updated = coordinator.acousticOptions
                updated.minPauseDuration = newValue
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private var silenceFilterBinding: Binding<Bool> {
        Binding(
            get: { coordinator.acousticOptions.includeSilencePauses },
            set: { newValue in
                var updated = coordinator.acousticOptions
                updated.includeSilencePauses = newValue
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private var fillerFilterBinding: Binding<Bool> {
        Binding(
            get: { coordinator.acousticOptions.includeFillerWords },
            set: { newValue in
                var updated = coordinator.acousticOptions
                updated.includeFillerWords = newValue
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private var repeatedTakeFilterBinding: Binding<Bool> {
        Binding(
            get: { coordinator.acousticOptions.includeRepeatedTakes },
            set: { newValue in
                var updated = coordinator.acousticOptions
                updated.includeRepeatedTakes = newValue
                coordinator.scheduleAcousticReanalysis(options: updated)
            }
        )
    }

    private func dismissPopover() {
        coordinator.dismissSmartCutPopover()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(spacing: 0) {
            header
            Divider().overlay(CapsoPalette.studioHairline)
            optionsBar
            Divider().overlay(CapsoPalette.studioHairline)
            candidateList
            Divider().overlay(CapsoPalette.studioHairline)
            footer
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: Self.maxPopoverHeight)
        .background(
            shape.fill(Color(red: 42 / 255, green: 44 / 255, blue: 50 / 255).opacity(0.96))
        )
        .overlay(
            shape.strokeBorder(CapsoPalette.darkHUDRim, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .bottomLeading) {
            if let caretCenterX {
                DownwardPopoverCaret()
                    .fill(Color(red: 42 / 255, green: 44 / 255, blue: 50 / 255).opacity(0.96))
                    .overlay(
                        DownwardPopoverCaret()
                            .stroke(CapsoPalette.darkHUDRim, lineWidth: 0.5)
                    )
                    .frame(
                        width: SmartCutPopoverLayout.caretSize.width,
                        height: SmartCutPopoverLayout.caretSize.height
                    )
                    .offset(
                        x: caretCenterX - SmartCutPopoverLayout.caretSize.width / 2,
                        y: SmartCutPopoverLayout.caretSize.height - 0.5
                    )
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
        .onAppear {
            if let threshold = coordinator.acousticOptions.silenceThresholdDBFS {
                lastFixedThresholdDBFS = threshold
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.smartCutPopover")
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.recordingText("Smart Cut"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Text(coordinator.recordingText("Click a pause or waveform to audition."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(CapsoPalette.studioMutedText)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !coordinator.acousticCandidates.isEmpty && !isBusy {
                Text(coordinator.recordingText("%.2fs", -totalSavedDuration))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(CapsoPalette.startCaptureGreen)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(CapsoPalette.startCaptureGreen.opacity(0.16), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(CapsoPalette.startCaptureGreen.opacity(0.4), lineWidth: 0.5)
                    )
            }

            FloatingCloseButton(
                label: coordinator.recordingText("Close"),
                circleSize: 20,
                style: .darkHUD
            ) {
                dismissPopover()
            }
            .accessibilityIdentifier("editor.smartCutPopover.close")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
    }

    private var optionsBar: some View {
        VStack(spacing: 5) {
            HStack(spacing: 10) {
                // Threshold dB slider + Adaptive toggle
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(coordinator.recordingText("Threshold"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(CapsoPalette.studioMutedText)
                        Spacer(minLength: 2)
                        Toggle(coordinator.recordingText("Adaptive"), isOn: adaptiveToggleBinding)
                            .toggleStyle(.checkbox)
                            .controlSize(.mini)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(CapsoPalette.studioMutedText)
                        Text(thresholdValueLabel)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(isAdaptiveThreshold ? CapsoPalette.studioMutedText : .white)
                            .frame(minWidth: 36, alignment: .trailing)
                    }
                    Slider(
                        value: thresholdSliderBinding,
                        in: AcousticAnalysisOptions.silenceThresholdRange,
                        step: 1
                    )
                    .controlSize(.mini)
                    .tint(CapsoPalette.darkAccent)
                    .disabled(isAdaptiveThreshold)
                    .opacity(isAdaptiveThreshold ? 0.45 : 1.0)
                    .accessibilityLabel(coordinator.recordingText("Threshold"))
                }
                .frame(maxWidth: .infinity)

                // Min Pause slider
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(coordinator.recordingText("Min Pause"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(CapsoPalette.studioMutedText)
                        Spacer(minLength: 2)
                        Text(coordinator.recordingText("%.2fs", coordinator.acousticOptions.minPauseDuration))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    Slider(value: minPauseBinding, in: 0.25...2.0, step: 0.05)
                        .controlSize(.mini)
                        .tint(CapsoPalette.darkAccent)
                        .accessibilityLabel(coordinator.recordingText("Min Pause"))
                }
                .frame(width: 132)
            }

            HStack(spacing: 8) {
                Toggle(coordinator.recordingText("Silence Pauses"), isOn: silenceFilterBinding)
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.system(size: 9.5))
                    .lineLimit(1)

                Toggle(coordinator.recordingText("Filler Words"), isOn: fillerFilterBinding)
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.system(size: 9.5))
                    .lineLimit(1)

                Toggle(coordinator.recordingText("Repeated Takes"), isOn: repeatedTakeFilterBinding)
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.system(size: 9.5))
                    .lineLimit(1)

                Spacer(minLength: 2)

                Button {
                    coordinator.startAcousticAnalysis()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help(coordinator.recordingText("Re-analyze"))
                .accessibilityLabel(coordinator.recordingText("Re-analyze"))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.025))
    }

    private var thresholdValueLabel: String {
        if let threshold = coordinator.acousticOptions.silenceThresholdDBFS {
            return coordinator.recordingText("%lld dB", Int(threshold.rounded()))
        }
        return coordinator.recordingText("Adaptive")
    }

    private var candidateList: some View {
        Group {
            if isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(coordinator.recordingText("Analyzing audio envelope and speech segments…"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 58)
            } else if let error = coordinator.acousticAnalysisError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(CapsoPalette.darkWarning)
                    Text(error)
                        .font(.system(size: 10.5))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(coordinator.recordingText("Retry")) {
                        coordinator.startAcousticAnalysis()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
                .frame(height: 58)
            } else if coordinator.acousticCandidates.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 15))
                        .foregroundStyle(CapsoPalette.startCaptureGreen)
                    Text(coordinator.recordingText("No long pauses or filler segments detected."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($coordinator.acousticCandidates) { $candidate in
                            candidateRow($candidate)
                            Divider()
                                .overlay(Color.white.opacity(0.06))
                        }
                    }
                }
                .frame(maxHeight: Self.candidateListMaxHeight)
            }
        }
    }

    private func candidateRow(_ candidate: Binding<AcousticCutCandidate>) -> some View {
        let value = candidate.wrappedValue
        let isAuditioning = coordinator.activeAcousticPreviewCandidateID == value.id
        return HStack(spacing: 6) {
            Toggle("", isOn: candidate.isSelected)
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .labelsHidden()

            Image(systemName: value.kind.systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isAuditioning ? CapsoPalette.darkWarning : badgeColor(for: value.kind))
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 0) {
                Text("\(coordinator.formatTime(value.startTime)) → \(coordinator.formatTime(value.endTime))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let detail = coordinator.ownsSourceFile ? value.transcriptExcerpt : value.label, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Text(coordinator.recordingText("%.2fs", -value.duration))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(CapsoPalette.darkWarning)

            Button {
                coordinator.previewAcousticCandidate(value)
            } label: {
                Image(systemName: isAuditioning ? "speaker.wave.2.fill" : "play.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(isAuditioning ? CapsoPalette.playheadYellow : .white)
                    .frame(width: 18, height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(isAuditioning ? CapsoPalette.playheadYellow.opacity(0.22) : Color.white.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(
                                isAuditioning ? CapsoPalette.playheadYellow.opacity(0.55) : Color.clear,
                                lineWidth: 0.5
                            )
                    )
            }
            .buttonStyle(.plain)
            .help(coordinator.recordingText("Audition segment in preview"))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 4)
        .background(isAuditioning ? CapsoPalette.darkWarning.opacity(0.13) : Color.clear)
        .overlay(alignment: .leading) {
            if isAuditioning {
                Rectangle()
                    .fill(CapsoPalette.darkWarning)
                    .frame(width: 2.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            coordinator.previewAcousticCandidate(value)
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.recordingText("%lld of %lld selected", selectedCandidates.count, coordinator.acousticCandidates.count))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Button(coordinator.recordingText("Select All")) {
                        for idx in coordinator.acousticCandidates.indices {
                            coordinator.acousticCandidates[idx].isSelected = true
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(CapsoPalette.darkAccent)
                    .disabled(isBusy || coordinator.acousticCandidates.isEmpty)

                    Button(coordinator.recordingText("None")) {
                        for idx in coordinator.acousticCandidates.indices {
                            coordinator.acousticCandidates[idx].isSelected = false
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(CapsoPalette.studioMutedText)
                    .disabled(isBusy || coordinator.acousticCandidates.isEmpty)
                }
            }

            Spacer(minLength: 4)

            Button(coordinator.recordingText("Done")) {
                dismissPopover()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("editor.smartCutPopover.done")

            Button(coordinator.recordingText("Apply %lld Cuts", selectedCandidates.count)) {
                guard canApply else { return }
                coordinator.applySelectedAcousticCuts()
            }
            .buttonStyle(.borderedProminent)
            .tint(CapsoPalette.darkAccent)
            .controlSize(.small)
            .disabled(!canApply)
            .keyboardShortcut(canApply ? .defaultAction : nil)
            .accessibilityIdentifier("editor.smartCutPopover.apply")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.14))
    }

    private func badgeColor(for kind: AcousticCutKind) -> Color {
        switch kind {
        case .silencePause: CapsoPalette.darkWarning
        case .fillerWord: .purple
        case .repeatedTake: CapsoPalette.darkAccent
        }
    }
}

private struct DownwardPopoverCaret: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}
