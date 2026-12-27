import AppKit
import ImageIO
import SharedKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

@MainActor
final class SavePanelPresentationTests: XCTestCase {
    override func tearDown() {
        ToastPresenter.shared.dismissCurrent()
        ToastPresenter.shared.shouldReduceMotion = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        ToastPresenter.shared.announceAccessibility = { message in
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
        // A request left pending would make every later present() a no-op.
        XCTAssertFalse(SavePanelPresentation.isPresenting)
        super.tearDown()
    }

    func testSecondRequestWhileOneIsPendingIsDropped() throws {
        var chooseCount = 0
        var scheduled: [@MainActor () -> Void] = []
        let presentation = SavePanelPresentation(
            schedule: { scheduled.append($0) },
            chooseURL: { _ in chooseCount += 1; return nil }
        )
        var completions = 0

        presentation.present(NSSavePanel()) { _ in completions += 1 }
        presentation.present(NSSavePanel()) { _ in completions += 1 }

        XCTAssertEqual(scheduled.count, 1)
        try XCTUnwrap(scheduled.first)()
        XCTAssertEqual(chooseCount, 1)
        XCTAssertEqual(completions, 1)

        presentation.present(NSSavePanel()) { _ in completions += 1 }
        XCTAssertEqual(scheduled.count, 2)
        scheduled[1]()
        XCTAssertEqual(completions, 2)
    }

    func testScheduleAfterCurrentEventDoesNotRunInsideTheCaller() {
        var ran = false
        SavePanelPresentation.scheduleAfterCurrentEvent { ran = true }

        XCTAssertFalse(ran)

        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(ran)
    }

    func testPrepareForModalSessionResignsNonactivatingKeyPanel() throws {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 200, y: 200, width: 120, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }
        panel.level = .floating
        panel.makeKeyAndOrderFront(nil)
        try XCTSkipUnless(panel.isKeyWindow, "Test host can't make a key window here")

        SavePanelPresentation.prepareForModalSession()

        XCTAssertFalse(panel.isKeyWindow)
    }

