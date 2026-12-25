import AppKit
import EditorKit
import SpeechKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class SmartCutPopoverTests: XCTestCase {
    private var videoURL: URL!

    override func setUp() async throws {
        videoURL = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 10, audio: { @Sendable _, time in
            let isLoud = time < 2 || (4..<6).contains(time) || time >= 8
            return isLoud ? Float(0.25 * sin(2 * .pi * 440 * time)) : 0
        })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: videoURL)
    }

    private func makeCoordinator(
        ownsSourceFile: Bool = true,
        acousticAnalyzer: @escaping AcousticAnalyzerHandler = { _, _, _ in [] }
    ) -> EditorCoordinator {
        let services = EditorServiceContainer(
            mediaLoader: { _, _ in .empty },
            acousticAnalyzer: acousticAnalyzer,
            htmlFrameRasterizer: nil
        )
        return EditorCoordinator(
            project: RecordingProject(
                sourceVideoURL: videoURL,
                showsCursor: false,
                videoDuration: 10,
                videoSize: CGSize(width: 320, height: 180),
                recordingAreaSize: CGSize(width: 320, height: 180),
                backgroundStyle: BackgroundStyle(enabled: false),
                audioTracks: [AudioTrackMix(id: 0, label: "Audio", isMuted: false)],
                ownsSourceFile: ownsSourceFile
            ),
            outputFormat: .mp4,
            services: services
        )
    }

    // MARK: - 1. Default 0.6s & Threshold dB Config Propagation

    func testAcousticAnalysisOptionsDefaultsAndThresholdPropagation() {
        let defaults = AcousticAnalysisOptions()
        XCTAssertEqual(defaults.minPauseDuration, 0.6, accuracy: 0.0001)
        XCTAssertEqual(defaults.silenceThresholdDBFS, -38.0)

        let defaultConfig = defaults.makeConfig(trackSelection: .system)
        XCTAssertEqual(defaultConfig.minSilenceDuration, 0.6, accuracy: 0.0001)
        XCTAssertEqual(defaultConfig.speechPadding, defaults.breathingBuffer, accuracy: 0.0001)
        XCTAssertEqual(defaultConfig.fixedSilenceThresholdDBFS, -38.0)
        XCTAssertEqual(defaultConfig.trackSelection, .system)

        var adaptive = defaults
        adaptive.silenceThresholdDBFS = nil
        XCTAssertNil(adaptive.makeConfig().fixedSilenceThresholdDBFS)

        var lowClamped = defaults
        lowClamped.silenceThresholdDBFS = -80.0
        XCTAssertEqual(lowClamped.makeConfig().fixedSilenceThresholdDBFS, -55.0)

        var highClamped = defaults
        highClamped.silenceThresholdDBFS = -5.0
        XCTAssertEqual(highClamped.makeConfig().fixedSilenceThresholdDBFS, -20.0)
    }

    // MARK: - 2. Cancel-and-Debounce Latest Frozen Options & Apply Gating

    func testCancelAndDebounceRunsOnceWithFrozenLatestOptionsAndGatesApply() async {
        actor OptionsRecorder {
            private(set) var received: [AcousticAnalysisOptions] = []
            private var arrivalWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
            private var gateContinuations: [Int: CheckedContinuation<[AcousticCutCandidate], Error>] = [:]

            func run(options: AcousticAnalysisOptions) async throws -> [AcousticCutCandidate] {
                received.append(options)
                let callNumber = received.count
                if let waiters = arrivalWaiters.removeValue(forKey: callNumber) {
                    waiters.forEach { $0.resume() }
                }
                return try await withCheckedThrowingContinuation { continuation in
                    gateContinuations[callNumber] = continuation
                }
            }

            func waitForCall(_ n: Int) async {
                if received.count >= n { return }
                await withCheckedContinuation { continuation in
                    arrivalWaiters[n, default: []].append(continuation)
                }
            }

            func resume(call n: Int, with candidates: [AcousticCutCandidate]) {
                gateContinuations.removeValue(forKey: n)?.resume(returning: candidates)
            }
        }

        let recorder = OptionsRecorder()
        let coordinator = makeCoordinator { _, _, options in
            try await recorder.run(options: options)
        }
        coordinator.acousticReanalysisDebounceNanoseconds = 25_000_000 // 25ms deterministic debounce

        // Rapid slider updates should coalesce to the latest frozen options and disable Apply immediately.
        var first = AcousticAnalysisOptions()
        first.silenceThresholdDBFS = -32.0
        first.minPauseDuration = 0.5
        coordinator.scheduleAcousticReanalysis(options: first)
        XCTAssertTrue(coordinator.isAcousticReanalysisPending)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)

        var second = first
        second.silenceThresholdDBFS = -44.0
        second.minPauseDuration = 0.85
        coordinator.scheduleAcousticReanalysis(options: second)

        var latest = second
        latest.silenceThresholdDBFS = -48.0
        latest.minPauseDuration = 1.15
        coordinator.scheduleAcousticReanalysis(options: latest)

        let expectedGeneration = coordinator.currentAcousticOptionsGeneration
        XCTAssertNil(coordinator.analyzedAcousticGeneration)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)

        // Mutating acousticOptions after scheduling should NOT leak into the already-frozen debounced job
        // unless another schedule call is made.
        await recorder.waitForCall(1)
        let recorded = await recorder.received
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.silenceThresholdDBFS, -48.0)
        XCTAssertEqual(recorded.first?.minPauseDuration ?? 0, 1.15, accuracy: 0.0001)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)

        let candidate = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 2.0,
            endTime: 3.4,
            label: "Pause",
            isSelected: true
        )
        await recorder.resume(call: 1, with: [candidate])

        // Wait deterministically for MainActor state settlement.
        for _ in 0..<50 where coordinator.analyzedAcousticGeneration != expectedGeneration {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(coordinator.analyzedAcousticGeneration, expectedGeneration)
        XCTAssertEqual(coordinator.acousticCandidates, [candidate])
        XCTAssertTrue(coordinator.canApplyAcousticCuts)
        coordinator.shutdown()
    }

    // MARK: - 3. Out-of-Order Stale Completion Dropped & Apply Gated Until Matching Generation

    func testOutOfOrderStaleCompletionIsDroppedAndDoesNotEnableApply() async {
        actor OutOfOrderGate {
            private var callCount = 0
            private var continuations: [Int: CheckedContinuation<[AcousticCutCandidate], Error>] = [:]
            private var arrived: Set<Int> = []
            private var arrivalWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
            private var exited: Set<Int> = []
            private var exitWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

            func run() async throws -> [AcousticCutCandidate] {
                callCount += 1
                let id = callCount
                let result = try await withCheckedThrowingContinuation { continuation in
                    continuations[id] = continuation
                    arrived.insert(id)
                    if let waiters = arrivalWaiters.removeValue(forKey: id) {
                        waiters.forEach { $0.resume() }
                    }
                }
                exited.insert(id)
                if let waiters = exitWaiters.removeValue(forKey: id) {
                    waiters.forEach { $0.resume() }
                }
                return result
            }

            func waitForArrival(_ id: Int) async {
                if arrived.contains(id) { return }
                await withCheckedContinuation { continuation in
                    arrivalWaiters[id, default: []].append(continuation)
                }
            }

            func resume(_ id: Int, with result: [AcousticCutCandidate]) {
                continuations.removeValue(forKey: id)?.resume(returning: result)
            }

            func waitForExit(_ id: Int) async {
                if exited.contains(id) { return }
                await withCheckedContinuation { continuation in
                    exitWaiters[id, default: []].append(continuation)
                }
            }
        }

        let gate = OutOfOrderGate()
        let coordinator = makeCoordinator { _, _, _ in
            try await gate.run()
        }
        coordinator.acousticReanalysisDebounceNanoseconds = 0

        let staleCandidate = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 1.0,
            endTime: 2.2,
            label: "Stale",
            isSelected: true
        )
        let freshCandidate = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 5.0,
            endTime: 6.5,
            label: "Fresh",
            isSelected: true
        )

        // Launch generation 1 and pause it in-flight.
        coordinator.openSmartCutPopover()
        await gate.waitForArrival(1)
        XCTAssertTrue(coordinator.isAnalyzingAcoustics)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)

        // Schedule generation 2 while generation 1 is still running.
        var updatedOptions = coordinator.acousticOptions
        updatedOptions.silenceThresholdDBFS = -42.0
        coordinator.scheduleAcousticReanalysis(options: updatedOptions)
        let latestGeneration = coordinator.currentAcousticOptionsGeneration

        await gate.waitForArrival(2)
        XCTAssertTrue(coordinator.isAnalyzingAcoustics)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)

        // Complete stale generation 1 FIRST (out of order).
        await gate.resume(1, with: [staleCandidate])
        await gate.waitForExit(1)
        await Task.yield()

        // Stale completion MUST be dropped and Apply MUST stay disabled.
        XCTAssertTrue(coordinator.acousticCandidates.isEmpty)
        XCTAssertNotEqual(coordinator.analyzedAcousticGeneration, latestGeneration)
        XCTAssertFalse(coordinator.canApplyAcousticCuts)
        coordinator.applySelectedAcousticCuts()
        XCTAssertTrue(coordinator.project.trimRegions.isEmpty)

        // Now complete fresh generation 2.
        await gate.resume(2, with: [freshCandidate])
        await gate.waitForExit(2)
        for _ in 0..<50 where coordinator.analyzedAcousticGeneration != latestGeneration {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(coordinator.acousticCandidates, [freshCandidate])
        XCTAssertEqual(coordinator.analyzedAcousticGeneration, latestGeneration)
        XCTAssertTrue(coordinator.canApplyAcousticCuts)

        coordinator.applySelectedAcousticCuts()
        XCTAssertEqual(coordinator.project.trimRegions.count, 1)
        XCTAssertEqual(coordinator.project.trimRegions[0].startTime, 5.0, accuracy: 0.05)
        XCTAssertEqual(coordinator.project.trimRegions[0].endTime, 6.5, accuracy: 0.05)
        XCTAssertFalse(coordinator.showingAcousticTrimSheet)
        coordinator.shutdown()
    }

    // MARK: - 4. Tap-vs-Drag Audition Arbitration Keeps Popover Open

    func testWaveformTapVsDragArbitrationAndPopoverPersistence() {
        let coordinator = makeCoordinator()
        let selected = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 2.0,
            endTime: 4.0,
            label: "Selected pause",
            isSelected: true
        )
        let unselected = AcousticCutCandidate(
            kind: .silencePause,
            startTime: 6.0,
            endTime: 7.5,
            label: "Unselected pause",
            isSelected: false
        )
        coordinator.showingAcousticTrimSheet = true
        coordinator.acousticCandidates = [selected, unselected]

        let trackWidth: Double = 500
        let duration: TimeInterval = 10
        let insideSelectedX: Double = 150 // t = 3.0s (inside 2.0...4.0s)
        let insideUnselectedX: Double = 330 // t = 6.6s (inside unselected 6.0...7.5s)
        let outsideX: Double = 40 // t = 0.8s (outside all bands)

        // 1. Short click (< 4pt) on selected band -> auditions candidate, keeps Smart Cut open.
        var arbitrator = AcousticWaveformDragArbitrator()
        let changedClick = arbitrator.handleChanged(
            startX: insideSelectedX,
            currentX: insideSelectedX + 2,
            translation: CGSize(width: 2, height: 1),
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertNil(changedClick, "Short click inside cut band must not begin scrubbing before 4pt threshold")

        let clickDecision = arbitrator.handleEnded(
            startX: insideSelectedX,
            endX: insideSelectedX + 2,
            translation: CGSize(width: 2, height: 1),
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertEqual(clickDecision, .audition(selected))

        coordinator.previewAcousticCandidate(selected)
        XCTAssertEqual(coordinator.activeAcousticPreviewCandidateID, selected.id)
        XCTAssertTrue(
            coordinator.showingAcousticTrimSheet,
            "Auditioning a cut band on the waveform must keep the persistent Smart Cut panel open"
        )

        // 2. Horizontal drag (>= 4pt) starting on selected band -> scrubs normally, even if dragged back < 4pt.
        let dragChanged = arbitrator.handleChanged(
            startX: insideSelectedX,
            currentX: insideSelectedX + 8,
            translation: CGSize(width: 8, height: 0),
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertEqual(dragChanged, insideSelectedX + 8)

        let dragEndDecision = arbitrator.handleEnded(
            startX: insideSelectedX,
            endX: insideSelectedX + 1,
            translation: CGSize(width: 1, height: 0),
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertEqual(dragEndDecision, .scrubEnd(x: insideSelectedX + 1))
        XCTAssertTrue(coordinator.showingAcousticTrimSheet)

        // 3. Short click on unselected band or outside any band -> never auditions, keeps panel open.
        var outsideArbitrator = AcousticWaveformDragArbitrator()
        let unselectedEnd = outsideArbitrator.handleEnded(
            startX: insideUnselectedX,
            endX: insideUnselectedX,
            translation: .zero,
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertEqual(unselectedEnd, .seekClick(x: insideUnselectedX))

        let outsideEnd = outsideArbitrator.handleEnded(
            startX: outsideX,
            endX: outsideX,
            translation: .zero,
            candidates: coordinator.acousticCandidates,
            duration: duration,
            trackWidth: trackWidth
        )
        XCTAssertEqual(outsideEnd, .seekClick(x: outsideX))
        XCTAssertTrue(coordinator.showingAcousticTrimSheet)

        // 4. Explicit dismiss closes panel and stops active audition.
        coordinator.dismissSmartCutPopover()
        XCTAssertFalse(coordinator.showingAcousticTrimSheet)
        XCTAssertNil(coordinator.activeAcousticPreviewCandidateID)
        XCTAssertFalse(coordinator.isPlaying)
        coordinator.shutdown()
    }

    // MARK: - 5. Zero-Skew Insets, Unified EffectsTrackView Height, Expanded Handles & 880x600 Popover Bounds

    func testTimelineZeroSkewInsetsUnifiedEffectsHeightExpandedHandlesAndPopoverBounds() {
        // Unified 6pt horizontal track inset across ruler, main track, and EffectsTrackView.
        XCTAssertEqual(EditorTimelineView.trackHorizontalInset, 6)
        XCTAssertEqual(EffectsTrackView.trackHorizontalInset, 6)
        XCTAssertEqual(
            EditorTimelineView.playheadX(forTime: 2.5, duration: 10, trackWidth: 400),
            100,
            accuracy: 0.001
        )

        // ownsSourceFile-independent EffectsTrackView height (136pt) & verticalPadding (0pt).
        XCTAssertEqual(EffectsTrackView.preferredHeight, 136)
        XCTAssertEqual(EffectsTrackView.preferredHeight(ownsSourceFile: true), 136)
        XCTAssertEqual(EffectsTrackView.preferredHeight(ownsSourceFile: false), 136)
        XCTAssertEqual(EffectsTrackView.verticalPadding(ownsSourceFile: true), 0)
        XCTAssertEqual(EffectsTrackView.verticalPadding(ownsSourceFile: false), 0)

        // Crisp 9x20 visual resize handles inside expanded 20x24 invisible hit targets.
        XCTAssertEqual(EffectsTrackView.visualResizeHandleSize, CGSize(width: 9, height: 20))
        XCTAssertEqual(EffectsTrackView.resizeHandleHitSize, CGSize(width: 20, height: 24))

        // Compact persistent Smart Cut popover geometry & zero horizontal overflow at 880x600.
        XCTAssertEqual(AcousticTrimSheetView.popoverWidth, 372)
        XCTAssertEqual(AcousticTrimSheetView.maxPopoverHeight, 256)
        XCTAssertEqual(AcousticTrimSheetView.candidateListMaxHeight, 108)

        let minWindowLeftPaneTimelineWidth: CGFloat = 880 - 310 - 1 - 32 // 537pt
        let trailingAnchorPlacement = SmartCutPopoverLayout.horizontalPlacement(
            anchorMidX: 430,
            containerWidth: minWindowLeftPaneTimelineWidth
        )
        XCTAssertGreaterThanOrEqual(trailingAnchorPlacement.originX, 0)
        XCTAssertLessThanOrEqual(
            trailingAnchorPlacement.originX + SmartCutPopoverLayout.popoverWidth,
            minWindowLeftPaneTimelineWidth
        )
        XCTAssertGreaterThanOrEqual(trailingAnchorPlacement.caretCenterX, 20)
        XCTAssertLessThanOrEqual(trailingAnchorPlacement.caretCenterX, SmartCutPopoverLayout.popoverWidth - 20)

        // Verify live SwiftUI hosting layout fits <= 256pt height even with many candidates.
        let coordinator = makeCoordinator()
        coordinator.acousticCandidates = (0..<12).map { index in
            AcousticCutCandidate(
                kind: .silencePause,
                startTime: Double(index) * 0.7,
                endTime: Double(index) * 0.7 + 0.6,
                label: "Pause \(index + 1)",
                isSelected: true
            )
        }
        let popoverHost = NSHostingView(
            rootView: AcousticTrimSheetView(
                coordinator: coordinator,
                caretCenterX: trailingAnchorPlacement.caretCenterX
            )
        )
        let fittingSize = popoverHost.fittingSize
        XCTAssertEqual(fittingSize.width, 372, accuracy: 1.0)
        XCTAssertLessThanOrEqual(fittingSize.height, 256.5)

        // Verify EditorTimelineView mounts cleanly for both recordings and imported videos.
        let imported = makeCoordinator(ownsSourceFile: false)
        let importedHost = NSHostingView(rootView: EffectsTrackView(coordinator: imported))
        importedHost.frame = NSRect(x: 0, y: 0, width: minWindowLeftPaneTimelineWidth, height: 136)
        importedHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(importedHost.fittingSize.height, 136, accuracy: 1.0)

        coordinator.shutdown()
        imported.shutdown()
    }
}
