import AppKit
import AnnotationKit
import CaptureKit
import ExportKit
@testable import HistoryKit
@testable import ShareKit
import SharedKit
import SQLite3
import XCTest
import SwiftUI
@testable import Capso

@MainActor
final class AnnotationEditorUploadTests: XCTestCase {
    func testEditorCaptureAndRecordingUploadsSuppressOnlyCancellationMessages() async {
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(CancellationError()))
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(URLError(.cancelled)))
        XCTAssertNil(CaptureCoordinator.uploadFailureMessage(ExportError.cancelled))
        let error = ShareError.unknown("Transfer failed")
        XCTAssertEqual(CaptureCoordinator.uploadFailureMessage(error), "Transfer failed")
        let message = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return CaptureCoordinator.uploadFailureMessage(error)
        }.value
        XCTAssertNil(message)
    }

    func testCaptureInFlightAndHistoryUseOneTransferAndCancelTogether() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { gate.finish(false); fixture.tearDown() }
        let history = fixture.history
        let coordinator = try XCTUnwrap(fixture.capture.shareCoordinator)
        history.shareCoordinator = coordinator
        let entry = try await savedEntry(in: fixture)
        let result = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        fixture.capture.performShareAfterCapture(result: result, entryID: entry.id, coord: coordinator)
        let quickAccess = history.uploadHandle(for: entry.id)
        let editor = EditorUploads(source: quickAccess)
        let activity = try XCTUnwrap(quickAccess.activity)
        try await waitUntil { gate.count == 1 && activity.progress != nil }
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let card = try XCTUnwrap(history.uploadActivity(for: entry.id))
        XCTAssertTrue(activity === card)
        XCTAssertTrue(editor.handle(edited: false).activity === card)
        XCTAssertNil(editor.handle(edited: true).activity)
        XCTAssertEqual(card.progress?.fraction, 0.3)
        // Both controls are clicked before either view has been refreshed.
        quickAccess.activity?.cancel()
        card.cancel()
        gate.finish(true)
        do { _ = try await activity.value(); XCTFail("Unexpected completion") }
        catch is CancellationError {}
        XCTAssertEqual(gate.count, 1)
        XCTAssertNil(history.uploads[entry.id])
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testHistoryFirstSharesProgressAndReplacementUsesANewTransfer() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { gate.finish(false); fixture.tearDown() }
        let history = fixture.history
        history.shareCoordinator = fixture.capture.shareCoordinator
        let entry = try await savedEntry(in: fixture)
        let original = history.uploadHandle(for: entry.id)
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let first = try XCTUnwrap(original.activity)
        let duplicate = original.start { _ in
            XCTFail("A second transfer started")
            throw CancellationError()
        }
        XCTAssertTrue(first === duplicate)
        try await waitUntil { gate.count == 1 && first.progress != nil }
        let replaced = await history.replaceImage(for: entry, with: try makeImage(width: 45), pixelScale: 1).value
        XCTAssertTrue(replaced)
        gate.finish(true)
        _ = try await first.value()
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
        history.startUpload(entry) { XCTFail("Unexpected failure: \($0)") }
        let second = try XCTUnwrap(history.uploads[entry.id])
        XCTAssertNil(original.activity)
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        _ = try await second.value()
        XCTAssertNotNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testSavedRevisionAndEditorDraftRetireOnlyTheInFlightOriginal() async throws {
        for draft in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            let entry = try await savedEntry(in: fixture)
            let source = history.uploadHandle(for: entry.id)
            let editor = EditorUploads(source: source)
            let originalCoordinator = ShareCoordinator(pasteboard: fixture.board, destination: destination, copiesLinkWhenUploadStarts: { true })
            history.shareCoordinator = originalCoordinator
            let capture = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
            fixture.capture.performShareAfterCapture(result: capture, entryID: entry.id, coord: originalCoordinator)
            let original = try XCTUnwrap(source.activity)
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            let replacement = ShareCoordinator(pasteboard: fixture.board, destination: destination)
            history.shareCoordinator = replacement
            let image = try makeImage(width: 45)
            let edited: UploadActivity
            if draft {
                let handle = editor.handle(edited: true)
                XCTAssertFalse(try XCTUnwrap(original.task).isCancelled)
                edited = handle.start { activity in
                    try await EditedImageUpload.upload(
                        image, pixelScale: 1, output: .init(format: .png, quality: 1),
                        using: replacement, progress: activity.report
                    )
                }
                XCTAssertTrue(edited === handle.start { _ in throw CancellationError() })
                XCTAssertTrue(edited === history.uploadActivity(for: entry))
            } else {
                let saved = await history.replaceImage(for: entry, with: image, pixelScale: 1).value
                XCTAssertTrue(saved)
                XCTAssertFalse(try XCTUnwrap(original.task).isCancelled)
                XCTAssertNil(history.uploadActivity(for: entry))
                history.startUpload(entry) { XCTFail("Unexpected error: \($0)") }
                edited = try XCTUnwrap(history.uploadActivity(for: entry))
            }
            XCTAssertTrue(try XCTUnwrap(original.task).isCancelled)
            try await destination.waitFor("second upload request") { destination.keys.count == 2 }
            destination.finish(1)
            let url = try await edited.value()
            destination.finish(0)
            do { _ = try await original.value(); XCTFail("Original was published") }
            catch is CancellationError {}
            try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty }
            XCTAssertEqual(destination.deleted, [destination.keys[0]])
            XCTAssertEqual(destination.keys.count, 2)
            XCTAssertEqual(url.lastPathComponent, destination.keys[1])
            XCTAssertEqual(fixture.board.string(forType: .string), url.absoluteString)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, draft ? nil : url.absoluteString)
        }
    }

    func testImageCommitSurvivesImmediateCancellationAndRespectsPreviousLinkChoice() async throws {
        for removeOld in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            history.shareCoordinator = fixture.capture.shareCoordinator
            var entry = try await savedEntry(in: fixture)
            entry.cloudURL = "https://example.invalid/previous.png"
            let activity = history.uploadHandle(for: entry.id).start { transfer in
                let link = try await history.uploadEntry(entry, deletePrevious: removeOld, progress: transfer.report)
                transfer.cancel()
                return link
            }
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            destination.finish(0)
            let link = try await activity.value()
            XCTAssertTrue(try XCTUnwrap(activity.task).isCancelled)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, link.absoluteString)
            XCTAssertEqual(fixture.board.string(forType: .string), link.absoluteString)
            XCTAssertEqual(destination.deleted, removeOld ? ["previous.png"] : [])
        }
    }

    func testFinishedImageSurvivesSuccessfulDraftAndRevisionUploads() async throws {
        for draft in [false, true] {
            let destination = DelayedUploadDestination()
            let fixture = try Fixture(destination: destination)
            defer { destination.releaseAll(); fixture.tearDown() }
            let history = fixture.history
            history.shareCoordinator = fixture.capture.shareCoordinator
            let entry = try await savedEntry(in: fixture)
            let editor = EditorUploads(source: history.uploadHandle(for: entry.id))
            history.startUpload(entry) { XCTFail("Unexpected error: \($0)") }
            let first = try XCTUnwrap(editor.source.activity)
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            destination.finish(0)
            let original = try await first.value()
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            let failed = editor.draft.start { _ in throw ShareError.notConfigured }
            _ = await failed.task?.value
            XCTAssertTrue(destination.deleted.isEmpty)
            XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            if draft {
                let task = editor.draft.start { _ in URL(string: "https://example.invalid/edited.png")! }
                _ = try await task.value()
                XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, original.absoluteString)
            } else {
                let saved = await history.replaceImage(for: entry, with: try makeImage(width: 45), pixelScale: 1).value
                XCTAssertTrue(saved)
                let edited = try XCTUnwrap(fixture.store.fetchAll().first)
                XCTAssertNil(edited.cloudURL)
                XCTAssertFalse(history.hasOlderLink(edited))
                XCTAssertTrue(destination.deleted.isEmpty)
                history.startUpload(edited) { XCTFail("Unexpected error: \($0)") }
                let task = try XCTUnwrap(history.uploadActivity(for: entry))
                try await destination.waitFor("second upload request") { destination.keys.count == 2 }
                destination.finish(1)
                let link = try await task.value()
                XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, link.absoluteString)
            }
            XCTAssertTrue(destination.deleted.isEmpty)
        }
    }

    func testStoredVersionTakesPriorityOverAnIndependentDraft() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let id = UUID()
        let editor = EditorUploads(source: fixture.history.uploadHandle(for: id))
        let draft = editor.handle(edited: true).start { _ in
            try await Task.sleep(for: .seconds(2))
            throw CancellationError()
        }
        let original = editor.handle(edited: false).start { _ in
            try await Task.sleep(for: .seconds(2))
            throw CancellationError()
        }
        XCTAssertFalse(original === draft)
        XCTAssertTrue(fixture.history.uploadActivity(for: id) === original)
        fixture.history.uploadActivity(for: id)?.cancel()
        _ = await original.task?.value
        XCTAssertFalse(try XCTUnwrap(draft.task).isCancelled)
        XCTAssertTrue(fixture.history.uploadActivity(for: id) === draft)
        fixture.history.uploads.cancel(id)
        _ = await draft.task?.value
        XCTAssertNil(fixture.history.uploadActivity(for: id))
    }

    func testStagingCleanupOnlyReclaimsAbandonedTransferDirectories() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let staging = try UploadStaging(root: root)
        let active = staging.directory.appending(path: "export.mp4")
        let orphan = root.appending(path: UUID().uuidString + ".upload")
        let cache = root.appending(path: "history-exports")
        let unrelated = root.appending(path: "notes.upload")
        let source = root.appending(path: UUID().uuidString + ".mov")
        let alias = root.appending(path: UUID().uuidString + ".upload")
        for directory in [orphan, cache, unrelated] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data([1]).write(to: directory.appending(path: "export.mp4"))
        }
        try Data([2]).write(to: active)
        try Data([3]).write(to: source)
        try manager.createSymbolicLink(at: alias, withDestinationURL: cache)
        UploadStaging.removeAbandoned(in: root)
        XCTAssertFalse(manager.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: active), Data([2]))
        XCTAssertEqual(try Data(contentsOf: source), Data([3]))
        for directory in [cache, unrelated, alias] {
            XCTAssertEqual(try Data(contentsOf: directory.appending(path: "export.mp4")), Data([1]))
        }
        withExtendedLifetime(staging) {}
    }

    // MARK: - Editor windows

    func testCommandUUploadsOnceAndClosesTheEditor() async throws {
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        XCTAssertFalse(try pressCommandU(in: window))
        enableCloudShare()
        XCTAssertTrue(try pressCommandU(in: window))
        try await waitUntil { upload.count == 1 }
        try pressCommandU(in: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)
        XCTAssertEqual(closeCount, 0)

        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testFailedUploadKeepsEditorOpenAndCanBeRetried() async throws {
        enableCloudShare()
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        upload.finish(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(closeCount, 0)

        CloudShareAvailability.shared.update(with: nil)
        XCTAssertFalse(try pressCommandU(in: window))
        enableCloudShare()
        try pressCommandU(in: window)
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { closeCount == 1 }
    }

    func testEditsMadeDuringUploadKeepEditorOpen() async throws {
        enableCloudShare()
        let upload = PendingUpload()
        var closeCount = 0
        let window = try makeEditor(upload: upload) { closeCount += 1 }
        defer { window.orderOut(nil) }
        let document = try XCTUnwrap(window.document)

        try pressCommandU(in: window)
        try await waitUntil { upload.count == 1 }
        document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(closeCount, 0)
    }

    // MARK: - All-in-One

    func testAllInOneUploadsOnceAndStaysOpenUntilItSucceeds() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        XCTAssertTrue(session.isUploading)
        try sendCommandU()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(upload.count, 1)

        upload.finish(false)
        try await waitUntil { !session.isUploading }
        XCTAssertEqual(finished.count, 0)

        try sendCommandU()
        try await waitUntil { upload.count == 2 }
        upload.finish(true)
        try await waitUntil { finished.count == 1 }
    }

    func testAllInOneStaysOpenWhenEditedDuringUpload() async throws {
        let upload = PendingUpload()
        let (toolbar, finished) = try makeAllInOne(upload: upload)
        defer { toolbar.close() }
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)

        try sendCommandU()
        try await waitUntil { upload.count == 1 }
        session.document.addObject(ArrowObject(
            start: CGPoint(x: 5, y: 5), end: CGPoint(x: 80, y: 80),
            style: StrokeStyle(color: .blue, lineWidth: 6)
        ))
        upload.finish(true)
        try await waitUntil { !session.isUploading }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(finished.count, 0)
    }

    func testAllInOneUploadFinishingAfterCancelLeavesTheNextCaptureOpen() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        enableCloudShare(using: try XCTUnwrap(fixture.capture.shareCoordinator))
        let screen = try XCTUnwrap(NSScreen.main)
        let frozen = try makeImage(width: 800, height: 600)
        func show() {
            fixture.capture.showAllInOneToolbarForTesting(
                selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160), screen: screen, frozenImage: frozen
            )
        }
        func canvasIsOpen() -> Bool {
            NSApp.windows.contains { $0.isVisible && $0.level == .screenSaver + 1 }
        }
        defer { fixture.capture.dismissAllInOneForTesting() }

        show()
        try sendCommandU()
        try await waitUntil { gate.count == 1 }
        fixture.capture.dismissAllInOneForTesting()
        XCTAssertFalse(canvasIsOpen())
        show()
        gate.finish(true)
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL != nil }
        XCTAssertTrue(canvasIsOpen())

        try sendCommandU()
        try await waitUntil { gate.count == 2 }
        gate.finish(true)
        try await waitUntil { !canvasIsOpen() }
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 2 }
    }

    // MARK: - History

    func testQuickAccessRedactionAcrossAllEditorOutputs() async throws {
        enum Output: CaseIterable { case save, saveAs, copy, pin, drag, upload }
        for output in Output.allCases {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            history.settings.setExportLocation(fixture.store.storageDirectory)
            let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
            let id = history.saveCapture(result: source)
            let preview = fixture.capture.showQuickAccess(for: source, entryID: id, autoUpload: false, pasteboard: fixture.board)
            preview.onAnnotate?()
            let editor = try XCTUnwrap(fixture.capture.annotationWindow)
            defer { editor.close() }
            try await waitUntil { editor.isVisible }
            editor.savePanelPresentation = SavePanelPresentation(
                schedule: { $0() }, chooseURL: { _ in fixture.store.storageDirectory.appendingPathComponent("copy.png") }
            )
            editor.document.addObject(TextObject(text: "secret", origin: CGPoint(x: 10, y: 10), fontSize: 10))
            editor.document.addObject(PixelateObject(rect: CGRect(x: 0, y: 0, width: 85, height: 45)))
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: view.initialSourceImage, objects: editor.document.objects,
                expandsCanvas: true, includeAnnotations: view.includeAnnotations
            ))
            // Rendering alone (including drag preparation) must not publish anything.
            do {
                _ = try await history.agentCapture(id: id)
                XCTFail("Editor exposed the original")
            } catch {
                XCTAssertEqual(error, .editing)
            }
            switch output {
            case .save: await view.onSave(export)
            case .saveAs: view.onSaveAs(export)
            case .copy: view.onCopy(export)
            case .pin:
                view.onPin(export)
                fixture.capture.togglePinsVisibility()
            case .drag:
                view.onDragStarted(export)
                view.onDragEnded()
            case .upload:
                let success = await view.onUpload(export)
                XCTAssertTrue(success)
            }
            let current = try await history.agentCapture(id: id)
            XCTAssertEqual(current.imageURL.lastPathComponent, "annotated.png", String(describing: output))
            let rows = try fixture.store.fetchAll()
            XCTAssertEqual(rows.count, output == .upload ? 2 : 1)
            for row in rows {
                let capture = try await history.agentCapture(id: row.id)
                XCTAssertTrue(row.hasRedactions && row.hasAnnotations)
                XCTAssertTrue(capture.annotations.compactMap(\.text).isEmpty)
                let bytes = try Data(contentsOf: capture.imageURL)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: bytes))
                let hidden = try XCTUnwrap(bitmap.colorAt(x: 15, y: 15)?.usingColorSpace(.deviceRGB))
                let visible = try XCTUnwrap(bitmap.colorAt(x: 15, y: 70)?.usingColorSpace(.deviceRGB))
                XCTAssertLessThan(hidden.redComponent, 0.05)
                XCTAssertGreaterThan(visible.redComponent, 0.95)
                let json = capture.imageURL.deletingLastPathComponent().appendingPathComponent("annotations.json")
                XCTAssertFalse(try String(contentsOf: json, encoding: .utf8).contains("secret"))
            }
        }
    }

    private func openPreviewEditor(_ fixture: Fixture, entry: HistoryEntry) throws -> AnnotationEditorWindow {
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let preview = fixture.capture.showQuickAccess(for: source, entryID: entry.id, autoUpload: false, pasteboard: fixture.board)
        preview.onAnnotate?()
        return try XCTUnwrap(fixture.capture.annotationWindow)
    }

    func testHistoryOffDuringEditDoesNotExposeOriginal() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let history = fixture.history
        history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        history.settings.historyEnabled = false
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        XCTAssertEqual(try fixture.store.fetchAll().first?.agentState, .editing)
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: view.initialSourceImage, objects: [], includeAnnotations: view.includeAnnotations
        ))
        view.onDragStarted(export)
        view.onDragEnded()
        editor.requestClose()
        history.settings.historyEnabled = true
        do {
            _ = try await history.agentCapture(id: entry.id)
            XCTFail("Export while history was disabled restored the original")
        } catch {
            XCTAssertEqual(error, .editing)
        }
        let dir = fixture.store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
    }

    func testDeletedQuickAccessEntryOpensWithoutRecreatingHistory() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        try fixture.store.delete(id: entry.id)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: view.initialSourceImage, objects: [], includeAnnotations: view.includeAnnotations
        ))
        view.onDragStarted(export)
        view.onDragEnded()
        editor.requestClose()
        do {
            _ = try await fixture.history.agentCapture(id: entry.id)
            XCTFail("Deleted capture became readable")
        } catch {
            XCTAssertEqual(error, .notFound)
        }
        XCTAssertEqual(try fixture.store.count(), 0)
    }

    func testUploadsFromDeletedQuickAccessEntryStayPrivate() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        try fixture.store.delete(id: entry.id)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { editor.isVisible }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        editor.document.addObject(PixelateObject(rect: CGRect(x: 5, y: 5, width: 20, height: 20)))
        for count in 1...2 {
            if count == 2 { editor.document.undo() }
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: view.initialSourceImage, objects: editor.document.objects,
                includeAnnotations: view.includeAnnotations
            ))
            let uploaded = await view.onUpload(export)
            XCTAssertTrue(uploaded)
            try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == count }
        }
        let rows = try fixture.store.fetchAll()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter(\.hasRedactions).count, 1)
        for row in rows {
            XCTAssertNotEqual(row.id, entry.id)
            XCTAssertEqual(row.agentState, .unavailable)
            XCTAssertNil(row.annotationFileName)
            XCTAssertNotNil(fixture.history.loadFullImage(for: row))
            do {
                _ = try await fixture.history.agentCapture(id: row.id)
                XCTFail("Upload lost the deleted source's privacy restrictions")
            } catch {
                XCTAssertEqual(error, .unavailable)
            }
        }
    }

    func testQuickAccessRefusesEditorWhenEditingMarkerWriteFails() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let entry = try await savedEntry(in: fixture)
        let path = fixture.store.storageDirectory.appendingPathComponent("history.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER refuse_edit BEFORE UPDATE ON history_entries
            BEGIN SELECT RAISE(ABORT, 'write failed'); END
            """, nil, nil, nil), SQLITE_OK)
        let editor = try openPreviewEditor(fixture, entry: entry)
        defer { editor.close() }
        try await waitUntil { fixture.capture.annotationWindow == nil }
        XCTAssertFalse(editor.isVisible)
        XCTAssertEqual(try fixture.store.fetchAll().first?.agentState, .original)
    }

    func testDiscardRestoresOnlyEditsWithoutRedaction() async throws {
        for redact in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            let entry = try await savedEntry(in: fixture)
            let editor = try openPreviewEditor(fixture, entry: entry)
            try await waitUntil { editor.isVisible }
            let arrow = ArrowObject(start: .zero, end: CGPoint(x: 50, y: 50))
            editor.document.addObject(arrow)
            if redact {
                editor.document.addObject(PixelateObject(rect: CGRect(x: 5, y: 5, width: 20, height: 20)))
            }
            editor.confirmDiscard = { true }
            editor.requestClose()
            if redact {
                do {
                    _ = try await history.agentCapture(id: entry.id)
                    XCTFail("Discarded redaction exposed original")
                } catch {
                    XCTAssertEqual(error, .editing)
                }
            } else {
                let restored = try await history.agentCapture(id: entry.id)
                XCTAssertEqual(restored.imageURL.lastPathComponent, "capture.png")
                let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
                let export = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: makeImage(), objects: [arrow], includeAnnotations: true
                ))
                history.recordExport(export, for: edit)
                let next = try await history.agentCapture(id: entry.id)
                XCTAssertEqual(next.annotations.map(\.kind), [.arrow])
            }
        }
    }

    func testFlattenedRedactionsRejectArrowOnlyReedit() async throws {
        for mode in [RedactionMode.pixelate, .blur] {
            for insert in [true, false] {
                let fixture = try Fixture(destination: StubDestination(fails: false))
                defer { fixture.tearDown() }
                let history = fixture.history
                history.settings.aiAgentsEnabled = true
                let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
                let mask = PixelateObject(rect: CGRect(x: 5, y: 5, width: 35, height: 25), mode: mode)
                let first = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: source.image, objects: [mask], includeAnnotations: true
                ))
                if insert {
                    fixture.capture.recordEditorExport(first, from: source)
                    try await waitUntil { try fixture.store.fetchAll().first?.agentState == .annotated }
                } else {
                    let entry = try await savedEntry(in: fixture)
                    let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
                    let saved = await history.replaceImage(for: entry, with: first.renderedImage, pixelScale: 1,
                                                           edit: edit, snapshot: first.snapshot).value
                    XCTAssertTrue(saved)
                }
                let row = try XCTUnwrap(fixture.store.fetchAll().first)
                let initial = try await history.agentCapture(id: row.id)
                XCTAssertEqual(initial.annotations.map(\.kind), [.redaction])
                let flattened = try XCTUnwrap(history.loadFullImage(for: row))
                let arrow = ArrowObject(start: CGPoint(x: 50, y: 50), end: CGPoint(x: 75, y: 75))
                let next = try XCTUnwrap(AnnotationRenderer.export(
                    sourceImage: flattened, objects: [arrow], includeAnnotations: true
                ))
                let edit = try XCTUnwrap(history.beginAnnotationEdit(id: row.id, sourceRevision: row.sourceRevision))
                let saved = await history.replaceImage(for: row, with: next.renderedImage, pixelScale: 1,
                                                       edit: edit, snapshot: next.snapshot).value
                XCTAssertTrue(saved)
                do {
                    _ = try await history.agentCapture(id: row.id)
                    XCTFail("Exposed flattened \(mode), insert: \(insert)")
                } catch {
                    XCTAssertEqual(error, .unavailable)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: initial.imageURL.path))
            }
        }
    }

    func testReeditingMustKeepCropAndRedactionBeforeFlattening() async throws {
        for crop in [true, false] {
            let fixture = try Fixture(destination: StubDestination(fails: false))
            defer { fixture.tearDown() }
            let history = fixture.history
            history.settings.aiAgentsEnabled = true
            let entry = try await savedEntry(in: fixture)
            let source = try XCTUnwrap(history.loadFullImage(for: entry))
            let mask = PixelateObject(rect: CGRect(x: 0, y: 0, width: 20, height: 100))
            let first = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source, objects: crop ? [] : [mask],
                cropRect: crop ? CGRect(x: 20, y: 0, width: 80, height: 100) : nil, includeAnnotations: true
            ))
            let edit = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
            history.recordExport(first, for: edit)
            let capture = try await history.agentCapture(id: entry.id)
            XCTAssertEqual(capture.imageURL.lastPathComponent, "annotated.png")
            let next = try XCTUnwrap(history.beginAnnotationEdit(id: entry.id))
            let unsafe = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source, objects: [], includeAnnotations: true
            ))
            let saved = await history.replaceImage(for: entry, with: unsafe.renderedImage, pixelScale: 1,
                                                   edit: next, snapshot: unsafe.snapshot).value
            XCTAssertTrue(saved)
            let folder = capture.imageURL.deletingLastPathComponent()
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.imageURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("annotations.json").path))
            XCTAssertNotNil(history.loadFullImage(for: entry))
            do {
                _ = try await history.agentCapture(id: entry.id)
                XCTFail("Uncovered original pixels were published")
            } catch {
                XCTAssertEqual(error, .unavailable)
            }
        }
    }

    func testDirectEditorExportsStoreOnlyProcessedImagesAndKeepPriorMasks() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.settings.aiAgentsEnabled = true
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let sequence = HistoryExportSequence()
        let crop = CGRect(x: 20, y: 0, width: 80, height: 100)
        for rect in [crop, nil] {
            let export = try XCTUnwrap(AnnotationRenderer.export(
                sourceImage: source.image, objects: [], cropRect: rect, includeAnnotations: true
            ))
            fixture.capture.recordEditorExport(export, from: source, sequence: sequence)
        }
        try await waitUntil {
            let rows = try fixture.store.fetchAll()
            return rows.count == 2 && rows.allSatisfy { $0.agentState != .editing }
        }
        let rows = try fixture.store.fetchAll()
        let cropped = try XCTUnwrap(rows.first { $0.imageWidth == 80 })
        XCTAssertEqual(fixture.history.loadFullImage(for: cropped)?.width, 80)
        XCTAssertEqual(cropped.agentState, .annotated)
        let rejected = try XCTUnwrap(rows.first { $0.imageWidth == 100 })
        XCTAssertEqual(rejected.agentState, .unavailable)
        XCTAssertNil(rejected.annotationFileName)
        let dir = fixture.store.entriesDirectory.appendingPathComponent(rejected.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
    }

    func testDisabledAgentsDoNotAddExportsOrSidecars() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let result = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: result.image, objects: [PixelateObject(rect: CGRect(x: 0, y: 0, width: 20, height: 20))],
            includeAnnotations: true
        ))
        fixture.capture.recordEditorExport(export, from: result)
        let original = try await savedEntry(in: fixture)
        XCTAssertNil(fixture.history.beginAnnotationEdit(id: original.id))
        XCTAssertEqual(try fixture.store.count(), 1)
        let dir = fixture.store.entriesDirectory.appendingPathComponent(original.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["capture.png", "thumbnail.jpg"])
        fixture.history.settings.aiAgentsEnabled = true
        do {
            _ = try await fixture.history.agentCapture(id: original.id)
            XCTFail("Pre-activation capture became visible")
        } catch {
            XCTAssertEqual(error, .beforeActivation)
        }
    }

    func testUploadingAfterRepeatedDragsRetiresOnlyTheOlderStoredImage() async throws {
        let destination = DelayedUploadDestination()
        let f = try Fixture(destination: destination)
        defer { destination.releaseAll(); f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        h.shareCoordinator = f.capture.shareCoordinator
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                   pixelScale: 2, longCaptureSource: .subtitles)
        f.capture.openAnnotationEditor(source)
        let editor = try XCTUnwrap(f.capture.annotationWindow)
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        for width in [96, 78] {
            view.onDragStarted(AnnotationExport(renderedImage: try makeImage(width: width)))
            view.onDragEnded()
        }
        try await waitUntil { h.entries.first?.imageWidth == 78 }
        let row = try XCTUnwrap(h.entries.first)
        h.startUpload(row) { XCTFail("Unexpected upload failure \($0)") }
        let original = try XCTUnwrap(h.uploadActivity(for: row))
        try await destination.waitFor("original") { destination.keys.count == 1 }
        let masked = AnnotationExport(renderedImage: try makeImage(width: 40))
        let replacement = Task { await view.onUpload(masked) }
        try await destination.waitFor("draft") { h.uploads.draftActivity(row.id) != nil }
        let cancelled = try XCTUnwrap(original.task).isCancelled
        XCTAssertTrue(cancelled)
        destination.finish(0)
        try await destination.waitFor("replacement") { destination.keys.count == 2 }
        XCTAssertNil(f.board.string(forType: .string))
        XCTAssertNil(h.entry(id: row.id)?.cloudURL)
        destination.finish(1)
        let success = await replacement.value
        XCTAssertTrue(success)
        if cancelled { try await destination.waitFor("cleanup") { !destination.deleted.isEmpty } }
        XCTAssertEqual(destination.deleted, [destination.keys[0]])
        try await waitUntil { h.entry(id: row.id)?.imageWidth == 40 }
        let link = try XCTUnwrap(destination.publicURL(for: destination.keys[1]))
        XCTAssertEqual(h.entry(id: row.id)?.cloudURL, link.absoluteString)
        XCTAssertEqual(f.board.string(forType: .string), link.absoluteString)
        XCTAssertEqual(try f.store.count(), 1)
    }

    func testQueuedHistoryUploadKeepsTheSelectedPixels() async throws {
        let destination = DelayedUploadDestination()
        let f = try Fixture(destination: destination)
        defer { destination.releaseAll(); f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        let coordinator = try XCTUnwrap(f.capture.shareCoordinator)
        h.shareCoordinator = coordinator
        let row = try await savedEntry(in: f)
        h.loadEntries()
        let file = try XCTUnwrap(h.fullImageURL(for: row))
        let selected = try Data(contentsOf: file)
        let blocker = Task { try await coordinator.upload(file: file, contentType: "image/png") }
        try await destination.waitFor("blocked queue") { destination.keys.count == 1 }
        h.startUpload(row) { XCTFail("Unexpected failure: \($0)") }
        let queued = try XCTUnwrap(h.uploadActivity(for: row))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(destination.keys.count, 1)
        let replaced = await h.replaceImage(for: row, with: try makeImage(width: 42), pixelScale: 2).value
        XCTAssertTrue(replaced)
        XCTAssertNotEqual(try Data(contentsOf: file), selected)
        destination.finish(0)
        _ = try await blocker.value
        try await destination.waitFor("queued upload") { destination.keys.count == 2 }
        let sentFile = destination.files[1]
        XCTAssertEqual(try Data(contentsOf: sentFile), selected)
        destination.finish(1)
        _ = try await queued.value()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentFile.path))
        XCTAssertNil(try f.store.fetchEntry(id: row.id)?.cloudURL)
    }

    func testUploadCompletingDuringReplacementOnlyFollowsTheOriginalImage() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        let row = try await savedEntry(in: f)
        let directory = try XCTUnwrap(h.fullImageURL(for: row)).deletingLastPathComponent()
        let manager = FileManager.default
        let mode = try XCTUnwrap(manager.attributesOfItem(atPath: directory.path)[.posixPermissions])
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? manager.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path) }
        let original = "https://example.invalid/original"
        let revision = h.imageRevision(for: row.id)
        let failed = h.replaceImage(for: row, with: try makeImage(width: 55), pixelScale: 1)
        h.setCloudURL(id: row.id, url: original, imageRevision: revision)
        let saved = await failed.value
        XCTAssertFalse(saved)
        XCTAssertEqual(try f.store.fetchEntry(id: row.id)?.cloudURL, original)
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path)
        let newer = "https://example.invalid/newer"
        let success = h.replaceImage(for: row, with: try makeImage(width: 56), pixelScale: 1, cloudURL: newer)
        h.setCloudURL(id: row.id, url: original, imageRevision: revision)
        let replaced = await success.value
        XCTAssertTrue(replaced)
        XCTAssertEqual(try f.store.fetchEntry(id: row.id)?.cloudURL, newer)
        let last = h.replaceImage(for: row, with: try makeImage(width: 57), pixelScale: 1)
        try f.store.delete(id: row.id)
        h.setCloudURL(id: row.id, url: original, imageRevision: h.imageRevision(for: row.id))
        _ = await last.value
        XCTAssertNil(try f.store.fetchEntry(id: row.id))
    }

    func testDeferredFirstUploadCannotOverwriteALaterExportLink() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        let session = HistoryCoordinator.ImageEditSession(history: h)
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                   longCaptureSource: .subtitles)
        try await f.store.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER delay_link BEFORE UPDATE OF cloudURL ON history_entries
                BEGIN SELECT RAISE(ABORT, 'link unavailable'); END
                """)
        }
        session.saveLongCapture(source, cloudURL: URL(string: "https://example.invalid/original"))
        let inserted = await session.write?.value
        XCTAssertEqual(inserted, true)
        let row = try XCTUnwrap(h.entry(id: session.id))
        XCTAssertNil(row.cloudURL)
        try await f.store.dbQueue.write { try $0.execute(sql: "DROP TRIGGER delay_link") }
        let newURL = "https://example.invalid/edited"
        let saved = await h.replaceImage(for: row, with: try makeImage(width: 47), pixelScale: 1,
                                         cloudURL: newURL).value
        XCTAssertTrue(saved)
        h.loadEntries()
        XCTAssertEqual(try f.store.fetchEntry(id: session.id)?.cloudURL, newURL)
    }

    func testReopenedCardKeepsUnsavedEditorAndCardUntilDiscardConfirmed() async throws {
        try await checkSwitchingHistoryEditors(.failedSave)
    }

    func testReopenedCardRespectsFirstUncommittedTextBeforeSwitchingEditors() async throws {
        try await checkSwitchingHistoryEditors(.text)
    }

    func testReopenedCardRespectsUnappliedCropBeforeSwitchingEditors() async throws {
        try await checkSwitchingHistoryEditors(.crop)
    }

    private enum FirstEdit { case failedSave, text, crop }

    private func checkSwitchingHistoryEditors(_ edit: FirstEdit) async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.capture.closeAllQuickAccess(); f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        h.settings.quickAccessAutoClose = false
        let first = try await savedEntry(in: f)
        let source = CaptureResult(image: try makeImage(width: 68), mode: .area, captureRect: .zero)
        let id = h.saveCapture(result: source)
        try await waitUntil { h.entry(id: id) != nil }
        h.editEntry(first)
        func active() -> AnnotationEditorWindow? {
            NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible }
        }
        let editor = try XCTUnwrap(active())
        defer { active()?.close() }
        let image = try XCTUnwrap(h.fullImageURL(for: first))
        let bytes = try Data(contentsOf: image)
        let card = f.capture.showQuickAccess(for: source, entryID: id, autoUpload: false,
                                             pasteboard: f.board, historyRevision: 0)
        try await waitUntil { card.canFollowPointer }
        var confirmations = 0
        editor.confirmDiscard = { confirmations += 1; return confirmations == 2 }
        let crop = CGRect(x: 7, y: 8, width: 76, height: 67)
        switch edit {
        case .crop:
            let area = try await beginCrop(in: editor)
            let initial = area.cropRect
            XCTAssertTrue(editor.windowShouldClose(editor))
            area.onCropRectChanged?(crop)
            try await waitUntil { area.cropRect == crop }
            area.onCropRectChanged?(initial)
            try await waitUntil { area.cropRect == initial }
            XCTAssertTrue(editor.windowShouldClose(editor))
            XCTAssertEqual(confirmations, 0)
            area.onCropRectChanged?(crop)
            try await waitUntil { area.cropRect == crop }
            XCTAssertFalse(editor.document.hasUnsavedChanges)
        case .text:
            let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
            canvas.currentTool = .text
            try clickCanvas(canvas, in: editor)
            let text = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
            XCTAssertTrue(editor.windowShouldClose(editor))
            XCTAssertEqual(confirmations, 0)
            text.insertText("First label", replacementRange: NSRange(location: 0, length: 0))
            XCTAssertFalse(editor.document.hasUnsavedChanges)
        case .failedSave:
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            editor.document.addObject(ArrowObject(start: .zero, end: CGPoint(x: 32, y: 20)))
            try FileManager.default.removeItem(at: image)
            await view.onSave(AnnotationExport(renderedImage: try makeImage(width: 52)))
            try bytes.write(to: image)
            XCTAssertTrue(editor.isVisible)
        }
        card.onAnnotate?()
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(card.canFollowPointer)
        XCTAssertIdentical(active(), editor)
        switch edit {
        case .crop:
            XCTAssertEqual(editor.contentView?.firstSubview(of: CropAreaNSView.self)?.cropRect, crop)
            XCTAssertNil(editor.document.cropRect)
        case .text:
            let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
            XCTAssertTrue(canvas.isEditingText)
            XCTAssertEqual(canvas.firstSubview(of: NSTextView.self)?.string, "First label")
        case .failedSave:
            XCTAssertTrue(editor.document.hasUnsavedChanges)
        }
        XCTAssertTrue(f.capture.hasQuickAccess)
        guard active() === editor else { return }
        card.onAnnotate?()
        XCTAssertEqual(confirmations, 2)
        XCTAssertFalse(editor.isVisible)
        XCTAssertFalse(f.capture.hasQuickAccess)
        let next = try XCTUnwrap((active()?.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        XCTAssertEqual(next.initialSourceImage.width, 68)
        XCTAssertEqual(try Data(contentsOf: image), bytes)
    }

    private func beginCrop(in editor: AnnotationEditorWindow) async throws -> CropAreaNSView {
        let root = try XCTUnwrap(editor.contentView)
        root.layoutSubtreeIfNeeded()
        func fixedControls(_ view: NSView) -> [CGRect] {
            if view is NSScrollView { return [] }
            if view is FloatingTooltipAnchorView { return [view.convert(view.bounds, to: nil)] }
            return view.subviews.flatMap(fixedControls)
        }
        // The first fixed controls in the top row are presets, crop and beautify.
        func cropButton() -> CGRect? {
            let frames = fixedControls(root).filter { $0.size == CGSize(width: 30, height: 28) }
            guard let top = frames.map(\.midY).max() else { return nil }
            return frames.filter { abs($0.midY - top) < 1 }.sorted { $0.minX < $1.minX }.dropFirst().first
        }
        try await waitUntil { cropButton() != nil }
        let target = try XCTUnwrap(cropButton())
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: target.midX, y: target.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: editor.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try await waitUntil { root.firstSubview(of: CropAreaNSView.self) != nil }
        return try XCTUnwrap(root.firstSubview(of: CropAreaNSView.self))
    }

    func testCommandSaveIncludesTheFirstInlineTextAndKeepsItOnFailure() async throws {
        var exported: AnnotationExport?
        let editor = AnnotationEditorWindow(
            image: try makeImage(width: 600, height: 400),
            screenshotOutput: .init(format: .png, quality: 0.85), screenshotFilenameTemplate: "Screenshot",
            includeAnnotations: true, onSave: { exported = $0; return false },
            onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
        )
        defer { editor.close() }
        var offeredSaveAs = false
        editor.savePanelPresentation = SavePanelPresentation(
            schedule: { $0() }, chooseURL: { _ in offeredSaveAs = true; return nil }
        )
        editor.show()
        editor.contentView?.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        canvas.currentTool = .text
        try clickCanvas(canvas, in: editor)
        let text = try XCTUnwrap(canvas.firstSubview(of: NSTextView.self))
        text.insertText("Draft", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.performKeyEquivalent(with: try editorKey(1, "s", in: editor)))
        try await waitUntil { exported != nil || offeredSaveAs }
        XCTAssertFalse(offeredSaveAs)
        XCTAssertEqual(exported?.snapshot?.annotations.compactMap(\.text), ["Draft"])
        XCTAssertEqual(editor.document.objects.compactMap { ($0 as? TextObject)?.text }, ["Draft"])
        XCTAssertTrue(editor.isVisible)
        exported = nil
        XCTAssertTrue(editor.performKeyEquivalent(with: try editorKey(1, "S", [.command, .shift], in: editor)))
        try await waitUntil { offeredSaveAs || exported != nil }
        XCTAssertTrue(offeredSaveAs)
        XCTAssertNil(exported)
        XCTAssertTrue(editor.isVisible)
        XCTAssertEqual(editor.document.objects.compactMap { ($0 as? TextObject)?.text }, ["Draft"])
    }

    func testSavingEditorRejectsCanvasChangesAndRestoresInputOnFailure() async throws {
        for succeeds in [false, true] {
            let gate = PendingUpload()
            let image = try makeImage(width: 400, height: 300)
            let editor = AnnotationEditorWindow(
                image: image, screenshotOutput: .init(format: .png, quality: 0.85),
                screenshotFilenameTemplate: "Screenshot", onSave: { _ in await gate.run() },
                onCopy: { _ in }, onPin: { _, _ in }, onClose: {}
            )
            defer { gate.finish(false); editor.close() }
            editor.show()
            editor.contentView?.layoutSubtreeIfNeeded()
            let canvas = try XCTUnwrap(editor.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let rect = RectangleObject(rect: CGRect(x: 100, y: 100, width: 50, height: 40))
            editor.document.addObject(rect)
            let save = Task { await view.onSave(AnnotationExport(renderedImage: image)) }
            try await waitUntil { gate.count == 1 }
            XCTAssertTrue(editor.isSaving)
            XCTAssertFalse(editor.requestClose())
            XCTAssertTrue(editor.performKeyEquivalent(with: try editorKey(2, "d", in: editor)))
            XCTAssertEqual(editor.document.objects.map(\.id), [rect.id])
            editor.sendEvent(try editorKey(6, "z", in: editor))
            XCTAssertEqual(editor.document.objects.map(\.id), [rect.id])
            canvas.keyDown(with: try editorKey(124, "\u{F703}", .function, in: editor))
            XCTAssertEqual((editor.document.objects.first as? RectangleObject)?.rect.minX, 100)
            canvas.keyDown(with: try editorKey(51, "\u{7F}", [], in: editor))
            XCTAssertEqual(editor.document.objects.map(\.id), [rect.id])
            canvas.currentTool = .counter
            try clickCanvas(canvas, in: editor)
            XCTAssertEqual(editor.document.objects.map(\.id), [rect.id])
            gate.finish(succeeds)
            await save.value
            XCTAssertFalse(editor.isSaving)
            XCTAssertEqual(editor.isVisible, !succeeds)
            if !succeeds {
                XCTAssertTrue(editor.performKeyEquivalent(with: try editorKey(2, "d", in: editor)))
                XCTAssertEqual(editor.document.objects.count, 2)
                editor.sendEvent(try editorKey(6, "z", in: editor))
                XCTAssertEqual(editor.document.objects.count, 1)
            }
        }
    }

    private func editorKey(
        _ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = .command, in window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code
        ))
    }

    private func clickCanvas(_ canvas: AnnotationCanvasNSView, in editor: AnnotationEditorWindow) throws {
        let point = canvas.convert(CGPoint(x: 20, y: 20), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: editor.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
        }
    }

    func testFailedAtomicWritePreservesReopenedCardAndItsLink() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.capture.closeAllQuickAccess(); f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = false
        h.settings.quickAccessAutoClose = false
        let row = try await savedEntry(in: f)
        h.loadEntries()
        let file = try XCTUnwrap(h.fullImageURL(for: row))
        let directory = file.deletingLastPathComponent()
        let bytes = try Data(contentsOf: file)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions])
        let revision = h.imageRevision(for: row.id)
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)
        let card = f.capture.showQuickAccess(for: source, entryID: row.id, autoUpload: false,
                                             pasteboard: f.board, historyRevision: revision)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path) }
        let saved = await h.replaceImage(for: row, with: try makeImage(width: 40), pixelScale: 1).value
        XCTAssertFalse(saved)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(h.imageRevision(for: row.id), revision)
        XCTAssertTrue(h.setCloudURL(id: row.id, url: "https://example.invalid/original", imageRevision: revision))
        card.onClose?()
        XCTAssertTrue(f.capture.canReopenQuickAccess)
        f.capture.reopenQuickAccess()
        let reopened = NSApp.windows.compactMap { $0 as? QuickAccessWindow }.first { $0.entryID == row.id && $0.isVisible }
        try XCTUnwrap(reopened).onAnnotate?()
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible })
        editor.close()
    }

    func testInitialHistoryFailureCanRetryButDeletingTheLongCaptureIsFinal() async throws {
        for upload in [false, true] {
            let f = try Fixture(destination: StubDestination(fails: false))
            defer { f.tearDown() }
            let h = f.history
            h.settings.aiAgentsEnabled = false
            let session = HistoryCoordinator.ImageEditSession(history: h)
            let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                       pixelScale: 2, longCaptureSource: .scrolling)
            let folder = f.store.entriesDirectory.appendingPathComponent(session.id.uuidString)
            if upload {
                try await f.store.dbQueue.write { db in
                    try db.execute(sql: """
                        CREATE TRIGGER block_insert BEFORE INSERT ON history_entries
                        BEGIN SELECT RAISE(ABORT, 'insert failed'); END
                        """)
                }
            } else {
                try Data([1]).write(to: folder)
            }
            session.saveLongCapture(source)
            let inserted = await session.write?.value
            XCTAssertEqual(inserted, false)
            XCTAssertEqual(try f.store.count(), 0)
            if upload {
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "No untracked original may remain")
                try await f.store.dbQueue.write { try $0.execute(sql: "DROP TRIGGER block_insert") }
            } else {
                XCTAssertEqual(try Data(contentsOf: folder), Data([1]))
                try FileManager.default.removeItem(at: folder)
            }
            let crop = try makeImage(width: 42)
            if upload {
                let published = await f.capture.uploadEditedImage(
                    crop, from: source, editor: nil, localLongCapture: session,
                    handle: h.uploadHandle(for: session.id).draft()
                )
                XCTAssertTrue(published)
            } else {
                session.saveLongCapture(CaptureResult(image: crop, mode: .area, captureRect: .zero,
                                                      pixelScale: 2, longCaptureSource: .scrolling))
            }
            let retried = await session.write?.value
            XCTAssertEqual(retried, true)
            guard let row = try f.store.fetchEntry(id: session.id) else {
                XCTFail("Missing capture after storage recovered")
                continue
            }
            XCTAssertEqual(row.imageWidth, 42)
            XCTAssertEqual(row.longCaptureSource, .scrolling)
            XCTAssertEqual(row.cloudURL != nil, upload)
            XCTAssertEqual(row.cloudURL, f.board.string(forType: .string))
            h.deleteEntry(row)
            session.saveLongCapture(source)
            let recreated = await session.write?.value
            XCTAssertEqual(recreated, false)
            XCTAssertEqual(try f.store.count(), 0)
        }
    }

    func testDirectSaveKeepsTheEditorAndRecordsOnlyAfterWritingTheFile() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let blocked = f.store.storageDirectory.appendingPathComponent("export")
        try Data([1]).write(to: blocked)
        f.history.settings.setExportLocation(blocked)
        f.history.settings.screenshotMonthlyFolders = false
        f.history.settings.aiAgentsEnabled = false
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                   longCaptureSource: .subtitles)
        f.capture.openAnnotationEditor(source)
        let editor = try XCTUnwrap(f.capture.annotationWindow)
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let output = AnnotationExport(renderedImage: try makeImage(width: 45))
        await view.onSave(output)
        XCTAssertTrue(editor.isVisible)
        XCTAssertIdentical(f.capture.annotationWindow, editor)
        XCTAssertEqual(try Data(contentsOf: blocked), Data([1]))
        try FileManager.default.removeItem(at: blocked)
        guard editor.isVisible else { return }
        let folder = f.store.storageDirectory.appendingPathComponent("ready")
        f.history.settings.setExportLocation(folder)
        await view.onSave(output)
        XCTAssertFalse(editor.isVisible)
        try await waitUntil { f.history.libraryCount == 1 }
        XCTAssertEqual(try f.store.fetchAll().first?.imageWidth, 45)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testHistoryEditorPublishesTheCurrentRevisionAndKeepsTheSameRow() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let h = f.history
        h.shareCoordinator = f.capture.shareCoordinator
        h.settings.aiAgentsEnabled = false
        let row = try await savedEntry(in: f)
        h.loadEntries()
        h.editEntry(row)
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible })
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let published = await view.onUpload(AnnotationExport(renderedImage: try makeImage(width: 42)))
        XCTAssertTrue(published)
        let link = try XCTUnwrap(f.board.string(forType: .string))
        let current = try XCTUnwrap(h.entry(id: row.id))
        XCTAssertEqual(current.imageWidth, 42)
        XCTAssertEqual(current.cloudURL, link)
        XCTAssertNotEqual(current.sourceRevision, row.sourceRevision)
        XCTAssertEqual(try f.store.fetchAll(), [current])
    }

    func testHistoryEditorCannotUploadOrSaveOverALaterLongCaptureExport() async throws {
        for queued in [false, true] {
            let destination = DelayedUploadDestination()
            let f = try Fixture(destination: destination)
            defer { destination.releaseAll(); f.tearDown() }
            let h = f.history
            h.shareCoordinator = f.capture.shareCoordinator
            h.settings.aiAgentsEnabled = false
            let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                       pixelScale: 2, longCaptureSource: .subtitles)
            f.capture.openAnnotationEditor(source)
            let direct = try XCTUnwrap(f.capture.annotationWindow)
            defer { if direct.isVisible { direct.close() } }
            let original = try XCTUnwrap((direct.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let export = AnnotationExport(renderedImage: source.image)
            original.onDragStarted(export)
            original.onDragEnded()
            try await waitUntil { h.libraryCount == 1 }
            let row = try XCTUnwrap(try f.store.fetchAll().first)
            h.editEntry(row)
            let second = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }
                .first { $0 !== direct && $0.isVisible })
            defer { if second.isVisible { second.close() } }
            let view = try XCTUnwrap((second.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let upload = Task { await view.onUpload(export) }
            try await destination.waitFor("history editor upload") { destination.keys.count == 1 }
            let crop = try makeImage(width: 36)
            if queued {
                let replacement = h.replaceImage(for: row, with: crop, pixelScale: 2)
                destination.finish(0)
                let saved = await replacement.value
                XCTAssertTrue(saved)
            } else {
                original.onDragStarted(AnnotationExport(renderedImage: crop))
                original.onDragEnded()
                try await waitUntil { h.entry(id: row.id)?.imageWidth == 36 }
                destination.finish(0)
            }
            let current = try XCTUnwrap(h.entry(id: row.id))
            let fullURL = try XCTUnwrap(h.fullImageURL(for: row))
            let thumbURL = try XCTUnwrap(h.thumbnailURL(for: row))
            let full = try Data(contentsOf: fullURL)
            let thumbnail = try Data(contentsOf: thumbURL)
            let published = await upload.value
            XCTAssertFalse(published)
            XCTAssertNil(f.board.string(forType: .string))
            if !published { try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty } }
            XCTAssertEqual(destination.deleted, destination.keys)
            let revision = h.imageRevision(for: row.id)
            await view.onSave(export)
            XCTAssertTrue(second.isVisible)
            XCTAssertEqual(h.imageRevision(for: row.id), revision)
            XCTAssertEqual(try f.store.fetchAll(), [current])
            XCTAssertEqual(h.loadFullImage(for: row)?.width, 36)
            XCTAssertEqual(try Data(contentsOf: fullURL), full)
            XCTAssertEqual(try Data(contentsOf: thumbURL), thumbnail)
        }
    }

    func testPinnedHistoryEditSavesNewFilesWithoutReplacingAnExternalEdit() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.capture.closeAllQuickAccess(); f.tearDown() }
        let output = f.store.storageDirectory.appendingPathComponent("Export")
        let settings = f.history.settings
        settings.aiAgentsEnabled = false
        settings.screenshotMonthlyFolders = false
        settings.screenshotOutputFormat = .png
        settings.screenshotFilenameTemplate = "Screenshot"
        settings.quickAccessAutoClose = false
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        settings.setExportLocation(output)
        let oldFile = output.appendingPathComponent("Screenshot.png")
        let external = Data("changed outside Capso".utf8)
        try external.write(to: oldFile)
        let row = try await savedEntry(in: f)
        f.history.loadEntries()
        let image = try XCTUnwrap(f.history.loadFullImage(for: row))
        let source = CaptureResult(image: image, mode: .area, captureRect: .zero, timestamp: row.createdAt)
        let card = f.capture.showQuickAccess(for: source, entryID: row.id, autoUpload: false, pasteboard: f.board,
                                             historyRevision: 0)
        card.onAnnotate?()
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible })
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        view.onPin(AnnotationExport(renderedImage: try makeImage(width: 34)))
        let pin = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotWindow }.first { $0.isVisible })
        defer { pin.close() }
        let menu = try XCTUnwrap(pin.contentView?.menu)
        let save = try XCTUnwrap(menu.items.firstIndex { $0.action == NSSelectorFromString("saveImage") })
        menu.performActionForItem(at: save)
        menu.performActionForItem(at: save)
        XCTAssertEqual(try Data(contentsOf: oldFile), external)
        let files = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 3)
        for file in files where file.lastPathComponent != oldFile.lastPathComponent {
            XCTAssertEqual(NSImage(contentsOf: file)?.representations.first?.pixelsWide, 34)
        }
    }

    func testAgentAttachmentFailureRetiresOriginalImageAndAllowsSafeRetry() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.capture.closeAllQuickAccess(); f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = true
        h.settings.quickAccessAutoClose = false
        let row = try await savedEntry(in: f)
        h.loadEntries()
        let thumb = try XCTUnwrap(h.thumbnailURL(for: row))
        let original = try Data(contentsOf: thumb)
        let drag = try XCTUnwrap(h.dragFileURL(for: row))
        let image = try XCTUnwrap(h.loadFullImage(for: row))
        let source = CaptureResult(image: image, mode: .area, captureRect: .zero)
        _ = f.capture.showQuickAccess(for: source, entryID: row.id, autoUpload: false, pasteboard: f.board)
        XCTAssertTrue(f.capture.hasQuickAccess)
        let attachments = thumb.deletingLastPathComponent().appendingPathComponent("annotations.json")
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: false)
        try Data([1]).write(to: attachments.appendingPathComponent("block"))
        h.editEntry(row)
        func visibleEditor() -> AnnotationEditorWindow? {
            NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible }
        }
        try await waitUntil { visibleEditor() != nil }
        let editor = try XCTUnwrap(visibleEditor())
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: view.initialSourceImage, objects: [PixelateObject(rect: CGRect(x: 0, y: 0, width: 20, height: 20))],
            cropRect: CGRect(x: 0, y: 0, width: 42, height: 80), includeAnnotations: view.includeAnnotations
        ))
        await view.onSave(export)
        XCTAssertTrue(editor.isVisible)
        let committed = try XCTUnwrap(try f.store.fetchAll().first)
        XCTAssertEqual(committed.imageWidth, 42)
        XCTAssertEqual(h.entry(id: row.id), committed)
        XCTAssertEqual(h.loadFullImage(for: row)?.width, 42)
        XCTAssertNotEqual(try Data(contentsOf: thumb), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: drag.path))
        XCTAssertFalse(f.capture.hasQuickAccess)
        XCTAssertFalse(f.capture.canReopenQuickAccess)
        do {
            _ = try await h.agentCapture(id: row.id)
            XCTFail("A partial save exposed the original image")
        } catch { XCTAssertTrue(error == .editing || error == .unavailable) }
        try FileManager.default.removeItem(at: attachments)
        await view.onSave(export)
        XCTAssertFalse(editor.isVisible)
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [row.id])
        XCTAssertEqual(h.entry(id: row.id)?.imageWidth, 42)
        XCTAssertEqual(h.entry(id: row.id)?.agentState, .unavailable)
    }

    func testDeletingOrReplacingDraggedLongCaptureRejectsLateUpload() async throws {
        enum Change: CaseIterable { case delete, batch, clear, replaced, replacing }
        for change in Change.allCases {
            let destination = DelayedUploadDestination()
            let f = try Fixture(destination: destination)
            defer { destination.releaseAll(); f.tearDown() }
            let h = f.history
            h.settings.aiAgentsEnabled = false
            let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero,
                                       pixelScale: 2, longCaptureSource: .subtitles)
            f.capture.openAnnotationEditor(source)
            let editor = try XCTUnwrap(f.capture.annotationWindow)
            defer { if editor.isVisible { editor.close() } }
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            let export = AnnotationExport(renderedImage: source.image)
            view.onDragStarted(export)
            view.onDragEnded()
            try await waitUntil { h.libraryCount == 1 }
            let row = try XCTUnwrap(try f.store.fetchAll().first)
            let upload = Task { await view.onUpload(export) }
            try await destination.waitFor("long capture upload") { destination.keys.count == 1 }
            XCTAssertNotNil(h.uploadActivity(for: row))
            switch change {
            case .delete: h.deleteEntry(row)
            case .batch:
                h.saveCapture(result: source)
                try await waitUntil { h.libraryCount == 2 }
                h.deleteEntries(try f.store.fetchAll())
            case .clear: h.clearAll()
            case .replaced, .replacing:
                let replacement = h.replaceImage(for: row, with: try makeImage(width: 42), pixelScale: 2,
                                                  cloudURL: "https://example.invalid/redacted.png")
                if change == .replacing { destination.finish(0) }
                let saved = await replacement.value
                XCTAssertTrue(saved)
            }
            let expected = try f.store.fetchAll()
            let original = try h.fullImageURL(for: row).map { try Data(contentsOf: $0) }
            let thumbnail = try h.thumbnailURL(for: row).map { try Data(contentsOf: $0) }
            if change != .replacing { destination.finish(0) }
            let published = await upload.value
            XCTAssertFalse(published, "\(change)")
            XCTAssertNil(f.board.string(forType: .string))
            if !published { try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty } }
            XCTAssertEqual(destination.deleted, destination.keys)
            XCTAssertEqual(try f.store.fetchAll(), expected)
            XCTAssertEqual(try h.fullImageURL(for: row).map { try Data(contentsOf: $0) }, original)
            XCTAssertEqual(try h.thumbnailURL(for: row).map { try Data(contentsOf: $0) }, thumbnail)
            if change == .delete {
                let previous = Set(NSApp.windows.compactMap { $0 as? ToastWindow })
                f.capture.shareCoordinator = ShareCoordinator(pasteboard: f.board, destination: StubDestination(fails: false))
                let retried = await view.onUpload(export)
                XCTAssertFalse(retried)
                XCTAssertTrue(NSApp.windows.compactMap { $0 as? ToastWindow }.contains { !previous.contains($0) && $0.isVisible })
                XCTAssertNil(f.board.string(forType: .string))
            }
        }
    }

    func testQueuedLongCaptureExportCannotUndoAnotherEditorsSave() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let h = f.history
        let session = HistoryCoordinator.ImageEditSession(history: h)
        let source = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero, longCaptureSource: .subtitles)
        session.saveLongCapture(source)
        _ = await session.write?.value
        let crop = CaptureResult(image: try makeImage(width: 77), mode: .area, captureRect: .zero, longCaptureSource: .subtitles)
        session.saveLongCapture(crop)
        _ = await session.write?.value
        let row = try XCTUnwrap(h.entry(id: session.id))
        XCTAssertEqual(row.imageWidth, 77)
        let replacement = h.replaceImage(for: row, with: try makeImage(width: 42), pixelScale: 2)
        session.saveLongCapture(source)
        let saved = await replacement.value
        XCTAssertTrue(saved)
        let queued = await session.write?.value
        XCTAssertEqual(queued, false)
        XCTAssertEqual(h.entry(id: row.id)?.imageWidth, 42)
        XCTAssertEqual(h.loadFullImage(for: row)?.width, 42)
    }

    func testTurningAgentsOffBeforeLongCaptureExportKeepsOnePrivateLocalCopy() async throws {
        let f = try Fixture(destination: StubDestination(fails: false))
        defer { f.tearDown() }
        let h = f.history
        h.settings.aiAgentsEnabled = true
        let source = CaptureResult(image: try makeImage(), mode: .scrolling, captureRect: .zero,
                                   appName: "Player", pixelScale: 2, longCaptureSource: .scrolling)
        f.capture.openAnnotationEditor(source)
        let editor = try XCTUnwrap(f.capture.annotationWindow)
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        XCTAssertTrue(view.includeAnnotations)
        h.settings.aiAgentsEnabled = false
        let export = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: source.image, objects: [], includeAnnotations: view.includeAnnotations
        ))
        view.onDragStarted(export)
        view.onDragEnded()
        try await waitUntil { h.libraryCount == 1 }
        let first = try XCTUnwrap(try f.store.fetchAll().first)
        h.settings.aiAgentsEnabled = true
        let crop = try XCTUnwrap(AnnotationRenderer.export(
            sourceImage: source.image, objects: [], cropRect: CGRect(x: 0, y: 0, width: 42, height: 60),
            includeAnnotations: view.includeAnnotations
        ))
        view.onCopy(crop)
        try await waitUntil { h.entry(id: first.id)?.imageWidth == 42 }
        let rows = try f.store.fetchAll()
        XCTAssertEqual(rows.map(\.id), [first.id])
        XCTAssertEqual(rows.first?.longCaptureSource, .scrolling)
        XCTAssertEqual(try XCTUnwrap(rows.first).createdAt.timeIntervalSince(source.timestamp), 0, accuracy: 0.001)
        XCTAssertEqual(rows.first?.sourceAppName, source.appName)
        XCTAssertEqual(rows.first?.agentState, .unavailable)
        let url = try XCTUnwrap(h.fullImageURL(for: first))
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2, accuracy: 0.01)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(),
                       ["capture.png", "thumbnail.jpg"])
        do {
            _ = try await h.agentCapture(id: first.id)
            XCTFail("Re-enabling Agent exposed a private capture")
        } catch { XCTAssertTrue(error == .beforeActivation || error == .unavailable) }
    }

    func testLongCaptureDragThenCopyOrUploadUpdatesOneLocalRow() async throws {
        for origin in [LongCaptureSource.subtitles, .scrolling] {
            let f = try Fixture(destination: StubDestination(fails: false))
            defer { f.tearDown() }
            f.history.settings.aiAgentsEnabled = false
            let source = CaptureResult(
                image: try makeImage(), mode: origin == .scrolling ? .scrolling : .area, captureRect: .zero,
                appName: "Player", timestamp: Date(timeIntervalSince1970: 1_770_000_000), pixelScale: 2,
                longCaptureSource: origin
            )
            f.capture.openAnnotationEditor(source)
            let editor = try XCTUnwrap(f.capture.annotationWindow)
            defer { if editor.isVisible { editor.close() } }
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            view.onDragStarted(AnnotationExport(renderedImage: source.image))
            view.onDragEnded()
            let latest = AnnotationExport(renderedImage: try makeImage(width: 40))
            if origin == .scrolling {
                let uploaded = await view.onUpload(latest)
                XCTAssertTrue(uploaded)
            } else {
                view.onCopy(latest)
            }
            try await waitUntil {
                try f.store.fetchAll().contains { $0.imageWidth == 40 && (origin == .subtitles || $0.cloudURL != nil) }
            }
            let rows = try f.store.fetchAll()
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.longCaptureSource, origin)
            XCTAssertEqual(row.createdAt, source.timestamp)
            XCTAssertEqual(row.sourceAppName, source.appName)
            XCTAssertNil(row.annotationFileName)
            XCTAssertEqual(row.agentState, .unavailable)
            let url = try XCTUnwrap(f.history.fullImageURL(for: row))
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2, accuracy: 0.01)
            XCTAssertEqual(f.history.loadFullImage(for: row)?.width, 40)
            let files = try FileManager.default.contentsOfDirectory(atPath: f.store.entriesDirectory.path)
            XCTAssertEqual(files, [row.id.uuidString])
        }
    }

    func testUploadedEditGetsItsOwnHistoryEntryWithTheLink() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero, appName: "App")
        let originalID = fixture.history.saveCapture(result: original)

        let uploaded = await fixture.capture.uploadEditedImage(try makeImage(width: 40), from: original, editor: nil)

        XCTAssertTrue(uploaded)
        try await waitUntil { try fixture.store.fetchAll().filter { $0.cloudURL != nil }.count == 1 }
        try await waitUntil { try fixture.store.fetchAll().count == 2 }
        let entries = try fixture.store.fetchAll()
        XCTAssertNil(entries.first { $0.id == originalID }?.cloudURL)
        XCTAssertEqual(entries.first { $0.id != originalID }?.imageWidth, 40)
    }

    func testFailedOrOfflineUploadAddsNothingToHistory() async throws {
        for offline in [false, true] {
            let fixture = try Fixture(destination: StubDestination(fails: true), offline: offline)
            defer { fixture.tearDown() }
            let original = CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero)

            let uploaded = await fixture.capture.uploadEditedImage(original.image, from: original, editor: nil)

            XCTAssertFalse(uploaded)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(try fixture.store.fetchAll().isEmpty)
        }
    }

    func testReplacingAHistoryImageStoresTheLinkToTheNewImage() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        let entry = try XCTUnwrap(try fixture.store.fetchAll().first)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        )
        try await waitUntil { try fixture.store.fetchAll().first?.cloudURL == "https://example.com/new.png" }
        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 40)

        fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1)
        try await waitUntil { try fixture.store.fetchAll().first?.imageWidth == 50 }
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testReplacingAHistoryImageReportsFailureAndSurvivesAMissingThumbnail() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)
        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.thumbnailURL(for: entry)))

        let saved = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/a.png"
        ).value
        XCTAssertTrue(saved)
        XCTAssertNotNil(fixture.history.thumbnailURL(for: entry))
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")

        try FileManager.default.removeItem(at: try XCTUnwrap(fixture.history.fullImageURL(for: entry)))
        let savedWithoutFile = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 50), pixelScale: 1, cloudURL: "https://example.com/b.png"
        ).value
        XCTAssertFalse(savedWithoutFile)
        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/a.png")
    }

    func testLastOfSeveralReplacementsWins() async throws {
        let fixture = try Fixture(destination: StubDestination(fails: false))
        defer { fixture.tearDown() }
        let entry = try await savedEntry(in: fixture)

        fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 3000), pixelScale: 1, cloudURL: "https://example.com/a.png"
        )
        _ = await fixture.history.replaceImage(for: entry, with: try makeImage(width: 50), pixelScale: 1).value

        XCTAssertEqual(try fixture.store.fetchAll().first?.imageWidth, 50)
        XCTAssertNil(try fixture.store.fetchAll().first?.cloudURL)
    }

    func testUploadOfTheOldImageDoesNotLinkToItsReplacement() async throws {
        let gate = PendingUpload()
        let fixture = try Fixture(destination: StubDestination(fails: false, gate: gate))
        defer { fixture.tearDown() }
        fixture.history.shareCoordinator = fixture.capture.shareCoordinator
        let entry = try await savedEntry(in: fixture)

        let upload = Task { try await fixture.history.uploadEntry(entry) }
        try await waitUntil { gate.count == 1 }
        _ = await fixture.history.replaceImage(
            for: entry, with: try makeImage(width: 40), pixelScale: 1, cloudURL: "https://example.com/new.png"
        ).value
        gate.finish(true)
        _ = try await upload.value

        XCTAssertEqual(try fixture.store.fetchAll().first?.cloudURL, "https://example.com/new.png")
    }

    // MARK: - Helpers

    private func savedEntry(in fixture: Fixture) async throws -> HistoryEntry {
        fixture.history.saveCapture(result: CaptureResult(image: try makeImage(), mode: .area, captureRect: .zero))
        try await waitUntil { try fixture.store.fetchAll().count == 1 }
        return try XCTUnwrap(try fixture.store.fetchAll().first)
    }

    private func enableCloudShare(
        using coordinator: ShareCoordinator = ShareCoordinator(destination: StubDestination(fails: false))
    ) {
        CloudShareAvailability.shared.update(with: coordinator)
        addTeardownBlock { @MainActor in CloudShareAvailability.shared.update(with: nil) }
    }

    private func makeEditor(upload: PendingUpload, onClose: @escaping () -> Void) throws -> AnnotationEditorWindow {
        let window = AnnotationEditorWindow(
            image: try makeImage(),
            screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.85),
            screenshotFilenameTemplate: "Screenshot",
            onSave: { _ in true }, onCopy: { _ in }, onPin: { _, _ in },
            onUpload: { _ in await upload.run() },
            onClose: onClose
        )
        window.show()
        return window
    }

    private func makeAllInOne(
        upload: PendingUpload
    ) throws -> (toolbar: CaptureAllInOneToolbarWindow, finished: Counter) {
        enableCloudShare()
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 300, width: 240, height: 160),
            screen: try XCTUnwrap(NSScreen.main),
            presets: [.freeform], activePreset: .freeform,
            frozenImage: try makeImage(width: 800, height: 600)
        )
        let finished = Counter()
        toolbar.onUploadRendered = { _, _ in await upload.run() }
        toolbar.onUploadFinished = { finished.count += 1 }
        toolbar.show()
        return (toolbar, finished)
    }

    @discardableResult
    private func pressCommandU(in window: NSWindow) throws -> Bool {
        window.contentView?.layoutSubtreeIfNeeded()
        return window.performKeyEquivalent(with: try commandU(windowNumber: window.windowNumber))
    }

    private func sendCommandU() throws {
        NSApp.sendEvent(try commandU(windowNumber: NSApp.keyWindow?.windowNumber ?? 0))
    }

    private func commandU(windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
            context: nil, characters: "u", charactersIgnoringModifiers: "u", isARepeat: false, keyCode: 32
        ))
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<150 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out")
    }

    private func makeImage(width: Int = 100, height: Int = 100) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

