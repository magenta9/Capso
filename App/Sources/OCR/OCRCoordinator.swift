import AppKit
import Observation
import OCRKit
import SharedKit

@MainActor
@Observable
final class OCRCoordinator {
    private let settings: AppSettings
    private let ocrPrewarmer: OCRPrewarmer
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var onboardingWindow: OCROnboardingWindow?
    private(set) var ocrOverlayWindow: OCROverlayWindow?
    private(set) var window: OCRWindow?
    private var toastWindow: ToastWindow?
    @ObservationIgnored weak var captureCoordinator: CaptureCoordinator?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var onTranslateText: ((String, NSScreen?) -> Void)?
    @ObservationIgnored var recognize: @MainActor (CGImage, Bool) async throws -> [TextRegion] = OCRContent.recognize
    @ObservationIgnored var writeClipboard: (String) -> Bool = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    init(settings: AppSettings, ocrPrewarmer: OCRPrewarmer) {
        self.settings = settings
        self.ocrPrewarmer = ocrPrewarmer
    }

    func startAreaOCR(mode: OCRResultMode? = nil) {
        let mode = mode ?? settings.ocrResultMode
        start(mode: mode) { [weak self] in
            // Let the originating menu or shortcut settle before taking focus.
            self?.task = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.showOverlayForOCR(mode: mode)
            }
        }
    }

    func startOCR(image: CGImage, anchorScreen: NSScreen? = nil) {
        let mode = settings.ocrResultMode
        start(mode: mode) { [weak self] in
            self?.present(image, mode: mode, screen: anchorScreen)
        }
    }

    private func start(mode: OCRResultMode, action: @escaping () -> Void) {
        task?.cancel()
        dismissOverlay()
        onboardingWindow?.close()
        window?.close()
        ocrOverlayWindow?.close()
        guard !settings.ocrOnboardingShown else {
            action()
            return
        }
        ocrPrewarmer.prewarmForInteraction()
        let panel = OCROnboardingWindow(mode: mode) { [weak self] in
            self?.settings.ocrOnboardingShown = true
            self?.onboardingWindow?.close()
            action()
        }
        onboardingWindow = panel
        panel.onClose = { [weak self] in self?.onboardingWindow = nil }
        panel.show()
    }

    private func showOverlayForOCR(mode: OCRResultMode) {
        ocrPrewarmer.prewarmForInteraction()
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true
            )
            overlay.onAreaSelected = { [weak self, weak overlay] rect, screen in
                guard let self, self.overlayWindows.contains(where: { $0 === overlay }) else { return }
                self.dismissOverlay()
                self.capture(rect, on: screen, mode: mode)
            }
            overlay.onCancelled = { [weak self] in self?.dismissOverlay() }
            overlayWindows.append(overlay)
            overlay.activate(mode: .area)
        }
    }

    private func dismissOverlay() {
        overlayWindows.forEach { $0.deactivate() }
        overlayWindows.removeAll()
    }

    private func capture(_ rect: CGRect, on screen: NSScreen, mode: OCRResultMode) {
        let area = CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
        task = Task { [weak self] in
            do {
                guard let capture = self?.captureCoordinator else { return }
                let image = try await capture.captureTextArea(area, displayID: screen.displayID)
                guard !Task.isCancelled else { return }
                self?.present(image, mode: mode, screen: screen)
            } catch {
                guard !Task.isCancelled else { return }
                self?.showToast(error.localizedDescription, error: true, screen: screen)
            }
        }
    }

    private func present(_ image: CGImage, mode: OCRResultMode, screen: NSScreen?) {
        let separator = settings.ocrKeepLineBreaks ? "\n" : " "
        let detectLinks = settings.ocrDetectLinks && mode != .copy
        if mode == .review {
            let panel = OCRWindow(image: image, anchorScreen: screen)
            window = panel
            panel.session.onOpen = { [weak self, weak panel] url in
                guard let panel, self?.window === panel else { return }
                NSWorkspace.shared.open(url)
            }
            panel.session.onRetry = { [weak self, weak panel] in
                guard let self, let panel, self.window === panel else { return }
                self.read(image, mode: .review, screen: panel.screen, separator: separator, detectLinks: detectLinks)
            }
            panel.session.onCopy = { [weak self, weak panel] text in
                guard let self, let panel, self.window === panel else { return }
                self.copy(text, screen: panel.screen)
            }
            if let onTranslateText {
                panel.session.onTranslate = { [weak self, weak panel] text in
                    guard let panel, self?.window === panel else { return }
                    onTranslateText(text, panel.screen)
                }
            }
            panel.onClose = { [weak self] in
                self?.task?.cancel()
                self?.window = nil
            }
            panel.show()
        }
        read(image, mode: mode, screen: screen, separator: separator, detectLinks: detectLinks)
    }

    private func read(_ image: CGImage, mode: OCRResultMode, screen: NSScreen?, separator: String, detectLinks: Bool) {
        task = Task { [weak self, recognize] in
            do {
                let regions = try await recognize(image, detectLinks)
                let links = mode == .review && detectLinks ? await OCRContent.links(in: regions) : []
                guard let self, !Task.isCancelled else { return }
                if mode == .review {
                    window?.session.display(regions, separator: separator, links: links)
                } else if regions.isEmpty {
                    showToast(String(localized: "No text detected"), error: true, screen: screen)
                } else if mode == .visual {
                    let panel = OCROverlayWindow(image: image, regions: regions, anchorScreen: screen)
                    ocrOverlayWindow = panel
                    panel.onClose = { [weak self] in self?.ocrOverlayWindow = nil }
                    panel.show()
                } else {
                    copy(OCRContent.joinedText(regions, separator: separator), qrOnly: regions.allSatisfy(\.isQRCode),
                         screen: screen)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                if mode == .review {
                    window?.session.state = .failed(error.localizedDescription)
                } else {
                    showToast(error.localizedDescription, error: true, screen: screen)
                }
            }
        }
    }

    private func copy(_ text: String, qrOnly: Bool = false, screen: NSScreen?) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast(String(localized: "No text detected"), error: true, screen: screen)
            return
        }
        guard writeClipboard(text) else {
            showToast(String(localized: "Copy failed"), error: true, screen: screen)
            return
        }
        window?.close()
        let message = qrOnly ? String(localized: "Copied QR code") : String(localized: "Copied \(text.count) characters")
        showToast(message, screen: screen)
    }

    private func showToast(_ message: String, error: Bool = false, screen: NSScreen?) {
        toastWindow?.orderOut(nil)
        toastWindow = ToastWindow(message: message, icon: error ? "exclamationmark.circle.fill" : "checkmark.circle.fill",
                                  iconColor: error ? .systemOrange : .systemGreen, screen: screen)
        toastWindow?.show()
    }
}
