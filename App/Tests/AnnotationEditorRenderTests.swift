import AnnotationKit
import AppKit
import SharedKit
import Synchronization
import XCTest
@testable import Capso

@MainActor
final class AnnotationEditorRenderTests: XCTestCase {
    private final class DrawingProbe: AnnotationObject {
        let id = ObjectID()
        let bounds = CGRect(x: 4, y: 4, width: 12, height: 12)
        let onDraw: @Sendable () -> Void
        var style: StrokeStyle { get { StrokeStyle() } set {} }

        init(onDraw: @escaping @Sendable () -> Void) { self.onDraw = onDraw }
        func hitTest(point: CGPoint, threshold: CGFloat) -> Bool { false }
        func move(by delta: CGSize) {}
        func copy() -> any AnnotationObject { DrawingProbe(onDraw: onDraw) }
        func render(in context: CGContext) { onDraw() }
    }

    private func dragSource(
        for image: CGImage, controller: AnnotationDragController, prepare: @escaping () -> Void
    ) -> AnnotationDragSourceNSView {
        AnnotationDragSourceNSView(
            thumbnail: NSImage(cgImage: image, size: .zero),
            dragImageSize: CGSize(width: image.width, height: image.height),
            isDragDisabled: false, dragController: controller,
            onPrepareDrag: prepare, onDragStarted: { _ in }, onDragEnded: { _, _ in }
        )
    }

    func testInvalidFramePreflightRunsOnceUntilEditAndOnlyAnActualDragShowsTheFailure() async throws {
        let controller = AnnotationDragController()
        defer { controller.close() }
        let image = try XCTUnwrap(context(width: 32, height: 32).makeImage())
        let toast = ToastPresenter.shared
        let previousAnnouncement = toast.announceAccessibility
        var alerts = 0
        toast.announceAccessibility = { _ in alerts += 1 }
        defer {
            toast.dismissCurrent()
            toast.announceAccessibility = previousAnnouncement
        }
        var snapshots = 0
        var size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: 12)
        let ready = expectation(description: "Prepared after resizing")
        controller.onPreparedReady = { _ in ready.fulfill() }
        let view = dragSource(for: image, controller: controller) {
            controller.prepareIfNeeded(
                makeSnapshot: { () -> AnnotationEditorView.RenderSnapshot? in
                    snapshots += 1
                    let snapshot = AnnotationEditorView.RenderSnapshot(
                        sourceImage: image, objects: [], cropRect: nil, beautifySettings: BeautifySettings(),
                        precomputedBalanceRect: nil, outputSize: size
                    )
                    return snapshot.fitsBitmapBudget() ? snapshot : nil
                },
                render: { AnnotationEditorView.renderOutputImage(from: $0) },
                output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
                sourceAppName: nil, sourceWindowTitle: nil, template: nil
            )
        }
        view.onPrepareDrag()
        view.mouseDown(with: try mouse(.leftMouseDown, x: 1))
        XCTAssertEqual(alerts, 0)
        for x in 8...20 {
            view.mouseDragged(with: try mouse(.leftMouseDragged, x: CGFloat(x)))
        }
        view.mouseUp(with: try mouse(.leftMouseUp, x: 20))
        XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(alerts, 1)
        XCTAssertNil(controller.readyDragForCurrentRevision())

