import AnnotationKit
import AppKit
import OCRKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class AutoRedactTests: XCTestCase {
    private let keys = ["annotationLastTool", "annotationBlockSize", "annotationRedactionMode", "annotationLastColor"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        UserDefaults.standard.set("pixelate", forKey: "annotationLastTool")
        UserDefaults.standard.set(18.0, forKey: "annotationBlockSize")
        UserDefaults.standard.set(RedactionMode.solid.rawValue, forKey: "annotationRedactionMode")
        UserDefaults.standard.set("blue", forKey: "annotationLastColor")
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
    }

    private nonisolated static let regions = [10, 40, 70].map { y in
        SensitiveRegion(kind: .email, matchedText: "a@b.com", boundingBox: CGRect(x: 10, y: y, width: 80, height: 20))
    }

    // MARK: - Both editors, through the real button

    func testReturnDuringAllInOneRedactionCannotDeliverAnUnmaskedScreenshot() async throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        let canvas = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let gate = Gate()
        session.autoRedactor.detect = { _ in await gate.wait(); return Self.regions }
        session.autoRedact()
        try await waitForScans(1, in: gate)
        var copies = 0
        toolbar.onCopyRendered = { _, _ in copies += 1 }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: canvas.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        XCTAssertNil(toolbar.handleKeyboardEvent(event))
        try await wait { !session.isExporting }
        XCTAssertEqual(copies, 0)
        XCTAssertTrue(session.autoRedactor.isRunning)
        await gate.open()
        try await wait { !session.autoRedactor.isRunning }
        XCTAssertNil(toolbar.handleKeyboardEvent(event))
        try await wait { !session.isExporting }
        XCTAssertEqual(copies, 1)
    }

    func testAllInOneButtonRedactsOnceAndUndoesInOneStep() async throws {
        let toolbar = try makeToolbar()
        defer { toolbar.close() }
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.selectSubtool(.pixelate)
        try await checkButton(
            in: try XCTUnwrap(toolbar.annotationOverlay?.toolbarWindow), document: session.document, redactor: session.autoRedactor
        )
    }

    func testEditorButtonRedactsOnceAndUndoesInOneStep() async throws {
        for width in editorWidths {
            let window = try makeEditor()
            defer { window.close() }
            show(window, width: width)
            try await checkButton(in: window, document: window.document, redactor: window.autoRedactor)
        }
    }

    /// The default width, and narrower ones where the tools scroll. At 1024 a fixed button lines up just before Auto-Redact.
    private let editorWidths: [CGFloat?] = [nil, 800, 900, 1000, 1024]

    private func show(_ window: AnnotationEditorWindow, width: CGFloat?) {
        window.show()
        if let width {
            window.setContentSize(CGSize(width: width, height: window.contentLayoutRect.height))
            XCTAssertEqual(window.contentView?.bounds.width, width)
        }
        // In 3B, widths < 960pt auto-collapse the 286pt inspector; reopen explicitly so Auto-Redact in the inspector is exercised.
        window.studioState.isInspectorVisible = true
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func checkButton(in window: NSWindow, document: AnnotationDocument, redactor: AutoRedactor) async throws {
        let outcomes = record(redactor)
        redactor.detect = { _ in Self.regions }
        try await settle()

        try click(autoRedactButton(in: window), in: window)
        try await wait { outcomes.values.count == 1 }
        XCTAssertEqual(outcomes.values, [.redacted(3)])
        let objects = try document.objects.map { try XCTUnwrap($0 as? PixelateObject) }
        XCTAssertEqual(objects.map(\.rect), Self.regions.map(\.boundingBox))
        for object in objects {
            XCTAssertEqual(object.mode, .solid)
            XCTAssertEqual(object.blockSize, 18)
            XCTAssertEqual(object.style.color, .blue)
        }

        try await settle()
        try click(autoRedactButton(in: window), in: window)
        try await wait { outcomes.values.count == 2 }
        XCTAssertEqual(outcomes.values.last, .alreadyRedacted)
        XCTAssertEqual(document.objects.count, 3)

        document.undo()
        XCTAssertTrue(document.objects.isEmpty)
        XCTAssertFalse(document.canUndo)
    }

    // MARK: - Toolbar width

    func testEditorToolbarFitsAfterSwitchingToPixelate() async throws {
        let visibleWidth = try XCTUnwrap(NSScreen.main).visibleFrame.width
        for (tool, mode) in [("rectangle", RedactionMode.pixelate), ("arrow", .pixelate), ("pixelate", .solid)] {
            UserDefaults.standard.set(tool, forKey: "annotationLastTool")
            UserDefaults.standard.set(mode.rawValue, forKey: "annotationRedactionMode")
            let window = try makeEditor()
            defer { window.close() }
            window.show()
            try await settle()
            let openedWidth = window.frame.width

            for target in ["pixelate", "loupe"] {
                let label = "\(tool) to \(target)"
                UserDefaults.standard.set(target, forKey: "annotationLastTool")
                UserDefaults.standard.set(RedactionMode.pixelate.rawValue, forKey: "annotationRedactionMode")
                try await settle()
                let content = try XCTUnwrap(window.contentView)
                let needed = content.fittingSize.width
                XCTAssertLessThanOrEqual(needed, 1440, "Must fit a 1440 pt display")
                XCTAssertEqual(window.frame.width, openedWidth, label)
                XCTAssertGreaterThanOrEqual(window.frame.width, min(needed, visibleWidth) - 1, label)

                // 3B zero-scroll contract: topbar must never introduce horizontal scroll, and Auto-Redact
                // remains reachable inside the 286pt right inspector when Pixelate is active.
                if target == "pixelate" {
                    window.studioState.isInspectorVisible = true
                    content.layoutSubtreeIfNeeded()
                    _ = try autoRedactButton(in: window)
                }
            }
        }
    }

    func testCompactButtonIsAsWideAsAnIconInEveryLanguage() {
        for language in ["en", "de", "tr"] {
            for isRunning in [false, true] {
                let button = AnnotationToolbarAutoRedactButton(isRunning: isRunning, showsLabel: false, action: {})
                    .environment(\.locale, Locale(identifier: language))
                XCTAssertEqual(NSHostingView(rootView: button).fittingSize, CGSize(width: 30, height: 28), language)
            }
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    private func anchors(in view: NSView) -> [NSView] {
        (view is FloatingTooltipAnchorView ? [view] : []) + view.subviews.flatMap(anchors)
    }

    // MARK: - Scan lifecycle

    func testOverlappingSolidMaskStillNeedsTheUncoveredEmailPrefix() async throws {
        let session = AllInOneAnnotationSession(sourceImage: try makeImage(width: 900, height: 2100), displayScale: 1)
        let outcomes = record(session.autoRedactor)
        let doc = session.document
        let prior = PixelateObject(rect: CGRect(x: 95, y: 78, width: 254, height: 37), mode: .solid)
        doc.addObject(prior)
        let full = CGRect(x: 53, y: 78, width: 296, height: 37)
        let address = CGRect(x: 53, y: 78, width: 245, height: 37)
        for (index, rect) in [full, full, address].enumerated() {
            session.autoRedactor.detect = { _ in
                [SensitiveRegion(kind: .email, matchedText: "harbor@example.org", boundingBox: rect)]
            }
            session.autoRedact()
            try await wait { outcomes.values.count == index + 1 }
        }
        XCTAssertEqual(outcomes.values, [.redacted(1), .alreadyRedacted, .alreadyRedacted])
        XCTAssertEqual(doc.objects.count, 2)
        let added = try XCTUnwrap(doc.objects.last as? PixelateObject)
        XCTAssertEqual(added.mode, .solid)
        XCTAssertEqual(added.rect, CGRect(x: 53, y: 78, width: 42, height: 37))
        doc.undo()
        XCTAssertEqual(doc.objects.map(\.id), [prior.id])
    }

    func testContainedRescanOnlyAddsMissingSolidMasks() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        let doc = session.document
        let large = CGRect(x: 2, y: 2, width: 110, height: 96)
        let weak = PixelateObject(rect: large, mode: .blur)
        doc.addObject(weak)
        session.autoRedactor.detect = { _ in
            [SensitiveRegion(kind: .email, matchedText: "a@b.com", boundingBox: large)]
        }
        session.autoRedact()
        try await wait { outcomes.values.count == 1 }
        XCTAssertEqual(outcomes.values, [.redacted(1)])
        let solid = try XCTUnwrap(doc.objects.last as? PixelateObject)
        XCTAssertEqual(solid.mode, .solid)
        session.autoRedactor.detect = { _ in Self.regions }
        session.autoRedact()
        try await wait { outcomes.values.count == 2 }
        XCTAssertEqual(outcomes.values.last, .alreadyRedacted)
        XCTAssertEqual(doc.objects.map(\.id), [weak.id, solid.id])
        doc.undo()
        XCTAssertEqual(doc.objects.map(\.id), [weak.id])
    }

    func testFindingNothingOrFailingLeavesTheHistoryAlone() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        session.autoRedactor.detect = { _ in [] }
        session.autoRedact()
        try await wait { outcomes.values == [.nothingFound] }
        session.autoRedactor.detect = { _ in throw URLError(.unknown) }
        session.autoRedact()
        try await wait { outcomes.values == [.nothingFound, .failed] }
        XCTAssertFalse(session.document.canUndo)
        XCTAssertFalse(session.autoRedactor.isRunning)
    }

    func testAllInOneBlocksEveryOutputUntilAutoRedactionIsApplied() async throws {
        let session = try makeSession()
        defer { session.invalidate() }
        let gate = Gate()
        session.autoRedactor.detect = { _ in await gate.wait(); return Self.regions }
        session.autoRedact()
        try await waitForScans(1, in: gate)
        for purpose in AllInOneAnnotationSession.RenderPurpose.allCases {
            XCTAssertNil(session.renderedOutputImage(for: purpose), "\(purpose)")
            let returned = expectation(description: "Blocked \(purpose)")
            session.renderImage(for: purpose) { image in
                XCTAssertNil(image, "\(purpose)")
                returned.fulfill()
            }
            await fulfillment(of: [returned], timeout: 3)
            XCTAssertFalse(session.isExporting)
        }
        await gate.open()
        try await wait { !session.autoRedactor.isRunning }
        XCTAssertEqual(session.document.objects.count, Self.regions.count)
        for purpose in AllInOneAnnotationSession.RenderPurpose.allCases {
            let returned = expectation(description: "Redacted \(purpose)")
            session.renderImage(for: purpose) { image in
                defer { returned.fulfill() }
                guard let image else {
                    XCTFail("Missing redacted image")
                    return
                }
                let rep = NSBitmapImageRep(cgImage: image)
                let pixel = rep.colorAt(x: image.width / 2, y: image.height / 2)
                XCTAssertEqual(pixel?.alphaComponent, 1, "\(purpose)")
            }
            XCTAssertTrue(session.isExporting)
            session.autoRedact()
            XCTAssertFalse(session.autoRedactor.isRunning)
            await fulfillment(of: [returned], timeout: 3)
        }
    }

    func testStudioWaitsForRedactionAtHandoffAndAfterTextCommit() async throws {
        for committingText in [false, true] {
            try await checkStudioHandoff(committingText: committingText)
        }
    }

    private func checkStudioHandoff(committingText: Bool) async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let coordinator = CaptureCoordinator(settings: AppSettings())
        defer {
            coordinator.annotationWindow?.close()
            coordinator.dismissAllInOneForTesting()
        }
        let toolbar = try XCTUnwrap(coordinator.showAllInOneToolbarForTesting(
            selectionRect: CGRect(x: 100, y: 200, width: 320, height: 220),
            screen: screen,
            frozenImage: try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        ))
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let gate = Gate()
        session.autoRedactor.detect = { _ in await gate.wait(); return Self.regions }
        if committingText {
            session.isEditingText = true
            overlay.openInStudio()
            session.isEditingText = false
        }
        session.autoRedact()
        if !committingText {
            try await waitForScans(1, in: gate)
            overlay.openInStudio()
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(coordinator.annotationWindow, "committingText=\(committingText)")
        XCTAssertTrue(session.autoRedactor.isRunning)
        await gate.open()
        guard coordinator.annotationWindow == nil else { return }
        try await wait { !session.autoRedactor.isRunning }
        overlay.openInStudio()
        let studio = try XCTUnwrap(coordinator.annotationWindow)
        XCTAssertTrue(studio.document === session.document)
        let snapshot = AnnotationEditorView.RenderSnapshot(
            sourceImage: session.sourceImage, objects: studio.document.objects.map { $0.copyForRendering() },
            cropRect: nil, beautifySettings: BeautifySettings(), precomputedBalanceRect: nil, outputSize: nil
        )
        let output = try XCTUnwrap(AnnotationEditorView.renderOutputImage(from: snapshot))
        let pixels = NSBitmapImageRep(cgImage: output)
        XCTAssertEqual(pixels.colorAt(x: 30, y: 50)?.alphaComponent, 1)
        XCTAssertEqual(pixels.colorAt(x: 120, y: 50)?.alphaComponent, 0)
    }

    func testASecondRequestDuringAScanIsIgnored() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        let gate = Gate()
        session.autoRedactor.detect = { _ in await gate.wait(); return Self.regions }
        session.autoRedact()
        session.autoRedact()
        XCTAssertTrue(session.autoRedactor.isRunning)
        try await waitForScans(1, in: gate)
        await gate.open()
        try await wait { !session.autoRedactor.isRunning }
        try await settle()
        XCTAssertEqual(outcomes.values, [.redacted(3)])
        let scans = await gate.arrivals
        XCTAssertEqual(scans, 1)
    }

    func testClosingDiscardsTheScan() async throws {
        let toolbar = try makeToolbar()
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        try await checkClosing(document: session.document, redactor: session.autoRedactor, start: session.autoRedact) {
            toolbar.close()
        }

        for width in editorWidths {
            let window = try makeEditor()
            defer { window.close() }
            show(window, width: width)
            try await settle()
            let button = try autoRedactButton(in: window)
            try await settle()
            try await checkClosing(document: window.document, redactor: window.autoRedactor, start: {
                try self.click(button, in: window)
            }, close: { window.close() })
        }
    }

    private func checkClosing(
        document: AnnotationDocument, redactor: AutoRedactor, start: () throws -> Void, close: () -> Void
    ) async throws {
        let outcomes = record(redactor)
        let gate = Gate()
        redactor.detect = { _ in await gate.wait(); return Self.regions }
        try start()
        try await waitForScans(1, in: gate)
        close()
        XCTAssertFalse(redactor.isRunning)
        await gate.open()
        try await settle()
        XCTAssertEqual(outcomes.values, [])
        XCTAssertTrue(document.objects.isEmpty)
    }

    func testMovingTheSelectionDuringAScanScansTheNewImage() async throws {
        let session = try makeSession()
        let outcomes = record(session.autoRedactor)
        let gate = Gate()
        session.autoRedactor.detect = { image in
            await gate.wait()
            return image.width == 120 ? [] : [Self.regions[0]]
        }
        session.autoRedact()
        try await waitForScans(1, in: gate)
        session.replaceSourceImage(try makeImage(width: 200, height: 100), displayScale: 1)
        await gate.open()
        try await wait { !outcomes.values.isEmpty }
        XCTAssertEqual(outcomes.values, [.redacted(1)])
    }

    /// The message must be visible above the All-in-One windows and not take the keyboard.
    func testResultMessageShowsAboveAllInOneAndGoesAwayWithIt() async throws {
        let toolbar = try makeToolbar()
        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.autoRedactor.detect = { _ in [] }
        session.autoRedact()
        func toast() -> NSWindow? { NSApp.windows.first { $0 is ToastWindow && $0.isVisible } }
        try await wait { toast() != nil }
        let level = try XCTUnwrap(toast()).level
        XCTAssertGreaterThan(level, try XCTUnwrap(toolbar.annotationOverlay?.toolbarWindow).level)
        XCTAssertEqual(toast()?.canBecomeKey, false)
        XCTAssertEqual(toast()?.isKeyWindow, false)
        if NSApp.isActive {
            XCTAssertEqual(toolbar.annotationOverlay?.canvasWindow?.isKeyWindow, true)
        }
        toolbar.close()
        XCTAssertNil(toast())
    }

    // MARK: - Helpers

    @MainActor
    private final class Outcomes { var values: [AutoRedactor.Outcome] = [] }

    private func record(_ redactor: AutoRedactor) -> Outcomes {
        let outcomes = Outcomes()
        redactor.present = { outcomes.values.append($0) }
        return outcomes
    }

    /// Holds scans until opened.
    private actor Gate {
        private(set) var arrivals = 0
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            arrivals += 1
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func waitForScans(_ count: Int, in gate: Gate) async throws {
        for _ in 0..<300 {
            if await gate.arrivals >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The scan did not start")
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Center of the button, found as the control after the three redaction modes.
    /// Scrolls it into view first: on a narrow display the editor's tools don't all fit.
    /// Looks only among the scrolling tools, as the fixed buttons can share their x positions.
    private func autoRedactButton(in window: NSWindow) throws -> NSPoint {
        if let editor = window as? AnnotationEditorWindow {
            editor.studioState.isInspectorVisible = true
            editor.contentView?.layoutSubtreeIfNeeded()
        }
        let content = try XCTUnwrap(window.contentView)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        if window is AnnotationEditorWindow {
            let axMatch = try XCTUnwrap(findView(in: content, identifier: "auto-redact-button"))
            axMatch.scrollToVisible(axMatch.bounds.insetBy(dx: -12, dy: -12))
            content.layoutSubtreeIfNeeded()
            let visible = frame(axMatch)
            return NSPoint(x: visible.midX, y: visible.midY)
        }
        let scope = scrollViews(in: content).first { !anchors(in: $0).isEmpty } ?? content
        let all = anchors(in: scope)
        let lastMode = try XCTUnwrap(all.filter { $0.bounds.width == 44 }.map(frame).max { $0.minX < $1.minX })
        let button = try XCTUnwrap(all
            .filter { frame($0).minX >= lastMode.maxX && abs(frame($0).midY - lastMode.midY) < 4 }
            .min { frame($0).minX < frame($1).minX })
        button.scrollToVisible(button.bounds.insetBy(dx: -24, dy: 0))
        content.layoutSubtreeIfNeeded()

        let visible = frame(button)
        let clip = button.enclosingScrollView.map(frame) ?? frame(content)
        XCTAssertTrue(clip.insetBy(dx: -1, dy: -1).contains(visible), "\(visible) is outside \(clip)")
        return NSPoint(x: visible.midX, y: visible.midY)
    }

    private func findView(in root: NSView, identifier: String) -> NSView? {
        if root.accessibilityIdentifier() == identifier || root.identifier?.rawValue == identifier {
            return root
        }
        for subview in root.subviews {
            if let match = findView(in: subview, identifier: identifier) {
                return match
            }
        }
        return nil
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
    }

    private func makeSession() throws -> AllInOneAnnotationSession {
        AllInOneAnnotationSession(sourceImage: try makeImage(width: 120, height: 100), displayScale: 1)
    }

    private func makeEditor() throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try makeImage(width: 400, height: 300),
            anchorScreen: try XCTUnwrap(NSScreen.main),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in didSave(nil) }, onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
    }

    private func makeToolbar() throws -> CaptureAllInOneToolbarWindow {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        return CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: visible.midX - 150, y: visible.minY + 130, width: 300, height: 160),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        )
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
