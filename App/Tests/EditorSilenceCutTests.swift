import AVFoundation
import EditorKit
import XCTest
@testable import Capso

@MainActor
final class EditorSilenceCutTests: XCTestCase {
    private var video: URL!

    /// Sound during 0–2, 4–5 and 7–8 seconds.
    override func setUp() async throws {
        video = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 8, audio: { @Sendable _, time in
            let isLoud = time < 2 || (4..<5).contains(time) || time >= 7
            let phase: Double = 2 * .pi * 440 * time
            return isLoud ? Float(0.3 * sin(phase)) : 0
        })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: video)
    }

    private func makeCoordinator(
        trims: [TrimRegion] = [], manifestURL: URL? = nil, source: URL? = nil,
        tracks: [AudioTrackMix] = [AudioTrackMix(id: 0, label: "Audio")]
    ) -> EditorCoordinator {
        EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: source ?? video,
                showsCursor: false,
                videoDuration: 8,
                videoSize: CGSize(width: 160, height: 120),
                recordingAreaSize: CGSize(width: 160, height: 120),
                trimRegions: trims,
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: tracks
            ),
            outputFormat: .mp4,
            persistenceTarget: manifestURL.map { .historyManifest($0) }
        )
    }

    private func assertTrims(
        _ coordinator: EditorCoordinator, _ expected: [(Double, Double)], file: StaticString = #filePath, line: UInt = #line
    ) {
        let trims = coordinator.project.trimRegions
        XCTAssertEqual(trims.count, expected.count, file: file, line: line)
        for (trim, range) in zip(trims, expected) {
            XCTAssertEqual(trim.startTime, range.0, accuracy: 0.06, file: file, line: line)
            XCTAssertEqual(trim.endTime, range.1, accuracy: 0.06, file: file, line: line)
        }
    }

    func testAllSilencesAreOneUndoStep() async {
        let coordinator = makeCoordinator()
        let original = coordinator.project
        coordinator.seek(to: 3)

        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 2)
        XCTAssertFalse(coordinator.isDetectingSilences)
        assertTrims(coordinator, [(2.15, 3.85), (5.15, 6.85)])
        XCTAssertEqual(coordinator.project.effectiveDuration, 4.6, accuracy: 0.2)
        XCTAssertEqual(coordinator.currentTime, 3.85, accuracy: 0.06)
        let cut = coordinator.project

        coordinator.undo()
        XCTAssertEqual(coordinator.project, original)
        XCTAssertEqual(coordinator.project.effectiveDuration, 8)
        XCTAssertFalse(coordinator.canUndo)
        coordinator.redo()
        XCTAssertEqual(coordinator.project, cut)
    }

    private func startDetection(in coordinator: EditorCoordinator) async -> Task<Int, Never> {
        let detection = Task { await coordinator.cutSilences() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !coordinator.isDetectingSilences && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(coordinator.isDetectingSilences)
        return detection
    }

    func testRestoringMicrophoneAudioDuringDetectionDiscardsCutsUntilRetried() async throws {
        let recording = try await DualAudioFixture.make(durationSeconds: 8, audio: { @Sendable track, time in
            let audible = track == 0 ? time < 2 || (4..<5).contains(time) || time >= 7 : (2..<4).contains(time)
            return audible ? Float(0.3 * sin(2 * .pi * 440 * time)) : 0
        })
        defer { try? FileManager.default.removeItem(at: recording) }

        for mic in [AudioTrackMix(id: 1, label: "Mic", isMuted: true), AudioTrackMix(id: 1, label: "Mic", volume: 0)] {
            let coordinator = makeCoordinator(source: recording, tracks: [AudioTrackMix(id: 0, label: "System"), mic])
            let detection = await startDetection(in: coordinator)
            if mic.isMuted {
                coordinator.setAudioTrackMuted(id: mic.id, isMuted: false)
            } else {
                coordinator.setAudioTrackVolume(id: mic.id, volume: 1)
            }
            let changed = coordinator.project
            let staleCount = await detection.value
            XCTAssertEqual(staleCount, 0)
            XCTAssertEqual(coordinator.project, changed)
            XCTAssertFalse(coordinator.isDetectingSilences)
            coordinator.undo()
            XCTAssertEqual(coordinator.project.audioTracks[1], mic)
            XCTAssertFalse(coordinator.canUndo)

            coordinator.redo()
            let count = await coordinator.cutSilences()
            XCTAssertEqual(count, 1)
            assertTrims(coordinator, [(5.15, 6.85)])
            coordinator.closeEditor()
        }
    }

    func testClosingDuringDetectionPreservesEditsInTheReopenedProject() async throws {
        let manifestURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: manifestURL) }
        let original = makeCoordinator(manifestURL: manifestURL)
        let window = RecordingEditorWindow(coordinator: original)
        let detection = await startDetection(in: original)
        window.close()

        let reopened = makeCoordinator(manifestURL: manifestURL)
        reopened.addCut(at: 1)
        reopened.closeEditor()
        let saved = try Data(contentsOf: manifestURL)
        let count = await detection.value
        XCTAssertEqual(count, 0)
        XCTAssertFalse(original.isDetectingSilences)
        XCTAssertFalse(original.canUndo)
        XCTAssertTrue(original.project.trimRegions.isEmpty)
        XCTAssertTrue(original.flushPendingProjectSave())
        XCTAssertEqual(try Data(contentsOf: manifestURL), saved)
    }

    func testClosedEditorDoesNotStartSilenceDetection() async {
        let coordinator = makeCoordinator()
        coordinator.closeEditor()
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(coordinator.canUndo)
    }

    func testCuttingAgainChangesNothing() async {
        let coordinator = makeCoordinator()
        await coordinator.cutSilences()
        let cut = coordinator.project
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(coordinator.project, cut)
        coordinator.undo()
        XCTAssertFalse(coordinator.canUndo)
    }

    func testJoinsExistingTrims() async {
        let head = TrimRegion(startTime: 0, endTime: 3)
        let covering = TrimRegion(startTime: 5, endTime: 7)
        let coordinator = makeCoordinator(trims: [covering, head])
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 1)
        assertTrims(coordinator, [(0, 3.85), (5, 7)])
        XCTAssertEqual(coordinator.project.trimRegions.map(\.id), [head.id, covering.id])
    }

    func testNeverRemovesEverything() async {
        let trims = [TrimRegion(startTime: 0, endTime: 2.5), TrimRegion(startTime: 3.8, endTime: 8)]
        let coordinator = makeCoordinator(trims: trims)
        let count = await coordinator.cutSilences()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(coordinator.project.trimRegions, trims)
    }

    func testDoesNothingWhileBusyOrMuted() async {
        let exporting = makeCoordinator()
        exporting.isExporting = true
        var count = await exporting.cutSilences()
        XCTAssertEqual(count, 0)

        let muted = makeCoordinator(tracks: [AudioTrackMix(id: 0, label: "Audio", isMuted: true)])
        count = await muted.cutSilences()
        XCTAssertEqual(count, 0)

        let coordinator = makeCoordinator()
        async let first = coordinator.cutSilences()
        async let second = coordinator.cutSilences()
        let counts = await [first, second]
        XCTAssertEqual(counts.sorted(), [0, 2])
    }

    func testZoomAtThePlayhead() throws {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.currentZoomTransform, .identity)
        coordinator.addZoomSegment(at: 2)
        let id = try XCTUnwrap(coordinator.selectedEffectSegmentID)
        coordinator.setZoomFocusMode(id: id, mode: .manual(x: 0.5, y: 0.5))
        coordinator.seek(to: 3.5)
        XCTAssertEqual(coordinator.currentZoomTransform, FrameTransform(scale: 1.5, translateX: 0.5, translateY: 0.5))
        coordinator.setZoomLevel(id: id, level: 2.5)
        XCTAssertEqual(coordinator.currentZoomTransform.scale, 2.5)
        coordinator.seek(to: 6)
        XCTAssertEqual(coordinator.currentZoomTransform, .identity)
        coordinator.undo()
        coordinator.seek(to: 3.5)
        XCTAssertEqual(coordinator.currentZoomTransform.scale, 1.5)
    }
}
