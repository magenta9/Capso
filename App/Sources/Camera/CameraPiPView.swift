// App/Sources/Camera/CameraPiPView.swift
import AppKit
import AVFoundation
import Observation
import QuartzCore
import SwiftUI
import CameraKit
import SharedKit

/// Native AppKit PiP preview view backed by a zero-copy `AVCaptureVideoPreviewLayer`.
/// Handles hardware clipping, border stroke, geometric shadow, horizontal mirroring,
/// and loading/stopped placeholder without SwiftUI rebuilds.
@MainActor
final class CameraPiPView: NSView {
    private let cameraManager: CameraManager
    private var shape: CameraShape
    private var isMirrored: Bool
    private var usePresentationChrome: Bool

    private let shadowLayer = CALayer()
    private let clipLayer = CALayer()
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let placeholderImageView = NSImageView()
    private var isInvalidated = false
    private var lastAppliedSize: CGSize?
    private var lastAppliedShape: CameraShape?

    init(
        cameraManager: CameraManager,
        shape: CameraShape,
        mirror: Bool,
        usePresentationChrome: Bool,
        frame: NSRect
    ) {
        self.cameraManager = cameraManager
        self.shape = shape
        self.isMirrored = mirror
        self.usePresentationChrome = usePresentationChrome
        self.previewLayer = AVCaptureVideoPreviewLayer(session: cameraManager.captureSession)
        super.init(frame: frame)

        wantsLayer = true
        autoresizingMask = [.width, .height]

        setupLayers()
        setupPlaceholder()
        applyAppearance()
        updateGeometry(for: frame.size)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionDidStartRunning),
            name: AVCaptureSession.didStartRunningNotification,
            object: cameraManager.captureSession
        )

        observeCameraSessionState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// `CameraPiPWindow` is non-key (`canBecomeKey == false`); accepting first
    /// mouse ensures clicks and drags reach `CameraPiPWindow.mouseDown` without
    /// requiring an active or key window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Prevent `isMovableByWindowBackground` from hijacking `mouseDown` before
    /// `CameraPiPWindow` handles resize-handle drags, click-to-present, and drags.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func layout() {
        super.layout()
        updateGeometry(for: bounds.size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateGeometry(for: newSize)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
    }

    func configure(shape: CameraShape, mirror: Bool, usePresentationChrome: Bool) {
        self.shape = shape
        self.isMirrored = mirror
        self.usePresentationChrome = usePresentationChrome

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyAppearance()
        applyGeometry(for: bounds.size, force: true)
        CATransaction.commit()
    }

    func updateGeometry(for size: CGSize) {
        guard lastAppliedSize != size || lastAppliedShape != shape else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometry(for: size, force: false)
        CATransaction.commit()
    }

    func detachSession() {
        isInvalidated = true
        NotificationCenter.default.removeObserver(self)
        previewLayer.session = nil
    }

    // MARK: - Setup & Layer Updates

    private func setupLayers() {
        guard let rootLayer = layer else { return }
        rootLayer.masksToBounds = false

        shadowLayer.masksToBounds = false
        shadowLayer.shadowColor = NSColor.black.cgColor

        clipLayer.backgroundColor = NSColor.black.cgColor
        clipLayer.masksToBounds = true

        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        rootLayer.addSublayer(shadowLayer)
        shadowLayer.addSublayer(clipLayer)
        clipLayer.addSublayer(previewLayer)

        updateBackingScale()
    }

    private func setupPlaceholder() {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)
        placeholderImageView.image = NSImage(
            systemSymbolName: "camera.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(symbolConfig)
        placeholderImageView.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        placeholderImageView.imageScaling = .scaleNone
        placeholderImageView.sizeToFit()
        addSubview(placeholderImageView)
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        shadowLayer.contentsScale = scale
        clipLayer.contentsScale = scale
        previewLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyAppearance() {
        clipLayer.borderWidth = usePresentationChrome ? 1.0 : 2.5
        clipLayer.borderColor = NSColor.white.withAlphaComponent(
            usePresentationChrome ? 0.18 : 0.4
        ).cgColor

        // Drop shadow adds depth on rectangular shapes but looks muddy on a circle —
        // skip the shadow for `.circle` to keep it a clean, pure disc.
        if shape == .circle {
            shadowLayer.shadowOpacity = 0
            shadowLayer.shadowRadius = 0
            shadowLayer.shadowOffset = .zero
            shadowLayer.shadowPath = nil
        } else {
            shadowLayer.shadowOpacity = usePresentationChrome ? 0.18 : 0.5
            shadowLayer.shadowRadius = usePresentationChrome ? 4 : 10
            // AppKit non-flipped coordinates have +Y upward, so negative height offsets downward.
            shadowLayer.shadowOffset = CGSize(width: 0, height: usePresentationChrome ? -1 : -4)
        }

        applyMirroring()
    }

    private func applyGeometry(for size: CGSize, force: Bool = false) {
        guard force || lastAppliedSize != size || lastAppliedShape != shape else { return }
        lastAppliedSize = size
        lastAppliedShape = shape

        let rect = CGRect(origin: .zero, size: size)
        shadowLayer.frame = rect
        clipLayer.frame = rect

        let cornerRadius: CGFloat
        if shape == .circle {
            cornerRadius = min(rect.width, rect.height) / 2
            clipLayer.cornerCurve = .circular
        } else {
            cornerRadius = 12
            clipLayer.cornerCurve = .continuous
        }
        clipLayer.cornerRadius = cornerRadius

        // Use bounds + position instead of frame because previewLayer carries a scale transform.
        previewLayer.bounds = rect
        previewLayer.position = CGPoint(x: rect.midX, y: rect.midY)

        if shape == .circle || rect.width <= 0 || rect.height <= 0 {
            shadowLayer.shadowPath = nil
        } else {
            let clampedRadius = min(cornerRadius, rect.width / 2, rect.height / 2)
            shadowLayer.shadowPath = CGPath(
                roundedRect: rect,
                cornerWidth: clampedRadius,
                cornerHeight: clampedRadius,
                transform: nil
            )
        }

        if !placeholderImageView.isHidden {
            layoutPlaceholder(in: rect)
        }
    }

    private func layoutPlaceholder(in rect: CGRect) {
        let iconSize = placeholderImageView.fittingSize
        placeholderImageView.frame = CGRect(
            x: round((rect.width - iconSize.width) / 2),
            y: round((rect.height - iconSize.height) / 2),
            width: iconSize.width,
            height: iconSize.height
        )
    }

    private func applyMirroring() {
        // Normalize hardware connection mirroring so AVFoundation's automatic front-camera
        // mirroring never double-flips or conflicts with `settings.cameraMirror`.
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            if connection.automaticallyAdjustsVideoMirroring {
                connection.automaticallyAdjustsVideoMirroring = false
            }
            if connection.isVideoMirrored {
                connection.isVideoMirrored = false
            }
        }
        previewLayer.transform = isMirrored
            ? CATransform3DMakeScale(-1, 1, 1)
            : CATransform3DIdentity
    }

    private func observeCameraSessionState() {
        guard !isInvalidated else { return }
        let running = withObservationTracking {
            cameraManager.isSessionRunning
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeCameraSessionState()
            }
        }
        updatePreviewVisibility(isSessionRunning: running)
    }

    private func updatePreviewVisibility(isSessionRunning: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isSessionRunning {
            applyMirroring()
        }
        previewLayer.isHidden = !isSessionRunning
        placeholderImageView.isHidden = isSessionRunning
        if !isSessionRunning {
            layoutPlaceholder(in: bounds)
        }
        CATransaction.commit()
    }

    @objc nonisolated private func handleSessionDidStartRunning() {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidated else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.applyMirroring()
            CATransaction.commit()
        }
    }
}

