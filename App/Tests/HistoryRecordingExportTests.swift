import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import EditorKit
import EffectsKit
import ExportKit
import HistoryKit
import RecordingKit
import SharedKit
@testable import ShareKit
import Synchronization
import XCTest
@testable import Capso

private actor StubDestination: ShareDestination {
    let output: URL
    private(set) var uploads = 0
    private(set) var deleted: [String] = []
    private(set) var file: URL?
    private(set) var type: String?
    private var stall = false
    func setStalled(_ value: Bool) { stall = value }
    private var deleteFails = false
    private var onUpload: (@Sendable () throws -> Void)?

    init(output: URL) { self.output = output }

    func configure(deleteFails: Bool = false, onUpload: @escaping @Sendable () throws -> Void) {
        self.deleteFails = deleteFails
        self.onUpload = onUpload
    }

    nonisolated func publicURL(for key: String) -> URL? { URL(string: "https://example.invalid/\(key)")! }
    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        uploads += 1
        self.file = file
        type = contentType
        if stall {
            events.report(sent: 300, total: 1000)
            try await Task.sleep(for: .milliseconds(150))
            events.report(sent: 301, total: 1000)
            try await Task.sleep(for: .seconds(10))
        }
        try onUpload?()
        try FileManager.default.copyItem(at: file, to: output)
        return try XCTUnwrap(publicURL(for: key))
    }
    func delete(key: String) async throws {
        deleted.append(key)
        if deleteFails { throw ShareError.notConfigured }
    }
    func validateConfig() async throws {}
}

/// A remote write can finish even after its caller has been cancelled.
@MainActor
final class DelayedUploadDestination: ShareDestination {
    private(set) var keys: [String] = []
    private(set) var files: [URL] = []
    private(set) var deleted: [String] = []
    var onDelete: ((String) async -> Void)?
    private var requests: [Int: CheckedContinuation<Void, Error>] = [:]

    nonisolated func publicURL(for key: String) -> URL? {
        URL(string: "https://example.invalid/\(key)")
    }

