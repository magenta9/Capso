import AppKit
import CaptureKit
import HistoryKit
import PDFKit
import Quartz
import SharedKit
@testable import ShareKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class HistoryBrowserTests: XCTestCase {
    private final class Clock {
        var calendar: Calendar
        var now: Date

        init() {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
            self.calendar = calendar
            now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23, minute: 59))!
        }
    }

    private struct Fixture {
        let store: HistoryStore
        let history: HistoryCoordinator
        let defaults: UserDefaults
        let clock: Clock

        @discardableResult
        func add(
            _ minutesAgo: Int = 0, agent: String? = nil, linked: Bool = false,
            marked: Bool = false, mode: HistoryCaptureMode = .area, name: String = "Canvas"
        ) throws -> HistoryEntry {
            let date = clock.calendar.date(byAdding: .minute, value: -minutesAgo, to: clock.now)!
            let row = HistoryEntry(
                createdAt: date, captureMode: mode, imageWidth: 1440, imageHeight: 900,
                sourceAppName: name, thumbnailFileName: "thumbnail.png", fullImageFileName: "capture.png",
                fileSize: 125000, cloudURL: linked ? "https://example.invalid/capture" : nil,
                agentName: agent, agentHistoryStart: date
            )
            let folder = store.entriesDirectory.appendingPathComponent(row.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
            let image = try XCTUnwrap(context.makeImage())
            let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
            try data.write(to: folder.appendingPathComponent(row.fullImageFileName))
            try data.write(to: folder.appendingPathComponent(row.thumbnailFileName))
            if marked {
                let rect = CGRect(x: 2, y: 3, width: 10, height: 8)
                try store.insert(row, exporting: AnnotationSnapshot(
                    annotatedImage: image, annotations: [.init(kind: .redaction, bounds: rect)],
                    crop: nil, canvasOffset: .zero, hiddenRegions: [rect], masks: [rect]
                ))
            } else {
                try store.insert(row)
            }
            return row
        }
    }

    private func fixture() throws -> Fixture {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let clock = Clock()
        let store = try HistoryStore(directory: directory)
        let history = HistoryCoordinator(
            settings: AppSettings(defaults: defaults), store: store, now: { clock.now },
            calendar: { clock.calendar }
        )
        return Fixture(store: store, history: history, defaults: defaults, clock: clock)
    }

    func testClearHistoryDefaultsToCancelAndCountsTheEntireLibrary() throws {
        let f = try fixture()
        let h = f.history
        try f.add(agent: "Atlas")
        try f.add(1, mode: .window)
        try f.add(2, mode: .fullscreen)
        try f.add(3, mode: .recording)
        try f.add(4, mode: .gif)
        try f.add(5, mode: .pdfPage)
        try f.store.createCollection(HistoryCollection(title: "Review"))
        h.loadEntries()
        XCTAssertEqual(h.clearSummary, .init(screenshots: 3, recordings: 2, collections: 1, filtered: false))
        let unfiltered = HistoryView.clearHistoryAlert(h.clearSummary)
        let warning = String(localized: "This includes items not currently shown.")
        XCTAssertFalse(unfiltered.informativeText.contains(warning))
        h.filterState.source = .agent("Atlas")
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.clearSummary, .init(screenshots: 3, recordings: 2, collections: 1, filtered: true))
        let alert = HistoryView.clearHistoryAlert(h.clearSummary)
        XCTAssertTrue(alert.informativeText.contains(warning))
        XCTAssertTrue(alert.informativeText.hasPrefix(unfiltered.informativeText))
        XCTAssertTrue(alert.window.defaultButtonCell === alert.buttons.first?.cell)
        XCTAssertEqual(alert.buttons.first?.title, String(localized: "Cancel"))
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertEqual(alert.buttons.last?.hasDestructiveAction, true)
        XCTAssertFalse(alert.window.isVisible)
        h.filterState = HistoryFilterState()
        h.setFilter(.collections)
        XCTAssertTrue(h.clearSummary.filtered)
        XCTAssertEqual(try f.store.fetchAll().count, 5)
    }

    func testClearingHistoryDiscardsPendingScreenshotsAndAcceptsLaterCaptures() async throws {
        let f = try fixture()
        let h = f.history
        h.settings.aiAgentsEnabled = true
        let original = try f.add()
        let image = try XCTUnwrap(h.loadFullImage(for: original))
        let capture = CaptureResult(image: image, mode: .area, captureRect: .zero)
        // The encoder must return to the main actor for the pending edit before inserting.
        let pending = h.saveCapture(result: capture)
        h.clearAll()

        // Agent writes commit in request order, so the older encoder has finished by now.
        let next = await h.saveAgentWindow(capture, agentName: "Atlas")
        let saved = try XCTUnwrap(next)
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [saved])
        XCTAssertEqual(h.entries.map(\.id), [saved])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: f.store.entriesDirectory.appendingPathComponent(pending.uuidString).path
        ))
    }

    func testClearingHistoryDiscardsAnInFlightRecordingAndPreservesItsSource() async throws {
        let f = try fixture()
        let movie = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 0.1)
        defer { try? FileManager.default.removeItem(at: movie) }
        let id = UUID()
        let task = try XCTUnwrap(f.history.enqueueRecording(
            url: movie, mode: .recording, entryID: id, cursorTelemetryURL: nil, cameraVideoURL: nil,
            info: nil, agentSource: nil
        ))
        f.history.clearAll()
        let saved = await task.value
        XCTAssertNil(saved)
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.store.entriesDirectory.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))
    }

    func testSelectedSourceRemainsVisibleWithZeroCaptures() throws {
        let f = try fixture()
        let agent = try f.add(agent: "Atlas")
        let h = f.history
        h.loadEntries()
        h.filterState.source = .agent("Atlas")
        h.deleteEntry(agent)
        let row = try XCTUnwrap(h.sourceOptions.last)
        XCTAssertEqual(row, .source(.agent("Atlas")))
        XCTAssertTrue(row.selected(in: h.filterState))
        XCTAssertEqual(row.count(in: h.filtered), 0)
        h.filterState.source = .me
        XCTAssertTrue(h.sourceOptions.contains(.source(.me)))
        h.filterState.source = .all
        XCTAssertTrue(h.sourceOptions.isEmpty)
    }

    func testSourceAndAnnotationVisibilityDependOnEntireTimeline() throws {
        let f = try fixture()
        let h = f.history
        try f.add()
        h.loadEntries()
        XCTAssertTrue(h.sourceOptions.isEmpty)
        XCTAssertEqual(h.statusOptions, [.status(.linked)])
        h.settings.aiAgentsEnabled = true
        h.refreshAgentAccess()
        XCTAssertEqual(h.statusOptions.count, 3)
        h.settings.aiAgentsEnabled = false
        h.refreshAgentAccess()
        try f.add(1, agent: "Atlas", marked: true)
        h.loadEntries()
        h.setFilter(.recordings)
        XCTAssertEqual(h.sourceOptions, [.source(.all), .source(.me), .source(.agent("Atlas"))])
        XCTAssertEqual(h.statusOptions, [.status(.linked)])
        XCTAssertEqual(h.sourceOptions.last?.count(in: h.filtered), 0)
        h.setFilter(.window)
        XCTAssertEqual(h.statusOptions.count, 3)
        h.filterState.status = .redacted
        XCTAssertTrue(h.showsAnnotationNote)
        XCTAssertTrue(h.showsNoMatches)
        h.setFilter(.screenshots)
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.entryCount(for: .recordings), 0)
        XCTAssertEqual(h.entryCount(for: .all), 1)
        h.filterState.status = .annotated
        XCTAssertTrue(h.showsAnnotationNote)
        h.filterState.status = .linked
        XCTAssertFalse(h.showsAnnotationNote)
    }

    func testChipsRemoveOnlyTheirOwnConditionAndClearRestoresTimeline() throws {
        let f = try fixture()
        let h = f.history
        h.loadEntries()
        XCTAssertFalse(h.showsNoMatches)
        try f.add(1, agent: "Atlas", linked: true)
        try f.add(2, marked: true)
        h.loadEntries()
        let rows: [HistoryFilterOption] = [.source(.agent("Atlas")), .time(.today), .status(.redacted), .status(.linked)]
        for row in rows { row.select(in: &h.filterState) }
        XCTAssertTrue(h.showsNoMatches)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertTrue(h.showsFilterChips)
        XCTAssertEqual(HistoryFilterOption.active(in: h.filterState), rows)
        for row in rows {
            var state = h.filterState
            row.remove(from: &state)
            XCTAssertEqual(HistoryFilterOption.active(in: state), rows.filter { $0 != row })
        }
        HistoryFilterOption.status(.redacted).remove(from: &h.filterState)
        XCTAssertEqual(h.entries.count, 1)
        h.filterState = HistoryFilterState()
        XCTAssertFalse(h.showsNoMatches)
        XCTAssertFalse(h.showsFilterChips)
        XCTAssertEqual(h.entries, h.allEntries)
    }

    func testRetryCanReopenTheLibraryAndSaveAfterInitialFailure() async throws {
        let f = try fixture()
        let original = try f.add()
        var mounted = false
        let h = HistoryCoordinator(settings: f.history.settings, openStore: {
            guard mounted else { throw CocoaError(.fileReadNoSuchFile) }
            return f.store
        })
        h.loadEntries()
        XCTAssertTrue(h.loadFailed)
        mounted = true
        h.loadEntries()
        XCTAssertFalse(h.loadFailed)
        XCTAssertEqual(h.currentEntry?.id, original.id)
        let capture = CaptureResult(image: try XCTUnwrap(h.loadFullImage(for: original)), mode: .area, captureRect: .zero)
        let id = h.saveCapture(result: capture)
        for _ in 0..<80 where h.entry(id: id) == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(h.entry(id: id))
        XCTAssertEqual(try f.store.count(), 2)
    }

    func testReopeningResetsFiltersAndSelectsNewest() throws {
        let f = try fixture()
        let h = f.history
        let newest = try f.add()
        try f.add(5)
        h.loadEntries()
        h.setFilter(.screenshots)
        h.filterState.time = .lastSevenDays
        h.selection.move(by: 1)
        XCTAssertTrue(h.showsFilterChips)
        h.prepareToShowHistory()
        XCTAssertFalse(h.filterState.isActive)
        XCTAssertEqual(h.currentFilter, .all)
        XCTAssertEqual(h.currentEntry?.id, newest.id)
    }

    func testOpeningOlderRecordAfterRestartPreservesIDAndDoesNotWriteHistory() async throws {
        let f = try fixture()
        let rows = try (1...40).map { try f.add($0, linked: $0 == 31) }
        let target = rows[30]
        let old = try f.store.fetchAll()
        let store = try HistoryStore(directory: f.store.entriesDirectory.deletingLastPathComponent())
        let h = HistoryCoordinator(settings: f.history.settings, store: store)
        h.showWindow(focusing: target.id)
        defer { h.browserWindow?.close() }
        XCTAssertEqual(h.currentEntry?.id, target.id)
        XCTAssertEqual(h.selection.index, 30)
        let window = try XCTUnwrap(h.browserWindow)
        h.showWindow()
        XCTAssertIdentical(h.browserWindow, window)
        XCTAssertEqual(h.currentEntry?.id, target.id)
        var reopened: UUID?
        h.onReopenScreenshot = { result, id, revision in
            reopened = id
            XCTAssertEqual(revision, 0)
            XCTAssertEqual(result.timestamp.timeIntervalSince1970, target.createdAt.timeIntervalSince1970, accuracy: 0.001)
            XCTAssertEqual(result.appName, target.sourceAppName)
        }
        let success = await h.reopenScreenshot(try XCTUnwrap(h.currentEntry))
        XCTAssertTrue(success)
        XCTAssertEqual(reopened, target.id)
        XCTAssertEqual(try f.store.fetchAll(), old)
        XCTAssertFalse(h.isWindowVisibleForTesting)
    }

    func testUnavailableQuickAccessTargetDoesNotFallThroughToAnotherCapture() async throws {
        let f = try fixture()
        let other = try f.add()
        let h = f.history
        var released = false
        h.showWindow(focusing: UUID()) { released = true }
        defer { h.browserWindow?.close() }
        h.onReopenScreenshot = { _, _, _ in XCTFail("The user never chose this screenshot") }
        XCTAssertNil(h.currentEntry)
        XCTAssertNil(h.currentCollection)
        XCTAssertFalse(released)
        let opened = await h.reopenScreenshot(other)
        XCTAssertFalse(opened)
        XCTAssertTrue(h.isWindowVisibleForTesting)
        h.setFilter(.all)
        XCTAssertEqual(h.currentEntry?.id, other.id)
        h.browserWindow?.close()
        XCTAssertTrue(released)
        XCTAssertEqual(try f.store.count(), 1)
    }

    func testSwitchingToRecordingsDropsScreenshotOnlyConditions() throws {
        let f = try fixture()
        let video = try f.add(1, agent: "Atlas", linked: true, mode: .recording)
        try f.add(2, agent: "Atlas", linked: true, marked: true)
        try f.add(3, mode: .gif)
        let h = f.history
        h.loadEntries()
        h.filterState.source = .agent("Atlas")
        h.filterState.time = .today
        h.filterState.app = "Canvas"
        h.filterState.status = [.redacted, .annotated, .linked]
        XCTAssertEqual(h.entryCount(for: .recordings), 1)
        h.setFilter(.recordings)
        XCTAssertEqual(h.entries.map(\.id), [video.id])
        XCTAssertEqual(h.filterState.source, .agent("Atlas"))
        XCTAssertEqual(h.filterState.time, .today)
        XCTAssertEqual(h.filterState.status, .linked)
        XCTAssertNil(h.filterState.app)
    }

    func testOpeningARecordingDismissesTheFloatingBrowserOnlyWhenHandedOff() throws {
        let f = try fixture()
        let video = try f.add(1, mode: .recording)
        let h = f.history
        h.showWindow(focusing: video.id)
        defer { h.browserWindow?.close() }
        h.editEntry(video)
        XCTAssertTrue(h.isWindowVisibleForTesting)
        var opened: URL?
        h.onEditRecording = { opened = $0.videoURL }
        h.editEntry(video)
        XCTAssertEqual(opened, h.fullImageURL(for: video))
        XCTAssertFalse(h.isWindowVisibleForTesting)
    }

    func testMissingOrCorruptOriginalKeepsRecordAndDoesNotReopenAnotherImage() async throws {
        let f = try fixture()
        let row = try f.add()
        try f.add(1)
        let h = f.history
        h.loadEntries()
        h.onReopenScreenshot = { _, _, _ in XCTFail("No substitute image") }
        let url = try XCTUnwrap(h.fullImageURL(for: row))
        try Data([0, 1, 2]).write(to: url)
        let corrupt = await h.reopenScreenshot(row)
        XCTAssertFalse(corrupt)
        XCTAssertNotNil(h.notice)
        try FileManager.default.removeItem(at: url)
        let missing = await h.reopenScreenshot(row)
        XCTAssertFalse(missing)
        h.notice = nil
        h.copyToClipboard(row)
        XCTAssertNotNil(h.notice)
        h.notice = nil
        h.saveToFile(row)
        XCTAssertNotNil(h.notice)
        XCTAssertEqual(h.currentEntry?.id, row.id)
        XCTAssertEqual(try f.store.fetchAll().count, 2)
    }

    func testLongCaptureEditedBeforeDeliveryIsLocalWhenAgentsAreOff() async throws {
        let f = try fixture()
        let history = f.history
        let capture = CaptureCoordinator(settings: history.settings)
        capture.historyCoordinator = history
        let original = try f.add(5)
        let image = try XCTUnwrap(history.loadFullImage(for: original))
        let export = AnnotationExport(renderedImage: image)
        for origin in [LongCaptureSource.subtitles, .scrolling] {
            let result = CaptureResult(image: image, mode: origin == .scrolling ? .scrolling : .area,
                                       captureRect: .zero, timestamp: f.clock.now, pixelScale: 2, longCaptureSource: origin)
            capture.openAnnotationEditor(result)
            let editor = try XCTUnwrap(capture.annotationWindow)
            let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
            view.onDragStarted(export)
            view.onDragEnded()
            editor.close()
        }
        history.setFilter(.longCapture)
        for _ in 0..<50 where history.entries.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(Set(history.entries.compactMap(\.longCaptureSource)), [.scrolling, .subtitles])
        for row in history.entries {
            XCTAssertNil(row.annotationFileName)
            XCTAssertEqual(row.createdAt.timeIntervalSince1970, f.clock.now.timeIntervalSince1970, accuracy: 0.001)
            let url = try XCTUnwrap(history.fullImageURL(for: row))
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2, accuracy: 0.01)
        }
        XCTAssertEqual(try f.store.count(), 3)
    }

    func testQuickAccessWaitsForItsOwnRowAndReusesTheSameCardWithoutPublishing() async throws {
        let f = try fixture()
        let history = f.history
        let settings = history.settings
        settings.quickAccessAutoClose = false
        settings.cloudShareAutoUploadEnabled = true
        let capture = CaptureCoordinator(settings: settings)
        capture.historyCoordinator = history
        let destination = DelayedUploadDestination()
        let original = try f.add(5)
        let board = NSPasteboard.withUniqueName()
        defer {
            capture.closeAllQuickAccess()
            history.browserWindow?.close()
            board.releaseGlobally()
        }
        let result = CaptureResult(
            image: try XCTUnwrap(history.loadFullImage(for: original)), mode: .area,
            captureRect: .zero, appName: "Theater", appBundleIdentifier: "local.test",
            timestamp: f.clock.now, pixelScale: 2, longCaptureSource: .subtitles
        )
        let id = history.saveCapture(result: result)
        let card = capture.showQuickAccess(for: result, entryID: id, autoUpload: false, pasteboard: board)
        let view = try XCTUnwrap(card.contentView as? NSHostingView<QuickAccessView>).rootView
        XCTAssertNotNil(card.contentView?.menu?.item(withTitle: String(localized: "Recent Screenshots")))
        XCTAssertNil(view.shareCoordinator)
        capture.shareCoordinator = ShareCoordinator(destination: destination)
        XCTAssertIdentical(view.shareCoordinator, capture.shareCoordinator)
        capture.shareCoordinator = nil
        XCTAssertNil(view.shareCoordinator)
        try XCTUnwrap(view.onHistory)()
        XCTAssertTrue(history.isWindowVisibleForTesting)
        for _ in 0..<100 where history.pendingFocus != nil { try await Task.sleep(for: .milliseconds(20)) }
        let row = try XCTUnwrap(history.currentEntry)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.longCaptureSource, .subtitles)
        XCTAssertEqual(history.browserWindow?.screen?.displayID, card.targetScreen.displayID)
        let before = try f.store.fetchAll()
        let boardChange = board.changeCount
        capture.shareCoordinator = ShareCoordinator(destination: destination)
        let reopened = await history.reopenScreenshot(row)
        XCTAssertTrue(reopened)
        XCTAssertTrue(card.reopenedFromHistory)
        XCTAssertTrue(card.isVisible)
        XCTAssertFalse(history.isWindowVisibleForTesting)
        XCTAssertIdentical(card, capture.showQuickAccess(for: result, entryID: id, autoUpload: false, historyRevision: 0))
        card.onClose?()
        XCTAssertFalse(capture.hasQuickAccess)
        history.showWindow(focusing: id)
        let reopenedAgain = await history.reopenScreenshot(row)
        XCTAssertTrue(reopenedAgain)
        let fresh = try XCTUnwrap(NSApp.windows.compactMap { $0 as? QuickAccessWindow }
            .first { $0 !== card && $0.entryID == id && $0.isVisible })
        let freshView = try XCTUnwrap(fresh.contentView as? NSHostingView<QuickAccessView>).rootView
        XCTAssertFalse(freshView.autoUpload)
        XCTAssertFalse(freshView.prepareDragOnAppear)
        XCTAssertEqual(freshView.pixelScale, 2, accuracy: 0.01)
        XCTAssertEqual(freshView.capturedAt, row.createdAt)
        XCTAssertEqual(freshView.sourceAppName, row.sourceAppName)
        XCTAssertEqual(freshView.captureImage?.width, result.image.width)
        XCTAssertEqual(try f.store.fetchAll(), before)
        XCTAssertEqual(board.changeCount, boardChange)
        XCTAssertTrue(destination.keys.isEmpty)
    }

    func testRestoringAClosedCardCannotRevealTheOriginalAfterEditingInHistory() async throws {
        let f = try fixture()
        let h = f.history
        let row = try f.add()
        h.loadEntries()
        h.settings.quickAccessAutoClose = false
        let capture = CaptureCoordinator(settings: h.settings)
        capture.historyCoordinator = h
        let board = NSPasteboard.withUniqueName()
        defer {
            capture.closeAllQuickAccess()
            board.releaseGlobally()
        }
        let image = try XCTUnwrap(h.loadFullImage(for: row))
        let result = CaptureResult(image: image, mode: .area, captureRect: .zero)
        let original = capture.showQuickAccess(for: result, entryID: row.id, autoUpload: false, pasteboard: board)
        original.onClose?()
        XCTAssertTrue(capture.canReopenQuickAccess)
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 14, height: 12)))
        let saved = await h.replaceImage(for: row, with: cropped, pixelScale: 2).value
        XCTAssertTrue(saved)
        XCTAssertFalse(capture.canReopenQuickAccess)
        let reopened = await h.reopenScreenshot(row)
        XCTAssertTrue(reopened)
        let card = try XCTUnwrap(NSApp.windows.compactMap { $0 as? QuickAccessWindow }
            .first { $0.entryID == row.id && $0.historyRevision == h.imageRevision(for: row.id) })
        capture.reopenQuickAccess()
        XCTAssertTrue(card.isVisible)
        XCTAssertEqual((card.contentView as? NSHostingView<QuickAccessView>)?.rootView.captureImage?.width, 14)
        let editedAgain = await h.replaceImage(for: row, with: cropped, pixelScale: 1).value
        XCTAssertTrue(editedAgain)
        XCTAssertFalse(capture.hasQuickAccess)
        XCTAssertFalse(capture.canReopenQuickAccess)
        XCTAssertNil(board.string(forType: .string))
    }

    func testEditingAPDFPageStillSavesAfterLeavingItsCollection() async throws {
        let f = try fixture()
        let h = f.history
        let page = try f.add(mode: .pdfPage)
        let collection = HistoryCollection(title: "Document")
        try f.store.createCollection(collection)
        h.addEntries([page], toCollection: collection.id)
        h.openCollection(collection.id)
        h.editEntry(try XCTUnwrap(h.activeCollectionEntries.first))
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible })
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let cropped = try XCTUnwrap(view.initialSourceImage.cropping(to: CGRect(x: 0, y: 0, width: 22, height: 10)))
        h.closeCollection()
        XCTAssertNil(h.entry(id: page.id))
        await view.onSave(AnnotationExport(renderedImage: cropped))
        XCTAssertFalse(editor.isVisible)
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
        let saved = try XCTUnwrap(try f.store.fetchEntry(id: page.id))
        XCTAssertEqual(saved.imageWidth, 22)
        XCTAssertEqual(try f.store.fetchCollectionEntries(collectionID: collection.id), [saved])
    }

    func testFailedHistorySaveKeepsTheEditorAndRetryUpdatesTheSameRow() async throws {
        let f = try fixture()
        let row = try f.add()
        let h = f.history
        h.settings.aiAgentsEnabled = false
        h.loadEntries()
        let url = try XCTUnwrap(h.fullImageURL(for: row))
        let data = try Data(contentsOf: url)
        h.editEntry(row)
        let editor = try XCTUnwrap(NSApp.windows.compactMap { $0 as? AnnotationEditorWindow }.first { $0.isVisible })
        defer { if editor.isVisible { editor.close() } }
        let view = try XCTUnwrap((editor.contentView as? NSHostingView<AnnotationEditorView>)?.rootView)
        let cropped = try XCTUnwrap(view.initialSourceImage.cropping(to: CGRect(x: 0, y: 0, width: 22, height: 10)))
        let edit = AnnotationExport(renderedImage: cropped)
        try FileManager.default.removeItem(at: url)
        await view.onSave(edit)
        XCTAssertTrue(editor.isVisible)
        XCTAssertEqual(try f.store.fetchAll(), [row])
        try data.write(to: url)
        await view.onSave(edit)
        XCTAssertFalse(editor.isVisible)
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [row.id])
        XCTAssertEqual(h.loadFullImage(for: row)?.width, 22)
    }

    func testScreenshotSamplingHidesHistoryWithoutRestoringAClosedBrowser() async throws {
        let f = try fixture()
        let h = f.history
        let image = try XCTUnwrap(h.loadFullImage(for: f.add()))
        let capture = CaptureCoordinator(settings: h.settings)
        capture.historyCoordinator = h
        h.showWindow()
        let window = try XCTUnwrap(h.browserWindow)
        defer { window.close() }
        var visibleAtCapture: Bool?
        capture.captureDisplay = { _ in
            visibleAtCapture = window.isVisible
            return image
        }
        h.settings.playShutterSound = false
        h.settings.screenshotShowPreview = false
        h.settings.screenshotAutoCopy = false
        h.settings.screenshotAutoSave = false
        h.settings.historyEnabled = false
        capture.captureFullscreen()
        XCTAssertEqual(visibleAtCapture, false)
        XCTAssertTrue(window.isVisible)
        await capture.withQuickAccessHidden {
            XCTAssertFalse(window.isVisible)
            window.close()
            await Task.yield()
        }
        XCTAssertFalse(window.isVisible)
    }

    func testReopeningDuringAnEditUsesTheCommittedVersion() async throws {
        let f = try fixture()
        let old = try f.add()
        let h = f.history
        h.loadEntries()
        let image = try XCTUnwrap(h.loadFullImage(for: old))
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 16, height: 11)))
        let replacement = h.replaceImage(for: old, with: cropped, pixelScale: 2)
        var width: Int?
        h.onReopenScreenshot = { result, _, _ in width = result.image.width }
        let opened = await h.reopenScreenshot(old)
        let saved = await replacement.value
        XCTAssertTrue(saved)
        XCTAssertTrue(opened)
        XCTAssertEqual(width, 16)
    }

    func testEditedReopenUsesNewImageAndRejectsStaleUpload() async throws {
        let f = try fixture()
        let h = f.history
        let old = try f.add(5)
        let image = try XCTUnwrap(h.loadFullImage(for: old))
        h.loadEntries()
        let rev = h.imageRevision(for: old.id)
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 1, y: 1, width: 12, height: 9)))
        let saved = await h.replaceImage(for: old, with: cropped, pixelScale: 2).value
        XCTAssertTrue(saved)
        XCTAssertFalse(h.setCloudURL(id: old.id, url: "https://example.invalid/obsolete", imageRevision: rev))
        var seenRevision: Int?
        h.onReopenScreenshot = { result, id, revision in
            seenRevision = revision
            XCTAssertEqual(id, old.id)
            XCTAssertEqual(result.image.width, 12)
            XCTAssertEqual(result.image.height, 9)
            XCTAssertEqual(result.pixelScale, 2, accuracy: 0.01)
        }
        let success = await h.reopenScreenshot(try XCTUnwrap(h.currentEntry))
        XCTAssertTrue(success)
        XCTAssertEqual(seenRevision, h.imageRevision(for: old.id))
        XCTAssertNotEqual(seenRevision, rev)
        XCTAssertEqual(try f.store.count(), 1)
    }

    func testPDFCollectionsAreIndependentAndRestoreFilters() throws {
        let f = try fixture()
        let h = f.history
        let collection = HistoryCollection(title: "Review")
        try f.store.createCollection(collection)
        try f.add(1, agent: "Atlas")
        h.loadEntries()
        XCTAssertTrue(h.showsCollectionsSection)
        h.filterState.time = .yesterday
        XCTAssertFalse(h.showsCollectionsSection)
        XCTAssertTrue(h.showsNoMatches)
        h.setFilter(.collections)
        XCTAssertFalse(h.filtersEnabled)
        XCTAssertEqual(h.entryCount(for: .collections), 1)
        XCTAssertFalse(h.showsFilterChips)
        XCTAssertFalse(h.showsNoMatches)
        XCTAssertTrue(h.showsCollectionsSection)
        h.openCollection(collection.id)
        XCTAssertEqual(h.activeCollection?.id, collection.id)
        h.closeCollection()
        XCTAssertEqual(h.currentCollection?.id, collection.id)
        h.setFilter(.all)
        XCTAssertTrue(h.filtersEnabled)
        XCTAssertEqual(h.filterState.time, .yesterday)
        XCTAssertTrue(h.entries.isEmpty)
    }

    func testDebouncedSearchEscapeAndReopening() async throws {
        let f = try fixture()
        let h = f.history
        try f.add(name: "Canvas")
        try f.add(name: "Atlas")
        h.loadEntries()
        h.updateSearch("Atlas")
        h.updateSearch("Can")
        XCTAssertEqual(h.entries.count, 2)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(h.entries.map(\.sourceAppName), ["Canvas"])
        XCTAssertFalse(h.escapeSearch())
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertEqual(h.entries.count, 2)
        XCTAssertTrue(h.escapeSearch())
        h.updateSearch("Atlas")
        h.prepareToShowHistory()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertFalse(h.filterState.isActive)
    }

    func testSearchAndAppChipsAndPDFIsolation() throws {
        let f = try fixture()
        let h = f.history
        try f.add(name: "Canvas")
        try f.add(10, mode: .recording, name: "Canvas")
        try f.store.createCollection(HistoryCollection(title: "Deck"))
        h.loadEntries()
        h.filterState.app = "Canvas"
        h.filterState.search = "can"
        XCTAssertEqual(h.entries.count, 1)
        XCTAssertEqual(h.entryCount(for: .recordings), 0)
        XCTAssertFalse(h.showsCollectionsSection)
        h.setFilter(.collections)
        XCTAssertFalse(h.filtersEnabled)
        XCTAssertTrue(h.showsCollectionsSection)
        h.setFilter(.all)
        let chips = HistoryFilterOption.active(in: h.filterState)
        XCTAssertEqual(chips, [.app("Canvas"), .search("can")])
        for chip in chips { chip.remove(from: &h.filterState) }
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertTrue(h.showsCollectionsSection)
    }

    func testCustomDatesAndShortcutsShareOneFilterRow() throws {
        let f = try fixture()
        let h = f.history
        try f.add()
        try f.add(14 * 24 * 60)
        h.loadEntries()
        let row = HistoryFilterOption.dates
        XCTAssertFalse(row.selected(in: h.filterState))
        let today = HistoryFilterState.Day(f.clock.now, calendar: f.clock.calendar)
        for time in [HistoryFilterState.Time.custom(today, today), .lastWeek, .thisMonth, .lastMonth] {
            h.filterState.time = time
            XCTAssertTrue(row.selected(in: h.filterState))
            XCTAssertEqual(row.count(in: h.filtered), h.entries.count)
            let chip = try XCTUnwrap(HistoryFilterOption.active(in: h.filterState).first)
            XCTAssertEqual(chip.title(in: h), row.title(in: h))
            chip.remove(from: &h.filterState)
            XCTAssertFalse(h.filterState.isActive)
        }
    }

    func testDayTimezoneAndLocaleNotificationsRefreshResultsAndHeadings() throws {
        let f = try fixture()
        let h = f.history
        try f.add(1)
        h.loadEntries()
        let view = HistoryView(coordinator: h)
        h.filterState.time = .today
        XCTAssertEqual(h.currentEntry.map { view.dayLabel(for: $0.createdAt) }, String(localized: "Today"))
        f.clock.now = f.clock.calendar.date(byAdding: .minute, value: 2, to: f.clock.now)!
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertEqual(h.filtered.times[.yesterday], 1)
        h.filterState.time = .yesterday
        XCTAssertEqual(h.currentEntry.map { view.dayLabel(for: $0.createdAt) }, String(localized: "Yesterday"))
        f.clock.calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertEqual(h.filtered.times[.today], 1)
        f.clock.calendar.locale = Locale(identifier: "fr_FR")
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        XCTAssertEqual(h.calendar.locale?.identifier, "fr_FR")
    }

    func testHistoryDragDoesNotReuseOrDeleteAReplacementFile() throws {
        let f = try fixture()
        let entry = try f.add()
        let history = f.history
        history.loadEntries()
        let image = try XCTUnwrap(history.loadFullImage(for: entry))
        let other = try XCTUnwrap(ImageUtilities.resized(image, width: 43, height: 40))
        let replacement = try XCTUnwrap(ImageUtilities.pngData(from: other))
        let first = try XCTUnwrap(history.dragFileURL(for: entry))
        defer { try? FileManager.default.removeItem(at: first) }
        let original = try Data(contentsOf: first)
        try replacement.write(to: first, options: .atomic)

        let second = try XCTUnwrap(history.dragFileURL(for: entry))
        defer { try? FileManager.default.removeItem(at: second) }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: second), original)
        try replacement.write(to: second, options: .atomic)
        history.deleteEntry(entry)
        XCTAssertEqual(try Data(contentsOf: first), replacement)
        XCTAssertEqual(try Data(contentsOf: second), replacement)
    }

    func testOnlyVisibleSelectionFeedsBulkActions() throws {
        let f = try fixture()
        let h = f.history
        let first = try f.add(1, linked: true)
        let hidden = try f.add(2)
        let last = try f.add(3, linked: true)
        h.loadEntries()
        h.filterState.status = .linked
        let selected = h.visibleSelection([first.id, hidden.id, last.id])
        XCTAssertEqual(selected.map(\.id), [first.id, last.id])
        let previews = selected.compactMap { h.fullImageURL(for: $0) }
        XCTAssertEqual(previews, [h.fullImageURL(for: first), h.fullImageURL(for: last)].compactMap { $0 })
        let pdf = f.store.storageDirectory.appendingPathComponent("review.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: previews, to: pdf))
        XCTAssertEqual(PDFDocument(url: pdf)?.pageCount, 2)
        let deck = HistoryCollection(title: "Selected")
        try f.store.createCollection(deck)
        h.addEntries(selected, toCollection: deck.id)
        XCTAssertEqual(try f.store.fetchCollectionEntries(collectionID: deck.id).map(\.id), [first.id, last.id])
        let dragURL = try XCTUnwrap(h.dragFileURL(for: first))
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: dragURL.path))
        for entry in selected { h.deleteEntry(entry) }
        XCTAssertEqual(try f.store.fetchAll().map(\.id), [hidden.id])
        XCTAssertTrue(h.entries.isEmpty)
        XCTAssertTrue(h.showsNoMatches)
    }

    func testCalendarReturnSelectsTheFocusedDayInPopover() async throws {
        let f = try fixture()
        let h = f.history
        h.loadEntries()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let policy = NSApp.activationPolicy()
        defer {
            window.close()
            NSApp.setActivationPolicy(policy)
        }
        NSApp.setActivationPolicy(.accessory)
        let host = NSHostingView(rootView: HistoryFiltersView(coordinator: h)
            .frame(height: 400).environment(\.layoutDirection, .leftToRight))
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(250))

        // With no sources the dates row is the fifth time option, spaced 28 pt apart.
        let point = NSPoint(x: host.bounds.midX, y: host.bounds.height - (44 + 4 * 28))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )))
        }
        try await Task.sleep(for: .milliseconds(400))
        let popover = try XCTUnwrap(window.childWindows?.first(where: \.isVisible))

        // Send through the parent key window so the filter view participates in key routing.
        func press(_ text: String, _ code: UInt16) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
                )))
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        let calendar = h.calendar
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: h.referenceDate))
        let day = calendar.startOfDay(for: yesterday)
        try await press("\u{f702}", 123)
        try await press("\r", 36)
        XCTAssertEqual(h.filterState.time, .custom(.init(day, calendar: calendar), .init(day, calendar: calendar)))
        XCTAssertTrue(popover.isVisible)
        try await press("\u{f702}", 123)
        try await press("\r", 36)
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: day))
        XCTAssertEqual(h.filterState.time, .custom(.init(start, calendar: calendar), .init(day, calendar: calendar)))
    }

    private func withHistoryWindow(_ body: (HistoryCoordinator, NSWindow) async throws -> Void) async throws {
        let f = try fixture()
        try f.add()
        try f.add(1, linked: true, mode: .recording)
        let h = f.history
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        h.showWindow()
        defer { h.browserWindow?.close() }
        try await Task.sleep(for: .milliseconds(250))
        let window = try XCTUnwrap(h.browserWindow)
        try await body(h, window)
    }

    private func sendKey(_ window: NSWindow, _ text: String, _ code: UInt16,
                         _ flags: NSEvent.ModifierFlags = []) async throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code
            ))
            if type != .keyDown || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        }
        try await Task.sleep(for: .milliseconds(80))
    }

    func testQuickLookPresentsTheFocusedCaptureAboveHistoryAndClosesWithIt() async throws {
        try await withHistoryWindow { history, window in
            XCTAssertFalse(DockPresenceController.shouldShowInDock(windows: [window]))
            let row = try XCTUnwrap(history.currentEntry)
            history.selection.select(at: 1, toggling: true)
            history.selection.select(at: 1, toggling: true)
            XCTAssertEqual(history.currentEntry?.id, row.id)
            try await sendKey(window, " ", 49)
            let panel = try XCTUnwrap(QLPreviewPanel.shared())
            defer { panel.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(panel.isVisible)
            XCTAssertNotNil(panel.dataSource)
            XCTAssertGreaterThanOrEqual(panel.level.rawValue, window.level.rawValue)
            XCTAssertEqual(panel.currentPreviewItem?.previewItemURL, history.fullImageURL(for: row))
            try await sendKey(window, " ", 49)
            for _ in 0..<40 where panel.isVisible { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(panel.isVisible)
            try await sendKey(window, " ", 49)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(panel.currentPreviewItem?.previewItemURL, history.fullImageURL(for: row))
            window.close()
            for _ in 0..<40 where panel.isVisible { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(panel.isVisible)
        }
    }

    private func sendThroughMonitors(_ text: String, code: UInt16, to target: NSWindow,
                                     type: NSEvent.EventType = .keyDown) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: target.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        ))
        NSApp.sendEvent(event)
    }

    func testHistoryKeysLeaveTheFrozenSelectionAndAnnotationToolAlone() async throws {
        try await withHistoryWindow { h, window in
            let row = try XCTUnwrap(h.currentEntry)
            let image = try XCTUnwrap(h.loadFullImage(for: row))
            let originalTool = UserDefaults.standard.object(forKey: "annotationLastTool")
            defer { UserDefaults.standard.set(originalTool, forKey: "annotationLastTool") }
            let toolbar = CaptureAllInOneToolbarWindow(
                selectionRect: CGRect(x: 120, y: 100, width: 320, height: 240), screen: try XCTUnwrap(window.screen),
                presets: [.freeform], activePreset: .freeform, frozenImage: image
            )
            var copies = 0
            toolbar.onCopyRendered = { _, _ in copies += 1 }
            toolbar.onCancel = { XCTFail("Escape in History cancelled the frozen capture") }
            toolbar.show()
            defer { toolbar.close() }
            let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
            session.switchTool(.arrow)
            let selection = try XCTUnwrap(toolbar.selectionOverlayView)
            let canvas = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
            let host = try XCTUnwrap(window.contentView as? NSHostingView<HistoryView>)
            host.rootView = HistoryView(coordinator: h) { _ in }
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(180))
            try sendThroughMonitors(" ", code: 49, to: window)
            XCTAssertFalse(selection.isSpaceHeld)
            try sendThroughMonitors(" ", code: 49, to: window, type: .keyUp)
            try sendThroughMonitors("t", code: 17, to: window)
            XCTAssertEqual(session.currentTool, .arrow)
            h.confirmDelete([row])
            let sheet = try XCTUnwrap(window.attachedSheet)
            try sendThroughMonitors("\r", code: 36, to: sheet)
            if window.attachedSheet === sheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            try await Task.sleep(for: .milliseconds(350))
            try sendThroughMonitors("\u{1b}", code: 53, to: window)
            XCTAssertEqual(copies, 0)
            XCTAssertEqual(h.libraryCount, 2)
            try sendThroughMonitors(" ", code: 49, to: canvas)
            XCTAssertTrue(selection.isSpaceHeld)
            try sendThroughMonitors(" ", code: 49, to: window, type: .keyUp)
            XCTAssertFalse(selection.isSpaceHeld)
            try sendThroughMonitors("t", code: 17, to: canvas)
            XCTAssertEqual(session.currentTool, .text)
        }
    }

    func testEscapeInHistoryLeavesCountdownAndRecordingSetupAlone() async throws {
        try await withHistoryWindow { h, window in
            let screen = try XCTUnwrap(window.screen)
            let rect = CGRect(x: 100, y: 100, width: 640, height: 360)
            let timer = SelfTimerHUD()
            var cancelled = false
            timer.show(on: screen, selectionRect: rect, duration: 10, playTickSound: false, savedPosition: nil,
                       persistPosition: { _ in }, onComplete: {}, onCancel: { cancelled = true })
            defer { timer.dismiss() }
            try sendThroughMonitors("\u{1b}", code: 53, to: window)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(cancelled)
            timer.dismiss()

            let recording = RecordingCoordinator(settings: h.settings)
            recording.historyCoordinator = h
            recording.startRecordingFlow(withSelectedArea: rect, screen: screen)
            let setup = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RecordingToolbarWindow }.first { $0.isVisible })
            h.showWindow()
            try sendThroughMonitors("\u{1b}", code: 53, to: window)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(setup.isVisible)
            XCTAssertTrue(recording.blocksAgentCapture)
            if setup.isVisible {
                try sendThroughMonitors("\u{1b}", code: 53, to: setup)
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertFalse(recording.blocksAgentCapture)
            }
        }
    }

    func testScrollControlsIgnoreReturnAndEscapeSentToHistoryOrItsSheet() async throws {
        try await withHistoryWindow { h, window in
            let overlay = ScrollCaptureOverlay()
            var starts = 0
            var cancellations = 0
            overlay.onStart = { starts += 1 }
            overlay.onCancel = { cancellations += 1 }
            overlay.show(selectionRect: CGRect(x: 100, y: 100, width: 320, height: 180),
                         screen: try XCTUnwrap(window.screen))
            defer { overlay.close() }
            XCTAssertTrue(overlay.handlesKeys(in: nil))
            XCTAssertFalse(overlay.handlesKeys(in: window))
            XCTAssertFalse(overlay.handlesKeys(in: try XCTUnwrap(QLPreviewPanel.shared())))
            h.confirmDelete([try XCTUnwrap(h.currentEntry)])
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertFalse(overlay.handlesKeys(in: sheet))
            try sendThroughMonitors("\r", code: 36, to: sheet)
            if window.attachedSheet === sheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            try await Task.sleep(for: .milliseconds(350))
            try sendThroughMonitors("\u{1b}", code: 53, to: window)
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(cancellations, 0)
            XCTAssertEqual(h.libraryCount, 2)
        }
    }

    func testQuickLookStaysOutOfScreenshotsAndRestoresTheResponderOnPanelClose() async throws {
        try await withHistoryWindow { history, window in
            let previous = NSApp.nextResponder
            let capture = CaptureCoordinator(settings: history.settings)
            capture.historyCoordinator = history
            let row = try XCTUnwrap(history.currentEntry)
            try await sendKey(window, " ", 49)
            let panel = try XCTUnwrap(QLPreviewPanel.shared())
            defer { if panel.isVisible { panel.close() } }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(history.captureExclusions.contains(panel))
            await capture.withQuickAccessHidden {
                XCTAssertFalse(window.isVisible)
                XCTAssertFalse(panel.isVisible)
                await Task.yield()
            }
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(panel.currentPreviewItem?.previewItemURL, history.fullImageURL(for: row))
            panel.close()
            for _ in 0..<40 where panel.isVisible { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(panel.isVisible)
            XCTAssertIdentical(NSApp.nextResponder, previous)
            XCTAssertFalse(history.captureExclusions.contains(panel))
        }
    }

    func testPanelArrowsAndFindAtBothWidths() async throws {
        try await withHistoryWindow { history, window in
            XCTAssertLessThanOrEqual(window.frame.width, 964)
            XCTAssertEqual(window.frame.height, 318)
            for width: CGFloat in [964, 480] {
                window.setContentSize(NSSize(width: width, height: 318))
                try await sendKey(window, "\u{f703}", 124)
                XCTAssertEqual(history.selection.index, 1)
                try await sendKey(window, "f", 3, .command)
                let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
                editor.insertText("c", replacementRange: NSRange(location: 0, length: 0))
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertEqual(history.searchText, "c")
                try await sendKey(window, "\u{f702}", 123)
                XCTAssertEqual(history.selection.index, 1)
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                try await Task.sleep(for: .milliseconds(80))
                XCTAssertTrue(history.searchText.isEmpty)
                editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                try await Task.sleep(for: .milliseconds(80))
                XCTAssertFalse(window.firstResponder is NSTextView)
                try await sendKey(window, "\u{f702}", 123)
                XCTAssertEqual(history.selection.index, 0, "After closing search at width \(width)")
            }
        }
    }

    func testRemovingTheLastReferenceToAPageCancelsItsUploadAndCleansTheRemoteFile() async throws {
        for deleteCollection in [false, true] {
            let f = try fixture()
            let page = try f.add(mode: .pdfPage)
            let first = HistoryCollection(title: "First")
            let second = HistoryCollection(title: "Second")
            for collection in [first, second] {
                try f.store.createCollection(collection)
                try f.store.addEntries([page.id], toCollection: collection.id)
            }
            let cloud = DelayedUploadDestination()
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let h = f.history
            h.shareCoordinator = ShareCoordinator(pasteboard: board, destination: cloud)
            h.loadEntries()
            h.startUpload(page) { XCTFail("Unexpected failure: \($0)") }
            let upload = try XCTUnwrap(h.uploadActivity(for: page))
            try await cloud.waitFor("page upload") { cloud.keys.count == 1 }
            defer { cloud.finish(0) }

            h.deleteCollection(first.id)
            XCTAssertEqual(upload.task?.isCancelled, false)
            XCTAssertNotNil(h.fullImageURL(for: page))
            if deleteCollection {
                h.deleteCollection(second.id)
            } else {
                h.removeEntries([page], fromCollection: second.id)
            }
            XCTAssertEqual(upload.task?.isCancelled, true)
            XCTAssertNil(h.fullImageURL(for: page))
            cloud.finish(0)
            do {
                _ = try await upload.value()
                XCTFail("Published a link for a deleted page")
            } catch is CancellationError {}
            XCTAssertNil(board.string(forType: .string))
            try await cloud.waitFor("remote cleanup") { cloud.deleted == cloud.keys }
        }
    }

    func testUntrackedUploadCannotPublishALinkAfterItsPageIsDeleted() async throws {
        let f = try fixture()
        let page = try f.add(mode: .pdfPage)
        let cloud = DelayedUploadDestination()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        f.history.shareCoordinator = ShareCoordinator(pasteboard: board, destination: cloud)
        let task = Task { try await f.history.uploadEntry(page) }
        try await cloud.waitFor("page upload") { cloud.keys.count == 1 }
        try f.store.delete(id: page.id)
        cloud.finish(0)
        do {
            _ = try await task.value
            XCTFail("Published a link for a deleted page")
        } catch RecordingDeliveryError.cannotSaveLink {}
        XCTAssertNil(board.string(forType: .string))
        try await cloud.waitFor("remote cleanup") { cloud.deleted == cloud.keys }
    }

    func testBatchDeleteCancelsEveryUploadBeforeCloudIOAndUsesCurrentOwnedLinks() async throws {
        let f = try fixture()
        let a = try f.add(linked: true)
        let b = try f.add(1, mode: .recording)
        let c = try f.add(2)
        let d = try f.add(3)
        let h = f.history
        let cloud = DelayedUploadDestination()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        h.shareCoordinator = ShareCoordinator(pasteboard: board, destination: cloud)
        h.showWindow()
        defer { h.browserWindow?.close() }
        let window = try XCTUnwrap(h.browserWindow)
        let render = h.recordingUploadHandle(for: b.id, version: "edited").start { _ in
            try await Task.sleep(for: .seconds(20))
            board.setString("late link", forType: .string)
            return URL(string: "https://example.invalid/new")!
        }
        defer { render.cancel() }
        var firstDeleteChecked = false
        defer { cloud.onDelete = nil }
        cloud.onDelete = { _ in
            guard !firstDeleteChecked else { return }
            XCTAssertTrue(render.task?.isCancelled == true)
            XCTAssertEqual(h.libraryCount, 0)
            firstDeleteChecked = true
            await Task.yield()
        }
        XCTAssertTrue(h.setCloudURL(id: c.id, url: "https://old.invalid/capture"))
        h.confirmDelete([a, b, try XCTUnwrap(h.entry(id: c.id)), d])
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(h.setCloudURL(id: d.id, url: "https://example.invalid/finished"))
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        try await cloud.waitFor("delete confirmation") { firstDeleteChecked && h.libraryCount == 0 }
        for _ in 0..<10 where cloud.deleted.count < 2 { await Task.yield() }
        XCTAssertEqual(cloud.deleted, ["capture", "finished"])
        XCTAssertTrue(cloud.keys.isEmpty)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(try f.store.fetchAll().isEmpty)
    }

    func testCloudDestinationChangeDuringConfirmationKeepsFilesAndExplainsWhy() async throws {
        let f = try fixture()
        let row = try f.add(linked: true)
        try f.add(1)
        try f.add(2)
        let h = f.history
        let old = DelayedUploadDestination()
        let new = DelayedUploadDestination()
        h.shareCoordinator = ShareCoordinator(destination: old)
        h.showWindow()
        defer { h.browserWindow?.close() }
        let window = try XCTUnwrap(h.browserWindow)
        try await Task.sleep(for: .milliseconds(150))
        h.confirmDelete([row])
        let sheet = try XCTUnwrap(window.attachedSheet)
        h.shareCoordinator = ShareCoordinator(destination: new)
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        try await old.waitFor("local deletion") { h.libraryCount == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(old.deleted.isEmpty)
        XCTAssertTrue(new.deleted.isEmpty)
        XCTAssertNotNil(h.notice)
        h.selection.select(at: 1)
        XCTAssertNil(h.notice)
    }

    func testDeletingAPDFPageWaitsForConfirmationAndReturnCancels() async throws {
        let f = try fixture()
        let row = try f.add()
        let collection = HistoryCollection(title: "Notes")
        try f.store.createCollection(collection)
        let h = f.history
        h.addEntries([row], toCollection: collection.id)
        h.showWindow()
        defer { h.browserWindow?.close() }
        let window = try XCTUnwrap(h.browserWindow)
        h.openCollection(collection.id)
        try await Task.sleep(for: .milliseconds(300))
        try await sendKey(window, "\u{f703}", 124)
        try await sendKey(window, "\u{7f}", 51)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.activeCollectionEntries.map(\.id), [row.id])
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await sendKey(sheet, "\r", 36)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(try f.store.fetchCollectionEntries(collectionID: collection.id).map(\.id), [row.id])
        h.closeCollection()
        XCTAssertEqual(h.currentCollection?.id, collection.id)
        XCTAssertEqual(window.frame.height, 318)
    }

    private func checkClearHistoryCancellation(_ key: String, code: UInt16) async throws {
        try await withHistoryWindow { h, window in
            let alert = HistoryView.clearHistoryAlert(h.clearSummary)
            var response: NSApplication.ModalResponse?
            alert.beginSheetModal(for: window) { response = $0 }
            defer {
                if window.attachedSheet === alert.window { window.endSheet(alert.window) }
            }
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertIdentical(window.attachedSheet, alert.window)
            try await sendKey(alert.window, key, code)
            for _ in 0..<30 where response == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(response, .alertFirstButtonReturn)
            XCTAssertNil(window.attachedSheet)
        }
    }

    func testClearHistoryEscapeCancels() async throws {
        try await checkClearHistoryCancellation("\u{1b}", code: 53)
    }

    func testClearHistoryReturnCancels() async throws {
        try await checkClearHistoryCancellation("\r", code: 36)
    }

    func testFocusedCancelUploadHandlesSpaceAndReturnBeforeQuickLook() async throws {
        final class TestWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        struct Card: View {
            let activity: UploadActivity
            let preview: () -> Void
            let focusButton: Bool
            let focusChanged: (Bool, Bool) -> Void
            @FocusState private var grid: Bool
            @FocusState private var focused: Bool

            var body: some View {
                VStack {
                    UploadProgressButton(activity: activity, size: CGSize(width: 30, height: 30))
                        // The host must accept focus even with keyboard navigation turned off.
                        .focusable(focusButton)
                        .cardActionKeys(activity.cancel)
                        .focused($focused)
                }
                .focusable()
                .focused($grid)
                .historyQuickLook(preview)
                .onChange(of: [grid, focused]) { focusChanged(grid, focused) }
                .onAppear {
                    if focusButton { focused = true } else { grid = true }
                }
            }
        }
        _ = NSApplication.shared
        for (text, code, button) in [(" ", UInt16(49), true), ("\r", UInt16(36), true), (" ", UInt16(49), false)] {
            let activity = UploadRegistry.Handle().start { _ in
                try await Task.sleep(for: .seconds(10))
                throw CancellationError()
            }
            defer { activity.cancel() }
            let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                                    styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var previews = 0
            var focus = (grid: false, button: false)
            let host = NSHostingView(rootView: Card(
                activity: activity, preview: { previews += 1 }, focusButton: button,
                focusChanged: { focus = ($0, $1) }
            ))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            // The grid can also report focus when its descendant has it.
            XCTAssertEqual(focus.button, button)
            if !button { XCTAssertTrue(focus.grid) }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code
                )))
            }
            if button {
                XCTAssertTrue(try XCTUnwrap(activity.task).isCancelled, "key \(code)")
                XCTAssertEqual(previews, 0)
            } else {
                XCTAssertFalse(try XCTUnwrap(activity.task).isCancelled)
                XCTAssertEqual(previews, 1)
            }
        }
    }

    func testFindThenEscapeTwiceReturnsKeyboardControlToStrip() async throws {
        final class TestWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        _ = NSApplication.shared
        let f = try fixture()
        let h = f.history
        try f.add(1)
        try f.add(2)
        let target = try f.add(1441)
        try f.add(1442)
        h.loadEntries()
        h.filterState.search = "canvas"
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 600),
                                styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var preview: [URL] = []
        let host = NSHostingView(rootView: HistoryView(coordinator: h) { preview = $0 })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            ))
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3, .command)))
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "canvas")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(h.searchText.isEmpty)
        XCTAssertTrue(window.firstResponder is NSTextView)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(window.firstResponder is NSTextView)
        for event in try [key("\u{f703}", 124), key("\u{f703}", 124), key(" ", 49)] {
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(preview, [try XCTUnwrap(h.fullImageURL(for: target))])
    }
}
