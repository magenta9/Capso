import AppKit
import SwiftUI
import XCTest
import AnnotationKit
import SharedKit
@testable import Capso

@MainActor
final class AnnotationEditorWindowCloseTests: XCTestCase {
    private func makeTestImage(width: Int = 2, height: Int = 2) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeWindow(
        initialDocument: AnnotationDocument? = nil,
        history: ScreenshotHistoryEditing? = nil,
        onClose: @escaping () -> Void
    ) throws -> AnnotationEditorWindow {
        AnnotationEditorWindow(
            image: try history?.original?.image ?? makeTestImage(),
            initialDocument: initialDocument,
            history: history,
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in didSave(nil) },
            onCopy: { _ in },
            onPin: { _, _ in },
            onClose: onClose
        )
    }

    func testSavePanelWriteKeepsEditorOpenUntilTheWriteFinishes() throws {
        var closed = false
        let window = try makeWindow(onClose: { closed = true })
        defer { window.close() }
        window.show()
        window.beginExternalSave()
        XCTAssertFalse(window.windowShouldClose(window))
        window.requestClose()
        XCTAssertFalse(closed)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        window.endExternalSave()
        window.requestClose()
        XCTAssertTrue(closed)
    }

    func testExternalSaveBlocksDiscardCloseAndDuplicateDeliveryUntilUnlocked() throws {
        var closes = 0
        var deliveries = 0
        let image = try makeTestImage()
        let history = ScreenshotHistoryEditing(
            original: .init(image: image, edits: nil),
            commit: { _, _ in deliveries += 1 }
        )
        let window = AnnotationEditorWindow(
            image: image, history: history,
            screenshotOutput: .init(format: .png, quality: 1), screenshotFilenameTemplate: "Screenshot",
            onSave: { _, _ in XCTFail("Duplicate save") },
            onCopy: { _ in XCTFail("Copy during save") },
            onPin: { _, _ in XCTFail("Pin during save") },
            onClose: { closes += 1 }
        )
        let host = try XCTUnwrap(window.contentView as? NSHostingView<AnnotationEditorView>)
        let output = AnnotationEditorOutput(image: image, edits: nil)
        window.savePanelPresentation = .init(schedule: { present in
            XCTFail("Save As during save")
            present()
        }, chooseURL: { _ in nil })
        window.exportController.attachWindow(window)
        window.beginExternalSave()
        host.rootView.onSaveAs(output, { true })
        host.rootView.onSave(output, { true })
        host.rootView.onCopy(output)
        host.rootView.onPin(output)
        try XCTUnwrap(host.rootView.onReturnToQuickAccess)(output)
        window.requestClose()
        window.discardAndClose()
        window.close()
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(deliveries, 0)
        XCTAssertTrue(window.exportController.isExternalSaveInProgress)
        window.endExternalSave()
        window.requestClose()
        window.close()
        window.discardAndClose()
        XCTAssertEqual(closes, 1)

        // SwiftUI may update the window accessor while AppKit still retains the closed panel.
        window.exportController.attachWindow(window)
        XCTAssertTrue(window.exportController.isClosed)
    }

    func testConcurrentSaveAsAndPendingRedactionCannotLeaveAnEditorLocked() throws {
        let first = try makeWindow(onClose: {})
        let second = try makeWindow(onClose: {})
        var pending: (@MainActor () -> Void)?
        defer {
            pending?()
            first.close()
            second.close()
        }
        let presentation = SavePanelPresentation(schedule: { pending = $0 }, chooseURL: { _ in nil })
        first.savePanelPresentation = presentation
        second.savePanelPresentation = presentation
        let a = try XCTUnwrap(first.contentView as? NSHostingView<AnnotationEditorView>)
        let b = try XCTUnwrap(second.contentView as? NSHostingView<AnnotationEditorView>)
        let rendered = AnnotationEditorOutput(image: try makeTestImage(), edits: nil)
        a.rootView.onSaveAs(rendered, { true })
        XCTAssertTrue(first.exportController.isExternalSaveInProgress)
        b.rootView.onSaveAs(rendered, { true })
        XCTAssertFalse(second.exportController.isInteractionLocked)
        try XCTUnwrap(pending)()
        pending = nil
        XCTAssertFalse(first.exportController.isInteractionLocked)

        second.autoRedactor.detect = { _ in [] }
        second.autoRedactor.run(
            image: { rendered.image }, document: second.document, mode: .solid, style: .init(), onAdded: {}
        )
        XCTAssertTrue(second.autoRedactor.isRunning)
        b.rootView.onSaveAs(rendered, { true })
        XCTAssertNil(pending)
        XCTAssertFalse(second.exportController.isInteractionLocked)
    }

    func testSuccessfulSaveAsDoesNotCloseAnEditorWhoseRevisionHasChanged() async throws {
        var closed = false
        let window = try makeWindow(onClose: { closed = true })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer {
            window.close()
            try? FileManager.default.removeItem(at: url)
        }
        window.show()
        window.savePanelPresentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { _ in url })
        let host = try XCTUnwrap(window.contentView as? NSHostingView<AnnotationEditorView>)
        let output = AnnotationEditorOutput(image: try makeTestImage(), edits: nil)
        host.rootView.onSaveAs(output, { window.document.objects.isEmpty })
        XCTAssertTrue(window.exportController.isInteractionLocked)
        window.document.addObject(RectangleObject(rect: CGRect(x: 0, y: 0, width: 1, height: 1)))
        let deadline = ContinuousClock.now + .seconds(5)
        while window.exportController.isInteractionLocked, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(ImageFileReader.image(at: url))
        XCTAssertFalse(window.exportController.isInteractionLocked)
        XCTAssertFalse(closed)
        XCTAssertTrue(window.document.hasUnsavedChanges)
    }

    func testCopyAndPinDeliverAnUneditedHistoryImageWithoutRendering() throws {
        let original = AnnotationEditorOutput(image: try makeTestImage(), edits: nil)
        for (key, code) in [("c", UInt16(8)), ("p", UInt16(35))] {
            var delivered: AnnotationEditorOutput?
            let history = ScreenshotHistoryEditing(original: original) { output, destination in
                if case .delivered(nil) = destination { delivered = output }
            }
            let window = try makeWindow(history: history, onClose: {})
            defer { window.close() }
            let event = try makeKeyEvent(
                character: key, keyCode: code, modifiers: .command, windowNumber: window.windowNumber
            )
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            let result = try XCTUnwrap(delivered)
            XCTAssertTrue(result.image === original.image)
            XCTAssertNil(result.edits)
        }
    }

    func testOutputSettingsAndDocumentShareTheCloseAndReuseDecision() throws {
        let window = try makeWindow(onClose: {})
        defer { window.close() }
        let state = window.outputState
        let initial = state.beautify
        state.beautify.isEnabled.toggle()
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        state.beautify = initial
        XCTAssertTrue(window.windowShouldClose(window))
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)

        state.outputSize = CGSize(width: 3, height: 3)
        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        state.outputSize = nil
        XCTAssertTrue(window.windowShouldClose(window))
    }

    func testReusingCheckpointPixelsPreservesTheNewRedoBranch() throws {
        let image = try makeTestImage(width: 160, height: 80)
        let source = AnnotationDocument(imageSize: CGSize(width: 160, height: 80))
        func rectangle(_ x: Int) -> RectangleObject {
            RectangleObject(rect: CGRect(x: x, y: 20, width: 14, height: 20))
        }
        source.addObject(rectangle(10))
        source.addObject(rectangle(50))
        source.undo()
        let edits = ScreenshotEdits(
            sourceImage: image, document: source, beautify: .init(), outputSize: CGSize(width: 80, height: 40)
        )
        let original = AnnotationEditorOutput(image: try makeTestImage(width: 80, height: 40), edits: edits)
        let history = ScreenshotHistoryEditing(original: original) { _, _ in XCTFail() }
        let window = try makeWindow(history: history, onClose: {})
        defer { window.close() }
        let state = window.outputState
        let document = window.document
        document.addObject(rectangle(100))
        XCTAssertNil(state.reusableOutput(for: document))
        document.undo()
        XCTAssertFalse(document.hasUnsavedChanges)

        let output = try XCTUnwrap(state.reusableOutput(for: document))
        XCTAssertTrue(output.image === original.image)
        XCTAssertTrue(output.edits?.sourceImage === image)
        let reopened = try XCTUnwrap(output.edits?.makeDocument())
        reopened.redo()
        XCTAssertEqual((reopened.objects.last as? RectangleObject)?.rect.minX, 100)
        state.outputSize = nil
        XCTAssertNil(state.reusableOutput(for: document))
        XCTAssertFalse(window.windowShouldClose(window))
        state.outputSize = edits.outputSize
        XCTAssertTrue(window.windowShouldClose(window))
        state.beautify.isEnabled.toggle()
        XCTAssertNil(state.reusableOutput(for: document))
        XCTAssertFalse(window.windowShouldClose(window))
    }

    func testRequestCloseClosesCleanEditorWithoutPrompt() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        window.requestClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testRequestCloseKeepsDirtyEditorWhenDeclined() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        window.requestClose()

        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(window.document.objects.count, 1)

        // Declining via "Keep Editing" dismisses the banner without closing.
        window.closePromptState.isShowingDiscardConfirmation = false
        XCTAssertEqual(closeCount, 0)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(window.document.objects.count, 1)
    }

    func testRequestCloseDiscardsWhenConfirmed() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        window.requestClose()
        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertNil(NSApp.modalWindow)

        window.discardAndClose()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testInitialDocumentPreservesLiveVectorAnnotationsAcrossStudioHandoff() throws {
        let doc = AnnotationDocument(imageSize: CGSize(width: 2, height: 2))
        let arrow = ArrowObject(start: .zero, end: CGPoint(x: 1, y: 1))
        doc.addObject(arrow)

        let window = try makeWindow(initialDocument: doc, onClose: {})
        defer { window.close() }

        XCTAssertTrue(window.document === doc)
        XCTAssertEqual(window.document.objects.count, 1)
        XCTAssertTrue(window.document.hasUnsavedChanges)
        XCTAssertTrue(window.document.canUndo)
    }

    func testWindowShouldCloseGuardsRedTitlebarButton() throws {
        let window = try makeWindow(onClose: {})
        defer { window.close() }
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)

        window.document.undo()
        XCTAssertTrue(window.windowShouldClose(window))
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testDirectCloseBypassesConfirmationForSaveCopyPin() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))

        window.close()

        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
    }

    func testDiscardConfirmationBannerBlocksReturnAndExportShortcutsAndEscKeepsEditing() throws {
        var copyCount = 0
        var saveCount = 0
        var pinCount = 0
        var closeCount = 0
        let window = AnnotationEditorWindow(
            image: try makeTestImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in
                saveCount += 1
                didSave(nil)
            },
            onCopy: { _ in copyCount += 1 },
            onPin: { _, _ in pinCount += 1 },
            onClose: { closeCount += 1 }
        )
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.contentView?.layoutSubtreeIfNeeded()

        let blockedEvents: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("\r", 36, []),
            ("c", 8, .command),
            ("c", 8, [.command, .shift]),
            ("s", 1, .command),
            ("p", 35, .command),
        ]
        for (char, keyCode, modifiers) in blockedEvents {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: char,
                charactersIgnoringModifiers: char,
                isARepeat: false,
                keyCode: keyCode
            ))
            window.sendEvent(event)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        XCTAssertEqual(copyCount, 0)
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(pinCount, 0)
        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)

        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        window.sendEvent(escapeEvent)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.document.objects.count, 1)
    }

    private func findButton(in element: AnyObject, matching key: String) -> AnyObject? {
        let localized = String(localized: String.LocalizationValue(key), bundle: .main)
        if element.accessibilityRole?() == .button {
            let candidates = [
                element.accessibilityLabel?() ?? "",
                element.accessibilityTitle?() ?? "",
                element.accessibilityHelp?() ?? "",
            ]
            if candidates.contains(where: {
                $0.caseInsensitiveCompare(key) == .orderedSame
                    || $0.caseInsensitiveCompare(localized) == .orderedSame
            }) {
                return element
            }
        }
        for child in element.accessibilityChildren?() ?? [] {
            if let match = findButton(in: child as AnyObject, matching: key) {
                return match
            }
        }
        return nil
    }

    private func waitForButton(
        in window: NSWindow,
        matching key: String,
        timeout: TimeInterval = 1.0
    ) -> AnyObject? {
        let root: AnyObject = window.contentView ?? window
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let button = findButton(in: root, matching: key) {
                return button
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return findButton(in: root, matching: key)
    }

    private func makeKeyEvent(
        character: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false,
        windowNumber: Int
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: isARepeat,
            keyCode: keyCode
        ))
    }

    func testDiscardConfirmationBannerRemainsVisibleAndInteractiveWhileCropEditorIsActive() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        window.contentView?.layoutSubtreeIfNeeded()

        let rootView = try XCTUnwrap(window.contentView)
        let usesAccessibility = NSApp.isActive
        if usesAccessibility {
            let cropButton = try XCTUnwrap(
                waitForButton(in: window, matching: "Crop"),
                "Expected Crop button in AnnotationEditorWindow toolbar"
            )
            XCTAssertTrue(cropButton.accessibilityPerformPress?() == true)
        } else {
            window.studioState.mode = .crop
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.studioState.mode, .crop)
        XCTAssertNotNil(rootView.firstSubview(of: CropAreaNSView.self))
        if usesAccessibility {
            XCTAssertNotNil(
                waitForButton(in: window, matching: "Apply Crop"),
                "Expected Crop inspector to be active after pressing Crop"
            )
        }

        // Trigger title-bar close while Crop mode is active.
        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertNil(NSApp.modalWindow)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertEqual(closeCount, 0)
        if usesAccessibility {
            XCTAssertNotNil(
                waitForButton(in: window, matching: "Keep Editing"),
                "Expected Keep Editing button in discard confirmation banner while crop editor is active"
            )
            let discardButton = try XCTUnwrap(
                waitForButton(in: window, matching: "Discard"),
                "Expected Discard button in discard confirmation banner while crop editor is active"
            )
            XCTAssertTrue(discardButton.accessibilityPerformPress?() == true)
        } else {
            window.discardAndClose()
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(closeCount, 1)
    }

    func testCropModeEscapeDuringDiscardConfirmationDismissesBannerWithoutExitingCrop() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }

        window.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 10, y: 10)))
        window.show()
        let rootView = try XCTUnwrap(window.contentView)
        rootView.layoutSubtreeIfNeeded()

        let usesAccessibility = NSApp.isActive
        if usesAccessibility {
            let cropButton = try XCTUnwrap(
                waitForButton(in: window, matching: "Crop"),
                "Expected Crop button in AnnotationEditorWindow toolbar"
            )
            XCTAssertTrue(cropButton.accessibilityPerformPress?() == true)
            XCTAssertNotNil(
                waitForButton(in: window, matching: "Apply Crop"),
                "Expected Crop inspector to be active after pressing Crop"
            )
        } else {
            window.studioState.mode = .crop
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        let cropView = try XCTUnwrap(
            rootView.firstSubview(of: CropAreaNSView.self),
            "Expected CropAreaNSView while Crop mode is active"
        )
        XCTAssertTrue(window.makeFirstResponder(cropView))
        XCTAssertTrue(window.firstResponder === cropView)

        // Show discard confirmation banner while CropAreaNSView holds firstResponder.
        window.requestClose()
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertFalse(
            window.firstResponder === cropView,
            "Showing discard confirmation must resign CropAreaNSView from firstResponder"
        )
        XCTAssertFalse(cropView.acceptsFirstResponder)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        // Repeated Esc and Return while confirmation is active must neither dismiss nor commit crop.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: true,
            windowNumber: window.windowNumber
        ))
        window.sendEvent(try makeKeyEvent(
            character: "\r",
            keyCode: 36,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(window.studioState.mode, .crop)
        if usesAccessibility {
            XCTAssertNotNil(findButton(in: rootView, matching: "Apply Crop"))
        }

        // First non-repeat Esc dismisses the discard confirmation banner while keeping Crop active.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertFalse(window.closePromptState.isShowingDiscardConfirmation)
        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.studioState.mode, .crop)
        if usesAccessibility {
            XCTAssertNotNil(
                findButton(in: rootView, matching: "Apply Crop"),
                "Dismissing discard confirmation via Esc must not exit Crop mode"
            )
        }
        XCTAssertNotNil(rootView.firstSubview(of: CropAreaNSView.self))

        // Held repeat Esc immediately after dismissing banner must not bleed into exiting Crop.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: true,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.studioState.mode, .crop)
        if usesAccessibility {
            XCTAssertNotNil(
                findButton(in: rootView, matching: "Apply Crop"),
                "Repeat Esc after dismissing discard confirmation must not exit Crop mode"
            )
        }

        // Subsequent deliberate Esc exits Crop mode cleanly without closing the editor window.
        window.sendEvent(try makeKeyEvent(
            character: "\u{1B}",
            keyCode: 53,
            isARepeat: false,
            windowNumber: window.windowNumber
        ))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        rootView.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.studioState.mode, .annotate)
        if usesAccessibility {
            XCTAssertNil(
                findButton(in: rootView, matching: "Apply Crop"),
                "Second deliberate Esc should exit Crop mode"
            )
        }
        XCTAssertNil(rootView.firstSubview(of: CropAreaNSView.self))
        XCTAssertEqual(closeCount, 0)
    }

    // MARK: - Container 3 (3B): Dark Studio Appearance, Dirty-Crop Guard, Folding & ⌘I Inspector

    func testEditorWindowLocksDarkAquaStudioAppearance() throws {
        let window = try makeWindow(onClose: {})
        defer { window.close() }

        XCTAssertEqual(window.appearance?.name, .darkAqua)
    }

    func testStudioSessionStateDirtyCropGuardGatesModeOutputsAndClose() throws {
        let state = StudioSessionState(initialWindowWidth: 1100)
        XCTAssertEqual(state.mode, .annotate)
        XCTAssertTrue(state.isInspectorVisible)

        // Clean mode switches proceed immediately.
        XCTAssertEqual(state.requestAction(.switchMode(.crop)), .proceedNow)
        state.mode = .crop
        XCTAssertEqual(state.requestAction(.switchMode(.annotate)), .proceedNow)
        XCTAssertEqual(state.requestAction(.copy), .proceedNow)
        XCTAssertEqual(state.requestAction(.close), .proceedNow)

        // Dirty crop draft gates every mode transition, output, and close.
        state.syncCropDraftState(hasUncommittedChanges: true, isTransformingImage: false)
        for action: StudioSessionState.PendingAction in [
            .switchMode(.annotate),
            .switchMode(.beautify),
            .copy,
            .pin,
            .save,
            .saveAs,
            .returnToQuickAccess,
            .ocr,
            .close,
        ] {
            XCTAssertEqual(state.requestAction(action), .promptDirtyCrop(action))
            XCTAssertEqual(state.pendingCropGuardAction, action)
            state.cancelPendingCropGuard()
            XCTAssertNil(state.pendingCropGuardAction)
        }

        // In-flight image transform blocks everything cleanly without presenting the prompt.
        state.syncCropDraftState(hasUncommittedChanges: true, isTransformingImage: true)
        XCTAssertEqual(state.requestAction(.switchMode(.annotate)), .blockedTransforming)
        XCTAssertEqual(state.requestAction(.save), .blockedTransforming)
        XCTAssertEqual(state.requestAction(.returnToQuickAccess), .blockedTransforming)
        XCTAssertEqual(state.requestAction(.close), .blockedTransforming)
        XCTAssertNil(state.pendingCropGuardAction)
    }

    func testStudioCropDraftDetectsOutputOnlyResizeAndTransformsAsDirty() throws {
        let image = try makeTestImage(width: 400, height: 300)
        let draft = StudioCropDraft(
            sourceImage: image,
            initialCropRect: nil,
            initialOutputSize: nil,
            canTransformImage: true
        )

        XCTAssertFalse(draft.hasUncommittedChanges)

        // Output-only W×H resize (crop rect unchanged) must mark draft dirty.
        draft.resizeOutputEnabled = true
        draft.outputWidthDraft = "200"
        draft.outputHeightDraft = "150"
        XCTAssertTrue(draft.hasUncommittedChanges)
        XCTAssertEqual(draft.committedOutputSize, CGSize(width: 200, height: 150))

        // Turning resize back off returns clean when crop rect is still baseline.
        draft.resizeOutputEnabled = false
        XCTAssertFalse(draft.hasUncommittedChanges)

        // Crop rect edit marks draft dirty.
        draft.cropRect = CGRect(x: 20, y: 20, width: 200, height: 150)
        XCTAssertTrue(draft.hasUncommittedChanges)
    }

    func testWindowCloseAndEscapeHonorDirtyCropGuardAndIMEMarkedText() throws {
        var closeCount = 0
        let window = try makeWindow(onClose: { closeCount += 1 })
        defer { window.close() }

        window.show()
        window.studioState.mode = .crop
        window.studioState.syncCropDraftState(hasUncommittedChanges: true, isTransformingImage: false)

        // Close with dirty crop presents non-modal guard instead of closing or modal alert.
        window.requestClose()
        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(window.studioState.pendingCropGuardAction, .close)
        XCTAssertNil(NSApp.modalWindow)

        // While IME has active marked text, Escape must NOT dismiss the crop guard.
        window.hasActiveMarkedTextProvider = { true }
        window.sendEvent(try makeKeyEvent(character: "\u{1B}", keyCode: 53, windowNumber: window.windowNumber))
        XCTAssertEqual(window.studioState.pendingCropGuardAction, .close)

        // Without IME marked text, Escape dismisses the crop guard cleanly without closing.
        window.hasActiveMarkedTextProvider = { false }
        window.sendEvent(try makeKeyEvent(character: "\u{1B}", keyCode: 53, windowNumber: window.windowNumber))
        XCTAssertNil(window.studioState.pendingCropGuardAction)
        XCTAssertEqual(closeCount, 0)

        // While a transform is in flight, close is blocked cleanly without presenting the guard.
        window.studioState.syncCropDraftState(hasUncommittedChanges: true, isTransformingImage: true)
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertNil(window.studioState.pendingCropGuardAction)
        XCTAssertEqual(closeCount, 0)
    }

    func testProgressiveTopbarFoldingAndInspectorAutoCollapse() throws {
        // Wide (>= 960pt): inspector auto-shows, all 8 slots visible.
        let wide = StudioTopbarFoldingPlan.resolve(forWidth: 1080, hasOCR: true)
        XCTAssertTrue(wide.shouldAutoShowInspector)
        XCTAssertEqual(wide.visibleSlots, AllInOneToolSlot.allCases)
        XCTAssertTrue(wide.foldedSlots.isEmpty)
        XCTAssertTrue(wide.showsUndoRedoInTopbar)
        XCTAssertTrue(wide.showsPinInTopbar)

        // < 960pt: inspector auto-collapses, Counter folds first.
        let medium = StudioTopbarFoldingPlan.resolve(forWidth: 900, hasOCR: true)
        XCTAssertFalse(medium.shouldAutoShowInspector)
        XCTAssertEqual(medium.foldedSlots, [.counter])
        XCTAssertTrue(medium.showsMoreMenu)

        // < 840pt: Loupe folds second.
        let narrow = StudioTopbarFoldingPlan.resolve(forWidth: 780, hasOCR: true)
        XCTAssertEqual(narrow.foldedSlots, [.counter, .loupe])
        XCTAssertTrue(narrow.showsUndoRedoInTopbar)

        // < 740pt: Pixelate/Spotlight (.redact) folds third; 5 core slots remain pinned.
        let tighter = StudioTopbarFoldingPlan.resolve(forWidth: 680, hasOCR: true)
        XCTAssertEqual(tighter.foldedSlots, [.counter, .loupe, .redact])
        XCTAssertEqual(tighter.visibleSlots, StudioTopbarFoldingPlan.coreSlots)
        XCTAssertTrue(tighter.showsUndoRedoInTopbar)
        XCTAssertTrue(tighter.showsPinInTopbar)

        // < 640pt (down to 480pt min width): Undo/Redo and Pin fold into More while core 5 stay pinned.
        let minWidth = StudioTopbarFoldingPlan.resolve(forWidth: 480, hasOCR: true)
        XCTAssertEqual(minWidth.visibleSlots, StudioTopbarFoldingPlan.coreSlots)
        XCTAssertEqual(minWidth.foldedSlots, [.counter, .loupe, .redact])
        XCTAssertFalse(minWidth.showsUndoRedoInTopbar)
        XCTAssertFalse(minWidth.showsPinInTopbar)
        XCTAssertTrue(minWidth.showsMoreMenu)

        // Verify ⌘I inspector toggle and auto-collapse threshold transitions on StudioSessionState.
        let state = StudioSessionState(initialWindowWidth: 1000)
        XCTAssertTrue(state.isInspectorVisible)
        state.updateForWindowWidth(900)
        XCTAssertFalse(state.isInspectorVisible)
        state.toggleInspector()
        XCTAssertTrue(state.isInspectorVisible)
        state.toggleInspector()
        XCTAssertFalse(state.isInspectorVisible)
        state.updateForWindowWidth(1000)
        XCTAssertTrue(state.isInspectorVisible)
    }

    func testCommandITogglesInspectorAndNarrowResizeAutoCollapsesInLiveWindow() throws {
        let window = try makeWindow(onClose: {})
        defer { window.close() }

        window.show()
        window.setContentSize(NSSize(width: 1020, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(window.studioState.isInspectorVisible)

        // ⌘I toggles inspector closed, then open again.
        let cmdI = try makeKeyEvent(character: "i", keyCode: 34, modifiers: .command, windowNumber: window.windowNumber)
        _ = window.performKeyEquivalent(with: cmdI)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(window.studioState.isInspectorVisible)

        _ = window.performKeyEquivalent(with: cmdI)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(window.studioState.isInspectorVisible)

        // Shrinking window below 960pt auto-collapses the 286pt inspector.
        window.setContentSize(NSSize(width: 820, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(window.studioState.isInspectorVisible)
    }

    func testDirtyCropBlocksDirectSaveAndCopyUntilResolved() throws {
        var saveCount = 0
        var copyCount = 0
        let window = AnnotationEditorWindow(
            image: try makeTestImage(width: 200, height: 150),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _, didSave in
                saveCount += 1
                didSave(nil)
            },
            onCopy: { _ in copyCount += 1 },
            onPin: { _, _ in },
            onClose: {}
        )
        defer { window.close() }

        window.show()
        window.studioState.mode = .crop
        window.studioState.syncCropDraftState(hasUncommittedChanges: true, isTransformingImage: false)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // ⌘S with uncommitted crop draft must present the dirty-crop guard instead of exporting stale pixels.
        let cmdS = try makeKeyEvent(character: "s", keyCode: 1, modifiers: .command, windowNumber: window.windowNumber)
        _ = window.performKeyEquivalent(with: cmdS)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(window.studioState.pendingCropGuardAction, .save)
        XCTAssertNil(NSApp.modalWindow)

        // Dismiss guard via Escape and verify ⌘C also gates cleanly.
        window.sendEvent(try makeKeyEvent(character: "\u{1B}", keyCode: 53, windowNumber: window.windowNumber))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertNil(window.studioState.pendingCropGuardAction)

        let cmdShiftC = try makeKeyEvent(character: "c", keyCode: 8, modifiers: [.command, .shift], windowNumber: window.windowNumber)
        _ = window.performKeyEquivalent(with: cmdShiftC)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(copyCount, 0)
        XCTAssertEqual(window.studioState.pendingCropGuardAction, .copy)
    }

    func testCropOutputDimensionDraftPreservesEditedAxisAndClampsOverflow() throws {
        // 1) Unblurred height edit with aspect lock preserves requested height instead of reverting from width.
        let landscape = try makeTestImage(width: 1920, height: 1080)
        let landscapeDraft = StudioCropDraft(
            sourceImage: landscape,
            initialCropRect: nil,
            initialOutputSize: nil,
            canTransformImage: true
        )
        landscapeDraft.resizeOutputEnabled = true
        landscapeDraft.outputAspectLocked = true
        landscapeDraft.outputHeightDraft = "540"
        XCTAssertTrue(landscapeDraft.hasPendingCropDimensionDraft)
        landscapeDraft.commitPendingDimensionDrafts()
        XCTAssertEqual(landscapeDraft.outputWidthDraft, "960")
        XCTAssertEqual(landscapeDraft.outputHeightDraft, "540")
        XCTAssertEqual(landscapeDraft.committedOutputSize, CGSize(width: 960, height: 540))
        XCTAssertFalse(landscapeDraft.hasPendingCropDimensionDraft)

        // 2) Already committed height submission (338×600 on 1080×1920) is not recomputed to 338×601 on Apply.
        let portrait = try makeTestImage(width: 1080, height: 1920)
        let portraitDraft = StudioCropDraft(
            sourceImage: portrait,
            initialCropRect: nil,
            initialOutputSize: nil,
            canTransformImage: true
        )
        portraitDraft.resizeOutputEnabled = true
        portraitDraft.outputAspectLocked = true
        portraitDraft.outputHeightDraft = "600"
        portraitDraft.commitOutputDraft(for: .height)
        XCTAssertEqual(portraitDraft.outputWidthDraft, "338")
        XCTAssertEqual(portraitDraft.outputHeightDraft, "600")
        XCTAssertFalse(portraitDraft.hasPendingCropDimensionDraft)
        portraitDraft.commitPendingDimensionDrafts()
        XCTAssertEqual(portraitDraft.outputWidthDraft, "338")
        XCTAssertEqual(portraitDraft.outputHeightDraft, "600")

        // 3) Overflow numeric draft safely clamps to 16384 before and after commit.
        landscapeDraft.outputWidthDraft = "9223372036854775807"
        XCTAssertEqual(landscapeDraft.committedOutputSize?.width, 16_384)
        landscapeDraft.commitPendingDimensionDrafts()
        XCTAssertEqual(landscapeDraft.outputWidthDraft, "16384")
    }
}
