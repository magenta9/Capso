import AppKit
import CaptureKit
import SharedKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

@MainActor
final class ScreenshotClipboardContentTests: XCTestCase {
    func testSavingReopenedCardsPreservesIndependentFilesWithDefaultAndFixedNames() throws {
        for fixedName in [false, true] {
            let settings = makeSettings()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            settings.setExportLocation(directory)
            settings.screenshotAutoSave = true
            settings.screenshotAutoCopy = true
            settings.screenshotClipboardContent = .filePath
            settings.screenshotMonthlyFolders = false
            settings.screenshotOutputFormat = .png
            settings.quickAccessAutoClose = false
            if fixedName { settings.screenshotFilenameTemplate = "Screenshot" }
            let capture = CaptureCoordinator(settings: settings)
            defer { capture.closeAllQuickAccess() }
            let result = try makeCaptureResult()
            let board = makePasteboard()
            let original = try XCTUnwrap(capture.applyDefaultPostCaptureActions(
                result, entryID: UUID(), pasteboard: board
            )?.currentURL)
            let external = Data("external changes".utf8)
            try external.write(to: original)
            func reopen() -> QuickAccessWindow {
                capture.showQuickAccess(for: result, entryID: UUID(), autoUpload: false, pasteboard: board, historyRevision: 0)
            }
            reopen().onSave?()
            XCTAssertEqual(try Data(contentsOf: original), external)
            let firstPath = try XCTUnwrap(board.string(forType: .string))
            XCTAssertNotEqual(firstPath, original.path)
            _ = reopen()
            _ = reopen()
            capture.saveAllQuickAccess()
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 4)
            XCTAssertEqual(try Data(contentsOf: original), external)
            XCTAssertNotEqual(board.string(forType: .string), firstPath)
            for file in files where file.lastPathComponent != original.lastPathComponent {
                XCTAssertNotNil(NSImage(contentsOf: file))
            }
        }
    }

    func testQuickAccessSaveFailureKeepsPreviewAvailableForRetry() throws {
        let settings = makeSettings()
        settings.quickAccessAutoClose = false
        let exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-save-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportRoot) }
        let blockedDirectory = exportRoot.appendingPathComponent("blocked")
        try Data([1]).write(to: blockedDirectory)
        settings.setExportLocation(blockedDirectory)
        let coordinator = CaptureCoordinator(settings: settings)
        let window = coordinator.showQuickAccess(
            for: try makeCaptureResult(), entryID: UUID(), autoUpload: false,
            pasteboard: makePasteboard()
        )
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        window.onSave?()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.ignoresMouseEvents)

        XCTAssertNotNil(window.delivery.failure)
        settings.setExportLocation(exportRoot)
        window.delivery.retry()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(window.isVisible)
        let files = try FileManager.default.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.pathExtension == "png" })
    }

    func testRetryUsesConfirmedNameFormatAndFolderWhenTheFolderReturns() throws {
        let settings = makeSettings()
        settings.screenshotOutputFormat = .png
        settings.screenshotAutoCopy = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("Confirmed.JpEg")
        let board = makePasteboard()
        defer {
            coordinator.closeAllQuickAccess()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }
        var choices = 0
        coordinator.savePanelPresentation = .init(schedule: { $0() }, chooseURL: { panel in
            choices += 1
            guard choices == 1 else { return nil }
            panel.currentContentType = .jpeg
            return file
        })
        let card = coordinator.showQuickAccess(
            for: try makeCaptureResult(), entryID: UUID(), autoUpload: false, pasteboard: board
        )
        card.onSaveAs?()
        XCTAssertNotNil(card.delivery.failure)
        XCTAssertTrue(card.delivery.holdsCard)
        XCTAssertNil(board.string(forType: .string))

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        card.delivery.retry()

        XCTAssertEqual(choices, 1)
        XCTAssertNil(card.delivery.failure)
        XCTAssertEqual(board.string(forType: .string), file.path)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        XCTAssertEqual(settings.screenshotOutputFormat, .png)
    }

    func testRetryAsksBeforeUsingAChangedDestinationAndSurvivesCancellation() throws {
        for redirectFolder in [false, true] {
            let files = FileManager.default
            let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let folder = root.appendingPathComponent("Missing")
            let other = root.appendingPathComponent("Other")
            try files.createDirectory(at: other, withIntermediateDirectories: true)
            let chosen = folder.appendingPathComponent("OneTime.jpg")
            let fresh = root.appendingPathComponent("New.png")
            let settings = makeSettings()
            settings.screenshotAutoCopy = false
            let coordinator = CaptureCoordinator(settings: settings)
            let board = makePasteboard()
            defer {
                coordinator.closeAllQuickAccess()
                board.releaseGlobally()
                try? files.removeItem(at: root)
            }
            var prompts = 0
            coordinator.savePanelPresentation = .init(schedule: { $0() }, chooseURL: { panel in
                prompts += 1
                if prompts == 1 { return chosen }
                XCTAssertEqual(panel.nameFieldStringValue, chosen.lastPathComponent)
                XCTAssertEqual(panel.currentContentType, .jpeg)
                return prompts == 2 ? nil : fresh
            })
            let window = coordinator.showQuickAccess(
                for: try makeCaptureResult(), entryID: UUID(), autoUpload: false, pasteboard: board
            )
            window.onSaveAs?()
            let failure = try XCTUnwrap(window.delivery.failure)
            let external = Data("another file".utf8)
            if redirectFolder {
                try files.createSymbolicLink(at: folder, withDestinationURL: other)
            } else {
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                try external.write(to: chosen)
            }
            window.delivery.retry()
            XCTAssertEqual(prompts, 2)
            XCTAssertEqual(window.delivery.failure, failure)
            window.delivery.retry()
            XCTAssertEqual(prompts, 3)
            XCTAssertNil(window.delivery.failure)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: other.path), [])
            if !redirectFolder { XCTAssertEqual(try Data(contentsOf: chosen), external) }
            let saved = try XCTUnwrap(CGImageSourceCreateWithURL(fresh as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(saved) as String?, UTType.png.identifier)
        }
    }

    func testFilePathContentCopiesReadableManagedFileWithoutPreview() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .png
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult(),
            entryID: UUID(),
            pasteboard: pasteboard
        ))

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(path.hasPrefix("/"))
        XCTAssertEqual((path as NSString).pathExtension, "png")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testFilePathContentPrefersSuccessfulAutoSaveOutput() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let savedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-autosave-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: savedURL)
        defer { try? FileManager.default.removeItem(at: savedURL) }

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult(),
            entryID: UUID(),
            preferredFile: SavedScreenshotFile(savedURL),
            pasteboard: pasteboard
        ))

        XCTAssertEqual(pasteboard.string(forType: .string), savedURL.path)
    }

    func testDefaultPostCaptureCopiesFilePathWhenPreviewIsDisabled() throws {
        let settings = makeSettings()
        settings.screenshotShowPreview = false
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            entryID: UUID(),
            pasteboard: pasteboard
        )

        let path = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
    }

    func testDefaultPostCaptureCopiesAutoSaveOutputPathWithoutDuplicateTemporaryFile() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardAutoSaveTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotShowPreview = false
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()

        coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(),
            entryID: UUID(),
            pasteboard: pasteboard
        )

        let copiedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer {
            if !copiedPath.hasPrefix(exportDirectory.path) {
                try? FileManager.default.removeItem(atPath: copiedPath)
            }
        }
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: copiedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: copiedPath))
    }

    func testAutoSaveRecordsTheCapturesPixelScaleAsDPI() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotAutoSaveDPITests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        let coordinator = CaptureCoordinator(settings: settings)

        let retinaURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(pixelScale: 2),
            entryID: UUID(),
            pasteboard: makePasteboard()
        )?.currentURL)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: retinaURL), 2)

        let standardURL = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            try makeCaptureResult(pixelScale: 1),
            entryID: UUID(),
            pasteboard: makePasteboard()
        )?.currentURL)
        XCTAssertEqual(ImagePixelScale.ofImageFile(at: standardURL), 1)
    }

    func testQuickAccessCopyReusesAutoSaveOutputPath() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardQuickAccessTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let entryID = UUID()

        let savedFile = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(
            result,
            entryID: entryID,
            pasteboard: pasteboard
        ))
        let window = coordinator.showQuickAccess(
            for: result,
            entryID: entryID,
            autoUpload: false,
            preferredFile: savedFile,
            pasteboard: pasteboard
        )
        window.onCopy?()

        XCTAssertEqual(
            URL(fileURLWithPath: try XCTUnwrap(pasteboard.string(forType: .string)))
                .resolvingSymlinksInPath(),
            try XCTUnwrap(savedFile.currentURL).resolvingSymlinksInPath()
        )
    }

    func testQuickAccessCopyRegeneratesTheCapturedImageAfterTheSavedFileIsReplaced() throws {
        try checkCopyAfterChange(.replace)
        try checkCopyAfterChange(.replaceBeforePreview)
    }

    func testQuickAccessCopyAfterEditOrDeletion() throws {
        try checkCopyAfterChange(.edit)
        try checkCopyAfterChange(.delete)
    }

    private enum SavedFileChange { case replace, replaceBeforePreview, edit, delete }

    private func checkCopyAfterChange(_ change: SavedFileChange) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = makeSettings()
        settings.setExportLocation(directory)
        settings.screenshotAutoCopy = false
        settings.screenshotAutoSave = true
        settings.screenshotClipboardContent = .filePath
        settings.screenshotOutputFormat = .png
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        defer { coordinator.closeAllQuickAccess() }
        let board = makePasteboard()
        defer { board.releaseGlobally() }
        let result = try makeCaptureResult()
        let entryID = UUID()
        let file = try XCTUnwrap(coordinator.applyDefaultPostCaptureActions(result, entryID: entryID, pasteboard: board))
        let saved = try XCTUnwrap(file.currentURL)
        let original = try Data(contentsOf: saved)
        let replacement = try XCTUnwrap(ImageUtilities.pngData(from: makeCaptureResult(width: 43, height: 60).image))
        if change == .replaceBeforePreview { try replacement.write(to: saved, options: .atomic) }
        let window = coordinator.showQuickAccess(
            for: result, entryID: entryID, autoUpload: false, preferredFile: file, pasteboard: board
        )
        switch change {
        case .replace: try replacement.write(to: saved, options: .atomic)
        case .replaceBeforePreview: break
        case .edit:
            let handle = try FileHandle(forWritingTo: saved)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: replacement)
            try handle.close()
        case .delete: try FileManager.default.removeItem(at: saved)
        }
        XCTAssertFalse(window.canShowInFinder())
        window.onCopy?()

        let copied = URL(fileURLWithPath: try XCTUnwrap(board.string(forType: .string)))
        XCTAssertNotEqual(copied.resolvingSymlinksInPath(), saved.resolvingSymlinksInPath())
        defer { try? FileManager.default.removeItem(at: copied) }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(copied as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, result.image.width)
        XCTAssertEqual(image.height, result.image.height)
        XCTAssertEqual(try Data(contentsOf: copied), original)
        if change == .delete {
            XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        } else {
            XCTAssertEqual(try Data(contentsOf: saved), replacement)
        }
    }

    func testQuickAccessSaveReplacesManagedTemporaryPathWithSavedPath() throws {
        let settings = makeSettings()
        let exportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotClipboardQuickAccessSaveTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDirectory) }
        settings.setExportLocation(exportDirectory)
        settings.screenshotAutoCopy = true
        settings.screenshotAutoSave = false
        settings.screenshotClipboardContent = .filePath
        let coordinator = CaptureCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let result = try makeCaptureResult()
        let entryID = UUID()

        coordinator.applyDefaultPostCaptureActions(
            result,
            entryID: entryID,
            pasteboard: pasteboard
        )
        let temporaryPath = try XCTUnwrap(pasteboard.string(forType: .string))
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }

        let window = coordinator.showQuickAccess(
            for: result,
            entryID: entryID,
            autoUpload: false,
            pasteboard: pasteboard
        )
        window.onSave?()

        let savedPath = try XCTUnwrap(pasteboard.string(forType: .string))
        let savedFiles = try FileManager.default.contentsOfDirectory(
            at: exportDirectory,
            includingPropertiesForKeys: nil
        )
        XCTAssertNotEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            URL(fileURLWithPath: temporaryPath).resolvingSymlinksInPath()
        )
        XCTAssertEqual(savedFiles.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: savedPath).resolvingSymlinksInPath(),
            savedFiles[0].resolvingSymlinksInPath()
        )
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: savedPath))
    }

    func testHistoryScreenshotCopyUsesExistingReadableFilePath() throws {
        let settings = makeSettings()
        settings.screenshotClipboardContent = .filePath
        let coordinator = HistoryCoordinator(settings: settings)
        let pasteboard = makePasteboard()
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-history-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        XCTAssertTrue(coordinator.copyScreenshotToClipboard(
            try makeCaptureResult().image,
            preferredFile: SavedScreenshotFile(sourceURL),
            pasteboard: pasteboard
        ))

        XCTAssertEqual(pasteboard.string(forType: .string), sourceURL.path)
    }

    private func makeSettings() -> AppSettings {
        let suite = "ScreenshotClipboardContentTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults)
    }

    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("ScreenshotClipboardContentTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        return pasteboard
    }

    private func makeCaptureResult(pixelScale: CGFloat? = nil, width: Int = 8, height: Int = 6) throws -> CaptureResult {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return CaptureResult(
            image: try XCTUnwrap(context.makeImage()),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: width, height: height),
            windowName: "Terminal",
            appName: "Agent",
            timestamp: Date(timeIntervalSince1970: 1_800),
            displayID: 1,
            pixelScale: pixelScale
        )
    }
}