    func testPrepareForModalSessionLeavesOrdinaryKeyWindowKey() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 220, y: 220, width: 160, height: 90),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try XCTSkipUnless(window.isKeyWindow, "Test host isn't active, so no window can become key")

        SavePanelPresentation.prepareForModalSession()

        XCTAssertTrue(window.isKeyWindow)
    }

    func testScreenshotSaveDoesNotPresentOrWriteUntilAfterTheCallingTurn() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try makeImage(width: 6, height: 4)
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        var chooseCount = 0
        var scheduled: (@MainActor () -> Void)?
        let done = expectation(description: "Write succeeded")
        var saved: SavedScreenshotFile?
        var didComplete = false
        let presentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { panel in
                chooseCount += 1
                XCTAssertTrue(panel.nameFieldStringValue.lowercased().hasSuffix(".png"))
                XCTAssertTrue(panel.allowedContentTypes.contains(.png))
                return directory.appendingPathComponent(panel.nameFieldStringValue)
            }
        )

        ScreenshotSavePanel.save(
            image,
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: date,
            sourceAppName: "Notes",
            sourceWindowTitle: "Untitled",
            template: FileNaming.defaultScreenshotTemplate,
            presentation: presentation
        ) { file in
            didComplete = true
            saved = file
            done.fulfill()
        }

        XCTAssertEqual(chooseCount, 0)
        XCTAssertFalse(didComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil), [])

        let work = try XCTUnwrap(scheduled)
        work()
        XCTAssertFalse(didComplete)
        wait(for: [done], timeout: 2)

        XCTAssertEqual(chooseCount, 1)
        XCTAssertTrue(didComplete)
        let url = try XCTUnwrap(saved?.currentURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try Data(contentsOf: url).isEmpty)
    }

    func testScreenshotPanelOffersWritableFormatsAndStartsWithTheEffectivePreference() throws {
        let suite = "ScreenshotFormats.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let image = try makeImage(width: 64, height: 40)
        let encoders = try XCTUnwrap(CGImageDestinationCopyTypeIdentifiers() as? [String])
        let types: [UTType] = encoders.contains("public.heic") ? [.png, .jpeg, .heic] : [.png, .jpeg]
        let cases: [(ScreenshotOutputFormat, UTType)] = [(.png, .png), (.jpeg, .jpeg), (.heic, .heic)]
        for (preference, type) in cases {
            settings.screenshotOutputFormat = preference
            let expected = types.contains(type) ? type : .png
            var presented: NSSavePanel?
            ScreenshotSavePanel.save(
                image, output: settings.screenshotOutputOptions,
                date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
                presentation: .init(schedule: { $0() }, chooseURL: { presented = $0; return nil }),
                onConfirm: { _ in XCTFail("Cancellation must not confirm a write") }
            ) { XCTAssertNil($0) }
            let panel = try XCTUnwrap(presented)
            XCTAssertTrue(panel.showsContentTypes)
            XCTAssertEqual(panel.allowedContentTypes, types)
            XCTAssertEqual(panel.currentContentType, expected)
            XCTAssertEqual(UTType(filenameExtension: (panel.nameFieldStringValue as NSString).pathExtension), expected)
        }
    }

    func testScreenshotEncodingFollowsTheFinalExtensionThenTheConfirmedSelection() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try makeImage(width: 96, height: 64)
        let original = ScreenshotOutputOptions(format: .png, quality: 0.57)
        let jpeg = try XCTUnwrap(ImageIOEncoder().encode(image, format: .jpeg, quality: 0.57, pixelScale: 2))
        var choices: [(String, UTType, UTType)] = [
            ("Shot.jpg", .png, .jpeg),
            ("Lower.jpeg", .png, .jpeg),
            ("Shot.JpEg", .png, .jpeg),
            ("Typed.JPG", .png, .jpeg),
            ("Name.with.dots.PnG", .jpeg, .png),
            ("NoExtension", .jpeg, .jpeg),
            ("NoExtensionPNG", .png, .png),
            ("Shot.unknown", .jpeg, .jpeg),
        ]
        if ScreenshotOutputFormat.heic.isAvailable {
            choices += [("Typed.HEIC", .png, .heic), ("Alias.heif", .jpeg, .heic), ("Menu", .heic, .heic)]
        }
        // The original at this path is still the file the user confirmed replacing.
        try Data([1]).write(to: directory.appendingPathComponent("Typed.JPG"))
        for (name, selection, expected) in choices {
            let url = directory.appendingPathComponent(name)
            let done = expectation(description: name)
            var saved: SavedScreenshotFile?
            var presented: NSSavePanel?
            var pngRequests = 0
            let presentation = SavePanelPresentation(schedule: { $0() }, chooseURL: { panel in
                presented = panel
                XCTAssertEqual(panel.currentContentType, .png)
                panel.currentContentType = selection
                return url
            })
            ScreenshotSavePanel.save(
                image, output: original, pixelScale: 2,
                date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
                presentation: presentation,
                preparePNG: {
                    pngRequests += 1
                    return { nil }
                }
            ) { file in
                saved = file
                done.fulfill()
            }
            XCTAssertEqual(pngRequests, expected == .png ? 1 : 0, name)
            presented?.currentContentType = .png
            await fulfillment(of: [done], timeout: 5)

            XCTAssertEqual(pngRequests, expected == .png ? 1 : 0, name)
            XCTAssertEqual(saved?.currentURL, url)
            let data = try Data(contentsOf: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, expected.identifier, name)
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(decoded.width, 96)
            XCTAssertEqual(decoded.height, 64)
            XCTAssertEqual(ImagePixelScale.ofImageFile(at: url), 2)
            if expected == .jpeg { XCTAssertEqual(data, jpeg, name) }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.sorted(), choices.map(\.0).sorted())
    }

    func testDisallowedImageExtensionCannotRelabelOrRedirectAConfirmedWrite() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data([1, 2, 3])
        let cases: [(String, [ScreenshotOutputFormat], UTType)] = [
            ("Unavailable.HEIC", [.png, .jpeg], .jpeg),
            ("Fixed.jpg", [.png], .png),
        ]
        for (name, allowed, selection) in cases {
            let url = directory.appendingPathComponent(name)
            try original.write(to: url)
            let failed = expectation(description: name)
            ScreenshotSavePanel.save(
                try makeImage(width: 96, height: 64), output: .init(format: .heic, quality: 0.85),
                allowedFormats: allowed, date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
                presentation: .init(schedule: { $0() }, chooseURL: { panel in
                    XCTAssertEqual(panel.currentContentType, .png)
                    XCTAssertEqual(panel.nameFieldStringValue, "Shot.png")
                    XCTAssertFalse(panel.allowedContentTypes.contains(.heic))
                    panel.currentContentType = selection
                    return url
                }),
                preparePNG: {
                    XCTFail("Disallowed output must not request a PNG")
                    return { nil }
                },
                onFailure: { error, confirmation in
                    XCTAssertEqual(confirmation.destination, url)
                    XCTAssertEqual(confirmation.allowedFormats, allowed)
                    XCTAssertEqual((error as? CocoaError)?.code, .fileWriteInvalidFileName)
                    failed.fulfill()
                }
            ) { _ in
                XCTFail("Disallowed format must support Save As retry")
                failed.fulfill()
            }
            await fulfillment(of: [failed], timeout: 5)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.sorted(), ["Fixed.jpg", "Unavailable.HEIC"])
    }

    func testScreenshotSaveCancelWritesNothing() throws {
        var didComplete = false
        var saved: SavedScreenshotFile?
        var scheduled: (@MainActor () -> Void)?
        let presentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { _ in nil }
        )

        ScreenshotSavePanel.save(
            try makeImage(width: 3, height: 3),
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: Date(timeIntervalSince1970: 1_700_000_000),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: "Shot",
            presentation: presentation,
            preparePNG: {
                XCTFail("Cancellation must not request a PNG")
                return { nil }
            }
        ) { file in
            didComplete = true
            saved = file
        }

        XCTAssertFalse(didComplete)
        try XCTUnwrap(scheduled)()
        XCTAssertTrue(didComplete)
        XCTAssertNil(saved)
    }

    func testScreenshotSaveFailureDoesNotAlsoSignalCancellation() throws {
        ToastPresenter.shared.dismissCurrent()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("missing/shot.png")
        let done = expectation(description: "Write failed")
        ScreenshotSavePanel.save(
            try makeImage(width: 3, height: 3),
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
            presentation: .init(schedule: { $0() }, chooseURL: { _ in target }),
            onFailure: { _, confirmation in
                XCTAssertEqual(confirmation.destination, target)
                XCTAssertEqual(confirmation.output.format, .png)
                done.fulfill()
            }
        ) { _ in XCTFail("A failed write must not complete twice") }
        wait(for: [done], timeout: 2)
        XCTAssertNil(ToastPresenter.shared.activeToast)
    }

    func testScreenshotSaveFailureWithoutFailureHandlerPresentsRecoveryWarningToast() throws {
        let presenter = ToastPresenter.shared
        presenter.dismissCurrent()
        presenter.shouldReduceMotion = { true }
        var announced: [String] = []
        presenter.announceAccessibility = { announced.append($0) }

        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("missing/shot.png")

        let done = expectation(description: "Fallback toast presented and completion called with nil")
        var completionCount = 0
        var completedFile: SavedScreenshotFile?

        ScreenshotSavePanel.save(
            try makeImage(width: 3, height: 3),
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: Date(),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: "Shot",
            presentation: .init(schedule: { $0() }, chooseURL: { _ in target }),
            onFailure: nil
        ) { file in
            completionCount += 1
            completedFile = file
            done.fulfill()
        }

        wait(for: [done], timeout: 2)

        XCTAssertEqual(completionCount, 1)
        XCTAssertNil(completedFile)
        let toast = try XCTUnwrap(presenter.activeToast, "Expected fallback Toast instead of modal NSAlert")
        XCTAssertTrue(toast.isVisible)
        XCTAssertEqual(toast.resolvedIconColor, .recoveryWarning)
        XCTAssertEqual(toast.surface, .darkHUD)
        XCTAssertEqual(toast.appearance?.name, .darkAqua)
        XCTAssertFalse(toast.toastMessage.isEmpty)
        XCTAssertEqual(announced, [toast.toastMessage])
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-save-panel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
