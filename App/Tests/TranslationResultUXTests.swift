import Foundation
import OCRKit
import SharedKit
import SwiftUI
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class TranslationResultUXTests: XCTestCase {
    func testCancelledProviderRequestDoesNotProduceVisibleFailure() {
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: CancellationError()))
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: URLError(.cancelled)))
    }

    func testNonCancellationErrorProducesVisibleFailure() {
        let error = URLError(.notConnectedToInternet)

        XCTAssertEqual(
            TranslationResultView.visibleFailureMessage(for: error),
            error.localizedDescription
        )
    }

    func testShortTranslationUsesCompactCardHeight() {
        XCTAssertLessThan(TranslationResultWindow.preferredHeight(for: "Hello"), 400)
    }

    func testSelectionStaysOnTriggerDisplayWhenDisplaysAreRearranged() throws {
        let primary = NSRect(x: 0, y: 0, width: 1500, height: 1000)
        let secondary = NSRect(x: -1300, y: 150, width: 1300, height: 900)
        let pointer = NSPoint(x: -900, y: 750)
        let source = try XCTUnwrap(SelectedTextAnchor(point: pointer, displays: [(1, primary), (2, secondary)]))
        XCTAssertEqual(source.displayID, 2)
        XCTAssertEqual(source.rect(in: secondary)?.origin, pointer)

        let moved = NSRect(x: 1500, y: -100, width: 1300, height: 900)
        let anchor = try XCTUnwrap(source.rect(in: moved))
        XCTAssertEqual(anchor.origin, NSPoint(x: 1900, y: 500))
        let card = TranslationResultWindow.positionedFrame(
            size: NSSize(width: 400, height: 220), anchor: anchor, visibleFrame: moved, position: .belowSelection
        )
        XCTAssertTrue(moved.contains(card))
        XCTAssertEqual(card.maxY, anchor.minY - 12)
    }

    func testMissingSelectionDisplayDropsStaleCoordinates() throws {
        let screen = NSRect(x: 0, y: 0, width: 1400, height: 900)
        let source = try XCTUnwrap(SelectedTextAnchor(point: NSPoint(x: 40, y: 500), displays: [(2, screen)]))
        let anchor = source.rect(in: nil)
        XCTAssertNil(anchor)
        let card = TranslationResultWindow.positionedFrame(
            size: NSSize(width: 400, height: 220), anchor: anchor, visibleFrame: screen, position: .belowSelection
        )
        XCTAssertEqual(card.midX, screen.midX)
        XCTAssertEqual(card.midY, screen.midY)
    }

    func testLongTranslationCapsAtScrollableCardHeight() {
        let longText = String(repeating: "A sentence that needs translation. ", count: 100)

        XCTAssertEqual(TranslationResultWindow.preferredHeight(for: longText), 520)
    }

    func testLongTranslationFitsShortAndNarrowDisplaysInEveryPosition() {
        let height = TranslationResultWindow.preferredHeight(for: String(repeating: "A long sample text\n", count: 100))
        let size = NSSize(width: 420, height: height)
        for visible in [
            NSRect(x: -1100, y: -80, width: 1100, height: 440),
            NSRect(x: 1536, y: -518, width: 360, height: 504),
            NSRect(x: -1480, y: 80, width: 1280, height: 768)
        ] {
            let available = visible.insetBy(dx: 12, dy: 12)
            for position in TranslationCardPosition.allCases {
                let frame = TranslationResultWindow.positionedFrame(
                    size: size, anchor: NSRect(x: visible.midX, y: visible.midY, width: 10, height: 20),
                    visibleFrame: visible, position: position
                )
                XCTAssertTrue(available.contains(frame), "\(position) put \(frame) outside \(available)")
                XCTAssertEqual(frame.width, min(size.width, available.width))
                XCTAssertEqual(frame.height, min(size.height, available.height))
            }
        }
    }

    func testTranslationUsesSpaceBelowOrAboveSelectionWithinTheSourceScreen() {
        let visible = NSRect(x: -1440, y: -120, width: 1440, height: 840)
        let size = NSSize(width: 420, height: 240)
        for y: CGFloat in [visible.minY + 10, visible.maxY - 60] {
            let anchor = NSRect(x: visible.maxX - 50, y: y, width: 24, height: 20)
            let frame = TranslationResultWindow.positionedFrame(
                size: size, anchor: anchor, visibleFrame: visible, position: .belowSelection
            )
            XCTAssertEqual(frame.maxX, visible.maxX - 12)
            if y > visible.midY {
                XCTAssertEqual(frame.maxY, anchor.minY - 12)
            } else {
                XCTAssertEqual(frame.minY, anchor.maxY + 12)
            }
        }
    }

    func testTranslationContentAcceptsTheSmallerWindowSize() throws {
        let window = makeWindow(autoDismissDelay: 1)
        defer { window.close() }
        // Empty input reaches the local no-text state without a provider request.
        window.showTranslation(
            regions: [], target: "es", provider: .custom,
            providerConfig: TranslationProviderConfiguration(apiKey: "", endpoint: "", model: "")
        )
        let host = try XCTUnwrap(window.contentView as? NSHostingView<TranslationResultView>)
        let available = NSSize(width: 336, height: 416)
        let controller = NSHostingController(rootView: host.rootView)
        XCTAssertEqual(controller.sizeThatFits(in: available), available)
        window.setContentSize(available)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, available)
    }

    func testRecognizingFeedbackAppearsBeforeTranslationResult() {
        let window = makeWindow(autoDismissDelay: 1)
        defer { window.close() }

        window.showRecognizing()

        XCTAssertTrue(window.isVisible)
        XCTAssertNotNil(window.contentView)
        XCTAssertLessThan(window.frame.height, 400)
    }

    func testAutoDismissWaitsUntilTranslationCompletes() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.showRecognizing()

        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(didRequestClose)

        window.translationDidComplete()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(didRequestClose)
    }

    func testPinCancelsPendingAutoDismiss() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.translationDidComplete()

        window.setPinned(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(didRequestClose)
    }

    func testStartingNewTranslationInvalidatesPreviousRequest() {
        var generation = TranslationRequestGeneration()
        let first = generation.begin()
        let second = generation.begin()

        XCTAssertFalse(generation.isCurrent(first))
        XCTAssertTrue(generation.isCurrent(second))

        generation.invalidate()

        XCTAssertFalse(generation.isCurrent(second))
    }

    func testResultResizePreservesDraggedCardTopEdge() {
        let lastProgrammaticFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let draggedFrame = NSRect(x: 300, y: 400, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        let resized = TranslationResultWindow.frameAfterResize(
            currentFrame: draggedFrame,
            lastProgrammaticFrame: lastProgrammaticFrame,
            preferredFrame: preferredFrame,
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
        )

        XCTAssertEqual(resized.minX, draggedFrame.minX)
        XCTAssertEqual(resized.maxY, draggedFrame.maxY)
        XCTAssertEqual(resized.size, preferredFrame.size)
    }

    func testResultResizeUsesPreferredFrameWhenCardWasNotDragged() {
        let currentFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        XCTAssertEqual(
            TranslationResultWindow.frameAfterResize(
                currentFrame: currentFrame,
                lastProgrammaticFrame: currentFrame,
                preferredFrame: preferredFrame,
                visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
            ),
            preferredFrame
        )
    }

    func testDraggedTranslationStaysVisibleWhenTheResultGrowsOnAnotherScreen() {
        let visible = NSRect(x: -1100, y: -80, width: 1100, height: 440)
        let preferred = TranslationResultWindow.positionedFrame(
            size: NSSize(width: 420, height: 520), anchor: NSRect(x: 200, y: 800, width: 50, height: 25),
            visibleFrame: visible, position: .belowSelection
        )
        let frame = TranslationResultWindow.frameAfterResize(
            currentFrame: NSRect(x: -170, y: -50, width: 420, height: 160),
            lastProgrammaticFrame: NSRect(x: 400, y: 20, width: 420, height: 160),
            preferredFrame: preferred, visibleFrame: visible
        )
        XCTAssertEqual(frame.maxX, visible.maxX - 12)
        XCTAssertEqual(frame.minY, visible.minY + 12)
        XCTAssertTrue(visible.contains(frame))
    }

    private func makeWindow(autoDismissDelay: TimeInterval) -> TranslationResultWindow {
        let suiteName = "TranslationResultUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.translationAutoDismiss = .afterDelay
        settings.translationAutoDismissDelay = autoDismissDelay

        return TranslationResultWindow(
            settings: settings,
            anchor: nil,
            anchorScreen: NSScreen.main
        )
    }
}
