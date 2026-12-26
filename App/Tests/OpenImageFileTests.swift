import AppKit
import UniformTypeIdentifiers
import XCTest
import SharedKit
@testable import Capso

@MainActor
final class OpenImageFileTests: XCTestCase {
    func testInfoPlistDeclaresImageDocumentTypes() throws {
        let types = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        XCTAssertEqual(types.count, 1)
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UTExportedTypeDeclarations"))
        let imageEntry = try XCTUnwrap(types.first { entry in
            (entry["LSItemContentTypes"] as? [String])?.contains("public.png") == true
        })

        let contentTypes = try XCTUnwrap(imageEntry["LSItemContentTypes"] as? [String])
        for expected in ["public.png", "public.jpeg", "public.heic", "public.tiff", "com.compuserve.gif"] {
            XCTAssertTrue(contentTypes.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(imageEntry["CFBundleTypeRole"] as? String, "Editor")
        XCTAssertEqual(imageEntry["LSHandlerRank"] as? String, "Alternate")
    }

    func testInfoPlistDocumentTypesAreAcceptedBySharedKitReaders() throws {
        let types = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        var checkedUTIs: [String] = []
        for entry in types {
            let utis = try XCTUnwrap(entry["LSItemContentTypes"] as? [String])
            for utiIdentifier in utis {
                let utType = try XCTUnwrap(UTType(utiIdentifier), "Unknown UTI \(utiIdentifier)")
                let ext = try XCTUnwrap(utType.preferredFilenameExtension, "No extension for \(utiIdentifier)")
                let sampleURL = URL(fileURLWithPath: "/tmp/sample.\(ext)")
                let accepted = ImageFileReader.isSupported(sampleURL)
                XCTAssertTrue(accepted, "Info.plist UTI \(utiIdentifier) (.\(ext)) is not accepted by SharedKit")
                checkedUTIs.append(utiIdentifier)
            }
        }
        XCTAssertEqual(checkedUTIs.count, 5)
    }

    func testAutomationURLsSheetCoversEveryAutomationURLAction() throws {
        let urls = AutomationURLsSheetView.sections.flatMap(\.items).map(\.urlString)
        var seenActions: Set<AutomationURLAction> = []
        for rawURL in urls {
            let parsedURL = try XCTUnwrap(URL(string: rawURL), "Invalid URL in sheet: \(rawURL)")
            let action = try XCTUnwrap(
                AutomationURLAction(url: parsedURL),
                "Sheet URL does not parse to AutomationURLAction: \(rawURL)"
            )
            XCTAssertTrue(
                seenActions.insert(action).inserted,
                "Duplicate AutomationURLAction \(action) in AutomationURLsSheetView"
            )
        }
        let missing = Set(AutomationURLAction.allCases).subtracting(seenActions)
        XCTAssertTrue(missing.isEmpty, "AutomationURLsSheetView missing actions: \(missing)")
    }

    func testMenuBarClickActionPickerExcludesUnsupportedHistoryAction() {
        XCTAssertFalse(MenuBarClickActionPicker.configurableActions.contains(.screenshotHistory))
        XCTAssertFalse(MenuBarClickActionPicker.configurableActions.contains(.showMenu))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.allInOne))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.captureArea))
        XCTAssertTrue(MenuBarClickActionPicker.configurableActions.contains(.preferences))
    }

    func testMixedBatchOpensImageAndRespectsAutomationConsent() async throws {
        let suiteName = "OpenMixedMediaTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        settings.automationURLsEnabled = false
        settings.automationURLsAsked = true

        let appDelegate = AppDelegate(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        appDelegate.setCoordinatorsForTesting(capture: capture, recording: recording)

        let pngURL = try writePNG(width: 5, height: 4)
        let videoURL = try RecordingVideoFixture.make(timescale: 24)
        var panelTriggeredCount = 0
        capture.openPanelURLsProvider = {
            panelTriggeredCount += 1
            return []
        }
        defer {
            capture.annotationWindow?.close()
            try? FileManager.default.removeItem(at: pngURL)
            try? FileManager.default.removeItem(at: videoURL)
        }

        let automationURL = try XCTUnwrap(URL(string: "capso://grab/open-image"))
        appDelegate.application(NSApp, open: [pngURL, videoURL, automationURL])
        _ = await capture.imageFileOpenTask?.value
        XCTAssertNotNil(capture.annotationWindow)
        XCTAssertEqual(panelTriggeredCount, 0)

        settings.automationURLsEnabled = true
        appDelegate.application(NSApp, open: [automationURL])
        XCTAssertEqual(panelTriggeredCount, 1)

        // Toggle pins visibility via capso://grab/toggle-pins
        let togglePinsURL = try XCTUnwrap(URL(string: "capso://grab/toggle-pins"))
        let beforeHidden = capture.arePinsHidden
        appDelegate.application(NSApp, open: [togglePinsURL])
        // No active pins -> togglePinsVisibility is a no-op; verify route runs cleanly without crashing
        XCTAssertEqual(capture.arePinsHidden, beforeHidden)
    }

    func testMenuBarMoreCaptureToolsOmitsRedundantBaseModesAndKeepsUniqueEntries() throws {
        let suiteName = "MenuBarPlanATests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.showMenuBarIcon = false
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        let ocr = OCRCoordinator(settings: settings)
        let translation = TranslationCoordinator(settings: settings)
        let cover = DesktopIconsCover()
        let controller = MenuBarController(
            settings: settings,
            captureCoordinator: capture,
            recordingCoordinator: recording,
            ocrCoordinator: ocr,
            translationCoordinator: translation,
            desktopIconsCover: cover,
            onShowPreferences: {}
        )

        let menu = controller.buildMenu()
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)

        // Strictly flat 1-level menu: zero submenus and no duplicate titles.
        XCTAssertTrue(menu.items.allSatisfy { $0.submenu == nil })
        XCTAssertEqual(Set(titles).count, titles.count)

        // Removed nested submenus and redundant base modes
        XCTAssertFalse(titles.contains(String(localized: "More Capture Tools")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Area")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Fullscreen")))
        XCTAssertFalse(titles.contains(String(localized: "Capture Window")))
        XCTAssertFalse(titles.contains(String(localized: "Record Full Screen")))

        // Retained flat 1-level canonical entries across Capture / Record / Open & Edit / Workspace
        XCTAssertEqual(titles, [
            String(localized: "Smart Screenshot"),
            String(localized: "Translate Text…"),
            String(localized: "Smart Recording"),
            String(localized: "Toggle Camera Overlay"),
            String(localized: "Edit Clipboard Image"),
            String(localized: "Open Image…"),
            String(localized: "Stitch Video Subtitles…"),
            String(localized: "Hide Desktop Icons"),
            String(localized: "Settings…"),
            String(localized: "Quit Capso"),
        ])
    }

    func testMenuBarToggleCameraOverlayShowsAndHidesPiPWithoutTogglingClickThrough() async throws {
        let suiteName = "MenuBarToggleCameraOverlayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.showMenuBarIcon = false
        settings.cameraPiPClickThrough = false
        let capture = CaptureCoordinator(settings: settings)
        let recording = RecordingCoordinator(settings: settings, previewStack: capture.previewStack)
        recording.requestCameraAccessAndStartForTesting = {}
        let controller = MenuBarController(
            settings: settings,
            captureCoordinator: capture,
            recordingCoordinator: recording,
            ocrCoordinator: OCRCoordinator(settings: settings),
            translationCoordinator: TranslationCoordinator(settings: settings),
            desktopIconsCover: DesktopIconsCover(),
            onShowPreferences: {}
        )
        defer {
            if recording.isStandaloneCameraOverlayVisible {
                recording.toggleStandaloneCameraOverlay()
            }
        }

        let initialMenu = controller.buildMenu(defaults: defaults)
        let toggleItem = try XCTUnwrap(
            initialMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(toggleItem.state, .off)
        XCTAssertFalse(recording.isStandaloneCameraOverlayVisible)

        // Clicking Toggle Camera Overlay opens the standalone CameraPiPWindow and leaves click-through untouched.
        _ = toggleItem.target?.perform(toggleItem.action, with: toggleItem)
        let deadline = Date(timeIntervalSinceNow: 2)
        while !recording.isStandaloneCameraOverlayVisible && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(recording.isStandaloneCameraOverlayVisible)
        XCTAssertNotNil(recording.cameraPiPWindowForTesting)
        XCTAssertFalse(settings.cameraPiPClickThrough)

        let activeMenu = controller.buildMenu(defaults: defaults)
        let activeItem = try XCTUnwrap(
            activeMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(activeItem.state, .on)

        // Clicking Toggle Camera Overlay again dismisses the PiP window.
        _ = activeItem.target?.perform(activeItem.action, with: activeItem)
        XCTAssertFalse(recording.isStandaloneCameraOverlayVisible)
        XCTAssertNil(recording.cameraPiPWindowForTesting)
        XCTAssertFalse(settings.cameraPiPClickThrough)

        let closedMenu = controller.buildMenu(defaults: defaults)
        let closedItem = try XCTUnwrap(
            closedMenu.items.first { $0.title == String(localized: "Toggle Camera Overlay") }
        )
        XCTAssertEqual(closedItem.state, .off)
    }

    // MARK: - openImageFiles

    func testOpenImageFilesShowsAnnotationEditorForValidPNG() async throws {
        let coordinator = makeCoordinator()
        let url = try writePNG(width: 4, height: 4)
        defer {
            try? FileManager.default.removeItem(at: url)
            coordinator.annotationWindow?.close()
        }

        let result = await coordinator.openImageFiles([url]).value

        XCTAssertTrue(result)
        XCTAssertNotNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesReturnsFalseForCorruptFile() async throws {
        let coordinator = makeCoordinator()
        let url = try writeCorruptFile(extension: "png")
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await coordinator.openImageFiles([url]).value

        XCTAssertFalse(result)
        XCTAssertNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesReturnsFalseForEmptyList() async {
        let coordinator = makeCoordinator()

        let result = await coordinator.openImageFiles([]).value

        XCTAssertFalse(result)
        XCTAssertNil(coordinator.annotationWindow)
    }

    func testOpenImageFilesOpensFirstLoadableAndSkipsRest() async throws {
        let coordinator = makeCoordinator()
        let corrupt = try writeCorruptFile(extension: "png")
        let goodA = try writePNG(width: 7, height: 5)
        let goodB = try writePNG(width: 3, height: 3)
        defer {
            try? FileManager.default.removeItem(at: corrupt)
            try? FileManager.default.removeItem(at: goodA)
            try? FileManager.default.removeItem(at: goodB)
            coordinator.annotationWindow?.close()
        }

        let result = await coordinator.openImageFiles([corrupt, goodA, goodB]).value

        XCTAssertTrue(result)
        let window = try XCTUnwrap(coordinator.annotationWindow)
        XCTAssertEqual(window.document.imageSize, CGSize(width: 7, height: 5))
    }

    func testColdLaunchOpensSeparateBatchesInOrderWithoutBlockingTheMainThread() async throws {
        let suite = "OpenImageFileTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let delegate = AppDelegate(settings: settings)
        let coordinator = CaptureCoordinator(settings: settings)
        let bad = try writeCorruptFile(extension: "png")
        let first = try writePNG(width: 7, height: 5)
        let second = try writePNG(width: 3, height: 4)
        defer {
            coordinator.annotationWindow?.close()
            for url in [bad, first, second] { try? FileManager.default.removeItem(at: url) }
        }

        let readingFirst = expectation(description: "First background read")
        let readingSecond = expectation(description: "Second batch after first presentation")
        let releaseFirst = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)
        defer {
            releaseFirst.signal()
            releaseSecond.signal()
        }
        coordinator.readImageFile = { url in
            guard !Thread.isMainThread else {
                XCTFail("File reads must not block the main thread")
                return nil
            }
            if url == first {
                readingFirst.fulfill()
                XCTAssertEqual(releaseFirst.wait(timeout: .now() + 5), .success)
            } else if url == second {
                readingSecond.fulfill()
                XCTAssertEqual(releaseSecond.wait(timeout: .now() + 5), .success)
            }
            return ImageFileReader.imageForEditing(at: url)
        }

        delegate.application(NSApp, open: [bad, first])
        delegate.application(NSApp, open: [second])
        delegate.setCoordinatorsForTesting(capture: coordinator, recording: nil)
        await fulfillment(of: [readingFirst], timeout: 5)
        XCTAssertNil(coordinator.annotationWindow)
        releaseFirst.signal()

        await fulfillment(of: [readingSecond], timeout: 5)
        let editor = try XCTUnwrap(coordinator.annotationWindow)
        defer { editor.close() }
        XCTAssertEqual(editor.document.imageSize, CGSize(width: 7, height: 5))
        releaseSecond.signal()
        _ = await coordinator.imageFileOpenTask?.value
        XCTAssertEqual(coordinator.annotationWindow?.document.imageSize, CGSize(width: 3, height: 4))
    }

    func testOpenImageFilesWithPanelUsesInjectedProvider() async throws {
        let coordinator = makeCoordinator()
        let url = try writePNG(width: 6, height: 6)
        defer {
            try? FileManager.default.removeItem(at: url)
            coordinator.annotationWindow?.close()
        }
        coordinator.openPanelURLsProvider = { [url] }

        coordinator.openImageFilesWithPanel()
        _ = await coordinator.imageFileOpenTask?.value

        XCTAssertNotNil(coordinator.annotationWindow)
    }

    // MARK: - Helpers

    private func makeCoordinator() -> CaptureCoordinator {
        let suiteName = "OpenImageFileTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        return CaptureCoordinator(settings: settings)
    }

    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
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

    private func writePNG(width: Int, height: Int) throws -> URL {
        let image = try makeTestImage(width: width, height: height)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-openimage-\(UUID().uuidString)")
            .appendingPathExtension("png")
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        try data.write(to: url)
        return url
    }

    private func writeCorruptFile(extension ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-openimage-corrupt-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)
        return url
    }
}
