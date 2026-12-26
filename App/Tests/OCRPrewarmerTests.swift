import CoreGraphics
import OCRKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class OCRPrewarmerTests: XCTestCase {
    private func makeSettings() throws -> AppSettings {
        let suite = "OCRPrewarmerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return AppSettings(defaults: defaults)
    }

    func testLaunchPreparesOncePerSystemBuildWithoutOnboarding() async throws {
        let settings = try makeSettings()
        settings.ocrPrewarmSystemBuild = "previous"
        var stages = [OCRProcessFallback.PrewarmStage]()
        let warmer = OCRPrewarmer(systemBuild: "current", helper: { stage in
            if stage == .primary {
                XCTAssertEqual(settings.ocrPrewarmSystemBuild, "previous")
            } else {
                XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
            }
            stages.append(stage)
        })
        let launch = try XCTUnwrap(warmer.start(settings: settings))
        XCTAssertNil(warmer.start(settings: settings))
        await launch.value
        XCTAssertEqual(stages, [.primary, .otherScripts])
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
        let reopened = OCRPrewarmer(systemBuild: "current", helper: { _ in XCTFail("Already prepared") })
        XCTAssertNil(reopened.start(settings: settings))
    }

    func testFailureReleasesAccurateRequestsDuringBackoffAndStopsAfterThreeAttempts() async throws {
        let settings = try makeSettings()
        settings.ocrPrewarmSystemBuild = "previous"
        let (pause, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        var attempts = 0
        var delays = [Duration]()
        let warmer = OCRPrewarmer(systemBuild: "current", sleep: { delay in
            delays.append(delay)
            for await _ in pause {}
        }) { stage in
            XCTAssertEqual(stage, .primary)
            attempts += 1
            throw OCRProcessFallbackError.helperTimedOut
        }
        let launch = try XCTUnwrap(warmer.start(settings: settings))
        try await warmer.waitForHelper()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "previous")
        resume.finish()
        await launch.value
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(delays, [.seconds(60), .seconds(60)])
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "previous")
        XCTAssertNil(warmer.start(settings: settings))
        try await warmer.waitForHelper()
    }

    func testTwoInstancesStartingTogetherPrepareEachStageOnlyOnce() async throws {
        let settings = try makeSettings()
        var stages = [OCRProcessFallback.PrewarmStage]()
        @MainActor func helper(_ stage: OCRProcessFallback.PrewarmStage) async throws {
            stages.append(stage)
            await Task.yield()
        }
        let first = OCRPrewarmer(systemBuild: "current", helper: helper)
        let second = OCRPrewarmer(systemBuild: "current", helper: helper)
        let a = try XCTUnwrap(first.start(settings: settings))
        let b = try XCTUnwrap(second.start(settings: settings))
        await a.value
        await b.value
        XCTAssertEqual(stages, [.primary, .otherScripts])
        XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
    }

    func testStopReleasesWaitersAndDiscardsLateSuccess() async throws {
        let settings = try makeSettings()
        let started = expectation(description: "Primary helper started")
        let (pause, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let warmer = OCRPrewarmer(helper: { stage in
            XCTAssertEqual(stage, .primary)
            started.fulfill()
            for await _ in pause {}
        })
        let launch = try XCTUnwrap(warmer.start(settings: settings))
        let requests = (0..<2).map { _ in Task { try await warmer.waitForHelper() } }
        await fulfillment(of: [started], timeout: 3)
        warmer.stop()
        for request in requests {
            do {
                try await request.value
                XCTFail("A quitting app must not start new Vision work")
            } catch is CancellationError {}
        }
        await launch.value
        XCTAssertNil(settings.ocrPrewarmSystemBuild)
    }

    func testOnlyAccurateRequestsWaitAndOneCancellationLeavesOtherRequestsRunning() async throws {
        try await checkPreparationWait(usingFreshProcess: false)
    }

    func testAccurateRequestsStillWaitAndCancelIndependentlyAfterRecovery() async throws {
        try await checkPreparationWait(usingFreshProcess: true)
    }

    private func checkPreparationWait(usingFreshProcess: Bool) async throws {
        let router = OCRFallbackRouter()
        if usingFreshProcess {
            _ = try await router.recover(
                automaticLanguages: true,
                primaryError: NSError(domain: "TextRecognition.CRImageReaderError", code: 1),
                fallback: { [TextRegion]() }
            )
        }
        let (primary, releasePrimary) = AsyncStream<Void>.makeStream()
        let (background, releaseBackground) = AsyncStream<Void>.makeStream()
        defer {
            releasePrimary.finish()
            releaseBackground.finish()
        }
        let settings = try makeSettings()
        let warmer = OCRPrewarmer(systemBuild: "current", helper: { stage in
            if stage == .primary {
                for await _ in primary {}
            } else {
                for await _ in background {}
            }
        })
        let launch = try XCTUnwrap(warmer.start(settings: settings))
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let waiting = expectation(description: "Both accurate requests arrived")
        waiting.expectedFulfillmentCount = 2
        let fast = expectation(description: "Fast recognition ran before preparation")
        let cancelled = expectation(description: "Cancelled before preparation")
        let ready = expectation(description: "Accurate recognition ran before the other scripts finished")
        @Sendable func execute(_ level: RecognitionLevel) -> [TextRegion] {
            if level == .accurate {
                XCTAssertEqual(settings.ocrPrewarmSystemBuild, "current")
                ready.fulfill()
            } else {
                XCTAssertNil(settings.ocrPrewarmSystemBuild)
                fast.fulfill()
            }
            return []
        }
        @Sendable func read(_ level: RecognitionLevel) async throws {
            _ = try await OCRProcessFallback.recognize(
                image: image, languages: nil, level: level, detectURLs: false,
                run: { _, _, level, _ in
                    XCTAssertFalse(usingFreshProcess)
                    return execute(level)
                },
                retry: { _, _, level, _ in
                    XCTAssertTrue(usingFreshProcess)
                    return execute(level)
                },
                router: router,
                waitForHelper: {
                    waiting.fulfill()
                    try await warmer.waitForHelper()
                }
            )
        }
        let first = Task { try await read(.accurate) }
        let second = Task {
            do {
                try await read(.accurate)
                XCTFail("Cancelled recognition must not start")
            } catch is CancellationError { cancelled.fulfill() }
        }
        await fulfillment(of: [waiting], timeout: 3)
        second.cancel()
        let quick = Task { try await read(.fast) }
        await fulfillment(of: [fast, cancelled], timeout: 3)
        releasePrimary.finish()
        await fulfillment(of: [ready], timeout: 3)
        releaseBackground.finish()
        await launch.value
        try await first.value
        try await second.value
        try await quick.value
    }
}
