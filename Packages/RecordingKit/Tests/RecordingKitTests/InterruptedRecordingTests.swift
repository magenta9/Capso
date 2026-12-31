import Testing
import Foundation
import struct SharedKit.DeliveryFileIdentity
import struct SharedKit.DeliveryFileSnapshot
import class SharedKit.RecordingOutputFile
@testable import RecordingKit

@Suite("Interrupted recording marker")
struct InterruptedRecordingTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "InterruptedRecordingTests.\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    private func makeFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("interrupted_\(UUID().uuidString).mov")
        try Data([0]).write(to: url)
        return url
    }

    @Test(arguments: [true, false], [true, false])
    func cursorPolicySurvivesStopAndRecovery(visible: Bool, editor: Bool) throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let telemetry = try makeFile()
        defer { [video, telemetry].forEach { try? FileManager.default.removeItem(at: $0) } }

        var preferences = RecordingConfig(windowID: 1)
        preferences.configureCursor(visible: visible, openEditorAfterRecording: editor)
        let started = preferences
        #expect(started.showCursor == (visible && !editor))
        InterruptedRecording.mark(video, cursorTelemetryURL: telemetry,
                                  showsCursor: started.drawsCursorOverlay, defaults: defaults)

        // Changing preferences after capture starts must not change either saved decision.
        preferences.configureCursor(visible: !visible, openEditorAfterRecording: !editor)
        let result = RecordingResult(fileURL: video, duration: 2, config: started, size: .zero)
        let recovered = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(result.showsCursorInEditor == (visible && editor))
        #expect(recovered.showsCursor == result.showsCursorInEditor)
        #expect(recovered.cursorTelemetryURL?.path == telemetry.path)
    }

    @Test func bakedCursorTakesPrecedenceOverAnOverlayRequest() {
        var config = RecordingConfig(captureRect: .zero, displayID: 1, showCursor: true)
        config.showsCursorInEditor = true
        #expect(!config.drawsCursorOverlay)
    }

    @Test func failedHistoryInsertSurvivesAnotherRecordingAndSuccessForgetsOnlyItsOwnFiles() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let cursor = try makeFile()
        let other = try makeFile()
        defer { for url in [video, cursor, other] { try? FileManager.default.removeItem(at: url) } }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "app.editor", windowTitle: "Paper")
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.mark(other, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        InterruptedRecording.forget(other, defaults: defaults)
        InterruptedRecording.mark(other, defaults: defaults)
        InterruptedRecording.clear(defaults: defaults)
        let pending = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
        #expect(pending.count == 1)
        let recovered = try #require(pending.first)
        #expect(recovered.videoURL.path == video.path)
        #expect(recovered.cursorTelemetryURL?.path == cursor.path)
        #expect(recovered.agentSource == source)
        #expect(try Data(contentsOf: video) == Data([0]))
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @MainActor @Test func cleanupProtectsPendingAgentFiles() throws {
        let defaults = makeDefaults()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.mov")
        let cursor = folder.appendingPathComponent("cursor.json")
        let old = folder.appendingPathComponent("unrelated.mov")
        for file in [video, cursor, old] {
            try Data([1]).write(to: file)
            InterruptedRecording.registerLeftover(try #require(DeliveryFileSnapshot(file)), defaults: defaults)
        }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "test.app", windowTitle: "")
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, agentSource: source, defaults: defaults)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).count == 1)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["cursor.json", "video.mov"])
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first?.cursorTelemetryURL != nil)
        InterruptedRecording.forget(video, defaults: defaults)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults)
        #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func pendingInsertKeepsEntryIDAcrossRelaunches() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: "test.app", windowTitle: "")
        InterruptedRecording.mark(file, agentSource: source, defaults: defaults)
        InterruptedRecording.awaitHistoryInsert(defaults: defaults)
        let id = UUID()
        InterruptedRecording.associate(file, with: id, defaults: defaults)
        for _ in 0..<2 {
            let pending = try #require(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first)
            #expect(pending.entryID == id)
            #expect(pending.agentSource == source)
        }
        InterruptedRecording.forget(file, defaults: defaults)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    @MainActor @Test func userRetrySurvivesNewRecordingAndCleanupWithoutDeletingAReplacement() throws {
        let defaults = makeDefaults()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("first.mov")
        let cursor = folder.appendingPathComponent("pointer.json")
        let camera = folder.appendingPathComponent("camera.mov")
        let next = folder.appendingPathComponent("next.mov")
        for file in [video, cursor, camera, next] { try Data([1]).write(to: file) }
        InterruptedRecording.mark(video, format: .gif, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        let first = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        InterruptedRecording.mark(next, defaults: defaults)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults)
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).count == 2)
        #expect(try Data(contentsOf: cursor) == Data([1]))
        #expect(try Data(contentsOf: camera) == Data([1]))
        try Data([42]).write(to: video, options: .atomic)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults)
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).map(\.videoURL) == [next])
        first.finishUserRecovery(defaults: defaults)
        #expect(try Data(contentsOf: video) == Data([42]))
    }

    @Test(arguments: [false, true])
    func firstRetryRejectsReplacedTracks(agent: Bool) throws {
        let defaults = makeDefaults()
        let video = try makeFile(), cursor = try makeFile(), camera = try makeFile()
        defer { for file in [video, cursor, camera] { try? FileManager.default.removeItem(at: file) } }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: nil, windowTitle: "")
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera,
                                  agentSource: agent ? source : nil, defaults: defaults)
        if agent { InterruptedRecording.awaitHistoryInsert(for: video, defaults: defaults) }
        else { InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults) }
        for file in [cursor, camera] { try Data([42]).write(to: file, options: .atomic) }
        let queue = agent ? InterruptedRecording.prepareAgentRecovery(defaults: defaults)
                          : InterruptedRecording.prepareUserRecovery(defaults: defaults)
        let retry = try #require(queue.first)
        #expect(retry.cameraVideoURL == nil)
        #expect(retry.cursorTelemetryURL == nil)
        if agent { retry.finishAgentRecovery(defaults: defaults) }
        else { retry.finishUserRecovery(defaults: defaults) }
        for file in [cursor, camera] { #expect(try Data(contentsOf: file) == Data([42])) }
    }

    @Test(arguments: [false, true])
    func launchUsesPathWhenDetailsAreStaleOrUnreadable(unreadable: Bool) throws {
        let defaults = makeDefaults()
        let old = try makeFile(), new = try makeFile()
        defer { for file in [old, new] { try? FileManager.default.removeItem(at: file) } }
        InterruptedRecording.mark(old, format: .gif, defaults: defaults)
        defaults.set(new.path, forKey: InterruptedRecording.key)
        if unreadable { defaults.set(Data([0xff]), forKey: InterruptedRecording.detailsKey) }
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
        let item = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(item.videoURL == new && item.format == .video)
        #expect(defaults.string(forKey: InterruptedRecording.key) == nil)
        item.finishUserRecovery(defaults: defaults)
        #expect(FileManager.default.fileExists(atPath: old.path))
    }

    @Test func missingPendingFileDoesNotClaimThePathForever() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        InterruptedRecording.mark(video, defaults: defaults)
        InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults)
        try FileManager.default.removeItem(at: video)
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
        #expect(InterruptedRecording.protectedPaths(defaults: defaults).isEmpty)
    }

    @MainActor @Test func cleanupOnlyRemovesUnchangedRegisteredLeftovers() throws {
        let defaults = makeDefaults()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let old = folder.appendingPathComponent("abandoned.mov")
        let changed = folder.appendingPathComponent("capso_recording_\(UUID()).mov")
        let other = folder.appendingPathComponent("unrelated.json")
        for file in [old, changed, other] { try Data([1]).write(to: file) }
        let files = try [old: #require(DeliveryFileIdentity.of(old)), changed: #require(DeliveryFileIdentity.of(changed))]
        let snapshots = Dictionary(uniqueKeysWithValues: files.map { ($0.key.path, $0.value) })
        defaults.set(try JSONEncoder().encode(snapshots), forKey: "interruptedRecordingLeftovers")
        try Data([42]).write(to: changed, options: .atomic)
        for _ in 0..<2 { ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults) }
        #expect(!fm.fileExists(atPath: old.path))
        #expect(try Data(contentsOf: changed) == Data([42]))
        #expect(try Data(contentsOf: other) == Data([1]))
    }

    @MainActor @Test(arguments: [0, 1, 2])
    func cameraGrowthBeforeFirstRecovery(startOrder: Int) throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let camera = video.appendingPathExtension("camera.mov")
        defer { for file in [video, camera] { try? FileManager.default.removeItem(at: file) } }
        if startOrder != 2 { try Data([1]).write(to: camera) }
        func started() throws {
            let file = try #require(DeliveryFileSnapshot(camera))
            InterruptedRecording.trackWritten(file, writingCamera: true, defaults: defaults)
        }
        if startOrder == 0 { try started() }
        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        if startOrder == 2 { try Data([1]).write(to: camera) }
        if startOrder != 0 { try started() }
        let writer = try FileHandle(forWritingTo: camera)
        try writer.write(contentsOf: Data([1, 2, 3]))
        try writer.close()
        let item = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(item.cameraVideoURL == camera)
        item.finishUserRecovery(defaults: defaults)
        #expect(!FileManager.default.fileExists(atPath: camera.path))
    }

    @Test func timedOutAgentWriterCanFinishItsLastFragmentWhileAnotherAppLaunches() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: nil, windowTitle: "")
        do {
            let file = try #require(RecordingOutputFile(video))
            try #require(file.tryLock())
            InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
            InterruptedRecording.awaitHistoryInsert(for: video, sealed: false, defaults: defaults)
            let before = defaults.dictionary(forKey: "pendingAgentRecordingSaves")?[video.path] as? Data
            try withExtendedLifetime(file) {
                let early = InterruptedRecording.prepareAgentRecovery(defaults: defaults)
                #expect(early.first?.claim(defaults: defaults) == nil)
                #expect(defaults.dictionary(forKey: "pendingAgentRecordingSaves")?[video.path] as? Data == before)
                let writer = try FileHandle(forWritingTo: video)
                try writer.write(contentsOf: Data([1, 2, 3]))
                try writer.close()
            }
        }
        let item = try #require(InterruptedRecording.prepareAgentRecovery(defaults: defaults).first)
        #expect(item.sourceIdentity.fileSize == 3)
        item.finishAgentRecovery(defaults: defaults)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
    }

    @MainActor @Test func deliveredRawFilesCanBeCleanedAfterExitWithoutTouchingReplacements() throws {
        let defaults = makeDefaults()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.mov")
        let cursor = folder.appendingPathComponent("cursor.json")
        let camera = folder.appendingPathComponent("camera.mov")
        for url in [video, cursor, camera] { try Data([1]).write(to: url) }
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults)
        let item = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        item.finishUserRecovery(keepingFiles: true, defaults: defaults)
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
        #expect(fm.fileExists(atPath: video.path))
        try Data([42]).write(to: camera, options: .atomic)
        ScreenRecorder.removeStaleRecordings(in: folder, before: .distantFuture, defaults: defaults)
        #expect(!fm.fileExists(atPath: video.path))
        #expect(!fm.fileExists(atPath: cursor.path))
        #expect(try Data(contentsOf: camera) == Data([42]))
    }

    @Test func staleReaderCannotReplaceAnExportReceipt() throws {
        let defaults = makeDefaults()
        let video = try makeFile(), first = try makeFile(), second = try makeFile()
        defer { for file in [video, first, second] { try? FileManager.default.removeItem(at: file) } }
        InterruptedRecording.mark(video, defaults: defaults)
        let initial = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        let stale = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        let id = UUID()
        let firstCopy = try #require(DeliveryFileSnapshot(first))
        let replaced = try #require(DeliveryFileSnapshot(second))
        try Data([42]).write(to: second, options: .atomic)
        #expect(!initial.recordExport(replaced, entryID: id, defaults: defaults))
        let secondCopy = try #require(DeliveryFileSnapshot(second))
        do {
            let claim = try #require(initial.claim(defaults: defaults))
            withExtendedLifetime(claim) {
                #expect(stale.claim(defaults: defaults) == nil)
                #expect(claim.recording.recordExport(firstCopy, entryID: id, defaults: defaults))
            }
        }
        let refreshed = try #require(stale.claim(defaults: defaults))
        #expect(refreshed.recording.exportedFile?.currentURL == first)
        #expect(!stale.recordExport(secondCopy, entryID: UUID(), defaults: defaults))
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).first?.entryID == id)
    }

    @MainActor @Test func activeTrackWritersCanUpdateRecoveryBeforeAndAfterStop() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let cursor = video.appendingPathExtension("cursor.json")
        let camera = video.appendingPathExtension("camera.mov")
        defer { for file in [video, cursor, camera] { try? FileManager.default.removeItem(at: file) } }
        InterruptedRecording.mark(video, cursorTelemetryURL: cursor, cameraVideoURL: camera, defaults: defaults)
        try Data([1]).write(to: camera)
        InterruptedRecording.trackWritten(try #require(DeliveryFileSnapshot(camera)), writingCamera: true, defaults: defaults)
        try Data([1, 2]).write(to: camera)
        for value in [1, 2] {
            try Data([UInt8(value)]).write(to: cursor, options: .atomic)
            InterruptedRecording.trackWritten(try #require(DeliveryFileSnapshot(cursor)), defaults: defaults)
            if value == 1 { InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults) }
        }
        let retry = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(retry.cameraVideoURL == camera)
        #expect(retry.cursorTelemetryURL == cursor)
    }

    @MainActor @Test func failedFinalizationProtectsMovieAndLateCameraBeforeNextTake() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let next = try makeFile()
        let camera = video.appendingPathExtension("camera.mov")
        defer { for file in [video, next, camera] { try? FileManager.default.removeItem(at: file) } }
        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults)
        try Data([3]).write(to: camera)
        InterruptedRecording.trackWritten(try #require(DeliveryFileSnapshot(camera)), defaults: defaults)
        InterruptedRecording.mark(next, defaults: defaults)
        InterruptedRecording.awaitUserRecovery(for: video, defaults: defaults)
        #expect(defaults.string(forKey: InterruptedRecording.key) == next.path)
        InterruptedRecording.clear(for: next, defaults: defaults)
        let retry = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(retry.videoURL == video)
        #expect(retry.cameraVideoURL == camera)
    }

    @Test(arguments: [false, true])
    func changedInPlaceAfterStopIsNotRecovered(agent: Bool) throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let source = AgentRecordingSource(agentName: "Tester", appName: "Editor", bundleID: nil, windowTitle: "")
        InterruptedRecording.mark(file, agentSource: agent ? source : nil, defaults: defaults)
        if agent { InterruptedRecording.awaitHistoryInsert(for: file, defaults: defaults) }
        else { InterruptedRecording.awaitUserRecovery(for: file, defaults: defaults) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([42, 42]))
        try handle.close()
        #expect(InterruptedRecording.prepareUserRecovery(defaults: defaults).isEmpty)
        #expect(InterruptedRecording.prepareAgentRecovery(defaults: defaults).isEmpty)
        #expect(try Data(contentsOf: file) == Data([42, 42]))
    }

    @Test func retryNeverAdoptsALateReplacementForMissingCamera() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let camera = video.appendingPathExtension("camera.mov")
        defer { for file in [video, camera] { try? FileManager.default.removeItem(at: file) } }
        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        let first = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(first.cameraVideoURL == nil)
        try Data([42]).write(to: camera)
        let retry = try #require(InterruptedRecording.prepareUserRecovery(defaults: defaults).first)
        #expect(retry.cameraVideoURL == nil)
        retry.finishUserRecovery(defaults: defaults)
        #expect(try Data(contentsOf: camera) == Data([42]))
    }

    @Test("Nothing to recover when no recording was marked")
    func emptyByDefault() {
        #expect(InterruptedRecording.take(defaults: makeDefaults()) == nil)
    }

    @Test("A marked recording is returned once")
    func markedFileIsReturnedOnce() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }

        InterruptedRecording.mark(file, defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults)?.videoURL.path == file.path)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @Test("A finished recording is not recovered")
    func clearedMarkerIsIgnored() throws {
        let defaults = makeDefaults()
        let file = try makeFile()
        defer { try? FileManager.default.removeItem(at: file) }

        InterruptedRecording.mark(file, defaults: defaults)
        InterruptedRecording.clear(defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults) == nil)
    }

    @Test("A marked file that no longer exists is dropped")
    func missingFileIsDropped() {
        let defaults = makeDefaults()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing_\(UUID().uuidString).mov")

        InterruptedRecording.mark(missing, defaults: defaults)

        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        #expect(defaults.string(forKey: InterruptedRecording.key) == nil)
    }

    @Test func recoversAgentSourceOnce() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        let source = AgentRecordingSource(agentName: "Atlas", appName: "Canvas",
                                          bundleID: "test.canvas", windowTitle: "Drawing")
        InterruptedRecording.mark(video, agentSource: source, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.agentSource == source)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        InterruptedRecording.mark(video, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.agentSource == nil)
    }

    @Test("Cursor data and recording details come back with the video")
    func detailsAreRestored() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let telemetry = try makeFile()
        defer { [video, telemetry].forEach { try? FileManager.default.removeItem(at: $0) } }

        InterruptedRecording.mark(
            video, cursorTelemetryURL: telemetry, showsCursor: false,
            recordingAreaSize: CGSize(width: 1440, height: 900), defaults: defaults
        )

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cursorTelemetryURL?.path == telemetry.path)
        #expect(taken.showsCursor == false)
        #expect(taken.recordingAreaSize == CGSize(width: 1440, height: 900))
        #expect(defaults.data(forKey: InterruptedRecording.detailsKey) == nil)
    }

    @Test("Cursor data that was never saved is left out")
    func missingTelemetryIsDropped() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }

        InterruptedRecording.mark(
            video, cursorTelemetryURL: URL(fileURLWithPath: "/nonexistent/cursor.json"), defaults: defaults
        )

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cursorTelemetryURL == nil)
        #expect(taken.showsCursor == true)
    }

    @Test("A separate camera video comes back while its file exists")
    func cameraVideo() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        let camera = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }

        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        #expect(InterruptedRecording.take(defaults: defaults)?.cameraVideoURL?.path == camera.path)

        InterruptedRecording.mark(video, cameraVideoURL: camera, defaults: defaults)
        try FileManager.default.removeItem(at: camera)
        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.cameraVideoURL == nil)
    }

    @Test("Details saved before the camera was recorded separately still decode")
    func detailsWithoutCamera() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        defaults.set(video.path, forKey: InterruptedRecording.key)
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "videoPath": video.path, "showsCursor": false, "recordingAreaWidth": 800, "recordingAreaHeight": 600,
        ]), forKey: InterruptedRecording.detailsKey)

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.showsCursor == false)
        #expect(taken.agentSource == nil)
        #expect(taken.cameraVideoURL == nil)
    }

    @Test("A replacement at the original path is never recovered as the interrupted movie")
    func replacedMovie() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        InterruptedRecording.mark(video, defaults: defaults)
        try Data([71, 72]).write(to: video, options: .atomic)
        #expect(InterruptedRecording.take(defaults: defaults) == nil)
        #expect(try Data(contentsOf: video) == Data([71, 72]))
    }

    @Test("A marker from an older version still recovers the video")
    func legacyMarker() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        defaults.set(video.path, forKey: "inProgressRecordingPath")

        let taken = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(taken.videoURL.path == video.path)
        #expect(taken.cursorTelemetryURL == nil)
        #expect(taken.showsCursor == nil)
        #expect(taken.recordingAreaSize == nil)
    }

    @Test("Old capture sizes survive recovery even without a cursor setting")
    func legacyRecordingDetails() throws {
        let defaults = makeDefaults()
        let video = try makeFile()
        defer { try? FileManager.default.removeItem(at: video) }
        defaults.set(video.path, forKey: "inProgressRecordingPath")
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "videoPath": video.path, "format": "gif", "recordingAreaWidth": 480, "recordingAreaHeight": 270
        ]), forKey: "inProgressRecordingDetails")
        let recovered = try #require(InterruptedRecording.take(defaults: defaults))
        #expect(recovered.recordingAreaSize == CGSize(width: 480, height: 270))
        #expect(recovered.format == .gif)
        #expect(recovered.showsCursor == nil)
    }

    @Test("Details left by a different recording are not used")
    func staleDetailsAreIgnored() throws {
        let defaults = makeDefaults()
        let old = try makeFile()
        let new = try makeFile()
        defer { [old, new].forEach { try? FileManager.default.removeItem(at: $0) } }
        InterruptedRecording.mark(old, showsCursor: false, defaults: defaults)
        defaults.set(new.path, forKey: InterruptedRecording.key)

        #expect(InterruptedRecording.take(defaults: defaults)?.showsCursor == nil)
    }
}
