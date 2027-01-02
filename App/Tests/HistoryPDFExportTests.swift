import AppKit
import CaptureKit
import HistoryKit
import PDFKit
import SharedKit
import XCTest
@testable import Capso

final class HistoryPDFExportTests: XCTestCase {
    func testEachImageBecomesOnePageInOrder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try writePNG(width: 40, height: 20, to: dir.appendingPathComponent("a.png"))
        let second = try writePNG(width: 10, height: 30, to: dir.appendingPathComponent("b.png"))
        let pdfURL = dir.appendingPathComponent("out.pdf")

        XCTAssertTrue(HistoryCoordinator.writePDF(pages: [first, second], to: pdfURL))

        let document = try XCTUnwrap(PDFDocument(url: pdfURL))
        XCTAssertEqual(document.pageCount, 2)
        XCTAssertEqual(document.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 40, height: 20))
        XCTAssertEqual(document.page(at: 1)?.bounds(for: .mediaBox).size, CGSize(width: 10, height: 30))
    }

    func testNoReadableImagesWritesNothing() {
        let pdfURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        XCTAssertFalse(HistoryCoordinator.writePDF(pages: [URL(fileURLWithPath: "/nonexistent.png")], to: pdfURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfURL.path))
    }

    func testMissingOrCorruptPageKeepsTheExistingPDFIntact() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = try writePNG(width: 48, height: 27, to: dir.appendingPathComponent("source.png"))
        let bad = dir.appendingPathComponent("missing.png")
        let pdf = dir.appendingPathComponent("previous.pdf")
        let original = Data("Keep the previous export".utf8)
        for corrupt in [false, true] {
            if corrupt { try Data("not a png".utf8).write(to: bad) }
            try original.write(to: pdf)
            XCTAssertFalse(HistoryCoordinator.writePDF(pages: [image, bad, image], to: pdf))
            XCTAssertEqual(try Data(contentsOf: pdf), original)
        }
    }

    func testScreenshotSaveAsKeepsTheSourceAndExistingDestinationOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = try writePNG(width: 40, height: 20, to: dir.appendingPathComponent("a.png"))
        let original = try Data(contentsOf: image)
        let alias = dir.appendingPathComponent("alias.png")
        try FileManager.default.linkItem(at: image, to: alias)
        try HistoryCoordinator.copyItemReplacingExisting(from: image, to: image)
        try HistoryCoordinator.copyItemReplacingExisting(from: image, to: alias)
        XCTAssertEqual(try Data(contentsOf: image), original)
        XCTAssertEqual(try Data(contentsOf: alias), original)
        let missing = dir.appendingPathComponent("missing")
        XCTAssertThrowsError(try HistoryCoordinator.copyItemReplacingExisting(from: missing, to: image))
        XCTAssertEqual(try Data(contentsOf: image), original)
    }

    @MainActor
    func testImportPDFInterleaveScreenshotReorderAndExportBackToPDF() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a 2-page PDF with distinct page dimensions so order is verifiable after export.
        let p1Img = try writePNG(width: 200, height: 100, to: dir.appendingPathComponent("slide1.png"))
        let p2Img = try writePNG(width: 200, height: 150, to: dir.appendingPathComponent("slide2.png"))
        let inputPDF = dir.appendingPathComponent("Lecture.pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: [p1Img, p2Img], to: inputPDF))

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        let store = try HistoryStore(directory: storeDir)
        let settings = AppSettings()
        let coordinator = HistoryCoordinator(settings: settings, store: store)

        let importedID = await coordinator.importPDF(from: inputPDF)
        let collectionID = try XCTUnwrap(importedID)
        coordinator.openCollection(collectionID)

        XCTAssertEqual(coordinator.collections.count, 1)
        XCTAssertEqual(coordinator.collections.first?.collection.title, "Lecture")
        XCTAssertEqual(coordinator.activeCollectionEntries.count, 2)
        // PDF pages stay grouped inside the collection rather than flooding the flat timeline.
        XCTAssertTrue(coordinator.entries.isEmpty)

        // Add a regular screenshot to history and interleave it between Slide 1 and Slide 2.
        let screenshotCG = try makeCGImage(width: 120, height: 120)
        let screenshotID = UUID()
        let screenshotDir = store.entriesDirectory.appendingPathComponent(screenshotID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
        let screenshotData = try XCTUnwrap(ImageUtilities.pngData(from: screenshotCG))
        try screenshotData.write(to: screenshotDir.appendingPathComponent("capture.png"))
        let screenshotEntry = HistoryEntry(
            id: screenshotID,
            captureMode: .area,
            imageWidth: 120,
            imageHeight: 120,
            sourceAppName: "Xcode",
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: Int64(screenshotData.count)
        )
        try store.insert(screenshotEntry)

        coordinator.addEntries([screenshotEntry], toCollection: collectionID, insertAt: 1)
        XCTAssertEqual(coordinator.activeCollectionEntries.count, 3)
        XCTAssertEqual(coordinator.activeCollectionEntries[1].id, screenshotID)

        // Export the interleaved deck to PDF and verify exact page order (Slide 1 -> Screenshot -> Slide 2).
        let outputPDF = dir.appendingPathComponent("Lecture_Annotated.pdf")
        XCTAssertTrue(coordinator.writeCollectionPDF(collectionID, to: outputPDF))

        let exported = try XCTUnwrap(PDFDocument(url: outputPDF))
        XCTAssertEqual(exported.pageCount, 3)
        // Page 0: Slide 1 (200x100 @ 2x = 400x200)
        XCTAssertEqual(exported.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 400, height: 200))
        // Page 1: Interleaved screenshot (120x120)
        XCTAssertEqual(exported.page(at: 1)?.bounds(for: .mediaBox).size, CGSize(width: 120, height: 120))
        // Page 2: Slide 2 (200x150 @ 2x = 400x300)
        XCTAssertEqual(exported.page(at: 2)?.bounds(for: .mediaBox).size, CGSize(width: 400, height: 300))

        // Removing the collection deletes imported .pdfPage entries but preserves regular screenshots.
        coordinator.deleteCollection(collectionID)
        XCTAssertTrue(coordinator.collections.isEmpty)
        XCTAssertEqual(try store.fetchAll(filter: .screenshots).map(\.id), [screenshotID])
    }

    @MainActor
    func testSupersededImportCannotClearOrNavigateOverTheCancellableReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let first = try makePDF("First", widths: [30, 40], in: dir)
        let next = try makePDF("Next", widths: [50, 60], in: dir)
        let firstWaiting = expectation(description: "First import is rendering its second page")
        let nextWaiting = expectation(description: "Replacement is rendering its first page")
        let releaseFirst = DispatchSemaphore(value: 0)
        let releaseNext = DispatchSemaphore(value: 0)
        defer {
            releaseFirst.signal()
            releaseNext.signal()
        }
        coordinator.pdfPageRenderer = { page in
            switch page.bounds(for: .mediaBox).width {
            case 40:
                firstWaiting.fulfill()
                guard releaseFirst.wait(timeout: .now() + 10) == .success else { return nil }
            case 50:
                nextWaiting.fulfill()
                guard releaseNext.wait(timeout: .now() + 10) == .success else { return nil }
            default:
                break
            }
            return HistoryCoordinator.renderPDFPage(page)
        }

        let oldTask = try XCTUnwrap(coordinator.importCollectionFiles([first]))
        await fulfillment(of: [firstWaiting], timeout: 5)
        let newTask = try XCTUnwrap(coordinator.importCollectionFiles([next]))
        await fulfillment(of: [nextWaiting], timeout: 5)
        releaseFirst.signal()
        await oldTask.value
        XCTAssertEqual(coordinator.pdfImportProgress?.fileName, "Next.pdf")
        XCTAssertEqual(coordinator.pdfImportProgress?.completedPages, 0)
        XCTAssertNil(coordinator.activeCollectionID)
        XCTAssertNil(coordinator.pdfImportError)

        coordinator.cancelPDFImport()
        releaseNext.signal()
        await newTask.value
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportError)
        XCTAssertNil(coordinator.activeCollectionID)
        XCTAssertEqual(coordinator.collections.map(\.collection.title), ["First"])
        XCTAssertEqual(coordinator.collections.first?.pageCount, 1)
    }

    @MainActor
    func testClearingHistoryWhileRenderingTheFirstPageDiscardsTheImport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let url = try makePDF("Pending", widths: [30], in: dir)
        let rendering = expectation(description: "Rendering the first page")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        coordinator.pdfPageRenderer = { page in
            rendering.fulfill()
            guard resume.wait(timeout: .now() + 10) == .success else { return nil }
            return HistoryCoordinator.renderPDFPage(page)
        }

        let task = try XCTUnwrap(coordinator.importCollectionFiles([url]))
        await fulfillment(of: [rendering], timeout: 5)
        coordinator.clearAll()
        XCTAssertNil(coordinator.pdfImportProgress)
        resume.signal()
        await task.value
        XCTAssertNil(coordinator.pdfImportError)
        XCTAssertNil(coordinator.activeCollectionID)
        XCTAssertTrue(try store.fetchCollectionSummaries().isEmpty)
        XCTAssertTrue(try store.fetchAllIncludingCollectionPages().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.entriesDirectory.path).isEmpty)
    }

    @MainActor
    func testMissingPageIsReportedAndFollowingFilesStayAtTheRequestedInsertionPoint() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let original = try makePDF("Existing", widths: [10, 20, 30], in: dir)
        let first = try makePDF("Partial", widths: [40, 50, 60], in: dir)
        let next = try makePDF("Next", widths: [70], in: dir)
        let imported = await coordinator.importPDF(from: original)
        let target = try XCTUnwrap(imported)
        coordinator.openCollection(target)
        coordinator.pdfPageRenderer = { page in
            page.bounds(for: .mediaBox).width == 50 ? nil : HistoryCoordinator.renderPDFPage(page)
        }
        let task = try XCTUnwrap(coordinator.importCollectionFiles([first, next], intoCollectionID: target, insertAt: 1))
        await task.value

        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertEqual(coordinator.activeCollectionID, target)
        XCTAssertEqual(coordinator.activeCollectionEntries.map(\.imageWidth), [20, 80, 120, 140, 40, 60])
        let message = try XCTUnwrap(coordinator.pdfImportError)
        XCTAssertTrue(message.contains("Partial.pdf"))
        XCTAssertTrue(message.contains("2"))
    }

    @MainActor
    func testDroppedImagesKeepTheirOrderAtAnInsertionPointAndAtTheEnd() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let original = try makePDF("Original", widths: [10, 20], in: dir)
        let imported = await coordinator.importPDF(from: original)
        let target = try XCTUnwrap(imported)
        coordinator.openCollection(target)
        let first = try writePNG(width: 960, height: 540, to: dir.appendingPathComponent("First.png"))
        let second = try writePNG(width: 55, height: 20, to: dir.appendingPathComponent("Second.png"))
        let invalid = dir.appendingPathComponent("Unreadable.png")
        try Data("Unreadable".utf8).write(to: invalid)
        let drops: [(Int?, [Int])] = [(1, [20, 960, 55, 40]), (nil, [20, 960, 55, 40, 960, 55])]
        for (index, expected) in drops {
            let task = try XCTUnwrap(coordinator.importCollectionFiles(
                [first, invalid, second], intoCollectionID: target, insertAt: index
            ))
            await task.value
            XCTAssertEqual(coordinator.activeCollectionEntries.map(\.imageWidth), expected)
            XCTAssertTrue(coordinator.pdfImportError?.contains("Unreadable.png") == true)
        }
    }

    @MainActor
    func testMixedImageAndPDFDropKeepsTheInputOrderInTheExport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let original = try makePDF("Original", widths: [10, 20], in: dir)
        let imported = await coordinator.importPDF(from: original)
        let target = try XCTUnwrap(imported)
        coordinator.openCollection(target)
        let first = try writePNG(width: 50, height: 32, to: dir.appendingPathComponent("First.png"))
        let middle = try makePDF("Middle", widths: [30, 40], in: dir)
        let last = try writePNG(width: 90, height: 32, to: dir.appendingPathComponent("Last.png"))
        let providers = [first, middle, last].map { NSItemProvider(object: $0 as NSURL) }
        let task = try XCTUnwrap(coordinator.importDroppedFiles(providers, intoCollectionID: target, insertAt: 1))
        await task.value

        XCTAssertNil(coordinator.pdfImportError)
        let output = dir.appendingPathComponent("Merged.pdf")
        let pages = coordinator.activeCollectionEntries.map { coordinator.fullImageURL(for: $0) }
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: pages, to: output))
        let pdf = try XCTUnwrap(PDFDocument(url: output))
        let widths = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.bounds(for: .mediaBox).width }
        XCTAssertEqual(widths, [20, 50, 60, 80, 90, 40])
    }

    @MainActor
    func testClearingHistoryBeforeDropProvidersResolveCannotStartAnotherImport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let url = try makePDF("Dropped", widths: [10, 20], in: dir)
        let task = try XCTUnwrap(coordinator.importDroppedFiles([NSItemProvider(object: url as NSURL)]))
        coordinator.clearAll()
        await task.value
        XCTAssertTrue(try store.fetchCollectionSummaries().isEmpty)
        XCTAssertTrue(try store.fetchAllIncludingCollectionPages().isEmpty)
        XCTAssertNil(coordinator.pdfImportError)
    }

    @MainActor
    func testCancellingAMixedDropSkipsLaterImagesAndKeepsIndependentImageDrops() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let target = HistoryCollection(title: "Imported")
        try store.createCollection(target)
        let first = try writePNG(width: 50, height: 32, to: dir.appendingPathComponent("First.png"))
        let middle = try makePDF("Middle", widths: [30], in: dir)
        let last = try writePNG(width: 90, height: 32, to: dir.appendingPathComponent("Last.png"))
        let other = try writePNG(width: 75, height: 32, to: dir.appendingPathComponent("Other.png"))
        let rendering = expectation(description: "Image committed and PDF rendering")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        coordinator.pdfPageRenderer = { page in
            rendering.fulfill()
            guard resume.wait(timeout: .now() + 10) == .success else { return nil }
            return HistoryCoordinator.renderPDFPage(page)
        }
        let mixed = try XCTUnwrap(coordinator.importCollectionFiles([first, middle, last], intoCollectionID: target.id))
        await fulfillment(of: [rendering], timeout: 5)
        let images = try XCTUnwrap(coordinator.importCollectionFiles([other], intoCollectionID: target.id))
        await images.value
        XCTAssertEqual(coordinator.pdfImportProgress?.fileName, "Middle.pdf")
        coordinator.cancelPDFImport()
        resume.signal()
        await mixed.value
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.pdfImportError)
        XCTAssertEqual(try store.fetchCollectionEntries(collectionID: target.id).map(\.imageWidth), [50, 75])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.entriesDirectory.path).count, 2)
    }

    @MainActor
    func testFailedFilesKeepTheirOwnErrorsAndLeaveNoEmptyCollectionsOrStagedPages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir)
        let coordinator = HistoryCoordinator(settings: AppSettings(), store: store)
        let source = try makePDF("Pages", widths: [20, 30], in: dir)
        let invalid = dir.appendingPathComponent("Invalid.pdf")
        try Data("Not a PDF".utf8).write(to: invalid)

        // A deleted destination rejects the membership and the page in the same transaction.
        let result = await coordinator.importPDF(from: source, intoCollectionID: UUID())
        XCTAssertNil(result)
        XCTAssertTrue(coordinator.pdfImportError?.contains("Pages.pdf") == true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.entriesDirectory.path).isEmpty)

        coordinator.pdfPageRenderer = { _ in nil }
        let task = try XCTUnwrap(coordinator.importCollectionFiles([source, invalid]))
        await task.value
        let message = try XCTUnwrap(coordinator.pdfImportError)
        for part in ["Pages.pdf", "1", "2", "Invalid.pdf"] {
            XCTAssertTrue(message.contains(part), "Missing \(part) in \(message)")
        }
        XCTAssertNil(coordinator.pdfImportProgress)
        XCTAssertNil(coordinator.activeCollectionID)
        XCTAssertTrue(coordinator.collections.isEmpty)
        coordinator.dismissPDFImportError()
        XCTAssertNil(coordinator.pdfImportError)
    }

    private func makePDF(_ title: String, widths: [Int], in dir: URL) throws -> URL {
        let pages = try widths.map { width in
            try writePNG(width: width, height: 32, to: dir.appendingPathComponent("\(width).png"))
        }
        let url = dir.appendingPathComponent(title).appendingPathExtension("pdf")
        XCTAssertTrue(HistoryCoordinator.writePDF(pages: pages, to: url))
        return url
    }

    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws -> URL {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }
}
