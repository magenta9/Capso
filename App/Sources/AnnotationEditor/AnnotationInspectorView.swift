// App/Sources/AnnotationEditor/AnnotationInspectorView.swift
import AppKit
import SwiftUI
import AnnotationKit
import SharedKit

/// Collapsible `286pt` right-hand Dark Studio inspector for Container 3 (`3B`)
/// hosting `Annotate`, `Crop`, and `Beautify` controls with uppercase kickers
/// outside `8pt` cards and neutral elevated (`white@20%`) secondary segmented controls.
struct AnnotationInspectorView: View {
    let mode: StudioSessionState.Mode
    let session: AnnotationToolSession
    let cropDraft: StudioCropDraft
    @Binding var beautifySettings: BeautifySettings

    let isAutoRedacting: Bool
    let onAutoRedact: () -> Void
    let onApplyCrop: () -> Void
    let onRevertCrop: () -> Void
    let isDisabled: Bool

    @AppStorage("annotationCustomCropRatios") private var customRatios: CustomCropRatioList = CustomCropRatioList(items: [])
    @State private var showAddCustomRatio = false
    @FocusState private var focusedCropField: StudioCropDraft.CropDimensionField?
    @FocusState private var focusedOutputField: StudioCropDraft.OutputField?

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(width: 1)