@MainActor
private final class Counter {
    var count = 0
}

@MainActor
private final class PendingUpload {
    private(set) var count = 0
    private var continuation: CheckedContinuation<Bool, Never>?

    func run() async -> Bool {
        count += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ success: Bool) {
        continuation?.resume(returning: success)
        continuation = nil
    }
}

@MainActor
private struct Fixture {
    let store: HistoryStore
    let history: HistoryCoordinator
    let capture: CaptureCoordinator
    private let directory: URL
    private let suite: String
    let board: NSPasteboard

    init(destination: any ShareDestination, offline: Bool = false) throws {
        suite = "AnnotationEditorUploadTests.\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.historyEnabled = true
        let policy = NetworkPolicy(isOffline: offline)
        store = try HistoryStore(directory: directory)
        history = HistoryCoordinator(settings: settings, store: store, networkPolicy: policy)
        capture = CaptureCoordinator(settings: settings, networkPolicy: policy)
        capture.historyCoordinator = history
        board = .withUniqueName()
        capture.editorPasteboard = board
        capture.shareCoordinator = ShareCoordinator(pasteboard: board, destination: destination, networkPolicy: policy)
    }

    func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        XCTAssertNoThrow(try store.dbQueue.close())
        try? FileManager.default.removeItem(at: directory)
        board.releaseGlobally()
    }
}

private struct StubDestination: ShareDestination {
    let fails: Bool
    var gate: PendingUpload?

    func publicURL(for key: String) -> URL? {
        URL(string: "https://example.com")!.appendingPathComponent(key)
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        events.report(sent: 30, total: 100)
        _ = await gate?.run()
        if fails { throw ShareError.invalidCredentials }
        return try XCTUnwrap(publicURL(for: key))
    }

    func delete(key: String) async throws {}
    func validateConfig() async throws {}
}
