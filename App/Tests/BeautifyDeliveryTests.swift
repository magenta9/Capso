import AnnotationKit
import AppKit
import CaptureKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class BeautifyDeliveryTests: XCTestCase {
    private let suite = "BeautifyDelivery.\(UUID())"
    private lazy var settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
    private lazy var board = NSPasteboard.withUniqueName()
    private lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    private lazy var capture = CaptureCoordinator(settings: settings, capturePasteboard: board)
    private let presenter = ToastPresenter()
    private var alerts: [String] = []

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        settings.setExportLocation(directory)
        settings.screenshotShowPreview = false
        settings.autoBeautifyScreenshots = true
        settings.screenshotAutoSave = true
        settings.screenshotMonthlyFolders = false
        settings.screenshotOutputFormat = .png
        settings.screenshotClipboardFormat = .png
        settings.screenshotClipboardContent = .image
        settings.playShutterSound = false
        var style = BeautifySettings()
        style.padding = .greatestFiniteMagnitude
        style.saveStyle(settings: settings)
        presenter.announceAccessibility = { [weak self] in self?.alerts.append($0) }
        capture.toastPresenter = presenter
    }

    override func tearDown() async throws {
        presenter.dismissCurrent()
        board.releaseGlobally()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func makeResult() throws -> CaptureResult {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 72, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let rect = CGRect(x: 0, y: 0, width: 72, height: 48)
        ctx.setFillColor(CGColor(gray: 0.3, alpha: 1))
        ctx.fill(rect)
        return CaptureResult(image: try XCTUnwrap(ctx.makeImage()), mode: .area, captureRect: rect)
    }

    func testAutomaticBeautifyFailureWarnsAndKeepsMasksForClipboardFileAndHistory() async throws {
        let result = try makeResult()
        let mask = PixelateObject(rect: CGRect(x: 26, y: 14, width: 20, height: 20), mode: .solid)
        mask.style.color = .black
        let masked = try XCTUnwrap(AnnotationRenderer.render(sourceImage: result.image, objects: [mask]))
        func checkMask(_ rep: NSBitmapImageRep?) throws {
            let rep = try XCTUnwrap(rep)
            XCTAssertEqual(rep.pixelsWide, 72)
            XCTAssertEqual(rep.pixelsHigh, 48)
            let center = try XCTUnwrap(rep.colorAt(x: 36, y: 24)?.usingColorSpace(.deviceRGB))
            XCTAssertEqual(center.alphaComponent, 1)
            XCTAssertLessThan(center.redComponent + center.greenComponent + center.blueComponent, 0.02)
            XCTAssertGreaterThan(try XCTUnwrap(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB)).redComponent, 0.1)
        }
        for action in [CaptureCoordinator.PostCaptureAction.clipboard, .save, .default] {
            alerts.removeAll()
            board.clearContents()
            let id = UUID()
            await capture.deliverCaptureResultAsync(
                result, action: action, captureID: id, imagePreparation: { _ in masked }
            ).value
            XCTAssertEqual(alerts, [String(localized: "Could not apply Beautify. Using the screenshot without it.")])
            XCTAssertEqual(presenter.activeToast?.resolvedIconColor, .recoveryWarning)
            let entry = try XCTUnwrap(capture.screenshotHistory[id])
            try checkMask(NSBitmapImageRep(cgImage: entry.result.image))
            if action != .save {
                let data = try XCTUnwrap(board.data(forType: .png))
                try checkMask(NSBitmapImageRep(data: data))
            }
            if action != .clipboard {
                let url = try XCTUnwrap(entry.preferredFileURL)
                try checkMask(NSBitmapImageRep(cgImage: XCTUnwrap(ImageFileReader.image(at: url))))
            }
        }
    }

    func testCancelledBeautifyDoesNotWarnOrDeliver() async throws {
        for inFlight in [false, true] {
            let started = inFlight ? expectation(description: "Preparation started") : nil
            let resume = DispatchSemaphore(value: 0)
            let id = UUID()
            let task = capture.deliverCaptureResultAsync(
                try makeResult(), action: .clipboard, captureID: id,
                imagePreparation: { image in
                    XCTAssertTrue(inFlight)
                    started?.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                    XCTAssertTrue(Task.isCancelled)
                    return image
                }
            )
            if let started { await fulfillment(of: [started], timeout: 5) }
            task.cancel()
            resume.signal()
            await task.value
            XCTAssertNil(capture.screenshotHistory[id])
            XCTAssertNil(board.data(forType: .png))
            XCTAssertTrue(alerts.isEmpty)
        }
    }

    func testSuccessfulAutomaticBeautifyPublishesTheChosenFrameWithoutWarning() async throws {
        var style = BeautifySettings()
        style.shadowEnabled = false
        style.padding = 4
        style.saveStyle(settings: settings)
        let id = UUID()
        await capture.deliverCaptureResultAsync(try makeResult(), action: .clipboard, captureID: id).value
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(capture.screenshotHistory[id]?.result.image.width, 80)
        XCTAssertEqual(NSBitmapImageRep(data: try XCTUnwrap(board.data(forType: .png)))?.pixelsWide, 80)
    }
}