            VStack(spacing: 0) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        switch mode {
                        case .annotate:
                            annotateInspectorContent
                        case .crop:
                            cropInspectorContent
                        case .beautify:
                            BeautifyPanel(settings: $beautifySettings)
                        }
                    }
                    .padding(12)
                }

                if mode == .crop {
                    cropInspectorFooter
                }
            }
            .frame(width: StudioLayoutMetrics.inspectorWidth - 1)
            .background(CapsoPalette.studioChrome)
        }
        .frame(width: StudioLayoutMetrics.inspectorWidth)
        .disabled(isDisabled)
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showAddCustomRatio) {
            AddCustomCropRatioSheet(
                onAdd: { ratio in
                    addCustomRatio(ratio)
                    showAddCustomRatio = false
                },
                onCancel: { showAddCustomRatio = false }
            )
        }
        .onChange(of: focusedCropField) { oldField, newField in
            cropDraft.isEditingCropDimensionDrafts = newField != nil
            if let oldField, newField != oldField {
                cropDraft.commitCropDimensionDraft(for: oldField)
            }
        }
        .onChange(of: focusedOutputField) { oldField, newField in
            if let oldField, newField != oldField {
                cropDraft.commitOutputDraft(for: oldField)
            }
        }
    }

    // MARK: - Annotate Tab

    @ViewBuilder
    private var annotateInspectorContent: some View {
        @Bindable var bindableSession = session
        let activeTool = session.currentTool
        let isFontSizeMode = session.isFontSizeMode
        let selectedObject = session.document.selectedObject
        let activeSlot = AllInOneToolSlot.slot(containing: activeTool)

        let showsColor = AnnotationToolbarChrome.showsColorControl(
            for: activeTool,
            isFontSizeMode: isFontSizeMode,
            selectedObject: selectedObject
        )
        let showsSize = AnnotationToolbarChrome.showsSizeControl(
            for: activeTool,
            isFontSizeMode: isFontSizeMode,
            redactionMode: session.style.redactionMode,
            selectedObject: selectedObject
        )
        let showsFill = AnnotationToolbarChrome.showsFillToggle(
            for: activeTool,
            isFontSizeMode: isFontSizeMode,
            selectedObject: selectedObject
        )
        let showsLoupe = session.showsLoupeMagnification(for: activeTool)

        if activeSlot.isGrouped && !isFontSizeMode {
            VStack(alignment: .leading, spacing: 6) {
                CapsoInspectorSectionHeader("Tool")
                CapsoInspectorCard {
                    CapsoNeutralSegmentedControl(
                        options: activeSlot.members.map { tool in
                            .init(value: tool, label: tool.localizedToolName)
                        },
                        selection: $bindableSession.currentTool
                    )
                }
            }
        }

        if showsSize
            || (activeTool == .pixelate && !isFontSizeMode)
            || activeTool == .arrow
            || activeTool == .line
            || isFontSizeMode
            || showsLoupe
            || showsFill {
            VStack(alignment: .leading, spacing: 6) {
                CapsoInspectorSectionHeader("Style")
                CapsoInspectorCard {
                    VStack(alignment: .leading, spacing: 10) {
                        if showsSize {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(sizeLabel(for: activeTool, isFontSizeMode: isFontSizeMode))
                                        .font(.system(size: 12))
                                        .foregroundStyle(CapsoPalette.studioMutedText)
                                    Spacer()
                                    Text("\(Int(session.sliderValue.rounded())) pt")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(CapsoPalette.studioMutedText)
                                }
                                Slider(
                                    value: $bindableSession.sliderValue,
                                    in: AnnotationToolbarChrome.sizeRange(for: activeTool, isFontSizeMode: isFontSizeMode),
                                    step: AnnotationToolbarChrome.sizeStep(for: activeTool, isFontSizeMode: isFontSizeMode),
                                    onEditingChanged: { session.handleSizeSliderEditingChanged($0) }
                                )
                                .tint(CapsoPalette.darkAccent)
                                .onDisappear { session.finishSizeSliderEditing() }
                            }
                        }

                        if activeTool == .arrow || activeTool == .line {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Stroke Pattern")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                strokePatternControl(selection: $bindableSession.style.strokePattern)
                            }
                        }

                        if activeTool == .arrow {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Arrow Style")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                inlineArrowHeadControl(selection: $bindableSession.style.arrowHead)
                            }
                        }

                        if showsFill {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Fill Shape")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                CapsoNeutralSegmentedControl(
                                    options: [
                                        .init(value: false, label: String(localized: "Outline")),
                                        .init(value: true, label: String(localized: "Filled")),
                                    ],
                                    selection: $bindableSession.style.filled
                                )
                            }
                        }

                        if activeTool == .pixelate && !isFontSizeMode {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Redaction Mode")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                CapsoNeutralSegmentedControl(
                                    options: RedactionMode.allCases.map { mode in
                                        .init(value: mode, label: mode.label)
                                    },
                                    selection: $bindableSession.style.redactionMode
                                )
                                AnnotationToolbarAutoRedactButton(
                                    isRunning: isAutoRedacting,
                                    showsLabel: true,
                                    action: onAutoRedact
                                )
                            }
                        }

                        if isFontSizeMode {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Text")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                inspectorTextEffects(
                                    fill: $bindableSession.style.textFillEnabled,
                                    outline: $bindableSession.style.textOutlineEnabled,
                                    trace: $bindableSession.style.textStrokeEnabled
                                )
                            }
                        }

                        if showsLoupe {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Magnification")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(CapsoPalette.studioMutedText)
                                AnnotationToolbarLoupeMagnificationControl(
                                    selection: session.loupeMagnificationBinding,
                                    usesNeutralSelection: true
                                )
                            }
                        }
                    }
                }
            }
        }

        if showsColor {
            VStack(alignment: .leading, spacing: 6) {
                CapsoInspectorSectionHeader("Color")
                CapsoInspectorCard {
                    AnnotationColorControls(
                        currentColor: $bindableSession.style.color,
                        swatchSize: 17,
                        spacing: 3,
                        selectedRingColor: .white,
                        layout: .inspector
                    )
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            CapsoInspectorSectionHeader("Style Presets")
            CapsoInspectorCard {
                VStack(alignment: .leading, spacing: 8) {
                    if !session.presets.isEmpty {
                        VStack(spacing: 4) {
                            ForEach(session.presets) { preset in
                                HStack(spacing: 8) {
                                    Button {
                                        session.applyPreset(preset)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(nsImage: preset.swatch)
                                            Text(preset.title)
                                                .font(.system(size: 12))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        session.removePreset(preset)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(CapsoPalette.studioMutedText)
                                            .frame(width: 22, height: 22)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove")
                                }
                            }
                        }
                    }

                    Button {
                        session.saveCurrentStyleAsPreset()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Save Current Style")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(session.isEditingText)
                }
            }
        }
    }

    // MARK: - Crop Tab

    @ViewBuilder
    private var cropInspectorContent: some View {
        @Bindable var draft = cropDraft
        let isTransforming = draft.isTransformingImage

        VStack(alignment: .leading, spacing: 6) {
            CapsoInspectorSectionHeader("Aspect Ratio")
            CapsoInspectorCard {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                        ForEach(CropPreset.allCases, id: \.self) { preset in
                            let isSelected = draft.selectedCustom == nil && draft.preset == preset
                            Button {
                                draft.selectedCustom = nil
                                draft.preset = preset
                            } label: {
                                Text(preset.displayName)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Color.white : CapsoPalette.studioMutedText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 24)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(isSelected ? CapsoPalette.studioNeutralThumb : Color.black.opacity(0.24))
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .disabled(isTransforming)

                    if !customRatios.items.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Custom")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(CapsoPalette.studioMutedText)
                            ForEach(customRatios.items) { ratio in
                                let isSelected = draft.selectedCustom == ratio
                                HStack(spacing: 4) {
                                    Button {
                                        draft.selectedCustom = ratio
                                    } label: {
                                        HStack {
                                            Text(ratio.label)
                                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                            Spacer()
                                            if isSelected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 10, weight: .semibold))
                                            }
                                        }
                                        .foregroundStyle(isSelected ? .white : CapsoPalette.studioMutedText)
                                        .padding(.horizontal, 8)
                                        .frame(height: 24)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(isSelected ? CapsoPalette.studioNeutralThumb : Color.black.opacity(0.22))
                                        )
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        removeCustomRatio(ratio)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(CapsoPalette.studioMutedText)
                                            .frame(width: 22, height: 22)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(ratio.label)")
                                }
                            }
                        }
                        .disabled(isTransforming)
                    }

                    Button {
                        showAddCustomRatio = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("Add Custom Ratio…")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isTransforming)
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            CapsoInspectorSectionHeader("Dimensions")
            CapsoInspectorCard {
                HStack(spacing: 6) {
                    inspectorNumberField(text: $draft.cropWidthDraft, accessibilityID: "inspector-crop-width-field")
                        .focused($focusedCropField, equals: .width)
                        .onSubmit { draft.commitCropDimensionDraft(for: .width) }
                        .help("Width in pixels")
                    Text("×")
                        .font(.system(size: 12))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                    inspectorNumberField(text: $draft.cropHeightDraft, accessibilityID: "inspector-crop-height-field")
                        .focused($focusedCropField, equals: .height)
                        .onSubmit { draft.commitCropDimensionDraft(for: .height) }
                        .help("Height in pixels")
                    Text("px")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(CapsoPalette.studioMutedText)
                }
                .disabled(isTransforming)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            CapsoInspectorSectionHeader("Transform")
            CapsoInspectorCard {
                let canTransform = draft.canTransformImage && !isTransforming
                HStack(spacing: 8) {
                    Button {
                        draft.rotateCCW()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "rotate.left")
                                .font(.system(size: 12, weight: .medium))
                            Text("Rotate 90° CCW")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canTransform)
                    .opacity(canTransform ? 1 : 0.4)
                    .help(draft.canTransformImage
                        ? "Rotate 90° counter-clockwise"
                        : "Rotate is disabled while annotations are present")

                    Button {
                        draft.flipHorizontal()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                                .font(.system(size: 11.5, weight: .medium))
                            Text("Flip Horizontal")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canTransform)
                    .opacity(canTransform ? 1 : 0.4)
                    .help(draft.canTransformImage
                        ? "Flip horizontally"
                        : "Flip is disabled while annotations are present")
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            CapsoInspectorSectionHeader("Resize output")
            CapsoInspectorCard {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Resize output", isOn: $draft.resizeOutputEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(CapsoPalette.darkAccent)

                    if draft.resizeOutputEnabled {
                        HStack(spacing: 6) {
                            inspectorNumberField(text: $draft.outputWidthDraft, accessibilityID: "inspector-output-width-field")
                                .focused($focusedOutputField, equals: .width)
                                .onSubmit { draft.commitOutputDraft(for: .width) }
                                .help("Output width in pixels")
                            Text("×")
                                .font(.system(size: 12))
                                .foregroundStyle(CapsoPalette.studioMutedText)
                            inspectorNumberField(text: $draft.outputHeightDraft, accessibilityID: "inspector-output-height-field")
                                .focused($focusedOutputField, equals: .height)
                                .onSubmit { draft.commitOutputDraft(for: .height) }
                                .help("Output height in pixels")
                            Text("px")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(CapsoPalette.studioMutedText)

                            Button {
                                draft.outputAspectLocked.toggle()
                                if draft.outputAspectLocked {
                                    draft.commitOutputDraft(for: .width)
                                }
                            } label: {
                                Image(systemName: draft.outputAspectLocked ? "lock.fill" : "lock.open")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(draft.outputAspectLocked ? .white : CapsoPalette.studioMutedText)
                                    .frame(width: 24, height: 24)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(draft.outputAspectLocked ? "Keep crop aspect ratio" : "Allow custom output ratio")
                        }
                    }
                }
                .disabled(isTransforming)
            }
        }

        CapsoInspectorCard {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Snap handles to image edges", isOn: $draft.snapEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(CapsoPalette.darkAccent)
                Text("Hold ⌘ while dragging to disable temporarily.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(CapsoPalette.studioMutedText)
            }
        }
    }

    private var cropInspectorFooter: some View {
        let isTransforming = cropDraft.isTransformingImage
        let canRevert = !isTransforming && (!cropDraft.isIdentityCrop || cropDraft.resizeOutputEnabled)
        return VStack(spacing: 8) {
            Rectangle()
                .fill(CapsoPalette.studioHairline)
                .frame(height: 1)

            VStack(spacing: 6) {
                Button(action: onApplyCrop) {
                    Text("Apply Crop")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(CapsoPalette.darkAccent)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Apply Crop")
                .disabled(isTransforming)
                .opacity(isTransforming ? 0.5 : 1)

                Button(action: onRevertCrop) {
                    Text("Revert to Original")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.09))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Revert to Original")
                .disabled(!canRevert)
                .opacity(canRevert ? 1 : 0.4)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .background(CapsoPalette.studioChrome)
    }

    // MARK: - Controls

    private func strokePatternControl(selection: Binding<StrokePattern>) -> some View {
        HStack(spacing: 2) {
            ForEach(StrokePattern.allCases, id: \.self) { pattern in
                let isSelected = selection.wrappedValue == pattern
                Button {
                    selection.wrappedValue = pattern
                } label: {
                    StrokePatternGlyph(pattern: pattern)
                        .foregroundStyle(isSelected ? .white : CapsoPalette.studioMutedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? CapsoPalette.studioNeutralThumb : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: pattern.rawValue.capitalized))
                .floatingHelp(verbatim: pattern.rawValue.capitalized)
            }
        }
        .padding(2)
        .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false))
    }

    private func inlineArrowHeadControl(selection: Binding<ArrowHeadStyle>) -> some View {
        HStack(spacing: 2) {
            ForEach(ArrowHeadStyle.allCases, id: \.self) { style in
                let isSelected = selection.wrappedValue == style
                Button {
                    selection.wrappedValue = style
                } label: {
                    ArrowHeadGlyph(style: style)
                        .foregroundStyle(isSelected ? .white : CapsoPalette.studioMutedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? CapsoPalette.studioNeutralThumb : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: style.localizedName))
                .floatingHelp(verbatim: style.localizedName)
            }
        }
        .padding(2)
        .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false))
    }

    private func inspectorTextEffects(
        fill: Binding<Bool>,
        outline: Binding<Bool>,
        trace: Binding<Bool>
    ) -> some View {
        HStack(spacing: 2) {
            textEffectToggle(title: String(localized: "Fill"), help: "Text Fill", isOn: fill)
            textEffectToggle(title: String(localized: "Outline"), help: "Text Box Outline", isOn: outline)
            textEffectToggle(title: String(localized: "Trace"), help: "Text Trace", isOn: trace)
        }
        .padding(2)
        .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false))
    }

    private func textEffectToggle(title: String, help: LocalizedStringResource, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isOn.wrappedValue ? .semibold : .medium))
                .foregroundStyle(isOn.wrappedValue ? .white : CapsoPalette.studioMutedText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isOn.wrappedValue ? CapsoPalette.studioNeutralThumb : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .floatingHelp(help)
    }

    private func inspectorNumberField(text: Binding<String>, accessibilityID: String) -> some View {
        TextField("", text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            .accessibilityIdentifier(accessibilityID)
    }

    private func sizeLabel(for tool: AnnotationTool, isFontSizeMode: Bool) -> String {
        if isFontSizeMode { return String(localized: "Font Size") }
        switch tool {
        case .pixelate: return String(localized: "Block Size")
        case .counter: return String(localized: "Counter Size")
        case .highlighter: return String(localized: "Highlighter Width")
        default: return String(localized: "Line Width")
        }
    }

    private func addCustomRatio(_ ratio: CustomCropRatio) {
        var list = customRatios
        if !list.items.contains(ratio) {
            list.items.append(ratio)
            customRatios = list
        }
        cropDraft.selectedCustom = ratio
    }

    private func removeCustomRatio(_ ratio: CustomCropRatio) {
        var list = customRatios
        list.items.removeAll { $0 == ratio }
        customRatios = list
        if cropDraft.selectedCustom == ratio {
            cropDraft.selectedCustom = nil
        }
    }
}