// MARK: - Minimal Floating Quick Pill View

@MainActor
@Observable
final class CameraPiPQuickPillState {
    var selectedShape: CameraShape
    var isMirrored: Bool
    var canEnterPresentationMode: Bool
    var isPresentationMode: Bool

    init(
        selectedShape: CameraShape,
        isMirrored: Bool,
        canEnterPresentationMode: Bool,
        isPresentationMode: Bool
    ) {
        self.selectedShape = selectedShape
        self.isMirrored = isMirrored
        self.canEnterPresentationMode = canEnterPresentationMode
        self.isPresentationMode = isPresentationMode
    }
}

struct CameraPiPQuickPillView: View {
    static let pillHeight: CGFloat = 34
    static let buttonSize: CGFloat = 26
    static let buttonSpacing: CGFloat = 2
    static let horizontalPadding: CGFloat = 5
    static let dividerTotalWidth: CGFloat = 7
    static let cornerRadius: CGFloat = 10

    let state: CameraPiPQuickPillState
    let onSelectShape: (CameraShape) -> Void
    let onToggleMirror: () -> Void
    let onTogglePresentation: () -> Void
    let onOpenMoreMenu: () -> Void

    static func preferredSize(canEnterPresentationMode: Bool) -> CGSize {
        let shapeCount = CGFloat(CameraShape.allCases.count)
        let shapesWidth = shapeCount * buttonSize + max(0, shapeCount - 1) * buttonSpacing
        let togglesWidth = canEnterPresentationMode
            ? (buttonSize * 2 + buttonSpacing)
            : buttonSize
        let width = horizontalPadding * 2
            + shapesWidth
            + dividerTotalWidth
            + togglesWidth
            + dividerTotalWidth
            + buttonSize
        return CGSize(width: width, height: pillHeight)
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: Self.buttonSpacing) {
                ForEach(CameraShape.allCases, id: \.self) { shape in
                    QuickPillIconButton(
                        symbol: shape.quickPillSymbolName,
                        title: shape.quickPillTitle,
                        isActive: state.selectedShape == shape,
                        action: { onSelectShape(shape) }
                    )
                }
            }

