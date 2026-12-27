import AppKit
import CaptureKit
import Observation
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class SubtitlePNGSavePanelTests: XCTestCase {
    private enum Change { case none, activityObserver, panelCallback }

    func testPanelCallbackCannotAuthorizeAnExternalFile() async throws {
        try await exerciseSave(change: .panelCallback)
    }

    func testRestoringActivityCannotAuthorizeAnExternalFile() async throws {
        try await exerciseSave(change: .activityObserver)
    }

    func testUnchangedChoiceSavesOnTheFirstAttempt() async throws {
        try await exerciseSave(change: .none)
    }

    private func exerciseSave(change: Change) async throws {
        for existing in [true, false] {
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
            defer { try? FileManager.default.removeItem(at: target) }
            if existing { try Data([1]).write(to: target) }
            let frame = try XCTUnwrap(CGContext(
                data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage())
            let session = try await SubtitleSession(source: .init(duration: nil, frameInterval: 0) { _ in frame })
            try await session.append()
            let revision = session.stack.revisionID
            let editor = SubtitleCaptureController(session: session)
            var confirmations = 0
            editor.savePanelPresentation = .init(schedule: { $0() }, chooseURL: { _ in
                confirmations += 1
                return target
            })
            var outputs: [SubtitleCaptureController.Output] = []
            editor.onOutput = { export, action in
                XCTAssertEqual(export.savedFile?.currentURL, target)
                outputs.append(action)
            }

            let replacement = Data([2])
            let installFile: @Sendable () -> Void = {
                do {
                    try replacement.write(to: target, options: .atomic)
                } catch {
                    XCTFail(error.localizedDescription)
                }
            }
            editor.savePNG { [weak editor] in
                if confirmations == 0, change == .activityObserver {
                    withObservationTracking { _ = editor?.activity } onChange: { installFile() }
                } else if confirmations == 1, change == .panelCallback {
                    installFile()
                }
            }
            await editor.operation?.value

            if change != .none {
                XCTAssertEqual(try Data(contentsOf: target), replacement, "existing = \(existing)")
                XCTAssertTrue(outputs.isEmpty)
                XCTAssertEqual(editor.message, CocoaError(.fileWriteFileExists).localizedDescription)
                XCTAssertEqual(editor.activity, .idle)
                XCTAssertEqual(session.stack.revisionID, revision)
                editor.savePNG()
                await editor.operation?.value
            }

            XCTAssertEqual(confirmations, change == .none ? 1 : 2)
            XCTAssertEqual(outputs, [.png(target)])
            XCTAssertEqual(ImageFileReader.image(at: target)?.height, session.stack.height)
            XCTAssertNil(editor.message)
            XCTAssertEqual(editor.activity, .closed)
        }
    }
}
