// App/Sources/Capture/ScrollCaptureHUD.swift
import AppKit
import SwiftUI

enum ScrollCaptureOutput {
    case done, copy, savePNG
}

/// Persistent overlay shown during scrolling capture.
@MainActor
final class ScrollCaptureOverlay {
    private var borderWindow: NSPanel?
    private var controlsWindow: NSPanel?
    private let viewModel = ScrollCaptureViewModel()
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var keyEventTap: CFMachPort?
    private var keyEventTapRunLoopSource: CFRunLoopSource?

    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var output: ScrollCaptureOutput? { viewModel.output }

    func show(selectionRect: CGRect, screen: NSScreen) {
        let rect = selectionRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let layout = LongCaptureLayout(selection: rect, visibleFrame: screen.visibleFrame, mode: .scrolling)
        viewModel.previewVisible = layout.previewOutside
        showBorder(screenRect: rect, preview: layout.preview)
        showControls(frame: layout.controls)
        installKeyHandlers()
    }

    func setCapturing(_ capturing: Bool) {
        viewModel.isCapturing = capturing
    }

    func finish(_ output: ScrollCaptureOutput) {
        guard viewModel.isCapturing, viewModel.output == nil, let onStop else { return }
        viewModel.output = output
        onStop()
    }

    func updatePreview(image: CGImage, height: Int, frameCount: Int) {
        viewModel.previewImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        viewModel.currentHeight = height
        viewModel.frameCount = frameCount
    }

    func close() {
        onStart = nil
        onCancel = nil
        onStop = nil
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let source = keyEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyEventTapRunLoopSource = nil
        }
        if let tap = keyEventTap {
            keyEventTap = nil
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlsWindow?.orderOut(nil)
        controlsWindow = nil
    }

    /// CGWindowIDs of all overlay panels, for excluding from capture.
    var windowIDs: [CGWindowID] {
        var ids: [CGWindowID] = []
        if let w = borderWindow { ids.append(CGWindowID(w.windowNumber)) }
        if let w = controlsWindow { ids.append(CGWindowID(w.windowNumber)) }
        return ids
    }

    func handlesKeys(in window: NSWindow?) -> Bool {
        CaptureKeyboard.accepts(window, for: controlsWindow, borderWindow)
    }

    private func installKeyHandlers() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handlesKeys(in: event.window ?? NSApp.keyWindow) else { return event }

            switch event.keyCode {
            case 53: // ESC
                self.onCancel?()
                return nil // consume the event
            case 36, 76: // Return, keypad Enter
                self.startCapture()
                return nil
            default:
                return event
            }
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return } // ESC
            Task { @MainActor in
                guard let self, self.handlesKeys(in: NSApp.keyWindow) else { return }
                self.onCancel?()
            }
        }

        installKeyEventTap()
    }

    private func installKeyEventTap() {
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let overlay = Unmanaged<ScrollCaptureOverlay>.fromOpaque(refcon).takeUnretainedValue()
                guard CaptureKeyboard.isKeyDown(type, resume: {
                    if let tap = overlay.keyEventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                }) else {
                    return Unmanaged.passUnretained(event)
                }

                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                guard keyCode == 53 || keyCode == 36 || keyCode == 76 else {
                    return Unmanaged.passUnretained(event)
                }

                // The tap runs on the main run loop and must decide before consuming the key.
                guard MainActor.assumeIsolated({ overlay.handlesKeys(in: NSApp.keyWindow) }) else {
                    return Unmanaged.passUnretained(event)
                }
                Task { @MainActor in
                    if keyCode == 53 {
                        overlay.onCancel?()
                    } else {
                        overlay.startCapture()
                    }
                }
                return nil
            },
            userInfo: refcon
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyEventTap = tap
        keyEventTapRunLoopSource = source
    }

    private func startCapture() {
        guard !viewModel.isCapturing else { return }
        onStart?()
    }

    // MARK: - Border and preview

    private func showBorder(screenRect: NSRect, preview: CGRect) {
        let borderRect = screenRect.insetBy(dx: -3, dy: -3)
        let frame = borderRect.union(preview)
        let panel = makePanel(frame: frame)
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        container.addSubview(ScrollCaptureBorderView(frame: borderRect.offsetBy(dx: -frame.minX, dy: -frame.minY)))
        // ScreenCaptureKit caches the excluded windows when capture starts.
        // Keep the preview in the border panel even when it starts collapsed.
        let host = NSHostingView(rootView: ScrollCapturePreviewView(viewModel: viewModel))
        host.sizingOptions = []
        host.frame = preview.offsetBy(dx: -frame.minX, dy: -frame.minY)
        container.addSubview(host)
        panel.contentView = container
        self.borderWindow = panel
        panel.orderFrontRegardless()
    }

    // MARK: - Controls

    private func showControls(frame: CGRect) {
        let panel = makePanel(frame: frame)
        panel.hasShadow = true

        let hostingView = NSHostingView(rootView: ScrollCaptureControlsView(
            viewModel: viewModel,
            onStart: { [weak self] in self?.startCapture() },
            onCancel: { [weak self] in self?.onCancel?() },
            onFinish: { [weak self] in self?.finish($0) }
        ))
        panel.installSubtitleContent(hostingView)

        self.controlsWindow = panel
        panel.orderFrontRegardless()
    }

    private func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }
}