    func upload(file: URL, key: String, contentType: String, events: UploadEvents) async throws -> URL {
        let index = keys.count
        keys.append(key)
        files.append(file)
        events.report(sent: 100, total: 100)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            requests[index] = continuation
        }
        return try XCTUnwrap(publicURL(for: key))
    }

    func delete(key: String) async throws {
        deleted.append(key)
        await onDelete?(key)
    }
    func validateConfig() async throws {}

    func finish(_ index: Int) {
        requests.removeValue(forKey: index)?.resume()
    }

    func fail(_ index: Int) {
        requests.removeValue(forKey: index)?.resume(throwing: ShareError.notConfigured)
    }

    func releaseAll() {
        for request in requests.values { request.resume(throwing: CancellationError()) }
        requests.removeAll()
    }

    func waitFor(
        _ description: String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
final class HistoryRecordingExportTests: XCTestCase {
    private struct Fixture {
        let history: HistoryCoordinator
        let entry: HistoryEntry
        let manifest: URL
        let output: URL
        var project: RecordingProject

        let board: NSPasteboard
        let stub: StubDestination
        var backup: URL { manifest.deletingLastPathComponent().appendingPathComponent("project-unreadable.json") }
        func file(_ name: String) -> URL { output.deletingLastPathComponent().appendingPathComponent(name) }

        func save(format: String = "mp4") throws {
            try CapsoProjectBundle.saveManifest(.init(
                outputFormat: format, exportQualityRawValue: "maximum",
                videoCodecRawValue: "h264", project: project
            ), to: manifest)
        }

        @MainActor
        func upload() async throws -> AVURLAsset {
            try save()
            _ = try await history.uploadEntry(entry)
            return AVURLAsset(url: output)
        }
    }

    private func fixture(mode: HistoryCaptureMode = .recording) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = try HistoryStore(directory: root)
        let entry = HistoryEntry(captureMode: mode, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumbnail.jpg", fullImageFileName: "rec.mov", fileSize: 0)
        let folder = store.entriesDirectory.appendingPathComponent(entry.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent(entry.fullImageFileName)
        let video = try await DualAudioFixture.make(
            audioTrackCount: 1, durationSeconds: 2, centerStripe: true,
            color: { @Sendable t in t >= 1 ? (1, 0, 0) : (0, 0, 0) },
            audio: { @Sendable _, t in Float(0.5 * sin(2 * Double.pi * 440 * t)) }
        )
        try FileManager.default.moveItem(at: video, to: source)
        try store.insert(entry)
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let policy = NetworkPolicy(isOffline: false)
        let history = HistoryCoordinator(settings: settings, store: store, networkPolicy: policy)
        let output = root.appendingPathComponent("upload.mp4")
        let stub = StubDestination(output: output)
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { @MainActor in board.releaseGlobally() }
        history.shareCoordinator = ShareCoordinator(pasteboard: board, destination: stub, networkPolicy: policy)
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: source, showsCursor: false, videoDuration: 2, videoSize: size,
            recordingAreaSize: size, backgroundStyle: BackgroundStyle(enabled: false),
            audioTracks: [AudioTrackMix(id: 0, label: "Audio")]
        )
        return Fixture(history: history, entry: entry, manifest: folder.appendingPathComponent("project.json"),
                       output: output, project: project, board: board, stub: stub)
    }

    private func pixel(_ asset: AVURLAsset, at time: Double, x: Int) async throws -> NSColor {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        return try XCTUnwrap(NSBitmapImageRep(cgImage: frame).colorAt(x: x, y: 60)?.usingColorSpace(.sRGB))
    }

    func testComposedMP4KeepsSnapshotAndReportsProgressAcrossRepeatedExports() async throws {
        var f = try await fixture()
        f.project.effectSegments = [.init(startTime: 0, endTime: 1, payload: .blur(.init()))]
        for background in [false, true] {
            let stages = Mutex<[ExportStage]>([])
            let fractions = Mutex<[Double]>([])
            let exporter = RecordingProjectExporter(project: f.project)
            let url = try await ForegroundMedia.$backgroundExport.withValue(background) {
                try await exporter.export(
                    format: .mp4, quality: .maximum, codec: .h264, destination: f.output,
                    progress: { value in fractions.withLock { $0.append(value) } },
                    status: { value in
                        XCTAssertEqual(ForegroundMedia.active, !background)
                        stages.withLock { $0.append(value.stage) }
                    }
                )
            }
            XCTAssertEqual(url, f.output)
            XCTAssertFalse(ForegroundMedia.active)
            XCTAssertEqual(stages.withLock { $0.first }, .preparing)
            XCTAssertEqual(stages.withLock { $0.last }, .finalizing)
            XCTAssertEqual(fractions.withLock { $0.last }, 1)
            let asset = AVURLAsset(url: url)
            let inside = try await pixel(asset, at: 0.5, x: 80)
            let outside = try await pixel(asset, at: 1.5, x: 80)
            XCTAssertLessThan(inside.blueComponent, 0.6)
            XCTAssertGreaterThan(outside.blueComponent, 0.9)
        }
    }

    func testCancellingCompositionAfterWorkerStartsKeepsDestination() async throws {
        var f = try await fixture()
        f.project.backgroundStyle.enabled = true
        let original = Data("existing file".utf8)
        try original.write(to: f.output)
        let exporter = RecordingProjectExporter(project: f.project)
        let task = Task {
            try await exporter.export(
                format: .mp4, quality: .maximum, codec: .h264, destination: f.output,
                progress: { _ in },
                status: { status in
                    if status.stage == .preparing { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled export published its result")
        } catch is CancellationError {
        } catch ExportError.cancelled {}
        XCTAssertTrue(task.isCancelled)
        XCTAssertFalse(ForegroundMedia.active)
        XCTAssertEqual(try Data(contentsOf: f.output), original)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.output.deletingLastPathComponent().path)
        XCTAssertFalse(files.contains { $0.hasPrefix(".capso-export-") })
    }

    func testCompositionFailureLeavesNoStagingFiles() async throws {
        var f = try await fixture()
        f.project.backgroundStyle.enabled = true
        f.project.sourceVideoURL = f.file("missing.mov")
        do {
            _ = try await RecordingProjectExporter(project: f.project).export(
                format: .mp4, quality: .maximum, codec: .h264, destination: f.output,
                progress: { _ in }, status: { _ in }
            )
            XCTFail("Missing source exported")
        } catch is ExportError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.output.path))
        let files = try FileManager.default.contentsOfDirectory(atPath: f.output.deletingLastPathComponent().path)
        XCTAssertFalse(files.contains { $0.hasPrefix(".capso-export-") })
    }

    func testUploadBlursStripeOnlyDuringEffect() async throws {
        var f = try await fixture()
        f.project.effectSegments = [.init(startTime: 0, endTime: 1, payload: .blur(.init()))]
        let asset = try await f.upload()
        let inside = try await pixel(asset, at: 0.5, x: 80)
        let outside = try await pixel(asset, at: 1.5, x: 80)
        XCTAssertLessThan(inside.blueComponent, 0.6)
        XCTAssertGreaterThan(outside.blueComponent, 0.9)
    }

    func testUploadCutsRedSegment() async throws {
        var f = try await fixture()
        f.project.trimRegions = [.init(startTime: 1, endTime: 2)]
        let asset = try await f.upload()
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.06)
        let last = try await pixel(asset, at: duration.seconds - 0.1, x: 20)
        XCTAssertLessThan(last.redComponent, 0.1)
    }

    func testUploadRemovesMutedTrack() async throws {
        var f = try await fixture()
        f.project.audioTracks[0].isMuted = true
        let asset = try await f.upload()
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 0)
    }

    private func fileOnBoard(_ board: NSPasteboard) throws -> URL {
        let value = try XCTUnwrap(board.string(forType: .fileURL))
        return try XCTUnwrap(URL(string: value))
    }

    private func rgba(_ image: CGImage) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: image.height * context.bytesPerRow)
    }

    private func assertSameVideo(_ actual: [Data], _ expected: [Data]) {
        XCTAssertEqual(actual.count, expected.count)
        for (frame, pair) in zip(actual, expected).enumerated() {
            let (a, b) = pair
            guard a.count == b.count, !a.isEmpty else { return XCTFail("Frame \(frame) size mismatch") }
            // H.264 can round a single channel differently. Check RGB error at every
            // pixel for missing overlays and across the frame for color shifts.
            var peak = 0
            var total = 0
            for offset in stride(from: 0, to: a.count, by: 4) {
                var squared = 0
                for channel in offset..<(offset + 3) {
                    let delta = Int(a[channel]) - Int(b[channel])
                    squared += delta * delta
                }
                peak = max(peak, squared)
                total += squared
            }
            XCTAssertLessThanOrEqual(sqrt(Double(peak) / 3), 8, "Peak RGB error at frame \(frame)")
            XCTAssertLessThanOrEqual(sqrt(Double(total) / Double(a.count / 4 * 3)), 1, "RGB RMS at frame \(frame)")
        }
    }

    private func frames(_ file: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Data] = []
        for step in 0..<5 {
            let time = CMTime(seconds: (Double(step) + 0.5) * duration.seconds / 5, preferredTimescale: 600)
            let image = try await generator.image(at: time).image
            result.append(try rgba(image))
        }
        return result
    }

    func testAllOutputsMatchEditorAtFiveFramesAndUseFreshClipboardFiles() async throws {
        var f = try await fixture()
        f.project.effectSegments = [
            .init(startTime: 0, endTime: 0.7, payload: .blur(.init())),
            .init(startTime: 1, endTime: 2, payload: .speed(.init(rate: 2)))
        ]
        f.project.trimRegions = [.init(startTime: 0.75, endTime: 1)]
        f.project.audioTracks[0].isMuted = true
        let editor = EditorCoordinator(project: f.project, outputFormat: .mp4)
        let reference = try await editor.exportVideo(
            format: .mp4, quality: .maximum, destination: f.file("editor.mp4")
        )
        let expected = try await frames(reference)
        let duration = try await AVURLAsset(url: reference).load(.duration)
        _ = try await f.upload()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await f.history.copyRecording(f.entry, pasteboard: board, directory: f.file("clipboard"))
        let copy = try fileOnBoard(board)
        try await f.history.saveRecording(f.entry, to: f.file("save.mp4"))
        for file in [copy, f.output, f.file("save.mp4")] {
            let actual = try await frames(file)
            let asset = AVURLAsset(url: file)
            let length = try await asset.load(.duration)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertEqual(length.seconds, duration.seconds, accuracy: 0.001)
            XCTAssertTrue(audio.isEmpty)
            assertSameVideo(actual, expected)
        }
        try await f.history.copyRecording(f.entry, pasteboard: board, directory: f.file("clipboard"))
        XCTAssertNotEqual(try fileOnBoard(board), copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testThreeStatesAndLegacyLink() async throws {
        let f = try await fixture()
        var legacy = f.entry
        legacy.cloudURL = "https://example.invalid/old.mp4"
        XCTAssertEqual(f.history.recordingState(legacy), .untouched)
        XCTAssertFalse(f.history.hasOlderLink(legacy))
        try Data().write(to: f.backup)
        XCTAssertEqual(f.history.recordingState(legacy), .unreadable)
        XCTAssertEqual(f.history.recordingExports.version(at: f.manifest), "unreadable")
        XCTAssertTrue(f.history.hasOlderLink(legacy))
        _ = try await f.upload()
        XCTAssertEqual(f.history.recordingState(legacy), .edited)
        XCTAssertTrue(f.history.hasOlderLink(legacy))
        let updated = try XCTUnwrap(f.history.entries.first)
        XCTAssertEqual(updated.cloudVersion, HistoryRecordingExport.digest(try Data(contentsOf: f.manifest)))
        XCTAssertFalse(f.history.hasOlderLink(updated))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.backup.path))
    }

    func testEveryFailureStopsAllThreeOutputs() async throws {
        enum Failure: CaseIterable { case invalid, newer, renamed, missing, flush, exporter }
        for failure in Failure.allCases {
            let f = try await fixture()
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("untouched", forType: .string)
            try f.save()
            switch failure {
            case .invalid: try Data("invalid".utf8).write(to: f.manifest)
            case .newer: try Data(#"{"schemaVersion":9000}"#.utf8).write(to: f.manifest)
            case .renamed: try FileManager.default.moveItem(at: f.manifest, to: f.backup)
            case .missing: try FileManager.default.removeItem(at: f.project.sourceVideoURL)
            case .flush: f.history.recordingExports.flushEdits = { _ in false }
            case .exporter: try Data("invalid".utf8).write(to: f.project.sourceVideoURL)
            }
            let manifest = failure == .renamed ? f.backup : f.manifest
            let before = try Data(contentsOf: manifest)
            let actions: [@MainActor () async throws -> Void] = [
                { _ = try await f.history.uploadEntry(f.entry) },
                { try await f.history.copyRecording(f.entry, pasteboard: board, directory: f.file("clipboard")) },
                { try await f.history.saveRecording(f.entry, to: f.file("save.mp4")) }
            ]
            for action in actions {
                do {
                    try await action()
                    XCTFail("Delivered despite \(failure)")
                } catch let error as RecordingDeliveryError {
                    switch (failure, error) {
                    case (.invalid, .unreadable), (.newer, .unreadable), (.renamed, .unreadable),
                         (.missing, .missing), (.flush, .cannotSave), (.exporter, .exportFailed): break
                    default: XCTFail("Unexpected error for \(failure): \(error)")
                    }
                }
            }
            XCTAssertEqual(board.string(forType: .string), "untouched")
            XCTAssertEqual(try Data(contentsOf: manifest), before)
            XCTAssertNil(f.history.recordingExports.phases[f.entry.id])
            for url in [f.output, f.file("save.mp4"), f.file("clipboard")] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
            let calls = await f.stub.uploads
            XCTAssertEqual(calls, 0)
        }
    }

    func testPendingEditorChangesAreFlushedAndInvalidateTheLink() async throws {
        let f = try await fixture()
        let editor = EditorCoordinator(project: f.project, outputFormat: .mp4, persistenceTarget: .historyManifest(f.manifest))
        let manifest = f.manifest
        f.history.recordingExports.flushEdits = { url in
            XCTAssertEqual(url.standardizedFileURL.path, manifest.standardizedFileURL.path)
            editor.endEditTransaction()
            return editor.flushPendingProjectSave()
        }
        editor.setAudioTrackMuted(id: 0, isMuted: true)
        _ = try await f.history.uploadEntry(f.entry)
        let tracks = try await AVURLAsset(url: f.output).loadTracks(withMediaType: .audio)
        XCTAssertTrue(tracks.isEmpty)
        let updated = try XCTUnwrap(f.history.entries.first)
        XCTAssertFalse(f.history.hasOlderLink(updated))
        editor.setAudioTrackMuted(id: 0, isMuted: false)
        XCTAssertTrue(editor.flushPendingProjectSave())
        XCTAssertTrue(f.history.hasOlderLink(updated))
    }

    func testMidUploadChangeAndCloudDeletionFailureKeepOriginalSnapshotLink() async throws {
        var f = try await fixture()
        f.project.audioTracks[0].isMuted = true
        try f.save()
        let digest = HistoryRecordingExport.digest(try Data(contentsOf: f.manifest))
        var previous = f.entry
        previous.cloudURL = "https://example.invalid/old.mp4"
        let changed = try await fixture()
        try changed.save()
        let data = try Data(contentsOf: changed.manifest)
        let target = f.manifest
        await f.stub.configure(deleteFails: true) { try data.write(to: target, options: .atomic) }
        let link = try await f.history.uploadEntry(previous, deletePrevious: true)
        let updated = try XCTUnwrap(f.history.entries.first)
        XCTAssertEqual(updated.cloudURL, link.absoluteString)
        XCTAssertEqual(updated.cloudVersion, digest)
        XCTAssertTrue(f.history.hasOlderLink(updated))
        let tracks = try await AVURLAsset(url: f.output).loadTracks(withMediaType: .audio)
        XCTAssertTrue(tracks.isEmpty)
        let deleted = await f.stub.deleted
        XCTAssertEqual(deleted, ["old.mp4"])
        XCTAssertNotNil(f.history.recordingExports.notices[f.entry.id])
        let temporary = await f.stub.file
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary).path))
    }

    func testFailedReplacementDoesNotDeleteOldFile() async throws {
        let f = try await fixture()
        try f.save()
        var previous = f.entry
        previous.cloudURL = "https://example.invalid/old.mp4"
        f.history.setCloudURL(id: f.entry.id, url: try XCTUnwrap(previous.cloudURL))
        await f.stub.configure { throw ShareError.notConfigured }
        do {
            _ = try await f.history.uploadEntry(previous, deletePrevious: true)
            XCTFail("Unexpected success")
        } catch ShareError.notConfigured {}
        let deleted = await f.stub.deleted
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(f.history.entries.first?.cloudURL, previous.cloudURL)
    }

    func testCopyUntouchedGIFRendersAnAnimatedFileAndPreservesTheMovie() async throws {
        let f = try await fixture(mode: .gif)
        let original = try Data(contentsOf: f.project.sourceVideoURL)
        let directory = f.file("clipboard")
        try await f.history.copyRecording(f.entry, pasteboard: f.board, directory: directory)
        let copy = try fileOnBoard(f.board)
        XCTAssertEqual(copy.deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertEqual(copy.pathExtension, "gif")
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(gif) as String?, UTType.gif.identifier)
        XCTAssertGreaterThan(CGImageSourceGetCount(gif), 1)
        XCTAssertEqual(try Data(contentsOf: f.project.sourceVideoURL), original)
        XCTAssertNil(f.history.recordingExports.phases[f.entry.id])
    }

    private func startEditorCopy(
        _ editor: EditorCoordinator, to board: NSPasteboard, directory: URL
    ) async throws -> Task<Void, Error> {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let version = board.changeCount
        let copy = Task {
            try await editor.copyExport(to: board, ifUnchangedSince: version, directory: directory)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while !editor.isExporting && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(editor.isExporting)
        return copy
    }

    func testEditorCopyKeepsNewerClipboardContentsAndAllowsRetry() async throws {
        let f = try await fixture()
        let editor = EditorCoordinator(project: f.project, outputFormat: .mp4)
        let directory = f.file("editor-clipboard")
        var closes = 0
        editor.onClose = { closes += 1 }
        let copy = try await startEditorCopy(editor, to: f.board, directory: directory)
        f.board.clearContents()
        XCTAssertTrue(f.board.setString("newer content", forType: .string))
        do {
            try await copy.value
            XCTFail("Replaced newer clipboard contents")
        } catch is CancellationError {}
        XCTAssertEqual(f.board.string(forType: .string), "newer content")
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

        try await editor.copyExport(to: f.board, ifUnchangedSince: f.board.changeCount, directory: directory)
        let url = try fileOnBoard(f.board)
        XCTAssertEqual(url.pathExtension, "mp4")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path))
        XCTAssertEqual(closes, 1)
    }

    func testClosingEditorDuringCopyLeavesClipboardAndNoTemporaryFile() async throws {
        let f = try await fixture()
        let editor = EditorCoordinator(project: f.project, outputFormat: .mp4)
        let window = RecordingEditorWindow(coordinator: editor)
        let directory = f.file("editor-clipboard")
        f.board.clearContents()
        XCTAssertTrue(f.board.setString("keep", forType: .string))
        let version = f.board.changeCount
        let copy = try await startEditorCopy(editor, to: f.board, directory: directory)
        window.close()
        if case .success = await copy.result { XCTFail("Copied from a closed editor") }
        XCTAssertEqual(f.board.changeCount, version)
        XCTAssertEqual(f.board.string(forType: .string), "keep")
        XCTAssertFalse(editor.isExporting)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testHistoryCopyDoesNotOverwriteNewerClipboardContentsDuringRendering() async throws {
        let f = try await fixture(mode: .gif)
        let board = f.board
        let directory = f.file("clipboard")
        var staging: URL?
        f.history.recordingExports.renderFile = { _, file, _ in
            staging = file
            try Data("render".utf8).write(to: file)
            board.clearContents()
            board.setString("later copy", forType: .string)
        }
        do {
            try await f.history.copyRecording(f.entry, pasteboard: board, directory: directory)
            XCTFail("The new clipboard item was replaced")
        } catch RecordingDeliveryError.copyFailed {}
        XCTAssertEqual(board.string(forType: .string), "later copy")
        XCTAssertNil(f.history.recordingExports.phases[f.entry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(staging).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testUntouchedRecordingAlreadyInOutputFormatCopiesTheStoredFile() async throws {
        let f = try await fixture()
        let output = f.file("ready.mp4")
        try await f.history.saveRecording(f.entry, to: output)
        let id = UUID()
        let task = try XCTUnwrap(f.history.enqueueRecording(
            url: output, mode: .recording, entryID: id, cursorTelemetryURL: nil, cameraVideoURL: nil,
            info: nil, agentSource: nil
        ))
        let result = await task.value
        let stored = try XCTUnwrap(result)
        let entry = try XCTUnwrap(f.history.entry(id: id))
        try await f.history.copyRecording(entry, pasteboard: f.board, directory: f.file("clipboard"))
        XCTAssertEqual(try fileOnBoard(f.board).standardizedFileURL.path, stored.standardizedFileURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("clipboard").path))
    }

    private func recordedProject(_ f: Fixture) async throws -> RecordingProject {
        let dir = f.manifest.deletingLastPathComponent()
        let cursor = dir.appendingPathComponent("cursor.json")
        let camera = dir.appendingPathComponent("camera.mov")
        let info = HistoryRecordingInfo(showsCursor: true, recordingAreaWidth: 80, recordingAreaHeight: 60)
        try JSONEncoder().encode(info).write(to: dir.appendingPathComponent("recording.json"))
        let telemetry = CursorTelemetryData(recordingAreaWidth: 80, recordingAreaHeight: 60, events: [
            CursorEvent(timestamp: 0, x: 0.1, y: 0.2, type: .move),
            CursorEvent(timestamp: 1, x: 0.4, y: 0.4, type: .move)
        ])
        try JSONEncoder().encode(telemetry).write(to: cursor)
        let track = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 2,
                                                    color: { @Sendable _ in (0, 1, 0) })
        try FileManager.default.moveItem(at: track, to: camera)
        var project = f.project
        project.recordingAreaSize = CGSize(width: 80, height: 60)
        project.showsCursor = true
        project.cursorTelemetryURL = cursor
        project.cameraVideoURL = camera
        project.cameraOverlay = CameraOverlayStyle(cameraShape: .circle, mirrored: true, enabled: true)
        return project
    }

    func testUntouchedHistoryOutputsMatchTheEditorWithSeparateCursorAndCameraTracks() async throws {
        let f = try await fixture()
        let project = try await recordedProject(f)
        try await assertUntouchedOutputs(f, entry: f.entry, project: project)
    }

    func testEditorSaveAndCopyUseTheNewBundleAfterTheOriginalIsRemoved() async throws {
        let f = try await fixture()
        let project = try await recordedProject(f)
        let first = f.file("First.capso")
        let second = f.file("Second.capso")
        try CapsoProjectBundle.saveBundle(.init(outputFormat: "mp4", project: project), to: first)
        let editor = EditorCoordinator(
            project: try CapsoProjectBundle.loadBundle(at: first).project,
            outputFormat: .mp4, persistenceTarget: .projectBundle(first)
        )
        try editor.saveProjectBundle(to: second)
        try FileManager.default.removeItem(at: first)
        editor.setHeadTrim(to: 0.25)

        let reference = EditorCoordinator(project: project, outputFormat: .mp4)
        reference.setHeadTrim(to: 0.25)
        let expected = try await frames(reference.exportVideo(
            format: .mp4, quality: .maximum, destination: f.file("reference.mp4")
        ))
        let saved = try await editor.exportVideo(
            format: .mp4, quality: .maximum, destination: f.file("save.mp4")
        )
        try await editor.copyExport(
            to: f.board, ifUnchangedSince: f.board.changeCount, directory: second.deletingLastPathComponent()
        )
        for file in [saved, try fileOnBoard(f.board)] {
            let actual = try await frames(file)
            assertSameVideo(actual, expected)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: second).project.trimRegions.first?.endTime, 0.25)
    }

    private func startEditorDelivery(
        _ f: Fixture, project: RecordingProject, profile: RecordingProfile,
        copy: Bool = false, edit: @escaping () throws -> Void = {}
    ) async throws -> (RecordingCard, UploadActivity) {
        let settings = f.history.settings
        settings.cloudShareAutoUploadEnabled = true
        let recorder = RecordingCoordinator(settings: settings)
        let capture = CaptureCoordinator(settings: settings)
        defer { withExtendedLifetime(capture) {} }
        recorder.captureCoordinator = capture
        recorder.historyCoordinator = f.history
        let result = RecordingResult(fileURL: project.sourceVideoURL, duration: 2,
                                     format: profile.format == .gif ? .gif : .video,
                                     size: project.recordingAreaSize, showsCursorInEditor: project.showsCursor)
        let card = recorder.makeRecordingCard(result, thumbnail: nil, pixels: project.videoSize, profile: profile,
                                              cursor: project.cursorTelemetryURL.flatMap(DeliveryFileSnapshot.init),
                                              camera: project.cameraVideoURL.flatMap(DeliveryFileSnapshot.init))
        if copy {
            card.automaticCopy = Task {
                do { try await card.copy(to: f.board); return true }
                catch { return false }
            }
        }
        await recorder.finishRecording(card, completion: .editor, profile: profile, entryID: f.entry.id, screen: nil) { _ in
            do { try edit() } catch { XCTFail("Could not update the recording: \(error)") }
        }
        return (card, try XCTUnwrap(f.history.uploads[f.entry.id]))
    }

    func testAutomaticEditorUploadUsesRecordedTracksAndIgnoresLaterEdits() async throws {
        var f = try await fixture()
        let project = try await recordedProject(f)
        let profile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24, completion: .editor)
        let (_, upload) = try await startEditorDelivery(f, project: project, profile: profile) {
            f.project.trimRegions = [.init(startTime: 0, endTime: 1)]
            try f.save()
        }
        _ = try await upload.value()
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        let reference = try await editor.exportVideo(
            format: .mp4, quality: .maximum, destination: f.file("editor.mp4")
        )
        let expected = try await frames(reference)
        let actual = try await frames(f.output)
        assertSameVideo(actual, expected)
        XCTAssertEqual(f.history.entry(id: f.entry.id)?.cloudVersion, "raw")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.manifest.path))
    }

    func testAutomaticUploadRejectsAReplacedCameraTrack() async throws {
        let f = try await fixture()
        let project = try await recordedProject(f)
        let camera = try XCTUnwrap(project.cameraVideoURL)
        let profile = RecordingProfile(format: .mp4, resolution: .hd720, fps: 24, completion: .editor)
        let (_, upload) = try await startEditorDelivery(f, project: project, profile: profile) {
            try Data("replacement".utf8).write(to: camera, options: .atomic)
        }
        do {
            _ = try await upload.value()
            XCTFail("Uploaded a replacement camera track")
        } catch CocoaError.fileReadNoSuchFile {}
        let calls = await f.stub.uploads
        XCTAssertEqual(calls, 0)
        XCTAssertNil(f.history.entry(id: f.entry.id)?.cloudURL)
        XCTAssertNil(f.board.string(forType: .string))
    }

    private func recordedKeys(_ f: Fixture) throws -> URL {
        let telemetry = CursorTelemetryData(
            recordingAreaWidth: 160, recordingAreaHeight: 120,
            events: [CursorEvent(timestamp: 0, x: 0.12, y: 0.2, type: .move)],
            keystrokes: [KeystrokeEvent(timestamp: 0.1, label: "⌘S", isCommand: true)]
        )
        let cursor = f.file("cursor.json")
        try JSONEncoder().encode(telemetry).write(to: cursor)
        return cursor
    }

    func testAutomaticGIFCopyAndUploadShareRecordedKeysWithThePointerHidden() async throws {
        let f = try await fixture(mode: .gif)
        let profile = RecordingProfile(format: .gif, resolution: .gif720, fps: 10, completion: .editor)
        var project = f.project
        project.cursorTelemetryURL = try recordedKeys(f)
        project.gifFrameRate = profile.gifFrameRate
        let (card, upload) = try await startEditorDelivery(f, project: project, profile: profile, copy: true)
        defer {
            if let url = card.renderedURL {
                try? FileManager.default.removeItem(at: url)
                rmdir(url.deletingLastPathComponent().path)
            }
        }
        let link = try await upload.value()
        let copied = await card.automaticCopy?.value
        XCTAssertEqual(copied, true)
        XCTAssertEqual(f.board.string(forType: .string), link.absoluteString)
        let type = await f.stub.type
        XCTAssertEqual(type, "image/gif")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(card.renderedURL)), try Data(contentsOf: f.output))
        let editor = EditorCoordinator(project: project, outputFormat: .gif)
        let reference = try await editor.exportVideo(
            format: .gif, quality: profile.exportQuality, destination: f.file("reference.gif")
        )
        try assertSameGIF(f.output, reference)
    }

    func testHistoryRendersRecordedKeysWithoutShowingTheHiddenPointer() async throws {
        let f = try await fixture()
        let video = f.file("screen.mp4")
        try await f.history.saveRecording(f.entry, to: video)
        let cursor = try recordedKeys(f)
        let id = UUID()
        let info = HistoryRecordingInfo(showsCursor: false, recordingAreaWidth: 160, recordingAreaHeight: 120)
        let insertion = try XCTUnwrap(f.history.enqueueRecording(
            url: video, mode: .recording, entryID: id, cursorTelemetryURL: cursor,
            cameraVideoURL: nil, info: info, agentSource: nil
        ))
        let result = await insertion.value
        let entry = try XCTUnwrap(f.history.entry(id: id))
        var project = f.project
        project.sourceVideoURL = try XCTUnwrap(result)
        project.cursorTelemetryURL = cursor
        project.showsCursor = false
        try await assertUntouchedOutputs(f, entry: entry, project: project)
    }

    private func assertUntouchedOutputs(_ f: Fixture, entry: HistoryEntry, project: RecordingProject) async throws {
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        let reference = try await editor.exportVideo(
            format: .mp4, quality: .maximum, destination: f.file("editor.mp4")
        )
        let expected = try await frames(reference)
        let raw = try await frames(project.sourceVideoURL)
        XCTAssertNotEqual(raw, expected)
        try await f.history.copyRecording(entry, pasteboard: f.board, directory: f.file("clipboard"))
        let copied = try fileOnBoard(f.board)
        try await f.history.saveRecording(entry, to: f.file("save.mp4"))
        _ = try await f.history.uploadEntry(entry)
        for file in [copied, f.file("save.mp4"), f.output] {
            let actual = try await frames(file)
            assertSameVideo(actual, expected)
        }
        let source = HistoryRecordingSource(entry: entry, videoURL: project.sourceVideoURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.projectManifestURL.path))
        XCTAssertEqual(f.history.entry(id: entry.id)?.cloudVersion, "raw")
    }

    func testUntouchedMP4OnlyBypassesRenderingWhenNoSeparateOverlayIsVisible() async throws {
        let f = try await fixture()
        let dir = f.manifest.deletingLastPathComponent()
        let video = dir.appendingPathComponent("screen.mp4")
        try await f.history.saveRecording(f.entry, to: video)
        let telemetry = CursorTelemetryData(recordingAreaWidth: 160, recordingAreaHeight: 120, events: [
            CursorEvent(timestamp: 0, x: 0.25, y: 0.5, type: .move)
        ])
        let cursor = dir.appendingPathComponent("cursor.json")
        func snapshot(showsCursor: Bool) throws -> HistoryRecordingExport {
            let info = HistoryRecordingInfo(showsCursor: showsCursor, recordingAreaWidth: 160, recordingAreaHeight: 120)
            try JSONEncoder().encode(info).write(to: dir.appendingPathComponent("recording.json"))
            let source = HistoryRecordingSource(entry: f.entry, videoURL: video)
            return try HistoryRecordingExport(source: source, settings: f.history.settings, action: .copy)
        }
        XCTAssertTrue(try snapshot(showsCursor: false).canUseSourceFile)
        try JSONEncoder().encode(telemetry).write(to: cursor)
        let copied = f.file("hidden.mp4")
        try await snapshot(showsCursor: false).render(to: copied, progress: { _ in })
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: video.path, andPath: copied.path))
        XCTAssertFalse(try snapshot(showsCursor: true).canUseSourceFile)
        try FileManager.default.removeItem(at: cursor)
        try FileManager.default.copyItem(at: f.project.sourceVideoURL, to: dir.appendingPathComponent("camera.mov"))
        XCTAssertFalse(try snapshot(showsCursor: false).canUseSourceFile)
    }

    func testUntouchedAndAutomaticUploadsUseRawVersion() async throws {
        let f = try await fixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await f.history.copyRecording(f.entry, pasteboard: board, directory: f.file("clipboard"))
        let copy = try fileOnBoard(board)
        XCTAssertEqual(copy.pathExtension, "mp4")
        XCTAssertNotEqual(copy.standardizedFileURL.path, f.project.sourceVideoURL.standardizedFileURL.path)
        try await f.history.saveRecording(f.entry, to: f.file("save.mp4"))
        _ = try await f.history.uploadEntry(f.entry)
        XCTAssertEqual(f.history.entries.first?.cloudVersion, "raw")
        let exported = try await frames(f.file("save.mp4"))
        let copied = try await frames(copy)
        assertSameVideo(copied, exported)
        let uploaded = try await frames(f.output)
        assertSameVideo(uploaded, exported)
        try FileManager.default.removeItem(at: f.output)
        _ = try await f.history.uploadRecording(url: f.project.sourceVideoURL, mode: .recording, entryID: f.entry.id)
        let automatic = try await frames(f.output)
        assertSameVideo(automatic, exported)
        XCTAssertEqual(f.history.entries.first?.cloudVersion, "raw")
    }

    func testSavedFormatAndReboundMediaOverrideOriginalPaths() async throws {
        var f = try await fixture()
        f.project.sourceVideoURL = f.file("wrong.mov")
        f.project.cursorTelemetryURL = f.file("wrong.json")
        f.project.cameraVideoURL = f.file("wrong-camera.mov")
        f.project.trimRegions = [.init(startTime: 1, endTime: 2)]
        try f.save(format: "gif")
        let snapshot = try f.history.recordingSnapshot(f.entry, action: .upload)
        XCTAssertNil(snapshot.project?.cursorTelemetryURL)
        XCTAssertNil(snapshot.project?.cameraVideoURL)
        XCTAssertEqual(snapshot.project?.sourceVideoURL.lastPathComponent, "rec.mov")
        _ = try await f.history.uploadEntry(f.entry)
        let type = await f.stub.type
        XCTAssertEqual(type, "image/gif")
        XCTAssertEqual(try Data(contentsOf: f.output).prefix(3), Data("GIF".utf8))
    }

    func testGIFMatchesEditorExactlyAtFiveFrames() async throws {
        var f = try await fixture()
        f.project.effectSegments = [
            .init(startTime: 0, endTime: 0.7, payload: .blur(.init())),
            .init(startTime: 1, endTime: 2, payload: .speed(.init(rate: 2)))
        ]
        f.project.trimRegions = [.init(startTime: 0.75, endTime: 1)]
        f.project.audioTracks[0].isMuted = true
        try f.save(format: "gif")
        let editor = EditorCoordinator(project: f.project, outputFormat: .gif)
        let reference = try await editor.exportVideo(
            format: .gif, quality: .maximum, destination: f.file("reference.gif")
        )
        _ = try await f.history.uploadEntry(f.entry)
        try assertSameGIF(f.output, reference)
    }

    private func assertSameGIF(_ output: URL, _ reference: URL) throws {
        let expected = try XCTUnwrap(CGImageSourceCreateWithURL(reference as CFURL, nil))
        let actual = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let count = CGImageSourceGetCount(expected)
        XCTAssertGreaterThanOrEqual(count, 5)
        XCTAssertEqual(CGImageSourceGetCount(actual), count)
        for i in 0..<5 {
            let index = i * (count - 1) / 4
            let a = try XCTUnwrap(CGImageSourceCreateImageAtIndex(actual, index, nil))
            let b = try XCTUnwrap(CGImageSourceCreateImageAtIndex(expected, index, nil))
            XCTAssertEqual(try rgba(a), try rgba(b))
        }
    }

    func testRecordingCommitSurvivesCancellationBeforeRegistryReceivesLink() async throws {
        for automatic in [false, true] {
            let f = try await fixture()
            let handle = f.history.recordingUploadHandle(for: f.entry.id, version: "raw")
            let activity = handle.start { transfer in
                let link: URL
                if automatic {
                    link = try await f.history.uploadRecording(
                        url: f.project.sourceVideoURL, mode: .recording, entryID: f.entry.id, progress: transfer.report
                    )
                } else {
                    link = try await f.history.uploadEntry(f.entry, progress: transfer.report)
                }
                transfer.cancel()
                return link
            }
            let link = try await activity.value()
            XCTAssertTrue(try XCTUnwrap(activity.task).isCancelled)
            XCTAssertEqual(f.history.entries.first?.cloudURL, link.absoluteString)
            XCTAssertEqual(f.board.string(forType: .string), link.absoluteString)
            let deleted = await f.stub.deleted
            XCTAssertTrue(deleted.isEmpty)
        }
    }

    func testUnreadableEditOnlyReportsStoppingAnActiveOriginal() async throws {
        let f = try await fixture()
        let original = f.history.recordingUploadHandle(for: f.entry.id, version: "raw").start { _ in
            try await Task.sleep(for: .seconds(10))
            throw CancellationError()
        }
        try Data("invalid".utf8).write(to: f.manifest)
        var messages: [String] = []
        f.history.startUpload(f.entry) { messages.append($0.localizedDescription) }
        XCTAssertTrue(try XCTUnwrap(original.task).isCancelled)
        _ = await original.task?.value
        f.history.startUpload(f.entry) { messages.append($0.localizedDescription) }
        let explanation = String(localized: "The original recording’s upload was also stopped.")
        let failure = RecordingDeliveryError.unreadable(.upload).localizedDescription
        XCTAssertEqual(messages, [failure + " " + explanation, failure])
    }

    func testAutomaticRecordingSharesTheHistoryCancelControl() async throws {
        let f = try await fixture()
        f.history.settings.cloudShareAutoUploadEnabled = true
        let recorder = RecordingCoordinator(settings: f.history.settings)
        recorder.historyCoordinator = f.history
        await f.stub.setStalled(true)
        let source = f.project.sourceVideoURL
        recorder.startAutomaticUploadIfNeeded(url: source, format: .video, entryID: f.entry.id)
        let activity = try XCTUnwrap(f.history.uploads[f.entry.id])
        f.history.startUpload(f.entry) { XCTFail("Duplicate upload: \($0)") }
        XCTAssertTrue(f.history.uploads[f.entry.id] === activity)
        let deadline = ContinuousClock.now + .seconds(6)
        while activity.progress == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The second callback clears the time throttle but still rounds to 30%.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(activity.progress?.sent, 300)
        let staged = await f.stub.file
        let url = try XCTUnwrap(staged)
        XCTAssertEqual(url.deletingLastPathComponent().pathExtension, "upload")
        f.history.uploads[f.entry.id]?.cancel()
        do { _ = try await activity.value(); XCTFail("Unexpected completion") }
        catch is CancellationError {}
        let calls = await f.stub.uploads
        XCTAssertEqual(calls, 1)
        XCTAssertNil(f.history.uploads[f.entry.id])
        XCTAssertNil(f.history.entries.first?.cloudURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testEditedRecordingCancelsRawAndKeepsOnlyTheEditedResultInEitherCompletionOrder() async throws {
        for originalFirst in [true, false] {
            var f = try await fixture()
            let destination = DelayedUploadDestination()
            defer { destination.releaseAll() }
            let id = f.entry.id
            f.history.settings.cloudShareAutoUploadEnabled = true
            let recorder = RecordingCoordinator(settings: f.history.settings)
            recorder.historyCoordinator = f.history
            f.history.shareCoordinator = ShareCoordinator(pasteboard: f.board, destination: destination, copiesLinkWhenUploadStarts: { true })
            recorder.startAutomaticUploadIfNeeded(url: f.project.sourceVideoURL, format: .video, entryID: id)
            let original = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
            let board = f.board
            let old = try XCTUnwrap(destination.publicURL(for: destination.keys[0]))
            XCTAssertEqual(board.string(forType: .string), old.absoluteString)
            f.history.startUpload(f.entry) { XCTFail("Duplicate: \($0)") }
            XCTAssertTrue(original === f.history.uploadActivity(for: f.entry))
            f.project.effectSegments = [.init(startTime: 0, endTime: 1, payload: .blur(.init()))]
            try f.save()
            let version = HistoryRecordingExport.digest(try Data(contentsOf: f.manifest))
            XCTAssertFalse(try XCTUnwrap(original.task).isCancelled)
            XCTAssertNil(f.history.uploadActivity(for: f.entry))

            // Independent queues let us deliver the cancelled response last.
            let editedCoordinator = ShareCoordinator(pasteboard: f.board, destination: destination)
            f.history.shareCoordinator = editedCoordinator
            var renders = 0
            f.history.recordingExports.renderFile = { snapshot, file, _ in
                renders += 1
                XCTAssertEqual(snapshot.version, version)
                XCTAssertEqual(snapshot.project?.effectSegments.count, 1)
                try Data("edited".utf8).write(to: file)
            }
            f.history.startUpload(f.entry) { XCTFail("Unexpected failure: \($0)") }
            let edited = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
            XCTAssertFalse(original === edited)
            XCTAssertTrue(try XCTUnwrap(original.task).isCancelled)
            f.history.startUpload(f.entry) { XCTFail("Duplicate: \($0)") }
            XCTAssertTrue(edited === f.history.uploadActivity(for: f.entry))
            try await destination.waitFor("second upload request") { destination.keys.count == 2 }
            let current = try XCTUnwrap(destination.publicURL(for: destination.keys[1]))
            for index in originalFirst ? [0, 1] : [1, 0] {
                destination.finish(index)
                if index == 0 {
                    do { _ = try await original.value(); XCTFail("Published original") }
                    catch is CancellationError {}
                    if originalFirst { XCTAssertNil(board.string(forType: .string)) }
                } else {
                    let link = try await edited.value()
                    XCTAssertEqual(link, current)
                }
            }
            try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty }
            XCTAssertEqual(destination.deleted, [old.lastPathComponent])
            XCTAssertEqual(destination.keys.count, 2)
            XCTAssertEqual(renders, 1)
            XCTAssertEqual(board.string(forType: .string), current.absoluteString)
            guard case .succeeded(let final) = editedCoordinator.state else { return XCTFail("Lost success") }
            XCTAssertEqual(final, current)
            let row = try XCTUnwrap(f.history.entries.first)
            XCTAssertEqual(row.cloudURL, current.absoluteString)
            XCTAssertEqual(row.cloudVersion, version)
            XCTAssertFalse(f.history.hasOlderLink(row))
            XCTAssertNil(f.history.uploads[id])
        }
    }

    func testHistoryOriginalReleasesItsRenderSlotToTheEditedRecording() async throws {
        let f = try await fixture()
        let destination = DelayedUploadDestination()
        defer { destination.releaseAll() }
        f.history.shareCoordinator = ShareCoordinator(pasteboard: f.board, destination: destination)
        var versions: [String] = []
        f.history.recordingExports.renderFile = { snapshot, file, _ in
            versions.append(snapshot.version)
            try Data(snapshot.version.utf8).write(to: file)
        }
        f.history.startUpload(f.entry) { XCTFail("Unexpected failure: \($0)") }
        let first = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
        try await destination.waitFor("first upload request") { destination.keys.count == 1 }
        try f.save()
        XCTAssertTrue(f.history.replaceableRecordingTransfer(f.entry) === first)
        f.history.startUpload(f.entry) { XCTFail("Unexpected failure: \($0)") }
        let edited = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
        XCTAssertTrue(try XCTUnwrap(first.task).isCancelled)
        destination.finish(0)
        try await destination.waitFor("second upload request") { destination.keys.count == 2 }
        destination.finish(1)
        let url = try await edited.value()
        try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty }
        XCTAssertEqual(destination.deleted, [destination.keys[0]])
        XCTAssertEqual(versions, ["raw", HistoryRecordingExport.digest(try Data(contentsOf: f.manifest))])
        XCTAssertEqual(f.history.entries.first?.cloudURL, url.absoluteString)
        XCTAssertNil(f.history.recordingExports.phases[f.entry.id])
    }

    private enum PressScenario {
        case success, immediateRelease, failure, dragOff, ordinary
        case doubleUpload, doubleDuringExport, singleCancel, doubleCancel, rapidCancel, rapidCancelDuringExport

        var startsWithAutomaticUpload: Bool {
            switch self {
            case .success, .immediateRelease, .failure, .dragOff: true
            case .ordinary, .doubleUpload, .doubleDuringExport, .singleCancel, .doubleCancel,
                 .rapidCancel, .rapidCancelDuringExport: false
            }
        }
    }

    func testDoubleClickUploadDoesNotCancelTransfer() async throws {
        try await clickRecordingUpload(.doubleUpload)
    }

    func testDoubleClickUploadDoesNotCancelExport() async throws {
        try await clickRecordingUpload(.doubleDuringExport)
    }

    func testThirdClickCancelsUploadAndFourthDoesNotRestart() async throws {
        try await clickRecordingUpload(.rapidCancel)
    }

    func testThirdClickCancelsExportAndFourthDoesNotRestart() async throws {
        try await clickRecordingUpload(.rapidCancelDuringExport)
    }

    func testSingleClickCancelStopsTransfer() async throws {
        try await clickRecordingUpload(.singleCancel)
    }

    func testDoubleClickCancelDoesNotRestartUpload() async throws {
        try await clickRecordingUpload(.doubleCancel)
    }

    func testHeldRecordingUploadReplacesRawLinkOnlyAfterSuccess() async throws {
        try await clickRecordingUpload(.success)
    }

    func testRecordingUploadReleasedImmediatelyAfterRawCommit() async throws {
        try await clickRecordingUpload(.immediateRelease)
    }

    func testHeldRecordingUploadKeepsRawLinkOnFailure() async throws {
        try await clickRecordingUpload(.failure)
    }

    func testDraggingOffHeldRecordingUploadDoesNotReplaceRawLink() async throws {
        try await clickRecordingUpload(.dragOff)
    }

    func testRecordingUploadWithoutRacingCompletion() async throws {
        try await clickRecordingUpload(.ordinary)
    }

    private func clickRecordingUpload(_ scenario: PressScenario) async throws {
        final class CardWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            var point = NSPoint.zero
            override var mouseLocationOutsideOfEventStream: NSPoint { point }
        }
        struct Card: View {
            let history: HistoryCoordinator
            let didUpdate: @MainActor (HistoryEntry) -> Void
            let didChangePhase: @MainActor (HistoryRecordingExports.Phase?) -> Void

            var body: some View {
                ForEach(history.entries) { entry in
                    // Offscreen windows don't receive real hover tracking.
                    HistoryItemView(entry: entry, coordinator: history, isHovered: true)
                        .id(entry.id)
                        .onChange(of: entry.cloudURL, initial: true) { didUpdate(entry) }
                        .onChange(of: history.recordingExports.phases[entry.id]) { _, phase in
                            didChangePhase(phase)
                        }
                }
                .frame(width: 256, height: HistoryStripLayout.height)
                .environment(\.layoutDirection, .leftToRight)
            }
        }

        var f = try await fixture()
        let destination = DelayedUploadDestination()
        defer { destination.releaseAll() }
        let history = f.history
        history.loadEntries()
        history.shareCoordinator = ShareCoordinator(pasteboard: f.board, destination: destination)
        let recorder = RecordingCoordinator(settings: history.settings)
        recorder.historyCoordinator = history
        history.settings.cloudShareAutoUploadEnabled = true
        let original: UploadActivity?
        if !scenario.startsWithAutomaticUpload {
            original = nil
        } else {
            recorder.startAutomaticUploadIfNeeded(url: f.project.sourceVideoURL, format: .video, entryID: f.entry.id)
            original = try XCTUnwrap(history.uploadActivity(for: f.entry))
            try await destination.waitFor("first upload request") { destination.keys.count == 1 }
        }
        f.project.effectSegments = [.init(startTime: 0, endTime: 1, payload: .blur(.init()))]
        try f.save()
        var renders = 0
        var holdExport = scenario == .doubleDuringExport || scenario == .rapidCancelDuringExport
        history.recordingExports.renderFile = { snapshot, file, _ in
            renders += 1
            try await destination.waitFor("export release or cancellation") { !holdExport || Task.isCancelled }
            XCTAssertEqual(snapshot.project?.effectSegments.count, 1)
            try Data("edited".utf8).write(to: file)
        }

        let window = CardWindow(contentRect: NSRect(x: -10000, y: -10000, width: 256, height: HistoryStripLayout.height),
                                styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var displayedEntry: HistoryEntry?
        var displayedPhase: HistoryRecordingExports.Phase?
        let host = NSHostingView(rootView: Card(
            history: history, didUpdate: { displayedEntry = $0 }, didChangePhase: { displayedPhase = $0 }
        ))
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        // The rightmost of four 30-point buttons, spaced four points apart.
        let button = NSPoint(x: host.bounds.midX + 51, y: 12 + 15)
        func send(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1) throws {
            window.point = point
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: clicks, clickCount: clicks, pressure: 1
            ))
            // Dequeue through AppKit so currentEvent reflects the click being dispatched.
            NSApp.postEvent(event, atStart: true)
            let next = try XCTUnwrap(NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
                                                     until: .distantPast, inMode: .default, dequeue: true))
            XCTAssertEqual(next.windowNumber, window.windowNumber)
            XCTAssertEqual(next.clickCount, clicks)
            NSApp.sendEvent(next)
        }
        host.layoutSubtreeIfNeeded()
        try await destination.waitFor("card to appear") { displayedEntry?.id == f.entry.id }
        XCTAssertNil(displayedEntry?.cloudURL)
        // On macOS 26, layout can finish before SwiftUI accepts the first click through NSApp.
        try await Task.sleep(for: .milliseconds(500))
        try send(.leftMouseDown, at: button)
        // Keep the press down long enough for SwiftUI to recognize the gesture.
        try await Task.sleep(for: .milliseconds(100))
        let index = scenario.startsWithAutomaticUpload ? 1 : 0
        XCTAssertEqual(destination.keys.count, index)
        XCTAssertEqual(renders, 0)
        if let original {
            destination.finish(0)
            let raw = try await original.value()
            XCTAssertEqual(history.entries.first?.cloudURL, raw.absoluteString)
            XCTAssertEqual(f.board.string(forType: .string), raw.absoluteString)
            if scenario != .immediateRelease {
                // Wait for the mounted card to receive the link, not just the history write.
                try await destination.waitFor("card to receive the original link") { displayedEntry?.cloudURL == raw.absoluteString }
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(history.hasOlderLink(try XCTUnwrap(displayedEntry)))
            }
        }
        if scenario == .dragOff {
            // The raw link has arrived. Only a press on Upload keeps the link menu
            // out of this slot until the drag ends. Check both sides of the transition.
            func hasLinkMenu(_ view: NSView) -> Bool {
                if view is NSPopUpButton, view.convert(view.bounds, to: nil).contains(button) { return true }
                return view.subviews.contains { hasLinkMenu($0) }
            }
            XCTAssertFalse(hasLinkMenu(host), "The initial press missed Upload")
            let outside = NSPoint(x: button.x + 65, y: button.y)
            try send(.leftMouseDragged, at: outside)
            try send(.leftMouseUp, at: outside)
            try await destination.waitFor("link menu after dragging off Upload") { hasLinkMenu(host) }
            // A cancelled click has no completion event. Watch for a deferred action.
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(renders, 0)
            XCTAssertNil(history.uploads[f.entry.id])
            XCTAssertEqual(destination.keys.count, 1)
            XCTAssertTrue(destination.deleted.isEmpty)
            XCTAssertTrue(history.hasOlderLink(try XCTUnwrap(history.entries.first)))
            return
        }
        try send(.leftMouseUp, at: button)
        func clickReplacement(count: Int) async throws {
            let phase = history.recordingExports.phases[f.entry.id]
            try await destination.waitFor("card to display the updated export phase") { displayedPhase == phase }
            host.layoutSubtreeIfNeeded()
            try send(.leftMouseDown, at: button, clicks: count)
            try send(.leftMouseUp, at: button, clicks: count)
        }
        func verifyFourthClickDoesNotRestart() async throws {
            // Never click a completed link if cancellation regresses.
            guard history.uploads[f.entry.id] == nil, history.entries.first?.cloudURL == nil else {
                return XCTFail("Expected the upload button after cancellation")
            }
            let requests = destination.keys.count
            try await clickReplacement(count: 4)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(history.uploads[f.entry.id])
            XCTAssertEqual(renders, 1)
            XCTAssertEqual(destination.keys.count, requests)
            XCTAssertNil(history.entries.first?.cloudURL)
        }
        if holdExport {
            try await destination.waitFor("edited export to start") { renders == 1 }
            try await clickReplacement(count: 2)
            if scenario == .rapidCancelDuringExport {
                let exporting = try XCTUnwrap(history.uploads[f.entry.id])
                try await clickReplacement(count: 3)
                holdExport = false
                try await destination.waitFor("export cancellation or transfer") { history.uploads[f.entry.id] == nil || !destination.keys.isEmpty }
                guard destination.keys.isEmpty else { return XCTFail("Third click did not stop export") }
                do { _ = try await exporting.value(); XCTFail("Cancelled export succeeded") }
                catch is CancellationError {}
                try await verifyFourthClickDoesNotRestart()
                return
            }
            holdExport = false
        }
        try await destination.waitFor("edited upload request") { destination.keys.count == index + 1 }
        let edited = try XCTUnwrap(history.uploadActivity(for: f.entry))
        XCTAssertEqual(renders, 1)
        XCTAssertTrue(destination.deleted.isEmpty)
        if scenario == .doubleUpload || scenario == .rapidCancel {
            try await clickReplacement(count: 2)
            XCTAssertFalse(try XCTUnwrap(edited.task).isCancelled)
            XCTAssertEqual(destination.keys.count, 1)
        }
        if scenario == .singleCancel || scenario == .doubleCancel || scenario == .rapidCancel {
            try await clickReplacement(count: scenario == .rapidCancel ? 3 : 1)
            guard try XCTUnwrap(edited.task).isCancelled else {
                return XCTFail("Expected the transfer to be cancelled")
            }
            destination.finish(index)
            do { _ = try await edited.value(); XCTFail("Cancelled upload succeeded") }
            catch is CancellationError {}
            if scenario == .rapidCancel {
                try await verifyFourthClickDoesNotRestart()
            } else if scenario == .doubleCancel {
                try await clickReplacement(count: 2)
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNil(history.uploads[f.entry.id])
            XCTAssertEqual(destination.keys.count, 1)
            XCTAssertNil(history.entries.first?.cloudURL)
            return
        }
        if scenario == .failure {
            destination.fail(index)
            do { _ = try await edited.value(); XCTFail("Unexpected success") }
            catch ShareError.notConfigured {}
            XCTAssertTrue(destination.deleted.isEmpty)
            XCTAssertEqual(history.entries.first?.cloudURL, destination.publicURL(for: destination.keys[0])?.absoluteString)
            XCTAssertTrue(history.hasOlderLink(try XCTUnwrap(history.entries.first)))
        } else {
            destination.finish(index)
            let result = try await edited.value()
            XCTAssertEqual(result, destination.publicURL(for: destination.keys[index]))
            XCTAssertEqual(history.entries.first?.cloudURL, result.absoluteString)
            XCTAssertEqual(f.board.string(forType: .string), result.absoluteString)
            XCTAssertFalse(history.hasOlderLink(try XCTUnwrap(history.entries.first)))
            XCTAssertEqual(destination.deleted, Array(destination.keys.prefix(index)))
        }
    }

    func testRawLinkThatBeatTheCardUpdateIsRemovedOnlyAfterSuccessfulReplacement() async throws {
        let f = try await fixture()
        let old = try await f.history.uploadRecording(
            url: f.project.sourceVideoURL, mode: .recording, entryID: f.entry.id
        )
        try FileManager.default.removeItem(at: f.output)
        try f.save()
        f.history.recordingExports.renderFile = { _, _, _ in throw ShareError.notConfigured }
        do { _ = try await f.history.uploadEntry(f.entry); XCTFail("Unexpected success") }
        catch RecordingDeliveryError.exportFailed(_) {}
        let before = await f.stub.deleted
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(f.history.entries.first?.cloudURL, old.absoluteString)
        f.history.recordingExports.renderFile = { _, file, _ in try Data("edited".utf8).write(to: file) }
        f.history.startUpload(f.entry) { XCTFail("Unexpected failure: \($0)") }
        let activity = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
        let link = try await activity.value()
        let deleted = await f.stub.deleted
        XCTAssertEqual(deleted, [old.lastPathComponent])
        XCTAssertEqual(f.history.entries.first?.cloudURL, link.absoluteString)
        XCTAssertNotEqual(link, old)
    }

    func testExplicitlyKeepingAnAlreadyShownLinkDoesNotDeleteIt() async throws {
        let f = try await fixture()
        let old = "https://example.invalid/old.mp4"
        f.history.setCloudURL(id: f.entry.id, url: old, version: "raw")
        let shown = try XCTUnwrap(f.history.entries.first)
        try f.save()
        f.history.recordingExports.renderFile = { _, file, _ in try Data("edited".utf8).write(to: file) }
        f.history.startUpload(shown, deleteOld: false) { XCTFail("Unexpected failure: \($0)") }
        let activity = try XCTUnwrap(f.history.uploadActivity(for: shown))
        let link = try await activity.value()
        let deleted = await f.stub.deleted
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(f.history.entries.first?.cloudURL, link.absoluteString)
    }

    func testFailedEditedExportDoesNotResumeOriginalOrClearNewClipboardContents() async throws {
        let f = try await fixture()
        let destination = DelayedUploadDestination()
        defer { destination.releaseAll() }
        let id = f.entry.id
        f.history.settings.cloudShareAutoUploadEnabled = true
        let recorder = RecordingCoordinator(settings: f.history.settings)
        recorder.historyCoordinator = f.history
        f.history.shareCoordinator = ShareCoordinator(pasteboard: f.board, destination: destination, copiesLinkWhenUploadStarts: { true })
        recorder.startAutomaticUploadIfNeeded(url: f.project.sourceVideoURL, format: .video, entryID: id)
        let original = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
        try await destination.waitFor("first upload request") { destination.keys.count == 1 }
        let board = f.board
        board.clearContents()
        board.setString("later copy", forType: .string)
        defer { f.history.recordingExports.flushEdits = { _ in true } }
        f.history.recordingExports.flushEdits = { _ in
            try? f.save()
            return true
        }
        f.history.recordingExports.renderFile = { _, _, _ in throw ShareError.notConfigured }
        var failed = false
        f.history.startUpload(f.entry) { _ in failed = true }
        let replacement = try XCTUnwrap(f.history.uploadActivity(for: f.entry))
        XCTAssertTrue(try XCTUnwrap(original.task).isCancelled)
        _ = await replacement.task?.value
        XCTAssertTrue(failed)
        destination.finish(0)
        _ = await original.task?.value
        try await destination.waitFor("remote cleanup") { !destination.deleted.isEmpty }
        XCTAssertEqual(destination.keys, destination.deleted)
        XCTAssertEqual(destination.keys.count, 1)
        XCTAssertNil(f.history.entries.first?.cloudURL)
        XCTAssertNil(f.history.uploads[id])
        XCTAssertEqual(board.string(forType: .string), "later copy")
    }

    func testCancelHistoryTransferClearsStagingAndAllowsRetry() async throws {
        let f = try await fixture()
        let id = f.entry.id
        try f.save()
        f.history.recordingExports.renderFile = { _, url, _ in
            try Data("rendered".utf8).write(to: url)
        }
        await f.stub.setStalled(true)
        f.history.startUpload(f.entry) { XCTFail("Unexpected upload failure: \($0)") }
        let activity = try XCTUnwrap(f.history.uploads[id])
        let deadline = ContinuousClock.now + .seconds(3)
        while activity.progress == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(activity.progress?.fraction, 0.3)
        XCTAssertEqual(f.history.recordingExports.phases[id], .uploading)
        activity.cancel()
        activity.cancel()
        _ = await activity.task?.value
        let file = await f.stub.file
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(file).path))
        XCTAssertNil(f.history.uploads[id])
        XCTAssertNil(f.history.recordingExports.phases[id])
        XCTAssertNil(f.history.recordingExports.notices[id])
        XCTAssertNil(f.history.entries.first?.cloudURL)
        await f.stub.setStalled(false)
        f.history.startUpload(f.entry) { XCTFail("Unexpected upload failure: \($0)") }
        _ = await f.history.uploads[id]?.task?.value
        XCTAssertNotNil(f.history.entries.first?.cloudURL)
    }

    func testCancelActiveAndQueuedExportsLeaveNoFilesOrLinks() async throws {
        let f = try await fixture()
        try f.save()
        let exports = f.history.recordingExports
        let snapshot = try f.history.recordingSnapshot(f.entry, action: .upload)
        var started: [URL] = []
        exports.renderFile = { _, url, progress in
            started.append(url)
            try Data("partial".utf8).write(to: url)
            progress(0.42)
            try await Task.sleep(for: .seconds(5))
        }
        let active = Task { try await f.history.uploadEntry(f.entry) }
        let deadline = ContinuousClock.now + .seconds(2)
        while exports.phases[f.entry.id] != .exporting(0.42), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(exports.phases[f.entry.id], .exporting(0.42))
        let id = UUID()
        let queued = Task {
            defer { exports.finish(id) }
            return try await exports.render(snapshot, id: id)
        }
        while exports.phases[id] == nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(exports.phases[id], .exporting(0))
        exports.cancel(id)
        do { _ = try await queued.value; XCTFail("Queued export completed") } catch is CancellationError {}
        f.history.deleteEntry(f.entry)
        do { _ = try await active.value; XCTFail("Deleted entry was uploaded") } catch is CancellationError {}
        XCTAssertEqual(started.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(started.first).path))
        XCTAssertTrue(exports.phases.isEmpty)
        let uploads = await f.stub.uploads
        XCTAssertEqual(uploads, 0)
    }

    func testEditDuringRenderKeepsSnapshotAndDeletesPreviousOnlyAfterSuccess() async throws {
        var f = try await fixture()
        f.project.audioTracks[0].isMuted = true
        try f.save()
        let initial = try Data(contentsOf: f.manifest)
        var previous = f.entry
        previous.cloudURL = "https://example.invalid/old.mp4"
        f.history.setCloudURL(id: previous.id, url: try XCTUnwrap(previous.cloudURL))
        f.project.audioTracks[0].isMuted = false
        let changed = f.project
        let manifest = f.manifest
        let stub = f.stub
        f.history.recordingExports.renderFile = { snapshot, url, progress in
            try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", project: changed), to: manifest)
            let deleted = await stub.deleted
            XCTAssertTrue(deleted.isEmpty)
            try await snapshot.render(to: url, progress: progress)
        }
        _ = try await f.history.uploadEntry(previous, deletePrevious: true)
        let updated = try XCTUnwrap(f.history.entries.first)
        let tracks = try await AVURLAsset(url: f.output).loadTracks(withMediaType: .audio)
        let deleted = await f.stub.deleted
        XCTAssertEqual(deleted, ["old.mp4"])
        XCTAssertTrue(tracks.isEmpty)
        XCTAssertTrue(f.history.hasOlderLink(updated))
        XCTAssertEqual(updated.cloudVersion, HistoryRecordingExport.digest(initial))
        XCTAssertNotNil(f.history.recordingExports.notices[f.entry.id])
    }

    func testSavePanelUsesProjectFormatAndRechecksBeforeWriting() async throws {
        let f = try await fixture()
        try f.save(format: "gif")
        var scheduled: (@MainActor () -> Void)?
        f.history.savePanelPresentation = SavePanelPresentation(schedule: { scheduled = $0 }, chooseURL: { panel in
            XCTAssertTrue(panel.nameFieldStringValue.hasSuffix(".gif"))
            return f.file("save.gif")
        })
        f.history.saveToFile(f.entry)
        try Data("invalid".utf8).write(to: f.manifest)
        try XCTUnwrap(scheduled)()
        let deadline = ContinuousClock.now + .seconds(2)
        while f.history.recordingExports.notices[f.entry.id] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(f.history.recordingExports.notices[f.entry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("save.gif").path))
    }

    func testFinalFlushFailureDoesNotPresentUploadedLinkAsCurrent() async throws {
        let f = try await fixture()
        var flushes = 0
        f.history.recordingExports.flushEdits = { _ in
            flushes += 1
            return flushes == 1
        }
        _ = try await f.upload()
        let updated = try XCTUnwrap(f.history.entries.first)
        XCTAssertNotNil(updated.cloudURL)
        XCTAssertEqual(updated.cloudVersion, HistoryRecordingExport.digest(try Data(contentsOf: f.manifest)))
        XCTAssertTrue(f.history.hasOlderLink(updated))
        XCTAssertNotNil(f.history.recordingExports.notices[f.entry.id])
    }
}
