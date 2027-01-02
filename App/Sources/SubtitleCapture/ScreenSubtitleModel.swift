import Observation
import SubtitleKit

@MainActor
@Observable
final class ScreenSubtitleModel {
    enum Phase: Equatable {
        case ready
        case capturing
        case adjusting(SubtitleBand)
    }

    let controller: SubtitleCaptureController
    private(set) var phase: Phase = .ready
    var previewVisible: Bool
    @ObservationIgnored var onChange: (() -> Void)?

    init(controller: SubtitleCaptureController, previewVisible: Bool) {
        self.controller = controller
        self.previewVisible = previewVisible
    }

    var editingBand: Bool { phase != .capturing }
    var isBusy: Bool { controller.activity != .idle && controller.activity != .scanning }
    var canExport: Bool { !isBusy && !controller.isConfirmingDiscard && !isAdjusting }
    var isAdjusting: Bool {
        if case .adjusting = phase { return true }
        return false
    }
    var usesAppendShortcut: Bool {
        phase == .capturing && controller.mode == .manual && !controller.isConfirmingDiscard
            && (controller.activity == .idle || controller.activity == .reading)
    }

    func start() {
        guard phase == .ready, !isBusy else { return }
        phase = .capturing
        onChange?()
        if controller.mode == .automatic { controller.capture() }
    }

    func setMode(_ mode: SubtitleCaptureController.Mode) {
        guard canExport, mode != controller.mode else { return }
        controller.mode = mode
        onChange?()
        if phase == .capturing, mode == .automatic { controller.capture() }
    }

    func adjustBand() {
        guard phase == .capturing, controller.activity == .idle, !controller.isConfirmingDiscard else { return }
        phase = .adjusting(controller.session.band)
        onChange?()
    }

    func resetBand() {
        guard editingBand, !isBusy else { return }
        controller.session.band = SubtitleBand(frameHeight: controller.session.stack.firstFrame.height)
    }

    func applyBand() {
        guard isAdjusting else { return }
        phase = .capturing
        onChange?()
    }

    func cancel() {
        if case let .adjusting(previous) = phase {
            controller.session.band = previous
            phase = .capturing
        } else {
            controller.requestCancel()
        }
        onChange?()
    }

    func togglePreview() {
        previewVisible.toggle()
        onChange?()
    }

    func finish(_ output: SubtitleCaptureController.Output) {
        guard canExport else { return }
        controller.stopCapture()
        controller.finish(output)
    }

    func savePNG() {
        guard canExport else { return }
        controller.stopCapture()
        controller.savePNG()
    }
}