// MARK: - Border View

final class ScrollCaptureBorderView: NSView {
    private var dashPhase: CGFloat = 0
    private nonisolated(unsafe) var animTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.dashPhase += 2
                self?.needsDisplay = true
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit { animTimer?.invalidate() }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 3, dy: 3)
        ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(2.5)
        ctx.setLineDash(phase: dashPhase, lengths: [6, 4])
        ctx.stroke(rect)
    }
}

// MARK: - ViewModel

@MainActor
@Observable
final class ScrollCaptureViewModel {
    var previewImage: NSImage?
    var currentHeight: Int = 0
    var frameCount: Int = 0
    var isCapturing: Bool = false
    var output: ScrollCaptureOutput?
    var previewVisible = false

    var statusText: String {
        if !isCapturing {
            return String(localized: "Click Start, then scroll")
        }
        if frameCount == 0 {
            return String(localized: "Scroll slowly to capture")
        }
        return String(localized: "\(currentHeight) px · Frame \(frameCount)")
    }
}

// MARK: - Controls View

struct ScrollCaptureControlsView: View {
    let viewModel: ScrollCaptureViewModel
    let onStart: () -> Void
    let onCancel: () -> Void
    let onFinish: (ScrollCaptureOutput) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: LongCaptureLayout.barHeight)
        .longCaptureHUD()
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: 8) {
            LongCaptureButton("Cancel", "xmark", compact: true, perform: onCancel)
            LongCaptureButton("Preview", "photo.stack", compact: true,
                              color: viewModel.previewVisible ? SubtitlePalette.darkAccent : nil) {
                viewModel.previewVisible.toggle()
            }
            .accessibilityValue(Text(viewModel.previewVisible ? "On" : "Off"))
            let status = viewModel.statusText
            ViewThatFits(in: .horizontal) {
                Text(verbatim: status)
                if compact, viewModel.frameCount > 0 {
                    Text(verbatim: "\(viewModel.currentHeight.formatted()) px")
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .fixedSize(horizontal: !compact, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(verbatim: status))
            .help(status)
            if viewModel.isCapturing {
                Group {
                    LongCaptureButton("Copy", "doc.on.doc", compact: compact) { onFinish(.copy) }
                    LongCaptureButton("Save PNG…", "square.and.arrow.down", compact: compact) { onFinish(.savePNG) }
                    LongCaptureButton("Done", "checkmark", compact: compact, color: SubtitlePalette.darkAccent) { onFinish(.done) }
                }
                .disabled(viewModel.output != nil)
            } else {
                LongCaptureButton("Start Capture", "play.fill", compact: compact, color: SubtitlePalette.startCaptureGreen, perform: onStart)
            }
        }
    }
}

// MARK: - Preview View

struct ScrollCapturePreviewView: View {
    let viewModel: ScrollCaptureViewModel

    var body: some View {
        if viewModel.previewVisible {
            Group {
                if let image = viewModel.previewImage {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Label("Preview", systemImage: "photo.stack")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .longCaptureHUD()
        }
    }
}
