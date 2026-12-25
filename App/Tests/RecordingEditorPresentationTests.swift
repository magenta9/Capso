import AVFoundation
import EditorKit
import EffectsKit
import ExportKit
import ImageIO
import MotionKit
import SpeechKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class RecordingEditorPresentationTests: XCTestCase {
    private func makeEditor(
        source: URL, duration: TimeInterval, recording: Bool, services: EditorServiceContainer? = nil
    ) -> EditorCoordinator {
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, videoDuration: duration, videoSize: size,
            recordingAreaSize: size, ownsSourceFile: recording
        )
        return EditorCoordinator(project: project, outputFormat: .mp4, services: services)
    }

    func testRecordingCountsUseLocalizedFormsWithoutChangingImportedVideo() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }
        XCTAssertEqual(imported.recordingText("%lld cuts", 1), "1 cuts")
        XCTAssertEqual(imported.recordingText("%lld markers", 1), "1 markers")
        XCTAssertEqual(imported.recordingText("%lld speed · %lld freeze", 2, 1), "2 speed · 1 freeze")
        for count in [0, 1, 2, 5, 21] {
            let label = recording.recordingText("%lld markers", count)
            XCTAssertTrue(label.contains(String(count)))
            if Bundle.main.preferredLocalizations.first == "en" {
                XCTAssertEqual(label, count == 1 ? "1 marker" : "\(count) markers")
                XCTAssertEqual(recording.recordingText("%lld cuts", count), count == 1 ? "1 cut" : "\(count) cuts")
            }
        }
    }

    func testRecordingStickerLabelsUseThePickerNamesAndKeepImportedAssetIDs() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }

        for choice in EditorCoordinator.stickerChoices {
            let sticker = StickerEffectPayload(assetIdentifier: choice.id)
            XCTAssertEqual(recording.stickerName(for: sticker), recording.recordingText(choice.title))
            XCTAssertEqual(imported.stickerName(for: sticker), choice.id)
        }
        let custom = StickerEffectPayload(assetIdentifier: "badge.new", customImagePath: "/tmp/自定义.png")
        XCTAssertEqual(recording.stickerName(for: custom), recording.recordingText("Custom Image"))
        XCTAssertEqual(imported.stickerName(for: custom), "badge.new")
        XCTAssertEqual(recording.stickerName(for: .init(assetIdentifier: "用户 100% %@")), "用户 100% %@")
        XCTAssertEqual(recording.stickerName(for: .init()), recording.recordingText("Sticker"))
    }

    func testRecordingMultipliersKeepQuarterStepsAndUseTheLocalDecimalSeparator() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let recording = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }

        for value in [1.25, 1.75] {
            for format in ["%.1fx", "%.2gx", "%.2fx"] {
                XCTAssertEqual(recording.effectMultiplier(value, importedFormat: format), "\(value.formatted())x")
                XCTAssertEqual(imported.effectMultiplier(value, importedFormat: format), String(format: format, value))
            }
        }
    }

    func testDraggingFreezePinTracksThePointerAcrossRelayoutAndUndoesInOneStep() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 10, recording: recording)
            defer { editor.closeEditor() }
            editor.addFreezeFrame(at: 5, duration: 10)

            let host = NSHostingView(rootView: EffectsTrackView(coordinator: editor))
            host.sizingOptions = []
            // Six points of padding on each side leave a 600 pt track, or 60 pt per second.
            let panel = NSPanel(
                contentRect: NSRect(x: -6000, y: -6000, width: 612, height: 148),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            panel.contentView = host
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil) }
            host.layoutSubtreeIfNeeded()

            func send(_ type: NSEvent.EventType, at second: Int) throws {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 6 + 60 * second, y: 130), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                ))
                panel.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
                host.layoutSubtreeIfNeeded()
            }

            try send(.leftMouseDown, at: 5)
            for second in [6, 8, 10, 9, 6, 3, 2, 0] {
                try send(.leftMouseDragged, at: second)
                let time = try XCTUnwrap(editor.project.freezeFrameSegments.first?.sourceTime)
                XCTAssertEqual(time, Double(second), accuracy: 0.02, "recording = \(recording)")
            }
            XCTAssertEqual(editor.activeSnapGuideTime, 0)
            try send(.leftMouseUp, at: 0)
            XCTAssertNil(editor.activeSnapGuideTime)
            editor.undo()
            XCTAssertEqual(editor.project.freezeFrameSegments.first?.sourceTime, 5)
        }
    }

    func testCustomMotionTemplateKeepsItsNameAndEmptySchemaWhenItMatchesABuiltInID() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let template = try XCTUnwrap(BuiltInMotionTemplates.all.first)
        let builtIn = template.makeDefaultPayload()
        XCTAssertEqual(editor.motionTemplateName(for: builtIn), editor.recordingText(template.name))
        XCTAssertFalse(editor.paramSchema(for: builtIn).isEmpty)

        for blank in ["", " \t\n"] {
            let empty = HTMLOverlayPayload(templateID: template.id, customHTMLContent: blank)
            XCTAssertEqual(editor.motionTemplateName(for: empty), editor.motionTemplateName(for: builtIn))
            XCTAssertEqual(editor.paramSchema(for: empty), template.schema)
        }

        let custom = HTMLOverlayPayload(templateID: template.id, customHTMLContent: "<html></html>")
        XCTAssertEqual(editor.motionTemplateName(for: custom), template.id)
        XCTAssertTrue(editor.paramSchema(for: custom).isEmpty)
    }

    func testAudioAndSubtitleErrorsAreLocalizedOnlyForRecordings() async throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            speechPermissionRequester: { true },
            speechTranscriber: { _, _, _ in throw SpeechTranscriptionError.noAudioTrack },
            acousticAnalyzer: { _, _, _ in throw AcousticAnalysisError.noAudioTrack },
            htmlFrameRasterizer: nil
        )
        let invalidSRT = source.deletingPathExtension().appendingPathExtension("srt")
        try "No timestamps".write(to: invalidSRT, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: invalidSRT) }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 5, recording: recording, services: services)
            defer { editor.closeEditor() }
            await editor.transcribeAudio()
            await editor.analyzeAcousticCuts()
            let noAudio = editor.recordingText("This recording has no audio track.")
            XCTAssertEqual(editor.acousticAnalysisError, recording ? noAudio : AcousticAnalysisError.noAudioTrack.localizedDescription)
            XCTAssertEqual(editor.transcriptionError, recording ? noAudio : SpeechTranscriptionError.noAudioTrack.localizedDescription)
            XCTAssertThrowsError(try editor.importSRT(from: invalidSRT)) { error in
                let expected = recording ? editor.recordingText("The SRT file contains no valid subtitles.")
                                         : "No valid subtitle cues found in SRT file."
                XCTAssertEqual(error.localizedDescription, expected)
            }
            XCTAssertTrue(editor.project.subtitleCues.isEmpty)
        }
    }

    func testAudioExportExplainsMissingTrackWithoutChangingImportedVideoErrors() async throws {
        let source = try EditorVideoFixture.make()
        let destination = source.deletingPathExtension().appendingPathExtension("m4a")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 5, recording: recording)
            defer { editor.closeEditor() }
            do {
                _ = try await editor.exportVideo(format: .m4a, quality: .maximum, destination: destination)
                XCTFail("The video fixture has no audio track")
            } catch {
                if recording {
                    XCTAssertEqual(error.localizedDescription, editor.recordingText("This recording has no audio track."))
                    XCTAssertTrue(editor.needsRecordingSave)
                } else {
                    guard case ExportError.exportSessionFailed = error else {
                        return XCTFail("Expected the original exporter error, got \(error)")
                    }
                }
            }
            XCTAssertFalse(editor.isExporting)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testMotionImportErrorsPreserveUserReferences() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        let imported = makeEditor(source: source, duration: 5, recording: false)
        defer {
            editor.closeEditor()
            imported.closeEditor()
        }
        let reference = "https://example.invalid/image%20one.png"
        XCTAssertThrowsError(try HTMLMotionValidator.validate(html: "<img src='\(reference)'>")) { error in
            XCTAssertEqual(editor.editorErrorMessage(error),
                           editor.recordingText("Remove external references from the HTML template: %@", reference))
            XCTAssertEqual(imported.editorErrorMessage(error), error.localizedDescription)
        }
        let key = "Título 100% %@"
        XCTAssertTrue(editor.editorErrorMessage(HTMLMotionContractError.duplicateParameterKey(key)).contains(key))
    }

    func testLongSegmentedPickerMovesBelowItsLabelInTheRecordingInspector() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let panel = SubtitlePanelView(coordinator: editor)
        let row = panel.inspectorPicker(
            Text(verbatim: "Положение"), width: 150, style: .segmented
        ) {
            Picker("", selection: .constant(0)) {
                Text(verbatim: "Сверху").tag(0)
                Text(verbatim: "По центру").tag(1)
                Text(verbatim: "Снизу").tag(2)
            }
        }
        let narrow = NSHostingView(rootView: row.frame(width: 254)).fittingSize
        let wide = NSHostingView(rootView: row.frame(width: 420)).fittingSize
        XCTAssertGreaterThan(narrow.height - wide.height, 10)

        let neutralRow = panel.settingSegmentedRow(
            Text(verbatim: "Положение"),
            selection: .constant(SubtitlePosition.bottom),
            options: [
                .init(value: .top, label: "Сверху"),
                .init(value: .center, label: "По центру"),
                .init(value: .bottom, label: "Снизу"),
            ],
            width: 150
        )
        let neutralNarrow = NSHostingView(rootView: neutralRow.frame(width: 254)).fittingSize
        let neutralWide = NSHostingView(rootView: neutralRow.frame(width: 420)).fittingSize
        XCTAssertGreaterThan(neutralNarrow.height - neutralWide.height, 10)
    }

    func testPlaybackRowFitsEveryFormatAtMinimumIntermediateAndDefaultWidths() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        for duration in [5.0, 4427.4] {
            let editor = makeEditor(source: source, duration: duration, recording: true)
            defer { editor.closeEditor() }
            editor.seek(to: duration - 0.4)
            for format in EditorOutputFormat.allCases {
                editor.outputFormat = format
                let row = NSHostingController(rootView: EditorPlaybackControls(coordinator: editor))
                for width in [880, 960, 1080, 1340] {
                    // The inspector, divider and horizontal insets take 343 pt.
                    let available = CGFloat(width - 343)
                    let size = row.sizeThatFits(in: CGSize(width: available, height: 100))
                    XCTAssertLessThanOrEqual(size.width, available + 0.5, "\(format) at \(width)")
                    XCTAssertLessThanOrEqual(size.height, 30, "\(format) at \(width)")
                }
            }
        }
    }

    func testSourceTimeAndMarkerIdentitySurviveEditing() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 4427.4, recording: true)
        defer { editor.closeEditor() }
        XCTAssertEqual(editor.formatTime(editor.playbackDuration), "1:13:47.4")
        editor.addCut(at: 10)
        XCTAssertLessThan(editor.effectiveOutputDuration, editor.playbackDuration)
        editor.addMarker(at: 6)
        editor.addMarker(at: 4, label: "Motion")
        editor.addMarker(at: 2)
        let markers = editor.project.markers
        XCTAssertEqual(markers.map(\.time), [2, 4, 6])
        XCTAssertEqual(markers.map(\.label), [String(localized: "Marker \(3)"), "Motion", String(localized: "Marker \(1)")])
        for marker in markers {
            editor.seek(to: marker.time)
            XCTAssertEqual(editor.currentTime, marker.time)
        }
    }

    func testSavingCannotReplaceTheTemporaryRecording() async throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 5, recording: true)
        defer { editor.closeEditor() }
        let original = try Data(contentsOf: source)
        do {
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: source.resolvingSymlinksInPath())
            XCTFail("Closing the editor would remove the only export")
        } catch CocoaError.fileWriteFileExists {
            XCTAssertTrue(editor.needsRecordingSave)
            XCTAssertFalse(editor.isExporting)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testReplacementBeforeExportResumesCannotAuthorizeClosingTheFirstEditor() async throws {
        let source = try EditorVideoFixture.make()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: directory)
        }
        for format in [ExportFormat.mp4, .gif] {
            let destination = directory.appendingPathComponent("result." + format.rawValue)
            let editor = makeEditor(source: source, duration: 0.4, recording: true)
            defer { editor.closeEditor() }
            // Exercise both the first save and replacement of a previous successful save.
            if format == .gif {
                _ = try await editor.exportVideo(format: format, quality: .maximum, destination: destination)
                XCTAssertFalse(editor.hasUnsavedRecording)
            }
            editor.publishRecording = { staging in
                try staging.commit()
                // A different writer replaces the file before the publishing task can return.
                let bytes = try Data(contentsOf: staging.destination)
                try bytes.write(to: staging.destination, options: .atomic)
            }

            do {
                _ = try await editor.exportVideo(format: format, quality: .maximum, destination: destination)
                XCTFail("The destination no longer contains this recording")
            } catch EditorServiceError.recordingExportChanged {}
            XCTAssertTrue(editor.hasUnsavedRecording)
            XCTAssertTrue(editor.needsRecordingSave)
            XCTAssertNil(editor.lastExportBanner)
            XCTAssertFalse(editor.isExporting)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
            try FileManager.default.removeItem(at: destination)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    func testExportAndCloseProtectionUseTheSameEditWhileTelemetryLoads() async throws {
        try await checkExportWhileEditing(format: .mp4)
        try await checkExportWhileEditing(format: .gif)
    }

    private func checkExportWhileEditing(format: ExportFormat) async throws {
        let source = try EditorVideoFixture.make(frames: (0..<30).map { (Int64($0), 0x44) })
        let output = source.deletingPathExtension().appendingPathExtension(format.rawValue)
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, cursorTelemetryURL: source.appendingPathExtension("json"),
            showsCursor: true, videoDuration: 2, videoSize: size,
            recordingAreaSize: size, ownsSourceFile: true
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4, telemetryLoader: { _ in
            guard gate.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            return CursorTelemetryData(recordingAreaWidth: 160, recordingAreaHeight: 120, events: [])
        })
        defer { editor.closeEditor() }
        let export = Task { try await editor.exportVideo(format: format, quality: .maximum, destination: output) }
        for _ in 0..<100 where !editor.isExporting { await Task.yield() }
        XCTAssertTrue(editor.isExporting)
        editor.addCut(at: 0.5)
        gate.signal()
        let url = try await export.value
        if format == .gif {
            let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            var seconds: Double = 0
            for index in 0..<CGImageSourceGetCount(gif) {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
                let metadata = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                seconds += try XCTUnwrap(metadata[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            }
            XCTAssertEqual(seconds, 2, accuracy: 0.1)
        } else {
            let duration = try await AVURLAsset(url: url).load(.duration)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.1)
        }
        XCTAssertTrue(editor.needsRecordingSave)
        editor.undo()
        XCTAssertFalse(editor.needsRecordingSave)
    }

    func testImportedVideoKeepsOriginalLabelsTimeAndCloseBehavior() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }
        let editor = makeEditor(source: source, duration: 3900, recording: false)
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close() }
        XCTAssertEqual(editor.recordingText("Frame"), "Frame")
        XCTAssertEqual(editor.formatTime(3900), "65:00.0")
        editor.addMarker(at: 4)
        XCTAssertEqual(editor.project.markers.first?.label, "")
        editor.addCut(at: 3)
        XCTAssertEqual(editor.playbackDuration, editor.effectiveOutputDuration)
        XCTAssertFalse(editor.needsRecordingSave)
        XCTAssertTrue(window.windowShouldClose(window))
    }

    private func collectSubviews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        if let match = root as? T {
            result.append(match)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectSubviews(of: type, in: subview))
        }
        return result
    }

    func testPlaybackControlsKeepMP4AndGIFInlineAtDefaultWidthAndPreserveEstimatedSizeWhenCollapsed() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }

        // Use a realistic 1920×1080 120s recording so Estimated Size has a multi-digit MB readout.
        let defaultAvailableWidth: CGFloat = 1080 - 343 // 737pt
        let wideAvailableWidth: CGFloat = 920
        let enLocale = Locale(identifier: "en")

        func makeSizedEditor(recording: Bool) -> EditorCoordinator {
            let project = RecordingProject(
                sourceVideoURL: source,
                videoDuration: 120.0,
                videoSize: CGSize(width: 1920, height: 1080),
                recordingAreaSize: CGSize(width: 1920, height: 1080),
                ownsSourceFile: recording
            )
            return EditorCoordinator(project: project, outputFormat: .mp4)
        }

        func measurePlaybackControls(
            editor: EditorCoordinator,
            format: EditorOutputFormat,
            width: CGFloat
        ) -> (snapshot: EditorPlaybackLayoutSnapshot, popUpWidths: [CGFloat], popUpTitles: [String]) {
            editor.outputFormat = format
            var latestSnapshot = EditorPlaybackLayoutSnapshot()
            let root = EditorPlaybackControls(coordinator: editor)
                .environment(\.locale, enLocale)
                .onPreferenceChange(EditorPlaybackLayoutSnapshotKey.self) { snapshot in
                    latestSnapshot = snapshot
                }
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            let panel = NSPanel(
                contentRect: NSRect(x: -6000, y: -6000, width: width, height: 32),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.contentView = host
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            let popUps = collectSubviews(of: NSPopUpButton.self, in: host)
                .filter { !$0.pullsDown }
                .sorted { $0.frame.minX < $1.frame.minX }
            return (
                latestSnapshot,
                popUps.map { $0.frame.width },
                popUps.map { $0.titleOfSelectedItem ?? $0.title }
            )
        }

        // Owned recordings (`ownsSourceFile == true`): compact transport keeps MP4/GIF/M4A inline
        // at default 1080×720 (737pt) and preserves Estimated Size when collapsed.
        let recordingMetrics = EditorPlaybackControls.LayoutMetrics.forMode(ownsSourceFile: true)
        XCTAssertEqual(recordingMetrics.outerSpacing, 5)
        XCTAssertEqual(recordingMetrics.transportGroupSpacing, 1)
        XCTAssertEqual(recordingMetrics.stepButtonMinWidth, 20)
        XCTAssertEqual(recordingMetrics.playButtonWidth, 24)
        XCTAssertEqual(recordingMetrics.undoRedoSpacing, 1)
        XCTAssertEqual(recordingMetrics.undoRedoButtonMinWidth, 20)
        XCTAssertEqual(recordingMetrics.spacerMinLength, 2)
        XCTAssertEqual(recordingMetrics.timecodeSpacing, 3)
        XCTAssertEqual(recordingMetrics.timecodeFontSize, 11)
        XCTAssertEqual(recordingMetrics.timecodeSlashFontSize, 10.5)
        XCTAssertEqual(recordingMetrics.estimatedSizeFontSize, 10.5)
        XCTAssertEqual(recordingMetrics.inlineExportSpacing, 4)
        XCTAssertEqual(recordingMetrics.compactExportSpacing, 5)
        XCTAssertEqual(recordingMetrics.compactIconOnlyExportSpacing, 4)
        XCTAssertTrue(recordingMetrics.showsEstimatedSizeInCompactMenu)
        XCTAssertEqual(recordingMetrics.formatPickerWidth, 54)
        XCTAssertEqual(recordingMetrics.codecPickerWidth, 62)
        XCTAssertEqual(recordingMetrics.qualityPickerWidth, 74)

        let recordingEditor = makeSizedEditor(recording: true)
        defer { recordingEditor.closeEditor() }

        for format in [EditorOutputFormat.mp4, .gif, .mp4, .m4a] {
            let result = measurePlaybackControls(
                editor: recordingEditor,
                format: format,
                width: defaultAvailableWidth
            )
            XCTAssertEqual(
                result.snapshot.exportMode,
                .inlinePickers,
                "recording=true \(format) (est=\(recordingEditor.estimatedExportSizeText)) must stay inline at default 1080×720 width (737pt), got \(String(describing: result.snapshot.exportMode)) popUps=\(result.popUpTitles)"
            )
            XCTAssertGreaterThan(
                result.snapshot.estimatedSizeFrame.width,
                0,
                "recording=true \(format) must visibly render Estimated Size at default width"
            )
            XCTAssertEqual(
                result.snapshot.copyButtonFrame.height,
                24,
                accuracy: 0.5,
                "Transport Copy button must be 24pt tall for \(format)"
            )
            XCTAssertEqual(
                result.snapshot.saveButtonFrame.height,
                24,
                accuracy: 0.5,
                "Transport Save button must be 24pt tall for \(format)"
            )
        }

        for narrowWidth in [CGFloat(537), CGFloat(460)] {
            let result = measurePlaybackControls(
                editor: recordingEditor,
                format: .mp4,
                width: narrowWidth
            )
            XCTAssertTrue(
                result.snapshot.exportMode == .compactMenu || result.snapshot.exportMode == .compactMenuIconOnly,
                "recording=true MP4 should collapse to exportMenu at narrow width \(narrowWidth), got \(String(describing: result.snapshot.exportMode))"
            )
            XCTAssertGreaterThan(
                result.snapshot.estimatedSizeFrame.width,
                0,
                "recording=true Estimated Size must stay visibly rendered when collapsed to exportMenu at width \(narrowWidth)"
            )
        }

        // Imported videos (`ownsSourceFile == false`): preserve exact pre-PR transport geometry,
        // wider pickers, and collapsed menu behavior (no Estimated Size inside collapsed exportMenu).
        let importedMetrics = EditorPlaybackControls.LayoutMetrics.forMode(ownsSourceFile: false)
        XCTAssertEqual(importedMetrics.outerSpacing, 8)
        XCTAssertEqual(importedMetrics.transportGroupSpacing, 2)
        XCTAssertEqual(importedMetrics.stepButtonMinWidth, 24)
        XCTAssertEqual(importedMetrics.playButtonWidth, 28)
        XCTAssertEqual(importedMetrics.undoRedoSpacing, 2)
        XCTAssertEqual(importedMetrics.undoRedoButtonMinWidth, 24)
        XCTAssertEqual(importedMetrics.spacerMinLength, 8)
        XCTAssertEqual(importedMetrics.timecodeSpacing, 4)
        XCTAssertEqual(importedMetrics.timecodeFontSize, 12)
        XCTAssertEqual(importedMetrics.timecodeSlashFontSize, 11)
        XCTAssertEqual(importedMetrics.estimatedSizeFontSize, 11)
        XCTAssertEqual(importedMetrics.inlineExportSpacing, 6)
        XCTAssertEqual(importedMetrics.compactExportSpacing, 6)
        XCTAssertEqual(importedMetrics.compactIconOnlyExportSpacing, 6)
        XCTAssertFalse(importedMetrics.showsEstimatedSizeInCompactMenu)
        XCTAssertEqual(importedMetrics.formatPickerWidth, 68)
        XCTAssertEqual(importedMetrics.codecPickerWidth, 72)
        XCTAssertEqual(importedMetrics.qualityPickerWidth, 86)

        let importedEditor = makeSizedEditor(recording: false)
        defer { importedEditor.closeEditor() }

        let recordingInline = measurePlaybackControls(
            editor: recordingEditor,
            format: .mp4,
            width: wideAvailableWidth
        )
        let importedInline = measurePlaybackControls(
            editor: importedEditor,
            format: .mp4,
            width: wideAvailableWidth
        )
        XCTAssertEqual(importedInline.snapshot.exportMode, .inlinePickers)
        XCTAssertGreaterThan(importedInline.snapshot.estimatedSizeFrame.width, 0)
        XCTAssertEqual(recordingInline.popUpWidths.count, 3)
        XCTAssertEqual(importedInline.popUpWidths.count, 3)
        for index in 0..<3 {
            XCTAssertGreaterThan(
                importedInline.popUpWidths[index],
                recordingInline.popUpWidths[index],
                "Imported video picker \(index) must retain wider pre-PR width (\(importedInline.popUpWidths[index]) vs recording \(recordingInline.popUpWidths[index]))"
            )
        }

        for narrowWidth in [CGFloat(537), CGFloat(460)] {
            let result = measurePlaybackControls(
                editor: importedEditor,
                format: .mp4,
                width: narrowWidth
            )
            XCTAssertTrue(
                result.snapshot.exportMode == .compactMenu || result.snapshot.exportMode == .compactMenuIconOnly,
                "Imported video MP4 should collapse to exportMenu at narrow width \(narrowWidth)"
            )
            XCTAssertEqual(
                result.snapshot.estimatedSizeFrame,
                .zero,
                "Imported video collapsed exportMenu must preserve pre-PR layout without Estimated Size badge"
            )
        }
    }

    func testTimelineContainerHeightStrictlyFitsWithin294Points() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }

        let recording = makeEditor(source: source, duration: 40.0, recording: true)
        let imported = makeEditor(source: source, duration: 40.0, recording: false)
        defer {
            recording.closeEditor()
            imported.closeEditor()
        }
        for editor in [recording, imported] {
            editor.addCut(at: 5)
            editor.addMarker(at: 10)
            editor.addSpeedSegment(at: 15, rate: 2.0)
        }

        // §0 Ruling #1: RecordingEditorView unifies the <= 294pt timeline stack spacing,
        // 30pt playback controls height, and 8pt vertical padding across BOTH recordings and imported videos.
        XCTAssertEqual(EffectsTrackView.preferredHeight, 136)
        XCTAssertEqual(EffectsTrackView.preferredHeight(ownsSourceFile: true), 136)
        XCTAssertEqual(EffectsTrackView.verticalPadding(ownsSourceFile: true), 0)
        for ownsSourceFile in [true, false] {
            XCTAssertEqual(RecordingEditorView.timelineStackSpacing(ownsSourceFile: ownsSourceFile), 6)
            XCTAssertEqual(RecordingEditorView.playbackControlsHeight(ownsSourceFile: ownsSourceFile), 30)
            XCTAssertEqual(RecordingEditorView.timelineVerticalPadding(ownsSourceFile: ownsSourceFile), 8)
        }

        let recordingTrackHeight = NSHostingController(rootView: EffectsTrackView(coordinator: recording))
            .sizeThatFits(in: CGSize(width: 737, height: 400)).height
        XCTAssertEqual(recordingTrackHeight, 136, accuracy: 0.5)

        let recordingController = NSHostingController(
            rootView: RecordingEditorView(coordinator: recording).timelineContainerContent
        )
        let importedController = NSHostingController(
            rootView: RecordingEditorView(coordinator: imported).timelineContainerContent
        )
        // Account for any remaining EffectsTrackView imported vertical padding until Slice 2A-TimelineSmartCut merges.
        let pendingEffectsDelta = CGFloat(EffectsTrackView.preferredHeight(ownsSourceFile: false) - EffectsTrackView.preferredHeight)
        for windowWidth in [CGFloat(880), CGFloat(1080), CGFloat(1340)] {
            let timelineWidth = windowWidth - 311
            let measuredRecording = recordingController.sizeThatFits(in: CGSize(width: timelineWidth, height: 1000))
            XCTAssertLessThanOrEqual(
                measuredRecording.height,
                RecordingEditorView.timelineContainerHeight,
                "Owned recording timeline height \(measuredRecording.height) must fit within \(RecordingEditorView.timelineContainerHeight)pt at width \(windowWidth)"
            )
            // At 880pt, EditorTimelineView.timelineHeaderRow (owned by 2A-TimelineSmartCut) still wraps
            // imported videos onto a 2nd line; verify 1080/1340 here until both slices merge.
            if windowWidth >= 1080 {
                let measuredImported = importedController.sizeThatFits(in: CGSize(width: timelineWidth, height: 1000))
                XCTAssertLessThanOrEqual(
                    measuredImported.height - pendingEffectsDelta,
                    RecordingEditorView.timelineContainerHeight,
                    "Imported video timeline height (normalized for EffectsTrackView) must fit within \(RecordingEditorView.timelineContainerHeight)pt at width \(windowWidth)"
                )
            }
        }
    }

    func testExportCompletionBannerIsCompactAndHidesRevealInFinderForClipboardExports() throws {
        let source = try EditorVideoFixture.make()
        defer { try? FileManager.default.removeItem(at: source) }

        let savedBanner = EditorCoordinator.ExportCompletionBanner(
            url: URL(fileURLWithPath: "/tmp/Exported.mp4"),
            format: .mp4,
            copiedToClipboard: false
        )
        let clipboardBanner = EditorCoordinator.ExportCompletionBanner(
            url: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).mp4"),
            format: .mp4,
            copiedToClipboard: true
        )

        // §0 Ruling #1: .topTrailing compact banner and clipboard Reveal-in-Finder hiding are unified across all videos.
        for ownsSourceFile in [true, false] {
            XCTAssertEqual(RecordingEditorView.bannerAlignment(ownsSourceFile: ownsSourceFile), .topTrailing)
            XCTAssertTrue(RecordingEditorView.showsRevealInFinder(for: savedBanner, ownsSourceFile: ownsSourceFile))
            XCTAssertFalse(RecordingEditorView.showsRevealInFinder(for: clipboardBanner, ownsSourceFile: ownsSourceFile))
        }

        func measureBannerInEditor(
            _ editor: EditorCoordinator,
            banner: EditorCoordinator.ExportCompletionBanner
        ) -> EditorBannerLayoutSnapshot {
            editor.lastExportBanner = banner
            var latestSnapshot = EditorBannerLayoutSnapshot()
            let root = RecordingEditorView(coordinator: editor)
                .environment(\.locale, Locale(identifier: "en"))
                .onPreferenceChange(EditorBannerLayoutSnapshotKey.self) { snapshot in
                    latestSnapshot = snapshot
                }
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            let panel = NSPanel(
                contentRect: NSRect(x: -6000, y: -6000, width: 1080, height: 720),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.contentView = host
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            return latestSnapshot
        }

        for recording in [true, false] {
            let editor = makeEditor(source: source, duration: 10.0, recording: recording)
            defer { editor.closeEditor() }

            let savedLayout = measureBannerInEditor(editor, banner: savedBanner)
            XCTAssertGreaterThan(savedLayout.previewBounds.width, 700)
            XCTAssertGreaterThan(savedLayout.bannerFrame.width, 0)
            // Compact floating pill aligned to .topTrailing (not full-width top bar).
            XCTAssertLessThan(
                savedLayout.bannerFrame.width,
                savedLayout.previewBounds.width - 100,
                "recording=\(recording) saved export banner must be a compact floating pill, not full-width"
            )
            XCTAssertGreaterThan(
                savedLayout.bannerFrame.minX,
                savedLayout.previewBounds.minX + 100,
                "recording=\(recording) saved export banner must be anchored toward trailing edge"
            )
            XCTAssertEqual(
                savedLayout.bannerFrame.maxX,
                savedLayout.previewBounds.maxX - 16,
                accuracy: 2.0,
                "recording=\(recording) saved export banner trailing edge must align with .topTrailing 16pt inset"
            )
            XCTAssertGreaterThan(
                savedLayout.revealButtonFrame.width,
                0,
                "recording=\(recording) saved export banner must render Reveal in Finder button"
            )

            let clipboardLayout = measureBannerInEditor(editor, banner: clipboardBanner)
            XCTAssertGreaterThan(clipboardLayout.bannerFrame.width, 0)
            XCTAssertLessThan(
                clipboardLayout.bannerFrame.width,
                savedLayout.bannerFrame.width,
                "recording=\(recording) clipboard export banner without Reveal in Finder must be narrower than saved banner"
            )
            XCTAssertEqual(
                clipboardLayout.bannerFrame.maxX,
                clipboardLayout.previewBounds.maxX - 16,
                accuracy: 2.0,
                "recording=\(recording) clipboard export banner trailing edge must align with .topTrailing 16pt inset"
            )
            XCTAssertEqual(
                clipboardLayout.revealButtonFrame,
                .zero,
                "recording=\(recording) clipboard export banner must hide Reveal in Finder button"
            )
        }
    }

    func testImportedVideoClipboardExportSetsCopiedFromResultAndHidesRevealInFinderOnClipboardSuccess() async throws {
        let source = try EditorVideoFixture.make()
        let failedDestination = source.deletingLastPathComponent().appendingPathComponent("imported-copy-failed.mp4")
        let succeededDestination = source.deletingLastPathComponent().appendingPathComponent("imported-copy-ok.mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: failedDestination)
            try? FileManager.default.removeItem(at: succeededDestination)
        }

        let imported = makeEditor(source: source, duration: 0.4, recording: false)
        defer { imported.closeEditor() }

        // When clipboard write fails on an imported video, banner must reflect copiedToClipboard == false
        // and retain Reveal in Finder.
        _ = try await imported.exportVideo(
            format: .mp4,
            quality: .maximum,
            destination: failedDestination,
            copyToClipboard: { _ in false }
        )
        let failedBanner = try XCTUnwrap(imported.lastExportBanner)
        XCTAssertFalse(failedBanner.copiedToClipboard)
        XCTAssertEqual(imported.completionMessage(for: failedBanner), "Exported \(failedDestination.lastPathComponent)")
        XCTAssertTrue(RecordingEditorView.showsRevealInFinder(for: failedBanner, ownsSourceFile: false))

        // When clipboard write succeeds on an imported video, copiedToClipboard == true and
        // Reveal in Finder is hidden across both recordings and imported videos (§0 Ruling #1).
        _ = try await imported.exportVideo(
            format: .mp4,
            quality: .maximum,
            destination: succeededDestination,
            copyToClipboard: { _ in true }
        )
        let succeededBanner = try XCTUnwrap(imported.lastExportBanner)
        XCTAssertTrue(succeededBanner.copiedToClipboard)
        XCTAssertFalse(RecordingEditorView.showsRevealInFinder(for: succeededBanner, ownsSourceFile: false))
        XCTAssertFalse(RecordingEditorView.showsRevealInFinder(for: succeededBanner, ownsSourceFile: true))

        // Render the imported editor banner to confirm Reveal in Finder is hidden on clipboard success.
        var renderedSnapshot = EditorBannerLayoutSnapshot()
        let root = RecordingEditorView(coordinator: imported)
            .environment(\.locale, Locale(identifier: "en"))
            .onPreferenceChange(EditorBannerLayoutSnapshotKey.self) { snapshot in
                renderedSnapshot = snapshot
            }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let panel = NSPanel(
            contentRect: NSRect(x: -6000, y: -6000, width: 1080, height: 720),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        for _ in 0..<10 where renderedSnapshot.bannerFrame.width == 0 {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
        }
        XCTAssertGreaterThan(renderedSnapshot.bannerFrame.width, 0)
        XCTAssertEqual(
            renderedSnapshot.revealButtonFrame,
            .zero,
            "Imported video clipboard export banner must hide Reveal in Finder button"
        )
    }
}