        size = CGSize(width: 12, height: 12)
        controller.invalidate()
        view.onPrepareDrag()
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(snapshots, 2)
        XCTAssertNotNil(controller.readyDragForCurrentRevision())
        XCTAssertEqual(alerts, 1)
    }

    func testInvalidatingDragDuringAnnotationStopsOutputWithAndWithoutBeautify() async throws {
        let image = try XCTUnwrap(context(width: 32, height: 32).makeImage())
        for enabled in [false, true] {
            let controller = AnnotationDragController()
            let drawing = expectation(description: "Drawing the annotation")
            let finished = expectation(description: "Renderer returned")
            let resume = DispatchSemaphore(value: 0)
            let probe = DrawingProbe {
                drawing.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            var settings = BeautifySettings()
            settings.isEnabled = enabled
            settings.backgroundStyle = .liquidGlass
            let snapshot = AnnotationEditorView.RenderSnapshot(
                sourceImage: image, objects: [probe], cropRect: nil,
                beautifySettings: settings.resolvedForBackgroundRendering(), precomputedBalanceRect: nil,
                outputSize: enabled ? CGSize(width: 64, height: 36) : nil
            )
            controller.prepareIfNeeded(
                makeSnapshot: { snapshot },
                render: { snapshot in
                    let result = AnnotationEditorView.renderOutputImage(from: snapshot)
                    XCTAssertTrue(Task.isCancelled)
                    XCTAssertNil(result)
                    finished.fulfill()
                    return result
                },
                output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
                sourceAppName: nil, sourceWindowTitle: nil, template: nil
            )
            await fulfillment(of: [drawing], timeout: 5)
            controller.invalidate()
            resume.signal()
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertNil(controller.readyDragForCurrentRevision())
        }
    }

    func testDefaultPortraitExportOfA6KCaptureCanKeepItsNaturalSize() throws {
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.aspectRatio = .vertical9x16
        let layout = BeautifyLayout.compute(contentSize: CGSize(width: 6000, height: 3000), settings: settings)
        XCTAssertEqual(layout.canvasSize, CGSize(width: 6150, height: 10_934))
        let plan = try XCTUnwrap(BeautifyRenderPlan(canvasSize: layout.canvasSize, outputSize: nil, budget: 1 << 30))
        XCTAssertEqual(plan.bitmapSize, layout.canvasSize)
        XCTAssertEqual(plan.outputSize, layout.canvasSize)
    }

    func testMouseUpAbandonsAnUnfinishedDragButKeepsHoverWorkOnAClick() async throws {
        for hover in [false, true] {
            for dragged in [false, true] {
                try await checkMouseUp(duringHover: hover, dragged: dragged)
            }
        }
    }

    private func checkMouseUp(duringHover hover: Bool, dragged: Bool) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let abandoned = !hover || dragged
        let encodeCount = Mutex(0)
        let store = QuickAccessDragFileStore(directory: temp, encoder: { _ in
            encodeCount.withLock { $0 += 1 }
            XCTAssertFalse(abandoned)
            return Data([1])
        })
        let controller = AnnotationDragController(dragFileStore: store)
        defer { controller.close() }
        let drawing = expectation(description: "Drawing")
        let returned = expectation(description: "Returned")
        if !abandoned {
            controller.onPreparedReady = { _ in returned.fulfill() }
        }
        let resume = DispatchSemaphore(value: 0)
        let image = try XCTUnwrap(context(width: 24, height: 24).makeImage())
        let view = dragSource(for: image, controller: controller) {
            controller.prepareIfNeeded(
                makeSnapshot: { image },
                render: { image in
                    drawing.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                    XCTAssertEqual(Task.isCancelled, abandoned)
                    if abandoned { returned.fulfill() }
                    return image
                },
                output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
                sourceAppName: nil, sourceWindowTitle: nil, template: nil
            )
        }
        if hover { view.onPrepareDrag() }
        view.mouseDown(with: try mouse(.leftMouseDown, x: 1))
        if dragged { view.mouseDragged(with: try mouse(.leftMouseDragged, x: 16)) }
        await fulfillment(of: [drawing], timeout: 5)
        view.mouseUp(with: try mouse(.leftMouseUp, x: 16))
        resume.signal()
        await fulfillment(of: [returned], timeout: 5)
        XCTAssertEqual(encodeCount.withLock { $0 }, abandoned ? 0 : 1)
        XCTAssertEqual(controller.readyDragForCurrentRevision() == nil, abandoned)
        XCTAssertNil(controller.preparationFailure)
        XCTAssertFalse(view.hasPendingPressState)
    }

    private final class BlockedDirectory: FileManager, @unchecked Sendable {
        let entered = XCTestExpectation(description: "Waiting to create the drag directory")
        let resume = DispatchSemaphore(value: 0)

        override func createDirectory(
            at url: URL, withIntermediateDirectories createIntermediates: Bool,
            attributes: [FileAttributeKey: Any]? = nil
        ) throws {
            entered.fulfill()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
        }
    }

    private nonisolated static func dragPixel(released: DispatchSemaphore) -> CGImage? {
        let data = UnsafeMutableRawPointer.allocate(byteCount: 4, alignment: 4)
        data.storeBytes(of: UInt32.max, as: UInt32.self)
        let signal = Unmanaged.passRetained(released)
        guard let provider = CGDataProvider(dataInfo: signal.toOpaque(), data: data, size: 4, releaseData: { info, data, _ in
            data.deallocate()
            if let info { Unmanaged<DispatchSemaphore>.fromOpaque(info).takeRetainedValue().signal() }
        }) else {
            data.deallocate()
            signal.release()
            return nil
        }
        return CGImage(
            width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    func testMouseUpBeforeDirectoryCreationDoesNotStartEncoding() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let directory = BlockedDirectory()
        let encodeCount = Mutex(0)
        let released = DispatchSemaphore(value: 0)
        let store = QuickAccessDragFileStore(directory: temp, fileManager: directory, encoder: { _ in
            encodeCount.withLock { $0 += 1 }
            return Data([1])
        })
        let controller = AnnotationDragController(dragFileStore: store)
        defer { controller.close() }
        let image = try XCTUnwrap(context(width: 24, height: 24).makeImage())
        let view = dragSource(for: image, controller: controller) {
            controller.prepareIfNeeded(
                makeSnapshot: { image }, render: { _ in Self.dragPixel(released: released) },
                output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
                sourceAppName: nil, sourceWindowTitle: nil, template: nil
            )
        }
        view.mouseDown(with: try mouse(.leftMouseDown, x: 1))
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 16))
        await fulfillment(of: [directory.entered], timeout: 5)
        view.mouseUp(with: try mouse(.leftMouseUp, x: 16))
        directory.resume.signal()
        // Keep main-actor cleanup queued until the producer lets go of its input.
        XCTAssertEqual(released.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(encodeCount.withLock { $0 }, 0)
        XCTAssertNil(controller.readyDragForCurrentRevision())
        XCTAssertFalse(view.hasPendingPressState)
    }

    func testEditBeforePublishingCompletedDragDiscardsLateFileWithoutSwiftUIRefresh() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let encoding = expectation(description: "Encoding")
        let resume = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let store = QuickAccessDragFileStore(directory: temp, encoder: { _ in
            encoding.fulfill()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            return Data([1])
        })
        let image = try XCTUnwrap(context(width: 24, height: 24).makeImage())
        let session = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 24, height: 24)), sourceImage: image
        )
        let controller = AnnotationDragController(dragFileStore: store, editRevision: { session.editRevision })
        defer { controller.close() }
        controller.onPreparedReady = { _ in XCTFail("Published the previous edit") }
        controller.onPreparationFailed = { _ in XCTFail("Reported a stale failure") }
        controller.prepareIfNeeded(
            makeSnapshot: { image }, render: { _ in Self.dragPixel(released: released) },
            output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
            sourceAppName: nil, sourceWindowTitle: nil, template: nil
        )
        await fulfillment(of: [encoding], timeout: 5)
        resume.signal()
        // Finish writing but do not yield to the pending main-actor callback.
        XCTAssertEqual(released.wait(timeout: .now() + 5), .success)
        let urls = try FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(SavedScreenshotFile(urls.first))
        session.handleDocumentChanged()
        let removed = expectation(for: NSPredicate { _, _ in file.currentURL == nil }, evaluatedWith: nil)
        await fulfillment(of: [removed], timeout: 5)
        XCTAssertNil(controller.preparedDrag)
        XCTAssertNil(controller.preparationFailure)
    }

    func testFailedEncodingEndsTheGestureAndTheNextPressRetries() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let count = Mutex(0)
        let store = QuickAccessDragFileStore(directory: temp, encoder: { _ in
            count.withLock { n in
                n += 1
                return n == 1 ? nil : Data([1])
            }
        })
        let controller = AnnotationDragController(dragFileStore: store)
        defer { controller.close() }
        let image = try XCTUnwrap(context(width: 24, height: 24).makeImage())
        let view = dragSource(for: image, controller: controller) {
            controller.prepareIfNeeded(
                makeSnapshot: { image }, render: { $0 },
                output: ScreenshotOutputOptions(format: .png, quality: 0.9), date: Date(),
                sourceAppName: nil, sourceWindowTitle: nil, template: nil
            )
        }
        let failed = expectation(description: "First file rejected")
        let ready = expectation(description: "Retried on next press")
        controller.onPreparationFailed = { [weak view] failure in
            XCTAssertEqual(failure, .temporary)
            view?.failPendingDrag(failure)
            failed.fulfill()
        }
        controller.onPreparedReady = { _ in ready.fulfill() }
        defer { ToastPresenter.shared.dismissCurrent() }
        view.mouseDown(with: try mouse(.leftMouseDown, x: 1))
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 16))
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertFalse(view.hasPendingPressState)
        for x in 17...28 { view.mouseDragged(with: try mouse(.leftMouseDragged, x: CGFloat(x))) }
        view.mouseUp(with: try mouse(.leftMouseUp, x: 28))
        XCTAssertFalse(controller.isPreparing)
        XCTAssertEqual(count.withLock { $0 }, 1)
        view.mouseDown(with: try mouse(.leftMouseDown, x: 1))
        await fulfillment(of: [ready], timeout: 5)
        view.mouseUp(with: try mouse(.leftMouseUp, x: 1))
        XCTAssertEqual(count.withLock { $0 }, 2)
        XCTAssertNil(controller.preparationFailure)
        XCTAssertNotNil(controller.readyDragForCurrentRevision())
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 1), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
    }

    func testLongScreenshotPlansOnlyTheRequestedBitmap() throws {
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.aspectRatio = .widescreen16x9
        let layout = BeautifyLayout.compute(contentSize: CGSize(width: 1440, height: 12_000), settings: settings)
        let target = CGSize(width: 1280, height: 720)
        let plan = try XCTUnwrap(BeautifyRenderPlan(canvasSize: layout.canvasSize, outputSize: target))
        XCTAssertEqual(layout.canvasSize, CGSize(width: 21_600, height: 12_150))
        XCTAssertEqual(layout.imageRect, CGRect(x: 10_080, y: 75, width: 1440, height: 12_000))
        XCTAssertEqual(plan.bitmapSize, target)
        XCTAssertEqual(plan.outputSize, target)

        // Only plan these exports. Allocating their full canvases would defeat the budget test.
        XCTAssertNil(BeautifyRenderPlan(canvasSize: layout.canvasSize, outputSize: nil, budget: 1 << 30))
        for invalid in [
            CGSize(width: 16_384, height: 16_384), CGSize(width: CGFloat.infinity, height: 1),
            CGSize(width: 1, height: CGFloat.nan), CGSize(width: CGFloat.greatestFiniteMagnitude, height: 1)
        ] {
            XCTAssertNil(BeautifyRenderPlan(canvasSize: target, outputSize: invalid, budget: 1 << 30))
        }
        let strip = CGSize(width: 65_538, height: 20)
        XCTAssertEqual(BeautifyRenderPlan(canvasSize: strip, outputSize: nil)?.bitmapSize, strip)
    }

    func testPlainDownsizeOnlyNeedsRoomForTheOutputAndPreservesThePixelCrop() throws {
        let gray = try XCTUnwrap(CGContext(
            data: nil, width: 192, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        gray.setFillColor(gray: 1, alpha: 1)
        gray.fill(CGRect(x: 17, y: 224, width: 128, height: 80))
        let image = try XCTUnwrap(gray.makeImage())
        let resized = CGSize(width: 64, height: 80)
        // Simulate a source that exceeds the working budget without allocating it.
        let budget: UInt64 = 128 * 1024
        func snapshot(_ objects: [any AnnotationObject], crop: CGRect? = nil) -> AnnotationEditorView.RenderSnapshot {
            AnnotationEditorView.RenderSnapshot(
                sourceImage: image, objects: objects, cropRect: crop, beautifySettings: BeautifySettings(),
                precomputedBalanceRect: nil, outputSize: resized
            )
        }
        let plain = snapshot([])
        XCTAssertTrue(plain.fitsBitmapBudget(budget))
        XCTAssertTrue(plain.renderContent() === image)
        XCTAssertFalse(snapshot([DrawingProbe {}]).fitsBitmapBudget(budget))
        let crop = CGRect(x: 16.8, y: 16.2, width: 128.1, height: 160)
        let cropped = snapshot([], crop: crop)
        XCTAssertTrue(cropped.fitsBitmapBudget(budget))
        let reference = try XCTUnwrap(AnnotationRenderer.render(sourceImage: image, objects: [], cropRect: crop))
        let expected = try XCTUnwrap(ImageUtilities.resized(reference, width: 64, height: 80))
        let actual = try XCTUnwrap(AnnotationEditorView.renderOutputImage(from: cropped))
        XCTAssertEqual(actual.colorSpace, expected.colorSpace)
        XCTAssertEqual(try pixels(actual), try pixels(expected))
    }

    func testInvalidOutputSizeIsRejectedBeforeDrawingAnnotations() throws {
        let image = try XCTUnwrap(context(width: 32, height: 32).makeImage())
        let probe = DrawingProbe { XCTFail("The output cannot be allocated") }
        let snapshot = AnnotationEditorView.RenderSnapshot(
            sourceImage: image, objects: [probe], cropRect: nil,
            beautifySettings: BeautifySettings(), precomputedBalanceRect: nil,
            outputSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 1)
        )
        XCTAssertNil(AnnotationEditorView.renderOutputImage(from: snapshot))
    }

    func testOversizeNaturalFrameIsRejectedBeforeDrawingAnnotations() throws {
        let ctx = try context(width: 64, height: 20)
        let image = try XCTUnwrap(ctx.makeImage())
        let probe = DrawingProbe { XCTFail("The decorated frame cannot be allocated") }
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.shadowEnabled = false
        settings.padding = .greatestFiniteMagnitude
        let snapshot = AnnotationEditorView.RenderSnapshot(
            sourceImage: image, objects: [probe], cropRect: nil,
            beautifySettings: settings, precomputedBalanceRect: nil, outputSize: nil
        )
        XCTAssertNil(AnnotationEditorView.renderOutputImage(from: snapshot))

        settings.padding = 1
        settings.autoBalance = true
        let balanced = AnnotationEditorView.RenderSnapshot(
            sourceImage: image, objects: [], cropRect: nil, beautifySettings: settings,
            precomputedBalanceRect: CGRect(x: 4, y: 2, width: 24, height: 16), outputSize: nil
        )
        let output = try XCTUnwrap(AnnotationEditorView.renderOutputImage(from: balanced))
        XCTAssertEqual(output.width, 26)
        XCTAssertEqual(output.height, 18)
    }

    func testAllInOneRejectsAKnownOversizeFrameBeforeDrawingAnnotations() throws {
        let suite = "AllInOnePreflight.\(UUID())"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.autoBeautifyScreenshots = true
        var style = BeautifySettings()
        style.padding = .greatestFiniteMagnitude
        style.saveStyle(settings: settings)
        let session = AllInOneAnnotationSession(
            sourceImage: try XCTUnwrap(context(width: 32, height: 32).makeImage()),
            displayScale: 1, settings: settings
        )
        defer { session.invalidate() }
        session.document.addObject(DrawingProbe { XCTFail("The decorated frame cannot be allocated") })
        XCTAssertNil(session.renderedOutputImage(for: .copy))
    }

    func testNaturalOutputAndEnlargementKeepTheOriginalDrawingScale() throws {
        let natural = CGSize(width: 1590, height: 30_150)
        let plan = try XCTUnwrap(BeautifyRenderPlan(canvasSize: natural, outputSize: nil))
        XCTAssertEqual(plan.bitmapSize, natural)
        XCTAssertEqual(plan.outputSize, natural)

        let requested = CGSize(width: 641.4, height: 479.7)
        let original = CGSize(width: 320, height: 240)
        let enlarged = try XCTUnwrap(BeautifyRenderPlan(canvasSize: original, outputSize: requested))
        XCTAssertEqual(enlarged.bitmapSize, original)
        XCTAssertEqual(enlarged.outputSize, CGSize(width: 641, height: 480))
    }

    func testPlainResizeAndBeautifiedEnlargementSampleTheFinishedImage() throws {
        let ctx = try context(width: 71, height: 41)
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 0.7))
        ctx.fill(CGRect(x: 3, y: 5, width: 64, height: 32))
        let source = try XCTUnwrap(ctx.makeImage())
        var settings = BeautifySettings()
        settings.backgroundStyle = .gradient
        for enabled in [false, true] {
            settings.isEnabled = enabled
            let original = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: settings))
            if !enabled { XCTAssertTrue(original === source) }
            let target = enabled ? CGSize(width: 370, height: 300) : CGSize(width: 35, height: 21)
            let expected = try XCTUnwrap(ImageUtilities.resized(original, width: Int(target.width), height: Int(target.height)))
            let output = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: settings, outputSize: target))
            XCTAssertEqual(output.width, Int(target.width))
            XCTAssertEqual(output.height, Int(target.height))
            XCTAssertEqual(try pixels(output), try pixels(expected))
        }
    }

    func testResizingAfterCropAndBalanceKeepsRedactionsAndFineAnnotations() throws {
        let ctx = try context(width: 520, height: 340)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 520, height: 340))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 98, y: 202, width: 40, height: 40))
        let source = try XCTUnwrap(ctx.makeImage())
        let mask = PixelateObject(rect: CGRect(x: 90, y: 90, width: 56, height: 56), mode: .solid)
        mask.style.color = .black
        let line = LineObject(
            start: CGPoint(x: 180, y: 100), end: CGPoint(x: 350, y: 100), style: StrokeStyle(color: .black, lineWidth: 1)
        )
        let text = TextObject(
            text: "Capso", origin: CGPoint(x: 180, y: 124), fontSize: 32, style: StrokeStyle(color: .black)
        )
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.autoBalance = true
        settings.shadowEnabled = false
        settings.cornerRadius = 0
        settings.padding = 20
        settings.backgroundColor = .blue
        let snapshot = AnnotationEditorView.RenderSnapshot(
            sourceImage: source, objects: [mask, line, text], cropRect: CGRect(x: 20.2, y: 10.3, width: 470, height: 300),
            beautifySettings: settings.resolvedForBackgroundRendering(),
            precomputedBalanceRect: CGRect(x: 40, y: 50, width: 400, height: 200),
            outputSize: CGSize(width: 220, height: 120)
        )
        let result = try XCTUnwrap(AnnotationEditorView.renderOutputImage(from: snapshot))
        XCTAssertEqual(result.width, 220)
        XCTAssertEqual(result.height, 120)
        let rep = NSBitmapImageRep(cgImage: result)
        func color(_ x: Int, _ y: Int) throws -> NSColor {
            try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        }
        // The balanced region starts at (60,60) in the source. At half size its inset is 10.
        XCTAssertGreaterThan(try color(4, 4).blueComponent, 0.8)
        XCTAssertLessThan(try color(4, 4).redComponent, 0.3)
        XCTAssertGreaterThan(try color(11, 11).redComponent, 0.95)
        let masked = try (29...48).flatMap { y in try (29...48).map { x in try color(x, y) } }
        XCTAssertTrue(masked.allSatisfy {
            $0.redComponent + $0.greenComponent + $0.blueComponent < 0.03 && $0.alphaComponent == 1
        })
        XCTAssertLessThan(try (29...30).map { try color(90, $0).redComponent }.min() ?? 1, 0.9)
        let ink = try (42...66).flatMap { y in try (70...122).map { x in try color(x, y).redComponent } }
        XCTAssertGreaterThan(ink.filter { $0 < 0.6 }.count, 20)
    }

    func testResizedGlassDoesNotSamplePixelsUnderASolidRedaction() throws {
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .liquidGlass
        settings.aspectRatio = .widescreen16x9
        let ctx = try context(width: 320, height: 240)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))

        func rendered(with hiddenColor: CGColor) throws -> Data {
            ctx.setFillColor(hiddenColor)
            ctx.fill(CGRect(x: 84, y: 64, width: 152, height: 112))
            let mask = PixelateObject(rect: CGRect(x: 80, y: 60, width: 160, height: 120), mode: .solid)
            mask.style.color = .black
            let snapshot = AnnotationEditorView.RenderSnapshot(
                sourceImage: try XCTUnwrap(ctx.makeImage()), objects: [mask], cropRect: nil,
                beautifySettings: settings, precomputedBalanceRect: nil,
                outputSize: CGSize(width: 320, height: 180)
            )
            return try pixels(XCTUnwrap(AnnotationEditorView.renderOutputImage(from: snapshot)))
        }

        let red = try rendered(with: CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        let blue = try rendered(with: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        XCTAssertEqual(red, blue)
    }

    func testDirectGlassResizeMatchesTheEditorsCompositedP3Colors() throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 273, height: 663, bitsPerComponent: 8, bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.15, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 273, height: 663))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 91, y: 165, width: 182, height: 331))
        let image = try XCTUnwrap(ctx.makeImage())
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .liquidGlass
        settings.aspectRatio = .widescreen16x9
        let snapshot = AnnotationEditorView.RenderSnapshot(
            sourceImage: image, objects: [], cropRect: nil, beautifySettings: settings,
            precomputedBalanceRect: nil, outputSize: CGSize(width: 320, height: 180)
        )
        let composited = try XCTUnwrap(AnnotationRenderer.render(sourceImage: image, objects: []))
        let reference = try XCTUnwrap(BeautifyRenderer.render(
            image: composited, settings: settings, outputSize: snapshot.outputSize
        ))
        let result = try XCTUnwrap(AnnotationEditorView.renderOutputImage(from: snapshot))
        XCTAssertEqual(result.colorSpace, reference.colorSpace)
        let actual = try pixels(result)
        let expected = try pixels(reference)
        let total = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertLessThan(Double(total) / Double(actual.count), 1)
    }

    func testGlassStripeColorsTrackTheFullRenderAcrossBlurThresholds() throws {
        let ctx = try context(width: 720, height: 3450)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1))
        for x in stride(from: 0, to: ctx.width, by: 6) {
            ctx.fill(CGRect(x: x, y: 0, width: 3, height: ctx.height))
        }
        let source = try XCTUnwrap(ctx.makeImage())
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .liquidGlass
        settings.aspectRatio = .widescreen16x9
        let full = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: settings))
        func backdropBlue(_ image: CGImage) throws -> Double {
            let left = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 4, height: image.height)))
            let bgra = try pixels(left)
            let total = stride(from: 0, to: bgra.count, by: 4).reduce(0) { $0 + Int(bgra[$1]) }
            return Double(total) / Double(left.width * left.height)
        }
        for height in [180, 240, 360, 480] {
            let width = (height * 16 + 8) / 9
            var previous: Double?
            for w in (width - 1)...(width + 1) {
                let result = try XCTUnwrap(BeautifyRenderer.render(
                    image: source, settings: settings, outputSize: CGSize(width: w, height: height)
                ))
                let reference = try XCTUnwrap(ImageUtilities.resized(full, width: w, height: height))
                let blue = try backdropBlue(result)
                XCTAssertEqual(blue, try backdropBlue(reference), accuracy: 10, "\(w)×\(height)")
                if let previous { XCTAssertEqual(blue, previous, accuracy: 5, "\(w)×\(height)") }
                previous = blue
            }
        }
    }

    func testGlassExportKeepsItsEdgeBlurAcrossTheNaturalWidth() throws {
        let ctx = try context(width: 240, height: 720)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 30, height: ctx.height))
        let source = try XCTUnwrap(ctx.makeImage())
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .liquidGlass
        settings.padding = 40
        settings.shadowEnabled = false
        settings.cornerRadius = 0
        let means = try [319, 320, 321].map { width -> Double in
            let image = try XCTUnwrap(BeautifyRenderer.render(
                image: source, settings: settings, outputSize: CGSize(width: width, height: 800)
            ))
            let strip = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 20, height: 800)))
            let bytes = try pixels(strip)
            let total = stride(from: 0, to: bytes.count, by: 4).reduce(0) { $0 + Int(bytes[$1]) }
            return Double(total) / Double(strip.width * strip.height)
        }
        XCTAssertEqual(means[0], means[1], accuracy: 3)
        XCTAssertEqual(means[1], means[2], accuracy: 3)
    }

    func testGlassPreviewIsContinuousAcrossAdjacentCropHeights() throws {
        for (width, height, previewWidth) in [(120, 640, 120), (1440, 10312, 89)] {
            let ctx = try context(width: width, height: height + 1)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: ctx.width / 2, height: ctx.height))
            let source = try XCTUnwrap(ctx.makeImage())
            let previews = try [height, height + 1].map { h in
                try glassPreviewPixels(source, cropWidth: width, cropHeight: h, expectedWidth: previewWidth)
            }
            let differences = zip(previews[0], previews[1]).map { abs(Int($0) - Int($1)) }
            XCTAssertLessThanOrEqual(differences.max() ?? 0, 3, "Crop height \(height)")
        }
    }

    func testGlassPreviewKeepsHorizontalStripesStableWhenOnlyTheCropWidthChanges() throws {
        let ctx = try context(width: 132, height: 2560)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1))
        for y in stride(from: 0, to: ctx.height, by: 6) {
            ctx.fill(CGRect(x: 0, y: y, width: ctx.width, height: 3))
        }
        let source = try XCTUnwrap(ctx.makeImage())
        let left = try glassPreviewPixels(source, cropWidth: 124, cropHeight: ctx.height, expectedWidth: 31)
        let right = try glassPreviewPixels(source, cropWidth: 125, cropHeight: ctx.height, expectedWidth: 31)
        let differences = zip(left, right).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(differences.max() ?? 0, 3)
    }

    private func glassPreviewPixels(
        _ source: CGImage, cropWidth: Int, cropHeight: Int, expectedWidth: Int
    ) throws -> Data {
        let image = try XCTUnwrap(LiquidGlassPreviewRenderer.render(
            from: source, cropRect: CGRect(x: 0, y: 0, width: cropWidth, height: cropHeight)
        ))
        XCTAssertEqual(image.width, expectedWidth)
        XCTAssertEqual(image.height, 640)
        return try pixels(image)
    }

    func testReducedDecorationsMatchTheOriginalFramingWhenTheAspectRatioChanges() throws {
        let ctx = try context(width: 273, height: 663)
        ctx.setFillColor(CGColor(red: 0.9, green: 0.15, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 273, height: 663))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 91, y: 165, width: 182, height: 331))
        ctx.clear(CGRect(x: 111, y: 291, width: 52, height: 80))
        let source = try XCTUnwrap(ctx.makeImage())
        let target = CGSize(width: 320, height: 180)
        for style in BeautifyBackgroundStyle.allCases {
            var settings = BeautifySettings()
            settings.isEnabled = true
            settings.backgroundStyle = style
            settings.padding = 18
            settings.cornerRadius = 35
            let resolved = settings.resolvedForBackgroundRendering()
            let natural = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: resolved))
            let reference = try XCTUnwrap(ImageUtilities.resized(natural, width: 320, height: 180))
            let output = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: resolved, outputSize: target))
            XCTAssertEqual(output.colorSpace, reference.colorSpace)
            XCTAssertEqual(output.width, reference.width)
            XCTAssertEqual(output.height, reference.height)
            let expected = try pixels(reference)
            let actual = try pixels(output)
            let total = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(Double(total) / Double(actual.count), 3, "\(style)")

            if style == .none {
                let rep = NSBitmapImageRep(cgImage: output)
                func alpha(_ x: Int, _ y: Int) throws -> CGFloat {
                    try XCTUnwrap(rep.colorAt(x: x, y: y)).alphaComponent
                }
                XCTAssertLessThan(try alpha(2, 2), 0.01)
                XCTAssertLessThan(try alpha(46, 13), 0.5)
                XCTAssertGreaterThan(try alpha(150, 20), 0.99)
                XCTAssertLessThan(try alpha(160, 90), 0.1)
                XCTAssertGreaterThan(try alpha(160, 168), 0.1)
                XCTAssertGreaterThan(try alpha(160, 168), try alpha(160, 11))
            }
        }
    }

    func testWideShadowResizesWithDifferentHorizontalAndVerticalBlurKernels() throws {
        let ctx = try context(width: 273, height: 663)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 273, height: 663))
        let source = try XCTUnwrap(ctx.makeImage())
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.aspectRatio = .widescreen16x9
        settings.backgroundStyle = .none
        settings.padding = 18
        settings.cornerRadius = 35
        settings.shadowRadius = 20
        let natural = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: settings))
        // At this size, adjacent blur passes switch between rectangular and square kernels.
        let size = CGSize(width: 557, height: 219)
        let reference = try XCTUnwrap(ImageUtilities.resized(natural, width: 557, height: 219))
        let expected = try pixels(reference)
        let output = try XCTUnwrap(BeautifyRenderer.render(image: source, settings: settings, outputSize: size))
        XCTAssertEqual(output.width, 557)
        XCTAssertEqual(output.height, 219)
        let actual = try pixels(output)
        let alphaError = stride(from: 3, to: actual.count, by: 4).reduce(0) {
            $0 + abs(Int(actual[$1]) - Int(expected[$1]))
        }
        XCTAssertLessThan(Double(alphaError) / Double(output.width * output.height), 1)
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let ctx = try context(width: image.width, height: image.height)
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(ctx.data), count: ctx.bytesPerRow * ctx.height)
    }

    private func context(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
    }
}
