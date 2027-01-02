import AnnotationKit
import AppKit
import Observation
import OCRKit

/// Scans an image for sensitive data and covers each find with a regular redaction
/// object that can be adjusted, deleted, or undone. One instance per editing surface.
@MainActor
@Observable
final class AutoRedactor {
    enum Outcome: Equatable {
        case redacted(Int)
        case alreadyRedacted
        case nothingFound
        case incomplete
        case failed
    }

    typealias Detector = @Sendable (CGImage) async throws -> SensitiveDataDetector.Scan

    private(set) var isRunning = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var toastWindow: ToastWindow?
    /// Injectable so tests don't depend on text recognition.
    @ObservationIgnored var detect: Detector = AutoRedactor.detectSensitiveRegions
    @ObservationIgnored var present: (Outcome) -> Void = { _ in }

    /// - Parameters:
    ///   - screen: Where to show the result.
    ///   - toastLevel: Must be above the windows being edited.
    init(toastLevel: NSWindow.Level = .floating, screen: @escaping () -> NSScreen?) {
        present = { [weak self] in self?.showToast(for: $0, level: toastLevel, screen: screen()) }
    }

    /// - Parameters:
    ///   - image: The image being edited, read again when the scan ends: if it was replaced
    ///     meanwhile, the boxes no longer line up and the new image is scanned instead.
    ///   - onAdded: Called after objects were added to `document`.
    func run(
        image: @escaping () -> CGImage,
        document: AnnotationDocument,
        mode: RedactionMode,
        style: AnnotationKit.StrokeStyle,
        onAdded: @escaping () -> Void
    ) {
        guard !isRunning else { return }
        isRunning = true
        task = Task { [weak self, detect] in
            var scanned = image()
            var result: Result<SensitiveDataDetector.Scan, Error>
            while true {
                do {
                    result = .success(try await detect(scanned))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled else { return }
                let current = image()
                if current === scanned { break }
                scanned = current
            }
            guard let self else { return }
            self.isRunning = false
            let outcome = Self.apply(result, to: document, mode: mode, style: style, onAdded: onAdded)
            self.present(outcome)
        }
    }

    /// Discards a running scan and its result, and takes down the result message.
    func cancel() {
        task?.cancel()
        task = nil
        isRunning = false
        toastWindow?.close()
        toastWindow = nil
    }

    private static func apply(
        _ result: Result<SensitiveDataDetector.Scan, Error>,
        to document: AnnotationDocument,
        mode: RedactionMode,
        style: AnnotationKit.StrokeStyle,
        onAdded: () -> Void
    ) -> Outcome {
        guard case .success(let scan) = result else { return .failed }
        guard !scan.regions.isEmpty else { return scan.isComplete ? .nothingFound : .incomplete }
        let count = document.addRedactions(in: scan.regions.map(\.boundingBox), mode: mode, style: style)
        if count > 0 { onAdded() }
        guard scan.isComplete else { return .incomplete }
        return count == 0 ? .alreadyRedacted : .redacted(count)
    }

    private static func detectSensitiveRegions(in image: CGImage) async throws -> SensitiveDataDetector.Scan {
        try await OCRPrewarmer.shared.waitForHelper()
        do {
            return try await SensitiveDataDetector.scan(in: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let lines = try await OCRProcessFallback.recognize(image: image, detectURLs: false)
            let regions = SensitiveDataDetector.detectRegions(
                from: lines, imageSize: CGSize(width: image.width, height: image.height)
            )
            return .init(regions: regions, isComplete: false)
        }
    }

    private func showToast(for outcome: Outcome, level: NSWindow.Level, screen: NSScreen?) {
        toastWindow?.close()
        let toast: ToastWindow
        switch outcome {
        case .redacted(let count):
            toast = ToastWindow(message: String(localized: "Redacted \(count) sensitive items"), screen: screen)
        case .alreadyRedacted:
            toast = ToastWindow(message: String(localized: "Sensitive data is already redacted"), screen: screen)
        case .nothingFound:
            toast = ToastWindow(
                message: String(localized: "No sensitive data found"),
                icon: "info.circle.fill", iconColor: .systemYellow, screen: screen
            )
        case .incomplete:
            toast = ToastWindow(
                message: String(localized: "Scan incomplete. Check the image before sharing."),
                icon: "exclamationmark.triangle.fill", iconColor: .systemYellow, screen: screen
            )
        case .failed:
            toast = ToastWindow(
                message: String(localized: "Couldn't scan for sensitive data"),
                icon: "xmark.circle.fill", iconColor: .systemRed, screen: screen
            )
        }
        toast.isReleasedWhenClosed = false
        toast.level = level
        // The toolbar may be right underneath.
        toast.ignoresMouseEvents = true
        toastWindow = toast
        toast.show()
    }
}
