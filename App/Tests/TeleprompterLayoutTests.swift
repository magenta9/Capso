import AppKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class TeleprompterLayoutTests: XCTestCase {
    private let script = String(repeating: "欢迎使用提词器。这是一段示例文案，用于测试演讲者调整窗口宽度时，文字重新分行需要多长时间。\n", count: 450)

    private func makeView(
        width: CGFloat = 540, height: CGFloat = 170, fontSize: CGFloat = 24
    ) throws -> (TeleprompterScrollNSView, TeleprompterState) {
        let suite = "TeleprompterLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.teleprompterText = script
        settings.teleprompterFontSize = fontSize
        let state = TeleprompterState(settings: settings)
        let view = makeReader(state: state, size: NSSize(width: width, height: height))
        XCTAssertGreaterThan(state.maxScrollOffset, 100)
        return (view, state)
    }

    private func makeReader(state: TeleprompterState, size: NSSize) -> TeleprompterScrollNSView {
        let view = TeleprompterScrollNSView(state: state)
        view.setFrameSize(size)
        view.updateContent(text: state.scriptText, hasReadableText: state.hasReadableText, fontSize: state.fontSize)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testContinuousResizingUsesTheFinalWidthAndLatestScrollOffset() throws {
        let (view, state) = try makeView(width: 720)
        let initialHeight = state.maxScrollOffset
        state.scrollOffset = 100
        state.isScrolling = true
        for width: CGFloat in [640, 520, 430, 380] {
            view.setFrameSize(NSSize(width: width, height: 180))
            view.layoutSubtreeIfNeeded()
            state.advanceScroll(byDeltaTime: 0.1)
            XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
        }
        XCTAssertEqual(view.documentView?.frame.width, 720)
        view.viewDidEndLiveResize()
        let (reference, finalState) = try makeView(width: 380, height: 180)
        XCTAssertGreaterThan(finalState.maxScrollOffset, initialHeight)
        XCTAssertEqual(view.documentView?.frame, reference.documentView?.frame)
        XCTAssertEqual(state.maxScrollOffset, finalState.maxScrollOffset)
        XCTAssertGreaterThan(state.scrollOffset, 100)
        XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
        XCTAssertTrue(state.isScrolling)
    }

    func testContinuousFontChangesReflowOnceAndClampAtTheNewEnd() async throws {
        let (view, state) = try makeView(fontSize: 36)
        let (reference, finalState) = try makeView(fontSize: 16)
        let initialHeight = state.maxScrollOffset
        XCTAssertGreaterThan(initialHeight, finalState.maxScrollOffset)
        state.scrollOffset = initialHeight
        let document = try XCTUnwrap(view.documentView)
        document.postsFrameChangedNotifications = true
        let resized = expectation(forNotification: NSView.frameDidChangeNotification, object: document)
        for fontSize: CGFloat in [32, 28, 22, 16] {
            view.updateContent(text: script, hasReadableText: true, fontSize: fontSize)
            view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(state.maxScrollOffset, initialHeight)
        await fulfillment(of: [resized], timeout: 3)
        XCTAssertEqual(document.frame, reference.documentView?.frame)
        XCTAssertEqual(state.maxScrollOffset, finalState.maxScrollOffset)
        XCTAssertEqual(state.scrollOffset, finalState.maxScrollOffset)
        XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testPendingResizeAndFontChangeUseOneFinalLayoutWithoutRewinding() throws {
        let (view, state) = try makeView()
        state.scrollOffset = state.maxScrollOffset - 1
        let original = state.scrollOffset
        view.updateContent(text: script, hasReadableText: true, fontSize: 14)
        view.setFrameSize(NSSize(width: 720, height: 210))
        view.layoutSubtreeIfNeeded()
        view.updateContent(text: script, hasReadableText: true, fontSize: 36)
        view.setFrameSize(NSSize(width: 400, height: 140))
        view.layoutSubtreeIfNeeded()
        view.viewDidEndLiveResize()
        let (reference, finalState) = try makeView(width: 400, height: 140, fontSize: 36)
        XCTAssertGreaterThan(finalState.maxScrollOffset, original)
        XCTAssertEqual(view.documentView?.frame, reference.documentView?.frame)
        XCTAssertEqual(state.maxScrollOffset, finalState.maxScrollOffset)
        XCTAssertEqual(state.scrollOffset, original)
        XCTAssertEqual(view.contentView.bounds.minY, original, accuracy: 0.01)
    }

    func testStartingAndAdvancingNearTheOldEndUseThePendingWidth() throws {
        for wasScrolling in [true, false] {
            let (view, state) = try makeView(width: 720)
            let oldEnd = state.maxScrollOffset
            state.scrollSpeed = 100
            state.scrollOffset = wasScrolling ? oldEnd - 1 : oldEnd
            state.isScrolling = wasScrolling
            view.setFrameSize(NSSize(width: 380, height: 170))
            view.layoutSubtreeIfNeeded()
            if !wasScrolling { state.toggleScrolling() }
            state.advanceScroll(byDeltaTime: 0.02)
            view.viewDidEndLiveResize()
            XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
            XCTAssertTrue(state.isScrolling)
            XCTAssertEqual(state.scrollOffset, oldEnd + (wasScrolling ? 1 : 2), accuracy: 0.01)
            XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
        }
    }

    func testTallerViewportKeepsVisibleAndLogicalOffsetsTogetherWhileReflowIsPending() throws {
        for restoreOriginalSize in [false, true] {
            let (view, state) = try makeView(width: 720, height: 170)
            let originalFrame = try XCTUnwrap(view.documentView).frame
            let oldEnd = state.maxScrollOffset
            state.scrollOffset = oldEnd - 20
            state.scrollSpeed = 100
            state.isScrolling = true
            view.setFrameSize(NSSize(width: 380, height: 270))
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.documentView?.frame.width, originalFrame.width)
            XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
            state.advanceScroll(byDeltaTime: 0.02)
            XCTAssertEqual(state.scrollOffset, oldEnd - 18, accuracy: 0.01)
            XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
            if restoreOriginalSize {
                view.setFrameSize(NSSize(width: 720, height: 170))
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.documentView?.frame, originalFrame)
                XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
            }
            view.viewDidEndLiveResize()
            if restoreOriginalSize {
                XCTAssertEqual(view.documentView?.frame, originalFrame)
                XCTAssertEqual(state.maxScrollOffset, oldEnd)
            } else {
                XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
            }
            XCTAssertTrue(state.isScrolling)
            XCTAssertEqual(state.scrollOffset, oldEnd - 18, accuracy: 0.01)
            XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
        }
    }

    func testReturningToOriginalSizeBetweenLayoutsPreservesTheLatestScrollOffset() throws {
        let (view, state) = try makeView(width: 720, height: 170)
        let originalSize = view.frame.size
        let oldEnd = state.maxScrollOffset
        state.scrollOffset = oldEnd - 20
        state.scrollSpeed = 100
        state.isScrolling = true
        view.setFrameSize(NSSize(width: 380, height: 270))
        state.advanceScroll(byDeltaTime: 0.02)
        view.setFrameSize(originalSize)
        view.layoutSubtreeIfNeeded()
        view.viewDidEndLiveResize()
        XCTAssertEqual(state.scrollOffset, oldEnd - 18, accuracy: 0.01)
        XCTAssertEqual(view.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testPlayingFromEditorAfterIncreasingFontDoesNotRewindAtThePreviousEnd() throws {
        let (view, state) = try makeView(width: 720, fontSize: 24)
        let oldEnd = state.maxScrollOffset
        state.scrollOffset = oldEnd
        state.scrollSpeed = 100
        state.fontSize = 36
        view.updateContent(text: state.scriptText, hasReadableText: true, fontSize: state.fontSize)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(state.maxScrollOffset, oldEnd)
        state.toggleEditing()
        XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
        view.unbindState()
        XCTAssertTrue(state.isEditing)
        state.toggleScrolling()
        XCTAssertEqual(state.scrollOffset, oldEnd)
        let reader = makeReader(state: state, size: view.frame.size)
        XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
        XCTAssertEqual(reader.contentView.bounds.minY, oldEnd, accuracy: 0.01)
        state.advanceScroll(byDeltaTime: 0.02)
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, oldEnd + 2, accuracy: 0.01)
        XCTAssertEqual(reader.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testReplacedReaderCannotPublishItsPendingLayout() throws {
        let (old, state) = try makeView(width: 720)
        let oldEnd = state.maxScrollOffset
        old.setFrameSize(NSSize(width: 380, height: 170))
        old.layoutSubtreeIfNeeded()
        XCTAssertEqual(state.maxScrollOffset, oldEnd)
        let reader = makeReader(state: state, size: NSSize(width: 720, height: 170))
        let currentEnd = state.maxScrollOffset
        old.viewDidEndLiveResize()
        XCTAssertEqual(state.maxScrollOffset, currentEnd)
        state.scrollOffset = 100
        XCTAssertEqual(reader.contentView.bounds.minY, 100, accuracy: 0.01)
    }

    func testReplacingReaderDuringFrameNotificationKeepsTheNewScrollLimit() throws {
        let (old, state) = try makeView(width: 720)
        let (reader, _) = try makeView(width: 720)
        let end = state.maxScrollOffset
        old.setFrameSize(NSSize(width: 380, height: 170))
        old.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(old.documentView)
        document.postsFrameChangedNotifications = true
        let replace: @MainActor () -> Void = {
            reader.bind(state: state)
            reader.updateContent(text: state.scriptText, hasReadableText: true, fontSize: state.fontSize)
        }
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: document, queue: nil
        ) { _ in
            MainActor.assumeIsolated { replace() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        old.viewDidEndLiveResize()
        state.scrollOffset = 102
        XCTAssertEqual(reader.contentView.bounds.minY, 102, accuracy: 0.01)
        XCTAssertEqual(state.maxScrollOffset, end)
    }

    func testScrollTickWaitsWhenRefreshingTheLimitReplacesTheReaderBeforeLayout() throws {
        let (old, state) = try makeView(width: 720)
        let oldEnd = state.maxScrollOffset
        state.scrollOffset = oldEnd - 1
        state.scrollSpeed = 100
        state.toggleScrolling()
        old.setFrameSize(NSSize(width: 380, height: 170))
        old.layoutSubtreeIfNeeded()
        XCTAssertEqual(state.maxScrollOffset, oldEnd)

        let document = try XCTUnwrap(old.documentView)
        document.postsFrameChangedNotifications = true
        var replacement: TeleprompterScrollNSView?
        let replace: @MainActor () -> Void = {
            replacement = TeleprompterScrollNSView(state: state)
        }
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: document, queue: nil
        ) { _ in
            MainActor.assumeIsolated { replace() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        state.advanceScroll(byDeltaTime: 0.02)
        let reader = try XCTUnwrap(replacement)
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, oldEnd - 1)
        reader.setFrameSize(old.frame.size)
        reader.updateContent(text: script, hasReadableText: true, fontSize: state.fontSize)
        reader.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
        state.advanceScroll(byDeltaTime: 0.02)
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, oldEnd + 1, accuracy: 0.01)
        XCTAssertEqual(reader.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testUnbindingOldReaderPreservesCurrentScrollingAndLimitRefresh() throws {
        let (old, state) = try makeView(width: 720)
        let reader = makeReader(state: state, size: old.frame.size)
        let oldEnd = state.maxScrollOffset
        state.scrollSpeed = 100
        state.scrollOffset = 100
        old.unbindState()
        state.scrollOffset = oldEnd
        XCTAssertEqual(reader.contentView.bounds.minY, oldEnd, accuracy: 0.01)
        reader.setFrameSize(NSSize(width: 380, height: 170))
        reader.layoutSubtreeIfNeeded()
        state.toggleScrolling()
        state.advanceScroll(byDeltaTime: 0.02)
        XCTAssertGreaterThan(state.maxScrollOffset, oldEnd)
        XCTAssertEqual(state.scrollOffset, oldEnd + 2, accuracy: 0.01)
        XCTAssertEqual(reader.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testPlayingAfterEditsWaitsForTheNewLayoutToDecideWhetherToRestart() throws {
        enum Edit: CaseIterable { case largerFont, longerScript, narrowerWindow, unchanged, smallerFont }
        for edit in Edit.allCases {
            let (old, state) = try makeView(width: 720)
            let oldEnd = state.maxScrollOffset
            state.scrollSpeed = 100
            state.scrollOffset = oldEnd
            state.toggleEditing()
            old.unbindState()
            var size = old.frame.size
            switch edit {
            case .largerFont: state.fontSize = 36
            case .longerScript: state.scriptText += script
            case .narrowerWindow: size.width = 380
            case .unchanged: break
            case .smallerFont: state.fontSize = 16
            }
            state.toggleScrolling()
            state.advanceScroll(byDeltaTime: 0.02)
            XCTAssertEqual(state.scrollOffset, oldEnd, "\(edit)")
            let reader = TeleprompterScrollNSView(state: state)
            reader.updateContent(text: state.scriptText, hasReadableText: true, fontSize: state.fontSize)
            state.advanceScroll(byDeltaTime: 0.02)
            XCTAssertEqual(state.scrollOffset, oldEnd, "\(edit)")
            reader.setFrameSize(size)
            reader.layoutSubtreeIfNeeded()
            let start: CGFloat = edit == .unchanged || edit == .smallerFont ? 0 : oldEnd
            XCTAssertEqual(state.scrollOffset, start, "\(edit)")
            XCTAssertEqual(reader.contentView.bounds.minY, start, accuracy: 0.01, "\(edit)")
            state.advanceScroll(byDeltaTime: 0.02)
            XCTAssertTrue(state.isScrolling, "\(edit)")
            XCTAssertEqual(state.scrollOffset, start + 2, accuracy: 0.01, "\(edit)")
            XCTAssertEqual(reader.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01, "\(edit)")
        }
    }

    func testScrollTickBeforeReplacementContentArrivesDoesNotStopAtTheOldEnd() throws {
        let (old, state) = try makeView(width: 720)
        let oldEnd = state.maxScrollOffset
        state.scrollOffset = oldEnd - 1
        state.scrollSpeed = 100
        state.toggleScrolling()
        let reader = TeleprompterScrollNSView(state: state)
        reader.setFrameSize(NSSize(width: 380, height: 170))
        state.advanceScroll(byDeltaTime: 0.02)
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, oldEnd - 1)
        reader.updateContent(text: script, hasReadableText: true, fontSize: state.fontSize)
        reader.layoutSubtreeIfNeeded()
        old.unbindState()
        state.advanceScroll(byDeltaTime: 0.02)
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, oldEnd + 1, accuracy: 0.01)
        XCTAssertEqual(reader.contentView.bounds.minY, state.scrollOffset, accuracy: 0.01)
    }

    func testPausingBeforeRebindingCancelsRestartUntilPlayIsPressedAgain() throws {
        let (old, state) = try makeView(width: 720)
        let end = state.maxScrollOffset
        state.scrollOffset = end
        state.toggleEditing()
        old.unbindState()
        state.toggleScrolling()
        state.toggleScrolling()
        let reader = makeReader(state: state, size: old.frame.size)
        XCTAssertFalse(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, end)
        state.toggleScrolling()
        XCTAssertTrue(state.isScrolling)
        XCTAssertEqual(state.scrollOffset, 0)
        XCTAssertEqual(reader.contentView.bounds.minY, 0, accuracy: 0.01)
    }

    func testReplacingTheScriptCancelsPendingChangesAndShortTextRemainsImmediate() throws {
        let (view, state) = try makeView()
        state.scrollOffset = state.maxScrollOffset
        view.updateContent(text: script, hasReadableText: true, fontSize: 36)
        view.updateContent(text: "Short", hasReadableText: true, fontSize: 20)
        XCTAssertEqual(state.scrollOffset, 0)
        XCTAssertEqual(state.maxScrollOffset, 0)
        let text = try XCTUnwrap(view.documentView?.subviews.first as? NSTextView)
        XCTAssertEqual(text.string, "Short")
        view.updateContent(text: "Short", hasReadableText: true, fontSize: 18)
        XCTAssertEqual(text.font?.pointSize, 18)
        view.setFrameSize(NSSize(width: 400, height: 180))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.documentView?.frame.size, view.bounds.size)
        view.viewDidEndLiveResize()
        XCTAssertEqual(text.string, "Short")
        XCTAssertEqual(text.font?.pointSize, 18)
    }
}