            pillDivider

            HStack(spacing: Self.buttonSpacing) {
                QuickPillIconButton(
                    symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    title: String(localized: "Mirror"),
                    isActive: state.isMirrored,
                    action: onToggleMirror
                )

                if state.canEnterPresentationMode {
                    QuickPillIconButton(
                        symbol: "arrow.up.left.and.arrow.down.right",
                        title: String(localized: "Enter Full Screen"),
                        isActive: state.isPresentationMode,
                        action: onTogglePresentation
                    )
                }
            }

            pillDivider

            QuickPillIconButton(
                symbol: "ellipsis",
                title: String(localized: "More"),
                isActive: false,
                action: onOpenMoreMenu
            )
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .capsoDarkHUDGlass(cornerRadius: Self.cornerRadius, shadowRadius: 0, shadowY: 0)
        .tint(CapsoPalette.darkAccent)
    }

    private var pillDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 16)
            .padding(.horizontal, 3)
    }
}

private struct QuickPillIconButton: View {
    let symbol: String
    let title: String
    let isActive: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? Color.white : Color.white.opacity(isHovered ? 0.96 : 0.82))
                .frame(width: CameraPiPQuickPillView.buttonSize, height: CameraPiPQuickPillView.buttonSize)
                .background(
                    shape.fill(
                        isActive
                            ? CapsoPalette.darkAccent.opacity(0.45)
                            : (isHovered ? CapsoPalette.darkHUDControlHover : Color.clear)
                    )
                )
                .overlay(
                    shape.stroke(
                        isActive ? CapsoPalette.darkAccent.opacity(0.75) : Color.clear,
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private extension CameraShape {
    var quickPillSymbolName: String {
        switch self {
        case .circle: return "circle"
        case .square: return "square"
        case .landscape: return "rectangle"
        case .portrait: return "rectangle.portrait"
        }
    }

    var quickPillTitle: String {
        switch self {
        case .circle: return String(localized: "Circle")
        case .square: return String(localized: "Square")
        case .landscape: return String(localized: "Landscape (16:9)")
        case .portrait: return String(localized: "Portrait (9:16)")
        }
    }
}
