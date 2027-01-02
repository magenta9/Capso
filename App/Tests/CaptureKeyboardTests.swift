import AppKit
import XCTest
@testable import Capso

@MainActor
final class CaptureKeyboardTests: XCTestCase {
    func testDisabledTapsResumeWithoutTreatingTheNotificationAsAKey() {
        var resumes = 0
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            XCTAssertFalse(CaptureKeyboard.isKeyDown(type, resume: { resumes += 1 }))
        }
        XCTAssertEqual(resumes, 2)
        XCTAssertTrue(CaptureKeyboard.isKeyDown(.keyDown, resume: { XCTFail() }))
        XCTAssertFalse(CaptureKeyboard.isKeyDown(.keyUp, resume: { XCTFail() }))
    }

    func testScrollCaptureStartsOnceAndIgnoresKeysInOtherWindows() throws {
        let overlay = ScrollCaptureOverlay()
        defer { overlay.close() }
        var starts = 0
        var cancels = 0
        overlay.onStart = {
            starts += 1
            overlay.setCapturing(true)
        }
        overlay.onCancel = { cancels += 1 }
        overlay.show(selectionRect: CGRect(x: 90, y: 100, width: 400, height: 300),
                     screen: try XCTUnwrap(NSScreen.main))
        let own = Int(try XCTUnwrap(overlay.windowIDs.last))
        let other = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 50, height: 50),
                            styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        other.orderFrontRegardless()
        defer { other.orderOut(nil) }
        func send(_ code: UInt16, to number: Int, repeatKey: Bool = false) throws {
            let text = code == 53 ? "\u{1b}" : "\r"
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: number,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code
            ))
            XCTAssertEqual(event.window?.windowNumber, number)
            NSApp.sendEvent(event)
        }
        XCTAssertTrue(overlay.handlesKeys(in: nil))
        XCTAssertFalse(overlay.handlesKeys(in: other))
        try send(36, to: other.windowNumber)
        try send(53, to: other.windowNumber)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(cancels, 0)
        try send(36, to: own)
        try send(36, to: own, repeatKey: true)
        try send(76, to: own)
        XCTAssertEqual(starts, 1)
        try send(53, to: own)
        XCTAssertEqual(cancels, 1)
    }
}
